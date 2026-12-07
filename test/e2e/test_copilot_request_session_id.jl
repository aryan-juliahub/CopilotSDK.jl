# Port of upstream python/e2e/test_copilot_request_session_id_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_copilot_request_session_id
using Test, CopilotSDK, ..E2E
include(joinpath(@__DIR__, "copilot_request_helpers.jl"))

struct SessionIdHandler <: CopilotRequestHandler
    records::Vector{CopilotHttpRequest}
end

function CopilotSDK.send_request(h::SessionIdHandler, req::CopilotHttpRequest)
    push!(h.records, req)
    is_inference_url(req.url) && return build_inference_response(req)
    return build_non_inference_response(req.url; supported_endpoints=["/responses"])
end

function check_inference(records, session_id)
    inference = filter(r -> is_inference_url(r.url), records)
    @test !isempty(inference)
    for r in inference
        @test r.session_id == session_id
        @test !isempty(something(r.agent_id, ""))
        @test !isempty(something(r.interaction_type, ""))
    end
end

E2E.e2e_file("copilot_request_session_id") do ctx
    capi_session_id = Ref("")

    e2e_test(ctx, "threads_session_id_into_capi_session") do
        handler = SessionIdHandler(CopilotHttpRequest[])
        client = isolated_client(ctx, handler)
        start!(client)
        session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all)
        capi_session_id[] = session.session_id
        text = assistant_text(send_and_wait(session, "Say OK."))
        disconnect(session)
        check_inference(handler.records, session.session_id)
        @test occursin("OK from the synthetic", text)
    end

    e2e_test(ctx, "threads_session_id_into_byok_session") do
        handler = SessionIdHandler(CopilotHttpRequest[])
        client = isolated_client(ctx, handler)
        start!(client)
        session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all,
            model="claude-sonnet-5",
            inference=(; default_provider="byok",
                       providers=[(; name="byok", type="openai", wire_api="responses",
                                   base_url="https://byok.invalid/v1", api_key="byok-secret")],
                       models=[(; id="claude-sonnet-5", provider="byok", wire_model="claude-sonnet-5")]),
            github=(; capi=(; enabled=false)))
        text = assistant_text(send_and_wait(session, "Say OK."))
        disconnect(session)
        check_inference(handler.records, session.session_id)
        @test session.session_id != capi_session_id[]
        @test occursin("OK from the synthetic", text)
    end
end
end
