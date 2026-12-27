const std = @import("std");
const testing = @import("../testing.zig");
const Store = @import("../Store.zig").Store;
const count = testing.queryU64;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const old_store = @import("../old_store.zig");
const digest = @import("../../content_string.zig").digest;
const outbox = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) VALUES";
const edge = "UPDATE session SET parent_ref='rhvzwc',parent_seq=3 WHERE session_ref='d8mv7p';";
const tree = edge ++ "UPDATE session SET parent_ref='brhkcj',parent_seq=2 WHERE session_ref='rhvzwc';";
const fixed_id = "UPDATE store SET store_id='11111111111111111111111111111111';";

fn open(case: *testing.Case, db: *Store, tmp: *std.testing.TmpDir, sql: old_store.FormatSql) !void {
    try old_store.openAt(case, db, tmp, std.testing.io, &.{ .format = 175, .sql = sql });
}

test "mail upgrade accepts empty format 175 and preserves all lane floors" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try old_store.openAt(case, &db, &tmp, std.testing.io, &.{ .format = 175, .baseline_rows = false, .sql = .neutral("UPDATE store_lane SET outbox_id_mark=4321,birth_id_mark=7654;") });
            defer db.close() catch unreachable;
            try equal(4321, try count(&db, "SELECT min(outbox_id_mark) FROM store_lane", .{}));
            try equal(7654, try count(&db, "SELECT last_seq FROM session_publication", .{}));
            try equal(0, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        }
    }.run);
}

const mail = @import("../domain/mail.zig");
const hop = @import("mail.zig").hop;
const Tree = @import("../domain/tree_mail.zig").Hook;

fn settle(db: *Store) !void {
    var hook: Tree = .{};
    for (0..100) |_| {
        const page = try @import("../transition.zig").apply(db.testingLane(), mail.Discover, null, .{});
        if (page.len == 0) return;
        for (page.keys[0..page.len]) |key| {
            try hop(db, &key.sender, &key.target, &hook, true);
            try hop(db, &key.sender, &key.target, &hook, false);
        }
    }
    return error.MailDidNotConverge;
}

const MessageCut = enum { pending, accepted, refused, occupied, finished };

fn content(comptime field: []const u8, comptime id: u64, comptime bytes: []const u8) []const u8 {
    return std.fmt.comptimePrint("INSERT INTO content(content_id,digest,byte_length,private,{s}) VALUES({d},X'{x}',{d},0,X'{x}');", .{ field, id, &digest(bytes), bytes.len, bytes });
}

const text = "old mail";
const delivered = "Delivered to rhvzwc.";
fn messageRows(comptime field: []const u8, comptime cut: MessageCut) [:0]const u8 {
    @setEvalBranchQuota(500000);
    const local = "rui.core/message_agent/1";
    const key = "rui.core/message/11111111111111111111111111111111/rhvzwc/3/brhkcj/2/1";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &hash, .{});
    const proof = std.fmt.comptimePrint("X'{x}'", .{&hash});
    const command = "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,primary_content_id) VALUES";
    const received = switch (cut) {
        .pending => "",
        .occupied => command ++ "('" ++ local ++ "',2,'rhvzwc'," ++ zeros ++ ",1,'',0,0,10,NULL),('" ++ key ++ "',2,'rhvzwc'," ++ proof ++ ",0,'command_key_taken',0,0,11,NULL);",
        .refused => command ++ "('" ++ local ++ "',2,'rhvzwc'," ++ proof ++ ",0,'session_archiving',0,0,10,NULL);",
        .accepted, .finished => content(field, 102, text) ++ command ++ "('" ++ local ++ "',2,'rhvzwc'," ++ proof ++ ",1,'',0,0,10,102);" ++
            "INSERT INTO admission(admission_id,session_ref,command_key,admitted_at,source_kind,content_id,admission_position,sender_session_ref) VALUES(3,'rhvzwc','" ++ local ++ "',123,2,102,2,'brhkcj');" ++
            "UPDATE session_state SET next_position=3 WHERE session_ref='rhvzwc';",
    };
    const finished = if (cut == .finished) content(field, 103, delivered) ++ "UPDATE session_outbox SET answer=1;UPDATE action_operation SET resolution_code='succeeded',resolution_content_id=103,acceptance_position=6,resolved_at=123 WHERE action_id=1;" else "";
    return fixed_id ++ content(field, 100, "message_agent") ++ content(field, 101, "{\"id\":\"rhvzwc\",\"text\":\"" ++ text ++ "\"}") ++
        "UPDATE model_output_item SET name_content_id=100,arguments_content_id=101 WHERE operation_id=2 AND call_ordinal=0;" ++
        "UPDATE action_operation SET peer_outbox_id=50 WHERE action_id=1;" ++
        outbox ++ "('brhkcj',2,'rhvzwc',3,50,'brhkcj',2,1,'message');" ++ received ++ finished;
}

pub const pending_mysql_mail = messageRows("head", .pending) ++ edge ++ outbox ++
    "('rhvzwc',3,'d8mv7p',1,1,'rhvzwc',3,1,'stop');";

test "MySQL mail upgrade lets the Host recreate a missing Store row when the outbox is empty" {
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try old_store.openAt(&.{ .engine = .mysql }, &db, &tmp, std.testing.io, &.{ .format = 175, .sql = .neutral("DELETE FROM store WHERE slot=1;") });
    defer db.close() catch unreachable;
    try equal(1, try count(&db, "SELECT count(*) FROM store WHERE slot=1", .{}));
    try equal(0, try count(&db, "SELECT count(*) FROM session_mail", .{}));
}

fn messageTrace(case: *testing.Case, cut: MessageCut) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    const sql: old_store.FormatSql = switch (cut) {
        inline else => |c| .{ .per_engine = .{ .sqlite = comptime messageRows("payload", c), .mysql = comptime messageRows("head", c) } },
    };
    try open(case, &db, &tmp, sql);
    defer db.close() catch unreachable;
    const claim_id = try count(&db, "SELECT peer_outbox_id FROM action_operation WHERE action_id=1", .{});
    if (cut == .pending) {
        try expect(claim_id > 50);
        try equal(0, try count(&db, "SELECT count(*) FROM session_received", .{}));
    } else {
        try equal(50, claim_id);
        try equal(50, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref='brhkcj' AND target_ref='rhvzwc'", .{}));
    }
    try equal(@as(u64, @intFromBool(cut != .pending and cut != .finished)), try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
    try settle(&db);
    const failed = cut == .occupied or cut == .refused;
    const result: []const u8 = switch (cut) {
        .occupied => "Rui could not send this Message: its command key is already taken. Nothing was sent.",
        .refused => "Rui could not send this Message: the Session is archiving. Nothing was sent.",
        else => delivered,
    };
    try equal(1, try count(&db, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=1 AND c.digest=?1 AND a.resolution_code=?2", .{ testing.Blob{ .bytes = &digest(result) }, @as([]const u8, if (failed) "failed" else "succeeded") }));
    try equal(@as(u64, @intFromBool(!failed)), try count(&db, "SELECT count(*) FROM admission a JOIN content c ON c.content_id=a.content_id WHERE a.source_kind=2 AND c.digest=?1", .{testing.Blob{ .bytes = &digest(text) }}));
}

test "mail upgrade remaps pending Message claims and echoes accepted and refused original claims" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(MessageCut)) |cut| try messageTrace(case, cut);
        }
    }.run);
}

test "mail upgrade seeds wake debt bottom up and preserves positioned input" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |positioned| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                const positioned_sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome) VALUES(1000,'rhvzwc','d8mv7p','ending',1,2,0,1,'applied');UPDATE session_state SET next_position=3 WHERE session_ref='rhvzwc';";
                const ending = tree ++ outbox ++ "('d8mv7p',1,'rhvzwc',3,50,'d8mv7p',1,1,";
                try open(case, &db, &tmp, if (positioned) .neutral(ending ++ "'input');" ++ positioned_sql ++ outbox ++ "('rhvzwc',3,'brhkcj',2,51,'d8mv7p',1,1,'event');") else .neutral(ending ++ "'ending');"));
                defer db.close() catch unreachable;
                try equal(2, try count(&db, "SELECT count(*) FROM session_child WHERE retired=0 AND since=(SELECT min(admitted_at) FROM admission)", .{}));
                try equal(2, try count(&db, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail e JOIN session_mail o ON o.sender_ref=e.sender_ref AND o.outbox_id>e.outbox_id WHERE e.kind IN ('input','ending') AND o.kind='owed'", .{}));
                try settle(&db);
                try equal(1, try count(&db, "SELECT count(*) FROM session_inbox WHERE target_ref='rhvzwc' AND position=2 AND frame_content_id IS NOT NULL", .{}));
                try equal(2, try count(&db, "SELECT count(*) FROM session_inbox WHERE source_id=1 AND kind='ending'", .{}));
                try equal(1, try count(&db, "SELECT count(*) FROM admission WHERE source_kind=2", .{}));
            }
        }
    }.run);
}

fn approvalTrace(case: *testing.Case, start: *const old_store.Start, pending: u64, times: [2]u64) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    {
        try old_store.openAt(case, &db, &tmp, std.testing.io, start);
        defer db.close() catch unreachable;
        try equal(pending, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='approval'", .{}));
        try settle(&db);
    }
    try old_store.reopen(case, &db, &tmp, std.testing.io);
    defer db.close() catch unreachable;
    try equal(0, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='approval'", .{}));
    try equal(2, try count(&db, "SELECT count(*) FROM session_inbox WHERE kind='approval' AND position IS NOT NULL AND frame_content_id IS NOT NULL", .{}));
    try equal(0, try count(&db, "SELECT count(*) FROM admission WHERE session_ref='rhvzwc'", .{}));

    const activity = @import("../Store.zig").activityPageForTesting;
    var request: @import("../../protocol.zig").ActivityPage = .{ .kinds = .initOne(.approval_requested) };
    try request.session.set("brhkcj");
    const child = try activity(&db, request);
    try request.session.set("rhvzwc");
    const parent = try activity(&db, request);
    try equal(2, child.count);
    try equal(2, parent.count);
    for (times, 0..) |at, i| {
        const original = child.items[i];
        const forwarded = parent.items[i];
        try equal(i + 1, original.value.approval_requested.action);
        try equal(1793781730, original.at);
        try testing.expectApproval(original.value.approval_requested, forwarded.value.approval_requested);
        try equal(at, forwarded.at);
    }
    try testing.exec(&db, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,frame_content_id) SELECT 900,target_ref,'v948er',kind,9999,900,frame_content_id FROM session_inbox WHERE kind='approval' ORDER BY inbox_id LIMIT 1", .{});
    try equal(1, try count(&db, "SELECT count(*) FROM session_inbox WHERE source_ref='v948er'", .{}));
}

test "mail upgrade freezes pending and positioned approval times without admitting a Message" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            const origin = "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref='brhkcj';" ++
                "UPDATE model_call SET resolved_at=1793781730 WHERE operation_id=2;" ++
                "UPDATE action_operation SET decided_at=1793781740 WHERE action_id=1;";
            try approvalTrace(case, &.{ .format = 123, .sql = .neutral(origin ++
                "INSERT INTO session_link(link_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at) VALUES" ++
                "(500,'rhvzwc','brhkcj',1,1,2,0,1793781735),(501,'rhvzwc','brhkcj',1,2,NULL,0,NULL);" ++
                "UPDATE session SET next_position=3 WHERE session_ref='rhvzwc';") }, 1, .{ 1793781730, 1793781730 });

            const stamped = origin ++ "UPDATE session SET parent_seq=3 WHERE session_ref='brhkcj';" ++
                "UPDATE action_operation SET created_at=1793781731 WHERE action_id=1;";
            try approvalTrace(case, &.{ .format = 175, .sql = .neutral(stamped ++
                "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id) VALUES(500,'rhvzwc','brhkcj','approval',1);" ++
                outbox ++ "('brhkcj',2,'rhvzwc',3,501,'brhkcj',2,2,'approval');") }, 2, .{ 1793781731, 1793781730 });
            try approvalTrace(case, &.{ .format = 175, .sql = .neutral(stamped ++
                "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome) VALUES" ++
                "(500,'rhvzwc','brhkcj','approval',1,2,1793781735,'applied'),(501,'rhvzwc','brhkcj','approval',2,3,1793781736,'applied');" ++
                "UPDATE session_state SET next_position=4 WHERE session_ref='rhvzwc';") }, 0, .{ 1793781731, 1793781730 });
        }
    }.run);
}

test "mail upgrade recognizes a committed Stop and encodes its outstanding successor exactly" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try open(case, &db, &tmp, .neutral(fixed_id ++ edge ++ outbox ++
                "('rhvzwc',3,'d8mv7p',1,1,'rhvzwc',3,1,'stop'),('rhvzwc',3,'d8mv7p',1,2,'rhvzwc',3,2,'stop');" ++
                "UPDATE command SET command_key='rui.core/do/stop/11111111111111111111111111111111/d8mv7p/1/rhvzwc/3/1',session_ref='d8mv7p',target='d8mv7p',parent_caused=1 WHERE command_key='fixture-stop';" ++
                "UPDATE store_lane SET outbox_id_mark=123456789;"));
            var opened = true;
            defer if (opened) db.close() catch unreachable;
            const cause: @import("../mail_value.zig").StopCause = .{ .origin = .{ .ref = "rhvzwc".*, .id = 3 }, .position = 2 };
            const frame = try cause.encode();
            try equal(1, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{"rhvzwc"}));
            try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop' AND inline_value=?1 AND outbox_id=123456790", .{testing.Blob{ .bytes = &frame }}));
            var hook: Tree = .{};
            try hop(&db, "rhvzwc", "d8mv7p", &hook, true);
            for (0..2) |_| {
                try db.close();
                opened = false;
                try old_store.reopen(case, &db, &tmp, std.testing.io);
                opened = true;
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{}));
                try equal(2, try count(&db, "SELECT count(*) FROM command WHERE parent_caused=1 AND session_ref=?1", .{"d8mv7p"}));
            }
            try settle(&db);
            try equal(2, try count(&db, "SELECT count(*) FROM command WHERE parent_caused=1 AND session_ref=?1", .{"d8mv7p"}));
        }
    }.run);
}

const zeros = "X'" ++ "0000000000000000000000000000000000000000000000000000000000000000" ++ "'";
const siblings = "UPDATE session SET parent_ref='brhkcj',parent_seq=2 WHERE session_ref IN ('d8mv7p','rhvzwc');" ++
    "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) VALUES('brhkcj',2,'d8mv7p',1),('brhkcj',2,'rhvzwc',3);";
fn owed(comptime values: []const u8) [:0]const u8 {
    return "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,origin_ref,origin_seq,kind,outbox_id,cause_position,since,answer) SELECT child_ref,child_seq,sender_ref,sender_seq,child_ref,child_seq,'owed'," ++ values ++ " FROM session_child;";
}
const prefix = siblings ++ owed("1,1,10,1") ++ owed("2,2,11,NULL");

test "mail upgrade handles tied positions, edge receipts, exact reservations and stale births" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            const when: u64 = 0x0102030405060708;
            try open(case, &db, &tmp, .neutral(prefix ++ owed("3,3,72623859790382856,NULL") ++
                "UPDATE session_child SET last_mail_id=2 WHERE child_ref='d8mv7p';" ++
                "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) VALUES('brhkcj',2,'v948er',500),('brhkcj',2,'v948er',501);" ++
                "INSERT INTO birth_reservation(target_ref,birth_id,command_key,input_digest,source,sender_ref,sender_birth,request_id) VALUES('v948er',500,'reservation'," ++ zeros ++ ",'attached_agent','brhkcj',2,700);"));
            defer db.close() catch unreachable;
            try equal(1, try count(&db, "SELECT count(*) FROM session_child WHERE child_birth=500 AND retired=0", .{}));
            try equal(1, try count(&db, "SELECT count(*) FROM session_child WHERE child_birth=501 AND retired=1", .{}));
            try equal(2, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{"d8mv7p"}));
            try equal(1, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{"rhvzwc"}));
            var buf: [256]u8 = undefined;
            const value: @import("../mail_value.zig").Inline = .{ .number = when };
            try equal(2, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND inline_value=?1 AND outbox_id>701", .{testing.Blob{ .bytes = try value.encode(&buf) }}));
            try equal(5, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try settle(&db);
            try equal(0, try count(&db, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
        }
    }.run);
}

test "mail upgrade fails closed on experimental creation, holes, cycles and id exhaustion" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(enum { create, hole, cycle, exhausted })) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                const sql: old_store.FormatSql = switch (damage) {
                    .create => .neutral(outbox ++ "('rhvzwc',3,'d8mv7p',1,1,'rhvzwc',3,1,'create');"),
                    .hole => .neutral(prefix ++ owed("3,3,12,0")),
                    .cycle => .neutral(prefix ++ "UPDATE session SET parent_ref='d8mv7p',parent_seq=1 WHERE session_ref='brhkcj';"),
                    .exhausted => .neutral(prefix ++ "UPDATE store_lane SET outbox_id_mark=9223372036854775806;"),
                };
                var built = try old_store.build(std.testing.io, case.engine, &tmp, &.{ .format = 175, .sql = sql });
                defer built.deinit();
                const expected = switch (damage) {
                    .create => error.OutstandingSessionCreate,
                    .hole => error.NonContiguousMailPrefix,
                    .cycle => error.CyclicSessionParents,
                    .exhausted => error.MailIdExhausted,
                };
                try std.testing.expectError(expected, built.checkMailUpgradeGuards());
                try equal(175, try built.storedFormat());
                try std.testing.expectError(expected, built.checkMailUpgradeGuards());
            }
        }
    }.run);
}

test "mail upgrade relays quiet confirmations and events without creating wake debt" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |forwarded| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                const quiet = tree ++ "UPDATE turn SET outcome_code='cancelled',outcome_content_id=NULL WHERE turn_id=1;UPDATE command SET selected_turn_id=1,parent_caused=1 WHERE command_key='fixture-stop';";
                const relayed = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome) VALUES(1000,'rhvzwc','d8mv7p','ending',1,2,1,1,'applied');UPDATE session_state SET next_position=3 WHERE session_ref='rhvzwc';";
                try open(case, &db, &tmp, if (forwarded) .neutral(quiet ++ relayed ++ outbox ++ "('rhvzwc',3,'brhkcj',2,50,'d8mv7p',1,1,'event');") else .neutral(quiet ++ outbox ++ "('d8mv7p',1,'rhvzwc',3,50,'d8mv7p',1,1,'ending');"));
                defer db.close() catch unreachable;
                try equal(0, try count(&db, "SELECT count(*) FROM session_child WHERE child_birth=1 AND since IS NOT NULL", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM session WHERE birth_id<>2 AND obligation_since IS NOT NULL", .{}));
                const wanted: []const u8 = if (forwarded) "event" else "ending";
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind=?1", .{wanted}));
                try settle(&db);
                try equal(2, try count(&db, "SELECT count(*) FROM session_inbox WHERE source_id=1 AND frame_content_id IS NOT NULL", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM admission WHERE source_kind=2", .{}));
            }
        }
    }.run);
}

test "mail upgrade handles missing origins and a gone Stop without aliasing a reused ref" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try open(case, &db, &tmp, .neutral(edge ++ outbox ++ "('d8mv7p',1,'rhvzwc',3,50,'v948er',0,37,'event'),('rhvzwc',3,'d8mv7p',101,50,'rhvzwc',3,5,'stop');"));
            defer db.close() catch unreachable;
            var buf: [256]u8 = undefined;
            const value: @import("../mail_value.zig").Inline = .{ .gone = 50 };
            try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply' AND inline_value=?1", .{testing.Blob{ .bytes = try value.encode(&buf) }}));
            try equal(2, try count(&db, "SELECT count(*) FROM session_received WHERE through_id=50", .{}));
            try settle(&db);
            try equal(0, try count(&db, "SELECT count(*) FROM session_inbox", .{}));
            try equal(1, try count(&db, "SELECT count(*) FROM session_child WHERE retired=0", .{}));
        }
    }.run);
}
