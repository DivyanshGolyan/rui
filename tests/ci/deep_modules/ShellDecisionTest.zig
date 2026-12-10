const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("Diagnostic.zig");
const Fixture = @import("Fixture.zig");
const References = @import("References.zig");
const ShellDecision = @import("ShellDecision.zig");
const Sources = @import("Sources.zig");
const TestCode = @import("TestCode.zig");

const testing = std.testing;

const limit = 10;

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

/// Six decisions: two functions of six together pass the limit.
const six = eleven[0 .. 6 * "    if (n == 1) return 1;\n".len];

fn found(arena: Allocator, shell: []const u8) ![]const Diagnostic.Diagnostic {
    return foundWith(arena, shell, "pub fn touch(n: u8) void {\n    _ = n;\n}\n");
}

/// Findings over `src/shell.zig` and a second file, `src/other.zig`, that the shell may import.
fn foundWith(arena: Allocator, shell: []const u8, other: []const u8) ![]const Diagnostic.Diagnostic {
    const loaded = try Fixture.load(arena, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/shell.zig", .text = shell },
        .{ .path = "src/other.zig", .text = other },
    }, "src/main.zig");
    const all = try References.collect(arena, &loaded.sources, &loaded.items);
    const refs = try TestCode.production(arena, &loaded.sources, &loaded.items, all);
    return ShellDecision.check(arena, &loaded.sources, &loaded.items, refs, try TestCode.reachedOnlyFromTests(arena, &loaded.sources, &loaded.items, all), null, limit);
}

fn expectKeys(arena: Allocator, want: []const []const u8, shell: []const u8) !void {
    return expectKeysWith(arena, want, shell, "pub fn touch(n: u8) void {\n    _ = n;\n}\n");
}

fn expectKeysWith(arena: Allocator, want: []const []const u8, shell: []const u8, other: []const u8) !void {
    const got = try foundWith(arena, shell, other);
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
        "    const b = get(io) catch |err| if (err == error.Overflow) 1 else 2;\n" ++
        "    _ = .{ a, b };\n    return 0;\n}\n");
}

test "a catch that only names the failure as its own fact decides nothing; a fallback value or more still counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "const std = @import(\"std\");\n" ++
        "pub fn go() void {}\n" ++
        "fn get(io: std.Io) !u8 {\n    _ = io;\n    return 1;\n}\n" ++
        "fn fallback() u8 {\n    return 0;\n}\n";
    // Ten ifs, then failures named by enum literals: stays at the limit.
    try expectKeys(arena.allocator(), &.{}, head ++
        "pub fn names(io: std.Io, n: u8) !u8 {\n" ++ ten ++
        "\n    const a = get(io) catch .unreadable;\n" ++
        "    const b = get(io) catch .failed;\n" ++
        "    _ = .{ a, b };\n    return 0;\n}\n");
    // Ten ifs, then one handler of each other shape: each passes the limit.
    const handlers = [_][]const u8{ "null", "false", "true", "0", "\"none\"", "'x'", "fallback()", "|err| @intFromError(err)", "|err| if (err == error.Overflow) 1 else 2", "(.unreadable)", "undefined" };
    for (handlers) |handler| {
        errdefer std.debug.print("handler: {s}\n", .{handler});
        const source = try std.fmt.allocPrint(arena.allocator(), "{s}pub fn handles(io: std.Io, n: u8) !u8 {{\n{s}\n    const a = get(io) catch {s};\n    _ = a;\n    return 0;\n}}\n", .{ head, ten, handler });
        try expectKeys(arena.allocator(), &.{"shell.handles"}, source);
    }
}

test "a comptime if, a while (true) and a handler that passes errors on or names one fact decide nothing; near misses still count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "const std = @import(\"std\");\n" ++
        "const builtin = @import(\"builtin\");\n" ++
        "pub fn go() void {}\n" ++
        "fn get(io: std.Io) !u8 {\n    _ = io;\n    return 1;\n}\n" ++
        "fn other() void {}\n";
    // Each shape after ten ifs: a free one keeps the function at the limit, a counted one passes it.
    const Case = struct { shape: []const u8, counts: bool };
    const cases = [_]Case{
        .{ .shape = "if (comptime builtin.os.tag == .linux) other() else other();", .counts = false },
        .{ .shape = "if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) other();", .counts = false },
        .{ .shape = "while (true) { break; }", .counts = false },
        .{ .shape = "const a = if (get(io)) |v| v else |_| .unreadable;\n    _ = a;", .counts = false },
        .{ .shape = "const a = if (get(io)) |v| v else |err| .unreadable;\n    _ = a;", .counts = false },
        .{ .shape = "const a = if (get(io)) |v| v else |err| if (err == error.OutOfMemory) return err else .unreadable;\n    _ = a;", .counts = false },
        .{ .shape = "const a = get(io) catch |err| if (err == error.OutOfMemory or err == error.Canceled) return err else .unreadable;\n    _ = a;", .counts = false },
        .{ .shape = "const a = get(io) catch |err| switch (err) {\n        error.OutOfMemory => return err,\n        else => .unreadable,\n    };\n    _ = a;", .counts = false },
        .{ .shape = "const a = get(io) catch |err| switch (err) {\n        error.OutOfMemory => .unreadable,\n        else => .unreadable,\n    };\n    _ = a;", .counts = false },
        // A runtime condition, a loop that tests, and a runtime if inside a comptime one.
        .{ .shape = "if (n == 0) other();", .counts = true },
        .{ .shape = "while (n == 0) { break; }", .counts = true },
        .{ .shape = "if (comptime builtin.os.tag == .linux) { if (n == 0) other(); }", .counts = true },
        // Fallback values, a call, two different facts, another error returned, a condition that asks more.
        .{ .shape = "const a = if (get(io)) |v| v else |err| false;\n    _ = .{ a, err };", .counts = true },
        .{ .shape = "const a = if (get(io)) |v| v else |err| if (err == error.OutOfMemory) return err else null;\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| if (err == error.Canceled) .cancelled else .unavailable;\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| if (err == error.OutOfMemory) return error.Failed else .unreadable;\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| if (n == 0) return err else .unreadable;\n    _ = a;", .counts = true },
        .{ .shape = "const last = get(io);\n    const a = get(io) catch |err| if (last == error.OutOfMemory) return err else .unreadable;\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| switch (err) {\n        error.OutOfMemory => return err,\n        else => blk: {\n            other();\n            break :blk .unreadable;\n        },\n    };\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| if (err == error.OutOfMemory) return err;\n    _ = a;", .counts = true },
        // Only the free part is free: a decision inside the loop, or in the success branch, still counts.
        .{ .shape = "while (true) { if (n == 0) break; }", .counts = true },
        .{ .shape = "const a = if (get(io)) |v| (if (n == 0) v else 0) else |err| .unreadable;\n    _ = a;", .counts = true },
        // A switch over something else, or prongs that are no plain errors.
        .{ .shape = "const a = get(io) catch |err| switch (n) {\n        0 => return err,\n        else => .unreadable,\n    };\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| switch (err) {\n        error.OutOfMemory => |e| return e,\n        else => .unreadable,\n    };\n    _ = a;", .counts = true },
        .{ .shape = "const a = get(io) catch |err| switch (err) {\n        error.OutOfMemory => return err,\n        else => if (n == 0) .unreadable else .unreadable,\n    };\n    _ = a;", .counts = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("shape: {s}\n", .{case.shape});
        const source = try std.fmt.allocPrint(arena.allocator(), "{s}pub fn shaped(io: std.Io, n: u8) !u8 {{\n{s}\n    {s}\n    return 0;\n}}\n", .{ head, ten, case.shape });
        const want: []const []const u8 = if (case.counts) &.{"shell.shaped"} else &.{};
        try expectKeys(arena.allocator(), want, source);
    }
}

test "every free handler is free however many come before it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var body: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..100) |_| try body.writer.writeAll("    _ = get(io) catch |err| if (err == error.OutOfMemory) return err else .unreadable;\n");
    const source = try std.fmt.allocPrint(arena.allocator(), "const std = @import(\"std\");\npub fn go() void {{}}\nfn get(io: std.Io) !u8 {{\n    _ = io;\n    return 1;\n}}\npub fn many(io: std.Io, n: u8) !u8 {{\n{s}\n{s}    return 0;\n}}\n", .{ ten, body.written() });
    try expectKeys(arena.allocator(), &.{}, source);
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
    try testing.expectEqualStrings("`Job.run` does I/O and makes 11 decisions; a function that does I/O, with the I/O helpers only it calls, makes at most 10", got[0].message);
    try testing.expectEqualStrings("it reaches I/O through `shell.write`", got[0].notes[0]);
    try testing.expectEqualStrings("its count includes the I/O helpers only it calls: `write`", got[0].notes[1]);
}

test "an I/O helper that only one I/O function in its file calls counts toward that caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const io_fn = "pub fn go() void {}\nconst std = @import(\"std\");\n";
    // Split in two, then in three: the decisions still add up on the caller, and no helper is flagged alone.
    try expectKeys(arena.allocator(), &.{ "shell.chain", "shell.split" }, io_fn ++
        "fn part(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub fn split(io: std.Io, n: u8) u8 {\n    _ = part(io, n);\n" ++ six ++ "\n    return 0;\n}\n" ++
        "fn leaf(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six[0 .. 4 * "    if (n == 1) return 1;\n".len] ++ "\n    return 0;\n}\n" ++
        "fn middle(io: std.Io, n: u8) u8 {\n    _ = leaf(io, n);\n" ++ six[0 .. 4 * "    if (n == 1) return 1;\n".len] ++ "\n    return 0;\n}\n" ++
        "pub fn chain(io: std.Io, n: u8) u8 {\n    _ = middle(io, n);\n" ++ six[0 .. 4 * "    if (n == 1) return 1;\n".len] ++ "\n    return 0;\n}\n");
    // A helper two functions call, a helper with no I/O, and the handlers of a switch stand on their own.
    try expectKeys(arena.allocator(), &.{}, io_fn ++
        "fn shared(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub fn first(io: std.Io, n: u8) u8 {\n    _ = shared(io, n);\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub fn second(io: std.Io, n: u8) u8 {\n    _ = shared(io, n);\n" ++ six ++ "\n    return 0;\n}\n" ++
        "fn decide(n: u8) u8 {\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub fn judged(io: std.Io, n: u8) u8 {\n    _ = io;\n    _ = decide(n);\n" ++ six ++ "\n    return 0;\n}\n" ++
        "const Command = union(enum) { read: u8, write: u8 };\n" ++
        "fn onRead(io: std.Io, n: u8) !void {\n    _ = io;\n" ++ six ++ "\n}\n" ++
        "fn onWrite(io: std.Io, n: *const u8) !void {\n    _ = io;\n    _ = n;\n}\n" ++
        "pub fn route(io: std.Io, command: Command, n: u8) !void {\n" ++ six ++ "\n    switch (command) {\n        .read => |r| try onRead(io, r),\n        .write => |*w| return onWrite(io, w),\n    }\n}\n");
}

test "a test-only caller does not stop an I/O helper folding into its one production caller; a second production caller does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "pub fn go() void {}\nconst std = @import(\"std\");\n" ++
        "fn part(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ eleven ++ "\n    return 0;\n}\n" ++
        "pub fn split(io: std.Io, n: u8) u8 {\n    return part(io, n);\n}\n";
    try expectKeys(arena.allocator(), &.{"shell.split"}, head ++
        "fn driver(io: std.Io) u8 {\n    return part(io, 0);\n}\n" ++
        "test \"fixture\" {\n    _ = driver(undefined);\n}\n");
    try expectKeys(arena.allocator(), &.{"shell.part"}, head ++
        "pub fn also(io: std.Io) u8 {\n    return part(io, 0);\n}\n");
}

test "an I/O helper in another file is that module's own and never folds into its caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try expectKeysWith(arena.allocator(), &.{}, "pub fn go() void {}\nconst std = @import(\"std\");\nconst other = @import(\"other.zig\");\n" ++
        "pub fn entry(io: std.Io, n: u8) u8 {\n    _ = other.helper(io, n);\n" ++ six ++ "\n    return 0;\n}\n", "const std = @import(\"std\");\n" ++
        "pub fn helper(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six ++ "\n    return 0;\n}\n");
}

test "a finding with folded helpers names them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try found(arena.allocator(), "pub fn go() void {}\nconst std = @import(\"std\");\n" ++
        "fn part(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub fn split(io: std.Io, n: u8) u8 {\n    _ = part(io, n);\n" ++ six ++ "\n    return 0;\n}\n");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("`split` does I/O and makes 12 decisions; a function that does I/O, with the I/O helpers only it calls, makes at most 10", got[0].message);
    try testing.expectEqualStrings("its count includes the I/O helpers only it calls: `part`", got[0].notes[1]);
}

test "folding over the rest of the call shapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "pub fn go() void {}\nconst std = @import(\"std\");\n";
    // Helpers that only call each other: the first stands and carries both.
    try expectKeys(arena.allocator(), &.{"shell.ping"}, head ++
        "fn ping(io: std.Io, n: u8) u8 {\n    _ = pong(io, n);\n" ++ six ++ "\n    return 0;\n}\n" ++
        "fn pong(io: std.Io, n: u8) u8 {\n    _ = ping(io, n);\n" ++ six ++ "\n    return 0;\n}\n");
    // A function that calls itself is its own count.
    try expectKeys(arena.allocator(), &.{"shell.again"}, head ++
        "pub fn again(io: std.Io, n: u8) u8 {\n    _ = again(io, n);\n" ++ eleven ++ "\n    return 0;\n}\n");
    // A method's helper method folds into it, through `self.`.
    try expectKeys(arena.allocator(), &.{"shell.Job.run"}, head ++
        "pub const Job = struct {\n    io: std.Io,\n" ++
        "    fn part(self: *Job, n: u8) u8 {\n        _ = self.io;\n" ++ six ++ "\n        return 0;\n    }\n" ++
        "    pub fn run(self: *Job, n: u8) u8 {\n        _ = self.part(n);\n" ++ six ++ "\n        return 0;\n    }\n};\n");
    // A function also named as a value stands alone.
    try expectKeys(arena.allocator(), &.{}, head ++
        "fn handler(io: std.Io, n: u8) u8 {\n    _ = io;\n" ++ six ++ "\n    return 0;\n}\n" ++
        "pub const table = [_]*const fn (std.Io, u8) u8{handler};\n" ++
        "pub fn caller(io: std.Io, n: u8) u8 {\n    _ = handler(io, n);\n" ++ six ++ "\n    return 0;\n}\n");
    // A prong that does more than hand the case on is no dispatch: its callee folds into the switch.
    try expectKeys(arena.allocator(), &.{"shell.block"}, head ++
        "fn step(io: std.Io, n: u8) !void {\n    _ = io;\n" ++ six ++ "\n}\n" ++
        "pub fn block(io: std.Io, n: u8) !void {\n" ++ six ++ "\n    switch (n) {\n        0 => {\n            try step(io, n);\n        },\n        else => {},\n    }\n}\n");
}

fn expectDecisions(arena: Allocator, head: []const u8, params: []const u8, shape: []const u8, want: usize) !void {
    return expectDecisionsWith(arena, head, params, shape, want, "pub fn touch(n: u8) void {\n    _ = n;\n}\n");
}

fn expectDecisionsWith(arena: Allocator, head: []const u8, params: []const u8, shape: []const u8, want: usize, other: []const u8) !void {
    errdefer std.debug.print("shape: {s}\nwant: {d}\n", .{ shape, want });
    for ([_]usize{ 0, 1 }) |extra| {
        var body: std.Io.Writer.Allocating = .init(arena);
        for (0..10 - want + extra) |i| try body.writer.print("    if (n == {d}) return {d};\n", .{ i + 1, i + 1 });
        const source = try std.fmt.allocPrint(arena, "{s}pub fn shaped(io: std.Io, n: u8{s}) !u8 {{\n{s}    {s}\n    return 0;\n}}\n", .{ head, params, body.written(), shape });
        const keys: []const []const u8 = if (extra == 1) &.{"shell.shaped"} else &.{};
        try expectKeysWith(arena, keys, source, other);
    }
}

test "a condition over comptime parameters, type names and literals decides nothing; one that reads a run-time value still counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "const std = @import(\"std\");\n" ++
        "const other = @import(\"other.zig\");\n" ++
        "pub fn go() void {}\n" ++
        "fn get(io: std.Io) !u8 {\n    _ = io;\n    return 1;\n}\n" ++
        "fn noop() void {}\n" ++
        "const Bytes = struct { bytes: []const u8 };\n" ++
        "var global_flag = false;\n";
    const params = ", comptime T: type, comptime schema: bool, comptime limit: u8, Plain: type";
    const Case = struct { shape: []const u8, want: usize };
    const cases = [_]Case{
        .{ .shape = "if (T == Bytes) noop();", .want = 0 },
        .{ .shape = "if (T == []const u8 or T == Bytes) noop();", .want = 0 },
        .{ .shape = "if (T == other.Thing) noop();", .want = 0 },
        .{ .shape = "if (T == u8) noop() else if (T != bool) noop();", .want = 0 },
        .{ .shape = "if (schema) noop();", .want = 0 },
        .{ .shape = "if (!schema and limit != 0) noop();", .want = 0 },
        .{ .shape = "if (@hasDecl(T, \"uses_now\") or @hasField(T, \"bytes\")) noop();", .want = 0 },
        .{ .shape = "if (@typeInfo(T).int.signedness == .signed) noop();", .want = 0 },
        .{ .shape = "if (Plain == Bytes) noop();", .want = 0 },
        .{ .shape = "switch (@typeInfo(T)) {\n        .int => noop(),\n        else => {},\n    }", .want = 0 },
        .{ .shape = "const both = schema and limit == 3;\n    _ = both;", .want = 0 },
        .{ .shape = "if (comptime schema and limit == 3) noop();", .want = 0 },
        .{ .shape = "switch (comptime other.Thing.count) {\n        0 => noop(),\n        else => {},\n    }", .want = 0 },
        .{ .shape = "if (schema and n > 0) noop();", .want = 2 },
        .{ .shape = "if (T == Bytes and n == 0) noop();", .want = 2 },
        .{ .shape = "const copied = n;\n    if (copied == 0) noop();", .want = 1 },
        .{ .shape = "if (n == limit) noop();", .want = 1 },
        .{ .shape = "if (global_flag) noop();", .want = 1 },
        .{ .shape = "if (other.Thing.count == 0) noop();", .want = 1 },
        .{ .shape = "if (T.count == 0) noop();", .want = 1 },
        .{ .shape = "if (@sizeOf(T) == 4) noop();", .want = 1 },
        .{ .shape = "if (T == Bytes) {\n        if (n == 0) noop();\n    }", .want = 1 },
        .{ .shape = "switch (@typeInfo(T)) {\n        .int => |info| if (info.signedness == .signed) noop(),\n        else => {},\n    }", .want = 1 },
        .{ .shape = "switch (n) {\n        0 => noop(),\n        else => {},\n    }", .want = 1 },
        .{ .shape = "_ = get(io) catch if (schema) 0 else 1;", .want = 1 },
    };
    const other = "pub const Thing = struct {\n    pub var count: u8 = 0;\n    bytes: []const u8,\n};\n";
    for (cases) |case| try expectDecisionsWith(arena.allocator(), head, params, case.shape, case.want, other);
}

test "token-identical catch handlers in one function count once; differing, classifying or separate ones each count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "const std = @import(\"std\");\n" ++
        "pub fn go() void {}\n" ++
        "fn get(io: std.Io) !u8 {\n    _ = io;\n    return 1;\n}\n" ++
        "fn fail(err: anyerror) u8 {\n    _ = err;\n    return 0;\n}\n";
    const Case = struct { shape: []const u8, want: usize };
    const cases = [_]Case{
        .{ .shape = "_ = get(io) catch return 0;\n    _ = get(io) catch return 0;\n    _ = get(io) catch return 0;", .want = 1 },
        .{ .shape = "_ = get(io) catch |err| return fail(err);\n    _ = get(io) catch |err| return fail(err);", .want = 1 },
        .{ .shape = "_ = get(io) catch if (n == 0) return 0 else return 1;\n    _ = get(io) catch if (n == 0) return 0 else return 1;", .want = 2 },
        .{ .shape = "_ = get(io) catch return 0;\n    _ = (try get(io)) orelse 0;\n    _ = get(io) catch return 0;", .want = 2 },
        .{ .shape = "_ = get(io) catch return 0;\n    _ = get(io) catch return 1;", .want = 2 },
        .{ .shape = "_ = get(io) catch |err| return fail(err);\n    _ = get(io) catch |e| return fail(e);", .want = 2 },
        .{ .shape = "_ = get(io) catch return 0;\n    _ = get(io) catch return 0;\n    _ = get(io) catch return 1;", .want = 2 },
        .{ .shape = "_ = get(io) catch |err| switch (err) {\n        error.Overflow => return 0,\n        else => return 1,\n    };\n    _ = get(io) catch |err| switch (err) {\n        error.Overflow => return 0,\n        else => return 1,\n    };", .want = 4 },
        .{ .shape = "_ = get(io) catch |err| if (err == error.Overflow) return 0 else return 1;\n    _ = get(io) catch |err| if (err == error.Overflow) return 0 else return 1;", .want = 4 },
        .{ .shape = "_ = get(io) catch .unreadable;\n    _ = get(io) catch .unreadable;\n    _ = get(io) catch return 0;", .want = 1 },
    };
    for (cases) |case| try expectDecisions(arena.allocator(), head, "", case.shape, case.want);
    try expectKeys(arena.allocator(), &.{ "shell.first", "shell.second" }, head ++
        "pub fn first(io: std.Io, n: u8) !u8 {\n" ++ ten ++ "\n    _ = get(io) catch return 0;\n    return 0;\n}\n" ++
        "pub fn second(io: std.Io, n: u8) !u8 {\n" ++ ten ++ "\n    _ = get(io) catch return 0;\n    return 0;\n}\n");
}

test "a function that only test declarations and test code reach is test code; one production reaches, or nobody calls, still counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "const std = @import(\"std\");\n" ++
        "pub fn go() void {\n    _ = shared(undefined, 0);\n}\n" ++
        "pub fn also() void {\n    _ = shared(undefined, 1);\n}\n";
    const io_body = "    _ = io;\n" ++ eleven ++ "\n    return 0;\n}\n";
    try expectKeys(arena.allocator(), &.{ "shell.Probe.probe", "shell.orphan", "shell.ping", "shell.shared" }, head ++
        "fn fixture(io: std.Io, n: u8) u8 {\n" ++ io_body ++
        "fn deep(io: std.Io, n: u8) u8 {\n" ++ io_body ++
        "fn driver(io: std.Io) u8 {\n    _ = deep(io, 0);\n    _ = deep(io, 1);\n    return 0;\n}\n" ++
        "const Fake = struct {\n    io: std.Io,\n    fn read(self: *Fake, n: u8) u8 {\n        const io = self.io;\n" ++ io_body ++ "};\n" ++
        "fn tabled(io: std.Io, n: u8) u8 {\n" ++ io_body ++
        "const table = [_]*const fn (std.Io, u8) u8{tabled};\n" ++
        "fn shared(io: std.Io, n: u8) u8 {\n" ++ io_body ++
        "pub fn orphan(io: std.Io, n: u8) u8 {\n" ++ io_body ++
        "fn ping(io: std.Io, n: u8) u8 {\n    _ = pong(io, n);\n" ++ io_body ++
        "fn pong(io: std.Io, n: u8) u8 {\n    _ = ping(io, n);\n    return 0;\n}\n" ++
        "const Probe = struct {\n    io: std.Io,\n    fn probe(self: *Probe, n: u8) u8 {\n        const io = self.io;\n" ++ io_body ++ "};\n" ++
        "pub fn drive(thing: anytype) void {\n    _ = thing.probe(0);\n}\n" ++
        "test \"fixtures\" {\n" ++
        "    _ = fixture(undefined, 0);\n" ++
        "    _ = driver(undefined);\n" ++
        "    var fake: Fake = .{ .io = undefined };\n    _ = fake.read(0);\n" ++
        "    _ = table[0](undefined, 0);\n" ++
        "    _ = shared(undefined, 0);\n" ++
        "    var probe: Probe = .{ .io = undefined };\n    _ = probe.probe(0);\n" ++
        "}\n");
}
