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
const fetch = @import("github_observation_fetch.zig");
const pressure = @import("github_watch_pressure.zig");
const watch_scratch = @import("github_watch_file.zig");
const WatchFile = watch_scratch.File;
const watch_events = @import("github_watch_events.zig");
const baseline = @import("github_watch_baseline.zig");
const History = @import("github_watch_history.zig").History;
const retention = @import("output_retention.zig");
const signal_stack = @import("signal_stack.zig");
const Bounded = @import("bounded.zig").Bounded;
const Admission = @import("execution_turn.zig").Admission;
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;

const test_hooks = @import("builtin").is_test or @import("build_options").test_pauses;

const labels: action_attempt.Labels = .{
    .admission = "pull request watch admission",
    .custody = "pull request watch custody",
    .stop = "pull request watch stop",
    .result = "pull request watch result",
    .failure = "pull request watch failure",
};

pub const Limits = struct {
    deadline_ms: u64 = std.math.maxInt(i64),
    pacing: watch.Pacing = .{},

    pub const loopback: Limits = .{ .pacing = .loopback };
};

const step_ms = 30_000;

const Worker = struct {
    io: std.Io,
    allocator: std.mem.Allocator = std.heap.page_allocator,
    wake: *server_host.Lifecycle,
    publisher: action_publication.Publisher,
    reports: u64 = 0,
    environment: ?*const std.process.Environ.Map,
    gh: []const u8,
    url: Bounded(descriptor.max_url_bytes) = .{},
    request: ?Bounded(arguments_api.max_bytes) = null,
    account: ?Bounded(descriptor.max_login_bytes),
    schedule: watch.Schedule = undefined,
    scratch: *retention.Queue = undefined,
    deadline: std.Io.Clock.Timestamp,
    origin: if (test_hooks) ?[]const u8 else void,
    graphql_backoff: fetch.SourceBackoff = .{},
    actions_rest_backoff: fetch.SourceBackoff = .{},
    next_source: u8 = 0,
    discussion_schedule: fetch.DiscussionSchedule = .{},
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
        if (self.request) |*raw| {
            self.subscribe(raw.slice()) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                error.Timeout => self.complete(.timed_out, "{\"outcome\":\"timed_out\"}"),
                else => self.exhausted(),
            };
            return;
        }
        const environment = self.environment orelse return self.end(.{ .outcome = .gh_unavailable });
        var login_buffer: [descriptor.max_login_bytes]u8 = undefined;
        const login = (try self.bindAccount(environment, &login_buffer)) orelse return;
        var secret = transport.token(self.allocator, self.io, environment, login, self.stepDeadline(), &self.cancel, self.gh) catch |err| return self.end(.{ .outcome = try watch.credentialFailure(.token, err) });
        defer secret.deinit(self.allocator);
        self.poll(login, &secret) catch |err| switch (err) {
            error.Cancelled => return error.Cancelled,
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
            const receipt = self.publisher.publish(id, bytes);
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
        defer for (sources) |*source| source.deinit(self.allocator);
        const environment = self.environment orelse return self.end(.{ .outcome = .gh_unavailable });
        if (spec.account) |account| self.account = try .from(account);
        var buffer: [descriptor.max_login_bytes]u8 = undefined;
        const login = (try self.bindAccount(environment, &buffer)) orelse {
            if (self.expired()) return error.Timeout;
            return;
        };
        var secret = transport.token(self.allocator, self.io, environment, login, self.stepDeadline(), &self.cancel, self.gh) catch |err| {
            if (self.expired()) return error.Timeout;
            return self.end(.{ .outcome = try watch.credentialFailure(.token, err) });
        };
        defer secret.deinit(self.allocator);
        var auth: @import("github_polling.zig").Schedule = .{};
        var verified = false;
        var wake_at = self.now();
        while (!self.expired()) {
            var cycle = std.heap.ArenaAllocator.init(self.allocator);
            defer cycle.deinit();
            const now_s = @max(self.now(), wake_at);
            var client: @import("github_client.zig").Client = .{ .io = self.io, .secret = &secret, .deadline = self.stepDeadline(), .cancel = &self.cancel, .origin = self.origin, .memory = cycle.allocator() };
            if (!verified) {
                client.verify(login) catch |err| {
                    if (err == error.Cancelled) return error.Cancelled;
                    if (auth.fail(now_s, err, client.retry_at, 0)) {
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
            const outcome = try @import("github_subscription.zig").poll(self.allocator, &client, spec.target, subscription, sources, self, now_s, self.schedule.seed);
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
        try self.wait(seconds *| self.schedule.pacing.second_ms);
    }

    fn bindAccount(self: *Worker, environment: *const std.process.Environ.Map, buffer: *[descriptor.max_login_bytes]u8) error{Cancelled}!?[]const u8 {
        if (self.account) |*explicit| return explicit.slice();
        var accounts = transport.discover(self.allocator, self.io, environment, self.stepDeadline(), &self.cancel, self.gh) catch |err| {
            self.end(.{ .outcome = try watch.credentialFailure(.discovery, err) });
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

    fn poll(self: *Worker, login: []const u8, secret: *const transport.Secret) !void {
        const pr = watch.parseUrl(self.url.slice()) catch return self.end(.{ .outcome = .pr_inaccessible });
        var pool = blk: {
            var dir = try std.Io.Dir.openDirAbsolute(self.io, self.scratch.scratch_path, .{});
            defer dir.close(self.io);
            break :blk try watch_scratch.Pool.open(self.io, dir, self.schedule.seed, self.scratch.sharedBudget());
        };
        defer pool.deinit();
        var cache: pressure.Cache = .{ .file = pool.file(.pages) };
        defer cache.deinit(self.allocator);
        var history = History.init(pool.file(.runs), pool.file(.statuses));
        var poll_job: Poll = .{
            .worker = self,
            .secret = secret,
            .login = login,
            .pr = pr,
            .cache = &cache,
            .history = &history,
            .checkpoint = pool.file(.baseline),
            .events = pool.file(.events),
        };
        var decision = try poll_job.run();
        var event_offset: u64 = 0;
        while (true) {
            if (self.cancel.load(.acquire)) return error.Cancelled;
            switch (decision) {
                .wait_ms => |milliseconds| {
                    try self.wait(milliseconds);
                    event_offset = 0;
                    decision = try poll_job.run();
                },
                .retry_ms => |milliseconds| {
                    try self.wait(milliseconds);
                    decision = self.schedule.step(.retry_report);
                },
                .report => {
                    if (self.expired()) {
                        decision = self.schedule.step(.expired);
                        continue;
                    }
                    var source: WatchFile.Reader = undefined;
                    const reader = source.open(poll_job.events, event_offset, &.{});
                    var buffer: [watch.max_event_bytes]u8 = undefined;
                    const event = self.readPending(reader, &buffer) orelse return;
                    const receipt = try self.report(event);
                    const pending = self.schedule.remaining;
                    decision = self.schedule.step(.{ .reported = receipt });
                    if (self.schedule.remaining < pending) event_offset = source.logicalPos();
                    if (decision == .wait_ms) try poll_job.events.truncate(0);
                },
                .end => |ending| {
                    if (ending.outcome != .changed) return self.end(ending);
                    var source: WatchFile.Reader = undefined;
                    const reader = source.open(poll_job.events, event_offset, &.{});
                    var buffer: [watch.max_event_bytes]u8 = undefined;
                    const event = self.readPending(reader, &buffer) orelse return;
                    const text = try watch.encodeDelivery(&self.text, ending, event);
                    return self.finish(.succeeded, text.len);
                },
            }
        }
    }

    fn readPending(self: *Worker, reader: *std.Io.Reader, buffer: []u8) ?[]const u8 {
        return watch_events.readEvent(reader, buffer) catch {
            self.exhausted();
            return null;
        };
    }

    fn exhausted(self: *Worker) void {
        self.end(.{ .outcome = .resource_exhausted, .undelivered_events = self.schedule.remaining });
    }

    fn report(self: *Worker, event: []const u8) error{Cancelled}!watch.Watch.Report {
        comptime std.debug.assert(watch.max_resolution_bytes <= @import("action_value_limits.zig").max_value_bytes);
        var key: [32]u8 = undefined;
        const published = self.publisher.publish(
            std.fmt.bufPrint(&key, "change-{d}", .{self.reports + 1}) catch unreachable,
            watch.encodeDelivery(&self.text, .{ .outcome = .changed }, event) catch unreachable,
        );
        return switch (published) {
            .delivered, .held => saved: {
                self.reports += 1;
                break :saved if (published == .delivered) .delivered else .held;
            },
            .refused => |reason| if (reason == .backlog_full) .deferred else .unavailable,
            .fenced => error.Cancelled,
        };
    }

    const Poll = struct {
        worker: *Worker,
        secret: *const transport.Secret,
        login: []const u8,
        pr: watch.PrKey,
        cache: *pressure.Cache,
        history: *History,
        checkpoint: *WatchFile,
        events: *WatchFile,
        result: anyerror!watch.Schedule.Decision = undefined,

        fn run(self: *Poll) !watch.Schedule.Decision {
            if (self.worker.expired()) return self.worker.schedule.step(.expired);
            const thread = try signal_stack.spawn(.{}, pollThread, .{self});
            thread.join();
            return self.result catch |err| switch (err) {
                error.Cancelled => error.Cancelled,
                else => self.worker.schedule.exhausted(self.worker.schedule.remaining),
            };
        }

        fn pollThread(self: *Poll) void {
            self.result = self.once();
        }

        fn once(self: *Poll) !watch.Schedule.Decision {
            const worker = self.worker;
            const allocator = worker.allocator;
            var comparison_arena = std.heap.ArenaAllocator.init(allocator);
            defer comparison_arena.deinit();
            var comparison = watch.Watch.init(comparison_arena.allocator(), worker.schedule.pacing, worker.schedule.seed, .of(self.history));
            defer comparison.deinit();
            var optional: fetch.OptionalState = undefined;
            optional.init();
            optional.first = worker.next_source;
            optional.actions_rest_backoff = worker.actions_rest_backoff;
            optional.discussion = worker.discussion_schedule;
            var window: [4096]u8 = undefined;
            if (self.checkpoint.length != 0) {
                var source: WatchFile.Reader = undefined;
                const reader = source.open(self.checkpoint, 0, &window);
                try baseline.load(&comparison, reader);
                try baseline.loadWorkflow(&optional.workflow, reader);
            }
            var metadata_sets: watch.MetadataSets = undefined;
            var retry_at: ?i64 = null;
            const decision = blk: {
                var observed = self.fetchOnce(&comparison, &metadata_sets, &optional, &retry_at) catch |err| {
                    comparison.omitDiscussion();
                    break :blk worker.schedule.failed(try .of(err), retry_at, worker.now(), worker.remainingMs());
                };
                defer observed.deinit(allocator);
                const observation = &observed.observation;
                if (!std.mem.eql(u8, &observation.head_before, &observation.head_after)) {
                    comparison.omitDiscussion();
                    break :blk worker.schedule.failed(.transient, null, worker.now(), worker.remainingMs());
                }
                var sink: WatchFile.Writer = undefined;
                const writer = sink.open(self.events, 0, &window);
                var count: usize = 0;
                comparison.stageObservation(observation.*, writer, &count) catch return worker.schedule.exhausted(count);
                break :blk worker.schedule.observed(observation.lifecycle, retry_at, worker.now(), count);
            };
            worker.next_source = optional.first;
            worker.actions_rest_backoff = optional.actions_rest_backoff;
            worker.discussion_schedule = optional.discussion;
            if (decision != .end and worker.schedule.ending == null) {
                var sink: WatchFile.Writer = undefined;
                const writer = sink.open(self.checkpoint, 0, &window);
                try baseline.save(&comparison, writer);
                try baseline.saveWorkflow(&optional.workflow, writer);
                try sink.finish();
            }
            return decision;
        }

        fn fetchOnce(self: *Poll, comparison: *watch.Watch, metadata_sets: *watch.MetadataSets, optional: *fetch.OptionalState, retry_at: *?i64) !fetch.Result {
            const w = self.worker;
            const observed_at = w.now();
            const deadline = w.stepDeadline();
            const discussion_window: fetch.DiscussionWindow = if (comparison.hasDiscussionObservation()) .include_terminal else .open_only;
            if (comptime test_hooks) if (w.origin) |origin| {
                return fetch.fetchForTest(w.allocator, w.io, self.secret, self.login, self.pr, observed_at, deadline, &w.cancel, origin, self.cache, metadata_sets, optional, discussion_window, comparison.attemptBaseline(), &w.graphql_backoff, retry_at);
            };
            return fetch.fetch(w.allocator, w.io, self.secret, self.login, self.pr, observed_at, deadline, &w.cancel, self.cache, metadata_sets, optional, discussion_window, comparison.attemptBaseline(), &w.graphql_backoff, retry_at);
        }
    };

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

    fn end(self: *Worker, ending: watch.Watch.End) void {
        const text = watch.encodeOutcome(&self.text, ending) catch unreachable;
        self.finish(if (ending.outcome.succeeds()) .succeeded else .failed, text.len);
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

const Arguments = struct {
    url: Bounded(descriptor.max_url_bytes) = .{},
    request: ?Bounded(arguments_api.max_bytes) = null,
    account: ?Bounded(descriptor.max_login_bytes),
};

const Active = struct {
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
                return .{ .answer = declined.answer(.hosted_call) };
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
        const now = std.Io.Clock.Timestamp.now(results.io, .awake);
        const limit_ms = if (input.runner.github_pr_watch.legacy_pr) @min(input.timeout_ms, 3_600_000) else input.timeout_ms;
        self.worker = .{
            .io = results.io,
            .wake = parts.lifecycle,
            .publisher = self.attempt.publisher(self.sender.slice()),
            .environment = setup.environment,
            .gh = setup.gh,
            .url = arguments.url,
            .request = arguments.request,
            .account = arguments.account,
            .deadline = now.addDuration(.{ .raw = .fromMilliseconds(@intCast(limit_ms)), .clock = .awake }),
            .origin = setup.origin,
        };
        self.worker.scratch = results.retention;
        self.worker.schedule = .init(setup.limits.pacing, self.action());
        switch (self.attempt.launch(.effect, now, self, spawn)) {
            .started => {},
            .authority, .handoff => |err| return err,
        }
    }

    fn spawn(self: *Active) !void {
        self.thread = try signal_stack.spawn(.{}, Worker.run, .{&self.worker});
    }

    fn readArguments(self: *Active, input: *const store.ActionExecutionInput) !Arguments {
        var bytes: [arguments_api.max_bytes]u8 = undefined;
        const length = std.math.cast(usize, input.arguments.length) orelse return error.InvalidArguments;
        if (length > bytes.len) return error.InvalidArguments;
        var reader: store.ContentReader = undefined;
        reader.open(try self.store.openContent(input.arguments));
        defer reader.close();
        var offset: usize = 0;
        while (offset < length) {
            const count = try reader.read(offset, bytes[offset..length]);
            if (count == 0) return error.ShortCanonicalRead;
            offset += count;
        }
        if (!input.runner.github_pr_watch.legacy_pr) return .{ .request = try .from(bytes[0..length]), .account = null };
        var memory: [4096]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        const parsed = try descriptor.parse(fixed.allocator(), bytes[0..length]);
        return .{ .url = parsed.url, .account = parsed.account };
    }

    fn settleText(self: *Active, code: store.ActionResolutionCode, text: []const u8) void {
        _ = self.attempt.settle(.{ .text = .{ .code = code, .text = text } });
    }

    fn failStart(self: *Active, err: anyerror) void {
        switch (result_fault.storeFailure(self.store.isFenced(), err)) {
            .fence => _ = self.attempt.settle(.{ .fence = .{ .phase = "pull request watch start", .fault = .{ .store = err } } }),
            .unsettled => {},
            .stopped => self.settleText(.cancelled, tool_record.Runner.github_pr_watch.stoppedText(false, "")),
            .unproven => {
                var buffer: [128]u8 = undefined;
                self.settleText(.failed, std.fmt.bufPrint(&buffer, "Pull request watch failed to start: {s}.", .{@errorName(err)}) catch unreachable);
            },
        }
    }

    const Step = enum { running, settled, fenced };

    fn advance(self: *Active) Step {
        if (!self.stopping) switch (self.attempt.stopped()) {
            .fenced => {
                self.worker.requestCancel();
                return .fenced;
            },
            .stopped => {
                self.stopping = true;
                self.worker.requestCancel();
            },
            .running => {},
        };
        const ended = self.worker.state();
        if (ended == .running) return .running;
        if (self.stopping) {
            self.settleText(.cancelled, tool_record.Runner.github_pr_watch.stoppedText(false, ""));
            return .settled;
        }
        switch (ended) {
            .running => unreachable,
            .cancelled => return .running,
            .finished => |finished| {
                self.settleText(finished.code, finished.text);
                return .settled;
            },
        }
    }

    fn cancel(self: *Active) void {
        self.worker.requestCancel();
    }

    fn destroy(self: *Active, results: tool_result.Results) void {
        if (self.thread) |thread| {
            self.cancel();
            thread.join();
        }
        const closing = self.attempt.close();
        results.allocator.destroy(self);
        closing.finish();
    }
};

pub const Calls = struct {
    entries: []?*Active = &.{},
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

    pub fn any(self: *const Calls) bool {
        for (self.entries) |entry| if (entry != null) return true;
        return false;
    }

    pub fn contains(self: *const Calls, action: u64) bool {
        for (self.entries) |entry| if (entry) |active| {
            if (active.action() == action) return true;
        };
        return false;
    }

    pub noinline fn admit(self: *Calls, parts: action_attempt.Parts, results: tool_result.Results, call: store.ReadyAction) Admission {
        if (self.entries.len == 0) {
            self.entries = results.allocator.alloc(?*Active, parts.custody.capacity()) catch return .retry_later;
            @memset(self.entries, null);
        }
        const entry = for (self.entries) |*entry| {
            if (entry.* == null) break entry;
        } else return .retry_later;
        const active = switch (Active.open(parts, results, call, self.limits.deadline_ms)) {
            .active => |active| active,
            .answer => |answer| return answer,
        };
        active.begin(parts, results, .{
            .environment = self.environment,
            .gh = self.gh,
            .limits = self.limits,
            .origin = if (test_hooks) self.origin else {},
        }) catch |err| {
            active.failStart(err);
            active.destroy(results);
            return .admitted;
        };
        entry.* = active;
        return .admitted;
    }

    pub fn service(self: *Calls, results: tool_result.Results) bool {
        var progress = false;
        for (self.entries) |*entry| if (entry.*) |active| switch (active.advance()) {
            .running => {},
            .fenced => return progress,
            .settled => {
                active.destroy(results);
                entry.* = null;
                progress = true;
            },
        };
        return progress;
    }

    pub fn shutdown(self: *Calls, results: tool_result.Results) void {
        for (self.entries) |entry| if (entry) |active| active.cancel();
        for (self.entries) |*entry| if (entry.*) |active| {
            active.destroy(results);
            entry.* = null;
        };
        results.allocator.free(self.entries);
        self.entries = &.{};
    }
};

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;
const http = @import("http");
const os = @import("os");

const Github = struct {
    arena: std.heap.ArenaAllocator,
    pull_reads: u32 = 0,
    check_reads: u32 = 0,
    switch_after: u32 = std.math.maxInt(u32),
    pull_status: u16 = 200,
    first: View = .{},
    later: View = .{},
    final_after: u32 = std.math.maxInt(u32),
    final: View = .{},

    const View = struct { head: u8 = 1, state: []const u8 = "open", merged: bool = false, failed: bool = false, passing: u8 = 0, draft: bool = false, requested: bool = false };

    fn view(self: *const Github) View {
        if (self.pull_reads > self.final_after) return self.final;
        return if (self.pull_reads > self.switch_after) self.later else self.first;
    }

    fn handle(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
        const self: *Github = @ptrCast(@alignCast(peer.options.context.?));
        const path = stream.path.items;
        const authorization = stream.authorization.items;
        const login = if (std.mem.startsWith(u8, authorization, "Bearer token-")) authorization["Bearer token-".len..] else "";
        const allocator = self.arena.allocator();
        if (std.mem.eql(u8, path, "/user")) {
            peer.respond(stream, 200, std.fmt.allocPrint(allocator, "{{\"login\":\"{s}\"}}", .{login}) catch unreachable);
        } else if (std.mem.eql(u8, path, "/repos/org/repo/check-runs/18")) {
            self.check_reads += 1;
            if (self.check_reads >= 2 and self.check_reads <= 4) return peer.respond(stream, 503, "{}");
            const completed = self.check_reads >= 7;
            const status = if (completed) "completed" else if (self.check_reads == 1) "queued" else "in_progress";
            peer.respond(stream, 200, std.json.Stringify.valueAlloc(allocator, .{
                .id = 18,
                .name = "tests",
                .status = status,
                .conclusion = if (completed) @as(?[]const u8, "success") else null,
                .head_sha = "1111111111111111111111111111111111111111",
                .html_url = null,
            }, .{}) catch unreachable);
        } else if (std.mem.eql(u8, path, "/repos/org/repo/check-runs/17")) {
            peer.respond(stream, 200,
                \\{"id":17,"name":"tests","status":"completed","conclusion":"skipped","head_sha":"1111111111111111111111111111111111111111","html_url":null}
            );
        } else if (std.mem.eql(u8, path, "/repos/org/repo/pulls/42")) {
            self.pull_reads += 1;
            if (self.pull_status != 200) return peer.respond(stream, self.pull_status, "{}");
            const current = self.view();
            peer.respond(stream, 200, std.fmt.allocPrint(allocator, "{{\"state\":\"{s}\",\"draft\":{s},\"merged_at\":{s},\"head\":{{\"sha\":\"{s}\"}},\"requested_reviewers\":[{s}],\"requested_teams\":[]}}", .{
                current.state,
                if (current.draft) "true" else "false",
                if (current.merged) "\"2026-01-01T00:00:00Z\"" else "null",
                sha(allocator, current.head),
                if (current.requested) "{\"login\":\"carol\"}" else "",
            }) catch unreachable);
        } else if (std.mem.startsWith(u8, path, "/repos/org/repo/pulls/42/reviews")) {
            peer.respond(stream, 200, "[]");
        } else if (std.mem.startsWith(u8, path, "/repos/org/repo/commits/")) {
            const head = path["/repos/org/repo/commits/".len..][0..40];
            if (std.mem.indexOf(u8, path, "/check-runs") != null) {
                const current = self.view();
                const run_count = @as(usize, current.passing) + @intFromBool(current.failed);
                var runs: std.ArrayList(u8) = .empty;
                for (0..run_count) |index| {
                    if (index > 0) runs.append(allocator, ',') catch unreachable;
                    runs.print(allocator, "{{\"id\":{d},\"app\":{{\"id\":1}},\"name\":\"ci\",\"status\":\"completed\",\"conclusion\":\"{s}\",\"head_sha\":\"{s}\"}}", .{
                        index + 1, if (current.failed and index == 0) "failure" else "success", head,
                    }) catch unreachable;
                }
                peer.respond(stream, 200, std.fmt.allocPrint(allocator, "{{\"total_count\":{d},\"check_runs\":[{s}]}}", .{ run_count, runs.items }) catch unreachable);
            } else {
                peer.respond(stream, 200, std.fmt.allocPrint(allocator, "{{\"sha\":\"{s}\",\"state\":\"pending\",\"total_count\":0,\"statuses\":[]}}", .{head}) catch unreachable);
            }
        } else peer.respond(stream, 404, "{}");
    }

    fn sha(allocator: std.mem.Allocator, digit: u8) []const u8 {
        const text = allocator.alloc(u8, 40) catch unreachable;
        @memset(text, '0' + digit);
        return text;
    }
};

const test_value_backlog = 32;

const Case = struct {
    legacy: bool = true,
    arguments: []const u8 = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}",
    accounts: []const []const u8 = &.{"alice"},
    limits: Limits = .loopback,
    gh: enum { installed, missing } = .installed,
    discovery: enum { listed, exits, garbage } = .listed,
    gh_blocks: bool = false,
    scratch_limit: u64 = 1024 * 1024,
    ending: enum { natural, stop, stop_while_binding, shutdown } = .natural,
    background: bool = false,
    drain_on_full: bool = false,
    github: *Github,
};

const Finished = struct {
    code: ?[]const u8,
    text: []const u8,
    gh_calls: []const u8,
    authorizations: []const []const u8,
    requests: usize,
    action: u64,
    values: []const struct { text: []const u8, delivered: bool },
};

fn runWatch(arena: std.mem.Allocator, case: Case) !Finished {
    const testing = store.testing;
    const protocol = @import("protocol.zig");
    const execution_owner = @import("execution_owner.zig");
    const execution = @import("execution.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var storage: store.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    var storage_open = true;
    defer if (storage_open) storage.close() catch unreachable;
    var configure = try testing.completeConfiguration("watch-config", "", root, "gpt-6.2-sol");
    configure.configuration.tools = try .of(&.{"watch_github"});
    configure.configuration.permission_mode.state = .value;
    try configure.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "watch-input", "watch-message", session.slice(), "Watch a pull request.");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var encoded_arguments: std.ArrayList(u8) = .empty;
    for (case.arguments) |byte| {
        if (byte == '"') try encoded_arguments.append(arena, '\\');
        try encoded_arguments.append(arena, byte);
    }
    try store.settleCallsForTesting(&storage, &tmp, model, "watch-call", &.{.{
        .item_id = "watch-item",
        .name = "watch_github",
        .encoded_call_id = "watch-call",
        .decoded_call_id = "watch-call",
        .encoded_arguments = encoded_arguments.items,
        .decoded_arguments = case.arguments,
    }});
    if (case.legacy) try testing.sqlite_only.restoreLegacyPullRequestWatch(&storage);
    const selected = (try storage.nextAction(.github_pr_watch, .{ .free_credit = .one, .mcp_open = false })).?;

    try tmp.dir.createDir(io, "bin", .default_dir);
    try tmp.dir.createDir(io, "empty", .default_dir);
    var accounts_file: std.ArrayList(u8) = .empty;
    for (case.accounts) |name| try accounts_file.print(arena, "{s}\n", .{name});
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/accounts", .data = accounts_file.items });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/gh", .flags = .{ .permissions = .fromMode(0o700) }, .data =
        \\#!/bin/sh
        \\dir=$(dirname "$0")
        \\echo "$*" >> "$dir/calls.log"
        \\[ -e "$dir/blocks" ] && exec sleep 30
        \\if [ "$1 $2" = "auth status" ]; then
        \\  [ -e "$dir/status-exits" ] && exit 1
        \\  [ -e "$dir/status-garbage" ] && { echo 'not json'; exit 0; }
        \\  printf '{"hosts":{"github.com":['
        \\  separator=''
        \\  while IFS=: read -r name state; do printf '%s{"login":"%s","state":"%s"}' "$separator" "$name" "${state:-success}"; separator=','; done < "$dir/accounts"
        \\  printf ']}}\n'
        \\elif [ "$1 $2" = "auth token" ]; then
        \\  cut -d: -f1 "$dir/accounts" | grep -qx "$6" || exit 1
        \\  printf 'token-%s\n' "$6"
        \\else
        \\  exit 2
        \\fi
    });
    switch (case.discovery) {
        .listed => {},
        .exits => try tmp.dir.writeFile(io, .{ .sub_path = "bin/status-exits", .data = "" }),
        .garbage => try tmp.dir.writeFile(io, .{ .sub_path = "bin/status-garbage", .data = "" }),
    }
    if (case.gh_blocks) try tmp.dir.writeFile(io, .{ .sub_path = "bin/blocks", .data = "" });
    const gh_path = try std.fmt.allocPrint(arena, "{s}/{s}/gh", .{ root, if (case.gh == .installed) "bin" else "empty" });
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin:/bin");
    try environment.put("HOME", root);

    var peer = try http.testing.Peer.start(std.testing.allocator, .{ .context = case.github, .on_request = Github.handle });
    defer peer.stop();
    const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{peer.port});

    var used: std.atomic.Value(u64) = .init(0);
    var retained: [2]retention.Entry = @splat(.{});
    var queue = retention.Queue.initialize(io, root, .{ .used = &used, .limit = case.scratch_limit }, &retained);
    defer queue.cleanupAll();
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage, .retention = &queue };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    const results: tool_result.Results = .{ .io = io, .allocator = host.allocator, .retention = &queue };
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    const parts: action_attempt.Parts = execution_state.attempts(&storage, host.probes, 30_000);
    var calls: Calls = .{ .environment = &environment, .gh = gh_path, .origin = origin, .limits = case.limits };
    defer calls.shutdown(results);
    try std.testing.expectEqual(Admission.admitted, calls.admit(parts, results, selected));
    try std.testing.expect(calls.any() and calls.contains(selected.action_id));
    try std.testing.expectEqual(@as(usize, 1), parts.custody.occupied());

    if (case.background) try std.testing.expect(storage.backgroundAction(.{ .live_action = selected.action_id }, .{}) == .accepted);
    try std.testing.expectEqual(Admission.retry_later, calls.admit(parts, results, selected));
    try std.testing.expectEqual(@as(usize, 1), parts.custody.occupied());

    const backlog = if (case.drain_on_full) try arena.create(@import("action_read.zig").Read) else null;
    var backlog_seen = false;
    var acted = false;
    var spins: usize = 0;
    while (calls.any()) : (spins += 1) {
        if (spins > 4000) return error.WatchDidNotFinish;
        try peer.pump();
        if (!acted) {
            const ready = switch (case.ending) {
                .natural => false,
                .stop, .shutdown => case.github.pull_reads >= 2,
                .stop_while_binding => if (tmp.dir.access(io, "bin/calls.log", .{})) true else |_| false,
            };
            if (ready) switch (case.ending) {
                .natural => unreachable,
                .stop, .stop_while_binding => {
                    acted = true;
                    var stop = try store.testingCompleteSessionStop("watch-stop", session.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                },
                .shutdown => {
                    _ = parts.lifecycle.advance(.stopping);
                    calls.shutdown(results);
                    break;
                },
            };
        }
        if (backlog) |read| {
            if (!backlog_seen and case.github.pull_reads >= 6) {
                try storage.readAction(&.{ .session = session, .action_id = selected.action_id, .after = test_value_backlog - 1 }, read);
                backlog_seen = read.values.count != 0;
            }
            if (backlog_seen) {
                if (try storage.admitNextModelAttempt(.{})) |attempt| {
                    try testing.settleItemsForTesting(&storage, &tmp, attempt.permit.binding, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
                }
            }
        }
        _ = calls.service(results);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    if (case.drain_on_full) try std.testing.expect(backlog_seen);
    try std.testing.expect(!calls.any());
    try std.testing.expectEqual(0, used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), parts.custody.occupied());

    var authorizations: std.ArrayList([]const u8) = .empty;
    for (peer.streams.items) |stream| try authorizations.append(arena, try arena.dupe(u8, stream.authorization.items));
    const gh_calls: []const u8 = tmp.dir.readFileAlloc(io, "bin/calls.log", arena, .limited(4096)) catch "";
    const value_count = try testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{selected.action_id});
    const values = try arena.alloc(@typeInfo(@FieldType(Finished, "values")).pointer.child, @intCast(value_count));
    for (values, 1..) |*value, ordinal| {
        const id = try testing.queryU64(&storage, "SELECT content_id FROM action_value WHERE action_id=?1 AND ordinal=?2", .{ selected.action_id, ordinal });
        value.* = .{
            .text = try readContent(arena, &storage, id),
            .delivered = try testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1 AND ordinal=?2 AND admission_id IS NOT NULL", .{ selected.action_id, ordinal }) == 1,
        };
    }
    var finished: Finished = .{ .code = null, .text = "", .gh_calls = gh_calls, .authorizations = authorizations.items, .requests = peer.streams.items.len, .action = selected.action_id, .values = values };
    inline for (.{ "succeeded", "failed", "cancelled", "timed_out" }) |code| {
        if (try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ selected.action_id, code }) == 1) finished.code = code;
    }
    if (finished.code) |_| {
        const id = try testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{selected.action_id});
        finished.text = try readContent(arena, &storage, id);
    } else {
        try std.testing.expect(!parts.lifecycle.launchAllowed());
        try storage.close();
        storage_open = false;
        try testing.testingSqliteStore(&storage, &tmp, io);
        storage_open = true;
        try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate' AND attempt_ordinal=1", .{selected.action_id}));
    }
    try std.testing.expect(try storage.nextAction(.github_pr_watch, .{ .free_credit = .one, .mcp_open = true }) == null);
    return finished;
}

fn readContent(arena: std.mem.Allocator, storage: *store.Store, content_id: u64) ![]const u8 {
    const reference = try store.testingContentReference(storage, content_id);
    const bytes = try arena.alloc(u8, @intCast(reference.length));
    var reader: store.ContentReader = undefined;
    reader.open(try storage.openContent(reference));
    defer reader.close();
    try std.testing.expectEqual(bytes.len, try reader.readRange(0, bytes));
    return bytes;
}

fn expectJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

fn expectOutcome(finished: Finished, code: []const u8, outcome: []const u8) !std.json.Parsed(std.json.Value) {
    try std.testing.expectEqualStrings(code, finished.code.?);
    const parsed = try expectJson(std.testing.allocator, finished.text);
    errdefer parsed.deinit();
    try std.testing.expectEqualStrings(outcome, parsed.value.object.get("outcome").?.string);
    return parsed;
}

fn expectEvent(value: std.json.Value, kind: []const u8) !std.json.Value {
    try std.testing.expectEqual(@as(usize, 2), value.object.count());
    const event = value.object.get("event") orelse return error.MissingEvent;
    try std.testing.expectEqualStrings(kind, event.object.get("kind").?.string);
    return event;
}

fn newGithub() Github {
    return .{ .arena = .init(std.testing.allocator) };
}

test "PRW-scratch unreadable events settle with every outstanding committed record counted" {
    var buffer: [32]u8 = undefined;
    for ([_]watch.Lifecycle{ .open, .merged }) |lifecycle| {
        for ([_][]const u8{ "", "\x09\x00short", "\x00\x00" }) |damaged| {
            var worker: Worker = undefined;
            worker.schedule = .init(.loopback, 0);
            try std.testing.expect(worker.schedule.observed(lifecycle, null, 0, 3) == .report);
            try std.testing.expect(worker.schedule.step(.{ .reported = .delivered }) == .report);
            if (lifecycle == .open) try std.testing.expect(worker.schedule.step(.expired).end.outcome == .changed);
            var reader = std.Io.Reader.fixed(damaged);
            try std.testing.expect(worker.readPending(&reader, &buffer) == null);
            try std.testing.expectEqual(store.ActionResolutionCode.failed, worker.code);
            try std.testing.expectEqualStrings("{\"outcome\":\"resource_exhausted\",\"undelivered_events\":2}", worker.text[0..worker.text_len]);
        }
    }
}

test "PRW-scratch a refused baseline ends the Action with no partial values" {
    if (!os.supported) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const finished = try runWatch(arena.allocator(), .{ .github = &github, .scratch_limit = 1 });
    const ending = try expectOutcome(finished, "failed", "resource_exhausted");
    defer ending.deinit();
    try std.testing.expectEqual(0, finished.values.len);
}

test "PRW-scratch an exhausted history publishes the complete prefix before settling" {
    if (!os.supported) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    github.switch_after = 2;
    github.later = .{ .head = 2, .passing = 1 };
    const finished = try runWatch(arena.allocator(), .{ .github = &github, .background = true, .scratch_limit = 16 * 1024 });
    const ending = try expectOutcome(finished, "failed", "resource_exhausted");
    defer ending.deinit();
    try std.testing.expectEqual(1, finished.values.len);
    try std.testing.expect(finished.values[0].delivered);
    const value = try expectJson(std.testing.allocator, finished.values[0].text);
    defer value.deinit();
    _ = try expectEvent(value.value, "head_changed");
}

test "PRW-83 a background watch publishes each change as a value and keeps watching until the pull request merges" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    github.switch_after = 4;
    github.later = .{ .head = 2 };
    github.final_after = 8;
    github.final = .{ .head = 2, .state = "closed", .merged = true };
    const finished = try runWatch(arena, .{ .github = &github, .background = true });
    try std.testing.expectEqual(@as(usize, 1), finished.values.len);
    try std.testing.expect(finished.values[0].delivered);
    const change = try expectJson(std.testing.allocator, finished.values[0].text);
    defer change.deinit();
    try std.testing.expectEqualStrings("changed", change.value.object.get("outcome").?.string);
    try std.testing.expectEqualStrings("2222222222222222222222222222222222222222", (try expectEvent(change.value, "head_changed")).object.get("head_sha").?.string);
    const parsed = try expectOutcome(finished, "succeeded", "merged");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.count());
}

test "PRW-85 a terminal poll drains a full Action backlog in publication order" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    github.first = .{ .failed = true };
    github.switch_after = 4;
    github.later = .{ .failed = true, .passing = test_value_backlog + 2, .state = "closed", .merged = true };
    const finished = try runWatch(arena_state.allocator(), .{ .github = &github, .background = true, .drain_on_full = true });
    const final = try expectOutcome(finished, "succeeded", "merged");
    defer final.deinit();
    try std.testing.expectEqual(@as(u32, 6), github.pull_reads);
    try std.testing.expectEqual(@as(usize, test_value_backlog + 2), finished.values.len);
    try std.testing.expect(final.value.object.get("undelivered_events") == null);
    for (finished.values, 2..) |value, id| {
        try std.testing.expect(value.delivered);
        const parsed = try expectJson(std.testing.allocator, value.text);
        defer parsed.deinit();
        const event = (try expectEvent(parsed.value, "check_changed")).object;
        try std.testing.expectEqual(@as(i64, @intCast(id)), event.get("id").?.integer);
        try std.testing.expectEqualStrings("success", event.get("conclusion").?.string);
    }
}

test "PRW-88 a foreground terminal observation keeps the merge result and saves preceding events" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    github.switch_after = 4;
    github.later = .{ .passing = 2, .state = "closed", .merged = true };
    const finished = try runWatch(arena_state.allocator(), .{ .github = &github });
    const final = try expectOutcome(finished, "succeeded", "merged");
    defer final.deinit();
    try std.testing.expectEqual(@as(usize, 1), final.value.object.count());
    try std.testing.expectEqual(@as(usize, 2), finished.values.len);
    for (finished.values, 1..) |value, id| {
        try std.testing.expect(!value.delivered);
        const parsed = try expectJson(std.testing.allocator, value.text);
        defer parsed.deinit();
        const event = (try expectEvent(parsed.value, "check_changed")).object;
        try std.testing.expectEqual(@as(i64, @intCast(id)), event.get("id").?.integer);
    }
}

test "PRW-64 a foreground watch baselines then ends with the typed event, which it also saves undelivered" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    github.switch_after = 4;
    github.later = .{ .head = 2 };
    const finished = try runWatch(arena, .{ .github = &github });
    try std.testing.expectEqual(@as(usize, 1), finished.values.len);
    try std.testing.expect(!finished.values[0].delivered);
    try std.testing.expectEqualStrings(finished.text, finished.values[0].text);
    const parsed = try expectOutcome(finished, "succeeded", "changed");
    defer parsed.deinit();
    const event = (try expectEvent(parsed.value, "head_changed")).object;
    try std.testing.expectEqualStrings("2222222222222222222222222222222222222222", event.get("head_sha").?.string);
    try std.testing.expect(github.pull_reads >= 6);
    try std.testing.expectEqualStrings("auth token --hostname github.com --user alice --no-refresh\n", finished.gh_calls);
    for (finished.authorizations) |authorization| try std.testing.expectEqualStrings("Bearer token-alice", authorization);
    try std.testing.expect(std.mem.indexOf(u8, finished.text, "token") == null);
}

test "PRW-65 a passing rerun on a still failing head ends a foreground watch" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var settled = newGithub();
    defer settled.arena.deinit();
    settled.first = .{ .failed = true };
    settled.switch_after = 4;
    settled.later = .{ .failed = true, .passing = 1 };
    const checks = try runWatch(arena, .{ .github = &settled });
    const checks_parsed = try expectOutcome(checks, "succeeded", "changed");
    defer checks_parsed.deinit();
    const event = (try expectEvent(checks_parsed.value, "check_changed")).object;
    try std.testing.expectEqualStrings("check_run", event.get("source").?.string);
    try std.testing.expectEqualStrings("success", event.get("conclusion").?.string);
    try std.testing.expectEqual(@as(i64, 2), event.get("id").?.integer);
    try std.testing.expect(event.get("previous_status") == null);
}

test "PRW-66 a watch with no change ends at its deadline with a no-change outcome" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    var limits: Limits = .loopback;
    limits.deadline_ms = 2000;
    const finished = try runWatch(arena, .{ .github = &github, .limits = limits });
    const parsed = try expectOutcome(finished, "succeeded", "no_change");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.count());
    try std.testing.expectEqual(@as(usize, 0), finished.values.len);
    try std.testing.expect(github.pull_reads >= 4);
}

test "PRW-67 the account is bound when the watch starts and never replaced" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const without_account = "{\"url\":\"https://github.com/org/repo/pull/42\"}";
    var github = newGithub();
    defer github.arena.deinit();

    const several = try runWatch(arena, .{ .github = &github, .arguments = without_account, .accounts = &.{ "bob", "alice" } });
    const several_parsed = try expectOutcome(several, "succeeded", "account_required");
    defer several_parsed.deinit();
    const names = several_parsed.value.object.get("usernames").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("alice", names[0].string);
    try std.testing.expectEqualStrings("bob", names[1].string);
    try std.testing.expectEqual(@as(usize, 0), several.requests);
    try std.testing.expectEqualStrings("auth status --hostname github.com --json hosts --no-refresh\n", several.gh_calls);

    const none = try runWatch(arena, .{ .github = &github, .arguments = without_account, .accounts = &.{} });
    const none_parsed = try expectOutcome(none, "succeeded", "auth_required");
    defer none_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.requests);

    const unavailable = try runWatch(arena, .{ .github = &github, .arguments = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"carol\"}", .accounts = &.{ "alice", "bob" } });
    const unavailable_parsed = try expectOutcome(unavailable, "failed", "account_unavailable");
    defer unavailable_parsed.deinit();
    try std.testing.expectEqualStrings("auth token --hostname github.com --user carol --no-refresh\n", unavailable.gh_calls);
    try std.testing.expectEqual(@as(usize, 0), unavailable.requests);

    const missing = try runWatch(arena, .{ .github = &github, .gh = .missing });
    const missing_parsed = try expectOutcome(missing, "failed", "gh_unavailable");
    defer missing_parsed.deinit();
    const missing_discovery = try runWatch(arena, .{ .github = &github, .arguments = without_account, .gh = .missing });
    const missing_discovery_parsed = try expectOutcome(missing_discovery, "failed", "gh_unavailable");
    defer missing_discovery_parsed.deinit();
}

test "PRW-68 an inaccessible pull request under the bound account is never tried with another" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    github.pull_status = 404;
    const finished = try runWatch(arena, .{ .github = &github, .accounts = &.{ "alice", "bob" } });
    const parsed = try expectOutcome(finished, "failed", "pr_inaccessible");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("{\"outcome\":\"pr_inaccessible\"}", finished.text);
    try std.testing.expectEqualStrings("auth token --hostname github.com --user alice --no-refresh\n", finished.gh_calls);
    for (finished.authorizations) |authorization| try std.testing.expectEqualStrings("Bearer token-alice", authorization);

    var sole = newGithub();
    defer sole.arena.deinit();
    sole.pull_status = 404;
    const discovered = try runWatch(arena, .{ .github = &sole, .arguments = "{\"url\":\"https://github.com/org/repo/pull/42\"}" });
    const discovered_parsed = try expectOutcome(discovered, "failed", "pr_inaccessible");
    defer discovered_parsed.deinit();
}

test "PRW-69 repeated rate limits end the watch as rate_limited" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    github.pull_status = 429;
    const finished = try runWatch(arena, .{ .github = &github });
    const parsed = try expectOutcome(finished, "failed", "rate_limited");
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("event") == null);
    try std.testing.expect(parsed.value.object.get("retry_at").? == .null);
    try std.testing.expectEqual(@as(u32, 5), github.pull_reads);
}

test "PRW-70 a Stop cancels the watch and settles it cancelled" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    const finished = try runWatch(arena, .{ .github = &github, .ending = .stop });
    try std.testing.expectEqualStrings("cancelled", finished.code.?);
    try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", finished.text);
}

test "PRW-71 a Host that stops mid-watch releases custody and leaves the Action to recovery" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    const finished = try runWatch(arena, .{ .github = &github, .ending = .shutdown });
    try std.testing.expect(finished.code == null);
}

test "PRW-78 a closed pull request, a draft made ready and a reviews change each end a watch" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var closed = newGithub();
    defer closed.arena.deinit();
    closed.first = .{ .state = "closed" };
    const closed_run = try runWatch(arena, .{ .github = &closed });
    const closed_parsed = try expectOutcome(closed_run, "succeeded", "closed");
    defer closed_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), closed_parsed.value.object.count());

    var ready = newGithub();
    defer ready.arena.deinit();
    ready.first = .{ .draft = true };
    ready.switch_after = 4;
    ready.later = .{};
    const ready_run = try runWatch(arena, .{ .github = &ready });
    const ready_parsed = try expectOutcome(ready_run, "succeeded", "changed");
    defer ready_parsed.deinit();
    try std.testing.expectEqualStrings("open", (try expectEvent(ready_parsed.value, "lifecycle_changed")).object.get("lifecycle").?.string);

    var requested = newGithub();
    defer requested.arena.deinit();
    requested.switch_after = 4;
    requested.later = .{ .requested = true };
    const requested_run = try runWatch(arena, .{ .github = &requested });
    const requested_parsed = try expectOutcome(requested_run, "succeeded", "changed");
    defer requested_parsed.deinit();
    try std.testing.expectEqualStrings("pending", (try expectEvent(requested_parsed.value, "reviews_changed")).object.get("reviews").?.string);
}

test "PRW-79 an account that cannot be listed or is not signed in ends the watch before any request" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const without_account = "{\"url\":\"https://github.com/org/repo/pull/42\"}";
    var github = newGithub();
    defer github.arena.deinit();

    for ([_]@TypeOf(@as(Case, undefined).discovery){ .exits, .garbage }) |discovery| {
        const failed = try runWatch(arena, .{ .github = &github, .arguments = without_account, .discovery = discovery });
        const parsed = try expectOutcome(failed, "failed", "account_discovery_failed");
        defer parsed.deinit();
        try std.testing.expectEqualStrings("{\"outcome\":\"account_discovery_failed\"}", failed.text);
        try std.testing.expectEqual(@as(usize, 0), failed.requests);
    }
    const signed_out = try runWatch(arena, .{ .github = &github, .arguments = without_account, .accounts = &.{"alice:error"} });
    const signed_out_parsed = try expectOutcome(signed_out, "succeeded", "auth_required");
    defer signed_out_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), signed_out.requests);
}

test "PRW-80 a Stop while the account is still being bound settles the watch cancelled" {
    if (!os.supported) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var github = newGithub();
    defer github.arena.deinit();
    for ([_][]const u8{ "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}", "{\"url\":\"https://github.com/org/repo/pull/42\"}" }) |arguments| {
        const finished = try runWatch(arena, .{ .github = &github, .arguments = arguments, .gh_blocks = true, .ending = .stop_while_binding });
        try std.testing.expectEqualStrings("cancelled", finished.code.?);
        try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", finished.text);
        try std.testing.expectEqual(@as(usize, 0), finished.requests);
    }
}

test "PRW-81 a cancelled worker holds no Resolution and a finished one always does" {
    if (!os.supported) return error.SkipZigTest;
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var worker: Worker = .{
        .io = std.testing.io,
        .wake = undefined,
        .publisher = undefined,
        .environment = &environment,
        .gh = "/nonexistent/gh",
        .url = try .from("https://github.com/org/repo/pull/42"),
        .account = try .from("alice"),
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

test "GitHub Action describes supported events before account lookup" {
    if (!os.supported) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const result = try runWatch(memory.allocator(), .{ .github = &github, .legacy = false, .gh = .missing, .arguments = "{\"describe\":{\"event\":\"check_run\"}}" });
    try std.testing.expectEqualStrings("succeeded", result.code.?);
    try std.testing.expectEqual(0, result.requests);
    try std.testing.expectEqualStrings("", result.gh_calls);
    const parsed = try expectJson(std.testing.allocator, result.text);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("check_run", parsed.value.object.get("event").?.string);
}

test "GitHub Action resolves an already completed check even if skipped is excluded" {
    if (!os.supported) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const result = try runWatch(memory.allocator(), .{ .github = &github, .legacy = false, .arguments =
        \\{"url":"https://github.com/org/repo/runs/17","account":"alice","only":[{"event":"check_run","match":{"check_run":{"conclusion":"failure"}}}],"timeout_ms":3000}
    });
    const parsed = try expectOutcome(result, "succeeded", "completed");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("target_terminal", parsed.value.object.get("reason").?.string);
    try std.testing.expectEqualStrings("skipped", parsed.value.object.get("check_run").?.object.get("conclusion").?.string);
    try std.testing.expectEqual(0, result.values.len);
}

test "GitHub Action timeout covers discovery and credential binding" {
    if (!os.supported) return error.SkipZigTest;
    for ([_][]const u8{
        \\{"url":"https://github.com/org/repo/issues/42","timeout_ms":200}
        ,
        \\{"url":"https://github.com/org/repo/issues/42","account":"alice","timeout_ms":200}
        ,
    }) |args| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        var github = newGithub();
        defer github.arena.deinit();
        const result = try runWatch(memory.allocator(), .{ .github = &github, .legacy = false, .gh_blocks = true, .arguments = args });
        const parsed = try expectOutcome(result, "timed_out", "timed_out");
        defer parsed.deinit();
        try std.testing.expectEqual(0, result.requests);
    }
}

test "GitHub Action retries a partial outage, emits one change and resolves once" {
    if (!os.supported) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const result = try runWatch(memory.allocator(), .{ .github = &github, .legacy = false, .background = true, .arguments =
        \\{"url":"https://github.com/org/repo/runs/18","account":"alice","timeout_ms":10000}
    });
    const parsed = try expectOutcome(result, "succeeded", "completed");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("success", parsed.value.object.get("check_run").?.object.get("conclusion").?.string);
    try std.testing.expectEqual(7, github.check_reads);
    try std.testing.expectEqual(3, result.values.len);
    for (result.values, [_][]const u8{ "watch.degraded", "check_run", "watch.recovered" }) |value, expected| {
        const item = try expectJson(std.testing.allocator, value.text);
        defer item.deinit();
        try std.testing.expectEqualStrings(expected, item.value.object.get("event").?.string);
    }
}
