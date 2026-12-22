const diagnostics = @import("diagnostic.zig");
const std = @import("std");
const server_mcp_settings = @import("server_mcp_settings.zig");
const providers = @import("providers.zig");
const test_poll = @import("test_poll");
const auth_refresh = @import("mcp/auth_refresh.zig");
const auth_machine = @import("mcp/auth_machine.zig");

pub fn AuthenticationClaim(comptime Slot: type) type {
    return struct { slot: *Slot, active: *@FieldType(Slot, "model_authenticating") };
}

pub fn RefreshClaim(comptime Slot: type) type {
    return struct { slot: *Slot, active: *@FieldType(Slot, "model_refreshing") };
}

pub const AuthWorker = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    state: State = .idle,
    credential: providers.Lease = undefined,
    stopping: bool = false,
    mcp: McpLane = .idle,

    const McpLane = union(enum) {
        idle,
        requested: server_mcp_settings.Connections.Refresh,
        running,
        ended: McpEnded,

        const Event = union(enum) { request: server_mcp_settings.Connections.Refresh, start, end: McpEnded, taken };

        fn next(self: McpLane, event: Event) McpLane {
            return switch (event) {
                .request => |refresh| request: {
                    std.debug.assert(self == .idle);
                    break :request .{ .requested = refresh };
                },
                .start => start: {
                    std.debug.assert(self == .requested);
                    break :start .running;
                },
                .end => |ended| end: {
                    std.debug.assert(self == .running);
                    break :end .{ .ended = ended };
                },
                .taken => taken: {
                    std.debug.assert(self == .ended);
                    break :taken .idle;
                },
            };
        }
    };
    const McpEnded = struct { server: *server_mcp_settings.Server, ended: auth_machine.Ended };

    const Job = union(enum) { acquire: providers.Authentication, refresh: providers.Credential.Refresh };
    const Failure = struct { err: anyerror, evidence: diagnostics.Evidence = .{} };
    const Refreshed = struct { changed: bool, evidence: diagnostics.Evidence = .{} };
    const State = union(enum) { idle, requested: Job, ready, in_use, refreshed: Refreshed, failed: Failure };
    pub const Result = union(enum) { ready: *const providers.Lease, refreshed: Refreshed, failed: Failure };

    const ProviderEvent = union(enum) { request: Job, answer: State, taken, finish };

    fn advance(self: *AuthWorker, event: ProviderEvent) void {
        self.state = switch (event) {
            .request => |job| request: {
                std.debug.assert(self.state == .idle);
                break :request .{ .requested = job };
            },
            .answer => |result| answered: {
                std.debug.assert(self.state == .requested);
                break :answered result;
            },
            .taken => if (self.state == .ready) .in_use else .idle,
            .finish => finish: {
                std.debug.assert(self.state == .in_use);
                self.credential.release();
                break :finish .idle;
            },
        };
    }

    pub fn idle(self: *AuthWorker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state == .idle;
    }

    pub fn request(self: *AuthWorker, source: providers.Authentication) void {
        self.requestJob(.{ .acquire = source });
    }

    pub fn requestRefresh(self: *AuthWorker, refresh: providers.Credential.Refresh) void {
        self.requestJob(.{ .refresh = refresh });
    }

    fn requestJob(self: *AuthWorker, job: Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.advance(.{ .request = job });
        self.condition.broadcast(self.io);
    }

    pub fn requestMcp(self: *AuthWorker, refresh: server_mcp_settings.Connections.Refresh) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.mcp = self.mcp.next(.{ .request = refresh });
        self.condition.broadcast(self.io);
    }

    pub fn mcpIdle(self: *AuthWorker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.mcp == .idle;
    }

    pub fn takeMcp(self: *AuthWorker) ?McpEnded {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ended = if (self.mcp == .ended) self.mcp.ended else return null;
        self.mcp = self.mcp.next(.taken);
        return ended;
    }

    pub fn take(self: *AuthWorker) ?Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const result: Result = switch (self.state) {
            .idle, .requested, .in_use => return null,
            .ready => .{ .ready = &self.credential },
            .refreshed => |refreshed| .{ .refreshed = refreshed },
            .failed => |err| .{ .failed = err },
        };
        self.advance(.taken);
        return result;
    }

    pub fn finish(self: *AuthWorker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.advance(.finish);
    }

    pub fn stop(self: *AuthWorker, thread: std.Thread) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.condition.broadcast(self.io);
        self.mutex.unlock(self.io);
        thread.join();
        std.debug.assert(self.state != .in_use);
        if (self.state == .ready) self.credential.release();
    }

    pub fn run(self: *AuthWorker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping and self.state != .requested and self.mcp != .requested)
                self.condition.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            if (self.state != .requested) {
                const refresh = self.mcp.requested;
                self.mcp = self.mcp.next(.start);
                self.mutex.unlock(self.io);
                const now_seconds: i64 = @intCast(@divTrunc(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds, std.time.ns_per_s));
                const ended = auth_refresh.refresh(self.io, refresh.path, refresh.generation, refresh.trust, refresh.proxy, .{}, now_seconds);
                self.mutex.lockUncancelable(self.io);
                self.mcp = self.mcp.next(.{ .end = .{ .server = refresh.server, .ended = ended } });
                self.condition.broadcast(self.io);
                self.mutex.unlock(self.io);
                continue;
            }
            const job = self.state.requested;
            self.mutex.unlock(self.io);
            var evidence: diagnostics.Evidence = .{};
            const answer: State = switch (job) {
                .acquire => |source| if (providers.acquire(source, self.io, &self.credential, &evidence)) |_| .ready else |err| .{ .failed = .{ .err = err, .evidence = evidence } },
                .refresh => |refresh| if (providers.refresh(refresh.source, self.io, refresh.generation, &evidence)) |changed| .{ .refreshed = .{ .changed = changed, .evidence = evidence } } else |err| .{ .failed = .{ .err = err, .evidence = evidence } },
            };
            self.mutex.lockUncancelable(self.io);
            self.advance(.{ .answer = answer });
            self.condition.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }
};

pub const testing = if (@import("builtin").is_test) struct {
    const credentials = @import("codex_credentials.zig");

    pub fn install(io: std.Io, dir: std.Io.Dir, path_buffer: []u8, scratch: *credentials.Scratch) ![]const u8 {
        var private = try dir.createDirPathOpen(io, "private", .{
            .permissions = .fromMode(0o700),
        });
        private.close(io);
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try dir.realPath(io, &root);
        const path = try std.fmt.bufPrint(path_buffer, "{s}/private/auth", .{root[0..root_len]});
        var record = credentials.Record{
            .generation = 0,
            .account_id = .{},
            .id_token = .{},
            .access_token = .{},
            .refresh_token = .{},
            .expires_at = 4_102_444_800,
            .refreshed_at = 1_750_000_000,
        };
        defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
        try record.account_id.set("test-account");
        try record.id_token.set("aaa.bbb.ccc");
        try record.access_token.set("aaa.bbb.ccc");
        try record.refresh_token.set("test-refresh");
        try credentials.install(path, &record, null, scratch);
        return path;
    }

    pub fn requested(worker: *const AuthWorker) AuthWorker.Job {
        return worker.state.requested;
    }

    pub fn stage(worker: *AuthWorker, state: AuthWorker.State) void {
        worker.state = state;
    }

    pub fn lease(worker: *AuthWorker, path: []const u8, scratch: *credentials.Scratch) !void {
        try credentials.leaseInto(path, &worker.credential, scratch);
        worker.state = .ready;
    }

    pub fn release(worker: *AuthWorker) void {
        if (worker.state == .ready or worker.state == .in_use) worker.credential.release();
    }
} else void;

test "authentication worker answers each job with that job's result" {
    const credentials = @import("codex_credentials.zig");
    const codex_auth = @import("codex_auth.zig");
    const io = std.testing.io;
    const fixture_expiry = 4_102_444_800;
    const Clock = struct {
        var near_expiry: std.atomic.Value(bool) = .init(false);

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .real) return std.testing.io.vtable.now(userdata, clock);
            const remaining: i64 = if (near_expiry.load(.acquire)) 1 else 3600;
            return .fromNanoseconds((fixture_expiry - remaining) * std.time.ns_per_s);
        }
    };
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/codex.json", .{root[0..root_len]});
    var record: credentials.Record = .{
        .generation = 0,
        .account_id = .{},
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = fixture_expiry,
        .refreshed_at = 100,
    };
    try record.account_id.set(codex_auth.fixture_account_id);
    try record.id_token.set(codex_auth.fixture_id_token);
    try record.access_token.set(codex_auth.fixture_access_token);
    try record.refresh_token.set("synthetic-refresh");
    var worker = AuthWorker{ .io = .{ .userdata = io.userdata, .vtable = &vtable } };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    try credentials.install(path, &record, null, scratch);
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other_path = try std.fmt.bufPrint(&other_buffer, "{s}/other.json", .{std.fs.path.dirname(path).?});
    try credentials.install(other_path, &record, null, scratch);
    try credentials.install(other_path, &record, null, scratch);
    const source: providers.Authentication = .{ .path = path, .wire = .codex_device, .refresh = .synthetic };
    const other: providers.Authentication = .{ .path = other_path, .wire = .codex_device, .refresh = .synthetic };
    const thread = try std.Thread.spawn(.{}, AuthWorker.run, .{&worker});
    defer worker.stop(thread);
    const answered = struct {
        fn check(target: *AuthWorker) bool {
            target.mutex.lockUncancelable(target.io);
            defer target.mutex.unlock(target.io);
            return target.state != .requested;
        }
    }.check;

    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const unchanged = worker.take().?.ready;
    try std.testing.expect(unchanged == &worker.credential);
    try std.testing.expectEqual(null, unchanged.renewal);
    try std.testing.expectEqualStrings("synthetic-refresh", worker.credential.record.refresh_token.slice());
    try std.testing.expectEqual(@as(u64, 1), worker.credential.record.generation);
    worker.finish();
    worker.request(other);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expectEqual(@as(u64, 2), worker.take().?.ready.record.generation);
    worker.finish();
    worker.requestRefresh(.{ .source = source, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(!worker.take().?.refreshed.changed);
    worker.requestRefresh(.{ .source = other, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(worker.take().?.refreshed.changed);
    worker.requestRefresh(.{ .source = source, .generation = 1 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(worker.take().?.refreshed.changed);
    try std.testing.expect(worker.take() == null);
    worker.requestRefresh(.{ .source = source, .generation = 1 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(!worker.take().?.refreshed.changed);
    Clock.near_expiry.store(true, .release);
    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const renewed = worker.take().?.ready;
    try std.testing.expectEqual(@as(u64, 3), renewed.record.generation);
    try std.testing.expectEqualDeep(diagnostics.Fact{ .cause = .unknown, .effect = .committed }, renewed.renewal.?);
    worker.finish();
    Clock.near_expiry.store(false, .release);
    worker.request(other);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expectEqual(null, worker.take().?.ready.renewal);
    worker.finish();
    try tmp.dir.deleteFile(io, "private/codex.json");
    worker.requestRefresh(.{ .source = source, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const failure = worker.take().?.failed;
    try std.testing.expectEqual(error.FileNotFound, failure.err);
    try std.testing.expectEqualDeep(diagnostics.Fact{ .cause = .{ .credential = .read }, .effect = .excluded }, failure.evidence.renewal.?);
    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const missing = worker.take().?.failed;
    try std.testing.expectEqual(error.FileNotFound, missing.err);
    try std.testing.expectEqualDeep(diagnostics.Evidence{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded }, .capture = .inapplicable }, missing.evidence);
    try std.testing.expect(worker.take() == null);
    try std.testing.expect(worker.idle());
}

test "authentication handoff borrows the sole credential lease and releases it once" {
    const credentials = @import("codex_credentials.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var worker = AuthWorker{ .io = io };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testing.install(io, tmp.dir, &path_buffer, scratch);
    try credentials.leaseInto(path, &worker.credential, scratch);
    worker.state = .ready;
    defer if (worker.state == .ready or worker.state == .in_use) worker.credential.release();
    const borrowed = worker.take().?.ready;
    try std.testing.expect(borrowed == &worker.credential);
    try std.testing.expect(worker.take() == null);
    try std.testing.expectEqualStrings("test-refresh", borrowed.record.refresh_token.slice());
    worker.finish();
    try std.testing.expect(worker.state == .idle);
    worker.request(.{ .path = path, .wire = .codex_device });
    try std.testing.expect(worker.state == .requested);
    var next: credentials.Lease = undefined;
    try credentials.leaseInto(path, &next, scratch);
    next.release();
}
