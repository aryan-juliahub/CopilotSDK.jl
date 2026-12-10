@testset "E2E against a real runtime" begin
    cli = get(ENV, "COPILOT_CLI_PATH", "")
    if isempty(cli)
        @info "Skipping E2E tests: set COPILOT_CLI_PATH to a Copilot runtime binary to run them"
        @test_skip "COPILOT_CLI_PATH not set"
    else
        token = get(ENV, "COPILOT_SDK_E2E_GITHUB_TOKEN", nothing)
        client = CopilotClient(; cli_path=cli, github_token=token, request_timeout=60)
        try
            start!(client)
            @test client.protocol_version == CopilotSDK.SDK_PROTOCOL_VERSION
            @test haskey(get_status(client), "version")

            secret = define_tool("get_secret_number", "Returns the secret number",
                                 Dict("type" => "object", "properties" => Dict())) do inv
                "1337"
            end
            session = create_session(client; tools=[secret], on_permission_request=approve_all,
                                     model=get(ENV, "COPILOT_SDK_E2E_MODEL", nothing))
            events = String[]
            on(ev -> push!(events, ev.type), session)
            reply = send_and_wait(session,
                                  "Call the get_secret_number tool and reply with only the number it returns.";
                                  timeout=180)
            @test reply !== nothing
            @test occursin("1337", reply.data["content"])
            @test "session.idle" in events
            disconnect(session)
        finally
            stop!(client)
        end
    end
end

@testset "real runtime over every transport" begin
    if get(ENV, "COPILOT_SDK_TEST_REAL_RUNTIME", "") != "1"
        @info "Skipping real-runtime transport tests: set COPILOT_SDK_TEST_REAL_RUNTIME=1 to download the pinned runtime and run them"
        @test_skip "COPILOT_SDK_TEST_REAL_RUNTIME not set"
    else
        bundle = download_runtime()
        wrapper = joinpath(bundle, CopilotSDK._wrapper_name())
        home = mktempdir()
        function smoke(client)
            try
                start!(client)
                @test client.protocol_version == CopilotSDK.SDK_PROTOCOL_VERSION
                @test ping(client, "smoke")["protocolVersion"] == CopilotSDK.SDK_PROTOCOL_VERSION
                @test get_status(client)["version"] == RUNTIME_VERSION
            finally
                @test isempty(stop!(client))
            end
        end
        smoke(CopilotClient(; runtime=for_spawned_stdio(; path=wrapper, base_directory=home), request_timeout=60))

        server = CopilotClient(; runtime=for_spawned_tcp(; path=wrapper, base_directory=home), request_timeout=60)
        try
            start!(server)
            port = runtime_port(server)
            smoke(CopilotClient(; runtime=for_tcp("127.0.0.1", port; connection_token=server.connection_token),
                                request_timeout=60))
            wrong = CopilotClient(; runtime=for_tcp("127.0.0.1", port; connection_token="wrong"), request_timeout=60)
            err = try
                start!(wrong)
            catch e
                e
            end
            @test err isa RpcError
            force_stop!(wrong)
        finally
            @test isempty(stop!(server))
        end

        withenv("COPILOT_CLI_PATH" => nothing) do
            smoke(CopilotClient(; runtime=for_inprocess(; base_directory=home), request_timeout=60))
        end
        withenv("COPILOT_CLI_PATH" => wrapper, "COPILOT_SDK_DEFAULT_CONNECTION" => nothing) do
            client = CopilotClient(; request_timeout=60)
            @test client.runtime isa InProcessRuntimeConnection
            smoke(client)
            @test client.runtime_source == :environment
        end
    end
end
