//! Makes the SQLite WAL durable on one helper thread, so the thread that holds the
//! Store waits on the disk only when it must. One sync covers every request made
//! before it starts, so requests that arrive while a sync runs share the next one.
const builtin = @import("builtin");
const std = @import("std");
const os = @import("os");

/// A point in the WAL: durable once `Syncer.durable` says so.
pub const Ticket = u64;

pub const Landed = struct {
    context: *anyopaque,
    /// Runs before any waiter for `generation` wakes, on whichever thread synced.
    durable: *const fn (context: *anyopaque, generation: u64) void,
    /// Runs once, before any waiter wakes; no later ticket lands.
    failed: *const fn (context: *anyopaque, err: anyerror) void,
    /// Runs on the helper thread after its sync landed or failed, once `durable` answers for it.
    woken: *const fn (context: *anyopaque) void,
};

pub const Syncer = struct {
    io: std.Io,
    landed: Landed,
    mutex: std.Io.Mutex = .init,
    work: std.Io.Condition = .init,
    synced: std.Io.Condition = .init,
    requested: Ticket = 0,
    requested_version: u32 = 0,
    requested_generation: u64 = 0,
    done: std.atomic.Value(Ticket) = .init(0),
    failed: bool = false,
    stopping: bool = false,
    /// Tickets in (after, through] were given up (`giveUpAsked`). Written by whichever thread runs
    /// the rewind and read by the loop, so both hold the mutex.
    given_up: struct { after: Ticket = 0, through: Ticket = 0 } = .{},
    wal: std.posix.fd_t = -1,
    thread: ?std.Thread = null,
    testing_fault: if (builtin.is_test) std.atomic.Value(bool) else void = if (builtin.is_test) .init(false) else {},

    pub fn init(io: std.Io, landed: Landed) Syncer {
        return .{ .io = io, .landed = landed };
    }

    /// Asks for everything `engine` has written, through commit `generation`, to become durable,
    /// and answers the ticket to wait on. Only the thread holding the Store asks. Until the helper
    /// thread starts (and always on MySQL, which has nothing to sync) the asker syncs inline; the
    /// first sync goes through SQLite, which also makes a new WAL's directory entry durable.
    /// Null once a sync failed.
    pub fn request(self: *Syncer, engine: anytype, generation: u64) ?Ticket {
        const version = engine.dataVersion() catch |err| {
            self.fail(err);
            return null;
        };
        if (version == self.requested_version and generation <= self.requested_generation) return self.newest();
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

    /// Answers a ticket for writes that are not committed yet, without syncing: on MySQL the
    /// execution loop's group is still open, and its COMMIT lands the ticket through `landAsked`.
    /// Only the thread holding the Store asks, and only while no helper thread syncs.
    pub fn askUncommitted(self: *Syncer, generation: u64) Ticket {
        std.debug.assert(self.thread == null);
        if (generation <= self.requested_generation) return self.newest();
        return self.ask(self.requested_version, generation);
    }

    /// Lands every ticket asked so far: the writes they cover were just committed, which on an
    /// engine with nothing to sync makes them durable.
    pub fn landAsked(self: *Syncer) void {
        std.debug.assert(self.thread == null);
        const ticket, const generation = blk: {
            self.hold();
            defer self.mutex.unlock(self.io);
            break :blk .{ self.requested, self.requested_generation };
        };
        if (ticket > self.done.raw) self.land(ticket, generation);
    }

    /// Gives up every ticket asked and not landed: the writes they waited on were lost with
    /// their connection, so they never land, even once a later ticket does.
    pub fn giveUpAsked(self: *Syncer) void {
        self.hold();
        defer self.mutex.unlock(self.io);
        self.given_up = .{ .after = self.done.raw, .through = self.requested };
    }

    pub fn givenUp(self: *Syncer, ticket: Ticket) bool {
        self.hold();
        defer self.mutex.unlock(self.io);
        return ticket > self.given_up.after and ticket <= self.given_up.through;
    }

    pub fn durable(self: *const Syncer, ticket: Ticket) bool {
        return self.done.load(.acquire) >= ticket;
    }

    /// Blocks until `ticket` is durable; false once a sync failed.
    pub fn wait(self: *Syncer, ticket: Ticket) bool {
        if (self.durable(ticket)) return true;
        self.hold();
        defer self.mutex.unlock(self.io);
        while (!self.durable(ticket) and !self.failed) self.synced.waitUncancelable(self.io, &self.mutex);
        return self.durable(ticket);
    }

    /// Syncs what is still requested, then ends the thread.
    pub fn stop(self: *Syncer) void {
        const thread = self.thread orelse return;
        self.hold();
        self.stopping = true;
        self.work.signal(self.io);
        self.mutex.unlock(self.io);
        thread.join();
        self.thread = null;
        _ = std.c.close(self.wal);
        self.wal = -1;
    }

    fn ask(self: *Syncer, version: u32, generation: u64) Ticket {
        self.hold();
        defer self.mutex.unlock(self.io);
        self.requested_version = version;
        self.requested += 1;
        self.requested_generation = @max(self.requested_generation, generation);
        self.work.signal(self.io);
        return self.requested;
    }

    fn newest(self: *Syncer) Ticket {
        self.hold();
        defer self.mutex.unlock(self.io);
        return self.requested;
    }

    /// From now on a request is synced on the helper thread through `wal`, which `stop` closes.
    fn start(self: *Syncer, wal: std.posix.fd_t) error{SystemResources}!void {
        std.debug.assert(self.thread == null);
        self.wal = wal;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
            self.wal = -1;
            return error.SystemResources;
        };
    }

    fn run(self: *Syncer) void {
        self.hold();
        while (true) {
            while (self.requested == self.done.raw and !self.stopping and !self.failed) self.work.waitUncancelable(self.io, &self.mutex);
            if (self.failed or self.requested == self.done.raw) break;
            const ticket = self.requested;
            const generation = self.requested_generation;
            self.mutex.unlock(self.io);
            const synced = if (builtin.is_test and self.testing_fault.load(.acquire)) error.SyncFailed else os.syncData(self.wal);
            if (synced) {
                self.land(ticket, generation);
            } else |err| {
                self.fail(err);
            }
            self.landed.woken(self.landed.context);
            self.hold();
        }
        self.mutex.unlock(self.io);
    }

    /// The Syncer's one lock, which guards every field but `done`'s lock-free reads.
    fn hold(self: *Syncer) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn land(self: *Syncer, ticket: Ticket, generation: u64) void {
        self.landed.durable(self.landed.context, generation);
        self.hold();
        defer self.mutex.unlock(self.io);
        if (ticket > self.done.raw) self.done.store(ticket, .release);
        self.synced.broadcast(self.io);
    }

    fn fail(self: *Syncer, err: anyerror) void {
        self.landed.failed(self.landed.context, err);
        self.hold();
        defer self.mutex.unlock(self.io);
        self.failed = true;
        self.synced.broadcast(self.io);
    }
};

const Recorder = struct {
    generations: std.atomic.Value(u64) = .init(0),
    landings: std.atomic.Value(u32) = .init(0),
    failures: std.atomic.Value(u32) = .init(0),
    /// When set, each wake records whether this ticket already answered durable.
    watched: ?struct { syncer: *Syncer, ticket: Ticket } = null,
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
    const ticket: Ticket = 1;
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
    // Hold the lock so the thread cannot take any request until all are in.
    syncer.hold();
    try syncer.start(try tempWal(&tmp));
    defer syncer.stop();
    var tickets: [16]Ticket = undefined;
    for (&tickets, 1..) |*ticket, generation| {
        syncer.requested += 1;
        syncer.requested_generation = generation;
        ticket.* = syncer.requested;
    }
    syncer.work.signal(std.testing.io);
    syncer.mutex.unlock(std.testing.io);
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

test "a ticket asked before its writes commit lands only when they do, and lands with every earlier one" {
    var recorder: Recorder = .{};
    var syncer: Syncer = .init(std.testing.io, recorder.landed());
    const first = syncer.askUncommitted(3);
    const second = syncer.askUncommitted(5);
    try std.testing.expect(first < second);
    // A second ask for writes the first already covers shares its ticket.
    try std.testing.expectEqual(second, syncer.askUncommitted(4));
    try std.testing.expect(!syncer.durable(first) and !syncer.durable(second));
    syncer.landAsked();
    try std.testing.expect(syncer.durable(first) and syncer.durable(second));
    try std.testing.expectEqual(@as(u64, 5), recorder.generations.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    // Nothing new was asked, so landing again lands nothing.
    syncer.landAsked();
    try std.testing.expectEqual(@as(u32, 1), recorder.landings.load(.acquire));
    // Tickets whose writes were lost are given up, and stay given up once a later one lands.
    const lost = syncer.askUncommitted(7);
    syncer.giveUpAsked();
    try std.testing.expect(syncer.givenUp(lost) and !syncer.givenUp(second));
    const later = syncer.askUncommitted(9);
    syncer.landAsked();
    try std.testing.expect(syncer.durable(later) and syncer.givenUp(lost) and !syncer.givenUp(later));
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
