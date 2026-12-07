# Port of upstream python/e2e/test_abort_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_abort
using Test, CopilotSDK, ..E2E

function recovery(session, marker)
    waiter = next_event(ev -> ev.type == "assistant.message" &&
                              occursin(marker, lowercase(something(get(ev.data, "content", nothing), ""))),
                        session; timeout=60)
    send(session, "Say '$marker'.")
    return fetch(waiter)
end

E2E.e2e_file("abort") do ctx
    e2e_test(ctx, "should_abort_during_active_streaming") do
        session = e2e_session(ctx; on_permission_request=approve_all, streaming=true)
        events = SessionEvent[]
        unsubscribe = on(ev -> push!(events, ev), session)
        first_delta = next_event_of_type(session, "assistant.message_delta"; timeout=60)
        @async send(session, "Write a very long essay about the history of computing," *
                             " covering every decade from the 1940s to the 2020s in great detail.")
        delta = fetch(first_delta)
        @test !isempty(delta.data["deltaContent"])
        abort(session)
        @test "assistant.message_delta" in [e.type for e in events]
        message = recovery(session, "abort_recovery_ok")
        @test occursin("abort_recovery_ok", lowercase(message.data["content"]))
        unsubscribe()
    end

    e2e_test(ctx, "should_abort_during_active_tool_execution") do
        started = Channel{String}(1)
        release = Channel{String}(1)
        tool = define_tool("slow_analysis", "A slow analysis tool that blocks until released",
                           Dict("type" => "object",
                                "properties" => Dict("value" => Dict("type" => "string",
                                                                     "description" => "Value to analyze")),
                                "required" => ["value"])) do inv
            value = string(get(something(inv.arguments, Dict()), "value", ""))
            isready(started) || put!(started, value)
            timedwait(() -> isready(release), 60.0)
            ToolResult(isready(release) ? fetch(release) : "TIMEOUT")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[tool])
        try
            @async send(session, "Use slow_analysis with value 'test_abort'. Wait for the result.")
            @test timedwait(() -> isready(started), 60.0) == :ok
            @test take!(started) == "test_abort"
            abort(session)
            isready(release) || put!(release, "RELEASED_AFTER_ABORT")
            message = recovery(session, "tool_abort_recovery_ok")
            @test occursin("tool_abort_recovery_ok", lowercase(message.data["content"]))
        finally
            isready(release) || put!(release, "CLEANUP")
        end
    end
end
end
