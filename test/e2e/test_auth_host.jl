# Port of upstream python/e2e/test_auth_host_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_auth_host
using Test, CopilotSDK, ..E2E

E2E.e2e_file("auth_host"; client=false) do ctx
    for (copilot_host, gh_host, expected) in (("tenant.ghe.example", "fallback.ghe.example", "https://tenant.ghe.example"),
                                              ("", "fallback.ghe.example", "https://fallback.ghe.example"),
                                              ("", "", "https://github.com"))
        e2e_test(ctx, "should_report_selected_github_auth_host[$copilot_host-$gh_host-$expected]") do
            client = e2e_client(ctx; inprocess=false, env=Dict("COPILOT_GH_HOST" => copilot_host, "GH_HOST" => gh_host))
            try
                status = get_auth_status(client)
                @test status["isAuthenticated"] === true
                @test status["host"] == expected
            finally
                stop!(client)
            end
        end
    end
end
end
