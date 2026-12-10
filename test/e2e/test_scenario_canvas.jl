# Port of upstream python/e2e/test_scenario_canvas_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_scenario_canvas
using Test, CopilotSDK, ..E2E
import CopilotSDK: on_canvas_open, on_canvas_action, on_canvas_close
include("scenario_fake_cli.jl")

counter_canvas() = CanvasDeclaration(; id="counter", display_name="Counter", description="Scenario counter canvas",
                                     input_schema=Dict("type" => "object"),
                                     actions=[(; name="increment", description="Increment the counter",
                                               input_schema=Dict("type" => "object"))])

mutable struct ScenarioCanvasHandler <: CanvasHandler
    failing::Union{Nothing,String}
    structured::Bool
    open_calls::Vector{Any}
    action_calls::Vector{Any}
    close_calls::Vector{Any}
end
ScenarioCanvasHandler(failing=nothing; structured=true) = ScenarioCanvasHandler(failing, structured, [], [], [])

function fail_if_requested(h::ScenarioCanvasHandler, op)
    h.failing == op || return
    h.structured && throw(CanvasError("scenario_canvas_error", "$op failed"))
    error("$op failed unexpectedly")
end

function on_canvas_open(h::ScenarioCanvasHandler, req)
    push!(h.open_calls, req)
    fail_if_requested(h, "open")
    return Dict("status" => "ready", "title" => "Scenario Counter", "url" => "https://example.test/scenario-counter")
end
function on_canvas_action(h::ScenarioCanvasHandler, req)
    push!(h.action_calls, req)
    fail_if_requested(h, "action")
    return Dict("newValue" => 42)
end
function on_canvas_close(h::ScenarioCanvasHandler, req)
    push!(h.close_calls, req)
    fail_if_requested(h, "close")
    return nothing
end

calls(h, op) = op == "open" ? h.open_calls : op == "action" ? h.action_calls : h.close_calls

E2E.e2e_file("scenario_canvas"; client=false) do ctx
    for op in ("open", "action", "close")
        e2e_test(ctx, "should_preserve_structured_canvas_error_envelope[$op]") do
            client, capture = create_scenario_client(ctx, "canvas-error-$op")
            handler = ScenarioCanvasHandler(op)
            try
                session = create_session(client; session_id="scenario-session",
                                         canvases=(; definitions=[counter_canvas()], handler),
                                         permissions=(; on_request=approve_all))
                c = calls(handler, op)
                @test length(c) == 1
                @test c[1].session_id == "scenario-session"
                @test c[1].canvas_id == "counter"
                @test c[1].extension_id == "python-scenario-tests"
                @test c[1].instance_id == "scenario-$op"
                @test c[1].host.capabilities.canvases === true
                @test read_scenario_capture(capture)["callbackResponses"] == [Dict(
                    "jsonrpc" => "2.0", "id" => "canvas-callback",
                    "error" => Dict("code" => -32603, "message" => "$op failed",
                                    "data" => Dict("code" => "scenario_canvas_error", "message" => "$op failed")))]
                disconnect(session)
            finally
                stop!(client)
            end
        end
    end

    e2e_test(ctx, "should_wrap_unexpected_canvas_handler_error") do
        client, capture = create_scenario_client(ctx, "canvas-error-open")
        handler = ScenarioCanvasHandler("open"; structured=false)
        try
            session = create_session(client; session_id="scenario-session",
                                     canvases=(; definitions=[counter_canvas()], handler),
                                     permissions=(; on_request=approve_all))
            @test read_scenario_capture(capture)["callbackResponses"][1]["error"] ==
                  Dict("code" => -32603, "message" => "open failed unexpectedly",
                       "data" => Dict("code" => "canvas_handler_error", "message" => "open failed unexpectedly"))
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_reattach_canvas_and_route_all_callbacks_before_resume_completes") do
        client, capture = create_scenario_client(ctx, "canvas-resume")
        try
            first_session = create_session(client; session_id="scenario-session",
                                           canvases=(; definitions=[counter_canvas()], handler=ScenarioCanvasHandler()),
                                           permissions=(; on_request=approve_all))
            disconnect(first_session)
            handler = ScenarioCanvasHandler()
            resumed = resume_session(client, "scenario-session";
                                     canvases=(; definitions=[counter_canvas()], handler,
                                               open=[(; canvas_id="counter", extension_id="python-scenario-tests",
                                                       instance_id="reattached-counter", input=Dict("startValue" => 3),
                                                       status="ready")]),
                                     permissions=(; on_request=approve_all))
            @test length(handler.open_calls) == 1
            @test handler.open_calls[1].input == Dict("startValue" => 7)
            @test length(handler.action_calls) == 1
            @test handler.action_calls[1].action_name == "increment"
            @test handler.action_calls[1].input == Dict("amount" => 5)
            @test length(handler.close_calls) == 1
            @test handler.close_calls[1].instance_id == "scenario-close"
            @test read_scenario_capture(capture)["callbackResponses"] == [
                Dict("jsonrpc" => "2.0", "id" => "resume-open",
                     "result" => Dict("status" => "ready", "title" => "Scenario Counter",
                                      "url" => "https://example.test/scenario-counter")),
                Dict("jsonrpc" => "2.0", "id" => "resume-action", "result" => Dict("newValue" => 42)),
                Dict("jsonrpc" => "2.0", "id" => "resume-close", "result" => nothing)]
            open_req = first(r for r in read_scenario_capture(capture)["requests"] if r["method"] == "session.resume")
            @test open_req["params"]["canvases"]["open"][1]["instanceId"] == "reattached-counter"
            disconnect(resumed)
        finally
            stop!(client)
        end
    end
end
end
