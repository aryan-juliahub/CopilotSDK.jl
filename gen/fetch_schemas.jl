# Downloads the pinned Copilot runtime release (gen/schemas.toml), checks it against the
# release's SHA256SUMS.txt, and copies its JSON schemas into gen/schemas (or ARGS[1]).
# The schemas ship under the runtime's own license, so they are not committed.
#   julia --project=gen gen/fetch_schemas.jl [dest_dir]

using Downloads
using SHA
using TOML

const LOCK = TOML.parsefile(joinpath(@__DIR__, "schemas.toml"))

function fetch_schemas(dest::AbstractString)
    rt = LOCK["runtime"]
    asset = get(ENV, "COPILOT_SCHEMA_ASSET", rt["asset"])
    tmp = mktempdir()
    sums = read(Downloads.download(rt["release"] * "/SHA256SUMS.txt", joinpath(tmp, "SHA256SUMS.txt")), String)
    line = findfirst(l -> endswith(l, " " * asset), split(sums, '\n'))
    line === nothing && error("$asset is not listed in the release's SHA256SUMS.txt")
    want = first(split(split(sums, '\n')[line]))
    @info "Downloading $asset"
    tgz = Downloads.download(rt["release"] * "/" * asset, joinpath(tmp, asset))
    got = open(io -> bytes2hex(sha256(io)), tgz)
    got == want || error("$asset: sha256 $got does not match SHA256SUMS.txt ($want)")
    run(`tar -xzf $tgz -C $tmp package/schemas`)
    mkpath(dest)
    for (file, sha) in LOCK["schemas"]
        src = joinpath(tmp, "package", "schemas", file)
        h = open(io -> bytes2hex(sha256(io)), src)
        h == sha || error("$file: sha256 $h does not match gen/schemas.toml ($sha)")
        cp(src, joinpath(dest, file); force=true)
    end
    rm(tmp; recursive=true, force=true)
    @info "Schemas for $(rt["package"]) $(rt["version"]) written to $dest"
end

abspath(PROGRAM_FILE) == @__FILE__() && fetch_schemas(length(ARGS) >= 1 ? ARGS[1] : joinpath(@__DIR__, "schemas"))
