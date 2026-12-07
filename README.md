# CopilotSDK.jl

[![CI](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml)

A Julia client for the GitHub Copilot agent runtime, ported from the
[Copilot SDK](https://github.com/microsoft/copilot-sdk). It hosts the runtime in-process (or as a child
process, or attaches to a server over TCP), talks JSON-RPC to it, and lets you run agent sessions with
your own Julia tools.

> **Community, unofficial.** This package is not affiliated with, endorsed by, or supported by
> GitHub or Microsoft. It is an independent port of the upstream SDK and covers a core subset
> of its API. Using it requires a Copilot runtime binary and a GitHub account with Copilot access.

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

### Anything else

`rpc(client, method, params)` and `rpc(session, method, params)` send any runtime method
and return the raw result. `register_request_handler!(client, method, f)` answers
runtime → client requests, and `on_notification(f, client, method)` observes notifications.

## API

| Area | Functions |
| --- | --- |
| Client | `CopilotClient`, `start!`, `stop!`, `force_stop!`, `ping`, `get_status`, `list_models`, `list_sessions`, `delete_session`, `on_lifecycle`, `runtime_port`, `runtime_stderr` |
| Transports | `for_inprocess`, `for_spawned_stdio`, `for_spawned_tcp`, `for_tcp`, `for_default`, `download_runtime` |
| Sessions | `create_session`, `resume_session`, `send`, `send_and_wait`, `on`, `abort`, `disconnect` |
| Tools | `Tool`, `define_tool`, `ToolInvocation`, `ToolResult` |
| Permissions | `approve_all`, `PermissionInvocation` |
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
