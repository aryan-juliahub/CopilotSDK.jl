# Port of upstream python/e2e/test_multi_provider_registry_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_multi_provider_registry
using Test, CopilotSDK, ..E2E

function normalize_headers(headers)
    flat = Dict{String,String}()
    if headers isa AbstractVector
        for e in headers
            e isa AbstractDict || continue
            key = something(get(e, "name", nothing), get(e, "key", nothing), Some(nothing))
            key === nothing || (flat[lowercase(string(key))] = string(get(e, "value", "")))
        end
    elseif headers isa AbstractDict
        for (k, v) in headers
            flat[lowercase(string(k))] = v isa AbstractVector ? join(string.(v), ", ") : string(v)
        end
    end
    return flat
end

const REGISTRY_PROVIDERS = [
    (; name="alpha", type="openai", wire_api="completions", base_url="https://alpha.example.test/v1",
       api_key="alpha-secret", headers=Dict("X-Provider" => "alpha")),
    (; name="beta", type="anthropic", base_url="https://beta.example.test", bearer_token="beta-bearer",
       headers=Dict("X-Provider" => "beta")),
]
const REGISTRY_MODELS = [
    (; id="sonnet", provider="alpha", wire_model="byok-gpt-4o", max_prompt_tokens=111111),
    (; id="haiku", provider="alpha", wire_model="byok-gpt-4o-mini"),
    (; id="opus", provider="beta", wire_model="byok-claude-3-opus"),
    (; id="haiku", provider="beta", wire_model="byok-claude-3-haiku"),
]
const REGISTRY_AGENTS = [
    (; name="orchestrator", display_name="Orchestrator", description="Top-level planner.",
       prompt="Plan and delegate.", model="alpha/sonnet"),
    (; name="researcher", display_name="Researcher", description="Deep research subagent.",
       prompt="Research thoroughly.", model="beta/opus"),
    (; name="fast-helper", display_name="Fast Helper", description="Quick subagent.",
       prompt="Answer quickly.", model="alpha/haiku"),
    (; name="summarizer", display_name="Summarizer", description="Summarizing subagent.",
       prompt="Summarize.", model="beta/haiku"),
]

function assert_routing(ctx, selection, wire_model, provider_header)
    providers = [
        (; name="alpha", type="openai", wire_api="completions", base_url=ctx.proxy.url, api_key="alpha-secret",
           headers=Dict("X-Provider" => "alpha")),
        (; name="delta", type="openai", wire_api="completions", base_url=ctx.proxy.url, api_key="delta-secret",
           headers=Dict("X-Provider" => "delta")),
    ]
    models = [(; id="sonnet", provider="alpha", wire_model="byok-gpt-4o"),
              (; id="haiku", provider="alpha", wire_model="byok-gpt-4o-mini"),
              (; id="turbo", provider="delta", wire_model="byok-gpt-4-turbo")]
    session = e2e_session(ctx; on_permission_request=approve_all, model=selection,
                          inference=(; providers, models))
    send_and_wait(session, "What is 5+5?")
    ex = exchanges(ctx)
    @test length(ex) == 1
    exchange = ex[1]
    @test exchange["request"]["model"] == wire_model
    headers = normalize_headers(get(exchange, "requestHeaders", nothing))
    @test get(headers, "x-provider", nothing) == provider_header
    @test !isempty(get(headers, "authorization", ""))
end

E2E.e2e_file("multi_provider_registry") do ctx
    e2e_test(ctx, "should_register_multiple_providers_with_custom_agents_bound_to_their_models") do
        session = e2e_session(ctx; on_permission_request=approve_all,
                              inference=(; providers=REGISTRY_PROVIDERS, models=REGISTRY_MODELS),
                              custom_agents=REGISTRY_AGENTS)
        result = SessionRpc.Agent.list(session)
        @test result.agents !== nothing
        @test length(result.agents) == 4
        by_name = Dict(a.name => a for a in result.agents)
        @test by_name["orchestrator"].model == "alpha/sonnet"
        @test by_name["researcher"].model == "beta/opus"
        @test by_name["fast-helper"].model == "alpha/haiku"
        @test by_name["summarizer"].model == "beta/haiku"
        bound = [something(a.model, "") for a in result.agents]
        @test any(startswith("alpha/"), bound)
        @test any(startswith("beta/"), bound)
    end

    e2e_test(ctx, "should_route_alpha_sonnet_turn_to_its_provider_and_wire_model") do
        assert_routing(ctx, "alpha/sonnet", "byok-gpt-4o", "alpha")
    end
    e2e_test(ctx, "should_route_alpha_haiku_turn_to_its_provider_and_wire_model") do
        assert_routing(ctx, "alpha/haiku", "byok-gpt-4o-mini", "alpha")
    end
    e2e_test(ctx, "should_route_delta_turbo_turn_to_its_provider_and_wire_model") do
        assert_routing(ctx, "delta/turbo", "byok-gpt-4-turbo", "delta")
    end
end
end
