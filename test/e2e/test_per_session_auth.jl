# Port of upstream python/e2e/test_per_session_auth_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_per_session_auth
using Test, CopilotSDK, ..E2E

user(login, plan, ctx) = Dict("login" => login, "copilot_plan" => plan,
                              "endpoints" => Dict("api" => ctx.proxy.url, "telemetry" => "https://localhost:1/telemetry"),
                              "analytics_tracking_id" => "$login-tracking-id")

E2E.e2e_file("per_session_auth") do ctx
    E2E.set_copilot_user!(ctx.proxy, "token-alice", user("alice", "individual_pro", ctx))
    E2E.set_copilot_user!(ctx.proxy, "token-bob", user("bob", "business", ctx))

    e2e_test(ctx, "should_create_session_with_github_token_and_check_auth_status") do
        session = e2e_session(ctx; on_permission_request=approve_all, github=(; token="token-alice"))
        status = SessionRpc.GitHubAuth.get_status(session)
        @test status.is_authenticated === true
        @test status.login == "alice"
        @test status.copilot_plan == "individual_pro"
    end

    e2e_test(ctx, "should_isolate_auth_between_sessions_with_different_tokens") do
        a = e2e_session(ctx; on_permission_request=approve_all, github=(; token="token-alice"))
        b = e2e_session(ctx; on_permission_request=approve_all, github=(; token="token-bob"))
        sa = SessionRpc.GitHubAuth.get_status(a)
        sb = SessionRpc.GitHubAuth.get_status(b)
        @test sa.is_authenticated === true
        @test sa.login == "alice"
        @test sa.copilot_plan == "individual_pro"
        @test sb.is_authenticated === true
        @test sb.login == "bob"
        @test sb.copilot_plan == "business"
    end

    e2e_test(ctx, "should_return_unauthenticated_when_no_token_provided") do
        client = e2e_client(ctx; inprocess=false, github_token=nothing, use_logged_in_user=false,
                            env=Dict("COPILOT_SDK_AUTH_TOKEN" => "", "GH_TOKEN" => "", "GITHUB_TOKEN" => ""))
        session = e2e_session(ctx, client; on_permission_request=approve_all)
        status = SessionRpc.GitHubAuth.get_status(session)
        @test isempty(something(status.login, ""))
    end

    e2e_test(ctx, "should_error_when_creating_session_with_invalid_token") do
        @test_throws Exception e2e_session(ctx; on_permission_request=approve_all,
                                           github=(; token="invalid-token-12345"))
    end
end
end
