# Port of upstream python/e2e/test_runtime_host_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_runtime_host
using Test, CopilotSDK, ..E2E

# Upstream gates these on COPILOT_RUNTIME_HOST_E2E=1 and drives them from a Node AHP client;
# the Julia SDK also has no AHP host (start_ahp_host / publish_session).
E2E.e2e_file("runtime_host"; client=false) do ctx
    for name in ("creates_application_session_and_preserves_callbacks",
                 "publishes_exact_resident_session_without_factory",
                 "resumes_after_runtime_restart_and_composes_tools")
        e2e_test(ctx, name) do
            @test_skip "SDK gap: no AHP host API; upstream needs COPILOT_RUNTIME_HOST_E2E=1 and the Node AHP driver"
        end
    end
end
end
