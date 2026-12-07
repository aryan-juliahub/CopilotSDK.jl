# Port of upstream python/e2e/test_client_api_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_client_api
using Test, CopilotSDK, ..E2E

errmsg(f) = try
    f()
    nothing
catch err
    sprint(showerror, err)
end

E2E.e2e_file("client_api") do ctx
    client = ctx.client

    e2e_test(ctx, "should_delete_session_by_id") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        sid = session.session_id
        send_and_wait(session, "Say OK.")
        disconnect(session)
        delete_session(client, sid)
        @test get_session_metadata(client, sid) === nothing
    end

    e2e_test(ctx, "should_report_error_when_deleting_unknown_session_id") do
        unknown = "00000000-0000-0000-0000-000000000000"
        msg = errmsg(() -> delete_session(client, unknown))
        @test msg !== nothing
        # Runtime drift: 1.0.122 raises "Session file not found" instead of returning success=false.
        @test_broken occursin("failed to delete session $unknown", lowercase(something(msg, "")))
    end

    e2e_test(ctx, "should_get_null_last_session_id_before_any_sessions_exist") do
        for s in list_sessions(client)
            delete_session(client, s["sessionId"])
        end
        @test get_last_session_id(client) === nothing
    end

    e2e_test(ctx, "should_track_last_session_id_after_session_created") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say OK.")
        sid = session.session_id
        disconnect(session)
        @test get_last_session_id(client) == sid
    end

    e2e_test(ctx, "should_get_null_foreground_session_id_in_headless_mode") do
        @test get_foreground_session_id(client) === nothing
    end

    e2e_test(ctx, "should_report_error_when_setting_foreground_session_in_headless_mode") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        msg = errmsg(() -> set_foreground_session_id(client, session.session_id))
        @test msg !== nothing && (occursin("tui", lowercase(msg)) || occursin("server", lowercase(msg)))
    end
end
end
