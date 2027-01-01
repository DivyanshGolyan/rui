const std = @import("std");
const session_id = @import("session_id.zig");

pub const parts = std.mem.cut(u8, @embedFile("model_instructions/neutral.txt"), "{}").?;
pub const frame_bytes = parts[0].len + session_id.bytes + parts[1].len;
