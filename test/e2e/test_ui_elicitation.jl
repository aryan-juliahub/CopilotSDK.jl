# Port of upstream python/e2e/test_ui_elicitation_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_ui_elicitation
using Test, CopilotSDK, ..E2E

ui_caps(session) = get(capabilities(session), "ui", Dict{String,Any}())
schema_props(req) = get(something(get(req, "requestedSchema", nothing), Dict()), "properties", Dict())
const NAME_SCHEMA = Dict("type" => "object", "properties" => Dict("name" => Dict("type" => "string")),
                         "required" => ["name"])

E2E.e2e_file("ui_elicitation") do ctx
    e2e_test(ctx, "elicitation_methods_throw_in_headless_mode") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test get(ui_caps(session), "elicitation", false) !== true
        not_supported(f) = try
            f(); false
        catch err
            occursin("not supported", sprint(showerror, err))
        end
        @test not_supported(() -> ui_confirm(session, "test"))
        @test not_supported(() -> ui_select(session, "test", ["a", "b"]))
        @test not_supported(() -> ui_input(session, "test"))
        @test not_supported(() -> ui_elicitation(session, "Enter name", NAME_SCHEMA))
    end

    e2e_test(ctx, "session_with_elicitation_handler_reports_capability") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              on_elicitation_request=(req, inv) -> Dict("action" => "accept", "content" => Dict()))
        @test get(ui_caps(session), "elicitation", nothing) === true
    end

    e2e_test(ctx, "session_without_elicitation_handler_reports_no_capability") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test get(ui_caps(session), "elicitation", nothing) in (false, nothing)
    end

    e2e_test(ctx, "sends_request_elicitation_when_handler_provided") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              on_elicitation_request=(req, inv) -> Dict("action" => "accept", "content" => Dict()))
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "session_without_elicitation_handler_creates_successfully") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "confirm_returns_true_when_handler_accepts") do
        seen = Any[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            on_elicitation_request=(req, inv) -> (push!(seen, req); Dict("action" => "accept", "content" => Dict("confirmed" => true))))
        @test get(ui_caps(session), "elicitation", nothing) === true
        @test ui_confirm(session, "Confirm?") === true
        @test seen[1]["message"] == "Confirm?"
        @test haskey(schema_props(seen[1]), "confirmed")
    end

    e2e_test(ctx, "confirm_returns_false_when_handler_declines") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              on_elicitation_request=(req, inv) -> Dict("action" => "decline"))
        @test ui_confirm(session, "Confirm?") === false
    end

    e2e_test(ctx, "select_returns_selected_option") do
        seen = Any[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            on_elicitation_request=(req, inv) -> (push!(seen, req); Dict("action" => "accept", "content" => Dict("selection" => "beta"))))
        @test ui_select(session, "Choose", ["alpha", "beta"]) == "beta"
        @test seen[1]["message"] == "Choose"
        @test haskey(schema_props(seen[1]), "selection")
    end

    e2e_test(ctx, "input_returns_freeform_value") do
        seen = Any[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            on_elicitation_request=(req, inv) -> (push!(seen, req); Dict("action" => "accept", "content" => Dict("value" => "typed value"))))
        result = ui_input(session, "Enter value"; title="Value", description="A value to test",
                          min_length=1, max_length=20, default="default")
        @test result == "typed value"
        @test seen[1]["message"] == "Enter value"
        @test haskey(schema_props(seen[1]), "value")
    end

    e2e_test(ctx, "elicitation_returns_all_action_shapes") do
        responses = Any[Dict("action" => "accept", "content" => Dict("name" => "Mona")),
                        Dict("action" => "decline"), Dict("action" => "cancel")]
        messages = String[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            on_elicitation_request=(req, inv) -> (push!(messages, req["message"]); popfirst!(responses)))
        accept = ui_elicitation(session, "Name?", NAME_SCHEMA)
        decline = ui_elicitation(session, "Name?", NAME_SCHEMA)
        cancel = ui_elicitation(session, "Name?", NAME_SCHEMA)
        @test accept.action == "accept"
        @test accept.content["name"] == "Mona"
        @test decline.action == "decline"
        @test cancel.action == "cancel"
        @test messages == ["Name?", "Name?", "Name?"]
    end
end
end
