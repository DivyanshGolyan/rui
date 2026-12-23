const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Admission = @import("execution_turn.zig").Admission;
const Lifecycle = @import("server_host.zig").Lifecycle;
const McpManager = @import("mcp_management.zig").Manager;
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
    images: server_read_image.Calls = .{},
    watches: server_github_pr_watch.Calls = .{},
    timers: server_timer.Calls = .{},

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

    pub fn shortPolls(self: *const HostedActions, comptime wait: enum { transport, bash }) bool {
        if (wait == .transport) return self.mcp.any();
        inline for (kinds) |kind| {
            switch (kind) {
                .timers => {},
                else => if (@field(self, @tagName(kind)).any()) return true,
            }
        }
        return false;
    }

    pub fn service(self: *HostedActions, parts: action_attempt.Parts, results: tool_result.Results, servers: server_mcp.Servers, lifecycle: *const Lifecycle, clock: anytype, controls: u64) bool {
        var progress = false;
        inline for (kinds) |kind| {
            const advanced = switch (kind) {
                .mcp => self.mcp.service(parts, results, servers),
                .mcp_tools => self.mcp_tools.service(false),
                .images => self.images.service(results),
                .watches => self.watches.service(results),
                .timers => self.timers.service(results.allocator, lifecycle, clock, controls),
            };
            progress = advanced or progress;
        }
        return progress;
    }

    pub fn admit(self: *HostedActions, comptime kind: std.meta.Tag(store.CoreWork), call: anytype, parts: action_attempt.Parts, results: tool_result.Results, servers: server_mcp.Servers, management: ?*McpManager) Admission {
        return switch (kind) {
            .mcp => self.mcp.admit(parts, results, servers, call),
            .read_image => self.images.admit(parts, results, call),
            .github_pr_watch => self.watches.admit(parts, results, call),
            .timer => self.timers.admit(parts, results.allocator, results.io, call),
            .action => self.mcp_tools.admit(parts, results.allocator, results.io, management, call),
            else => comptime unreachable,
        };
    }

    pub fn shutdown(self: *HostedActions, results: tool_result.Results) void {
        inline for (kinds) |kind| {
            switch (kind) {
                .mcp => self.mcp.shutdown(results),
                .mcp_tools => _ = self.mcp_tools.service(true),
                .images => self.images.shutdown(results),
                .watches => self.watches.shutdown(results),
                .timers => self.timers.shutdown(results.allocator),
            }
        }
    }
};

test "every kind keeps the Host busy, and all but timers keep the loop on its short Bash poll" {
    var hosted: HostedActions = .{};
    try std.testing.expect(!hosted.any() and !hosted.shortPolls(.bash) and !hosted.shortPolls(.transport));
    var call: std.meta.Child(@TypeOf(hosted.mcp.entries.items)) = undefined;
    var job: std.meta.Child(std.meta.Child(@TypeOf(hosted.mcp_tools.first))) = undefined;
    var image: [1]std.meta.Child(@TypeOf(hosted.images.tracked.entries.items)) = undefined;
    var watch: [1]std.meta.Child(@TypeOf(hosted.watches.tracked.entries.items)) = undefined;
    var timer: [1]std.meta.Child(@TypeOf(hosted.timers.tracked.entries.items)) = undefined;
    for (std.enums.values(std.meta.FieldEnum(HostedActions))) |kind| {
        hosted = .{};
        switch (kind) {
            .mcp => hosted.mcp.entries.items = (&call)[0..1],
            .mcp_tools => hosted.mcp_tools.first = &job,
            .images => hosted.images.tracked.entries.items = &image,
            .watches => hosted.watches.tracked.entries.items = &watch,
            .timers => hosted.timers.tracked.entries.items = &timer,
        }
        try std.testing.expect(hosted.any());
        try std.testing.expectEqual(kind != .timers, hosted.shortPolls(.bash));
        try std.testing.expectEqual(kind == .mcp, hosted.shortPolls(.transport));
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
            .read_image => |image| return server_read_image.startLocal(results, image, input, bytes, prep.ticket),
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
            .read_image, .github_pr_watch => .{ .store = parts.store },
            .timer => .{ .attempt = undefined, .controls_seen = undefined, .sender = undefined, .message = undefined },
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

test "hosted home proves timer publications and image and watch results before returning custody" {
    const testing = store.testing;
    const io = std.testing.io;
    const execution = @import("execution.zig");
    const retention = @import("output_retention.zig");
    const poll = @import("test_poll");
    const Wake = @import("DispatchWake.zig");
    const Case = struct { tool: []const u8, arguments: []const u8, code: []const u8, stop: bool = false };
    for ([_]Case{
        .{ .tool = "timer", .arguments = "{\"interval_minutes\":1,\"message\":\"tick\"}", .code = "timed_out" },
        .{ .tool = "timer", .arguments = "{\"interval_minutes\":1,\"message\":\"tick\"}", .code = "cancelled", .stop = true },
        .{ .tool = "read_image", .arguments = "{\"path\":\"pixel.png\"}", .code = "succeeded" },
        .{ .tool = "read_image", .arguments = "{\"path\":\"missing.png\"}", .code = "failed" },
        .{ .tool = "watch_github", .arguments = "{\"describe\":{\"event\":\"check_run\"}}", .code = "succeeded" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        testing.openMysql(&storage, &tmp, io, .{ .lanes = store.compiled_lanes }) catch |err| switch (err) {
            error.MysqlRequired => return error.SkipZigTest,
            else => return err,
        };
        defer storage.close() catch unreachable;
        var root_buffer: [@import("workspace_path.zig").max_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        try tmp.dir.writeFile(io, .{ .sub_path = "pixel.png", .data = @embedFile("codecs/fixtures/image-input/pixel.png") });
        var config = try testing.completeConfiguration("config", "", root, "gpt-6.2-sol");
        config.configuration.tools = try .of(&.{case.tool});
        config.configuration.permission_mode.state = .value;
        try config.configuration.permission_mode.value.set("bypass");
        const session = (try storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, "message", "input", session.slice(), "Run the tool.");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var encoded: std.ArrayList(u8) = .empty;
        defer encoded.deinit(std.testing.allocator);
        for (case.arguments) |byte| {
            if (byte == '"') try encoded.append(std.testing.allocator, '\\');
            try encoded.append(std.testing.allocator, byte);
        }
        try store.settleCallsForTesting(&storage, &tmp, model, "call", &.{.{
            .item_id = "item",
            .name = case.tool,
            .encoded_call_id = "call",
            .decoded_call_id = "call",
            .encoded_arguments = encoded.items,
            .decoded_arguments = case.arguments,
        }});
        const work = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?;
        var lifecycle: Lifecycle = .init(io, undefined, false, null, null);
        var probes: @import("server_host.zig").Probes = .{};
        var records: [1]execution.CustodyRecord = @splat(.{});
        var custody: execution.CustodyPool = .initialize(&records);
        const parts: action_attempt.Parts = .{ .store = &storage, .lifecycle = &lifecycle, .probes = &probes, .custody = &custody, .background_after_ms = null };
        var used: std.atomic.Value(u64) = .init(0);
        var entries: [2]retention.Entry = @splat(.{});
        var queue = retention.Queue.initialize(io, root, .{ .used = &used, .limit = 1024 * 1024 }, &entries);
        defer queue.cleanupAll();
        const results: tool_result.Results = .{ .io = io, .allocator = std.testing.allocator, .retention = &queue };
        var hosted: HostedActions = .{};
        var local: Local = .{};
        defer {
            _ = lifecycle.advance(.stopping);
            local.shutdown(parts, results);
        }
        var id: u64 = undefined;
        var wake = try Wake.init();
        defer wake.deinit();
        var unit: store.LaneUnit = .{ .lane = storage.bindTo(&model.session) };
        {
            var held: store.LaneUnit = undefined;
            if (store.compiled_lanes > 1) {
                held = .{ .lane = &storage.lanes()[(unit.lane.index + 1) % store.compiled_lanes] };
                held.attach(wake.sender());
                _ = try held.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } });
            }
            defer if (store.compiled_lanes > 1) {
                while (!held.advance()) held.awaitForTesting();
                held.stop();
                held.detach();
            };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            id = switch (work) {
                inline .timer, .read_image, .github_pr_watch => |selected, kind| blk: {
                    const occupied = custody.reserve().?;
                    try local.admit(kind, parts, results, selected, &unit, &hosted);
                    try std.testing.expect(unit.idle() and local.calls.first == null);
                    try custody.releaseUnused(occupied);
                    try local.admit(kind, parts, results, selected, &unit, &hosted);
                    break :blk selected.action_id;
                },
                else => return error.UnexpectedTool,
            };
            const deadline = poll.after(io, .fromSeconds(10));
            var published = false;
            while (local.calls.first != null) {
                if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
                const now = poll.after(io, .fromSeconds(if (published) 90000 else 62));
                if (unit.idle() and !try local.start(&unit, parts, results, now)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                if (unit.idle()) continue;
                while (!unit.advance()) {
                    wake.reset();
                    if (!unit.ready()) store.Store.awaitDispatch(&.{unit.lane}, wake.waitUntil(Wake.afterMs(100)));
                }
                const completed = unit.completion();
                if (completed == .publish) published = true;
                try std.testing.expectEqual(1, custody.occupied());
                try local.finish(&unit, &completed, parts, results, &hosted, false);
                if (case.stop and completed == .arguments) {
                    const call: *Call = @fieldParentPtr("node", local.calls.first.?);
                    try std.testing.expectEqual(action_attempt.Revoked.settling, try local.revoke(parts, results, call.runner.attempt().binding, true));
                }
                try std.testing.expectEqual(completed != .action, local.contains(id));
            }
            if (store.compiled_lanes > 1) try std.testing.expect(!held.idle());
            try std.testing.expectEqual(work == .timer and !case.stop, published);
            try std.testing.expectEqual(0, custody.occupied());
        }
        var read: @import("action_read.zig").Read = undefined;
        try storage.readAction(&.{ .session = session, .action_id = id, .after = 0 }, &read);
        const resolution = switch (read.status) {
            .pending => return error.MissingResolution,
            .resolved => |final| final.resolution,
            .resolved_without_window => |resolution| resolution,
        };
        try std.testing.expectEqualStrings(case.code, resolution.code.slice());
        if (work == .timer and !case.stop) {
            try std.testing.expectEqual(1, read.values.count);
            try std.testing.expectEqualStrings("timer/1", read.values.items[0].key.slice());
        }
    }
}
