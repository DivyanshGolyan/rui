const std = @import("std");
const assert = std.debug.assert;
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const admission = @import("domain/model_admission.zig");
const history = @import("domain/historical.zig");
const Step = core.SetItem;
const Client = core.LaneLoan;
const commands = @import("domain/command.zig");

fn Writing(comptime T: type) type {
    return struct {
        const operation: Client.Operation = T.client_operation;
        job: *core.Mutation(T),
        t: T,
        run: transition.Run(T),

        fn finish(w: *@This(), lane: *Lane, step: Step) void {
            const answer = w.run.setAnswer(step);
            if (T.Result == void) return lane.finishLoan(&w.job.loan, answer);
            w.job.reply = Store.noteControl(lane, answer catch .infrastructure_failure);
            lane.finishLoan(&w.job.loan, {});
        }
    };
}

const Mutation = union(enum) {
    message: Writing(commands.SubmitMessage),
    configure: Writing(commands.Configure),
    stop: Writing(commands.StopSession),
    archive: Writing(commands.ArchiveSession),
    interrupt: Writing(commands.InterruptModel),
    permission: Writing(commands.DecidePermission),
};
const transition = @import("transition.zig");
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

pub const Unit = struct {
    lane: *Lane,
    phase: Lane.Phase = .idle,
    step: Step = undefined,
    closing: core.GroupCommit = undefined,
    group: core.BatchExecutor.Begun = undefined,
    work: Work = undefined,

    const Work = union(enum) {
        survey: Survey,
        preflight: struct { caller: *Client, entry: core.Entry, reader: @import("access.zig").EdgeAccess(.read, error{}) },
        mutation: Mutation,
        read: struct { t: core.LaneRead.Query, run: transition.Run(core.LaneRead.Query) },
        bash: Bash,
        arguments: Arguments,
        admission: Admission,
        page: history.PageUnit,
        query: struct { t: history.PageQuery, scratch: history.PageQuery.Scratch, run: transition.Run(history.PageQuery) },
        seal: struct { t: history.RecordSeal, input: history.RecordSeal.Input, run: transition.Run(history.RecordSeal) },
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
        arguments: struct { reader: *ContentReader, start: u64, length: usize, result: anyerror!void },
        admission: struct { saved: []admission.AttemptAdmission, result: anyerror!usize, fallback: bool },
        page,
        model: struct { binding: core.AttemptBinding, result: Store.BashAdmissions.Answer },
        bash: Store.BashAdmissions.Answer,
        action: struct { binding: action.ActionAttemptBinding, result: anyerror!action.ActionSettlement },
    };

    pub fn completion(u: *Unit) Result {
        assert(u.idle());
        return switch (u.work) {
            .survey => |*s| .{ .survey = s.result },
            .preflight, .mutation, .read => .client,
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

    pub fn receive(u: *Unit) bool {
        assert(u.idle());
        const lane = u.lane;
        const db = lane.host;
        const caller = lane.takeLoan() orelse return false;
        switch (caller.kind) {
            .read => {
                u.select(.read);
                const query = &u.work.read;
                query.t = .{ .job = @fieldParentPtr("loan", caller) };
                u.beginStep(query.run.readItem(lane, &query.t));
            },
            inline else => |kind| u.beginMutation(kind, caller),
            .permission, .preflight, .report => {
                if (caller.kind == .permission) {
                    const decision: *core.Mutation(commands.DecidePermission) = @fieldParentPtr("loan", caller);
                    if (decision.input.target != null) {
                        u.beginMutation(.permission, caller);
                        return true;
                    }
                }
                u.select(.preflight);
                const pre = &u.work.preflight;
                pre.caller = caller;
                pre.entry = core.enter(lane, .none) catch |err| {
                    lane.finishLoan(caller, err);
                    return true;
                };
                pre.reader.initResumable(&pre.entry);
                if (caller.kind == .permission) {
                    const decision: *core.Mutation(commands.DecidePermission) = @fieldParentPtr("loan", caller);
                    _ = commands.queuePermissionTarget(&pre.reader, decision.input.command, &decision.input.target);
                } else if (caller.kind == .report) {
                    const report: *@import("domain/session_report_read.zig").CurrentPage = @fieldParentPtr("loan", caller);
                    report.start(&pre.reader);
                } else {
                    const query: *Store.PreflightRead = @fieldParentPtr("loan", caller);
                    assert(db.bindToRef(query.session) == lane);
                    query.queue(&pre.reader);
                }
                pre.reader.sendRound();
                u.enterPhase(.preflight);
            },
        }
        return true;
    }

    fn beginMutation(u: *Unit, comptime kind: Client.Operation, caller: *Client) void {
        u.select(.mutation);
        u.work.mutation = @unionInit(Mutation, @tagName(kind), undefined);
        const w = &@field(u.work.mutation, @tagName(kind));
        comptime assert(@TypeOf(w.*).operation == kind);
        w.job = @fieldParentPtr("loan", caller);
        u.beginStep(w.run.setItem(u.lane, &w.t, &w.job.input, w.job.faults));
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
        if (u.work != .page and u.work != .query and u.work != .read) Lane.startBatch(u.lane);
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
            const checked: anyerror!void = if (pre.caller.kind == .report) check: {
                const report: *@import("domain/session_report_read.zig").CurrentPage = @fieldParentPtr("loan", pre.caller);
                const more = pre.entry.finishSessionRead(error{ OutOfMemory, PartsPressureRequired, ReportScratchExhausted }, report.receive(&pre.reader));
                if (more) |done| {
                    if (!done) {
                        pre.reader.sendRound();
                        return false;
                    }
                    break :check {};
                } else |err| break :check err;
            } else pre.entry.finish(error{}, pre.reader.receiveRound());
            pre.reader.deinit();
            pre.entry.release();
            u.enterPhase(.idle);
            if (pre.caller.kind == .permission) {
                checked catch |err| {
                    lane.finishLoan(pre.caller, err);
                    return true;
                };
                const decision: *core.Mutation(commands.DecidePermission) = @fieldParentPtr("loan", pre.caller);
                if (!std.mem.eql(u8, decision.input.ownerRef(), decision.input.command.session.slice())) {
                    lane.finishLoan(pre.caller, error.PermissionRedirect);
                    return true;
                }
                u.beginMutation(.permission, pre.caller);
                return false;
            }
            lane.finishLoan(pre.caller, checked);
            return true;
        }
        var executor: core.BatchExecutor = .{ .lane = lane };
        if (u.phase == .running) {
            if (step.began and !step.advance(step.run)) return false;
            step.end(step);
            if (u.work == .page or u.work == .query or u.work == .read) {
                step.completion = .{ .accepted = null };
                u.enterPhase(.idle);
                if (u.work == .read) lane.finishLoan(&u.work.read.t.job.loan, u.work.read.run.answer);
                return true;
            }
            u.group = executor.beginGroup(null, .pass_idle, &u.closing);
            u.enterPhase(.closing);
        }
        if (u.group.started) switch (u.closing.advance()) {
            .pending => return false,
            .done => |outcome| u.group.outcome = outcome,
        };
        if (executor.endGroup(u.group) and !lane.host.isFenced()) {
            step.completion = .{ .accepted = .durable };
            if (step.began) if (step.after) |after| after(step);
        } else {
            _ = @errorName(core.fence(lane.host, error.StoreFenced));
            step.completion = .rejected;
        }
        u.enterPhase(.idle);
        switch (u.work) {
            .action => |*a| lane.releaseSession(a.input.binding.session),
            .model => |*m| {
                if (m.run.setAnswer(step.*) catch null) |saved| lane.authorize(saved.permit.binding) else lane.releaseSession(m.input.binding.session);
            },
            .mutation => |*mutation| switch (mutation.*) {
                inline else => |*w| w.finish(lane, step.*),
            },
            .admission => |*a| {
                const slot = &a.slot;
                for (slot.inputs[0..slot.width]) |*input| {
                    for (slot.admitted[0..slot.n]) |*saved| {
                        if (std.mem.eql(u8, &saved.session, &input.session) and !step.completion.lost()) {
                            lane.authorize(saved.permit.binding);
                            break;
                        }
                    } else lane.releaseSession(input.session);
                }
            },
            .bash => |*b| if (b.result catch null) |saved| {
                if (!step.completion.lost()) lane.authorize(saved.permit.binding);
            } else lane.releaseSession(b.input[0].session),
            else => {},
        }
        return true;
    }
};
