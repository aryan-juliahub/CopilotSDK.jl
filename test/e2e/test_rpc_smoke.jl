# Port of upstream python/e2e/test_rpc_smoke_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_rpc_smoke
using Test, CopilotSDK, ..E2E

E2E.e2e_file("rpc_smoke") do ctx
    e2e_test(ctx, "generated_rpc_round_trip") do
        pong = ServerRpc.ping(ctx.client; message="typed rpc test")
        @test pong.message == "pong: typed rpc test"
        @test pong.timestamp !== nothing
        session = e2e_session(ctx; on_permission_request=approve_all)
        @test SessionRpc.Mode.get(session) == "interactive"
    end
end
end
