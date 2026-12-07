# Port of upstream python/e2e/test_scenario_cloud_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_scenario_cloud
using Test, CopilotSDK, ..E2E
include("scenario_fake_cli.jl")

E2E.e2e_file("scenario_cloud"; client=false) do ctx
    e2e_test(ctx, "should_notify_steerability_before_first_send_without_remote_enable") do
        client, capture = create_scenario_client(ctx, "send")
        events = SessionEvent[]
        try
            session = create_session(client; session_id="scenario-session", events=(; on_event=ev -> push!(events, ev)),
                                     permissions=(; on_request=approve_all))
            SessionRpc.Remote.notify_steerable_changed(session; remote_steerable=true)
            response = send_and_wait(session, "Send the first cloud message.")
            @test timedwait(() -> any(e -> e.type == "session.remote_steerable_changed", events), 5.0) == :ok
            @test response !== nothing && response.type == "assistant.message"
            @test response.data["content"] == "scenario response"
            remote = events[findfirst(e -> e.type == "session.remote_steerable_changed", events)]
            @test remote.data["remoteSteerable"] === true
            methods = capture_methods(capture)
            @test findfirst(==("session.remote.notifySteerableChanged"), methods) < findfirst(==("session.send"), methods)
            @test !("session.remote.enable" in methods)
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_route_cloud_session_start_for_server_assigned_session_id") do
        client, _ = create_scenario_client(ctx, "cloud")
        starts = SessionEvent[]
        try
            session = create_session(client; cloud=(; repository=(; owner="github", name="copilot-sdk",
                                                                   branch="scenario-branch")),
                                     events=(; on_event=ev -> ev.type == "session.start" && push!(starts, ev)),
                                     permissions=(; on_request=approve_all))
            @test timedwait(() -> !isempty(starts), 5.0) == :ok
            @test session.session_id == "cloud-runtime-session"
            @test length(starts) == 1
            @test !isempty(starts) && starts[1].data["sessionId"] == session.session_id
            @test !isempty(starts) && starts[1].data["producer"] == "scenario-fake-cli"
            @test !isempty(starts) && starts[1].data["remoteSteerable"] === false
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_resume_using_runtime_id_returned_by_cloud_connect") do
        client, capture = create_scenario_client(ctx, "cloud-connect")
        try
            start!(client)
            conn = ServerRpc.Sessions.connect(client; session_id="remote-resource-id")
            session = resume_session(client, conn.session_id; permissions=(; on_request=approve_all))
            @test conn.session_id == "runtime-session-id"
            @test session.session_id == "runtime-session-id"
            md = conn.metadata
            @test md.session_id == "remote-resource-id"
            @test md.resource_id == "remote-resource-id"
            @test md.repository.owner == "github"
            @test md.repository.name == "copilot-sdk"
            @test md.repository.branch == "scenario-branch"
            @test md.pull_request_number == 42
            @test md.state == "running"
            @test md.summary == "Remote task summary"
            resume = first(r for r in read_scenario_capture(capture)["requests"] if r["method"] == "session.resume")
            @test resume["params"]["sessionId"] == "runtime-session-id"
            disconnect(session)
        finally
            stop!(client)
        end
    end
end
end
