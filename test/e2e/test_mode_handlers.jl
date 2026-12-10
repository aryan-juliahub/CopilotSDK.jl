# Port of upstream python/e2e/test_mode_handlers_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_mode_handlers
using Test, CopilotSDK, ..E2E

const MODE_HANDLER_TOKEN = "mode-handler-token"
const PLAN_SUMMARY = "Greeting file implementation plan"
const PLAN_PROMPT = "Create a brief implementation plan for adding a greeting.txt file, then request " *
                    "approval with exit_plan_mode."
const AUTO_MODE_PROMPT = "Explain that auto mode recovered from a rate limit in one short sentence."

function exit_plan_mode_flow(ctx)
    requests, invocation_ids = Any[], String[]
    session = e2e_session(ctx; github=(; token=MODE_HANDLER_TOKEN), on_permission_request=approve_all,
        interaction=(; on_exit_plan_mode_request=(req, inv) -> begin
            push!(requests, req)
            push!(invocation_ids, inv.session_id)
            Dict("approved" => true, "selectedAction" => "interactive",
                 "feedback" => "Approved by the Python E2E test")
        end))
    requested = next_event(ev -> ev.type == "exit_plan_mode.requested" &&
                                 ev.data["summary"] == PLAN_SUMMARY, session; timeout=30)
    completed = next_event(ev -> ev.type == "exit_plan_mode.completed" && ev.data["approved"] === true &&
                                 ev.data["selectedAction"] == "interactive", session; timeout=30)
    SessionRpc.Mode.set(session; mode="plan")
    response = send_and_wait(session, PLAN_PROMPT; timeout=30)
    @test response !== nothing
    @test length(requests) == 1
    req = requests[1]
    @test req["summary"] == PLAN_SUMMARY
    @test req["actions"] == ["autopilot", "interactive", "exit_only"]
    @test req["recommendedAction"] == "interactive"
    @test get(req, "planContent", nothing) !== nothing
    @test invocation_ids == [session.session_id]
    @test fetch(requested).data["summary"] == PLAN_SUMMARY
    @test fetch(completed).data["feedback"] == "Approved by the Python E2E test"
end

function auto_mode_switch_flow(ctx)
    requests, invocation_ids = Any[], String[]
    session = e2e_session(ctx; github=(; token=MODE_HANDLER_TOKEN), on_permission_request=approve_all,
        interaction=(; on_auto_mode_switch_request=(req, inv) -> begin
            push!(requests, req)
            push!(invocation_ids, inv.session_id)
            "yes"
        end))
    requested = next_event(ev -> ev.type == "auto_mode_switch.requested" &&
                                 ev.data["errorCode"] == "user_weekly_rate_limited" &&
                                 ev.data["retryAfterSeconds"] == 1, session; timeout=30)
    completed = next_event(ev -> ev.type == "auto_mode_switch.completed" && ev.data["response"] == "yes",
                           session; timeout=30)
    model_change = next_event(ev -> ev.type == "session.model_change" &&
                                    get(ev.data, "cause", nothing) == "rate_limit_auto_switch", session; timeout=30)
    idle = next_event(ev -> ev.type == "session.idle", session; timeout=30)
    @test !isempty(send(session, AUTO_MODE_PROMPT))
    @test fetch(requested).type == "auto_mode_switch.requested"
    @test fetch(completed).type == "auto_mode_switch.completed"
    @test fetch(model_change).type == "session.model_change"
    @test fetch(idle).type == "session.idle"
    @test length(requests) == 1
    @test requests[1]["errorCode"] == "user_weekly_rate_limited"
    @test requests[1]["retryAfterSeconds"] == 1
    @test invocation_ids == [session.session_id]
end

E2E.e2e_file("mode_handlers") do ctx
    E2E.set_copilot_user!(ctx.proxy, MODE_HANDLER_TOKEN,
                          Dict("login" => "mode-handler-user", "copilot_plan" => "individual_pro",
                               "endpoints" => Dict("api" => ctx.proxy.url,
                                                   "telemetry" => "https://localhost:1/telemetry"),
                               "analytics_tracking_id" => "mode-handler-tracking-id"))

    e2e_test(ctx, "should_invoke_exit_plan_mode_handler_when_model_uses_tool") do
        exit_plan_mode_flow(ctx)
    end

    e2e_test(ctx, "should_invoke_auto_mode_switch_handler_when_rate_limited") do
        auto_mode_switch_flow(ctx)
    end
end
end
