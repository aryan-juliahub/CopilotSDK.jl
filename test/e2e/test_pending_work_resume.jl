# Port of upstream python/e2e/test_pending_work_resume_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_pending_work_resume
using Test, CopilotSDK, ..E2E

const TIMEOUT = 60
const TOKEN = "jl-tcp-shared-test-token"

pending_tool(handler, name) = define_tool(name, "Looks up a value after resumption",
    Dict("type" => "object",
         "properties" => Dict("value" => Dict("type" => "string", "description" => "Value to look up")),
         "required" => ["value"])) do inv
    ToolResult(string(handler(something(inv.arguments, Dict()))))
end

safe_stop(c) = try isempty(stop!(c)) || force_stop!(c) catch; force_stop!(c) end

tcp_server(ctx) = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=TOKEN,
                                                          env=E2E.runtime_env(ctx), working_directory=ctx.work_dir,
                                                          base_directory=ctx.home_dir),
                                github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
observer_client(ctx) = CopilotClient(; runtime=for_spawned_stdio(; path=ctx.cli_path, env=E2E.runtime_env(ctx),
                                                                  working_directory=ctx.work_dir, base_directory=ctx.home_dir),
                                     github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
attach(port) = CopilotClient(; runtime=for_tcp("localhost", port; connection_token=TOKEN), request_timeout=120)

function with_server(f, ctx)
    server = tcp_server(ctx)
    start!(server)
    try
        f(runtime_port(server))
    finally
        safe_stop(server)
    end
end

in_use(observer, sid) = sid in ServerRpc.Sessions.check_in_use(observer; session_ids=[sid]).in_use

function force_stop_for_cold_resume(ctx, client, sid)
    observer = observer_client(ctx)
    start!(observer)
    try
        wait_for_condition(() -> in_use(observer, sid); timeout=TIMEOUT,
                           message="Session '$sid' never acquired its lock before suspension.")
        force_stop!(client)
        wait_for_condition(() -> !in_use(observer, sid); timeout=TIMEOUT,
                           message="Session '$sid' never released its lock after TCP close.")
    finally
        safe_stop(observer)
    end
end

resume_events(session) = [e for e in get_messages(session) if e.type == "session.resume"]

function assert_cold_pending_resume(session)
    resumes = resume_events(session)
    @test length(resumes) == 1
    isempty(resumes) && return
    @test resumes[1].data["sessionWasActive"] == false
    @test resumes[1].data["continuePendingWork"] == true
end

tool_requested(session, name) =
    next_event(ev -> ev.type == "external_tool.requested" && ev.data["toolName"] == name, session;
               timeout=TIMEOUT, fail_on_error=true)

function assert_pending_external_tool_handleable(ctx; disconnect_original, was_active, handle_result)
    started = Channel{Any}(1)
    release = Channel{Any}(1)
    invocations = Threads.Atomic{Int}(0)
    blocking = pending_tool("resume_external_tool") do args
        Threads.atomic_add!(invocations, 1)
        isready(started) || put!(started, get(args, "value", ""))
        fetch(release)
    end
    with_server(ctx) do port
        observer = nothing
        suspended = attach(port)
        s1 = create_session(suspended; on_permission_request=approve_all, tools=[blocking],
                            working_directory=ctx.work_dir)
        sid = s1.session_id
        waiter = tool_requested(s1, "resume_external_tool")
        try
            send(s1, "Use resume_external_tool with value 'beta', then reply with the result.")
            tool_event = fetch(waiter)
            @test timedwait(() -> isready(started), TIMEOUT) == :ok
            @test fetch(started) == "beta"
            observer = observer_client(ctx)
            start!(observer)
            wait_for_condition(() -> in_use(observer, sid); timeout=TIMEOUT)
            if disconnect_original
                force_stop!(suspended)
                wait_for_condition(() -> !in_use(observer, sid); timeout=TIMEOUT)
            else
                safe_stop(observer)
                observer = nothing
            end
            resumed = attach(port)
            try
                thrower = pending_tool(_ -> error("Resumed-session handler should not be invoked"), "resume_external_tool")
                s2 = resume_session(resumed, sid; on_permission_request=approve_all, continue_pending_work=false,
                                    tools=disconnect_original ? [thrower] : nothing)
                resumes = resume_events(s2)
                @test length(resumes) == 1
                @test resumes[1].data["continuePendingWork"] == false
                @test resumes[1].data["sessionWasActive"] == was_active
                result = SessionRpc.Tools.handle_pending_tool_call(s2; request_id=tool_event.data["requestId"],
                                                                   result="EXTERNAL_RESUMED_BETA")
                @test result.success == handle_result
                @test invocations[] == 1
                if !handle_result
                    follow = send_and_wait(s2, "Reply with exactly: COLD_RESUMED_FOLLOWUP"; timeout=TIMEOUT)
                    @test occursin("COLD_RESUMED_FOLLOWUP", something(follow.data["content"], ""))
                end
                disconnect(s2)
            finally
                safe_stop(resumed)
            end
        finally
            close(waiter)
            isready(release) || put!(release, "ORIGINAL_SHOULD_NOT_WIN")
            safe_stop(suspended)
            observer === nothing || safe_stop(observer)
        end
    end
end

E2E.e2e_file("pending_work_resume") do ctx
    e2e_test(ctx, "should_continue_pending_permission_request_after_resume") do
        with_server(ctx) do port
            release = Channel{Any}(1)
            captured = Channel{Any}(1)
            hold(req, _) = (isready(captured) || put!(captured, req); fetch(release))
            suspended = attach(port)
            s1 = create_session(suspended; on_permission_request=hold, working_directory=ctx.work_dir,
                                tools=[pending_tool(a -> "ORIGINAL_SHOULD_NOT_RUN_" * string(get(a, "value", "")),
                                                    "resume_permission_tool")])
            sid = s1.session_id
            waiter = next_event_of_type(s1, "permission.requested"; timeout=TIMEOUT)
            try
                send(s1, "Use resume_permission_tool with value 'alpha', then reply with the result.")
                @test timedwait(() -> isready(captured), TIMEOUT) == :ok
                perm = fetch(waiter)
                @test perm.type == "permission.requested"
                force_stop_for_cold_resume(ctx, suspended, sid)
                resumed = attach(port)
                try
                    s2 = resume_session(resumed, sid; on_permission_request=(r, i) -> nothing, continue_pending_work=true,
                                        tools=[pending_tool(a -> "PERMISSION_RESUMED_" * uppercase(a["value"]),
                                                            "resume_permission_tool")])
                    assert_cold_pending_resume(s2)
                    result = SessionRpc.Permissions.handle_pending_permission_request(
                        s2; request_id=perm.data["requestId"], result=Dict("kind" => "approve-once"))
                    @test result.success
                    disconnect(s2)
                finally
                    safe_stop(resumed)
                end
            finally
                close(waiter)
                isready(release) || put!(release, nothing)
            end
        end
    end

    e2e_test(ctx, "should_continue_pending_external_tool_request_after_resume") do
        with_server(ctx) do port
            started = Channel{Any}(1)
            release = Channel{Any}(1)
            blocking = pending_tool("resume_external_tool") do args
                isready(started) || put!(started, args["value"])
                fetch(release)
            end
            suspended = attach(port)
            s1 = create_session(suspended; on_permission_request=approve_all, tools=[blocking],
                                working_directory=ctx.work_dir)
            sid = s1.session_id
            waiter = tool_requested(s1, "resume_external_tool")
            try
                send(s1, "Use resume_external_tool with value 'beta', then reply with the result.")
                tool_event = fetch(waiter)
                @test timedwait(() -> isready(started), TIMEOUT) == :ok
                @test fetch(started) == "beta"
                force_stop_for_cold_resume(ctx, suspended, sid)
                resumed = attach(port)
                try
                    s2 = resume_session(resumed, sid; on_permission_request=approve_all, continue_pending_work=true)
                    assert_cold_pending_resume(s2)
                    result = SessionRpc.Tools.handle_pending_tool_call(s2; request_id=tool_event.data["requestId"],
                                                                       result="EXTERNAL_RESUMED_BETA")
                    @test result.success
                    disconnect(s2)
                finally
                    safe_stop(resumed)
                end
            finally
                close(waiter)
                isready(release) || put!(release, "ORIGINAL_SHOULD_NOT_WIN")
            end
        end
    end

    e2e_test(ctx, "should_continue_parallel_pending_external_tool_requests_after_resume") do
        with_server(ctx) do port
            a_started, b_started = Channel{Any}(1), Channel{Any}(1)
            release_a, release_b = Channel{Any}(1), Channel{Any}(1)
            tool_a = pending_tool(a -> (isready(a_started) || put!(a_started, a["value"]); fetch(release_a)), "pending_lookup_a")
            tool_b = pending_tool(a -> (isready(b_started) || put!(b_started, a["value"]); fetch(release_b)), "pending_lookup_b")
            suspended = attach(port)
            s1 = create_session(suspended; on_permission_request=approve_all, tools=[tool_a, tool_b],
                                working_directory=ctx.work_dir)
            sid = s1.session_id
            wa = tool_requested(s1, "pending_lookup_a")
            wb = tool_requested(s1, "pending_lookup_b")
            try
                send(s1, "Call pending_lookup_a with value 'alpha' and pending_lookup_b with value 'beta', then reply with both results.")
                ea, eb = fetch(wa), fetch(wb)
                @test timedwait(() -> isready(a_started) && isready(b_started), TIMEOUT) == :ok
                @test fetch(a_started) == "alpha"
                @test fetch(b_started) == "beta"
                force_stop_for_cold_resume(ctx, suspended, sid)
                resumed = attach(port)
                try
                    s2 = resume_session(resumed, sid; on_permission_request=approve_all, continue_pending_work=true)
                    assert_cold_pending_resume(s2)
                    rb = SessionRpc.Tools.handle_pending_tool_call(s2; request_id=eb.data["requestId"], result="PARALLEL_B_BETA")
                    @test rb.success
                    ra = SessionRpc.Tools.handle_pending_tool_call(s2; request_id=ea.data["requestId"], result="PARALLEL_A_ALPHA")
                    @test ra.success
                    disconnect(s2)
                finally
                    safe_stop(resumed)
                end
            finally
                close(wa); close(wb)
                isready(release_a) || put!(release_a, "ORIGINAL_A_SHOULD_NOT_WIN")
                isready(release_b) || put!(release_b, "ORIGINAL_B_SHOULD_NOT_WIN")
            end
        end
    end

    e2e_test(ctx, "should_resume_successfully_when_no_pending_work_exists") do
        with_server(ctx) do port
            first_client = attach(port)
            sid = try
                s = create_session(first_client; on_permission_request=approve_all, working_directory=ctx.work_dir)
                answer = send_and_wait(s, "Reply with exactly: NO_PENDING_TURN_ONE")
                @test occursin("NO_PENDING_TURN_ONE", something(answer.data["content"], ""))
                disconnect(s)
                s.session_id
            finally
                safe_stop(first_client)
            end
            resumed = attach(port)
            try
                s2 = resume_session(resumed, sid; on_permission_request=approve_all, continue_pending_work=true)
                follow = send_and_wait(s2, "Reply with exactly: NO_PENDING_TURN_TWO")
                @test occursin("NO_PENDING_TURN_TWO", something(follow.data["content"], ""))
                disconnect(s2)
            finally
                safe_stop(resumed)
            end
        end
    end

    e2e_test(ctx, "should_keep_pending_external_tool_handleable_on_warm_resume_when_continuependingwork_is_false") do
        assert_pending_external_tool_handleable(ctx; disconnect_original=false, was_active=true, handle_result=true)
    end

    e2e_test(ctx, "should_keep_pending_external_tool_handleable_on_cold_resume_when_continuependingwork_is_false") do
        assert_pending_external_tool_handleable(ctx; disconnect_original=true, was_active=false, handle_result=false)
    end

    e2e_test(ctx, "should_report_continuependingwork_true_in_resume_event") do
        with_server(ctx) do port
            first_client = attach(port)
            sid = try
                s = create_session(first_client; on_permission_request=approve_all, working_directory=ctx.work_dir)
                answer = send_and_wait(s, "Reply with exactly: CONTINUE_PENDING_WORK_TRUE_TURN_ONE"; timeout=TIMEOUT)
                @test occursin("CONTINUE_PENDING_WORK_TRUE_TURN_ONE", something(answer.data["content"], ""))
                disconnect(s)
                s.session_id
            finally
                safe_stop(first_client)
            end
            resumed = attach(port)
            try
                s2 = resume_session(resumed, sid; on_permission_request=approve_all, continue_pending_work=true)
                resumes = resume_events(s2)
                @test length(resumes) == 1
                @test resumes[1].data["continuePendingWork"] == true
                @test resumes[1].data["sessionWasActive"] == false
                follow = send_and_wait(s2, "Reply with exactly: CONTINUE_PENDING_WORK_TRUE_TURN_TWO"; timeout=TIMEOUT)
                @test occursin("CONTINUE_PENDING_WORK_TRUE_TURN_TWO", something(follow.data["content"], ""))
                disconnect(s2)
            finally
                safe_stop(resumed)
            end
        end
    end
end
end
