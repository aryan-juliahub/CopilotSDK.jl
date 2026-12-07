"""
    _callback_session(client, params) -> CopilotSession

The open session a runtime → client request is about; throws an `RpcError` otherwise.
"""
function _callback_session(client::CopilotClient, params)
    sid = params isa AbstractDict ? get(params, "sessionId", nothing) : nothing
    sid isa AbstractString || throw(RpcError(-32602, "Missing sessionId"))
    session = @lock client.lock get(client.sessions, sid, nothing)
    session === nothing && throw(RpcError(-32603, "Session not found: $sid"))
    return session
end

function _copy_request_id!(req, params)
    rid = get(params, "requestId", nothing)
    rid isa AbstractString && !isempty(rid) && (req["requestId"] = rid)
    return req
end

_strip_session(params) = Dict{String,Any}(k => v for (k, v) in params if k != "sessionId")
_invocation(session::CopilotSession) = (; session_id=session.session_id)

function _register_session_callbacks!(client::CopilotClient)
    h = client.request_handlers
    h["userInput.request"] = p -> _handle_user_input(client, p)
    h["hooks.invoke"] = p -> _handle_hooks_invoke(client, p)
    h["exitPlanMode.request"] = p -> _handle_exit_plan_mode(client, p)
    h["autoModeSwitch.request"] = p -> _handle_auto_mode_switch(client, p)
    h["systemMessage.transform"] = p -> _handle_system_message_transform(client, p)
    h["shellAuthentication.request"] = p -> _handle_shell_auth(client, p)
    h["shellAuthentication.cancel"] = p -> _handle_shell_auth_cancel(client, p)
    h["skillProvider.list"] = CancellableHandler(p -> _handle_skill_list(client, p))
    h["skillProvider.read"] = CancellableHandler(p -> _handle_skill_read(client, p))
    h["memoryStore.store"] = CancellableHandler(p -> _handle_memory_store(client, p))
    h["providerToken.getToken"] = p -> _handle_provider_token(client, p)
    h["gitHubToken.getToken"] = p -> _handle_github_token(client, p)
    _register_session_fs_handlers!(client)
    return nothing
end

function _handle_user_input(client::CopilotClient, params)
    session = _callback_session(client, params)
    handler = session.user_input_handler
    handler === nothing && throw(RpcError(-32601, "No user input handler registered for session $(session.session_id)"))
    get(params, "question", nothing) isa AbstractString || throw(RpcError(-32602, "invalid user input request payload"))
    req = Dict{String,Any}("question" => params["question"],
                           "choices" => something(get(params, "choices", nothing), Any[]),
                           "allowFreeform" => something(get(params, "allowFreeform", nothing), true))
    _copy_request_id!(req, params)
    haskey(params, "imageAttachmentConstraints") && (req["imageAttachmentConstraints"] = params["imageAttachmentConstraints"])
    raw, context = _split_attribution(Base.invokelatest(handler, req, _invocation(session)))
    raw isa AbstractString && (raw = JsonDict("answer" => raw, "wasFreeform" => true))
    reply = _wire(raw)
    context === nothing || (reply["decisionContext"] = context)
    return reply
end

function _hook_error_text(err)
    err isa AbstractDict || return err
    msg = get(err, "message", nothing)
    return msg isa AbstractString ? msg : JSON.json(err)
end

"""
    _hook_input(hook_type, input) -> Dict

Normalize a hook's wire input: `cwd` becomes `workingDirectory`, an epoch-millisecond
`timestamp` becomes a UTC `DateTime`, and an error object becomes its message.
"""
function _hook_input(hook_type::AbstractString, input)
    d = input isa AbstractDict ? Dict{String,Any}(string(k) => v for (k, v) in input) : Dict{String,Any}()
    haskey(d, "cwd") && (d["workingDirectory"] = pop!(d, "cwd"))
    haskey(d, "stop_hook_active") && (d["stopHookActive"] = pop!(d, "stop_hook_active"))
    ts = get(d, "timestamp", nothing)
    ts isa Real && !(ts isa Bool) && (d["timestamp"] = Dates.unix2datetime(ts / 1000))
    hook_type in ("errorOccurred", "sessionEnd") && haskey(d, "error") && (d["error"] = _hook_error_text(d["error"]))
    return d
end

function _handle_hooks_invoke(client::CopilotClient, params)
    session = _callback_session(client, params)
    hook_type = get(params, "hookType", nothing)
    hook_type isa AbstractString || throw(RpcError(-32602, "Invalid hooks invoke payload"))
    hooks = session.callbacks.hooks
    field = get(_HOOK_FIELDS, hook_type, nothing)
    handler = hooks === nothing || field === nothing ? nothing : getfield(hooks, field)
    handler === nothing && return JsonDict()
    output = try
        out = Base.invokelatest(handler, _hook_input(hook_type, get(params, "input", nothing)), _invocation(session))
        if out isa AbstractDict && get(out, "modifiedResult", nothing) isa ToolResult
            out = merge(Dict{String,Any}(string(k) => v for (k, v) in out),
                        Dict{String,Any}("modifiedResult" => _to_wire(out["modifiedResult"])))
        end
        out
    catch err
        @warn "CopilotSDK: hook handler failed" hook = hook_type exception = err
        nothing
    end
    return output === nothing ? JsonDict() : JsonDict("output" => _wire(output))
end

function _handle_exit_plan_mode(client::CopilotClient, params)
    session = _callback_session(client, params)
    get(params, "summary", nothing) isa AbstractString && get(params, "actions", nothing) isa AbstractVector &&
        get(params, "recommendedAction", nothing) isa AbstractString ||
        throw(RpcError(-32602, "invalid exit plan mode request payload"))
    handler = session.callbacks.exit_plan_mode
    handler === nothing && return JsonDict("approved" => true)
    req = Dict{String,Any}("summary" => params["summary"], "actions" => params["actions"],
                           "recommendedAction" => params["recommendedAction"])
    get(params, "planContent", nothing) === nothing || (req["planContent"] = params["planContent"])
    _copy_request_id!(req, params)
    raw, context = _split_attribution(Base.invokelatest(handler, req, _invocation(session)))
    raw === true && (raw = JsonDict("approved" => true))
    raw === false && (raw = JsonDict("approved" => false))
    reply = _wire(raw)
    context === nothing || (reply["decisionContext"] = context)
    return reply
end

function _handle_auto_mode_switch(client::CopilotClient, params)
    session = _callback_session(client, params)
    handler = session.callbacks.auto_mode_switch
    handler === nothing && return JsonDict("response" => "no")
    req = Dict{String,Any}(k => v for (k, v) in params
                           if k in ("errorCode", "retryAfterSeconds", "autoModeRecovery", "requestId") && v !== nothing)
    response = Base.invokelatest(handler, req, _invocation(session))
    return JsonDict("response" => string(_wire(response)))
end

function _handle_system_message_transform(client::CopilotClient, params)
    session = _callback_session(client, params)
    sections = get(params, "sections", nothing)
    sections isa AbstractDict || throw(RpcError(-32602, "invalid systemMessage.transform payload"))
    out = JsonDict()
    for (id, section) in sections
        content = string(get(section, "content", ""))
        f = get(session.callbacks.transforms, id, nothing)
        new = content
        if f !== nothing
            try
                r = Base.invokelatest(f, content)
                r === nothing || (new = string(r))
            catch err
                @warn "CopilotSDK: system message transform failed" section = id exception = err
            end
        end
        out[id] = JsonDict("content" => new)
    end
    return JsonDict("sections" => out)
end

function _handle_shell_auth(client::CopilotClient, params)
    cancel = JsonDict("action" => "cancel")
    sid, rid = get(params, "sessionId", nothing), get(params, "requestId", nothing)
    (sid isa AbstractString && rid isa AbstractString && get(params, "program", nothing) isa AbstractString &&
     get(params, "prompt", nothing) isa AbstractString &&
     get(params, "inputKind", nothing) in ("secret", "text", "confirm")) || return cancel
    key = (String(sid), String(rid))
    cancelled = Base.Event()
    closed = Threads.Atomic{Bool}(false)
    session = @lock client.lock begin
        s = get(client.sessions, sid, nothing)
        (s === nothing || haskey(client.shell_auth_pending, key)) && return cancel
        client.shell_auth_pending[key] = (cancelled, closed)
        s
    end
    try
        handler = session.callbacks.shell_authentication
        handler === nothing && return cancel
        req = Dict{String,Any}("requestId" => rid, "program" => params["program"], "prompt" => params["prompt"],
                               "inputKind" => params["inputKind"],
                               "command" => something(_optstr(get(params, "command", nothing)), ""),
                               "cwd" => something(_optstr(get(params, "cwd", nothing)), ""))
        outcome = Channel{Tuple{Symbol,Any}}(2)
        Threads.@spawn put!(outcome, (:answer, try
            Base.invokelatest(handler, req, (; session_id=session.session_id, cancelled))
        catch err
            @error "CopilotSDK: shell authentication handler failed" error_type = typeof(err)
            nothing
        end))
        Threads.@spawn (wait(cancelled); put!(outcome, (:cancelled, nothing)))
        kind, result = take!(outcome)
        notify(cancelled)
        (kind === :cancelled || closed[]) && return cancel
        (result isa AbstractDict && get(result, "action", nothing) == "accept" &&
         get(result, "value", nothing) isa AbstractString) || return cancel
        return JsonDict("action" => "accept", "value" => result["value"])
    finally
        @lock client.lock get(client.shell_auth_pending, key, (nothing,))[1] === cancelled &&
            delete!(client.shell_auth_pending, key)
    end
end

function _handle_shell_auth_cancel(client::CopilotClient, params)
    sid, rid = get(params, "sessionId", nothing), get(params, "requestId", nothing)
    if sid isa AbstractString && rid isa AbstractString
        pending = @lock client.lock get(client.shell_auth_pending, (String(sid), String(rid)), nothing)
        if pending !== nothing
            pending[2][] = true
            notify(pending[1])
        end
    end
    return JsonDict()
end

"""
    list_skills(provider) -> Vector
    read_skill(provider, name) -> Union{String,Nothing}

The two operations of a skill provider (`skills=(; provider=p)`). Define methods for your own
type, or pass a `NamedTuple` `(; list_skills=() -> [...], read_skill=name -> markdown)`.
`list_skills` returns descriptors such as `Dict("name" => "deploy", "description" => "...")`
(or `Rpc.SkillProviderDescriptor`s); `read_skill` returns the skill's markdown, or `nothing`.
"""
function list_skills end
list_skills(p::NamedTuple) = p.list_skills()
"""
    read_skill(provider, name) -> Union{String,Nothing}

See [`list_skills`](@ref).
"""
function read_skill end
read_skill(p::NamedTuple, name) = p.read_skill(name)

function _skill_provider_call(session, op, f)
    provider = session.callbacks.skill_provider
    provider === nothing && throw(RpcError(-32603, "No skill provider for session: $(session.session_id)"))
    try
        return Base.invokelatest(f, provider)
    catch err
        @warn "CopilotSDK: skill provider $op failed" session = session.session_id exception = err
        throw(RpcError(-32603, "Skill provider $op failed"))
    end
end

function _handle_skill_list(client::CopilotClient, params)
    session = _callback_session(client, params)
    skills = _skill_provider_call(session, "listSkills", list_skills)
    return JsonDict("skills" => skills === nothing ? Any[] : Any[_wire(s) for s in skills])
end

function _handle_skill_read(client::CopilotClient, params)
    session = _callback_session(client, params)
    name = get(params, "name", nothing)
    name isa AbstractString || throw(RpcError(-32602, "Missing name"))
    markdown = _skill_provider_call(session, "readSkill", p -> read_skill(p, name))
    return JsonDict("markdown" => markdown === nothing ? nothing : string(markdown))
end

function _handle_memory_store(client::CopilotClient, params)
    session = @lock client.lock get(client.sessions, get(params, "sessionId", ""), nothing)
    session === nothing && throw(RpcError(-32603, "Memory store owner is unavailable"))
    store = session.callbacks.memory_store
    store === nothing && throw(RpcError(-32603, "No memory store is registered"))
    memory = Dict{String,Any}("session_id" => session.session_id)
    for key in ("subject", "fact", "citations", "reason")
        v = get(params, key, nothing)
        v isa AbstractString || throw(RpcError(-32602, "Missing $key"))
        memory[key] = v
    end
    try
        Base.invokelatest(store, memory)
    catch err
        @warn "CopilotSDK: memory store callback failed" session = session.session_id exception = err
        throw(RpcError(-32603, "Memory store callback failed"))
    end
    return nothing
end

function _handle_provider_token(client::CopilotClient, params)
    req = from_dict(Rpc.ProviderTokenGetTokenRequest, params)
    session = _callback_session(client, params)
    callback = get(session.callbacks.bearer_token_providers, req.provider_name, nothing)
    callback === nothing &&
        throw(RpcError(-32603, "No bearer-token provider registered for provider: $(repr(req.provider_name))"))
    token = Base.invokelatest(callback, (; provider_name=req.provider_name, session_id=req.session_id))
    return to_dict(Rpc.ProviderTokenAcquireResult(; token=string(token)))
end

function _handle_github_token(client::CopilotClient, params)
    req = from_dict(Rpc.GitHubTokenAcquireRequest, params)
    registration = @lock client.lock get(client.github_token_providers, req.registration_id, nothing)
    registration === nothing &&
        throw(RpcError(-32603, "No GitHub token provider registered for registration ID $(repr(req.registration_id))"))
    provider, owner = registration
    result = Base.invokelatest(provider, (; host=req.host, session_id=something(req.session_id, owner),
                                          reason=string(req.reason)))
    result === nothing && return JsonDict("kind" => "cancelled")
    result isa AbstractString && return JsonDict("kind" => "token", "token" => String(result))
    return _wire(result)
end

function _forget_session_registrations!(client::CopilotClient, session::CopilotSession)
    id = session.callbacks.github_token_registration
    id === nothing || @lock client.lock delete!(client.github_token_providers, id)
    return nothing
end

function _answer_mcp_auth(session::CopilotSession, data)
    rid = string(data["requestId"])
    request = data
    result = try
        r = Base.invokelatest(session.callbacks.mcp_auth, request, _invocation(session))
        r isa AbstractString && (r = JsonDict("accessToken" => r))
        if r !== nothing && get(r, "kind", nothing) == "cancelled"
            JsonDict("kind" => "cancelled")
        elseif r !== nothing && get(r, "accessToken", nothing) !== nothing
            _compact(JsonDict("kind" => "token", "accessToken" => r["accessToken"],
                              "expiresIn" => get(r, "expiresIn", nothing), "tokenType" => get(r, "tokenType", nothing)))
        elseif r !== nothing && get(r, "kind", nothing) == "runtimeRefresh" &&
               get(data, "runtimeRefreshSupported", false) === true
            JsonDict("kind" => "runtimeRefresh")
        else
            JsonDict("kind" => "cancelled")
        end
    catch err
        @warn "CopilotSDK: MCP auth handler failed" exception = err
        JsonDict("kind" => "cancelled")
    end
    _send_reply(session, "session.mcp.oauth.handlePendingRequest",
                Rpc.McpOauthHandlePendingRequest(; request_id=rid, result), "MCP auth result")
end

function _run_command(session::CopilotSession, data)
    rid = string(data["requestId"])
    name = string(data["commandName"])
    command = get(session.callbacks.commands, name, nothing)
    error = nothing
    if command === nothing
        error = "Unknown command: $name"
    else
        ctx = CommandContext(session.session_id, string(something(get(data, "command", nothing), "")), name,
                             string(something(get(data, "args", nothing), "")))
        try
            Base.invokelatest(command.handler, ctx)
        catch err
            error = _error_text(err)
        end
    end
    _send_reply(session, "session.commands.handlePendingCommand",
                Rpc.CommandsHandlePendingCommandRequest(; request_id=rid, error), "command result")
end

function _answer_elicitation(session::CopilotSession, data)
    rid = string(data["requestId"])
    result, context = try
        raw, ctx = _split_attribution(Base.invokelatest(session.callbacks.elicitation, data, _invocation(session)))
        raw = _wire(raw)
        haskey(raw, "decisionContext") && ctx === nothing && (ctx = pop!(raw, "decisionContext"))
        get!(raw, "action", "cancel")
        raw, ctx
    catch err
        @warn "CopilotSDK: elicitation handler failed" exception = err
        JsonDict("action" => "cancel"), nothing
    end
    req = try
        Rpc.UIHandlePendingElicitationRequest(; request_id=rid, result, decision_context=context)
    catch err
        @warn "CopilotSDK: elicitation handler returned an invalid answer" exception = err
        Rpc.UIHandlePendingElicitationRequest(; request_id=rid, result=JsonDict("action" => "cancel"))
    end
    _send_reply(session, "session.ui.handlePendingElicitation", req, "elicitation result")
end
