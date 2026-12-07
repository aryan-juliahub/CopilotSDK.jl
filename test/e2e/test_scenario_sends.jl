# Port of upstream python/e2e/test_scenario_sends_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_scenario_sends
using Test, CopilotSDK, ..E2E
include("scenario_fake_cli.jl")

send_requests(capture) = [r for r in read_scenario_capture(capture)["requests"] if r["method"] == "session.send"]

const ATTACHMENTS = [
    Dict("type" => "selection", "filePath" => "src/example.py", "displayName" => "example.py:4-6",
         "selection" => Dict("start" => Dict("line" => 4, "character" => 2),
                             "end" => Dict("line" => 6, "character" => 8)),
         "text" => "selected text"),
    Dict("type" => "extension_context", "capturedAt" => "2026-01-02T03:04:05.000Z",
         "extensionId" => "scenario-extension", "title" => "Scenario context", "canvasId" => "scenario-canvas",
         "instanceId" => "scenario-instance",
         "payload" => Dict("metadata" => Dict("source" => "scenario", "priority" => 7))),
]

E2E.e2e_file("scenario_sends"; client=false) do ctx
    e2e_test(ctx, "should_send_complete_message_wire_shape") do
        client, capture = create_scenario_client(ctx, "send")
        try
            session = create_session(client; session_id="scenario-session", permissions=(; on_request=approve_all))
            id = send(session, "Run the extension workflow."; attachments=ATTACHMENTS, source="agent-extension-agent",
                      mode="immediate", agent_mode="plan",
                      request_headers=Dict("X-Scenario" => "complete-wire-shape"),
                      display_prompt="Visible extension prompt")
            @test id == "user-message"
            @test send_requests(capture) == [Dict(
                "method" => "session.send",
                "params" => Dict("sessionId" => "scenario-session", "prompt" => "Run the extension workflow.",
                                 "attachments" => ATTACHMENTS, "source" => "agent-extension-agent",
                                 "mode" => "immediate", "agentMode" => "plan",
                                 "requestHeaders" => Dict("X-Scenario" => "complete-wire-shape"),
                                 "displayPrompt" => "Visible extension prompt"))]
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_not_dispatch_pre_cancelled_send") do
        @test_skip "send is a blocking call in Julia; there is no pre-cancellable send task"
    end

    e2e_test(ctx, "should_not_replay_send_after_ambiguous_transport_loss") do
        client, capture = create_scenario_client(ctx, "send-fail")
        session = create_session(client; session_id="scenario-session", permissions=(; on_request=approve_all))
        try
            err = try
                send(session, "Lose the transport after accepting this.")
                nothing
            catch e
                e
            end
            @test err isa ConnectionClosedError
            @test err !== nothing && occursin("exited with code 23", sprint(showerror, err))
            requests = send_requests(capture)
            @test length(requests) == 1
            @test requests[1]["params"]["prompt"] == "Lose the transport after accepting this."
            @test !haskey(requests[1]["params"], "mode")

            retry = try
                send(session, "Fail immediately after transport loss.")
                nothing
            catch e
                e
            end
            @test retry isa ConnectionClosedError
            @test length(send_requests(capture)) == 1
        finally
            session.disconnected = true
            force_stop!(client)
        end
    end
end
end
