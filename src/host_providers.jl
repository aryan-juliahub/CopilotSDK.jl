export EntraAuthConfig, CanvasHandler, CanvasDeclaration, CanvasError, on_canvas_open, on_canvas_close,
       on_canvas_action, open_canvases, CopilotRequestHandler, CopilotHttpRequest, CopilotHttpResponse,
       send_request, forward_request, to_saved_provider_configuration

function _register_global_callbacks!(client)
    h = client.request_handlers
    h["installations.confirm"] = CancellableHandler(p -> _handle_installation_confirm(client, p))
    _entra_provider(client) === nothing ||
        (h["entraToken.getToken"] = CancellableHandler(p -> _handle_entra_token(client, p)))
    h["canvas.open"] = p -> _handle_canvas(client, p, :open)
    h["canvas.close"] = p -> _handle_canvas(client, p, :close)
    h["canvas.action.invoke"] = p -> _handle_canvas(client, p, :action)
    if client.on_github_telemetry !== nothing
        push!(get!(Vector{Any}, client.notification_handlers, "gitHubTelemetry.event"),
              p -> _handle_github_telemetry(client, p))
    end
    if client.copilot_request_handler !== nothing
        h["llmInference.httpRequestStart"] = p -> _handle_llm_start(client, p)
        h["llmInference.httpRequestChunk"] = p -> _handle_llm_chunk(client, p)
    end
    return nothing
end

function _setup_host_providers!(client)
    client.copilot_request_handler === nothing && return nothing
    _close_host_providers!(client)
    request(client.conn, "llmInference.setProvider", JsonDict(); timeout=client.request_timeout)
    return nothing
end

"""
    _host_connect_params!(client, params) -> params

Add the Entra and telemetry-forwarding fields of the `connect` handshake.
"""
function _host_connect_params!(client, params::AbstractDict)
    cfg = _entra_wire(client.entra)
    cfg === nothing || (params["entra"] = cfg)
    _entra_provider(client) === nothing || (params["entraTokenProvider"] = true)
    client.on_github_telemetry === nothing || (params["enableGitHubTelemetryForwarding"] = true)
    return params
end

"""
    _check_host_connect_result(client, result)

Fail the handshake when a host Entra token provider is configured but the runtime
did not accept it.
"""
function _check_host_connect_result(client, result)
    _entra_provider(client) === nothing && return nothing
    accepted = result isa AbstractDict && get(result, "entraTokenProvider", nothing) === true
    accepted || error("This runtime does not support host-owned Entra token providers.")
    return nothing
end

"""
    _list_models_override(client) -> Union{Nothing,Vector}

The models from the client's `on_list_models` callback, or `nothing` when none is set.
"""
_list_models_override(client) =
    client.on_list_models === nothing ? nothing : collect(Base.invokelatest(client.on_list_models))

function _close_host_providers!(client)
    state = get(client.extras, :llm, nothing)
    state === nothing && return nothing
    pending = @lock state.lock begin
        xs = collect(values(state.pending))
        empty!(state.pending)
        xs
    end
    for ex in pending
        ex.cancelled = true
        notify(ex.ended)
    end
    return nothing
end

function _cancel_probe()
    token = get(task_local_storage(), :copilot_incoming_request, nothing)
    return () -> token !== nothing && token.cancelled[]
end

function _handle_installation_confirm(client, params)
    req = try
        from_dict(Rpc.InstallationConfirmationRequest, params)
    catch
        throw(RpcError(-32602, "Invalid installation confirmation review"))
    end
    handler = client.installation_confirmation_handler
    handler === nothing && throw(RpcError(-32603, "No installations client-global handler registered"))
    decision = try
        Base.invokelatest(handler, req, (; cancelled=_cancel_probe()))
    catch err
        msg = _error_text(err)
        throw(RpcError(-32603, isempty(msg) ? "Installation confirmation handler failed" : msg))
    end
    value = decision isa Union{AbstractString,Symbol,CopilotEnum} ? string(decision) : nothing
    value in _enum_values(Rpc.InstallationDecision) ||
        throw(RpcError(-32603, "Invalid installation confirmation decision"))
    return to_dict(Rpc.InstallationConfirmationResponse(; confirmation_id=req.confirmation_id,
                                                         review_fingerprint=req.review_fingerprint,
                                                         decision=value))
end

"""
    EntraAuthConfig(; client_id, mats_app_name=nothing, one_auth_application_id=nothing,
                      token_provider=nothing)

**Experimental.** The host's Microsoft Entra application, passed as `CopilotClient(entra=...)`
and sent on the `connect` handshake. `token_provider(request, ctx)` makes the host own
identity selection and token acquisition: `request` is an `Rpc.EntraTokenAcquireRequest`
(`kind` `"identity"` or `"token"`), `ctx.cancelled()` reports whether the runtime stopped
waiting, and the result is an `Rpc.EntraTokenAcquireResult` or its wire `Dict`
(`Dict("kind" => "token", "accountId" => ..., "accessToken" => ...)`, `"identity"`,
`"unavailable"` or `"cancelled"`). Without a provider the runtime signs in itself.
"""
Base.@kwdef struct EntraAuthConfig
    client_id::String
    mats_app_name::Union{Nothing,String} = nothing
    one_auth_application_id::Union{Nothing,String} = nothing
    token_provider::Any = nothing
end

function Base.show(io::IO, c::EntraAuthConfig)
    print(io, "EntraAuthConfig(client_id=", repr(c.client_id),
          c.token_provider === nothing ? "" : ", token_provider=<set>", ")")
end

function _entra_wire(cfg)
    cfg === nothing && return nothing
    if cfg isa EntraAuthConfig
        return _compact(JsonDict("clientId" => cfg.client_id, "matsAppName" => cfg.mats_app_name,
                                 "oneAuthApplicationId" => cfg.one_auth_application_id))
    end
    d = _opts(cfg)
    pop!(d, :token_provider, nothing)
    return _wire(d)
end

function _entra_provider(client)
    cfg = client.entra
    cfg === nothing && return nothing
    cfg isa EntraAuthConfig && return cfg.token_provider
    return get(_opts(cfg), :token_provider, nothing)
end

function _handle_entra_token(client, params)
    req = try
        from_dict(Rpc.EntraTokenGetTokenRequest, params).request
    catch
        throw(RpcError(-32602, "Invalid Entra acquisition request"))
    end
    provider = _entra_provider(client)
    provider === nothing && throw(RpcError(-32601, "No Entra token provider registered"))
    try
        result = Base.invokelatest(provider, req, (; cancelled=_cancel_probe()))
        result isa CopilotObject || (result = from_dict(Rpc.EntraTokenAcquireResult, _wire(result)))
        return to_dict(result)
    catch err
        @debug "CopilotSDK: Entra token provider failed" error_type = typeof(err)
        throw(RpcError(-32603, "Entra token provider failed"))
    end
end

"""
    CanvasDeclaration(; id, display_name, description, input_schema=nothing, actions=nothing)

**Experimental.** A canvas this client provides, sent as `canvases=(; definitions=[...])`.
`actions` is a vector of `Rpc.CanvasAction` (or `(; name, description, input_schema)`).
"""
Base.@kwdef struct CanvasDeclaration
    id::String
    display_name::String
    description::String
    input_schema::Any = nothing
    actions::Any = nothing
end

function to_dict(c::CanvasDeclaration)
    d = JsonDict("id" => c.id, "displayName" => c.display_name, "description" => c.description)
    c.input_schema === nothing || (d["inputSchema"] = _to_json(c.input_schema))
    c.actions === nothing || (d["actions"] = Any[_wire(a) for a in c.actions])
    return d
end
_wire(c::CanvasDeclaration) = to_dict(c)

"""
    CanvasError(code, message)

**Experimental.** A structured failure a canvas handler throws; the runtime receives
`code` and `message`.
"""
struct CanvasError <: Exception
    code::String
    message::String
end
Base.showerror(io::IO, e::CanvasError) = print(io, "CanvasError(", e.code, "): ", e.message)

"""
    CanvasHandler

**Experimental.** Supertype for a session's canvas provider, passed as
`canvases=(; handler=h, definitions=[...])`. Implement [`on_canvas_open`](@ref); optionally
[`on_canvas_close`](@ref) and [`on_canvas_action`](@ref). One handler serves every declared
canvas, so switch on `request.canvas_id`. A `NamedTuple` `(; open, close, action)` of
functions works too.
"""
abstract type CanvasHandler end

"""
    on_canvas_open(handler, request::Rpc.CanvasOpenRequest2) -> Rpc.CanvasProviderOpenResult

Open a canvas instance. May return the wire `Dict` (`url`, `title`, `status`) instead, or
throw a [`CanvasError`](@ref).
"""
function on_canvas_open end
on_canvas_open(h::NamedTuple, req) = h.open(req)

"""
    on_canvas_close(handler, request::Rpc.CanvasCloseRequest2)

A canvas instance was closed. The default does nothing.
"""
on_canvas_close(::CanvasHandler, req) = nothing
on_canvas_close(h::NamedTuple, req) = haskey(h, :close) ? h.close(req) : nothing

"""
    on_canvas_action(handler, request::Rpc.CanvasActionInvokeRequest2) -> result

Run a canvas action. The result goes to the model as the `invoke_canvas_action` tool
result: a [`ToolResult`](@ref) for text and images, anything else as JSON. The default
throws `CanvasError("canvas_action_no_handler", ...)`.
"""
on_canvas_action(::CanvasHandler, req) =
    throw(CanvasError("canvas_action_no_handler", "No handler implemented for this canvas action"))
on_canvas_action(h::NamedTuple, req) = haskey(h, :action) ? h.action(req) :
    throw(CanvasError("canvas_action_no_handler", "No handler implemented for this canvas action"))

_canvas_rpc_error(e::CanvasError) = RpcError(-32603, e.message, JsonDict("code" => e.code, "message" => e.message))

function _handle_canvas(client, params, op::Symbol)
    session = _callback_session(client, params)
    handler = session.callbacks.canvas_handler
    if handler === nothing
        throw(_canvas_rpc_error(CanvasError("canvas_handler_unset",
            "No CanvasHandler installed on this session; install one via canvases=(; handler=...) before creating the session.")))
    end
    T = op === :open ? Rpc.CanvasOpenRequest2 : op === :close ? Rpc.CanvasCloseRequest2 : Rpc.CanvasActionInvokeRequest2
    req = try
        from_dict(T, params)
    catch err
        throw(RpcError(-32602, "Invalid canvas request: " * _error_text(err)))
    end
    result = try
        f = op === :open ? on_canvas_open : op === :close ? on_canvas_close : on_canvas_action
        Base.invokelatest(f, handler, req)
    catch err
        err isa CanvasError && throw(_canvas_rpc_error(err))
        msg = _error_text(err)
        throw(RpcError(-32603, msg, JsonDict("code" => "canvas_handler_error", "message" => msg)))
    end
    op === :close && return nothing
    if op === :open
        result isa CopilotObject || (result = from_dict(Rpc.CanvasProviderOpenResult, _wire(something(result, JsonDict()))))
        return to_dict(result)
    end
    result isa ToolResult && return _to_wire(result)
    return _wire(result)
end

"""
    open_canvases(session) -> Vector{Rpc.OpenCanvasInstance}

**Experimental.** Canvas instances open in the session, tracked from
`session.canvas.opened` / `session.canvas.closed` events.
"""
function open_canvases(session::CopilotSession)
    raw = @lock session.lock collect(values(session.callbacks.open_canvases))
    out = Rpc.OpenCanvasInstance[]
    for data in raw
        try
            push!(out, from_dict(Rpc.OpenCanvasInstance, _to_json(data)))
        catch err
            @warn "CopilotSDK: ignoring malformed session.canvas.opened payload" exception = err
        end
    end
    return out
end

function _handle_github_telemetry(client, params)
    note = try
        from_dict(Rpc.GitHubTelemetryNotification, params)
    catch
        params
    end
    try
        Base.invokelatest(client.on_github_telemetry, note)
    catch err
        @warn "CopilotSDK: error handling gitHubTelemetry.event notification" exception = err
    end
    return nothing
end

"""
    to_saved_provider_configuration(provider::Rpc.NamedProviderConfig) -> Rpc.SavedProviderConfigurationProviderInput

Credential-free saved settings for a discovered BYOK provider: keeps name, type, wire API,
transport, base URL, local model, Azure options and model provider; drops keys, tokens
and headers.
"""
function to_saved_provider_configuration(p::Rpc.NamedProviderConfig)
    return Rpc.SavedProviderConfigurationProviderInput(; name=p.name,
        type=p.type === nothing ? nothing : p.type.value, wire_api=p.wire_api, transport=p.transport,
        base_url=p.base_url, local_model=p.local_model, azure=p.azure, model_provider=p.model_provider)
end

"""
    CopilotHttpRequest

One model-layer HTTP request the runtime routes through a [`CopilotRequestHandler`](@ref).
Fields: `request_id`, `session_id`, `agent_id`, `parent_agent_id`, `agent_invocation_id`,
`interaction_type`, `method`, `url`, `headers::Dict{String,Vector{String}}` and the
complete `body::Vector{UInt8}`.
"""
struct CopilotHttpRequest
    request_id::String
    session_id::Union{Nothing,String}
    agent_id::Union{Nothing,String}
    parent_agent_id::Union{Nothing,String}
    agent_invocation_id::Union{Nothing,String}
    interaction_type::Union{Nothing,String}
    method::String
    url::String
    headers::Dict{String,Vector{String}}
    body::Vector{UInt8}
end

"""
    CopilotHttpResponse(status, body=UInt8[]; headers=Dict(), status_text=nothing)

The answer to a [`CopilotHttpRequest`](@ref). `body` is a `String`, a `Vector{UInt8}`, or
any iterable of those, which is streamed to the runtime chunk by chunk.
`headers` maps names to a value or a vector of values.
"""
struct CopilotHttpResponse
    status::Int
    headers::Dict{String,Vector{String}}
    body::Any
    status_text::Union{Nothing,String}
end
CopilotHttpResponse(status::Integer, body=UInt8[]; headers=Dict{String,Vector{String}}(), status_text=nothing) =
    CopilotHttpResponse(Int(status), _multi_headers(headers), body, _optstr(status_text))

function _multi_headers(headers)
    out = Dict{String,Vector{String}}()
    for (k, v) in pairs(headers)
        vals = v isa AbstractString ? [String(v)] : String[string(x) for x in v]
        append!(get!(Vector{String}, out, string(k)), vals)
    end
    return out
end

"""
    CopilotRequestHandler

Supertype for consumers that observe or replace the runtime's model HTTP requests,
passed as `CopilotClient(request_handler=h)`. Override [`send_request`](@ref); the default
forwards the request unchanged ([`forward_request`](@ref)). A plain function
`request -> CopilotHttpResponse` works too. WebSocket transport is not supported.
"""
abstract type CopilotRequestHandler end

"""
    send_request(handler, request::CopilotHttpRequest) -> CopilotHttpResponse

Perform one intercepted model request. Override for your `CopilotRequestHandler`
subtype to mutate the request or response, or to answer it yourself.
"""
send_request(::CopilotRequestHandler, req::CopilotHttpRequest) = forward_request(req)
send_request(f, req::CopilotHttpRequest) = f(req)

"""
    forward_request(request::CopilotHttpRequest) -> CopilotHttpResponse

Send the request to its URL and return the buffered response.
"""
function forward_request(req::CopilotHttpRequest)
    out = IOBuffer()
    headers = [k => v for (k, vs) in req.headers for v in vs]
    # A request with a body gets its own connection: Downloads cannot rewind an upload,
    # so curl's resend after a dead pooled connection would send an empty body.
    kw = isempty(req.body) ? (;) :
         (; input=IOBuffer(req.body), downloader=Downloads.Downloader(; grace=0))
    resp = Downloads.request(req.url; method=req.method, headers, output=out, throw=false, kw...)
    resp isa Downloads.RequestError && error(resp.message)
    return CopilotHttpResponse(resp.status, take!(out); headers=_multi_headers_pairs(resp.headers))
end

function _multi_headers_pairs(pairs_)
    out = Dict{String,Vector{String}}()
    for (k, v) in pairs_
        push!(get!(Vector{String}, out, String(k)), String(v))
    end
    return out
end

mutable struct _LlmExchange
    request_id::String
    start::Any
    body::IOBuffer
    ended::Base.Event
    cancelled::Bool
    started::Bool
    finished::Bool
end
_LlmExchange(id) = _LlmExchange(id, nothing, IOBuffer(), Base.Event(), false, false, false)

struct _LlmState
    lock::ReentrantLock
    pending::Dict{String,_LlmExchange}
    finished::Vector{String}
end

const _MAX_FINISHED_REQUEST_IDS = 256

_llm_state(client) = @lock client.lock get!(() -> _LlmState(ReentrantLock(), Dict{String,_LlmExchange}(), String[]),
                                            client.extras, :llm)

function _llm_exchange(state::_LlmState, id::String)
    @lock state.lock begin
        ex = get(state.pending, id, nothing)
        ex === nothing || return ex
        id in state.finished && return nothing
        state.pending[id] = _LlmExchange(id)
    end
end

function _llm_finish!(state::_LlmState, id::String)
    @lock state.lock begin
        delete!(state.pending, id)
        id in state.finished || push!(state.finished, id)
        length(state.finished) > _MAX_FINISHED_REQUEST_IDS && popfirst!(state.finished)
    end
end

function _handle_llm_start(client, params)
    req = from_dict(Rpc.LlmInferenceHttpRequestStartRequest, params)
    state = _llm_state(client)
    ex = @lock state.lock begin
        ex = _llm_exchange(state, req.request_id)
        accepted = ex !== nothing && ex.start === nothing
        accepted && (ex.start = req)
        accepted ? ex : nothing
    end
    ex === nothing && throw(RpcError(-32603, "llmInference.httpRequestStart for request $(repr(req.request_id)), which already started"))
    errormonitor(Threads.@spawn _run_llm_exchange(client, state, ex))
    return JsonDict()
end

function _handle_llm_chunk(client, params)
    req = from_dict(Rpc.LlmInferenceHttpRequestChunkRequest, params)
    ex = _llm_exchange(_llm_state(client), req.request_id)
    ex === nothing && return JsonDict()
    if req.cancel === true
        ex.cancelled = true
        notify(ex.ended)
        return JsonDict()
    end
    isempty(req.data) || write(ex.body, req.binary === true ? _unbase64(req.data) : codeunits(req.data))
    req.end_ === true && notify(ex.ended)
    return JsonDict()
end

function _llm_response_start(client, ex::_LlmExchange, status, headers=Dict{String,Vector{String}}(), text=nothing)
    ex.started = true
    rpc(client, "llmInference.httpResponseStart",
        to_dict(Rpc.LlmInferenceHttpResponseStartRequest(; request_id=ex.request_id, status, status_text=text, headers)))
end

function _llm_response_chunk(client, ex::_LlmExchange, data; end_=false, error=nothing)
    binary = data isa AbstractVector{UInt8}
    payload = binary ? _base64(data) : String(data)
    rpc(client, "llmInference.httpResponseChunk",
        to_dict(Rpc.LlmInferenceHttpResponseChunkRequest(; request_id=ex.request_id, data=payload,
                                                          binary=binary ? true : nothing, end_=end_, error)))
end

# Retires the request id before the final chunk goes out, so the runtime can never
# see the end of a request whose id this client still accepts.
function _llm_end(client, state::_LlmState, ex::_LlmExchange; error=nothing)
    ex.finished = true
    _llm_finish!(state, ex.request_id)
    _llm_response_chunk(client, ex, ""; end_=true, error)
end

function _llm_fail(client, state::_LlmState, ex::_LlmExchange, status, message, code=nothing)
    ex.finished && return
    try
        ex.started || _llm_response_start(client, ex, status)
        _llm_end(client, state, ex; error=_compact(JsonDict("message" => message, "code" => code)))
    catch
    end
end

function _run_llm_exchange(client, state::_LlmState, ex::_LlmExchange)
    try
        wait(ex.ended)
        ex.cancelled && return _llm_fail(client, state, ex, 499, "Request cancelled by runtime", "cancelled")
        s = ex.start
        transport = s.transport === nothing ? "http" : string(s.transport)
        transport == "http" ||
            return _llm_fail(client, state, ex, 501, "Transport $(repr(transport)) is not supported by CopilotSDK.jl")
        req = CopilotHttpRequest(ex.request_id, s.session_id, s.agent_id, s.parent_agent_id, s.agent_invocation_id,
                                 s.interaction_type, s.method, s.url, s.headers, take!(ex.body))
        resp = Base.invokelatest(send_request, client.copilot_request_handler, req)
        resp isa CopilotHttpResponse || error("request handler returned $(typeof(resp)); expected a CopilotHttpResponse")
        ex.cancelled && return _llm_fail(client, state, ex, 499, "Request cancelled by runtime", "cancelled")
        _llm_response_start(client, ex, resp.status, resp.headers, resp.status_text)
        chunks = resp.body isa Union{AbstractString,AbstractVector{UInt8}} ? (resp.body,) : resp.body
        for chunk in chunks
            ex.cancelled && return _llm_fail(client, state, ex, 499, "Request cancelled by runtime", "cancelled")
            isempty(chunk) || _llm_response_chunk(client, ex, chunk isa AbstractString ? chunk : Vector{UInt8}(chunk))
        end
        _llm_end(client, state, ex)
    catch err
        ex.cancelled ? _llm_fail(client, state, ex, 499, "Request cancelled by runtime", "cancelled") :
                       _llm_fail(client, state, ex, 502, _error_text(err))
    finally
        _llm_finish!(state, ex.request_id)
    end
end
