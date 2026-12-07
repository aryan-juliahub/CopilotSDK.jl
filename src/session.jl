_compact(d::AbstractDict) = JsonDict(string(k) => v for (k, v) in d if v !== nothing)

function _deep_merge!(a::AbstractDict, b::AbstractDict)
    for (k, v) in b
        k = string(k)
        if v isa AbstractDict && get(a, k, nothing) isa AbstractDict
            _deep_merge!(a[k], v)
        else
            a[k] = v
        end
    end
    return a
end

function _session_payload(session_id; model, tools, available_tools, excluded_tools,
                          on_permission_request, on_user_input_request, streaming,
                          system_message, working_directory, client_name, reasoning_effort, extra)
    payload = _compact(JsonDict("sessionId" => session_id, "model" => model,
                                "workingDirectory" => working_directory, "clientName" => client_name))
    tool_group = _compact(JsonDict(
        "definitions" => isempty(tools) ? nothing : [_tool_definition(t) for t in tools],
        "availableTools" => available_tools, "excludedTools" => excluded_tools))
    isempty(tool_group) || (payload["tools"] = tool_group)
    on_permission_request === nothing || (payload["permissions"] = JsonDict("request" => true))
    on_user_input_request === nothing || (payload["interaction"] = JsonDict("requestUserInput" => true))
    streaming === nothing || (payload["events"] = JsonDict("streaming" => streaming))
    reasoning_effort === nothing || (payload["inference"] = JsonDict("reasoningEffort" => reasoning_effort))
    if system_message !== nothing
        payload["systemMessage"] = system_message isa AbstractString ?
            JsonDict("mode" => "append", "content" => system_message) : system_message
    end
    extra === nothing || _deep_merge!(payload, extra)
    return payload
end

function _open_session(client::CopilotClient, method::String, session_id::String;
                       model=nothing, tools=Tool[], available_tools=nothing, excluded_tools=nothing,
                       on_permission_request=nothing, on_user_input_request=nothing, on_event=nothing,
                       streaming=nothing, system_message=nothing, working_directory=nothing,
                       client_name=nothing, reasoning_effort=nothing, extra=nothing)
    tools = collect(Tool, tools)
    session = CopilotSession(client, session_id, Dict(t.name => t for t in tools), on_permission_request,
                             on_user_input_request, Tuple{Int,Union{Nothing,String},Any}[], 0,
                             ReentrantLock(), Set{String}(), false, nothing, nothing)
    on_event === nothing || on(on_event, session)
    payload = _session_payload(session_id; model, tools, available_tools, excluded_tools,
                               on_permission_request, on_user_input_request, streaming,
                               system_message, working_directory, client_name, reasoning_effort, extra)
    conn = _conn(client)
    @lock client.lock client.sessions[session_id] = session
    try
        result = something(request(conn, method, payload; timeout=client.request_timeout), JsonDict())
        returned = get(result, "sessionId", session_id)
        returned == session_id ||
            error("$method returned sessionId $returned but the caller requested $session_id")
        session.workspace_path = _optstr(get(result, "workspacePath", nothing))
        session.capabilities = get(result, "capabilities", nothing)
    catch
        @lock client.lock get(client.sessions, session_id, nothing) === session &&
            delete!(client.sessions, session_id)
        rethrow()
    end
    return session
end

const _SESSION_KWARGS_DOC = """
- `model`: model id, e.g. `"gpt-5"`.
- `tools`: a vector of [`Tool`](@ref)s the model may call.
- `available_tools` / `excluded_tools`: allow/deny lists of tool names.
- `on_permission_request`: `(request, invocation::PermissionInvocation) -> result`, where
  `request` is the typed `Events.PermissionRequest` (it also reads like a `Dict`).
  Return a `Dict` such as `Dict("kind" => "approve-once")` or
  `Dict("kind" => "reject", "feedback" => "...")`, a kind string, `true`/`false`,
  or `nothing` to leave the request unanswered. See [`approve_all`](@ref).
- `on_user_input_request`: `(request::Dict, invocation) -> Dict("answer" => ..., "wasFreeform" => ...)`
  (or just the answer `String`). Enables the agent's ask-user tool.
- `on_event`: handler subscribed before the session is opened, so it sees the first events.
- `streaming`: emit `assistant.message_delta` events while the model writes.
- `system_message`: a `String` (appended) or a wire-format `Dict`.
- `working_directory`, `client_name`, `reasoning_effort`.
- `extra`: a `Dict` deep-merged into the request payload, for options not listed here.
"""

"""
    create_session(client; model=nothing, session_id=nothing, kwargs...) -> CopilotSession

Open a new session. `session_id` defaults to a random UUID.

$_SESSION_KWARGS_DOC
"""
function create_session(client::CopilotClient; session_id=nothing, kwargs...)
    sid = session_id === nothing ? string(UUIDs.uuid4()) : String(session_id)
    return _open_session(client, "session.create", sid; kwargs...)
end

"""
    resume_session(client, session_id; kwargs...) -> CopilotSession

Reattach to a stored session. Accepts the same options as [`create_session`](@ref);
tools and handlers must be supplied again.

$_SESSION_KWARGS_DOC
"""
resume_session(client::CopilotClient, session_id::AbstractString; kwargs...) =
    _open_session(client, "session.resume", String(session_id); kwargs...)

rpc(session::CopilotSession, method::AbstractString, params=JsonDict(); timeout=session.client.request_timeout) =
    _request(session.client, method, merge(JsonDict("sessionId" => session.session_id), _compact(params));
             timeout=timeout)

"""
    on(handler, session) -> unsubscribe
    on(handler, session, event_type) -> unsubscribe

Call `handler(event::SessionEvent)` for every event of the session, or only
for events whose type equals `event_type`. Works with `do` blocks. Returns a
zero-argument function that removes the subscription. Handlers run in event
order on a shared dispatcher task, so long work should be spawned.
"""
function on(handler, session::CopilotSession, event_type::Union{Nothing,AbstractString}=nothing)
    id = @lock session.lock begin
        session.next_subscription += 1
        push!(session.subscriptions, (session.next_subscription, event_type === nothing ? nothing : String(event_type), handler))
        session.next_subscription
    end
    return () -> (@lock session.lock filter!(s -> s[1] != id, session.subscriptions); nothing)
end
on(session::CopilotSession, handler) = on(handler, session)
on(session::CopilotSession, event_type::AbstractString, handler) = on(handler, session, event_type)

function _dispatch_event(session::CopilotSession, ev::SessionEvent)
    session.disconnected && return
    if ev.type == "external_tool.requested"
        _on_tool_requested(session, ev)
    elseif ev.type == "external_tool.completed"
        rid = get(ev.data, "requestId", nothing)
        rid === nothing || @lock session.lock delete!(session.pending_tools, string(rid))
    elseif ev.type == "permission.requested"
        get(ev.data, "resolvedByHook", false) === true || session.permission_handler === nothing ||
            Threads.@spawn _answer_permission(session, ev.data)
    end
    subs = @lock session.lock copy(session.subscriptions)
    for (_, filter_type, handler) in subs
        (filter_type === nothing || filter_type == ev.type) && _safe_call(handler, ev)
    end
end

function _on_tool_requested(session::CopilotSession, ev::SessionEvent)
    get(ev.data, "hasHandler", true) === false && return
    tool = get(session.tools, string(get(ev.data, "toolName", "")), nothing)
    (tool === nothing || tool.handler === nothing) && return
    rid = string(get(ev.data, "requestId", ""))
    claimed = @lock session.lock (rid in session.pending_tools ? false : (push!(session.pending_tools, rid); true))
    claimed && Threads.@spawn _run_tool(session, tool, rid, ev.data)
end

function _run_tool(session::CopilotSession, tool::Tool, rid::String, data)
    invocation = ToolInvocation(session.session_id, rid, _optstr(get(data, "toolCallId", nothing)),
                                tool.name, get(data, "arguments", nothing))
    reply = try
        JsonDict("result" => _tool_result_to_wire(Base.invokelatest(tool.handler, invocation)))
    catch err
        msg = err isa ErrorException ? err.msg : sprint(showerror, err)
        JsonDict("error" => isempty(msg) ? string(typeof(err)) : msg)
    end
    still_pending = @lock session.lock (rid in session.pending_tools ? (delete!(session.pending_tools, rid); true) : false)
    (still_pending && !session.disconnected) || return
    try
        rpc(session, "session.tools.handlePendingToolCall", merge(JsonDict("requestId" => rid), reply))
    catch err
        @warn "CopilotSDK: failed to deliver tool result" tool = tool.name exception = err
    end
end

function _answer_permission(session::CopilotSession, data)
    rid = string(get(data, "requestId", ""))
    result = try
        _permission_result(Base.invokelatest(session.permission_handler, get(data, "permissionRequest", JsonDict()),
                                             PermissionInvocation(session.session_id, rid)))
    catch err
        @warn "CopilotSDK: permission handler failed" exception = err
        JsonDict("kind" => "user-not-available")
    end
    (result === nothing || session.disconnected) && return
    try
        rpc(session, "session.permissions.handlePendingPermissionRequest",
            JsonDict("requestId" => rid, "result" => result))
    catch err
        @warn "CopilotSDK: failed to deliver permission decision" exception = err
    end
end

"""
    send(session, prompt; attachments=nothing, mode=nothing, extra=nothing) -> message_id

Queue a user message and return immediately with its message id. Follow
progress with [`on`](@ref), or use [`send_and_wait`](@ref).
`mode` is `"enqueue"` or `"immediate"`.
"""
function send(session::CopilotSession, prompt::AbstractString; attachments=nothing, mode=nothing, extra=nothing)
    params = _compact(JsonDict("prompt" => prompt, "attachments" => attachments, "mode" => mode))
    extra === nothing || _deep_merge!(params, extra)
    result = rpc(session, "session.send", params)
    return string(result["messageId"])
end

const _WAIT_EVENTS = ("user.message", "assistant.message", "session.idle", "session.error")

"""
    send_and_wait(session, prompt; timeout=60.0, kwargs...) -> Union{SessionEvent,Nothing}

Send a message and block until the session goes idle. Returns the last
`assistant.message` event of the turn (its text is `event.data["content"]`), or
`nothing` if the model sent none. Throws `SessionError` on `session.error` or an
aborted run, and `CopilotTimeoutError` after `timeout` seconds; a timeout does
not abort the run. Other keywords go to [`send`](@ref).
"""
function send_and_wait(session::CopilotSession, prompt::AbstractString; timeout::Real=60.0, kwargs...)
    outcome = Channel{Any}(1)
    state_lock = ReentrantLock()
    done = Ref(false)
    message_id = Ref{Union{Nothing,String}}(nothing)
    started = Ref(false)
    last_message = Ref{Any}(nothing)
    buffered = SessionEvent[]

    resolve(x) = @lock state_lock (done[] || (done[] = true; put!(outcome, x)); nothing)

    function observe(ev::SessionEvent)
        mid = message_id[]
        origin = get(ev.data, "originatingMessageId", nothing)
        if ev.type == "user.message" && get(ev.data, "messageId", nothing) == mid
            started[] = true
        elseif ev.type == "assistant.message" && (origin == mid || (origin === nothing && started[]))
            last_message[] = ev
            origin == mid && (started[] = true)
        elseif ev.type == "session.idle" && started[] && get(ev.data, "mode", nothing) != "autopilot"
            get(ev.data, "aborted", false) === true ?
                resolve(SessionError("The requested run was aborted before completion.", ev.data)) :
                resolve(last_message[])
        elseif ev.type == "session.error" && (origin === nothing || origin == mid)
            resolve(SessionError(string(get(ev.data, "message", "session error")), ev.data))
        end
    end

    unsubscribe = on(session) do ev
        (ev.agent_id === nothing && ev.type in _WAIT_EVENTS) || return
        @lock state_lock (message_id[] === nothing ? push!(buffered, ev) : observe(ev))
    end
    timer = Timer(timeout) do _
        resolve(CopilotTimeoutError("Timeout after $(timeout)s waiting for session.idle"))
    end
    try
        mid = send(session, prompt; kwargs...)
        @lock state_lock begin
            message_id[] = mid
            foreach(observe, buffered)
            empty!(buffered)
        end
        result = take!(outcome)
        result isa Exception && throw(result)
        return result
    finally
        close(timer)
        unsubscribe()
    end
end

"""
    abort(session)

Abort the message the session is currently processing. The session stays usable.
"""
abort(session::CopilotSession) = (rpc(session, "session.abort"); nothing)

"""
    disconnect(session)

Detach from the session (`session.detach`). Its stored state is kept, so it can
be resumed later; use [`delete_session`](@ref) to remove it permanently.
"""
function disconnect(session::CopilotSession)
    session.disconnected && return nothing
    result = nothing
    for _ in 1:2
        result = rpc(session, "session.detach")
        (result isa AbstractDict && get(result, "success", true) === false) || break
    end
    _check_success(result, "Failed to disconnect session $(session.session_id)")
    session.disconnected = true
    client = session.client
    @lock client.lock get(client.sessions, session.session_id, nothing) === session &&
        delete!(client.sessions, session.session_id)
    return nothing
end
