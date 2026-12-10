# Runs the generic decode/encode paths once at precompile time, so the first event a
# session receives does not pay for compiling them.
let wire = JsonDict(
        "id" => "11111111-1111-1111-1111-111111111111", "timestamp" => "2026-01-01T00:00:00Z",
        "parentId" => nothing, "type" => "permission.requested",
        "data" => JsonDict("requestId" => "r", "extra" => [1, 2.5, "x"],
                           "permissionRequest" => JsonDict("kind" => "memory", "fact" => "f")))
    ev = SessionEvent(wire; strict=true)
    to_dict(ev)
    get(ev.data, "requestId", nothing)
    haskey(ev.data, "missing")
    SessionEvent(JsonDict("type" => "future.event", "data" => JsonDict()))
    to_dict(Rpc.HandlePendingToolCallRequest(; request_id="r", result="ok"))
    from_dict(Vector{Rpc.PermissionDecision}, [JsonDict("kind" => "approve-once"), JsonDict("kind" => "future")])
end
