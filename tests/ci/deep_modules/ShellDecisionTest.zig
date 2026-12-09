const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("Diagnostic.zig");
const Fixture = @import("Fixture.zig");
const References = @import("References.zig");
const ShellDecision = @import("ShellDecision.zig");
const Sources = @import("Sources.zig");
const TestCode = @import("TestCode.zig");

const testing = std.testing;

const main_text = "const shell = @import(\"shell.zig\");\npub fn run() void {\n    shell.go();\n}\n";

/// Eleven decisions, one past the limit.
const eleven =
    \\    if (n == 1) return 1;
    \\    if (n == 2) return 2;
    \\    if (n == 3) return 3;
    \\    if (n == 4) return 4;
    \\    if (n == 5) return 5;
    \\    if (n == 6) return 6;
    \\    if (n == 7) return 7;
    \\    if (n == 8) return 8;
    \\    if (n == 9) return 9;
    \\    if (n == 10) return 10;
    \\    if (n == 11) return 11;
;

/// Ten decisions, at the limit.
const ten =
    \\    if (n == 1) return 1;
    \\    if (n == 2) return 2;
    \\    if (n == 3) return 3;
    \\    if (n == 4) return 4;
    \\    if (n == 5) return 5;
    \\    if (n == 6) return 6;
    \\    if (n == 7) return 7;
    \\    if (n == 8) return 8;
    \\    if (n == 9) return 9;
    \\    if (n == 10) return 10;
;

fn found(arena: Allocator, shell: []const u8) ![]const Diagnostic.Diagnostic {
    const loaded = try Fixture.load(arena, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/shell.zig", .text = shell },
    }, "src/main.zig");
    const all = try References.collect(arena, &loaded.sources, &loaded.items);
    const refs = try TestCode.production(arena, &loaded.sources, &loaded.items, all);
    return ShellDecision.check(arena, &loaded.sources, &loaded.items, refs, null);
}

fn expectKeys(arena: Allocator, want: []const []const u8, shell: []const u8) !void {
    const got = try found(arena, shell);
    var keys: std.ArrayList([]const u8) = .empty;
    for (got) |d| try keys.append(arena, d.key);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try testing.expectEqual(want.len, keys.items.len);
    for (want, keys.items) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "a function past the limit is flagged only when it does I/O, directly or through a call it makes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectKeys(arena.allocator(), &.{ "shell.builtinCall", "shell.calls", "shell.direct", "shell.posix", "shell.sqlite" }, "const std = @import(\"std\");\n" ++
        "const c = @import(\"sqlite\");\n" ++
        "pub fn go() void {}\n" ++
        // `io` value in the parameters.
        "pub fn direct(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // At the limit: not flagged.
        "pub fn atLimit(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ ten ++ "\n    return 0;\n}\n" ++
        // No I/O at all: a core-like function, not flagged.
        "pub fn pure(n: u8) u8 {\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // I/O through a first-party call.
        "fn write(io: std.Io) void {\n    _ = io;\n}\n" ++
        "pub fn calls(n: u8) u8 {\n    write(undefined);\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // `@call` calls the function it names.
        "pub fn builtinCall(n: u8) u8 {\n    @call(.auto, write, .{undefined});\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // Naming an I/O function as a value (a handler, a callback) does not run it: not flagged.
        "const Handler = struct { on: *const fn (std.Io) void };\n" ++
        "pub fn names(n: u8) u8 {\n    const handler: Handler = .{ .on = write };\n    _ = handler;\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // An operating-system namespace.
        "pub fn posix(n: u8) u8 {\n    _ = std.posix.getpid();\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // A C function.
        "pub fn sqlite(n: u8) u8 {\n    _ = c.step();\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        // Plain values from std.Io and std.fs.path are not I/O.
        "pub fn values(w: *std.Io.Writer, n: u8) u8 {\n    _ = w;\n    _ = std.fs.path.isAbsolute(\"/\");\n    _ = std.Io.net.Ip4Address.parse(\"1.2.3.4\", 0);\n    _ = std.time.ns_per_ms;\n" ++ eleven ++ "\n    return 0;\n}\n");
}

test "a `c` that is no translated C module does no I/O" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectKeys(arena.allocator(), &.{}, "pub fn go() void {}\n" ++
        "pub fn context(c: anytype, n: u8) u8 {\n    _ = c.width(n);\n" ++ eleven ++ "\n    return 0;\n}\n");
}

test "try, unreachable and passing an error on decide nothing; a switch counts once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectKeys(arena.allocator(), &.{"shell.handles"}, "const std = @import(\"std\");\n" ++
        "pub fn go() void {}\n" ++
        "fn get(io: std.Io) !?u8 {\n    _ = io;\n    return 1;\n}\n" ++
        // Nine ifs, then nothing that decides: stays at the limit.
        "pub fn plumbs(io: std.Io, n: u8) !u8 {\n" ++ ten["    if (n == 1) return 1;\n".len..] ++
        "\n    const a = (try get(io)) orelse unreachable;\n" ++
        "    const b = get(io) catch unreachable;\n" ++
        "    const d = get(io) catch |err| return err;\n" ++
        "    _ = .{ a, b, d };\n" ++
        "    return switch (n) {\n        0 => 0,\n        1 => 1,\n        2 => 2,\n        else => 3,\n    };\n}\n" ++
        // The same nine ifs, then two handled failures: past the limit.
        "pub fn handles(io: std.Io, n: u8) !u8 {\n" ++ ten["    if (n == 1) return 1;\n".len..] ++
        "\n    const a = (try get(io)) orelse 0;\n" ++
        "    const b = get(io) catch null;\n" ++
        "    _ = .{ a, b };\n    return 0;\n}\n");
}

test "a function only test code runs is not flagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectKeys(arena.allocator(), &.{}, "const std = @import(\"std\");\n" ++
        "pub fn go() void {}\n" ++
        "pub fn fixture(io: std.Io, n: u8) !u8 {\n    _ = io;\n    try std.testing.expect(true);\n" ++ eleven ++ "\n    return 0;\n}\n");
}

test "the finding names the count, the limit and why the function does I/O" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try found(arena.allocator(), "const std = @import(\"std\");\n" ++
        "pub fn go() void {}\n" ++
        "fn write(io: std.Io) void {\n    _ = io;\n}\n" ++
        "pub const Job = struct {\n    pub fn run(self: *Job, n: u8) u8 {\n        _ = self;\n        write(undefined);\n" ++ eleven ++ "\n        return 0;\n    }\n};\n");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("shell.Job.run", got[0].key);
    try testing.expectEqualStrings("`Job.run` does I/O and makes 11 decisions; a function that does I/O makes at most 10", got[0].message);
    try testing.expectEqualStrings("it reaches I/O through `shell.write`", got[0].notes[0]);
}
