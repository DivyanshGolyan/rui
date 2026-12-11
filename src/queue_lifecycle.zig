const std = @import("std");
const queued_line = @import("queued_line.zig");
const protocol = @import("protocol.zig");

pub const Key = [36]u8;
const Store = protocol.Bounded(protocol.max_store_bytes);
pub const Probe = struct { store: Store, key: Key };
pub const WatchedAdmission = struct { key: Key, admission: u64, position: u64, state: enum { queued, applied, excluded }, end: u64 };
pub const Queue = struct { count: u64, oldest: u64, newest: u64, position: u64, line_matches: bool, cutoff: u64 = 0 };
pub fn admissionInSnapshot(admission: WatchedAdmission, cutoff: u64, queue: Queue) bool {
    if (queue.count == 0 or admission.position < queue.oldest or admission.position > queue.position) return false;
    if (cutoff < admission.end) return true;
    return admission.state == .queued;
}

pub const Phase = enum { local, represented, terminal };
pub const Message = struct {
    key: Key,
    before_newest: ?u64,
    admission: ?u64 = null,
    phase: Phase = .local,
    watched: ?WatchedAdmission = null,
    preview: ?queued_line.Line = null,
    store: Store = .{},
};
pub const State = struct {
    message: ?Message = null,

    pub fn openingProbe(self: *const State) ?Probe {
        const message = if (self.message) |*value| value else return null;
        if (message.phase == .terminal or message.store.len == 0) return null;
        return .{ .key = message.key, .store = message.store };
    }
};
pub const Event = union(enum) {
    begin: struct { key: Key, before: ?Queue },
    reserved: struct { before: Key, key: Key },
    receipt: struct { key: Key, admission: ?u64, store: Store = .{} },
    admission: WatchedAdmission,
    snapshot: struct { queue: ?Queue, preview: ?queued_line.Line },
    applied: Key,
    excluded: Key,
    discard: Key,
};
pub const Transition = struct { state: State, matched: bool = false, accounted: bool = false, stopped: bool = false };

fn same(a: Key, b: Key) bool {
    return std.mem.eql(u8, &a, &b);
}

pub fn step(previous: State, event: Event) Transition {
    var result: Transition = .{ .state = previous };
    if (event == .begin) {
        result.state.message = .{ .key = event.begin.key, .before_newest = if (event.begin.before) |queue| queue.newest else null };
        return result;
    }
    const message = if (result.state.message) |*value| value else return result;
    switch (event) {
        .begin => unreachable,
        .reserved => |value| if (same(message.key, value.before) and message.phase == .local) {
            message.key = value.key;
        },
        .discard => |key| if (same(message.key, key) and message.phase != .terminal) {
            result.matched = true;
            result.state.message = null;
        },
        .receipt => |value| if (same(message.key, value.key)) {
            result.matched = true;
            if (value.admission) |admission| message.admission = admission;
            if (value.store.len != 0) message.store = value.store;
        },
        .admission => |value| if (same(message.key, value.key) and message.phase != .terminal) {
            if (message.watched == null or value.end >= message.watched.?.end) {
                message.watched = value;
            }
            result.matched = true;
        },
        .snapshot => |value| if (message.phase != .terminal) {
            const represented = if (message.watched) |fact| if (value.queue) |queue| admissionInSnapshot(fact, queue.cutoff, queue) else false else false;
            if (represented and message.phase == .local and value.preview != null) {
                message.preview = value.preview;
                message.phase = .represented;
                result.accounted = true;
            }
        },
        .applied, .excluded => |key| if (same(message.key, key)) {
            result.matched = true;
            if (message.phase == .local) result.accounted = true;
            if (event == .excluded and message.phase != .terminal) result.stopped = true;
            message.phase = .terminal;
        },
    }
    return result;
}

pub const Durable = union(enum) { none, line, other_line, summary: u64 };
pub const Presentation = struct { durable: Durable, local: bool, held: bool };

pub fn view(state: State, queue: ?Queue, has_ticket: bool, at_latest: bool) Presentation {
    const message = state.message;
    const held = has_ticket and message != null and message.?.phase == .local;
    const retained = if (message) |local| local.phase == .represented and local.preview != null else false;
    var result: Presentation = .{ .durable = .none, .local = (held or retained) and at_latest, .held = held };
    const current = queue orelse return result;
    if (current.count == 0) return result;
    if (!current.line_matches) return result;
    if (retained and result.local) {
        const local = message.?;
        if (isIdentical(local, current)) {
            result.local = false;
            result.durable = .line;
        } else if (local.watched != null and admissionInSnapshot(local.watched.?, current.cutoff, current)) {
            result.durable = if (current.count > 1) .other_line else .none;
        } else {
            result.durable = .line;
        }
        return result;
    }
    if (message) |local| if (local.phase == .terminal and isIdentical(local, current)) {
        result.durable = if (current.count > 1) .{ .summary = current.count - 1 } else .none;
        return result;
    };
    if (!result.local) {
        result.durable = .line;
        return result;
    }
    const local = message.?;
    if (isIdentical(local, current)) {
        result.local = false;
        result.durable = .line;
    } else if (local.before_newest == current.newest or (local.admission != null and local.admission.? != current.newest)) {
        result.durable = .line;
    } else {
        result.durable = .{ .summary = current.count };
    }
    return result;
}

fn isIdentical(local: Message, current: Queue) bool {
    if (local.watched) |watched| {
        if (!admissionInSnapshot(watched, current.cutoff, current)) return false;
        return watched.admission == current.newest or watched.position == current.position;
    }
    return local.admission != null and local.admission.? == current.newest;
}

pub fn accounted(state: State, key: Key) bool {
    const message = state.message orelse return false;
    return same(message.key, key) and message.phase != .local;
}

pub fn lastKey(state: State) ?Key {
    return if (state.message) |message| message.key else null;
}

test "SUI-161 local queue lifecycle accounts only matching represented identities" {
    const a: Key = @splat('A');
    const b: Key = @splat('B');
    const old: Queue = .{ .count = 1, .oldest = 10, .newest = 3, .position = 10, .line_matches = true };
    for ([_]bool{ false, true }) |at_latest| for ([_]bool{ false, true }) |has_ticket| {
        const state = step(.{}, .{ .begin = .{ .key = a, .before = old } }).state;
        const shown = view(state, old, has_ticket, at_latest);
        try std.testing.expectEqual(has_ticket and at_latest, shown.local);
        try std.testing.expectEqual(has_ticket, shown.held);
        try std.testing.expect(shown.durable == .line);
    };
    {
        var state = step(.{}, .{ .begin = .{ .key = a, .before = old } }).state;
        const wrong = step(state, .{ .receipt = .{ .key = b, .admission = 7 } });
        try std.testing.expect(!wrong.matched and wrong.state.message.?.admission == null);
        state = step(wrong.state, .{ .receipt = .{ .key = a, .admission = 7 } }).state;
        const unrelated = step(state, .{ .discard = b });
        try std.testing.expect(!unrelated.matched and unrelated.state.message != null);
        const discarded = step(unrelated.state, .{ .discard = a });
        try std.testing.expect(discarded.matched and discarded.state.message == null);
        try std.testing.expect(!view(discarded.state, old, false, true).local);
    }
    var first = step(.{}, .{ .begin = .{ .key = a, .before = null } }).state;
    try std.testing.expect(!view(first, null, true, false).local);
    var stopped = step(first, .{ .excluded = a });
    try std.testing.expect(stopped.accounted and stopped.stopped);
    stopped = step(stopped.state, .{ .excluded = a });
    try std.testing.expect(!stopped.accounted and !stopped.stopped);
    first = stopped.state;
    try std.testing.expect(!view(first, null, true, true).local);
}

test "snapshot membership respects the admission state and observation cutoff" {
    const queue: Queue = .{ .count = 3, .oldest = 10, .newest = 7, .position = 30, .line_matches = true };
    const Case = struct { position: u64 = 20, admission: u64 = 6, state: @FieldType(WatchedAdmission, "state"), cutoff: u64, want: bool };
    for ([_]Case{
        .{ .state = .queued, .cutoff = 39, .want = true },
        .{ .state = .applied, .cutoff = 39, .want = true },
        .{ .state = .excluded, .cutoff = 39, .want = true },
        .{ .state = .queued, .cutoff = 40, .want = true },
        .{ .state = .applied, .cutoff = 40, .want = false },
        .{ .state = .excluded, .cutoff = 40, .want = false },
        .{ .state = .queued, .cutoff = 41, .want = true },
        .{ .admission = 7, .state = .queued, .cutoff = 41, .want = true },
        .{ .admission = 7, .state = .applied, .cutoff = 41, .want = false },
        .{ .admission = 7, .state = .excluded, .cutoff = 41, .want = false },
        .{ .position = 9, .state = .queued, .cutoff = 39, .want = false },
        .{ .position = 31, .state = .queued, .cutoff = 39, .want = false },
    }) |case| {
        const fact: WatchedAdmission = .{ .key = @splat('K'), .admission = case.admission, .position = case.position, .state = case.state, .end = 40 };
        try std.testing.expectEqual(case.want, admissionInSnapshot(fact, case.cutoff, queue));
    }
}

test "watched admission adoption keeps a preview until a terminal row attaches" {
    const key: Key = @splat('K');
    const queue: Queue = .{ .count = 2, .oldest = 10, .newest = 9, .position = 30, .line_matches = true };
    const fact: WatchedAdmission = .{ .key = key, .admission = 7, .position = 20, .state = .queued, .end = 40 };
    var line: queued_line.Line = .{};
    try line.set("waiting");
    for ([_]bool{ false, true }) |receipt_first| {
        var state = step(.{}, .{ .begin = .{ .key = key, .before = null } }).state;
        if (receipt_first) state = step(state, .{ .receipt = .{ .key = key, .admission = 7 } }).state;
        state = step(state, .{ .admission = fact }).state;
        const adopted = step(state, .{ .snapshot = .{ .queue = queue, .preview = line } });
        try std.testing.expect(adopted.accounted);
        state = adopted.state;
        if (!receipt_first) state = step(state, .{ .receipt = .{ .key = key, .admission = 7 } }).state;
        try std.testing.expectEqualStrings("waiting", state.message.?.preview.?.slice());
        state = step(state, .{ .snapshot = .{ .queue = null, .preview = null } }).state;
        try std.testing.expectEqual(Phase.represented, state.message.?.phase);
        try std.testing.expectEqualStrings("waiting", state.message.?.preview.?.slice());
        const applied = step(state, .{ .applied = key });
        try std.testing.expectEqual(Phase.terminal, applied.state.message.?.phase);
        try std.testing.expect(!applied.stopped);
        const excluded = step(state, .{ .excluded = key });
        try std.testing.expect(excluded.stopped);
        try std.testing.expectEqual(Phase.terminal, excluded.state.message.?.phase);
    }
}

test "represented preview survives a missing snapshot and avoids a duplicate newest line" {
    const key: Key = @splat('K');
    const own: Queue = .{ .count = 1, .oldest = 20, .newest = 7, .position = 20, .line_matches = true };
    const other: Queue = .{ .count = 2, .oldest = 20, .newest = 9, .position = 30, .line_matches = true };
    var preview: queued_line.Line = .{};
    try preview.set("waiting");
    const fact: WatchedAdmission = .{ .key = key, .admission = 7, .position = 20, .state = .queued, .end = 40 };
    var state = step(.{}, .{ .begin = .{ .key = key, .before = null } }).state;
    state = step(state, .{ .admission = fact }).state;
    state = step(state, .{ .snapshot = .{ .queue = own, .preview = preview } }).state;
    try std.testing.expect(!view(state, own, false, true).local);
    try std.testing.expect(view(state, own, false, true).durable == .line);
    state = step(state, .{ .snapshot = .{ .queue = other, .preview = null } }).state;
    const alongside = view(state, other, false, true);
    try std.testing.expect(alongside.local);
    try std.testing.expect(alongside.durable == .other_line);
    state = step(state, .{ .snapshot = .{ .queue = null, .preview = null } }).state;
    try std.testing.expect(view(state, null, false, true).local);
    try std.testing.expect(!view(state, null, false, false).local);
    state = step(state, .{ .applied = key }).state;
    try std.testing.expect(!view(state, null, false, true).local);
}

test "a terminal admission fact does not identify a later queued snapshot" {
    const key: Key = @splat('K');
    const queue: Queue = .{ .count = 1, .oldest = 20, .newest = 7, .position = 20, .line_matches = true, .cutoff = 41 };
    for ([_]@FieldType(WatchedAdmission, "state"){ .applied, .excluded }) |state| {
        var watched = step(.{}, .{ .begin = .{ .key = key, .before = null } }).state;
        watched = step(watched, .{ .admission = .{ .key = key, .admission = 7, .position = 20, .state = state, .end = 40 } }).state;
        watched = step(watched, .{ .snapshot = .{ .queue = queue, .preview = null } }).state;
        try std.testing.expect(view(watched, queue, true, true).local);
    }
}
