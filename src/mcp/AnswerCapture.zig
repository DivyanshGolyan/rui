const std = @import("std");
const pages = @import("../os/pages.zig");
const ScratchBudget = @import("../ScratchBudget.zig");
const AnswerCapture = @This();

pub const Storage = struct {
    io: std.Io,
    directory: []const u8,
    budget: ScratchBudget,
    action: u64,
};

storage: Storage,
writer: std.Io.Writer,
file: ?std.Io.File = null,
length: u64 = 0,
mapped: ?[]align(std.heap.page_size_min) const u8 = null,

pub fn init(storage: Storage, window: []u8) AnswerCapture {
    return .{ .storage = storage, .writer = .{ .buffer = window, .vtable = &.{ .drain = drain } } };
}

pub fn resumeFrame(storage: Storage, window: []u8, buffered: usize) AnswerCapture {
    std.debug.assert(buffered <= window.len);
    var capture = init(storage, window);
    capture.writer.end = buffered;
    return capture;
}

pub fn sink(self: *AnswerCapture) *std.Io.Writer {
    std.debug.assert(self.mapped == null);
    return &self.writer;
}

pub fn receivedBytes(self: *const AnswerCapture) u64 {
    return self.length + self.writer.end;
}

pub fn takeMapped(slot: *?AnswerCapture) ?AnswerCapture {
    const capture = slot.* orelse return null;
    if (capture.mapped == null) return null;
    slot.* = null;
    return capture;
}

pub fn reset(self: *AnswerCapture) void {
    if (self.mapped) |bytes| pages.unmapReadOnly(bytes);
    if (self.file) |file| file.close(self.storage.io);
    self.storage.budget.release(self.length);
    self.* = init(self.storage, self.writer.buffer);
}

fn open(self: *AnswerCapture) !std.Io.File {
    var name_buffer: [96]u8 = undefined;
    const name = try @import("../named_scratch.zig").NumericName.@"mcp-answer".format(&name_buffer, self.storage.action, 1);
    const io = self.storage.io;
    var directory = try std.Io.Dir.openDirAbsolute(io, self.storage.directory, .{});
    defer directory.close(io);
    const file = try directory.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer file.close(io);
    try directory.deleteFile(io, name);
    return file;
}

fn append(self: *AnswerCapture, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    if (self.file == null) self.file = try self.open();
    if (!self.storage.budget.allocate(bytes.len)) return error.ScratchCapacityExceeded;
    errdefer self.storage.budget.release(bytes.len);
    try self.file.?.writePositionalAll(self.storage.io, bytes, self.length);
    self.length += bytes.len;
}

fn drain(writer: *std.Io.Writer, parts: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *AnswerCapture = @alignCast(@fieldParentPtr("writer", writer));
    if (writer.end != 0) {
        self.append(writer.buffered()) catch return error.WriteFailed;
        writer.end = 0;
    }
    var count: usize = 0;
    for (parts, 0..) |part, index| {
        for (0..if (index + 1 == parts.len) splat else 1) |_| {
            const saved = @min(part.len, writer.unusedCapacityLen());
            @memcpy(writer.buffer[writer.end..][0..saved], part[0..saved]);
            writer.end += saved;
            count += saved;
            if (saved != part.len) return count;
        }
    }
    return count;
}

pub fn prefix(self: *const AnswerCapture) []const u8 {
    if (self.mapped) |mapping| return mapping;
    if (self.length != 0) return &.{};
    return self.writer.buffered();
}

pub fn finish(self: *AnswerCapture) ![]const u8 {
    if (self.mapped) |mapping| return mapping;
    const file = self.file orelse return self.writer.buffered();
    defer {
        file.close(self.storage.io);
        self.file = null;
    }
    const complete = if (self.writer.flush()) true else |_| false;
    if (self.length != 0) self.mapped = try pages.mapReadOnly(self.storage.io, file, self.length);
    if (!complete) return error.WriteFailed;
    if (self.mapped) |mapping| return mapping;
    if (self.length != 0) return &.{};
    return self.writer.buffered();
}

test "MCP scratch is charged by written bytes, preserves the prefix on exhaustion and releases on each event" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.posix.PATH_MAX]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(io, &path)];
    var used: std.atomic.Value(u64) = .init(0);
    var window: [4]u8 = undefined;
    var capture = init(.{ .io = io, .directory = root, .budget = .{ .used = &used, .limit = 8 }, .action = 1 }, &window);
    defer capture.reset();
    try capture.sink().writeAll("abc");
    try std.testing.expectEqualStrings("abc", try capture.finish());
    try std.testing.expectEqual(0, used.load(.acquire));
    capture.reset();
    try capture.sink().writeAll("abcdefgh");
    try std.testing.expectEqual(0, capture.prefix().len);
    try std.testing.expectEqualStrings("abcdefgh", try capture.finish());
    try std.testing.expectEqual(8, used.load(.acquire));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "mcp-answer-1-1.tmp", .{}));
    capture.reset();
    try std.testing.expectEqual(0, used.load(.acquire));
    try capture.sink().writeAll("abcdefghijkl");
    try std.testing.expectError(error.WriteFailed, capture.finish());
    try std.testing.expectEqualStrings("abcdefgh", capture.mapped.?);
    capture.reset();
    try std.testing.expectEqual(0, used.load(.acquire));
}
