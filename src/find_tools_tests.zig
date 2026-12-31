const std = @import("std");
const protocol = @import("protocol.zig");
const core = @import("core_tools.zig");
const loader = @import("find_tools.zig");
const tools = @import("tools.zig");
const store = @import("store.zig");
const Store = store.Store;
const testing = store.testing;

fn settleSearch(storage: *Store, arena: std.mem.Allocator, input: *const store.CoreActionInput, faults: store.Faults) !void {
    const found = try loader.read(storage, arena, input);
    try std.testing.expect(!found.reloads());
    try loader.settle(storage, input, &found, null, arena, faults);
}

fn call(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, arguments: []const u8, id: []const u8, arena: std.mem.Allocator) !store.CoreActionInput {
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const encoded = try std.json.Stringify.valueAlloc(arena, arguments, .{});
    const calls = [_]store.TestingCall{.{ .item_id = id, .name = "find_tools", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }};
    try store.settleCallsForTesting(storage, tmp, model, id, &calls);
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(input.tool == .find_tools);
    try std.testing.expectEqualStrings(session, input.session.slice());
    try std.testing.expect(try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 30000, .{}) == null);
    return input;
}

fn configure(storage: *Store, key: []const u8, names: []const []const u8, initial_loaded: []const []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var command = try testing.completeConfiguration(key, "", "model-a");
    command.configuration.tools = try .of(names);
    command.configuration.loaded_tools = try .of(initial_loaded);
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

fn count(storage: *Store, session: []const u8, comptime table: []const u8) !u64 {
    return testing.queryU64(storage, (if (comptime std.mem.eql(u8, table, "session_change")) testing.session_changes else "") ++ "SELECT count(*) FROM " ++ table ++ " WHERE session_ref=?1", .{session});
}

fn loaded(storage: *Store, session: []const u8, name: []const u8) !bool {
    return 1 == try testing.queryU64(storage, testing.head_settings ++ "SELECT count(*) FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=" ++ testing.offeredSetSql("s") ++ " " ++
        "JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name=?2", .{ session, name });
}

fn result(storage: *Store, session: protocol.Bounded(protocol.max_session_bytes), arena: std.mem.Allocator) ![]const u8 {
    const page = try arena.create(protocol.ActivityFacts);
    var request: protocol.ActivityPage = .{ .session = session, .direction = .backward, .limit = 16, .kinds = .initOne(.tool_result) };
    try storage.activityPage(&request, page);
    const reference = for (page.items[0..page.count]) |*item| {
        if (item.ordinal == 1) break item.value.tool_result.content.value.text;
    } else return error.MissingFindToolsResult;
    var reader: store.ContentReader = undefined;
    reader.open(try storage.openContent(storage.bind(), .{ .length = reference.length, .digest = reference.digest }));
    defer reader.close();
    const bytes = try arena.alloc(u8, @intCast(reference.length));
    try std.testing.expectEqual(bytes.len, try reader.read(0, bytes));
    return bytes;
}

pub fn checkNewlyLoadedTool(comptime runCoreAction: fn (*Store, []const u8) anyerror!store.CoreActionInput) !void {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const session = try configure(&storage, "find-matches", &.{ "find_tools", "message_agent", "read_transcript", "shell" }, &.{"find_tools"});
            const donor = try configure(&storage, "find-donor", &.{ "find_tools", "message_agent", "read_transcript", "shell" }, &.{ "find_tools", "read_transcript", "shell" });
            try testing.submitTestMessage(&storage, &tmp, "find-message", "find-message", session.slice(), "find tools");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const args = "{\"words\":\"  SHELL  PUBLIC \"}";
            const encoded = try std.json.Stringify.valueAlloc(alloc, args, .{});
            const calls = [_]store.TestingCall{
                .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = args },
                .{ .item_id = "hidden", .name = "shell", .encoded_call_id = "hidden", .decoded_call_id = "hidden", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"cmd\\\":\\\"true\\\",\\\"description\\\":\\\"Run\\\"}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"cmd\":\"true\",\"description\":\"Run\"}" },
            };
            try store.settleCallsForTesting(&storage, &tmp, model, "find-first", &calls);
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND rejection_code='unknown_tool'", .{model.operation_id}));
            const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(input.tool == .find_tools);
            const revisions = try count(&storage, session.slice(), "session_revision");
            const changes = try count(&storage, session.slice(), "session_change");
            try settleSearch(&storage, alloc, &input, .{});
            try std.testing.expect(try loaded(&storage, session.slice(), "shell"));
            try std.testing.expect(try loaded(&storage, session.slice(), "read_transcript"));
            try std.testing.expect(!try loaded(&storage, session.slice(), "message_agent"));
            try std.testing.expectEqual(revisions + 1, try count(&storage, session.slice(), "session_revision"));
            try std.testing.expectEqual(changes + 1, try count(&storage, session.slice(), "session_change"));
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, testing.session_changes ++ "SELECT count(*) FROM session_change WHERE session_ref=?1 AND revision=2 AND field='loaded_tools'", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, testing.head_settings ++ "SELECT count(DISTINCT loaded_tool_set_id) FROM head_settings session WHERE session_ref=?1 OR session_ref=?2", .{ session.slice(), donor.slice() }));
            const names = try result(&storage, session, alloc);
            try std.testing.expect(std.mem.indexOf(u8, names, "shell") != null and std.mem.indexOf(u8, names, "read_transcript") != null);
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleSearch(&storage, alloc, &input, .{});
            try std.testing.expectEqual(revisions + 1, try count(&storage, session.slice(), "session_revision"));
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{try std.fmt.allocPrint(alloc, "rui.core/find_tools/{d}", .{input.binding.action_id})}));
            var view: store.testing.TestingPage = undefined;
            view.open(&storage, next);
            var settings: store.HistoricalSettings = undefined;
            try view.settings(&settings);
            try std.testing.expectEqual(@as(u64, 3), settings.tool_count);
            view.close();
            const lanes: u8 = @intCast(storage.lanes().len);
            const peer_home = (storage.bindToRef(session.slice()).index + 1) % lanes;
            const peer = try testing.configureTestSessionHomedOn(&storage, peer_home, lanes, "find-peer");
            try testing.submitTestMessage(&storage, &tmp, "peer-input", "peer-input", peer.slice(), "a peer message");
            const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .id = peer.slice() }, .{});
            const quoted = try std.json.Stringify.valueAlloc(alloc, arguments, .{});
            const found = [_]store.TestingCall{.{ .item_id = "found", .name = "read_transcript", .encoded_call_id = "found", .decoded_call_id = "found", .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = arguments }};
            try store.settleCallsForTesting(&storage, &tmp, next, "find-found", &found);
            const read = try runCoreAction(&storage, session.slice());
            try std.testing.expect(read.tool == .read_transcript);
            try std.testing.expectEqual(next.operation_id, read.binding.parent_operation_id);
            const saved = try alloc.create(@import("action_read.zig").Read);
            try storage.readAction(&.{ .session = session, .action_id = read.binding.action_id }, saved);
            try std.testing.expect(saved.status == .resolved);
            try std.testing.expectEqualStrings("succeeded", saved.status.resolved.resolution.code.slice());
            try std.testing.expect(std.mem.indexOf(u8, saved.status.resolved.window.text.slice(), "a peer message") != null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "find_tools no match and bad words resolve without revisions then equality uses NULL" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const session = try configure(&storage, "find-empty", &.{ "find_tools", "shell" }, &.{"find_tools"});
            try testing.submitTestMessage(&storage, &tmp, "find-empty-input", "find-empty-input", session.slice(), "find tools");
            const cases = [_][]const u8{ "{\"words\":\"no-match-at-all\"}", "{}", "[]", "{", "{\"words\":null}", "{\"words\":\"  \"}", "{\"words\":\"1 2 3 4 5 6 7 8 9\"}", "{\"words\":\"shell\",\"extra\":1}", "{\"words\":\"" ++ @as([65]u8, @splat('x')) ++ "\"}" };
            for (cases, 0..) |args, index| {
                const id = try std.fmt.allocPrint(alloc, "find-empty-{d}", .{index});
                const input = try call(&storage, &tmp, session.slice(), args, id, alloc);
                try settleSearch(&storage, alloc, &input, .{});
                try std.testing.expectEqual(@as(u64, 1), try count(&storage, session.slice(), "session_revision"));
                try std.testing.expectEqual(@as(u64, 0), try count(&storage, session.slice(), "session_change"));
                const code = if (index == 0) "succeeded" else "failed";
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ input.binding.action_id, code }));
                if (index != 0) try std.testing.expect(std.mem.indexOf(u8, try result(&storage, session, alloc), "words") != null);
                const key = try std.fmt.allocPrint(alloc, "rui.core/find_tools/{d}", .{input.binding.action_id});
                try std.testing.expectEqual(@as(u64, @intFromBool(index != 0)), try testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND accepted=0 AND code='invalid_arguments'", .{key}));
            }
            const huge = try alloc.alloc(u8, 64 * 1024);
            @memset(huge, 'x');
            @memcpy(huge[0..10], "{\"words\":\"");
            @memcpy(huge[huge.len - 2 ..], "\"}");
            const huge_input = try call(&storage, &tmp, session.slice(), huge, "find-huge", alloc);
            var small_buffer: [16 * 1024]u8 = undefined;
            var small: std.heap.FixedBufferAllocator = .init(&small_buffer);
            try settleSearch(&storage, small.allocator(), &huge_input, .{});
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{huge_input.binding.action_id}));
            try std.testing.expect(std.mem.indexOf(u8, try result(&storage, session, alloc), "words") != null);
            const input = try call(&storage, &tmp, session.slice(), "{\"words\":\"shell\"}", "find-equality", alloc);
            try settleSearch(&storage, alloc, &input, .{});
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL AND revision=2", .{session.slice()}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "find_tools lists a match's whole first line, however many windows it takes" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const line_bytes = 5000;
            const description = try alloc.alloc(u8, line_bytes + 16);
            for (description[0..line_bytes], 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
            @memcpy(description[line_bytes..], "\nSecond line....");
            var records: [tools.built_in_tool_set.records.len + 1]tools.Record = undefined;
            @memcpy(records[0..tools.built_in_tool_set.records.len], tools.built_in_tool_set.records);
            records[tools.built_in_tool_set.records.len] = .{ .name = "probe", .owner = .mcp, .server = "test", .description = description, .input_schema = "{}" };
            std.mem.sort(tools.Record, &records, {}, struct {
                fn less(_: void, a: tools.Record, b: tools.Record) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
            const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
            try store.opening.saveHostToolSet(&storage, &host_tool_set);
            const session = try configure(&storage, "find-long-line", &.{ "find_tools", "probe" }, &.{"find_tools"});
            try testing.submitTestMessage(&storage, &tmp, "find-long-line-input", "find-long-line-input", session.slice(), "find tools");
            const input = try call(&storage, &tmp, session.slice(), "{\"words\":\"probe\"}", "long-line-call", alloc);
            try settleSearch(&storage, alloc, &input, .{});
            try std.testing.expect(try loaded(&storage, session.slice(), "probe"));
            const expected = try std.fmt.allocPrint(alloc, "- probe: {s}\n", .{description[0..line_bytes]});
            const bytes = try result(&storage, session, alloc);
            try std.testing.expect(std.mem.endsWith(u8, bytes, expected));
            try std.testing.expect(std.mem.indexOf(u8, bytes, "Second line") == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "find_tools caps eight sorted matches skips loaded and out of set and rolls back a crash" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            var open = true;
            defer if (open) storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const records = try alloc.alloc(tools.Record, tools.built_in_tool_set.records.len + 12);
            @memcpy(records[0..tools.built_in_tool_set.records.len], tools.built_in_tool_set.records);
            var names: [12][]const u8 = undefined;
            names[0] = "find_tools";
            for (records[tools.built_in_tool_set.records.len..], 0..) |*record, index| {
                const name = try std.fmt.allocPrint(alloc, "match_{d:0>2}", .{index});
                record.* = .{ .name = name, .owner = .mcp, .server = "test", .description = "MATCH first line\nNot part of the preview.", .input_schema = "{}" };
                if (index < 11) names[index + 1] = name;
            }
            std.mem.sort(tools.Record, records, {}, struct {
                fn less(_: void, a: tools.Record, b: tools.Record) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            const digests = try alloc.alloc([32]u8, records.len);
            for (records, digests) |*record, *digest| digest.* = tools.recordDigest(record);
            const host_tool_set: tools.HostToolSet = .{ .records = records, .digests = digests };
            try store.opening.saveHostToolSet(&storage, &host_tool_set);
            const session = try configure(&storage, "find-cap", &names, &.{ "find_tools", "match_00" });
            try testing.submitTestMessage(&storage, &tmp, "find-cap-input", "find-cap-input", session.slice(), "find tools");
            const input = try call(&storage, &tmp, session.slice(), "{\"words\":\"match\"}", "find-cap-call", alloc);
            try std.testing.expectError(error.InjectedCommitFailure, settleSearch(&storage, alloc, &input, .{ .before_commit = true }));
            try storage.close();
            open = false;
            try testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            open = true;
            try std.testing.expectEqual(@as(u64, 1), try count(&storage, session.slice(), "session_revision"));
            try std.testing.expectEqual(@as(u64, 0), try count(&storage, session.slice(), "session_change"));
            try std.testing.expect(!try loaded(&storage, session.slice(), "match_01"));
            const retry = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expectEqual(input.binding.action_id, retry.binding.action_id);
            try settleSearch(&storage, alloc, &retry, .{});
            for (1..9) |index| try std.testing.expect(try loaded(&storage, session.slice(), names[index + 1]));
            try std.testing.expect(!try loaded(&storage, session.slice(), "match_09"));
            try std.testing.expect(!try loaded(&storage, session.slice(), "match_11"));
            try std.testing.expectEqual(@as(u64, 2), try count(&storage, session.slice(), "session_revision"));
            try std.testing.expectEqual(@as(u64, 1), try count(&storage, session.slice(), "session_change"));
            try settleSearch(&storage, alloc, &retry, .{});
            try std.testing.expectEqual(@as(u64, 2), try count(&storage, session.slice(), "session_revision"));
            const bytes = try result(&storage, session, alloc);
            try std.testing.expect(std.mem.indexOf(u8, bytes, "Not part of the preview") == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "find_tools reload report names one server singularly and several as a comma list" {
    var buffer: [512]u8 = undefined;
    var one = std.Io.Writer.fixed(&buffer);
    try loader.writeReload(&one, &.{.{ .server = try .from("docs"), .generation = 2 }});
    try std.testing.expectEqualStrings("Asked 1 MCP server to list its tools again: docs. New tools can be searched for with find_tools after a server answers.", one.buffered());

    var several = std.Io.Writer.fixed(&buffer);
    try loader.writeReload(&several, &.{ .{ .server = try .from("docs"), .generation = 2 }, .{ .server = try .from("search"), .generation = 5 } });
    try std.testing.expectEqualStrings("Asked 2 MCP servers to list their tools again: docs, search. New tools can be searched for with find_tools after a server answers.", several.buffered());

    var none = std.Io.Writer.fixed(&buffer);
    try loader.writeReload(&none, &.{});
    try std.testing.expectEqualStrings("No MCP servers are configured, so nothing was reloaded.", none.buffered());
}

test "find_tools searches saved descriptions across MySQL chunk boundaries with literal words" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const chunk_bytes = @import("store.zig").testing_content_chunk_bytes;
            const description = try alloc.alloc(u8, 3 * chunk_bytes + 128);
            @memset(description, 'x');
            @memcpy(description[0..8], "Preview\n");
            @memcpy(description[chunk_bytes - 4 ..][0..8], "BoUnDaRy");
            @memcpy(description[3 * chunk_bytes + 5 ..][0..7], "Late%_Z");
            const read_bytes = store.ContentReader.content_window_bytes;
            @memset(description[read_bytes - 32 ..][0..64], 'Q');
            @memcpy(description[2 * chunk_bytes - 3 ..][0..7], "LiT%_Er");
            description[chunk_bytes + 10] = 0;
            @memcpy(description[chunk_bytes + 11 ..][0..5], "CAFÉ");
            var records: [tools.built_in_tool_set.records.len + 1]tools.Record = undefined;
            @memcpy(records[0..tools.built_in_tool_set.records.len], tools.built_in_tool_set.records);
            records[tools.built_in_tool_set.records.len] = .{ .name = "probe", .owner = .mcp, .server = "test", .description = description, .input_schema = "{}" };
            std.mem.sort(tools.Record, &records, {}, struct {
                fn less(_: void, a: tools.Record, b: tools.Record) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.less);
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tools.recordDigest(record);
            const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
            try store.opening.saveHostToolSet(&storage, &host_tool_set);
            const cases = [_]struct { words: []const u8, match: bool }{
                .{ .words = "boundary", .match = true },
                .{ .words = &@as([64]u8, @splat('x')), .match = true },
                .{ .words = "late%_z", .match = true },
                .{ .words = "lit%_er", .match = true },
                .{ .words = &@as([64]u8, @splat('q')), .match = true },
                .{ .words = "bePreview", .match = false },
                .{ .words = "cafÉ", .match = true },
                .{ .words = "café", .match = false },
                .{ .words = "%_no", .match = false },
                .{ .words = "absent1 absent2 absent3 absent4 absent5 absent6 absent7 BOUNDARY", .match = true },
            };
            for (cases, 0..) |item, index| {
                errdefer std.debug.print("description search case {d}: {s}\n", .{ index, item.words });
                const key = try std.fmt.allocPrint(alloc, "find-chunk-{d}", .{index});
                const session = try configure(&storage, key, &.{ "find_tools", "probe" }, &.{"find_tools"});
                const input_key = try std.fmt.allocPrint(alloc, "{s}-input", .{key});
                try testing.submitTestMessage(&storage, &tmp, input_key, input_key, session.slice(), "find tools");
                const args = try std.fmt.allocPrint(alloc, "{{\"words\":\"{s}\"}}", .{item.words});
                const input = try call(&storage, &tmp, session.slice(), args, try std.fmt.allocPrint(alloc, "chunk-call-{d}", .{index}), alloc);
                try settleSearch(&storage, alloc, &input, .{});
                try std.testing.expectEqual(item.match, try loaded(&storage, session.slice(), "probe"));
                if (item.match) {
                    const bytes = try result(&storage, session, alloc);
                    try std.testing.expect(std.mem.indexOf(u8, bytes, "Preview") != null);
                    try std.testing.expect(std.mem.indexOf(u8, bytes, "xxx") == null);
                }
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try testing.settleItemsForTesting(&storage, &tmp, next, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}
