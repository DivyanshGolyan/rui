//! What the operands of `rui message` ask for, judged before any is read: which carry text, whether
//! standard input is one of them, and whether the message they make can be sent.
const std = @import("std");
const max_parts = @import("input_parts.zig").max_parts;
const protocol = @import("protocol.zig");

pub const Operand = union(enum) {
    text: []const u8,
    /// A file of text; `-` is standard input.
    text_file: []const u8,
    image: []const u8,
    image_bytes: []const u8,
};

/// Whether a text file operand names standard input.
pub fn namesStdin(path: []const u8) bool {
    return std.mem.eql(u8, path, "-");
}

/// Where the text of a message given without operands comes from: inline text, which must fit a
/// stored content; standard input, read within that bound; or a named file.
pub const TextSource = union(enum) {
    inline_text: []const u8,
    stdin,
    file: []const u8,

    pub fn of(text: ?[]const u8, path: []const u8) error{ContentTooLarge}!TextSource {
        if (text) |value| {
            if (value.len > protocol.max_sqlite_content_bytes) return error.ContentTooLarge;
            return .{ .inline_text = value };
        }
        if (namesStdin(path)) return .stdin;
        return .{ .file = path };
    }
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
                if (!namesStdin(path)) continue;
                if (survey.selected_stdin) return error.DuplicateStdin;
                survey.selected_stdin = true;
            },
            .image, .image_bytes => survey.has_image = true,
        };
        return survey;
    }

    /// Whether piped standard input that no operand names joins the message: it does when it holds
    /// bytes and the operands give no text of their own, which would leave it unread.
    pub fn takesPiped(self: Survey, nonempty: bool) error{UnselectedStdin}!bool {
        if (self.selected_stdin or !nonempty) return false;
        if (self.explicit_text) return error.UnselectedStdin;
        return true;
    }

    /// A text-only message must hold text and fit a stored content; images carry their own bounds.
    pub fn check(self: Survey, length: u64) error{ EmptyMessageInput, ContentTooLarge }!void {
        if (self.has_image) return;
        if (length == 0) return error.EmptyMessageInput;
        if (length > protocol.max_sqlite_content_bytes) return error.ContentTooLarge;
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

test "a message without operands takes inline text that fits, else standard input for -, else the named file" {
    const Want = error{ContentTooLarge}!TextSource;
    const Row = struct { text: ?[]const u8, path: []const u8, want: Want };
    const byte: u8 = 'x';
    // Only the length is judged, so these stand for texts at and past the bound without holding them.
    const largest = @as([*]const u8, @ptrCast(&byte))[0..protocol.max_sqlite_content_bytes];
    const too_large = @as([*]const u8, @ptrCast(&byte))[0 .. protocol.max_sqlite_content_bytes + 1];
    const hi: []const u8 = "hi";
    const empty: []const u8 = "";
    const notes: []const u8 = "notes.md";
    const dotted: []const u8 = "./-";
    for ([_]Row{
        .{ .text = hi, .path = "-", .want = .{ .inline_text = hi } },
        .{ .text = empty, .path = notes, .want = .{ .inline_text = empty } },
        .{ .text = largest, .path = "", .want = .{ .inline_text = largest } },
        .{ .text = too_large, .path = "-", .want = error.ContentTooLarge },
        .{ .text = null, .path = "-", .want = .stdin },
        .{ .text = null, .path = notes, .want = .{ .file = notes } },
        .{ .text = null, .path = dotted, .want = .{ .file = dotted } },
    }) |row| {
        const got = TextSource.of(row.text, row.path);
        if (row.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
    }
}
