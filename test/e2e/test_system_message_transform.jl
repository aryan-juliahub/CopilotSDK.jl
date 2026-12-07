# Port of upstream python/e2e/test_system_message_transform_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_system_message_transform
using Test, CopilotSDK, ..E2E

E2E.e2e_file("system_message_transform") do ctx
    e2e_test(ctx, "should_invoke_transform_callbacks_with_section_content") do
        identity_contents, tone_contents = String[], String[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            system_message=(; mode="customize",
                            sections=Dict("identity" => (; action=c -> (push!(identity_contents, c); c)),
                                          "tone" => (; action=c -> (push!(tone_contents, c); c)))))
        write_work_file(ctx, "test.txt", "Hello transform!")
        send_and_wait(session, "Read the contents of test.txt and tell me what it says")
        @test !isempty(identity_contents)
        @test !isempty(tone_contents)
        @test all(!isempty, identity_contents)
        @test all(!isempty, tone_contents)
        disconnect(session)
    end

    e2e_test(ctx, "should_apply_transform_modifications_to_section_content") do
        session = e2e_session(ctx; on_permission_request=approve_all,
            system_message=(; mode="customize",
                            sections=Dict("identity" => (; action=c -> c * "\nTRANSFORM_MARKER"))))
        write_work_file(ctx, "hello.txt", "Hello!")
        send_and_wait(session, "Read the contents of hello.txt")
        traffic = exchanges(ctx)
        @test occursin("TRANSFORM_MARKER", system_message(traffic[1]))
        disconnect(session)
    end

    e2e_test(ctx, "should_work_with_static_overrides_and_transforms_together") do
        identity_contents = String[]
        session = e2e_session(ctx; on_permission_request=approve_all,
            system_message=(; mode="customize",
                            sections=Dict("safety" => (; action="remove"),
                                          "identity" => (; action=c -> (push!(identity_contents, c); c)))))
        write_work_file(ctx, "combo.txt", "Combo test!")
        send_and_wait(session, "Read the contents of combo.txt and tell me what it says")
        @test !isempty(identity_contents)
        disconnect(session)
    end
end
end
