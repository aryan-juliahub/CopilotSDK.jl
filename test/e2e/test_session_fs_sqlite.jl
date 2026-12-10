# Port of upstream python/e2e/test_session_fs_sqlite_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_session_fs_sqlite
using Test, CopilotSDK, JSON, ..E2E
using CopilotSDK: Dates, Libdl

const SESSION_STATE_PATH = joinpath(realpath(mktempdir(; prefix="copilot-sessionfs-sqlite-")), "session-state")
const SESSION_FS_CONFIG = (; initial_working_directory="/", session_state_path=SESSION_STATE_PATH,
                           conventions="posix", capabilities=(; sqlite=true))

# Minimal bindings to the system SQLite library, enough to back the provider with a real database.
const LIBSQLITE = let
    found = nothing
    for name in ("libsqlite3", "libsqlite3.so.0", "/usr/lib/libsqlite3.dylib")
        h = Libdl.dlopen(name; throw_error=false)
        h === nothing || (found = h; break)
    end
    found
end
sym(name) = Libdl.dlsym(LIBSQLITE, name)

errmsg(db) = unsafe_string(ccall(sym(:sqlite3_errmsg), Cstring, (Ptr{Cvoid},), db))

function sqlite_open()
    ref = Ref{Ptr{Cvoid}}()
    ccall(sym(:sqlite3_open), Cint, (Cstring, Ref{Ptr{Cvoid}}), ":memory:", ref) == 0 || error("sqlite3_open failed")
    ccall(sym(:sqlite3_busy_timeout), Cint, (Ptr{Cvoid}, Cint), ref[], 5000)
    return ref[]
end

function sqlite_exec(db, sql)
    rc = ccall(sym(:sqlite3_exec), Cint, (Ptr{Cvoid}, Cstring, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
               db, sql, C_NULL, C_NULL, C_NULL)
    rc == 0 || error(errmsg(db))
end

function bind!(db, stmt, params)
    params === nothing && return
    for (k, v) in params
        key = string(k)
        idx = 0
        for name in (first(key) in ":@\$" ? [key] : [":" * key, "@" * key, "\$" * key])
            idx = ccall(sym(:sqlite3_bind_parameter_index), Cint, (Ptr{Cvoid}, Cstring), stmt, name)
            idx > 0 && break
        end
        idx == 0 && continue
        rc = if v === nothing
            ccall(sym(:sqlite3_bind_null), Cint, (Ptr{Cvoid}, Cint), stmt, idx)
        elseif v isa Integer || (v isa AbstractFloat && isinteger(v) && abs(v) < 2^53)
            ccall(sym(:sqlite3_bind_int64), Cint, (Ptr{Cvoid}, Cint, Int64), stmt, idx, Int64(v))
        elseif v isa AbstractFloat
            ccall(sym(:sqlite3_bind_double), Cint, (Ptr{Cvoid}, Cint, Cdouble), stmt, idx, v)
        else
            s = string(v)
            ccall(sym(:sqlite3_bind_text), Cint, (Ptr{Cvoid}, Cint, Cstring, Cint, Ptr{Cvoid}),
                  stmt, idx, s, sizeof(s), reinterpret(Ptr{Cvoid}, -1))
        end
        rc == 0 || error(errmsg(db))
    end
end

function column_value(stmt, i)
    t = ccall(sym(:sqlite3_column_type), Cint, (Ptr{Cvoid}, Cint), stmt, i)
    t == 1 && return ccall(sym(:sqlite3_column_int64), Int64, (Ptr{Cvoid}, Cint), stmt, i)
    t == 2 && return ccall(sym(:sqlite3_column_double), Cdouble, (Ptr{Cvoid}, Cint), stmt, i)
    t == 5 && return nothing
    p = ccall(sym(:sqlite3_column_text), Ptr{UInt8}, (Ptr{Cvoid}, Cint), stmt, i)
    return p == C_NULL ? nothing : unsafe_string(p)
end

function sqlite_statement(db, sql, params)
    ref = Ref{Ptr{Cvoid}}()
    ccall(sym(:sqlite3_prepare_v2), Cint, (Ptr{Cvoid}, Cstring, Cint, Ref{Ptr{Cvoid}}, Ptr{Cvoid}),
          db, sql, -1, ref, C_NULL) == 0 || error(errmsg(db))
    stmt = ref[]
    try
        bind!(db, stmt, params)
        n = ccall(sym(:sqlite3_column_count), Cint, (Ptr{Cvoid},), stmt)
        columns = [unsafe_string(ccall(sym(:sqlite3_column_name), Cstring, (Ptr{Cvoid}, Cint), stmt, i)) for i in 0:n-1]
        rows = Dict{String,Any}[]
        while true
            rc = ccall(sym(:sqlite3_step), Cint, (Ptr{Cvoid},), stmt)
            rc == 101 && break
            rc == 100 || error(errmsg(db))
            push!(rows, Dict{String,Any}(columns[i+1] => column_value(stmt, i) for i in 0:n-1))
        end
        return columns, rows
    finally
        ccall(sym(:sqlite3_finalize), Cint, (Ptr{Cvoid},), stmt)
    end
end

mutable struct InMemorySqliteProvider <: SessionFsProvider
    session_id::String
    calls::Vector{Dict{String,String}}
    files::Dict{String,String}
    dirs::Set{String}
    db::Union{Nothing,Ptr{Cvoid}}
end
InMemorySqliteProvider(sid, calls) = InMemorySqliteProvider(sid, calls, Dict{String,String}(), Set(["/"]), nothing)

enoent(path) = SystemError(path, Libc.ENOENT)
function ensure_parent!(p, path)
    parts = split(rstrip(path, '/'), '/')
    for i in 1:length(parts)-1
        push!(p.dirs, isempty(join(parts[1:i], "/")) ? "/" : join(parts[1:i], "/"))
    end
end
children(p, path, set) = (prefix = rstrip(path, '/') * "/";
    Set(String(split(q[length(prefix)+1:end], '/')[1]) for q in set if startswith(q, prefix) && length(q) > length(prefix)))

CopilotSDK.fs_read_file(p::InMemorySqliteProvider, path) = haskey(p.files, path) ? p.files[path] : throw(enoent(path))
CopilotSDK.fs_write_file(p::InMemorySqliteProvider, path, content; mode=nothing) =
    (ensure_parent!(p, path); p.files[path] = content; nothing)
CopilotSDK.fs_append_file(p::InMemorySqliteProvider, path, content; mode=nothing) =
    (ensure_parent!(p, path); p.files[path] = get(p.files, path, "") * content; nothing)
CopilotSDK.fs_exists(p::InMemorySqliteProvider, path) = haskey(p.files, path) || path in p.dirs
function CopilotSDK.fs_stat(p::InMemorySqliteProvider, path)
    now = Dates.now(Dates.UTC)
    path in p.dirs && return SessionFsFileInfo(; is_file=false, is_directory=true, size=0, mtime=now, birthtime=now)
    haskey(p.files, path) || throw(enoent(path))
    return SessionFsFileInfo(; is_file=true, is_directory=false, size=sizeof(p.files[path]), mtime=now, birthtime=now)
end
function CopilotSDK.fs_mkdir(p::InMemorySqliteProvider, path; recursive=false, mode=nothing)
    recursive ? ensure_parent!(p, rstrip(path, '/') * "/x") : push!(p.dirs, path)
    return nothing
end
CopilotSDK.fs_readdir(p::InMemorySqliteProvider, path) = sort!(collect(union(children(p, path, keys(p.files)), children(p, path, p.dirs))))
function CopilotSDK.fs_readdir_with_types(p::InMemorySqliteProvider, path)
    dirs = children(p, path, p.dirs)
    files = setdiff(children(p, path, keys(p.files)), dirs)
    return sort!([[n => "directory" for n in dirs]; [n => "file" for n in files]]; by=first)
end
CopilotSDK.fs_rm(p::InMemorySqliteProvider, path; kwargs...) = (delete!(p.files, path); delete!(p.dirs, path); nothing)
function CopilotSDK.fs_rename(p::InMemorySqliteProvider, src, dest)
    haskey(p.files, src) && (ensure_parent!(p, dest); p.files[dest] = pop!(p.files, src))
    return nothing
end

database!(p::InMemorySqliteProvider) = p.db === nothing ? (p.db = sqlite_open()) : p.db

function run_statement(p, db, query_type, query, params; commit=true)
    push!(p.calls, Dict("sessionId" => p.session_id, "queryType" => string(query_type), "query" => query))
    trimmed = strip(query)
    isempty(trimmed) && return SessionFsSqliteResult()
    if query_type == "exec"
        commit ? sqlite_exec(db, trimmed) : sqlite_statement(db, trimmed, nothing)
        return SessionFsSqliteResult()
    elseif query_type == "query"
        columns, rows = sqlite_statement(db, trimmed, params)
        return SessionFsSqliteResult(; columns, rows)
    end
    sqlite_statement(db, trimmed, params)
    changes = ccall(sym(:sqlite3_changes), Cint, (Ptr{Cvoid},), db)
    rowid = ccall(sym(:sqlite3_last_insert_rowid), Int64, (Ptr{Cvoid},), db)
    inserted = occursin(r"^\s*(INSERT|REPLACE)"i, trimmed) && rowid > 0
    return SessionFsSqliteResult(; rows_affected=changes, last_insert_rowid=inserted ? rowid : nothing)
end

CopilotSDK.fs_sqlite_query(p::InMemorySqliteProvider, query_type, query, params) =
    run_statement(p, database!(p), query_type, query, params)
function CopilotSDK.fs_sqlite_transaction(p::InMemorySqliteProvider, statements)
    db = database!(p)
    sqlite_exec(db, "BEGIN IMMEDIATE")
    results = try
        [run_statement(p, db, s.query_type, s.query, s.params; commit=false) for s in statements]
    catch err
        sqlite_exec(db, "ROLLBACK")
        msg = err isa ErrorException ? err.msg : sprint(showerror, err)
        throw(SessionFsSqliteTransactionFailure(msg, occursin(r"locked|busy", msg) ? "busyOrLocked" : "fatal"))
    end
    try
        sqlite_exec(db, "COMMIT")
    catch err
        throw(SessionFsSqliteTransactionFailure(sprint(showerror, err), "postCommitAmbiguous"))
    end
    return results
end
CopilotSDK.fs_sqlite_exists(p::InMemorySqliteProvider) = p.db !== nothing

sqlite_client(ctx) = e2e_client(ctx; inprocess=false, session_fs=SESSION_FS_CONFIG)

E2E.e2e_file("session_fs_sqlite") do ctx
    if LIBSQLITE === nothing
        @test_skip "no system libsqlite3 to back the SessionFs SQLite provider"
        return
    end

    e2e_test(ctx, "should_route_sql_queries_through_the_sessionfs_sqlite_handler") do
        calls = Dict{String,String}[]
        session = create_session(sqlite_client(ctx); on_permission_request=approve_all,
                                 state=(; create_session_fs_provider=s -> InMemorySqliteProvider(s.session_id, calls)))
        send_and_wait(session, "Use the sql tool to create a table called \"items\" with columns " *
                               "id (TEXT PRIMARY KEY) and name (TEXT). " *
                               "Then insert a row with id \"a1\" and name \"Widget\".")
        mine = filter(c -> c["sessionId"] == session.session_id, calls)
        @test !isempty(mine)
        @test any(c -> occursin("CREATE TABLE", uppercase(c["query"])), mine)
        @test any(c -> occursin("INSERT", uppercase(c["query"])), mine)
        @test any(c -> c["queryType"] == "exec", mine)
        @test any(c -> c["queryType"] == "run", mine)
    end

    e2e_test(ctx, "should_allow_subagents_to_use_sql_tool_via_inherited_sessionfs") do
        calls = Dict{String,String}[]
        providers = Dict{String,InMemorySqliteProvider}()
        factory = s -> (providers[s.session_id] = InMemorySqliteProvider(s.session_id, calls))
        session = create_session(sqlite_client(ctx); on_permission_request=approve_all,
                                 state=(; create_session_fs_provider=factory))
        try
            send_and_wait(session, "Use the task tool to ask a task agent to do the following: " *
                                   "Use the sql tool to run this query: INSERT INTO todos " *
                                   "(id, title, status) VALUES ('subagent-test', 'Created by subagent', 'done')")
        catch err
            err isa SessionError || rethrow()
            # Snapshot drift: runtime 1.0.122 has no `task` agent type, so the recorded
            # sub-agent turn no longer replays.
            @test_broken false
            return
        end
        disconnect(session)
        inserts = filter(c -> c["sessionId"] == session.session_id && occursin("INSERT", uppercase(c["query"])), calls)
        @test !isempty(inserts)
        content = fs_read_file(providers[session.session_id], "$SESSION_STATE_PATH/events.jsonl")
        parsed = [JSON.parse(line) for line in split(content, '\n') if !isempty(strip(line))]
        sql_starts = filter(e -> get(e, "type", nothing) == "tool.execution_start" &&
                                 get(get(e, "data", Dict()), "toolName", nothing) == "sql", parsed)
        @test !isempty(sql_starts)
        @test all(e -> !isempty(something(get(e, "agentId", nothing), "")), sql_starts)
    end
end
end
