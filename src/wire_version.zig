const std = @import("std");

/// The wire identity: the first 8 hex digits of SHA-256 over openapi.json, which build/product.zig computes.
/// Two builds talk if and only if they publish the same contract, byte for byte.
pub const wire_version: *const [8]u8 = @import("build_options").wire_version[0..8];

/// A version no build has, for tests that need another wire.
pub const other_wire_version: *const [8]u8 = "zzzzzzzz";

comptime {
    for (wire_version) |digit| if (!std.ascii.isDigit(digit) and !(digit >= 'a' and digit <= 'f'))
        @compileError("build_options.wire_version must be lowercase hex: " ++ wire_version);
}
