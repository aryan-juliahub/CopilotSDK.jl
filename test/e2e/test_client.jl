# Port of upstream python/e2e/test_client_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_client
using Test, CopilotSDK, ..E2E

errmsg(f) = try
    f()
    nothing
catch err
    sprint(showerror, err)
end

# Serves the replayed /models catalog from /meta, where runtime 1.0.122 reads it.
function serve_meta_catalog(ctx)
    models = E2E.JSON.parse(E2E.http("GET", ctx.proxy.url * "/models"))
    E2E.http("POST", ctx.proxy.url * "/meta-response-config";
             body=Dict("statusCode" => 200, "body" => Dict("models" => models)))
end

E2E.e2e_file("client"; client=false) do ctx
    stdio(; kwargs...) = CopilotClient(; runtime=for_spawned_stdio(; path=ctx.cli_path, base_directory=ctx.home_dir,
                                                                    kwargs...),
                                         use_logged_in_user=false, request_timeout=60)
    proxied() = e2e_client(ctx; inprocess=false, start=false)

    e2e_test(ctx, "should_start_and_connect_to_server_using_stdio") do
        client = stdio()
        try
            start!(client)
            pong = ping(client, "test message")
            @test pong["message"] == "pong: test message"
            @test pong["timestamp"] !== nothing
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_start_and_connect_to_server_using_tcp") do
        client = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, base_directory=ctx.home_dir),
                               use_logged_in_user=false, request_timeout=60)
        try
            start!(client)
            pong = ping(client, "test message")
            @test pong["message"] == "pong: test message"
            @test pong["timestamp"] !== nothing
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_raise_exception_group_on_failed_cleanup") do
        client = stdio()
        try
            create_session(client; on_permission_request=approve_all)
            proc = client.transport.process
            @test proc !== nothing
            kill(proc)
            sleep(0.1)
            errors = stop!(client)
            if !isempty(errors)
                @test any(e -> occursin("disconnect", lowercase(sprint(showerror, e))) ||
                               e isa ConnectionClosedError, errors)
            end
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_force_stop_without_cleanup") do
        client = stdio()
        create_session(client; on_permission_request=approve_all)
        force_stop!(client)
        @test client.conn === nothing
    end

    e2e_test(ctx, "should_get_status_with_version_and_protocol_info") do
        client = stdio()
        try
            start!(client)
            status = get_status(client)
            @test status["version"] isa String
            @test status["protocolVersion"] isa Integer
            @test status["protocolVersion"] >= 1
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_get_auth_status") do
        client = stdio()
        try
            start!(client)
            auth = get_auth_status(client)
            @test auth["isAuthenticated"] isa Bool
            if auth["isAuthenticated"]
                @test haskey(auth, "authType")
                @test haskey(auth, "statusMessage")
            end
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_list_models_when_authenticated") do
        serve_meta_catalog(ctx)
        client = proxied()
        try
            E2E.e2e_start!(client)
            @test get_auth_status(client)["isAuthenticated"] === true
            models = list_models(client)
            @test models isa AbstractVector
            @test !isempty(models)
            model = first(models)
            @test haskey(model, "id")
            @test haskey(model, "name")
            @test haskey(model["capabilities"], "supports")
            @test haskey(model["capabilities"], "limits")
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_cache_models_list") do
        serve_meta_catalog(ctx)
        client = proxied()
        try
            E2E.e2e_start!(client)
            @test get_auth_status(client)["isAuthenticated"] === true
            models1 = list_models(client)
            @test !isempty(models1)
            models2 = list_models(client)
            @test models2 !== models1
            @test length(models2) == length(models1)
            @test models1[1]["id"] == models2[1]["id"]
            @test isempty(stop!(client))
            E2E.e2e_start!(client)
            @test get_auth_status(client)["isAuthenticated"] === true
            models3 = list_models(client)
            @test models3 !== models1
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_report_error_with_stderr_when_cli_fails_to_start") do
        client = stdio(; args=["--nonexistent-flag-for-testing"])
        try
            msg = errmsg(() -> start!(client))
            @test msg !== nothing
            msg = something(msg, "")
            @test occursin("stderr", msg)
            @test occursin("nonexistent", msg)
            msg2 = errmsg() do
                session = create_session(client; on_permission_request=approve_all)
                send(session, "test")
            end
            @test msg2 !== nothing
            msg2 = lowercase(something(msg2, ""))
            if occursin("cli process exited with code", msg2)
                @test split(msg2, "stderr:"; limit=2)[end] == split(lowercase(msg), "stderr:"; limit=2)[end]
            else
                @test occursin("invalid", msg2) || occursin("pipe", msg2) || occursin("closed", msg2) ||
                      occursin("not connected", msg2) || occursin("stderr", msg2)
            end
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_not_throw_when_disposing_session_after_stopping_client") do
        client = stdio()
        try
            start!(client)
            session = create_session(client; on_permission_request=approve_all)
            stop!(client)
            @test errmsg(() -> disconnect(session)) === nothing
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_create_session_without_permission_handler") do
        client = stdio()
        try
            start!(client)
            session = create_session(client)
            @test !isempty(session.session_id)
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "should_resume_session_without_permission_handler") do
        client = stdio()
        try
            start!(client)
            session = create_session(client)
            resumed = resume_session(client, session.session_id)
            @test resumed.session_id == session.session_id
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    custom(id, name) = [Dict("id" => id, "name" => name,
                             "capabilities" => Dict("supports" => Dict("vision" => false, "reasoningEffort" => false),
                                                    "limits" => Dict("max_context_window_tokens" => 128000)))]

    e2e_test(ctx, "list_models_with_custom_handler_calls_handler") do
        calls = Ref(0)
        client = CopilotClient(; runtime=for_spawned_stdio(; path=ctx.cli_path, base_directory=ctx.home_dir),
                               use_logged_in_user=false, request_timeout=60,
                               on_list_models=() -> (calls[] += 1; custom("my-custom-model", "My Custom Model")))
        try
            start!(client)
            models = list_models(client)
            @test calls[] == 1
            @test length(models) == 1
            @test models[1]["id"] == "my-custom-model"
            @test isempty(stop!(client))
        finally
            force_stop!(client)
        end
    end

    e2e_test(ctx, "list_models_with_custom_handler_works_without_start") do
        calls = Ref(0)
        client = CopilotClient(; runtime=for_spawned_stdio(; path=ctx.cli_path, base_directory=ctx.home_dir),
                               use_logged_in_user=false, request_timeout=60,
                               on_list_models=() -> (calls[] += 1; custom("no-start-model", "No Start Model")))
        try
            models = list_models(client)
            @test calls[] == 1
            @test length(models) == 1
            @test models[1]["id"] == "no-start-model"
            @test client.conn === nothing
        finally
            force_stop!(client)
        end
    end
end
end
