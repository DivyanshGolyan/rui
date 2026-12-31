const std = @import("std");
const os = @import("os");
const attempt = @import("attempt.zig");
const named_scratch = @import("named_scratch.zig");
const output_retention = @import("output_retention.zig");
const platform = @import("platform.zig");
const pages = @import("os/pages.zig");
const system_path = @import("os/system_path.zig");
const environment = @import("environment.zig");
const shell_context = @import("shell_context.zig");
const bash_paths = @import("bash_paths.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const protocol = @import("protocol.zig");
const BashLifecycle = @import("BashLifecycle.zig");
const deadline = @import("deadline.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const store = @import("store.zig");
const tools = @import("tools.zig");
const test_poll = @import("test_poll");
const bash_service = @import("testing/bash_service.zig");

pub const excerpt_bytes: usize = 20_000;
pub const copy_window_bytes: usize = 16 * 1024;
const fault_observation_delay_ms: u64 = 500;
pub const fault_gate_name = "bash-fault-gate";

pub fn readHostFacts(io: std.Io, allocator: std.mem.Allocator, home: ?[]const u8) !environment.HostFacts {
    const mapped = try pages.Mapped(struct {
        system: system_path.Buffer,
        path: [system_path.max_bytes]u8,
    }).map();
    defer mapped.unmap();
    const buffers = mapped.value;
    const executable = try @import("self_executable.zig").path(io);
    const directory = if (std.fs.path.dirname(executable)) |value| try allocator.dupe(u8, value) else null;
    errdefer if (directory) |value| allocator.free(value);
    const system = try allocator.dupe(u8, try system_path.read(io, &buffers.system, &buffers.path));
    errdefer allocator.free(system);
    const absolute_home = if (home) |value| if (std.fs.path.isAbsolute(value)) try allocator.dupe(u8, value) else null else null;
    return .{ .executable_dir = directory, .system_path = system, .home = absolute_home };
}

pub fn freeHostFacts(allocator: std.mem.Allocator, facts: environment.HostFacts) void {
    if (facts.executable_dir) |value| allocator.free(value);
    allocator.free(facts.system_path);
    if (facts.home) |value| allocator.free(value);
}

pub const default_facts: environment.HostFacts = .{ .executable_dir = null, .system_path = system_path.fixed, .home = null };

const fault_padding_bytes = 4 << 20;

fn padArguments(arena: std.mem.Allocator, block: environment.Block) !environment.Block {
    const padding = try arena.allocSentinel(u8, "RUI_FAULT_PADDING=".len + fault_padding_bytes, 0);
    @memcpy(padding[0.."RUI_FAULT_PADDING=".len], "RUI_FAULT_PADDING=");
    @memset(padding["RUI_FAULT_PADDING=".len..], 'x');
    const padded = try arena.allocSentinel(?[*:0]const u8, block.len + 1, null);
    @memcpy(padded[0..block.len], block);
    padded[block.len] = padding.ptr;
    return padded;
}

pub const ArgumentSizes = struct { command: usize = 0, environment: usize = 0, variables: usize = 0 };

fn blockBytes(block: []const ?[*:0]const u8) usize {
    var total: usize = 0;
    for (block) |entry| total += std.mem.len(entry.?) + 1;
    return total;
}

pub const arguments_message_bytes = 320;

pub fn argumentsTooLargeMessage(buffer: *[arguments_message_bytes]u8, sizes: ArgumentSizes) []const u8 {
    return std.fmt.bufPrint(buffer, "Bash was not started: the system refused its arguments as too large. The command is {d} bytes; the environment is {d} bytes in {d} variables. Put long content in stdin or a file, or send from a shell with a smaller environment.", .{ sizes.command, sizes.environment, sizes.variables }) catch unreachable;
}

const BashObservation = extern struct {
    kind: c_int,
    value: c_int,
};

extern fn rui_bash_observe(pid: c_int, observation: *BashObservation) c_int;
extern fn rui_bash_reap(pid: c_int, observation: *BashObservation) c_int;
extern fn rui_bash_exit_watch(pid: c_int) c_int;
extern fn rui_bash_ready_set() c_int;
extern fn rui_bash_ready_watch(set: c_int, fd: c_int, token: u32) c_int;
extern fn rui_bash_ready_take(set: c_int, tokens: [*]u32, capacity: c_int) c_int;
extern fn rui_bash_pipe_queued_bytes(fd: c_int, bytes: *u64) c_int;
extern fn rui_bash_group_absent(pgid: c_int) c_int;
extern fn rui_bash_group_holds_only(pgid: c_int, leader: c_int) c_int;
extern fn rui_bash_groups_alone(pgids: [*]const c_int, leaders: [*]const c_int, count: usize, alone: [*]u8) c_int;

pub const group_check_batch = 64;

pub const GroupCheck = struct {
    pgid: std.process.Child.Id,
    leader: std.process.Child.Id,
};

pub fn groupsAlone(checks: []const GroupCheck, alone: []bool) void {
    std.debug.assert(checks.len <= group_check_batch and alone.len >= checks.len);
    var pgids: [group_check_batch]c_int = undefined;
    var leaders: [group_check_batch]c_int = undefined;
    var answers: [group_check_batch]u8 = undefined;
    for (checks, 0..) |check, index| {
        pgids[index] = check.pgid;
        leaders[index] = check.leader;
    }
    const status = rui_bash_groups_alone(&pgids, &leaders, checks.len, &answers);
    for (alone[0..checks.len], 0..) |*value, index| value.* = status == 0 and answers[index] == 1;
}
pub const ReadySet = struct {
    handle: std.posix.fd_t,

    pub fn open() !ReadySet {
        const handle = rui_bash_ready_set();
        if (handle < 0) return error.BashReadySetFailed;
        return .{ .handle = handle };
    }

    pub fn close(self: ReadySet) void {
        _ = std.c.close(self.handle);
    }

    pub fn watch(self: ReadySet, execution: *Execution, token: u32) void {
        std.debug.assert(!execution.watched);
        const exit_watch = execution.exit_watch orelse return;
        for (std.enums.values(BashLifecycle.Stream)) |stream| {
            if (execution.lifecycle.view().pipes.get(stream) == .closed) continue;
            const pipe = execution.pipes.get(stream) orelse return;
            if (rui_bash_ready_watch(self.handle, pipe.handle, token) != 0) return;
        }
        if (rui_bash_ready_watch(self.handle, exit_watch, token) != 0) return;
        execution.watched = true;
    }

    pub fn take(self: ReadySet, tokens: []u32) ?[]u32 {
        const count = rui_bash_ready_take(self.handle, tokens.ptr, @intCast(tokens.len));
        if (count < 0) return null;
        return tokens[0..@intCast(count)];
    }
};

extern fn rui_bash_spawn(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: [*:0]const u8,
    pid: *std.c.pid_t,
    stdout_read: *c_int,
    stderr_read: *c_int,
    stdin_read: c_int,
    pad: *const LaunchPad,
) c_int;
extern fn rui_bash_pad_open(pad: *LaunchPad) void;
extern fn rui_bash_pad_close(pad: *LaunchPad) void;

pub const LaunchPad = extern struct {
    null_device: c_int,
    slots: [3]c_int,
    child_stack: ?*anyopaque,

    pub const unopened: LaunchPad = .{ .null_device = -1, .slots = @splat(-1), .child_stack = null };

    pub fn init() LaunchPad {
        var pad = unopened;
        rui_bash_pad_open(&pad);
        return pad;
    }

    pub fn deinit(self: *LaunchPad) void {
        rui_bash_pad_close(self);
    }
};

pub const LifecycleFault = enum {
    none,
    observe,
    reap,
    reap_watchdog,
    group_probe,
    tail_snapshot,
    signal,
    cleanup_watchdog,
};

pub const Faults = struct {
    preparation: bool = false,
    preparation_after_captures: bool = false,
    spawn: bool = false,
    arguments: bool = false,
    service: bool = false,
    capture_read: bool = false,
    capture_write: bool = false,
    seal: bool = false,
    cleanup: bool = false,
    lifecycle: LifecycleFault = .none,
    fault_gated: bool = false,
};

const Term = BashLifecycle.Term;
const CleanupFault = enum { none, persistent, gated };

const ServiceTime = union(enum) {
    live: std.Io,
    supplied: std.Io.Clock.Timestamp,

    fn observe(self: ServiceTime) std.Io.Clock.Timestamp {
        return switch (self) {
            .live => |io| .now(io, .awake),
            .supplied => |now| now,
        };
    }
};

fn faultGateActive(io: std.Io, scratch_path: []const u8) bool {
    var scratch = std.Io.Dir.cwd().openDir(io, scratch_path, .{}) catch return true;
    defer scratch.close(io);
    _ = scratch.statFile(io, fault_gate_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return true,
    };
    return true;
}

fn decodeObservation(observation: BashObservation) Term {
    return switch (observation.kind) {
        1 => .{ .exited = @intCast(observation.value) },
        2 => .{ .signal = @intCast(observation.value) },
        else => .{ .unknown = @bitCast(observation.value) },
    };
}

var test_places: bash_paths.Places = undefined;

test "native Bash observation agrees with reap for wide process exit values" {
    for ([_]struct { raw: c_int, expected: u8 }{
        .{ .raw = 2, .expected = 2 },
        .{ .raw = 257, .expected = 1 },
        .{ .raw = 512, .expected = 0 },
        .{ .raw = -1, .expected = 255 },
    }) |case| {
        const pid = std.c.fork();
        if (pid == 0) std.c._exit(case.raw);
        if (pid < 0) return error.TestForkFailed;
        var reaped = false;
        defer if (!reaped) {
            _ = std.c.waitpid(pid, null, 0);
        };

        const Observation = struct {
            pid: c_int,
            value: BashObservation = undefined,

            fn ready(self: *@This()) !bool {
                const result = rui_bash_observe(self.pid, &self.value);
                try std.testing.expect(result >= 0);
                return result == 1;
            }
        };
        var observed: Observation = .{ .pid = pid };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(1500)), &observed, Observation.ready);
        try std.testing.expectEqual(Term{ .exited = case.expected }, decodeObservation(observed.value));

        var consumed: BashObservation = undefined;
        try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(pid, &consumed));
        reaped = true;
        try std.testing.expectEqual(Term{ .exited = case.expected }, decodeObservation(consumed));
    }
}

pub const Scratch = struct {
    io: std.Io,
    path: []const u8,
    budget: ScratchBudget,
};

pub const CleanupFailure = struct {
    err: anyerror,
    operation: enum { unlink, ftruncate },
    name: protocol.Bounded(96),

    pub fn describe(self: *const CleanupFailure, buffer: *[144]u8) []const u8 {
        const reason = if (self.err == error.NoSpaceLeft) "Disk full (ENOSPC)" else @errorName(self.err);
        return std.fmt.bufPrint(buffer, "{s} {s} scratch/{s}", .{ reason, @tagName(self.operation), self.name.slice() }) catch reason;
    }
};

fn cleanupResult(errno: std.posix.E) !void {
    return switch (errno) {
        .SUCCESS => {},
        .NOSPC => error.NoSpaceLeft,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .BUSY, .TXTBSY => error.FileBusy,
        .IO => error.InputOutput,
        .ISDIR => error.IsDir,
        .ROFS => error.ReadOnlyFileSystem,
        .NOMEM => error.SystemResources,
        .FBIG => error.FileTooBig,
        .INVAL => error.NonResizable,
        else => error.Unexpected,
    };
}

const OwnedFile = struct {
    file: ?std.Io.File,
    readonly: ?std.Io.File = null,
    unlinked: bool = false,
    name: protocol.Bounded(96),
    charged: u64 = 0,
    published: bool = false,
    cleanup_fault: CleanupFault = .none,

    fn close(self: *OwnedFile, io: std.Io) void {
        if (self.readonly) |file| file.close(io);
        self.readonly = null;
        if (self.file) |file| file.close(io);
        self.file = null;
    }

    fn sealed(self: *const OwnedFile, io: std.Io) bool {
        const length = self.file.?.length(io) catch return false;
        return length == self.charged;
    }

    fn injectedCleanupFault(self: *const OwnedFile, scratch: Scratch) bool {
        return self.cleanup_fault == .persistent or
            (self.cleanup_fault == .gated and faultGateActive(scratch.io, scratch.path));
    }

    fn reclaim(self: *OwnedFile, scratch: Scratch, first: *?CleanupFailure) void {
        self.cleanup(scratch) catch |err| {
            if (first.* == null) first.* = .{ .err = err, .operation = if (self.unlinked) .ftruncate else .unlink, .name = self.name };
        };
    }

    fn cleanup(self: *OwnedFile, scratch: Scratch) !void {
        if (self.published) return;
        if (!self.unlinked) self.close(scratch.io);
        if (self.injectedCleanupFault(scratch)) {
            if (self.cleanup_fault == .gated) return cleanupResult(.NOSPC);
            return error.InjectedBashCleanupFailure;
        }
        if (self.unlinked) {
            while (true) {
                const errno = std.posix.errno(std.c.ftruncate(self.file.?.handle, 0));
                if (errno == .INTR) continue;
                try cleanupResult(errno);
                break;
            }
            self.close(scratch.io);
        } else {
            var directory = try std.Io.Dir.cwd().openDir(scratch.io, scratch.path, .{});
            defer directory.close(scratch.io);
            try self.unlink(directory);
        }
        self.settle(scratch, .deleted);
    }

    fn unlink(self: *const OwnedFile, directory: std.Io.Dir) !void {
        var buffer: [97]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{self.name.slice()}, 0) catch unreachable;
        while (true) {
            const errno = std.posix.errno(std.c.unlinkat(directory.handle, name, 0));
            if (errno == .INTR) continue;
            if (errno == .NOENT) return;
            return cleanupResult(errno);
        }
    }

    const Disposition = enum { deleted, adopted };

    fn settle(self: *OwnedFile, scratch: Scratch, disposition: Disposition) void {
        if (disposition == .deleted) scratch.budget.release(self.charged);
        self.charged = 0;
        self.published = true;
    }
};

const CaptureAdoption = struct {
    capture: *OwnedFile,
    scratch: Scratch,
    queue: *output_retention.Queue,

    fn adopt(context: *anyopaque) ?output_retention.Spill {
        const self: *CaptureAdoption = @ptrCast(@alignCast(context));
        if (self.capture.injectedCleanupFault(self.scratch)) return null;
        self.capture.close(self.scratch.io);
        const spill = output_retention.Spill.adopt(self.queue, self.capture.name.slice(), self.capture.charged) orelse return null;
        self.capture.settle(self.scratch, .adopted);
        return spill;
    }
};

pub const Launch = struct {
    directory: []const u8,
    facts: environment.HostFacts,
    runtime_dir: ?[]const u8,
};

pub const Prepared = struct {
    binding: ?attempt.ActionAttemptBinding = null,
    scratch: Scratch,
    allocator: std.mem.Allocator,
    session: protocol.Bounded(protocol.max_session_bytes),
    sender_handle: protocol.Bounded(32) = .{},
    store_selector: []const u8,
    workspace: protocol.Bounded(protocol.max_workspace_bytes),
    bash_path: []const u8,
    timeout_ms: u64,
    faults: Faults,
    command: ?[:0]u8,
    base: ?[]u8 = null,
    stdin_capture: ?OwnedFile = null,
    stdout_capture: ?OwnedFile,
    stderr_capture: ?OwnedFile,

    pub fn copyEnvironment(self: *Prepared, environments: ?*SessionEnvironments) error{OutOfMemory}!void {
        self.base = if (environments) |table| try table.copy(self.session.slice(), self.allocator) else null;
    }

    pub fn cleanup(self: *Prepared) !void {
        self.releaseLaunchInputs();
        if (cleanupOwnedFiles(self.scratch, &.{ &self.stdout_capture, &self.stderr_capture, &self.stdin_capture })) |failure| return failure.err;
    }

    pub fn takeCleanup(self: *Prepared) PreparedCleanup {
        self.releaseLaunchInputs();
        const resources = PreparedCleanup{
            .stdout_capture = self.stdout_capture,
            .stderr_capture = self.stderr_capture,
            .stdin_capture = self.stdin_capture,
        };
        self.stdout_capture = null;
        self.stderr_capture = null;
        self.stdin_capture = null;
        return resources;
    }

    fn releaseLaunchInputs(self: *Prepared) void {
        if (self.command) |command| self.allocator.free(command);
        self.command = null;
        if (self.base) |base| self.allocator.free(base);
        self.base = null;
    }

    pub fn scanPlaces(self: *const Prepared, facts: environment.HostFacts, scan: *bash_paths.Places) void {
        scan.scan(self.command.?, self.workspace.slice(), environment.childHome(self.base, facts));
    }

    pub fn launch(self: *Prepared, facts: environment.HostFacts, runtime_dir: ?[]const u8, refused: *ArgumentSizes, scan: *bash_paths.Places, pad: *const LaunchPad) !Execution {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var plan = try self.planSpawn(arena.allocator(), facts, runtime_dir, scan);
        defer plan.deinit();
        return plan.spawn(refused, pad);
    }

    pub fn planSpawn(self: *Prepared, arena: std.mem.Allocator, facts: environment.HostFacts, runtime_dir: ?[]const u8, scan: *bash_paths.Places) !Spawn {
        var spawn_plan = try self.makePlan(arena, .{ .directory = self.workspace.slice(), .facts = facts, .runtime_dir = runtime_dir }, self.base);
        self.scanPlaces(facts, scan);
        spawn_plan.named = bash_paths.Named.keep(self.allocator, scan) catch return error.BashSpawnFailed;
        return spawn_plan;
    }

    pub fn planShell(self: *Prepared, arena: std.mem.Allocator, settings: Launch) !Spawn {
        return self.makePlan(arena, settings, null);
    }

    fn makePlan(self: *Prepared, arena: std.mem.Allocator, settings: Launch, base: ?environment.Value) !Spawn {
        if (self.faults.spawn) return error.BashSpawnFailed;
        const identity: environment.Identity = .{ .address = self.session.slice(), .store = self.store_selector, .sender_handle = self.sender_handle.slice(), .runtime_dir = settings.runtime_dir };
        var block = environment.childBlock(arena, base, settings.facts, identity) catch return error.BashSpawnFailed;
        if (self.faults.arguments) block = padArguments(arena, block) catch return error.BashSpawnFailed;
        return .{
            .prepared = self,
            .allocator = self.allocator,
            .environment_block = block,
            .path = arena.dupeSentinel(u8, self.bash_path, 0) catch return error.BashSpawnFailed,
            .cwd = arena.dupeSentinel(u8, settings.directory, 0) catch return error.BashSpawnFailed,
            .named = .{},
        };
    }
};

pub const Spawn = struct {
    prepared: *Prepared,
    allocator: std.mem.Allocator,
    environment_block: environment.Block,
    path: [:0]u8,
    cwd: [:0]u8,
    named: ?bash_paths.Named,

    pub fn deinit(plan: *Spawn) void {
        if (plan.named) |*named| named.release(plan.allocator);
    }

    pub fn spawn(plan: *Spawn, refused: *ArgumentSizes, pad: *const LaunchPad) !Execution {
        const self = plan.prepared;
        const path = plan.path;
        const cwd = plan.cwd;
        const environment_block = plan.environment_block;
        const argv = [_:null]?[*:0]const u8{ path, "-c", self.command.?.ptr, "bash" };
        var pid: std.c.pid_t = undefined;
        var stdout_fd: c_int = undefined;
        var stderr_fd: c_int = undefined;
        const started = std.Io.Clock.Timestamp.now(self.scratch.io, .awake);
        switch (rui_bash_spawn(path, &argv, environment_block.ptr, cwd, &pid, &stdout_fd, &stderr_fd, if (self.stdin_capture) |input| input.readonly.?.handle else -1, pad)) {
            0 => {},
            @backingInt(std.posix.E.@"2BIG") => {
                refused.* = .{ .command = self.command.?.len, .environment = blockBytes(environment_block), .variables = environment_block.len };
                return error.BashArgumentsTooLarge;
            },
            else => return error.BashSpawnFailed,
        }
        if (self.stdin_capture) |*input| {
            input.readonly.?.close(self.scratch.io);
            input.readonly = null;
        }
        self.releaseLaunchInputs();
        const stdout_capture = self.stdout_capture.?;
        const stderr_capture = self.stderr_capture.?;
        const stdin_capture = self.stdin_capture;
        self.stdout_capture = null;
        self.stderr_capture = null;
        self.stdin_capture = null;
        const named = plan.named.?;
        plan.named = null;
        const watch = rui_bash_exit_watch(pid);
        return .{
            .lifecycle = .start(started, self.timeout_ms),
            .leader = pid,
            .exit_watch = if (watch >= 0) watch else null,
            .pgid = pid,
            .pipes = .init(.{
                .stdout = .{ .handle = stdout_fd, .flags = .{ .nonblocking = false } },
                .stderr = .{ .handle = stderr_fd, .flags = .{ .nonblocking = false } },
            }),
            .stdout_capture = stdout_capture,
            .stderr_capture = stderr_capture,
            .started = started,
            .timeout_ms = self.timeout_ms,
            .faults = self.faults,
            .stdin_capture = stdin_capture,
            .session = self.session,
            .named = named,
        };
    }
};

pub const PreparedCleanup = struct {
    stdout_capture: ?OwnedFile = null,
    stderr_capture: ?OwnedFile = null,
    stdin_capture: ?OwnedFile = null,

    pub fn cleanup(self: *PreparedCleanup, scratch: Scratch) !void {
        if (self.reclaim(scratch)) |failure| return failure.err;
    }

    pub fn reclaim(self: *PreparedCleanup, scratch: Scratch) ?CleanupFailure {
        return cleanupOwnedFiles(scratch, &.{ &self.stdout_capture, &self.stderr_capture, &self.stdin_capture });
    }

    pub fn isComplete(self: *const PreparedCleanup) bool {
        return self.stdout_capture == null and self.stderr_capture == null and self.stdin_capture == null;
    }
};

pub const PreparationFailure = struct {
    cause: anyerror,
    cleanup: PreparedCleanup,
};

fn cleanupOwnedFiles(
    scratch: Scratch,
    slots: []const *?OwnedFile,
) ?CleanupFailure {
    var first: ?CleanupFailure = null;
    for (slots) |slot| {
        if (slot.*) |*file| {
            file.reclaim(scratch, &first);
            if (file.published) slot.* = null;
        }
    }
    return first;
}

const ObservationSource = union(enum) {
    live,
    none,
    observed: Term,
    failed,
};

pub const Execution = struct {
    lifecycle: BashLifecycle,
    leader: ?std.process.Child.Id,
    exit_watch: ?std.posix.fd_t = null,
    watched: bool = false,
    pgid: std.process.Child.Id,
    pipes: std.enums.EnumArray(BashLifecycle.Stream, ?std.Io.File),
    stdout_capture: OwnedFile,
    stderr_capture: OwnedFile,
    started: std.Io.Clock.Timestamp,
    timeout_ms: u64,
    faults: Faults,
    read_fault_used: bool = false,
    service_fault_used: bool = false,
    reported_cutoff: bool = false,
    stdin_capture: ?OwnedFile = null,
    session: protocol.Bounded(protocol.max_session_bytes) = .{},
    named: bash_paths.Named = .{},

    pub const TerminationAttempt = struct {
        attempted: bool,
        signal_failed: bool,
    };

    pub const TimeoutAction = struct {
        deadline_ns: i96,
        signal_failed: bool,
    };

    pub fn requestStop(self: *Execution, now: std.Io.Clock.Timestamp) TerminationAttempt {
        const outcome = self.lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = now } });
        self.sendSignal(outcome.signal);
        return .{ .attempted = outcome.signal != null, .signal_failed = self.lifecycle.view().signal_failed };
    }

    pub fn requestInfrastructureShutdown(self: *Execution, now: std.Io.Clock.Timestamp) void {
        self.sendSignal(self.lifecycle.apply(.{ .stop = .{ .reason = .infrastructure_shutdown, .at = now } }).signal);
    }

    pub fn applyDueDeadline(self: *Execution, now: std.Io.Clock.Timestamp) ?TimeoutAction {
        const expiry = self.lifecycle.apply(.{ .deadline = now }).expiry orelse return null;
        self.sendSignal(expiry.signal);
        return .{ .deadline_ns = expiry.deadline.raw.nanoseconds, .signal_failed = self.lifecycle.view().signal_failed };
    }

    const CleanupObservation = struct {
        spawn_pgid: std.process.Child.Id,
        reason: BashLifecycle.StopReason,
        phase: std.meta.Tag(BashLifecycle.Process),
        signal_failed: bool,
    };

    pub const LeaderObservation = enum {
        none,
        open_pipes,
        closed_pipes,

        fn from(observed: bool, pipes_closed: bool) LeaderObservation {
            if (!observed) return .none;
            return if (pipes_closed) .closed_pipes else .open_pipes;
        }
    };

    pub const ServiceResult = struct {
        cleanup: ?CleanupObservation,
        made_progress: bool,
        retired: bool,
        leader_observed: LeaderObservation,
        timeout_action: ?TimeoutAction,
        fault: ?anyerror,
    };

    pub fn awaitsEvents(self: *const Execution) bool {
        const seen = self.lifecycle.view();
        if (!self.watched or seen.phase != .running or !std.meta.eql(self.faults, Faults{})) return false;
        for (std.enums.values(BashLifecycle.Stream)) |stream| {
            const state = seen.pipes.get(stream);
            if (state != .closed and state != .reading) return false;
        }
        return true;
    }

    pub fn due(self: *const Execution, now: std.Io.Clock.Timestamp) bool {
        return deadline.reached(now, self.lifecycle.view().deadline.?);
    }

    pub fn service(self: *Execution, scratch: Scratch, window: []u8) ServiceResult {
        return self.serviceWithTime(scratch, window, .{ .live = scratch.io }, .live);
    }

    fn serviceAt(self: *Execution, scratch: Scratch, window: []u8, now: std.Io.Clock.Timestamp, source: ObservationSource) ServiceResult {
        return self.serviceWithTime(scratch, window, .{ .supplied = now }, source);
    }

    fn serviceWithTime(self: *Execution, scratch: Scratch, window: []u8, time: ServiceTime, source: ObservationSource) ServiceResult {
        std.debug.assert(window.len == copy_window_bytes);
        var cleanup: ?CleanupObservation = null;
        var now = time.observe();
        var fault: ?anyerror = null;
        if (self.faults.service and !self.service_fault_used) {
            self.service_fault_used = true;
            fault = error.InjectedBashServiceFailure;
            self.requestInfrastructureShutdown(now);
        }
        var made_progress = false;
        if (self.owedGroupCheck()) |check| {
            var alone: [1]bool = undefined;
            groupsAlone(&.{check}, &alone);
            now = time.observe();
            made_progress = self.answerGroupCheck(alone[0], now) or made_progress;
        }
        const timeout_action = self.applyDueDeadline(now);
        if (timeout_action != null) made_progress = true;
        const leader_observed = self.observeLeader(scratch, now, source) catch |err| observed: {
            fault = fault orelse err;
            self.requestInfrastructureShutdown(now);
            break :observed false;
        };
        made_progress = leader_observed or made_progress;
        made_progress = self.servicePipe(scratch, .stdout, window, time, &now, &fault) or made_progress;
        made_progress = self.servicePipe(scratch, .stderr, window, time, &now, &fault) or made_progress;
        if (self.lifecycle.apply(.{ .grace = now }).signal) |signal| {
            self.sendSignal(signal);
            made_progress = true;
        }
        made_progress = (self.reapLeader(scratch, now) catch |err| reaped: {
            fault = fault orelse err;
            break :reaped false;
        }) or made_progress;
        if (self.lifecycle.view().phase == .checking_group) {
            const check = if (self.lifecycleFaultActive(scratch, .group_probe)) check: {
                fault = fault orelse error.InjectedBashGroupProbeFailure;
                break :check 0;
            } else if (self.lifecycleFaultActive(scratch, .cleanup_watchdog))
                0
            else
                rui_bash_group_absent(self.pgid);
            if (check == 1) {
                _ = self.lifecycle.apply(.group_absent);
                made_progress = true;
            } else if (check < 0) {
                fault = fault orelse error.BashGroupProbeFailed;
            }
        }
        const cut = self.cutCapture(scratch.io, now, &fault, &cleanup);
        made_progress = cut or made_progress;
        if (cut or self.lifecycle.view().phase == .gone) {
            made_progress = self.servicePipe(scratch, .stdout, window, time, &now, &fault) or made_progress;
            made_progress = self.servicePipe(scratch, .stderr, window, time, &now, &fault) or made_progress;
        }
        return .{
            .made_progress = made_progress,
            .retired = self.retired(),
            .leader_observed = LeaderObservation.from(leader_observed, self.lifecycle.view().pipes_closed),
            .timeout_action = timeout_action,
            .cleanup = cleanup,
            .fault = fault,
        };
    }

    pub fn deadlineNs(self: *const Execution) i96 {
        return self.lifecycle.view().deadline.?.raw.nanoseconds;
    }

    pub fn retired(self: *const Execution) bool {
        return self.lifecycle.view().retired;
    }

    pub fn checkRetired(self: *const Execution) !void {
        if (!self.retired()) return error.BashNotRetired;
    }

    pub fn resultCode(self: *Execution, scratch: Scratch) store.ActionResolutionCode {
        if (!self.stdout_capture.sealed(scratch.io)) _ = self.lifecycle.apply(.seal_failure);
        if (!self.stderr_capture.sealed(scratch.io)) _ = self.lifecycle.apply(.seal_failure);
        if (self.faults.seal) _ = self.lifecycle.apply(.seal_failure);
        return switch (self.lifecycle.resolution()) {
            inline else => |resolution| @field(store.ActionResolutionCode, @tagName(resolution)),
        };
    }

    pub fn writeResult(self: *Execution, scratch: Scratch, queue: *output_retention.Queue, result: anytype) !store.ActionResolutionCode {
        const code = self.resultCode(scratch);
        var header_buffer: [4096]u8 = undefined;
        var header = std.Io.Writer.fixed(&header_buffer);
        try self.writeHeader(&header, code);
        try result.frame(header.buffered());
        var captures = [_]CaptureAdoption{
            .{ .capture = &self.stdout_capture, .scratch = scratch, .queue = queue },
            .{ .capture = &self.stderr_capture, .scratch = scratch, .queue = queue },
        };
        try result.files(&.{
            .{ .label = "stdout", .section = "stdout:\n", .file = self.stdout_capture.file.?, .length = try self.stdout_capture.file.?.length(scratch.io), .context = &captures[0], .adopt = CaptureAdoption.adopt },
            .{ .label = "stderr", .section = "stderr:\n", .file = self.stderr_capture.file.?, .length = try self.stderr_capture.file.?.length(scratch.io), .context = &captures[1], .adopt = CaptureAdoption.adopt },
        });
        return code;
    }

    pub fn reclaim(self: *Execution, scratch: Scratch, retention: *output_retention.Queue, allocator: std.mem.Allocator) !void {
        _ = retention;
        if (self.reclaimCaptures(scratch, allocator)) |failure| return failure.err;
    }

    pub fn reclaimCaptures(self: *Execution, scratch: Scratch, allocator: std.mem.Allocator) ?CleanupFailure {
        std.debug.assert(self.retired());
        var first = cleanupOwnedFiles(scratch, &.{&self.stdin_capture});
        self.stdout_capture.reclaim(scratch, &first);
        self.stderr_capture.reclaim(scratch, &first);
        self.named.release(allocator);
        return first;
    }

    fn recordSignal(self: *Execution, result: BashLifecycle.SignalResult) void {
        _ = self.lifecycle.apply(.{ .signal = result });
    }

    fn sendSignal(self: *Execution, signal: ?BashLifecycle.Signal) void {
        switch (signal orelse return) {
            .terminate_group => self.signalGroup(.TERM),
            .kill_group => self.signalGroup(.KILL),
            .kill_group_and_leader => {
                self.signalGroup(.KILL);
                self.signalLeader(.KILL);
            },
        }
    }

    fn signalGroup(self: *Execution, signal_value: std.posix.SIG) void {
        if (self.faults.lifecycle == .signal) return self.recordSignal(.failed);
        switch (@import("os/process.zig").signalGroup(self.pgid, signal_value)) {
            .sent => {},
            .absent => self.recordSignal(.delivered),
            .zombie_group_denied => self.recordSignal(.group_permission_denied),
            .failed => self.recordSignal(.failed),
        }
    }

    fn signalLeader(self: *Execution, signal_value: std.posix.SIG) void {
        if (self.faults.lifecycle == .signal) return self.recordSignal(.failed);
        std.posix.kill(self.leader.?, signal_value) catch |err| self.recordSignal(switch (err) {
            error.ProcessNotFound => .delivered,
            else => .failed,
        });
    }

    fn capture(self: *Execution, stream: BashLifecycle.Stream) *OwnedFile {
        return switch (stream) {
            .stdout => &self.stdout_capture,
            .stderr => &self.stderr_capture,
        };
    }

    fn releaseClosedDescriptor(self: *Execution, io: std.Io, stream: BashLifecycle.Stream) void {
        if (self.lifecycle.view().pipes.get(stream) != .closed) return;
        const slot = self.pipes.getPtr(stream);
        if (slot.*) |file| file.close(io);
        slot.* = null;
    }

    fn servicePipe(
        self: *Execution,
        scratch: Scratch,
        stream: BashLifecycle.Stream,
        window: []u8,
        time: ServiceTime,
        now: *std.Io.Clock.Timestamp,
        fault: *?anyerror,
    ) bool {
        const before = self.lifecycle.view().pipes.get(stream);
        std.debug.assert((before == .closed) == (self.pipes.get(stream) == null));
        if (before == .closed) {
            now.* = time.observe();
            return false;
        }
        const read = self.readPipe(scratch, stream, window) catch |err| failed: {
            fault.* = fault.* orelse err;
            break :failed BashLifecycle.PipeRead{ .failed = .read };
        };
        now.* = time.observe();
        const outcome = self.lifecycle.apply(.{ .pipe = .{ .stream = stream, .read = read, .at = now.* } });
        self.releaseClosedDescriptor(scratch.io, stream);
        self.sendSignal(outcome.signal);
        return read != .empty or !std.meta.eql(before, self.lifecycle.view().pipes.get(stream));
    }

    fn readPipe(self: *Execution, scratch: Scratch, stream: BashLifecycle.Stream, window: []u8) !BashLifecycle.PipeRead {
        const state = self.lifecycle.view().pipes.get(stream);
        const pipe = self.pipes.get(stream).?;
        const destination = self.capture(stream);
        const ask = state.ask(window.len);
        const wanted = ask.wanted;
        var descriptor = [_]std.posix.pollfd{.{
            .fd = pipe.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (ask.poll_first and try std.posix.poll(&descriptor, 0) == 0) return .empty;
        const reserved: usize = if (wanted == 0) 0 else @intCast(scratch.budget.allocateUpTo(wanted));
        if (reserved == 0) {
            var probe: [1]u8 = undefined;
            const count = std.posix.read(pipe.handle, &probe) catch |err| {
                if (err == error.WouldBlock) return .empty;
                return .{ .failed = .read };
            };
            return .probed(count, wanted);
        }
        const count = std.posix.read(pipe.handle, window[0..reserved]) catch |err| {
            scratch.budget.release(reserved);
            if (err == error.WouldBlock) return .empty;
            return .{ .failed = .read };
        };
        if (count < reserved) scratch.budget.release(reserved - count);
        if (count == 0) return .end;
        if (state == .reading and self.faults.capture_read and !self.read_fault_used) {
            self.read_fault_used = true;
            scratch.budget.release(count);
            return .{ .failed = .read };
        }
        destination.charged += count;
        if (state == .reading and self.faults.capture_write) return .{ .failed = .write };
        destination.file.?.writeStreamingAll(scratch.io, window[0..count]) catch {
            return .{ .failed = .write };
        };
        return .{ .bytes = count };
    }

    pub fn defersBackground(self: *const Execution, now: std.Io.Clock.Timestamp) bool {
        if (self.lifecycle.view().phase == .gone) return true;
        if (self.lifecycle.checkingExit(now)) return true;
        if (!self.awaitsEvents()) return false;
        return (self.peekLeader() catch return false) != null;
    }

    fn peekLeader(self: *const Execution) error{BashObserveFailed}!?Term {
        var observation: BashObservation = undefined;
        const result = rui_bash_observe(self.leader.?, &observation);
        if (result < 0) return error.BashObserveFailed;
        return if (result == 0) null else decodeObservation(observation);
    }

    fn observeLeader(self: *Execution, scratch: Scratch, now: std.Io.Clock.Timestamp, source: ObservationSource) !bool {
        if (!self.lifecycle.view().awaits_leader) return false;
        const term: Term = switch (source) {
            .none => return false,
            .observed => |term| term,
            .failed => return error.BashObserveFailed,
            .live => live: {
                if (self.lifecycleFaultActive(scratch, .observe) and
                    deadline.reached(now, deadline.after(self.started, fault_observation_delay_ms)))
                {
                    return error.InjectedBashObserveFailure;
                }
                break :live try self.peekLeader() orelse return false;
            },
        };
        self.sendSignal(self.lifecycle.apply(.{ .leader = .{ .term = term, .at = now, .check_group = source == .live } }).signal);
        return true;
    }

    pub fn owedGroupCheck(self: *const Execution) ?GroupCheck {
        if (self.lifecycle.view().group_check != .owed) return null;
        return .{ .pgid = self.pgid, .leader = self.leader.? };
    }

    pub fn askedGroupCheck(self: *Execution) void {
        _ = self.lifecycle.apply(.group_check_asked);
    }

    pub fn awaitedGroupCheck(self: *const Execution) ?GroupCheck {
        if (self.lifecycle.view().group_check != .asked) return null;
        return .{ .pgid = self.pgid, .leader = self.leader.? };
    }

    pub fn answerGroupCheck(self: *Execution, alone: bool, now: std.Io.Clock.Timestamp) bool {
        const signal = self.lifecycle.apply(.{ .group_checked = .{ .alone = alone, .at = now } }).signal;
        self.sendSignal(signal);
        return signal != null;
    }

    fn reapLeader(self: *Execution, scratch: Scratch, now: std.Io.Clock.Timestamp) !bool {
        if (!self.lifecycle.view().reapable) return false;
        if (self.lifecycleFaultActive(scratch, .reap)) return error.InjectedBashReapFailure;
        var observation: BashObservation = undefined;
        const result = if (self.lifecycleFaultActive(scratch, .reap_watchdog))
            0
        else
            rui_bash_reap(self.leader.?, &observation);
        if (result == 0) {
            if (self.lifecycle.apply(.{ .reap = .{ .term = null, .at = now } }).cleanup_unconfirmed) {
                return error.BashCleanupUnconfirmed;
            }
            return false;
        }
        if (result < 0) return error.BashWaitFailed;
        self.leader = null;
        if (self.exit_watch) |watch| _ = std.c.close(watch);
        self.exit_watch = null;
        const outcome = self.lifecycle.apply(.{ .reap = .{ .term = decodeObservation(observation), .at = now } });
        if (outcome.status_changed) return error.BashStatusChanged;
        return true;
    }

    fn lifecycleFaultActive(self: *const Execution, scratch: Scratch, expected: LifecycleFault) bool {
        if (self.faults.lifecycle != expected) return false;
        if (!self.faults.fault_gated) return true;
        return faultGateActive(scratch.io, scratch.path);
    }

    fn cutCapture(self: *Execution, io: std.Io, now: std.Io.Clock.Timestamp, fault: *?anyerror, cleanup: *?CleanupObservation) bool {
        const cutoff = self.lifecycle.cutoff(now) orelse return false;
        const seen = self.lifecycle.view();
        if (cutoff.reports_cleanup and !self.reported_cutoff) {
            cleanup.* = .{ .spawn_pgid = self.pgid, .reason = seen.stop_reason, .phase = seen.phase, .signal_failed = seen.signal_failed };
            self.reported_cutoff = true;
        }
        var snapshots = cutoff.snapshot.iterator();
        while (snapshots.next()) |stream| self.beginTail(io, stream);
        if (cutoff.unconfirmed) fault.* = fault.* orelse error.BashCleanupUnconfirmed;
        return cutoff.snapshot.count() != 0;
    }

    fn beginTail(self: *Execution, io: std.Io, stream: BashLifecycle.Stream) void {
        const pipe = self.pipes.get(stream).?;
        var queued: u64 = 0;
        const observed = self.faults.lifecycle != .tail_snapshot and
            rui_bash_pipe_queued_bytes(pipe.handle, &queued) >= 0;
        _ = self.lifecycle.apply(.{ .begin_tail = .{ .stream = stream, .queued = if (observed) queued else null } });
        self.releaseClosedDescriptor(io, stream);
    }
    pub fn writeHeader(self: *const Execution, writer: *std.Io.Writer, code: store.ActionResolutionCode) !void {
        try writer.print("Bash {s}. ", .{@tagName(code)});
        const seen = self.lifecycle.view();
        switch (seen.gone.?) {
            .exited => |exit_code| try writer.print("Exit code: {d}.\n", .{exit_code}),
            .signal => |signal_value| try writer.print("Signal: {d}.\n", .{signal_value}),
            .unknown => |status| try writer.print("Unknown process status: {d}.\n", .{status}),
        }
        if (code == .timed_out) {
            try writer.print(
                "Execution timed out after a {d} ms total budget from process start; output does not reset it. " ++
                    "No background handle is available. Partial effects may remain: inspect state before retrying. " ++
                    "For safe repeatable work, narrow the command or choose a longer timeout_ms. " ++
                    "A timed-out search does not establish absence.\n",
                .{self.timeout_ms},
            );
        }
        if (seen.capture_failure != .none) {
            try writer.print("Capture failure: {s}; output may be incomplete.\n", .{@tagName(seen.capture_failure)});
        } else if (seen.capture_incomplete) {
            try writer.writeAll("Capture may be incomplete because writers outlived process-group termination.\n");
        }
        if (seen.signal_failure) try writer.writeAll("Process-group signaling reported a failure.\n");
    }
};

const TestOutcome = struct {
    code: store.ActionResolutionCode,
    content: [excerpt_bytes + 4096]u8 = undefined,
    content_len: usize = 0,

    fn text(self: *const TestOutcome) []const u8 {
        return self.content[0..self.content_len];
    }
};

fn testOutcome(execution: *Execution, scratch: Scratch, queue: *output_retention.Queue, out: *TestOutcome, comptime Results: type) !void {
    var no_entries: [0]output_retention.Entry = .{};
    var unavailable = output_retention.Queue.initialize(scratch.io, scratch.path, queue.budget, &no_entries);
    const results: Results = .{ .io = scratch.io, .allocator = std.testing.allocator, .retention = &unavailable };
    const result = try results.create(1, .{ .excerpt_bytes = excerpt_bytes, .retain = true });
    defer result.destroy();
    out.code = try execution.writeResult(scratch, &unavailable, result);
    const finished = result.finish();
    if (finished != .value or finished.value != .text) return error.UnexpectedTestResult;
    const text = finished.value.text;
    @memcpy(out.content[0..text.len], text);
    out.content_len = text.len;
}

pub const Preparation = struct {
    binding: ?attempt.ActionAttemptBinding = null,
    scratch: Scratch,
    allocator: std.mem.Allocator,
    session: protocol.Bounded(protocol.max_session_bytes),
    sender_handle: protocol.Bounded(32) = .{},
    store_selector: []const u8,
    workspace: protocol.Bounded(protocol.max_workspace_bytes),
    bash_path: []const u8,
    timeout_ms: u64,
    action_id: u64,
    faults: Faults,
    source: ContentSource,
    parser: tools.BashParser = .{},
    cleanup: PreparedCleanup = .{},
    command: std.ArrayList(u8) = .empty,

    pub fn start(
        self: *Preparation,
        scratch: Scratch,
        allocator: std.mem.Allocator,
        arguments: store.ContentLocation,
        head: []const u8,
        input: *const store.ActionExecutionInput,
        store_selector: []const u8,
        bash_path: []const u8,
        action_id: u64,
        faults: Faults,
    ) ?PreparationFailure {
        self.* = .{
            .scratch = scratch,
            .allocator = allocator,
            .binding = input.binding,
            .session = input.session,
            .sender_handle = input.sender_handle,
            .store_selector = store_selector,
            .workspace = input.runner.bash.workspace,
            .bash_path = bash_path,
            .timeout_ms = input.timeout_ms,
            .action_id = action_id,
            .faults = faults,
            .source = .{ .length = input.arguments.length },
        };
        self.source.reader.openStream(arguments);
        self.source.seed(head) catch |err| return self.fail(err);
        if (faults.preparation) return self.fail(error.BashPreparationFailed);
        for ([_]struct { *?OwnedFile, named_scratch.NumericName }{
            .{ &self.cleanup.stdout_capture, .@"bash-stdout" },
            .{ &self.cleanup.stderr_capture, .@"bash-stderr" },
        }) |capture| {
            capture[0].* = createOwnedFile(scratch, capture[1], action_id, attempt.action_attempt_ordinal, cleanupFault(faults)) catch |err| return self.fail(err);
        }
        if (faults.preparation_after_captures) return self.fail(error.BashPreparationFailed);
        return null;
    }

    pub const Progress = union(enum) { pending, prepared, failed: PreparationFailure };

    pub fn windowRequest(self: *Preparation) ?store.LaneUnit.Request {
        const source = &self.source;
        if (source.position == source.length or source.position < source.buffer_start + source.buffer_length) return null;
        return .{ .arguments = .{ .reader = &source.reader, .start = source.position, .into = &source.buffer } };
    }

    pub fn acceptWindow(reader: *store.ContentReader, start_at: u64, length: usize) void {
        const source: *ContentSource = @fieldParentPtr("reader", reader);
        std.debug.assert(start_at == source.position);
        source.buffer_start = start_at;
        source.buffer_length = length;
    }

    pub fn completeHead(head: []const u8, length: u64) []const u8 {
        return if (head.len == length or head.len == @sizeOf(@FieldType(ContentSource, "buffer"))) head else &.{};
    }

    pub fn advance(self: *Preparation, out: *Prepared, window: *[copy_window_bytes]u8) Progress {
        var writer = PreparationWriter{ .owner = self };
        var input = PreparationInputWriter{ .owner = self, .window = window };
        const progress = self.parser.advance(&self.source, &writer, &input, self.source.buffer.len) catch |err| {
            return .{ .failed = self.fail(if (tools.isBashDescriptorError(err)) error.InvalidCanonicalBashDescriptor else err) };
        };
        input.flush() catch |err| return .{ .failed = self.fail(err) };
        switch (progress) {
            .pending => return .pending,
            .invalid => return .{ .failed = self.fail(error.InvalidCanonicalBashDescriptor) },
            .complete => {},
        }
        if (self.parser.result.stdin_present) self.ensureInput() catch |err| return .{ .failed = self.fail(err) };
        const command = self.command.toOwnedSliceSentinel(self.allocator, 0) catch |err| return .{ .failed = self.fail(err) };
        self.source.reader.close();
        const cleanup = self.takeCleanup();
        out.* = .{
            .binding = self.binding,
            .scratch = self.scratch,
            .allocator = self.allocator,
            .session = self.session,
            .sender_handle = self.sender_handle,
            .store_selector = self.store_selector,
            .workspace = self.workspace,
            .bash_path = self.bash_path,
            .timeout_ms = self.timeout_ms,
            .faults = self.faults,
            .command = command,
            .stdin_capture = cleanup.stdin_capture,
            .stdout_capture = cleanup.stdout_capture,
            .stderr_capture = cleanup.stderr_capture,
        };
        return .prepared;
    }

    pub fn cancel(self: *Preparation) PreparedCleanup {
        self.source.reader.close();
        return self.takeCleanup();
    }

    fn fail(self: *Preparation, cause: anyerror) PreparationFailure {
        self.source.reader.close();
        return .{ .cause = cause, .cleanup = self.takeCleanup() };
    }

    fn takeCleanup(self: *Preparation) PreparedCleanup {
        self.command.deinit(self.allocator);
        self.command = .empty;
        const cleanup = self.cleanup;
        self.cleanup = .{};
        return cleanup;
    }

    fn ensureInput(self: *Preparation) !void {
        if (self.cleanup.stdin_capture != null) return;
        self.cleanup.stdin_capture = try createOwnedFile(self.scratch, .@"bash-stdin", self.action_id, attempt.action_attempt_ordinal, cleanupFault(self.faults));
        const input = &self.cleanup.stdin_capture.?;
        const io = self.scratch.io;
        var directory = try std.Io.Dir.cwd().openDir(io, self.scratch.path, .{});
        defer directory.close(io);
        input.readonly = try directory.openFile(io, input.name.slice(), .{});
        try directory.deleteFile(io, input.name.slice());
        input.unlinked = true;
    }
};

const PreparationWriter = struct {
    owner: *Preparation,

    pub fn writeAll(self: *PreparationWriter, bytes: []const u8) !void {
        const command = &self.owner.command;
        if (bytes.len > tools.bash_max_command_bytes - command.items.len) return error.BashCommandTooLong;
        try command.appendSlice(self.owner.allocator, bytes);
    }
};

const PreparationInputWriter = struct {
    window: *[copy_window_bytes]u8,
    owner: *Preparation,
    used: usize = 0,

    pub fn writeAll(self: *PreparationInputWriter, bytes: []const u8) !void {
        try self.owner.ensureInput();
        const length = self.owner.cleanup.stdin_capture.?.charged + self.used;
        if (bytes.len > tools.bash_max_stdin_bytes - length) return error.BashStdinTooLong;
        const window = self.window;
        if (bytes.len > window.len - self.used) try self.flush();
        @memcpy(window[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }

    fn flush(self: *PreparationInputWriter) !void {
        if (self.used == 0) return;
        const input = &self.owner.cleanup.stdin_capture.?;
        if (!self.owner.scratch.budget.allocate(self.used)) return error.ScratchCapacityExhausted;
        const offset = input.charged;
        input.charged += self.used;
        try input.file.?.writePositionalAll(self.owner.scratch.io, self.window[0..self.used], offset);
        self.used = 0;
    }
};

fn cleanupFault(faults: Faults) CleanupFault {
    return if (!faults.cleanup)
        .none
    else if (faults.fault_gated)
        .gated
    else
        .persistent;
}

fn createOwnedFile(
    scratch: Scratch,
    kind: named_scratch.NumericName,
    action_id: u64,
    attempt_ordinal: u64,
    cleanup_fault: CleanupFault,
) !OwnedFile {
    const io = scratch.io;
    var directory = try std.Io.Dir.cwd().openDir(io, scratch.path, .{});
    defer directory.close(io);
    var name: protocol.Bounded(96) = .{};
    var name_buffer: [96]u8 = undefined;
    try name.set(try kind.format(&name_buffer, action_id, attempt_ordinal));
    return .{
        .file = try directory.createFile(io, name.slice(), .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        }),
        .name = name,
        .cleanup_fault = cleanup_fault,
    };
}

fn closePipes(lifecycle: *BashLifecycle, now: std.Io.Clock.Timestamp) void {
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = now } });
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = now } });
}

fn checkingGroupLifecycle(started: std.Io.Clock.Timestamp) BashLifecycle {
    var lifecycle: BashLifecycle = .start(started, 100);
    _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = started, .check_group = true } });
    _ = lifecycle.apply(.{ .group_checked = .{ .alone = true, .at = started } });
    _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = started } });
    return lifecycle;
}

fn goneLifecycle(started: std.Io.Clock.Timestamp) BashLifecycle {
    var lifecycle = checkingGroupLifecycle(started);
    _ = lifecycle.apply(.group_absent);
    return lifecycle;
}

fn reapingLifecycle(started: std.Io.Clock.Timestamp, reason: BashLifecycle.StopReason) BashLifecycle {
    var lifecycle: BashLifecycle = .start(started, 100);
    _ = lifecycle.apply(.{ .stop = .{ .reason = reason, .at = started } });
    _ = lifecycle.apply(.{ .grace = deadline.after(started, BashLifecycle.termination_grace_ms) });
    return lifecycle;
}

fn runningWithDeadline(started: std.Io.Clock.Timestamp, timeout_ms: u64) Execution {
    var lifecycle: BashLifecycle = .start(started, timeout_ms);
    closePipes(&lifecycle, started);
    return .{
        .lifecycle = lifecycle,
        .leader = 1,
        .pgid = 1,
        .pipes = .initFill(null),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = timeout_ms,
        .faults = .{ .lifecycle = .signal },
    };
}

test "only a watched running command with no fault and every pipe reading or closed awaits events, whatever its deadline" {
    const started: std.Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(1_000_000_000), .clock = .awake };
    const ahead = deadline.after(started, 50);
    const reached = deadline.after(started, 100);
    const Phase = enum { running, grace, reaping, checking_group, gone };
    const Pipes = enum { reading, stdout_closed, closed, stdout_tail };
    const Fault = enum { none, service, lifecycle };
    for (std.enums.values(Phase)) |phase| for (std.enums.values(Pipes)) |pipes| for (std.enums.values(Fault)) |fault| for ([_]bool{ false, true }) |due| for ([_]bool{ false, true }) |watched| {
        var lifecycle: BashLifecycle = switch (phase) {
            .running, .grace => .start(started, 100),
            .reaping => reapingLifecycle(started, .stopped),
            .checking_group => checkingGroupLifecycle(started),
            .gone => goneLifecycle(started),
        };
        if (phase == .grace) _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = started } });
        switch (pipes) {
            .reading => {},
            .stdout_closed => _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = started } }),
            .closed => closePipes(&lifecycle, started),
            .stdout_tail => _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 1 } }),
        }
        var execution: Execution = .{
            .lifecycle = lifecycle,
            .leader = 1,
            .exit_watch = 9,
            .watched = watched,
            .pgid = 1,
            .pipes = .initFill(null),
            .stdout_capture = undefined,
            .stderr_capture = undefined,
            .started = started,
            .timeout_ms = 100,
            .faults = switch (fault) {
                .none => .{},
                .service => .{ .service = true },
                .lifecycle => .{ .lifecycle = .signal },
            },
        };
        const awaits = phase == .running and fault == .none and pipes != .stdout_tail and watched;
        try std.testing.expectEqual(awaits, execution.awaitsEvents());
        if (phase == .running) try std.testing.expectEqual(due, execution.due(if (due) reached else ahead));
    };
}

test "a leader's exit watch stays quiet while it runs and turns readable once it exits" {
    const Sleeper = struct {
        extern "c" fn pause() c_int;
    };
    const leader = std.c.fork();
    if (leader < 0) return error.TestForkFailed;
    if (leader == 0) while (true) {
        _ = Sleeper.pause();
    };
    var reaped = false;
    defer if (!reaped) {
        _ = std.c.kill(leader, std.posix.SIG.KILL);
        _ = std.c.waitpid(leader, null, 0);
    };
    const watch = rui_bash_exit_watch(leader);
    try std.testing.expect(watch >= 0);
    defer _ = std.c.close(watch);
    var entry = [_]std.posix.pollfd{.{ .fd = watch, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&entry, 0));
    _ = std.c.kill(leader, std.posix.SIG.KILL);
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&entry, 5000));
    var observation: BashObservation = undefined;
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(leader, &observation));
    reaped = true;
}

test "a ready set reports a watched command only once a pipe or its leader's exit is readable" {
    const Sleeper = struct {
        extern "c" fn pause() c_int;
    };
    var stdout_fds: [2]c_int = undefined;
    var stderr_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&stdout_fds));
    defer for (stdout_fds) |fd| {
        _ = std.c.close(fd);
    };
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&stderr_fds));
    defer for (stderr_fds) |fd| {
        _ = std.c.close(fd);
    };
    const leader = std.c.fork();
    if (leader < 0) return error.TestForkFailed;
    if (leader == 0) while (true) {
        _ = Sleeper.pause();
    };
    var reaped = false;
    defer if (!reaped) {
        _ = std.c.kill(leader, std.posix.SIG.KILL);
        _ = std.c.waitpid(leader, null, 0);
    };
    const exit_watch = rui_bash_exit_watch(leader);
    try std.testing.expect(exit_watch >= 0);
    defer _ = std.c.close(exit_watch);
    const started: std.Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(1_000_000_000), .clock = .awake };
    var execution: Execution = .{
        .lifecycle = .start(started, 100),
        .leader = leader,
        .exit_watch = exit_watch,
        .pgid = leader,
        .pipes = .init(.{
            .stdout = .{ .handle = stdout_fds[0], .flags = .{ .nonblocking = false } },
            .stderr = .{ .handle = stderr_fds[0], .flags = .{ .nonblocking = false } },
        }),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = 100,
        .faults = .{},
    };
    const set: ReadySet = try .open();
    defer set.close();
    set.watch(&execution, 41);
    try std.testing.expect(execution.watched);
    var tokens: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), set.take(&tokens).?.len);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(stderr_fds[1], "x", 1));
    try std.testing.expectEqualSlices(u32, &.{41}, set.take(&tokens).?);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), std.c.read(stderr_fds[0], &byte, 1));
    try std.testing.expectEqual(@as(usize, 0), set.take(&tokens).?.len);
    _ = std.c.kill(leader, std.posix.SIG.KILL);
    var set_entry = [_]std.posix.pollfd{.{ .fd = set.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&set_entry, 5000));
    try std.testing.expectEqualSlices(u32, &.{41}, set.take(&tokens).?);
    var observation: BashObservation = undefined;
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(leader, &observation));
    reaped = true;
}

test "the group probe sees a lone exited leader and any member it left behind" {
    const Probe = struct {
        extern "c" fn pause() c_int;

        leader: c_int,
        observation: BashObservation = undefined,

        fn exited(self: *@This()) !bool {
            const result = rui_bash_observe(self.leader, &self.observation);
            try std.testing.expect(result >= 0);
            return result == 1;
        }

        fn alone(self: *@This()) !bool {
            const result = rui_bash_group_holds_only(self.leader, self.leader);
            try std.testing.expect(result >= 0);
            return result == 1;
        }
    };
    const Shape = enum { lone, member };
    for (std.enums.values(Shape)) |shape| {
        const leader = std.c.fork();
        if (leader < 0) return error.TestForkFailed;
        if (leader == 0) {
            _ = std.c.setpgid(0, 0);
            if (shape == .member and std.c.fork() == 0) while (true) {
                _ = Probe.pause();
            };
            std.c._exit(0);
        }
        _ = std.c.setpgid(leader, leader);
        var reaped = false;
        defer if (!reaped) {
            _ = @import("os/process.zig").signalGroup(leader, .KILL);
            _ = std.c.waitpid(leader, null, 0);
        };
        var probe: Probe = .{ .leader = leader };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(1500)), &probe, Probe.exited);
        if (shape == .member) {
            try std.testing.expectEqual(@as(c_int, 0), rui_bash_group_holds_only(leader, leader));
            _ = @import("os/process.zig").signalGroup(leader, .KILL);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(5000)), &probe, Probe.alone);
        }
        try std.testing.expectEqual(@as(c_int, 1), rui_bash_group_holds_only(leader, leader));
        try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(leader, &probe.observation));
        reaped = true;
    }
}

test "one batch answers each group check as its own probe would" {
    const Probe = struct {
        extern "c" fn pause() c_int;

        leader: c_int,
        observation: BashObservation = undefined,

        fn exited(self: *@This()) !bool {
            const result = rui_bash_observe(self.leader, &self.observation);
            try std.testing.expect(result >= 0);
            return result == 1;
        }

        fn aloneNow(self: *@This()) !bool {
            const check = [_]GroupCheck{.{ .pgid = self.leader, .leader = self.leader }};
            var answer: [1]bool = undefined;
            groupsAlone(&check, &answer);
            return answer[0];
        }
    };
    var probes: [2]Probe = undefined;
    for (&probes, 0..) |*probe, index| {
        const leader = std.c.fork();
        if (leader < 0) return error.TestForkFailed;
        if (leader == 0) {
            _ = std.c.setpgid(0, 0);
            if (index == 1 and std.c.fork() == 0) while (true) {
                _ = Probe.pause();
            };
            std.c._exit(0);
        }
        _ = std.c.setpgid(leader, leader);
        probe.* = .{ .leader = leader };
    }
    defer for (probes) |probe| {
        _ = @import("os/process.zig").signalGroup(probe.leader, .KILL);
        _ = std.c.waitpid(probe.leader, null, 0);
    };
    for (&probes) |*probe| try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(1500)), probe, Probe.exited);

    const checks = [_]GroupCheck{
        .{ .pgid = probes[0].leader, .leader = probes[0].leader },
        .{ .pgid = probes[1].leader, .leader = probes[1].leader },
    };
    var answers: [2]bool = undefined;
    groupsAlone(&checks, &answers);
    try std.testing.expectEqualSlices(bool, &.{ true, false }, &answers);
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_group_holds_only(probes[0].leader, probes[0].leader));
    try std.testing.expectEqual(@as(c_int, 0), rui_bash_group_holds_only(probes[1].leader, probes[1].leader));

    _ = @import("os/process.zig").signalGroup(probes[1].leader, .KILL);
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(5000)), &probes[1], Probe.aloneNow);
    groupsAlone(&checks, &answers);
    try std.testing.expectEqualSlices(bool, &.{ true, true }, &answers);
    var single: [1]bool = undefined;
    groupsAlone(checks[1..], &single);
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_group_holds_only(probes[1].leader, probes[1].leader));
    try std.testing.expect(single[0]);
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(probes[0].leader, &probes[0].observation));
    try std.testing.expectEqual(@as(c_int, 1), rui_bash_reap(probes[1].leader, &probes[1].observation));
}

test "leader exit reports pipe state only on the observing service pass" {
    const Observation = Execution.LeaderObservation;
    for ([_]bool{ false, true }) |closed| try std.testing.expectEqual(Observation.none, Observation.from(false, closed));
    try std.testing.expectEqual(Observation.open_pipes, Observation.from(true, false));
    try std.testing.expectEqual(Observation.closed_pipes, Observation.from(true, true));
}

test "service acts on its service-time observation rather than an earlier one" {
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    const timeout_at = deadline.after(started, 20);
    const before = deadline.after(started, 1);
    var execution = runningWithDeadline(started, 20);
    const scratch: Scratch = .{ .io = std.testing.io, .path = "", .budget = undefined };
    try std.testing.expect(execution.applyDueDeadline(before) == null);
    try std.testing.expect(execution.lifecycle.view().phase == .running);
    const after = deadline.after(started, 21);
    var window: [copy_window_bytes]u8 = undefined;
    const result = execution.serviceAt(scratch, &window, after, .none);
    const timeout = result.timeout_action orelse return error.TestExpectedResult;
    try std.testing.expectEqual(timeout_at.raw.nanoseconds, timeout.deadline_ns);
    try std.testing.expect(timeout.signal_failed);
    try std.testing.expect(result.fault == null);
    try std.testing.expect(result.made_progress);
    try std.testing.expect(!result.retired);
    try std.testing.expect(execution.lifecycle.view().phase == .grace);
    try std.testing.expectEqual(BashLifecycle.StopReason.timed_out, execution.lifecycle.view().stop_reason);
    var stale = runningWithDeadline(started, 20);
    const idle = stale.serviceAt(scratch, &window, before, .none);
    try std.testing.expect(idle.timeout_action == null);
    try std.testing.expect(idle.leader_observed == .none);
    try std.testing.expect(idle.fault == null);
    try std.testing.expect(stale.lifecycle.view().phase == .running);
    var unobservable = runningWithDeadline(started, 20);
    const failed = unobservable.serviceAt(scratch, &window, before, .failed);
    try std.testing.expect(failed.timeout_action == null);
    try std.testing.expect(failed.leader_observed == .none);
    try std.testing.expect(failed.fault.? == error.BashObserveFailed);
    try std.testing.expectEqual(BashLifecycle.StopReason.infrastructure_shutdown, unobservable.lifecycle.view().stop_reason);
    const stop = unobservable.requestStop(deadline.after(before, 50));
    try std.testing.expect(!stop.attempted);
    try std.testing.expectEqual(BashLifecycle.StopReason.infrastructure_shutdown, unobservable.lifecycle.view().stop_reason);
    try std.testing.expect(unobservable.lifecycle.view().phase == .grace);
    var witnessed = runningWithDeadline(started, 20);
    const seen = witnessed.serviceAt(scratch, &window, before, .{ .observed = .{ .exited = 0 } });
    try std.testing.expect(seen.timeout_action == null);
    try std.testing.expect(seen.leader_observed == .closed_pipes);
    try std.testing.expect(seen.fault == null);
    try std.testing.expect(seen.made_progress);
    try std.testing.expect(witnessed.lifecycle.view().phase == .grace);
    try std.testing.expectEqual(BashLifecycle.StopReason.none, witnessed.lifecycle.view().stop_reason);
}

test "a command first serviced long after its cleanup began retires without a fault" {
    const Sleeper = struct {
        extern "c" fn pause() c_int;
    };
    const Child = struct {
        leader: c_int,
        observation: BashObservation = undefined,
        execution: Execution = undefined,
        now: std.Io.Clock.Timestamp = undefined,

        fn exited(self: *@This()) !bool {
            const result = rui_bash_observe(self.leader, &self.observation);
            try std.testing.expect(result >= 0);
            return result == 1;
        }

        fn retired(self: *@This()) !bool {
            var window: [copy_window_bytes]u8 = undefined;
            const scratch: Scratch = .{ .io = std.testing.io, .path = "", .budget = undefined };
            const result = self.execution.serviceAt(scratch, &window, self.now, .live);
            try std.testing.expect(result.fault == null);
            return result.retired;
        }
    };
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    for ([_]enum { exited, ignores_terminate }{ .exited, .ignores_terminate }) |shape| {
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(.TERM, &ignore, &previous);
        const leader = std.c.fork();
        if (leader == 0) {
            _ = std.c.setpgid(0, 0);
            if (shape == .ignores_terminate) while (true) {
                _ = Sleeper.pause();
            };
            std.c._exit(0);
        }
        std.posix.sigaction(.TERM, &previous, null);
        if (leader < 0) return error.TestForkFailed;
        _ = std.c.setpgid(leader, leader);
        var child: Child = .{ .leader = leader };
        child.execution = runningWithDeadline(started, 60_000);
        child.execution.leader = leader;
        child.execution.pgid = leader;
        child.execution.faults = .{};
        defer if (child.execution.leader != null) {
            _ = @import("os/process.zig").signalGroup(leader, .KILL);
            _ = std.c.waitpid(leader, null, 0);
        };
        var window: [copy_window_bytes]u8 = undefined;
        const scratch: Scratch = .{ .io = std.testing.io, .path = "", .budget = undefined };
        switch (shape) {
            .exited => {
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(5000)), &child, Child.exited);
                const seen = child.execution.serviceAt(scratch, &window, started, .live);
                try std.testing.expect(seen.fault == null);
                try std.testing.expect(!seen.retired);
            },
            .ignores_terminate => try std.testing.expect(child.execution.requestStop(started).attempted),
        }
        try std.testing.expect(child.execution.lifecycle.view().phase == .grace);
        child.now = deadline.after(started, 6_000);
        const late = child.execution.serviceAt(scratch, &window, child.now, .live);
        try std.testing.expectEqual(@as(?anyerror, null), late.fault);
        try std.testing.expect(late.made_progress);
        try std.testing.expect(child.execution.lifecycle.view().phase != .grace);
        if (!late.retired) try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromMilliseconds(5000)), &child, Child.retired);
    }
}

test "cleanup deadline cuts off unresolved pipe custody exactly once" {
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    const grace_end = deadline.after(started, BashLifecycle.termination_grace_ms);
    const cleanup_at = deadline.after(grace_end, BashLifecycle.cleanup_observation_ms);
    const before = deadline.after(grace_end, BashLifecycle.cleanup_observation_ms - 1);
    const after = deadline.after(grace_end, BashLifecycle.cleanup_observation_ms + 1);
    const phases = [_]enum { reaping, checking_group }{ .reaping, .checking_group };
    const observations = [_]struct { now: std.Io.Clock.Timestamp, cutoff: bool }{
        .{ .now = before, .cutoff = false },
        .{ .now = cleanup_at, .cutoff = true },
        .{ .now = after, .cutoff = true },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 0 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    var old_sigpipe: std.posix.Sigaction = undefined;
    const ignore_sigpipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ignore_sigpipe, &old_sigpipe);
    defer std.posix.sigaction(.PIPE, &old_sigpipe, null);

    const reason: BashLifecycle.StopReason = .stopped;
    for (phases) |phase| for (observations) |observation| {
        var stdout_fds: [2]std.c.fd_t = undefined;
        var stderr_fds: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&stdout_fds));
        var stdout_read_owned = true;
        errdefer {
            if (stdout_read_owned) _ = std.c.close(stdout_fds[0]);
        }
        defer _ = std.c.close(stdout_fds[1]);
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&stderr_fds));
        var stderr_read_owned = true;
        errdefer {
            if (stderr_read_owned) _ = std.c.close(stderr_fds[0]);
        }
        defer _ = std.c.close(stderr_fds[1]);
        var execution = Execution{
            .lifecycle = .start(started, 100),
            .leader = null,
            .pgid = 1,
            .pipes = .init(.{
                .stdout = .{ .handle = stdout_fds[0], .flags = .{ .nonblocking = false } },
                .stderr = .{ .handle = stderr_fds[0], .flags = .{ .nonblocking = false } },
            }),
            .stdout_capture = undefined,
            .stderr_capture = undefined,
            .started = started,
            .timeout_ms = 100,
            .faults = .{},
        };
        stdout_read_owned = false;
        stderr_read_owned = false;
        defer for (execution.pipes.values) |pipe| if (pipe) |file| file.close(std.testing.io);
        execution.stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", @backingInt(phase), @intFromBool(observation.cutoff), .none);
        defer execution.stdout_capture.cleanup(scratch) catch {};
        execution.stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", @backingInt(phase), @intFromBool(observation.cutoff), .none);
        defer execution.stderr_capture.cleanup(scratch) catch {};
        switch (phase) {
            .reaping => {
                execution.lifecycle = reapingLifecycle(started, reason);
                execution.leader = 1;
                execution.faults.lifecycle = .reap_watchdog;
                execution.recordSignal(.failed);
            },
            .checking_group => {
                execution.lifecycle = reapingLifecycle(started, reason);
                _ = execution.lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = grace_end } });
                execution.faults.lifecycle = .cleanup_watchdog;
            },
        }
        var window: [copy_window_bytes]u8 = undefined;
        const result = execution.serviceAt(scratch, &window, observation.now, .none);
        try std.testing.expectEqual(observation.cutoff, execution.lifecycle.view().pipes_closed);
        try std.testing.expectEqual(observation.cutoff, execution.pipes.get(.stdout) == null and execution.pipes.get(.stderr) == null);
        try std.testing.expect(!result.retired);
        try std.testing.expectError(error.BashNotRetired, execution.checkRetired());
        if (observation.cutoff) {
            const cleanup = result.cleanup.?;
            try std.testing.expectEqual(reason, cleanup.reason);
            try std.testing.expectEqualStrings(@tagName(phase), @tagName(cleanup.phase));
            try std.testing.expectEqual(execution.pgid, cleanup.spawn_pgid);
            try std.testing.expectEqual(phase == .reaping, cleanup.signal_failed);
            try std.testing.expect(result.fault.? == error.BashCleanupUnconfirmed);
            try std.testing.expectEqual(@as(isize, -1), std.c.write(stdout_fds[1], "x", 1));
            try std.testing.expectEqual(std.c.E.PIPE, std.c.errno(-1));
            const repeated = execution.serviceAt(scratch, &window, after, .none);
            try std.testing.expect(repeated.cleanup == null);
            try std.testing.expect(!repeated.made_progress);
            try std.testing.expect(repeated.fault.? == error.BashCleanupUnconfirmed);
        } else {
            try std.testing.expect(result.cleanup == null);
            try std.testing.expect(result.fault == null);
            try std.testing.expectEqual(@as(isize, 1), std.c.write(stdout_fds[1], "x", 1));
        }
    };

    var gone_fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&gone_fds));
    var gone_read_owned = true;
    errdefer {
        if (gone_read_owned) _ = std.c.close(gone_fds[0]);
    }
    defer _ = std.c.close(gone_fds[1]);
    var gone_lifecycle = goneLifecycle(started);
    _ = gone_lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = started } });
    var gone = Execution{
        .lifecycle = gone_lifecycle,
        .leader = null,
        .pgid = 1,
        .pipes = .init(.{ .stdout = .{ .handle = gone_fds[0], .flags = .{ .nonblocking = false } }, .stderr = null }),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = 100,
        .faults = .{},
    };
    gone_read_owned = false;
    defer if (gone.pipes.get(.stdout)) |file| file.close(std.testing.io);
    gone.stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", 1, 1, .none);
    defer gone.stdout_capture.cleanup(scratch) catch {};
    gone.stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", 1, 1, .none);
    defer gone.stderr_capture.cleanup(scratch) catch {};
    var window: [copy_window_bytes]u8 = undefined;
    const gone_result = gone.serviceAt(scratch, &window, before, .none);
    try std.testing.expect(gone_result.fault == null);
    try std.testing.expect(gone_result.retired);
    const gone_repeated = gone.serviceAt(scratch, &window, after, .none);
    try std.testing.expect(!gone_repeated.made_progress);
    try std.testing.expect(gone_repeated.retired);

    _ = gone.lifecycle.apply(.{ .signal = .group_permission_denied });
    var quiet: TestOutcome = undefined;
    quiet.code = gone.resultCode(scratch);
    var quiet_writer = std.Io.Writer.fixed(&quiet.content);
    try gone.writeHeader(&quiet_writer, quiet.code);
    quiet.content_len = quiet_writer.buffered().len;
    try std.testing.expectEqualStrings("Bash succeeded. Exit code: 0.\nCapture may be incomplete because writers outlived process-group termination.\n", quiet.text());
    _ = gone.lifecycle.apply(.{ .signal = .failed });
    var warned: TestOutcome = undefined;
    warned.code = gone.resultCode(scratch);
    var warned_writer = std.Io.Writer.fixed(&warned.content);
    try gone.writeHeader(&warned_writer, warned.code);
    warned.content_len = warned_writer.buffered().len;
    try std.testing.expectEqualStrings("Bash succeeded. Exit code: 0.\nCapture may be incomplete because writers outlived process-group termination.\nProcess-group signaling reported a failure.\n", warned.text());
}

test "cleanup ownership transfers consume their source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_length];
    const baseline: u64 = 41;
    var used: std.atomic.Value(u64) = .init(baseline);
    const budget = ScratchBudget{ .used = &used, .limit = baseline + 5 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    try std.testing.expect(budget.charge(5));
    var prepared = Prepared{
        .scratch = scratch,
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = root,
        .workspace = .{},
        .bash_path = "/bin/bash",
        .timeout_ms = 1,
        .faults = .{},
        .command = try std.testing.allocator.dupeSentinel(u8, "true", 0),
        .stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", 1, 1, .none),
        .stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", 1, 1, .none),
    };
    prepared.stdout_capture.?.charged = 2;
    prepared.stderr_capture.?.charged = 3;

    var cleanup = prepared.takeCleanup();
    try std.testing.expect(prepared.command == null);
    try std.testing.expect(prepared.stdout_capture == null);
    try std.testing.expect(prepared.stderr_capture == null);
    try prepared.cleanup();
    try std.testing.expectEqual(baseline + 5, used.load(.acquire));

    try cleanup.cleanup(scratch);
    try std.testing.expect(cleanup.stdout_capture == null);
    try std.testing.expect(cleanup.stderr_capture == null);
    try std.testing.expectEqual(baseline, used.load(.acquire));
}

test "retained cleanup identifies volume exhaustion only for ENOSPC" {
    try cleanupResult(.SUCCESS);
    try std.testing.expectError(error.NoSpaceLeft, cleanupResult(.NOSPC));
    try std.testing.expectError(error.Unexpected, cleanupResult(.BADF));
    try std.testing.expectError(error.ReadOnlyFileSystem, cleanupResult(.ROFS));
}

test "Bash input reclamation truncates escaped readers before releasing scratch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(41);
    const budget = ScratchBudget{ .used = &used, .limit = 45 };
    const scratch: Scratch = .{ .io = io, .path = root, .budget = budget };
    var input = try createOwnedFile(scratch, .@"bash-stdin", 1, 1, .none);
    defer input.cleanup(scratch) catch {};
    const escaped = try tmp.dir.openFile(io, input.name.slice(), .{});
    defer escaped.close(io);
    try tmp.dir.deleteFile(io, input.name.slice());
    input.unlinked = true;
    try std.testing.expect(budget.allocate(4));
    input.charged = 4;
    try input.file.?.writePositionalAll(io, "data", 0);
    try std.testing.expectEqual(@as(u64, 45), used.load(.acquire));
    try std.testing.expectEqual(@as(u64, 4), try escaped.length(io));
    try input.cleanup(scratch);
    try std.testing.expectEqual(@as(u64, 41), used.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), try escaped.length(io));
    try input.cleanup(scratch);
    try std.testing.expectEqual(@as(u64, 41), used.load(.acquire));
}

test "prepared cleanup reclaims partially and retries through the same owner" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const baseline: u64 = 41;
    var used: std.atomic.Value(u64) = .init(baseline);
    const budget = ScratchBudget{ .used = &used, .limit = baseline + 5 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    try std.testing.expect(budget.charge(5));
    var cleanup: PreparedCleanup = blk: {
        var stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", 1, 1, .persistent);
        errdefer stdout_capture.cleanup(scratch) catch {};
        var stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", 1, 1, .none);
        errdefer stderr_capture.cleanup(scratch) catch {};
        break :blk .{
            .stdout_capture = stdout_capture,
            .stderr_capture = stderr_capture,
        };
    };
    cleanup.stdout_capture.?.charged = 2;
    cleanup.stderr_capture.?.charged = 3;
    var complete = false;
    errdefer if (!complete) {
        if (cleanup.stdout_capture) |*file| file.cleanup_fault = .none;
        cleanup.cleanup(scratch) catch {};
    };
    try std.testing.expectError(error.InjectedBashCleanupFailure, cleanup.cleanup(scratch));
    try std.testing.expect(cleanup.stdout_capture != null);
    try std.testing.expect(cleanup.stdout_capture.?.file == null);
    try std.testing.expect(cleanup.stderr_capture == null);
    try std.testing.expect(!cleanup.isComplete());
    try std.testing.expectEqual(baseline + 2, used.load(.acquire));
    cleanup.stdout_capture.?.cleanup_fault = .none;
    try cleanup.cleanup(scratch);
    complete = true;
    try std.testing.expect(cleanup.isComplete());
    try std.testing.expectEqual(baseline, used.load(.acquire));
}

fn prepareForTest(scratch: Scratch, ordinal: u64, command: []const u8) !Prepared {
    const root = scratch.path;
    var workspace: protocol.Bounded(protocol.max_workspace_bytes) = .{};
    try workspace.set(root);
    var prepared = Prepared{
        .scratch = scratch,
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = root,
        .workspace = workspace,
        .bash_path = "/bin/bash",
        .timeout_ms = 10_000,
        .faults = .{},
        .command = try std.testing.allocator.dupeSentinel(u8, command, 0),
        .stdout_capture = null,
        .stderr_capture = null,
    };
    errdefer prepared.cleanup() catch unreachable;
    prepared.stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", ordinal, 1, .none);
    prepared.stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", ordinal, 1, .none);
    return prepared;
}

fn launchForTest(root: []const u8, budget: ScratchBudget, retention: *output_retention.Queue, ordinal: u64, command: []const u8, out: *TestOutcome, comptime Results: type) !void {
    var pad = LaunchPad.init();
    defer pad.deinit();
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    var prepared = try prepareForTest(scratch, ordinal, command);
    defer prepared.cleanup() catch unreachable;
    var refused: ArgumentSizes = .{};
    var execution = try prepared.launch(default_facts, null, &refused, &test_places, &pad);
    var window: [copy_window_bytes]u8 = undefined;
    const service = .{ .execution = &execution, .scratch = scratch, .window = &window };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(30)), service, bash_service.retired);
    try testOutcome(&execution, scratch, retention, out, Results);
    try execution.reclaim(scratch, retention, std.testing.allocator);
}

fn inheritableDevNull(buffer: []u8) ![]const u8 {
    var pad = LaunchPad.init();
    defer pad.deinit();
    const passed_below: c_int = if (os.tag == .linux) pad.slots[2] else 1024;
    const null_file = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{});
    defer null_file.close(std.testing.io);
    const target = (try null_file.stat(std.testing.io)).inode;
    var writer: std.Io.Writer = .fixed(buffer);
    var fd: c_int = 3;
    while (fd < passed_below) : (fd += 1) {
        const flags = std.c.fcntl(fd, std.c.F.GETFD);
        if (flags < 0 or flags & std.c.FD_CLOEXEC != 0) continue;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        const stat = file.stat(std.testing.io) catch continue;
        if (stat.kind == .character_device and stat.inode == target) try writer.print("leaked-{d}\n", .{fd});
    }
    return writer.buffered();
}

test "MySQL Bash preserves a short runtime alias with an overlong canonical target" {
    const io = std.testing.io;
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const long_name: [platform.max_launch_socket_path_bytes + 1]u8 = @splat('d');
    try tmp.dir.createDir(io, &long_name, .fromMode(0o700));
    try tmp.dir.symLink(io, &long_name, "runtime", .{ .is_directory = true });
    var runtime_buffer: [@import("socket_fixture.zig").max_path_bytes]u8 = undefined;
    const runtime = (try tmp.address("runtime", &runtime_buffer)).path;
    var socket_buffer: [platform.max_launch_socket_path_bytes]u8 = undefined;
    const socket = try std.fmt.bufPrint(&socket_buffer, "{s}/rui.sock", .{runtime});
    const address = try std.Io.net.UnixAddress.init(socket);
    var lease: platform.StoreLease = undefined;
    try lease.acquireMysql(io, runtime, socket);
    defer lease.release();
    try lease.prepareForServing(false);
    const canonical_runtime = std.fs.path.dirname(lease.paths.scratch.slice()).?;
    try std.testing.expect(canonical_runtime.len > platform.max_launch_socket_path_bytes);
    const store_id = "0123456789abcdef0123456789abcdef";
    try std.testing.expectError(error.NoSpaceLeft, platform.mysqlClientPaths(io, store_id, canonical_runtime));
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1 << 20 };
    const scratch: Scratch = .{ .io = io, .path = lease.paths.scratch.slice(), .budget = budget };
    var entries: [8]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(io, scratch.path, budget, &entries);
    defer retention.cleanupAll();
    var workspace: protocol.Bounded(protocol.max_workspace_bytes) = .{};
    try workspace.set(runtime);
    var pad = LaunchPad.init();
    defer pad.deinit();
    for ([_]struct { selector: []const u8, hint: ?[]const u8 }{
        .{ .selector = store_id, .hint = lease.paths.runtimeHint() },
        .{ .selector = runtime, .hint = lease.paths.runtimeHint() },
        .{ .selector = store_id, .hint = null },
    }, 0..) |case, index| {
        var prepared = Prepared{
            .scratch = scratch,
            .allocator = std.testing.allocator,
            .session = .{},
            .store_selector = case.selector,
            .workspace = workspace,
            .bash_path = "/bin/bash",
            .timeout_ms = 10_000,
            .faults = .{},
            .command = try std.testing.allocator.dupeSentinel(u8, "printf '%s' \"$RUI_RUNTIME_DIR\"", 0),
            .stdout_capture = null,
            .stderr_capture = null,
        };
        defer prepared.cleanup() catch @panic("Bash preparation cleanup failed");
        prepared.stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", index + 1, 1, .none);
        prepared.stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", index + 1, 1, .none);
        var refused: ArgumentSizes = .{};
        var execution = try prepared.launch(default_facts, case.hint, &refused, &test_places, &pad);
        var window: [copy_window_bytes]u8 = undefined;
        const service = .{ .execution = &execution, .scratch = scratch, .window = &window };
        try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(30)), service, bash_service.retired);
        defer execution.reclaim(scratch, &retention, std.testing.allocator) catch @panic("Bash execution cleanup failed");
        var output: TestOutcome = undefined;
        try testOutcome(&execution, scratch, &retention, &output, @import("tool_result.zig").Results);
        try std.testing.expectEqual(store.ActionResolutionCode.succeeded, output.code);
        var child_runtime_buffer: [protocol.max_store_bytes]u8 = undefined;
        const length = try execution.stdout_capture.file.?.readPositionalAll(io, &child_runtime_buffer, 0);
        const child_runtime = child_runtime_buffer[0..length];
        try std.testing.expectEqualStrings(case.hint orelse "", child_runtime);
        if (case.hint == null) continue;
        const paths = try platform.mysqlClientPaths(io, store_id, child_runtime);
        try std.testing.expectEqualStrings(lease.paths.socket.slice(), paths.socket.slice());
        const peer = try (try std.Io.net.UnixAddress.init(paths.socket.slice())).connect(io);
        defer peer.close(io);
    }
}

test "launched Bash starts with default signal actions, an empty mask and no /dev/null added by launch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1 << 20 };
    var entries: [8]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();
    var inherited_buffer: [512]u8 = undefined;
    const inherited = try inheritableDevNull(&inherited_buffer);
    var expected_buffer: [600]u8 = undefined;
    const expected_descriptors = try std.fmt.bufPrint(&expected_buffer, "begin\n{s}checked\n", .{inherited});
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous_hangup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &ignore, &previous_hangup);
    defer std.posix.sigaction(.HUP, &previous_hangup, null);
    var previous_pipe: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &ignore, &previous_pipe);
    defer std.posix.sigaction(.PIPE, &previous_pipe, null);
    var previous_terminate: std.posix.Sigaction = undefined;
    std.posix.sigaction(.TERM, &ignore, &previous_terminate);
    defer std.posix.sigaction(.TERM, &previous_terminate, null);
    var blocked = std.posix.sigemptyset();
    std.posix.sigaddset(&blocked, .USR2);
    var previous_mask: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &previous_mask);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &previous_mask, null);
    const succeeded = "Bash succeeded. Exit code: 0.\n";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "kill -HUP $$; echo survived", std.fmt.comptimePrint("Signal: {d}.", .{@backingInt(std.posix.SIG.HUP)}), "" },
        .{ "kill -USR2 $$; echo survived", std.fmt.comptimePrint("Signal: {d}.", .{@backingInt(std.posix.SIG.USR2)}), "" },
        .{ "echo begin; for f in /dev/fd/*; do n=${f##*/}; [ \"$n\" -gt 2 ] && [ \"$f\" -ef /dev/null ] && echo leaked-$n; done | sort -t- -k2,2n; echo checked", succeeded, expected_descriptors },
    }, 1..) |case, ordinal| {
        var result: TestOutcome = undefined;
        try launchForTest(root, budget, &retention, ordinal, case[0], &result, @import("tool_result.zig").Results);
        const text = result.text();
        if (std.mem.indexOf(u8, text, case[1]) == null or std.mem.indexOf(u8, text, case[2]) == null) {
            std.debug.print("expected {s} and {s}; got:\n{s}\n", .{ case[1], case[2], text });
            return error.TestUnexpectedResult;
        }
        if (case[2].len != 0) std.debug.print("inheritable /dev/null before launch, matched exactly by Bash:\n{s}(end)\n", .{inherited});
    }
    if (os.tag != .linux) return;
    var status: TestOutcome = undefined;
    try launchForTest(root, budget, &retention, 4, "exec grep -E '^Sig(Ign|Blk):' /proc/self/status", &status, @import("tool_result.zig").Results);
    const dispositions = "SigBlk:\t0000000000000000\nSigIgn:\t0000000000000000\n";
    if (std.mem.indexOf(u8, status.text(), dispositions) == null) {
        std.debug.print("expected an empty mask and no ignored signal; got:\n{s}\n", .{status.text()});
        return error.TestUnexpectedResult;
    }
}

const PadLaunch = struct {
    path: [*:0]const u8 = "/bin/bash",
    command: [*:0]const u8,
    cwd: [*:0]const u8,
    stdin: c_int = -1,
    pid: std.c.pid_t = undefined,
    stdout: c_int = undefined,
    stderr: c_int = undefined,

    fn start(self: *PadLaunch, pad: *const LaunchPad) c_int {
        const argv = [_:null]?[*:0]const u8{ "bash", "-c", self.command };
        const envp = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
        return rui_bash_spawn(self.path, &argv, &envp, self.cwd, &self.pid, &self.stdout, &self.stderr, self.stdin, pad);
    }

    fn expect(self: *PadLaunch, stdout: []const u8, stderr: []const u8) !void {
        defer _ = std.c.close(self.stdout);
        defer _ = std.c.close(self.stderr);
        errdefer std.posix.kill(self.pid, .KILL) catch {};
        for ([_]struct { c_int, []const u8 }{ .{ self.stdout, stdout }, .{ self.stderr, stderr } }) |stream| {
            var buffer: [protocol.max_store_bytes + 64]u8 = undefined;
            var length: usize = 0;
            while (true) {
                var entry = [_]std.posix.pollfd{.{ .fd = stream[0], .events = std.posix.POLL.IN, .revents = 0 }};
                try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&entry, 30_000));
                const count = try std.posix.read(stream[0], buffer[length..]);
                if (count == 0) break;
                length += count;
            }
            try std.testing.expectEqualStrings(stream[1], buffer[0..length]);
        }
        var status: c_int = undefined;
        try std.testing.expectEqual(self.pid, std.c.waitpid(self.pid, &status, 0));
        try std.testing.expectEqual(@as(c_int, 0), status);
    }
};

test "launches through one pad carry their streams and directory and close both pipes" {
    if (os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, root_buffer[0 .. root_buffer.len - 1])];
    root_buffer[root.len] = 0;
    const cwd = root_buffer[0..root.len :0];
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "given\n" });
    var expected_cwd: [protocol.max_store_bytes + 1]u8 = undefined;
    const printed_cwd = try std.fmt.bufPrint(&expected_cwd, "{s}\n", .{root});
    var pad = LaunchPad.init();
    defer pad.deinit();
    const captured = "cat; echo failed >&2";
    for ([_]struct { path: [*:0]const u8 = "/bin/bash", command: [*:0]const u8, input: bool = false, stdout: []const u8, stderr: []const u8 = "" }{
        .{ .command = captured, .input = true, .stdout = "given\n", .stderr = "failed\n" },
        .{ .command = "[ /proc/self/fd/0 -ef /dev/null ] && echo null; echo x >&0 && echo writable; cat", .stdout = "null\nwritable\n" },
        .{ .command = "pwd -P", .stdout = printed_cwd },
        .{ .path = "bash", .command = "cat input", .stdout = "given\n" },
        .{ .command = captured, .input = true, .stdout = "given\n", .stderr = "failed\n" },
    }) |case| {
        const input = try tmp.dir.openFile(io, "input", .{});
        defer input.close(io);
        var launch = PadLaunch{ .path = case.path, .command = case.command, .cwd = cwd, .stdin = if (case.input) input.handle else -1 };
        try std.testing.expectEqual(@as(c_int, 0), launch.start(&pad));
        try launch.expect(case.stdout, case.stderr);
    }
}

test "a launch through the pad passes on no descriptor opened above it and the Host keeps them all" {
    if (os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pad = LaunchPad.init();
    defer pad.deinit();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, root_buffer[0 .. root_buffer.len - 1]);
    root_buffer[root_length] = 0;
    const marker = try tmp.dir.createFile(io, "marker", .{});
    defer marker.close(io);
    var held: [300]c_int = undefined;
    var opened: usize = 0;
    defer for (held[0..opened]) |fd| {
        _ = std.c.close(fd);
    };
    while (opened < held.len) : (opened += 1) {
        held[opened] = std.c.fcntl(marker.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
        try std.testing.expect(held[opened] > pad.slots[2]);
        if (opened % 2 == 0) try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(held[opened], std.c.F.SETFD, @as(c_int, 0)));
    }
    var launch = PadLaunch{ .command = "for f in /proc/self/fd/*; do [ \"$f\" -ef marker ] && echo seen ${f##*/}; done; echo checked", .cwd = root_buffer[0..root_length :0] };
    try std.testing.expectEqual(@as(c_int, 0), launch.start(&pad));
    try launch.expect("checked\n", "");
    for (held) |fd| try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) >= 0);
}

const FailedLaunch = struct {
    path: [*:0]const u8 = "/bin/bash",
    command: [*:0]const u8 = "true",
    cwd: [*:0]const u8 = "/",
    failure: std.posix.E,

    fn recover(self: FailedLaunch, pad: *const LaunchPad) u8 {
        var failing = PadLaunch{ .path = self.path, .command = self.command, .cwd = self.cwd };
        if (failing.start(pad) != @as(c_int, @backingInt(self.failure))) return 1;
        if (childLeft()) return 2;
        var next = PadLaunch{ .command = "echo next", .cwd = "/" };
        if (next.start(pad) != 0) return 3;
        next.expect("next\n", "") catch return 4;
        return 0;
    }
};

fn childLeft() bool {
    var status: c_int = undefined;
    return std.c.waitpid(-1, &status, std.c.W.NOHANG) != -1 or std.c.errno(-1) != .CHILD;
}

fn exitOfFork(case: anytype, args: anytype) !u8 {
    const helper = std.c.fork();
    if (helper < 0) return error.TestForkFailed;
    if (helper == 0) std.c._exit(@call(.auto, case, args));
    var status: c_int = undefined;
    try std.testing.expectEqual(helper, std.c.waitpid(helper, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status & 0xff);
    return @intCast(status >> 8);
}

test "a launch through the pad that fails leaves no child and a usable pad" {
    if (os.tag != .linux) return error.SkipZigTest;
    var pad = LaunchPad.init();
    defer pad.deinit();
    const long = try std.testing.allocator.allocSentinel(u8, 1 << 20, 0);
    defer std.testing.allocator.free(long);
    @memset(long, ':');
    for ([_]FailedLaunch{
        .{ .command = long.ptr, .failure = .@"2BIG" },
        .{ .cwd = "/rui-no-such-directory", .failure = .NOENT },
        .{ .path = "/rui-no-such-bash", .failure = .NOENT },
        .{ .path = "rui-no-such-bash", .failure = .NOENT },
    }) |case| try std.testing.expectEqual(@as(u8, 0), try exitOfFork(FailedLaunch.recover, .{ case, &pad }));
}

const Refusal = struct {
    const filter_refused = 77;

    const Instruction = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };

    syscall: std.os.linux.SYS,
    flags_offset: u32,
    flag: u32,
    errno: std.posix.E,

    fn install(self: Refusal) bool {
        const linux = std.os.linux;
        const bpf = linux.BPF;
        const load = bpf.LD | bpf.W | bpf.ABS;
        const answer = bpf.RET | bpf.K;
        const filter = [_]Instruction{
            .{ .code = load, .k = @offsetOf(linux.SECCOMP.data, "nr") },
            .{ .code = bpf.JMP | bpf.JEQ | bpf.K, .jf = 3, .k = @intCast(@backingInt(self.syscall)) },
            .{ .code = load, .k = self.flags_offset },
            .{ .code = bpf.JMP | bpf.JSET | bpf.K, .jf = 1, .k = self.flag },
            .{ .code = answer, .k = linux.SECCOMP.RET.ERRNO | @as(u32, @backingInt(self.errno)) },
            .{ .code = answer, .k = linux.SECCOMP.RET.ALLOW },
        };
        const program: extern struct { len: u16, filter: [*]const Instruction } = .{ .len = filter.len, .filter = &filter };
        if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) return false;
        return linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program)) == .SUCCESS;
    }

    fn launchUnder(self: Refusal, pad: *const LaunchPad, expected: c_int) u8 {
        if (!self.install()) return filter_refused;
        var launch = PadLaunch{ .command = "cat; echo out; echo failed >&2", .cwd = "/" };
        if (launch.start(pad) != expected) return 1;
        if (expected == 0) launch.expect("out\n", "failed\n") catch return 2;
        if (childLeft()) return 3;
        return 0;
    }
};

test "a launch through the pad with clone or close_range refused spawns instead or returns the refusal" {
    if (os.tag != .linux) return error.SkipZigTest;
    var pad = LaunchPad.init();
    defer pad.deinit();
    try std.testing.expect(pad.child_stack != null);
    const clone: Refusal = .{ .syscall = .clone, .flags_offset = @offsetOf(std.os.linux.SECCOMP.data, "arg0"), .flag = std.os.linux.CLONE.FILES, .errno = undefined };
    const close_range: Refusal = .{ .syscall = .close_range, .flags_offset = @offsetOf(std.os.linux.SECCOMP.data, "arg2"), .flag = 2, .errno = undefined };
    for ([_]struct { refusal: Refusal, errno: std.posix.E, returned: bool = false }{
        .{ .refusal = close_range, .errno = .NOSYS },
        .{ .refusal = close_range, .errno = .PERM },
        .{ .refusal = close_range, .errno = .NOMEM, .returned = true },
        .{ .refusal = clone, .errno = .NOSYS },
        .{ .refusal = clone, .errno = .PERM },
        .{ .refusal = clone, .errno = .NOMEM, .returned = true },
    }) |case| {
        var refusal = case.refusal;
        refusal.errno = case.errno;
        const exit = try exitOfFork(Refusal.launchUnder, .{ refusal, &pad, @as(c_int, if (case.returned) @backingInt(case.errno) else 0) });
        if (exit == Refusal.filter_refused) return error.SkipZigTest;
        std.testing.expectEqual(@as(u8, 0), exit) catch |err| {
            std.debug.print("{s} refused with {s}\n", .{ @tagName(refusal.syscall), @tagName(case.errno) });
            return err;
        };
    }
}

test "launched Bash leads its own session, so no terminal can reach its prompts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1 << 20 };
    var entries: [8]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();
    var result: TestOutcome = undefined;
    try launchForTest(root, budget, &retention, 1, "python3 -c 'import os; print(\"own-session\" if os.getsid(0) == os.getppid() else \"shared\")'; exec 3</dev/tty || echo no-terminal", &result, @import("tool_result.zig").Results);
    const text = result.text();
    if (std.mem.indexOf(u8, text, "own-session\nno-terminal\n") == null) {
        std.debug.print("expected own-session and no-terminal; got:\n{s}\n", .{text});
        return error.TestUnexpectedResult;
    }
}

test "an argument list the OS refuses reports the command and environment sizes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = .{ .used = &used, .limit = 1 << 20 } };
    var workspace: protocol.Bounded(protocol.max_workspace_bytes) = .{};
    try workspace.set(root);
    var prepared = Prepared{
        .scratch = scratch,
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = "/s",
        .workspace = workspace,
        .bash_path = "/bin/bash",
        .timeout_ms = 10_000,
        .faults = .{ .arguments = true },
        .command = try std.testing.allocator.dupeSentinel(u8, "true", 0),
        .stdout_capture = null,
        .stderr_capture = null,
    };
    defer prepared.cleanup() catch {};
    try prepared.session.set("k7m2qx");
    prepared.stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", 1, 1, .none);
    prepared.stderr_capture = try createOwnedFile(scratch, .@"bash-stderr", 1, 1, .none);
    var refused: ArgumentSizes = .{};
    var pad = LaunchPad.init();
    defer pad.deinit();
    try std.testing.expectError(error.BashArgumentsTooLarge, prepared.launch(default_facts, null, &refused, &test_places, &pad));
    const environment_bytes = "PATH=".len + system_path.fixed.len + 1 + "RUI_ADDRESS=k7m2qx".len + 1 + "RUI_STORE=/s".len + 1 + "RUI_FAULT_PADDING=".len + fault_padding_bytes + 1;
    try std.testing.expectEqual(ArgumentSizes{ .command = 4, .environment = environment_bytes, .variables = 4 }, refused);
    var message: [arguments_message_bytes]u8 = undefined;
    const expected = try std.fmt.allocPrint(std.testing.allocator, "Bash was not started: the system refused its arguments as too large. The command is 4 bytes; the environment is {d} bytes in 4 variables. Put long content in stdin or a file, or send from a shell with a smaller environment.", .{environment_bytes});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, argumentsTooLargeMessage(&message, refused));
    const widest: ArgumentSizes = .{ .command = std.math.maxInt(usize), .environment = std.math.maxInt(usize), .variables = std.math.maxInt(usize) };
    try std.testing.expect(argumentsTooLargeMessage(&message, widest).len <= arguments_message_bytes);
}

test "copyEnvironment stages the Session's overlay for launch and stages nothing without one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = .{ .used = &used, .limit = 1 << 20 } };
    var environments: SessionEnvironments = undefined;
    try environments.init(std.testing.io, std.testing.allocator);
    defer environments.deinit();
    var offer: SessionEnvironments.Offer = try .init(std.testing.allocator, "PATH=/client/bin\x00HOME=/client\x00".len);
    defer offer.deinit(std.testing.allocator);
    @memcpy(offer.room(), "PATH=/client/bin\x00HOME=/client\x00");
    environments.offer("n3w5es", .{ .origin = .person, .admission = 1 }, &offer);
    const facts: environment.HostFacts = .{ .executable_dir = "/opt/rui/bin", .system_path = "/usr/bin:/bin", .home = "/home/host" };
    const identity: environment.Identity = .{ .address = "k7m2qx", .store = "/store", .sender_handle = "" };
    var prepared = Prepared{
        .scratch = scratch,
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = "/store",
        .workspace = .{},
        .bash_path = "/bin/bash",
        .timeout_ms = 1,
        .faults = .{},
        .command = null,
        .stdout_capture = null,
        .stderr_capture = null,
    };
    defer prepared.cleanup() catch {};
    try prepared.session.set("k7m2qx");
    try prepared.copyEnvironment(null);
    try std.testing.expectEqual(null, prepared.base);
    try prepared.copyEnvironment(&environments);
    try std.testing.expectEqual(null, prepared.base);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const block = try environment.childBlock(arena.allocator(), prepared.base, facts, identity);
    try std.testing.expectEqualStrings("PATH=/opt/rui/bin:/usr/bin:/bin", std.mem.span(block[0].?));
    try std.testing.expectEqualStrings("HOME=/home/host", std.mem.span(block[1].?));
    try prepared.session.set("n3w5es");
    try prepared.copyEnvironment(&environments);
    try std.testing.expectEqualStrings("PATH=/client/bin\x00HOME=/client\x00", prepared.base.?);
}

test "an owned file closes its descriptor before reporting removal failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 2 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    try std.testing.expect(budget.charge(2));
    var file = try createOwnedFile(scratch, .@"bash-stdout", 1, 1, .persistent);
    file.charged = 2;
    try std.testing.expectError(error.InjectedBashCleanupFailure, file.cleanup(scratch));
    try std.testing.expect(file.file == null);
    try std.testing.expect(!file.published);
    try std.testing.expectEqual(@as(u64, 2), used.load(.acquire));
    file.cleanup_fault = .none;
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer directory.close(std.testing.io);
    try directory.deleteFile(std.testing.io, file.name.slice());
    try file.cleanup(scratch);
    try std.testing.expect(file.published);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "a capture is sealed exactly when its file holds the bytes charged to it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 64 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    const Case = struct { written: []const u8, charged: u64, sealed: bool };
    for ([_]Case{
        .{ .written = "", .charged = 0, .sealed = true },
        .{ .written = "abc", .charged = 3, .sealed = true },
        .{ .written = "ab", .charged = 3, .sealed = false },
        .{ .written = "abcd", .charged = 3, .sealed = false },
    }, 1..) |case, ordinal| {
        var file = try createOwnedFile(scratch, .@"bash-stdout", ordinal, 1, .none);
        defer file.cleanup(scratch) catch {};
        try file.file.?.writeStreamingAll(std.testing.io, case.written);
        file.charged = case.charged;
        try std.testing.expect(budget.charge(case.charged));
        try std.testing.expectEqual(case.sealed, file.sealed(std.testing.io));
    }
}

fn chargedStdoutCapture(scratch: Scratch, ordinal: u64, bytes: []const u8) !OwnedFile {
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try (std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } }).writeStreamingAll(std.testing.io, bytes);
    var execution = Execution{
        .lifecycle = .start(started, 100),
        .leader = null,
        .pgid = 1,
        .pipes = .init(.{
            .stdout = .{ .handle = fds[0], .flags = .{ .nonblocking = false } },
            .stderr = null,
        }),
        .stdout_capture = try createOwnedFile(scratch, .@"bash-stdout", ordinal, 1, .none),
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = 100,
        .faults = .{},
    };
    var window: [16]u8 = undefined;
    switch (try execution.readPipe(scratch, .stdout, &window)) {
        .bytes => |count| try std.testing.expectEqual(@as(u64, bytes.len), count),
        else => return error.TestPipeReadUnexpected,
    }
    return execution.stdout_capture;
}

test "a capture's charge follows its file: cleanup releases it, adoption moves it to the spill, a refused adoption keeps it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 64 };
    const scratch: Scratch = .{ .io = std.testing.io, .path = root, .budget = budget };
    var entries: [4]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();

    var unadopted = try chargedStdoutCapture(scratch, 1, "hello");
    try std.testing.expectEqual(@as(u64, 5), used.load(.acquire));
    try std.testing.expect(unadopted.sealed(std.testing.io));
    try unadopted.cleanup(scratch);
    try std.testing.expect(unadopted.published);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try unadopted.cleanup(scratch);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));

    var adopted = try chargedStdoutCapture(scratch, 2, "adopt");
    var adoption: CaptureAdoption = .{ .capture = &adopted, .scratch = scratch, .queue = &retention };
    var spill = CaptureAdoption.adopt(&adoption) orelse return error.TestAdoptionRefused;
    try std.testing.expect(adopted.published);
    try std.testing.expectEqual(@as(u64, 5), used.load(.acquire));
    spill.release();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));

    var refused = try chargedStdoutCapture(scratch, 3, "refuse");
    refused.cleanup_fault = .persistent;
    var refusal: CaptureAdoption = .{ .capture = &refused, .scratch = scratch, .queue = &retention };
    try std.testing.expect(CaptureAdoption.adopt(&refusal) == null);
    try std.testing.expect(!refused.published);
    try std.testing.expectEqual(@as(u64, "refuse".len), used.load(.acquire));
    try std.testing.expectError(error.InjectedBashCleanupFailure, refused.cleanup(scratch));
    try std.testing.expect(!refused.published);
    refused.cleanup_fault = .none;
    try refused.cleanup(scratch);
    try std.testing.expect(refused.published);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "retired execution is independent of outstanding capture reclamation" {
    const started = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var gone_lifecycle = goneLifecycle(started);
    closePipes(&gone_lifecycle, started);
    var execution = Execution{
        .lifecycle = gone_lifecycle,
        .leader = null,
        .pgid = 1,
        .pipes = .initFill(null),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = 100,
        .faults = .{},
    };
    try std.testing.expect(execution.retired());
    try execution.checkRetired();
    var checking = checkingGroupLifecycle(started);
    closePipes(&checking, started);
    execution.lifecycle = checking;
    try std.testing.expect(!execution.retired());
    try std.testing.expectError(error.BashNotRetired, execution.checkRetired());
    var running: BashLifecycle = .start(started, 0);
    closePipes(&running, started);
    execution.lifecycle = running;
    try std.testing.expect(!execution.retired());
    try std.testing.expectError(error.BashNotRetired, execution.checkRetired());
}

pub const ContentSource = struct {
    reader: store.ContentReader = undefined,
    length: u64,
    position: u64 = 0,
    buffer_start: u64 = 0,
    buffer_length: usize = 0,
    buffer: [4096]u8 = undefined,

    pub fn peek(self: *ContentSource) !?u8 {
        if (self.position == self.length) return null;
        if (self.position < self.buffer_start or self.position >= self.buffer_start + self.buffer_length) {
            self.buffer_start = self.position;
            const wanted: usize = @intCast(@min(self.length - self.position, self.buffer.len));
            self.buffer_length = try self.reader.read(self.position, self.buffer[0..wanted]);
            if (self.buffer_length != wanted) return error.ShortCanonicalRead;
        }
        return self.buffer[@intCast(self.position - self.buffer_start)];
    }

    pub fn seed(self: *ContentSource, head: []const u8) error{CorruptStore}!void {
        const count: usize = @intCast(@min(head.len, self.length));
        try self.reader.absorbKnown(head[0..count]);
        @memcpy(self.buffer[0..count], head[0..count]);
        self.buffer_start = 0;
        self.buffer_length = count;
    }

    pub fn take(self: *ContentSource) !u8 {
        const byte = try self.peek() orelse return error.InvalidDescriptorJson;
        self.position += 1;
        return byte;
    }

    pub fn space(self: *ContentSource) !void {
        while (try self.peek()) |byte| switch (byte) {
            ' ', '\t', '\r', '\n' => _ = try self.take(),
            else => return,
        };
    }

    pub fn expect(self: *ContentSource, byte: u8) !void {
        try self.space();
        if (try self.take() != byte) return error.InvalidDescriptorJson;
    }
};

test "Bash excerpts preserve heads tails UTF-8 boundaries and newline cuts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1 << 20 };
    var entries: [16]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();
    const head = @as([9999]u8, @splat('a'));
    const tail = @as([10000]u8, @splat('a'));
    const replacements = @as([4998]u8, @bitCast(@as([1666][3]u8, @splat("�".*))));
    for ([_]struct { []const u8, []const u8 }{
        .{ "true", "Bash succeeded. Exit code: 0.\n" },
        .{ "printf out", "Bash succeeded. Exit code: 0.\nstdout:\nout" },
        .{ "printf err >&2; exit 3", "Bash failed. Exit code: 3.\nstderr:\nerr" },
        .{ "printf o; printf e >&2", "Bash succeeded. Exit code: 0.\nstdout:\no\nstderr:\ne" },
        .{ "printf z; head -c 20001 /dev/zero | tr '\\0' a", "Bash succeeded. Exit code: 0.\nstdout:\nz" ++ head ++ "\n[2 bytes left out]\n" ++ tail ++ "\nFull output was not retained.\n" },
        .{ "head -c 20000 /dev/zero | tr '\\0' a", "Bash succeeded. Exit code: 0.\nstdout:\n" ++ @as([20000]u8, @splat('a')) },
        .{ "printf HEAD; head -c 49992 /dev/zero | tr '\\0' a; printf TAIL", "Bash succeeded. Exit code: 0.\nstdout:\nHEAD" ++ @as([9996]u8, @splat('a')) ++ "\n[30000 bytes left out]\n" ++ @as([9996]u8, @splat('a')) ++ "TAIL\nFull output was not retained.\n" },
        .{ "printf HEAD >&2; head -c 49992 /dev/zero | tr '\\0' a >&2; printf TAIL >&2", "Bash succeeded. Exit code: 0.\nstderr:\nHEAD" ++ @as([9996]u8, @splat('a')) ++ "\n[30000 bytes left out]\n" ++ @as([9996]u8, @splat('a')) ++ "TAIL\nFull output was not retained.\n" },
        .{ "printf OUT; head -c 19993 /dev/zero | tr '\\0' a; printf LAST; printf ERR >&2; head -c 19993 /dev/zero | tr '\\0' b >&2; printf DONE >&2", "Bash succeeded. Exit code: 0.\nstdout:\nOUT" ++ @as([4997]u8, @splat('a')) ++ "\n[10000 bytes left out]\n" ++ @as([4996]u8, @splat('a')) ++ "LAST\nstderr:\nERR" ++ @as([4997]u8, @splat('b')) ++ "\n[10000 bytes left out]\n" ++ @as([4996]u8, @splat('b')) ++ "DONE\nFull output was not retained.\n" },
        .{ "head -c 9999 /dev/zero | tr '\\0' a; printf '€'; head -c 10000 /dev/zero | tr '\\0' b; printf '€'; head -c 9999 /dev/zero | tr '\\0' c", "Bash succeeded. Exit code: 0.\nstdout:\n" ++ @as([9999]u8, @splat('a')) ++ "\n[10006 bytes left out]\n" ++ @as([9999]u8, @splat('c')) ++ "\nFull output was not retained.\n" },
        .{ "head -c 9900 /dev/zero | tr '\\0' a; printf '\\n'; head -c 30199 /dev/zero | tr '\\0' b; printf '\\n'; head -c 9899 /dev/zero | tr '\\0' c", "Bash succeeded. Exit code: 0.\nstdout:\n" ++ @as([9900]u8, @splat('a')) ++ "\n[30200 bytes left out]\n" ++ @as([9899]u8, @splat('c')) ++ "\nFull output was not retained.\n" },
        .{ "head -c 50000 /dev/zero | tr '\\0' a; head -c 4000 /dev/zero | tr '\\0' '\\377' >&2", "Bash succeeded. Exit code: 0.\nstdout:\n" ++ @as([5000]u8, @splat('a')) ++ "\n[40000 bytes left out]\n" ++ @as([5000]u8, @splat('a')) ++ "\nstderr:\n" ++ replacements ++ "\n[668 bytes left out]\n" ++ replacements ++ "\nFull output was not retained.\n" },
    }, 100..) |case, ordinal| {
        var result: TestOutcome = undefined;
        try launchForTest(root, budget, &retention, ordinal, case[0], &result, @import("tool_result.zig").Results);
        try std.testing.expectEqualStrings(case[1], result.text());
    }
}

test "Bash descriptor decoding preserves authorized command bytes" {
    const Source = struct {
        bytes: []const u8,
        position: usize = 0,

        pub fn peek(self: *@This()) !?u8 {
            return if (self.position == self.bytes.len) null else self.bytes[self.position];
        }
        pub fn take(self: *@This()) !u8 {
            const byte = try self.peek() orelse return error.InvalidDescriptorJson;
            self.position += 1;
            return byte;
        }
        pub fn space(self: *@This()) !void {
            while (try self.peek()) |byte| switch (byte) {
                ' ', '\t', '\r', '\n' => self.position += 1,
                else => return,
            };
        }
        pub fn expect(self: *@This(), byte: u8) !void {
            try self.space();
            if (try self.take() != byte) return error.InvalidDescriptorJson;
        }
    };
    var source = Source{ .bytes = "{\"cmd\":\"false && \\u0074ouch marker\",\"description\":\"Check conditional marker creation\",\"timeout_ms\":null}" };
    var output_buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output_buffer);
    try std.testing.expect(try tools.writeBashCommand(&source, &writer));
    try std.testing.expectEqualStrings("false && touch marker", writer.buffered());

    var override = Source{ .bytes = "{\"timeout_ms\":17,\"description\":\"Print confirmation\",\"cmd\":\"echo ok\"}" };
    const inspected = (try tools.inspectBashArguments(&override)).?;
    try std.testing.expectEqual(@as(?u64, 17), inspected.timeout_ms);
    var defaulted = Source{ .bytes = "{\"description\":\"Print output\",\"cmd\":\"echo\"}" };
    try std.testing.expectEqual(@as(?u64, null), (try tools.inspectBashArguments(&defaulted)).?.timeout_ms);
    inline for (.{
        "{\"description\":\"Print output\",\"cmd\":\"echo\\u0000bad\",\"timeout_ms\":null}",
        "{\"description\":\"Print output\",\"cmd\":\"echo\",\"timeout_ms\":0}",
        "{\"description\":\"Print output\",\"cmd\":\"echo\",\"timeout_ms\":9223372036854775808}",
        "{\"description\":\"Print output\",\"cmd\":\"echo\",\"timeout_ms\":1.5}",
        "{\"description\":\"Print output\",\"cmd\":\"echo\",}",
    }) |invalid| {
        var invalid_source = Source{ .bytes = invalid };
        try std.testing.expect(!try tools.validBashArguments(&invalid_source));
    }
}

test "Host facts carry this executable's directory, the system PATH and an absolute HOME" {
    const executable = try @import("self_executable.zig").path(std.testing.io);
    const facts = try readHostFacts(std.testing.io, std.testing.allocator, "/home/peer");
    defer freeHostFacts(std.testing.allocator, facts);
    try std.testing.expectEqualStrings(std.fs.path.dirname(executable).?, facts.executable_dir.?);
    const scratch = try std.testing.allocator.create(system_path.Buffer);
    defer std.testing.allocator.destroy(scratch);
    var system: [system_path.max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(try system_path.read(std.testing.io, scratch, &system), facts.system_path);
    try std.testing.expectEqualStrings("/home/peer", facts.home.?);
    const relative = try readHostFacts(std.testing.io, std.testing.allocator, "relative");
    defer freeHostFacts(std.testing.allocator, relative);
    try std.testing.expectEqual(null, relative.home);
}

test "yielded Bash preparation leaves checkpoints free while retaining its descriptor, and kept leading bytes join the content's digest check" {
    const Store = store.Store;
    const testingStore = store.testing.testingSqliteStore;
    const configureTestSession = store.testing.configureTestSession;
    const testingPublicProjection = store.testingPublicProjection;
    const ActionExecutionInput = store.ActionExecutionInput;
    const c = store.testingSqlite.c;
    const bash = @import("bash.zig");
    const Head = enum { none, kept, altered };
    for ([_]usize{ 0, 1024 * 1024 }) |padding_length| for (std.enums.values(Head)) |head_shape| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var database: Store = undefined;
        try testingStore(&database, &tmp, std.testing.io);
        defer database.close() catch unreachable;
        const command = "printf " ++ @as([16384]u8, @splat('x'));
        const padding = try std.testing.allocator.alloc(u8, padding_length);
        defer std.testing.allocator.free(padding);
        @memset(padding, ' ');
        const descriptor = try std.testing.allocator.print("{{\"cmd\":\"{s}\",{s}\"timeout_ms\":null,\"description\":\"Print marker\"}}", .{ command, padding });
        defer std.testing.allocator.free(descriptor);
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, descriptor, .{});
        defer std.testing.allocator.free(encoded);
        const request = try testingPublicProjection(&database, &tmp, &.{.{
            .encoded = encoded[1 .. encoded.len - 1],
            .decoded = descriptor,
        }});
        const location = try database.openActivityContent(&request);
        var input: ActionExecutionInput = .{
            .binding = .{ .session = "abcdef".*, .action_id = 11, .parent_operation_id = 1, .turn_id = 1 },
            .session = request.session,
            .sender_handle = .{},
            .runner = .{ .bash = .{ .workspace = .{}, .arguments = .{ .content_id = @intCast(location.content_id), .reference = location.reference } } },
            .arguments = .{ .length = descriptor.len, .digest = undefined },
            .timeout_ms = 1000,
        };
        try input.runner.bash.workspace.set(database.selector.slice());
        var used: std.atomic.Value(u64) = .init(0);
        const scratch: bash.Scratch = .{ .io = std.testing.io, .path = database.selector.slice(), .budget = .{ .used = &used, .limit = 4096 } };
        var window: [copy_window_bytes]u8 = undefined;
        var preparation: bash.Preparation = undefined;
        var head: [2048]u8 = descriptor[0..2048].*;
        head[100] ^= 1;
        if (head_shape != .altered) head[100] ^= 1;
        const kept: []const u8 = if (head_shape == .none) &.{} else &head;
        if (preparation.start(scratch, std.testing.allocator, location, kept, &input, database.selector.slice(), "/bin/bash", 11, .{})) |initial| {
            var failure = initial;
            try failure.cleanup.cleanup(scratch);
            return failure.cause;
        }
        var owned = true;
        defer if (owned) {
            var cleanup = preparation.cancel();
            cleanup.cleanup(scratch) catch unreachable;
        };
        var prepared: bash.Prepared = undefined;
        try std.testing.expect(preparation.advance(&prepared, &window) == .pending);
        _ = try configureTestSession(&database, "bash-checkpoint");
        try std.testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_wal_checkpoint_v2(database.sqliteDatabase(), null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null));
        while (true) {
            var progress = preparation.advance(&prepared, &window);
            switch (progress) {
                .pending => {},
                .prepared => {
                    owned = false;
                    defer prepared.cleanup() catch unreachable;
                    try std.testing.expect(head_shape != .altered);
                    try std.testing.expectEqual(input.binding, prepared.binding.?);
                    try std.testing.expectEqualStrings(command, prepared.command.?);
                    break;
                },
                .failed => |*failure| {
                    owned = false;
                    try failure.cleanup.cleanup(scratch);
                    if (head_shape != .altered) return failure.cause;
                    try std.testing.expectEqual(error.CorruptStore, failure.cause);
                    break;
                },
            }
        }
        try std.testing.expectEqual(@as(u64, 0), used.load(.monotonic));
    };
}

test "Bash capture reclaims MCP output from the same scratch budget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const length = comptime @import("tool_record.zig").Runner.mcp.resultProfile(true).excerpt_bytes + 1;
    const budget: ScratchBudget = .{ .used = &used, .limit = length };
    var entries: [4]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();
    const text: [length]u8 = @splat('x');
    var spill = output_retention.Spill.open(&retention, "mcp-output-1-1.tmp") orelse return error.TestUnexpectedResult;
    spill.write(&text);
    try std.testing.expect(spill.alive());
    spill.close();
    spill.keep();
    try std.testing.expectEqual(@as(u64, length), used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), retention.occupied());
    var result: TestOutcome = undefined;
    try launchForTest(root, retention.sharedBudget(), &retention, 2, "printf bash", &result, @import("tool_result.zig").Results);
    try std.testing.expectEqual(store.ActionResolutionCode.succeeded, result.code);
    try std.testing.expectEqualStrings("Bash succeeded. Exit code: 0.\nstdout:\nbash", result.text());
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "mcp-output-1-1.tmp", .{}));
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), retention.occupied());
}

const ShellFixture = struct {
    owner: shell_context.Owner = .{ .io = std.testing.io, .allocator = std.testing.allocator, .facts = default_facts },
    memory: std.heap.ArenaAllocator = .init(std.testing.allocator),
    used: std.atomic.Value(u64) = .init(0),
    tmp: std.testing.TmpDir,
    next: u64 = 1,
    pad: LaunchPad,
    root: []const u8 = undefined,

    fn init(self: *ShellFixture) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .pad = LaunchPad.init() };
        errdefer self.deinit();
        self.root = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", self.memory.allocator());
        for ([_][]const u8{ ".git", "alpha/inner", "beta", "next" }) |name| try self.tmp.dir.createDirPath(std.testing.io, name);
    }

    fn deinit(self: *ShellFixture) void {
        self.owner.deinit();
        self.memory.deinit();
        self.pad.deinit();
        self.tmp.cleanup();
    }

    fn scratch(self: *ShellFixture) Scratch {
        return .{ .io = std.testing.io, .path = self.root, .budget = .{ .used = &self.used, .limit = 1 << 20 } };
    }

    fn path(self: *ShellFixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.memory.allocator(), &.{ self.root, name });
    }

    fn accept(self: *ShellFixture, operation: shell_context.Operation) !shell_context.Ticket {
        defer self.next += 1;
        return self.owner.accept(.{ .session = "k7m2qx".*, .turn_id = 1, .parent_operation_id = 2, .action_id = self.next }, operation);
    }

    fn open(self: *ShellFixture, name: []const u8) !shell_context.Setup {
        return self.owner.setup(try self.accept(.{ .open = try self.path(name) }), self.memory.allocator());
    }

    fn start(self: *ShellFixture, ticket: shell_context.Ticket, command: []const u8, execution: *Execution) !void {
        var prepared = try prepareForTest(self.scratch(), ticket.binding.action_id, command);
        defer prepared.cleanup() catch unreachable;
        prepared.binding = ticket.binding;
        try prepared.session.set(&ticket.binding.session);
        prepared.base = try std.testing.allocator.dupe(u8, "PATH=/client/bin\x00SENDER_ONLY=private-value\x00");
        var refused: ArgumentSizes = .{};
        try self.owner.run(ticket, &prepared, execution, &refused, &self.pad);
    }

    fn finish(self: *ShellFixture, ticket: ?shell_context.Ticket, execution: *Execution) !TestOutcome {
        var entries: [0]output_retention.Entry = .{};
        var retention = output_retention.Queue.initialize(std.testing.io, self.root, self.scratch().budget, &entries);
        defer retention.cleanupAll();
        var window: [copy_window_bytes]u8 = undefined;
        const service = .{ .execution = execution, .scratch = self.scratch(), .window = &window };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(30)), service, bash_service.retired);
        if (ticket) |active| try self.owner.retire(active);
        defer execution.reclaim(self.scratch(), &retention, std.testing.allocator) catch unreachable;
        try std.testing.expectEqual(@as(c_int, -1), std.c.kill(execution.pgid, @fromBackingInt(@intCast(0))));
        try std.testing.expectEqual(std.posix.E.SRCH, std.posix.errno(-1));
        var result: TestOutcome = undefined;
        try testOutcome(execution, self.scratch(), &retention, &result, @import("tool_result.zig").Results);
        return result;
    }

    fn run(self: *ShellFixture, id: shell_context.Id, command: []const u8, expected: []const u8) !void {
        const ticket = try self.accept(.{ .run = id });
        try std.testing.expect(try self.owner.ready(ticket));
        var execution: Execution = undefined;
        try self.start(ticket, command, &execution);
        const out = try self.finish(ticket, &execution);
        try std.testing.expectEqual(store.ActionResolutionCode.succeeded, out.code);
        const text = try std.mem.concat(self.memory.allocator(), u8, &.{ "Bash succeeded. Exit code: 0.\nstdout:\n", expected });
        try std.testing.expectEqualStrings(text, out.text());
    }
};

test "explicit shell starts twenty short commands without idle children" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const shells = [_]shell_context.Setup{ try fixture.open("alpha"), try fixture.open("beta") };
    for (0..20) |i| {
        const shell = shells[i % 2];
        try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
    }
    for (shells) |shell| try fixture.owner.close(try fixture.accept(.{ .close = shell.id }));
}

const ShellPipe = struct {
    dir: std.Io.Dir,
    writer: std.Io.File = undefined,

    fn connect(self: *ShellPipe) !bool {
        const fd = std.posix.openat(self.dir.handle, "alpha/hold", .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch |err| switch (err) {
            error.NoDevice => return false,
            else => return err,
        };
        self.writer = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        return true;
    }

    fn hold(fixture: *ShellFixture, ticket: shell_context.Ticket, execution: *Execution) !std.Io.File {
        try fixture.start(ticket, "read -r value < hold; printf '%s' \"$PWD\"", execution);
        var pipe: ShellPipe = .{ .dir = fixture.tmp.dir };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), &pipe, connect);
        return pipe.writer;
    }
};

test "explicit shell FIFO keeps another ID runnable across exit and owner restart" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    var a = try fixture.open("alpha");
    var b = try fixture.open("beta");
    for (0..3) |round| {
        switch (round) {
            0 => {},
            1 => {
                const reset = try fixture.accept(.{ .configure = .{ .id = a.id, .directory = try fixture.path("alpha") } });
                a = try fixture.owner.setup(reset, arena);
                const exit = try fixture.accept(.{ .run = a.id });
                var exiting: Execution = undefined;
                try fixture.start(exit, "exit 7", &exiting);
                try std.testing.expectEqual(store.ActionResolutionCode.failed, (try fixture.finish(exit, &exiting)).code);
            },
            else => {
                const outstanding = try fixture.accept(.{ .run = a.id });
                fixture.owner.deinit();
                fixture.owner = .{ .io = io, .allocator = std.testing.allocator, .facts = default_facts };
                const old = a.id;
                a = try fixture.open("alpha");
                b = try fixture.open("beta");
                try std.testing.expectError(error.ShellLost, fixture.accept(.{ .run = old }));
                var lost: Execution = undefined;
                try std.testing.expectError(error.ShellLost, fixture.start(outstanding, "touch stale", &lost));
                try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "alpha/stale", .{}));
            },
        }
        const held = try fixture.accept(.{ .run = a.id });
        var first: Execution = undefined;
        const change = change: {
            const pipe = try ShellPipe.hold(&fixture, held, &first);
            defer pipe.close(io);
            const change = try fixture.accept(.{ .configure = .{ .id = a.id, .directory = try fixture.path("next") } });
            try std.testing.expect(!try fixture.owner.ready(change));
            try std.testing.expectError(error.ShellQueued, fixture.owner.setup(change, arena));
            try fixture.run(b.id, "printf '%s' \"$PWD\"", b.directory);
            try std.testing.expectError(error.BashNotRetired, fixture.owner.retire(held));
            break :change change;
        };
        const done = try fixture.finish(held, &first);
        try std.testing.expectEqual(store.ActionResolutionCode.succeeded, done.code);
        try std.testing.expect(std.mem.endsWith(u8, done.text(), a.directory));
        try std.testing.expect(try fixture.owner.ready(change));
        const configured = try fixture.owner.setup(change, arena);
        try std.testing.expectEqualStrings(try fixture.path("next"), configured.directory);
        try fixture.run(a.id, "printf '%s' \"$PWD\"", configured.directory);
    }
}

test "explicit shell cancellation removes queued work and active Stop bypasses the queue" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    for ([_]store.ActionResolutionCode{ .cancelled, .timed_out }) |code| {
        const shell = try fixture.open("alpha");
        const held = try fixture.accept(.{ .run = shell.id });
        var first: Execution = undefined;
        const pipe = try ShellPipe.hold(&fixture, held, &first);
        defer pipe.close(io);
        const cancelled = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = try fixture.path("next") } });
        const follow = try fixture.accept(.{ .run = shell.id });
        const skipped = try fixture.accept(.{ .run = shell.id });
        const close = try fixture.accept(.{ .close = shell.id });
        try std.testing.expect((try fixture.owner.stop(skipped)) == .cancelled);
        var stale: Execution = undefined;
        try std.testing.expectError(error.UnknownTicket, fixture.start(skipped, "exit 1", &stale));
        try std.testing.expectError(error.ShellClosing, fixture.accept(.{ .run = shell.id }));
        try std.testing.expect((try fixture.owner.stop(cancelled)) == .cancelled);
        try std.testing.expectError(error.UnknownTicket, fixture.owner.setup(cancelled, arena));
        if (code == .cancelled) {
            try std.testing.expect((try fixture.owner.stop(held)).running.attempted);
        } else {
            try std.testing.expect(first.applyDueDeadline(deadline.after(first.started, first.timeout_ms)) != null);
        }
        try std.testing.expectError(error.ShellQueued, fixture.owner.close(close));
        const done = try fixture.finish(held, &first);
        try std.testing.expectEqual(code, done.code);
        try std.testing.expect(std.mem.indexOf(u8, done.text(), "private-value") == null);
        try std.testing.expectError(error.ShellQueued, fixture.owner.close(close));
        var next: Execution = undefined;
        try fixture.start(follow, "printf '%s' \"$PWD\"", &next);
        const after = try fixture.finish(follow, &next);
        try std.testing.expect(std.mem.endsWith(u8, after.text(), shell.directory));
        try fixture.owner.close(close);
        try std.testing.expectError(error.ShellLost, fixture.accept(.{ .run = shell.id }));
    }
}

test "explicit shell gets bounded guidance only at setup and ignores command state and the sender" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    try dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "root-guidance" });
    try dir.writeFile(io, .{ .sub_path = "alpha/AGENTS.md", .data = "alpha-guidance" });
    try dir.writeFile(io, .{ .sub_path = "alpha/inner/AGENTS.md", .data = "inner-guidance" });
    const shell = try fixture.open("alpha");
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "root-guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "alpha-guidance") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.guidance, "inner-guidance") == null);
    const run = try fixture.accept(.{ .run = shell.id });
    var execution: Execution = undefined;
    try fixture.start(run, "cd inner && export LOCAL=set && printf '%s' \"${PWD##*/}\"", &execution);
    try std.testing.expectEqual(0, execution.named.bytes.len);
    const done = try fixture.finish(run, &execution);
    try std.testing.expectEqualStrings("Bash succeeded. Exit code: 0.\nstdout:\ninner", done.text());
    try fixture.run(shell.id, "printf '%s' \"${PWD##*/} ${LOCAL-none} ${SENDER_ONLY-none} $PATH\"", "alpha none none " ++ system_path.fixed);
    try dir.writeFile(io, .{ .sub_path = "alpha/AGENTS.md", .data = "new-guidance" });
    const repeat = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = shell.directory } });
    const refreshed = try fixture.owner.setup(repeat, arena);
    try std.testing.expect(std.mem.indexOf(u8, refreshed.guidance, "new-guidance") != null);
    const large = try arena.alloc(u8, @import("agents_md.zig").max_file_bytes + 1);
    @memset(large, 'x');
    try dir.writeFile(io, .{ .sub_path = "next/AGENTS.md", .data = large });
    const oversized = try fixture.open("next");
    try std.testing.expect(oversized.guidance.len <= shell_context.guidance_bytes);
    try std.testing.expect(std.mem.indexOf(u8, oversized.guidance, "byte limit") != null);
    try std.testing.expect(std.mem.indexOf(u8, oversized.guidance, "xxxxxxxx") == null);
}

test "explicit shell rejects foreign and stale tickets and leaves its directory intact on failure" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.memory.allocator();
    try std.testing.expectError(error.InvalidDirectory, fixture.accept(.{ .open = "relative" }));
    try std.testing.expectError(error.InvalidDirectory, fixture.accept(.{ .open = "/\x00" }));
    const shell = try fixture.open("alpha");
    const change = try fixture.accept(.{ .configure = .{ .id = shell.id, .directory = try fixture.path("missing") } });
    var wrong = change;
    wrong.binding.session = "n3w5es".*;
    try std.testing.expectError(error.ShellLost, fixture.owner.accept(wrong.binding, .{ .run = shell.id }));
    try std.testing.expectError(error.ShellLost, fixture.owner.stop(wrong));
    wrong = change;
    wrong.binding.parent_operation_id += 1;
    try std.testing.expectError(error.UnknownTicket, fixture.owner.setup(wrong, arena));
    try std.testing.expectError(error.AlreadyAccepted, fixture.owner.accept(change.binding, .{ .run = shell.id }));
    try std.testing.expectError(error.FileNotFound, fixture.owner.setup(change, arena));
    try std.testing.expectError(error.UnknownTicket, fixture.owner.setup(change, arena));
    const run = try fixture.accept(.{ .run = shell.id });
    var other = try prepareForTest(fixture.scratch(), run.binding.action_id + 100, "exit 1");
    defer other.cleanup() catch unreachable;
    try other.session.set(&run.binding.session);
    var execution: Execution = undefined;
    var refused: ArgumentSizes = .{};
    try std.testing.expectError(error.WrongAction, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    other.binding = run.binding;
    other.binding.?.turn_id += 1;
    try std.testing.expectError(error.WrongAction, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    other.binding = run.binding;
    other.faults.spawn = true;
    try std.testing.expectError(error.BashSpawnFailed, fixture.owner.run(run, &other, &execution, &refused, &fixture.pad));
    try fixture.run(shell.id, "printf '%s' \"$PWD\"", shell.directory);
}

test "explicit shell capacity is returned on cancellation, failed open and close" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.memory.allocator();
    const a = try fixture.open("alpha");
    var queue: [shell_context.max_pending]shell_context.Ticket = undefined;
    for (&queue) |*ticket| ticket.* = try fixture.accept(.{ .run = a.id });
    try std.testing.expectError(error.ShellQueueFull, fixture.accept(.{ .close = a.id }));
    try std.testing.expect((try fixture.owner.stop(queue[0])) == .cancelled);
    const close = try fixture.accept(.{ .close = a.id });
    try std.testing.expectError(error.UnknownTicket, fixture.owner.stop(queue[0]));
    for (queue[1..]) |ticket| try std.testing.expect((try fixture.owner.stop(ticket)) == .cancelled);
    var openings: [shell_context.max_contexts - 1]shell_context.Ticket = undefined;
    for (&openings) |*ticket| ticket.* = try fixture.accept(.{ .open = try fixture.path("missing") });
    try std.testing.expectError(error.ShellLimit, fixture.open("beta"));
    try std.testing.expectError(error.FileNotFound, fixture.owner.setup(openings[0], arena));
    _ = try fixture.open("beta");
    try fixture.owner.close(close);
    _ = try fixture.open("next");
    try std.testing.expect((try fixture.owner.stop(openings[1])) == .cancelled);
    try std.testing.expectError(error.ShellLost, fixture.owner.setup(openings[1], arena));
    _ = try fixture.open("alpha");
}

test "explicit shell teardown stops the active child and invalidates its queued successor" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(fixture.tmp.dir.handle, "alpha/hold", 0o600));
    const shell = try fixture.open("alpha");
    const held = try fixture.accept(.{ .run = shell.id });
    var execution: Execution = undefined;
    const pipe = try ShellPipe.hold(&fixture, held, &execution);
    defer pipe.close(io);
    const pending = try fixture.accept(.{ .run = shell.id });
    fixture.owner.deinit();
    fixture.owner = .{ .io = io, .allocator = std.testing.allocator, .facts = default_facts };
    const done = try fixture.finish(null, &execution);
    try std.testing.expectEqual(store.ActionResolutionCode.infrastructure_shutdown, done.code);
    try std.testing.expectError(error.ShellLost, fixture.owner.ready(pending));
}

test "explicit shell guidance stops at the aggregate byte budget" {
    var fixture: ShellFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const io = std.testing.io;
    const arena = fixture.memory.allocator();
    const body = try arena.alloc(u8, @import("agents_md.zig").max_file_bytes);
    @memset(body, 'x');
    try fixture.tmp.dir.createDirPath(io, "a/b/c/d");
    for ([_][]const u8{ "", "a/", "a/b/", "a/b/c/", "a/b/c/d/" }) |prefix| {
        const name = try std.mem.concat(arena, u8, &.{ prefix, "AGENTS.md" });
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = name, .data = body });
    }
    const shell = try fixture.open("a/b/c/d");
    try std.testing.expect(shell.guidance.len > body.len);
    try std.testing.expect(shell.guidance.len <= shell_context.guidance_bytes);
}
