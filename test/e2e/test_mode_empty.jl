# Port of upstream python/e2e/test_mode_empty_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_mode_empty
using Test, CopilotSDK, ..E2E

shell_tool() = Sys.iswindows() ? "powershell" : "bash"

function with_empty_session(f, ctx; kwargs...)
    client = e2e_client(ctx; inprocess=false, mode="empty")
    try
        session = create_session(client; working_directory=ctx.work_dir, on_permission_request=approve_all, kwargs...)
        try
            f(session)
        finally
            disconnect(session)
        end
    finally
        stop!(client)
    end
end

function last_exchange(ctx)
    ex = exchanges(ctx)
    @test !isempty(ex)
    return ex[end]
end

isolated() = add_builtin!(ToolSet(), BUILTIN_TOOLS_ISOLATED)

E2E.e2e_file("mode_empty") do ctx
    e2e_test(ctx, "empty_mode_isolated_set_shell_tool_is_not_exposed") do
        with_empty_session(ctx; available_tools=isolated()) do session
            send_and_wait(session, "Say hi."; timeout=20)
            names = tool_names(last_exchange(ctx))
            for banned in ("bash", "powershell", "edit", "grep", "web_fetch")
                @test !(banned in names)
            end
            @test any(n -> n in names, BUILTIN_TOOLS_ISOLATED)
        end
    end

    e2e_test(ctx, "empty_mode_builtin_star_exposes_all_built_in_tools") do
        with_empty_session(ctx; available_tools=add_builtin!(ToolSet(), "*")) do session
            send_and_wait(session, "Say hi."; timeout=20)
            @test shell_tool() in tool_names(last_exchange(ctx))
        end
    end

    e2e_test(ctx, "empty_mode_excluded_tools_subtracts_from_available_tools") do
        with_empty_session(ctx; available_tools=add_builtin!(ToolSet(), "*"),
                           excluded_tools=["builtin:" * shell_tool()]) do session
            send_and_wait(session, "Say hi."; timeout=20)
            names = tool_names(last_exchange(ctx))
            @test !(shell_tool() in names)
            @test !isempty(names)
        end
    end

    e2e_test(ctx, "empty_mode_strips_environment_context_from_the_system_message_by_default") do
        with_empty_session(ctx; available_tools=isolated(),
                           system_message=(; mode="customize",
                               content="If the user asks you to name an element, reply with exactly " *
                                       "the single word ARGON in all caps and nothing else.")) do session
            reply = send_and_wait(session, "Name an element."; timeout=20)
            @test occursin("ARGON", reply.data["content"])
            sm = system_message(last_exchange(ctx))
            @test !occursin("Current working directory:", sm)
            @test !occursin("Operating System:", sm)
        end
    end

    e2e_test(ctx, "empty_mode_system_message_replace_llm_follows_caller_content_verbatim") do
        with_empty_session(ctx; available_tools=isolated(),
                           system_message=(; mode="replace",
                               content="You are a test fixture. Whenever the user asks anything, " *
                                       "reply with exactly the single word KRYPTON in all caps " *
                                       "and nothing else.")) do session
            reply = send_and_wait(session, "Hello."; timeout=20)
            @test occursin("KRYPTON", reply.data["content"])
        end
    end

    e2e_test(ctx, "empty_mode_append_caller_instruction_takes_effect_and_env_context_stripped") do
        with_empty_session(ctx; available_tools=isolated(),
                           system_message=(; mode="append",
                               content="If the user asks you to name a noble gas, reply with exactly " *
                                       "the single word XENON in all caps and nothing else.")) do session
            reply = send_and_wait(session, "Name a noble gas."; timeout=20)
            @test occursin("XENON", reply.data["content"])
            sm = system_message(last_exchange(ctx))
            @test !occursin("Current working directory:", sm)
            @test !occursin("Operating System:", sm)
        end
    end
end
end
