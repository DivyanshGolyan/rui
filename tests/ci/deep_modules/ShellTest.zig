const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostic = @import("Diagnostic.zig");
const Fixture = @import("Fixture.zig");
const References = @import("References.zig");
const Roles = @import("Roles.zig");
const Shell = @import("Shell.zig");
const Sources = @import("Sources.zig");
const TestCode = @import("TestCode.zig");

const testing = std.testing;

const roles_text =
    \\const cores = .{ .{ "core.zig", @import("core.zig") } };
    \\const shells = .{ "shell.zig" };
    \\const per_client = .{ "store.zig" };
;

const main_text = "const core = @import(\"core.zig\");\nconst shell = @import(\"shell.zig\");\nconst other = @import(\"other.zig\");\nconst store = @import(\"store.zig\");\npub fn run(app: *shell.Shell) void {\n    _ = app;\n}\n";

const core_text =
    \\pub const Event = union(enum) { key: u8, drawn: Drawn };
    \\pub const Drawn = struct { rows: u16 };
    \\pub const View = struct { title: Title, count: u32 };
    \\pub const Title = struct { len: u8 };
    \\pub const State = struct { count: u32 = 0, mode: Mode = .idle };
    \\pub const Mode = enum { idle, busy };
    \\pub const Facts = struct { wide: bool };
    \\pub const Effects = struct { len: u8 = 0 };
    \\pub fn update(state: *State, facts: Facts, event: Event, out: *Effects) void {
    \\    _ = facts;
    \\    _ = event;
    \\    state.count += 1;
    \\    out.len += 1;
    \\}
    \\pub fn view(state: *const State) View {
    \\    return .{ .title = .{ .len = 0 }, .count = state.count };
    \\}
    \\pub const Group = struct {
    \\    open: bool = false,
    \\    pub fn clicked(self: Group) Group {
    \\        return .{ .open = !self.open };
    \\    }
    \\};
    \\pub const Bare = struct { n: u8 = 0 };
    \\
;

const other_text =
    \\pub const Phase = enum { a, b };
    \\pub const Job = struct { phase: Phase = .a };
    \\pub const Flags = struct { dirty: bool = false };
    \\pub const Holder = struct { state: @import("core.zig").State = .{}, text: [8]u8 = undefined };
    \\
;

const store_text = "pub const Store = struct { text: [64]u8 = undefined, len: usize = 0 };\n";

fn entries(arena: Allocator, members: []const u8, functions: []const u8) ![]const Sources.Memory.Entry {
    const shell = try std.fmt.allocPrint(arena,
        \\const std = @import("std");
        \\const core = @import("core.zig");
        \\const other = @import("other.zig");
        \\const store = @import("store.zig");
        \\pub const Shell = struct {{
        \\    state: core.State = .{{}},
        \\{s}
        \\{s}
        \\}};
        \\
    , .{ members, functions });
    return arena.dupe(Sources.Memory.Entry, &.{
        .{ .path = "src/main.zig", .text = main_text },
        .{ .path = "src/core.zig", .text = core_text },
        .{ .path = "src/other.zig", .text = other_text },
        .{ .path = "src/store.zig", .text = store_text },
        .{ .path = "src/shell.zig", .text = shell },
    });
}

const Checked = struct { state: []const Diagnostic.Diagnostic, read: []const Diagnostic.Diagnostic };

fn checked(arena: Allocator, members: []const u8, functions: []const u8) !Checked {
    const loaded = try Fixture.load(arena, try entries(arena, members, functions), "src/main.zig");
    const roles = try Roles.parse(arena, roles_text);
    const all = try References.collect(arena, &loaded.sources, &loaded.items);
    const refs = try TestCode.production(arena, &loaded.sources, &loaded.items, all);
    return .{
        .state = try Shell.state(arena, &loaded.sources, &loaded.items, refs, &roles, null),
        .read = try Shell.read(arena, &loaded.sources, &loaded.items, refs, &roles, null),
    };
}

fn expectKeys(want: []const []const u8, got: []const Diagnostic.Diagnostic) !void {
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(testing.allocator);
    for (got) |d| try keys.append(testing.allocator, d.key);
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try testing.expectEqual(want.len, keys.items.len);
    for (want, keys.items) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "a shell keeps no primitive, number buffer, or enum, union or error set outside a core or store, at any depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try checked(arena.allocator(),
        \\    dirty: bool = false,
        \\    ticket: ?u64 = null,
        \\    buffer: [32]u8 = undefined,
        \\    len: usize = 0,
        \\    marks: [4]u16 = undefined,
        \\    phase: other.Phase = .a,
        \\    step: enum { a, b } = .a,
        \\    choice: union(enum) { none, some: u8 } = .none,
        \\    nested: struct { seen: bool = false } = .{},
        \\    flags: other.Flags = .{},
        \\    job: other.Job = .{},
        \\    pending: std.ArrayList(u64) = .empty,
        \\    ready: std.atomic.Value(bool) = .init(false),
        \\    flag: Flag = false,
        \\    last: ?error{ A, B } = null,
    , "    const Flag = bool;");
    try expectKeys(&.{
        "shell.Shell.choice",
        "shell.Shell.dirty",
        "shell.Shell.flag",
        "shell.Shell.flags",
        "shell.Shell.job",
        "shell.Shell.last",
        "shell.Shell.len",
        "shell.Shell.marks",
        "shell.Shell.nested.seen",
        "shell.Shell.pending",
        "shell.Shell.phase",
        "shell.Shell.ready",
        "shell.Shell.step",
        "shell.Shell.ticket",
    }, got.state);
    const job = for (got.state) |d| {
        if (std.mem.eql(u8, d.key, "shell.Shell.job")) break d;
    } else unreachable;
    try testing.expectEqualStrings("shell `Shell` keeps `Shell.job`, which holds `Job.phase`, which holds an enum or union declared outside a core", job.message);
    for (got.state) |d| try testing.expectEqual(Diagnostic.Lint.@"shell-state", d.lint);
    const dirty = for (got.state) |d| {
        if (std.mem.eql(u8, d.key, "shell.Shell.dirty")) break d;
    } else unreachable;
    try testing.expectEqualStrings("shell `Shell` keeps `Shell.dirty`, which holds bool", dirty.message);
    try testing.expectEqualStrings("src/shell.zig", dirty.location.?.file);
    try testing.expectEqual(@as(u32, 7), dirty.location.?.line);
}

test "a shell may hold bytes, core types, per-client stores, structs that hold only those, and handles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try checked(arena.allocator(),
        \\    mode: core.Mode = .idle,
        \\    text: [64]u8 = undefined,
        \\    line: ?[]const u8 = null,
        \\    lines: std.ArrayList(u8) = .empty,
        \\    holder: other.Holder = .{},
        \\    allocator: std.mem.Allocator = undefined,
        \\    kept: store.Store = .{},
        \\    context: *anyopaque = undefined,
        \\    nothing: void = {},
    , "");
    try expectKeys(&.{}, got.state);
}

test "a container only tests reach keeps what it likes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try checked(arena.allocator(), "",
        \\    const Probe = struct { calls: usize = 0 };
        \\    test "probe" {
        \\        var probe: Probe = .{};
        \\        probe.calls += 1;
        \\    }
    );
    try expectKeys(&.{}, got.state);
}

test "a shell may not look inside a core type it keeps, may use the values a core hands out, and test code is not a shell" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try checked(arena.allocator(),
        \\    group: core.Group = .{},
        \\    bare: core.Bare = .{},
    ,
        \\    pub fn draw(self: *Shell) u32 {
        \\        const shown = core.view(&self.state);
        \\        return shown.count + shown.title.len;
        \\    }
        \\    pub fn decode(self: *Shell, wide: bool) void {
        \\        var facts: core.Facts = undefined;
        \\        facts.wide = wide;
        \\        var out: core.Effects = .{};
        \\        core.update(&self.state, facts, .{ .key = 0 }, &out);
        \\        _ = out.len;
        \\    }
        \\    pub fn peek(self: *Shell) u32 {
        \\        return self.state.count;
        \\    }
        \\    pub fn force(self: *Shell) void {
        \\        self.state.mode = .busy;
        \\    }
        \\    pub fn open(self: *Shell) bool {
        \\        return self.group.open or self.bare.n == 0;
        \\    }
        \\    test "a test may look inside" {
        \\        var s: Shell = .{};
        \\        _ = s.state.count;
        \\    }
    );
    try expectKeys(&.{ "core.Bare.n", "core.Group.open", "core.State.count", "core.State.mode" }, got.read);
    for (got.read) |d| try testing.expectEqual(Diagnostic.Lint.@"core-read", d.lint);
    const count = for (got.read) |d| {
        if (std.mem.eql(u8, d.key, "core.State.count")) break d;
    } else unreachable;
    try testing.expectEqualStrings("a shell reads `State.count`, which its core works on: 1 place", count.message);
    try testing.expectEqual(@as(usize, 1), count.notes.len);
    try testing.expectEqualStrings("src/shell.zig:21:27: `shell.Shell.peek` reads `count`", count.notes[0]);
}

test "a file outside the shells list may keep state and read a core" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try Fixture.load(a, try entries(a, "    dirty: bool = false,", "    pub fn peek(self: *Shell) u32 {\n        return self.state.count;\n    }"), "src/main.zig");
    const roles = try Roles.parse(a, "const cores = .{ .{ \"core.zig\", 0 } };\nconst shells = .{};\nconst per_client = .{};\n");
    const refs = try References.collect(a, &loaded.sources, &loaded.items);
    try testing.expectEqual(@as(usize, 0), (try Shell.state(a, &loaded.sources, &loaded.items, refs, &roles, null)).len);
    try testing.expectEqual(@as(usize, 0), (try Shell.read(a, &loaded.sources, &loaded.items, refs, &roles, null)).len);
}
