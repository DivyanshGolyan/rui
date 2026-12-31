const std = @import("std");
const execution = @import("execution.zig");
const store = @import("store.zig");
const result_fault = @import("result_fault.zig");
const server_host = @import("server_host.zig");
const tool_result = @import("tool_result.zig");

pub const launchDeferred = server_host.Lifecycle.launchDeferred;

pub const Revoked = enum { absent, retired, settling };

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

pub const Stop = union(enum) {
    running,
    stopped: store.SupersedingControl,
    fenced,
};

pub const Start = enum { effect, channel };

const Evidence = @import("diagnostic.zig").Evidence;

const TextResolution = struct {
    code: store.ActionResolutionCode,
    evidence: ?Evidence = null,
    text: []const u8,

    fn stored(self: TextResolution) store.Store.AttemptResult {
        return .{ .value = .{ .text = self.text }, .evidence = self.evidence };
    }
};

pub const Resolution = union(enum) {
    text: TextResolution,
    result: struct { code: store.ActionResolutionCode, evidence: ?Evidence = null, value: tool_result.Value, retained: *tool_result.Result },
    fence: struct { phase: []const u8, fault: result_fault.Failure },

    pub const storage_full: Resolution = storageFull(.possible);

    pub fn submit(resolution: Resolution, unit: *store.LaneUnit, parts: Parts, binding: store.ActionAttemptBinding, custody: ?execution.CustodyToken) !void {
        if (resolution == .fence) {
            _ = fenceAt(parts, resolution.fence.phase, resolution.fence.fault);
            return error.StoreFenced;
        }
        if (custody) |token| if (!parts.custody.claimTerminalDelivery(token)) return error.DuplicateTerminalDelivery;
        const faults = parts.probes.storeFaults(.action_result);
        try unit.settleAction(switch (resolution) {
            .text => |t| .{ .binding = binding, .code = t.code, .result = t.stored(), .faults = faults },
            .result => |r| .{ .binding = binding, .code = r.code, .result = .{ .value = r.value, .evidence = r.evidence }, .faults = faults },
            .fence => unreachable,
        }, false);
    }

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

pub fn attachSettled(parts: Parts, token: execution.CustodyToken, labels: Labels, settled: anytype) !?Attempt {
    var admission = (settled catch |err| {
        parts.custody.releaseUnused(token) catch unreachable;
        return err;
    }) orelse {
        parts.custody.releaseUnused(token) catch unreachable;
        return null;
    };
    const binding = parts.custody.attach(token, &admission.permit) catch |err| {
        parts.custody.releaseUnused(token) catch unreachable;
        parts.lifecycle.fenceDispatch(labels.custody, err);
        return null;
    };
    return .{ .parts = parts, .token = token, .labels = labels, .binding = binding, .admission = admission.watch, .ordered = admission.ordered, .background_after_ms = parts.background_after_ms };
}

pub const Attempt = struct {
    parts: Parts,
    token: execution.CustodyToken,
    labels: Labels,
    binding: store.ActionAttemptBinding,
    background_after_ms: ?u64,
    admission: ?store.MessageCutoff = null,
    ordered: bool = false,
    stage: Stage = .admitted,

    const Stage = enum { admitted, opened, began };

    pub fn acknowledge(self: *const Attempt, unit: ?*store.LaneUnit) !void {
        if (!self.ordered) return;
        if (unit) |u| {
            _ = try u.submit(.{ .handoff = .{ .binding = self.binding, .faults = .{} } });
        } else try self.parts.store.acknowledgeAction(self.binding, .{});
    }

    pub fn retryLaunch(self: *const Attempt, err: anyerror) bool {
        return self.parts.lifecycle.retryLaunch(err);
    }

    pub fn stopped(self: *Attempt) Stop {
        const control = self.parts.store.actionSupersededByStop(self.binding) catch |err| {
            self.parts.lifecycle.storeFailure(self.parts.store, self.labels.stop, err);
            return .fenced;
        };
        return if (control) |value| .{ .stopped = value } else .running;
    }

    pub fn launchDurable(self: *Attempt, comptime start: Start, now: std.Io.Clock.Timestamp, ticket: ?store.Ticket, context: anytype, comptime begin: anytype) Launch {
        const independent_home = self.parts.store.independentHome(&self.binding.session);
        if (independent_home) self.parts.lifecycle.tryLaunch() catch |err| return .{ .handoff = err };
        defer if (independent_home) self.parts.lifecycle.endLaunch();
        if (independent_home and !self.parts.store.bindTo(&self.binding.session).available()) return .{ .handoff = error.LaunchDeferred };
        self.parts.store.withActionStart(self.binding, ticket, self.admission, start == .channel, .{ .attempt = self, .context = context, .now = now, .held = independent_home }, struct {
            fn handoff(handoff_context: anytype, watch: store.MessageCutoff) !void {
                const attempt = handoff_context.attempt;
                if (!handoff_context.held and start == .effect) {
                    try attempt.parts.lifecycle.withEffectLaunch(handoff_context, startEffect);
                } else try startEffect(handoff_context);
                try attempt.parts.custody.watchMessages(attempt.token, watch);
            }

            fn startEffect(c: anytype) !void {
                const attempt = c.attempt;
                try attempt.parts.custody.consumeLaunchAuthority(attempt.token, .{ .action = attempt.binding }, c.now, attempt.background_after_ms);
                try begin(c.context);
            }
        }.handoff) catch |err| return switch (err) {
            error.DispatchPermitConsumed, error.ForeignLaunchAuthority, error.StaleCustody => .{ .authority = err },
            else => .{ .handoff = err },
        };
        self.stage = switch (start) {
            .effect => .began,
            .channel => .opened,
        };
        return .started;
    }

    pub fn resumeEffect(self: *const Attempt, context: anytype, comptime perform: anytype) !void {
        std.debug.assert(self.stage == .began);
        const parts = self.parts;
        if (parts.store.independentHome(&self.binding.session)) {
            try parts.lifecycle.tryLaunch();
            defer parts.lifecycle.endLaunch();
            try parts.custody.checkAttached(self.token, .{ .action = self.binding });
            return parts.store.withActionDispatchHandoff(self.binding, context, perform);
        }
        try parts.store.withActionDispatchHandoff(self.binding, .{ .lifecycle = parts.lifecycle, .input = context }, struct {
            fn resumeLaunch(c: anytype) !void {
                try c.lifecycle.withEffectLaunch(c.input, perform);
            }
        }.resumeLaunch);
    }

    pub fn dispatch(self: *Attempt, context: anytype, comptime send: anytype) !@TypeOf(send(context)) {
        std.debug.assert(self.stage == .opened);
        const Write = struct {
            lifecycle: *server_host.Lifecycle,
            result: @TypeOf(send(context)) = undefined,
            input: @TypeOf(context),

            fn run(write: *@This()) !void {
                write.result = send(write.input);
            }

            fn takeCustody(write: *@This()) !bool {
                try write.run();
                return write.result != .waiting;
            }

            fn handoff(write: *@This()) !void {
                try write.lifecycle.withEffectLaunch(write, run);
            }
        };
        var write: Write = .{ .lifecycle = self.parts.lifecycle, .input = context };
        if (self.parts.store.independentHome(&self.binding.session)) {
            try self.parts.lifecycle.tryLaunch();
            defer self.parts.lifecycle.endLaunch();
            try self.parts.custody.checkAttached(self.token, .{ .action = self.binding });
            try self.parts.store.dispatchChannel(self.binding, &write, Write.takeCustody);
        } else {
            try self.parts.store.withActionDispatchHandoff(self.binding, &write, Write.handoff);
        }
        return write.result;
    }

    pub fn fence(self: *const Attempt, phase: []const u8, fault: result_fault.Failure) Delivered {
        return fenceAt(self.parts, phase, fault);
    }

    pub fn settleText(self: *const Attempt, text: TextResolution) Delivered {
        const parts = self.parts;
        if (!parts.custody.claimTerminalDelivery(self.token)) return .lost;
        const faults = parts.probes.storeFaults(.action_result);
        const settled = parts.store.settleActionAttemptResult(self.binding, text.code, text.stored(), faults) catch |err| return self.fence(self.labels.failure, .{ .store = err });
        return switch (settled.outcome) {
            .effect => .delivered,
            .session_stop => .session_stop,
        };
    }

    pub fn close(self: *Attempt) Closing {
        std.debug.assert(!self.parts.custody.holdsUndeliveredAction(self.token) or !self.parts.lifecycle.launchAllowed());
        self.parts.custody.detach(self.token) catch unreachable;
        return .{ .custody = self.parts.custody, .token = self.token };
    }
};

fn fenceAt(parts: Parts, phase: []const u8, fault: result_fault.Failure) Delivered {
    switch (fault) {
        .store => |err| parts.lifecycle.storeFailure(parts.store, phase, err),
        .source, .capture => |err| parts.lifecycle.fenceDispatch(phase, err),
    }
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
const read_image = @import("product").bundled.image;
const chosen: std.Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = 1_000 * std.time.ns_per_ms }, .clock = .awake };

const Fixture = struct {
    tmp: std.testing.TmpDir,
    storage: store.Store,
    session: SessionRef,
    selected: store.ReadyAction,
    lifecycle: server_host.Lifecycle,
    probes: server_host.Probes,
    records: [2]execution.CustodyRecord,
    custody: execution.CustodyPool,
    unit: store.LaneUnit,
    used: std.atomic.Value(u64),
    retention: @import("output_retention.zig").Queue,

    fn open(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try store.testing.testingSqliteStore(&self.storage, &self.tmp, std.testing.io);
        errdefer self.storage.close() catch unreachable;
        var configure = try store.testing.completeConfiguration("attempt-config", "", "model-a");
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
            .encoded_arguments = "{\\\"path\\\":\\\"/image.png\\\"}",
            .decoded_arguments = "{\"path\":\"/image.png\"}",
        }});
        self.records = @splat(.{});
        self.custody = .initialize(&self.records);
        self.probes = .{};
        self.used = .init(0);
        self.retention = .initialize(std.testing.io, "", .{ .used = &self.used, .limit = 0 }, &.{});
        self.attach();
        errdefer self.detach();
        self.selected = (try store.testing.pickHomeTool(&self.unit)).?.read_image;
    }

    fn attach(self: *Fixture) void {
        self.lifecycle = .init(std.testing.io, undefined, false, null, self.storage.launchGate());
        self.unit.init(self.storage.bindToRef(self.session.slice()));
        self.unit.attach(self.lifecycle.dispatchSender());
    }

    fn results(self: *Fixture) tool_result.Results {
        return .{ .allocator = std.testing.allocator, .io = std.testing.io, .retention = &self.retention };
    }

    fn admit(self: *Fixture) !?Attempt {
        const token = self.custody.reserve().?;
        var input: store.LaneUnit.LocalInput = undefined;
        try std.testing.expect(try self.unit.submit(.{ .hosted_admit = .{
            .selected = self.selected,
            .timeout_ms = read_image.timeout_ms,
            .local = &input,
            .faults = self.probes.storeFaults(.attempt_admission),
        } }));
        self.unit.settleForTesting();
        return attachSettled(self.parts(), token, read_image.labels, self.unit.completion().hosted_admit);
    }

    fn stopSession(self: *Fixture) !void {
        var stop: store.testing.LaneStop = .{};
        try stop.enqueue(self.unit.lane, self.session.slice());
        try std.testing.expect(self.unit.receive(false));
        self.unit.settleForTesting();
        try stop.job.loan.wait(std.testing.io);
        try std.testing.expect(stop.job.reply == .accepted);
    }

    fn detach(self: *Fixture) void {
        self.unit.stop();
        self.unit.detach();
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

    fn closeStore(self: *Fixture) void {
        if (self.storage.independentHome(&self.selected.session)) self.detach();
        self.storage.close() catch unreachable;
    }

    fn close(self: *Fixture) void {
        self.closeStore();
        self.tmp.cleanup();
    }

    fn expectPending(self: *Fixture) !void {
        var read: action_read.Read = undefined;
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.selected.action_id }, &read);
        try std.testing.expectEqual(.attempted, read.status.pending);
    }

    fn expectResolved(self: *Fixture, code: []const u8, text: []const u8) !void {
        var read: action_read.Read = undefined;
        try self.storage.readAction(&.{ .session = self.session, .action_id = self.selected.action_id }, &read);
        try std.testing.expect(std.meta.activeTag(read.status) == .resolved);
        try std.testing.expectEqualStrings(code, read.status.resolved.resolution.code.slice());
        try std.testing.expectEqualStrings(text, read.status.resolved.window.text.slice());
    }

    fn expectStillReady(self: *Fixture) !void {
        const again = (try store.testing.pickHomeTool(&self.unit)).?.read_image;
        try std.testing.expectEqual(self.selected.action_id, again.action_id);
    }
};

test "EXR-95 full custody leaves the call ready" {
    var fx: Fixture = undefined;
    try fx.open();
    defer fx.close();
    var local: @import("product").bundled.hosted.Local = .{};
    var held: [fx.records.len]execution.CustodyToken = undefined;
    for (&held) |*token| token.* = fx.custody.reserve().?;
    try local.admit(.read_image, fx.parts(), fx.results(), fx.selected, &fx.unit, &.{});
    try std.testing.expect(!local.any() and fx.unit.idle());
    for (held) |token| try fx.custody.releaseUnused(token);
    try fx.expectStillReady();
}

test "EXR-95 a failed admission commit releases custody and leaves the call ready after restart" {
    var fx: Fixture = undefined;
    try fx.open();
    defer fx.tmp.cleanup();
    {
        defer fx.closeStore();
        fx.probes.arm(.attempt_before_commit);
        try std.testing.expectError(error.InjectedAttemptCommitFailure, fx.admit());
        try std.testing.expectEqual(0, fx.custody.occupied());
    }
    try store.testing.testingSqliteStore(&fx.storage, &fx.tmp, std.testing.io);
    fx.attach();
    defer fx.closeStore();
    try fx.expectStillReady();
}

test "EXR-95 a repeated selection leaves only the admitted attempt in custody through Closing.finish" {
    var fx: Fixture = undefined;
    try fx.open();
    defer fx.close();
    var attempt = (try fx.admit()).?;
    try std.testing.expectEqual(fx.selected.action_id, attempt.binding.action_id);
    const ticket = try fx.storage.durableTicketFor(&attempt.binding.session, false);
    var starts: Starts = .{};
    try std.testing.expectEqual(Launch.started, attempt.launchDurable(.effect, chosen, ticket, &starts, beginStart));
    try std.testing.expect(try fx.admit() == null);
    try std.testing.expectEqual(1, fx.custody.occupied());
    try std.testing.expect(fx.custody.holdsUndeliveredAction(attempt.token));
    const resolution: Resolution = .{ .text = .{ .code = .succeeded, .text = "done" } };
    try resolution.submit(&fx.unit, fx.parts(), attempt.binding, attempt.token);
    fx.unit.settleForTesting();
    try std.testing.expectEqual(.effect, (try fx.unit.completion().action.result).outcome);
    try std.testing.expect(!fx.custody.holdsUndeliveredAction(attempt.token));
    try std.testing.expectError(error.DuplicateTerminalDelivery, resolution.submit(&fx.unit, fx.parts(), attempt.binding, attempt.token));
    const closing = attempt.close();
    try std.testing.expectEqual(1, fx.custody.occupied());
    closing.finish();
    try std.testing.expectEqual(0, fx.custody.occupied());
    try std.testing.expectError(error.InvalidCustodyTransition, fx.custody.detach(attempt.token));
}

const Starts = struct { begun: usize = 0, fail: bool = false };

fn beginStart(starts: *Starts) !void {
    starts.begun += 1;
    if (starts.fail) return error.BeginRefused;
}

const TestWrite = enum { waiting, partial, complete, failed };

fn sendForTesting(write: anytype) TestWrite {
    write.count.* += 1;
    return write.result;
}

test "EXR-96 launch spends authority once and distinguishes a failed handoff from a spent permit" {
    inline for ([_]Start{ .effect, .channel }) |start| {
        for ([_]bool{ false, true }) |fail| {
            var fx: Fixture = undefined;
            try fx.open();
            defer fx.close();
            var attempt = (try fx.admit()).?;
            defer fx.release(&attempt);
            const ticket = try fx.storage.durableTicketFor(&attempt.binding.session, false);
            var starts: Starts = .{ .fail = fail };
            const first = attempt.launchDurable(start, chosen, ticket, &starts, beginStart);
            try std.testing.expectEqual(if (fail) Launch{ .handoff = error.BeginRefused } else Launch.started, first);
            const second = attempt.launchDurable(start, chosen, ticket, &starts, beginStart);
            try std.testing.expectEqual(if (fail) Launch{ .authority = error.DispatchPermitConsumed } else Launch{ .handoff = error.MissingLaunchAuthority }, second);
            try std.testing.expectEqual(1, starts.begun);
        }
    }
}

test "EXR-96 a stopping Host or a Session stop prevents both effect and channel launch" {
    inline for ([_]Start{ .effect, .channel }) |start| {
        for ([_]enum { host, session }{ .host, .session }) |stop| {
            var fx: Fixture = undefined;
            try fx.open();
            defer fx.close();
            var attempt = (try fx.admit()).?;
            defer fx.release(&attempt);
            const ticket = try fx.storage.durableTicketFor(&attempt.binding.session, false);
            var starts: Starts = .{};
            switch (stop) {
                .host => fx.fence(),
                .session => try fx.stopSession(),
            }
            const launch = attempt.launchDurable(start, chosen, ticket, &starts, beginStart);
            try std.testing.expectEqual(0, starts.begun);
            try std.testing.expect(fx.custody.holdsUndeliveredAction(attempt.token));
            switch (stop) {
                .host => {
                    try std.testing.expectEqual(Launch{ .handoff = error.HostDispatchSuppressed }, launch);
                    fx.detach();
                    try fx.expectPending();
                },
                .session => {
                    try std.testing.expectEqual(Launch{ .handoff = error.LaunchDeferred }, launch);
                    try std.testing.expect(fx.unit.reconcile());
                    fx.unit.settleForTesting();
                    try std.testing.expectEqual(.stopped, try fx.unit.completion().standing.result);
                },
            }
        }
    }
}

test "EXR-96 an open channel returns each write outcome and protects a partial send from supersession" {
    for ([_]bool{ false, true }) |served| {
        for ([_]TestWrite{ .waiting, .complete, .failed }) |last| {
            var fx: Fixture = undefined;
            try fx.open();
            defer fx.close();
            var attempt = (try fx.admit()).?;
            defer fx.release(&attempt);
            const ticket = try fx.storage.durableTicketFor(&attempt.binding.session, false);
            var starts: Starts = .{};
            try std.testing.expectEqual(Launch.started, attempt.launchDurable(.channel, chosen, ticket, &starts, beginStart));
            try std.testing.expectEqual(1, starts.begun);
            if (!served) fx.detach();
            var writes: usize = 0;
            const pending = .{ .count = &writes, .result = TestWrite.waiting };
            try std.testing.expectEqual(.waiting, try attempt.dispatch(pending, sendForTesting));
            if (served) try std.testing.expect(fx.unit.lane.pendingLaunch(fx.session.slice()) != null);
            if (last == .waiting) {
                fx.fence();
                try std.testing.expectError(error.HostDispatchSuppressed, attempt.dispatch(pending, sendForTesting));
                try std.testing.expectEqual(1, writes);
                if (served) fx.detach();
                try fx.expectPending();
                continue;
            }
            for ([_]TestWrite{ .partial, last }) |result| {
                try std.testing.expectEqual(result, try attempt.dispatch(.{ .count = &writes, .result = result }, sendForTesting));
                if (served) try std.testing.expect(fx.unit.lane.pendingLaunch(fx.session.slice()) == null);
            }
            try std.testing.expectEqual(3, writes);
        }
    }
}

test "EXR-97 after lane shutdown an Attempt delivers text once, yields to stop or fences dispatch" {
    const Case = enum { text, session_stop, storage_full, store_failure, fence };
    for (std.enums.values(Case)) |case| {
        var fx: Fixture = undefined;
        try fx.open();
        defer fx.tmp.cleanup();
        {
            defer fx.closeStore();
            var attempt = (try fx.admit()).?;
            if (case == .session_stop) try fx.stopSession();
            _ = fx.lifecycle.advance(.ending);
            fx.detach();
            switch (case) {
                .text => {
                    try std.testing.expectEqual(Delivered.delivered, attempt.settleText(.{ .code = .succeeded, .text = "done" }));
                    try fx.expectResolved("succeeded", "done");
                    try std.testing.expectEqual(Delivered.lost, attempt.settleText(.{ .code = .succeeded, .text = "again" }));
                    try fx.expectResolved("succeeded", "done");
                    try std.testing.expect(!fx.stopping());
                },
                .session_stop => {
                    try std.testing.expectEqual(Delivered.session_stop, attempt.settleText(.{ .code = .succeeded, .text = "late" }));
                    try fx.expectResolved("cancelled", "Stopped before this image read completed.");
                    try std.testing.expect(!fx.stopping());
                },
                .storage_full => {
                    try std.testing.expectEqual(Delivered.delivered, attempt.settleText(Resolution.storage_full.text));
                    try fx.expectResolved("storage_failed", result_fault.storage_failed_text);
                    try store.testing.expectActionEvidence(&fx.storage, fx.session.slice(), fx.selected.action_id, .attempted, .{
                        .primary = .{ .cause = .{ .storage = .capacity }, .effect = .possible },
                        .capture = .failed,
                    });
                    try std.testing.expect(!fx.stopping());
                },
                .store_failure => {
                    fx.probes.arm(.result_before_commit);
                    try std.testing.expectEqual(Delivered.fenced, attempt.settleText(.{ .code = .failed, .text = "failed" }));
                    try std.testing.expect(fx.stopping());
                    try std.testing.expectEqual(Delivered.lost, attempt.settleText(.{ .code = .failed, .text = "again" }));
                    try std.testing.expect(fx.storage.isFenced());
                },
                .fence => {
                    try std.testing.expectEqual(Delivered.fenced, attempt.fence("test fence", .{ .store = error.InputOutput }));
                    try std.testing.expect(fx.stopping());
                    try fx.expectPending();
                },
            }
            fx.release(&attempt);
            try std.testing.expectEqual(0, fx.custody.occupied());
        }
        if (case == .store_failure) {
            try store.testing.testingSqliteStore(&fx.storage, &fx.tmp, std.testing.io);
            defer fx.closeStore();
            try fx.expectPending();
        }
    }
}
