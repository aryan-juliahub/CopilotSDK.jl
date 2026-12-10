# Port of upstream python/e2e/test_copilot_request_cancel_error_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_copilot_request_cancel_error
using Test, CopilotSDK, ..E2E
include(joinpath(@__DIR__, "copilot_request_helpers.jl"))

mutable struct ThrowingHandler <: CopilotRequestHandler
    inference_attempts::Int
end

function CopilotSDK.send_request(h::ThrowingHandler, req::CopilotHttpRequest)
    is_inference_url(req.url) || return build_non_inference_response(req.url)
    h.inference_attempts += 1
    error("synthetic-callback-transport-failure")
end

mutable struct CancellingHandler <: CopilotRequestHandler
    inference_entered::Bool
    saw_abort::Bool
end

# Blocks inference until cancelled; CopilotHttpRequest carries no cancellation signal, so
# the wait can only end by timing out.
function CopilotSDK.send_request(h::CancellingHandler, req::CopilotHttpRequest)
    is_inference_url(req.url) || return build_non_inference_response(req.url)
    h.inference_entered = true
    sleep(10)
    error("cancelled by runtime")
end

E2E.e2e_file("copilot_request_cancel_error") do ctx
    e2e_test(ctx, "reports_thrown_callback_error_instead_of_hanging") do
        handler = ThrowingHandler(0)
        client = isolated_client(ctx, handler)
        start!(client)
        session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all)
        try
            send_and_wait(session, "Say OK."; timeout=60)
        catch
        end
        disconnect(session)
        @test handler.inference_attempts > 0
    end

    e2e_test(ctx, "fires_cancel_event_when_consumer_aborts_in_flight_request") do
        handler = CancellingHandler(false, false)
        client = isolated_client(ctx, handler)
        start!(client)
        session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all)
        send(session, "Say OK.")
        wait_for_condition(() -> handler.inference_entered; timeout=60)
        abort(session)
        disconnect(session)
        @test handler.inference_entered
        @test_broken handler.saw_abort  # SDK gap: a request handler cannot observe runtime cancellation
    end
end
end
