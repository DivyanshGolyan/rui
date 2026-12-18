const std = @import("std");
const testing = @import("../testing.zig");
const store = @import("../Store.zig");
const access = @import("../access.zig");
const actions = @import("../domain/action.zig");
const creation = @import("../domain/creation.zig");
const skills = @import("../domain/skills.zig");
const content = @import("../domain/content.zig");
const wire = @import("../../content_custody.zig");
const peer = @import("../domain/peer.zig");
const commands = @import("../domain/command.zig");
const fixtures = @import("../tests.zig");
const connection = @import("../../connection.zig");
const bounded = @import("../../bounded.zig");
const Ref = bounded.Bounded(@import("../../session_id.zig").bytes);
const Label = bounded.Bounded(@import("../../tool_presentation.zig").max_label_bytes);

fn save(storage: *store.Store, request: *const creation.Request) !void {
    const Insert = struct {
        pub const Guards = error{};
        request: *const creation.Request,

        pub fn step(self: *@This(), r: anytype, _: u32) !fixtures.TestingAsk {
            r.resetDeclarations();
            try creation.save(r, self.request);
            return .commit;
        }
    };
    const entry = try store.enter(storage.testingLane(), .none);
    defer entry.release();
    var insert: Insert = .{ .request = request };
    try fixtures.TestingScript(Insert).run(&entry, &insert);
}

fn issueBirth(storage: *store.Store, request: ?*creation.Request) !u64 {
    const Issue = struct {
        pub const Guards = error{};
        request: ?*creation.Request,
        seq: u64 = 0,

        pub fn step(self: *@This(), r: anytype, _: u32) !fixtures.TestingAsk {
            r.resetDeclarations();
            self.seq = try r.identity(.birth_id);
            if (self.request) |pending| {
                pending.key.target.seq = self.seq;
                try creation.save(r, pending);
            }
            return .commit;
        }
    };
    const entry = try store.enter(storage.testingLane(), .none);
    defer entry.release();
    var issue: Issue = .{ .request = request };
    try fixtures.TestingScript(Issue).run(&entry, &issue);
    return issue.seq;
}

fn load(storage: *store.Store, arena: std.mem.Allocator, key: creation.Key) !creation.Request {
    const entry = try store.enter(storage.testingLane(), .none);
    defer entry.release();
    var reader: access.Access(.read, error{}) = .open(&entry);
    defer reader.deinit();
    const loading = try creation.load(&reader, arena, key);
    try reader.run();
    try loading.readContent(&reader);
    try reader.run();
    return loading.finish();
}

test "creation request preserves each source, receipt, frozen settings and ordered captures" {
    try testing.forEachEngine(roundTrip);
}

fn roundTrip(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const sender = try testing.configureTestSession(&storage, "sender");
    const seq = try testing.queryU64(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{sender.slice()});
    const tools = try testing.queryU64(&storage, "SELECT tool_set_id FROM session WHERE session_ref=?1", .{sender.slice()});
    const text = try testing.queryU64(&storage, "SELECT min(content_id) FROM content WHERE private=0 AND form=0", .{});
    const other = try testing.queryU64(&storage, "SELECT max(content_id) FROM content WHERE private=0 AND form=0", .{});
    const length = try testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{text});
    const other_length = try testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{other});
    const captures = [_]creation.Capture{
        .{ .kind = .skill, .name_or_directory = "review", .content_id = text, .bytes = length },
        .{ .kind = .skill, .name_or_directory = "build", .content_id = other, .bytes = other_length },
        .{ .kind = .agents_md, .name_or_directory = "/", .content_id = other, .bytes = other_length },
        .{ .kind = .agents_md, .name_or_directory = "/work", .content_id = text, .bytes = length },
        .{ .kind = .agents_md, .name_or_directory = "/work/λ", .content_id = other, .bytes = other_length },
    };
    var request: creation.Request = .{
        .key = .{ .sender = .{ .ref = sender.slice()[0..6].*, .seq = seq }, .target = .{ .ref = "v948er".*, .seq = seq + 1 }, .outbox_id = 1 },
        .source = .configure,
        .creator = sender.slice()[0..6].*,
        .command_key = try .from("config\x00key"),
        .input_digest = @splat(0x7e),
        .workspace_digest = @splat(0xa1),
        .settings = .{
            .workspace = try .from("/work/λ"),
            .workspace_key = seq,
            .provider = connection.Name.parse("work").?,
            .codec = .@"openai-responses/3",
            .model = try .from("model-a"),
            .instructions_id = @intCast(text),
            .tool_set_id = tools,
            .revision = 1,
        },
    };
    try expectRoundTrip(&storage, &request);
    request.source = .message;
    request.key.target = .{ .ref = "k7m2qx".*, .seq = seq + 2 };
    request.key.outbox_id = 2;
    request.command_key = try .from("message");
    try testing.submitTestMessageParts(&storage, &tmp, "multipart", sender.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
    request.task_content_id = try testing.queryU64(&storage, "SELECT content_id FROM admission WHERE command_key='multipart'", .{});
    request.captures = &captures;
    request.creator = request.key.sender.ref;
    request.settings.app_lane = try Ref.from(sender.slice());
    request.settings.output_schema_id = @intCast(other);
    request.settings.compaction_instructions_id = @intCast(text);
    request.settings.metadata_id = @intCast(other);
    request.settings.loaded_tool_set_id = tools;
    request.settings.app_tool_set_id = tools;
    request.settings.permission_mode = 1;
    request.settings.compaction_trigger = 123;
    request.settings.output_reservation = 0;
    request.settings.reasoning_effort = .high;
    request.settings.label = try Label.from("child");
    request.settings.discover_mcp = true;
    request.settings.follow_defaults = false;
    request.compaction_choice = false;
    request.supplied_instructions = true;
    request.offer = .{ .key = 7, .set = 9 };
    request.catalog = .{ .catalog_content_id = other, .content_id = text, .text = .{ .bytes = length } };
    try expectRoundTrip(&storage, &request);
    request.source = .attached_agent;
    request.task_content_id = other;
    request.key.target = .{ .ref = "rhvzwc".*, .seq = seq + 3 };
    request.key.outbox_id = 3;
    request.command_key = try .from("attached");
    request.action = .{ .action_id = 12, .parent_operation_id = 23, .turn_id = 34 };
    try expectRoundTrip(&storage, &request);
    request.source = .standalone_agent;
    request.key.target = .{ .ref = "d8mv7p".*, .seq = seq + 4 };
    request.key.outbox_id = 4;
    request.command_key = try .from("standalone");
    request.action.?.choice = .{ .model = try .from("model-b"), .connection = connection.Name.parse("saved").? };
    try expectRoundTrip(&storage, &request);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var wrong = request.key;
    wrong.sender.seq += 1;
    try std.testing.expectError(error.CorruptStore, load(&storage, arena.allocator(), wrong));
    try testing.exec(&storage, "UPDATE session_create SET capture_count=capture_count+1 WHERE target_ref=?1", .{@as([]const u8, &request.key.target.ref)});
    try std.testing.expectError(error.CorruptStore, load(&storage, arena.allocator(), request.key));
    try testing.exec(&storage, "UPDATE session_create SET capture_count=capture_count-1 WHERE target_ref=?1", .{@as([]const u8, &request.key.target.ref)});
    try testing.exec(&storage, "UPDATE session_create_capture SET ordinal=6 WHERE target_ref=?1 AND ordinal=2", .{@as([]const u8, &request.key.target.ref)});
    try std.testing.expectError(error.CorruptStore, load(&storage, arena.allocator(), request.key));
}

fn expectRoundTrip(storage: *store.Store, expected: *const creation.Request) !void {
    try save(storage, expected);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const codec = @import("../domain/frozen_creation.zig");
    const bytes = try codec.encode(arena.allocator(), expected);
    const decoded = try codec.decode(arena.allocator(), bytes, codec.FrozenCreation);
    try std.testing.expectEqualDeep(expected.*, decoded);
    try std.testing.expectError(error.CorruptStore, codec.decode(arena.allocator(), bytes[0 .. bytes.len - 1], codec.FrozenCreation));
    const actual = try load(storage, arena.allocator(), expected.key);
    const install = @import("../domain/configuration.zig").Creation.of(&actual);
    try std.testing.expect(install.settings == &actual.settings);
    try std.testing.expectEqualDeep(expected.key.target, install.birth);
    try std.testing.expectEqualDeep(if (expected.source == .standalone_agent) null else expected.key.sender, install.parent);
    try std.testing.expectEqualDeep(expected.creator, install.creator);
    try std.testing.expectEqual(expected.settings.workspace_key, install.workspace_key);
    try std.testing.expectEqualDeep(actual.settings.app_lane, install.lane);
    try std.testing.expectEqualDeep(expected.offer, install.offer);
    if (expected.catalog) |catalog| {
        try std.testing.expectEqualDeep(@import("../domain/skills.zig").Entry{ .catalog_content_id = catalog.catalog_content_id, .content_id = catalog.content_id, .text = catalog.text }, install.catalog.?);
    } else try std.testing.expect(install.catalog == null);
    try std.testing.expectEqualDeep(expected.compaction_choice, install.compaction_choice);
    try std.testing.expectEqualDeep(expected.workspace_digest, install.workspace_digest);
    try std.testing.expectEqualDeep(expected.key, actual.key);
    try std.testing.expectEqual(expected.source, actual.source);
    try std.testing.expectEqualStrings(expected.command_key.slice(), actual.command_key.slice());
    try std.testing.expectEqualDeep(expected.input_digest, actual.input_digest);
    try std.testing.expectEqual(expected.task_content_id, actual.task_content_id);
    try std.testing.expectEqual(expected.supplied_instructions, actual.supplied_instructions);
    try std.testing.expectEqualDeep(expected.captures, actual.captures);
    try expectAction(expected.action, actual.action);
    try expectSettings(&expected.settings, install.settings);
}

fn expectAction(expected: ?creation.Action, actual: ?creation.Action) !void {
    try std.testing.expectEqual(expected != null, actual != null);
    if (expected) |action| {
        try std.testing.expectEqual(action.action_id, actual.?.action_id);
        try std.testing.expectEqual(action.parent_operation_id, actual.?.parent_operation_id);
        try std.testing.expectEqual(action.turn_id, actual.?.turn_id);
        try std.testing.expectEqual(action.choice != null, actual.?.choice != null);
        if (action.choice) |choice| {
            try std.testing.expectEqualStrings(choice.model.slice(), actual.?.choice.?.model.slice());
            try std.testing.expectEqualDeep(choice.connection, actual.?.choice.?.connection);
        }
    }
}

const Settings = @FieldType(creation.Request, "settings");

fn expectSettings(expected: *const Settings, actual: *const Settings) !void {
    inline for (comptime std.meta.fieldNames(Settings)) |name| {
        const before = &@field(expected, name);
        const after = &@field(actual, name);
        if (comptime bounded.isBounded(@TypeOf(before.*))) {
            try std.testing.expectEqualStrings(before.slice(), after.slice());
        } else if (comptime std.mem.eql(u8, name, "label") or std.mem.eql(u8, name, "app_lane")) {
            try std.testing.expectEqual(before.* != null, after.* != null);
            if (before.*) |*value| try std.testing.expectEqualStrings(value.slice(), after.*.?.slice());
        } else try std.testing.expectEqualDeep(before.*, after.*);
    }
}

test "creation request migration retains existing Sessions and starts with no reservations" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try @import("../history.zig").openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 167 });
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@import("../schema.zig").schema_version, try testing.queryU64(&storage, "SELECT format FROM store WHERE slot=1", .{}));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='d8mv7p'", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_create", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_create_capture", .{}));
        }
    }.run);
}

fn reservation(storage: *store.Store) !creation.Request {
    var request = try reservationTemplate(storage);
    request.key.target.seq = try issueBirth(storage, null);
    return request;
}

fn reservationTemplate(storage: *store.Store) !creation.Request {
    const sender = try testing.configureTestSession(storage, "sender");
    const seq = try testing.queryU64(storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{sender.slice()});
    const settings = (try store.readSessionForTesting(storage, sender.slice())).?;
    return .{
        .key = .{ .sender = .{ .ref = sender.slice()[0..6].*, .seq = seq }, .target = .{ .ref = "v948er".*, .seq = 0 }, .outbox_id = 1 },
        .creator = sender.slice()[0..6].*,
        .source = .configure,
        .command_key = try .from("config\x00key"),
        .input_digest = @splat(0x7e),
        .workspace_digest = store.workspaceDigest(settings.workspace.slice()),
        .settings = settings,
    };
}

const Create = store.Store.CreateForTesting;

fn inquire(request: *const creation.Request) creation.Inquiry {
    return .{ .command_key = request.command_key.slice(), .source = request.source, .sender = request.key.sender };
}

fn enqueue(storage: *store.Store) !void {
    try testing.exec(storage, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT sender_ref,sender_seq,target_ref,target_seq,outbox_id,sender_ref,sender_seq,target_seq,'create' FROM session_create", .{});
}

test "creation request discovery follows the exact command through the unanswered interval" {
    try testing.forEachEngine(discoverKey);
}

fn discoverKey(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const request = try reservation(&storage);
    const inquiry = inquire(&request);
    try save(&storage, &request);
    const absent = try Create.discover(&storage, inquiry);
    try std.testing.expect(absent.pending == null and absent.receipt == null);
    try enqueue(&storage);
    try testing.exec(&storage, "UPDATE session_outbox SET sender_seq=sender_seq+1", .{});
    try std.testing.expect((try Create.discover(&storage, inquiry)).pending == null);
    try testing.exec(&storage, "UPDATE session_outbox SET sender_seq=sender_seq-1", .{});
    const pending = try Create.discover(&storage, inquiry);
    try std.testing.expect(pending.receipt == null and pending.pending.?.same_origin);
    try std.testing.expectEqualDeep(request.key, pending.pending.?.key);
    try std.testing.expectEqualDeep(request.input_digest, pending.pending.?.input_digest);
    for ([_][]const u8{ "", "config", "config\x00kez", "config\x00key\x00" }) |other| {
        var different = inquiry;
        different.command_key = other;
        const miss = try Create.discover(&storage, different);
        try std.testing.expect(miss.pending == null and miss.receipt == null);
    }
    var foreign = inquiry;
    foreign.source = .message;
    try std.testing.expect(!(try Create.discover(&storage, foreign)).pending.?.same_origin);
    foreign = inquiry;
    foreign.sender.seq += 1;
    try std.testing.expect(!(try Create.discover(&storage, foreign)).pending.?.same_origin);

    try std.testing.expectEqual(.applied, storage.receiveCreate(request.key, .{}));
    const installed = try Create.discover(&storage, inquiry);
    try std.testing.expectEqualDeep(pending.pending, installed.pending);
    try std.testing.expect(installed.receipt.?.accepted);
    try std.testing.expectEqualStrings(request.key.child(), installed.receipt.?.target.slice());
    try testing.exec(&storage, "UPDATE session_outbox SET answer=1", .{});
    const completed = try Create.discover(&storage, inquiry);
    try std.testing.expect(completed.pending == null);
    try std.testing.expectEqualDeep(request.input_digest, completed.receipt.?.input_digest);

    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    const root = try testing.configureTestSession(&storage, "");
    const ticket = try storage.durableTicket();
    var empty = inquiry;
    empty.command_key = "";
    const existing = try Create.discover(&storage, empty);
    try std.testing.expectEqual(store.TicketState.durable, storage.ticketState(ticket));
    try std.testing.expect(existing.pending == null);
    try std.testing.expectEqualStrings(root.slice(), existing.receipt.?.target.slice());
}

test "creation request discovery and ordinary creation redraw installed and aborted refs" {
    try testing.forEachEngine(redrawReserved);
}

fn redrawReserved(case: *testing.Case) !void {
    const Entropy = struct {
        var draws: ?usize = null;
        fn random(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            @memset(bytes, @intCast((draws orelse 0) % 3));
            if (draws) |*count| count.* += 1;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.randomSecure = Entropy.random;
    var io = std.testing.io;
    io.vtable = &vtable;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    Entropy.draws = null;
    try testing.legacyStore(case, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    var request = try reservation(&storage);
    try std.testing.expectEqualStrings("000000", &request.key.sender.ref);
    request.key.target.ref = "111111".*;
    try save(&storage, &request);
    try enqueue(&storage);
    try std.testing.expectEqual(.aborted, storage.abortCreate(request.key, .{}));
    try testing.exec(&storage, "UPDATE session_outbox SET answer=0", .{});
    Entropy.draws = 0;
    const discovery = try Create.discover(&storage, inquire(&request));
    try std.testing.expect(discovery.pending == null and !discovery.receipt.?.accepted);
    try std.testing.expectEqualStrings("222222", &discovery.candidate);
    try std.testing.expectEqual(3, Entropy.draws.?);
    Entropy.draws = 0;
    const root = try testing.configureTestSession(&storage, "after-abort");
    try std.testing.expectEqualStrings("222222", root.slice());
}

test "creation request birth remains above the reserved sequence on reopen and MySQL rerun" {
    try testing.forEachEngine(reservedFloor);
}

fn reservedFloor(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    const reserved = blk: {
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var request = try reservationTemplate(&storage);
        const seq = try issueBirth(&storage, &request);
        try std.testing.expectEqual(seq, try testing.queryU64(&storage, "SELECT target_seq FROM session_create", .{}));
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE birth_id=?1", .{seq}));
        try testing.exec(&storage, "UPDATE store_lane SET birth_id_mark=?1", .{request.key.sender.seq});
        break :blk seq;
    };
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const before = if (case.rerun) testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects else 0;
    const next = try testing.configureTestSession(&storage, "after-reopen");
    if (case.rerun) try std.testing.expect(testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects > before);
    const seq = try testing.queryU64(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{next.slice()});
    try std.testing.expectEqual(reserved + 1, seq);
    try std.testing.expectEqual(reserved, try published(&storage));
    try std.testing.expectEqual(seq, try testing.queryU64(&storage, "SELECT birth_id_mark FROM store_lane WHERE lane=0", .{}));
    try testing.exec(&storage, "INSERT INTO birth_reservation(target_ref,birth_id,command_key,input_digest,source,sender_ref,sender_birth,request_id) SELECT 'k7m2qx',19,command_key,input_digest,source,sender_ref,sender_seq,NULL FROM session_create", .{});
    try testing.reloadIdentities(&storage);
    try std.testing.expectEqual(20, try issueBirth(&storage, null));
    try testing.exec(&storage, "UPDATE session_create SET target_seq=9223372036854775807", .{});
    try testing.reloadIdentities(&storage);
    try std.testing.expectError(error.IdentityExhausted, issueBirth(&storage, null));
}

pub fn measureCreate(meter: *@import("../tests.zig").RoundMeter, replies: *testing.ReplyDigest) !void {
    const storage = meter.storage;
    _ = try issueBirth(storage, null);
    var request = try reservation(storage);
    try save(storage, &request);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    meter.start();
    const discovery = try Create.discover(storage, inquire(&request));
    try meter.stop(.discoverCreate);
    try std.testing.expect(discovery.pending == null and discovery.receipt == null);
    meter.start();
    const receive = try Create.prepare(storage, request.key, .receive, arena.allocator());
    try meter.stop(.prepareCreate);
    meter.start();
    try std.testing.expectEqual(.applied, replies.keep(Create.write(storage, receive, .{})));
    try meter.stop(.receiveCreate);

    try enqueue(storage);
    try testing.exec(storage, "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT sender_ref,sender_seq,target_ref,target_seq FROM session_create", .{});
    const mail = (try storage.nextDeliveryOnPair(try address(request.key))).?;
    meter.start();
    const receipt = (try storage.readReceipt(&mail)).?;
    try meter.stop(.readCreateReceipt);
    meter.start();
    try std.testing.expect(try replies.keep(storage.recordReceipt(receipt, .{})));
    try meter.stop(.recordCreateReceipt);
    meter.start();
    try std.testing.expect(try replies.keep(storage.recordReceipt(receipt, .{})));
    try meter.stop(.verifyCreate);

    request.key.target = .{ .ref = "k7m2qx".*, .seq = try issueBirth(storage, null) };
    request.key.outbox_id += 1;
    request.command_key = try .from("budget-abort-create");
    try save(storage, &request);
    meter.start();
    const abort = try Create.prepare(storage, request.key, .abort, arena.allocator());
    try meter.stop(.prepareAbortCreate);
    meter.start();
    try std.testing.expectEqual(.aborted, replies.keep(Create.write(storage, abort, .{})));
    try meter.stop(.abortCreate);
}

pub fn measureAgentFinish(case: *testing.Case, meter: *fixtures.RoundMeter, replies: *testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const previous = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous;
    const agent = try Agent.propose(&storage, &tmp, false);
    const mail = try agent.post(&storage, true, true);
    try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
    const receipt = (try storage.readReceipt(&mail)).?;
    meter.start();
    try std.testing.expect(try replies.keep(storage.recordReceipt(receipt, .{})));
    try meter.stop(.recordAgentCreation);
}

test "creation request writers recheck the winning receipt without reading sender rows" {
    try testing.forEachEngine(isolatedWriters);
}

fn isolatedWriters(case: *testing.Case) !void {
    for ([_]bool{ false, true }) |abort_first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var request = try reservation(&storage);
        const text = try testing.queryU64(&storage, "SELECT min(content_id) FROM content WHERE private=0 AND form=0", .{});
        request.source = .message;
        request.task_content_id = text;
        request.captures = &.{.{ .kind = .skill, .name_or_directory = "review", .content_id = text }};
        try save(&storage, &request);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const receive = try Create.prepare(&storage, request.key, .receive, arena.allocator());
        try testing.failReadsOf(&storage, "session_create_capture");
        const abort = try Create.prepare(&storage, request.key, .abort, arena.allocator());
        if (case.rerun) {
            try testing.failReadsExcept(&storage, "session_create", "target_seq");
        } else try testing.failReadsOf(&storage, "session_create");
        if (abort_first) {
            try std.testing.expectEqual(.aborted, Create.write(&storage, abort, .{}));
            try std.testing.expectEqual(.aborted, Create.write(&storage, receive, .{}));
        } else {
            try std.testing.expectEqual(.applied, Create.write(&storage, receive, .{}));
            try std.testing.expectEqual(.replayed, Create.write(&storage, abort, .{}));
        }
        try std.testing.expectEqual(@as(u64, @intFromBool(!abort_first)), try testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE session_ref='v948er' AND name='review'", .{}));
    }
}

test "creation request commits exactly one terminal decision across receives and aborts" {
    try testing.forEachEngine(terminalDecision);
}

fn terminalDecision(case: *testing.Case) !void {
    const Decision = enum { defaults, explicit, cancel };
    for (std.enums.values(Decision)) |decision| {
        const abort = decision == .cancel;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        var opened = true;
        defer if (opened) storage.close() catch unreachable;
        var request = try reservation(&storage);
        if (decision == .explicit) {
            request.supplied_instructions = true;
            request.settings.output_schema_id = request.settings.instructions_id;
        }
        try save(&storage, &request);
        const key = request.key;
        const fault: store.Faults = .{ .before_commit = true };
        try std.testing.expectEqual(.infrastructure_failure, if (abort) storage.abortCreate(key, fault) else storage.receiveCreate(key, fault));
        try std.testing.expect(storage.isFenced());
        try storage.close();
        opened = false;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        opened = true;
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target='v948er'", .{}));
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='v948er'", .{}));
        try std.testing.expectEqual(1, try published(&storage));
        if (abort) {
            try std.testing.expectEqual(.aborted, storage.abortCreate(key, .{}));
        } else {
            try std.testing.expectEqual(.applied, storage.receiveCreate(key, .{}));
            const actual = (try store.readSessionForTesting(&storage, &key.target.ref)).?;
            var expected = request.settings;
            expected.created_at = actual.created_at;
            expected.parent_ref = try Ref.from(&key.sender.ref);
            try expectSettings(&expected, &actual);
        }
        const generation = storage.recordedGeneration();
        const expected: @import("../domain/command.zig").ReceiveCreate.Result = if (abort) .aborted else .replayed;
        try std.testing.expectEqual(expected, storage.receiveCreate(key, .{}));
        try std.testing.expectEqual(expected, storage.abortCreate(key, .{}));
        try std.testing.expectEqual(@as(u64, if (abort) 1 else 2), try published(&storage));
        try std.testing.expectEqual(generation, storage.recordedGeneration());
        try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target='v948er' AND command_key=?1 AND input_digest=?2 AND kind=1 AND accepted=?3 AND code=?4", .{ request.command_key.slice(), testing.Blob{ .bytes = &request.input_digest }, @as(u64, @intFromBool(!abort)), @as([]const u8, if (abort) "aborted" else "") }));
        if (decision == .explicit) {
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM command c JOIN session_revision r ON r.command_key=c.command_key WHERE c.target='v948er' AND c.created=1 AND c.revision=1 AND c.primary_content_id=r.instructions_content_id AND c.secondary_content_id=r.output_schema_content_id", .{}));
        } else try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target='v948er' AND primary_content_id IS NULL AND secondary_content_id IS NULL", .{}));
        inline for (.{ "session", "session_state", "session_revision" }) |table| {
            try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try testing.queryU64(&storage, "SELECT count(*) FROM " ++ table ++ " WHERE session_ref='v948er'", .{}));
        }
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
    }
}

fn sessionRow(storage: *store.Store, arena: std.mem.Allocator, table: []const u8, session: []const u8) ![]const ?[]const u8 {
    return findSession(try testing.tableRows(storage, arena, table), session);
}

fn findSession(saved: testing.TableRows, session: []const u8) ![]const ?[]const u8 {
    try std.testing.expectEqualStrings("session_ref", saved.names[0]);
    for (saved.rows) |row| if (std.mem.eql(u8, row[0].?, session)) return row;
    return error.MissingSession;
}

fn expectOnlyChange(storage: *store.Store, since: u64, session: []const u8) !void {
    const ring = storage.lockChanges();
    defer storage.unlockChanges();
    var changed = ring.walk(since).entries;
    try std.testing.expectEqualStrings(session, &changed.next().?.session);
    try std.testing.expect(changed.next() == null);
}

fn expectLegacyInstallation(storage: *store.Store, since: u64, request: *const creation.Request) !void {
    const parent = request.parent() orelse return expectOnlyChange(storage, since, request.key.child());
    const ring = storage.lockChanges();
    defer storage.unlockChanges();
    var changed = ring.walk(since).entries;
    try std.testing.expectEqualStrings(&parent.ref, &changed.next().?.session);
    try std.testing.expectEqualStrings(request.key.child(), &changed.next().?.session);
    try std.testing.expect(changed.next() == null);
}

fn receiveOnlyChild(storage: *store.Store, request: *const creation.Request) !void {
    const parent = &request.key.sender.ref;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const sessions = try testing.tableRows(storage, arena.allocator(), "session");
    const session = try findSession(sessions, parent);
    const state = try sessionRow(storage, arena.allocator(), "session_state", parent);
    const tables = [_][]const u8{ "session_child", "session_model_choice", "action_operation", "session_create", "session_create_capture" };
    var rows: [tables.len]testing.TableRows = undefined;
    for (tables, &rows) |table, *saved| saved.* = try testing.tableRows(storage, arena.allocator(), table);
    const since = storage.recordedGeneration();
    try std.testing.expectEqual(.applied, storage.receiveCreate(request.key, .{}));
    try expectLegacyInstallation(storage, since, request);
    for (tables, &rows) |table, *saved| try std.testing.expectEqualDeep(saved.*, try testing.tableRows(storage, arena.allocator(), table));
    const after = try sessionRow(storage, arena.allocator(), "session", parent);
    for (sessions.names, session, after) |name, before, current| {
        if (request.parent() != null) {
            if (std.mem.eql(u8, name, "updated_at")) continue;
            if (std.mem.eql(u8, name, "obligation_since") and before == null) {
                try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session s JOIN admission m ON m.admitted_at=s.obligation_since WHERE s.session_ref=?1 AND m.session_ref='v948er'", .{parent}));
                continue;
            }
        }
        try std.testing.expectEqualDeep(before, current);
    }
    try std.testing.expectEqualDeep(state, try sessionRow(storage, arena.allocator(), "session_state", parent));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session s JOIN admission m ON m.session_ref=s.session_ref WHERE s.session_ref='v948er' AND s.obligation_since=m.admitted_at", .{}));
    try testing.exec(storage, "UPDATE session_create SET capture_count=capture_count+1 WHERE target_ref='v948er'", .{});
    try std.testing.expectEqual(.replayed, storage.receiveCreate(request.key, .{}));
}

test "creation request admits the saved multipart person input after the initial catalog" {
    try testing.forEachEngine(personMessage);
}

fn personMessage(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var request = try reservation(&storage);
    try testing.submitTestMessageParts(&storage, &tmp, "parts", &request.key.sender.ref, &.{ .{ .bytes = "one" }, .{ .bytes = "two" } });
    request.source = .message;
    request.task_content_id = try testing.queryU64(&storage, "SELECT content_id FROM admission WHERE command_key='parts'", .{});
    const text = try testing.queryU64(&storage, "SELECT min(content_id) FROM content WHERE private=0 AND form=0", .{});
    request.catalog = .{ .catalog_content_id = text, .content_id = text, .text = .{ .bytes = 0 } };
    request.compaction_choice = true;
    request.captures = &.{.{ .kind = .skill, .name_or_directory = "review", .content_id = text }};
    try save(&storage, &request);
    try receiveOnlyChild(&storage, &request);
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session s JOIN session_revision r ON r.session_ref=s.session_ref JOIN command c ON c.command_key=r.command_key JOIN admission m ON m.command_key=c.command_key JOIN context_capture k ON k.admission_id=m.admission_id JOIN conversation_entry e ON e.session_ref=s.session_ref " ++
        "WHERE s.session_ref='v948er' AND s.compaction_default_derived=1 AND r.revision=1 AND c.kind=2 AND c.accepted=1 AND c.created=1 AND c.revision=1 AND c.primary_content_id=m.content_id AND m.content_id=?1 AND m.source_kind=1 AND m.sender_session_ref IS NULL AND e.session_position=1 AND e.catalog_content_id=?2 AND m.admission_position=2 AND k.name='review'", .{ request.task_content_id.?, text }));
}

const send_create = @import("../rsql.zig").Write(.{
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT ?1,?2,?3,?4,?5,?1,?2,coalesce(action_id,target_seq),'create' FROM session_create " ++
        "WHERE sender_ref=?1 AND sender_seq=?2 AND target_ref=?3 AND target_seq=?4 AND outbox_id=?5",
    .Args = peer.Address,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn address(key: creation.Key) !peer.Address {
    return .{ .sender = try .from(&key.sender.ref), .sender_seq = key.sender.seq, .target = try .from(key.child()), .target_seq = key.target.seq, .id = key.outbox_id };
}

const Reserve = struct {
    pub const Guards = error{ SessionUpdateFailed, StaleActionAttemptBinding };
    configuring: fixtures.TestingConfiguring(struct {}),
    publish: bool = false,
    source: creation.Source,
    command_key: []const u8,
    digest: [32]u8,
    action: ?creation.Action = null,
    message: ?*const wire.ContentField = null,
    bound: *const skills.Bound = &.{},
    text: content.Import = undefined,
    task_id: ?u64 = null,
    importing: skills.ImportingBound = undefined,
    key: creation.Key = undefined,

    pub fn step(self: *Reserve, r: anytype, ran: u32) !fixtures.TestingAsk {
        const Saving = @import("../domain/content_parts.zig").Saving;
        const preparing = &self.configuring;
        if (ran == 0) r.resetDeclarations();
        if (preparing.frozen == null) {
            if (try preparing.step(r, ran) == .round) return .round;
            try std.testing.expect(preparing.frozen != null);
            self.importing = try .init(r.declarationArena(), self.bound);
            if (self.source != .configure) {
                self.text = if (self.message) |field| content.sealedIdentity(field) else .ofBytes(task, false);
                content.lookup(r, &self.text);
                return .round;
            }
        } else if (self.task_id == null) {
            self.task_id = if (self.message) |field|
                try Saving.saveSealed(r, preparing.storage.io, &self.text, field, r.faults()) orelse return .round
            else
                try Saving.saveBytes(r, &self.text, task, r.faults());
        } else if (!try self.importing.save(r, r.faults())) return .round;
        if (self.importing.lookupNext(r)) return .round;
        const parent = &preparing.reads.inherited;
        const request = try preparing.frozen.?.reservation(r.declarationArena(), .{
            .sender = .{ .ref = parent.head.ref, .seq = parent.birth_id.get() },
            .outbox_id = try r.identity(.outbox_id),
            .source = self.source,
            .command_key = self.command_key,
            .input_digest = self.digest,
            .task_content_id = self.task_id,
            .action = self.action,
            .captures = self.importing.captures.items,
        });
        try creation.save(r, request);
        self.key = request.key;
        if (self.publish) {
            if (request.parent() != null) {
                peer.Children.register(r, &request.key.sender.ref, request.key.child(), request.key.target.seq);
                (try r.positions(parent.head)).event(.child_started);
            }
            if (request.action) |action| try actions.claimPeerAction(r, .{
                .action_id = action.action_id,
                .parent_operation_id = action.parent_operation_id,
                .turn_id = action.turn_id,
            }, parent.head, request.key.outbox_id);
            r.write(send_create, try address(request.key));
        }
        return .commit;
    }

    fn prepare(self: *Reserve) void {
        self.configuring.reserved_ref = "v948er".*;
        self.configuring.parent_creation = switch (self.source) {
            .configure, .message => .configure,
            .attached_agent => .attached_agent,
            .standalone_agent => .standalone_agent,
        };
    }

    fn post(self: *Reserve) !peer.Envelope {
        self.prepare();
        self.publish = true;
        const storage = self.configuring.storage;
        {
            const entry = try store.enter(storage.testingLane(), .none);
            defer entry.release();
            try fixtures.TestingScript(Reserve).run(&entry, self);
        }
        const mail = (try storage.nextDeliveryOnPair(try address(self.key))).?;
        try std.testing.expectEqual(.create, mail.row.kind);
        try std.testing.expectEqualDeep(self.key, try commands.CreateIdentity.mailKey(&mail));
        try std.testing.expect(!mail.needsEnding());
        return mail;
    }

    fn run(self: *Reserve) !void {
        const storage = self.configuring.storage;
        self.prepare();
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const tables = [_][]const u8{ "session", "session_state", "session_revision", "command", "admission", "context_capture", "conversation_entry", "session_child", "session_outbox", "action_operation" };
        var rows: [tables.len]testing.TableRows = undefined;
        for (tables, &rows) |table, *before| before.* = try testing.tableRows(storage, arena.allocator(), table);
        {
            const entry = try store.enter(storage.testingLane(), .none);
            defer entry.release();
            try fixtures.TestingScript(Reserve).run(&entry, self);
        }
        for (tables, &rows) |table, *before| try std.testing.expectEqualDeep(before.*, try testing.tableRows(storage, arena.allocator(), table));
        const saved = try load(storage, arena.allocator(), self.key);
        try std.testing.expectEqualStrings("v948er", self.key.child());
        try std.testing.expectEqualStrings(self.command_key, saved.command_key.slice());
        try std.testing.expectEqualDeep(self.digest, saved.input_digest);
        try std.testing.expectEqual(self.source, saved.source);
        try std.testing.expectEqual(self.task_id, saved.task_content_id);
        try std.testing.expectEqual(self.configuring.configuration.instructions.state == .value, saved.supplied_instructions);
        try std.testing.expectEqualDeep(self.importing.captures.items, saved.captures);
        try expectAction(self.action, saved.action);
        if (self.source == .configure) {
            try std.testing.expectEqual(.applied, storage.receiveCreate(self.key, .{}));
        } else try receiveOnlyChild(storage, &saved);
    }
};

const task = "inspect the build";
const initial: skills.Initial = .{ .ready = .{ .encoded = "catalog metadata", .instruction = "catalog instruction" } };
const bound: skills.MessageCapture = .{ .bound = .{
    .skills = &.{ .{ .name = "review", .bytes = "review notes" }, .{ .name = "build", .bytes = "build notes" } },
    .agents_md = &.{
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work/lib", .text = "first" },
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work", .text = "other" },
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work", .text = "first" },
    },
} };

fn compareChild(storage: *store.Store, prior: []const u8, source: creation.Source, catalog: bool) !void {
    const settings = (try store.readSessionForTesting(storage, prior)).?;
    var actual = (try store.readSessionForTesting(storage, "v948er")).?;
    actual.created_at = settings.created_at;
    try expectSettings(&settings, &actual);
    try std.testing.expectEqual(1, actual.revision);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const revisions = try testing.tableRows(storage, arena.allocator(), "session_revision");
    const previous = try findSession(revisions, prior);
    const revision = try findSession(revisions, "v948er");
    for (revisions.names, previous, revision) |name, before, after| {
        if (std.mem.eql(u8, name, "session_ref") or std.mem.eql(u8, name, "command_key")) continue;
        for (@import("../catalog.zig").stamp_columns) |stamp| {
            if (std.mem.eql(u8, name, stamp)) break;
        } else try std.testing.expectEqualDeep(before, after);
    }
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session s JOIN session p ON p.session_ref=?1 JOIN session_state ss ON ss.session_ref=s.session_ref JOIN session_state ps ON ps.session_ref=p.session_ref " ++
        "WHERE s.session_ref='v948er' AND s.creator_ref=p.creator_ref AND s.workspace_digest=p.workspace_digest AND ss.offer_key=ps.offer_key AND ss.offer_set=ps.offer_set AND coalesce(s.compaction_default_derived,-1)=coalesce(p.compaction_default_derived,-1)", .{prior}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM command c JOIN command p ON p.target=?1 WHERE c.target='v948er' AND c.input_digest=p.input_digest AND c.kind=p.kind AND c.created=1 AND c.revision=1 AND coalesce(c.primary_content_id,0)=coalesce(p.primary_content_id,0)", .{prior}));
    try std.testing.expectEqual(@intFromBool(catalog), try testing.queryU64(storage, "SELECT count(*) FROM conversation_entry WHERE session_ref='v948er'", .{}));
    try std.testing.expectEqual(@intFromBool(catalog), try testing.queryU64(storage, "SELECT count(*) FROM conversation_entry e JOIN conversation_entry p ON p.session_ref=?1 AND e.entry_ordinal=p.entry_ordinal AND e.session_position=p.session_position AND e.entry_kind=p.entry_kind AND e.catalog_content_id=p.catalog_content_id AND e.content_id=p.content_id WHERE e.session_ref='v948er'", .{prior}));
    if (source == .configure) {
        try std.testing.expectEqual(0, try testing.queryU64(storage, "SELECT count(*) FROM admission WHERE session_ref='v948er'", .{}));
        return;
    }
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM admission m JOIN admission a ON a.session_ref=?1 WHERE m.session_ref='v948er' AND m.content_id=a.content_id AND m.admission_position=a.admission_position AND m.source_kind=a.source_kind AND coalesce(m.sender_session_ref,'')=coalesce(a.sender_session_ref,'')", .{prior}));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref='v948er'", .{}));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1", .{prior}));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture k JOIN context_capture p ON p.session_ref=?1 AND k.sequence=p.sequence AND k.kind=p.kind AND k.content_id=p.content_id WHERE k.session_ref='v948er' AND ((k.position=p.position AND k.name=p.name) OR (k.directory=p.directory AND k.directory_digest=p.directory_digest))", .{prior}));
}

test "creation request freezes Configure and Message before receiving the same child as local creation" {
    try testing.forEachEngine(clientCreation);
}

fn clientCreation(case: *testing.Case) !void {
    for ([_]creation.Source{ .configure, .message }) |source| for ([_]bool{ false, true }) |deliver| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const parent = try testing.configureTestSession(&storage, "parent");
        var spec = try fixtures.testingAgentSpec(&.{"bash"}, "ask");
        spec.parent.state = .value;
        try spec.parent.value.set(parent.slice());
        if (source == .configure) spec.instructions = .{ .state = .value, .length = 0, .digest = @import("../../content_string.zig").digest("") };
        var configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("config\x00key") };
        var message: wire.MessageCommand = .{
            .configuration = spec,
            .key = try .from("message\x00key"),
            .text = .{ .state = .value, .borrowed = task.ptr, .length = task.len, .digest = @import("../../content_string.zig").digest(task) },
        };
        const configuring = source == .configure;
        var receipt: @import("../../command_reply.zig").CreationConfiguration = undefined;
        try receipt.tools.set("unpublished");
        var reserve: Reserve = .{
            .configuring = .{ .storage = &storage, .session = "", .configuration = &spec, .initial_skills = &initial, .receipt = &receipt },
            .source = source,
            .command_key = if (configuring) configure.key.slice() else message.key.slice(),
            .digest = if (configuring) configure.semanticDigest() else message.semanticDigest(),
            .message = if (configuring) null else &message.text,
            .bound = if (configuring) &.{} else &bound.bound,
        };
        var result: commands.CreationResult = undefined;
        if (deliver) {
            const mail = try reserve.post();
            try std.testing.expect(try storage.readReceipt(&mail) == null);
            try std.testing.expectEqualStrings("unpublished", receipt.tools.slice());
            try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
            try std.testing.expectEqual(.replayed, storage.receiveCreateMail(&mail, .{}));
            const pending = (try storage.readReceipt(&mail)).?;
            try std.testing.expect(pending.reply.accepted and pending.reply.present);
            try std.testing.expectEqualStrings("created", pending.reply.reply_code.?.slice());
            result = (try storage.finishCreate(&mail, &receipt, .{})).?;
            try std.testing.expectEqual(.replayed, storage.receiveCreateMail(&mail, .{}));
            try std.testing.expect(try storage.recordReceipt(pending, .{}));
            const replay = (try storage.finishCreate(&mail, null, .{})).?;
            if (configuring) {
                try std.testing.expect(!result.configure.replayed and result.configure.configuration == &receipt);
                try std.testing.expect(replay.configure.replayed and replay.configure.configuration == null);
                try std.testing.expectEqualStrings("v948er", result.configure.session.slice());
                try std.testing.expectEqualStrings("v948er", replay.configure.session.slice());
            } else {
                try std.testing.expect(!result.message.replayed and result.message.configuration == &receipt);
                try std.testing.expect(replay.message.replayed and replay.message.configuration == null);
                try std.testing.expectEqualStrings("v948er", result.message.session.slice());
                try std.testing.expectEqual(result.message.admission_id, replay.message.admission_id);
                try std.testing.expectEqualDeep(result.message.content, replay.message.content);
                try std.testing.expectEqual(result.message.admission_id, try testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE session_ref='v948er'", .{}));
            }
            try checkDelivery(&storage, true);
        } else {
            try reserve.run();
            try std.testing.expectEqualStrings("unpublished", receipt.tools.slice());
        }
        try configure.key.set("local-config");
        try message.key.set("local-message");
        var original: @import("../../command_reply.zig").CreationConfiguration = undefined;
        const prior = if (configuring) blk: {
            const local = (try storage.configureWithCreationCommittedInto(&configure, null, &initial, null, std.testing.allocator, null, &original, .{})).accepted;
            if (deliver) {
                try std.testing.expectEqual(local.created, result.configure.created);
                try std.testing.expectEqual(local.revision, result.configure.revision);
            }
            break :blk local.session;
        } else blk: {
            const local = storage.submitMessageCapturedSkillsInto(&message, null, &initial, &bound, &original, .{}).accepted;
            if (deliver) try std.testing.expectEqualDeep(local.content, result.message.content);
            break :blk local.session;
        };
        if (deliver) {
            inline for (.{ "connection", "model", "workspace", "tools", "loaded_tools" }) |field|
                try std.testing.expectEqualStrings(@field(original, field).slice(), @field(receipt, field).slice());
            inline for (.{ "reasoning_effort", "permission_mode", "compaction_trigger" }) |field|
                try std.testing.expectEqualDeep(@field(original, field), @field(receipt, field));
        }
        try compareChild(&storage, prior.slice(), source, true);
    };
}

fn checkDelivery(storage: *store.Store, created: bool) !void {
    try std.testing.expect(try storage.nextDelivery() == null);
    const n: u64 = @intFromBool(created);
    const code: []const u8 = if (created) "created" else "aborted";
    try std.testing.expectEqual(n, try testing.queryU64(storage, "SELECT count(*) FROM session WHERE session_ref='v948er'", .{}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM command WHERE target='v948er' AND accepted=?1", .{n}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_outbox WHERE kind='create' AND answer=?1 AND reply_code=?2", .{ n, code }));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_child WHERE child_ref='v948er' AND retired=?1", .{1 - n}));
}

pub fn postConfigure(storage: *store.Store) !peer.Envelope {
    const parent = try testing.configureTestSession(storage, "parent");
    return postAttached(storage, parent.slice());
}

fn postAttached(storage: *store.Store, parent: []const u8) !peer.Envelope {
    var configure: wire.ConfigureCommand = .{ .configuration = try fixtures.testingAgentSpec(&.{}, "ask"), .key = try .from("request") };
    configure.configuration.parent.state = .value;
    try configure.configuration.parent.value.set(parent);
    var reserve: Reserve = .{
        .configuring = .{ .storage = storage, .session = "", .configuration = &configure.configuration },
        .source = .configure,
        .command_key = configure.key.slice(),
        .digest = configure.semanticDigest(),
    };
    return reserve.post();
}

test "creation delivery acknowledges an abort and retires only its attached birth" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const mail = try postConfigure(&storage);
            try std.testing.expect(!try storage.acknowledgeDelivery(&mail, .{}));
            try std.testing.expectEqual(.aborted, storage.abortCreate(try commands.CreateIdentity.mailKey(&mail), .{}));
            const pending = (try storage.readReceipt(&mail)).?;
            try std.testing.expect(!pending.reply.accepted and !pending.reply.present);
            try std.testing.expectEqualStrings("aborted", pending.reply.reply_code.?.slice());
            try std.testing.expectError(error.InjectedCommitFailure, storage.recordReceipt(pending, .{ .before_commit = true }));
            try storage.close();
            opened = false;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND reply_code IS NULL", .{}));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=0", .{}));
            try testing.drainPeerMail(&storage);
            try std.testing.expectEqual(.replayed, storage.receiveCreateMail(&mail, .{}));
            try std.testing.expect(try storage.recordReceipt(pending, .{}));
            try std.testing.expectEqual(.aborted, (try storage.finishCreate(&mail, null, .{})).?);
            try checkDelivery(&storage, false);
        }
    }.run);
}

test "creation request matches start_agent settings, task receipt and captures in both attachment modes" {
    try testing.forEachEngine(agentTask);
}

fn agentTask(case: *testing.Case) !void {
    for ([_]bool{ true, false }) |attached| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const action = try Agent.propose(&storage, &tmp, false);
        const parent = action.parent;
        var spec = try fixtures.testingAgentSpec(&.{}, "ask");
        var commits: fixtures.TestingCommits = .{};
        spec.parent.state = .value;
        try spec.parent.value.set(parent.slice());
        var buffer: [@import("../../idempotency_key.zig").max_bytes]u8 = undefined;
        const binding: creation.Action = .{
            .action_id = 999,
            .parent_operation_id = action.binding.parent_operation_id,
            .turn_id = action.binding.turn_id,
            .choice = if (attached) null else .{ .model = try .from("model-a"), .connection = connection.Name.parse("codex").? },
        };
        const catalog = if (attached) &initial else null;
        var reserve: Reserve = .{
            .configuring = .{ .storage = &storage, .session = "", .configuration = &spec, .initial_skills = catalog },
            .source = if (attached) .attached_agent else .standalone_agent,
            .command_key = commands.startAgentKey(&buffer, binding.action_id),
            .digest = commands.startAgentDigest(&@import("../../content_string.zig").digest(task)),
            .action = binding,
            .bound = &bound.bound,
        };
        try reserve.run();
        try std.testing.expectEqual(.started, try storage.startAgentWithInitialSkills(action.binding, parent.slice(), task, attached, &spec, commits.callback(), catalog, &bound, .{}));
        try compareChild(&storage, commits.calls[0].session.slice(), reserve.source, catalog != null);
    }
}

const Agent = struct {
    parent: Ref,
    binding: actions.ActionAttemptBinding,

    fn propose(storage: *store.Store, tmp: *std.testing.TmpDir, pair: bool) !Agent {
        var path: [@import("../../protocol.zig").max_workspace_bytes]u8 = undefined;
        var create = try testing.completeConfiguration("parent", "", try testing.canonicalCwd(std.testing.io, &path), "model-a");
        create.configuration.tools = try .of(&.{"start_agent"});
        const parent = (try storage.configure(&create, .{})).accepted.session;
        try testing.submitTestMessage(storage, tmp, "input", "input", parent.slice(), "start the agent");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]fixtures.TestingCall{
            .{ .item_id = "item", .name = "start_agent", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "other", .name = "start_agent", .encoded_call_id = "local", .decoded_call_id = "local", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        };
        try fixtures.settleCallsForTesting(storage, tmp, model, "call", calls[0..if (pair) @as(usize, 2) else 1]);
        return .{ .parent = try .from(parent.slice()), .binding = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding };
    }

    fn post(self: *const Agent, storage: *store.Store, attached: bool, choice: bool) !peer.Envelope {
        var spec = try fixtures.testingAgentSpec(&.{}, "ask");
        spec.parent.state = .value;
        try spec.parent.value.set(self.parent.slice());
        var buffer: [@import("../../idempotency_key.zig").max_bytes]u8 = undefined;
        var reserve: Reserve = .{
            .configuring = .{ .storage = storage, .session = "", .configuration = &spec, .initial_skills = &initial },
            .source = if (attached) .attached_agent else .standalone_agent,
            .command_key = commands.startAgentKey(&buffer, self.binding.action_id),
            .digest = commands.startAgentDigest(&@import("../../content_string.zig").digest(task)),
            .action = .{
                .action_id = self.binding.action_id,
                .parent_operation_id = self.binding.parent_operation_id,
                .turn_id = self.binding.turn_id,
                .choice = if (choice) .{ .model = try .from("model-a"), .connection = connection.Name.parse("codex").? } else null,
            },
            .bound = &bound.bound,
        };
        const mail = try reserve.post();
        try std.testing.expectEqual(self.binding.action_id, mail.row.cause_position.get());
        try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND peer_outbox_id=?2 AND resolution_code IS NULL", .{ self.binding.action_id, mail.address().id }));
        try std.testing.expectEqual(@intFromBool(attached), try testing.queryU64(storage, "SELECT count(*) FROM session_child WHERE child_ref='v948er'", .{}));
        return mail;
    }

    fn background(self: *const Agent, storage: *store.Store) !void {
        const Background = struct {
            pub const Guards = error{ActionSelectionChanged};
            agent: *const Agent,
            head: fixtures.TestingRound.head.Row = undefined,
            receipt: content.Import = undefined,

            pub fn step(b: *@This(), r: anytype, ran: u32) !fixtures.TestingAsk {
                if (ran == 0) {
                    r.read(fixtures.TestingRound.head, .{ .session_ref = b.agent.parent.slice() }, &b.head);
                    b.receipt = .ofBytes("background", false);
                    content.lookup(r, &b.receipt);
                    return .round;
                }
                const binding = b.agent.binding;
                _ = try @import("../domain/action_control.zig").background(r, .{ .action_id = binding.action_id, .operation_id = binding.parent_operation_id, .turn_id = binding.turn_id, .session = b.head.head }, &b.receipt, "background");
                return .commit;
            }
        };
        const entry = try store.enter(storage.testingLane(), .none);
        defer entry.release();
        var body: Background = .{ .agent = self };
        try fixtures.TestingScript(Background).run(&entry, &body);
    }

    fn expectResult(self: *const Agent, storage: *store.Store, child: ?[]const u8, claim: ?u64) !void {
        const id = self.binding.action_id;
        const code: []const u8 = if (child == null) "failed" else "succeeded";
        const result = try testing.queryU64(storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code=?2 AND coalesce(peer_outbox_id,0)=?3 AND attempt_ordinal=0", .{ id, code, claim orelse 0 });
        var buffer: [64]u8 = undefined;
        const expected = if (child) |ref| try std.fmt.bufPrint(&buffer, "Started {s}.", .{ref}) else "Agent creation aborted.";
        try fixtures.expectContent(storage, try fixtures.testingContentReference(storage, result), expected);
        if (child) |ref| {
            try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND outcome_text='Started ' AND outcome_link_at=8 AND outcome_link_session=?2 AND outcome_completion=?3", .{ id, ref, @as(u64, @backingInt(@import("../../tool_presentation.zig").Completion.sent)) }));
        } else try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND outcome_text IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL", .{id}));
    }
};

const ChoiceCase = enum {
    absent,
    insert,
    same,
    changed,

    fn seed(choice: ChoiceCase, storage: *store.Store, session: []const u8) !void {
        try testing.exec(storage, "DELETE FROM session_model_choice WHERE session_ref=?1", .{session});
        const provider: []const u8 = switch (choice) {
            .absent, .insert => return,
            .same => "codex",
            .changed => "team",
        };
        try testing.exec(storage, "INSERT INTO session_model_choice(session_ref,model,provider,created_at,updated_at) VALUES(?1,'model-a',?2,1,1)", .{ session, provider });
    }

    fn check(choice: ChoiceCase, storage: *store.Store, session: []const u8) !void {
        const saved = try storage.modelConnectionChoice(session, "model-a");
        if (choice == .absent) return std.testing.expect(saved == null);
        try std.testing.expectEqualStrings("codex", saved.?.slice());
        if (choice == .same) try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT updated_at FROM session_model_choice WHERE session_ref=?1", .{session}));
    }
};

test "creation agent F matches local start_agent for attached and standalone children, choices and background" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ true, false }) |attached| for (std.enums.values(ChoiceCase)) |choice| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const agent = try Agent.propose(&storage, &tmp, true);
                const parent = agent.parent.slice();
                const background = choice == .same;
                if (background) try agent.background(&storage);
                try choice.seed(&storage, parent);
                const mail = try agent.post(&storage, attached, choice != .absent);
                try std.testing.expect(try storage.readReceipt(&mail) == null);
                try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
                try std.testing.expectEqual(.replayed, storage.receiveCreateMail(&mail, .{}));
                const receipt = (try storage.readReceipt(&mail)).?;
                const position = try testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent});
                const since = storage.recordedGeneration();
                try std.testing.expectEqual(.started, (try storage.finishCreate(&mail, null, .{})).?.agent);
                try expectOnlyChange(&storage, since, parent);
                try std.testing.expectEqual(.replayed, storage.receiveCreateMail(&mail, .{}));
                try std.testing.expect(try storage.recordReceipt(receipt, .{}));
                try std.testing.expectEqual(.started, (try storage.finishCreate(&mail, null, .{})).?.agent);
                try std.testing.expectEqual(position + 1, try testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent}));
                try agent.expectResult(&storage, mail.target(), mail.address().id);
                try choice.check(&storage, parent);
                try std.testing.expect(try storage.modelConnectionChoice(mail.target(), "model-a") == null);
                const local: Agent = .{ .parent = agent.parent, .binding = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding };
                if (background) try local.background(&storage);
                try choice.seed(&storage, parent);
                var spec = try fixtures.testingAgentSpec(&.{}, "ask");
                var commits: fixtures.TestingCommits = .{};
                try std.testing.expectEqual(.started, try storage.startAgentWithChoice(local.binding, parent, task, attached, &spec, commits.callback(), &initial, &bound, if (choice != .absent) .{ .model = "model-a", .connection = "codex" } else null, .{}));
                const prior = commits.calls[0].session.slice();
                try local.expectResult(&storage, prior, null);
                try choice.check(&storage, parent);
                try compareChild(&storage, prior, if (attached) .attached_agent else .standalone_agent, true);
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE entry_kind=7 AND session_ref=?1", .{parent}));
            };
        }
    }.run);
}

test "creation agent F preserves the Action claim through direct Stop, success and abort" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ true, false }) |attached| for ([_]bool{ true, false }) |abort| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const agent = try Agent.propose(&storage, &tmp, false);
                const mail = try agent.post(&storage, attached, true);
                var direct: @import("../../command_input.zig").ActionStopCommand = .{ .action_id = agent.binding.action_id };
                try direct.session.set(agent.parent.slice());
                try direct.key.set("stop-claimed");
                try std.testing.expect(storage.requestActionStop(&direct, .{}).accepted.resolution == null);
                try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='stop'", .{}));
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id=?1", .{mail.address().id}));
                if (abort) try std.testing.expectEqual(.aborted, storage.abortCreate(try commands.CreateIdentity.mailKey(&mail), .{}));
                try std.testing.expectEqual(if (abort) peer.Receipt.replayed else .applied, storage.receiveCreateMail(&mail, .{}));
                var stop = try fixtures.completeSessionStop("stop-turn", agent.parent.slice());
                if (!attached) {
                    try std.testing.expectEqual(.pending, storage.stopSession(&stop, .{}).accepted.completion);
                    try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='stop'", .{}));
                }
                const expected: commands.AgentStart = if (abort) .failed else .started;
                const since = storage.recordedGeneration();
                try std.testing.expectEqual(expected, (try storage.finishCreate(&mail, null, .{})).?.agent);
                try expectOnlyChange(&storage, since, agent.parent.slice());
                try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                try agent.expectResult(&storage, if (abort) null else mail.target(), mail.address().id);
                const api = @import("../../diagnostic_read.zig");
                var request: api.Request = .{};
                try request.session.set(agent.parent.slice());
                var page: api.Page = undefined;
                try storage.readDiagnostics(&request, &page);
                try std.testing.expectEqual(@as(u8, @intFromBool(abort)), page.count);
                if (abort) {
                    const action = page.rows[0].subject.action;
                    try std.testing.expectEqual(agent.binding.action_id, action.id);
                    try std.testing.expectEqual(.attempted, action.edge);
                    try std.testing.expectEqual(1, action.occurrence);
                    try std.testing.expectEqual(.answered, page.rows[0].evidence.?.primary.effect);
                }
                if (!attached) {
                    try std.testing.expectEqual(.completed, storage.stopSession(&stop, .{}).accepted.completion);
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND outcome_code='cancelled'", .{agent.binding.turn_id}));
                }
                try std.testing.expectEqual(abort, try storage.modelConnectionChoice(agent.parent.slice(), "model-a") == null);
                try std.testing.expectEqual(@intFromBool(attached), try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=?1", .{@as(u64, @intFromBool(abort))}));
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='create' AND answer=?1", .{@as(u64, @intFromBool(!abort))}));
            };
        }
    }.run);
}

test "creation agent F rejects foreign claims, bindings, edges and duplicate causes" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            const Damage = enum { claim, operation, turn, missing_edge, standalone_edge, cause, duplicate };
            for (std.enums.values(Damage)) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const agent = try Agent.propose(&storage, &tmp, false);
                var mail = try agent.post(&storage, damage != .standalone_edge, true);
                if (damage == .cause) {
                    mail.row.cause_position = .of(mail.address().target_seq);
                    try std.testing.expectEqual(.infrastructure_failure, storage.receiveCreateMail(&mail, .{}));
                    try std.testing.expect(storage.isFenced());
                    continue;
                }
                try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
                switch (damage) {
                    .cause => unreachable,
                    .claim => try testing.exec(&storage, "UPDATE action_operation SET peer_outbox_id=peer_outbox_id+1", .{}),
                    .operation => try testing.exec(&storage, "UPDATE session_create SET parent_operation_id=parent_operation_id+1", .{}),
                    .turn => try testing.exec(&storage, "UPDATE session_create SET turn_id=turn_id+1", .{}),
                    .missing_edge => try testing.exec(&storage, "UPDATE session_child SET retired=1", .{}),
                    .standalone_edge => try testing.exec(&storage, "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT sender_ref,sender_seq,target_ref,target_seq FROM session_create", .{}),
                    .duplicate => {
                        try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                        try testing.exec(&storage, "UPDATE session_outbox SET cause_position=cause_position+1 WHERE kind='create'", .{});
                    },
                }
                try std.testing.expectError(error.CorruptStore, storage.acknowledgeDelivery(&mail, .{}));
                try std.testing.expect(storage.isFenced());
            }
        }
    }.run);
}

test "creation request fences an occupied birth, orphan head or conflicting receipt before receive or abort" {
    try testing.forEachEngine(damagedTarget);
}

fn damagedTarget(case: *testing.Case) !void {
    const Damage = enum { occupied, sequence, orphan, collision };
    for (std.enums.values(Damage)) |damage| for ([_]bool{ false, true }) |abort| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var request = try reservation(&storage);
        switch (damage) {
            .occupied => request.key.target.ref = request.key.sender.ref,
            .sequence => request.key.target.seq = request.key.sender.seq,
            .orphan => try testing.exec(&storage, "INSERT INTO session_state(session_ref,state_version,next_position,open_turn_id,open_call_id,open_action_count,detail) VALUES('v948er',1,1,0,0,0,?1)", .{@as([]const u8, @import("../../session_state.zig").detail.idle_text)}),
            .collision => request.command_key = try .from("sender"),
        }
        try save(&storage, &request);
        try std.testing.expectEqual(.infrastructure_failure, if (abort) storage.abortCreate(request.key, .{}) else storage.receiveCreate(request.key, .{}));
        try std.testing.expect(storage.isFenced());
    };
}

test "creation delivery fences partial effects, changed request facts and unverified duplicate answers" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            const Damage = enum { birth, revision, digest, cause, edge, sender, binding, answer, missing };
            for (std.enums.values(Damage)) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const mail = try postConfigure(&storage);
                try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
                const receipt = (try storage.readReceipt(&mail)).?;
                switch (damage) {
                    .birth => try testing.exec(&storage, "UPDATE session SET birth_id=birth_id+10 WHERE session_ref='v948er'", .{}),
                    .revision => try testing.exec(&storage, "UPDATE command SET revision=2 WHERE target='v948er'", .{}),
                    .digest => try testing.exec(&storage, "UPDATE command SET input_digest=?1 WHERE target='v948er'", .{testing.Blob{ .bytes = &@as([32]u8, @splat(9)) }}),
                    .cause => try testing.exec(&storage, "UPDATE session_outbox SET cause_position=cause_position+1", .{}),
                    .edge => try testing.exec(&storage, "UPDATE session_child SET retired=1", .{}),
                    .sender => try testing.exec(&storage, "UPDATE session SET birth_id=birth_id+10 WHERE session_ref=?1", .{mail.row.sender_ref.slice()}),
                    .binding => try testing.exec(&storage, "UPDATE session_create SET command_key='other'", .{}),
                    .answer => try testing.exec(&storage, "UPDATE session_outbox SET answer=1,reply_code='aborted'", .{}),
                    .missing => try testing.exec(&storage, "DELETE FROM session_outbox", .{}),
                }
                switch (damage) {
                    .birth, .revision, .digest => try std.testing.expectError(error.CorruptStore, storage.readReceipt(&mail)),
                    else => try std.testing.expectError(error.CorruptStore, storage.recordReceipt(receipt, .{})),
                }
                try std.testing.expect(storage.isFenced());
            }
        }
    }.run);
}

fn pendingStop(storage: *store.Store, create: *const peer.Envelope) !peer.Envelope {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const id = try testing.storeIdentity(storage, arena.allocator());
    var row = create.row;
    row.kind = .stop;
    row.outbox_id = .of(try testing.queryU64(storage, "SELECT outbox_id FROM session_outbox WHERE kind='stop' AND answer IS NULL AND target_ref=?1 AND target_seq=?2 AND sender_ref=?3 AND sender_seq=?4", .{ create.target(), row.target_seq, row.sender_ref.slice(), row.sender_seq }));
    row.cause_position = .of(try testing.queryU64(storage, "SELECT cause_position FROM session_outbox WHERE outbox_id=?1 AND origin_ref=?2 AND origin_seq=?3", .{ row.outbox_id.get(), row.origin_ref.slice(), row.origin_seq }));
    try std.testing.expect(row.outbox_id.get() > create.address().id);
    return peer.Envelope.fromRow(row, &id);
}

fn expectDeferred(storage: *store.Store, create: *const peer.Envelope, stop: *const peer.Envelope) !void {
    try std.testing.expectEqualDeep(create.address(), (try storage.nextDeliveryOnPair(stop.address())).?.address());
    try std.testing.expectEqual(.deferred, storage.receiveStop(stop, .{}));
    try std.testing.expect(try storage.readReceipt(stop) == null);
    try std.testing.expect(!try storage.acknowledgeDelivery(stop, .{}));
    const stale: commands.AcknowledgeDelivery.Input = .{ .mail = stop, .reply = .{ .accepted = false, .present = false } };
    try std.testing.expect(!try storage.recordReceipt(stale, .{}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND retired=0 AND since IS NULL", .{stop.target()}));
    try std.testing.expectEqual(2, try testing.queryU64(storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND target_ref=?1", .{stop.target()}));
    try std.testing.expectEqual(0, try testing.queryU64(storage, "SELECT count(*) FROM command WHERE command_key IN (?1,?2)", .{ stop.key.slice(), stop.local_key.slice() }));
    try std.testing.expectEqualDeep(create.address(), (try storage.nextDelivery()).?.address());
}

fn expectVisible(storage: *store.Store, tmp: *std.testing.TmpDir, create: *const peer.Envelope, installed: bool) !void {
    const bytes = try fixtures.testingSessionReport(storage, tmp, create.target(), 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer report.deinit();
    try std.testing.expectEqual(installed, report.value.object.get("session").? != .null);
    const listing = try fixtures.TestingListing.read(storage, tmp, .{});
    const parent = create.row.sender_ref.bytes;
    if (installed) try listing.expectReferences(&.{ parent, create.row.target_ref.bytes }) else try listing.expectReferences(&.{parent});
    var listed = try fixtures.testingListRow(storage, tmp, &parent);
    defer listed.deinit();
    try std.testing.expectEqual(@intFromBool(installed), try listed.number(&.{"descendant_count"}));
}

fn deliverOnce(storage: *store.Store, stop: *const peer.Envelope) !void {
    const head = (try storage.nextDeliveryOnPair(stop.address())).?;
    try std.testing.expectEqualDeep(stop.address(), head.address());
    try std.testing.expectEqualStrings(stop.key.slice(), head.key.slice());
    try std.testing.expectEqual(.applied, storage.receiveStop(stop, .{}));
    try std.testing.expectEqual(.replayed, storage.receiveStop(&head, .{}));
    try std.testing.expect(try storage.acknowledgeDelivery(stop, .{}));
    try std.testing.expect(try storage.nextDeliveryOnPair(stop.address()) == null);
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND stop_position IS NOT NULL AND parent_caused=1 AND command_key=?2", .{ stop.target(), stop.local_key.slice() }));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_outbox WHERE outbox_id=?1 AND answer=1", .{stop.address().id}));
}

test "creation Stop after reservation or installation waits for F and selects the initial input once" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |installed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const agent = try Agent.propose(&storage, &tmp, false);
                const create = try agent.post(&storage, true, false);
                try expectVisible(&storage, &tmp, &create, false);
                if (installed) try std.testing.expectEqual(.applied, storage.receiveCreateMail(&create, .{}));
                var request = try fixtures.completeSessionStop("stop-parent", agent.parent.slice());
                try std.testing.expectEqual(.pending, storage.stopSession(&request, .{}).accepted.completion);
                const stop = try pendingStop(&storage, &create);
                try expectDeferred(&storage, &create, &stop);
                if (!installed) try std.testing.expectEqual(.applied, storage.receiveCreateMail(&create, .{}));
                try expectVisible(&storage, &tmp, &create, true);
                try std.testing.expectEqual(.started, (try storage.finishCreate(&create, null, .{})).?.agent);
                try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(create.target())).pending_messages);
                try deliverOnce(&storage, &stop);
                try std.testing.expectEqual(0, (try storage.inspectSessionForTesting(create.target())).pending_messages);
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM command c JOIN admission m ON m.session_ref=c.session_ref AND m.admission_id=c.admission_cutoff WHERE c.command_key=?1", .{stop.local_key.slice()}));
                try std.testing.expectEqual(.completed, storage.stopSession(&request, .{}).accepted.completion);
                try expectVisible(&storage, &tmp, &create, true);
            }
        }
    }.run);
}

test "creation Stop from archive or full context includes the reservation and relays to descendants" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ true, false }) |archive| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                _ = try issueBirth(&storage, null);
                const create = try postConfigure(&storage);
                const parent = create.row.sender_ref.slice();
                if (archive) {
                    var request: @import("../../protocol.zig").SessionArchiveCommand = .{ .archived = true };
                    try request.session.set(parent);
                    try request.key.set("archive");
                    try std.testing.expect(storage.archiveSession(&request, .{}) == .accepted);
                } else {
                    try testing.submitTestMessage(&storage, &tmp, "full", "message", parent, "input");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                    const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
                    const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                }
                const stop = try pendingStop(&storage, &create);
                try expectDeferred(&storage, &create, &stop);
                try std.testing.expectEqual(.applied, storage.receiveCreateMail(&create, .{}));
                try std.testing.expect(try storage.acknowledgeDelivery(&create, .{}));
                const leaf = try testing.configureTestSession(&storage, "leaf");
                try testing.attach(&storage, create.target(), leaf.slice());
                try deliverOnce(&storage, &stop);
                const relay = (try storage.nextDelivery()).?;
                try std.testing.expectEqualStrings(leaf.slice(), relay.target());
                try std.testing.expectEqualStrings(create.target(), relay.row.sender_ref.slice());
                try std.testing.expectEqual(stop.row.target_seq, relay.row.sender_seq);
                try std.testing.expectEqualStrings(parent, relay.row.origin_ref.slice());
                try std.testing.expectEqual(stop.row.origin_seq, relay.row.origin_seq);
                try std.testing.expectEqual(stop.row.cause_position, relay.row.cause_position);
                try deliverOnce(&storage, &relay);
                try std.testing.expect(try storage.nextDelivery() == null);
            }
        }
    }.run);
}

pub fn measureStopOrder(case: *testing.Case, meter: *fixtures.RoundMeter, replies: *testing.ReplyDigest) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.legacyStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const previous = meter.storage;
    meter.storage = &storage;
    defer meter.storage = previous;
    const create = try postConfigure(&storage);
    var request = try fixtures.completeSessionStop("stop-unborn", create.row.sender_ref.slice());
    try std.testing.expect(storage.stopSession(&request, .{}) == .accepted);
    const stop = try pendingStop(&storage, &create);
    meter.start();
    try std.testing.expectEqual(.deferred, replies.keep(storage.receiveStop(&stop, .{})));
    try meter.stop(.stopBlocked);
    try std.testing.expectEqual(.aborted, storage.abortCreate(try commands.CreateIdentity.mailKey(&create), .{}));
    try expectDeferred(&storage, &create, &stop);
    try std.testing.expectEqual(.aborted, (try storage.finishCreate(&create, null, .{})).?);
    try std.testing.expectEqual(.gone, storage.receiveStop(&stop, .{}));
    const receipt = (try storage.readReceipt(&stop)).?;
    try std.testing.expect(!receipt.reply.present and !receipt.reply.accepted);
    meter.start();
    try std.testing.expect(try replies.keep(storage.recordReceipt(receipt, .{})));
    try meter.stop(.recordGoneStop);
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='stop' AND answer=0", .{}));
    try checkDelivery(&storage, false);
}

test "creation Stop before P selects no future edge and a later Stop answers gone only after abort F" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try testing.configureTestSession(&storage, "parent");
            var before = try fixtures.completeSessionStop("before", parent.slice());
            try std.testing.expect(storage.stopSession(&before, .{}) == .accepted);
            const create = try postAttached(&storage, parent.slice());
            try std.testing.expect(storage.stopSession(&before, .{}).accepted.replayed);
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='stop'", .{}));
            var after = try fixtures.completeSessionStop("after", parent.slice());
            try std.testing.expect(storage.stopSession(&after, .{}) == .accepted);
            const stop = try pendingStop(&storage, &create);
            try std.testing.expectEqual(.aborted, storage.abortCreate(try commands.CreateIdentity.mailKey(&create), .{}));
            try expectDeferred(&storage, &create, &stop);
            try std.testing.expect(try storage.acknowledgeDelivery(&create, .{}));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=1 AND since IS NULL", .{}));
            try std.testing.expectEqual(.gone, storage.receiveStop(&stop, .{}));
            try std.testing.expect(try storage.acknowledgeDelivery(&stop, .{}));
            try checkDelivery(&storage, false);
            try expectVisible(&storage, &tmp, &create, false);
        }
    }.run);
}

test "creation Stop deferral skips the pair once, wraps to create and preserves incoming origin" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try testing.configureTestSession(&storage, "root");
            const parent = try testing.configureTestSession(&storage, "parent");
            const sibling = try testing.configureTestSession(&storage, "sibling");
            try testing.attach(&storage, root.slice(), parent.slice());
            var request = try fixtures.completeSessionStop("root-stop", root.slice());
            try std.testing.expect(storage.stopSession(&request, .{}) == .accepted);
            const incoming = (try storage.nextDelivery()).?;
            const create = try postAttached(&storage, parent.slice());
            try testing.deliverStop(&storage, &incoming);
            var origin = create;
            origin.row.origin_ref = incoming.row.origin_ref;
            origin.row.origin_seq = incoming.row.origin_seq;
            const stop = try pendingStop(&storage, &origin);
            try std.testing.expectEqual(incoming.row.cause_position, stop.row.cause_position);
            try testing.attach(&storage, root.slice(), sibling.slice());
            var later = try fixtures.completeSessionStop("later", root.slice());
            try std.testing.expect(storage.stopSession(&later, .{}) == .accepted);
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            try std.testing.expectEqual(.deferred, storage.receiveStop(&stop, .{}));
            const other = (try storage.nextDelivery()).?;
            try std.testing.expectEqual(.stop, other.row.kind);
            try std.testing.expect(other.row.sender_ref.eql(root.slice()));
            try std.testing.expectEqualDeep(create.address(), (try storage.nextDelivery()).?.address());
            try std.testing.expectEqual(.applied, storage.receiveCreateMail(&create, .{}));
            try std.testing.expect(try storage.acknowledgeDelivery(&create, .{}));
            try deliverOnce(&storage, &stop);
            try testing.drainPeerMail(&storage);
            try std.testing.expectEqual(2, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND stop_position IS NOT NULL AND parent_caused=1", .{create.target()}));
        }
    }.run);
}

fn published(storage: *store.Store) !u64 {
    return testing.queryU64(storage, "SELECT last_seq FROM session_publication WHERE slot=1", .{});
}

test "creation publishes a delayed birth after the faster root and outside its list ceiling" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var request = try reservationTemplate(&storage);
            const birth = try issueBirth(&storage, &request);
            try std.testing.expectEqual(1, try published(&storage));
            const width = @import("../../protocol.zig").session_list_page_size;
            var first: [width][6]u8 = undefined;
            first[0] = request.key.sender.ref;
            for (first[1..], 1..) |*ref, index| {
                var buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&buffer, "page-{d}", .{index});
                ref.* = (try testing.configureTestSession(&storage, key)).slice()[0..6].*;
            }
            const fast = try testing.configureTestSession(&storage, "fast");
            const page = try fixtures.TestingListing.read(&storage, &tmp, .{});
            try page.expectReferences(&first);
            const cursor = page.next.?;
            try std.testing.expectEqual(width, cursor.after);
            try std.testing.expectEqual(width + 1, cursor.ceiling);
            try std.testing.expectEqual(cursor.ceiling, try published(&storage));
            const since = storage.recordedGeneration();
            try std.testing.expectEqual(.applied, storage.receiveCreate(request.key, .{}));
            try expectLegacyInstallation(&storage, since, &request);
            try std.testing.expectEqual(.replayed, storage.receiveCreate(request.key, .{}));
            const end = try published(&storage);
            try std.testing.expectEqual(cursor.ceiling + 1, end);
            const tail = try fixtures.TestingListing.read(&storage, &tmp, cursor);
            try tail.expectReferences(&.{fast.slice()[0..6].*});
            const later = try fixtures.TestingListing.read(&storage, &tmp, .{ .since = page.since });
            var changed = [_][6]u8{ request.key.sender.ref, request.key.target.ref };
            std.mem.sort([6]u8, &changed, {}, fixtures.testingIdLess);
            try later.expectReferences(&changed);
            const fresh = try fixtures.TestingListing.read(&storage, &tmp, .{});
            const rest = try fixtures.TestingListing.read(&storage, &tmp, fresh.next.?);
            try rest.expectReferences(&.{ fast.slice()[0..6].*, request.key.target.ref });
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='v948er' AND birth_id=?1 AND created_seq=?2 AND workspace_key=1 AND parent_seq=?3", .{ birth, end, request.key.sender.seq }));
            try std.testing.expectEqual(end, try testing.queryU64(&storage, "SELECT count(DISTINCT birth_id) FROM session", .{}));
            try std.testing.expectEqual(end, try testing.queryU64(&storage, "SELECT birth_id_mark FROM store_lane WHERE lane=0", .{}));
        }
    }.run);
}

test "creation publication counts a range once and rejects exhaustion" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try testing.exec(&storage, "UPDATE session_publication SET last_seq=9223372036854775804", .{});
            try allocate(&storage, 3);
            try std.testing.expectEqual(std.math.maxInt(i64), try published(&storage));
            try std.testing.expectError(error.CorruptStore, allocate(&storage, 1));
        }

        fn allocate(storage: *store.Store, count: u64) !void {
            const Batch = struct {
                pub const Guards = error{};
                count: u64,
                publication: @import("../domain/configuration.zig").Publication = undefined,

                pub fn step(self: *@This(), r: anytype, ran: u32) !fixtures.TestingAsk {
                    if (ran == 0) {
                        try self.publication.allocate(r, self.count);
                        return .round;
                    }
                    for (0..3) |ordinal| try std.testing.expectEqual(9223372036854775805 + @as(u64, ordinal), (try self.publication.at(ordinal)).value);
                    try std.testing.expectError(error.CorruptStore, self.publication.at(3));
                    return .commit;
                }
            };
            const entry = try store.enter(storage.testingLane(), .none);
            defer entry.release();
            var batch: Batch = .{ .count = count };
            try fixtures.TestingScript(Batch).run(&entry, &batch);
        }
    }.run);
}

const birth_claim = @import("../domain/birth_claim.zig");
const creation_mail = @import("../domain/creation_mail.zig");
const transition = @import("../transition.zig");
const Driver = @import("mail.zig").Driver;
const client_reply = @import("../../command_reply.zig");

const Submission = struct {
    parent: Ref,
    source: creation.Source,
    key: []const u8,
    digest: [32]u8,

    fn select(input: Submission, entry: *const store.Entry, io: std.Io) !birth_claim.Selection {
        var a: access.Access(.read, error{}) = .open(entry);
        defer a.deinit();
        return birth_claim.select(&a, io, input.parent.bytes, input.key, input.source, input.digest);
    }

    fn retry(input: Submission, storage: *store.Store) !birth_claim.Selection {
        const entry = try store.enter(storage.testingLane(), .none);
        defer entry.release();
        return input.select(&entry, storage.io);
    }

    fn send(input: Submission, storage: *store.Store, comptime T: type, value: T.Input) !@import("../session_mail.zig").Address {
        const Address = @import("../session_mail.zig").Address;
        const Job = struct {
            plan: ?commands.CreatePlan = null,

            fn commit(lane: *store.Lane, job: *@This(), submission: Submission, original: T.Input) !Address {
                const entry = try store.enter(lane, .none);
                defer entry.release();
                if (job.plan == null) job.plan = .{ .selected = (try submission.select(&entry, lane.host.io)).fresh };
                var t: T = .{ .input = original };
                defer if (@hasDecl(T, "deinit")) t.deinit();
                t.input.plan = &job.plan.?;
                _ = try entry.finishTransaction(T.Ordinary, .{}, transition.run(&entry, T, &t, .{}));
                return job.plan.?.posted orelse error.ExpectedPost;
            }
        };
        var job: Job = .{};
        return storage.queue().write(Job.commit, storage.testingLane(), .{ &job, input, value });
    }
};

test "creation mail K=1 installs and settles each source, loses tokens and arbitrates retries" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(creation.Source)) |source| try mailCreation(case, source, .create);
        }
    }.run);
}

test "creation mail abort wins the create watermark and retains both names" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]creation.Source{ .configure, .attached_agent, .standalone_agent }) |source| try mailCreation(case, source, .abort);
        }
    }.run);
}

test "creation mail F fences a changed claim and cleans up a replaced caller without resolving it" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try mailCreation(case, .attached_agent, .wrong_claim);
            try mailCreation(case, .standalone_agent, .gone);
        }
    }.run);
}

test "creation mail Stop follows P and a lost C token before F, including abort and gone" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try mailCreation(case, .attached_agent, .stop);
            try mailCreation(case, .attached_agent, .abort_stop);
        }
    }.run);
}

fn mailCreation(case: *testing.Case, source: creation.Source, scenario: enum { create, abort, wrong_claim, gone, stop, abort_stop }) !void {
    const abort = scenario == .abort or scenario == .abort_stop;
    const stopped = scenario == .stop or scenario == .abort_stop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const agent = if (source.agent()) try Agent.propose(&storage, &tmp, false) else null;
    const parent = if (agent) |a| a.parent else try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
    var spec = try fixtures.testingAgentSpec(&.{}, "ask");
    spec.parent.state = .value;
    try spec.parent.value.set(parent.slice());
    const configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("config\x00key") };
    const message: wire.MessageCommand = .{ .configuration = spec, .key = try .from("message\x00key") };
    var used: std.atomic.Value(u64) = .init(0);
    var capture: @import("../../InputCapture.zig") = undefined;
    var saving: @import("../domain/content_parts.zig").Saving = undefined;
    if (source == .message) saving = try .init(.{ .captured = try testing.captureTestParts(&tmp, &capture, &used, &.{ .{ .bytes = "first" }, .{ .bytes = "second" } }) });
    defer if (source == .message) capture.close();
    var key: [128]u8 = undefined;
    const submission: Submission = .{
        .source = source,
        .parent = parent,
        .key = if (agent) |a| commands.startAgentKey(&key, a.binding.action_id) else if (source == .message) message.key.slice() else configure.key.slice(),
        .digest = switch (source) {
            .message => message.semanticDigestForInput(saving.reference),
            .configure => configure.semanticDigest(),
            else => commands.startAgentDigest(&@import("../../content_string.zig").digest(task)),
        },
    };
    var config_reply: client_reply.ConfigureReply = undefined;
    var message_reply: client_reply.MessageReply = undefined;
    var receipt: client_reply.CreationConfiguration = undefined;
    var result_buffer: [@import("../../tool_record.zig").HostToolSet.max_refusal_message_bytes]u8 = undefined;
    const posted = switch (source) {
        .configure => try submission.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &configure, .preset = null, .initial_skills = &initial, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &config_reply, .receipt = &receipt }),
        .message => try submission.send(&storage, commands.SubmitMessage, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &message, .initial_skills = &initial, .captured = &bound, .committed = null, .parts_saving = &saving, .reply = &message_reply, .receipt = &receipt }),
        else => try submission.send(&storage, commands.StartAgent, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .caller = parent.slice(), .task = task, .attached = source == .attached_agent, .configuration = &spec, .binding = agent.?.binding, .initial_skills = &initial, .captured = &bound, .committed = null, .choice = .{ .model = "model-a", .connection = "codex" }, .result_buffer = &result_buffer }),
    };
    const child: []const u8 = &posted.pair.to.ref;
    const count = testing.queryU64;
    try std.testing.expectEqualDeep(posted, (try submission.retry(&storage)).join);
    var conflict = submission;
    conflict.digest[0] ^= 1;
    try std.testing.expect(try conflict.retry(&storage) == .conflict);
    if (source == .configure or source == .message) {
        const competing = try fixtures.completeSessionStop(submission.key, parent.slice());
        try std.testing.expect(storage.stopSession(&competing, .{}) == .conflict);
    }
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_create", .{}));
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session WHERE session_ref=?1", .{child}));
    try std.testing.expectEqual(@as(u64, @intFromBool(source != .standalone_agent)), try count(&storage, "SELECT count(*) FROM session_child WHERE sender_ref=?1 AND sender_seq=?2 AND child_ref=?3 AND child_seq=?4 AND since IS NULL AND retired=0", .{ parent.slice(), posted.pair.from.id, child, posted.pair.to.id }));
    var driver: Driver = .{ .storage = &storage };
    defer driver.queue.deinit(std.testing.allocator);
    var hook: creation_mail.Hook = .{ .projection = &receipt, .abort = abort };
    if (stopped) {
        const request = try fixtures.completeSessionStop("stop-after-P", parent.slice());
        try std.testing.expectEqual(.pending, storage.stopSession(&request, .{}).accepted.completion);
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop' AND outbox_id>?1 AND target_birth=?2", .{ posted.id, posted.pair.to.id }));
    }
    try std.testing.expectEqual(1, try driver.discover());
    try std.testing.expectEqual(1, try driver.deliver(&hook, true, .{}));
    try std.testing.expectEqualDeep(posted, (try submission.retry(&storage)).join);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
    hook.abort = !abort;
    try std.testing.expectEqual(1, try driver.deliver(&hook, false, .{}));
    if (stopped) {
        var tree: @import("../domain/tree_mail.zig").Hook = .{};
        try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='owed' AND sender_birth=?1", .{posted.pair.to.id}));
        try std.testing.expectEqual(1, try driver.deliver(&tree, true, .{}));
        try std.testing.expectEqual(1, try driver.deliver(&tree, false, .{}));
        try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1 AND admission_cutoff>0", .{child}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id=?1", .{posted.id}));
        var reverse: Driver = .{ .storage = &storage };
        defer reverse.queue.deinit(std.testing.allocator);
        try std.testing.expectEqual(1, try reverse.discover());
        try std.testing.expectEqual(1, try reverse.deliver(&hook, false, .{}));
        try std.testing.expectEqual(1, try reverse.deliver(&tree, false, .{}));
        if (!abort) {
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_child e JOIN admission m ON m.session_ref=e.child_ref WHERE e.since=m.admitted_at", .{}));
            try std.testing.expectEqual(1, try reverse.deliver(&tree, false, .{}));
        }
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        try std.testing.expectEqual(@as(u64, @intFromBool(abort)), try count(&storage, "SELECT count(*) FROM session_child WHERE retired=1 AND child_seq=?1", .{posted.pair.to.id}));
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_outbox", .{}));
        return;
    }
    try std.testing.expectEqual(1, try driver.discover());
    try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND birth_id=?2 AND created_seq=2", .{ child, posted.pair.to.id }));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_received WHERE through_id=?1", .{posted.id}));
    if (scenario == .wrong_claim) {
        try testing.exec(&storage, "UPDATE action_operation SET peer_outbox_id=peer_outbox_id+1", .{});
        try std.testing.expectError(error.CorruptStore, driver.deliver(&hook, false, .{}));
        try std.testing.expect(storage.isFenced() and hook.result == null);
        return;
    }
    if (scenario == .gone) {
        try testing.exec(&storage, "UPDATE session SET birth_id=birth_id+100 WHERE session_ref=?1", .{parent.slice()});
        _ = try driver.deliver(&hook, false, .{});
        try std.testing.expect(hook.result == null);
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM birth_reservation WHERE request_id IS NOT NULL OR NOT EXISTS(SELECT 1 FROM command c WHERE c.command_key=birth_reservation.command_key)", .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id=?1", .{posted.id}));
        return;
    }
    if (source == .message) try testing.failReadsOf(&storage, "session_revision");
    _ = try driver.deliver(&hook, true, .{});
    const result = hook.result orelse return error.MissingAnswer;
    _ = try driver.deliver(&hook, false, .{});
    try std.testing.expect(hook.result == null);
    if (source == .message) try testing.restoreReadsOf(&storage, "session_revision");
    if (!abort and (source == .message or source == .attached_agent)) {
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='owed'", .{}));
        var tree: @import("../domain/tree_mail.zig").Hook = .{};
        try std.testing.expectEqual(1, try driver.deliver(&tree, false, .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_child e JOIN admission m ON m.session_ref=e.child_ref WHERE e.since=m.admitted_at", .{}));
    }
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
    try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_received", .{}));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM birth_reservation WHERE request_id IS NULL", .{}));
    try std.testing.expectEqual(@as(u64, @intFromBool(!abort and source != .standalone_agent)), try count(&storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND retired=0", .{child}));
    try std.testing.expectEqual(if (abort) birth_claim.Selection.aborted else birth_claim.Selection.existing_command, std.meta.activeTag(try submission.retry(&storage)));
    if (agent) |a| {
        try std.testing.expectEqual(if (abort) commands.AgentStart.failed else commands.AgentStart.started, result.agent);
        try a.expectResult(&storage, if (abort) null else child, posted.id);
        if (!abort) try ChoiceCase.insert.check(&storage, parent.slice());
    } else if (abort) try std.testing.expect(result == .aborted) else if (source == .configure) {
        try std.testing.expectEqualStrings(child, result.configure.session.slice());
        try std.testing.expect(result.configure.created and result.configure.revision == 1 and !result.configure.replayed);
        try std.testing.expect(result.configure.configuration.?.workspace.len > 0);
    } else {
        try std.testing.expectEqualStrings(child, result.message.session.slice());
        try std.testing.expectEqualDeep(saving.reference.identity(), result.message.content.identity());
        try std.testing.expect(!result.message.replayed and result.message.content == .parts);
        try std.testing.expectEqual(result.message.admission_id, try count(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1", .{child}));
    }
}

test "creation mail C rollback preserves the request and spends no publication" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try rollback(case, false);
            try rollback(case, true);
        }

        fn rollback(case: *testing.Case, converted: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            storage.testing_legacy_mail = converted;
            const parent = try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
            if (converted) try testing.convertMail(&storage);
            var spec = try fixtures.testingAgentSpec(&.{}, "ask");
            spec.parent.state = .value;
            try spec.parent.value.set(parent.slice());
            const command: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("rollback") };
            const input: Submission = .{ .parent = parent, .source = .configure, .key = command.key.slice(), .digest = command.semanticDigest() };
            var reply: client_reply.ConfigureReply = undefined;
            _ = try issueBirth(&storage, null);
            const posted = try input.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &command, .preset = null, .initial_skills = null, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &reply, .receipt = null });
            var driver: Driver = .{ .storage = &storage };
            defer driver.queue.deinit(std.testing.allocator);
            var hook: creation_mail.Hook = .{};
            try std.testing.expectEqual(1, try driver.discover());
            try std.testing.expectError(error.InjectedCommitFailure, driver.deliver(&hook, false, .{ .before_commit = true }));
            try storage.close();
            opened = false;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            if (converted) try store.activateMailForTesting(&storage);
            try std.testing.expectEqualDeep(posted, (try input.retry(&storage)).join);
            try std.testing.expectEqual(1, try published(&storage));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_received", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
            const since = storage.recordedGeneration();
            try std.testing.expectEqual(1, try driver.deliver(&hook, false, .{}));
            try expectOnlyChange(&storage, since, &posted.pair.to.ref);
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE sender_ref=?1 AND sender_seq=?2 AND child_ref=?3 AND child_seq=?4 AND retired=0 AND since IS NULL", .{ parent.slice(), posted.pair.from.id, @as([]const u8, &posted.pair.to.ref), posted.pair.to.id }));
            try std.testing.expectEqual(2, try published(&storage));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE birth_id=?1 AND created_seq=2", .{posted.pair.to.id}));
        }
    }.run);
}
