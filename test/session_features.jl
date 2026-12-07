using Dates

function create_and_capture(client, rt; method="session.create", kwargs...)
    session = method == "session.create" ? create_session(client; kwargs...) :
              resume_session(client, "resumed"; kwargs...)
    return session, next_call(rt, method)["params"]
end

@testset "session features" begin

@testset "grouped options keep wire values and callback ownership" begin
    for resume in (false, true)
        rt, client = connected_client()
        opts = (tools=(; definitions=Tool[], available_tools=["allowed_tool", "excluded_tool"],
                       excluded_tools=["excluded_tool"]),
                events=(; streaming=false),
                filesystem=(; additional_directories=String[], track_file_changes=false),
                mcp=(; servers=Dict{String,Any}(), disabled_servers=String[]),
                experiments=(; flags=Dict{String,Bool}(), enable_experimental_mode=false),
                permissions=(; on_request=approve_all),
                interaction=(; on_shell_authentication_request=(req, inv) -> Dict("action" => "cancel")),
                github=(; token=""),
                inference=(; allow_multiple_tool_calls=false))
        session, p = resume ?
            create_and_capture(client, rt; method="session.resume", suppress_resume_event=true, opts...) :
            create_and_capture(client, rt; session_id="grouped", opts...)
        @test p["tools"] == Dict("definitions" => [], "availableTools" => ["allowed_tool", "excluded_tool"],
                                 "excludedTools" => ["excluded_tool"])
        @test p["events"]["streaming"] === false
        @test p["filesystem"] == Dict("additionalDirectories" => [], "trackFileChanges" => false)
        @test p["mcp"] == Dict("servers" => Dict(), "disabledServers" => [], "envValueMode" => "direct")
        @test p["experiments"] == Dict("flags" => Dict(), "enableExperimentalMode" => false)
        @test p["permissions"] == Dict("request" => true)
        @test p["interaction"]["requestShellAuthentication"] === true
        @test p["github"] == Dict("token" => "")
        @test p["inference"] == Dict("allowMultipleToolCalls" => false)
        @test !haskey(p, "requestPermission") && !haskey(p, "streaming") && !haskey(p, "gitHubToken")
        resume && @test p["suppressResumeEvent"] === true
        @test_throws ArgumentError create_session(client; suppress_resume_event=true)
        @test_throws ArgumentError create_session(client; not_an_option=1)
        @test_throws ArgumentError create_session(client; hooks=(; handlers=(; on_session_start=identity)))
        @test_throws ArgumentError create_session(client; tools=(; available_tools="bash"))
        @test_throws ArgumentError create_session(client; tools=(; available_tools=["*"]))
        @test_throws ArgumentError create_session(client; inference=(; provider=(; type="openai")))
        stop!(client)
        shutdown(rt)
    end
end

@testset "option conversions" begin
    rt, client = connected_client()
    agent = (; name="reviewer", prompt="Review code", display_name="Reviewer", tools=["view"],
             mcp_servers=Dict("docs" => (; command="docs-mcp", working_directory="/srv", tools=["*"])))
    session, p = create_and_capture(client, rt;
        system_message=(; mode="customize", content="extra",
                        sections=Dict("tone" => (; action=c -> uppercase(c)), "safety" => (; action="remove"))),
        mcp=(; servers=Dict("gh" => (; type="http", url="https://x", headers=Dict("X-Key" => "1"))),
             env_value_mode="indirect", enable_apps=true),
        agents=(; definitions=[agent], selected="reviewer"),
        tools=(; search=(; enabled=true, defer_threshold=5), large_output=(; enabled=true, output_directory="/o"),
               image_generation=(; save_to_disk=true)),
        execution=(; max_tool_turns=3, limits=(; max_ai_credits=10)),
        skills=(; directories=["/skills"], disabled_skills=String[]),
        plugins=(; directories=String[]),
        instructions=(; directories=["/i"], refresh_custom_instructions=true),
        state=(; infinite_sessions=(; enabled=true, background_compaction_threshold=0.8)),
        inference=(; reasoning_effort="high",
                   providers=[(; name="corp", type="openai", base_url="https://llm", api_key="k",
                               wire_api="responses", bearer_token_provider=args -> "tok-" * args.provider_name)],
                   models=[(; id="m1", provider="corp", max_prompt_tokens=100)]),
        name="My session", session_lifecycle_mode="background", working_directory="/w")
    @test p["systemMessage"]["sections"] == Dict("tone" => Dict("action" => "transform"),
                                                 "safety" => Dict("action" => "remove"))
    @test p["systemMessage"]["mode"] == "customize" && p["systemMessage"]["content"] == "extra"
    @test p["mcp"]["servers"]["gh"] == Dict("type" => "http", "url" => "https://x", "headers" => Dict("X-Key" => "1"))
    @test p["mcp"]["envValueMode"] == "indirect" && p["mcp"]["enableApps"] === true
    a = only(p["agents"]["definitions"])
    @test a["displayName"] == "Reviewer" && a["mcpServers"]["docs"] == Dict("command" => "docs-mcp", "cwd" => "/srv", "tools" => ["*"])
    @test p["agents"]["selected"] == "reviewer"
    @test p["tools"]["search"] == Dict("enabled" => true, "deferThreshold" => 5)
    @test p["tools"]["largeOutput"] == Dict("enabled" => true, "outputDir" => "/o")
    @test p["tools"]["imageGeneration"] == Dict("saveToDisk" => true)
    @test p["execution"] == Dict("maxToolTurns" => 3, "limits" => Dict("maxAiCredits" => 10))
    @test p["skills"] == Dict("directories" => ["/skills"], "disabledSkills" => [])
    @test p["plugins"] == Dict("directories" => [])
    @test p["instructions"] == Dict("directories" => ["/i"], "refreshCustomInstructions" => true)
    @test p["state"]["infiniteSessions"] == Dict("enabled" => true, "backgroundCompactionThreshold" => 0.8)
    prov = only(p["inference"]["providers"])
    @test prov == Dict("name" => "corp", "type" => "openai", "baseUrl" => "https://llm", "apiKey" => "k",
                       "wireApi" => "responses", "hasBearerTokenProvider" => true)
    @test only(p["inference"]["models"]) == Dict("id" => "m1", "provider" => "corp", "maxPromptTokens" => 100)
    @test p["name"] == "My session" && p["sessionLifecycleMode"] == "background" && p["workingDirectory"] == "/w"

    r = request_client(rt, "systemMessage.transform",
                       JsonDict("sessionId" => session.session_id,
                                "sections" => JsonDict("tone" => JsonDict("content" => "be nice"),
                                                       "other" => JsonDict("content" => "same"))))
    @test r["result"] == Dict("sections" => Dict("tone" => Dict("content" => "BE NICE"),
                                                 "other" => Dict("content" => "same")))
    r = request_client(rt, "providerToken.getToken", JsonDict("sessionId" => session.session_id, "providerName" => "corp"))
    @test r["result"] == Dict("token" => "tok-corp")
    r = request_client(rt, "providerToken.getToken", JsonDict("sessionId" => session.session_id, "providerName" => "nope"))
    @test r["error"]["code"] == -32603

    _, p = create_and_capture(client, rt; extra=Dict("tools" => Dict("search" => Dict("enabled" => false))),
                              tools=(; search=(; enabled=true)))
    @test p["tools"]["search"] == Dict("enabled" => false)
    _, p = create_and_capture(client, rt; mcp=Dict("servers" => Dict("raw" => Dict("command" => "x", "working_directory" => "/k"))))
    @test p["mcp"]["servers"]["raw"]["working_directory"] == "/k"
    ts = add_mcp!(add_builtin!(ToolSet(), ["view", "edit"]), "*")
    _, p = create_and_capture(client, rt; tools=(; available_tools=ts))
    @test p["tools"]["availableTools"] == ["builtin:view", "builtin:edit", "mcp:*"]
    @test_throws ArgumentError add_custom!(ToolSet(), "bad name")
    stop!(client)
    shutdown(rt)
end

@testset "post-create options patch and empty mode" begin
    rt, client = connected_client()
    _, p = create_and_capture(client, rt; instructions=(; skip_custom_instructions=true),
                              agents=(; local_discovery_only=false), git=(; coauthor_enabled=true))
    @test !haskey(get(p, "instructions", Dict()), "skipCustomInstructions")
    @test p["agents"]["localDiscoveryOnly"] === false
    patch = next_call(rt, "session.options.update")["params"]
    @test patch["instructions"] == Dict("skipCustomInstructions" => true)
    @test patch["agents"] == Dict("localDiscoveryOnly" => false)
    @test patch["git"] == Dict("coauthorEnabled" => true)
    stop!(client)
    shutdown(rt)

    rt = MockRuntime()
    client = CopilotClient(; streams=client_streams(rt), mode="empty", request_timeout=10)
    @test_throws ArgumentError create_session(client)
    _, p = create_and_capture(client, rt; tools=(; available_tools=add_builtin!(ToolSet(), BUILTIN_TOOLS_ISOLATED)),
                              system_message="hello")
    @test p["systemMessage"] == Dict("mode" => "customize", "content" => "hello",
                                     "sections" => Dict("environment_context" => Dict("action" => "remove")))
    @test p["skills"]["enabled"] === false && p["state"]["memory"] == Dict("enabled" => false)
    @test p["github"]["telemetryEnabled"] === false && p["mcp"]["oauthTokenStorage"] == "in-memory"
    patch = next_call(rt, "session.options.update")["params"]
    @test patch["plugins"] == Dict("installed" => []) && patch["skills"] == Dict("includedBuiltinSkills" => [])
    @test patch["instructions"] == Dict("skipCustomInstructions" => true)
    stop!(client)
    shutdown(rt)
end

@testset "hooks" begin
    rt, client = connected_client()
    seen = Channel{Any}(Inf)
    hooks = SessionHooks(
        on_pre_tool_use=(input, inv) -> (put!(seen, (input, inv)); Dict("permissionDecision" => "deny")),
        on_post_tool_use=(input, inv) -> Dict("modifiedResult" => ToolResult("patched")),
        on_error_occurred=(input, inv) -> (put!(seen, (input, inv)); nothing),
        on_subagent_stop=(input, inv) -> error("boom"))
    session, p = create_and_capture(client, rt; hooks=hooks)
    @test p["hooks"] == Dict("hasHandlers" => true)
    sid = session.session_id
    invoke(type, input) = request_client(rt, "hooks.invoke", JsonDict("sessionId" => sid, "hookType" => type, "input" => input))
    r = invoke("preToolUse", JsonDict("toolName" => "bash", "cwd" => "/w", "timestamp" => 1_700_000_000_000,
                                      "agentId" => "child", "toolCallId" => "c1"))
    @test r["result"] == Dict("output" => Dict("permissionDecision" => "deny"))
    input, inv = take_within(seen)
    @test input["workingDirectory"] == "/w" && !haskey(input, "cwd")
    @test input["timestamp"] == DateTime(2023, 11, 14, 22, 13, 20)
    @test input["agentId"] == "child" && input["toolCallId"] == "c1"
    @test inv.session_id == sid
    r = invoke("postToolUse", JsonDict("toolName" => "x"))
    @test r["result"]["output"]["modifiedResult"] == Dict("textResultForLlm" => "patched", "resultType" => "success")
    invoke("errorOccurred", JsonDict("error" => JsonDict("message" => "bad", "stack" => "...")))
    @test take_within(seen)[1]["error"] == "bad"
    @test invoke("subagentStop", JsonDict())["result"] == Dict()
    @test invoke("sessionStart", JsonDict())["result"] == Dict()
    @test haskey(invoke("preToolUse", JsonDict()) |> r -> r, "result")
    @test haskey(request_client(rt, "hooks.invoke", JsonDict("sessionId" => "missing", "hookType" => "preToolUse")), "error")
    _, p = create_and_capture(client, rt; hooks=(; handlers=hooks, directories=["/h"], enable_host_hooks=true))
    @test p["hooks"] == Dict("hasHandlers" => true, "directories" => ["/h"], "enableHostHooks" => true)
    stop!(client)
    shutdown(rt)
end

@testset "user input, plan mode and auto mode" begin
    rt, client = connected_client()
    received = Channel{Any}(Inf)
    session, p = create_and_capture(client, rt;
        interaction=(; on_user_input_request=(req, inv) -> (put!(received, req); Dict("answer" => "yes", "wasFreeform" => true)),
                     on_exit_plan_mode_request=(req, inv) -> (put!(received, req); Dict("approved" => true, "selectedAction" => "interactive")),
                     on_auto_mode_switch_request=(req, inv) -> (put!(received, (req, inv)); "yes_always"),
                     auto_mode_recovery=true))
    @test p["interaction"]["requestUserInput"] === true && p["interaction"]["requestExitPlanMode"] === true
    @test p["interaction"]["requestAutoModeSwitch"] === true && p["interaction"]["requestAutoModeRecovery"] === true
    sid = session.session_id
    r = request_client(rt, "userInput.request", JsonDict("sessionId" => sid, "question" => "Proceed?", "choices" => ["yes", "no"],
                                                         "allowFreeform" => false, "requestId" => "u1"))
    @test r["result"] == Dict("answer" => "yes", "wasFreeform" => true)
    @test take_within(received) == Dict("question" => "Proceed?", "choices" => ["yes", "no"], "allowFreeform" => false,
                                        "requestId" => "u1")
    for extra in (JsonDict(), JsonDict("requestId" => ""), JsonDict("requestId" => nothing))
        request_client(rt, "userInput.request", merge(JsonDict("sessionId" => sid, "question" => "Q"), extra))
        @test !haskey(take_within(received), "requestId")
    end
    r = request_client(rt, "exitPlanMode.request", JsonDict("sessionId" => sid, "summary" => "Review the plan",
                       "planContent" => "Plan body", "actions" => ["interactive", "autopilot"],
                       "recommendedAction" => "autopilot", "requestId" => "e1"))
    @test r["result"] == Dict("approved" => true, "selectedAction" => "interactive")
    @test take_within(received) == Dict("summary" => "Review the plan", "planContent" => "Plan body",
                                        "actions" => ["interactive", "autopilot"], "recommendedAction" => "autopilot",
                                        "requestId" => "e1")
    r = request_client(rt, "autoModeSwitch.request", JsonDict("sessionId" => sid, "errorCode" => "user_weekly_rate_limited",
                                                              "retryAfterSeconds" => 3600))
    @test r["result"] == Dict("response" => "yes_always")
    req, inv = take_within(received)
    @test req == Dict("errorCode" => "user_weekly_rate_limited", "retryAfterSeconds" => 3600) && inv.session_id == sid
    @test_throws ArgumentError create_session(client; interaction=(; auto_mode_recovery=true))

    plain = create_session(client)
    r = request_client(rt, "exitPlanMode.request", JsonDict("sessionId" => plain.session_id, "summary" => "s",
                       "actions" => [], "recommendedAction" => "autopilot"))
    @test r["result"] == Dict("approved" => true)
    @test request_client(rt, "autoModeSwitch.request", JsonDict("sessionId" => plain.session_id))["result"] == Dict("response" => "no")
    labelled = create_session(client; on_user_input_request=(req, inv) ->
        attributed(Dict("answer" => "ok", "wasFreeform" => false),
                   Rpc.PermissionDecisionContext(; outcome="prompted_user", source="human_response", surface="sdk")))
    r = request_client(rt, "userInput.request", JsonDict("sessionId" => labelled.session_id, "question" => "?"))
    @test r["result"]["decisionContext"] == Dict("outcome" => "prompted_user", "source" => "human_response", "surface" => "sdk")
    stop!(client)
    shutdown(rt)
end

@testset "shell authentication" begin
    rt, client = connected_client()
    gate = Channel{Any}(1)
    session = create_session(client; interaction=(; on_shell_authentication_request=function (req, inv)
        req["prompt"] == "Password:" && return Dict("action" => "accept", "value" => "hunter2")
        req["prompt"] == "bad" && return Dict("action" => "accept", "value" => 42)
        req["prompt"] == "wait" && (put!(gate, inv); wait(inv.cancelled); return Dict("action" => "accept", "value" => "late"))
        error("secret-in-error")
    end))
    sid = session.session_id
    ask(prompt; rid="r-" * prompt, kind="secret") = request_client(rt, "shellAuthentication.request",
        JsonDict("sessionId" => sid, "requestId" => rid, "program" => "sudo", "prompt" => prompt, "inputKind" => kind,
                 "command" => "sudo ls"))
    @test ask("Password:")["result"] == Dict("action" => "accept", "value" => "hunter2")
    @test ask("bad")["result"] == Dict("action" => "cancel")
    @test ask("throws")["result"] == Dict("action" => "cancel")
    @test ask("Password:"; kind="weird")["result"] == Dict("action" => "cancel")
    pending = Threads.@spawn ask("wait"; rid="w1")
    take_within(gate)
    @test request_client(rt, "shellAuthentication.cancel", JsonDict("sessionId" => sid, "requestId" => "w1"))["result"] == Dict()
    @test fetch(pending)["result"] == Dict("action" => "cancel")
    plain = create_session(client)
    r = request_client(rt, "shellAuthentication.request", JsonDict("sessionId" => plain.session_id, "requestId" => "x",
                       "program" => "p", "prompt" => "p", "inputKind" => "text"))
    @test r["result"] == Dict("action" => "cancel")
    stop!(client)
    shutdown(rt)
end

@testset "commands, elicitation and MCP auth" begin
    rt, client = connected_client()
    command_calls = capture!(rt, "session.commands.handlePendingCommand")
    elicit_calls = capture!(rt, "session.ui.handlePendingElicitation")
    oauth_calls = capture!(rt, "session.mcp.oauth.handlePendingRequest")
    interest_calls = capture!(rt, "session.eventLog.registerInterest"; reply=p -> JsonDict("handle" => "h-1"))
    ran = Channel{Any}(Inf)
    deploy = CommandDefinition("deploy", ctx -> put!(ran, ctx); description="Deploy the app")
    session, p = create_and_capture(client, rt;
        commands=[deploy, CommandDefinition("fail", ctx -> error("nope"))],
        on_elicitation_request=(req, inv) -> req["message"] == "throw" ? error("x") :
            Dict("action" => "accept", "content" => Dict("color" => "blue", "schema_type" => req["requestedSchema"]["type"])),
        mcp=(; on_auth_request=(req, inv) -> req["serverName"] == "gh" ? Dict("accessToken" => "t", "expiresIn" => 60) :
                                             req["serverName"] == "refresh" ? Dict("kind" => "runtimeRefresh") : nothing))
    @test Set(c["name"] for c in p["interaction"]["commands"]) == Set(["deploy", "fail"])
    @test Dict("name" => "deploy", "description" => "Deploy the app") in p["interaction"]["commands"]
    @test p["interaction"]["requestElicitation"] === true
    sid = session.session_id
    @test take_within(interest_calls) == Dict("sessionId" => sid, "eventType" => "mcp.oauth_required")

    emit(rt, sid, "command.execute", JsonDict("requestId" => "req-1", "command" => "/deploy production",
                                              "commandName" => "deploy", "args" => "production"))
    ctx = take_within(ran)
    @test ctx.session_id == sid && ctx.command == "/deploy production" && ctx.command_name == "deploy" && ctx.args == "production"
    c = take_within(command_calls)
    @test c["requestId"] == "req-1" && !haskey(c, "error")
    emit(rt, sid, "command.execute", JsonDict("requestId" => "req-2", "command" => "/fail", "commandName" => "fail", "args" => ""))
    @test take_within(command_calls)["error"] == "nope"
    emit(rt, sid, "command.execute", JsonDict("requestId" => "req-3", "command" => "/x", "commandName" => "x", "args" => ""))
    @test occursin("Unknown command", take_within(command_calls)["error"])

    schema = JsonDict("type" => "object", "properties" => JsonDict("color" => JsonDict("type" => "string")), "required" => ["color"])
    emit(rt, sid, "elicitation.requested", JsonDict("requestId" => "el-1", "message" => "Pick a color", "requestedSchema" => schema))
    e = take_within(elicit_calls)
    @test e["requestId"] == "el-1" && e["result"]["action"] == "accept"
    @test e["result"]["content"] == Dict("color" => "blue", "schema_type" => "object")
    emit(rt, sid, "elicitation.requested", JsonDict("requestId" => "el-2", "message" => "throw"))
    @test take_within(elicit_calls)["result"] == Dict("action" => "cancel")

    oauth(name; refresh=false) = emit(rt, sid, "mcp.oauth_required",
        JsonDict("requestId" => "o-" * name, "serverName" => name, "serverUrl" => "https://mcp",
                 "reason" => "auth_required", "runtimeRefreshSupported" => refresh))
    oauth("gh")
    @test take_within(oauth_calls)["result"] == Dict("kind" => "token", "accessToken" => "t", "expiresIn" => 60)
    oauth("other")
    @test take_within(oauth_calls)["result"] == Dict("kind" => "cancelled")
    oauth("refresh")
    @test take_within(oauth_calls)["result"] == Dict("kind" => "cancelled")
    oauth("refresh"; refresh=true)
    @test take_within(oauth_calls)["result"] == Dict("kind" => "runtimeRefresh")

    @test capabilities(session) == Dict()
    emit(rt, sid, "capabilities.changed", JsonDict("ui" => JsonDict("elicitation" => true)))
    sleep(0.2)
    @test capabilities(session)["ui"]["elicitation"] === true
    stop!(client)
    shutdown(rt)
end

@testset "permission invocation and attribution" begin
    rt, client = connected_client()
    answers = capture!(rt, "session.permissions.handlePendingPermissionRequest")
    invs = Channel{Any}(Inf)
    ctx = Rpc.PermissionDecisionContext(; outcome="auto_approved", source="host_policy", surface="sdk")
    session = create_session(client; github=(; fetch_managed_settings=true), on_permission_request=function (req, inv)
        put!(invs, inv)
        req["kind"] == "read" && return attributed(Dict("kind" => "approve-once"), ctx)
        req["kind"] == "skip" && return attributed(nothing, ctx)
        return approve_all(req, inv)
    end)
    sid = session.session_id
    emit(rt, sid, "permission.requested", JsonDict("requestId" => "p1", "programToolCallId" => "prog-1",
         "permissionRequest" => JsonDict("kind" => "read", "intention" => "Read", "path" => "/f")))
    a = take_within(answers)
    @test a["result"] == Dict("kind" => "approve-once")
    @test a["decisionContext"] == Dict("outcome" => "auto_approved", "source" => "host_policy", "surface" => "sdk")
    inv = take_within(invs)
    @test inv.managed_settings_enabled && inv.program_tool_call_id == "prog-1" && inv.request_id == "p1"
    emit(rt, sid, "permission.requested", JsonDict("requestId" => "p2", "permissionRequest" => JsonDict("kind" => "shell")))
    @test take_within(answers)["result"] == Dict("kind" => "user-not-available")
    emit(rt, sid, "permission.requested", JsonDict("requestId" => "p3", "permissionRequest" => JsonDict("kind" => "skip")))
    sleep(0.3)
    @test !isready(answers)
    @test attributed(attributed(true, ctx), nothing).result === true
    @test_throws ErrorException approve_all(Dict("kind" => "read"), PermissionInvocation("s", "r"; managed_settings_enabled=true))
    stop!(client)
    shutdown(rt)
end

@testset "skill provider and memory store" begin
    rt, client = connected_client()
    stored = Channel{Any}(Inf)
    provider = (; list_skills=() -> [Dict("name" => "deploy", "description" => "Deploy things")],
                read_skill=name -> name == "deploy" ? "# Deploy" : name == "boom" ? error("leak") : nothing)
    session, p = create_and_capture(client, rt; skills=(; provider),
                                    state=(; memory=(; enabled=true, store_memory=m -> put!(stored, m))))
    @test p["skills"] == Dict("hasProvider" => true)
    @test p["state"]["hasMemoryStore"] === true && p["state"]["memory"] == Dict("enabled" => true)
    sid = session.session_id
    @test request_client(rt, "skillProvider.list", JsonDict("sessionId" => sid))["result"] ==
          Dict("skills" => [Dict("name" => "deploy", "description" => "Deploy things")])
    @test request_client(rt, "skillProvider.read", JsonDict("sessionId" => sid, "name" => "deploy"))["result"] == Dict("markdown" => "# Deploy")
    @test request_client(rt, "skillProvider.read", JsonDict("sessionId" => sid, "name" => "none"))["result"] == Dict("markdown" => nothing)
    err = request_client(rt, "skillProvider.read", JsonDict("sessionId" => sid, "name" => "boom"))["error"]
    @test err["code"] == -32603 && !occursin("leak", err["message"])
    r = request_client(rt, "memoryStore.store", JsonDict("sessionId" => sid, "subject" => "s", "fact" => "f",
                                                          "citations" => "c", "reason" => "r"))
    @test haskey(r, "result")
    @test take_within(stored) == Dict("session_id" => sid, "subject" => "s", "fact" => "f", "citations" => "c", "reason" => "r")
    @test_throws ArgumentError create_session(client; state=(; memory=(; enabled=false, store_memory=identity)))
    plain = create_session(client)
    @test haskey(request_client(rt, "skillProvider.list", JsonDict("sessionId" => plain.session_id)), "error")
    stop!(client)
    shutdown(rt)
end

@testset "GitHub token provider" begin
    rt, client = connected_client()
    calls = Channel{Any}(Inf)
    session, p = create_and_capture(client, rt; github=(; token_provider=function (args)
        put!(calls, args)
        args.reason == "cancel" && return nothing
        return "ghp_" * args.host
    end))
    reg = p["github"]["tokenProviderRegistrationId"]
    @test reg isa String && !haskey(p["github"], "token")
    get_token(reason; id=reg) = request_client(rt, "gitHubToken.getToken",
        JsonDict("registrationId" => id, "host" => "github.com", "reason" => reason))
    @test get_token("initial")["result"] == Dict("kind" => "token", "token" => "ghp_github.com")
    @test take_within(calls).session_id == session.session_id
    @test get_token("cancel")["result"] == Dict("kind" => "cancelled")
    @test get_token("initial"; id="unknown")["error"]["code"] == -32603
    @test_throws ArgumentError create_session(client; github=(; token="t", token_provider=args -> "x"))
    disconnect(session)
    @test get_token("initial")["error"]["code"] == -32603
    stop!(client)
    shutdown(rt)
end

@testset "tool invocation extras and set_tools" begin
    rt, client = connected_client()
    calls = capture!(rt, "session.tools.handlePendingToolCall")
    progress = capture!(rt, "session.tools.reportProgress"; reply=p -> nothing)
    rt.handlers["session.tools.getCurrentMetadata"] = p -> JsonDict("tools" => [JsonDict("name" => "view", "description" => "View",
                                                                                          "source" => "builtin")])
    seen = Channel{Any}(Inf)
    slow = define_tool("slow", "Reports progress", nothing; skip_permission=true, defer="never", idempotent=true) do inv
        report_progress(inv, "halfway")
        put!(seen, inv)
        ToolResult("done"; session_log="ran slow", binary_results=[ToolBinaryResult("AAAA", "image/png")])
    end
    search = define_tool(TOOL_SEARCH_TOOL_NAME, "Search", nothing; overrides_built_in_tool=true) do inv
        put!(seen, inv)
        ToolResult("found"; tool_references=["view"])
    end
    session, p = create_and_capture(client, rt; tools=[slow, search])
    d = p["tools"]["definitions"][1]
    @test d["skipPermission"] === true && d["defer"] == "never" && d["idempotent"] === true
    sid = session.session_id
    emit(rt, sid, "external_tool.requested", JsonDict("requestId" => "r1", "toolName" => "slow", "toolCallId" => "c1",
                                                      "arguments" => JsonDict()); agentId="sub-1")
    @test take_within(progress) == Dict("sessionId" => sid, "requestId" => "r1", "message" => "halfway")
    inv = take_within(seen)
    @test inv.agent_id == "sub-1" && inv.available_tools === nothing
    res = take_within(calls)["result"]
    @test res["sessionLog"] == "ran slow" && res["binaryResultsForLlm"][1]["mimeType"] == "image/png"
    emit(rt, sid, "external_tool.requested", JsonDict("requestId" => "r2", "toolName" => TOOL_SEARCH_TOOL_NAME,
                                                      "toolCallId" => "c2", "arguments" => JsonDict()))
    inv = take_within(seen)
    @test only(inv.available_tools).name == "view"
    @test take_within(calls)["result"]["toolReferences"] == ["view"]

    sets = capture!(rt, "session.tools.set")
    set_tools(session, [define_tool("new", "New", nothing, inv -> "new!")])
    @test only(take_within(sets)["tools"])["name"] == "new"
    @test collect(keys(session.tools)) == ["new"]
    rt.handlers["session.tools.set"] = p -> throw(RpcError(-32000, "rejected"))
    @test_throws RpcError set_tools(session, Tool[])
    @test collect(keys(session.tools)) == ["new"]
    stop!(client)
    shutdown(rt)
end

@testset "server-side send_and_wait and structured output" begin
    rt, client = connected_client()
    session = create_session(client)
    sid = session.session_id
    seen = Channel{String}(Inf)
    on(ev -> put!(seen, ev.type), session)
    requests = Channel{Any}(Inf)
    rt.handlers["session.sendAndWait"] = function (p)
        put!(requests, p)
        id = "11111111-1111-1111-1111-111111111111"
        emit(rt, sid, "session.idle", JsonDict(); id=id)
        JsonDict("completionEventId" => id, "aborted" => false,
                 "response" => JsonDict("type" => "assistant.message", "id" => "22222222-2222-2222-2222-222222222222",
                                        "data" => JsonDict("messageId" => "m", "content" => "{\"answer\": 4}")))
    end
    reply = send_and_wait(session, "2+2?"; agent_mode="plan", max_tool_turns=2, request_headers=Dict("X-A" => "1"))
    @test reply.data["content"] == "{\"answer\": 4}"
    @test take_within(seen) == "session.idle"
    p = take_within(requests)
    @test p["agentMode"] == "plan" && p["maxToolTurns"] == 2 && p["requestHeaders"] == Dict("X-A" => "1")
    schema = Dict("type" => "object", "properties" => Dict("answer" => Dict("type" => "number")))
    @test send_and_wait_structured(session, "2+2?", schema) == Dict("answer" => 4)
    p = take_within(requests)
    @test p["responseFormat"] == Dict("type" => "json_schema",
                                      "jsonSchema" => Dict("name" => "response", "strict" => true, "schema" => schema))
    @test_throws ArgumentError send_and_wait_structured(session, "x", schema; mode="immediate")
    rt.handlers["session.sendAndWait"] = p -> JsonDict("aborted" => true)
    @test_throws SessionError send_and_wait(session, "abort")
    stop!(client)
    shutdown(rt)
end

@testset "session and client APIs" begin
    rt, client = connected_client()
    session = create_session(client)
    switch = capture!(rt, "session.model.switchTo"; reply=p -> JsonDict("modelId" => p["modelId"]))
    set_model(session, "claude-sonnet-4.6"; reasoning_effort="high")
    @test take_within(switch) == Dict("sessionId" => session.session_id, "modelId" => "claude-sonnet-4.6", "reasoningEffort" => "high")
    tier = capture!(rt, "session.model.switchAutoTier"; reply=p -> JsonDict("status" => "applied"))
    set_auto_tier(session, nothing)
    @test haskey(take_within(tier), "autoTier")
    logs = capture!(rt, "session.log"; reply=p -> JsonDict("eventId" => "33333333-3333-3333-3333-333333333333"))
    log_message(session, "hello"; level="warning", ephemeral=true)
    @test take_within(logs) == Dict("sessionId" => session.session_id, "message" => "hello", "level" => "warning", "ephemeral" => true)
    rt.handlers["session.getMessages"] = p -> JsonDict("events" => [JsonDict("type" => "user.message", "data" => JsonDict("content" => "hi"))])
    @test only(get_messages(session)).type == "user.message"

    @test_throws ErrorException ui_confirm(session, "ok?")
    session.capabilities["ui"] = Dict("elicitation" => true)
    answers = Dict("confirmed" => true, "selection" => "prod", "value" => "me@x")
    rt.handlers["session.ui.elicitation"] = function (p)
        key = only(keys(p["requestedSchema"]["properties"]))
        JsonDict("action" => "accept", "content" => JsonDict(key => answers[key]))
    end
    @test ui_confirm(session, "Deploy?") === true
    @test ui_select(session, "Env?", ["staging", "prod"]) == "prod"
    @test ui_input(session, "Email?"; format="email") == "me@x"
    rt.handlers["session.ui.elicitation"] = p -> JsonDict("action" => "decline")
    @test ui_select(session, "Env?", ["a"]) === nothing
    @test ui_elicitation(session, "Form", Dict("type" => "object", "properties" => Dict())).action == "decline"

    rt.handlers["auth.getStatus"] = p -> JsonDict("isAuthenticated" => false)
    @test get_auth_status(client)["isAuthenticated"] === false
    rt.handlers["session.getMetadata"] = p -> p["sessionId"] == "known" ? JsonDict("session" => JsonDict("sessionId" => "known")) : JsonDict()
    @test get_session_metadata(client, "known")["sessionId"] == "known"
    @test get_session_metadata(client, "unknown") === nothing
    rt.handlers["session.getLastId"] = p -> JsonDict("sessionId" => "last")
    @test get_last_session_id(client) == "last"
    rt.handlers["session.getForeground"] = p -> JsonDict()
    @test get_foreground_session_id(client) === nothing
    fg = capture!(rt, "session.setForeground")
    set_foreground_session_id(client, "s2")
    @test take_within(fg)["sessionId"] == "s2"

    all_events = Channel{Any}(Inf)
    fg_events = Channel{Any}(Inf)
    on_lifecycle(e -> put!(all_events, e), client)
    on_lifecycle(e -> put!(fg_events, e), client, "session.foreground")
    notify_client(rt, "session.lifecycle", JsonDict("type" => "session.created", "sessionId" => "a",
                                                    "metadata" => JsonDict("summary" => "S")))
    notify_client(rt, "session.lifecycle", JsonDict("type" => "session.foreground", "sessionId" => "b"))
    e = take_within(all_events)
    @test e isa SessionLifecycleEvent && e.type == "session.created" && e.metadata["summary"] == "S" && e["sessionId"] == "a"
    @test take_within(fg_events).session_id == "b"
    stop!(client)
    shutdown(rt)
end

end
