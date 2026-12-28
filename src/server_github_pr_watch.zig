const std = @import("std");
const hosted_calls = @import("hosted_calls.zig");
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
const Admission = @import("execution_turn.zig").Admission;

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

    pub fn pending(self: *Publication) bool {
        return self.state.load(.acquire) == .pending;
    }

    pub fn answer(self: *Publication, io: std.Io, receipt: action_publication.Published) void {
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
    publisher: union(enum) { direct: action_publication.Publisher, home: *Publication },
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
        self.execute();
        self.done.store(true, .release);
        self.wake.wakeDispatch();
    }

    fn execute(self: *Worker) void {
        self.work() catch |err| switch (err) {
            error.Cancelled => self.cancelled = true,
        };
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

    fn work(self: *Worker) error{Cancelled}!void {
        self.subscribe(self.request.slice()) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
            error.Timeout => self.complete(.timed_out, "{\"outcome\":\"timed_out\"}"),
            else => self.exhausted(),
        };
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
            const receipt = switch (self.publisher) {
                .direct => |publisher| publisher.publish(id, bytes),
                .home => |loan| loan.submit(self, id, bytes),
            };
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

const Setup = struct {
    environment: ?*const std.process.Environ.Map,
    gh: []const u8,
    limits: Limits,
    origin: if (test_hooks) ?[]const u8 else void,
};

pub const Active = struct {
    loan: Publication = .{},
    failure_text: [128]u8 = undefined,
    attempt: action_attempt.Attempt = undefined,
    store: *store.Store = undefined,
    sender: @FieldType(store.ActionExecutionInput, "sender_handle") = undefined,
    worker: Worker = undefined,
    thread: ?std.Thread = null,
    stopping: bool = false,

    const Opening = union(enum) { active: *Active, answer: Admission };

    fn open(parts: action_attempt.Parts, results: tool_result.Results, call: store.ReadyAction, deadline_ms: u64) Opening {
        const active = results.allocator.create(Active) catch return .{ .answer = .retry_later };
        active.* = .{ .store = parts.store };
        active.attempt = switch (action_attempt.admit(parts, call, deadline_ms, labels)) {
            .attempt => |attempt| attempt,
            .declined => |declined| {
                results.allocator.destroy(active);
                return .{ .answer = declined.answer() };
            },
        };
        return .{ .active = active };
    }

    fn action(self: *const Active) u64 {
        return self.attempt.binding.action_id;
    }

    fn begin(self: *Active, parts: action_attempt.Parts, results: tool_result.Results, setup: Setup) !void {
        var input: store.ActionExecutionInput = undefined;
        try self.store.readActionExecutionInput(.github_pr_watch, self.attempt.binding, &input);
        self.sender = input.sender_handle;
        const arguments = try self.readArguments(&input);
        try self.start(parts, results, setup, arguments, input.timeout_ms, null);
    }

    pub fn startLocal(self: *Active, results: tool_result.Results, calls: *const Calls, input: *const store.ActionExecutionInput, bytes: []const u8, ticket: store.Ticket) !?action_attempt.Resolution {
        self.sender = input.sender_handle;
        self.start(self.attempt.parts, results, calls.setup(), try .from(bytes), input.timeout_ms, ticket) catch |err| return if (action_attempt.launchDeferred(err)) err else self.startFailure(err) orelse return err;
        return null;
    }

    pub fn publish(self: *Active, unit: *store.LaneUnit) !bool {
        if (!self.loan.pending()) return false;
        return unit.submit(.{ .publish = .{ .session = self.attempt.binding.session, .handle = self.sender.slice(), .key = self.loan.key, .bytes = self.loan.bytes } });
    }

    pub fn published(self: *Active, io: std.Io, receipt: action_publication.Published) void {
        self.loan.answer(io, receipt);
    }

    fn start(self: *Active, parts: action_attempt.Parts, results: tool_result.Results, setup: Setup, arguments: Bounded(arguments_api.max_bytes), timeout_ms: u64, ticket: ?store.Ticket) !void {
        const now = std.Io.Clock.Timestamp.now(results.io, .awake);
        self.worker = .{
            .io = results.io,
            .wake = parts.lifecycle,
            .scratch = results.retention,
            .publisher = if (ticket != null) .{ .home = &self.loan } else .{ .direct = self.attempt.publisher(self.sender.slice()) },
            .environment = setup.environment,
            .gh = setup.gh,
            .request = arguments,
            .seed = self.action(),
            .second_ms = setup.limits.second_ms,
            .deadline = now.addDuration(.{ .raw = .fromMilliseconds(@intCast(timeout_ms)), .clock = .awake }),
            .origin = setup.origin,
        };
        switch (self.attempt.launchDurable(.effect, now, ticket, self, spawn)) {
            .started => {},
            .authority, .handoff => |err| return err,
        }
    }

    fn spawn(self: *Active) !void {
        self.thread = try signal_stack.spawn(.{}, Worker.run, .{&self.worker});
    }

    fn readArguments(self: *Active, input: *const store.ActionExecutionInput) !Bounded(arguments_api.max_bytes) {
        var bytes: [arguments_api.max_bytes]u8 = undefined;
        const length = std.math.cast(usize, input.arguments.length) orelse return error.InvalidArguments;
        if (length > bytes.len) return error.InvalidArguments;
        var reader: store.ContentReader = undefined;
        reader.open(try self.store.openContent(self.store.bindToRef(input.session.slice()), input.arguments));
        defer reader.close();
        var offset: usize = 0;
        while (offset < length) {
            const count = try reader.read(offset, bytes[offset..length]);
            if (count == 0) return error.ShortCanonicalRead;
            offset += count;
        }
        return .from(bytes[0..length]);
    }

    pub const stopped: action_attempt.Resolution = .{ .text = .{ .code = .cancelled, .text = tool_record.Runner.github_pr_watch.stoppedText(false, "") } };

    fn startFailure(self: *Active, err: anyerror) ?action_attempt.Resolution {
        return switch (result_fault.storeFailure(self.store.isFenced(), err)) {
            .fence => .{ .fence = .{ .phase = "pull request watch start", .fault = .{ .store = err } } },
            .unsettled => null,
            .stopped => stopped,
            .unproven => .{ .text = .{ .code = .failed, .text = std.fmt.bufPrint(&self.failure_text, "Pull request watch failed to start: {s}.", .{@errorName(err)}) catch unreachable } },
        };
    }

    const Step = enum { running, settled, fenced };

    fn advance(self: *Active) Step {
        if (!self.stopping) switch (self.attempt.stopped()) {
            .fenced => {
                self.worker.requestCancel();
                return .fenced;
            },
            .stopped => self.stop(),
            .running => {},
        };
        _ = self.attempt.settle(self.finished() orelse return .running);
        return .settled;
    }

    pub fn stop(self: *Active) void {
        self.stopping = true;
        self.cancel();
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

    fn cancel(self: *Active) void {
        self.worker.requestCancel();
    }

    pub fn destroy(self: *Active, results: tool_result.Results) void {
        if (self.thread) |thread| {
            self.cancel();
            self.loan.close(results.io);
            thread.join();
        }
        const closing = self.attempt.close();
        results.allocator.destroy(self);
        closing.finish();
    }
};

pub const Calls = struct {
    tracked: hosted_calls.Table(Active, .first_free) = .{},
    limits: Limits = .{},
    environment: ?*const std.process.Environ.Map = null,
    gh: []const u8 = "gh",
    origin: if (test_hooks) ?[]const u8 else void = if (test_hooks) null else {},

    pub fn useFixtureOrigin(self: *Calls, fixture: ?[]const u8) void {
        if (comptime test_hooks) if (fixture) |origin| {
            self.origin = origin;
            self.limits = .loopback;
        };
    }

    fn setup(self: *const Calls) Setup {
        return .{
            .environment = self.environment,
            .gh = self.gh,
            .limits = self.limits,
            .origin = if (test_hooks) self.origin else {},
        };
    }

    pub fn any(self: *const Calls) bool {
        return self.tracked.any();
    }

    pub fn contains(self: *const Calls, action: u64) bool {
        return self.tracked.contains(action);
    }

    pub noinline fn admit(self: *Calls, parts: action_attempt.Parts, results: tool_result.Results, call: store.ReadyAction) Admission {
        self.tracked.reserveOne(results.allocator) catch return .retry_later;
        const active = switch (Active.open(parts, results, call, self.limits.deadline_ms)) {
            .active => |active| active,
            .answer => |answer| return answer,
        };
        active.begin(parts, results, self.setup()) catch |err| {
            if (active.startFailure(err)) |resolution| _ = active.attempt.settle(resolution);
            active.destroy(results);
            return .admitted;
        };
        self.tracked.install(active);
        return .admitted;
    }

    pub fn service(self: *Calls, results: tool_result.Results) bool {
        return self.tracked.service(results.allocator, results, step);
    }

    fn step(active: *Active, results: tool_result.Results) hosted_calls.Step {
        switch (active.advance()) {
            .running => return .waiting,
            .fenced => return .halt,
            .settled => {
                active.destroy(results);
                return .retired;
            },
        }
    }

    pub fn shutdown(self: *Calls, results: tool_result.Results) void {
        for (self.tracked.entries.items) |entry| entry.active.cancel();
        for (self.tracked.entries.items) |entry| entry.active.destroy(results);
        self.tracked.deinit(results.allocator);
    }
};

const os = @import("os");

test "PRW-81 a cancelled worker holds no Resolution and a finished one always does" {
    if (!os.supported) return error.SkipZigTest;
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var worker: Worker = .{
        .io = std.testing.io,
        .wake = undefined,
        .scratch = undefined,
        .publisher = undefined,
        .environment = &environment,
        .gh = "/nonexistent/gh",
        .request = try .from("{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}"),
        .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake).addDuration(.{ .raw = .fromSeconds(60), .clock = .awake }),
        .origin = if (test_hooks) null else {},
    };
    try std.testing.expect(worker.state() == .running);
    worker.requestCancel();
    worker.execute();
    worker.done.store(true, .release);
    try std.testing.expect(worker.state() == .cancelled);

    var finished: Worker = worker;
    finished.cancel = .init(false);
    finished.cancelled = false;
    finished.done = .init(false);
    finished.environment = null;
    finished.execute();
    finished.done.store(true, .release);
    try std.testing.expect(finished.state() == .finished);
    try std.testing.expectEqualStrings("{\"outcome\":\"gh_unavailable\"}", finished.state().finished.text);
    try std.testing.expectEqual(store.ActionResolutionCode.failed, finished.state().finished.code);
}
