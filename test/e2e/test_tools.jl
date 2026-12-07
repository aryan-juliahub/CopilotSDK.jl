# Port of upstream python/e2e/test_tools_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_tools
using Test, CopilotSDK, ..E2E

schema(props::Pair...; required=String[first(p) for p in props]) =
    Dict("type" => "object", "properties" => Dict(props...), "required" => required)
str(desc=nothing) = desc === nothing ? Dict("type" => "string") : Dict("type" => "string", "description" => desc)

function tool_messages(exchange, role)
    [m for m in exchange["request"]["messages"] if get(m, "role", nothing) == role]
end

E2E.e2e_file("tools") do ctx
    e2e_test(ctx, "string_schema_apply_patch_override_binds_patch_input") do
        patch = "*** Begin Patch\n*** Add File: override-marker.txt\n+from-native\n*** End Patch"
        calls = Any[]
        apply_patch = define_tool("apply_patch", "Apply a patch", Dict("type" => "string");
                                  overrides_built_in_tool=true) do inv
            push!(calls, inv.arguments)
            "HOST_PATCH_HANDLED"
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[apply_patch])
        response = send_and_wait(session, "Use apply_patch to apply the supplied patch."; timeout=30)
        @test calls == Any[patch]
        @test response.data["content"] == "Host override completed."
        @test !isfile(joinpath(ctx.work_dir, "override-marker.txt"))
    end

    e2e_test(ctx, "invokes_built_in_tools") do
        write_work_file(ctx, "README.md", "# ELIZA, the only chatbot you'll ever need")
        session = e2e_session(ctx; on_permission_request=approve_all)
        msg = send_and_wait(session, "What's the first line of README.md in this directory?"; timeout=30)
        @test occursin("ELIZA", msg.data["content"])
    end

    encrypt(handler=inv -> uppercase(inv.arguments["input"])) =
        define_tool(handler, "encrypt_string", "Encrypts a string", schema("input" => str("String to encrypt")))

    e2e_test(ctx, "invokes_custom_tool") do
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[encrypt()])
        msg = send_and_wait(session, "Use encrypt_string to encrypt this string: Hello"; timeout=30)
        @test occursin("HELLO", msg.data["content"])
    end

    e2e_test(ctx, "low_level_tool_definition") do
        current_phase = Ref("")
        phase = define_tool("set_current_phase", "Sets the current phase of the agent",
                            schema("phase" => Dict("type" => "string", "description" => "Current phase",
                                                   "pattern" => "^(searching|analyzing|done)\$"))) do inv
            current_phase[] = inv.arguments["phase"]
            "Phase set to $(current_phase[])"
        end
        keywords = String[]
        search = define_tool("search_items", "Search for items by keyword", schema("keyword" => str())) do inv
            push!(keywords, string(get(inv.arguments, "keyword", "")))
            "Found: item_alpha, item_beta"
        end
        session = e2e_session(ctx; on_permission_request=approve_all,
                              available_tools=add_builtin!(add_custom!(ToolSet(), "*"), "web_fetch"),
                              tools=[phase, search])
        msg = send_and_wait(session, "First, set the current phase to 'analyzing'. Then search for items with " *
                                     "keyword 'copilot'. Report the phase and search results."; timeout=30)
        content = lowercase(something(msg.data["content"], ""))
        @test !isempty(content)
        @test occursin("analyzing", content)
        @test occursin("item_alpha", content) || occursin("item_beta", content)
        @test current_phase[] == "analyzing"
        @test keywords == ["copilot"]
    end

    e2e_test(ctx, "handles_tool_calling_errors") do
        location = define_tool("get_user_location", "Gets the user's location") do inv
            error("Melbourne")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[location])
        answer = send_and_wait(session, "What is my location? If you can't find out, just say 'unknown'."; timeout=30)
        @test answer !== nothing
        last_conversation = exchanges(ctx)[end]
        calls = reduce(vcat, [m["tool_calls"] for m in tool_messages(last_conversation, "assistant")
                              if haskey(m, "tool_calls")]; init=Any[])
        @test length(calls) == 1
        call = calls[1]
        @test call["type"] == "function"
        @test call["function"]["name"] == "get_user_location"
        results = tool_messages(last_conversation, "tool")
        @test length(results) == 1
        @test results[1]["tool_call_id"] == call["id"]
        @test !occursin("Melbourne", string(results[1]["content"]))
        @test !occursin("Melbourne", answer.data["content"])
        @test occursin("unknown", lowercase(answer.data["content"]))
    end

    e2e_test(ctx, "can_receive_and_return_complex_types") do
        expected_session_id = Ref("")
        seen = Ref{Any}(nothing)
        db_query = define_tool("db_query", "Performs a database query",
                               schema("query" => schema("table" => str(),
                                                        "ids" => Dict("type" => "array", "items" => Dict("type" => "integer")),
                                                        "sortAscending" => Dict("type" => "boolean")))) do inv
            seen[] = (inv.arguments["query"], inv.session_id)
            [Dict("countryId" => 19, "cityName" => "Passos", "population" => 135460),
             Dict("countryId" => 12, "cityName" => "San Lorenzo", "population" => 204356)]
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[db_query])
        expected_session_id[] = session.session_id
        msg = send_and_wait(session, "Perform a DB query for the 'cities' table using IDs 12 and 19, " *
                                     "sorting ascending. Reply only with lines of the form: [cityname] [population]";
                            timeout=30)
        query, sid = seen[]
        @test query["table"] == "cities"
        @test query["ids"] == [12, 19]
        @test query["sortAscending"] === true
        @test sid == expected_session_id[]
        content = msg.data["content"]
        @test occursin("Passos", content)
        @test occursin("San Lorenzo", content)
        @test occursin("135460", replace(content, "," => ""))
        @test occursin("204356", replace(content, "," => ""))
    end

    e2e_test(ctx, "skippermission_sent_in_tool_definition") do
        lookup = define_tool("safe_lookup", "A safe lookup that skips permission",
                             schema("id" => str("ID to look up")); skip_permission=true) do inv
            "RESULT: $(inv.arguments["id"])"
        end
        asked = Ref(false)
        session = e2e_session(ctx; on_permission_request=(req, inv) -> (asked[] = true; nothing), tools=[lookup])
        msg = send_and_wait(session, "Use safe_lookup to look up 'test123'"; timeout=30)
        @test occursin("RESULT: test123", msg.data["content"])
        @test !asked[]
    end

    e2e_test(ctx, "overrides_built_in_tool_with_custom_tool") do
        grep = define_tool("grep", "A custom grep implementation that overrides the built-in",
                           schema("query" => str("Search query")); overrides_built_in_tool=true) do inv
            "CUSTOM_GREP_RESULT: $(inv.arguments["query"])"
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[grep])
        msg = send_and_wait(session, "Use grep to search for the word 'hello'"; timeout=30)
        @test occursin("CUSTOM_GREP_RESULT", msg.data["content"])
    end

    e2e_test(ctx, "invokes_custom_tool_with_permission_handler") do
        requests = Any[]
        handler = (req, inv) -> (push!(requests, req); Dict("kind" => "approve-once"))
        session = e2e_session(ctx; on_permission_request=handler, tools=[encrypt()])
        msg = send_and_wait(session, "Use encrypt_string to encrypt this string: Hello"; timeout=30)
        @test occursin("HELLO", msg.data["content"])
        custom = [r for r in requests if r["kind"] == "custom-tool"]
        @test !isempty(custom)
        @test !isempty(custom) && custom[1]["toolName"] == "encrypt_string"
    end

    e2e_test(ctx, "denies_custom_tool_when_permission_denied") do
        called = Ref(false)
        tool = encrypt(inv -> (called[] = true; uppercase(inv.arguments["input"])))
        session = e2e_session(ctx; on_permission_request=(req, inv) -> Dict("kind" => "reject"), tools=[tool])
        msg = send_and_wait(session, "Use encrypt_string to encrypt this string: Hello"; timeout=30)
        @test msg !== nothing
        @test !called[]
    end

    e2e_test(ctx, "should_execute_multiple_custom_tools_in_parallel_single_turn") do
        city = Channel{String}(1)
        country = Channel{String}(1)
        lookup_city = Tool("lookup_city", "Looks up city information", schema("city" => str("City name")),
                           inv -> (c = get(inv.arguments, "city", ""); isready(city) || put!(city, c);
                                   ToolResult("CITY_$(uppercase(c))")))
        lookup_country = Tool("lookup_country", "Looks up country information", schema("country" => str("Country name")),
                              inv -> (c = get(inv.arguments, "country", ""); isready(country) || put!(country, c);
                                      ToolResult("COUNTRY_$(uppercase(c))")))
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[lookup_city, lookup_country])
        msg = send_and_wait(session, "Use lookup_city with 'Paris' and lookup_country with 'France' at the same time," *
                                     " then combine both results in your reply."; timeout=60)
        @test take!(city) == "Paris"
        @test take!(country) == "France"
        @test occursin("CITY_PARIS", msg.data["content"])
        @test occursin("COUNTRY_FRANCE", msg.data["content"])
    end

    e2e_test(ctx, "should_respect_availabletools_and_excludedtools_combined") do
        excluded_called = Ref(false)
        allowed = Tool("allowed_tool", "An allowed tool", schema("input" => str("Input value")),
                       inv -> ToolResult("ALLOWED_$(uppercase(get(inv.arguments, "input", "")))"))
        excluded = Tool("excluded_tool", "A tool that should be excluded", schema("input" => str("Input value")),
                        inv -> (excluded_called[] = true; ToolResult("EXCLUDED_$(uppercase(get(inv.arguments, "input", "")))")))
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[allowed, excluded],
                              available_tools=["allowed_tool", "excluded_tool"], excluded_tools=["excluded_tool"])
        result = send_and_wait(session, "Use the allowed_tool with input 'test'. Do NOT use excluded_tool."; timeout=60)
        @test occursin("ALLOWED_TEST", result.data["content"])
        @test !excluded_called[]
    end
end
end
