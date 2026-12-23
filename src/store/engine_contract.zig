const DispatchWake = @import("../DispatchWake.zig");
const opening = @import("opening.zig");
const action_domain = @import("domain/action.zig");
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const Bounded = @import("../bounded.zig").Bounded;
const canonicalCwd = store_testing.canonicalCwd;
const change_ring = @import("../change_ring.zig");
const completeConfiguration = store_testing.completeConfiguration;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configuration_domain = @import("domain/configuration.zig");
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const Connection = mysql_connection.Connection;
const content_domain = @import("domain/content.zig");
const ContentReader = content_domain.ContentReader;
const ContentReference = content_domain.ContentReference;
const Drop = @TypeOf(@as(@import("engine/Mysql.zig").State, undefined).testing_drop);
const EntryPoint = shared_fixtures.EntryPoint;
const expectContent = shared_fixtures.expectContent;
const historical_domain = @import("domain/historical.zig");
const HistoricalEntryKind = historical_domain.HistoricalEntryKind;
const HistoricalSettings = historical_domain.HistoricalSettings;
const literal = @import("mysql_literal.zig");
const ModelOperationKind = historical_domain.ModelOperationKind;
const Mysql = @import("engine/Mysql.zig");
const mysql_connection = @import("wire/mysql_connection.zig");
const nextTestingItem = shared_fixtures.nextTestingItem;
const openCheckedView = shared_fixtures.openCheckedView;
const os = @import("os");
const protocol = @import("../protocol.zig");
const conversation_read = @import("../conversation_read.zig");
const reads_domain = @import("domain/reads.zig");
const report_domain = @import("domain/report.zig");
const round_budgets = shared_fixtures.round_budgets;
const pass_budgets = shared_fixtures.pass_budgets;
const rsql = @import("rsql.zig");
const schema = @import("schema.zig");
const session_search = @import("../session_search.zig");
const SessionPinReply = @import("../command_reply.zig").SessionPinReply;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleCallsForTestingWithFaults = shared_fixtures.settleCallsForTestingWithFaults;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const settleMessagesForTesting = shared_fixtures.settleMessagesForTesting;
const shared_fixtures = @import("tests.zig");
const skills_fixture_domain = @import("domain/skills.zig");
const std = @import("std");
const store_access = @import("access.zig");
const store_core = @import("Store.zig");
const store_schema = @import("schema.zig");
const store_testing = @import("testing.zig");
const engineOf = store_testing.engineOf;
const submitTestMessage = store_testing.submitTestMessage;
const testing = @import("testing.zig");
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const TestingAsk = @import("tests.zig").TestingAsk;
const TestingCall = shared_fixtures.TestingCall;
const testingContent = shared_fixtures.testingContent;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const TestingPage = store_testing.TestingPage;
const TestingScript = @import("tests.zig").TestingScript;
const testingSessionList = shared_fixtures.testingSessionList;
const testingSessionReport = shared_fixtures.testingSessionReport;
const tool_defs = @import("../tools.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const touchForTesting = shared_fixtures.touchForTesting;
const transition = @import("transition.zig");
const ViewRounds = shared_fixtures.ViewRounds;
const wire = @import("wire/mysql_connection.zig");
const wire_request = @import("../wire_request.zig");
const write_batch = @import("write_batch.zig");
const ms = @import("mysql_session_tests.zig");
const mt = @import("mysql_testing.zig");
const pt = @import("pin_tests.zig");

const Worker = struct {
    storage: *pt.Store,
    gate: *std.Io.Event,
    input: protocol.SessionPinCommand,
    reply: SessionPinReply = .infrastructure_failure,

    fn run(self: *@This()) void {
        self.gate.waitUncancelable(std.testing.io);
        self.reply = self.storage.pinSession(&self.input, .{});
    }
};

const Store = store_core.Store;

const configureTestSession = store_testing.configureTestSession;

const TestingRound = shared_fixtures.TestingRound;

const RoundMeter = shared_fixtures.RoundMeter;

const TestingDating = struct {
    pub const rounds = transition.rounds(.{ .head = .{ .always, error.TestingRead } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { session: []const u8, revision: u64, finish: enum { commit, done } };
    pub const Result = union(enum) { committed: u64, declined, done };
    pub const Ordinary = error{};
    pub const Declined = error{TestingGuard};
    pub const Guards = Declined;

    input: Input,
    loaded: TestingRound.head.Result = undefined,
    first: u64 = 0,

    pub fn step(t: *TestingDating, r: *transition.Round(TestingDating), ran: ?rounds.At) !transition.Next(TestingDating) {
        if (ran == null) {
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            return .{ .round = .head };
        }
        const positions = try r.positions(t.loaded.head);
        t.first = try positions.take(2);
        const content_id = try r.identity(.content_id);
        r.write(TestingRound.insert_content, .{ .content_id = content_id, .digest = protocol.contentDigest("dated"), .length = 5 });
        r.write(TestingRound.date_session, .{ .session = t.loaded.head, .revision = t.input.revision });
        return switch (t.input.finish) {
            .commit => .commit,
            .done => .{ .done = .done },
        };
    }

    pub fn committed(t: *const TestingDating) Result {
        return .{ .committed = t.first };
    }

    pub fn declined(_: *const TestingDating, _: Declined) Result {
        return .declined;
    }
};

pub const TestingCohortDating = struct {
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id,s.revision=k.revision AS matches," ++ rsql.session_head_columns ++
            " FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, revision: u64 }),
        .Row = struct { id: u64, matches: bool, head: rsql.SessionHead },
        .cardinality = .each,
    });
    const positions = 2;
    const Payload = [@sizeOf(change_ring.Id) + @sizeOf(u64)]u8;
    const Date = struct { session: change_ring.Id, expected_revision: u64 };

    const counted: rsql.Expect = .{ .counted = .{ .otherwise = error.SetCountMiss } };
    pub const writes = .{
        rsql.Write(.{
            .sql = "INSERT INTO content(content_id,digest,byte_length,payload,head,private) SELECT r.content_id,r.digest,@octets(r.body),r.body,r.body,0 FROM @rows(?1) r",
            .Args = rsql.RowList(struct { content_id: u64, digest: [32]u8, body: Payload }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = "UPDATE session SET label=r.session FROM @rows(?1) r WHERE session.session_ref=r.session AND session.revision=r.expected_revision",
            .Args = rsql.RowList(Date),
            .expect = counted,
        }),
        store_access.HeadChange.Statement,
    };
    pub const Input = struct { session: change_ring.Id, id: u64 = 0, revision: u64 = 1, expected: ?u64 = null, date: bool = true };
    pub const Failure = error{ TestingFailed, SessionPositionExhausted, CorruptStore };
    pub const Values = struct { position: store_access.HeadChange, date: ?Date, digest: [32]u8, body: Payload };
    pub const Identities = struct { content_id: u64 };
    pub const Result = u64;
    pub const Effect = struct { session: change_ring.Id, content_id: u64 };

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found) transition.Plan(@This()).Decision {
        if (input.revision == 0) return .{ .failed = error.TestingFailed };
        if (!row.matches) return .declined;
        var claim = store_access.Positions.of(row.head, found);
        const first = claim.take(positions) catch |err| return .{ .failed = err };
        if (input.expected) |expected| if (first != expected) return .declined;
        const payload = body(input.session, first);
        return .{ .proceed = .{
            .position = (store_access.HeadChange.of(&claim) catch |err| return .{ .failed = err }).?,
            .date = if (input.date) .{ .session = input.session, .expected_revision = input.revision } else null,
            .digest = protocol.contentDigest(&payload),
            .body = payload,
        } };
    }

    fn body(session: change_ring.Id, first: u64) Payload {
        var payload: Payload = undefined;
        @memcpy(payload[0..session.len], &session);
        std.mem.writeInt(u64, payload[session.len..], first, .little);
        return payload;
    }

    pub fn rows(values: *const Values, ids: Identities) transition.Plan(@This()).Writes {
        return .{ .{ .content_id = ids.content_id, .digest = values.digest, .body = values.body }, values.date, values.position };
    }

    pub fn result(values: Values) Result {
        return values.position.head.next_position.get();
    }

    pub fn effect(input: Input, ids: Identities) Effect {
        return .{ .session = input.session, .content_id = ids.content_id };
    }
};

pub const TestingContentPlan = struct {
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id," ++ rsql.session_head_columns ++ " FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct { id: u64, head: rsql.SessionHead },
        .cardinality = .each,
    });
    pub const lookups = .{content_domain.PlanLookup};
    const Effort = enum { low, xhigh };
    const Instructions = struct { session: change_ring.Id, content_id: u64, label: Bounded(64), reservation: ?u64, effort: ?Effort };
    pub const writes = .{rsql.Write(.{
        .sql = "UPDATE session SET instructions_content_id=r.content_id,label=r.label,output_reservation=r.reservation,reasoning_effort=r.effort FROM @rows(?1) r WHERE session.session_ref=r.session",
        .Args = rsql.RowList(Instructions),
        .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
    })};
    const Bodies = content_domain.Interning(2);
    pub const Input = struct { id: u64, session: change_ring.Id, bodies: []const []const u8, label: []const u8 = "interned" };
    pub const Failure = error{ CorruptStore, ValueTooLong, InvalidUtf8 };
    pub const Values = struct { session: change_ring.Id, contents: Bodies, label: Bounded(64) };
    pub const Identities = struct {};
    pub const Result = [2]u64;
    pub const Effect = struct {};

    fn bodies(input: *const Input) Bodies {
        var list: Bodies = .{};
        for (input.bodies) |body| _ = list.add(body, false);
        return list;
    }

    pub fn lookupCounts(input: *const Input) [1]usize {
        return .{input.bodies.len};
    }

    pub fn lookupKeys(input: *const Input, content_slot: u8, keys: *transition.Plan(@This()).LookupKeys) void {
        bodies(input).keys(input.id, content_slot, &keys[0]);
    }

    pub fn decide(_: *const Read.Row, input: Input, _: ?rsql.HeadsRead.Found, found: transition.Plan(@This()).Matches) transition.Plan(@This()).Decision {
        var values: Values = .{ .session = input.session, .contents = bodies(&input), .label = Bounded(64).from(input.label) catch |err| return .{ .failed = err } };
        values.contents.found(found[0]) catch |err| return .{ .failed = err };
        return .{ .proceed = values };
    }

    pub fn rows(values: *const Values, _: Identities) transition.Plan(@This()).Writes {
        const shared = values.contents.len == 1;
        return .{.{ .session = values.session, .content_id = values.contents.ids[0], .label = values.label, .reservation = if (shared) 4096 else null, .effort = if (shared) .xhigh else null }};
    }

    pub fn result(values: Values) Result {
        return .{ values.contents.ids[0], if (values.contents.len > 1) values.contents.ids[1] else 0 };
    }

    pub fn effect(_: Input, _: Identities) Effect {
        return .{};
    }
};

fn planInterning(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const T = TestingContentPlan;
    var sessions: [4]change_ring.Id = undefined;
    for (&sessions, [_][]const u8{ "intern-a", "intern-b", "intern-c", "intern-d" }) |*session, name| {
        const ref = try configureTestSession(&storage, name);
        session.* = ref.slice()[0..session.len].*;
    }
    const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
    var seed_answer: [1]transition.Plan(T).Answer = undefined;
    _ = try transition.applyGroup(storage.testingLane(), T, &.{.{ .id = 14, .session = sessions[3], .bodies = &.{"interned before the set"} }}, &seed_answer, .{});
    const existing = seed_answer[0].verdict.committed[0];
    try std.testing.expectEqual(contents + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    const fresh = "interned once for the whole set";
    const label = "a'b\"c\\é€😀";
    const inputs = [_]T.Input{
        .{ .id = 17, .session = sessions[0], .bodies = &.{ fresh, "interned before the set" } },
        .{ .id = 16, .session = sessions[1], .bodies = &.{fresh}, .label = label },
        .{ .id = 15, .session = sessions[2], .bodies = &.{"interned before the set"} },
    };
    var answers: [inputs.len]transition.Plan(T).Answer = undefined;
    try std.testing.expectEqual(inputs.len, (try transition.applyGroup(storage.testingLane(), T, &inputs, &answers, .{})).len);
    const shared = answers[0].verdict.committed[0];
    try std.testing.expectEqual(existing, answers[0].verdict.committed[1]);
    try std.testing.expectEqual(shared, answers[1].verdict.committed[0]);
    try std.testing.expectEqual(existing, answers[2].verdict.committed[0]);
    try std.testing.expectEqual(contents + 2, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    try expectContent(&storage, .{ .length = fresh.len, .digest = protocol.contentDigest(fresh) }, fresh);
    const ref: []const u8 = &sessions[1];
    try std.testing.expectEqual(shared, try store_testing.queryU64(&storage, "SELECT instructions_content_id FROM session WHERE session_ref=?1", .{ref}));
    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND label=?2 AND output_reservation=4096 AND reasoning_effort='xhigh'", .{ ref, label }));
    const first: []const u8 = &sessions[0];
    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND output_reservation IS NULL AND reasoning_effort IS NULL", .{first}));
    try std.testing.expect(!storage.isFenced());
}

fn planDatingAnswers(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const T = TestingCohortDating;
    var inputs: [5]T.Input = undefined;
    var answers: [inputs.len]transition.Plan(T).Answer = undefined;
    inputs[2] = .{ .session = @splat('!') };
    for ([_]usize{ 0, 1, 3, 4 }, [_]u64{ 1, 99, 0, 1 }, [_][]const u8{ "plan-a", "plan-b", "plan-c", "plan-d" }) |i, revision, name| {
        const input = &inputs[i];
        const session = try configureTestSession(&storage, name);
        input.* = .{ .session = session.slice()[0..input.session.len].*, .revision = revision };
    }
    inputs[4].date = false;
    const ref: []const u8 = &inputs[0].session;
    const first = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{ref});
    const before = storage.identities().next.get(.content_id);
    const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
    try std.testing.expectEqual(inputs.len, (try transition.applyGroup(storage.testingLane(), T, &inputs, &answers, .{})).len);
    try std.testing.expectEqual(first, answers[0].verdict.committed);
    try std.testing.expectEqual(before, answers[0].effect.?.content_id);
    try std.testing.expect(answers[1].verdict == .declined and answers[1].effect == null);
    try std.testing.expect(answers[2].verdict.failed == error.InvalidSession and answers[2].effect == null);
    try std.testing.expect(answers[3].verdict.failed == error.TestingFailed and answers[3].effect == null);
    try std.testing.expectEqual(before + 1, answers[4].effect.?.content_id);
    try std.testing.expectEqual(before + 2, storage.identities().next.get(.content_id));
    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE label=session_ref", .{}));
    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE label=?1", .{ref}));
    try std.testing.expectEqual(contents + 2, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    try std.testing.expectEqual(first + T.positions, try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{ref}));
    for ([_]usize{ 0, 4 }) |i| {
        const payload = T.body(inputs[i].session, answers[i].verdict.committed);
        try expectContent(&storage, .{ .length = payload.len, .digest = protocol.contentDigest(&payload) }, &payload);
    }
    try std.testing.expect(!storage.isFenced());
}

fn planLostRead(case: *store_testing.Case) !void {
    if (case.engine != .mysql) return;
    const T = TestingCohortDating;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    var open = true;
    defer if (open) storage.close() catch unreachable;
    var inputs: [2]T.Input = undefined;
    for (&inputs, [_][]const u8{ "lost-a", "lost-b" }) |*input, name| {
        const ref = try configureTestSession(&storage, name);
        input.* = .{ .session = ref.slice()[0..input.session.len].* };
    }
    const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
    const positions = try store_testing.queryU64(&storage, "SELECT sum(next_position) FROM session_state", .{});
    var answers: [inputs.len]transition.Plan(T).Answer = @splat(.{ .verdict = .gone });
    engineOf(storage.testingLane()).mysql.state.testing_drop = .next_pass;
    try std.testing.expectError(error.StoreConnectionLost, transition.applyGroup(storage.testingLane(), T, &inputs, &answers, .{}));
    for (answers) |answer| try std.testing.expect(answer.verdict == .gone and answer.effect == null);
    open = false;
    try storage.close();
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    open = true;
    try std.testing.expectEqual(contents, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    try std.testing.expectEqual(positions, try store_testing.queryU64(&storage, "SELECT sum(next_position) FROM session_state", .{}));
}

const PlanState = enum { ready, declined, deleted_before, deleted_between, same, bash_closed, arguments_gone, in_transit };
const plan_width = rsql.HeadsRead.capacity + 1;

const DatingFixture = struct {
    const T = TestingCohortDating;

    fn prepare(seed: *PlanSnapshot, states: []const PlanState, inputs: []T.Input) !void {
        for (states, 0..) |state, i| {
            const session = if (state != .same) seed.sessions[i] else if (i == 0) seed.sessions[1] else inputs[i - 1].session;
            inputs[i] = .{ .id = 100 + i, .session = session, .revision = if (state == .declined) 99 else 1 };
            if (state == .same and i != 0 and states[i - 1] == .ready) {
                const ref: []const u8 = &session;
                inputs[i].expected = T.positions + try store_testing.queryU64(&seed.storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{ref});
            }
        }
    }

    fn remove(storage: *Store, input: T.Input) !void {
        const session: []const u8 = &input.session;
        try store_testing.handDelete(storage, "DELETE FROM session_state WHERE session_ref=?1", .{session});
    }
};

const BashFixture = struct {
    const T = action_domain.AdmitNextBash;

    fn prepare(seed: *PlanSnapshot, states: []const PlanState, inputs: []T.Input) !void {
        var previous: usize = 1;
        for (states, 0..) |state, i| {
            const index = if (state == .same) previous else i;
            previous = index;
            var capacity: action_domain.Capacity = .fromFree(if (state == .declined) 0 else 1, true);
            if (state == .bash_closed) capacity.bash_open = false;
            inputs[i] = .{
                .session = seed.sessions[index],
                .id = seed.actions[index],
                .capacity = capacity,
                .timeout_ms = 3000 + i,
                .handle = std.fmt.bytesToHex(@as([16]u8, @splat(@intCast(i))), .lower),
                .workspace = &seed.workspaces[i],
            };
        }
    }

    fn arrange(seed: *PlanSnapshot, storage: *Store, states: []const PlanState, inputs: []T.Input) !void {
        for (states, inputs, 0..) |state, input, i| switch (state) {
            .arguments_gone => try store_testing.handDelete(storage, "DELETE FROM content WHERE content_id=?1", .{seed.arguments[i]}),
            .in_transit => {
                const target: []const u8 = &input.session;
                const source: []const u8 = &seed.sessions[plan_width - 1];
                try store_testing.attach(storage, source, target);
                var key: [48]u8 = undefined;
                var stop = try completeSessionStop(try std.fmt.bufPrint(&key, "in-transit-{d}", .{i}), source);
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            },
            else => {},
        };
    }

    fn remove(storage: *Store, input: T.Input) !void {
        try store_testing.handDelete(storage, "DELETE FROM action_operation WHERE action_id=?1", .{input.id});
    }

    fn check(seed: *PlanSnapshot, states: []const PlanState, state: PlanState, input: T.Input, answer: transition.Plan(T).Answer) !void {
        const verdict = std.meta.activeTag(answer.verdict);
        const repeated = states[0] == .same and input.id == seed.actions[1];
        switch (state) {
            .arguments_gone, .deleted_before, .deleted_between => try std.testing.expect(verdict == .gone),
            .declined, .bash_closed => try std.testing.expect(verdict == .declined or (verdict == .gone and repeated)),
            .same => try std.testing.expect(verdict == .committed or verdict == .gone),
            .ready, .in_transit => try std.testing.expect(verdict == .committed or (verdict == .gone and repeated)),
        }
        if (answer.verdict == .committed) {
            const launch = answer.verdict.committed;
            try std.testing.expectEqual(input.id, launch.binding.action_id);
            try std.testing.expectEqual(if (input.id == seed.override_id) @as(u64, 12_345) else input.timeout_ms, launch.timeout_ms);
            const index = std.mem.indexOfScalar(u64, seed.actions[0..plan_width], input.id).?;
            try std.testing.expectEqual(seed.arguments[index], launch.content);
            var cwd: [protocol.max_workspace_bytes]u8 = undefined;
            try std.testing.expectEqualStrings(try canonicalCwd(std.testing.io, &cwd), input.workspace.slice());
        } else try std.testing.expect(answer.effect == null);
    }
};

fn PlanTrial(comptime T: type, comptime Fixture: type) type {
    return struct {
        const Self = @This();
        const Answer = transition.Plan(T).Answer;
        storage: *Store,
        ready: []T.Input,
        states: []PlanState,
        attempts: usize = 0,

        fn afterRead(context: *anyopaque, inputs: []const T.Input) !void {
            const trial: *Self = @ptrCast(@alignCast(context));
            const storage = trial.storage;
            trial.attempts += 1;
            for (inputs) |input| {
                for (trial.ready, trial.states) |candidate, *state| {
                    if (!std.mem.eql(u8, &candidate.session, &input.session)) continue;
                    if (state.* == .deleted_between and storage.testingLane().admissionHeads().find(&input.session) != null) {
                        try Fixture.remove(storage, input);
                        state.* = .deleted_before;
                    }
                    break;
                }
            }
        }

        fn apply(trial: *Self, answers: []Answer, comptime execute: anytype) !transition.Selection {
            const storage = trial.storage;
            const before = storage.testing_report_uses;
            const attempts = trial.attempts;
            const selected = try execute(storage.testingLane(), T, trial.ready, answers, .{
                .testing = .{ .context = trial, .afterRead = afterRead },
            });
            try std.testing.expectEqual(trial.attempts - attempts, storage.testing_report_uses -% before);
            return selected;
        }

        fn compare(seed: *PlanSnapshot, serial: *Store, grouped: *Store, states: []const PlanState, comptime execute: anytype) !void {
            var inputs: [plan_width]T.Input = undefined;
            try Fixture.prepare(seed, states, inputs[0..states.len]);
            var pending: [plan_width]PlanState = undefined;
            @memcpy(pending[0..states.len], states);
            var serial_states = pending;
            var many: Self = .{ .storage = grouped, .ready = inputs[0..states.len], .states = pending[0..states.len] };
            for (states, many.ready) |state, input| if (state == .deleted_before) {
                try Fixture.remove(serial, input);
                try Fixture.remove(grouped, input);
            };
            if (@hasDecl(Fixture, "arrange")) {
                try Fixture.arrange(seed, serial, states, many.ready);
                try Fixture.arrange(seed, grouped, states, many.ready);
            }
            while (many.ready.len != 0) {
                var answers: [plan_width]Answer = undefined;
                const selected = try many.apply(&answers, execute);
                try std.testing.expect(selected.len > 0 and selected.len <= transition.cohort_max);
                try std.testing.expectEqual(0, selected.indices[0]);
                for (selected.slice()) |i| {
                    for (many.ready[0..i]) |earlier| try std.testing.expect(!std.mem.eql(u8, &earlier.session, &many.ready[i].session));
                    if (@hasDecl(Fixture, "check")) try Fixture.check(seed, states, many.states[i], many.ready[i], answers[i]);
                    var one: Self = .{ .storage = serial, .ready = many.ready[i..][0..1], .states = serial_states[i..][0..1] };
                    var expected: [1]Answer = undefined;
                    try std.testing.expectEqual(1, (try one.apply(&expected, transition.applyGroup)).len);
                    try std.testing.expectEqualDeep(expected[0], answers[i]);
                    if (many.states[i] == .deleted_before) try std.testing.expect(answers[i].verdict == .gone and answers[i].effect == null);
                }
                var left: usize = 0;
                for (many.ready, many.states, 0..) |input, state, i| {
                    if (std.mem.indexOfScalar(usize, selected.slice(), i) != null) continue;
                    inputs[left] = input;
                    pending[left] = state;
                    serial_states[left] = serial_states[i];
                    left += 1;
                }
                many.ready = inputs[0..left];
                many.states = pending[0..left];
            }
            if (std.mem.allEqual(PlanState, states, .ready)) {
                const groups = std.math.divCeil(usize, states.len, transition.cohort_max) catch unreachable;
                try std.testing.expectEqual(@max(groups, @as(usize, if (seed.paired) 2 else 1)), many.attempts);
            }
            try std.testing.expect(!serial.isFenced() and !grouped.isFenced());
            if (!try store_testing.samePlanState(serial, grouped)) return error.PlanDiffersFromSerial;
        }
    };
}

const PlanSnapshot = struct {
    storage: Store,
    tmp: std.testing.TmpDir,
    sessions: [plan_width]change_ring.Id,
    actions: [plan_width]u64 = undefined,
    arguments: [plan_width]u64 = undefined,
    workspaces: []action_domain.AdmitNextBash.ReadBuffer = &.{},
    paired: bool = false,
    override_id: ?u64 = null,

    fn open(seed: *PlanSnapshot, case: *store_testing.Case, width: usize) !void {
        try seed.configure(case, width, false);
    }

    fn configure(seed: *PlanSnapshot, case: *store_testing.Case, width: usize, bash: bool) !void {
        seed.workspaces = if (bash) try std.testing.allocator.alloc(action_domain.AdmitNextBash.ReadBuffer, width) else &.{};
        errdefer std.testing.allocator.free(seed.workspaces);
        seed.tmp = std.testing.tmpDir(.{});
        errdefer seed.tmp.cleanup();
        try store_testing.testingStore(case, &seed.storage, &seed.tmp, std.testing.io);
        errdefer seed.storage.close() catch unreachable;
        for (seed.sessions[0..width], 0..) |*session, i| {
            var name: [24]u8 = undefined;
            const label = try std.fmt.bufPrint(&name, "plan-{d}", .{i});
            const ref = if (bash) try shared_fixtures.configureTestSessionWithMode(&seed.storage, label, "bypass") else try configureTestSession(&seed.storage, label);
            session.* = ref.slice()[0..session.len].*;
            if (bash) {
                var args: [128]u8 = undefined;
                seed.actions[i] = try shared_fixtures.proposeBash(&seed.storage, &seed.tmp, ref.slice(), try std.fmt.bufPrint(&args, "{{\"description\":\"Plan {d}\",\"cmd\":\"true\"}}", .{i}));
                seed.arguments[i] = try seed.argumentsOf(seed.actions[i]);
            }
        }
    }

    fn addPair(seed: *PlanSnapshot) !void {
        const ref = try shared_fixtures.configureTestSessionWithMode(&seed.storage, "two-bash", "bypass");
        try submitTestMessage(&seed.storage, &seed.tmp, "pair", "pair-key", ref.slice(), "Run both.");
        const binding = (try seed.storage.admitNextModelAttempt(.{})).?.permit.binding;
        try shared_fixtures.settleTwoActionsForTesting(&seed.storage, &seed.tmp, binding, "pair-calls");
        for ([_]usize{ 0, 2 }, 0..) |i, offset| {
            seed.sessions[i] = ref.slice()[0..change_ring.id_bytes].*;
            seed.actions[i] = try store_testing.queryU64(&seed.storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1 ORDER BY action_id LIMIT 1 OFFSET ?2", .{ binding.operation_id, @as(u64, offset) });
            seed.arguments[i] = try seed.argumentsOf(seed.actions[i]);
        }
        seed.paired = true;
        seed.override_id = seed.actions[0];
        try store_testing.exec(&seed.storage, "UPDATE action_operation SET bash_timeout_override_ms=12345 WHERE action_id=?1", .{seed.actions[0]});
    }

    fn argumentsOf(seed: *PlanSnapshot, id: u64) !u64 {
        return store_testing.queryU64(&seed.storage, "SELECT item.arguments_content_id FROM action_operation a JOIN model_output_item item ON item.operation_id=a.parent_operation_id AND item.call_ordinal=a.call_ordinal WHERE a.action_id=?1", .{id});
    }

    fn close(seed: *PlanSnapshot) void {
        std.testing.allocator.free(seed.workspaces);
        seed.storage.close() catch unreachable;
        seed.tmp.cleanup();
    }

    fn compare(seed: *PlanSnapshot, comptime transitions: anytype, case: *store_testing.Case, states: []const PlanState) !void {
        inline for (transitions) |spec| {
            const T = spec[0];
            const Fixture = spec[1];
            var serial_tmp = std.testing.tmpDir(.{});
            defer serial_tmp.cleanup();
            var serial: Store = undefined;
            try store_testing.StoreFork.openCurrent(case, &seed.storage, &seed.tmp, &serial, &serial_tmp);
            defer serial.close() catch unreachable;
            var grouped_tmp = std.testing.tmpDir(.{});
            defer grouped_tmp.cleanup();
            var grouped: Store = undefined;
            try store_testing.StoreFork.openCurrent(case, &seed.storage, &seed.tmp, &grouped, &grouped_tmp);
            defer grouped.close() catch unreachable;

            try PlanTrial(T, Fixture).compare(seed, &serial, &grouped, states, spec[2]);
        }
    }
};

const testing_plans = .{.{ TestingCohortDating, DatingFixture, transition.applyGroup }};

fn omitFirstDate(lane: *store_core.Lane, comptime T: type, ready: []const T.Input, answers: []transition.Plan(T).Answer, options: transition.Plan(T).Options) !transition.Selection {
    var inputs: [plan_width]T.Input = undefined;
    @memcpy(inputs[0..ready.len], ready);
    inputs[0].date = false;
    return transition.applyGroup(lane, T, inputs[0..ready.len], answers, options);
}

fn planOracle(case: *store_testing.Case) !void {
    var seed: PlanSnapshot = undefined;
    try seed.open(case, plan_width);
    defer seed.close();
    const mutant = .{.{ TestingCohortDating, DatingFixture, omitFirstDate }};
    try std.testing.expectError(error.PlanDiffersFromSerial, seed.compare(mutant, case, &.{ .ready, .ready }));
    const domain = [_]PlanState{ .ready, .declined, .deleted_before, .deleted_between, .same };
    for (domain) |a| for (domain) |b| {
        try seed.compare(testing_plans, case, &.{ a, b });
        for (domain) |c| try seed.compare(testing_plans, case, &.{ a, b, c });
    };
    const ready: [plan_width]PlanState = @splat(.ready);
    for ([_]usize{ 1, 2, 16, 17 }) |width| try seed.compare(testing_plans, case, ready[0..width]);
}

const BashCases = union(enum) { pairs, triples: PlanState, boundaries };

fn bashPlanOracle(cases: BashCases, case: *store_testing.Case) !void {
    var seed: PlanSnapshot = undefined;
    try seed.configure(case, plan_width, true);
    defer seed.close();
    const plans = .{.{ action_domain.AdmitNextBash, BashFixture, transition.applyGroup }};
    const domain = comptime std.enums.values(PlanState);
    switch (cases) {
        .pairs => for (domain) |a| {
            for (domain) |b| try seed.compare(plans, case, &.{ a, b });
        },
        .triples => |a| for (domain) |b| {
            for (domain) |c| try seed.compare(plans, case, &.{ a, b, c });
        },
        .boundaries => {
            const ready: [plan_width]PlanState = @splat(.ready);
            for ([_]usize{ 1, 2, 16, 17 }) |width| try seed.compare(plans, case, ready[0..width]);
            try seed.addPair();
            try seed.compare(plans, case, ready[0..3]);
        },
    }
}

fn expectLatestAdmissionSeek(plan: []const u8) !void {
    var previous: []const u8 = "";
    var lines = std.mem.splitScalar(u8, plan, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Covering index lookup on m using admission_session_id (session_ref=") != null) {
            try std.testing.expect(std.mem.indexOf(u8, line, "(reverse)") != null);
            try std.testing.expect(std.mem.indexOf(u8, previous, "-> Limit: 1 row(s)") != null);
            return;
        }
        previous = line;
    }
    return error.TestUnexpectedResult;
}

test "MySQL queued Bash plans keep readiness probes separate and seek the latest admission and stop keys" {
    if (!try mt.available()) return error.SkipZigTest;
    var case: store_testing.Case = .{ .engine = .mysql };
    var seed: PlanSnapshot = undefined;
    try seed.configure(&case, 2, true);
    defer seed.close();
    var buffer: [32768]u8 = undefined;
    {
        const Read = action_domain.AdmitNextBash.Read;
        var keys: Read.Args.Buffer = .{};
        for (seed.actions[0..2], seed.sessions[0..2]) |id, session| keys.add(.{ .id = id, .session = session });
        const plan = try mt.planStatement(&seed.storage, Read, .{keys.args().rows}, &buffer);
        errdefer std.debug.print("Bash plan:\n{s}", .{plan});
        for ([_][]const u8{ "semijoin", "antijoin", "scan on action ", "scan on s ", "Sort:" }) |bad|
            try std.testing.expect(std.mem.indexOf(u8, plan, bad) == null);
        try expectLatestAdmissionSeek(plan);
    }
    const Stops = action_domain.SupersedingStops;
    var attempts: Stops.Args.Buffer = .{};
    attempts.add(.{ .id = 0, .action_id = seed.actions[0], .parent_operation_id = 1, .session = seed.sessions[0] });
    const stops = try mt.planStatement(&seed.storage, Stops, .{attempts.args().rows}, &buffer);
    errdefer std.debug.print("Bash stop plan:\n{s}", .{stops});
    for ([_][]const u8{ "Index range scan on cutoff", "command_stop_turn" }) |probe|
        try std.testing.expect(std.mem.indexOf(u8, stops, probe) != null);
}

test "Bash cohort oracle compares ordered pairs with serial admission" {
    try store_testing.forEachEngineWith(.{BashCases.pairs}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a ready call" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .ready }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a declined call" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .declined }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a deletion before the read" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .deleted_before }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a deletion between read and write" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .deleted_between }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a repeated key" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .same }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with Bash closed" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .bash_closed }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with missing arguments" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .arguments_gone }}, bashPlanOracle);
}

test "Bash cohort oracle compares triples starting with a stop in transit" {
    try store_testing.forEachEngineWith(.{BashCases{ .triples = .in_transit }}, bashPlanOracle);
}

test "Bash cohort oracle compares boundary widths and two calls in one Session" {
    try store_testing.forEachEngineWith(.{BashCases.boundaries}, bashPlanOracle);
}

fn planTrips(case: *store_testing.Case) !void {
    if (case.rerun) return;
    const T = TestingCohortDating;
    var seed: PlanSnapshot = undefined;
    try seed.open(case, transition.cohort_max);
    defer seed.close();
    const storage = &seed.storage;
    const before = RoundMeter.QueryShape.snapshot(storage);
    _ = try transition.apply(storage.testingLane(), TestingDating, .{ .session = &seed.sessions[0], .revision = 1, .finish = .commit }, .{});
    const scalar = RoundMeter.QueryShape.snapshot(storage).since(before);
    var inputs: [transition.cohort_max]T.Input = undefined;
    for (&inputs, seed.sessions[0..inputs.len]) |*input, session| input.* = .{ .session = session };
    var answers: [inputs.len]transition.Plan(T).Answer = undefined;
    for ([_]usize{ 1, 16 }) |width| {
        const generation = storage.commitGeneration();
        const start = RoundMeter.QueryShape.snapshot(storage);
        try std.testing.expectEqual(width, (try transition.applyGroup(storage.testingLane(), T, inputs[0..width], &answers, .{})).len);
        const group = RoundMeter.QueryShape.snapshot(storage).since(start);
        for (answers[0..width]) |answer| try std.testing.expect(answer.verdict == .committed);
        try std.testing.expectEqual(generation + 1, storage.commitGeneration());
        try std.testing.expectEqual(3, group.expected());
        try std.testing.expect(group.expected() <= scalar.expected());
        if (case.engine == .mysql) {
            try std.testing.expectEqual(3, group.queries);
            try std.testing.expect(group.queries <= scalar.queries);
        }
    }
}

fn planDeferred(case: *store_testing.Case) !void {
    const T = TestingCohortDating;
    var seed: PlanSnapshot = undefined;
    try seed.open(case, 2);
    defer seed.close();
    const a: T.Input = .{ .session = seed.sessions[0] };
    const b: T.Input = .{ .session = seed.sessions[1] };
    const inputs = [_]T.Input{ a, a, b };
    var answers: [3]transition.Plan(T).Answer = @splat(.{ .verdict = .gone });
    const selected = try transition.applyGroup(seed.storage.testingLane(), T, &inputs, &answers, .{});
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, selected.slice());
    try std.testing.expectEqual(a.session, answers[0].effect.?.session);
    try std.testing.expect(answers[1].verdict == .gone and answers[1].effect == null);
    try std.testing.expectEqual(b.session, answers[2].effect.?.session);
    try std.testing.expectEqual(answers[0].effect.?.content_id + 1, answers[2].effect.?.content_id);
}

const PlanFailure = struct {
    storage: *Store,
    kind: enum { count, statement },
    faults: usize,
    widths: [2]usize = @splat(0),
    attempts: usize = 0,

    fn apply(lane: *store_core.Lane, fault: *PlanFailure, inputs: []const TestingCohortDating.Input, answers: []transition.Plan(TestingCohortDating).Answer) !transition.Selection {
        return transition.applyGroup(lane, TestingCohortDating, inputs, answers, .{ .testing = .{ .context = fault, .afterRead = afterRead } });
    }

    fn afterRead(context: *anyopaque, inputs: []const TestingCohortDating.Input) !void {
        const fault: *PlanFailure = @ptrCast(@alignCast(context));
        const storage = fault.storage;
        if (fault.attempts == fault.widths.len) return error.TooManyGroupRetries;
        fault.widths[fault.attempts] = inputs.len;
        fault.attempts += 1;
        if (fault.attempts > fault.faults) return;
        const session: []const u8 = &inputs[0].session;
        switch (fault.kind) {
            .count => try store_testing.exec(storage, "UPDATE session_state SET next_position=next_position+1 WHERE session_ref=?1", .{session}),
            .statement => {
                const id = storage.identities().next.get(.content_id);
                const digest = protocol.contentDigest(std.mem.asBytes(&id));
                try store_testing.exec(storage, "INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,0,zeroblob(0),0)", .{ id, store_testing.Blob{ .bytes = &digest } });
            },
        }
    }
};

fn planRetries(case: *store_testing.Case) !void {
    const T = TestingCohortDating;
    for (std.enums.values(@FieldType(PlanFailure, "kind"))) |kind| for ([_]usize{ 1, 2 }) |faults| {
        var seed: PlanSnapshot = undefined;
        try seed.open(case, 3);
        defer seed.close();
        const storage = &seed.storage;
        var inputs: [3]T.Input = undefined;
        for (&inputs, seed.sessions[0..3]) |*input, session| input.* = .{ .session = session };
        const before = storage.identities().next.get(.content_id);
        const contents = try store_testing.queryU64(storage, "SELECT count(*) FROM content", .{});
        const inserted = if (kind == .statement) faults else 0;
        var answers: [3]transition.Plan(T).Answer = undefined;
        var fault: PlanFailure = .{ .storage = storage, .kind = kind, .faults = faults };
        const before_scratch = storage.testing_report_uses;
        const selected = try PlanFailure.apply(storage.testingLane(), &fault, &inputs, &answers);
        try std.testing.expectEqual(fault.attempts, storage.testing_report_uses -% before_scratch);
        try std.testing.expectEqualSlices(usize, &.{ 3, 1 }, fault.widths[0..fault.attempts]);
        try std.testing.expectEqualSlices(usize, &.{0}, selected.slice());
        const failed = @intFromBool(faults == 2);
        if (failed == 1) {
            const expected = if (kind == .count) error.SetCountMiss else error.StatementFailed;
            try std.testing.expectEqual(expected, answers[0].verdict.failed);
            try std.testing.expect(answers[0].effect == null);
        }
        try std.testing.expectEqual(2, (try transition.applyGroup(storage.testingLane(), T, inputs[1..], answers[1..], .{})).len);
        for (answers[failed..], 0..) |answer, i| try std.testing.expectEqual(before + inserted + i, answer.effect.?.content_id);
        try std.testing.expectEqual(contents + inserted + inputs.len - failed, try store_testing.queryU64(storage, "SELECT count(*) FROM content", .{}));
        try std.testing.expect(!storage.isFenced() and !storage.redoPending());
    };
}

fn planHeldRollback(case: *store_testing.Case) !void {
    if (case.engine != .mysql) return;
    const T = TestingCohortDating;
    var seed: PlanSnapshot = undefined;
    try seed.open(case, 2);
    defer seed.close();
    const storage = &seed.storage;
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = root[0..try seed.tmp.dir.realPath(std.testing.io, &root)];
    const inputs = [_]T.Input{ .{ .session = seed.sessions[0] }, .{ .session = seed.sessions[1] } };
    var answers: [2]transition.Plan(T).Answer = @splat(.{ .verdict = .gone });
    var fault: PlanFailure = .{ .storage = storage, .kind = .count, .faults = 1 };
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    try configureInPass(storage, workspace, 0);
    const set = try storage.durableTicket();
    try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketSetState(&set));
    try std.testing.expectError(error.CanonicalRollbackFailed, storage.queue().write(PlanFailure.apply, storage.testingLane(), .{ &fault, &inputs, &answers }));
    try std.testing.expectEqualSlices(usize, &.{2}, fault.widths[0..fault.attempts]);
    for (answers) |answer| try std.testing.expect(answer.verdict == .gone and answer.effect == null);
    try std.testing.expect(storage.redoPending() and !storage.isFenced());
    try std.testing.expect(storage.testingLane().redoPending());
    try std.testing.expectEqual(store_core.TicketState.redone, storage.ticketSetState(&set));
    try storage.finishRedo();
    try std.testing.expect(!storage.testingLane().redoPending());
    try std.testing.expect(!try storage.commandExists("pass-0"));
    try configureInPass(storage, workspace, 0);
    for (0..inputs.len) |i| {
        var replay: PlanFailure = .{ .storage = storage, .kind = .count, .faults = 0 };
        const selected = try storage.queue().write(PlanFailure.apply, storage.testingLane(), .{ &replay, inputs[i..], answers[i..] });
        try std.testing.expectEqualSlices(usize, if (case.rerun) &.{ 1, 1 } else &.{1}, replay.widths[0..replay.attempts]);
        try std.testing.expectEqual(1, selected.len);
        try std.testing.expect(answers[i].verdict == .committed);
    }
    try storage.closePass(.idle);
    try std.testing.expect(try storage.commandExists("pass-0"));
    for (inputs, answers) |input, answer| {
        const session: []const u8 = &input.session;
        const next = try store_testing.queryU64(storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session});
        try std.testing.expectEqual(answer.verdict.committed + T.positions, next);
    }
    try std.testing.expectEqual(2, (try transition.applyGroup(storage.testingLane(), T, &inputs, &answers, .{})).len);
}

fn planHeldWritesCarryTheSurvey(case: *store_testing.Case) !void {
    if (case.engine != .mysql or case.rerun) return;
    const T = TestingCohortDating;
    var seed: PlanSnapshot = undefined;
    try seed.open(case, 2);
    defer seed.close();
    const storage = &seed.storage;
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = root[0..try seed.tmp.dir.realPath(std.testing.io, &root)];
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    const capacity: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
    const inputs = [_]T.Input{ .{ .session = seed.sessions[0] }, .{ .session = seed.sessions[1] } };
    var answers: [2]transition.Plan(T).Answer = @splat(.{ .verdict = .gone });
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    try configureInPass(storage, workspace, 0);
    _ = try storage.dispatchWork(false, capacity);
    const before = queries.*;
    var plain: PlanFailure = .{ .storage = storage, .kind = .count, .faults = 0 };
    try std.testing.expectEqual(2, (try storage.queue().write(PlanFailure.apply, storage.testingLane(), .{ &plain, &inputs, &answers })).len);
    try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
    const sent = queries.* - before;
    const kept = try storage.dispatchWork(false, capacity);
    try std.testing.expectEqual(before + sent, queries.*);
    storage.testingLane().survey.kept = .none;
    try std.testing.expectEqual(try storage.dispatchWork(false, capacity), kept);
    try storage.closeGroup();
    try std.testing.expect(!storage.isFenced());
}

fn outsideReadRidesTheSettleCommit(case: *store_testing.Case) !void {
    if (case.engine != .mysql or case.rerun) return;
    for ([_]@FieldType(Mysql.State, "testing_drop"){ .none, .before_commit, .after_commit }) |drop| {
        for ([_]bool{ false, true }) |surveyed| try settleCommitCarriesTheRead(case, drop, surveyed);
    }
}

fn settleCommitCarriesTheRead(case: *store_testing.Case, drop: @FieldType(Mysql.State, "testing_drop"), surveyed: bool) !void {
    var seed: PlanSnapshot = undefined;
    try seed.open(case, 1);
    defer seed.close();
    const storage = &seed.storage;
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = root[0..try seed.tmp.dir.realPath(std.testing.io, &root)];
    const state = engineOf(storage.testingLane()).mysql.state;
    const queries = &state.connection.queries;
    const session: []const u8 = &seed.sessions[0];
    var found: Bounded(protocol.max_workspace_bytes) = .{ .len = 0 };
    const deferral = storage.queue().deferOnThisThread();
    if (surveyed) _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    try configureInPass(storage, workspace, 0);
    deferral.end();
    try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
    state.testing_drop = drop;
    const before = queries.*;
    transition.Delay.watch(store_core.GroupCommit);
    const answered = storage.messagePreflight("pass-0", session, &found);
    const polls = transition.Delay.stop();
    state.testing_drop = .none;
    switch (drop) {
        .none => {
            try std.testing.expect(polls >= 3);
            try std.testing.expectEqual(Store.MessagePreflight.replay, try answered);
            try std.testing.expectEqual(before + 1, queries.*);
            try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        },
        .before_commit => if (answered) |answer| try std.testing.expect(answer != .replay) else |_| {},
        else => if (answered) |answer| try std.testing.expectEqual(Store.MessagePreflight.replay, answer) else |_| {},
    }
    if (storage.isFenced()) return;
    const serial = try storage.messagePreflight("pass-0", session, &found);
    if (answered) |answer| try std.testing.expectEqual(serial, answer) else |_| {}
    try std.testing.expectEqual(Store.MessagePreflight.fresh, try storage.messagePreflight("fresh-key", session, &found));
    try std.testing.expect(found.len != 0);
    try std.testing.expectEqual(drop == .before_commit, storage.redoPending());
    if (drop == .before_commit) {
        try std.testing.expect(serial != .replay);
        try storage.finishRedo();
        try configureInPass(storage, workspace, 0);
        try std.testing.expectEqual(Store.MessagePreflight.replay, try storage.messagePreflight("pass-0", session, &found));
    }
}

const TestingDatingState = struct {
    next_position: u64,
    contents: u64,
    content_id: u64,
    updated_at: u64,

    fn of(storage: *Store) !TestingDatingState {
        return .{
            .next_position = try store_testing.queryU64(storage, "SELECT next_position FROM session_state", .{}),
            .contents = try store_testing.queryU64(storage, "SELECT count(*) FROM content", .{}),
            .content_id = storage.identities().next.get(.content_id),
            .updated_at = try store_testing.queryU64(storage, "SELECT updated_at FROM session", .{}),
        };
    }
};

fn TestingPassWidth(comptime width: transition.Pass) type {
    return struct {
        const Self = @This();
        pub const rounds = transition.rounds(.{ .write = .{.paged} });
        pub const round_budget = 1;
        pub const commit: transition.Commit = .transaction;
        pub const pass = width;
        pub const begin: ?rounds.At = .write;
        pub const Input = struct {};
        pub const Result = void;
        pub const Ordinary = error{};
        pub const Declined = error{};
        pub const Guards = Declined;
        const text = "abcdefghijklmnopqrst";

        input: Input,
        offset: usize = 0,

        pub fn step(t: *Self, r: *transition.Round(Self), _: ?rounds.At) !transition.Next(Self) {
            if (t.offset == text.len) return .{ .done = {} };
            const capacity = @import("pass_plan.zig").capacity(if (width == .wide) .settlement else .write);
            const end = @min(t.offset + capacity, text.len);
            for (t.offset..end) |index| {
                var value: content_domain.Import = .ofBytes(text[index..][0..1], false);
                _ = try content_domain.ContentCopy.saveSequential(r, &value, text[index..][0..1]) orelse unreachable;
            }
            t.offset = end;
            return .{ .round = .write };
        }

        pub fn committed(_: *const Self) Result {}
    };
}

fn TestingTransactionOpen(comptime path: enum { outside, inside, failed }) type {
    return struct {
        const Self = @This();
        pub const rounds = transition.rounds(.{ .head = .{.always} });
        pub const round_budget = 2;
        pub const commit: transition.Commit = .transaction;
        pub const begin: ?rounds.At = if (path == .outside) null else .head;
        pub const Input = struct { session: []const u8, taken: u64 };
        pub const Result = [3]bool;
        pub const Ordinary = error{};
        pub const Declined = error{};
        pub const Guards = Declined;

        input: Input,
        loaded: TestingRound.head.Result = undefined,
        open: [3]bool = @splat(false),

        pub fn step(t: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            if (ran != null) {
                t.open[2] = r.transactionOpen();
                return .{ .done = t.open };
            }
            t.open[0] = r.transactionOpen();
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            if (path == .failed) {
                for (0..13) |_| r.write(TestingRound.insert_content, .{ .content_id = t.input.taken, .digest = @splat(0), .length = 0 });
                t.open[1] = r.transactionOpen();
                return .{ .done = t.open };
            }
            t.open[1] = r.transactionOpen();
            return .{ .round = .head };
        }

        pub fn committed(t: *const Self) Result {
            return t.open;
        }
    };
}

const TestingSessionPages = struct {
    pub const rounds = transition.rounds(.{
        .first = .{ .always, error.TestingRead },
        .next = .{ .paged, error.TestingRead },
    });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Input = struct {};
    pub const Result = u64;
    pub const Ordinary = error{};
    const after_ref = rsql.Read(.{
        .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ " FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref>?1 ORDER BY session.session_ref",
        .Args = struct { after: []const u8 },
        .Row = struct { head: rsql.SessionHead },
        .cardinality = .each,
    });

    input: Input,
    counted: u64 = 0,
    page_rows: u64 = 0,
    after: change_ring.Id = @splat(0),
    after_len: usize = 0,
    last: change_ring.Id = undefined,

    pub fn step(t: *TestingSessionPages, r: *transition.Round(TestingSessionPages), ran: ?rounds.At) !transition.Next(TestingSessionPages) {
        if (ran != null) {
            if (t.page_rows == 0) return .{ .done = t.counted };
            t.after = t.last;
            t.after_len = t.after.len;
        }
        t.page_rows = 0;
        r.readEachFrom(after_ref, &.{ .after = t.after[0..t.after_len] }, 1, t);
        return .{ .round = if (ran == null) .first else .next };
    }

    pub fn visit(t: *TestingSessionPages, row: *const after_ref.Row) bool {
        t.counted += 1;
        t.page_rows += 1;
        t.last = row.head.ref;
        return true;
    }
};

const TestingNamedRound = struct {
    pub const rounds = transition.rounds(.{
        .reads = .{ .always, error.TestingRead, .{.{ TestingRound.head, error.TestingHeadRead }} },
    });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { session: []const u8 };
    pub const Result = void;
    pub const Ordinary = error{ TestingRead, TestingHeadRead };
    const contents = rsql.Read(.{
        .sql = "SELECT count(*) AS count FROM content",
        .Args = struct {},
        .Row = struct { count: u64 },
        .cardinality = .one,
    });

    input: Input,
    head: TestingRound.head.Result = undefined,
    count: contents.Row = undefined,

    pub fn step(t: *TestingNamedRound, r: *transition.Round(TestingNamedRound), ran: ?rounds.At) !transition.Next(TestingNamedRound) {
        if (ran != null) return .{ .done = {} };
        r.read(contents, .{}, &t.count);
        r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.head);
        return .{ .round = .reads };
    }
};

const TestingKeyed = struct {
    pub const rounds = transition.rounds(.{ .keys = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { keys: []const u8 };
    pub const Result = rsql.Rows(listed.Row, 4);
    pub const Ordinary = error{};
    const listed = rsql.Read(.{
        .sql = "SELECT k.id,s.revision FROM @keys(?1) k JOIN session s ON s.session_ref=k.session ORDER BY k.id",
        .Args = struct { keys: []const u8 },
        .Row = struct { id: u64, revision: u64 },
        .cardinality = .{ .at_most = 4 },
    });

    input: Input,
    rows: Result = .{},

    pub fn step(t: *TestingKeyed, r: *transition.Round(TestingKeyed), ran: ?rounds.At) !transition.Next(TestingKeyed) {
        if (ran != null) return .{ .done = t.rows };
        r.read(listed, .{ .keys = t.input.keys }, &t.rows);
        return .{ .round = .keys };
    }
};

const TestingFollow = struct {
    pub const rounds = transition.rounds(.{ .head = .{ .always, error.TestingRead } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { session: []const u8, follow: bool };
    pub const Result = ?u64;
    pub const Ordinary = error{};
    pub const Guards = error{TestingGuard};
    pub const Declined = error{};
    const created = rsql.Read(.{
        .sql = "SELECT updated_at FROM session WHERE session_ref=?1",
        .Args = struct { session_ref: []const u8 },
        .Row = struct { updated_at: ?u64 },
        .cardinality = .one,
    });

    input: Input,
    loaded: TestingRound.head.Result = undefined,
    after: After = .{},

    const After = struct {
        session: []const u8 = &.{},
        row: created.Row = undefined,
        seen: ?u64 = null,

        pub fn queue(after: *After, reads: anytype) void {
            reads.read(created, .{ .session_ref = after.session }, &after.row);
        }

        pub fn followed(after: *After) void {
            after.seen = after.row.updated_at;
        }
    };

    pub fn step(t: *TestingFollow, r: *transition.Round(TestingFollow), ran: ?rounds.At) !transition.Next(TestingFollow) {
        if (ran == null) {
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            return .{ .round = .head };
        }
        r.write(TestingRound.date_session, .{ .session = t.loaded.head, .revision = 1 });
        t.after.session = t.input.session;
        return .commit;
    }

    pub fn follow(t: *TestingFollow) ?*After {
        return if (t.input.follow) &t.after else null;
    }

    pub fn committed(t: *const TestingFollow) Result {
        return t.after.seen;
    }

    fn held(lane: *store_core.Lane, session: []const u8, follows: bool) !Result {
        return transition.apply(lane, TestingFollow, .{ .session = session, .follow = follows }, .{});
    }
};

const TestingFailing = struct {
    pub const rounds = transition.rounds(.{ .head = .{ .always, error.TestingRead } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { session: []const u8, revision: u64, fail_step: bool, failed: *bool };
    pub const Result = void;
    pub const Ordinary = error{ TestingGuard, TestingStep };
    pub const Guards = error{TestingGuard};
    pub const Declined = error{};

    input: Input,
    loaded: TestingRound.head.Result = undefined,

    pub fn step(t: *TestingFailing, r: *transition.Round(TestingFailing), ran: ?rounds.At) !transition.Next(TestingFailing) {
        if (ran == null) {
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            return .{ .round = .head };
        }
        r.write(TestingRound.date_session, .{ .session = t.loaded.head, .revision = t.input.revision });
        if (t.input.fail_step) return error.TestingStep;
        return .commit;
    }

    pub fn committed(_: *const TestingFailing) Result {}

    pub fn failed(t: *TestingFailing) void {
        t.input.failed.* = true;
    }
};

const TestingBegin = struct {
    pub const rounds = transition.rounds(.{ .outside = .{.always}, .inside = .{.always} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .inside;
    pub const Input = struct { lane: *store_core.Lane, session: []const u8, revision: u64 };
    pub const Result = [2]bool;
    pub const Ordinary = error{TestingGuard};
    pub const Guards = error{TestingGuard};
    pub const Declined = error{};

    input: Input,
    loaded: TestingRound.head.Result = undefined,
    open: [2]bool = .{ true, false },

    pub fn step(t: *TestingBegin, r: *transition.Round(TestingBegin), ran: ?rounds.At) !transition.Next(TestingBegin) {
        const at = ran orelse {
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            return .{ .round = .outside };
        };
        t.open[@backingInt(at)] = engineOf(t.input.lane).inTransaction();
        if (at == .outside) {
            r.read(TestingRound.head, .{ .session_ref = t.input.session }, &t.loaded);
            return .{ .round = .inside };
        }
        r.write(TestingRound.date_session, .{ .session = t.loaded.head, .revision = t.input.revision });
        return .commit;
    }

    pub fn committed(t: *const TestingBegin) Result {
        return t.open;
    }
};

const counted_dating = rsql.Write(.{
    .sql = "UPDATE session SET compaction_trigger=?2 WHERE session_ref=@session(?1) AND revision=?3",
    .Args = struct { session: rsql.SessionHead, at: u64, revision: u64 },
    .expect = .{ .counted = .{ .otherwise = error.TestingGuard } },
});

fn countedDatingForTesting(storage: *Store, session: []const u8, at: u64, revision: u64, rows: u64) !void {
    const Counted = struct {
        pub const Guards = error{TestingGuard};
        session: []const u8,
        at: u64,
        revision: u64,
        rows: u64,
        loaded: TestingRound.head.Result = undefined,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran == 0) {
                r.read(TestingRound.head, .{ .session_ref = b.session }, &b.loaded);
                return .round;
            }
            r.writeCount(counted_dating, .{ .session = b.loaded.head, .at = b.at, .revision = b.revision }, b.rows);
            return .commit;
        }
    };
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var counted: Counted = .{ .session = session, .at = at, .revision = revision, .rows = rows };
    return entry.finishTransaction(error{TestingGuard}, .{}, TestingScript(Counted).run(&entry, &counted));
}

fn roundBudget(engine: store_testing.Engine, point: EntryPoint) u32 {
    return switch (point) {
        .catchUpCorpus, .searchSessions => if (engine == .sqlite) round_budgets.get(point) else 0,
        .admitRetries => if (engine == .sqlite) round_budgets.get(point) else 0,
        else => round_budgets.get(point),
    };
}

fn contentRoundBudget(engine: store_testing.Engine, point: EntryPoint) u16 {
    return switch (point) {
        .catchUpCorpus, .searchSessions => @intFromBool(engine == .sqlite),
        .startAgent => 2,
        .readOwnedContent, .readHostToolSetText, .searchActivity, .findTools, .readSkills => 1,
        else => 0,
    };
}

fn sh103_a_transition_s_commit_lands_its_writes(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-commit");
    const before: TestingDatingState = try .of(&storage);
    const rounds = storage.testing_content_work.rounds;
    const result = try transition.apply(storage.testingLane(), TestingDating, .{ .session = session.slice(), .revision = 1, .finish = .commit }, .{});
    try std.testing.expectEqual(TestingDating.Result{ .committed = before.next_position }, result);
    if (!case.rerun) try std.testing.expectEqual(rounds + 2, storage.testing_content_work.rounds);
    const after: TestingDatingState = try .of(&storage);
    try std.testing.expectEqual(before.next_position + 2, after.next_position);
    try std.testing.expectEqual(before.content_id, try store_testing.queryU64(&storage, "SELECT content_id FROM content WHERE byte_length=5 AND digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest("dated") }}));
    try std.testing.expect(!storage.isFenced());
}

fn sh103_a_transition_that_ends_done_leaves_nothing(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-done");
    const before: TestingDatingState = try .of(&storage);
    const result = try transition.apply(storage.testingLane(), TestingDating, .{ .session = session.slice(), .revision = 1, .finish = .done }, .{});
    try std.testing.expectEqual(TestingDating.Result.done, result);
    try std.testing.expectEqual(before, try TestingDatingState.of(&storage));
    try std.testing.expect(!storage.isFenced());
}

fn sh103_a_transition_s_declined_guard_answers_declined(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-declined");
    const before: TestingDatingState = try .of(&storage);
    const result = try transition.apply(storage.testingLane(), TestingDating, .{ .session = session.slice(), .revision = 99, .finish = .commit }, .{});
    try std.testing.expectEqual(TestingDating.Result.declined, result);
    try std.testing.expectEqual(before, try TestingDatingState.of(&storage));
    try std.testing.expect(!storage.isFenced());
}

fn sh103_a_transition_s_failure_hook_runs_when(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-failing");
    const before: TestingDatingState = try .of(&storage);
    var failed = false;
    try std.testing.expectError(error.TestingGuard, transition.apply(storage.testingLane(), TestingFailing, .{ .session = session.slice(), .revision = 99, .fail_step = false, .failed = &failed }, .{}));
    try std.testing.expect(failed);
    failed = false;
    try std.testing.expectError(error.TestingStep, transition.apply(storage.testingLane(), TestingFailing, .{ .session = session.slice(), .revision = 1, .fail_step = true, .failed = &failed }, .{}));
    try std.testing.expect(failed);
    try std.testing.expectEqual(before, try TestingDatingState.of(&storage));
    failed = false;
    try transition.apply(storage.testingLane(), TestingFailing, .{ .session = session.slice(), .revision = 1, .fail_step = false, .failed = &failed }, .{});
    try std.testing.expect(!failed);
    try std.testing.expect(!storage.isFenced());
}

fn sh103_a_transition_s_guard_that_it_does(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-guard");
    const before: TestingDatingState = try .of(&storage);
    try std.testing.expectError(error.TestingGuard, transition.apply(storage.testingLane(), TestingBegin, .{ .lane = storage.testingLane(), .session = session.slice(), .revision = 99 }, .{}));
    try std.testing.expectEqual(before, try TestingDatingState.of(&storage));
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expect(!storage.isFenced());
}

fn sh5_store_mysql_live_joined_access_rolls_back_its_group() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const mysql = &engineOf(storage.testingLane()).mysql;
    defer if (mysql.inTransaction()) mysql.control(.rollback) catch unreachable;
    try mysql.control(.begin);
    _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = 9000001, .digest = protocol.contentDigest("group-first") });
    try mysql.control(.savepoint);
    _ = try mt.liveWrite(&storage, mt.live_noop, .{});
    try mysql.control(.release);
    try mysql.control(.savepoint);
    try mysql.control(.rollback_to);
    try std.testing.expect(mysql.inTransaction());
    try mysql.control(.savepoint);
    _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = 9000002, .digest = protocol.contentDigest("group-joined") });
    try std.testing.expectError(error.GroupRolledBack, mysql.control(.rollback_to));
    try std.testing.expect(!mysql.inTransaction());
    try std.testing.expect(mysql.rewinds());
    try std.testing.expect(mysql.rewind());
    try std.testing.expectEqual(@as(u64, 0), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id IN (9000001,9000002)", .{}));
    try mysql.control(.begin);
    _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = 9000003, .digest = protocol.contentDigest("after-group") });
    try mysql.control(.commit);
    try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000003", .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh5_store_sqlite_reused_savepoint_nests_its(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    defer if (engineOf(storage.testingLane()).inTransaction()) engineOf(storage.testingLane()).control(.rollback) catch unreachable;
    const insert = "INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,0,zeroblob(0),0)";
    const before = protocol.contentDigest("before-savepoint");
    const replaced = protocol.contentDigest("before-replaced-savepoint");
    const after = protocol.contentDigest("after-replaced-savepoint");
    try engineOf(storage.testingLane()).control(.begin);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000001), store_testing.Blob{ .bytes = &before } });
    try engineOf(storage.testingLane()).control(.savepoint);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000002), store_testing.Blob{ .bytes = &replaced } });
    try engineOf(storage.testingLane()).control(.savepoint);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000003), store_testing.Blob{ .bytes = &after } });
    try engineOf(storage.testingLane()).control(.rollback_to);
    try engineOf(storage.testingLane()).control(.release);
    try engineOf(storage.testingLane()).control(.commit);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id IN (9000001,9000002)", .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=9000003", .{}));
    try engineOf(storage.testingLane()).control(.begin);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000004), store_testing.Blob{ .bytes = &protocol.contentDigest("nesting-probe-first") } });
    try engineOf(storage.testingLane()).control(.savepoint);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000005), store_testing.Blob{ .bytes = &protocol.contentDigest("nesting-probe-second") } });
    try engineOf(storage.testingLane()).control(.savepoint);
    try store_testing.sqliteExec(storage.sqliteDatabase(), insert, .{ @as(u64, 9000006), store_testing.Blob{ .bytes = &protocol.contentDigest("nesting-probe-third") } });
    try store_testing.sqliteExec(storage.sqliteDatabase(), "RELEASE write", .{});
    try store_testing.sqliteExec(storage.sqliteDatabase(), "ROLLBACK TO write", .{});
    try engineOf(storage.testingLane()).control(.rollback);
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id IN (9000004,9000005,9000006)", .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh5_session_pin_concurrent_commands_derive_distinct_ranks(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: pt.Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var gate: std.Io.Event = .unset;
    var workers: [4]Worker = undefined;
    for (&workers, 0..) |*worker, index| {
        var key: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&key, "pin-concurrent-{d}", .{index});
        const session = try testing.configureTestSession(&storage, name);
        worker.* = .{ .storage = &storage, .gate = &gate, .input = try pt.command(name, session.slice(), true) };
        try worker.input.key.set(try std.fmt.bufPrint(&key, "pin-concurrent-write-{d}", .{index}));
    }
    var threads: [workers.len]std.Thread = undefined;
    var started: usize = 0;
    defer {
        gate.set(std.testing.io);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&threads, &workers) |*thread, *worker| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
    gate.set(std.testing.io);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    var ranks: [workers.len]u64 = undefined;
    for (&workers, &ranks) |*worker, *rank| {
        try pt.expectAccepted(worker.reply, true, false);
        rank.* = (try pt.order(&storage, &tmp, worker.input.session.slice())).?;
        const sequence = try testing.queryU64(&storage, "SELECT command_seq FROM command WHERE command_key=?1", .{worker.input.key.slice()});
        try std.testing.expectEqual(sequence, rank.*);
    }
    std.mem.sort(u64, &ranks, {}, std.sort.asc(u64));
    for (ranks[1..], ranks[0 .. ranks.len - 1]) |rank, previous| try std.testing.expect(rank > previous);
}

fn sh104_model_fact_effort_masks_are_format_defined(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const cases = .{ .{ .none, 1 }, .{ .low, 2 }, .{ .medium, 4 }, .{ .high, 8 }, .{ .xhigh, 16 }, .{ .max, 32 }, .{ .persistent, 64 } };
    inline for (cases) |effort| {
        try storage.saveModelFacts(&.{.{ .id = "effort", .context_window = null, .efforts = .initOne(effort[0]), .provider = "test" }}, null, null);
        try std.testing.expectEqual(@as(u8, effort[1]), (try storage.modelFact(.{ .provider = "test", .id = "effort" })).?.efforts);
    }
    const insert = "INSERT INTO model_fact(model_id,context_window,efforts,openai_listed,generation) VALUES(?1,NULL,?2,0,1)";
    const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.StatementFailed;
    try std.testing.expectError(constraint_error, store_testing.exec(&storage, insert, .{ "below", @as(i64, -1) }));
    try std.testing.expectError(constraint_error, store_testing.exec(&storage, insert, .{ "above", @as(i64, 128) }));
    try store_testing.exec(&storage, insert, .{ "empty", @as(i64, 0) });
    try store_testing.exec(&storage, insert, .{ "full", @as(i64, 127) });
}

fn sh104_every_args_type_round_trips_through_a() !void {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    _ = try ms.open(connection) orelse return error.SkipZigTest;
    defer connection.close();
    const text = try allocator.create(Bounded(ms.long_text));
    defer allocator.destroy(text);
    const bytes = try allocator.create(rsql.Blob(ms.long_bytes));
    defer allocator.destroy(bytes);

    var all_bytes: [256]u8 = undefined;
    for (&all_bytes, 0..) |*byte, i| byte.* = @intCast(i);
    var label: Bounded(64) = .{ .len = 0 };
    try label.set("a'b\\c\x00é€😀");
    var digest: [32]u8 = undefined;
    for (&digest, 0..) |*byte, i| byte.* = @intCast(255 - i);
    const small: ms.Present = .{
        .id = .of(1),
        .text = "it's \\ \x00 é € 😀",
        .bytes = .{ .bytes = &all_bytes },
        .count = std.math.maxInt(i64),
        .flag = true,
        .tag = .closed_for_good,
        .digest = digest,
        .head = .{ .ref = "abc123".*, .workspace_key = .of(1), .next_position = .of(1) },
        .workspace_key = .of(std.math.maxInt(i64)),
        .next_position = .of(1),
        .served = "codex",
        .label = label,
    };
    try ms.roundTrip(connection, &small, text, bytes);

    var empty = small;
    empty.id = .of(std.math.maxInt(i64));
    empty.text = "";
    empty.bytes = .{ .bytes = "" };
    empty.count = 0;
    empty.flag = false;
    empty.tag = .open;
    empty.served = "openai";
    empty.label = .{ .len = 0 };
    try ms.roundTrip(connection, &empty, text, bytes);

    const long_value = try allocator.alloc(u8, ms.long_text);
    defer allocator.free(long_value);
    for (long_value, 0..) |*byte, i| byte.* = "é€"[i % 5];
    const long_blob = try allocator.alloc(u8, ms.long_bytes);
    defer allocator.free(long_blob);
    for (long_blob, 0..) |*byte, i| byte.* = @truncate(i *% 31);
    var long = small;
    long.id = .of(2);
    long.text = long_value;
    long.bytes = .{ .bytes = long_blob };
    try ms.roundTrip(connection, &long, text, bytes);
    try std.testing.expect(connection.queries >= 6);
}

fn sh104_optional_args_round_trip_as_null_and() !void {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    _ = try ms.open(connection) orelse return error.SkipZigTest;
    defer connection.close();

    const nulls: ms.Absent = .{ .id = .of(10), .text = null, .bytes = null, .count = null, .flag = null, .tag = null, .digest = null, .ref = null, .workspace_key = null, .next_position = null, .label = null };
    try ms.send(connection, ms.insert_optional, ms.Absent, &nulls, 0);
    try std.testing.expectEqual(1, try ms.okUntilReady(connection));
    try ms.send(connection, ms.select_optional, ms.Key, &.{ .id = .of(10) }, 0);
    var row: ms.AbsentRow = undefined;
    try ms.readOne(ms.AbsentRow, connection, &row);
    inline for (@typeInfo(ms.AbsentRow).@"struct".field_names) |name| try std.testing.expect(@field(row, name) == null);

    var text: Bounded(64) = .{ .len = 0 };
    try text.set("x");
    const values: ms.Absent = .{
        .id = .of(11),
        .text = text,
        .bytes = .{ .bytes = "\x00\x01" },
        .count = std.math.maxInt(u32),
        .flag = false,
        .tag = .open,
        .digest = @splat(0),
        .ref = .{ .ref = "zz9999".*, .workspace_key = .of(3), .next_position = .of(4) },
        .workspace_key = .of(3),
        .next_position = .of(4),
        .label = "",
    };
    try ms.send(connection, ms.insert_optional, ms.Absent, &values, 0);
    try std.testing.expectEqual(1, try ms.okUntilReady(connection));
    try ms.send(connection, ms.select_optional, ms.Key, &.{ .id = .of(11) }, 0);
    try ms.readOne(ms.AbsentRow, connection, &row);
    try std.testing.expectEqualStrings("x", row.text.?.slice());
    try std.testing.expectEqualSlices(u8, "\x00\x01", row.bytes.?.slice());
    try std.testing.expectEqual(std.math.maxInt(u32), row.count.?);
    try std.testing.expectEqual(false, row.flag.?);
    try std.testing.expectEqual(ms.Tag.open, row.tag.?);
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0)), &row.digest.?);
    try std.testing.expectEqualStrings("zz9999", row.ref.?.slice());
    try std.testing.expectEqual(3, row.workspace_key.?.get());
    try std.testing.expectEqual(4, row.next_position.?.get());
    try std.testing.expectEqualStrings("", row.label.?.slice());
    try std.testing.expectEqual(null, row.at);
}

fn sh104_text_literals_compare_binary_and_without_padding() !void {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    _ = try ms.open(connection) orelse return error.SkipZigTest;
    defer connection.close();

    const same = comptime ms.rendered("SELECT @same(?1,?2),@distinct(?1,?2)");
    const Pair = struct { a: []const u8, b: []const u8 };
    const Same = struct { same: bool, distinct: bool };
    const cases = [_]struct { Pair, bool }{
        .{ .{ .a = "a", .b = "a" }, true },
        .{ .{ .a = "a", .b = "A" }, false },
        .{ .{ .a = "a", .b = "a " }, false },
        .{ .{ .a = "é", .b = "e" }, false },
        .{ .{ .a = "", .b = "" }, true },
    };
    for (cases) |case| {
        try ms.send(connection, same, Pair, &case[0], 0);
        var row: Same = undefined;
        try ms.readOne(Same, connection, &row);
        try std.testing.expectEqual(case[1], row.same);
        try std.testing.expectEqual(!case[1], row.distinct);
    }

    const insert = comptime ms.rendered("INSERT INTO value_check(id,text_value) VALUES(?1,?2)");
    const Text = struct { id: rsql.Positive, text: []const u8 };
    const w = connection.batch();
    const bad: Text = .{ .id = .of(20), .text = "\xff" };
    const good: Text = .{ .id = .of(21), .text = "ok" };
    try std.testing.expect(try literal.length(insert, Text, &bad, ms.bound(0)) + 1 + try literal.length(insert, Text, &good, ms.bound(0)) <= connection.batchRoom());
    try literal.write(insert, Text, &bad, ms.bound(0), w);
    try w.writeByte(';');
    try literal.write(insert, Text, &good, ms.bound(0), w);
    try connection.sendBatch();
    const refused = try connection.next();
    try std.testing.expect(refused == .err);
    try std.testing.expectEqual(1300, refused.err.code);
    try std.testing.expect(connection.isReady());
    try connection.query("SELECT count(*) FROM value_check WHERE id IN (20,21)");
    const Count = struct { count: u64 };
    var count: Count = undefined;
    try ms.readOne(Count, connection, &count);
    try std.testing.expectEqual(0, count.count);
}

fn sh105_a_queued_read_s_destination_holds_poison(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "poison");
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var a: store_access.Access(.read, error{}) = .open(&entry);
    defer a.deinit();
    const poisoned = struct {
        fn all(bytes: []const u8) bool {
            for (bytes) |byte| if (byte != store_access.poison_byte) return false;
            return true;
        }
    }.all;
    var first: TestingRound.head.Result = undefined;
    var second: TestingRound.head.Result = undefined;
    @memset(std.mem.asBytes(&first), 0);
    @memset(std.mem.asBytes(&second), 0);
    a.read(TestingRound.head, .{ .session_ref = session.slice() }, &first);
    try std.testing.expect(poisoned(std.mem.asBytes(&first)));
    var fillers: [a.queue.len - 1]TestingRound.head.Result = undefined;
    for (&fillers) |*filler| a.read(TestingRound.head, .{ .session_ref = session.slice() }, filler);
    a.read(TestingRound.head, .{ .session_ref = session.slice() }, &second);
    try std.testing.expect(!poisoned(std.mem.asBytes(&first)));
    try std.testing.expectEqualSlices(u8, session.slice(), &first.head.ref);
    try std.testing.expect(poisoned(std.mem.asBytes(&second)));
    try a.run();
    try std.testing.expectEqualSlices(u8, session.slice(), &second.head.ref);
}

fn sh105_a_queued_readinto_s_found_is_pending(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "found-pending");
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var a: store_access.Access(.read, error{}) = .open(&entry);
    defer a.deinit();
    var current: configuration_domain.CurrentConfiguration = .{ .workspace = .{ .len = 0 }, .model = .{ .len = 0 } };
    var missing_current: configuration_domain.CurrentConfiguration = .{ .workspace = .{ .len = 0 }, .model = .{ .len = 0 } };
    var found: store_access.Found = .missing;
    var missing: store_access.Found = .found;
    configuration_domain.readSaved(&a, session.slice(), &current, &found);
    try std.testing.expectEqual(store_access.Found.pending, found);
    var fillers: [a.queue.len - 1]TestingRound.head.Result = undefined;
    for (&fillers) |*filler| a.read(TestingRound.head, .{ .session_ref = session.slice() }, filler);
    configuration_domain.readSaved(&a, "AAAAAA", &missing_current, &missing);
    try std.testing.expectEqual(store_access.Found.found, found);
    try std.testing.expectEqual(store_access.Found.pending, missing);
    try a.run();
    try std.testing.expect(found.get());
    try std.testing.expect(!missing.get());
}

fn sh105_a_counted_write_commits_only_when_it(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "counted-config");
    const dated = "SELECT coalesce(compaction_trigger,0) FROM session";
    const created = try store_testing.queryU64(&storage, dated, .{});
    for ([_]u64{ 0, 2 }) |rows| {
        try std.testing.expectError(error.TestingGuard, countedDatingForTesting(&storage, session.slice(), 7, 1, rows));
        try std.testing.expectEqual(created, try store_testing.queryU64(&storage, dated, .{}));
    }
    try std.testing.expect(!storage.isFenced());
    try countedDatingForTesting(&storage, session.slice(), 7, 1, 1);
    try std.testing.expectEqual(@as(u64, 7), try store_testing.queryU64(&storage, dated, .{}));
    try std.testing.expectError(error.TestingGuard, countedDatingForTesting(&storage, session.slice(), 8, 2, 1));
    try countedDatingForTesting(&storage, session.slice(), 8, 2, 0);
    try std.testing.expectEqual(@as(u64, 7), try store_testing.queryU64(&storage, dated, .{}));
}

fn sh105_an_each_visitor_supplies_storage_for_a() !void {
    const Big = struct { bytes: [1025]u8 };
    const Small = struct { id: u64 };
    try std.testing.expectEqual(@as(?[]const u8, null), comptime store_access.eachVisitorError(Small, struct { count: u8 }));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime store_access.eachVisitorError(Big, struct { decoded: Big }));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime store_access.eachVisitorError(Big, struct { decoded: *Big }));
    try std.testing.expectEqualStrings("rsql: an .each Row over 1 KiB decodes into its visitor's own decoded field", comptime store_access.eachVisitorError(Big, struct { count: u8 }).?);
    try std.testing.expectEqualStrings("rsql: a visitor's decoded field is the Row or *Row its .each read decodes, " ++ @typeName(Small), comptime store_access.eachVisitorError(Small, struct { decoded: Big }).?);
}

fn sh105_a_transition_s_round_names_the_failed(case: *store_testing.Case) !void {
    inline for (.{ .{ "session", error.TestingHeadRead }, .{ "content", error.TestingRead } }) |failing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "transition-named");
        try transition.apply(storage.testingLane(), TestingNamedRound, .{ .session = session.slice() }, .{});
        try store_testing.failReadsOf(&storage, failing[0]);
        try std.testing.expectError(failing[1], transition.apply(storage.testingLane(), TestingNamedRound, .{ .session = session.slice() }, .{}));
        try std.testing.expect(!storage.isFenced());
    }
}

fn sh105_store_mysql_live_client_found_rows_counts() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const before = try mt.queryU64(&storage, "SELECT epoch FROM store WHERE slot=1", .{});
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
    try std.testing.expectEqual(before, try mt.queryU64(&storage, "SELECT epoch FROM store WHERE slot=1", .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh105_store_mysql_live_first_access_guard_survives() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const duplicate: mt.live_insert.Args = .{ .id = 9000010, .digest = protocol.contentDigest("duplicate-after-guard") };
    _ = try mt.liveWrite(&storage, mt.live_insert, duplicate);
    const Guarded = struct {
        pub const Guards = error{LiveGuard};
        lane: *store_core.Lane,
        duplicate: mt.live_insert.Args,
        queries: u64 = 0,
        sent: ?u64 = null,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran != 0) return .done;
            b.queries = engineOf(b.lane).mysql.state.connection.queries;
            r.write(mt.live_guard, .{});
            r.write(mt.live_insert, b.duplicate);
            return .round;
        }

        pub fn failed(b: *@This()) void {
            b.sent = engineOf(b.lane).mysql.state.connection.queries - b.queries;
        }
    };
    {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var guarded: Guarded = .{ .lane = entry.lane, .duplicate = duplicate };
        try std.testing.expectError(error.LiveGuard, TestingScript(Guarded).run(&entry, &guarded));
        try std.testing.expectEqual(@as(?u64, 1), guarded.sent);
    }
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expect(engineOf(storage.testingLane()).mysql.state.connection.isReady());
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh106_a_transition_with_a_wide_pass_steps(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var passes: [2]u64 = undefined;
    inline for (.{ transition.Pass.wide, transition.Pass.ordinary }, &passes) |width, *taken| {
        const before = RoundMeter.QueryShape.snapshot(&storage);
        const rounds = storage.testing_content_work.rounds;
        try transition.apply(storage.testingLane(), TestingPassWidth(width), .{}, .{});
        taken.* = RoundMeter.QueryShape.snapshot(&storage).since(before).access_passes;
        if (!case.rerun) try std.testing.expectEqual(rounds + (if (width == .wide) 1 else 2), storage.testing_content_work.rounds);
    }
    try std.testing.expect(!storage.isFenced());
    if (case.engine != .mysql or case.rerun) return;
    try std.testing.expectEqual([2]u64{ 1, 2 }, passes);
}

fn sh106_a_step_sees_its_transaction_open_once(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-open");
    const taken = try store_testing.queryU64(&storage, "SELECT min(content_id) FROM content", .{});
    const input: TestingTransactionOpen(.inside).Input = .{ .session = session.slice(), .taken = taken };
    try std.testing.expectEqual([3]bool{ false, true, true }, try transition.apply(storage.testingLane(), TestingTransactionOpen(.inside), input, .{}));
    try std.testing.expectEqual([3]bool{ false, false, false }, try transition.apply(storage.testingLane(), TestingTransactionOpen(.outside), input, .{}));
    try std.testing.expectEqual([3]bool{ false, false, false }, try transition.apply(storage.testingLane(), TestingTransactionOpen(.failed), input, .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh106_a_transition_s_paged_round_runs_again(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    for ([_][]const u8{ "pages-a", "pages-b", "pages-c" }) |key| _ = try configureTestSession(&storage, key);
    const sessions = try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{});
    const rounds = storage.testing_content_work.rounds;
    try std.testing.expectEqual(sessions, try transition.apply(storage.testingLane(), TestingSessionPages, .{}, .{}));
    try std.testing.expectEqual(rounds + sessions + 1, storage.testing_content_work.rounds);
}

fn sh106_a_transition_s_follow_reads_ride_its(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-follow");
    for ([_]bool{ false, true }) |follows| {
        const rounds = storage.testing_content_work.rounds;
        const seen = try storage.queue().write(TestingFollow.held, storage.testingLane(), .{ session.slice(), follows });
        if (case.rerun) continue;
        try std.testing.expectEqual(rounds + 2, storage.testing_content_work.rounds);
        if (follows and case.engine == .mysql) {
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT updated_at FROM session", .{}), seen.?);
        } else try std.testing.expectEqual(@as(?u64, null), seen);
    }
    try std.testing.expect(!storage.isFenced());
}

fn sh106_a_transition_s_rounds_before_begin_read(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-begin");
    const open = try transition.apply(storage.testingLane(), TestingBegin, .{ .lane = storage.testingLane(), .session = session.slice(), .revision = 1 }, .{});
    try std.testing.expectEqual([2]bool{ false, true }, open);
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
}

fn sh106_a_success_settlement_sends_its_rows_in_declared_rounds(case: *store_testing.Case) !void {
    if (case.engine != .mysql or case.rerun) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "settlement-pass-config");
    try submitTestMessage(&storage, &tmp, "settlement-pass-input", "settlement-pass-key", session.slice(), "passes");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const rounds = storage.testing_content_work.rounds;
    const before = RoundMeter.QueryShape.snapshot(&storage);
    try settleMessagesForTesting(&storage, &tmp, binding, 16, false, null);
    const shape = RoundMeter.QueryShape.snapshot(&storage).since(before);
    try std.testing.expectEqual(@as(u16, 2), storage.testing_content_work.rounds - rounds);
    try std.testing.expectEqual(@as(u64, 2), shape.access_passes);
    try std.testing.expectEqual(shape.expected(), shape.queries);
    try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh107_buffered_payload_boundaries_and_streamed_payloads_preserve(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const chunk = store_schema.content_chunk_bytes;
    const source = try std.testing.allocator.alloc(u8, 9 * chunk + 17);
    defer std.testing.allocator.free(source);
    for (source, 0..) |*byte, i| byte.* = @truncate(i *% 31 + i / chunk);
    const window_bytes = 4093;
    var window: [window_bytes]u8 = undefined;
    const Import = struct {
        pub const Guards = error{};
        bytes: []const u8,
        ids: [2]u64 = undefined,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            const length = b.bytes.len;
            for (b.ids[ran..], ran..) |*id, method| {
                id.* = try content_domain.insertRow(r, &.{ .digest = protocol.contentDigest("adapter parity fixture"), .length = length, .private = method == 1 });
                if (method == 0) {
                    r.writeContent(id.*, b.bytes);
                    return .round;
                } else {
                    const sink = try r.contentSink(id.*, length);
                    defer sink.close();
                    var at: usize = 0;
                    while (at < length) {
                        const n = @min(window_bytes, length - at);
                        try sink.write(b.bytes[at..][0..n], at);
                        at += n;
                    }
                }
            }
            return .commit;
        }
    };
    for ([_]usize{ 0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk + 17, source.len }) |length| {
        const bytes = source[0..length];
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var import: Import = .{ .bytes = bytes };
        try TestingScript(Import).run(&entry, &import);
        const ids = import.ids;
        var a: reads_domain.ReadAccess = .open(&entry);
        defer a.deinit();
        for (ids) |id| {
            var offset: usize = 0;
            while (offset < length) {
                const n = @min(window.len, length - offset);
                try a.readRaw(id, offset, window[0..n]);
                try std.testing.expectEqualSlices(u8, bytes[offset..][0..n], window[0..n]);
                offset += n;
            }
            try std.testing.expectEqual(length, try store_testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{id}));
        }
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        try std.testing.expect(!storage.isFenced());
    }
}

fn sh107_a_content_sink_opens_only_on_a(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "sink-config");
    const existing: u64 = @intCast((try store_core.readSessionForTesting(&storage, session.slice())).?.instructions_id.?);

    const Sinks = struct {
        pub const Guards = error{};
        lane: *store_core.Lane,
        existing: u64,
        last: u64 = 0,
        never: u64 = 0,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran != 0) {
                const again = try r.contentSink(b.last, 4);
                try again.write("last", 0);
                again.close();
                try std.testing.expectError(error.ContentWriteFailed, r.contentSink(b.never, 4));
                return .done;
            }
            _ = try r.identity(.turn_id);
            const before = try store_core.takeIdentity(b.lane, .content_id);
            const digests = [3][32]u8{ protocol.contentDigest("sink0"), protocol.contentDigest("sink1"), protocol.contentDigest("sink2") };
            r.write(TestingRound.insert_content, .{ .content_id = before, .digest = digests[0], .length = 4 });
            const first = try content_domain.insertRow(r, &.{ .digest = digests[1], .length = 4, .private = false });
            const between = try store_core.takeIdentity(b.lane, .content_id);
            b.never = try r.identity(.content_id);
            b.last = try content_domain.insertRow(r, &.{ .digest = digests[2], .length = 4, .private = false });
            try std.testing.expectEqual(first + 3, b.last);
            try std.testing.expectError(error.ContentNotInserted, r.contentSink(0, 4));
            try std.testing.expectError(error.ContentNotInserted, r.contentSink(b.existing, 4));
            try std.testing.expectError(error.ContentNotInserted, r.contentSink(before, 4));
            try std.testing.expectError(error.ContentNotInserted, r.contentSink(between, 4));
            try std.testing.expectError(error.ContentNotInserted, r.contentSink(b.last + 1, 4));
            const sink = try r.contentSink(first, 4);
            try sink.write("sink", 0);
            sink.close();
            return .round;
        }
    };
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var sinks: Sinks = .{ .lane = entry.lane, .existing = existing };
    try TestingScript(Sinks).run(&entry, &sinks);
}

fn sh107_multiwindow_content_import_and_deduplication_preserve_all(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("first", "", workspace, "model-a");
    const length = protocol.content_window_bytes * 2 + 17;
    command.configuration.instructions = try testingContent(&tmp, "source", 'q', length);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    const created_session_0_reply = try storage.configure(&command, .{});
    try std.testing.expect(created_session_0_reply == .accepted);
    const created_session_0 = created_session_0_reply.accepted.session;
    try command.key.set("second");
    command.session = created_session_0;
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.content_beside_tools, .{}));
    const observation = try storage.inspectSessionForTesting(created_session_0.slice());
    try std.testing.expectEqual(@as(u64, 2), observation.revision);
    var reader: ContentReader = undefined;
    reader.open(try storage.openContent(storage.bind(), observation.instructions));
    defer reader.close();
    var buffer: [protocol.content_window_bytes]u8 = undefined;
    var offset: usize = 0;
    while (offset < length) {
        const count = try reader.read(offset, buffer[0..@min(buffer.len, length - offset)]);
        try std.testing.expect(count != 0);
        for (buffer[0..count]) |byte| try std.testing.expectEqual(@as(u8, 'q'), byte);
        offset += count;
    }
    try std.testing.expectEqual(length, offset);
}

fn sh107_large_raw_content_opens_without_materializing_its(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("large", "", workspace, "model-a");
    const length = 32 * 1024 * 1024 + 10;
    command.configuration.instructions = try testingContent(&tmp, "large-source", 'q', length);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    const reference = ContentReference{
        .length = command.configuration.instructions.length,
        .digest = command.configuration.instructions.digest,
    };
    const created_session_0_reply = try storage.configure(&command, .{});
    try std.testing.expect(created_session_0_reply == .accepted);
    var reader: ContentReader = undefined;
    reader.open(try storage.openContent(storage.bind(), reference));
    defer reader.close();
    var first: [17]u8 = undefined;
    try std.testing.expectEqual(first.len, try reader.read(0, &first));
    for (first) |byte| try std.testing.expectEqual(@as(u8, 'q'), byte);
    var last: [17]u8 = undefined;
    try std.testing.expectEqual(last.len, try reader.read(length - last.len, &last));
    for (last) |byte| try std.testing.expectEqual(@as(u8, 'q'), byte);
}

fn sh189_a_byte_read_of_deleted_content_answers_not_found(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("gone-bytes", "", workspace, "model-a");
    const chunk = schema.content_chunk_bytes;
    const length = 3 * chunk;
    command.configuration.instructions = try testingContent(&tmp, "gone-source", 'q', length);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    const reference = ContentReference{
        .length = command.configuration.instructions.length,
        .digest = command.configuration.instructions.digest,
    };
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
    var reader: ContentReader = undefined;
    reader.open(try storage.openContent(storage.bind(), reference));
    defer reader.close();
    const id = try store_testing.queryU64(&storage, "SELECT content_id FROM content WHERE byte_length=?1", .{length});
    if (storage.kind() == .mysql) {
        try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{id});
    } else {
        try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{id});
    }
    var span: [ContentReader.content_window_bytes]u8 = undefined;
    try std.testing.expectError(error.ContentNotFound, reader.read(chunk - 10, &span));
    var last: [17]u8 = undefined;
    if (storage.kind() == .mysql) {
        try std.testing.expectEqual(last.len, try reader.read(2 * chunk, &last));
        for (last) |byte| try std.testing.expectEqual(@as(u8, 'q'), byte);
    } else {
        try std.testing.expectError(error.ContentNotFound, reader.read(2 * chunk, &last));
    }
    try std.testing.expect(!storage.isFenced());
}

fn sh108_every_round_of_a_write_access_dates(case: *store_testing.Case) !void {
    const Clock = struct {
        var ahead: std.Io.Duration = .zero;
        var vtable: std.Io.VTable = undefined;
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const real = std.testing.io.vtable.now(userdata, clock);
            return if (clock == .real) real.addDuration(ahead) else real;
        }
    };
    Clock.ahead = .zero;
    Clock.vtable = std.testing.io.vtable.*;
    Clock.vtable.now = Clock.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &Clock.vtable };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    const first = try configureTestSession(&storage, "second-first");
    const second = try configureTestSession(&storage, "second-second");
    const Dating = struct {
        pub const Guards = error{TestingGuard};
        lane: *store_core.Lane,
        io: std.Io,
        sessions: [2][]const u8,
        heads: [2]TestingRound.head.Result = undefined,
        dated: i64 = 0,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            switch (ran) {
                0 => {
                    for (b.sessions, &b.heads) |session, *head| r.read(TestingRound.head, .{ .session_ref = session }, head);
                    return .round;
                },
                1 => {
                    r.write(TestingRound.date_session, .{ .session = b.heads[0].head, .revision = 1 });
                    return .round;
                },
                else => {
                    b.dated = try store_core.transactionSecond(b.lane);
                    Clock.ahead = .fromSeconds(1);
                    try std.testing.expect(@divFloor(try store_core.readUnixMilliseconds(b.io), 1000) > b.dated);
                    r.write(TestingRound.date_session, .{ .session = b.heads[1].head, .revision = 1 });
                    return .commit;
                },
            }
        }
    };
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var dating: Dating = .{ .lane = entry.lane, .io = io, .sessions = .{ first.slice(), second.slice() } };
    try TestingScript(Dating).run(&entry, &dating);
    const dated = dating.dated;
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(DISTINCT updated_at) FROM session", .{}));
    try std.testing.expectEqual(@as(u64, @intCast(dated)), try store_testing.queryU64(&storage, "SELECT max(updated_at) FROM session", .{}));
    try store_core.begin(storage.testingLane());
    try std.testing.expect(try store_core.transactionSecond(storage.testingLane()) > dated);
    try store_core.rollbackAfterError(storage.testingLane(), .{});
}

fn sh3_canonical_step_faults_fence_rather_than_reading(case: *store_testing.Case) !void {
    const Route = enum { result, view, purpose, handoff, failure, success };
    for (std.enums.values(Route)) |route| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "step-fault-config");
        try submitTestMessage(&storage, &tmp, "step-fault-input", "step-fault-message", session.slice(), "work");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const result: anyerror!void = switch (route) {
            .result => blk: {
                try store_testing.failReadsOf(&storage, "command");
                break :blk if (storage.commandResult("step-fault-message")) |_| {} else |err| err;
            },
            .success => blk: {
                try store_testing.failReadsOf(&storage, "session_revision");
                break :blk settleCallsForTesting(&storage, &tmp, binding, "step-fault-success", &.{});
            },
            .view, .purpose, .handoff, .failure => blk: {
                try store_testing.failReadsOf(&storage, "model_call");
                var view: TestingPage = undefined;
                break :blk switch (route) {
                    .view => openCheckedView(&storage, binding, &view),
                    .purpose => if (storage.modelOperationKind(binding)) |_| {} else |err| err,
                    .handoff => storage.withDispatchHandoff(binding, null, try storage.durableTicketFor(&binding.session, false), {}, struct {
                        fn run(_: void) !void {
                            return error.TestUnexpectedResult;
                        }
                    }.run),
                    .failure => storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_failure" }, .ordinary, .{}),
                    .result, .success => unreachable,
                };
            },
        };
        const unprepared = route == .view and storage.kind() == .sqlite;
        try std.testing.expectError(if (route == .result) error.ResultReadFailed else if (unprepared) error.StatementPrepareFailed else error.OperationReadFailed, result);
        try std.testing.expect(storage.isFenced());
        try std.testing.expectError(error.StoreFenced, storage.commandResult("step-fault-message"));
    }
}

fn sh3_an_ordinary_outcome_leaves_the_store_serving(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try std.testing.expectError(error.ResultNotFound, storage.commandResult("step-fault-missing"));
    try std.testing.expect(!storage.isFenced());
    _ = try configureTestSession(&storage, "step-fault-control");
    try std.testing.expect(!storage.isFenced());
}

fn sh3_a_list_action_step_fault_keeps_its(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "list-actions-config");
    try submitTestMessage(&storage, &tmp, "list-actions-input", "list-actions-message", session.slice(), "call");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const call = [_]TestingCall{.{ .item_id = "list-actions-item", .name = "bash", .encoded_call_id = "list-actions-call", .decoded_call_id = "list-actions-call", .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
    try settleCallsForTesting(&storage, &tmp, binding, "list-actions-output", &call);
    var fault: store_testing.TestingStatementFault = .{ .sql = shared_fixtures.namedStatementForTesting(report_domain.work_rows_failures, null, "AS actions_total") };
    if (storage.kind() == .sqlite) {
        fault.arm(storage.sqliteDatabase());
    } else try store_testing.failReadsOf(&storage, "action_operation");
    defer if (storage.kind() == .sqlite) fault.disarm(storage.sqliteDatabase());
    var used = std.atomic.Value(u64).init(0);
    const expected = switch (storage.kind()) {
        .sqlite => error.TurnReadFailed,
        .mysql => error.SessionReadFailed,
    };
    try std.testing.expectError(expected, testingSessionList(&storage, &tmp, .{}, &used, 5));
    if (storage.kind() == .sqlite) try std.testing.expect(fault.failed > 0);
    try std.testing.expect(storage.isFenced());
}

fn sh109_more_touches_than_fit(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var sessions: [change_ring.Touched.max + 1]protocol.Bounded(protocol.max_session_bytes) = undefined;
    for (&sessions, 0..) |*session, index| {
        var key: [32]u8 = undefined;
        session.* = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "touch-{d}", .{index}));
    }

    const Overflow = struct {
        pub const Guards = error{TestingGuard};
        all: []const protocol.Bounded(protocol.max_session_bytes),
        loaded: TestingRound.head.Result = undefined,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            const index = ran / 2;
            if (ran % 2 == 1) {
                r.write(TestingRound.date_session, .{ .session = b.loaded.head, .revision = 1 });
                return .round;
            }
            if (index == b.all.len) return .commit;
            r.read(TestingRound.head, .{ .session_ref = b.all[index].slice() }, &b.loaded);
            return .round;
        }
    };
    {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var overflow: Overflow = .{ .all = &sessions };
        try entry.finishTransaction(error{TestingGuard}, .{}, TestingScript(Overflow).run(&entry, &overflow));
    }
    try std.testing.expect(storage.testingLane().touchedForTesting().everything);
    try std.testing.expect(!storage.isFenced());
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(DISTINCT updated_at) FROM session", .{}));
}

fn sh109_the_touch_oracle_names_a_session_whose(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var root: [protocol.max_store_bytes]u8 = undefined;
    var command = try completeConfiguration("oracle", "", root[0..try tmp.dir.realPath(std.testing.io, &root)], "model");
    const configured = try storage.configure(&command, .{});
    const session = configured.accepted.session.slice();
    const generation = storage.commit_generation.load(.acquire);
    {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        try std.testing.expect(store_core.untouchedForTesting(storage.testingLane()) == null);
        try store_testing.exec(&storage, "UPDATE session SET label='forgot' WHERE session_ref=?1", .{session});
        try std.testing.expectEqualStrings(session, &store_core.untouchedForTesting(storage.testingLane()).?);
        try touchForTesting(&storage, session);
        try std.testing.expect(store_core.untouchedForTesting(storage.testingLane()) == null);
    }
    try std.testing.expectEqual(generation + 1, storage.commit_generation.load(.acquire));
    const changes = storage.lockChanges();
    defer storage.unlockChanges();
    var entries = changes.walk(generation).entries;
    try std.testing.expectEqualStrings(session, &entries.next().?.session);
}

fn sh109_an_entry_point_that_changed_rows_sets(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var wake: DispatchWake = .{};
    var registration: Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), wake.sender());
    defer storage.detachDispatch(&registration);
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    try std.testing.expect(!wake.isSet());
    _ = try configureTestSession(&storage, "wake-config");
    try std.testing.expect(wake.isSet());
}

fn sh109_settlement_notifies_the_subscriber_once(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const Counter = struct {
        count: usize = 0,
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
        }
    };
    var counter: Counter = .{};
    var subscriber: store_core.CommitSubscriber = .{ .context = &counter, .notify = Counter.notify };
    storage.commitSubscriber().store(&subscriber, .release);
    defer storage.commitSubscriber().store(null, .release);
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    try std.testing.expectEqual(@as(usize, 0), counter.count);
    _ = try configureTestSession(&storage, "subscriber-config");
    try std.testing.expectEqual(@as(usize, 1), counter.count);
}

fn sh109_store_mysql_touch_oracle_observes_and_clears() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const session = try testing.configureTestSession(&storage, "oracle-uncommitted");
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    const Head = @import("tests.zig").TestingRound.head;
    var head: Head.Row = undefined;
    const mysql = &engineOf(storage.testingLane()).mysql;
    try mysql.bind(Head, &.{ .session_ref = session.slice() }, 0);
    try mysql.startPass();
    try std.testing.expect(try mysql.nextRow());
    try mysql.decodeRow(Head.Row, &head, null);
    try std.testing.expect(!try mysql.nextRow());
    mysql.endStatement();
    try mysql.finishPass();
    try store_core.begin(storage.testingLane());
    defer if (engineOf(storage.testingLane()).inTransaction()) store_core.rollbackAfterError(storage.testingLane(), .{}) catch @panic("oracle fixture rollback failed");
    const forgotten_touch = rsql.Write(.{
        .sql = "UPDATE session SET label='oracle uncommitted' WHERE session_ref=@session(?1)",
        .Args = struct { session: rsql.SessionHead },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
    });
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, forgotten_touch, .{ .session = head.head }));
    try std.testing.expect(engineOf(storage.testingLane()).mysql.state.begin == .sent);
    const missing = store_core.untouchedForTesting(storage.testingLane());
    try std.testing.expectEqual(true, missing != null);
    try std.testing.expectEqualStrings(session.slice(), &missing.?);
    engineOf(storage.testingLane()).mysql.clearTouchOracleForTesting();
    try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
    try std.testing.expect(store_core.untouchedForTesting(storage.testingLane()) == null);
    try store_core.rollbackAfterError(storage.testingLane(), .{});
    try std.testing.expectEqual(@as(u64, 0), try mt.queryU64(&storage, "SELECT count(*) FROM session WHERE label='oracle uncommitted'", .{}));
}

const SqliteDigests = struct { plain: [32]u8, masked: [32]u8, replies: [32]u8, replies_masked: [32]u8 };
var sh110_sqlite_digest: ?SqliteDigests = null;

fn sh110_each_store_entry_point_takes_its_round(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const MailClock = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .real) return .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s };
            return std.testing.io.vtable.now(userdata, clock);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = MailClock.now;
    storage.io.vtable = &vtable;
    defer storage.io = std.testing.io;
    var meter: RoundMeter = .{ .storage = &storage, .checked = !case.rerun };
    var replies: store_testing.ReplyDigest = .init(std.testing.allocator);
    defer replies.deinit();
    meter.start();
    _ = try replies.keep(storage.publishRetryCrossings(0, 1));
    try meter.stop(.publishRetryCrossings);
    meter.start();
    try storage.saveModelFacts(&.{.{ .id = "catalog-budget", .context_window = null, .efforts = .{}, .provider = "openai" }}, null, null);
    try meter.stop(.saveModelFacts);
    meter.start();
    _ = try replies.keep(storage.readModelCatalogSource());
    try meter.stop(.readModelCatalogSource);
    var catalog_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer catalog_arena.deinit();
    meter.start();
    _ = try replies.keep(storage.readModelCatalog(catalog_arena.allocator(), .{ .providers = &.{"openai"} }));
    try meter.stop(.readModelCatalog);
    meter.start();
    _ = try replies.keep(storage.modelFact(.{ .provider = "openai", .id = "catalog-budget" }));
    try meter.stop(.modelFact);
    meter.start();
    try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
    try meter.stop(.saveHostToolSet);
    meter.start();
    try opening.deriveHeads(&storage);
    try meter.stop(.deriveHeads);
    meter.start();
    try std.testing.expect(try opening.retireOne(&storage, .{ .after = 0, .authorized = false }) == null);
    try meter.stop(.retireOne);
    meter.start();
    const saved = (try replies.keep(storage.readHostToolSetSet())).?;
    try meter.stop(.readHostToolSetSet);
    meter.start();
    const by_digest = (try replies.keep(storage.readToolSetHead(tool_set_domain.toolSetDigest(&tool_defs.built_in_tool_set)))).?;
    try meter.stop(.readToolSetHead);
    try std.testing.expectEqual(saved.tool_set_id, by_digest.tool_set_id);
    var rows: [tool_defs.built_in_tool_set.records.len]tool_set_domain.host_tool_records.Row = undefined;
    meter.start();
    try std.testing.expectEqual(rows.len, try replies.keep(storage.readHostToolSetRecords(saved.tool_set_id.get(), 0, &rows)));
    try meter.stop(.readHostToolSetRecords);
    const prefixes = try std.testing.allocator.create(tool_set_domain.ToolPrefixes);
    defer std.testing.allocator.destroy(prefixes);
    meter.start();
    try storage.readToolPrefixes(prefixes, &rows);
    try meter.stop(.readToolPrefixes);
    var text: [tool_defs.bash_record.description.len]u8 = undefined;
    meter.start();
    try storage.readHostToolSetText(rows[0].description_ref.get(), &text);
    try meter.stop(.readHostToolSetText);
    try std.testing.expectEqualStrings(tool_defs.bash_record.description, &text);
    try plainTurn(&storage, &tmp, &meter, &replies);
    try toolTurn(&storage, &tmp, &meter, &replies);
    try compoundTurn(&storage, &tmp, &meter, &replies);
    try compactedTurn(&storage, &tmp, &meter, &replies);
    try coreTurn(&storage, &tmp, &meter, &replies);
    try mcpTurn(case, &meter, &replies);
    try appTurn(case, &meter, &replies);
    try directBashTurn(case, &meter, &replies);
    try localRunnerTurn(case, &meter, &replies, .timer);
    try localRunnerTurn(case, &meter, &replies, .read_image);
    try localRunnerTurn(case, &meter, &replies, .github_pr_watch);
    try findTurn(&storage, &tmp, &meter, &replies);
    try skillTurn(case, &meter, &replies);
    stopTurn(case, &meter, &replies) catch |err| {
        std.debug.print("stop budget setup failed: {s}\n", .{@errorName(err)});
        return err;
    };
    try @import("tests/mail.zig").measureMail(case, &meter);
    if (case.engine == .sqlite) {
        sh110_sqlite_digest = .{
            .plain = try store_testing.logicalDigest(&storage, false),
            .masked = try store_testing.logicalDigest(&storage, true),
            .replies = try replies.finish(&storage, false),
            .replies_masked = try replies.finish(&storage, true),
        };
    } else {
        const expected = sh110_sqlite_digest orelse return error.SqliteLegDigestMissing;
        const logical = try store_testing.logicalDigest(&storage, case.rerun);
        const want = if (case.rerun) expected.masked else expected.plain;
        if (!std.mem.eql(u8, &want, &logical)) {
            std.debug.print("logical rows differ from the SQLite leg (rerun: {any})\n", .{case.rerun});
            return error.LogicalRowsChanged;
        }
        const reply = try replies.finish(&storage, case.rerun);
        const want_reply = if (case.rerun) expected.replies_masked else expected.replies;
        if (!std.mem.eql(u8, &want_reply, &reply)) {
            std.debug.print("replies differ from the SQLite leg (rerun: {any})\n", .{case.rerun});
            return error.RepliesChanged;
        }
    }
    var failed = false;
    for (std.enums.values(EntryPoint)) |point| {
        const measured = meter.measured.get(point) orelse {
            std.debug.print("{s}: not driven\n", .{@tagName(point)});
            failed = true;
            continue;
        };
        if (!case.rerun and measured.rounds != roundBudget(case.engine, point)) failed = true;
        if (!case.rerun and measured.content_rounds != contentRoundBudget(case.engine, point)) failed = true;
        if (case.engine == .mysql and !case.rerun) {
            std.testing.expectEqual(measured.shape.expected(), measured.shape.queries) catch {
                std.debug.print("{s}: COM_QUERY shape differs\n", .{@tagName(point)});
                failed = true;
            };
        }
        if (!case.rerun and !shared_fixtures.keepsPassBudget(point, measured.shape)) {
            std.debug.print("{s}: Access passes {d}, budget {d}\n", .{ @tagName(point), measured.shape.access_passes, pass_budgets.get(point).? });
            failed = true;
        }
    }
    if (failed) {
        for (std.enums.values(EntryPoint)) |point| {
            const measured = meter.measured.get(point) orelse continue;
            std.debug.print(".{s} = {d} (budget {d}), content {d} (budget {d})\n", .{
                @tagName(point),
                measured.rounds,
                roundBudget(case.engine, point),
                measured.content_rounds,
                contentRoundBudget(case.engine, point),
            });
            if (!case.rerun) if (pass_budgets.get(point)) |budget|
                std.debug.print("  Access passes {d} (budget {d})\n", .{ measured.shape.access_passes, budget });
            if (case.engine == .mysql and !case.rerun) std.debug.print(
                "  COM_QUERY {d} = Access passes {d} + identity passes {d} + content queries {d} + controls {d} + prefix-only passes {d} (expected {d})\n",
                .{
                    measured.shape.queries,
                    measured.shape.access_passes,
                    measured.shape.identity_passes,
                    measured.shape.content_queries,
                    measured.shape.controls,
                    measured.shape.prefix_only,
                    measured.shape.expected(),
                },
            );
        }
        return error.RoundBudgetChanged;
    }
    try std.testing.expect(!storage.isFenced());
}

const Launch = struct {
    fn run(_: void) !void {}
};

fn compoundTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    const session = try replies.keep(configureTestSession(storage, "budget-compound"));
    try store_testing.submitTestMessageParts(storage, tmp, "budget-compound-message", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
    const observed = try replies.keep(store_testing.observeCommandForTesting(storage, "budget-compound-message"));
    const owner = observed.kind.message.?.content.value.parts.owner;
    const PressureRead = @import("domain/model_admission.zig").PartsPressure.Read;
    const pressure_map = try @import("../os/pages.zig").Mapped(PressureRead).map();
    defer pressure_map.unmap();
    {
        pressure_map.value.init(session.slice(), 0, 0, 0, std.math.maxInt(i64));
        defer pressure_map.value.deinit();
        meter.start();
        try std.testing.expect(!try replies.keep(storage.advancePartsPressure(pressure_map.value)));
        try meter.stop(.advancePartsPressure);
    }
    {
        pressure_map.value.init(session.slice(), 0, 0, 0, std.math.maxInt(i64));
        defer pressure_map.value.deinit();
        meter.start();
        try std.testing.expect(!try replies.keep(storage.advanceReportPressure(pressure_map.value)));
        try meter.stop(.advanceReportPressure);
    }
    var public_reader = try @import("domain/public_parts.zig").Reader.init(session, owner);
    defer public_reader.deinit();
    meter.start();
    try std.testing.expect((try replies.keep(storage.readPublicParts(&public_reader))) == .pending);
    try meter.stop(.readPublicParts);
    meter.start();
    _ = try replies.keep(storage.openPublicPart(session.slice(), owner, 1, 0));
    try meter.stop(.openPublicPart);
    const binding = (try replies.keep(storage.admitModelAttempt(.message, .{}))).?.permit.binding;
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: HistoricalSettings = undefined;
    try view.settings(&settings);
    _ = replies.keep(&settings);
    try std.testing.expect(view.page.compound_inputs.?);
    const message = (try view.nextEntry(0)).?;
    _ = replies.keep(message);
    try view.page.openMessage(message.input.?);
    try std.testing.expectError(error.PageRead, view.page.nextMessagePart());
    try storage.readRequestPage(&view.page);
    keepRequestPage(replies, &view.page);
    try std.testing.expectError(error.PageRead, view.page.nextMessagePart());
    meter.start();
    try storage.readRequestPage(&view.page);
    try meter.stop(.readHistoricalMessagePart);
    keepRequestPage(replies, &view.page);
    var count: usize = 0;
    while (try view.nextMessagePart()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 2), count);
    _ = replies.keep(count);
    try std.testing.expect(view.page.message_cursor == null);
    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
    var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = binding.turn_id };
    try retry.key.set("budget-retry");
    meter.start();
    try std.testing.expect(replies.keep(storage.retrySession(&retry, .{})) == .accepted);
    try meter.stop(.retrySession);
    const stop = try completeSessionStop("budget-retry-stop", session.slice());
    try std.testing.expect(replies.keep(storage.stopSession(&stop, .{})) == .accepted);
}

fn keepRequestPage(replies: *store_testing.ReplyDigest, page: *const historical_domain.RequestPage) void {
    _ = replies.keep(page.entries[0..page.entries_end]);
    _ = replies.keep(page.message_cursor == null);
    _ = replies.keep(page.tool_set_id);
    _ = replies.keep(page.tool_count);
    _ = replies.keep(page.provider_tool_count);
    _ = replies.keep(page.provider_tools_read);
}

fn plainTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    meter.start();
    const session = try replies.keep(configureTestSession(storage, "budget-plain"));
    try meter.stop(.configure);
    meter.start();
    try submitTestMessage(storage, tmp, "budget-plain-input", "budget-plain-key", session.slice(), "hello");
    try meter.stop(.submitMessageWithModel);
    var head_page: @import("domain/head_derivation.zig").Page = .{};
    meter.start();
    try opening.readPage(storage, "", &head_page);
    try meter.stop(.readPage);
    try std.testing.expect(head_page.count != 0);
    var derived: @import("domain/head_derivation.zig").CheckHeads.Scratch = undefined;
    meter.start();
    try opening.deriveSelected(storage, storage.bind(), head_page.heads(), &derived);
    try meter.stop(.deriveSelected);
    meter.start();
    const catching_up = try storage.catchUpCorpus();
    try meter.stop(.catchUpCorpus);
    try std.testing.expect(!catching_up);
    const corpus = try std.testing.allocator.create(session_search.Page);
    defer std.testing.allocator.destroy(corpus);
    const corpus_request: session_search.Request = .{ .start = .{ .query = try session_search.Query.from("hello") } };
    meter.start();
    try storage.searchSessions(&corpus_request, corpus);
    try meter.stop(.searchSessions);
    if (storage.kind() == .sqlite) {
        try std.testing.expect(corpus.status == .ready and corpus.count == 1);
        try std.testing.expect(corpus.hits[0].session.eql(session.slice()));
    } else {
        try std.testing.expect(corpus.status == .unsupported and corpus.count == 0);
    }
    const search = try std.testing.allocator.create(protocol.ActivitySearchFacts);
    defer std.testing.allocator.destroy(search);
    var search_request: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.admission), .limit = 1 };
    try search_request.query.set("hello");
    meter.start();
    try storage.searchActivity(&search_request, search);
    try meter.stop(.searchActivity);
    _ = replies.keep(search);
    try std.testing.expectEqual(@as(usize, 1), search.count);
    meter.start();
    _ = try replies.keep(store_testing.observeCommandForTesting(storage, "budget-plain-key"));
    try meter.stop(.observeCommand);
    meter.start();
    const binding = (try replies.keep(storage.admitModelAttempt(.message, .{}))).?.permit.binding;
    try meter.stop(.admitModels);
    meter.start();
    _ = try replies.keep(storage.modelOperationKind(binding));
    try meter.stop(.checkAttempt);
    meter.start();
    try std.testing.expect(try replies.keep(storage.operationSupersededByControl(binding)) == null);
    try meter.stop(.operationSupersededByControl);
    var superseded = [_]@import("domain/model_settlement.zig").SupersededModel{.{ .binding = binding, .session = null }};
    meter.start();
    _ = try storage.supersededSince(0, &superseded, &.{});
    try meter.stop(.supersededSince);
    try std.testing.expect(superseded[0].control == null);
    meter.start();
    try storage.withDispatchHandoff(binding, null, try storage.durableTicketFor(&binding.session, false), {}, Launch.run);
    try meter.stop(.withDispatchHandoff);
    meter.start();
    _ = try replies.keep(storage.claimModelAuthRefresh(binding));
    try meter.stop(.claimModelAuthRefresh);
    const diagnostics = @import("../diagnostic_read.zig");
    var diagnostic_request: diagnostics.Request = .{};
    try diagnostic_request.session.set(session.slice());
    var page: diagnostics.Page = undefined;
    meter.start();
    try storage.readDiagnostics(&diagnostic_request, &page);
    try meter.stop(.readDiagnostics);
    try std.testing.expectEqual(1, page.count);
    try std.testing.expect(page.rows[0].claimed and !page.rows[0].settled);
    _ = replies.keep(page.rows[0].subject.model.operation);
    const item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}";
    meter.start();
    try settleItemsForTesting(storage, tmp, binding, &.{item}, "hi");
    try meter.stop(.settleModelSuccess);
    meter.start();
    const result = try replies.keep(storage.commandResult("budget-plain-key"));
    try meter.stop(.commandResult);
    meter.start();
    const location = try replies.keep(storage.openContent(storage.bind(), result));
    try meter.stop(.openContentIdentity);
    var reader: ContentReader = undefined;
    reader.open(location);
    defer reader.close();
    var bytes: [64]u8 = undefined;
    meter.start();
    const read_bytes = try reader.read(0, &bytes);
    try std.testing.expectEqual(2, read_bytes);
    _ = replies.keep(bytes[0..read_bytes]);
    try meter.stop(.readOwnedContent);

    try submitTestMessage(storage, tmp, "budget-lane-input", "budget-lane-key", session.slice(), "lane");
    const lane_mapped = try @import("../os/pages.zig").Mapped(@import("domain/model_admission.zig").AdmissionPreparation).map();
    defer lane_mapped.unmap();
    lane_mapped.value.init();
    defer lane_mapped.value.deinit();
    var lane_out: [1]@import("domain/model_admission.zig").AttemptAdmission = undefined;
    var lane_batch: Store.ModelAdmissions = .{ .out = &lane_out };
    _ = try storage.dispatchWork(false, .fromFree(1, true));
    try std.testing.expect(storage.testingLane().current());
    meter.start();
    const lane_count = try @import("tests/model_admission.zig").admitUnit(storage.testingLane(), .message, .{}, lane_mapped.value, &lane_batch);
    try meter.stop(.admitModelLane);
    try std.testing.expectEqual(@as(usize, 1), lane_count);
    try settleItemsForTesting(storage, tmp, lane_out[0].permit.binding, &.{item}, "hi");

    try submitTestMessage(storage, tmp, "budget-again-input", "budget-again-key", session.slice(), "again");
    const running = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    var interrupt: protocol.ModelInterruptionCommand = .{ .turn_id = running.turn_id, .operation_id = running.operation_id };
    try interrupt.key.set("budget-interrupt");
    try interrupt.session.set(session.slice());
    meter.start();
    try std.testing.expect(replies.keep(storage.interruptModel(&interrupt, .{})) == .accepted);
    try meter.stop(.interruptModel);
    var stop = try completeSessionStop("budget-stop", session.slice());
    meter.start();
    try std.testing.expect(replies.keep(storage.stopSession(&stop, .{})) == .accepted);
    try meter.stop(.stopSession);
    var archive: protocol.SessionArchiveCommand = .{ .session = session };
    try archive.key.set("budget-archive");
    meter.start();
    try std.testing.expect(replies.keep(storage.archiveSession(&archive, .{})) == .accepted);
    try meter.stop(.archiveSession);
    archive.archived = false;
    try archive.key.set("budget-unarchive");
    try std.testing.expect(replies.keep(storage.archiveSession(&archive, .{})) == .accepted);
    var pin: protocol.SessionPinCommand = .{ .session = session, .pinned = true };
    try pin.key.set("budget-pin");
    meter.start();
    try std.testing.expect(replies.keep(storage.pinSession(&pin, .{})) == .accepted);
    try meter.stop(.pinSession);
}

fn directBashTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try shared_fixtures.configureTestSessionWithMode(&storage, "budget-direct", "bypass");
    try submitTestMessage(&storage, &tmp, "budget-direct-input", "budget-direct-message", session.slice(), "run");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const capacity = action_domain.Capacity.fromFree(1, false);
    _ = try storage.dispatchWork(false, capacity);
    var input: ActionExecutionInput = undefined;
    var sample: RoundMeter = .{ .storage = &storage, .checked = meter.checked };
    sample.start();
    const direct = try shared_fixtures.settleLaunchCall(&storage, &tmp, model, capacity, .{}, &input, false);
    try sample.stop(.settleModelSuccessForBash);
    meter.measured.set(.settleModelSuccessForBash, sample.measured.get(.settleModelSuccessForBash));
    if (!case.rerun) try std.testing.expect(direct != null);
    const bash = if (direct) |launched| launched.permit.binding else (try storage.admitNextBash(capacity, 1234, .{}, &input)).?.permit.binding;
    _ = replies.keep(&input);
    const settled = try replies.keep(storage.settleActionAttempt(bash, .succeeded, "Bash succeeded.", .{}));
    try std.testing.expect(settled.outcome == .effect);
    const admission = try replies.keep(storage.admitModelAttempt(.tool_continuation, .{}));
    if (!case.rerun) try std.testing.expect(admission != null);
}

fn localRunnerTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest, comptime runner: tool_defs.Runner) !void {
    const tool, const decoded, const encoded = switch (runner) {
        .read_image => .{ "read_image", "{\"path\":\"image.png\"}", "{\\\"path\\\":\\\"image.png\\\"}" },
        .github_pr_watch => .{ "watch_github", "{\"url\":\"https://github.com/org/repo/pull/42\"}", "{\\\"url\\\":\\\"https://github.com/org/repo/pull/42\\\"}" },
        .timer => .{ "timer", "{\"interval_minutes\":1,\"message\":\"Reminder\"}", "{\\\"interval_minutes\\\":1,\\\"message\\\":\\\"Reminder\\\"}" },
        else => unreachable,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try completeConfiguration("budget-" ++ tool, "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configure.configuration.tools = try .of(&.{tool});
    const configured = try replies.keep(storage.configure(&configure, .{}));
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    try submitTestMessage(&storage, &tmp, "budget-" ++ tool ++ "-input", "budget-" ++ tool ++ "-message", session.slice(), "inspect");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    try settleCallsForTesting(&storage, &tmp, model, "budget-" ++ tool ++ "-calls", &.{
        .{ .item_id = tool ++ "-item", .name = tool, .encoded_call_id = tool ++ "-call", .decoded_call_id = tool ++ "-call", .encoded_arguments = encoded, .decoded_arguments = decoded },
    });
    const selected = (try replies.keep(storage.nextAction(runner, .fromFree(1, false)))).?;
    const binding = (try replies.keep(storage.admitActionAttempt(selected, 1234, .{}))).?.permit.binding;
    var input: ActionExecutionInput = undefined;
    var sample: RoundMeter = .{ .storage = &storage, .checked = meter.checked };
    sample.start();
    try storage.readActionExecutionInput(runner, binding, &input);
    try sample.stop(.readLocalExecutionInput);
    const measured = sample.measured.get(.readLocalExecutionInput).?;
    if (runner == .timer) {
        meter.measured.set(.readLocalExecutionInput, measured);
    } else if (meter.checked) {
        try std.testing.expectEqual(meter.measured.get(.readLocalExecutionInput).?, measured);
    }
    _ = replies.keep(&input);
}

fn mcpTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    const records = comptime testingHostToolRecords(&.{
        .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
    });
    const digests = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: [records.len][32]u8 = undefined;
        for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
        break :blk out;
    };
    const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
    defer storage.close() catch unreachable;
    const previous_storage = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous_storage;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("budget-mcp", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{"fetch_page"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const configured = try replies.keep(storage.configure(&command, .{}));
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    try submitTestMessage(&storage, &tmp, "budget-mcp-input", "budget-mcp-key", session.slice(), "fetch a page");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    try settleCallsForTesting(&storage, &tmp, model, "budget-mcp-calls", &.{
        .{ .item_id = "mcp-item", .name = "fetch_page", .encoded_call_id = "mcp-call", .decoded_call_id = "mcp-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "mcp-item-two", .name = "fetch_page", .encoded_call_id = "mcp-call-two", .decoded_call_id = "mcp-call-two", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    meter.start();
    const action = (try replies.keep(storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true }))).?;
    try meter.stop(.nextAction);
    meter.start();
    try storage.resolveAction(action, .spawn_failed, "Failed, not run: this Host does not run MCP tool calls yet.", .{});
    try meter.stop(.resolveAction);
    const second = (try replies.keep(storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true }))).?;
    meter.start();
    const binding = (try replies.keep(storage.admitActionAttempt(second, 600_000, .{}))).?.permit.binding;
    try meter.stop(.admitActionAttempt);
    var input: action_domain.ActionExecutionInput = undefined;
    meter.start();
    try storage.readActionExecutionInput(.mcp, binding, &input);
    try meter.stop(.readMcpExecutionInput);
    _ = replies.keep(&input);
    meter.start();
    try storage.handActionToServer(binding, .{ .server = "docs", .task_id = "budget-task", .ttl_ms = null, .poll_interval_ms = 1000 }, .{});
    try meter.stop(.handActionToServer);
    var open: [1]@import("domain/action_task.zig").Open = undefined;
    meter.start();
    try std.testing.expectEqual(@as(usize, 1), try storage.readServerTasks(0, &open));
    try meter.stop(.readServerTasks);
    var import_command = try completeConfiguration("budget-import", "", workspace, "model-a");
    const imported = try replies.keep(storage.configure(&import_command, .{}));
    const source: @import("domain/history_import.zig").Source = .{ .system = "pi-durable", .version = "pi-durable-1.6.0", .id = "budget/conversation" };
    meter.start();
    const begun = try replies.keep(storage.beginHistoryImport(imported.accepted.session.slice(), source, 1, .{}));
    try meter.stop(.beginHistoryImport);
    const step: @import("domain/history_import.zig").Step = .{ .import_id = begun.begun.import_id, .ordinal = 0 };
    var step_key: [@import("domain/history_import.zig").Step.max_key_bytes]u8 = undefined;
    const item_file = try tmp.dir.createFile(std.testing.io, "budget-import-item", .{ .read = true });
    try item_file.writeStreamingAll(std.testing.io, "imported");
    try item_file.sync(std.testing.io);
    var item = try store_testing.completeMessage(step.key(&step_key), imported.accepted.session.slice(), item_file, "imported");
    defer item.removeTemporaryContent(std.testing.io) catch unreachable;
    meter.start();
    try std.testing.expect(replies.keep(try storage.appendImportedMessage(&item, null, step, .{})) == .accepted);
    try meter.stop(.appendImportedMessage);
    const imported_record: @import("../tool_record.zig").Record = .{ .name = "read_file", .owner = .imported };
    const imported_set: @import("../tool_record.zig").HostToolSet = .{ .records = &.{imported_record}, .digests = &.{@import("../tool_record.zig").recordDigest(&imported_record)} };
    _ = try @import("opening.zig").saveImportedToolSet(&storage, &imported_set);
    meter.start();
    const imported_tools = try @import("opening.zig").saveImportedToolSet(&storage, &imported_set);
    try meter.stop(.saveImportedToolSet);
    meter.start();
    const answered = (try replies.keep(storage.openImportedOperation(imported.accepted.session.slice(), .{ .import_id = step.import_id, .ordinal = 1 }, imported_tools, .{}))).opened;
    try meter.stop(.openImportedOperation);
    try shared_fixtures.settleImportedCallsForTesting(&storage, &tmp, answered, "budget-import-calls", &.{
        .{ .item_id = "import-item", .name = "read_file", .encoded_call_id = "import-call", .decoded_call_id = "import-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    }, .{
        .session = imported.accepted.session.slice(),
        .step = .{ .import_id = step.import_id, .ordinal = 1 },
        .dropped_reasoning = 0,
    });
    meter.start();
    try std.testing.expect(try replies.keep(storage.resolveImportedCall(imported.accepted.session.slice(), .{ .import_id = step.import_id, .ordinal = 1 }, "import-call", .{ .succeeded = .{ .text = "notes" } }, .{})) == .resolved);
    try meter.stop(.resolveImportedCall);
    meter.start();
    const headed = (try replies.keep(storage.openImportedHead(imported.accepted.session.slice(), .{ .import_id = step.import_id, .ordinal = 2 }, imported_tools, 0, .{}))).opened;
    try meter.stop(.openImportedHead);
    try store_testing.settleImportedAnswerForTesting(&storage, &tmp, headed, "budget-import-summary", &.{.{ .encoded = "earlier", .decoded = "earlier" }}, .{
        .session = imported.accepted.session.slice(),
        .step = .{ .import_id = step.import_id, .ordinal = 2 },
        .dropped_reasoning = 0,
    });
    meter.start();
    try std.testing.expectEqual(@import("domain/history_import.zig").SealAnswer.sealed, try replies.keep(storage.sealHistoryImport(begun.begun.import_id, 3, .{})));
    try meter.stop(.sealHistoryImport);
    _ = try replies.keep(storage.settleActionAttempt(binding, .succeeded, "done", .{}));
    try std.testing.expect((try replies.keep(storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true }))) == null);
    try std.testing.expect((try replies.keep(storage.admitNextModelAttempt(.{}))) != null);
}

fn appTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const previous_storage = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous_storage;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration("budget-app", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = .{};
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const tools = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";
    command.configuration.app_tools = .{ .state = .value, .borrowed = tools.ptr, .length = tools.len, .digest = protocol.contentDigest(tools) };
    const configured = try replies.keep(storage.configure(&command, .{}));
    try std.testing.expect(configured == .accepted);
    try submitTestMessage(&storage, &tmp, "budget-app-input", "budget-app-key", configured.accepted.session.slice(), "ask the app");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    try settleCallsForTesting(&storage, &tmp, model, "budget-app-calls", &.{
        .{ .item_id = "app-item", .name = "ask", .encoded_call_id = "app-call", .decoded_call_id = "app-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "app-item-two", .name = "ask", .encoded_call_id = "app-call-two", .decoded_call_id = "app-call-two", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    meter.start();
    const due = (try storage.nextAppCallDue()).?;
    try meter.stop(.nextAppCallDue);
    const handle = storage.appClaimant(1).handle(1);
    const served = [_][32]u8{tool_defs.recordDigest(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" })};
    meter.start();
    try std.testing.expect((try replies.keep(storage.claimAppCall(configured.accepted.session.slice(), &served, &handle, due - 1, .{}))) != null);
    try meter.stop(.claimAppCall);
    meter.start();
    try std.testing.expect((try replies.keep(storage.heldAppCall(&handle))) != null);
    try meter.stop(.heldAppCall);
    meter.start();
    const NoLineOpen = struct {
        fn contains(_: *const anyopaque, _: u64) bool {
            return false;
        }
    };
    try std.testing.expect(try replies.keep(storage.cutOffAppCall(.{ .context = &storage, .contains = NoLineOpen.contains })));
    try meter.stop(.cutOffAppCall);
    meter.start();
    try std.testing.expect(try replies.keep(storage.expireAppCall(due, .{})));
    try meter.stop(.expireAppCall);
    try std.testing.expect(try replies.keep(storage.expireAppCall(due, .{})));
    try std.testing.expect((try replies.keep(storage.nextAppCallDue())) == null);
    try std.testing.expect((try replies.keep(storage.admitNextModelAttempt(.{}))) != null);
}

fn skillTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const previous_storage = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous_storage;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const skills = @import("../skills.zig");
    const catalog: skills.Catalog = .{ .entries = &.{.{ .name = "demo", .description = "Budget skill", .path = "/budget/demo/SKILL.md" }} };
    const initial: skills_fixture_domain.Initial = .{ .ready = .{
        .encoded = try skills.encodeCatalog(arena.allocator(), catalog),
        .instruction = try skills.initialInstruction(arena.allocator(), catalog),
    } };
    var path: [protocol.max_workspace_bytes]u8 = undefined;
    var create = try completeConfiguration("budget-skill", "", try canonicalCwd(std.testing.io, &path), "model-a");
    create.configuration.tools = try .of(&.{"skill"});
    const session = (try replies.keep(storage.configureWithInitialSkills(&create, null, &initial, .{}))).accepted.session;
    meter.start();
    try std.testing.expect(try replies.keep(storage.commandExists("budget-skill")));
    try meter.stop(.commandExists);
    try std.testing.expect(!try replies.keep(storage.commandExists("budget-skill-absent")));
    var preflight_workspace: Bounded(protocol.max_workspace_bytes) = .{ .len = 0 };
    meter.start();
    try std.testing.expectEqual(Store.MessagePreflight.fresh, try replies.keep(storage.messagePreflight("budget-message", session.slice(), &preflight_workspace)));
    try meter.stop(.messagePreflight);
    try std.testing.expectEqualStrings(create.configuration.workspace.value.slice(), preflight_workspace.slice());
    try std.testing.expectEqual(Store.MessagePreflight.replay, try replies.keep(storage.messagePreflight("budget-skill", session.slice(), &preflight_workspace)));
    try std.testing.expectEqual(Store.MessagePreflight.session_gone, try replies.keep(storage.messagePreflight("budget-message", "no-such-session", &preflight_workspace)));
    meter.start();
    const saved = try replies.keep(storage.readSkills(arena.allocator(), session.slice()));
    try meter.stop(.readSkills);
    const agents_md = try arena.allocator().create(Store.AgentsMdQuery);
    const agents_md_domain = @import("domain/agents_md.zig");
    var shown: [3]Store.AgentsMdCaptured = undefined;
    agents_md.* = .{ .directories = &.{ agents_md_domain.directoryDigest("/a"), agents_md_domain.directoryDigest("/a/b"), agents_md_domain.directoryDigest("/c") }, .captured = &shown };
    meter.start();
    try replies.keep(storage.readAgentsMd(session.slice(), agents_md));
    try meter.stop(.readAgentsMd);
    for (0..shown.len) |index| try std.testing.expect(!agents_md.isCaptured(index));
    meter.start();
    try std.testing.expectEqual(@as(usize, 0), (try replies.keep(storage.readAgentsMdLatest(arena.allocator(), session.slice()))).len);
    try meter.stop(.readAgentsMdLatest);
    try std.testing.expectEqual(@as(usize, 1), saved.catalog.entries.len);
    try std.testing.expectEqualStrings("demo", saved.catalog.entries[0].name);
    try std.testing.expectEqualStrings("/budget/demo/SKILL.md", saved.catalog.entries[0].path);
    try submitTestMessage(&storage, &tmp, "budget-skill-input", "budget-skill-key", session.slice(), "use demo");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    const calls = [_]TestingCall{.{ .item_id = "skill-item", .name = "skill", .encoded_call_id = "skill-call", .decoded_call_id = "skill-call", .encoded_arguments = "{\\\"operation\\\":\\\"invoke\\\",\\\"name\\\":\\\"demo\\\"}", .decoded_arguments = "{\"operation\":\"invoke\",\"name\":\"demo\"}" }};
    try settleCallsForTesting(&storage, &tmp, model, "budget-skill-calls", &calls);
    const input = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }))).?.action;
    try std.testing.expectEqual(action_domain.CoreTool.skill, input.tool);
    const captured: skills_fixture_domain.Capture = .{ .invocation = "Skill file: \"/budget/demo/SKILL.md\"\n\nbudget bytes" };
    meter.start();
    try std.testing.expect(try replies.keep(storage.settleSkillTool(input.binding, arena.allocator(), &captured, .{})));
    try meter.stop(.settleSkillTool);
    try std.testing.expect(!storage.isFenced());
}

fn findTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var path: [protocol.max_workspace_bytes]u8 = undefined;
    var configuration = try completeConfiguration("budget-find", "", try canonicalCwd(std.testing.io, &path), "model-a");
    configuration.configuration.tools = try .of(&.{ "bash", "find_tools" });
    configuration.configuration.loaded_tools = try .of(&.{"find_tools"});
    const session = (try replies.keep(storage.configure(&configuration, .{}))).accepted.session;
    try submitTestMessage(storage, tmp, "budget-find-input", "budget-find-key", session.slice(), "find tools");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    const calls = [_]TestingCall{.{ .item_id = "find-item", .name = "find_tools", .encoded_call_id = "find-call", .decoded_call_id = "find-call", .encoded_arguments = "{\\\"words\\\":\\\"absent0 absent1 absent2 absent3 absent4 absent5 absent6 absent7\\\"}", .decoded_arguments = "{\"words\":\"absent0 absent1 absent2 absent3 absent4 absent5 absent6 absent7\"}" }};
    try settleCallsForTesting(storage, tmp, model, "budget-find-calls", &calls);
    const input = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }))).?.action;
    const words: @import("../core_tools.zig").FindTools = .{ .words = .{ "absent0", "absent1", "absent2", "absent3", "absent4", "absent5", "absent6", "absent7" }, .count = 8 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    meter.start();
    try std.testing.expect(try replies.keep(storage.findTools(input.binding, arena.allocator(), &words, null, .{})));
    try meter.stop(.findTools);
}

fn coreTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration("budget-core", "", workspace, "model-a");
    command.configuration.tools.state = .value;
    command.configuration.tools = try .of(&.{ "message_agent", "start_agent" });
    const session = (try replies.keep(storage.configure(&command, .{}))).accepted.session;
    try submitTestMessage(storage, tmp, "budget-core-input", "budget-core-key", session.slice(), "message yourself");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    var arguments_buffer: [64]u8 = undefined;
    const decoded = try std.fmt.bufPrint(&arguments_buffer, "{{\"id\":\"{s}\",\"text\":\"hi\"}}", .{session.slice()});
    var encoded_buffer: [96]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"hi\\\"}}", .{session.slice()});
    const calls = [_]TestingCall{
        .{ .item_id = "core-item", .name = "message_agent", .encoded_call_id = "core-call", .decoded_call_id = "core-call", .encoded_arguments = encoded, .decoded_arguments = decoded },
        .{ .item_id = "start-item", .name = "start_agent", .encoded_call_id = "start-call", .decoded_call_id = "start-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "refused-item", .name = "start_agent", .encoded_call_id = "refused-call", .decoded_call_id = "refused-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(storage, tmp, model, "budget-core-calls", &calls);
    meter.start();
    const core = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }))).?.action;
    try meter.stop(.nextCoreWork);
    meter.start();
    try std.testing.expect(try storage.targetBirth(session.slice()) != null);
    try meter.stop(.targetBirth);
    meter.start();
    const sent = try replies.keep(storage.postAgentMessage(core.binding, session.slice(), "hi", .{}));
    try meter.stop(.sendAgentMessage);
    try std.testing.expect(sent == .queued);
    try store_testing.drainPeerMail(storage);
    const start = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }))).?.action;
    try std.testing.expect(start.tool == .start_agent);
    meter.start();
    try std.testing.expect((try replies.keep(storage.modelConnectionChoice(session.slice(), "model-a"))) == null);
    try meter.stop(.modelConnectionChoice);
    var spec = try testingAgentSpec(&.{"message_agent"}, "ask");
    meter.start();
    try std.testing.expect(try replies.keep(storage.startAgent(start.binding, session.slice(), "look around", true, &spec, null, .{})) == .started);
    try meter.stop(.startAgent);
    const refused = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }))).?.action;
    meter.start();
    try std.testing.expect(try replies.keep(storage.failCoreCall(refused.binding, "Rui could not start the agent: task is required. Nothing was started.", .{})));
    try meter.stop(.resolveCoreCall);
    const result_page = try replies.keep(store_core.activityPageForTesting(storage, .{ .session = session, .direction = .backward, .kinds = .initOne(.tool_result), .limit = 1 }));
    const result = result_page.items[0];
    try std.testing.expectEqual(@as(u64, 3), result.ordinal);
    meter.start();
    const tool = try replies.keep(storage.activityTool(&.{ .session = session, .position = result.position, .ordinal = result.ordinal }));
    try meter.stop(.activityTool);
    try std.testing.expect(tool.presentation.code == .failed);
    try expectContent(storage, .{ .length = tool.name.?.length, .digest = tool.name.?.digest }, "start_agent");
    while (try replies.keep(storage.admitNextModelAttempt(.{}))) |_| {}
    var stop = try completeSessionStop("budget-core-stop", session.slice());
    try std.testing.expect(replies.keep(storage.stopSession(&stop, .{})) == .accepted);
    try store_testing.drainPeerMail(storage);
}

fn stopTurn(case: *store_testing.Case, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const previous_storage = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous_storage;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try completeConfiguration("budget-action-stop", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configure.configuration.tools = try .of(&.{ "bash", "stop_action" });
    configure.configuration.permission_mode.state = .value;
    try configure.configuration.permission_mode.value.set("bypass");
    const session = (try replies.keep(storage.configure(&configure, .{}))).accepted.session;
    try submitTestMessage(&storage, &tmp, "budget-stop-input", "budget-stop-input", session.slice(), "run");
    const model = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "target-item", .name = "bash", .encoded_call_id = "target-call", .decoded_call_id = "target-call", .encoded_arguments = "{\\\"cmd\\\":\\\"true\\\",\\\"description\\\":\\\"Budget target\\\"}", .decoded_arguments = "{\"cmd\":\"true\",\"description\":\"Budget target\"}" },
        .{ .item_id = "stop-item", .name = "stop_action", .encoded_call_id = "stop-call", .decoded_call_id = "stop-call", .encoded_arguments = "{\\\"action\\\":\\\"1\\\"}", .decoded_arguments = "{\"action\":\"1\"}" },
    };
    try settleCallsForTesting(&storage, &tmp, model, "budget-stop-calls", &calls);
    const target = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
    const source = (try replies.keep(storage.nextCoreWork(.{ .free_credit = .multiple, .mcp_open = true, .bash_open = false }))).?.action;
    try std.testing.expectEqual(action_domain.CoreTool.stop_action, source.tool);
    meter.start();
    const stopped = try replies.keep(storage.stopAction(source.binding, target, .{}));
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(stopped)).selected, std.meta.activeTag(stopped));
    try meter.stop(.stopAction);
}

fn toolTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    const session = try replies.keep(configureTestSessionAsk(storage, "budget-tools"));
    const parent = try replies.keep(configureTestSessionAsk(storage, "budget-tools-parent"));
    try store_testing.attach(storage, parent.slice(), session.slice());
    try submitTestMessage(storage, tmp, "budget-tools-input", "budget-tools-key", session.slice(), "run");
    const first = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    const arguments = "{\\\"description\\\":\\\"Disk usage\\\",\\\"cmd\\\":\\\"df -h\\\",\\\"timeout_ms\\\":null}";
    const decoded = "{\"description\":\"Disk usage\",\"cmd\":\"df -h\",\"timeout_ms\":null}";
    const calls = [_]TestingCall{
        .{ .item_id = "item-a", .name = "bash", .encoded_call_id = "call-a", .decoded_call_id = "call-a", .encoded_arguments = arguments, .decoded_arguments = decoded },
        .{ .item_id = "item-b", .name = "bash", .encoded_call_id = "call-b", .decoded_call_id = "call-b", .encoded_arguments = arguments, .decoded_arguments = decoded },
    };
    try settleCallsForTesting(storage, tmp, first, "budget-calls", &calls);
    try store_testing.drainPeerMail(storage);
    const allowed = try store_testing.queryU64(storage, "SELECT min(action_id) FROM action_operation", .{});
    const denied = try store_testing.queryU64(storage, "SELECT max(action_id) FROM action_operation", .{});
    meter.start();
    _ = try replies.keep(storage.actionArguments(session.slice(), allowed));
    try meter.stop(.actionContent);
    var action_read: @import("../action_read.zig").Read = undefined;
    meter.start();
    try storage.readAction(&.{ .session = session, .action_id = allowed }, &action_read);
    try meter.stop(.readAction);
    _ = replies.keep(&action_read);
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = allowed, .decision = .allow_once };
    try allow.key.set("budget-allow");
    try allow.session.set(parent.slice());
    meter.start();
    const target = (try storage.permissionTarget(&allow)).?;
    try std.testing.expectEqualStrings(session.slice(), target.source.?.slice());
    try meter.stop(.permissionTarget);
    meter.start();
    try std.testing.expect(replies.keep(storage.decidePermission(&allow, .{})) == .accepted);
    try meter.stop(.decidePermission);
    _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    meter.start();
    var input: ActionExecutionInput = undefined;
    const action = (try replies.keep(storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{}, &input))).?.permit.binding;
    try meter.stop(.admitBash);
    _ = replies.keep(&input);
    meter.start();
    try std.testing.expect((try replies.keep(storage.publishActionValue(input.sender_handle.slice(), "budget-value", "value"))) == .accepted);
    try meter.stop(.publishActionValue);
    meter.start();
    try storage.withActionDispatchHandoff(action, {}, Launch.run);
    try meter.stop(.withActionDispatchHandoff);
    meter.start();
    _ = try replies.keep(storage.messageAfterActionLaunch(action, 0));
    try meter.stop(.messageAfterActionLaunch);
    meter.start();
    try std.testing.expect(try replies.keep(storage.actionSupersededByStop(action)) == null);
    try meter.stop(.actionSupersededByStop);
    meter.start();
    try storage.revokeActionSender(action);
    try meter.stop(.revokeActionSender);
    meter.start();
    _ = try replies.keep(storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{}));
    try meter.stop(.settleActionAttempt);
    var background: @import("../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = allowed };
    try background.key.set("budget-background");

    meter.start();
    const selected_final = replies.keep(storage.backgroundAction(.{ .command = &background }, .{}));
    try std.testing.expect(selected_final == .accepted and selected_final.accepted.selection.kind == .final);
    try meter.stop(.backgroundAction);
    var deny: protocol.PermissionDecisionCommand = .{ .action_id = denied, .decision = .deny };
    try deny.key.set("budget-deny");
    try deny.session.set(session.slice());
    meter.start();
    try std.testing.expect(replies.keep(storage.declineForMessage(&deny, .{})) == .accepted);
    try meter.stop(.declineForMessage);
    meter.start();
    try std.testing.expect(!try replies.keep(storage.recoverOneUncertainAction(ActiveOperationFilter.empty())));
    try meter.stop(.recoverOneUncertainAction);

    var add_search: wire_request.ConfigureCommand = .{};
    try add_search.key.set("budget-add-search");
    try add_search.session.set(session.slice());
    add_search.configuration.tools = try .of(&.{ "bash", "web_search" });
    add_search.configuration.tools.state = .value;
    try std.testing.expect(try replies.keep(storage.configure(&add_search, .{})) == .accepted);
    const continuation = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    {
        var view: TestingPage = undefined;
        view.open(storage, continuation);
        defer view.close();
        meter.start();
        _ = replies.keep(try view.validateOutputsStep());
        try meter.stop(.validateHistoricalOutputsStep);
        while (!try replies.keep(view.validateOutputsStep())) {}
        var settings: HistoricalSettings = undefined;
        meter.start();
        try view.settings(&settings);
        try meter.stop(.readHistoricalSettings);
        _ = replies.keep(&settings);
        var tool: historical_domain.HistoricalTool = .{};
        meter.start();
        try std.testing.expect(try view.nextTool(&tool));
        try meter.stop(.readTools);
        _ = replies.keep(&tool);
        meter.start();
        try std.testing.expect(try view.nextProviderTool(&tool));
        try meter.stop(.readProviderTool);
        _ = replies.keep(&tool);
        _ = replies.keep(try view.coverage());
        const declared = ViewRounds.start(storage);
        try std.testing.expect(view.currentDeclaration() == null);
        try std.testing.expectEqual(@as(u16, 0), declared.taken().rounds);
        meter.start();
        var entry = (try view.nextEntry(0)).?;
        try meter.stop(.readHistoricalEntry);
        _ = replies.keep(entry);
        entry = (try nextTestingItem(&view, entry.position)).?;
        try std.testing.expectEqual(HistoricalEntryKind.provider_output, entry.kind);
        _ = replies.keep(entry);
        meter.start();
        _ = replies.keep(try view.openOutput(entry.position));
        _ = replies.keep(try view.nextOutputPart());
        try meter.stop(.readHistoricalParts);
        while (entry.kind != .tool_results) {
            entry = (try nextTestingItem(&view, entry.position)).?;
            _ = replies.keep(entry);
        }
        meter.start();
        _ = replies.keep((try view.nextToolResult()).?);
        try meter.stop(.readHistoricalToolResult);
        meter.start();
        const seal_read = try view.prefixSeal();
        try std.testing.expect(seal_read == null);
        _ = replies.keep(seal_read);
        try meter.stop(.readAttemptField);
        var turn_read: RoundMeter = .{ .storage = storage, .checked = meter.checked };
        turn_read.start();
        _ = try view.turnStart();
        try turn_read.stop(.readAttemptField);
        if (meter.checked) try std.testing.expectEqual(meter.measured.get(.readAttemptField).?, turn_read.measured.get(.readAttemptField).?);
        const seal: historical_domain.PrefixSeal = .{ .anchor = null, .admission_position = 1, .span_length = 0, .digest = @splat(0), .binding = @splat(0) };
        meter.start();
        try view.recordPrefixSeal(&seal);
        try meter.stop(.recordPrefixSeal);
    }
    meter.start();
    try std.testing.expect(try replies.keep(storage.settleModelAttemptFailurePrepared(continuation, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{}, null)));
    try meter.stop(.settleModelAttemptFailurePrepared);
    meter.start();
    try std.testing.expect(try replies.keep(storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, null)) == null);
    try meter.stop(.admitRetries);
    storage.testingLane().ready.distrust();
    storage.testingLane().survey.kept = .none;
    meter.start();
    _ = try replies.keep(storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true }));
    try meter.stop(.dispatchWork);
    meter.start();
    try std.testing.expect(!try replies.keep(storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty())));
    try meter.stop(.recoverOneExhaustedModelAttempt);

    meter.start();
    _ = try replies.keep(storage.inspectSessionForTesting(session.slice()));
    try meter.stop(.inspectSession);
    var activity: protocol.ActivityPage = .{};
    try activity.session.set(session.slice());
    meter.start();
    const rows = try replies.keep(store_core.activityPageForTesting(storage, activity));
    try meter.stop(.activityPage);
    meter.start();
    _ = try replies.keep(storage.openActivityBody(&.{ .session = session, .position = rows.items[0].position }));
    try meter.stop(.openActivityBody);
    meter.start();
    std.testing.allocator.free(try replies.keep(testingSessionReport(storage, tmp, session.slice(), 1024 * 1024)));
    try meter.stop(.readSessionReport);
    var used = std.atomic.Value(u64).init(0);
    meter.start();
    std.testing.allocator.free(try replies.keep(testingSessionList(storage, tmp, .{}, &used, 2)));
    try meter.stop(.readSessionList);
    meter.start();
    std.testing.allocator.free(try replies.keep(testingSessionList(storage, tmp, .{ .archive = .archived, .window = .{ .cursor = .head, .rows = 40 } }, &used, 3)));
    try meter.stop(.readArchivedWindow);
    const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
    _ = try replies.keep(configureTestSession(storage, "budget-changed"));
    meter.start();
    std.testing.allocator.free(try replies.keep(testingSessionList(storage, tmp, .{ .since = since }, &used, 4)));
    try meter.stop(.readChangedSessionList);
    meter.start();
    const binding = try replies.keep(storage.failedResponseBinding(session.slice(), continuation.operation_id, continuation.attempt_ordinal));
    try meter.stop(.failedResponseBinding);
    try std.testing.expectEqualDeep(continuation, binding);
    try std.testing.expect(try store_testing.deliverChildEnding(storage, continuation.turn_id, .{}));
    const cancel = try completeSessionStop("budget-tools-parent-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&cancel, .{}) == .accepted);
    try store_testing.drainPeerMail(storage);
}

fn compactedTurn(storage: *Store, tmp: *std.testing.TmpDir, meter: *RoundMeter, replies: *store_testing.ReplyDigest) !void {
    const session = try replies.keep(configureTestSession(storage, "budget-compacted"));
    var patch: wire_request.ConfigureCommand = .{};
    try patch.key.set("budget-heuristics");
    try patch.session.set(session.slice());
    patch.configuration.compaction_trigger.state = .value;
    try patch.configuration.compaction_trigger.value.set("1000");
    patch.configuration.output_reservation.state = .value;
    try patch.configuration.output_reservation.value.set("1");
    try std.testing.expect(try replies.keep(storage.configure(&patch, .{})) == .accepted);
    try submitTestMessage(storage, tmp, "budget-one", "budget-one", session.slice(), "original");
    const first = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-a", .name = "unknown", .encoded_call_id = "call-a", .decoded_call_id = "call-a", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTestingWithFaults(storage, tmp, first, "budget-usage", &calls, .{}, "{\"input_tokens\":99999,\"output_tokens\":1,\"details\":{\"input_tokens\":0}}");
    try submitTestMessage(storage, tmp, "budget-two", "budget-two", session.slice(), "later");
    const compaction = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    try std.testing.expectEqual(ModelOperationKind.compaction, try replies.keep(storage.modelOperationKind(compaction)));
    const FloorPreparation = @import("domain/history_floor.zig").Preparation;
    const floor_map = try @import("../os/pages.zig").Mapped(FloorPreparation).map();
    defer floor_map.unmap();
    floor_map.value.init(compaction.operation_id);
    defer floor_map.value.deinit();
    meter.start();
    try std.testing.expect(!try replies.keep(storage.advanceHistoryFloor(floor_map.value)));
    try meter.stop(.advanceHistoryFloor);
    while (!try replies.keep(storage.advanceHistoryFloor(floor_map.value))) {}
    try std.testing.expect(floor_map.value.prepared != null);
    try settleCompactionForTesting(storage, tmp, compaction, &.{.compaction});
    const successor = (try replies.keep(storage.admitNextModelAttempt(.{}))).?.permit.binding;
    var view: TestingPage = undefined;
    view.open(storage, successor);
    defer view.close();
    while (!try replies.keep(view.validateOutputsStep())) {}
    const rounds = ViewRounds.start(storage);
    try std.testing.expect((try replies.keep(view.coverage())).anchor != null);
    try std.testing.expectEqual(@as(u16, 0), rounds.taken().rounds);
}

fn openCrashStore(storage: *mt.Store, tmp: *std.testing.TmpDir, converted: bool) !void {
    if (!converted) return mt.openLive(storage, tmp);
    if (!try mt.available()) return error.SkipZigTest;
    try @import("history.zig").openBeforeMail(&.{ .engine = .mysql }, storage, tmp);
}

fn sh2_store_mysql_live_a_connection_lost_around(converted: bool) !void {
    for ([_]Drop{ .before_commit, .after_commit }) |drop| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: mt.Store = undefined;
        try openCrashStore(&storage, &tmp, converted);
        defer storage.close() catch {};
        const state = storage.testingLane().engineOf().mysql.state;
        const old_connection = state.connection_id;
        const got = try mt.commitLosing(&storage, drop);
        const rows_saved = try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{got.id});
        switch (drop) {
            .before_commit => {
                try std.testing.expectEqual(@as(?anyerror, error.StoreConnectionLost), state.failure);
                try std.testing.expectError(error.CanonicalRollbackFailed, got.result);
                try std.testing.expectEqual(@as(u64, 0), rows_saved);
            },
            .after_commit => {
                try got.result;
                try std.testing.expectEqual(@as(u64, 1), rows_saved);
            },
            .none, .next_pass, .after_commit_answer => unreachable,
        }
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
        try std.testing.expect(state.connection_id != old_connection);
        var second: mt.Store = undefined;
        try std.testing.expectError(error.StoreLocked, if (converted) @import("history.zig").reopen(&.{ .engine = .mysql }, &second, &tmp, std.testing.io) else testing.openMysql(&second, &tmp, std.testing.io, .{}));
        if (drop == .after_commit) {
            try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
            try std.testing.expect(!storage.isFenced());
        }
    }
}

fn sh2_store_mysql_live_a_reconnect_onto_a(converted: bool) !void {
    if (!try mt.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch {};
    const old = old: {
        mt.mutex.lockUncancelable(std.testing.io);
        defer mt.mutex.unlock(std.testing.io);
        _ = try mt.connection();
        const old = try mt.globalValue("innodb_flush_log_at_trx_commit");
        try mt.setGlobal("innodb_flush_log_at_trx_commit", "2");
        break :old old;
    };
    defer {
        mt.mutex.lockUncancelable(std.testing.io);
        defer mt.mutex.unlock(std.testing.io);
        mt.setGlobal("innodb_flush_log_at_trx_commit", old.slice()) catch @panic("cannot restore innodb_flush_log_at_trx_commit");
    }
    const got = try mt.commitLosing(&storage, .after_commit);
    try std.testing.expectEqual(@as(?anyerror, error.CommitOutcomeUnknown), engineOf(storage.testingLane()).mysql.state.failure);
    try std.testing.expectError(error.CanonicalRollbackFailed, got.result);
    try std.testing.expectEqual(@as(u64, 0), engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects);
}

fn sh2_store_mysql_live_a_reconnect_never_ends(converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch {};
    var other_tmp = std.testing.tmpDir(.{});
    defer other_tmp.cleanup();
    var other: mt.Store = undefined;
    try mt.openLive(&other, &other_tmp);
    defer other.close() catch {};
    engineOf(storage.testingLane()).mysql.state.connection_id = engineOf(other.testingLane()).mysql.state.connection_id;
    const got = try mt.commitLosing(&storage, .after_commit);
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&other, mt.live_noop, .{}));
    try std.testing.expect(!other.isFenced());
    const rows_saved = try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{got.id});
    if (got.result) |_| {
        try std.testing.expectEqual(@as(u64, 1), rows_saved);
    } else |err| {
        try std.testing.expectEqual(@as(?anyerror, error.CommitOutcomeUnknown), engineOf(storage.testingLane()).mysql.state.failure);
        try std.testing.expectEqual(error.CanonicalRollbackFailed, err);
    }
}

fn sh2_store_mysql_live_a_commit_and_the(converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch unreachable;
    const mysql = &storage.testingLane().engineOf().mysql;
    const state = mysql.state;
    try mysql.control(.begin);
    _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = 9000400, .digest = protocol.contentDigest("commit-then-read") });
    const seq = state.commit_seq;
    const queries = state.connection.queries;
    try std.testing.expectEqual(@as(u64, 1), try mt.commitThenCount(&storage, 9000400));
    try std.testing.expectEqual(queries + 1, state.connection.queries);
    try std.testing.expectEqual(seq + 1, state.commit_seq);
    try std.testing.expect(!mysql.inTransaction());
    try std.testing.expectEqual(state.commit_seq, try mt.queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
    try mysql.control(.begin);
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
    try mysql.control(.commit);
    try std.testing.expectEqual(seq + 2, state.commit_seq);
    try std.testing.expect(!storage.isFenced());
}

fn sh2_store_mysql_live_a_connection_lost_after(converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch {};
    const mysql = &storage.testingLane().engineOf().mysql;
    const state = mysql.state;
    state.armed = true;
    try mysql.control(.begin);
    _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = 9000410, .digest = protocol.contentDigest("lost-after-commit") });
    const seq = state.commit_seq;
    try mysql.queueCommit();
    try mysql.bind(mt.live_count, &.{ .id = 9000410 }, 0);
    try mysql.startPass();
    try std.testing.expectEqual(seq + 1, state.commit_seq);
    state.connection.disconnect();
    try std.testing.expectError(error.FailedAfterCommit, mt.countAfterCommit(&storage));
    try std.testing.expect(!mysql.defersFence());
    try std.testing.expect(!mysql.recover());
    try std.testing.expect(!mysql.rewinds());
    try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{@as(u64, 9000410)}));
    try std.testing.expectEqual(seq + 1, try mt.queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
}

fn sh2_store_mysql_live_a_commit_lost_with(converted: bool) !void {
    const Case = struct { drop: Drop, armed: bool };
    for ([_]Case{
        .{ .drop = .before_commit, .armed = false },
        .{ .drop = .before_commit, .armed = true },
        .{ .drop = .after_commit, .armed = false },
        .{ .drop = .after_commit, .armed = true },
    }, 0..) |case, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: mt.Store = undefined;
        try openCrashStore(&storage, &tmp, converted);
        defer storage.close() catch {};
        const mysql = &storage.testingLane().engineOf().mysql;
        const state = mysql.state;
        const id: u64 = 9000420 + index;
        state.armed = case.armed;
        try mysql.control(.begin);
        _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = id, .digest = protocol.contentDigest("lost with reads") });
        const seq = state.commit_seq;
        state.testing_drop = case.drop;
        const got = mt.commitThenCount(&storage, id);
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
        switch (case.drop) {
            .before_commit => {
                try std.testing.expectError(error.StoreConnectionLost, got);
                try std.testing.expectEqual(seq, state.commit_seq);
                try std.testing.expectEqual(@as(u64, 0), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
                try std.testing.expectEqual(case.armed, mysql.defersFence());
                try std.testing.expectEqual(case.armed, mysql.recover());
                if (!case.armed) continue;
                try mysql.control(.begin);
                _ = try mt.liveWrite(&storage, mt.live_insert, .{ .id = id, .digest = protocol.contentDigest("lost with reads") });
                try std.testing.expectEqual(@as(u64, 1), try mt.commitThenCount(&storage, id));
            },
            .after_commit => {
                try std.testing.expectEqual(@as(u64, 1), try got);
                try std.testing.expect(!mysql.defersFence());
                try std.testing.expect(!mysql.recover());
            },
            .none, .next_pass, .after_commit_answer => unreachable,
        }
        try std.testing.expectEqual(seq + 1, state.commit_seq);
        try std.testing.expectEqual(seq + 1, try mt.queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
        try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
        try std.testing.expect(!mysql.inTransaction());
        try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
        try std.testing.expect(!storage.isFenced());
    }
}

fn sh2_store_mysql_live_a_write_whose_connection(converted: bool) !void {
    for ([_]Drop{ .next_pass, .before_commit }) |drop| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: mt.Store = undefined;
        try openCrashStore(&storage, &tmp, converted);
        defer storage.close() catch {};
        const state = storage.testingLane().engineOf().mysql.state;
        const id: u64 = 9000100;
        state.testing_drop = drop;
        try storage.queue().write(mt.insertHeld, storage.testingLane(), .{id});
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
        try storage.queue().write(mt.insertHeld, storage.testingLane(), .{id + 1});
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
    }
}

fn sh2_store_mysql_live_a_batch_that_loses(converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch {};
    const state = storage.testingLane().engineOf().mysql.state;
    const Writer = struct {
        result: anyerror!void = {},
        fn write(self: *@This(), s: *mt.Store, id: u64) void {
            self.result = s.queue().write(mt.insertHeld, s.testingLane(), .{id});
        }
    };
    storage.queue().borrow();
    var writers: [2]Writer = .{ .{}, .{} };
    var threads: [2]std.Thread = undefined;
    for (&threads, &writers, 0..) |*thread, *writer, index| {
        thread.* = try std.Thread.spawn(.{}, Writer.write, .{ writer, &storage, 9000300 + index });
        @import("queue.zig").waitQueued(storage.queue(), index + 1);
    }
    state.testing_drop = .next_pass;
    storage.queue().release();
    for (threads) |thread| thread.join();
    for (writers) |writer| try writer.result;
    try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
    try std.testing.expect(!storage.isFenced());
    try std.testing.expectEqual(@as(u64, 2), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id IN (9000300,9000301)", .{}));
}

fn sh2_store_mysql_live_a_write_that_loses(converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try openCrashStore(&storage, &tmp, converted);
    defer storage.close() catch {};
    const state = storage.testingLane().engineOf().mysql.state;
    state.testing_drop_armed = true;
    try std.testing.expectEqual(@as(usize, 0), (try storage.redoLost()).count());
    const Twice = struct {
        fn held(lane: *store_core.Lane, id: u64) !void {
            const mysql = engineOf(lane).mysql.state;
            if (!mysql.armed) mysql.testing_drop = .next_pass;
            return mt.insertHeld(lane, id);
        }
    };
    if (storage.queue().write(Twice.held, storage.testingLane(), .{9000200})) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(!storage.isFenced());
    try std.testing.expect(storage.redoPending());
    try std.testing.expect(storage.testingLane().redoPending());
    try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
    const lost = try storage.redoLost();
    try std.testing.expectEqual(@as(usize, 1), lost.count());
    try std.testing.expect(lost.isSet(storage.testingLane().index));
    try std.testing.expect(!storage.redoPending());
    try std.testing.expect(!storage.testingLane().redoPending());
    try std.testing.expectEqual(@as(usize, 0), (try storage.redoLost()).count());
    try std.testing.expectEqual(@as(u64, 2), state.testing_shape.reconnects);
    state.testing_drop_armed = false;
    try std.testing.expectEqual(@as(u64, 0), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{@as(u64, 9000200)}));
    try storage.queue().write(mt.insertHeld, storage.testingLane(), .{9000200});
    try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{@as(u64, 9000200)}));
}

fn sh2_store_mysql_live_a_survey_lost_after(converted: bool) !void {
    try surveyLostAfter(converted, 1);
    if (!converted and store_core.compiled_lanes > 1) try surveyLostAfter(false, store_core.compiled_lanes);
}

fn surveyLostAfter(converted: bool, lanes: u8) !void {
    for ([_]bool{ false, true }, 0..) |grouped, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: mt.Store = undefined;
        if (lanes == 1) try openCrashStore(&storage, &tmp, converted) else {
            if (!try mt.available()) return error.SkipZigTest;
            try testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = lanes });
        }
        defer storage.close() catch {};
        const state = storage.testingLane().engineOf().mysql.state;
        const id: u64 = 9000700 + index;
        const multi = storage.lanes().len > 1;
        _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
        if (grouped) {
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            try storage.queue().write(mt.insertHeld, storage.testingLane(), .{id});
            try std.testing.expect(engineOf(storage.testingLane()).mysql.inTransaction());
            state.testing_drop = .after_commit_answer;
            if (multi) try storage.closePass(.idle) else try std.testing.expectError(error.StoreFenced, storage.closePass(.idle));
        } else {
            state.testing_drop = .after_commit_answer;
            if (multi) {
                try storage.queue().write(mt.insertHeld, storage.testingLane(), .{id});
                try storage.closePass(.idle);
            } else if (storage.queue().write(mt.insertHeld, storage.testingLane(), .{id})) |_| return error.TestUnexpectedResult else |_| {}
        }
        if (multi) {
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect(!storage.redoPending());
            try std.testing.expectEqual(@as(?anyerror, null), state.failure);
            try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
            try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
            try storage.queue().write(mt.insertHeld, storage.testingLane(), .{id + 10});
            try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id + 10}));
        } else {
            try std.testing.expect(storage.isFenced());
            try std.testing.expect(!storage.redoPending());
            try std.testing.expectEqual(@as(?anyerror, error.FailedAfterCommit), state.failure);
            try std.testing.expectEqual(@as(u64, 0), state.testing_shape.reconnects);
            try std.testing.expectEqual(@as(u64, 1), try mt.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{id}));
        }
    }
}

fn sh27_store_mysql_live_get_lock_excludes_a() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    var second: mt.Store = undefined;
    try std.testing.expectError(error.StoreLocked, testing.openMysql(&second, &tmp, std.testing.io, .{}));
    try std.testing.expectEqual(@as(u64, 1), try mt.liveWrite(&storage, mt.live_noop, .{}));
    try std.testing.expect(!storage.isFenced());
}

fn sh27_store_mysql_live_epoch_backup_fence_works() !void {
    try mt.liveBackupFence("epoch");
}

fn sh27_store_mysql_live_commit_sequence_backup_fence() !void {
    try mt.liveBackupFence("commit_seq");
}

fn sh115_a_transition_s_commit_failure_saves_nothing(case: *store_testing.Case, converted: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    if (converted) try @import("history.zig").openBeforeMail(case, &storage, &tmp) else try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "transition-refused-commit");
    const before: TestingDatingState = try .of(&storage);
    store_testing.failCommits(&storage, true);
    const result = transition.apply(storage.testingLane(), TestingDating, .{ .session = session.slice(), .revision = 1, .finish = .commit }, .{});
    store_testing.failCommits(&storage, false);
    try std.testing.expectError(error.SqliteExecFailed, result);
    try std.testing.expectEqual(before, try TestingDatingState.of(&storage));
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
}

const cardinality_one = rsql.Read(.{
    .sql = "SELECT next_position FROM session_state",
    .Args = struct {},
    .Row = struct { next_position: u64 },
    .cardinality = .one,
});
const cardinality_optional = rsql.Read(.{
    .sql = "SELECT next_position FROM session_state",
    .Args = struct {},
    .Row = struct { next_position: u64 },
    .cardinality = .optional,
});
const cardinality_at_most = rsql.Read(.{
    .sql = "SELECT next_position FROM session_state",
    .Args = struct {},
    .Row = struct { next_position: u64 },
    .cardinality = .{ .at_most = 2 },
});
const cardinality_at_most_one = rsql.Read(.{
    .sql = "SELECT next_position FROM session_state",
    .Args = struct {},
    .Row = struct { next_position: u64 },
    .cardinality = .{ .at_most = 1 },
});
const cardinality_each = rsql.Read(.{
    .sql = "SELECT next_position FROM session_state",
    .Args = struct {},
    .Row = struct { next_position: u64 },
    .cardinality = .each,
});

fn runCardinalityRead(storage: *Store, comptime S: type, destination: *S.Result) !void {
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var a: store_access.Access(.read, error{}) = .open(&entry);
    defer a.deinit();
    a.read(S, .{}, destination);
    try a.run();
}

const CardinalityVisitor = struct {
    visited: u64 = 0,

    pub fn visit(self: *CardinalityVisitor, _: *const cardinality_each.Row) bool {
        self.visited += 1;
        return true;
    }
};

fn sh116_a_read_answers_the_rows_its_cardinality_names(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var one: cardinality_one.Result = undefined;
    var optional: cardinality_optional.Result = undefined;
    var at_most: cardinality_at_most.Result = undefined;
    var at_most_one: cardinality_at_most_one.Result = undefined;
    var visitor: CardinalityVisitor = .{};
    try std.testing.expectError(error.CorruptStore, runCardinalityRead(&storage, cardinality_one, &one));
    try runCardinalityRead(&storage, cardinality_optional, &optional);
    try std.testing.expectEqual(@as(?cardinality_optional.Row, null), optional);
    try runCardinalityRead(&storage, cardinality_at_most, &at_most);
    try std.testing.expectEqual(@as(usize, 0), at_most.len);
    {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var a: store_access.Access(.read, error{}) = .open(&entry);
        defer a.deinit();
        a.readEach(cardinality_each, .{}, 1, &visitor);
        try a.run();
    }
    try std.testing.expectEqual(@as(u64, 0), visitor.visited);
    _ = try configureTestSession(&storage, "cardinality-one");
    try runCardinalityRead(&storage, cardinality_one, &one);
    try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{}), one.next_position);
    try runCardinalityRead(&storage, cardinality_optional, &optional);
    try std.testing.expect(optional != null);
    try runCardinalityRead(&storage, cardinality_at_most, &at_most);
    try std.testing.expectEqual(@as(usize, 1), at_most.len);
    _ = try configureTestSession(&storage, "cardinality-two");
    try std.testing.expectError(error.CorruptStore, runCardinalityRead(&storage, cardinality_one, &one));
    try std.testing.expectError(error.CorruptStore, runCardinalityRead(&storage, cardinality_optional, &optional));
    try std.testing.expectError(error.CorruptStore, runCardinalityRead(&storage, cardinality_at_most_one, &at_most_one));
    try runCardinalityRead(&storage, cardinality_at_most, &at_most);
    try std.testing.expectEqual(@as(usize, 2), at_most.len);
    visitor = .{};
    {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var a: store_access.Access(.read, error{}) = .open(&entry);
        defer a.deinit();
        a.readEach(cardinality_each, .{}, 1, &visitor);
        try a.run();
    }
    try std.testing.expectEqual(@as(u64, 1), visitor.visited);
    try std.testing.expect(!storage.isFenced());
}

test "SH-115 a transition saves nothing it queued when its commit fails" {
    var case: store_testing.Case = .{ .engine = .sqlite };
    try sh115_a_transition_s_commit_failure_saves_nothing(&case, false);
    try sh115_a_transition_s_commit_failure_saves_nothing(&case, true);
}

test "SH-116 a read answers the rows its cardinality names and nothing else" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh116_a_read_answers_the_rows_its_cardinality_names(case);
        }
    }.run);
}

test "SH-103 a transition saves all it queued when it commits and nothing otherwise" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh103_a_transition_s_commit_lands_its_writes(case);
            try sh103_a_transition_that_ends_done_leaves_nothing(case);
            try sh103_a_transition_s_declined_guard_answers_declined(case);
            try sh103_a_transition_s_failure_hook_runs_when(case);
            try sh103_a_transition_s_guard_that_it_does(case);
        }
    }.run);
}

fn sh206_a_key_list_read_answers_each_listed_key_that_has_a_row(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const first = try configureTestSession(&storage, "keyed-first");
    const second = try configureTestSession(&storage, "keyed-second");
    var json: [128]u8 = undefined;
    const keys = try std.fmt.bufPrint(&json, "[[7,\"{s}\"],[5,\"nosuch\"],[3,\"{s}\"]]", .{ second.slice(), first.slice() });
    const both = try transition.apply(storage.testingLane(), TestingKeyed, .{ .keys = keys }, .{});
    try std.testing.expectEqual(@as(u16, 2), both.len);
    try std.testing.expectEqual(@as(u64, 3), both.items[0].id);
    try std.testing.expectEqual(@as(u64, 7), both.items[1].id);
    try std.testing.expectEqual((try transition.apply(storage.testingLane(), TestingKeyed, .{ .keys = "[]" }, .{})).len, 0);
}

test "SH-206 a key-list read answers each listed key that has a row, in one statement, on every engine" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh206_a_key_list_read_answers_each_listed_key_that_has_a_row(case);
        }
    }.run);
}

test "SH-205 plan members take positions and identities in order only when proceeding" {
    try store_testing.forEachEngine(planDatingAnswers);
}

test "SH-205 plan publishes nothing when the server loses the keyed read" {
    try store_testing.forEachEngine(planLostRead);
}

test "SH-205 plan fits the Store scratch reservation" {
    const Model = @import("domain/model_admission.zig").AdmitModel;
    const Admission = transition.Plan(Model);
    try std.testing.expectEqual(104, @sizeOf(Model.Context));
    try std.testing.expectEqual(7792, @sizeOf(Admission));
    try std.testing.expectEqual(10448, Admission.groupBytes(2));
    try std.testing.expectEqual(83486, Admission.groupBytes(transition.cohort_max));
    try std.testing.expectEqual(6768, @sizeOf(transition.Plan(action_domain.AdmitNextBash)));
    try std.testing.expectEqual(2320, @sizeOf(transition.Plan(TestingCohortDating)));
}

test "SH-205 plan allocates only the selected width before reading and falls back to one on allocation failure" {
    try store_testing.forEachEngine(struct {
        const T = TestingCohortDating;
        const Group = transition.Plan(T);
        const Probe = struct {
            memory: std.testing.FailingAllocator,
            width: usize,
            reads: usize = 0,

            fn afterRead(context: *anyopaque, inputs: []const T.Input) !void {
                const probe: *@This() = @ptrCast(@alignCast(context));
                probe.reads += 1;
                try std.testing.expectEqual(probe.width, inputs.len);
                const bytes = if (probe.width == 1) 0 else Group.groupBytes(probe.width);
                try std.testing.expectEqual(bytes, probe.memory.allocated_bytes);
                try std.testing.expectEqual(0, probe.memory.freed_bytes);
            }
        };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var seed: PlanSnapshot = undefined;
            try seed.open(case, transition.cohort_max);
            defer seed.close();
            var inputs: [transition.cohort_max]T.Input = undefined;
            for (&inputs, seed.sessions[0..inputs.len]) |*in, session| in.* = .{ .session = session };
            for (0..inputs.len + 1) |n| {
                const fail = n == 0;
                const requested = if (fail) inputs.len else n;
                var probe: Probe = .{
                    .memory = .init(std.testing.allocator, .{ .fail_index = if (fail or n == 1) 0 else 1 }),
                    .width = if (fail) 1 else n,
                };
                var answers: [inputs.len]Group.Answer = @splat(.{ .verdict = .gone });
                const selected = try transition.applyGroup(seed.storage.testingLane(), T, inputs[0..requested], &answers, .{
                    .allocator = probe.memory.allocator(),
                    .testing = .{ .context = &probe, .afterRead = Probe.afterRead },
                });
                try std.testing.expectEqual(1, probe.reads);
                try std.testing.expectEqual(probe.width, selected.len);
                try std.testing.expectEqual(fail, probe.memory.has_induced_failure);
                try std.testing.expectEqual(probe.memory.allocated_bytes, probe.memory.freed_bytes);
                for (answers[0..probe.width], inputs[0..probe.width]) |answer, in| {
                    try std.testing.expect(answer.verdict == .committed);
                    try std.testing.expectEqual(in.session, answer.effect.?.session);
                }
                for (answers[probe.width..]) |answer| try std.testing.expect(answer.verdict == .gone);
            }
        }
    }.run);
}

test "a failure after each Store acquisition returns its error and permits immediate reuse of the same database" {
    try store_testing.forEachEngine(struct {
        fn run(case: *const store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            for (std.enums.values(store_core.OpenOptions.Acquisition)) |stage| {
                try std.testing.expectError(error.InjectedOpenFailure, store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .fail_after = stage }));
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try std.testing.expect(storage.hostTools().set_id != 0);
                try std.testing.expectEqual(storage.kind(), std.meta.activeTag(try storage.diagnostic()));
            }
        }
    }.run);
}

test "survey tails keep their handed heads and declarations when the second lane finishes and resets first" {
    const Tail = struct {
        tmp: std.testing.TmpDir,
        storage: Store,
        entry: store_core.Entry,
        pass: store_core.SurveyPass,
        declaration: []u8,
        id: change_ring.Id,

        fn prepare(self: *@This(), key: []const u8, message: bool) !void {
            self.tmp = std.testing.tmpDir(.{});
            errdefer self.tmp.cleanup();
            const storage = &self.storage;
            try store_testing.testingSqliteStore(storage, &self.tmp, std.testing.io);
            errdefer storage.close() catch unreachable;
            const session = try configureTestSession(storage, key);
            self.id = session.slice()[0..change_ring.id_bytes].*;
            if (message) try submitTestMessage(storage, &self.tmp, "body", "message", &self.id, "hello");
            _ = try storage.dispatchWork(false, .fromFree(1, true));
            var heads: [1]?@import("../session_state.zig").State = undefined;
            try store_core.deriveHeadsForTesting(storage, &.{self.id}, &heads);
            self.entry = try store_core.enter(storage.testingLane(), .none);
            errdefer self.entry.release();
            const lane = self.entry.lane;
            lane.resetDeclarations();
            self.declaration = try lane.declarationArena().dupe(u8, key);
            var committed: rsql.HeadsRead = .{};
            committed.record(&self.id, .{ .state = heads[0].?, .provider = @import("../provider_route.zig").nameOf(.codex), .importing = false, .handed = .{} });
            lane.touchedForTesting().add(.{ .session = self.id, .workspace = 1, .moved = true });
            lane.ready.set.clear();
            self.pass.prepare(lane, &committed, @as(?*store_access.Unfollowed, null));
        }

        fn finish(self: *@This(), message: bool) !void {
            try std.testing.expect(self.pass.queued == .sessions);
            try std.testing.expect(self.pass.queued.sessions.reading == &self.entry.lane.reading);
            const tail = self.pass.tail().?;
            try std.testing.expect(tail.step(tail.context));
            self.pass.complete(false, @as(?*store_access.Unfollowed, null));
            const pick = self.entry.lane.ready.set.pickModel(.message, .full);
            try std.testing.expectEqual(message, pick != null);
            if (pick) |found| try std.testing.expectEqual(self.id, found.session);
        }

        fn deinit(self: *@This()) void {
            self.pass.deinit();
            self.entry.release();
            self.storage.close() catch unreachable;
            self.tmp.cleanup();
        }
    };
    var first: Tail = undefined;
    try first.prepare("first", true);
    defer first.deinit();
    var second: Tail = undefined;
    try second.prepare("second", false);
    defer second.deinit();
    try second.finish(false);
    try std.testing.expectEqualStrings("second", second.declaration);
    second.entry.lane.resetDeclarations();
    _ = try second.entry.lane.declarationArena().dupe(u8, "reused");
    try first.finish(true);
    try std.testing.expectEqualStrings("first", first.declaration);
}

test "loop reads suspend before delivering historical settings, entries, activity and core work" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "suspend-config");
            try submitTestMessage(&storage, &tmp, "suspend-file", "suspend-message", session.slice(), "hello");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            defer _ = transition.Delay.stop();
            var settings: HistoricalSettings = undefined;
            transition.Delay.watch(transition.Run(historical_domain.SettingsQuery));
            try view.settings(&settings);
            try std.testing.expect(transition.Delay.stop() >= 3);
            transition.Delay.watch(transition.Run(historical_domain.EntryQuery));
            const message = (try view.nextEntry(0)).?;
            try std.testing.expect(transition.Delay.stop() >= 3);
            try std.testing.expect(message.position > 0);
            var activity: protocol.ActivityPage = .{};
            try activity.session.set(session.slice());
            var page: protocol.ActivityFacts = undefined;
            transition.Delay.watch(transition.Run(reads_domain.ActivityQuery));
            try storage.activityPage(&activity, &page);
            try std.testing.expect(transition.Delay.stop() >= 9);
            try std.testing.expect(page.count != 0);
            storage.testingLane().ready.distrust();
            transition.Delay.watch(transition.Run(store_core.PickWork(.core)));
            try std.testing.expect(try storage.nextCoreWork(.fromFree(1, true)) == null);
            try std.testing.expect(transition.Delay.stop() >= 3);
        }
    }.run);
}

test "a write batch that cannot fit retries alone without sending a partial pass" {
    try store_testing.forEachEngine(struct {
        const T = TestingCohortDating;
        const Probe = struct {
            storage: *Store,
            limit: usize,
            before: u64 = 0,
            widths: [2]usize = @splat(0),
            count: usize = 0,

            fn afterRead(context: *anyopaque, inputs: []const T.Input) !void {
                const probe: *@This() = @ptrCast(@alignCast(context));
                const connection = &engineOf(probe.storage.testingLane()).mysql.state.connection;
                probe.widths[probe.count] = inputs.len;
                probe.count += 1;
                if (inputs.len > 1) {
                    probe.before = probe.storage.testingAccessPasses().*;
                    connection.batch_limit = 1200;
                } else {
                    connection.batch_limit = probe.limit;
                    try std.testing.expectEqual(probe.before + 1, probe.storage.testingAccessPasses().*);
                }
            }
        };

        fn run(case: *store_testing.Case) !void {
            if (case.engine != .mysql or case.rerun) return;
            var seed: PlanSnapshot = undefined;
            try seed.open(case, 3);
            defer seed.close();
            const connection = &engineOf(seed.storage.testingLane()).mysql.state.connection;
            var probe: Probe = .{ .storage = &seed.storage, .limit = connection.batch_limit };
            defer connection.batch_limit = probe.limit;
            var inputs: [3]T.Input = undefined;
            for (&inputs, seed.sessions[0..3]) |*input, session| input.* = .{ .session = session };
            var answers: [3]transition.Plan(T).Answer = @splat(.{ .verdict = .gone });
            const selected = try transition.applyGroup(seed.storage.testingLane(), T, &inputs, &answers, .{
                .testing = .{ .context = &probe, .afterRead = Probe.afterRead },
            });
            try std.testing.expectEqualSlices(usize, &.{ 3, 1 }, probe.widths[0..probe.count]);
            try std.testing.expectEqualSlices(usize, &.{0}, selected.slice());
            try std.testing.expect(answers[0].verdict == .committed);
            try std.testing.expect(answers[1].verdict == .gone and answers[2].verdict == .gone);
        }
    }.run);
}

test "SH-205 plan retries alone and a persistent failure leaves the next group at full width" {
    try store_testing.forEachEngine(planRetries);
}

test "SH-205 plan count miss in a held MySQL group redoes earlier writes and the plan alone" {
    try store_testing.forEachEngine(planHeldRollback);
}

test "SH-204 a plan's held writes in an open MySQL group carry the dispatch survey, and the kept answer matches a fresh read" {
    try store_testing.forEachEngine(planHeldWritesCarryTheSurvey);
}

test "SH-204 an outside read that settles an open MySQL group rides its COMMIT and sees the committed writes" {
    try store_testing.forEachEngine(outsideReadRidesTheSettleCommit);
}

test "SH-205 plan oracle compares all ordered pairs, triples and boundary widths with serial execution" {
    try store_testing.forEachEngine(planOracle);
}

test "SH-205 widths one and sixteen fit the scalar read, write and commit trips" {
    try store_testing.forEachEngine(planTrips);
}

test "SH-205 plan members intern content once per set and reuse rows the lookup found" {
    try store_testing.forEachEngine(planInterning);
}

test "SH-205 plan skips a repeated Session and answers the later member in place" {
    try store_testing.forEachEngine(planDeferred);
}

test "SH-5 concurrent commands derive distinct ranks; a reused SQLite savepoint keeps earlier writes, and a MySQL Access that sent writes in a group rolls the group back" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.engine == .mysql and !case.rerun) try sh5_store_mysql_live_joined_access_rolls_back_its_group();
            if (case.engine == .sqlite) try sh5_store_sqlite_reused_savepoint_nests_its(case);
            try sh5_session_pin_concurrent_commands_derive_distinct_ranks(case);
        }
    }.run);
}

test "SH-104 every value a statement binds reads back equal" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh104_model_fact_effort_masks_are_format_defined(case);
            if (case.engine == .mysql and !case.rerun) try sh104_every_args_type_round_trips_through_a();
            if (case.engine == .mysql and !case.rerun) try sh104_optional_args_round_trip_as_null_and();
            if (case.engine == .mysql and !case.rerun) try sh104_text_literals_compare_binary_and_without_padding();
        }
    }.run);
}

test "SH-105 a write commits only when it changes the rows its caller states, and its guard and visitor storage hold" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh105_a_counted_write_commits_only_when_it(case);
            if (case.engine == .mysql and !case.rerun) try sh105_store_mysql_live_client_found_rows_counts();
            if (case.engine == .mysql and !case.rerun) try sh105_store_mysql_live_first_access_guard_survives();
        }
    }.run);
    try sh105_an_each_visitor_supplies_storage_for_a();
}

test "SH-106 a pass steps what was queued in rounds of its mode's size, and fills a destination only when it steps it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh105_a_queued_read_s_destination_holds_poison(case);
            try sh105_a_queued_readinto_s_found_is_pending(case);
            try sh105_a_transition_s_round_names_the_failed(case);
            try sh106_a_transition_with_a_wide_pass_steps(case);
            try sh106_a_step_sees_its_transaction_open_once(case);
            try sh106_a_transition_s_paged_round_runs_again(case);
            try sh106_a_transition_s_follow_reads_ride_its(case);
            try sh106_a_transition_s_rounds_before_begin_read(case);
            try sh106_a_success_settlement_sends_its_rows_in_declared_rounds(case);
        }
    }.run);
}

test "SH-107 content reads back the bytes written, at every size and offset" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh107_buffered_payload_boundaries_and_streamed_payloads_preserve(case);
            try sh107_a_content_sink_opens_only_on_a(case);
            try sh107_multiwindow_content_import_and_deduplication_preserve_all(case);
            try sh107_large_raw_content_opens_without_materializing_its(case);
        }
    }.run);
}

test "SH-189 a byte read of content a database team deleted answers ContentNotFound and leaves the Store serving" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh189_a_byte_read_of_deleted_content_answers_not_found(case);
        }
    }.run);
}

test "SH-108 every row a write dates carries its transaction's one second" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh108_every_round_of_a_write_access_dates(case);
        }
    }.run);
}

fn sh200_a_transaction_counts_the_bytes_it_sent(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const length = 4096;
    var payloads: [2][length]u8 = undefined;
    for (&payloads, 0..) |*payload, which| for (payload, 0..) |*byte, index| {
        byte.* = @intCast((index * 7 + which * 101) % 251);
    };
    const Importing = struct {
        pub const Guards = error{};
        lane: *store_core.Lane,
        payloads: [2][]const u8,
        values: [2]content_domain.Import,
        sent: [3]u64 = @splat(0),

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            b.sent[ran] = engineOf(b.lane).groupBytes();
            if (ran == b.payloads.len) return .commit;
            _ = try content_domain.singleChunk(r, &b.values[ran], b.payloads[ran]);
            return .round;
        }
    };
    var importing: Importing = .{
        .lane = storage.testingLane(),
        .payloads = .{ &payloads[0], &payloads[1] },
        .values = .{ .ofBytes(&payloads[0], false), .ofBytes(&payloads[1], false) },
    };
    {
        const entry = try store_core.enter(importing.lane, .none);
        defer entry.release();
        try TestingScript(Importing).run(&entry, &importing);
    }
    if (case.engine == .sqlite) {
        try std.testing.expectEqual([3]u64{ 0, 0, 0 }, importing.sent);
        return;
    }
    try std.testing.expectEqual(@as(u64, 0), importing.sent[0]);
    try std.testing.expect(importing.sent[1] >= 2 * length);
    try std.testing.expect(importing.sent[2] >= importing.sent[1] + 2 * length);
    try std.testing.expect(importing.sent[2] < write_batch.group_bytes_cap);
    try std.testing.expectEqual(@as(u64, 0), engineOf(storage.testingLane()).groupBytes());
    try std.testing.expect(!storage.isFenced());
}

test "SH-200 a transaction counts the statement bytes it has sent, and counts from zero again after its COMMIT" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh200_a_transaction_counts_the_bytes_it_sent(case);
        }
    }.run);
}

fn configureInPass(storage: *Store, workspace: []const u8, n: usize) !void {
    var key: [32]u8 = undefined;
    var command = try completeConfiguration(try std.fmt.bufPrint(&key, "pass-{d}", .{n}), "", workspace, "model");
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
}

fn expectGroupCommit(state: *Mysql.State, cause: ?write_batch.CommitCause) !void {
    const counters = &state.testing_metrics;
    try std.testing.expectEqual(@as(u64, @intFromBool(cause != null)), counters.commits);
    for (std.enums.values(write_batch.CommitCause)) |candidate| {
        try std.testing.expectEqual(@as(u64, @intFromBool(candidate == cause)), counters.causes[@backingInt(candidate)]);
    }
    if (cause != .observed_write) try std.testing.expectEqual(0, counters.inline_commits);
}

fn finishWithWaitingWriter(lane: *store_core.Lane) !void {
    const storage = lane.host;
    const queue = storage.queue();
    try std.testing.expect(queue.head == null and queue.tail == null);
    var writer: @import("queue.zig").Queue.Job = .{ .context = lane, .own = false, .run = null };
    queue.head = &writer;
    queue.tail = &writer;
    defer {
        queue.head = null;
        queue.tail = null;
    }
    try std.testing.expect(queue.batch.finish(lane, true));
}

fn sh201_a_pass_of_accesses_shares_one_transaction(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    const batches = case.engine == .mysql;
    const Closer = enum { pass_boundary, cap, ending, redo, durability_ticket, settle, waiting_writer };
    var configured: usize = 0;
    for (std.meta.tags(Closer)) |closer| {
        if (!batches and closer == .waiting_writer) continue;
        if (batches) engineOf(storage.testingLane()).mysql.state.testing_metrics = .{};
        {
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            for (0..3) |_| {
                try configureInPass(&storage, workspace, configured);
                configured += 1;
                try std.testing.expectEqual(batches, engineOf(storage.testingLane()).inTransaction());
                try std.testing.expectEqual(batches, engineOf(storage.testingLane()).groupBytes() != 0);
                try std.testing.expect(engineOf(storage.testingLane()).groupBytes() < write_batch.group_bytes_cap);
            }
            const cause: write_batch.CommitCause = switch (closer) {
                .pass_boundary => blk: {
                    try storage.closePass(.idle);
                    break :blk .pass_idle;
                },
                .cap => blk: {
                    try storage.closePass(.cap);
                    break :blk .pass_cap;
                },
                .ending => blk: {
                    try storage.closePass(.ending);
                    break :blk .pass_ending;
                },
                .redo => blk: {
                    try storage.closePass(.redo);
                    break :blk .pass_redo;
                },
                .durability_ticket => blk: {
                    const set = try storage.durableTicket();
                    try std.testing.expectEqual(@as(u8, 1), set.len);
                    const ticket = set.items[0];
                    try std.testing.expectEqual(batches, engineOf(storage.testingLane()).inTransaction());
                    if (batches) try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketSetState(&set));
                    if (batches) try expectGroupCommit(engineOf(storage.testingLane()).mysql.state, null);
                    try storage.closeGroup();
                    if (!batches) try std.testing.expect(storage.syncerForTesting().wait(ticket.serial));
                    try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketSetState(&set));
                    break :blk .explicit_close;
                },
                .settle => blk: {
                    try storage.settle();
                    break :blk .settle;
                },
                .waiting_writer => blk: {
                    try storage.queue().runSettled(finishWithWaitingWriter, storage.testingLane(), .{});
                    break :blk .waiting_writer;
                },
            };
            if (batches) try expectGroupCommit(engineOf(storage.testingLane()).mysql.state, cause);
            try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
            try std.testing.expectEqual(@as(u64, 0), engineOf(storage.testingLane()).groupBytes());
        }
        if (batches) engineOf(storage.testingLane()).mysql.state.testing_metrics = .{};
        try configureInPass(&storage, workspace, configured);
        if (batches) try expectGroupCommit(engineOf(storage.testingLane()).mysql.state, if (case.rerun) .retry else .observed_write);
        configured += 1;
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        try std.testing.expectEqual(@as(u64, 0), engineOf(storage.testingLane()).groupBytes());
    }
    try std.testing.expect(!storage.isFenced());
    for (0..configured) |n| {
        var key: [32]u8 = undefined;
        try std.testing.expect(try storage.commandExists(try std.fmt.bufPrint(&key, "pass-{d}", .{n})));
    }
}

test "SH-201 a pass of Accesses shares one MySQL transaction, which a settle or the pass boundary commits, and which a ticket waits for" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh201_a_pass_of_accesses_shares_one_transaction(case);
        }
    }.run);
}

fn expectMysqlShutdown(drop: Drop, close_group_first: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    {
        errdefer storage.close() catch |err| std.debug.print("Store cleanup failed: {s}\n", .{@errorName(err)});
        const deferral = storage.queue().deferOnThisThread();
        defer deferral.end();
        var root: [protocol.max_store_bytes]u8 = undefined;
        try configureInPass(&storage, root[0..try tmp.dir.realPath(std.testing.io, &root)], 0);
        const set = try storage.durableTicket();
        try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketSetState(&set));
        storage.testingLane().engineOf().mysql.state.testing_drop = drop;
        if (close_group_first) {
            try std.testing.expectError(error.StoreFenced, storage.closeGroup());
            try std.testing.expect(storage.redoPending());
            try std.testing.expect(!storage.isFenced());
        }
    }
    const closed = storage.close();
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const saved = drop != .before_commit;
    try std.testing.expectEqual(saved, try storage.commandExists("pass-0"));
    try std.testing.expectEqual(@as(u64, @intFromBool(saved)), try mt.queryU64(&storage, "SELECT count(*) AS value FROM session", .{}));
    if (saved) try closed else try std.testing.expectError(error.StoreCloseFailed, closed);
}

test "store.mysql live shutdown reports whether its group committed across disconnects" {
    for ([_]Drop{ .none, .after_commit, .before_commit }) |drop| try expectMysqlShutdown(drop, false);
}

test "store.mysql live shutdown reports redo pending from an earlier group close" {
    try expectMysqlShutdown(.before_commit, true);
}

fn sh202_store_mysql_live_a_lost_group_commit() !void {
    const sessions = 50;
    const Loss = enum { before_commit, after_commit, mid_group };
    for (std.meta.tags(Loss)) |loss| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: mt.Store = undefined;
        try mt.openLive(&storage, &tmp);
        defer storage.close() catch {};
        var root: [protocol.max_store_bytes]u8 = undefined;
        const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
        const state = engineOf(storage.testingLane()).mysql.state;
        state.testing_metrics = .{};
        const seq = state.commit_seq;
        const deferral = storage.queue().deferOnThisThread();
        defer deferral.end();
        var configured: usize = 0;
        var ticket: ?store_core.TicketSet = null;
        const closed = closed: for (0..sessions) |n| {
            if (loss == .mid_group and n == sessions / 2) state.testing_drop = .next_pass;
            configureInPass(&storage, workspace, n) catch |err| {
                try std.testing.expect(loss == .mid_group);
                break :closed @as(anyerror!void, err);
            };
            configured += 1;
            if (n == 0) {
                ticket = try storage.durableTicket();
                try std.testing.expectEqual(store_core.TicketState.pending, storage.ticketSetState(&ticket.?));
                try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
            }
        } else {
            try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
            state.testing_drop = switch (loss) {
                .before_commit => .before_commit,
                .after_commit => .after_commit,
                .mid_group => unreachable,
            };
            break :closed @as(anyerror!void, storage.closeGroup());
        };
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
        try std.testing.expect(!storage.isFenced());
        if (loss == .after_commit) {
            try closed;
            try expectGroupCommit(state, .explicit_close);
            try std.testing.expect(!storage.redoPending());
            try std.testing.expectEqual(store_core.TicketState.durable, storage.ticketSetState(&ticket.?));
            try std.testing.expectEqual(seq + 1, try mt.queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
            try std.testing.expectEqual(@as(u64, sessions), try mt.queryU64(&storage, "SELECT count(*) AS value FROM session", .{}));
            continue;
        }
        if (closed) |_| return error.TestUnexpectedResult else |_| {}
        try expectGroupCommit(state, null);
        try std.testing.expect(configured == @as(usize, if (loss == .mid_group) sessions / 2 else sessions));
        try std.testing.expect(storage.redoPending());
        try std.testing.expectEqual(store_core.TicketState.redone, storage.ticketSetState(&ticket.?));
        try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
        try std.testing.expectError(error.StoreFenced, storage.durableTicket());
        try std.testing.expectError(error.StoreFenced, storage.commandExists("pass-0"));
        try storage.finishRedo();
        try std.testing.expect(!storage.redoPending());
        try std.testing.expectEqual(seq, try mt.queryU64(&storage, "SELECT commit_seq FROM store_lane WHERE lane=0", .{}));
        try std.testing.expectEqual(@as(u64, 0), try mt.queryU64(&storage, "SELECT count(*) AS value FROM session", .{}));
        for (0..sessions) |n| try configureInPass(&storage, workspace, n);
        try storage.closeGroup();
        try std.testing.expectEqual(store_core.TicketState.redone, storage.ticketSetState(&ticket.?));
        try std.testing.expectEqual(@as(u64, sessions), try mt.queryU64(&storage, "SELECT count(*) AS value FROM session", .{}));
        for (0..sessions) |n| {
            var key: [32]u8 = undefined;
            try std.testing.expect(try storage.commandExists(try std.fmt.bufPrint(&key, "pass-{d}", .{n})));
        }
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(@as(u64, 1), state.testing_shape.reconnects);
    }
}

test "SH-202 a lost group COMMIT saves the whole pass or gives it up and redoes it, never fencing" {
    if (!try mt.available()) return error.SkipZigTest;
    try sh202_store_mysql_live_a_lost_group_commit();
}

fn sh204_a_held_write_carries_the_survey() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: mt.Store = undefined;
    try mt.openLive(&storage, &tmp);
    defer storage.close() catch {};
    var root: [protocol.max_store_bytes]u8 = undefined;
    const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    const queries = &engineOf(storage.testingLane()).mysql.state.connection.queries;
    const capacity: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    try configureInPass(&storage, workspace, 0);
    try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
    const asked = try storage.dispatchWork(false, capacity);
    for (1..4) |n| {
        const before = queries.*;
        try storage.queue().write(mt.insertHeld, storage.testingLane(), .{9001200 + n});
        try std.testing.expect(engineOf(storage.testingLane()).inTransaction());
        const sent = queries.* - before;
        const found = try storage.dispatchWork(false, capacity);
        try std.testing.expectEqual(before + sent, queries.*);
        try std.testing.expectEqual(asked, found);
    }
    try storage.closeGroup();
    try std.testing.expect(!engineOf(storage.testingLane()).inTransaction());
    try std.testing.expect(!storage.isFenced());
}

test "SH-204 a write held in an open MySQL group carries the dispatch survey, so the next dispatch read sends nothing" {
    if (!try mt.available()) return error.SkipZigTest;
    try sh204_a_held_write_carries_the_survey();
}

test "SH-3 a read step the engine fails fences the Store" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh3_canonical_step_faults_fence_rather_than_reading(case);
            try sh3_a_list_action_step_fault_keeps_its(case);
            try sh3_an_ordinary_outcome_leaves_the_store_serving(case);
        }
    }.run);
}

test "SH-109 every Session whose rows changed is named as touched, and only a change sets the commit wake" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh109_more_touches_than_fit(case);
            try sh109_the_touch_oracle_names_a_session_whose(case);
            try sh109_an_entry_point_that_changed_rows_sets(case);
            try sh109_settlement_notifies_the_subscriber_once(case);
            if (case.engine == .mysql and !case.rerun) try sh109_store_mysql_touch_oracle_observes_and_clears();
        }
    }.run);
}

test "SH-110 mail upgrade rehearses plain, compound and compacted Turns on the converted Store" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try @import("history.zig").openBeforeMail(case, &storage, &tmp);
            defer storage.close() catch unreachable;
            var meter: RoundMeter = .{ .storage = &storage, .checked = !case.rerun };
            var replies: store_testing.ReplyDigest = .init(std.testing.allocator);
            defer replies.deinit();
            try plainTurn(&storage, &tmp, &meter, &replies);
            try compoundTurn(&storage, &tmp, &meter, &replies);
            try compactedTurn(&storage, &tmp, &meter, &replies);
            if (case.rerun) return;
            for (std.enums.values(EntryPoint)) |point| {
                const measured = meter.measured.get(point) orelse continue;
                errdefer std.debug.print("converted {s}\n", .{@tagName(point)});
                try std.testing.expectEqual(roundBudget(case.engine, point), measured.rounds);
                try std.testing.expectEqual(contentRoundBudget(case.engine, point), measured.content_rounds);
                try std.testing.expect(shared_fixtures.keepsPassBudget(point, measured.shape));
                if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
            }
        }
    }.run);
}

test "SH-110 each Store entry point takes its round budget on its common path on every engine" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh110_each_store_entry_point_takes_its_round(case);
        }
    }.run);
}

test "SH-2 a COMMIT whose answer was lost is saved once or not at all, and the caller is told which" {
    if (!try mt.available()) return error.SkipZigTest;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.engine != .mysql or case.rerun) return;
            for ([_]bool{ false, true }) |converted| {
                try sh2_store_mysql_live_a_connection_lost_around(converted);
                try sh2_store_mysql_live_a_reconnect_onto_a(converted);
                try sh2_store_mysql_live_a_reconnect_never_ends(converted);
                try sh2_store_mysql_live_a_commit_and_the(converted);
                try sh2_store_mysql_live_a_connection_lost_after(converted);
                try sh2_store_mysql_live_a_commit_lost_with(converted);
                try sh2_store_mysql_live_a_write_whose_connection(converted);
                try sh2_store_mysql_live_a_batch_that_loses(converted);
                try sh2_store_mysql_live_a_write_that_loses(converted);
                try sh2_store_mysql_live_a_survey_lost_after(converted);
            }
        }
    }.run);
}

test "SH-27 a second owner fences the first at its next save" {
    if (!try mt.available()) return error.SkipZigTest;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.engine == .mysql and !case.rerun) try sh27_store_mysql_live_get_lock_excludes_a();
            if (case.engine == .mysql and !case.rerun) try sh27_store_mysql_live_epoch_backup_fence_works();
            if (case.engine == .mysql and !case.rerun) try sh27_store_mysql_live_commit_sequence_backup_fence();
        }
    }.run);
}

fn sh117_an_admission_closes_the_request_s_view(case: *store_testing.Case) !void {
    if (case.engine != .mysql or case.rerun) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "closed-view-config");
    try submitTestMessage(&storage, &tmp, "closed-view-one", "closed-view-one", session.slice(), "one");
    var view: TestingPage = undefined;
    var settings: HistoricalSettings = undefined;

    const state = engineOf(storage.testingLane()).mysql.state;
    state.testing_metrics = .{};
    state.testing_drop = .after_commit;
    const unread = (try storage.admitModelAttemptInto(.message, .{}, .{ .view = view.pageFor(&storage), .settings = &settings })).?;
    try expectGroupCommit(state, .observed_write);
    try std.testing.expectEqual(1, state.testing_metrics.inline_commits);
    try std.testing.expect(!unread.request_started);
    try std.testing.expect(!view.isActive());
    try settleItemsForTesting(&storage, &tmp, unread.permit.binding, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");

    try submitTestMessage(&storage, &tmp, "closed-view-two", "closed-view-two", session.slice(), "two");
    try mt.rawExec(&storage, "CREATE TRIGGER refuse_operation BEFORE INSERT ON model_call FOR EACH ROW SIGNAL SQLSTATE '45000'");
    defer mt.rawExec(&storage, "DROP TRIGGER refuse_operation") catch @panic("cannot restore Operation inserts");
    if (storage.admitModelAttemptInto(.message, .{}, .{ .view = view.pageFor(&storage), .settings = &settings })) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(!view.isActive());
}

test "SH-117 an admission closes the request's view it opened when its COMMIT answer is lost or its Operation insert is refused" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try sh117_an_admission_closes_the_request_s_view(case);
        }
    }.run);
}

test "a Store never issues an identity again after a database team deletes each table's newest row, through a rollback, a reload and a reopen" {
    try store_testing.forEachEngine(struct {
        const Identity = store_core.Identity;
        const Issued = std.EnumArray(Identity, u64);

        const Issue = struct {
            pub const Guards = error{Refused};
            refuse: bool,
            issued: Issued = .initFill(0),

            pub fn step(b: *@This(), r: anytype, _: u32) !TestingAsk {
                inline for (comptime std.enums.values(Identity)) |column| b.issued.set(column, try r.identity(column));
                if (b.refuse) return error.Refused;
                return .commit;
            }
        };

        fn issue(storage: *Store, refuse: bool) !Issued {
            const entry = try store_core.enter(storage.testingLane(), .none);
            defer entry.release();
            var body: Issue = .{ .refuse = refuse };
            try entry.finishTransaction(error{Refused}, .{}, TestingScript(Issue).run(&entry, &body));
            return body.issued;
        }

        fn expectAbove(storage: *Store, highest: *Issued) !void {
            const issued = try issue(storage, false);
            for (std.enums.values(Identity)) |column| {
                try std.testing.expect(issued.get(column) > highest.get(column));
                highest.set(column, issued.get(column));
            }
        }

        fn deleteNewestRows(storage: *Store) !void {
            inline for (store_schema.issued_identities) |issued| {
                const newest = try store_testing.queryU64(storage, "SELECT coalesce(max(" ++ issued.column ++ "),0) FROM " ++ issued.table, .{});
                if (newest != 0) try store_testing.withoutForeignKeys(storage, "DELETE FROM " ++ issued.table ++ " WHERE " ++ issued.column ++ "=?1", .{newest});
            }
        }

        fn reopen(case: *store_testing.Case, storage: *Store, tmp: *std.testing.TmpDir) !void {
            try storage.close();
            try store_testing.testingStore(case, storage, tmp, std.testing.io);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "marks-config");
            try submitTestMessage(&storage, &tmp, "marks-input", "marks-key", session.slice(), "marks");
            _ = (try storage.admitNextModelAttempt(.{})).?;

            var highest: Issued = .initFill(0);
            inline for (store_schema.issued_identities, 0..) |issued, index|
                highest.set(@fromBackingInt(@intCast(index)), try store_testing.queryU64(&storage, "SELECT coalesce(max(" ++ issued.column ++ "),0) FROM " ++ issued.table, .{}));
            try std.testing.expect(highest.get(.content_id) != 0 and highest.get(.turn_id) != 0 and highest.get(.operation_id) != 0);
            try deleteNewestRows(&storage);
            try reopen(case, &storage, &tmp);
            try expectAbove(&storage, &highest);
            try deleteNewestRows(&storage);
            try std.testing.expectError(error.Refused, issue(&storage, true));
            try expectAbove(&storage, &highest);
            try store_core.reloadIdentitiesForTesting(storage.testingLane());
            try expectAbove(&storage, &highest);
            try reopen(case, &storage, &tmp);
            try expectAbove(&storage, &highest);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}
