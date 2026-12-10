# Port of upstream python/e2e/_copilot_request_helpers.py (MIT, microsoft/copilot-sdk).
# Synthetic CAPI responses for tests whose `request_handler` answers every model request.

using CopilotSDK, JSON

const SYNTHETIC_TEXT = "OK from the synthetic stream."

sse(event, data) = "event: $event\ndata: $(JSON.json(data))\n\n"

function is_inference_url(url)
    path = first(split(lowercase(url), '?'))
    return endswith(path, "/chat/completions") || endswith(path, "/responses") ||
           endswith(path, "/v1/messages") || endswith(path, "/messages")
end

wants_stream(body) = occursin(r"\"stream\"\s*:\s*true", String(copy(body)))

function model_catalog(supported_endpoints=nothing)
    model = Dict{String,Any}(
        "id" => "claude-sonnet-5", "name" => "Claude Sonnet 5", "object" => "model", "vendor" => "Anthropic",
        "version" => "1", "preview" => false, "model_picker_enabled" => true,
        "capabilities" => Dict(
            "type" => "chat", "family" => "claude-sonnet-5", "tokenizer" => "o200k_base",
            "limits" => Dict("max_context_window_tokens" => 200000, "max_output_tokens" => 8192),
            "supports" => Dict("streaming" => true, "tool_calls" => true, "parallel_tool_calls" => true,
                               "vision" => true)))
    supported_endpoints === nothing || (model["supported_endpoints"] = supported_endpoints)
    return Dict("data" => [model])
end

function responses_events(text, resp_id="resp_stub_1")
    msg = Dict("id" => "msg_1", "type" => "message", "role" => "assistant",
               "content" => [Dict("type" => "output_text", "text" => text)])
    return [
        Dict("type" => "response.created",
             "response" => Dict("id" => resp_id, "object" => "response", "status" => "in_progress", "output" => [])),
        Dict("type" => "response.output_item.added", "output_index" => 0,
             "item" => Dict("id" => "msg_1", "type" => "message", "role" => "assistant", "content" => [])),
        Dict("type" => "response.content_part.added", "output_index" => 0, "content_index" => 0,
             "part" => Dict("type" => "output_text", "text" => "")),
        Dict("type" => "response.output_text.delta", "output_index" => 0, "content_index" => 0, "delta" => text),
        Dict("type" => "response.output_text.done", "output_index" => 0, "content_index" => 0, "text" => text),
        Dict("type" => "response.completed",
             "response" => Dict("id" => resp_id, "object" => "response", "status" => "completed", "output" => [msg],
                                "usage" => Dict("input_tokens" => 5, "output_tokens" => 7, "total_tokens" => 12))),
    ]
end

json_response(status, body) = CopilotHttpResponse(status, JSON.json(body); headers=Dict("content-type" => "application/json"))

function build_non_inference_response(url; supported_endpoints=nothing)
    path = first(split(lowercase(url), '?'))
    endswith(path, "/models") && return json_response(200, model_catalog(supported_endpoints))
    occursin("/policy", path) && return json_response(200, Dict("state" => "enabled"))
    return CopilotHttpResponse(200, "{}"; headers=Dict("content-type" => "application/json"))
end

function build_inference_response(req::CopilotHttpRequest; text=SYNTHETIC_TEXT)
    stream = wants_stream(req.body)
    url = lowercase(req.url)
    if occursin("/responses", url)
        stream || return json_response(200, responses_events(text)[end]["response"])
        return CopilotHttpResponse(200, join(sse(e["type"], e) for e in responses_events(text));
                                   headers=Dict("content-type" => "text/event-stream"))
    end
    base = Dict("id" => "chatcmpl-stub-1", "created" => 1, "model" => "claude-sonnet-5")
    if occursin("/chat/completions", url) && stream
        chunk(choice; extra...) = merge(base, Dict("object" => "chat.completion.chunk", "choices" => [choice]),
                                        Dict(string(k) => v for (k, v) in extra))
        chunks = [chunk(Dict("index" => 0, "delta" => Dict("role" => "assistant", "content" => ""), "finish_reason" => nothing)),
                  chunk(Dict("index" => 0, "delta" => Dict("content" => text), "finish_reason" => nothing)),
                  chunk(Dict("index" => 0, "delta" => Dict(), "finish_reason" => "stop");
                        usage=Dict("prompt_tokens" => 5, "completion_tokens" => 7, "total_tokens" => 12))]
        body = join("data: " * JSON.json(c) * "\n\n" for c in chunks) * "data: [DONE]\n\n"
        return CopilotHttpResponse(200, body; headers=Dict("content-type" => "text/event-stream"))
    end
    return json_response(200, merge(base, Dict(
        "object" => "chat.completion",
        "choices" => [Dict("index" => 0, "message" => Dict("role" => "assistant", "content" => text),
                           "finish_reason" => "stop")],
        "usage" => Dict("prompt_tokens" => 5, "completion_tokens" => 7, "total_tokens" => 12))))
end

assistant_text(ev) = ev === nothing ? "" : string(something(get(ev.data, "content", ""), ""))

isolated_client(ctx, handler; env=Dict{String,String}()) =
    e2e_client(ctx; inprocess=false, request_handler=handler, env, start=false)
