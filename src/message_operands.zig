const std = @import("std");
const max_parts = @import("input_parts.zig").max_parts;
const protocol = @import("protocol.zig");

pub const Operand = union(enum) {
    text: []const u8,
    text_file: []const u8,
    image: []const u8,
    image_bytes: []const u8,
};

pub const Survey = struct {
    explicit_text: bool = false,
    selected_stdin: bool = false,
    has_image: bool = false,

    pub fn of(operands: []const Operand) error{ TooManyInputParts, DuplicateStdin }!Survey {
        if (operands.len > max_parts) return error.TooManyInputParts;
        var survey: Survey = .{};
        for (operands) |operand| switch (operand) {
            .text => survey.explicit_text = true,
            .text_file => |path| {
                survey.explicit_text = true;
                if (!std.mem.eql(u8, path, "-")) continue;
                if (survey.selected_stdin) return error.DuplicateStdin;
                survey.selected_stdin = true;
            },
            .image, .image_bytes => survey.has_image = true,
        };
        return survey;
    }

    pub fn takesPiped(self: Survey, nonempty: bool) error{UnselectedStdin}!bool {
        if (self.selected_stdin or !nonempty) return false;
        if (self.explicit_text) return error.UnselectedStdin;
        return true;
    }

    pub fn check(self: Survey, length: u64) error{ EmptyMessageInput, ContentTooLarge }!void {
        if (self.has_image) return;
        if (length == 0) return error.EmptyMessageInput;
        if (length > protocol.max_sqlite_content_bytes) return error.ContentTooLarge;
    }
};

pub const Text = union(enum) {
    given: []const u8,
    file: struct { path: []const u8, require_text: bool },

    pub fn of(given: ?[]const u8, path: []const u8) error{ContentTooLarge}!Text {
        if (given) |value| {
            if (value.len > protocol.max_sqlite_content_bytes) return error.ContentTooLarge;
            return .{ .given = value };
        }
        return .{ .file = .{ .path = path, .require_text = std.mem.eql(u8, path, "-") } };
    }
};

test "the operands say which text they carry, name standard input at most once, and fit the part cap" {
    const Case = struct { operands: []const Operand, want: error{ TooManyInputParts, DuplicateStdin }!Survey };
    const too_many: [max_parts + 1]Operand = @splat(.{ .text = "x" });
    const cases = [_]Case{
        .{ .operands = &.{}, .want = .{} },
        .{ .operands = &.{.{ .text = "hi" }}, .want = .{ .explicit_text = true } },
        .{ .operands = &.{.{ .text_file = "notes.md" }}, .want = .{ .explicit_text = true } },
        .{ .operands = &.{.{ .text_file = "-" }}, .want = .{ .explicit_text = true, .selected_stdin = true } },
        .{ .operands = &.{ .{ .text_file = "-" }, .{ .text_file = "-" } }, .want = error.DuplicateStdin },
        .{ .operands = &.{.{ .image = "a.png" }}, .want = .{ .has_image = true } },
        .{ .operands = &.{ .{ .image_bytes = "\x89PNG" }, .{ .text = "look" } }, .want = .{ .explicit_text = true, .has_image = true } },
        .{ .operands = &too_many, .want = error.TooManyInputParts },
        .{ .operands = too_many[0..max_parts], .want = .{ .explicit_text = true } },
    };
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        if (case.want) |want| {
            try std.testing.expectEqual(want, try Survey.of(case.operands));
        } else |err| try std.testing.expectError(err, Survey.of(case.operands));
    }
}

test "piped input joins a message only when nothing else names it and no operand gives text" {
    const Case = struct { survey: Survey, nonempty: bool, want: error{UnselectedStdin}!bool };
    const cases = [_]Case{
        .{ .survey = .{}, .nonempty = true, .want = true },
        .{ .survey = .{}, .nonempty = false, .want = false },
        .{ .survey = .{ .has_image = true }, .nonempty = true, .want = true },
        .{ .survey = .{ .explicit_text = true }, .nonempty = true, .want = error.UnselectedStdin },
        .{ .survey = .{ .explicit_text = true }, .nonempty = false, .want = false },
        .{ .survey = .{ .explicit_text = true, .selected_stdin = true }, .nonempty = true, .want = false },
    };
    for (cases) |case| {
        if (case.want) |want| {
            try std.testing.expectEqual(want, try case.survey.takesPiped(case.nonempty));
        } else |err| try std.testing.expectError(err, case.survey.takesPiped(case.nonempty));
    }
}

test "a text-only message must hold text that fits; one with an image may be any length" {
    const text: Survey = .{ .explicit_text = true };
    const image: Survey = .{ .has_image = true };
    try std.testing.expectError(error.EmptyMessageInput, text.check(0));
    try text.check(1);
    try text.check(protocol.max_sqlite_content_bytes);
    try std.testing.expectError(error.ContentTooLarge, text.check(protocol.max_sqlite_content_bytes + 1));
    try image.check(0);
    try image.check(protocol.max_sqlite_content_bytes + 1);
}

test "given message text must fit; text read from standard input must not be empty, and a named file may be" {
    const byte: u8 = 'x';
    const unread: [*]const u8 = @ptrCast(&byte);
    const at_most = unread[0..protocol.max_sqlite_content_bytes];
    const too_long = unread[0 .. protocol.max_sqlite_content_bytes + 1];
    const Case = struct { given: ?[]const u8, path: []const u8, want: error{ContentTooLarge}!Text };
    const cases = [_]Case{
        .{ .given = "", .path = "", .want = .{ .given = "" } },
        .{ .given = "hi", .path = "-", .want = .{ .given = "hi" } },
        .{ .given = at_most, .path = "notes.md", .want = .{ .given = at_most } },
        .{ .given = too_long, .path = "", .want = error.ContentTooLarge },
        .{ .given = null, .path = "-", .want = .{ .file = .{ .path = "-", .require_text = true } } },
        .{ .given = null, .path = "notes.md", .want = .{ .file = .{ .path = "notes.md", .require_text = false } } },
        .{ .given = null, .path = "./-", .want = .{ .file = .{ .path = "./-", .require_text = false } } },
        .{ .given = null, .path = "", .want = .{ .file = .{ .path = "", .require_text = false } } },
    };
    for (cases) |case| {
        if (case.want) |want| {
            const got = try Text.of(case.given, case.path);
            try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
            switch (want) {
                .given => |text| {
                    try std.testing.expectEqual(text.ptr, got.given.ptr);
                    try std.testing.expectEqual(text.len, got.given.len);
                },
                .file => |file| {
                    try std.testing.expectEqualStrings(file.path, got.file.path);
                    try std.testing.expectEqual(file.require_text, got.file.require_text);
                },
            }
        } else |err| try std.testing.expectError(err, Text.of(case.given, case.path));
    }
}
