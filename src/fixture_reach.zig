const std = @import("std");
const pages = @import("os/pages.zig");

const prefix = @import("build_options").fixture_reach_prefix;

const Sections = struct {
    extern const __start___sancov_cntrs: u8;
    extern const __stop___sancov_cntrs: u8;
};

pub const Recording = struct {
    stop: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    pub fn start(self: *Recording, io: std.Io) !void {
        if (comptime prefix.len == 0) return;
        const count = @intFromPtr(&Sections.__stop___sancov_cntrs) - @intFromPtr(&Sections.__start___sancov_cntrs);
        const counters: [*]const volatile u8 = @ptrCast(&Sections.__start___sancov_cntrs);
        errdefer std.log.err("fixture reach setup failed", .{});
        self.thread = try Snapshot.spawn(io, prefix, counters[0..count], &self.stop);
    }

    pub fn finish(self: *Recording, io: std.Io) void {
        if (comptime prefix.len == 0) return;
        self.stop.set(io);
        self.thread.join();
    }
};

fn invalidate(io: std.Io, file_prefix: []const u8) !void {
    const directory = std.fs.path.dirname(file_prefix) orelse ".";
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/recording-status/ok", .{directory});
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, path) catch |err| {
        if (err != error.FileNotFound) return err;
        cwd.createDir(io, std.fs.path.dirname(path).?, .default_dir) catch |create_err| {
            if (create_err != error.PathAlreadyExists) return create_err;
        };
    };
}

const Snapshot = struct {
    mapped: []align(std.heap.page_size_min) u8,
    counters: []const volatile u8,

    fn spawn(io: std.Io, file_prefix: []const u8, counters: []const volatile u8, stop: *std.Io.Event) !std.Thread {
        errdefer invalidate(io, file_prefix) catch |err| std.log.err("could not mark fixture reach incomplete: {t}", .{err});
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}{d}.pcs", .{ file_prefix, std.c.getpid() });
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .permissions = .fromMode(0o644) });
        defer file.close(io);
        try file.setLength(io, counters.len);
        const mapped = try pages.mapWritable(io, file, counters.len);
        errdefer pages.unmapReadOnly(mapped);
        const snapshot: Snapshot = .{ .mapped = mapped, .counters = counters };
        return std.Thread.spawn(.{}, run, .{ snapshot, io, stop });
    }

    fn run(self: Snapshot, io: std.Io, stop: *std.Io.Event) void {
        defer pages.unmapReadOnly(self.mapped);
        var mask = std.posix.sigfillset();
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &mask, null);
        sample(io, stop, self);
    }

    fn copy(self: Snapshot) void {
        for (self.mapped, self.counters) |*byte, counter| byte.* = counter;
    }
};

fn sample(io: std.Io, stop: *std.Io.Event, record: anytype) void {
    while (!stop.isSet()) {
        record.copy();
        stop.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch continue;
    }
    record.copy();
}

test "a recording failure before the first file invalidates the fixture" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "recording-status", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "recording-status/ok", .data = "" });
    var too_long: [std.fs.max_path_bytes]u8 = undefined;
    const end = try tmp.dir.realPath(io, &too_long);
    too_long[end] = '/';
    @memset(too_long[end + 1 ..], 'x');
    var stop: std.Io.Event = .unset;
    try std.testing.expectError(error.NoSpaceLeft, Snapshot.spawn(io, &too_long, &.{0}, &stop));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "recording-status/ok", .{}));
}

test "a stop during a periodic sample retains the edge reached at shutdown" {
    const Probe = struct {
        stop: std.Io.Event = .unset,
        edge: u8 = 0,
        recorded: u8 = 0,

        fn copy(self: *@This()) void {
            const before = self.edge;
            self.edge = 1;
            self.stop.set(std.testing.io);
            self.recorded = before;
        }
    };
    var probe: Probe = .{};
    sample(std.testing.io, &probe.stop, &probe);
    try std.testing.expectEqual(@as(u8, 1), probe.recorded);
}
