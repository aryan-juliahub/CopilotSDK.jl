const SDK_PROTOCOL_VERSION = 4
const MIN_PROTOCOL_VERSION = 4

"""
    CopilotClient(; cli_path=nothing, cli_args=String[], github_token=nothing,
                    log_level=nothing, use_logged_in_user=nothing, cwd=nothing,
                    env=nothing, streams=nothing, request_timeout=nothing)

A connection to a Copilot runtime.

By default `start!` spawns the runtime binary at `cli_path` (or the
`COPILOT_CLI_PATH` environment variable) and talks JSON-RPC over its stdio.

- `github_token`: passed to the runtime via `COPILOT_SDK_AUTH_TOKEN`.
- `use_logged_in_user`: allow the runtime's stored login; defaults to `true`
  when no `github_token` is given.
- `log_level`: forwarded as `--log-level`.
- `cwd`: working directory of the runtime process.
- `env`: environment for the runtime process; when given it replaces the
  inherited environment instead of extending it.
- `streams`: a `(read_io, write_io)` pair to use instead of spawning a process,
  e.g. for an already-running runtime or a test double.
- `request_timeout`: default timeout in seconds for every RPC (`nothing` waits forever).
"""
mutable struct CopilotClient
    cli_path::Union{Nothing,String}
    cli_args::Vector{String}
    github_token::Union{Nothing,String}
    log_level::Union{Nothing,String}
    use_logged_in_user::Bool
    cwd::Union{Nothing,String}
    env::Union{Nothing,Dict{String,String}}
    streams::Union{Nothing,Tuple{IO,IO}}
    request_timeout::Union{Nothing,Float64}
    process::Union{Nothing,Base.Process}
    stderr_buf::IOBuffer
    conn::Union{Nothing,JsonRpcConnection}
    sessions::Dict{String,Any}
    lock::ReentrantLock
    request_handlers::Dict{String,Any}
    notification_handlers::Dict{String,Vector{Any}}
    lifecycle_handlers::Vector{Any}
    protocol_version::Union{Nothing,Int}
end

function CopilotClient(; cli_path=nothing, cli_args=String[], github_token=nothing, log_level=nothing,
                       use_logged_in_user=nothing, cwd=nothing, env=nothing, streams=nothing,
                       request_timeout=nothing)
    client = CopilotClient(_optstr(cli_path), String.(cli_args), _optstr(github_token), _optstr(log_level),
                           something(use_logged_in_user, github_token === nothing),
                           _optstr(cwd), env === nothing ? nothing : Dict{String,String}(string(k) => string(v) for (k, v) in env),
                           streams === nothing ? nothing : (streams[1], streams[2]),
                           request_timeout === nothing ? nothing : Float64(request_timeout),
                           nothing, IOBuffer(), nothing, Dict{String,Any}(), ReentrantLock(),
                           Dict{String,Any}(), Dict{String,Vector{Any}}(), Any[], nothing)
    client.request_handlers["userInput.request"] = params -> _handle_user_input(client, params)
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
end

Base.show(io::IO, s::CopilotSession) = print(io, "CopilotSession(\"", s.session_id, "\")")
Base.show(io::IO, c::CopilotClient) =
    print(io, "CopilotClient(", c.conn === nothing ? "stopped" : "connected", ")")

function _conn(client::CopilotClient)
    conn = @lock client.lock client.conn
    (conn === nothing || isclosed(conn)) && return start!(client).conn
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

Connect to the runtime (spawning it unless `streams` was given) and run the
protocol handshake. Called automatically by the first RPC if needed.
"""
function start!(client::CopilotClient)
    connected = lock(client.lock) do
        client.conn !== nothing && !isclosed(client.conn) && return true
        input, output = client.streams === nothing ? _spawn_runtime(client) : client.streams
        conn = JsonRpcConnection(input, output;
                                 request_handlers=client.request_handlers,
                                 notification_handler=(m, p) -> _handle_notification(client, m, p))
        client.conn = start(conn)
        return false
    end
    connected && return client
    try
        _handshake(client)
    catch err
        stderr_text = String(take!(copy(client.stderr_buf)))
        _shutdown(client)
        isempty(stderr_text) && rethrow()
        throw(ErrorException(sprint(showerror, err) * "\nruntime stderr:\n" * stderr_text))
    end
    return client
end

function _runtime_command(client::CopilotClient)
    path = client.cli_path !== nothing ? client.cli_path : get(ENV, "COPILOT_CLI_PATH", nothing)
    path === nothing && error("No Copilot runtime found: pass `cli_path` or set COPILOT_CLI_PATH")
    args = copy(client.cli_args)
    append!(args, ["--headless", "--no-auto-update"])
    client.log_level === nothing || append!(args, ["--log-level", client.log_level])
    client.github_token === nothing || append!(args, ["--auth-token-env", "COPILOT_SDK_AUTH_TOKEN"])
    client.use_logged_in_user || push!(args, "--no-auto-login")
    push!(args, "--stdio")
    exe = endswith(path, ".js") ? [something(Sys.which("node"), "node"), path] : [path]
    env = client.env === nothing ? Dict{String,String}(ENV) : copy(client.env)
    client.github_token === nothing || (env["COPILOT_SDK_AUTH_TOKEN"] = client.github_token)
    return Cmd(Cmd([exe; args]); env=env, dir=something(client.cwd, pwd()), windows_hide=true)
end

function _spawn_runtime(client::CopilotClient)
    cmd = _runtime_command(client)
    inp, out, err = Pipe(), Pipe(), Pipe()
    proc = run(pipeline(cmd; stdin=inp, stdout=out, stderr=err); wait=false)
    close(inp.out)
    close(out.in)
    close(err.in)
    client.process = proc
    buf = client.stderr_buf
    errormonitor(Threads.@spawn begin
        try
            while !eof(err)
                write(buf, readavailable(err))
            end
        catch
        end
    end)
    return out, inp
end

function _handshake(client::CopilotClient)
    conn = client.conn
    version = try
        result = request(conn, "connect", JsonDict("supportedTaskKinds" => ["agent", "client", "shell"]);
                         timeout=client.request_timeout)
        get(something(result, JsonDict()), "protocolVersion", nothing)
    catch err
        (err isa RpcError && (err.code == -32601 || err.message == "Unhandled method connect")) || rethrow()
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

Disconnect every open session, close the connection and stop the runtime
process. Returns the errors met while disconnecting sessions (empty on success).
"""
function stop!(client::CopilotClient)
    errors = Exception[]
    sessions = @lock client.lock collect(values(client.sessions))
    if client.conn !== nothing && !isclosed(client.conn)
        for s in sessions
            try
                disconnect(s)
            catch err
                push!(errors, err)
            end
        end
    end
    _shutdown(client)
    return errors
end

function _shutdown(client::CopilotClient)
    conn, proc = @lock client.lock begin
        c, p = client.conn, client.process
        client.conn = nothing
        client.process = nothing
        empty!(client.sessions)
        (c, p)
    end
    conn === nothing || close(conn)
    if proc !== nothing
        timedwait(() -> process_exited(proc), 5.0) == :ok || kill(proc)
    end
    return nothing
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
list_models(client::CopilotClient) = get(something(_request(client, "models.list"), JsonDict()), "models", Any[])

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

Call `handler(params::Dict)` for every `session.lifecycle` notification.
Returns a zero-argument function that removes the handler.
"""
function on_lifecycle(handler, client::CopilotClient)
    @lock client.lock push!(client.lifecycle_handlers, handler)
    return () -> @lock client.lock filter!(h -> h !== handler, client.lifecycle_handlers)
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
    register_request_handler!(client, method, handler)

Answer runtime → client requests named `method` with `handler(params)`. The
return value becomes the JSON-RPC result; a thrown `RpcError` is sent as-is and
any other exception becomes a `-32603` error. Requests with no handler get
`-32601` (method not found). Pass `nothing` to remove a handler.
"""
function register_request_handler!(client::CopilotClient, method::AbstractString, handler)
    @lock client.lock begin
        handler === nothing ? delete!(client.request_handlers, method) :
            (client.request_handlers[String(method)] = handler)
    end
    return nothing
end

function _handle_notification(client::CopilotClient, method::String, params)
    if method == "session.event"
        params isa AbstractDict || return
        sid = get(params, "sessionId", nothing)
        ev = get(params, "event", nothing)
        (sid isa AbstractString && ev isa AbstractDict) || return
        session = @lock client.lock get(client.sessions, sid, nothing)
        session === nothing || _dispatch_event(session, SessionEvent(ev))
    elseif method == "session.lifecycle"
        for h in (@lock client.lock copy(client.lifecycle_handlers))
            _safe_call(h, params)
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

function _handle_user_input(client::CopilotClient, params)
    sid = get(params, "sessionId", nothing)
    session = @lock client.lock get(client.sessions, sid, nothing)
    session === nothing && throw(RpcError(-32602, "Session not found: $sid"))
    handler = session.user_input_handler
    handler === nothing && throw(RpcError(-32601, "No user input handler registered for session $sid"))
    req = Dict{String,Any}(k => v for (k, v) in params if k != "sessionId")
    result = Base.invokelatest(handler, req, (; session_id=session.session_id))
    result isa AbstractString && return JsonDict("answer" => result, "wasFreeform" => true)
    return result
end
