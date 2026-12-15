const std = @import("std");

pub const Publication = struct {
    ready_ns: u64,
    group: ?Group = null,
};

pub const Group = struct {
    group_open_ns: u64 = 0,
    ticket_asked_ns: u64 = 0,
    commit_requested_ns: u64 = 0,
    commit_sent_ns: u64 = 0,
    commit_reply_ns: u64 = 0,
    commit_ack_ns: u64 = 0,
    other_query_ns: u64 = 0,
    other_queries: u64 = 0,
};

pub const Probe = struct {
    opened_ns: u64 = 0,
    group: ?Group = null,

    pub fn begin(self: *Probe, io: std.Io) void {
        self.* = .{ .opened_ns = now(io) };
    }

    pub fn ask(self: *Probe, io: std.Io, query_ns: u64, trips: u64) void {
        if (self.group != null) return;
        self.group = .{ .group_open_ns = self.opened_ns, .ticket_asked_ns = now(io), .other_query_ns = query_ns, .other_queries = trips };
    }

    pub fn request(self: *Probe, io: std.Io, query_ns: u64, trips: u64) void {
        if (self.group) |*g| {
            g.commit_requested_ns = now(io);
            g.other_query_ns = query_ns - g.other_query_ns;
            g.other_queries = trips - g.other_queries;
        }
    }

    pub fn mark(self: *Probe, io: std.Io, comptime field: std.meta.FieldEnum(Group)) void {
        if (self.group) |*g| @field(g, @tagName(field)) = now(io);
    }

    fn now(io: std.Io) u64 {
        return @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
    }
};

test "ticket query counters start at the group's first ask, exclude work before it and reset between groups" {
    const io = std.testing.io;
    var probe: Probe = .{};
    probe.begin(io);
    probe.request(io, 10, 1);
    try std.testing.expect(probe.group == null);
    probe.ask(io, 100, 7);
    const first = probe.group.?.ticket_asked_ns;
    probe.ask(io, 120, 8);
    try std.testing.expectEqual(first, probe.group.?.ticket_asked_ns);
    probe.request(io, 150, 9);
    probe.mark(io, .commit_sent_ns);
    probe.mark(io, .commit_reply_ns);
    probe.mark(io, .commit_ack_ns);
    const g = probe.group.?;
    try std.testing.expectEqual(50, g.other_query_ns);
    try std.testing.expectEqual(2, g.other_queries);
    try std.testing.expect(g.group_open_ns <= g.ticket_asked_ns and g.ticket_asked_ns <= g.commit_requested_ns);
    try std.testing.expect(g.commit_requested_ns <= g.commit_sent_ns and g.commit_sent_ns <= g.commit_reply_ns and g.commit_reply_ns <= g.commit_ack_ns);
    probe.begin(io);
    try std.testing.expect(probe.group == null);
}
