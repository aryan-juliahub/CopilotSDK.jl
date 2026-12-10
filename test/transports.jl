using Sockets
using Tar, CodecZlib, SHA
using CopilotSDK: _runtime_command, _inprocess_options, spawned_tcp_host, bundle_path, runtime_download_url,
                  runtime_platform, cached_runtime, resolve_runtime_executable, resolve_runtime_library

const FAKE_RUNTIME = joinpath(@__DIR__, "fake_runtime.jl")

function fake_runtime(behavior)
    jl = Base.julia_cmd()
    return jl.exec[1], [jl.exec[2:end]; "--startup-file=no"; "--project=$(Base.active_project())"; FAKE_RUNTIME; behavior]
end
fake_stdio(behavior; kw...) = ((path, args) = fake_runtime(behavior); for_spawned_stdio(; path, args, kw...))
fake_tcp(behavior; kw...) = ((path, args) = fake_runtime(behavior); for_spawned_tcp(; path, args, kw...))

caught(f) = try
    f()
    nothing
catch err
    err
end

env_dict(cmd) = Dict(split(e, '='; limit=2)[1] => split(e, '='; limit=2)[2] for e in cmd.env)

"""Serve JSON-RPC on `server` like an attached runtime, recording every request."""
function serve_runtime(server; token=nothing)
    seen = Channel{Any}(Inf)
    task = errormonitor(@async while isopen(server)
        sock = try
            accept(server)
        catch
            break
        end
        errormonitor(@async try
            while true
                frame = read_frame(sock)
                frame === nothing && break
                msg = parse_json(frame)
                put!(seen, msg)
                method, id = msg["method"], get(msg, "id", nothing)
                id === nothing && continue
                result = if method == "connect"
                    token !== nothing && get(msg["params"], "token", nothing) != token ?
                        JsonDict("code" => -32002, "message" => "AUTHENTICATION_FAILED") :
                        JsonDict("protocolVersion" => 4)
                elseif method == "ping"
                    JsonDict("message" => msg["params"]["message"], "protocolVersion" => 4)
                elseif method == "drop"
                    close(sock)
                    break
                else
                    JsonDict()
                end
                key = haskey(result, "code") ? "error" : "result"
                write_frame(sock, JsonDict("jsonrpc" => "2.0", "id" => id, key => result))
            end
        catch err
            err isa Base.IOError || rethrow()
        end)
    end)
    return seen, task
end

function methods_seen(ch)
    out = String[]
    while isready(ch)
        push!(out, take!(ch)["method"])
    end
    return out
end

@testset "transports" begin

@testset "connection factories and the default" begin
    withenv("COPILOT_SDK_DEFAULT_CONNECTION" => nothing) do
        @test for_default() isa InProcessRuntimeConnection
        @test CopilotClient().runtime isa InProcessRuntimeConnection
    end
    withenv("COPILOT_SDK_DEFAULT_CONNECTION" => " STDIO ") do
        rt = for_default(; base_directory="/b", session_idle_timeout=5)
        @test rt isa SpawnedStdioRuntimeConnection && rt.base_directory == "/b" && rt.session_idle_timeout == 5
    end
    withenv("COPILOT_SDK_DEFAULT_CONNECTION" => "InProcess") do
        @test for_default() isa InProcessRuntimeConnection
    end
    withenv("COPILOT_SDK_DEFAULT_CONNECTION" => "bogus") do
        @test_throws ArgumentError CopilotClient()
        @test CopilotClient(; runtime=for_spawned_stdio()).runtime isa SpawnedStdioRuntimeConnection
    end
    legacy = CopilotClient(; cli_path="/x/copilot", cli_args=["--a"], cwd="/w", env=Dict("K" => 1))
    @test legacy.runtime isa SpawnedStdioRuntimeConnection
    @test (legacy.runtime.path, legacy.runtime.args, legacy.runtime.working_directory, legacy.runtime.env) ==
          ("/x/copilot", ["--a"], "/w", Dict("K" => "1"))
    @test_throws ArgumentError CopilotClient(; runtime=for_inprocess(), cli_path="/x")
    @test_throws ArgumentError CopilotClient(; mode="agent")
    @test_throws ArgumentError CopilotClient(; mode="empty", runtime=for_inprocess())
    @test_throws ArgumentError CopilotClient(; mode="empty", runtime=for_spawned_stdio())
    @test CopilotClient(; mode="empty", runtime=for_inprocess(; base_directory="/b")).mode == "empty"
    @test CopilotClient(; mode="empty", runtime=for_tcp("localhost", 1)).mode == "empty"
end

@testset "attached runtime validation" begin
    for host in ["http://x", "x:80", "a/b", "[::1]", "", "a b", "u@h", "x?y"]
        @test_throws ArgumentError CopilotClient(; runtime=for_tcp(host, 3000))
    end
    for host in ["localhost", "::1", "127.0.0.1", "0.0.0.0", "::", "runtime.example.com"]
        @test CopilotClient(; runtime=for_tcp(host, 3000)).runtime.host == host
    end
    @test_throws ArgumentError CopilotClient(; runtime=for_tcp("h", 0))
    @test_throws ArgumentError CopilotClient(; runtime=for_tcp("h", 65536))
    @test_throws ArgumentError CopilotClient(; runtime=for_tcp("h", 1; connection_token=""))
    @test_throws ArgumentError CopilotClient(; runtime=for_spawned_tcp(; connection_token=""))
    for opts in [(; github_token="t"), (; use_logged_in_user=false), (; telemetry=(; file_path="/t")),
                 (; log_level="debug")]
        err = caught(() -> CopilotClient(; runtime=for_tcp("h", 1), opts...))
        @test err isa ArgumentError && occursin(string(only(keys(opts))), err.msg)
    end
    @test CopilotClient(; runtime=for_tcp("h", 1; connection_token="s")).connection_token == "s"
    @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()), github_client_secret="s")
    @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()), github_client_id=" ")
    @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()), github_client_id="i",
                                               github_client_secret="")
end

@testset "spawned TCP dial target" begin
    cases = [String[] => "127.0.0.1", ["--host", "::1"] => "::1", ["--host=127.0.0.1", "--host", "::1"] => "::1",
             ["--host", "::1", "--host=127.0.0.1"] => "127.0.0.1", ["--host=::1", "--host"] => "::1",
             ["--host", "0.0.0.0"] => "127.0.0.1", ["--host=::"] => "::1", ["--host=0:0:0:0:0:0:0:0"] => "::1",
             ["--host=bind.example.invalid"] => "bind.example.invalid"]
    for (args, host) in cases
        @test spawned_tcp_host(args) == host
    end
end

@testset "spawn command and environment" begin
    client = CopilotClient(; runtime=for_spawned_stdio(; path="/opt/copilot", args=["--x"], env=Dict("A" => "1"),
                                                        base_directory="/home/c", session_idle_timeout=30),
                           mode="empty", log_level="info", github_token="tok",
                           telemetry=(; otlp_endpoint="http://otel", source_name="app", capture_content=true))
    cmd = _runtime_command(client)
    @test cmd.exec == ["/opt/copilot", "--x", "--headless", "--no-auto-update", "--log-level", "info",
                       "--auth-token-env", "COPILOT_SDK_AUTH_TOKEN", "--no-auto-login",
                       "--session-idle-timeout", "30", "--stdio"]
    env = env_dict(cmd)
    @test env["A"] == "1" && !haskey(env, "PATH")
    @test env["COPILOT_HOME"] == "/home/c"
    @test env["COPILOT_DISABLE_KEYTAR"] == "1" && !haskey(env, "COPILOT_RUNTIME_PROCESS_FILE_LOGGING")
    @test env["COPILOT_SDK_AUTH_TOKEN"] == "tok"
    @test env["COPILOT_OTEL_ENABLED"] == "true" && env["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://otel"
    @test env["COPILOT_OTEL_SOURCE_NAME"] == "app"
    @test env["OTEL_INSTRUMENTATION_GENAI_CAPTURE_CONTENT"] == "SPAN_ONLY"
    @test env["OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT"] == "true"
    @test !haskey(env, "COPILOT_CONNECTION_TOKEN")
    @test client.runtime_source == :explicit

    tcp = CopilotClient(; runtime=for_spawned_tcp(; path="/opt/copilot", port=4321))
    cmd = _runtime_command(tcp)
    @test cmd.exec[end-1:end] == ["--port", "4321"] && !("--stdio" in cmd.exec)
    env = env_dict(cmd)
    @test length(tcp.connection_token) == 36 && env["COPILOT_CONNECTION_TOKEN"] == tcp.connection_token
    @test env["COPILOT_RUNTIME_PROCESS_FILE_LOGGING"] == "1"
    @test !("--port" in _runtime_command(CopilotClient(; runtime=for_spawned_tcp(; path="/c"))).exec)
    @test CopilotClient(; runtime=for_spawned_tcp(; connection_token="secret")).connection_token == "secret"

    from_env = CopilotClient(; runtime=for_spawned_stdio(; env=Dict("COPILOT_CLI_PATH" => "/from/env")))
    @test _runtime_command(from_env).exec[1] == "/from/env"
    @test from_env.runtime_source == :environment
    err = caught(() -> CopilotSDK._open_transport(CopilotClient(; runtime=for_spawned_stdio(; path="/no/such/copilot"))))
    @test err isa ErrorException && occursin("Copilot CLI not found at /no/such/copilot", err.msg)

    rt = for_inprocess(; base_directory="/b", session_idle_timeout=9)
    inproc = CopilotClient(; runtime=rt, github_token="tok", log_level="debug")
    args, env = withenv("GITHUB_COPILOT_INTEGRATION_ID" => "integ") do
        _inprocess_options(inproc, rt)
    end
    @test args == ["--log-level", "debug", "--auth-token-env", "COPILOT_SDK_AUTH_TOKEN", "--no-auto-login",
                   "--session-idle-timeout", "9", "--cli-login-sync-integration-id=integ"]
    @test env["COPILOT_HOME"] == "/b" && env["COPILOT_CACHE_HOME"] == joinpath("/b", "cache")
    @test env["COPILOT_SDK_AUTH_TOKEN"] == "tok" && haskey(env, "PATH")
end

@testset "connect handshake parameters" begin
    rt = MockRuntime()
    client = CopilotClient(; streams=client_streams(rt), github_client_id="cid", github_client_secret="sec",
                           client_info=(; application_name="app", application_version="1.0", integration_name=""))
    start!(client)
    params = next_call(rt, "connect")["params"]
    @test params["githubClientId"] == "cid" && params["githubClientSecret"] == "sec"
    @test params["clientInfo"] == Dict("editorName" => "app", "editorVersion" => "1.0")
    @test !haskey(params, "token")
    stop!(client)
    shutdown(rt)

    rt = MockRuntime()
    rt.handlers["connect"] = p -> throw(RpcError(-32601, "Unhandled method connect"))
    client = CopilotClient(; streams=client_streams(rt), github_client_id="cid")
    err = caught(() -> start!(client))
    @test err isa ErrorException && occursin("does not support GitHub OAuth", err.msg)
    shutdown(rt)
end

@testset "\$/cancelRequest" begin
    rt, client = connected_client()
    started, observed = Channel{Any}(1), Channel{Any}(1)
    register_request_handler!(client, "slow.cancellable"; cancellable=true) do params
        put!(started, true)
        timedwait(request_cancelled, 5.0)
        put!(observed, request_cancelled())
        "late"
    end
    reply = Channel{Any}(1)
    @lock rt.write_lock rt.pending[77] = reply
    CopilotSDK.write_frame(rt.to_client, JsonDict("jsonrpc" => "2.0", "id" => 77, "method" => "slow.cancellable",
                                                  "params" => JsonDict()))
    take_within(started)
    notify_client(rt, "\$/cancelRequest", JsonDict("id" => 77))
    msg = take_within(reply)
    @test msg["error"]["code"] == -32800 && msg["error"]["message"] == "Request cancelled"
    @test take_within(observed) === true

    register_request_handler!(client, "slow.plain", params -> (take_within(started); "done"))
    reply = Channel{Any}(1)
    @lock rt.write_lock rt.pending[78] = reply
    CopilotSDK.write_frame(rt.to_client, JsonDict("jsonrpc" => "2.0", "id" => 78, "method" => "slow.plain",
                                                  "params" => JsonDict()))
    notify_client(rt, "\$/cancelRequest", JsonDict("id" => 78))
    notify_client(rt, "\$/cancelRequest", JsonDict("id" => 9999))
    put!(started, true)
    @test take_within(reply)["result"] == "done"

    rt.handlers["session.sendAndWait"] = p -> (sleep(3); JsonDict())
    @test_throws CopilotTimeoutError rpc(client, "session.sendAndWait", JsonDict("sessionId" => "s"); timeout=0.2)
    cancel = next_call(rt, "\$/cancelRequest")
    @test cancel["params"]["id"] isa Integer && !haskey(cancel, "id")
    @test isempty(client.conn.pending)

    rt.handlers["slow.other"] = p -> (sleep(0.5); JsonDict("late" => true))
    @test_throws CopilotTimeoutError rpc(client, "slow.other"; timeout=0.1)
    @test ping(client, "after")["message"] == "after"
    seen = String[]
    while isready(rt.received)
        push!(seen, get(take!(rt.received), "method", ""))
    end
    @test !("\$/cancelRequest" in seen)
    sleep(0.6)
    @test isempty(client.conn.pending) && ping(client, "still")["message"] == "still"
    stop!(client)
    shutdown(rt)
end

@testset "in-process receive handoff" begin
    cond = Base.AsyncCondition()
    key = UInt(0x7fff_0000)
    @lock CopilotSDK._FFI_SLOTS_LOCK CopilotSDK._FFI_SLOTS[key] = CopilotSDK._FfiSlot(UInt8[], cond.handle)
    cb = @cfunction(CopilotSDK._ffi_outbound, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t))
    chunks = [Vector{UInt8}("chunk$i;") for i in 1:400]
    writers = [Threads.@spawn(for c in chunks[j:4:end]
                   ccall(cb, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t), Ptr{Cvoid}(key), c, length(c))
               end) for j in 1:4]
    foreach(wait, writers)
    wait(cond)
    got = split(String(CopilotSDK._ffi_take!(key)), ';'; keepempty=false)
    @test sort(got) == sort(["chunk$i" for i in 1:400])
    @test isempty(CopilotSDK._ffi_take!(key))
    ccall(cb, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t), Ptr{Cvoid}(key + 1), chunks[1], 7)
    ccall(cb, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t), Ptr{Cvoid}(key), C_NULL, 0)
    @test isempty(CopilotSDK._ffi_take!(key))
    @lock CopilotSDK._FFI_SLOTS_LOCK delete!(CopilotSDK._FFI_SLOTS, key)
    close(cond)
    @test_throws ErrorException CopilotSDK.FfiRuntimeHost("/no/such/runtime.node")
end

@testset "external TCP runtime" begin
    server = listen(IPv4(127, 0, 0, 1), 0)
    port = Int(getsockname(server)[2])
    seen, _ = serve_runtime(server; token="s3cret")

    client = CopilotClient(; runtime=for_tcp("127.0.0.1", port; connection_token="s3cret"), request_timeout=10)
    start!(client)
    connect = take_within(seen)
    @test connect["method"] == "connect" && connect["params"]["token"] == "s3cret"
    @test runtime_port(client) == port
    @test ping(client, "over tcp")["message"] == "over tcp"

    err = caught(() -> rpc(client, "drop"))
    @test err isa ConnectionClosedError
    err = caught(() -> ping(client, "again"))
    @test err isa ConnectionClosedError
    start!(client)
    @test ping(client, "reconnected")["message"] == "reconnected"
    methods_seen(seen)
    @test isempty(stop!(client))
    sleep(0.2)
    @test !("runtime.shutdown" in methods_seen(seen))

    wrong = CopilotClient(; runtime=for_tcp("127.0.0.1", port; connection_token="nope"))
    err = caught(() -> start!(wrong))
    @test err isa RpcError && err.code == -32002
    close(server)

    closed = listen(IPv4(127, 0, 0, 1), 0)
    unused = Int(getsockname(closed)[2])
    close(closed)
    err = caught(() -> start!(CopilotClient(; runtime=for_tcp("127.0.0.1", unused))))
    @test err isa ErrorException && occursin("Failed to connect to CLI server at 127.0.0.1:$unused", err.msg)
end

@testset "spawned stdio lifecycle" begin
    @testset "runtime exit fails pending requests and start! replaces it" begin
        client = CopilotClient(; runtime=fake_stdio("exit_on_ping"), request_timeout=60)
        start!(client)
        first = client.transport.process
        err = caught(() -> ping(client, "boom"))
        @test err isa ConnectionClosedError
        @test occursin("CLI process exited with code 3", err.message)
        @test occursin("fatal: runtime crashed", err.message)
        @test occursin("fatal: runtime crashed", runtime_stderr(client))
        err = caught(() -> get_status(client))
        @test err isa ConnectionClosedError && occursin("exited with code 3", err.message)
        @test client.transport.process === first
        start!(client)
        @test client.transport.process !== first
        @test get_status(client)["version"] == "fake"
        force_stop!(client)
    end

    @testset "stop! shuts the runtime down gracefully" begin
        log = tempname()
        client = withenv("FAKE_RUNTIME_LOG" => log) do
            c = CopilotClient(; runtime=fake_stdio("normal"), request_timeout=60)
            start!(c)
            c
        end
        proc = client.transport.process
        @test isempty(stop!(client))
        @test process_exited(proc) && proc.exitcode == 0 && proc.termsignal == 0
        lines = readlines(log)
        @test "runtime.shutdown" in lines && occursin("--stdio", lines[1])
        @test client.conn === nothing
        @test get_status(client)["version"] == "fake"
        stop!(client)
    end

    @testset "force_stop! kills without cleanup and fails pending requests" begin
        log = tempname()
        client = withenv("FAKE_RUNTIME_LOG" => log) do
            c = CopilotClient(; runtime=fake_stdio("hang"), request_timeout=60)
            start!(c)
            c
        end
        proc = client.transport.process
        pending = Threads.@spawn caught(() -> ping(client, "never answered"))
        timedwait(() -> "ping" in readlines(log), 30.0)
        force_stop!(client)
        @test fetch(pending) isa ConnectionClosedError
        @test process_exited(proc) && proc.termsignal == Base.SIGKILL
        @test !("runtime.shutdown" in readlines(log))
    end

    @testset "stop! terminates a child that ignores stdin EOF" begin
        saved = CopilotSDK.GRACEFUL_EXIT_TIMEOUT[]
        CopilotSDK.GRACEFUL_EXIT_TIMEOUT[] = 0.5
        try
            client = CopilotClient(; runtime=fake_stdio("hang"), request_timeout=60)
            start!(client)
            proc = client.transport.process
            @test isempty(stop!(client))
            @test process_exited(proc) && proc.termsignal == Base.SIGTERM
        finally
            CopilotSDK.GRACEFUL_EXIT_TIMEOUT[] = saved
        end
    end
end

@testset "spawned TCP lifecycle" begin
    log = tempname()
    client = withenv("FAKE_RUNTIME_LOG" => log) do
        c = CopilotClient(; runtime=fake_tcp("normal"), request_timeout=60)
        start!(c)
        c
    end
    @test runtime_port(client) isa Int && runtime_port(client) > 0
    @test ping(client, "tcp")["message"] == "tcp"
    proc = client.transport.process
    @test isempty(stop!(client))
    @test process_exited(proc)
    @test "runtime.shutdown" in readlines(log) && !occursin("--stdio", readlines(log)[1])
    @test runtime_port(client) === nothing

    client = CopilotClient(; runtime=fake_tcp("exit_on_ping"), request_timeout=60)
    start!(client)
    err = caught(() -> ping(client, "boom"))
    @test err isa ConnectionClosedError && occursin("CLI process exited with code 3", err.message)
    @test occursin("fatal: runtime crashed", err.message)
    force_stop!(client)

    err = caught(() -> start!(CopilotClient(; runtime=fake_tcp("exit_early"))))
    @test err isa ErrorException
    @test occursin("CLI process exited before announcing port (exit code 3)", err.msg)
    @test occursin("stub boom", err.msg)

    path, args = fake_runtime("never_announce")
    cmd = _runtime_command(CopilotClient(; runtime=for_spawned_tcp(; path, args)); check=true)
    proc, _, out, errpipe = CopilotSDK._spawn(cmd; stdio=false)
    tail = CopilotSDK._drain!(CopilotSDK._OutputTail(), errpipe)
    err = caught(() -> CopilotSDK._await_port(proc, out, tail; timeout=8.0))
    @test err isa ErrorException && occursin("Timeout waiting for CLI server to start", err.msg)
    @test occursin("startup failed", err.msg)
    @test CopilotSDK._terminate(proc; grace=2.0)
end

@testset "runtime download" begin
    plat = runtime_platform()
    @test plat in keys(CopilotSDK.RUNTIME_SHA256)
    @test bundle_path("package/prebuilds/$plat/runtime.node", plat) == "runtime.node"
    @test bundle_path("package/prebuilds/$plat/copilot-runtime", plat) == "copilot-runtime"
    @test bundle_path("package/prebuilds/other-x64/runtime.node", plat) === nothing
    @test bundle_path("package/schemas/api.schema.json", plat) == "schemas/api.schema.json"
    for skipped in ["package/cli-main.js", "package/copilot", "package/prebuilds/$plat/copilot-voice",
                    "package/prebuilds/$plat/copilot-voice-assets.abc/lib.dylib", "package/prebuilds/$plat/cli-native.node",
                    "package/prebuilds/$plat/mediaremote-adapter/LICENSE", "package/tree-sitter-x.wasm",
                    "Computer Use.app/Contents/PkgInfo", "package", "package/webview/x.node"]
        @test bundle_path(skipped, plat) === nothing
    end
    @test_throws ErrorException bundle_path("package/../evil", plat)
    @test_throws ErrorException bundle_path("package/a\\b", plat)

    @test runtime_download_url("1.0.122-1", "a.tgz") ==
          "https://github.com/github/copilot-cli/releases/download/v1.0.122-1/a.tgz"
    @test runtime_download_url("1.2.3-unstable.r4.gabcdef0", "a.tgz") ==
          "https://github.com/github/copilot-sdk/releases/download/runtime-1.2.3-unstable.r4.gabcdef0/a.tgz"
    withenv("COPILOT_CLI_DOWNLOAD_BASE_URL" => "https://mirror.example/dl/") do
        @test runtime_download_url("1.0.0", "a.tgz") == "https://mirror.example/dl/v1.0.0/a.tgz"
    end

    root = mktempdir()
    src = joinpath(root, "src")
    files = Dict("package/prebuilds/$plat/$(CopilotSDK._wrapper_name())" => "#!/bin/sh\n",
                 "package/prebuilds/$plat/runtime.node" => "native", "package/schemas/a.json" => "{}",
                 "package/cli-main.js" => "cli", "package/prebuilds/other-x64/runtime.node" => "other")
    for (rel, content) in files
        mkpath(dirname(joinpath(src, rel)))
        write(joinpath(src, rel), content)
    end
    release = joinpath(root, "release", "v9.9.9")
    mkpath(release)
    asset = "github-copilot-9.9.9-$plat.tgz"
    tarball = joinpath(release, asset)
    open(tarball, "w") do io
        gz = GzipCompressorStream(io)
        Tar.create(src, gz)
        close(gz)
    end
    digest = bytes2hex(open(sha256, tarball))
    sums(d) = write(joinpath(release, "SHA256SUMS.txt"), "$d  $asset\n0000  junk\n")
    cache = joinpath(root, "cache")
    withenv("COPILOT_CLI_DOWNLOAD_BASE_URL" => "file://" * joinpath(root, "release"),
            "COPILOT_CLI_EXTRACT_DIR" => cache, "COPILOT_SKIP_CLI_DOWNLOAD" => nothing) do
        sums(digest)
        dir = download_runtime(; version="9.9.9")
        @test dir == joinpath(cache, "prebuilds", plat)
        wrapper = joinpath(dir, CopilotSDK._wrapper_name())
        @test read(wrapper, String) == "#!/bin/sh\n"
        Sys.iswindows() || @test Sys.isexecutable(wrapper)
        @test read(joinpath(dir, "runtime.node"), String) == "native"
        @test isfile(joinpath(dir, "schemas", "a.json")) && !ispath(joinpath(dir, "cli-main.js"))
        @test isfile(joinpath(dir, ".hostless-runtime-assets-v2"))
        @test cached_runtime("9.9.9") == dir
        @test sort(readdir(joinpath(cache, "prebuilds"))) == [plat]

        mv(tarball, tarball * ".moved")
        @test download_runtime(; version="9.9.9") == dir
        mv(tarball * ".moved", tarball)

        sums("0"^64)
        err = caught(() -> download_runtime(; version="9.9.9", force=true))
        @test err isa ErrorException && occursin("Checksum mismatch for $asset", err.msg)
        write(joinpath(release, "SHA256SUMS.txt"), "$digest  other.tgz\n")
        err = caught(() -> download_runtime(; version="9.9.9", force=true))
        @test err isa ErrorException && occursin("does not contain $asset", err.msg)
        @test cached_runtime("9.9.9") == dir

        withenv("COPILOT_SKIP_CLI_DOWNLOAD" => "true", "COPILOT_CLI_EXTRACT_DIR" => joinpath(root, "empty")) do
            err = caught(() -> download_runtime(; version="9.9.9"))
            @test err isa ErrorException && occursin("automatic downloads are disabled", err.msg)
        end
    end

    @test resolve_runtime_executable("/explicit", Dict("COPILOT_CLI_PATH" => "/env")) == ("/explicit", :explicit)
    @test resolve_runtime_executable(nothing, Dict("COPILOT_CLI_PATH" => "/env")) == ("/env", :environment)

    pkg = joinpath(root, "pkg")
    mkpath(joinpath(pkg, "prebuilds", plat))
    cli = joinpath(pkg, "copilot")
    write(cli, "cli")
    withenv("COPILOT_CLI_PATH" => cli) do
        @test_throws ErrorException resolve_runtime_library()
        write(joinpath(pkg, "prebuilds", plat, "runtime.node"), "lib")
        @test resolve_runtime_library() == (realpath(joinpath(pkg, "prebuilds", plat, "runtime.node")), cli, :environment)
        write(joinpath(pkg, "runtime.node"), "lib")
        @test resolve_runtime_library()[1] == realpath(joinpath(pkg, "runtime.node"))
        write(joinpath(pkg, CopilotSDK.ffi_library_name()), "lib")
        @test resolve_runtime_library()[1] == realpath(joinpath(pkg, CopilotSDK.ffi_library_name()))
    end
    write(cli, "")
    withenv("COPILOT_CLI_PATH" => cli) do
        err = caught(resolve_runtime_library)
        @test err isa ErrorException && occursin("non-empty CLI file", err.msg)
    end
end

end
