"""
    set_model(session, model; reasoning_effort=nothing, reasoning_summary=nothing,
              context_tier=nothing, model_capabilities=nothing, auto_tier=nothing,
              fusion_tier=nothing) -> Rpc.ModelSwitchToResult

Switch the session's model (`session.model.switchTo`). `auto_tier` picks an Auto routing
tier for the `"auto"` model and `fusion_tier` (`"standard"`, `"high"`, `"max"`) a Fusion tier.
"""
function set_model(session::CopilotSession, model::AbstractString; reasoning_effort=nothing,
                   reasoning_summary=nothing, context_tier=nothing, model_capabilities=nothing,
                   auto_tier=nothing, fusion_tier=nothing)
    return SessionRpc.Model.switch_to(session; model_id=String(model), reasoning_effort=_wire(reasoning_effort),
                                      reasoning_summary=_wire(reasoning_summary), context_tier=_wire(context_tier),
                                      model_capabilities=_wire(model_capabilities), auto_tier=_wire(auto_tier),
                                      fusion_tier=_wire(fusion_tier))
end

"""
    set_auto_tier(session, tier) -> Rpc.ModelSwitchAutoTierResult

Change the Auto routing tier (e.g. `"intelligence"`). `nothing` returns to the provider's
default routing. The switch may be `pending` until the current turn ends.
"""
set_auto_tier(session::CopilotSession, tier) =
    from_dict(Rpc.ModelSwitchAutoTierResult,
              _request(session.client, "session.model.switchAutoTier",
                       JsonDict("sessionId" => session.session_id, "autoTier" => _wire(tier))))

"""
    set_fusion_tier(session, tier) -> Rpc.ModelSwitchAutoTierResult

Change the Fusion tier (`"standard"`, `"high"` or `"max"`).
"""
set_fusion_tier(session::CopilotSession, tier) =
    SessionRpc.Model.switch_fusion_tier(session; fusion_tier=_wire(tier))

"""
    set_tools(session, tools::Vector{Tool})

Replace the tools this client supplies to the session (`session.tools.set`). Built-in,
MCP and other clients' tools are unaffected; an empty vector removes this client's tools.
Handlers switch only after the runtime accepts the replacement; running calls finish on
the handler they started with. Experimental upstream.
"""
function set_tools(session::CopilotSession, tools)
    session.disconnected && throw(SessionError("Session is disconnected", nothing))
    tools = collect(Tool, tools)
    lock(session.callbacks.set_tools_lock) do
        rpc(session, "session.tools.set", JsonDict("tools" => Any[_tool_definition(t) for t in tools]))
        session.disconnected && throw(SessionError("Session is disconnected", nothing))
        @lock session.lock session.tools = Dict(t.name => t for t in tools)
    end
    return nothing
end

"""
    get_messages(session) -> Vector{SessionEvent}

The session's full event history (`session.getMessages`).
"""
function get_messages(session::CopilotSession)
    result = something(rpc(session, "session.getMessages"), JsonDict())
    return SessionEvent[SessionEvent(e) for e in get(result, "events", Any[]) if e isa AbstractDict]
end

"""
    log_message(session, message; level=nothing, ephemeral=nothing)

Write a message to the session timeline (`session.log`). `level` is `"info"`, `"warning"`
or `"error"`; ephemeral messages are not persisted.
"""
function log_message(session::CopilotSession, message::AbstractString; level=nothing, ephemeral=nothing)
    SessionRpc.log(session; message=String(message), level=_wire(level), ephemeral)
    return nothing
end

"""
    capabilities(session) -> Dict

What the host offers this session, e.g. `capabilities(session)["ui"]["elicitation"]`.
Updated by `capabilities.changed` events.
"""
capabilities(session::CopilotSession) = session.capabilities

function _require_elicitation(session::CopilotSession)
    ui = get(session.capabilities, "ui", nothing)
    (ui isa AbstractDict && get(ui, "elicitation", false) === true) ||
        error("Elicitation is not supported by the host. Check capabilities(session) before calling UI methods.")
end

function _elicit(session::CopilotSession, message, schema)
    _require_elicitation(session)
    return SessionRpc.Ui.elicitation(session; message=String(message), requested_schema=schema)
end

"""
    ui_elicitation(session, message, requested_schema) -> Rpc.UIElicitationResponse

Show a form built from a flat object schema (`Dict("type" => "object", "properties" => ...)`)
and return the answer: `action` is `"accept"`, `"decline"` or `"cancel"`, and `content`
holds the fields. Needs `capabilities(session)["ui"]["elicitation"]`.
"""
ui_elicitation(session::CopilotSession, message::AbstractString, schema) = _elicit(session, message, _wire(schema))

_accepted(r, key) = r.action == "accept" && r.content !== nothing ? get(r.content, key, nothing) : nothing

"""
    ui_confirm(session, message) -> Bool

Ask a yes/no question; `true` only when the user accepts and confirms.
"""
function ui_confirm(session::CopilotSession, message::AbstractString)
    schema = JsonDict("type" => "object", "required" => ["confirmed"],
                      "properties" => JsonDict("confirmed" => JsonDict("type" => "boolean", "default" => true)))
    return _accepted(_elicit(session, message, schema), "confirmed") === true
end

"""
    ui_select(session, message, options) -> Union{String,Nothing}

Ask the user to pick one of `options`; `nothing` when declined or cancelled.
"""
function ui_select(session::CopilotSession, message::AbstractString, options)
    schema = JsonDict("type" => "object", "required" => ["selection"],
                      "properties" => JsonDict("selection" => JsonDict("type" => "string", "enum" => collect(String, options))))
    v = _accepted(_elicit(session, message, schema), "selection")
    return v === nothing ? nothing : string(v)
end

"""
    ui_input(session, message; title, description, min_length, max_length, format, default)
        -> Union{String,Nothing}

Ask for free text; `nothing` when declined or cancelled. `format` is e.g. `"email"`, `"uri"`.
"""
function ui_input(session::CopilotSession, message::AbstractString; title=nothing, description=nothing,
                  min_length=nothing, max_length=nothing, format=nothing, default=nothing)
    field = _compact(JsonDict("type" => "string", "title" => title, "description" => description,
                              "minLength" => min_length, "maxLength" => max_length, "format" => format,
                              "default" => default))
    schema = JsonDict("type" => "object", "required" => ["value"], "properties" => JsonDict("value" => field))
    v = _accepted(_elicit(session, message, schema), "value")
    return v === nothing ? nothing : string(v)
end

"""
    get_auth_status(client) -> Dict

The runtime's authentication state (`auth.getStatus`): `isAuthenticated`, `authType`,
`host`, `login`, `statusMessage`.
"""
get_auth_status(client::CopilotClient) = something(_request(client, "auth.getStatus"), JsonDict())

"""
    get_session_metadata(client, session_id) -> Union{Dict,Nothing}

Stored metadata for one session (`sessionId`, `startTime`, `modifiedTime`, `summary`,
`context`, `isRemote`, ...), or `nothing` when there is no such session.
"""
function get_session_metadata(client::CopilotClient, session_id::AbstractString)
    result = something(_request(client, "session.getMetadata", JsonDict("sessionId" => session_id)), JsonDict())
    return get(result, "session", nothing)
end

"""
    get_last_session_id(client) -> Union{String,Nothing}

The most recently updated session, for "continue where I left off".
"""
get_last_session_id(client::CopilotClient) =
    _optstr(get(something(_request(client, "session.getLastId"), JsonDict()), "sessionId", nothing))

"""
    get_foreground_session_id(client) -> Union{String,Nothing}

The session a host UI is currently showing (`session.getForeground`).
"""
get_foreground_session_id(client::CopilotClient) =
    _optstr(get(something(_request(client, "session.getForeground"), JsonDict()), "sessionId", nothing))

"""
    set_foreground_session_id(client, session_id)

Ask the host to show `session_id` (`session.setForeground`).
"""
function set_foreground_session_id(client::CopilotClient, session_id::AbstractString)
    _check_success(_request(client, "session.setForeground", JsonDict("sessionId" => session_id)),
                   "Failed to set foreground session")
    return nothing
end

"""
    SessionLifecycleEvent

A `session.lifecycle` notification: `type` (`"session.created"`, `"session.deleted"`,
`"session.updated"`, `"session.foreground"`, `"session.background"`), `session_id`, and
`metadata` (`startTime`, `modifiedTime`, `summary`) when sent. Reads like the wire `Dict`
too (`event["sessionId"]`).
"""
struct SessionLifecycleEvent <: AbstractDict{String,Any}
    type::String
    session_id::String
    metadata::Union{Nothing,Dict{String,Any}}
    raw::Dict{String,Any}
end

function SessionLifecycleEvent(raw::AbstractDict)
    md = get(raw, "metadata", nothing)
    return SessionLifecycleEvent(string(get(raw, "type", "")), string(get(raw, "sessionId", "")),
                                 md isa AbstractDict ? Dict{String,Any}(md) : nothing, Dict{String,Any}(raw))
end
Base.get(e::SessionLifecycleEvent, k, default) = get(e.raw, k, default)
Base.getindex(e::SessionLifecycleEvent, k) = e.raw[k]
Base.haskey(e::SessionLifecycleEvent, k) = haskey(e.raw, k)
Base.length(e::SessionLifecycleEvent) = length(e.raw)
Base.iterate(e::SessionLifecycleEvent, st...) = iterate(e.raw, st...)
