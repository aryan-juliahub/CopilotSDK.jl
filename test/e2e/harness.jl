# Drives upstream's replaying CAPI proxy (microsoft/copilot-sdk `test/harness`, MIT) and
# its recorded snapshots against the real runtime, mirroring `python/e2e/conftest.py`.

module E2E

using Test
using JSON
using Downloads
using CopilotSDK
using CopilotSDK: JsonDict

export E2EContext, e2e_file, e2e_test, e2e_session, e2e_client, exchanges, wait_for_exchanges,
       next_event, next_event_of_type, wait_for_condition, system_message, tool_names,
       DEFAULT_GITHUB_TOKEN, harness_root, write_work_file

const UPSTREAM_REPO = "https://github.com/microsoft/copilot-sdk"
# The last upstream commit that publishes `test/harness` and `test/snapshots`.
const UPSTREAM_COMMIT = "206b49eee92f37a6d5a69eeba16fa5b123b1ddd0"
const DEFAULT_GITHUB_TOKEN = "fake-token-for-e2e-tests"

enabled() = get(ENV, "COPILOT_SDK_E2E", "") in ("1", "true")

"""
    harness_root() -> String

The upstream `test/` directory (with `harness/` and `snapshots/`). Uses
`COPILOT_SDK_E2E_HARNESS_DIR`, else fetches the pinned commit into
`COPILOT_SDK_E2E_CACHE` (default `~/.cache/copilot-sdk-e2e`) and installs its npm deps.
"""
function harness_root()
    dir = get(ENV, "COPILOT_SDK_E2E_HARNESS_DIR", "")
    if isempty(dir)
        cache = get(ENV, "COPILOT_SDK_E2E_CACHE", joinpath(homedir(), ".cache", "copilot-sdk-e2e"))
        checkout = joinpath(cache, UPSTREAM_COMMIT[1:12])
        dir = joinpath(checkout, "test")
        isfile(joinpath(dir, "harness", "server.ts")) || fetch_harness(checkout)
    end
    isfile(joinpath(dir, "harness", "server.ts")) || error("No upstream harness at $dir")
    patch_harness(joinpath(dir, "harness", "replayingCapiProxy.ts"))
    isdir(joinpath(dir, "harness", "node_modules")) ||
        run(setenv(`npm ci --ignore-scripts --no-audit --no-fund`; dir=joinpath(dir, "harness")))
    return dir
end

# Newer runtimes send runtime notices as their own messages (a `<system_reminder>` user
# message, a `<mode_changed_notice>` developer message); the pinned snapshots recorded them
# inline, where the proxy strips them. Drop such notice-only messages the same way.
const COMPAT_PATCHES = [
    "strippedRuntimeNoticeOnly =\n      content === \"\" && containsRuntimeNotice(m.content);" =>
    "strippedRuntimeNoticeOnly =\n      content === \"\" &&\n      (containsRuntimeNotice(m.content) || /<system_reminder>/.test(m.content));",
    "  } else if (typeof m.content === \"string\") {\n    content = m.content;\n  }" =>
    "  } else if (m.role === \"developer\" && typeof m.content === \"string\") {\n    content = m.content;\n" *
    "    strippedRuntimeNoticeOnly =\n      normalizeUserMessage(m.content) === \"\" &&\n" *
    "      (containsRuntimeNotice(m.content) || /<system_reminder>/.test(m.content));\n" *
    "  } else if (typeof m.content === \"string\") {\n    content = m.content;\n  }",
]

function patch_harness(file)
    src = read(file, String)
    for (from, to) in COMPAT_PATCHES
        occursin(to, src) && continue
        occursin(from, src) || error("Upstream harness changed; cannot apply the replay compat patch to $file")
        src = replace(src, from => to)
    end
    write(file, src)
end

function fetch_harness(checkout)
    mkpath(checkout)
    git(args...) = run(setenv(`git $args`; dir=checkout))
    isdir(joinpath(checkout, ".git")) || git("init", "-q")
    success(setenv(`git remote get-url origin`; dir=checkout)) || git("remote", "add", "origin", UPSTREAM_REPO)
    git("config", "core.sparseCheckout", "true")
    write(joinpath(checkout, ".git", "info", "sparse-checkout"), "test/\n")
    git("fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", UPSTREAM_COMMIT)
    git("checkout", "-q", "FETCH_HEAD")
    return checkout
end

mutable struct CapiProxy
    process::Base.Process
    url::String
    connect_url::String
    ca_file::String
end

function start_proxy(root)
    server = joinpath(root, "harness", "server.ts")
    tsx = joinpath(root, "harness", "node_modules", ".bin", Sys.iswindows() ? "tsx.cmd" : "tsx")
    out = Pipe()
    proc = run(pipeline(setenv(`$tsx $server`; dir=dirname(server)); stdout=out, stderr=stderr); wait=false)
    close(out.in)
    while true
        eof(out) && (kill(proc); error("Replay proxy exited before announcing its URL"))
        line = readline(out)
        m = match(r"Listening: (http://\S+)\s+(\{.*\})\s*$", line)
        m === nothing && continue
        meta = JSON.parse(m[2])
        errormonitor(@async while !eof(out); readline(out); end)
        return CapiProxy(proc, m[1], meta["connectProxyUrl"], meta["caFilePath"])
    end
end

function http(method, url; body=nothing, timeout=Inf)
    out = IOBuffer()
    input = body === nothing ? nothing : IOBuffer(JSON.json(body))
    headers = body === nothing ? Pair{String,String}[] : ["Content-Type" => "application/json"]
    resp = Downloads.request(url; method, input, output=out, headers, timeout, throw=false,
                             downloader=Downloads.Downloader())
    resp isa Downloads.Response || throw(resp)
    text = String(take!(out))
    200 <= resp.status < 300 || error("$method $url failed: HTTP $(resp.status): $text")
    return text
end

configure!(p::CapiProxy, file, work_dir) =
    http("POST", p.url * "/config"; body=Dict("filePath" => file, "workDir" => work_dir, "replayOnly" => true))
set_copilot_user!(p::CapiProxy, token, response) =
    http("POST", p.url * "/copilot-user-config"; body=Dict("token" => token, "response" => response))
exchanges(p::CapiProxy) = JSON.parse(http("GET", p.url * "/exchanges"))

function stop_proxy(p::CapiProxy)
    try
        http("POST", p.url * "/stop?skipWritingCache=true"; timeout=10)
    catch
    end
    timedwait(() -> process_exited(p.process), 10.0) == :ok || kill(p.process)
    return nothing
end

function proxy_env(p::CapiProxy)
    no_proxy = "127.0.0.1,localhost,::1"
    return Dict("HTTP_PROXY" => p.connect_url, "HTTPS_PROXY" => p.connect_url,
                "http_proxy" => p.connect_url, "https_proxy" => p.connect_url,
                "NO_PROXY" => no_proxy, "no_proxy" => no_proxy,
                "NODE_EXTRA_CA_CERTS" => p.ca_file, "SSL_CERT_FILE" => p.ca_file,
                "REQUESTS_CA_BUNDLE" => p.ca_file, "CURL_CA_BUNDLE" => p.ca_file,
                "GIT_SSL_CAINFO" => p.ca_file,
                "GH_TOKEN" => "", "GITHUB_TOKEN" => "", "GH_ENTERPRISE_TOKEN" => "",
                "GITHUB_ENTERPRISE_TOKEN" => "")
end

inprocess() = lowercase(get(ENV, "COPILOT_SDK_DEFAULT_CONNECTION", "")) in ("", "inprocess")

mutable struct E2EContext
    file::String
    root::String
    cli_path::String
    home_dir::String
    work_dir::String
    proxy::CapiProxy
    client::Union{Nothing,CopilotClient}
    inprocess::Bool
    extra_clients::Vector{CopilotClient}
end

"""
    E2EContext(file; inprocess, cli_args, client=true)

One replay proxy, temp home/work dirs and a shared client for a test file, whose
snapshots live in `snapshots/<file>/`.
"""
function E2EContext(file::AbstractString; inprocess::Bool=inprocess(), cli_args=String[], client::Bool=true)
    root = harness_root()
    cli = joinpath(download_runtime(), CopilotSDK._wrapper_name())
    home = realpath(mktempdir(; prefix="copilot-test-config-", cleanup=false))
    work = realpath(mktempdir(; prefix="copilot-test-work-", cleanup=false))
    proxy = start_proxy(root)
    ctx = E2EContext(String(file), root, cli, home, work, proxy, nothing, inprocess && isempty(cli_args),
                     CopilotClient[])
    set_copilot_user!(proxy, DEFAULT_GITHUB_TOKEN,
                      Dict("login" => "e2e-test-user", "id" => 12345, "copilot_plan" => "individual_pro",
                           "endpoints" => Dict("api" => proxy.url,
                                               "telemetry" => "https://sdk-hydro-collector.example.com"),
                           "analytics_tracking_id" => "e2e-test-tracking-id"))
    client && (ctx.client = e2e_client(ctx; cli_args))
    return ctx
end

"""
    runtime_env(ctx) -> Dict

The isolated environment the runtime runs with: proxy routing, temp home and a fake token.
"""
function runtime_env(ctx::E2EContext)
    env = Dict{String,String}(ENV)
    merge!(env, proxy_env(ctx.proxy))
    merge!(env, Dict("COPILOT_API_URL" => ctx.proxy.url, "COPILOT_DEBUG_GITHUB_API_URL" => ctx.proxy.url,
                     "COPILOT_HOME" => ctx.home_dir, "COPILOT_CACHE_HOME" => joinpath(ctx.home_dir, "cache"),
                     "COPILOT_CLI_PATH" => ctx.cli_path, "COPILOT_HMAC_KEY" => "", "CAPI_HMAC_KEY" => "",
                     "COPILOT_SDK_AUTH_TOKEN" => DEFAULT_GITHUB_TOKEN, "GH_CONFIG_DIR" => ctx.home_dir,
                     "GH_TOKEN" => DEFAULT_GITHUB_TOKEN, "GITHUB_TOKEN" => DEFAULT_GITHUB_TOKEN,
                     "XDG_CONFIG_HOME" => ctx.home_dir, "XDG_STATE_HOME" => ctx.home_dir,
                     "COPILOT_MCP_APPS" => "true", "MCP_APPS" => "true"))
    return env
end

"""
    e2e_client(ctx; inprocess=ctx.inprocess, env=Dict(), cli_args=String[], kwargs...) -> CopilotClient

A client whose runtime is routed through the replay proxy. `env` adds to the runtime
environment; other keywords go to `CopilotClient`. The client is started.
"""
function e2e_client(ctx::E2EContext; inprocess::Bool=ctx.inprocess, env=Dict{String,String}(),
                    cli_args=String[], start::Bool=true, github_token=DEFAULT_GITHUB_TOKEN,
                    base_directory=ctx.home_dir, kwargs...)
    renv = merge(runtime_env(ctx), Dict{String,String}(string(k) => string(v) for (k, v) in env))
    client = if inprocess && isempty(cli_args)
        c = CopilotClient(; runtime=for_inprocess(; base_directory), github_token, request_timeout=120, kwargs...)
        c.extras[:e2e_env] = renv
        c
    else
        CopilotClient(; runtime=for_spawned_stdio(; path=ctx.cli_path, args=cli_args, env=renv,
                                                   working_directory=ctx.work_dir, base_directory),
                      github_token, request_timeout=120, kwargs...)
    end
    start && e2e_start!(client)
    ctx.client === nothing || push!(ctx.extra_clients, client)
    return client
end

"""
    e2e_start!(client)

Start a client made by `e2e_client`; an in-process runtime snapshots `ENV` at start.
"""
function e2e_start!(client::CopilotClient)
    env = get(client.extras, :e2e_env, nothing)
    env === nothing && return start!(client)
    pairs = [k => v for (k, v) in env]
    return withenv(() -> start!(client), pairs...)
end

"""
    e2e_session(ctx, client=ctx.client; kwargs...) -> CopilotSession

`create_session` with the context's work directory as the working directory.
"""
function e2e_session(ctx::E2EContext, client::CopilotClient=ctx.client; kwargs...)
    haskey(kwargs, :working_directory) || haskey(kwargs, :cloud) ||
        return create_session(client; working_directory=ctx.work_dir, kwargs...)
    return create_session(client; kwargs...)
end

function disconnect_sessions(ctx::E2EContext)
    for client in [ctx.client; ctx.extra_clients]
        client === nothing && continue
        for s in collect(values(client.sessions))
            try
                disconnect(s)
            catch err
                @warn "E2E: failed to disconnect session" exception = err
            end
        end
    end
end

function clean_dir(dir)
    mkpath(dir)
    for item in readdir(dir; join=true)
        rm(item; recursive=true, force=true)
    end
end

snapshot_path(ctx::E2EContext, name) =
    joinpath(ctx.root, "snapshots", ctx.file, lowercase(replace(name, r"[^a-zA-Z0-9]" => "_")) * ".yaml")

# Runtimes after 1.0.99 read the model catalog from `/meta`; serve the snapshot's `/models`.
function serve_meta_catalog!(p::CapiProxy)
    models = JSON.parse(http("GET", p.url * "/models"))
    http("POST", p.url * "/meta-response-config"; body=Dict("statusCode" => 200, "body" => Dict("models" => models)))
end

function configure_for_test(ctx::E2EContext, name)
    disconnect_sessions(ctx)
    path = snapshot_path(ctx, name)
    configure!(ctx.proxy, path, ctx.work_dir)
    serve_meta_catalog!(ctx.proxy)
    clean_dir(ctx.work_dir)
    ctx.inprocess || clean_dir(ctx.home_dir)
    return path
end

"""
    e2e_test(f, ctx, name)

Run `f()` as a testset named `name` after pointing the proxy at the snapshot
`snapshots/<file>/<name>.yaml`; open sessions are disconnected afterwards.
"""
function e2e_test(f, ctx::E2EContext, name::AbstractString)
    @testset "$name" begin
        configure_for_test(ctx, name)
        try
            f()
        finally
            disconnect_sessions(ctx)
            for c in ctx.extra_clients
                try
                    force_stop!(c)
                catch
                end
            end
            empty!(ctx.extra_clients)
        end
    end
end

function teardown(ctx::E2EContext)
    disconnect_sessions(ctx)
    for c in [ctx.extra_clients; something(ctx.client, CopilotClient[])]
        c isa CopilotClient || continue
        try
            stop!(c)
        catch err
            @warn "E2E: client stop failed" exception = err
        end
    end
    stop_proxy(ctx.proxy)
    rm(ctx.home_dir; recursive=true, force=true)
    rm(ctx.work_dir; recursive=true, force=true)
    return nothing
end

"""
    e2e_file(f, file; kwargs...)

A testset for one upstream E2E file. `f(ctx)` gets a fresh [`E2EContext`](@ref).
"""
function e2e_file(f, file::AbstractString; title=file, kwargs...)
    @testset "$title" begin
        ctx = E2EContext(file; kwargs...)
        try
            f(ctx)
        finally
            teardown(ctx)
        end
    end
end

exchanges(ctx::E2EContext) = exchanges(ctx.proxy)

"""
    wait_for_exchanges(ctx, n=1; timeout=120) -> Vector

Poll the proxy until it has seen at least `n` model requests.
"""
function wait_for_exchanges(ctx::E2EContext, n::Integer=1; timeout=120.0)
    deadline = time() + timeout
    while true
        ex = exchanges(ctx)
        length(ex) >= n && return ex
        time() > deadline && error("Timed out waiting for $n chat completion request(s)")
        sleep(0.1)
    end
end

function system_message(exchange)
    for m in exchange["request"]["messages"]
        m["role"] == "system" && return string(m["content"])
    end
    return ""
end

tool_names(exchange) = [t["function"]["name"] for t in get(exchange["request"], "tools", Any[])]

"""
    EventWaiter

The next session event matching a predicate, subscribed before the triggering call.
`fetch(w)` waits for it (throwing on timeout or on a session error when asked).
"""
struct EventWaiter
    channel::Channel{Any}
    unsubscribe::Any
    timeout::Float64
end

function next_event(pred, session::CopilotSession; timeout=60.0, fail_on_error::Bool=false)
    ch = Channel{Any}(1)
    lk = ReentrantLock()
    unsub = on(session) do ev
        @lock lk begin
            isready(ch) && return
            if pred(ev)
                put!(ch, ev)
            elseif fail_on_error && ev.type == "session.error"
                put!(ch, ErrorException(string(get(ev.data, "message", "session error"))))
            end
        end
    end
    return EventWaiter(ch, unsub, Float64(timeout))
end

next_event_of_type(session, type; timeout=60.0) =
    next_event(ev -> ev.type == type, session; timeout, fail_on_error=type != "session.error")

function Base.fetch(w::EventWaiter)
    try
        timedwait(() -> isready(w.channel), w.timeout) == :ok || error("Timed out waiting for event")
        v = take!(w.channel)
        v isa Exception && throw(v)
        return v
    finally
        w.unsubscribe()
    end
end
Base.close(w::EventWaiter) = w.unsubscribe()

function wait_for_condition(cond; timeout=120.0, interval=0.1, message="Timed out waiting for condition.")
    deadline = time() + timeout
    while time() < deadline
        cond() && return nothing
        sleep(interval)
    end
    cond() && return nothing
    error(message)
end

write_work_file(ctx::E2EContext, name, content) = (p = joinpath(ctx.work_dir, name); mkpath(dirname(p)); write(p, content); p)

end # module
