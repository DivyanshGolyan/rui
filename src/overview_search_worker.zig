const std = @import("std");
const ClientTask = @import("ClientTask.zig");
const host = @import("overview_search_host.zig");
const search = @import("overview_search.zig");

const Self = @This();

io: std.Io,
store: []const u8,
file: std.Io.File,
task: ClientTask = .{},
work: search.Work = undefined,
answer: ?host.Answer = null,

pub const Completion = struct {
    work: search.Work,
    outcome: anyerror!host.Answer,

    /// The answer as the search hears it: any failure is `failed`, except a broken canonical Store, which
    /// stops the overview. A ready page's rows stay in this Completion.
    pub fn answer(self: *const Completion) error{CanonicalStoreFailure}!search.Answer {
        const found = if (self.outcome) |*found| found else |err| return if (err == error.CanonicalStoreFailure) error.CanonicalStoreFailure else .failed;
        return switch (found.*) {
            .ready => |*page| .{ .ready = .{ .rows = page.rows[0..page.count], .next = page.next, .catching_up = page.catching_up } },
            .building => .building,
            .restart => .restart,
            .unsupported => .unsupported,
        };
    }
};

pub fn start(self: *Self, work: search.Work) !void {
    std.debug.assert(self.task.thread == null);
    self.work = work;
    self.answer = null;
    try self.task.start(self.io, self, run);
}

pub fn cancel(self: *Self) void {
    if (self.task.thread != null) self.task.cancel();
}

pub fn take(self: *Self) ?Completion {
    if (self.task.thread == null or !self.task.completed()) return null;
    return self.join();
}

pub fn join(self: *Self) Completion {
    const joined = self.task.joinRead();
    joined.outcome catch |err| return .{ .work = self.work, .outcome = err };
    return .{ .work = self.work, .outcome = self.answer orelse error.InvalidSessionSearch };
}

pub fn deinit(self: *Self) void {
    if (self.task.thread != null) {
        self.task.cancel();
        self.task.join() catch {};
    }
    self.file.close(self.io);
}

fn run(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.answer = try host.read(task.requests(), self.store, self.file, self.work);
}

test "a finished search reaches the search as its answer, and only a broken canonical Store stops the overview" {
    const work: search.Work = .{ .generation = 1, .request = .{ .start = .{} } };
    var ready: host.Answer = .{ .ready = .{ .rows = undefined, .count = 0, .next = null, .catching_up = true } };
    ready.ready.rows[0] = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = .{}, .archived = false };
    ready.ready.count = 1;
    const Case = struct { outcome: anyerror!host.Answer, expected: error{CanonicalStoreFailure}!std.meta.Tag(search.Answer) };
    for ([_]Case{
        .{ .outcome = ready, .expected = .ready },
        .{ .outcome = .building, .expected = .building },
        .{ .outcome = .restart, .expected = .restart },
        .{ .outcome = .unsupported, .expected = .unsupported },
        .{ .outcome = error.InvalidSessionSearch, .expected = .failed },
        .{ .outcome = error.Canceled, .expected = .failed },
        .{ .outcome = error.CanonicalStoreFailure, .expected = error.CanonicalStoreFailure },
    }) |case| {
        const completion: Completion = .{ .work = work, .outcome = case.outcome };
        const answer = completion.answer();
        const expected = case.expected catch |err| {
            try std.testing.expectError(err, answer);
            continue;
        };
        try std.testing.expectEqual(expected, std.meta.activeTag(try answer));
    }
    const completion: Completion = .{ .work = work, .outcome = ready };
    const page = (try completion.answer()).ready;
    try std.testing.expectEqual(@as(usize, 1), page.rows.len);
    try std.testing.expect(page.catching_up);
    try std.testing.expect(page.rows.ptr == &(completion.outcome catch unreachable).ready.rows);
}
