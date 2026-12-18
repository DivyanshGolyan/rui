pub const Phase = enum(u64) {
    input_route = 1,
    input_to_write,
    paint,
    write,
    task_wait,
    task_receipt,
    task_apply,
    skills_wait,
    skills_to_write,
    client_attempt,
    client_retry,
    host_queue,
    host_handler,
    host_unavailable,
    line_dial,
    line_retry,
    host_store,
};

pub const Record = extern struct {
    unix_ms: i64,
    start_ns: u64,
    duration_ns: u64,
    attempt: u64,
    participant: u64,
    phase: Phase,
};
