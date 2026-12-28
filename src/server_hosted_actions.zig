const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Lifecycle = @import("server_host.zig").Lifecycle;
const server_github_pr_watch = @import("server_github_pr_watch.zig");
const server_mcp = @import("server_mcp.zig");
const McpToolCalls = @import("server_mcp_tools.zig").Calls;
const server_read_image = @import("server_read_image.zig");
const server_timer = @import("server_timer.zig");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");

pub const HostedActions = struct {
    mcp: server_mcp.Calls = .{},
    mcp_tools: McpToolCalls = .{},
    watches: server_github_pr_watch.Calls = .{},

    const kinds = std.enums.values(std.meta.FieldEnum(HostedActions));

    pub fn init(environment: ?*const std.process.Environ.Map, fixture_origin: ?[]const u8) HostedActions {
        var self: HostedActions = .{ .watches = .{ .environment = environment } };
        self.watches.useFixtureOrigin(fixture_origin);
        return self;
    }

    pub fn any(self: *const HostedActions) bool {
        inline for (comptime std.meta.fieldNames(HostedActions)) |name| {
            if (@field(self, name).any()) return true;
        }
        return false;
    }

    pub fn contains(self: *const HostedActions, action_id: u64) bool {
        inline for (comptime std.meta.fieldNames(HostedActions)) |name| {
            if (@field(self, name).contains(action_id)) return true;
        }
        return false;
    }

    pub fn shutdown(self: *HostedActions, results: tool_result.Results) void {
        inline for (kinds) |kind| {
            switch (kind) {
                .mcp => self.mcp.shutdown(results),
                .mcp_tools => _ = self.mcp_tools.service(true),
                .watches => self.watches.shutdown(results),
            }
        }
    }
};

test "every kind keeps the Host busy" {
    var hosted: HostedActions = .{};
    try std.testing.expect(!hosted.any());
    var call: std.meta.Child(@TypeOf(hosted.mcp.entries.items)) = undefined;
    var job: std.meta.Child(std.meta.Child(@TypeOf(hosted.mcp_tools.first))) = undefined;
    var watch: [1]std.meta.Child(@TypeOf(hosted.watches.tracked.entries.items)) = undefined;
    for (std.enums.values(std.meta.FieldEnum(HostedActions))) |kind| {
        hosted = .{};
        switch (kind) {
            .mcp => hosted.mcp.entries.items = (&call)[0..1],
            .mcp_tools => hosted.mcp_tools.first = &job,
            .watches => hosted.watches.tracked.entries.items = &watch,
        }
        try std.testing.expect(hosted.any());
    }
}

const Token = @import("execution.zig").CustodyToken;
const Resolution = action_attempt.Resolution;
const Published = @import("action_publication.zig").Published;
const Image = server_read_image.Active;
const Timer = server_timer.Active;
const Watch = server_github_pr_watch.Active;

const Runner = union(enum) {
    read_image: *Image,
    timer: *Timer,
    github_pr_watch: *Watch,

    fn attempt(runner: Runner) *action_attempt.Attempt {
        return switch (runner) {
            inline else => |active| &active.attempt,
        };
    }

    fn labels(runner: Runner) action_attempt.Labels {
        return switch (runner) {
            .read_image => server_read_image.labels,
            .timer => server_timer.labels,
            .github_pr_watch => server_github_pr_watch.labels,
        };
    }

    fn destroy(runner: Runner, results: tool_result.Results) void {
        switch (runner) {
            .timer => |timer| timer.destroy(results.allocator),
            inline else => |active| active.destroy(results),
        }
    }
};

const Preparing = struct {
    token: Token,
    input: store.LaneUnit.LocalInput = undefined,
    reader: store.ContentReader = undefined,
    ticket: store.Ticket = undefined,
    bytes: [@max(@import("read_image_arguments.zig").max_argument_bytes, @import("timer_arguments.zig").max_argument_bytes, @import("github_arguments.zig").max_bytes)]u8 = undefined,

    fn launch(prep: *Preparing, runner: Runner, results: tool_result.Results, watches: *server_github_pr_watch.Calls) !?Resolution {
        const input = prep.input.forLaunch(runner.attempt().binding);
        const bytes = prep.bytes[0..@intCast(input.arguments.length)];
        switch (runner) {
            .timer => |timer| {
                const parsed = @import("timer_arguments.zig").parse(bytes) orelse return error.CorruptStore;
                try server_timer.launchTimer(timer, results.io, input, parsed, prep.ticket);
            },
            .read_image => |image| return server_read_image.startLocal(results, image, input.imageRead(), bytes, prep.ticket),
            .github_pr_watch => |active| return active.startLocal(results, watches, input, bytes, prep.ticket),
        }
        return null;
    }
};

const Call = struct {
    node: std.DoublyLinkedList.Node = .{},
    runner: Runner,
    state: union(enum) { selected: *Preparing, arguments: *Preparing, launch: *Preparing, running, resolving: Resolution },
    controls: u64 = 0,

    fn destroy(call: *Call, results: tool_result.Results) void {
        const allocator = results.allocator;
        defer allocator.destroy(call);
        switch (call.state) {
            .selected => |prep| {
                allocator.destroy(prep);
                switch (call.runner) {
                    inline else => |active| allocator.destroy(active),
                }
                return;
            },
            .arguments => |prep| {
                prep.reader.close();
                allocator.destroy(prep);
            },
            .launch => |prep| allocator.destroy(prep),
            .running, .resolving => {},
        }
        call.runner.destroy(results);
    }

    const Event = union(enum) { admitted, read, began: ?Resolution, stopped, resolved: Resolution };

    fn apply(call: *Call, event: Event) void {
        const next: @FieldType(Call, "state") = switch (event) {
            .admitted => .{ .arguments = call.state.selected },
            .read => .{ .launch = call.state.arguments },
            .began => |failure| if (failure) |value| .{ .resolving = value } else .running,
            .stopped => .{ .resolving = switch (call.runner) {
                .timer => Timer.stopped,
                .read_image => server_read_image.stopped,
                .github_pr_watch => Watch.stopped,
            } },
            .resolved => |value| .{ .resolving = value },
        };
        call.state = next;
    }

    fn stop(call: *Call, results: tool_result.Results) void {
        switch (call.state) {
            .selected => unreachable,
            .arguments => |prep| {
                prep.reader.close();
                results.allocator.destroy(prep);
            },
            .launch => |prep| results.allocator.destroy(prep),
            .running => if (call.runner == .github_pr_watch) return call.runner.github_pr_watch.stop(),
            .resolving => return,
        }
        call.apply(.stopped);
    }
};

pub const Local = struct {
    calls: std.DoublyLinkedList = .{},
    pending: ?*Call = null,

    pub fn any(local: *const Local) bool {
        return local.calls.first != null;
    }

    pub fn contains(local: *const Local, action_id: u64) bool {
        var next = local.calls.first;
        while (next) |node| : (next = node.next) {
            const call: *const Call = @fieldParentPtr("node", node);
            if (call.state != .selected and call.runner.attempt().binding.action_id == action_id) return true;
        }
        return false;
    }

    pub fn revoke(local: *Local, parts: action_attempt.Parts, results: tool_result.Results, binding: store.ActionAttemptBinding, stopped: bool) !action_attempt.Revoked {
        var next = local.calls.first;
        while (next) |node| : (next = node.next) {
            const call: *Call = @fieldParentPtr("node", node);
            if (call.state == .selected) continue;
            const attempt = call.runner.attempt();
            if (!std.meta.eql(attempt.binding, binding)) continue;
            if (stopped) {
                call.stop(results);
                return .settling;
            }
            if (!parts.custody.claimTerminalDelivery(attempt.token)) return error.DuplicateTerminalDelivery;
            local.remove(call, results);
            return .retired;
        }
        return .absent;
    }

    pub fn admit(local: *Local, comptime kind: std.meta.Tag(store.CoreWork), parts: action_attempt.Parts, results: tool_result.Results, selected: store.ReadyAction, unit: *store.LaneUnit, hosted: *HostedActions) !void {
        std.debug.assert(local.pending == null);
        const allocator = results.allocator;
        const token = parts.custody.reserve() orelse return;
        var started = false;
        defer if (!started) parts.custody.releaseUnused(token) catch unreachable;
        const call = allocator.create(Call) catch return;
        defer if (!started) allocator.destroy(call);
        const prep = allocator.create(Preparing) catch return;
        defer if (!started) allocator.destroy(prep);
        prep.* = .{ .token = token };
        const Active = std.meta.Child(@FieldType(Runner, @tagName(kind)));
        const active = allocator.create(Active) catch return;
        defer if (!started) allocator.destroy(active);
        active.* = switch (kind) {
            .read_image => .{},
            .github_pr_watch => .{ .store = parts.store },
            .timer => .{ .attempt = undefined, .sender = undefined, .message = undefined },
            else => unreachable,
        };
        const timeout = switch (kind) {
            .timer => server_timer.timeout_ms,
            .read_image => server_read_image.timeout_ms,
            .github_pr_watch => hosted.watches.limits.deadline_ms,
            else => unreachable,
        };
        started = try unit.submit(.{ .hosted_admit = .{ .selected = selected, .timeout_ms = timeout, .local = &prep.input, .faults = parts.probes.storeFaults(.attempt_admission) } });
        if (!started) return;
        call.* = .{ .runner = @unionInit(Runner, @tagName(kind), active), .state = .{ .selected = prep } };
        local.calls.append(&call.node);
        local.pending = call;
    }

    pub fn start(local: *Local, unit: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, now: std.Io.Clock.Timestamp) !bool {
        std.debug.assert(local.pending == null);
        const last = local.calls.last orelse return false;
        while (local.calls.popFirst()) |node| {
            const call: *Call = @fieldParentPtr("node", node);
            local.calls.append(node);
            if (try advance(call, unit, parts, results, now)) {
                if (!unit.idle()) local.pending = call;
                return true;
            }
            if (last == node) break;
        }
        return false;
    }

    fn advance(call: *Call, unit: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, now: std.Io.Clock.Timestamp) !bool {
        switch (call.state) {
            .selected => unreachable,
            .arguments => |prep| try unit.readArguments(&prep.reader, 0, &prep.bytes),
            .launch => |prep| switch (parts.store.ticketState(prep.ticket)) {
                .pending => return false,
                .lost, .redone => return error.StoreFenced,
                .durable => return parts.lifecycle.launchAllowed() and try check(call, parts, unit),
            },
            .running => return service(call, unit, parts, results, now),
            .resolving => |resolution| {
                const attempt = call.runner.attempt();
                try resolution.submit(unit, parts, attempt.binding, attempt.token);
            },
        }
        return true;
    }

    fn check(call: *Call, parts: action_attempt.Parts, unit: *store.LaneUnit) !bool {
        call.controls = parts.store.controlGeneration();
        return unit.submit(.{ .hosted_check = call.runner.attempt().binding });
    }

    fn service(call: *Call, unit: *store.LaneUnit, parts: action_attempt.Parts, results: tool_result.Results, now: std.Io.Clock.Timestamp) !bool {
        if (call.controls != parts.store.controlGeneration()) return check(call, parts, unit);
        const resolution = switch (call.runner) {
            .read_image => |image| server_read_image.step(image, results) orelse return true,
            .timer => |timer| switch (timer.due(now.raw.nanoseconds)) {
                .waiting => return false,
                .expired => Timer.expired,
                .tick => |key| return timer.publish(unit, key),
            },
            .github_pr_watch => |watch| blk: {
                if (try watch.publish(unit)) return true;
                break :blk watch.finished() orelse return false;
            },
        };
        call.apply(.{ .resolved = resolution });
        return true;
    }

    pub fn finish(local: *Local, unit: *store.LaneUnit, completed: *const store.LaneUnit.Result, parts: action_attempt.Parts, results: tool_result.Results, hosted: *HostedActions, draining: bool) !void {
        const call = local.pending.?;
        local.pending = null;
        const attempt = call.runner.attempt();
        switch (completed.*) {
            .hosted_admit => |answer| {
                const prep = call.state.selected;
                const attached = action_attempt.attachSettled(parts, prep.token, call.runner.labels(), answer) catch |err| {
                    local.remove(call, results);
                    return err;
                };
                attempt.* = attached orelse return local.remove(call, results);
                prep.reader.open(parts.store.locate(unit.lane, prep.input.arguments));
                call.apply(.admitted);
                const length = prep.input.arguments.reference.length;
                if (length == 0 or length > prep.bytes.len) return error.CorruptStore;
                const session = attempt.binding.session;
                prep.ticket = try parts.store.durableTicketFor(&session, false);
            },
            .arguments => |answer| {
                const prep = call.state.arguments;
                std.debug.assert(answer.reader == &prep.reader and answer.start == 0 and answer.length == prep.input.arguments.reference.length);
                try answer.result;
                prep.reader.close();
                call.apply(.read);
            },
            .hosted_check => |answer| {
                if (draining) return;
                _ = answer catch |err| {
                    if (err != error.SupersededByControl) return err;
                    call.stop(results);
                    return;
                };
                if (call.state == .launch) {
                    if (!parts.lifecycle.launchAllowed()) return;
                    const prep = call.state.launch;
                    const failure = prep.launch(call.runner, results, &hosted.watches) catch |err| {
                        if (parts.lifecycle.retryLaunch(err)) return;
                        return err;
                    };
                    results.allocator.destroy(prep);
                    call.apply(.{ .began = failure });
                }
            },
            .publish => |answer| {
                const receipt = Published.from(try answer);
                switch (call.runner) {
                    .timer => if (Timer.afterPublication(receipt)) |resolution| {
                        call.apply(.{ .resolved = resolution });
                    },
                    .github_pr_watch => |watch| watch.published(results.io, receipt),
                    .read_image => unreachable,
                }
            },
            .action => |answer| {
                std.debug.assert(std.meta.eql(attempt.binding, answer.binding));
                defer local.remove(call, results);
                if (call.state.resolving == .result) call.state.resolving.result.retained.settleRetention(if (answer.result) |settled| settled.kept else |_| false);
                _ = try answer.result;
            },
            else => unreachable,
        }
    }

    fn remove(local: *Local, call: *Call, results: tool_result.Results) void {
        local.calls.remove(&call.node);
        call.destroy(results);
    }

    pub fn shutdown(local: *Local, parts: action_attempt.Parts, results: tool_result.Results) void {
        while (local.calls.first) |node| {
            const call: *Call = @fieldParentPtr("node", node);
            if (call.state == .selected) parts.custody.releaseUnused(call.state.selected.token) catch unreachable;
            local.remove(call, results);
        }
    }
};

const TestHome = struct {
    const testing = store.testing;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const execution = @import("execution.zig");
    const retention = @import("output_retention.zig");
    const Wake = @import("DispatchWake.zig");
    const Read = @import("action_read.zig").Read;
    const reminder = "Check café.";
    const timer_launch_ns: i96 = 37;
    const timer_minutes = 1;
    const timer_period_ns = timer_minutes * std.time.ns_per_min;
    const timer_arguments = std.fmt.comptimePrint(
        \\{{"interval_minutes":{d},"message":"{s}"}}
    , .{ timer_minutes, reminder });

    tmp: std.testing.TmpDir,
    storage: store.Store,
    session: @FieldType(Read, "session"),
    selected: store.ReadyAction,
    lifecycle: Lifecycle,
    probes: @import("server_host.zig").Probes,
    records: [1]execution.CustodyRecord,
    custody: execution.CustodyPool,
    root_buffer: [@import("workspace_path.zig").max_bytes]u8,
    used: std.atomic.Value(u64),
    entries: [2]retention.Entry,
    queue: retention.Queue,
    hosted: HostedActions,
    local: Local,
    wake: Wake,
    unit: store.LaneUnit,

    fn open(self: *TestHome, engine: *const testing.Case, tool: []const u8, arguments: []const u8) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try testing.testingStoreLanes(engine, &self.storage, &self.tmp, io);
        errdefer self.storage.close() catch unreachable;
        const root = self.root_buffer[0..try self.tmp.dir.realPath(io, &self.root_buffer)];
        var config = try testing.completeConfiguration("config", "", root, "gpt-6.2-sol");
        config.configuration.tools = try .of(&.{tool});
        config.configuration.permission_mode.state = .value;
        try config.configuration.permission_mode.value.set("bypass");
        self.session = (try self.storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&self.storage, &self.tmp, "message", "input", self.session.slice(), "Run the tool.");
        const model = (try self.storage.admitNextModelAttempt(.{})).?.permit.binding;
        const encoded = try std.json.Stringify.valueAlloc(allocator, arguments, .{});
        defer allocator.free(encoded);
        try store.settleCallsForTesting(&self.storage, &self.tmp, model, "call", &.{.{
            .item_id = "item",
            .name = tool,
            .encoded_call_id = "call",
            .decoded_call_id = "call",
            .encoded_arguments = encoded[1 .. encoded.len - 1],
            .decoded_arguments = arguments,
        }});
        self.selected = switch ((try self.storage.nextCoreWork(.fromFree(1, true))).?) {
            .timer, .read_image, .github_pr_watch => |selected| selected,
            else => return error.UnexpectedTool,
        };
        self.wake = try Wake.init();
        self.unit.init(self.storage.bindTo(&model.session));
        self.lifecycle = .init(io, undefined, false, null, self.storage.launchGate());
        self.probes = .{};
        self.records = @splat(.{});
        self.custody = .initialize(&self.records);
        self.used = .init(0);
        self.entries = @splat(.{});
        self.queue = retention.Queue.initialize(io, root, .{ .used = &self.used, .limit = 1024 * 1024 }, &self.entries);
        self.hosted = .{};
        self.local = .{};
    }

    fn parts(self: *TestHome) action_attempt.Parts {
        return .{ .store = &self.storage, .lifecycle = &self.lifecycle, .probes = &self.probes, .custody = &self.custody, .background_after_ms = null };
    }

    fn results(self: *TestHome) tool_result.Results {
        return .{ .io = io, .allocator = allocator, .retention = &self.queue };
    }

    fn shutdown(self: *TestHome) void {
        _ = self.lifecycle.advance(.stopping);
        self.local.shutdown(self.parts(), self.results());
        std.debug.assert(!self.local.any() and self.custody.occupied() == 0);
    }

    fn closeStore(self: *TestHome) void {
        self.shutdown();
        self.wake.deinit();
        self.queue.cleanupAll();
        self.storage.close() catch unreachable;
    }

    fn close(self: *TestHome) void {
        self.closeStore();
        self.tmp.cleanup();
    }

    fn expectReleased(self: *TestHome) !void {
        try std.testing.expect(!self.local.any());
        try std.testing.expectEqual(0, self.custody.occupied());
    }

    fn admit(self: *TestHome, alloc: std.mem.Allocator) !void {
        var output = self.results();
        output.allocator = alloc;
        switch (self.selected.runner) {
            inline .timer, .read_image, .github_pr_watch => |runner| try self.local.admit(@field(std.meta.Tag(store.CoreWork), @tagName(runner)), self.parts(), output, self.selected, &self.unit, &self.hosted),
            else => unreachable,
        }
    }

    fn finish(self: *TestHome, output: tool_result.Results) !store.LaneUnit.Result {
        self.unit.settleForTesting();
        const completed = self.unit.completion();
        try std.testing.expectEqual(1, self.custody.occupied());
        try self.local.finish(&self.unit, &completed, self.parts(), output, &self.hosted, false);
        return completed;
    }

    fn detach(self: *TestHome) void {
        self.unit.stop();
        self.unit.detach();
    }

    fn read(self: *TestHome, after: u64, result: *Read) !void {
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.selected.action_id, .after = after }, result);
        try std.testing.expectEqual(self.selected.action_id, result.action_id);
    }

    fn expectResolution(self: *TestHome, code: []const u8) !void {
        var result: Read = undefined;
        try self.read(0, &result);
        const resolution = switch (result.status) {
            .pending => return error.MissingResolution,
            .resolved => |final| final.resolution,
            .resolved_without_window => |resolution| resolution,
        };
        try std.testing.expectEqualStrings(code, resolution.code.slice());
        if (self.selected.runner == .timer) try std.testing.expect(result.status == .resolved);
        try self.expectReleased();
    }

    fn background(self: *TestHome) !void {
        try std.testing.expect(self.storage.backgroundAction(.{ .live_action = .{ .session = self.selected.session, .action_id = self.selected.action_id } }, .{}) == .accepted);
    }

    fn expectValue(self: *TestHome, after: u64, expected_key: []const u8) !void {
        var result: Read = undefined;
        try self.read(after, &result);
        try std.testing.expectEqual(1, result.values.count);
        const value = result.values.items[0];
        try std.testing.expectEqualStrings(expected_key, value.key.slice());
        try std.testing.expectEqualStrings(reminder, result.values.bytes[value.start..][0..value.length]);
    }

    fn timerLaunchTime(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock != .awake) return io.vtable.now(userdata, clock);
        return .fromNanoseconds(timer_launch_ns);
    }

    fn admitTimer(self: *TestHome, alloc: std.mem.Allocator) !void {
        self.unit.attach(self.wake.sender());
        defer self.detach();
        try self.admit(alloc);
        var vtable = io.vtable.*;
        vtable.now = timerLaunchTime;
        var output = self.results();
        output.io.vtable = &vtable;
        try std.testing.expect(try self.drive(output, timer_launch_ns) == null);
    }

    fn advance(self: *TestHome, at_ns: i96) !?Published {
        self.unit.attach(self.wake.sender());
        defer self.detach();
        return self.drive(self.results(), at_ns);
    }

    fn drive(self: *TestHome, output: tool_result.Results, at_ns: i96) !?Published {
        const now = std.Io.Timestamp.fromNanoseconds(at_ns).withClock(.awake);
        var publication: ?Published = null;
        while (!self.unit.idle() or try self.local.start(&self.unit, self.parts(), output, now)) {
            if (self.unit.idle()) continue;
            const completed = try self.finish(output);
            if (completed == .publish) {
                try std.testing.expect(publication == null);
                publication = .from(try completed.publish);
            }
        }
        return publication;
    }

    fn startTimer(self: *TestHome, engine: *const testing.Case) !i96 {
        try self.open(engine, "timer", timer_arguments);
        errdefer self.close();
        try self.admitTimer(allocator);
        try std.testing.expect(self.local.contains(self.selected.action_id));
        try std.testing.expectEqual(1, self.custody.occupied());
        return timer_launch_ns + timer_period_ns;
    }
};

test "hosted home proves timer publications and image and watch results before returning custody" {
    const io = std.testing.io;
    const poll = @import("test_poll");
    const Case = struct { tool: []const u8, arguments: []const u8, code: []const u8, stop: bool = false };
    for ([_]Case{
        .{ .tool = "timer", .arguments = TestHome.timer_arguments, .code = "timed_out" },
        .{ .tool = "timer", .arguments = TestHome.timer_arguments, .code = "cancelled", .stop = true },
        .{ .tool = "read_image", .arguments = "{\"path\":\"pixel.png\"}", .code = "succeeded" },
        .{ .tool = "read_image", .arguments = "{\"path\":\"missing.png\"}", .code = "failed" },
        .{ .tool = "watch_github", .arguments = "{\"describe\":{\"event\":\"check_run\"}}", .code = "succeeded" },
    }) |case| {
        var home: TestHome = undefined;
        home.open(&.{ .engine = .mysql }, case.tool, case.arguments) catch |err| switch (err) {
            error.MysqlRequired => return error.SkipZigTest,
            else => return err,
        };
        defer home.close();
        try home.tmp.dir.writeFile(io, .{ .sub_path = "pixel.png", .data = @embedFile("codecs/fixtures/image-input/pixel.png") });
        {
            const unit = &home.unit;
            var held: store.LaneUnit = undefined;
            if (store.compiled_lanes > 1) {
                held.init(&home.storage.lanes()[(unit.lane.index + 1) % store.compiled_lanes]);
                held.attach(home.wake.sender());
                _ = try held.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } });
            }
            defer if (store.compiled_lanes > 1) {
                held.settleForTesting();
                held.stop();
                held.detach();
            };
            unit.attach(home.wake.sender());
            defer home.detach();
            const occupied = home.custody.reserve().?;
            try home.admit(std.testing.allocator);
            try std.testing.expect(unit.idle() and !home.local.any());
            try home.custody.releaseUnused(occupied);
            try home.admit(std.testing.allocator);
            const deadline = poll.after(io, .fromSeconds(10));
            var published = false;
            while (home.local.any()) {
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
                const now = poll.after(io, .fromSeconds(if (published) 90000 else 62));
                if (unit.idle() and !try home.local.start(unit, home.parts(), home.results(), now)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                if (unit.idle()) continue;
                const completed = try home.finish(home.results());
                if (completed == .publish) published = true;
                if (case.stop and completed == .arguments) {
                    const call: *Call = @fieldParentPtr("node", home.local.calls.first.?);
                    try std.testing.expectEqual(action_attempt.Revoked.settling, try home.local.revoke(home.parts(), home.results(), call.runner.attempt().binding, true));
                }
                try std.testing.expectEqual(completed != .action, home.local.contains(home.selected.action_id));
            }
            if (store.compiled_lanes > 1) try std.testing.expect(!held.idle());
            try std.testing.expectEqual(home.selected.runner == .timer and !case.stop, published);
        }
        try home.expectResolution(case.code);
        if (home.selected.runner == .timer and !case.stop) try home.expectValue(0, "timer/1");
    }
}

fn onMysql(comptime run: anytype) !void {
    run(&.{ .engine = .mysql }) catch |err| return if (err == error.MysqlRequired) error.SkipZigTest else err;
}

test "recurring timer holds foreground ticks, wakes background input, skips missed ticks and stops" {
    try timerPublicationsAndStop(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL holds foreground ticks, wakes background input, skips missed ticks and stops" {
    try onMysql(timerPublicationsAndStop);
}

fn timerPublicationsAndStop(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    const first_due = try home.startTimer(engine);
    defer home.close();
    try std.testing.expect(try home.advance(first_due - 1) == null);
    var read: TestHome.Read = undefined;
    try home.read(0, &read);
    try std.testing.expectEqual(0, read.values.count);
    const first_tick = try home.advance(first_due) orelse return error.MissingFirstTick;
    try std.testing.expect(first_tick == .held);
    try home.expectValue(0, "timer/1");
    try std.testing.expect(try home.storage.admitNextModelAttempt(.{}) == null);
    try home.background();
    const continuation = (try home.storage.admitNextModelAttempt(.{}) orelse return error.ExpectedContinuation).permit.binding;
    try store.testing.settleItemsForTesting(&home.storage, &home.tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
    try std.testing.expect(try home.storage.admitNextModelAttempt(.{}) == null);
    const fourth_due = first_due + 3 * TestHome.timer_period_ns;
    const later = fourth_due + 5 * std.time.ns_per_s;
    try std.testing.expect((try home.advance(later)).? == .delivered);
    try std.testing.expect(try home.advance(later) == null);
    try home.expectValue(1, "timer/4");
    try std.testing.expect(try home.storage.admitNextModelAttempt(.{}) != null);

    var stop: @import("command_input.zig").ActionStopCommand = .{ .session = home.session, .action_id = home.selected.action_id };
    try stop.key.set("timer-stop");
    try std.testing.expect(home.storage.requestActionStop(&stop, .{}) == .accepted);
    try std.testing.expect(try home.advance(later) == null);
    try home.expectResolution("cancelled");
    try home.expectValue(1, "timer/4");
}

test "recurring timer expires at 24 hours before a coincident tick" {
    try timerExpiry(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL expires at 24 hours before a coincident tick" {
    try onMysql(timerExpiry);
}

fn timerExpiry(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    const first_due = try home.startTimer(engine);
    defer home.close();
    try home.background();
    try std.testing.expect((try home.advance(first_due)).? == .delivered);
    const deadline = TestHome.timer_launch_ns + 24 * std.time.ns_per_hour;
    try std.testing.expect(try home.advance(deadline) == null);
    try home.expectResolution("timed_out");
    try home.expectValue(0, "timer/1");
    try std.testing.expect(try home.storage.nextCoreWork(.fromFree(1, true)) == null);
}

test "recurring timer keeps prior publications without rearming on recovery" {
    try timerRecovery(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL keeps prior publications without rearming on recovery" {
    try onMysql(timerRecovery);
}

fn timerRecovery(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    const first_due = try home.startTimer(engine);
    defer home.tmp.cleanup();
    {
        defer home.closeStore();
        try home.background();
        try std.testing.expect((try home.advance(first_due)).? == .delivered);
    }
    try store.testing.testingStoreLanes(engine, &home.storage, &home.tmp, TestHome.io);
    defer home.storage.close() catch unreachable;
    try std.testing.expect(try home.storage.recoverOneUncertainAction(.empty()));
    try home.expectResolution("indeterminate");
    try home.expectValue(0, "timer/1");
    try std.testing.expect(try home.storage.nextCoreWork(.fromFree(1, true)) == null);
}

test "recurring timer drops a tick at full backlog and resumes on a later interval" {
    try timerBacklog(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL drops a tick at full backlog and resumes on a later interval" {
    try onMysql(timerBacklog);
}

fn timerBacklog(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    const first_due = try home.startTimer(engine);
    defer home.close();
    try home.background();
    const capacity = store.testing.action_value_backlog_limit;
    var due = first_due;
    for (0..capacity) |_| {
        try std.testing.expect((try home.advance(due)).? == .delivered);
        due += TestHome.timer_period_ns;
    }
    try std.testing.expectEqual(Published{ .refused = .backlog_full }, (try home.advance(due)).?);
    var read: TestHome.Read = undefined;
    try home.read(capacity, &read);
    try std.testing.expectEqual(0, read.values.count);
    try std.testing.expect(try home.storage.admitNextModelAttempt(.{}) != null);
    try std.testing.expect(try home.advance(due) == null);
    try std.testing.expect((try home.advance(due + TestHome.timer_period_ns)).? == .delivered);
    var key: [32]u8 = undefined;
    try home.expectValue(capacity, try std.fmt.bufPrint(&key, "timer/{d}", .{capacity + 2}));
}

test "recurring timer retries a failed allocation without taking custody or starting its Action" {
    try timerAllocationRetry(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL retries a failed allocation without taking custody or starting its Action" {
    try onMysql(timerAllocationRetry);
}

fn timerAllocationRetry(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    try home.open(engine, "timer", TestHome.timer_arguments);
    defer home.close();
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try home.admitTimer(failing.allocator());
    try std.testing.expect(failing.has_induced_failure);
    try home.expectReleased();
    var read: TestHome.Read = undefined;
    try home.read(0, &read);
    try std.testing.expectEqual(.queued, read.status.pending);
    try home.admitTimer(std.testing.allocator);
    try std.testing.expect(home.local.contains(home.selected.action_id));
    try std.testing.expectEqual(1, home.custody.occupied());
}

test "recurring timer stays pending without diagnostics when the Host suppresses launch" {
    try timerSuppression(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL stays pending without diagnostics when the Host suppresses launch" {
    try onMysql(timerSuppression);
}

fn timerSuppression(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    try home.open(engine, "timer", TestHome.timer_arguments);
    defer home.close();
    const HostDiagnostics = @import("HostDiagnostics.zig");
    var diagnostics = try HostDiagnostics.open(TestHome.io, home.tmp.dir, HostDiagnostics.default_cap_bytes);
    defer diagnostics.close();
    home.lifecycle.attachDiagnostics(&diagnostics);
    _ = home.lifecycle.advance(.stopping);
    try home.admitTimer(std.testing.allocator);
    try std.testing.expect(try home.advance(std.math.maxInt(i96)) == null);
    home.shutdown();
    try home.expectReleased();
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(TestHome.io, "diagnostics/host-1.jsonl", .{}));
    var result: TestHome.Read = undefined;
    try home.read(0, &result);
    try std.testing.expectEqual(.attempted, result.status.pending);
    try std.testing.expectEqual(0, result.values.count);
    try std.testing.expect(!home.storage.isFenced());
}

test "recurring timer leaves out a Session whose arguments disappeared after selection" {
    try timerMissingArguments(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL leaves out a Session whose arguments disappeared after selection" {
    try onMysql(timerMissingArguments);
}

fn timerMissingArguments(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    try home.open(engine, "timer", TestHome.timer_arguments);
    defer home.close();
    try store.testing.deleteActionArguments(&home.storage, home.selected.action_id);
    try home.admitTimer(std.testing.allocator);
    try home.expectReleased();
    try std.testing.expect(home.storage.leavesOut(&home.selected.session));
    try std.testing.expect(!home.storage.isFenced() and home.lifecycle.launchAllowed());
    var result: TestHome.Read = undefined;
    try home.read(0, &result);
    try std.testing.expectEqual(.queued, result.status.pending);
}

test "recurring timer reports a failed admission commit and releases custody" {
    try timerAdmissionFailure(&.{ .engine = .sqlite });
}

test "recurring timer on MySQL reports a failed admission commit and releases custody" {
    try onMysql(timerAdmissionFailure);
}

fn timerAdmissionFailure(engine: *const store.testing.Case) !void {
    var home: TestHome = undefined;
    try home.open(engine, "timer", TestHome.timer_arguments);
    defer home.close();
    home.probes.arm(.attempt_before_commit);
    try std.testing.expectError(error.InjectedAttemptCommitFailure, home.admitTimer(std.testing.allocator));
    try home.expectReleased();
}

const ImageTest = struct {
    const io = std.testing.io;
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const multi_png = @embedFile("codecs/fixtures/image-input/pixel-multi-window.png");
    const media = @import("input_media.zig");
    const window = @import("InputCapture.zig").window_bytes;

    fn open(home: *TestHome, engine: *const store.testing.Case, bytes: ?[]const u8) !void {
        if (!@import("os/read_image_file.zig").available) return error.SkipZigTest;
        try home.open(engine, "read_image", "{\"path\":\"image.png\"}");
        errdefer home.close();
        if (bytes) |data| try home.tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = data });
    }

    fn launch(home: *TestHome, allocator: std.mem.Allocator) !*Image {
        home.unit.attach(home.wake.sender());
        defer home.detach();
        try home.admit(std.testing.allocator);
        var output = home.results();
        output.allocator = allocator;
        while (!home.unit.idle() or try home.local.start(&home.unit, home.parts(), output, .now(io, .awake))) {
            const completed = try home.finish(output);
            if (completed != .hosted_check) continue;
            const call: *Call = @fieldParentPtr("node", home.local.calls.first.?);
            if (call.state == .launch) continue;
            try std.testing.expect(home.local.contains(home.selected.action_id));
            const image = call.runner.read_image;
            try std.testing.expectError(error.DispatchPermitConsumed, home.custody.consumeLaunchAuthority(image.attempt.token, .{ .action = image.attempt.binding }, .now(io, .awake), null));
            return image;
        }
        return error.MissingImageLaunch;
    }

    fn expectReleased(home: *TestHome, baseline: u64) !void {
        try home.expectReleased();
        try std.testing.expectEqual(baseline, home.used.load(.acquire));
        try std.testing.expectEqual(0, home.queue.occupied());
    }

    fn expectSaved(home: *TestHome, code: []const u8, text: ?[]const u8) !void {
        try home.expectResolution(code);
        if (text) |expected| {
            var read: TestHome.Read = undefined;
            try home.read(0, &read);
            try std.testing.expect(read.status == .resolved and !read.status.resolved.window.more);
            try std.testing.expectEqualStrings(expected, read.status.resolved.window.text.slice());
        }
        try std.testing.expectEqual(1, try store.testing.queryU64(&home.storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{home.selected.action_id}));
        try std.testing.expect(try home.storage.nextCoreWork(.fromFree(1, true)) == null);
    }

    fn snapshots(engine: *const store.testing.Case) !void {
        const Case = enum { snapshot, background, gif, webp };
        for (std.enums.values(Case)) |case| {
            const bytes: []const u8 = switch (case) {
                .gif => media.gif_fixture,
                .webp => media.webp_fixture,
                else => png,
            };
            var home: TestHome = undefined;
            try open(&home, engine, bytes);
            defer home.close();
            _ = try launch(&home, std.testing.allocator);
            if (case == .snapshot) {
                try home.tmp.dir.rename("image.png", home.tmp.dir, "original.png", io);
                try home.tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = "replacement" });
            }
            if (case == .background) try home.background();
            try std.testing.expect(try home.advance(0) == null);
            try expectReleased(&home, 0);
            try expectSaved(&home, "succeeded", null);
            const part = try home.storage.openPublicPart(home.session.slice(), .{ .action = home.selected.action_id }, 0, 0);
            try std.testing.expectEqual(bytes.len, part.reference.length);
            var reader: store.ContentReader = undefined;
            reader.open(part);
            defer reader.close();
            var saved: [@max(png.len, media.gif_fixture.len, media.webp_fixture.len)]u8 = undefined;
            try std.testing.expectEqualSlices(u8, bytes, saved[0..try reader.read(0, &saved)]);
        }
    }

    const read_fault = blk: {
        var vtable = io.vtable.*;
        vtable.fileReadPositional = struct {
            fn read(context: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
                const attempted: *bool = @ptrCast(context.?);
                attempted.* = true;
                return error.InputOutput;
            }
        }.read;
        break :blk vtable;
    };

    fn failures(engine: *const store.testing.Case) !void {
        const Case = enum { missing, empty, oversized, invalid, animated, source_io };
        for (std.enums.values(Case)) |case| {
            var home: TestHome = undefined;
            try open(&home, engine, switch (case) {
                .missing => null,
                .empty => "",
                .invalid => "not an image",
                .animated => media.animated_webp,
                else => png,
            });
            defer home.close();
            if (case == .oversized) {
                const file = try home.tmp.dir.openFile(io, "image.png", .{ .mode = .read_write });
                defer file.close(io);
                try file.setLength(io, (media.Limits{}).max_bytes + 1);
            }
            var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
            const image = try launch(&home, switch (case) {
                .missing, .empty, .oversized => failing.allocator(),
                else => std.testing.allocator,
            });
            try std.testing.expect(!failing.has_induced_failure);
            var attempted = false;
            if (case == .source_io) image.file_source.io = .{ .userdata = &attempted, .vtable = &read_fault };
            try std.testing.expect(try home.advance(0) == null);
            try std.testing.expectEqual(case == .source_io, attempted);
            try std.testing.expect(home.lifecycle.launchAllowed());
            try expectReleased(&home, 0);
            try expectSaved(&home, "failed", switch (case) {
                .empty => "Image read failed: TruncatedImage.",
                .oversized => "Image read failed: ImageResourceLimit.",
                .animated => "Image read failed: animated images are not supported.",
                .source_io => "Image read failed: InputOutput.",
                else => null,
            });
        }
    }

    fn stoppedOrFull(engine: *const store.testing.Case) !void {
        const Case = enum { stop, stop_between_reads, payload_capacity, index_capacity };
        for (std.enums.values(Case)) |case| {
            var home: TestHome = undefined;
            const multiple = case == .payload_capacity or case == .stop_between_reads;
            try open(&home, engine, if (multiple) multi_png else png);
            defer home.close();
            const baseline = 17;
            home.used.store(baseline, .release);
            home.queue.budget.limit = baseline + switch (case) {
                .payload_capacity => window + 1,
                .index_capacity => png.len + @import("input_parts.zig").Record.byte_length - 1,
                else => multi_png.len + @import("input_parts.zig").Record.byte_length,
            };
            const image = try launch(&home, std.testing.allocator);
            if (multiple) {
                home.unit.attach(home.wake.sender());
                defer home.detach();
                try std.testing.expect(try home.local.start(&home.unit, home.parts(), home.results(), .now(io, .awake)));
                try std.testing.expect(home.unit.idle() and home.local.contains(home.selected.action_id));
                try std.testing.expectEqual(window, image.file_source.offset);
                try std.testing.expectEqual(baseline + window, home.used.load(.acquire));
            }
            var attempted = false;
            const stopped = case == .stop or case == .stop_between_reads;
            if (stopped) {
                var stop = try store.testingCompleteSessionStop("image-stop", home.session.slice());
                try std.testing.expect(home.storage.stopSession(&stop, .{}) == .accepted);
                image.file_source.io = .{ .userdata = &attempted, .vtable = &read_fault };
            }
            try std.testing.expect(try home.advance(0) == null);
            try std.testing.expect(!attempted);
            try expectReleased(&home, baseline);
            try std.testing.expect(home.lifecycle.launchAllowed() and !home.storage.isFenced());
            if (stopped) {
                try expectSaved(&home, "cancelled", null);
            } else {
                try expectSaved(&home, "storage_failed", @import("result_fault.zig").storage_failed_text);
                try std.testing.expect(!try home.storage.recoverOneUncertainAction(.empty()));
            }
        }
    }

    fn recovery(engine: *const store.testing.Case) !void {
        const Case = enum { result_allocation, capture, seal, publication, shutdown };
        for (std.enums.values(Case)) |case| {
            var home: TestHome = undefined;
            try open(&home, engine, png);
            defer home.tmp.cleanup();
            {
                defer home.closeStore();
                var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
                const image = try launch(&home, if (case == .result_allocation) failing.allocator() else std.testing.allocator);
                var vtable = io.vtable.*;
                switch (case) {
                    .result_allocation => try std.testing.expect(failing.has_induced_failure),
                    .capture => {
                        vtable.fileWritePositional = struct {
                            fn write(_: ?*anyopaque, _: std.Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) std.Io.File.WritePositionalError!usize {
                                return error.InputOutput;
                            }
                        }.write;
                        image.result.?.capture.?.io.vtable = &vtable;
                    },
                    .seal => {
                        vtable.fileLength = struct {
                            fn length(_: ?*anyopaque, _: std.Io.File) std.Io.File.LengthError!u64 {
                                return 0;
                            }
                        }.length;
                        image.result.?.capture.?.io.vtable = &vtable;
                    },
                    .publication => home.probes.arm(.result_before_commit),
                    .shutdown => {},
                }
                if (case == .publication) {
                    try std.testing.expectError(error.InjectedCommitFailure, home.advance(0));
                    try std.testing.expect(home.storage.isFenced());
                    try expectReleased(&home, 0);
                } else if (case != .shutdown) {
                    try std.testing.expectError(error.StoreFenced, home.advance(0));
                }
                if (case != .shutdown) try std.testing.expect(!home.lifecycle.launchAllowed());
                home.shutdown();
                try expectReleased(&home, 0);
                try home.tmp.dir.deleteFile(io, "image.png");
            }
            try store.testing.testingStoreLanes(engine, &home.storage, &home.tmp, io);
            defer home.storage.close() catch unreachable;
            var read: TestHome.Read = undefined;
            try home.read(0, &read);
            try std.testing.expectEqual(.attempted, read.status.pending);
            try std.testing.expect(try home.storage.recoverOneUncertainAction(.empty()));
            try expectSaved(&home, "indeterminate", null);
        }
    }
};

test "read_image saves the opened still image in the foreground and background" {
    try ImageTest.snapshots(&.{ .engine = .sqlite });
}

test "read_image on MySQL saves the opened still image in the foreground and background" {
    try onMysql(ImageTest.snapshots);
}

test "read_image checks size before result allocation and explains unusable images" {
    try ImageTest.failures(&.{ .engine = .sqlite });
}

test "read_image on MySQL checks size before result allocation and explains unusable images" {
    try onMysql(ImageTest.failures);
}

test "read_image releases scratch and custody on stop between reads or payload and index exhaustion" {
    try ImageTest.stoppedOrFull(&.{ .engine = .sqlite });
}

test "read_image on MySQL releases scratch and custody on stop between reads or payload and index exhaustion" {
    try onMysql(ImageTest.stoppedOrFull);
}

test "read_image recovers an unfinished attempt without reopening the source after a fence or shutdown" {
    try ImageTest.recovery(&.{ .engine = .sqlite });
}

test "read_image on MySQL recovers an unfinished attempt without reopening the source after a fence or shutdown" {
    try onMysql(ImageTest.recovery);
}
