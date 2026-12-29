const std = @import("std");

pub const note = "The final result reaches you as new input when this Action finishes. Do not poll for it; end your turn if nothing else is left to do.";

pub const continued = "This command was still running when this chat was forked. It kept running in the original chat, and its result is not available here.";
pub const Delivery = enum { normal, continued_in_original, recorded };

pub const Bytes = [256]u8;

pub fn format(action_id: u64, bytes: *Bytes) []const u8 {
    return formatFor(action_id, bytes, .normal);
}

pub fn formatFor(action_id: u64, bytes: *Bytes, delivery: Delivery) []const u8 {
    const message: []const u8 = switch (delivery) {
        .normal => note,
        .continued_in_original => continued,
        .recorded => "This Action has a saved result. It will not arrive as new input in this chat.",
    };
    std.debug.assert(action_id > 0);
    return std.fmt.bufPrint(bytes, "{{\"action\":\"{d}\",\"execution\":\"background\",\"accepted\":true,\"note\":\"{s}\"}}", .{ action_id, message }) catch unreachable;
}

test "background receipt identifies acceptance without claiming a running or final Action" {
    var bytes: Bytes = undefined;
    try std.testing.expectEqualStrings("{\"action\":\"18446744073709551615\",\"execution\":\"background\",\"accepted\":true,\"note\":\"" ++ note ++ "\"}", format(std.math.maxInt(u64), &bytes));
}
