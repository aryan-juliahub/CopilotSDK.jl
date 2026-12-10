# Port of upstream python/e2e/test_scenario_lifecycle_recovery_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_scenario_lifecycle_recovery
using Test, CopilotSDK, ..E2E
include("scenario_fake_cli.jl")

E2E.e2e_file("scenario_lifecycle_recovery"; client=false) do ctx
    e2e_test(ctx, "should_allow_retry_after_preacceptance_session_not_found") do
        client, capture = create_scenario_client(ctx, "resume-retry")
        try
            err = try
                resume_session(client, "scenario-session"; permissions=(; on_request=approve_all))
                nothing
            catch e
                e
            end
            @test err isa RpcError
            @test err.code == -32001
            @test occursin("Session not found before acceptance", err.message)
            @test err.data == Dict("recoverable" => true)

            session = resume_session(client, "scenario-session"; permissions=(; on_request=approve_all))
            @test session.session_id == "scenario-session"
            @test send(session, "Retry succeeded.") == "user-message"
            resumes = [r for r in read_scenario_capture(capture)["requests"] if r["method"] == "session.resume"]
            @test length(resumes) == 2
            @test all(r["params"]["sessionId"] == "scenario-session" for r in resumes)
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_retry_resume_on_replacement_client_after_recoverable_failure") do
        failed, _ = create_scenario_client(ctx, "resume-fail")
        err = try
            resume_session(failed, "scenario-session"; permissions=(; on_request=approve_all))
            nothing
        catch e
            e
        end
        @test err isa RpcError && err.data == Dict("recoverable" => true)
        stop!(failed)

        replacement, capture = create_scenario_client(ctx, "send")
        try
            session = resume_session(replacement, "scenario-session"; permissions=(; on_request=approve_all))
            @test send(session, "Replacement client recovered.") == "user-message"
            @test capture_methods(capture) == ["connect", "session.resume", "session.send"]
            disconnect(session)
        finally
            stop!(replacement)
        end
    end
end
end
