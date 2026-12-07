# Port of upstream python/e2e/test_external_tool_cancellation_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_external_tool_cancellation
using Test, CopilotSDK, ..E2E

E2E.e2e_file("external_tool_cancellation") do ctx
    e2e_test(ctx, "should_cancel_tool_handler_when_session_disconnects") do
        started = Base.Event()
        release = Channel{String}(1)
        cancelled = Ref(false)
        slow = Tool("slow_analysis", "A slow analysis tool that blocks until released",
                    Dict("type" => "object",
                         "properties" => Dict("value" => Dict("type" => "string", "description" => "Value to analyze")),
                         "required" => ["value"]),
                    function (inv)
                        notify(started)
                        try
                            timedwait(() -> isready(release), 120.0)
                            return ToolResult(take!(release))
                        catch err
                            err isa InterruptException && (cancelled[] = true)
                            rethrow()
                        end
                    end)
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[slow])
        send(session, "Use slow_analysis with value 'test_abort'. Wait for the result.")
        @test timedwait(() -> started.set, 60.0) == :ok
        disconnect(session)
        # SDK gap: disconnect does not cancel running tool handlers.
        @test_broken timedwait(() -> cancelled[], 5.0) == :ok
        put!(release, "RELEASED")
    end
end
end
