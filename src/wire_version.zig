const std = @import("std");

pub const wire_version: *const [8]u8 = @import("wire_identity").wire_version[0..8];

pub const other_wire_version: *const [8]u8 = "zzzzzzzz";

comptime {
    for (wire_version) |digit| if (!std.ascii.isDigit(digit) and !(digit >= 'a' and digit <= 'f'))
        @compileError("wire_identity.wire_version must be lowercase hex: " ++ wire_version);
}
