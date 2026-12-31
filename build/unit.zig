const std = @import("std");
const unit_partition = @import("../src/unit_test_partition.zig");
const darwin = @import("darwin.zig");
const product = @import("product.zig");
const CiArtifacts = @import("ci.zig").CiArtifacts;

pub const UnitRoot = struct {
    id: Id,
    name: []const u8,
    source: []const u8,
    target: []const u8,
    partition: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    filtered_only: bool = false,

    pub const Id = enum { native, store, filtered, deadline, logic, parser_seed, parser_llvm, http, mysql, native_pair, signal_probe, renderer_probe };
};

pub const roots = [_]UnitRoot{
    .{ .id = .native, .name = "unit-native", .source = "src/tests.zig", .target = "test-native", .partition = "native" },
    .{ .id = .store, .name = "unit-store", .source = "src/store_tests.zig", .target = "test-store", .partition = "store" },
    .{ .id = .filtered, .name = "test", .source = "src/tests.zig", .target = "test", .filtered_only = true },
    .{ .id = .deadline, .name = "deadline-witness", .source = "src/tests.zig", .target = "test-full", .filter = "Host processing wait does not consume response transfer inactivity" },
    .{ .id = .logic, .name = "test", .source = "src/logic_tests.zig", .target = "test-logic-only" },
    .{ .id = .parser_seed, .name = "parser-fuzz", .source = "src/parser_fuzz_tests.zig", .target = "fuzz-parsers" },
    .{ .id = .parser_llvm, .name = "parser-fuzz-llvm", .source = "src/parser_fuzz_tests.zig", .target = "fuzz-parsers" },
    .{ .id = .http, .name = "test", .source = "src/http/http.zig", .target = "test-http" },
    .{ .id = .mysql, .name = "rui-mysql-wire-test", .source = "tests/integration/mysql_wire_test.zig", .target = "mysql-wire-integration" },
};

pub const Probe = struct { id: UnitRoot.Id, source: []const u8 };
pub const probes = [_]Probe{
    .{ .id = .signal_probe, .source = "src/signal_stack_probe.zig" },
    .{ .id = .renderer_probe, .source = "tests/integration/answer_renderer_allocation.zig" },
};

fn probeSource(comptime id: UnitRoot.Id) []const u8 {
    inline for (probes) |probe| if (probe.id == id) return probe.source;
    @compileError("Unregistered unit probe");
}

pub const UnitGroup = struct { id: UnitRoot.Id, roots: []const UnitRoot.Id, filtered: UnitRoot.Id };
pub const groups = [_]UnitGroup{
    .{ .id = .native_pair, .roots = &.{ .native, .store }, .filtered = .filtered },
};

pub const Part = enum { all, execution, callers };
pub const Composition = struct { gate: []const u8, items: []const UnitRoot.Id, parts: []const Part };
pub const compositions = [_]Composition{
    .{ .gate = "test-native", .items = &.{ .native, .filtered, .signal_probe, .renderer_probe }, .parts = &.{.all} },
    .{ .gate = "test-store", .items = &.{ .store, .filtered }, .parts = &.{.all} },
    .{ .gate = "test", .items = &.{ .native_pair, .signal_probe, .renderer_probe }, .parts = &.{.all} },
    .{ .gate = "test-full", .items = &.{.deadline}, .parts = &.{.all} },
    .{ .gate = "test-logic", .items = &.{ .logic, .parser_seed, .renderer_probe }, .parts = &.{.all} },
    .{ .gate = "test-logic-only", .items = &.{.logic}, .parts = &.{.all} },
    .{ .gate = "fuzz-parsers", .items = &.{.parser_llvm}, .parts = &.{.all} },
    .{ .gate = "test-http", .items = &.{.http}, .parts = &.{.all} },
    .{ .gate = "mysql-wire-integration", .items = &.{.mysql}, .parts = &.{.all} },
    .{ .gate = "check", .items = &.{ .native_pair, .http }, .parts = &.{.all} },
    .{ .gate = "check-full", .items = &.{ .native_pair, .http, .signal_probe }, .parts = &.{ .all, .execution } },
};

pub fn root(id: UnitRoot.Id) UnitRoot {
    for (roots) |entry| if (entry.id == id) return entry;
    @panic("Unregistered unit root");
}

fn partitionRoot(partition: unit_partition.Root) UnitRoot {
    for (roots) |entry| {
        if (entry.partition) |name| if (std.mem.eql(u8, name, @tagName(partition))) return entry;
    }
    @panic("Unregistered unit partition");
}

pub fn group(id: UnitRoot.Id) UnitGroup {
    for (groups) |entry| if (entry.id == id) return entry;
    @panic("Unregistered unit group");
}

pub fn members(gate: []const u8, part: Part) []const UnitRoot.Id {
    for (compositions) |entry| {
        if (!std.mem.eql(u8, entry.gate, gate)) continue;
        for (entry.parts) |allowed| if (part == allowed) return entry.items;
        return &.{};
    }
    @panic("Unregistered unit composition");
}

pub fn includes(gate: []const u8, part: Part, id: UnitRoot.Id) bool {
    return std.mem.indexOfScalar(UnitRoot.Id, members(gate, part), id) != null;
}

pub const Runs = std.EnumArray(UnitRoot.Id, ?*std.Build.Step);
pub const Placement = enum { runs, shell };

pub fn attach(gate: []const u8, part: Part, destination: *std.Build.Step, runs: *const Runs, placement: Placement) void {
    for (members(gate, part)) |id| {
        if (placement == .shell and id == .native_pair) continue;
        if (runs.get(id)) |step| destination.dependOn(step);
    }
}

const NativeGroup = struct { binaries: []*std.Build.Step.Compile, final: *std.Build.Step };

fn unitRun(b: *std.Build, ci: CiArtifacts, compile: *std.Build.Step.Compile, mode: []const u8) *std.Build.Step {
    const run = b.addSystemCommand(&.{ "python3", "-B" });
    run.addFileArg(b.path("tests/ci/store_shards.py"));
    run.addArg(mode);
    run.addFileArg(ci.path(compile));
    run.has_side_effects = true;
    run.setEnvironmentVariable("RUI_TEST_EXACT_INACTIVITY", "0");
    return &run.step;
}

fn filteredUnitRun(ci: CiArtifacts, compile: *std.Build.Step.Compile) *std.Build.Step {
    const single = ci.run(compile);
    single.has_side_effects = true;
    single.setEnvironmentVariable("RUI_TEST_EXACT_INACTIVITY", "0");
    return &single.step;
}

fn nativeGroup(b: *std.Build, ci: CiArtifacts, identities: []const UnitRoot.Id, tests: []const *std.Build.Step.Compile, filtered: bool, runs: *Runs) NativeGroup {
    const definition = group(.native_pair);
    const grouped = if (!filtered) definition.roots else &.{definition.filtered};
    const binaries = b.allocator.alloc(*std.Build.Step.Compile, grouped.len) catch @panic("OOM");
    const combined = b.step("unit-roots", "Run the native root and Store shards concurrently");
    for (grouped, binaries) |identity, *binary| {
        const index = std.mem.indexOfScalar(UnitRoot.Id, identities, identity) orelse @panic("Uncompiled native group member");
        binary.* = tests[index];
        const run = if (filtered) filteredUnitRun(ci, tests[index]) else unitRun(b, ci, tests[index], if (identity == .store) "run" else "native");
        runs.set(identity, run);
        combined.dependOn(run);
    }
    return .{ .binaries = binaries, .final = combined };
}

pub const Units = struct {
    native_binaries: []*std.Build.Step.Compile,
    runs: Runs,
    run_renderer_allocation: *std.Build.Step.Run,
    signal_stack_probe: *std.Build.Step.Run,
    run_os_tests: *std.Build.Step.Run,
};

pub fn add(b: *std.Build, ci: CiArtifacts, target: std.Build.ResolvedTarget, pinned_transport: ?product.PinnedTransport, test_filters: []const []const u8, reach_dir: ?[]const u8, pr_ci: bool, ci_mode: bool) Units {
    const native_group = group(.native_pair);
    if (native_group.roots.len == 0) @panic("Native group must contain a unit root");
    const identities = b.allocator.alloc(UnitRoot.Id, if (test_filters.len == 0) unit_partition.roots.len else 1) catch @panic("OOM");
    for (identities, 0..) |*identity, index| identity.* = if (test_filters.len == 0) partitionRoot(unit_partition.roots[index]).id else native_group.filtered;
    const tests = b.allocator.alloc(*std.Build.Step.Compile, identities.len) catch @panic("OOM");
    var runs: Runs = .initFill(null);
    const unit_filters = if (test_filters.len == 0) unitFilters(b) else undefined;
    const debug_macos_units = darwin.useDebugUnitRoots(ci_mode, test_filters.len, target);
    const filtered_runner: ?std.Build.Step.Compile.TestRunner = if (test_filters.len != 0) runner: {
        const generate = b.addSystemCommand(&.{ "python3", "-B" });
        generate.addFileArg(b.path("tests/ci/unit_test_runner.py"));
        generate.addArg("--filtered");
        generate.addFileArg(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"));
        break :runner .{ .path = generate.addOutputFileArg("filtered_test_runner.zig"), .mode = .server };
    } else null;
    const native_step = b.step(root(.native).target, "Run non-Store unit tests");
    const store_step = b.step(root(.store).target, "Run Store unit tests");
    for (tests, identities) |*entry, identity| {
        const unit_runner: ?std.Build.LazyPath = if (test_filters.len == 0) runner: {
            const generate = b.addSystemCommand(&.{ "python3", "-B" });
            generate.addFileArg(b.path("tests/ci/unit_test_runner.py"));
            generate.addFileArg(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"));
            const output = generate.addOutputFileArg("unit_test_runner.zig");
            generate.addFileArg(b.path("tests/ci/unit_test_times.json"));
            if (identity == .store) generate.addFileArg(b.path("tests/ci/unit_store_mysql_times.json"));
            break :runner output;
        } else null;
        const definition = root(identity);
        const partition = if (definition.filtered_only) unit_partition.roots[0] else std.meta.stringToEnum(unit_partition.Root, definition.partition.?) orelse @panic("Unknown unit registry partition");
        const collecting_store = identity == .store and product.rsqlCollect(b);
        const reaching = unit_runner != null and reach_dir != null;
        const compile = b.addTest(.{
            .name = definition.name,
            // Zig 0.17.1: the x86-64 backend, Debug's default there, crashes (SIGSEGV) on this compile.
            .use_llvm = if (reaching) true else if (target.result.cpu.arch == .x86_64) collecting_store else null,
            .root_module = b.createModule(.{
                .root_source_file = b.path(definition.source),
                .target = target,
                .optimize = if (collecting_store or debug_macos_units) .Debug else .ReleaseSafe,
                .strip = darwin.unitStrip(test_filters.len, target),
                .fuzz = reaching,
            }),
            .filters = if (definition.filtered_only) test_filters else unit_filters[@backingInt(partition)],
            .test_runner = if (unit_runner) |path| .{ .path = path, .mode = .server } else filtered_runner,
        });
        const options = product.unitTestOptions(b, pr_ci);
        entry.* = compile;
        if (unit_runner != null) {
            options.addOption(usize, "root", @backingInt(partition));
            options.addOption([]const u8, "reach_prefix", if (reaching) b.fmt("{s}/{s}-", .{ reach_dir.?, definition.name }) else "");
            compile.root_module.addImport("unit_test_partition", b.createModule(.{
                .root_source_file = b.path("src/unit_test_partition.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
            }));
        }
        const sqlite_optimize: ?std.builtin.OptimizeMode = if (debug_macos_units and !collecting_store) .ReleaseSafe else null;
        product.configureUnitRoot(b, compile, target, pinned_transport, sqlite_optimize, options);
    }
    if (test_filters.len == 0) {
        const binaries = b.step("unit-binaries", "Install the native and Store unit roots without running them (tests/ci/unit_reach.py runs them)");
        const only = b.option(unit_partition.Root, "unit-binary", "Limit unit-binaries to one root");
        for (tests, unit_partition.roots) |compile, partition| {
            if (only == null or only == partition) binaries.dependOn(&b.addInstallArtifact(compile, .{}).step);
        }
    }
    const native = nativeGroup(b, ci, identities, tests, test_filters.len != 0, &runs);
    runs.set(.native_pair, native.final);
    if (test_filters.len != 0) runs.set(native_group.filtered, native.final);
    const test_step = b.step(root(.filtered).target, "Run unit, Store, and protocol tests");
    const pause_product = b.addTest(.{
        .use_llvm = if (target.result.cpu.arch == .x86_64) false else null,
        .name = "pause-product-compile-out",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/pause.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
        .filters = &.{"pause PAU-1 owner is zero sized when disabled"},
    });
    product.configurePauses(b, pause_product, false);
    test_step.dependOn(&ci.run(pause_product).step);
    const deadline_witness = b.addTest(.{
        .use_llvm = if (target.result.cpu.arch == .x86_64) false else null,
        .name = root(.deadline).name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root(.deadline).source),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
        .filters = if (test_filters.len != 0) test_filters else &.{root(.deadline).filter.?},
        .test_runner = filtered_runner,
    });
    product.configureUnitRoot(b, deadline_witness, target, pinned_transport, null, product.unitTestOptions(b, pr_ci));
    const run_full_tests = ci.run(deadline_witness);
    run_full_tests.has_side_effects = true;
    run_full_tests.setEnvironmentVariable("RUI_TEST_EXACT_INACTIVITY", "1");
    const full_test_step = b.step(root(.deadline).target, "Run the real 60-second client deadline witness");
    runs.set(.deadline, &run_full_tests.step);

    const dev_step = b.step("test-logic-dev", "Run filtered logic tests in Debug without HTTP or URL suites (requires -Dtest-filter)");
    const native_dev = b.step("test-native-dev", "Run filtered native and Store tests in Debug (requires -Dtest-filter)");
    const filtered = for (test_filters) |filter| {
        if (filter.len == 0) break false;
    } else test_filters.len > 0;
    const local_dev = !ci_mode and !pr_ci and reach_dir == null and filtered;
    if (local_dev) {
        const aggregate = tests[0];
        const debug_tests = b.addTest(.{
            .name = aggregate.name,
            .use_llvm = aggregate.use_llvm,
            .root_module = b.createModule(.{
                .root_source_file = aggregate.root_module.root_source_file,
                .target = target,
                .optimize = .Debug,
            }),
            .filters = test_filters,
            .test_runner = aggregate.test_runner,
        });
        product.configureUnitRoot(b, debug_tests, target, pinned_transport, .ReleaseSafe, product.unitTestOptions(b, pr_ci));
        native_dev.dependOn(filteredUnitRun(ci, debug_tests));
    } else {
        const fail = b.addFail("Debug test targets require a nonempty local -Dtest-filter without coverage");
        dev_step.dependOn(&fail.step);
        native_dev.dependOn(&fail.step);
    }
    for ([_]std.builtin.OptimizeMode{ .ReleaseSafe, .Debug }) |mode| {
        if (mode == .debug and !local_dev) continue;
        const logic_tests = b.addTest(.{
            .name = root(.logic).name,
            .use_llvm = if (target.result.cpu.arch == .x86_64) false else null,
            .root_module = b.createModule(.{
                .root_source_file = b.path(root(.logic).source),
                .target = target,
                .optimize = mode,
            }),
            .filters = test_filters,
            .test_runner = filtered_runner,
        });
        product.configurePauses(b, logic_tests, false);
        product.configureTerminalEditor(b, logic_tests);
        logic_tests.root_module.addImport("url", product.addUrl(b));
        logic_tests.root_module.addImport("http1", product.addHttp1(b));
        logic_tests.root_module.addImport("wire_identity", product.addWireIdentity(b));
        logic_tests.root_module.addImport("mysql_limits", product.addMysqlLimits(b));
        const run_logic_tests = ci.run(logic_tests);
        run_logic_tests.has_side_effects = true;
        if (mode == .debug) dev_step.dependOn(&run_logic_tests.step) else runs.set(.logic, &run_logic_tests.step);
    }
    const logic_test_step = b.step(
        "test-logic",
        "Run the shared execution turn and portable owner tests without Host, Bash, or transport fixtures",
    );
    const logic_only_step = b.step(root(.logic).target, "Run the logic test binary without auxiliary executables");

    const parser_fuzz_step = b.step(
        root(.parser_llvm).target,
        "Run the peer-byte parser fuzz tests with LLVM coverage; add --fuzz for a live campaign",
    );
    for ([_]struct { UnitRoot, ?bool, ?std.Build.Step.Compile.TestRunner }{
        .{ root(.parser_seed), if (target.result.cpu.arch == .x86_64) false else null, null },
        .{ root(.parser_llvm), true, filtered_runner },
    }) |entry| {
        const definition, const use_llvm, const runner = entry;
        const parser_fuzz = b.addTest(.{
            .name = definition.name,
            .use_llvm = use_llvm,
            .root_module = b.createModule(.{
                .root_source_file = b.path(definition.source),
                .target = target,
                .optimize = .ReleaseSafe,
            }),
            .filters = test_filters,
            .test_runner = runner,
        });
        parser_fuzz.root_module.addImport("url", product.addUrl(b));
        parser_fuzz.root_module.addImport("http1", product.addHttp1(b));
        parser_fuzz.root_module.addImport("wire_identity", product.addWireIdentity(b));
        parser_fuzz.root_module.addImport("mysql_limits", product.addMysqlLimits(b));
        const run = ci.run(parser_fuzz);
        run.has_side_effects = true;
        runs.set(definition.id, &run.step);
    }

    const test_actor_llvm: ?bool = if (target.result.cpu.arch == .x86_64) false else null;
    const renderer_allocation = b.addExecutable(.{
        .name = "rui-answer-renderer-allocation-test",
        .use_llvm = test_actor_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path(probeSource(.renderer_probe)),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    const answer_renderer = b.createModule(.{
        .root_source_file = b.path("src/AnswerRenderer.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    const terminal = b.dependency("vaxis", .{ .target = target, .optimize = std.builtin.OptimizeMode.ReleaseSafe });
    answer_renderer.addImport("url", product.addUrl(b));
    answer_renderer.addImport("terminal_width", terminal.module("gwidth"));
    answer_renderer.addImport("terminal_unicode", terminal.module("unicode"));
    renderer_allocation.root_module.addImport("AnswerRenderer", answer_renderer);
    const run_renderer_allocation = ci.run(renderer_allocation);
    runs.set(.renderer_probe, &run_renderer_allocation.step);

    const signal_stack_probe_root = b.createModule(.{
        .root_source_file = b.path(probeSource(.signal_probe)),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    _ = product.useOs(b, signal_stack_probe_root);
    const signal_stack_probe = ci.run(b.addExecutable(.{
        .use_llvm = if (pr_ci) false else null,
        .name = "rui-signal-stack-probe",
        .root_module = signal_stack_probe_root,
    }));
    signal_stack_probe.has_side_effects = true;
    runs.set(.signal_probe, &signal_stack_probe.step);

    const run_os_tests = ci.run(b.addTest(.{
        .name = "unit-os",
        .use_llvm = if (target.result.cpu.arch == .x86_64) false else null,
        .root_module = product.addOsRoot(b, target),
    }));
    run_os_tests.has_side_effects = true;
    test_step.dependOn(&run_os_tests.step);
    native_step.dependOn(&run_os_tests.step);

    for ([_]struct { []const u8, *std.Build.Module }{
        .{ "unit-http1", product.addHttp1Root(b, target) },
        .{ "unit-url", product.addUrlRoot(b, target) },
    }) |entry| {
        const run_value_tests = ci.run(b.addTest(.{
            .name = entry[0],
            .use_llvm = if (target.result.cpu.arch == .x86_64) false else null,
            .root_module = entry[1],
        }));
        run_value_tests.has_side_effects = true;
        logic_test_step.dependOn(&run_value_tests.step);
        logic_only_step.dependOn(&run_value_tests.step);
    }

    for ([_]struct { []const u8, *std.Build.Step }{
        .{ root(.native).target, native_step },
        .{ root(.store).target, store_step },
        .{ root(.filtered).target, test_step },
        .{ root(.deadline).target, full_test_step },
        .{ "test-logic", logic_test_step },
        .{ root(.logic).target, logic_only_step },
        .{ root(.parser_llvm).target, parser_fuzz_step },
    }) |entry| attach(entry[0], .all, entry[1], &runs, .runs);
    return .{ .native_binaries = native.binaries, .runs = runs, .run_renderer_allocation = run_renderer_allocation, .signal_stack_probe = signal_stack_probe, .run_os_tests = run_os_tests };
}

fn unitFilters(b: *std.Build) [unit_partition.roots.len][]const []const u8 {
    const io = b.graph.io;
    var lists: [unit_partition.roots.len]std.ArrayList([]const u8) = @splat(.empty);
    var directory = b.root.openDir(io, "src", .{ .iterate = true }) catch @panic("Cannot open unit sources");
    defer directory.close(io);
    b.dependOnDirectoryContents(b.path("src"));
    var walker = directory.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(io) catch @panic("Cannot enumerate unit sources")) |entry| {
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.fmt("src/{s}", .{entry.path})));
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const prefix = b.fmt("{s}.", .{entry.path[0 .. entry.path.len - 4]});
        std.mem.replaceScalar(u8, prefix, std.fs.path.sep, '.');
        const index = @backingInt(unit_partition.owner(prefix));
        b.dependOnFileContents(b.path(b.fmt("src/{s}", .{entry.path})));
        const source = entry.dir.readFileAllocOptions(io, entry.basename, b.allocator, .limited(16 * 1024 * 1024), .of(u8), 0) catch @panic("Cannot read unit source");
        var tokenizer = std.zig.Tokenizer.init(source);
        var depth: usize = 0;
        var top_level_added = false;
        while (true) {
            const token = tokenizer.next();
            switch (token.tag) {
                .eof => break,
                .l_brace => depth += 1,
                .r_brace => depth -= 1,
                .keyword_test => {
                    const name = tokenizer.next();
                    if (name.tag == .l_brace) {
                        depth += 1;
                        continue;
                    }
                    if (depth == 0 and !std.mem.eql(u8, entry.path, "tests.zig")) {
                        if (!top_level_added) lists[index].append(b.allocator, b.fmt("{s}test.", .{prefix})) catch @panic("OOM");
                        top_level_added = true;
                        continue;
                    }
                    const spelling = source[name.loc.start..name.loc.end];
                    const text = switch (name.tag) {
                        .string_literal => std.zig.string_literal.parseAlloc(b.allocator, spelling) catch @panic("Invalid test name"),
                        .identifier => if (std.mem.startsWith(u8, spelling, "@\""))
                            std.zig.string_literal.parseAlloc(b.allocator, spelling[1..]) catch @panic("Invalid test name")
                        else
                            spelling,
                        else => @panic("Invalid test declaration"),
                    };
                    var fragments = std.mem.tokenizeAny(u8, text, "'\"\\\n\r\t");
                    var fragment: []const u8 = "";
                    while (fragments.next()) |part| if (part.len > fragment.len) {
                        fragment = part;
                    };
                    lists[index].append(b.allocator, if (fragment.len != 0) fragment else ".test.") catch @panic("OOM");
                },
                else => {},
            }
        }
    }
    var filters: [unit_partition.roots.len][]const []const u8 = undefined;
    for (&lists, &filters) |*list, *result| {
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.lessThan(u8, a, c);
            }
        }.lessThan);
        result.* = list.toOwnedSlice(b.allocator) catch @panic("OOM");
    }
    return filters;
}
