const std = @import("std");
const protocol = @import("protocol.zig");
const client = @import("client.zig");
const HostLifecycle = @import("HostLifecycle.zig");
const activation = @import("host_activation.zig");
const Installation = @import("Installation.zig");
const release = @import("release_candidate.zig");
const process = @import("upgrade_process.zig");
const TerminalText = @import("TerminalText.zig");
const report = @import("host_restart_report.zig");
const Batch = report.Batch;
const Entry = report.Entry;
const Failure = report.Failure;
const Stage = report.Stage;

pub const Target = struct {
    build: []const u8,
    version: release.Version,

    pub fn init(init_process: std.process.Init, allocator: std.mem.Allocator, home: []const u8, build: ?[]const u8, cancellation: ?*const client.Cancellation) !Target {
        var selected = if (build) |path|
            try Installation.inspectBuild(allocator, init_process.io, home, path, cancellation)
        else
            try Installation.inspectCancellable(allocator, init_process.io, home, cancellation);
        errdefer selected.deinit(allocator);
        switch (selected) {
            .released => |value| return .{ .build = value.build, .version = value.version },
            .source => |path| {
                const binary = try std.fmt.allocPrint(allocator, "{s}/bin/rui", .{path});
                defer allocator.free(binary);
                const reported = try process.output(allocator, init_process.io, &.{ binary, "--version" }, cancellation, 512);
                defer allocator.free(reported);
                const version = HostLifecycle.releaseVersion(reported) orelse return error.IneligibleInstallation;
                return .{ .build = path, .version = version };
            },
            else => return error.IneligibleInstallation,
        }
    }

    pub fn deinit(self: Target, allocator: std.mem.Allocator) void {
        allocator.free(self.build);
    }

    pub fn isRelease(self: Target, expected: release.Version) bool {
        return self.version.order(expected) == .eq;
    }
};

test "SH-135 absent Store owner is not started by handover observation" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    var batch = try restart(init, std.testing.allocator, .{ .home = root, .scope = .{ .store = root } });
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), batch.entries.len);
    try std.testing.expectEqualStrings(root, batch.entries[0].directory.?);
    try std.testing.expectEqualDeep(activation.Selected{ .outcome = .not_needed }, batch.selected(root));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "host.lock", .{}));
}

test "SH-135 a Store scope names only its own directory, however many other Stores exist" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const root = tmp.root[0..tmp.root_len];
    var other = try tmp.dir.createDirPathOpen(io, "other-store", .{ .permissions = .fromMode(0o700) });
    other.close(io);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = std.testing.allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    var batch = try restart(init, std.testing.allocator, .{ .home = root, .scope = .{ .store = root } });
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), batch.entries.len);
    try std.testing.expectEqualStrings(root, batch.entries[0].directory.?);
    try std.testing.expectEqualDeep(activation.Selected{ .outcome = .not_needed }, batch.selected(root));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "host.lock", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "other-store/host.lock", .{}));
}

pub fn discover(init: std.process.Init, allocator: std.mem.Allocator, home: []const u8, cancellation: ?*const client.Cancellation) !Batch {
    const candidates = try client.discoverUpgradeHosts(allocator, init.io, cancellation);
    defer {
        for (candidates) |candidate| candidate.deinit(allocator);
        allocator.free(candidates);
    }
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| entry.deinit(allocator);
        entries.deinit(allocator);
    }
    for (candidates) |candidate| {
        try process.check(cancellation);
        try entries.ensureUnusedCapacity(allocator, 1);
        var entry: Entry = .{
            .socket = if (candidate.socket) |path| try allocator.dupe(u8, path) else null,
            .pid = candidate.pid,
            .state = undefined,
        };
        errdefer {
            if (entry.socket) |path| allocator.free(path);
            if (entry.directory) |path| allocator.free(path);
            if (entry.store) |path| allocator.free(path);
        }
        entry.directory = if (candidate.directory) |path| try allocator.dupe(u8, path) else null;
        entry.state = switch (candidate.result) {
            .unanswered => unreachable,
            .failed => |err| .{ .failed = .of(.discovery, err) },
            .observed => |facts| state: {
                entry.store = try allocator.dupe(u8, facts.facts.store.slice());
                var observation = HostLifecycle.observe(allocator, init.io, home, facts.directory(), cancellation) catch |err| break :state .{ .failed = .of(.observation, err) };
                defer observation.deinit(allocator);
                break :state switch (observation) {
                    .absent => .{ .outcome = .not_needed },
                    .unsupported => |reason| .{ .outcome = .{ .unsupported = reason } },
                    .managed => .{ .observed = facts },
                };
            },
        };
        entries.appendAssumeCapacity(entry);
    }
    return .{ .entries = try entries.toOwnedSlice(allocator) };
}

pub const Scope = union(enum) {
    all,
    store: []const u8,
    chosen: []const u8,
};

pub const Options = struct {
    home: []const u8,
    target: ?*const Target = null,
    scope: Scope = .all,
    cancellation: ?*const client.Cancellation = null,
    progress: ?HostLifecycle.Progress = null,
};

pub const StoreRestart = struct {
    words: protocol.Bounded(64) = .{},
    category: activation.Category = .failed,
    failure: ?anyerror = null,

    pub fn unavailable(reason: []const u8) StoreRestart {
        var out: StoreRestart = .{};
        out.words.set(reason) catch unreachable;
        return out;
    }
};

pub fn restartChosen(init: std.process.Init, allocator: std.mem.Allocator, home: []const u8, store: []const u8, cancellation: ?*const client.Cancellation) !Batch {
    return restart(init, allocator, .{ .home = home, .scope = .{ .chosen = store }, .cancellation = cancellation });
}

pub fn restartSelected(init: std.process.Init, allocator: std.mem.Allocator, home: []const u8, store: []const u8, cancellation: ?*const client.Cancellation) !StoreRestart {
    var batch = try restartChosen(init, allocator, home, store, cancellation);
    defer batch.deinit(allocator);
    const selected = batch.selected(store);
    var out: StoreRestart = .{ .category = switch (selected) {
        .outcome => |outcome| activation.category(outcome),
        .failed => .failed,
    } };
    const words = switch (selected) {
        .outcome => |outcome| if (outcome == .already_ready and outcome.already_ready.settings_matched) "no saved change to apply" else activation.words(outcome),
        .failed => activation.selectedWords(selected),
    };
    out.words.set(words) catch unreachable;
    batch.result() catch |err| {
        out.failure = err;
    };
    return out;
}

pub fn restart(init: std.process.Init, allocator: std.mem.Allocator, options: Options) !Batch {
    var batch = switch (options.scope) {
        .all => try discover(init, allocator, options.home, options.cancellation),
        .store, .chosen => |directory| try singleStore(allocator, directory),
    };
    errdefer batch.deinit(allocator);
    var selected: ?Target = null;
    defer if (selected) |target| target.deinit(allocator);
    if (options.scope == .all) {
        if (options.target) |target| batch.version = target.version;
    }
    for (batch.entries) |*entry| {
        const discovered: ?*const client.HostControlObservation = switch (options.scope) {
            .all => if (entry.state == .observed) &entry.state.observed else continue,
            .store, .chosen => null,
        };
        process.check(options.cancellation) catch {
            entry.state = .{ .outcome = .cancelled };
            continue;
        };
        const directory = if (discovered) |facts| facts.directory() else entry.directory.?;
        var observation = HostLifecycle.observe(allocator, init.io, options.home, directory, options.cancellation) catch |err| {
            entry.state = .{ .failed = .of(.observation, err) };
            continue;
        };
        defer observation.deinit(allocator);
        entry.state = try restartObserved(init, allocator, options, &observation, discovered, &selected, &batch.version);
    }
    return batch;
}

fn singleStore(allocator: std.mem.Allocator, directory: []const u8) !Batch {
    const entries = try allocator.alloc(Entry, 1);
    errdefer allocator.free(entries);
    entries[0] = .{ .directory = try allocator.dupe(u8, directory), .state = .{ .outcome = .not_needed } };
    return .{ .entries = entries };
}

fn restartObserved(init: std.process.Init, allocator: std.mem.Allocator, options: Options, observation: *const HostLifecycle.Observation, discovered: ?*const client.HostControlObservation, selected: *?Target, version: *?release.Version) !@FieldType(Entry, "state") {
    const managed = switch (observation.*) {
        .absent => return .{ .outcome = .not_needed },
        .unsupported => |reason| return .{ .outcome = .{ .unsupported = reason } },
        .managed => |*plan| plan,
    };
    const ordinary_start = options.scope == .store;
    if (options.target == null and selected.* == null) {
        selected.* = Target.init(init, allocator, options.home, null, options.cancellation) catch |err| {
            if (ordinary_start and err == error.IneligibleInstallation) return .{ .outcome = .{ .target_unusable = .resolving } };
            return .{ .failed = .of(.selection, err) };
        };
    }
    const target = options.target orelse &selected.*.?;
    version.* = target.version;
    if (ordinary_start) {
        const binary = try std.fmt.allocPrint(allocator, "{s}/bin/rui", .{target.build});
        defer allocator.free(binary);
        const actual = std.Io.Dir.cwd().realPathFileAlloc(init.io, binary, allocator) catch |err| return .{ .failed = .of(.selection, err) };
        defer allocator.free(actual);
        const selected_is_self = std.mem.eql(u8, actual, try @import("self_executable.zig").path(init.io));
        if (!activation.startHandoverEligible(managed.observed.foreign, managed.version.order(target.version), selected_is_self)) {
            return .{ .outcome = .{ .unsupported = .of(.not_start_eligible) } };
        }
    }
    const census: @FieldType(activation.Facts, "census") = if (discovered != null and !managed.observed.isSameHost(discovered.?.*)) .replaced else .same;
    return .{ .outcome = HostLifecycle.activate(init, allocator, observation, census, target.build, target.version, options.cancellation, options.progress) };
}

pub fn run(init: std.process.Init, allocator: std.mem.Allocator) !void {
    const home = init.environ_map.get("HOME") orelse return error.HomeUnavailable;
    var batch = restart(init, allocator, .{ .home = home }) catch |err| Batch{ .failure = err };
    defer batch.deinit(allocator);
    try batch.emitTo(init.io, .stdout());
}

test "explicit restart preparation reports an unverified selection, resolves a pinned target and skips a downgrade" {
    const allocator = std.testing.allocator;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const home = tmp.root[0..tmp.root_len];
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = allocator, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    var sources: std.meta.Child(@FieldType(HostLifecycle.Plan, "sources")) = .{ .wiping = .{ .backing = allocator }, .arena = .init(allocator), .request = .{ .dir = home } };
    defer sources.arena.deinit();
    const observation: HostLifecycle.Observation = .{ .managed = .{
        .observed = .{ .foreign = true, .pid = 42, .facts = .{ .instance = @splat(1), .store = try .from(home) } },
        .version = .{ .schema = 2, .patch = 0 },
        .snapshot = .{ .pid = 42, .started = 1, .executable = "/running/bin/rui", .argv = &.{}, .environment = &.{}, .storage = &.{}, .entries = &.{} },
        .sources = &sources,
    } };
    const newer: Target = .{ .build = home, .version = .{ .schema = 3, .patch = 0 } };
    const older: Target = .{ .build = home, .version = .{ .schema = 1, .patch = 0 } };
    const unverified: activation.Selected = .{ .failed = .of(.selection, error.IneligibleInstallation) };
    const missing: activation.Selected = .{ .outcome = .{ .target_unusable = .resolving } };
    const Row = struct { scope: Scope, target: ?*const Target = null, expected: activation.Selected, failure: ?anyerror = error.HostRestartFailed };
    for ([_]Row{
        .{ .scope = .all, .expected = unverified },
        .{ .scope = .{ .chosen = home }, .expected = unverified },
        .{ .scope = .{ .store = home }, .expected = missing },
        .{ .scope = .all, .target = &newer, .expected = missing },
        .{ .scope = .{ .chosen = home }, .target = &newer, .expected = missing },
        .{ .scope = .all, .target = &older, .expected = .{ .outcome = .superseded }, .failure = null },
        .{ .scope = .{ .chosen = home }, .target = &older, .expected = .{ .outcome = .superseded }, .failure = null },
    }) |row| {
        var batch = try singleStore(allocator, home);
        defer batch.deinit(allocator);
        var selected: ?Target = null;
        defer if (selected) |target| target.deinit(allocator);
        const options: Options = .{ .home = home, .scope = row.scope, .target = row.target };
        const discovered = if (row.scope == .all) &observation.managed.observed else null;
        batch.entries[0].state = try restartObserved(init, allocator, options, &observation, discovered, &selected, &batch.version);
        try std.testing.expectEqualDeep(row.expected, batch.selected(home));
        if (row.failure) |err| try std.testing.expectError(err, batch.result()) else try batch.result();
    }
}
