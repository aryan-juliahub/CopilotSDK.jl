# Port of upstream python/e2e/test_system_message_sections_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_system_message_sections
using Test, CopilotSDK, ..E2E

const BOTANICA = "You are a helpful gardening assistant called Botanica." *
                 " You only answer questions about plants and gardening."

function check_section(ctx, section)
    session = e2e_session(ctx; on_permission_request=approve_all,
                          system_message=(; mode="customize",
                                          sections=Dict(section => (; action="replace", content=BOTANICA))))
    response = send_and_wait(session, "Who are you?")
    @test response !== nothing
    content = lowercase(response.data["content"])
    @test occursin("botanica", content) || occursin("garden", content) || occursin("plant", content)
    disconnect(session)
end

E2E.e2e_file("system_message_sections") do ctx
    e2e_test(() -> check_section(ctx, "identity"), ctx, "should_use_replaced_identity_section_in_response")
    e2e_test(() -> check_section(ctx, "preamble"), ctx, "should_use_replaced_preamble_section_in_response")
end
end
