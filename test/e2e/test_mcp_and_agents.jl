# Port of upstream python/e2e/test_mcp_and_agents_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_mcp_and_agents
using Test, CopilotSDK, ..E2E

harness_dir() = joinpath(E2E.harness_root(), "harness")
test_mcp_server() = joinpath(harness_dir(), "test-mcp-server.mjs")

test_mcp_servers(names...) =
    Dict(name => (; command="node", args=[test_mcp_server()], tools=["*"], working_directory=harness_dir())
         for name in names)

function wait_for_mcp_server_status(session, name; expected="connected", timeout=60.0)
    deadline = time() + timeout
    last_status = "<not listed>"
    while time() < deadline
        servers = SessionRpc.Mcp.list(session).servers
        i = findfirst(s -> s.name == name, servers)
        if i !== nothing
            servers[i].status == expected && return true
            last_status = string(servers[i].status)
        end
        sleep(0.2)
    end
    error("$name did not reach $expected; last status was $last_status")
end

uuidlike(id) = occursin(r"^[a-f0-9-]+$", id)

E2E.e2e_file("mcp_and_agents") do ctx
    e2e_test(ctx, "should_accept_mcp_server_configuration_on_session_create") do
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=test_mcp_servers("test-server"))
        @test !isempty(session.session_id)
        @test wait_for_mcp_server_status(session, "test-server")
        message = send_and_wait(session, "What is 2+2?")
        @test occursin("4", message.data["content"])
    end

    e2e_test(ctx, "should_accept_mcp_server_configuration_without_args") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              mcp_servers=Dict("test-server" => (; command="git", tools=["*"])))
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "should_accept_mcp_server_configuration_on_session_resume") do
        session1 = e2e_session(ctx; on_permission_request=approve_all)
        sid = session1.session_id
        session2 = resume_session(ctx.client, sid; on_permission_request=approve_all,
                                  mcp_servers=test_mcp_servers("test-server"))
        @test session2.session_id == sid
        @test wait_for_mcp_server_status(session2, "test-server")
    end

    e2e_test(ctx, "should_pass_literal_env_values_to_mcp_server_subprocess") do
        servers = Dict("env-echo" => (; command="node", args=[test_mcp_server()], tools=["*"],
                                       env=Dict("TEST_SECRET" => "hunter2"), working_directory=harness_dir()))
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=servers)
        @test wait_for_mcp_server_status(session, "env-echo")
        message = send_and_wait(session, "Use the env-echo/get_env tool to read the TEST_SECRET " *
                                         "environment variable. Reply with just the value, nothing else.")
        @test occursin("hunter2", message.data["content"])
    end

    e2e_test(ctx, "should_accept_custom_agent_configuration_on_session_create") do
        agents = [(; name="test-agent", display_name="Test Agent", description="A test agent for SDK testing",
                   prompt="You are a helpful test agent.", infer=true)]
        session = e2e_session(ctx; on_permission_request=approve_all, custom_agents=agents)
        message = send_and_wait(session, "What is 5+5?")
        @test occursin("10", message.data["content"])
    end

    e2e_test(ctx, "should_accept_custom_agent_configuration_on_session_resume") do
        session1 = e2e_session(ctx; on_permission_request=approve_all)
        sid = session1.session_id
        send_and_wait(session1, "What is 1+1?")
        disconnect(session1)
        agents = [(; name="resume-agent", display_name="Resume Agent", description="An agent added on resume",
                   prompt="You are a resume test agent.")]
        session2 = resume_session(ctx.client, sid; on_permission_request=approve_all, custom_agents=agents)
        @test session2.session_id == sid
        message = send_and_wait(session2, "What is 6+6?")
        @test occursin("12", message.data["content"])
    end

    e2e_test(ctx, "should_handle_multiple_mcp_servers") do
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=test_mcp_servers("server1", "server2"))
        @test wait_for_mcp_server_status(session, "server1")
        @test wait_for_mcp_server_status(session, "server2")
        @test uuidlike(session.session_id)
    end

    e2e_test(ctx, "should_accept_both_mcp_servers_and_custom_agents") do
        agents = [(; name="combined-agent", display_name="Combined Agent",
                   description="An agent using shared MCP servers", prompt="You are a combined test agent.")]
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=test_mcp_servers("shared-server"),
                              custom_agents=agents)
        @test wait_for_mcp_server_status(session, "shared-server")
    end

    e2e_test(ctx, "should_handle_custom_agent_with_tools_configuration") do
        agents = [(; name="tool-agent", display_name="Tool Agent", description="An agent with specific tools",
                   prompt="You are an agent with specific tools.", tools=["bash", "edit"], infer=true)]
        session = e2e_session(ctx; on_permission_request=approve_all, custom_agents=agents)
        @test uuidlike(session.session_id)
    end

    e2e_test(ctx, "should_handle_custom_agent_with_mcp_servers") do
        agents = [(; name="mcp-agent", display_name="MCP Agent", description="An agent with its own MCP servers",
                   prompt="You are an agent with MCP servers.", mcp_servers=test_mcp_servers("agent-server"))]
        session = e2e_session(ctx; on_permission_request=approve_all, custom_agents=agents)
        @test uuidlike(session.session_id)
    end

    e2e_test(ctx, "should_handle_multiple_custom_agents") do
        agents = [(; name="agent1", display_name="Agent One", description="First agent", prompt="You are agent one."),
                  (; name="agent2", display_name="Agent Two", description="Second agent", prompt="You are agent two.",
                   infer=false)]
        session = e2e_session(ctx; on_permission_request=approve_all, custom_agents=agents)
        @test uuidlike(session.session_id)
    end
end
end
