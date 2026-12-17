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

fn load(storage: *store.Store, arena: std.mem.Allocator, key: creation.Key) !creation.Request {
    const entry = try store.enter(storage, .none);
    defer entry.release();
    var reader: access.Access(.read, error{}) = .open(&entry);
    defer reader.deinit();
    return creation.load(&reader, arena, key);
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
    const captures = [_]creation.Capture{
        .{ .kind = .skill, .name_or_directory = "review", .content_id = text },
        .{ .kind = .skill, .name_or_directory = "build", .content_id = other },
        .{ .kind = .agents_md, .name_or_directory = "/", .content_id = other },
        .{ .kind = .agents_md, .name_or_directory = "/work", .content_id = text },
        .{ .kind = .agents_md, .name_or_directory = "/work/λ", .content_id = other },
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
    const install = actual.creation();
    try std.testing.expect(install.settings == &actual.settings);
    try std.testing.expectEqualDeep(expected.key.target, install.birth);
    try std.testing.expectEqualDeep(if (expected.source == .standalone_agent) null else expected.key.sender, install.parent);
    try std.testing.expectEqualDeep(expected.creator, install.creator);
    try std.testing.expectEqual(expected.settings.workspace_key, install.workspace_key);
    try std.testing.expectEqualDeep(actual.settings.app_lane, install.lane);
    try std.testing.expectEqualDeep(expected.offer, install.offer);
    try std.testing.expectEqualDeep(expected.catalog, install.catalog);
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
    inline for (comptime std.meta.fieldNames(@TypeOf(expected.settings))) |name| {
        const before = &@field(expected.settings, name);
        const after = &@field(install.settings, name);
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
