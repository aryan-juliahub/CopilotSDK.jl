# Port of upstream python/e2e/test_session_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_session
using Test, CopilotSDK, ..E2E
using Base64: base64decode
using Dates: DateTime
using UUIDs: uuid4

isdatetime(s) = s isa AbstractString && tryparse(DateTime, first(s, 19)) !== nothing
event_types(events) = [e.type for e in events]
user_messages(session) = filter(e -> e.type == "user.message", get_messages(session))
field(x, k) = x isa AbstractDict ? get(x, k, nothing) : x[k]

secret_tool() = define_tool("secret_tool", "A secret tool hidden from the default agent",
                            Dict("type" => "object", "properties" => Dict("input" => Dict("type" => "string")))) do inv
    "SECRET"
end

E2E.e2e_file("session") do ctx
    e2e_test(ctx, "should_create_and_disconnect_sessions") do
        session = e2e_session(ctx; on_permission_request=approve_all, model="claude-sonnet-5")
        @test !isempty(session.session_id)
        messages = get_messages(session)
        @test !isempty(messages)
        @test messages[1].type == "session.start"
        @test messages[1].data["sessionId"] == session.session_id
        @test messages[1].data["selectedModel"] == "claude-sonnet-5"
        disconnect(session)
        err = try
            rpc(ctx.client, "session.getMessages", Dict("sessionId" => session.session_id))
            nothing
        catch e
            e
        end
        @test err !== nothing && occursin("Session not found", sprint(showerror, err))
    end

    e2e_test(ctx, "should_have_stateful_conversation") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test occursin("2", send_and_wait(session, "What is 1+1?").data["content"])
        @test occursin("4", send_and_wait(session, "Now if you double that, what do you get?").data["content"])
    end

    e2e_test(ctx, "should_create_a_session_with_appended_systemMessage_config") do
        suffix = "End each response with the phrase 'Have a nice day!'"
        session = e2e_session(ctx; on_permission_request=approve_all,
                              system_message=(; mode="append", content=suffix))
        reply = send_and_wait(session, "What is your full name?"; timeout=10)
        @test occursin("GitHub", reply.data["content"])
        @test occursin("Have a nice day!", reply.data["content"])
        sm = system_message(exchanges(ctx)[1])
        @test occursin("GitHub", sm)
        @test occursin(suffix, sm)
    end

    e2e_test(ctx, "should_create_a_session_with_replaced_systemMessage_config") do
        text = "You are an assistant called Testy McTestface. Reply succinctly."
        session = e2e_session(ctx; on_permission_request=approve_all, system_message=(; mode="replace", content=text))
        reply = send_and_wait(session, "What is your full name?"; timeout=10)
        @test !occursin("GitHub", reply.data["content"])
        @test occursin("Testy", reply.data["content"])
        @test system_message(exchanges(ctx)[1]) == text
    end

    e2e_test(ctx, "should_create_a_session_with_customized_systemMessage_config") do
        tone = "Respond in a warm, professional tone. Be thorough in explanations."
        appended = "Always mention quarterly earnings."
        session = e2e_session(ctx; on_permission_request=approve_all,
                              system_message=(; mode="customize", content=appended,
                                              sections=Dict("tone" => (; action="replace", content=tone),
                                                            "code_change_rules" => (; action="remove"))))
        send(session, "Who are you?")
        sm = system_message(wait_for_exchanges(ctx)[1])
        @test occursin(tone, sm)
        @test occursin(appended, sm)
        @test !occursin("<code_change_instructions>", sm)
    end

    e2e_test(ctx, "should_create_a_session_with_availableTools") do
        session = e2e_session(ctx; on_permission_request=approve_all, available_tools=["view", "edit"])
        send(session, "What is 1+1?")
        names = tool_names(wait_for_exchanges(ctx)[1])
        @test length(names) == 2
        @test "view" in names && "edit" in names
    end

    e2e_test(ctx, "should_create_a_session_with_excludedTools") do
        session = e2e_session(ctx; on_permission_request=approve_all, excluded_tools=["view"])
        send(session, "What is 1+1?")
        names = tool_names(wait_for_exchanges(ctx)[1])
        @test "edit" in names
        @test "grep" in names
        @test !("view" in names)
    end

    e2e_test(ctx, "should_create_a_session_with_defaultAgent_excludedTools") do
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[secret_tool()],
                              agents=(; default=(; excluded_tools=["secret_tool"])))
        send(session, "What is 1+1?")
        @test !("secret_tool" in tool_names(wait_for_exchanges(ctx)[1]))
    end

    e2e_test(ctx, "should_handle_multiple_concurrent_sessions") do
        @test_skip "upstream skips: known race in concurrent create_session"
    end

    e2e_test(ctx, "should_resume_a_session_using_the_same_client") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        @test occursin("2", send_and_wait(s1, "What is 1+1?").data["content"])
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all)
        @test s2.session_id == s1.session_id
        messages = get_messages(s2)
        @test !("session.error" in event_types(messages))
        answers = filter(m -> m.type == "assistant.message", messages)
        @test !isempty(answers) && occursin("2", last(answers).data["content"])
        @test occursin("4", send_and_wait(s2, "Now if you double that, what do you get?").data["content"])
    end

    e2e_test(ctx, "should_resume_a_session_using_a_new_client") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        @test occursin("2", send_and_wait(s1, "What is 1+1?").data["content"])
        other = e2e_client(ctx; inprocess=false)
        s2 = resume_session(other, s1.session_id; on_permission_request=approve_all)
        @test s2.session_id == s1.session_id
        types = event_types(get_messages(s2))
        @test "user.message" in types
        @test "session.resume" in types
        @test occursin("4", send_and_wait(s2, "Now if you double that, what do you get?").data["content"])
    end

    e2e_test(ctx, "resumes_a_persisted_session_from_a_new_client_when_an_mcp_oauth_handler_is_configured") do
        auth = (req, inv) -> Dict("kind" => "cancelled")
        s1 = e2e_session(ctx; on_permission_request=approve_all, mcp=(; on_auth_request=auth))
        @test occursin("2", send_and_wait(s1, "What is 1+1?").data["content"])
        other = e2e_client(ctx; inprocess=false)
        s2 = resume_session(other, s1.session_id; on_permission_request=approve_all, mcp=(; on_auth_request=auth))
        @test s2.session_id == s1.session_id
        disconnect(s2)
    end

    e2e_test(ctx, "should_recover_marker_after_cold_resume_with_explicit_session_id") do
        sid = "e2e-cold-resume-$(uuid4())"
        c1 = e2e_client(ctx; inprocess=false)
        s1 = create_session(c1; session_id=sid, working_directory=ctx.work_dir, on_permission_request=approve_all)
        @test s1.session_id == sid
        answer = send_and_wait(s1, "Please remember this exact secret marker for later - MARKER-7f3ac21e. " *
                                   "Reply with only the single word \"Acknowledged\".")
        @test occursin("Acknowledged", answer.data["content"])
        disconnect(s1)
        force_stop!(c1)
        c2 = e2e_client(ctx; inprocess=false)
        s2 = resume_session(c2, sid; on_permission_request=approve_all)
        @test s2.session_id == sid
        answer2 = send_and_wait(s2, "What was the exact secret marker I asked you to remember earlier? " *
                                    "Reply with only that marker value and nothing else.")
        @test occursin("MARKER-7f3ac21e", answer2.data["content"])
    end

    e2e_test(ctx, "should_throw_error_resuming_nonexistent_session") do
        @test_throws Exception resume_session(ctx.client, "non-existent-session-id"; on_permission_request=approve_all)
    end

    e2e_test(ctx, "should_list_sessions") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(s1, "Say hello")
        s2 = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(s2, "Say goodbye")
        sleep(0.2)
        sessions = list_sessions(ctx.client)
        @test sessions isa AbstractVector
        ids = [s["sessionId"] for s in sessions]
        @test s1.session_id in ids
        @test s2.session_id in ids
        for s in sessions
            @test s["sessionId"] isa AbstractString
            @test isdatetime(s["startTime"])
            @test isdatetime(s["modifiedTime"])
            @test s["isRemote"] isa Bool
            c = get(s, "context", nothing)
            c === nothing || @test c["cwd"] isa AbstractString
        end
    end

    e2e_test(ctx, "should_delete_session") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Hello")
        sid = session.session_id
        sleep(0.2)
        @test sid in [s["sessionId"] for s in list_sessions(ctx.client)]
        delete_session(ctx.client, sid)
        @test !(sid in [s["sessionId"] for s in list_sessions(ctx.client)])
        @test_throws Exception resume_session(ctx.client, sid; on_permission_request=approve_all)
    end

    e2e_test(ctx, "should_get_session_metadata") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say hello")
        metadata = nothing
        wait_for_condition(timeout=10, message="Timed out waiting for session metadata to persist.") do
            metadata = get_session_metadata(ctx.client, session.session_id)
            metadata !== nothing
        end
        @test metadata["sessionId"] == session.session_id
        @test isdatetime(metadata["startTime"])
        @test isdatetime(metadata["modifiedTime"])
        @test metadata["isRemote"] isa Bool
        c = get(metadata, "context", nothing)
        c === nothing || @test c["cwd"] isa AbstractString
        @test get_session_metadata(ctx.client, "non-existent-session-id") === nothing
    end

    e2e_test(ctx, "should_get_last_session_id") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say hello")
        sleep(0.5)
        @test get_last_session_id(ctx.client) == session.session_id
    end

    e2e_test(ctx, "should_create_session_with_custom_tool") do
        tool = define_tool("get_secret_number", "Gets the secret number",
                           Dict("type" => "object",
                                "properties" => Dict("key" => Dict("type" => "string", "description" => "Key")),
                                "required" => ["key"])) do inv
            ToolResult(get(something(inv.arguments, Dict()), "key", "") == "ALPHA" ? "54321" : "unknown")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[tool])
        @test occursin("54321", send_and_wait(session, "What is the secret number for key ALPHA?").data["content"])
    end

    byok(provider) = (; default_provider="byok", providers=[merge((; name="byok"), provider)],
                      models=[(; id="claude-sonnet-5", provider="byok")])

    e2e_test(ctx, "should_create_session_with_custom_provider") do
        session = e2e_session(ctx; on_permission_request=approve_all, model="claude-sonnet-5",
                              github=(; capi=(; enabled=false)),
                              inference=byok((; type="openai", base_url="https://api.openai.com/v1", api_key="fake-key")))
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "should_create_session_with_azure_provider") do
        session = e2e_session(ctx; on_permission_request=approve_all, model="claude-sonnet-5",
                              github=(; capi=(; enabled=false)),
                              inference=byok((; type="azure", base_url="https://my-resource.openai.azure.com",
                                              api_key="fake-key", azure=(; api_version="2024-02-15-preview"))))
        @test !isempty(session.session_id)
    end

    e2e_test(ctx, "should_resume_session_with_custom_provider") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, session.session_id; on_permission_request=approve_all,
                            github=(; capi=(; enabled=false)), inference=byok((; type="openai", base_url="https://api.openai.com/v1", api_key="fake-key")))
        @test s2.session_id == session.session_id
    end

    e2e_test(ctx, "should_abort_a_session") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        tool_start = next_event_of_type(session, "tool.execution_start"; timeout=60)
        idle = next_event_of_type(session, "session.idle"; timeout=30)
        send(session, "run the shell command 'sleep 100' (note this works on both bash and PowerShell)")
        fetch(tool_start)
        abort(session)
        fetch(idle)
        messages = get_messages(session)
        @test !isempty(messages)
        @test "abort" in event_types(messages)
        @test occursin("4", send_and_wait(session, "What is 2+2?"; timeout=60).data["content"])
    end

    e2e_test(ctx, "should_receive_session_events") do
        early = SessionEvent[]
        started = Base.Event()
        session = e2e_session(ctx; on_permission_request=approve_all,
                              on_event=ev -> (push!(early, ev); ev.type == "session.start" && notify(started)))
        @test timedwait(() -> started.set, 10.0) == :ok
        @test "session.start" in event_types(early)
        received = SessionEvent[]
        idle = Base.Event()
        on(session) do ev
            push!(received, ev)
            ev.type == "session.idle" && notify(idle)
        end
        send(session, "What is 100+200?")
        @test timedwait(() -> idle.set, 60.0) == :ok
        types = event_types(received)
        @test "user.message" in types
        @test "assistant.message" in types
        @test "session.idle" in types
        @test !("session.error" in types)
        answers = filter(e -> e.type == "assistant.message", received)
        @test !isempty(answers) && occursin("300", last(answers).data["content"])
    end

    e2e_test(ctx, "should_create_session_with_custom_config_dir") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              config_directory=joinpath(ctx.home_dir, "custom-config"))
        @test !isempty(session.session_id)
        @test occursin("2", send_and_wait(session, "What is 1+1?"; timeout=10).data["content"])
    end

    e2e_test(ctx, "session_log_emits_events_at_all_levels") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        received = SessionEvent[]
        on(ev -> ev.type in ("session.info", "session.warning", "session.error") && push!(received, ev), session)
        log_message(session, "Info message")
        log_message(session, "Warning message"; level="warning")
        log_message(session, "Error message"; level="error")
        log_message(session, "Ephemeral message"; ephemeral=true)
        wait_for_condition(() -> length(received) >= 4; timeout=10)
        by = Dict(e.data["message"] => e for e in received)
        @test by["Info message"].type == "session.info"
        @test by["Info message"].data["infoType"] == "notification"
        @test by["Warning message"].type == "session.warning"
        @test by["Warning message"].data["warningType"] == "notification"
        @test by["Error message"].type == "session.error"
        @test by["Error message"].data["errorType"] == "notification"
        @test by["Ephemeral message"].type == "session.info"
        @test by["Ephemeral message"].data["infoType"] == "notification"
    end

    e2e_test(ctx, "should_set_model_with_reasoning_effort") do
        isolated = E2E.E2EContext("session")
        try
            E2E.configure_for_test(isolated, "should_set_model_with_reasoningeffort")
            session = e2e_session(isolated; on_permission_request=approve_all)
            change = next_event_of_type(session, "session.model_change"; timeout=30)
            set_model(session, "gpt-5.4"; reasoning_effort="high")
            data = fetch(change).data
            @test data["newModel"] == "gpt-5.4"
            @test data["reasoningEffort"] == "high"
            disconnect(session)
        finally
            E2E.teardown(isolated)
        end
    end

    e2e_test(ctx, "should_accept_blob_attachments") do
        pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        write(joinpath(ctx.work_dir, "test-pixel.png"), base64decode(pixel))
        session = e2e_session(ctx; on_permission_request=approve_all)
        user = next_event_of_type(session, "user.message"; timeout=30)
        send(session, "Describe this image";
             attachments=[Dict("type" => "blob", "data" => pixel, "mimeType" => "image/png",
                               "displayName" => "test-pixel.png")])
        atts = fetch(user).data["attachments"]
        @test length(atts) == 1 && field(atts[1], "type") == "blob"
        abort(session)
        @test_broken false  # snapshot drift: runtime 1.0.122 words the inline-image note differently than the 1.0.99 recording
    end

    e2e_test(ctx, "should_send_with_file_attachment") do
        path = write_work_file(ctx, "attached-file.txt", "FILE_ATTACHMENT_SENTINEL")
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Read the attached file and reply with its contents.";
                      attachments=[Dict("type" => "file", "displayName" => "attached-file.txt", "path" => path,
                                        "lineRange" => Dict("start" => 1, "end" => 1))])
        users = user_messages(session)
        @test !isempty(users)
        atts = last(users).data["attachments"]
        @test atts !== nothing && length(atts) == 1
        a = atts[1]
        @test field(a, "type") == "file"
        @test field(a, "displayName") == "attached-file.txt"
        @test field(a, "path") == path
        @test field(field(a, "lineRange"), "start") == 1
        @test field(field(a, "lineRange"), "end") == 1
    end

    e2e_test(ctx, "should_send_with_directory_attachment") do
        dir = joinpath(ctx.work_dir, "attached-directory")
        write_work_file(ctx, joinpath("attached-directory", "readme.txt"), "DIRECTORY_ATTACHMENT_SENTINEL")
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "List the attached directory.";
                      attachments=[Dict("type" => "directory", "displayName" => "attached-directory", "path" => dir)])
        atts = last(user_messages(session)).data["attachments"]
        @test atts !== nothing && length(atts) == 1
        @test field(atts[1], "type") == "directory"
        @test field(atts[1], "displayName") == "attached-directory"
        @test field(atts[1], "path") == dir
    end

    e2e_test(ctx, "should_send_with_selection_attachment") do
        path = write_work_file(ctx, "selected-file.cs", "class C { string Value = \"SELECTION_SENTINEL\"; }")
        text = "string Value = \"SELECTION_SENTINEL\";"
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Summarize the selected code.";
                      attachments=[Dict("type" => "selection", "displayName" => "selected-file.cs", "filePath" => path,
                                        "text" => text,
                                        "selection" => Dict("start" => Dict("line" => 1, "character" => 10),
                                                            "end" => Dict("line" => 1, "character" => 45)))])
        atts = last(user_messages(session)).data["attachments"]
        @test atts !== nothing && length(atts) == 1
        a = atts[1]
        @test field(a, "type") == "selection"
        @test field(a, "displayName") == "selected-file.cs"
        @test field(a, "filePath") == path
        @test field(a, "text") == text
        sel = field(a, "selection")
        @test field(field(sel, "start"), "line") == 1
        @test field(field(sel, "start"), "character") == 10
        @test field(field(sel, "end"), "line") == 1
        @test field(field(sel, "end"), "character") == 45
    end

    e2e_test(ctx, "should_send_with_custom_requestheaders") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "What is 1+1?"; request_headers=Dict("x-copilot-sdk-test-header" => "python-request-headers"))
        ex = exchanges(ctx)
        @test !isempty(ex)
        headers = something(get(last(ex), "requestHeaders", nothing), Dict())
        normalized = Dict(lowercase(k) => string(v) for (k, v) in headers)
        @test occursin("python-request-headers", get(normalized, "x-copilot-sdk-test-header", ""))
    end

    e2e_test(ctx, "should_list_sessions_with_context") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say OK.")
        ours = nothing
        for _ in 1:50
            ours = findfirst(s -> s["sessionId"] == session.session_id, list_sessions(ctx.client))
            ours === nothing || break
            sleep(0.1)
        end
        @test ours !== nothing
        all_sessions = list_sessions(ctx.client)
        @test !isempty(all_sessions)
        c = get(all_sessions[something(ours, 1)], "context", nothing)
        c === nothing || @test !isempty(c["cwd"])
    end

    e2e_test(ctx, "should_get_session_metadata_by_id") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        send_and_wait(session, "Say hello")
        metadata = nothing
        for _ in 1:50
            metadata = get_session_metadata(ctx.client, session.session_id)
            metadata === nothing || break
            sleep(0.1)
        end
        @test metadata !== nothing
        @test metadata["sessionId"] == session.session_id
        @test isdatetime(metadata["startTime"])
        @test isdatetime(metadata["modifiedTime"])
        @test get_session_metadata(ctx.client, "non-existent-session-id") === nothing
    end

    e2e_test(ctx, "send_returns_immediately_while_events_stream_in_background") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = SessionEvent[]
        unsubscribe = on(ev -> push!(events, ev), session)
        idle = next_event_of_type(session, "session.idle")
        send(session, "Run 'sleep 2 && echo done'")
        @test !("session.idle" in event_types(events))
        fetch(idle)
        answers = filter(e -> e.type == "assistant.message", events)
        @test !isempty(answers) && occursin("done", last(answers).data["content"])
        @test "session.idle" in event_types(events)
        unsubscribe()
    end

    e2e_test(ctx, "sendandwait_blocks_until_session_idle_and_returns_final_assistant_message") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        events = String[]
        ordering = String[]
        pending = Bool[]
        task = Ref{Task}()
        unsubscribe = on(session) do ev
            push!(events, ev.type)
            if ev.type == "session.idle" && ev.agent_id === nothing
                push!(ordering, "listener entered")
                push!(pending, !istaskdone(task[]))
                push!(ordering, "listener completed")
            end
        end
        task[] = Threads.@spawn send_and_wait(session, "What is 2+2?")
        response = fetch(task[])
        push!(ordering, "wait returned")
        @test ordering == ["listener entered", "listener completed", "wait returned"]
        @test pending == [true]
        @test response.type == "assistant.message"
        @test occursin("4", something(response.data["content"], ""))
        @test "session.idle" in events
        @test "assistant.message" in events
        unsubscribe()
    end

    e2e_test(ctx, "sendandwait_throws_on_timeout") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        idle = next_event_of_type(session, "session.idle"; timeout=30)
        err = try
            send_and_wait(session, "Run 'sleep 2 && echo done'"; timeout=0.1)
            nothing
        catch e
            e
        end
        @test err isa CopilotTimeoutError
        @test occursin("timeout", lowercase(sprint(showerror, err)))
        abort(session)
        fetch(idle)
    end

    e2e_test(ctx, "sendandwait_throws_operationcanceledexception_when_token_cancelled") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        tool_start = next_event_of_type(session, "tool.execution_start"; timeout=60)
        idle = next_event_of_type(session, "session.idle"; timeout=30)
        task = @async send_and_wait(session,
                                    "run the shell command 'sleep 10' (note this works on both bash and PowerShell)";
                                    timeout=120)
        fetch(tool_start)
        schedule(task, InterruptException(); error=true)
        @test_throws Exception fetch(task)
        abort(session)
        fetch(idle)
    end

    e2e_test(ctx, "should_set_model_on_existing_session") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        change = next_event_of_type(session, "session.model_change"; timeout=30)
        set_model(session, "gpt-4.1")
        @test fetch(change).data["newModel"] == "gpt-4.1"
    end

    e2e_test(ctx, "handler_exception_does_not_halt_event_delivery") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        count = Threads.Atomic{Int}(0)
        idle = Base.Event()
        on(session) do ev
            Threads.atomic_add!(count, 1) == 0 && error("boom")
            ev.type == "session.idle" && notify(idle)
        end
        send(session, "What is 1+1?")
        @test timedwait(() -> idle.set, 30.0) == :ok
        @test count[] > 1
    end

    e2e_test(ctx, "disposeasync_from_handler_does_not_deadlock") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        disposed = Base.Event()
        started = Threads.Atomic{Bool}(false)
        on(session) do ev
            if ev.type == "assistant.message" && !Threads.atomic_xchg!(started, true)
                Threads.@spawn try
                    disconnect(session)
                finally
                    notify(disposed)
                end
            end
        end
        send(session, "What is 1+1?")
        @test timedwait(() -> disposed.set, 10.0) == :ok
    end

    e2e_test(ctx, "should_send_with_mode_property") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        user = next_event_of_type(session, "user.message"; timeout=30)
        send(session, "Say mode ok."; agent_mode="plan")
        data = fetch(user).data
        @test data["content"] == "Say mode ok."
        @test data["agentMode"] == "plan"
        abort(session)
        @test_broken false  # snapshot drift: runtime 1.0.122 adds a plan-mode user message the 1.0.99 recording lacks
    end
end
end
