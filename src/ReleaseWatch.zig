const std = @import("std");
const upgrade = @import("upgrade.zig");
const release = @import("release_candidate.zig");
const release_schedule = @import("release_schedule.zig");
const upgrade_status = @import("upgrade_status.zig");
const ClientTask = @import("ClientTask.zig");
const test_poll = @import("test_poll");
const Self = @This();

init: std.process.Init = undefined,
allocator: std.mem.Allocator = undefined,
task: ClientTask = .{},
download: upgrade.Download = .{},
version: ?release.Version = null,
schedule: release_schedule.Schedule = .{},
archive: Archive = .{},

pub const Archive = struct {
    task: ClientTask = .{},
    init: std.process.Init = undefined,
    offer: ?upgrade_status.Version = null,
    cached: ?upgrade.CachedArchive = null,

    fn fetch(raw: *anyopaque, task: *ClientTask) !void {
        const self: *Archive = @ptrCast(@alignCast(raw));
        self.cached = try upgrade.prefetchArchive(self.init, self.offer.?, task.readContext().cancellation);
    }

    fn poll(self: *Archive, init: std.process.Init, offer: ?upgrade_status.Version, worker: ClientTask.Run) void {
        const changed = !std.meta.eql(self.offer, offer);
        if (self.task.thread != null) {
            if (changed) self.cancel();
            if (!self.task.completed()) return;
            self.task.join() catch {};
        }
        if (!changed) {
            self.task.requests().check() catch self.releasePath();
            return;
        }
        self.releasePath();
        self.offer = offer;
        if (offer == null) return;
        self.init = init;
        self.task.start(init.io, self, worker) catch {};
    }

    pub fn cancel(self: *Archive) void {
        self.task.cancel();
    }

    pub fn take(self: *Archive, version: upgrade_status.Version) ?upgrade.CachedArchive {
        if (!std.meta.eql(self.offer, @as(?upgrade_status.Version, version))) {
            self.cancel();
            return null;
        }
        self.task.join() catch return null;
        const cached = self.cached;
        self.cached = null;
        return cached;
    }

    fn releasePath(self: *Archive) void {
        if (self.cached) |cached| cached.deinit(self.init.gpa);
        self.cached = null;
    }

    fn settle(self: *Archive) void {
        self.cancel();
        self.task.join() catch {};
        self.releasePath();
    }
};

pub fn poll(self: *Self, init: std.process.Init, now_ms: u64, upgrading: bool) upgrade_status.Release {
    const status = self.pollWith(init, now_ms, work, gapMs);
    if (!upgrading and !self.schedule.settled) self.archive.poll(init, status.offer(), Archive.fetch);
    return status;
}

pub fn pendingArchive(self: *Self) ?*Archive {
    if (self.archive.task.thread == null and self.archive.cached == null) return null;
    return &self.archive;
}

pub fn ask(self: *Self, now_ms: u64) void {
    self.schedule = release_schedule.next(self.schedule, .{ .asked = now_ms });
}

pub fn settle(self: *Self) void {
    self.archive.settle();
    if (self.task.thread != null) {
        self.task.cancel();
        _ = self.task.join() catch {};
        self.releaseRead();
    }
    self.schedule = release_schedule.next(self.schedule, .settled);
}

pub fn deinit(self: *Self) void {
    self.settle();
    self.* = .{};
}

const Gap = *const fn (std.Io) u64;

fn pollWith(self: *Self, init: std.process.Init, now_ms: u64, worker: ClientTask.Run, gap: Gap) upgrade_status.Release {
    if (self.task.thread != null and self.task.completed()) {
        const found = if (self.task.join()) |_| self.version else |_| null;
        self.releaseRead();
        self.schedule = release_schedule.next(self.schedule, .{ .read = .{
            .moment = .{ .now_ms = now_ms, .gap_ms = gap(init.io) },
            .running = running(),
            .found = if (found) |version| upgrade.versionOf(version) else null,
        } });
    }
    if (self.schedule.startsRead(now_ms)) {
        self.init = init;
        self.allocator = init.gpa;
        self.version = null;
        if (self.task.start(init.io, self, worker)) {
            self.schedule = release_schedule.next(self.schedule, .started);
        } else |_| {
            self.schedule = release_schedule.next(self.schedule, .{ .start_failed = .{ .now_ms = now_ms, .gap_ms = gap(init.io) } });
        }
    }
    return self.schedule.release();
}

fn running() ?upgrade_status.Version {
    const version = release.Version.parse(@import("build_identity.zig").version()) catch return null;
    return upgrade.versionOf(version);
}

fn releaseRead(self: *Self) void {
    self.download.deinit(self.allocator);
    self.version = null;
}

fn work(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.version = try upgrade.latestVersion(self.init, self.allocator, task.readContext().cancellation, &self.download);
}

fn gapMs(io: std.Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return release_schedule.gap(std.mem.readInt(u64, &bytes, .little));
}

fn hour(_: std.Io) u64 {
    return 60 * std.time.ms_per_min;
}

test "SH-151 settle stops a read in flight and the watch reads no more" {
    const Blocked = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn started(count: *const std.atomic.Value(usize)) bool {
            return count.load(.acquire) != 0;
        }
        fn run(_: *anyopaque, task: *ClientTask) !void {
            _ = calls.fetchAdd(1, .acq_rel);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &task.cancellation.stopped, test_poll.isSet);
            return error.Cancelled;
        }
    };
    const io = std.testing.io;
    var init: std.process.Init = undefined;
    init.io = io;
    init.gpa = std.testing.allocator;
    var watch: Self = .{};
    defer watch.deinit();
    const offer: upgrade_status.Version = .{ .schema = 999, .patch = 2 };
    watch.schedule.latest = .{ .newer = offer };
    Blocked.calls.store(0, .release);

    try std.testing.expectEqual(@as(?upgrade_status.Version, offer), watch.pollWith(init, 0, Blocked.run, hour).offer());
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(10)), &Blocked.calls, Blocked.started);
    watch.settle();
    try std.testing.expect(watch.task.thread == null and watch.schedule.settled);
    try std.testing.expectEqualDeep(@as(?upgrade_status.Version, offer), watch.schedule.release().offer());
    watch.settle();
    try std.testing.expectEqualDeep(@as(?upgrade_status.Version, offer), watch.pollWith(init, std.math.maxInt(u32), Blocked.run, hour).offer());
    try std.testing.expectEqual(@as(usize, 1), Blocked.calls.load(.acquire));
    try std.testing.expect(watch.task.thread == null);
}

test "archive prefetch joins a matching transfer once and never retries unchanged offers on poll" {
    const Worker = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn run(raw: *anyopaque, _: *ClientTask) !void {
            const archive: *Archive = @ptrCast(@alignCast(raw));
            if (calls.fetchAdd(1, .acq_rel) != 0) return error.ReleaseDownloadFailed;
            archive.cached = .{ .path_name = try std.testing.allocator.dupe(u8, "offered") };
        }
    };
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    var archive: Archive = .{};
    defer archive.settle();
    Worker.calls.store(0, .release);
    const first: upgrade_status.Version = .{ .schema = 999, .patch = 1 };
    const next: upgrade_status.Version = .{ .schema = 999, .patch = 2 };
    archive.poll(init, first, Worker.run);
    const cached = archive.take(first) orelse return error.MissingArchive;
    defer cached.deinit(init.gpa);
    try std.testing.expectEqualStrings("offered", cached.path_name);
    archive.poll(init, first, Worker.run);
    try std.testing.expect(archive.take(first) == null);
    archive.poll(init, next, Worker.run);
    try std.testing.expect(archive.take(next) == null);
    archive.poll(init, next, Worker.run);
    try std.testing.expect(archive.take(next) == null);
    try std.testing.expectEqual(@as(usize, 2), Worker.calls.load(.acquire));
}

test "archive prefetch stops on stale selection, cancellation and departure" {
    const Worker = struct {
        fn run(_: *anyopaque, task: *ClientTask) !void {
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &task.cancellation.stopped, test_poll.isSet);
            return error.Cancelled;
        }
    };
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    const offer: upgrade_status.Version = .{ .schema = 999, .patch = 1 };
    for ([_]enum { stale, cancelled, departure }{ .stale, .cancelled, .departure }) |reason| {
        var archive: Archive = .{};
        defer archive.settle();
        archive.poll(init, offer, Worker.run);
        switch (reason) {
            .stale => try std.testing.expect(archive.take(.{ .schema = 999, .patch = 2 }) == null),
            .cancelled => archive.cancel(),
            .departure => archive.settle(),
        }
        try std.testing.expect(archive.task.cancellation.stopped.load(.acquire));
        try std.testing.expect(archive.take(offer) == null);
    }
}
