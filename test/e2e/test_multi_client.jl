# Port of upstream python/e2e/test_multi_client_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_multi_client
using Test, CopilotSDK, ..E2E

const TOKEN = "jl-tcp-shared-test-token"

tool1(f, name, description, param, pdesc) = define_tool(name, description,
    Dict("type" => "object", "properties" => Dict(param => Dict("type" => "string", "description" => pdesc)),
         "required" => [param])) do inv
    f(inv.arguments[param])
end

event_of(session, type) = next_event(ev -> ev.type == type, session; timeout=60)

E2E.e2e_file("multi_client"; client=false) do ctx
    client1 = CopilotClient(; runtime=for_spawned_tcp(; path=ctx.cli_path, connection_token=TOKEN,
                                                        env=E2E.runtime_env(ctx), working_directory=ctx.work_dir,
                                                        base_directory=ctx.home_dir),
                            github_token=DEFAULT_GITHUB_TOKEN, request_timeout=120)
    ctx.client = client1
    start!(client1)
    port = runtime_port(client1)
    client2 = Ref(CopilotClient(; runtime=for_tcp("localhost", port; connection_token=TOKEN), request_timeout=120))
    try
        e2e_test(ctx, "both_clients_see_tool_request_and_completion_events") do
            magic = tool1(seed -> "MAGIC_$(seed)_42", "magic_number", "Returns a magic number", "seed", "A seed value")
            s1 = e2e_session(ctx; on_permission_request=approve_all, tools=[magic])
            s2 = resume_session(client2[], s1.session_id; on_permission_request=approve_all)
            waiters = [event_of(s1, "external_tool.requested"), event_of(s2, "external_tool.requested"),
                       event_of(s1, "external_tool.completed"), event_of(s2, "external_tool.completed")]
            response = send_and_wait(s1, "Use the magic_number tool with seed 'hello' and tell me the result"; timeout=30)
            @test occursin("MAGIC_hello_42", something(response.data["content"], ""))
            @test all(w -> fetch(w) isa SessionEvent, waiters)
            disconnect(s2)
        end

        e2e_test(ctx, "one_client_approves_permission_and_both_see_the_result") do
            requests = Any[]
            s1 = e2e_session(ctx; on_permission_request=(r, _) -> (push!(requests, r); Dict("kind" => "approve-once")))
            s2 = resume_session(client2[], s1.session_id; on_permission_request=(r, _) -> nothing)
            r1, r2 = event_of(s1, "permission.requested"), event_of(s2, "permission.requested")
            c1, c2 = event_of(s1, "permission.completed"), event_of(s2, "permission.completed")
            response = send_and_wait(s1, "Create a file called hello.txt containing the text 'hello world'"; timeout=10)
            @test !isempty(something(response.data["content"], ""))
            @test !isempty(requests)
            fetch(r1); fetch(r2)
            for ev in (fetch(c1), fetch(c2))
                @test ev.data["result"]["kind"] == "approved"
            end
            disconnect(s2)
        end

        e2e_test(ctx, "one_client_rejects_permission_and_both_see_the_result") do
            s1 = e2e_session(ctx; on_permission_request=(r, _) -> Dict("kind" => "reject"))
            s2 = resume_session(client2[], s1.session_id; on_permission_request=(r, _) -> nothing)
            r1, r2 = event_of(s1, "permission.requested"), event_of(s2, "permission.requested")
            c1, c2 = event_of(s1, "permission.completed"), event_of(s2, "permission.completed")
            idle = event_of(s1, "session.idle")
            file = write_work_file(ctx, "protected.txt", "protected content")
            send(s1, "Edit protected.txt and replace 'protected' with 'hacked'.")
            fetch(r1); fetch(r2)
            for ev in (fetch(c1), fetch(c2))
                @test ev.data["result"]["kind"] == "denied-interactively-by-user"
            end
            @test fetch(idle).type == "session.idle"
            @test read(file, String) == "protected content"
            disconnect(s2)
        end

        e2e_test(ctx, "two_clients_register_different_tools_and_agent_uses_both") do
            city = tool1(c -> "CITY_FOR_$c", "city_lookup", "Returns a city name for a given country code",
                         "countryCode", "A two-letter country code")
            currency = tool1(c -> "CURRENCY_FOR_$c", "currency_lookup", "Returns a currency for a given country code",
                             "countryCode", "A two-letter country code")
            s1 = e2e_session(ctx; on_permission_request=approve_all, tools=[city])
            s2 = resume_session(client2[], s1.session_id; on_permission_request=approve_all, tools=[currency])
            r1 = send_and_wait(s1, "Use the city_lookup tool with countryCode 'US' and tell me the result."; timeout=10)
            @test occursin("CITY_FOR_US", something(r1.data["content"], ""))
            r2 = send_and_wait(s1, "Now use the currency_lookup tool with countryCode 'US' and tell me the result."; timeout=10)
            @test occursin("CURRENCY_FOR_US", something(r2.data["content"], ""))
            disconnect(s2)
        end

        e2e_test(ctx, "disconnecting_client_removes_its_tools") do
            stable = tool1(i -> "STABLE_$i", "stable_tool", "A tool that persists across disconnects", "input", "Input value")
            ephemeral = tool1(i -> "EPHEMERAL_$i", "ephemeral_tool",
                              "A tool that will disappear when its client disconnects", "input", "Input value")
            s1 = e2e_session(ctx; on_permission_request=approve_all, tools=[stable])
            resume_session(client2[], s1.session_id; on_permission_request=approve_all, tools=[ephemeral])
            a = send_and_wait(s1, "Use the stable_tool with input 'test1' and tell me the result."; timeout=10)
            @test occursin("STABLE_test1", something(a.data["content"], ""))
            b = send_and_wait(s1, "Use the ephemeral_tool with input 'test2' and tell me the result."; timeout=10)
            @test occursin("EPHEMERAL_test2", something(b.data["content"], ""))
            force_stop!(client2[])
            sleep(0.5)
            client2[] = CopilotClient(; runtime=for_tcp("localhost", port; connection_token=TOKEN), request_timeout=120)
            after = send_and_wait(s1, "Use the stable_tool with input 'still_here'. Also try using ephemeral_tool if it is available.";
                                  timeout=10)
            @test occursin("STABLE_still_here", something(after.data["content"], ""))
            @test !occursin("EPHEMERAL_", something(after.data["content"], ""))
        end
    finally
        try force_stop!(client2[]) catch end
    end
end
end
