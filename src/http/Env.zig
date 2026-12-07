const std = @import("std");
const builtin = @import("builtin");
const c = @import("h2_c");
const http = @import("http.zig");
const policy = @import("policy.zig");
const Record = @import("Stream.zig");
const Origin = @import("Origin.zig");
const Clock = @import("Clock.zig");
const Faults = @import("testing/Faults.zig");
const Waker = @import("os").Waker;
const Env = @This();

pub const Scratch = struct {
    pub const max_chunks = 256;
    read_buffer: [http.read_buffer_bytes]u8,
    chunks: [max_chunks]Chunk,
    chunk_count: u16,
    iovecs: [max_chunks]std.posix.iovec_const,

    pub const Chunk = struct { record: ?*Record, bytes: []const u8 };
};

pub const Streams = struct {
    context: *anyopaque,
    /// Null when the head is accepted, else the cause that ends the stream.
    head: *const fn (context: *anyopaque, record: *Record, head: http.Head) ?policy.Cause,
    deliver: *const fn (context: *anyopaque, record: *Record, iovecs: []std.posix.iovec_const, total: usize) ?policy.Cause,
    retireBody: *const fn (context: *anyopaque, record: *Record) void,
    settle: *const fn (context: *anyopaque, record: *Record, settle: policy.Settle) void,
};

pub const Outcome = enum { drained, capped };

/// What one session `receive`, `send` or `detach` observed, for Connection to apply.
pub const Report = struct {
    outcome: Outcome = .drained,
    failure: ?policy.Cause = null,
    learned: ?policy.Learned = null,
    /// Take no new streams on this connection.
    drain: bool = false,
};

allocator: std.mem.Allocator,
clock: *const Clock,
waker: *Waker,
callbacks: *c.nghttp2_session_callbacks,
session_options: *c.nghttp2_option,
scratch: *Scratch,
tls: *?@import("tls.zig").Context,
connect_timeout_ns: u64,
protocol_requirement: http.ProtocolRequirement,
http1_reuse: bool = true,
stream_capacity: u32,
streams: Streams,
origins: *[http.max_endpoints]Origin,
faults: if (builtin.is_test) ?*Faults else void = if (builtin.is_test) null else {},
