# CopilotSDK.jl

[![CI](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/aryan-juliahub/CopilotSDK.jl/actions/workflows/CI.yml)

A Julia client for the GitHub Copilot agent runtime, ported from the
[Copilot SDK](https://github.com/microsoft/copilot-sdk). It starts the runtime as a child process, talks
JSON-RPC to it over stdio, and lets you run agent sessions with your own Julia tools.

> **Community, unofficial.** This package is not affiliated with, endorsed by, or supported by
> GitHub or Microsoft. It is an independent port of the upstream SDK and covers a core subset
> of its API. Using it requires a Copilot runtime binary and a GitHub account with Copilot access.

## Install

```julia
using Pkg
Pkg.add(url="https://github.com/aryan-juliahub/CopilotSDK.jl")
```

You also need the Copilot runtime binary. Point the SDK at it with `COPILOT_CLI_PATH`
or the `cli_path` keyword.

## Quickstart

```julia
using CopilotSDK

client = CopilotClient()          # uses ENV["COPILOT_CLI_PATH"]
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
| Client | `CopilotClient`, `start!`, `stop!`, `ping`, `get_status`, `list_models`, `list_sessions`, `delete_session`, `on_lifecycle` |
| Sessions | `create_session`, `resume_session`, `send`, `send_and_wait`, `on`, `abort`, `disconnect` |
| Tools | `Tool`, `define_tool`, `ToolInvocation`, `ToolResult` |
| Permissions | `approve_all`, `PermissionInvocation` |
| Typed API | `ServerRpc`, `SessionRpc`, `Rpc`, `Events`, `to_dict`, `from_dict`, `isknown` |
| Escape hatches | `rpc`, `register_request_handler!`, `on_notification` |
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

The unit tests run against an in-process mock runtime and need no binary. Set
`COPILOT_CLI_PATH` to also run the end-to-end test against a real runtime. It uses
your stored login, or `COPILOT_SDK_E2E_GITHUB_TOKEN` if set, and `COPILOT_SDK_E2E_MODEL`
to choose a model.

## License

MIT. See [LICENSE](LICENSE).
