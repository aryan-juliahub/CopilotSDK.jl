function host_client(rt; kwargs...)
    client = CopilotClient(; streams=client_streams(rt), request_timeout=10, kwargs...)
    start!(client)
    return client
end

const _REVIEW = JsonDict("policySessionId" => "s1", "confirmationId" => "c1", "operationId" => "op",
                         "expiresAt" => "2026-01-01T00:00:00Z", "reviewFingerprint" => "fp",
                         "review" => JsonDict("resource" => "future-kind", "review" => JsonDict("name" => "x")))

struct TestCanvas <: CanvasHandler
    calls::Vector{Any}
end
CopilotSDK.on_canvas_open(h::TestCanvas, req) = (push!(h.calls, req);
    Rpc.CanvasProviderOpenResult(; url="https://canvas.example", title="Hi", status="ready"))
CopilotSDK.on_canvas_close(h::TestCanvas, req) = (push!(h.calls, req); nothing)
function CopilotSDK.on_canvas_action(h::TestCanvas, req)
    push!(h.calls, req)
    req.action_name == "render" && return ToolResult("chart"; binary_results=[ToolBinaryResult("aGk=", "image/png")])
    req.action_name == "fail" && throw(CanvasError("bad", "fail"))
    req.action_name == "crash" && error("boom")
    return Dict("echo" => req.input)
end
struct OpenOnlyCanvas <: CanvasHandler end
CopilotSDK.on_canvas_open(::OpenOnlyCanvas, req) = Dict("url" => "u")

struct RecordingHandler <: CopilotRequestHandler
    seen::Channel{Any}
end
function CopilotSDK.send_request(h::RecordingHandler, req::CopilotHttpRequest)
    put!(h.seen, req)
    occursin("explode", req.url) && error("upstream unreachable")
    return CopilotHttpResponse(201, ["data: 1\n", UInt8[0x00, 0xff]]; headers=Dict("x-a" => "1"), status_text="Created")
end

@testset "host providers" begin
    @testset "installation confirmation" begin
        rt = MockRuntime()
        seen = Channel{Any}(Inf)
        client = host_client(rt; installation_confirmation_handler=(req, ctx) -> (put!(seen, (req, ctx.cancelled())); "confirm"))
        r = request_client(rt, "installations.confirm", _REVIEW)
        @test r["result"] == Dict("confirmationId" => "c1", "reviewFingerprint" => "fp", "decision" => "confirm")
        req, cancelled = take_within(seen)
        @test req isa Rpc.InstallationConfirmationRequest && req.operation_id == "op" && cancelled === false
        @test request_client(rt, "installations.confirm", JsonDict("confirmationId" => "c1"))["error"]["code"] == -32602
        stop!(client)
        shutdown(rt)

        for (handler, code, msg) in ((nothing, -32603, "No installations client-global handler registered"),
                                     ((r, c) -> "maybe", -32603, "Invalid installation confirmation decision"),
                                     ((r, c) -> error("nope"), -32603, "nope"))
            rt = MockRuntime()
            client = host_client(rt; installation_confirmation_handler=handler)
            err = request_client(rt, "installations.confirm", _REVIEW)["error"]
            @test err["code"] == code && err["message"] == msg
            stop!(client)
            shutdown(rt)
        end
        rt = MockRuntime()
        client = host_client(rt; installation_confirmation_handler=(r, c) -> Rpc.InstallationDecision("decline"))
        @test request_client(rt, "installations.confirm", _REVIEW)["result"]["decision"] == "decline"
        stop!(client)
        shutdown(rt)
    end

    @testset "entra" begin
        provider = function (req, ctx)
            req.kind == "identity" && return Dict("kind" => "identity", "accountId" => "a", "tenantId" => "t")
            req.scopes == ["boom"] && error("secret-token-123 leaked")
            return Rpc.EntraTokenAcquireResultToken(; account_id=req.account_id, access_token="tok")
        end
        cfg = EntraAuthConfig(; client_id="app", mats_app_name="mats", token_provider=provider)
        @test !occursin("token_provider=#", repr(cfg))
        rt = MockRuntime()
        client = CopilotClient(; streams=client_streams(rt), entra=cfg)
        params = CopilotSDK._host_connect_params!(client, JsonDict())
        @test params == Dict("entra" => Dict("clientId" => "app", "matsAppName" => "mats"), "entraTokenProvider" => true)
        @test_throws ErrorException CopilotSDK._check_host_connect_result(client, JsonDict("protocolVersion" => 4))
        @test CopilotSDK._check_host_connect_result(client, JsonDict("entraTokenProvider" => true)) === nothing
        @test_throws ErrorException start!(client)
        shutdown(rt)
        rt = MockRuntime()
        rt.handlers["connect"] = p -> JsonDict("protocolVersion" => 4, "entraTokenProvider" => p["entraTokenProvider"])
        client = CopilotClient(; streams=client_streams(rt), entra=cfg)
        start!(client)
        @test next_call(rt, "connect")["params"]["entra"] == Dict("clientId" => "app", "matsAppName" => "mats")
        r = request_client(rt, "entraToken.getToken",
                           JsonDict("request" => JsonDict("kind" => "identity", "clientId" => "app", "reason" => "startup")))
        @test r["result"] == Dict("kind" => "identity", "accountId" => "a", "tenantId" => "t")
        token_req = JsonDict("kind" => "token", "clientId" => "app", "reason" => "renewal", "accountId" => "acc",
                             "scopes" => ["s"], "skipCachedAccessToken" => false)
        r = request_client(rt, "entraToken.getToken", JsonDict("request" => token_req))
        @test r["result"] == Dict("kind" => "token", "accountId" => "acc", "accessToken" => "tok")
        r = request_client(rt, "entraToken.getToken", JsonDict("request" => merge(token_req, JsonDict("scopes" => ["boom"]))))
        @test r["error"]["code"] == -32603 && !occursin("secret", r["error"]["message"])
        @test request_client(rt, "entraToken.getToken", JsonDict("request" => 1))["error"]["code"] == -32602
        stop!(client)
        shutdown(rt)

        rt = MockRuntime()
        client = host_client(rt; entra=(; client_id="app"))
        @test CopilotSDK._host_connect_params!(client, JsonDict()) == Dict("entra" => Dict("clientId" => "app"))
        @test request_client(rt, "entraToken.getToken", JsonDict())["error"]["code"] == -32601
        stop!(client)
        shutdown(rt)
    end

    @testset "canvases" begin
        rt = MockRuntime()
        client = host_client(rt)
        handler = TestCanvas(Any[])
        decl = CanvasDeclaration(; id="my-canvas", display_name="My Canvas", description="Does the thing")
        @test to_dict(decl) == Dict("id" => "my-canvas", "displayName" => "My Canvas", "description" => "Does the thing")
        action = Rpc.CanvasAction(; name="refresh", description="Refresh")
        decl2 = CanvasDeclaration(; id="c2", display_name="C", description="d", input_schema=Dict("type" => "object"),
                                  actions=[action])
        session = create_session(client; canvases=(; handler, definitions=[decl, decl2]))
        sent = next_call(rt, "session.create")["params"]["canvases"]
        @test sent["definitions"][2] == Dict("id" => "c2", "displayName" => "C", "description" => "d",
                                             "inputSchema" => Dict("type" => "object"), "actions" => [to_dict(action)])
        sid = session.session_id
        base = JsonDict("sessionId" => sid, "extensionId" => "ext", "canvasId" => "c", "instanceId" => "i")

        r = request_client(rt, "canvas.open", merge(base, JsonDict("input" => Dict("q" => 1))))
        @test r["result"] == Dict("url" => "https://canvas.example", "title" => "Hi", "status" => "ready")
        @test handler.calls[1] isa Rpc.CanvasOpenRequest2 && handler.calls[1].input == Dict("q" => 1)
        @test request_client(rt, "canvas.close", base)["result"] === nothing
        @test handler.calls[2] isa Rpc.CanvasCloseRequest2
        r = request_client(rt, "canvas.action.invoke", merge(base, JsonDict("actionName" => "refresh", "input" => Dict("v" => 1))))
        @test r["result"] == Dict("echo" => Dict("v" => 1))
        r = request_client(rt, "canvas.action.invoke", merge(base, JsonDict("actionName" => "render")))
        @test r["result"]["textResultForLlm"] == "chart" && r["result"]["binaryResultsForLlm"][1]["mimeType"] == "image/png"
        err = request_client(rt, "canvas.action.invoke", merge(base, JsonDict("actionName" => "fail")))["error"]
        @test err["code"] == -32603 && err["message"] == "fail" && err["data"] == Dict("code" => "bad", "message" => "fail")
        err = request_client(rt, "canvas.action.invoke", merge(base, JsonDict("actionName" => "crash")))["error"]
        @test err["data"]["code"] == "canvas_handler_error" && err["message"] == "boom"

        emit(rt, sid, "session.canvas.opened", JsonDict("instanceId" => "i1", "extensionId" => "ext", "canvasId" => "c"))
        emit(rt, sid, "session.canvas.opened", JsonDict("instanceId" => "i2", "extensionId" => "ext", "canvasId" => "c"))
        emit(rt, sid, "session.canvas.closed", JsonDict("instanceId" => "i1"))
        @test timedwait(() -> length(open_canvases(session)) == 1, 5.0) == :ok
        @test only(open_canvases(session)).instance_id == "i2"

        plain = create_session(client)
        err = request_client(rt, "canvas.open", merge(base, JsonDict("sessionId" => plain.session_id)))["error"]
        @test err["data"]["code"] == "canvas_handler_unset"
        other = create_session(client; canvases=(; handler=OpenOnlyCanvas()))
        b2 = merge(base, JsonDict("sessionId" => other.session_id))
        @test request_client(rt, "canvas.open", b2)["result"] == Dict("url" => "u")
        err = request_client(rt, "canvas.action.invoke", merge(b2, JsonDict("actionName" => "x")))["error"]
        @test err["data"]["code"] == "canvas_action_no_handler"
        nt = create_session(client; canvases=(; handler=(; open=req -> Dict("title" => req.canvas_id))))
        @test request_client(rt, "canvas.open", merge(base, JsonDict("sessionId" => nt.session_id)))["result"] == Dict("title" => "c")
        stop!(client)
        shutdown(rt)
    end

    @testset "github telemetry and list_models override" begin
        rt = MockRuntime()
        got = Channel{Any}(Inf)
        client = host_client(rt; on_github_telemetry=n -> put!(got, n), on_list_models=() -> [Dict("id" => "custom")])
        @test CopilotSDK._host_connect_params!(client, JsonDict())["enableGitHubTelemetryForwarding"] == true
        event = JsonDict("kind" => "k", "properties" => Dict(), "metrics" => Dict())
        notify_client(rt, "gitHubTelemetry.event", JsonDict("sessionId" => "s", "restricted" => false, "event" => event))
        n = take_within(got)
        @test n isa Rpc.GitHubTelemetryNotification && n.session_id == "s" && n.event.kind == "k"
        @test CopilotSDK._list_models_override(client) == [Dict("id" => "custom")]
        stop!(client)
        shutdown(rt)
        @test CopilotSDK._list_models_override(CopilotClient(; streams=client_streams(MockRuntime()))) === nothing
    end

    @testset "saved provider configuration" begin
        settings = JsonDict("name" => "discovered", "baseUrl" => "http://127.0.0.1:1234", "wireApi" => "responses",
                            "transport" => "http", "azure" => Dict("apiVersion" => "2025-01-01"),
                            "localModel" => Dict("device" => "gpu", "future" => [1, true]),
                            "modelProvider" => "azure_openai")
        for kind in ("openai", "azure", "anthropic", "winml", nothing)
            s = kind === nothing ? settings : merge(settings, JsonDict("type" => kind))
            provider = from_dict(Rpc.NamedProviderConfig,
                                 merge(s, JsonDict("apiKey" => "k", "bearerToken" => "t",
                                                   "headers" => Dict("Authorization" => "h"), "hasBearerTokenProvider" => true)))
            original = to_dict(provider)
            @test to_dict(to_saved_provider_configuration(provider)) == s
            @test to_dict(provider) == original
        end
        minimal = JsonDict("name" => "minimal", "baseUrl" => "http://127.0.0.1:1234")
        @test to_dict(to_saved_provider_configuration(from_dict(Rpc.NamedProviderConfig, minimal))) == minimal
    end

    @testset "copilot request handler" begin
        rt = MockRuntime()
        frames = Channel{Any}(Inf)
        rt.handlers["llmInference.setProvider"] = p -> JsonDict("success" => true)
        rt.handlers["llmInference.httpResponseStart"] = p -> (put!(frames, ("start", p)); JsonDict("accepted" => true))
        rt.handlers["llmInference.httpResponseChunk"] = p -> (put!(frames, ("chunk", p)); JsonDict("accepted" => true))
        seen = Channel{Any}(Inf)
        client = host_client(rt; request_handler=RecordingHandler(seen))
        @test next_call(rt, "llmInference.setProvider") isa AbstractDict

        start(id, url="https://api.example/v1/chat"; extra...) =
            request_client(rt, "llmInference.httpRequestStart",
                           merge(JsonDict("requestId" => id, "sessionId" => "s", "method" => "POST", "url" => url,
                                          "headers" => Dict("content-type" => ["application/json"]),
                                          "agentInvocationId" => "inv"), JsonDict(string(k) => v for (k, v) in extra)))
        chunk(id; kw...) = request_client(rt, "llmInference.httpRequestChunk",
                                          merge(JsonDict("requestId" => id, "data" => ""), JsonDict(string(k) => v for (k, v) in kw)))

        @test chunk("r1"; data="{\"a\":")["result"] == Dict()
        @test start("r1")["result"] == Dict()
        chunk("r1"; data="AQI=", binary=true)
        chunk("r1"; data="1}", :end => true)
        req = take_within(seen)
        @test req.body == vcat(Vector{UInt8}(codeunits("{\"a\":")), UInt8[1, 2], Vector{UInt8}(codeunits("1}")))
        @test req.method == "POST" && req.agent_invocation_id == "inv" && req.headers["content-type"] == ["application/json"]
        kind, p = take_within(frames)
        @test kind == "start" && p["status"] == 201 && p["statusText"] == "Created" && p["headers"] == Dict("x-a" => ["1"])
        kind, p = take_within(frames)
        @test p["data"] == "data: 1\n" && !haskey(p, "binary")
        kind, p = take_within(frames)
        @test p["data"] == "AP8=" && p["binary"] == true
        kind, p = take_within(frames)
        @test p["end"] == true && !haskey(p, "error")

        @test haskey(start("r1"), "error")
        @test chunk("r1"; data="late")["result"] == Dict()

        start("r2", "https://explode.example")
        chunk("r2"; :end => true)
        take_within(seen)
        kind, p = take_within(frames)
        @test kind == "start" && p["status"] == 502
        kind, p = take_within(frames)
        @test p["end"] == true && p["error"]["message"] == "upstream unreachable"

        start("r3")
        chunk("r3"; cancel=true, cancelReason="user")
        kind, p = take_within(frames)
        @test p["status"] == 499
        kind, p = take_within(frames)
        @test p["error"]["code"] == "cancelled"

        start("r4"; transport="websocket")
        chunk("r4"; :end => true)
        kind, p = take_within(frames)
        @test p["status"] == 501
        take_within(frames)
        stop!(client)
        shutdown(rt)

        rt = MockRuntime()
        rt.handlers["llmInference.setProvider"] = p -> JsonDict("success" => true)
        rt.handlers["llmInference.httpResponseStart"] = p -> (put!(frames, ("start", p)); JsonDict("accepted" => true))
        rt.handlers["llmInference.httpResponseChunk"] = p -> (put!(frames, ("chunk", p)); JsonDict("accepted" => true))
        client = host_client(rt; request_handler=req -> CopilotHttpResponse(200, "ok"))
        request_client(rt, "llmInference.httpRequestStart",
                       JsonDict("requestId" => "f", "method" => "GET", "url" => "u", "headers" => Dict()))
        request_client(rt, "llmInference.httpRequestChunk", JsonDict("requestId" => "f", "data" => "", "end" => true))
        @test take_within(frames)[2]["status"] == 200
        @test take_within(frames)[2]["data"] == "ok"
        @test take_within(frames)[2]["end"] == true
        stop!(client)
        shutdown(rt)
    end
end
