const std = @import("std");

pub const refused_step_ns: u64 = 25_000_000;

pub const Process = struct {
    pid: c_int,
    started: u64,

    pub fn confirm(self: Process, pid: c_int, started: ?u64) error{HostPeerPidMismatch}!void {
        const generation = started orelse return error.HostPeerPidMismatch;
        if (pid != self.pid or generation != self.started) return error.HostPeerPidMismatch;
    }
};

pub fn servesHost(argv: []const []const u8) bool {
    return argv.len >= 3 and std.mem.eql(u8, argv[1], "host") and std.mem.eql(u8, argv[2], "serve");
}

pub fn serveStore(directory: ?[]const u8) error{ HostServeStoreMissing, HostServeStoreRelative }![]const u8 {
    const named = directory orelse return error.HostServeStoreMissing;
    if (!std.fs.path.isAbsolute(named)) return error.HostServeStoreRelative;
    return named;
}

pub const ConnectFailure = union(enum) { pause_ns: u64, unanswered, failed };

pub fn connectFailure(err: anyerror, remaining_ns: i128) ConnectFailure {
    if (err == error.ConnectionRefused and remaining_ns > 0) return .{ .pause_ns = @intCast(@min(remaining_ns, refused_step_ns)) };
    if (err == error.ConnectionRefused or err == error.FileNotFound) return .unanswered;
    return .failed;
}

test "only a process named `host serve` is a serving Host" {
    const Case = struct { argv: []const []const u8, want: bool };
    const cases = [_]Case{
        .{ .argv = &.{ "rui", "host", "serve" }, .want = true },
        .{ .argv = &.{ "/opt/rui", "host", "serve", "--store", "/s" }, .want = true },
        .{ .argv = &.{}, .want = false },
        .{ .argv = &.{"rui"}, .want = false },
        .{ .argv = &.{ "rui", "host" }, .want = false },
        .{ .argv = &.{ "rui", "host", "status" }, .want = false },
        .{ .argv = &.{ "rui", "serve", "host" }, .want = false },
        .{ .argv = &.{ "rui", "Host", "serve" }, .want = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, servesHost(case.argv));
}

test "a serving Host must name an absolute Store" {
    const Case = struct { directory: ?[]const u8, want: error{ HostServeStoreMissing, HostServeStoreRelative }![]const u8 };
    const cases = [_]Case{
        .{ .directory = null, .want = error.HostServeStoreMissing },
        .{ .directory = "", .want = error.HostServeStoreRelative },
        .{ .directory = "store", .want = error.HostServeStoreRelative },
        .{ .directory = "./store", .want = error.HostServeStoreRelative },
        .{ .directory = "/", .want = "/" },
        .{ .directory = "/home/a/store", .want = "/home/a/store" },
    };
    for (cases) |case| {
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, try serveStore(case.directory));
        } else |err| try std.testing.expectError(err, serveStore(case.directory));
    }
}

test "the Host that answers is the process seen only with the same pid and start" {
    const seen: Process = .{ .pid = 42, .started = 7 };
    const Case = struct { pid: c_int, started: ?u64, matches: bool };
    const cases = [_]Case{
        .{ .pid = 42, .started = 7, .matches = true },
        .{ .pid = 43, .started = 7, .matches = false },
        .{ .pid = 42, .started = 8, .matches = false },
        .{ .pid = 42, .started = null, .matches = false },
        .{ .pid = 43, .started = null, .matches = false },
    };
    for (cases) |case| {
        if (case.matches) {
            try seen.confirm(case.pid, case.started);
        } else try std.testing.expectError(error.HostPeerPidMismatch, seen.confirm(case.pid, case.started));
    }
}

test "a refused connect pauses in steps while its window lasts; refused or missing means no Host answered" {
    const Case = struct { err: anyerror, remaining_ns: i128, want: ConnectFailure };
    const cases = [_]Case{
        .{ .err = error.ConnectionRefused, .remaining_ns = 100_000_000, .want = .{ .pause_ns = refused_step_ns } },
        .{ .err = error.ConnectionRefused, .remaining_ns = refused_step_ns, .want = .{ .pause_ns = refused_step_ns } },
        .{ .err = error.ConnectionRefused, .remaining_ns = 1, .want = .{ .pause_ns = 1 } },
        .{ .err = error.ConnectionRefused, .remaining_ns = 0, .want = .unanswered },
        .{ .err = error.ConnectionRefused, .remaining_ns = -5, .want = .unanswered },
        .{ .err = error.FileNotFound, .remaining_ns = 100_000_000, .want = .unanswered },
        .{ .err = error.FileNotFound, .remaining_ns = 0, .want = .unanswered },
        .{ .err = error.TransferInactive, .remaining_ns = 100_000_000, .want = .failed },
        .{ .err = error.AccessDenied, .remaining_ns = 0, .want = .failed },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, connectFailure(case.err, case.remaining_ns));
}
