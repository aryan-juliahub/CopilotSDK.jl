# Port of upstream python/e2e/test_mcp_oauth_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_mcp_oauth
using Test, CopilotSDK, JSON, ..E2E

const EXPECTED_TOKEN = "sdk-host-token"
const REFRESH_TOKEN = EXPECTED_TOKEN * "-refresh"
const UPSCOPE_TOKEN = EXPECTED_TOKEN * "-upscope"
const REAUTH_TOKEN = EXPECTED_TOKEN * "-reauth"
const CIMD_URL = "https://github.com/copilot/cli/client-metadata.json"

function start_oauth_server(; cimd_supported=false)
    script = joinpath(E2E.harness_root(), "harness", "test-mcp-oauth-server.mjs")
    out = Pipe()
    env = merge(Dict{String,String}(ENV), Dict("EXPECTED_TOKEN" => EXPECTED_TOKEN,
                                               "CIMD_SUPPORTED" => cimd_supported ? "true" : "false"))
    proc = run(pipeline(setenv(`node $script`, env); stdout=out, stderr=devnull); wait=false)
    close(out.in)
    line = Channel{String}(1)
    @async put!(line, eof(out) ? "" : readline(out))
    timedwait(() -> isready(line), 10.0) == :ok || (kill(proc); error("Timed out waiting for OAuth MCP server"))
    text = strip(take!(line))
    startswith(text, "Listening: ") || (kill(proc); error("Unexpected OAuth MCP server startup line: $text"))
    return String(text[length("Listening: ")+1:end]), proc
end

stop(proc) = (process_exited(proc) || kill(proc); timedwait(() -> process_exited(proc), 5.0))

requests(url) = JSON.parse(E2E.http("GET", url * "/__requests"))

function wait_for_status(session, name, expected="connected")
    last_status = Ref("<not listed>")
    wait_for_condition(; timeout=60.0, interval=0.2,
                       message="$name did not reach $expected; last status was $(last_status[])") do
        servers = SessionRpc.Mcp.list(session).servers
        i = findfirst(s -> s.name == name, servers)
        last_status[] = i === nothing ? "<not listed>" : string(servers[i].status)
        i !== nothing && servers[i].status == expected
    end
    return true
end

plain(x) = JSON.parse(JSON.json(x))

http_servers(name, url) = Dict(name => (; type="http", url=url * "/mcp", tools=["*"]))

function query_param(url, key)
    q = split(url, '?'; limit=2)[2]
    vals = String[]
    for kv in split(q, '&')
        k, v = split(kv, '='; limit=2)
        k == key && push!(vals, replace(v, "%3A" => ":", "%2F" => "/", "%3a" => ":", "%2f" => "/"))
    end
    return vals
end

E2E.e2e_file("mcp_oauth") do ctx
    e2e_test(ctx, "uses_cimd_url_instead_of_dynamic_registration") do
        url, proc = start_oauth_server(; cimd_supported=true)
        name = "oauth-cimd-mcp"
        try
            session = e2e_session(ctx; on_permission_request=approve_all,
                                  mcp=(; servers=http_servers(name, url), auth_client_id_metadata_url=CIMD_URL))
            @test wait_for_status(session, name, "needs-auth")
            result = SessionRpc.Mcp.Oauth.login(session; server_name=name)
            @test result.authorization_url !== nothing
            @test query_param(result.authorization_url, "client_id") == [CIMD_URL]
            @test !any(r -> get(r, "path", nothing) == "/register", requests(url))
        finally
            stop(proc)
        end
    end

    e2e_test(ctx, "should_satisfy_mcp_oauth_using_host_provided_token") do
        url, proc = start_oauth_server()
        name = "oauth-protected-mcp"
        observed = Ref{Any}(nothing)
        handler = (request, _) -> begin
            observed[] = plain(request)
            Dict("kind" => "token", "accessToken" => EXPECTED_TOKEN, "tokenType" => "Bearer", "expiresIn" => 3600)
        end
        try
            session = e2e_session(ctx; on_permission_request=approve_all,
                                  mcp=(; servers=http_servers(name, url), on_auth_request=handler))
            SessionRpc.Mcp.reload(session)
            @test wait_for_status(session, name)
            tools = SessionRpc.Mcp.list_tools(session; server_name=name)
            @test [t.name for t in tools.tools] == ["whoami"]
            disconnect(session)
            r = observed[]
            @test r !== nothing
            @test r["serverName"] == name
            @test r["serverUrl"] == url * "/mcp"
            @test r["reason"] == "initial"
            @test r["wwwAuthenticateParams"] == Dict("resourceMetadataUrl" => url * "/.well-known/oauth-protected-resource",
                                                     "scope" => "mcp.read", "error" => "invalid_token")
            @test JSON.parse(r["resourceMetadata"]) == Dict("resource" => url * "/mcp", "authorization_servers" => [url],
                                                            "scopes_supported" => ["mcp.read"],
                                                            "bearer_methods_supported" => ["header"])
            reqs = requests(url)
            @test any(q -> q["authorization"] === nothing, reqs)
            @test any(q -> q["authorization"] == "Bearer $EXPECTED_TOKEN", reqs)
        finally
            stop(proc)
        end
    end

    e2e_test(ctx, "should_request_replacement_tokens_across_mcp_oauth_lifecycle") do
        url, proc = start_oauth_server()
        name = "oauth-lifecycle-mcp"
        observed = Any[]
        refresh_count = Ref(0)
        param_checks = Bool[]
        handler = (request, _) -> begin
            r = plain(request)
            push!(observed, r)
            if r["reason"] == "refresh"
                refresh_count[] += 1
                push!(param_checks, r["wwwAuthenticateParams"] == Dict("error" => "invalid_token"))
                refresh_count[] > 1 && return Dict("kind" => "cancelled")
                return Dict("kind" => "token", "accessToken" => REFRESH_TOKEN)
            elseif r["reason"] == "upscope"
                push!(param_checks, r["wwwAuthenticateParams"] ==
                      Dict("resourceMetadataUrl" => url * "/.well-known/oauth-protected-resource",
                           "scope" => "mcp.read mcp.write", "error" => "insufficient_scope"))
                return Dict("kind" => "token", "accessToken" => UPSCOPE_TOKEN)
            elseif r["reason"] == "reauth"
                return Dict("kind" => "token", "accessToken" => REAUTH_TOKEN)
            end
            Dict("kind" => "token", "accessToken" => EXPECTED_TOKEN)
        end
        try
            session = e2e_session(ctx; on_permission_request=approve_all,
                                  mcp=(; servers=http_servers(name, url), on_auth_request=handler, enable_apps=true))
            SessionRpc.Mcp.reload(session)
            @test wait_for_status(session, name)
            refresh_count[] = 0
            for scenario in ("refresh", "upscope", "reauth")
                result = SessionRpc.Mcp.Apps.call_tool(session; origin_server_name=name, server_name=name,
                                                       tool_name="whoami", arguments=Dict("scenario" => scenario))
                @test plain(result["content"]) == [Dict("type" => "text", "text" => "oauth-test-user")]
            end
            disconnect(session)
            @test all(param_checks)
            @test [r["reason"] for r in observed if r["reason"] != "initial"] == ["refresh", "upscope", "refresh", "reauth"]
            reqs = requests(url)
            for token in (REFRESH_TOKEN, UPSCOPE_TOKEN, REAUTH_TOKEN)
                @test any(q -> q["authorization"] == "Bearer $token", reqs)
            end
        finally
            stop(proc)
        end
    end

    e2e_test(ctx, "should_cancel_pending_mcp_oauth_request") do
        url, proc = start_oauth_server()
        name = "oauth-cancelled-mcp"
        observed = Ref{Any}(nothing)
        handler = (request, _) -> (observed[] = plain(request); Dict("kind" => "cancelled"))
        try
            session = e2e_session(ctx; on_permission_request=approve_all,
                                  mcp=(; servers=http_servers(name, url), on_auth_request=handler))
            SessionRpc.Mcp.reload(session)
            @test wait_for_status(session, name, "needs-auth")
            wait_for_condition(() -> observed[] !== nothing; timeout=60.0, interval=0.2,
                               message="$name OAuth request did not reach the host callback")
            disconnect(session)
            @test observed[]["serverName"] == name
            @test observed[]["reason"] == "initial"
        finally
            stop(proc)
        end
    end
end
end
