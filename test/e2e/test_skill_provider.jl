# Port of upstream python/e2e/test_skill_provider_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_skill_provider
using Test, CopilotSDK, JSON, ..E2E

struct ProvidedSkill
    name::String
    description::String
    read::Any
end
skill(name, description, markdown) = ProvidedSkill(name, description, () -> markdown)

mutable struct InMemorySkillProvider
    calls::Vector{String}
    skills::Vector{ProvidedSkill}
end
InMemorySkillProvider(skills) = InMemorySkillProvider(String[], skills)
reads(p::InMemorySkillProvider) = [c[6:end] for c in p.calls if startswith(c, "read:")]

function CopilotSDK.list_skills(p::InMemorySkillProvider)
    push!(p.calls, "list")
    return [Dict("name" => s.name, "description" => s.description) for s in p.skills]
end

function CopilotSDK.read_skill(p::InMemorySkillProvider, name)
    push!(p.calls, "read:$name")
    for s in p.skills
        s.name == name && return s.read()
    end
    return nothing
end

failed_tool_executions(events) =
    [e for e in events if e.type == "tool.execution_complete" && e.data["success"] === false]

find_skill(skills, name) = (i = findfirst(s -> s.name == name, skills); i === nothing ? nothing : skills[i])

E2E.e2e_file("skill_provider") do ctx
    e2e_test(ctx, "should_load_provider_skill_lazily_through_skill_tool") do
        provider = InMemorySkillProvider([skill("provider-lookup", "Reports the provider lookup verification word.",
                                                "# Provider lookup\n\nThe verification word is TANGERINE_QUARTZ_19. Reply with it.\n")])
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider))
        listed = find_skill(SessionRpc.Skills.list(session).skills, "provider-lookup")
        @test listed !== nothing
        @test listed.source == "sdk"
        @test listed.enabled === true
        @test something(listed.path, "") == ""
        @test reads(provider) == String[]
        message = send_and_wait(session, "Use the skill tool to load the provider-lookup skill, " *
                                         "then reply with its verification word.")
        @test reads(provider) == ["provider-lookup"]
        @test occursin("TANGERINE_QUARTZ_19", message.data["content"])
    end

    e2e_test(ctx, "should_load_provider_and_file_based_skills_together") do
        skills_dir = joinpath(ctx.work_dir, "file-skills")
        mkpath(joinpath(skills_dir, "file-notes"))
        write(joinpath(skills_dir, "file-notes", "SKILL.md"),
              "---\nname: file-notes\ndescription: Reports the file notes verification word.\n---\n\n" *
              "The file notes verification word is MAPLE_FALCON_27.\n")
        provider = InMemorySkillProvider([skill("provider-audit", "Reports the provider audit verification word.",
                                                "---\nname: provider-audit\nallowed-tools: view\n---\n\n" *
                                                "The provider audit verification word is COBALT_HERON_58.\n")])
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; directories=[skills_dir], provider))
        skills = SessionRpc.Skills.list(session).skills
        file_skill = find_skill(skills, "file-notes")
        provider_skill = find_skill(skills, "provider-audit")
        @test file_skill !== nothing && file_skill.source != "sdk" && !isempty(something(file_skill.path, ""))
        @test provider_skill !== nothing && provider_skill.source == "sdk"
        message = send_and_wait(session, "Use the skill tool to load the file-notes skill and the " *
                                         "provider-audit skill, then reply with both verification words.")
        @test reads(provider) == ["provider-audit"]
        @test occursin("MAPLE_FALCON_27", message.data["content"])
        @test occursin("COBALT_HERON_58", message.data["content"])
    end

    e2e_test(ctx, "should_rebind_skill_provider_on_resume") do
        original = InMemorySkillProvider([skill("rebind-check", "Reports the rebind verification word.",
                                                "The rebind verification word is AMBER_ALPHA_11.\n")])
        replacement = InMemorySkillProvider([skill("rebind-check", "Reports the rebind verification word.",
                                                   "The rebind verification word is BRONZE_BETA_22.\n")])
        first = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider=original))
        sid = first.session_id
        send_and_wait(first, "Without using any tools or skills, reply with exactly REBIND_READY.")
        disconnect(first)
        @test reads(original) == String[]
        before = length(original.calls)
        session = resume_session(ctx.client, sid; on_permission_request=approve_all, skills=(; provider=replacement))
        message = send_and_wait(session, "Use the skill tool to load the rebind-check skill, " *
                                         "then reply with its verification word.")
        @test reads(replacement) == ["rebind-check"]
        @test length(original.calls) == before
        @test occursin("BRONZE_BETA_22", message.data["content"])
        @test !occursin("AMBER_ALPHA_11", message.data["content"])
    end

    e2e_test(ctx, "should_report_provider_read_failure_without_leaking_details") do
        secret = "PROVIDER_SECRET_7F3A9C"
        provider = InMemorySkillProvider([ProvidedSkill("broken-lookup", "Reports the broken lookup verification word.",
                                                        () -> error("database unavailable: $secret"))])
        events = SessionEvent[]
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider),
                              on_event=ev -> push!(events, ev))
        message = send_and_wait(session, "Use the skill tool to load the broken-lookup skill. " *
                                         "If loading fails, reply with exactly LOAD_FAILED.")
        @test "broken-lookup" in reads(provider)
        @test length(failed_tool_executions(events)) == 1
        @test !occursin(secret, JSON.json([e.raw for e in events]))
        @test occursin("LOAD_FAILED", message.data["content"])
    end

    e2e_test(ctx, "should_report_missing_provider_skill_as_not_found") do
        provider = InMemorySkillProvider([ProvidedSkill("vanished-lookup", "Reports the vanished lookup verification word.",
                                                        () -> nothing)])
        events = SessionEvent[]
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider),
                              on_event=ev -> push!(events, ev))
        message = send_and_wait(session, "Use the skill tool to load the vanished-lookup skill. " *
                                         "If loading fails, reply with exactly LOAD_FAILED.")
        @test "vanished-lookup" in reads(provider)
        failures = failed_tool_executions(events)
        @test length(failures) == 1
        if length(failures) == 1
            err = failures[1].data["error"]
            @test err !== nothing && occursin("not found", lowercase(string(err["message"])))
        end
        @test occursin("LOAD_FAILED", message.data["content"])
    end

    e2e_test(ctx, "should_keep_provider_dormant_when_skills_disabled") do
        provider = InMemorySkillProvider([skill("dormant-lookup", "Never listed.", "Never read.\n")])
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; enabled=false, provider))
        SessionRpc.Skills.ensure_loaded(session)
        skills = SessionRpc.Skills.list(session).skills
        @test isempty(filter(s -> s.source == "sdk", skills))
        @test isempty(provider.calls)
    end

    e2e_test(ctx, "should_unbind_provider_when_resumed_without_one") do
        provider = InMemorySkillProvider([skill("unbound-lookup", "Reports the unbound lookup word.", "Unbound.\n")])
        first = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider))
        @test any(s -> s.name == "unbound-lookup", SessionRpc.Skills.list(first).skills)
        before = length(provider.calls)
        session = resume_session(ctx.client, first.session_id; on_permission_request=approve_all)
        SessionRpc.Skills.reload(session)
        skills = SessionRpc.Skills.list(session).skills
        @test isempty(filter(s -> s.source == "sdk", skills))
        @test length(provider.calls) == before
    end

    e2e_test(ctx, "should_cancel_a_blocked_provider_call_when_the_session_disconnects") do
        entered = Base.Event()
        cancelled = Ref(false)
        provider = (; list_skills=() -> begin
                        notify(entered)
                        deadline = time() + 60
                        while !request_cancelled() && time() < deadline
                            sleep(0.05)
                        end
                        cancelled[] = request_cancelled()
                        Any[]
                    end, read_skill=name -> nothing)
        session = e2e_session(ctx; on_permission_request=approve_all, skills=(; provider))
        listing = Threads.@spawn try
            SessionRpc.Skills.list(session; timeout=30)
        catch err
            err
        end
        @test timedwait(() -> entered.set, 30.0) == :ok
        disconnect(session)
        @test timedwait(() -> cancelled[], 10.0) == :ok
        timedwait(() -> istaskdone(listing), 30.0)
    end

    e2e_test(ctx, "should_reject_skill_provider_for_cloud_sessions") do
        provider = InMemorySkillProvider([skill("cloud-lookup", "Never listed.", "Never read.\n")])
        err = try
            e2e_session(ctx; on_permission_request=approve_all, cloud=Dict{String,Any}(), skills=(; provider))
            nothing
        catch e
            e
        end
        @test err isa ArgumentError && occursin("Skill providers are not supported for cloud sessions.", sprint(showerror, err))
        @test isempty(provider.calls)
    end
end
end
