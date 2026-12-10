# Generates src/generated/{lifecycle_diagnostics,session_events,rpc}.jl from the
# runtime's JSON schemas. Usage:
#   julia --project=gen gen/generate.jl [schema_dir] [out_dir]
# schema_dir defaults to gen/schemas (filled by gen/fetch_schemas.jl).

using JSON
using SHA
using TOML

const GEN_DIR = @__DIR__
const LOCK = TOML.parsefile(joinpath(GEN_DIR, "schemas.toml"))

const JULIA_KEYWORDS = Set(["abstract", "baremodule", "begin", "break", "catch", "const", "continue",
    "do", "else", "elseif", "end", "export", "false", "finally", "for", "function", "global", "if",
    "import", "let", "local", "macro", "module", "mutable", "primitive", "public", "quote", "return",
    "struct", "true", "try", "using", "while"])
const MODULE_RESERVED = Set(["eval", "include"])
const RESERVED_TYPE_NAMES = Set(["String", "Int64", "Float64", "Bool", "Nothing", "Any", "Vector",
    "Dict", "Union", "Base", "Core", "CopilotSDK", "CopilotObject", "CopilotEnum", "UnknownVariant",
    "Events", "Rpc", "LifecycleDiagnostics", "ServerRpc", "SessionRpc", "SessionEvent", "Type", "Symbol"])

# ---------------------------------------------------------------- naming

function words(s::AbstractString)
    out = String[]
    for part in split(s, r"[^A-Za-z0-9]+"; keepempty=false)
        for m in eachmatch(r"[A-Z]+(?=[A-Z][a-z])|[A-Z]?[a-z]+|[A-Z]+|[0-9]+", part)
            push!(out, m.match)
        end
    end
    return out
end

pascal(s::AbstractString) = join(uppercasefirst(w) for w in words(s))

function snake(s::AbstractString)
    w = join(lowercase.(words(s)), "_")
    isempty(w) && (w = "field")
    isdigit(w[1]) && (w = "_" * w)
    return w in JULIA_KEYWORDS ? w * "_" : w
end

function type_name(s::AbstractString)
    n = all(c -> isletter(c) || isdigit(c), s) && !isempty(s) && isuppercase(s[1]) ? String(s) : pascal(s)
    isempty(n) && (n = "Anonymous")
    isdigit(n[1]) && (n = "T" * n)
    return n in RESERVED_TYPE_NAMES ? n * "_" : n
end

# ---------------------------------------------------------------- model

mutable struct Field
    name::String
    wire::String
    type::String
    required::Bool
    constval::Any
    doc::String
    deps::Vector{String}
end

mutable struct Decl
    kind::Symbol                     # :struct, :enum, :union
    name::String
    doc::String
    fields::Vector{Field}
    values::Vector{String}
    disc::String
    variants::Vector{Tuple{Any,String}}
    canon::String
end
Decl(kind, name, doc, canon) = Decl(kind, name, doc, Field[], String[], "", Tuple{Any,String}[], canon)

mutable struct Ctx
    modname::String
    defs::AbstractDict
    decls::Dict{String,Decl}
    order::Vector{String}
    defmemo::Dict{String,Tuple{String,Bool}}
    resolving::Set{String}
    external::Dict{String,String}    # definition name => qualified Julia type
    enum_tags::Dict{String,String}   # global: tag => canonical enum values, shared across files
    drop_props::Set{String}
    drop_target::IdDict{Any,Nothing}
    alt_prefix::String
    special::Dict{String,String}     # definition name => hand-written Julia type
end

Ctx(modname, defs, enum_tags; external=Dict{String,String}(), special=Dict{String,String}()) =
    Ctx(modname, defs, Dict{String,Decl}(), String[], Dict{String,Tuple{String,Bool}}(), Set{String}(),
        external, enum_tags, Set{String}(), IdDict{Any,Nothing}(), "", special)

const DOC_KEYS = Set(["description", "title", "x-enumDescriptions", "stability", "visibility",
                      "examples", "default", "deprecated", "markdownDescription"])

function strip_docs(x)
    x isa AbstractDict && return Dict(k => strip_docs(v) for (k, v) in x if !(k in DOC_KEYS))
    x isa AbstractVector && return Any[strip_docs(v) for v in x]
    return x
end
canonical(x) = JSON.json(strip_docs(x); sort_keys=true)

refname(r::AbstractString) = String(last(split(r, "/")))

function claim!(ctx::Ctx, preferred::String, fallback::String, canon::String, kind::Symbol, defname=nothing)
    isempty(ctx.alt_prefix) || (fallback = ctx.alt_prefix * fallback)
    for base in unique([type_name(preferred), type_name(chopprefix(fallback, ctx.alt_prefix)), type_name(fallback)])
        haskey(ctx.defs, base) && base != something(defname, "") &&
            !(kind == :struct && def_canon(ctx, base) == canon) && continue
        d = get(ctx.decls, base, nothing)
        d === nothing && return (base, false)
        d.canon == canon && d.kind == kind && return (base, true)
    end
    base = type_name(fallback)
    i = 2
    while true
        n = base * string(i)
        d = get(ctx.decls, n, nothing)
        d === nothing && return (n, false)
        d.canon == canon && d.kind == kind && return (n, true)
        i += 1
    end
end

function ordered(kvs)
    o = JSON.Object{String,Any}()
    for (k, v) in kvs
        o[k] = v
    end
    return o
end

const CANON_MEMO = IdDict{Any,String}()
def_canon(ctx::Ctx, n) = get!(() -> canonical(ctx.defs[n]), CANON_MEMO, ctx.defs[n])

function add_decl!(ctx::Ctx, d::Decl)
    ctx.decls[d.name] = d
    push!(ctx.order, d.name)
    return d
end

doc_of(s) = s isa AbstractDict ? string(get(s, "description", "")) : ""

# ---------------------------------------------------------------- schema -> Julia type

# Returns (julia_type_expr, nullable).
function resolve(ctx::Ctx, s, hint::String; name::Union{Nothing,String}=nothing)
    s isa AbstractDict || return ("Any", false)
    if haskey(s, "\$ref")
        return def_type(ctx, refname(s["\$ref"]))
    end
    get(s, "x-opaque-json", false) === true && !any(k -> haskey(s, k), ("anyOf", "properties")) && return ("Any", false)
    haskey(s, "anyOf") && return resolve_anyof(ctx, s, hint; name)
    haskey(s, "oneOf") && return resolve_anyof(ctx, Dict("anyOf" => s["oneOf"], "description" => doc_of(s)), hint; name)
    t = get(s, "type", nothing)
    if t isa AbstractVector
        nullable = "null" in t
        rest = filter(!=("null"), t)
        length(rest) == 1 || return ("Any", nullable)
        s2 = Dict{String,Any}(s)
        s2["type"] = rest[1]
        return (first(resolve(ctx, s2, hint; name)), nullable)
    end
    t == "null" && return ("Nothing", true)
    if t == "string" || (t === nothing && haskey(s, "enum"))
        en = get(s, "enum", nothing)
        xd = get(s, "x-enumDescriptions", nothing)
        en === nothing && xd isa AbstractDict && !isempty(xd) && (en = collect(keys(xd)); s = merge(s, Dict("enum" => en)))
        if en isa AbstractVector && !isempty(en) && all(v -> v isa AbstractString, en)
            return (enum_decl!(ctx, s, hint; name), false)
        end
        return ("String", false)
    end
    t == "integer" && return ("Int64", false)
    t == "number" && return ("Float64", false)
    t == "boolean" && return ("Bool", false)
    if t == "array"
        it = get(s, "items", nothing)
        it isa AbstractDict || return ("Vector{Any}", false)
        et, en = resolve(ctx, it, hint * "Item")
        return ("Vector{$(wrap_nullable(et, en))}", false)
    end
    if t == "object" || (t === nothing && haskey(s, "properties"))
        haskey(s, "properties") && return (struct_decl!(ctx, s, hint; name), false)
        ap = get(s, "additionalProperties", nothing)
        if ap isa AbstractDict && !isempty(ap)
            vt, vn = resolve(ctx, ap, hint * "Value")
            return ("Dict{String,$(wrap_nullable(vt, vn))}", false)
        end
        return ("Dict{String,Any}", false)
    end
    haskey(s, "const") && s["const"] isa AbstractString && return ("String", false)
    haskey(s, "const") && s["const"] isa Bool && return ("Bool", false)
    return ("Any", false)
end

wrap_nullable(t, nullable) = (nullable && t != "Any" && t != "Nothing") ? "Union{Nothing,$t}" : t

function def_type(ctx::Ctx, n::String)
    haskey(ctx.special, n) && return (ctx.special[n], false)
    haskey(ctx.external, n) && return (ctx.external[n], false)
    haskey(ctx.defmemo, n) && return ctx.defmemo[n]
    if n in ctx.resolving
        d = get(ctx.decls, type_name(n), nothing)
        return (d !== nothing && d.kind == :struct) ? (d.name, false) : ("Any", false)
    end
    push!(ctx.resolving, n)
    r = resolve(ctx, ctx.defs[n], n; name=n)
    delete!(ctx.resolving, n)
    ctx.defmemo[n] = r
    return r
end

deref(ctx::Ctx, s) = (s isa AbstractDict && haskey(s, "\$ref")) ? ctx.defs[refname(s["\$ref"])] : s

is_absent(s) = s isa AbstractDict && haskey(s, "not") && isempty(s["not"]) && length(s) <= 2
is_null(s) = s isa AbstractDict && get(s, "type", nothing) == "null"

function flatten_alts(ctx::Ctx, s, out=Any[])
    for a in s["anyOf"]
        r = deref(ctx, a)
        if r isa AbstractDict && haskey(r, "anyOf") && !(haskey(a, "\$ref") && is_union_like(ctx, r))
            flatten_alts(ctx, r, out)
        else
            push!(out, a)
        end
    end
    return out
end

is_union_like(ctx, r) = discriminator(ctx, [a for a in r["anyOf"] if !is_absent(deref(ctx, a)) && !is_null(deref(ctx, a))]) !== nothing

function const_of(p)
    p isa AbstractDict || return nothing
    haskey(p, "const") && return p["const"]
    en = get(p, "enum", nothing)
    en isa AbstractVector && length(en) == 1 && return en[1]
    return nothing
end

function discriminator(ctx::Ctx, alts)
    length(alts) >= 1 || return nothing
    objs = [deref(ctx, a) for a in alts]
    all(o -> o isa AbstractDict && haskey(o, "properties"), objs) || return nothing
    for p in keys(objs[1]["properties"])
        vals = [const_of(get(o["properties"], p, nothing)) for o in objs]
        any(isnothing, vals) && continue
        allunique(vals) || continue
        all(v -> v isa Union{AbstractString,Bool}, vals) || continue
        return p
    end
    return nothing
end

function resolve_anyof(ctx::Ctx, s, hint; name=nothing)
    alts = flatten_alts(ctx, s)
    nullable = any(a -> is_absent(deref(ctx, a)) || is_null(deref(ctx, a)), alts)
    rest = [a for a in alts if !(is_absent(deref(ctx, a)) || is_null(deref(ctx, a)))]
    isempty(rest) && return ("Any", true)
    if length(rest) == 1
        a = rest[1]
        if !haskey(a, "\$ref") && name !== nothing
            a = merge(Dict{String,Any}("title" => name), a)
        end
        t, n2 = resolve(ctx, a, hint; name=haskey(a, "\$ref") ? nothing : name)
        return (t, nullable || n2)
    end
    rs = [deref(ctx, a) for a in rest]
    if all(r -> r isa AbstractDict && (get(r, "type", nothing) == "string") && (haskey(r, "enum") || haskey(r, "const")), rs)
        vals = String[]
        for r in rs
            append!(vals, haskey(r, "enum") ? r["enum"] : [r["const"]])
        end
        merged = Dict{String,Any}("type" => "string", "enum" => unique(vals), "description" => doc_of(s))
        haskey(s, "title") && (merged["title"] = s["title"])
        return (enum_decl!(ctx, merged, hint; name), nullable)
    end
    disc = discriminator(ctx, rest)
    disc === nothing && return (kind_union(ctx, rest, hint), nullable)
    return (union_decl!(ctx, s, rest, disc, hint; name), nullable)
end

# A union whose members are told apart by JSON kind alone (e.g. string or object).
function kind_union(ctx::Ctx, alts, hint)
    types = String[]
    kinds = Symbol[]
    for (i, a) in enumerate(alts)
        t, n = resolve(ctx, a, hint * "Alt$i")
        n && return "Any"
        k = json_kind(ctx, t)
        (k === nothing || k in kinds) && return "Any"
        push!(types, t); push!(kinds, k)
    end
    return "Union{" * join(types, ", ") * "}"
end

function json_kind(ctx::Ctx, t::String)
    t == "String" && return :string
    t == "Bool" && return :bool
    t in ("Int64", "Float64") && return :number
    startswith(t, "Vector{") && return :array
    startswith(t, "Dict{") && return :object
    d = get(ctx.decls, t, nothing)
    d === nothing && return nothing
    return d.kind == :enum ? :string : d.kind == :struct ? :object : nothing
end

function enum_decl!(ctx::Ctx, s, hint; name=nothing)
    vals = String[string(v) for v in s["enum"]]
    preferred = something(name, string(get(s, "title", hint)))
    canon = JSON.json(vals)
    n, existing = claim!(ctx, preferred, hint, canon, :enum, name)
    existing && return n
    d = Decl(:enum, n, doc_of(s), canon)
    d.values = vals
    descs = get(s, "x-enumDescriptions", nothing)
    if descs isa AbstractDict
        d.doc *= "\n\nValues:\n" * join(("- `\"$v\"`: $(get(descs, v, ""))" for v in vals), "\n")
    else
        d.doc *= "\n\nValues: " * join(("`\"$v\"`" for v in vals), ", ")
    end
    add_decl!(ctx, d)
    return n
end

function struct_decl!(ctx::Ctx, s, hint; name=nothing)
    if haskey(ctx.drop_target, s) && any(k -> k in ctx.drop_props, keys(s["properties"]))
        s = ordered(s)
        s["properties"] = ordered(Pair{String,Any}[k => v for (k, v) in s["properties"] if !(k in ctx.drop_props)])
        haskey(s, "required") && (s["required"] = [r for r in s["required"] if !(r in ctx.drop_props)])
    end
    preferred = something(name, string(get(s, "title", hint)))
    canon = canonical(s)
    n, existing = claim!(ctx, preferred, hint, canon, :struct, name)
    existing && return n
    d = add_decl!(ctx, Decl(:struct, n, doc_of(s), canon))
    req = Set{String}(get(s, "required", String[]))
    used = Set{String}(["_unknown"])
    for (wire, ps) in s["properties"]
        wire in ctx.drop_props && haskey(ctx.drop_target, s) && continue
        fname = snake(wire)
        while fname in used
            fname *= "_"
        end
        push!(used, fname)
        t, nullable = resolve(ctx, ps, n * pascal(wire))
        required = wire in req
        cv = const_of(ps)
        ftype = (required && !nullable) ? t : wrap_nullable(t, true)
        f = Field(fname, wire, ftype, required, cv, doc_of(ps), String[])
        push!(d.fields, f)
    end
    return n
end

function union_decl!(ctx::Ctx, s, alts, disc, hint; name=nothing)
    preferred = something(name, string(get(s, "title", hint)))
    canon = canonical(Dict("anyOf" => alts))
    n, existing = claim!(ctx, preferred, hint, canon, :union, name)
    existing && return n
    d = add_decl!(ctx, Decl(:union, n, doc_of(s), canon))
    d.disc = disc
    for a in alts
        r = deref(ctx, a)
        h = n * pascal(string(const_of(r["properties"][disc])))
        t, _ = haskey(a, "\$ref") ? def_type(ctx, refname(a["\$ref"])) : resolve(ctx, a, h)
        push!(d.variants, (const_of(r["properties"][disc]), t))
    end
    return n
end

# ---------------------------------------------------------------- ordering

const TYPE_TOKEN = r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*"

local_deps(ctx::Ctx, texpr::String) =
    unique(String[m.match for m in eachmatch(TYPE_TOKEN, texpr)
                  if haskey(ctx.decls, m.match) && ctx.decls[m.match].kind != :enum])

function emit_order(ctx::Ctx)
    for d in values(ctx.decls), f in d.fields
        f.deps = local_deps(ctx, f.type)
    end
    nodes = [n for n in ctx.order if ctx.decls[n].kind != :enum]
    edges(n) = (d = ctx.decls[n];
                d.kind == :union ? unique(String[v[2] for v in d.variants if haskey(ctx.decls, v[2])]) :
                unique(String[dep for f in d.fields for dep in f.deps if dep != n]))
    # Tarjan SCC
    index = Dict{String,Int}(); low = Dict{String,Int}(); onstack = Set{String}()
    stack = String[]; comp = Dict{String,Int}(); counter = Ref(0); ncomp = Ref(0)
    function strong(v)
        counter[] += 1; index[v] = low[v] = counter[]
        push!(stack, v); push!(onstack, v)
        for w in edges(v)
            if !haskey(index, w)
                strong(w); low[v] = min(low[v], low[w])
            elseif w in onstack
                low[v] = min(low[v], index[w])
            end
        end
        if low[v] == index[v]
            ncomp[] += 1
            while true
                w = pop!(stack); delete!(onstack, w); comp[w] = ncomp[]
                w == v && break
            end
        end
    end
    for n in nodes
        haskey(index, n) || strong(n)
    end
    degraded = 0
    for n in nodes
        d = ctx.decls[n]
        d.kind == :struct || continue
        for f in d.fields
            if any(dep -> dep != n && get(comp, dep, -1) == comp[n], f.deps)
                f.type = "Any"
                f.deps = String[]
                degraded += 1
            end
        end
    end
    order = String[]; seen = Set{String}()
    function visit(n)
        n in seen && return
        push!(seen, n)
        for w in edges(n)
            visit(w)
        end
        push!(order, n)
    end
    foreach(visit, nodes)
    return order, degraded
end

# ---------------------------------------------------------------- emit

function docstr(s::AbstractString)
    s = replace(String(s), "\\" => "\\\\", "\$" => "\\\$", "\"\"\"" => "\\\"\\\"\\\"")
    return "\"\"\"\n" * strip(s, '\n') * "\n\"\"\"\n"
end

function emit_decls(io, ctx::Ctx, enum_prefix::String)
    order, degraded = emit_order(ctx)
    for n in ctx.order
        d = ctx.decls[n]
        d.kind == :enum || continue
        tag = enum_tag!(ctx, n, enum_prefix * n, d.canon)
        print(io, docstr("    $n\n\n" * d.doc))
        println(io, "const $n = CopilotEnum{$(tagexpr(tag))}")
        println(io, "CopilotSDK._enum_values(::Type{$n}) = (", join(repr.(d.values), ", "), length(d.values) == 1 ? ",)" : ")")
        println(io)
    end
    for n in order
        d = ctx.decls[n]
        if d.kind == :struct
            lines = ["    $n <: CopilotObject", "", strip(d.doc)]
            if !isempty(d.fields)
                push!(lines, "", "Fields:")
                for f in d.fields
                    push!(lines, "- `$(f.name)` (`\"$(f.wire)\"`$(f.required ? ", required" : "")): " * replace(f.doc, '\n' => ' '))
                end
            end
            print(io, docstr(join(lines, "\n")))
            println(io, "struct $n <: CopilotObject")
            for f in d.fields
                println(io, "    ", f.name, "::", f.type)
            end
            println(io, "    _unknown::Dict{String,Any}")
            println(io, "end")
            spec = join(("(" * repr(f.wire) * ", " * string(f.required) * ", " * repr(f.constval) * ")" for f in d.fields), ", ")
            println(io, "CopilotSDK._wire_spec(::Type{$n}) = (", spec, length(d.fields) == 1 ? ",)" : ")")
            println(io)
        else
            tag = enum_tag!(ctx, n, enum_prefix * n, "union:" * d.canon)
            members = join([v[2] for v in d.variants], ", ")
            print(io, docstr("    $n\n\n" * d.doc * "\n\nDiscriminated by `\"$(d.disc)\"`: " *
                             join(("`$(repr(v[1]))` => [`$(v[2])`](@ref)" for v in d.variants), ", ") *
                             ". Other values decode as `UnknownVariant{$(tagexpr(tag))}`."))
            println(io, "const $n = Union{$members, UnknownVariant{$(tagexpr(tag))}}")
            vals = join((repr(v[1]) for v in d.variants), ", ")
            println(io, "CopilotSDK._union_spec(::Type{$n}) = (", repr(d.disc), ", (", vals,
                    length(d.variants) == 1 ? ",)" : ")", ", (", members, length(d.variants) == 1 ? ",)" : ")", ")")
            println(io)
        end
    end
    return degraded
end

# Type tags are global across the generated modules; a clash gets the module-qualified tag.
function enum_tag!(ctx::Ctx, tag::String, qualified::String, canon::String)
    for t in (tag, qualified)
        (!haskey(ctx.enum_tags, t) || ctx.enum_tags[t] == canon) && (ctx.enum_tags[t] = canon; return t)
    end
    error("type tag clash for $qualified")
end

tagexpr(tag) = occursin('.', tag) ? "Symbol($(repr(tag)))" : ":$tag"

function header(io, schema_file::String, extra::String="")
    ver = LOCK["runtime"]["version"]
    sha = LOCK["schemas"][schema_file]
    println(io, "# AUTO-GENERATED FILE - DO NOT EDIT")
    println(io, "# Generated by gen/generate.jl from $schema_file")
    println(io, "# Copilot runtime $(LOCK["runtime"]["package"]) $ver (sha256 $sha)")
    isempty(extra) || println(io, extra)
    println(io)
end

const COMMON_IMPORTS = "import ..CopilotSDK\nusing ..CopilotSDK: CopilotObject, CopilotEnum, UnknownVariant\n"

# ---------------------------------------------------------------- files

function load(dir, file)
    path = joinpath(dir, file)
    bytes = read(path)
    got = bytes2hex(sha256(bytes))
    want = LOCK["schemas"][file]
    got == want || error("$file: sha256 $got does not match gen/schemas.toml ($want)")
    return JSON.parse(String(bytes))
end

is_internal(x) = x isa AbstractDict && get(x, "visibility", nothing) == "internal"

function gen_lifecycle(dir, out, enum_tags)
    schema = load(dir, "lifecycle-diagnostics.schema.json")
    ctx = Ctx("LifecycleDiagnostics", schema["definitions"], enum_tags)
    for n in keys(schema["definitions"])
        def_type(ctx, n)
    end
    io = IOBuffer()
    header(io, "lifecycle-diagnostics.schema.json")
    println(io, docstr("Typed lifecycle diagnostic events (experimental, internal to the runtime)."))
    println(io, "module LifecycleDiagnostics\n\n", COMMON_IMPORTS)
    degraded = emit_decls(io, ctx, "LifecycleDiagnostics.")
    println(io, "end # module LifecycleDiagnostics")
    write(out, take!(io))
    return ctx, degraded
end

function gen_events(dir, out, enum_tags)
    schema = load(dir, "session-events.schema.json")
    defs = schema["definitions"]
    ctx = Ctx("Events", defs, enum_tags; special=Dict("SessionEvent" => "Any"))
    table = Tuple{String,String,String,Bool}[]
    for alt in defs["SessionEvent"]["anyOf"]
        evname = refname(alt["\$ref"])
        ev = defs[evname]
        is_internal(ev) && continue
        props = ev["properties"]
        etype = string(const_of(props["type"]))
        dschema = props["data"]
        dname = haskey(dschema, "\$ref") ? refname(dschema["\$ref"]) : replace(evname, r"Event$" => "") * "Data"
        t, _ = haskey(dschema, "\$ref") ? def_type(ctx, dname) : resolve(ctx, dschema, dname; name=dname)
        eph = const_of(get(props, "ephemeral", nothing)) === true
        push!(table, (etype, t, doc_of(ev), eph))
    end
    io = IOBuffer()
    header(io, "session-events.schema.json")
    println(io, docstr("""
    Typed session event payloads. `SessionEvent.data` holds one of these structs, chosen by
    the event's `type` through [`event_data_type`](@ref). Event types this SDK version does
    not know keep their payload as a `Dict`."""))
    println(io, "module Events\n\n", COMMON_IMPORTS)
    degraded = emit_decls(io, ctx, "Events.")
    println(io, docstr("Wire event type => payload struct, for every public session event."))
    println(io, "const EVENT_DATA_TYPES = Dict{String,Type}(")
    for (etype, t, _, _) in table
        println(io, "    ", repr(etype), " => ", t, ",")
    end
    println(io, ")\n")
    println(io, docstr("Event types the schema marks as always ephemeral (never persisted)."))
    println(io, "const EPHEMERAL_EVENT_TYPES = Set{String}([", join((repr(e[1]) for e in table if e[4]), ", "), "])\n")
    println(io, docstr("""
        event_data_type(event_type::AbstractString) -> Union{Type,Nothing}

    The payload struct for a session event type, or `nothing` for types this SDK version
    does not know."""))
    println(io, "event_data_type(event_type::AbstractString) = get(EVENT_DATA_TYPES, event_type, nothing)\n")
    println(io, "end # module Events")
    write(out, take!(io))
    return ctx, degraded, length(table)
end

struct Method
    group::String            # server, session, clientSession, clientGlobal
    path::Vector{String}     # namespace keys, last = method key
    rpc::String
    node::AbstractDict
end

function collect_methods(node, group, path=String[], out=Method[])
    if node isa AbstractDict && haskey(node, "rpcMethod")
        push!(out, Method(group, copy(path), node["rpcMethod"], node))
    elseif node isa AbstractDict
        for (k, v) in node
            collect_methods(v, group, [path; k], out)
        end
    end
    return out
end

function gen_rpc(dir, out, enum_tags, events_ctx, life_ctx)
    schema = load(dir, "api.schema.json")
    defs = Dict{String,Any}(schema["definitions"])
    external = Dict{String,String}()
    for (other, prefix) in ((events_ctx, "Events."), (life_ctx, "LifecycleDiagnostics."))
        for (n, (t, _)) in other.defmemo
            haskey(defs, n) && canonical(other.defs[n]) != canonical(defs[n]) && continue
            t == "Any" || (external[n] = replace(t, TYPE_TOKEN => x -> haskey(other.decls, x) ? prefix * x : x))
        end
        for (n, d) in other.defs
            haskey(defs, n) || (defs[n] = d)
        end
    end
    external["SessionEvent"] = "CopilotSDK.SessionEvent"
    ctx = Ctx("Rpc", defs, enum_tags; external)
    methods = Method[]
    for g in ("server", "session", "clientSession", "clientGlobal")
        append!(methods, collect_methods(schema[g], g))
    end
    filter!(m -> !is_internal(m.node), methods)
    sigs = Dict{String,Tuple{String,String,Bool}}()
    for m in methods
        base = join(pascal.(m.path))
        p = m.node["params"]
        empty!(ctx.drop_props); empty!(ctx.drop_target)
        if m.group == "session"
            push!(ctx.drop_props, "sessionId")
            ctx.alt_prefix = "Session"
            ctx.drop_target[p] = nothing
            p isa AbstractDict && haskey(p, "anyOf") && foreach(a -> (ctx.drop_target[a] = nothing), p["anyOf"])
        end
        req = if p === nothing || is_null(p)
            ("Nothing", true)
        else
            resolve(ctx, p, base * "Request")
        end
        empty!(ctx.drop_props); empty!(ctx.drop_target)
        r = m.node["result"]
        res = (r === nothing || is_null(r)) ? ("Nothing", true) : resolve(ctx, r, base * "Result")
        ctx.alt_prefix = ""
        sigs[m.rpc] = (req[1], wrap_nullable(res[1], res[2]), req[2])
    end
    io = IOBuffer()
    header(io, "api.schema.json")
    println(io, docstr("""
    Typed request and result structs for every public runtime RPC method. Call them through
    [`ServerRpc`](@ref) (client-scoped methods) and [`SessionRpc`](@ref) (session-scoped)."""))
    println(io, "module Rpc\n\n", COMMON_IMPORTS, "import ..Events\nimport ..LifecycleDiagnostics\n")
    degraded = emit_decls(io, ctx, "Rpc.")
    for (g, cname) in (("clientSession", "CLIENT_SESSION_METHODS"), ("clientGlobal", "CLIENT_GLOBAL_METHODS"))
        println(io, docstr("""
        Runtime -> client methods ($g): wire method => (params type, result type, is notification).
        Use with [`register_request_handler!`](@ref CopilotSDK.register_request_handler!)."""))
        println(io, "const $cname = Dict{String,Tuple{Type,Type,Bool}}(")
        for m in methods
            m.group == g || continue
            req, res, _ = sigs[m.rpc]
            println(io, "    ", repr(m.rpc), " => (", req, ", ", res, ", ", get(m.node, "notification", false) === true, "),")
        end
        println(io, ")\n")
    end
    println(io, "end # module Rpc\n")
    nwrap = 0
    for (g, modname, target, targettype) in (("server", "ServerRpc", "client", "CopilotSDK.CopilotClient"),
                                             ("session", "SessionRpc", "session", "CopilotSDK.CopilotSession"))
        tree = Dict{Vector{String},Vector{Method}}()
        for m in methods
            m.group == g || continue
            push!(get!(tree, m.path[1:end-1], Method[]), m)
        end
        println(io, docstr("""
        Typed wrappers for the runtime's $g-scoped RPC methods, one submodule per namespace.
        Each takes the $(target) first, then a request struct from [`Rpc`](@ref) or its fields
        as keywords, plus an optional `timeout`. For example:
        $(g == "server" ? "`ServerRpc.Models.list(client)`" : "`SessionRpc.Tools.handle_pending_tool_call(session; request_id=id, result=\"ok\")`")."""))
        nwrap += emit_namespace(io, modname, String[], tree, g, target, targettype, sigs, 1)
        println(io)
    end
    write(out, take!(io))
    return ctx, degraded, length(methods), nwrap
end

function emit_namespace(io, modname, prefix, tree, g, target, targettype, sigs, depth)
    dots = "." ^ (depth + 1)
    println(io, "module $modname\n")
    println(io, "import $(dots)CopilotSDK")
    println(io, "import $(dots)Rpc")
    println(io, "import $(dots)Events")
    println(io, "import $(dots)LifecycleDiagnostics\n")
    n = 0
    for m in sort(get(tree, prefix, Method[]); by=m -> m.rpc)
        fname = snake(m.path[end])
        fname in MODULE_RESERVED && (fname *= "_")
        req, res, optional = sigs[m.rpc]
        req = qualify(req)
        res = qualify(res)
        sid = g == "session" ? "$target.session_id" : "nothing"
        client = g == "session" ? "$target.client" : target
        reqdoc = req == "Nothing" ? "" : ", request::$req"
        stab = get(m.node, "stability", nothing)
        lines = ["    $fname($target$reqdoc; timeout=nothing$(req == "Nothing" ? "" : ", fields...")) -> $res", "",
                 strip(doc_of(m.node)), "", "Sends `$(m.rpc)`."]
        req != "Nothing" && push!(lines, "Pass a [`$req`](@ref) or its fields as keywords.")
        stab == "experimental" && push!(lines, "", "!!! warning \"Experimental\"\n    This method may change or be removed in future runtime versions.")
        print(io, docstr(join(lines, "\n")))
        if req == "Nothing"
            println(io, "$fname($target::$targettype; timeout=nothing) =\n    CopilotSDK._typed_call($client, $sid, $(repr(m.rpc)), Nothing, nothing, (;), $res; timeout)")
        else
            println(io, "$fname($target::$targettype, request::Union{Nothing,$req}=nothing; timeout=nothing, fields...) =\n    CopilotSDK._typed_call($client, $sid, $(repr(m.rpc)), $req, request, fields, $res; timeout)")
        end
        println(io)
        n += 1
    end
    subs = sort(unique([k[length(prefix)+1] for k in keys(tree) if length(k) > length(prefix) && k[1:length(prefix)] == prefix]))
    for s in subs
        n += emit_namespace(io, type_name(pascal(s)), [prefix; s], tree, g, target, targettype, sigs, depth + 1)
        println(io)
    end
    println(io, "end # module $modname")
    return n
end

const PRIMS = Set(["Nothing", "Any", "String", "Int64", "Float64", "Bool", "Vector", "Dict", "Union",
                   "CopilotSDK", "Events", "Rpc", "LifecycleDiagnostics"])
qualify(t::String) = replace(t, TYPE_TOKEN => s -> (s in PRIMS || occursin('.', s)) ? s : "Rpc." * s)

function main(args)
    dir = length(args) >= 1 ? args[1] : joinpath(GEN_DIR, "schemas")
    outdir = length(args) >= 2 ? args[2] : joinpath(dirname(GEN_DIR), "src", "generated")
    mkpath(outdir)
    enum_tags = Dict{String,String}()
    life, d1 = gen_lifecycle(dir, joinpath(outdir, "lifecycle_diagnostics.jl"), enum_tags)
    events, d2, nevents = gen_events(dir, joinpath(outdir, "session_events.jl"), enum_tags)
    rpcctx, d3, nmethods, nwrap = gen_rpc(dir, joinpath(outdir, "rpc.jl"), enum_tags, events, life)
    ndecl(ctx, k) = count(d -> d.kind == k, values(ctx.decls))
    for (name, ctx, deg) in (("lifecycle_diagnostics", life, d1), ("session_events", events, d2), ("rpc", rpcctx, d3))
        @info "$name: $(ndecl(ctx, :struct)) structs, $(ndecl(ctx, :union)) unions, $(ndecl(ctx, :enum)) enums, $deg recursive fields typed as Any"
    end
    @info "$nevents typed event types, $nmethods public methods, $nwrap client/session wrappers"
end

abspath(PROGRAM_FILE) == @__FILE__() && main(ARGS)
