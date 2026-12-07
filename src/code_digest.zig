//! What a Zig source contributes to the code that runs outside its tests: the tokens outside `test`
//! blocks, and the relative `.zig` files those tokens import. Comments, doc comments, formatting and
//! tests change neither. build/product.zig keys the Store statement table with it.
const std = @import("std");
const Tokenizer = std.zig.Tokenizer;
const Token = std.zig.Token;

/// Feeds every code token outside `test` blocks and comments to `hash` (anything with `update([]const u8)`),
/// each followed by a 0 byte, so the digest moves only when that code does.
pub fn hashCode(hash: anytype, source: [:0]const u8) void {
    var tokens: Code = .{ .tokenizer = .init(source) };
    while (tokens.next()) |token| {
        hash.update(source[token.loc.start..token.loc.end]);
        hash.update(&.{0});
    }
}

/// What a file names outside `test` blocks: a relative `.zig` file, a named module, or an embedded file.
pub const Input = union(enum) { file: []const u8, module: []const u8, embed: []const u8 };

/// Calls `found.add(input)` for each `@import("...")` and `@embedFile("...")` outside `test` blocks, as written.
pub fn eachImport(found: anytype, source: [:0]const u8) !void {
    var tokens: Code = .{ .tokenizer = .init(source) };
    while (tokens.next()) |token| {
        if (token.tag != .builtin) continue;
        const builtin = source[token.loc.start..token.loc.end];
        const embed = std.mem.eql(u8, builtin, "@embedFile");
        if (!embed and !std.mem.eql(u8, builtin, "@import")) continue;
        const open = tokens.next() orelse return;
        if (open.tag != .l_paren) continue;
        const name = tokens.next() orelse return;
        if (name.tag != .string_literal) continue;
        const path = source[name.loc.start + 1 .. name.loc.end - 1];
        try found.add(if (embed) Input{ .embed = path } else if (std.mem.endsWith(u8, path, ".zig")) Input{ .file = path } else Input{ .module = path });
    }
}

/// The source's tokens with doc comments and `test` declarations (name and body) left out.
const Code = struct {
    tokenizer: Tokenizer,

    fn next(code: *Code) ?Token {
        while (true) {
            const token = code.tokenizer.next();
            switch (token.tag) {
                .eof => return null,
                .doc_comment, .container_doc_comment => {},
                .keyword_test => code.skipBody(),
                else => return token,
            }
        }
    }

    fn skipBody(code: *Code) void {
        var depth: usize = 0;
        while (true) {
            const token = code.tokenizer.next();
            switch (token.tag) {
                .eof => return,
                .l_brace => depth += 1,
                .r_brace => {
                    depth -|= 1;
                    if (depth == 0) return;
                },
                else => {},
            }
        }
    }
};

const Sha = std.crypto.hash.sha2.Sha256;

fn digestOf(source: [:0]const u8) [Sha.digest_length]u8 {
    var hash = Sha.init(.{});
    hashCode(&hash, source);
    return hash.finalResult();
}

test "code digest ignores comments, doc comments, formatting and tests, and moves with code" {
    const base = digestOf("const a = 1;\npub fn f() u32 { return a; }\n");
    const same = [_][:0]const u8{
        "// note\nconst a = 1;\n/// doc\npub fn f() u32 {\n    return a;\n}\n",
        "const a = 1;\npub fn f() u32 { return a; }\ntest \"f\" { const x = struct { fn g() void {} }; _ = x; }\n",
        "const a = 1;\ntest { if (true) {} }\npub fn f() u32 { return a; }\n",
    };
    for (same) |source| try std.testing.expectEqual(base, digestOf(source));
    const moved = [_][:0]const u8{
        "const a = 2;\npub fn f() u32 { return a; }\n",
        "const a = 1;\npub fn f() u32 { return a + 0; }\n",
        "const a = 1;\npub fn f() u32 { return a; }\nconst b = \"test { }\";\n",
        "const a = 1;\npub fn ff() u32 { return a; }\n",
    };
    for (moved) |source| try std.testing.expect(!std.mem.eql(u8, &base, &digestOf(source)));
}

test "imports outside tests are the files, modules and embedded files the code names" {
    const Found = struct {
        inputs: std.ArrayList(Input) = .empty,
        pub fn add(found: *@This(), input: Input) !void {
            try found.inputs.append(std.testing.allocator, input);
        }
    };
    var found: Found = .{};
    defer found.inputs.deinit(std.testing.allocator);
    try eachImport(&found,
        \\const std = @import("std");
        \\const a = @import("a.zig");
        \\// const c = @import("c.zig");
        \\pub const b = @import("../b.zig").B;
        \\const sql = @embedFile("x.sql");
        \\test { _ = @import("only_tests.zig"); _ = @import("url"); _ = @embedFile("y.sql"); }
        \\const url = @import("url");
    );
    const expected = [_]Input{ .{ .module = "std" }, .{ .file = "a.zig" }, .{ .file = "../b.zig" }, .{ .embed = "x.sql" }, .{ .module = "url" } };
    try std.testing.expectEqual(expected.len, found.inputs.items.len);
    for (expected, found.inputs.items) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        try std.testing.expectEqualStrings(switch (want) {
            inline else => |path| path,
        }, switch (got) {
            inline else => |path| path,
        });
    }
}
