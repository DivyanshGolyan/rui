const std = @import("std");
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
pub const Ticket = struct { instance: protocol.InstanceId, generation: u64 };
const ns_per_s: i128 = 1_000_000_000;
const ns_per_ms: i128 = 1_000_000;

pub const Attempt = struct { name: connection.Name, serial: u64, deadline: i128 };
pub const Work = union(enum) {
    begin: struct { attempt: Attempt, call_deadline: i128 },
    observe: struct { attempt: Attempt, ticket: Ticket, call_deadline: i128 },
};
pub const Reply = union(enum) {
    received: struct { ticket: Ticket, status: protocol.ModelRefreshStatus },
    failed,
};
pub const Effect = enum { retain, install, expired };
pub const Read = struct { serial: u64 };

/// Owns the one refresh admission and its read-only observations.
pub const State = struct {
    serial: u64 = 0,
    waiting: ?struct { attempt: Attempt, ticket: Ticket, due: i128 } = null,
    active: ?Attempt = null,
    pending: ?connection.Name = null,
    issued: ?Work = null,

    pub fn move(self: *State, name: connection.Name) void {
        self.serial +%= 1;
        self.pending = name;
        self.active = null;
        self.waiting = null;
        self.issued = null;
    }

    pub fn readTicket(self: *const State) Read {
        return .{ .serial = self.serial };
    }

    pub fn acceptsRead(self: *const State, read: Read) bool {
        return read.serial == self.serial;
    }

    pub fn depart(self: *State) void {
        self.serial +%= 1;
        self.active = null;
        self.pending = null;
        self.waiting = null;
        self.issued = null;
    }

    pub fn current(self: *const State, attempt: Attempt, now: i128) bool {
        return self.active != null and self.active.?.serial == attempt.serial and now < attempt.deadline;
    }

    pub fn opportunity(self: *State, now: i128, ordinary_queued: bool) union(enum) { none, expired, work: Work } {
        if (self.pending) |name| {
            self.pending = null;
            self.active = .{ .name = name, .serial = self.serial, .deadline = now + 20 * ns_per_s };
        }
        if (self.active) |attempt| {
            if (now >= attempt.deadline) {
                self.active = null;
                self.waiting = null;
                self.issued = null;
                return .expired;
            }
            if (self.waiting == null and self.issued == null) {
                if (ordinary_queued) return .none;
                const work: Work = .{ .begin = .{ .attempt = attempt, .call_deadline = @min(attempt.deadline, now + 2 * ns_per_s) } };
                self.issued = work;
                return .{ .work = work };
            }
        }
        const waiting = self.waiting orelse return .none;
        if (!self.current(waiting.attempt, now)) {
            self.waiting = null;
            self.active = null;
            return .expired;
        }
        if (ordinary_queued or now < waiting.due) return .none;
        self.waiting = null;
        const work: Work = .{ .observe = .{ .attempt = waiting.attempt, .ticket = waiting.ticket, .call_deadline = @min(waiting.attempt.deadline, now + 2 * ns_per_s) } };
        self.issued = work;
        return .{ .work = work };
    }

    pub fn complete(self: *State, work: Work, now: i128, host: ?protocol.InstanceId, reply: Reply) Effect {
        const issued = self.issued orelse return .retain;
        if (!std.meta.eql(issued, work)) return .retain;
        self.issued = null;
        const attempt = switch (work) {
            .begin => |value| value.attempt,
            .observe => |value| value.attempt,
        };
        if (!self.current(attempt, now)) {
            if (self.active != null and self.active.?.serial == attempt.serial) {
                self.active = null;
                self.waiting = null;
                return .expired;
            }
            return .retain;
        }
        if (reply == .failed) {
            self.active = null;
            return .retain;
        }
        const result = reply.received;
        if (work == .observe and !std.meta.eql(work.observe.ticket, result.ticket)) {
            self.active = null;
            return .retain;
        }
        if (host == null or !std.mem.eql(u8, &host.?, &result.ticket.instance)) {
            self.active = null;
            return .retain;
        }
        switch (result.status) {
            .accepted, .pending => {
                self.waiting = .{ .attempt = attempt, .ticket = result.ticket, .due = now + 100 * ns_per_ms };
                return .retain;
            },
            .succeeded => {
                self.active = null;
                return .install;
            },
            .failed, .superseded, .unknown, .stale_instance => {
                self.active = null;
                return .retain;
            },
        }
    }
};

test "refresh observations yield to queued work and reject stale outcomes" {
    var state: State = .{};
    const host: protocol.InstanceId = @splat(1);
    const ticket: Ticket = .{ .instance = host, .generation = 4 };
    const name = connection.Name.parse("work").?;
    state.move(name);
    const first = state.opportunity(0, false).work.begin;
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = first }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending } }));
    try std.testing.expect(state.opportunity(200 * 1_000_000, true) == .none);
    const observation = state.opportunity(200 * 1_000_000, false).work.observe;
    try std.testing.expectEqual(ticket.generation, observation.ticket.generation);
    state.move(name);
    const second = state.opportunity(300 * 1_000_000, false).work.begin;
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = first }, 400 * 1_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded } }));
    try std.testing.expectEqual(Effect.install, state.complete(.{ .begin = second }, 400 * 1_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded } }));
    state.move(name);
    const third = state.opportunity(0, false).work.begin;
    _ = state.complete(.{ .begin = third }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending } });
    try std.testing.expect(state.opportunity(third.attempt.deadline, false) == .expired);
    state.move(name);
    const in_flight = state.opportunity(0, false).work.begin;
    try std.testing.expectEqual(Effect.expired, state.complete(.{ .begin = in_flight }, in_flight.attempt.deadline, host, .{ .received = .{ .ticket = ticket, .status = .succeeded } }));
    try std.testing.expect(state.opportunity(in_flight.attempt.deadline + 1, false) == .none);
    state.move(name);
    const mismatched = state.opportunity(0, false).work.begin;
    _ = state.complete(.{ .begin = mismatched }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending } });
    const next = state.opportunity(200 * 1_000_000, false).work;
    try std.testing.expectEqual(Effect.retain, state.complete(next, 201 * 1_000_000, host, .{ .received = .{ .ticket = .{ .instance = host, .generation = 5 }, .status = .succeeded } }));
    try std.testing.expect(state.opportunity(202 * 1_000_000, false) == .none);
    state.move(name);
    const fourth = state.opportunity(0, false).work.begin;
    state.depart();
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = fourth }, 1, host, .{ .received = .{ .ticket = ticket, .status = .succeeded } }));
}

test "refresh deadline starts once while ordinary work takes priority" {
    var owner: State = .{};
    owner.move(connection.Name.parse("work").?);
    try std.testing.expect(owner.opportunity(10, true) == .none);
    try std.testing.expect(owner.opportunity(10 + 19 * 1_000_000_000, true) == .none);
    try std.testing.expect(owner.opportunity(10 + 20 * 1_000_000_000, true) == .expired);
    try std.testing.expect(owner.opportunity(10 + 21 * 1_000_000_000, false) == .none);
}

test "refresh work carries bounded call deadlines through observations" {
    var owner: State = .{};
    const host: protocol.InstanceId = @splat(1);
    const ticket: Ticket = .{ .instance = host, .generation = 1 };
    const start: i128 = 10 * 1_000_000_000;
    owner.move(connection.Name.parse("work").?);
    const first = owner.opportunity(start, false).work;
    try std.testing.expectEqual(start + 2 * 1_000_000_000, first.begin.call_deadline);
    try std.testing.expect(owner.opportunity(start + 1, false) == .none);
    try std.testing.expectEqual(Effect.retain, owner.complete(first, start + 1, host, .{ .received = .{ .ticket = ticket, .status = .pending } }));
    const observed_at = start + 19 * 1_000_000_000;
    const observed = owner.opportunity(observed_at, false).work;
    try std.testing.expectEqual(start + 20 * 1_000_000_000, observed.observe.call_deadline);
    try std.testing.expectEqual(ticket, observed.observe.ticket);
    try std.testing.expectEqual(Effect.expired, owner.complete(observed, start + 20 * 1_000_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded } }));
    try std.testing.expect(owner.opportunity(start + 21 * 1_000_000_000, false) == .none);
}
