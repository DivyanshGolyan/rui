const std = @import("std");
const assert = std.debug.assert;
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const admission = @import("domain/model_admission.zig");
const history = @import("domain/historical.zig");

const Queue = @import("queue.zig").Queue;
const Client = core.LaneLoan;
const commands = @import("domain/command.zig");

fn Writing(comptime T: type) type {
    return struct {
        const operation: Client.Operation = T.client_operation;
        job: *core.Mutation(T),
        t: T,
        run: transition.Run(T),

        fn finish(w: *@This(), lane: *Lane, lost: bool) void {
            const answer = w.run.provenAnswer(lost);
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

const Control = @import("domain/action_control.zig").Control;
const Standing = struct {
    const rsql = @import("rsql.zig");
    const model = rsql.Read(.{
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
    call: model.Result = null,
    later: newer.Result = null,
    tool: action.dispatch_facts.Result = null,
    message: action.message_after_launch.Result = null,

    pub fn step(t: *Standing, r: *transition.Round(Standing), ran: ?rounds.At) !transition.Next(Standing) {
        const check = &t.check;
        const live = check.started();
        if (ran == null) {
            if (!live) r.read(newer, .{ .session = &check.watch.session, .cutoff = check.watch.cutoff }, &t.later);
            switch (check.binding) {
                .model => |*b| r.read(model, .{ .operation_id = b.operation_id, .session = &b.session }, &t.call),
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
        return switch (b.answer[0].verdict) {
            .committed => |launch| try launch.admit(b.input[0], b.reservation.out),
            .failed => |err| err,
            .gone, .declined => null,
            .deferred => unreachable,
        };
    }

    fn stamp(b: *Bash) void {
        b.result = Store.bashWatchedFrom(b.entry.lane, b.reservation.out, b.result catch return);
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
    retained: Group = .{},

    pub const Group = struct {
        pub const max_responses = 16;
        pub const capacity = 2 * max_responses;

        pub const Member = union(enum) {
            model: struct { input: Store.SettleItem, answer: ?Store.BashAdmissions.Answer = null },
            action: struct { input: Store.ActionSettleItem, answer: ?(anyerror!action.ActionSettlement) = null },
            message: struct { input: *core.Mutation(commands.SubmitMessage), answer: ?transition.Run(commands.SubmitMessage).Answer = null },

            pub fn result(member: *const Member) Result {
                return switch (member.*) {
                    .model => |*m| .{ .model = .{ .binding = m.input.binding, .result = m.answer.? } },
                    .action => |*a| .{ .action = .{ .binding = a.input.binding, .result = a.answer.? } },
                    .message => .client,
                };
            }
        };

        ticket: ?core.Ticket = null,
        entries: [capacity]Member = undefined,
        len: usize = 0,

        pub fn members(g: *const Group) []const Member {
            return g.entries[0..g.len];
        }

        pub fn full(g: *const Group) bool {
            if (g.len == capacity) return true;
            var responses: usize = 0;
            for (g.members()) |member| responses += @intFromBool(member == .model);
            return responses == max_responses;
        }

        fn hasPermit(g: *const Group) bool {
            for (g.members()) |*member| {
                if (member.* == .model and (member.model.answer.? catch null) != null) return true;
            }
            return false;
        }

        fn answered(g: *Group, work: *const Work) bool {
            const last = &g.entries[g.len - 1];
            return switch (work.*) {
                .mutation => |*m| {
                    last.message.answer = m.message.run.answer;
                    return false;
                },
                .model => |*m| {
                    last.model.answer = m.run.answer;
                    _ = m.run.answer catch return false;
                    return true;
                },
                .action => |*a| {
                    last.action.answer = a.run.answer;
                    _ = a.run.answer catch return false;
                    return true;
                },
                else => unreachable,
            };
        }

        fn resolve(g: *Group, lane: *Lane, rejected: bool) void {
            for (g.entries[0..g.len]) |*member| {
                if (rejected) switch (member.*) {
                    inline else => |*m| m.answer = Queue.lostAnswer(@TypeOf(m.answer.?), m.answer.?),
                };
                switch (member.*) {
                    .message => |*m| lane.finishLoan(&m.input.loan, m.answer.?),
                    .action => |*a| lane.retire(.of(a.input.binding)),
                    .model => |*m| {
                        lane.retire(.of(m.input.binding));
                        if (m.answer.? catch null) |saved| {
                            m.input.authorize(lane, saved);
                        }
                    },
                }
            }
        }

        pub fn reserve(g: *Group, member: Member) void {
            assert(!g.full());
            g.entries[g.len] = member;
            g.len += 1;
        }
    };

    const Work = union(enum) {
        survey: Survey,
        standing: struct { t: Standing, run: transition.Run(Standing) },
        promote: struct { t: Control, run: transition.Run(Control) },
        preflight: Client.Read,
        mutation: Mutation,
        read: struct { t: core.LaneRead.Query, run: transition.Run(core.LaneRead.Query) },
        bash: Bash,
        arguments: Arguments,
        admission: Store.AdmissionUnit,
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
        assert(u.idle() or (u.held() and (request == .model or request == .action)));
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
        arguments: struct { reader: *ContentReader, start: u64, length: usize, result: anyerror!void },
        admission: struct { saved: []admission.AttemptAdmission, result: anyerror!usize, fallback: bool },
        page,
        model: struct { binding: core.AttemptBinding, result: Store.BashAdmissions.Answer },
        bash: Store.BashAdmissions.Answer,
        action: struct { binding: action.ActionAttemptBinding, result: anyerror!action.ActionSettlement },
    };

    pub fn completion(u: *Unit) Result {
        assert(u.idle() and u.retained.members().len <= 1);
        return switch (u.work) {
            .survey => |*s| .{ .survey = s.result },
            .standing => |*s| .{ .standing = .{ .check = s.t.check, .result = s.run.answer } },
            .promote => |*p| .{ .promote = p.run.provenAnswer(u.lost()) },
            .preflight, .mutation, .read => .client,
            .model, .action => u.retained.members()[0].result(),
            .arguments => |*a| .{ .arguments = .{ .reader = a.source, .start = a.start, .length = a.into.len, .result = a.result } },
            .admission => |*a| .{ .admission = .{ .saved = a.items(), .result = a.result, .fallback = a.fallback } },
            .page, .seal, .query => .page,
            .bash => |*b| .{ .bash = if (u.lost()) error.StoreFenced else b.result },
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
            .held => u.phase == .running,
            .closing => u.phase == .running or u.held(),
            .survey, .preflight, .arguments, .running => u.idle(),
        });
        u.phase = phase;
    }

    fn select(u: *Unit, comptime tag: std.meta.Tag(Work)) void {
        assert(u.idle() or u.held());
        if (u.idle()) u.retained = .{};
        u.rejected = false;
        u.work = @unionInit(Work, @tagName(tag), undefined);
    }

    pub fn idle(u: *const Unit) bool {
        return u.phase == .idle;
    }

    pub fn held(u: *const Unit) bool {
        return u.phase == .held;
    }

    pub fn continuation(u: *const Unit, may_hold: bool) enum { advance, mutation, completion } {
        if (!u.held() or !may_hold) return .advance;
        return switch (u.lane.nextLoan()) {
            .observer => .advance,
            .mutation => if (u.retained.hasPermit()) .advance else .mutation,
            .none => .completion,
        };
    }

    pub fn reconcile(u: *Unit) bool {
        assert(u.idle());
        const check = u.lane.changedLaunch() orelse return false;
        u.select(.standing);
        const s = &u.work.standing;
        s.t = .{ .check = check };
        u.running(s.run.beginUnit(u.lane, &s.t, .{}));
        return true;
    }

    pub fn promote(u: *Unit, binding: action.ActionAttemptBinding) void {
        assert(u.idle());
        u.select(.promote);
        const p = &u.work.promote;
        p.t = .{ .input = .{ .source = .{ .live_action = .{ .session = binding.session, .action_id = binding.action_id } }, .scratch = u.lane.reportScratch(Control.Scratch) } };
        u.beginWrite(p, .{});
    }

    pub fn receive(u: *Unit) bool {
        assert(u.idle() or (u.held() and u.lane.nextLoan() == .mutation));
        const lane = u.lane;
        const caller = lane.takeLoan() orelse return false;
        switch (caller.kind) {
            .read => {
                u.select(.read);
                const query = &u.work.read;
                query.t = .{ .job = @fieldParentPtr("loan", caller) };
                u.running(query.run.beginUnit(lane, &query.t, .{}));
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
                u.work.preflight.begin(lane, caller) catch |err| {
                    lane.finishLoan(caller, err);
                    return true;
                };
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
        if (kind == .message) u.retained.reserve(.{ .message = .{ .input = w.job } });
        w.t = .{ .input = w.job.input };
        u.beginWrite(w, w.job.faults);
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
            seal.input = page.sealInput();
            seal.t = .{ .input = seal.input };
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
        assert((u.idle() or u.held()) and u.lane.homes(&item.binding.session));
        u.select(.model);
        try u.work.model.init(u.lane.host, item);
        u.retained.reserve(.{ .model = .{ .input = item } });
        u.beginWrite(&u.work.model, item.faults);
    }

    pub fn settleAction(u: *Unit, item: Store.ActionSettleItem) !void {
        assert((u.idle() or u.held()) and u.lane.homes(&item.binding.session));
        u.select(.action);
        try u.work.action.init(u.lane.host, item);
        u.retained.reserve(.{ .action = .{ .input = item } });
        u.beginWrite(&u.work.action, item.faults);
    }

    fn beginWrite(u: *Unit, job: anytype, faults: core.Faults) void {
        if (u.held()) u.enterPhase(.idle);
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
            .mutation => |*mutation| switch (mutation.*) {
                inline else => |*w| pollRun(&w.run, op),
            },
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
            .mutation => |*mutation| switch (mutation.*) {
                inline else => |*w| w.run.finishUnit(),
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
            .idle, .held => unreachable,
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
            .held => true,
            .survey => u.work.survey.reader.answered(),
            .preflight => u.work.preflight.reader.answered(),
            .arguments => u.work.arguments.reader.rawAnswered(),
            .running => !u.began or u.poll(.ready),
            .closing => !u.group.started or u.closing.answered(),
        };
    }

    fn readOnly(u: *const Unit) bool {
        return switch (u.work) {
            .page, .query, .standing, .read => true,
            else => false,
        };
    }

    pub fn advance(u: *Unit) bool {
        return u.advanceGrouped(false);
    }

    pub fn advanceGrouped(u: *Unit, may_hold: bool) bool {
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
            const result = pre.advance() orelse return false;
            u.enterPhase(.idle);
            switch (result) {
                .permission => {
                    u.beginMutation(.permission, pre.caller);
                    return false;
                },
                .done => |answer| lane.finishLoan(pre.caller, answer),
            }
            return true;
        }
        var executor: core.BatchExecutor = .{ .lane = lane };
        if (u.phase == .running) {
            if (u.began and !u.poll(.advance)) return false;
            u.finishRun();
            if (u.readOnly()) {
                u.enterPhase(.idle);
                if (u.work == .read) lane.finishLoan(&u.work.read.t.job.loan, u.work.read.run.answer);
                return true;
            }
            if (u.retained.ticket == null) u.retained.ticket = lane.groupTicket();
            const settled = u.retained.len != 0 and u.retained.answered(&u.work);
            const extend = settled and may_hold and !u.retained.full();
            u.group = executor.beginGroup(if (extend) lane.groupFacts() else null, .pass_idle, &u.closing);
            if (u.group.plan.result == .hold) {
                assert(executor.endGroup(u.group));
                u.enterPhase(.held);
                return false;
            }
            u.enterPhase(.closing);
        } else if (u.held()) {
            u.group = executor.beginGroup(null, .pass_idle, &u.closing);
            u.enterPhase(.closing);
        }
        if (u.group.started) switch (u.closing.advance()) {
            .pending => return false,
            .done => |outcome| u.group.outcome = outcome,
        };
        if (executor.endGroup(u.group) and !lane.host.isFenced()) {
            if (u.began and u.work == .bash) u.work.bash.stamp();
        } else {
            _ = @errorName(core.fence(lane.host, error.StoreFenced));
            u.rejected = true;
        }
        u.enterPhase(.idle);
        u.retained.resolve(lane, u.lost());
        switch (u.work) {
            .mutation => |*mutation| switch (mutation.*) {
                .message => {},
                inline else => |*w| w.finish(lane, u.lost()),
            },
            .admission => |*slot| slot.resolve(lane, u.lost()),
            .bash => |*b| if (b.result catch null) |saved| {
                if (!u.lost()) lane.authorize(saved);
            },
            else => {},
        }
        return true;
    }
};

test "lane group counts responses independently of Action and Message loans" {
    const Group = Unit.Group;
    for ([_]usize{ 0, 1, 15, 16, 17 }) |count| {
        var g: Group = .{};
        g.reserve(.{ .action = .{ .input = undefined } });
        g.reserve(.{ .message = .{ .input = undefined } });
        for (0..count) |i| {
            if (g.full()) {
                try std.testing.expectEqual(16, i);
                try std.testing.expectEqual(18, g.members().len);
                g = .{};
            }
            g.reserve(.{ .model = .{ .input = undefined } });
        }
        try std.testing.expectEqual(count == 16, g.full());
        const loans = g.members();
        const offset: usize = if (count > 16) 0 else 2;
        if (offset != 0) try std.testing.expect(loans[0] == .action and loans[1] == .message);
        try std.testing.expectEqual(if (count > 16) count - 16 else count, loans.len - offset);
        for (loans[offset..]) |loan| try std.testing.expect(loan.model.answer == null);
    }
    var actions: Group = .{};
    for (0..Group.capacity) |_| actions.reserve(.{ .action = .{ .input = undefined } });
    try std.testing.expect(actions.full());
}
