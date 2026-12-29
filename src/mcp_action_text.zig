pub const stop_not_sent = "Cancelled by Session stop. Failed, not run: the MCP request was not sent.";
pub const stop_unknown = "Outcome unknown: Session stop closed the connection after the MCP request was sent. The call may or may not have run; it was not retried.";
pub const indeterminate = "Outcome unknown: the Host stopped while this MCP call was running; it was not retried.";
pub const task_question = "Outcome unknown: the MCP server's task asked a question Rui cannot answer yet, so Rui asked the server to cancel it. The call may or may not have run; it was not retried.";
pub const management_stopped = "Stopped during an MCP server operation. Check the server status before retrying.";
pub const management_indeterminate = "The Host stopped during an MCP server operation. It was not repeated. Check the server status before retrying.";
