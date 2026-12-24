const std = @import("std");
const search = @import("session_search.zig");
const reply = @import("session_search_reply.zig");
const storage = @import("store.zig");
const delivery = @import("tool_delivery.zig");

const limit_range = std.fmt.comptimePrint("1 to {d}", .{search.max_hits});
pub const max_argument_bytes = 4096;

fn requestFromJson(arena: std.mem.Allocator, bytes: []const u8) !search.Request {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    if (root != .object) return error.InvalidArguments;
    var fields: search.Arguments = .{};
    var entries = root.object.iterator();
    while (entries.next()) |entry| {
        const key = std.meta.stringToEnum(search.Arguments.Key, entry.key_ptr.*) orelse return error.InvalidArguments;
        const value = entry.value_ptr.*;
        fields.seen.insert(key);
        switch (key) {
            .query => if (value == .string) try fields.start.query.set(value.string) else return error.InvalidQuery,
            .cursor => if (value == .string) try fields.cursor.set(value.string) else return error.InvalidCursor,
            .limit => if (value == .integer) fields.setLimit(value.integer) else return error.InvalidLimit,
            .archive => fields.start.archive = if (value == .string) std.meta.stringToEnum(search.Archive, value.string) orelse return error.InvalidArchive else return error.InvalidArchive,
            .kinds => {
                if (value != .array) return error.InvalidKinds;
                fields.start.kinds = .empty;
                for (value.array.items) |item| {
                    if (item != .string) return error.InvalidKinds;
                    const kind = std.meta.stringToEnum(search.Kind, item.string) orelse return error.InvalidKinds;
                    if (fields.start.kinds.contains(kind)) return error.InvalidKinds;
                    fields.start.kinds.insert(kind);
                }
            },
        }
    }
    return fields.request();
}

pub fn parse(arena: std.mem.Allocator, raw: ?[]const u8) !union(enum) { request: search.Request, rejected: []const u8 } {
    const bytes = raw orelse return .{ .rejected = "Search arguments exceed 4096 bytes." };
    const request = requestFromJson(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCursor => .{ .rejected = "Give a nonempty cursor alone to continue a search." },
        error.InvalidLimit => .{ .rejected = "Use an integer limit from " ++ limit_range ++ "." },
        error.InvalidArchive => .{ .rejected = "Use all, active or archived for archive." },
        error.InvalidKinds => .{ .rejected = "Use a nonempty set of user, assistant, call or label kinds." },
        error.InvalidQuery => .{ .rejected = "Give a query with optional kinds, archive and a limit from " ++ limit_range ++ "." },
        error.InvalidUtf8, error.ValueTooLong => .{ .rejected = "The query or cursor exceeds its UTF-8 text bound." },
        error.InvalidArguments => .{ .rejected = "Give one JSON object containing query and optional filters, or cursor alone." },
    };
    return .{ .request = request };
}

fn render(arena: std.mem.Allocator, page: *const search.Page) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try reply.writePage(&text.writer, page);
    return text.written();
}

pub const Answer = struct { succeeded: bool, text: []const u8 };

pub fn answer(arena: std.mem.Allocator, page: *const search.Page, searched: anytype) !Answer {
    searched catch |err| return switch (err) {
        error.InvalidQuery => .{ .succeeded = false, .text = "Give one to eight search words within 256 bytes." },
        error.InvalidCursor => .{ .succeeded = false, .text = "The cursor is invalid for this search." },
        else => err,
    };
    return .{ .succeeded = true, .text = try render(arena, page) };
}

pub fn run(store: *storage.Store, arena: std.mem.Allocator, input: *const storage.CoreActionInput, faults: storage.Faults) !void {
    const raw = if (input.arguments.reference.length > max_argument_bytes) null else blk: {
        const bytes = try arena.alloc(u8, @intCast(input.arguments.reference.length));
        try store.readCoreArguments(input, bytes);
        break :blk bytes;
    };
    const request = switch (try parse(arena, raw)) {
        .request => |request| request,
        .rejected => |message| return fail(store, input, message, faults),
    };
    const page = try arena.create(search.Page);
    const found = try answer(arena, page, store.searchSessions(&request, page));
    if (!found.succeeded) return fail(store, input, found.text, faults);
    _ = try delivery.deliver(store, .{ .core = input.binding }, .succeeded, .{ .text = found.text }, faults);
}

fn fail(store: *storage.Store, input: *const storage.CoreActionInput, message: []const u8, faults: storage.Faults) !void {
    _ = try delivery.deliver(store, .{ .core = input.binding }, .failed, .{ .text = message }, faults);
}

test "search_sessions accepts a start or continuation and refuses malformed tool arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.InvalidQuery, requestFromJson(a, "{\"query\":\"q\",\"limit\":256}"));
    try std.testing.expectError(error.InvalidCursor, requestFromJson(a, "{\"limit\":256,\"cursor\":\"a\"}"));
    const start = (try requestFromJson(a, "{\"query\":\"parser\",\"kinds\":[\"call\",\"user\"],\"archive\":\"archived\",\"limit\":3}")).start;
    try std.testing.expect(start.kinds.eql(.initMany(&.{ .user, .call })));
    try std.testing.expectEqual(search.Archive.archived, start.archive);
    try std.testing.expectEqual(@as(u8, 3), start.limit);
    const continuation = try requestFromJson(a, "{\"cursor\":\"token\"}");
    try std.testing.expectEqualStrings("token", continuation.continue_from.slice());
    for ([_][]const u8{ "[]", "{}", "{\"store\":\"another\",\"query\":\"word\"}", "{\"query\":null}", "{\"query\":\"a\",\"query\":\"b\"}", "{\"query\":\"q\",\"kinds\":[]}", "{\"query\":\"q\",\"kinds\":[\"call\",\"call\"]}", "{\"query\":\"q\",\"archive\":\"other\"}", "{\"cursor\":\"a\",\"query\":\"q\"}", "{\"cursor\":\"a\",\"limit\":1}", "{\"cursor\":\"\"}", "{\"query\":\"q\",\"limit\":17}", "{\"query\":\"q\",\"limit\":\"1\"}" }) |bad| {
        if (requestFromJson(a, bad)) |_| return error.TestExpectedError else |_| {}
    }
}

test "search_sessions delivers the Store capability as a successful Action" {
    try storage.testing.forEachEngine(struct {
        fn verify(engine: *storage.testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(engine, &database, &tmp, std.testing.io);
            defer database.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var workspace: [@import("protocol.zig").max_workspace_bytes]u8 = undefined;
            var cmd = try storage.testing.completeConfiguration("search-capability", "", try storage.testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            cmd.configuration.tools = try .of(&.{"search_sessions"});
            const caller = (try database.configure(&cmd, .{})).accepted.session;
            try storage.testing.submitTestMessage(&database, &tmp, "find", "find", caller.slice(), "Look in past sessions");
            const model = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleCallsForTesting(&database, &tmp, model, "search-call", &.{.{
                .item_id = "search",
                .name = "search_sessions",
                .encoded_call_id = "call",
                .decoded_call_id = "call",
                .encoded_arguments = "{\\\"query\\\":\\\"nonexistent\\\"}",
                .decoded_arguments = "{\"query\":\"nonexistent\"}",
            }});
            while (try database.catchUpCorpus()) {}
            const action = (try database.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })).?.action;
            try std.testing.expect(action.tool == .search_sessions);
            try run(&database, arena.allocator(), &action, .{});
            const result = try arena.allocator().create(@import("action_read.zig").Read);
            try database.readAction(&.{ .session = caller, .action_id = action.binding.action_id }, result);
            try std.testing.expect(result.status == .resolved);
            const final = result.status.resolved;
            try std.testing.expectEqualStrings("succeeded", final.resolution.code.slice());
            const page = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), final.window.text.slice(), .{})).object;
            try std.testing.expectEqualStrings(if (engine.engine == .mysql) "unsupported" else "ready", page.get("status").?.string);
            try std.testing.expect(page.get("hits").?.array.items.len == 0 and page.get("next").? == .null);
        }
    }.verify);
}
