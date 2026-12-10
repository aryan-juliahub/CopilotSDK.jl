"""
    CopilotSDK

Community, unofficial Julia port of the GitHub Copilot SDK. Drives the Copilot
runtime over JSON-RPC (in-process, stdio or TCP) to run agent sessions with custom tools.
"""
module CopilotSDK

using Dates
using JSON
using UUIDs

export CopilotClient, CopilotSession, SessionEvent, Tool, ToolInvocation, ToolResult,
       PermissionInvocation, RpcError, ConnectionClosedError, CopilotTimeoutError, SessionError,
       start!, stop!, ping, get_status, list_models, list_sessions, delete_session,
       create_session, resume_session, send, send_and_wait, on, abort, disconnect,
       define_tool, approve_all, rpc, on_lifecycle, on_notification, register_request_handler!,
       Rpc, ServerRpc, SessionRpc, Events, LifecycleDiagnostics,
       CopilotObject, CopilotEnum, UnknownVariant, to_dict, from_dict, isknown,
       force_stop!, request_cancelled, runtime_port, runtime_stderr,
       RuntimeConnection, InProcessRuntimeConnection, SpawnedStdioRuntimeConnection,
       SpawnedTcpRuntimeConnection, TcpRuntimeConnection,
       for_inprocess, for_spawned_stdio, for_spawned_tcp, for_tcp, for_default,
       download_runtime, RUNTIME_VERSION,
       SessionHooks, CommandDefinition, CommandContext, Attributed, attributed, ToolBinaryResult,
       report_progress, ToolSet, add_builtin!, add_custom!, add_mcp!, BUILTIN_TOOLS_ISOLATED,
       list_skills, read_skill, TOOL_SEARCH_TOOL_NAME, send_and_wait_structured,
       set_model, set_auto_tier, set_fusion_tier, set_tools, get_messages, log_message, capabilities,
       ui_elicitation, ui_confirm, ui_select, ui_input, get_auth_status, get_session_metadata,
       get_last_session_id, get_foreground_session_id, set_foreground_session_id, SessionLifecycleEvent

include("jsonrpc.jl")
include("wire.jl")
include("generated/lifecycle_diagnostics.jl")
include("generated/session_events.jl")
include("types.jl")
include("ffi.jl")
include("runtime_download.jl")
include("transports.jl")
include("client.jl")
include("session.jl")
include("generated/rpc.jl")
include("options.jl")
include("callbacks.jl")
include("session_fs.jl")
include("host_providers.jl")
include("session_api.jl")
include("precompile.jl")

end
