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
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;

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

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;
const http = @import("http");
const os = @import("os");

const Github = struct {
    arena: std.heap.ArenaAllocator,
    pull_reads: u32 = 0,
    check_reads: u32 = 0,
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
            peer.respond(stream, 503, "{}");
        } else peer.respond(stream, 404, "{}");
    }
};

const Case = struct {
    arguments: []const u8 = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}",
    accounts: []const []const u8 = &.{"alice"},
    limits: Limits = .loopback,
    gh: enum { installed, missing } = .installed,
    discovery: enum { listed, exits, garbage } = .listed,
    gh_blocks: bool = false,
    scratch_limit: u64 = 1024 * 1024,
    ending: enum { natural, stop, stop_while_binding, shutdown } = .natural,
    background: bool = false,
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

    if (case.background) try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = selected.session, .action_id = selected.action_id } }, .{}) == .accepted);
    try std.testing.expectEqual(Admission.retry_later, calls.admit(parts, results, selected));
    try std.testing.expectEqual(@as(usize, 1), parts.custody.occupied());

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
        _ = calls.service(results);
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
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
    reader.open(try storage.openContent(storage.bind(), reference));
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

fn newGithub() Github {
    return .{ .arena = .init(std.testing.allocator) };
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

test "GitHub Action describes supported events before account lookup" {
    if (!os.supported) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const result = try runWatch(memory.allocator(), .{ .github = &github, .gh = .missing, .arguments = "{\"describe\":{\"event\":\"check_run\"}}" });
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
    const result = try runWatch(memory.allocator(), .{ .github = &github, .arguments =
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
        const result = try runWatch(memory.allocator(), .{ .github = &github, .gh_blocks = true, .arguments = args });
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
    const result = try runWatch(memory.allocator(), .{ .github = &github, .background = true, .arguments =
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

test "GitHub Action releases scratch after a refused baseline without publication" {
    if (!os.supported) return error.SkipZigTest;
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var github = newGithub();
    defer github.arena.deinit();
    const result = try runWatch(memory.allocator(), .{ .github = &github, .scratch_limit = 1, .background = true, .arguments =
        \\{"url":"https://github.com/org/repo/runs/18","account":"alice","timeout_ms":10000}
    });
    const parsed = try expectOutcome(result, "failed", "resource_exhausted");
    defer parsed.deinit();
    try std.testing.expectEqual(0, result.values.len);
}

test "hosted home returns each watch receipt and closes a pending publication on shutdown" {
    if (!os.supported) return error.SkipZigTest;
    const poll = @import("test_poll");
    const io = std.testing.io;
    var lifecycle: server_host.Lifecycle = .init(io, undefined, false, null, null);
    var loan: Publication = .{};
    var worker: Worker = .{
        .io = io,
        .wake = &lifecycle,
        .scratch = undefined,
        .publisher = .{ .home = &loan },
        .environment = null,
        .gh = "gh",
        .request = .{},
        .deadline = poll.after(io, .fromSeconds(10)),
        .origin = null,
    };
    const Producer = struct {
        fn publish(w: *Worker, answers: *[2]anyerror!bool) void {
            for (answers) |*answer| answer.* = w.publish("change");
        }
    };
    var answers: [2]anyerror!bool = undefined;
    {
        const thread = try signal_stack.spawn(.{}, Producer.publish, .{ &worker, &answers });
        defer thread.join();
        defer loan.close(io);
        try poll.waitUntil(io, worker.deadline, &loan, Publication.pending);
        try std.testing.expectEqualStrings("change-1", loan.key);
        try std.testing.expectEqualStrings("change", loan.bytes);
        loan.answer(io, .{ .held = .{ .action_id = 1, .ordinal = 1, .admission_id = null, .replayed = false } });
        try poll.waitUntil(io, worker.deadline, &loan, Publication.pending);
        try std.testing.expectEqualStrings("change-2", loan.key);
    }
    try std.testing.expect(try answers[0]);
    try std.testing.expectError(error.Cancelled, answers[1]);
    try std.testing.expectEqual(1, worker.reports);
}
