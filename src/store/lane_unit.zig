const std = @import("std");
const assert = std.debug.assert;
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const admission = @import("domain/model_admission.zig");
const history = @import("domain/historical.zig");
const Step = core.SetItem;
const Client = core.LaneLoan;
const Submit = @import("domain/command.zig").SubmitMessage;
const transition = @import("transition.zig");
const model = @import("domain/model_settlement.zig");
const Bounded = @import("../bounded.zig").Bounded;
const action = @import("domain/action.zig");

const Control = @import("domain/action_control.zig").Control;
const Standing = struct {
    const rsql = @import("rsql.zig");
    const model_row = rsql.Read(.{
        .sql = "SELECT turn_id,attempt_ordinal,resolution_code IS NOT NULL AS resolved FROM model_call WHERE operation_id=?1 AND session_ref=?2",
        .Args = struct { operation_id: u64, session: []const u8 },
        .Row = struct { turn_id: u64, attempt_ordinal: u64, resolved: bool },
        .cardinality = .optional,
    });
    const newer = rsql.Read(.{
        .sql = "SELECT m.admission_id FROM admission m @index(admission_session_id) WHERE m.session_ref=?1 AND m.admission_id>?2 AND " ++
            @import("rules/rule.zig").render(@import("domain/sourced_input.zig").message("m")) ++ " ORDER BY m.admission_id LIMIT 1",
        .Args = struct { session: []const u8, cutoff: u64 },
        .Row = struct { admission_id: u64 },
        .cardinality = .optional,
    });
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Ordinary = error{};
    pub const Result = enum { current, retired, stopped, promote };

    check: core.Launch,
    call: model_row.Result = null,
    later: newer.Result = null,
    tool: action.dispatch_facts.Result = null,
    message: action.message_after_launch.Result = null,

    pub fn step(t: *Standing, r: *transition.Round(Standing), ran: ?rounds.At) !transition.Next(Standing) {
        const check = &t.check;
        const live = check.started();
        if (ran == null) {
            if (!live) r.read(newer, .{ .session = &check.watch.session, .cutoff = check.watch.cutoff }, &t.later);
            switch (check.binding) {
                .model => |*b| r.read(model_row, .{ .operation_id = b.operation_id, .session = &b.session }, &t.call),
                .action => |*b| {
                    r.read(action.dispatch_facts, .{ .action_id = b.action_id, .parent_operation_id = b.parent_operation_id, .session = &b.session }, &t.tool);
                    if (check.state == .live) r.read(action.message_after_launch, .{ .action_id = b.action_id, .session = &b.session, .cutoff = check.watch.cutoff }, &t.message);
                },
            }
            return .{ .round = .facts };
        }
        switch (check.binding) {
            .model => |b| {
                const row = t.call orelse return error.StaleAttemptBinding;
                if (row.turn_id != b.turn_id or row.attempt_ordinal != b.attempt_ordinal) return error.StaleAttemptBinding;
                if (row.resolved) return .{ .done = .retired };
            },
            .action => |b| {
                const row = t.tool orelse return .{ .done = .retired };
                if (row.turn_id.get() != b.turn_id) return error.StaleActionAttemptBinding;
                if (row.stopped) return .{ .done = .stopped };
                if (t.message) |m| if (m.present) return .{ .done = .promote };
            },
        }
        if (t.later != null) return error.MissingSupersession;
        return .{ .done = .current };
    }
};

const ContentReader = @import("domain/content.zig").ContentReader;
const Arguments = struct {
    entry: core.Entry,
    reader: @import("access.zig").Access(.read, error{}),
    source: *ContentReader,
    start: u64,
    into: []u8,
    result: anyerror!void = {},

    fn receive(a: *Arguments) !void {
        const window = &a.source.window;
        try a.reader.receiveRaw(@intCast(window.content_id), a.start, a.into);
        try window.verifyRange(a.start, a.into);
    }
};

const Survey = struct {
    entry: core.Entry,
    reader: @import("access.zig").Access(.survey, error{}),
    queued: @import("domain/readiness.zig").Ready.Queued,
    result: anyerror!void,
};

const Bash = struct {
    const T = action.AdmitNextBash;
    const Plan = transition.Plan(T);
    entry: core.Entry,
    run: Plan.Resumable,
    input: [1]T.Input,
    answer: [1]Plan.Answer,
    reservation: action.BashReservation,
    faults: core.Faults,
    result: anyerror!?action.ActionAttemptAdmission,

    fn of(step: *Step) *Bash {
        const run: *Plan.Resumable = @ptrCast(@alignCast(step.run));
        return @fieldParentPtr("run", run);
    }

    fn begin(step: *Step) bool {
        const b = of(step);
        b.entry = core.enter(@ptrCast(@alignCast(step.context)), .none) catch |err| {
            b.result = err;
            return false;
        };
        b.run.start(&b.entry, &b.input, &b.answer, .{ .credit = 1, .faults = b.faults, .before_commit = if (b.faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null });
        return true;
    }

    fn end(step: *Step) void {
        if (!step.began) return;
        const b = of(step);
        b.run.deinit();
        defer b.entry.release();
        b.result = b.entry.finish(error{}, b.gather());
    }

    fn gather(b: *Bash) !?action.ActionAttemptAdmission {
        const selected = try b.run.outcome;
        if (selected.slice().len == 0) return null;
        return switch (b.answer[0].verdict) {
            .committed => |launch| try launch.admit(b.input[0], b.reservation.out),
            .failed => |err| err,
            .gone, .declined => null,
            .deferred => unreachable,
        };
    }

    fn stamp(step: *Step) void {
        const b = of(step);
        b.result = Store.bashWatchedFrom(b.entry.lane, b.reservation.out, b.result catch return);
    }
};

const Admission = struct {
    shared: Store.AdmissionUnit.Shared,
    slot: Store.AdmissionUnit.Slot,

    fn begin(a: *Admission, lane: *Lane, kind: admission.ModelAdmissionKind, preparation: *admission.AdmissionPreparation, width: usize, start: ?history.RequestStart, faults: core.Faults) Step {
        assert(width > 0 and width <= 4);
        a.shared = .{ .kind = kind, .faults = faults, .start = start, .preparation = preparation, .skip = null, .left = width, .lanes_left = 1 };
        return a.slot.init(lane, &a.shared, 0);
    }
};

const LaunchBinding = @import("../attempt.zig").LaunchBinding;

const Terminal = struct {
    node: std.DoublyLinkedList.Node = .{},
    allocator: std.mem.Allocator,
    input: Unit.Failure,
    code: Bounded(96) = .{},
    detail: Bounded(512) = .{},

    fn binding(self: *const Terminal) LaunchBinding {
        return switch (self.input) {
            inline else => |item| .of(item.binding),
        };
    }

    fn own(self: *Terminal) !void {
        switch (self.input) {
            .action => |*a| {
                try self.detail.set(a.result.value.text);
                a.result.value.text = self.detail.slice();
            },
            .model => |*m| {
                try self.code.set(m.failure.code());
                if (m.failure.diagnostic()) |detail| try self.detail.set(detail);
                switch (m.failure) {
                    .uncorrelated => |*code| code.* = self.code.slice(),
                    .rejected => |*r| {
                        r.code = self.code.slice();
                        r.diagnostic = self.detail.slice();
                    },
                    inline else => |*r| r.code = self.code.slice(),
                }
            },
        }
    }

    fn destroy(node: *std.DoublyLinkedList.Node) void {
        const self: *Terminal = @fieldParentPtr("node", node);
        self.allocator.destroy(self);
    }
};

pub const Unit = struct {
    lane: *Lane,
    phase: Lane.Phase = .idle,
    step: Step = undefined,
    closing: core.GroupCommit = undefined,
    group: core.BatchExecutor.Begun = undefined,
    work: Work = undefined,
    failures: std.DoublyLinkedList = .{},
    saving_failure: bool = false,

    pub const Failure = union(enum) {
        action: Store.ActionSettleItem,
        model: struct { binding: core.AttemptBinding, failure: model.ModelFailure, disposition: model.ModelFailureClass, faults: core.Faults },
    };

    pub fn queueFailure(u: *Unit, allocator: std.mem.Allocator, failure: Failure) !void {
        const node = try allocator.create(Terminal);
        errdefer allocator.destroy(node);
        node.* = .{ .allocator = allocator, .input = failure };
        try node.own();
        u.failures.append(&node.node);
    }

    pub fn awaitingFailure(u: *const Unit, binding: LaunchBinding) bool {
        var cursor = u.failures.last;
        while (cursor) |node| : (cursor = node.prev) {
            const terminal: *Terminal = @fieldParentPtr("node", node);
            if (std.meta.eql(terminal.binding(), binding)) return true;
        }
        return false;
    }

    pub fn startFailure(u: *Unit) !bool {
        assert(u.idle());
        const node: *Terminal = @fieldParentPtr("node", u.failures.first orelse return false);
        switch (node.input) {
            .action => |a| try u.settleAction(a),
            .model => |*m| {
                assert(u.lane.homes(&m.binding.session));
                u.select(.failure);
                const f = &u.work.failure;
                u.beginStep(f.run.setItem(u.lane, &f.t, &.{
                    .entry = &f.run.entry,
                    .floor = u.lane.reportScratch(@import("domain/history_floor.zig").FloorSearch),
                    .io = u.lane.host.io,
                    .binding = m.binding,
                    .failure = &m.failure,
                    .disposition = &m.disposition,
                }, m.faults));
            },
        }
        u.saving_failure = true;
        return true;
    }

    const Work = union(enum) {
        survey: Survey,
        standing: struct { t: Standing, run: transition.Run(Standing) },
        promote: struct { t: Control, input: Control.Input, run: transition.Run(Control) },
        preflight: struct { caller: *Client, entry: core.Entry, reader: @import("access.zig").EdgeAccess(.read, error{}) },
        message: struct { caller: *Client, t: Submit, run: transition.Run(Submit) },
        bash: Bash,
        arguments: Arguments,
        admission: Admission,
        page: history.PageUnit,
        query: struct { t: history.PageQuery, scratch: history.PageQuery.Scratch, run: transition.Run(history.PageQuery) },
        seal: struct { t: history.RecordSeal, input: history.RecordSeal.Input, run: transition.Run(history.RecordSeal) },
        failure: struct { t: model.SettleFailure, run: transition.Run(model.SettleFailure) },
        model: Store.OutputUnit,
        action: Store.ActionUnit,
    };

    pub const Request = union(enum) {
        survey: struct { paused: bool, capacity: action.Capacity },
        client,
        arguments: struct { reader: *ContentReader, start: u64, into: []u8 },
        bash: struct { reservation: action.BashReservation, faults: core.Faults },
        admit: struct { kind: admission.ModelAdmissionKind, preparation: *admission.AdmissionPreparation, width: usize, first: ?history.RequestStart, faults: core.Faults },
        page: *history.RequestPage,
        model: Store.SettleItem,
        action: Store.ActionSettleItem,
    };

    pub fn submit(u: *Unit, request: Request) !bool {
        assert(u.idle());
        switch (request) {
            .survey => |input| {
                const lane = u.lane;
                u.select(.survey);
                const s = &u.work.survey;
                s.entry = try core.enter(lane, .none);
                s.reader.initResumable(&s.entry);
                s.queued = lane.beginSurvey(&s.reader, input.paused, input.capacity);
                s.reader.sendRound();
                u.enterPhase(.survey);
            },
            .client => return u.receive(),
            .arguments => |input| try u.readArguments(input.reader, input.start, input.into),
            .bash => |input| return u.pickBash(input.reservation, input.faults),
            .admit => |input| return u.admit(input.kind, input.preparation, input.width, input.first, input.faults),
            .page => |page| try u.read(page),
            .model => |item| try u.settleModel(item),
            .action => |item| try u.settleAction(item),
        }
        return true;
    }

    pub const Result = union(enum) {
        survey: anyerror!void,
        standing: struct { check: core.Launch, result: anyerror!Standing.Result },
        promote: anyerror!Control.Result,
        client,
        failure: struct { binding: LaunchBinding, result: anyerror!void },
        arguments: struct { reader: *ContentReader, start: u64, length: usize, result: anyerror!void },
        admission: struct { saved: []admission.AttemptAdmission, result: anyerror!usize, fallback: bool },
        page,
        model: struct { binding: core.AttemptBinding, result: Store.BashAdmissions.Answer },
        bash: Store.BashAdmissions.Answer,
        action: struct { binding: action.ActionAttemptBinding, result: anyerror!action.ActionSettlement },
    };

    pub fn completion(u: *Unit) Result {
        assert(u.idle());
        if (u.saving_failure) {
            u.saving_failure = false;
            const terminal: *Terminal = @fieldParentPtr("node", u.failures.popFirst().?);
            defer Terminal.destroy(&terminal.node);
            return .{ .failure = .{ .binding = terminal.binding(), .result = switch (u.work) {
                .failure => |*f| f.run.setAnswer(u.step),
                .action => |*a| if (a.run.setAnswer(u.step)) |_| {} else |err| err,
                else => unreachable,
            } } };
        }
        return switch (u.work) {
            .failure => unreachable,
            .survey => |*s| .{ .survey = s.result },
            .standing => |*s| .{ .standing = .{ .check = s.t.check, .result = s.run.answer } },
            .promote => |*p| .{ .promote = p.run.setAnswer(u.step) },
            .preflight, .message => .client,
            .arguments => |*a| .{ .arguments = .{ .reader = a.source, .start = a.start, .length = a.into.len, .result = a.result } },
            .admission => |*a| .{ .admission = .{ .saved = a.slot.admitted[0..a.slot.n], .result = a.slot.result, .fallback = a.slot.fallback } },
            .page, .seal, .query => .page,
            .model => |*m| .{ .model = .{ .binding = m.input.binding, .result = m.run.setAnswer(u.step) } },
            .bash => |*b| .{ .bash = if (u.step.completion.lost()) error.StoreFenced else b.result },
            .action => |*a| .{ .action = .{ .binding = a.input.binding, .result = a.run.setAnswer(u.step) } },
        };
    }

    pub fn attach(u: *Unit, wake: @import("../DispatchWake.zig").Sender) void {
        u.lane.attach(&u.phase, wake);
    }

    pub fn stop(u: *Unit) void {
        u.lane.stopInbox();
    }

    pub fn detach(u: *Unit) void {
        assert(u.idle());
        while (u.failures.popFirst()) |node| Terminal.destroy(node);
        u.lane.detach();
    }

    fn enterPhase(u: *Unit, phase: Lane.Phase) void {
        assert(switch (phase) {
            .idle => !u.idle(),
            .closing => u.phase == .running,
            .survey, .preflight, .arguments, .running => u.idle(),
        });
        u.phase = phase;
    }

    fn select(u: *Unit, comptime tag: std.meta.Tag(Work)) void {
        assert(u.idle());
        u.work = @unionInit(Work, @tagName(tag), undefined);
    }

    pub fn idle(u: *const Unit) bool {
        return u.phase == .idle;
    }

    pub fn reconcile(u: *Unit) bool {
        assert(u.idle());
        const check = u.lane.changedLaunch() orelse return false;
        u.select(.standing);
        const s = &u.work.standing;
        s.t = .{ .check = check };
        u.beginStep(s.run.readItem(u.lane, &s.t));
        return true;
    }

    pub fn promote(u: *Unit, binding: action.ActionAttemptBinding) void {
        assert(u.idle());
        u.select(.promote);
        const p = &u.work.promote;
        p.input = .{ .source = .{ .live_action = .{ .session = binding.session, .action_id = binding.action_id } }, .scratch = u.lane.reportScratch(Control.Scratch) };
        u.beginStep(p.run.setItem(u.lane, &p.t, &p.input, .{}));
    }

    pub fn receive(u: *Unit) bool {
        assert(u.idle());
        const lane = u.lane;
        const db = lane.host;
        const caller = lane.takeLoan() orelse return false;
        switch (caller.kind) {
            .message => {
                const job: *core.LaneMessage = @fieldParentPtr("loan", caller);
                u.select(.message);
                u.work.message.caller = caller;
                const m = &u.work.message;
                u.beginStep(m.run.setItem(lane, &m.t, &job.input, job.faults));
            },
            .preflight => {
                const query: *Store.PreflightRead = @fieldParentPtr("loan", caller);
                assert(db.bindToRef(query.session) == lane);
                u.select(.preflight);
                const pre = &u.work.preflight;
                pre.caller = caller;
                pre.entry = core.enter(lane, .none) catch |err| {
                    caller.finish(db.io, err);
                    return true;
                };
                pre.reader.initResumable(&pre.entry);
                query.queue(&pre.reader);
                pre.reader.sendRound();
                u.enterPhase(.preflight);
            },
        }
        return true;
    }

    pub fn readArguments(u: *Unit, source: *ContentReader, start: u64, into: []u8) !void {
        assert(u.idle() and source.active and source.lane == u.lane);
        const count = try source.window.fills(start, into);
        assert(count != 0);
        u.select(.arguments);
        u.work.arguments = .{ .entry = try core.enter(u.lane, .none), .reader = undefined, .source = source, .start = start, .into = into[0..count] };
        const a = &u.work.arguments;
        a.reader.initResumable(&a.entry);
        a.reader.sendRaw(@intCast(source.window.content_id), start, count);
        u.enterPhase(.arguments);
    }

    pub fn pickBash(u: *Unit, reservation: action.BashReservation, faults: core.Faults) !bool {
        const lane = u.lane;
        assert(u.idle());
        try action.validateTimeout(reservation.timeout_ms);
        var picks: [1]@import("../ready_set.zig").ActionPick = undefined;
        if (lane.ready.oldestBash(reservation.capacity, &picks).len == 0) return false;
        const pick = picks[0];
        assert(lane.homes(&pick.session));
        const io = lane.host.io;
        const sender = try action.BashOffer.sender(io);
        if (!try lane.beginAdmission(1)) return false;
        defer lane.endAdmission();
        if (lane.pendingLaunch(&pick.session) != null) return false;
        lane.selectSession(pick.session);
        u.select(.bash);
        const b = &u.work.bash;
        b.reservation = reservation;
        b.faults = faults;
        b.input[0] = .{ .id = pick.key, .session = pick.session, .capacity = reservation.capacity, .timeout_ms = reservation.timeout_ms, .handle = sender, .workspace = reservation.offer().workspace() };
        const member = lane.planMember(Bash.Plan, &b.run);
        u.beginStep(.{ .context = lane, .run = &b.run, .begin = Bash.begin, .end = Bash.end, .after = Bash.stamp, .advance = member.advance, .answered = member.answered, .awaitAnswer = member.awaitAnswer });
        return true;
    }

    pub fn admit(u: *Unit, kind: admission.ModelAdmissionKind, preparation: *admission.AdmissionPreparation, width: usize, start: ?history.RequestStart, faults: core.Faults) !bool {
        assert(u.idle());
        const lane = u.lane;
        if (!try lane.beginAdmission(width)) return false;
        defer lane.endAdmission();
        u.select(.admission);
        u.beginStep(u.work.admission.begin(u.lane, kind, preparation, width, start, faults));
        const slot = &u.work.admission.slot;
        for (slot.inputs[0..slot.width], 0..) |*input, i| {
            assert(u.lane.homes(&input.session));
            lane.selectSession(input.session);
            for (slot.inputs[0..i]) |*previous| assert(!std.mem.eql(u8, &input.session, &previous.session));
        }
        return true;
    }

    pub fn read(u: *Unit, page: *history.RequestPage) !void {
        assert(u.idle() and page.belongsTo(u.lane));
        u.select(.page);
        if (u.work.page.init(u.lane.host, page, 0)) |item| return u.beginStep(item);
        const question = page.read.?.question;
        if (question == .record_seal) {
            u.select(.seal);
            const seal = &u.work.seal;
            seal.input = page.sealInput();
            u.beginStep(seal.run.setItem(u.lane, &seal.t, &seal.input, .{}));
        } else {
            u.select(.query);
            const query = &u.work.query;
            query.t = .{ .view = page, .question = question, .data = &query.scratch };
            u.beginStep(query.run.readItem(u.lane, &query.t));
        }
    }

    pub fn finishPage(u: *Unit, page: *history.RequestPage) !void {
        switch (u.work) {
            .page => |*p| try p.finish(page, &u.step),
            .seal => |*seal| {
                try seal.run.setAnswer(u.step);
                page.keepRead(.{ .question = page.read.?.question, .answer = .record_seal });
            },
            .query => |*query| {
                try query.run.answer;
                query.t.finish();
            },
            else => unreachable,
        }
    }

    pub fn settleModel(u: *Unit, item: Store.SettleItem) !void {
        assert(u.idle() and u.lane.homes(&item.binding.session));
        u.select(.model);
        u.beginStep(try u.work.model.init(u.lane.host, item, 0));
    }

    pub fn settleAction(u: *Unit, item: Store.ActionSettleItem) !void {
        assert(u.idle() and u.lane.homes(&item.binding.session));
        u.select(.action);
        u.beginStep(try u.work.action.init(u.lane.host, item, 0));
    }

    fn beginStep(u: *Unit, step: Step) void {
        assert(step.context == @as(*anyopaque, u.lane));
        if (u.work != .page and u.work != .query and u.work != .standing) Lane.startBatch(u.lane);
        u.step = step;
        u.step.began = u.step.begin(&u.step);
        u.enterPhase(.running);
    }

    pub fn awaitForTesting(u: *Unit) void {
        comptime assert(@import("builtin").is_test);
        if (u.ready()) return;
        switch (u.phase) {
            .idle => unreachable,
            .survey => u.work.survey.reader.awaitAnswer(),
            .preflight => u.work.preflight.reader.awaitAnswer(),
            .arguments => unreachable,
            .running => u.step.awaitAnswer(u.step.run),
            .closing => u.closing.awaitAnswer(),
        }
    }

    pub fn ready(u: *Unit) bool {
        return switch (u.phase) {
            .idle => false,
            .survey => u.work.survey.reader.answered(),
            .preflight => u.work.preflight.reader.answered(),
            .arguments => u.work.arguments.reader.rawAnswered(),
            .running => !u.step.began or u.step.answered(u.step.run),
            .closing => !u.group.started or u.closing.answered(),
        };
    }

    pub fn advance(u: *Unit) bool {
        assert(!u.idle());
        const step = &u.step;
        const lane = u.lane;
        if (u.phase == .survey) {
            const s = &u.work.survey;
            if (!s.reader.answered()) return false;
            s.result = s.entry.finish(error{}, lane.finishSurvey(&s.reader, &s.queued));
            s.reader.deinit();
            s.entry.release();
            u.enterPhase(.idle);
            return true;
        }
        if (u.phase == .arguments) {
            const a = &u.work.arguments;
            if (!a.reader.rawAnswered()) return false;
            a.result = a.entry.finish(error{}, a.receive());
            a.reader.deinit();
            a.entry.release();
            u.enterPhase(.idle);
            return true;
        }
        if (u.phase == .preflight) {
            const pre = &u.work.preflight;
            if (!pre.reader.answered()) return false;
            const checked = pre.entry.finish(error{}, pre.reader.receiveRound());
            pre.reader.deinit();
            pre.entry.release();
            u.enterPhase(.idle);
            pre.caller.finish(lane.host.io, checked);
            return true;
        }
        var executor: core.BatchExecutor = .{ .lane = lane };
        if (u.phase == .running) {
            if (step.began and !step.advance(step.run)) return false;
            step.end(step);
            if (u.work == .page or u.work == .query or u.work == .standing) {
                step.completion = .{ .accepted = null };
                u.enterPhase(.idle);
                return true;
            }
            u.group = executor.beginGroup(null, .pass_idle, &u.closing);
            u.enterPhase(.closing);
        }
        if (u.group.started) switch (u.closing.advance()) {
            .pending => return false,
            .done => |outcome| u.group.outcome = outcome,
        };
        if (executor.endGroup(u.group)) {
            step.completion = .{ .accepted = if (lane.host.isFenced()) .committed_but_fenced else .durable };
            if (step.began) if (step.after) |after| after(step);
        } else {
            _ = @errorName(core.fence(lane.host, error.StoreFenced));
            step.completion = .rejected;
        }
        u.enterPhase(.idle);
        switch (u.work) {
            .action => |*a| if (!step.completion.lost()) lane.finishAttempt(.of(a.input.binding), null),
            .failure => |*f| if (!step.completion.lost()) lane.finishAttempt(.of(f.t.input.binding), null),
            .model => |*m| {
                if (m.run.setAnswer(step.*)) |next| {
                    lane.finishAttempt(.of(m.input.binding), next);
                } else |err| if (err == error.SupersededByControl) lane.finishAttempt(.of(m.input.binding), null);
            },
            .message => |*m| m.caller.finish(lane.host.io, m.run.setAnswer(step.*)),
            .admission => |*a| {
                const slot = &a.slot;
                for (slot.inputs[0..slot.width]) |*input| {
                    for (slot.admitted[0..slot.n]) |*saved| {
                        if (std.mem.eql(u8, &saved.session, &input.session) and !step.completion.lost()) {
                            lane.authorize(saved);
                            break;
                        }
                    } else lane.releaseSession(input.session);
                }
            },
            .bash => |*b| if (b.result catch null) |saved| {
                if (!step.completion.lost()) lane.authorize(saved);
            } else lane.releaseSession(b.input[0].session),
            else => {},
        }
        return true;
    }
};
