# CopilotSDK.jl

[![CI](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml)

A Julia client for the GitHub Copilot agent runtime, ported from the
[Copilot SDK](https://github.com/microsoft/copilot-sdk). It hosts the runtime in-process (or as a child
process, or attaches to a server over TCP), talks JSON-RPC to it, and lets you run agent sessions with
your own Julia tools.

> **Community, unofficial.** This package is not affiliated with, endorsed by, or supported by
> GitHub or Microsoft. It is an independent port of the upstream SDK and covers its
> session-level API (see [Not yet supported](#not-yet-supported) for the gaps). Using it requires a Copilot runtime binary and a GitHub account with Copilot access.

## Install

```julia
using Pkg
Pkg.add(url="https://github.com/aryan-juliahub/CopilotSDK.jl")
```

The SDK needs the Copilot runtime. On first use it downloads the pinned release
(`CopilotSDK.RUNTIME_VERSION`) for your platform from GitHub, checks it against a SHA-256
digest stored in this package, and caches it where the upstream SDKs do
(`~/Library/Caches/copilot-sdk`, `~/.cache/copilot-sdk` or `%LOCALAPPDATA%\copilot-sdk`).
Call `download_runtime()` to fetch it ahead of time. To use your own runtime instead, pass a
`path` to a spawned connection or set `COPILOT_CLI_PATH`.

## Quickstart

```julia
using CopilotSDK

client = CopilotClient()          # runtime hosted in this process
start!(client)

session = create_session(client; model="gpt-5", on_permission_request=approve_all)
reply = send_and_wait(session, "What is 2 + 2?")
println(reply.data["content"])

disconnect(session)
stop!(client)
```

### Custom tools

```julia
weather = define_tool("get_weather", "Get the weather for a city",
                      Dict("type" => "object",
                           "properties" => Dict("city" => Dict("type" => "string")),
                           "required" => ["city"])) do inv
    "Sunny in " * inv.arguments["city"]
end

session = create_session(client; tools=[weather], on_permission_request=approve_all)
send_and_wait(session, "What's the weather in Lisbon?")
```

A handler gets a `ToolInvocation` (`arguments`, `tool_name`, `tool_call_id`, `session_id`).
It can return a `String`, a `ToolResult`, `nothing`, or any JSON-serializable value. If it
throws, the exception message goes back to the model as the tool's error.

### Events and streaming

```julia
session = create_session(client; streaming=true, on_permission_request=approve_all)

on(session, "assistant.message_delta") do ev
    print(ev.data["deltaContent"])
end
unsubscribe = on(ev -> @info(ev.type), session)   # every event

send(session, "Write a haiku about Julia")         # returns a message id right away
```

### Permissions

`on_permission_request(request, invocation::PermissionInvocation)` decides each
permission prompt. `request` is the typed `Events.PermissionRequest` variant (e.g.
`request.kind`, or `request["kind"]` as with a `Dict`). Return `Dict("kind" => "approve-once")`, `Dict("kind" => "reject", "feedback" => "...")`,
`true`/`false`, or `nothing` to leave it unanswered. `approve_all` approves everything.
If the handler throws, the request is answered with `user-not-available`.
The invocation also carries `prompt_request`, `assisted_approval_assessment` and
`managed_settings_enabled`; `approve_all` refuses to run when managed settings are on.
`attributed(decision, ctx::Rpc.PermissionDecisionContext)` records who decided and where.

### Session options

`create_session`/`resume_session` take the upstream option groups as keywords, each a
`NamedTuple` (snake_case, sent as camelCase) or a `Dict{String}` (sent verbatim):
`permissions`, `inference`, `tools`, `interaction`, `hooks`, `mcp`, `agents`, `skills`,
`instructions`, `execution`, `state`, `github`, `events`, `canvases`, `filesystem`,
`experiments`, `git`, `plugins`, `extensions`, `policy`. The flat shorthands from earlier
versions (`tools=[...]`, `on_permission_request`, `streaming`, `mcp_servers`, ...) still work.
Unknown keywords throw an `ArgumentError`. See `?create_session` for every field.

```julia
session = create_session(client;
    model = "gpt-5",
    permissions = (; on_request = approve_all),
    tools = (; definitions = [weather], excluded_tools = ["web_fetch"]),
    mcp = (; servers = Dict("docs" => (; command = "docs-mcp", tools = ["*"]))),
    agents = (; definitions = [(; name = "reviewer", prompt = "Review code", description = "Reviews")]),
    system_message = (; mode = "customize",
                        sections = Dict("tone" => (; action = s -> s * "\nBe terse."))))
```

A function as a system-message section `action` is a transform: the runtime sends the
current text and uses what you return. With `mode="empty"` on the client, sessions start
with nothing enabled and `tools.available_tools` is required.

### Hooks

```julia
hooks = SessionHooks(
    on_pre_tool_use = (input, inv) -> input["toolName"] == "bash" ?
        Dict("permissionDecision" => "deny", "permissionDecisionReason" => "no shell") : nothing,
    on_session_start = (input, inv) -> @info("started", input["workingDirectory"]))
session = create_session(client; hooks, permissions = (; on_request = approve_all))
```

Every upstream hook is there: pre/post tool use (and failure), pre MCP tool call, prompt
submitted/transformed, session start/end, error, agent stop, subagent start/stop. Inputs
have `workingDirectory` and a `DateTime` `timestamp`; return a `Dict` or `nothing`.

### Interaction callbacks

Set in `interaction=(; ...)` unless noted. Each is `f(request, invocation)`.

| Callback | Answers |
| --- | --- |
| `on_user_input_request` | the `ask_user` tool; return a `String` or `Dict("answer" => ..., "wasFreeform" => ...)` |
| `on_elicitation_request` | MCP/agent forms; return `Dict("action" => "accept", "content" => ...)` |
| `on_exit_plan_mode_request` | leaving plan mode (approved by default) |
| `on_auto_mode_switch_request`, `auto_mode_recovery` | switching to Auto after a rate limit (`"no"` by default) |
| `on_shell_authentication_request` | shell credential prompts; cancelled ones are dropped |
| `commands=[CommandDefinition("deploy", ctx -> ...)]` | your own slash commands |
| `mcp=(; on_auth_request)` | MCP OAuth; return the token response or `nothing` |
| `skills=(; provider)` | skills from your code (`list_skills`, `read_skill`) |
| `state=(; memory=(; enabled=true, store_memory))` | stored memories |
| `github=(; token_provider)` | a per-session GitHub token |
| `inference=(; providers=[(; name, type, base_url, bearer_token_provider)])` | BYOK with refreshed bearer tokens |

You can also drive the UI yourself with `ui_confirm`, `ui_select`, `ui_input` and
`ui_elicitation` when `capabilities(session)["ui"]["elicitation"]` is true.

### Tools, again

`Tool` also takes `only_overrides_built_in_tool`, `defer`, `exposure`, `metadata`,
`is_terminal`, `namespace` and `idempotent`. A handler can call `report_progress(inv, msg)`,
read `inv.available_tools` (a snapshot for tool search), and return a `ToolResult` with
`binary_results`, `session_log` or `tool_references`. `ToolSet` builds the
`available_tools` list for empty mode (`add_builtin!`, `add_custom!`, `add_mcp!`), and
`set_tools(session, tools)` swaps your tools mid-session.

### Sending and session control

`send` takes `attachments`, `mode`, `agent_mode`, `response_schema`, `request_headers` and
more. `send_and_wait` uses the runtime's `session.sendAndWait` when available and falls back
to waiting on events. `send_and_wait_structured(session, prompt, schema)` returns the parsed
JSON object. `set_model`, `set_auto_tier` and `set_fusion_tier` switch models;
`get_messages` and `log_message` read and write the timeline.

Client-side: `get_auth_status`, `get_session_metadata`, `get_last_session_id`,
`get_foreground_session_id`/`set_foreground_session_id`, and `on_lifecycle(f, client,
"session.created")`, whose handler gets a `SessionLifecycleEvent`.

### Choosing a transport

```julia
CopilotClient()                                                  # in-process (the default)
CopilotClient(runtime=for_spawned_stdio())                       # child process over stdio
CopilotClient(runtime=for_spawned_stdio(path="/usr/local/bin/copilot"))
CopilotClient(runtime=for_spawned_tcp(port=0))                   # child process on a TCP port
CopilotClient(runtime=for_tcp("runtime.internal", 4321;          # attach to a running server
                              connection_token=ENV["COPILOT_CONNECTION_TOKEN"]))
```

In-process hosting loads the runtime's native library into Julia; a crash in the runtime
takes your process down with it. Pick a spawned connection when you need isolation, or set
`COPILOT_SDK_DEFAULT_CONNECTION=stdio` to change the default without touching code.

Owned connections take `base_directory` (sets `COPILOT_HOME`) and `session_idle_timeout`.
The client takes `mode` (`"coding-agent"` or `"empty"`), `github_token`, `log_level`,
`telemetry`, `client_info`, and `github_client_id`/`github_client_secret`. An attached
runtime is configured on its server, so it rejects the startup options.

`stop!(client)` detaches sessions and shuts the runtime down gracefully;
`force_stop!(client)` kills it at once. If the runtime exits, pending and later calls fail
with its exit code and stderr (`runtime_stderr(client)`) until you call `start!` again.

### Typed RPC methods and events

Every public runtime method has a typed wrapper, generated from the runtime's schemas and
grouped by namespace like upstream's `client.rpc.*` / `session.rpc.*`. Pass a request struct
from `Rpc`, or its fields as keywords:

```julia
models = ServerRpc.Models.list(client)                       # -> Rpc.ModelList
prompts = SessionRpc.Mcp.Prompts.list(session; server_name="docs")
prompts.prompts[1].name

SessionRpc.Tools.handle_pending_tool_call(session,
    Rpc.HandlePendingToolCallRequest(; request_id=id, result="done"))
```

Event payloads are typed too: `ev.data` is the struct from `Events` for the event's type
(`Events.AssistantMessageData` for `"assistant.message"`), so `ev.data.content` works. Every
generated struct also reads like the wire `Dict`, so `ev.data["content"]` and `get(ev.data, k, default)`
keep working. Unknown fields, enum values, union variants and event types are kept
rather than rejected, so a newer runtime does not break an older SDK; `isknown(x)` tells
you whether a value is one this version knows. `to_dict(x)` gives the wire form back, and
`from_dict(T, dict)` decodes one.

### Session storage on your side (SessionFs)

```julia
client = CopilotClient(session_fs = (; initial_working_directory = pwd(),
                                       session_state_path = "/state", conventions = "posix"))
session = create_session(client;
    state = (; create_session_fs_provider = s -> LocalSessionFsProvider("/data/" * s.session_id)),
    permissions = (; on_request = approve_all))
```

The runtime then reads and writes session state (events, checkpoints, workspace files)
through your provider instead of its own disk. Subtype `SessionFsProvider` and implement
the `fs_*` functions to store it elsewhere; range reads and SQLite calls are optional.

### Host integrations

`CopilotClient` also takes:

- `entra=EntraAuthConfig(; client_id, token_provider)`: Microsoft Entra sign-in, with the
  token supplied by your code.
- `installation_confirmation_handler=(req, ctx) -> "confirm"`: approve plugin/extension
  installs.
- `request_handler=f` (or a `CopilotRequestHandler` with `send_request`): see and rewrite
  the runtime's model HTTP calls; `forward_request` sends one unchanged.
- `on_list_models=() -> [...]`: answer `list_models` yourself.
- `on_github_telemetry=f`: receive forwarded telemetry.

Canvases (experimental): declare them with
`canvases=(; definitions=[CanvasDeclaration(...)], handler=h)` and implement
`on_canvas_open`, `on_canvas_close`, `on_canvas_action` for your `CanvasHandler`.
`open_canvases(session)` lists the open ones.

### Not yet supported

Host authentication handoff, cloud sessions with server-generated ids, WebSocket requests
through `request_handler`, extension launch providers, and the network callbacks.

### Anything else

`rpc(client, method, params)` and `rpc(session, method, params)` send any runtime method
and return the raw result. `register_request_handler!(client, method, f)` answers
runtime → client requests, and `on_notification(f, client, method)` observes notifications.

## API

| Area | Functions |
| --- | --- |
| Client | `CopilotClient`, `start!`, `stop!`, `force_stop!`, `ping`, `get_status`, `get_auth_status`, `list_models`, `list_sessions`, `delete_session`, `get_session_metadata`, `get_last_session_id`, `get_foreground_session_id`, `set_foreground_session_id`, `on_lifecycle`, `SessionLifecycleEvent`, `runtime_port`, `runtime_stderr` |
| Transports | `for_inprocess`, `for_spawned_stdio`, `for_spawned_tcp`, `for_tcp`, `for_default`, `download_runtime` |
| Sessions | `create_session`, `resume_session`, `send`, `send_and_wait`, `send_and_wait_structured`, `on`, `abort`, `disconnect`, `set_model`, `set_auto_tier`, `set_fusion_tier`, `get_messages`, `log_message`, `capabilities` |
| Hooks and callbacks | `SessionHooks`, `CommandDefinition`, `CommandContext`, `list_skills`, `read_skill`, `ui_confirm`, `ui_select`, `ui_input`, `ui_elicitation` |
| Tools | `Tool`, `define_tool`, `ToolInvocation`, `ToolResult`, `ToolBinaryResult`, `report_progress`, `set_tools`, `ToolSet`, `add_builtin!`, `add_custom!`, `add_mcp!`, `BUILTIN_TOOLS_ISOLATED`, `TOOL_SEARCH_TOOL_NAME` |
| Permissions | `approve_all`, `PermissionInvocation`, `Attributed`, `attributed` |
| SessionFs | `SessionFsProvider`, `LocalSessionFsProvider`, `fs_*` |
| Host | `EntraAuthConfig`, `CopilotRequestHandler`, `CopilotHttpRequest`, `CopilotHttpResponse`, `send_request`, `forward_request`, `CanvasHandler`, `CanvasDeclaration`, `CanvasError`, `on_canvas_open`, `on_canvas_close`, `on_canvas_action`, `open_canvases`, `to_saved_provider_configuration` |
| Typed API | `ServerRpc`, `SessionRpc`, `Rpc`, `Events`, `to_dict`, `from_dict`, `isknown` |
| Escape hatches | `rpc`, `register_request_handler!`, `request_cancelled`, `on_notification` |
| Errors | `RpcError`, `ConnectionClosedError`, `CopilotTimeoutError`, `SessionError` |

See the docstrings (`?create_session`) for every option, and [`examples/`](examples) for runnable scripts.

## Generated code

`src/generated/` is generated from the JSON schemas that ship with the Copilot runtime,
pinned in `gen/schemas.toml`. The schemas are under the runtime's license, so they are
downloaded rather than committed. To regenerate after bumping the pin:

```sh
julia --project=gen -e 'using Pkg; Pkg.instantiate()'
julia --project=gen gen/fetch_schemas.jl   # downloads the release, checks SHA-256, writes gen/schemas/
julia --project=gen gen/generate.jl
```

When `gen/schemas/` is present, the test suite also checks that regenerating produces no diff;
CI runs that check on every push.

## Testing

```sh
julia --project -e 'using Pkg; Pkg.test()'
```

The unit tests run against a mock runtime and fake runtime processes and need no binary.
Set `COPILOT_SDK_TEST_REAL_RUNTIME=1` to download the pinned runtime and check every
transport against it (no login needed). Set `COPILOT_CLI_PATH` to also run the end-to-end
agent test. It uses your stored login, or `COPILOT_SDK_E2E_GITHUB_TOKEN` if set, and
`COPILOT_SDK_E2E_MODEL` to choose a model.

## License

MIT. See [LICENSE](LICENSE).
