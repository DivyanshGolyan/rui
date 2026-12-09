const std = @import("std");
const stderr = @import("stderr.zig");
const c = @import("posix");

const Self = @This();
pub const default_cap_bytes: u64 = 128 * 1024 * 1024;
const max_files = 16;
const max_record_bytes = 4096;

io: std.Io,
dir: std.Io.Dir,
file: ?std.Io.File = null,
ring: Ring,
failure: ?anyerror = null,

pub noinline fn open(io: std.Io, store_dir: std.Io.Dir, cap_bytes: u64) !Self {
    const file_cap = cap_bytes / max_files;
    if (file_cap < max_record_bytes) return error.InvalidDiagnosticCap;
    var dir = try store_dir.createDirPathOpen(io, "diagnostics", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true, .follow_symlinks = false },
    });
    errdefer dir.close(io);
    try private(dir.handle, true);
    var self: Self = .{ .io = io, .dir = dir, .ring = .{ .file_cap = file_cap } };
    var iterator = dir.iterate();
    while (try iterator.next(io)) |item| {
        const id = fileNumber(item.name) orelse continue;
        var file = try dir.openFile(io, item.name, .{ .mode = .read_write, .follow_symlinks = false });
        defer file.close(io);
        try private(file.handle, false);
        if ((try file.length(io)) > file_cap) return error.InvalidDiagnosticFile;
        try self.ring.seen(id);
    }
    if (try self.ring.latest()) |latest| {
        var name: [64]u8 = undefined;
        self.file = try dir.openFile(io, try nameFor(&name, latest), .{
            .mode = .read_write,
            .follow_symlinks = false,
        });
        errdefer self.file.?.close(io);
        self.ring.length = try repairTail(io, self.file.?);
    }
    return self;
}

pub fn close(self: *Self) void {
    if (self.file) |file| file.close(self.io);
    self.dir.close(self.io);
    self.* = undefined;
}

pub fn record(self: *Self, phase: []const u8, detail: []const u8) void {
    self.recordAs("startup", phase, detail);
}

pub fn recordAs(self: *Self, classification: []const u8, phase: []const u8, detail: []const u8) void {
    if (self.failure != null) return;
    self.write(classification, phase, detail) catch |err| {
        self.failure = err;
        self.reportFailure();
    };
}

pub fn reportFailure(self: *Self) void {
    if (self.failure) |err|
        stderr.print("rui: diagnostic writer unavailable ({s}); no Host work was changed\n", .{@errorName(err)});
}

fn write(self: *Self, classification: []const u8, phase: []const u8, detail: []const u8) !void {
    var bytes: [max_record_bytes]u8 = undefined;
    const time = std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds;
    const record_bytes = std.fmt.bufPrint(&bytes, "{{\"time_ns\":{d},\"classification\":\"{s}\",\"phase\":\"{s}\",\"detail\":\"{s}\"}}\n", .{ time, classification, phase, detail }) catch return error.DiagnosticRecordTooLong;
    if (self.file == null or !self.ring.fits(record_bytes.len)) try self.rotate();
    try self.file.?.writePositionalAll(self.io, record_bytes, self.ring.length);
    self.ring.length += record_bytes.len;
}

noinline fn rotate(self: *Self) !void {
    if (self.file) |file| {
        file.close(self.io);
        self.file = null;
    }
    if (self.ring.full()) {
        var name: [64]u8 = undefined;
        try self.dir.deleteFile(self.io, try nameFor(&name, self.ring.oldest));
        var lowest: u64 = self.ring.next;
        var iterator = self.dir.iterate();
        while (try iterator.next(self.io)) |item| {
            if (fileNumber(item.name)) |id| lowest = @min(lowest, id);
        }
        self.ring.dropped(lowest);
    }
    const id = try self.ring.upcoming();
    var name: [64]u8 = undefined;
    self.file = try self.dir.createFile(self.io, try nameFor(&name, id), .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    self.ring.opened();
}

/// The numbered files the log rotates through, as plain numbers: which exist, which is next, and how full the newest is.
const Ring = struct {
    file_cap: u64,
    next: u64 = 1,
    oldest: u64 = 0,
    count: usize = 0,
    length: u64 = 0,

    /// Counts a file found on disk at startup.
    fn seen(ring: *Ring, id: u64) error{DiagnosticSequenceExhausted}!void {
        ring.count += 1;
        if (ring.oldest == 0 or id < ring.oldest) ring.oldest = id;
        if (id >= ring.next) ring.next = std.math.add(u64, id, 1) catch return error.DiagnosticSequenceExhausted;
    }

    /// The newest file to append to after startup, if any; more files than the ring holds is a damaged directory.
    fn latest(ring: *const Ring) error{InvalidDiagnosticFile}!?u64 {
        if (ring.count > max_files) return error.InvalidDiagnosticFile;
        return if (ring.count == 0) null else ring.next - 1;
    }

    fn fits(ring: *const Ring, bytes: usize) bool {
        return ring.length + bytes <= ring.file_cap;
    }

    fn full(ring: *const Ring) bool {
        return ring.count == max_files;
    }

    /// The oldest file was deleted; `lowest` is the smallest number still on disk (or `next` when none is).
    fn dropped(ring: *Ring, lowest: u64) void {
        ring.count -= 1;
        ring.oldest = lowest;
    }

    fn upcoming(ring: *const Ring) error{DiagnosticSequenceExhausted}!u64 {
        if (ring.next == std.math.maxInt(u64)) return error.DiagnosticSequenceExhausted;
        return ring.next;
    }

    /// The `upcoming` file was created and is now the empty newest file.
    fn opened(ring: *Ring) void {
        if (ring.count == 0) ring.oldest = ring.next;
        ring.next += 1;
        ring.count += 1;
        ring.length = 0;
    }
};

test "the diagnostic ring counts files found at startup and picks the newest" {
    const Row = struct { ids: []const u64, next: u64, oldest: u64, latest: error{InvalidDiagnosticFile}!?u64 };
    const seventeen = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17 };
    for ([_]Row{
        .{ .ids = &.{}, .next = 1, .oldest = 0, .latest = null },
        .{ .ids = &.{7}, .next = 8, .oldest = 7, .latest = 7 },
        .{ .ids = &.{ 9, 3, 5 }, .next = 10, .oldest = 3, .latest = 9 },
        .{ .ids = seventeen[0..16], .next = 17, .oldest = 1, .latest = 16 },
        .{ .ids = &seventeen, .next = 18, .oldest = 1, .latest = error.InvalidDiagnosticFile },
    }) |row| {
        var ring: Ring = .{ .file_cap = 100 };
        for (row.ids) |id| try ring.seen(id);
        try std.testing.expectEqual(row.next, ring.next);
        try std.testing.expectEqual(row.oldest, ring.oldest);
        try std.testing.expectEqual(row.latest, ring.latest());
    }
    var ring: Ring = .{ .file_cap = 100 };
    try std.testing.expectError(error.DiagnosticSequenceExhausted, ring.seen(std.math.maxInt(u64)));
}

test "the diagnostic ring rotates before a record would pass the cap, drops the oldest when full, and stops at the last number" {
    var ring: Ring = .{ .file_cap = 100 };
    try std.testing.expectEqual(@as(u64, 1), try ring.upcoming());
    ring.opened();
    try std.testing.expectEqual(Ring{ .file_cap = 100, .next = 2, .oldest = 1, .count = 1, .length = 0 }, ring);
    try std.testing.expect(ring.fits(100));
    try std.testing.expect(!ring.fits(101));
    ring.length = 60;
    try std.testing.expect(ring.fits(40));
    try std.testing.expect(!ring.fits(41));
    for (1..max_files) |_| ring.opened();
    try std.testing.expectEqual(Ring{ .file_cap = 100, .next = 17, .oldest = 1, .count = 16, .length = 0 }, ring);
    try std.testing.expect(ring.full());
    ring.dropped(2);
    try std.testing.expect(!ring.full());
    ring.opened();
    try std.testing.expectEqual(Ring{ .file_cap = 100, .next = 18, .oldest = 2, .count = 16, .length = 0 }, ring);
    var last: Ring = .{ .file_cap = 100, .next = std.math.maxInt(u64) - 1 };
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, try last.upcoming());
    last.opened();
    try std.testing.expectError(error.DiagnosticSequenceExhausted, last.upcoming());
}

fn repairTail(io: std.Io, file: std.Io.File) !u64 {
    const length = try file.length(io);
    if (length == 0) return 0;
    var tail: [max_record_bytes]u8 = undefined;
    const size: usize = @intCast(@min(length, tail.len));
    if (try file.readPositionalAll(io, tail[0..size], length - size) != size) return error.InvalidDiagnosticFile;
    const kept = try completeLength(length, tail[0..size]);
    if (kept != length) try file.setLength(io, kept);
    return kept;
}

/// How much of a `length`-byte diagnostic file holds whole records, given its last bytes `tail`: a torn last
/// record is cut, and a tail shorter than the file with no record end in it means the file is not a log.
fn completeLength(length: u64, tail: []const u8) error{InvalidDiagnosticFile}!u64 {
    if (tail[tail.len - 1] == '\n') return length;
    const last = std.mem.lastIndexOfScalar(u8, tail, '\n');
    if (last == null and length > tail.len) return error.InvalidDiagnosticFile;
    return length - tail.len + if (last) |index| index + 1 else 0;
}

test "a diagnostic file keeps its whole records and cuts a torn last one" {
    const Row = struct { length: u64, tail: []const u8, want: error{InvalidDiagnosticFile}!u64 };
    for ([_]Row{
        .{ .length = 4, .tail = "{a}\n", .want = 4 },
        .{ .length = 10, .tail = "{a}\n", .want = 10 },
        .{ .length = 6, .tail = "{a}\n{b", .want = 4 },
        .{ .length = 20, .tail = "{a}\n{b", .want = 18 },
        .{ .length = 3, .tail = "{b", .want = error.InvalidDiagnosticFile },
        .{ .length = 2, .tail = "{b", .want = 0 },
        .{ .length = 30, .tail = "{b", .want = error.InvalidDiagnosticFile },
        .{ .length = 1, .tail = "\n", .want = 1 },
    }) |row| try std.testing.expectEqual(row.want, completeLength(row.length, row.tail));
}

fn nameFor(buffer: []u8, id: u64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "host-{d}.jsonl", .{id});
}

fn fileNumber(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "host-") or !std.mem.endsWith(u8, name, ".jsonl")) return null;
    const id = std.fmt.parseInt(u64, name[5 .. name.len - 6], 10) catch return null;
    var canonical: [64]u8 = undefined;
    if (id == 0 or !std.mem.eql(u8, name, nameFor(&canonical, id) catch return null)) return null;
    return id;
}

pub fn private(handle: std.posix.fd_t, directory: bool) !void {
    var stat: c.struct_stat = undefined;
    if (c.fstat(handle, &stat) != 0) return error.DiagnosticStatFailed;
    if (stat.st_uid != c.geteuid() or stat.st_mode & 0o077 != 0) return error.InsecureDiagnostics;
    if (directory and stat.st_mode & c.S_IFMT != c.S_IFDIR) return error.InsecureDiagnostics;
    if (!directory and stat.st_mode & c.S_IFMT != c.S_IFREG) return error.InsecureDiagnostics;
}

test "startup diagnostics rotate before growth, repair tails and retain failures" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try open(io, tmp.dir, 16 * 4096);
    defer writer.close();
    const long_detail = @as([3900]u8, @splat('x'));
    for (0..17) |_| writer.record("ready", &long_detail);
    try std.testing.expectEqual(null, writer.failure);
    try std.testing.expectEqual(@as(usize, 16), writer.ring.count);
    try std.testing.expectEqual(@as(u64, 2), writer.ring.oldest);
    var removed: [64]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, writer.dir.statFile(io, try nameFor(&removed, 1), .{}));

    const complete = writer.ring.length;
    try writer.file.?.writePositionalAll(io, "partial", complete);
    writer.close();
    writer = try open(io, tmp.dir, 16 * 4096);
    try std.testing.expectEqual(complete, writer.ring.length);
    try std.testing.expectEqual(complete, try writer.file.?.length(io));

    var oldest: [64]u8 = undefined;
    const target = try nameFor(&oldest, writer.ring.oldest);
    try writer.dir.deleteFile(io, target);
    try writer.dir.createDir(io, target, .fromMode(0o700));
    writer.record("ready", &long_detail);
    try std.testing.expect(writer.failure != null);
    try std.testing.expectEqual(@as(usize, 16), writer.ring.count);
    try std.testing.expectEqual(@as(u64, 18), writer.ring.next);
}
