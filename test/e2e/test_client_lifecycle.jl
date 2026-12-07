# Port of upstream python/e2e/test_client_lifecycle_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_client_lifecycle
using Test, CopilotSDK, ..E2E

function wait_last_session_id(client; timeout=10.0)
    id = nothing
    wait_for_condition(() -> (id = get_last_session_id(client); id !== nothing && !isempty(id)); timeout,
                       message="last session id was not persisted before timeout")
    return id
end

function first_event(subscribe; timeout=15.0)
    ch = Channel{Any}(1)
    unsubscribe = subscribe(ev -> isready(ch) || put!(ch, ev))
    return ch, unsubscribe
end

take_within(ch, timeout) = (timedwait(() -> isready(ch), timeout) == :ok ? take!(ch) : error("event timeout"))

E2E.e2e_file("client_lifecycle") do ctx
    client = ctx.client

    e2e_test(ctx, "should_return_last_session_id_after_sending_a_message") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say hello")
        @test !isempty(wait_last_session_id(client))
    end

    e2e_test(ctx, "should_emit_session_lifecycle_events") do
        events = []
        unsubscribe = on_lifecycle(ev -> push!(events, ev), client)
        try
            session = e2e_session(ctx; on_permission_request=approve_all)
            send_and_wait(session, "Say hello")
            wait_for_condition(() -> any(e -> e.session_id == session.session_id, events); timeout=10)
            @test any(e -> e.session_id == session.session_id, events)
        finally
            unsubscribe()
        end
    end

    e2e_test(ctx, "should_receive_session_created_lifecycle_event") do
        ch, unsubscribe = first_event(h -> on_lifecycle(ev -> ev.type == "session.created" && h(ev), client))
        try
            session = e2e_session(ctx; on_permission_request=approve_all)
            ev = take_within(ch, 10)
            @test ev.type == "session.created"
            @test ev.session_id == session.session_id
        finally
            unsubscribe()
        end
    end

    e2e_test(ctx, "should_filter_session_lifecycle_events_by_type") do
        ch, unsubscribe = first_event(h -> on_lifecycle(h, client, "session.created"))
        try
            session = e2e_session(ctx; on_permission_request=approve_all)
            ev = take_within(ch, 10)
            @test ev.type == "session.created"
            @test ev.session_id == session.session_id
        finally
            unsubscribe()
        end
    end

    e2e_test(ctx, "disposing_lifecycle_subscription_stops_receiving_events") do
        disposed = Ref(0)
        unsubscribe_disposed = on_lifecycle(_ -> (disposed[] += 1), client)
        unsubscribe_disposed()
        ch, unsubscribe = first_event(h -> on_lifecycle(h, client, "session.created"))
        try
            session = e2e_session(ctx; on_permission_request=approve_all)
            ev = take_within(ch, 10)
            @test ev.session_id == session.session_id
            @test disposed[] == 0
        finally
            unsubscribe()
        end
    end

    e2e_test(ctx, "stop_disconnects_client_and_disposes_rpc_surface") do
        isolated = e2e_client(ctx; inprocess=false)
        @test isempty(stop!(isolated))
        # The Julia client has no separate rpc handle: a stopped client holds no connection
        # and restarts lazily on the next call instead of raising.
        @test isolated.conn === nothing
        @test isolated.transport === nothing
    end

    e2e_test(ctx, "should_receive_session_updated_lifecycle_event_for_non_ephemeral_activity") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        ch, unsubscribe = first_event(h -> on_lifecycle(ev -> ev.type == "session.updated" &&
                                                              ev.session_id == session.session_id && h(ev), client))
        try
            SessionRpc.Mode.set(session; mode="plan")
            ev = take_within(ch, 15)
            @test ev.type == "session.updated"
            @test ev.session_id == session.session_id
        finally
            unsubscribe()
        end
    end

    e2e_test(ctx, "should_receive_session_deleted_lifecycle_event_when_deleted") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        sid = session.session_id
        message = send_and_wait(session, "Say SESSION_DELETED_OK exactly."; timeout=60)
        @test occursin("SESSION_DELETED_OK", something(message.data["content"], ""))
        ch, unsubscribe = first_event(h -> on_lifecycle(ev -> ev.type == "session.deleted" &&
                                                              ev.session_id == sid && h(ev), client))
        try
            disconnect(session)
            delete_session(client, sid)
            ev = take_within(ch, 15)
            @test ev.type == "session.deleted"
            @test ev.session_id == sid
        finally
            unsubscribe()
        end
    end
end
end
