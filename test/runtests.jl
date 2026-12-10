using Test
using CopilotSDK
using CopilotSDK: write_frame, read_frame, parse_json, JsonDict, JsonRpcConnection, request

include("mock_runtime.jl")

function connected_client(; kwargs...)
    rt = MockRuntime(; kwargs...)
    client = CopilotClient(; streams=client_streams(rt), request_timeout=10)
    start!(client)
    return rt, client
end

@testset "CopilotSDK" begin

@testset "framing" begin
    @testset "round trip with multi-byte UTF-8" begin
        msg = JsonDict("jsonrpc" => "2.0", "method" => "x", "params" => JsonDict("text" => "héllo 🚀 ünïcödé"))
        io = IOBuffer()
        write_frame(io, msg)
        bytes = take!(io)
        body = String(bytes[findfirst(b"\r\n\r\n", bytes)[end]+1:end])
        header = String(bytes[1:findfirst(b"\r\n\r\n", bytes)[1]-1])
        @test header == "Content-Length: $(sizeof(body))"
        @test sizeof(body) > length(body)
        @test parse_json(read_frame(IOBuffer(bytes))) == msg
    end

    @testset "several frames, extra headers, clean EOF" begin
        io = IOBuffer()
        write_frame(io, JsonDict("a" => 1))
        write(io, "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length: 10\r\n\r\n{\"b\":\"ü\"}")
        write_frame(io, JsonDict("c" => [1, 2]))
        seekstart(io)
        @test parse_json(read_frame(io)) == JsonDict("a" => 1)
        @test parse_json(read_frame(io)) == JsonDict("b" => "ü")
        @test parse_json(read_frame(io)) == JsonDict("c" => [1, 2])
        @test read_frame(io) === nothing
    end

    @testset "partial reads byte by byte" begin
        io = IOBuffer()
        write_frame(io, JsonDict("emoji" => "🚀🚀", "n" => 1))
        write_frame(io, JsonDict("second" => true))
        bytes = take!(io)
        stream = Base.BufferStream()
        writer = @async begin
            for b in bytes
                write(stream, b)
                yield()
            end
            close(stream)
        end
        @test parse_json(read_frame(stream)) == JsonDict("emoji" => "🚀🚀", "n" => 1)
        @test parse_json(read_frame(stream)) == JsonDict("second" => true)
        @test read_frame(stream) === nothing
        wait(writer)
    end

    @testset "truncated body is an error" begin
        @test_throws EOFError read_frame(IOBuffer("Content-Length: 10\r\n\r\n{\"a\":"))
    end
end

@testset "request/response correlation" begin
    rt = MockRuntime()
    rt.handlers["slow"] = p -> (sleep(0.3); JsonDict("who" => "slow"))
    rt.handlers["fast"] = p -> JsonDict("who" => "fast", "echo" => p["x"])
    conn = CopilotSDK.start(JsonRpcConnection(client_streams(rt)...))
    slow = Threads.@spawn request(conn, "slow", JsonDict())
    results = [request(conn, "fast", JsonDict("x" => i)) for i in 1:5]
    @test [r["echo"] for r in results] == 1:5
    @test fetch(slow)["who"] == "slow"
    err = try
        request(conn, "nope", JsonDict())
    catch e
        e
    end
    @test err isa RpcError && err.code == -32601
    rt.handlers["never"] = p -> (sleep(5); nothing)
    @test_throws CopilotTimeoutError request(conn, "never", JsonDict(); timeout=0.2)
    shutdown(rt)
    @test_throws ConnectionClosedError begin
        sleep(0.1)
        request(conn, "fast", JsonDict("x" => 1))
    end
end

@testset "pending requests fail when the connection drops" begin
    rt = MockRuntime()
    rt.handlers["hang"] = p -> (sleep(10); nothing)
    conn = CopilotSDK.start(JsonRpcConnection(client_streams(rt)...))
    t = Threads.@spawn try
        request(conn, "hang", JsonDict())
    catch e
        e
    end
    sleep(0.2)
    close(rt.to_client)
    @test fetch(t) isa ConnectionClosedError
    shutdown(rt)
end

@testset "handshake" begin
    rt, client = connected_client()
    @test client.protocol_version == 4
    connect = next_call(rt, "connect")
    @test connect["params"]["supportedTaskKinds"] == ["agent", "client", "shell"]
    @test ping(client, "hi")["message"] == "hi"
    stop!(client)
    shutdown(rt)

    rt = MockRuntime()
    rt.handlers["connect"] = p -> throw(RpcError(-32601, "Unhandled method connect"))
    client = CopilotClient(; streams=client_streams(rt))
    start!(client)
    @test client.protocol_version == 4
    stop!(client)
    shutdown(rt)

    rt = MockRuntime(; protocol_version=99)
    client = CopilotClient(; streams=client_streams(rt))
    @test_throws ErrorException start!(client)
    shutdown(rt)
end

@testset "spawn command" begin
    client = CopilotClient(; cli_path="/opt/copilot", github_token="tok", log_level="debug", env=Dict("A" => "1"))
    cmd = CopilotSDK._runtime_command(client)
    @test cmd.exec == ["/opt/copilot", "--headless", "--no-auto-update", "--log-level", "debug",
                       "--auth-token-env", "COPILOT_SDK_AUTH_TOKEN", "--no-auto-login", "--stdio"]
    @test "COPILOT_SDK_AUTH_TOKEN=tok" in cmd.env
    @test "A=1" in cmd.env
    client = CopilotClient(; cli_path="/opt/copilot")
    @test !("--no-auto-login" in CopilotSDK._runtime_command(client).exec)
end

@testset "client RPCs" begin
    rt, client = connected_client()
    rt.handlers["status.get"] = p -> JsonDict("version" => "1.2.3", "protocolVersion" => 4)
    rt.handlers["models.list"] = p -> JsonDict("models" => [JsonDict("id" => "gpt-5")])
    rt.handlers["session.list"] = p -> JsonDict("sessions" => [JsonDict("sessionId" => "s1", "filter" => get(p, "filter", nothing))])
    rt.handlers["session.delete"] = p -> JsonDict("success" => p["sessionId"] == "s1", "error" => "missing")
    rt.handlers["custom.method"] = p -> JsonDict("got" => p["value"])
    @test get_status(client)["version"] == "1.2.3"
    @test list_models(client)[1]["id"] == "gpt-5"
    @test list_sessions(client; filter=Dict("cwd" => "/x"))[1]["filter"]["cwd"] == "/x"
    @test delete_session(client, "s1") === nothing
    @test_throws ErrorException delete_session(client, "s2")
    @test rpc(client, "custom.method", Dict("value" => 7))["got"] == 7
    stop!(client)
    shutdown(rt)
end

@testset "session create payload and events" begin
    rt, client = connected_client()
    tool = define_tool("add", "Add two numbers",
                       Dict("type" => "object", "properties" => Dict("a" => Dict("type" => "number")))) do inv
        string(inv.arguments["a"] + inv.arguments["b"])
    end
    early = SessionEvent[]
    session = create_session(client; model="gpt-5", tools=[tool], on_permission_request=approve_all,
                             streaming=true, system_message="be brief", excluded_tools=["bash"],
                             on_event=ev -> push!(early, ev), extra=Dict("tools" => Dict("search" => Dict("enabled" => false))))
    params = next_call(rt, "session.create")["params"]
    @test params["sessionId"] == session.session_id
    @test params["model"] == "gpt-5"
    @test params["permissions"] == Dict("request" => true)
    @test params["events"] == Dict("streaming" => true, "includeSubAgentStreamingEvents" => true)
    @test params["systemMessage"] == Dict("mode" => "append", "content" => "be brief")
    @test params["tools"]["excludedTools"] == ["bash"]
    @test params["tools"]["search"] == Dict("enabled" => false)
    def = only(params["tools"]["definitions"])
    @test def["name"] == "add" && def["hasHandler"] == true && def["parameters"]["type"] == "object"
    @test params["interaction"] == Dict("requestElicitation" => false, "requestExitPlanMode" => false,
                                        "requestAutoModeSwitch" => false)
    @test session.workspace_path == "/tmp/ws"

    got = Channel{SessionEvent}(Inf)
    typed = Channel{SessionEvent}(Inf)
    unsub = on(ev -> put!(got, ev), session)
    on(session, "assistant.message_delta") do ev
        put!(typed, ev)
    end
    emit(rt, session.session_id, "assistant.message_delta", JsonDict("deltaContent" => "Hi"); ephemeral=true)
    emit(rt, session.session_id, "session.idle")
    emit(rt, "other-session", "session.idle")
    ev = take_within(got)
    @test ev.type == "assistant.message_delta" && ev.ephemeral && ev.data["deltaContent"] == "Hi"
    @test take_within(typed).data["deltaContent"] == "Hi"
    @test take_within(got).type == "session.idle"
    unsub()
    emit(rt, session.session_id, "session.idle")
    sleep(0.2)
    @test !isready(got)
    @test length(early) >= 3

    disconnect(session)
    @test next_call(rt, "session.detach")["params"]["sessionId"] == session.session_id
    @test isempty(client.sessions)
    stop!(client)
    shutdown(rt)
end

@testset "notifications during a pending request" begin
    rt, client = connected_client()
    session = create_session(client)
    sid = session.session_id
    rt.handlers["session.slow"] = function (p)
        emit(rt, sid, "custom.progress", JsonDict("step" => 1))
        sleep(0.2)
        emit(rt, sid, "custom.progress", JsonDict("step" => 2))
        JsonDict("done" => true)
    end
    steps = Channel{Int}(Inf)
    on(ev -> put!(steps, ev.data["step"]), session, "custom.progress")
    @test rpc(session, "session.slow")["done"] == true
    @test take_within(steps) == 1
    @test take_within(steps) == 2
    stop!(client)
    shutdown(rt)
end

@testset "tool dispatch" begin
    rt, client = connected_client()
    calls = Channel{Any}(Inf)
    rt.handlers["session.tools.handlePendingToolCall"] = p -> (put!(calls, p); JsonDict("success" => true))
    invocations = Channel{ToolInvocation}(Inf)
    add = define_tool("add", "Add", nothing) do inv
        put!(invocations, inv)
        inv.arguments["a"] + inv.arguments["b"]
    end
    boom = define_tool("boom", "Fails", nothing, inv -> error("kaboom"))
    structured = define_tool("structured", "Structured", nothing,
                             inv -> ToolResult("partial"; result_type="failure", error="half"))
    session = create_session(client; tools=[add, boom, structured])
    sid = session.session_id

    emit(rt, sid, "external_tool.requested",
         JsonDict("requestId" => "r1", "toolName" => "add", "toolCallId" => "call-1",
                  "arguments" => JsonDict("a" => 2, "b" => 3)))
    p = take_within(calls)
    @test p["sessionId"] == sid && p["requestId"] == "r1" && p["result"] == "5"
    inv = take_within(invocations)
    @test inv.tool_call_id == "call-1" && inv.tool_name == "add" && inv.session_id == sid
    @test !haskey(p, "error")

    emit(rt, sid, "external_tool.requested",
         JsonDict("requestId" => "r2", "toolName" => "boom", "toolCallId" => "call-2", "arguments" => JsonDict()))
    p = take_within(calls)
    @test p["requestId"] == "r2" && p["error"] == "kaboom" && !haskey(p, "result")

    emit(rt, sid, "external_tool.requested",
         JsonDict("requestId" => "r3", "toolName" => "structured", "toolCallId" => "c3", "arguments" => JsonDict()))
    p = take_within(calls)
    @test p["result"] == Dict("textResultForLlm" => "partial", "resultType" => "failure", "error" => "half")

    emit(rt, sid, "external_tool.requested",
         JsonDict("requestId" => "r4", "toolName" => "unknown_tool", "toolCallId" => "c4", "arguments" => JsonDict()))
    sleep(0.3)
    @test !isready(calls)
    stop!(client)
    shutdown(rt)
end

@testset "tool cancelled by external_tool.completed" begin
    rt, client = connected_client()
    calls = Channel{Any}(Inf)
    rt.handlers["session.tools.handlePendingToolCall"] = p -> (put!(calls, p); JsonDict())
    gate = Channel{Nothing}(1)
    slow = define_tool("slow", "Slow", nothing, inv -> (take!(gate); "late"))
    session = create_session(client; tools=[slow])
    emit(rt, session.session_id, "external_tool.requested",
         JsonDict("requestId" => "r1", "toolName" => "slow", "toolCallId" => "c", "arguments" => JsonDict()))
    sleep(0.2)
    emit(rt, session.session_id, "external_tool.completed", JsonDict("requestId" => "r1"))
    sleep(0.2)
    put!(gate, nothing)
    sleep(0.3)
    @test !isready(calls)
    stop!(client)
    shutdown(rt)
end

@testset "permissions" begin
    rt, client = connected_client()
    answers = Channel{Any}(Inf)
    rt.handlers["session.permissions.handlePendingPermissionRequest"] = p -> (put!(answers, p); JsonDict())
    seen = Channel{Any}(Inf)
    handler = function (req, inv)
        put!(seen, (req, inv))
        req["kind"] == "shell" && return Dict("kind" => "reject", "feedback" => "no shell")
        req["kind"] == "explode" && error("handler broke")
        req["kind"] == "skip" && return nothing
        return Dict("kind" => "approve-once")
    end
    session = create_session(client; on_permission_request=handler)
    sid = session.session_id
    ask(rid, kind; kw...) = emit(rt, sid, "permission.requested",
                                 JsonDict("requestId" => rid, "permissionRequest" => JsonDict("kind" => kind), kw...))

    ask("p1", "read")
    a = take_within(answers)
    @test a["requestId"] == "p1" && a["result"] == Dict("kind" => "approve-once") && a["sessionId"] == sid
    req, inv = take_within(seen)
    @test inv.request_id == "p1" && inv.session_id == sid

    ask("p2", "shell")
    a = take_within(answers)
    @test a["requestId"] == "p2" && a["result"] == Dict("kind" => "reject", "feedback" => "no shell")

    ask("p3", "explode")
    @test take_within(answers)["result"] == Dict("kind" => "user-not-available")

    ask("p4", "skip")
    emit(rt, sid, "permission.requested",
         JsonDict("requestId" => "p5", "permissionRequest" => JsonDict("kind" => "read"), "resolvedByHook" => true))
    sleep(0.3)
    @test !isready(answers)

    @test approve_all(Dict("kind" => "read"), inv) == Dict("kind" => "approve-once")
    @test approve_all(Dict("managedApprovalRequired" => true), inv) == Dict("kind" => "no-result")
    stop!(client)
    shutdown(rt)
end

@testset "send_and_wait" begin
    rt, client = connected_client()
    session = create_session(client)
    sid = session.session_id

    rt.handlers["session.send"] = function (p)
        emit(rt, sid, "user.message", JsonDict("messageId" => "m1", "content" => p["prompt"]))
        emit(rt, sid, "assistant.message", JsonDict("content" => "thinking", "originatingMessageId" => "m1"))
        emit(rt, sid, "assistant.message", JsonDict("content" => "sub"); agentId="sub-agent")
        emit(rt, sid, "assistant.message", JsonDict("content" => "4", "originatingMessageId" => "m1"))
        emit(rt, sid, "session.idle", JsonDict())
        JsonDict("messageId" => "m1")
    end
    reply = send_and_wait(session, "What is 2+2?"; timeout=5)
    @test reply isa SessionEvent
    @test reply.data["content"] == "4"
    @test next_call(rt, "session.send")["params"] == Dict("sessionId" => sid, "prompt" => "What is 2+2?")

    rt.handlers["session.send"] = function (p)
        @async begin
            sleep(0.2)
            emit(rt, sid, "session.idle", JsonDict())
            emit(rt, sid, "user.message", JsonDict("messageId" => "m2"))
            emit(rt, sid, "session.error", JsonDict("message" => "rate limited", "originatingMessageId" => "m2"))
        end
        JsonDict("messageId" => "m2")
    end
    err = try
        send_and_wait(session, "again"; timeout=5)
    catch e
        e
    end
    @test err isa SessionError && err.message == "rate limited"

    rt.handlers["session.send"] = function (p)
        emit(rt, sid, "user.message", JsonDict("messageId" => "m3"))
        emit(rt, sid, "session.idle", JsonDict("aborted" => true))
        JsonDict("messageId" => "m3")
    end
    @test_throws SessionError send_and_wait(session, "abort me"; timeout=5)

    rt.handlers["session.send"] = p -> JsonDict("messageId" => "m4")
    @test_throws CopilotTimeoutError send_and_wait(session, "never"; timeout=0.3)
    @test length(session.subscriptions) == 0

    rt.handlers["session.abort"] = p -> JsonDict()
    abort(session)
    @test next_call(rt, "session.abort")["params"]["sessionId"] == sid
    stop!(client)
    shutdown(rt)
end

@testset "server to client requests" begin
    rt, client = connected_client()
    r = request_client(rt, "does.not.exist", JsonDict())
    @test r["error"]["code"] == -32601

    register_request_handler!(client, "custom.echo", p -> Dict("echo" => p["v"]))
    @test request_client(rt, "custom.echo", JsonDict("v" => "x"))["result"] == Dict("echo" => "x")

    register_request_handler!(client, "custom.fail", p -> throw(RpcError(-32000, "nope")))
    r = request_client(rt, "custom.fail", JsonDict())
    @test r["error"]["code"] == -32000 && r["error"]["message"] == "nope"

    register_request_handler!(client, "custom.crash", p -> error("crash"))
    @test request_client(rt, "custom.crash", JsonDict())["error"]["code"] == -32603

    session = create_session(client; on_user_input_request=(req, inv) -> "answer to " * req["question"])
    @test next_call(rt, "session.create")["params"]["interaction"]["requestUserInput"] == true
    r = request_client(rt, "userInput.request",
                       JsonDict("sessionId" => session.session_id, "question" => "name?", "requestId" => "u1"))
    @test r["result"] == Dict("answer" => "answer to name?", "wasFreeform" => true)
    r = request_client(rt, "userInput.request", JsonDict("sessionId" => "missing", "question" => "q"))
    @test haskey(r, "error")

    lifecycle = Channel{Any}(Inf)
    on_lifecycle(p -> put!(lifecycle, p), client)
    notify_client(rt, "session.lifecycle", JsonDict("type" => "session.created", "sessionId" => "s9"))
    @test take_within(lifecycle)["sessionId"] == "s9"

    other = Channel{Any}(Inf)
    on_notification(p -> put!(other, p), client, "custom.note")
    notify_client(rt, "custom.note", JsonDict("x" => 1))
    @test take_within(other)["x"] == 1
    stop!(client)
    shutdown(rt)
end

include("transports.jl")

@testset "resume_session" begin
    rt, client = connected_client()
    session = resume_session(client, "existing-id"; model="gpt-5")
    @test session.session_id == "existing-id"
    params = next_call(rt, "session.resume")["params"]
    @test params["sessionId"] == "existing-id" && params["model"] == "gpt-5"
    rt.handlers["session.create"] = p -> throw(RpcError(-32000, "denied"))
    @test_throws RpcError create_session(client)
    @test collect(keys(client.sessions)) == ["existing-id"]
    stop!(client)
    shutdown(rt)
end

include("generated.jl")
include("session_features.jl")
include("session_fs.jl")
include("host_providers.jl")
include("e2e.jl")
if get(ENV, "COPILOT_SDK_E2E", "") in ("1", "true")
    include("e2e/runtests.jl")
end

end
