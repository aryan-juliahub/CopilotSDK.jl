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

function _open_session(client::CopilotClient, method::String, session_id::String; server_assigned::Bool=false,
                       kwargs...)
    setup = _session_setup(client, method, session_id, kwargs)
    server_assigned && delete!(setup.payload, "sessionId")
    cb = setup.callbacks
    handled = Dict(t.name => t for t in setup.tools)
    session = CopilotSession(client, session_id, handled, setup.permission_handler,
                             setup.user_input_handler, Tuple{Int,Union{Nothing,String},Any}[], 0,
                             ReentrantLock(), Set{String}(), false, nothing, JsonDict(), cb)
    setup.on_event === nothing || on(setup.on_event, session)
    if client.session_fs !== nothing
        cb.session_fs_factory === nothing &&
            throw(ArgumentError("state.create_session_fs_provider is required when the client has session_fs"))
        cb.session_fs_provider = _check_session_fs_provider(client, cb.session_fs_factory(session))
    end
    registration = cb.github_token_registration
    registration === nothing ||
        @lock client.lock client.github_token_providers[registration] = (setup.github_token_provider, session_id)
    conn = _conn(client)
    if server_assigned
        @lock client.lock begin
            client.extras[:pending_server_ids] = get(client.extras, :pending_server_ids, 0) + 1
            get!(Vector{Pair{String,Any}}, client.extras, :unrouted_events)
        end
    else
        @lock client.lock client.sessions[session_id] = session
    end
    try
        result = something(request(conn, method, setup.payload; timeout=client.request_timeout), JsonDict())
        returned = get(result, "sessionId", server_assigned ? nothing : session_id)
        if server_assigned
            returned isa AbstractString || error("$method response did not include a sessionId")
            session.session_id = session_id = String(returned)
            @lock client.lock begin
                client.sessions[session_id] = session
                registration === nothing ||
                    (client.github_token_providers[registration] = (setup.github_token_provider, session_id))
                _release_unrouted!(client, session)
                server_assigned = false
            end
        end
        returned == session_id ||
            error("$method returned sessionId $returned but the caller requested $session_id")
        session.workspace_path = _optstr(get(result, "workspacePath", nothing))
        caps = get(result, "capabilities", nothing)
        caps isa AbstractDict && (session.capabilities = _to_json(caps))
        cb.mcp_auth === nothing ||
            request(conn, "session.eventLog.registerInterest",
                    JsonDict("sessionId" => session_id, "eventType" => "mcp.oauth_required");
                    timeout=client.request_timeout)
        setup.patch === nothing || rpc(session, "session.options.update", setup.patch)
    catch
        @lock client.lock begin
            server_assigned && _release_unrouted!(client, nothing)
            get(client.sessions, session_id, nothing) === session && delete!(client.sessions, session_id)
            registration === nothing || delete!(client.github_token_providers, registration)
        end
        rethrow()
    end
    return session
end

# Events for a session whose id the runtime is still assigning are held until it is
# registered, then delivered in order. Call with the client lock held.
function _release_unrouted!(client::CopilotClient, session)
    held = client.extras[:unrouted_events]
    mine = session === nothing ? Pair{String,Any}[] : filter(p -> p.first == session.session_id, held)
    session === nothing || filter!(p -> p.first != session.session_id, held)
    remaining = client.extras[:pending_server_ids] -= 1
    remaining == 0 && (delete!(client.extras, :unrouted_events); delete!(client.extras, :pending_server_ids))
    for (_, ev) in mine
        _dispatch_event(session, SessionEvent(ev))
    end
end

const _SESSION_KWARGS_DOC = """
Options are grouped like upstream's `create_session`. Each group is a `NamedTuple` (or a
`Dict{Symbol}`) with snake_case keys, converted to the runtime's camelCase wire names; a
`String`-keyed `Dict` is sent verbatim. Callbacks are only accepted where listed.

Top level: `model`, `name`, `client_name`, `system_message` (a `String` to append, or
`(; mode="append"|"replace"|"customize", content, sections=Dict(id => (; action, content)))`
where a section `action` may be a function `content -> new_content` for a
`systemMessage.transform` callback), `working_directory`, `diagnostics`, `cloud`,
`config_directory`, `enable_config_discovery`, `session_lifecycle_mode`
(`"foreground"`/`"background"`), `extension_sources`, `extension_paths`; on resume also
`continue_pending_work`, `suppress_resume_event`, `allow_transcript_recovery`.

Groups (callbacks in **bold**):
- `permissions`: **`on_request`** `(request, inv::PermissionInvocation) -> decision`, `mode`, `sandbox`.
- `inference`: `reasoning_effort`, `reasoning_summary`, `context_tier`, `allow_multiple_tool_calls`,
  `providers` (BYOK; each may carry **`bearer_token_provider`** `args -> token`), `models`,
  `default_provider`, `enable_citations`, `capabilities`.
- `tools`: `definitions` (a vector of [`Tool`](@ref)), `available_tools` / `excluded_tools` (names or a
  [`ToolSet`](@ref)), `search` (`(; enabled, defer_threshold)`), `image_generation`, `large_output`
  (`(; enabled, max_size_bytes, output_directory)`), `manage_schedule_enabled`.
- `interaction`: **`on_user_input_request`**, **`on_shell_authentication_request`**,
  **`on_elicitation_request`**, **`on_exit_plan_mode_request`**, **`on_auto_mode_switch_request`**,
  `auto_mode_recovery`, `commands` (a vector of [`CommandDefinition`](@ref)), `ask_user_variant`.
- `hooks`: `handlers` (a [`SessionHooks`](@ref)), `directories`, `enable_repository_hooks`, `enable_host_hooks`.
- `mcp`: `servers` (`Dict(name => (; command, args, env, working_directory, tools, ...))` or
  `(; type="http", url, headers)`), **`on_auth_request`**, `env_value_mode` (default `"direct"`),
  `disabled_servers`, `oauth_token_storage`, `auth_client_id_metadata_url`, `enable_apps`.
- `agents`: `definitions` (custom agents: `(; name, prompt, description, tools, mcp_servers, ...)`),
  `default`, `selected`, `directories`, `included_builtin_agents`, `excluded_builtin_agents`,
  `local_discovery_only`.
- `skills`: `directories`, `disabled_skills`, `enabled`, `included_builtin_skills`, **`provider`**
  (see [`list_skills`](@ref)).
- `instructions`: `directories`, `organization_text`, `on_demand_discovery`,
  `skip_custom_instructions`, `refresh_custom_instructions`.
- `execution`: `max_tool_turns`, `limits` (`(; max_ai_credits)`), `autopilot`.
- `state`: `infinite_sessions`, `memory` (`(; enabled, mode, store_memory=memory -> nothing)`),
  **`create_session_fs_provider`** `session -> provider`, `enable_cross_session_store`, ...
- `github`: `token`, **`token_provider`** `args -> token`, `capi`, `telemetry_enabled`,
  `fetch_managed_settings`, `interactive_user`, `mcp`.
- `events`: `streaming`, `include_sub_agent_streaming_events` (default `true`), **`on_event`**.
- `canvases`: `definitions`, `request_renderer`, `provider`, `open`, **`handler`**.
- `filesystem`, `experiments`, `git`, `plugins` (`directories`), `extensions`, `policy`
  (`managed_settings`, `excluded_managed_settings`, `enforce_managed_model_defaults`).

Shorthands kept from earlier versions: `tools::Vector{Tool}`, `available_tools`, `excluded_tools`,
`on_permission_request`, `on_user_input_request`, `on_elicitation_request`, `on_event`, `streaming`,
`reasoning_effort`, `mcp_servers`, `custom_agents`, `skill_directories`, `commands`,
`hooks::SessionHooks`, and `extra` (a `Dict` deep-merged into the wire request last).

`on_permission_request` returns a `Dict` such as `Dict("kind" => "approve-once")`, an `Rpc`
decision struct, a kind string, `true`/`false`, `nothing` (leave the request unanswered) or
[`attributed`](@ref)`(decision, context)`. `on_user_input_request(request::Dict, inv)` returns
`Dict("answer" => ..., "wasFreeform" => ...)` or just the answer `String`.
"""

"""
    create_session(client; model=nothing, session_id=nothing, kwargs...) -> CopilotSession

Open a new session. `session_id` defaults to a random UUID, except for `cloud` sessions,
which take the id the runtime assigns.

$_SESSION_KWARGS_DOC
"""
function create_session(client::CopilotClient; session_id=nothing, kwargs...)
    server_assigned = session_id === nothing && get(kwargs, :cloud, nothing) !== nothing
    sid = session_id === nothing ? string(UUIDs.uuid4()) : String(session_id)
    return _open_session(client, "session.create", sid; server_assigned, kwargs...)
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
    _handle_broadcast(session, ev)
    subs = @lock session.lock copy(session.subscriptions)
    for (_, filter_type, handler) in subs
        (filter_type === nothing || filter_type == ev.type) && _safe_call(handler, ev)
    end
end

function _handle_broadcast(session::CopilotSession, ev::SessionEvent)
    cb = session.callbacks
    t = ev.type
    if t == "external_tool.requested"
        _on_tool_requested(session, ev)
    elseif t == "external_tool.completed"
        rid = get(ev.data, "requestId", nothing)
        rid === nothing || @lock session.lock delete!(session.pending_tools, string(rid))
    elseif t == "permission.requested"
        get(ev.data, "resolvedByHook", false) === true || session.permission_handler === nothing ||
            Threads.@spawn _answer_permission(session, ev.data)
    elseif t == "mcp.oauth_required"
        get(ev.data, "requestId", nothing) === nothing && return
        if cb.mcp_auth === nothing
            @warn "CopilotSDK: MCP OAuth request without an mcp.on_auth_request handler" session = session.session_id
        else
            Threads.@spawn _answer_mcp_auth(session, ev.data)
        end
    elseif t == "command.execute"
        (get(ev.data, "requestId", nothing) === nothing || get(ev.data, "commandName", nothing) === nothing) && return
        Threads.@spawn _run_command(session, ev.data)
    elseif t == "elicitation.requested"
        (cb.elicitation === nothing || get(ev.data, "requestId", nothing) === nothing) && return
        Threads.@spawn _answer_elicitation(session, ev.data)
    elseif t == "capabilities.changed"
        ui = get(ev.data, "ui", nothing)
        ui === nothing && return
        current = get!(JsonDict, session.capabilities, "ui")
        for (k, v) in _to_json(ui)
            v === nothing || (current[k] = v)
        end
    elseif t == "session.canvas.opened"
        id = get(ev.data, "instanceId", nothing)
        id === nothing || @lock session.lock cb.open_canvases[string(id)] = ev.data
    elseif t == "session.canvas.closed"
        id = get(ev.data, "instanceId", nothing)
        id === nothing || @lock session.lock delete!(cb.open_canvases, string(id))
    end
end

function _on_tool_requested(session::CopilotSession, ev::SessionEvent)
    get(ev.data, "hasHandler", true) === false && return
    tool = get(session.tools, string(get(ev.data, "toolName", "")), nothing)
    (tool === nothing || tool.handler === nothing) && return
    rid = string(get(ev.data, "requestId", ""))
    claimed = @lock session.lock (rid in session.pending_tools ? false : (push!(session.pending_tools, rid); true))
    claimed && Threads.@spawn _run_tool(session, tool, rid, ev.data, ev.agent_id)
end

const TOOL_SEARCH_TOOL_NAME = "tool_search_tool"

function _run_tool(session::CopilotSession, tool::Tool, rid::String, data, agent_id=nothing)
    available = nothing
    if tool.name == TOOL_SEARCH_TOOL_NAME
        available = try
            SessionRpc.Tools.get_current_metadata(session).tools
        catch err
            @debug "CopilotSDK: tool metadata snapshot failed" exception = err
            nothing
        end
    end
    progress = function (message)
        session.disconnected && return
        try
            rpc(session, "session.tools.reportProgress", to_dict(Rpc.ToolsReportProgressRequest(; request_id=rid, message)))
        catch err
            @debug "CopilotSDK: tool progress not delivered" exception = err
        end
    end
    invocation = ToolInvocation(session.session_id, rid, _optstr(get(data, "toolCallId", nothing)),
                                tool.name, get(data, "arguments", nothing), agent_id, available, progress)
    reply = try
        JsonDict("result" => _tool_result_to_wire(Base.invokelatest(tool.handler, invocation)))
    catch err
        JsonDict("error" => _error_text(err))
    end
    still_pending = @lock session.lock (rid in session.pending_tools ? (delete!(session.pending_tools, rid); true) : false)
    (still_pending && !session.disconnected) || return
    try
        rpc(session, "session.tools.handlePendingToolCall", merge(JsonDict("requestId" => rid), reply))
    catch err
        @warn "CopilotSDK: failed to deliver tool result" tool = tool.name exception = err
    end
end

function _error_text(err)
    msg = err isa ErrorException ? err.msg : sprint(showerror, err)
    return isempty(msg) ? string(typeof(err)) : msg
end

function _split_attribution(result)
    result isa Attributed || return result, nothing
    return result.result, _wire(result.decision_context)
end

function _answer_permission(session::CopilotSession, data)
    rid = string(get(data, "requestId", ""))
    inv = PermissionInvocation(session.session_id, rid;
                               managed_settings_enabled=session.callbacks.managed_settings_enabled,
                               prompt_request=get(data, "promptRequest", nothing),
                               assisted_approval_assessment=get(data, "assistedApprovalAssessment", nothing),
                               program_tool_call_id=get(data, "programToolCallId", nothing))
    result, context = try
        raw, ctx = _split_attribution(Base.invokelatest(session.permission_handler,
                                                         get(data, "permissionRequest", JsonDict()), inv))
        _permission_result(raw), ctx
    catch err
        @warn "CopilotSDK: permission handler failed" exception = err
        JsonDict("kind" => "user-not-available"), nothing
    end
    (result === nothing || session.disconnected) && return
    req = try
        Rpc.PermissionDecisionRequest(; request_id=rid, result=result, decision_context=context)
    catch err
        @warn "CopilotSDK: permission handler returned an invalid decision" exception = err
        Rpc.PermissionDecisionRequest(; request_id=rid, result=JsonDict("kind" => "user-not-available"))
    end
    _send_reply(session, "session.permissions.handlePendingPermissionRequest", req, "permission decision")
end

"""
    _send_reply(session, method, request::CopilotObject, what)

Send a typed answer to a pending runtime request, logging instead of throwing on failure.
"""
function _send_reply(session::CopilotSession, method::String, req, what)
    session.disconnected && return false
    try
        rpc(session, method, to_dict(req))
        return true
    catch err
        @warn "CopilotSDK: failed to deliver $what" exception = err
        return false
    end
end

"""
    send(session, prompt; attachments=nothing, mode=nothing, source=nothing, agent_mode=nothing,
         request_headers=nothing, display_prompt=nothing, client_turn_id=nothing,
         response_schema=nothing, max_tool_turns=nothing, extra=nothing) -> message_id

Queue a user message and return immediately with its message id. Follow
progress with [`on`](@ref), or use [`send_and_wait`](@ref).

- `attachments`: e.g. `[(; type="file", path="/abs/img.png")]` or
  `[(; type="blob", data=base64, mime_type="image/png")]`.
- `mode`: `"enqueue"` or `"immediate"` (steer the running turn).
- `source`: `"user"`, `"system"`, `"agent-<id>"` or `"automation-<id>"`.
- `agent_mode`: `"interactive"`, `"plan"`, `"autopilot"` or `"shell"`.
- `request_headers`: extra HTTP headers for this turn's model requests.
- `display_prompt`: text shown in the timeline instead of `prompt`.
- `response_schema`: a JSON schema `Dict`; the final reply is JSON matching it (structured output).
- `max_tool_turns`: override the session's model-turn limit for this message.
- `extra`: a `Dict` deep-merged into the request.
"""
function send(session::CopilotSession, prompt::AbstractString; kwargs...)
    result = rpc(session, "session.send", _send_params(prompt; kwargs...))
    return string(result["messageId"])
end

function _send_params(prompt; attachments=nothing, mode=nothing, source=nothing, agent_mode=nothing,
                      request_headers=nothing, display_prompt=nothing, client_turn_id=nothing,
                      response_schema=nothing, max_tool_turns=nothing, extra=nothing)
    params = _compact(JsonDict("prompt" => prompt, "attachments" => _wire(attachments), "mode" => _wire(mode),
                               "source" => _wire(source), "agentMode" => _wire(agent_mode),
                               "requestHeaders" => _wire(request_headers), "displayPrompt" => display_prompt,
                               "clientTurnId" => client_turn_id, "maxToolTurns" => max_tool_turns))
    if response_schema !== nothing
        params["responseFormat"] = JsonDict("type" => "json_schema",
                                            "jsonSchema" => JsonDict("name" => "response", "strict" => true,
                                                                     "schema" => _wire(response_schema)))
    end
    extra === nothing || _deep_merge!(params, extra)
    return params
end

const _WAIT_EVENTS = ("user.message", "assistant.message", "session.idle", "session.error")
const _COMPLETION_EVENTS = ("session.idle", "session.autopilot_stopped", "session.error")

"""
    send_and_wait(session, prompt; timeout=60.0, kwargs...) -> Union{SessionEvent,Nothing}

Send a message and block until its run finishes. Returns the last
`assistant.message` event of the turn (its text is `event.data["content"]`), or
`nothing` if the model sent none. Throws `SessionError` on `session.error` or an
aborted run, and `CopilotTimeoutError` after `timeout` seconds; a timeout does
not abort the run. Other keywords go to [`send`](@ref).

Runtimes with `session.sendAndWait` complete the wait server-side, correlated with this
message; older runtimes fall back to watching for `session.idle`. Either way, handlers
registered with [`on`](@ref) see the completion event before this returns.
"""
function send_and_wait(session::CopilotSession, prompt::AbstractString; timeout::Real=60.0, kwargs...)
    params = _send_params(prompt; kwargs...)
    structured = haskey(params, "responseFormat")
    if session.callbacks.server_send_and_wait
        outcome = _send_with_completion(session, params, timeout)
        if outcome !== nothing
            response, aborted = outcome
            aborted && throw(SessionError("The requested run was aborted before completion.", nothing))
            structured && (response === nothing || isempty(strip(string(get(response.data, "content", ""))))) &&
                throw(SessionError("Run completed without a structured assistant response", nothing))
            return response
        end
    end
    return _send_and_wait_events(session, params, timeout)
end

function _send_with_completion(session::CopilotSession, params, timeout)
    dispatched = Set{String}()
    seen = Base.Event()
    boundary = Ref{Union{Nothing,String}}(nothing)
    state = ReentrantLock()
    unsubscribe = on(session) do ev
        (ev.agent_id === nothing && ev.type in _COMPLETION_EVENTS && ev.id !== nothing) || return
        @lock state (push!(dispatched, ev.id); ev.id == boundary[] && notify(seen))
    end
    drain(id) = begin
        id isa AbstractString || return
        @lock state (boundary[] = id; id in dispatched && notify(seen))
        timedwait(() -> @lock(state, boundary[] in dispatched), Float64(timeout)) == :ok ||
            throw(CopilotTimeoutError("Timeout after $(timeout)s waiting for the completion event"))
    end
    try
        result = try
            rpc(session, "session.sendAndWait", params; timeout=Float64(timeout))
        catch err
            if err isa RpcError && err.code == -32601
                session.callbacks.server_send_and_wait = false
                return nothing
            end
            err isa RpcError && err.data isa AbstractDict && drain(get(err.data, "completionEventId", nothing))
            err isa RpcError && throw(SessionError(err.message, err.data))
            rethrow()
        end
        result = something(result, JsonDict())
        drain(get(result, "completionEventId", nothing))
        raw = get(result, "response", nothing)
        response = raw isa AbstractDict ? SessionEvent(raw) : nothing
        response !== nothing && (response.agent_id !== nothing || response.type != "assistant.message") &&
            error("The runtime returned a non-assistant response")
        return response, get(result, "aborted", false) === true
    finally
        unsubscribe()
    end
end

function _send_and_wait_events(session::CopilotSession, params, timeout::Real)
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
        mid = string(rpc(session, "session.send", params)["messageId"])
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
    send_and_wait_structured(session, prompt, schema; timeout=60.0, kwargs...) -> Any

Ask for a reply matching the JSON schema `schema` (structured output) and return it
parsed (`JSON.parse` of the final assistant message). `mode="immediate"` is rejected.
"""
function send_and_wait_structured(session::CopilotSession, prompt::AbstractString, schema; mode=nothing, kwargs...)
    mode == "immediate" && throw(ArgumentError("Structured output cannot be requested on an immediate steering message"))
    reply = send_and_wait(session, prompt; response_schema=schema, mode, kwargs...)
    reply === nothing && throw(SessionError("Run completed without a structured assistant response", nothing))
    return JSON.parse(string(reply.data["content"]))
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
    _forget_session_registrations!(client, session)
    return nothing
end
