const std = @import("std");
const credential_location = @import("credential_location.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const platform = @import("platform.zig");
const identity = @import("host_identity.zig");
const process = @import("upgrade_process.zig");
const Installation = @import("Installation.zig");
const candidate = @import("release_candidate.zig");
const host_start = @import("host_start.zig");
const secret_value = @import("secret_value.zig");
const start_report = @import("start_report.zig");
const product_defaults = @import("product_defaults.zig");
const activation = @import("host_activation.zig");
const draft_scope = @import("draft_check_scope.zig");

pub const Stage = activation.Stage;
pub const Progress = struct {
    context: *anyopaque,
    report: *const fn (*anyopaque, Stage) void,
    fn send(self: ?Progress, stage: Stage) void {
        if (self) |value| value.report(value.context, stage);
    }
};
pub const Limitation = activation.Limitation;
pub const Unsupported = activation.Unsupported;
pub const TargetStep = activation.TargetStep;

pub const ActivationOutcome = activation.Outcome;

const Sources = struct {
    wiping: secret_value.WipingAllocator,
    arena: std.heap.ArenaAllocator,
    request: host_start.Spawn,

    fn init(gpa: std.mem.Allocator, argv: []const []const u8) !*Sources {
        const self = try gpa.create(Sources);
        self.wiping = .{ .backing = gpa };
        self.arena = .init(self.wiping.allocator());
        errdefer self.deinit(gpa);
        const running = try @import("serve_grammar.zig").runningSources(self.arena.allocator(), argv);
        if (!running.restartable) return error.UnsupportedHostConfiguration;
        const dir = running.dir orelse return error.UnsupportedHostConfiguration;
        if (!std.fs.path.isAbsolute(dir)) return error.UnsupportedHostConfiguration;
        self.request = .{ .dir = dir, .settings_file = running.settings_file, .assignments = running.assignments };
        return self;
    }
    fn deinit(self: *Sources, gpa: std.mem.Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};
pub const Plan = struct {
    observed: client.HostControlObservation,
    snapshot: identity.Snapshot,
    sources: *Sources,
    version: candidate.Version,
};
pub const Observation = union(enum) {
    absent,
    managed: Plan,
    unsupported: Unsupported,
    pub fn deinit(self: *Observation, allocator: std.mem.Allocator) void {
        if (self.* == .managed) {
            self.managed.sources.deinit(allocator);
            self.managed.snapshot.deinit(allocator);
        }
    }
};

fn installedVersion(allocator: std.mem.Allocator, io: std.Io, home: []const u8, executable: []const u8, cancellation: ?*const client.Cancellation) !?candidate.Version {
    if (!std.mem.endsWith(u8, executable, "/bin/rui")) return null;
    var build = try Installation.inspectBuild(allocator, io, home, executable[0 .. executable.len - "/bin/rui".len], cancellation);
    defer build.deinit(allocator);
    return switch (build) {
        .released => |value| value.version,
        .source => Installation.executableVersion(allocator, io, executable, cancellation) catch |err| switch (err) {
            error.UpgradeChildFailed => null,
            else => return err,
        },
        else => null,
    };
}

test "restart reads the same complete version from running and selected source builds within five seconds" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = allocator, .io = io, .environ_map = &environment, .preopens = .empty };
    const home = try temporary.dir.realPathFileAlloc(io, ".", arena.allocator());
    try environment.put("HOME", home);
    const build = ".local/lib/rui/fixture";
    const binary = try std.fmt.allocPrint(arena.allocator(), "{s}/" ++ build ++ "/bin/rui", .{home});
    try temporary.dir.createDirPath(io, build ++ "/bin");
    try temporary.dir.writeFile(io, .{ .sub_path = build ++ "/revision", .data = "source\n" });
    try temporary.dir.createDirPath(io, ".local/bin");
    try temporary.dir.symLink(io, binary, ".local/bin/rui", .{});

    const Target = @import("host_restart_all.zig").Target;
    const prefix = "rui 0.90.1 (";
    const full = prefix ++ @as([1024 - prefix.len - 2]u8, @splat('x')) ++ ")\n";
    const expected: candidate.Version = .{ .schema = 90, .patch = 1 };
    const Row = struct { stdout: []const u8, exit: u8 = 0, running: anyerror!?candidate.Version, selected: anyerror!candidate.Version };
    for ([_]Row{
        .{ .stdout = full, .running = expected, .selected = expected },
        .{ .stdout = full, .exit = 1, .running = null, .selected = error.UpgradeChildFailed },
        .{ .stdout = full ++ "\n", .running = error.StreamTooLong, .selected = error.StreamTooLong },
        .{ .stdout = prefix ++ "truncated\n", .running = null, .selected = error.IneligibleInstallation },
        .{ .stdout = "rui 0.090.1 (fixture)\n", .running = null, .selected = error.IneligibleInstallation },
    }) |row| {
        const script = try std.fmt.allocPrint(arena.allocator(), "#!/bin/sh\n[ \"$#\" = 1 ] && [ \"$1\" = --version ] || exit 3\nprintf '%s' '{s}'\nexit {d}\n", .{ row.stdout, row.exit });
        try temporary.dir.writeFile(io, .{ .sub_path = build ++ "/bin/rui", .data = script, .flags = .{ .permissions = .fromMode(0o700) } });
        try std.testing.expectEqual(row.running, installedVersion(allocator, io, home, binary, null));
        const selected = Target.init(init, allocator, home, null, null);
        defer if (selected) |target| target.deinit(allocator) else |_| {};
        const version: anyerror!candidate.Version = if (selected) |target| target.version else |err| err;
        try std.testing.expectEqual(row.selected, version);
    }

    const Delayed = struct {
        var started: std.atomic.Value(bool) = .init(false);
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const time = clock.now(std.testing.io);
            return if (clock == .awake and started.swap(true, .monotonic)) time.addDuration(.fromSeconds(6)) else time;
        }
    };
    var vtable = io.vtable.*;
    vtable.now = Delayed.now;
    var late = init;
    late.io.vtable = &vtable;
    try temporary.dir.writeFile(io, .{ .sub_path = build ++ "/bin/rui", .data = "#!/bin/sh\nprintf 'rui 0.90.1 (fixture)\\n'\n" });
    Delayed.started.store(false, .monotonic);
    try std.testing.expectError(error.Timeout, installedVersion(allocator, late.io, home, binary, null));
    Delayed.started.store(false, .monotonic);
    try std.testing.expectError(error.Timeout, Target.init(late, allocator, home, null, null));
    Delayed.started.store(false, .monotonic);
    try std.testing.expectError(error.Timeout, Installation.executableVersion(allocator, late.io, binary, null));
}

pub fn observe(allocator: std.mem.Allocator, io: std.Io, home: []const u8, directory: []const u8, cancellation: ?*const client.Cancellation) !Observation {
    try process.check(cancellation);
    var seen: activation.Seen = .{};
    var cause: []const u8 = "";
    var observed: client.HostControlObservation = undefined;
    var snapshot: ?identity.Snapshot = null;
    defer if (snapshot) |*value| value.deinit(allocator);
    var version: candidate.Version = undefined;
    var sources: ?*Sources = null;
    defer if (sources) |value| value.deinit(allocator);
    while (true) switch (activation.eligibility(seen)) {
        .read => |read| switch (read) {
            .status => seen.status = switch (client.hostStatus(io, .{ .selected = directory }, null)) {
                .unavailable => .unavailable,
                .fenced, .owned_unavailable => .owned_unavailable,
                .access_failure => .access_failure,
                .incompatible => .incompatible,
                .ready => .ready,
            },
            .observe => seen.observed = if (client.observeHostForUpgrade(allocator, io, directory, null)) |value| observed: {
                observed = value;
                break :observed true;
            } else |err| if (err == error.OutOfMemory) return err else refused(&cause, err),
            .snapshot => seen.snapshot = if (identity.snapshot(allocator, observed.pid)) |value| taken: {
                snapshot = value;
                break :taken true;
            } else |err| if (err == error.OutOfMemory) return err else refused(&cause, err),
            .version => seen.managed = if (try installedVersion(allocator, io, home, snapshot.?.executable, cancellation)) |value| managed: {
                version = value;
                break :managed true;
            } else false,
            .environment => seen.environment = restartableEnvironment(snapshot.?.environment),
            .sources => seen.sources = if (Sources.init(allocator, snapshot.?.argv)) |value| reconstructed: {
                sources = value;
                break :reconstructed true;
            } else |err| if (err == error.OutOfMemory) return err else refused(&cause, err),
            .directory => {
                var directory_buffer: [protocol.max_store_bytes]u8 = undefined;
                const request = &sources.?.request;
                const canonical = platform.canonicalStoreDestination(io, request.dir, &directory_buffer) catch |err| {
                    cause = @errorName(err);
                    seen.directory = .unavailable;
                    continue;
                };
                if (!std.mem.eql(u8, canonical, observed.directory())) {
                    seen.directory = .mismatch;
                    continue;
                }
                request.dir = try sources.?.arena.allocator().dupe(u8, canonical);
                seen.directory = .same;
            },
            .confirm => {
                const confirmed = client.observeHostForUpgrade(allocator, io, directory, null);
                if (confirmed) |_| {} else |err| if (err == error.OutOfMemory) return err;
                const unconfirmed = confirmation(observed, confirmed, identity.generation(observed.pid), snapshot.?.started);
                seen.confirmed = unconfirmed == null;
                if (unconfirmed) |text| cause = text;
            },
        },
        .absent => return .absent,
        .unsupported => |limitation| return .{ .unsupported = .because(limitation, cause) },
        .managed => {
            defer snapshot = null;
            defer sources = null;
            return .{ .managed = .{ .observed = observed, .snapshot = snapshot.?, .sources = sources.?, .version = version } };
        },
    };
}

fn confirmation(observed: client.HostControlObservation, confirmed: anyerror!client.HostControlObservation, started: anyerror!u64, snapshot_started: u64) ?[]const u8 {
    const current = confirmed catch |err| return @errorName(err);
    if (observed.difference(current)) |fact| return @tagName(fact);
    const now = started catch |err| return @errorName(err);
    return if (now == snapshot_started) null else "start_changed";
}

test "a Host is confirmed only by the same identity and start time, and a refusal names its cause" {
    var observed: client.HostControlObservation = .{ .foreign = true, .pid = 7, .facts = .{ .instance = @splat(1) } };
    try observed.facts.store.set("/store");
    var other_pid = observed;
    other_pid.pid = 8;
    var other_instance = observed;
    other_instance.facts.instance = @splat(2);
    var other_store = observed;
    try other_store.facts.store.set("/other");
    const Row = struct { confirmed: anyerror!client.HostControlObservation, started: anyerror!u64, cause: ?[]const u8 };
    for ([_]Row{
        .{ .confirmed = observed, .started = 42, .cause = null },
        .{ .confirmed = error.ForeignHostStatusFailed, .started = 42, .cause = "ForeignHostStatusFailed" },
        .{ .confirmed = error.TransferInactive, .started = error.HostProcessSnapshotUnavailable, .cause = "TransferInactive" },
        .{ .confirmed = other_pid, .started = 42, .cause = "pid_changed" },
        .{ .confirmed = other_instance, .started = 42, .cause = "instance_changed" },
        .{ .confirmed = other_store, .started = 42, .cause = "store_changed" },
        .{ .confirmed = other_store, .started = 41, .cause = "store_changed" },
        .{ .confirmed = observed, .started = error.HostProcessSnapshotUnavailable, .cause = "HostProcessSnapshotUnavailable" },
        .{ .confirmed = observed, .started = 41, .cause = "start_changed" },
    }) |row| {
        const actual = confirmation(observed, row.confirmed, row.started, 42);
        if (row.cause) |cause| try std.testing.expectEqualStrings(cause, actual.?) else try std.testing.expectEqual(null, actual);
    }
}

const check_worker = @import("connection_check_worker.zig");
pub const DraftCheckOutcome = check_worker.Outcome;

pub fn checkDraftConnection(init: std.process.Init, directory: []const u8, name: @import("connection.zig").Name, change: host_start.ConnectionChange, find: bool, cancellation: *const client.Cancellation, failure: *start_report.Failure) !DraftCheckOutcome {
    try process.check(cancellation);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    var draft = try host_start.prepareDraftConnection(init, memory.allocator(), directory, name, change, failure);
    const scope = try proveDraftCheckContext(init, directory, draft.credential_env_name, cancellation);
    draft.input.find = find;
    const outcome = try check_worker.launch(init, draft.input, &cancellation.stopped);
    try process.check(cancellation);
    if (!scope.stillSelected(init, directory)) return error.ConnectionCheckScopeChanged;
    const current = host_start.prepareDraftConnection(init, memory.allocator(), directory, name, change, failure) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.ConnectionCheckScopeChanged,
    };
    if (!std.mem.eql(u8, draft.input.document, current.input.document)) return error.ConnectionCheckScopeChanged;
    try process.check(cancellation);
    return outcome;
}

const DraftCheckContext = union(enum) {
    absent,
    running: struct { host: client.HostControlObservation, started: u64 },

    fn stillSelected(self: DraftCheckContext, init: std.process.Init, dir: []const u8) bool {
        return switch (self) {
            .absent => client.hostStatus(init.io, .{ .selected = dir }, null) == .unavailable,
            .running => |before| confirmation(before.host, client.observeLocalHostControl(init.io, dir), identity.generation(before.host.pid), before.started) == null,
        };
    }
};

fn proveDraftCheckContext(init: std.process.Init, dir: []const u8, env_name: ?[]const u8, cancel: *const client.Cancellation) !DraftCheckContext {
    const credential: ?[:0]const u8 = if (env_name) |name| try init.gpa.dupeSentinel(u8, name, 0) else null;
    defer if (credential) |name| init.gpa.free(name);
    if (!draft_scope.clientSupported(.{
        .dir = dir,
        .directory = platform.resolveClientSelection(dir) == .directory,
        .names = init.environ_map.array_hash_map.keys(),
        .home = .{ .inherited = inherited("HOME"), .given = init.environ_map.get("HOME") },
        .credential = if (credential) |name| .{ .inherited = inherited(name), .given = init.environ_map.get(name) } else null,
    })) return error.UnsupportedConnectionCheckScope;
    switch (client.hostStatus(init.io, .{ .selected = dir }, null)) {
        .unavailable => return .absent,
        .ready => {},
        else => return error.UnsupportedConnectionCheckScope,
    }
    try process.check(cancel);
    const observed = client.observeLocalHostControl(init.io, dir) catch return error.UnsupportedConnectionCheckScope;
    var snapshot = identity.snapshot(init.gpa, observed.pid) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.UnsupportedConnectionCheckScope,
    };
    defer snapshot.deinit(init.gpa);
    if (!std.mem.eql(u8, snapshot.executable, try @import("self_executable.zig").path(init.io)) or !restartableEnvironment(snapshot.environment))
        return error.UnsupportedConnectionCheckScope;
    const sources = Sources.init(init.gpa, snapshot.argv) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.UnsupportedConnectionCheckScope,
    };
    defer sources.deinit(init.gpa);
    const request = sources.request;
    if (!draft_scope.plainLaunch(request.settings_file, request.assignments)) return error.UnsupportedConnectionCheckScope;
    var directory_buffer: [protocol.max_store_bytes]u8 = undefined;
    const canonical = platform.canonicalStoreDestination(init.io, request.dir, &directory_buffer) catch return error.UnsupportedConnectionCheckScope;
    if (!std.mem.eql(u8, canonical, observed.directory())) return error.UnsupportedConnectionCheckScope;
    const launch_names = @import("transport_environment").all ++ [_][:0]const u8{ "HOME", "TMPDIR" };
    var named: [launch_names.len + 1]draft_scope.Named = undefined;
    for (launch_names, named[0..launch_names.len]) |name, *value| value.* = .{ .name = name, .inherited = inherited(name) };
    const compared = if (credential) |name| compared: {
        named[launch_names.len] = .{ .name = name, .inherited = inherited(name) };
        break :compared named[0..];
    } else named[0..launch_names.len];
    if (!try draft_scope.launchedAlike(snapshot.environment, compared)) return error.UnsupportedConnectionCheckScope;
    const selected: DraftCheckContext = .{ .running = .{ .host = observed, .started = snapshot.started } };
    if (!selected.stillSelected(init, dir)) return error.ConnectionCheckScopeChanged;
    try process.check(cancel);
    return selected;
}

fn inherited(name: [:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

fn refused(cause: *[]const u8, err: anyerror) bool {
    cause.* = @errorName(err);
    return false;
}

fn sameSnapshot(a: *const identity.Snapshot, b: *const identity.Snapshot) bool {
    if (a.pid != b.pid or a.started != b.started or !std.mem.eql(u8, a.executable, b.executable)) return false;
    for ([_][]const []const u8{ a.argv, a.environment }, [_][]const []const u8{ b.argv, b.environment }) |left, right| {
        if (left.len != right.len) return false;
        for (left, right) |l, r| if (!std.mem.eql(u8, l, r)) return false;
    }
    return true;
}

fn restartableEnvironment(environment: []const []const u8) bool {
    for (environment) |entry| {
        const equals = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
        const name = entry[0..equals];
        const value = entry[equals + 1 ..];
        if (draft_scope.loaderVariable(name)) return false;
        for ([_][]const u8{ "HOME", "TMPDIR", "SSL_CERT_FILE" } ++ credential_location.variables) |path_name| {
            if (std.mem.eql(u8, name, path_name) and value.len != 0 and !std.fs.path.isAbsolute(value)) return false;
        }
        if (std.mem.eql(u8, name, "SSL_CERT_DIR")) {
            var paths = std.mem.tokenizeScalar(u8, value, ':');
            while (paths.next()) |path| if (!std.fs.path.isAbsolute(path)) return false;
        }
    }
    return true;
}

fn nowNanos(io: std.Io) i96 {
    return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
}

fn sleepToward(io: std.Io, until: i96) !bool {
    const remaining = until - nowNanos(io);
    if (remaining <= 0) return false;
    try std.Io.sleep(io, .fromNanoseconds(@intCast(@min(remaining, 50 * std.time.ns_per_ms))), .awake);
    return true;
}

pub fn awaitRetirementWithin(io: std.Io, store: []const u8, within_ns: u64) !bool {
    const until = nowNanos(io) + within_ns;
    while (platform.StoreLease.observe(io, store) != .unowned) {
        if (!try sleepToward(io, until)) return false;
    }
    return true;
}

fn arguments(allocator: std.mem.Allocator, binary: []const u8, request: host_start.Spawn, command: enum { check, start }) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ binary, "host" });
    try argv.appendSlice(allocator, switch (command) {
        .check => &.{ "settings", "--check", "--" ++ settings_handoff.check_option },
        .start => &.{ "start", "--" ++ settings_handoff.input_option, "0" },
    });
    try argv.appendSlice(allocator, &.{ "--store", request.dir });
    if (request.settings_file) |file| try argv.appendSlice(allocator, &.{ "--settings", file });
    for (request.assignments) |value| try argv.appendSlice(allocator, &.{ "--set", value });
    return argv.toOwnedSlice(allocator);
}

fn childRun(allocator: std.mem.Allocator, result: process.Result) !activation.Run {
    const succeeded = result.term.success();
    return .{ .succeeded = succeeded, .refusal = if (succeeded) null else try refusal(allocator, result), .stdout = result.stdout };
}

fn refusal(allocator: std.mem.Allocator, result: process.Result) !?start_report.Failure {
    for ([_][]const u8{ result.stdout, result.stderr }) |bytes| {
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |end| {
            if (try start_report.parseLine(allocator, bytes[start .. end + 1])) |failure| return failure;
            start = end + 1;
        }
    }
    return null;
}

fn stopObserved(io: std.Io, allocator: std.mem.Allocator, plan: *const Plan, context: process.Context) !client.HostStopResult {
    const directory = plan.sources.request.dir;
    if (plan.observed.foreign) {
        const instance = std.fmt.bytesToHex(plan.observed.facts.instance, .lower);
        const result = try process.runIn(allocator, io, &.{ plan.snapshot.executable, "host", "pause", "--store", directory, "--instance", &instance }, null, 8192, .fromSeconds(product_defaults.host_shutdown_seconds + 5), context);
        defer process.dispose(allocator, result);
        if (!result.term.success()) return error.UpgradeChildFailed;
        return .acknowledged;
    }
    var reply: client.ReplyBuffer = .{};
    return client.stopHost(io, .{ .store = directory, .instance = plan.observed.facts.instance }, &reply);
}

fn retired(io: std.Io, allocator: std.mem.Allocator, plan: *const Plan) !bool {
    const until = nowNanos(io) + product_defaults.host_shutdown_seconds * std.time.ns_per_s;
    const stopped: activation.Process = .{ .pid = plan.snapshot.pid, .started = plan.snapshot.started };
    var seen: activation.Retirement = .{ .stopped = stopped };
    while (true) switch (seen.step()) {
        .read => |read| switch (read) {
            .process => seen.known = .{ .process_gone = identity.retired(stopped.pid, stopped.started) catch false },
            .lease => seen.known = .{ .lease_released = platform.StoreLease.observe(io, plan.sources.request.dir) == .unowned },
            .peer => seen.known = .{ .peer = if (client.observeUpgradePeer(allocator, io, plan.sources.request.dir, until)) |value| peer: {
                var peer = value;
                defer peer.deinit(allocator);
                break :peer .{ .serving = .{ .pid = peer.pid, .started = peer.started } };
            } else |_| .unreadable },
        },
        .retired => return true,
        .again => {
            if (!try sleepToward(io, until)) return false;
            seen = .{ .stopped = stopped };
        },
    };
}

fn verify(init: std.process.Init, allocator: std.mem.Allocator, plan: *const Plan, executable: []const u8, version: candidate.Version, checked: settings_handoff.Digest, context: process.Context) !ActivationOutcome {
    const until = nowNanos(init.io) + @import("HostStartupWait.zig").readiness_ns;
    while (nowNanos(init.io) < until) {
        if (try verifyPass(init, allocator, plan, executable, version, checked, context, until)) |outcome| return outcome;
        _ = try sleepToward(init.io, until);
    }
    return .{ .unconfirmed = .verifying };
}

fn verificationPeer(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, until: i96) error{OutOfMemory}!?identity.Snapshot {
    return client.observeUpgradePeer(allocator, io, directory, until) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return null;
    };
}

fn verifyPass(init: std.process.Init, allocator: std.mem.Allocator, plan: *const Plan, executable: []const u8, version: candidate.Version, checked: settings_handoff.Digest, context: process.Context, until: i96) !?ActivationOutcome {
    const directory = plan.sources.request.dir;
    var probe: activation.Probe = .{ .checked = checked, .stopped = .{
        .instance = plan.observed.facts.instance,
        .store = plan.observed.facts.store.slice(),
    } };
    var before: ?identity.Snapshot = null;
    defer if (before) |*peer| peer.deinit(allocator);
    var after: ?identity.Snapshot = null;
    defer if (after) |*peer| peer.deinit(allocator);
    var facts: client.StatusFacts = undefined;
    var own: protocol_reply.HostStatus = undefined;
    while (true) switch (activation.verdict(probe)) {
        .read => |read| switch (read) {
            .before => {
                before = try verificationPeer(allocator, init.io, directory, until);
                probe.before = before != null;
            },
            .status => {
                facts = client.readForeignHostStatus(allocator, init.io, executable, directory, until, context) catch |err| {
                    probe.status = switch (err) {
                        error.OutOfMemory => return err,
                        error.ForeignHostStatusFailed, error.InvalidForeignHostStatus => .unanswered,
                        else => .unavailable,
                    };
                    continue;
                };
                probe.status = .{ .answered = .{ .instance = facts.instance, .store = facts.store.slice() } };
            },
            .after => {
                after = try verificationPeer(allocator, init.io, directory, until);
                probe.after = if (after) |*peer| sameSnapshot(&before.?, peer) else false;
            },
            .version => probe.version = version: {
                const home = init.environ_map.get("HOME") orelse break :version .unknown;
                const actual = (try installedVersion(allocator, init.io, home, after.?.executable, null)) orelse break :version .unknown;
                break :version .{ .order = actual.order(version) };
            },
            .own => probe.own = own: {
                own = client.hostStatus(init.io, .{ .selected = directory }, null);
                break :own switch (own) {
                    .ready => |*ready| .{ .ready = .{
                        .identity = .{ .instance = ready.instance, .store = ready.store.slice() },
                        .settings_digest = ready.settings_digest,
                    } },
                    .incompatible => .incompatible,
                    .fenced, .unavailable, .owned_unavailable, .access_failure => .unavailable,
                };
            },
            .final => probe.final = if (try verificationPeer(allocator, init.io, directory, until)) |peer| final: {
                var last = peer;
                defer last.deinit(allocator);
                break :final if (sameSnapshot(&after.?, &last)) .{ .same = last.pid } else .differs;
            } else .differs,
        },
        .again => return null,
        .done => |outcome| return outcome,
    };
}

pub fn runActivation(initial: activation.Facts, driver: anytype) activation.Outcome {
    var facts = initial;
    while (true) {
        const effect = activation.next(facts, driver.cancelled());
        if (effect == .done) return effect.done;
        driver.perform(effect, &facts) catch |err| return .{ .faulted = .{
            .effect = std.meta.activeTag(effect),
            .cause = protocol.Bounded(64).from(@errorName(err)) catch unreachable,
        } };
    }
}

const ActivationDriver = struct {
    init: std.process.Init,
    allocator: std.mem.Allocator,
    plan: ?*const Plan,
    private: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    environment: *std.process.Environ.Map,
    context: process.Context,
    target: []const u8,
    version: candidate.Version,
    cancellation: ?*const client.Cancellation,
    progress: ?Progress,
    executable: []const u8 = undefined,
    request: host_start.Spawn = undefined,
    checked: ?process.Result = null,
    current: client.HostControlObservation = undefined,

    fn cancelled(self: *ActivationDriver) bool {
        process.check(self.cancellation) catch return true;
        return false;
    }

    fn perform(self: *ActivationDriver, effect: activation.Effect, facts: *activation.Facts) !void {
        const plan = self.plan.?;
        switch (effect) {
            .resolve_target => {
                for (plan.snapshot.environment) |entry| {
                    const equal = std.mem.indexOfScalar(u8, entry, '=').?;
                    try self.environment.put(entry[0..equal], entry[equal + 1 ..]);
                }
                const path = try std.fmt.allocPrint(self.arena.allocator(), "{s}/bin/rui", .{self.target});
                self.executable = std.Io.Dir.cwd().realPathFileAlloc(self.init.io, path, self.arena.allocator()) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    facts.target_failed = .resolving;
                    return;
                };
                facts.same_executable = std.mem.eql(u8, self.executable, plan.snapshot.executable);
            },
            .confirm_current => facts.current = if (client.observeHostForUpgrade(self.private, self.init.io, plan.sources.request.dir, null)) |value|
                (if (confirmation(plan.observed, value, identity.generation(value.pid), plan.snapshot.started) != null)
                    .changed
                else
                    .{ .same = .{ .running = .{ .instance = value.facts.instance, .pid = value.pid }, .settings = value.facts.settings_digest } })
            else |err| if (err == error.OutOfMemory) return err else .unreadable,
            .reconstruct_sources => facts.sources = if (host_start.restartSources(self.arena.allocator(), plan.sources.request)) |value| sources: {
                self.request = value;
                break :sources true;
            } else |err| if (err == error.OutOfMemory) return err else false,
            .check_target => {
                const check_argv = try arguments(self.arena.allocator(), self.executable, self.request, .check);
                const result = process.runIn(self.private, self.init.io, check_argv, self.cancellation, settings_handoff.max_bytes, .fromSeconds(300), self.context) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    facts.check = if (err == error.Cancelled) .cancelled else .unavailable;
                    return;
                };
                self.checked = result;
                facts.check = .of(try childRun(self.private, result));
            },
            .reobserve => facts.before_stop = if (client.observeHostForUpgrade(self.private, self.init.io, self.request.dir, null)) |value| reobserved: {
                self.current = value;
                break :reobserved if (self.current.isSameHost(plan.observed)) .same else .changed;
            } else |err| if (err == error.OutOfMemory) return err else .unreadable,
            .snapshot => facts.snapshot = if (identity.snapshot(self.private, self.current.pid)) |value| fresh: {
                var taken = value;
                defer taken.deinit(self.private);
                break :fresh if (sameSnapshot(&plan.snapshot, &taken)) .same else .changed;
            } else |err| if (err == error.OutOfMemory) return err else .unreadable,
            .stop => {
                Progress.send(self.progress, .stopping);
                const stopped = try stopObserved(self.init.io, self.private, plan, self.context);
                facts.stop = if (stopped == .instance_changed) .instance_changed else .done;
            },
            .await_retirement => {
                Progress.send(self.progress, .awaiting_retirement);
                facts.retired = try retired(self.init.io, self.private, plan);
            },
            .start => {
                Progress.send(self.progress, .starting);
                try process.waitForTestGate(self.allocator, self.init.io, self.init.environ_map.get("RUI_TEST_UPGRADE_BEFORE_START_GATE"), null, .fromSeconds(300));
                const start_argv = try arguments(self.arena.allocator(), self.executable, self.request, .start);
                var start_context = self.context;
                start_context.input = self.checked.?.stdout;
                const started = try process.runIn(self.private, self.init.io, start_argv, null, 8192, .fromSeconds(300), start_context);
                defer process.dispose(self.private, started);
                facts.start = .of(try childRun(self.private, started));
            },
            .verify => {
                Progress.send(self.progress, .verifying);
                facts.proof = try verify(self.init, self.private, plan, self.executable, self.version, facts.check.?.ok, self.context);
            },
            .done => unreachable,
        }
    }
};

pub fn activate(init: std.process.Init, allocator: std.mem.Allocator, observation: *const Observation, census: @FieldType(activation.Facts, "census"), target: []const u8, version: candidate.Version, cancellation: ?*const client.Cancellation, progress: ?Progress) ActivationOutcome {
    const facts: activation.Facts = .{
        .eligibility = switch (observation.*) {
            .absent => .absent,
            .unsupported => |reason| .{ .unsupported = reason },
            .managed => |*plan| .{ .managed = .{
                .order = plan.version.order(version),
                .environment_parses = activation.environmentParses(plan.snapshot.environment),
            } },
        },
        .census = census,
    };
    const plan: ?*const Plan = if (observation.* == .managed) &observation.managed else null;
    var wiping: secret_value.WipingAllocator = .{ .backing = allocator };
    const private = wiping.allocator();
    var arena: std.heap.ArenaAllocator = .init(private);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(private);
    defer environment.deinit();
    var driver: ActivationDriver = .{
        .init = init,
        .allocator = allocator,
        .plan = plan,
        .private = private,
        .arena = &arena,
        .environment = &environment,
        .context = .{ .environ_map = &environment, .cwd = .{ .path = "/" } },
        .target = target,
        .version = version,
        .cancellation = cancellation,
        .progress = progress,
    };
    defer if (driver.checked) |result| process.dispose(private, result);
    return runActivation(facts, &driver);
}

test "replacement verification retries an unavailable peer but faults on snapshot allocation failure" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var temp = try @import("socket_fixture.zig").Directory.init();
    defer temp.cleanup();
    const directory = temp.root[0..temp.root_len];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    const config = try std.fmt.allocPrint(arena.allocator(), "{{\"interface\":{{\"dir\":\"{s}\"}}}}", .{directory});
    try temp.dir.writeFile(io, .{ .sub_path = "host.json", .data = config, .flags = .{ .permissions = .fromMode(0o600) } });
    const paths = try platform.resolveClientPaths(io, directory);
    try std.testing.expectEqualStrings(directory, std.fs.path.dirname(paths.socket.slice()).?);
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = gpa, .io = io, .environ_map = &environment, .preopens = .empty };
    const version: candidate.Version = .{ .schema = 90, .patch = 1 };
    const sources = try Sources.init(gpa, &.{ "rui", "host", "serve", "--store", directory });
    defer sources.deinit(gpa);
    const plan: Plan = .{ .observed = .{ .foreign = true, .pid = 1, .facts = .{ .instance = @splat(1) } }, .snapshot = undefined, .sources = sources, .version = version };
    const executable = "/nonexistent/fixture/bin/rui";
    try std.testing.expectEqual(null, try verifyPass(init, gpa, &plan, executable, version, @splat(0), .{}, nowNanos(io) + std.time.ns_per_s));

    const address = try std.Io.net.UnixAddress.init(paths.socket.slice());
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var driver: ActivationDriver = .{
        .init = init,
        .allocator = gpa,
        .plan = &plan,
        .private = failing.allocator(),
        .arena = &arena,
        .environment = &environment,
        .context = .{},
        .target = directory,
        .executable = executable,
        .version = version,
        .cancellation = null,
        .progress = null,
    };
    const outcome = runActivation(.{
        .eligibility = .{ .managed = .{ .order = .lt, .environment_parses = true } },
        .same_executable = false,
        .sources = true,
        .check = .{ .ok = @splat(0) },
        .before_stop = .same,
        .snapshot = .same,
        .stop = .done,
        .retired = true,
        .start = .started,
    }, &driver);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(.faulted, std.meta.activeTag(outcome));
    try std.testing.expectEqual(.verify, outcome.faulted.effect);
    try std.testing.expectEqualStrings("OutOfMemory", outcome.faulted.cause.slice());
}

test "SH-136 lifecycle preserves the effect and cause of every unexpected failure" {
    const effects = [_]std.meta.Tag(activation.Effect){
        .resolve_target, .confirm_current, .reconstruct_sources, .check_target,
        .reobserve,      .snapshot,        .stop,                .await_retirement,
        .start,          .verify,
    };
    const stages = [_]?activation.Stage{
        null, null, null, null, null, null, .stopping, .awaiting_retirement, .starting, .verifying,
    };
    const Driver = struct {
        fail: ?std.meta.Tag(activation.Effect),
        seen: [effects.len]std.meta.Tag(activation.Effect) = undefined,
        count: usize = 0,

        fn cancelled(_: *@This()) bool {
            return false;
        }
        fn perform(self: *@This(), effect: activation.Effect, facts: *activation.Facts) !void {
            const tag = std.meta.activeTag(effect);
            self.seen[self.count] = tag;
            self.count += 1;
            if (self.fail == tag) return error.InjectedFailure;
            switch (effect) {
                .resolve_target => facts.same_executable = true,
                .confirm_current => facts.current = .{ .same = .{
                    .running = .{ .instance = @splat(1), .pid = 1 },
                    .settings = @splat(1),
                } },
                .reconstruct_sources => facts.sources = true,
                .check_target => facts.check = .{ .ok = @splat(2) },
                .reobserve => facts.before_stop = .same,
                .snapshot => facts.snapshot = .same,
                .stop => facts.stop = .done,
                .await_retirement => facts.retired = true,
                .start => facts.start = .started,
                .verify => facts.proof = .{ .unconfirmed = .verifying },
                .done => unreachable,
            }
        }
    };
    const initial: activation.Facts = .{ .eligibility = .{ .managed = .{
        .order = .lt,
        .environment_parses = true,
    } } };
    for (effects, stages, 0..) |effect, stage, index| {
        var driver: Driver = .{ .fail = effect };
        const result = runActivation(initial, &driver);
        try std.testing.expect(result == .faulted);
        try std.testing.expectEqual(effect, result.faulted.effect);
        try std.testing.expectEqualStrings("InjectedFailure", result.faulted.cause.slice());
        try std.testing.expectEqual(stage, result.faulted.effect.stage());
        try std.testing.expectEqualSlices(std.meta.Tag(activation.Effect), effects[0 .. index + 1], driver.seen[0..driver.count]);
    }
    var driver: Driver = .{ .fail = null };
    const result = runActivation(initial, &driver);
    try std.testing.expectEqual(activation.Stage.verifying, result.unconfirmed);
    try std.testing.expectEqualSlices(std.meta.Tag(activation.Effect), &effects, driver.seen[0..driver.count]);
}

test "upgrade public commands preserve semantic sources and Host directory routing" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_]host_start.Spawn{
        .{ .dir = "/host" },
        .{ .dir = "/host", .settings_file = "/private/settings\xff.json" },
        .{ .dir = "/host", .assignments = &.{ "providers={}", "execution.backgroundAfterMs=3", "execution.backgroundAfterMs=7" } },
        .{ .dir = "/host", .settings_file = "-" },
        .{ .dir = "/host", .settings_file = "relative.json" },
        .{ .dir = "/host", .assignments = &.{"store.sqlite.dir=/moved/data"} },
        .{ .dir = "/host", .assignments = &.{"interface.dir=/moved/interface"} },
        .{ .dir = "/host", .assignments = &.{"store.mysql.url=env:PRIVATE_DATABASE"} },
    }) |request| {
        inline for (.{ .check, .start }) |command| {
            const argv = try arguments(arena.allocator(), "/target/bin/rui", request, command);
            try std.testing.expectEqualStrings("/target/bin/rui", argv[0]);
            try std.testing.expectEqualStrings("host", argv[1]);
            try std.testing.expectEqualStrings("--store", argv[5]);
            try std.testing.expectEqualStrings(request.dir, argv[6]);
            var offset: usize = 7;
            if (request.settings_file) |file| {
                try std.testing.expectEqualStrings("--settings", argv[offset]);
                try std.testing.expectEqualStrings(file, argv[offset + 1]);
                offset += 2;
            }
            for (request.assignments) |value| {
                try std.testing.expectEqualStrings("--set", argv[offset]);
                try std.testing.expectEqualStrings(value, argv[offset + 1]);
                offset += 2;
            }
            try std.testing.expectEqual(offset, argv.len);
        }
    }
}

test "all credential location variables must be restartable paths" {
    inline for (credential_location.variables) |name| {
        try std.testing.expect(!restartableEnvironment(&.{name ++ "=relative"}));
        try std.testing.expect(restartableEnvironment(&.{name ++ "=/absolute"}));
        try std.testing.expect(restartableEnvironment(&.{name ++ "="}));
    }
}

test "upgrade restartable environment refuses inherited unsafe variables" {
    try std.testing.expect(!restartableEnvironment(&.{"LD_PRELOAD=/custom"}));
    try std.testing.expect(!restartableEnvironment(&.{"SSL_CERT_FILE=relative.pem"}));
    try std.testing.expect(restartableEnvironment(&.{ "HOME=/home/fixture", "PRIVATE=secret\xff" }));
}

test "upgrade running sources wipe on success and every allocation failure" {
    const Probe = struct {
        backing: std.mem.Allocator,
        header: ?[*]u8 = null,
        stale: bool = false,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const bytes = self.backing.rawAlloc(len, alignment, ret) orelse return null;
            if (self.header == null) self.header = bytes;
            return bytes;
        }
        fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (bytes.ptr != self.header) for (bytes) |byte| {
                if (byte != 0) self.stale = true;
            };
            self.backing.rawFree(bytes, alignment, ret);
        }
        fn exercise(gpa: std.mem.Allocator) !void {
            var probe: @This() = .{ .backing = gpa };
            defer std.debug.assert(!probe.stale);
            const source = try Sources.init(probe.allocator(), &.{ "rui", "host", "serve", "--store", "/host", "--set", "providers.codex.endpoint=https://private-restart-key.test/responses" });
            defer source.deinit(probe.allocator());
            try std.testing.expect(source.request.assignments.len > 0);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.exercise, .{});
}
