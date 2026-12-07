# Port of upstream python/e2e/test_commands_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_commands
using Test, CopilotSDK, ..E2E

const TOKEN = "jl-tcp-shared-test-token"

E2E.e2e_file("commands") do ctx
    e2e_test(ctx, "client_receives_commands_changed_when_another_client_joins") do
        client1 = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=TOKEN,
                                                          env=E2E.runtime_env(ctx), working_directory=ctx.work_dir,
                                                          base_directory=ctx.home_dir),
                                github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
        client2 = nothing
        try
            start!(client1)
            client2 = CopilotClient(; runtime=for_tcp("localhost", runtime_port(client1); connection_token=TOKEN),
                                    request_timeout=120)
            start!(client2)
            session1 = e2e_session(ctx, client1; on_permission_request=approve_all)
            changed = next_event_of_type(session1, "commands.changed"; timeout=15.0)
            session2 = resume_session(client2, session1.session_id; on_permission_request=approve_all,
                                      commands=[CommandDefinition("deploy", _ -> nothing; description="Deploy the app")])
            ev = fetch(changed)
            commands = ev.data["commands"]
            @test commands !== nothing
            @test "deploy" in [c["name"] for c in commands]
            disconnect(session2)
            disconnect(session1)
        finally
            client2 === nothing || stop!(client2)
            stop!(client1)
        end
    end

    e2e_test(ctx, "session_with_commands_creates_successfully") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              commands=[CommandDefinition("deploy", _ -> nothing; description="Deploy the app"),
                                        CommandDefinition("rollback", _ -> nothing)])
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "session_with_commands_resumes_successfully") do
        session1 = e2e_session(ctx; on_permission_request=approve_all)
        sid = session1.session_id
        session2 = resume_session(ctx.client, sid; on_permission_request=approve_all,
                                  commands=[CommandDefinition("deploy", _ -> nothing; description="Deploy")])
        @test session2.session_id == sid
    end

    e2e_test(ctx, "session_with_no_commands_creates_successfully") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test session isa CopilotSession
    end
end
end
