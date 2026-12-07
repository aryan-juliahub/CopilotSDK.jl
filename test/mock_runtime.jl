using CopilotSDK: write_frame, read_frame, parse_json, JsonDict

"""
In-process stand-in for the Copilot runtime. It reads the client's frames from
one `BufferStream`, answers through another, and records everything it sees.
"""
mutable struct MockRuntime
    from_client::Base.BufferStream
    to_client::Base.BufferStream
    write_lock::ReentrantLock
    handlers::Dict{String,Any}
    received::Channel{Any}
    pending::Dict{Any,Channel{Any}}
    next_id::Int
    reader::Union{Task,Nothing}
end

function MockRuntime(; protocol_version=4)
    rt = MockRuntime(Base.BufferStream(), Base.BufferStream(), ReentrantLock(), Dict{String,Any}(),
                     Channel{Any}(Inf), Dict{Any,Channel{Any}}(), 0, nothing)
    rt.handlers["connect"] = p -> JsonDict("protocolVersion" => protocol_version, "ok" => true)
    rt.handlers["ping"] = p -> JsonDict("message" => p["message"], "timestamp" => 0, "protocolVersion" => protocol_version)
    rt.handlers["session.create"] = p -> JsonDict("sessionId" => p["sessionId"], "workspacePath" => "/tmp/ws")
    rt.handlers["session.resume"] = p -> JsonDict("sessionId" => p["sessionId"])
    rt.handlers["session.detach"] = p -> JsonDict("success" => true)
    rt.handlers["session.tools.handlePendingToolCall"] = p -> JsonDict("success" => true)
    rt.handlers["session.permissions.handlePendingPermissionRequest"] = p -> JsonDict("success" => true)
    rt.handlers["session.options.update"] = p -> JsonDict()
    rt.handlers["session.tools.reportProgress"] = p -> nothing
    rt.reader = Threads.@spawn _mock_loop(rt)
    return rt
end

client_streams(rt::MockRuntime) = (rt.to_client, rt.from_client)

function _mock_send(rt::MockRuntime, msg)
    @lock rt.write_lock write_frame(rt.to_client, msg)
end

function _mock_loop(rt::MockRuntime)
    while true
        frame = try
            read_frame(rt.from_client)
        catch
            nothing
        end
        frame === nothing && break
        msg = parse_json(frame)
        put!(rt.received, msg)
        if haskey(msg, "method") && haskey(msg, "id")
            errormonitor(Threads.@spawn _mock_answer(rt, msg))
        elseif haskey(msg, "id")
            ch = @lock rt.write_lock pop!(rt.pending, msg["id"], nothing)
            ch === nothing || put!(ch, msg)
        end
    end
    close(rt.to_client)
end

function _mock_answer(rt::MockRuntime, msg)
    handler = get(rt.handlers, msg["method"], nothing)
    reply = if handler === nothing
        JsonDict("jsonrpc" => "2.0", "id" => msg["id"],
                 "error" => JsonDict("code" => -32601, "message" => "Unhandled method $(msg["method"])"))
    else
        try
            JsonDict("jsonrpc" => "2.0", "id" => msg["id"], "result" => Base.invokelatest(handler, get(msg, "params", JsonDict())))
        catch err
            err isa RpcError || rethrow()
            JsonDict("jsonrpc" => "2.0", "id" => msg["id"],
                     "error" => JsonDict("code" => err.code, "message" => err.message))
        end
    end
    try
        _mock_send(rt, reply)
    catch err
        err isa Base.IOError || rethrow()
    end
end

notify_client(rt::MockRuntime, method, params) =
    _mock_send(rt, JsonDict("jsonrpc" => "2.0", "method" => method, "params" => params))

emit(rt::MockRuntime, session_id, type, data=JsonDict(); extra...) =
    notify_client(rt, "session.event",
                  JsonDict("sessionId" => session_id,
                           "event" => merge(JsonDict("type" => type, "data" => data,
                                                     "id" => string(rand(UInt32)),
                                                     "timestamp" => "2026-01-01T00:00:00Z"),
                                            JsonDict(string(k) => v for (k, v) in extra))))

"""Send a request to the client and wait for its full response message."""
function request_client(rt::MockRuntime, method, params; timeout=5.0)
    ch = Channel{Any}(1)
    id = @lock rt.write_lock begin
        rt.next_id += 1
        rt.pending["srv-$(rt.next_id)"] = ch
        "srv-$(rt.next_id)"
    end
    _mock_send(rt, JsonDict("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params))
    return take_within(ch, timeout)
end

"""Take from `ch`, failing the test run instead of hanging after `timeout` seconds."""
function take_within(ch::Channel, timeout=5.0)
    t = Timer(timeout) do _
        close(ch, ErrorException("timed out after $(timeout)s waiting on channel"))
    end
    try
        return take!(ch)
    finally
        close(t)
    end
end

"""Wait for the next received message whose method is `method`."""
function next_call(rt::MockRuntime, method; timeout=5.0)
    while true
        msg = take_within(rt.received, timeout)
        get(msg, "method", nothing) == method && return msg
    end
end

"""Record every call to `method` into a channel, answering with `reply(params)`."""
function capture!(rt::MockRuntime, method; reply=p -> JsonDict("success" => true))
    ch = Channel{Any}(Inf)
    rt.handlers[method] = p -> (put!(ch, p); reply(p))
    return ch
end

shutdown(rt::MockRuntime) = (close(rt.from_client); close(rt.to_client))
