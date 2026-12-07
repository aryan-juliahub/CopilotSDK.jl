# Port of upstream python/e2e/test_error_resilience_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_error_resilience
using Test, CopilotSDK, ..E2E

E2E.e2e_file("error_resilience") do ctx
    e2e_test(ctx, "should_throw_when_sending_to_disconnected_session") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        disconnect(session)
        @test_throws Exception send_and_wait(session, "Hello")
    end

    e2e_test(ctx, "should_throw_when_getting_messages_from_disconnected_session") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        disconnect(session)
        @test_throws Exception get_messages(session)
    end

    e2e_test(ctx, "should_handle_double_abort_without_error") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        abort(session)
        abort(session)
        @test true
    end

    e2e_test(ctx, "should_throw_when_resuming_non_existent_session") do
        @test_throws Exception resume_session(ctx.client, "non-existent-session-id-12345";
                                              on_permission_request=approve_all)
    end
end
end
