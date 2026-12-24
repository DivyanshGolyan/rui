const std = @import("std");
const change_ring = @import("change_ring.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const session_list = @import("session_list.zig");
const session_work = @import("session_work.zig");
const store = @import("store.zig");
const store_testing = store.testing;
const sqlite = store.testingSqlite;
const Store = store.Store;
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const testingSessionList = store.testingSessionList;

const damaged_chats = 28;

const DamagedListing = enum {
    full,
    changed,
    archived_from_newest,
    archived_from_oldest,

    fn broken(at: usize) bool {
        const width = protocol.session_list_page_size;
        return at == 1 or at == 5 or (at >= width and at < 2 * width);
    }

    fn archived(listing: DamagedListing) bool {
        return listing == .archived_from_newest or listing == .archived_from_oldest;
    }
};

fn expectDamagedPages(case: *store_testing.Case, listing: DamagedListing) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
    var listed: [damaged_chats]change_ring.Id = undefined;
    var key: [32]u8 = undefined;
    for (&listed, 0..) |*id, index| {
        const session = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "damaged-config-{d}", .{index}));
        id.* = session.slice()[0..change_ring.id_bytes].*;
    }
    if (listing.archived()) std.mem.reverse(change_ring.Id, &listed);
    if (!listing.archived()) for ([_]bool{ false, true }) |pending| {
        for (&listed, 0..) |*id, index| {
            if (!DamagedListing.broken(index) or (index % 3 == 2) != pending) continue;
            var file: [32]u8 = undefined;
            var message: [32]u8 = undefined;
            try submitTestMessage(&storage, &tmp, try std.fmt.bufPrint(&file, "damaged-input-{d}", .{index}), try std.fmt.bufPrint(&message, "damaged-message-{d}", .{index}), id, try std.fmt.bufPrint(&key, "words {d}", .{index}));
            if (!pending) _ = (try storage.admitModelAttempt(.message, .{})).?;
        }
    };
    if (listing.archived()) {
        var index: usize = damaged_chats;
        while (index > 0) {
            index -= 1;
            var command: protocol.SessionArchiveCommand = .{ .archived = true };
            try command.key.set(try std.fmt.bufPrint(&key, "damaged-archive-{d}", .{index}));
            try command.session.set(&listed[index]);
            try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
        }
    }
    var healthy: [damaged_chats]change_ring.Id = undefined;
    var total: usize = 0;
    for (&listed, 0..) |*id, index| {
        const listed_anyway = !listing.archived() and index % 3 == 2;
        if (!DamagedListing.broken(index) or listed_anyway) {
            healthy[total] = id.*;
            total += 1;
        }
        if (!DamagedListing.broken(index)) continue;
        if (listing.archived())
            try store_testing.handDelete(&storage, "DELETE FROM command WHERE command_seq=(SELECT archive_seq FROM session WHERE session_ref=?1)", .{id})
        else switch (index % 3) {
            0 => try store_testing.handDelete(&storage, "DELETE FROM conversation_entry WHERE session_ref=?1", .{id}),
            1 => try store_testing.handDelete(&storage, "UPDATE session SET parent_ref='bad-id' WHERE session_ref=?1", .{id}),
            else => try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{id}),
        }
    }

    const width = protocol.session_list_page_size;
    var cursor: protocol_reply.SessionListCursor = .{ .since = if (listing == .changed) since else null };
    var window: session_list.ArchivedWindow = .{ .cursor = if (listing == .archived_from_oldest) .tail else .head, .rows = width };
    var shown: usize = 0;
    var more = true;
    var page_number: u64 = 0;
    while (more) : (page_number += 1) {
        const request: protocol.ListSessions = if (listing.archived())
            .{ .archive = .archived, .window = window }
        else
            .{ .after = cursor.after, .ceiling = cursor.ceiling, .since = cursor.since, .changed = cursor.changed };
        var used = std.atomic.Value(u64).init(0);
        const bytes = try testingSessionList(&storage, &tmp, request, &used, 1);
        defer std.testing.allocator.free(bytes);
        var name: [32]u8 = undefined;
        const file = try tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "reply-{d}", .{page_number}), .{ .read = true });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, bytes, 0);
        const count = @min(width, total - shown);
        const from = if (listing == .archived_from_oldest) total - shown - count else shown;
        const expected = healthy[from..][0..count];
        if (listing.archived()) {
            const page = try protocol_reply.ArchivedWindowPage.read(std.testing.io, file, bytes.len, window);
            try std.testing.expectEqual(count, page.count);
            for (expected, page.rows[0..count]) |*id, *row| try std.testing.expectEqualStrings(id, row.reference.slice());
            more = if (listing == .archived_from_oldest) page.more_above else page.more_below;
            if (more) window.cursor = if (listing == .archived_from_oldest) .{ .above = page.first.? } else .{ .below = page.last.? };
        } else {
            const page = try protocol_reply.SessionListPage.read(std.testing.io, file, bytes.len, null, cursor);
            if (listing == .changed and shown == 0 and page.delta == .changed) {
                for (page.rows[0..page.count]) |*row| {
                    for (healthy[0..total]) |*id| {
                        if (std.mem.eql(u8, id, row.reference.slice())) break;
                    } else return error.DamagedChatListed;
                }
                cursor = page.next orelse return error.DamagedChatDropped;
                continue;
            }
            try std.testing.expectEqual(protocol.ListDelta.full, page.delta);
            try std.testing.expectEqual(count, page.count);
            for (expected, page.rows[0..count]) |*id, *row| try std.testing.expectEqualStrings(id, row.reference.slice());
            more = page.next != null;
            if (page.next) |next| cursor = next;
        }
        shown += count;
        try std.testing.expectEqual(shown < total, more);
    }
    try std.testing.expectEqual(total, shown);
    try std.testing.expect(!storage.isFenced());
    if (!listing.archived()) try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-message", &listed[0], "still here");
}

test "a session list leaves out chats whose rows are damaged and keeps order and paging, for every kind of page" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for (std.enums.values(DamagedListing)) |listing| try expectDamagedPages(case, listing);
        }
    }.run);
}

fn readClientPage(storage: *Store, tmp: *std.testing.TmpDir, request: protocol.ListSessions) !protocol_reply.SessionListPage {
    var used = std.atomic.Value(u64).init(0);
    const bytes = try testingSessionList(storage, tmp, request, &used, 1);
    defer std.testing.allocator.free(bytes);
    const file = try tmp.dir.createFile(std.testing.io, "client-page", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, bytes, 0);
    return protocol_reply.SessionListPage.read(std.testing.io, file, bytes.len, null, .{ .after = request.after, .ceiling = request.ceiling, .since = request.since });
}

test "a changed page whose chat became unreadable answers every healthy chat instead" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const healthy = try configureTestSession(&storage, "refresh-healthy");
            const damaged = try configureTestSession(&storage, "refresh-damaged");
            const other = try configureTestSession(&storage, "refresh-other");
            const before = try readClientPage(&storage, &tmp, .{});
            try std.testing.expectEqual(3, before.count);
            try submitTestMessage(&storage, &tmp, "refresh-damaged-input", "refresh-damaged-message", damaged.slice(), "q");
            try submitTestMessage(&storage, &tmp, "refresh-healthy-input", "refresh-healthy-message", healthy.slice(), "q");
            try store_testing.handDelete(&storage, "UPDATE session SET parent_ref='bad-id' WHERE session_ref=?1", .{damaged.slice()});
            const after = try readClientPage(&storage, &tmp, .{ .since = before.since });
            try std.testing.expectEqual(protocol.ListDelta.full, after.delta);
            try std.testing.expectEqual(2, after.count);
            try std.testing.expectEqualStrings(healthy.slice(), after.rows[0].reference.slice());
            try std.testing.expectEqualStrings(other.slice(), after.rows[1].reference.slice());
            try std.testing.expect(after.rows[0].first_message != null);
        }
    }.run);
}

test "a parent counts a child with a private first Message and not a child whose own row is damaged" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "counted-parent");
            var key: [32]u8 = undefined;
            for (1..protocol.session_list_page_size) |index| _ = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "counted-filler-{d}", .{index}));
            const private = try configureTestSession(&storage, "counted-private");
            const damaged = try configureTestSession(&storage, "counted-damaged");
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            try answerTestTurn(&storage, &tmp, private.slice(), "counted-private-answer", &answer);
            try answerTestTurn(&storage, &tmp, damaged.slice(), "counted-damaged-answer", &answer);
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref IN (?2,?3)", .{ parent.slice(), private.slice(), damaged.slice() });
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)", .{private.slice()});
            const whole = try readClientPage(&storage, &tmp, .{});
            try std.testing.expectEqual(2, whole.rows[0].descendant_count);
            try store_testing.handDelete(&storage, "UPDATE session SET parent_ref='bad-id' WHERE session_ref=?1", .{damaged.slice()});
            const first = try readClientPage(&storage, &tmp, .{});
            const second = try readClientPage(&storage, &tmp, .{ .after = first.next.?.after, .ceiling = first.next.?.ceiling });
            try std.testing.expectEqual(1, second.count);
            const child = &second.rows[0];
            try std.testing.expectEqualStrings(private.slice(), child.reference.slice());
            try std.testing.expect(child.first_message == null and child.work.turn != null);
            const root = &first.rows[0];
            try std.testing.expectEqual(1, root.descendant_count);
            const waiting = session_work.standing(child.work.state, child.work.actions.decide != null) == .needs_you;
            try std.testing.expectEqual(@intFromBool(waiting), root.descendant_needs_you_count);
            try std.testing.expectEqual(@max(root.state_change_at, child.state_change_at), root.subtree_state_change_at);
        }
    }.run);
}

test "an archived Session list leaves out a chat stopped at time zero in both paging directions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var ids: [3]protocol.Bounded(protocol.max_session_bytes) = undefined;
    var key: [32]u8 = undefined;
    for (&ids, 0..) |*id, index| {
        id.* = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "zero-stop-{d}", .{index}));
        var command: protocol.SessionArchiveCommand = .{ .archived = true };
        try command.key.set(try std.fmt.bufPrint(&key, "zero-stop-archive-{d}", .{index}));
        try command.session.set(id.slice());
        try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
    }
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
    try store_testing.sqlite_only.exec(&storage, "UPDATE command SET stopped_at=0 WHERE command_seq=(SELECT archive_seq FROM session WHERE session_ref=?1)", .{ids[1].slice()});
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF");
    for ([_]session_list.ArchivedCursor{ .head, .tail }) |cursor| {
        const window: session_list.ArchivedWindow = .{ .cursor = cursor, .rows = 2 };
        var used = std.atomic.Value(u64).init(0);
        const bytes = try testingSessionList(&storage, &tmp, .{ .archive = .archived, .window = window }, &used, 1);
        defer std.testing.allocator.free(bytes);
        const file = try tmp.dir.createFile(std.testing.io, "zero-stop-reply", .{ .read = true });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, bytes, 0);
        const page = try protocol_reply.ArchivedWindowPage.read(std.testing.io, file, bytes.len, window);
        try std.testing.expectEqual(2, page.count);
        try std.testing.expectEqualStrings(ids[2].slice(), page.rows[0].reference.slice());
        try std.testing.expectEqualStrings(ids[0].slice(), page.rows[1].reference.slice());
        try std.testing.expect(!page.more_above and !page.more_below);
    }
    try std.testing.expect(!storage.isFenced());
}

test "a session list leaves out a chat whose row the client would refuse, live and archived" {
    const Case = struct { damage: [:0]const u8, archived: bool };
    for ([_]Case{
        .{ .damage = "UPDATE session SET label=CAST(x'ff' AS TEXT) WHERE session_ref=?1", .archived = false },
        .{ .damage = "UPDATE session SET label=CAST(x'ff' AS TEXT) WHERE session_ref=?1", .archived = true },
        .{ .damage = "UPDATE session SET model='' WHERE session_ref=?1", .archived = false },
        .{ .damage = "UPDATE session SET archive_seq=-1 WHERE session_ref=?1", .archived = true },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const healthy = try configureTestSession(&storage, "refused-healthy");
        const broken = try configureTestSession(&storage, "refused-damaged");
        if (case.archived) for ([_]protocol.Bounded(protocol.max_session_bytes){ broken, healthy }, [_][]const u8{ "refused-first", "refused-second" }) |id, name| {
            var command: protocol.SessionArchiveCommand = .{ .archived = true };
            try command.key.set(name);
            try command.session.set(id.slice());
            try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
        };
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        if (!case.archived) try store_testing.sqlite_only.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ healthy.slice(), broken.slice() });
        try store_testing.sqlite_only.exec(&storage, case.damage, .{broken.slice()});
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF");
        const window: session_list.ArchivedWindow = .{ .cursor = .head, .rows = 1 };
        const request: protocol.ListSessions = if (case.archived) .{ .archive = .archived, .window = window } else .{};
        var used = std.atomic.Value(u64).init(0);
        const bytes = try testingSessionList(&storage, &tmp, request, &used, 1);
        defer std.testing.allocator.free(bytes);
        const file = try tmp.dir.createFile(std.testing.io, "refused-reply", .{ .read = true });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, bytes, 0);
        if (case.archived) {
            const page = try protocol_reply.ArchivedWindowPage.read(std.testing.io, file, bytes.len, window);
            try std.testing.expectEqual(1, page.count);
            try std.testing.expectEqualStrings(healthy.slice(), page.rows[0].reference.slice());
            try std.testing.expect(!page.more_below);
        } else {
            const page = try protocol_reply.SessionListPage.read(std.testing.io, file, bytes.len, null, .{});
            try std.testing.expectEqual(1, page.count);
            try std.testing.expectEqualStrings(healthy.slice(), page.rows[0].reference.slice());
            try std.testing.expectEqual(0, page.rows[0].descendant_count);
        }
    }
}

fn damage(storage: *Store, comptime sql: [:0]const u8, args: anytype) !void {
    if (storage.kind() == .mysql) return store_testing.handDelete(storage, sql, args);
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
    defer sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF") catch unreachable;
    try store_testing.handDelete(storage, sql, args);
}

fn readScopedPage(storage: *Store, tmp: *std.testing.TmpDir, scope: ?[]const u8, cursor: protocol_reply.SessionListCursor) !protocol_reply.SessionListPage {
    var request: protocol.ListSessions = .{ .after = cursor.after, .ceiling = cursor.ceiling, .since = cursor.since };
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

test "a session list steps past chats with unusable references at a page boundary, in every scope" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            const width = protocol.session_list_page_size;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
            var healthy: [2 * width]protocol.Bounded(protocol.max_session_bytes) = undefined;
            var total: usize = 0;
            var key: [32]u8 = undefined;
            for (0..4 * width) |index| {
                const session = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "reference-{d}", .{index}));
                if (index >= width - 1 and index < 3 * width - 1) {
                    try damage(&storage, "UPDATE session SET session_ref=substr(session_ref,1,5) WHERE session_ref=?1", .{session.slice()});
                    continue;
                }
                healthy[total] = session;
                total += 1;
            }
            try std.testing.expectEqual(healthy.len, total);
            for ([_]?[]const u8{ null, path }) |scope| {
                var cursor: protocol_reply.SessionListCursor = .{};
                var shown: usize = 0;
                while (true) {
                    const page = try readScopedPage(&storage, &tmp, scope, cursor);
                    for (page.rows[0..page.count]) |*row| {
                        try std.testing.expectEqualStrings(healthy[shown].slice(), row.reference.slice());
                        shown += 1;
                    }
                    cursor = page.next orelse break;
                }
                try std.testing.expectEqual(total, shown);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a changed page of one workspace answers in full when a changed chat no longer belongs to it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var path_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const path = try store_testing.canonicalCwd(std.testing.io, &path_buffer);
            const healthy = try configureTestSession(&storage, "scoped-healthy");
            const moved = try configureTestSession(&storage, "scoped-moved");
            const before = try readScopedPage(&storage, &tmp, path, .{});
            try submitTestMessage(&storage, &tmp, "scoped-moved-input", "scoped-moved-message", moved.slice(), "q");
            try submitTestMessage(&storage, &tmp, "scoped-healthy-input", "scoped-healthy-message", healthy.slice(), "q");
            try damage(&storage, "UPDATE session SET workspace='/elsewhere' WHERE session_ref=?1", .{moved.slice()});
            const after = try readScopedPage(&storage, &tmp, path, .{ .since = before.since });
            try std.testing.expectEqual(protocol.ListDelta.full, after.delta);
            try std.testing.expectEqual(1, after.count);
            try std.testing.expectEqualStrings(healthy.slice(), after.rows[0].reference.slice());
            try std.testing.expect(after.rows[0].first_message != null);
        }
    }.run);
}

test "a chat waiting to retry without a saved cause leaves the list and its parent's counts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                "UPDATE model_call SET last_failure_code='' WHERE session_ref=?1",
                "UPDATE session_state SET next_position=0 WHERE session_ref=?1",
            }) |sql| {
                errdefer std.debug.print("damage: {s}\n", .{sql});
                try check(case, sql);
            }
        }

        fn check(case: *store_testing.Case, comptime sql: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "cause-parent");
            const child = try configureTestSession(&storage, "cause-child");
            try submitTestMessage(&storage, &tmp, "cause-input", "cause-message", child.slice(), "q");
            const model = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
            const whole = try readScopedPage(&storage, &tmp, null, .{});
            try std.testing.expectEqual(2, whole.count);
            try std.testing.expectEqual(1, whole.rows[0].descendant_count);
            try damage(&storage, sql, .{child.slice()});
            const page = try readScopedPage(&storage, &tmp, null, .{});
            try std.testing.expectEqual(1, page.count);
            try std.testing.expectEqualStrings(parent.slice(), page.rows[0].reference.slice());
            try std.testing.expectEqual(0, page.rows[0].descendant_count);
            try std.testing.expectEqual(page.rows[0].state_change_at, page.rows[0].subtree_state_change_at);
        }
    }.run);
}

test "a damaged first Message costs a chat its preview and nothing else, live and archived" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const ids = [_]protocol.Bounded(protocol.max_session_bytes){ try configureTestSession(&storage, "preview-first"), try configureTestSession(&storage, "preview-damaged"), try configureTestSession(&storage, "preview-last") };
            for (ids, [_][]const u8{ "preview-input-0", "preview-input-1", "preview-input-2" }) |id, name| try submitTestMessage(&storage, &tmp, name, name, id.slice(), name);
            try damage(&storage, "UPDATE content SET byte_length=-1 WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)", .{ids[1].slice()});
            const page = try readScopedPage(&storage, &tmp, null, .{});
            try std.testing.expectEqual(ids.len, page.count);
            for (ids, page.rows[0..page.count], 0..) |id, *row, index| {
                try std.testing.expectEqualStrings(id.slice(), row.reference.slice());
                try std.testing.expectEqual(index != 1, row.first_message != null);
            }
            var key: [32]u8 = undefined;
            for (ids, 0..) |id, index| {
                var command: protocol.SessionArchiveCommand = .{ .archived = true };
                try command.key.set(try std.fmt.bufPrint(&key, "preview-archive-{d}", .{index}));
                try command.session.set(id.slice());
                try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
            }
            const window: session_list.ArchivedWindow = .{ .cursor = .tail, .rows = ids.len };
            var used = std.atomic.Value(u64).init(0);
            const bytes = try testingSessionList(&storage, &tmp, .{ .archive = .archived, .window = window }, &used, 1);
            defer std.testing.allocator.free(bytes);
            const file = try tmp.dir.createFile(std.testing.io, "preview-window", .{ .read = true });
            defer file.close(std.testing.io);
            try file.writePositionalAll(std.testing.io, bytes, 0);
            const archived = try protocol_reply.ArchivedWindowPage.read(std.testing.io, file, bytes.len, window);
            try std.testing.expectEqual(ids.len, archived.count);
        }
    }.run);
}
