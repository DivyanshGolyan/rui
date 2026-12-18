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
    const entry = try store.enter(storage, .none);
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
            self.seq = try r.identity(.created_seq);
            if (self.request) |pending| {
                pending.key.target.seq = self.seq;
                try creation.save(r, pending);
            }
            return .commit;
        }
    };
    const entry = try store.enter(storage, .none);
    defer entry.release();
    var issue: Issue = .{ .request = request };
    try fixtures.TestingScript(Issue).run(&entry, &issue);
    return issue.seq;
}

fn load(storage: *store.Store, arena: std.mem.Allocator, key: creation.Key) !creation.Request {
    const entry = try store.enter(storage, .none);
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
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const sender = try testing.configureTestSession(&storage, "sender");
    const seq = try testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{sender.slice()});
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
    const seq = try testing.queryU64(storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{sender.slice()});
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
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
        var choices: usize = 3;
        fn random(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            @memset(bytes, @intCast((draws orelse 0) % choices));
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
    Entropy.choices = 3;
    try testing.testingStore(case, &storage, &tmp, io);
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
    try testing.exec(&storage, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT sender_ref,sender_seq,'333333',target_seq,99,sender_ref,sender_seq,1,'stop' FROM session_create", .{});
    Entropy.draws = 0;
    Entropy.choices = 5;
    const command: wire.ConfigureCommand = .{ .configuration = try childSpec(&request.key.sender.ref), .key = try .from("redraw") };
    const result = try storage.createClient(.{ .input = .{ .configure = .{ .command = &command } } }, .{});
    try std.testing.expectEqualStrings("444444", result.configure.accepted.session.slice());
}

test "creation request birth remains above the reserved sequence on reopen and MySQL rerun" {
    try testing.forEachEngine(reservedFloor);
}

fn reservedFloor(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    const reserved = blk: {
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var request = try reservationTemplate(&storage);
        const seq = try issueBirth(&storage, &request);
        try std.testing.expectEqual(seq, try testing.queryU64(&storage, "SELECT target_seq FROM session_create", .{}));
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE created_seq=?1", .{seq}));
        try testing.exec(&storage, "UPDATE store_lane SET created_seq_mark=?1", .{request.key.sender.seq});
        break :blk seq;
    };
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const before = if (case.rerun) storage.engine.mysql.state.testing_shape.reconnects else 0;
    const next = try testing.configureTestSession(&storage, "after-reopen");
    if (case.rerun) try std.testing.expect(storage.engine.mysql.state.testing_shape.reconnects > before);
    const seq = try testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{next.slice()});
    try std.testing.expectEqual(reserved + 1, seq);
    try testing.exec(&storage, "UPDATE session_create SET target_seq=9223372036854775807", .{});
    try testing.reloadIdentities(&storage);
    try std.testing.expectError(error.IdentityExhausted, issueBirth(&storage, null));
}

pub fn measureCreate(meter: *@import("../tests.zig").RoundMeter, replies: *testing.ReplyDigest) !void {
    const storage = meter.storage;
    meter.start();
    try storage.recoverCreates();
    try meter.stop(.recoverCreates);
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
    const mail = (try storage.nextDeliveryOnPair(try Reserve.address(request.key))).?;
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
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const previous = meter.storage;
        meter.storage = &storage;
        defer meter.storage = previous;
        const parent = try testing.configureTestSession(&storage, "parent");
        var spec = try childSpec(parent.slice());
        var receipt: @import("../../command_reply.zig").CreationConfiguration = undefined;
        const configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("configure") };
        const first = try Reserve.postPrepared(&storage, &.{ .input = .{ .configure = .{ .command = &configure } }, .receipt = &receipt }, null, meter);
        try storage.deliverCreate(&first, .{});
        try spec.parent.value.set(first.target());
        const message = try childMessage(&spec);
        const second = try Reserve.postPrepared(&storage, &.{ .input = .{ .message = .{ .command = &message } }, .receipt = &receipt }, null, meter);
        try storage.deliverCreate(&second, .{});
    }
    const Path = enum { record, deliver, installed };
    for (std.enums.values(Path)) |path| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const previous = meter.storage;
        meter.storage = &storage;
        defer meter.storage = previous;
        const agent = try Agent.propose(&storage, &tmp, false);
        const mail = try agent.post(&storage, true, true);
        if (path != .deliver) try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
        if (path == .record) {
            const receipt = (try storage.readReceipt(&mail)).?;
            meter.start();
            try std.testing.expect(try replies.keep(storage.recordReceipt(receipt, .{})));
            try meter.stop(.recordAgentCreation);
        } else {
            meter.start();
            try storage.deliverCreate(&mail, .{});
            try meter.stop(if (path == .deliver) .deliverCreate else .resumeCreate);
        }
    }
}

test "creation request writers recheck the winning receipt without reading sender rows" {
    try testing.forEachEngine(isolatedWriters);
}

fn isolatedWriters(case: *testing.Case) !void {
    for ([_]bool{ false, true }) |abort_first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        opened = true;
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target='v948er'", .{}));
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref='v948er'", .{}));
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

fn receiveOnlyChild(storage: *store.Store, request: *const creation.Request) !void {
    const parent = &request.key.sender.ref;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const session = try sessionRow(storage, arena.allocator(), "session", parent);
    const state = try sessionRow(storage, arena.allocator(), "session_state", parent);
    const tables = [_][]const u8{ "session_child", "session_model_choice", "action_operation", "session_create", "session_create_capture" };
    var rows: [tables.len]testing.TableRows = undefined;
    for (tables, &rows) |table, *saved| saved.* = try testing.tableRows(storage, arena.allocator(), table);
    const since = storage.recordedGeneration();
    try std.testing.expectEqual(.applied, storage.receiveCreate(request.key, .{}));
    try expectOnlyChange(storage, since, request.key.child());
    for (tables, &rows) |table, *saved| try std.testing.expectEqualDeep(saved.*, try testing.tableRows(storage, arena.allocator(), table));
    try std.testing.expectEqualDeep(session, try sessionRow(storage, arena.allocator(), "session", parent));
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
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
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

const Reserve = fixtures.TestingReservation;
const task = Reserve.task;
pub const postConfigure = Reserve.postConfigure;

fn checkReservation(self: *Reserve) !void {
    const storage = self.configuring.storage;
    self.prepare();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const tables = [_][]const u8{ "session", "session_state", "session_revision", "command", "admission", "context_capture", "conversation_entry", "session_child", "session_outbox", "action_operation" };
    var rows: [tables.len]testing.TableRows = undefined;
    for (tables, &rows) |table, *before| before.* = try testing.tableRows(storage, arena.allocator(), table);
    {
        const entry = try store.enter(storage, .none);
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

fn compareChild(storage: *store.Store, prior: []const u8, child: []const u8, source: creation.Source, catalog: bool) !void {
    const settings = (try store.readSessionForTesting(storage, prior)).?;
    var actual = (try store.readSessionForTesting(storage, child)).?;
    actual.created_at = settings.created_at;
    try expectSettings(&settings, &actual);
    try std.testing.expectEqual(1, actual.revision);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const revisions = try testing.tableRows(storage, arena.allocator(), "session_revision");
    const previous = try findSession(revisions, prior);
    const revision = try findSession(revisions, child);
    for (revisions.names, previous, revision) |name, before, after| {
        if (std.mem.eql(u8, name, "session_ref") or std.mem.eql(u8, name, "command_key")) continue;
        for (@import("../catalog.zig").stamp_columns) |stamp| {
            if (std.mem.eql(u8, name, stamp)) break;
        } else try std.testing.expectEqualDeep(before, after);
    }
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session s JOIN session p ON p.session_ref=?1 JOIN session_state ss ON ss.session_ref=s.session_ref JOIN session_state ps ON ps.session_ref=p.session_ref " ++
        "WHERE s.session_ref=?2 AND s.creator_ref=p.creator_ref AND s.workspace_digest=p.workspace_digest AND ss.offer_key=ps.offer_key AND ss.offer_set=ps.offer_set AND coalesce(s.compaction_default_derived,-1)=coalesce(p.compaction_default_derived,-1)", .{ prior, child }));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM command c JOIN command p ON p.target=?1 WHERE c.target=?2 AND c.input_digest=p.input_digest AND c.kind=p.kind AND c.created=1 AND c.revision=1 AND coalesce(c.primary_content_id,0)=coalesce(p.primary_content_id,0)", .{ prior, child }));
    try std.testing.expectEqual(@intFromBool(catalog), try testing.queryU64(storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1", .{child}));
    try std.testing.expectEqual(@intFromBool(catalog), try testing.queryU64(storage, "SELECT count(*) FROM conversation_entry e JOIN conversation_entry p ON p.session_ref=?1 AND e.entry_ordinal=p.entry_ordinal AND e.session_position=p.session_position AND e.entry_kind=p.entry_kind AND e.catalog_content_id=p.catalog_content_id AND e.content_id=p.content_id WHERE e.session_ref=?2", .{ prior, child }));
    if (source == .configure) {
        try std.testing.expectEqual(0, try testing.queryU64(storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{child}));
        return;
    }
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM admission m JOIN admission a ON a.session_ref=?1 WHERE m.session_ref=?2 AND m.content_id=a.content_id AND m.admission_position=a.admission_position AND m.source_kind=a.source_kind AND coalesce(m.sender_session_ref,'')=coalesce(a.sender_session_ref,'')", .{ prior, child }));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1", .{child}));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1", .{prior}));
    try std.testing.expectEqual(6, try testing.queryU64(storage, "SELECT count(*) FROM context_capture k JOIN context_capture p ON p.session_ref=?1 AND k.sequence=p.sequence AND k.kind=p.kind AND k.content_id=p.content_id WHERE k.session_ref=?2 AND ((k.position=p.position AND k.name=p.name) OR (k.directory=p.directory AND k.directory_digest=p.directory_digest))", .{ prior, child }));
}

fn childSpec(parent: []const u8) !wire.Configuration {
    var spec = try fixtures.testingAgentSpec(&.{"bash"}, "ask");
    spec.parent.state = .value;
    try spec.parent.value.set(parent);
    return spec;
}

fn childMessage(spec: *const wire.Configuration) !wire.MessageCommand {
    return .{
        .configuration = spec.*,
        .key = try .from("message\x00key"),
        .text = .{ .state = .value, .borrowed = task.ptr, .length = task.len, .digest = @import("../../content_string.zig").digest(task) },
    };
}

test "creation request freezes Configure and Message before receiving the same child as local creation" {
    try testing.forEachEngine(clientCreation);
}

fn clientCreation(case: *testing.Case) !void {
    const Path = enum { freeze, staged, split, reopen };
    for ([_]creation.Source{ .configure, .message }) |source| for (std.enums.values(Path)) |path| {
        const deliver = path != .freeze;
        errdefer std.debug.print("client {s} {s}\n", .{ @tagName(source), @tagName(path) });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const parent = try testing.configureTestSession(&storage, "parent");
        var spec = try childSpec(parent.slice());
        if (source == .configure) spec.instructions = .{ .state = .value, .length = 0, .digest = @import("../../content_string.zig").digest("") };
        var configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("config\x00key") };
        var message = try childMessage(&spec);
        const configuring = source == .configure;
        var receipt: @import("../../command_reply.zig").CreationConfiguration = undefined;
        try receipt.tools.set("unpublished");
        const client: store.Store.ClientCreation = .{
            .input = if (configuring) .{ .configure = .{ .command = &configure } } else .{ .message = .{ .command = &message, .captured = &bound } },
            .initial_skills = &initial,
            .receipt = &receipt,
        };
        var reserve: Reserve = .{
            .configuring = .{ .storage = &storage, .session = "", .configuration = &spec, .initial_skills = &initial, .receipt = &receipt },
            .source = source,
            .command_key = if (configuring) configure.key.slice() else message.key.slice(),
            .digest = if (configuring) configure.semanticDigest() else message.semanticDigest(),
            .message = if (configuring) null else &message.text,
            .bound = if (configuring) &.{} else &bound.bound,
        };
        var result: commands.CreationResult = undefined;
        if (path == .split or path == .reopen) {
            if (path == .reopen) {
                const mail = try Reserve.postPrepared(&storage, &client, null, null);
                try std.testing.expectEqualStrings("unpublished", receipt.tools.slice());
                try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1", .{mail.target()}));
                try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target=?1", .{mail.target()}));
                try storage.close();
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
            }
            const before = storage.commitGeneration();
            const first = try storage.createClient(client, .{});
            try std.testing.expectEqual(before + @as(u64, if (path == .reopen) 0 else 3), storage.commitGeneration());
            var retry = client;
            retry.receipt = null;
            const replay = try storage.createClient(retry, .{});
            if (configuring) {
                const value = first.configure.accepted;
                result = .{ .configure = value };
                try std.testing.expect(value.configuration == &receipt and value.replayed == (path == .reopen));
                try std.testing.expect(replay.configure.accepted.replayed and replay.configure.accepted.configuration == null);
                try std.testing.expectEqualStrings(value.session.slice(), replay.configure.accepted.session.slice());
                try std.testing.expectEqual(value.revision, replay.configure.accepted.revision);
            } else {
                const value = first.message.accepted;
                result = .{ .message = value };
                try std.testing.expect(value.configuration == &receipt and value.replayed == (path == .reopen));
                try std.testing.expect(replay.message.accepted.replayed and replay.message.accepted.configuration == null);
                try std.testing.expectEqualStrings(value.session.slice(), replay.message.accepted.session.slice());
                try std.testing.expectEqual(value.admission_id, replay.message.accepted.admission_id);
                try std.testing.expectEqualDeep(value.content, replay.message.accepted.content);
            }
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='create' AND answer=1 AND reply_code='created'", .{}));
        } else if (path == .staged) {
            const mail = try Reserve.postPrepared(&storage, &client, "v948er".*, null);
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
            try checkReservation(&reserve);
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
        const child = if (!deliver) "v948er" else if (configuring) result.configure.session.slice() else result.message.session.slice();
        try compareChild(&storage, prior.slice(), child, source, true);
    };
}

test "creation client refusals, key conflicts and rollback leave no birth, edge, capture or mail" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            inline for (.{ .configure, .message }) |source| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch {};
                const parent = try testing.configureTestSession(&storage, "parent");
                var spec = try childSpec(parent.slice());
                spec.workspace.state = .value;
                try spec.workspace.value.set("/work");
                var configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("refuse") };
                var message = try childMessage(&spec);
                const client: store.Store.ClientCreation = .{
                    .input = if (source == .configure) .{ .configure = .{ .command = &configure } } else .{ .message = .{ .command = &message, .captured = &bound } },
                    .initial_skills = &initial,
                };
                const name = @tagName(source);
                for ([_]bool{ false, true }) |replayed| {
                    const reply = try storage.createClient(client, .{});
                    const refusal = @field(reply, name).rejected;
                    try std.testing.expectEqual(.parent_workspace_forbidden, refusal.code);
                    try std.testing.expectEqual(replayed, refusal.replayed);
                }
                configure.configuration.workspace.state = .omitted;
                message.configuration.?.workspace.state = .omitted;
                const conflict = try storage.createClient(client, .{});
                try std.testing.expect(@field(conflict, name) == .conflict);
                try configure.key.set("rollback");
                try message.key.set("rollback");
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const tables = [_][]const u8{ "store_lane", "session", "session_state", "command", "content" };
                var rows: [tables.len]testing.TableRows = undefined;
                for (tables, &rows) |table, *before| before.* = try testing.tableRows(&storage, arena.allocator(), table);
                const failed = try storage.createClient(client, .{ .before_commit = true });
                try std.testing.expect(@field(failed, name) == .infrastructure_failure and storage.isFenced());
                for (tables, &rows) |table, *before| try std.testing.expectEqualDeep(before.*, try testing.tableRows(&storage, arena.allocator(), table));
                inline for (.{ "session_create", "session_create_capture", "session_child", "session_outbox", "admission", "context_capture" }) |table| {
                    try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM " ++ table, .{}));
                }
            }
        }
    }.run);
}

test "creation client saves paged input and captures once under deferral and replays the admission handle" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const deferred = storage.queue().deferOnThisThread();
            defer deferred.end();
            const parent = try testing.configureTestSession(&storage, "parent");
            const ticket = try storage.durableTicket();
            var used: std.atomic.Value(u64) = .init(0);
            var capture: @import("../../InputCapture.zig") = undefined;
            var parts: [18]testing.MessagePart = @splat(.{ .bytes = "first part" });
            parts[17].bytes = "last";
            const loan = try testing.captureTestParts(&tmp, &capture, &used, &parts);
            defer capture.close();
            var message: wire.MessageCommand = .{ .configuration = try childSpec(parent.slice()), .key = try .from("parts\x00key") };
            const client: store.Store.ClientCreation = .{ .input = .{ .message = .{ .command = &message, .parts = loan, .captured = &bound } }, .initial_skills = &initial };
            const split = (try storage.createClient(client, .{})).message.accepted;
            try std.testing.expectEqual(store.TicketState.durable, storage.ticketState(ticket));
            try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
            try std.testing.expectEqual(split.admission_id, split.content.parts.owner.message);
            const replay = (try storage.createClient(client, .{})).message.accepted;
            try std.testing.expect(!split.replayed and replay.replayed);
            try std.testing.expectEqualDeep(split.content, replay.content);
            try std.testing.expectEqual(parts.len, try testing.queryU64(&storage, "SELECT count(*) FROM content_part WHERE content_id=(SELECT task_content_id FROM session_create)", .{}));
            try message.key.set("local-parts");
            const local = (try storage.submitMessagePartsCapturedSkills(&message, loan, null, &initial, &bound, .{})).accepted;
            try storage.settle();
            try std.testing.expectEqualDeep(local.content.parts.identity, split.content.parts.identity);
            try compareChild(&storage, local.session.slice(), split.session.slice(), .message, true);
        }
    }.run);
}

fn checkDelivery(storage: *store.Store, created: bool) !void {
    try std.testing.expect(try storage.nextDelivery() == null);
    const n: u64 = @intFromBool(created);
    const code: []const u8 = if (created) "created" else "aborted";
    try std.testing.expectEqual(n, try testing.queryU64(storage, "SELECT count(*) FROM session WHERE session_ref='v948er'", .{}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM command WHERE target='v948er' AND kind IN (1,2) AND accepted=?1", .{n}));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_outbox WHERE kind='create' AND answer=?1 AND reply_code=?2", .{ n, code }));
    try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM session_child WHERE child_ref='v948er' AND retired=?1", .{1 - n}));
}

fn postAttached(storage: *store.Store, parent: []const u8) !peer.Envelope {
    return Reserve.postClient(storage, parent, .configure, "v948er".*);
}

test "creation delivery acknowledges an abort and retires only its attached birth" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try checkDelivery(&storage, false);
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
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
        try checkReservation(&reserve);
        try std.testing.expectEqual(.started, try storage.startAgentWithInitialSkills(action.binding, parent.slice(), task, attached, &spec, commits.callback(), catalog, &bound, .{}));
        try compareChild(&storage, commits.calls[0].session.slice(), "v948er", reserve.source, catalog != null);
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
        const entry = try store.enter(storage, .none);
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
                try compareChild(&storage, prior, "v948er", if (attached) .attached_agent else .standalone_agent, true);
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const mail = try postConfigure(&storage);
                try std.testing.expectEqual(.applied, storage.receiveCreateMail(&mail, .{}));
                const receipt = (try storage.readReceipt(&mail)).?;
                switch (damage) {
                    .birth => try testing.exec(&storage, "UPDATE session SET created_seq=created_seq+10 WHERE session_ref='v948er'", .{}),
                    .revision => try testing.exec(&storage, "UPDATE command SET revision=2 WHERE target='v948er'", .{}),
                    .digest => try testing.exec(&storage, "UPDATE command SET input_digest=?1 WHERE target='v948er'", .{testing.Blob{ .bytes = &@as([32]u8, @splat(9)) }}),
                    .cause => try testing.exec(&storage, "UPDATE session_outbox SET cause_position=cause_position+1", .{}),
                    .edge => try testing.exec(&storage, "UPDATE session_child SET retired=1", .{}),
                    .sender => try testing.exec(&storage, "UPDATE session SET created_seq=created_seq+10 WHERE session_ref=?1", .{mail.row.sender_ref.slice()}),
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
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
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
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
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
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

const Crash = enum { posted, rolled_back_c, lost_c, installed, rolled_back_f, lost_f, finished };

fn crashAt(storage: *store.Store, mail: *const peer.Envelope, crash: Crash) !void {
    switch (crash) {
        .posted => return,
        .installed, .rolled_back_f, .lost_f => {
            try std.testing.expectEqual(.applied, storage.receiveCreateMail(mail, .{}));
            if (crash == .installed) return;
        },
        .finished => return storage.deliverCreate(mail, .{}),
        .rolled_back_c, .lost_c => {},
    }
    if (crash == .lost_c or crash == .lost_f) {
        var loss: testing.LostCommitReply = .{};
        loss.arm(storage);
        if (storage.deliverCreate(mail, .{})) return error.ExpectedLostCommit else |_| {}
        try loss.expectLost(storage);
    } else {
        try std.testing.expectError(error.InjectedCommitFailure, storage.deliverCreate(mail, .{ .before_commit = true }));
    }
    try std.testing.expect(storage.isFenced());
    try std.testing.expectError(error.StoreFenced, storage.nextDelivery());
}

test "creation reopen settles each agent commit boundary and replays one answer twice" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(Crash)) |crash| {
                errdefer std.debug.print("creation crash at {s}\n", .{@tagName(crash)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch {};
                const agent = try Agent.propose(&storage, &tmp, false);
                const attached = crash != .lost_f and crash != .posted and crash != .rolled_back_c;
                const mail = try agent.post(&storage, attached, true);
                const position = try testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{agent.parent.slice()});
                try crashAt(&storage, &mail, crash);
                if (crash == .installed) try testing.exec(&storage, "DELETE FROM session_create_capture", .{});
                opened = false;
                if (case.engine == .mysql and (crash == .lost_c or crash == .lost_f)) {
                    try std.testing.expectError(error.StoreCloseFailed, storage.close());
                } else try storage.close();
                for (0..2) |_| {
                    try testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    try std.testing.expect(try storage.nextDelivery() == null);
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND created_seq=?2", .{ mail.target(), mail.row.target_seq }));
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE target=?1 AND created=1 AND accepted=1", .{mail.target()}));
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{mail.target()}));
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='create' AND answer=1 AND reply_code='created'", .{}));
                    try std.testing.expectEqual(@intFromBool(attached), try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=0", .{}));
                    try agent.expectResult(&storage, mail.target(), mail.address().id);
                    try std.testing.expectEqual(position + 1, try testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{agent.parent.slice()}));
                    const generation = storage.commitGeneration();
                    try storage.deliverCreate(&mail, .{});
                    try std.testing.expectEqual(generation, storage.commitGeneration());
                }
            }
        }
    }.run);
}

test "creation reopen finishes Configure and Message before a later Stop and leaves it for the pump" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]creation.Source{ .configure, .message }) |source| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                const mail = blk: {
                    try testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const parent = try testing.configureTestSession(&storage, "parent");
                    const mail = try Reserve.postClient(&storage, parent.slice(), source, "v948er".*);
                    var stop = try fixtures.completeSessionStop("later-stop", parent.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    break :blk mail;
                };
                for (0..2) |attempt| {
                    try testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const stop = try pendingStop(&storage, &mail);
                    try std.testing.expectEqualDeep(stop.address(), (try storage.nextDelivery()).?.address());
                    const replay = (try storage.finishCreate(&mail, null, .{})).?;
                    switch (source) {
                        .configure => try std.testing.expect(replay.configure.replayed),
                        .message => {
                            try std.testing.expect(replay.message.replayed);
                            try std.testing.expectEqual(replay.message.admission_id, try testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1", .{mail.target()}));
                        },
                        else => unreachable,
                    }
                    if (attempt == 1) {
                        try deliverOnce(&storage, &stop);
                        try checkDelivery(&storage, true);
                    }
                }
            }
        }
    }.run);
}

test "creation open rejects orphan claims, multiple births and damaged sender evidence and closes the Store" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            const Damage = enum { orphan, multiple, header, claim, edge, birth };
            for (std.enums.values(Damage)) |damage| {
                errdefer std.debug.print("damaged creation {s}\n", .{@tagName(damage)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store.Store = undefined;
                {
                    try testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const agent = try Agent.propose(&storage, &tmp, false);
                    _ = try agent.post(&storage, true, false);
                    switch (damage) {
                        .orphan => try testing.exec(&storage, "DELETE FROM session_outbox WHERE kind='create'", .{}),
                        .multiple => _ = try Reserve.postClient(&storage, agent.parent.slice(), .configure, "k7m2qx".*),
                        .header => try testing.exec(&storage, "UPDATE session_create SET turn_id=turn_id+1", .{}),
                        .claim => try testing.exec(&storage, "UPDATE action_operation SET peer_outbox_id=peer_outbox_id+1", .{}),
                        .edge => try testing.exec(&storage, "UPDATE session_child SET retired=1", .{}),
                        .birth => {
                            try testing.exec(&storage, "UPDATE session_outbox SET sender_seq=sender_seq+1,origin_seq=origin_seq+1", .{});
                            try testing.exec(&storage, "UPDATE session_create SET sender_seq=sender_seq+1", .{});
                            try testing.exec(&storage, "UPDATE session_child SET sender_seq=sender_seq+1", .{});
                        },
                    }
                }
                for (0..2) |_| try std.testing.expectError(error.CorruptStore, testing.testingStore(case, &storage, &tmp, std.testing.io));
            }
        }
    }.run);
}

test "creation directed delivery settles a deferred predecessor and commits C and F separately" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const mail = try postConfigure(&storage);
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            _ = try testing.configureTestSession(&storage, "unrelated");
            const ticket = try storage.durableTicket();
            const before = storage.commitGeneration();
            const commits = if (storage.engine == .mysql) storage.engine.mysql.state.commit_seq else 0;
            const grouped = storage.engine.inTransaction();
            try storage.deliverCreate(&mail, .{});
            try std.testing.expectEqual(store.TicketState.durable, storage.ticketState(ticket));
            try std.testing.expectEqual(before + 2, storage.commitGeneration());
            try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
            try std.testing.expect(!storage.engine.inTransaction());
            if (storage.engine == .mysql) try std.testing.expectEqual(commits + 2 + @intFromBool(grouped), storage.engine.mysql.state.commit_seq);
            try checkDelivery(&storage, true);
        }
    }.run);
}

test "creation recovery ignores a quiet pump and directed replay requires the saved answer" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const mail = try postConfigure(&storage);
            try testing.exec(&storage, "UPDATE session_outbox SET answer=1,reply_code='created'", .{});
            try std.testing.expect(try storage.nextDelivery() == null);
            try testing.exec(&storage, "UPDATE session_outbox SET answer=NULL,reply_code=NULL", .{});
            try std.testing.expect(try storage.nextDelivery() == null);
            try storage.recoverCreates();
            try checkDelivery(&storage, true);
            try testing.exec(&storage, "UPDATE session_outbox SET answer=0,reply_code='aborted'", .{});
            try std.testing.expectError(error.CorruptStore, storage.deliverCreate(&mail, .{}));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}
