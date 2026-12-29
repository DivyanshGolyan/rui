const std = @import("std");
const grammar = @import("cli_grammar.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const retention_capacity = @import("retention_capacity.zig");
const host_settings = @import("host_settings.zig");
const Option = grammar.Option;
const value = grammar.value;
const hiddenValue = grammar.hiddenValue;
const hiddenNumber = grammar.hiddenNumber;
const hiddenFlag = grammar.hiddenFlag;
pub const destination = &[_]Option{ value("store", "PATH"), grammar.hex("store-hex", "store", 492) };

pub const RunningSources = struct {
    dir: ?[]const u8,
    settings_file: ?[]const u8,
    assignments: []const []const u8,
    restartable: bool,

    pub fn store(self: RunningSources) error{ HostServeStoreMissing, HostServeStoreRelative }![]const u8 {
        const dir = self.dir orelse return error.HostServeStoreMissing;
        if (!std.fs.path.isAbsolute(dir)) return error.HostServeStoreRelative;
        return dir;
    }
};

pub fn serving(argv: []const []const u8) bool {
    return argv.len >= 3 and std.mem.eql(u8, argv[1], "host") and std.mem.eql(u8, argv[2], "serve");
}

pub fn launchAssignments(allocator: std.mem.Allocator, parsed: *const grammar.Parsed) ![][]const u8 {
    const given = parsed.all("set");
    const paused = parsed.get("paused");
    const assignments = try allocator.alloc([]const u8, given.len + @as(usize, @intFromBool(paused != null)));
    @memcpy(assignments[0..given.len], given);
    if (paused) |value_text| assignments[given.len] = host_settings.pauseAssignment(std.mem.eql(u8, value_text, "true"));
    return assignments;
}

pub fn runningSources(arena: std.mem.Allocator, argv: []const []const u8) !RunningSources {
    if (!serving(argv)) return error.HostPeerNotServing;
    var problem: grammar.Refusal = undefined;
    const parsed = try definition.parseSyntax(argv[3..], arena, &problem);
    var restartable = !parsed.help and parsed.missing() == null and parsed.repeat_count < parsed.repeats.len;
    parsed.validateValues(&problem) catch {
        restartable = false;
    };
    for (definition.options) |option| {
        if (std.mem.eql(u8, option.hex_of orelse option.name, "store")) continue;
        if (std.mem.eql(u8, option.name, settings_handoff.input_option)) continue;
        if (option.hidden and parsed.hasNamed(option.name)) restartable = false;
    }
    const assignments = try launchAssignments(arena, &parsed);
    var kept: usize = 0;
    for (assignments) |assignment| {
        if (!host_settings.knows(assignment[0 .. std.mem.indexOfScalar(u8, assignment, '=') orelse assignment.len])) continue;
        assignments[kept] = assignment;
        kept += 1;
    }
    return .{
        .dir = parsed.get("store"),
        .settings_file = parsed.get("settings"),
        .assignments = assignments[0..kept],
        .restartable = restartable and kept < parsed.repeats.len,
    };
}

pub const host_destination = &[_]Option{ value("store", "PATH"), blk: {
    var option = grammar.hex("store-hex", "store", 492);
    option.hidden = true;
    break :blk option;
} };
pub const settings_options = host_destination ++ &[_]Option{
    value("settings", "FILE|-"),
    hiddenNumber(settings_handoff.input_option, 0, std.math.maxInt(c_int)),
    .{ .name = "set", .argument = "PATH=VALUE", .repeated = true },
};
const serve_test = &[_]Option{
    .{ .name = "fault", .argument = "VALUE", .hidden = true, .repeated = true },
    hiddenNumber("test-bash-scratch-limit-bytes", 0, std.math.maxInt(u64)),
    hiddenNumber("test-retention-entry-capacity", 2, retention_capacity.entries),
    hiddenNumber("test-call-ceiling", 0, std.math.maxInt(usize)),
    hiddenFlag("test-retention-removal-failure"),
    hiddenNumber("test-provider-inactivity-seconds", 1, std.math.maxInt(i64) / 1_000_000_000),
    hiddenValue("test-retry-waits-ms"),
    hiddenNumber("test-before-launch-delay-ms", 0, 10_000),
    hiddenNumber("test-before-result-delay-ms", 0, 10_000),
    hiddenValue("test-retry-recovery-gate-path"),
    hiddenValue("test-inspection-reply-gate-path"),
    hiddenNumber("test-inspection-reply-delay-ms", 0, 60_000),
    hiddenNumber("test-client-send-buffer-bytes", 1, std.math.maxInt(c_int)),
    hiddenFlag("observe-allowance"),
    hiddenFlag("test-phase-trace"),
    hiddenNumber("test-observation-fd", 0, std.math.maxInt(c_int)),
    hiddenNumber("test-observation-state-fd", 0, std.math.maxInt(c_int)),
    hiddenValue("test-observation-plan"),
    hiddenValue("test-bash-cleanup-gate-path"),
    hiddenValue("test-control-gate-keys"),
    hiddenValue("test-control-gate-path"),
    hiddenFlag("test-sqlite-cache-spill-off"),
    hiddenNumber("test-sqlite-cache-kib", 1, 4096),
    hiddenNumber("test-request-scratch-limit", 0, std.math.maxInt(u64)),
    hiddenNumber("test-request-preparation-byte-allowance", 1, std.math.maxInt(usize)),
    hiddenNumber("test-request-preparation-item-allowance", 1, std.math.maxInt(usize)),
};

pub const definition: grammar.Definition = .{
    .resource = .host,
    .name = "serve",
    .description = "Run a foreground Host. Apply saved Host settings, then --settings FILE|- and repeated --set PATH=VALUE in order. Provider credentials belong to this Host, not its peer callers.",
    .details = "--paused true holds new Turns from launch. Use false to allow them. On launch and managed restart, --paused applies last, after saved settings, --settings and every --set.\n",
    .options = settings_options ++ &[_]Option{grammar.choice("paused", enum { true, false })} ++ serve_test ++ if (@import("build_options").test_pauses) &[_]Option{ hiddenNumber("test-pause-fd", 0, std.math.maxInt(c_int)), hiddenValue("test-github-api-origin") } else &[_]Option{},
};

comptime {
    @setEvalBranchQuota(10_000);
    var visible: usize = 0;
    for (definition.options) |option| {
        if (option.hidden) continue;
        visible += 1;
    }
    const public = [_][]const u8{ "store", "settings", "set", "paused" };
    if (visible != public.len) @compileError("unexpected public Host serve option");
    for (public) |name| {
        var count: usize = 0;
        for (definition.options) |option| {
            if (!option.hidden and std.mem.eql(u8, name, option.name)) count += 1;
        }
        if (count != 1) @compileError("Host serve visible options must each appear once");
    }
}

test "running Host sources have one syntax owner" {
    const cases = [_]struct {
        argv: []const []const u8,
        dir: ?[]const u8 = null,
        settings: ?[]const u8 = null,
        assignments: []const []const u8 = &.{},
        restartable: bool = true,
    }{
        .{ .argv = &.{ "rui", "host", "serve" } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", "/host" }, .dir = "/host" },
        .{ .argv = &.{ "rui", "host", "serve", "--store-hex", "2f686f7374", "--settings", "/document-\xff" }, .dir = "/host", .settings = "/document-\xff" },
        .{ .argv = &.{ "rui", "host", "serve", "--settings", "/document", "--set", "providers={}", "--set", "execution.paused=false" }, .settings = "/document", .assignments = &.{ "providers={}", "execution.paused=false" } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", "/host", "--settings", "/document-\xff", "--set", "execution=@/values-\xff", "--" ++ settings_handoff.input_option, "5" }, .dir = "/host", .settings = "/document-\xff", .assignments = &.{"execution=@/values-\xff"} },
        .{ .argv = &.{ "rui", "host", "serve", "--set", "execution.activeCapacity=2", "--set", "execution.paused=true" }, .assignments = &.{"execution.paused=true"} },
        .{ .argv = &.{ "rui", "host", "serve", "--paused", "true", "--set", "providers={}" }, .assignments = &.{ "providers={}", "execution.paused=true" } },
        .{ .argv = &.{ "rui", "host", "serve", "--paused", "false" }, .assignments = &.{"execution.paused=false"} },
        .{ .argv = &.{ "rui", "host", "serve", "--settings", "-" }, .settings = "-" },
        .{ .argv = &.{ "rui", "host", "serve", "--settings", "relative.json" }, .settings = "relative.json" },
        .{ .argv = &.{ "rui", "host", "serve", "--store", "/host", "--fault", "injected" }, .dir = "/host", .restartable = false },
        .{ .argv = &.{ "rui", "host", "serve", "--observe-allowance" }, .restartable = false },
        .{ .argv = &.{ "rui", "host", "serve", "--help" }, .restartable = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("running source case {d}\n", .{index});
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const sources = runningSources(arena.allocator(), case.argv) catch |err| {
            std.debug.print("source parse error: {s}\n", .{@errorName(err)});
            return err;
        };
        try std.testing.expectEqual(case.restartable, sources.restartable);
        if (case.dir) |dir| try std.testing.expectEqualStrings(dir, sources.dir.?) else try std.testing.expect(sources.dir == null);
        if (case.settings) |file| try std.testing.expectEqualStrings(file, sources.settings_file.?) else try std.testing.expect(sources.settings_file == null);
        try std.testing.expectEqual(case.assignments.len, sources.assignments.len);
        for (case.assignments, sources.assignments) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.HostPeerNotServing, runningSources(arena.allocator(), &.{ "rui", "session", "start" }));
    try std.testing.expectError(error.UnknownArgument, runningSources(arena.allocator(), &.{ "rui", "host", "serve", "--provider" }));
    const limit = @as(grammar.Parsed, undefined).repeats.len;
    var full: [3 + 2 * limit][]const u8 = undefined;
    @memcpy(full[0..3], &[_][]const u8{ "rui", "host", "serve" });
    for (1..limit) |index| {
        full[3 + 2 * index] = "--set";
        full[4 + 2 * index] = "execution.paused=false";
    }
    for ([_][2][]const u8{ .{ "--set", "execution.paused=false" }, .{ "--paused", "true" } }) |first| {
        @memcpy(full[3..5], &first);
        try std.testing.expect(!(try runningSources(arena.allocator(), &full)).restartable);
        try std.testing.expect((try runningSources(arena.allocator(), full[0 .. full.len - 2])).restartable);
    }
}

test "a process serves a Host only as host serve, and its Store must be named and absolute" {
    const Serving = struct { argv: []const []const u8, want: bool };
    for ([_]Serving{
        .{ .argv = &.{}, .want = false },
        .{ .argv = &.{"rui"}, .want = false },
        .{ .argv = &.{ "rui", "host" }, .want = false },
        .{ .argv = &.{ "rui", "host", "serve" }, .want = true },
        .{ .argv = &.{ "/opt/rui-old", "host", "serve", "--store", "/s" }, .want = true },
        .{ .argv = &.{ "rui", "host", "start" }, .want = false },
        .{ .argv = &.{ "rui", "session", "serve" }, .want = false },
        .{ .argv = &.{ "rui", "serve", "host" }, .want = false },
    }) |row| try std.testing.expectEqual(row.want, serving(row.argv));
    const Store = struct { dir: ?[]const u8, want: error{ HostServeStoreMissing, HostServeStoreRelative }![]const u8 };
    for ([_]Store{
        .{ .dir = null, .want = error.HostServeStoreMissing },
        .{ .dir = "relative/store", .want = error.HostServeStoreRelative },
        .{ .dir = "", .want = error.HostServeStoreRelative },
        .{ .dir = "/abs/store", .want = "/abs/store" },
    }) |row| {
        const sources: RunningSources = .{ .dir = row.dir, .settings_file = null, .assignments = &.{}, .restartable = true };
        if (row.want) |want| try std.testing.expectEqualStrings(want, try sources.store()) else |err| try std.testing.expectError(err, sources.store());
    }
}

test "CM-56 allowance observer flag is explicit and defaults off" {
    var problem: grammar.Refusal = undefined;
    const absent = try definition.parseSyntax(&.{}, std.testing.allocator, &problem);
    try std.testing.expect(!absent.has("observe-allowance"));
    const enabled = try definition.parseSyntax(&.{"--observe-allowance"}, std.testing.allocator, &problem);
    try std.testing.expect(enabled.has("observe-allowance"));
}
