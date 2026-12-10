# Port of upstream python/e2e/test_scenario_session_setup_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_scenario_session_setup
using Test, CopilotSDK, ..E2E
include("scenario_fake_cli.jl")

E2E.e2e_file("scenario_session_setup"; client=false) do ctx
    e2e_test(ctx, "should_route_subscribed_session_start_for_preallocated_session_id") do
        client, _ = create_scenario_client(ctx, "preallocated-event")
        starts = SessionEvent[]
        received = Base.Event()
        on_event(ev) = ev.type == "session.start" && (push!(starts, ev); notify(received))
        try
            session = create_session(client; session_id="scenario-session", events=(; on_event),
                                     permissions=(; on_request=approve_all))
            @test timedwait(() -> !isempty(starts), 5.0) == :ok
            @test session.session_id == "scenario-session"
            @test length(starts) == 1
            @test starts[1].data["sessionId"] == "scenario-session"
            @test starts[1].data["producer"] == "scenario-fake-cli"
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_create_then_reload_mcp_in_order") do
        client, capture = create_scenario_client(ctx, "send")
        try
            session = create_session(client; session_id="scenario-session", permissions=(; on_request=approve_all))
            SessionRpc.Mcp.reload(session)
            @test capture_methods(capture) == ["connect", "session.create", "session.mcp.reload"]
            disconnect(session)
        finally
            stop!(client)
        end
    end
end
end
