const std = @import("std");

pub const State = enum(u8) { free = 0, resolving, connecting, tunneling, handshaking, verifying, awaiting_settings, ready, draining };

pub const Event = enum { resolve, connect, tunnel, handshake, verify, await_settings, ready, drain };

pub fn next(state: State, event: Event) ?State {
    return switch (event) {
        .resolve => if (state == .free) .resolving else null,
        .connect => switch (state) {
            .free, .resolving, .connecting => .connecting,
            else => null,
        },
        .tunnel => if (state == .connecting) .tunneling else null,
        .handshake => switch (state) {
            .connecting, .tunneling => .handshaking,
            else => null,
        },
        .verify => if (state == .handshaking) .verifying else null,
        .await_settings => switch (state) {
            .connecting, .handshaking, .verifying => .awaiting_settings,
            else => null,
        },
        .ready => if (state == .awaiting_settings) .ready else null,
        .drain => switch (state) {
            .ready, .draining => .draining,
            else => null,
        },
    };
}

pub const Report = struct { settings: bool, drain: bool };

pub fn afterReport(state: State, report: Report) State {
    var now = state;
    if (report.settings) now = next(now, .ready) orelse now;
    if (report.drain) now = next(now, .drain) orelse now;
    return now;
}

pub const Upkeep = enum { none, close, liveness };

pub fn upkeep(state: State, in_flight: u32) Upkeep {
    return switch (state) {
        .ready => .liveness,
        .draining => if (in_flight == 0) .close else .liveness,
        .free, .resolving, .connecting, .tunneling, .handshaking, .verifying, .awaiting_settings => .none,
    };
}

pub fn reclaimable(state: State, in_flight: u32) bool {
    return in_flight == 0 and (state == .ready or state == .draining);
}

test "EXR-116 an h2 connection moves through its lifecycle only by its table" {
    const Row = struct { event: Event, to: std.enums.EnumFieldStruct(State, ?State, @as(?State, null)) };
    const rows = [_]Row{
        .{ .event = .resolve, .to = .{ .free = .resolving } },
        .{ .event = .connect, .to = .{ .free = .connecting, .resolving = .connecting, .connecting = .connecting } },
        .{ .event = .tunnel, .to = .{ .connecting = .tunneling } },
        .{ .event = .handshake, .to = .{ .connecting = .handshaking, .tunneling = .handshaking } },
        .{ .event = .verify, .to = .{ .handshaking = .verifying } },
        .{ .event = .await_settings, .to = .{ .connecting = .awaiting_settings, .handshaking = .awaiting_settings, .verifying = .awaiting_settings } },
        .{ .event = .ready, .to = .{ .awaiting_settings = .ready } },
        .{ .event = .drain, .to = .{ .ready = .draining, .draining = .draining } },
    };
    try std.testing.expectEqual(@typeInfo(Event).@"enum".field_names.len, rows.len);
    for (std.enums.values(Event)) |event| {
        var listed = false;
        for (rows) |row| listed = listed or row.event == event;
        try std.testing.expect(listed);
    }
    for (rows) |row| {
        const to = std.enums.EnumArray(State, ?State).initDefault(@as(?State, null), row.to);
        for (std.enums.values(State)) |from| {
            try std.testing.expectEqual(to.get(from), next(from, row.event));
        }
    }
}

test "EXR-123 a session report moves the lifecycle by one table: SETTINGS readies, then a drain stops new streams" {
    const Row = struct { report: Report, to: std.enums.EnumFieldStruct(State, ?State, @as(?State, null)) };
    const rows = [_]Row{
        .{ .report = .{ .settings = false, .drain = false }, .to = .{} },
        .{ .report = .{ .settings = true, .drain = false }, .to = .{ .awaiting_settings = .ready } },
        .{ .report = .{ .settings = false, .drain = true }, .to = .{ .ready = .draining } },
        .{ .report = .{ .settings = true, .drain = true }, .to = .{ .awaiting_settings = .draining, .ready = .draining } },
    };
    for (rows) |row| {
        const to = std.enums.EnumArray(State, ?State).initDefault(@as(?State, null), row.to);
        for (std.enums.values(State)) |from| {
            try std.testing.expectEqual(to.get(from) orelse from, afterReport(from, row.report));
        }
    }
}

test "only a live connection is kept alive or reclaimed, and a draining one closes once nothing is in flight" {
    const Row = struct { state: State, idle: Upkeep, busy: Upkeep, reclaimable: bool };
    const rows = [_]Row{
        .{ .state = .free, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .resolving, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .connecting, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .tunneling, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .handshaking, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .verifying, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .awaiting_settings, .idle = .none, .busy = .none, .reclaimable = false },
        .{ .state = .ready, .idle = .liveness, .busy = .liveness, .reclaimable = true },
        .{ .state = .draining, .idle = .close, .busy = .liveness, .reclaimable = true },
    };
    try std.testing.expectEqual(@typeInfo(State).@"enum".field_names.len, rows.len);
    for (rows) |row| {
        try std.testing.expectEqual(row.idle, upkeep(row.state, 0));
        try std.testing.expectEqual(row.busy, upkeep(row.state, 1));
        try std.testing.expectEqual(row.busy, upkeep(row.state, std.math.maxInt(u32)));
        try std.testing.expectEqual(row.reclaimable, reclaimable(row.state, 0));
        try std.testing.expect(!reclaimable(row.state, 1));
    }
}
