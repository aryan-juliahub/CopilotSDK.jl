# Port of upstream python/e2e/test_suspend_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_suspend
using Test, CopilotSDK, ..E2E

const SUSPEND_TIMEOUT = 60

value_tool(handler, name) = define_tool(name, "Transforms a value",
    Dict("type" => "object",
         "properties" => Dict("value" => Dict("type" => "string", "description" => "Value to transform")),
         "required" => ["value"])) do inv
    ToolResult(string(handler(something(inv.arguments, Dict()))))
end

safe_disconnect(s) = try disconnect(s) catch end
safe_stop(c) = try isempty(stop!(c)) || force_stop!(c) catch; force_stop!(c) end

E2E.e2e_file("suspend") do ctx
    e2e_test(ctx, "should_suspend_idle_session_without_throwing") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Reply with: SUSPEND_IDLE_OK")
        @test SessionRpc.suspend(session; timeout=SUSPEND_TIMEOUT) === nothing
        safe_disconnect(session)
    end

    e2e_test(ctx, "should_allow_resume_and_continue_conversation_after_suspend") do
        token = "jl-tcp-shared-test-token"
        server = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=token,
                                                          env=E2E.runtime_env(ctx), working_directory=ctx.work_dir,
                                                          base_directory=ctx.home_dir),
                               github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
        start!(server)
        try
            port = runtime_port(server)
            first_client = CopilotClient(; runtime=for_tcp("localhost", port; connection_token=token), request_timeout=120)
            session_id = try
                s1 = create_session(first_client; on_permission_request=approve_all, working_directory=ctx.work_dir)
                send_and_wait(s1, "Remember the magic word: SUSPENSE. Reply with: SUSPEND_TURN_ONE")
                SessionRpc.suspend(s1; timeout=SUSPEND_TIMEOUT)
                disconnect(s1)
                s1.session_id
            finally
                safe_stop(first_client)
            end
            resumed = CopilotClient(; runtime=for_tcp("localhost", port; connection_token=token), request_timeout=120)
            try
                s2 = resume_session(resumed, session_id; on_permission_request=approve_all)
                follow_up = send_and_wait(s2, "What was the magic word I asked you to remember? Reply with just the word.")
                @test follow_up !== nothing
                @test occursin("SUSPENSE", uppercase(something(follow_up.data["content"], "")))
                safe_disconnect(s2)
            finally
                safe_stop(resumed)
            end
        finally
            safe_stop(server)
        end
    end

    e2e_test(ctx, "should_cancel_pending_permission_request_when_suspending") do
        captured = Channel{Any}(1)
        release = Channel{Any}(1)
        tool_invoked = Ref(false)
        hold(request, _) = (isready(captured) || put!(captured, request); fetch(release))
        tool = value_tool("suspend_cancel_permission_tool") do args
            tool_invoked[] = true
            "SHOULD_NOT_RUN_" * string(get(args, "value", ""))
        end
        session = e2e_session(ctx; on_permission_request=hold, tools=[tool])
        try
            send(session, "Use suspend_cancel_permission_tool with value 'omega', then reply with the result.")
            @test timedwait(() -> isready(captured), SUSPEND_TIMEOUT) == :ok
            SessionRpc.suspend(session; timeout=SUSPEND_TIMEOUT)
            @test !tool_invoked[]
        finally
            isready(release) || put!(release, Dict("kind" => "user-not-available"))
            safe_disconnect(session)
        end
    end

    e2e_test(ctx, "should_reject_pending_external_tool_when_suspending") do
        started = Channel{Any}(1)
        requested = Channel{Any}(1)
        release = Channel{Any}(1)
        tool = value_tool("suspend_reject_external_tool") do args
            isready(started) || put!(started, args["value"])
            fetch(release)
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[tool])
        unsubscribe = on(session) do ev
            ev.type == "external_tool.requested" && ev.data["toolName"] == "suspend_reject_external_tool" &&
                !isready(requested) && put!(requested, ev)
        end
        try
            send(session, "Use suspend_reject_external_tool with value 'sigma', then reply with the result.")
            @test timedwait(() -> isready(requested) && isready(started), SUSPEND_TIMEOUT) == :ok
            @test !isempty(string(fetch(requested).data["requestId"]))
            @test fetch(started) == "sigma"
            SessionRpc.suspend(session; timeout=SUSPEND_TIMEOUT)
        finally
            unsubscribe()
            isready(release) || put!(release, "RELEASED_AFTER_SUSPEND")
            safe_disconnect(session)
        end
    end
end
end
