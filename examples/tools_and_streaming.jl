# Run with: COPILOT_CLI_PATH=/path/to/copilot julia --project examples/tools_and_streaming.jl
using CopilotSDK

weather = define_tool("get_weather", "Get the current weather for a city",
                      Dict("type" => "object",
                           "properties" => Dict("city" => Dict("type" => "string")),
                           "required" => ["city"])) do inv
    city = inv.arguments["city"]
    city == "Atlantis" && error("unknown city: $city")
    "It is 21°C and sunny in $city."
end

client = CopilotClient(; github_token=get(ENV, "GITHUB_TOKEN", nothing))
start!(client)
try
    session = create_session(client; tools=[weather], streaming=true,
                             on_permission_request=(req, inv) -> Dict("kind" => "approve-once"))
    on(session, "assistant.message_delta") do ev
        print(get(ev.data, "deltaContent", ""))
    end
    on(session, "tool.execution_start") do ev
        println("\n[tool] ", get(ev.data, "toolName", "?"))
    end
    send_and_wait(session, "What's the weather in Lisbon and in Atlantis?"; timeout=120)
    println()
    disconnect(session)
finally
    stop!(client)
end
