# Port of upstream python/e2e/test_streaming_fidelity_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_streaming_fidelity
using Test, CopilotSDK, ..E2E

function wait_for_session_lock_release(ctx, sid)
    wait_for_condition(; timeout=60, message="Timed out waiting for session '$sid' to release its lock.") do
        !(sid in ServerRpc.Sessions.check_in_use(ctx.client; session_ids=[sid]).in_use)
    end
end

deltas(events) = [e for e in events if e.type == "assistant.message_delta"]

E2E.e2e_file("streaming_fidelity") do ctx
    e2e_test(ctx, "should_produce_delta_events_when_streaming_is_enabled") do
        session = e2e_session(ctx; on_permission_request=approve_all, streaming=true)
        events = SessionEvent[]
        on(ev -> push!(events, ev), session)
        send_and_wait(session, "Count from 1 to 5, separated by commas.")
        types = [e.type for e in events]
        @test length(deltas(events)) >= 1
        @test all(d -> d.data["deltaContent"] isa AbstractString, deltas(events))
        @test "assistant.message" in types
        @test findfirst(==("assistant.message_delta"), types) < findlast(==("assistant.message"), types)
    end

    e2e_test(ctx, "should_not_produce_deltas_when_streaming_is_disabled") do
        session = e2e_session(ctx; on_permission_request=approve_all, streaming=false)
        events = SessionEvent[]
        on(ev -> push!(events, ev), session)
        send_and_wait(session, "Say 'hello world'.")
        @test isempty(deltas(events))
        @test count(e -> e.type == "assistant.message", events) >= 1
    end

    e2e_test(ctx, "should_produce_deltas_after_session_resume") do
        session = e2e_session(ctx; on_permission_request=approve_all, streaming=false)
        sid = session.session_id
        send_and_wait(session, "What is 3 + 6?")
        disconnect(session)
        wait_for_session_lock_release(ctx, sid)
        client = e2e_client(ctx; inprocess=false)
        session2 = resume_session(client, sid; on_permission_request=approve_all, streaming=true)
        events = SessionEvent[]
        on(ev -> push!(events, ev), session2)
        answer = send_and_wait(session2, "Now if you double that, what do you get?")
        @test occursin("18", answer.data["content"])
        @test length(deltas(events)) >= 1
        @test all(d -> d.data["deltaContent"] isa AbstractString, deltas(events))
    end

    e2e_test(ctx, "should_not_produce_deltas_after_session_resume_with_streaming_disabled") do
        session = e2e_session(ctx; on_permission_request=approve_all, streaming=true)
        send_and_wait(session, "What is 3 + 6?")
        sid = session.session_id
        disconnect(session)
        wait_for_session_lock_release(ctx, sid)
        client = e2e_client(ctx; inprocess=false)
        session2 = resume_session(client, sid; on_permission_request=approve_all, streaming=false)
        events = SessionEvent[]
        on(ev -> push!(events, ev), session2)
        answer = send_and_wait(session2, "Now if you double that, what do you get?")
        @test answer !== nothing
        @test isempty(deltas(events))
        @test count(e -> e.type == "assistant.message", events) >= 1
    end
end

E2E.e2e_file("streaming_fidelity"; title="streaming_fidelity (isolated)") do ctx
    e2e_test(ctx, "should_emit_streaming_deltas_with_reasoning_effort_configured") do
        # This runtime sends gpt-5.4 turns to CAPI's /responses; replay the snapshot through that protocol.
        E2E.http("POST", ctx.proxy.url * "/config";
                 body=Dict("filePath" => E2E.snapshot_path(ctx, "should_emit_streaming_deltas_with_reasoning_effort_configured"),
                           "workDir" => ctx.work_dir, "replayOnly" => true, "backend" => "openai-responses"))
        session = e2e_session(ctx; on_permission_request=approve_all, model="gpt-5.4", streaming=true,
                              reasoning_effort="high")
        events = SessionEvent[]
        on(ev -> push!(events, ev), session)
        send_and_wait(session, "What is 15 * 17?"; timeout=60)
        @test length(deltas(events)) >= 1
        @test count(e -> e.type == "assistant.message", events) >= 1
        start = findfirst(e -> e.type == "session.start", get_messages(session))
        @test start !== nothing
        @test start !== nothing && get_messages(session)[start].data["reasoningEffort"] == "high"
    end
end
end
