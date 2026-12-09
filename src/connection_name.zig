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

    /// The name a new connection is saved under, made from the label a person typed: its ASCII letters and digits in
    /// lowercase, every other run as one hyphen, starting at the first letter and cut to 16 bytes. When `free` refuses
    /// that, the first of `-2` through `-99` it accepts. Null when the label has no ASCII letter or no candidate is free.
    pub fn fromLabel(label: []const u8, context: anytype, comptime free: fn (@TypeOf(context), Name) bool) ?Name {
        var base: Name = .{ .bytes = @splat(0), .len = 0 };
        var gap = false;
        for (label) |raw| {
            const byte = std.ascii.toLower(raw);
            if (!std.ascii.isLower(byte) and !(std.ascii.isDigit(byte) and base.len > 0)) {
                gap = base.len > 0;
                continue;
            }
            // A hyphen goes in only with room for the character after it.
            if (gap) {
                if (base.len + 2 > max_bytes) break;
                base.push('-');
            }
            gap = false;
            if (base.len == max_bytes) break;
            base.push(byte);
        }
        base.trimHyphens();
        if (base.len == 0) return null;
        if (free(context, base)) return base;
        for (2..100) |number| {
            var digits: [3]u8 = undefined;
            const suffix = std.fmt.bufPrint(&digits, "-{d}", .{number}) catch unreachable;
            var candidate = base;
            candidate.len = @intCast(@min(candidate.len, max_bytes - suffix.len));
            candidate.trimHyphens();
            for (suffix) |byte| candidate.push(byte);
            if (free(context, candidate)) return candidate;
        }
        return null;
    }

    fn push(self: *Name, byte: u8) void {
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn trimHyphens(self: *Name) void {
        while (self.len > 0 and self.bytes[self.len - 1] == '-') self.len -= 1;
        @memset(self.bytes[self.len..], 0);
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

test "a new connection's name is made from its label, free and always a valid name" {
    const Taken = struct {
        names: []const []const u8,
        fn free(self: @This(), name: Name) bool {
            for (self.names) |taken| if (std.mem.eql(u8, taken, name.slice())) return false;
            return true;
        }
    };
    const Case = struct { label: []const u8, taken: []const []const u8 = &.{}, want: ?[]const u8 };
    for ([_]Case{
        .{ .label = "Muse", .want = "muse" },
        .{ .label = "  My Gateway (EU) ", .want = "my-gateway-eu" },
        .{ .label = "2nd proxy", .want = "nd-proxy" },
        .{ .label = "Über GPT", .want = "ber-gpt" },
        .{ .label = "a--b__c", .want = "a-b-c" },
        .{ .label = "Very long gateway name here", .want = "very-long-gatewa" },
        .{ .label = "abcdefghijklmno-z", .want = "abcdefghijklmno" },
        .{ .label = "Muse", .taken = &.{"muse"}, .want = "muse-2" },
        .{ .label = "Muse", .taken = &.{ "muse", "muse-2" }, .want = "muse-3" },
        .{ .label = "Very long gateway name here", .taken = &.{"very-long-gatewa"}, .want = "very-long-gate-2" },
        .{ .label = "OpenAI", .taken = &.{"openai"}, .want = "openai-2" },
        .{ .label = "", .want = null },
        .{ .label = "1234 ---", .want = null },
        .{ .label = "日本語", .want = null },
    }) |case| {
        errdefer std.debug.print("label={s}\n", .{case.label});
        const name = Name.fromLabel(case.label, Taken{ .names = case.taken }, Taken.free);
        if (case.want) |want| {
            try std.testing.expectEqualStrings(want, name.?.slice());
            try std.testing.expect(std.mem.allEqual(u8, name.?.bytes[name.?.len..], 0));
        } else try std.testing.expect(name == null);
    }
    // Every short label over letters, digits, separators and a non-ASCII byte yields a name that parses, or none.
    const alphabet = "aZ9- _\xc3";
    var label: [5]u8 = undefined;
    for (0..std.math.pow(usize, alphabet.len + 1, label.len)) |code| {
        var length: usize = 0;
        var rest = code;
        for (0..label.len) |_| {
            const pick = rest % (alphabet.len + 1);
            rest /= alphabet.len + 1;
            if (pick == alphabet.len) continue;
            label[length] = alphabet[pick];
            length += 1;
        }
        if (Name.fromLabel(label[0..length], Taken{ .names = &.{ "a", "z" } }, Taken.free)) |name| try std.testing.expect(Name.parse(name.slice()) != null);
    }
}
