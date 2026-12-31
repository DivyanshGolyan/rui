const std = @import("std");
const ready_set = @import("../ready_set.zig");
const assert = std.debug.assert;
const initUnfilled = @import("../heap_unfilled.zig").initUnfilled;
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
            if (operation == .catalog) lane.releaseBulkMemory(.saved);
            if (T.Result == void) return lane.finishLoan(&w.job.loan, answer);
            w.job.reply = switch (operation) {
                .action_publish, .app_claim, .app_settle => answer catch |err| return lane.finishLoan(&w.job.loan, err),
                .session_pin, .session_retry => answer catch |err| Store.commandFailure(T.Result, err),
                .import_begin, .import_seal, .import_tools, .import_open, .import_settle, .import_resolve => answer catch |err| return lane.finishLoan(&w.job.loan, err),
                .action_stop => .{ .command = Store.noteControl(lane, if (answer) |stopped| stopped.command else |err| Store.commandFailure(stop_action.Reply, err)) },
                else => Store.noteControl(lane, answer catch |err| Store.commandFailure(T.Result, err)),
            };
            lane.finishLoan(&w.job.loan, {});
        }
    };
}

const Mutation = union(enum) {
    import_begin: Writing(@import("domain/history_import.zig").Begin),
    import_seal: Writing(@import("domain/history_import.zig").Seal),
    import_tools: Writing(@import("domain/tool_set.zig").SaveHostToolSet),
    import_open: Writing(@import("domain/import_open.zig").OpenImported),
    import_settle: Writing(@import("domain/model_settlement.zig").SettleSuccess),
    import_resolve: Writing(@import("domain/import_result.zig").ResolveImported),

    catalog: Writing(@import("domain/model_facts.zig").Save),
    message: Writing(commands.SubmitMessage),
    configure: Writing(commands.Configure),
    stop: Writing(commands.StopSession),
    archive: Writing(commands.ArchiveSession),
    session_pin: Writing(commands.SaveSessionControl(.session_pin)),
    session_retry: Writing(commands.SaveSessionControl(.session_retry)),
    action_background: Writing(Control),
    action_stop: Writing(stop_action.Stop),
    action_publish: Writing(value.Publish),
    app_claim: Writing(@import("domain/app_call_steps.zig").ClaimNext),
    app_settle: Writing(action.SettleAttempt),
    interrupt: Writing(commands.InterruptModel),
    permission: Writing(commands.DecidePermission),
};
const transition = @import("transition.zig");
const stderr = @import("../stderr.zig");
const model = @import("domain/model_settlement.zig");
const Bounded = @import("../bounded.zig").Bounded;
const action = @import("domain/action.zig");

const Control = @import("domain/action_control.zig").Control;
const Standing = struct {
    const rsql = @import("rsql.zig");
    const model_row = @import("domain/model_attempt.zig").dispatch_facts;
    const newer = rsql.Read(.{
        .sql = "SELECT m.admission_id FROM admission m @index(admission_session_id) WHERE m.session_ref=?1 AND m.admission_id>?2 AND " ++
            @import("rules/rule.zig").render(@import("domain/sourced_input.zig").person("m")) ++ " ORDER BY m.admission_id LIMIT 1",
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

    pub const Key = Bounded(@import("../idempotency_key.zig").max_bytes);

    fn control(t: *const Standing) ?Key {
        return if (t.call) |row| row.interrupted_by_command_key else null;
    }

    pub fn step(t: *Standing, r: *transition.Round(Standing), ran: ?rounds.At) !transition.Next(Standing) {
        const check = &t.check;
        const live = check.started();
        if (ran == null) {
            if (!live) r.read(newer, .{ .session = switch (check.binding) {
                inline else => |*b| &b.session,
            }, .cutoff = check.cutoff() }, &t.later);
            switch (check.binding) {
                .model => |*b| r.read(model_row, .{ .operation_id = b.operation_id, .session = &b.session }, &t.call),
                .action => |*b| {
                    r.read(action.dispatch_facts, .{ .action_id = b.action_id, .parent_operation_id = b.parent_operation_id, .session = &b.session }, &t.tool);
                    if (check.state == .live) r.read(action.message_after_launch, .{ .action_id = b.action_id, .session = &b.session, .cutoff = check.cutoff() }, &t.message);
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

const facts = @import("domain/model_facts.zig");
const value = @import("domain/action_value.zig");
const stop_action = @import("domain/action_stop.zig");
const action_read = @import("domain/action_read.zig");
const action_page = @import("../action_read.zig");
const reads = @import("domain/reads.zig");
const Pick = core.PickWork(.core);
const skills = @import("domain/skills.zig");
const app = @import("domain/app_call_steps.zig");
const app_call = @import("domain/app_call.zig");
const ReadCatalog = facts.ReadSelected;
const Find = @import("domain/find_tools.zig").FindTools;

fn Job(comptime T: type) type {
    return struct { t: T, run: transition.Run(T) };
}

const content_parts = @import("domain/content_parts.zig");
const PartWalk = struct {
    arena: std.mem.Allocator,
    cursor: content_parts.Cursor = undefined,
    items: std.ArrayList(content_parts.Part) = .empty,

    fn restart(walk: *PartWalk) void {
        walk.items.clearRetainingCapacity();
        walk.cursor.init(walk.cursor.value);
    }

    pub fn slice(walk: *const PartWalk) []const content_parts.Part {
        return walk.items.items;
    }

    pub fn start(walk: *PartWalk, stored: @import("domain/content.zig").StoredContent) void {
        walk.items.clearRetainingCapacity();
        walk.cursor.init(.{ .content_id = stored.content_id, .reference = .{ .parts = stored.reference } });
    }
};

const FloorRead = struct {
    pub const rounds = transition.rounds(.{ .fields = .{ .branch, error.CorruptStore }, .window = .{.raw} });
    pub const round_budget = 0;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const Result = void;
    pub const Ordinary = core.Ordinary.none;

    work: *Floor,
    pending: @import("domain/history_floor.zig").ReadStep = .local,

    pub fn step(q: *FloorRead, r: *transition.Round(FloorRead), ran: ?rounds.At) !transition.Next(FloorRead) {
        if (ran == null) {
            q.pending = try q.work.queue(r);
            switch (q.pending) {
                .raw => return .{ .round = .window },
                .local => {},
                else => return .{ .round = .fields },
            }
        }
        q.work.accept(q.pending);
        return .{ .done = {} };
    }
};

const PartStep = struct {
    pub const rounds = transition.rounds(.{ .rows = .{.branch}, .window = .{.raw} });
    pub const round_budget = 0;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Ordinary = error{OutOfMemory};
    pub const Result = enum { more, done };

    walk: *PartWalk,

    pub fn step(t: *PartStep, r: *transition.Round(PartStep), ran: ?rounds.At) !transition.Next(PartStep) {
        if (ran != null) return .{ .done = .more };
        const walk = t.walk;
        while (true) switch (try walk.cursor.step(r)) {
            .rows => return .{ .round = .rows },
            .raw => return .{ .round = .window },
            .certified => {},
            .part => |part| try walk.items.append(walk.arena, part),
            .done => return .{ .done = .done },
        };
    }
};

const catalog = @import("domain/tool_set.zig");
const task = @import("domain/action_task.zig");
const ContentReader = @import("domain/content.zig").ContentReader;
const Arguments = struct {
    entry: core.Entry,
    reader: @import("access.zig").Access(.read, error{}),
    source: *ContentReader,
    start: u64,
    into: []u8,
    result: anyerror!void,

    fn receive(a: *Arguments) !void {
        const window = &a.source.window;
        try a.reader.receiveRaw(@intCast(window.content_id), a.start, a.into);
        try window.verifyRange(a.start, a.into);
    }
};

const Survey = struct {
    entry: core.Entry,
    reader: @import("access.zig").Access(.survey, error{}),
    reading: union(enum) {
        wait: app.HomeWait,
        ready: struct { input: @FieldType(Unit.Request, "survey"), queued: @import("domain/readiness.zig").Ready.Queued },
        crossings: struct { clock: *Unit.Crossings, now: u64, rows: @import("domain/session_list_read.zig").RetryCrossings = .{} },
    },
    result: anyerror!void,

    fn published(s: *const Survey) bool {
        return s.reading == .crossings and s.reading.crossings.rows.touchedSessions() != null;
    }

    fn release(s: *Survey) void {
        if (s.reading == .crossings) s.reading.crossings.clock.reading = false;
    }

    fn request(s: *const Survey) Unit.Request {
        return switch (s.reading) {
            .wait => .app_wait,
            .ready => |*ready| .{ .survey = ready.input },
            .crossings => |*cross| .{ .crossings = .{ .clock = cross.clock, .now = cross.now } },
        };
    }

    fn finish(s: *Survey, lane: *Lane) !void {
        switch (s.reading) {
            .wait => try s.reader.receiveRound(),
            .ready => |*ready| try lane.finishSurvey(&s.reader, &ready.queued),
            .crossings => |*cross| {
                try s.reader.receiveRound();
                try lane.publishCrossings(&cross.rows);
                cross.clock.through = cross.now;
                cross.clock.next = cross.rows.nextDue();
            },
        }
    }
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
        b.entry = core.enter(lane, .admitBash, .none) catch |err| {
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
        var result: Store.BashAnswer = null;
        try b.entry.lane.resolveBash(b.input[0], b.answer[0], b.reservation.out, &result);
        return result;
    }

    fn stamp(b: *Bash) void {
        b.result = Store.actionWatchedFrom(b.entry.lane, b.result catch return);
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
            inline .model, .refresh => |*m| try self.hold(&m.failure),
        }
    }

    fn hold(self: *Terminal, failure: *model.ModelFailure) !void {
        try self.code.set(failure.code());
        if (failure.diagnostic()) |detail| try self.detail.set(detail);
        switch (failure.*) {
            .uncorrelated => |*code| code.* = self.code.slice(),
            .rejected => |*r| {
                r.code = self.code.slice();
                r.diagnostic = self.detail.slice();
            },
            inline else => |*r| r.code = self.code.slice(),
        }
    }

    fn find(queue: *const std.DoublyLinkedList, target: LaunchBinding) ?*Terminal {
        var cursor = queue.last;
        while (cursor) |node| : (cursor = node.prev) {
            const terminal: *Terminal = @fieldParentPtr("node", node);
            if (std.meta.eql(terminal.binding(), target)) return terminal;
        }
        return null;
    }

    fn destroy(node: *std.DoublyLinkedList.Node) void {
        const self: *Terminal = @fieldParentPtr("node", node);
        if (self.input == .model) if (self.input.model.floor) |work| work.deinit();
        self.allocator.destroy(self);
    }
};

const Restart = struct {
    const Kind = enum { actions, models };
    const Pending = struct { kind: Kind, item: action.RecoveryPage.Item };
    scanning: ?Kind = .actions,
    page: action.RecoveryPage = .{ .mode = .discover },
    queue: std.ArrayList(Pending) = .empty,
    selected: usize = undefined,

    fn next(self: *Restart, lane: *Lane, hold_models: bool) ?Kind {
        if (self.scanning) |kind| return kind;
        for (self.queue.items, 0..) |pending, index| {
            const item = pending.item;
            if ((hold_models and pending.kind == .models) or !lane.recoveryTurn(item.session)) continue;
            self.selected = index;
            self.page = .{ .after = item.id - 1, .mode = .{ .recheck = item }, .left = lane.ready.leftOut() };
            return pending.kind;
        }
        return null;
    }

    fn finish(self: *Restart, lane: *Lane, active: action.ActiveOperationFilter, proven: anyerror!transition.Routed(bool)) !bool {
        const answer = proven catch |err| damaged: {
            if (err != error.SessionDamaged or self.scanning != null) return err;
            lane.dropDamaged(self.queue.items[self.selected].item.session, err, "recovery after a restart");
            break :damaged transition.Routed(bool){ .done = false };
        };
        if (answer == .routed) return error.WrongRecoveryHome;
        if (self.scanning) |kind| {
            for (self.page.rows[0..self.page.len]) |item| {
                if (!lane.homes(&item.session) or lane.reserved(item.session) or active.contains(item.id)) continue;
                try lane.orderRecovery(item.session);
                try self.queue.append(std.heap.page_allocator, .{ .kind = kind, .item = item });
            }
            if (!self.page.advance()) {
                self.scanning = if (kind == .actions) .models else null;
                self.page = .{ .mode = .discover };
            }
        } else {
            const done = self.queue.orderedRemove(self.selected);
            lane.recovered(done.item.session);
            if (self.queue.items.len == 0) self.queue.clearAndFree(std.heap.page_allocator);
        }
        return answer.done;
    }
};

fn Recovery(comptime T: type) type {
    return struct { t: T, run: transition.Run(T) };
}

const Retry = struct {
    const T = admission.AdmitRetry;
    const Plan = transition.Plan(T);
    entry: core.Entry,
    run: Plan.Resumable,
    input: [1]T.Input,
    answer: [1]Plan.Answer,
    faults: core.Faults,
    saved: [1]admission.AttemptAdmission = undefined,
    result: anyerror!usize = 0,

    fn claim(retry: *Retry, lane: *Lane) bool {
        retry.entry = core.enter(lane, .admitRetries, .none) catch |err| {
            retry.result = err;
            return false;
        };
        retry.run.start(&retry.entry, &retry.input, &retry.answer, .{ .credit = 1, .faults = retry.faults, .before_commit = if (retry.faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null });
        return true;
    }

    fn end(retry: *Retry) void {
        retry.run.deinit();
        defer retry.entry.release();
        retry.result = retry.entry.finish(error{}, retry.gather());
    }

    fn proven(retry: *Retry, lost: bool) ?*admission.AttemptAdmission {
        if (lost) retry.result = Queue.lostAnswer(@TypeOf(retry.result), retry.result);
        if ((retry.result catch 0) != 1) return null;
        return &retry.saved[0];
    }

    fn gather(retry: *Retry) !usize {
        const selected = try retry.run.outcome;
        if (selected.slice().len == 0) return 0;
        switch (try retry.entry.lane.retryAnswer(retry.input[0].session, retry.answer[0].verdict)) {
            .admitted => |saved| retry.saved[0] = saved,
            .none, .left => return 0,
        }
        return 1;
    }
};

const Freeze = admission.AdmitModel.InsertOffer;
const Preparation = admission.AdmissionPreparation;
const Floor = @import("domain/history_floor.zig").Preparation;

pub const Unit = struct {
    pub const Catalog = struct {
        offered: @import("../tool_record.zig").HostToolSet,
        digest: [32]u8,
        host: core.HostTools,
        start: ?usize = null,
        pub fn init(offered: @import("../tool_record.zig").HostToolSet) !Catalog {
            return .{ .offered = offered, .digest = catalog.toolSetDigest(&offered), .host = try @import("opening.zig").hostSummary(&offered) };
        }
        pub fn save(c: *const Catalog, db: *Store) !void {
            var host = c.host;
            _ = try @import("opening.zig").persist(db, .{ .offered = &c.offered, .digest = &c.digest }, &host);
        }
        fn finish(c: *Catalog, db: *Store, result: anyerror!catalog.SaveHostToolSet.Result) !bool {
            switch (try result) {
                .more => |start| c.start = start,
                .saved => |id| {
                    c.host.set_id = id;
                    db.adoptHostTools(c.host);
                    return true;
                },
            }
            return false;
        }
    };
    pub const McpBytes = action.McpInput.Bytes;
    pub const LocalInput = action.LocalInput;
    borrowed: ?*TranscriptLoan = null,
    lane: *Lane,
    phase: Lane.Phase = .idle,
    began: bool = undefined,
    settlement: ?Queue.Settlement = null,
    closing: core.GroupCommit = undefined,
    group: core.BatchExecutor.Begun = undefined,
    group_begun: bool = false,
    work: Work = undefined,
    failures: std.DoublyLinkedList = .{},
    floors: std.DoublyLinkedList = .{},
    saving_failure: bool = false,
    drain_mode: enum { settle, retired } = .settle,
    retained: Group = .{},
    restart: Restart = .{},

    pub const Failure = union(enum) {
        action: Store.ActionSettleItem,
        model: struct { binding: core.AttemptBinding, failure: model.ModelFailure, disposition: model.ModelFailureClass, faults: core.Faults, floor: ?*Floor = null },
        refresh: struct { binding: core.AttemptBinding, evidence: @import("../diagnostic.zig").Evidence, failure: model.ModelFailure, disposition: model.ModelFailureClass, faults: core.Faults },
    };

    pub fn queueFailure(u: *Unit, allocator: std.mem.Allocator, failure: Failure) !void {
        const node = try allocator.create(Terminal);
        errdefer allocator.destroy(node);
        node.* = .{ .allocator = allocator, .input = failure };
        try node.own();
        if (failure == .model) if (failure.model.floor) |work| work.init(failure.model.binding.operation_id);
        u.failures.append(&node.node);
    }

    pub fn awaitingFailure(u: *const Unit, binding: LaunchBinding) bool {
        return Terminal.find(&u.failures, binding) != null or Terminal.find(&u.floors, binding) != null;
    }

    pub fn revokeAttempt(u: *Unit, binding: LaunchBinding) void {
        if (u.retireFloor(binding) == null) u.lane.finishAttempt(binding, null);
    }

    pub fn retireFloor(u: *Unit, target: ?LaunchBinding) ?LaunchBinding {
        assert(u.idle());
        const terminal: *Terminal = if (target) |wanted|
            Terminal.find(&u.floors, wanted) orelse return null
        else
            @fieldParentPtr("node", u.floors.first orelse return null);
        const binding = terminal.binding();
        u.floors.remove(&terminal.node);
        Terminal.destroy(&terminal.node);
        u.lane.finishAttempt(binding, null);
        return binding;
    }

    pub fn prepareFailure(u: *Unit) !bool {
        assert(u.idle() and u.failures.first == null);
        const terminal: *Terminal = @fieldParentPtr("node", u.floors.first orelse return false);
        const work = terminal.input.model.floor.?;
        if (work.ready) {
            u.failures.prepend(u.floors.popFirst().?);
            return u.startFailure(false);
        }
        u.select(.failure_floor);
        const job = &u.work.failure_floor;
        job.t = .{ .work = work };
        u.running(job.run.beginUnit(u.lane, &job.t, .{}));
        return true;
    }

    pub const Drain = union(enum) { done, started, retired: LaunchBinding };

    pub fn drainFailure(u: *Unit) !Drain {
        assert(u.idle() and u.lane.stopping() and !u.saving_failure);
        if (u.retireFloor(null)) |binding| return .{ .retired = binding };
        if (u.drain_mode == .retired or u.lane.host.isFenced()) {
            const node = u.failures.popFirst() orelse return .done;
            defer Terminal.destroy(node);
            const terminal: *Terminal = @fieldParentPtr("node", node);
            return .{ .retired = terminal.binding() };
        }
        return if (try u.startFailure(false)) .started else .done;
    }

    pub fn startFailure(u: *Unit, others_ready: bool) !bool {
        assert(u.idle() and u.drain_mode == .settle);
        const node: *Terminal = @fieldParentPtr("node", u.failures.first orelse return false);
        switch (node.input) {
            .action => |a| try u.settleAction(a, others_ready),
            .model => |*m| {
                assert(u.lane.homes(&m.binding.session));
                u.select(.failure);
                const f = &u.work.failure;
                f.t = .{ .input = .{
                    .entry = &f.run.entry,
                    .floor = u.lane.reportScratch(@import("domain/history_floor.zig").FloorSearch),
                    .prepared = if (m.floor) |work| work.completedFloor() else null,
                    .io = u.lane.host.io,
                    .binding = m.binding,
                    .failure = &m.failure,
                    .disposition = &m.disposition,
                } };
                u.beginWrite(f, m.faults, false);
            },
            .refresh => |r| {
                assert(u.lane.homes(&r.binding.session));
                u.select(.claim);
                const job = &u.work.claim;
                job.t = .{ .input = .{ .binding = r.binding, .evidence = r.evidence } };
                u.beginWrite(job, .{}, false);
            },
        }
        u.saving_failure = true;
        return true;
    }

    pub const Group = struct {
        const response_limit = 16;
        pub const capacity = 2 * response_limit;

        pub const Member = union(enum) {
            model: struct { input: Store.SettleItem, answer: ?Store.BashAnswer = null },
            action: struct { input: Store.ActionSettleItem, answer: ?(anyerror!action.ActionSettlement) = null },
            message: struct { input: *core.LaneMessage, answer: ?transition.Run(commands.SubmitMessage).Answer = null },

            pub fn result(member: *const Member) Result {
                return switch (member.*) {
                    .model => |*m| .{ .model = .{ .binding = m.input.binding, .result = m.answer.? } },
                    .action => |*a| .{ .action = .{ .binding = a.input.binding, .result = a.answer.? } },
                    .message => .client,
                };
            }
        };

        inherited: bool = false,
        state: enum { collecting, replaying, saved, rejected } = .collecting,
        proved: usize = 0,
        consumed: usize = 0,
        responses: u8 = 0,
        ticket: ?core.Ticket = null,
        entries: [capacity]Member = undefined,
        len: usize = 0,

        fn reset(g: *Group, inherited: bool) void {
            initUnfilled(g, .{ .inherited = inherited }, &.{"entries"});
        }

        pub fn members(g: *const Group) []const Member {
            return g.entries[0..g.len];
        }

        pub fn full(g: *const Group) bool {
            return g.len == capacity or g.responses == response_limit;
        }

        fn current(g: *Group) *Member {
            return &g.entries[if (g.state == .replaying) g.proved else g.len - 1];
        }

        fn answerModel(g: *Group, answer: Store.BashAnswer) bool {
            g.current().model.answer = answer;
            _ = answer catch return false;
            if (g.state == .collecting) g.responses += 1;
            return true;
        }

        fn answered(g: *Group, work: *const Work, lane: *Lane) bool {
            const last = g.current();
            return switch (work.*) {
                .mutation => |*m| {
                    last.message.answer = m.message.run.answer;
                    return false;
                },
                .model => |*m| g.answerModel(m.answer(lane)),
                .action => |*a| {
                    last.action.answer = a.run.answer;
                    _ = a.run.answer catch return false;
                    return true;
                },
                else => unreachable,
            };
        }

        pub fn unresolved(g: *const Group) []const Member {
            return g.entries[g.proved..g.len];
        }

        pub const Delivery = struct { index: usize, answer: Result, rejected: bool };

        pub fn take(g: *Group) ?Delivery {
            const end = if (g.state == .rejected) g.len else g.proved;
            while (g.consumed < end) {
                const index = g.consumed;
                g.consumed += 1;
                const member = &g.entries[index];
                if (member.* == .message) continue;
                return .{ .index = index, .answer = member.result(), .rejected = index >= g.proved };
            }
            return null;
        }

        fn resolve(g: *Group, lane: *Lane, outcome: enum { saved, discarded, rejected }) void {
            if (outcome == .discarded) {
                g.state = .replaying;
                return;
            }
            const rejected = outcome == .rejected;
            const end = if (g.state == .replaying and !rejected) g.proved + 1 else g.len;
            for (g.entries[g.proved..end]) |*member| {
                if (rejected) switch (member.*) {
                    inline else => |*m| m.answer = Queue.lostAnswer(@TypeOf(m.answer.?), m.answer orelse error.StoreFenced),
                };
                switch (member.*) {
                    .message => |*m| lane.finishLoan(&m.input.loan, m.answer.?),
                    .action => |*a| if (!rejected) lane.finishAttempt(.of(a.input.binding), null),
                    .model => |*m| if (!rejected) {
                        m.answer = m.input.resolve(lane, m.answer.?, g.ticket);
                    },
                }
            }
            if (rejected) {
                g.state = .rejected;
            } else {
                g.proved = end;
                if (end == g.len) g.state = .saved;
            }
        }

        pub fn reserve(g: *Group, member: Member) void {
            if (g.state == .replaying) return;
            assert(!g.full());
            g.entries[g.len] = member;
            g.len += 1;
        }
    };

    const Work = union(enum) {
        publish: Job(value.Publish),
        mcp_catalog: struct { source: *Catalog, t: catalog.SaveHostToolSet, run: transition.Run(catalog.SaveHostToolSet) },
        mcp_refuse: Job(action.ResolveSelected),
        hosted_admit: Job(action.AdmitSelected),
        mcp_input: Job(action.McpInput),
        hosted_check: Job(action.CheckDispatch),
        handoff: Job(@import("domain/action_handoff.zig").Acknowledge),
        mcp_hand: Job(task.HandToServer),
        mcp_tasks: Job(task.OpenPage),
        pick_core: struct { t: Pick, scratch: Pick.Scratch, run: transition.Run(Pick) },
        skill_context: Job(skills.ToolContext),
        catalog: Job(ReadCatalog),
        transcript: Job(reads.ActivityQuery),
        parts: Job(PartStep),
        stop: struct { t: stop_action.Stop, run: transition.Run(stop_action.Stop) },
        action_read: Job(action_read.Query),
        resolve_core: Job(commands.ResolveCoreCall),
        find_tools: Job(Find),
        settle_skill: Job(skills.SettleTool),
        unavailable: Job(action.ResolveSelected),
        decline: struct { command: @import("../command_input.zig").PermissionDecisionCommand, t: commands.DecidePermission, run: transition.Run(commands.DecidePermission) },
        catalog_source: Job(facts.SourceQuery),
        catalog_save: Job(facts.Save),
        expire: Job(app.ExpireOne),
        cut_off: struct { caller: ?*core.LaneCutoff, page: action.RecoveryPage, t: action.RecoverUncertain, run: transition.Run(action.RecoverUncertain) },
        survey: Survey,
        standing: Job(Standing),
        promote: struct { t: Control, run: transition.Run(Control) },
        preflight: Client.Read,
        mail: *@import("mail_round.zig").Hop,
        proof,
        mutation: Mutation,
        activity_page: struct { job: *core.LaneRead, scratch: reads.ActivityQuery.Scratch, t: reads.ActivityQuery, run: transition.Run(reads.ActivityQuery) },
        read: Job(core.LaneRead.Query),
        transcript_read: Job(core.LaneRead.Query),
        bash: Bash,
        arguments: Arguments,
        prepare: struct { task: Preparation.Query, run: transition.Run(Preparation.Query) },
        freeze: struct { prep: *Preparation, t: Freeze, run: transition.Run(Freeze) },
        retry: Retry,
        uncertain: Recovery(action.RecoverUncertain),
        exhausted: Recovery(@import("domain/model_settlement.zig").RecoverExhausted),
        admission: Store.AdmissionUnit,
        page: history.PageUnit,
        query: struct { t: history.PageQuery, scratch: history.PageQuery.Scratch, run: transition.Run(history.PageQuery) },
        seal: struct { view: *history.RequestPage, t: history.RecordSeal, run: transition.Run(history.RecordSeal) },
        failure: Job(model.SettleFailure),
        failure_floor: Job(FloorRead),
        claim: Job(model.ClaimAuthRefresh),
        model: Store.OutputUnit,
        action: Store.ActionUnit,
    };

    pub const Crossings = struct { through: u64 = 0, next: u64 = 0, reading: bool = false };

    pub fn publishDue(u: *Unit, clock: *Crossings, now: u64) !bool {
        if (clock.reading or !u.lane.current() or (now >= clock.through and now < clock.next and !u.lane.ready.crossed(clock.through, now))) return false;
        return u.submit(.{ .crossings = .{ .clock = clock, .now = now } });
    }

    pub const CoreWrite = struct {
        faults: core.Faults,
        input: union(enum) {
            resolve_core: commands.ResolveCoreCall.Input,
            find_tools: Find.Input,
            settle_skill: skills.SettleTool.Input,
            unavailable: action.ResolveSelected.Input,
        },
    };

    pub const Parts = PartWalk;

    const DispatchWake = @import("../DispatchWake.zig");

    pub fn dispatchWake(sender: DispatchWake.Sender) Client.Wake {
        return .{ .context = sender.target, .notify = signalDispatch };
    }

    fn signalDispatch(context: *anyopaque) void {
        const wake: *DispatchWake = @ptrCast(@alignCast(context));
        wake.signal();
    }

    pub const TranscriptLoan = struct {
        loan: Client,
        request: Request,
        answer: Result = undefined,

        pub fn post(job: *TranscriptLoan, target: *Lane, session: []const u8, wake: DispatchWake.Sender, request: Request) !*const Client {
            assert(request == .transcript or request == .parts or request == .arguments);
            job.* = .{ .loan = .{ .kind = .transcript }, .request = request };
            return target.lend(&job.loan, session, dispatchWake(wake));
        }

        pub fn returned(job: *const TranscriptLoan) bool {
            return job.loan.returned();
        }

        pub fn result(job: *const TranscriptLoan) !Result {
            assert(job.returned());
            try job.loan.result;
            return job.answer;
        }
    };

    pub const Transcript = union(enum) {
        page: struct {
            workspace: *Workspace,
            request: *const @import("../activity_read.zig").ActivityPage,
            page: *@import("../activity_facts.zig").Page,
            previews: []Preview,
        },
        entry: *Entry,
        search: *Search,

        pub const Preview = reads.ActivityPreview;
        pub const Entry = struct {
            request: @import("../activity_read.zig").ReadActivityContent,
            read: reads.ActivityRead,
            job: core.LaneRead,

            pub fn init(e: *Entry, request: @FieldType(Entry, "request"), view: reads.ActivityRead.EntryView) void {
                e.request = request;
                e.read = .{ .input = .{ .entry = .{ .request = &e.request, .view = view } } };
                e.job = .{ .query = .{ .activity = &e.read } };
            }
        };
        pub const Workspace = struct { scratch: reads.ActivityQuery.Scratch, items: reads.ActivityItemReads };
        pub const Search = struct {
            request: @import("../activity_read.zig").ActivitySearch,
            facts: @import("../activity_facts.zig").Search,
            state: reads.ActivitySearchState,
            read: reads.ActivityRead,
            job: core.LaneRead,

            pub fn init(s: *Search, request: @FieldType(Search, "request"), outlines: reads.ActivitySearchState.Outlines) void {
                s.request = request;
                s.state = .{ .request = &s.request, .out = &s.facts, .outlines = outlines };
                s.read = .{ .input = .{ .search = &s.state } };
                s.job = .{ .query = .{ .activity = &s.read } };
            }
        };
    };

    pub const AppDeadline = app.Deadline;
    pub const Request = union(enum) {
        transcript: Transcript,
        parts: *Parts,
        stop: struct { binding: action.ActionAttemptBinding, target: u64, faults: core.Faults },
        action_read: struct { arena: std.mem.Allocator, request: *const action_page.Request, out: *action_page.Read },
        mcp_catalog: *Catalog,
        mcp_refuse: struct { input: action.ResolveSelected.Input, faults: core.Faults },
        hosted_admit: struct { selected: action.ReadyAction, timeout_ms: u64, faults: core.Faults, local: ?*LocalInput = null },
        publish: value.Publish.Input,
        mcp_input: struct { binding: action.ActionAttemptBinding, out: *action.ActionExecutionInput, bytes: ?*McpBytes },
        hosted_check: action.ActionAttemptBinding,
        handoff: struct { binding: action.ActionAttemptBinding, faults: core.Faults },
        mcp_hand: struct { input: task.HandToServer.Input, faults: core.Faults },
        mcp_tasks: struct { after: u64, out: []task.Open, decoded: *task.open_tasks.Row },
        pick_core: action.Capacity,
        decline: struct { decision: @import("../command_input.zig").PermissionDecisionCommand, faults: core.Faults },
        skill_context: struct { session: []const u8, arena: std.mem.Allocator, reload: bool },
        catalog: struct { arena: std.mem.Allocator, need: @import("../model_catalog.zig").Selection },
        core_write: CoreWrite,
        crossings: struct { clock: *Crossings, now: u64 },
        catalog_source,
        catalog_save: facts.Save.Input,
        app_wait,
        expire: struct { action_id: u64, now_ms: u64, faults: core.Faults },
        cut_off: app_call.OpenLine,
        survey: struct { paused: bool, capacity: action.Capacity },
        arguments: struct { reader: *ContentReader, start: u64, into: []u8 },
        bash: struct { reservation: action.BashReservation, faults: core.Faults },
        prepare: *Preparation,
        retry: struct { now_ms: u64, reach: ready_set.RetryReach, active: action.ActiveOperationFilter, faults: core.Faults },
        recover: struct { actions: action.ActiveOperationFilter, models: action.ActiveOperationFilter, hold_models: bool = false },
        admit: struct { kind: admission.ModelAdmissionKind, preparation: *admission.AdmissionPreparation, width: usize, first: ?history.RequestStart, faults: core.Faults },
        page: *history.RequestPage,
    };

    pub fn submit(u: *Unit, request: Request) !bool {
        assert(u.idle());
        switch (request) {
            .catalog_source => {
                assert(u.lane.index == 0);
                u.select(.catalog_source);
                const q = &u.work.catalog_source;
                q.t = .{};
                u.running(q.run.beginUnit(u.lane, &q.t, .{}));
            },
            .catalog_save => |input| {
                assert(u.lane.index == 0);
                u.select(.catalog_save);
                const job = &u.work.catalog_save;
                job.t = .{ .input = input };
                u.beginWrite(job, .{}, false);
            },
            .expire => |input| {
                u.select(.expire);
                u.work.expire.t = .{ .input = .{ .action_id = input.action_id, .now_ms = input.now_ms } };
                u.beginWrite(&u.work.expire, input.faults, false);
            },
            .cut_off => |open| u.cutOff(open, 0, null),
            .survey, .crossings, .app_wait => {
                const lane = u.lane;
                const entry = try core.enter(lane, switch (request) {
                    .survey => .dispatchWork,
                    .crossings => .publishRetryCrossings,
                    .app_wait => .nextAppCallDue,
                    else => unreachable,
                }, .none);
                const s = u.selectRead(.survey, entry);
                switch (request) {
                    .app_wait => {
                        s.reading = .{ .wait = .{ .home = lane.sliceHome() } };
                        s.reading.wait.queue(&s.reader);
                    },
                    .survey => |input| s.reading = .{ .ready = .{ .input = input, .queued = lane.beginSurvey(&s.reader, input.paused, input.capacity) } },
                    .crossings => |input| {
                        input.clock.reading = true;
                        s.reading = .{ .crossings = .{ .clock = input.clock, .now = input.now } };
                        s.reading.crossings.rows.queue(&s.reader, input.clock.through, input.now);
                    },
                    else => unreachable,
                }
                s.reader.sendRound();
                u.enterPhase(.survey);
            },
            .mcp_catalog => |source| {
                assert(u.lane.index == 0);
                u.select(.mcp_catalog);
                const job = &u.work.mcp_catalog;
                job.source = source;
                job.t = .{ .input = .{ .offered = &source.offered, .digest = &source.digest, .start = source.start } };
                u.beginWrite(job, .{}, false);
            },
            .mcp_refuse => |input| {
                assert(u.lane.homes(&input.input.selected.session));
                u.select(.mcp_refuse);
                u.work.mcp_refuse.t = .{ .input = input.input };
                u.beginWrite(&u.work.mcp_refuse, input.faults, false);
            },
            .hosted_admit => |input| {
                const lane = u.lane;
                assert(lane.homes(&input.selected.session));
                try action.validateTimeout(input.timeout_ms);
                {
                    if (!try lane.beginAdmission(1)) return false;
                    defer lane.endAdmission();
                    if (lane.reserved(input.selected.session) or lane.pendingMutationHeld(input.selected.session)) return false;
                    lane.selectSession(input.selected.session);
                }
                u.select(.hosted_admit);
                u.work.hosted_admit.t = .{ .input = .{ .io = lane.host.io, .selected = input.selected, .timeout_ms = input.timeout_ms, .local = input.local } };
                u.beginWrite(&u.work.hosted_admit, input.faults, false);
            },
            .handoff => |input| {
                assert(u.lane.homes(&input.binding.session));
                u.select(.handoff);
                u.work.handoff.t = .{ .input = .{ .binding = input.binding } };
                u.beginWrite(&u.work.handoff, input.faults, false);
            },
            .mcp_hand => |input| {
                assert(u.lane.homes(&input.input.binding.session));
                if (!task.validHandle(input.input.handle)) return error.InvalidActionTask;
                u.select(.mcp_hand);
                u.work.mcp_hand.t = .{ .input = input.input };
                u.beginWrite(&u.work.mcp_hand, input.faults, false);
            },
            inline .mcp_input, .hosted_check, .mcp_tasks => |input, tag| {
                u.select(@field(std.meta.Tag(Work), @tagName(tag)));
                const job = &@field(u.work, @tagName(tag));
                job.t = switch (tag) {
                    .mcp_input => .{ .facts = .{ .binding = input.binding, .out = input.out }, .bytes = input.bytes },
                    .hosted_check => blk: {
                        const stamp = Store.stampWatch(u.lane, &input.session);
                        break :blk .{ .binding = input, .generation = stamp.generation, .staged = stamp.staged };
                    },
                    .mcp_tasks => .{ .after = input.after, .page = .{ .out = input.out, .decoded = input.decoded } },
                    else => unreachable,
                };
                if (tag == .mcp_input) assert(u.lane.homes(&input.binding.session));
                if (tag == .hosted_check) assert(u.lane.homes(&input.session));
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .publish => |input| {
                assert(u.lane.homes(&input.session));
                u.select(.publish);
                u.work.publish.t = .atHome(input);
                u.beginWrite(&u.work.publish, .{}, false);
            },
            .decline => |input| {
                u.select(.decline);
                const job = &u.work.decline;
                job.command = input.decision;
                const session = job.command.session.slice();
                assert(u.lane.host.bindToRef(session) == u.lane);
                job.t = .{ .input = .{ .command = &job.command, .target = .{ .source = null, .action_session = try .from(session), .next_position = 0 }, .denial_reason = Store.message_denial } };
                u.beginWrite(job, input.faults, false);
            },
            .pick_core => |capacity| {
                u.select(.pick_core);
                const job = &u.work.pick_core;
                job.scratch = .{};
                job.t = .{ .lane = u.lane, .capacity = capacity, .scratch = &job.scratch };
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .skill_context => |input| {
                u.select(.skill_context);
                const job = &u.work.skill_context;
                job.t = .{ .reading = .{ .session = input.session, .allocator = input.arena }, .instructions = null };
                if (input.reload) {
                    const list = try input.arena.create(@import("domain/agents_md.zig").LatestList);
                    list.* = .{ .arena = input.arena };
                    job.t.instructions = list;
                }
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .stop => |input| {
                assert(u.lane.homes(&input.binding.session));
                u.select(.stop);
                const job = &u.work.stop;
                job.t = .{ .input = .{ .source = .{ .model = .{ .binding = input.binding, .target = input.target } } } };
                u.beginWrite(job, input.faults, false);
            },
            .action_read => |input| {
                assert(u.lane.host.bindToRef(input.request.session.slice()) == u.lane);
                u.select(.action_read);
                const job = &u.work.action_read;
                job.t = .{ .page = try .init(input.arena, input.request, input.out) };
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .parts => |walk| {
                u.select(.parts);
                const job = &u.work.parts;
                job.t = .{ .walk = walk };
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .transcript => |transcript| switch (transcript) {
                .page => |input| {
                    try input.request.validate();
                    assert(input.previews.len >= input.request.limit and input.request.view == .raw);
                    assert(u.lane.host.bindToRef(input.request.session.slice()) == u.lane);
                    u.select(.transcript);
                    const job = &u.work.transcript;
                    job.t = .{ .io = u.lane.host.io, .request = input.request, .page = input.page, .previews = input.previews, .scratch = &input.workspace.scratch, .item_reads = &input.workspace.items };
                    u.running(job.run.beginUnit(u.lane, &job.t, .{}));
                },
                inline .entry, .search => |input| {
                    try input.read.validate();
                    assert(u.lane.host.bindToRef(input.request.session.slice()) == u.lane);
                    u.startRead(.transcript_read, &input.job);
                },
            },
            .catalog => |input| {
                const pages = try input.arena.create(facts.Reading);
                pages.* = .{ .selection = .{ .arena = input.arena }, .need = input.need };
                u.select(.catalog);
                const job = &u.work.catalog;
                job.t = .{ .pages = pages };
                u.running(job.run.beginUnit(u.lane, &job.t, .{}));
            },
            .core_write => |write| switch (write.input) {
                inline else => |input, tag| {
                    if (comptime @hasField(@TypeOf(input), "binding")) assert(u.lane.homes(&input.binding.session)) else assert(u.lane.homes(&input.selected.session));
                    u.select(@field(std.meta.Tag(Work), @tagName(tag)));
                    const job = &@field(u.work, @tagName(tag));
                    job.t = .{ .input = input };
                    u.beginWrite(job, write.faults, false);
                },
            },
            .arguments => |input| try u.readArguments(input.reader, input.start, input.into),
            .bash => |input| return u.pickBash(input.reservation, input.faults),
            .prepare => |prep| {
                if (prep.next() == .idle) return false;
                assert(u.lane.homes(&prep.owner()));
                if (prep.next() == .freeze) {
                    u.select(.freeze);
                    const f = &u.work.freeze;
                    f.prep = prep;
                    f.t = .{ .input = Freeze.inputFor(u.lane, prep.freezing.?) };
                    u.beginWrite(f, .{}, false);
                } else {
                    u.select(.prepare);
                    const q = &u.work.prepare;
                    q.task = .{ .prep = prep };
                    u.running(q.run.beginUnit(u.lane, &q.task, .{}));
                }
            },
            .recover => |active| switch (u.restart.next(u.lane, active.hold_models) orelse return false) {
                .actions => {
                    u.select(.uncertain);
                    const job = &u.work.uncertain;
                    job.t = .{ .input = .{ .page = &u.restart.page, .active = active.actions, .scope = .{ .host = @import("domain/app_call.zig").Claimant.instanceRange(u.lane.host.instance) } } };
                    u.beginWrite(job, .{}, false);
                },
                .models => {
                    u.select(.exhausted);
                    const job = &u.work.exhausted;
                    job.t = .{ .input = .{ .page = &u.restart.page, .active = active.models } };
                    u.beginWrite(job, .{}, false);
                },
            },
            .retry => |input| {
                const lane = u.lane;
                if (!lane.current()) return false;
                const due = try lane.reserveRetry(input.now_ms, input.reach, input.active) orelse return false;
                u.select(.retry);
                const retry = &u.work.retry;
                retry.* = .{ .entry = undefined, .run = undefined, .answer = undefined, .faults = input.faults, .input = .{.{ .id = due.operation, .session = due.session, .now_ms = input.now_ms }} };
                Lane.startBatch(lane);
                u.running(retry.claim(lane));
            },
            .admit => |input| return u.admit(input.kind, input.preparation, input.width, input.first, input.faults),
            .page => |page| try u.read(page),
        }
        return true;
    }

    fn cutOff(u: *Unit, open: app_call.OpenLine, after: u64, caller: ?*core.LaneCutoff) void {
        u.select(.cut_off);
        const job = &u.work.cut_off;
        job.caller = caller;
        job.page = .{ .after = after, .left = u.lane.ready.leftOut() };
        const closed = action.RecoverUncertain.Closed{
            .open = open,
            .home = if (caller == null) u.lane.sliceHome() else null,
            .instance = app_call.Claimant.instanceRange(u.lane.host.instance),
        };
        job.t = .{ .input = .{ .active = .empty(), .scope = .{ .closed = closed }, .page = &job.page } };
        u.beginWrite(job, if (caller) |client| client.faults else .{}, false);
    }

    fn local(answer: anyerror!transition.Routed(bool)) !bool {
        return switch (try answer) {
            .done => |changed| changed,
            .routed => error.WrongActionHome,
        };
    }

    pub const Result = union(enum) {
        mcp_catalog: anyerror!bool,
        mcp_refuse: anyerror!void,
        hosted_admit: anyerror!?action.ActionAttemptAdmission,
        mcp_input: anyerror!void,
        hosted_check: anyerror!@import("../attempt.zig").MessageCutoff,
        handoff: anyerror!void,
        mcp_hand: anyerror!task.HandToServer.Result,
        mcp_tasks: anyerror!usize,
        core_pick: anyerror!?action.CoreWork,
        skill_context: anyerror!skills.ToolContext.Result,
        catalog: anyerror!ReadCatalog.Result,
        transcript: anyerror!void,
        parts: anyerror!PartStep.Result,
        stopped: anyerror!stop_action.Outcome,
        action_read: anyerror!void,
        core_done: anyerror!void,
        publish: anyerror!value.Result,
        catalog_source: anyerror!?facts.Source,
        catalog_save: anyerror!void,
        app_wait: anyerror!?AppDeadline,
        expire: anyerror!bool,
        cut_off: anyerror!bool,
        survey: anyerror!void,
        standing: struct { check: core.Launch, result: anyerror!Standing.Result, control: ?Standing.Key },
        promote: anyerror!Control.Result,
        client,
        failure: struct { binding: LaunchBinding, result: anyerror!void },
        claim: struct { binding: core.AttemptBinding, result: anyerror!bool },
        arguments: struct { reader: *ContentReader, start: u64, length: usize, result: anyerror!void },
        preparation: anyerror!void,
        recovery: anyerror!bool,
        admission: struct { saved: []admission.AttemptAdmission, result: anyerror!usize, fallback: bool },
        page,
        model: struct { binding: core.AttemptBinding, result: Store.BashAnswer },
        bash: Store.BashAnswer,
        action: struct { binding: action.ActionAttemptBinding, result: anyerror!action.ActionSettlement },
    };

    fn failureAnswer(u: *Unit, comptime T: type, binding: LaunchBinding, result: anyerror!T) anyerror!T {
        return result catch |err| {
            const cause = core.unsavedFailure(err);
            if (cause == error.SessionDamaged) u.lane.dropDamaged(binding.session(), err, "model failure save");
            return cause;
        };
    }

    fn declineAnswer(u: *Unit, job: *@FieldType(Work, "decline")) anyerror!void {
        return u.servedCore(job.command.session.slice()[0..@import("../session_id.zig").bytes].*, if (job.run.provenAnswer(u.lost())) |reply| {
            _ = Store.noteControl(u.lane, reply);
        } else |err| err);
    }

    fn servedCore(u: *Unit, session: @import("../change_ring.zig").Id, answer: anyerror!void) anyerror!void {
        const operation = u.failurePhase().?;
        answer catch |err| if (err != error.StaleActionAttemptBinding) {
            _ = try u.lane.orLeftOut(session, operation, answer);
            return;
        };
        _ = u.lane.leaveOutRepeated(.core, session, operation);
        return answer;
    }

    fn leavingDamaged(u: *Unit, prep: *Preparation, result: anyerror!void) anyerror!void {
        result catch |err| {
            _ = try u.lane.orLeftOut(prep.owner(), "AdmitModel", @as(anyerror!void, err));
            prep.deinit();
        };
    }

    pub fn completion(u: *Unit) Result {
        if (u.borrowed) |job| {
            u.borrowed = null;
            const failed = u.lost();
            job.answer = u.localResult();
            u.lane.finishLoan(&job.loan, if (failed) error.StoreFenced else {});
            return .client;
        }
        return u.localResult();
    }

    fn hostedAdmission(u: *Unit, job: *Job(action.AdmitSelected)) !?action.ActionAttemptAdmission {
        const session = job.t.input.selected.session;
        const answer = u.lane.selectedAnswer(session, job.run.provenAnswer(u.lost()));
        var admitted = (answer catch null) orelse {
            u.lane.releaseSession(session);
            return answer;
        };
        admitted.watch = job.t.watch();
        const saved = Store.actionWatchedFrom(u.lane, admitted).?;
        u.lane.authorize(saved);
        return saved;
    }

    fn localResult(u: *Unit) Result {
        assert(u.idle() and u.retained.members().len <= 1);
        if (u.saving_failure) {
            u.saving_failure = false;
            if (u.work == .claim) return u.claimResult();
            const terminal: *Terminal = @fieldParentPtr("node", u.failures.popFirst().?);
            defer Terminal.destroy(&terminal.node);
            return .{ .failure = .{ .binding = terminal.binding(), .result = switch (u.work) {
                .failure => |*f| u.failureAnswer(void, terminal.binding(), f.run.provenAnswer(u.lost())),
                .action => if (u.retained.members()[0].action.answer.?) |_| {} else |err| err,
                else => unreachable,
            } } };
        }
        return switch (u.work) {
            .mcp_catalog => |*m| .{ .mcp_catalog = m.source.finish(u.lane.host, m.run.provenAnswer(u.lost())) },
            .hosted_admit => |*m| .{ .hosted_admit = u.hostedAdmission(m) },
            .mcp_hand => |*m| .{ .mcp_hand = if (m.run.provenAnswer(u.lost())) |handed_at| answer: {
                u.lane.finishAttempt(.of(m.t.input.binding), null);
                break :answer handed_at;
            } else |err| err },
            inline .handoff, .mcp_refuse, .mcp_input, .hosted_check, .mcp_tasks => |*job, tag| @unionInit(Result, @tagName(tag), job.run.provenAnswer(u.lost())),
            .pick_core => |*job| .{ .core_pick = if (job.t.orLeftOut(job.run.answer)) |picked| picked orelse null else |err| err },
            .skill_context => |*job| answer: {
                defer job.t.reading.deinit();
                break :answer .{ .skill_context = job.run.answer };
            },
            .catalog => |*job| .{ .catalog = job.run.answer },
            .transcript => |*job| answer: {
                defer job.t.deinit();
                break :answer .{ .transcript = job.run.answer };
            },
            .transcript_read => |*query| answer: {
                defer query.t.job.query.activity.deinit();
                break :answer .{ .transcript = query.run.provenAnswer(u.lost()) };
            },
            .parts => |*job| .{ .parts = job.run.answer },
            .stop => |*job| .{ .stopped = if (job.run.provenAnswer(u.lost())) |reply| answer: {
                if (reply.model == .selected or reply.model == .pending) core.announce(u.lane, .control);
                break :answer reply.model;
            } else |err| err },
            .decline => |*job| .{ .core_done = u.declineAnswer(job) },
            .action_read => |*job| .{ .action_read = job.run.answer },
            inline .resolve_core, .find_tools, .settle_skill, .unavailable => |*job| .{ .core_done = u.servedCore(job.t.owner().session, if (job.run.provenAnswer(u.lost())) |_| {} else |err| err) },
            .publish => |*job| .{ .publish = job.run.provenAnswer(u.lost()) },
            .failure => .{ .preparation = {} },
            .failure_floor => |*job| blk: {
                job.run.provenAnswer(u.lost()) catch |err| {
                    const binding = u.retireFloor(null).?;
                    break :blk .{ .failure = .{ .binding = binding, .result = u.failureAnswer(void, binding, err) } };
                };
                u.floors.append(u.floors.popFirst().?);
                break :blk .{ .preparation = {} };
            },
            .claim => unreachable,
            .catalog_source => |*q| .{ .catalog_source = q.run.answer },
            .catalog_save => |*job| .{ .catalog_save = job.run.provenAnswer(u.lost()) },
            .expire => |*job| .{ .expire = local(job.run.provenAnswer(u.lost())) },
            .cut_off => |*job| if (job.caller != null) .client else .{ .cut_off = local(job.run.provenAnswer(u.lost())) },
            .survey => |*s| switch (s.reading) {
                .wait => |wait| .{ .app_wait = if (s.result) wait.due else |err| err },
                else => .{ .survey = s.result },
            },
            .standing => |*s| .{ .standing = .{ .check = s.t.check, .result = s.run.answer, .control = s.t.control() } },
            .promote => |*p| .{ .promote = p.run.provenAnswer(u.lost()) },
            .mail, .proof, .preflight, .mutation, .activity_page, .read => .client,
            .model, .action => u.retained.members()[0].result(),
            .arguments => |*a| .{ .arguments = .{ .reader = a.source, .start = a.start, .length = a.into.len, .result = a.result } },
            .prepare => |*q| .{ .preparation = u.leavingDamaged(q.task.prep, q.run.answer) },
            .freeze => |*f| .{ .preparation = u.leavingDamaged(f.prep, f.prep.frozen(f.run.provenAnswer(u.lost()))) },
            .uncertain => |*r| .{ .recovery = if (u.restart.finish(u.lane, r.t.input.active, r.run.provenAnswer(u.lost()))) |_| false else |err| err },
            .exhausted => |*r| .{ .recovery = u.restart.finish(u.lane, r.t.input.active, r.run.provenAnswer(u.lost())) },
            .retry => |*r| .{ .admission = .{ .saved = r.saved[0 .. r.result catch 0], .result = r.result, .fallback = false } },
            .admission => |*a| .{ .admission = .{ .saved = a.items(), .result = a.result, .fallback = a.fallback } },
            .page, .seal, .query => .page,
            .bash => |*b| .{ .bash = if (u.lost()) Queue.lostAnswer(@TypeOf(b.result), b.result) else b.result },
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
        while (u.floors.popFirst()) |node| Terminal.destroy(node);
        u.restart.queue.deinit(std.heap.page_allocator);
        u.restart = .{};
        u.lane.detach();
    }

    fn enterPhase(u: *Unit, phase: Lane.Phase) void {
        assert(switch (phase) {
            .idle => !u.idle(),
            .reclaiming => !u.idle() and u.phase != .reclaiming,
            .held => u.phase == .running,
            .closing => u.phase == .running or u.held(),
            .landing => u.phase == .closing or u.phase == .reclaiming,
            .survey, .preflight, .arguments, .running => u.idle(),
        });
        u.phase = phase;
    }

    pub fn init(u: *Unit, lane: *Lane) void {
        initUnfilled(u, .{ .lane = lane }, &.{ "began", "closing", "group", "work", "retained" });
        u.retained.reset(false);
    }

    fn select(u: *Unit, comptime tag: std.meta.Tag(Work)) void {
        assert(u.idle() or u.held());
        if (u.idle() and u.retained.state != .replaying) u.retained.reset(u.lane.inheritedGroup());
        u.settlement = null;
        u.work = @unionInit(Work, @tagName(tag), undefined);
    }

    fn selectRead(u: *Unit, comptime tag: std.meta.Tag(Work), entry: core.Entry) *@FieldType(Work, @tagName(tag)) {
        u.select(tag);
        const pending = &@field(u.work, @tagName(tag));
        pending.entry = entry;
        pending.reader.initResumable(&pending.entry);
        return pending;
    }

    pub fn discovering(u: *const Unit) bool {
        return u.restart.scanning != null;
    }

    pub fn survey(u: *Unit, paused: bool, capacity: action.Capacity) !bool {
        if (u.lane.reuseSurvey()) return false;
        return u.submit(.{ .survey = .{ .paused = paused, .capacity = capacity } });
    }

    pub fn retryDeadline(u: *Unit, ms: u64) ?u64 {
        if (!u.lane.available() or !u.lane.current()) return null;
        return u.lane.nextAdmittedRetry(ms);
    }

    pub fn attemptsRunning(u: *const Unit) bool {
        return u.lane.current() and u.lane.attemptsRunning();
    }

    pub fn retryReach(u: *Unit, now_ms: u64, sweep_due: bool) ?ready_set.RetryReach {
        if (sweep_due and u.attemptsRunning()) return .scheduled_and_running;
        return if (u.lane.retryDue(now_ms)) .scheduled else null;
    }

    pub fn retryPaused(u: *Unit) bool {
        return u.lane.current() and u.lane.retryPaused();
    }

    pub fn available(u: *const Unit) bool {
        return u.lane.available();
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
            .mutation => |session| {
                for (u.retained.members()) |*member| {
                    if (member.* == .model and std.meta.eql(member.model.input.binding.session, session)) return .advance;
                }
                return .mutation;
            },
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

    pub fn readable(u: *Unit, session: @import("../change_ring.zig").Id, operation: []const u8, received: anyerror!void) !bool {
        return try u.lane.orLeftOut(session, operation, received) != null;
    }

    pub fn promote(u: *Unit, binding: action.ActionAttemptBinding) void {
        assert(u.idle());
        u.select(.promote);
        const p = &u.work.promote;
        p.t = .{ .input = .{ .source = .{ .live_action = .{ .session = binding.session, .action_id = binding.action_id } }, .scratch = u.lane.reportScratch(Control.Scratch) } };
        u.beginWrite(p, .{}, false);
    }

    fn startMail(u: *Unit, hop: *@import("mail_round.zig").Hop) void {
        const lane = u.lane;
        if (hop.writes()) Lane.startBatch(lane);
        switch (hop.work) {
            inline else => |*job| u.running(job.run.beginUnit(lane, &job.t, hop.faults)),
        }
    }

    pub fn receive(u: *Unit, others_ready: bool) bool {
        assert(u.idle() or u.continuation(true) == .mutation);
        const lane = u.lane;
        const caller = lane.takeLoan() orelse return false;
        u.startLoan(caller, others_ready);
        return true;
    }

    fn startLoan(u: *Unit, caller: *Client, others_ready: bool) void {
        const lane = u.lane;
        switch (caller.kind) {
            .transcript => {
                const job: *TranscriptLoan = @fieldParentPtr("loan", caller);
                _ = u.submit(job.request) catch |err| {
                    lane.finishLoan(caller, err);
                    return;
                };
                u.borrowed = job;
            },
            .mail => {
                u.select(.mail);
                const hop: *@import("mail_round.zig").Hop = @alignCast(@fieldParentPtr("loan", caller));
                u.work.mail = hop;
                u.startMail(hop);
            },
            .marker, .proof => {
                u.select(.proof);
                lane.finishLoan(caller, {});
            },

            .snapshot, .read => {
                const job: *core.LaneRead = @fieldParentPtr("loan", caller);
                if (job.query == .corpus) {
                    u.select(.proof);
                    return lane.finishLoan(caller, lane.searchCorpus(job.query.corpus.request, job.query.corpus.out));
                }
                if (job.query == .activity_page) {
                    u.select(.activity_page);
                    const page = &u.work.activity_page;
                    page.job = job;
                    page.t = lane.activityQuery(job, &page.scratch) orelse {
                        u.select(.proof);
                        return lane.finishLoan(caller, {});
                    };
                    return u.running(page.run.beginUnit(lane, &page.t, .{}));
                }
                u.startRead(.read, job);
            },
            .app_cutoff => {
                const job: *core.LaneCutoff = @fieldParentPtr("loan", caller);
                u.cutOff(job.input.open, job.input.after, job);
            },
            inline else => |kind| u.beginMutation(kind, caller, others_ready),
            .permission, .preflight, .report => {
                if (caller.kind == .permission) {
                    const decision: *core.Mutation(commands.DecidePermission) = @fieldParentPtr("loan", caller);
                    if (decision.input.target != null) {
                        u.beginMutation(.permission, caller, others_ready);
                        return;
                    }
                }
                u.select(.preflight);
                u.work.preflight.beginLoanRead(lane, caller) catch |err| {
                    lane.finishLoan(caller, err);
                    return;
                };
                u.enterPhase(.preflight);
            },
        }
    }

    fn startRead(u: *Unit, comptime tag: std.meta.Tag(Work), job: *core.LaneRead) void {
        u.select(tag);
        const query = &@field(u.work, @tagName(tag));
        query.t = .{ .db = u.lane.host, .lane = u.lane, .job = job };
        u.running(query.run.beginUnit(u.lane, &query.t, .{}));
    }

    fn beginMutation(u: *Unit, comptime kind: Client.Operation, caller: *Client, others_ready: bool) void {
        u.select(.mutation);
        u.work.mutation = @unionInit(Mutation, @tagName(kind), undefined);
        const w = &@field(u.work.mutation, @tagName(kind));
        comptime assert(@TypeOf(w.*).operation == kind);
        w.job = @fieldParentPtr("loan", caller);
        if (kind == .message) u.retained.reserve(.{ .message = .{ .input = w.job } });
        w.t = if (kind == .action_publish) .atHome(w.job.input) else .{ .input = w.job.input };
        u.beginWrite(w, w.job.faults, others_ready);
    }

    pub fn readArguments(u: *Unit, source: *ContentReader, start: u64, into: []u8) !void {
        assert(u.idle() and source.active and source.lane == u.lane);
        const count = try source.window.fills(start, into);
        assert(count != 0);
        const a = u.selectRead(.arguments, try core.enter(u.lane, .readOwnedContent, .none));
        a.source = source;
        a.start = start;
        a.into = into[0..count];
        a.reader.sendRaw(@intCast(source.window.content_id), start, count);
        u.enterPhase(.arguments);
    }

    pub fn pickBash(u: *Unit, reservation: action.BashReservation, faults: core.Faults) !bool {
        const lane = u.lane;
        assert(u.idle());
        try action.validateTimeout(reservation.timeout_ms);
        var picks: [1]ready_set.ActionPick = undefined;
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
        return switch (u.work) {
            .admission => |*batch| batch.width,
            .retry => |*retry| retry.input.len,
            else => unreachable,
        };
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
            seal.view = page;
            seal.t = .{ .input = page.sealInput() };
            u.beginWrite(seal, .{}, false);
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

    pub fn settleModel(u: *Unit, item: Store.SettleItem, others_ready: bool) !void {
        assert((u.idle() or u.held()) and u.lane.homes(&item.binding.session));
        u.select(.model);
        try u.work.model.init(u.lane.host, item);
        u.retained.reserve(.{ .model = .{ .input = item } });
        u.beginWrite(&u.work.model, item.faults, others_ready);
    }

    pub fn settleAction(u: *Unit, item: Store.ActionSettleItem, others_ready: bool) !void {
        assert((u.idle() or u.held()) and u.lane.homes(&item.binding.session));
        u.select(.action);
        try u.work.action.init(u.lane.host, item);
        u.retained.reserve(.{ .action = .{ .input = item } });
        u.beginWrite(&u.work.action, item.faults, others_ready);
    }

    fn beginWrite(u: *Unit, job: anytype, faults: core.Faults, others_ready: bool) void {
        if (u.held()) u.enterPhase(.idle);
        Lane.startBatch(u.lane);
        u.group_begun = false;
        const Written = @TypeOf(job.*);
        if (Written == Writing(commands.SubmitMessage) or Written == Writing(commands.Configure) or Written == Store.OutputUnit) {
            u.lane.openWrite(u.retained.len <= 1 and u.retained.state != .replaying and !others_ready and u.lane.nextLoan() == .none);
        }
        u.running(job.run.beginUnit(u.lane, &job.t, faults));
    }

    fn claimResult(u: *Unit) Result {
        const terminal: *Terminal = @fieldParentPtr("node", u.failures.first.?);
        const claim = terminal.input.refresh;
        const claimed = u.failureAnswer(bool, terminal.binding(), u.work.claim.run.provenAnswer(u.lost()));
        const declined = if (claimed) |saved| !saved else |_| false;
        if (declined) {
            terminal.input = .{ .model = .{ .binding = claim.binding, .failure = claim.failure, .disposition = claim.disposition, .faults = claim.faults } };
        } else {
            _ = u.failures.popFirst();
            Terminal.destroy(&terminal.node);
        }
        return .{ .claim = .{ .binding = claim.binding, .result = claimed } };
    }

    fn running(u: *Unit, began: bool) void {
        u.began = began;
        u.enterPhase(.running);
    }

    pub fn nextDelivery(u: *Unit) ?Group.Delivery {
        return if (u.saving_failure) null else u.retained.take();
    }

    pub fn searchCorpus(u: *Unit, request: *const @import("../session_search.zig").Request, out: *@import("../session_search.zig").Page) !void {
        return u.lane.searchCorpus(request, out);
    }

    pub fn failurePhase(u: *const Unit) ?[]const u8 {
        return switch (u.work) {
            .admission => "Attempt admission",
            .retry => "retry Attempt admission",
            .prepare, .freeze => "Attempt admission preflight",
            .uncertain => "uncertain Action recovery",
            .exhausted => "exhausted retry recovery",
            .expire => "app call expiry",
            .cut_off => "app call cut-off",
            .standing => "control reconciliation",
            .claim => "credential refresh claim",
            .failure => "model failure save",
            .failure_floor => "overflow floor preparation",
            .pick_core => "core tool selection",
            .handoff => "Action handoff",
            .publish => "action value publication",
            .unavailable => "unavailable call arguments",
            .decline => "Message approval decline",
            .resolve_core => "core tool command",
            .find_tools => "find_tools core command",
            .stop => "stop_action core command",
            .settle_skill => "skill core settlement",
            .page => "canonical request read",
            else => null,
        };
    }

    pub fn lost(u: *const Unit) bool {
        assert(u.idle());
        return u.settlement == .failed;
    }

    const Poll = enum { ready, advance, wait };

    fn poll(u: *Unit, comptime op: Poll) bool {
        return switch (u.work) {
            .proof, .survey, .preflight, .arguments => unreachable,
            .mail => |hop| switch (hop.work) {
                inline else => |*p| pollRun(&p.run, op),
            },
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
        defer if (u.work == .mutation or u.work == .model) u.lane.endWrite();
        if (u.work == .admission) return u.work.admission.finish(u.lane, u.began);
        if (!u.began) return;
        switch (u.work) {
            .proof, .survey, .preflight, .arguments, .admission => unreachable,
            .mail => |hop| switch (hop.work) {
                inline else => |*p| p.run.finishUnit(),
            },
            .page => |*page| switch (page.unit) {
                inline else => |*p| p.run.finishUnit(),
            },
            .mutation => |*mutation| switch (mutation.*) {
                inline else => |*w| w.run.finishUnit(),
            },
            .retry => |*retry| retry.end(),
            .model => |*m| m.finish(),
            .bash => |*b| b.finish(),
            inline else => |*job| job.run.finishUnit(),
        }
    }

    pub fn settleForTesting(u: *Unit) void {
        while (!u.idle() and !u.advance()) u.awaitForTesting();
        u.lane.awaitAnswers();
    }

    pub fn settleUngroupedForTesting(u: *Unit) void {
        while (!u.idle() and !u.advance()) u.awaitForTesting();
        u.lane.awaitUngroupedForTesting();
    }

    pub fn awaitForTesting(u: *Unit) void {
        comptime assert(@import("builtin").is_test);
        if (u.ready()) return;
        switch (u.phase) {
            .idle, .held => unreachable,
            .reclaiming, .arguments => {
                var wake = @import("../DispatchWake.zig").init() catch unreachable;
                defer wake.deinit();
                Store.awaitDispatch(&.{u.lane}, wake.waitUntil(@import("../DispatchWake.zig").afterMs(1000)));
            },
            .survey => u.work.survey.reader.awaitAnswer(),
            .preflight => u.work.preflight.awaitAnswer(),
            .running => _ = u.poll(.wait),
            .closing => u.closing.awaitAnswer(),
            .landing => u.lane.awaitAnswers(),
        }
    }

    pub fn ready(u: *Unit) bool {
        return switch (u.phase) {
            .idle => false,
            .held => true,
            .reclaiming => false,
            .survey => u.work.survey.reader.answered(),
            .preflight => u.work.preflight.answered(),
            .arguments => u.work.arguments.reader.rawAnswered(),
            .running => !u.began or u.poll(.ready),
            .closing => !u.group.started or u.closing.answered(),
            .landing => u.lane.landing(u.retained.ticket.?) != .pending,
        };
    }

    fn afterRun(u: *Unit) enum { continue_mail, finish_mail, finish_page, continue_read, finish_read, done, save } {
        return switch (u.work) {
            .mail => |hop| if (hop.writes()) .save else if (hop.continueLoan()) .continue_mail else .finish_mail,
            .page, .query, .standing, .prepare, .failure_floor, .pick_core, .catalog_source, .catalog, .skill_context, .transcript, .parts, .action_read, .mcp_input, .hosted_check, .mcp_tasks => .done,
            .activity_page => .finish_page,
            inline .read, .transcript_read => |*q, tag| if (q.t.continues(q.run.answer)) .continue_read else if (tag == .read) .finish_read else .done,
            else => .save,
        };
    }

    pub fn advance(u: *Unit) bool {
        return u.advanceGrouped(false);
    }

    fn mayExtend(u: *const Unit, may_hold: bool) bool {
        return may_hold and u.retained.state != .replaying and !u.saving_failure and !u.retained.full();
    }

    fn classifySettlement(finished: bool, fenced: bool, has_cut: bool) Queue.Settlement {
        if (!finished) return .failed;
        if (!fenced) return .durable;
        return if (has_cut) .committed_but_fenced else .failed;
    }

    pub fn inlineReady(u: *Unit) bool {
        return !u.lane.engine.batches() and !u.held() and u.ready();
    }

    pub fn advanceGrouped(u: *Unit, may_hold: bool) bool {
        while (!u.step(may_hold)) {
            if (!u.inlineReady()) return false;
        }
        return true;
    }

    fn step(u: *Unit, may_hold: bool) bool {
        assert(!u.idle());
        const lane = u.lane;
        var executor: core.BatchExecutor = .{ .lane = lane };
        switch (u.phase) {
            .idle => unreachable,
            .reclaiming => return u.tryRecovery(),
            .survey => {
                const s = &u.work.survey;
                if (!s.reader.answered()) return false;
                s.result = s.entry.finish(error{}, s.finish(lane));
                const published = if (s.result) |_| s.published() else |_| false;
                s.reader.deinit();
                s.entry.release();
                if (lane.needsRecovery()) return u.reclaim();
                if (published and lane.requestWalSync() == null) return u.failRecovery();
                return u.complete();
            },
            .arguments => {
                const a = &u.work.arguments;
                if (!a.reader.rawAnswered()) return false;
                a.result = a.source.window.finishRead(a.entry, error{}, a.receive());
                a.reader.deinit();
                a.entry.release();
                if (lane.needsRecovery()) return u.reclaim();
                return u.complete();
            },
            .preflight => {
                const pre = &u.work.preflight;
                const result = pre.advance() orelse return false;
                if (lane.needsRecovery()) return u.reclaim();
                u.enterPhase(.idle);
                switch (result) {
                    .permission => {
                        u.beginMutation(.permission, pre.caller, false);
                        return false;
                    },
                    .done => |answer| lane.finishLoan(pre.caller, answer),
                }
                return true;
            },
            .running => {
                if (u.began and !u.poll(.advance)) return false;
                u.finishRun();
                if (u.work == .activity_page) u.work.activity_page.t.deinit();
                const settled = u.retained.len != 0 and u.retained.answered(&u.work, lane);
                const extend = settled and u.mayExtend(may_hold);
                if (lane.needsRecovery() and lane.shard.batch != .saved) return u.reclaim();
                switch (u.afterRun()) {
                    .continue_mail => {
                        u.enterPhase(.idle);
                        u.startMail(u.work.mail);
                        return false;
                    },
                    .continue_read => {
                        u.enterPhase(.idle);
                        switch (u.work) {
                            inline .read, .transcript_read => |*q, tag| u.startRead(tag, q.t.job),
                            else => unreachable,
                        }
                        return false;
                    },
                    .finish_mail => {
                        u.enterPhase(.idle);
                        u.work.mail.finish(lane, false);
                        return true;
                    },
                    .finish_page => {
                        u.enterPhase(.idle);
                        const q = &u.work.activity_page;
                        lane.finishPage(q.job, q.run.answer);
                        return true;
                    },
                    .finish_read => {
                        u.enterPhase(.idle);
                        const q = &u.work.read;
                        lane.finishLoan(&q.t.job.loan, q.run.answer);
                        return true;
                    },
                    .done => {
                        u.enterPhase(.idle);
                        return true;
                    },
                    .save => {},
                }
                if (u.retained.ticket == null) u.retained.ticket = lane.groupTicket();
                u.group_begun = true;
                u.group = executor.beginGroup(if (extend) lane.groupFacts() else null, .group_idle, &u.closing);
                if (u.group.plan.result == .hold) {
                    assert(executor.endGroup(u.group));
                    u.enterPhase(.held);
                    return false;
                }
                u.enterPhase(.closing);
            },
            .held => {
                u.group = executor.beginGroup(null, .group_idle, &u.closing);
                u.enterPhase(.closing);
            },
            .closing => {},
            .landing => return switch (lane.landing(u.retained.ticket.?)) {
                .pending => false,
                .durable => u.proven(),
                .lost, .redone => u.failRecovery(),
            },
        }
        if (u.group.started) switch (u.closing.advance()) {
            .pending => return false,
            .done => |outcome| u.group.outcome = outcome,
        };
        if (lane.needsRecovery()) return u.reclaim();
        return u.finishGroup();
    }

    fn reclaim(u: *Unit) bool {
        u.enterPhase(.reclaiming);
        if (u.retained.inherited) return u.failRecovery();
        return u.tryRecovery();
    }

    fn tryRecovery(u: *Unit) bool {
        return u.resumeRecovery() catch |err| {
            stderr.print("rui: Store connection {d} not regained: {s}\n", .{ u.lane.index, @errorName(err) });
            return u.failRecovery();
        };
    }

    fn failRecovery(u: *Unit) bool {
        _ = @errorName(core.fence(u.lane.host, error.StoreFenced));
        return u.abandon();
    }

    fn abandon(u: *Unit) bool {
        const lane = u.lane;
        lane.resolveLoss();
        u.settlement = .failed;
        switch (u.work) {
            inline .survey, .arguments => |*pending| pending.result = Queue.lostAnswer(@TypeOf(pending.result), pending.result),
            .preflight => |*pre| lane.finishLoan(pre.caller, error.StoreFenced),
            .activity_page => |*q| lane.finishLoan(&q.job.loan, error.StoreFenced),
            .read => |*q| lane.finishLoan(&q.t.job.loan, error.StoreFenced),
            .retry => |*r| r.result = error.StoreFenced,
            else => {},
        }
        return u.complete();
    }

    fn resumeRecovery(u: *Unit) !bool {
        const lane = u.lane;
        switch (try lane.reclaim() orelse return false) {
            .saved => if (u.group_begun) {
                u.group.outcome = {};
                return u.finishGroup();
            } else {
                u.retained.ticket = null;
            },
            .abandoned => return u.abandon(),
            .discard => u.retained.ticket = null,
        }
        lane.resolveLoss();
        if (u.retained.len != 0) {
            u.retained.resolve(lane, .discarded);
            return u.repeatMember();
        }
        u.enterPhase(.idle);
        switch (u.work) {
            .admission => |*slot| {
                slot.discard(lane);
                return true;
            },
            .bash => |*b| {
                lane.releaseSession(b.input[0].session);
                b.result = null;
                return true;
            },
            .survey => |*s| _ = try u.submit(s.request()),
            .failure, .claim => if (!try u.startFailure(false)) unreachable,
            .failure_floor => |*job| {
                job.t.work.restart();
                job.run.answer = {};
            },
            .mail => |hop| {
                hop.restart();
                u.startMail(hop);
            },
            .catalog_source => _ = try u.submit(.catalog_source),
            inline .catalog_save, .expire, .cut_off, .mcp_catalog, .mcp_refuse, .hosted_admit, .handoff, .mcp_hand, .stop, .decline, .resolve_core, .find_tools, .settle_skill, .unavailable, .publish => |*job, tag| {
                job.t = if (tag == .publish) .atHome(job.t.input) else .{ .input = job.t.input };
                u.beginWrite(job, job.run.core.faults, false);
            },
            .pick_core => |*job| _ = try u.submit(.{ .pick_core = job.t.capacity }),
            .hosted_check => |*job| _ = try u.submit(.{ .hosted_check = job.t.binding }),
            .mcp_tasks => |*job| _ = try u.submit(.{ .mcp_tasks = .{ .after = job.t.after, .out = job.t.page.out, .decoded = job.t.page.decoded } }),
            .mcp_input => |*job| _ = try u.submit(.{ .mcp_input = .{ .binding = job.t.facts.binding, .out = job.t.facts.out, .bytes = job.t.bytes } }),
            inline .catalog, .skill_context, .transcript, .parts, .action_read => |*job, tag| {
                switch (tag) {
                    .parts => job.t.walk.restart(),
                    .skill_context => {},
                    else => job.t.restart(),
                }
                u.running(job.run.beginUnit(lane, &job.t, .{}));
            },
            .preflight => |*pre| u.startLoan(pre.caller, false),
            .activity_page => |*q| u.startLoan(&q.job.loan, false),
            inline .read, .transcript_read => |*q, tag| {
                q.t.job.restart();
                u.startRead(tag, q.t.job);
            },
            .mutation => |*mutation| switch (mutation.*) {
                inline else => |*w| u.beginMutation(@TypeOf(w.*).operation, &w.job.loan, false),
            },
            .retry => |*retry| {
                lane.rejectRetry(retry.input[0].session);
                retry.result = 0;
            },
            .standing => |*s| {
                s.t = .{ .check = s.t.check };
                u.running(s.run.beginUnit(lane, &s.t, .{}));
            },
            .promote => |*p| {
                p.t = .{ .input = p.t.input };
                u.beginWrite(p, .{}, false);
            },
            inline .uncertain, .exhausted => |*r| {
                r.t = .{ .input = r.t.input };
                u.beginWrite(r, .{}, false);
            },
            .prepare => |*q| {
                q.task.prep.deinit();
                q.run.answer = {};
            },
            .freeze => |*f| _ = try u.submit(.{ .prepare = f.prep }),
            .arguments => |*a| try u.readArguments(a.source, a.start, a.into),
            .page => |*page| switch (page.unit) {
                inline else => |*job| try u.read(job.t.view),
            },
            .query => |*q| try u.read(q.t.view),
            .seal => |*seal| try u.read(seal.view),
            .proof, .model, .action => unreachable,
        }
        return u.idle();
    }

    fn repeatMember(u: *Unit) bool {
        u.retained.ticket = null;
        const member = u.retained.current();
        u.enterPhase(.idle);
        switch (member.*) {
            .message => |*m| u.beginMutation(.message, &m.input.loan, false),
            .model => |*m| u.settleModel(m.input, false) catch return u.failRecovery(),
            .action => |*a| u.settleAction(a.input, false) catch return u.failRecovery(),
        }
        return false;
    }

    fn finishGroup(u: *Unit) bool {
        const lane = u.lane;
        var executor: core.BatchExecutor = .{ .lane = lane };
        const finished = executor.endGroup(u.group);
        u.settlement = classifySettlement(finished, lane.host.isFenced(), u.group.cut != null);
        if (u.settlement == .failed) return u.failRecovery();
        if (!lane.engine.batches() and (u.group.plan.result == .commit or u.group.plan.before == .saved)) {
            u.retained.ticket = lane.requestWalSync() orelse return u.failRecovery();
            if (u.publishesToMemory()) {
                u.enterPhase(.landing);
                return false;
            }
        }
        return u.proven();
    }

    fn publishesToMemory(u: *const Unit) bool {
        return switch (u.work) {
            .catalog_save, .mcp_catalog => true,
            else => false,
        };
    }

    fn proven(u: *Unit) bool {
        const lane = u.lane;
        if (u.began and u.work == .bash) u.work.bash.stamp();
        if (u.phase == .reclaiming) lane.resolveLoss();
        u.retained.resolve(lane, .saved);
        if (u.retained.state == .replaying) return if (lane.stopping()) u.abandon() else u.repeatMember();
        return u.complete();
    }

    fn complete(u: *Unit) bool {
        const lane = u.lane;
        if (lane.stopping() and (u.phase == .reclaiming or u.retained.state == .replaying)) u.drain_mode = .retired;
        if (!u.idle()) u.enterPhase(.idle);
        if (u.lost()) u.retained.resolve(lane, .rejected);
        switch (u.work) {
            .survey => |*s| s.release(),
            .catalog_save => lane.releaseBulkMemory(.saved),
            .cut_off => |*job| {
                const result = lane.finishRecoveryPage(action.RecoverUncertain, &job.page, job.run.provenAnswer(u.lost()), .scheduled) catch |err| {
                    if (job.caller) |client| lane.finishLoan(&client.loan, err);
                    return true;
                };
                if (job.caller) |client| {
                    client.input.after = job.page.after;
                    client.reply = result;
                    lane.finishLoan(&client.loan, {});
                } else if (result == null) {
                    u.cutOff(job.t.input.scope.closed.open, job.page.after, null);
                    return false;
                }
            },
            .mail => |hop| hop.finish(lane, u.lost()),
            .mutation => |*mutation| switch (mutation.*) {
                .message => {},
                inline else => |*w| w.finish(lane, u.lost()),
            },
            .failure => |*f| if (!u.lost()) {
                const terminal: *Terminal = @fieldParentPtr("node", u.failures.first.?);
                if (model.SettleFailure.needsFloor(f.run.answer)) {
                    if (terminal.input.model.floor) |work| {
                        if (work.ready) work.restart();
                        u.floors.append(u.failures.popFirst().?);
                        u.saving_failure = false;
                        return true;
                    }
                }
                lane.finishAttempt(.of(f.t.input.binding), null);
            },
            .claim => |*c| if (!u.lost()) {
                _ = c.run.provenAnswer(false) catch lane.finishAttempt(.of(c.t.input.binding), null);
            },
            .retry => |*r| if (r.proven(u.lost())) |saved| {
                saved.* = Store.watchedFrom(lane, saved.*).?;
                lane.authorize(saved.*);
            } else lane.rejectRetry(r.input[0].session),
            .admission => |*slot| slot.resolve(lane, u.lost()),
            .bash => |*b| if (b.result catch null) |saved| {
                if (!u.lost()) lane.authorize(saved);
            } else lane.releaseSession(b.input[0].session),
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
            try std.testing.expect(!g.full());
            try std.testing.expect(g.answerModel(null));
        }
        try std.testing.expectEqual(count == 16, g.full());
        const loans = g.members();
        const offset: usize = if (count > 16) 0 else 2;
        if (offset != 0) try std.testing.expect(loans[0] == .action and loans[1] == .message);
        try std.testing.expectEqual(if (count > 16) count - 16 else count, loans.len - offset);
        for (loans[offset..]) |loan| try std.testing.expect(try loan.model.answer.? == null);
    }
    var declined: Group = .{};
    declined.reserve(.{ .model = .{ .input = undefined } });
    try std.testing.expect(!declined.answerModel(error.SupersededByControl));
    try std.testing.expectEqual(0, declined.responses);
    var actions: Group = .{};
    for (0..Group.capacity) |_| actions.reserve(.{ .action = .{ .input = undefined } });
    try std.testing.expect(actions.full());
}

test "SQLite lane commits on past a held sync while the client and its launch ticket wait" {
    for ([_]bool{ false, true }) |lost| try heldSync(lost);
}

fn heldSync(lost: bool) !void {
    const testing = @import("testing.zig");
    const Wake = @import("../DispatchWake.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const warm = try testing.configureTestSession(&storage, "warm");
    try storage.settle();
    var wake = try Wake.init();
    defer wake.deinit();
    var registration: Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), wake.sender());
    defer storage.detachDispatch(&registration);
    var stall: @import("syncer.zig").Syncer.Stall = .{};
    storage.holdSyncForTesting(&stall);
    var unit: Unit = .{ .lane = storage.bind() };
    unit.attach(wake.sender());
    defer {
        stall.open.set(io);
        unit.stop();
        while (!unit.idle() and !unit.advance()) unit.awaitForTesting();
        unit.detach();
    }
    const Request = @import("client_request.zig");
    var answered: std.Io.Event = .unset;
    const Notice = struct {
        fn notify(context: *anyopaque) void {
            const event: *std.Io.Event = @ptrCast(@alignCast(context));
            event.set(std.testing.io);
        }
    };
    var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &answered, .notify = Notice.notify } };
    defer request.deinit();
    var pin: @import("../command_input.zig").SessionPinCommand = .{ .pinned = true };
    try pin.key.set("wal-proof");
    try pin.session.set(warm.slice());
    try request.write(.session_pin, &pin, .{}, .{});
    var internal: core.LaneRead = .{ .query = .{ .exists = .{ .key = "wal-proof" } } };
    _ = try unit.lane.lend(&internal.loan, "", Unit.dispatchWake(wake.sender()));
    try std.testing.expect(unit.receive(false) and unit.advance() and unit.idle());
    try std.testing.expect(unit.receive(false) and unit.advance() and unit.idle());
    try std.testing.expect(internal.loan.returned() and internal.query.exists.saved != null);
    const ticket = try storage.durableTicketFor(warm.slice()[0..@import("../change_ring.zig").id_bytes], false);
    try std.testing.expectEqual(core.TicketState.pending, storage.ticketState(ticket));
    try std.testing.expect(request.state() == .waiting and !answered.isSet());
    storage.syncerForTesting().testing_fault.store(lost, .release);
    stall.open.set(io);
    answered.waitUncancelable(io);
    if (lost) {
        try std.testing.expectError(error.StoreFenced, request.collect());
        try std.testing.expect(storage.isFenced() and storage.ticketState(ticket) == .lost);
    } else {
        _ = (try request.collect()).session_pin;
        try std.testing.expectEqual(core.TicketState.durable, storage.ticketState(ticket));
    }
}

test "restart recovery finishes interrupted calls oldest first" {
    const testing = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var unit: Unit = .{ .lane = storage.bind() };
    var restart: Restart = .{ .scanning = null };
    defer restart.queue.deinit(std.heap.page_allocator);
    for ([_]@FieldType(action.RecoveryPage.Item, "session"){ "abc234".*, "abc235".*, "abc236".* }, 1..) |session, id| {
        try unit.lane.orderRecovery(session);
        try restart.queue.append(std.heap.page_allocator, .{ .kind = .models, .item = .{ .id = id, .session = session } });
    }
    var finished: [3]u64 = undefined;
    for (&finished) |*id| {
        try std.testing.expectEqual(.models, restart.next(unit.lane, false).?);
        id.* = restart.page.mode.recheck.id;
        try std.testing.expect(try restart.finish(unit.lane, .empty(), .{ .done = true }));
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, &finished);
}

test "held Session recovery admits its reads and holds its writes" {
    const testing = @import("testing.zig");
    const Wake = @import("../DispatchWake.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var wake = try Wake.init();
    defer wake.deinit();
    var registration: Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), wake.sender());
    defer storage.detachDispatch(&registration);
    var unit: Unit = .{ .lane = storage.bind() };
    unit.attach(wake.sender());
    defer {
        unit.stop();
        while (!unit.idle() and !unit.advance()) unit.awaitForTesting();
        unit.detach();
    }
    const session = "abc234".*;
    try unit.lane.orderRecovery(session);
    defer unit.lane.recovered(session);
    var first: core.LaneLoan = .{ .kind = .proof };
    var write: core.LaneLoan = .{ .kind = .session_pin };
    var behind: core.LaneLoan = .{ .kind = .proof };
    try std.testing.expect(try unit.lane.enqueue(&first, &session, .fixture));
    try std.testing.expect(unit.receive(false) and first.returned());
    try std.testing.expect(try unit.lane.enqueue(&write, &session, .fixture));
    try std.testing.expect(try unit.lane.enqueue(&behind, &session, .fixture));
    try std.testing.expect(!unit.receive(false));
    try std.testing.expect(unit.lane.recoveryTurn(session));
    unit.lane.inbox.jobs.remove(&write.node);
    try std.testing.expect(unit.receive(false) and behind.returned());
}

test "direct Store reads resume offline after the dispatcher detaches" {
    const testing = @import("testing.zig");
    const Wake = @import("../DispatchWake.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const key = "offline-after-detach";
    _ = try testing.configureTestSession(&storage, key);
    try storage.settle();
    var wake = try Wake.init();
    defer wake.deinit();
    var registration: Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), wake.sender());
    var unit: Unit = .{ .lane = storage.bind() };
    unit.attach(wake.sender());
    while (try storage.catchUpCorpus()) {}
    unit.stop();
    unit.detach();
    storage.detachDispatch(&registration);
    try std.testing.expect(try storage.commandExists(key));
}

noinline fn overwriteReturnedFrames() void {
    var frames: [32 * 1024]u8 = undefined;
    @memset(&frames, 0x5a);
    std.mem.doNotOptimizeAway(&frames);
}

test "a Standing check's statements read bytes that outlive the step that queued them" {
    const testing = @import("testing.zig");
    const attempt = @import("../attempt.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session: @FieldType(attempt.AttemptBinding, "session") = @splat('a');
    var t: Standing = .{ .check = .{
        .binding = .{ .model = .{ .session = session, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 } },
        .watch = .{ .session = session },
        .ticket = undefined,
    } };
    var run: transition.Run(Standing) = undefined;
    try std.testing.expect(run.beginUnit(storage.testingLane(), &t, .{}));
    var round: transition.Round(Standing) = .{ .core = &run.core };
    _ = try @call(.never_inline, Standing.step, .{ &t, &round, null });
    overwriteReturnedFrames();
    run.reader.sendRound();
    try run.reader.receiveRound();
    run.outcome = .current;
    run.finishUnit();
}
