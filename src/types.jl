_optstr(x) = x === nothing ? nothing : string(x)

"""
    SessionEvent

One event from a session's event stream (`session.event` notification).

Fields:
- `type::String`: event type, e.g. `"assistant.message"`, `"session.idle"`.
- `data`: the payload. For event types in the schema it is the typed struct from
  [`Events`](@ref) (e.g. `Events.AssistantMessageData`, with `data.content`); for other
  types it is a `Dict{String,Any}`. Both read like the wire dict: `data["content"]`.
- `id`, `timestamp`, `parent_id`: common metadata (may be `nothing`).
- `ephemeral::Bool`: true for streaming/transient events that are not persisted.
- `agent_id`: set when the event comes from a sub-agent.
- `raw::Dict{String,Any}`: the full event object, for fields not lifted above.
"""
struct SessionEvent
    type::String
    data::AbstractDict{String,Any}
    id::Union{Nothing,String}
    timestamp::Union{Nothing,String}
    parent_id::Union{Nothing,String}
    ephemeral::Bool
    agent_id::Union{Nothing,String}
    raw::Dict{String,Any}
end

"""
    SessionEvent(raw::AbstractDict; strict=false)

Decode a wire event. The payload of a known event type becomes its [`Events`](@ref)
struct. A payload that does not match its schema throws when `strict`; otherwise it is
kept as a `Dict`, so a runtime newer than this SDK cannot break event delivery.
"""
function SessionEvent(raw::AbstractDict; strict::Bool=false)
    type = string(get(raw, "type", ""))
    data = get(raw, "data", nothing)
    strict && _check_envelope(raw)
    T = Events.event_data_type(type)
    payload = if T !== nothing && data isa AbstractDict
        strict ? _decode(T, data) : _decode_lenient(T, data)
    else
        data isa AbstractDict ? Dict{String,Any}(data) : Dict{String,Any}()
    end
    SessionEvent(type, payload,
                 _optstr(get(raw, "id", nothing)),
                 _optstr(get(raw, "timestamp", nothing)),
                 _optstr(get(raw, "parentId", nothing)),
                 get(raw, "ephemeral", false) === true,
                 _optstr(get(raw, "agentId", nothing)),
                 Dict{String,Any}(raw))
end

const _UUID = r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
const _TIMESTAMP = r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?$"

function _check_envelope(raw::AbstractDict)
    get(raw, "type", nothing) isa AbstractString || throw(ArgumentError("session event without a string \"type\""))
    for (key, pattern) in (("id", _UUID), ("parentId", _UUID), ("timestamp", _TIMESTAMP), ("occurredAt", _TIMESTAMP))
        v = get(raw, key, nothing)
        v === nothing && continue
        v isa AbstractString && occursin(pattern, v) ||
            throw(ArgumentError("session event \"$key\" is malformed: $(repr(v))"))
    end
    for key in ("ephemeral", "checkpoint")
        v = get(raw, key, nothing)
        v === nothing || v isa Bool || throw(ArgumentError("session event \"$key\" must be a boolean"))
    end
end

function _decode_lenient(T, data)
    try
        return _decode(T, data)
    catch err
        err isa ArgumentError || rethrow()
        @debug "CopilotSDK: event payload does not match its schema; keeping it as a Dict" T exception = err
        return Dict{String,Any}(data)
    end
end

_decode_value(::Type{SessionEvent}, x::AbstractDict) = SessionEvent(x; strict=true)
_to_json(ev::SessionEvent) = to_dict(ev)
to_dict(ev::SessionEvent) = merge(_to_json(ev.raw), JsonDict("data" => _to_json(ev.data)))
isknown(ev::SessionEvent) = ev.data isa CopilotObject

Base.show(io::IO, ev::SessionEvent) = print(io, "SessionEvent(\"", ev.type, "\", ", ev.data, ")")

"""
    ToolInvocation

Passed to a tool handler when the runtime calls a client-side tool.

Fields: `session_id`, `request_id`, `tool_call_id`, `tool_name`, and `arguments`
(the parsed JSON arguments, usually a `Dict{String,Any}`).
"""
struct ToolInvocation
    session_id::String
    request_id::String
    tool_call_id::Union{Nothing,String}
    tool_name::String
    arguments::Any
end

"""
    ToolResult(text; result_type="success", error=nothing, telemetry=nothing)

A structured tool result. `result_type` is one of `"success"`, `"failure"`,
`"rejected"` or `"denied"`. A tool handler may instead return a `String`
(sent as-is), `nothing` (sent as `""`), or any JSON-serializable value
(sent as its JSON text).
"""
struct ToolResult
    text::String
    result_type::String
    error::Union{Nothing,String}
    telemetry::Any
end
ToolResult(text::AbstractString; result_type="success", error=nothing, telemetry=nothing) =
    ToolResult(String(text), String(result_type), _optstr(error), telemetry)

function _to_wire(r::ToolResult)
    d = JsonDict("textResultForLlm" => r.text, "resultType" => r.result_type)
    r.error === nothing || (d["error"] = r.error)
    r.telemetry === nothing || (d["toolTelemetry"] = r.telemetry)
    return d
end

"""
    Tool(name, description, parameters, handler; skip_permission=false, overrides_built_in_tool=false)

A client-side tool the model can call. `parameters` is a JSON schema (a `Dict`
or `nothing`). `handler(invocation::ToolInvocation)` runs when the model calls
the tool; its return value becomes the tool result, and a thrown exception is
reported back to the model as the tool's error.
"""
struct Tool
    name::String
    description::String
    parameters::Any
    handler::Any
    skip_permission::Bool
    overrides_built_in_tool::Bool
end
Tool(name::AbstractString, description::AbstractString, parameters, handler;
     skip_permission::Bool=false, overrides_built_in_tool::Bool=false) =
    Tool(String(name), String(description), parameters, handler, skip_permission, overrides_built_in_tool)

"""
    define_tool(name, description, parameters, handler; kwargs...) -> Tool
    define_tool(handler, name, description, parameters=nothing; kwargs...) -> Tool

Build a [`Tool`](@ref). The second form supports `do`-block syntax:

```julia
weather = define_tool("get_weather", "Get the weather for a city",
                      Dict("type" => "object",
                           "properties" => Dict("city" => Dict("type" => "string")),
                           "required" => ["city"])) do inv
    "Sunny in " * inv.arguments["city"]
end
```
"""
define_tool(name::AbstractString, description::AbstractString, parameters, handler; kwargs...) =
    Tool(name, description, parameters, handler; kwargs...)
define_tool(handler::Function, name::AbstractString, description::AbstractString, parameters=nothing; kwargs...) =
    Tool(name, description, parameters, handler; kwargs...)

function _tool_definition(t::Tool)
    d = JsonDict("name" => t.name, "description" => t.description, "hasHandler" => t.handler !== nothing)
    t.parameters === nothing || (d["parameters"] = t.parameters)
    t.skip_permission && (d["skipPermission"] = true)
    t.overrides_built_in_tool && (d["overridesBuiltInTool"] = true)
    return d
end

function _tool_result_to_wire(raw)
    raw === nothing && return ""
    raw isa AbstractString && return String(raw)
    raw isa ToolResult && return _to_wire(raw)
    raw isa AbstractDict && haskey(raw, "textResultForLlm") && return raw
    return JSON.json(raw)
end

"""
    PermissionInvocation

Passed to a permission handler next to the permission request. Fields:
`session_id`, `request_id`.
"""
struct PermissionInvocation
    session_id::String
    request_id::String
end

"""
    approve_all(request, invocation)

A permission handler that approves every request once. Requests marked
`managedApprovalRequired` are left for a managed approver (no result is sent).
"""
function approve_all(request, ::PermissionInvocation)
    managed = request isa AbstractDict ? get(request, "managedApprovalRequired", nothing) : nothing
    (managed === nothing || managed === false) || return JsonDict("kind" => "no-result")
    return JsonDict("kind" => "approve-once")
end

"""
    SessionError(message, data)

Raised by `send_and_wait` when the session reports `session.error` or the
run is aborted. `data` holds the event payload, when there is one.
"""
struct SessionError <: Exception
    message::String
    data::Any
end
Base.showerror(io::IO, e::SessionError) = print(io, "SessionError: ", e.message)

function _permission_result(r)
    r === nothing && return nothing
    r === true && return JsonDict("kind" => "approve-once")
    r === false && return JsonDict("kind" => "reject")
    r isa Union{AbstractString,Symbol} && (r = JsonDict("kind" => string(r)))
    r isa AbstractDict || throw(ArgumentError("permission handler returned $(typeof(r)); expected a Dict, String, Bool or nothing"))
    get(r, "kind", nothing) == "no-result" && return nothing
    return r
end
