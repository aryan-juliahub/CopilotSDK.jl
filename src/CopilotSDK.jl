"""
    CopilotSDK

Community, unofficial Julia port of the GitHub Copilot SDK. Drives a Copilot
runtime process over JSON-RPC (stdio) to run agent sessions with custom tools.
"""
module CopilotSDK

using JSON
using UUIDs

export CopilotClient, CopilotSession, SessionEvent, Tool, ToolInvocation, ToolResult,
       PermissionInvocation, RpcError, ConnectionClosedError, CopilotTimeoutError, SessionError,
       start!, stop!, ping, get_status, list_models, list_sessions, delete_session,
       create_session, resume_session, send, send_and_wait, on, abort, disconnect,
       define_tool, approve_all, rpc, on_lifecycle, on_notification, register_request_handler!

include("jsonrpc.jl")
include("types.jl")
include("client.jl")
include("session.jl")

end
