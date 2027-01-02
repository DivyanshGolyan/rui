const std = @import("std");
const session_list_reply = @import("session_list_reply.zig");
const change_ring = @import("change_ring.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const session_list = @import("session_list.zig");
const session_id = @import("session_id.zig");
const session_work = @import("session_work.zig");
const content_string = @import("content_string.zig");
const Bounded = @import("bounded.zig").Bounded;
const store = @import("store.zig");
const store_testing = store.testing;
const sqlite = store.testingSqlite;
const Store = store.Store;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const testingSessionList = store.testingSessionList;

const first_content = "content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)";

const reference_damages = [_][:0]const u8{
    "UPDATE session SET session_ref=substr(session_ref,1,5) WHERE session_ref=?1",
    "UPDATE session SET session_ref='' WHERE session_ref=?1",
};

const detail_damages = [_][:0]const u8{
    "UPDATE session SET label='" ++ @as([2 * protocol.max_label_bytes]u8, @splat('a')) ++ "' WHERE session_ref=?1",
    "UPDATE content SET byte_length=-1 WHERE " ++ first_content,
    "UPDATE content SET byte_length=1073737729 WHERE " ++ first_content,
    "UPDATE content SET digest=x'00' WHERE " ++ first_content,
    "UPDATE content SET private=1 WHERE " ++ first_content,
    "UPDATE admission SET sender_session_ref='bad-id' WHERE session_ref=?1",
};

const live_damages = [_][:0]const u8{
    "UPDATE session SET parent_ref='bad-id' WHERE session_ref=?1",
    "UPDATE session_revision SET model='' WHERE session_ref=?1",
    "UPDATE session SET created_at=0 WHERE session_ref=?1",
    "UPDATE session_state SET next_position=0 WHERE session_ref=?1",
    "UPDATE admission SET source_kind=NULL WHERE session_ref=?1",
};

const damage_every_schema_admits = "UPDATE content SET private=1 WHERE " ++ first_content;

const chats = 3;
const Ids = [chats]protocol.Bounded(protocol.max_session_bytes);

fn threeChats(storage: *Store, tmp: *std.testing.TmpDir) !Ids {
    var ids: Ids = undefined;
    var key: [32]u8 = undefined;
    var message: [32]u8 = undefined;
    for (&ids, 0..) |*id, index| {
        id.* = try configureTestSession(storage, try std.fmt.bufPrint(&key, "table-{d}", .{index}));
        try submitTestMessage(storage, tmp, try std.fmt.bufPrint(&key, "table-input-{d}", .{index}), try std.fmt.bufPrint(&message, "table-message-{d}", .{index}), id.slice(), key[0..13]);
        _ = (try storage.admitModelAttempt(.message, .{})).?;
    }
    return ids;
}

fn archiveChats(storage: *Store, ids: *const Ids) !void {
    var key: [32]u8 = undefined;
    for (ids, 0..) |*id, index| {
        var command: protocol.SessionArchiveCommand = .{ .archived = true };
        try command.key.set(try std.fmt.bufPrint(&key, "table-archive-{d}", .{index}));
        try command.session.set(id.slice());
        try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
    }
}

fn expectArchived(storage: *Store, tmp: *std.testing.TmpDir, expected: []const protocol.Bounded(protocol.max_session_bytes), bare: ?[]const u8) !void {
    for ([_]session_list.ArchivedCursor{ .head, .tail }) |start| {
        var window: session_list.ArchivedWindow = .{ .cursor = start, .rows = 1 };
        var shown: usize = 0;
        while (true) {
            var used = std.atomic.Value(u64).init(0);
            const bytes = try testingSessionList(storage, tmp, .{ .archive = .archived, .window = window }, &used, 1);
            defer std.testing.allocator.free(bytes);
            const file = try tmp.dir.createFile(std.testing.io, "archived-page", .{ .read = true });
            defer file.close(std.testing.io);
            try file.writePositionalAll(std.testing.io, bytes, 0);
            const page = try protocol_reply.ArchivedWindowPage.read(std.testing.io, file, bytes.len, window);
            for (page.rows[0..page.count]) |*row| {
                const index = if (start == .head) expected.len - 1 - shown else shown;
                try std.testing.expectEqualStrings(expected[index].slice(), row.reference.slice());
                const unreadable = if (bare) |reference| std.mem.eql(u8, reference, row.reference.slice()) else false;
                try std.testing.expectEqual(unreadable, row.unreadable);
                shown += 1;
            }
            if (start == .head) {
                if (!page.more_below) break;
                window.cursor = .{ .below = page.last.? };
            } else {
                if (!page.more_above) break;
                window.cursor = .{ .above = page.first.? };
            }
        }
        try std.testing.expectEqual(expected.len, shown);
    }
}

fn expectListed(page: *const protocol_reply.SessionListPage, ids: *const Ids) !void {
    try std.testing.expectEqual(2, page.count);
    try std.testing.expectEqualStrings(ids[2].slice(), page.rows[0].reference.slice());
    try std.testing.expectEqualStrings(ids[0].slice(), page.rows[1].reference.slice());
}

const View = enum { live, archived_left_out, archived_bare };

fn expectDamaged(case: *store_testing.Case, comptime sql: [:0]const u8, view: View) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
    const ids = try threeChats(&storage, &tmp);
    if (view != .live) try archiveChats(&storage, &ids);
    try damage(&storage, sql, .{ids[1].slice()});
    if (view == .archived_left_out) {
        try expectArchived(&storage, &tmp, &.{ ids[0], ids[2] }, null);
    } else if (view == .archived_bare) {
        try expectArchived(&storage, &tmp, &ids, ids[1].slice());
    } else {
        var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
        for ([_]?[]const u8{ null, path }) |scope| {
            const full = try readScopedPage(&storage, &tmp, scope, .{});
            try expectListed(&full, &ids);
            const named = comptime std.mem.indexOf(u8, sql, "SET session_ref") == null and std.mem.indexOf(u8, sql, "SET created_seq") == null;
            try std.testing.expectEqual(@as(usize, @intFromBool(named)), full.omitted().len);
            if (named) try std.testing.expectEqualStrings(ids[1].slice(), full.omitted()[0].slice());
        }
        var changed = try readScopedPage(&storage, &tmp, null, .{ .since = since });
        if (changed.delta == .changed) changed = try readScopedPage(&storage, &tmp, null, changed.next.?);
        try std.testing.expectEqual(protocol.ListDelta.full, changed.delta);
        try expectListed(&changed, &ids);
    }
    try std.testing.expect(!storage.isFenced());
}

test "a damaged chat is left out of a list page and shown bare in the Archived window" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            switch (case.engine) {
                .sqlite => {
                    inline for (reference_damages) |sql| try check(case, sql, .archived_left_out);
                    inline for (detail_damages) |sql| try check(case, sql, .archived_bare);
                    inline for (live_damages) |sql| try check(case, sql, null);
                },
                .mysql => try check(case, damage_every_schema_admits, .archived_bare),
            }
        }

        fn check(case: *store_testing.Case, comptime sql: [:0]const u8, archived: ?View) !void {
            errdefer std.debug.print("damage: {s}\n", .{sql});
            try expectDamaged(case, sql, .live);
            if (archived) |view| try expectDamaged(case, sql, view);
        }
    }.run);
}

test "an archived chat that never had a Message is not called unreadable when its label is damaged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const empty = try configureTestSession(&storage, "table-empty");
    var command: protocol.SessionArchiveCommand = .{ .archived = true };
    try command.key.set("table-empty-archive");
    try command.session.set(empty.slice());
    try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
    try damage(&storage, detail_damages[0], .{empty.slice()});
    try expectArchived(&storage, &tmp, &.{empty}, null);
}

test "an archived list leaves out a chat whose stop command is not its own, and keeps the owner" {
    inline for (.{ .{ 1, 0 }, .{ 0, 1 } }) |pair| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const ids = try threeChats(&storage, &tmp);
        try archiveChats(&storage, &ids);
        const owned = try store_testing.queryU64(&storage, "SELECT archive_seq FROM session WHERE session_ref=?1", .{ids[pair[1]].slice()});
        try damage(&storage, "UPDATE session SET archive_seq=?2 WHERE session_ref=?1", .{ ids[pair[0]].slice(), owned });
        try expectArchived(&storage, &tmp, &.{ ids[pair[1]], ids[2] }, null);
    }
}

test "an Archived window steps past chats whose reference and stop command are both unusable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 } }) |lost| {
        var storage: Store = undefined;
        var root = std.testing.tmpDir(.{});
        defer root.cleanup();
        try store_testing.testingSqliteStore(&storage, &root, std.testing.io);
        defer storage.close() catch unreachable;
        const ids = try threeChats(&storage, &root);
        try archiveChats(&storage, &ids);
        for (lost, [_][]const u8{ "short", "k7m2qi" }) |index, unusable| {
            try damage(&storage, "UPDATE command SET session_ref=?2 WHERE session_ref=?1 AND stopped_at>0", .{ ids[index].slice(), unusable });
            try damage(&storage, "UPDATE session SET session_ref=?2 WHERE session_ref=?1", .{ ids[index].slice(), unusable });
        }
        try expectArchived(&storage, &tmp, &.{ids[if (lost[0] == 0) 2 else 0]}, null);
    }
}

test "an Archived window of damaged chats takes the Store rounds of a healthy one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const ids = try threeChats(&storage, &tmp);
    try archiveChats(&storage, &ids);
    const healthy = try windowPasses(&storage, &tmp);
    for (ids[1..]) |*id| try damage(&storage, "UPDATE content SET private=1 WHERE " ++ first_content, .{id.slice()});
    try std.testing.expectEqual(healthy, try windowPasses(&storage, &tmp));
}

fn windowPasses(storage: *Store, tmp: *std.testing.TmpDir) !u64 {
    const before = storage.testingAccessPasses().*;
    var used = std.atomic.Value(u64).init(0);
    std.testing.allocator.free(try testingSessionList(storage, tmp, .{ .archive = .archived, .window = .{ .cursor = .head, .rows = 1 } }, &used, 1));
    return storage.testingAccessPasses().* - before;
}

test "a scoped list refresh delivers the other chats when one chat's workspace moved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
    const ids = try threeChats(&storage, &tmp);
    const before = try readScopedPage(&storage, &tmp, path, .{});
    var key: [32]u8 = undefined;
    var message: [32]u8 = undefined;
    for (ids[1..], 0..) |*id, index| try submitTestMessage(&storage, &tmp, try std.fmt.bufPrint(&key, "moved-input-{d}", .{index}), try std.fmt.bufPrint(&message, "moved-message-{d}", .{index}), id.slice(), "q");
    try damage(&storage, "UPDATE session_origin SET workspace='/elsewhere' WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{ids[1].slice()});
    const after = try readScopedPage(&storage, &tmp, path, .{ .since = before.since });
    try expectListed(&after, &ids);
}

test "a scoped list refresh answers in full when the folder's only chat moved out of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
    const id = try configureTestSession(&storage, "only-chat");
    const before = try readScopedPage(&storage, &tmp, path, .{});
    try std.testing.expectEqual(1, before.count);
    try submitTestMessage(&storage, &tmp, "only-input", "only-message", id.slice(), "q");
    try damage(&storage, "UPDATE session_origin SET workspace='/elsewhere' WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{id.slice()});
    const after = try readScopedPage(&storage, &tmp, path, .{ .since = before.since });
    try std.testing.expectEqual(protocol.ListDelta.full, after.delta);
    try std.testing.expectEqual(0, after.count);
}

test "a session list pages past chats with unusable references, full pages staying short or empty" {
    const width = protocol.session_list_page_size;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var healthy: [width]protocol.Bounded(protocol.max_session_bytes) = undefined;
    var total: usize = 0;
    var key: [32]u8 = undefined;
    for (0..3 * width) |index| {
        const session = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "reference-{d}", .{index}));
        if (index < 2 * width) {
            try damage(&storage, "UPDATE session SET session_ref=substr(session_ref,1,5) WHERE session_ref=?1", .{session.slice()});
            continue;
        }
        healthy[total] = session;
        total += 1;
    }
    var cursor: protocol_reply.SessionListCursor = .{};
    var shown: usize = 0;
    var pages: usize = 0;
    while (true) {
        const page = try readScopedPage(&storage, &tmp, null, cursor);
        pages += 1;
        for (page.rows[0..page.count]) |*row| {
            try std.testing.expectEqualStrings(healthy[total - 1 - shown].slice(), row.reference.slice());
            shown += 1;
        }
        cursor = page.next orelse break;
    }
    try std.testing.expectEqual(3, pages);
    try std.testing.expectEqual(total, shown);
}

test "a list refresh in one workspace answers in full when the workspace key is another workspace's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    var other_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const elsewhere = other_buffer[0..try other.dir.realPathFile(std.testing.io, ".", &other_buffer)];
    const here = try configureTestSession(&storage, "key-here");
    var command = try store_testing.completeConfiguration("key-there", "", elsewhere, "model-a");
    const there = (try storage.configure(&command, .{})).accepted.session;
    const before = try readScopedPage(&storage, &tmp, path, .{});
    const wrong_key = try store_testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{there.slice()});
    try damage(&storage, "UPDATE session_origin SET workspace_key=?2 WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{ here.slice(), wrong_key });
    const after = try readScopedPage(&storage, &tmp, path, .{ .since = before.since });
    try std.testing.expectEqual(protocol.ListDelta.full, after.delta);
    try std.testing.expectEqual(1, after.count);
}

test "a list refresh in one workspace answers in full when the workspace key is unreadable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
    const ids = try threeChats(&storage, &tmp);
    const before = try readScopedPage(&storage, &tmp, path, .{});
    try damage(&storage, "UPDATE session_origin SET workspace_key=0 WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{ids[0].slice()});
    const after = try readScopedPage(&storage, &tmp, path, .{ .since = before.since });
    try std.testing.expectEqual(protocol.ListDelta.full, after.delta);
    try std.testing.expectEqual(chats, after.count);
}

test "an unreadable member of a creator cycle leaves the list alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const left = try configureTestSession(&storage, "cycle-left");
    const right = try configureTestSession(&storage, "cycle-right");
    const healthy = try configureTestSession(&storage, "cycle-healthy");
    try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ right.slice(), left.slice() });
    try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ left.slice(), right.slice() });
    try damage(&storage, "UPDATE session SET created_at=0 WHERE session_ref=?1", .{right.slice()});
    const page = try readScopedPage(&storage, &tmp, null, .{});
    try std.testing.expectEqual(2, page.count);
    try std.testing.expectEqualStrings(healthy.slice(), page.rows[0].reference.slice());
    try std.testing.expectEqualStrings(left.slice(), page.rows[1].reference.slice());
    try std.testing.expectEqual(0, page.rows[1].descendant_count);
}

test "a chat with a negative creation number leaves every page and the Host keeps running" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
    const damaged = try configureTestSession(&storage, "negative-damaged");
    const key_sql = "SELECT workspace_key FROM session_origin WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)";
    const original = try store_testing.queryU64(&storage, key_sql, .{damaged.slice()});
    try damage(&storage, "UPDATE session SET created_seq=-1 WHERE session_ref=?1", .{damaged.slice()});
    try std.testing.expectEqual(0, (try readScopedPage(&storage, &tmp, null, .{})).count);
    const healthy = try configureTestSession(&storage, "negative-healthy");
    try std.testing.expectEqual(original, try store_testing.queryU64(&storage, key_sql, .{healthy.slice()}));
    var changed = try readScopedPage(&storage, &tmp, null, .{ .since = since });
    if (changed.delta == .changed) changed = try readScopedPage(&storage, &tmp, null, changed.next.?);
    try std.testing.expectEqual(protocol.ListDelta.full, changed.delta);
    try std.testing.expectEqual(1, changed.count);
    try std.testing.expectEqualStrings(healthy.slice(), changed.rows[0].reference.slice());
    try std.testing.expect(!storage.isFenced());
}

const Capture = struct {
    bytes: [96 * 1024]u8 = undefined,
    length: usize = 0,
    buffered: usize = 0,

    pub fn append(self: *Capture, text: []const u8) !void {
        if (text.len > self.bytes.len - self.length) return error.NoSpaceLeft;
        @memcpy(self.bytes[self.length..][0..text.len], text);
        self.length += text.len;
    }

    const Sink = struct {
        capture: *Capture,
        failure: ?error{NoSpaceLeft} = null,
        interface: std.Io.Writer,

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Sink = @fieldParentPtr("interface", writer);
            self.put(writer.buffered()) catch return error.WriteFailed;
            writer.end = 0;
            var written: usize = 0;
            for (data, 0..) |part, index| for (0..if (index == data.len - 1) splat else 1) |_| {
                self.put(part) catch return error.WriteFailed;
                written += part.len;
            };
            return written;
        }

        fn put(self: *Sink, text: []const u8) !void {
            self.capture.append(text) catch |err| {
                self.failure = err;
                return err;
            };
        }
    };

    pub fn sink(self: *Capture, buffer: []u8) Sink {
        return .{ .capture = self, .interface = .{ .vtable = &.{ .drain = Sink.drain }, .buffer = buffer } };
    }
};

fn pick(random: std.Random, comptime T: type, values: []const T) T {
    return values[random.uintLessThan(usize, values.len)];
}

const long_text: [5000]u8 = @splat('x');
const Cause = Bounded(session_work.max_code_bytes);
const max_i64: u64 = std.math.maxInt(i64);
const numbers = [_]u64{ 0, 1, 2, max_i64, max_i64 + 1, std.math.maxInt(u64) };
const texts = [_][]const u8{ "", "a", "d8mv7p", "bad-id", "\xff", "a\xffb", " ", "two\nlines", &long_text };

fn bounded(random: std.Random, comptime capacity: usize) Bounded(capacity) {
    const text = pick(random, []const u8, &texts);
    var value: Bounded(capacity) = .{ .bytes = @splat(0), .len = @min(text.len, capacity) };
    @memcpy(value.bytes[0..value.len], text[0..value.len]);
    return value;
}

fn optionalNumber(random: std.Random) ?u64 {
    return if (random.boolean()) pick(random, u64, &numbers) else null;
}

fn mutatedFirst(random: std.Random) session_list.FirstMessage {
    var first: session_list.FirstMessage = .{ .position = 1, .admission = 1, .admitted_at = 1, .sender = null, .content = .unavailable };
    const n = pick(random, u64, &numbers);
    const length = pick(random, u64, &.{ 0, 1, content_string.max_bytes, content_string.max_bytes + 1, max_i64 + 1 });
    switch (random.uintLessThan(u8, 7)) {
        0 => first.position = n,
        1 => first.admission = n,
        2 => first.admitted_at = n,
        3 => first.sender = bounded(random, session_id.max_reference_bytes),
        4 => first.content = .{ .value = .{ .text = .{ .length = length, .digest = @splat(0) } } },
        5 => first.content = .{ .value = .{ .parts = .{ .identity = .{ .length = length, .digest = @splat(0) }, .owner = .{ .message = n } } } },
        else => first.content = .{ .value = .{ .parts = .{ .identity = .{ .length = 1, .digest = @splat(0) }, .owner = .{ .action = n } } } },
    }
    return first;
}

fn goodState(kind: session_work.Kind) session_work.WorkState {
    const code = Cause.from("e") catch unreachable;
    return switch (kind) {
        .retrying => .{ .retrying = .{ .since = 1, .due_at_ms = 1, .cause = code, .attempt = 1 } },
        .tool => .{ .tool = .{ .since = 1, .call = null, .description = null, .running = 1, .approvals = 0 } },
        .failed => .{ .failed = .{ .since = 1, .code = code, .resets_at = null } },
        .stopped => .{ .stopped = .{ .since = 1, .cause = .stop } },
        inline .idle, .pending, .working, .approval, .stopping, .finished => |tag| @unionInit(session_work.WorkState, @tagName(tag), .{ .since = 1 }),
    };
}

fn mutatedState(random: std.Random) session_work.WorkState {
    const n = pick(random, u64, &numbers);
    return switch (random.enumValue(session_work.Kind)) {
        .retrying => .{ .retrying = switch (random.uintLessThan(u8, 4)) {
            0 => .{ .since = n, .due_at_ms = 1, .cause = bounded(random, session_work.max_code_bytes), .attempt = 1 },
            1 => .{ .since = 1, .due_at_ms = n, .cause = Cause.from("e") catch unreachable, .attempt = 1 },
            2 => .{ .since = 1, .due_at_ms = 1, .cause = Cause.from("e") catch unreachable, .attempt = n },
            else => .{ .since = 1, .due_at_ms = 1, .cause = bounded(random, session_work.max_code_bytes), .attempt = 1 },
        } },
        .tool => tool: {
            var tool: session_work.WorkState.Tool = .{ .since = 1, .call = null, .description = null, .running = 1, .approvals = 0 };
            switch (random.uintLessThan(u8, 5)) {
                0 => tool.since = n,
                1 => tool.call = n,
                2 => tool.description = bounded(random, session_work.max_description_bytes),
                3 => tool.running = n,
                else => tool.approvals = n,
            }
            break :tool .{ .tool = tool };
        },
        .failed => .{ .failed = .{ .since = n, .code = if (random.boolean()) bounded(random, session_work.max_code_bytes) else Cause.from("provider_temporary_http_429") catch unreachable, .resets_at = optionalNumber(random) } },
        .stopped => .{ .stopped = .{ .since = n, .cause = random.enumValue(session_work.StopCause) } },
        inline .idle, .pending, .working, .approval, .stopping, .finished => |tag| @unionInit(session_work.WorkState, @tagName(tag), .{ .since = n }),
    };
}

const longest_names = names: {
    @setEvalBranchQuota(100_000);
    const width = protocol.max_tool_name_bytes;
    var names: [protocol.max_tool_list_name_bytes / width][]const u8 = undefined;
    for (&names, 0..) |*name, index| name.* = std.fmt.comptimePrint("a{d:0>2}", .{index}) ++ @as([width - 3]u8, @splat('b'));
    break :names names;
};
const tool_lists = [_][]const []const u8{ &.{}, &.{ "bash", "skill" }, &longest_names, &longest_names ++ .{"z"}, &.{ "bash", "bash" }, &.{""} };

fn mutate(random: std.Random, row: *session_list.Row) void {
    const n = pick(random, u64, &numbers);
    const text = pick(random, []const u8, &texts);
    const optional = optionalNumber(random);
    switch (random.uintLessThan(u8, 28)) {
        0 => row.reference = text,
        1 => row.parent = text,
        2 => row.creator = text,
        3 => row.workspace = text,
        4 => row.model = text,
        5 => row.label = text,
        6 => row.pin_order = optional,
        7 => row.archive_seq = optional,
        8 => row.created_at = n,
        9 => row.state_change_at = n,
        10 => row.subtree_state_change_at = n,
        11 => row.descendant_count = n,
        12 => row.descendant_needs_you_count = n,
        13 => row.revision = n,
        14 => row.end = n,
        15 => row.peers.from_person_at = optional,
        16 => row.work.turn = optional,
        17 => row.work.operation = optional,
        18 => row.work.first_action = optional,
        19 => row.first_message = if (random.boolean()) null else mutatedFirst(random),
        20 => row.work.actions.decide = optional,
        21 => row.work.actions.retry_offer = optional,
        22 => row.work.actions.interrupt = .{ .turn = n, .operation = pick(random, u64, &numbers) },
        23 => row.archive_state = .archived,
        24 => row.provider.len = if (random.boolean()) 0 else row.provider.len,
        25 => row.tools = pick(random, []const []const u8, &tool_lists),
        else => row.work.state = mutatedState(random),
    }
}

fn expectReads(tmp: *std.testing.TmpDir, capture: *const Capture, comptime Page: type, arguments: anytype) !void {
    const file = try tmp.dir.createFile(std.testing.io, "property", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, capture.bytes[0..capture.length], 0);
    _ = try @call(.auto, Page.read, .{ std.testing.io, file, capture.length } ++ arguments);
}

test "every row the list's rule accepts is a row the client reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var random_source = std.Random.DefaultPrng.init(0x5151);
    const random = random_source.random();
    var accepted: std.EnumArray(session_work.Kind, usize) = .initFill(0);
    var capture: Capture = .{};
    for (0..6000) |_| {
        var row: session_list.Row = .{
            .archive_state = .active,
            .reference = "rhvzwc",
            .parent = null,
            .workspace = "/w",
            .provider = @import("connection.zig").Name.parse("openai").?,
            .model = "m",
            .tools = &.{},
            .permission_mode = .ask,
            .label = null,
            .created_at = 1,
            .state_change_at = 1,
            .subtree_state_change_at = 1,
            .descendant_count = 0,
            .descendant_needs_you_count = 0,
            .revision = 1,
            .end = 1,
            .first_message = null,
            .work = .{ .state = goodState(random.enumValue(session_work.Kind)) },
            .peers = .{ .from_person_at = null },
        };
        if (random.boolean()) {
            row.first_message = .{ .position = 1, .admission = 1, .admitted_at = 1, .sender = null, .content = .unavailable };
            row.peers.from_person_at = 1;
        }
        for (0..1 + random.uintLessThan(u8, 2)) |_| mutate(random, &row);
        if (!session_list.validRow(&row)) continue;
        accepted.getPtr(row.work.state).* += 1;
        capture.length = 0;
        var reply: session_list_reply.Reply(Capture) = .{ .capture = &capture };
        try reply.head();
        try reply.row(&row);
        var token: [change_ring.Token.max_bytes]u8 = undefined;
        try reply.tail(.{ .last = .{ .delta = .full, .since = row.read_version.format(&token) } });
        errdefer std.debug.print("{s}\n", .{capture.bytes[0..capture.length]});
        try expectReads(&tmp, &capture, protocol_reply.SessionListPage, .{ null, protocol_reply.SessionListCursor{} });
    }
    for (accepted.values) |count| try std.testing.expect(count > 10);
}

test "every archived row the list's rule accepts is a row the client reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var random_source = std.Random.DefaultPrng.init(0xa5c1);
    const random = random_source.random();
    var accepted: usize = 0;
    var capture: Capture = .{};
    for (0..4000) |_| {
        var row: session_list.ArchivedRow = .{ .reference = "rhvzwc", .archive_seq = 1, .stopped_at = 1, .label = null, .first = null, .first_prefix = null };
        for (0..1 + random.uintLessThan(u8, 2)) |_| switch (random.uintLessThan(u8, 7)) {
            0 => row.reference = pick(random, []const u8, &texts),
            1 => row.archive_seq = pick(random, u64, &numbers),
            2 => row.stopped_at = pick(random, u64, &numbers),
            3 => row.label = pick(random, []const u8, &texts),
            4 => row.first_prefix = pick(random, []const u8, &texts),
            5 => row.unreadable = true,
            else => row.first = mutatedFirst(random),
        };
        if (!session_list.validArchivedRow(&row)) continue;
        accepted += 1;
        capture.length = 0;
        var reply: session_list_reply.Reply(Capture) = .{ .capture = &capture };
        try reply.head();
        try reply.archivedRow(&row);
        try reply.tail(.{ .window = .{ .since = "00000000000000000000000000000000.0", .first = row.archive_seq, .last = row.archive_seq, .more_above = false, .more_below = false } });
        errdefer std.debug.print("{s}\n", .{capture.bytes[0..capture.length]});
        try expectReads(&tmp, &capture, protocol_reply.ArchivedWindowPage, .{session_list.ArchivedWindow{ .cursor = .head, .rows = 1 }});
    }
    try std.testing.expect(accepted > 500);
}

fn damage(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    if (storage.kind() == .mysql) return store_testing.handDelete(storage, sql, args);
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
    defer sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF") catch unreachable;
    try store_testing.handDelete(storage, sql, args);
}

fn readScopedPage(storage: *Store, tmp: *std.testing.TmpDir, scope: ?[]const u8, cursor: protocol_reply.SessionListCursor) !protocol_reply.SessionListPage {
    var request: protocol.ListSessions = .{ .before = cursor.before, .since = cursor.since };
    if (scope) |path| {
        request.workspace = .{};
        try request.workspace.?.set(path);
    }
    var used = std.atomic.Value(u64).init(0);
    const bytes = try testingSessionList(storage, tmp, request, &used, 1);
    defer std.testing.allocator.free(bytes);
    const file = try tmp.dir.createFile(std.testing.io, "scoped-page", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, bytes, 0);
    return protocol_reply.SessionListPage.read(std.testing.io, file, bytes.len, scope, cursor);
}

test "a chat waiting to retry without a saved cause leaves the list and its parent's counts" {
    try expectUncounted("UPDATE model_call SET last_failure_code='' WHERE session_ref=?1", .retrying, 0);
}

test "a child left out for its saved position leaves its parent's counts" {
    inline for (.{ Child.retrying, Child.idle }) |state| {
        for ([_]usize{ 0, protocol.session_list_page_size }) |between| {
            errdefer std.debug.print("child: {s}, between: {d}\n", .{ @tagName(state), between });
            try expectUncounted("UPDATE session_state SET next_position=0 WHERE session_ref=?1", state, between);
        }
    }
}

const Child = enum { retrying, idle };

fn expectUncounted(comptime sql: [:0]const u8, state: Child, between: usize) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var key: [32]u8 = undefined;
    for (0..between) |index| _ = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "cause-between-{d}", .{index}));
    const child = try configureTestSession(&storage, "cause-child");
    const sibling = try configureTestSession(&storage, "cause-sibling");
    const parent = try configureTestSession(&storage, "cause-parent");
    if (state == .retrying) {
        try submitTestMessage(&storage, &tmp, "cause-input", "cause-message", child.slice(), "q");
        const model = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
        try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
    }
    try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ parent.slice(), sibling.slice() });
    const whole = try readScopedPage(&storage, &tmp, null, .{});
    try std.testing.expectEqualStrings(parent.slice(), whole.rows[0].reference.slice());
    try std.testing.expectEqual(2, whole.rows[0].descendant_count);
    try damage(&storage, sql, .{child.slice()});
    const page = try readScopedPage(&storage, &tmp, null, .{});
    try std.testing.expectEqualStrings(parent.slice(), page.rows[0].reference.slice());
    try std.testing.expectEqual(1, page.rows[0].descendant_count);
}
