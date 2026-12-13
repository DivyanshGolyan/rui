const std = @import("std");
const Cause = @import("../write_batch.zig").CommitCause;
const pages = @import("../../os/pages.zig");
const prefix = @import("build_options").store_metrics_prefix;

pub const enabled = @import("../wire/mysql_connection.zig").metrics_enabled;

pub const Counters = extern struct {
    version: u64 = 3,
    round_trips: u64 = 0,
    sql_bytes: u64 = 0,
    commits: u64 = 0,
    inline_commits: u64 = 0,
    calls: u64 = 0,
    query_ns: u64 = 0,
    groups: [66]u64 = @splat(0),
    causes: [std.enums.values(Cause).len]u64 = @splat(0),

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
};

pub const Group = struct {
    cause: Cause = .standalone,
    calls: usize = 0,
    saved: usize = 0,
    with_writes: bool = false,

    pub fn control(self: *Group, which: @import("../write_batch.zig").Control) void {
        switch (which) {
            .begin, .rollback => self.* = .{},
            .savepoint => self.saved = self.calls,
            .rollback_to => self.calls = self.saved,
            .release, .commit => {},
        }
    }

    pub fn bind(self: *Group, comptime sql: []const u8) void {
        if (comptime std.mem.startsWith(u8, sql, "INSERT INTO model_call(")) self.calls += 1;
    }

    pub const Delivery = enum { separate, with_writes };

    pub fn sending(self: *Group, delivery: Delivery) void {
        self.with_writes = delivery == .with_writes;
    }

    pub fn committed(self: *Group, counters: *Counters) void {
        counters.commits += 1;
        counters.causes[@backingInt(self.cause)] += 1;
        counters.inline_commits += @intFromBool(self.with_writes);
        counters.calls += self.calls;
        counters.groups[@min(self.calls, counters.groups.len - 1)] += 1;
        self.* = .{};
    }
};

test "MySQL metrics include zero-call groups and distinguish overflow from a full group" {
    var counters: Counters = .{};
    for ([_]usize{ 0, 1, 64, 65, 70 }) |calls| {
        var group: Group = .{};
        group.control(.begin);
        for (0..calls) |_| group.bind("INSERT INTO model_call(operation_id) VALUES(?1)");
        group.sending(if (calls == 1) .with_writes else .separate);
        group.committed(&counters);
    }
    try std.testing.expectEqual(5, counters.commits);
    try std.testing.expectEqual(1, counters.inline_commits);
    try std.testing.expectEqual(200, counters.calls);
    try std.testing.expectEqual(1, counters.groups[0]);
    try std.testing.expectEqual(1, counters.groups[64]);
    try std.testing.expectEqual(2, counters.groups[65]);
}

test "MySQL metrics count only surviving model calls at confirmation across rollback and retry" {
    const call = "INSERT INTO model_call(operation_id) VALUES(?1)";
    for (std.enums.values(Group.Delivery)) |delivery| {
        for ([_]bool{ false, true }) |rollback| {
            for ([_]bool{ false, true }) |retry| {
                var counters: Counters = .{};
                var group: Group = .{};
                group.control(.begin);
                group.bind("INSERT INTO model_call_output(operation_id) VALUES(?1)");
                group.bind("UPDATE model_call SET attempt_ordinal=2");
                group.sending(delivery);
                group.committed(&counters);
                if (retry) {
                    group.control(.begin);
                    group.bind(call);
                    group.sending(.with_writes);
                    group.control(.rollback);
                }
                group.control(.begin);
                group.bind(call);
                group.control(.savepoint);
                group.bind(call);
                group.control(.release);
                group.control(.savepoint);
                group.bind(call);
                group.control(if (rollback) .rollback_to else .release);
                group.sending(delivery);
                try std.testing.expectEqual(1, counters.commits);
                try std.testing.expectEqual(0, counters.calls);
                group.committed(&counters);
                const calls: usize = if (rollback) 2 else 3;
                try std.testing.expectEqual(2, counters.commits);
                try std.testing.expectEqual(calls, counters.calls);
                try std.testing.expectEqual(1, counters.groups[0]);
                try std.testing.expectEqual(1, counters.groups[calls]);
                try std.testing.expectEqual(@as(u64, if (delivery == .with_writes) 2 else 0), counters.inline_commits);
            }
        }
    }
}

test "MySQL metrics count one cause per confirmation independently of inline delivery" {
    var counters: Counters = .{};
    var group: Group = .{};
    for (std.enums.values(Cause)) |cause| {
        for (std.enums.values(Group.Delivery)) |delivery| {
            group.control(.begin);
            group.cause = cause;
            group.sending(delivery);
            group.committed(&counters);
        }
        try std.testing.expectEqual(2, counters.causes[@backingInt(cause)]);
    }
    try std.testing.expectEqual(counters.causes.len, counters.inline_commits);
    try std.testing.expectEqual(2 * counters.causes.len, counters.commits);
}
