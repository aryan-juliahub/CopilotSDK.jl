# Port of upstream python/e2e/test_canvas_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_canvas
using Test, CopilotSDK, ..E2E

struct CounterCanvas <: CanvasHandler
    open_calls::Vector{Any}
    action_calls::Vector{Any}
    close_calls::Vector{Any}
end
CounterCanvas() = CounterCanvas(Any[], Any[], Any[])

CopilotSDK.on_canvas_open(h::CounterCanvas, req) =
    (push!(h.open_calls, req); Dict("url" => "https://example.test/counter", "title" => "Counter Canvas", "status" => "ready"))
CopilotSDK.on_canvas_close(h::CounterCanvas, req) = (push!(h.close_calls, req); nothing)
CopilotSDK.on_canvas_action(h::CounterCanvas, req) = (push!(h.action_calls, req); Dict("newValue" => 42))

counter_canvas() = CanvasDeclaration(; id="counter", display_name="Counter",
    description="A simple counter canvas for e2e testing",
    input_schema=Dict("type" => "object", "properties" => Dict("startValue" => Dict("type" => "number"))),
    actions=[(; name="increment", description="Increment the counter",
               input_schema=Dict("type" => "object", "properties" => Dict("amount" => Dict("type" => "number"))))])

function counter_session(ctx)
    handler = CounterCanvas()
    session = e2e_session(ctx; on_permission_request=approve_all,
                          canvases=(; definitions=[counter_canvas()], handler))
    return handler, session
end

E2E.e2e_file("canvas") do ctx
    e2e_test(ctx, "should_list_canvases") do
        _, session = counter_session(ctx)
        result = SessionRpc.Canvas.list(session)
        @test length(result.canvases) == 1
        @test result.canvases[1].canvas_id == "counter"
        @test result.canvases[1].display_name == "Counter"
        @test result.canvases[1].description == "A simple counter canvas for e2e testing"
    end

    e2e_test(ctx, "should_round_trip_canvas_open") do
        handler, session = counter_session(ctx)
        result = SessionRpc.Canvas.open(session; canvas_id="counter", instance_id="counter-1",
                                        input=Dict("startValue" => 10))
        @test result.url == "https://example.test/counter"
        @test result.title == "Counter Canvas"
        @test result.status == "ready"
        @test length(handler.open_calls) == 1
        @test handler.open_calls[1].canvas_id == "counter"
        @test handler.open_calls[1].instance_id == "counter-1"
        @test handler.open_calls[1].input == Dict("startValue" => 10)
        open_list = SessionRpc.Canvas.list_open(session)
        @test length(open_list.open_canvases) == 1
        @test open_list.open_canvases[1].instance_id == "counter-1"
    end

    e2e_test(ctx, "should_invoke_canvas_action") do
        handler, session = counter_session(ctx)
        SessionRpc.Canvas.open(session; canvas_id="counter", instance_id="counter-2", input=Dict{String,Any}())
        result = SessionRpc.Canvas.Action.invoke(session; action_name="increment", instance_id="counter-2",
                                                 input=Dict("amount" => 5))
        @test to_dict(result) == Dict("result" => Dict("newValue" => 42))
        @test length(handler.action_calls) == 1
        call = handler.action_calls[1]
        @test call.canvas_id == "counter"
        @test call.instance_id == "counter-2"
        @test call.action_name == "increment"
        @test call.input == Dict("amount" => 5)
    end

    e2e_test(ctx, "should_run_close_lifecycle") do
        handler, session = counter_session(ctx)
        SessionRpc.Canvas.open(session; canvas_id="counter", instance_id="counter-3", input=Dict{String,Any}())
        SessionRpc.Canvas.close(session; instance_id="counter-3")
        @test length(handler.close_calls) == 1
        @test handler.close_calls[1].canvas_id == "counter"
        @test handler.close_calls[1].instance_id == "counter-3"
        @test isempty(SessionRpc.Canvas.list_open(session).open_canvases)
    end
end
end
