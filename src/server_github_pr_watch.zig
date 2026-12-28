const std = @import("std");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");
const action_attempt = @import("action_attempt.zig");
const result_fault = @import("result_fault.zig");
const server_host = @import("server_host.zig");
const tool_record = @import("tool_record.zig");
const watch = @import("github_pr_watch.zig");
const action_publication = @import("action_publication.zig");
const arguments_api = @import("github_arguments.zig");
const descriptor = @import("github_pr_watch_descriptor.zig");
const transport = @import("github_transport.zig");
const retention = @import("output_retention.zig");
const signal_stack = @import("signal_stack.zig");
const Bounded = @import("bounded.zig").Bounded;

const test_hooks = @import("builtin").is_test or @import("build_options").test_pauses;

pub const labels: action_attempt.Labels = .{
    .admission = "pull request watch admission",
    .custody = "pull request watch custody",
    .stop = "pull request watch stop",
    .result = "pull request watch result",
    .failure = "pull request watch failure",
};

pub const Limits = struct {
    deadline_ms: u64 = std.math.maxInt(i64),
    second_ms: u64 = 1000,

    pub const loopback: Limits = .{ .second_ms = 10 };
};

pub const Config = struct {
    limits: Limits = .{},
    environment: ?*const std.process.Environ.Map = null,
    gh: []const u8 = "gh",
    origin: if (test_hooks) ?[]const u8 else void = if (test_hooks) null else {},

    pub fn init(environment: ?*const std.process.Environ.Map, fixture_origin: ?[]const u8) Config {
        if (comptime test_hooks) if (fixture_origin) |origin| return .{ .environment = environment, .origin = origin, .limits = .loopback };
        return .{ .environment = environment };
    }
};

const step_ms = 30_000;

const Publication = struct {
    const State = enum(u8) { idle, pending, closed };
    state: std.atomic.Value(State) = .init(.idle),
    done: std.Io.Event = .unset,
    key: []const u8 = undefined,
    bytes: []const u8 = undefined,
    receipt: action_publication.Published = undefined,

    fn submit(self: *Publication, worker: *Worker, key: []const u8, bytes: []const u8) action_publication.Published {
        self.done.reset();
        self.key = key;
        self.bytes = bytes;
        if (self.state.cmpxchgStrong(.idle, .pending, .release, .monotonic) != null) return .fenced;
        worker.wake.wakeDispatch();
        self.done.waitUncancelable(worker.io);
        return self.receipt;
    }

    pub fn pending(self: *const Publication) bool {
        return self.state.load(.acquire) == .pending;
    }

    fn answer(self: *Publication, io: std.Io, receipt: action_publication.Published) void {
        std.debug.assert(self.pending());
        self.receipt = receipt;
        self.state.store(.idle, .release);
        self.done.set(io);
    }

    fn close(self: *Publication, io: std.Io) void {
        if (self.state.swap(.closed, .acq_rel) == .pending) {
            self.receipt = .fenced;
            self.done.set(io);
        }
    }
};

const Worker = struct {
    io: std.Io,
    allocator: std.mem.Allocator = std.heap.page_allocator,
    wake: *server_host.Lifecycle,
    loan: Publication = .{},
    scratch: *retention.Queue,
    reports: u64 = 0,
    environment: ?*const std.process.Environ.Map,
    gh: []const u8,
    request: Bounded(arguments_api.max_bytes),
    seed: u64 = 0,
    second_ms: u64 = 1000,
    deadline: std.Io.Clock.Timestamp,
    origin: if (test_hooks) ?[]const u8 else void,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    cancelled: bool = false,
    code: store.ActionResolutionCode = .failed,
    text: [watch.max_resolution_bytes]u8 = undefined,
    text_len: usize = 0,

    fn run(self: *Worker) void {
        self.subscribe(self.request.slice()) catch |err| switch (err) {
            error.Cancelled => self.cancelled = true,
            error.Timeout => self.complete(.timed_out, "{\"outcome\":\"timed_out\"}"),
            else => self.exhausted(),
        };
        self.done.store(true, .release);
        self.wake.wakeDispatch();
    }

    fn requestCancel(self: *Worker) void {
        self.cancel.store(true, .release);
    }

    const State = union(enum) {
        running,
        cancelled,
        finished: struct { code: store.ActionResolutionCode, text: []const u8 },
    };

    fn state(self: *const Worker) State {
        if (!self.done.load(.acquire)) return .running;
        if (self.cancelled) return .cancelled;
        return .{ .finished = .{ .code = self.code, .text = self.text[0..self.text_len] } };
    }

    fn complete(self: *Worker, code: store.ActionResolutionCode, bytes: []const u8) void {
        if (bytes.len > self.text.len) return self.exhausted();
        @memcpy(self.text[0..bytes.len], bytes);
        self.finish(code, bytes.len);
    }

    pub fn publish(self: *Worker, bytes: []const u8) !bool {
        var key: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&key, "change-{d}", .{self.reports + 1});
        while (!self.expired()) {
            if (self.cancel.load(.acquire)) return error.Cancelled;
            const receipt = self.loan.submit(self, id, bytes);
            switch (receipt) {
                .delivered, .held => {
                    self.reports += 1;
                    return receipt == .held;
                },
                .refused => |why| if (why == .backlog_full) try self.wait(1000) else return error.PublicationRefused,
                .fenced => return error.Cancelled,
            }
        }
        return error.Timeout;
    }

    fn subscribe(self: *Worker, raw: []const u8) !void {
        var memory = std.heap.ArenaAllocator.init(self.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        const request = arguments_api.parse(arena, raw) orelse return self.complete(.failed, "Invalid GitHub arguments");
        const spec = switch (request) {
            .describe => |args| {
                const value = try @import("github_discovery.zig").describe(arena, args);
                return self.complete(.succeeded, try std.json.Stringify.valueAlloc(arena, value, .{}));
            },
            .watch => |spec| spec,
        };
        if (spec.timeout_ms) |ms| {
            const limit = std.Io.Clock.Timestamp.now(self.io, .awake).addDuration(.{ .raw = .fromMilliseconds(ms), .clock = .awake });
            if (limit.raw.nanoseconds < self.deadline.raw.nanoseconds) self.deadline = limit;
        }
        const subscription = switch (try @import("github_selector.zig").parse(arena, spec.args, spec.target.kind())) {
            .ok => |sub| sub,
            .invalid => |why| return self.complete(.failed, try std.json.Stringify.valueAlloc(arena, why, .{})),
        };
        const sources = try @import("github_sources.zig").plan(arena, spec.target.kind(), subscription);

        const environment = self.environment orelse return self.fail(.gh_unavailable);
        var buffer: [descriptor.max_login_bytes]u8 = undefined;
        const login = spec.account orelse (try self.bindAccount(environment, &buffer)) orelse {
            if (self.expired()) return error.Timeout;
            return;
        };
        var secret = transport.token(self.allocator, self.io, environment, login, self.stepDeadline(), &self.cancel, self.gh) catch |err| {
            if (self.expired()) return error.Timeout;
            return self.fail(try watch.credentialFailure(.token, err));
        };
        defer secret.deinit(self.allocator);
        var pool = blk: {
            var dir = try std.Io.Dir.openDirAbsolute(self.io, self.scratch.scratch_path, .{});
            defer dir.close(self.io);
            break :blk try @import("github_watch_file.zig").Pool.open(self.io, dir, self.seed, self.scratch.sharedBudget());
        };
        defer pool.deinit();
        var journal = @import("github_subscription.zig").Journal.init(&pool);
        var auth: @import("github_polling.zig").Schedule = .{};
        var limits: @import("github_client.zig").Limits = .{};
        var cache = @import("github_rest_cache.zig").init(self.allocator);
        defer cache.clear();
        var verified = false;
        var wake_at = self.now();
        while (!self.expired()) {
            var cycle = std.heap.ArenaAllocator.init(self.allocator);
            defer cycle.deinit();
            const now_s = @max(self.now(), wake_at);
            var client: @import("github_client.zig").Client = .{ .cache = &cache, .login = login, .io = self.io, .secret = &secret, .limits = &limits, .poll_time = now_s, .deadline = self.stepDeadline(), .cancel = &self.cancel, .origin = self.origin, .memory = cycle.allocator() };
            if (!verified) {
                client.verify() catch |err| {
                    cache.clear();
                    if (err == error.Cancelled) return error.Cancelled;
                    if (auth.fail(now_s, err, limits.blockedUntil(.rest, now_s), 0)) {
                        const notice = try std.json.Stringify.valueAlloc(client.memory, .{ .event = "watch.degraded", .source = "account", .reason = @errorName(err), .consecutive_failures = auth.failures }, .{});
                        if (try self.publish(notice)) return self.complete(.succeeded, notice);
                    }
                    wake_at = auth.next;
                    try self.waitUntil(wake_at, now_s);
                    try self.refresh(environment, login, &secret);
                    continue;
                };
                verified = true;
                if (auth.success(now_s, false, false, 0)) {
                    const notice = "{\"event\":\"watch.recovered\",\"source\":\"account\"}";
                    if (try self.publish(notice)) return self.complete(.succeeded, notice);
                }
            }
            const outcome = try @import("github_subscription.zig").poll(self.allocator, cycle.allocator(), &journal, &client, spec.target, subscription, sources, self, now_s, self.seed);
            switch (outcome) {
                .finish => |bytes| return self.complete(.succeeded, bytes),
                .wait => |next| {
                    wake_at = next;
                    try self.waitUntil(next, now_s);
                    if (client.revoked) {
                        verified = false;
                        try self.refresh(environment, login, &secret);
                    }
                },
            }
        }
        self.complete(.timed_out, "{\"outcome\":\"timed_out\"}");
    }

    fn refresh(self: *Worker, environment: *const std.process.Environ.Map, login: []const u8, secret: *transport.Secret) !void {
        if (self.expired()) return error.Timeout;
        const replacement = transport.token(self.allocator, self.io, environment, login, self.stepDeadline(), &self.cancel, self.gh) catch |err| {
            if (err == error.Cancelled) return error.Cancelled;
            return;
        };
        secret.deinit(self.allocator);
        secret.* = replacement;
    }

    fn waitUntil(self: *Worker, next: i64, started: i64) !void {
        const seconds: u64 = @intCast(@max(0, next -| @max(started, self.now())));
        try self.wait(seconds *| self.second_ms);
    }

    fn bindAccount(self: *Worker, environment: *const std.process.Environ.Map, buffer: *[descriptor.max_login_bytes]u8) error{Cancelled}!?[]const u8 {
        var accounts = transport.discover(self.allocator, self.io, environment, self.stepDeadline(), &self.cancel, self.gh) catch |err| {
            self.fail(try watch.credentialFailure(.discovery, err));
            return null;
        };
        defer accounts.deinit(self.allocator);
        if (accounts.names.len == 1) {
            const name = accounts.names[0];
            @memcpy(buffer[0..name.len], name);
            return buffer[0..name.len];
        }
        var names: [transport.max_accounts][]const u8 = undefined;
        for (accounts.names, 0..) |name, i| names[i] = name;
        const text = watch.encodeAccountChoice(&self.text, names[0..accounts.names.len]) catch unreachable;
        self.finish(.succeeded, text.len);
        return null;
    }

    fn exhausted(self: *Worker) void {
        self.fail(.resource_exhausted);
    }

    pub fn now(self: *const Worker) i64 {
        return @intCast(std.Io.Clock.real.now(self.io).toSeconds());
    }

    pub fn stepDeadline(self: *const Worker) std.Io.Clock.Timestamp {
        const step = std.Io.Clock.Timestamp.now(self.io, .awake).addDuration(.{ .raw = .fromMilliseconds(step_ms), .clock = .awake });
        return if (self.deadline.raw.nanoseconds < step.raw.nanoseconds) self.deadline else step;
    }

    fn remainingMs(self: *const Worker) u64 {
        const left = self.deadline.durationFromNow(self.io).raw.toMilliseconds();
        return if (left < 0) 0 else @intCast(left);
    }

    fn expired(self: *const Worker) bool {
        return self.remainingMs() == 0;
    }

    fn wait(self: *Worker, milliseconds: u64) error{Cancelled}!void {
        var left = milliseconds;
        while (left > 0) {
            if (self.cancel.load(.acquire)) return error.Cancelled;
            if (self.expired()) return;
            const step = @min(left, 100);
            std.Io.sleep(self.io, .fromMilliseconds(@intCast(step)), .awake) catch return error.Cancelled;
            left -= step;
        }
    }

    fn fail(self: *Worker, failure: watch.Failure) void {
        const text = watch.encodeFailure(&self.text, failure) catch unreachable;
        self.finish(.failed, text.len);
    }

    fn finish(self: *Worker, code: store.ActionResolutionCode, length: usize) void {
        self.code = code;
        self.text_len = length;
    }
};

pub const Active = struct {
    failure_text: [128]u8 = undefined,
    attempt: action_attempt.Attempt = undefined,
    sender: @FieldType(store.ActionExecutionInput, "sender_handle") = undefined,
    worker: Worker = undefined,
    thread: ?std.Thread = null,
    stopping: bool = false,

    pub fn startLocal(self: *Active, results: tool_result.Results, config: *const Config, input: *const store.ActionExecutionInput, bytes: []const u8, ticket: store.Ticket) !?action_attempt.Resolution {
        const now = std.Io.Clock.Timestamp.now(results.io, .awake);
        self.sender = input.sender_handle;
        self.worker = .{
            .io = results.io,
            .wake = self.attempt.parts.lifecycle,
            .scratch = results.retention,
            .environment = config.environment,
            .gh = config.gh,
            .request = try .from(bytes),
            .seed = self.attempt.binding.action_id,
            .second_ms = config.limits.second_ms,
            .deadline = now.addDuration(.{ .raw = .fromMilliseconds(@intCast(input.timeout_ms)), .clock = .awake }),
            .origin = config.origin,
        };
        const err = switch (self.attempt.launchDurable(.effect, now, ticket, self, spawn)) {
            .started => return null,
            .authority, .handoff => |failure| failure,
        };
        if (action_attempt.launchDeferred(err)) return err;
        return switch (result_fault.storeFailure(self.attempt.parts.store.isFenced(), err)) {
            .fence => .{ .fence = .{ .phase = "pull request watch start", .fault = .{ .store = err } } },
            .unsettled => return err,
            .stopped => stopped,
            .unproven => .{ .text = .{ .code = .failed, .text = std.fmt.bufPrint(&self.failure_text, "Pull request watch failed to start: {s}.", .{@errorName(err)}) catch unreachable } },
        };
    }

    fn spawn(self: *Active) !void {
        self.thread = try signal_stack.spawn(.{}, Worker.run, .{&self.worker});
    }

    pub fn publish(self: *Active, unit: *store.LaneUnit) !bool {
        const loan = &self.worker.loan;
        if (!loan.pending()) return false;
        return unit.submit(.{ .publish = .{ .session = self.attempt.binding.session, .handle = self.sender.slice(), .key = loan.key, .bytes = loan.bytes } });
    }

    pub fn published(self: *Active, io: std.Io, receipt: action_publication.Published) void {
        self.worker.loan.answer(io, receipt);
    }

    pub const stopped: action_attempt.Resolution = .{ .text = .{ .code = .cancelled, .text = tool_record.Runner.github_pr_watch.stoppedText(false, "") } };

    pub fn stop(self: *Active) void {
        self.stopping = true;
        self.worker.requestCancel();
    }

    pub fn finished(self: *Active) ?action_attempt.Resolution {
        const ended = self.worker.state();
        if (ended == .running) return null;
        if (self.stopping) return stopped;
        return switch (ended) {
            .running => unreachable,
            .cancelled => null,
            .finished => |end| .{ .text = .{ .code = end.code, .text = end.text } },
        };
    }

    pub fn destroy(self: *Active, results: tool_result.Results) void {
        if (self.thread) |thread| {
            self.worker.requestCancel();
            self.worker.loan.close(results.io);
            thread.join();
        }
        const closing = self.attempt.close();
        results.allocator.destroy(self);
        closing.finish();
    }
};

test "PRW-81 a cancelled worker holds no Resolution and a finished one always does" {
    if (!@import("os").supported) return error.SkipZigTest;
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var lifecycle: server_host.Lifecycle = .init(std.testing.io, undefined, false, null, null);
    var worker: Worker = .{
        .io = std.testing.io,
        .wake = &lifecycle,
        .scratch = undefined,
        .environment = &environment,
        .gh = "/nonexistent/gh",
        .request = try .from("{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}"),
        .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake).addDuration(.{ .raw = .fromSeconds(60), .clock = .awake }),
        .origin = if (test_hooks) null else {},
    };
    var finished = worker;
    try std.testing.expect(worker.state() == .running);
    worker.requestCancel();
    worker.run();
    try std.testing.expect(worker.state() == .cancelled);

    finished.environment = null;
    finished.run();
    try std.testing.expect(finished.state() == .finished);
    try std.testing.expectEqualStrings("{\"outcome\":\"gh_unavailable\"}", finished.state().finished.text);
    try std.testing.expectEqual(store.ActionResolutionCode.failed, finished.state().finished.code);
}
