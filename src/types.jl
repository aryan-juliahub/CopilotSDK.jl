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

Fields: `session_id`, `request_id`, `tool_call_id`, `tool_name`, `arguments`
(the parsed JSON arguments, usually a `Dict{String,Any}`), `agent_id` (set when a
sub-agent made the call) and `available_tools` (the session's current tool metadata,
a `Vector{Rpc.CurrentToolMetadata}`, only for the built-in tool-search tool override).

Call [`report_progress`](@ref) with the invocation to stream progress messages.
"""
struct ToolInvocation
    session_id::String
    request_id::String
    tool_call_id::Union{Nothing,String}
    tool_name::String
    arguments::Any
    agent_id::Union{Nothing,String}
    available_tools::Any
    progress::Any
end
ToolInvocation(session_id, request_id, tool_call_id, tool_name, arguments) =
    ToolInvocation(session_id, request_id, tool_call_id, tool_name, arguments, nothing, nothing, nothing)

"""
    report_progress(invocation::ToolInvocation, message)

Send a progress message for a running tool call (`session.tools.reportProgress`).
Best effort: failures are ignored and never fail the tool call.
"""
function report_progress(inv::ToolInvocation, message::AbstractString)
    inv.progress === nothing || inv.progress(String(message))
    return nothing
end

"""
    ToolBinaryResult(data, mime_type; type="image", description="")

Binary content returned to the model from a tool, `data` base64-encoded.
"""
struct ToolBinaryResult
    data::String
    mime_type::String
    type::String
    description::String
end
ToolBinaryResult(data::AbstractString, mime_type::AbstractString; type="image", description="") =
    ToolBinaryResult(String(data), String(mime_type), String(type), String(description))

"""
    ToolResult(text; result_type="success", error=nothing, telemetry=nothing,
               binary_results=nothing, session_log=nothing, tool_references=nothing,
               skip_large_output_processing=nothing)

A structured tool result. `result_type` is one of `"success"`, `"failure"`,
`"rejected"` or `"denied"`. `binary_results` is a vector of [`ToolBinaryResult`](@ref),
`session_log` a line for the session log, `tool_references` tool names to surface to the
model (tool-search overrides). A tool handler may instead return a `String`
(sent as-is), `nothing` (sent as `""`), or any JSON-serializable value
(sent as its JSON text).
"""
struct ToolResult
    text::String
    result_type::String
    error::Union{Nothing,String}
    telemetry::Any
    binary_results::Union{Nothing,Vector{ToolBinaryResult}}
    session_log::Union{Nothing,String}
    tool_references::Union{Nothing,Vector{String}}
    skip_large_output_processing::Union{Nothing,Bool}
end
ToolResult(text::AbstractString; result_type="success", error=nothing, telemetry=nothing,
           binary_results=nothing, session_log=nothing, tool_references=nothing,
           skip_large_output_processing=nothing) =
    ToolResult(String(text), String(result_type), _optstr(error), telemetry,
               binary_results === nothing ? nothing : collect(ToolBinaryResult, binary_results),
               _optstr(session_log), tool_references === nothing ? nothing : String.(tool_references),
               skip_large_output_processing)

function _to_wire(r::ToolResult)
    d = JsonDict("textResultForLlm" => r.text, "resultType" => r.result_type)
    r.error === nothing || (d["error"] = r.error)
    r.telemetry === nothing || (d["toolTelemetry"] = r.telemetry)
    if r.binary_results !== nothing
        d["binaryResultsForLlm"] = [JsonDict("data" => b.data, "mimeType" => b.mime_type, "type" => b.type,
                                             "description" => b.description) for b in r.binary_results]
    end
    r.session_log === nothing || (d["sessionLog"] = r.session_log)
    r.tool_references === nothing || (d["toolReferences"] = r.tool_references)
    r.skip_large_output_processing === nothing || (d["skipLargeOutputProcessing"] = r.skip_large_output_processing)
    return d
end

"""
    Tool(name, description, parameters, handler; skip_permission=false, overrides_built_in_tool=false,
         only_overrides_built_in_tool=false, defer=nothing, exposure=nothing, metadata=nothing,
         is_terminal=false, namespace=nothing, idempotent=false)

A client-side tool the model can call. `parameters` is a JSON schema (a `Dict`
or `nothing`). `handler(invocation::ToolInvocation)` runs when the model calls
the tool; its return value becomes the tool result, and a thrown exception is
reported back to the model as the tool's error. A `nothing` handler declares the
tool without handling it here (answer it with `SessionRpc.Tools.handle_pending_tool_call`).

- `skip_permission`: run without a permission prompt.
- `overrides_built_in_tool`: replace a built-in tool of the same name (or add this one).
- `only_overrides_built_in_tool`: replace a same-named built-in only when one is enabled.
- `defer`: `"auto"` lets tool search load the tool lazily, `"never"` always preloads it.
- `exposure`, `metadata`, `is_terminal`, `namespace`, `idempotent`: forwarded to the runtime.
"""
struct Tool
    name::String
    description::String
    parameters::Any
    handler::Any
    skip_permission::Bool
    overrides_built_in_tool::Bool
    only_overrides_built_in_tool::Bool
    defer::Union{Nothing,String}
    exposure::Any
    metadata::Any
    is_terminal::Bool
    namespace::Any
    idempotent::Bool
end
Tool(name::AbstractString, description::AbstractString, parameters, handler;
     skip_permission::Bool=false, overrides_built_in_tool::Bool=false,
     only_overrides_built_in_tool::Bool=false, defer=nothing, exposure=nothing, metadata=nothing,
     is_terminal::Bool=false, namespace=nothing, idempotent::Bool=false) =
    Tool(String(name), String(description), parameters, handler, skip_permission, overrides_built_in_tool,
         only_overrides_built_in_tool, _optstr(defer), exposure, metadata, is_terminal, namespace, idempotent)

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
    t.parameters === nothing || (d["parameters"] = _to_json(t.parameters))
    t.skip_permission && (d["skipPermission"] = true)
    t.overrides_built_in_tool && (d["overridesBuiltInTool"] = true)
    t.only_overrides_built_in_tool && (d["onlyOverridesBuiltInTool"] = true)
    t.defer === nothing || (d["defer"] = t.defer)
    t.exposure === nothing || (d["exposure"] = _to_json(t.exposure))
    t.metadata === nothing || (d["metadata"] = _to_json(t.metadata))
    t.is_terminal && (d["isTerminal"] = true)
    t.namespace === nothing || (d["namespace"] = _to_json(t.namespace))
    t.idempotent && (d["idempotent"] = true)
    return d
end

function _tool_result_to_wire(raw)
    raw === nothing && return ""
    raw isa AbstractString && return String(raw)
    raw isa ToolResult && return _to_wire(raw)
    raw isa CopilotObject && return to_dict(raw)
    raw isa AbstractDict && haskey(raw, "textResultForLlm") && return raw
    return JSON.json(raw)
end

"""
    PermissionInvocation

Passed to a permission handler next to the permission request. Fields:
`session_id`, `request_id`, `managed_settings_enabled` (the session fetches managed
settings), and when the runtime supplies them `prompt_request` (the derived prompt,
an `Events.PermissionPromptRequest`), `assisted_approval_assessment` and
`program_tool_call_id`.
"""
struct PermissionInvocation
    session_id::String
    request_id::String
    managed_settings_enabled::Bool
    prompt_request::Any
    assisted_approval_assessment::Any
    program_tool_call_id::Union{Nothing,String}
end
PermissionInvocation(session_id::AbstractString, request_id::AbstractString; managed_settings_enabled::Bool=false,
                     prompt_request=nothing, assisted_approval_assessment=nothing, program_tool_call_id=nothing) =
    PermissionInvocation(String(session_id), String(request_id), managed_settings_enabled, prompt_request,
                         assisted_approval_assessment, _optstr(program_tool_call_id))

"""
    approve_all(request, invocation)

A permission handler that approves every request once. Requests marked
`managedApprovalRequired` are left for a managed approver (no result is sent).
Throws when the session fetches managed settings, which need a real decision maker.
"""
function approve_all(request, inv::PermissionInvocation)
    inv.managed_settings_enabled &&
        error("approve_all cannot be used when managed settings are enabled")
    managed = request isa AbstractDict ? get(request, "managedApprovalRequired", nothing) : nothing
    (managed === nothing || managed === false) || return JsonDict("kind" => "no-result")
    return JsonDict("kind" => "approve-once")
end

"""
    Attributed(result, decision_context)

A handler result labelled with who answered and how. `decision_context` is an
`Rpc.PermissionDecisionContext` (or its wire `Dict`); it is sent as a sibling of the
answer, never inside it. Build one with [`attributed`](@ref).
"""
struct Attributed
    result::Any
    decision_context::Any
end

"""
    attributed(result, decision_context) -> Attributed

Label a permission decision, user-input answer, plan review or elicitation answer with
an `Rpc.PermissionDecisionContext`. Re-labelling replaces the context rather than nesting.
"""
attributed(result, context) = Attributed(result isa Attributed ? result.result : result, context)

"""
    SessionHooks(; on_pre_tool_use=nothing, on_pre_mcp_tool_call=nothing, on_post_tool_use=nothing,
                   on_post_tool_use_failure=nothing, on_user_prompt_submitted=nothing,
                   on_user_prompt_transformed=nothing, on_session_start=nothing, on_session_end=nothing,
                   on_error_occurred=nothing, on_agent_stop=nothing, on_subagent_start=nothing,
                   on_subagent_stop=nothing)

Session hook handlers. Each is called as `handler(input::Dict, invocation)` where
`invocation.session_id` names the session, and returns a `Dict` output (or `nothing` for
no change). Wire `cwd` is renamed to `workingDirectory` and an epoch-millisecond
`timestamp` becomes a `DateTime` (UTC). A handler that throws is logged and treated as
`nothing`. Pass as `hooks=SessionHooks(...)` or `hooks=(; handlers=SessionHooks(...), ...)`.
"""
Base.@kwdef struct SessionHooks
    on_pre_tool_use::Any = nothing
    on_pre_mcp_tool_call::Any = nothing
    on_post_tool_use::Any = nothing
    on_post_tool_use_failure::Any = nothing
    on_user_prompt_submitted::Any = nothing
    on_user_prompt_transformed::Any = nothing
    on_session_start::Any = nothing
    on_session_end::Any = nothing
    on_error_occurred::Any = nothing
    on_agent_stop::Any = nothing
    on_subagent_start::Any = nothing
    on_subagent_stop::Any = nothing
end

const _HOOK_FIELDS = Dict("preToolUse" => :on_pre_tool_use, "preMcpToolCall" => :on_pre_mcp_tool_call,
                          "postToolUse" => :on_post_tool_use, "postToolUseFailure" => :on_post_tool_use_failure,
                          "userPromptSubmitted" => :on_user_prompt_submitted,
                          "userPromptTransformed" => :on_user_prompt_transformed,
                          "sessionStart" => :on_session_start, "sessionEnd" => :on_session_end,
                          "errorOccurred" => :on_error_occurred, "agentStop" => :on_agent_stop,
                          "subagentStart" => :on_subagent_start, "subagentStop" => :on_subagent_stop)

"""
    CommandDefinition(name, handler; description=nothing)

A slash command users can run from a host UI (`/name args`). `handler(ctx::CommandContext)`
runs when it is invoked; a thrown exception is reported back as the command's error.
"""
struct CommandDefinition
    name::String
    description::Union{Nothing,String}
    handler::Any
end
CommandDefinition(name::AbstractString, handler; description=nothing) =
    CommandDefinition(String(name), _optstr(description), handler)

"""
    CommandContext

Passed to a [`CommandDefinition`](@ref) handler. Fields: `session_id`, `command` (full text,
e.g. `"/deploy production"`), `command_name` (`"deploy"`) and `args` (`"production"`).
"""
struct CommandContext
    session_id::String
    command::String
    command_name::String
    args::String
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
    r isa CopilotObject && (r = to_dict(r))
    r === true && return JsonDict("kind" => "approve-once")
    r === false && return JsonDict("kind" => "reject")
    r isa Union{AbstractString,Symbol} && (r = JsonDict("kind" => string(r)))
    r isa AbstractDict || throw(ArgumentError("permission handler returned $(typeof(r)); expected a Dict, String, Bool or nothing"))
    get(r, "kind", nothing) == "no-result" && return nothing
    return r
end
