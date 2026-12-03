const std = @import("std");

/// An h2 Connection's lifecycle. `next` is its one decision table; null means the event is illegal there.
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

/// What a session read on a connection, as far as its lifecycle is concerned.
pub const Report = struct { settings: bool, drain: bool };

/// The lifecycle after one session report. SETTINGS readies an awaiting
/// connection, then a drain stops a ready one taking new streams; both in one
/// read apply in that order, so a connection told both never takes a stream.
pub fn afterReport(state: State, report: Report) State {
    var now = state;
    if (report.settings) now = next(now, .ready) orelse now;
    if (report.drain) now = next(now, .drain) orelse now;
    return now;
}

test "EXR-116 an h2 connection moves through its lifecycle only by its table" {
    const States = @typeInfo(State).@"enum".field_names.len;
    const Row = struct { event: Event, want: [States]?State };
    // Columns follow State declaration order: free, resolving, connecting, tunneling,
    // handshaking, verifying, awaiting_settings, ready, draining.
    const rows = [_]Row{
        .{ .event = .resolve, .want = .{ .resolving, null, null, null, null, null, null, null, null } },
        .{ .event = .connect, .want = .{ .connecting, .connecting, .connecting, null, null, null, null, null, null } },
        .{ .event = .tunnel, .want = .{ null, null, .tunneling, null, null, null, null, null, null } },
        .{ .event = .handshake, .want = .{ null, null, .handshaking, .handshaking, null, null, null, null, null } },
        .{ .event = .verify, .want = .{ null, null, null, null, .verifying, null, null, null, null } },
        .{ .event = .await_settings, .want = .{ null, null, .awaiting_settings, null, .awaiting_settings, .awaiting_settings, null, null, null } },
        .{ .event = .ready, .want = .{ null, null, null, null, null, null, .ready, null, null } },
        .{ .event = .drain, .want = .{ null, null, null, null, null, null, null, .draining, .draining } },
    };
    try std.testing.expectEqual(@typeInfo(Event).@"enum".field_names.len, rows.len);
    for (std.enums.values(Event)) |event| {
        var listed = false;
        for (rows) |row| listed = listed or row.event == event;
        try std.testing.expect(listed);
    }
    for (rows) |row| {
        for (std.enums.values(State)) |from| {
            try std.testing.expectEqual(row.want[@backingInt(from)], next(from, row.event));
        }
    }
}

test "EXR-123 a session report moves the lifecycle by one table: SETTINGS readies, then a drain stops new streams" {
    const States = @typeInfo(State).@"enum".field_names.len;
    const Row = struct { report: Report, want: [States]State };
    // Columns follow State declaration order: free, resolving, connecting, tunneling,
    // handshaking, verifying, awaiting_settings, ready, draining.
    const rows = [_]Row{
        .{ .report = .{ .settings = false, .drain = false }, .want = .{ .free, .resolving, .connecting, .tunneling, .handshaking, .verifying, .awaiting_settings, .ready, .draining } },
        .{ .report = .{ .settings = true, .drain = false }, .want = .{ .free, .resolving, .connecting, .tunneling, .handshaking, .verifying, .ready, .ready, .draining } },
        .{ .report = .{ .settings = false, .drain = true }, .want = .{ .free, .resolving, .connecting, .tunneling, .handshaking, .verifying, .awaiting_settings, .draining, .draining } },
        .{ .report = .{ .settings = true, .drain = true }, .want = .{ .free, .resolving, .connecting, .tunneling, .handshaking, .verifying, .draining, .draining, .draining } },
    };
    for (rows) |row| {
        for (std.enums.values(State)) |from| {
            try std.testing.expectEqual(row.want[@backingInt(from)], afterReport(from, row.report));
        }
    }
}
