using CopilotSDK: _base64, _unbase64, _session_fs_call

struct RangeOnlyProvider <: SessionFsProvider
    data::Vector{UInt8}
    calls::Vector{Any}
end
CopilotSDK.fs_read_file_range(p::RangeOnlyProvider, path, offset, len) =
    (push!(p.calls, (path, offset, len));
     SessionFsByteRange(p.data[min(offset, end)+1:(len === nothing ? end : min(offset + len, end))], length(p.data)))

struct BadRangeProvider <: SessionFsProvider
    content::Vector{UInt8}
    total::Int
end
CopilotSDK.fs_read_file_range(p::BadRangeProvider, path, offset, length) = SessionFsByteRange(p.content, p.total)

struct FailingWriter <: SessionFsProvider
    err::Exception
end
CopilotSDK.fs_write_file(p::FailingWriter, path, content; mode=nothing) = throw(p.err)
CopilotSDK.fs_read_file(p::FailingWriter, path) = throw(SessionFsWriteFailure("read failed"))

mutable struct FakeSqlite <: SessionFsProvider
    exists::Any
end
CopilotSDK.fs_sqlite_query(p::FakeSqlite, query_type, query, params) =
    query_type == "exec" ? nothing :
    SessionFsSqliteResult(; columns=["n"], rows=[Dict{String,Any}("n" => 1)], rows_affected=0)
CopilotSDK.fs_sqlite_exists(p::FakeSqlite) = p.exists isa Exception ? throw(p.exists) : p.exists
CopilotSDK.fs_sqlite_transaction(p::FakeSqlite, statements) =
    statements[1].query == "busy" ? throw(SessionFsSqliteTransactionFailure("locked", "busyOrLocked")) :
    [SessionFsSqliteResult(; rows_affected=1) for _ in statements]

@testset "session fs" begin
    fs_config = (; initial_working_directory="/work", session_state_path="/state", conventions="posix",
                 capabilities=(; read_file_range=true, binary=true))

    @testset "config validation" begin
        @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()),
                                                 session_fs=(; session_state_path="/s", conventions="posix"))
        @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()),
                                                 session_fs=(; initial_working_directory="/w", session_state_path="/s",
                                                             conventions="dos"))
        @test_throws ArgumentError CopilotClient(; streams=(IOBuffer(), IOBuffer()),
                                                 session_fs=merge(fs_config, (; capabilities=(; teleport=true))))
    end

    @testset "base64" begin
        for n in 0:7
            data = rand(UInt8, n)
            @test _unbase64(_base64(data)) == data
        end
        @test _base64(codeunits("hello")) == "aGVsbG8="
        @test_throws ArgumentError _unbase64("a=bc")
        @test_throws ArgumentError _unbase64("abc")
    end

    root = mktempdir()
    rt = MockRuntime()
    rt.handlers["sessionFs.setProvider"] = p -> JsonDict("success" => true)
    client = CopilotClient(; streams=client_streams(rt), request_timeout=10, session_fs=fs_config,
                           resolve_session_fs_provider=sid -> LocalSessionFsProvider(joinpath(root, "unopened", sid)))
    start!(client)
    @test next_call(rt, "sessionFs.setProvider")["params"] ==
          Dict("initialCwd" => "/work", "sessionStatePath" => "/state", "conventions" => "posix",
               "capabilities" => Dict("readFileRange" => true, "binary" => true))

    @test_throws ArgumentError create_session(client)
    @test_throws ArgumentError create_session(client; state=(; create_session_fs_provider=s -> FakeSqlite(false)))
    @test isempty(client.sessions)

    seen = Ref{Any}(nothing)
    session = create_session(client; state=(; create_session_fs_provider=s -> (seen[] = s; LocalSessionFsProvider(root))))
    @test seen[] === session
    @test !haskey(get(next_call(rt, "session.create")["params"], "state", Dict()), "createSessionFsProvider")
    sid = session.session_id
    call(method, params) = request_client(rt, method, merge(JsonDict("sessionId" => sid), params))
    result(method, params) = (r = call(method, params); @test !haskey(r, "error"); get(r, "result", nothing))
    success(x) = x === nothing || isempty(x)

    @testset "round trips" begin
        @test success(result("sessionFs.writeFile", JsonDict("path" => "/a/b.txt", "content" => "héllo")))
        @test read(joinpath(root, "a", "b.txt"), String) == "héllo"
        @test success(result("sessionFs.appendFile", JsonDict("path" => "/a/b.txt", "content" => "!")))
        @test result("sessionFs.readFile", JsonDict("path" => "/a/b.txt")) == Dict("content" => "héllo!")
        @test result("sessionFs.exists", JsonDict("path" => "/a/b.txt")) == Dict("exists" => true)
        @test result("sessionFs.exists", JsonDict("path" => "/nope")) == Dict("exists" => false)
        st = result("sessionFs.stat", JsonDict("path" => "/a/b.txt"))
        @test st["isFile"] && !st["isDirectory"] && st["size"] == sizeof("héllo!")
        @test occursin(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$", st["mtime"])
        @test success(result("sessionFs.mkdir", JsonDict("path" => "/x/y/z", "recursive" => true)))
        @test isdir(joinpath(root, "x", "y", "z"))
        @test result("sessionFs.readdir", JsonDict("path" => "/")) == Dict("entries" => ["a", "x"])
        @test result("sessionFs.readdirWithTypes", JsonDict("path" => "/a")) ==
              Dict("entries" => [Dict("name" => "b.txt", "type" => "file")])
        @test success(result("sessionFs.rename", JsonDict("src" => "/a/b.txt", "dest" => "/c/d.txt")))
        @test isfile(joinpath(root, "c", "d.txt")) && !ispath(joinpath(root, "a", "b.txt"))
        @test success(result("sessionFs.writeFileBytes", JsonDict("path" => "/bin", "content" => _base64(UInt8[0, 255, 7]))))
        @test read(joinpath(root, "bin")) == UInt8[0, 255, 7]
        @test result("sessionFs.readFileBytes", JsonDict("path" => "/bin")) == Dict("content" => _base64(UInt8[0, 255, 7]))
        @test success(result("sessionFs.rm", JsonDict("path" => "/x", "recursive" => true)))
        @test !ispath(joinpath(root, "x"))
        @test result("sessionFs.sqliteExists", JsonDict()) == Dict("exists" => false)
        q = result("sessionFs.sqliteQuery", JsonDict("query" => "select 1", "queryType" => "query"))
        @test q["error"]["code"] == "UNKNOWN" && q["rows"] == []
        tx = result("sessionFs.sqliteTransaction", JsonDict("statements" => [JsonDict("query" => "x", "queryType" => "run")]))
        @test tx["error"]["errorClass"] == "fatal"
    end

    @testset "error mapping" begin
        r = result("sessionFs.readFile", JsonDict("path" => "/missing.txt"))
        @test r["content"] == "" && r["error"]["code"] == "ENOENT"
        @test result("sessionFs.readdir", JsonDict("path" => "/missing"))["error"]["code"] == "ENOENT"
        r = result("sessionFs.stat", JsonDict("path" => "/missing"))
        @test r["error"]["code"] == "ENOENT" && r["isFile"] == false
        @test result("sessionFs.rm", JsonDict("path" => "/missing"))["code"] == "ENOENT"
        @test success(result("sessionFs.rm", JsonDict("path" => "/missing", "force" => true)))
        @test result("sessionFs.mkdir", JsonDict("path" => "/c"))["code"] == "UNKNOWN"
        @test result("sessionFs.readFile", JsonDict("path" => "/../escape"))["error"]["code"] == "UNKNOWN"
        @test result("sessionFs.writeFileBytes", JsonDict("path" => "/b", "content" => "!!!"))["code"] == "UNKNOWN"
        @test call("sessionFs.readFile", JsonDict())["error"]["code"] == -32602
        @test haskey(request_client(rt, "sessionFs.readFile", JsonDict("sessionId" => "ghost", "path" => "/")), "result")
    end

    @testset "range reads" begin
        write(joinpath(root, "r.txt"), "a☃🚀z")
        data = codeunits("a☃🚀z")
        for (offset, len) in ((2, 2), (4, nothing), (3, 0), (7, 20), (9, nothing), (100, 2))
            params = JsonDict("path" => "/r.txt", "offset" => offset)
            len === nothing || (params["length"] = len)
            r = result("sessionFs.readFileRange", params)
            @test !haskey(r, "error") && r["byteLength"] == length(data)
            stop = len === nothing ? length(data) : min(offset + len, length(data))
            @test _unbase64(r["content"]) == data[min(offset, length(data))+1:stop]
        end
        for (offset, len) in ((-1, 1), (0, -1), (0, 9_007_199_254_740_992))
            r = result("sessionFs.readFileRange", JsonDict("path" => "/r.txt", "offset" => offset, "length" => len))
            @test r["error"]["code"] == "UNKNOWN"
        end
        @test result("sessionFs.readFileRange", JsonDict("path" => "/none", "offset" => 0))["error"]["code"] == "ENOENT"
    end

    @testset "unopened sessions resolve a provider" begin
        r = request_client(rt, "sessionFs.writeFile",
                           JsonDict("sessionId" => "cold", "path" => "/f", "content" => "x"))
        @test success(r["result"])
        @test read(joinpath(root, "unopened", "cold", "f"), String) == "x"
        @test haskey(client.extras[:session_fs_resolved], "cold")
    end
    stop!(client)
    shutdown(rt)

    @testset "provider adapter" begin
        provider = RangeOnlyProvider(collect(codeunits("abcdef")), Any[])
        r = _session_fs_call(provider, "sessionFs.readFileRange",
                             CopilotSDK.Rpc.SessionFsReadFileRangeRequest2(; session_id="s", path="/f", offset=1, length=2))
        @test r.error === nothing && _unbase64(r.content) == codeunits("bc") && provider.calls == [("/f", 1, 2)]
        @test _session_fs_call(provider, "sessionFs.readFile",
                               CopilotSDK.Rpc.SessionFsReadFileRequest2(; session_id="s", path="/f")).error !== nothing
        for (content, total) in ((UInt8[1], 5), (UInt8[1, 2, 3], 5), (UInt8[1, 2], -1))
            r = _session_fs_call(BadRangeProvider(content, total), "sessionFs.readFileRange",
                                 CopilotSDK.Rpc.SessionFsReadFileRangeRequest2(; session_id="s", path="/f", offset=1, length=2))
            @test r.error !== nothing
        end

        req = CopilotSDK.Rpc.SessionFsWriteFileRequest2(; session_id="s", path="/f", content="d")
        err = _session_fs_call(FailingWriter(ErrorException("rejected")), "sessionFs.writeFile", req)
        @test err.message == "rejected" && err.write_changed === nothing
        err = _session_fs_call(FailingWriter(SessionFsWriteFailure("disk full")), "sessionFs.writeFile", req)
        @test err.message == "disk full" && err.write_changed === true && to_dict(err)["writeChanged"] === true
        r = _session_fs_call(FailingWriter(ErrorException("x")), "sessionFs.readFile",
                             CopilotSDK.Rpc.SessionFsReadFileRequest2(; session_id="s", path="/f"))
        @test r.error.write_changed === nothing

        exists_req = CopilotSDK.Rpc.SessionFsSqliteExistsRequest(; session_id="s")
        @test_throws ErrorException _session_fs_call(FakeSqlite(ErrorException("database unavailable")),
                                                     "sessionFs.sqliteExists", exists_req)
        @test _session_fs_call(FakeSqlite(false), "sessionFs.sqliteExists", exists_req).exists == false
        q(t) = CopilotSDK.Rpc.SessionFsSqliteQueryRequest2(; session_id="s", query="q", query_type=t)
        @test to_dict(_session_fs_call(FakeSqlite(true), "sessionFs.sqliteQuery", q("exec"))) ==
              Dict("rows" => [], "columns" => [], "rowsAffected" => 0)
        @test _session_fs_call(FakeSqlite(true), "sessionFs.sqliteQuery", q("query")).rows == [Dict("n" => 1)]
        tx(query) = CopilotSDK.Rpc.SessionFsSqliteTransactionRequest2(; session_id="s",
                        statements=[CopilotSDK.Rpc.SessionFsSqliteTransactionStatement(; query, query_type="run")])
        @test length(_session_fs_call(FakeSqlite(true), "sessionFs.sqliteTransaction", tx("ok")).results) == 1
        @test _session_fs_call(FakeSqlite(true), "sessionFs.sqliteTransaction", tx("busy")).error.error_class == "busyOrLocked"
    end

    @testset "capability validation" begin
        for (caps, provider) in (((; read_file_range=true), FakeSqlite(false)),
                                 ((; sqlite=true), LocalSessionFsProvider(root)),
                                 ((; binary=true), RangeOnlyProvider(UInt8[], Any[])))
            rt = MockRuntime()
            rt.handlers["sessionFs.setProvider"] = p -> JsonDict("success" => true)
            c = CopilotClient(; streams=client_streams(rt), session_fs=merge(fs_config, (; capabilities=caps)))
            @test_throws ArgumentError create_session(c; state=(; create_session_fs_provider=s -> provider))
            stop!(c)
            shutdown(rt)
        end
        rt = MockRuntime()
        rt.handlers["sessionFs.setProvider"] = p -> JsonDict("success" => true)
        c = CopilotClient(; streams=client_streams(rt), session_fs=merge(fs_config, (; capabilities=(; sqlite=true))))
        @test create_session(c; available_tools=["x"], state=(; create_session_fs_provider=s -> FakeSqlite(true))) isa CopilotSession
        stop!(c)
        shutdown(rt)
    end
end
