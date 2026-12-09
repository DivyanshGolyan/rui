const std = @import("std");
const Root = @import("schema_json.zig").Root;

pub const Content = enum { metadata, awaiting_quote, awaiting_schema, awaiting_part, capturing, capturing_schema, capturing_part };
pub const Lexical = enum { plain, string, escape };
pub const Captured = enum { string, schema };

pub const Lex = struct {
    lexical: Lexical,
    emit: ?u8,
    boundary: bool = false,
};

pub const Action = union(enum) {
    skip,
    invalid,
    open_string,
    open_schema,
    open_part,
    capture: Captured,
    capture_part,
    lex: Lex,
};

pub const Scan = struct {
    content: Content,
    lexical: Lexical,
    root: Root,
    metadata: []const u8,
};

pub fn step(scan: Scan, byte: u8) Action {
    return switch (scan.content) {
        .metadata => .{ .lex = lex(scan, byte) },
        .awaiting_quote, .awaiting_schema => switch (byte) {
            ' ', '\t', '\r', '\n' => .skip,
            '"', '{', '[' => if (scan.content == .awaiting_quote)
                if (byte == '"') .open_string else .invalid
            else if (byte == opener(scan.root)) .open_schema else .invalid,
            'n' => .{ .lex = lex(scan, byte) },
            else => .invalid,
        },
        .awaiting_part => switch (byte) {
            ' ', '\t', '\r', '\n' => .skip,
            '"' => .open_part,
            else => .invalid,
        },
        .capturing => .{ .capture = .string },
        .capturing_schema => .{ .capture = .schema },
        .capturing_part => .capture_part,
    };
}

pub fn placeholder(captured: Captured) []const u8 {
    return switch (captured) {
        .string => "\"\"",
        .schema => "[]",
    };
}

fn opener(root: Root) u8 {
    return switch (root) {
        .object => '{',
        .array => '[',
    };
}

fn lex(scan: Scan, byte: u8) Lex {
    return switch (scan.lexical) {
        .plain => switch (byte) {
            ' ', '\t', '\r', '\n' => .{ .lexical = .plain, .emit = if (std.mem.endsWith(u8, scan.metadata, " ")) null else ' ' },
            '"' => .{ .lexical = .string, .emit = byte },
            '{', '}', '[', ']', ',', ':' => .{ .lexical = .plain, .emit = byte, .boundary = true },
            else => .{ .lexical = .plain, .emit = byte },
        },
        .string => switch (byte) {
            '"' => .{ .lexical = .plain, .emit = byte, .boundary = true },
            '\\' => .{ .lexical = .escape, .emit = byte },
            else => .{ .lexical = .string, .emit = byte },
        },
        .escape => .{ .lexical = .string, .emit = byte },
    };
}

test "a request body's metadata collapses whitespace outside strings, keeps escapes inside them, and marks each JSON boundary" {
    const Row = struct { lexical: Lexical, byte: u8, metadata: []const u8 = "{", want: Lex };
    for ([_]Row{
        .{ .lexical = .plain, .byte = ' ', .want = .{ .lexical = .plain, .emit = ' ' } },
        .{ .lexical = .plain, .byte = '\t', .want = .{ .lexical = .plain, .emit = ' ' } },
        .{ .lexical = .plain, .byte = '\r', .want = .{ .lexical = .plain, .emit = ' ' } },
        .{ .lexical = .plain, .byte = '\n', .metadata = "", .want = .{ .lexical = .plain, .emit = ' ' } },
        .{ .lexical = .plain, .byte = '\n', .metadata = "{ ", .want = .{ .lexical = .plain, .emit = null } },
        .{ .lexical = .plain, .byte = '"', .want = .{ .lexical = .string, .emit = '"' } },
        .{ .lexical = .plain, .byte = '{', .want = .{ .lexical = .plain, .emit = '{', .boundary = true } },
        .{ .lexical = .plain, .byte = '}', .want = .{ .lexical = .plain, .emit = '}', .boundary = true } },
        .{ .lexical = .plain, .byte = '[', .want = .{ .lexical = .plain, .emit = '[', .boundary = true } },
        .{ .lexical = .plain, .byte = ']', .want = .{ .lexical = .plain, .emit = ']', .boundary = true } },
        .{ .lexical = .plain, .byte = ',', .want = .{ .lexical = .plain, .emit = ',', .boundary = true } },
        .{ .lexical = .plain, .byte = ':', .want = .{ .lexical = .plain, .emit = ':', .boundary = true } },
        .{ .lexical = .plain, .byte = 't', .want = .{ .lexical = .plain, .emit = 't' } },
        .{ .lexical = .plain, .byte = '\\', .want = .{ .lexical = .plain, .emit = '\\' } },
        .{ .lexical = .string, .byte = '"', .want = .{ .lexical = .plain, .emit = '"', .boundary = true } },
        .{ .lexical = .string, .byte = '\\', .want = .{ .lexical = .escape, .emit = '\\' } },
        .{ .lexical = .string, .byte = ' ', .metadata = "{ ", .want = .{ .lexical = .string, .emit = ' ' } },
        .{ .lexical = .string, .byte = '{', .want = .{ .lexical = .string, .emit = '{' } },
        .{ .lexical = .escape, .byte = '"', .want = .{ .lexical = .string, .emit = '"' } },
        .{ .lexical = .escape, .byte = '\\', .want = .{ .lexical = .string, .emit = '\\' } },
        .{ .lexical = .escape, .byte = 'n', .want = .{ .lexical = .string, .emit = 'n' } },
    }) |row| try std.testing.expectEqual(Action{ .lex = row.want }, step(.{ .content = .metadata, .lexical = row.lexical, .root = .object, .metadata = row.metadata }, row.byte));
}

test "an awaited content value skips whitespace, opens only on its own opener, reads null as metadata, and refuses anything else" {
    const Row = struct { content: Content, root: Root = .object, byte: u8, want: Action };
    for ([_]Row{
        .{ .content = .awaiting_quote, .byte = ' ', .want = .skip },
        .{ .content = .awaiting_quote, .byte = '\t', .want = .skip },
        .{ .content = .awaiting_quote, .byte = '\r', .want = .skip },
        .{ .content = .awaiting_quote, .byte = '\n', .want = .skip },
        .{ .content = .awaiting_quote, .byte = '"', .want = .open_string },
        .{ .content = .awaiting_quote, .byte = '{', .want = .invalid },
        .{ .content = .awaiting_quote, .byte = '[', .want = .invalid },
        .{ .content = .awaiting_quote, .byte = 'n', .want = .{ .lex = .{ .lexical = .plain, .emit = 'n' } } },
        .{ .content = .awaiting_quote, .byte = 't', .want = .invalid },
        .{ .content = .awaiting_quote, .byte = '1', .want = .invalid },
        .{ .content = .awaiting_schema, .byte = ' ', .want = .skip },
        .{ .content = .awaiting_schema, .byte = '{', .want = .open_schema },
        .{ .content = .awaiting_schema, .byte = '[', .want = .invalid },
        .{ .content = .awaiting_schema, .byte = '"', .want = .invalid },
        .{ .content = .awaiting_schema, .root = .array, .byte = '[', .want = .open_schema },
        .{ .content = .awaiting_schema, .root = .array, .byte = '{', .want = .invalid },
        .{ .content = .awaiting_schema, .root = .array, .byte = 'n', .want = .{ .lex = .{ .lexical = .plain, .emit = 'n' } } },
        .{ .content = .awaiting_schema, .byte = '}', .want = .invalid },
        .{ .content = .awaiting_part, .byte = '\n', .want = .skip },
        .{ .content = .awaiting_part, .byte = '"', .want = .open_part },
        .{ .content = .awaiting_part, .byte = 'n', .want = .invalid },
        .{ .content = .awaiting_part, .byte = '{', .want = .invalid },
        .{ .content = .capturing, .byte = '"', .want = .{ .capture = .string } },
        .{ .content = .capturing, .byte = ' ', .want = .{ .capture = .string } },
        .{ .content = .capturing_schema, .byte = '}', .want = .{ .capture = .schema } },
        .{ .content = .capturing_part, .byte = '"', .want = .capture_part },
        .{ .content = .metadata, .byte = '"', .want = .{ .lex = .{ .lexical = .string, .emit = '"' } } },
    }) |row| try std.testing.expectEqual(row.want, step(.{ .content = row.content, .lexical = .plain, .root = row.root, .metadata = "{" }, row.byte));
}

test "a captured value leaves an empty value of its own shape in the metadata" {
    try std.testing.expectEqualStrings("\"\"", placeholder(.string));
    try std.testing.expectEqualStrings("[]", placeholder(.schema));
}
