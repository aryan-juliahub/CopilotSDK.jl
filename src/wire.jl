"""
    CopilotObject

Supertype of every generated wire struct (RPC requests and results, event payloads).

A `CopilotObject` has snake_case fields (`obj.tool_call_id`) and also reads like the
wire `Dict` it came from (`obj["toolCallId"]`, `get`, `haskey`, iteration over
camelCase keys). Keys the schema does not know are kept in `obj._unknown` and written
back out, so decoding and re-encoding loses nothing.

Construct one with keywords (`T(; field=value)`) or positionally in schema order.
Nested values may be given as `Dict`s or strings; they are decoded into their types.
"""
abstract type CopilotObject <: AbstractDict{String,Any} end

"""
    CopilotEnum{Name}(value)

A string enum from the schema, e.g. `Rpc.PermissionMode("manual")`. Values the schema
does not list are kept as-is, so newer runtimes do not break decoding; check with
[`isknown`](@ref). Compares equal to its string value.
"""
struct CopilotEnum{Name}
    value::String
    CopilotEnum{Name}(value::AbstractString) where {Name} = new{Name}(String(value))
end

"""
    UnknownVariant{Union}

A union member whose discriminator value this SDK version does not know. All of its
wire fields are kept in `_unknown` and round-trip unchanged.
"""
struct UnknownVariant{Name} <: CopilotObject
    _unknown::Dict{String,Any}
end

"""
    _wire_spec(T) -> Tuple

Per generated struct: one `(wire_name, required, const_value)` entry per field, in
field order. `const_value` is `nothing` unless the schema fixes the field's value.
"""
_wire_spec(::Type{<:CopilotObject}) = ()

"""
    _union_spec(U) -> (discriminator, values, types)

Per generated union: the discriminating wire key, its known values and the member
type for each value.
"""
_union_spec(::Type) = nothing

"""Known values of a generated enum, in schema order."""
_enum_values(::Type{<:CopilotEnum}) = ()

isknown(e::CopilotEnum) = e.value in _enum_values(typeof(e))
isknown(::UnknownVariant) = false
isknown(::CopilotObject) = true

Base.string(e::CopilotEnum) = e.value
Base.:(==)(a::CopilotEnum, b::CopilotEnum) = typeof(a) === typeof(b) && a.value == b.value
Base.:(==)(a::CopilotEnum, b::AbstractString) = a.value == b
Base.:(==)(a::AbstractString, b::CopilotEnum) = a == b.value
Base.isequal(a::CopilotEnum, b::AbstractString) = a.value == b
Base.isequal(a::AbstractString, b::CopilotEnum) = a == b.value
Base.hash(e::CopilotEnum, h::UInt) = hash(e.value, h)
Base.convert(::Type{CopilotEnum{N}}, s::AbstractString) where {N} = CopilotEnum{N}(s)
Base.show(io::IO, e::CopilotEnum{N}) where {N} = print(io, N, "(", repr(e.value), ")")
JSON.lower(e::CopilotEnum) = e.value

# The generic functions below take `@nospecialize` arguments so that one compiled
# method serves every generated type instead of one specialization per struct.
function _spec_index(@nospecialize(spec::Tuple), @nospecialize(key))
    key isa AbstractString || return nothing
    for i in eachindex(spec)
        spec[i][1] == key && return i
    end
    return nothing
end

function _wire_pairs(@nospecialize(o::CopilotObject))
    spec = _wire_spec(typeof(o))
    out = Pair{String,Any}[]
    for i in eachindex(spec)
        v = getfield(o, i)
        (v !== nothing || spec[i][2]) && push!(out, spec[i][1] => v)
    end
    for (k, v) in getfield(o, :_unknown)
        i = _spec_index(spec, k)
        (i === nothing || (getfield(o, i) === nothing && !spec[i][2])) && push!(out, k => v)
    end
    return out
end

Base.iterate(@nospecialize(o::CopilotObject)) = iterate(o, (_wire_pairs(o), 1))
Base.iterate(@nospecialize(::CopilotObject), (pairs, i)::Tuple{Vector{Pair{String,Any}},Int}) =
    i > length(pairs) ? nothing : (pairs[i], (pairs, i + 1))
Base.length(@nospecialize(o::CopilotObject)) = length(_wire_pairs(o))

function Base.get(@nospecialize(o::CopilotObject), @nospecialize(key), @nospecialize(default))
    spec = _wire_spec(typeof(o))
    i = _spec_index(spec, key)
    unknown = getfield(o, :_unknown)
    i === nothing && return get(unknown, key, default)
    v = getfield(o, i)
    (v !== nothing || spec[i][2] || haskey(unknown, key)) && return v
    return default
end

const _MISSING = gensym(:missing)
Base.haskey(@nospecialize(o::CopilotObject), @nospecialize(key)) = get(o, key, _MISSING) !== _MISSING
function Base.getindex(@nospecialize(o::CopilotObject), @nospecialize(key))
    v = get(o, key, _MISSING)
    v === _MISSING && throw(KeyError(key))
    return v
end

"""
    to_dict(x) -> Dict{String,Any}

The wire form of a generated value: camelCase keys, enums as strings, nested objects
as `Dict`s. Inverse of `from_dict`.
"""
function to_dict(@nospecialize(o::CopilotObject))
    d = JsonDict()
    for (k, v) in _wire_pairs(o)
        d[k] = _to_json(v)
    end
    return d
end
_to_json(@nospecialize(o::CopilotObject)) = to_dict(o)
_to_json(@nospecialize(e::CopilotEnum)) = e.value
_to_json(@nospecialize(v::AbstractVector)) = Any[_to_json(x) for x in v]
function _to_json(@nospecialize(d::AbstractDict))
    out = JsonDict()
    for (k, v) in d
        out[string(k)] = _to_json(v)
    end
    return out
end
_to_json(@nospecialize(x)) = x

"""
    from_dict(T, x)

Decode the wire value `x` (as parsed from JSON) into `T`. Throws `ArgumentError` when
`x` does not fit, e.g. a required field is missing or has the wrong JSON type.
"""
from_dict(@nospecialize(T::Type), @nospecialize(x)) = _decode(T, x)

_bad(@nospecialize(T), @nospecialize(x)) = throw(ArgumentError("cannot decode $(repr(x; context=:limit => true)) as $T"))

function _decode(@nospecialize(T::Type), @nospecialize(x))
    T === Any && return x
    x isa T && return x
    if T isa Union
        x === nothing && Nothing <: T && return nothing
        S = Base.nonnothingtype(T)
        S !== T && return _decode(S, x)
        return _decode_union(T, x)
    end
    return _decode_value(T, x)
end

_decode_value(@nospecialize(T), @nospecialize(x)) = _bad(T, x)
_decode_value(::Type{String}, x::AbstractString) = String(x)
_decode_value(::Type{Int64}, x::Bool) = _bad(Int64, x)
_decode_value(::Type{Int64}, x::Integer) = Int64(x)
_decode_value(::Type{Int64}, x::AbstractFloat) = isinteger(x) ? Int64(x) : _bad(Int64, x)
_decode_value(::Type{Float64}, x::Bool) = _bad(Float64, x)
_decode_value(::Type{Float64}, x::Real) = Float64(x)
_decode_value(@nospecialize(T::Type{<:CopilotEnum}), x::AbstractString) = T(x)
function _decode_value(@nospecialize(T::Type{<:Vector}), @nospecialize(x::AbstractVector))
    E = eltype(T)
    out = T(undef, length(x))
    for (i, v) in enumerate(x)
        out[i] = _decode(E, v)
    end
    return out
end
function _decode_value(@nospecialize(T::Type{<:Dict}), @nospecialize(x::AbstractDict))
    keytype(T) === String || _bad(T, x)
    V = valtype(T)
    out = T()
    for (k, v) in x
        out[string(k)] = _decode(V, v)
    end
    return out
end
_decode_value(@nospecialize(T::Type{<:CopilotObject}), @nospecialize(x::AbstractDict)) = _decode_object(T, x)
function _decode_value(@nospecialize(T::Type{<:UnknownVariant}), @nospecialize(x::AbstractDict))
    raw = JsonDict()
    for (k, v) in x
        raw[string(k)] = v
    end
    return T(raw)
end

_json_kind(@nospecialize(x)) = x isa AbstractString ? :string : x isa Bool ? :bool : x isa Number ? :number :
                x isa AbstractVector ? :array : x isa AbstractDict ? :object : :null
_type_kind(@nospecialize(T)) = T <: AbstractString || T <: CopilotEnum ? :string : T === Bool ? :bool :
                T <: Number ? :number : T <: AbstractVector ? :array : :object

function _decode_union(@nospecialize(U::Type), @nospecialize(x))
    spec = _union_spec(U)
    if spec === nothing
        k = _json_kind(x)
        for T in Base.uniontypes(U)
            _type_kind(T) === k && return _decode(T, x)
        end
        _bad(U, x)
    end
    x isa AbstractDict || _bad(U, x)
    disc, values, types = spec
    v = get(x, disc, _MISSING)
    i = v === _MISSING ? nothing : findfirst(isequal(v), values)
    i === nothing && return _decode_unknown(U, x)
    return _decode(types[i], x)
end

function _decode_unknown(@nospecialize(U::Type), @nospecialize(x))
    for T in Base.uniontypes(U)
        T <: UnknownVariant && return _decode(T, x)
    end
    _bad(U, x)
end

function _decode_object(@nospecialize(T::Type{<:CopilotObject}), @nospecialize(x::AbstractDict))
    spec = _wire_spec(T)
    ftypes = fieldtypes(T)
    vals = Vector{Any}(undef, length(spec) + 1)
    unknown = JsonDict()
    for i in eachindex(spec)
        wire, required, _ = spec[i]
        v = get(x, wire, _MISSING)
        if v === _MISSING
            required && !(Nothing <: ftypes[i]) &&
                throw(ArgumentError("$T: missing required field \"$wire\""))
            vals[i] = nothing
        else
            vals[i] = try
                _decode(ftypes[i], v)
            catch err
                err isa ArgumentError || rethrow()
                throw(ArgumentError("$T.$(fieldname(T, i)) (\"$wire\"): $(err.msg)"))
            end
            v === nothing && !required && (unknown[wire] = nothing)
        end
    end
    for (k, v) in x
        k = string(k)
        _spec_index(spec, k) === nothing && (unknown[k] = v)
    end
    vals[end] = unknown
    return T(vals...)
end

_coerce(@nospecialize(T::Type), @nospecialize(v)) = v isa T ? v : _decode(T, v)

(::Type{T})(; kwargs...) where {T<:CopilotObject} = _construct_kw(T, values(kwargs))
(::Type{T})(args...) where {T<:CopilotObject} = _construct_positional(T, args)

function _construct_kw(@nospecialize(T::Type{<:CopilotObject}), @nospecialize(kwargs::NamedTuple))
    spec = _wire_spec(T)
    names = fieldnames(T)
    ftypes = fieldtypes(T)
    for k in keys(kwargs)
        k in names || throw(ArgumentError("$T has no field `$k`"))
    end
    vals = Vector{Any}(undef, length(spec) + 1)
    for i in eachindex(spec)
        name = names[i]
        vals[i] = if haskey(kwargs, name)
            _coerce(ftypes[i], kwargs[name])
        elseif spec[i][3] !== nothing
            spec[i][3]
        elseif Nothing <: ftypes[i]
            nothing
        else
            throw(UndefKeywordError(name))
        end
    end
    vals[end] = haskey(kwargs, :_unknown) ? JsonDict(kwargs[:_unknown]) : JsonDict()
    return T(vals...)
end

function _construct_positional(@nospecialize(T::Type{<:CopilotObject}), @nospecialize(args::Tuple))
    n = length(_wire_spec(T))
    length(args) == n || throw(MethodError(T, args))
    ftypes = fieldtypes(T)
    return T((_coerce(ftypes[i], args[i]) for i in 1:n)..., JsonDict())
end

function _typed_call(client, session_id, method::String, @nospecialize(Req::Type), @nospecialize(request),
                     @nospecialize(kwargs), @nospecialize(Res::Type); timeout=nothing)
    if request === nothing && Req !== Nothing
        if session_id !== nothing && :session_id in fieldnames(Req) && !haskey(kwargs, :session_id)
            kwargs = (; session_id=session_id, kwargs...)
        end
        request = Req(; kwargs...)
    elseif !isempty(kwargs)
        throw(ArgumentError("$method: pass either a request object or keyword fields, not both"))
    end
    params = request === nothing ? JsonDict() : to_dict(request)
    session_id === nothing || (params["sessionId"] = session_id)
    raw = timeout === nothing ? rpc(client, method, params) : rpc(client, method, params; timeout=timeout)
    return Res === Nothing ? nothing : _decode(Res, raw)
end
