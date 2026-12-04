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
    received: struct { ticket: Ticket, status: protocol.ModelRefreshStatus, cause: protocol.ModelRefreshCause },
    failed,
};

/// What the last finished refresh of one connection found. The picker ignores it; Settings' Check access reads it.
pub const Outcome = struct {
    name: connection.Name,
    found: union(enum) {
        /// The Host read the connection's model list.
        reachable,
        /// The connection has no live model list, so there was nothing to read.
        unlisted,
        /// The Host could not read it, and why.
        failed: protocol.ModelRefreshCause,
        /// The Host did not answer in time, so nothing is known about the connection.
        unanswered,
    },
};
pub const Effect = enum { retain, install, expired };
pub const Read = struct { serial: u64 };

/// What Settings shows beside one connection: nothing yet, a check in progress, or the last finished one.
pub const Check = union(enum) { idle, checking, done: @FieldType(Outcome, "found") };

/// Owns the one refresh admission and its read-only observations.
pub const State = struct {
    serial: u64 = 0,
    waiting: ?struct { attempt: Attempt, ticket: Ticket, due: i128 } = null,
    active: ?Attempt = null,
    pending: ?connection.Name = null,
    issued: ?Work = null,
    outcome: ?Outcome = null,

    pub fn move(self: *State, name: connection.Name) void {
        if (self.outcome) |last| if (last.name.eql(name)) {
            self.outcome = null;
        };
        self.serial +%= 1;
        self.pending = name;
        self.active = null;
        self.waiting = null;
        self.issued = null;
    }

    /// A refresh of this connection is asked for or running.
    pub fn checking(self: *const State, name: connection.Name) bool {
        if (self.pending) |asked| if (asked.eql(name)) return true;
        const attempt = self.active orelse return false;
        return attempt.name.eql(name);
    }

    pub fn check(self: *const State, name: connection.Name) Check {
        if (self.checking(name)) return .checking;
        const last = self.outcome orelse return .idle;
        return if (last.name.eql(name)) .{ .done = last.found } else .idle;
    }

    fn found(self: *State, attempt: Attempt, what: @FieldType(Outcome, "found")) void {
        self.outcome = .{ .name = attempt.name, .found = what };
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
                self.found(attempt, .unanswered);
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
            self.found(waiting.attempt, .unanswered);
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
                self.found(attempt, .unanswered);
                self.active = null;
                self.waiting = null;
                return .expired;
            }
            return .retain;
        }
        if (reply == .failed) {
            self.found(attempt, .unanswered);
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
                self.found(attempt, .reachable);
                self.active = null;
                return .install;
            },
            .unlisted => {
                self.found(attempt, .unlisted);
                self.active = null;
                return .install;
            },
            .failed => {
                self.found(attempt, .{ .failed = result.cause });
                self.active = null;
                return .retain;
            },
            .superseded, .unknown, .stale_instance => {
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
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = first }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending, .cause = .none } }));
    try std.testing.expect(state.opportunity(200 * 1_000_000, true) == .none);
    const observation = state.opportunity(200 * 1_000_000, false).work.observe;
    try std.testing.expectEqual(ticket.generation, observation.ticket.generation);
    state.move(name);
    const second = state.opportunity(300 * 1_000_000, false).work.begin;
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = first }, 400 * 1_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } }));
    try std.testing.expectEqual(Effect.install, state.complete(.{ .begin = second }, 400 * 1_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } }));
    state.move(name);
    const third = state.opportunity(0, false).work.begin;
    _ = state.complete(.{ .begin = third }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending, .cause = .none } });
    try std.testing.expect(state.opportunity(third.attempt.deadline, false) == .expired);
    state.move(name);
    const in_flight = state.opportunity(0, false).work.begin;
    try std.testing.expectEqual(Effect.expired, state.complete(.{ .begin = in_flight }, in_flight.attempt.deadline, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } }));
    try std.testing.expect(state.opportunity(in_flight.attempt.deadline + 1, false) == .none);
    state.move(name);
    const mismatched = state.opportunity(0, false).work.begin;
    _ = state.complete(.{ .begin = mismatched }, 1, host, .{ .received = .{ .ticket = ticket, .status = .pending, .cause = .none } });
    const next = state.opportunity(200 * 1_000_000, false).work;
    try std.testing.expectEqual(Effect.retain, state.complete(next, 201 * 1_000_000, host, .{ .received = .{ .ticket = .{ .instance = host, .generation = 5 }, .status = .succeeded, .cause = .none } }));
    try std.testing.expect(state.opportunity(202 * 1_000_000, false) == .none);
    state.move(name);
    const fourth = state.opportunity(0, false).work.begin;
    state.depart();
    try std.testing.expectEqual(Effect.retain, state.complete(.{ .begin = fourth }, 1, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } }));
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
    try std.testing.expectEqual(Effect.retain, owner.complete(first, start + 1, host, .{ .received = .{ .ticket = ticket, .status = .pending, .cause = .none } }));
    const observed_at = start + 19 * 1_000_000_000;
    const observed = owner.opportunity(observed_at, false).work;
    try std.testing.expectEqual(start + 20 * 1_000_000_000, observed.observe.call_deadline);
    try std.testing.expectEqual(ticket, observed.observe.ticket);
    try std.testing.expectEqual(Effect.expired, owner.complete(observed, start + 20 * 1_000_000_000, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } }));
    try std.testing.expect(owner.opportunity(start + 21 * 1_000_000_000, false) == .none);
}

test "a refresh records what it found for the connection it asked about, and a new ask clears it" {
    var state: State = .{};
    const host: protocol.InstanceId = @splat(1);
    const ticket: Ticket = .{ .instance = host, .generation = 1 };
    const work_name = connection.Name.parse("work").?;
    const home_name = connection.Name.parse("home").?;
    const Case = struct { status: protocol.ModelRefreshStatus, cause: protocol.ModelRefreshCause, found: ?@FieldType(Outcome, "found") };
    const cases = [_]Case{
        .{ .status = .succeeded, .cause = .none, .found = .reachable },
        .{ .status = .unlisted, .cause = .none, .found = .unlisted },
        .{ .status = .failed, .cause = .unauthorized, .found = .{ .failed = .unauthorized } },
        .{ .status = .failed, .cause = .no_answer, .found = .{ .failed = .no_answer } },
        .{ .status = .superseded, .cause = .none, .found = null },
        .{ .status = .unknown, .cause = .none, .found = null },
        .{ .status = .stale_instance, .cause = .none, .found = null },
    };
    for (cases) |case| {
        state.move(work_name);
        try std.testing.expect(state.checking(work_name) and !state.checking(home_name));
        try std.testing.expectEqual(Check.checking, state.check(work_name));
        try std.testing.expectEqual(Check.idle, state.check(home_name));
        try std.testing.expect(state.outcome == null);
        const issued = state.opportunity(0, false).work;
        try std.testing.expect(state.checking(work_name));
        _ = state.complete(issued, 1, host, .{ .received = .{ .ticket = ticket, .status = case.status, .cause = case.cause } });
        try std.testing.expect(!state.checking(work_name));
        if (case.found) |want| {
            try std.testing.expectEqualDeep(Outcome{ .name = work_name, .found = want }, state.outcome.?);
            try std.testing.expectEqualDeep(Check{ .done = want }, state.check(work_name));
            try std.testing.expectEqual(Check.idle, state.check(home_name));
        } else {
            try std.testing.expect(state.outcome == null);
            try std.testing.expectEqual(Check.idle, state.check(work_name));
        }
    }
    state.move(work_name);
    _ = state.complete(state.opportunity(0, false).work, 1, host, .{ .received = .{ .ticket = ticket, .status = .succeeded, .cause = .none } });
    state.move(home_name);
    try std.testing.expect(state.outcome != null and state.outcome.?.name.eql(work_name));
    state.move(work_name);
    try std.testing.expect(state.outcome == null);
    const unanswered = state.opportunity(0, false).work;
    _ = state.complete(unanswered, 1, host, .failed);
    try std.testing.expectEqualDeep(Outcome{ .name = work_name, .found = .unanswered }, state.outcome.?);
    state.move(work_name);
    _ = state.opportunity(0, false);
    try std.testing.expect(state.opportunity(20 * 1_000_000_000, false) == .expired);
    try std.testing.expectEqualDeep(Outcome{ .name = work_name, .found = .unanswered }, state.outcome.?);
}
