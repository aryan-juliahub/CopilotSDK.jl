# Port of upstream python/e2e/test_session_todos_changed_e2e.py (MIT, microsoft/copilot-sdk).
module E2E_session_todos_changed
using Test, CopilotSDK, ..E2E

const PROMPT = "Use the sql tool exactly once to execute all three of the following statements " *
    "together, in this exact order, in a single sql tool call (a single query string " *
    "containing all three statements):\n" *
    "1. INSERT INTO todos (id, title, status) VALUES ('alpha', 'First todo', 'pending');\n" *
    "2. INSERT INTO todos (id, title, status) VALUES ('beta', 'Second todo', 'done');\n" *
    "3. INSERT INTO todo_deps (todo_id, depends_on) VALUES ('beta', 'alpha');\n" *
    "Then stop. Do not insert any other rows or create any other tables."

E2E.e2e_file("session_todos_changed") do ctx
    e2e_test(ctx, "fires_session_todos_changed_and_exposes_rows_and_dependencies") do
        session = e2e_session(ctx; on_permission_request=approve_all)
        todos_changed = next_event_of_type(session, "session.todos_changed"; timeout=120)
        send_and_wait(session, PROMPT; timeout=120)
        @test fetch(todos_changed).type == "session.todos_changed"

        result = SessionRpc.Plan.read_sql_todos_with_dependencies(session)
        @test sort([row.id for row in result.rows if row.id !== nothing]) == ["alpha", "beta"]
        @test any(d -> d.todo_id == "beta" && d.depends_on == "alpha", result.dependencies)
    end
end
end
