const std = @import("std");
const private_file = @import("private_file.zig");
const testing = std.testing;

pub const Phase = enum(u8) { idle, input, render, write, host, dispatch };
pub const Entry = struct {
    unix_ms: i64,
    awake_ms: u64,
    phase: Phase,
    recovered: bool,
};

const directory = ".rui-tui-stalls";
const records = "records.jsonl";
const pending = "records.tmp";
const capacity = 16 * 1024;

pub fn record(home: []const u8, entry: Entry) void {
    if (!@import("os").supported or !std.fs.path.isAbsolute(home) or std.mem.indexOfScalar(u8, home, 0) != null) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    append(threaded.io(), home, entry) catch return;
}

fn append(io: std.Io, home: []const u8, entry: Entry) !void {
    var parent = try std.Io.Dir.openDirAbsolute(io, home, .{ .follow_symlinks = false });
    defer parent.close(io);
    parent.createDir(io, directory, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try parent.openDir(io, directory, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    try private_file.validateJournalDirectory(io, dir);
    for (0..50) |_| {
        if (try @import("platform.zig").lockExclusive(dir.handle)) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.LogBusy;

    var line: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&line);
    try std.json.Stringify.value(entry, .{}, &writer);
    try writer.writeByte('\n');
    var buffer: [capacity + 1]u8 = undefined;
    var previous = try readPrevious(io, dir, &buffer);
    while (previous.len + writer.buffered().len > capacity) {
        const end = std.mem.indexOfScalar(u8, previous, '\n') orelse return error.InvalidLog;
        previous = previous[end + 1 ..];
    }

    dir.deleteFile(io, pending) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const file = try dir.createFile(io, pending, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try private_file.validateJournalFile(io, file);
    try file.writeStreamingAll(io, previous);
    try file.writeStreamingAll(io, writer.buffered());
    try dir.rename(pending, dir, records, io);
}

fn readPrevious(io: std.Io, dir: std.Io.Dir, buffer: []u8) ![]const u8 {
    const previous = private_file.readJournalAt(io, dir, records, buffer) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    if (previous.len != 0 and previous[previous.len - 1] != '\n') return error.InvalidLog;
    return previous;
}

const sample: Entry = .{ .unix_ms = 42, .awake_ms = 1234, .phase = .render, .recovered = false };
const sample_line = "{\"unix_ms\":42,\"awake_ms\":1234,\"phase\":\"render\",\"recovered\":false}\n";

test "stall log serializes concurrent terminals and keeps the newest whole records" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    const thread = try std.Thread.spawn(.{}, record, .{ home, sample });
    record(home, sample);
    thread.join();
    var buf: [capacity + 1]u8 = undefined;
    const name = directory ++ "/" ++ records;
    try testing.expectEqualStrings(sample_line ++ sample_line, try tmp.dir.readFile(io, name, &buf));
    const file = try tmp.dir.openFile(io, name, .{ .mode = .write_only });
    defer file.close(io);
    const lines: [capacity / sample_line.len][sample_line.len]u8 = @splat(sample_line.*);
    const full = std.mem.asBytes(&lines);
    try file.writeStreamingAll(io, full);
    var recovered = sample;
    recovered.recovered = true;
    record(home, recovered);
    const saved = try tmp.dir.readFile(io, name, &buf);
    const kept = full[sample_line.len..];
    try testing.expect(std.mem.startsWith(u8, saved, kept));
    try testing.expectEqualStrings("{\"unix_ms\":42,\"awake_ms\":1234,\"phase\":\"render\",\"recovered\":true}\n", saved[kept.len..]);
}

test "stall log refuses linked directories and records and replaces stale staging links safely" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    try tmp.dir.createDir(io, "outside", .fromMode(0o700));
    try tmp.dir.symLink(io, "outside", directory, .{ .is_directory = true });
    record(home, sample);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/" ++ records, .{}));
    try tmp.dir.deleteFile(io, directory);
    try tmp.dir.createDir(io, directory, .fromMode(0o700));
    const target = try tmp.dir.createFile(io, "target", .{ .permissions = .fromMode(0o600) });
    defer target.close(io);
    try target.writeStreamingAll(io, "unchanged\n");
    const name = directory ++ "/" ++ records;
    var buf: [256]u8 = undefined;
    for ([_]bool{ false, true }) |hard| {
        if (hard) try tmp.dir.hardLink("target", tmp.dir, name, io, .{}) else try tmp.dir.symLink(io, "../target", name, .{});
        record(home, sample);
        try testing.expectEqualStrings("unchanged\n", try tmp.dir.readFile(io, name, &buf));
        try tmp.dir.deleteFile(io, name);
    }
    try tmp.dir.symLink(io, "../target", directory ++ "/" ++ pending, .{});
    record(home, sample);
    try testing.expectEqualStrings(sample_line, try tmp.dir.readFile(io, name, &buf));
    try testing.expectEqualStrings("unchanged\n", try tmp.dir.readFile(io, "target", &buf));
}

test "stall log leaves permissive directories and files untouched" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    try tmp.dir.createDir(io, directory, .fromMode(0o700));
    var dir = try tmp.dir.openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o750));
    record(home, sample);
    try testing.expectError(error.FileNotFound, dir.access(io, records, .{}));
    try dir.setPermissions(io, .fromMode(0o700));
    const file = try dir.createFile(io, records, .{});
    defer file.close(io);
    try file.setPermissions(io, .fromMode(0o640));
    record(home, sample);
    try testing.expectEqual(0, (try dir.statFile(io, records, .{})).size);
}
