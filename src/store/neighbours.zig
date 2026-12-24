const std = @import("std");
const testing = @import("testing.zig");
const db = @import("engine.zig");

pub var engine: ?testing.Engine = null;
var active = false;
var sample: usize = 0;
pub threadlocal var rows: u64 = 0;

pub fn Inventory(comptime sql: []const u8) type {
    return struct {
        comptime {
            @setEvalBranchQuota(100 * sql.len + 100_000);
            const marker = "rui-growth\x1f" ++ sql ++ "\x1c";
            const bytes = marker[0..marker.len].*;
            @export(&bytes, .{ .name = std.fmt.comptimePrint("growth_{x}", .{std.hash.Wyhash.hash(0, sql)}) });
        }
    };
}

pub fn mysql() bool {
    return active and engine == .mysql;
}

pub fn start(e: *db.Engine, stmt: ?db.Statement) db.Failure!u64 {
    if (!active) return 0;
    rows = 0;
    if (mysql()) return e.mysql.handlerReads();
    return @import("engine/Sqlite.zig").testVmSteps(stmt.?);
}

pub fn record(e: *db.Engine, comptime sql: []const u8, stmt: ?db.Statement, before: u64) db.Failure!void {
    if (!active) return;
    const work = if (mysql()) try e.mysql.finishMeasurement(before) else @import("engine/Sqlite.zig").testVmSteps(stmt.?) -% @as(u32, @intCast(before));
    const Peak = struct {
        const statement = sql;
        threadlocal var last: usize = 0;
        threadlocal var best: f64 = 0;
    };
    const rate = @as(f64, @floatFromInt(work)) / @as(f64, @floatFromInt(@max(rows, 1)));
    if (Peak.last == sample and rate <= Peak.best) return;
    Peak.last = sample;
    Peak.best = rate;
    emit(Peak.statement, work);
}

fn emit(sql: []const u8, work: u64) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sql, &digest, .{});
    std.debug.print("W {s} {d} {d}\n", .{ std.fmt.bytesToHex(digest[0..5].*, .lower), work, rows });
}

pub fn run(mixed: bool, n: usize) !void {
    for (if (mixed) mixed_cases else waiting_cases) |name| {
        std.debug.print("CASE {d} {s} {s}\n", .{ n, if (mixed) "mixed" else "waiting", name });
        for (@import("builtin").test_functions) |scenario| {
            if (!std.mem.eql(u8, scenario.name, name)) continue;
            sample += 1;
            active = true;
            defer active = false;
            try scenario.func();
            break;
        } else return error.UnknownScenario;
    }
}

test "query growth with neighbouring chats" {
    const target = std.mem.span(std.c.getenv("RUI_NEIGHBOURS") orelse return error.SkipZigTest);
    engine = std.meta.stringToEnum(testing.Engine, target).?;
    defer engine = null;
    for ([_]bool{ false, true }) |mixed| {
        for ([_]usize{ 32, 512 }) |n| try testing.replay(engine.?, mixed, n);
    }
}

const mixed_cases: []const []const u8 = &.{
    "store.sqlite_tests.history_import.test.an imported user Message keeps its images, stored as a live Message's parts are",
    "store.tests.activity.test.a one-row page of a person's Messages costs the same steps after 10 or 10,000 received ones, in rounds",
    "store.tests.agent.test.configure parent refuses every widening field, missing or ended parents and parent on update",
    "store.tests.full.test.Full attributes unbound Messages to the earliest covering stop",
    "store.tests.historical.test.request settings snapshot a missing, saved or replaced prefix seal",
    "store.tests.message.test.creating Message replay reads independently of Session history in rounds",
    "store.tests.model_admission.test.model admission skips Sessions of a provider the Host does not serve",
    "store.tests.model_admission.test.the dispatch work read fences a Store whose blocked Operation's calls fail the tool outcome rule",
    "store.tests.obligation.test.obligation frontier preserves eligible admission times when clocks step backward",
    "store.tests.obligation.test.obligation projection recomputes a dirty forest together in either head order",
    "store.tests.session_list.test.SL-4: changed Session pages include eligible creator ancestors",
    "store.tests.session_list.test.a since listing answers only the Sessions changed since its token, or everything",
    "store.tests.skills.test.skills initial catalog equal to an earlier Session's shares its content and starts the conversation",
};

const waiting_cases: []const []const u8 = &.{
    "store.archive_tests.test.Archived window equals the Archived membership over the archive's edge cases",
    "store.engine_contract.test.SH-205 plan members intern content once per set and reuse rows the lookup found",
    "store.engine_contract.test.SH-205 widths one and sixteen fit the scalar read, write and commit trips",
    "store.engine_contract.test.SH-206 a key-list read answers each listed key that has a row, in one statement, on every engine",
    "store.retry_tests.test.Session retry replays one receipt across competing commands and restart",
    "store.sqlite_tests.history_import.test.an imported head opens one floored compaction, in the open Turn or in one pinned to the import's newest admission",
    "store.sqlite_tests.history_import.test.an imported tool result keeps its images, stored as a live result's parts are",
    "store.sqlite_tests.history_import.test.no model call is retried in a Session while its import runs",
    "store.tests.action.test.APV-4 publication rollback leaves no partial rows",
    "store.tests.action.test.a forwarded denial before Stop admits final input once on the Action Session",
    "store.tests.action.test.stale binding in an action settlement unit fails that item and leaves the lane usable",
    "store.tests.activity.test.a web search call shows as its line, in the conversation and the activity, at its own position",
    "store.tests.activity.test.every kind of Conversation entry a model is given has an Activity row at its position",
    "store.tests.activity.test.grouped Activity checks a batch closed by a background Action at its original publication",
    "store.tests.activity.test.reasoning cursors cross sparse and private packed pages in both directions",
    "store.tests.agents_md.test.agents md the Store answers for every captured directory, however many the Session holds",
    "store.tests.agents_md.test.an AGENTS.md file or bound skill a database team deleted reaches the model as its stand-in and an AGENTS.md file is captured again, and a private one answers SessionDamaged to every request without fencing",
    "store.tests.compaction.test.an open-responses Session with no compaction instructions compacts with a Host summary",
    "store.tests.compaction.test.compaction pressure counts only the latest usage, and only when the request shares its binding, across model visits",
    "store.tests.controls.test.a control marks its durable acceptance while it holds the Store, only when it commits an acceptance",
    "store.tests.controls.test.accepted stop remains discoverable without a control hint",
    "store.tests.effort.test.effort refusal eligibility excludes a source refused by any Operation",
    "store.tests.historical.test.a request reads its settings in one round and its history and tools in one more",
    "store.tests.historical.test.a small tool group's results arrive with its history row, and a group past sixteen results reads the rest after them",
    "store.tests.historical.test.an output item with more parts than a page holds reads the rest from its next part",
    "store.tests.mail.test.Session mail input completes a positioned ending without repeating Activity",
    "store.tests.model_admission.test.a request start reads the first history round from where its caller remembers the Session resuming, with the admission or after it, and a stale memory costs only that round",
    "store.tests.model_admission.test.model admission oracle deepens a failed compaction beside a continuation and inherits its accepted floor",
    "store.tests.model_admission.test.picked message skips deleted retry successors and drops a deleted retry",
    "store.tests.model_admission.test.the plain reads and the admission rule select what the scoped selection statements derive, Session by Session, in every admission state",
    "store.tests.model_admission.test.the plain reads and the consistency rule judge each open Turn as the scoped idle statements do, Session by Session",
    "store.tests.model_call.test.model_call derives frozen model and usage from the resolved Operation",
    "store.tests.model_facts.test.saved model facts replace generations and hide removed ids",
    "store.tests.model_settlement.test.an item with more content than a batch holds saves each part's own text, and shares repeated ones",
    "store.tests.model_settlement.test.valid and rejected call populations grow independently",
    "store.tests.obligation.test.a gone Stop retires the deleted child after reopen without losing frozen results",
    "store.tests.observation.test.Message observation keeps bounded newest Action recovery across continuation and completion",
    "store.tests.report.test.Full preserves rejected model interruption targets as canonical u64 text",
    "store.tests.report.test.compound report preparation can cancel and restarts stale pressure before visitor output",
    "store.tests.report.test.served work intents imply admission across permission and control states",
    "store.tests.retry.test.failure facts mark only displaced model attempts and close without a fifth attempt",
    "store.tests.retry.test.retry settlement adds actual entropy after the provider deadline",
    "store.tests.skills.test.skills reload settles catalog and result atomically across faults retry replay and no-op",
    "store.tests.tool_set.test.SH-175 configure resolves names through the lane's effective declaration, and a Host-shadowed app tool narrows no parent",
    "store.tests.tool_set.test.SH-192 a passed wait whose app call already resolved only ends, and a deleted Action takes its wait with it",
    "store.tests.tool_set.test.SH-195 a cut-off safe call is offered again under its id while it has restarts left, then fails at its limit; a stopped one is not",
    "store.tests.tool_set.test.loaded tools configure defaults equality membership and reachability, and every tool set's detail lists its members by owner",
    "store.tests.turn.test.while new Turns are held, waiting input joins only an open Turn",
};
