const std = @import("std");
const Code = @This();

width: usize = 0,
run: usize = 0,

pub fn tick(self: *Code) void {
    self.run += 1;
}

pub fn endRun(self: *Code) bool {
    if (self.run == 0) return false;
    defer self.run = 0;
    if (self.width == 0) {
        self.width = self.run;
        return false;
    }
    return self.run == self.width;
}

pub fn active(self: Code) bool {
    return self.width != 0 or self.run != 0;
}

pub fn unclosed(self: Code) bool {
    return self.active() and (self.width == 0 or self.run != self.width);
}

pub fn content(raw: []const u8) []const u8 {
    if (raw.len >= 2 and raw[0] == ' ' and raw[raw.len - 1] == ' ' and
        std.mem.trim(u8, raw, " ").len != 0) return raw[1 .. raw.len - 1];
    return raw;
}

pub fn runWidth(bytes: []const u8) usize {
    for (bytes, 0..) |byte, index| if (byte != '`') return index;
    return bytes.len;
}

/// Find the end of a complete code span beginning at the first byte.
pub fn matchingEnd(bytes: []const u8) ?usize {
    var ticks: Code = .{ .run = runWidth(bytes) };
    if (ticks.run == 0) return null;
    var end = ticks.run;
    _ = ticks.endRun();
    while (std.mem.indexOfScalarPos(u8, bytes, end, '`')) |start| {
        ticks.run = runWidth(bytes[start..]);
        end = start + ticks.run;
        if (ticks.endRun()) return end;
    }
    return null;
}
