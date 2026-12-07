const std = @import("std");
const Translator = @import("translate_c").Translator;
const darwin = @import("darwin.zig");
const code_digest = @import("../src/code_digest.zig");

pub fn configurePauses(b: *std.Build, compile: *std.Build.Step.Compile, enabled: bool) void {
    configureOptions(b, compile, enabled, "");
}

/// `reach_prefix` is empty except in a fixture reach build (src/fixture_reach.zig).
fn configureOptions(b: *std.Build, compile: *std.Build.Step.Compile, enabled: bool, reach_prefix: []const u8) void {
    const options = b.addOptions();
    options.addOption(bool, "test_pauses", enabled);
    options.addOption([]const u8, "fixture_reach_prefix", reach_prefix);
    const statements = rsqlTable(b);
    options.addOption([]const u8, "rsql_inputs", statements.inputs);
    const keys = rsqlKeys(b);
    options.addOption([]const u8, "rsql_checker", keys.checker);
    options.addOption([]const u8, "rsql_schema", keys.schema);
    options.addOption(bool, "rsql_collect", statements.collect);
    compile.root_module.addOptions("build_options", options);
}

var wire_version: ?[]const u8 = null;

/// The one `wire_identity` import src/wire_version.zig reads. Every module graph that holds the wire types needs it.
pub fn addWireIdentity(b: *std.Build) *std.Build.Module {
    if (wire_identity) |module| return module;
    const options = b.addOptions();
    options.addOption([]const u8, "wire_version", wireVersion(b));
    wire_identity = options.createModule();
    return wire_identity.?;
}

var wire_identity: ?*std.Build.Module = null;

/// The wire identity (src/wire_version.zig): the first 4 bytes of SHA-256 over openapi.json, as 8 lowercase hex digits.
fn wireVersion(b: *std.Build) []const u8 {
    if (wire_version) |known| return known;
    const contract = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, "openapi.json" }), b.allocator, .limited(64 * 1024 * 1024)) catch
        std.debug.panic("cannot read openapi.json", .{});
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(contract, &digest, .{});
    wire_version = b.fmt("{x}", .{digest[0..4]});
    return wire_version.?;
}

/// The files the comptime statement checks and schema rendering read: rsql.zig, schema.zig and their
/// direct imports. Their contents fingerprint the generated table (src/store/rsql_table.zig): an edit
/// to any of them makes every statement and schema value miss until tests/ci/rsql_table.py regenerates it.
pub const rsql_table_inputs = [_][]const u8{
    "src/store/rsql.zig",          "src/store/schema.zig",        "src/store/migrations.zig", "src/provider_name.zig", "src/change_ring.zig",
    "src/session_settings.zig",    "src/store_path.zig",          "src/store_id.zig",         "src/tool_name.zig",     "src/bounded.zig",
    "src/tool_record.zig",         "src/prefix_seal.zig",         "src/retry_policy.zig",     "src/turn_policy.zig",   "src/store/domain/model_admission.zig",
    "src/store/sqlite.zig",        "src/store/mysql_literal.zig", "src/outcome_code.zig",     "src/store/catalog.zig", "src/store/rules/rule.zig",
    "src/store/corpus_schema.zig",
};

/// The statement table's keys. `checker` digests the code the comptime statement check runs: rsql.zig,
/// schema.zig and every file they import outside tests, less catalog.zig (each table a statement reads keys
/// that statement itself) and migrations.zig (only the schema block renders steps). `schema` digests the
/// same walk through both, for the rendered schema.
/// Comments and tests move neither (src/code_digest.zig).
const RsqlKeys = struct { checker: []const u8, schema: []const u8 };
var rsql_keys: ?RsqlKeys = null;

fn rsqlKeys(b: *std.Build) RsqlKeys {
    if (rsql_keys) |known| return known;
    const roots = [_][]const u8{ "src/store/rsql.zig", "src/store/schema.zig" };
    rsql_keys = .{
        .checker = codeKey(b, &roots, &.{ "src/store/rsql_table.zig", "src/store/catalog.zig", "src/store/migrations.zig" }),
        .schema = codeKey(b, &roots, &.{"src/store/rsql_table.zig"}),
    };
    return rsql_keys.?;
}

/// Digests the code of `roots` and everything they use outside tests: the `.zig` files they import, the
/// files they embed and the named modules in `modules`, leaving out `stops` and what only they import.
/// Any other named module fails the build, so a new input cannot leave the key unchanged.
fn codeKey(b: *std.Build, roots: []const []const u8, stops: []const []const u8) []const u8 {
    const Files = struct {
        b: *std.Build,
        stops: []const []const u8,
        dir: []const u8 = "",
        /// Each path, and whether it is Zig code (hashed by token) or bytes (hashed whole).
        paths: std.StringArrayHashMapUnmanaged(bool) = .empty,

        pub fn add(files: *@This(), input: code_digest.Input) !void {
            const path, const code = switch (input) {
                .file => |relative| .{ try std.fs.path.resolveAllocPosix(files.b.allocator, &.{ files.dir, relative }), true },
                .embed => |relative| .{ try std.fs.path.resolveAllocPosix(files.b.allocator, &.{ files.dir, relative }), false },
                .module => |name| for (rsql_key_modules) |module| {
                    if (std.mem.eql(u8, module[0], name)) break .{ module[1], module[2] };
                } else std.debug.panic("{s} imports module \"{s}\", which build/product.zig rsql_key_modules does not name", .{ files.dir, name }),
            };
            if (path.len != 0 and !isStop(path, files.stops)) try files.paths.put(files.b.allocator, path, code);
        }
    };
    var files: Files = .{ .b = b, .stops = stops };
    for (roots) |root| files.add(.{ .file = root }) catch @panic("OOM");
    var sources: std.ArrayList([:0]const u8) = .empty;
    while (sources.items.len < files.paths.count()) {
        const path = files.paths.keys()[sources.items.len];
        const source = b.root.root_dir.handle.readFileAllocOptions(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), b.allocator, .limited(64 * 1024 * 1024), .of(u8), 0) catch
            std.debug.panic("cannot read statement table key input {s}", .{path});
        sources.append(b.allocator, source) catch @panic("OOM");
        if (!files.paths.values()[sources.items.len - 1]) continue;
        files.dir = std.fs.path.dirnamePosix(path) orelse "";
        code_digest.eachImport(&files, source) catch @panic("OOM");
    }
    const order = b.allocator.alloc(usize, sources.items.len) catch @panic("OOM");
    for (order, 0..) |*slot, at| slot.* = at;
    std.mem.sort(usize, order, files.paths.keys(), pathBefore);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (order) |at| {
        hash.update(files.paths.keys()[at]);
        hash.update(&.{0});
        if (files.paths.values()[at]) code_digest.hashCode(&hash, sources.items[at]) else hash.update(sources.items[at]);
        hash.update(&.{0});
    }
    const digest = hash.finalResult();
    return b.fmt("{x}", .{digest[0..16]});
}

/// The named modules the statement table's key walk may meet: the file that stands for each (empty for the
/// compiler's own and for build options, whose values never change a statement), and whether that file is Zig code to walk. A dependency's bindings stand as build.zig.zon,
/// whose hash moves when the dependency does.
const rsql_key_modules = [_]struct { []const u8, []const u8, bool }{
    .{ "std", "", false },
    .{ "builtin", "", false },
    .{ "build_options", "", false },
    .{ "url", "src/url.zig", true },
    .{ "sqlite", "build.zig.zon", false },
};

fn isStop(path: []const u8, stops: []const []const u8) bool {
    for (stops) |stop| if (std.mem.eql(u8, path, stop)) return true;
    return false;
}

fn pathBefore(paths: []const []const u8, a: usize, b: usize) bool {
    return std.mem.lessThan(u8, paths[a], paths[b]);
}

/// The Store format number declared in src/store/schema.zig, read as text: importing schema.zig
/// into the build script would compile its whole comptime schema there.
pub fn schemaVersion(b: *std.Build) u32 {
    const source = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, "src/store/schema.zig" }), b.allocator, .limited(64 * 1024 * 1024)) catch
        std.debug.panic("cannot read src/store/schema.zig", .{});
    const prefix = "\npub const schema_version: u32 = ";
    const start = (std.mem.indexOf(u8, source, prefix) orelse std.debug.panic("src/store/schema.zig declares no schema_version", .{})) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, source, start, ';') orelse std.debug.panic("src/store/schema.zig: unterminated schema_version", .{});
    return std.fmt.parseInt(u32, source[start..end], 10) catch std.debug.panic("src/store/schema.zig: schema_version is not a number", .{});
}
const store_migrations = @import("../src/store/migrations.zig");

/// The Store format number: the format the last migration step reaches (src/store/schema.zig derives it alike).
/// migrations.zig is plain data, so importing it here compiles none of the Store's comptime schema.
pub const schema_version: u32 = store_migrations.baseline + store_migrations.steps.len;

const RsqlTable = struct { inputs: []const u8, collect: bool };
var rsql_table: ?RsqlTable = null;

fn rsqlTable(b: *std.Build) RsqlTable {
    if (rsql_table) |known| return known;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (rsql_table_inputs) |path| {
        const contents = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), b.allocator, .limited(64 * 1024 * 1024)) catch
            std.debug.panic("cannot read statement table input {s}", .{path});
        hash.update(path);
        hash.update(&.{0});
        hash.update(contents);
        hash.update(&.{0});
    }
    const digest = hash.finalResult();
    const inputs = b.fmt("{x}", .{digest[0..16]});
    const table = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, "src/store/rsql_table.zig" }), b.allocator, .limited(64 * 1024 * 1024)) catch "";
    if (std.mem.indexOf(u8, table, b.fmt("pub const inputs = \"{s}\";", .{inputs})) == null)
        std.log.warn("src/store/rsql_table.zig was generated from other inputs, so every Store statement compiles on the slow comptime path; run python3 tests/ci/rsql_table.py generate", .{});
    rsql_table = .{
        .inputs = inputs,
        .collect = b.option(bool, "rsql-collect", "Build Store statements on the comptime path and export them for tests/ci/rsql_table.py") orelse false,
    };
    return rsql_table.?;
}

/// Whether this is a collect build (-Drsql-collect=true), which exports every Store statement.
pub fn rsqlCollect(b: *std.Build) bool {
    return rsqlTable(b).collect;
}

pub fn configureUnitRoot(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    pinned: ?PinnedTransport,
    sqlite_optimize: ?std.builtin.OptimizeMode,
) void {
    configurePauses(b, compile, true);
    configureSqlite(b, compile, sqlite_optimize orelse compile.root_module.optimize.?, true);
    configureYaml(b, compile, true);
    configureBashPlatform(b, compile);
    configureHostLaunch(b, compile);
    configureTerminalEditor(b, compile);
    darwin.configureClipboard(b, compile.root_module, target, if (pinned) |transport| transport.output else null);
    // Unit executables never attest a Git revision. Keep their compiler input
    // stable across commits, tags and native CI producers on every platform.
    configureTransportWithIdentity(b, compile, target, pinned, .{ .version = "unreleased", .revision = "unit-test" });
    configureOpenApi(b, compile);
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
    // These compile-only targets exercise the product build configuration.
    return addRuiWithIdentity(b, target, optimize, name, pinned_transport, .{
        .version = "unreleased",
        .revision = "compile-check",
    }, false, optimize);
}

pub fn addPauseRui(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, name: []const u8, pinned_transport: ?PinnedTransport) *std.Build.Step.Compile {
    return addRuiWithIdentity(b, target, optimize, name, pinned_transport, buildIdentity(b), true, optimize);
}

/// Integration products share the qualified PR backend; production builds keep Zig's default.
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

/// The pause-enabled fixture exercises named test cuts. Native CI uses Debug
/// on Mac and the Zig x86 backend on Linux, with optimized SQLite on both.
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

/// Linux PR upgrade variants share one implementation and link their identities separately.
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
            .root_source_file = b.path(if (host) "src/host_serve_object.zig" else "src/cli.zig"),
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
            configureBashPlatform(b, final);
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
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    configureRui(b, executable, target, pinned_transport, identity, test_pauses, sqlite_optimize, "");
    return executable;
}

/// The fixture reach build: LLVM edge counters in every function, and each process writes the edges it
/// took to `directory/<name>-<pid>.pcs` (src/fixture_reach.zig). Fixtures run it under `-Dfixture-reach`;
/// it is never shipped.
pub fn addReachRui(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, pinned_transport: ?PinnedTransport, directory: []const u8, test_pauses: bool) *std.Build.Step.Compile {
    const executable = b.addExecutable(.{
        .name = name,
        .use_llvm = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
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
        configureBashPlatform(b, executable);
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

/// The environment variables the transport reads (`src/tls_client/environment.zig`). A compile that
/// links the transport shares tls_client's instance, since a file belongs to a single module.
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

/// A module rooted at a `src/` file that reaches `host_settings.zig` outside the product build, such as an
/// integration client. The named imports that file needs are listed here once, so every such module gains a new one
/// together instead of each hand-listed set breaking separately.
pub fn addSettingsReader(b: *std.Build, root: []const u8, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = .ReleaseSafe });
    configurePosix(b, module);
    configureSettingsImports(b, module);
    return module;
}

pub fn configureSettingsImports(b: *std.Build, module: *std.Build.Module) void {
    module.addImport("url", addUrl(b));
    module.addImport("mysql_limits", addMysqlLimits(b));
    module.addImport("http1", addHttp1(b));
    module.addImport("wire_identity", addWireIdentity(b));
}

/// The MySQL credential bounds. A named module because the `mysql_connection` module roots at
/// `src/store/wire`, where a relative import cannot reach `src/`.
pub fn addMysqlLimits(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/mysql_limits.zig") });
}

/// The platform owner (`src/os/os.zig`). A file belongs to a single module,
/// so every module of one compile shares one instance.
pub fn addOs(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/os/os.zig") });
}

/// `module`'s "os" import, added on first use.
pub fn useOs(b: *std.Build, module: *std.Build.Module) *std.Build.Module {
    if (module.import_table.get("os")) |os| return os;
    const os = addOs(b);
    module.addImport("os", os);
    return os;
}

/// The platform owner as the root of its own test binary.
pub fn addOsRoot(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
    const module = addOs(b);
    module.resolved_target = target;
    module.optimize = .ReleaseSafe;
    module.link_libc = true;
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
}

fn linkNghttp2(b: *std.Build, module: *std.Build.Module, pinned: PinnedTransport) void {
    module.addObjectFile(pinned.output.path(b, "lib/libnghttp2.a"));
}

fn linkUnixTransport(module: *std.Build.Module) void {
    module.linkSystemLibrary("pthread", .{});
    module.linkSystemLibrary("dl", .{});
}

pub fn addPg(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, tls_client: *std.Build.Module) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/store/wire/pg.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("tls_client", tls_client);
    return module;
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
                // api.c uses POSIX strdup, exposed only for the dependency sources.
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

/// A fixture reach build (`-ffuzz`) maps each edge counter to the Zig pc table by index; clang keeps C
/// pc tables in another section, so instrumenting these C files would shift every later index.
const native_c_flags: []const []const u8 = &.{ "-std=c11", "-fno-sanitize-coverage=inline-8bit-counters,pc-table,trace-cmp" };

fn configureBashPlatform(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/bash_platform.c"),
        .flags = native_c_flags,
    });
}

fn configureHostLaunch(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addCSourceFile(.{
        .file = b.path("src/host_launch.c"),
        .flags = native_c_flags,
    });
    compile.root_module.addCSourceFile(.{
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
    // This executable runs on the build host, even for cross-compiled bindings.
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

pub fn addSqliteShell(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const sqlite = b.dependency("sqlite", .{});
    const executable = b.addExecutable(.{
        .name = "rui-qualification-sqlite3",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
    });
    configureSqlite(b, executable, optimize, true);
    sqliteMacros(executable.root_module);
    executable.root_module.addCSourceFile(.{
        .file = sqlite.path("shell.c"),
        .flags = &.{"-std=gnu99"},
    });
    return executable;
}

fn configureOpenApi(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addAnonymousImport("openapi.json", .{ .root_source_file = b.path("openapi.json") });
    compile.root_module.addAnonymousImport("rejections.ts", .{ .root_source_file = b.path("clients/ts/src/rejections.ts") });
    compile.root_module.addAnonymousImport("host-environment.ts", .{ .root_source_file = b.path("clients/ts/src/host-environment.ts") });
    compile.root_module.addAnonymousImport("turn-endings.ts", .{ .root_source_file = b.path("clients/ts/src/turn-endings.ts") });
}
