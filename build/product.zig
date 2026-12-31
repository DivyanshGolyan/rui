const std = @import("std");
const Translator = @import("translate_c").Translator;
const darwin = @import("darwin.zig");
const code_digest = @import("../src/code_digest.zig");
const store_sources = @import("store_sources.zig");

pub var bundled_tools: bool = true;

fn productRoot(b: *std.Build, host: bool) std.Build.LazyPath {
    if (host) return b.path(if (bundled_tools) "src/bundled_host.zig" else "src/host_serve_object.zig");
    return b.path(if (bundled_tools) "src/bundled_cli.zig" else "src/cli.zig");
}

pub fn configurePauses(b: *std.Build, compile: *std.Build.Step.Compile, enabled: bool) void {
    configureOptions(b, compile, enabled, "");
}

fn packOptions(b: *std.Build) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "bundled_tools", bundled_tools);
    return options;
}

fn configureOptions(b: *std.Build, compile: *std.Build.Step.Compile, enabled: bool, reach_prefix: []const u8) void {
    const diagrams = b.dependency("pele", .{
        .target = compile.root_module.resolved_target.?,
        .optimize = compile.root_module.optimize.?,
    });
    compile.root_module.addImport("pele", diagrams.module("pele"));
    const options = packOptions(b);
    options.addOption([]const u8, "pele_hash", diagrams.builder.pkg_hash);
    options.addOption(bool, "test_pauses", enabled);
    compile.root_module.addImport("product", compile.root_module);
    if (metrics_prefix == null) metrics_prefix = b.option([]const u8, "store-metrics-prefix", "Absolute path prefix for per-process MySQL benchmark counters") orelse "";
    const prefix = metrics_prefix.?;
    if (prefix.len != 0 and !std.fs.path.isAbsolute(prefix)) @panic("store-metrics-prefix must be absolute");
    options.addOption([]const u8, "store_metrics_prefix", prefix);
    options.addOption([]const u8, "fixture_reach_prefix", reach_prefix);
    if (cohort_width == null) cohort_width = b.option(u8, "cohort-width", "Benchmarks only: the most chats one Store cohort steps together, 1 to 16 (default 16)") orelse 16;
    if (cohort_width.? == 0 or cohort_width.? > 16) @panic("cohort-width is 1 to 16: the Store reserves room for 16 and a benchmark may only narrow it");
    options.addOption(u8, "cohort_width", cohort_width.?);
    if (store_lanes == null) store_lanes = b.option(u8, "store-lanes", "Physical MySQL Store lanes, 1 to 16 (default 4); SQLite always uses one") orelse 4;
    if (store_lanes.? == 0 or store_lanes.? > 16) @panic("store-lanes is 1 to 16: the Store reserves room for 16 lanes");
    options.addOption(u8, "store_lanes", store_lanes.?);
    const keys = rsqlKeys(b);
    options.addOption([]const u8, "rsql_checker", keys.checker);
    options.addOption([]const u8, "rsql_schema", keys.schema);
    options.addOption(bool, "rsql_collect", rsqlCollect(b));
    compile.root_module.addOptions("build_options", options);
}

var wire_version: ?[]const u8 = null;

pub fn addWireIdentity(b: *std.Build) *std.Build.Module {
    if (wire_identity) |module| return module;
    const options = b.addOptions();
    options.addOption([]const u8, "wire_version", wireVersion(b));
    wire_identity = options.createModule();
    return wire_identity.?;
}

var wire_identity: ?*std.Build.Module = null;

fn wireVersion(b: *std.Build) []const u8 {
    if (wire_version) |known| return known;
    const contract = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, "openapi.json" }), b.allocator, .limited(64 * 1024 * 1024)) catch
        std.debug.panic("cannot read openapi.json", .{});
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(contract, &digest, .{});
    wire_version = b.fmt("{x}", .{digest[0..4]});
    return wire_version.?;
}

const RsqlKeys = struct { checker: []const u8, schema: []const u8 };
var rsql_keys: ?RsqlKeys = null;

fn rsqlKeys(b: *std.Build) RsqlKeys {
    if (rsql_keys) |known| return known;
    rsql_keys = .{ .checker = codeKey(b, .checker), .schema = codeKey(b, .schema) };
    return rsql_keys.?;
}

pub fn addRsqlKeysStep(b: *std.Build) void {
    const keys = rsqlKeys(b);
    const printed = b.addSystemCommand(&.{"cat"});
    printed.addFileArg(b.addWriteFiles().add("rsql-keys.txt", b.fmt("checker {s}\nschema {s}\n", .{ keys.checker, keys.schema })));
    printed.has_side_effects = true;
    b.step("rsql-keys", "Print the statement table's checker and schema keys, compiling no product code").dependOn(&printed.step);
}

const KeyScope = enum { checker, schema };

fn codeKey(b: *std.Build, scope: KeyScope) []const u8 {
    const Files = struct {
        b: *std.Build,
        dir: []const u8 = "",
        paths: std.StringArrayHashMapUnmanaged(bool) = .empty,

        pub fn add(files: *@This(), input: code_digest.Input) !void {
            const path, const code = switch (input) {
                .file => |relative| .{ try std.fs.path.resolveAllocPosix(files.b.allocator, &.{ files.dir, relative }), true },
                .embed => |relative| .{ try std.fs.path.resolveAllocPosix(files.b.allocator, &.{ files.dir, relative }), false },
                .module => |name| for (rsql_key_modules) |module| {
                    if (std.mem.eql(u8, module[0], name)) break .{ module[1], module[2] };
                } else std.debug.panic("{s} imports module \"{s}\", which build/product.zig rsql_key_modules does not name", .{ files.dir, name }),
            };
            if (path.len != 0 and !std.mem.eql(u8, path, "src/store/rsql_table.zig")) try files.paths.put(files.b.allocator, path, code);
        }
    };
    var files: Files = .{ .b = b };
    files.add(.{ .file = "src/store/rsql.zig" }) catch @panic("OOM");
    if (scope == .schema) files.add(.{ .file = "src/store/schema.zig" }) catch @panic("OOM");
    var sources: std.ArrayList([:0]const u8) = .empty;
    while (sources.items.len < files.paths.count()) {
        const path = files.paths.keys()[sources.items.len];
        const source = b.root.root_dir.handle.readFileAllocOptions(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), b.allocator, .limited(64 * 1024 * 1024), .of(u8), 0) catch
            std.debug.panic("cannot read statement table key input {s}", .{path});
        sources.append(b.allocator, source) catch @panic("OOM");
        if (!files.paths.values()[sources.items.len - 1]) continue;
        if (scope == .checker and std.mem.eql(u8, path, "src/store/rsql_inputs.zig")) continue;
        files.dir = std.fs.path.dirnamePosix(path) orelse "";
        code_digest.eachImport(&files, source) catch @panic("OOM");
    }
    const order = b.allocator.alloc(usize, sources.items.len) catch @panic("OOM");
    for (order, 0..) |*slot, at| slot.* = at;
    std.mem.sort(usize, order, files.paths.keys(), pathBefore);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (order) |at| {
        code_digest.hashFile(&hash, files.paths.keys()[at], sources.items[at], files.paths.values()[at]);
    }
    const digest = hash.finalResult();
    return b.fmt("{x}", .{digest[0..16]});
}

const rsql_key_modules = [_]struct { []const u8, []const u8, bool }{
    .{ "std", "", false },
    .{ "builtin", "", false },
    .{ "build_options", "", false },
    .{ "url", "src/url.zig", true },
    .{ "sqlite", "build.zig.zon", false },
};

fn pathBefore(paths: []const []const u8, a: usize, b: usize) bool {
    return std.mem.lessThan(u8, paths[a], paths[b]);
}

const store_migrations = @import("../src/store/migrations.zig");

pub const schema_version: u32 = store_migrations.baseline + store_migrations.steps.len;

var cohort_width: ?u8 = null;
pub var store_lanes: ?u8 = null;
var metrics_prefix: ?[]const u8 = null;
var rsql_collect: ?bool = null;

pub fn rsqlCollect(b: *std.Build) bool {
    if (rsql_collect == null) rsql_collect = b.option(bool, "rsql-collect", "Build Store statements on the comptime path and export them for tests/ci/rsql_table.py") orelse false;
    return rsql_collect.?;
}

pub fn configureUnitRoot(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    pinned: ?PinnedTransport,
    sqlite_optimize: ?std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
) void {
    compile.root_module.addOptions("unit_test_options", options);
    compile.root_module.addImport("store_sources", store_sources.add(b));
    configurePauses(b, compile, true);
    configureSqlite(b, compile, sqlite_optimize orelse compile.root_module.optimize.?, true);
    configureYaml(b, compile, true);
    configureChildProcesses(b, compile, true);
    configureHostLaunch(b, compile);
    configureTerminalEditor(b, compile);
    darwin.configureClipboard(b, compile.root_module, target, if (pinned) |transport| transport.output else null);
    configureTransportWithIdentity(b, compile, target, pinned, .{ .version = "unreleased", .revision = "unit-test" });
    configureOpenApi(b, compile);
}

pub fn unitTestOptions(b: *std.Build, pr_ci: bool) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(bool, "pr_ci", pr_ci);
    return options;
}

pub fn sameTransportTarget(a: std.Build.ResolvedTarget, b: std.Build.ResolvedTarget) bool {
    return a.result.cpu.arch == b.result.cpu.arch and
        a.result.os.tag == b.result.os.tag and
        a.result.abi == b.result.abi;
}

pub fn addRui(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    pinned_transport: ?PinnedTransport,
) *std.Build.Step.Compile {
    return addRuiWithIdentity(b, target, optimize, name, pinned_transport, buildIdentity(b), false, optimize);
}

pub fn addRuiBuildCheck(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    pinned_transport: ?PinnedTransport,
) *std.Build.Step.Compile {
    return addRuiWithIdentity(b, target, optimize, name, pinned_transport, .{
        .version = "unreleased",
        .revision = "compile-check",
    }, false, optimize);
}

pub fn addPauseRui(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, name: []const u8, pinned_transport: ?PinnedTransport) *std.Build.Step.Compile {
    return addRuiWithIdentity(b, target, optimize, name, pinned_transport, buildIdentity(b), true, optimize);
}

pub fn addIntegrationRui(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    name: []const u8,
    pinned_transport: ?PinnedTransport,
    pr_ci: bool,
    identity: BuildIdentity,
) *std.Build.Step.Compile {
    return withX86Backend(addRuiWithIdentity(b, target, .ReleaseSafe, name, pinned_transport, identity, false, .ReleaseSafe), pr_ci);
}

pub fn addPauseIntegrationRui(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, pinned_transport: ?PinnedTransport, pr_ci: bool, ci_mode: bool) *std.Build.Step.Compile {
    const optimize = darwin.pauseIntegrationOptimize(ci_mode, target);
    const linux_x86_ci = ci_mode and target.result.os.tag == .linux and target.result.cpu.arch == .x86_64;
    return withX86Backend(addRuiWithIdentity(b, target, optimize, name, pinned_transport, buildIdentity(b), true, .ReleaseSafe), pr_ci or linux_x86_ci);
}

fn withX86Backend(executable: *std.Build.Step.Compile, selected: bool) *std.Build.Step.Compile {
    if (selected) executable.use_llvm = false;
    return executable;
}

const Linkage = enum { direct, pr_core, split_cli, split_host };

const BuildIdentity = struct {
    version: []const u8,
    revision: []const u8,
    linkage: Linkage = .direct,
};

pub fn addPrActorCore(b: *std.Build, target: std.Build.ResolvedTarget, pinned: ?PinnedTransport) *std.Build.Step.Compile {
    return addActorObject(b, target, pinned, .pr_core, true);
}

pub fn linkPrActor(b: *std.Build, core: *std.Build.Step.Compile, name: []const u8, identity: BuildIdentity) *std.Build.Step.Compile {
    const actors: ActorLink = .{ .cli = core, .fast_backend = true };
    return actors.link(b, name, identity);
}

pub fn addSplitReleaseRui(b: *std.Build, target: std.Build.ResolvedTarget, transport: PinnedTransport) *std.Build.Step.Compile {
    const actors: ActorLink = .{
        .cli = addActorObject(b, target, transport, .split_cli, false),
        .separate_host = .{ .object = addActorObject(b, target, transport, .split_host, false), .transport = transport },
        .fast_backend = false,
    };
    return actors.link(b, "rui", buildIdentity(b));
}

fn addActorObject(b: *std.Build, target: std.Build.ResolvedTarget, pinned: ?PinnedTransport, linkage: Linkage, fast_backend: bool) *std.Build.Step.Compile {
    const host = linkage == .split_host;
    const object = b.addObject(.{
        .name = if (host) "rui-host" else if (linkage == .pr_core) "rui-pr-core" else "rui-cli",
        .root_module = b.createModule(.{
            .root_source_file = productRoot(b, host),
            .target = target,
            .optimize = .ReleaseSafe,
        }),
    });
    configureRui(b, object, target, pinned, .{ .version = "unreleased", .revision = "linked", .linkage = linkage }, false, .ReleaseSafe, "");
    return withX86Backend(object, fast_backend);
}

const ActorLink = struct {
    cli: *std.Build.Step.Compile,
    separate_host: ?struct { object: *std.Build.Step.Compile, transport: PinnedTransport } = null,
    fast_backend: bool,

    fn link(self: ActorLink, b: *std.Build, name: []const u8, identity: BuildIdentity) *std.Build.Step.Compile {
        const target = self.cli.root_module.resolved_target.?;
        const optimize = self.cli.root_module.optimize.?;
        const source = b.fmt(
            \\fn bytes(comptime capacity: usize, comptime value: []const u8) [capacity]u8 {{
            \\    if (value.len >= capacity) @compileError("identity does not fit");
            \\    var result: [capacity]u8 = @splat(0);
            \\    @memcpy(result[0..value.len], value);
            \\    return result;
            \\}}
            \\export const rui_build_version = bytes(80, "{f}");
            \\export const rui_version_line = bytes(160, "{f}");
            \\export const rui_user_agent = bytes(80, "{f}");
        , .{
            std.zig.fmtString(identity.version),
            std.zig.fmtString(b.fmt("rui {s} ({s})\n", .{ identity.version, identity.revision })),
            std.zig.fmtString(b.fmt("rui/{s}", .{identity.revision})),
        });
        const stamp = b.addObject(.{
            .name = "rui-identity",
            .root_module = b.createModule(.{
                .root_source_file = b.addWriteFiles().add("identity.zig", source),
                .target = target,
                .optimize = optimize,
            }),
        });
        const final = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        final.root_module.addObject(self.cli);
        final.root_module.addObject(stamp);
        if (self.separate_host) |host| {
            final.root_module.addObject(host.object);
            configureSqlite(b, final, optimize, true);
            configureYaml(b, final, true);
            configureChildProcesses(b, final, bundled_tools);
            configureHostLaunch(b, final);
            linkOpenSsl(b, final.root_module, host.transport);
            linkNghttp2(b, final.root_module, host.transport);
            if (target.result.os.tag == .macos) {
                darwin.configureClipboard(b, final.root_module, target, host.transport.output);
                darwin.linkTrust(final.root_module);
            } else {
                linkUnixTransport(final.root_module);
            }
        }
        return withX86Backend(final, self.fast_backend);
    }
};

var identity_memo: ?struct { owner: *std.Build, identity: BuildIdentity } = null;

pub fn buildIdentity(b: *std.Build) BuildIdentity {
    if (identity_memo) |memo| if (memo.owner == b) return memo.identity;
    const identity: BuildIdentity = .{ .version = buildVersion(b), .revision = buildRevision(b) };
    identity_memo = .{ .owner = b, .identity = identity };
    return identity;
}

fn addRuiWithIdentity(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    pinned_transport: ?PinnedTransport,
    identity: BuildIdentity,
    test_pauses: bool,
    sqlite_optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const executable = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = productRoot(b, false),
            .target = target,
            .optimize = optimize,
        }),
    });
    configureRui(b, executable, target, pinned_transport, identity, test_pauses, sqlite_optimize, "");
    return executable;
}

pub fn addReachRui(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, pinned_transport: ?PinnedTransport, directory: []const u8, test_pauses: bool) *std.Build.Step.Compile {
    const executable = b.addExecutable(.{
        .name = name,
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = productRoot(b, false),
            .target = target,
            .optimize = .ReleaseSafe,
            .fuzz = true,
        }),
    });
    configureRui(b, executable, target, pinned_transport, buildIdentity(b), test_pauses, .ReleaseSafe, b.fmt("{s}/{s}-", .{ directory, name }));
    return executable;
}

fn configureRui(
    b: *std.Build,
    executable: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    pinned_transport: ?PinnedTransport,
    identity: BuildIdentity,
    test_pauses: bool,
    sqlite_optimize: std.builtin.OptimizeMode,
    reach_prefix: []const u8,
) void {
    configureOptions(b, executable, test_pauses, reach_prefix);
    executable.root_module.link_libc = true;
    const link_native = identity.linkage == .direct or identity.linkage == .pr_core;
    configureSqlite(b, executable, sqlite_optimize, link_native);
    configureYaml(b, executable, link_native);
    if (link_native) {
        configureChildProcesses(b, executable, bundled_tools);
        configureHostLaunch(b, executable);
    }
    configureTerminalEditor(b, executable);
    if (link_native)
        darwin.configureClipboard(b, executable.root_module, target, if (pinned_transport) |transport| transport.output else null);
    const transport = if (pinned_transport) |pinned| PinnedTransport{
        .output = pinned.output,
        .link_objects = link_native,
    } else null;
    configureTransportWithIdentity(b, executable, target, transport, identity);
}

pub const PinnedTransport = struct {
    output: std.Build.LazyPath,
    link_objects: bool = true,
};

pub fn addPinnedTransport(b: *std.Build, target: std.Build.ResolvedTarget) PinnedTransport {
    const openssl = b.dependency("openssl", .{});
    const nghttp2 = b.dependency("nghttp2", .{});
    const build_transport = b.addSystemCommand(&.{"sh"});
    build_transport.addFileArg(b.path("src/build_transport.sh"));
    build_transport.addFileInput(b.path("src/build_transport_common.sh"));
    build_transport.addDirectoryArg2(openssl.path("."), .{ .make_absolute = true });
    build_transport.addDirectoryArg2(nghttp2.path("."), .{ .make_absolute = true });
    const target_name = b.fmt("{s}-{s}", .{
        @tagName(target.result.cpu.arch),
        @tagName(target.result.os.tag),
    });
    const output = build_transport.addOutputDirectoryArg2(b.fmt("pinned-transport-{s}", .{target_name}), .{ .make_absolute = true });
    build_transport.addArg(target_name);
    build_transport.addArg(b.graph.zig_exe);
    return .{ .output = output };
}

fn buildRevision(b: *std.Build) []const u8 {
    return gitHead(b, &.{ "rev-parse", "HEAD" }) orelse "unknown";
}

fn buildVersion(b: *std.Build) []const u8 {
    const tag = gitHead(b, &.{ "describe", "--tags", "--exact-match", "--match", "v[0-9]*.[0-9]*.[0-9]*", "HEAD" }) orelse
        return "unreleased";
    return tag[1..];
}

fn gitHead(b: *std.Build, query: []const []const u8) ?[]const u8 {
    b.graph.poisonCache();
    _ = b.root.statFile(b.graph.io, ".git") catch return null;
    const root = b.root.toString(b.allocator) catch @panic("OOM");
    const argv = std.mem.concat(b.allocator, []const u8, &.{ &.{ "git", "-C", root }, query }) catch @panic("OOM");
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| std.mem.trim(u8, stdout, "\r\n"),
        else => null,
    };
}

fn configureTransportWithIdentity(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    maybe_pinned: ?PinnedTransport,
    identity: BuildIdentity,
) void {
    const options = b.addOptions();
    options.addOption(bool, "enabled", transportEnabled(target));
    options.addOption(bool, "linked_identity", identity.linkage != .direct);
    options.addOption(bool, "linked_host_serve", identity.linkage == .split_cli);
    options.addOption([]const u8, "revision", identity.revision);
    options.addOption([]const u8, "version", identity.version);
    compile.root_module.addOptions("transport_options", options);
    const test_poll = addTestPoll(b);
    compile.root_module.addImport("test_poll", test_poll);
    const optimize = compile.root_module.optimize.?;
    const url = addUrl(b);
    compile.root_module.addImport("url", url);
    const http1 = addHttp1(b);
    compile.root_module.addImport("http1", http1);
    compile.root_module.addImport("mysql_limits", addMysqlLimits(b));
    compile.root_module.addImport("wire_identity", addWireIdentity(b));
    const os = useOs(b, compile.root_module);
    const tls = addTlsClient(b, target, optimize, maybe_pinned, url, os);
    const environment = if (tls) |module| module.import_table.get("transport_environment").? else addTransportEnvironment(b);
    compile.root_module.addImport("transport_environment", environment);
    const tls_client = tls orelse return;
    compile.root_module.addImport("tls_client", tls_client);
    compile.root_module.addImport("http", addHttp(b, target, optimize, maybe_pinned, test_poll, tls_client, http1));
}

pub fn addTestPoll(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/testing/poll.zig") });
}

pub fn addTransportEnvironment(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/tls_client/environment.zig") });
}

pub fn addUrl(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/url.zig") });
}

pub fn addUrlRoot(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = addUrl(b);
    module.resolved_target = target;
    module.optimize = .ReleaseSafe;
    return module;
}

pub fn addHttp1(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/http1/http1.zig") });
}

pub fn addHttp1Root(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = addHttp1(b);
    module.resolved_target = target;
    module.optimize = .ReleaseSafe;
    return module;
}

pub fn addSettingsReader(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = .ReleaseSafe });
    configurePosix(b, module);
    configureSettingsImports(b, module);
    return module;
}

pub fn addClientReader(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = addSettingsReader(b, "src/client.zig", target);
    addHostIdentity(b, module);
    return module;
}

pub fn configureSettingsImports(b: *std.Build, module: *std.Build.Module) void {
    module.addOptions("build_options", packOptions(b));
    module.addImport("url", addUrl(b));
    module.addImport("mysql_limits", addMysqlLimits(b));
    module.addImport("http1", addHttp1(b));
    module.addImport("wire_identity", addWireIdentity(b));
}

pub fn addMysqlLimits(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/mysql_limits.zig") });
}

pub fn addOs(b: *std.Build) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path("src/os/os.zig"), .link_libc = true });
    module.addCSourceFile(.{ .file = b.path("src/os/scratch_space.c"), .flags = native_c_flags });
    return module;
}

pub fn useOs(b: *std.Build, module: *std.Build.Module) *std.Build.Module {
    if (module.import_table.get("os")) |os| return os;
    const os = addOs(b);
    module.addImport("os", os);
    return os;
}

pub fn addOsRoot(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = addOs(b);
    module.resolved_target = target;
    module.optimize = .ReleaseSafe;
    return module;
}

pub fn addTlsClient(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    maybe_pinned: ?PinnedTransport,
    url: *std.Build.Module,
    os: *std.Build.Module,
) ?*std.Build.Module {
    if (!transportEnabled(target)) return null;
    const module = b.createModule(.{
        .root_source_file = b.path("src/tls_client/tls_client.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("url", url);
    module.addImport("os", os);
    module.addImport("transport_environment", addTransportEnvironment(b));
    const bindings = addBindings(b, module, "openssl_c",
        \\#include <openssl/ssl.h>
        \\#include <openssl/err.h>
        \\#include <openssl/x509v3.h>
        \\
    );
    const pinned = maybe_pinned orelse {
        bindings.addIncludePath(addTransportHeaders(b, target));
        return module;
    };
    addPinnedPaths(b, target, pinned, module, bindings);
    if (pinned.link_objects) linkOpenSsl(b, module, pinned);
    return module;
}

pub fn addHttp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    maybe_pinned: ?PinnedTransport,
    test_poll: *std.Build.Module,
    tls_client: *std.Build.Module,
    http1: *std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/http/http.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("url", tls_client.import_table.get("url").?);
    module.addImport("http1", http1);
    module.addImport("os", tls_client.import_table.get("os").?);
    module.addImport("test_poll", test_poll);
    module.addImport("tls_client", tls_client);
    const bindings = addBindings(b, module, "h2_c",
        \\#include <nghttp2/nghttp2.h>
        \\
    );
    const pinned = maybe_pinned orelse {
        bindings.addIncludePath(addTransportHeaders(b, target));
        return module;
    };
    addPinnedPaths(b, target, pinned, module, bindings);
    if (pinned.link_objects) {
        linkNghttp2(b, module, pinned);
        if (target.result.os.tag == .macos) {
            darwin.linkTrust(module);
        }
    }
    return module;
}

fn addPinnedPaths(b: *std.Build, target: std.Build.ResolvedTarget, pinned: PinnedTransport, module: *std.Build.Module, bindings: Translator) void {
    bindings.addIncludePath(pinned.output.path(b, "include"));
    if (target.result.os.tag == .macos) {
        darwin.addSdkPaths(b, module, bindings, pinned.output);
    } else if (pinned.link_objects) {
        linkUnixTransport(module);
    }
}

fn linkOpenSsl(b: *std.Build, module: *std.Build.Module, pinned: PinnedTransport) void {
    module.addObjectFile(pinned.output.path(b, "lib/libssl.a"));
    module.addObjectFile(pinned.output.path(b, "lib/libcrypto.a"));
    const target = module.resolved_target.?.result;
    if (target.cpu.arch == .x86_64 and target.os.tag == .linux) {
        module.addIncludePath(b.dependency("openssl", .{}).path("include"));
        module.addIncludePath(pinned.output.path(b, "include"));
        module.addCSourceFile(.{ .file = b.path("src/openssl_cpu_capabilities.c"), .flags = native_c_flags });
    }
}

fn linkNghttp2(b: *std.Build, module: *std.Build.Module, pinned: PinnedTransport) void {
    module.addObjectFile(pinned.output.path(b, "lib/libnghttp2.a"));
}

fn linkUnixTransport(module: *std.Build.Module) void {
    module.linkSystemLibrary("pthread", .{});
    module.linkSystemLibrary("dl", .{});
}

fn addTransportHeaders(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const generate = b.addSystemCommand(&.{"sh"});
    generate.addFileArg(b.path("src/build_transport_headers.sh"));
    generate.addFileInput(b.path("src/build_transport_common.sh"));
    generate.addDirectoryArg2(b.dependency("openssl", .{}).path("."), .{ .make_absolute = true });
    generate.addDirectoryArg2(b.dependency("nghttp2", .{}).path("."), .{ .make_absolute = true });
    const target_name = b.fmt("{s}-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.os.tag) });
    const output = generate.addOutputDirectoryArg2(b.fmt("transport-headers-{s}", .{target_name}), .{ .make_absolute = true });
    generate.addArg(target_name);
    return output.path(b, "include");
}

fn transportEnabled(target: std.Build.ResolvedTarget) bool {
    return (target.result.os.tag == .macos or target.result.os.tag == .linux) and
        (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64);
}

const CComponent = enum { sqlite, yaml };
const CMemo = struct {
    owner: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    component: CComponent,
    library: *std.Build.Step.Compile,
};
var c_memo: std.ArrayList(CMemo) = .empty;

fn componentLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, component: CComponent) *std.Build.Step.Compile {
    for (c_memo.items) |entry| {
        if (entry.owner == b and entry.target.query.eql(target.query) and entry.optimize == optimize and entry.component == component) return entry.library;
    }
    const library = b.addLibrary(.{
        .name = switch (component) {
            .sqlite => "rui-sqlite",
            .yaml => "rui-yaml",
        },
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    const module = library.root_module;
    switch (component) {
        .sqlite => {
            const sqlite = b.dependency("sqlite", .{});
            module.addIncludePath(sqlite.path("."));
            sqliteMacros(module);
            module.addCSourceFile(.{ .file = sqlite.path("sqlite3.c"), .flags = &.{ "-std=c99", "-fno-strict-aliasing" } });
        },
        .yaml => {
            const yaml = b.dependency("yaml", .{});
            module.addIncludePath(yaml.path("include"));
            module.addIncludePath(yaml.path("src"));
            module.addCMacro("YAML_VERSION_STRING", "\"0.2.5\"");
            module.addCMacro("YAML_VERSION_MAJOR", "0");
            module.addCMacro("YAML_VERSION_MINOR", "2");
            module.addCMacro("YAML_VERSION_PATCH", "5");
            for ([_][]const u8{ "api.c", "reader.c", "scanner.c", "parser.c", "loader.c", "writer.c", "emitter.c", "dumper.c" }) |source| {
                // libyaml: api.c calls POSIX strdup, which -std=c99 hides without _POSIX_C_SOURCE.
                module.addCSourceFile(.{ .file = yaml.path(b.fmt("src/{s}", .{source})), .flags = &.{ "-std=c99", "-D_POSIX_C_SOURCE=200809L" } });
            }
        },
    }
    c_memo.append(b.allocator, .{ .owner = b, .target = target, .optimize = optimize, .component = component, .library = library }) catch @panic("OOM");
    return library;
}

pub fn yamlLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return componentLibrary(b, target, optimize, .yaml);
}

pub fn addDependencyCacheSeed(b: *std.Build, target: std.Build.ResolvedTarget, transport: PinnedTransport) void {
    const seed = b.step("ci-dependency-seed", "Compile pinned native dependencies for the build cache");
    seed.dependOn(&componentLibrary(b, target, .ReleaseSafe, .sqlite).step);
    seed.dependOn(&yamlLibrary(b, target, .ReleaseSafe).step);
    transport.output.addStepDependencies(seed);
}

fn sqliteMacros(module: *std.Build.Module) void {
    module.addCMacro("SQLITE_THREADSAFE", "1");
    module.addCMacro("SQLITE_DEFAULT_PAGE_SIZE", "4096");
    module.addCMacro("SQLITE_MAX_DEFAULT_PAGE_SIZE", "4096");
    module.addCMacro("SQLITE_DEFAULT_FOREIGN_KEYS", "1");
    module.addCMacro("SQLITE_DEFAULT_MMAP_SIZE", "0");
    module.addCMacro("SQLITE_MAX_MMAP_SIZE", "0");
    module.addCMacro("SQLITE_DEFAULT_SYNCHRONOUS", "3");
    module.addCMacro("SQLITE_DQS", "0");
    module.addCMacro("SQLITE_OMIT_LOAD_EXTENSION", "1");
    module.addCMacro("SQLITE_OMIT_SHARED_CACHE", "1");
    module.addCMacro("SQLITE_MAX_ATTACHED", "0");
    module.addCMacro("SQLITE_MAX_LENGTH", "1073741824");
    module.addCMacro("SQLITE_DEFAULT_WORKER_THREADS", "0");
    module.addCMacro("SQLITE_MAX_WORKER_THREADS", "0");
    module.addCMacro("SQLITE_TEMP_STORE", "1");
    module.addCMacro("SQLITE_DEFAULT_PCACHE_INITSZ", "0");
    module.addCMacro("SQLITE_USE_URI", "0");
    module.addCMacro("SQLITE_ENABLE_API_ARMOR", "1");
    module.addCMacro("SQLITE_ENABLE_FTS5", "1");
}

fn configureYaml(b: *std.Build, compile: *std.Build.Step.Compile, link_native: bool) void {
    const module = compile.root_module;
    const yaml = b.dependency("yaml", .{});
    if (module.root_source_file != null) {
        const bindings = addBindings(b, module, "yaml", "#include <yaml.h>\n");
        bindings.addIncludePath(yaml.path("include"));
    }
    module.addIncludePath(yaml.path("include"));
    module.addIncludePath(yaml.path("src"));
    if (link_native) module.linkLibrary(yamlLibrary(b, module.resolved_target.?, module.optimize.?));
}

fn configureSqlite(b: *std.Build, compile: *std.Build.Step.Compile, optimize: std.builtin.OptimizeMode, link_native: bool) void {
    const sqlite = b.dependency("sqlite", .{});
    const module = compile.root_module;
    if (module.root_source_file != null) {
        const bindings = addBindings(b, module, "sqlite", "#include <sqlite3.h>\n");
        bindings.addIncludePath(sqlite.path("."));
    }
    module.link_libc = true;
    module.addIncludePath(sqlite.path("."));
    if (link_native) module.linkLibrary(componentLibrary(b, module.resolved_target.?, optimize, .sqlite));
}

const native_c_flags: []const []const u8 = &.{ "-std=c11", "-fno-sanitize-coverage=inline-8bit-counters,pc-table,trace-cmp" };

fn configureChildProcesses(b: *std.Build, compile: *std.Build.Step.Compile, bash_platform: bool) void {
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/process_platform.c"),
        .flags = native_c_flags,
    });
    if (bash_platform) compile.root_module.addCSourceFile(.{
        .file = b.path("src/bash_platform.c"),
        .flags = native_c_flags,
    });
}

fn configureHostLaunch(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/host_launch.c"),
        .flags = native_c_flags,
    });
    addHostIdentity(b, compile.root_module);
}

pub fn addHostIdentity(b: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{
        .file = b.path("src/host_identity.c"),
        .flags = native_c_flags,
    });
}

pub fn configureTerminalEditor(b: *std.Build, compile: *std.Build.Step.Compile) void {
    configurePosix(b, compile.root_module);
    configureVaxis(b, compile.root_module);
    compile.root_module.link_libc = true;
}

fn configureVaxis(b: *std.Build, module: *std.Build.Module) void {
    const dependency = b.dependency("vaxis", .{
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });
    module.addImport("terminal_unicode", dependency.module("unicode"));
    module.addImport("terminal_width", dependency.module("gwidth"));
    module.addImport("vaxis", dependency.module("vaxis"));
}

const TranslationHost = struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
};

fn addBindings(b: *std.Build, module: *std.Build.Module, name: []const u8, header: []const u8) Translator {
    const host = @import("builtin");
    return addBindingsForHost(b, module, name, header, .{ .os = host.os.tag, .arch = host.cpu.arch });
}

fn addBindingsForHost(b: *std.Build, module: *std.Build.Module, name: []const u8, header: []const u8, host: TranslationHost) Translator {
    const dependency = if (host.os == .linux and host.arch == .x86_64)
        b.dependency("translate_c", .{ .optimize = std.builtin.OptimizeMode.ReleaseFast, .llvm = false })
    else
        b.dependency("translate_c", .{ .optimize = std.builtin.OptimizeMode.ReleaseFast });
    const bindings: Translator = .init(dependency, .{
        .name = name,
        .c_source_file = b.addWriteFiles().add(b.fmt("{s}.h", .{name}), header),
        .target = module.resolved_target.?,
        .optimize = module.optimize.?,
    });
    module.addImport(name, bindings.mod);
    return bindings;
}

pub fn addTranslationContract(b: *std.Build) void {
    const contract = b.step("test-build-translator", "Verify the build host and binding target of the C translator");
    const artifacts = b.addWriteFiles();
    const actual_host = @import("builtin");
    const hosts = [_]struct { name: []const u8, host: ?[]const u8, backend: []const u8 }{
        .{ .name = "actual", .host = null, .backend = if (actual_host.os.tag == .linux and actual_host.cpu.arch == .x86_64) "native" else "default" },
        .{ .name = "linux-x86", .host = "x86_64-linux-gnu", .backend = "native" },
        .{ .name = "linux-arm", .host = "aarch64-linux-gnu", .backend = "default" },
        .{ .name = "macos-arm", .host = "aarch64-macos", .backend = "default" },
        .{ .name = "macos-x86", .host = "x86_64-macos", .backend = "default" },
    };
    for ([_]std.Target.Query{
        .{ .os_tag = .macos, .cpu_arch = .aarch64 },
        .{ .os_tag = .linux, .cpu_arch = .aarch64, .abi = .gnu },
    }) |query| {
        const target = b.resolveTargetQuery(query);
        const triple = query.zigTriple(b.allocator) catch @panic("OOM");
        const target_arg = b.fmt("--target={s}", .{triple});
        for (hosts) |case| {
            const name = b.fmt("translator-{s}-{s}", .{ case.name, triple });
            const module = b.createModule(.{ .target = target, .optimize = .ReleaseSafe });
            const bindings = if (case.host) |host_triple| simulated: {
                const host = std.Target.Query.parse(.{ .arch_os_abi = host_triple }) catch @panic("Invalid translator contract host");
                break :simulated addBindingsForHost(b, module, name, "typedef int sample;", .{ .os = host.os_tag.?, .arch = host.cpu_arch.? });
            } else addBindings(b, module, name, "typedef int sample;");
            const executable = bindings.run.argv.items[0].artifact.artifact;
            const backend = if (executable.use_llvm) |llvm| (if (llvm) "llvm" else "native") else "default";
            const binding_target = bindings.mod.resolved_target.?.query.zigTriple(b.allocator) catch @panic("OOM");
            var command_target: []const u8 = "";
            for (bindings.run.argv.items) |arg| {
                if (arg == .bytes and std.mem.startsWith(u8, arg.bytes, "--target=")) command_target = arg.bytes;
            }
            const observed = b.fmt("{s}\n{s}\n{s}\n", .{ backend, binding_target, command_target });
            const expected = b.fmt("{s}\n{s}\n{s}\n", .{ case.backend, triple, target_arg });
            const report = artifacts.add(b.fmt("{s}.txt", .{name}), observed);
            const check = b.addCheckFile(report, .{ .expected_exact = expected });
            check.setName(name);
            contract.dependOn(&check.step);
        }
    }
}

pub fn configurePosix(b: *std.Build, module: *std.Build.Module) void {
    _ = useOs(b, module);
    _ = addBindings(b, module, "posix",
        \\#undef _FORTIFY_SOURCE
        \\#include <unistd.h>
        \\#include <sys/stat.h>
        \\#include <sys/resource.h>
        \\#include <termios.h>
        \\#include <fcntl.h>
        \\#include <sys/mman.h>
        \\#include <sys/wait.h>
        \\#include <signal.h>
        \\#include <stdio.h>
        \\#include <poll.h>
        \\
    );
}

fn configureOpenApi(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addAnonymousImport("openapi.json", .{ .root_source_file = b.path("openapi.json") });
    compile.root_module.addAnonymousImport("rejections.ts", .{ .root_source_file = b.path("clients/ts/src/rejections.ts") });
    compile.root_module.addAnonymousImport("host-environment.ts", .{ .root_source_file = b.path("clients/ts/src/host-environment.ts") });
    compile.root_module.addAnonymousImport("session-update.ts", .{ .root_source_file = b.path("clients/ts/src/session-update.ts") });
    compile.root_module.addAnonymousImport("turn-endings.ts", .{ .root_source_file = b.path("clients/ts/src/turn-endings.ts") });
}
