# Port of upstream python/e2e/test_ask_user_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_ask_user
using Test, CopilotSDK, ..E2E

E2E.e2e_file("ask_user") do ctx
    e2e_test(ctx, "should_invoke_user_input_handler_when_model_uses_ask_user_tool") do
        requests, sids = Any[], String[]
        handler = (req, inv) -> begin
            push!(requests, req); push!(sids, inv.session_id)
            choices = get(req, "choices", Any[])
            Dict("answer" => isempty(choices) ? "freeform answer" : choices[1], "wasFreeform" => isempty(choices))
        end
        session = e2e_session(ctx; on_permission_request=approve_all, on_user_input_request=handler)
        send_and_wait(session, "Ask me to choose between 'Option A' and 'Option B' using the ask_user " *
                               "tool. Wait for my response before continuing.")
        @test !isempty(requests)
        @test all(==(session.session_id), sids)
        @test any(r -> !isempty(string(get(r, "question", ""))), requests)
    end

    e2e_test(ctx, "should_receive_choices_in_user_input_request") do
        requests = Any[]
        handler = (req, _) -> begin
            push!(requests, req)
            choices = get(req, "choices", Any[])
            Dict("answer" => isempty(choices) ? "default" : choices[1], "wasFreeform" => false)
        end
        session = e2e_session(ctx; on_permission_request=approve_all, on_user_input_request=handler)
        send_and_wait(session, "Use the ask_user tool to ask me to pick between exactly two options: " *
                               "'Red' and 'Blue'. These should be provided as choices. Wait for my answer.")
        @test !isempty(requests)
        @test any(r -> !isempty(get(r, "choices", Any[])), requests)
    end

    e2e_test(ctx, "should_handle_freeform_user_input_response") do
        requests = Any[]
        answer = "This is my custom freeform answer that was not in the choices"
        handler = (req, _) -> (push!(requests, req); Dict("answer" => answer, "wasFreeform" => true))
        session = e2e_session(ctx; on_permission_request=approve_all, on_user_input_request=handler)
        response = send_and_wait(session, "Ask me a question using ask_user and then include my answer in your " *
                                          "response. The question should be 'What is your favorite color?'")
        @test !isempty(requests)
        @test response !== nothing
    end
end
end
