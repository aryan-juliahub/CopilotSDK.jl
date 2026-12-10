# Port of upstream python/e2e/test_session_config_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_session_config
using Test, CopilotSDK, JSON, Base64, UUIDs, ..E2E

const PROVIDER_HEADER = "x-copilot-sdk-provider-header"
const CLIENT_NAME = "julia-public-surface-client"
const PNG_1X1 = base64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
const VIEW_IMAGE_PROMPT = "Use the view tool to look at the file test.png and describe what you see"

has_image_url(exchanges) = any(exchanges) do ex
    any(get(ex["request"], "messages", Any[])) do m
        m["role"] in ("user", "tool") && m["content"] isa AbstractVector &&
            any(p -> get(p, "type", nothing) in ("image_url", "image") || has_image_url_part(p), m["content"])
    end
end
has_image_url_part(p) = get(p, "content", nothing) isa AbstractVector &&
                        any(q -> get(q, "type", nothing) in ("image_url", "image"), p["content"])

# Runtime 1.0.122 sends claude-sonnet-5 turns to the Anthropic Messages endpoint; the
# proxy replays the same chat-completions snapshot through its Messages adapter.
use_backend(ctx, name, backend) = E2E.http("POST", ctx.proxy.url * "/config";
    body=Dict("filePath" => E2E.snapshot_path(ctx, name), "workDir" => ctx.work_dir, "replayOnly" => true, "backend" => backend))

function header(headers, name)
    flat = Dict{String,String}()
    if headers isa AbstractVector
        for e in headers
            k = something(get(e, "name", nothing), get(e, "key", nothing), Some(nothing))
            k === nothing || (flat[lowercase(string(k))] = string(get(e, "value", "")))
        end
    elseif headers isa AbstractDict
        for (k, v) in headers
            flat[lowercase(string(k))] = v isa AbstractVector ? join(string.(v), ", ") : string(v)
        end
    end
    return get(flat, lowercase(name), "")
end

"""BYOK inference options for one provider, like upstream's `byok_inference` helper."""
function byok(provider::AbstractDict, model=nothing)
    model_fields = ("model_id", "wire_model", "max_prompt_tokens", "max_context_window_tokens", "max_output_tokens", "capabilities")
    conn = Dict{Symbol,Any}(Symbol(k) => v for (k, v) in provider if !(k in model_fields))
    row = Dict{Symbol,Any}(Symbol(k) => v for (k, v) in provider if k in model_fields && k != "model_id")
    id = something(model, get(provider, "model_id", nothing), "claude-sonnet-5")
    return (; default_provider="byok", providers=[merge(Dict{Symbol,Any}(:name => "byok"), conn)],
              models=[merge(Dict{Symbol,Any}(:id => id, :provider => "byok"), row)])
end

proxy_provider(ctx, value) = Dict("type" => "openai", "base_url" => ctx.proxy.url, "api_key" => "test-provider-key",
                                  "headers" => Dict(PROVIDER_HEADER => value))

anthropic_provider() = Dict("type" => "anthropic", "base_url" => "https://anthropic-citations.invalid/v1",
                            "api_key" => "test-provider-key", "model_id" => "claude-sonnet-5", "wire_model" => "claude-sonnet-5")

pdf_attachment() = Dict("type" => "blob", "displayName" => "citation-source.pdf", "mimeType" => "application/pdf",
                        "data" => base64encode("%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n"))

function next_exchange(ctx, session, prompt; timeout=60)
    before = length(exchanges(ctx))
    send_and_wait(session, prompt; timeout)
    ex = exchanges(ctx)
    @test length(ex) > before
    return ex[before+1]
end

function task_agent_types(exchange)
    for t in get(exchange["request"], "tools", Any[])
        f = get(t, "function", nothing)
        f isa AbstractDict && get(f, "name", nothing) == "task" &&
            return String[string(v) for v in f["parameters"]["properties"]["agent_type"]["enum"]]
    end
    error("Expected task tool in request")
end

function assert_session_limits_status(exchange, remaining)
    for m in exchange["request"]["messages"]
        c = get(m, "content", nothing)
        if m["role"] == "user" && c isa AbstractString && occursin("<session_limits_status>", c)
            return occursin("Remaining session limits: $remaining.", c) &&
                   occursin("Be frugal; avoid optional exploration and unnecessary tool calls.", c)
        end
    end
    return false
end

# Snapshot drift: 1.0.122 no longer sends <session_limits_status> with the turn.
limits_status_sent(ctx, session) = try
    assert_session_limits_status(next_exchange(ctx, session, "Acknowledge the current session limits."; timeout=10), "30 AI credits")
catch
    false
end

is_inference(url) = (p = lowercase(first(split(url, '?'))); any(s -> endswith(p, s), ("/chat/completions", "/responses", "/messages")))

const SYNTHETIC = "OK from the synthetic stream."

function synthetic_response(req)
    url = lowercase(first(split(req.url, '?')))
    json(x) = CopilotHttpResponse(200, JSON.json(x); headers=Dict("content-type" => "application/json"))
    if !is_inference(url)
        endswith(url, "/models") && return json(Dict("data" => [Dict("id" => "claude-sonnet-5", "name" => "Claude Sonnet 5",
            "object" => "model", "vendor" => "Anthropic", "version" => "1", "preview" => false, "model_picker_enabled" => true,
            "capabilities" => Dict("type" => "chat", "family" => "claude-sonnet-5", "tokenizer" => "o200k_base",
                "limits" => Dict("max_context_window_tokens" => 200000, "max_output_tokens" => 8192),
                "supports" => Dict("streaming" => true, "tool_calls" => true, "parallel_tool_calls" => true, "vision" => true)))]))
        occursin("/policy", url) && return json(Dict("state" => "enabled"))
        return json(Dict())
    end
    stream = occursin(r"\"stream\"\s*:\s*true", String(copy(req.body)))
    if endswith(url, "/messages")
        stream || return json(Dict("id" => "msg_stub_1", "type" => "message", "role" => "assistant", "model" => "claude-sonnet-5",
                                   "content" => [Dict("type" => "text", "text" => SYNTHETIC)], "stop_reason" => "end_turn",
                                   "stop_sequence" => nothing, "usage" => Dict("input_tokens" => 5, "output_tokens" => 7)))
        events = [("message_start", Dict("type" => "message_start", "message" => Dict("id" => "msg_stub_1", "type" => "message",
                      "role" => "assistant", "model" => "claude-sonnet-5", "content" => [], "stop_reason" => nothing,
                      "stop_sequence" => nothing, "usage" => Dict("input_tokens" => 5, "output_tokens" => 1)))),
                  ("content_block_start", Dict("type" => "content_block_start", "index" => 0,
                      "content_block" => Dict("type" => "text", "text" => ""))),
                  ("content_block_delta", Dict("type" => "content_block_delta", "index" => 0,
                      "delta" => Dict("type" => "text_delta", "text" => SYNTHETIC))),
                  ("content_block_stop", Dict("type" => "content_block_stop", "index" => 0)),
                  ("message_delta", Dict("type" => "message_delta", "delta" => Dict("stop_reason" => "end_turn", "stop_sequence" => nothing),
                      "usage" => Dict("output_tokens" => 7))),
                  ("message_stop", Dict("type" => "message_stop"))]
        body = join("event: $e\ndata: $(JSON.json(d))\n\n" for (e, d) in events)
        return CopilotHttpResponse(200, body; headers=Dict("content-type" => "text/event-stream"))
    end
    return json(Dict("id" => "chatcmpl-stub-1", "object" => "chat.completion", "created" => 1, "model" => "claude-sonnet-5",
                     "choices" => [Dict("index" => 0, "message" => Dict("role" => "assistant", "content" => SYNTHETIC),
                                        "finish_reason" => "stop")],
                     "usage" => Dict("prompt_tokens" => 5, "completion_tokens" => 7, "total_tokens" => 12)))
end

recording_handler(records) = req -> (push!(records, (req.url, copy(req.body))); synthetic_response(req))
inference_bodies(records) = [b for (u, b) in records if is_inference(u)]

function assert_citations(body)
    parsed = JSON.parse(String(body))
    docs = [b for m in parsed["messages"] if m["content"] isa AbstractVector for b in m["content"] if get(b, "type", nothing) == "document"]
    @test length(docs) == 1
    isempty(docs) && return
    @test docs[1]["title"] == "citation-source.pdf"
    @test docs[1]["citations"] == Dict("enabled" => true)
end

function instruction_dirs(ctx, kind)
    project = joinpath(ctx.work_dir, "instruction-$kind-project")
    dir = joinpath(ctx.work_dir, "extra-$kind-instructions")
    sentinel = "JL_$(uppercase(kind))_INSTRUCTION_DIRECTORIES_SENTINEL"
    mkpath(project)
    write_work_file(ctx, joinpath("extra-$kind-instructions", ".github", "instructions", "extra.instructions.md"),
                    "Always include $sentinel.")
    return project, dir, sentinel
end

vision(on) = (; capabilities=Dict("supports" => Dict("vision" => on)))

E2E.e2e_file("session_config") do ctx
    for (name, first_on) in (("vision_disabled_then_enabled_via_setmodel", false), ("vision_enabled_then_disabled_via_setmodel", true))
        e2e_test(ctx, name) do
            use_backend(ctx, name, "anthropic-messages")
            write_work_file(ctx, "test.png", PNG_1X1)
            session = e2e_session(ctx; model="claude-sonnet-5", on_permission_request=approve_all, inference=vision(first_on))
            # Snapshot drift: 1.0.122 routes this model to Anthropic Messages (whose replay drops
            # images) and annotates omitted images, so neither turn matches the 1.0.99 recording.
            @test_broken try
                send_and_wait(session, VIEW_IMAGE_PROMPT; timeout=20)
                t1 = exchanges(ctx)
                set_model(session, "claude-sonnet-5"; model_capabilities=Dict("supports" => Dict("vision" => !first_on)))
                send_and_wait(session, VIEW_IMAGE_PROMPT; timeout=20)
                has_image_url(t1) == first_on && has_image_url(exchanges(ctx)[length(t1)+1:end]) == !first_on
            catch
                false
            end
        end
    end

    e2e_test(ctx, "should_use_custom_sessionid") do
        sid = string(uuid4())
        session = e2e_session(ctx; on_permission_request=approve_all, session_id=sid)
        @test session.session_id == sid
        messages = get_messages(session)
        @test !isempty(messages)
        @test messages[1].type == "session.start"
        @test messages[1].data["sessionId"] == sid
    end

    e2e_test(ctx, "should_forward_clientname_in_useragent") do
        session = e2e_session(ctx; on_permission_request=approve_all, client_name=CLIENT_NAME)
        send_and_wait(session, "What is 1+1?")
        ex = exchanges(ctx)
        @test !isempty(ex)
        @test occursin(CLIENT_NAME, header(get(ex[end], "requestHeaders", nothing), "user-agent"))
    end

    e2e_test(ctx, "should_forward_custom_provider_headers_on_create") do
        session = e2e_session(ctx; model="claude-sonnet-5", on_permission_request=approve_all,
                              inference=byok(proxy_provider(ctx, "create-provider-header"), "claude-sonnet-5"),
                              github=(; capi=(; enabled=false)))
        message = send_and_wait(session, "What is 1+1?")
        @test occursin("2", something(message.data["content"], ""))
        h = get(exchanges(ctx)[end], "requestHeaders", nothing)
        @test occursin("Bearer test-provider-key", header(h, "authorization"))
        @test occursin("create-provider-header", header(h, PROVIDER_HEADER))
    end

    e2e_test(ctx, "should_forward_custom_provider_headers_on_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, s1.session_id; model="claude-sonnet-5", on_permission_request=approve_all,
                            inference=byok(proxy_provider(ctx, "resume-provider-header"), "claude-sonnet-5"),
                            github=(; capi=(; enabled=false)))
        message = send_and_wait(s2, "What is 2+2?")
        @test occursin("4", something(message.data["content"], ""))
        h = get(exchanges(ctx)[end], "requestHeaders", nothing)
        @test occursin("Bearer test-provider-key", header(h, "authorization"))
        @test occursin("resume-provider-header", header(h, PROVIDER_HEADER))
    end

    e2e_test(ctx, "should_forward_provider_wire_model") do
        provider = Dict("type" => "openai", "base_url" => ctx.proxy.url, "api_key" => "test-provider-key",
                        "wire_model" => "test-wire-model", "max_output_tokens" => 1024)
        session = e2e_session(ctx; model="claude-sonnet-5", on_permission_request=approve_all,
                              inference=byok(provider, "claude-sonnet-5"), github=(; capi=(; enabled=false)))
        send_and_wait(session, "What is 1+1?")
        ex = exchanges(ctx)
        @test length(ex) == 1
        @test ex[1]["request"]["model"] == "test-wire-model"
    end

    e2e_test(ctx, "should_use_provider_model_id_as_wire_model") do
        provider = Dict("type" => "openai", "base_url" => ctx.proxy.url, "api_key" => "test-provider-key",
                        "model_id" => "claude-sonnet-5")
        session = e2e_session(ctx; model="claude-sonnet-5", on_permission_request=approve_all, inference=byok(provider),
                              github=(; capi=(; enabled=false)))
        send_and_wait(session, "What is 1+1?")
        ex = exchanges(ctx)
        @test length(ex) == 1
        @test ex[1]["request"]["model"] == "claude-sonnet-5"
    end

    e2e_test(ctx, "should_apply_session_limits_on_create") do
        session = e2e_session(ctx; on_permission_request=approve_all, execution=(; limits=(; max_ai_credits=30)))
        @test SessionRpc.Metadata.snapshot(session).session_limits.max_ai_credits == 30
        @test_broken limits_status_sent(ctx, session)
    end

    e2e_test(ctx, "should_apply_session_limits_on_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all,
                            execution=(; limits=(; max_ai_credits=30)))
        @test SessionRpc.Metadata.snapshot(s2).session_limits.max_ai_credits == 30
        @test_broken limits_status_sent(ctx, s2)
    end

    e2e_test(ctx, "should_apply_excluded_built_in_agents_on_create") do
        baseline = e2e_session(ctx; on_permission_request=approve_all)
        @test "explore" in task_agent_types(next_exchange(ctx, baseline, "What is 1+1?"))
        disconnect(baseline)
        excluded = e2e_session(ctx; on_permission_request=approve_all, agents=(; excluded_builtin_agents=["explore"]))
        types = task_agent_types(next_exchange(ctx, excluded, "What is 1+1?"))
        @test !isempty(types)
        @test !("explore" in types)
    end

    e2e_test(ctx, "should_apply_excluded_built_in_agents_on_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all,
                            agents=(; excluded_builtin_agents=["explore"]))
        types = task_agent_types(next_exchange(ctx, s2, "What is 1+1?"))
        @test !isempty(types)
        @test !("explore" in types)
    end

    e2e_test(ctx, "should_enable_citations_for_anthropic_file_attachments_on_create") do
        records = Any[]
        client = e2e_client(ctx; inprocess=false, request_handler=recording_handler(records))
        session = create_session(client; model="claude-sonnet-5", on_permission_request=approve_all,
                                 working_directory=ctx.work_dir,
                                 inference=merge(byok(anthropic_provider(), "claude-sonnet-5"), (; enable_citations=true)),
                                 github=(; capi=(; enabled=false)))
        send_and_wait(session, "Summarize the attached PDF with citations enabled."; attachments=[pdf_attachment()])
        bodies = inference_bodies(records)
        @test length(bodies) == 1
        isempty(bodies) || assert_citations(bodies[1])
    end

    e2e_test(ctx, "should_enable_citations_for_anthropic_file_attachments_on_resume") do
        records = Any[]
        token = "jl-citation-resume-token"
        server = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=token, env=E2E.runtime_env(ctx),
                                                          working_directory=ctx.work_dir, base_directory=ctx.home_dir),
                               github_token=DEFAULT_GITHUB_TOKEN, request_handler=recording_handler(records), request_timeout=120)
        start!(server)
        try
            s1 = create_session(server; on_permission_request=approve_all, working_directory=ctx.work_dir)
            resumer = CopilotClient(; runtime=for_tcp("localhost", runtime_port(server); connection_token=token), request_timeout=120)
            try
                s2 = resume_session(resumer, s1.session_id; model="claude-sonnet-5", on_permission_request=approve_all,
                                    inference=merge(byok(anthropic_provider(), "claude-sonnet-5"), (; enable_citations=true)),
                                    github=(; capi=(; enabled=false)))
                send_and_wait(s2, "Summarize the attached PDF with citations enabled."; attachments=[pdf_attachment()])
                bodies = inference_bodies(records)
                @test length(bodies) == 1
                isempty(bodies) || assert_citations(bodies[1])
                disconnect(s2)
            finally
                stop!(resumer)
                disconnect(s1)
            end
        finally
            stop!(server)
        end
    end

    e2e_test(ctx, "should_use_workingdirectory_for_tool_execution") do
        write_work_file(ctx, joinpath("subproject", "marker.txt"), "I am in the subdirectory")
        session = create_session(ctx.client; on_permission_request=approve_all,
                                 working_directory=joinpath(ctx.work_dir, "subproject"))
        message = send_and_wait(session, "Read the file marker.txt and tell me what it says")
        @test occursin("subdirectory", something(message.data["content"], ""))
    end

    e2e_test(ctx, "should_apply_workingdirectory_on_session_resume") do
        write_work_file(ctx, joinpath("resume-subproject", "resume-marker.txt"), "I am in the resume working directory")
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all,
                            working_directory=joinpath(ctx.work_dir, "resume-subproject"))
        message = send_and_wait(s2, "Read the file resume-marker.txt and tell me what it says")
        @test occursin("resume working directory", something(message.data["content"], ""))
    end

    e2e_test(ctx, "should_apply_systemmessage_on_session_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        instruction = "End the response with RESUME_SYSTEM_MESSAGE_SENTINEL."
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all,
                            system_message=(; mode="append", content=instruction))
        message = send_and_wait(s2, "What is 1+1?")
        @test occursin("RESUME_SYSTEM_MESSAGE_SENTINEL", something(message.data["content"], ""))
        @test occursin(instruction, system_message(exchanges(ctx)[end]))
    end

    e2e_test(ctx, "should_apply_instruction_directories_on_create") do
        project, dir, sentinel = instruction_dirs(ctx, "create")
        session = create_session(ctx.client; on_permission_request=approve_all, working_directory=project,
                                 instructions=(; directories=[dir]))
        send_and_wait(session, "What is 1+1?")
        @test occursin(sentinel, system_message(exchanges(ctx)[end]))
    end

    e2e_test(ctx, "should_apply_instruction_directories_on_resume") do
        project, dir, sentinel = instruction_dirs(ctx, "resume")
        s1 = create_session(ctx.client; on_permission_request=approve_all, working_directory=project)
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all, working_directory=project,
                            instructions=(; directories=[dir]))
        send_and_wait(s2, "What is 1+1?")
        @test occursin(sentinel, system_message(exchanges(ctx)[end]))
    end

    e2e_test(ctx, "should_apply_availabletools_on_session_resume") do
        s1 = e2e_session(ctx; on_permission_request=approve_all)
        s2 = resume_session(ctx.client, s1.session_id; on_permission_request=approve_all, available_tools=["view"])
        send(s2, "What is 1+1?")
        @test tool_names(wait_for_exchanges(ctx)[end]) == ["view"]
    end
end
end
