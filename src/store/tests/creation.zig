const std = @import("std");
const testing = @import("../testing.zig");
const store = @import("../Store.zig");
const access = @import("../access.zig");
const creation = @import("../domain/creation.zig");
const connection = @import("../../connection.zig");
const bounded = @import("../../bounded.zig");
const Ref = bounded.Bounded(@import("../../session_id.zig").bytes);
const Label = bounded.Bounded(@import("../../tool_presentation.zig").max_label_bytes);

fn save(storage: *store.Store, request: *const creation.Request) !void {
    const fixtures = @import("../tests.zig");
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
    const fixtures = @import("../tests.zig");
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
    try std.testing.expectEqual(expected.action != null, actual.action != null);
    if (expected.action) |action| {
        try std.testing.expectEqual(action.action_id, actual.action.?.action_id);
        try std.testing.expectEqual(action.parent_operation_id, actual.action.?.parent_operation_id);
        try std.testing.expectEqual(action.turn_id, actual.action.?.turn_id);
        try std.testing.expectEqual(action.choice != null, actual.action.?.choice != null);
        if (action.choice) |choice| {
            try std.testing.expectEqualStrings(choice.model.slice(), actual.action.?.choice.?.model.slice());
            try std.testing.expectEqualDeep(choice.connection, actual.action.?.choice.?.connection);
        }
    }
    try expectSettings(&expected.settings, install.settings);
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
        try testing.exec(&storage, "UPDATE store SET created_seq_mark=?1 WHERE slot=1", .{request.key.sender.seq});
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
    const saved = try testing.tableRows(storage, arena, table);
    try std.testing.expectEqualStrings("session_ref", saved.names[0]);
    for (saved.rows) |row| if (std.mem.eql(u8, row[0].?, session)) return row;
    return error.MissingSession;
}

fn receiveOnlyChild(storage: *store.Store, request: *const creation.Request) !void {
    try save(storage, request);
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
    {
        const ring = storage.lockChanges();
        defer storage.unlockChanges();
        var changed = ring.walk(since).entries;
        try std.testing.expectEqualDeep(request.key.target.ref, changed.next().?.session);
        try std.testing.expect(changed.next() == null);
    }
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
    try receiveOnlyChild(&storage, &request);
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session s JOIN session_revision r ON r.session_ref=s.session_ref JOIN command c ON c.command_key=r.command_key JOIN admission m ON m.command_key=c.command_key JOIN context_capture k ON k.admission_id=m.admission_id JOIN conversation_entry e ON e.session_ref=s.session_ref " ++
        "WHERE s.session_ref='v948er' AND s.compaction_default_derived=1 AND r.revision=1 AND c.kind=2 AND c.accepted=1 AND c.created=0 AND c.revision=0 AND c.primary_content_id=m.content_id AND m.content_id=?1 AND m.source_kind=1 AND m.sender_session_ref IS NULL AND e.session_position=1 AND e.catalog_content_id=?2 AND m.admission_position=2 AND k.name='review'", .{ request.task_content_id.?, text }));
}

test "creation request matches start_agent settings, task receipt and captures in both attachment modes" {
    try testing.forEachEngine(agentTask);
}

fn agentTask(case: *testing.Case) !void {
    const fixtures = @import("../tests.zig");
    for ([_]bool{ true, false }) |attached| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var path: [@import("../../protocol.zig").max_workspace_bytes]u8 = undefined;
        var create = try testing.completeConfiguration("parent", "", try testing.canonicalCwd(std.testing.io, &path), "model-a");
        create.configuration.tools = try .of(&.{"start_agent"});
        const parent = (try storage.configure(&create, .{})).accepted.session;
        const task = "inspect the build";
        try testing.submitTestMessage(&storage, &tmp, "input", "input", parent.slice(), task);
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try fixtures.settleCallsForTesting(&storage, &tmp, model, "call", &.{.{ .item_id = "item", .name = "start_agent", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
        const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        var spec = try fixtures.testingAgentSpec(&.{}, "ask");
        var commits: fixtures.TestingCommits = .{};
        const bound: @import("../domain/skills.zig").MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "review", .bytes = task }}, .agents_md = &.{.{ .directory = "/work", .text = task }} } };
        try std.testing.expectEqual(.started, try storage.startAgentWithInitialSkills(action.binding, parent.slice(), task, attached, &spec, commits.callback(), null, &bound, .{}));
        const prior = commits.calls[0].session.slice();
        const text = try testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{prior});
        const seq = try testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{parent.slice()});
        const settings = (try store.readSessionForTesting(&storage, prior)).?;
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        digest.update("rui/core/start_agent/v1");
        digest.update(&@import("../../content_string.zig").digest(task));
        const request: creation.Request = .{
            .key = .{ .sender = .{ .ref = parent.slice()[0..6].*, .seq = seq }, .target = .{ .ref = "v948er".*, .seq = seq + 2 }, .outbox_id = 1 },
            .creator = parent.slice()[0..6].*,
            .source = if (attached) .attached_agent else .standalone_agent,
            .command_key = try .from("rui.core/start_agent/999"),
            .input_digest = digest.finalResult(),
            .workspace_digest = store.workspaceDigest(settings.workspace.slice()),
            .settings = settings,
            .task_content_id = text,
            .action = .{ .action_id = 999, .parent_operation_id = 23, .turn_id = 34, .choice = .{ .model = settings.model, .connection = settings.provider } },
            .captures = &.{ .{ .kind = .skill, .name_or_directory = "review", .content_id = text }, .{ .kind = .agents_md, .name_or_directory = "/work", .content_id = text } },
        };
        try receiveOnlyChild(&storage, &request);
        var actual = (try store.readSessionForTesting(&storage, "v948er")).?;
        actual.created_at = settings.created_at;
        try expectSettings(&settings, &actual);
        try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM admission m JOIN command c ON c.command_key=m.command_key JOIN admission a ON a.session_ref=?1 JOIN command p ON p.command_key=a.command_key " ++
            "WHERE m.session_ref='v948er' AND m.command_key=?2 AND m.content_id=a.content_id AND m.admission_position=a.admission_position AND m.source_kind=a.source_kind AND m.sender_session_ref=a.sender_session_ref AND c.kind=p.kind AND c.created=p.created AND c.revision=p.revision AND c.primary_content_id=p.primary_content_id AND c.input_digest=p.input_digest", .{ prior, request.command_key.slice() }));
        try std.testing.expectEqual(2, try testing.queryU64(&storage, "SELECT count(*) FROM context_capture k JOIN context_capture p ON p.session_ref=?1 AND k.sequence=p.sequence AND k.kind=p.kind AND k.content_id=p.content_id WHERE k.session_ref='v948er' AND ((k.position=p.position AND k.name=p.name) OR (k.directory=p.directory AND k.directory_digest=p.directory_digest))", .{prior}));
    }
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
