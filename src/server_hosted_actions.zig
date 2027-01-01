const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Lifecycle = @import("server_host.zig").Lifecycle;
const server_github_pr_watch = @import("server_github_pr_watch.zig");
const server_read_image = @import("server_read_image.zig");
const server_timer = @import("server_timer.zig");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");

const Token = @import("execution.zig").CustodyToken;
const Resolution = action_attempt.Resolution;
const Published = @import("action_publication.zig").Published;
const Image = server_read_image.Active;
const Timer = server_timer.Active;
const Watch = server_github_pr_watch.Active;

const management = @import("server_mcp_tools.zig");
const Kind = std.meta.Tag(Runner);

const Runner = union(enum) {
    management: *management.Worker,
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
            .management => management.labels,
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

const Arguments = struct {
    input: store.LaneUnit.LocalInput = undefined,
    reader: store.ContentReader = undefined,
    bytes: [@max(@import("read_image_arguments.zig").max_argument_bytes, @import("timer_arguments.zig").max_argument_bytes, @import("github_arguments.zig").max_bytes)]u8 = undefined,

    fn launch(prep: *Arguments, runner: Runner, results: tool_result.Results, watch_config: *const server_github_pr_watch.Config, ticket: store.Ticket) !?Resolution {
        const input = prep.input.forLaunch(runner.attempt().binding);
        const bytes = prep.bytes[0..@intCast(input.arguments.length)];
        switch (runner) {
            .management => unreachable,
            .timer => |timer| {
                const parsed = @import("timer_arguments.zig").parse(bytes) orelse return error.CorruptStore;
                try server_timer.launchTimer(timer, results.io, input, parsed, ticket);
            },
            .read_image => |image| return server_read_image.startLocal(results, image, input.imageRead(), bytes, ticket),
            .github_pr_watch => |active| return active.startLocal(results, watch_config, input, bytes, ticket),
        }
        return null;
    }
};

const Call = struct {
    node: std.DoublyLinkedList.Node = .{},
    runner: Runner,
    state: union(enum) { selected: Token, arguments, launch, running, resolving: Resolution },
    ticket: store.Ticket = undefined,
    read: ?*Arguments,
    controls: u64 = 0,

    fn releaseArguments(call: *Call, allocator: std.mem.Allocator) void {
        const read = call.read orelse return;
        if (call.state == .arguments) read.reader.close();
        allocator.destroy(read);
        call.read = null;
    }

    fn destroy(call: *Call, results: tool_result.Results) void {
        const allocator = results.allocator;
        defer allocator.destroy(call);
        call.releaseArguments(allocator);
        if (call.state == .selected) {
            if (call.runner == .management) call.runner.management.arena.deinit();
            switch (call.runner) {
                inline else => |active| allocator.destroy(active),
            }
            return;
        }
        call.runner.destroy(results);
    }

    fn launch(call: *Call, results: tool_result.Results, watch_config: *const server_github_pr_watch.Config) !?Resolution {
        return switch (call.runner) {
            .management => |worker| worker.launch(results.io, call.ticket),
            else => call.read.?.launch(call.runner, results, watch_config, call.ticket),
        };
    }

    const Event = union(enum) { admitted, read, began: ?Resolution, stopped, resolved: Resolution };

    fn apply(call: *Call, event: Event) void {
        const next: @FieldType(Call, "state") = switch (event) {
            .admitted => if (call.read == null) .launch else .arguments,
            .read => .launch,
            .began => |failure| if (failure) |value| .{ .resolving = value } else .running,
            .stopped => .{ .resolving = switch (call.runner) {
                .management => management.Worker.stopped,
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
            .arguments, .launch => call.releaseArguments(results.allocator),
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
            if (call.runner == .management and attempt.stage == .began) return .retired;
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

    pub fn manage(local: *Local, parts: action_attempt.Parts, results: tool_result.Results, unit: *store.LaneUnit, manager: ?*@import("mcp_management.zig").Manager, input: *const store.CoreActionInput, arguments: []const u8) !void {
        const selected: store.ReadyAction = .{ .session = input.binding.session, .action_id = input.binding.action_id, .runner = .core };
        if (manager == null or arguments.len != input.arguments.reference.length) {
            const text = if (manager == null) "MCP management is unavailable on this Host." else "MCP arguments exceed the settings document size limit.";
            _ = try unit.submit(.{ .mcp_refuse = .{ .input = .{ .selected = selected, .code = .spawn_failed, .text = text }, .faults = parts.probes.storeFaults(.action_result) } });
            return;
        }
        return local.admitRunner(.management, parts, results, selected, unit, .{ .manager = manager.?, .list = input.tool == .list_mcp_servers, .arguments = arguments });
    }

    pub fn admit(local: *Local, comptime kind: std.meta.Tag(store.CoreWork), parts: action_attempt.Parts, results: tool_result.Results, selected: store.ReadyAction, unit: *store.LaneUnit, watch_config: *const server_github_pr_watch.Config) !void {
        return local.admitRunner(@field(Kind, @tagName(kind)), parts, results, selected, unit, watch_config);
    }

    fn admitRunner(local: *Local, comptime kind: Kind, parts: action_attempt.Parts, results: tool_result.Results, selected: store.ReadyAction, unit: *store.LaneUnit, config: if (kind == .management) management.Input else *const server_github_pr_watch.Config) !void {
        std.debug.assert(local.pending == null);
        const allocator = results.allocator;
        const token = parts.custody.reserve() orelse return;
        var started = false;
        defer if (!started) parts.custody.releaseUnused(token) catch unreachable;
        const call = allocator.create(Call) catch return;
        defer if (!started) allocator.destroy(call);
        const read: ?*Arguments = if (kind == .management) null else allocator.create(Arguments) catch return;
        defer if (!started) if (read) |args| allocator.destroy(args);
        const Active = std.meta.Child(@FieldType(Runner, @tagName(kind)));
        const active = allocator.create(Active) catch return;
        defer if (!started) allocator.destroy(active);
        active.* = switch (kind) {
            .read_image, .github_pr_watch => .{},
            .timer => .{ .attempt = undefined, .sender = undefined, .message = undefined },
            .management => try .init(allocator, config),
        };
        defer if (kind == .management and !started) active.arena.deinit();
        const timeout = switch (kind) {
            .timer => server_timer.timeout_ms,
            .read_image => server_read_image.timeout_ms,
            .github_pr_watch => config.limits.deadline_ms,
            .management => 300_000,
        };
        started = try unit.submit(.{ .hosted_admit = .{ .selected = selected, .timeout_ms = timeout, .local = if (read) |args| &args.input else null, .faults = parts.probes.storeFaults(.attempt_admission) } });
        if (!started) return;
        call.* = .{ .runner = @unionInit(Runner, @tagName(kind), active), .state = .{ .selected = token }, .read = read };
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
            .arguments => try unit.readArguments(&call.read.?.reader, 0, &call.read.?.bytes),
            .launch => switch (parts.store.ticketState(call.ticket)) {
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
        if (call.runner != .management and call.controls != parts.store.controlGeneration()) return check(call, parts, unit);
        const resolution = switch (call.runner) {
            .management => |worker| worker.ready() orelse return false,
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

    pub fn finish(local: *Local, unit: *store.LaneUnit, completed: *const store.LaneUnit.Result, parts: action_attempt.Parts, results: tool_result.Results, watch_config: *const server_github_pr_watch.Config, draining: bool) !void {
        const call = local.pending.?;
        local.pending = null;
        const attempt = call.runner.attempt();
        switch (completed.*) {
            .hosted_admit => |answer| {
                var admission = parts;
                if (call.runner == .management) admission.background_after_ms = null;
                const attached = action_attempt.attachSettled(admission, call.state.selected, call.runner.labels(), answer) catch |err| {
                    local.remove(call, results);
                    return err;
                };
                attempt.* = attached orelse return local.remove(call, results);
                call.apply(.admitted);
                if (call.read) |prep| {
                    prep.reader.open(parts.store.locate(unit.lane, prep.input.arguments));
                    const length = prep.input.arguments.reference.length;
                    if (length == 0 or length > prep.bytes.len) return error.CorruptStore;
                }
                const session = attempt.binding.session;
                call.ticket = try parts.store.durableTicketFor(&session, false);
            },
            .arguments => |answer| {
                const prep = call.read.?;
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
                    const failure = call.launch(results, watch_config) catch |err| {
                        if (parts.lifecycle.retryLaunch(err)) return;
                        return err;
                    };
                    call.releaseArguments(results.allocator);
                    call.apply(.{ .began = failure });
                    if (failure == null) try attempt.acknowledge(unit);
                }
            },
            .publish => |answer| {
                const receipt = Published.from(try answer);
                switch (call.runner) {
                    .timer => if (Timer.afterPublication(receipt)) |resolution| {
                        call.apply(.{ .resolved = resolution });
                    },
                    .github_pr_watch => |watch| watch.published(results.io, receipt),
                    .management, .read_image => unreachable,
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
            if (call.state == .selected) parts.custody.releaseUnused(call.state.selected) catch unreachable;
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
    watch_config: server_github_pr_watch.Config,
    local: Local,
    wake: Wake,
    unit: store.LaneUnit,

    fn open(self: *TestHome, engine: *const testing.Case, tool: []const u8, json_or_image_name: []const u8) !void {
        return self.openWithMode(engine, tool, json_or_image_name, .bypass);
    }

    const Mode = enum { ask, bypass };

    fn openWithMode(self: *TestHome, engine: *const testing.Case, tool: []const u8, json_or_image_name: []const u8, mode: Mode) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try testing.testingStoreLanes(engine, &self.storage, &self.tmp, io);
        errdefer self.storage.close() catch unreachable;
        const root = self.root_buffer[0..try self.tmp.dir.realPath(io, &self.root_buffer)];
        var config = try testing.completeConfiguration("config", "", root, "gpt-6.2-sol");
        config.configuration.tools = try .of(&.{tool});
        config.configuration.permission_mode.state = .value;
        try config.configuration.permission_mode.value.set(@tagName(mode));
        self.session = (try self.storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&self.storage, &self.tmp, "message", "input", self.session.slice(), "Run the tool.");
        const model = (try self.storage.admitNextModelAttempt(.{})).?.permit.binding;
        const image_arguments = if (std.mem.eql(u8, tool, "read_image")) image: {
            const path = try std.fs.path.join(allocator, &.{ root, json_or_image_name });
            defer allocator.free(path);
            break :image try std.json.Stringify.valueAlloc(allocator, .{ .path = path }, .{});
        } else null;
        defer if (image_arguments) |json| allocator.free(json);
        const arguments = image_arguments orelse json_or_image_name;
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
        if (mode == .ask) {
            var allow: @import("protocol.zig").PermissionDecisionCommand = .{
                .session = self.session,
                .action_id = try testing.queryU64(&self.storage, "SELECT action_id FROM action_operation WHERE authorized=0", .{}),
                .decision = .allow_once,
            };
            try allow.key.set("allow-hosted");
            try std.testing.expect(self.storage.decidePermission(&allow, .{}) == .accepted);
        }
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
        self.watch_config = .{};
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
            inline .timer, .read_image, .github_pr_watch => |runner| try self.local.admit(@field(std.meta.Tag(store.CoreWork), @tagName(runner)), self.parts(), output, self.selected, &self.unit, &self.watch_config),
            else => unreachable,
        }
    }

    fn finish(self: *TestHome, output: tool_result.Results) !store.LaneUnit.Result {
        self.unit.settleForTesting();
        const completed = self.unit.completion();
        try std.testing.expectEqual(1, self.custody.occupied());
        try self.local.finish(&self.unit, &completed, self.parts(), output, &self.watch_config, false);
        if (!self.unit.idle()) {
            self.unit.settleForTesting();
            try self.unit.completion().handoff;
        }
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

    fn launch(home: *TestHome, result_allocator: std.mem.Allocator) !Runner {
        home.unit.attach(home.wake.sender());
        defer home.detach();
        try home.admit(std.testing.allocator);
        var output = home.results();
        output.allocator = result_allocator;
        while (!home.unit.idle() or try home.local.start(&home.unit, home.parts(), output, .now(io, .awake))) {
            const completed = try home.finish(output);
            if (completed != .hosted_check) continue;
            const call: *Call = @fieldParentPtr("node", home.local.calls.first.?);
            if (call.state == .launch) continue;
            try std.testing.expect(home.local.contains(home.selected.action_id));
            try home.admit(std.testing.allocator);
            try std.testing.expect(home.unit.idle());
            try std.testing.expectEqual(1, home.custody.occupied());
            const attempt = call.runner.attempt();
            try std.testing.expectError(error.DispatchPermitConsumed, home.custody.consumeLaunchAuthority(attempt.token, .{ .action = attempt.binding }, .now(io, .awake), null));
            return call.runner;
        }
        return error.MissingLocalLaunch;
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
        .{ .tool = "read_image", .arguments = "pixel.png", .code = "succeeded" },
        .{ .tool = "read_image", .arguments = "missing.png", .code = "failed" },
        .{ .tool = "watch_github", .arguments = "{\"describe\":{\"event\":\"check_run\"}}", .code = "succeeded" },
    }) |case| for ([_]TestHome.Mode{ .bypass, .ask }) |mode| {
        var home: TestHome = undefined;
        home.openWithMode(&.{ .engine = .mysql }, case.tool, case.arguments, mode) catch |err| switch (err) {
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
    };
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
    try store.testing.recoverOnRestart(&home.storage);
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
        try home.open(engine, "read_image", "image.png");
        errdefer home.close();
        if (bytes) |data| try home.tmp.dir.writeFile(io, .{ .sub_path = "image.png", .data = data });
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
            _ = try home.launch(std.testing.allocator);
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
            const image = (try home.launch(switch (case) {
                .missing, .empty, .oversized => failing.allocator(),
                else => std.testing.allocator,
            })).read_image;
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
            const image = (try home.launch(std.testing.allocator)).read_image;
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
                try store.testing.recoverOnRestart(&home.storage);
                try expectSaved(&home, "storage_failed", @import("result_fault.zig").storage_failed_text);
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
                const image = (try home.launch(if (case == .result_allocation) failing.allocator() else std.testing.allocator)).read_image;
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
            try store.testing.recoverOnRestart(&home.storage);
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

const WatchTest = struct {
    const io = std.testing.io;
    const http = @import("http");
    const poll = @import("test_poll");

    const Github = struct {
        arena: std.mem.Allocator,
        pull_reads: u32 = 0,
        check_reads: u32 = 0,
        fn handle(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
            const self: *Github = @ptrCast(@alignCast(peer.options.context.?));
            const path = stream.path.items;
            const authorization = stream.authorization.items;
            const login = if (std.mem.startsWith(u8, authorization, "Bearer token-")) authorization["Bearer token-".len..] else "";
            const allocator = self.arena;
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
        gh: enum { installed, missing } = .installed,
        discovery: enum { listed, exits, garbage } = .listed,
        gh_blocks: bool = false,
        scratch_limit: u64 = 1024 * 1024,
        ending: enum { natural, stop, stop_while_binding, shutdown, stop_pending, shutdown_pending } = .natural,
        background: bool = false,
    };

    const Finished = struct {
        code: []const u8,
        text: []const u8,
        gh_calls: []const u8,
        requests: usize,
        check_reads: u32,
        values: []const []const u8,
    };

    fn installGh(dir: std.Io.Dir, arena: std.mem.Allocator, case: Case) !void {
        try dir.createDir(io, "bin", .default_dir);
        try dir.createDir(io, "empty", .default_dir);
        var accounts_file: std.ArrayList(u8) = .empty;
        for (case.accounts) |name| try accounts_file.print(arena, "{s}\n", .{name});
        try dir.writeFile(io, .{ .sub_path = "bin/accounts", .data = accounts_file.items });
        try dir.writeFile(io, .{ .sub_path = "bin/gh", .flags = .{ .permissions = .fromMode(0o700) }, .data =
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
            .exits => try dir.writeFile(io, .{ .sub_path = "bin/status-exits", .data = "" }),
            .garbage => try dir.writeFile(io, .{ .sub_path = "bin/status-garbage", .data = "" }),
        }
        if (case.gh_blocks) try dir.writeFile(io, .{ .sub_path = "bin/blocks", .data = "" });
    }

    const Driver = struct {
        home: *TestHome,
        peer: *http.testing.Peer,
        github: *Github,
        case: Case,
        receipts: usize = 0,

        fn ready(self: *Driver) !bool {
            try self.peer.pump();
            switch (self.case.ending) {
                .natural => unreachable,
                .stop, .shutdown => return self.github.pull_reads >= 2,
                .stop_while_binding => {
                    self.home.tmp.dir.access(io, "bin/calls.log", .{}) catch |err| return if (err == error.FileNotFound) false else err;
                    return true;
                },
                .stop_pending, .shutdown_pending => {
                    const call: *Call = @fieldParentPtr("node", self.home.local.calls.first.?);
                    return call.runner.github_pr_watch.worker.loan.pending();
                },
            }
        }

        fn progress(self: *Driver) !bool {
            try self.peer.pump();
            const home = self.home;
            if (!try home.local.start(&home.unit, home.parts(), home.results(), .now(io, .awake))) return false;
            if (home.unit.idle()) return false;
            const completed = try home.finish(home.results());
            if (completed == .publish) switch (try completed.publish) {
                .accepted => |receipt| {
                    self.receipts += 1;
                    try std.testing.expectEqual(home.selected.action_id, receipt.action_id);
                    try std.testing.expectEqual(self.receipts, receipt.ordinal);
                    try std.testing.expectEqual(self.case.background, receipt.admission_id != null);
                    try std.testing.expect(!receipt.replayed);
                },
                .refused => |reason| try std.testing.expect(self.case.ending == .stop_pending and reason == .stopped),
            };
            return !home.local.any();
        }

        fn drive(self: *Driver) !void {
            const home = self.home;
            _ = try home.launch(std.testing.allocator);
            if (self.case.background) try home.background();
            const deadline = poll.after(io, .fromSeconds(20));
            if (self.case.ending != .natural) try poll.waitUntil(io, deadline, self, ready);
            if (self.case.ending == .stop_pending or self.case.ending == .shutdown_pending) {
                try std.testing.expect((try home.advance(0)).? == .delivered);
                self.receipts += 1;
                try poll.waitUntil(io, deadline, self, ready);
                try std.testing.expect(home.used.load(.acquire) != 0);
            }
            switch (self.case.ending) {
                .natural => {},
                .stop, .stop_while_binding, .stop_pending => {
                    var stop = try store.testingCompleteSessionStop("watch-stop", home.session.slice());
                    try std.testing.expect(home.storage.stopSession(&stop, .{}) == .accepted);
                },
                .shutdown, .shutdown_pending => return home.shutdown(),
            }
            home.unit.attach(home.wake.sender());
            defer home.detach();
            try poll.waitUntil(io, deadline, self, progress);
        }
    };

    fn run(engine: *const store.testing.Case, arena: std.mem.Allocator, case: Case) !Finished {
        if (!@import("os").supported) return error.SkipZigTest;
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        var github: Github = .{ .arena = arena };
        var peer = try http.testing.Peer.start(std.testing.allocator, .{ .context = &github, .on_request = Github.handle });
        defer peer.stop();
        var home: TestHome = undefined;
        try home.open(engine, "watch_github", case.arguments);
        defer home.tmp.cleanup();
        var driver: Driver = .{ .home = &home, .peer = peer, .github = &github, .case = case };
        var read: TestHome.Read = undefined;
        {
            defer home.closeStore();
            const root = home.queue.scratch_path;
            try installGh(home.tmp.dir, arena, case);
            try environment.put("PATH", "/usr/bin:/bin");
            try environment.put("HOME", root);
            const origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{peer.port});
            home.watch_config = .init(&environment, origin);
            home.watch_config.gh = try std.fmt.allocPrint(arena, "{s}/{s}/gh", .{ root, if (case.gh == .installed) "bin" else "empty" });
            home.queue.budget.limit = case.scratch_limit;
            try driver.drive();
            try home.expectReleased();
            try std.testing.expectEqual(0, home.used.load(.acquire));
            try std.testing.expectEqual(0, home.queue.occupied());
            try home.read(0, &read);
            try std.testing.expectEqual(1, try store.testing.queryU64(&home.storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{home.selected.action_id}));
            try std.testing.expect(try home.storage.nextCoreWork(.fromFree(1, true)) == null);
        }
        if (case.ending == .shutdown or case.ending == .shutdown_pending) {
            try std.testing.expectEqual(.attempted, read.status.pending);
            try store.testing.testingStoreLanes(engine, &home.storage, &home.tmp, io);
            defer home.storage.close() catch unreachable;
            try store.testing.recoverOnRestart(&home.storage);
            try home.read(0, &read);
            try std.testing.expectEqualStrings("indeterminate", read.status.resolved.resolution.code.slice());
            try std.testing.expect(try home.storage.nextCoreWork(.fromFree(1, true)) == null);
        }
        try std.testing.expect(read.status == .resolved and !read.status.resolved.window.more);
        try std.testing.expect(!read.values.more);
        try std.testing.expectEqual(driver.receipts, read.values.count);
        const values = try arena.alloc([]const u8, read.values.count);
        for (values, read.values.items[0..read.values.count], 1..) |*text, value, ordinal| {
            var key: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&key, "change-{d}", .{ordinal}), value.key.slice());
            text.* = try arena.dupe(u8, read.values.bytes[value.start..][0..value.length]);
        }
        const gh_calls: []const u8 = home.tmp.dir.readFileAlloc(io, "bin/calls.log", arena, .limited(4096)) catch |err| if (err == error.FileNotFound) "" else return err;
        for (peer.streams.items) |stream| try std.testing.expectEqualStrings("Bearer token-alice", stream.authorization.items);
        return .{
            .code = try arena.dupe(u8, read.status.resolved.resolution.code.slice()),
            .text = try arena.dupe(u8, read.status.resolved.window.text.slice()),
            .gh_calls = gh_calls,
            .requests = peer.streams.items.len,
            .check_reads = github.check_reads,
            .values = values,
        };
    }

    fn expectJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
        return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    }

    fn expectOutcome(finished: Finished, code: []const u8, outcome: []const u8) !std.json.Parsed(std.json.Value) {
        try std.testing.expectEqualStrings(code, finished.code);
        const parsed = try expectJson(std.testing.allocator, finished.text);
        errdefer parsed.deinit();
        try std.testing.expectEqualStrings(outcome, parsed.value.object.get("outcome").?.string);
        return parsed;
    }

    const check_run =
        \\{"url":"https://github.com/org/repo/runs/18","account":"alice","timeout_ms":10000}
    ;

    fn accounts(engine: *const store.testing.Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const without_account = "{\"url\":\"https://github.com/org/repo/pull/42\"}";

        const several = try run(engine, arena, .{ .arguments = without_account, .accounts = &.{ "bob", "alice" } });
        const several_parsed = try expectOutcome(several, "succeeded", "account_required");
        defer several_parsed.deinit();
        const names = several_parsed.value.object.get("usernames").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), names.len);
        try std.testing.expectEqualStrings("alice", names[0].string);
        try std.testing.expectEqualStrings("bob", names[1].string);
        try std.testing.expectEqual(@as(usize, 0), several.requests);
        try std.testing.expectEqualStrings("auth status --hostname github.com --json hosts --no-refresh\n", several.gh_calls);

        const none = try run(engine, arena, .{ .arguments = without_account, .accounts = &.{} });
        const none_parsed = try expectOutcome(none, "succeeded", "auth_required");
        defer none_parsed.deinit();
        try std.testing.expectEqual(@as(usize, 0), none.requests);

        const unavailable = try run(engine, arena, .{ .arguments = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"carol\"}", .accounts = &.{ "alice", "bob" } });
        const unavailable_parsed = try expectOutcome(unavailable, "failed", "account_unavailable");
        defer unavailable_parsed.deinit();
        try std.testing.expectEqualStrings("auth token --hostname github.com --user carol --no-refresh\n", unavailable.gh_calls);
        try std.testing.expectEqual(@as(usize, 0), unavailable.requests);

        const missing = try run(engine, arena, .{ .gh = .missing });
        const missing_parsed = try expectOutcome(missing, "failed", "gh_unavailable");
        defer missing_parsed.deinit();
        const missing_discovery = try run(engine, arena, .{ .arguments = without_account, .gh = .missing });
        const missing_discovery_parsed = try expectOutcome(missing_discovery, "failed", "gh_unavailable");
        defer missing_discovery_parsed.deinit();
    }

    fn stopPolling(engine: *const store.testing.Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const finished = try run(engine, arena, .{ .ending = .stop });
        try std.testing.expectEqualStrings("cancelled", finished.code);
        try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", finished.text);
    }

    fn shutdownPolling(engine: *const store.testing.Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const finished = try run(engine, arena, .{ .ending = .shutdown });
        try std.testing.expectEqualStrings("indeterminate", finished.code);
        try std.testing.expectEqual(0, finished.values.len);
    }

    fn failedDiscovery(engine: *const store.testing.Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const without_account = "{\"url\":\"https://github.com/org/repo/pull/42\"}";

        for ([_]@FieldType(Case, "discovery"){ .exits, .garbage }) |discovery| {
            const failed = try run(engine, arena, .{ .arguments = without_account, .discovery = discovery });
            const parsed = try expectOutcome(failed, "failed", "account_discovery_failed");
            defer parsed.deinit();
            try std.testing.expectEqualStrings("{\"outcome\":\"account_discovery_failed\"}", failed.text);
            try std.testing.expectEqual(@as(usize, 0), failed.requests);
        }
        const signed_out = try run(engine, arena, .{ .arguments = without_account, .accounts = &.{"alice:error"} });
        const signed_out_parsed = try expectOutcome(signed_out, "succeeded", "auth_required");
        defer signed_out_parsed.deinit();
        try std.testing.expectEqual(@as(usize, 0), signed_out.requests);
    }

    fn stopBinding(engine: *const store.testing.Case) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for ([_][]const u8{ "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"alice\"}", "{\"url\":\"https://github.com/org/repo/pull/42\"}" }) |arguments| {
            const finished = try run(engine, arena, .{ .arguments = arguments, .gh_blocks = true, .ending = .stop_while_binding });
            try std.testing.expectEqualStrings("cancelled", finished.code);
            try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", finished.text);
            try std.testing.expectEqual(@as(usize, 0), finished.requests);
        }
    }

    fn describe(engine: *const store.testing.Case) !void {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const result = try run(engine, memory.allocator(), .{ .gh = .missing, .arguments = "{\"describe\":{\"event\":\"check_run\"}}" });
        try std.testing.expectEqualStrings("succeeded", result.code);
        try std.testing.expectEqual(0, result.requests);
        try std.testing.expectEqualStrings("", result.gh_calls);
        const parsed = try expectJson(std.testing.allocator, result.text);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("check_run", parsed.value.object.get("event").?.string);
    }

    fn terminalCheck(engine: *const store.testing.Case) !void {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const result = try run(engine, memory.allocator(), .{ .arguments =
            \\{"url":"https://github.com/org/repo/runs/17","account":"alice","only":[{"event":"check_run","match":{"check_run":{"conclusion":"failure"}}}],"timeout_ms":3000}
        });
        const parsed = try expectOutcome(result, "succeeded", "completed");
        defer parsed.deinit();
        try std.testing.expectEqualStrings("target_terminal", parsed.value.object.get("reason").?.string);
        try std.testing.expectEqualStrings("skipped", parsed.value.object.get("check_run").?.object.get("conclusion").?.string);
        try std.testing.expectEqual(0, result.values.len);
    }

    fn timeout(engine: *const store.testing.Case) !void {
        for ([_][]const u8{
            \\{"url":"https://github.com/org/repo/issues/42","timeout_ms":200}
            ,
            \\{"url":"https://github.com/org/repo/issues/42","account":"alice","timeout_ms":200}
            ,
        }) |args| {
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const result = try run(engine, memory.allocator(), .{ .gh_blocks = true, .arguments = args });
            const parsed = try expectOutcome(result, "timed_out", "timed_out");
            defer parsed.deinit();
            try std.testing.expectEqual(0, result.requests);
        }
    }

    fn outage(engine: *const store.testing.Case) !void {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const result = try run(engine, memory.allocator(), .{ .background = true, .arguments = check_run });
        try std.testing.expectEqualStrings("auth token --hostname github.com --user alice --no-refresh\n", result.gh_calls);
        const parsed = try expectOutcome(result, "succeeded", "completed");
        defer parsed.deinit();
        try std.testing.expectEqualStrings("success", parsed.value.object.get("check_run").?.object.get("conclusion").?.string);
        try std.testing.expectEqual(7, result.check_reads);
        try std.testing.expectEqual(3, result.values.len);
        for (result.values, [_][]const u8{ "watch.degraded", "check_run", "watch.recovered" }) |value, expected| {
            const item = try expectJson(std.testing.allocator, value);
            defer item.deinit();
            try std.testing.expectEqualStrings(expected, item.value.object.get("event").?.string);
        }
    }

    fn exhaustion(engine: *const store.testing.Case) !void {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const result = try run(engine, memory.allocator(), .{ .scratch_limit = 1, .background = true, .arguments = check_run });
        const parsed = try expectOutcome(result, "failed", "resource_exhausted");
        defer parsed.deinit();
        try std.testing.expectEqual(0, result.values.len);
    }

    fn held(engine: *const store.testing.Case) !void {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const result = try run(engine, memory.allocator(), .{ .arguments = check_run });
        try std.testing.expectEqualStrings("succeeded", result.code);
        try std.testing.expectEqual(4, result.check_reads);
        try std.testing.expectEqual(1, result.values.len);
        try std.testing.expectEqualStrings(result.values[0], result.text);
        const notice = try expectJson(std.testing.allocator, result.text);
        defer notice.deinit();
        try std.testing.expectEqualStrings("watch.degraded", notice.value.object.get("event").?.string);
    }

    fn interruptedPublication(engine: *const store.testing.Case) !void {
        for ([_]@FieldType(Case, "ending"){ .stop_pending, .shutdown_pending }) |ending| {
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const result = try run(engine, memory.allocator(), .{ .arguments = check_run, .background = true, .ending = ending });
            if (ending == .stop_pending) {
                try std.testing.expectEqualStrings("cancelled", result.code);
                try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", result.text);
            } else try std.testing.expectEqualStrings("indeterminate", result.code);
            try std.testing.expectEqual(5, result.check_reads);
            try std.testing.expectEqual(1, result.values.len);
            const notice = try expectJson(std.testing.allocator, result.values[0]);
            defer notice.deinit();
            try std.testing.expectEqualStrings("watch.degraded", notice.value.object.get("event").?.string);
        }
    }
};

test "PRW-67 the account is bound when the watch starts and never replaced" {
    try WatchTest.accounts(&.{ .engine = .sqlite });
}

test "PRW-67 the account is bound when the watch starts and never replaced on MySQL" {
    try onMysql(WatchTest.accounts);
}

test "PRW-70 a Stop cancels the watch and settles it cancelled" {
    try WatchTest.stopPolling(&.{ .engine = .sqlite });
}

test "PRW-70 a Stop cancels the watch and settles it cancelled on MySQL" {
    try onMysql(WatchTest.stopPolling);
}

test "PRW-71 a Host that stops mid-watch releases custody and leaves the Action to recovery" {
    try WatchTest.shutdownPolling(&.{ .engine = .sqlite });
}

test "PRW-71 a Host that stops mid-watch releases custody and leaves the Action to recovery on MySQL" {
    try onMysql(WatchTest.shutdownPolling);
}

test "PRW-79 an account that cannot be listed or is not signed in ends the watch before any request" {
    try WatchTest.failedDiscovery(&.{ .engine = .sqlite });
}

test "PRW-79 an account that cannot be listed or is not signed in ends the watch before any request on MySQL" {
    try onMysql(WatchTest.failedDiscovery);
}

test "PRW-80 a Stop while the account is still being bound settles the watch cancelled" {
    try WatchTest.stopBinding(&.{ .engine = .sqlite });
}

test "PRW-80 a Stop while the account is still being bound settles the watch cancelled on MySQL" {
    try onMysql(WatchTest.stopBinding);
}

test "GitHub Action describes supported events before account lookup" {
    try WatchTest.describe(&.{ .engine = .sqlite });
}

test "GitHub Action describes supported events before account lookup on MySQL" {
    try onMysql(WatchTest.describe);
}

test "GitHub Action resolves an already completed check even if skipped is excluded" {
    try WatchTest.terminalCheck(&.{ .engine = .sqlite });
}

test "GitHub Action resolves an already completed check even if skipped is excluded on MySQL" {
    try onMysql(WatchTest.terminalCheck);
}

test "GitHub Action timeout covers discovery and credential binding" {
    try WatchTest.timeout(&.{ .engine = .sqlite });
}

test "GitHub Action timeout covers discovery and credential binding on MySQL" {
    try onMysql(WatchTest.timeout);
}

test "GitHub Action retries a partial outage, emits one change and resolves once" {
    try WatchTest.outage(&.{ .engine = .sqlite });
}

test "GitHub Action retries a partial outage, emits one change and resolves once on MySQL" {
    try onMysql(WatchTest.outage);
}

test "GitHub Action releases scratch after a refused baseline without publication" {
    try WatchTest.exhaustion(&.{ .engine = .sqlite });
}

test "GitHub Action releases scratch after a refused baseline without publication on MySQL" {
    try onMysql(WatchTest.exhaustion);
}

test "GitHub Action resolves the first held change in the foreground" {
    try WatchTest.held(&.{ .engine = .sqlite });
}

test "GitHub Action resolves the first held change in the foreground on MySQL" {
    try onMysql(WatchTest.held);
}

test "GitHub Action keeps the delivered change when Stop or shutdown interrupts the next receipt" {
    try WatchTest.interruptedPublication(&.{ .engine = .sqlite });
}

test "GitHub Action keeps the delivered change when Stop or shutdown interrupts the next receipt on MySQL" {
    try onMysql(WatchTest.interruptedPublication);
}
