const std = @import("std");

pub const Cells = struct {
    line: []const u8,
    at: usize = 1,
    done: bool = false,

    pub fn next(self: *Cells) ?[]const u8 {
        if (self.done) return null;
        const start = self.at;
        var code = false;
        var escaped = false;
        while (self.at < self.line.len) : (self.at += 1) {
            const byte = self.line[self.at];
            if (escaped) {
                escaped = false;
            } else if (byte == '\\' and !code) {
                escaped = true;
            } else if (byte == '`') {
                if (code) {
                    code = false;
                } else if ((self.at == 0 or self.line[self.at - 1] != '`') and
                    (self.at + 1 == self.line.len or self.line[self.at + 1] != '`'))
                {
                    if (std.mem.indexOfScalarPos(u8, self.line, self.at + 1, '`')) |close| {
                        code = close > self.at + 1 and (close + 1 == self.line.len or self.line[close + 1] != '`');
                    }
                }
            } else if (byte == '|' and !code) {
                const end = self.at;
                self.at += 1;
                self.done = std.mem.trim(u8, self.line[self.at..], " \t\r").len == 0;
                return std.mem.trim(u8, self.line[start..end], " \t\r");
            }
        }
        self.done = true;
        return std.mem.trim(u8, self.line[start..], " \t\r");
    }
};

pub fn confirms(header: []const u8, separator: []const u8) bool {
    if (separator.len == 0 or separator[0] != '|') return false;
    var heads: Cells = .{ .line = header };
    var cells: Cells = .{ .line = separator };
    while (cells.next()) |cell| {
        if (heads.next() == null) return false;
        _ = alignment(cell) orelse return false;
    }
    return heads.next() == null;
}

pub const Alignment = enum { left, center, right };

pub fn alignment(cell: []const u8) ?Alignment {
    const left = std.mem.startsWith(u8, cell, ":");
    const right = std.mem.endsWith(u8, cell, ":");
    const marks = std.mem.trim(u8, cell, ":");
    if (marks.len == 0 or marks.len + @intFromBool(left) + @intFromBool(right) != cell.len) return null;
    for (marks) |byte| if (byte != '-') return null;
    return if (right and left) .center else if (right) .right else .left;
}

test "Markdown table confirmation counts parsed cells and accepts only alignment delimiters" {
    const header = "| a\\|b | `c|d` | z |";
    try std.testing.expect(confirms(header, "|:--|:-:|-:|"));
    for ([_][]const u8{ "|--|--|", "|--||--|", "|::--|--|--|", "|--|:|--|", "|--|--|word|" }) |line|
        try std.testing.expect(!confirms(header, line));
    for ([_][]const u8{ "-", ":--", ":---:", "-:" }, [_]Alignment{ .left, .left, .center, .right }) |cell, expected|
        try std.testing.expectEqual(expected, alignment(cell).?);
}
