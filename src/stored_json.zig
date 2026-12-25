const std = @import("std");

pub const version = 1;

pub fn encode(stored: anytype, out: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    std.json.Stringify.value(stored, .{ .emit_null_optional_fields = false }, &writer) catch unreachable;
    return writer.buffered();
}

pub fn decode(comptime Stored: type, text: []const u8, scratch: []u8) ?Stored {
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    const stored = std.json.parseFromSliceLeaky(Stored, fixed.allocator(), text, .{}) catch return null;
    return if (stored.v == version) stored else null;
}
