const std = @import("std");

pub fn start(reader: *std.Io.Reader, stdin: std.Io.File, name: []const u8) !void {
    var write_buffer: [64]u8 = undefined;
    var writer = stdin.writerStreaming(std.testing.io, &write_buffer);
    const protocol: std.zig.Client = .{ .in = reader, .out = &writer.interface };
    const hello = try protocol.receiveMessage();
    try std.testing.expectEqual(std.zig.Server.Message.Tag.zig_version, hello.tag);
    try reader.discardAll(hello.bytes_len);

    try protocol.serveBodylessMessage(.query_test_metadata);
    const reply = try protocol.receiveMessage();
    try std.testing.expectEqual(std.zig.Server.Message.Tag.test_metadata, reply.tag);
    const metadata = try reader.takeStruct(std.zig.Server.Message.TestMetadata, .little);
    const allocator = std.testing.allocator;
    const offsets = try reader.readSliceEndianAlloc(allocator, u32, metadata.tests_len, .little);
    defer allocator.free(offsets);
    try reader.discardAll(offsets.len * @sizeOf(u32));
    const strings = try reader.readAllocAll(allocator, metadata.string_bytes_len);
    defer allocator.free(strings);
    const test_index: u32 = for (offsets, 0..) |offset, index| {
        if (std.mem.eql(u8, std.mem.sliceTo(strings[offset..], 0), name)) break @intCast(index);
    } else return error.ChildFixtureTestMissing;

    try protocol.serveRunTest(test_index);
    const entered = try protocol.receiveMessage();
    try std.testing.expectEqual(std.zig.Server.Message.Tag.test_started, entered.tag);
    try std.testing.expectEqual(@as(u32, 0), entered.bytes_len);
    try std.testing.expectEqual(@as(u8, 'R'), try reader.takeByte());
}
