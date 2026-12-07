# End-to-end tests against the real runtime and upstream's recorded model traffic.
# Run with COPILOT_SDK_E2E=1; COPILOT_SDK_E2E_FILTER=session,tools selects files.
using Test
using CopilotSDK

include("harness.jl")
using .E2E

const E2E_FILES = filter(f -> startswith(f, "test_") && endswith(f, ".jl"), readdir(@__DIR__))

@testset "E2E (replayed)" begin
    selected = split(get(ENV, "COPILOT_SDK_E2E_FILTER", ""), ',', keepempty=false)
    for file in E2E_FILES
        name = file[6:end-3]
        isempty(selected) || name in selected || continue
        include(joinpath(@__DIR__, file))
    end
end
