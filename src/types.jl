_optstr(x) = x === nothing ? nothing : string(x)

"""
    SessionEvent

One event from a session's event stream (`session.event` notification).

Fields:
- `type::String`: event type, e.g. `"assistant.message"`, `"session.idle"`.
- `data::Dict{String,Any}`: the event payload, as sent by the runtime.
- `id`, `timestamp`, `parent_id`: common metadata (may be `nothing`).
- `ephemeral::Bool`: true for streaming/transient events that are not persisted.
- `agent_id`: set when the event comes from a sub-agent.
- `raw::Dict{String,Any}`: the full event object, for fields not lifted above.
"""
struct SessionEvent
    type::String
    data::Dict{String,Any}
    id::Union{Nothing,String}
    timestamp::Union{Nothing,String}
    parent_id::Union{Nothing,String}
    ephemeral::Bool
    agent_id::Union{Nothing,String}
    raw::Dict{String,Any}
end

function SessionEvent(raw::AbstractDict)
    data = get(raw, "data", nothing)
    SessionEvent(string(get(raw, "type", "")),
                 data isa AbstractDict ? Dict{String,Any}(data) : Dict{String,Any}(),
                 _optstr(get(raw, "id", nothing)),
                 _optstr(get(raw, "timestamp", nothing)),
                 _optstr(get(raw, "parentId", nothing)),
                 get(raw, "ephemeral", false) === true,
                 _optstr(get(raw, "agentId", nothing)),
                 Dict{String,Any}(raw))
end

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
