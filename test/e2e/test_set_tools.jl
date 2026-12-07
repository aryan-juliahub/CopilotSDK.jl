# Port of upstream python/e2e/test_set_tools_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_set_tools
using Test, CopilotSDK, ..E2E

const FRUIT_PROMPT = "Use lookup_fruit to find the fruit for code 42."
const FRUIT_AND_VEGETABLE_PROMPT = "Use lookup_fruit to find the fruit for code 42 again, and use lookup_vegetable to find the " *
                                   "vegetable for code 7."
const VEGETABLE_PROMPT = "Use lookup_vegetable to find the vegetable for code 7."

code_schema(desc) = Dict("type" => "object", "properties" => Dict("code" => Dict("type" => "integer", "description" => desc)),
                         "required" => ["code"])

lookup_fruit(fruit, calls=nothing) =
    define_tool("lookup_fruit", "Looks up the fruit for a numeric code", code_schema("Fruit code")) do inv
        calls === nothing || push!(calls, inv.arguments["code"])
        fruit
    end
lookup_vegetable(calls=nothing) =
    define_tool("lookup_vegetable", "Looks up the vegetable for a numeric code", code_schema("Vegetable code")) do inv
        calls === nothing || push!(calls, inv.arguments["code"])
        "carrot"
    end
retired_lookup() = Tool("retired_lookup", "Looks up a retired value", nothing, inv -> ToolResult("retired"))
invalid_tool(calls) = Tool("invalid.tool", "Has a name the runtime rejects", nothing, inv -> (push!(calls, 1); ToolResult("never")))

offered_tools(ex) = Set(t["function"]["name"] for t in something(get(ex["request"], "tools", nothing), Any[]) if haskey(t, "function"))

function index_of_prompt(exs, prompt)
    for (i, ex) in enumerate(exs), m in ex["request"]["messages"]
        c = get(m, "content", nothing)
        text = c isa AbstractString ? c : string(c)
        get(m, "role", nothing) == "user" && occursin(prompt, text) && return i
    end
    return 0
end

E2E.e2e_file("set_tools") do ctx
    e2e_test(ctx, "replaces_tools_on_a_created_session") do
        original, replacement, vegetables = Int[], Int[], Int[]
        session = e2e_session(ctx; on_permission_request=approve_all,
                              tools=[lookup_fruit("apple", original), retired_lookup()])
        first_reply = send_and_wait(session, FRUIT_PROMPT; timeout=30)
        @test occursin("apple", first_reply.data["content"])
        set_tools(session, [lookup_fruit("dragonfruit", replacement), lookup_vegetable(vegetables)])
        second = send_and_wait(session, FRUIT_AND_VEGETABLE_PROMPT; timeout=30)
        @test occursin("dragonfruit", second.data["content"])
        @test occursin("carrot", second.data["content"])
        @test original == [42]
        @test replacement == [42]
        @test vegetables == [7]
        exs = exchanges(ctx)
        from = index_of_prompt(exs, FRUIT_AND_VEGETABLE_PROMPT)
        @test from > 1
        for ex in exs[1:from-1]
            tools = offered_tools(ex)
            @test issubset(Set(["lookup_fruit", "retired_lookup"]), tools)
            @test !("lookup_vegetable" in tools)
        end
        for ex in exs[max(from, 1):end]
            tools = offered_tools(ex)
            @test issubset(Set(["lookup_fruit", "lookup_vegetable"]), tools)
            @test !("retired_lookup" in tools)
        end
    end

    e2e_test(ctx, "replaces_tools_on_a_resumed_session") do
        created_calls = Int[]
        created = e2e_session(ctx; on_permission_request=approve_all, tools=[lookup_fruit("apple", created_calls)])
        sid = created.session_id
        first_reply = send_and_wait(created, FRUIT_PROMPT; timeout=30)
        @test occursin("apple", first_reply.data["content"])
        @test created_calls == [42]
        disconnect(created)

        fruits, vegetables = Int[], Int[]
        resumed = resume_session(ctx.client, sid; on_permission_request=approve_all, tools=[lookup_fruit("apple", fruits)])
        set_tools(resumed, [lookup_vegetable(vegetables)])
        answer = send_and_wait(resumed, VEGETABLE_PROMPT; timeout=30)
        @test occursin("carrot", answer.data["content"])
        @test vegetables == [7]
        @test isempty(fruits)
        exs = exchanges(ctx)
        from = index_of_prompt(exs, VEGETABLE_PROMPT)
        @test from > 1
        for ex in exs[max(from, 1):end]
            tools = offered_tools(ex)
            @test "lookup_vegetable" in tools
            @test !("lookup_fruit" in tools)
        end
    end

    e2e_test(ctx, "keeps_the_previous_tools_when_a_replacement_is_rejected") do
        original, replacement, invalid = Int[], Int[], Int[]
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[lookup_fruit("apple", original)])
        @test_throws Exception set_tools(session, [lookup_fruit("dragonfruit", replacement), invalid_tool(invalid)])
        answer = send_and_wait(session, FRUIT_PROMPT; timeout=30)
        @test occursin("apple", answer.data["content"])
        @test original == [42]
        @test isempty(replacement)
        @test isempty(invalid)
    end
end
end
