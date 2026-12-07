# Port of upstream python/e2e/test_connection_token.py (MIT, microsoft/copilot-sdk).
module E2E_connection_token
using Test, CopilotSDK, ..E2E

errmsg(f) = try
    f()
    nothing
catch err
    sprint(showerror, err)
end

function tcp_server(ctx, token)
    env = Dict("COPILOT_API_URL" => ctx.proxy.url, "COPILOT_HOME" => ctx.home_dir,
               "XDG_CONFIG_HOME" => ctx.home_dir, "XDG_STATE_HOME" => ctx.home_dir)
    client = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=token,
                                                      env=merge(Dict{String,String}(ENV), env),
                                                      working_directory=ctx.work_dir,
                                                      base_directory=ctx.home_dir),
                           use_logged_in_user=false, request_timeout=60)
    start!(client)
    return client
end

E2E.e2e_file("connection_token"; client=false) do ctx
    explicit = tcp_server(ctx, "right-token")
    auto = tcp_server(ctx, nothing)
    try
        e2e_test(ctx, "explicit_token_round_trips") do
            @test ping(explicit, "hi")["message"] == "pong: hi"
            session = create_session(explicit; on_permission_request=approve_all, working_directory=ctx.work_dir)
            disconnect(session)
        end

        e2e_test(ctx, "auto_generated_token_round_trips") do
            @test ping(auto, "hi")["message"] == "pong: hi"
        end

        for (name, token) in (("wrong_token_is_rejected", "wrong"), ("missing_token_is_rejected", nothing))
            e2e_test(ctx, name) do
                port = runtime_port(explicit)
                @test port !== nothing
                sibling = CopilotClient(; runtime=for_tcp("localhost", port; connection_token=token),
                                        request_timeout=30)
                try
                    msg = errmsg(() -> start!(sibling))
                    @test msg !== nothing && occursin("AUTHENTICATION_FAILED", msg)
                finally
                    force_stop!(sibling)
                end
            end
        end
    finally
        stop!(explicit)
        stop!(auto)
    end
end
end
