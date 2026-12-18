const frames = @import("tui_profile.zig");
const timing = @import("profile.zig");
const std = @import("std");
const log = @import("stall_log.zig");
const signal_stack = @import("signal_stack.zig");
const Phase = log.Phase;

const Progress = packed struct(u64) {
    phase: Phase,
    sequence: u56 = 0,
};

const Observer = struct {
    home: []const u8,
    sample: std.atomic.Value(u64) = .init(@bitCast(Progress{ .phase = .dispatch })),

    fn destroy(self: *Observer) void {
        std.heap.page_allocator.free(self.home);
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Observer) void {
        defer self.destroy();
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        var detector: Detector = .{};
        while (true) {
            const progress: Progress = @bitCast(self.sample.load(.acquire));
            if (progress.phase == .idle) return;
            const now: u64 = @intCast(@max(0, std.Io.Clock.awake.now(io).toMilliseconds()));
            if (detector.step(progress, now)) |event| log.record(self.home, .{
                .unix_ms = std.Io.Clock.real.now(io).toMilliseconds(),
                .awake_ms = event.elapsed,
                .phase = event.phase,
                .recovered = event.recovered,
            });
            var delay: std.c.timespec = .{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&delay, &delay);
        }
    }
};

threadlocal var active: ?*Observer = null;

pub fn start(environ: *std.process.Environ.Map, tty: *std.Io.File.Writer) void {
    tty.interface.vtable = &.{ .drain = drain, .sendFile = std.Io.File.Writer.sendFile };
    const home = environ.get("HOME") orelse return;
    if (!std.fs.path.isAbsolute(home) or active != null) return;
    const observer = std.heap.page_allocator.create(Observer) catch return;
    observer.* = .{ .home = std.heap.page_allocator.dupe(u8, home) catch {
        std.heap.page_allocator.destroy(observer);
        return;
    } };
    const thread = signal_stack.spawn(.{}, Observer.run, .{observer}) catch {
        observer.destroy();
        return;
    };
    thread.detach();
    active = observer;
}

pub fn stop() void {
    const observer = active orelse return;
    active = null;
    observer.sample.store(@bitCast(Progress{ .phase = .idle }), .release);
}

pub fn mark(phase: Phase) Phase {
    const observer = active orelse return .idle;
    const previous: Progress = @bitCast(observer.sample.load(.monotonic));
    observer.sample.store(@bitCast(Progress{ .phase = phase, .sequence = previous.sequence +% 1 }), .monotonic);
    return previous.phase;
}

fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const prior = mark(.write);
    defer _ = mark(prior);
    const writing = timing.begin();
    const buffered = writer.end;
    const n = try std.Io.File.Writer.drain(writer, data, splat);
    if (n != 0 or writer.end < buffered) frames.wrote(writing, frames.take());
    return n;
}

const Detector = struct {
    last: Progress = .{ .phase = .idle },
    since: u64 = 0,
    sampled: u64 = 0,
    reported: bool = false,

    const Event = struct { elapsed: u64, phase: Phase, recovered: bool };

    fn step(self: *Detector, current: Progress, now: u64) ?Event {
        const gap = now -| self.sampled > 750;
        self.sampled = now;
        const elapsed = now -| self.since;
        if (gap or self.last.sequence != current.sequence or self.last.phase != current.phase) {
            const recovered = self.reported and !gap;
            const previous = self.last.phase;
            self.* = .{ .last = current, .since = now, .sampled = now };
            return if (recovered) .{ .elapsed = elapsed, .phase = previous, .recovered = true } else null;
        }
        if (self.reported or elapsed < 2000 or current.phase == .idle) return null;
        self.reported = true;
        return .{ .elapsed = elapsed, .phase = current.phase, .recovered = false };
    }
};

test "TUI stall records one onset and recovery per unchanged phase, ignoring ticks and observer pauses" {
    for (std.enums.values(Phase)) |phase| {
        var detector: Detector = .{};
        var progress: Progress = .{ .phase = phase };
        for (0..20) |i| {
            progress.sequence += 1;
            try std.testing.expect(detector.step(progress, i * 250) == null);
        }
        try std.testing.expect(detector.step(progress, 9000) == null);
        for (1..8) |i| try std.testing.expect(detector.step(progress, 9000 + i * 250) == null);
        const onset = detector.step(progress, 11000);
        if (phase == .idle) {
            try std.testing.expect(onset == null);
            continue;
        }
        try std.testing.expectEqual(Detector.Event{ .elapsed = 2000, .phase = phase, .recovered = false }, onset.?);
        try std.testing.expect(detector.step(progress, 11500) == null);
        progress.sequence += 1;
        try std.testing.expectEqual(Detector.Event{ .elapsed = 2750, .phase = phase, .recovered = true }, detector.step(progress, 11750).?);
        try std.testing.expect(detector.step(progress, 12000) == null);
    }
}
