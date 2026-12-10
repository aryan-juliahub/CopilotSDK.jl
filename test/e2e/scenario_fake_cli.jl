# Clients backed by scenario_fake_cli.js; port of upstream python/e2e/_scenario_fake_cli.py (MIT).
using CopilotSDK, JSON

const SCENARIO_FAKE_CLI = joinpath(@__DIR__, "scenario_fake_cli.js")

function create_scenario_client(ctx, scenario)
    capture = joinpath(ctx.work_dir, "scenario-fake-$scenario.json")
    client = CopilotClient(; runtime=for_spawned_stdio(; path=SCENARIO_FAKE_CLI,
                                                         args=["--scenario", scenario, "--capture-file", capture],
                                                         working_directory=ctx.work_dir, env=E2E.runtime_env(ctx)),
                           github_token=E2E.DEFAULT_GITHUB_TOKEN, use_logged_in_user=false, request_timeout=30)
    return client, capture
end

read_scenario_capture(path) = JSON.parse(read(path, String))
capture_methods(path) = [r["method"] for r in read_scenario_capture(path)["requests"]]
