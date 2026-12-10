"""
    ToolSet()

Builder for source-qualified tool filters (`builtin:bash`, `mcp:*`, `custom:my_tool`), for
`tools=(; available_tools=..., excluded_tools=...)`. The runtime decides which source a
tool belongs to, so `add_builtin!(ts, "foo")` only matches a tool it registered as built-in.

```julia
ts = add_builtin!(ToolSet(), BUILTIN_TOOLS_ISOLATED) |> t -> add_mcp!(t, "*")
```
"""
struct ToolSet
    items::Vector{String}
end
ToolSet() = ToolSet(String[])

const _TOOL_NAME = r"^[a-zA-Z0-9_-]+$"

function _check_tool_name(kind, name::AbstractString)
    isempty(name) && throw(ArgumentError("invalid $kind tool name: must not be empty"))
    name == "*" || occursin(_TOOL_NAME, name) ||
        throw(ArgumentError("invalid $kind tool name $(repr(name)): tool names must match /^[a-zA-Z0-9_-]+\$/ or be \"*\""))
    return String(name)
end

"""
    add_builtin!(ts::ToolSet, name_or_names) -> ts

Add `builtin:<name>` patterns (`"*"` for every built-in).
"""
add_builtin!(ts::ToolSet, name::AbstractString) = (push!(ts.items, "builtin:" * _check_tool_name("builtin", name)); ts)
add_builtin!(ts::ToolSet, names) = (foreach(n -> add_builtin!(ts, n), names); ts)

"""
    add_custom!(ts::ToolSet, name) -> ts

Add a `custom:<name>` pattern for tools supplied by SDK clients.
"""
add_custom!(ts::ToolSet, name::AbstractString) = (push!(ts.items, "custom:" * _check_tool_name("custom", name)); ts)

"""
    add_mcp!(ts::ToolSet, name) -> ts

Add an `mcp:<name>` pattern for MCP server tools.
"""
add_mcp!(ts::ToolSet, name::AbstractString) = (push!(ts.items, "mcp:" * _check_tool_name("mcp", name)); ts)

Base.collect(ts::ToolSet) = copy(ts.items)
Base.length(ts::ToolSet) = length(ts.items)
Base.iterate(ts::ToolSet, i=1) = iterate(ts.items, i)

"""
Built-in tools that stay inside a single session (no host filesystem, network or
cross-session state). Safe to enable for `mode="empty"` clients.
"""
const BUILTIN_TOOLS_ISOLATED = ["ask_user", "task_complete", "exit_plan_mode", "task", "read_agent",
                                "write_agent", "list_agents", "send_inbox", "context_board", "skill"]

function _tool_filter(field, value)
    value === nothing && return nothing
    value isa AbstractString &&
        throw(ArgumentError("$field must be a vector of tool names or a ToolSet, not a String"))
    items = String[string(x) for x in value]
    "*" in items && throw(ArgumentError("invalid $field entry \"*\": there is no bare wildcard; " *
                                        "use add_builtin!/add_mcp!/add_custom! with \"*\""))
    return items
end

"""
    _camel(key) -> String

snake_case option name to its camelCase wire name.
"""
function _camel(key)
    parts = split(string(key), '_'; keepempty=false)
    isempty(parts) && return string(key)
    return parts[1] * join(uppercasefirst.(parts[2:end]))
end

_symbol_keyed(x) = x isa NamedTuple || (x isa AbstractDict && keytype(x) === Symbol)
_opts(x) = x === nothing ? Dict{Symbol,Any}() : Dict{Symbol,Any}(Symbol(k) => v for (k, v) in pairs(x))

"""
    _wire(x)

Convert an option value to its wire form. Keyword-style containers (`NamedTuple`,
`Dict{Symbol}`) get camelCase keys; `String`-keyed `Dict`s keep their keys verbatim.
"""
_wire(x) = x
_wire(::Nothing) = nothing
_wire(x::Symbol) = string(x)
_wire(x::CopilotEnum) = x.value
_wire(x::CopilotObject) = to_dict(x)
_wire(x::Tool) = _tool_definition(x)
_wire(x::ToolSet) = collect(x)
_wire(x::AbstractVector) = Any[_wire(v) for v in x]
_wire(x::Tuple) = Any[_wire(v) for v in x]
_wire(x::Function) = throw(ArgumentError("a callback is not allowed here; see the create_session docs for callback options"))
function _wire(x::Union{NamedTuple,AbstractDict})
    out = JsonDict()
    keyword = _symbol_keyed(x)
    for (k, v) in pairs(x)
        v === nothing && continue
        out[keyword ? _camel(k) : string(k)] = _wire(v)
    end
    return out
end

function _wire_renamed(x, renames)
    x === nothing && return nothing
    _symbol_keyed(x) || return _wire(x)
    d = _opts(x)
    out = JsonDict()
    for (k, v) in d
        v === nothing && continue
        out[get(renames, k, _camel(k))] = _wire(v)
    end
    return out
end

_mcp_server_wire(cfg) = _wire_renamed(cfg, Dict(:working_directory => "cwd"))
function _mcp_servers_wire(servers)
    servers === nothing && return nothing
    return JsonDict(string(name) => _mcp_server_wire(cfg) for (name, cfg) in pairs(servers))
end

function _custom_agent_wire(agent)
    _symbol_keyed(agent) || return _wire(agent)
    d = _opts(agent)
    servers = pop!(d, :mcp_servers, nothing)
    out = _wire(d)
    servers === nothing || (out["mcpServers"] = _mcp_servers_wire(servers))
    return out
end

function _provider_wire(provider, bearer::Dict{String,Any})
    _symbol_keyed(provider) || return _wire(provider)
    d = _opts(provider)
    callback = pop!(d, :bearer_token_provider, nothing)
    out = _wire(d)
    if callback !== nothing
        name = get(d, :name, nothing)
        name === nothing && throw(ArgumentError("a provider with bearer_token_provider needs a name"))
        bearer[string(name)] = callback
        out["hasBearerTokenProvider"] = true
    end
    return out
end

"""
    _system_message_wire(system_message, transforms) -> wire

Wire form of a system message. In `customize` mode, a section whose `action` is a
function is sent as `"transform"` and the function is recorded in `transforms`.
"""
function _system_message_wire(sm, transforms::Dict{String,Any})
    sm === nothing && return nothing
    sm isa AbstractString && return JsonDict("mode" => "append", "content" => String(sm))
    d = _opts(sm)
    sections = pop!(d, :sections, nothing)
    out = _symbol_keyed(sm) ? _wire(d) : _wire(sm)
    sections === nothing && return out
    wire_sections = JsonDict()
    for (id, override) in pairs(sections)
        override === nothing && continue
        o = _opts(override)
        action = get(o, :action, nothing)
        if action isa Function
            transforms[string(id)] = action
            wire_sections[string(id)] = JsonDict("action" => "transform")
        else
            wire_sections[string(id)] = _wire(override)
        end
    end
    out["sections"] = wire_sections
    return out
end

function _system_message_for_mode(mode, sm)
    mode == "empty" || return sm
    remove = JsonDict("action" => "remove")
    sm === nothing && return JsonDict("mode" => "customize", "sections" => JsonDict("environment_context" => remove))
    m = get(sm, "mode", "")
    m == "replace" && return sm
    if m == "customize"
        sections = something(get(sm, "sections", nothing), JsonDict())
        haskey(sections, "environment_context") && return sm
        return merge(sm, JsonDict("sections" => merge(sections, JsonDict("environment_context" => remove))))
    end
    out = JsonDict("mode" => "customize", "sections" => JsonDict("environment_context" => remove))
    get(sm, "content", nothing) === nothing || (out["content"] = sm["content"])
    return out
end

const _SESSION_GROUPS = (:permissions, :inference, :experiments, :tools, :interaction, :hooks, :filesystem,
                         :github, :agents, :execution, :instructions, :git, :events, :mcp, :state, :skills,
                         :plugins, :canvases, :extensions, :policy)

const _TOP_LEVEL = Dict(:model => "model", :name => "name", :client_name => "clientName",
                        :working_directory => "workingDirectory", :diagnostics => "diagnostics",
                        :cloud => "cloud", :config_directory => "configDir",
                        :enable_config_discovery => "enableConfigDiscovery",
                        :session_lifecycle_mode => "sessionLifecycleMode",
                        :extension_sources => "extensionSources", :extension_paths => "extensionPaths",
                        :continue_pending_work => "continuePendingWork",
                        :suppress_resume_event => "suppressResumeEvent",
                        :allow_transcript_recovery => "allowTranscriptRecovery")

const _RESUME_ONLY = (:continue_pending_work, :suppress_resume_event, :allow_transcript_recovery)

const _GROUP_CALLBACKS = Dict(
    :permissions => (:on_request,),
    :interaction => (:on_user_input_request, :on_shell_authentication_request, :on_elicitation_request,
                     :on_exit_plan_mode_request, :on_auto_mode_switch_request, :commands, :auto_mode_recovery),
    :hooks => (:handlers,),
    :github => (:token_provider,),
    :mcp => (:on_auth_request,),
    :state => (:create_session_fs_provider,),
    :skills => (:provider,),
    :canvases => (:handler,),
    :events => (:on_event,))

const _POST_CREATE_KEYS = Dict((:instructions, :skip_custom_instructions) => ("instructions", "skipCustomInstructions"),
                               (:git, :coauthor_enabled) => ("git", "coauthorEnabled"),
                               (:tools, :manage_schedule_enabled) => ("tools", "manageScheduleEnabled"),
                               (:skills, :included_builtin_skills) => ("skills", "includedBuiltinSkills"))

"""
    SessionSetup

Everything `create_session`/`resume_session` derived from its options: the wire
payload, the callbacks to register on the session and the post-create options patch.
"""
mutable struct SessionSetup
    payload::JsonDict
    tools::Vector{Tool}
    callbacks::SessionCallbacks
    permission_handler::Any
    user_input_handler::Any
    on_event::Any
    github_token_provider::Any
    patch::Union{Nothing,JsonDict}
end

function _set!(payload, group, key, value)
    value === nothing && return
    get!(JsonDict, payload, group)[key] = value
end

function _legacy_into_groups!(opts::Dict{Symbol,Any})
    group(name) = (g = _opts(get(opts, name, nothing)); opts[name] = g; g)
    tools = get(opts, :tools, nothing)
    if tools isa AbstractVector || tools isa Tool
        opts[:tools] = Dict{Symbol,Any}(:definitions => tools isa Tool ? [tools] : tools)
    end
    for (flat, grp, key) in ((:available_tools, :tools, :available_tools), (:excluded_tools, :tools, :excluded_tools),
                             (:on_permission_request, :permissions, :on_request),
                             (:on_user_input_request, :interaction, :on_user_input_request),
                             (:on_elicitation_request, :interaction, :on_elicitation_request),
                             (:on_event, :events, :on_event), (:streaming, :events, :streaming),
                             (:reasoning_effort, :inference, :reasoning_effort),
                             (:mcp_servers, :mcp, :servers), (:custom_agents, :agents, :definitions),
                             (:skill_directories, :skills, :directories), (:commands, :interaction, :commands))
        v = pop!(opts, flat, nothing)
        v === nothing && continue
        g = get(opts, grp, nothing)
        g isa AbstractDict && keytype(g) === String &&
            throw(ArgumentError("`$flat` cannot be combined with a wire-form `$grp` Dict"))
        group(grp)[key] = v
    end
    h = get(opts, :hooks, nothing)
    h isa SessionHooks && (opts[:hooks] = Dict{Symbol,Any}(:handlers => h))
    return opts
end

function _empty_mode_defaults!(opts::Dict{Symbol,Any})
    for (grp, key, value) in ((:github, :telemetry_enabled, false), (:state, :skip_embedding_retrieval, true),
                              (:state, :embedding_cache_storage, "in-memory"), (:state, :memory, (; enabled=false)),
                              (:instructions, :on_demand_discovery, false), (:hooks, :enable_repository_hooks, false),
                              (:git, :enable_host_git_operations, false), (:state, :enable_cross_session_store, false),
                              (:skills, :enabled, false), (:agents, :local_discovery_only, true),
                              (:experiments, :enable_experimental_mode, false), (:mcp, :oauth_token_storage, "in-memory"))
        g = get(opts, grp, nothing)
        g isa AbstractDict && keytype(g) === String && continue
        g = _opts(g)
        haskey(g, key) || (g[key] = value)
        opts[grp] = g
    end
end

function _post_create_patch(mode, opts)
    taken = Dict{Tuple{String,String},Any}()
    for ((grp, key), wire) in _POST_CREATE_KEYS
        g = get(opts, grp, nothing)
        g isa AbstractDict && keytype(g) === Symbol || continue
        v = pop!(g, key, nothing)
        v === nothing || (taken[wire] = v)
    end
    agents = get(opts, :agents, nothing)
    local_only = agents isa AbstractDict && keytype(agents) === Symbol ? get(agents, :local_discovery_only, nothing) : nothing
    patch = JsonDict()
    put(grp, key, v) = v === nothing || (get!(JsonDict, patch, grp)[key] = v)
    if mode == "empty"
        put("instructions", "skipCustomInstructions", get(taken, ("instructions", "skipCustomInstructions"), true))
        put("agents", "localDiscoveryOnly", something(local_only, true))
        put("git", "coauthorEnabled", get(taken, ("git", "coauthorEnabled"), false))
        put("tools", "manageScheduleEnabled", get(taken, ("tools", "manageScheduleEnabled"), false))
        put("plugins", "installed", Any[])
        put("skills", "includedBuiltinSkills", get(taken, ("skills", "includedBuiltinSkills"), Any[]))
        return patch
    end
    for ((grp, key), v) in taken
        put(grp, key, v)
    end
    put("agents", "localDiscoveryOnly", local_only)
    return isempty(patch) ? nothing : patch
end

"""
    _session_setup(client, method, session_id, kwargs) -> SessionSetup

Translate `create_session`/`resume_session` keywords into the grouped wire request.
"""
function _session_setup(client, method::String, session_id::String, kwargs)
    opts = Dict{Symbol,Any}(kwargs)
    extra = pop!(opts, :extra, nothing)
    resume = method == "session.resume"
    for k in _RESUME_ONLY
        !resume && haskey(opts, k) && throw(ArgumentError("`$k` is only accepted by resume_session"))
    end
    _legacy_into_groups!(opts)
    for (k, v) in collect(opts)
        k in _SESSION_GROUPS || haskey(_TOP_LEVEL, k) || k === :system_message ||
            throw(ArgumentError("unknown session option `$k`"))
        k in _SESSION_GROUPS && v !== nothing && !(v isa Union{NamedTuple,AbstractDict}) &&
            throw(ArgumentError("session option group `$k` must be a NamedTuple or Dict, got $(typeof(v))"))
        k in _SESSION_GROUPS && _symbol_keyed(v) && (opts[k] = _opts(v))
    end
    mode = client.mode
    mode == "empty" && _empty_mode_defaults!(opts)
    patch = _post_create_patch(mode, opts)

    cb = SessionCallbacks()
    setup = SessionSetup(JsonDict("sessionId" => session_id), Tool[], cb, nothing, nothing, nothing, nothing, patch)
    payload = setup.payload
    for (k, wire) in _TOP_LEVEL
        v = get(opts, k, nothing)
        v === nothing || (payload[wire] = _wire(v))
    end
    payload["systemMessage"] = _system_message_for_mode(mode, _system_message_wire(get(opts, :system_message, nothing), cb.transforms))
    payload["systemMessage"] === nothing && delete!(payload, "systemMessage")

    for name in _SESSION_GROUPS
        g = get(opts, name, nothing)
        g === nothing && continue
        if g isa AbstractDict && keytype(g) === String
            _deep_merge!(get!(JsonDict, payload, string(name)), _wire(g))
            continue
        end
        g = copy(g)
        _take_group_callbacks!(setup, name, g)
        wire = _group_wire(setup, name, g)
        isempty(wire) || _deep_merge!(get!(JsonDict, payload, string(name)), wire)
    end

    haskey(payload, "cloud") && cb.skill_provider !== nothing &&
        throw(ArgumentError("Skill providers are not supported for cloud sessions."))
    _set!(payload, "permissions", "request", setup.permission_handler !== nothing)
    _set!(payload, "interaction", "requestElicitation", cb.elicitation !== nothing)
    _set!(payload, "interaction", "requestExitPlanMode", cb.exit_plan_mode !== nothing)
    _set!(payload, "interaction", "requestAutoModeSwitch", cb.auto_mode_switch !== nothing)
    events = get!(JsonDict, payload, "events")
    haskey(events, "includeSubAgentStreamingEvents") || (events["includeSubAgentStreamingEvents"] = true)
    mcp = get!(JsonDict, payload, "mcp")
    haskey(mcp, "envValueMode") || (mcp["envValueMode"] = "direct")
    client.on_github_telemetry === nothing || _set!(payload, "github", "telemetryForwarding", true)

    if mode == "empty" && !haskey(get(payload, "tools", JsonDict()), "availableTools")
        throw(ArgumentError("CopilotClient is in mode=\"empty\" but the session has no `tools.available_tools`; " *
                            "empty mode requires every session to opt into its tools, e.g. " *
                            "ToolSet() |> t -> add_builtin!(t, BUILTIN_TOOLS_ISOLATED)"))
    end
    gh = get(payload, "github", JsonDict())
    haskey(gh, "token") && setup.github_token_provider !== nothing &&
        throw(ArgumentError("github token and token_provider are mutually exclusive"))
    cb.managed_settings_enabled = get(gh, "fetchManagedSettings", false) === true ||
                                  haskey(get(payload, "policy", JsonDict()), "managedSettings")
    extra === nothing || _deep_merge!(payload, _wire(extra))
    return setup
end

function _callable(name, f)
    f isa Union{AbstractString,Number,AbstractDict,AbstractVector} && throw(ArgumentError("`$name` must be callable"))
    return f
end

function _take_group_callbacks!(setup::SessionSetup, name::Symbol, g::Dict{Symbol,Any})
    cb = setup.callbacks
    for key in get(_GROUP_CALLBACKS, name, ())
        v = pop!(g, key, nothing)
        if name === :permissions
            setup.permission_handler = _callable("permissions.on_request", v)
        elseif name === :interaction
            if key === :on_user_input_request
                setup.user_input_handler = v
            elseif key === :on_shell_authentication_request
                cb.shell_authentication = v
            elseif key === :on_elicitation_request
                cb.elicitation = v
            elseif key === :on_exit_plan_mode_request
                cb.exit_plan_mode = v
            elseif key === :on_auto_mode_switch_request
                cb.auto_mode_switch = v
            elseif key === :commands && v !== nothing
                for c in v
                    c isa CommandDefinition || throw(ArgumentError("interaction.commands must be CommandDefinitions"))
                    cb.commands[c.name] = c
                end
            elseif key === :auto_mode_recovery
                cb.auto_mode_recovery = v === true
            end
        elseif name === :hooks
            v === nothing || v isa SessionHooks || throw(ArgumentError("hooks.handlers must be a SessionHooks"))
            cb.hooks = v
        elseif name === :github
            setup.github_token_provider = v
        elseif name === :mcp
            cb.mcp_auth = v
        elseif name === :state
            cb.session_fs_factory = v
        elseif name === :skills
            cb.skill_provider = v
        elseif name === :canvases
            cb.canvas_handler = v
        elseif name === :events
            setup.on_event = v
        end
    end
    if name === :interaction && cb.auto_mode_recovery && cb.auto_mode_switch === nothing
        throw(ArgumentError("interaction.auto_mode_recovery requires on_auto_mode_switch_request"))
    end
    if name === :state
        memory = get(g, :memory, nothing)
        if memory !== nothing && _symbol_keyed(memory)
            m = _opts(memory)
            store = pop!(m, :store_memory, nothing)
            if store !== nothing
                get(m, :enabled, false) === true ||
                    throw(ArgumentError("state.memory.store_memory requires state.memory.enabled to be true"))
                cb.memory_store = store
            end
            g[:memory] = m
        end
    end
end

function _group_wire(setup::SessionSetup, name::Symbol, g::Dict{Symbol,Any})
    cb = setup.callbacks
    special = JsonDict()
    if name === :tools
        defs = pop!(g, :definitions, nothing)
        if defs !== nothing
            setup.tools = collect(Tool, defs)
            special["definitions"] = Any[_tool_definition(t) for t in setup.tools]
        end
        for key in (:available_tools, :excluded_tools)
            v = _tool_filter("tools.$key", pop!(g, key, nothing))
            v === nothing || (special[_camel(key)] = v)
        end
        lo = pop!(g, :large_output, nothing)
        lo === nothing || (special["largeOutput"] = _wire_renamed(lo, Dict(:output_directory => "outputDir")))
    elseif name === :inference
        providers = pop!(g, :providers, nothing)
        providers === nothing || (special["providers"] = Any[_provider_wire(p, cb.bearer_token_providers) for p in providers])
        haskey(g, :provider) && throw(ArgumentError("inference.provider is no longer supported; use inference.providers"))
    elseif name === :interaction
        setup.user_input_handler === nothing || (special["requestUserInput"] = true)
        cb.shell_authentication === nothing || (special["requestShellAuthentication"] = true)
        cb.auto_mode_recovery && (special["requestAutoModeRecovery"] = true)
        isempty(cb.commands) || (special["commands"] = Any[_command_wire(c) for c in values(cb.commands)])
        variant = get(g, :ask_user_variant, nothing)
        variant === nothing || string(variant) in ("legacy", "elicitation") ||
            throw(ArgumentError("interaction.ask_user_variant must be \"legacy\" or \"elicitation\""))
    elseif name === :hooks
        cb.hooks === nothing || (special["hasHandlers"] = true)
    elseif name === :github
        if setup.github_token_provider !== nothing
            cb.github_token_registration = string(UUIDs.uuid4())
            special["tokenProviderRegistrationId"] = cb.github_token_registration
        end
    elseif name === :agents
        defs = pop!(g, :definitions, nothing)
        defs === nothing || (special["definitions"] = Any[_custom_agent_wire(a) for a in defs])
    elseif name === :mcp
        servers = pop!(g, :servers, nothing)
        servers === nothing || (special["servers"] = _mcp_servers_wire(servers))
        apps = pop!(g, :enable_apps, nothing)
        apps === true && (special["enableApps"] = true)
    elseif name === :state
        cb.memory_store === nothing || (special["hasMemoryStore"] = true)
    elseif name === :skills
        cb.skill_provider === nothing || (special["hasProvider"] = true)
    end
    out = _wire(g)
    merge!(out, special)
    return out
end

function _command_wire(c::CommandDefinition)
    d = JsonDict("name" => c.name)
    c.description === nothing || (d["description"] = c.description)
    return d
end
