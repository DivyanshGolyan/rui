pub const max_task_id_bytes = 256;

// MySQL: JSON text it builds has a space after each colon and comma.
const widest_task_framing = "{\"v\": 1, \"server\": \"\", \"id\": \"\", \"ttl_ms\": 18446744073709551615, \"poll_ms\": 18446744073709551615}";
pub const max_stored_task_bytes = widest_task_framing.len + 6 * (@import("tool_record.zig").max_server_bytes + max_task_id_bytes);
