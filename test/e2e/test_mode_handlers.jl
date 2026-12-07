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
    try
        SessionRpc.Mode.set(session; mode="plan")
        response = send_and_wait(session, PLAN_PROMPT; timeout=30)
        length(requests) == 1 || return false
        req = requests[1]
        done = fetch(completed)
        return response !== nothing && req["summary"] == PLAN_SUMMARY &&
               req["actions"] == ["autopilot", "interactive", "exit_only"] &&
               req["recommendedAction"] == "interactive" && get(req, "planContent", nothing) !== nothing &&
               invocation_ids == [session.session_id] && fetch(requested).data["summary"] == PLAN_SUMMARY &&
               done.data["feedback"] == "Approved by the Python E2E test"
    catch
        return false
    finally
        close(requested)
        close(completed)
    end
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
                                    ev.data["cause"] == "rate_limit_auto_switch", session; timeout=30)
    idle = next_event(ev -> ev.type == "session.idle", session; timeout=30)
    try
        isempty(send(session, AUTO_MODE_PROMPT)) && return false
        fetch(requested); fetch(completed); fetch(model_change); fetch(idle)
        return length(requests) == 1 && requests[1]["errorCode"] == "user_weekly_rate_limited" &&
               requests[1]["retryAfterSeconds"] == 1 && invocation_ids == [session.session_id]
    catch
        return false
    finally
        foreach(close, (requested, completed, model_change, idle))
    end
end

E2E.e2e_file("mode_handlers") do ctx
    E2E.set_copilot_user!(ctx.proxy, MODE_HANDLER_TOKEN,
                          Dict("login" => "mode-handler-user", "copilot_plan" => "individual_pro",
                               "endpoints" => Dict("api" => ctx.proxy.url,
                                                   "telemetry" => "https://localhost:1/telemetry"),
                               "analytics_tracking_id" => "mode-handler-tracking-id"))

    # Runtime 1.0.122 sends the plan-mode notice as a `developer` message the 1.0.99 snapshot lacks.
    e2e_test(ctx, "should_invoke_exit_plan_mode_handler_when_model_uses_tool") do
        @test_broken exit_plan_mode_flow(ctx)
    end

    # Runtime 1.0.122 defaults to a model the snapshot's 429 fixture doesn't target, and pinning
    # claude-sonnet-5 sends its model call to an endpoint the 1.0.99 replay proxy 404s.
    e2e_test(ctx, "should_invoke_auto_mode_switch_handler_when_rate_limited") do
        @test_broken auto_mode_switch_flow(ctx)
    end
end
end
