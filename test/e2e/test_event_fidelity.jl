# Port of upstream python/e2e/test_event_fidelity_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_event_fidelity
using Test, CopilotSDK, ..E2E

function collect_events(f, session)
    events = SessionEvent[]
    unsubscribe = on(ev -> push!(events, ev), session)
    try
        f()
    finally
        unsubscribe()
    end
    return events
end

nonempty(x) = x !== nothing && !isempty(string(x))

E2E.e2e_file("event_fidelity") do ctx
    e2e_test(ctx, "should_emit_events_in_correct_order_for_tool_using_conversation") do
        write_work_file(ctx, "hello.txt", "Hello World")
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(session) do
            send_and_wait(session, "Read the file 'hello.txt' and tell me its contents.")
        end
        types = [e.type for e in events]
        @test "user.message" in types
        @test "assistant.message" in types
        assistant = findlast(==("assistant.message"), types)
        @test findfirst(==("user.message"), types) < assistant
        @test assistant < findlast(==("session.idle"), types)
    end

    e2e_test(ctx, "should_include_valid_fields_on_all_events") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(session) do
            send_and_wait(session, "What is 5+5? Reply with just the number.")
        end
        @test all(e -> nonempty(e.id) && e.timestamp !== nothing, events)
        user = events[findfirst(e -> e.type == "user.message", events)]
        @test nonempty(user.data["content"])
        assistant = events[findfirst(e -> e.type == "assistant.message", events)]
        @test nonempty(assistant.data["messageId"])
        @test assistant.data["content"] !== nothing
    end

    e2e_test(ctx, "should_emit_tool_execution_events_with_correct_fields") do
        write_work_file(ctx, "data.txt", "test data")
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(() -> send_and_wait(session, "Read the file 'data.txt'."), session)
        starts = [e for e in events if e.type == "tool.execution_start"]
        completes = [e for e in events if e.type == "tool.execution_complete"]
        @test length(starts) >= 1
        @test length(completes) >= 1
        @test nonempty(starts[1].data["toolCallId"])
        @test nonempty(starts[1].data["toolName"])
        @test nonempty(completes[1].data["toolCallId"])
    end

    e2e_test(ctx, "should_emit_assistant_message_with_messageid") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(() -> send_and_wait(session, "Say 'pong'."), session)
        messages = [e for e in events if e.type == "assistant.message"]
        @test length(messages) >= 1
        @test nonempty(messages[1].data["messageId"])
        @test occursin("pong", messages[1].data["content"])
    end

    e2e_test(ctx, "should_emit_assistant_usage_event_after_model_call") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(() -> send_and_wait(session, "What is 5+5? Reply with just the number."), session)
        usage = [e for e in events if e.type == "assistant.usage"]
        @test length(usage) >= 1
        @test usage[end].id !== nothing
        @test usage[end].timestamp !== nothing
        @test nonempty(usage[end].data["model"])
    end

    e2e_test(ctx, "should_emit_session_usage_info_event_after_model_call") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = collect_events(() -> send_and_wait(session, "What is 5+5? Reply with just the number."), session)
        infos = [e for e in events if e.type == "session.usage_info"]
        @test length(infos) >= 1
        @test infos[end].data["currentTokens"] > 0
        @test infos[end].data["messagesLength"] > 0
        @test infos[end].data["tokenLimit"] > 0
    end

    e2e_test(ctx, "should_emit_pending_messages_modified_event_when_message_queue_changes") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        answer = nothing
        events = collect_events(session) do
            answer = send_and_wait(session, "What is 9+9? Reply with just the number.")
        end
        @test any(e -> e.type == "pending_messages.modified", events)
        @test occursin("18", answer.data["content"])
    end

    e2e_test(ctx, "should_preserve_message_order_in_getmessages_after_tool_use") do
        write_work_file(ctx, "order.txt", "ORDER_CONTENT_42")
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Read the file 'order.txt' and tell me what the number is.")
        messages = get_messages(session)
        types = [m.type for m in messages]
        idx(f, t) = something(f(==(t), types), -1)
        start, user = idx(findfirst, "session.start"), idx(findfirst, "user.message")
        tstart, tcomplete = idx(findfirst, "tool.execution_start"), idx(findfirst, "tool.execution_complete")
        assistant = idx(findlast, "assistant.message")
        @test all(>=(0), (start, user, tstart, tcomplete, assistant))
        @test start < user < tstart < tcomplete < assistant
        @test any(m -> m.type == "user.message" && occursin("order.txt", something(m.data["content"], "")), messages)
        @test any(m -> m.type == "assistant.message" && occursin("42", something(m.data["content"], "")), messages)
    end
end
end
