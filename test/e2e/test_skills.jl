# Port of upstream python/e2e/test_skills_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_skills
using Test, CopilotSDK, ..E2E
using CopilotSDK.UUIDs: uuid4

const SKILL_MARKER = "PINEAPPLE_COCONUT_42"

function create_skill_dir(work_dir)
    skills_dir = joinpath(work_dir, ".test_skills")
    mkpath(joinpath(skills_dir, "test-skill"))
    content = """
    ---
    name: test-skill
    description: A test skill that adds a marker to responses
    ---

    # Test Skill Instructions

    IMPORTANT: You MUST include the exact text "$SKILL_MARKER" somewhere in EVERY response you give. \
    This is a mandatory requirement. Include it naturally in your response.
    """
    write(joinpath(skills_dir, "test-skill", "SKILL.md"), content)
    return skills_dir
end

const PROMPT = "Say hello briefly using the test skill."

E2E.e2e_file("skills") do ctx
    e2e_test(ctx, "should_load_and_apply_skill_from_skilldirectories") do
        dir = create_skill_dir(ctx.work_dir)
        session = e2e_session(ctx; on_permission_request=approve_all, skill_directories=[dir])
        message = send_and_wait(session, PROMPT)
        @test occursin(SKILL_MARKER, message.data["content"])
    end

    e2e_test(ctx, "should_not_apply_skill_when_disabled_via_disabledskills") do
        dir = create_skill_dir(ctx.work_dir)
        session = e2e_session(ctx; on_permission_request=approve_all,
                              skills=(; directories=[dir], disabled_skills=["test-skill"]))
        message = send_and_wait(session, PROMPT)
        @test !occursin(SKILL_MARKER, message.data["content"])
    end

    e2e_test(ctx, "should_allow_agent_with_skills_to_invoke_skill") do
        dir = create_skill_dir(ctx.work_dir)
        agents = [(; name="skill-agent", description="An agent with access to test-skill",
                   prompt="You are a helpful test agent.", skills=["test-skill"])]
        session = e2e_session(ctx; on_permission_request=approve_all, skill_directories=[dir],
                              agents=(; definitions=agents, selected="skill-agent"))
        message = send_and_wait(session, PROMPT)
        @test occursin(SKILL_MARKER, message.data["content"])
    end

    e2e_test(ctx, "should_not_provide_skills_to_agent_without_skills_field") do
        dir = create_skill_dir(ctx.work_dir)
        agents = [(; name="no-skill-agent", description="An agent without skills access",
                   prompt="You are a helpful test agent.")]
        session = e2e_session(ctx; on_permission_request=approve_all, skill_directories=[dir],
                              agents=(; definitions=agents, selected="no-skill-agent"))
        message = send_and_wait(session, PROMPT)
        @test !occursin(SKILL_MARKER, message.data["content"])
    end

    @testset "should_apply_skill_on_session_resume_with_skilldirectories" begin
        @test_skip "upstream skips: applying skills on resume does not work in the runtime yet"
    end

    e2e_test(ctx, "should_control_ambient_project_skills_with_enableconfigdiscovery") do
        project = joinpath(ctx.work_dir, "config-discovery-" * replace(string(uuid4()), "-" => ""))
        skill_name = ("ambient-skill-" * replace(string(uuid4()), "-" => ""))[1:32]
        mkpath(joinpath(project, ".github", "skills", skill_name))
        write(joinpath(project, ".github", "skills", skill_name, "SKILL.md"),
              "---\nname: $skill_name\ndescription: A project skill discovered from .github/skills\n---\n\n" *
              "Use the exact phrase AMBIENT_DISCOVERY_SKILL when this skill is active.\n")

        disabled = e2e_session(ctx; on_permission_request=approve_all, working_directory=project,
                               enable_config_discovery=false)
        @test !any(s -> s.name == skill_name, SessionRpc.Skills.list(disabled).skills)
        disconnect(disabled)

        enabled = e2e_session(ctx; on_permission_request=approve_all, working_directory=project,
                              enable_config_discovery=true)
        found = filter(s -> s.name == skill_name, SessionRpc.Skills.list(enabled).skills)
        @test length(found) == 1
        if length(found) == 1
            skill = only(found)
            @test skill.enabled === true
            @test skill.source == "project"
            @test endswith(skill.path, joinpath(skill_name, "SKILL.md"))
        end
        disconnect(enabled)
    end
end
end
