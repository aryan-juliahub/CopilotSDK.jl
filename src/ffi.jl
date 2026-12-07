using Libdl

struct _FfiSymbols
    host_start::Ptr{Cvoid}
    host_shutdown::Ptr{Cvoid}
    connection_open::Ptr{Cvoid}
    connection_write::Ptr{Cvoid}
    connection_close::Ptr{Cvoid}
    owned_host_admit::Ptr{Cvoid}
end

const _FFI_LOAD_LOCK = ReentrantLock()
const _FFI_LOADED = Ref{Union{Nothing,Tuple{String,_FfiSymbols}}}(nothing)

"""
    ffi_library_name() -> String

The platform file name the native runtime library is given next to a runtime
executable (`libcopilot_runtime.dylib`, `libcopilot_runtime.so`, `copilot_runtime.dll`).
"""
ffi_library_name() = Sys.iswindows() ? "copilot_runtime.dll" :
                     Sys.isapple() ? "libcopilot_runtime.dylib" : "libcopilot_runtime.so"

"""
    resolve_library_path(runtime_entrypoint) -> Union{String,Nothing}

Find the native runtime library next to a runtime executable: the platform
library name, then `runtime.node`, then `prebuilds/<platform>/runtime.node`.
"""
function resolve_library_path(entrypoint::AbstractString)
    dir = dirname(realpath(abspath(entrypoint)))
    for candidate in (joinpath(dir, ffi_library_name()), joinpath(dir, "runtime.node"))
        isfile(candidate) && return candidate
    end
    plat = try
        runtime_platform()
    catch
        nothing
    end
    if plat !== nothing
        candidate = joinpath(dir, "prebuilds", plat, "runtime.node")
        isfile(candidate) && return candidate
    end
    return nothing
end

function _ffi_load(path::String)
    lock(_FFI_LOAD_LOCK) do
        loaded = _FFI_LOADED[]
        if loaded !== nothing
            loaded[1] == path && return loaded[2]
            error("An in-process runtime library is already loaded from '$(loaded[1])'; " *
                  "loading a different library from '$path' in the same process is not supported.")
        end
        flags = Sys.iswindows() ? Libdl.RTLD_LAZY : (Libdl.RTLD_NOW | Libdl.RTLD_LOCAL)
        handle = Libdl.dlopen(path, flags)
        sym(name) = Libdl.dlsym(handle, Symbol("copilot_runtime_", name))
        syms = _FfiSymbols(sym(:host_start), sym(:host_shutdown), sym(:connection_open),
                           sym(:connection_write), sym(:connection_close),
                           something(Libdl.dlsym(handle, :copilot_runtime_owned_host_connection_admit; throw_error=false),
                                     C_NULL))
        _FFI_LOADED[] = (path, syms)
        return syms
    end
end

# Blocking native calls run in a GC-safe region, so a runtime thread that enters
# Julia through the outbound callback can collect garbage while we wait on it.
@static if VERSION >= v"1.12-"
    _ffi_host_start(f, argv, env) =
        @ccall gc_safe = true $f(argv::Ptr{UInt8}, length(argv)::Csize_t, env::Ptr{UInt8}, length(env)::Csize_t)::UInt32
    _ffi_write(f, id, bytes) = @ccall gc_safe = true $f(id::UInt32, bytes::Ptr{UInt8}, length(bytes)::Csize_t)::Bool
    _ffi_u32_bool(f, id) = @ccall gc_safe = true $f(id::UInt32)::Bool
else
    _ffi_host_start(f, argv, env) =
        ccall(f, UInt32, (Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t), argv, length(argv), env, length(env))
    _ffi_write(f, id, bytes) = ccall(f, Bool, (UInt32, Ptr{UInt8}, Csize_t), id, bytes, length(bytes))
    _ffi_u32_bool(f, id) = ccall(f, Bool, (UInt32,), id)
end

# Receive slots, keyed by the callback's user_data. The native outbound callback
# runs on runtime threads: it only copies bytes into its slot under a spin lock and
# wakes the slot's libuv async handle, which is safe from any thread.
mutable struct _FfiSlot
    buffer::Vector{UInt8}
    handle::Ptr{Cvoid}
end

const _FFI_SLOTS = Dict{UInt,_FfiSlot}()
const _FFI_SLOTS_LOCK = Threads.SpinLock()
const _FFI_NEXT_SLOT = Threads.Atomic{UInt}(0)

function _ffi_outbound(user_data::Ptr{Cvoid}, bytes::Ptr{UInt8}, len::Csize_t)::Cvoid
    try
        lock(_FFI_SLOTS_LOCK)
        try
            slot = get(_FFI_SLOTS, UInt(user_data), nothing)
            if slot !== nothing
                bytes == C_NULL || len == 0 || append!(slot.buffer, unsafe_wrap(Array, bytes, Int(len)))
                ccall(:uv_async_send, Cint, (Ptr{Cvoid},), slot.handle)
            end
        finally
            unlock(_FFI_SLOTS_LOCK)
        end
    catch
    end
    return nothing
end

function _ffi_take!(key::UInt)
    lock(_FFI_SLOTS_LOCK)
    try
        slot = get(_FFI_SLOTS, key, nothing)
        (slot === nothing || isempty(slot.buffer)) && return UInt8[]
        data = slot.buffer
        slot.buffer = UInt8[]
        return data
    finally
        unlock(_FFI_SLOTS_LOCK)
    end
end

"""
    FfiRuntimeHost

The runtime hosted in this process through its C ABI. `input` yields the
runtime's frames and `output` forwards frames written by the client; both plug
into a `JsonRpcConnection` like a child process's pipes.

The C ABI of the native library (`runtime.node`, a Rust cdylib):

```c
uint32 copilot_runtime_host_start(uint8 *argv_json, size_t, uint8 *env_json, size_t);
bool   copilot_runtime_host_shutdown(uint32 server);
uint32 copilot_runtime_connection_open(uint32 server, outbound cb, void *user_data,
                                       uint8 *, size_t, uint8 *, size_t, uint8 *, size_t);
bool   copilot_runtime_connection_write(uint32 conn, uint8 *bytes, size_t len);
bool   copilot_runtime_connection_close(uint32 conn);
void   outbound(void *user_data, uint8 *bytes, size_t len);   // called on runtime threads
```
"""
mutable struct FfiRuntimeHost
    library_path::String
    syms::_FfiSymbols
    server_id::UInt32
    connection_id::UInt32
    key::UInt
    cond::Union{Nothing,Base.AsyncCondition}
    input::Base.BufferStream
    output::Any
    pump::Union{Nothing,Task}
    lock::ReentrantLock
    disposed::Bool
    cleanup_timer::Union{Nothing,Timer}
end

mutable struct _FfiWriter <: IO
    host::FfiRuntimeHost
    buf::IOBuffer
end

Base.isopen(w::_FfiWriter) = !w.host.disposed
Base.close(::_FfiWriter) = nothing
Base.write(w::_FfiWriter, b::UInt8) = write(w.buf, b)
Base.unsafe_write(w::_FfiWriter, p::Ptr{UInt8}, n::UInt) = unsafe_write(w.buf, p, n)

function Base.flush(w::_FfiWriter)
    host = w.host
    lock(host.lock) do
        bytes = take!(w.buf)
        isempty(bytes) && return
        (host.disposed || host.connection_id == 0) && throw(Base.IOError("the in-process runtime connection is closed", 0))
        _ffi_write(host.syms.connection_write, host.connection_id, bytes) ||
            throw(Base.IOError("failed to write a frame to the in-process runtime connection", 0))
    end
    return nothing
end

"""
    FfiRuntimeHost(library_path; args=String[], env=Dict(), entrypoint=nothing)

Load the native runtime library (once per process) and start an in-process
runtime with `args` and the environment snapshot `env`. Call
[`dispose`](@ref) to shut it down.
"""
function FfiRuntimeHost(library_path::AbstractString; args=String[], env=Dict{String,String}(), entrypoint=nothing)
    path = abspath(library_path)
    isfile(path) || error("In-process runtime library not found at '$path'.")
    path = realpath(path)
    syms = _ffi_load(path)
    host = FfiRuntimeHost(path, syms, 0, 0, 0, nothing, Base.BufferStream(), nothing, nothing,
                          ReentrantLock(), false, nothing)
    host.output = _FfiWriter(host, IOBuffer())
    argv = String[]
    if entrypoint !== nothing
        ep = String(entrypoint)
        append!(argv, endswith(lowercase(ep), ".js") ? ["node", ep] : [ep])
        append!(argv, ["--embedded-host", "--no-auto-update"])
    end
    append!(argv, args)
    argv_json = Vector{UInt8}(JSON.json(argv))
    env_json = isempty(env) ? UInt8[] : Vector{UInt8}(JSON.json(Dict{String,String}(env)))

    host.server_id = _ffi_host_start(syms.host_start, argv_json, env_json)
    host.server_id == 0 && error("copilot_runtime_host_start failed (library '$path').")

    cond = Base.AsyncCondition()
    key = Threads.atomic_add!(_FFI_NEXT_SLOT, UInt(1)) + UInt(1)
    @lock _FFI_SLOTS_LOCK _FFI_SLOTS[key] = _FfiSlot(UInt8[], cond.handle)
    host.cond, host.key = cond, key
    host.pump = errormonitor(Threads.@spawn _ffi_pump(host))

    callback = @cfunction(_ffi_outbound, Cvoid, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t))
    host.connection_id = ccall(syms.connection_open, UInt32,
                               (UInt32, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t, Ptr{UInt8}, Csize_t),
                               host.server_id, callback, Ptr{Cvoid}(key), C_NULL, 0, C_NULL, 0, C_NULL, 0)
    if host.connection_id == 0
        dispose(host)
        error("copilot_runtime_connection_open failed.")
    end
    if syms.owned_host_admit != C_NULL && !_ffi_u32_bool(syms.owned_host_admit, host.connection_id)
        dispose(host)
        error("Failed to admit the SDK-owned runtime controller.")
    end
    return host
end

function _ffi_pump(host::FfiRuntimeHost)
    cond = host.cond
    while true
        data = _ffi_take!(host.key)
        if !isempty(data)
            try
                write(host.input, data)
            catch
                return
            end
        end
        host.disposed && return
        try
            wait(cond)
        catch
            return
        end
    end
end

"""
    dispose(host::FfiRuntimeHost)

Close the in-process connection and shut down the native runtime. Idempotent.
The receive slot stays registered until the runtime confirms no callback is in
flight; until then cleanup is retried in the background.
"""
function dispose(host::FfiRuntimeHost)
    lock(host.lock) do
        host.disposed && return
        host.disposed = true
    end
    close(host.input)
    _ffi_finalize(host)
    return nothing
end

function _ffi_finalize(host::FfiRuntimeHost)
    lock(host.lock) do
        if host.connection_id != 0
            closed = try
                _ffi_u32_bool(host.syms.connection_close, host.connection_id)
            catch err
                @debug "CopilotSDK: error closing in-process connection" exception = err
                false
            end
            if !closed
                host.cleanup_timer === nothing &&
                    (host.cleanup_timer = Timer(_ -> (host.cleanup_timer = nothing; _ffi_finalize(host)), 0.1))
                return
            end
            host.connection_id = 0
        end
        if host.key != 0
            @lock _FFI_SLOTS_LOCK delete!(_FFI_SLOTS, host.key)
            host.key = 0
            host.cond === nothing || close(host.cond)
        end
        if host.server_id != 0
            try
                _ffi_u32_bool(host.syms.host_shutdown, host.server_id)
            catch err
                @debug "CopilotSDK: error shutting down in-process runtime" exception = err
            end
            host.server_id = 0
        end
    end
    return nothing
end
