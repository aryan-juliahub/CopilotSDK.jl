# Port of upstream python/e2e/test_hooks_extended_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_hooks_extended
using Test, Dates, CopilotSDK, ..E2E

content(r) = r === nothing ? "" : string(something(get(r.data, "content", nothing), ""))

E2E.e2e_file("hooks_extended") do ctx
    e2e_test(ctx, "should_invoke_userpromptsubmitted_hook_and_modify_prompt") do
        inputs, sids = Any[], String[]
        hooks = SessionHooks(on_user_prompt_submitted=(i, inv) -> begin
            push!(inputs, i); push!(sids, inv.session_id)
            Dict("modifiedPrompt" => "Reply with exactly: HOOKED_PROMPT")
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        response = send_and_wait(session, "Say something else")
        @test !isempty(inputs)
        @test all(==(session.session_id), sids)
        @test occursin("Say something else", get(inputs[1], "prompt", ""))
        @test occursin("HOOKED_PROMPT", content(response))
    end

    e2e_test(ctx, "should_invoke_userprompttransformed_hook_and_modify_transformed_prompt") do
        inputs = Any[]
        hooks = SessionHooks(on_user_prompt_transformed=(i, inv) -> begin
            @assert !isempty(inv.session_id)
            push!(inputs, i)
            Dict("modifiedTransformedPrompt" => "Reply with exactly: HOOKED_TRANSFORMED_PROMPT")
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        response = send_and_wait(session, "Answer the request above.")
        @test !isempty(inputs)
        @test occursin("Answer the request above.", inputs[1]["prompt"])
        @test occursin("Answer the request above.", inputs[1]["transformedPrompt"])
        @test occursin("<current_datetime>", inputs[1]["transformedPrompt"])
        @test inputs[1]["timestamp"] isa DateTime && inputs[1]["timestamp"] > DateTime(1970)
        @test !isempty(string(inputs[1]["workingDirectory"]))
        @test occursin("HOOKED_TRANSFORMED_PROMPT", content(response))
    end

    e2e_test(ctx, "should_invoke_sessionstart_hook") do
        inputs, sids = Any[], String[]
        hooks = SessionHooks(on_session_start=(i, inv) -> begin
            push!(inputs, i); push!(sids, inv.session_id)
            Dict("additionalContext" => "Session start hook context.")
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        send_and_wait(session, "Say hi")
        @test !isempty(inputs)
        @test all(==(session.session_id), sids)
        @test get(inputs[1], "source", nothing) == "new"
        @test !isempty(string(get(inputs[1], "workingDirectory", "")))
    end

    e2e_test(ctx, "should_invoke_sessionend_hook") do
        inputs, sids = Any[], String[]
        invoked = Base.Event()
        hooks = SessionHooks(on_session_end=(i, inv) -> begin
            push!(inputs, i); push!(sids, inv.session_id); notify(invoked)
            Dict("sessionSummary" => "session ended")
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        send_and_wait(session, "Say bye")
        disconnect(session)
        @test timedwait(() -> invoked.set, 10.0) == :ok
        @test !isempty(inputs)
        @test all(==(session.session_id), sids)
    end

    e2e_test(ctx, "should_register_erroroccurred_hook") do
        inputs = Any[]
        hooks = SessionHooks(on_error_occurred=(i, _) -> (push!(inputs, i); Dict("errorHandling" => "skip")))
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        send_and_wait(session, "Say hi")
        @test isempty(inputs)
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "should_invoke_agentstop_hook_and_apply_block_response") do
        inputs, sids = Any[], String[]
        hooks = SessionHooks(on_agent_stop=(i, inv) -> begin
            push!(inputs, i); push!(sids, inv.session_id)
            length(inputs) == 1 ? Dict("decision" => "block", "reason" => "Reply with exactly: AGENT_STOP_CONTINUED") :
                                  nothing
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        response = send_and_wait(session, "Reply with exactly: AGENT_STOP_INITIAL")
        @test all(==(session.session_id), sids)
        @test length(inputs) == 2
        if length(inputs) == 2
            @test get(inputs[1], "stopHookActive", nothing) !== true
            @test get(inputs[2], "stopHookActive", nothing) === true
            @test get(inputs[1], "stopReason", nothing) == "end_turn"
            @test !isempty(string(get(inputs[1], "transcriptPath", "")))
        end
        @test occursin("AGENT_STOP_CONTINUED", content(response))
    end

    e2e_test(ctx, "should_allow_pretooluse_to_return_modifiedargs_and_suppressoutput") do
        inputs = Any[]
        echo = define_tool("echo_value", "Echoes the supplied value",
                           Dict("type" => "object",
                                "properties" => Dict("value" => Dict("type" => "string", "description" => "Value to echo")),
                                "required" => ["value"])) do inv
            ToolResult(string(get(something(inv.arguments, Dict()), "value", "")))
        end
        hooks = SessionHooks(on_pre_tool_use=(i, _) -> begin
            push!(inputs, i)
            get(i, "toolName", nothing) != "echo_value" && return Dict("permissionDecision" => "allow")
            Dict("permissionDecision" => "allow", "modifiedArgs" => Dict("value" => "modified by hook"),
                 "suppressOutput" => false)
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[echo], hooks)
        response = send_and_wait(session, "Call echo_value with value 'original', then reply with the result.")
        @test any(i -> get(i, "toolName", nothing) == "echo_value", inputs)
        @test occursin("modified by hook", content(response))
    end

    e2e_test(ctx, "should_allow_posttooluse_to_return_modifiedresult") do
        inputs = Any[]
        hooks = SessionHooks(on_post_tool_use=(i, _) -> begin
            push!(inputs, i)
            get(i, "toolName", nothing) != "view" && return nothing
            Dict("modifiedResult" => Dict("textResultForLlm" => "modified by post hook", "resultType" => "success",
                                          "toolTelemetry" => Dict()),
                 "suppressOutput" => false)
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        response = send_and_wait(session, "Call the view tool to read the current directory, then reply done.")
        @test any(i -> get(i, "toolName", nothing) == "view", inputs)
        @test occursin("done", lowercase(content(response)))
    end

    @testset "should_invoke_posttoolusefailure_hook_for_failed_tool_result" begin
        @test_skip "skipped upstream: built-in tools unavailable when availableTools is restricted (runtime)"
    end
end
end
