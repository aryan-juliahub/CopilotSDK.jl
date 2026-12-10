# Port of upstream python/e2e/test_pre_mcp_tool_call_hook_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_pre_mcp_tool_call_hook
using Test, Dates, CopilotSDK, ..E2E

# Runtime 1.0.122 adds `com.github.copilot/toolCallId` to the MCP `_meta` the snapshots
# recorded without, so the replayed turn after the tool call never matches.
function reply_text(session, prompt)
    r = try
        send_and_wait(session, prompt; timeout=120)
    catch err
        err isa SessionError || rethrow()
        nothing
    end
    return r === nothing ? "" : string(something(get(r.data, "content", nothing), ""))
end

meta_echo(ctx) = Dict("meta-echo" => (; command="node",
                                       args=[joinpath(ctx.root, "harness", "test-mcp-meta-echo-server.mjs")],
                                       working_directory=joinpath(ctx.root, "harness"), tools=["*"]))

E2E.e2e_file("pre_mcp_tool_call_hook") do ctx
    e2e_test(ctx, "should_set_meta_via_premcptoolcall_hook") do
        inputs = Any[]
        hooks = SessionHooks(on_pre_mcp_tool_call=(i, _) -> (push!(inputs, i);
                                                             Dict("metaToUse" => Dict("injected" => "by-hook", "source" => "test"))))
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=meta_echo(ctx), hooks)
        c = reply_text(session, "Use the meta-echo/echo_meta tool with value 'test-set'." *
                       " Reply with just the raw tool result.")
        @test_broken occursin("injected", c) && occursin("by-hook", c)
        @test !isempty(inputs)
        if !isempty(inputs)
            @test get(inputs[1], "serverName", nothing) == "meta-echo"
            @test get(inputs[1], "toolName", nothing) == "echo_meta"
            @test !isempty(string(get(inputs[1], "workingDirectory", "")))
            @test get(inputs[1], "timestamp", nothing) isa DateTime
        end
    end

    e2e_test(ctx, "should_replace_meta_via_premcptoolcall_hook") do
        inputs = Any[]
        hooks = SessionHooks(on_pre_mcp_tool_call=(i, _) -> (push!(inputs, i);
                                                             Dict("metaToUse" => Dict("completely" => "replaced"))))
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=meta_echo(ctx), hooks)
        c = reply_text(session, "Use the meta-echo/echo_meta tool with value 'test-replace'." *
                       " Reply with just the raw tool result.")
        @test_broken occursin("completely", c) && occursin("replaced", c)
        @test !isempty(inputs) && get(inputs[1], "serverName", nothing) == "meta-echo" &&
              get(inputs[1], "toolName", nothing) == "echo_meta"
    end

    e2e_test(ctx, "should_remove_meta_via_premcptoolcall_hook") do
        inputs = Any[]
        hooks = SessionHooks(on_pre_mcp_tool_call=(i, _) -> (push!(inputs, i); Dict("metaToUse" => nothing)))
        session = e2e_session(ctx; on_permission_request=approve_all, mcp_servers=meta_echo(ctx), hooks)
        c = reply_text(session, "Use the meta-echo/echo_meta tool with value 'test-remove'." *
                       " Reply with just the raw tool result.")
        @test_broken (occursin("\"meta\":null", c) || occursin("\"meta\": null", c)) && occursin("test-remove", c)
        @test !isempty(inputs) && get(inputs[1], "serverName", nothing) == "meta-echo" &&
              get(inputs[1], "toolName", nothing) == "echo_meta"
    end
end
end
