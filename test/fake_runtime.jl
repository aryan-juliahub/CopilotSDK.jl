# Stand-in runtime run as a child process: `julia fake_runtime.jl <behavior> [flags...]`.
# Speaks stdio when `--stdio` is passed and TCP otherwise; behaviors are the branches below.
# Appends each request's method to the file named by FAKE_RUNTIME_LOG, when set.
using CopilotSDK
using CopilotSDK: read_frame, write_frame, parse_json, JsonDict
using Sockets

behavior = ARGS[1]
flags = ARGS[2:end]
log_path = get(ENV, "FAKE_RUNTIME_LOG", "")
record(line) = isempty(log_path) || open(io -> println(io, line), log_path, "a")
record("argv " * join(flags, " "))

if behavior == "exit_early"
    write(stderr, "stub boom\n")
    exit(3)
end

stdio = "--stdio" in flags
if stdio
    input, output = stdin, stdout
else
    if behavior == "never_announce"
        write(stderr, "startup failed\n")
        flush(stderr)
        sleep(60)
        exit(1)
    end
    i = findfirst(==("--port"), flags)
    server = listen(IPv4(127, 0, 0, 1), i === nothing ? 0 : parse(Int, flags[i+1]))
    _, port = getsockname(server)
    println(stdout, "listening on port $port")
    flush(stdout)
    sock = accept(server)
    input = output = sock
end

token = get(ENV, "COPILOT_CONNECTION_TOKEN", "")
reply(id, result) = write_frame(output, JsonDict("jsonrpc" => "2.0", "id" => id, "result" => result))
reply_error(id, code, msg) =
    write_frame(output, JsonDict("jsonrpc" => "2.0", "id" => id, "error" => JsonDict("code" => code, "message" => msg)))

while true
    frame = try
        read_frame(input)
    catch
        nothing
    end
    frame === nothing && break
    msg = parse_json(frame)
    method = get(msg, "method", "")
    record(method)
    haskey(msg, "id") || continue
    id = msg["id"]
    if method == "connect"
        if !isempty(token) && get(msg["params"], "token", nothing) != token
            reply_error(id, -32002, "AUTHENTICATION_FAILED")
        else
            reply(id, JsonDict("ok" => true, "protocolVersion" => 4, "version" => "fake"))
        end
    elseif method == "ping"
        if behavior == "exit_on_ping"
            write(stderr, "fatal: runtime crashed\n")
            flush(stderr)
            exit(3)
        end
        behavior == "hang" && continue
        reply(id, JsonDict("message" => msg["params"]["message"], "protocolVersion" => 4))
    elseif method == "status.get"
        reply(id, JsonDict("version" => "fake", "protocolVersion" => 4))
    elseif method in ("runtime.shutdown", "session.detach")
        reply(id, JsonDict())
    else
        reply_error(id, -32601, "Unhandled method $method")
    end
end
behavior == "hang" && sleep(60)
exit(0)
