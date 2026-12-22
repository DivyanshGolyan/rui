const std = @import("std");

pub const Verdict = enum { undecided, object, not_object };

pub const ObjectCheck = struct {
    scanner: std.json.Scanner,
    opened: bool = false,

    pub fn init(allocator: std.mem.Allocator) ObjectCheck {
        return .{ .scanner = .initStreaming(allocator) };
    }

    pub fn deinit(self: *ObjectCheck) void {
        self.scanner.deinit();
    }

    pub fn feed(self: *ObjectCheck, bytes: []const u8, last: bool) error{OutOfMemory}!Verdict {
        self.scanner.feedInput(bytes);
        while (true) {
            const token = self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => {
                    if (!last) return .undecided;
                    self.scanner.endInput();
                    continue;
                },
                error.SyntaxError, error.UnexpectedEndOfInput => return .not_object,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (!self.opened and token != .object_begin) return .not_object;
            self.opened = true;
            if (token == .end_of_document) return .object;
        }
    }
};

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
    };
    for (cases) |case| {
        const bytes, const expected = case;
        for (0..bytes.len + 1) |split| {
            var check: ObjectCheck = .init(std.testing.allocator);
            defer check.deinit();
            var verdict = try check.feed(bytes[0..split], false);
            if (verdict == .undecided) verdict = try check.feed(bytes[split..], true);
            try std.testing.expectEqual(expected, verdict);
        }
    }
}
