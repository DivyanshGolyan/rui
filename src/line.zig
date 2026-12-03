const std = @import("std");
const session_id = @import("session_id.zig");
const line_wire = @import("line_wire.zig");
const change_ring = @import("change_ring.zig");

const Id = line_wire.Id;
const max_watched = line_wire.max_watched;
const DirtySet = std.bit_set.StaticBitSet(max_watched);

pub const ping_interval_ms = 20_000;
pub const close_grace_ms = 1_000;
pub const out_bytes = 8 * 1024;

const reserve_bytes = 256;
const max_dirty_any = 32;

pub const switching_protocols = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: " ++ line_wire.upgrade_token ++ "\r\nConnection: Upgrade\r\n\r\n";

pub const Line = struct {
    token: u64 = 0,
    watch_all: bool = false,
    watched_len: u16 = 0,
    watched: [max_watched]Id = undefined,
    dirty: DirtySet = std.mem.zeroes(DirtySet),
    dirty_any: [max_dirty_any]Id = undefined,
    dirty_any_len: u8 = 0,
    resync_owed: bool = false,
    seen: u64 = 0,
    last_frame_ms: u64 = 0,
    failure_owed: ?line_wire.Failure = null,
    closing: bool = false,
    close_by_ms: u64 = 0,
    out_start: u16 = 0,
    out_end: u16 = 0,
    out: [out_bytes]u8 = undefined,
    in_len: u16 = 0,
    in: [line_wire.max_frame_bytes + line_wire.prefix_bytes]u8 = undefined,

    pub fn init(self: *Line, token: u64, seen: u64, now_ms: u64) void {
        self.token = token;
        self.watch_all = false;
        self.watched_len = 0;
        self.dirty.unsetAll();
        self.dirty_any_len = 0;
        self.resync_owed = false;
        self.seen = seen;
        self.last_frame_ms = now_ms;
        self.failure_owed = null;
        self.closing = false;
        self.close_by_ms = 0;
        self.out_start = 0;
        self.out_end = 0;
        self.in_len = 0;
    }

    pub fn begin(self: *Line, instance: [16]u8, now_ms: u64) void {
        std.debug.assert(self.out_start == 0 and self.out_end == 0);
        @memcpy(self.out[0..switching_protocols.len], switching_protocols);
        self.out_end = switching_protocols.len;
        var payload: [line_wire.max_payload_bytes]u8 = undefined;
        self.frame(line_wire.formatServer(.{ .hello = .{ .line = self.token, .instance = instance } }, &payload));
        self.last_frame_ms = now_ms;
    }

    pub fn inputRoom(self: *Line) []u8 {
        return self.in[self.in_len..];
    }

    pub fn received(self: *Line, count: usize) error{ProtocolError}!void {
        std.debug.assert(count <= self.in.len - self.in_len);
        self.in_len += @intCast(count);
        var start: usize = 0;
        while (try line_wire.nextFrame(self.in[start..self.in_len])) |next| {
            try self.apply(next.payload);
            start += next.consumed;
        }
        const rest = self.in_len - start;
        std.mem.copyForwards(u8, self.in[0..rest], self.in[start..self.in_len]);
        self.in_len = @intCast(rest);
    }

    pub fn absorb(self: *Line, session: Id) void {
        if (self.closing or self.resync_owed) return;
        if (self.watch_all) {
            for (self.dirty_any[0..self.dirty_any_len]) |known| if (std.mem.eql(u8, &known, &session)) return;
            if (self.dirty_any_len == max_dirty_any) {
                self.resync_owed = true;
                self.dirty_any_len = 0;
                return;
            }
            self.dirty_any[self.dirty_any_len] = session;
            self.dirty_any_len += 1;
            return;
        }
        const index = self.indexOf(session) orelse return;
        self.dirty.set(index);
    }

    fn wrap(self: *Line, newest: u64) void {
        self.seen = newest;
        self.resync_owed = true;
        self.dirty.unsetAll();
        self.dirty_any_len = 0;
    }

    fn advance(self: *Line, newest: u64) void {
        self.seen = newest;
    }

    /// Bring the line up to the newest settled generation. A cursor the ring forgot owes a resync.
    pub fn catchUp(self: *Line, view: *const change_ring.Ring.View, settled: u64) void {
        const newest = @min(view.newest, settled);
        if (self.seen >= newest) return;
        if (!view.covers(self.seen)) {
            self.wrap(newest);
            return;
        }
        var walk = view.newer(self.seen);
        while (walk.next()) |entry| {
            if (entry.generation <= newest) self.absorb(entry.session);
        }
        self.advance(newest);
    }

    pub fn pump(self: *Line, now_ms: u64) void {
        var payload: [line_wire.max_payload_bytes]u8 = undefined;
        if (self.failure_owed) |why| {
            if (!self.frameIfRoom(line_wire.formatServer(.{ .failed = why }, &payload), 0, now_ms)) return;
            self.failure_owed = null;
            return;
        }
        if (self.closing) return;
        if (self.resync_owed) {
            if (!self.frameIfRoom(line_wire.formatServer(.resync, &payload), reserve_bytes, now_ms)) return;
            self.resync_owed = false;
        }
        while (self.firstDirty()) |session| {
            if (!self.frameIfRoom(line_wire.formatServer(.{ .changed = session }, &payload), reserve_bytes, now_ms)) break;
            self.dropFirstDirty();
        }
        if (self.out_start == self.out_end and now_ms -| self.last_frame_ms >= ping_interval_ms) {
            _ = self.frameIfRoom(line_wire.formatServer(.ping, &payload), reserve_bytes, now_ms);
        }
    }

    pub fn fail(self: *Line, why: line_wire.Failure, now_ms: u64) void {
        if (self.closing) return;
        self.closing = true;
        self.failure_owed = why;
        self.close_by_ms = now_ms + close_grace_ms;
        self.resync_owed = false;
        self.dirty.unsetAll();
        self.dirty_any_len = 0;
    }

    pub fn pending(self: *const Line) []const u8 {
        return self.out[self.out_start..self.out_end];
    }

    pub fn consumed(self: *Line, count: usize) void {
        std.debug.assert(count <= self.out_end - self.out_start);
        self.out_start += @intCast(count);
        if (self.out_start == self.out_end) {
            self.out_start = 0;
            self.out_end = 0;
        }
    }

    pub fn drained(self: *const Line) bool {
        return self.closing and self.failure_owed == null and self.out_start == self.out_end;
    }

    pub fn expired(self: *const Line, now_ms: u64) bool {
        return self.closing and now_ms >= self.close_by_ms;
    }

    pub fn wantsWrite(self: *const Line) bool {
        return self.out_start != self.out_end or self.failure_owed != null or
            (!self.closing and (self.resync_owed or self.firstDirtyPeek()));
    }

    pub fn deadline(self: *const Line) ?u64 {
        if (self.closing) return self.close_by_ms;
        if (self.out_start != self.out_end) return null;
        return self.last_frame_ms + ping_interval_ms;
    }

    fn roomFor(self: *Line, bytes: usize, reserve: usize) bool {
        if (@as(usize, self.out_end) + bytes + reserve <= out_bytes) return true;
        self.compact();
        return @as(usize, self.out_end) + bytes + reserve <= out_bytes;
    }

    fn frameIfRoom(self: *Line, payload: []const u8, reserve: usize, now_ms: u64) bool {
        if (!self.roomFor(line_wire.prefix_bytes + payload.len, reserve)) return false;
        self.frame(payload);
        self.last_frame_ms = now_ms;
        return true;
    }

    fn compact(self: *Line) void {
        if (self.out_start == 0) return;
        const pending_bytes = self.out_end - self.out_start;
        std.mem.copyForwards(u8, self.out[0..pending_bytes], self.out[self.out_start..self.out_end]);
        self.out_start = 0;
        self.out_end = @intCast(pending_bytes);
    }

    fn frame(self: *Line, payload: []const u8) void {
        self.out_end += @intCast(line_wire.writeFrame(self.out[self.out_end..], payload));
    }

    fn firstDirty(self: *const Line) ?Id {
        if (self.watch_all) return if (self.dirty_any_len == 0) null else self.dirty_any[0];
        const index = self.dirty.findFirstSet() orelse return null;
        return self.watched[index];
    }

    fn firstDirtyPeek(self: *const Line) bool {
        return if (self.watch_all) self.dirty_any_len != 0 else self.dirty.count() != 0;
    }

    fn dropFirstDirty(self: *Line) void {
        if (self.watch_all) {
            std.mem.copyForwards(Id, self.dirty_any[0 .. self.dirty_any_len - 1], self.dirty_any[1..self.dirty_any_len]);
            self.dirty_any_len -= 1;
        } else self.dirty.unset(self.dirty.findFirstSet().?);
    }

    fn indexOf(self: *const Line, session: Id) ?usize {
        var low: usize = 0;
        var high: usize = self.watched_len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, &self.watched[middle], &session)) {
                .lt => low = middle + 1,
                .gt => high = middle,
                .eq => return middle,
            }
        }
        return null;
    }

    fn apply(self: *Line, payload: []const u8) error{ProtocolError}!void {
        const watch = try line_wire.parseWatch(payload, &self.watched);
        switch (watch) {
            .all => {
                self.watch_all = true;
                self.watched_len = 0;
                self.dirty.unsetAll();
                self.dirty_any_len = 0;
                self.resync_owed = true;
            },
            .sessions => |count| {
                std.mem.sort(Id, self.watched[0..count], {}, lessThan);
                var kept: usize = 0;
                for (0..count) |index| {
                    if (kept != 0 and std.mem.eql(u8, &self.watched[kept - 1], &self.watched[index])) continue;
                    self.watched[kept] = self.watched[index];
                    kept += 1;
                }
                self.watch_all = false;
                self.watched_len = @intCast(kept);
                self.dirty.unsetAll();
                self.dirty_any_len = 0;
                for (0..kept) |index| self.dirty.set(index);
            },
        }
    }

    fn lessThan(_: void, a: Id, b: Id) bool {
        return std.mem.order(u8, &a, &b) == .lt;
    }
};

fn watchSessions(line: *Line, sessions: []const []const u8, now_ms: u64) !void {
    var ids: [max_watched]Id = undefined;
    for (sessions, 0..) |session, index| ids[index] = session[0..session_id.bytes].*;
    var text: [line_wire.max_frame_bytes]u8 = undefined;
    const body = line_wire.formatWatch(.{ .sessions = sessions.len }, ids[0..sessions.len], &text);
    try pushFrame(line, body, now_ms);
}

fn pushFrame(line: *Line, body: []const u8, now_ms: u64) !void {
    const room = line.inputRoom();
    try std.testing.expect(room.len >= line_wire.prefix_bytes + body.len);
    try line.received(line_wire.writeFrame(room, body));
    _ = now_ms;
}

fn expectFrames(line: *Line, expected: []const []const u8) !void {
    const bytes = line.pending();
    var index: usize = 0;
    var position: usize = 0;
    while (try line_wire.nextFrame(bytes[position..])) |frame| : (index += 1) {
        try std.testing.expect(index < expected.len);
        try std.testing.expectEqualStrings(expected[index], frame.payload);
        position += frame.consumed;
    }
    try std.testing.expectEqual(bytes.len, position);
    try std.testing.expectEqual(expected.len, index);
    line.consumed(bytes.len);
}
fn skipUpgrade(line: *Line) void {
    line.consumed(switching_protocols.len);
}

test "a line's hello names its token and instance, after the upgrade reply" {
    var line: Line = undefined;
    line.init(7, 0, 1000);
    line.begin(@splat(0xab), 1000);
    try std.testing.expectEqualStrings(switching_protocols, line.pending()[0..switching_protocols.len]);
    const hello = line.pending()[switching_protocols.len..];
    try std.testing.expectEqualStrings("{\"type\":\"hello\",\"line\":7,\"instance\":\"abababababababababababababababab\"}", hello[4..]);
    try std.testing.expectEqual(@as(u32, @intCast(hello.len - 4)), std.mem.readInt(u32, hello[0..4], .big));
}

test "a commit nudges a line only for a Session it watches" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    skipUpgrade(&line);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{"k7m2qx"}, 0);
    line.pump(0);
    line.consumed(line.pending().len);
    line.absorb("a00000".*);
    line.pump(0);
    try std.testing.expectEqual(@as(usize, 0), line.pending().len);
    line.absorb("k7m2qx".*);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"k7m2qx\"}"});
}

test "repeated commits to one watched Session coalesce into one changed frame" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{ "k7m2qx", "a00000" }, 0);
    line.pump(0);
    line.consumed(line.pending().len);
    for (0..1000) |_| {
        line.absorb("k7m2qx".*);
        line.absorb("k7m2qx".*);
    }
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"k7m2qx\"}"});
}

test "a watch catches each watched Session up once, and watch all owes a resync" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{ "zzzzzz", "a00000" }, 0);
    line.pump(0);
    try expectFrames(&line, &.{ "{\"type\":\"changed\",\"session\":\"a00000\"}", "{\"type\":\"changed\",\"session\":\"zzzzzz\"}" });
    try pushFrame(&line, "{\"type\":\"watch\",\"sessions\":\"all\"}", 0);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"resync\"}"});
}

test "a ring wrap owes resync and drops the dirty state it supersedes" {
    var line: Line = undefined;
    line.init(1, 4, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{"k7m2qx"}, 0);
    line.pump(0);
    line.consumed(line.pending().len);
    line.absorb("k7m2qx".*);
    line.wrap(90);
    try std.testing.expectEqual(@as(u64, 90), line.seen);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"resync\"}"});
    line.absorb("k7m2qx".*);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"k7m2qx\"}"});
}

test "a catch-up emits only settled Session changes and resyncs when settled history is unavailable" {
    var ring: change_ring.Ring = .{};
    var touched: change_ring.Touched = .{};
    touched.add(.{ .session = "k7m2qx".*, .workspace = 1 });
    ring.record(2, &touched);
    touched = .{};
    touched.add(.{ .session = "a00000".*, .workspace = 1 });
    ring.record(3, &touched);
    const view = try std.testing.allocator.create(change_ring.Ring.View);
    defer std.testing.allocator.destroy(view);
    view.capture(&ring);
    var line: Line = undefined;
    line.init(1, 1, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{ "a00000", "k7m2qx" }, 0);
    line.pump(0);
    line.consumed(line.pending().len);
    line.catchUp(view, 2);
    try std.testing.expectEqual(@as(u64, 2), line.seen);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"k7m2qx\"}"});
    line.catchUp(view, 3);
    try std.testing.expectEqual(@as(u64, 3), line.seen);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"a00000\"}"});

    ring.forget(9);
    view.capture(&ring);
    line.catchUp(view, 3);
    line.pump(0);
    try expectFrames(&line, &.{});
    line.catchUp(view, 9);
    try std.testing.expectEqual(@as(u64, 9), line.seen);
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"resync\"}"});
}

test "watch all overflow past its dirty list becomes one resync" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try pushFrame(&line, "{\"type\":\"watch\",\"sessions\":\"all\"}", 0);
    line.pump(0);
    line.consumed(line.pending().len);
    var id_bytes: [6]u8 = "000000".*;
    for (0..max_dirty_any + 1) |index| {
        id_bytes[0] = session_id.alphabet[index % session_id.alphabet.len];
        id_bytes[1] = session_id.alphabet[index / session_id.alphabet.len];
        line.absorb(id_bytes);
    }
    line.pump(0);
    try expectFrames(&line, &.{"{\"type\":\"resync\"}"});
}

test "a ping follows twenty idle seconds and never queues behind pending frames" {
    var line: Line = undefined;
    line.init(1, 0, 1000);
    line.begin(@splat(0), 1000);
    line.consumed(line.pending().len);
    line.pump(1000 + ping_interval_ms - 1);
    try std.testing.expectEqual(@as(usize, 0), line.pending().len);
    try std.testing.expectEqual(@as(?u64, 1000 + ping_interval_ms), line.deadline());
    line.pump(1000 + ping_interval_ms);
    try expectFrames(&line, &.{"{\"type\":\"ping\"}"});
    try std.testing.expectEqual(@as(?u64, 1000 + 2 * ping_interval_ms), line.deadline());
    try watchSessions(&line, &.{"k7m2qx"}, 0);
    line.absorb("k7m2qx".*);
    line.pump(1000 + 2 * ping_interval_ms);
    try expectFrames(&line, &.{"{\"type\":\"changed\",\"session\":\"k7m2qx\"}"});
}

test "a failure owes failed even with a full output, then the line only waits to close" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    try watchSessions(&line, &.{"k7m2qx"}, 0);
    line.pump(0);
    line.consumed(line.pending().len);
    for (0..10_000) |_| line.absorb("k7m2qx".*);
    line.pump(0);
    while (line.pending().len > 0) line.consumed(line.pending().len);
    line.absorb("k7m2qx".*);
    line.fail(.host_stopping, 500);
    try std.testing.expect(!line.wantsWrite() or line.failure_owed != null);
    line.pump(500);
    try expectFrames(&line, &.{"{\"type\":\"failed\",\"code\":\"host_stopping\"}"});
    try std.testing.expect(line.drained());
    try std.testing.expectEqual(@as(?u64, 500 + close_grace_ms), line.deadline());
    try std.testing.expect(!line.expired(500 + close_grace_ms - 1) and line.expired(500 + close_grace_ms));
    line.absorb("k7m2qx".*);
    line.pump(600);
    try std.testing.expectEqual(@as(usize, 0), line.pending().len);
}

test "a slow reader holds bounded output and dirty state however many commits arrive" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    line.consumed(line.pending().len);
    var names: [max_watched][6]u8 = undefined;
    for (&names, 0..) |*name, index| {
        name.* = "000000".*;
        name[0] = session_id.alphabet[index % session_id.alphabet.len];
        name[1] = session_id.alphabet[(index / session_id.alphabet.len) % session_id.alphabet.len];
        name[2] = session_id.alphabet[index / (session_id.alphabet.len * session_id.alphabet.len)];
    }
    var sessions: [max_watched][]const u8 = undefined;
    for (&sessions, &names) |*session, *name| session.* = name[0..];
    try watchSessions(&line, &sessions, 0);
    for (0..200_000) |round| {
        const index = round % max_watched;
        line.absorb(names[index]);
        line.pump(0);
        try std.testing.expect(line.out_end <= out_bytes);
        try std.testing.expect(line.dirty.count() <= max_watched);
    }
    try std.testing.expect(line.dirty.count() <= max_watched);
}

test "frames split across reads reassemble, and a bad length closes the line" {
    var line: Line = undefined;
    line.init(1, 0, 0);
    line.begin(@splat(0), 0);
    const body = "{\"type\":\"watch\",\"sessions\":[\"k7m2qx\"]}";
    var frame_bytes: [4 + body.len]u8 = undefined;
    std.mem.writeInt(u32, frame_bytes[0..4], body.len, .big);
    @memcpy(frame_bytes[4..], body);
    for (frame_bytes, 0..) |byte, index| {
        line.inputRoom()[0] = byte;
        try line.received(1);
        if (index + 1 < frame_bytes.len) try std.testing.expect(line.dirty.count() == 0);
    }
    line.absorb("k7m2qx".*);
    try std.testing.expectEqual(@as(usize, 1), line.dirty.count());
    var zero: [4]u8 = .{ 0, 0, 0, 0 };
    @memcpy(line.inputRoom()[0..4], &zero);
    try std.testing.expectError(error.ProtocolError, line.received(4));
    zero = .{ 0xff, 0xff, 0xff, 0xff };
    line.in_len = 0;
    @memcpy(line.inputRoom()[0..4], &zero);
    try std.testing.expectError(error.ProtocolError, line.received(4));
}
