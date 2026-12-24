const timing = @import("ticket_timing.zig");
const cohort_max = @import("transition.zig").cohort_max;
const builtin = @import("builtin");
const std = @import("std");
const os = @import("os");
const Guarded = @import("../guarded.zig").Guarded;

pub const Serial = u64;

pub const Landed = struct {
    context: *anyopaque,
    durable: *const fn (context: *anyopaque, generation: u64) void,
    failed: *const fn (context: *anyopaque, err: anyerror) void,
    woken: *const fn (context: *anyopaque) void,
};

pub const Syncer = struct {
    io: std.Io,
    landed: Landed,
    shared: Guarded(Shared) = .init(.{}),
    work: std.Io.Condition = .init,
    synced: std.Io.Condition = .init,
    done: std.atomic.Value(Serial) = .init(0),
    wal: std.posix.fd_t = -1,
    thread: ?std.Thread = null,
    testing_fault: if (builtin.is_test) std.atomic.Value(bool) else void = if (builtin.is_test) .init(false) else {},
    testing_stall: if (builtin.is_test) ?*Stall else void = if (builtin.is_test) null else {},

    pub const Stall = struct {
        waiting: std.Io.Event = .unset,
        open: std.Io.Event = .unset,
    };

    pub fn holdForTesting(self: *Syncer, stall: *Stall) void {
        if (builtin.is_test) self.testing_stall = stall;
    }

    const Range = struct {
        after: Serial,
        through: Serial,

        fn order(ticket: Serial, range: Range) std.math.Order {
            if (ticket <= range.after) return .lt;
            if (ticket > range.through) return .gt;
            return .eq;
        }
    };

    const Shared = struct {
        watched: [cohort_max]Watched = @splat(.{}),
        requested: Serial = 0,
        requested_version: u32 = 0,
        requested_generation: u64 = 0,
        sealed: Serial = 0,
        failed: bool = false,
        stopping: bool = false,
        given_up: std.ArrayList(Range) = .empty,

        fn lastDiscarded(self: *const Shared) Serial {
            return if (self.given_up.getLastOrNull()) |last| last.through else 0;
        }
    };

    pub const State = enum { given_up, durable, pending };

    const Watched = struct {
        ticket: Serial = 0,
        publication: ?timing.Publication = null,
    };

    pub fn init(io: std.Io, landed: Landed) Syncer {
        return .{ .io = io, .landed = landed };
    }

    pub fn request(self: *Syncer, engine: anytype, generation: u64) ?Serial {
        const version = engine.dataVersion() catch |err| {
            self.fail(err);
            return null;
        };
        if (self.covered(version, generation)) |ticket| return ticket;
        const ticket = self.ask(version, generation);
        if (self.thread != null) return ticket;
        engine.syncWal() catch |err| {
            self.fail(err);
            return null;
        };
        self.land(ticket, generation);
        if (engine.walForSyncing()) |wal| self.start(wal) catch {
            _ = std.c.close(wal);
        };
        return ticket;
    }

    pub fn asked(self: *Syncer) Serial {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        return shared.requested;
    }

    pub fn askHeld(self: *Syncer) Serial {
        std.debug.assert(self.thread == null);
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        const open = shared.requested > self.done.raw and shared.requested > shared.sealed and shared.requested > shared.lastDiscarded();
        if (!open) shared.requested += 1;
        self.work.signal(self.io);
        return shared.requested;
    }

    pub const Cut = struct { serial: Serial, generation: u64 };

    pub fn capture(self: *Syncer) Cut {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        shared.sealed = shared.requested;
        return .{ .serial = shared.requested, .generation = shared.requested_generation };
    }

    pub fn landGroup(self: *Syncer, cut: Cut, group: ?timing.Group) void {
        std.debug.assert(self.thread == null);
        if (cut.serial <= self.done.raw) return;
        {
            const shared = self.shared.lock(self.io);
            defer self.shared.unlock(self.io);
            if (shared.failed) return;
        }
        self.publish(cut.serial, cut.generation, group);
    }

    pub fn giveUpAsked(self: *Syncer) !void {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        const done = self.done.raw;
        const last = shared.lastDiscarded();
        if (shared.requested <= @max(done, last)) return;
        defer self.synced.broadcast(self.io);
        errdefer shared.failed = true;
        if (last == 0 or done > last) {
            try shared.given_up.append(std.heap.c_allocator, .{ .after = done, .through = shared.requested });
        } else {
            const ranges = shared.given_up.items;
            ranges[ranges.len - 1].through = shared.requested;
        }
    }

    pub fn state(self: *Syncer, ticket: Serial) State {
        return self.stateWithTiming(ticket, null);
    }

    fn givenUp(shared: *const Shared, ticket: Serial) bool {
        return std.sort.binarySearch(Range, shared.given_up.items, ticket, Range.order) != null;
    }

    pub fn waitState(self: *Syncer, ticket: Serial) State {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        while (true) {
            if (givenUp(shared, ticket)) return .given_up;
            if (ticket <= self.done.raw) return .durable;
            if (shared.failed) return .pending;
            if (builtin.is_test) if (self.testing_stall) |stall| stall.waiting.set(self.io);
            self.shared.wait(self.io, &self.synced);
        }
    }

    pub fn stateWithTiming(self: *Syncer, ticket: Serial, publication: ?*?timing.Publication) State {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        if (givenUp(shared, ticket)) {
            if (publication) |out| out.* = null;
            return .given_up;
        }
        const done = ticket <= self.done.raw;
        if (publication) |out| out.* = if (done) published(shared, ticket) else blk: {
            watch(shared, ticket, self.done.raw);
            break :blk null;
        };
        return if (done) .durable else .pending;
    }

    fn watch(shared: *Shared, ticket: Serial, done: Serial) void {
        var free: ?*Watched = null;
        for (&shared.watched) |*entry| {
            if (entry.ticket == ticket) return;
            if (entry.ticket <= done and (free == null or entry.ticket < free.?.ticket)) free = entry;
        }
        if (free) |entry| entry.* = .{ .ticket = ticket };
    }

    fn published(shared: *const Shared, ticket: Serial) ?timing.Publication {
        for (shared.watched) |entry| {
            if (entry.ticket == ticket) return entry.publication;
        }
        return null;
    }

    pub fn durable(self: *Syncer, ticket: Serial) bool {
        return self.state(ticket) == .durable;
    }

    pub fn wait(self: *Syncer, ticket: Serial) bool {
        return self.waitState(ticket) == .durable;
    }

    pub fn stop(self: *Syncer) void {
        defer {
            const shared = self.shared.lock(self.io);
            defer self.shared.unlock(self.io);
            shared.given_up.clearAndFree(std.heap.c_allocator);
        }
        const thread = self.thread orelse return;
        {
            const shared = self.shared.lock(self.io);
            defer self.shared.unlock(self.io);
            shared.stopping = true;
            self.work.signal(self.io);
        }
        thread.join();
        self.thread = null;
        _ = std.c.close(self.wal);
        self.wal = -1;
    }

    fn covered(self: *Syncer, version: ?u32, generation: u64) ?Serial {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        if ((version orelse shared.requested_version) != shared.requested_version or generation > shared.requested_generation) return null;
        if (shared.sealed == shared.requested and shared.sealed > self.done.raw) return null;
        return shared.requested;
    }

    fn ask(self: *Syncer, version: ?u32, generation: u64) Serial {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        shared.requested_version = version orelse shared.requested_version;
        shared.requested += 1;
        shared.requested_generation = @max(shared.requested_generation, generation);
        self.work.signal(self.io);
        return shared.requested;
    }

    fn start(self: *Syncer, wal: std.posix.fd_t) error{SystemResources}!void {
        std.debug.assert(self.thread == null);
        self.wal = wal;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
            self.wal = -1;
            return error.SystemResources;
        };
    }

    fn run(self: *Syncer) void {
        while (true) {
            const ticket, const generation = blk: {
                const shared = self.shared.lock(self.io);
                defer self.shared.unlock(self.io);
                while (shared.requested == self.done.raw and !shared.stopping and !shared.failed) self.shared.wait(self.io, &self.work);
                if (shared.failed or shared.requested == self.done.raw) return;
                break :blk .{ shared.requested, shared.requested_generation };
            };
            if (builtin.is_test) if (self.testing_stall) |stall| stall.open.waitUncancelable(self.io);
            const synced = if (builtin.is_test and self.testing_fault.load(.acquire)) error.SyncFailed else os.syncData(self.wal);
            if (synced) {
                self.land(ticket, generation);
            } else |err| {
                self.fail(err);
            }
            self.landed.woken(self.landed.context);
        }
    }

    fn land(self: *Syncer, ticket: Serial, generation: u64) void {
        self.publish(ticket, generation, null);
    }

    fn publish(self: *Syncer, ticket: Serial, generation: u64, group: ?timing.Group) void {
        self.landed.durable(self.landed.context, generation);
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        const ready_ns: u64 = @intCast(std.Io.Clock.Timestamp.now(self.io, .awake).raw.nanoseconds);
        for (&shared.watched) |*entry| {
            if (entry.ticket > self.done.raw and entry.ticket <= ticket) entry.publication = .{ .group = group, .ready_ns = ready_ns };
        }
        if (ticket > self.done.raw) self.done.store(ticket, .release);
        self.synced.broadcast(self.io);
    }

    fn fail(self: *Syncer, err: anyerror) void {
        self.landed.failed(self.landed.context, err);
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        shared.failed = true;
        self.synced.broadcast(self.io);
    }
};

const Recorder = struct {
    generations: std.atomic.Value(u64) = .init(0),
    landings: std.atomic.Value(u32) = .init(0),
    failures: std.atomic.Value(u32) = .init(0),
    watched: ?struct { syncer: *Syncer, ticket: Serial } = null,
    woke_durable: std.atomic.Value(bool) = .init(false),
    wakes: std.atomic.Value(u32) = .init(0),

    fn landed(self: *Recorder) Landed {
        return .{ .context = self, .durable = durable, .failed = failed, .woken = woken };
    }

    fn durable(context: *anyopaque, generation: u64) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.generations.store(generation, .release);
        _ = self.landings.fetchAdd(1, .acq_rel);
    }

    fn failed(context: *anyopaque, _: anyerror) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        _ = self.failures.fetchAdd(1, .acq_rel);
    }

    fn woken(context: *anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        if (self.watched) |watched| self.woke_durable.store(watched.syncer.durable(watched.ticket), .release);
        _ = self.wakes.fetchAdd(1, .acq_rel);
    }
};

fn tempWal(tmp: *std.testing.TmpDir) !std.posix.fd_t {
    const file = try tmp.dir.createFile(std.testing.io, "store.db-wal", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "frames");
    return file.handle;
}

test "a ticket lands after its sync and publishes the generation it was asked for" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    try syncer.start(try tempWal(&tmp));
    defer syncer.stop();
    const ticket = syncer.ask(0, 7);
    try std.testing.expect(syncer.wait(ticket));
    try std.testing.expect(syncer.durable(ticket));
    try std.testing.expectEqual(@as(u64, 7), recorder.generations.load(.acquire));
}

test "the helper thread wakes its owner only once the ticket answers durable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const ticket: Serial = 1;
    recorder.watched = .{ .syncer = &syncer, .ticket = ticket };
    try syncer.start(try tempWal(&tmp));
    defer syncer.stop();
    try std.testing.expectEqual(ticket, syncer.ask(0, 3));
    try std.testing.expect(syncer.wait(ticket));
    while (recorder.wakes.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expect(recorder.woke_durable.load(.acquire));
}

test "requests made before a sync starts share it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const shared = syncer.shared.lock(std.testing.io);
    try syncer.start(try tempWal(&tmp));
    defer syncer.stop();
    var tickets: [16]Serial = undefined;
    for (&tickets, 1..) |*ticket, generation| {
        shared.requested += 1;
        shared.requested_generation = generation;
        ticket.* = shared.requested;
    }
    syncer.work.signal(std.testing.io);
    syncer.shared.unlock(std.testing.io);
    for (tickets) |ticket| try std.testing.expect(syncer.wait(ticket));
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    try std.testing.expectEqual(@as(u64, 16), recorder.generations.load(.acquire));
}

test "a failed sync fails every waiter and lands nothing after it" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[1]);
    // POSIX: fsync on a pipe fails with EINVAL.
    try syncer.start(fds[0]);
    defer syncer.stop();
    const first = syncer.ask(0, 1);
    try std.testing.expect(!syncer.wait(first));
    try std.testing.expect(!syncer.wait(syncer.ask(0, 2)));
    try std.testing.expectEqual(@as(u32, 1), recorder.failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), recorder.landings.load(.acquire));
}

test "stop syncs what is still requested" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    try syncer.start(try tempWal(&tmp));
    const ticket = syncer.ask(0, 3);
    syncer.stop();
    try std.testing.expect(syncer.durable(ticket));
    try std.testing.expectEqual(@as(u64, 3), recorder.generations.load(.acquire));
}

test "a pending ticket keeps its first covering publication time across later groups" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    var ready: ?timing.Publication = null;
    const first = syncer.askHeld();
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(null, ready);
    try std.testing.expectEqual(first, syncer.askHeld());
    syncer.landGroup(syncer.capture(), .{ .other_queries = 17 });
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    const stamp = ready.?.ready_ns;
    const later = syncer.askHeld();
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(stamp, ready.?.ready_ns);
    try std.testing.expectEqual(17, ready.?.group.?.other_queries);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(later, &ready));
    try std.testing.expectEqual(null, ready);
    const next = syncer.askHeld();
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(next, &ready));
    try std.testing.expectEqual(null, ready);
    try syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.stateWithTiming(next, &ready));
}

test "every parked ticket keeps the time of the publication that made it durable, read in any order" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    var ready: ?timing.Publication = null;
    const first = syncer.askHeld();
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(first, &ready));
    syncer.landGroup(syncer.capture(), .{ .other_queries = 1 });
    const second = syncer.askHeld();
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(second, &ready));
    syncer.landGroup(syncer.capture(), .{ .other_queries = 2 });
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(second, &ready));
    try std.testing.expectEqual(2, ready.?.group.?.other_queries);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(1, ready.?.group.?.other_queries);
    var parked: [cohort_max]Serial = undefined;
    for (&parked) |*ticket| {
        ticket.* = syncer.askHeld();
        try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(ticket.*, &ready));
        _ = syncer.capture();
    }
    syncer.landGroup(syncer.capture(), .{ .other_queries = 3 });
    for (parked) |ticket| {
        try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(ticket, &ready));
        try std.testing.expectEqual(3, ready.?.group.?.other_queries);
    }
}

test "a ticket asked before its writes commit lands only when they do, and lands with every earlier one" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    const first = syncer.askHeld();
    const second = syncer.askHeld();
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(second, syncer.askHeld());
    try std.testing.expect(!syncer.durable(first) and !syncer.durable(second));
    var cut = syncer.capture();
    cut.generation = 5;
    syncer.landGroup(cut, null);
    try std.testing.expect(syncer.durable(first) and syncer.durable(second));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    const lost = syncer.askHeld();
    try syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(lost));
    try std.testing.expectEqual(Syncer.State.durable, syncer.state(second));
    const later = syncer.askHeld();
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expect(!syncer.durable(lost));
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(lost));
    try std.testing.expectEqual(Syncer.State.durable, syncer.state(later));
}

test "a ticket landed inline before the thread starts is durable" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const ticket = syncer.ask(0, 4);
    try std.testing.expect(!syncer.durable(ticket));
    syncer.land(ticket, 4);
    try std.testing.expect(syncer.wait(ticket));
    try std.testing.expectEqual(@as(u64, 4), recorder.generations.load(.acquire));
}

test "a syncer held by its own group stays pending while an equal serial lands on another" {
    var held_recorder: Recorder = .{};
    var landed_recorder: Recorder = .{};
    var held: Syncer = .init(std.testing.io, held_recorder.landed());
    var landed: Syncer = .init(std.testing.io, landed_recorder.landed());
    const held_serial = held.askHeld();
    const landed_serial = landed.askHeld();
    try std.testing.expectEqual(held_serial, landed_serial);
    landed.landGroup(landed.capture(), null);
    try std.testing.expect(landed.durable(landed_serial));
    try std.testing.expect(!held.durable(held_serial));
    try std.testing.expectEqual(Syncer.State.pending, held.state(held_serial));
    try std.testing.expectEqual(@as(u32, 0), held_recorder.landings.load(.acquire));
    held.landGroup(held.capture(), null);
    try std.testing.expect(held.durable(held_serial));
    try std.testing.expectEqual(@as(u32, 1), held_recorder.landings.load(.acquire));
}

test "a syncer that lands first does not make an equal serial on a held syncer durable" {
    var held_recorder: Recorder = .{};
    var landed_recorder: Recorder = .{};
    var held: Syncer = .init(std.testing.io, held_recorder.landed());
    var landed: Syncer = .init(std.testing.io, landed_recorder.landed());
    const held_serial = held.askHeld();
    const landed_serial = landed.askHeld();
    try std.testing.expectEqual(held_serial, landed_serial);
    landed.landGroup(landed.capture(), null);
    try std.testing.expect(!held.durable(held_serial));
    try std.testing.expectEqual(Syncer.State.pending, held.state(held_serial));
    try std.testing.expectEqual(@as(u32, 0), held_recorder.landings.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), landed_recorder.landings.load(.acquire));
}

test "a request made after its group is sealed is not covered by that group's landing" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const sealed_serial = syncer.askHeld();
    var cut = syncer.capture();
    cut.generation = 5;
    try std.testing.expectEqual(sealed_serial, cut.serial);
    const after = syncer.askHeld();
    try std.testing.expect(after > cut.serial);
    syncer.landGroup(cut, null);
    try std.testing.expect(syncer.durable(cut.serial));
    try std.testing.expect(!syncer.durable(after));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
}

test "a group given up after its commit failed does not block a later successful group" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    const abandoned = syncer.askHeld();
    _ = syncer.capture();
    try syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(abandoned));
    const later = syncer.askHeld();
    try std.testing.expect(later > abandoned);
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expectEqual(Syncer.State.durable, syncer.state(later));
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(abandoned));
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
}

test "stop lands what was asked, and a cut captured before stop does not land twice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    try syncer.start(try tempWal(&tmp));
    const ticket = syncer.ask(0, 3);
    const cut = syncer.capture();
    syncer.stop();
    try std.testing.expect(syncer.durable(ticket));
    syncer.landGroup(cut, null);
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), recorder.generations.load(.acquire));
}

test "a cut captured before a failed sync lands nothing" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    const ticket = syncer.askHeld();
    const cut = syncer.capture();
    syncer.fail(error.SyncFailed);
    syncer.landGroup(cut, null);
    try std.testing.expect(!syncer.durable(cut.serial));
    try std.testing.expectEqual(Syncer.State.pending, syncer.state(ticket));
    try syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(ticket));
    try std.testing.expectEqual(@as(u32, 1), recorder.failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), recorder.landings.load(.acquire));
}

test "L1 S3b two asks in one open group return the same serial and an ask after capture starts a new one" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const first = syncer.askHeld();
    try std.testing.expectEqual(first, syncer.askHeld());
    _ = syncer.capture();
    const second = syncer.askHeld();
    try std.testing.expect(second > first);
    try std.testing.expectEqual(second, syncer.askHeld());
}

test "L1 S3b an ask after a landed group starts a new serial, even when the landed generation is 0 or repeats" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const zero = syncer.askHeld();
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expect(syncer.durable(zero));
    try std.testing.expectEqual(@as(u64, 0), recorder.generations.load(.acquire));
    const after_zero = syncer.askHeld();
    try std.testing.expect(after_zero > zero);
    try std.testing.expect(!syncer.durable(after_zero));
    var first_five = syncer.capture();
    first_five.generation = 5;
    syncer.landGroup(first_five, null);
    try std.testing.expect(syncer.durable(after_zero));
    const after_five = syncer.askHeld();
    try std.testing.expect(after_five > after_zero);
    try std.testing.expect(!syncer.durable(after_five));
    var repeated = syncer.capture();
    repeated.generation = 5;
    syncer.landGroup(repeated, null);
    try std.testing.expect(syncer.durable(after_five));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), recorder.landings.load(.acquire));
}

test "late observers distinguish consecutive discards from durable replacements across many losses" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    var rounds: [64]struct { lost: [3]Serial, replacement: Serial } = undefined;
    for (&rounds) |*round| {
        for (&round.lost) |*ticket| {
            ticket.* = syncer.askHeld();
            try std.testing.expectEqual(Syncer.State.pending, syncer.state(ticket.*));
            try syncer.giveUpAsked();
            try std.testing.expectEqual(Syncer.State.given_up, syncer.state(ticket.*));
        }
        round.replacement = syncer.askHeld();
        try std.testing.expectEqual(Syncer.State.pending, syncer.state(round.replacement));
        syncer.landGroup(syncer.capture(), null);
    }
    {
        const shared = syncer.shared.lock(std.testing.io);
        defer syncer.shared.unlock(std.testing.io);
        try std.testing.expectEqual(rounds.len, shared.given_up.items.len);
        for (rounds, shared.given_up.items) |round, range| {
            try std.testing.expectEqual(round.lost[0] - 1, range.after);
            try std.testing.expectEqual(round.lost[2], range.through);
        }
    }
    for (rounds) |round| {
        for (round.lost) |ticket| {
            try std.testing.expectEqual(Syncer.State.given_up, syncer.state(ticket));
            try std.testing.expectEqual(Syncer.State.given_up, syncer.waitState(ticket));
            try std.testing.expect(!syncer.durable(ticket));
        }
        try std.testing.expectEqual(Syncer.State.durable, syncer.state(round.replacement));
        try std.testing.expect(syncer.wait(round.replacement));
    }
}

test "L1 S3b a sibling landing its own group between an ask and its landing does not make the ticket durable" {
    var held_recorder: Recorder = .{};
    var sibling_recorder: Recorder = .{};
    var held: Syncer = .init(std.testing.io, held_recorder.landed());
    var sibling: Syncer = .init(std.testing.io, sibling_recorder.landed());
    const ticket = held.askHeld();
    _ = sibling.askHeld();
    sibling.landGroup(sibling.capture(), null);
    _ = sibling.askHeld();
    sibling.landGroup(sibling.capture(), null);
    try std.testing.expect(!held.durable(ticket));
    try std.testing.expectEqual(Syncer.State.pending, held.state(ticket));
    try std.testing.expectEqual(@as(u32, 0), held_recorder.landings.load(.acquire));
    var cut = held.capture();
    cut.generation = 7;
    held.landGroup(cut, null);
    try std.testing.expect(held.durable(ticket));
    try std.testing.expectEqual(@as(u64, 7), held_recorder.generations.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), held_recorder.landings.load(.acquire));
}

const poll = @import("test_poll");

const Waiter = struct {
    syncer: *Syncer,
    ticket: Serial,
    state: Syncer.State = .pending,
    started: std.atomic.Value(bool) = .init(false),
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *Waiter) void {
        self.started.store(true, .release);
        self.state = self.syncer.waitState(self.ticket);
        self.returned.store(true, .release);
    }
};

fn awaitReturn(returned: *const std.atomic.Value(bool)) bool {
    poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), returned, poll.isSet) catch return false;
    return true;
}

test "waitState returns durable once the helper thread lands a ticket a thread is waiting on" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    try syncer.start(try tempWal(&tmp));
    defer syncer.stop();
    const ticket = syncer.ask(0, 4);
    var waiter: Waiter = .{ .syncer = &syncer, .ticket = ticket };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    const woke = awaitReturn(&waiter.returned);
    if (!woke) syncer.fail(error.Unblocked);
    thread.join();
    try std.testing.expect(woke);
    try std.testing.expectEqual(Syncer.State.durable, waiter.state);
}

test "waitState returns given_up when another thread gives up the ticket while it waits, and keeps saying so after it lands" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    defer syncer.stop();
    const ticket = syncer.askHeld();
    var waiter: Waiter = .{ .syncer = &syncer, .ticket = ticket };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), &waiter.started, poll.isSet);
    try syncer.giveUpAsked();
    const woke = awaitReturn(&waiter.returned);
    if (!woke) syncer.fail(error.Unblocked);
    thread.join();
    try std.testing.expect(woke);
    try std.testing.expectEqual(Syncer.State.given_up, waiter.state);
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expect(!syncer.durable(ticket));
    try std.testing.expectEqual(Syncer.State.given_up, syncer.waitState(ticket));
}

test "waitState returns pending when the syncer fails before a waited ticket lands" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[1]);
    // POSIX: fsync on a pipe fails with EINVAL.
    try syncer.start(fds[0]);
    defer syncer.stop();
    const ticket = syncer.ask(0, 1);
    var waiter: Waiter = .{ .syncer = &syncer, .ticket = ticket };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    const woke = awaitReturn(&waiter.returned);
    if (!woke) try syncer.giveUpAsked();
    thread.join();
    try std.testing.expect(woke);
    try std.testing.expectEqual(Syncer.State.pending, waiter.state);
    try std.testing.expect(!syncer.durable(ticket));
}
