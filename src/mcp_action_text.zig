pub const stopped_before_admission = @import("action_text.zig").stopped_before_admission;
pub const stop_not_sent = "Cancelled by Session stop. Failed, not run: the MCP request was not sent.";
pub const stop_unknown = "Outcome unknown: Session stop closed the connection after the MCP request was sent. The call may or may not have run; it was not retried.";
pub const indeterminate = "Outcome unknown: the Host stopped while this MCP call was running; it was not retried.";
pub const task_question = "Outcome unknown: the MCP server's task asked a question Rui cannot answer yet, so Rui asked the server to cancel it. The call may or may not have run; it was not retried.";
