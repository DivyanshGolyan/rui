const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const sourced_input = @import("../domain/sourced_input.zig");
const tool_fulfillment = @import("../domain/tool_fulfillment.zig");
const rules = @import("../rules/rule.zig");
const evaluator = @import("../rules/eval.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const ActionAttemptBinding = action_domain.ActionAttemptBinding;
const ActionSettlement = action_domain.ActionSettlement;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const next_action_attempt_sql = action_domain.next_action_attempt_sql;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = tests.TestingCall;
const completeSessionStop = tests.completeSessionStop;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const expectContent = tests.expectContent;
const settleCallsForTesting = tests.settleCallsForTesting;
const settleTwoActionsForTesting = tests.settleTwoActionsForTesting;
const testingContentReference = tests.testingContentReference;
const testingStoreToolSet = store_testing.testingStoreToolSet;
const testingStore = store_testing.testingSqliteStore;
const TestingStatements = shared_fixtures.TestingStatements;
const attemptBashForTesting = shared_fixtures.attemptBashForTesting;
const expectDenseSessionPositions = shared_fixtures.expectDenseSessionPositions;
const mcp_tool_set = shared_fixtures.mcp_tool_set;

test "Action settlement atomically yields to an earlier Session stop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const allocated_session_0 = try configureTestSessionAsk(&storage, "settlement-stop-config");
    try submitTestMessage(
        &storage,
        &tmp,
        "settlement-stop-message",
        "settlement-stop-message",
        allocated_session_0.slice(),
        "execute",
    );
    const model_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{.{
        .item_id = "settlement-stop-item",
        .name = "bash",
        .encoded_call_id = "settlement-stop-call",
        .decoded_call_id = "settlement-stop-call",
        .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
        .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
    }};
    try settleCallsForTesting(&storage, &tmp, model_binding, "settlement-stop-metadata", &calls);
    const action_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
    try allow.key.set("settlement-stop-allow");
    try allow.session.set(allocated_session_0.slice());
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    const action_binding = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;

    var stop = try completeSessionStop("settlement-stop", allocated_session_0.slice());
    const pending_stop = storage.stopSession(&stop, .{});
    try std.testing.expect(pending_stop == .accepted);
    try std.testing.expectEqual(protocol.SessionStopCompletion.pending, pending_stop.accepted.completion);
    try std.testing.expectEqual(
        protocol.SessionStopCompletion.pending,
        (try store_testing.observeCommandForTesting(&storage, "settlement-stop")).kind.session_stop.?.completion,
    );
    try std.testing.expectEqual(
        ActionSettlement.Outcome.session_stop,
        (try storage.settleActionAttempt(action_binding, .succeeded, "Bash succeeded.", .{})).outcome,
    );
    try std.testing.expectEqual(
        protocol.SessionStopCompletion.completed,
        (try store_testing.observeCommandForTesting(&storage, "settlement-stop")).kind.session_stop.?.completion,
    );
    const completed_replay = storage.stopSession(&stop, .{});
    try std.testing.expect(completed_replay == .accepted);
    try std.testing.expect(completed_replay.accepted.replayed);
    try std.testing.expectEqual(protocol.SessionStopCompletion.completed, completed_replay.accepted.completion);

    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='cancelled'", .{}));
    const result_content_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT resolution_content_id FROM action_operation", .{});
    const result_metadata = try testingContentReference(&storage, result_content_id);
    try expectContent(&storage, result_metadata, "Cancelled by Session stop.");
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1 AND outcome_code='cancelled'", .{allocated_session_0.slice()}));
    try expectDenseSessionPositions(&storage, allocated_session_0.slice());
}

test "a stale Action settlement leaves the Store byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "stale-config");
    try submitTestMessage(&storage, &tmp, "stale-message", "stale-message", session.slice(), "propose");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleTwoActionsForTesting(&storage, &tmp, binding, "stale-metadata");
    for ([_][]const u8{ "stale-allow-first", "stale-allow-second" }, [_][]const u8{ "min", "max" }) |key, end| {
        var sql: [64]u8 = undefined;
        var allow: protocol.PermissionDecisionCommand = .{ .action_id = try store_testing.sqliteQueryU64(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "SELECT {s}(action_id) FROM action_operation", .{end}, 0), .{}), .decision = .allow_once };
        try allow.key.set(key);
        try allow.session.set(session.slice());
        try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    }
    const settled = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    const open = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(settled, .succeeded, "Bash succeeded.", .{})).outcome);

    const Snapshot = struct {
        database: []u8,
        log: []u8,
        ids: @TypeOf(storage.identities().next),
        generation: u64,

        fn take(store: *Store, dir: std.Io.Dir) !@This() {
            return .{
                .database = try dir.readFileAlloc(std.testing.io, "store.sqlite3", std.testing.allocator, .unlimited),
                .log = try dir.readFileAlloc(std.testing.io, "store.sqlite3-wal", std.testing.allocator, .unlimited),
                .ids = store.identities().next,
                .generation = store.commitGeneration(),
            };
        }

        fn deinit(self: @This()) void {
            std.testing.allocator.free(self.database);
            std.testing.allocator.free(self.log);
        }
    };
    const before = try Snapshot.take(&storage, tmp.dir);
    defer before.deinit();
    const wrong_turn: ActionAttemptBinding = .{ .turn_id = open.turn_id + 1, .parent_operation_id = open.parent_operation_id, .action_id = open.action_id };
    for ([_]ActionAttemptBinding{ settled, wrong_turn }) |stale| {
        try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(stale, .failed, "A stale result is never stored.", .{}));
    }
    try std.testing.expect(!storage.isFenced());
    const after = try Snapshot.take(&storage, tmp.dir);
    defer after.deinit();
    try std.testing.expectEqualSlices(u8, before.database, after.database);
    try std.testing.expectEqualSlices(u8, before.log, after.log);
    try std.testing.expectEqual(before.ids, after.ids);
    try std.testing.expectEqual(before.generation, after.generation);

    const Interposed = struct {
        const Inner = action_domain.SettleAttempt;
        pub const rounds = Inner.rounds;
        pub const round_budget = Inner.round_budget;
        pub const commit = Inner.commit;
        pub const begin = Inner.begin;
        pub const Result = Inner.Result;
        pub const Guards = Inner.Guards;
        pub const Declined = Inner.Declined;

        inner: Inner,
        storage: *Store,

        pub fn step(t: *@This(), r: *transition.Round(@This()), ran: ?rounds.At) !transition.Next(@This()) {
            const next = try Inner.step(&t.inner, r, ran);
            if (next == .commit) {
                var sql: [160]u8 = undefined;
                const unattempt = std.fmt.bufPrintSentinel(&sql, "UPDATE action_operation SET attempt_ordinal=0,attempt_timeout_ms=NULL,attempt_at=NULL,sender_handle=NULL WHERE action_id={d}", .{t.inner.input.binding.action_id}, 0) catch unreachable;
                sqlite.exec(t.storage.sqliteDatabase(), unattempt) catch unreachable;
            }
            return next;
        }

        pub fn committed(t: *const @This()) Result {
            return Inner.committed(&t.inner);
        }
    };
    const guarded = try Snapshot.take(&storage, tmp.dir);
    defer guarded.deinit();
    const unclaimed = try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session", .{});
    {
        const entry = try store_core.enter(&storage, .none);
        defer entry.release();
        var saving = try @import("../domain/content_parts.zig").Saving.init(.{ .text = .{ .slice = "A result the guard refuses." } });
        var interposed: Interposed = .{ .inner = .{ .input = .{ .binding = open, .code = .failed, .result = "A result the guard refuses.", .saving = &saving, .io = storage.io } }, .storage = &storage };
        try std.testing.expectError(error.StaleActionAttemptBinding, entry.finishTransaction(error{StaleActionAttemptBinding}, .{}, transition.run(&entry, Interposed, &interposed, .{})));
    }
    try std.testing.expect(!storage.isFenced());
    const refused = try Snapshot.take(&storage, tmp.dir);
    defer refused.deinit();
    try std.testing.expectEqualSlices(u8, guarded.database, refused.database);
    try std.testing.expectEqualSlices(u8, guarded.log, refused.log);
    try std.testing.expectEqual(guarded.ids, refused.ids);
    try std.testing.expectEqual(unclaimed, try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session", .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM content WHERE CAST(payload AS TEXT)='A result the guard refuses.'", .{}));

    const position = try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session", .{});
    const content_id = storage.identities().next.get(.content_id);
    try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(open, .failed, "A later result is stored.", .{})).outcome);
    try std.testing.expectEqual(position, try store_testing.sqlite_only.queryU64(&storage, "SELECT acceptance_position FROM action_operation WHERE resolution_code='failed'", .{}));
    try std.testing.expectEqual(content_id, try store_testing.sqlite_only.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE resolution_code='failed'", .{}));
}

test "Action admission never visits an Action waiting for permission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
    var steps: [2]i32 = undefined;
    var allowed: [2]u64 = undefined;
    for (&sessions, &steps, &allowed, 0..) |*session, *cost, *allowed_id, round| {
        var name_buffer: [32]u8 = undefined;
        session.* = try configureTestSessionAsk(&storage, try std.fmt.bufPrint(&name_buffer, "waiting-config-{d}", .{round}));
        var message_buffer: [32]u8 = undefined;
        const message = try std.fmt.bufPrint(&message_buffer, "waiting-message-{d}", .{round});
        try submitTestMessage(&storage, &tmp, message, message, session.slice(), "propose");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var metadata_buffer: [32]u8 = undefined;
        try settleTwoActionsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&metadata_buffer, "waiting-metadata-{d}", .{round}));
        try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
        allowed_id.* = try store_testing.sqlite_only.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});

        const select = try sqlite.prepare(storage.sqliteDatabase(), next_action_attempt_sql);
        defer _ = c.sqlite3_finalize(select);
        try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(select));
        cost.* = c.sqlite3_stmt_status(select, c.SQLITE_STMTSTATUS_VM_STEP, 0);
    }
    try std.testing.expectEqual(@as(u64, 4), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=0 AND resolution_code IS NULL", .{}));
    try std.testing.expectEqual(steps[0], steps[1]);

    for (sessions, allowed, 0..) |session, action_id, round| {
        var key_buffer: [32]u8 = undefined;
        var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
        try allow.key.set(try std.fmt.bufPrint(&key_buffer, "waiting-allow-{d}", .{round}));
        try allow.session.set(session.slice());
        try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    }
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqliteQueryU64(storage.sqliteDatabase(), "SELECT count(*) FROM action_operation INDEXED BY action_operation_executable " ++
        "WHERE authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0", .{}));
    for (allowed) |action_id| {
        const admitted = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
        try std.testing.expectEqual(action_id, admitted.permit.binding.action_id);
    }
    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
}

test "a Bash binding that is unknown, unattempted or without its revision is stale, and fences nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "stale-bash-config");
    const action = try attemptBashForTesting(&storage, &tmp, session.slice());
    var input: ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.bash, action, &input);
    try std.testing.expectEqualStrings(session.slice(), input.session.slice());
    try std.testing.expectEqual(@as(u64, 300_000), input.timeout_ms);

    var unknown = action;
    unknown.action_id += 1000;
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.bash, unknown, &input));
    var unattempted = action;
    unattempted.action_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT action_id FROM action_operation WHERE session_ref=?1 AND attempt_ordinal=0", .{session.slice()});
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.bash, unattempted, &input));
    var rebound = action;
    rebound.turn_id += 1000;
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.bash, rebound, &input));
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET permission_revision=999 WHERE session_ref=?1 AND attempt_ordinal=1", .{session.slice()});
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.bash, action, &input));
    try std.testing.expect(!storage.isFenced());
}

test "local Action execution validates descriptors before runner binding" {
    inline for (.{ .bash, .read_image }) |runner| {
        inline for (.{ false, true }) |wrong_runner| {
            for ([_]enum { intact, arguments, name }{ .intact, .arguments, .name }) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testingStore(&storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;

                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var configuration = try completeConfiguration("local-descriptor", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                const tool = if (runner == .bash) "bash" else "read_image";
                const arguments = if (runner == .bash) "{\"cmd\":\"true\",\"description\":\"Run\"}" else "{\"path\":\"image.png\"}";
                const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
                defer std.testing.allocator.free(encoded);
                configuration.configuration.tools = try .of(&.{tool});
                configuration.configuration.permission_mode.state = .value;
                try configuration.configuration.permission_mode.value.set("bypass");
                const configured = try storage.configure(&configuration, .{});
                try std.testing.expect(configured == .accepted);
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "local-descriptor-input", "local-descriptor-message", session.slice(), "propose");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, "local-descriptor-calls", &.{.{
                    .item_id = "local-item",
                    .name = tool,
                    .encoded_call_id = "local-call",
                    .decoded_call_id = "local-call",
                    .encoded_arguments = encoded[1 .. encoded.len - 1],
                    .decoded_arguments = arguments,
                }});
                const selected = (try storage.nextAction(runner, .fromFree(1, false))).?;
                const binding = (try storage.admitActionAttempt(selected, 300_000, .{})).?.permit.binding;
                switch (damage) {
                    .intact => {},
                    .arguments => try sqlite.exec(storage.sqliteDatabase(), "UPDATE model_tool_call SET arguments_content_id=name_content_id"),
                    .name => try sqlite.exec(storage.sqliteDatabase(), "UPDATE model_tool_call SET name_content_id=call_id_content_id"),
                }
                var input: ActionExecutionInput = undefined;
                const requested: @TypeOf(selected.runner) = comptime if (wrong_runner) (if (runner == .bash) .read_image else .bash) else runner;
                const result = storage.readActionExecutionInput(requested, binding, &input);
                if (damage != .intact) {
                    try std.testing.expectError(error.CorruptStore, result);
                    try std.testing.expect(storage.isFenced());
                } else if (wrong_runner) {
                    try std.testing.expectError(error.StaleActionAttemptBinding, result);
                    try std.testing.expect(!storage.isFenced());
                    try storage.readActionExecutionInput(runner, binding, &input);
                } else {
                    try result;
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }
}

test "revoking a sender runs main's statements, with no transaction, and a missing Attempt changes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "revoke-config");
    const action = try attemptBashForTesting(&storage, &tmp, session.slice());
    const held = "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND sender_handle IS NOT NULL";
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, held, .{session.slice()}));

    var statements: TestingStatements = .{};
    statements.begin(storage.sqliteDatabase());
    try storage.revokeActionSender(action);
    statements.end(storage.sqliteDatabase());
    try std.testing.expectEqual(@as(u64, 2), statements.count);
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, held, .{session.slice()}));

    var unknown = action;
    unknown.action_id += 1000;
    const generation = storage.commit_generation.load(.acquire);
    statements = .{};
    statements.begin(storage.sqliteDatabase());
    try storage.revokeActionSender(unknown);
    statements.end(storage.sqliteDatabase());
    try std.testing.expectEqual(@as(u64, 1), statements.count);
    try std.testing.expectEqual(generation, storage.commit_generation.load(.acquire));
    try std.testing.expect(!storage.isFenced());
}

test "Bash admission entry points agree on readiness" {
    const Case = enum { ready, unauthorized, resolved, attempted, closed, stopped };
    for (std.enums.values(Case)) |case| {
        var results: [2]bool = undefined;
        for (&results, 0..) |*result, entry| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try completeConfiguration("bash-matrix", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            configuration.configuration.tools = try .of(&.{"bash"});
            configuration.configuration.permission_mode.state = .value;
            try configuration.configuration.permission_mode.value.set("bypass");
            const configured = try storage.configure(&configuration, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "bash-matrix-input", "bash-matrix-input", session.slice(), "propose");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, model, "bash-matrix-calls", &.{.{ .item_id = "one", .name = "bash", .encoded_call_id = "one", .decoded_call_id = "one", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"description\":\"Run\",\"cmd\":\"true\"}" }});
            const id = try store_testing.sqlite_only.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
            switch (case) {
                .ready => {},
                .unauthorized => try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET authorized=0,decided_at=NULL", .{}),
                .resolved => try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET resolution_code='failed',resolution_content_id=(SELECT min(content_id) FROM content),acceptance_position=1,resolved_at=1", .{}),
                .attempted => try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1,attempt_timeout_ms=1", .{}),
                .closed => try store_testing.sqlite_only.exec(&storage, "UPDATE turn SET outcome_code='cancelled',outcome_at=1", .{}),
                .stopped => try store_testing.sqlite_only.exec(&storage, "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) SELECT 'bash-matrix',session_ref,turn_id,0,1 FROM turn", .{}),
            }
            result.* = if (entry == 0)
                (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) != null
            else
                (try storage.admitActionAttempt(.{ .action_id = id, .runner = .bash }, 300_000, .{})) != null;
        }
        try std.testing.expectEqual(case == .ready, results[0]);
        try std.testing.expectEqual(results[0], results[1]);
    }
}

// SH-180: the stop rules, answered by the Host's rule evaluator and by SQLite over the same small worlds.
// Every integer cell takes NULL, 1 or 2; a table holds at most one row, absent or present.
// Each rule is wrapped in a count over one outer row, once as `WHERE r` and once as `WHERE NOT r`:
// the pair (1,0) is true, (0,1) is false and (0,0) is unknown.

const StopAnswer = enum { yes, no, unknown };

const cell_domain = [_]?i64{ null, 1, 2 };

/// The row whose cell `at` takes `domains[at]`: `index` is read in mixed radix, the first column lowest.
fn cellsOver(comptime domains: []const []const ?i64, index: usize) [domains.len]?i64 {
    var cells: [domains.len]?i64 = undefined;
    var rest = index;
    inline for (domains, 0..) |domain, at| {
        cells[at] = domain[rest % domain.len];
        rest /= domain.len;
    }
    return cells;
}

/// The number of rows `cellsOver` reads, one per index.
fn cellCount(comptime domains: []const []const ?i64) usize {
    comptime var count: usize = 1;
    inline for (domains) |domain| count *= domain.len;
    return count;
}

/// `width` copies of `cell_domain`, one per column.
fn cellDomains(comptime width: usize) [width][]const ?i64 {
    var domains: [width][]const ?i64 = undefined;
    for (&domains) |*domain| domain.* = &cell_domain;
    return domains;
}

/// The row whose cells are the base-3 digits of `index` over `cell_domain`.
fn stopCells(comptime width: usize, index: usize) [width]?i64 {
    const domains = comptime cellDomains(width);
    return cellsOver(&domains, index);
}

/// Index 0 is no row at all; index n > 0 is the row `stopCells(width, n - 1)`.
fn optionalStopCells(comptime width: usize, index: usize) ?[width]?i64 {
    if (index == 0) return null;
    return stopCells(width, index - 1);
}

/// Index 0 is no owed stop; index n > 0 is child_ref from `cell_domain` and settled from NULL, 0 (unsettled) or 1.
fn owedCells(index: usize) ?[2]?i64 {
    if (index == 0) return null;
    const settled = [_]?i64{ null, 0, 1 };
    return .{ cell_domain[(index - 1) % cell_domain.len], settled[(index - 1) / cell_domain.len] };
}

fn withoutAdmission(cells: ?[3]?i64) ?[4]?i64 {
    const row = cells orelse return null;
    return .{ row[0], row[1], row[2], null };
}

fn stopValue(cell: ?i64) evaluator.Value {
    return if (cell) |value| .{ .int = value } else .null;
}

fn joinedNames(comptime names: []const []const u8, comptime separator: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (names, 0..) |name, at| out = out ++ (if (at == 0) "" else separator) ++ name;
    return out;
}

fn placeholderList(comptime count: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..count) |at| out = out ++ (if (at == 0) "?" else ",?") ++ std.fmt.comptimePrint("{d}", .{at + 1});
    return out;
}

/// One table of the small world: SQLite holds its row, and the evaluator reads the same cells.
fn StopRelation(comptime name: []const u8, comptime columns: []const []const u8) type {
    return struct {
        const Self = @This();
        const width = columns.len;
        const create_sql = std.fmt.comptimePrint("CREATE TABLE {s}({s})", .{ name, joinedNames(columns, ",") });
        const delete_sql = std.fmt.comptimePrint("DELETE FROM {s}", .{name});
        const insert_sql = std.fmt.comptimePrint("INSERT INTO {s}({s}) VALUES({s})", .{ name, joinedNames(columns, ","), placeholderList(width) });

        delete: *c.sqlite3_stmt,
        insert: *c.sqlite3_stmt,
        cells: ?[width]?i64 = null,
        values: [width]evaluator.Value = undefined,
        table_rows: [1][]const evaluator.Value = undefined,

        fn open(database: *c.sqlite3) !Self {
            try sqlite.exec(database, create_sql);
            return .{ .delete = try sqlite.prepare(database, delete_sql), .insert = try sqlite.prepare(database, insert_sql) };
        }

        fn close(self: *Self) void {
            _ = c.sqlite3_finalize(self.delete);
            _ = c.sqlite3_finalize(self.insert);
        }

        /// Replaces the table's row with `cells` (null for no row), in SQLite and in the cells the evaluator reads.
        fn set(self: *Self, cells: ?[width]?i64) !void {
            _ = c.sqlite3_reset(self.delete);
            try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.delete));
            self.cells = cells;
            const row = cells orelse return;
            _ = c.sqlite3_reset(self.insert);
            for (row, 0..) |cell, at| {
                const index: c_int = @intCast(at + 1);
                if (cell) |value| {
                    try sqlite.bindI64(self.insert, index, value);
                } else {
                    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(self.insert, index));
                }
                self.values[at] = stopValue(cell);
            }
            self.table_rows[0] = &self.values;
            try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.insert));
        }

        fn table(self: *const Self) evaluator.Table {
            return .{ .name = name, .columns = columns, .rows = self.table_rows[0..if (self.cells == null) 0 else 1] };
        }

        fn dump(self: *const Self) void {
            std.debug.print("{s}={any} ", .{ name, self.cells });
        }
    };
}

const OuterAction = StopRelation("outer_action", &.{ "action_id", "session_ref" });
const OuterOperation = StopRelation("outer_operation", &.{"turn_id"});
const SessionStop = StopRelation("session_stop", &.{ "session_ref", "action_cutoff", "selected_turn_id", "admission_cutoff" });
const SessionStopOwed = StopRelation("session_stop_owed", &.{ "child_ref", "settled" });
const ActionStop = StopRelation("action_stop", &.{"target_action_id"});
const OuterMessage = StopRelation("outer_message", &.{ "admission_id", "session_ref" });
const OuterStop = StopRelation("outer_stop", &.{ "session_ref", "action_cutoff", "selected_turn_id" });
const OuterTurn = StopRelation("outer_turn", &.{"outcome_position"});
const ActionOperation = StopRelation("action_operation", &.{ "session_ref", "action_id", "acceptance_position" });

const StopFixture = struct {
    action: OuterAction,
    operation: OuterOperation,
    session: SessionStop,
    owed: SessionStopOwed,
    direct: ActionStop,
    message: OuterMessage,
    stop: OuterStop,
    turn: OuterTurn,
    selected: ActionOperation,

    fn open(database: *c.sqlite3) !StopFixture {
        return .{
            .action = try OuterAction.open(database),
            .operation = try OuterOperation.open(database),
            .session = try SessionStop.open(database),
            .owed = try SessionStopOwed.open(database),
            .direct = try ActionStop.open(database),
            .message = try OuterMessage.open(database),
            .stop = try OuterStop.open(database),
            .turn = try OuterTurn.open(database),
            .selected = try ActionOperation.open(database),
        };
    }

    fn close(self: *StopFixture) void {
        inline for (stop_fixture_names) |name| @field(self, name).close();
    }

    fn clear(self: *StopFixture) !void {
        inline for (stop_fixture_names) |name| try @field(self, name).set(null);
    }

    fn tables(self: *const StopFixture) [stop_fixture_names.len]evaluator.Table {
        var out: [stop_fixture_names.len]evaluator.Table = undefined;
        inline for (stop_fixture_names, 0..) |name, at| out[at] = @field(self, name).table();
        return out;
    }

    fn dump(self: *const StopFixture) void {
        inline for (stop_fixture_names) |name| @field(self, name).dump();
        std.debug.print("\n", .{});
    }
};

const stop_fixture_names = @typeInfo(StopFixture).@"struct".field_names;

/// `WHERE r` (or `WHERE NOT r`) counted over the outer rows named by `from`.
fn countWhere(comptime from: []const u8, comptime rule: rules.Expr, comptime negate: bool) rules.Expr {
    const prefix = if (negate) "NOT " else "";
    return rules.of("(SELECT count(*) FROM " ++ from ++ " WHERE " ++ prefix ++ "{r})", .{ .r = rule });
}

/// Plain SQLite cannot read the `@index(...)` hints that rsql translates, so the SQLite side runs the text without them.
fn sqliteText(comptime rendered: []const u8) []const u8 {
    comptime var out: []const u8 = "";
    comptime var rest: []const u8 = rendered;
    comptime while (std.mem.indexOf(u8, rest, " @index(")) |start| {
        const close = std.mem.indexOfScalarPos(u8, rest, start, ')') orelse @compileError("an @index hint with no closing parenthesis");
        out = out ++ rest[0..start];
        rest = rest[close + 1 ..];
    };
    return out ++ rest;
}

fn sqlOf(comptime expr: rules.Expr) [:0]const u8 {
    return comptime std.fmt.comptimePrint("SELECT {s}", .{sqliteText(rules.render(expr))});
}

fn countSqlite(statement: *c.sqlite3_stmt, end: ?i64, bind_end: bool) !i64 {
    _ = c.sqlite3_reset(statement);
    if (bind_end) {
        if (end) |value| {
            try sqlite.bindI64(statement, 1, value);
        } else {
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(statement, 1));
        }
    }
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
    return c.sqlite3_column_int64(statement, 0);
}

fn evalCount(expr: *const rules.Expr, world: evaluator.World, params: []const evaluator.Value) !i64 {
    const value = try evaluator.eval(expr, .{ .world = world, .params = params });
    return switch (value) {
        .int => |count| count,
        else => error.TestUnexpectedResult,
    };
}

fn answerOf(yes: i64, no: i64) !StopAnswer {
    if (yes == 1 and no == 0) return .yes;
    if (yes == 0 and no == 1) return .no;
    if (yes == 0 and no == 0) return .unknown;
    return error.TestUnexpectedResult;
}

/// One stop rule, wrapped over the outer rows `from`, with SQLite statements prepared once.
fn StopProbe(comptime from: []const u8, comptime rule: rules.Expr) type {
    return struct {
        const Self = @This();
        const yes = countWhere(from, rule, false);
        const no = countWhere(from, rule, true);

        statements: [2]*c.sqlite3_stmt,

        fn open(database: *c.sqlite3) !Self {
            return .{ .statements = .{ try sqlite.prepare(database, sqlOf(yes)), try sqlite.prepare(database, sqlOf(no)) } };
        }

        fn close(self: *Self) void {
            for (self.statements) |statement| _ = c.sqlite3_finalize(statement);
        }

        /// Answers the rule over the fixture's world, failing if SQLite and the evaluator disagree on it.
        /// `Fixture` is any world with `tables()` and `dump()`.
        fn answer(self: *const Self, fixture: anytype, end: ?i64, bind_end: bool) !StopAnswer {
            const tables = fixture.tables();
            const world: evaluator.World = .{ .tables = &tables };
            const bound = [_]evaluator.Value{stopValue(end)};
            const params: []const evaluator.Value = if (bind_end) &bound else &.{};
            const sqlite_answer = try answerOf(try countSqlite(self.statements[0], end, bind_end), try countSqlite(self.statements[1], end, bind_end));
            const rule_answer = try answerOf(try evalCount(&yes, world, params), try evalCount(&no, world, params));
            if (sqlite_answer != rule_answer) {
                std.debug.print("SQLite answers {s} and the rule evaluator answers {s}; the parameter is {?d} (bound: {}); world:", .{ @tagName(sqlite_answer), @tagName(rule_answer), end, bind_end });
                fixture.dump();
                return error.TestUnexpectedResult;
            }
            return sqlite_answer;
        }
    };
}

fn expectSplit(family: [3]usize) !void {
    try std.testing.expect(family[@backingInt(StopAnswer.yes)] > 0);
    try std.testing.expect(family[@backingInt(StopAnswer.no)] > 0);
}

test "SH-180 the stop rules answer every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var fixture = try StopFixture.open(database);
    defer fixture.close();
    var worlds: usize = 0;
    // Worlds where only an unsettled owed stop answers yes, so the owed branch is exercised, not only refused.
    var owed_only: usize = 0;

    // actionStopped: the session branch (stop of the Action's Session selecting it, or an owed stop) or the direct branch.
    // owed stops: none, or child_ref NULL, 1 or 2 with settled NULL, 0 or 1.
    // 9 Action rows x 4 operation rows x 28 session stops x 10 owed stops x 4 direct stops. admission_cutoff is not read here.
    {
        const Probe = StopProbe("outer_action action LEFT JOIN outer_operation operation ON 1=1", action_domain.actionStopped("action", "operation"));
        var probe = try Probe.open(database);
        defer probe.close();
        try fixture.clear();
        var family = [3]usize{ 0, 0, 0 };
        for (0..9) |a| for (0..4) |o| for (0..28) |s| for (0..10) |w| for (0..4) |d| {
            try fixture.action.set(stopCells(2, a));
            try fixture.operation.set(optionalStopCells(1, o));
            try fixture.session.set(withoutAdmission(optionalStopCells(3, s)));
            try fixture.owed.set(owedCells(w));
            try fixture.direct.set(optionalStopCells(1, d));
            const answer = try probe.answer(&fixture, null, false);
            family[@backingInt(answer)] += 1;
            if (answer == .yes and s == 0 and d == 0) owed_only += 1;
            worlds += 1;
        };
        try expectSplit(family);
        try std.testing.expect(owed_only > 0);
    }

    owed_only = 0;
    // sessionStopped with the admission selector: 9 Message rows x 82 session stops x 10 owed stops.
    {
        const Probe = StopProbe("outer_message m", action_domain.sessionStopped(rules.of("m.session_ref", .{}), rules.of("m.admission_id<=source_stop.admission_cutoff", .{})));
        var probe = try Probe.open(database);
        defer probe.close();
        try fixture.clear();
        var family = [3]usize{ 0, 0, 0 };
        for (0..9) |m| for (0..82) |s| for (0..10) |w| {
            try fixture.message.set(stopCells(2, m));
            try fixture.session.set(optionalStopCells(4, s));
            try fixture.owed.set(owedCells(w));
            const answer = try probe.answer(&fixture, null, false);
            family[@backingInt(answer)] += 1;
            if (answer == .yes and s == 0) owed_only += 1;
            worlds += 1;
        };
        try expectSplit(family);
        try std.testing.expect(owed_only > 0);
    }

    // stopCompleted with the NULL literal and with ?1 (NULL, 1 or 2): 27 stops x 4 turns x 28 selected Actions, times 4 ends.
    {
        const NullEnd = StopProbe("outer_stop stop LEFT JOIN outer_turn turn ON 1=1", action_domain.stopCompleted("stop", "turn", rules.of("NULL", .{})));
        const ParamEnd = StopProbe("outer_stop stop LEFT JOIN outer_turn turn ON 1=1", action_domain.stopCompleted("stop", "turn", rules.of("?1", .{})));
        var null_end = try NullEnd.open(database);
        defer null_end.close();
        var param_end = try ParamEnd.open(database);
        defer param_end.close();
        try fixture.clear();
        var family = [3]usize{ 0, 0, 0 };
        for (0..27) |x| for (0..4) |t| for (0..28) |y| {
            try fixture.stop.set(stopCells(3, x));
            try fixture.turn.set(optionalStopCells(1, t));
            try fixture.selected.set(optionalStopCells(3, y));
            family[@backingInt(try null_end.answer(&fixture, null, false))] += 1;
            worlds += 1;
            for (cell_domain) |value| {
                family[@backingInt(try param_end.answer(&fixture, value, true))] += 1;
                worlds += 1;
            }
        };
        try expectSplit(family);
    }

    // 40320 actionStopped + 7380 admission sessionStopped + 12096 stopCompleted worlds.
    try std.testing.expectEqual(@as(usize, 59796), worlds);
}

// SH-180: the consistent-input rule, over the outer Message row and the Operation and action-value rows it reads.
// Each column takes its own domain; the Message row is always present, the other two tables hold zero or one row.

/// source_kind: NULL, 1, 2 or 4. 1 and 2 both fail `= 4`, so they answer alike; 4 is the action-value branch.
const consistent_kind_domain = [_]?i64{ null, 1, 2, 4 };
/// background_position and resolution_code are only tested for NULL.
const consistent_flag_domain = [_]?i64{ null, 1 };

/// Keys that must equal a value on the other side: 1 or 2, so a mismatch is a definite 2 against 1.
const consistent_ref_domain = [_]?i64{ 1, 2 };
/// Keys the rule compares against a single value on the other side.
const consistent_fixed_domain = [_]?i64{1};

/// Message: source_action_id, session_ref, content_id, source_kind, admission_id.
const consistent_outer_domains = [_][]const ?i64{ &cell_domain, &consistent_fixed_domain, &consistent_fixed_domain, &consistent_kind_domain, &consistent_fixed_domain };
/// Operation: action_id, session_ref, background_position, resolution_code, resolution_content_id.
const consistent_operation_domains = [_][]const ?i64{ &consistent_ref_domain, &consistent_ref_domain, &consistent_flag_domain, &consistent_flag_domain, &cell_domain };
/// Action value: admission_id, action_id, content_id.
const consistent_value_domains = [_][]const ?i64{ &consistent_ref_domain, &consistent_ref_domain, &cell_domain };

const ConsistentOuter = StopRelation("outer_message", &.{ "source_action_id", "session_ref", "content_id", "source_kind", "admission_id" });
const ConsistentOperation = StopRelation("action_operation", &.{ "action_id", "session_ref", "background_position", "resolution_code", "resolution_content_id" });
const ConsistentValue = StopRelation("action_value", &.{ "admission_id", "action_id", "content_id" });

const ConsistentWorld = struct {
    message: ConsistentOuter,
    operation: ConsistentOperation,
    value: ConsistentValue,

    fn open(database: *c.sqlite3) !ConsistentWorld {
        return .{
            .message = try ConsistentOuter.open(database),
            .operation = try ConsistentOperation.open(database),
            .value = try ConsistentValue.open(database),
        };
    }

    fn close(self: *ConsistentWorld) void {
        self.message.close();
        self.operation.close();
        self.value.close();
    }

    fn tables(self: *const ConsistentWorld) [3]evaluator.Table {
        return .{ self.message.table(), self.operation.table(), self.value.table() };
    }

    fn dump(self: *const ConsistentWorld) void {
        self.message.dump();
        self.operation.dump();
        self.value.dump();
        std.debug.print("\n", .{});
    }
};

/// Index 0 is no row; index n > 0 is the row `cellsOver(domains, n - 1)`.
fn optionalCellsOver(comptime domains: []const []const ?i64, index: usize) ?[domains.len]?i64 {
    if (index == 0) return null;
    return cellsOver(domains, index - 1);
}

/// Equal and both present: SQL `=` is never true for NULL.
fn sameCell(a: ?i64, b: ?i64) bool {
    const x = a orelse return false;
    const y = b orelse return false;
    return x == y;
}

/// The source Action's background Operation resolves this Message's source_action_id (the rule's first conjunct, its EXISTS).
fn resolvedSourceMatches(outer: [5]?i64, operation: ?[5]?i64) bool {
    const row = operation orelse return false;
    return sameCell(row[0], outer[0]) and sameCell(row[1], outer[1]) and row[2] != null and row[3] != null and sameCell(row[4], outer[2]);
}

/// A source_kind 4 Message whose action value and background Operation both match it (the rule's second disjunct).
fn actionValueSourceMatches(outer: [5]?i64, operation: ?[5]?i64, value: ?[3]?i64) bool {
    const row = operation orelse return false;
    const bound = value orelse return false;
    return outer[3] == 4 and sameCell(bound[0], outer[4]) and sameCell(bound[2], outer[2]) and sameCell(bound[1], row[0]) and sameCell(row[1], outer[1]) and row[2] != null;
}

test "SH-180 the consistent-input rule answers every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var world = try ConsistentWorld.open(database);
    defer world.close();
    const Probe = StopProbe("outer_message m", sourced_input.actionConsistent("m"));
    var probe = try Probe.open(database);
    defer probe.close();

    // 12 Message rows (3 x 1 x 1 x 4 x 1), each with an Operation row absent or one of 48 (2 x 2 x 2 x 2 x 3),
    // and an action value absent or one of 12 (2 x 2 x 3): 12 x 49 x 13 = 7644 worlds.
    const outer_count = cellCount(&consistent_outer_domains);
    const operation_count = cellCount(&consistent_operation_domains) + 1;
    const value_count = cellCount(&consistent_value_domains) + 1;
    var family = [3]usize{ 0, 0, 0 };
    // Yes answers reached through each branch of the rule.
    var kind4_yes: usize = 0;
    var resolved_yes: usize = 0;
    var worlds: usize = 0;
    for (0..outer_count) |o| for (0..operation_count) |p| for (0..value_count) |v| {
        const outer = cellsOver(&consistent_outer_domains, o);
        const operation = optionalCellsOver(&consistent_operation_domains, p);
        const value = optionalCellsOver(&consistent_value_domains, v);
        try world.message.set(outer);
        try world.operation.set(operation);
        try world.value.set(value);
        const answer = try probe.answer(&world, null, false);
        family[@backingInt(answer)] += 1;
        if (answer == .yes) {
            if (actionValueSourceMatches(outer, operation, value)) kind4_yes += 1;
            if (resolvedSourceMatches(outer, operation)) resolved_yes += 1;
        }
        worlds += 1;
    };
    try expectSplit(family);
    try std.testing.expect(kind4_yes > 0);
    try std.testing.expect(resolved_yes > 0);
    try std.testing.expectEqual(@as(usize, 7644), worlds);
}

// SH-180: the external-decision rule, over the outer Approval row, the Turn row it reads and the Message that may decline it.
// The Approval and Turn rows are always present; the Message row is absent or one row.

/// admission_position: NULL, or 1, 2 or 3 around the Approval's position 2, so a NULL position never declines.
const approval_message_position_domain = [_]?i64{ null, 1, 2, 3 };
/// approval_position: NULL or 2, so the admission rule compares against an absent position too.
const approval_position_domain = [_]?i64{ null, 2 };

/// authorized is only tested against 0.
const approval_authorized_domain = [_]?i64{ 0, 1 };

/// Approval: authorized, resolution_code, background_position, session_ref, approval_position.
const approval_domains = [_][]const ?i64{ &approval_authorized_domain, &consistent_flag_domain, &consistent_flag_domain, &consistent_fixed_domain, &approval_position_domain };
/// Turn: outcome_code.
const approval_turn_domains = [_][]const ?i64{&consistent_flag_domain};
/// Message: session_ref, source_kind, admission_position.
const approval_message_domains = [_][]const ?i64{ &consistent_ref_domain, &consistent_kind_domain, &approval_message_position_domain };

const ApprovalOuter = StopRelation("outer_approval", &.{ "authorized", "resolution_code", "background_position", "session_ref", "approval_position" });
const ApprovalTurn = StopRelation("outer_turn", &.{"outcome_code"});
const ApprovalMessage = StopRelation("message_admission", &.{ "session_ref", "source_kind", "admission_position" });

const ApprovalWorld = struct {
    approval: ApprovalOuter,
    turn: ApprovalTurn,
    message: ApprovalMessage,

    fn open(database: *c.sqlite3) !ApprovalWorld {
        return .{
            .approval = try ApprovalOuter.open(database),
            .turn = try ApprovalTurn.open(database),
            .message = try ApprovalMessage.open(database),
        };
    }

    fn close(self: *ApprovalWorld) void {
        self.approval.close();
        self.turn.close();
        self.message.close();
    }

    fn tables(self: *const ApprovalWorld) [3]evaluator.Table {
        return .{ self.approval.table(), self.turn.table(), self.message.table() };
    }

    fn dump(self: *const ApprovalWorld) void {
        self.approval.dump();
        self.turn.dump();
        self.message.dump();
        std.debug.print("\n", .{});
    }
};

/// The Approval conjuncts the Message does not touch: unauthorized, unresolved, and its Turn open or the Action backgrounded.
fn approvalOpen(approval: [5]?i64, turn: [1]?i64) bool {
    return approval[0] == 0 and approval[1] == null and (turn[0] == null or approval[2] != null);
}

/// A person's or peer's Message (source_kind 1 or 2) of the Approval's Session, admitted after its position (the rule's NOT EXISTS).
fn messageDeclines(approval: [5]?i64, message: ?[3]?i64) bool {
    const row = message orelse return false;
    const kind = row[1] orelse return false;
    const admitted = row[2] orelse return false;
    const asked = approval[4] orelse return false;
    return sameCell(row[0], approval[3]) and (kind == 1 or kind == 2) and admitted > asked;
}

test "SH-180 the external-decision rule answers every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var world = try ApprovalWorld.open(database);
    defer world.close();
    const rule = comptime action_domain.externalDecisionEligible("a", "t");
    // The SQLite side strips the hint, so first prove the hint is present, exactly once, for the strip to remove.
    if (comptime std.mem.count(u8, rules.render(rule), " @index(message_admission_position)") != 1) @compileError("the external-decision rule should carry its message_admission_position hint exactly once");
    const Probe = StopProbe("outer_approval a LEFT JOIN outer_turn t ON 1=1", rule);
    var probe = try Probe.open(database);
    defer probe.close();

    // 16 Approval rows (2 x 2 x 2 x 1 x 2) x 2 Turn rows x 33 Message rows (absent, or 2 x 4 x 4 = 32): 1056 worlds.
    const approval_count = cellCount(&approval_domains);
    const turn_count = cellCount(&approval_turn_domains);
    const message_count = cellCount(&approval_message_domains) + 1;
    var family = [3]usize{ 0, 0, 0 };
    // Answers of no where the Approval is otherwise open and an admitted Message alone declines it.
    var declined_only: usize = 0;
    var worlds: usize = 0;
    for (0..approval_count) |a| for (0..turn_count) |t| for (0..message_count) |m| {
        const approval = cellsOver(&approval_domains, a);
        const turn = cellsOver(&approval_turn_domains, t);
        const message = optionalCellsOver(&approval_message_domains, m);
        try world.approval.set(approval);
        try world.turn.set(turn);
        try world.message.set(message);
        const answer = try probe.answer(&world, null, false);
        family[@backingInt(answer)] += 1;
        if (answer == .no and approvalOpen(approval, turn) and messageDeclines(approval, message)) declined_only += 1;
        worlds += 1;
    };
    try expectSplit(family);
    try std.testing.expect(declined_only > 0);
    try std.testing.expectEqual(@as(usize, 1056), worlds);
}

// SH-180: the tool-fulfillment rule, over the outer tool-call row and the Action row its result is published through.
// The call row is always present; the Action row is absent or one row, so the LEFT JOIN reads NULLs for an absent Action.

/// call: acceptance_position, rejection_content_id.
const tool_call_domains = [_][]const ?i64{ &cell_domain, &cell_domain };
/// Action: background_position, acceptance_position, background_content_id, resolution_content_id.
const tool_action_domains = [_][]const ?i64{ &cell_domain, &cell_domain, &cell_domain, &cell_domain };

const ToolCall = StopRelation("outer_call", &.{ "acceptance_position", "rejection_content_id" });
const ToolAction = StopRelation("outer_action", &.{ "background_position", "acceptance_position", "background_content_id", "resolution_content_id" });

const ToolWorld = struct {
    call: ToolCall,
    action: ToolAction,

    fn open(database: *c.sqlite3) !ToolWorld {
        return .{
            .call = try ToolCall.open(database),
            .action = try ToolAction.open(database),
        };
    }

    fn close(self: *ToolWorld) void {
        self.call.close();
        self.action.close();
    }

    fn tables(self: *const ToolWorld) [2]evaluator.Table {
        return .{ self.call.table(), self.action.table() };
    }

    fn dump(self: *const ToolWorld) void {
        self.call.dump();
        self.action.dump();
        std.debug.print("\n", .{});
    }
};

test "SH-180 the tool-fulfillment rule answers every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var world = try ToolWorld.open(database);
    defer world.close();
    // The result is published after the bound position, at content above it, each taken through the Action's fallbacks.
    const rule = comptime rules.of("{p}>?1 AND {c}>?1", .{
        .p = tool_fulfillment.position("c", "a"),
        .c = tool_fulfillment.content("c", "a"),
    });
    const Probe = StopProbe("outer_call c LEFT JOIN outer_action a ON 1=1", rule);
    var probe = try Probe.open(database);
    defer probe.close();

    // 9 call rows (3 x 3), each with the Action absent or one of 81 rows (3 x 3 x 3 x 3): 9 x 82 = 738 worlds.
    const call_count = cellCount(&tool_call_domains);
    const action_count = cellCount(&tool_action_domains) + 1;
    var family = [3]usize{ 0, 0, 0 };
    // Yes answers where the call's acceptance position is NULL, so the Action's fallback supplies the position.
    var fallback_yes: usize = 0;
    var worlds: usize = 0;
    for (0..call_count) |call_index| for (0..action_count) |action_index| {
        const call_cells = cellsOver(&tool_call_domains, call_index);
        const action_cells = optionalCellsOver(&tool_action_domains, action_index);
        try world.call.set(call_cells);
        try world.action.set(action_cells);
        const answer = try probe.answer(&world, 1, true);
        family[@backingInt(answer)] += 1;
        if (answer == .yes and call_cells[0] == null) fallback_yes += 1;
        worlds += 1;
    };
    try expectSplit(family);
    try std.testing.expect(family[@backingInt(StopAnswer.unknown)] > 0);
    try std.testing.expect(fallback_yes > 0);
    try std.testing.expectEqual(@as(usize, 738), worlds);
}

// SH-180: the CASE rule, over one outer row with three nullable columns; an absent row is unknown for both wrappers.

/// a, b and c: NULL, 0, 1, 2 or 3, so the first arm, its unknown fall-through and the ELSE all occur.
const case_domain = [_]?i64{ null, 0, 1, 2, 3 };
const case_domains = [_][]const ?i64{ &case_domain, &case_domain, &case_domain };

const CaseOuter = StopRelation("outer_case", &.{ "a", "b", "c" });

const CaseWorld = struct {
    outer: CaseOuter,

    fn open(database: *c.sqlite3) !CaseWorld {
        return .{ .outer = try CaseOuter.open(database) };
    }

    fn close(self: *CaseWorld) void {
        self.outer.close();
    }

    fn tables(self: *const CaseWorld) [1]evaluator.Table {
        return .{self.outer.table()};
    }

    fn dump(self: *const CaseWorld) void {
        self.outer.dump();
        std.debug.print("\n", .{});
    }
};

test "SH-180 a CASE rule answers every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var world = try CaseWorld.open(database);
    defer world.close();
    const rule = comptime rules.of("CASE WHEN o.a=1 THEN o.b WHEN o.a IS NULL THEN 0 ELSE o.c END>1", .{});
    const Probe = StopProbe("outer_case o", rule);
    var probe = try Probe.open(database);
    defer probe.close();

    // 5 x 5 x 5 rows of the outer table, or no row: 126 worlds.
    const row_count = cellCount(&case_domains) + 1;
    var family = [3]usize{ 0, 0, 0 };
    var worlds: usize = 0;
    for (0..row_count) |index| {
        try world.outer.set(optionalCellsOver(&case_domains, index));
        const answer = try probe.answer(&world, null, false);
        family[@backingInt(answer)] += 1;
        worlds += 1;
    }
    try expectSplit(family);
    try std.testing.expect(family[@backingInt(StopAnswer.unknown)] > 0);
    try std.testing.expectEqual(@as(usize, 126), worlds);
}

// SH-180: a scalar subquery, over the outer Message row and a table of up to two session_stop rows.

/// A table of up to two rows, each absent or one of the cells `set` is given, in SQLite and in the rows the evaluator reads.
fn TwoRowRelation(comptime name: []const u8, comptime columns: []const []const u8) type {
    return struct {
        const Self = @This();
        const width = columns.len;
        const create_sql = std.fmt.comptimePrint("CREATE TABLE {s}({s})", .{ name, joinedNames(columns, ",") });
        const delete_sql = std.fmt.comptimePrint("DELETE FROM {s}", .{name});
        const insert_sql = std.fmt.comptimePrint("INSERT INTO {s}({s}) VALUES({s})", .{ name, joinedNames(columns, ","), placeholderList(width) });

        delete: *c.sqlite3_stmt,
        insert: *c.sqlite3_stmt,
        count: usize = 0,
        values: [2][width]evaluator.Value = undefined,
        table_rows: [2][]const evaluator.Value = undefined,

        fn open(database: *c.sqlite3) !Self {
            try sqlite.exec(database, create_sql);
            return .{ .delete = try sqlite.prepare(database, delete_sql), .insert = try sqlite.prepare(database, insert_sql) };
        }

        fn close(self: *Self) void {
            _ = c.sqlite3_finalize(self.delete);
            _ = c.sqlite3_finalize(self.insert);
        }

        /// Replaces the table's rows with the present ones of `rows`, in slot order.
        fn set(self: *Self, rows: [2]?[width]?i64) !void {
            _ = c.sqlite3_reset(self.delete);
            try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.delete));
            self.count = 0;
            for (rows) |maybe_row| {
                const row = maybe_row orelse continue;
                _ = c.sqlite3_reset(self.insert);
                for (row, 0..) |cell, at| {
                    const index: c_int = @intCast(at + 1);
                    if (cell) |value| {
                        try sqlite.bindI64(self.insert, index, value);
                    } else {
                        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_bind_null(self.insert, index));
                    }
                    self.values[self.count][at] = stopValue(cell);
                }
                try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(self.insert));
                self.table_rows[self.count] = &self.values[self.count];
                self.count += 1;
            }
        }

        fn table(self: *const Self) evaluator.Table {
            return .{ .name = name, .columns = columns, .rows = self.table_rows[0..self.count] };
        }

        fn dump(self: *const Self) void {
            std.debug.print("{s}={any} ", .{ name, self.table_rows[0..self.count] });
        }
    };
}

const ScalarStops = TwoRowRelation("session_stop", &.{ "session_ref", "admission_cutoff" });

const ScalarWorld = struct {
    message: OuterMessage,
    stops: ScalarStops,

    fn open(database: *c.sqlite3) !ScalarWorld {
        return .{ .message = try OuterMessage.open(database), .stops = try ScalarStops.open(database) };
    }

    fn close(self: *ScalarWorld) void {
        self.message.close();
        self.stops.close();
    }

    fn tables(self: *const ScalarWorld) [2]evaluator.Table {
        return .{ self.message.table(), self.stops.table() };
    }

    fn dump(self: *const ScalarWorld) void {
        self.message.dump();
        self.stops.dump();
        std.debug.print("\n", .{});
    }
};

const scalar_admission_domain = [_]?i64{ null, 2 };
const scalar_outer_domains = [_][]const ?i64{ &scalar_admission_domain, &consistent_ref_domain };
const scalar_stop_domains = [_][]const ?i64{ &cell_domain, &cell_domain };

/// Whether a stop row belongs to the Message's Session: its session_ref is the Message's, and NULL matches nothing.
fn stopOf(outer: [2]?i64, row: ?[2]?i64) bool {
    const stop = row orelse return false;
    const session = outer[1] orelse return false;
    return stop[0] == session;
}

/// Two stops of the Message's Session with equal cutoffs, NULL included: the ORDER BY ties, and both give the same value.
fn stopTie(outer: [2]?i64, rows: [2]?[2]?i64) bool {
    if (!stopOf(outer, rows[0]) or !stopOf(outer, rows[1])) return false;
    return rows[0].?[1] == rows[1].?[1];
}

test "SH-180 a scalar-subquery rule answers every small world as SQLite does" {
    var raw: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &raw));
    const database = raw.?;
    defer _ = c.sqlite3_close(database);
    var world = try ScalarWorld.open(database);
    defer world.close();
    // The Message's admission_id must exceed the Session's newest stop cutoff, or 0 when it has no stop.
    const beyond_newest = comptime rules.of("m.admission_id>coalesce((SELECT s.admission_cutoff FROM session_stop s WHERE s.session_ref=m.session_ref ORDER BY s.admission_cutoff DESC LIMIT 1),0)", .{});
    const Probe = StopProbe("outer_message m", beyond_newest);
    var probe = try Probe.open(database);
    defer probe.close();

    // 4 Message rows (2 x 2), and each of two stop slots absent or one of 9 rows (3 x 3): 4 x 10 x 10 = 400 worlds.
    const outer_count = cellCount(&scalar_outer_domains);
    const slot_count = cellCount(&scalar_stop_domains) + 1;
    var family = [3]usize{ 0, 0, 0 };
    var two_matches: usize = 0;
    var ties: usize = 0;
    var worlds: usize = 0;
    for (0..outer_count) |o| for (0..slot_count) |a| for (0..slot_count) |b| {
        const outer = cellsOver(&scalar_outer_domains, o);
        const rows = [2]?[2]?i64{ optionalCellsOver(&scalar_stop_domains, a), optionalCellsOver(&scalar_stop_domains, b) };
        try world.message.set(outer);
        try world.stops.set(rows);
        worlds += 1;
        if (stopTie(outer, rows)) ties += 1;
        const answer = try probe.answer(&world, null, false);
        family[@backingInt(answer)] += 1;
        if (stopOf(outer, rows[0]) and stopOf(outer, rows[1])) two_matches += 1;
    };
    try expectSplit(family);
    try std.testing.expect(two_matches > 0);
    try std.testing.expect(ties > 0);
    try std.testing.expectEqual(@as(usize, 400), worlds);
}
