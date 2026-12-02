const std = @import("std");

pub const Relation = enum { next, last, prev, first };

const Link = struct { target: []const u8, relation: Relation };

pub const Iterator = struct {
    remaining: ?[]const u8,

    pub fn next(self: *Iterator) error{InvalidLink}!?Link {
        const text = std.mem.trim(u8, self.remaining orelse return null, " \t");
        const origin = "<https://api.github.com";
        if (!std.mem.startsWith(u8, text, origin ++ "/")) return error.InvalidLink;
        const end = std.mem.indexOfScalar(u8, text, '>') orelse return error.InvalidLink;
        const target = text[origin.len..end];
        for (target) |c| if (c <= ' ' or c >= 127 or c == '#' or c == '<') return error.InvalidLink;
        var tail = std.mem.splitScalar(u8, text[end + 1 ..], ',');
        const attribute = std.mem.trim(u8, tail.next().?, " \t");
        const prefix = "; rel=\"";
        const value = std.mem.cutPrefix(u8, attribute, prefix) orelse return error.InvalidLink;
        const name = std.mem.cutSuffix(u8, value, "\"") orelse return error.InvalidLink;
        const relation = std.meta.stringToEnum(Relation, name) orelse return error.InvalidLink;
        self.remaining = if (tail.index == null) null else tail.rest();
        return .{ .target = target, .relation = relation };
    }
};

pub fn pageNumber(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const number = std.fmt.parseUnsigned(T, text, 10) catch return null;
    return if (number > 0) number else null;
}
