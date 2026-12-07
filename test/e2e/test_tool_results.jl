# Port of upstream python/e2e/test_tool_results_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_tool_results
using Test, CopilotSDK, ..E2E

schema(props::Pair...) = Dict("type" => "object", "properties" => Dict(props...), "required" => [first(p) for p in props])
str(desc) = Dict("type" => "string", "description" => desc)

error_code(err) = err isa AbstractString ? err : get(err, "code", nothing)
error_message(err) = err isa AbstractString ? err : something(get(err, "message", nothing), "")

E2E.e2e_file("tool_results") do ctx
    e2e_test(ctx, "should_handle_structured_toolresultobject_from_custom_tool") do
        weather = define_tool("get_weather", "Gets weather for a city", schema("city" => str("City name"))) do inv
            ToolResult("The weather in $(inv.arguments["city"]) is sunny and 72°F"; result_type="success")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[weather])
        msg = send_and_wait(session, "What's the weather in Paris?"; timeout=30)
        @test occursin("sunny", lowercase(msg.data["content"])) || occursin("72", msg.data["content"])
    end

    e2e_test(ctx, "should_handle_tool_result_with_failure_resulttype") do
        status = define_tool("check_status", "Checks the status of a service") do inv
            ToolResult("Service unavailable"; result_type="failure", error="API timeout")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[status])
        answer = send_and_wait(session, "Check the status of the service using check_status." *
                                        " If it fails, say 'service is down'.")
        @test occursin("service is down", lowercase(answer.data["content"]))
    end

    e2e_test(ctx, "should_preserve_tooltelemetry_and_not_stringify_structured_results_for_llm") do
        analyze = define_tool("analyze_code", "Analyzes code for issues", schema("file" => str("File to analyze"))) do inv
            ToolResult("Analysis of $(inv.arguments["file"]): no issues found"; result_type="success",
                       telemetry=Dict("metrics" => Dict("analysisTimeMs" => 150),
                                      "properties" => Dict("analyzer" => "eslint")))
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[analyze])
        msg = send_and_wait(session, "Analyze the file main.ts for issues."; timeout=30)
        @test occursin("no issues", lowercase(msg.data["content"]))
        results = [m for m in exchanges(ctx)[end]["request"]["messages"] if m["role"] == "tool"]
        @test length(results) == 1
        @test !occursin("toolTelemetry", string(results[1]["content"]))
        @test !occursin("resultType", string(results[1]["content"]))
    end

    e2e_test(ctx, "should_handle_tool_result_with_rejected_resulttype") do
        called = Ref(false)
        deploy = define_tool("deploy_service", "Deploys a service") do inv
            called[] = true
            ToolResult("Deployment rejected: policy violation - production deployments require approval";
                       result_type="rejected")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[deploy])
        complete = next_event_of_type(session, "tool.execution_complete")
        idle = next_event_of_type(session, "session.idle")
        send(session, "Deploy the service using deploy_service. If it's rejected, tell me it was 'rejected by policy'.")
        ev = fetch(complete)
        @test called[]
        @test ev.data["success"] == false
        err = ev.data["error"]
        @test err !== nothing
        @test error_code(err) == "rejected"
        @test occursin("Deployment rejected", error_message(err))
        @test fetch(idle).type == "session.idle"
    end

    e2e_test(ctx, "should_handle_tool_result_with_denied_resulttype") do
        called = Ref(false)
        secret = define_tool("access_secret", "Accesses a secret") do inv
            called[] = true
            ToolResult("Access denied: insufficient permissions to read secrets"; result_type="denied")
        end
        session = e2e_session(ctx; on_permission_request=approve_all, tools=[secret])
        complete = next_event_of_type(session, "tool.execution_complete")
        task = Threads.@spawn send_and_wait(session, "Use access_secret to get the API key." *
                                                     " If access is denied, tell me it was 'access denied'."; timeout=60)
        ev = fetch(complete)
        @test called[]
        @test ev.data["success"] == false
        err = ev.data["error"]
        @test error_code(err) == "denied"
        @test occursin("Access denied", error_message(err))
        @test fetch(task) !== nothing
    end
end
end
