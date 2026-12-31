const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingAsk = tests.TestingAsk;
const TestingCall = tests.TestingCall;
const TestingRound = tests.TestingRound;
const TestingScript = tests.TestingScript;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const settleCallsForTesting = tests.settleCallsForTesting;
const testingStore = store_testing.testingSqliteStore;
const ConstraintProbe = shared_fixtures.ConstraintProbe;
const probeConstraint = shared_fixtures.probeConstraint;

test "lifecycle CHECKs reject null-valued invalid combinations on the CHECK itself" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const session = try configureTestSessionAsk(&storage, "check-config");
    try submitTestMessage(&storage, &tmp, "check-message", "check-message", session.slice(), "classify");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-1", .name = "shell", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run\",\"cmd\":\"one\",\"timeout_ms\":null}" },
        .{ .item_id = "item-2", .name = "other", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, binding, "check-metadata", &calls);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE call_ordinal=0 AND resolution_code IS NULL AND attempt_ordinal=0", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal=1 AND rejection_code='unknown_tool' AND action_kind IS NULL", .{}));

    const Case = struct { valid: [:0]const u8, invalid: [:0]const u8 };
    const cases = [_]Case{
        .{
            .valid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,attempt_at=1,resolved_at=NULL",
            .invalid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=1,attempt_at=1,resolved_at=NULL",
        },
        .{
            .valid = "UPDATE model_call SET resolution_code='interrupted',retry_due_at_ms=NULL,interrupted_by_command_key=(SELECT min(command_key) FROM command)",
            .invalid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,interrupted_by_command_key=(SELECT min(command_key) FROM command)",
        },
        .{
            .valid = "UPDATE model_output_item SET rejection_code=NULL,rejection_content_id=NULL,acceptance_position=NULL,action_kind=1 WHERE call_ordinal=1",
            .invalid = "UPDATE model_output_item SET rejection_code=NULL,rejection_content_id=NULL,acceptance_position=NULL,action_kind=NULL WHERE call_ordinal=1",
        },
        .{
            .valid = "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1,attempt_timeout_ms=1,resolution_code='failed'," ++
                "resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1 WHERE call_ordinal=0",
            .invalid = "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1,attempt_timeout_ms=1,resolution_code='denied'," ++
                "resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1 WHERE call_ordinal=0",
        },
        .{
            .valid = "UPDATE action_operation SET authorized=1,decided_at=1,resolution_code='failed'," ++
                "resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1 WHERE call_ordinal=0",
            .invalid = "UPDATE action_operation SET authorized=1,decided_at=1,resolution_code='denied'," ++
                "resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1 WHERE call_ordinal=0",
        },
    };
    var outcomes: [cases.len]ConstraintProbe = undefined;
    for (cases, &outcomes) |case, *outcome| {
        try std.testing.expectEqual(ConstraintProbe.accepted, try probeConstraint(storage.sqliteDatabase(), case.valid));
        outcome.* = try probeConstraint(storage.sqliteDatabase(), case.invalid);
    }
    try std.testing.expectEqual(@as([cases.len]ConstraintProbe, @splat(.check_violation)), outcomes);
}

test "closed value columns accept exactly their values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const session = try configureTestSessionAsk(&storage, "values-config");
    try submitTestMessage(&storage, &tmp, "values-message", "values-message", session.slice(), "classify");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-1", .name = "shell", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run\",\"cmd\":\"one\",\"timeout_ms\":null}" },
        .{ .item_id = "item-2", .name = "other", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, binding, "values-metadata", &calls);

    const efforts = [_][]const u8{ "NULL", "'none'", "'low'", "'medium'", "'high'", "'xhigh'", "'max'", "'persistent'" };
    const not_efforts = [_][]const u8{ "'minimal'", "'Medium'", "''" };
    const Column = struct { update: []const u8, accepted: []const []const u8, rejected: []const []const u8 };
    const columns = [_]Column{
        .{ .update = "UPDATE command SET kind={s}", .accepted = &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10" }, .rejected = &.{ "0", "11" } },
        .{
            .update = "UPDATE model_output_item SET item_kind=v.k,message_content_id=CASE WHEN v.k=2 THEN extras_content_id END," ++
                "hosted_action=CASE WHEN v.k=5 THEN 0 END," ++ store_testing.unwritten_call_set ++ " FROM (SELECT {s} AS k) v WHERE call_ordinal=1",
            .accepted = &.{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10" },
            .rejected = &.{ "0", "11" },
        },
        .{
            .update = "UPDATE conversation_entry SET entry_kind=v.k,source_admission_id=CASE WHEN v.k=1 THEN source_admission_id END,source_kind=CASE WHEN v.k=1 THEN source_kind END," ++
                "source_revision=CASE WHEN v.k=2 THEN 1 END FROM (SELECT {s} AS k) v WHERE entry_kind=1",
            .accepted = &.{ "1", "2" },
            .rejected = &.{ "0", "3", "4", "6", "7" },
        },
        .{
            .update = "UPDATE conversation_entry SET entry_kind=v.k,entry_ordinal=CASE WHEN v.k=6 THEN NULL ELSE coalesce(entry_ordinal,1000) END FROM (SELECT {s} AS k) v " ++
                "WHERE (session_ref,session_position)=(SELECT session_ref,session_position FROM conversation_entry WHERE entry_kind IN (3,6) ORDER BY session_ref,session_position LIMIT 1)",
            .accepted = &.{ "3", "6" },
            .rejected = &.{ "0", "1", "2", "4", "5", "7" },
        },
        .{ .update = "UPDATE session_revision SET reasoning_effort={s}", .accepted = &efforts, .rejected = &not_efforts },
        .{ .update = "UPDATE model_call SET reasoning_effort={s}", .accepted = &efforts, .rejected = &not_efforts },
        .{ .update = "UPDATE model_call SET starting_effort={s}", .accepted = &efforts, .rejected = &not_efforts },
        .{ .update = "UPDATE model_call SET returned_effort={s}", .accepted = &(efforts ++ .{"'other'"}), .rejected = &not_efforts },
        .{
            .update = "UPDATE action_operation SET resolution_code={s},resolution_content_id=(SELECT min(content_id) FROM content)," ++
                "acceptance_position=1,resolved_at=1 WHERE call_ordinal=0",
            .accepted = &.{ "'denied'", "'cancelled'", "'succeeded'", "'failed'", "'timed_out'", "'indeterminate'", "'storage_failed'", "'spawn_failed'", "'infrastructure_shutdown'" },
            .rejected = &.{ "'interrupted'", "'Failed'", "''" },
        },
    };
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE entry_kind=1", .{}));
    var sql: [1024]u8 = undefined;
    inline for (columns) |column| {
        for (column.accepted) |value|
            try std.testing.expectEqual(ConstraintProbe.accepted, try probeConstraint(storage.sqliteDatabase(), try std.mem.printSentinel(&sql, column.update, .{value}, 0)));
        for (column.rejected) |value|
            try std.testing.expectEqual(ConstraintProbe.check_violation, try probeConstraint(storage.sqliteDatabase(), try std.mem.printSentinel(&sql, column.update, .{value}, 0)));
    }
}

test "claiming Session positions stops at the largest position, and fails when its write does not land" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const session = try configureTestSessionAsk(&storage, "claim-config");
    const last: u64 = std.math.maxInt(i64);
    const Claim = struct {
        pub const Guards = error{};
        session: []const u8,
        to_last: bool,
        loaded: TestingRound.head.Result = undefined,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran == 0) {
                r.read(TestingRound.head, .{ .session_ref = b.session }, &b.loaded);
                return .round;
            }
            const positions = try r.positions(b.loaded.head);
            if (!b.to_last) {
                _ = try positions.take(1);
                return .commit;
            }
            try std.testing.expectEqual(last - 2, try positions.take(2));
            try std.testing.expectError(error.SessionPositionExhausted, positions.take(1));
            try std.testing.expectEqual(last, try positions.take(0));
            try std.testing.expectError(error.SessionPositionExhausted, positions.take(last + 1));
            return .commit;
        }
    };
    try store_testing.sqlite_only.exec(&storage, "UPDATE session_state SET next_position=9223372036854775805 WHERE session_ref=?1", .{session.slice()});
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var claim: Claim = .{ .session = session.slice(), .to_last = true };
        try TestingScript(Claim).run(&entry, &claim);
    }
    try std.testing.expectEqual(last, try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session_state", .{}));

    try store_testing.sqlite_only.exec(&storage, "UPDATE session_state SET next_position=1 WHERE session_ref=?1", .{session.slice()});
    try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER skip_claim BEFORE UPDATE OF next_position ON main.session_state BEGIN SELECT RAISE(IGNORE); END");
    {
        const entry = try store_core.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        var claim: Claim = .{ .session = session.slice(), .to_last = false };
        try std.testing.expectError(error.CorruptStore, TestingScript(Claim).run(&entry, &claim));
    }
}

test "each state-bearing row keeps exactly the time its state owns" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const session = try configureTestSessionAsk(&storage, "time-config");
    try submitTestMessage(&storage, &tmp, "time-message", "time-message", session.slice(), "classify");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-1", .name = "shell", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run\",\"cmd\":\"one\",\"timeout_ms\":null}" },
    };
    try settleCallsForTesting(&storage, &tmp, binding, "time-metadata", &calls);

    const Case = struct { valid: [:0]const u8, invalid: [:0]const u8 };
    const cases = [_]Case{
        .{
            .valid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,attempt_at=1,resolved_at=NULL",
            .invalid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,attempt_at=1",
        },
        .{
            .valid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,attempt_at=1,resolved_at=NULL",
            .invalid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=NULL,resolved_at=NULL",
        },
        .{
            .valid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=5,retry_scheduled_at=1,resolved_at=NULL",
            .invalid = "UPDATE model_call SET resolution_code=NULL,resolution_content_id=NULL,retry_due_at_ms=5,retry_scheduled_at=1,attempt_at=1,resolved_at=NULL",
        },
        .{
            .valid = "UPDATE model_call SET resolved_at=2",
            .invalid = "UPDATE model_call SET resolved_at=NULL",
        },
        .{
            .valid = "UPDATE turn SET outcome_code='cancelled',outcome_position=99,outcome_at=1",
            .invalid = "UPDATE turn SET outcome_code='cancelled',outcome_position=99",
        },
        .{
            .valid = "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1,attempt_timeout_ms=1",
            .invalid = "UPDATE action_operation SET attempt_ordinal=1,attempt_timeout_ms=1",
        },
        .{
            .valid = "UPDATE action_operation SET authorized=1,decided_at=1",
            .invalid = "UPDATE action_operation SET authorized=1",
        },
        .{
            .valid = "UPDATE action_operation SET resolution_code='failed',resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1",
            .invalid = "UPDATE action_operation SET resolution_code='failed',resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1",
        },
        .{
            .valid = "UPDATE conversation_entry SET recorded_at=1",
            .invalid = "UPDATE conversation_entry SET recorded_at=0",
        },
    };
    var outcomes: [cases.len]ConstraintProbe = undefined;
    for (cases, &outcomes) |case, *outcome| {
        try std.testing.expectEqual(ConstraintProbe.accepted, try probeConstraint(storage.sqliteDatabase(), case.valid));
        outcome.* = try probeConstraint(storage.sqliteDatabase(), case.invalid);
    }
    try std.testing.expectEqual(@as([cases.len]ConstraintProbe, @splat(.check_violation)), outcomes);
}

test "new Sessions and their replays create no historical origin" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var command = try completeConfiguration("origin-free", "", "model");
    const first = (try storage.configure(&command, .{})).accepted;
    const replay = (try storage.configure(&command, .{})).accepted;
    try std.testing.expect(!first.replayed and replay.replayed);
    try std.testing.expectEqualStrings(first.session.slice(), replay.session.slice());
    try std.testing.expectEqual(0, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_origin", .{}));
}

test "a reference is checked when its row is written, not at commit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "immediate-config");
    try sqlite.exec(storage.sqliteDatabase(), "BEGIN");
    defer sqlite.exec(storage.sqliteDatabase(), "ROLLBACK") catch unreachable;
    const Admission = struct {
        fn insert(database: *c.sqlite3, session_ref: []const u8, command_key: []const u8) !void {
            var sql: [560]u8 = undefined;
            try sqlite.exec(database, try std.fmt.bufPrintSentinel(
                &sql,
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admitted_at,source_kind) " ++
                    "SELECT 1000,session_ref,'{1s}',instructions_content_id,1,1 FROM session_revision WHERE session_ref='{0s}'",
                .{ session_ref, command_key },
                0,
            ));
        }
    };
    try std.testing.expectError(error.SqliteExecFailed, Admission.insert(storage.sqliteDatabase(), session.slice(), "later-command"));
    try store_testing.sqlite_only.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) " ++
        "VALUES('later-command',2,'',zeroblob(32),1,'',0,0,(SELECT max(command_seq)+1 FROM command))", .{});
    try Admission.insert(storage.sqliteDatabase(), session.slice(), "later-command");
}
