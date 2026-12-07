# Port of upstream python/e2e/test_subagent_hooks_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_subagent_hooks
using Test, Dates, UUIDs, JSON, CopilotSDK, ..E2E
using CopilotSDK: CopilotRequestHandler, CopilotHttpRequest, forward_request

const CHILD_CONTEXT = "Subagent start hook verified: read the requested file."
const STOP_RESPONSE_PREFIX = "Subagent stop hook verified: "

struct RecordingHandler <: CopilotRequestHandler
    records::Vector{Any}
    child_prompts::Vector{String}
    modified_parent_request::Base.Event
    lock::ReentrantLock
end
RecordingHandler() = RecordingHandler(Any[], String[], Base.Event(), ReentrantLock())

is_inference(url) = (u = lowercase(url); any(s -> endswith(u, s), ("/chat/completions", "/responses", "/v1/messages", "/messages")))

function user_message_text(body)
    get(body, "input", nothing) isa AbstractString && return [body["input"]]
    messages = something(get(body, "messages", nothing), get(body, "input", Any[]))
    texts = String[]
    messages isa AbstractVector || return texts
    for m in messages
        (m isa AbstractDict && get(m, "role", nothing) == "user") || continue
        c = get(m, "content", nothing)
        if c isa AbstractString
            push!(texts, c)
        elseif c isa AbstractVector
            append!(texts, [p["text"] for p in c if p isa AbstractDict && get(p, "type", nothing) in ("text", "input_text") &&
                                                   get(p, "text", nothing) isa AbstractString])
        end
    end
    return texts
end

function CopilotSDK.send_request(h::RecordingHandler, req::CopilotHttpRequest)
    @lock h.lock push!(h.records, (; url=req.url, agent_id=req.agent_id, parent_agent_id=req.parent_agent_id,
                                     interaction_type=req.interaction_type))
    if is_inference(req.url)
        text = String(copy(req.body))
        body = JSON.parse(text)
        if req.parent_agent_id !== nothing && !isempty(req.parent_agent_id)
            for t in user_message_text(body)
                occursin("$CHILD_CONTEXT\n\n", t) && @lock h.lock push!(h.child_prompts, t)
            end
        elseif occursin(STOP_RESPONSE_PREFIX, text)
            notify(h.modified_parent_request)
        end
    end
    return forward_request(req)
end

nonempty(x) = x !== nothing && !isempty(string(x))

E2E.e2e_file("subagent_hooks") do ctx
    e2e_test(ctx, "should_apply_subagent_lifecycle_hook_outputs") do
        hook_log = Any[]
        start_calls, stop_calls = Any[], Any[]
        stopped_ev = Base.Event()
        handler = RecordingHandler()
        waiting_text = "I've launched an explore agent to read subagent-test.txt. Waiting for it to complete..."
        parent_waiting = Base.Event()
        parent_session_id = string(uuid4())
        final_text = "The explore agent successfully read the file. " *
                     "The contents of **subagent-test.txt** are:\n\n```\nHello from subagent test!\n```"
        hooks = SessionHooks(
            on_pre_tool_use=(i, _) -> (push!(hook_log, (; kind="pre", tool=get(i, "toolName", nothing),
                                                          sid=get(i, "sessionId", nothing)));
                                       Dict("permissionDecision" => "allow")),
            on_post_tool_use=(i, _) -> begin
                push!(hook_log, (; kind="post", tool=get(i, "toolName", nothing), sid=get(i, "sessionId", nothing)))
                get(i, "toolName", nothing) == "view" && get(i, "sessionId", nothing) != parent_session_id &&
                    timedwait(() -> parent_waiting.set, 120.0)
                nothing
            end,
            on_subagent_start=(i, inv) -> (push!(start_calls, (i, inv)); Dict("additionalContext" => CHILD_CONTEXT)),
            on_subagent_stop=(i, inv) -> begin
                push!(stop_calls, (i, inv)); notify(stopped_ev)
                Dict("modifiedResponse" => STOP_RESPONSE_PREFIX * string(i["response"]))
            end)
        client = e2e_client(ctx; inprocess=false, request_handler=handler,
                            env=Dict("COPILOT_EXP_COPILOT_CLI_SESSION_BASED_SUBAGENTS" => "true"))
        session = e2e_session(ctx, client; session_id=parent_session_id, on_permission_request=approve_all, hooks)
        write_work_file(ctx, "subagent-test.txt", "Hello from subagent test!")
        unsubscribe = on(session) do ev
            ev.agent_id === nothing && ev.type == "assistant.message" && get(ev.data, "content", nothing) == waiting_text &&
                notify(parent_waiting)
        end
        # Runtime 1.0.122 runs the explore agent on a Responses-API model the snapshot never
        # recorded, so the child turn 404s and the parent's recorded follow-ups never match.
        response = try
            send_and_wait(session, "Use the task tool to spawn an explore agent that reads the file " *
                                   "subagent-test.txt in the current directory and reports its contents. " *
                                   "You must use the task tool."; timeout=180)
        catch err
            err isa SessionError || rethrow()
            nothing
        finally
            notify(parent_waiting)
            unsubscribe()
        end
        @test_broken response !== nothing && response.data["content"] == final_text
        @test_broken timedwait(() -> stopped_ev.set, 5.0) == :ok

        @test length(start_calls) == 1
        if !isempty(start_calls)
            started, start_inv = start_calls[1]
            @test start_inv.session_id == session.session_id
            @test started["sessionId"] == session.session_id
            @test started["agentName"] == "explore"
            @test started["timestamp"] isa DateTime
            @test normpath(started["workingDirectory"]) == normpath(ctx.work_dir)
            @test started["transcriptPath"] isa AbstractString
            @test get(started, "agentDisplayName", nothing) === nothing
            @test get(started, "agentDescription", nothing) === nothing
        end
        @test any(h -> h.kind == "pre" && h.tool == "task", hook_log)

        inference = [r for r in handler.records if is_inference(r.url)]
        @test !isempty(inference)
        sub = findfirst(r -> nonempty(r.parent_agent_id), inference)
        @test sub !== nothing
        if sub !== nothing
            r = inference[sub]
            @test nonempty(r.agent_id)
            @test nonempty(r.interaction_type)
            @test r.parent_agent_id != r.agent_id
        end
        @test any(p -> occursin("$CHILD_CONTEXT\n\nRead the file \"subagent-test.txt\"", p), handler.child_prompts)
    end
end
end
