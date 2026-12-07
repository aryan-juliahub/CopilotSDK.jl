const SDK_PROTOCOL_VERSION = 4
const MIN_PROTOCOL_VERSION = 4

const RUNTIME_SHUTDOWN_TIMEOUT = Ref(10.0)
const GRACEFUL_EXIT_TIMEOUT = Ref(10.0)
const PROCESS_EXIT_TIMEOUT = Ref(5.0)

"""
    SessionCallbacks

Per-session callbacks registered from `create_session`/`resume_session` options.
"""
Base.@kwdef mutable struct SessionCallbacks
    hooks::Any = nothing
    elicitation::Any = nothing
    mcp_auth::Any = nothing
    exit_plan_mode::Any = nothing
    auto_mode_switch::Any = nothing
    auto_mode_recovery::Bool = false
    shell_authentication::Any = nothing
    commands::Dict{String,Any} = Dict{String,Any}()
    transforms::Dict{String,Any} = Dict{String,Any}()
    skill_provider::Any = nothing
    memory_store::Any = nothing
    bearer_token_providers::Dict{String,Any} = Dict{String,Any}()
    github_token_registration::Union{Nothing,String} = nothing
    canvas_handler::Any = nothing
    session_fs_factory::Any = nothing
    session_fs_provider::Any = nothing
    open_canvases::Dict{String,Any} = Dict{String,Any}()
    managed_settings_enabled::Bool = false
    server_send_and_wait::Bool = true
    set_tools_lock::ReentrantLock = ReentrantLock()
end

"""
    CopilotClient(; runtime=for_default(), mode="coding-agent", github_token=nothing,
                    use_logged_in_user=nothing, log_level=nothing, github_client_id=nothing,
                    github_client_secret=nothing, telemetry=nothing, client_info=nothing,
                    request_timeout=nothing, cli_path=nothing, cli_args=String[], cwd=nothing,
                    env=nothing, streams=nothing)

A connection to a Copilot runtime.

`runtime` says how to reach it (a [`RuntimeConnection`](@ref)). The default is
[`for_default`](@ref): the runtime's native library loaded in this process,
unless `COPILOT_SDK_DEFAULT_CONNECTION=stdio`. Passing any of the older
`cli_path`, `cli_args`, `cwd` or `env` keywords selects a spawned stdio runtime
with those settings instead.

- `mode`: `"coding-agent"` or `"empty"`. Empty mode sets `COPILOT_DISABLE_KEYTAR`
  and needs explicit storage (`base_directory` on the connection, or an attached runtime).
- `github_token`: passed to the runtime via `COPILOT_SDK_AUTH_TOKEN`.
- `use_logged_in_user`: allow the runtime's stored login; defaults to `true`
  when no `github_token` is given.
- `log_level`: forwarded as `--log-level`.
- `github_client_id`, `github_client_secret`: a GitHub OAuth app for runtime-managed
  sign-in, sent on the `connect` handshake.
- `telemetry`: OpenTelemetry settings (`otlp_endpoint`, `otlp_protocol`, `file_path`,
  `exporter_type`, `source_name`, `capture_content`) exported to the runtime's environment.
- `client_info`: the integrating application (`application_name`, `application_version`,
  `integration_name`, `integration_version`), sent on `connect`.
- `request_timeout`: default timeout in seconds for every RPC (`nothing` waits forever).
- `streams`: a `(read_io, write_io)` pair to use instead of any runtime, e.g. a test double.
- `session_fs`: route session storage through your own filesystem: `(; initial_working_directory,
  session_state_path, conventions="posix"|"windows", capabilities=(; read_file_range, sqlite, binary))`.
  Each session then needs `state=(; create_session_fs_provider=session -> provider)`. See
  [`SessionFsProvider`](@ref).
- `resolve_session_fs_provider`: `session_id -> provider` for storage requests about sessions this
  client has not opened.
- `entra`: Microsoft Entra configuration for host sign-in (see [`EntraAuthConfig`](@ref)).
- `installation_confirmation_handler`: `request -> response` deciding runtime installations.
- `request_handler`: a [`CopilotRequestHandler`](@ref) that performs the runtime's model HTTP requests.
- `on_list_models`: `() -> Vector` overriding [`list_models`](@ref).
- `on_github_telemetry`: `notification -> nothing`, receives forwarded GitHub telemetry events.

An attached runtime ([`for_tcp`](@ref)) rejects `github_token`,
`use_logged_in_user`, `telemetry` and `log_level`: configure those on the server.
"""
mutable struct CopilotClient
    runtime::Union{Nothing,RuntimeConnection}
    mode::String
    github_token::Union{Nothing,String}
    log_level::Union{Nothing,String}
    use_logged_in_user::Bool
    github_client_id::Union{Nothing,String}
    github_client_secret::Union{Nothing,String}
    telemetry::Union{Nothing,Dict{String,Any}}
    client_info::Union{Nothing,Dict{String,Any}}
    connection_token::Union{Nothing,String}
    streams::Union{Nothing,Tuple{IO,IO}}
    request_timeout::Union{Nothing,Float64}
    transport::Union{Nothing,RuntimeTransport}
    runtime_source::Union{Nothing,Symbol}
    conn::Union{Nothing,JsonRpcConnection}
    sessions::Dict{String,Any}
    lock::ReentrantLock
    start_lock::ReentrantLock
    stopping::Bool
    request_handlers::Dict{String,Any}
    notification_handlers::Dict{String,Vector{Any}}
    lifecycle_handlers::Vector{Any}
    protocol_version::Union{Nothing,Int}
    session_fs::Union{Nothing,Dict{String,Any}}
    resolve_session_fs_provider::Any
    entra::Any
    installation_confirmation_handler::Any
    copilot_request_handler::Any
    on_list_models::Any
    on_github_telemetry::Any
    github_token_providers::Dict{String,Any}
    shell_auth_pending::Dict{Tuple{String,String},Any}
    extras::Dict{Symbol,Any}
end

_optdict(x) = x === nothing ? nothing : Dict{String,Any}(string(k) => v for (k, v) in pairs(x))

function CopilotClient(; runtime::Union{Nothing,RuntimeConnection}=nothing, mode="coding-agent",
                       github_token=nothing, use_logged_in_user=nothing, log_level=nothing,
                       github_client_id=nothing, github_client_secret=nothing, telemetry=nothing,
                       client_info=nothing, request_timeout=nothing, cli_path=nothing, cli_args=String[],
                       cwd=nothing, env=nothing, streams=nothing, session_fs=nothing,
                       resolve_session_fs_provider=nothing, entra=nothing,
                       installation_confirmation_handler=nothing, request_handler=nothing,
                       on_list_models=nothing, on_github_telemetry=nothing)
    mode in ("coding-agent", "empty") || throw(ArgumentError("mode must be \"coding-agent\" or \"empty\""))
    legacy = cli_path !== nothing || !isempty(cli_args) || cwd !== nothing || env !== nothing
    runtime !== nothing && (legacy || streams !== nothing) &&
        throw(ArgumentError("pass either `runtime` or the `cli_path`/`cli_args`/`cwd`/`env`/`streams` keywords, not both"))
    if runtime === nothing && streams === nothing
        runtime = legacy ? for_spawned_stdio(; path=cli_path, args=cli_args, env, working_directory=cwd) : for_default()
    end
    runtime === nothing || _validate(runtime)
    if runtime isa TcpRuntimeConnection
        given = [name for (name, v) in ("github_token" => github_token, "use_logged_in_user" => use_logged_in_user,
                                        "telemetry" => telemetry, "log_level" => log_level) if v !== nothing]
        isempty(given) ||
            throw(ArgumentError("Cannot configure runtime startup options for an attached runtime: " * join(given, ", ")))
    end
    blank(s) = s !== nothing && isempty(strip(s))
    if (github_client_secret !== nothing && github_client_id === nothing) || blank(github_client_id) || blank(github_client_secret)
        throw(ArgumentError("GitHub OAuth requires a non-blank client ID and, if supplied, a non-blank client secret"))
    end
    if mode == "empty" && runtime isa OwnedRuntimeConnection && runtime.base_directory === nothing
        throw(ArgumentError("CopilotClient(mode=\"empty\") requires a base_directory on the runtime connection " *
                            "or an attached runtime; empty mode won't fall back to ~/.copilot"))
    end
    token = runtime isa SpawnedTcpRuntimeConnection ? something(runtime.connection_token, string(uuid4())) :
            runtime isa TcpRuntimeConnection ? runtime.connection_token : nothing
    client = CopilotClient(runtime, String(mode), _optstr(github_token), _optstr(log_level),
                           something(use_logged_in_user, github_token === nothing),
                           _optstr(github_client_id), _optstr(github_client_secret), _optdict(telemetry),
                           _optdict(client_info), token,
                           streams === nothing ? nothing : (streams[1], streams[2]),
                           request_timeout === nothing ? nothing : Float64(request_timeout),
                           nothing, nothing, nothing, Dict{String,Any}(), ReentrantLock(), ReentrantLock(), false,
                           Dict{String,Any}(), Dict{String,Vector{Any}}(), Any[], nothing,
                           _session_fs_config(session_fs), resolve_session_fs_provider, entra,
                           installation_confirmation_handler, request_handler, on_list_models,
                           on_github_telemetry, Dict{String,Any}(), Dict{Tuple{String,String},Any}(),
                           Dict{Symbol,Any}())
    _register_session_callbacks!(client)
    _register_global_callbacks!(client)
    return client
end

"""
    CopilotSession

A conversation with the runtime, created by [`create_session`](@ref) or
[`resume_session`](@ref). `session.session_id` is its id.
"""
mutable struct CopilotSession
    client::CopilotClient
    session_id::String
    tools::Dict{String,Tool}
    permission_handler::Any
    user_input_handler::Any
    subscriptions::Vector{Tuple{Int,Union{Nothing,String},Any}}
    next_subscription::Int
    lock::ReentrantLock
    pending_tools::Set{String}
    disconnected::Bool
    workspace_path::Union{Nothing,String}
    capabilities::Any
    callbacks::Any
end

Base.show(io::IO, s::CopilotSession) = print(io, "CopilotSession(\"", s.session_id, "\")")
Base.show(io::IO, c::CopilotClient) =
    print(io, "CopilotClient(", c.conn === nothing ? "stopped" : isclosed(c.conn) ? "disconnected" : "connected", ")")

"""
    runtime_port(client) -> Union{Int,Nothing}

The TCP port of the runtime, for TCP connections that are started.
"""
runtime_port(client::CopilotClient) = (t = client.transport; t === nothing ? nothing : t.port)

"""
    runtime_stderr(client) -> String

The last 64 KiB the spawned runtime wrote to stderr, for diagnostics.
"""
runtime_stderr(client::CopilotClient) = (t = client.transport; t === nothing ? "" : String(t.stderr))

function _conn(client::CopilotClient)
    conn, stopping = @lock client.lock (client.conn, client.stopping)
    stopping && get(task_local_storage(), :copilot_stopping, nothing) !== client &&
        throw(ConnectionClosedError("Client is disconnected: stop is in progress"))
    conn === nothing && return start!(client).conn
    isclosed(conn) && throw(ConnectionClosedError(conn.close_reason))
    return conn
end

_request(client::CopilotClient, method, params=JsonDict(); timeout=client.request_timeout) =
    request(_conn(client), method, params; timeout=timeout)

"""
    rpc(client, method, params=Dict(); timeout) -> result
    rpc(session, method, params=Dict(); timeout) -> result

Send any JSON-RPC request to the runtime and return its raw `result`. The
session form fills in `sessionId`. Use this for runtime methods this package
does not wrap.
"""
rpc(client::CopilotClient, method::AbstractString, params=JsonDict(); timeout=client.request_timeout) =
    _request(client, method, params; timeout=timeout)

"""
    start!(client) -> client

Start or attach to the runtime and run the protocol handshake. Called by the
first RPC when the client has never started or was stopped. After the runtime
exits or the connection drops, calls fail with the reason until `start!` is
called again, which replaces the old runtime with a new one.
"""
function start!(client::CopilotClient)
    lock(client.start_lock) do
        conn = @lock client.lock client.conn
        conn !== nothing && !isclosed(conn) && !_owner_exited(client) && return
        @lock client.lock client.stopping && throw(ConnectionClosedError("Client is disconnected: stop is in progress"))
        _teardown!(client; graceful=false)
        transport = _open_transport(client)
        conn = JsonRpcConnection(transport.input, transport.output;
                                 request_handlers=client.request_handlers,
                                 notification_handler=(m, p) -> _handle_notification(client, m, p),
                                 exit_reason=transport.exit_reason)
        @lock client.lock begin
            client.transport = transport
            client.conn = start(conn)
        end
        _watch_process(transport, conn)
        try
            _handshake(client)
            _setup_session_fs!(client)
            _setup_host_providers!(client)
        catch err
            stderr_text = strip(String(transport.stderr))
            _teardown!(client; graceful=false)
            isempty(stderr_text) && rethrow()
            throw(ErrorException(sprint(showerror, err) * "\nruntime stderr:\n" * stderr_text))
        end
    end
    return client
end

function _owner_exited(client::CopilotClient)
    t = client.transport
    return t !== nothing && t.stdin_pipe !== nothing && t.process !== nothing && process_exited(t.process)
end

# A stdio runtime can exit while a descendant still holds its stdout open; fail
# the connection once the process is gone instead of waiting for an EOF.
function _watch_process(transport::RuntimeTransport, conn::JsonRpcConnection)
    proc = transport.process
    (proc === nothing || transport.stdin_pipe === nothing) && return
    errormonitor(Threads.@spawn begin
        wait(proc)
        timedwait(() -> isclosed(conn), 1.0) == :ok && return
        _mark_closed(conn, transport.exit_reason())
    end)
    return nothing
end

function _apply_telemetry_env!(env, telemetry)
    telemetry === nothing && return env
    env["COPILOT_OTEL_ENABLED"] = "true"
    for (key, var) in ("otlp_endpoint" => "OTEL_EXPORTER_OTLP_ENDPOINT", "otlp_protocol" => "OTEL_EXPORTER_OTLP_PROTOCOL",
                       "file_path" => "COPILOT_OTEL_FILE_EXPORTER_PATH", "exporter_type" => "COPILOT_OTEL_EXPORTER_TYPE",
                       "source_name" => "COPILOT_OTEL_SOURCE_NAME")
        haskey(telemetry, key) && (env[var] = string(telemetry[key]))
    end
    if haskey(telemetry, "capture_content")
        capture = telemetry["capture_content"] === true
        env["OTEL_INSTRUMENTATION_GENAI_CAPTURE_CONTENT"] = capture ? "SPAN_ONLY" : "NO_CONTENT"
        env["OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT"] = string(capture)
    end
    return env
end

function _auth_args(client::CopilotClient, rt::OwnedRuntimeConnection)
    args = String[]
    client.log_level === nothing || append!(args, ["--log-level", client.log_level])
    client.github_token === nothing || append!(args, ["--auth-token-env", "COPILOT_SDK_AUTH_TOKEN"])
    client.use_logged_in_user || push!(args, "--no-auto-login")
    timeout = rt.session_idle_timeout
    timeout !== nothing && timeout > 0 && append!(args, ["--session-idle-timeout", string(timeout)])
    return args
end

function _runtime_env!(env, client::CopilotClient, rt::OwnedRuntimeConnection)
    client.github_token === nothing || (env["COPILOT_SDK_AUTH_TOKEN"] = client.github_token)
    client.mode == "empty" && (env["COPILOT_DISABLE_KEYTAR"] = "1")
    rt.base_directory === nothing || (env["COPILOT_HOME"] = rt.base_directory)
    return _apply_telemetry_env!(env, client.telemetry)
end

"""
    _runtime_command(client; check=false) -> Cmd

The command line that spawns the runtime for a stdio or spawned TCP connection.
With `check`, the executable (or `node` for a `.js` entrypoint) must exist.
"""
function _runtime_command(client::CopilotClient; check::Bool=false)
    rt = client.runtime::ChildProcessRuntimeConnection
    env = _normalize_env(rt.env === nothing ? ENV : rt.env)
    path, client.runtime_source = resolve_runtime_executable(rt.path, env)
    args = copy(rt.args)
    append!(args, ["--headless", "--no-auto-update"])
    append!(args, _auth_args(client, rt))
    if rt isa SpawnedStdioRuntimeConnection
        push!(args, "--stdio")
    elseif rt.port > 0
        append!(args, ["--port", string(rt.port)])
    end
    cwd = something(rt.working_directory, pwd())
    exe = check ? _check_executable(path, env, cwd) :
          endswith(path, ".js") ? [something(Sys.which("node"), "node"), path] : [path]
    _runtime_env!(env, client, rt)
    client.mode == "empty" || (env["COPILOT_RUNTIME_PROCESS_FILE_LOGGING"] = "1")
    client.connection_token === nothing || (env["COPILOT_CONNECTION_TOKEN"] = client.connection_token)
    return Cmd(Cmd([exe; args]); env=env, dir=cwd, windows_hide=true)
end

function _inprocess_options(client::CopilotClient, rt::InProcessRuntimeConnection)
    args = _auth_args(client, rt)
    integration = strip(get(ENV, "GITHUB_COPILOT_INTEGRATION_ID", ""))
    isempty(integration) || push!(args, "--cli-login-sync-integration-id=$integration")
    env = _normalize_env(ENV)
    rt.base_directory === nothing || (env["COPILOT_CACHE_HOME"] = joinpath(rt.base_directory, "cache"))
    return args, _runtime_env!(env, client, rt)
end

function _open_transport(client::CopilotClient)
    rt = client.runtime
    rt === nothing && return RuntimeTransport(client.streams...)
    if rt isa TcpRuntimeConnection
        sock = _dial(rt.host, rt.port)
        t = RuntimeTransport(sock, sock)
        t.host, t.port = rt.host, rt.port
        return t
    elseif rt isa InProcessRuntimeConnection
        lib, entrypoint, client.runtime_source = resolve_runtime_library()
        args, env = _inprocess_options(client, rt)
        host = FfiRuntimeHost(lib; args, env, entrypoint)
        t = RuntimeTransport(host.input, host.output)
        t.ffi = host
        return t
    end
    cmd = _runtime_command(client; check=true)
    stdio = rt isa SpawnedStdioRuntimeConnection
    proc, inp, out, err = _spawn(cmd; stdio)
    tail = _drain!(_OutputTail(), err)
    exit_reason = () -> process_exit_error(proc, tail)
    if stdio
        t = RuntimeTransport(out, inp)
        t.process, t.stdin_pipe, t.stderr, t.exit_reason = proc, inp, tail, exit_reason
        return t
    end
    try
        port = _await_port(proc, out, tail)
        host = spawned_tcp_host(rt.args)
        sock = try
            _dial(host, port)
        catch e
            error(sprint(showerror, e) * "\n" * process_exit_error(proc, tail))
        end
        t = RuntimeTransport(sock, sock)
        t.process, t.stderr, t.exit_reason, t.host, t.port = proc, tail, exit_reason, host, port
        return t
    catch
        _terminate(proc; grace=1.0)
        rethrow()
    end
end

function _connect_params(client::CopilotClient)
    params = JsonDict("supportedTaskKinds" => ["agent", "client", "shell"])
    client.github_client_id === nothing || (params["githubClientId"] = client.github_client_id)
    client.github_client_secret === nothing || (params["githubClientSecret"] = client.github_client_secret)
    client.connection_token === nothing || (params["token"] = client.connection_token)
    if client.client_info !== nothing
        wire = JsonDict()
        for (key, field) in ("application_name" => "editorName", "application_version" => "editorVersion",
                             "integration_name" => "extensionName", "integration_version" => "extensionVersion")
            value = get(client.client_info, key, nothing)
            value === nothing || isempty(string(value)) || (wire[field] = string(value))
        end
        isempty(wire) || (params["clientInfo"] = wire)
    end
    _host_connect_params!(client, params)
    return params
end

function _handshake(client::CopilotClient)
    conn = client.conn
    version = try
        result = request(conn, "connect", _connect_params(client); timeout=client.request_timeout)
        _check_host_connect_result(client, result)
        get(something(result, JsonDict()), "protocolVersion", nothing)
    catch err
        (err isa RpcError && (err.code == -32601 || err.message == "Unhandled method connect")) || rethrow()
        client.github_client_id === nothing ||
            error("This runtime does not support GitHub OAuth client configuration.")
        client.entra === nothing || error("This runtime does not support Entra client configuration.")
        result = request(conn, "ping", JsonDict("message" => nothing); timeout=client.request_timeout)
        get(something(result, JsonDict()), "protocolVersion", nothing)
    end
    range = "$MIN_PROTOCOL_VERSION-$SDK_PROTOCOL_VERSION"
    version === nothing &&
        error("SDK protocol version mismatch: SDK supports versions $range, but the runtime reports none")
    MIN_PROTOCOL_VERSION <= version <= SDK_PROTOCOL_VERSION ||
        error("SDK protocol version mismatch: SDK supports versions $range, but the runtime reports $version")
    client.protocol_version = Int(version)
    return nothing
end

"""
    stop!(client) -> Vector{Exception}

Graceful shutdown: disconnect every open session, ask an owned runtime to shut
down (`runtime.shutdown`), let a stdio runtime exit after its stdin closes,
then close the connection and stop whatever is left of the runtime. Session
data on disk is kept. Returns the errors met on the way (empty on success).
"""
function stop!(client::CopilotClient)
    errors = Exception[]
    @lock client.lock client.stopping = true
    try
        task_local_storage(:copilot_stopping, client) do
            conn = @lock client.lock client.conn
            if conn !== nothing && !isclosed(conn)
                for s in (@lock client.lock collect(values(client.sessions)))
                    try
                        disconnect(s)
                    catch err
                        push!(errors, err)
                    end
                end
                if client.runtime isa OwnedRuntimeConnection
                    try
                        request(conn, "runtime.shutdown", JsonDict(); timeout=RUNTIME_SHUTDOWN_TIMEOUT[])
                    catch err
                        err isa RpcError && err.code == -32601 || push!(errors, err)
                    end
                end
            end
        end
        _teardown!(client; graceful=true)
    finally
        @lock client.lock client.stopping = false
    end
    return errors
end

"""
    force_stop!(client)

Stop at once without graceful cleanup: sessions are dropped without detaching,
pending requests fail, the connection closes and a spawned runtime is killed.
Use when [`stop!`](@ref) hangs.
"""
function force_stop!(client::CopilotClient)
    @lock client.lock client.stopping = true
    try
        _teardown!(client; graceful=false)
    finally
        @lock client.lock client.stopping = false
    end
    return nothing
end

function _teardown!(client::CopilotClient; graceful::Bool)
    _close_host_providers!(client)
    conn, transport = @lock client.lock begin
        c, t = client.conn, client.transport
        client.conn = nothing
        client.transport = nothing
        foreach(s -> s.disconnected = true, values(client.sessions))
        empty!(client.sessions)
        (c, t)
    end
    transport === nothing && (conn === nothing || close(conn); return nothing)
    proc = transport.process
    if transport.stdin_pipe !== nothing
        try
            close(transport.stdin_pipe)
        catch
        end
        graceful && proc !== nothing && timedwait(() -> process_exited(proc), GRACEFUL_EXIT_TIMEOUT[])
    end
    conn === nothing || close(conn)
    transport.ffi === nothing || dispose(transport.ffi)
    if proc !== nothing && !process_exited(proc)
        graceful ? _terminate(proc; grace=PROCESS_EXIT_TIMEOUT[]) : _kill_now(proc)
    end
    return nothing
end

function _kill_now(proc::Base.Process)
    kill(proc, Base.SIGKILL)
    timedwait(() -> process_exited(proc), PROCESS_EXIT_TIMEOUT[])
end

"""
    ping(client, message=nothing) -> Dict

Check connectivity. The result carries `message`, `timestamp` and `protocolVersion`.
"""
ping(client::CopilotClient, message=nothing) = _request(client, "ping", JsonDict("message" => message))

"""
    get_status(client) -> Dict

Runtime status: `version` and `protocolVersion`.
"""
get_status(client::CopilotClient) = _request(client, "status.get")

"""
    list_models(client) -> Vector

Models available to the authenticated user, as returned by `models.list`.
"""
function list_models(client::CopilotClient)
    (m = _list_models_override(client)) === nothing || return m
    return get(something(_request(client, "models.list"), JsonDict()), "models", Any[])
end

"""
    list_sessions(client; filter=nothing) -> Vector

Metadata for stored sessions. `filter` is passed through to `session.list`
(e.g. `Dict("cwd" => pwd())`).
"""
function list_sessions(client::CopilotClient; filter=nothing)
    params = filter === nothing ? JsonDict() : JsonDict("filter" => filter)
    return get(something(_request(client, "session.list", params), JsonDict()), "sessions", Any[])
end

"""
    delete_session(client, session_id)

Permanently delete a stored session and its data.
"""
function delete_session(client::CopilotClient, session_id::AbstractString)
    _check_success(_request(client, "session.delete", JsonDict("sessionId" => session_id)),
                   "Failed to delete session $session_id")
    @lock client.lock delete!(client.sessions, session_id)
    return nothing
end

function _check_success(result, what)
    if result isa AbstractDict && get(result, "success", true) === false
        error(what * ": " * string(something(get(result, "error", nothing), "Unknown error")))
    end
    return result
end

"""
    on_lifecycle(handler, client) -> unsubscribe
    on_lifecycle(handler, client, event_type) -> unsubscribe

Call `handler(event::SessionLifecycleEvent)` for every `session.lifecycle` notification,
or only for those whose `type` equals `event_type` (e.g. `"session.foreground"`). The
event also reads like the wire `Dict`. Returns a zero-argument function that removes the handler.
"""
function on_lifecycle(handler, client::CopilotClient, event_type::Union{Nothing,AbstractString}=nothing)
    entry = event_type === nothing ? handler : (String(event_type) => handler)
    @lock client.lock push!(client.lifecycle_handlers, entry)
    return () -> @lock client.lock filter!(h -> h !== entry, client.lifecycle_handlers)
end

"""
    on_notification(handler, client, method) -> unsubscribe

Call `handler(params)` for every runtime notification named `method` that
this package does not handle itself.
"""
function on_notification(handler, client::CopilotClient, method::AbstractString)
    @lock client.lock push!(get!(Vector{Any}, client.notification_handlers, method), handler)
    return () -> @lock client.lock filter!(h -> h !== handler, client.notification_handlers[method])
end

"""
    register_request_handler!(client, method, handler; cancellable=false)
    register_request_handler!(handler, client, method; cancellable=false)

Answer runtime → client requests named `method` with `handler(params)`. The
return value becomes the JSON-RPC result; a thrown `RpcError` is sent as-is and
any other exception becomes a `-32603` error. Requests with no handler get
`-32601` (method not found). Pass `nothing` to remove a handler.

With `cancellable=true`, a `\$/cancelRequest` from the runtime answers the
request at once with `-32800` (request cancelled); the handler can poll
[`request_cancelled`](@ref) to stop its work early.
"""
function register_request_handler!(client::CopilotClient, method::AbstractString, handler; cancellable::Bool=false)
    @lock client.lock begin
        handler === nothing ? delete!(client.request_handlers, method) :
            (client.request_handlers[String(method)] = cancellable ? CancellableHandler(handler) : handler)
    end
    return nothing
end

register_request_handler!(handler::Function, client::CopilotClient, method::AbstractString; cancellable::Bool=false) =
    register_request_handler!(client, method, handler; cancellable)

function _handle_notification(client::CopilotClient, method::String, params)
    if method == "session.event"
        params isa AbstractDict || return
        sid = get(params, "sessionId", nothing)
        ev = get(params, "event", nothing)
        (sid isa AbstractString && ev isa AbstractDict) || return
        session = @lock client.lock begin
            s = get(client.sessions, sid, nothing)
            unrouted = get(client.extras, :unrouted_events, nothing)
            s === nothing && unrouted !== nothing && push!(unrouted, sid => ev)
            s
        end
        session === nothing || _dispatch_event(session, SessionEvent(ev))
    elseif method == "session.lifecycle"
        params isa AbstractDict || return
        ev = SessionLifecycleEvent(params)
        for h in (@lock client.lock copy(client.lifecycle_handlers))
            h isa Pair ? (h.first == ev.type && _safe_call(h.second, ev)) : _safe_call(h, ev)
        end
    else
        for h in (@lock client.lock copy(get(client.notification_handlers, method, Any[])))
            _safe_call(h, params)
        end
    end
end

function _safe_call(f, args...)
    try
        Base.invokelatest(f, args...)
    catch err
        @error "CopilotSDK: handler failed" exception = (err, catch_backtrace())
    end
end
