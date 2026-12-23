const std = @import("std");
const hosted_calls = @import("hosted_calls.zig");
const action_attempt = @import("action_attempt.zig");
const result_fault = @import("result_fault.zig");
const store = @import("store.zig");
const tool_record = @import("tool_record.zig");
const Lifecycle = @import("server_host.zig").Lifecycle;
const arguments = @import("timer_arguments.zig");
const Interval = @import("timer_interval.zig").Interval;
const Admission = @import("execution_turn.zig").Admission;
const Timestamp = std.Io.Clock.Timestamp;
const HostDiagnostics = @import("HostDiagnostics.zig");
pub const timeout_ms = 24 * std.time.ms_per_hour;

pub const labels: action_attempt.Labels = .{
    .admission = "timer admission",
    .custody = "timer custody",
    .stop = "timer stop",
    .result = "timer resolution",
    .failure = "timer resolution",
};

pub const Active = struct {
    key_buffer: [32]u8 = undefined,
    attempt: action_attempt.Attempt,
    sender: @FieldType(store.ActionExecutionInput, "sender_handle"),
    message: @FieldType(arguments.Arguments, "message"),
    interval: Interval = undefined,
    controls_seen: u64,

    const Outcome = enum { waiting, published, closed };

    fn advance(self: *Active, clock: anytype, controls: u64) Outcome {
        if (controls == self.controls_seen and !self.interval.due(clock.now().raw.nanoseconds)) return .waiting;
        switch (self.attempt.stopped()) {
            .fenced => return .closed,
            .stopped => return self.settle(.cancelled, tool_record.Runner.timer.stoppedText(false, "")),
            .running => self.controls_seen = controls,
        }
        switch (self.due(clock.now().raw.nanoseconds)) {
            .waiting => return .waiting,
            .expired => {
                _ = self.attempt.settle(expired);
                return .closed;
            },
            .tick => |key| {
                const result = self.attempt.publisher(self.sender.slice()).publish(key, self.message.slice());
                if (afterPublication(result)) |resolution| {
                    _ = self.attempt.settle(resolution);
                    return .closed;
                }
                return switch (result) {
                    .held, .delivered => .published,
                    .fenced => .closed,
                    .refused => .waiting,
                };
            },
        }
    }

    pub const expired: action_attempt.Resolution = .{ .text = .{ .code = .timed_out, .text = "The recurring timer reached its 24-hour limit." } };
    pub const stopped: action_attempt.Resolution = .{ .text = .{ .code = .cancelled, .text = tool_record.Runner.timer.stoppedText(false, "") } };

    pub fn due(self: *Active, now_ns: i96) union(enum) { waiting, expired, tick: []const u8 } {
        return switch (self.interval.advance(now_ns)) {
            .waiting => .waiting,
            .expired => .expired,
            .tick => |ordinal| .{ .tick = std.fmt.bufPrint(&self.key_buffer, "timer/{d}", .{ordinal}) catch unreachable },
        };
    }

    pub fn publish(self: *Active, unit: *store.LaneUnit, key: []const u8) !bool {
        return unit.submit(.{ .publish = .{ .session = self.attempt.binding.session, .handle = self.sender.slice(), .key = key, .bytes = self.message.slice() } });
    }

    pub fn afterPublication(result: @import("action_publication.zig").Published) ?action_attempt.Resolution {
        return switch (result) {
            .held, .delivered, .fenced => null,
            .refused => |refusal| switch (refusal) {
                .backlog_full => null,
                .stopped => stopped,
                .resolved, .unknown_handle, .conflict, .too_large => .{ .fence = .{ .phase = "timer publication refusal", .fault = .{ .store = error.UnexpectedTimerPublicationRefusal } } },
            },
        };
    }

    fn settle(self: *Active, code: store.ActionResolutionCode, text: []const u8) Outcome {
        _ = self.attempt.settle(.{ .text = .{ .code = code, .text = text } });
        return .closed;
    }

    pub fn destroy(self: *Active, allocator: std.mem.Allocator) void {
        const closing = self.attempt.close();
        allocator.destroy(self);
        closing.finish();
    }
};

pub const Calls = struct {
    tracked: hosted_calls.Table(Active, .first_free) = .{},

    pub fn any(self: *const Calls) bool {
        return self.tracked.any();
    }

    pub fn contains(self: *const Calls, action: u64) bool {
        return self.tracked.contains(action);
    }

    pub noinline fn admit(self: *Calls, parts: action_attempt.Parts, allocator: std.mem.Allocator, io: std.Io, call: store.ReadyAction) Admission {
        self.tracked.reserveOne(allocator) catch return .retry_later;
        const active = allocator.create(Active) catch return .retry_later;
        var installed = false;
        active.attempt = switch (action_attempt.admit(parts, call, timeout_ms, labels)) {
            .attempt => |attempt| attempt,
            .declined => |declined| {
                allocator.destroy(active);
                return declined.answer(.hosted_call);
            },
        };
        defer if (!installed) active.destroy(allocator);
        active.controls_seen = parts.store.controlGeneration();
        prepare(active, parts.store, io) catch |err| {
            switch (result_fault.storeFailure(parts.store.isFenced(), err)) {
                .fence, .unproven => _ = active.attempt.settle(.{ .fence = .{ .phase = "timer start", .fault = .{ .store = err } } }),
                .unsettled => {},
                .stopped => _ = active.settle(.cancelled, tool_record.Runner.timer.stoppedText(false, "")),
            }
            return .admitted;
        };
        self.tracked.install(active);
        installed = true;
        return .admitted;
    }

    pub fn service(self: *Calls, allocator: std.mem.Allocator, lifecycle: *const Lifecycle, clock: anytype, controls: u64) bool {
        return self.tracked.service(allocator, .{ .allocator = allocator, .lifecycle = lifecycle, .clock = clock, .controls = controls }, step);
    }

    fn step(active: *Active, context: anytype) hosted_calls.Step {
        if (!context.lifecycle.launchAllowed()) return .halt;
        switch (active.advance(context.clock, context.controls)) {
            .waiting => return .waiting,
            .published => return .progressed,
            .closed => {
                active.destroy(context.allocator);
                return .retired;
            },
        }
    }

    pub fn shutdown(self: *Calls, allocator: std.mem.Allocator) void {
        for (self.tracked.entries.items) |entry| entry.active.destroy(allocator);
        self.tracked.deinit(allocator);
    }
};

noinline fn prepare(active: *Active, storage: *store.Store, io: std.Io) !void {
    var input: store.ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.timer, active.attempt.binding, &input);
    const parsed = try readArguments(storage, input.session.slice(), input.arguments);
    try launchTimer(active, io, &input, parsed, null);
}

pub fn launchTimer(active: *Active, io: std.Io, input: *const store.ActionExecutionInput, parsed: arguments.Arguments, ticket: ?store.Ticket) !void {
    active.sender = input.sender_handle;
    active.message = parsed.message;
    const Launch = struct {
        io: std.Io,
        active: *Active,
        interval_minutes: u16,
        budget_ms: u64,

        fn start(context: @This()) !void {
            const now = Timestamp.now(context.io, .awake);
            context.active.interval = .start(now.raw.nanoseconds, context.interval_minutes, context.budget_ms);
        }
    };
    const launch: Launch = .{ .io = io, .active = active, .interval_minutes = parsed.interval_minutes, .budget_ms = input.timeout_ms };
    switch (active.attempt.launchDurable(.effect, Timestamp.now(io, .awake), ticket, launch, Launch.start)) {
        .started => {},
        .authority, .handoff => |err| return err,
    }
}

fn readArguments(storage: *store.Store, session: []const u8, reference: store.ContentReference) !arguments.Arguments {
    var bytes: [arguments.max_argument_bytes]u8 = undefined;
    if (reference.length > bytes.len) return error.CorruptStore;
    const length: usize = @intCast(reference.length);
    var reader: store.ContentReader = undefined;
    reader.open(try storage.openContent(storage.bindToRef(session), reference));
    defer reader.close();
    var offset: usize = 0;
    while (offset < length) {
        const count = try reader.read(offset, bytes[offset..length]);
        if (count == 0) return error.ShortCanonicalRead;
        offset += count;
    }
    return arguments.parse(bytes[0..length]) orelse error.CorruptStore;
}

const TestFixture = struct {
    const testing = store.testing;
    const host = @import("server_host.zig");
    const execution = @import("execution.zig");
    const Read = @import("action_read.zig").Read;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const reminder = "Check café.";

    tmp: std.testing.TmpDir,
    storage: store.Store,
    session: @FieldType(Read, "session"),
    id: u64,
    lifecycle: host.Lifecycle,
    probes: host.Probes,
    records: [1]execution.CustodyRecord,
    custody: execution.CustodyPool,
    calls: Calls,

    fn open(self: *TestFixture) !void {
        const selected = try self.select();
        try std.testing.expectEqual(Admission.admitted, self.calls.admit(self.parts(), allocator, io, selected));
        try std.testing.expect(self.calls.contains(self.id));
        try std.testing.expectEqual(@as(usize, 1), self.custody.occupied());
    }

    fn select(self: *TestFixture) !store.ReadyAction {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try testing.testingSqliteStore(&self.storage, &self.tmp, io);
        errdefer self.storage.close() catch unreachable;
        self.lifecycle = .init(io, undefined, false, null, null);
        self.probes = .{};
        self.records = @splat(.{});
        self.custody = .initialize(&self.records);
        self.calls = .{};
        errdefer self.shutdown();
        var root: [@import("workspace_path.zig").max_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &root);
        var configure = try testing.completeConfiguration("timer-config", "", root[0..length], "model-a");
        configure.configuration.tools = try .of(&.{"timer"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        self.session = (try self.storage.configure(&configure, .{})).accepted.session;
        try testing.submitTestMessage(&self.storage, &self.tmp, "timer-input", "timer-message", self.session.slice(), "Set a recurring timer.");
        const model = (try self.storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&self.storage, &self.tmp, model, "timer-call", &.{.{
            .item_id = "timer-item",
            .name = "timer",
            .encoded_call_id = "timer-call",
            .decoded_call_id = "timer-call",
            .encoded_arguments = "{\\\"interval_minutes\\\":1,\\\"message\\\":\\\"" ++ reminder ++ "\\\"}",
            .decoded_arguments = "{\"interval_minutes\":1,\"message\":\"" ++ reminder ++ "\"}",
        }});
        const selected = (try self.storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) orelse return error.TimerNotSelected).timer;
        self.id = selected.action_id;
        return selected;
    }

    fn parts(self: *TestFixture) action_attempt.Parts {
        return .{ .store = &self.storage, .lifecycle = &self.lifecycle, .probes = &self.probes, .custody = &self.custody, .background_after_ms = 30_000 };
    }

    fn close(self: *TestFixture) void {
        self.shutdown();
        self.storage.close() catch unreachable;
        self.tmp.cleanup();
    }

    fn shutdown(self: *TestFixture) void {
        _ = self.lifecycle.advance(.stopping);
        self.calls.shutdown(allocator);
    }

    fn advance(self: *TestFixture, at_ns: i96) bool {
        const Clock = struct {
            at_ns: i96,
            fn now(clock: @This()) Timestamp {
                return std.Io.Timestamp.fromNanoseconds(clock.at_ns).withClock(.awake);
            }
        };
        return self.calls.service(allocator, &self.lifecycle, Clock{ .at_ns = at_ns }, self.storage.controlGeneration());
    }

    fn background(self: *TestFixture) !void {
        try std.testing.expect(self.storage.backgroundAction(.{ .live_action = .{ .session = self.session.slice()[0..@import("session_id.zig").bytes].*, .action_id = self.id } }, .{}) == .accepted);
    }

    fn read(self: *TestFixture, after: u64, result: *Read) !void {
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.id, .after = after }, result);
        try std.testing.expectEqual(self.id, result.action_id);
    }

    fn expectResolution(self: *TestFixture, code: []const u8) !void {
        var result: Read = undefined;
        try self.read(0, &result);
        try std.testing.expect(result.status == .resolved);
        try std.testing.expectEqualStrings(code, result.status.resolved.resolution.code.slice());
    }

    fn expectValue(self: *TestFixture, after: u64, expected_key: []const u8) !void {
        var result: Read = undefined;
        try self.read(after, &result);
        try std.testing.expectEqual(@as(usize, 1), result.values.count);
        const value = result.values.items[0];
        try std.testing.expectEqualStrings(expected_key, value.key.slice());
        try std.testing.expectEqualStrings(reminder, result.values.bytes[value.start..][0..value.length]);
    }
};

test "recurring timer keeps foreground values held, wakes through background input, and stops on its next service" {
    var fixture: TestFixture = undefined;
    try fixture.open();
    defer fixture.close();
    const interval = &fixture.calls.tracked.entries.items[0].active.interval;
    const first_due = interval.next_due_ns;
    const before_first_due = first_due - 1;
    try std.testing.expect(!fixture.advance(before_first_due));
    var read: TestFixture.Read = undefined;
    try fixture.read(0, &read);
    try std.testing.expectEqual(@as(usize, 0), read.values.count);
    try std.testing.expect(fixture.advance(first_due));
    try fixture.expectValue(0, "timer/1");
    try std.testing.expect(try fixture.storage.admitNextModelAttempt(.{}) == null);
    try fixture.background();
    const continuation = (try fixture.storage.admitNextModelAttempt(.{}) orelse return error.ExpectedContinuation).permit.binding;
    try TestFixture.testing.settleItemsForTesting(&fixture.storage, &fixture.tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
    try std.testing.expect(try fixture.storage.admitNextModelAttempt(.{}) == null);
    const fourth_due = first_due + 180 * std.time.ns_per_s;
    const later = fourth_due + 5 * std.time.ns_per_s;
    try std.testing.expect(fixture.advance(later));
    try std.testing.expect(!fixture.advance(later));
    try fixture.expectValue(1, "timer/4");
    try std.testing.expect((try fixture.storage.admitNextModelAttempt(.{})) != null);

    var stop: @import("command_input.zig").ActionStopCommand = .{ .session = fixture.session, .action_id = fixture.id };
    try stop.key.set("timer-stop");
    try std.testing.expect(fixture.storage.requestActionStop(&stop, .{}) == .accepted);
    try std.testing.expect(fixture.advance(later));
    try fixture.expectResolution("cancelled");
    try fixture.expectValue(1, "timer/4");
    try std.testing.expectEqual(@as(usize, 0), fixture.custody.occupied());
}

test "recurring timer preserves its budget and its publications across ordinary recovery" {
    for ([_]enum { expire, restart }{ .expire, .restart }) |ending| {
        var fixture: TestFixture = undefined;
        try fixture.open();
        defer fixture.close();
        try fixture.background();
        const interval = &fixture.calls.tracked.entries.items[0].active.interval;
        try std.testing.expect(fixture.advance(interval.next_due_ns));
        switch (ending) {
            .expire => {
                try std.testing.expect(fixture.advance(interval.deadline_ns));
                try fixture.expectResolution("timed_out");
            },
            .restart => {
                fixture.shutdown();
                try fixture.storage.close();
                try TestFixture.testing.testingSqliteStore(&fixture.storage, &fixture.tmp, TestFixture.io);
                try std.testing.expect(try fixture.storage.recoverOneUncertainAction(.empty()));
                try fixture.expectResolution("indeterminate");
            },
        }
        try fixture.expectValue(0, "timer/1");
        try std.testing.expect(try fixture.storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
        try std.testing.expectEqual(@as(usize, 0), fixture.custody.occupied());
    }
}

test "recurring timer drops a tick at full backlog and resumes on a later interval" {
    var fixture: TestFixture = undefined;
    try fixture.open();
    defer fixture.close();
    try fixture.background();
    const interval = &fixture.calls.tracked.entries.items[0].active.interval;
    const capacity = TestFixture.testing.action_value_backlog_limit;
    for (0..capacity) |_| try std.testing.expect(fixture.advance(interval.next_due_ns));
    const full_due = interval.next_due_ns;
    try std.testing.expect(!fixture.advance(full_due));
    var read: TestFixture.Read = undefined;
    try fixture.read(capacity, &read);
    try std.testing.expectEqual(@as(usize, 0), read.values.count);
    try std.testing.expect((try fixture.storage.admitNextModelAttempt(.{})) != null);
    try std.testing.expect(!fixture.advance(full_due));
    try std.testing.expect(fixture.advance(interval.next_due_ns));
    var key: [32]u8 = undefined;
    try fixture.expectValue(capacity, try std.fmt.bufPrint(&key, "timer/{d}", .{capacity + 2}));
}

test "a timer retries after a failed reservation without taking custody or starting its Action" {
    var fixture: TestFixture = undefined;
    const selected = try fixture.select();
    defer fixture.close();
    var failing: std.testing.FailingAllocator = .init(TestFixture.allocator, .{ .fail_index = 0 });
    try std.testing.expectEqual(Admission.retry_later, fixture.calls.admit(fixture.parts(), failing.allocator(), TestFixture.io, selected));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(!fixture.calls.any());
    try std.testing.expectEqual(0, fixture.custody.occupied());
    try std.testing.expectEqual(Admission.admitted, fixture.calls.admit(fixture.parts(), TestFixture.allocator, TestFixture.io, selected));
    try std.testing.expect(fixture.calls.contains(fixture.id));
    try std.testing.expectEqual(1, fixture.custody.occupied());
}

test "a timer whose start the Host suppresses stays unsettled, and a Store fault in its start fences dispatch at timer start" {
    const Start = enum { suppressed, missing_arguments };
    for ([_]Start{ .suppressed, .missing_arguments }) |start| {
        var fixture: TestFixture = undefined;
        const selected = try fixture.select();
        defer fixture.close();
        var diagnostics: HostDiagnostics = try .open(TestFixture.io, fixture.tmp.dir, HostDiagnostics.default_cap_bytes);
        defer diagnostics.close();
        fixture.lifecycle.attachDiagnostics(&diagnostics);
        switch (start) {
            .suppressed => _ = fixture.lifecycle.advance(.stopping),
            .missing_arguments => {
                const content_id = try TestFixture.testing.queryU64(&fixture.storage, "SELECT t.arguments_content_id FROM model_output_item t JOIN action_operation a ON a.parent_operation_id=t.operation_id AND a.call_ordinal=t.call_ordinal WHERE a.action_id=?1", .{fixture.id});
                try TestFixture.testing.withoutForeignKeys(&fixture.storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            },
        }
        try std.testing.expectEqual(Admission.admitted, fixture.calls.admit(fixture.parts(), TestFixture.allocator, TestFixture.io, selected));
        try std.testing.expect(!fixture.calls.contains(fixture.id));
        try std.testing.expectEqual(@as(usize, 0), fixture.custody.occupied());
        var buffer: [4096]u8 = undefined;
        const recorded = fixture.tmp.dir.readFile(TestFixture.io, "diagnostics/host-1.jsonl", &buffer) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        switch (start) {
            .suppressed => {
                var result: TestFixture.Read = undefined;
                try fixture.read(0, &result);
                try std.testing.expect(result.status == .pending);
                try std.testing.expect(!fixture.storage.isFenced());
                try std.testing.expectEqualStrings("", recorded);
            },
            .missing_arguments => {
                try std.testing.expect(fixture.storage.isFenced() and fixture.lifecycle.stopping());
                try std.testing.expect(std.mem.indexOf(u8, recorded, "\"phase\":\"timer start\"") != null);
            },
        }
    }
}
