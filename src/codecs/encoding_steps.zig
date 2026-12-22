const std = @import("std");
const codec_abi = @import("../codec_abi.zig");

pub const Step = struct {
    header: codec_abi.ItemHeader,
    strings: [codec_abi.max_handles][]const u8,
};

pub const no_strings: [codec_abi.max_handles][]const u8 = .{ "", "", "" };

pub fn step(value: codec_abi.Item, handles: u8, strings: [codec_abi.max_handles][]const u8) Step {
    return .{ .header = .{ .item = value, .handles = handles }, .strings = strings };
}

pub fn encodeSteps(encoder: anytype, steps: []const Step, out: *std.Io.Writer) !void {
    for (steps) |*one| {
        var pieces: codec_abi.Pieces = .{ .len = 0 };
        try encoder.encodeItem(&one.header, &pieces);
        for (pieces.slice()) |piece| switch (piece) {
            .literal => |bytes| try out.writeAll(bytes),
            .content => |content| try out.writeAll(one.strings[content.handle]),
            .object => |handle| try out.writeAll(one.strings[handle]),
            .base64 => |handle| {
                var buffer: [64]u8 = undefined;
                try out.writeAll(std.base64.standard.Encoder.encode(&buffer, one.strings[handle]));
            },
        };
    }
}
