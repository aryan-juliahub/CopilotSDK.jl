# Port of upstream python/e2e/test_permissions_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_permissions
using Test, CopilotSDK, ..E2E

const APPROVE = Dict("kind" => "approve-once")
const REJECT = Dict("kind" => "reject")
const UNAVAILABLE = Dict("kind" => "user-not-available")

kind(req) = string(get(req, "kind", ""))

function failed_with(ev, needle; ci=false)
    ev.type == "tool.execution_complete" && get(ev.data, "success", true) === false || return false
    err = get(ev.data, "error", nothing)
    msg = err isa AbstractString ? err : err === nothing ? nothing : get(err, "message", nothing)
    msg === nothing && return false
    return ci ? occursin(lowercase(needle), lowercase(string(msg))) : occursin(needle, string(msg))
end

# The terminal event of a turn: `session.idle`, or `session.error` when the replay has no match.
function send_until_settled(session, prompt; timeout=60)
    done = next_event(ev -> ev.type in ("session.idle", "session.error"), session; timeout)
    send(session, prompt)
    return fetch(done)
end

# Runtime 1.0.122 words the user-not-available denial without the snapshot's trailing
# sandbox sentence, so the model turn after the denied tool call has no recording.
const DENIAL_DRIFT = "snapshot/runtime drift: denial text changed in runtime 1.0.122"

E2E.e2e_file("permissions") do ctx
    e2e_test(ctx, "should_invoke_permission_handler_for_write_operations") do
        requests, sids = Any[], String[]
        session = e2e_session(ctx; on_permission_request=(req, inv) -> (push!(requests, req); push!(sids, inv.session_id); APPROVE))
        write_work_file(ctx, "test.txt", "original content")
        send_and_wait(session, "Edit test.txt and replace 'original' with 'modified'")
        @test !isempty(requests)
        @test all(==(session.session_id), sids)
        @test any(r -> kind(r) == "write", requests)
    end

    e2e_test(ctx, "should_deny_permission_when_handler_returns_denied") do
        session = e2e_session(ctx; on_permission_request=(req, inv) -> REJECT)
        rejected = SessionEvent[]
        on(ev -> failed_with(ev, "user rejected"; ci=true) && push!(rejected, ev), session)
        original = "protected content"
        write_work_file(ctx, "protected.txt", original)
        send_and_wait(session, "Edit protected.txt and replace 'protected' with 'hacked'.")
        @test !isempty(rejected)
        @test read(joinpath(ctx.work_dir, "protected.txt"), String) == original
    end

    e2e_test(ctx, "should_deny_tool_operations_when_handler_explicitly_denies") do
        session = e2e_session(ctx; on_permission_request=(req, inv) -> UNAVAILABLE)
        denied = SessionEvent[]
        on(ev -> failed_with(ev, "Permission denied") && push!(denied, ev), session)
        last = send_until_settled(session, "Run 'node --version'")
        @test !isempty(denied)
        @test_broken last.type == "session.idle"  # DENIAL_DRIFT
    end

    e2e_test(ctx, "should_deny_tool_operations_when_handler_explicitly_denies_after_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        sid = s1.session_id
        send_and_wait(s1, "What is 1+1?")
        disconnect(s1)
        s2 = resume_session(ctx.client, sid; on_permission_request=(req, inv) -> UNAVAILABLE)
        denied = SessionEvent[]
        on(ev -> failed_with(ev, "Permission denied") && push!(denied, ev), s2)
        last = send_until_settled(s2, "Run 'node --version'")
        @test !isempty(denied)
        @test_broken last.type == "session.idle"  # DENIAL_DRIFT
    end

    e2e_test(ctx, "should_work_with_approve_all_permission_handler") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        message = send_and_wait(session, "What is 2+2?")
        @test occursin("4", message.data["content"])
    end

    e2e_test(ctx, "should_handle_async_permission_handler") do
        requests = Any[]
        handler = (req, inv) -> (push!(requests, req); fetch(Threads.@spawn APPROVE))
        session = e2e_session(ctx; on_permission_request=handler)
        send_and_wait(session, "Run 'echo test' and tell me what happens")
        @test !isempty(requests)
    end

    e2e_test(ctx, "should_resume_session_with_permission_handler") do
        requests = Any[]
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        sid = s1.session_id
        send_and_wait(s1, "What is 1+1?")
        disconnect(s1)
        s2 = resume_session(ctx.client, sid; on_permission_request=(req, inv) -> (push!(requests, req); APPROVE))
        send_and_wait(s2, "Run 'echo resumed' for me")
        @test !isempty(requests)
    end

    e2e_test(ctx, "should_handle_permission_handler_errors_gracefully") do
        received = Channel{Any}(1)
        handler = (req, inv) -> (isready(received) || put!(received, req); error("Handler error"))
        session = e2e_session(ctx; on_permission_request=handler)
        denied = next_event(ev -> failed_with(ev, "could not request permission"), session; timeout=60)
        settled = next_event(ev -> ev.type in ("session.idle", "session.error"), session; timeout=60)
        send(session, "Run 'echo test'. If you can't, say 'failed'.")
        @test timedwait(() -> isready(received), 30.0) == :ok
        @test kind(take!(received)) == "shell"
        @test fetch(denied).type == "tool.execution_complete"
        @test_broken fetch(settled).type == "session.idle"  # DENIAL_DRIFT

    end

    e2e_test(ctx, "should_receive_toolcallid_in_permission_requests") do
        received = Ref(false)
        handler = (req, inv) -> begin
            id = get(req, "toolCallId", nothing)
            id isa AbstractString && !isempty(id) && (received[] = true)
            APPROVE
        end
        session = e2e_session(ctx; on_permission_request=handler)
        send_and_wait(session, "Run 'echo test'")
        @test received[]
    end

    e2e_test(ctx, "should_wait_for_slow_permission_handler") do
        lifecycle = Tuple{String,Any}[]
        lk = ReentrantLock()
        add(phase, id) = @lock lk push!(lifecycle, (phase, id))
        entered = Channel{Any}(1)
        release = Base.Event()
        handler = (req, inv) -> begin
            id = get(req, "toolCallId", nothing)
            add("permission-start", id)
            isready(entered) || put!(entered, id)
            timedwait(() -> release.set, 30.0)
            add("permission-complete", id)
            APPROVE
        end
        session = e2e_session(ctx; on_permission_request=handler)
        on(session) do ev
            ev.type == "tool.execution_start" && add("tool-start", get(ev.data, "toolCallId", nothing))
            ev.type == "tool.execution_complete" && add("tool-complete", get(ev.data, "toolCallId", nothing))
        end
        task = Threads.@spawn send_and_wait(session, "Run 'echo slow_handler_test'"; timeout=60)
        try
            @test timedwait(() -> isready(entered), 30.0) == :ok
            target = take!(entered)
            @test !any(((p, id),) -> p == "tool-complete" && id == target, @lock(lk, copy(lifecycle)))
            notify(release)
            message = fetch(task)
            idx(phase) = something(findfirst(((p, id),) -> p == phase && id == target, lifecycle), -1)
            ps, pc, ts, tc = idx("permission-start"), idx("permission-complete"), idx("tool-start"), idx("tool-complete")
            @test ps >= 1 && pc >= 1 && ts >= 1 && tc >= 1
            @test pc < tc
            @test ts < tc
            @test occursin("slow_handler_test", string(something(get(message.data, "content", nothing), "")))
        finally
            notify(release)
        end
    end

    e2e_test(ctx, "should_deny_permission_with_noresult_kind") do
        called = Base.Event()
        session = e2e_session(ctx; on_permission_request=(req, inv) -> (notify(called); Dict("kind" => "no-result")))
        Threads.@spawn try
            send(session, "Run 'node --version'")
        catch
        end
        @test timedwait(() -> called.set, 30.0) == :ok
        abort(session)
    end

    e2e_test(ctx, "should_short_circuit_permission_handler_when_set_approve_all_enabled") do
        count = Threads.Atomic{Int}(0)
        session = e2e_session(ctx; on_permission_request=(req, inv) -> (Threads.atomic_add!(count, 1); APPROVE))
        try
            result = SessionRpc.Permissions.set_approve_all(session; enabled=true)
            @test result.success
            completed = next_event(ev -> ev.type == "tool.execution_complete" && get(ev.data, "success", false) === true,
                                   session; timeout=30)
            send_and_wait(session, "Run 'echo test' and tell me what happens"; timeout=60)
            fetch(completed)
            @test count[] == 0
        finally
            try
                SessionRpc.Permissions.set_approve_all(session; enabled=false)
            catch err
                @warn "Failed to disable approve_all during cleanup" exception = err
            end
        end
    end

    e2e_test(ctx, "should_handle_concurrent_permission_requests_from_parallel_tools") do
        count = Threads.Atomic{Int}(0)
        both = Base.Event()
        handler = (req, inv) -> begin
            Threads.atomic_add!(count, 1) + 1 >= 2 && notify(both)
            timedwait(() -> both.set, 30.0)
            APPROVE
        end
        first_called, second_called = Ref(false), Ref(false)
        params = Dict("type" => "object", "properties" => Dict())
        t1 = define_tool("first_permission_tool", "First concurrent permission test tool", params) do inv
            first_called[] = true
            ToolResult("first_permission_tool completed after permission approval"; result_type="rejected")
        end
        t2 = define_tool("second_permission_tool", "Second concurrent permission test tool", params) do inv
            second_called[] = true
            ToolResult("second_permission_tool completed after permission approval"; result_type="rejected")
        end
        session = e2e_session(ctx; on_permission_request=handler, tools=[t1, t2])
        completes = SessionEvent[]
        on(ev -> ev.type == "tool.execution_complete" && get(ev.data, "success", true) === false && push!(completes, ev), session)
        idle = next_event_of_type(session, "session.idle"; timeout=60)
        send(session, "Call both first_permission_tool and second_permission_tool in the same turn." *
                      " Do not call any other tools.")
        @test timedwait(() -> both.set, 30.0) == :ok
        fetch(idle)
        @test count[] == 2
        @test first_called[]
        @test second_called[]
        @test length(completes) >= 2
    end
end
end
