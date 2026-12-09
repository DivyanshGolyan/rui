//! A connection's name: the handle a person types and every surface shows. Clients that only name a
//! connection import this, not the Host's connection list in connection.zig.
const std = @import("std");

pub const max_bytes = 16;

pub const Name = struct {
    bytes: [max_bytes]u8,
    len: u8,

    pub fn parse(text: []const u8) ?Name {
        if (text.len == 0 or text.len > max_bytes) return null;
        if (!std.ascii.isLower(text[0])) return null;
        for (text) |byte| {
            if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-') return null;
        }
        var name: Name = .{ .bytes = @splat(0), .len = @intCast(text.len) };
        @memcpy(name.bytes[0..text.len], text);
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(self: *const Name, other: Name) bool {
        return std.mem.eql(u8, self.slice(), other.slice());
    }

    pub fn eqlOptional(a: ?Name, b: ?Name) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return left.eql(right);
    }
};
