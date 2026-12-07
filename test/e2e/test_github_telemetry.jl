# Port of upstream python/e2e/test_github_telemetry_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_github_telemetry
using Test, CopilotSDK, ..E2E

E2E.e2e_file("github_telemetry") do ctx
    e2e_test(ctx, "should_receive_session_start_github_telemetry") do
        received = Any[]
        client = e2e_client(ctx; inprocess=false, on_github_telemetry=n -> push!(received, n))
        e2e_session(ctx, client; on_permission_request=approve_all)
        wait_for_condition(() -> !isempty(received); timeout=30)
        n = received[1]
        @test n isa Rpc.GitHubTelemetryNotification
        @test n.session_id isa String && !isempty(n.session_id)
        @test n.restricted isa Bool
        @test n.event.kind isa String
    end
end
end
