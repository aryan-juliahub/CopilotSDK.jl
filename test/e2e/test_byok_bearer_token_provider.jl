# Port of upstream python/e2e/test_byok_bearer_token_provider_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_byok_bearer_token_provider
using Test, CopilotSDK, ..E2E
include(joinpath(@__DIR__, "copilot_request_helpers.jl"))

const PRIMARY_BASE_URL = "https://byok-endpoint.invalid/v1"
const RED_HOST = "byok-red.invalid"
const BLUE_HOST = "byok-blue.invalid"

struct CapturingHandler <: CopilotRequestHandler
    captures::Vector{Tuple{String,Union{Nothing,String}}}
end

host_of(url) = match(r"^[a-z]+://([^/:?]+)", lowercase(url))[1]
header(req, name) = (for (k, v) in req.headers; lowercase(k) == name && return first(v); end; nothing)

function CopilotSDK.send_request(h::CapturingHandler, req::CopilotHttpRequest)
    host = host_of(req.url)
    if endswith(host, ".invalid")
        push!(h.captures, (host, header(req, "authorization")))
        return json_response(404, Dict("error" => Dict("message" => "fake byok endpoint")))
    end
    return build_non_inference_response(req.url)
end

auth_headers(h) = [a for (_, a) in h.captures if a !== nothing]
auth_for_host(h, host) = (for (hh, a) in h.captures; hh == host && return a; end; nothing)

function run_turn(ctx, client, providers, models, selection, prompt)
    session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all,
                             model=selection, inference=(; providers, models))
    try
        send_and_wait(session, prompt; timeout=60)
    catch
    end
    try
        disconnect(session)
    catch
    end
end

openai(name, url, cb) = (; name, type="openai", wire_api="completions", base_url=url, bearer_token_provider=cb)

E2E.e2e_file("byok_bearer_token_provider") do ctx
    handler = CapturingHandler(Tuple{String,Union{Nothing,String}}[])
    fresh_client() = (empty!(handler.captures); c = isolated_client(ctx, handler); start!(c); c)
    models = [(; id="default", provider="mi", wire_model="byok-gpt-4o")]

    e2e_test(ctx, "applies_the_callbacks_token_as_the_authorization_header") do
        client = fresh_client()
        sentinel = "sentinel-bearer-token-abc123"
        calls = Ref(0)
        cb = args -> (calls[] += 1; sentinel)
        run_turn(ctx, client, [openai("mi", PRIMARY_BASE_URL, cb)], models, "mi/default", "What is 5+5?")
        @test "Bearer $sentinel" in auth_headers(handler)
        @test calls[] >= 1
    end

    e2e_test(ctx, "reacquires_a_fresh_token_for_each_request") do
        client = fresh_client()
        calls = Ref(0)
        cb = args -> (calls[] += 1; "rotating-token-$(calls[])")
        providers = [openai("mi", PRIMARY_BASE_URL, cb)]
        run_turn(ctx, client, providers, models, "mi/default", "What is 1+1?")
        run_turn(ctx, client, providers, models, "mi/default", "What is 2+2?")
        auths = auth_headers(handler)
        @test length(auths) >= 2
        if length(auths) >= 2
            @test occursin(r"^Bearer rotating-token-\d+$", auths[1])
            @test occursin(r"^Bearer rotating-token-\d+$", auths[2])
            @test auths[1] != auths[2]
        end
        @test calls[] >= 2
    end

    e2e_test(ctx, "dispatches_token_acquisition_per_provider") do
        client = fresh_client()
        tokens = Dict("red" => "token-for-red", "blue" => "token-for-blue")
        acquired = String[]
        seen_args = Any[]
        make(name) = args -> (push!(seen_args, (name, args)); push!(acquired, name); tokens[name])
        providers = [openai("red", "https://$RED_HOST/v1", make("red")),
                     openai("blue", "https://$BLUE_HOST/v1", make("blue"))]
        two = [(; id="default", provider="red", wire_model="byok-gpt-4o"),
               (; id="default", provider="blue", wire_model="byok-gpt-4o")]
        run_turn(ctx, client, providers, two, "red/default", "What is 3+3?")
        run_turn(ctx, client, providers, two, "blue/default", "What is 4+4?")
        @test auth_for_host(handler, RED_HOST) == "Bearer token-for-red"
        @test auth_for_host(handler, BLUE_HOST) == "Bearer token-for-blue"
        @test "red" in acquired
        @test "blue" in acquired
        @test all(a.provider_name == n && a.session_id isa String && !isempty(a.session_id) for (n, a) in seen_args)
    end
end
end
