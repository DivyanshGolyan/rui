const std = @import("std");
const json = @import("json.zig");

pub const Verdict = enum { undecided, object, not_object };

pub const ObjectCheck = struct {
    reader: json.Reader,
    scalar: json.Scalar = .{},

    pub fn init() ObjectCheck {
        var check: ObjectCheck = .{ .reader = undefined };
        check.reader.init();
        return check;
    }

    pub fn feed(self: *ObjectCheck, bytes: []const u8, last: bool) Verdict {
        for (bytes) |byte| self.reader.push(&self.scalar, byte, Ignore{}) catch return .not_object;
        if (!last) return .undecided;
        self.reader.finish(&self.scalar) catch return .not_object;
        return .object;
    }
};

const Ignore = struct {
    pub fn key(_: Ignore, _: *json.Reader, _: u8) void {}
    pub fn begin(_: Ignore, _: *json.Reader, _: json.Kind, _: u8) void {}
    pub fn end(_: Ignore, _: *json.Reader, _: json.Kind, _: u8) void {}
};

fn nested(comptime open: []const u8, comptime close: []const u8, comptime count: usize) []const u8 {
    comptime var opens: []const u8 = "";
    comptime var closes: []const u8 = "";
    inline for (0..count) |_| {
        opens = opens ++ open;
        closes = closes ++ close;
    }
    return "{\"a\":" ++ opens ++ "1" ++ closes ++ "}";
}

test "only one whole JSON object is an object, however its bytes are split" {
    const cases = [_]struct { []const u8, Verdict }{
        .{ "{}", .object },
        .{ "{\"a\":[1,-2.5e3,true,null,{\"b\":\"c\\u00e9\\ud83d\\ude00 \xc3\xa9\"}]}", .object },
        .{ " \t\r\n{\"a\":1} \n", .object },
        .{ "[]", .not_object },
        .{ "[{\"a\":1}]", .not_object },
        .{ "\"{}\"", .not_object },
        .{ "12", .not_object },
        .{ "true", .not_object },
        .{ "null", .not_object },
        .{ "", .not_object },
        .{ "  ", .not_object },
        .{ "{", .not_object },
        .{ "{\"a\":\"cut", .not_object },
        .{ "{\"a\":1", .not_object },
        .{ "{}x", .not_object },
        .{ "{} {}", .not_object },
        .{ "{\"a\":1},", .not_object },
        .{ nested("[", "]", json.max_depth - 1), .object },
        .{ nested("[", "]", json.max_depth), .not_object },
        .{ nested("{\"a\":", "}", json.max_depth - 1), .object },
        .{ nested("{\"a\":", "}", json.max_depth), .not_object },
        .{ "{\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u0000\":\"\\ud83d\\ude00\"}", .object },
        .{ "{\"a\":\"\\x\"}", .not_object },
        .{ "{\"a\":\"\\u12g4\"}", .not_object },
        .{ "{\"a\":\"\\ud83d\\u", .not_object },
        .{ "{\"a\":\"\\ud800\"}", .not_object },
        .{ "{\"a\":\"\\udc00\"}", .not_object },
        .{ "{\"a\":\"\\ud800x\"}", .not_object },
        .{ "{\"a\":\"\\ud800\\u0041\"}", .not_object },
        .{ "{\"a\":\"\\ud800\\ud800\"}", .not_object },
        .{ "{\"\\udc00\":1}", .not_object },
        .{ "{\"a\":\"\x01\"}", .not_object },
        .{ "{\"a\":\"\xff\"}", .not_object },
        .{ "{\"a\":\"\xc3\"}", .not_object },
        .{ "{\"a\":\"\xc0\x80\"}", .not_object },
        .{ "{\"a\":\"\xed\xa0\x80\"}", .not_object },
        .{ "{\"a\":\"\xf4\x90\x80\x80\"}", .not_object },
        .{ "{\"a\":\"\xe6\x97", .not_object },
    };
    for (cases) |case| {
        const bytes, const expected = case;
        for (0..bytes.len + 1) |split| {
            var check: ObjectCheck = .init();
            var verdict = check.feed(bytes[0..split], false);
            if (verdict == .undecided) verdict = check.feed(bytes[split..], true);
            try std.testing.expectEqual(expected, verdict);
        }
    }
}
