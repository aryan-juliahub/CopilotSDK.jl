# Port of upstream python/e2e/test_inprocess_ffi_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_inprocess_ffi
using Test, CopilotSDK, ..E2E

E2E.e2e_file("inprocess_ffi"; client=false) do ctx
    for method in (:stop, :force_stop)
        e2e_test(ctx, "should_start_and_connect_over_in_process_ffi[$method]") do
            client = CopilotClient(; runtime=for_inprocess(; base_directory=ctx.home_dir), request_timeout=60)
            withenv("COPILOT_CLI_PATH" => ctx.cli_path) do
                start!(client)
            end
            try
                pong = ping(client, "ffi message")
                @test pong["message"] == "pong: ffi message"
                @test pong["timestamp"] !== nothing
            finally
                method === :stop ? @test(isempty(stop!(client))) : force_stop!(client)
            end
        end
    end
end
end
