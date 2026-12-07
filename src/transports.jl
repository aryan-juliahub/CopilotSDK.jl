using Sockets

"""
    RuntimeConnection

How a [`CopilotClient`](@ref) reaches the Copilot runtime. Build one with
[`for_inprocess`](@ref) (the default), [`for_spawned_stdio`](@ref),
[`for_spawned_tcp`](@ref), [`for_tcp`](@ref) or [`for_default`](@ref).
"""
abstract type RuntimeConnection end

"""
    InProcessRuntimeConnection(; base_directory=nothing, session_idle_timeout=nothing)

Load the runtime's native library into this process and talk JSON-RPC over its
C ABI. No child process, port or token. A crash in the runtime takes this
process down with it; pick a spawned connection when isolation matters.
"""
Base.@kwdef mutable struct InProcessRuntimeConnection <: RuntimeConnection
    base_directory::Union{Nothing,String} = nothing
    session_idle_timeout::Union{Nothing,Int} = nothing
end

"""
    SpawnedStdioRuntimeConnection(; path, args, env, working_directory, base_directory, session_idle_timeout)

Spawn the runtime as a child process and talk JSON-RPC over its stdin/stdout.
`path` defaults to `COPILOT_CLI_PATH`, then the downloaded runtime. `env`, when
given, replaces the inherited environment.
"""
Base.@kwdef mutable struct SpawnedStdioRuntimeConnection <: RuntimeConnection
    path::Union{Nothing,String} = nothing
    args::Vector{String} = String[]
    env::Union{Nothing,Dict{String,String}} = nothing
    working_directory::Union{Nothing,String} = nothing
    base_directory::Union{Nothing,String} = nothing
    session_idle_timeout::Union{Nothing,Int} = nothing
end

"""
    SpawnedTcpRuntimeConnection(; port=0, connection_token=nothing, path, args, env, working_directory, ...)

Spawn the runtime listening on TCP `port` (`0` picks a free port, read from the
runtime's `listening on port N` line). A `connection_token` is generated when
not given, so the loopback listener is authenticated.
"""
Base.@kwdef mutable struct SpawnedTcpRuntimeConnection <: RuntimeConnection
    port::Int = 0
    connection_token::Union{Nothing,String} = nothing
    path::Union{Nothing,String} = nothing
    args::Vector{String} = String[]
    env::Union{Nothing,Dict{String,String}} = nothing
    working_directory::Union{Nothing,String} = nothing
    base_directory::Union{Nothing,String} = nothing
    session_idle_timeout::Union{Nothing,Int} = nothing
end

"""
    TcpRuntimeConnection(host, port; connection_token=nothing)

Attach to an already-running runtime server over plaintext TCP. The client does
not own its lifetime. Pass the server's `COPILOT_CONNECTION_TOKEN` as `connection_token`.
"""
mutable struct TcpRuntimeConnection <: RuntimeConnection
    host::String
    port::Int
    connection_token::Union{Nothing,String}
end
TcpRuntimeConnection(host, port; connection_token=nothing) =
    TcpRuntimeConnection(String(host), Int(port), _optstr(connection_token))

const ChildProcessRuntimeConnection = Union{SpawnedStdioRuntimeConnection,SpawnedTcpRuntimeConnection}
const OwnedRuntimeConnection = Union{ChildProcessRuntimeConnection,InProcessRuntimeConnection}

_strdict(env) = env === nothing ? nothing : Dict{String,String}(string(k) => string(v) for (k, v) in env)

"""
    for_inprocess(; base_directory=nothing, session_idle_timeout=nothing)

In-process connection (the default). See [`InProcessRuntimeConnection`](@ref).
"""
for_inprocess(; base_directory=nothing, session_idle_timeout=nothing) =
    InProcessRuntimeConnection(_optstr(base_directory), session_idle_timeout)

"""
    for_spawned_stdio(; path=nothing, args=String[], env=nothing, working_directory=nothing,
                        base_directory=nothing, session_idle_timeout=nothing)

Child process over stdio. See [`SpawnedStdioRuntimeConnection`](@ref).
"""
for_spawned_stdio(; path=nothing, args=String[], env=nothing, working_directory=nothing, base_directory=nothing,
                  session_idle_timeout=nothing) =
    SpawnedStdioRuntimeConnection(_optstr(path), String.(args), _strdict(env), _optstr(working_directory),
                                  _optstr(base_directory), session_idle_timeout)

"""
    for_spawned_tcp(; port=0, connection_token=nothing, path=nothing, args=String[], env=nothing,
                      working_directory=nothing, base_directory=nothing, session_idle_timeout=nothing)

Child process listening on TCP. See [`SpawnedTcpRuntimeConnection`](@ref).
"""
for_spawned_tcp(; port=0, connection_token=nothing, path=nothing, args=String[], env=nothing, working_directory=nothing,
                base_directory=nothing, session_idle_timeout=nothing) =
    SpawnedTcpRuntimeConnection(Int(port), _optstr(connection_token), _optstr(path), String.(args), _strdict(env),
                                _optstr(working_directory), _optstr(base_directory), session_idle_timeout)

"""
    for_tcp(host, port; connection_token=nothing)

Attach to a running runtime server. See [`TcpRuntimeConnection`](@ref).
"""
for_tcp(host, port; connection_token=nothing) = TcpRuntimeConnection(host, port; connection_token)

"""
    for_default(; base_directory=nothing, session_idle_timeout=nothing)

The deployment default: in-process, unless `COPILOT_SDK_DEFAULT_CONNECTION` is
`stdio` (`inprocess` and `stdio` are accepted, case-insensitively).
"""
function for_default(; base_directory=nothing, session_idle_timeout=nothing)
    value = get(ENV, "COPILOT_SDK_DEFAULT_CONNECTION", "")
    normalized = lowercase(strip(value))
    (isempty(value) || normalized == "inprocess") && return for_inprocess(; base_directory, session_idle_timeout)
    normalized == "stdio" && return for_spawned_stdio(; base_directory, session_idle_timeout)
    throw(ArgumentError("Invalid COPILOT_SDK_DEFAULT_CONNECTION=$(repr(value)). Expected 'inprocess', 'stdio', or unset."))
end

function _validate(conn::TcpRuntimeConnection)
    bad = "host must be a hostname or IP address without a scheme, port, or path"
    h = conn.host
    (isempty(h) || any(c -> isspace(c) || c in "/\\?#@[]", h)) && throw(ArgumentError(bad))
    if ':' in h
        try
            Sockets.IPv6(h)
        catch
            throw(ArgumentError(bad))
        end
    end
    1 <= conn.port <= 65535 || throw(ArgumentError("port must be an integer from 1 through 65535"))
    conn.connection_token == "" && throw(ArgumentError("connection_token must be a non-empty string"))
    return conn
end

function _validate(conn::SpawnedTcpRuntimeConnection)
    0 <= conn.port <= 65535 || throw(ArgumentError("port must be an integer from 0 through 65535"))
    conn.connection_token == "" && throw(ArgumentError("connection_token must be a non-empty string"))
    return conn
end
_validate(conn::RuntimeConnection) = conn

"""
    spawned_tcp_host(args) -> String

The address to dial for a spawned TCP runtime: the last `--host` in `args`
(default `127.0.0.1`), with wildcard binds mapped to loopback.
"""
function spawned_tcp_host(args::AbstractVector{<:AbstractString})
    host = "127.0.0.1"
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--host"
            i < length(args) && (host = args[i+1])
            i += 1
        elseif startswith(a, "--host=")
            host = a[length("--host=")+1:end]
        end
        i += 1
    end
    ip = try
        parse(IPAddr, host)
    catch
        nothing
    end
    ip isa IPv4 && ip == IPv4(0) && return "127.0.0.1"
    ip isa IPv6 && ip == IPv6(0) && return "::1"
    return host
end

# Bounded tail of a child's stderr, drained for the child's whole life so a full
# pipe never blocks the runtime.
mutable struct _OutputTail
    lock::ReentrantLock
    buf::Vector{UInt8}
    limit::Int
    task::Union{Nothing,Task}
end
_OutputTail(limit=64 * 1024) = _OutputTail(ReentrantLock(), UInt8[], limit, nothing)

function _drain!(tail::_OutputTail, io::IO)
    tail.task = errormonitor(Threads.@spawn begin
        try
            while !eof(io)
                chunk = readavailable(io)
                lock(tail.lock) do
                    append!(tail.buf, chunk)
                    excess = length(tail.buf) - tail.limit
                    excess > 0 && deleteat!(tail.buf, 1:excess)
                end
            end
        catch
        end
    end)
    return tail
end

Base.String(tail::_OutputTail) = @lock tail.lock String(copy(tail.buf))

function _with_stderr(message, tail)
    text = strip(String(tail))
    return isempty(text) ? message : message * "\nstderr: " * text
end

"""
    process_exit_error(proc, stderr_tail; before_port=false) -> String

Describe why a runtime child stopped answering: its exit code (waiting up to
one second for it) and the tail of its stderr.
"""
function process_exit_error(proc::Base.Process, tail::_OutputTail; before_port::Bool=false)
    if timedwait(() -> process_exited(proc), 1.0) != :ok
        return _with_stderr(before_port ? "CLI process closed stdout before announcing port" :
                            "Connection to CLI server closed unexpectedly", tail)
    end
    tail.task === nothing || timedwait(() -> istaskdone(tail.task), 1.0)
    msg = before_port ? "CLI process exited before announcing port (exit code $(proc.exitcode))" :
          "CLI process exited with code $(proc.exitcode)"
    return _with_stderr(msg, tail)
end

"""
    RuntimeTransport

A live link to the runtime: the streams a `JsonRpcConnection` reads and writes,
plus whatever owns the runtime (a child process or an in-process host).
"""
mutable struct RuntimeTransport
    input::IO
    output::IO
    process::Union{Nothing,Base.Process}
    stdin_pipe::Union{Nothing,Pipe}
    ffi::Union{Nothing,FfiRuntimeHost}
    stderr::_OutputTail
    exit_reason::Any
    host::Union{Nothing,String}
    port::Union{Nothing,Int}
end
RuntimeTransport(input, output) = RuntimeTransport(input, output, nothing, nothing, nothing, _OutputTail(), nothing,
                                                   nothing, nothing)

function _normalize_env(env)
    d = Dict{String,String}(string(k) => string(v) for (k, v) in env)
    Sys.iswindows() || return d
    return Dict{String,String}(uppercase(k) => v for (k, v) in d)
end

function _check_executable(path, env, cwd)
    if endswith(path, ".js")
        script = isabspath(path) ? path : abspath(joinpath(cwd, path))
        isfile(script) || error("Copilot CLI not found at $script")
        node = Sys.which("node")
        node === nothing && error("Node.js not found on PATH")
        return [node, script]
    end
    if dirname(path) != ""
        full = isabspath(path) ? path : joinpath(cwd, path)
        ispath(full) || error("Copilot CLI not found at $full")
        return [path]
    end
    found = withenv("PATH" => get(env, "PATH", get(ENV, "PATH", ""))) do
        Sys.which(path)
    end
    found === nothing && error("Copilot CLI not found at $path")
    return [found]
end

function _spawn(cmd::Cmd; stdio::Bool)
    inp = stdio ? Pipe() : devnull
    out, err = Pipe(), Pipe()
    proc = run(pipeline(cmd; stdin=inp, stdout=out, stderr=err); wait=false)
    stdio && close(inp.out)
    close(out.in)
    close(err.in)
    return proc, inp, out, err
end

function _terminate(proc::Base.Process; grace=5.0)
    process_exited(proc) && return true
    kill(proc, Base.SIGTERM)
    timedwait(() -> process_exited(proc), grace) == :ok && return true
    kill(proc, Base.SIGKILL)
    return timedwait(() -> process_exited(proc), grace) == :ok
end

function _await_port(proc, out, tail; timeout=10.0)
    found = Channel{Any}(1)
    reader = errormonitor(Threads.@spawn begin
        try
            while !eof(out)
                line = readline(out)
                m = match(r"listening on port (\d+)"i, line)
                if m !== nothing
                    put!(found, parse(Int, m[1]))
                    while !eof(out)
                        readavailable(out)
                    end
                    return
                end
            end
            put!(found, :eof)
        catch err
            isready(found) || put!(found, :eof)
        end
    end)
    timer = Timer(_ -> (isready(found) || put!(found, :timeout)), timeout)
    result = take!(found)
    close(timer)
    result === :eof && error(process_exit_error(proc, tail; before_port=true))
    result === :timeout && error(_with_stderr("Timeout waiting for CLI server to start", tail))
    return result
end

function _dial(host::AbstractString, port::Integer; timeout=10.0)
    task = Threads.@spawn begin
        ip = try
            parse(IPAddr, host)
        catch
            nothing
        end
        if ip !== nothing
            Sockets.connect(ip, port)
        else
            last_err = nothing
            for addr in Sockets.getalladdrinfo(host)
                try
                    return Sockets.connect(addr, port)
                catch err
                    last_err = err
                end
            end
            throw(something(last_err, ErrorException("no addresses for $host")))
        end
    end
    if timedwait(() -> istaskdone(task), timeout) != :ok
        error("Failed to connect to CLI server at $host:$port: timed out after $(timeout)s")
    end
    try
        return fetch(task)
    catch err
        cause = err isa TaskFailedException ? err.task.exception : err
        error("Failed to connect to CLI server at $host:$port: $(sprint(showerror, cause))")
    end
end
