using CopilotSDK: Rpc, Events, ServerRpc, SessionRpc, CopilotObject, CopilotEnum, UnknownVariant,
                  to_dict, from_dict, isknown
using JSON
using TOML

const GEN_DIR = joinpath(dirname(@__DIR__), "gen")
const GENERATED_DIR = joinpath(dirname(@__DIR__), "src", "generated")
const GENERATED_FILES = Dict("lifecycle_diagnostics.jl" => "lifecycle-diagnostics.schema.json",
                             "session_events.jl" => "session-events.schema.json",
                             "rpc.jl" => "api.schema.json")

wire_event(type, data; extra...) =
    merge(JsonDict("id" => "11111111-1111-1111-1111-111111111111",
                   "timestamp" => "2026-09-18T22:00:00+00:00", "parentId" => nothing,
                   "type" => type, "data" => data),
          JsonDict(string(k) => v for (k, v) in extra))

strict_event(wire) = SessionEvent(wire; strict=true)
round_trip(wire) = to_dict(strict_event(wire))
json_round_trip(x) = JSON.parse(JSON.json(x); dicttype=JsonDict)

@testset "generated code" begin

@testset "generated files match the pinned schemas" begin
    lock = TOML.parsefile(joinpath(GEN_DIR, "schemas.toml"))
    version = lock["runtime"]["version"]
    for (file, schema) in GENERATED_FILES
        head = join(Iterators.take(eachline(joinpath(GENERATED_DIR, file)), 3), "\n")
        @test occursin("AUTO-GENERATED FILE - DO NOT EDIT", head)
        @test occursin("from $schema", head)
        @test occursin(version, head) && occursin(lock["schemas"][schema], head)
    end

    schema_dir = get(ENV, "COPILOT_SCHEMA_DIR", joinpath(GEN_DIR, "schemas"))
    if all(isfile(joinpath(schema_dir, f)) for f in values(GENERATED_FILES))
        out = mktempdir()
        gen = Module(:CodegenCheck)
        Base.include(gen, joinpath(GEN_DIR, "generate.jl"))
        Base.invokelatest(gen.main, [schema_dir, out])
        for file in keys(GENERATED_FILES)
            @test read(joinpath(out, file), String) == read(joinpath(GENERATED_DIR, file), String)
        end
    else
        @info "Skipping the regeneration check: run gen/fetch_schemas.jl or set COPILOT_SCHEMA_DIR"
    end
end

@testset "event forward compatibility" begin
    @testset "unknown event types keep their payload and envelope" begin
        wire = wire_event("session.future_feature_from_server", JsonDict("x" => 1); agentId="future-agent")
        ev = strict_event(wire)
        @test ev.type == "session.future_feature_from_server"
        @test !isknown(ev)
        @test ev.data isa Dict{String,Any} && ev.data["x"] == 1
        @test ev.agent_id == "future-agent"
        @test to_dict(ev) == wire
    end

    @testset "internal event type $t maps to the raw path" for t in
            ("session.memory_changed", "program.execution", "program.tool_execution_start",
             "program.tool_execution_complete", "program.permission_requested")
        @test Events.event_data_type(t) === nothing
        ev = strict_event(wire_event(t, JsonDict("anything" => true)))
        @test !isknown(ev) && ev.data["anything"] === true
        @test to_dict(ev)["type"] == t
    end

    @testset "future enum value round-trips" begin
        wire = wire_event("tool.execution_complete",
                          JsonDict("toolCallId" => "call-1", "success" => true,
                                   "fileEdits" => [JsonDict("path" => "/future.txt", "kind" => "append")]))
        ev = strict_event(wire)
        @test ev.data isa Events.ToolExecutionCompleteData
        kind = ev.data.file_edits[1].kind
        @test kind isa CopilotEnum && !isknown(kind) && kind == "append"
        @test to_dict(ev)["data"]["fileEdits"] == wire["data"]["fileEdits"]
        other = strict_event(wire)
        @test other.data.file_edits[1].kind == kind
        @test other.data.file_edits[1] == ev.data.file_edits[1]
        @test length(Set([kind, other.data.file_edits[1].kind])) == 1
    end

    @testset "complete envelope round-trips for $t" for (t, data) in
            (("session.idle", JsonDict()), ("user.message", JsonDict("content" => "hello")))
        wire = wire_event(t, data; parentId="22222222-2222-2222-2222-222222222222")
        @test round_trip(wire) == wire
        @test strict_event(wire).data isa CopilotObject
    end

    @testset "checkpoint and occurredAt stay on the envelope" begin
        for checkpoint in (false, true)
            wire = wire_event("session.idle", JsonDict(); checkpoint, occurredAt="2026-09-18T21:59:30+00:00")
            @test round_trip(wire) == wire
            @test strict_event(wire).raw["checkpoint"] === checkpoint
        end
        @test !haskey(round_trip(wire_event("session.idle", JsonDict())), "checkpoint")
    end

    @testset "tagged union payloads round-trip" for (t, data) in (
            ("session.indexed_search", JsonDict("kind" => "status", "state" => "ready")),
            ("session.indexed_search", JsonDict("kind" => "server_error", "errorType" => "unexpected_exit",
                                                "exitCode" => 0, "errorMessage" => "diagnostic")),
            ("session.indexed_search", JsonDict("kind" => "future_kind", "anything" => [1, 2])))
        wire = wire_event(t, data)
        @test round_trip(wire) == wire
    end

    reason_wire(code) = wire_event("permission.requested", JsonDict(
        "requestId" => "request-1",
        "permissionRequest" => JsonDict(
            "kind" => "memory", "fact" => "fact",
            "assistedApproval" => JsonDict(
                "recommendation" => "requireApproval",
                "evaluation" => JsonDict("reasonCode" => code, "judgeStatus" => "not_called",
                                         "evaluationStage" => "pre_judge", "judgeAttempted" => false)))))

    @testset "every published permission reason code decodes" begin
        codes = CopilotSDK._enum_values(Events.PermissionApprovalEvaluationReasonCode)
        @test !isempty(codes)
        for code in codes
            wire = reason_wire(code)
            ev = strict_event(wire)
            @test ev.data isa Events.PermissionRequestedData
            evaluation = ev.data.permission_request.assisted_approval.evaluation
            @test evaluation.reason_code == Events.PermissionApprovalEvaluationReasonCode(code)
            @test isknown(evaluation.reason_code)
            @test to_dict(ev) == wire
        end
    end

    @testset "future reason code decodes as unknown" begin
        ev = strict_event(reason_wire("future-runtime-reason"))
        evaluation = ev.data.permission_request.assisted_approval.evaluation
        @test !isknown(evaluation.reason_code) && evaluation.reason_code == "future-runtime-reason"
        @test evaluation.judge_status == "not_called" && evaluation.evaluation_stage == "pre_judge"
    end

    @testset "non-string reason code is an error" begin
        @test_throws ArgumentError strict_event(reason_wire(7))
        @test_throws ArgumentError from_dict(Events.PermissionApprovalEvaluationReasonCode, 7)
    end

    @testset "lenient decoding keeps a malformed payload as a Dict" begin
        wire = reason_wire(7)
        ev = SessionEvent(wire)
        @test ev.data isa Dict{String,Any} && ev.data["requestId"] == "request-1"
    end

    @testset "auto tier switch failure decodes every reason" begin
        for reason in CopilotSDK._enum_values(Events.AutoTierSwitchFailureReason)
            ev = strict_event(wire_event("session.auto_tier_switch_failed",
                JsonDict("effectiveAutoTier" => "balance", "requestedAutoTier" => "fast", "reason" => reason)))
            @test ev.data.reason == reason && isknown(ev.data.reason)
            @test ev.data.effective_auto_tier == Events.AutoTier("balance")
            @test ev.data.requested_auto_tier == "fast"
        end
    end

    @testset "required nullable fields keep their null" begin
        wire = wire_event("session.auto_tier_switch_failed",
            JsonDict("effectiveAutoTier" => "efficiency", "requestedAutoTier" => nothing, "reason" => "unsupported"))
        ev = strict_event(wire)
        @test ev.data.requested_auto_tier === nothing
        data = to_dict(ev)["data"]
        @test haskey(data, "requestedAutoTier") && data["requestedAutoTier"] === nothing
    end

    @testset "ide selection: set and cleared" begin
        sel = JsonDict("text" => "x = 1", "filePath" => "/a.jl",
                       "selection" => JsonDict("start" => JsonDict("line" => 1, "character" => 0),
                                               "end" => JsonDict("line" => 1, "character" => 5)))
        for selection in (nothing, sel)
            wire = wire_event("ide.selection_changed", JsonDict("selection" => selection))
            ev = SessionEvent(wire)
            @test ev.data isa Events.IdeSelectionChangedData || ev.data isa Dict
            if ev.data isa Events.IdeSelectionChangedData
                selection === nothing ? (@test ev.data.selection === nothing) :
                                        (@test ev.data.selection isa Events.IdeSelection)
                @test to_dict(ev) == wire
            end
        end
    end

    @testset "malformed envelope values are errors" begin
        @test_throws ArgumentError strict_event(wire_event("session.start", JsonDict(); id="not-a-uuid"))
        @test_throws ArgumentError strict_event(wire_event("session.start", JsonDict(); timestamp="not-a-valid-timestamp"))
        @test SessionEvent(wire_event("session.idle", JsonDict(); id="not-a-uuid")).id == "not-a-uuid"
    end

    @testset "named enums from the schema" begin
        @test Events.ElicitationCompletedAction("accept") == "accept"
        @test isknown(Events.UserMessageAgentMode("interactive"))
        @test isknown(Events.ElicitationRequestedMode("form"))
        @test isknown(Events.AttachmentGitHubReferenceType("pr"))
        @test collect(CopilotSDK._enum_values(Events.ManagedSettingsResolvedSource)) ==
              ["server", "device", "client", "policyHelper", "mixed", "none"]
        schema = Events.ElicitationRequestedSchema(; properties=Dict("answer" => Dict("type" => "string")), type="object")
        @test to_dict(schema)["type"] == "object"
    end

    @testset "optional fields: absent, null and set" begin
        @test from_dict(Events.TaskCompleteData, JsonDict("success" => true)).summary === nothing
        explicit = JsonDict("success" => true, "summary" => nothing)
        @test from_dict(Events.TaskCompleteData, explicit).summary === nothing
        @test to_dict(from_dict(Events.TaskCompleteData, explicit)) == explicit
        task = Events.TaskCompleteData(; success=true, summary="done")
        @test from_dict(Events.TaskCompleteData, to_dict(task)) == task
        @test !haskey(to_dict(Events.TaskCompleteData(; success=true)), "summary")
    end

    @testset "opaque values stay raw" begin
        wire = JsonDict("toolCallId" => "c", "toolName" => "t", "arguments" => JsonDict("toolCallId" => "call-1"))
        data = from_dict(Events.ToolExecutionStartData, wire)
        @test data.arguments == JsonDict("toolCallId" => "call-1") && data.arguments isa AbstractDict
        @test to_dict(data) == wire
    end

    @testset "unknown keys survive a round trip" begin
        wire = JsonDict("success" => true, "futureField" => JsonDict("nested" => [1, "two"]))
        data = from_dict(Events.TaskCompleteData, wire)
        @test data._unknown["futureField"]["nested"] == [1, "two"]
        @test data["futureField"] == wire["futureField"]
        @test to_dict(data) == wire
        @test json_round_trip(data) == wire
    end

    @testset "managed settings provenance" begin
        client = Events.ManagedSettingsResolvedData(;
            bypass_permissions_disabled=true, client_managed=true, device_managed=false,
            fail_closed=false, managed_keys=["permissions"], server_managed=false, source="client")
        wire = to_dict(client)
        @test wire["source"] == "client" && wire["clientManaged"] === true
        @test from_dict(Events.ManagedSettingsResolvedData, wire) == client
        mixed = Events.ManagedSettingsResolvedData(;
            bypass_permissions_disabled=true, device_managed=true, fail_closed=false,
            managed_keys=["permissions"], server_managed=true, source="mixed")
        @test !haskey(to_dict(mixed), "clientManaged")
    end

    @testset "tool result keeps wire names" begin
        result = Events.ToolExecutionCompleteResult(; content="content", detailed_content="detailed",
            structured_content=Dict("structured" => true),
            ui_resource=Events.ToolExecutionCompleteUIResource(; mime_type="text/html", uri="ui://app"))
        @test result.tool_references === nothing
        @test to_dict(result) == JsonDict("content" => "content", "detailedContent" => "detailed",
                                          "structuredContent" => JsonDict("structured" => true),
                                          "uiResource" => JsonDict("mimeType" => "text/html", "uri" => "ui://app"))
        @test from_dict(Events.ToolExecutionCompleteResult, to_dict(result)) == result
    end
end

@testset "message identity" begin
    data = from_dict(Events.UserMessageData, JsonDict("content" => "hello", "source" => "terminal"))
    @test data.content == "hello" && data.source == "terminal"
    @test data.responses_text_format === nothing
end

@testset "type names and unions" begin
    approvals = [n for n in names(Rpc; all=true) if occursin(r"^PermissionDecisionApproveFor.*Approval$", string(n))]
    @test !isempty(approvals)
    for n in approvals
        @test getfield(Rpc, n) isa Union
    end
    @test from_dict(Rpc.PermissionDecisionApproveForSessionApproval,
                    JsonDict("kind" => "commands", "commandIdentifiers" => ["git status"])) isa
          Rpc.PermissionDecisionApproveForSessionApprovalCommands
    @test from_dict(Rpc.PermissionDecisionApproveForLocationApproval, JsonDict("kind" => "read")) isa
          Rpc.PermissionDecisionApproveForLocationApprovalRead

    @test Events.AssistedApprovalAssessment isa Union
    completed = JsonDict("status" => "completed", "recommendation" => "requireApproval",
                         "rationale" => "The command modifies protected files.")
    assessment = from_dict(Events.AssistedApprovalAssessment, completed)
    @test assessment isa Events.AssistedApprovalAssessmentCompleted
    @test assessment.recommendation == "requireApproval" && isknown(assessment.recommendation)
    @test to_dict(assessment) == completed
    not_run = from_dict(Events.AssistedApprovalAssessment, JsonDict("status" => "not-run", "reason" => "inactive"))
    @test not_run isa Events.AssistedApprovalAssessmentNotRun && not_run.reason == "inactive"
    future = from_dict(Events.AssistedApprovalAssessment, JsonDict("status" => "future", "x" => 1))
    @test future isa UnknownVariant && !isknown(future) && to_dict(future) == JsonDict("status" => "future", "x" => 1)

    pending = from_dict(Rpc.PendingPermissionRequest, JsonDict(
        "request" => JsonDict("kind" => "commands", "canOfferSessionApproval" => false,
                              "commandIdentifiers" => ["git status"], "fullCommandText" => "git status",
                              "intention" => "Inspect the repository."),
        "requestId" => "permission-1", "assistedApprovalAssessment" => completed))
    @test pending.assisted_approval_assessment isa Events.AssistedApprovalAssessmentCompleted
    @test to_dict(pending)["assistedApprovalAssessment"] == completed

    account = JsonDict("accountId" => "entra:opaque-account", "active" => false,
                       "host" => "https://login.microsoftonline.com", "kind" => "entra",
                       "supportsInference" => false, "login" => "person@contoso.example",
                       "label" => "person@contoso.example")
    value = from_dict(Rpc.Account, account)
    @test value isa CopilotObject
    @test to_dict(value) == account
    @test value["accountId"] == "entra:opaque-account"

    status = from_dict(Rpc.RemoteControlStatusResult, JsonDict("status" => JsonDict("state" => "off")))
    @test status.status isa Rpc.RemoteControlStatusOff && status.status.state == "off"
    @test to_dict(status.status) == JsonDict("state" => "off")

    sessions = from_dict(Rpc.SessionList, JsonDict("sessions" => [
        JsonDict("sessionId" => "example-local", "startTime" => "2026-07-26T10:00:00.000Z",
                 "modifiedTime" => "2026-07-26T10:05:00.000Z", "isRemote" => false),
        JsonDict("sessionId" => "example-remote", "startTime" => "2026-07-26T11:00:00.000Z",
                 "modifiedTime" => "2026-07-26T11:05:00.000Z", "isRemote" => true,
                 "remoteSessionIds" => ["example-remote"],
                 "repository" => JsonDict("owner" => "github", "name" => "copilot-sdk", "branch" => "main"))]))
    local_entry, remote_entry = sessions.sessions
    @test local_entry isa Rpc.LocalSessionMetadataValue && local_entry.is_remote === false
    @test remote_entry isa Rpc.RemoteSessionMetadataValue && remote_entry.repository.owner == "github"

    task = from_dict(Rpc.TaskAgentInfo, JsonDict(
        "agentType" => "general-purpose", "description" => "Example task", "id" => "agent-1",
        "prompt" => "Do the task", "startedAt" => "2026-08-19T12:00:00Z", "status" => "running",
        "toolCallId" => "tool-1", "type" => "agent", "activeTimeMs" => 43.0))
    @test task.active_time_ms === 43
    @test_throws ArgumentError from_dict(Rpc.TaskAgentInfo, merge(to_dict(task), JsonDict("activeTimeMs" => 43.5)))

    for (variant, handled) in ((Rpc.QueuedCommandHandled(), true), (Rpc.QueuedCommandNotHandled(), false))
        @test to_dict(variant)["handled"] === handled
        @test JSON.json(variant) == "{\"handled\":$handled}"
        request = Rpc.CommandsRespondToQueuedCommandRequest(; request_id="example-request", result=variant)
        back = from_dict(Rpc.CommandsRespondToQueuedCommandRequest, to_dict(request))
        @test back.result isa typeof(variant)
    end

    for media_type in CopilotSDK._enum_values(Rpc.CatalogMediaType)
        @test isknown(Rpc.CatalogMediaType(media_type))
    end

    @test_throws UndefKeywordError Rpc.McpPromptsListRequest()
    @test_throws ArgumentError Rpc.McpPromptsListRequest(; server_name="x", no_such_field=1)
    @test Rpc.McpPromptsListRequest("fixture", nothing) == Rpc.McpPromptsListRequest(; server_name="fixture")
end

@testset "typed RPC wrappers" begin
    rt, client = connected_client()
    session = create_session(client)

    @testset "server method with keywords" begin
        rt.handlers["ping"] = p -> JsonDict("message" => p["message"], "timestamp" => "2026-01-01T00:00:00Z",
                                            "protocolVersion" => 4)
        result = ServerRpc.ping(client; message="hi")
        @test result isa Rpc.PingResult
        @test result.message == "hi" && result.protocol_version == 4
        @test next_call(rt, "ping")["params"] == JsonDict("message" => "hi")
    end

    @testset "pending tool result keeps its wire fields" begin
        result = Rpc.ExternalToolTextResultForLlm(; text_result_for_llm="large output", result_type="success",
                                                  session_log="log", tool_references=["view"],
                                                  tool_telemetry=Dict("source" => "test"))
        expected = JsonDict("textResultForLlm" => "large output", "resultType" => "success",
                            "sessionLog" => "log", "toolReferences" => ["view"],
                            "toolTelemetry" => JsonDict("source" => "test"))
        reply = SessionRpc.Tools.handle_pending_tool_call(session,
            Rpc.HandlePendingToolCallRequest(; request_id="request-1", result=result))
        @test reply isa Rpc.HandlePendingToolCallResult && reply.success
        @test next_call(rt, "session.tools.handlePendingToolCall")["params"] ==
              JsonDict("sessionId" => session.session_id, "requestId" => "request-1", "result" => expected)
        expected["skipLargeOutputProcessing"] = true
        decoded = from_dict(Rpc.ExternalToolTextResultForLlm, expected)
        @test decoded.tool_references == ["view"] && decoded.skip_large_output_processing === true
        @test to_dict(decoded) == expected

        SessionRpc.Tools.handle_pending_tool_call(session; request_id="request-2", result="plain text")
        @test next_call(rt, "session.tools.handlePendingToolCall")["params"]["result"] == "plain text"
        @test_throws ArgumentError SessionRpc.Tools.handle_pending_tool_call(
            session, Rpc.HandlePendingToolCallRequest(; request_id="r"); request_id="r")
    end

    @testset "MCP prompts list and get" begin
        first_page = JsonDict("prompts" => [JsonDict("name" => "rich", "title" => "Rich prompt",
                                                     "arguments" => [JsonDict("name" => "topic", "required" => true),
                                                                     JsonDict("name" => "style", "required" => false),
                                                                     JsonDict("name" => "extra")])],
                              "nextCursor" => "page-2")
        second_page = JsonDict("prompts" => [JsonDict("name" => "plain")])
        pages = Channel{Any}(2)
        put!(pages, first_page); put!(pages, second_page)
        rt.handlers["session.mcp.prompts.list"] = _ -> take!(pages)
        first = SessionRpc.Mcp.Prompts.list(session, Rpc.McpPromptsListRequest(; server_name="fixture"))
        @test next_call(rt, "session.mcp.prompts.list")["params"] ==
              JsonDict("sessionId" => session.session_id, "serverName" => "fixture")
        @test to_dict(first) == first_page
        @test [a.required for a in first.prompts[1].arguments] == [true, false, nothing]
        second = SessionRpc.Mcp.Prompts.list(session; server_name="fixture", cursor=first.next_cursor)
        @test next_call(rt, "session.mcp.prompts.list")["params"] ==
              JsonDict("sessionId" => session.session_id, "serverName" => "fixture", "cursor" => "page-2")
        @test to_dict(second) == second_page

        rich = JsonDict("description" => "A rich prompt",
                        "messages" => [JsonDict("role" => "user",
                                                "content" => JsonDict("type" => "text", "text" => "日本語"))],
                        "_meta" => JsonDict("opaque" => JsonDict("nested" => [1, nothing])))
        rt.handlers["session.mcp.prompts.get"] = _ -> rich
        for arguments in (nothing, Dict{String,Any}(), Dict{String,Any}("topic" => "日本語", "style" => ""))
            result = SessionRpc.Mcp.Prompts.get(session; server_name="fixture", prompt_name="rich", arguments)
            expected = JsonDict("sessionId" => session.session_id, "serverName" => "fixture", "promptName" => "rich")
            arguments === nothing || (expected["arguments"] = arguments)
            @test next_call(rt, "session.mcp.prompts.get")["params"] == expected
            @test to_dict(result) == rich
        end

        rt.handlers["session.mcp.prompts.get"] = _ -> throw(RpcError(-32602, "Missing required argument: topic", nothing))
        err = try
            SessionRpc.Mcp.Prompts.get(session; server_name="fixture", prompt_name="rich")
        catch e
            e
        end
        @test err isa RpcError && occursin("Missing required argument: topic", err.message)
    end

    @testset "required null is sent as null" begin
        rt.handlers["session.model.switchAutoTier"] = _ -> JsonDict("status" => "pending")
        result = SessionRpc.Model.switch_auto_tier(session; auto_tier=nothing)
        @test result.status == "pending"
        params = next_call(rt, "session.model.switchAutoTier")["params"]
        @test haskey(params, "autoTier") && params["autoTier"] === nothing
    end

    @testset "methods without a result return nothing" begin
        rt.handlers["session.queue.clear"] = _ -> nothing
        @test SessionRpc.Queue.clear(session) === nothing
        @test next_call(rt, "session.queue.clear")["params"]["sessionId"] == session.session_id
    end

    @testset "runtime -> client method tables" begin
        @test !isempty(Rpc.CLIENT_SESSION_METHODS) && !isempty(Rpc.CLIENT_GLOBAL_METHODS)
        for (method, (params, result, _)) in merge(Rpc.CLIENT_SESSION_METHODS, Rpc.CLIENT_GLOBAL_METHODS)
            @test params isa Type && result isa Type
        end
    end

    stop!(client)
    shutdown(rt)
end

@testset "typed event data through a live session" begin
    rt, client = connected_client()
    got = Channel{SessionEvent}(Inf)
    session = create_session(client; on_event=ev -> put!(got, ev))
    emit(rt, session.session_id, "assistant.message", JsonDict("messageId" => "m1", "content" => "4"))
    ev = take_within(got)
    @test ev.data isa Events.AssistantMessageData
    @test ev.data.content == "4" && ev.data["content"] == "4"
    @test get(ev.data, "reasoningText", "none") == "none"
    stop!(client)
    shutdown(rt)
end

end
