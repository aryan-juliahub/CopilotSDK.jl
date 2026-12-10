# Port of upstream python/e2e/test_client_options_e2e.py (MIT, microsoft/copilot-sdk).
# The fake-CLI tests follow upstream's protocol-v4 (grouped options) version of the file.
module E2E_client_options
using Test, CopilotSDK, Sockets, ..E2E
using CopilotSDK: JSON

const FAKE_CLI = joinpath(@__DIR__, "fixtures", "fake_stdio_cli.js")

errmsg(f) = try
    f()
    nothing
catch err
    sprint(showerror, err)
end

function options(ctx; tcp=false, port=0, cli_path=ctx.cli_path, cli_args=String[], working_directory=ctx.work_dir,
                 env=E2E.runtime_env(ctx), base_directory=nothing, session_idle_timeout=nothing,
                 github_token=DEFAULT_GITHUB_TOKEN, kwargs...)
    process = (; path=cli_path, args=cli_args, working_directory, env, base_directory, session_idle_timeout)
    runtime = tcp ? for_spawned_tcp(; port, process...) : for_spawned_stdio(; process...)
    return CopilotClient(; runtime, github_token, request_timeout=60, kwargs...)
end

function fake_client(ctx, name; kwargs...)
    capture = joinpath(ctx.work_dir, "$name-capture.json")
    client = options(ctx; cli_path=FAKE_CLI, cli_args=["--capture-file", capture], kwargs...)
    return client, capture
end

captured(capture, method) =
    only(r["params"] for r in JSON.parse(read(capture, String))["requests"] if r["method"] == method)

function arg_value(args, name)
    i = findfirst(==(name), args)
    return i === nothing || i == length(args) ? nothing : args[i+1]
end

free_port() = (s = listen(IPv4(127, 0, 0, 1), 0); p = Int(getsockname(s)[2]); close(s); p)

E2E.e2e_file("client_options"; client=false) do ctx
    e2e_test(ctx, "should_listen_on_configured_tcp_port") do
        port = free_port()
        client = options(ctx; tcp=true, port)
        try
            E2E.e2e_start!(client)
            @test runtime_port(client) == port
            @test occursin("pong", ServerRpc.ping(client; message="fixed-port").message)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_use_client_cwd_for_default_workingdirectory") do
        client_cwd = joinpath(ctx.work_dir, "client-cwd")
        mkpath(client_cwd)
        write(joinpath(client_cwd, "marker.txt"), "I am in the client cwd")
        client = options(ctx; working_directory=client_cwd)
        try
            session = create_session(client; on_permission_request=approve_all)
            message = send_and_wait(session, "Read the file marker.txt and tell me what it says")
            @test occursin("client cwd", something(message.data["content"], ""))
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_fail_when_configured_tcp_port_is_in_use") do
        listener = listen(IPv4(127, 0, 0, 1), 0)
        port = Int(getsockname(listener)[2])
        client = options(ctx; tcp=true, port)
        try
            msg = errmsg(() -> start!(client))
            @test msg !== nothing && occursin("failed to bind TCP server at 127.0.0.1:$port:", msg)
        finally
            force_stop!(client)
            close(listener)
        end
    end

    for log_level in (nothing, "info", "debug")
        e2e_test(ctx, "should_propagate_process_options_to_spawned_cli[$(something(log_level, "None"))]") do
            telemetry_path = joinpath(ctx.work_dir, "telemetry.jsonl")
            home_from_env = joinpath(ctx.work_dir, "copilot-home-from-env")
            home_from_option = joinpath(ctx.work_dir, "copilot-home-from-option")
            env = merge(E2E.runtime_env(ctx), Dict("COPILOT_HOME" => home_from_env,
                                                     "COPILOT_RUNTIME_PROCESS_FILE_LOGGING" => "0"))
            client, capture = fake_client(ctx, "fake-cli"; base_directory=home_from_option, env,
                                          github_token="process-option-token", use_logged_in_user=false,
                                          session_idle_timeout=17, log_level,
                                          telemetry=(; otlp_endpoint="http://127.0.0.1:4318",
                                                     otlp_protocol="http/protobuf", file_path=telemetry_path,
                                                     exporter_type="file", source_name="python-sdk-e2e",
                                                     capture_content=true))
            try
                start!(client)
                cap = JSON.parse(read(capture, String))
                args, cenv = cap["args"], cap["env"]
                if log_level === nothing
                    @test !("--log-level" in args)
                else
                    @test arg_value(args, "--log-level") == log_level
                end
                @test "--stdio" in args
                @test arg_value(args, "--auth-token-env") == "COPILOT_SDK_AUTH_TOKEN"
                @test "--no-auto-login" in args
                @test arg_value(args, "--session-idle-timeout") == "17"
                @test realpath(cap["cwd"]) == realpath(ctx.work_dir)
                @test cenv["COPILOT_HOME"] == home_from_option
                @test cenv["COPILOT_SDK_AUTH_TOKEN"] == "process-option-token"
                @test cenv["COPILOT_RUNTIME_PROCESS_FILE_LOGGING"] == "1"
                @test cenv["COPILOT_OTEL_ENABLED"] == "true"
                @test cenv["OTEL_EXPORTER_OTLP_ENDPOINT"] == "http://127.0.0.1:4318"
                @test cenv["OTEL_EXPORTER_OTLP_PROTOCOL"] == "http/protobuf"
                @test cenv["COPILOT_OTEL_FILE_EXPORTER_PATH"] == telemetry_path
                @test cenv["COPILOT_OTEL_EXPORTER_TYPE"] == "file"
                @test cenv["COPILOT_OTEL_SOURCE_NAME"] == "python-sdk-e2e"
                @test cenv["OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT"] == "true"

                session = create_session(client; permissions=(; on_request=approve_all), enable_config_discovery=true,
                                         instructions=(; on_demand_discovery=true),
                                         events=(; include_sub_agent_streaming_events=false),
                                         agents=(; local_discovery_only=false))
                params = captured(capture, "session.create")
                @test params["enableConfigDiscovery"] === true
                @test params["instructions"]["onDemandDiscovery"] === true
                @test params["events"]["includeSubAgentStreamingEvents"] === false
                @test params["agents"]["localDiscoveryOnly"] === false
                sid = session.session_id
                disconnect(session)

                resumed = resume_session(client, sid; permissions=(; on_request=approve_all),
                                         agents=(; local_discovery_only=false))
                @test captured(capture, "session.resume")["agents"]["localDiscoveryOnly"] === false
                disconnect(resumed)
            finally
                isempty(stop!(client)) || force_stop!(client)
            end
        end
    end

    e2e_test(ctx, "should_register_and_invoke_extension_launch_provider") do
        # SDK gap: no extensions.launch_provider (registerExtensionLaunchProvider) client option.
        @test_broken false
    end

    e2e_test(ctx, "should_send_empty_mode_custom_agent_locality_defaults") do
        env = merge(E2E.runtime_env(ctx), Dict("COPILOT_RUNTIME_PROCESS_FILE_LOGGING" => "0"))
        client, capture = fake_client(ctx, "fake-cli-empty"; mode="empty", base_directory=ctx.work_dir, env,
                                      use_logged_in_user=false)
        try
            session = create_session(client; tools=(; available_tools=["builtin:ask_user"]),
                                     permissions=(; on_request=approve_all))
            sid = session.session_id
            disconnect(session)
            resumed = resume_session(client, sid; tools=(; available_tools=["builtin:ask_user"]),
                                     permissions=(; on_request=approve_all))
            cap = JSON.parse(read(capture, String))
            @test cap["env"]["COPILOT_RUNTIME_PROCESS_FILE_LOGGING"] == "0"
            @test captured(capture, "session.create")["agents"]["localDiscoveryOnly"] === true
            @test captured(capture, "session.resume")["agents"]["localDiscoveryOnly"] === true
            disconnect(resumed)
        finally
            isempty(stop!(client)) || force_stop!(client)
        end
    end

    e2e_test(ctx, "should_forward_advanced_session_options_in_create_wire_request") do
        output_directory = joinpath(ctx.work_dir, "large-output-create")
        client, capture = fake_client(ctx, "fake-cli-advanced-create"; use_logged_in_user=false)
        try
            start!(client)
            session = create_session(client;
                name="python named at create", client_name="advanced-create-client", model="claude-sonnet-5",
                cloud=(; repository=(; owner="github", name="copilot-sdk", branch="main")),
                inference=(; reasoning_effort="medium", reasoning_summary="detailed", context_tier="long_context",
                           enable_citations=true,
                           providers=[(; name="create-provider", type="openai", wire_api="responses",
                                       base_url="https://create-provider.example.test/v1",
                                       api_key="create-provider-key",
                                       headers=Dict("X-Create-Provider" => "yes"))],
                           models=[(; provider="create-provider", id="create-model", name="Create Model",
                                    model_id="claude-sonnet-5", wire_model="create-wire-model",
                                    max_context_window_tokens=12_000, max_prompt_tokens=10_000,
                                    max_output_tokens=2_000)]),
                hooks=(; enable_repository_hooks=true),
                github=(; capi=(; enable_web_socket_responses=false), token="session-create-token"),
                agents=(; definitions=[(; name="agent-one", display_name="Agent One",
                                        description="Handles agent-one tasks.", prompt="Be agent one.",
                                        tools=["view"], infer=true, skills=["create-skill"],
                                        model="claude-haiku-4.5")],
                        default=(; excluded_tools=["edit"]), selected="agent-one"),
                skills=(; directories=["skills-create"], disabled_skills=["disabled-create-skill"]),
                plugins=(; directories=["plugins-create"]),
                state=(; infinite_sessions=(; enabled=false, background_compaction_threshold=0.5,
                                            buffer_exhaustion_threshold=0.9),
                       memory=(; enabled=true)),
                tools=(; large_output=(; enabled=true, max_size_bytes=4096, output_directory)),
                canvases=(; request_renderer=true,
                          definitions=[(; id="advanced-create-canvas", display_name="Advanced Create Canvas",
                                        description="Covers create-time canvas options.")]),
                extensions=(; enabled=true, sdk_path="custom-extension-sdk",
                            identity=(; source="python-sdk-tests", name="advanced-create-extension")),
                permissions=(; on_request=approve_all),
                mcp=(; oauth_token_storage="persistent", enable_apps=true))
            p = captured(capture, "session.create")
            @test p["name"] == "python named at create"
            @test p["clientName"] == "advanced-create-client"
            @test p["model"] == "claude-sonnet-5"
            @test p["inference"]["reasoningEffort"] == "medium"
            @test p["inference"]["reasoningSummary"] == "detailed"
            @test p["inference"]["contextTier"] == "long_context"
            @test p["inference"]["enableCitations"] === true
            @test p["hooks"]["enableRepositoryHooks"] === true
            @test p["github"]["capi"]["enableWebSocketResponses"] === false
            @test p["mcp"]["oauthTokenStorage"] == "persistent"
            @test p["agents"]["selected"] == "agent-one"
            @test p["agents"]["default"]["excludedTools"][1] == "edit"
            @test p["agents"]["definitions"][1]["name"] == "agent-one"
            @test p["agents"]["definitions"][1]["skills"] == ["create-skill"]
            @test p["plugins"]["directories"][1] == "plugins-create"
            @test p["skills"]["disabledSkills"][1] == "disabled-create-skill"
            @test p["state"]["infiniteSessions"]["enabled"] === false
            @test p["tools"]["largeOutput"]["enabled"] === true
            @test p["tools"]["largeOutput"]["maxSizeBytes"] == 4096
            @test p["tools"]["largeOutput"]["outputDir"] == output_directory
            @test p["state"]["memory"]["enabled"] === true
            @test p["github"]["token"] == "session-create-token"
            @test p["cloud"]["repository"]["owner"] == "github"
            @test p["mcp"]["enableApps"] === true
            @test p["canvases"]["requestRenderer"] === true
            @test p["extensions"]["enabled"] === true
            @test p["extensions"]["sdkPath"] == "custom-extension-sdk"
            @test p["extensions"]["identity"]["name"] == "advanced-create-extension"
            @test p["canvases"]["definitions"][1]["id"] == "advanced-create-canvas"
            @test p["inference"]["providers"][1]["name"] == "create-provider"
            @test p["inference"]["providers"][1]["wireApi"] == "responses"
            @test p["inference"]["models"][1]["id"] == "create-model"
            @test p["inference"]["models"][1]["maxContextWindowTokens"] == 12_000
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_forward_singular_provider_options_in_create_wire_request") do
        client, capture = fake_client(ctx, "fake-cli-provider-create"; use_logged_in_user=false)
        try
            start!(client)
            session = create_session(client; model="claude-sonnet-5",
                inference=(; default_provider="byok",
                           providers=[(; name="byok", type="azure", wire_api="responses", transport="http",
                                       base_url="https://azure-provider.example.test/openai",
                                       api_key="provider-api-key", bearer_token="provider-bearer-token",
                                       azure=(; api_version="2024-02-15-preview"),
                                       headers=Dict("X-Provider-Wire" => "yes"))],
                           models=[(; id="claude-sonnet-5", provider="byok", model_id="claude-sonnet-5",
                                    wire_model="azure-deployment", max_prompt_tokens=8192,
                                    max_output_tokens=1024)]),
                github=(; capi=(; enabled=false)), permissions=(; on_request=approve_all))
            inf = captured(capture, "session.create")["inference"]
            provider, model = inf["providers"][1], inf["models"][1]
            @test provider["type"] == "azure"
            @test provider["wireApi"] == "responses"
            @test provider["transport"] == "http"
            @test provider["baseUrl"] == "https://azure-provider.example.test/openai"
            @test provider["apiKey"] == "provider-api-key"
            @test provider["bearerToken"] == "provider-bearer-token"
            @test provider["azure"]["apiVersion"] == "2024-02-15-preview"
            @test provider["headers"]["X-Provider-Wire"] == "yes"
            @test model["modelId"] == "claude-sonnet-5"
            @test model["wireModel"] == "azure-deployment"
            @test model["maxPromptTokens"] == 8192
            @test model["maxOutputTokens"] == 1024
            disconnect(session)
        finally
            stop!(client)
        end
    end

    e2e_test(ctx, "should_forward_advanced_session_options_in_resume_wire_request") do
        output_directory = joinpath(ctx.work_dir, "large-output-resume")
        client, capture = fake_client(ctx, "fake-cli-advanced-resume"; use_logged_in_user=false)
        try
            start!(client)
            session = resume_session(client, "advanced-resume-session";
                client_name="advanced-resume-client", model="claude-haiku-4.5", continue_pending_work=true,
                inference=(; reasoning_effort="low", reasoning_summary="none", context_tier="default"),
                hooks=(; enable_repository_hooks=true), plugins=(; directories=["plugins-resume"]),
                tools=(; large_output=(; enabled=false, max_size_bytes=2048, output_directory)),
                state=(; memory=(; enabled=false)),
                canvases=(; open=[(; canvas_id="resume-canvas", extension_id="python-sdk-tests/resume-extension",
                                   extension_name="Resume Extension", instance_id="resume-canvas-1",
                                   input=Dict("start" => 41), status="ready", title="Resume Canvas",
                                   url="https://example.com/resume-canvas")]),
                permissions=(; on_request=approve_all), mcp=(; oauth_token_storage="persistent"))
            p = captured(capture, "session.resume")
            @test p["sessionId"] == "advanced-resume-session"
            @test p["clientName"] == "advanced-resume-client"
            @test p["model"] == "claude-haiku-4.5"
            @test p["inference"]["reasoningEffort"] == "low"
            @test p["inference"]["reasoningSummary"] == "none"
            @test p["inference"]["contextTier"] == "default"
            @test p["continuePendingWork"] === true
            @test p["hooks"]["enableRepositoryHooks"] === true
            @test p["mcp"]["oauthTokenStorage"] == "persistent"
            @test p["plugins"]["directories"][1] == "plugins-resume"
            @test p["tools"]["largeOutput"]["enabled"] === false
            @test p["tools"]["largeOutput"]["maxSizeBytes"] == 2048
            @test p["tools"]["largeOutput"]["outputDir"] == output_directory
            @test p["state"]["memory"]["enabled"] === false
            @test !haskey(p, "remoteSession")
            oc = p["canvases"]["open"][1]
            @test oc["canvasId"] == "resume-canvas"
            @test oc["extensionId"] == "python-sdk-tests/resume-extension"
            @test oc["extensionName"] == "Resume Extension"
            @test oc["instanceId"] == "resume-canvas-1"
            @test oc["input"]["start"] == 41
            @test oc["status"] == "ready"
            @test oc["title"] == "Resume Canvas"
            @test oc["url"] == "https://example.com/resume-canvas"
            disconnect(session)
        finally
            stop!(client)
        end
    end
end
end
