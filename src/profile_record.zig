const std = @import("std");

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
    departure_settle,
    switch_published,
    switch_published_input_rejected,
    switch_cancelled,
    switch_cancelled_input_rejected,

    pub fn host(self: Phase) bool {
        return switch (self) {
            .host_queue, .host_handler, .host_store, .host_unavailable => true,
            else => false,
        };
    }
};

pub const Request = blk: {
    const names = @typeInfo(@import("protocol.zig").Kind).@"enum".field_names;
    var codes: [names.len]u32 = undefined;
    for (names, &codes) |name, *code| {
        code.* = std.hash.Fnv1a_32.hash(name);
        std.debug.assert(code.* != 0);
    }
    break :blk @Enum(u32, .exhaustive, names, &codes);
};

pub const Record = extern struct {
    unix_ms: i64,
    start_or_request: u64,
    duration_ns: u64,
    attempt: u64,
    participant: u64,
    phase: Phase,

    pub fn startNs(self: Record) u64 {
        return if (self.phase.host()) 0 else self.start_or_request;
    }

    pub fn request(self: Record) ?Request {
        if (!self.phase.host()) return null;
        return std.enums.fromInt(Request, self.start_or_request);
    }
};
