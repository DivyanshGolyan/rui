const std = @import("std");
const protocol = @import("protocol.zig");
const model_list = @import("model_list.zig");
const Observation = @import("model_observation.zig").Observation;

pub const Ending = union(enum) { listed, failed: protocol.ModelRefreshCause };

pub const Refresh = struct {
    generation: u64 = 0,
    phase: Phase = .idle,
    cause: protocol.ModelRefreshCause = .none,

    const Phase = enum { idle, queued, running, succeeded, unlisted, failed };

    const Event = union(enum) { ask: bool, start, end: Ending };

    fn move(self: *Refresh, event: Event) bool {
        switch (event) {
            .ask => |listed| if (!listed) {
                self.bump();
                self.phase = .unlisted;
            } else switch (self.phase) {
                .queued, .running => return false,
                .idle, .succeeded, .unlisted, .failed => {
                    self.bump();
                    self.phase = .queued;
                    self.cause = .none;
                },
            },
            .start => {
                if (self.phase != .queued) return false;
                self.phase = .running;
            },
            .end => |ending| {
                if (self.phase != .running) return false;
                switch (ending) {
                    .listed => {
                        self.phase = .succeeded;
                        self.cause = .none;
                    },
                    .failed => |cause| {
                        self.phase = .failed;
                        self.cause = cause;
                    },
                }
            },
        }
        return true;
    }

    fn bump(self: *Refresh) void {
        self.generation +%= 1;
        if (self.generation == 0) self.generation = 1;
    }

    pub fn ask(self: *Refresh, listed: bool) u64 {
        _ = self.move(.{ .ask = listed });
        return self.generation;
    }

    pub fn start(self: *Refresh) ?u64 {
        return if (self.move(.start)) self.generation else null;
    }

    pub fn settle(self: *Refresh, generation: ?u64, ending: Ending) bool {
        if (generation) |expected| return expected == self.generation and self.move(.{ .end = ending });
        return self.phase == .idle;
    }

    pub fn observe(self: Refresh, generation: u64) Observation {
        if (generation != self.generation) return .superseded;
        return switch (self.phase) {
            .idle => .unknown,
            .queued, .running => .pending,
            .succeeded => .succeeded,
            .unlisted => .unlisted,
            .failed => .{ .failed = self.cause },
        };
    }
};

pub const Catalog = struct {
    pub const Reason = enum { startup, use, manual };
    pub const Result = enum { validated, failed };
    const fresh_seconds = 24 * 60 * 60;
    const retry_seconds = 60;

    phase: enum { idle, queued, running, validated, failed } = .idle,
    check_after: i64 = 0,

    pub fn status(self: Catalog) model_list.CatalogStatus {
        return switch (self.phase) {
            .queued, .running => .pending,
            .idle => .idle,
            .validated => .validated,
            .failed => .failed,
        };
    }

    const Event = union(enum) { ask: Reason, start, end: Result };

    fn move(self: *Catalog, event: Event, now: i64) bool {
        switch (event) {
            .ask => |reason| {
                if (self.status() == .pending or (reason == .use and now < self.check_after)) return false;
                self.phase = .queued;
            },
            .start => {
                if (self.phase != .queued) return false;
                self.phase = .running;
            },
            .end => |result| {
                std.debug.assert(self.phase == .running);
                switch (result) {
                    .validated => {
                        self.phase = .validated;
                        self.check_after = now +| fresh_seconds;
                    },
                    .failed => {
                        self.phase = .failed;
                        self.check_after = @max(self.check_after, now +| retry_seconds);
                    },
                }
            },
        }
        return true;
    }

    pub fn ask(self: *Catalog, reason: Reason, now: i64) bool {
        return self.move(.{ .ask = reason }, now);
    }

    pub fn start(self: *Catalog) bool {
        return self.move(.start, 0);
    }

    pub fn finish(self: *Catalog, result: Result, now: i64) void {
        _ = self.move(.{ .end = result }, now);
    }
};

test "one catalog validation covers a day of use but not a manual check" {
    var catalog_check: Catalog = .{};
    try std.testing.expectEqual(.idle, catalog_check.status());
    try std.testing.expect(catalog_check.ask(.use, 1));
    try std.testing.expectEqual(.pending, catalog_check.status());
    try std.testing.expect(!catalog_check.ask(.manual, 2));
    try std.testing.expect(catalog_check.start());
    try std.testing.expect(!catalog_check.start());
    try std.testing.expect(!catalog_check.ask(.use, 3));
    try std.testing.expectEqual(.pending, catalog_check.status());
    catalog_check.finish(.validated, 10);
    try std.testing.expectEqual(.validated, catalog_check.status());
    const stale = 10 + 24 * 60 * 60;
    try std.testing.expect(!catalog_check.ask(.use, stale - 1));
    try std.testing.expect(catalog_check.ask(.use, stale));
    try std.testing.expect(catalog_check.start());
    catalog_check.finish(.failed, stale);
    try std.testing.expectEqual(.failed, catalog_check.status());
    try std.testing.expect(!catalog_check.ask(.use, stale + 59));
    try std.testing.expect(catalog_check.ask(.use, stale + 60));
    try std.testing.expect(catalog_check.start());
    catalog_check.finish(.failed, stale + 61);
    try std.testing.expect(catalog_check.ask(.manual, stale + 61));
    try std.testing.expect(catalog_check.start());
    catalog_check.finish(.validated, stale + 62);
    try std.testing.expect(catalog_check.ask(.manual, stale + 62));
    try std.testing.expect(catalog_check.start());
    catalog_check.finish(.failed, stale + 63);
    try std.testing.expect(!catalog_check.ask(.use, stale + 600));
    try std.testing.expect(catalog_check.ask(.startup, stale + 600));
}

fn at(phase: Refresh.Phase, generation: u64) Refresh {
    return .{ .generation = generation, .phase = phase, .cause = if (phase == .failed) .refused else .none };
}

test "asking for a refresh queues a new generation unless one is queued or running, and marks an unlisted connection at once" {
    const Row = struct { from: Refresh, listed: bool, to: Refresh };
    for ([_]Row{
        .{ .from = at(.idle, 0), .listed = true, .to = at(.queued, 1) },
        .{ .from = at(.succeeded, 4), .listed = true, .to = at(.queued, 5) },
        .{ .from = at(.failed, 4), .listed = true, .to = at(.queued, 5) },
        .{ .from = at(.unlisted, 4), .listed = true, .to = at(.queued, 5) },
        .{ .from = at(.queued, 4), .listed = true, .to = at(.queued, 4) },
        .{ .from = at(.running, 4), .listed = true, .to = at(.running, 4) },
        .{ .from = at(.idle, std.math.maxInt(u64)), .listed = true, .to = at(.queued, 1) },
        .{ .from = at(.idle, 0), .listed = false, .to = at(.unlisted, 1) },
        .{ .from = at(.running, 4), .listed = false, .to = at(.unlisted, 5) },
        .{ .from = at(.failed, 4), .listed = false, .to = .{ .generation = 5, .phase = .unlisted, .cause = .refused } },
        .{ .from = at(.queued, std.math.maxInt(u64)), .listed = false, .to = at(.unlisted, 1) },
    }) |row| {
        var refresh = row.from;
        try std.testing.expectEqual(row.to.generation, refresh.ask(row.listed));
        try std.testing.expectEqual(row.to, refresh);
    }
}

test "only a queued refresh starts running" {
    const Row = struct { from: Refresh, started: ?u64, to: Refresh };
    for ([_]Row{
        .{ .from = at(.queued, 3), .started = 3, .to = at(.running, 3) },
        .{ .from = at(.idle, 3), .started = null, .to = at(.idle, 3) },
        .{ .from = at(.running, 3), .started = null, .to = at(.running, 3) },
        .{ .from = at(.succeeded, 3), .started = null, .to = at(.succeeded, 3) },
        .{ .from = at(.unlisted, 3), .started = null, .to = at(.unlisted, 3) },
        .{ .from = at(.failed, 3), .started = null, .to = at(.failed, 3) },
    }) |row| {
        var refresh = row.from;
        try std.testing.expectEqual(row.started, refresh.start());
        try std.testing.expectEqual(row.to, refresh);
    }
}

test "a listing is published only for the running generation, or with no generation while no refresh was asked, and ends a running refresh" {
    const Row = struct { from: Refresh, generation: ?u64, ending: Ending, accepted: bool, to: Refresh };
    const unauthorized: Refresh = .{ .generation = 3, .phase = .failed, .cause = .unauthorized };
    for ([_]Row{
        .{ .from = at(.running, 3), .generation = 3, .ending = .listed, .accepted = true, .to = at(.succeeded, 3) },
        .{ .from = at(.running, 3), .generation = 3, .ending = .{ .failed = .unauthorized }, .accepted = true, .to = unauthorized },
        .{ .from = at(.running, 3), .generation = 2, .ending = .listed, .accepted = false, .to = at(.running, 3) },
        .{ .from = at(.running, 3), .generation = null, .ending = .listed, .accepted = false, .to = at(.running, 3) },
        .{ .from = at(.queued, 3), .generation = 3, .ending = .listed, .accepted = false, .to = at(.queued, 3) },
        .{ .from = at(.succeeded, 3), .generation = 3, .ending = .{ .failed = .refused }, .accepted = false, .to = at(.succeeded, 3) },
        .{ .from = at(.idle, 0), .generation = null, .ending = .listed, .accepted = true, .to = at(.idle, 0) },
        .{ .from = at(.idle, 0), .generation = null, .ending = .{ .failed = .refused }, .accepted = true, .to = at(.idle, 0) },
        .{ .from = at(.idle, 0), .generation = 0, .ending = .listed, .accepted = false, .to = at(.idle, 0) },
        .{ .from = at(.queued, 3), .generation = null, .ending = .listed, .accepted = false, .to = at(.queued, 3) },
        .{ .from = at(.succeeded, 3), .generation = null, .ending = .listed, .accepted = false, .to = at(.succeeded, 3) },
        .{ .from = at(.failed, 3), .generation = null, .ending = .listed, .accepted = false, .to = at(.failed, 3) },
        .{ .from = at(.unlisted, 3), .generation = null, .ending = .listed, .accepted = false, .to = at(.unlisted, 3) },
    }) |row| {
        var refresh = row.from;
        try std.testing.expectEqual(row.accepted, refresh.settle(row.generation, row.ending));
        try std.testing.expectEqual(row.to, refresh);
    }
}

test "a refresh is observed by its own generation and phase" {
    const Row = struct { refresh: Refresh, generation: u64, seen: Observation };
    for ([_]Row{
        .{ .refresh = at(.idle, 3), .generation = 3, .seen = .unknown },
        .{ .refresh = at(.queued, 3), .generation = 3, .seen = .pending },
        .{ .refresh = at(.running, 3), .generation = 3, .seen = .pending },
        .{ .refresh = at(.succeeded, 3), .generation = 3, .seen = .succeeded },
        .{ .refresh = at(.unlisted, 3), .generation = 3, .seen = .unlisted },
        .{ .refresh = at(.failed, 3), .generation = 3, .seen = .{ .failed = .refused } },
        .{ .refresh = at(.succeeded, 3), .generation = 2, .seen = .superseded },
        .{ .refresh = at(.running, 3), .generation = 4, .seen = .superseded },
    }) |row| try std.testing.expectEqual(row.seen, row.refresh.observe(row.generation));
}
