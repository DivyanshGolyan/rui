const std = @import("std");
const pages = @import("../os/pages.zig");
const prefix = @import("build_options").store_metrics_prefix;

pub const enabled = prefix.len != 0 and !@import("builtin").is_test;

pub const Counters = extern struct {
    version: u64 = 1,
    round_trips: u64 = 0,
    sql_bytes: u64 = 0,
    commits: u64 = 0,
    inline_commits: u64 = 0,
    calls: u64 = 0,
    query_ns: u64 = 0,
    groups: [66]u64 = @splat(0),

    pub fn create(io: std.Io) !*Counters {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}{d}.mysql", .{ prefix, std.c.getpid() });
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.setLength(io, @sizeOf(Counters));
        const bytes = try pages.mapWritable(io, file, @sizeOf(Counters));
        const counters: *Counters = @ptrCast(bytes.ptr);
        counters.* = .{};
        return counters;
    }

    pub fn destroy(self: *Counters) void {
        std.posix.munmap(@alignCast(std.mem.asBytes(self)));
    }

    pub fn query(self: *Counters, bytes: usize) void {
        self.round_trips += 1;
        self.sql_bytes += bytes;
    }
};

pub const Meter = struct {
    counters: *Counters,
    io: std.Io,
    started: ?std.Io.Timestamp = null,

    pub fn begin(self: *Meter, bytes: usize) void {
        self.counters.query(bytes);
        self.started = std.Io.Clock.awake.now(self.io);
    }

    pub fn finish(self: *Meter) void {
        const start = self.started orelse return;
        self.counters.query_ns += @intCast(start.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds());
        self.started = null;
    }
};

pub const Group = struct {
    calls: usize = 0,
    saved: usize = 0,
    with_writes: bool = false,

    pub fn committed(self: *const Group, counters: *Counters) void {
        counters.commits += 1;
        counters.inline_commits += @intFromBool(self.with_writes);
        counters.calls += self.calls;
        counters.groups[@min(self.calls, counters.groups.len - 1)] += 1;
    }
};

test "MySQL metrics include zero-call groups and distinguish overflow from a full group" {
    var counters: Counters = .{};
    for ([_]usize{ 0, 1, 64, 65, 70 }) |calls| {
        const group: Group = .{ .calls = calls, .with_writes = calls == 1 };
        group.committed(&counters);
    }
    try std.testing.expectEqual(5, counters.commits);
    try std.testing.expectEqual(1, counters.inline_commits);
    try std.testing.expectEqual(200, counters.calls);
    try std.testing.expectEqual(1, counters.groups[0]);
    try std.testing.expectEqual(1, counters.groups[64]);
    try std.testing.expectEqual(2, counters.groups[65]);
}
