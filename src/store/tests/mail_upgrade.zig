const std = @import("std");
const testing = @import("../testing.zig");
const fixtures = @import("../tests.zig");
const Store = @import("../Store.zig").Store;
const count = testing.queryU64;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const convert = testing.convertMail;

fn open(case: *testing.Case, db: *Store, tmp: *std.testing.TmpDir, plain: bool) !void {
    if (plain) try testing.bootstrapPlain(tmp);
    try testing.testingStore(case, db, tmp, std.testing.io);
    db.testing_legacy_mail = true;
}

test "mail upgrade accepts empty format 175 and preserves all lane floors" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |plain| {
                if (plain and case.engine == .mysql) continue;
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var db: Store = undefined;
                try open(case, &db, &tmp, plain);
                defer db.close() catch unreachable;
                try testing.exec(&db, "UPDATE store_lane SET outbox_id_mark=4321,birth_id_mark=7654", .{});
                try convert(&db);
                try equal(4321, try count(&db, "SELECT min(outbox_id_mark) FROM store_lane", .{}));
                try equal(7654, try count(&db, "SELECT last_seq FROM session_publication", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            }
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

fn messageTrace(case: *testing.Case, plain: bool, cut: MessageCut) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try open(case, &db, &tmp, plain);
    defer db.close() catch unreachable;
    const one = try fixtures.configurePeerSender(&db, "source");
    const two = try testing.configureTestSession(&db, "destination");
    const text = "old mail \x00 sent twice?";
    const binding = try fixtures.proposeMessageAgent(&db, &tmp, one.slice(), two.slice(), text);
    const sent = (try db.sendAgentMessage(binding, two.slice(), .{})).queued;
    const pending = (try db.nextDeliveryOnPair(sent)).?;
    if (cut == .occupied) try testing.exec(&db, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,2,?2,?3,1,'',0,0,1000000)", .{ pending.local_key.slice(), two.slice(), testing.Blob{ .bytes = &@import("../../content_string.zig").digest("taken") } });
    if (cut != .pending) {
        const failure: @import("../domain/skills.zig").MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = "missing skill" } } };
        _ = try testing.applyMessage(&db, &pending, if (cut == .refused) &failure else null, .{});
        if (cut == .finished) try expect(try db.recordReceipt((try db.readReceipt(&pending)).?, .{}));
    }
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var legacy: Store = undefined;
    try testing.StoreFork.openCurrent(case, &db, &tmp, &legacy, &other);
    legacy.testing_legacy_mail = true;
    defer legacy.close() catch unreachable;
    try testing.drainPeerMail(&legacy);
    try convert(&db);
    const claim_id = try count(&db, "SELECT peer_outbox_id FROM action_operation WHERE action_id=?1", .{binding.action_id});
    if (cut == .pending) {
        try expect(claim_id > sent.id);
        try equal(0, try count(&db, "SELECT count(*) FROM session_received", .{}));
    } else {
        try equal(sent.id, claim_id);
        try equal(sent.id, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1 AND target_ref=?2", .{ one.slice(), two.slice() }));
    }
    try equal(@as(u64, @intFromBool(cut != .pending and cut != .finished)), try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
    try settle(&db);
    inline for (.{
        "SELECT count(*) FROM admission WHERE source_kind=2",
        "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'",
        "SELECT count(*) FROM action_operation WHERE resolution_code='failed'",
        "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL",
    }) |sql| try equal(try count(&legacy, sql, .{}), try count(&db, sql, .{}));
    try equal(1, try count(&db, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
    var buf: [128]u8 = undefined;
    const result = switch (cut) {
        .occupied => "Rui could not send this Message: its command key is already taken. Nothing was sent.",
        .refused => "missing skill Nothing was sent.",
        else => try std.fmt.bufPrint(&buf, "Delivered to {s}.", .{two.slice()}),
    };
    const digest = @import("../../content_string.zig").digest;
    for ([_]*Store{ &legacy, &db }) |store| {
        try equal(1, try count(store, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE c.digest=?1", .{testing.Blob{ .bytes = &digest(result) }}));
        if (cut != .occupied and cut != .refused) try equal(1, try count(store, "SELECT count(*) FROM admission a JOIN content c ON c.content_id=a.content_id WHERE a.source_kind=2 AND c.digest=?1", .{testing.Blob{ .bytes = &digest(text) }}));
    }
}

test "mail upgrade remaps pending Message claims and echoes accepted and refused original claims" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(MessageCut)) |cut| try messageTrace(case, false, cut);
            if (case.engine == .sqlite) try messageTrace(case, true, .pending);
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
                try open(case, &db, &tmp, positioned and case.engine == .sqlite);
                defer db.close() catch unreachable;
                const root = try testing.configureTestSession(&db, "root");
                const parent = try testing.configureTestSession(&db, "parent");
                const child = try testing.configureTestSession(&db, "child");
                try testing.attach(&db, root.slice(), parent.slice());
                try testing.attach(&db, parent.slice(), child.slice());
                try testing.answerTestTurn(&db, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
                if (positioned) {
                    try testing.exec(&db, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome) SELECT 1000,?1,?2,'ending',turn_id,1,0,1,'applied' FROM turn WHERE session_ref=?2", .{ parent.slice(), child.slice() });
                    try testing.exec(&db, "UPDATE session_state SET next_position=2 WHERE session_ref=?1", .{parent.slice()});
                    try testing.exec(&db, "UPDATE session_outbox SET kind='input' WHERE kind='ending'", .{});
                }
                var tmp2 = std.testing.tmpDir(.{});
                defer tmp2.cleanup();
                var old: Store = undefined;
                try testing.StoreFork.openCurrent(case, &db, &tmp, &old, &tmp2);
                old.testing_legacy_mail = true;
                defer old.close() catch unreachable;
                try testing.drainPeerMail(&old);
                try testing.handDelete(&db, "DELETE FROM session_child WHERE child_ref=?1", .{child.slice()});
                try convert(&db);
                try equal(2, try count(&db, "SELECT count(*) FROM session_child WHERE retired=0 AND since=(SELECT min(admitted_at) FROM admission)", .{}));
                try equal(2, try count(&db, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail e JOIN session_mail o ON o.sender_ref=e.sender_ref AND o.outbox_id>e.outbox_id WHERE e.kind IN ('input','ending') AND o.kind='owed'", .{}));
                try settle(&db);
                if (positioned) try equal(1, try count(&db, "SELECT count(*) FROM session_inbox WHERE position=1 AND message_delivered=1 AND frame_content_id IS NOT NULL", .{}));
                inline for (.{ "SELECT count(*) FROM session_inbox WHERE position IS NOT NULL", "SELECT count(*) FROM admission WHERE source_kind=2", "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL" }) |sql| try equal(try count(&old, sql, .{}), try count(&db, sql, .{}));
            }
        }
    }.run);
}

test "mail upgrade freezes pending approvals without admitting them" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try open(case, &db, &tmp, false);
            defer db.close() catch unreachable;
            const parent = try testing.configureTestSession(&db, "parent");
            const child = try fixtures.configureTestSessionAsk(&db, "child");
            try testing.attach(&db, parent.slice(), child.slice());
            try testing.submitTestMessage(&db, &tmp, "ask", "ask", child.slice(), "request");
            const binding = (try db.admitNextModelAttempt(.{})).?.permit.binding;
            try fixtures.settleTwoActionsForTesting(&db, &tmp, binding, "approval");
            try testing.exec(&db, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id) SELECT 500,target_ref,origin_ref,'approval',cause_position FROM session_outbox WHERE kind='approval' ORDER BY outbox_id LIMIT 1", .{});
            try testing.handDelete(&db, "DELETE FROM session_outbox WHERE cause_position=(SELECT source_id FROM session_inbox WHERE inbox_id=500)", .{});
            try convert(&db);
            try equal(2, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='approval'", .{}));
            try settle(&db);
            try equal(2, try count(&db, "SELECT count(*) FROM session_inbox WHERE kind='approval' AND position IS NOT NULL AND frame_content_id IS NOT NULL", .{}));
            try equal(0, try count(&db, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
            try testing.exec(&db, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome,frame_content_id) SELECT 900,target_ref,'v948er',kind,9999,900,applied_at,outcome,frame_content_id FROM session_inbox WHERE kind='approval' ORDER BY inbox_id LIMIT 1", .{});
            try equal(1, try count(&db, "SELECT count(*) FROM session_inbox WHERE source_ref='v948er'", .{}));
        }
    }.run);
}

test "mail upgrade recognizes a committed Stop and encodes its outstanding successor exactly" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try open(case, &db, &tmp, false);
            var opened = true;
            defer if (opened) db.close() catch unreachable;
            const parent = try testing.configureTestSession(&db, "parent");
            const child = try testing.configureTestSession(&db, "child");
            try testing.attach(&db, parent.slice(), child.slice());
            const one = try fixtures.completeSessionStop("one", parent.slice());
            try expect(db.stopSession(&one, .{}) == .accepted);
            const applied = (try db.nextDelivery()).?;
            try equal(.applied, db.receiveStop(&applied, .{}));
            const two = try fixtures.completeSessionStop("two", parent.slice());
            try expect(db.stopSession(&two, .{}) == .accepted);
            try testing.exec(&db, "UPDATE store_lane SET outbox_id_mark=123456789", .{});
            const position = try count(&db, "SELECT max(cause_position) FROM session_outbox WHERE kind='stop'", .{});
            const cause: @import("../mail_value.zig").StopCause = .{ .origin = .{ .ref = parent.slice()[0..6].*, .id = applied.row.origin_seq }, .position = position };
            const frame = try cause.encode();
            try convert(&db);
            try equal(applied.row.outbox_id.get(), try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{parent.slice()}));
            try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop' AND inline_value=?1 AND outbox_id=123456790", .{testing.Blob{ .bytes = &frame }}));
            var hook: Tree = .{};
            try hop(&db, parent.slice(), child.slice(), &hook, true);
            for (0..2) |_| {
                try db.close();
                opened = false;
                try testing.testingStore(case, &db, &tmp, std.testing.io);
                opened = true;
                try @import("../Store.zig").activateMailForTesting(&db);
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{}));
                try equal(2, try count(&db, "SELECT count(*) FROM command WHERE parent_caused=1 AND session_ref=?1", .{child.slice()}));
            }
            try settle(&db);
            try equal(2, try count(&db, "SELECT count(*) FROM command WHERE parent_caused=1 AND session_ref=?1", .{child.slice()}));
        }
    }.run);
}

const publish_owed = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind,since,answer) SELECT child_ref,child_seq,sender_ref,sender_seq,?1,child_ref,child_seq,?1,'owed',?2,nullif(?3,2) FROM session_child WHERE retired=0";

test "mail upgrade handles tied positions, edge receipts, exact reservations and stale births" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try open(case, &db, &tmp, false);
            defer db.close() catch unreachable;
            const parent = try testing.configureTestSession(&db, "parent");
            const a = try testing.configureTestSession(&db, "first");
            const b = try testing.configureTestSession(&db, "second");
            try testing.attach(&db, parent.slice(), a.slice());
            try testing.attach(&db, parent.slice(), b.slice());
            try testing.exec(&db, publish_owed, .{ 1, 10, 1 });
            try testing.exec(&db, publish_owed, .{ 2, 11, 2 });
            const when: u64 = 0x0102030405060708;
            try testing.exec(&db, publish_owed, .{ 3, when, 2 });
            try testing.exec(&db, "UPDATE session_child SET last_mail_id=2 WHERE child_ref=?1", .{a.slice()});
            try testing.exec(&db, "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT session_ref,birth_id,'v948er',500 FROM session WHERE session_ref=?1", .{parent.slice()});
            try testing.exec(&db, "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT session_ref,birth_id,'v948er',501 FROM session WHERE session_ref=?1", .{parent.slice()});
            try testing.exec(&db, "INSERT INTO birth_reservation(target_ref,birth_id,command_key,input_digest,source,sender_ref,sender_birth,request_id) SELECT 'v948er',500,'reservation',?2,'attached_agent',session_ref,birth_id,700 FROM session WHERE session_ref=?1", .{ parent.slice(), testing.Blob{ .bytes = &@as([32]u8, @splat(0)) } });
            try convert(&db);
            try equal(1, try count(&db, "SELECT count(*) FROM session_child WHERE child_seq=500 AND retired=0", .{}));
            try equal(1, try count(&db, "SELECT count(*) FROM session_child WHERE child_seq=501 AND retired=1", .{}));
            try equal(2, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{a.slice()}));
            try equal(1, try count(&db, "SELECT through_id FROM session_received WHERE sender_ref=?1", .{b.slice()}));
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
                var db: Store = undefined;
                try open(case, &db, &tmp, false);
                defer db.close() catch unreachable;
                if (damage == .create) {
                    _ = try @import("creation.zig").postConfigure(&db);
                } else {
                    const parent = try testing.configureTestSession(&db, "parent");
                    const child = try testing.configureTestSession(&db, "child");
                    try testing.attach(&db, parent.slice(), child.slice());
                    try testing.exec(&db, publish_owed, .{ 1, 10, 1 });
                    try testing.exec(&db, publish_owed, .{ 2, 11, 2 });
                    switch (damage) {
                        .create => unreachable,
                        .hole => try testing.exec(&db, publish_owed, .{ 3, 12, 0 }),
                        .cycle => try testing.attach(&db, child.slice(), parent.slice()),
                        .exhausted => try testing.exec(&db, "UPDATE store_lane SET outbox_id_mark=9223372036854775806", .{}),
                    }
                }
                const rows = try count(&db, "SELECT count(*) FROM session_outbox", .{});
                const expected = switch (damage) {
                    .create => error.OutstandingSessionCreate,
                    .hole => error.NonContiguousMailPrefix,
                    .cycle => error.CyclicSessionParents,
                    .exhausted => error.MailIdExhausted,
                };
                try std.testing.expectError(expected, convert(&db));
                try equal(rows, try count(&db, "SELECT count(*) FROM session_outbox", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM session_received", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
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
                try open(case, &db, &tmp, false);
                defer db.close() catch unreachable;
                const root = try testing.configureTestSession(&db, "grandparent");
                const parent = try testing.configureTestSession(&db, "parent");
                const child = try testing.configureTestSession(&db, "child");
                try testing.attach(&db, root.slice(), parent.slice());
                try testing.attach(&db, parent.slice(), child.slice());
                try testing.submitTestMessage(&db, &tmp, "task", "task", child.slice(), "question");
                const turn = (try db.admitNextModelAttempt(.{})).?.permit.binding.turn_id;
                const stop = try fixtures.completeSessionStop("quiet", parent.slice());
                try expect(db.stopSession(&stop, .{}) == .accepted);
                try testing.deliverStop(&db, &(try db.nextDelivery()).?);
                if (forwarded) try expect(try testing.deliverChildEnding(&db, turn, .{}));
                try convert(&db);
                try equal(0, try count(&db, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
                try equal(0, try count(&db, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
                const wanted: []const u8 = if (forwarded) "event" else "ending";
                try equal(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind=?1", .{wanted}));
                try settle(&db);
                try equal(2, try count(&db, "SELECT count(*) FROM session_inbox WHERE source_id=?1 AND frame_content_id IS NOT NULL", .{turn}));
                try equal(0, try count(&db, "SELECT count(*) FROM admission WHERE session_ref<>?1", .{child.slice()}));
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
            try open(case, &db, &tmp, false);
            defer db.close() catch unreachable;
            const parent = try testing.configureTestSession(&db, "parent");
            const child = try testing.configureTestSession(&db, "child");
            try testing.attach(&db, parent.slice(), child.slice());
            try testing.exec(&db, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) SELECT child_ref,child_seq,sender_ref,sender_seq,50,'v948er',0,37,'event' FROM session_child", .{});
            try testing.exec(&db, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) SELECT sender_ref,sender_seq,child_ref,child_seq+100,50,sender_ref,sender_seq,5,'stop' FROM session_child", .{});
            try convert(&db);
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
