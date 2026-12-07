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
