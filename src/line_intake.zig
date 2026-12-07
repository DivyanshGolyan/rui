const std = @import("std");
const line = @import("line.zig");
const line_wire = @import("line_wire.zig");
const change_ring = @import("change_ring.zig");
const store = @import("store.zig");
const socket_flags = @import("os").socket.send_flags;

pub const Waker = struct {
    pipe: std.posix.fd_t = -1,
    armed: std.atomic.Value(bool) = .init(false),
    open: std.atomic.Value(bool) = .init(false),

    pub fn notify(self: *Waker) void {
        if (!self.open.load(.seq_cst)) return;
        if (self.armed.swap(true, .seq_cst)) return;
        _ = std.c.send(self.pipe, "x", 1, socket_flags);
    }

    fn hasLines(context: *anyopaque) bool {
        const self: *Waker = @ptrCast(@alignCast(context));
        return self.open.load(.seq_cst);
    }

    fn notifyContext(context: *anyopaque) void {
        const self: *Waker = @ptrCast(@alignCast(context));
        self.notify();
    }
};

/// The tokens of the open lines, read by request workers that act for a line: an app claims calls
/// under its line's token, and only while that line is open. One cell per line slot; zero is free.
pub const OpenLines = struct {
    cells: []std.atomic.Value(u64),
    /// Moves after each close clears its cell, so a reader that saw a count before sweeping the
    /// closed lines' claims sweeps again for any line that closed since.
    closes: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !OpenLines {
        const cells = try allocator.alloc(std.atomic.Value(u64), capacity);
        @memset(cells, .init(0));
        return .{ .cells = cells };
    }

    /// The Store's view: which of this Host's claimant lines are still open.
    pub fn openLine(self: *const OpenLines) store.AppCallOpenLine {
        return .{ .context = self, .contains = containsContext };
    }

    fn containsContext(context: *const anyopaque, token: u64) bool {
        const self: *const OpenLines = @ptrCast(@alignCast(context));
        return self.contains(token);
    }

    pub fn deinit(self: *OpenLines, allocator: std.mem.Allocator) void {
        allocator.free(self.cells);
        self.cells = &.{};
    }

    /// Line `token` now holds slot `index`.
    pub fn opened(self: *OpenLines, index: usize, token: u64) void {
        self.cells[index].store(token, .release);
    }

    /// The line in slot `index` closed: its claims may no longer be answered, and sweepers see the count move.
    pub fn closed(self: *OpenLines, index: usize) void {
        self.cells[index].store(0, .release);
        _ = self.closes.fetchAdd(1, .release);
    }

    /// How many lines have closed; a sweep that starts after reading it sees each of those lines closed.
    pub fn closeCount(self: *const OpenLines) u64 {
        return self.closes.load(.acquire);
    }

    pub fn contains(self: *const OpenLines, token: u64) bool {
        if (token == 0) return false;
        for (self.cells) |*cell| if (cell.load(.acquire) == token) return true;
        return false;
    }
};

pub const Pool = struct {
    const Slot = struct { line: *line.Line, fd: std.posix.fd_t };

    /// Set once by attach, before the first open; the first open allocates the slots.
    capacity: usize = 0,
    slots: []?Slot = &.{},
    count: usize = 0,
    next_token: u64 = 1,
    waker: Waker = .{},
    subscriber: store.CommitSubscriber = undefined,
    allocator: ?std.mem.Allocator = null,
    captures: usize = 0,
    view: ?*change_ring.Ring.View = null,
    /// Shared with request workers; sized to `capacity`.
    open_lines: ?*OpenLines = null,
    closes_seen: u64 = 0,

    pub fn attach(self: *Pool, pipe: std.posix.fd_t, capacity: usize, open_lines: ?*OpenLines) void {
        if (open_lines) |lines| std.debug.assert(lines.cells.len == capacity);
        self.waker.pipe = pipe;
        self.capacity = capacity;
        self.open_lines = open_lines;
        self.subscriber = .{ .context = &self.waker, .notify = Waker.notifyContext, .has_lines = Waker.hasLines };
    }

    pub fn subscribe(self: *Pool, slot: *std.atomic.Value(?*const store.CommitSubscriber)) void {
        slot.store(&self.subscriber, .release);
    }

    pub fn unsubscribe(slot: *std.atomic.Value(?*const store.CommitSubscriber)) void {
        slot.store(null, .release);
    }

    pub fn rearm(self: *Pool) void {
        self.waker.armed.store(false, .seq_cst);
    }

    pub fn open(
        self: *Pool,
        allocator: std.mem.Allocator,
        instance: [16]u8,
        fd: std.posix.fd_t,
        leftover: []const u8,
        use: line_wire.Use,
        now_ms: u64,
        newest: u64,
    ) error{ LinesFull, OutOfMemory, ProtocolError }!void {
        if (!self.admits(use)) return error.LinesFull;
        self.allocator = allocator;
        if (self.slots.len == 0) {
            self.slots = try allocator.alloc(?Slot, self.capacity);
            @memset(self.slots, null);
        }
        const index = for (self.slots, 0..) |slot, position| {
            if (slot == null) break position;
        } else return error.LinesFull;
        if (self.view == null) self.view = try allocator.create(change_ring.Ring.View);
        const created = try allocator.create(line.Line);
        errdefer allocator.destroy(created);
        created.init(self.next_token, newest, now_ms);
        created.begin(instance, now_ms);
        if (leftover.len != 0) {
            const room = created.inputRoom();
            std.debug.assert(leftover.len <= room.len);
            @memcpy(room[0..leftover.len], leftover);
            try created.received(leftover.len);
        }
        if (self.open_lines) |lines| lines.opened(index, self.next_token);
        self.next_token += 1;
        self.slots[index] = .{ .line = created, .fd = fd };
        self.count += 1;
        self.syncOpen();
    }

    /// A background line leaves the last capacity / 4 free slots to interactive clients.
    fn admits(self: *const Pool, use: line_wire.Use) bool {
        const reserve: usize = switch (use) {
            .interactive => 0,
            .background => self.capacity / 4,
        };
        return self.count + reserve < self.capacity;
    }

    /// True once after lines closed since the last call, so the owner wakes the sweep of their claims.
    pub fn takeCloses(self: *Pool) bool {
        const lines = self.open_lines orelse return false;
        const closes = lines.closeCount();
        defer self.closes_seen = closes;
        return closes != self.closes_seen;
    }

    pub fn capture(self: *Pool, ring: *const change_ring.Ring) void {
        self.captures += 1;
        self.view.?.capture(ring);
    }

    pub fn onWake(self: *Pool, settled: u64) void {
        const view = self.view orelse return;
        for (self.slots) |maybe| {
            const slot = maybe orelse continue;
            slot.line.catchUp(view, settled);
        }
    }

    pub fn failAll(self: *Pool, why: line_wire.Failure, now_ms: u64) void {
        for (self.slots) |maybe| {
            const slot = maybe orelse continue;
            slot.line.fail(why, now_ms);
        }
    }

    pub fn appendPolls(self: *Pool, allocator: std.mem.Allocator, polls: *std.ArrayList(std.c.pollfd), now_ms: u64) !void {
        for (self.slots) |maybe| {
            const slot = maybe orelse continue;
            slot.line.pump(now_ms);
            var events: i16 = 0;
            if (!slot.line.closing) events |= std.posix.POLL.IN;
            if (slot.line.wantsWrite()) events |= std.posix.POLL.OUT;
            try polls.append(allocator, .{ .fd = slot.fd, .events = events, .revents = 0 });
        }
    }

    pub fn service(self: *Pool, polls: []const std.c.pollfd, now_ms: u64) void {
        var index: usize = 0;
        for (self.slots) |*maybe| {
            const slot = maybe.* orelse continue;
            const events = polls[index].revents;
            index += 1;
            if (events & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                self.close(maybe);
                continue;
            }
            if (events & (std.posix.POLL.IN | std.posix.POLL.HUP) != 0 and !slot.line.closing) {
                if (!readApp(slot)) {
                    self.close(maybe);
                    continue;
                }
            }
            slot.line.pump(now_ms);
            if (!writePending(slot)) {
                self.close(maybe);
                continue;
            }
            if (slot.line.drained() or slot.line.expired(now_ms)) self.close(maybe);
        }
    }

    pub fn reap(self: *Pool, now_ms: u64) void {
        for (self.slots) |*maybe| {
            const slot = maybe.* orelse continue;
            if (slot.line.drained() or slot.line.expired(now_ms)) self.close(maybe);
        }
    }

    pub fn deadline(self: *const Pool) ?u64 {
        var earliest: ?u64 = null;
        for (self.slots) |maybe| {
            const slot = maybe orelse continue;
            const at = slot.line.deadline() orelse continue;
            earliest = if (earliest) |current| @min(current, at) else at;
        }
        return earliest;
    }

    pub fn closeAll(self: *Pool) void {
        for (self.slots) |*maybe| {
            if (maybe.* != null) self.close(maybe);
        }
    }

    pub fn deinit(self: *Pool) void {
        self.closeAll();
        if (self.slots.len != 0) self.allocator.?.free(self.slots);
        self.slots = &.{};
        if (self.view) |view| self.allocator.?.destroy(view);
        self.view = null;
    }

    fn close(self: *Pool, maybe: *?Slot) void {
        const slot = maybe.* orelse return;
        if (self.open_lines) |lines| {
            lines.closed((@intFromPtr(maybe) - @intFromPtr(self.slots.ptr)) / @sizeOf(?Slot));
        }
        _ = std.c.close(slot.fd);
        self.allocator.?.destroy(slot.line);
        maybe.* = null;
        self.count -= 1;
        self.syncOpen();
    }

    fn syncOpen(self: *Pool) void {
        self.waker.open.store(self.count != 0, .seq_cst);
    }
};

fn readApp(slot: Pool.Slot) bool {
    const room = slot.line.inputRoom();
    if (room.len == 0) return false;
    const result = std.c.read(slot.fd, room.ptr, room.len);
    if (result == 0) return false;
    if (result < 0) return switch (std.posix.errno(result)) {
        .AGAIN, .INTR => true,
        else => false,
    };
    slot.line.received(@intCast(result)) catch return false;
    return true;
}

fn writePending(slot: Pool.Slot) bool {
    const pending = slot.line.pending();
    if (pending.len == 0) return true;
    const result = std.c.send(slot.fd, pending.ptr, pending.len, socket_flags);
    if (result < 0) return switch (std.posix.errno(result)) {
        .AGAIN, .INTR => true,
        else => false,
    };
    slot.line.consumed(@intCast(result));
    return true;
}

fn socketPair() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    for (fds) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL);
        const nonblocking: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
        if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblocking) < 0) return error.SocketFlagsFailed;
    }
    return fds;
}

fn step(pool: *Pool, polls: *std.ArrayList(std.c.pollfd), now_ms: u64) !void {
    polls.clearRetainingCapacity();
    try pool.appendPolls(std.testing.allocator, polls, now_ms);
    const count = std.c.poll(polls.items.ptr, @intCast(polls.items.len), 0);
    try std.testing.expect(count >= 0);
    pool.service(polls.items, now_ms);
    pool.reap(now_ms);
}

fn readAvailable(fd: std.posix.fd_t, out: []u8) usize {
    var used: usize = 0;
    while (used < out.len) {
        const count = std.c.read(fd, out[used..].ptr, out.len - used);
        if (count <= 0) break;
        used += @intCast(count);
    }
    return used;
}

fn sendFrame(fd: std.posix.fd_t, body: []const u8) !void {
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, @intCast(body.len), .big);
    try std.testing.expectEqual(@as(isize, 4), std.c.write(fd, &prefix, 4));
    try std.testing.expectEqual(@as(isize, @intCast(body.len)), std.c.write(fd, body.ptr, body.len));
}

fn wakeBytes(fd: std.posix.fd_t) usize {
    var bytes: [16]u8 = undefined;
    return readAvailable(fd, &bytes);
}

fn expectOneFrame(fd: std.posix.fd_t, payload: []const u8) !void {
    var bytes: [256]u8 = undefined;
    const count = readAvailable(fd, &bytes);
    try std.testing.expectEqual(@as(usize, 4 + payload.len), count);
    try std.testing.expectEqualStrings(payload, bytes[4..count]);
}

const test_capacity = 16;

fn openLine(pool: *Pool, ring: *const change_ring.Ring, fd: std.posix.fd_t, leftover: []const u8, now_ms: u64) !void {
    try pool.open(std.testing.allocator, @splat(0xab), fd, leftover, .interactive, now_ms, ring.newest);
}

fn record(ring: *change_ring.Ring, generation: u64, session: []const u8) void {
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = session[0..6].*, .workspace = 1 });
    ring.record(generation, &touched);
}

fn wakeIntake(pool: *Pool, ring: *const change_ring.Ring) void {
    pool.rearm();
    pool.capture(ring);
    pool.onWake(ring.newest);
}

test "an upgrade answers 101 and hello, and a watched change nudges only that line once" {
    const allocator = std.testing.allocator;
    const wake = try socketPair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    var pool: Pool = .{};
    pool.attach(wake[1], test_capacity, null);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);

    const pair = try socketPair();
    defer _ = std.c.close(pair[1]);
    try openLine(&pool, &ring, pair[0], "", 0);
    try step(&pool, &polls, 0);
    var reply: [512]u8 = undefined;
    const reply_length = readAvailable(pair[1], &reply);
    try std.testing.expect(std.mem.startsWith(u8, reply[0..reply_length], "HTTP/1.1 101 Switching Protocols"));

    pool.waker.notify();
    pool.waker.notify();
    try std.testing.expectEqual(@as(usize, 1), wakeBytes(wake[0]));
    pool.rearm();

    try sendFrame(pair[1], "{\"type\":\"watch\",\"sessions\":[\"k7m2qx\"]}");
    try step(&pool, &polls, 0);
    try expectOneFrame(pair[1], "{\"type\":\"changed\",\"session\":\"k7m2qx\"}");

    record(&ring, 1, "a00000");
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    try std.testing.expectEqual(@as(usize, 0), readAvailable(pair[1], &reply));

    record(&ring, 2, "k7m2qx");
    record(&ring, 3, "k7m2qx");
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    try expectOneFrame(pair[1], "{\"type\":\"changed\",\"session\":\"k7m2qx\"}");
    try std.testing.expectEqual(@as(usize, 1), pool.count);
}

test "the pool refuses a line past its capacity and leaves the open lines alone, and names only open lines' tokens" {
    const allocator = std.testing.allocator;
    var open_lines: OpenLines = try .init(allocator, test_capacity);
    defer open_lines.deinit(allocator);
    var pool: Pool = .{};
    pool.attach(-1, test_capacity, &open_lines);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var pairs: [test_capacity + 1][2]std.posix.fd_t = undefined;
    for (&pairs) |*pair| pair.* = try socketPair();
    defer for (pairs) |pair| {
        _ = std.c.close(pair[1]);
    };
    for (pairs[0..test_capacity], 0..) |pair, index| {
        try openLine(&pool, &ring, pair[0], "", @intCast(index));
    }
    try std.testing.expectEqual(@as(usize, test_capacity), pool.count);
    try std.testing.expectError(error.LinesFull, pool.open(allocator, @splat(0), pairs[test_capacity][0], "", .interactive, 0, 0));
    try std.testing.expectEqual(@as(usize, test_capacity), pool.count);
    _ = std.c.close(pairs[test_capacity][0]);
    for (1..test_capacity + 1) |token| try std.testing.expect(open_lines.contains(token));
    try std.testing.expect(!open_lines.contains(0) and !open_lines.contains(test_capacity + 1));
    pool.closeAll();
    for (1..test_capacity + 1) |token| try std.testing.expect(!open_lines.contains(token));
}

test "admission over every capacity and occupancy: interactive takes any free slot, background leaves a quarter" {
    // Most background lines each capacity admits, stated by hand rather than by the rule.
    const most_background = [_][2]usize{ .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 }, .{ 4, 3 }, .{ 5, 4 }, .{ 6, 5 }, .{ 7, 6 }, .{ 8, 6 }, .{ 9, 7 }, .{ 12, 9 }, .{ 13, 10 }, .{ 32, 24 }, .{ 4096, 3072 } };
    for (most_background) |row| {
        var pool: Pool = .{ .capacity = row[0] };
        for (0..row[0] + 1) |count| {
            pool.count = count;
            try std.testing.expectEqual(count < row[0], pool.admits(.interactive));
            try std.testing.expectEqual(count < row[1], pool.admits(.background));
        }
    }
    // Across every capacity, background never admits where interactive would not, and a pool
    // filled by background lines alone leaves capacity / 4 slots free.
    for (1..257) |capacity| {
        var pool: Pool = .{ .capacity = capacity };
        var filled: usize = 0;
        for (0..capacity + 1) |count| {
            pool.count = count;
            if (pool.admits(.background)) {
                try std.testing.expect(pool.admits(.interactive));
                filled = count + 1;
            }
        }
        try std.testing.expectEqual(capacity / 4, capacity - filled);
    }
}

test "a released slot is admitted again under the same reserve, in any arrival order" {
    const allocator = std.testing.allocator;
    var pool: Pool = .{};
    pool.attach(-1, 5, null);
    defer pool.deinit();
    var pairs: [8][2]std.posix.fd_t = undefined;
    for (&pairs) |*pair| pair.* = try socketPair();
    defer for (pairs) |pair| {
        _ = std.c.close(pair[1]);
    };
    // Interactive first, then background: background stops one short of full.
    try pool.open(allocator, @splat(1), pairs[0][0], "", .interactive, 0, 0);
    try pool.open(allocator, @splat(2), pairs[1][0], "", .background, 0, 0);
    try pool.open(allocator, @splat(3), pairs[2][0], "", .background, 0, 0);
    try pool.open(allocator, @splat(4), pairs[3][0], "", .background, 0, 0);
    try std.testing.expectError(error.LinesFull, pool.open(allocator, @splat(0), pairs[7][0], "", .background, 0, 0));
    try pool.open(allocator, @splat(5), pairs[4][0], "", .interactive, 0, 0);
    try std.testing.expectError(error.LinesFull, pool.open(allocator, @splat(0), pairs[7][0], "", .interactive, 0, 0));
    // One release leaves only the reserved slot: background stays out, interactive gets it.
    pool.close(&pool.slots[1]);
    try std.testing.expectError(error.LinesFull, pool.open(allocator, @splat(0), pairs[7][0], "", .background, 0, 0));
    try pool.open(allocator, @splat(6), pairs[5][0], "", .interactive, 0, 0);
    // Two releases free a slot beyond the reserve, so background is admitted again.
    pool.close(&pool.slots[2]);
    pool.close(&pool.slots[3]);
    try pool.open(allocator, @splat(7), pairs[6][0], "", .background, 0, 0);
    try std.testing.expectEqual(@as(usize, 4), pool.count);
    try std.testing.expectError(error.LinesFull, pool.open(allocator, @splat(0), pairs[7][0], "", .background, 0, 0));
    _ = std.c.close(pairs[7][0]);
}

test "a ring that no longer covers a line owes it resync" {
    const allocator = std.testing.allocator;
    const wake = try socketPair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    var pool: Pool = .{};
    pool.attach(wake[1], test_capacity, null);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);
    const pair = try socketPair();
    defer _ = std.c.close(pair[1]);
    try openLine(&pool, &ring, pair[0], "", 0);
    try sendFrame(pair[1], "{\"type\":\"watch\",\"sessions\":\"all\"}");
    try step(&pool, &polls, 0);
    var sink: [256]u8 = undefined;
    _ = readAvailable(pair[1], &sink);
    var generation: u64 = 1;
    while (generation <= change_ring.capacity + 1) : (generation += 1) record(&ring, generation, "k7m2qx");
    wakeIntake(&pool, &ring);
    try step(&pool, &polls, 0);
    try expectOneFrame(pair[1], "{\"type\":\"resync\"}");
}

test "a fence and a drain each send one failed frame, then close the line" {
    const allocator = std.testing.allocator;
    var pool: Pool = .{};
    pool.attach(-1, test_capacity, null);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);
    for ([_]line_wire.Failure{ .store_failed, .host_stopping }) |why| {
        const pair = try socketPair();
        defer _ = std.c.close(pair[1]);
        try openLine(&pool, &ring, pair[0], "", 0);
        try step(&pool, &polls, 0);
        var sink: [256]u8 = undefined;
        _ = readAvailable(pair[1], &sink);
        pool.failAll(why, 0);
        try step(&pool, &polls, 0);
        var expected: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&expected, "{{\"type\":\"failed\",\"code\":\"{s}\"}}", .{why.code()});
        try expectOneFrame(pair[1], text);
        try std.testing.expectEqual(@as(usize, 0), pool.count);
        try std.testing.expectEqual(@as(usize, 0), readAvailable(pair[1], &sink));
    }
}

test "an idle line pings at twenty seconds of fake time, and a zero length frame closes it" {
    const allocator = std.testing.allocator;
    var pool: Pool = .{};
    pool.attach(-1, test_capacity, null);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    var polls: std.ArrayList(std.c.pollfd) = .empty;
    defer polls.deinit(allocator);
    const pair = try socketPair();
    defer _ = std.c.close(pair[1]);
    try openLine(&pool, &ring, pair[0], "", 1000);
    try step(&pool, &polls, 1000);
    var sink: [256]u8 = undefined;
    _ = readAvailable(pair[1], &sink);
    try step(&pool, &polls, 1000 + line.ping_interval_ms - 1);
    try std.testing.expectEqual(@as(usize, 0), readAvailable(pair[1], &sink));
    try step(&pool, &polls, 1000 + line.ping_interval_ms);
    try expectOneFrame(pair[1], "{\"type\":\"ping\"}");
    try std.testing.expectEqual(@as(?u64, 1000 + 2 * line.ping_interval_ms), pool.deadline());
    try std.testing.expectEqual(@as(isize, 4), std.c.write(pair[1], &[4]u8{ 0, 0, 0, 0 }, 4));
    try step(&pool, &polls, 1000 + line.ping_interval_ms);
    try std.testing.expectEqual(@as(usize, 0), pool.count);
}

test "a commit slot holds the pool's waker only between subscribe and unsubscribe" {
    const wake = try socketPair();
    defer for (wake) |fd| {
        _ = std.c.close(fd);
    };
    const pair = try socketPair();
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    var pool: Pool = .{};
    pool.attach(wake[1], test_capacity, null);
    defer pool.deinit();
    var ring: change_ring.Ring = .{};
    try openLine(&pool, &ring, pair[0], "", 0);
    var slot: std.atomic.Value(?*const store.CommitSubscriber) = .init(null);

    pool.subscribe(&slot);
    const subscriber = slot.load(.acquire) orelse return error.NotSubscribed;
    subscriber.notify(subscriber.context);
    try std.testing.expectEqual(@as(usize, 1), wakeBytes(wake[0]));

    Pool.unsubscribe(&slot);
    try std.testing.expect(slot.load(.acquire) == null);
}
