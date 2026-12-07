export SessionFsProvider, LocalSessionFsProvider, SessionFsFileInfo, SessionFsByteRange,
       SessionFsSqliteResult, SessionFsWriteFailure, SessionFsSqliteTransactionFailure,
       fs_read_file, fs_write_file, fs_append_file, fs_exists, fs_stat, fs_mkdir, fs_readdir,
       fs_readdir_with_types, fs_rm, fs_rename, fs_read_file_range, fs_read_file_bytes,
       fs_write_file_bytes, fs_sqlite_query, fs_sqlite_transaction, fs_sqlite_exists

"""
    SessionFsProvider

Supertype for a session filesystem: the storage the runtime uses for a session's working
files and state when the client is created with `session_fs=...`. A provider is made per
session by `state=(; create_session_fs_provider=session -> provider)`.

Required methods (throw on failure; a missing file should throw a `SystemError`/`IOError`
with `ENOENT`, which the runtime sees as `ENOENT`):

- [`fs_read_file`](@ref)`(p, path) -> String`
- [`fs_write_file`](@ref)`(p, path, content; mode=nothing)` (create parent directories)
- [`fs_append_file`](@ref)`(p, path, content; mode=nothing)`
- [`fs_exists`](@ref)`(p, path) -> Bool`
- [`fs_stat`](@ref)`(p, path) -> SessionFsFileInfo`
- [`fs_mkdir`](@ref)`(p, path; recursive=false, mode=nothing)`
- [`fs_readdir`](@ref)`(p, path) -> Vector{String}`
- [`fs_readdir_with_types`](@ref)`(p, path) -> Vector` of `name => "file"|"directory"` pairs
- [`fs_rm`](@ref)`(p, path; recursive=false, force=false)`
- [`fs_rename`](@ref)`(p, src, dest)`

Optional, needed only when the matching `session_fs.capabilities` flag is set:

- `read_file_range`: [`fs_read_file_range`](@ref)`(p, path, offset, length) -> SessionFsByteRange`
- `binary`: [`fs_read_file_bytes`](@ref)`(p, path) -> Vector{UInt8}` and
  [`fs_write_file_bytes`](@ref)`(p, path, data; mode=nothing)`
- `sqlite`: [`fs_sqlite_query`](@ref), [`fs_sqlite_transaction`](@ref), [`fs_sqlite_exists`](@ref)

[`LocalSessionFsProvider`](@ref) implements everything but SQLite on a local directory.
"""
abstract type SessionFsProvider end

"""
    SessionFsFileInfo(; is_file, is_directory, size, mtime, birthtime)

What [`fs_stat`](@ref) returns. `mtime` and `birthtime` are `DateTime`s in UTC.
"""
Base.@kwdef struct SessionFsFileInfo
    is_file::Bool
    is_directory::Bool
    size::Int
    mtime::DateTime
    birthtime::DateTime
end

"""
    SessionFsByteRange(content::Vector{UInt8}, byte_length::Integer)

What [`fs_read_file_range`](@ref) returns: the bytes read and the file's total byte length.
"""
struct SessionFsByteRange
    content::Vector{UInt8}
    byte_length::Int
end

"""
    SessionFsSqliteResult(; columns, rows, rows_affected, last_insert_rowid=nothing)

What [`fs_sqlite_query`](@ref) returns (or `nothing` for statements without a result set).
"""
Base.@kwdef struct SessionFsSqliteResult
    columns::Vector{String} = String[]
    rows::Vector{Dict{String,Any}} = Dict{String,Any}[]
    rows_affected::Int = 0
    last_insert_rowid::Union{Nothing,Int} = nothing
end

"""
    SessionFsWriteFailure(message)

Throw from [`fs_write_file`](@ref) only when a failed write already changed its target, so
the runtime knows the file is no longer in its previous state.
"""
struct SessionFsWriteFailure <: Exception
    message::String
end
Base.showerror(io::IO, e::SessionFsWriteFailure) = print(io, e.message)

"""
    SessionFsSqliteTransactionFailure(message, error_class="fatal")

Throw from [`fs_sqlite_transaction`](@ref) to classify a failure: `"busyOrLocked"` (rolled
back, safe to retry), `"postCommitAmbiguous"` (never retry) or `"fatal"`.
"""
struct SessionFsSqliteTransactionFailure <: Exception
    message::String
    error_class::String
end
SessionFsSqliteTransactionFailure(message::AbstractString) = SessionFsSqliteTransactionFailure(message, "fatal")
Base.showerror(io::IO, e::SessionFsSqliteTransactionFailure) = print(io, e.message)

"""
    fs_read_file(provider, path) -> String

Read a whole file as UTF-8 text. See [`SessionFsProvider`](@ref).
"""
function fs_read_file end
"""
    fs_write_file(provider, path, content; mode=nothing)

Write text to a file, creating parent directories. See [`SessionFsProvider`](@ref).
"""
function fs_write_file end
"""
    fs_append_file(provider, path, content; mode=nothing)

Append text to a file, creating it and its parent directories. See [`SessionFsProvider`](@ref).
"""
function fs_append_file end
"""
    fs_exists(provider, path) -> Bool

Whether `path` exists. See [`SessionFsProvider`](@ref).
"""
function fs_exists end
"""
    fs_stat(provider, path) -> SessionFsFileInfo

Metadata for `path`. See [`SessionFsProvider`](@ref).
"""
function fs_stat end
"""
    fs_mkdir(provider, path; recursive=false, mode=nothing)

Create a directory (and its parents when `recursive`). See [`SessionFsProvider`](@ref).
"""
function fs_mkdir end
"""
    fs_readdir(provider, path) -> Vector{String}

Entry names of a directory. See [`SessionFsProvider`](@ref).
"""
function fs_readdir end
"""
    fs_readdir_with_types(provider, path) -> Vector

Entries of a directory as `name => "file"|"directory"` pairs (or
`Rpc.SessionFsReaddirWithTypesEntry`s). See [`SessionFsProvider`](@ref).
"""
function fs_readdir_with_types end
"""
    fs_rm(provider, path; recursive=false, force=false)

Remove a file or directory; `force` ignores a missing path. See [`SessionFsProvider`](@ref).
"""
function fs_rm end
"""
    fs_rename(provider, src, dest)

Move a file or directory. See [`SessionFsProvider`](@ref).
"""
function fs_rename end
"""
    fs_read_file_range(provider, path, offset, length) -> SessionFsByteRange

Read up to `length` bytes from byte `offset` (`length === nothing` reads to the end, `0`
only reports the size). Optional: the `read_file_range` capability.
"""
function fs_read_file_range end
"""
    fs_read_file_bytes(provider, path) -> Vector{UInt8}

Read a file's exact bytes. Optional: the `binary` capability.
"""
function fs_read_file_bytes end
"""
    fs_write_file_bytes(provider, path, data::Vector{UInt8}; mode=nothing)

Write a file's exact bytes. Optional: the `binary` capability.
"""
function fs_write_file_bytes end
"""
    fs_sqlite_query(provider, query_type, query, params) -> Union{SessionFsSqliteResult,Nothing}

Run one statement on the session's database. `query_type` is `"exec"`, `"query"` or `"run"`;
`params` is a `Dict` of bound values or `nothing`. Optional: the `sqlite` capability.
"""
function fs_sqlite_query end
"""
    fs_sqlite_transaction(provider, statements) -> Vector{SessionFsSqliteResult}

Run `statements` (each with `query`, `query_type`, `params`) atomically, one result per
statement. Optional: the `sqlite` capability.
"""
function fs_sqlite_transaction end
"""
    fs_sqlite_exists(provider) -> Bool

Whether the session has a database. Optional: the `sqlite` capability.
"""
function fs_sqlite_exists end

_supports_range(p) = applicable(fs_read_file_range, p, "", 0, nothing)
_supports_binary(p) = applicable(fs_read_file_bytes, p, "") && applicable(fs_write_file_bytes, p, "", UInt8[])
_supports_sqlite(p) = applicable(fs_sqlite_query, p, "query", "", nothing) && applicable(fs_sqlite_exists, p)

"""
    LocalSessionFsProvider(root)

A [`SessionFsProvider`](@ref) that stores everything under the local directory `root`.
Runtime paths are taken relative to `root`, and paths that would leave it are rejected.
Supports byte-range reads and binary files, not SQLite.
"""
struct LocalSessionFsProvider <: SessionFsProvider
    root::String
end

function _local_path(p::LocalSessionFsProvider, path::AbstractString)
    rel = lstrip(replace(String(path), '\\' => '/'), '/')
    root = normpath(abspath(p.root))
    full = normpath(joinpath(root, rel))
    (full == root || startswith(full, joinpath(root, ""))) ||
        throw(ArgumentError("path $(repr(path)) escapes the session filesystem root"))
    return full
end

function _ensure_parent(full)
    dir = dirname(full)
    isdir(dir) || mkpath(dir)
end

_chmod(full, mode) = mode === nothing || chmod(full, mode)

fs_read_file(p::LocalSessionFsProvider, path) = read(_local_path(p, path), String)
function fs_write_file(p::LocalSessionFsProvider, path, content; mode=nothing)
    full = _local_path(p, path)
    _ensure_parent(full)
    write(full, content)
    _chmod(full, mode)
    return nothing
end
function fs_append_file(p::LocalSessionFsProvider, path, content; mode=nothing)
    full = _local_path(p, path)
    _ensure_parent(full)
    open(io -> write(io, content), full, "a")
    _chmod(full, mode)
    return nothing
end
fs_exists(p::LocalSessionFsProvider, path) = ispath(_local_path(p, path))
function fs_stat(p::LocalSessionFsProvider, path)
    full = _local_path(p, path)
    ispath(full) || throw(SystemError("stat $(repr(String(path)))", Libc.ENOENT))
    st = stat(full)
    return SessionFsFileInfo(; is_file=isfile(st), is_directory=isdir(st), size=Int(filesize(st)),
                             mtime=Dates.unix2datetime(mtime(st)), birthtime=Dates.unix2datetime(ctime(st)))
end
function fs_mkdir(p::LocalSessionFsProvider, path; recursive=false, mode=nothing)
    full = _local_path(p, path)
    recursive ? mkpath(full) : mkdir(full)
    _chmod(full, mode)
    return nothing
end
fs_readdir(p::LocalSessionFsProvider, path) = readdir(_local_path(p, path))
function fs_readdir_with_types(p::LocalSessionFsProvider, path)
    full = _local_path(p, path)
    return [name => (isdir(joinpath(full, name)) ? "directory" : "file") for name in readdir(full)]
end
function fs_rm(p::LocalSessionFsProvider, path; recursive=false, force=false)
    rm(_local_path(p, path); recursive, force)
    return nothing
end
function fs_rename(p::LocalSessionFsProvider, src, dest)
    to = _local_path(p, dest)
    _ensure_parent(to)
    mv(_local_path(p, src), to; force=true)
    return nothing
end
function fs_read_file_range(p::LocalSessionFsProvider, path, offset, length)
    full = _local_path(p, path)
    open(full) do io
        total = Int(filesize(io))
        start = min(offset, total)
        seek(io, start)
        n = length === nothing ? total - start : min(length, total - start)
        return SessionFsByteRange(read(io, n), total)
    end
end
fs_read_file_bytes(p::LocalSessionFsProvider, path) = read(_local_path(p, path))
fs_write_file_bytes(p::LocalSessionFsProvider, path, data; mode=nothing) = fs_write_file(p, path, data; mode)

const _B64 = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function _base64(data::AbstractVector{UInt8})
    out = IOBuffer()
    n = length(data)
    for i in 1:3:n
        b1 = UInt32(data[i])
        b2 = i + 1 <= n ? UInt32(data[i+1]) : UInt32(0)
        b3 = i + 2 <= n ? UInt32(data[i+2]) : UInt32(0)
        v = (b1 << 16) | (b2 << 8) | b3
        write(out, _B64[(v >> 18) & 0x3f + 1], _B64[(v >> 12) & 0x3f + 1])
        write(out, i + 1 <= n ? _B64[(v >> 6) & 0x3f + 1] : UInt8('='))
        write(out, i + 2 <= n ? _B64[v & 0x3f + 1] : UInt8('='))
    end
    return String(take!(out))
end

function _unbase64(s::AbstractString)
    bytes = codeunits(s)
    length(bytes) % 4 == 0 || throw(ArgumentError("invalid base64 content"))
    lookup = fill(0xff, 256)
    for (i, c) in enumerate(_B64)
        lookup[c+1] = UInt8(i - 1)
    end
    out = UInt8[]
    for i in 1:4:length(bytes)
        quad = bytes[i:i+3]
        pad = count(==(UInt8('=')), quad)
        (pad > 2 || any(==(UInt8('=')), quad[1:4-pad]) || (pad > 0 && i + 3 != length(bytes))) &&
            throw(ArgumentError("invalid base64 content"))
        v = UInt32(0)
        for c in quad[1:4-pad]
            d = lookup[c+1]
            d == 0xff && throw(ArgumentError("invalid base64 content"))
            v = (v << 6) | d
        end
        v <<= 6 * pad
        push!(out, UInt8((v >> 16) & 0xff))
        pad < 2 && push!(out, UInt8((v >> 8) & 0xff))
        pad < 1 && push!(out, UInt8(v & 0xff))
    end
    return out
end

const _MAX_SAFE_INT = 9_007_199_254_740_991
const _MAX_BINARY_BYTES = (64 * 1024 * 1024 - 1024) ÷ 4 * 3

_safe_position(x) = x isa Integer && !(x isa Bool) && 0 <= x <= _MAX_SAFE_INT

function _is_enoent(err)
    err isa SystemError && return err.errnum == Libc.ENOENT
    err isa Base.IOError && return err.code == Base.UV_ENOENT
    return false
end

function _fs_error(err; write_changed=nothing)
    msg = err isa ErrorException ? err.msg : sprint(showerror, err)
    return Rpc.SessionFsError(; code=_is_enoent(err) ? "ENOENT" : "UNKNOWN", message=msg,
                              write_changed=write_changed)
end

_iso(t::DateTime) = Dates.format(t, dateformat"yyyy-mm-ddTHH:MM:SS.sss") * "Z"
_iso(t) = string(t)

_fs_entry(e::Rpc.SessionFsReaddirWithTypesEntry) = e
_fs_entry(e::Pair) = Rpc.SessionFsReaddirWithTypesEntry(; name=string(e.first), type=string(e.second))
_fs_entry(e) = Rpc.SessionFsReaddirWithTypesEntry(; name=string(e.name), type=string(e.type))

function _sqlite_result(r)
    r isa Rpc.SessionFsSqliteQueryResult && return r
    r === nothing && return Rpc.SessionFsSqliteQueryResult(; rows=Dict{String,Any}[], columns=String[], rows_affected=0)
    return Rpc.SessionFsSqliteQueryResult(; rows=r.rows, columns=r.columns, rows_affected=r.rows_affected,
                                          last_insert_rowid=r.last_insert_rowid)
end

_try_error(f) = try
    f()
    nothing
catch err
    _fs_error(err)
end

"""
    _session_fs_call(provider, method, req) -> result

Run one `sessionFs.*` request against `provider`. Provider failures become the
`SessionFsError` in the result, except SQLite query/exists, whose errors propagate.
"""
function _session_fs_call(p, method::AbstractString, req)
    if method == "sessionFs.readFile"
        try
            Rpc.SessionFsReadFileResult(; content=string(fs_read_file(p, req.path)))
        catch err
            Rpc.SessionFsReadFileResult(; content="", error=_fs_error(err))
        end
    elseif method == "sessionFs.readFileBytes"
        try
            _supports_binary(p) || error("Binary reads are not supported by this provider")
            data = fs_read_file_bytes(p, req.path)
            length(data) > _MAX_BINARY_BYTES && error("sessionFs.readFileBytes content exceeds the binary read limit")
            Rpc.SessionFsReadFileBytesResult(; content=_base64(data))
        catch err
            Rpc.SessionFsReadFileBytesResult(; content="", error=_fs_error(err))
        end
    elseif method == "sessionFs.readFileRange"
        try
            len = req.length
            (_safe_position(req.offset) && (len === nothing || _safe_position(len))) ||
                error("SessionFs byte offset and length must be non-negative safe integers")
            _supports_range(p) || error("Byte-range reads are not supported by this SessionFs provider")
            r = fs_read_file_range(p, req.path, Int(req.offset), len === nothing ? nothing : Int(len))
            _safe_position(r.byte_length) || error("SessionFs byte length must be a non-negative safe integer")
            available = max(0, r.byte_length - req.offset)
            length(r.content) == min(available, something(len, available)) ||
                error("SessionFs returned an incorrect byte range length")
            Rpc.SessionFsReadFileRangeResult(; content=_base64(r.content), byte_length=r.byte_length)
        catch err
            Rpc.SessionFsReadFileRangeResult(; content="", byte_length=0, error=_fs_error(err))
        end
    elseif method == "sessionFs.writeFile"
        try
            fs_write_file(p, req.path, req.content; mode=req.mode)
            nothing
        catch err
            _fs_error(err; write_changed=err isa SessionFsWriteFailure ? true : nothing)
        end
    elseif method == "sessionFs.writeFileBytes"
        _try_error() do
            _supports_binary(p) || error("Binary writes are not supported by this provider")
            data = _unbase64(req.content)
            length(data) > _MAX_BINARY_BYTES && error("sessionFs.writeFileBytes content exceeds the binary write limit")
            fs_write_file_bytes(p, req.path, data; mode=req.mode)
        end
    elseif method == "sessionFs.appendFile"
        _try_error(() -> fs_append_file(p, req.path, req.content; mode=req.mode))
    elseif method == "sessionFs.exists"
        Rpc.SessionFsExistsResult(; exists=try
            fs_exists(p, req.path) === true
        catch
            false
        end)
    elseif method == "sessionFs.stat"
        try
            info = fs_stat(p, req.path)
            Rpc.SessionFsStatResult(; is_file=info.is_file, is_directory=info.is_directory, size=info.size,
                                    mtime=_iso(info.mtime), birthtime=_iso(info.birthtime))
        catch err
            now = _iso(Dates.now(Dates.UTC))
            Rpc.SessionFsStatResult(; is_file=false, is_directory=false, size=0, mtime=now, birthtime=now,
                                    error=_fs_error(err))
        end
    elseif method == "sessionFs.mkdir"
        _try_error(() -> fs_mkdir(p, req.path; recursive=something(req.recursive, false), mode=req.mode))
    elseif method == "sessionFs.readdir"
        try
            Rpc.SessionFsReaddirResult(; entries=String[string(e) for e in fs_readdir(p, req.path)])
        catch err
            Rpc.SessionFsReaddirResult(; entries=String[], error=_fs_error(err))
        end
    elseif method == "sessionFs.readdirWithTypes"
        try
            Rpc.SessionFsReaddirWithTypesResult(; entries=[_fs_entry(e) for e in fs_readdir_with_types(p, req.path)])
        catch err
            Rpc.SessionFsReaddirWithTypesResult(; entries=Rpc.SessionFsReaddirWithTypesEntry[], error=_fs_error(err))
        end
    elseif method == "sessionFs.rm"
        _try_error(() -> fs_rm(p, req.path; recursive=something(req.recursive, false), force=something(req.force, false)))
    elseif method == "sessionFs.rename"
        _try_error(() -> fs_rename(p, req.src, req.dest))
    elseif method == "sessionFs.sqliteQuery"
        _supports_sqlite(p) || return Rpc.SessionFsSqliteQueryResult(; rows=Dict{String,Any}[], columns=String[],
            rows_affected=0, error=Rpc.SessionFsError(; code="UNKNOWN",
                                                      message="SQLite is not supported by this SessionFs provider"))
        _sqlite_result(fs_sqlite_query(p, string(req.query_type), req.query, req.params))
    elseif method == "sessionFs.sqliteTransaction"
        fail(class, msg) = Rpc.SessionFsSqliteTransactionResult(; results=Rpc.SessionFsSqliteQueryResult[],
            error=Rpc.SessionFsSqliteTransactionError(; error_class=class, message=msg))
        applicable(fs_sqlite_transaction, p, Any[]) && _supports_sqlite(p) ||
            return fail("fatal", "SQLite is not supported by this SessionFs provider")
        stmts = [(; query=s.query, query_type=string(s.query_type), params=s.params) for s in req.statements]
        try
            Rpc.SessionFsSqliteTransactionResult(; results=[_sqlite_result(r) for r in fs_sqlite_transaction(p, stmts)])
        catch err
            err isa SessionFsSqliteTransactionFailure ? fail(err.error_class, err.message) :
                fail("fatal", err isa ErrorException ? err.msg : sprint(showerror, err))
        end
    elseif method == "sessionFs.sqliteExists"
        Rpc.SessionFsSqliteExistsResult(; exists=_supports_sqlite(p) && fs_sqlite_exists(p) === true)
    else
        throw(RpcError(-32601, "Unhandled method $method"))
    end
end

function _session_fs_config(::Nothing)
    return nothing
end

function _session_fs_config(cfg)
    d = Dict{String,Any}(string(k) => v for (k, v) in pairs(cfg))
    for key in ("initial_working_directory", "session_state_path")
        v = get(d, key, nothing)
        v isa AbstractString && !isempty(v) || throw(ArgumentError("session_fs.$key is required"))
    end
    conventions = string(get(d, "conventions", ""))
    conventions in ("posix", "windows") ||
        throw(ArgumentError("session_fs.conventions must be either \"posix\" or \"windows\""))
    d["conventions"] = conventions
    caps = get(d, "capabilities", nothing)
    if caps !== nothing
        c = Dict{String,Bool}()
        for (k, v) in pairs(caps)
            key = string(k)
            key = key == "readFileRange" ? "read_file_range" : key
            key in ("read_file_range", "sqlite", "binary") ||
                throw(ArgumentError("unknown session_fs capability `$k`"))
            c[key] = v === true
        end
        d["capabilities"] = c
    end
    return d
end

function _check_session_fs_provider(client, provider)
    cfg = client.session_fs
    caps = cfg === nothing ? nothing : get(cfg, "capabilities", nothing)
    caps === nothing && return provider
    get(caps, "read_file_range", false) && !_supports_range(provider) &&
        throw(ArgumentError("SessionFs capabilities declare byte-range reads but the provider has no fs_read_file_range method"))
    get(caps, "sqlite", false) && !_supports_sqlite(provider) &&
        throw(ArgumentError("SessionFs capabilities declare SQLite support but the provider has no fs_sqlite_query/fs_sqlite_exists methods"))
    get(caps, "binary", false) && !_supports_binary(provider) &&
        throw(ArgumentError("SessionFs capabilities declare binary support but the provider has no fs_read_file_bytes/fs_write_file_bytes methods"))
    return provider
end

function _session_fs_provider(client, session_id::AbstractString)
    session = @lock client.lock get(client.sessions, session_id, nothing)
    if session !== nothing
        p = session.callbacks.session_fs_provider
        p === nothing && throw(RpcError(-32603, "Session $session_id has no SessionFs provider"))
        return p
    end
    resolve = client.resolve_session_fs_provider
    resolve === nothing && throw(RpcError(-32603, "unknown session $session_id"))
    cache = @lock client.lock get!(Dict{String,Any}, client.extras, :session_fs_resolved)
    p = @lock client.lock get(cache, session_id, nothing)
    p === nothing || return p
    p = _check_session_fs_provider(client, Base.invokelatest(resolve, String(session_id)))
    @lock client.lock (p = get!(cache, String(session_id), p))
    return p
end

function _register_session_fs_handlers!(client)
    for (method, (Req, _, _)) in Rpc.CLIENT_SESSION_METHODS
        startswith(method, "sessionFs.") || continue
        client.request_handlers[method] = function (params)
            req = try
                from_dict(Req, params)
            catch err
                err isa ArgumentError || rethrow()
                throw(RpcError(-32602, err.msg))
            end
            provider = _session_fs_provider(client, req.session_id)
            result = Base.invokelatest(_session_fs_call, provider, method, req)
            return result === nothing ? nothing : to_dict(result)
        end
    end
    return nothing
end

function _setup_session_fs!(client)
    cfg = client.session_fs
    cfg === nothing && return nothing
    caps = get(cfg, "capabilities", nothing)
    req = Rpc.SessionFsSetProviderRequest(; initial_cwd=cfg["initial_working_directory"],
        session_state_path=cfg["session_state_path"], conventions=cfg["conventions"],
        capabilities=caps === nothing ? nothing :
            Rpc.SessionFsSetProviderCapabilities(; sqlite=get(caps, "sqlite", nothing), binary=get(caps, "binary", nothing),
                                                 read_file_range=get(caps, "read_file_range", nothing)))
    request(client.conn, "sessionFs.setProvider", to_dict(req); timeout=client.request_timeout)
    return nothing
end
