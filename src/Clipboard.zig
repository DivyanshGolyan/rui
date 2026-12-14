const std = @import("std");
const vxfw = @import("vaxis").vxfw;
const Self = @This();

out: ?*std.Io.Writer = null,

pub fn text(self: *const Self, ctx: *vxfw.EventContext, bytes: []const u8) !void {
    if (self.out) |out| return send(out, .{ .text = bytes });
    const owned = try ctx.alloc.dupe(u8, bytes);
    errdefer ctx.alloc.free(owned);
    try ctx.addCmd(.{ .copy_to_clipboard = owned });
}

pub fn file(out: *std.Io.Writer, io: std.Io, scratch: std.Io.File, start: u64, length: u64) !void {
    try send(out, .{ .range = .{ .io = io, .scratch = scratch, .start = start, .length = length } });
}

const Source = union(enum) {
    text: []const u8,
    range: struct { io: std.Io, scratch: std.Io.File, start: u64, length: u64 },

    fn next(self: *Source, buffer: []u8) ![]const u8 {
        switch (self.*) {
            .text => |*remaining| {
                const bytes = remaining.*[0..@min(buffer.len, remaining.len)];
                remaining.* = remaining.*[bytes.len..];
                return bytes;
            },
            .range => |*range| {
                const bytes = buffer[0..@min(buffer.len, range.length)];
                if (bytes.len == 0) return bytes;
                if (try range.scratch.readPositionalAll(range.io, bytes, range.start) != bytes.len) return error.TruncatedDisplayScratch;
                range.start += bytes.len;
                range.length -= bytes.len;
                return bytes;
            },
        }
    }
};

fn send(out: *std.Io.Writer, source: Source) !void {
    const encoder = std.base64.standard.Encoder;
    var input: [3 * 4096]u8 = undefined;
    var encoded: [encoder.calcSize(input.len)]u8 = undefined;
    var remaining = source;
    var bytes = try remaining.next(&input);
    errdefer cancel(out) catch |err| std.log.err("canceling clipboard transfer: {}", .{err});
    try out.writeAll("\x1b]52;c;");
    while (bytes.len != 0) {
        if (@import("stop_signals.zig").requested()) return error.InteractiveInterrupted;
        try out.writeAll(encoder.encode(&encoded, bytes));
        bytes = try remaining.next(&input);
    }
    try out.writeAll("\x1b\\");
    try out.flush();
}

fn cancel(out: *std.Io.Writer) !void {
    try out.writeByte(0x18);
    try out.flush();
}

test "clipboard sends one frame with padding only at the end" {
    const gpa = std.testing.allocator;
    const input = try gpa.alloc(u8, 150_002);
    defer gpa.free(input);
    for (input, 0..) |*byte, i| byte.* = @truncate(i);
    const encoder = std.base64.standard.Encoder;
    const expected = try gpa.alloc(u8, encoder.calcSize(input.len));
    defer gpa.free(expected);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    for ([_]usize{ 0, 1, 2, 3, 150_000, 150_001, 150_002 }) |length| {
        output.writer.end = 0;
        try send(&output.writer, .{ .text = input[0..length] });
        const frame = output.written();
        try std.testing.expectEqualStrings("\x1b]52;c;", frame[0..7]);
        try std.testing.expectEqualStrings(encoder.encode(expected, input[0..length]), frame[7 .. frame.len - 2]);
        try std.testing.expectEqualStrings("\x1b\\", frame[frame.len - 2 ..]);
    }
}

test "clipboard cancels a truncated scratch transfer and reports output failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try tmp.dir.createFile(io, "answer", .{ .read = true });
    defer scratch.close(io);
    try scratch.writePositionalAll(io, "beforehi", 0);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try file(&output.writer, io, scratch, 6, 2);
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x1b\\", output.written());
    output.writer.end = 0;
    try std.testing.expectError(error.TruncatedDisplayScratch, file(&output.writer, io, scratch, 6, 3));
    try std.testing.expectEqual(0, output.written().len);
    try scratch.setLength(io, 80_000);
    try std.testing.expectError(error.TruncatedDisplayScratch, file(&output.writer, io, scratch, 0, 80_001));
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "\x18"));
    var tiny: [8]u8 = undefined;
    var limited: std.Io.Writer = .{ .buffer = &tiny, .vtable = &.{ .drain = std.Io.Writer.failingDrain, .flush = std.Io.Writer.noopFlush } };
    try std.testing.expectError(error.WriteFailed, file(&limited, io, scratch, 6, 2));
    try std.testing.expectEqualStrings("\x1b]52;c;\x18", limited.buffered());
}
