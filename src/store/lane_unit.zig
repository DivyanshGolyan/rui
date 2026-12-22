const std = @import("std");
const assert = std.debug.assert;
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const admission = @import("domain/model_admission.zig");
const history = @import("domain/historical.zig");

const Client = core.LaneLoan;
const Submit = @import("domain/command.zig").SubmitMessage;
const transition = @import("transition.zig");
const model = @import("domain/model_settlement.zig");
const Bounded = @import("../bounded.zig").Bounded;
const action = @import("domain/action.zig");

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

    fn begin(b: *Bash, lane: *Lane) bool {
        b.entry = core.enter(lane, .none) catch |err| {
            b.result = err;
            return false;
        };
        b.run.start(&b.entry, &b.input, &b.answer, .{ .credit = 1, .faults = b.faults, .before_commit = if (b.faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null });
        return true;
    }

    fn finish(b: *Bash) void {
        b.run.deinit();
        defer b.entry.release();
        b.result = b.entry.finish(error{}, b.gather());
    }

    fn gather(b: *Bash) !?action.ActionAttemptAdmission {
        const selected = try b.run.outcome;
        if (selected.slice().len == 0) return null;
        var result: Store.BashAdmissions.Answer = null;
        _ = try b.entry.lane.resolveBash(b.input[0], b.answer[0], b.reservation.out, &result);
        return result;
    }

    fn stamp(b: *Bash) void {
        b.result = Store.bashWatchedFrom(b.entry.lane, b.reservation.out, b.result catch return);
    }
};

const Terminal = struct {
    node: std.DoublyLinkedList.Node = .{},
    allocator: std.mem.Allocator,
    input: Unit.Failure,
    code: Bounded(96) = .{},
    detail: Bounded(512) = .{},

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
    began: bool = undefined,
    rejected: bool = false,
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

    pub fn startFailure(u: *Unit) !bool {
        assert(u.idle());
        const node: *Terminal = @fieldParentPtr("node", u.failures.first orelse return false);
        switch (node.input) {
            .action => |a| try u.settleAction(a),
            .model => |*m| {
                assert(u.lane.homes(&m.binding.session));
                u.select(.failure);
                const f = &u.work.failure;
                f.t = .{ .input = .{
                    .entry = &f.run.entry,
                    .floor = u.lane.reportScratch(@import("domain/history_floor.zig").FloorSearch),
                    .io = u.lane.host.io,
                    .binding = m.binding,
                    .failure = &m.failure,
                    .disposition = &m.disposition,
                } };
                u.beginWrite(f, m.faults);
            },
        }
        u.saving_failure = true;
        return true;
    }

    const Work = union(enum) {
        survey: Survey,
        preflight: struct { caller: *Client, entry: core.Entry, reader: @import("access.zig").EdgeAccess(.read, error{}) },
        message: struct { caller: *Client, t: Submit, run: transition.Run(Submit) },
        bash: Bash,
        arguments: Arguments,
        admission: Store.AdmissionUnit,
        page: history.PageUnit,
        query: struct { t: history.PageQuery, scratch: history.PageQuery.Scratch, run: transition.Run(history.PageQuery) },
        seal: struct { t: history.RecordSeal, run: transition.Run(history.RecordSeal) },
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
        client,
        failure: anyerror!void,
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
            defer Terminal.destroy(u.failures.popFirst().?);
            return .{ .failure = switch (u.work) {
                .failure => |*f| f.run.provenAnswer(u.lost()),
                .action => |*a| if (a.run.provenAnswer(u.lost())) |_| {} else |err| err,
                else => unreachable,
            } };
        }
        return switch (u.work) {
            .failure => unreachable,
            .survey => |*s| .{ .survey = s.result },
            .preflight, .message => .client,
            .arguments => |*a| .{ .arguments = .{ .reader = a.source, .start = a.start, .length = a.into.len, .result = a.result } },
            .admission => |*a| .{ .admission = .{ .saved = a.items(), .result = a.result, .fallback = a.fallback } },
            .page, .seal, .query => .page,
            .model => |*m| .{ .model = .{ .binding = m.t.input.binding, .result = m.run.provenAnswer(u.lost()) } },
            .bash => |*b| .{ .bash = if (u.lost()) error.StoreFenced else b.result },
            .action => |*a| .{ .action = .{ .binding = a.t.input.binding, .result = a.run.provenAnswer(u.lost()) } },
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
        u.rejected = false;
        u.work = @unionInit(Work, @tagName(tag), undefined);
    }

    pub fn idle(u: *const Unit) bool {
        return u.phase == .idle;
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
                m.t = .{ .input = job.input };
                u.beginWrite(m, job.faults);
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
        const lane = u.lane;
        const a = &u.work.arguments;
        a.* = .{ .entry = try core.enter(lane, .none), .reader = undefined, .source = source, .start = start, .into = into[0..count] };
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
        lane.selectSession(pick.session);
        u.select(.bash);
        const b = &u.work.bash;
        b.reservation = reservation;
        b.faults = faults;
        b.input[0] = .{ .id = pick.key, .session = pick.session, .capacity = reservation.capacity, .timeout_ms = reservation.timeout_ms, .handle = sender, .workspace = reservation.offer().workspace() };
        Lane.startBatch(lane);
        u.running(b.begin(lane));
        return true;
    }

    pub fn admit(u: *Unit, kind: admission.ModelAdmissionKind, preparation: *admission.AdmissionPreparation, width: usize, start: ?history.RequestStart, faults: core.Faults) !bool {
        assert(u.idle());
        const lane = u.lane;
        if (faults.admission_timing) |timing| timing.requested_ns = core.Faults.AdmissionTiming.now(lane.host.io);
        if (!try lane.beginAdmission(width)) return false;
        defer lane.endAdmission();
        u.select(.admission);
        const slot = &u.work.admission;
        Lane.startBatch(lane);
        u.running(slot.begin(lane, kind, preparation, width, start, faults));
        return true;
    }

    pub fn selectedCount(u: *const Unit) usize {
        assert(u.phase == .running);
        return u.work.admission.width;
    }

    pub fn read(u: *Unit, page: *history.RequestPage) !void {
        assert(u.idle() and page.belongsTo(u.lane));
        u.select(.page);
        if (u.work.page.init(u.lane.host, page)) {
            switch (u.work.page.unit) {
                inline else => |*p| u.running(p.run.beginUnit(u.lane, &p.t, .{})),
            }
            return;
        }
        const question = page.read.?.question;
        if (question == .record_seal) {
            u.select(.seal);
            const seal = &u.work.seal;
            seal.t = .{ .input = page.sealInput() };
            u.beginWrite(seal, .{});
        } else {
            u.select(.query);
            const query = &u.work.query;
            query.t = .{ .view = page, .question = question, .data = &query.scratch };
            u.running(query.run.beginUnit(u.lane, &query.t, .{}));
        }
    }

    pub fn finishPage(u: *Unit, page: *history.RequestPage) !void {
        switch (u.work) {
            .page => |*p| try p.finish(page),
            .seal => |*seal| {
                try seal.run.provenAnswer(u.lost());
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
        try u.work.model.init(u.lane.host, item);
        u.beginWrite(&u.work.model, item.faults);
    }

    pub fn settleAction(u: *Unit, item: Store.ActionSettleItem) !void {
        assert(u.idle() and u.lane.homes(&item.binding.session));
        u.select(.action);
        try u.work.action.init(u.lane.host, item);
        u.beginWrite(&u.work.action, item.faults);
    }

    fn beginWrite(u: *Unit, job: anytype, faults: core.Faults) void {
        Lane.startBatch(u.lane);
        u.running(job.run.beginUnit(u.lane, &job.t, faults));
    }

    fn running(u: *Unit, began: bool) void {
        u.began = began;
        u.enterPhase(.running);
    }

    pub fn lost(u: *const Unit) bool {
        assert(u.idle());
        return u.rejected;
    }

    const Poll = enum { ready, advance, wait };

    fn poll(u: *Unit, comptime op: Poll) bool {
        return switch (u.work) {
            .survey, .preflight, .arguments => unreachable,
            .page => |*page| switch (page.unit) {
                inline else => |*p| pollRun(&p.run, op),
            },
            inline else => |*job| pollRun(&job.run, op),
        };
    }

    fn pollRun(run: anytype, comptime op: Poll) bool {
        switch (op) {
            .ready => return run.answered(),
            .advance => return run.settled(),
            .wait => run.awaitAnswer(),
        }
        return true;
    }

    fn finishRun(u: *Unit) void {
        if (u.work == .admission) return u.work.admission.finish(u.lane, u.began);
        if (!u.began) return;
        switch (u.work) {
            .survey, .preflight, .arguments, .admission => unreachable,
            .page => |*page| switch (page.unit) {
                inline else => |*p| p.run.finishUnit(),
            },
            .model => |*m| m.finish(u.lane),
            .bash => |*b| b.finish(),
            inline else => |*job| job.run.finishUnit(),
        }
    }

    pub fn awaitForTesting(u: *Unit) void {
        comptime assert(@import("builtin").is_test);
        if (u.ready()) return;
        switch (u.phase) {
            .idle => unreachable,
            .survey => u.work.survey.reader.awaitAnswer(),
            .preflight => u.work.preflight.reader.awaitAnswer(),
            .arguments => unreachable,
            .running => _ = u.poll(.wait),
            .closing => u.closing.awaitAnswer(),
        }
    }

    pub fn ready(u: *Unit) bool {
        return switch (u.phase) {
            .idle => false,
            .survey => u.work.survey.reader.answered(),
            .preflight => u.work.preflight.reader.answered(),
            .arguments => u.work.arguments.reader.rawAnswered(),
            .running => !u.began or u.poll(.ready),
            .closing => !u.group.started or u.closing.answered(),
        };
    }

    pub fn advance(u: *Unit) bool {
        assert(!u.idle());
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
            if (u.began and !u.poll(.advance)) return false;
            u.finishRun();
            if (u.work == .page or u.work == .query) {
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
        if (executor.endGroup(u.group) and (u.group.started or !lane.host.isFenced())) {
            if (u.began) switch (u.work) {
                .model => |*m| m.stamp(lane, .group),
                .bash => |*b| b.stamp(),
                else => {},
            };
        } else {
            _ = @errorName(core.fence(lane.host, error.StoreFenced));
            u.rejected = true;
        }
        u.enterPhase(.idle);
        switch (u.work) {
            .action => |*a| if (!u.lost()) lane.finishAttempt(a.t.input.binding, null),
            .failure => |*f| if (!u.lost()) lane.finishAttempt(f.t.input.binding, null),
            .model => |*m| {
                if (m.run.provenAnswer(u.lost())) |next| {
                    lane.finishAttempt(m.t.input.binding, if (next) |saved| saved.permit.binding else null);
                } else |err| if (err == error.SupersededByControl) lane.finishAttempt(m.t.input.binding, null);
            },
            .message => |*m| m.caller.finish(lane.host.io, m.run.provenAnswer(u.lost())),
            .admission => |*slot| slot.resolve(lane, u.lost()),
            .bash => |*b| if (b.result catch null) |saved| {
                if (!u.lost()) lane.authorize(saved.permit.binding);
            } else lane.releaseSession(b.input[0].session),
            else => {},
        }
        return true;
    }
};
