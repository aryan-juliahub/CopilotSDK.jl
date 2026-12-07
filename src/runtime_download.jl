import Downloads
using SHA
using Tar
using CodecZlib
using FileWatching.Pidfile: mkpidlock

"""
    RUNTIME_VERSION

The Copilot runtime release this package is pinned to, the same release the
upstream SDKs pin. [`download_runtime`](@ref) fetches it when no runtime path is configured.
"""
const RUNTIME_VERSION = "1.0.122-1"

# SHA-256 digests from the release's SHA256SUMS.txt; other versions fetch that file.
const RUNTIME_SHA256 = Dict(
    "darwin-arm64" => "a066db0ceee5fd1ff0822ca7f51a743172dc69dad61b20f6a5719d645c9dd73a",
    "darwin-x64" => "375639bc474e35d13a4650911a7ad96bb987a4b498942f3fcb73b54e1a95c881",
    "linux-arm64" => "f20250bf75a2abd234fc798300a58043a548126074b42f49a75c2d993fe92082",
    "linux-x64" => "f06c05cb9eb0ca62fa8953f25c99e25978c0cfbf9640fda589b93e6ef837dbfb",
    "linuxmusl-arm64" => "b83a0ee4f119417b6bda00308256f1c2ac7a409143c1c9b59780008542d207b4",
    "linuxmusl-x64" => "78e86c43847e701273e14053ae23f42d84783c54e3016292b2d531021a7b9e64",
    "win32-arm64" => "85d28b66b354f81bfa63fd1d5917af6589b74fdb087890f1f67b9fe53c16f117",
    "win32-x64" => "ec457100ebb76f00b5177bee34d334d43142de92d8e4e004caf255c58e6cc3b5",
)

const _BUNDLE_MARKER = ".hostless-runtime-assets-v2"
const _UNSTABLE_VERSION = r"^(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}(?:-unstable|-(?:0|[1-9][0-9]*)\.unstable)\.r[1-9][0-9]*\.g[0-9a-f]{7}$"

"""
    runtime_platform() -> String

The release asset platform of this host, e.g. `"darwin-arm64"`, `"linuxmusl-x64"`, `"win32-x64"`.
"""
function runtime_platform()
    arch = Sys.ARCH === :x86_64 ? "x64" : Sys.ARCH === :aarch64 ? "arm64" : nothing
    os = Sys.isapple() ? "darwin" : Sys.iswindows() ? "win32" :
         Sys.islinux() ? (Base.BinaryPlatforms.libc(Base.BinaryPlatforms.HostPlatform()) == "musl" ? "linuxmusl" : "linux") :
         nothing
    (arch === nothing || os === nothing) &&
        error("Unsupported Copilot runtime platform: $(Sys.KERNEL)/$(Sys.ARCH). Supported: $(join(sort(collect(keys(RUNTIME_SHA256))), ", "))")
    return "$os-$arch"
end

_wrapper_name() = Sys.iswindows() ? "copilot-runtime.exe" : "copilot-runtime"
_sanitize_version(v) = replace(v, r"[^a-zA-Z0-9._\-]" => "_")
_skip_download() = lowercase(get(ENV, "COPILOT_SKIP_CLI_DOWNLOAD", "")) in ("1", "true", "yes")

"""
    runtime_cache_dir(version=RUNTIME_VERSION) -> String

Where runtime bundles are cached; shared with the upstream SDKs. Override with
`COPILOT_CLI_EXTRACT_DIR`. Defaults to `~/Library/Caches/copilot-sdk/cli/<version>`
(macOS), `%LOCALAPPDATA%/copilot-sdk/cli/<version>` (Windows) or
`\$XDG_CACHE_HOME`/`~/.cache` `/copilot-sdk/cli/<version>` (Linux).
"""
function runtime_cache_dir(version::AbstractString=RUNTIME_VERSION)
    override = get(ENV, "COPILOT_CLI_EXTRACT_DIR", "")
    isempty(override) || return override
    root = if Sys.isapple()
        joinpath(homedir(), "Library", "Caches", "copilot-sdk")
    elseif Sys.iswindows()
        joinpath(get(ENV, "LOCALAPPDATA", joinpath(homedir(), "AppData", "Local")), "copilot-sdk")
    else
        xdg = get(ENV, "XDG_CACHE_HOME", "")
        joinpath(isempty(xdg) ? joinpath(homedir(), ".cache") : xdg, "copilot-sdk")
    end
    return joinpath(root, "cli", _sanitize_version(version))
end

"""
    runtime_download_url(version, asset) -> String

GitHub release URL of a runtime asset. `COPILOT_CLI_DOWNLOAD_BASE_URL` replaces
the `https://github.com/github/<repo>/releases/download` prefix.
"""
function runtime_download_url(version::AbstractString, asset::AbstractString)
    unstable = occursin(_UNSTABLE_VERSION, version)
    tag = unstable ? "runtime-$version" : "v$version"
    base = get(ENV, "COPILOT_CLI_DOWNLOAD_BASE_URL",
               "https://github.com/github/$(unstable ? "copilot-sdk" : "copilot-cli")/releases/download")
    return string(rstrip(base, '/'), "/", tag, "/", asset)
end

runtime_asset_name(version, plat=runtime_platform()) = "github-copilot-$version-$plat.tgz"

function _bundle_complete(dir)
    files = (joinpath(dir, _wrapper_name()), joinpath(dir, "runtime.node"), joinpath(dir, _BUNDLE_MARKER))
    return all(f -> isfile(f) && filesize(f) > 0, files)
end

"""
    cached_runtime(version=RUNTIME_VERSION) -> Union{String,Nothing}

Directory of a complete cached runtime bundle (containing `copilot-runtime` and
`runtime.node`), or `nothing`.
"""
function cached_runtime(version::AbstractString=RUNTIME_VERSION)
    plat = try
        runtime_platform()
    catch
        return nothing
    end
    dir = joinpath(runtime_cache_dir(version), "prebuilds", plat)
    return _bundle_complete(dir) ? dir : nothing
end

function _fetch(url, dest; attempts=3)
    for attempt in 1:attempts
        try
            return Downloads.download(url, dest; timeout=600)
        catch err
            attempt == attempts && error("Failed to download $url: $(sprint(showerror, err))")
            sleep(2.0^(attempt - 1))
        end
    end
end

function _expected_sha256(version, asset, plat, staging)
    version == RUNTIME_VERSION && haskey(RUNTIME_SHA256, plat) && return RUNTIME_SHA256[plat]
    sums = _fetch(runtime_download_url(version, "SHA256SUMS.txt"), joinpath(staging, "SHA256SUMS.txt"))
    digest = open(sums) do io
        for line in eachline(io)
            parts = split(strip(line))
            length(parts) == 2 && occursin(r"^[a-fA-F0-9]{64}$", parts[1]) && lstrip(parts[2], '*') == asset &&
                return lowercase(parts[1])
        end
        return nothing
    end
    digest === nothing && error("SHA256SUMS.txt does not contain $asset.")
    return digest
end

const _EXCLUDED_TOP_LEVEL = Set(["app.js", "assets", "changelog.json", "cli-main.js", "copilot", "copilot.exe",
                                 "copilot-sdk", "foundry-local-sdk", "index.js", "LICENSE.md", "napi-oop-runtime",
                                 "npm-loader.js", "package.json", "preloads", "pvrecorder", "queries", "README.md",
                                 "sdk", "sea-loader.js", "webview"])

_voice_artifact(part) = part == "copilot-voice" || startswith(part, "copilot-voice.") ||
                        startswith(part, "copilot-voice-assets.")

"""
    bundle_path(member, platform) -> Union{String,Nothing}

Where a release package entry lands in the runtime bundle, or `nothing` to skip
it. Keeps the runtime and its assets, drops the interactive CLI, and flattens
`prebuilds/<platform>/`. Throws on unsafe paths.
"""
function bundle_path(member::AbstractString, plat::AbstractString)
    occursin('\\', member) && error("Unsafe runtime package path: $member")
    parts = filter(!isempty, split(member, '/'))
    (length(parts) < 2 || parts[1] != "package") && return nothing
    rel = parts[2:end]
    top, name = rel[1], rel[end]
    (top in _EXCLUDED_TOP_LEVEL || (startswith(top, "tree-sitter") && endswith(top, ".wasm")) ||
     (startswith(top, "voice-") && endswith(top, ".js")) || name == "cli-native.node" ||
     "mediaremote-adapter" in rel || any(_voice_artifact, rel) || startswith(name, "copilot-runtime-bin")) &&
        return nothing
    if top == "prebuilds"
        (length(rel) < 3 || rel[2] != plat) && return nothing
        rel = rel[3:end]
    end
    any(p -> p == ".." || p == ".", rel) && error("Unsafe runtime package path: $member")
    return join(rel, "/")
end

function _materialize(tarball, plat, dest)
    raw = joinpath(dest, ".raw")
    open(tarball) do io
        Tar.extract(GzipDecompressorStream(io), raw) do hdr
            hdr.type === :directory && return false
            target = bundle_path(hdr.path, plat)
            target === nothing && return false
            hdr.type === :file || error("Unsupported runtime package entry: $(hdr.path)")
            return true
        end
    end
    for (root, _, files) in walkdir(raw), f in files
        src = joinpath(root, f)
        member = join(["package"; splitpath(relpath(src, joinpath(raw, "package")))], "/")
        target = joinpath(dest, split(bundle_path(member, plat), "/")...)
        ispath(target) && error("Runtime package has two entries for $target")
        mkpath(dirname(target))
        mv(src, target)
    end
    rm(raw; recursive=true)
end

"""
    download_runtime(; version=RUNTIME_VERSION, force=false) -> String

Download the runtime release package for this platform, verify its SHA-256,
and unpack the runtime bundle into [`runtime_cache_dir`](@ref). Returns the
bundle directory. Reuses a complete cached bundle unless `force`. Honors
`COPILOT_SKIP_CLI_DOWNLOAD`, `COPILOT_CLI_EXTRACT_DIR` and `COPILOT_CLI_DOWNLOAD_BASE_URL`.
"""
function download_runtime(; version::AbstractString=RUNTIME_VERSION, force::Bool=false)
    plat = runtime_platform()
    dir = joinpath(runtime_cache_dir(version), "prebuilds", plat)
    !force && _bundle_complete(dir) && return dir
    _skip_download() &&
        error("Copilot runtime bundle is not cached in $dir and automatic downloads are disabled (COPILOT_SKIP_CLI_DOWNLOAD).")
    parent = dirname(dir)
    mkpath(parent)
    mkpidlock(joinpath(parent, ".runtime-bundle.$plat.lock"); stale_age=900) do
        !force && _bundle_complete(dir) && return
        staging = mktempdir(parent; prefix=".runtime-bundle-", cleanup=false)
        try
            asset = runtime_asset_name(version, plat)
            expected = _expected_sha256(version, asset, plat, staging)
            tarball = _fetch(runtime_download_url(version, asset), joinpath(staging, asset))
            actual = bytes2hex(open(sha256, tarball))
            actual == expected || error("Checksum mismatch for $asset:\n  expected: $expected\n  actual:   $actual")
            bundle = joinpath(staging, "bundle")
            mkpath(bundle)
            _materialize(tarball, plat, bundle)
            all(f -> isfile(f) && filesize(f) > 0, (joinpath(bundle, _wrapper_name()), joinpath(bundle, "runtime.node"))) ||
                error("Copilot runtime wrapper and runtime.node must both be non-empty.")
            Sys.iswindows() || chmod(joinpath(bundle, _wrapper_name()), 0o755)
            write(joinpath(bundle, _BUNDLE_MARKER), "1\n")
            ispath(dir) && rm(dir; recursive=true)
            mv(bundle, dir)
        finally
            rm(staging; recursive=true, force=true)
        end
    end
    return dir
end

"""
    resolve_runtime_executable(path, env) -> (path, source)

The runtime executable for a spawned connection: `path` if given, else
`COPILOT_CLI_PATH` from `env`, else the cached or downloaded `copilot-runtime`.
"""
function resolve_runtime_executable(path, env::AbstractDict)
    path === nothing || return (String(path), :explicit)
    from_env = get(env, "COPILOT_CLI_PATH", "")
    isempty(from_env) || return (from_env, :environment)
    return (joinpath(download_runtime(), _wrapper_name()), :downloaded)
end

"""
    resolve_runtime_library() -> (library, entrypoint, source)

The native library for an in-process connection: next to `COPILOT_CLI_PATH`
when set, else `runtime.node` of the cached or downloaded bundle.
"""
function resolve_runtime_library()
    cli = get(ENV, "COPILOT_CLI_PATH", "")
    if !isempty(cli)
        (isfile(cli) && filesize(cli) > 0) || error("COPILOT_CLI_PATH must point to a non-empty CLI file: '$cli'.")
        lib = resolve_library_path(cli)
        lib === nothing && error("In-process runtime library not found next to '$cli'.")
        return (lib, cli, :environment)
    end
    return (joinpath(download_runtime(), "runtime.node"), nothing, :downloaded)
end
