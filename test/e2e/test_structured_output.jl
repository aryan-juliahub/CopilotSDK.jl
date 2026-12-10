# Port of upstream python/e2e/test_structured_output_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_structured_output
using Test, CopilotSDK, JSON, ..E2E

schema_of(title, props::Pair...) = Dict(
    "additionalProperties" => false,
    "properties" => Dict(name => Dict("title" => uppercasefirst(name), "type" => type) for (name, type) in props),
    "required" => [first(p) for p in props], "title" => title, "type" => "object")

const INVENTORY = schema_of("Inventory", "count" => "integer", "color" => "string")
const ANSWER = schema_of("Answer", "answer" => "integer")
const TOOL_ANSWER = schema_of("ToolAnswer", "answer" => "integer", "contract" => "string")
const FIRST = schema_of("First", "first" => "integer")
const SECOND = schema_of("Second", "second" => "integer")
const NO_ARGS = Dict("type" => "object", "properties" => Dict())

config(ctx; tools=nothing, hooks=nothing, streaming=nothing) = (;
    events=streaming === nothing ? nothing : (; streaming),
    model="byok/gpt-4.1",
    github=(; capi=(; enabled=false)),
    tools=tools === nothing ? (; available_tools=["custom:*"]) : (; available_tools=["custom:*"], definitions=tools),
    permissions=(; on_request=approve_all),
    hooks=hooks === nothing ? nothing : (; handlers=hooks),
    inference=(;
        models=[(; id="gpt-4.1", provider="byok", model_id="gpt-4.1", wire_model="gpt-4.1")],
        providers=[(; name="byok", type="openai", wire_api="completions", base_url=ctx.proxy.url,
                      api_key=DEFAULT_GITHUB_TOKEN,
                      headers=Dict("Copilot-Integration-Id" => "copilot-developer-cli",
                                   "Copilot-Harness-Id" => "copilot-sdk",
                                   "X-GitHub-Api-Version" => "2026-08-01"))]))

session_for(ctx; kwargs...) = e2e_session(ctx; (k => v for (k, v) in pairs(config(ctx; kwargs...)) if v !== nothing)...)

main_replies(replies; tool_free=false) = ev -> begin
    if ev.agent_id === nothing && ev.type == "assistant.message" &&
       (!tool_free || isempty(something(get(ev.data, "toolRequests", nothing), [])))
        push!(replies, ev.data)
    end
end

E2E.e2e_file("structured_output") do ctx
    e2e_test(ctx, "infers_typed_result_after_custom_tool") do
        aliased = schema_of("AliasedInventory", "count" => "integer", "color" => "string")
        calls = Ref(0)
        tool = define_tool("get_inventory", "Get the current widget inventory.", NO_ARGS) do inv
            calls[] += 1
            "The inventory contains 42 red widgets."
        end
        session = session_for(ctx; tools=[tool], streaming=true)
        deltas = []
        unsubscribe = on(ev -> push!(deltas, ev.data), session, "assistant.message_delta")
        result = send_and_wait_structured(session, "Call get_inventory, then report the widget count and color.",
                                          aliased; timeout=30)
        @test result["count"] == 42
        @test result["color"] == "red"
        @test calls[] > 0
        @test !isempty(deltas)
        unsubscribe()
        ordinary = send_and_wait(session, "Now reply with exactly the plain text HELLO, not JSON."; timeout=30)
        @test strip(ordinary.data["content"]) == "HELLO"
        ex = exchanges(ctx)
        @test length(ex) >= 3
        for exchange in ex[1:end-1]
            @test exchange["request"]["response_format"] ==
                  Dict("type" => "json_schema",
                       "json_schema" => Dict("name" => "response", "strict" => true, "schema" => aliased))
        end
        @test !haskey(ex[end]["request"], "response_format")
    end

    e2e_test(ctx, "typed_wait_returns_stop_hook_correction") do
        stops = Ref(0)
        hooks = SessionHooks(on_agent_stop=(input, inv) -> begin
            stops[] += 1
            stops[] == 1 ? Dict("decision" => "block",
                                "reason" => "Correct the answer to 99, not 42. Do not use tools.") : nothing
        end)
        session = session_for(ctx; hooks)
        replies = []
        unsubscribe = on(main_replies(replies), session)
        result = send_and_wait_structured(session, "What is 19 + 23? Do not use tools.", ANSWER; timeout=30)
        @test result["answer"] == 99
        @test stops[] == 2
        @test [JSON.parse(r["content"])["answer"] for r in replies] == [42, 99]
        @test replies[1]["originatingMessageId"] !== nothing
        @test replies[1]["originatingMessageId"] == replies[2]["originatingMessageId"]
        unsubscribe()
    end

    e2e_test(ctx, "send_selects_correlated_response_after_idle") do
        entered, release = Base.Event(), Base.Event()
        tool = define_tool("read_inventory", "Read the current widget count and color.", NO_ARGS) do inv
            "The inventory contains 42 red widgets."
        end
        hooks = SessionHooks(on_agent_stop=(input, inv) -> (notify(entered); wait(release); nothing))
        session = session_for(ctx; tools=[tool], hooks)
        idle = Channel{Any}(1)
        replies = []
        unsubscribe = on(session) do ev
            ev.agent_id === nothing || return
            if ev.type == "assistant.message"
                push!(replies, ev.data)
            elseif ev.type in ("session.idle", "session.error") && !isready(idle)
                put!(idle, ev)
            end
        end
        try
            origin = send(session, "Call read_inventory once, then report the current widget count and color.";
                          response_schema=INVENTORY)
            @test timedwait(() -> entered.set, 30.0) == :ok
            @test !isready(idle)
            notify(release)
            @test timedwait(() -> isready(idle), 30.0) == :ok
            @test take!(idle).type == "session.idle"
            final = replies[findlast(r -> r["originatingMessageId"] == origin, replies)]
            @test final === replies[end]
            @test isempty(something(final["toolRequests"], []))
            @test any(r -> !isempty(something(r["toolRequests"], [])), replies)
            @test JSON.parse(final["content"]) == Dict("count" => 42, "color" => "red")
        finally
            notify(release)
            unsubscribe()
        end
    end

    e2e_test(ctx, "rejects_invalid_formats_before_admission") do
        session = session_for(ctx)
        events = SessionEvent[]
        unsubscribe = on(ev -> push!(events, ev), session)
        @test_throws ArgumentError send_and_wait_structured(session, "Must not be admitted", ANSWER; mode="immediate")
        schema = Dict("type" => "object", "description" => "x"^(32 * 1024 * 1024))
        err = try
            send_and_wait(session, "Must not be admitted"; response_schema=schema, timeout=30)
            nothing
        catch e
            e
        end
        @test err !== nothing && occursin("32 MiB", sprint(showerror, err))
        err = try
            SessionRpc.send_messages(session; messages=[],
                                     response_format=Dict("type" => "json_schema",
                                                          "jsonSchema" => Dict("name" => "response", "schema" => schema)))
            nothing
        catch e
            e
        end
        @test err !== nothing && occursin("32 MiB", sprint(showerror, err))
        @test isempty(SessionRpc.Queue.pending_items(session).items)
        @test !any(ev -> ev.type in ("user.message", "session.error"), events)
        @test isempty(exchanges(ctx))
        unsubscribe()
    end

    e2e_test(ctx, "sends_explicit_schema_for_message_and_batch") do
        session = session_for(ctx)
        idle = Channel{Any}(1)
        replies = []
        unsubscribe = on(session) do ev
            ev.agent_id === nothing || return
            if ev.type == "assistant.message"
                push!(replies, ev.data)
            elseif ev.type in ("session.idle", "session.error") && !isready(idle)
                put!(idle, ev)
            end
        end
        accepted = SessionRpc.send_messages(session;
            messages=[Dict("prompt" => "There are 42 red widgets in stock."),
                      Dict("prompt" => "Report the widget count and color.")],
            response_format=Dict("type" => "json_schema",
                                 "jsonSchema" => Dict("name" => "inventory", "schema" => INVENTORY, "strict" => true)))
        @test timedwait(() -> isready(idle), 30.0) == :ok
        @test take!(idle).type == "session.idle"
        final = replies[findlast(r -> r["originatingMessageId"] == accepted.message_ids[end], replies)]
        @test JSON.parse(final["content"]) == Dict("count" => 42, "color" => "red")
        unsubscribe()
        updated = send_and_wait(session, "The inventory now has 21 blue widgets. Report the new count and color.";
                                response_schema=INVENTORY, timeout=30)
        @test JSON.parse(updated.data["content"]) == Dict("count" => 21, "color" => "blue")
    end

    e2e_test(ctx, "typed_wait_returns_stop_hook_correction_after_terminal_tool") do
        calls, stops = Ref(0), Ref(0)
        tool = define_tool("lookup_number", "Return the number needed for the calculation.", NO_ARGS;
                           is_terminal=true, skip_permission=true) do inv
            calls[] += 1
            58
        end
        hooks = SessionHooks(on_agent_stop=(input, inv) -> begin
            stops[] += 1
            stops[] == 1 ? Dict("decision" => "block",
                                "reason" => "Correct the answer to 99, not 63. Do not use tools.") : nothing
        end)
        session = session_for(ctx; tools=[tool], hooks)
        replies = []
        unsubscribe = on(main_replies(replies; tool_free=true), session)
        result = send_and_wait_structured(session,
            "Call lookup_number exactly once, then add 5 to the returned number. Do not guess its result.",
            ANSWER; timeout=30)
        @test result["answer"] == 99
        @test calls[] == 1
        @test stops[] == 2
        @test [JSON.parse(r["content"])["answer"] for r in replies] == [63, 99]
        @test replies[1]["originatingMessageId"] == replies[2]["originatingMessageId"]
        unsubscribe()
    end

    e2e_test(ctx, "typed_result_after_terminal_tool_and_steering") do
        calls = Ref(0)
        holder = Ref{Any}(nothing)
        tool = define_tool("lookup_number", "Return the number needed for the calculation.", NO_ARGS;
                           is_terminal=true, skip_permission=true) do inv
            calls[] += 1
            send(holder[], "Continue with the original calculation. Do not call any more tools."; mode="immediate")
            58
        end
        session = holder[] = session_for(ctx; tools=[tool])
        result = send_and_wait_structured(session,
            "Call lookup_number exactly once, then add 5 to the returned number. Do not guess its result.",
            TOOL_ANSWER; timeout=30)
        @test result == Dict("answer" => 63, "contract" => "typed_tool")
        @test calls[] == 1
        ex = exchanges(ctx)
        @test length(ex) >= 2
        for exchange in ex[2:end]
            @test exchange["request"]["tool_choice"] == "none"
        end
        for exchange in ex
            @test exchange["request"]["response_format"]["json_schema"]["schema"] == TOOL_ANSWER
        end
    end

    e2e_test(ctx, "typed_wait_returns_late_steering_response") do
        stops = Ref(0)
        steering = Ref{Any}(nothing)
        holder = Ref{Any}(nothing)
        hooks = SessionHooks(on_agent_stop=(input, inv) -> begin
            stops[] += 1
            stops[] == 1 && (steering[] = send(holder[], "Change the answer to 99. Do not use tools."; mode="immediate"))
            nothing
        end)
        session = holder[] = session_for(ctx; hooks)
        result = send_and_wait_structured(session, "What is 19 + 23? Do not use tools.", ANSWER; timeout=30)
        @test result["answer"] == 99
        @test stops[] == 2
        @test steering[] !== nothing
    end

    e2e_test(ctx, "concurrent_typed_sends_return_their_own_results") do
        entered, release = Base.Event(), Base.Event()
        tool = define_tool("first_number", "Get the number for the first question.", NO_ARGS) do inv
            notify(entered)
            wait(release)
            42
        end
        session = session_for(ctx; tools=[tool])
        first_task = Threads.@spawn send_and_wait_structured(session,
            "Call first_number exactly once and report its returned number.", FIRST; timeout=30)
        try
            @test timedwait(() -> entered.set, 30.0) == :ok
            second_task = Threads.@spawn send_and_wait_structured(session, "What is 30 + 7? Do not use tools.",
                                                                  SECOND; timeout=30)
            @test timedwait(() -> !isempty(SessionRpc.Queue.pending_items(session).items), 30.0) == :ok
            notify(release)
            @test fetch(first_task)["first"] == 42
            @test fetch(second_task)["second"] == 37
        finally
            notify(release)
        end
    end
end
end
