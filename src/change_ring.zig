const std = @import("std");

pub const capacity = 4096;
pub const id_bytes = 6;
pub const Id = [id_bytes]u8;

pub fn TouchedOf(comptime max_entries: usize) type {
    return struct {
        const Self = @This();
        pub const max: comptime_int = max_entries;

        entries: [max]Entry = undefined,
        count: std.math.IntFittingRange(0, max) = 0,
        messaged: std.bit_set.StaticBitSet(max) = .empty,
        controlled: std.bit_set.StaticBitSet(max) = .empty,
        controlled_all: bool = false,
        everything: bool = false,

        pub fn touch(self: *Self, id: []const u8, workspace: u64) void {
            if (self.needsEntry(id)) self.add(.{ .session = id[0..id_bytes].*, .workspace = workspace });
        }

        fn needsEntry(self: *Self, id: []const u8) bool {
            if (self.everything or self.contains(id)) return false;
            if (id.len != id_bytes or self.count == max) {
                self.everything = true;
                return false;
            }
            return true;
        }

        pub fn add(self: *Self, entry: Entry) void {
            std.debug.assert(self.count < max and !self.contains(&entry.session));
            self.entries[self.count] = entry;
            self.count += 1;
        }

        pub fn listed(self: *const Self) []const Entry {
            return self.entries[0..self.count];
        }

        pub fn same(self: *const Self, other: *const Self) bool {
            if (self.everything != other.everything or self.count != other.count or !self.messaged.eql(other.messaged)) return false;
            if (self.controlled_all != other.controlled_all or !self.controlled.eql(other.controlled)) return false;
            for (self.listed(), other.listed()) |a, b| if (!std.meta.eql(a, b)) return false;
            return true;
        }

        pub fn merge(dst: *Self, src: anytype) void {
            if (src.everything) {
                dst.* = .{ .everything = true, .controlled_all = dst.controlled_all or src.controlled_all };
                return;
            }
            if (src.controlled_all) dst.mark(null, .{ .controlled = true });
            for (src.entries[0..src.count], 0..) |entry, from| {
                if (dst.indexOf(&entry.session)) |to| {
                    dst.entries[to].moved = dst.entries[to].moved or entry.moved;
                    dst.entries[to].actions = entry.actions;
                    if (src.messaged.isSet(from)) dst.messaged.set(to);
                    if (src.controlled.isSet(from)) dst.controlled.set(to);
                } else if (dst.everything) {
                    continue;
                } else if (dst.count < max) {
                    if (src.messaged.isSet(from)) dst.messaged.set(dst.count);
                    if (src.controlled.isSet(from)) dst.controlled.set(dst.count);
                    dst.add(entry);
                } else {
                    dst.* = .{ .everything = true, .controlled_all = true };
                    return;
                }
            }
        }

        fn contains(self: *const Self, id: []const u8) bool {
            for (self.entries[0..self.count]) |*entry| if (std.mem.eql(u8, &entry.session, id)) return true;
            return false;
        }

        fn indexOf(self: *const Self, id: []const u8) ?usize {
            for (self.entries[0..self.count], 0..) |*entry, index| if (std.mem.eql(u8, &entry.session, id)) return index;
            return null;
        }

        pub fn rolledBack(self: *Self) void {
            self.* = .{ .everything = true };
        }

        pub const Marks = struct { actions: ?bool = null, moved: bool = false, messaged: bool = false, controlled: bool = false };

        pub fn mark(self: *Self, id: ?*const Id, marks: Marks) void {
            if (id == null and marks.controlled) self.controlled_all = true;
            for (self.entries[0..self.count], 0..) |*entry, index| {
                if (id) |session| if (!std.mem.eql(u8, &entry.session, session)) continue;
                if (marks.actions) |known| entry.actions = if (known) .some else .none;
                entry.moved = entry.moved or marks.moved;
                if (marks.messaged) self.messaged.set(index);
                if (marks.controlled) self.controlled.set(index);
            }
        }

        pub fn markControl(self: *Self, id: *const Id) void {
            self.mark(if (self.everything or self.contains(id)) id else null, .{ .controlled = true });
        }

        fn mayHave(self: *const Self, id: *const Id, hint: Hint) bool {
            if (self.everything) return true;
            for (self.entries[0..self.count], 0..) |*entry, index| if (std.mem.eql(u8, &entry.session, id)) return switch (hint) {
                .change => true,
                .message => self.messaged.isSet(index),
                .control => self.controlled_all or self.controlled.isSet(index),
            };
            return hint == .control and self.controlled_all;
        }

        pub fn actionsOf(self: *const Self, id: *const Id) Actions {
            for (self.entries[0..self.count]) |*entry| if (std.mem.eql(u8, &entry.session, id)) return entry.actions;
            return .unknown;
        }
    };
}

pub const Touched = TouchedOf(16);

pub const outbox_max = 256;

pub const Outbox = struct {
    dirty: bool = false,
    touched: TouchedOf(outbox_max) = .{},
    marked_at: [outbox_max]u64 = @splat(0),
    app_waits: bool = false,

    pub fn stage(self: *Outbox, t: anytype, at: u64) void {
        self.dirty = true;
        self.touched.merge(t);
        for (t.listed()) |*entry| {
            if (self.touched.indexOf(&entry.session)) |to| self.marked_at[to] = at;
        }
    }

    pub fn mayHave(self: *const Outbox, id: *const Id, hint: Hint, after: u64) bool {
        if (!self.dirty) return false;
        if (self.touched.everything or (hint == .control and self.touched.controlled_all)) return true;
        const index = self.touched.indexOf(id) orelse return false;
        return self.touched.mayHave(id, hint) and self.marked_at[index] > after;
    }

    pub fn addressed(self: *const Outbox, after: u64, named: *Named) void {
        if (!self.dirty) return;
        if (self.touched.everything or self.touched.controlled_all) named.add(null);
        for (self.touched.listed(), self.marked_at[0..self.touched.count], 0..) |*entry, at, index| {
            if (at > after and (self.touched.messaged.isSet(index) or self.touched.controlled.isSet(index))) named.add(&entry.session);
        }
    }

    pub const HomeOf = *const fn (ref: *const Id, count: u8) u8;

    pub fn pending(self: *const Outbox) ?*const TouchedOf(outbox_max) {
        return if (self.dirty) &self.touched else null;
    }

    pub fn noteAppWaits(self: *Outbox) void {
        self.app_waits = true;
    }

    pub fn wakesAppCalls(self: *const Outbox) bool {
        return self.dirty and self.app_waits;
    }

    pub fn stamps(self: *const Outbox, index: u8, count: u8, homeOf: HomeOf, out: *[outbox_max]u64) []const u64 {
        for (self.touched.listed(), out[0..self.touched.count], self.marked_at[0..self.touched.count]) |*entry, *stamp, at| {
            stamp.* = if (homeOf(&entry.session, count) == index) at else std.math.maxInt(u64);
        }
        return out[0..self.touched.count];
    }

    pub fn discard(self: *Outbox) void {
        self.* = .{};
    }
};

pub const Actions = enum { unknown, none, some };

pub const Hint = enum { change, message, control };

pub const Entry = struct { session: Id, workspace: u64, actions: Actions = .unknown, moved: bool = false };

pub const Ring = struct {
    generations: [capacity]u64 = @splat(0),
    sessions: [capacity]Id = undefined,
    workspaces: [capacity]u64 = undefined,
    actions: [capacity]Actions = undefined,
    moved: [capacity]bool = undefined,
    messaged: [capacity]bool = undefined,
    controlled: [capacity]bool = undefined,
    staged: [capacity]u64 = undefined,
    next: usize = 0,
    len: usize = 0,
    forgotten_through: u64 = 0,
    controls_forgotten_through: u64 = 0,
    newest: u64 = 0,

    pub fn record(self: *Ring, generation: u64, touched: anytype, marked_at: ?[]const u64) void {
        self.newest = @max(self.newest, generation);
        if (touched.controlled_all) self.controls_forgotten_through = @max(self.controls_forgotten_through, generation);
        if (touched.everything) return self.forget(generation);
        for (touched.listed(), 0..) |entry, index| self.push(generation, entry, .{
            .messaged = touched.messaged.isSet(index),
            .controlled = touched.controlled.isSet(index),
            .staged = if (marked_at) |stamps| stamps[index] else std.math.maxInt(u64),
        });
    }

    pub const Walk = union(enum) { forgotten, entries: Newer };

    pub const Newer = struct {
        generations: *const [capacity]u64,
        sessions: *const [capacity]Id,
        actions: ?*const [capacity]Actions,
        moved: ?*const [capacity]bool,
        messaged: ?*const [capacity]bool,
        controlled: ?*const [capacity]bool,
        staged: ?*const [capacity]u64,
        after: u64,
        left: usize,
        index: usize,

        pub const Visit = struct { session: Id, generation: u64, actions: Actions, moved: bool, messaged: bool, controlled: bool, staged: u64 };

        pub fn next(self: *Newer) ?Visit {
            if (self.left == 0) return null;
            self.left -= 1;
            self.index = (self.index + capacity - 1) % capacity;
            const generation = self.generations[self.index];
            if (generation <= self.after) {
                self.left = 0;
                return null;
            }
            const actions = if (self.actions) |marks| marks[self.index] else .unknown;
            const moved = if (self.moved) |marks| marks[self.index] else true;
            const messaged = if (self.messaged) |marks| marks[self.index] else true;
            const controlled = if (self.controlled) |marks| marks[self.index] else true;
            const staged = if (self.staged) |marks| marks[self.index] else std.math.maxInt(u64);
            return .{ .session = self.sessions[self.index], .generation = generation, .actions = actions, .moved = moved, .messaged = messaged, .controlled = controlled, .staged = staged };
        }
    };

    pub fn walk(self: *const Ring, after: u64) Walk {
        return walkOf(self, &self.actions, &self.moved, &self.messaged, &self.controlled, &self.staged, after);
    }

    fn walkOf(fields: anytype, actions: ?*const [capacity]Actions, moved: ?*const [capacity]bool, messaged: ?*const [capacity]bool, controlled: ?*const [capacity]bool, staged: ?*const [capacity]u64, after: u64) Walk {
        if (after < fields.forgotten_through) return .forgotten;
        return .{ .entries = .{ .generations = &fields.generations, .sessions = &fields.sessions, .actions = actions, .moved = moved, .messaged = messaged, .controlled = controlled, .staged = staged, .after = after, .left = fields.len, .index = fields.next } };
    }

    pub const View = struct {
        generations: [capacity]u64 = undefined,
        sessions: [capacity]Id = undefined,
        next: usize = 0,
        len: usize = 0,
        forgotten_through: u64 = 0,
        newest: u64 = 0,

        pub fn capture(self: *View, ring: *const Ring) void {
            @memcpy(&self.generations, &ring.generations);
            @memcpy(&self.sessions, &ring.sessions);
            self.next = ring.next;
            self.len = ring.len;
            self.forgotten_through = ring.forgotten_through;
            self.newest = ring.newest;
        }

        pub fn walk(self: *const View, after: u64) Walk {
            return walkOf(self, null, null, null, null, null, after);
        }
    };

    const Kept = struct { messaged: bool, controlled: bool, staged: u64 };

    fn push(self: *Ring, generation: u64, entry: Entry, kept: Kept) void {
        if (self.len == capacity) {
            self.forget(self.generations[self.next]);
        } else self.len += 1;
        self.generations[self.next] = generation;
        self.sessions[self.next] = entry.session;
        self.workspaces[self.next] = entry.workspace;
        self.actions[self.next] = entry.actions;
        self.moved[self.next] = entry.moved;
        self.messaged[self.next] = kept.messaged;
        self.controlled[self.next] = kept.controlled;
        self.staged[self.next] = kept.staged;
        self.next = (self.next + 1) % capacity;
    }

    pub fn forget(self: *Ring, generation: u64) void {
        self.newest = @max(self.newest, generation);
        self.forgotten_through = @max(self.forgotten_through, generation);
    }

    pub fn mayHave(self: *const Ring, session: *const Id, since: u64, through: u64, hint: Hint, pending: ?*const Touched, staged_after: u64) bool {
        if (pending) |touched| if (touched.mayHave(session, hint)) return true;
        if (hint == .control and since < self.controls_forgotten_through) return true;
        var entries = switch (self.walk(since)) {
            .forgotten => return true,
            .entries => |entries| entries,
        };
        while (entries.next()) |visit| {
            const kind = switch (hint) {
                .change => true,
                .message => visit.messaged,
                .control => visit.controlled,
            };
            if (kind and visit.generation <= through and visit.staged > staged_after and std.mem.eql(u8, &visit.session, session)) return true;
        }
        return false;
    }

    pub fn addressed(self: *const Ring, since: u64, pending: ?*const Touched, staged_after: u64, named: *Named) void {
        if (pending) |touched| {
            if (touched.everything or touched.controlled_all) named.add(null);
            for (touched.listed(), 0..) |*entry, index| {
                if (touched.messaged.isSet(index) or touched.controlled.isSet(index)) named.add(&entry.session);
            }
        }
        if (since < self.controls_forgotten_through) named.add(null);
        var entries = switch (self.walk(since)) {
            .forgotten => {
                named.add(null);
                return;
            },
            .entries => |entries| entries,
        };
        while (entries.next()) |visit| {
            if ((visit.messaged or visit.controlled) and visit.staged > staged_after) named.add(&visit.session);
        }
    }

    pub fn controls(self: *const Ring, since: u64, pending: ?*const Touched, out: []Id) Controls {
        const every: Controls = .{ .through = self.newest, .every = true };
        if (since < self.controls_forgotten_through) return every;
        if (pending) |touched| if (touched.everything or touched.controlled_all) return every;
        var entries = switch (self.walk(since)) {
            .forgotten => return every,
            .entries => |entries| entries,
        };
        var named: Controls = .{ .through = self.newest, .every = false };
        while (entries.next()) |visit| if (visit.controlled and !named.add(&visit.session, out)) return every;
        if (pending) |touched| for (touched.listed(), 0..) |*entry, index| {
            if (touched.controlled.isSet(index) and !named.add(&entry.session, out)) return every;
        };
        return named;
    }

    pub fn copyChanged(self: *const Ring, since: u64, through: u64, workspace: ?u64, out: *[capacity]Id) ?[]Id {
        var entries = switch (self.walk(since)) {
            .forgotten => return null,
            .entries => |entries| entries,
        };
        var count: usize = 0;
        while (entries.next()) |entry| {
            if (entry.generation > through) continue;
            if (workspace) |key| if (self.workspaces[entries.index] != key) continue;
            out[count] = entry.session;
            count += 1;
        }
        return out[0..count];
    }
};

pub const Named = struct {
    every: bool = false,
    count: usize = 0,
    sessions: [Touched.max]Id = undefined,

    fn add(self: *Named, session: ?*const Id) void {
        if (session) |id| if (self.reaches(id)) return;
        self.every = session == null or self.count == self.sessions.len;
        if (self.every) return;
        self.sessions[self.count] = session.?.*;
        self.count += 1;
    }

    pub fn reaches(self: *const Named, session: *const Id) bool {
        if (self.every) return true;
        for (self.sessions[0..self.count]) |*id| if (std.mem.eql(u8, id, session)) return true;
        return false;
    }

    pub fn none(self: *const Named) bool {
        return !self.every and self.count == 0;
    }
};

pub const Controls = struct {
    through: u64,
    every: bool,
    sessions: []const Id = &.{},

    fn add(self: *Controls, session: *const Id, out: []Id) bool {
        if (self.reaches(session)) return true;
        if (self.sessions.len == out.len) return false;
        out[self.sessions.len] = session.*;
        self.sessions = out[0 .. self.sessions.len + 1];
        return true;
    }

    pub fn reaches(self: *const Controls, session: ?*const Id) bool {
        if (self.every) return true;
        const known = session orelse return true;
        for (self.sessions) |*id| if (std.mem.eql(u8, id, known)) return true;
        return false;
    }
};

pub const Token = struct {
    instance: [16]u8,
    generation: u64,

    pub const max_bytes = 32 + 1 + 20;

    pub fn format(self: Token, buffer: *[max_bytes]u8) []const u8 {
        const hex = std.fmt.bytesToHex(self.instance, .lower);
        return std.fmt.bufPrint(buffer, "{s}.{d}", .{ &hex, self.generation }) catch unreachable;
    }

    pub fn parse(text: []const u8) error{InvalidSince}!Token {
        if (text.len < 34 or text[32] != '.') return error.InvalidSince;
        var token: Token = .{ .instance = undefined, .generation = 0 };
        for (text[0..32]) |byte| switch (byte) {
            '0'...'9', 'a'...'f' => {},
            else => return error.InvalidSince,
        };
        _ = std.fmt.hexToBytes(&token.instance, text[0..32]) catch return error.InvalidSince;
        const decimal = text[33..];
        if (decimal.len > 1 and decimal[0] == '0') return error.InvalidSince;
        for (decimal) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSince;
        token.generation = std.fmt.parseInt(u64, decimal, 10) catch return error.InvalidSince;
        return token;
    }
};

pub const SessionToken = struct {
    instance: [16]u8,
    generation: u64,
    session: Id,

    pub const max_bytes = Token.max_bytes + 1 + id_bytes;

    pub fn format(self: SessionToken, buffer: *[max_bytes]u8) []const u8 {
        const token: Token = .{ .instance = self.instance, .generation = self.generation };
        const prefix = token.format(buffer[0..Token.max_bytes]);
        buffer[prefix.len] = '.';
        buffer[prefix.len + 1 ..][0..id_bytes].* = self.session;
        return buffer[0 .. prefix.len + 1 + id_bytes];
    }

    pub fn parse(text: []const u8) error{InvalidSince}!SessionToken {
        if (text.len < 34 + 1 + id_bytes) return error.InvalidSince;
        const separator = text.len - id_bytes - 1;
        if (text[separator] != '.' or !@import("session_id.zig").valid(text[separator + 1 ..])) return error.InvalidSince;
        const token = try Token.parse(text[0..separator]);
        return .{ .instance = token.instance, .generation = token.generation, .session = text[separator + 1 ..][0..id_bytes].* };
    }

    pub fn at(self: SessionToken, generation: u64) SessionToken {
        return .{ .instance = self.instance, .generation = generation, .session = self.session };
    }
};

fn touchedOf(workspace: u64, ids: []const []const u8) Touched {
    var result: Touched = .{};
    for (ids) |id| result.touch(id, workspace);
    return result;
}

fn recordAll(ring: *Ring, generation: u64, workspace: u64, ids: []const []const u8) void {
    ring.record(generation, &touchedOf(workspace, ids), null);
}

fn recordMessages(ring: *Ring, generation: u64, workspace: u64, ids: []const []const u8) void {
    var touched = touchedOf(workspace, ids);
    for (ids) |id| touched.mark(id[0..id_bytes], .{ .messaged = true });
    ring.record(generation, &touched, null);
}

test "a ring copies retained changes within the requested generations and workspace" {
    var ring: Ring = .{};
    recordAll(&ring, 1, 1, &.{"k7m2qx"});
    recordAll(&ring, 2, 2, &.{"a00000"});
    recordAll(&ring, 2, 1, &.{"k7m2qx"});
    recordAll(&ring, 3, 1, &.{"zzzzzz"});
    var out: [capacity]Id = undefined;
    try std.testing.expectEqualSlices(Id, &.{ "zzzzzz".*, "k7m2qx".*, "a00000".*, "k7m2qx".* }, ring.copyChanged(0, 3, null, &out).?);
    try std.testing.expectEqualSlices(Id, &.{ "k7m2qx".*, "a00000".* }, ring.copyChanged(1, 2, null, &out).?);
    try std.testing.expectEqualSlices(Id, &.{}, ring.copyChanged(3, 3, null, &out).?);
    try std.testing.expectEqualSlices(Id, &.{ "zzzzzz".*, "k7m2qx".*, "k7m2qx".* }, ring.copyChanged(0, 3, 1, &out).?);
    try std.testing.expectEqualSlices(Id, &.{"a00000".*}, ring.copyChanged(0, 3, 2, &out).?);
    try std.testing.expectEqualSlices(Id, &.{}, ring.copyChanged(0, 3, 3, &out).?);
}

test "an overwritten change stops the ring covering earlier generations" {
    var ring: Ring = .{};
    var id: Id = "000000".*;
    for (0..capacity) |index| {
        id[5] = "0123456789"[index % 10];
        recordAll(&ring, index + 1, 1, &.{&id});
    }
    try std.testing.expect(ring.walk(0) != .forgotten);
    recordAll(&ring, capacity + 1, 1, &.{"k7m2qx"});
    try std.testing.expect(ring.walk(0) == .forgotten);
    try std.testing.expect(ring.walk(1) != .forgotten);
    var out: [capacity]Id = undefined;
    const named = ring.copyChanged(capacity - 1, capacity + 1, null, &out).?;
    try std.testing.expectEqual(@as(usize, 2), named.len);
    try std.testing.expect(ring.copyChanged(0, capacity + 1, null, &out) == null);
}

test "a rolled-back commit touches everything, whatever it touched before" {
    var touched = touchedOf(1, &.{"000001"});
    touched.rolledBack();
    try std.testing.expect(touched.everything);
    try std.testing.expectEqual(@as(u8, 0), touched.count);
}

test "a touched Session's open Actions are known only once a head states them, and the newest statement wins" {
    var touched = touchedOf(1, &.{ "000001", "000002" });
    const first = "000001".*;
    try std.testing.expectEqual(Actions.unknown, touched.actionsOf(&first));
    touched.mark(&first, .{ .actions = null });
    try std.testing.expectEqual(Actions.unknown, touched.actionsOf(&first));
    touched.mark(&first, .{ .actions = true });
    try std.testing.expectEqual(Actions.some, touched.actionsOf(&first));
    touched.mark(&first, .{ .actions = null });
    try std.testing.expectEqual(Actions.some, touched.actionsOf(&first));
    touched.mark(&first, .{ .actions = false });
    try std.testing.expectEqual(Actions.none, touched.actionsOf(&first));
    try std.testing.expectEqual(Actions.unknown, touched.actionsOf(&"000002".*));
    touched.mark(&"000003".*, .{ .actions = false });
    try std.testing.expectEqual(Actions.unknown, touched.actionsOf(&"000003".*));
}

test "a ring walk carries each entry's open-Action and moved marks, newest first, and a client view carries none" {
    var ring: Ring = .{};
    var first = touchedOf(1, &.{"000001"});
    first.mark(&"000001".*, .{ .actions = true });
    first.mark(&"000001".*, .{ .moved = true });
    ring.record(1, &first, null);
    var second = touchedOf(1, &.{"000001"});
    second.mark(&"000001".*, .{ .actions = false });
    second.mark(&"000002".*, .{ .moved = true });
    ring.record(2, &second, null);
    var entries = ring.walk(0).entries;
    const newest = entries.next().?;
    try std.testing.expectEqual(Actions.none, newest.actions);
    try std.testing.expect(!newest.moved);
    const oldest = entries.next().?;
    try std.testing.expectEqual(Actions.some, oldest.actions);
    try std.testing.expect(oldest.moved);
    try std.testing.expectEqual(@as(?Ring.Newer.Visit, null), entries.next());
    var view: Ring.View = .{};
    view.capture(&ring);
    var seen = view.walk(0).entries;
    const viewed = seen.next().?;
    try std.testing.expectEqual(Actions.unknown, viewed.actions);
    try std.testing.expect(viewed.moved);
}

test "a move names one touched Session, or every one when it names none" {
    var touched = touchedOf(1, &.{ "000001", "000002", "000003" });
    touched.mark(&"000001".*, .{ .moved = true });
    touched.mark(&"000002".*, .{ .moved = false });
    try std.testing.expectEqual([_]bool{ true, false, false }, [_]bool{ touched.entries[0].moved, touched.entries[1].moved, touched.entries[2].moved });
    touched.mark(null, .{ .moved = false });
    try std.testing.expect(!touched.entries[2].moved);
    touched.mark(null, .{ .moved = true });
    for (touched.entries[0..touched.count]) |entry| try std.testing.expect(entry.moved);
}

fn fullTouches() Touched {
    var touched: Touched = .{};
    for (0..Touched.max) |i| {
        var id: Id = "000000".*;
        id[5] = @intCast('a' + i);
        touched.touch(&id, 1);
    }
    return touched;
}

test "touching too many Sessions, or a non-Session, touches everything" {
    var many = fullTouches();
    try std.testing.expect(!many.everything);
    try std.testing.expectEqual(Touched.max, many.count);
    many.touch(&many.entries[0].session, 1);
    try std.testing.expect(!many.everything);
    many.touch("extra0", 1);
    try std.testing.expect(many.everything);
    try std.testing.expect(touchedOf(1, &.{"short"}).everything);
    try std.testing.expectEqual(@as(u8, 1), touchedOf(1, &.{ "k7m2qx", "k7m2qx" }).count);
    var ring: Ring = .{};
    recordAll(&ring, 1, 1, &.{"k7m2qx"});
    ring.record(5, &many, null);
    try std.testing.expect(ring.walk(4) == .forgotten and ring.walk(5) != .forgotten);
}

test "a token is a lowercase instance and a canonical generation" {
    const token: Token = .{ .instance = @splat(0xab), .generation = 42 };
    var buffer: [Token.max_bytes]u8 = undefined;
    const text = token.format(&buffer);
    try std.testing.expectEqualStrings("abababababababababababababababab.42", text);
    const parsed = try Token.parse(text);
    try std.testing.expectEqualSlices(u8, &token.instance, &parsed.instance);
    try std.testing.expectEqual(@as(u64, 42), parsed.generation);
    try std.testing.expectEqual(@as(u64, 0), (try Token.parse("abababababababababababababababab.0")).generation);
    const longest: Token = .{ .instance = @splat(0xff), .generation = std.math.maxInt(u64) };
    try std.testing.expectEqual(Token.max_bytes, longest.format(&buffer).len);
    for ([_][]const u8{
        "",
        "abababababababababababababababab",
        "abababababababababababababababab.",
        "ABABABABABABABABABABABABABABABAB.1",
        "abababababababababababababababab.01",
        "abababababababababababababababab.-1",
        "abababababababababababababababab.18446744073709551616",
        "ababababababababababababababababa.1",
        "abababababababababababababababab.1 ",
    }) |invalid| try std.testing.expectError(error.InvalidSince, Token.parse(invalid));
}

test "a Session token reuses canonical instance and generation and validates its scope" {
    const token: SessionToken = .{ .instance = @splat(0xab), .generation = 42, .session = "k7m2qx".* };
    var buffer: [SessionToken.max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("abababababababababababababababab.42.k7m2qx", token.format(&buffer));
    const parsed = try SessionToken.parse(token.format(&buffer));
    try std.testing.expectEqualSlices(u8, &token.instance, &parsed.instance);
    try std.testing.expectEqual(token.generation, parsed.generation);
    try std.testing.expectEqualSlices(u8, &token.session, &parsed.session);
    const advanced = token.at(std.math.maxInt(u64));
    try std.testing.expectEqual(SessionToken.max_bytes, advanced.format(&buffer).len);
    const parsed_advanced = try SessionToken.parse(advanced.format(&buffer));
    try std.testing.expectEqualSlices(u8, &advanced.instance, &parsed_advanced.instance);
    try std.testing.expectEqual(advanced.generation, parsed_advanced.generation);
    try std.testing.expectEqualSlices(u8, &advanced.session, &parsed_advanced.session);
    const zero = token.at(0);
    const parsed_zero = try SessionToken.parse("abababababababababababababababab.0.k7m2qx");
    try std.testing.expectEqualSlices(u8, &zero.instance, &parsed_zero.instance);
    try std.testing.expectEqual(zero.generation, parsed_zero.generation);
    try std.testing.expectEqualSlices(u8, &zero.session, &parsed_zero.session);
    for ([_][]const u8{
        "",                                            "abababababababababababababababab.42",        "abababababababababababababababab.42.k7m2q",
        "abababababababababababababababab.42.k7m2qxx", "abababababababababababababababab.42.K7m2qx", "abababababababababababababababab.42.k7m2qi",
        "abababababababababababababababab.42.k7m2ql",  "abababababababababababababababab.42.k7m2qo", "abababababababababababababababab.42.k7m2qu",
        "abababababababababababababababab.042.k7m2qx", "abababababababababababababababab.-1.k7m2qx", "abababababababababababababababab.18446744073709551616.k7m2qx",
        "ABABABABABABABABABABABABABABABAB.42.k7m2qx",  "abababababababababababababababab..k7m2qx",   "abababababababababababababababab.42.k7m2qx ",
    }) |invalid| try std.testing.expectError(error.InvalidSince, SessionToken.parse(invalid));
}

test "Session change hints distinguish sibling changes and covered interval boundaries" {
    var ring: Ring = .{};
    const session: Id = "k7m2qx".*;
    try std.testing.expect(!ring.mayHave(&session, 0, 0, .change, null, 0));
    recordAll(&ring, 1, 1, &.{&session});
    recordAll(&ring, 2, 2, &.{"a00000"});
    recordAll(&ring, 3, 1, &.{ "a00000", &session });
    try std.testing.expect(ring.mayHave(&session, 0, 1, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 1, 2, .change, null, 0));
    try std.testing.expect(ring.mayHave(&session, 2, 3, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 3, 3, .change, null, 0));
    ring.forget(4);
    try std.testing.expect(ring.mayHave(&session, 3, 4, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 4, 4, .change, null, 0));
}

test "Session change hints walk wrapped entries and conservatively report uncovered history" {
    var ring: Ring = .{};
    const session: Id = "k7m2qx".*;
    recordAll(&ring, 1, 1, &.{&session});
    for (2..capacity + 2) |generation| recordAll(&ring, generation, 2, &.{"a00000"});
    try std.testing.expect(ring.mayHave(&session, 0, capacity + 1, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 1, capacity + 1, .change, null, 0));
    recordAll(&ring, capacity + 2, 1, &.{&session});
    try std.testing.expect(ring.mayHave(&session, capacity, capacity + 2, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, capacity, capacity + 1, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, capacity + 2, capacity + 2, .change, null, 0));
}

test "Session message hints distinguish sibling messages, other changes and covered interval boundaries" {
    var ring: Ring = .{};
    const session: Id = "k7m2qx".*;
    try std.testing.expect(!ring.mayHave(&session, 0, 0, .message, null, 0));
    recordMessages(&ring, 1, 1, &.{&session});
    recordMessages(&ring, 2, 2, &.{"a00000"});
    recordAll(&ring, 3, 1, &.{&session});
    recordMessages(&ring, 4, 1, &.{ "a00000", &session });
    try std.testing.expect(ring.mayHave(&session, 0, 1, .message, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 1, 3, .message, null, 0));
    try std.testing.expect(ring.mayHave(&session, 3, 4, .message, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 4, 4, .message, null, 0));
    ring.forget(5);
    try std.testing.expect(ring.mayHave(&session, 4, 5, .message, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 5, 5, .message, null, 0));
}

test "Session control hints name marked Sessions, and a stop naming no Session reaches every Session" {
    var ring: Ring = .{};
    const session: Id = "k7m2qx".*;
    var marked = touchedOf(1, &.{ &session, "a00000" });
    marked.mark("a00000", .{ .controlled = true });
    try std.testing.expect(marked.mayHave("a00000", .control) and !marked.mayHave(&session, .control));
    ring.record(1, &marked, null);
    recordMessages(&ring, 2, 1, &.{&session});
    try std.testing.expect(ring.mayHave("a00000", 0, 2, .control, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 0, 2, .control, null, 0));
    var unnamed = touchedOf(1, &.{});
    unnamed.mark(null, .{ .controlled = true });
    try std.testing.expect(unnamed.mayHave(&session, .control) and !unnamed.mayHave(&session, .change));
    ring.record(3, &unnamed, null);
    try std.testing.expect(ring.mayHave(&session, 2, 3, .control, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 2, 3, .change, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 3, 3, .control, null, 0));
    ring.forget(4);
    try std.testing.expect(ring.mayHave(&session, 3, 4, .control, null, 0));
}

test "the open batch's marks answer may-have beside the ring, for its own Sessions, for every Session on an unnamed stop, and for all once it overflowed" {
    const own: Id = "k7m2qx".*;
    const sibling: Id = "a00000".*;
    const absent: Id = "b00000".*;
    var ring: Ring = .{};
    var recorded = touchedOf(1, &.{&sibling});
    recorded.mark(&sibling, .{ .messaged = true, .controlled = true });
    ring.record(1, &recorded, null);
    var pending = touchedOf(1, &.{ &own, &sibling });
    pending.mark(&own, .{ .messaged = true, .controlled = true });
    var unmarked = touchedOf(1, &.{&own});
    var unnamed = touchedOf(1, &.{});
    unnamed.mark(null, .{ .controlled = true });
    var overflowed = fullTouches();
    overflowed.touch("extra0", 1);
    const Case = struct { session: *const Id, pending: ?*const Touched, hint: Hint, may: bool };
    const cases = [_]Case{
        .{ .session = &own, .pending = &pending, .hint = .change, .may = true },
        .{ .session = &own, .pending = &pending, .hint = .message, .may = true },
        .{ .session = &own, .pending = &pending, .hint = .control, .may = true },
        .{ .session = &own, .pending = &unmarked, .hint = .change, .may = true },
        .{ .session = &own, .pending = &unmarked, .hint = .message, .may = false },
        .{ .session = &own, .pending = &unmarked, .hint = .control, .may = false },
        .{ .session = &own, .pending = null, .hint = .control, .may = false },
        .{ .session = &sibling, .pending = null, .hint = .control, .may = true },
        .{ .session = &sibling, .pending = null, .hint = .message, .may = true },
        .{ .session = &sibling, .pending = &unmarked, .hint = .control, .may = true },
        .{ .session = &absent, .pending = &pending, .hint = .change, .may = false },
        .{ .session = &absent, .pending = &pending, .hint = .control, .may = false },
        .{ .session = &absent, .pending = &unnamed, .hint = .control, .may = true },
        .{ .session = &absent, .pending = &unnamed, .hint = .change, .may = false },
        .{ .session = &absent, .pending = &unnamed, .hint = .message, .may = false },
        .{ .session = &absent, .pending = &overflowed, .hint = .change, .may = true },
        .{ .session = &absent, .pending = &overflowed, .hint = .message, .may = true },
        .{ .session = &absent, .pending = &overflowed, .hint = .control, .may = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.may, ring.mayHave(case.session, 0, 1, case.hint, case.pending, 0));
    try std.testing.expect(!ring.mayHave(&sibling, 1, 1, .control, &unmarked, 0));
}

test "a ring and an outbox name every Session that may have a message or a control" {
    const own: Id = "k7m2qx".*;
    const sibling: Id = "a00000".*;
    const absent: Id = "b00000".*;
    const sessions = [_]*const Id{ &own, &sibling, &absent };
    var marked = touchedOf(1, &.{ &own, &sibling });
    marked.mark(&own, .{ .messaged = true });
    marked.mark(&sibling, .{ .controlled = true });
    var messaged = touchedOf(1, &.{&own});
    messaged.mark(&own, .{ .messaged = true });
    var controlled = touchedOf(1, &.{&own});
    controlled.mark(&own, .{ .controlled = true });
    var unmarked = touchedOf(1, &.{&own});
    var unnamed = touchedOf(1, &.{});
    unnamed.mark(null, .{ .controlled = true });
    var overflowed = fullTouches();
    overflowed.touch("extra0", 1);
    const touches = [_]?*const Touched{ null, &marked, &messaged, &controlled, &unmarked, &unnamed, &overflowed };
    for (touches, 0..) |recorded, row| for (touches) |pending| for ([_]bool{ false, true }) |forgotten| {
        var ring: Ring = .{};
        if (recorded) |touched| ring.record(1, touched, &@as([Touched.max]u64, @splat(5)));
        ring.record(2, &unmarked, null);
        if (forgotten) ring.forget(1);
        for ([_]u64{ 0, 1, 2 }) |since| for ([_]u64{ 0, 4, 5 }) |staged| {
            errdefer std.debug.print("recorded {d} since {d} staged {d} forgotten {}\n", .{ row, since, staged, forgotten });
            var named: Named = .{};
            ring.addressed(since, pending, staged, &named);
            for (sessions) |session| {
                const may = ring.mayHave(session, since, ring.newest, .message, pending, staged) or ring.mayHave(session, since, ring.newest, .control, pending, staged);
                try std.testing.expect(!may or named.reaches(session));
                try std.testing.expect(may or named.every or !named.reaches(session));
            }
        };
    };
    for (touches[1..]) |staged| for ([_]u64{ 0, 4, 5 }) |after| {
        var outbox: Outbox = .{};
        outbox.stage(staged.?, 5);
        var named: Named = .{};
        outbox.addressed(after, &named);
        for (sessions) |session| {
            const may = outbox.mayHave(session, .message, after) or outbox.mayHave(session, .control, after);
            try std.testing.expectEqual(may, named.reaches(session));
        }
    };
}

test "a row's control mark names its own touched Session, and a Session the batch never touched moves every Session's control" {
    const own: Id = "k7m2qx".*;
    const other: Id = "a00000".*;
    const untouched: Id = "b00000".*;
    const Case = struct { marked: *const Id, overflowed: bool, own: bool, other: bool, all: bool };
    const cases = [_]Case{
        .{ .marked = &own, .overflowed = false, .own = true, .other = false, .all = false },
        .{ .marked = &untouched, .overflowed = false, .own = true, .other = true, .all = true },
        .{ .marked = &untouched, .overflowed = true, .own = true, .other = true, .all = false },
    };
    for (cases) |case| {
        var touched = if (case.overflowed) fullTouches() else touchedOf(1, &.{ &own, &other });
        if (case.overflowed) touched.touch("extra0", 1);
        touched.markControl(case.marked);
        try std.testing.expectEqual(case.own, touched.mayHave(&own, .control));
        try std.testing.expectEqual(case.other, touched.mayHave(&other, .control));
        try std.testing.expectEqual(case.all, touched.controlled_all);
        try std.testing.expect(case.overflowed or !touched.mayHave(&own, .message));
    }
}

test "two batches are the same only when their control marks match, per Session and for every Session" {
    const one: Id = "k7m2qx".*;
    const two: Id = "a00000".*;
    const base = touchedOf(1, &.{ &one, &two });
    var controlled_one = base;
    controlled_one.mark(&one, .{ .controlled = true });
    var controlled_two = base;
    controlled_two.mark(&two, .{ .controlled = true });
    var controlled_all = base;
    controlled_all.mark(null, .{ .controlled = true });
    try std.testing.expect(base.same(&base));
    try std.testing.expect(controlled_one.same(&controlled_one));
    try std.testing.expect(controlled_all.same(&controlled_all));
    try std.testing.expect(!base.same(&controlled_one));
    try std.testing.expect(!controlled_one.same(&controlled_two));
    try std.testing.expect(!controlled_all.same(&base));
    try std.testing.expect(!controlled_one.same(&controlled_all));
}

test "a newer walk names every entry after a generation and the newest generation" {
    var ring: Ring = .{};
    const first: Id = "k7m2qx".*;
    recordAll(&ring, 1, 1, &.{&first});
    recordAll(&ring, 2, 1, &.{"a00000"});
    recordAll(&ring, 3, 1, &.{ "a00000", &first });
    try std.testing.expectEqual(@as(u64, 3), ring.newest);
    var walk = ring.walk(1).entries;
    var seen: usize = 0;
    var generations: [3]u64 = undefined;
    while (walk.next()) |entry| : (seen += 1) {
        try std.testing.expect(seen < generations.len);
        generations[seen] = entry.generation;
    }
    try std.testing.expectEqualSlices(u64, &.{ 3, 3, 2 }, &generations);
    var none = ring.walk(3).entries;
    try std.testing.expect(none.next() == null);
    ring.forget(9);
    try std.testing.expectEqual(@as(u64, 9), ring.newest);
    try std.testing.expect(ring.walk(8) == .forgotten);
    try std.testing.expect(ring.walk(9) != .forgotten);
}

test "controls since a generation name each controlled Session once, and reach every Session after an unnamed stop, a forgotten span or too many" {
    const a: Id = "a00000".*;
    const b: Id = "b00000".*;
    const c: Id = "c00000".*;
    var ring: Ring = .{};
    var first = touchedOf(1, &.{ &a, &b });
    first.mark(&a, .{ .controlled = true });
    ring.record(1, &first, null);
    var second = touchedOf(1, &.{ &a, &c });
    second.mark(&a, .{ .controlled = true });
    second.mark(&c, .{ .messaged = true });
    ring.record(2, &second, null);
    var pending = touchedOf(1, &.{&b});
    pending.mark(&b, .{ .controlled = true });
    var unnamed: Touched = .{};
    unnamed.mark(null, .{ .controlled = true });
    var overflowed = fullTouches();
    overflowed.touch("extra0", 1);
    var forgetful: Ring = .{};
    forgetful.record(1, &first, null);
    forgetful.forget(2);
    const Case = struct { ring: *const Ring, since: u64, pending: ?*const Touched, room: usize, every: bool, reached: []const *const Id, unreached: []const *const Id };
    const cases = [_]Case{
        .{ .ring = &ring, .since = 0, .pending = null, .room = 4, .every = false, .reached = &.{&a}, .unreached = &.{ &b, &c } },
        .{ .ring = &ring, .since = 2, .pending = null, .room = 4, .every = false, .reached = &.{}, .unreached = &.{ &a, &b, &c } },
        .{ .ring = &ring, .since = 1, .pending = &pending, .room = 4, .every = false, .reached = &.{ &a, &b }, .unreached = &.{&c} },
        .{ .ring = &ring, .since = 0, .pending = &pending, .room = 1, .every = true, .reached = &.{ &a, &b, &c }, .unreached = &.{} },
        .{ .ring = &ring, .since = 2, .pending = &unnamed, .room = 4, .every = true, .reached = &.{ &a, &b, &c }, .unreached = &.{} },
        .{ .ring = &ring, .since = 2, .pending = &overflowed, .room = 4, .every = true, .reached = &.{ &a, &b, &c }, .unreached = &.{} },
        .{ .ring = &forgetful, .since = 1, .pending = null, .room = 4, .every = true, .reached = &.{ &a, &b, &c }, .unreached = &.{} },
        .{ .ring = &forgetful, .since = 2, .pending = null, .room = 4, .every = false, .reached = &.{}, .unreached = &.{ &a, &b, &c } },
    };
    for (cases) |case| {
        var out: [4]Id = undefined;
        const found = case.ring.controls(case.since, case.pending, out[0..case.room]);
        try std.testing.expectEqual(case.every, found.every);
        try std.testing.expectEqual(case.ring.newest, found.through);
        try std.testing.expect(found.reaches(null));
        for (case.reached) |id| try std.testing.expect(found.reaches(id));
        for (case.unreached) |id| try std.testing.expect(!found.reaches(id));
    }
    var unnamed_ring: Ring = .{};
    unnamed_ring.record(1, &unnamed, null);
    var out: [4]Id = undefined;
    try std.testing.expect(unnamed_ring.controls(0, null, &out).every);
    try std.testing.expect(!unnamed_ring.controls(1, null, &out).every);
}

fn outboxId(i: usize) Id {
    return [_]u8{ 'a', 0, 0, 0, @intCast(i >> 8), @intCast(i & 0xff) };
}

fn touchIds(touched: anytype, from: usize, to: usize) void {
    for (from..to) |i| {
        const id = outboxId(i);
        touched.touch(&id, 1);
    }
}

test "L1 S3a a Session staged twice in reversed order appears once with its first workspace" {
    const one = outboxId(1);
    const two = outboxId(2);
    var outbox: Outbox = .{};
    var first: Touched = .{};
    first.touch(&two, 5);
    first.touch(&one, 5);
    var second: Touched = .{};
    second.touch(&one, 9);
    second.mark(&one, .{ .moved = true });
    second.touch(&two, 9);
    outbox.stage(&first, 1);
    outbox.stage(&second, 1);
    try std.testing.expectEqual(@as(u8, 2), outbox.touched.count);
    try std.testing.expectEqual(@as(u64, 5), outbox.touched.entries[0].workspace);
    try std.testing.expectEqual(@as(u64, 5), outbox.touched.entries[1].workspace);
    try std.testing.expect(!outbox.touched.entries[0].moved);
    try std.testing.expect(outbox.touched.entries[1].moved);
}

test "L1 S3a messaged and controlled marks from separate stages both survive" {
    const one = outboxId(1);
    var outbox: Outbox = .{};
    var messaged: Touched = .{};
    messaged.touch(&one, 1);
    messaged.mark(&one, .{ .messaged = true });
    var controlled: Touched = .{};
    controlled.touch(&one, 1);
    controlled.mark(&one, .{ .controlled = true });
    outbox.stage(&messaged, 1);
    outbox.stage(&controlled, 1);
    try std.testing.expect(outbox.touched.messaged.isSet(0));
    try std.testing.expect(outbox.touched.controlled.isSet(0));
}

test "L1 S3a unknown actions after known ones become unknown, and known after unknown become known" {
    const one = outboxId(1);
    var outbox: Outbox = .{};
    var known: Touched = .{};
    known.touch(&one, 1);
    known.mark(&one, .{ .actions = true });
    var unknown: Touched = .{};
    unknown.touch(&one, 1);
    outbox.stage(&known, 1);
    try std.testing.expectEqual(Actions.some, outbox.touched.actionsOf(&one));
    outbox.stage(&unknown, 1);
    try std.testing.expectEqual(Actions.unknown, outbox.touched.actionsOf(&one));
    var later: Touched = .{};
    later.touch(&one, 1);
    later.mark(&one, .{ .actions = true });
    outbox.stage(&later, 1);
    try std.testing.expectEqual(Actions.some, outbox.touched.actionsOf(&one));
}

test "L1 S3a an empty write stages the outbox with no Sessions" {
    var outbox: Outbox = .{};
    const empty: Touched = .{};
    outbox.stage(&empty, 1);
    try std.testing.expect(outbox.dirty);
    try std.testing.expectEqual(@as(u8, 0), outbox.touched.count);
    try std.testing.expect(!outbox.touched.everything);
}

test "L1 S3a seventeen Sessions across stages stay listed in the outbox" {
    var outbox: Outbox = .{};
    var first: Touched = .{};
    touchIds(&first, 0, 10);
    var second: Touched = .{};
    touchIds(&second, 10, 17);
    outbox.stage(&first, 1);
    outbox.stage(&second, 2);
    try std.testing.expectEqual(@as(usize, 17), outbox.touched.count);
    try std.testing.expect(!outbox.touched.everything);
    try std.testing.expect(!outbox.touched.controlled_all);
}

test "L1 S3a 257 Sessions across stages overflow the outbox into everything and controlled_all" {
    var outbox: Outbox = .{};
    var first: TouchedOf(outbox_max) = .{};
    touchIds(&first, 0, outbox_max);
    var second: TouchedOf(outbox_max) = .{};
    touchIds(&second, outbox_max, outbox_max + 2);
    outbox.stage(&first, 1);
    try std.testing.expectEqual(@as(usize, outbox_max), outbox.touched.count);
    try std.testing.expect(!outbox.touched.everything);
    outbox.stage(&second, 2);
    try std.testing.expect(outbox.touched.everything);
    try std.testing.expect(outbox.touched.controlled_all);
}

test "L1 S3a everything from a stage propagates to the outbox" {
    var outbox: Outbox = .{};
    const every: Touched = .{ .everything = true };
    outbox.stage(&every, 1);
    try std.testing.expect(outbox.touched.everything);
}

test "L1 S3a controlled_all from a stage propagates to the outbox" {
    var outbox: Outbox = .{};
    var controls: Touched = .{};
    controls.mark(null, .{ .controlled = true });
    outbox.stage(&controls, 1);
    try std.testing.expect(outbox.touched.controlled_all);
    try std.testing.expect(!outbox.touched.everything);
}

test "L1 S3a discard clears everything and the outbox stages again" {
    var outbox: Outbox = .{};
    const every: Touched = .{ .everything = true };
    outbox.stage(&every, 1);
    outbox.discard();
    try std.testing.expect(!outbox.dirty);
    try std.testing.expect(!outbox.touched.everything);
    const one = outboxId(1);
    var touched: Touched = .{};
    touched.touch(&one, 3);
    outbox.stage(&touched, 1);
    try std.testing.expect(outbox.dirty);
    try std.testing.expectEqual(@as(u8, 1), outbox.touched.count);
    try std.testing.expect(!outbox.touched.everything);
}

test "L1 U1 a staged Session's marks count for a watch only when its stamp is after the watch's staged_after, for control and message" {
    var ring: Ring = .{};
    const session = outboxId(1);
    var touched: Touched = .{};
    touched.touch(&session, 1);
    touched.mark(&session, .{ .controlled = true, .messaged = true });
    const stamps = [_]u64{7};
    ring.record(3, &touched, &stamps);
    try std.testing.expect(ring.mayHave(&session, 0, 3, .control, null, 6));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .control, null, 7));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .control, null, 8));
    try std.testing.expect(ring.mayHave(&session, 0, 3, .message, null, 6));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .message, null, 7));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .message, null, 8));
    try std.testing.expect(ring.mayHave(&session, 0, 3, .change, null, 6));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .change, null, 7));
}

test "L1 U1 a record without stamps counts at publication, so every watch from before it sees the Session" {
    var ring: Ring = .{};
    const session = outboxId(1);
    var touched: Touched = .{};
    touched.touch(&session, 1);
    touched.mark(&session, .{ .messaged = true });
    ring.record(4, &touched, null);
    try std.testing.expect(ring.mayHave(&session, 0, 4, .message, null, 0));
    try std.testing.expect(ring.mayHave(&session, 0, 4, .message, null, 3));
    try std.testing.expect(!ring.mayHave(&session, 0, 3, .message, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 4, 4, .message, null, 0));
    try std.testing.expect(!ring.mayHave(&session, 0, 4, .control, null, 0));
}

test "L1 U1 an outbox names a Session only when its stamp is after the watch's position, and a plain change stamps too" {
    const one = outboxId(1);
    const two = outboxId(2);
    var outbox: Outbox = .{};
    var controlled: Touched = .{};
    controlled.touch(&one, 1);
    controlled.mark(&one, .{ .controlled = true });
    outbox.stage(&controlled, 5);
    try std.testing.expect(outbox.mayHave(&one, .control, 4));
    try std.testing.expect(!outbox.mayHave(&one, .control, 5));
    try std.testing.expect(!outbox.mayHave(&one, .control, 6));
    try std.testing.expect(!outbox.mayHave(&one, .message, 4));
    try std.testing.expect(!outbox.mayHave(&two, .control, 0));
    var plain: Touched = .{};
    plain.touch(&two, 1);
    outbox.stage(&plain, 8);
    try std.testing.expect(outbox.mayHave(&two, .change, 7));
    try std.testing.expect(!outbox.mayHave(&two, .change, 8));
}

test "L1 U1 a later stage moves a Session's stamp forward and leaves other Sessions' stamps alone" {
    const one = outboxId(1);
    const two = outboxId(2);
    var outbox: Outbox = .{};
    var controlled: Touched = .{};
    controlled.touch(&one, 1);
    controlled.mark(&one, .{ .controlled = true });
    outbox.stage(&controlled, 5);
    var other: Touched = .{};
    other.touch(&two, 1);
    outbox.stage(&other, 9);
    try std.testing.expect(!outbox.mayHave(&one, .control, 5));
    try std.testing.expect(outbox.mayHave(&one, .control, 4));
    try std.testing.expect(outbox.mayHave(&two, .change, 8));
    outbox.stage(&controlled, 9);
    try std.testing.expect(outbox.mayHave(&one, .control, 8));
    try std.testing.expect(!outbox.mayHave(&one, .control, 9));
    try std.testing.expect(outbox.mayHave(&two, .change, 8));
    try std.testing.expect(!outbox.mayHave(&two, .change, 9));
}

test "L1 U1 an everything or controlled-all touch defeats every watch, pending, staged or published" {
    const session = outboxId(1);
    const other = outboxId(2);
    const every: Touched = .{ .everything = true };
    var controls: Touched = .{};
    controls.mark(null, .{ .controlled = true });
    const maximum = std.math.maxInt(u64);
    var pending_ring: Ring = .{};
    try std.testing.expect(pending_ring.mayHave(&session, 0, 0, .change, &every, maximum));
    try std.testing.expect(pending_ring.mayHave(&other, 0, 0, .control, &controls, maximum));
    try std.testing.expect(!pending_ring.mayHave(&other, 0, 0, .change, &controls, maximum));
    var published: Ring = .{};
    published.record(3, &every, null);
    try std.testing.expect(published.mayHave(&session, 0, 3, .change, null, maximum));
    var controlled_ring: Ring = .{};
    controlled_ring.record(3, &controls, null);
    try std.testing.expect(controlled_ring.mayHave(&other, 0, 3, .control, null, maximum));
    try std.testing.expect(!controlled_ring.mayHave(&other, 0, 3, .change, null, 0));
    var outbox: Outbox = .{};
    outbox.stage(&every, 5);
    try std.testing.expect(outbox.mayHave(&other, .change, maximum - 1));
    var controlled_outbox: Outbox = .{};
    controlled_outbox.stage(&controls, 5);
    try std.testing.expect(controlled_outbox.mayHave(&other, .control, maximum - 1));
    try std.testing.expect(!controlled_outbox.mayHave(&other, .change, 0));
}

test "L1 U1 discard clears the outbox's stamps along with its Sessions" {
    const one = outboxId(1);
    var outbox: Outbox = .{};
    var touched: Touched = .{};
    touched.touch(&one, 1);
    outbox.stage(&touched, 5);
    try std.testing.expectEqual(@as(u64, 5), outbox.marked_at[0]);
    outbox.discard();
    try std.testing.expectEqual(@as(u64, 0), outbox.marked_at[0]);
    try std.testing.expectEqual(@as(usize, 0), outbox.touched.count);
    try std.testing.expect(!outbox.mayHave(&one, .change, 0));
}
