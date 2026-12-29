const std = @import("std");
const core = @import("../Store.zig");
const Store = core.Store;
const testing = @import("../testing.zig");
const shared = @import("../tests.zig");
const facts = @import("../domain/session_facts.zig");
const readiness = @import("../domain/readiness.zig").Probe.statement_query;
const ReadAccess = @import("../domain/reads.zig").ReadAccess;

const sequence = "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) ";
pub const sizes = [_]usize{ 1, 32, 512 };

pub const Work = struct {
    first: ?u64 = null,

    pub fn check(self: *Work, count: u64) !void {
        try std.testing.expect(count > 0);
        if (self.first == null) self.first = count;
        errdefer std.debug.print("scoped work grew from {d} to {d}\n", .{ self.first.?, count });
        try std.testing.expect(count <= self.first.? + 32);
    }
};

fn read(case: *testing.Case, db: *Store, work: *Work, comptime S: type, args: S.Args, result: anytype) !void {
    var counter: testing.ReadWork = .{};
    try counter.begin(case, db);
    defer counter.cancel();
    const entry = try core.enterFixture(db.testingLane(), .none);
    defer entry.release();
    var reader: ReadAccess = .open(&entry);
    defer reader.deinit();
    if (comptime S.cardinality == .each) {
        reader.readEach(S, args, 1, result);
    } else {
        reader.read(S, args, result);
    }
    try reader.run();
    try work.check(try counter.finish());
}

fn One(comptime S: type) type {
    return struct {
        row: ?S.Row = null,

        pub fn visit(self: *@This(), row: *const S.Row) bool {
            self.row = row.*;
            return true;
        }
    };
}

fn otherCommands(db: *Store, size: usize) !void {
    try testing.exec(db, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) " ++ sequence ++
        "SELECT value+100000,2,value+100000,zeroblob(32),1,'accepted',0,0,value+100000 FROM sequence", .{size});
}

test "scoped lookups for Full Message exclusions ignore other Sessions' commands" {
    const messages = @import("../domain/report.zig").full_messages;
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var work: Work = .{};
            for (sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                defer db.close() catch unreachable;
                const ref = try testing.configureTestSession(&db, "config");
                try testing.submitTestMessage(&db, &tmp, "input", "queued", ref.slice(), "input");
                try otherCommands(&db, size);
                try testing.HistoryStats.analyzed.apply(&db);
                var found: One(messages) = .{};
                try read(case, &db, &work, messages, .{ .session = ref.slice(), .admission_position = 0 }, &found);
                try std.testing.expectEqualStrings("queued", found.row.?.command_key.slice());
                try std.testing.expect(found.row.?.excluding_stop == null);
            }
        }
    }.run);
}

test "scoped lookups for continuation and head selection stay bounded with and without stops" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |heavy| {
                var continuation: Work = .{};
                var selection: Work = .{};
                for (sizes) |size| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var db: Store = undefined;
                    try testing.testingStore(case, &db, &tmp, std.testing.io);
                    defer db.close() catch unreachable;
                    const ref = try testing.configureTestSession(&db, "config");
                    try testing.submitTestMessage(&db, &tmp, "start", "start", ref.slice(), "start");
                    const binding = (try db.admitModelAttempt(.message, .{})).?.permit.binding;
                    const operation = binding.operation_id;
                    try shared.settleCallsForTesting(&db, &tmp, binding, "refused-call", &.{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
                    if (heavy) {
                        try testing.withoutForeignKeys(&db, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++ sequence ++
                            "SELECT value+100000,3,value+100000,zeroblob(32),1,'accepted',0,0,value+100000,value+100000,value+100000,0,0,1,1,0 FROM sequence", .{size});
                    } else {
                        try otherCommands(&db, size);
                    }
                    try testing.HistoryStats.analyzed.apply(&db);
                    var ready: One(readiness) = .{};
                    try read(case, &db, &continuation, readiness, .{ .from = ref.slice(), .every = true, .limit = 1 }, &ready);
                    try std.testing.expectEqual(operation, ready.row.?.continuation.?.get());
                    var head: One(facts.session_facts) = .{};
                    try read(case, &db, &selection, facts.session_facts, facts.named(&.{ref.slice()[0..6].*}), &head);
                    try std.testing.expectEqual(operation, head.row.?.operation.?.get());
                    try std.testing.expect(!head.row.?.selected);
                }
            }
        }
    }.run);
}

const command = @import("../domain/command.zig");

fn otherActions(db: *Store, size: usize) !void {
    try testing.withoutForeignKeys(db, "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,decided_at) " ++ sequence ++
        "SELECT value+100000,value+100000,0,value+100000,1,1,1,1 FROM sequence", .{size});
}

test "scoped lookups count cancellable actions only in the stopped Session" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var work: Work = .{};
            for (sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                defer db.close() catch unreachable;
                const ref = try testing.configureTestSession(&db, "target");
                try otherActions(&db, size);
                try testing.withoutForeignKeys(&db, "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,decided_at) VALUES(1,1,0,?1,1,1,1,1)", .{ref.slice()});
                var result: command.stop_target.Result = null;
                try read(case, &db, &work, command.stop_target, .{ .session = ref.slice() }, &result);
                try std.testing.expectEqual(1, result.?.cancellable);
                try std.testing.expect(!result.?.in_flight);
            }
        }
    }.run);
}

pub fn otherLanes(db: *Store, size: usize, ref: []const u8) !void {
    try testing.withoutForeignKeys(db, "INSERT INTO session(session_ref,workspace,provider,revision,created_at,created_seq,birth_id,workspace_digest,workspace_key,app_lane) " ++ sequence ++
        "SELECT value+100000,workspace,provider,revision,created_at,value+100000,value+100000,workspace_digest,workspace_key,value+100000 FROM session CROSS JOIN sequence WHERE session_ref=?2", .{ size, ref });
    try otherActions(db, size);
}

test "scoped lookups poll one app lane behind ordinary actions and other waiting lanes" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var ordinary: Work = .{};
            var waiting: Work = .{};
            for (sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                defer db.close() catch unreachable;
                const ref = try testing.configureTestSession(&db, "target");
                try testing.exec(&db, "UPDATE session SET app_lane=session_ref", .{});
                try otherLanes(&db, size, ref.slice());
                try poll(case, &db, ref.slice(), &ordinary);
                try testing.exec(&db, "UPDATE action_operation SET app_wait_ms=1000,app_wait_until=1000", .{});
                try poll(case, &db, ref.slice(), &waiting);
            }
        }

        fn poll(case: *testing.Case, db: *Store, ref: []const u8, work: *Work) !void {
            var counter: testing.ReadWork = .{};
            try counter.begin(case, db);
            defer counter.cancel();
            const handle: [32]u8 = @splat('a');
            try std.testing.expect(try db.claimAppCall(ref, &.{.{ .name = try .from("ask"), .digest = @splat(1) }}, &handle, 1, .{}) == .idle);
            try work.check(try counter.finish());
        }
    }.run);
}

test "scoped lookups replay a Stop with and without an interruption among other Sessions' calls" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var hit: Work = .{};
            var work: Work = .{};
            for (sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                defer db.close() catch unreachable;
                try testing.withoutForeignKeys(&db, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++ sequence ++
                    "SELECT value,value,value+100000,1,value,1,0,1,'answer',1,1,10000 FROM sequence", .{size});
                try testing.withoutForeignKeys(&db, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window,interrupted_by_command_key) VALUES(900001,900001,'800001',1,1,1,0,1,'interrupted',1,1,10000,'match')", .{});
                var result: command.stop_interrupted.Result = null;
                try read(case, &db, &work, command.stop_interrupted, .{ .key = "stopped" }, &result);
                try std.testing.expect(result == null);
                try read(case, &db, &hit, command.stop_interrupted, .{ .key = "match" }, &result);
                try std.testing.expectEqual(900001, result.?.operation_id.get());
            }
        }
    }.run);
}

test "scoped lookups resume after a mail pair and acknowledge only its matching receipt" {
    const mail = @import("../domain/mail.zig");
    const transition = @import("../transition.zig");
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var discovery: Work = .{};
            var tail: Work = .{};
            var receipt: Work = .{};
            for (sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                defer db.close() catch unreachable;
                const insert = "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value) ";
                try testing.HistoryStats.beforeSeed(&db);
                defer testing.HistoryStats.restore(&db);
                for ([_][]const u8{ "700000", "700000", "700001", "100001" }, 1..) |sender, id| {
                    const target: []const u8 = if (id == 4) "800002" else "800001";
                    try testing.exec(&db, insert ++ "VALUES(?1,1,?2,2,?3,'event',zeroblob(3))", .{ sender, target, id });
                    if (id == 1) try testing.HistoryStats.analyzed.apply(&db);
                }
                try testing.exec(&db, insert ++ sequence ++ "SELECT value+100000,1,'800001',2,value+100,'event',zeroblob(3) FROM sequence", .{size});
                try testing.exec(&db, insert ++ sequence ++ "SELECT value+100000,1,value+100000,2,value+1000,'event',zeroblob(3) FROM sequence", .{size});
                const token: mail.DeliveryToken = .{ .address = .{ .pair = .{ .from = .{ .ref = "700000".*, .id = 1 }, .to = .{ .ref = "800001".*, .id = 2 } }, .id = 1 } };
                var counter: testing.ReadWork = .{};
                defer counter.cancel();
                try counter.begin(case, &db);
                const page = try transition.apply(db.testingLane(), mail.Discover, .{ .sender = try .from(&token.address.pair.from.ref), .target = try .from(&token.address.pair.to.ref) }, .{});
                try discovery.check(try counter.finish());
                try std.testing.expectEqual(2, page.len);
                try std.testing.expectEqualStrings("700001", &page.keys[0].sender);
                try std.testing.expectEqualStrings("800002", &page.keys[1].target);
                try counter.begin(case, &db);
                const end = try transition.apply(db.testingLane(), mail.Discover, .{ .sender = try .from(&page.keys[1].sender), .target = try .from(&page.keys[1].target) }, .{});
                try tail.check(try counter.finish());
                try std.testing.expectEqual(0, end.len);
                var wrong = token;
                wrong.address.id = 2;
                wrong.address.pair.to.id += 1;
                try counter.begin(case, &db);
                try transition.apply(db.testingLane(), mail.Forget, &.{ wrong, token, token }, .{});
                try receipt.check(try counter.finish());
                try std.testing.expectEqual(1, try testing.queryU64(&db, "SELECT count(*) FROM session_mail WHERE delivered=1", .{}));
                try std.testing.expectEqual(1, try testing.queryU64(&db, "SELECT delivered FROM session_mail WHERE outbox_id=1", .{}));
            }
        }
    }.run);
}
