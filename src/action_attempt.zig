const std = @import("std");
const execution = @import("execution.zig");
const store = @import("store.zig");
const result_fault = @import("result_fault.zig");
const server_host = @import("server_host.zig");
const TestHost = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const tool_delivery = @import("tool_delivery.zig");
const tool_result = @import("tool_result.zig");
const action_publication = @import("action_publication.zig");
const TurnAdmission = @import("execution_turn.zig").Admission;

pub const Parts = struct {
    store: *store.Store,
    lifecycle: *server_host.Lifecycle,
    probes: *server_host.Probes,
    custody: *execution.CustodyPool,
    background_after_ms: ?u64,
};

pub const Labels = struct {
    admission: []const u8,
    custody: []const u8,
    stop: []const u8,
    result: []const u8,
    failure: []const u8,
};

pub const Admission = union(enum) {
    attempt: Attempt,
    declined: Declined,
};

pub const Declined = enum {
    busy,
    none,
    refused,
    unattached,

    pub const Caller = enum { bash, hosted_call };

    pub fn answer(self: Declined, caller: Caller) TurnAdmission {
        return switch (caller) {
            .bash => switch (self) {
                .busy, .none => .no_work,
                .refused => .retry_later,
                .unattached => .admitted,
            },
            .hosted_call => switch (self) {
                .busy, .refused => .retry_later,
                .none, .unattached => .admitted,
            },
        };
    }
};

pub const Stop = union(enum) {
    running,
    stopped: store.SupersedingControl,
    fenced,
};

pub const Start = enum { effect, channel };

const Evidence = @import("diagnostic.zig").Evidence;

pub const Resolution = union(enum) {
    text: struct { code: store.ActionResolutionCode, evidence: ?Evidence = null, text: []const u8 },
    result: struct { code: store.ActionResolutionCode, evidence: ?Evidence = null, value: tool_delivery.Value, retained: *tool_result.Result, agents_md: []const store.AgentsMdCandidate = &.{} },
    fence: struct { phase: []const u8, fault: result_fault.Failure },

    pub const storage_full: Resolution = storageFull(.possible);

    pub fn storageFull(effect: @import("diagnostic.zig").Effect) Resolution {
        return .{ .text = .{
            .code = .storage_failed,
            .text = result_fault.storage_failed_text,
            .evidence = .{ .primary = .{ .cause = .{ .storage = .capacity }, .effect = effect }, .capture = .failed },
        } };
    }
};

pub const Delivered = enum { delivered, session_stop, lost, fenced };

pub const Launch = union(enum) {
    started,
    authority: anyerror,
    handoff: anyerror,
};

pub fn admit(parts: Parts, call: store.ReadyAction, timeout_ms: u64, labels: Labels) Admission {
    const token = parts.custody.reserve() orelse return .{ .declined = .busy };
    return attach(parts, token, labels, parts.store.admitActionAttempt(call, timeout_ms, parts.probes.storeFaults(.attempt_admission)));
}

pub fn admitBash(
    parts: Parts,
    capacity: execution.DispatchCapacity,
    timeout_ms: u64,
    labels: Labels,
    tokens: []const execution.CustodyToken,
    outs: []const *store.ActionExecutionInput,
    into: []Admission,
) void {
    var admissions: store.BashAdmissions = .{ .outs = outs };
    const failed: ?anyerror = if (parts.store.admitBash(capacity, timeout_ms, parts.probes.storeFaults(.attempt_admission), &admissions)) null else |err| err;
    for (admissions.answered(), tokens, into) |answer, token, *admission| {
        admission.* = attach(parts, token, labels, memberAnswer(store.BashAdmissions.Answer, failed, answer));
    }
}

fn memberAnswer(comptime Answer: type, failed: ?anyerror, answer: Answer) Answer {
    const err = failed orelse return answer;
    const admitted = answer catch |member| return member;
    return if (admitted) |committed| committed else err;
}

pub fn attachSettled(parts: Parts, token: execution.CustodyToken, labels: Labels, settled: anytype) !?Attempt {
    const admitted = settled catch |err| {
        parts.custody.releaseUnused(token) catch unreachable;
        return err;
    };
    return switch (attachResult(parts, token, labels, admitted)) {
        .attempt => |attempt| attempt,
        .declined => null,
    };
}

fn attach(parts: Parts, token: execution.CustodyToken, labels: Labels, admitted: anytype) Admission {
    return attachResult(parts, token, labels, admitted catch |err| {
        parts.custody.releaseUnused(token) catch unreachable;
        parts.lifecycle.fenceDispatch(labels.admission, err);
        return .{ .declined = .refused };
    });
}

fn attachResult(parts: Parts, token: execution.CustodyToken, labels: Labels, admitted: anytype) Admission {
    var admission = admitted orelse {
        parts.custody.releaseUnused(token) catch unreachable;
        return .{ .declined = .none };
    };
    const binding = parts.custody.attach(token, &admission.permit) catch |err| {
        parts.custody.releaseUnused(token) catch unreachable;
        parts.lifecycle.fenceDispatch(labels.custody, err);
        return .{ .declined = .unattached };
    };
    return .{ .attempt = .{ .parts = parts, .token = token, .labels = labels, .binding = binding, .background_after_ms = parts.background_after_ms } };
}

pub const Attempt = struct {
    parts: Parts,
    token: execution.CustodyToken,
    labels: Labels,
    binding: store.ActionAttemptBinding,
    background_after_ms: ?u64,
    stage: Stage = .admitted,

    const Stage = enum { admitted, opened, launched };

    pub fn wakeDispatch(self: *const Attempt) void {
        self.parts.lifecycle.wakeDispatch();
    }

    pub fn stopped(self: *Attempt) Stop {
        const control = self.parts.store.actionSupersededByStop(self.binding) catch |err| {
            self.parts.lifecycle.fenceDispatch(self.labels.stop, err);
            return .fenced;
        };
        return if (control) |value| .{ .stopped = value } else .running;
    }

    pub fn launch(self: *Attempt, comptime start: Start, now: std.Io.Clock.Timestamp, context: anytype, comptime begin: anytype) Launch {
        return self.launchDurable(start, now, null, null, context, begin);
    }

    pub fn launchDurable(self: *Attempt, comptime start: Start, now: std.Io.Clock.Timestamp, ticket: ?store.Ticket, admitted: ?store.MessageCutoff, context: anytype, comptime begin: anytype) Launch {
        self.parts.custody.consumeLaunchAuthority(self.token, .{ .action = self.binding }, now, self.background_after_ms) catch |err| return .{ .authority = err };
        self.parts.store.withActionLaunchHandoff(self.binding, ticket, admitted, .{ .attempt = self, .context = context }, struct {
            fn handoff(handoff_context: anytype, watch: store.MessageCutoff) !void {
                const attempt = handoff_context.attempt;
                switch (start) {
                    .effect => try attempt.parts.lifecycle.withEffectLaunch(handoff_context.context, begin),
                    .channel => try begin(handoff_context.context),
                }
                try attempt.parts.custody.watchMessages(attempt.token, watch);
            }
        }.handoff) catch |err| return .{ .handoff = err };
        self.stage = switch (start) {
            .effect => .launched,
            .channel => .opened,
        };
        return .started;
    }

    pub fn dispatch(self: *Attempt, context: anytype, comptime send: anytype) !void {
        std.debug.assert(self.stage == .opened);
        try self.parts.store.withActionDispatchHandoff(self.binding, .{ .lifecycle = self.parts.lifecycle, .context = context }, struct {
            fn handoff(handoff_context: anytype) !void {
                try handoff_context.lifecycle.withEffectLaunch(handoff_context.context, send);
            }
        }.handoff);
    }

    pub fn publisher(self: *const Attempt, sender_handle: []const u8) action_publication.Publisher {
        return .{ .store = self.parts.store, .lifecycle = self.parts.lifecycle, .session = self.binding.session, .handle = sender_handle };
    }

    pub fn settle(self: *Attempt, resolution: Resolution) Delivered {
        return settleBinding(self.parts, self.labels, self.binding, self.token, resolution);
    }

    /// Takes the one terminal delivery right for this attempt. A caller that gets true must settle through `settleResults`.
    pub fn claimDelivery(self: *Attempt) bool {
        return self.parts.custody.claimTerminalDelivery(self.token);
    }

    pub fn handToServer(self: *Attempt, handle: store.ServerTaskHandle) !Closing {
        try self.parts.store.handActionToServer(self.binding, handle, self.parts.probes.storeFaults(.action_result));
        const claimed = self.claimDelivery();
        std.debug.assert(claimed);
        return self.close();
    }

    pub fn close(self: *Attempt) Closing {
        std.debug.assert(!self.parts.custody.holdsUndeliveredAction(self.token) or !self.parts.lifecycle.launchAllowed());
        self.parts.custody.detach(self.token) catch unreachable;
        return .{ .custody = self.parts.custody, .token = self.token };
    }
};

pub const Held = struct {
    parts: Parts,
    labels: Labels,
    binding: store.ActionAttemptBinding,

    pub fn stopped(self: *Held) Stop {
        const control = self.parts.store.actionSupersededByStop(self.binding) catch |err| {
            self.parts.lifecycle.fenceDispatch(self.labels.stop, err);
            return .fenced;
        };
        return if (control) |value| .{ .stopped = value } else .running;
    }

    pub fn settle(self: *Held, resolution: Resolution) Delivered {
        return settleBinding(self.parts, self.labels, self.binding, null, resolution);
    }
};

fn settleBinding(parts: Parts, labels: Labels, binding: store.ActionAttemptBinding, custody: ?execution.CustodyToken, resolution: Resolution) Delivered {
    return switch (resolution) {
        .text => |text| deliver(parts, binding, custody, text.code, text.evidence, .{ .text = text.text }, &.{}, null, labels.failure),
        .result => |result| deliver(parts, binding, custody, result.code, result.evidence, result.value, result.agents_md, result.retained, labels.result),
        .fence => |fence| fenceAt(parts, fence.phase, fence.fault),
    };
}

fn deliver(parts: Parts, binding: store.ActionAttemptBinding, custody: ?execution.CustodyToken, code: store.ActionResolutionCode, evidence: ?Evidence, value: tool_delivery.Value, agents_md: []const store.AgentsMdCandidate, retained: ?*tool_result.Result, phase: []const u8) Delivered {
    var kept = false;
    defer if (retained) |result_value| result_value.settleRetention(kept);
    if (custody) |token| if (!parts.custody.claimTerminalDelivery(token)) return .lost;
    const faults = parts.probes.storeFaults(.action_result);
    const settled: anyerror!store.ActionSettlement = if (tool_delivery.deliver(parts.store, .{ .attempt = .{
        .binding = binding,
        .agents_md = agents_md,
        .evidence = evidence,
    } }, code, value, faults)) |done| done.attempt else |err| err;
    return settledOutcome(parts, phase, settled, &kept);
}

pub const ResultItem = struct {
    binding: store.ActionAttemptBinding,
    code: store.ActionResolutionCode,
    evidence: ?Evidence = null,
    value: tool_delivery.Value,
    agents_md: []const store.AgentsMdCandidate = &.{},
    retained: *tool_result.Result,
};

/// Settles claimed results as one Store set. `delivered[i]` answers `items[i]`.
pub fn settleResults(parts: Parts, phase: []const u8, items: []const ResultItem, delivered: []Delivered) void {
    std.debug.assert(items.len >= 1 and items.len <= store.max_lanes and delivered.len == items.len);
    var set: [store.max_lanes]store.Store.ActionSettleItem = undefined;
    var answers: [store.max_lanes]anyerror!store.ActionSettlement = undefined;
    for (items, set[0..items.len]) |item, *slot| {
        slot.* = .{
            .binding = item.binding,
            .code = item.code,
            .result = .{ .evidence = item.evidence, .value = item.value, .agents_md = item.agents_md },
            .faults = parts.probes.storeFaults(.action_result),
        };
    }
    parts.store.settleActionAttemptSet(set[0..items.len], answers[0..items.len]);
    for (items, answers[0..items.len], delivered) |item, answer, *outcome| {
        var kept = false;
        outcome.* = settledOutcome(parts, phase, answer, &kept);
        item.retained.settleRetention(kept);
    }
}

fn settledOutcome(parts: Parts, phase: []const u8, settled: anyerror!store.ActionSettlement, kept: *bool) Delivered {
    const done = settled catch |err| return fenceAt(parts, phase, .{ .store = err });
    kept.* = done.kept;
    return switch (done.outcome) {
        .effect => .delivered,
        .session_stop => .session_stop,
    };
}

fn fenceAt(parts: Parts, phase: []const u8, fault: result_fault.Failure) Delivered {
    const err = switch (fault) {
        inline else => |value| value,
    };
    parts.lifecycle.fenceDispatch(phase, err);
    return .fenced;
}

pub const Closing = struct {
    custody: *execution.CustodyPool,
    token: execution.CustodyToken,

    pub fn finish(self: Closing) void {
        self.custody.cleanupComplete(self.token) catch unreachable;
    }
};

const SessionRef = @FieldType(@FieldType(store.ConfigureReply, "accepted"), "session");
const protocol = @import("protocol.zig");
const action_read = @import("action_read.zig");
const tool_record = @import("tool_record.zig");

const test_labels: Labels = .{
    .admission = "test admission",
    .custody = "test custody",
    .stop = "test stop",
    .result = "test result",
    .failure = "test failure",
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    storage: store.Store,
    session: SessionRef,
    selected: store.ReadyAction,
    lifecycle: server_host.Lifecycle,
    probes: server_host.Probes,
    records: [2]execution.CustodyRecord,
    custody: execution.CustodyPool,
    host: TestHost,

    fn open(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        try store.testing.testingSqliteStore(&self.storage, &self.tmp, std.testing.io);
        var root_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const root = root_buffer[0..try self.tmp.dir.realPath(std.testing.io, &root_buffer)];
        var configure = try store.testing.completeConfiguration("attempt-config", "", root, "model-a");
        configure.configuration.tools = try .of(&.{"read_image"});
        configure.configuration.permission_mode.state = .value;
        try configure.configuration.permission_mode.value.set("bypass");
        self.session = (try self.storage.configure(&configure, .{})).accepted.session;
        try store.testing.submitTestMessage(&self.storage, &self.tmp, "attempt-input", "attempt-message", self.session.slice(), "Read an image.");
        const model = (try self.storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&self.storage, &self.tmp, model, "attempt-call", &.{.{
            .item_id = "attempt-item",
            .name = "read_image",
            .encoded_call_id = "attempt-call",
            .decoded_call_id = "attempt-call",
            .encoded_arguments = "{\\\"path\\\":\\\"image.png\\\"}",
            .decoded_arguments = "{\"path\":\"image.png\"}",
        }});
        self.selected = (try self.storage.nextAction(.read_image, .{ .free_credit = .one, .mcp_open = false })).?;
        self.records = @splat(.{});
        self.custody = .initialize(&self.records);
        self.probes = .{};
        self.lifecycle = .init(std.testing.io, undefined, false, null, null);
        self.host = .{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = &self.storage };
    }

    fn fence(self: *Fixture) void {
        _ = self.lifecycle.advance(.stopping);
    }

    fn stopping(self: *const Fixture) bool {
        return self.lifecycle.stopping();
    }

    fn release(self: *Fixture, attempt: *Attempt) void {
        if (self.custody.holdsUndeliveredAction(attempt.token)) self.fence();
        attempt.close().finish();
    }

    fn parts(self: *Fixture) Parts {
        return .{ .store = &self.storage, .lifecycle = &self.lifecycle, .probes = &self.probes, .custody = &self.custody, .background_after_ms = 30_000 };
    }

    fn close(self: *Fixture) void {
        self.storage.close() catch unreachable;
        self.tmp.cleanup();
    }

    fn expectPending(self: *Fixture) !void {
        var read: action_read.Read = undefined;
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.selected.action_id }, &read);
        try std.testing.expect(std.meta.activeTag(read.status) == .pending);
    }

    fn expectResolved(self: *Fixture, code: []const u8, text: ?[]const u8) !void {
        var read: action_read.Read = undefined;
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.selected.action_id }, &read);
        try std.testing.expect(std.meta.activeTag(read.status) == .resolved);
        try std.testing.expectEqualStrings(code, read.status.resolved.resolution.code.slice());
        if (text) |expected| try std.testing.expectEqualStrings(expected, read.status.resolved.window.text.slice());
    }

    fn expectStillReady(self: *Fixture) !void {
        const again = (try self.storage.nextAction(.read_image, .{ .free_credit = .one, .mcp_open = false })).?;
        try std.testing.expectEqual(self.selected.action_id, again.action_id);
    }
};

const admit_timeout_ms = 300_000;

fn declinedOf(admission: Admission) !Declined {
    return switch (admission) {
        .declined => |declined| declined,
        .attempt => error.TestUnexpectedAdmission,
    };
}

fn admittedAttempt(fx: *Fixture) !Attempt {
    return switch (admit(fx.parts(), fx.selected, admit_timeout_ms, test_labels)) {
        .attempt => |attempt| attempt,
        else => error.TestUnexpectedAdmission,
    };
}

test "a failed Bash cohort call keeps every committed member's admission and each member's own error, and answers the rest with the call's error" {
    const Answer = anyerror!?u8;
    const Row = struct { failed: ?anyerror, answer: Answer, want: Answer };
    const rows = [_]Row{
        .{ .failed = null, .answer = 7, .want = 7 },
        .{ .failed = null, .answer = null, .want = null },
        .{ .failed = null, .answer = error.Member, .want = error.Member },
        .{ .failed = error.Call, .answer = 7, .want = 7 },
        .{ .failed = error.Call, .answer = null, .want = error.Call },
        .{ .failed = error.Call, .answer = error.Member, .want = error.Member },
    };
    for (rows) |row| {
        const got = memberAnswer(Answer, row.failed, row.answer);
        if (row.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
    }
}

test "a declined admission answers each caller's turn: bash waits for work, a hosted call retries a busy or refused admission" {
    const Row = struct { declined: Declined, caller: Declined.Caller, answer: TurnAdmission };
    const rows = [_]Row{
        .{ .declined = .busy, .caller = .bash, .answer = .no_work },
        .{ .declined = .none, .caller = .bash, .answer = .no_work },
        .{ .declined = .refused, .caller = .bash, .answer = .retry_later },
        .{ .declined = .unattached, .caller = .bash, .answer = .admitted },
        .{ .declined = .busy, .caller = .hosted_call, .answer = .retry_later },
        .{ .declined = .none, .caller = .hosted_call, .answer = .admitted },
        .{ .declined = .refused, .caller = .hosted_call, .answer = .retry_later },
        .{ .declined = .unattached, .caller = .hosted_call, .answer = .admitted },
    };
    for (rows) |row| try std.testing.expectEqual(row.answer, row.declined.answer(row.caller));
}

test "EXR-95 an admission that yields no attempt leaves no Store effect and holds no custody, and an admitted attempt holds custody until Closing.finish" {
    const Case = enum { busy, none, refused, admitted };
    for ([_]Case{ .busy, .none, .refused, .admitted }) |case| {
        var fx: Fixture = undefined;
        try fx.open();
        defer fx.close();
        switch (case) {
            .busy => {
                for (0..fx.records.len) |_| _ = fx.custody.reserve().?;
                try std.testing.expectEqual(Declined.busy, try declinedOf(admit(fx.parts(), fx.selected, admit_timeout_ms, test_labels)));
                try std.testing.expectEqual(fx.records.len, fx.custody.occupied());
                try fx.expectStillReady();
            },
            .none => {
                var first = try admittedAttempt(&fx);
                try std.testing.expectEqual(Declined.none, try declinedOf(admit(fx.parts(), fx.selected, admit_timeout_ms, test_labels)));
                try std.testing.expectEqual(@as(usize, 1), fx.custody.occupied());
                _ = first.settle(.{ .text = .{ .code = .succeeded, .text = "done" } });
                fx.release(&first);
                try std.testing.expectEqual(@as(usize, 0), fx.custody.occupied());
            },
            .refused => {
                try std.testing.expectEqual(Declined.refused, try declinedOf(admit(fx.parts(), fx.selected, 0, test_labels)));
                try std.testing.expectEqual(@as(usize, 0), fx.custody.occupied());
                try std.testing.expect(fx.stopping());
                try fx.expectStillReady();
            },
            .admitted => {
                var attempt = try admittedAttempt(&fx);
                try std.testing.expectEqual(fx.selected.action_id, attempt.binding.action_id);
                try std.testing.expectEqual(@as(usize, 1), fx.custody.occupied());
                try std.testing.expect(fx.custody.holdsUndeliveredAction(attempt.token));
                _ = attempt.settle(.{ .text = .{ .code = .succeeded, .text = "done" } });
                try std.testing.expect(!fx.custody.holdsUndeliveredAction(attempt.token));
                const closing = attempt.close();
                try std.testing.expectEqual(@as(usize, 1), fx.custody.occupied());
                closing.finish();
                try std.testing.expectEqual(@as(usize, 0), fx.custody.occupied());
                if (fx.custody.detach(attempt.token)) |_| return error.TestUnexpectedResult else |_| {}
            },
        }
    }
}

const Starts = struct { begun: usize = 0, fail: bool = false };

fn beginStart(starts: *Starts) !void {
    starts.begun += 1;
    if (starts.fail) return error.BeginRefused;
}

const Sender = struct { attempts: usize = 0, sent: bool = false };

fn sendOnThird(sender: *Sender) !void {
    sender.attempts += 1;
    if (sender.attempts == 3) sender.sent = true;
}

fn expectStarted(launch: Launch) !void {
    switch (launch) {
        .started => {},
        else => return error.TestUnexpectedLaunch,
    }
}

fn expectLaunchFailure(launch: Launch, want: enum { authority, handoff }, err: anyerror) !void {
    switch (launch) {
        .authority => |actual| {
            try std.testing.expectEqual(.authority, want);
            try std.testing.expectEqual(err, actual);
        },
        .handoff => |actual| {
            try std.testing.expectEqual(.handoff, want);
            try std.testing.expectEqual(err, actual);
        },
        .started => return error.TestUnexpectedLaunch,
    }
}

test "EXR-96 launch spends authority once, reports authority and handoff failures apart, and dispatch after a channel launch repeats until sent" {
    const Scenario = enum { first_launch, relaunch, gate_closed, superseded, begin_failed };
    const chosen: std.Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = 1_000 * std.time.ns_per_ms }, .clock = .awake };
    inline for ([_]Start{ .effect, .channel }) |start| {
        for ([_]Scenario{ .first_launch, .relaunch, .gate_closed, .superseded, .begin_failed }) |scenario| {
            var fx: Fixture = undefined;
            try fx.open();
            defer fx.close();
            var attempt = try admittedAttempt(&fx);
            var starts: Starts = .{ .fail = scenario == .begin_failed };
            switch (scenario) {
                .first_launch => {
                    try expectStarted(attempt.launch(start, chosen, &starts, beginStart));
                    try std.testing.expectEqual(@as(usize, 1), starts.begun);
                    if (start == .channel) {
                        var sender: Sender = .{};
                        var rounds: usize = 0;
                        while (!sender.sent) : (rounds += 1) {
                            if (rounds == 8) return error.DispatchNeverSent;
                            try attempt.dispatch(&sender, sendOnThird);
                        }
                        try std.testing.expectEqual(@as(usize, 3), sender.attempts);
                    }
                },
                .relaunch => {
                    try expectStarted(attempt.launch(start, chosen, &starts, beginStart));
                    try expectLaunchFailure(attempt.launch(start, chosen, &starts, beginStart), .authority, error.DispatchPermitConsumed);
                    try std.testing.expectEqual(@as(usize, 1), starts.begun);
                },
                .gate_closed => {
                    fx.fence();
                    if (start == .effect) {
                        try expectLaunchFailure(attempt.launch(start, chosen, &starts, beginStart), .handoff, error.HostDispatchSuppressed);
                        try std.testing.expectEqual(@as(usize, 0), starts.begun);
                    } else {
                        try expectStarted(attempt.launch(start, chosen, &starts, beginStart));
                        try std.testing.expectEqual(@as(usize, 1), starts.begun);
                        var sender: Sender = .{};
                        if (attempt.dispatch(&sender, sendOnThird)) |_| return error.TestUnexpectedResult else |err| try std.testing.expectEqual(error.HostDispatchSuppressed, err);
                        try std.testing.expectEqual(@as(usize, 0), sender.attempts);
                    }
                },
                .superseded => {
                    var stop = try store.testingCompleteSessionStop("attempt-stop", fx.session.slice());
                    try std.testing.expect(fx.storage.stopSession(&stop, .{}) == .accepted);
                    try expectLaunchFailure(attempt.launch(start, chosen, &starts, beginStart), .handoff, error.SupersededByControl);
                    try std.testing.expectEqual(@as(usize, 0), starts.begun);
                },
                .begin_failed => {
                    try expectLaunchFailure(attempt.launch(start, chosen, &starts, beginStart), .handoff, error.BeginRefused);
                    try std.testing.expectEqual(@as(usize, 1), starts.begun);
                },
            }
            fx.release(&attempt);
        }
    }
}

test "EXR-97 settle maps each Resolution to one Delivered outcome, and a fenced outcome fences dispatch" {
    const Case = enum { text, result, storage_full, fence };
    for ([_]Case{ .text, .result, .storage_full, .fence }) |case| {
        var fx: Fixture = undefined;
        try fx.open();
        defer fx.close();
        var attempt = try admittedAttempt(&fx);
        switch (case) {
            .text => {
                try std.testing.expectEqual(Delivered.delivered, attempt.settle(.{ .text = .{ .code = .succeeded, .text = "done" } }));
                try fx.expectResolved("succeeded", "done");
                try std.testing.expectEqual(Delivered.lost, attempt.settle(.{ .text = .{ .code = .succeeded, .text = "again" } }));
                try fx.expectResolved("succeeded", "done");
                try std.testing.expect(!fx.stopping());
            },
            .result => {
                const results: tool_result.Results = .{ .allocator = fx.host.allocator, .io = fx.host.io, .retention = fx.host.retention };
                const retained = try results.create(fx.selected.action_id, tool_record.Runner.read_image.resultProfile(false));
                try std.testing.expectEqual(Delivered.delivered, attempt.settle(.{ .result = .{ .code = .succeeded, .value = .{ .text = "answer" }, .retained = retained } }));
                retained.destroy();
                try fx.expectResolved("succeeded", null);
                try std.testing.expect(!fx.stopping());
            },
            .storage_full => {
                try std.testing.expectEqual(Delivered.delivered, attempt.settle(.storage_full));
                try fx.expectResolved("storage_failed", result_fault.storage_failed_text);
                try std.testing.expect(!fx.stopping());
            },
            .fence => {
                const resolution: Resolution = .{ .fence = .{ .phase = "test fence", .fault = .{ .store = error.InputOutput } } };
                try std.testing.expectEqual(Delivered.fenced, attempt.settle(resolution));
                try std.testing.expect(fx.stopping());
                try fx.expectPending();
            },
        }
        fx.release(&attempt);
    }
}

test "EXR-98 settleResults settles claimed results as one Store set and maps effect, session stop and a Store error to one outcome each" {
    const Case = enum { effect, session_stop, store_error };
    for ([_]Case{ .effect, .session_stop, .store_error }) |case| {
        var fx: Fixture = undefined;
        try fx.open();
        defer fx.close();
        var attempt = try admittedAttempt(&fx);
        const results: tool_result.Results = .{ .allocator = fx.host.allocator, .io = fx.host.io, .retention = fx.host.retention };
        const retained = try results.create(fx.selected.action_id, tool_record.Runner.read_image.resultProfile(false));
        defer retained.destroy();
        switch (case) {
            .effect => try std.testing.expect(attempt.claimDelivery()),
            .session_stop => {
                try std.testing.expect(attempt.claimDelivery());
                var stop = try store.testingCompleteSessionStop("attempt-stop", fx.session.slice());
                try std.testing.expect(fx.storage.stopSession(&stop, .{}) == .accepted);
            },
            .store_error => {
                // Settling the binding first makes the set's answer for the same binding a Store error.
                try std.testing.expectEqual(Delivered.delivered, attempt.settle(.{ .text = .{ .code = .succeeded, .text = "first" } }));
            },
        }
        const items = [_]ResultItem{.{ .binding = attempt.binding, .code = .succeeded, .value = .{ .text = "answer" }, .retained = retained }};
        var delivered: [1]Delivered = undefined;
        settleResults(fx.parts(), "test settle", &items, &delivered);
        switch (case) {
            .effect => {
                try std.testing.expectEqual(Delivered.delivered, delivered[0]);
                try fx.expectResolved("succeeded", null);
                try std.testing.expect(!fx.stopping());
            },
            .session_stop => {
                try std.testing.expectEqual(Delivered.session_stop, delivered[0]);
                try std.testing.expect(!fx.stopping());
            },
            .store_error => {
                try std.testing.expectEqual(Delivered.fenced, delivered[0]);
                try std.testing.expect(fx.stopping());
            },
        }
        try std.testing.expect(!attempt.claimDelivery());
        fx.release(&attempt);
    }
}
