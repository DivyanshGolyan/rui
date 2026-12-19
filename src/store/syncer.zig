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

    const Shared = struct {
        watched: [cohort_max]Watched = @splat(.{}),
        requested: Serial = 0,
        requested_version: u32 = 0,
        requested_generation: u64 = 0,
        sealed: Serial = 0,
        failed: bool = false,
        stopping: bool = false,
        given_up: struct { after: Serial = 0, through: Serial = 0 } = .{},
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

    pub fn askUncommitted(self: *Syncer, generation: u64) Serial {
        std.debug.assert(self.thread == null);
        if (self.covered(null, generation)) |ticket| return ticket;
        return self.ask(null, generation);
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

    pub fn giveUpAsked(self: *Syncer) void {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        shared.given_up = .{ .after = self.done.raw, .through = shared.requested };
    }

    pub fn state(self: *Syncer, ticket: Serial) State {
        return self.stateWithTiming(ticket, null);
    }

    pub fn stateWithTiming(self: *Syncer, ticket: Serial, publication: ?*?timing.Publication) State {
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        const given_up = shared.given_up;
        if (ticket > given_up.after and ticket <= given_up.through) return .given_up;
        const done = self.durable(ticket);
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

    pub fn durable(self: *const Syncer, ticket: Serial) bool {
        return self.done.load(.acquire) >= ticket;
    }

    pub fn wait(self: *Syncer, ticket: Serial) bool {
        if (self.durable(ticket)) return true;
        const shared = self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        while (!self.durable(ticket) and !shared.failed) self.shared.wait(self.io, &self.synced);
        return self.durable(ticket);
    }

    pub fn stop(self: *Syncer) void {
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
    // A pipe cannot be synced, so the first sync fails.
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
    var ready: ?timing.Publication = null;
    const first = syncer.askUncommitted(1);
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(null, ready);
    _ = syncer.askUncommitted(2);
    syncer.landGroup(syncer.capture(), .{ .other_queries = 17 });
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    const stamp = ready.?.ready_ns;
    const later = syncer.askUncommitted(3);
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(stamp, ready.?.ready_ns);
    try std.testing.expectEqual(17, ready.?.group.?.other_queries);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(later, &ready));
    try std.testing.expectEqual(null, ready);
    const next = syncer.askUncommitted(4);
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(next, &ready));
    try std.testing.expectEqual(null, ready);
    syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.stateWithTiming(next, &ready));
}

test "every parked ticket keeps the time of the publication that made it durable, read in any order" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    var ready: ?timing.Publication = null;
    const first = syncer.askUncommitted(1);
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(first, &ready));
    syncer.landGroup(syncer.capture(), .{ .other_queries = 1 });
    const second = syncer.askUncommitted(2);
    try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(second, &ready));
    syncer.landGroup(syncer.capture(), .{ .other_queries = 2 });
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(second, &ready));
    try std.testing.expectEqual(2, ready.?.group.?.other_queries);
    try std.testing.expectEqual(Syncer.State.durable, syncer.stateWithTiming(first, &ready));
    try std.testing.expectEqual(1, ready.?.group.?.other_queries);
    var parked: [cohort_max]Serial = undefined;
    for (&parked, 0..) |*ticket, generation| {
        ticket.* = syncer.askUncommitted(3 + generation);
        try std.testing.expectEqual(Syncer.State.pending, syncer.stateWithTiming(ticket.*, &ready));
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
    const first = syncer.askUncommitted(3);
    const second = syncer.askUncommitted(5);
    try std.testing.expect(first < second);
    try std.testing.expectEqual(second, syncer.askUncommitted(4));
    try std.testing.expect(!syncer.durable(first) and !syncer.durable(second));
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expect(syncer.durable(first) and syncer.durable(second));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    const lost = syncer.askUncommitted(7);
    syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(lost));
    try std.testing.expectEqual(Syncer.State.durable, syncer.state(second));
    const later = syncer.askUncommitted(9);
    syncer.landGroup(syncer.capture(), null);
    try std.testing.expect(syncer.durable(lost));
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

test "two syncers with equal serials never prove each other's tickets" {
    var first_recorder: Recorder = .{};
    var second_recorder: Recorder = .{};
    var first: Syncer = .init(std.testing.io, first_recorder.landed());
    var second: Syncer = .init(std.testing.io, second_recorder.landed());
    const first_serial = first.askUncommitted(1);
    const second_serial = second.askUncommitted(1);
    try std.testing.expectEqual(first_serial, second_serial);
    first.landGroup(first.capture(), null);
    try std.testing.expect(first.durable(first_serial));
    try std.testing.expect(!second.durable(second_serial));
    try std.testing.expectEqual(Syncer.State.pending, second.state(second_serial));
    try std.testing.expectEqual(@as(u32, 1), first_recorder.landings.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), second_recorder.landings.load(.acquire));
}

test "a syncer held by its own group stays pending while an equal serial lands on another" {
    var held_recorder: Recorder = .{};
    var landed_recorder: Recorder = .{};
    var held: Syncer = .init(std.testing.io, held_recorder.landed());
    var landed: Syncer = .init(std.testing.io, landed_recorder.landed());
    const held_serial = held.askUncommitted(1);
    const landed_serial = landed.askUncommitted(1);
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
    const held_serial = held.askUncommitted(1);
    const landed_serial = landed.askUncommitted(1);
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
    const sealed_serial = syncer.askUncommitted(5);
    const cut = syncer.capture();
    try std.testing.expectEqual(sealed_serial, cut.serial);
    const after = syncer.askUncommitted(5);
    try std.testing.expect(after > cut.serial);
    syncer.landGroup(cut, null);
    try std.testing.expect(syncer.durable(cut.serial));
    try std.testing.expect(!syncer.durable(after));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
}

test "a group given up after its commit failed does not block a later successful group" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const abandoned = syncer.askUncommitted(1);
    _ = syncer.capture();
    syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(abandoned));
    const later = syncer.askUncommitted(2);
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
    // A MySQL group has no WAL thread; its syncer is marked failed without one.
    const ticket = syncer.askUncommitted(1);
    const cut = syncer.capture();
    syncer.fail(error.SyncFailed);
    syncer.landGroup(cut, null);
    try std.testing.expect(!syncer.durable(cut.serial));
    try std.testing.expectEqual(Syncer.State.pending, syncer.state(ticket));
    syncer.giveUpAsked();
    try std.testing.expectEqual(Syncer.State.given_up, syncer.state(ticket));
    try std.testing.expectEqual(@as(u32, 1), recorder.failures.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), recorder.landings.load(.acquire));
}
