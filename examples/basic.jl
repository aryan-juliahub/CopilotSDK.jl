# Run with: COPILOT_CLI_PATH=/path/to/copilot julia --project examples/basic.jl
using CopilotSDK

client = CopilotClient()
start!(client)
try
    session = create_session(client; on_permission_request=approve_all)
    reply = send_and_wait(session, "What is 2 + 2? Answer with just the number.")
    println(reply === nothing ? "(no reply)" : reply.data["content"])
    disconnect(session)
finally
    stop!(client)
end
