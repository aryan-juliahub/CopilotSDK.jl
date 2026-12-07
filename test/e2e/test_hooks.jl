# Port of upstream python/e2e/test_hooks_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_hooks
using Test, CopilotSDK, ..E2E

E2E.e2e_file("hooks") do ctx
    e2e_test(ctx, "should_invoke_pretooluse_hook_when_model_runs_a_tool") do
        inputs, sids = Any[], String[]
        hooks = SessionHooks(on_pre_tool_use=(input, inv) -> begin
            push!(inputs, input); push!(sids, inv.session_id)
            Dict("permissionDecision" => "allow")
        end)
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        write_work_file(ctx, "hello.txt", "Hello from the test!")
        send_and_wait(session, "Read the contents of hello.txt and tell me what it says")
        @test !isempty(inputs)
        @test all(==(session.session_id), sids)
        @test any(i -> !isempty(string(get(i, "toolName", ""))), inputs)
    end

    e2e_test(ctx, "should_invoke_posttooluse_hook_after_model_runs_a_tool") do
        inputs, sids = Any[], String[]
        hooks = SessionHooks(on_post_tool_use=(input, inv) -> (push!(inputs, input); push!(sids, inv.session_id); nothing))
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        write_work_file(ctx, "world.txt", "World from the test!")
        send_and_wait(session, "Read the contents of world.txt and tell me what it says")
        @test !isempty(inputs)
        @test all(==(session.session_id), sids)
        @test any(i -> !isempty(string(get(i, "toolName", ""))), inputs)
        @test any(i -> get(i, "toolResult", nothing) !== nothing, inputs)
    end

    e2e_test(ctx, "should_invoke_both_pretooluse_and_posttooluse_hooks_for_a_single_tool_call") do
        pre, post = Any[], Any[]
        hooks = SessionHooks(on_pre_tool_use=(i, _) -> (push!(pre, i); Dict("permissionDecision" => "allow")),
                             on_post_tool_use=(i, _) -> (push!(post, i); nothing))
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        write_work_file(ctx, "both.txt", "Testing both hooks!")
        send_and_wait(session, "Read the contents of both.txt")
        @test !isempty(pre)
        @test !isempty(post)
        post_names = [get(i, "toolName", nothing) for i in post]
        @test any(i -> get(i, "toolName", nothing) in post_names, pre)
    end

    e2e_test(ctx, "should_deny_tool_execution_when_pretooluse_returns_deny") do
        inputs = Any[]
        hooks = SessionHooks(on_pre_tool_use=(i, _) -> (push!(inputs, i); Dict("permissionDecision" => "deny")))
        session = e2e_session(ctx; on_permission_request=approve_all, hooks)
        original = "Original content that should not be modified"
        write_work_file(ctx, "protected.txt", original)
        response = send_and_wait(session, "Edit protected.txt and replace 'Original' with 'Modified'")
        @test !isempty(inputs)
        @test response !== nothing
        @test read(joinpath(ctx.work_dir, "protected.txt"), String) == original
    end
end
end
