# Port of upstream python/e2e/test_multi_turn_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_multi_turn
using Test, CopilotSDK, ..E2E

function assert_tool_turn_ordering(events, turn)
    types = [e.type for e in events]
    user = findfirst(==("user.message"), types)
    starts = findall(==("tool.execution_start"), types)
    completes = findall(==("tool.execution_complete"), types)
    @test user !== nothing
    @test !isempty(starts)
    @test !isempty(completes)
    (user === nothing || isempty(starts) || isempty(completes)) && return
    @test user < first(starts)
    start_ids = Set(events[i].data["toolCallId"] for i in starts)
    @test all(events[i].data["toolCallId"] in start_ids for i in completes)
    last_complete = last(completes)
    assistant = findnext(==("assistant.message"), types, last_complete + 1)
    @test assistant !== nothing
    assistant === nothing && return
    idle = findnext(==("session.idle"), types, assistant + 1)
    @test idle !== nothing
end

E2E.e2e_file("multi_turn") do ctx
    e2e_test(ctx, "should_use_tool_results_from_previous_turns") do
        write_work_file(ctx, "secret.txt", "The magic number is 42.")
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = SessionEvent[]
        unsubscribe = on(ev -> push!(events, ev), session)
        first_message = send_and_wait(session, "Read the file 'secret.txt' and tell me what the magic number is.")
        @test occursin("42", first_message.data["content"])
        assert_tool_turn_ordering(copy(events), "file read turn")
        empty!(events)
        second = send_and_wait(session, "What is that magic number multiplied by 2?")
        @test occursin("84", second.data["content"])
        unsubscribe()
    end

    e2e_test(ctx, "should_handle_file_creation_then_reading_across_turns") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = SessionEvent[]
        unsubscribe = on(ev -> push!(events, ev), session)
        send_and_wait(session, "Create a file called 'greeting.txt' with the content 'Hello from multi-turn test'.")
        assert_tool_turn_ordering(copy(events), "file creation turn")
        empty!(events)
        @test read(joinpath(ctx.work_dir, "greeting.txt"), String) == "Hello from multi-turn test"
        message = send_and_wait(session, "Read the file 'greeting.txt' and tell me its exact contents.")
        @test occursin("Hello from multi-turn test", message.data["content"])
        assert_tool_turn_ordering(copy(events), "file read turn")
        unsubscribe()
    end
end
end
