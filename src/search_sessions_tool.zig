const std = @import("std");
const search = @import("session_search.zig");
const reply = @import("session_search_reply.zig");
const storage = @import("store.zig");
const delivery = @import("tool_delivery.zig");

const max_argument_bytes = 4096;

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
            .limit => fields.start.limit = if (value == .integer) std.math.cast(u8, value.integer) orelse return error.InvalidLimit else return error.InvalidLimit,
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

pub fn run(store: *storage.Store, arena: std.mem.Allocator, input: *const storage.CoreActionInput, faults: storage.Faults) !void {
    if (input.arguments.length > max_argument_bytes) return fail(store, input, "Search arguments exceed 4096 bytes.", faults);
    const bytes = try arena.alloc(u8, @intCast(input.arguments.length));
    try store.readCoreArguments(input, bytes);
    const request = requestFromJson(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCursor => fail(store, input, "Give a nonempty cursor alone to continue a search.", faults),
        error.InvalidLimit => fail(store, input, "Use an integer limit from 1 to 16.", faults),
        error.InvalidArchive => fail(store, input, "Use all, active or archived for archive.", faults),
        error.InvalidKinds => fail(store, input, "Use a nonempty set of user, assistant or call kinds.", faults),
        error.InvalidQuery => fail(store, input, "Give a query with optional kinds, archive and a limit from 1 to 16.", faults),
        error.InvalidUtf8, error.ValueTooLong => fail(store, input, "The query or cursor exceeds its UTF-8 text bound.", faults),
        error.InvalidArguments => fail(store, input, "Give one JSON object containing query and optional filters, or cursor alone.", faults),
    };
    const page = try arena.create(search.Page);
    store.searchSessions(&request, page) catch |err| switch (err) {
        error.InvalidQuery => return fail(store, input, "Give one to eight search words within 256 bytes.", faults),
        error.InvalidCursor => return fail(store, input, "The cursor is invalid for this search.", faults),
        else => return err,
    };
    var text: std.Io.Writer.Allocating = .init(arena);
    try reply.writePage(&text.writer, page);
    _ = try delivery.deliver(store, .{ .core = input.binding }, .succeeded, .{ .text = text.written() }, faults);
}

fn fail(store: *storage.Store, input: *const storage.CoreActionInput, message: []const u8, faults: storage.Faults) !void {
    _ = try delivery.deliver(store, .{ .core = input.binding }, .failed, .{ .text = message }, faults);
}

test "search_sessions accepts a start or continuation and refuses malformed tool arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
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
