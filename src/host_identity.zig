const std = @import("std");

extern "c" fn rui_host_peer_pid(socket: c_int, pid: *c_int) c_int;
extern "c" fn rui_process_generation(pid: c_int, started: *c_ulonglong) c_int;
extern "c" fn rui_process_retired(pid: c_int, started: c_ulonglong, retired: *c_int) c_int;
extern "c" fn rui_process_footprint(pid: c_int, bytes: *c_ulonglong) c_int;
extern "c" fn rui_process_children(pid: c_int, pids: [*]c_int, cap: usize, count: *usize) c_int;
extern "c" fn rui_process_snapshot(pid: c_int, exe: [*]u8, exe_cap: usize, data: [*]u8, cap: usize, length: *usize, argc: *usize, env_offset: *usize, started: *c_ulonglong) c_int;

const executable_capacity = 4096;
const data_capacity = 2 * 1024 * 1024;

pub const Snapshot = struct {
    pid: c_int,
    started: u64,
    executable: []const u8,
    argv: []const []const u8,
    environment: []const []const u8,
    storage: []u8,
    entries: [][]const u8,

    pub fn sameProcess(self: *const Snapshot, other: *const Snapshot) bool {
        return self.pid == other.pid and self.started == other.started;
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        @import("secret_value.zig").wipeAndFree(allocator, self.storage, .fromByteUnits(@alignOf(u8)), @returnAddress());
        self.* = undefined;
    }
};

test "a snapshot names the same process only when its pid and its start both match" {
    const Row = struct { pid: c_int, started: u64, want: bool };
    for ([_]Row{
        .{ .pid = 41, .started = 7, .want = true },
        .{ .pid = 42, .started = 7, .want = false },
        .{ .pid = 41, .started = 8, .want = false },
        .{ .pid = 42, .started = 8, .want = false },
    }) |row| {
        const stopped: Snapshot = .{ .pid = 41, .started = 7, .executable = "", .argv = &.{}, .environment = &.{}, .storage = &.{}, .entries = &.{} };
        const seen: Snapshot = .{ .pid = row.pid, .started = row.started, .executable = "/other", .argv = &.{}, .environment = &.{}, .storage = &.{}, .entries = &.{} };
        try std.testing.expectEqual(row.want, seen.sameProcess(&stopped));
    }
}

pub fn generation(pid: c_int) !u64 {
    var started: c_ulonglong = 0;
    if (rui_process_generation(pid, &started) != 0 or started == 0) return error.HostProcessSnapshotUnavailable;
    return started;
}

pub fn retired(pid: c_int, started: u64) !bool {
    var reading: c_int = 0;
    if (rui_process_retired(pid, started, &reading) != 0) return error.HostProcessSnapshotUnavailable;
    return reading != 0;
}

pub const Processes = struct {
    pub fn footprint(_: *Processes, pid: i32) ?u64 {
        var bytes: c_ulonglong = 0;
        return if (rui_process_footprint(pid, &bytes) == 0) bytes else null;
    }

    pub fn children(_: *Processes, pid: i32, buffer: []i32) ?[]const i32 {
        var count: usize = 0;
        return if (rui_process_children(pid, buffer.ptr, buffer.len, &count) == 0) buffer[0..count] else null;
    }
};

pub fn peer(fd: c_int) !c_int {
    var pid: c_int = 0;
    if (rui_host_peer_pid(fd, &pid) != 0 or pid <= 0) return error.HostPeerIdentityUnavailable;
    return pid;
}

pub fn snapshot(allocator: std.mem.Allocator, pid: c_int) !Snapshot {
    const storage = try allocator.alloc(u8, executable_capacity + data_capacity);
    errdefer {
        std.crypto.secureZero(u8, storage);
        allocator.free(storage);
    }
    const exe = storage[0..executable_capacity];
    const data = storage[executable_capacity..];
    var length: usize = 0;
    var argc: usize = 0;
    var env_offset: usize = 0;
    var started: c_ulonglong = 0;
    if (rui_process_snapshot(pid, exe.ptr, exe.len, data.ptr, data.len, &length, &argc, &env_offset, &started) != 0)
        return error.HostProcessSnapshotUnavailable;
    const exe_end = std.mem.indexOfScalar(u8, exe, 0) orelse return error.InvalidHostProcessSnapshot;
    if (exe_end == 0 or exe[0] != '/' or started == 0 or length > data.len or env_offset > length or argc == 0)
        return error.InvalidHostProcessSnapshot;
    return decode(allocator, storage, pid, started, exe[0..exe_end], data[0..length], argc, env_offset);
}

fn decode(allocator: std.mem.Allocator, storage: []u8, pid: c_int, started: u64, executable: []const u8, data: []const u8, argc: usize, env_offset: usize) !Snapshot {
    if (env_offset > data.len or env_offset == 0 or data[env_offset - 1] != 0 or
        (data.len != 0 and data[data.len - 1] != 0) or
        std.mem.count(u8, data[0..env_offset], "\x00") != argc)
        return error.InvalidHostProcessSnapshot;
    const count = std.mem.count(u8, data, "\x00");
    const entries = try allocator.alloc([]const u8, count);
    errdefer allocator.free(entries);
    var cursor: usize = 0;
    for (entries, 0..) |*entry, index| {
        const end = std.mem.indexOfScalarPos(u8, data, cursor, 0) orelse return error.InvalidHostProcessSnapshot;
        entry.* = data[cursor..end];
        if (index >= argc) {
            const equals = std.mem.indexOfScalar(u8, entry.*, '=') orelse return error.InvalidHostProcessSnapshot;
            if (equals == 0) return error.InvalidHostProcessSnapshot;
        }
        cursor = end + 1;
    }
    return .{
        .pid = pid,
        .started = started,
        .executable = executable,
        .argv = entries[0..argc],
        .environment = entries[argc..],
        .storage = storage,
        .entries = entries,
    };
}

test "host identity rejects absent process and invalid peer without reading launch data" {
    try std.testing.expectError(error.HostPeerIdentityUnavailable, peer(-1));
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, generation(-1));
    var started: c_ulonglong = 99;
    try std.testing.expect(rui_process_generation(-1, &started) != 0);
    try std.testing.expectEqual(@as(c_ulonglong, 0), started);
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, snapshot(std.testing.allocator, -1));
}

test "the live process table reads this process's memory and a child it starts" {
    var processes: Processes = .{};
    const self = std.c.getpid();
    try std.testing.expect(processes.footprint(self).? > 0);
    try std.testing.expectEqual(null, processes.footprint(-1));
    var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "30" } });
    defer {
        child.kill(std.testing.io);
    }
    var buffer: [64]i32 = undefined;
    const listed = processes.children(self, &buffer).?;
    try std.testing.expect(std.mem.indexOfScalar(i32, listed, child.id.?) != null);
    try std.testing.expect(processes.footprint(child.id.?) != null);
    const memory = @import("process_memory.zig").read(&processes, self, self);
    try std.testing.expect(memory.tools != null and memory.rui > 0);
}

test "host identity decoder preserves synthetic empty args and private environment" {
    const allocator = std.testing.allocator;
    const data = "rui\x00\x00host\x00PRIVATE=synthetic-only\x00EMPTY=\x00";
    const storage = try allocator.dupe(u8, data);
    var result = try decode(allocator, storage, 123, 456, "/synthetic/rui", storage, 3, 10);
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), result.argv.len);
    try std.testing.expectEqualStrings("", result.argv[1]);
    try std.testing.expectEqualStrings("PRIVATE=synthetic-only", result.environment[0]);
    try std.testing.expectEqualStrings("EMPTY=", result.environment[1]);
}

test "host identity deinit wipes private bytes before allocator reclamation" {
    var memory: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const allocator = fixed.allocator();
    const storage = try allocator.dupe(u8, "rui\x00PRIVATE=synthetic-only\x00");
    const private_bytes = storage;
    var value = try decode(allocator, storage, 1, 1, "/rui", storage, 1, 4);
    value.deinit(allocator);
    for (private_bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "host identity decoder refuses truncated and malformed synthetic records" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "rui", "rui\x00NAME=unterminated", "rui\x00=bad\x00", "rui\x00bad\x00" }) |data| {
        try std.testing.expectError(error.InvalidHostProcessSnapshot, decode(allocator, &.{}, 1, 1, "/rui", data, 1, 4));
    }
    try std.testing.expectError(error.InvalidHostProcessSnapshot, decode(allocator, &.{}, 1, 1, "/rui", "rui\x00", 2, 4));
}

test "host identity native snapshot observes only a gated synthetic child" {
    // The child runs only this selected test, with a synthetic-only env. Its
    // gate avoids protected system binaries: Darwin intentionally
    // hides the environment of SIP-restricted executables such as /bin/sh.
    if (std.c.getenv("RUI_IDENTITY_FIXTURE")) |marker| {
        if (std.mem.eql(u8, std.mem.span(marker), "synthetic-only")) {
            if (std.c.write(1, "R", 1) != 1) std.c._exit(1);
            var release: [1]u8 = undefined;
            if (std.c.read(0, &release, 1) != 0) std.c._exit(1);
            std.c._exit(0);
        }
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    try environment.put("RUI_IDENTITY_FIXTURE", "synthetic-only");
    const self_executable = try @import("self_executable.zig").path(io);
    const argv: []const []const u8 = &.{ self_executable, "--listen=-" };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &environment,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer if (child.id != null) {
        if (child.stdin) |input| input.close(io);
        child.stdin = null;
        _ = child.wait(io) catch {};
    };
    var read_buffer: [256]u8 = undefined;
    var write_buffer: [64]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &read_buffer);
    var writer = child.stdin.?.writerStreaming(io, &write_buffer);
    const protocol: std.zig.Client = .{ .in = &reader.interface, .out = &writer.interface };
    const hello = try protocol.receiveMessage();
    try std.testing.expectEqual(std.zig.Server.Message.Tag.zig_version, hello.tag);
    try reader.interface.discardAll(hello.bytes_len);
    const test_index: u32 = for (@import("builtin").test_functions, 0..) |test_function, index| {
        if (std.mem.endsWith(u8, test_function.name, "test.host identity native snapshot observes only a gated synthetic child")) break @intCast(index);
    } else return error.IdentityFixtureTestMissing;
    try protocol.serveRunTest(test_index);
    const entered = try protocol.receiveMessage();
    try std.testing.expectEqual(std.zig.Server.Message.Tag.test_started, entered.tag);
    try std.testing.expectEqual(@as(u32, 0), entered.bytes_len);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.interface.takeByte());
    const before_generation = try generation(child.id.?);
    var first = try snapshot(allocator, child.id.?);
    defer first.deinit(allocator);
    var second = try snapshot(allocator, child.id.?);
    defer second.deinit(allocator);
    try std.testing.expectEqual(child.id.?, first.pid);
    try std.testing.expect(first.started != 0);
    try std.testing.expectEqual(before_generation, first.started);
    try std.testing.expectEqual(first.started, try generation(child.id.?));
    try std.testing.expectEqual(first.started, second.started);
    try std.testing.expectEqualStrings(first.executable, second.executable);
    try std.testing.expectEqual(@as(usize, 2), first.argv.len);
    for (argv, first.argv) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    var marker = false;
    for (first.environment) |entry| {
        if (std.mem.eql(u8, entry, "RUI_IDENTITY_FIXTURE=synthetic-only")) marker = true;
    }
    try std.testing.expect(marker);

    var exe: [4096]u8 = undefined;
    var data: [1]u8 = .{255};
    var length: usize = 99;
    var argc: usize = 99;
    var env_offset: usize = 99;
    var started: c_ulonglong = 99;
    try std.testing.expect(rui_process_snapshot(child.id.?, &exe, exe.len, &data, data.len, &length, &argc, &env_offset, &started) != 0);
    try std.testing.expectEqual(@as(u8, 0), data[0]);
    try std.testing.expectEqual(@as(usize, 0), length);
    try std.testing.expectEqual(@as(c_ulonglong, 0), started);
    const exited_pid = child.id.?;
    child.stdin.?.close(io);
    child.stdin = null;
    try std.testing.expect((try child.wait(io)).success());
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, snapshot(allocator, exited_pid));
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, generation(exited_pid));
}

test "a Host process is retired only once it exits, is reaped, or its PID is reused" {
    const poll = @import("test_poll");
    const phase_timeout: std.Io.Duration = .fromSeconds(5);
    const io = std.testing.io;
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, retired(-1, 1));
    try std.testing.expectError(error.HostProcessSnapshotUnavailable, retired(1, 0));
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "printf R; read gate" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.interface.takeByte());
    const pid = child.id.?;
    const started = try generation(pid);
    try std.testing.expect(!try retired(pid, started));
    try std.testing.expect(try retired(pid, started +% 1));
    child.stdin.?.close(io);
    child.stdin = null;
    const Wait = struct {
        pid: c_int,
        started: u64,
        fn ready(self: *@This()) !bool {
            return retired(self.pid, self.started);
        }
    };
    const exit_deadline = poll.after(io, phase_timeout);
    var wait: Wait = .{ .pid = pid, .started = started };
    try poll.waitUntil(io, exit_deadline, &wait, Wait.ready);
    _ = try child.wait(io);
    try std.testing.expect(try retired(pid, started));
}

test "host identity native Unix peer is same effective user and actual process" {
    var pair: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    try std.testing.expectEqual(std.c.getpid(), try peer(pair[0]));
    try std.testing.expectEqual(std.c.getpid(), try peer(pair[1]));
}

pub fn matchesLaunch(pid: c_int, started: u64, observed: *const Snapshot, executable: []const u8) bool {
    return pid > 0 and started != 0 and observed.pid == pid and observed.started == started and std.mem.eql(u8, observed.executable, executable);
}
