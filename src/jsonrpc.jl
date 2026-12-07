"""
    RpcError(code, message, data)

A JSON-RPC error returned by the peer. `code` follows JSON-RPC 2.0, so
`-32601` means the method is not implemented by the runtime.
"""
struct RpcError <: Exception
    code::Int
    message::String
    data::Any
end
RpcError(code::Integer, message::AbstractString) = RpcError(code, message, nothing)
Base.showerror(io::IO, e::RpcError) = print(io, "RpcError(", e.code, "): ", e.message)

"""
    ConnectionClosedError(message)

Thrown when a request cannot complete because the connection to the runtime closed.
"""
struct ConnectionClosedError <: Exception
    message::String
end
Base.showerror(io::IO, e::ConnectionClosedError) = print(io, "ConnectionClosedError: ", e.message)

"""
    CopilotTimeoutError(message)

Thrown when a request or a `send_and_wait` call does not finish within its timeout.
"""
struct CopilotTimeoutError <: Exception
    message::String
end
Base.showerror(io::IO, e::CopilotTimeoutError) = print(io, "CopilotTimeoutError: ", e.message)

const JsonDict = Dict{String,Any}

parse_json(s::AbstractString) = JSON.parse(s; dicttype=JsonDict)

"""
    write_frame(io, message)

Write `message` as JSON with an LSP-style `Content-Length` header. The length
counts UTF-8 bytes, not characters.
"""
function write_frame(io::IO, message)
    body = JSON.json(message)
    write(io, "Content-Length: ", string(sizeof(body)), "\r\n\r\n", body)
    flush(io)
    return nothing
end

"""
    read_frame(io) -> Union{String,Nothing}

Read one `Content-Length` framed message body. Returns `nothing` on a clean EOF
between frames and throws `EOFError` if the stream ends inside a frame.
"""
function read_frame(io::IO)
    # Reads only through `readuntil(io, byte)` and `read!`, which hold a `Base.BufferStream`'s
    # lock; `readline` and `read(io, n)` skip it on some Julia versions and race the writer.
    len = -1
    while true
        if eof(io)
            len < 0 && return nothing
            throw(EOFError())
        end
        line = rstrip(String(readuntil(io, UInt8('\n'))), '\r')
        if isempty(line)
            len >= 0 && break
            continue
        end
        key, value = split(line, ':'; limit=2)
        if lowercase(strip(key)) == "content-length"
            len = parse(Int, strip(value))
        end
    end
    return String(read!(io, Vector{UInt8}(undef, len)))
end

struct _Timeout end

"""
    CancellableHandler(f)

Wraps a runtime → client request handler so a `\$/cancelRequest` from the
runtime answers the request at once with error `-32800`. The handler keeps
running; it can poll [`request_cancelled`](@ref) to stop early.
"""
struct CancellableHandler
    f::Any
end

mutable struct _IncomingRequest
    cancelled::Threads.Atomic{Bool}
    outcome::Channel{Any}
end
_IncomingRequest() = _IncomingRequest(Threads.Atomic{Bool}(false), Channel{Any}(2))

"""
    request_cancelled() -> Bool

Inside a runtime → client request handler, whether the runtime has cancelled
the request (`\$/cancelRequest`) or the connection has closed.
"""
function request_cancelled()
    token = get(task_local_storage(), :copilot_incoming_request, nothing)
    return token isa _IncomingRequest && token.cancelled[]
end

# Methods whose request is cancelled on the peer when the caller stops waiting.
const CANCEL_ON_TIMEOUT_METHODS = Set(["session.sendAndWait", "session.featureFlags.read", "localModels.watch",
                                       "feedback.upload.read", "taskAnalytics.classifyTrajectory",
                                       "session.resume", "host.transports.start", "host.transports.wait"])

mutable struct JsonRpcConnection
    input::IO
    output::IO
    write_lock::ReentrantLock
    state_lock::ReentrantLock
    pending::Dict{Int,Channel{Any}}
    next_id::Int
    request_handlers::Dict{String,Any}
    notification_handler::Any
    inbox::Channel{Tuple{String,Any}}
    reader::Union{Task,Nothing}
    dispatcher::Union{Task,Nothing}
    closed::Bool
    close_reason::String
    on_close::Any
    exit_reason::Any
    incoming::Dict{Any,_IncomingRequest}
end

"""
    JsonRpcConnection(input, output; request_handlers, notification_handler, on_close, exit_reason)

`exit_reason()`, when given, builds the error message for requests that fail
because the peer closed the stream, e.g. the runtime's exit code and stderr.
"""
function JsonRpcConnection(input::IO, output::IO; request_handlers=Dict{String,Any}(),
                           notification_handler=(m, p) -> nothing, on_close=nothing, exit_reason=nothing)
    JsonRpcConnection(input, output, ReentrantLock(), ReentrantLock(), Dict{Int,Channel{Any}}(), 0,
                      request_handlers, notification_handler, Channel{Tuple{String,Any}}(Inf),
                      nothing, nothing, false, "", on_close, exit_reason, Dict{Any,_IncomingRequest}())
end

function start(conn::JsonRpcConnection)
    conn.reader = Threads.@spawn _read_loop(conn)
    conn.dispatcher = Threads.@spawn _dispatch_loop(conn)
    return conn
end

isclosed(conn::JsonRpcConnection) = @lock conn.state_lock conn.closed

function _read_loop(conn::JsonRpcConnection)
    reason = "connection closed"
    try
        while true
            frame = read_frame(conn.input)
            frame === nothing && break
            msg = try
                parse_json(frame)
            catch err
                @warn "CopilotSDK: dropping unparseable JSON-RPC frame" exception = err
                continue
            end
            msg isa AbstractDict || continue
            _handle_message(conn, msg)
        end
    catch err
        reason = "connection closed: " * sprint(showerror, err)
    finally
        if conn.exit_reason !== nothing && !isclosed(conn)
            reason = try
                string(Base.invokelatest(conn.exit_reason))
            catch err
                reason
            end
        end
        _mark_closed(conn, reason)
    end
end

function _dispatch_loop(conn::JsonRpcConnection)
    for (method, params) in conn.inbox
        try
            Base.invokelatest(conn.notification_handler, method, params)
        catch err
            @error "CopilotSDK: notification handler failed" method exception = (err, catch_backtrace())
        end
    end
end

function _handle_message(conn::JsonRpcConnection, msg::AbstractDict)
    has_method = haskey(msg, "method")
    if !has_method && haskey(msg, "id")
        id = msg["id"]
        ch = @lock conn.state_lock begin
            id isa Integer ? pop!(conn.pending, Int(id), nothing) : nothing
        end
        ch === nothing || put!(ch, msg)
    elseif has_method && !haskey(msg, "id")
        params = get(msg, "params", nothing)
        if msg["method"] == "\$/cancelRequest"
            _cancel_incoming(conn, params isa AbstractDict ? get(params, "id", nothing) : nothing)
        else
            put!(conn.inbox, (String(msg["method"]), params === nothing ? JsonDict() : params))
        end
    elseif has_method
        token = _IncomingRequest()
        @lock conn.state_lock conn.incoming[msg["id"]] = token
        Threads.@spawn _handle_request(conn, msg, token)
    end
    return nothing
end

function _cancel_incoming(conn::JsonRpcConnection, id)
    id === nothing && return
    token = @lock conn.state_lock get(conn.incoming, id, nothing)
    token === nothing && return
    Threads.atomic_xchg!(token.cancelled, true) || put!(token.outcome, :cancelled)
    return nothing
end

function _call_handler(handler, params, token)
    task_local_storage(:copilot_incoming_request, token) do
        Base.invokelatest(handler, params)
    end
end

function _run_handler(handler, params, token)
    handler isa CancellableHandler || return _call_handler(handler, params, token)
    errormonitor(Threads.@spawn begin
        outcome = try
            (:ok, _call_handler(handler.f, params, token))
        catch err
            (:error, err)
        end
        put!(token.outcome, outcome)
    end)
    outcome = take!(token.outcome)
    outcome === :cancelled && throw(RpcError(-32800, "Request cancelled"))
    outcome[1] === :error && throw(outcome[2])
    return outcome[2]
end

function _handle_request(conn::JsonRpcConnection, msg::AbstractDict, token::_IncomingRequest)
    id = msg["id"]
    method = String(msg["method"])
    handler = get(conn.request_handlers, method, nothing)
    reply = if handler === nothing
        _error_reply(id, -32601, "Method not found: $method")
    else
        try
            params = get(msg, "params", nothing)
            result = _run_handler(handler, params === nothing ? JsonDict() : params, token)
            JsonDict("jsonrpc" => "2.0", "id" => id, "result" => result)
        catch err
            err isa RpcError ? _error_reply(id, err.code, err.message, err.data) :
                _error_reply(id, -32603, sprint(showerror, err))
        end
    end
    @lock conn.state_lock delete!(conn.incoming, id)
    try
        send_message(conn, reply)
    catch err
        err isa ConnectionClosedError || @warn "CopilotSDK: failed to answer request" method exception = err
    end
end

_error_reply(id, code, message, data=nothing) =
    JsonDict("jsonrpc" => "2.0", "id" => id,
             "error" => JsonDict("code" => code, "message" => message, "data" => data))

function _mark_closed(conn::JsonRpcConnection, reason::AbstractString)
    waiters = @lock conn.state_lock begin
        conn.closed && return
        conn.closed = true
        conn.close_reason = reason
        chs = collect(values(conn.pending))
        empty!(conn.pending)
        (chs, collect(keys(conn.incoming)))
    end
    for ch in waiters[1]
        put!(ch, ConnectionClosedError(reason))
    end
    for id in waiters[2]
        _cancel_incoming(conn, id)
    end
    close(conn.inbox)
    if conn.on_close !== nothing
        try
            Base.invokelatest(conn.on_close, reason)
        catch err
            @warn "CopilotSDK: on_close callback failed" exception = err
        end
    end
end

function send_message(conn::JsonRpcConnection, message)
    isclosed(conn) && throw(ConnectionClosedError(conn.close_reason))
    try
        @lock conn.write_lock write_frame(conn.output, message)
    catch err
        err isa Union{Base.IOError,EOFError,ArgumentError,InvalidStateException} || rethrow()
        throw(ConnectionClosedError("write failed: " * sprint(showerror, err)))
    end
    return nothing
end

"""
    request(conn, method, params; timeout=nothing, cancel_on_timeout)

Send a JSON-RPC request and block until its response arrives. Throws `RpcError`
for an error response, `ConnectionClosedError` if the connection drops first,
and `CopilotTimeoutError` once `timeout` seconds pass. On timeout the pending
entry is dropped, and with `cancel_on_timeout` the peer is sent `\$/cancelRequest`.
"""
function request(conn::JsonRpcConnection, method::AbstractString, params=JsonDict(); timeout=nothing,
                 cancel_on_timeout::Bool=method in CANCEL_ON_TIMEOUT_METHODS)
    ch = Channel{Any}(1)
    id = @lock conn.state_lock begin
        conn.closed && throw(ConnectionClosedError(conn.close_reason))
        conn.next_id += 1
        conn.pending[conn.next_id] = ch
        conn.next_id
    end
    try
        send_message(conn, JsonDict("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params))
    catch
        @lock conn.state_lock delete!(conn.pending, id)
        rethrow()
    end
    timer = timeout === nothing ? nothing : Timer(timeout) do _
        expired = @lock conn.state_lock pop!(conn.pending, id, nothing) !== nothing
        expired && put!(ch, _Timeout())
    end
    msg = try
        take!(ch)
    finally
        timer === nothing || close(timer)
    end
    if msg isa _Timeout
        if cancel_on_timeout
            try
                send_notification(conn, "\$/cancelRequest", JsonDict("id" => id))
            catch err
                err isa ConnectionClosedError || rethrow()
            end
        end
        throw(CopilotTimeoutError("Timeout after $(timeout)s waiting for $method"))
    end
    msg isa Exception && throw(msg)
    if haskey(msg, "error")
        e = msg["error"]
        e isa AbstractDict || throw(RpcError(-32603, "Invalid JSON-RPC error response"))
        throw(RpcError(Int(get(e, "code", -1)), string(get(e, "message", "Unknown error")), get(e, "data", nothing)))
    end
    return get(msg, "result", nothing)
end

"""
    send_notification(conn, method, params)

Send a JSON-RPC notification (no response expected).
"""
function send_notification(conn::JsonRpcConnection, method::AbstractString, params=JsonDict())
    send_message(conn, JsonDict("jsonrpc" => "2.0", "method" => method, "params" => params))
end

function Base.close(conn::JsonRpcConnection)
    try
        close(conn.output)
    catch
    end
    _mark_closed(conn, "connection closed by client")
    return nothing
end
