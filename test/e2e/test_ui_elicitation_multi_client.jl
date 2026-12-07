# Port of upstream python/e2e/test_ui_elicitation_multi_client_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_ui_elicitation_multi_client
using Test, CopilotSDK, ..E2E

const TOKEN = "py-tcp-shared-test-token"
ui_caps(session) = get(capabilities(session), "ui", Dict{String,Any}())
accept_all(req, inv) = Dict("action" => "accept", "content" => Dict())

function ui_elicitation_flag(ev)
    ui = get(ev.data, "ui", nothing)
    ui === nothing && return nothing
    return get(ui, "elicitation", nothing)
end

E2E.e2e_file("multi_client"; title="ui_elicitation_multi_client", client=false) do ctx
    client1 = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=TOKEN,
                                                       env=E2E.runtime_env(ctx), working_directory=ctx.work_dir),
                            github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
    start!(client1)
    disconnect(create_session(client1; working_directory=ctx.work_dir, on_permission_request=approve_all))
    port = runtime_port(client1)
    external() = start!(CopilotClient(; runtime=for_tcp("localhost", port; connection_token=TOKEN), request_timeout=120))
    client2 = external()
    try
        e2e_test(ctx, "client_receives_commands_changed_when_another_client_joins_with_commands") do
            session1 = create_session(client1; working_directory=ctx.work_dir, on_permission_request=approve_all)
            changed = next_event_of_type(session1, "commands.changed"; timeout=15)
            session2 = resume_session(client2, session1.session_id; on_permission_request=approve_all,
                                      commands=[CommandDefinition("deploy", _ -> nothing; description="Deploy the app")])
            ev = fetch(changed)
            commands = something(get(ev.data, "commands", nothing), Any[])
            @test any(c -> c["name"] == "deploy" && c["description"] == "Deploy the app", commands)
            disconnect(session2)
            disconnect(session1)
        end

        e2e_test(ctx, "capabilities_changed_when_second_client_joins_with_elicitation") do
            session1 = create_session(client1; working_directory=ctx.work_dir, on_permission_request=approve_all)
            @test get(ui_caps(session1), "elicitation", nothing) in (false, nothing)
            changed = next_event_of_type(session1, "capabilities.changed"; timeout=15)
            session2 = resume_session(client2, session1.session_id; on_permission_request=approve_all,
                                      on_elicitation_request=accept_all)
            @test ui_elicitation_flag(fetch(changed)) === true
            @test get(ui_caps(session1), "elicitation", nothing) === true
            disconnect(session2)
            disconnect(session1)
        end

        e2e_test(ctx, "capabilities_changed_when_elicitation_provider_disconnects") do
            session1 = create_session(client1; working_directory=ctx.work_dir, on_permission_request=approve_all)
            @test get(ui_caps(session1), "elicitation", nothing) in (false, nothing)
            enabled = next_event(ev -> ev.type == "capabilities.changed" && ui_elicitation_flag(ev) === true,
                                 session1; timeout=15)
            client3 = external()
            resume_session(client3, session1.session_id; on_permission_request=approve_all,
                           on_elicitation_request=accept_all)
            fetch(enabled)
            @test get(ui_caps(session1), "elicitation", nothing) === true
            disabled = next_event(ev -> ev.type == "capabilities.changed" && ui_elicitation_flag(ev) === false,
                                  session1; timeout=15)
            force_stop!(client3)
            fetch(disabled)
            @test get(ui_caps(session1), "elicitation", nothing) === false
            disconnect(session1)
        end
    finally
        stop!(client2)
        stop!(client1)
    end
end
end
