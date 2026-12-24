const connection = @import("../../connection.zig");
const std = @import("std");
const utf8_validation = @import("../../utf8_validation.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const model_capability = @import("../../model_capability.zig");
const provider_name = @import("../../provider_name.zig");
const provider_route = @import("../../provider_route.zig");
const session_archive = @import("../../session_archive.zig");
const session_id = @import("../../session_id.zig");
const session_list = @import("../../session_list.zig");
const session_work = @import("../../session_work.zig");
const tool_name = @import("../../tool_name.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const saved_label = @import("../../saved_label.zig");
const workspace_path = @import("../../workspace_path.zig");
const store_core = @import("../Store.zig");
const rsql = @import("../rsql.zig");
const store_access = @import("../access.zig");
const page_slots = @import("../page_slots.zig");
const archive_membership = @import("archive_membership.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const configuration_domain = @import("configuration.zig");
const store_schema = @import("../schema.zig");
const rules = @import("../rules/rule.zig");
const reads_domain = @import("reads.zig");
const report_domain = @import("report.zig");
const tool_set = @import("tool_set.zig");
const ReadAccess = reads_domain.ReadAccess;
const WorkRead = report_domain.WorkRead;
const SessionText = Bounded(session_id.max_reference_bytes);

pub fn Watched(comptime Visitor: type) type {
    return struct {
        visitor: Visitor,
        failed: bool = false,

        fn observe(w: *@This(), result: anytype) @TypeOf(result) {
            return result catch |err| {
                w.failed = true;
                return err;
            };
        }

        pub fn head(w: *@This()) !void {
            return w.observe(w.visitor.head());
        }

        pub fn row(w: *@This(), values: *const session_list.Row) !void {
            return w.observe(w.visitor.row(values));
        }

        pub fn archivedRow(w: *@This(), values: *const session_list.ArchivedRow) !void {
            return w.observe(w.visitor.archivedRow(values));
        }

        pub fn tail(w: *@This(), values: session_list.Tail) !void {
            return w.observe(w.visitor.tail(values));
        }
    };
}

pub const list_failures = .{
    .{ list_ceiling, error.SessionReadFailed },
    .{ list_page, error.SessionReadFailed },
    .{ workspace_list_page, error.SessionReadFailed },
    .{ workspace_key, error.SessionReadFailed },
    .{ list_rows, error.SessionReadFailed },
    .{ changed_ancestors, error.SessionReadFailed },
    .{ descendant_work, error.SessionReadFailed },
    .{ list_work_rows, error.TurnReadFailed },
    .{ archived_newest_page, error.SessionReadFailed },
    .{ archived_oldest_page, error.SessionReadFailed },
};

fn runList(a: anytype) !void {
    return store_access.runNamed(a, list_failures, error.CorruptStore);
}

const list_ceiling = rsql.Read(.{
    .sql = "SELECT coalesce(max(created_seq),0) AS ceiling FROM session",
    .Args = struct {},
    .Row = struct { ceiling: u64 },
    .cardinality = .each,
});

const list_limit = session_list.session_list_page_size + 1;

pub const list_page = rsql.Read(.{
    .sql = "SELECT created_seq,session_ref FROM session @mysql_unique(created_seq) WHERE created_seq>?1 AND created_seq<=?2" ++ archive_membership.filterSql("session", "?3") ++ " ORDER BY created_seq LIMIT " ++ std.fmt.comptimePrint("{d}", .{list_limit}),
    .Args = struct { after: u64, ceiling: u64, archive: session_archive.Filter },
    .Row = ListPage.Row,
    .cardinality = .each,
});

const workspace_list_page = rsql.Read(.{
    .sql = "SELECT created_seq,session_ref FROM session @index(session_workspace_list) " ++
        "WHERE workspace_digest=?3 AND workspace=?4 AND created_seq>?1 AND created_seq<=?2" ++ archive_membership.filterSql("session", "?5") ++ " ORDER BY created_seq LIMIT " ++ std.fmt.comptimePrint("{d}", .{list_limit}),
    .Args = struct { after: u64, ceiling: u64, digest: [32]u8, workspace: []const u8, archive: session_archive.Filter },
    .Row = ListPage.Row,
    .cardinality = .each,
});

const workspace_key = configuration_domain.workspace_key;

const ListPage = struct {
    const Row = struct { created_seq: rsql.Positive, session_ref: SessionText };

    decoded: Row = undefined,
    refs: [session_list.session_list_page_size]change_ring.Id = undefined,
    count: usize = 0,
    stepped: usize = 0,
    last: u64 = 0,
    more: bool = false,
    maximum: reads_domain.First(list_ceiling.Row) = .{},

    fn turn(page: *ListPage, after: u64) void {
        page.stepped = 0;
        page.more = false;
        page.last = after;
    }

    fn take(page: *ListPage, reference: []const u8) bool {
        const seq = page.decoded.created_seq.get();
        const maximum = page.maximum.row orelse return false;
        if (seq > maximum.ceiling) return false;
        page.stepped += 1;
        if (page.stepped == list_limit) page.more = true;
        if (page.count == page.refs.len) {
            page.more = true;
            return false;
        }
        page.last = seq;
        if (!session_id.valid(reference)) return true;
        page.refs[page.count] = reference[0..change_ring.id_bytes].*;
        page.count += 1;
        return true;
    }

    pub fn visit(page: *ListPage, row: *const Row) bool {
        return page.take(row.session_ref.slice());
    }

    pub fn unreadable(page: *ListPage) bool {
        return page.take("");
    }
};

test "the first list page ignores later publications before deciding whether there is another page" {
    const width = session_list.session_list_page_size;
    var page: ListPage = .{ .maximum = .{ .row = .{ .ceiling = width } } };
    for (1..width + 2) |seq| {
        page.decoded = .{ .created_seq = .of(seq), .session_ref = try .from("d8mv7p") };
        try std.testing.expectEqual(seq <= width, page.visit(&page.decoded));
    }
    try std.testing.expectEqual(width, page.count);
    try std.testing.expectEqual(width, page.last);
    try std.testing.expect(!page.more);
}

test "a list page steps past unusable references, keeps the healthy ones and asks for more after a full read" {
    var page: ListPage = .{ .maximum = .{ .row = .{ .ceiling = 100 } } };
    page.turn(0);
    for (1..list_limit + 1) |seq| {
        page.decoded = .{ .created_seq = .of(seq), .session_ref = try .from(if (seq == 1) "short" else "d8mv7p") };
        try std.testing.expect(if (seq == 2) page.unreadable() else page.visit(&page.decoded));
    }
    try std.testing.expectEqual(list_limit - 2, page.count);
    try std.testing.expectEqual(list_limit, page.last);
    try std.testing.expect(page.more);
}

const retry_crossings = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.session_ref,s.workspace_key FROM model_call o @index(model_call_retry) " ++
        "JOIN turn t ON t.operation_id=o.operation_id AND t.outcome_at=0 " ++
        "JOIN session_state state ON state.session_ref=o.session_ref " ++
        "JOIN session s ON s.session_ref=o.session_ref " ++
        "WHERE o.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++
        " AND o.retry_due_at_ms>?1 AND o.retry_due_at_ms<=?2 LIMIT " ++ std.fmt.comptimePrint("{d}", .{change_ring.Touched.max + 1}),
    .Args = struct { after: u64, through: u64 },
    .Row = struct { session_ref: SessionText, workspace_key: rsql.Positive },
    .cardinality = .each,
});

const next_retry_crossing = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT o.retry_due_at_ms FROM model_call o @index(model_call_retry) " ++
        "JOIN turn t ON t.operation_id=o.operation_id AND t.outcome_at=0 " ++
        "JOIN session_state state ON state.session_ref=o.session_ref " ++
        "WHERE o.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++
        " AND o.retry_due_at_ms>?1 " ++
        "ORDER BY o.retry_due_at_ms LIMIT 1",
    .Args = struct { after: u64 },
    .Row = struct { retry_due_at_ms: u64 },
    .cardinality = .optional,
});

pub const RetryCrossings = struct {
    touched: change_ring.Touched = .{},
    corrupt: bool = false,

    pub fn queue(self: *RetryCrossings, a: anytype, from: u64, now: u64) void {
        a.readEach(retry_crossings, .{ .after = @min(from, now), .through = @max(from, now) }, change_ring.Touched.max + 1, self);
    }

    pub fn visit(self: *RetryCrossings, row: *const retry_crossings.Row) bool {
        const ref = row.session_ref.slice();
        if (ref.len != change_ring.id_bytes) {
            self.corrupt = true;
            return false;
        }
        self.touched.touch(ref, row.workspace_key.get());
        return !self.touched.everything;
    }

    pub fn touchedSessions(self: *const RetryCrossings) ?change_ring.Touched {
        if (self.touched.count == 0 and !self.touched.everything) return null;
        return self.touched;
    }
};

pub fn retryCrossings(a: anytype, from: u64, now: u64, crossings: *RetryCrossings) !?u64 {
    var next: next_retry_crossing.Result = null;
    crossings.queue(a, from, now);
    a.read(next_retry_crossing, .{ .after = now }, &next);
    try store_access.runAs(a, error.SessionReadFailed);
    if (crossings.corrupt) return error.CorruptStore;
    return if (next) |row| row.retry_due_at_ms else null;
}

test "retry crossings publish a commit only when a Session crossed its deadline" {
    var none: RetryCrossings = .{};
    try std.testing.expect(none.touchedSessions() == null);
    var one: RetryCrossings = .{};
    one.touched.add(.{ .session = "000001".*, .workspace = 7 });
    const touched = one.touchedSessions().?;
    try std.testing.expectEqual(@as(u8, 1), touched.count);
    try std.testing.expectEqualStrings("000001", &touched.listed()[0].session);
    var many: RetryCrossings = .{};
    many.touched.touch("not-a-session-id", 1);
    try std.testing.expect(many.touchedSessions().?.everything);
}

const before_preview = "1 AS before_preview,";

const archived_page_capacity = session_list.max_window_rows + 1;

const archived_columns = "session.archive_seq,session.session_ref,ostop.stopped_at,session.label," ++ before_preview ++
    report_domain.first_pick_columns ++ "," ++
    content_domain.Field.publicTextHead("first_content", 512) ++ " AS first_prefix";

const ArchivedRow = struct {
    archive_seq: rsql.Positive,
    session_ref: SessionText,
    stopped_at: ?rsql.Positive,
    label: ?Bounded(tool_presentation.max_label_bytes),
    before_preview: bool,
    first_admission: ?rsql.Positive,
    first_position: ?rsql.Positive,
    first_admitted_at: ?rsql.Positive,
    first_sender: ?SessionText,
    first_content_ref: ?rsql.Positive,
    first_content_length: ?u64,
    first_content_digest: ?[32]u8,
    first_content_private: ?bool,
    first_content_form: ?u8,
    first_prefix: ?rsql.Blob(session_list.max_first_prefix_bytes),
};

const archived_window_join = " FROM session @index(session_tab) LEFT JOIN command ostop ON ostop.command_seq=session.archive_seq" ++ report_domain.first_admission_join ++
    report_domain.first_pick_content_join ++ " ";

pub const archived_newest_source = "SELECT " ++ archived_columns ++ archived_window_join ++
    "WHERE session.archive_seq<?1 AND session.archive_seq>0 AND (" ++ archive_membership.stateSql("session") ++ ")='archived' " ++
    "ORDER BY session.archive_seq DESC LIMIT ?2";
pub const archived_oldest_source = "SELECT " ++ archived_columns ++ archived_window_join ++
    "WHERE session.archive_seq>?1 AND session.archive_seq>0 AND (" ++ archive_membership.stateSql("session") ++ ")='archived' " ++
    "ORDER BY session.archive_seq LIMIT ?2";

pub const archived_newest_page = rsql.Read(.{
    .sql = archived_newest_source,
    .Args = struct { below: u64, limit: u64 },
    .Row = ArchivedRow,
    .cardinality = .each,
});

pub const archived_oldest_page = rsql.Read(.{
    .sql = archived_oldest_source,
    .Args = struct { above: u64, limit: u64 },
    .Row = ArchivedRow,
    .cardinality = .each,
});

const ArchivedPage = struct {
    decoded: ArchivedRow = undefined,
    rows: [archived_page_capacity]ArchivedRow = undefined,
    count: usize = 0,
    kept: usize = 0,
    stepped: usize = 0,
    bound: u64 = 0,
    last_key: u64 = 0,
    key: ?u64 = null,
    failure: ?error{CorruptStore} = null,
    shown: [archived_page_capacity]session_list.ArchivedRow = undefined,
    more_above: bool = false,
    more_below: bool = false,

    pub fn visit(page: *ArchivedPage, row: *const ArchivedRow) bool {
        if (page.count == page.rows.len) {
            page.failure = error.CorruptStore;
            return false;
        }
        page.stepped += 1;
        page.last_key = row.archive_seq.get();
        const kept = &page.rows[page.count];
        kept.* = row.*;
        page.decoded.before_preview = false;
        kept.label = saved_label.labelWords(kept.label);
        const label = if (kept.label) |*words| words.slice() else null;
        if (kept.stopped_at == null or !session_list.validArchivedRow(kept.session_ref.slice(), label)) return true;
        page.count += 1;
        return true;
    }

    pub fn unreadable(page: *ArchivedPage) bool {
        if (withoutPreview(&page.decoded)) return page.visit(&page.decoded);
        page.stepped += 1;
        page.last_key = page.decoded.archive_seq.get();
        return true;
    }

    fn reset(page: *ArchivedPage) void {
        page.count = 0;
        page.kept = 0;
        page.key = null;
        page.failure = null;
    }

    fn held(page: *ArchivedPage) []ArchivedRow {
        return page.rows[0..page.count];
    }

    fn edges(page: *const ArchivedPage) struct { first: ?u64, last: ?u64 } {
        if (page.count == 0) return .{ .first = null, .last = null };
        return .{ .first = page.rows[0].archive_seq.get(), .last = page.rows[page.count - 1].archive_seq.get() };
    }
};

const unreadable_first: session_list.FirstMessage = .{ .position = 1, .admission = 1, .admitted_at = 1, .sender = null, .content = .unavailable };

fn withoutPreview(row: anytype) bool {
    if (!row.before_preview) return false;
    row.first_admission = .of(unreadable_first.admission);
    row.first_content_ref = null;
    return true;
}

fn listedFirst(row: anytype) ?session_list.FirstMessage {
    const first = (report_domain.firstMessage(row) catch return unreadable_first) orelse return null;
    if (first.sender) |*sender| if (!session_id.valid(sender.slice())) return unreadable_first;
    return first;
}

fn firstPrefix(blob: ?*const rsql.Blob(session_list.max_first_prefix_bytes)) ?[]const u8 {
    const bytes = utf8_validation.completePrefix((blob orelse return null).slice());
    return if (bytes.len == 0 or !std.unicode.utf8ValidateSlice(bytes)) null else bytes;
}

fn queueWindow(a: anytype, window: session_list.ArchivedWindow, page: *ArchivedPage) void {
    const limit: u64 = @as(u64, window.rows) + 1 - page.kept;
    page.stepped = 0;
    page.bound = page.key orelse switch (window.cursor) {
        .head => std.math.maxInt(i64),
        .tail => 0,
        .below, .above => |key| key,
    };
    page.decoded.archive_seq = .of(@max(page.bound, 1));
    page.decoded.before_preview = false;
    switch (window.cursor) {
        .head, .below => a.readEach(archived_newest_page, .{ .below = page.bound, .limit = limit }, limit, page),
        .tail, .above => a.readEach(archived_oldest_page, .{ .above = page.bound, .limit = limit }, limit, page),
    }
}

fn settleWindow(a: anytype, window: session_list.ArchivedWindow, page: *ArchivedPage) !bool {
    if (page.failure) |err| return err;
    const size: usize = window.rows;
    const exhausted = page.stepped < size + 1 - page.kept;
    const newest = window.cursor == .head or window.cursor == .below;
    page.kept = page.count;
    if (!exhausted and page.count <= size) {
        if (if (newest) page.last_key >= page.bound else page.last_key <= page.bound) return error.CorruptStore;
        page.key = page.last_key;
        queueWindow(a, window, page);
        return true;
    }
    const more = page.count > size;
    page.count = @min(page.count, size);
    page.more_below = if (newest) more else window.cursor == .above;
    page.more_above = if (newest) window.cursor == .below else more;
    if (!newest) std.mem.reverse(ArchivedRow, page.held());
    for (page.held(), page.shown[0..page.count]) |*row, *shown| {
        const first = listedFirst(row);
        const readable = if (first) |found| found.content == .value else false;
        shown.* = .{
            .reference = row.session_ref.slice(),
            .archive_seq = row.archive_seq.get(),
            .stopped_at = row.stopped_at.?.get(),
            .label = if (row.label) |*label| label.slice() else null,
            .first = first,
            .first_prefix = if (!readable) null else firstPrefix(if (row.first_prefix) |*prefix| prefix else null),
        };
    }
    return false;
}

fn visitWindow(version: change_ring.Token, page: *const ArchivedPage, visitor: anytype) !void {
    try visitor.head();
    for (page.shown[0..page.count]) |*row| try visitor.archivedRow(row);
    var token: [change_ring.Token.max_bytes]u8 = undefined;
    const since = version.format(&token);
    try visitor.tail(.{ .window = .{
        .since = since,
        .first = page.edges().first,
        .last = page.edges().last,
        .more_above = page.more_above,
        .more_below = page.more_below,
    } });
}

pub const Scratch = struct {
    list: ListScratch = undefined,
    archived: ArchivedPage = .{},
    page: ListPage = .{},
    changed: [change_ring.capacity]change_ring.Id = undefined,
    list_rows: ListRows = .{},
    work_rows: ListWorks = .{},
    subtree: SubtreeFold = .{},
};

pub const Reading = struct {
    request: *const session_list.ListSessions,
    scratch: *Scratch,
    version: change_ring.Token = undefined,
    mode: session_list.ListSessions.Read = undefined,
    workspace: workspace_key.Result = null,
    candidates: ChangedCandidates = .{},
    changed_refs: []const Id = &.{},
    now: u64 = undefined,
    kept: usize = 0,
    seen: usize = 0,
    pub const Stage = enum { window, workspace, candidates, page, rows };

    pub fn deinit(self: *Reading) void {
        self.candidates.ids.deinit(std.heap.c_allocator);
        self.candidates.ids = .empty;
    }

    pub fn step(self: *Reading, a: anytype, db: anytype, ran: ?Stage) !?Stage {
        const scratch = self.scratch;
        const request = self.request;
        const stage = ran orelse {
            self.version = .{ .instance = db.instance, .generation = db.commitGeneration() };
            self.mode = request.read(self.version.instance, self.version.generation);
            switch (self.mode) {
                .window => |window| {
                    scratch.archived.reset();
                    queueWindow(a, window, &scratch.archived);
                    return .window;
                },
                .changed => {
                    if (request.workspace) |*scope| {
                        a.read(workspace_key, .{ .digest = store_core.workspaceDigest(scope.slice()), .workspace = scope.slice() }, &self.workspace);
                        return .workspace;
                    }
                    return self.changed(a, db, null);
                },
                .all => return self.full(a),
            }
        };
        switch (stage) {
            .window => {
                return if (try settleWindow(a, self.mode.window, &scratch.archived)) .window else null;
            },
            .workspace => return self.changed(a, db, if (self.workspace) |row| row.workspace_key.get() else 0),
            .candidates => {
                if (self.candidates.failure) |err| return err;
                if (self.candidates.ids.count() > delta_limit) return self.full(a);
                self.settleCandidates();
            },
            .page => {
                if (scratch.page.maximum.row == null) return error.SessionReadFailed;
                if (scratch.page.count == self.kept and scratch.page.more) {
                    self.queuePage(a, scratch.page.last);
                    return .page;
                }
            },
            .rows => {
                if (scratch.work_rows.slots.failure) |err| return err;
                if (scratch.subtree.failure) |err| return err;
                if (scratch.list_rows.slots.failure) |err| return err;
                if (!self.settleRows() and self.mode == .changed) {
                    self.kept = 0;
                    self.seen = 0;
                    return self.full(a);
                }
                const page = &scratch.page;
                if (self.kept == page.refs.len) return null;
                if (self.mode != .changed) {
                    if (!page.more) return null;
                    self.queuePage(a, page.last);
                    return .page;
                }
                if (self.seen == self.changed_refs.len) return null;
            },
        }
        return self.rows(a, db);
    }

    fn full(self: *Reading, a: anytype) Stage {
        self.deinit();
        self.mode = .all;
        const request = self.request;
        const page = &self.scratch.page;
        page.* = .{};
        if (request.after == 0) a.readEach(list_ceiling, .{}, 1, &page.maximum) else page.maximum.row = .{ .ceiling = request.ceiling };
        self.queuePage(a, request.after);
        return .page;
    }

    fn queuePage(self: *Reading, a: anytype, after: u64) void {
        const request = self.request;
        const bound: u64 = if (request.after == 0) std.math.maxInt(i64) else request.ceiling;
        const page = &self.scratch.page;
        page.turn(after);
        if (request.workspace) |*workspace|
            a.readEach(workspace_list_page, .{ .after = after, .ceiling = bound, .digest = store_core.workspaceDigest(workspace.slice()), .workspace = workspace.slice(), .archive = request.archive }, list_limit, page)
        else
            a.readEach(list_page, .{ .after = after, .ceiling = bound, .archive = request.archive }, list_limit, page);
    }

    fn changed(self: *Reading, a: anytype, db: anytype, workspace: ?u64) !?Stage {
        const request = self.request;
        const since = self.mode.changed.since;
        const through = self.mode.changed.through;
        const copied = capture: {
            const changes = db.lockChanges();
            defer db.unlockChanges();
            break :capture changes.copyChanged(since, through, workspace, &self.scratch.changed);
        } orelse return self.full(a);
        if (copied.len == 0) return self.rows(a, db);
        const candidates = &self.candidates;
        try candidates.ids.ensureTotalCapacity(std.heap.c_allocator, delta_limit + 1);
        var count: usize = 0;
        for (copied) |seed| {
            if (candidates.ids.getOrPutAssumeCapacity(seed).found_existing) continue;
            if (count == delta_limit) return self.full(a);
            copied[count] = seed;
            count += 1;
        }
        const scope: ?[]const u8 = if (request.workspace) |*workspace_scope| workspace_scope.slice() else null;
        var first: usize = 0;
        while (first < count) : (first += session_list.session_list_page_size) {
            const batch = copied[first..@min(count, first + session_list.session_list_page_size)];
            a.readEach(changed_ancestors, try changedAncestorArgs(batch, scope, request.archive), std.math.maxInt(u64), candidates);
        }
        return .candidates;
    }

    fn settleCandidates(self: *Reading) void {
        const sorted = self.scratch.changed[0..self.candidates.ids.count()];
        var keys = self.candidates.ids.keyIterator();
        for (sorted) |*ref| ref.* = keys.next().?.*;
        std.mem.sortUnstable(Id, sorted, {}, ChangedCandidates.less);
        const start = if (self.request.changed) |cursor| std.sort.upperBound(Id, sorted, cursor.after_reference, idOrder) else 0;
        self.changed_refs = sorted[start..];
        self.deinit();
    }

    fn rows(self: *Reading, a: anytype, db: anytype) !?Stage {
        const request = self.request;
        const scratch = self.scratch;
        const page = &scratch.page;
        if (self.mode == .changed) {
            const taken = @min(self.changed_refs.len - self.seen, page.refs.len - self.kept);
            @memcpy(page.refs[self.kept..][0..taken], self.changed_refs[self.seen..][0..taken]);
            self.seen += taken;
            page.count = self.kept + taken;
        }
        const references = page.refs[self.kept..page.count];
        const now_ms = try store_core.readUnixMilliseconds(db.io);
        const list = &scratch.list;
        const works = list.works[self.kept..page.count];
        const now = std.math.cast(u64, now_ms) orelse return error.IntegerOutOfRange;
        self.now = now;
        const rollups = list.rollups[self.kept..page.count];
        @memset(rollups, .{});
        const subtree = &scratch.subtree;
        subtree.roots = references;
        subtree.totals = rollups;
        subtree.now_ms = now;
        subtree.failure = null;
        if (references.len != 0) {
            const args = try subtreeArgs(request, references);
            a.readEach(descendant_work, args, std.math.maxInt(u64), subtree);
        }
        for (references, works) |*reference, *work| work.* = .{ .session = reference };
        try scratch.work_rows.queue(a, works);
        try scratch.list_rows.queue(a, references, self.kept);
        return if (references.len == 0) null else .rows;
    }

    noinline fn settleRows(self: *Reading) bool {
        const list = &self.scratch.list;
        const page = &self.scratch.page;
        const rows_read = &self.scratch.list_rows;
        const from = self.kept;
        const all = page.count;
        for (from..all) |at| {
            if (!rows_read.readable[at - from] or !self.scratch.work_rows.readable[at - from]) continue;
            if (self.request.workspace) |*scope| if (!rows_read.rows[at].workspace.eql(scope.slice())) continue;
            const kept = self.kept;
            page.refs[kept] = page.refs[at];
            list.works[kept] = list.works[at];
            list.rollups[kept] = list.rollups[at];
            rows_read.rows[kept] = rows_read.rows[at];
            list.shown[kept] = rowValues(&page.refs[kept], &list.works[kept], &list.rollups[kept], self.now, &rows_read.rows[kept], &list.names[kept]) catch continue;
            list.shown[kept].read_version = self.version;
            self.kept += 1;
        }
        page.count = self.kept;
        return self.kept == all;
    }

    pub fn visit(self: *Reading, visitor: anytype) !void {
        if (self.mode == .window) return visitWindow(self.version, &self.scratch.archived, visitor);
        try visitor.head();
        const page = &self.scratch.page;
        const references = page.refs[0..page.count];
        for (self.scratch.list.shown[0..references.len]) |*row| try visitor.row(row);
        var token: [change_ring.Token.max_bytes]u8 = undefined;
        if (self.mode == .changed) {
            const through = self.mode.changed.through;
            const next = (change_ring.Token{ .instance = self.version.instance, .generation = through }).format(&token);
            return visitor.tail(if (self.seen < self.changed_refs.len) .{ .changed = .{ .since = next, .through = through, .after_reference = &self.changed_refs[self.seen - 1] } } else .{ .last = .{ .delta = .changed, .since = next } });
        }
        const since = self.version.format(&token);
        try visitor.tail(if (page.more) .{ .full = .{ .since = since, .after = page.last, .ceiling = page.maximum.row.?.ceiling } } else .{ .last = .{ .delta = .full, .since = since } });
    }
};

pub fn readSessionList(a: anytype, request: *const session_list.ListSessions, scratch: *Scratch, visitor: anytype) !void {
    var read: Reading = .{ .request = request, .scratch = scratch };
    defer read.deinit();
    var ran: ?Reading.Stage = null;
    while (try read.step(a, a.lane.host, ran)) |stage| {
        switch (stage) {
            .rows, .candidates => try runList(a),
            else => try store_access.runAs(a, error.SessionReadFailed),
        }
        ran = stage;
    }
    try read.visit(visitor);
}

pub const delta_limit = 256;

pub const changed_ancestors_source = "WITH RECURSIVE ancestors(origin,session_ref,creator_ref,depth) AS (" ++
    "SELECT seed.session_ref,session.session_ref,session.creator_ref,1 FROM session JOIN session seed ON seed.creator_ref=session.session_ref " ++
    "WHERE seed.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8) AND (?9 IS NULL OR session.workspace=?9)" ++ archive_membership.filterSql("session", "?10") ++
    " UNION ALL SELECT child.origin,session.session_ref,session.creator_ref,child.depth+1 FROM session JOIN ancestors child ON child.creator_ref=session.session_ref " ++
    "WHERE child.depth<" ++ std.fmt.comptimePrint("{d}", .{delta_limit}) ++ " AND (?9 IS NULL OR session.workspace=?9)" ++ archive_membership.filterSql("session", "?10") ++ ") " ++
    "SELECT seen.session_ref,NOT EXISTS (SELECT 1 FROM ancestors tail WHERE tail.origin=seen.origin AND (tail.creator_ref IS NULL OR NOT EXISTS " ++
    "(SELECT 1 FROM ancestors parent WHERE parent.origin=tail.origin AND parent.session_ref=tail.creator_ref))) AS cycle FROM ancestors seen";
const changed_ancestors = rsql.Read(.{
    .sql = changed_ancestors_source,
    .Args = struct {
        seed0: Bounded(change_ring.id_bytes),
        seed1: Bounded(change_ring.id_bytes),
        seed2: Bounded(change_ring.id_bytes),
        seed3: Bounded(change_ring.id_bytes),
        seed4: Bounded(change_ring.id_bytes),
        seed5: Bounded(change_ring.id_bytes),
        seed6: Bounded(change_ring.id_bytes),
        seed7: Bounded(change_ring.id_bytes),
        workspace: ?[]const u8,
        archive: session_archive.Filter,
    },
    .Row = struct { session_ref: SessionText, cycle: bool },
    .cardinality = .each,
    .compound = true,
});

fn changedAncestorArgs(seeds: []const change_ring.Id, workspace: ?[]const u8, archive: session_archive.Filter) !changed_ancestors.Args {
    const slots = try page_slots.refSlots(seeds);
    return .{
        .seed0 = slots[0],
        .seed1 = slots[1],
        .seed2 = slots[2],
        .seed3 = slots[3],
        .seed4 = slots[4],
        .seed5 = slots[5],
        .seed6 = slots[6],
        .seed7 = slots[7],
        .workspace = workspace,
        .archive = archive,
    };
}

const Id = change_ring.Id;

fn idOrder(after: Id, ref: Id) std.math.Order {
    return std.mem.order(u8, &after, &ref);
}

const ChangedCandidates = struct {
    ids: std.AutoHashMapUnmanaged(Id, void) = .empty,
    failure: ?error{CorruptStore} = null,

    pub fn visit(self: *ChangedCandidates, row: *const changed_ancestors.Row) bool {
        const ref = row.session_ref.slice();
        if (ref.len != change_ring.id_bytes or row.cycle) {
            self.failure = error.CorruptStore;
            return false;
        }
        if (self.ids.count() <= delta_limit) self.ids.putAssumeCapacity(ref[0..change_ring.id_bytes].*, {});
        return self.ids.count() <= delta_limit;
    }

    fn less(_: void, left: Id, right: Id) bool {
        return std.mem.order(u8, &left, &right) == .lt;
    }
};

fn clockColumnsSql(comptime session: []const u8) []const u8 {
    const latest_turn = "(SELECT turn_id FROM turn @index(turn_session_latest) WHERE session_ref=" ++ session ++ " ORDER BY session_ref,turn_id DESC LIMIT 1)";
    return "(SELECT COALESCE((SELECT e.recorded_at FROM conversation_entry e WHERE e.source_admission_id=t.first_admission_id AND e.entry_kind=1)," ++
        "CASE WHEN m.retry_turn_id IS NOT NULL OR (m.turn_id IS NULL AND (SELECT o.purpose FROM model_call o @index(model_call_turn_history) WHERE o.turn_id=t.turn_id ORDER BY o.operation_id DESC LIMIT 1)=1) THEN m.admitted_at END) " ++
        "FROM turn t JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE t.turn_id=" ++ latest_turn ++ ") AS clock_started_at," ++
        "(SELECT max(o.resolved_at) FROM model_call o @index(model_call_turn_history) JOIN turn t ON t.turn_id=o.turn_id " ++
        "WHERE t.turn_id=" ++ latest_turn ++ " " ++
        "AND (SELECT 1 FROM action_operation a @mysql_unique(parent_operation_id) WHERE a.parent_operation_id=o.operation_id AND a.approval_position IS NOT NULL LIMIT 1) IS NOT NULL) AS clock_approval_entered_at," ++
        "(SELECT max((SELECT max(COALESCE(a.decided_at,nullif(a.resolved_at,0))) FROM action_operation a @mysql_unique(parent_operation_id) " ++
        "WHERE a.parent_operation_id=o.operation_id AND a.approval_position IS NOT NULL)) FROM model_call o @index(model_call_turn_history) " ++
        "WHERE o.turn_id=" ++ latest_turn ++ " " ++
        "AND (SELECT 1 FROM action_operation pending @mysql_unique(parent_operation_id) WHERE pending.parent_operation_id=o.operation_id " ++
        "AND pending.approval_position IS NOT NULL AND pending.authorized=0 AND pending.resolution_code IS NULL LIMIT 1) IS NULL) AS clock_approval_left_at";
}

pub const descendant_work_source = descendantWorkSource();
fn descendantWorkSource() []const u8 {
    return "WITH RECURSIVE descendants(origin,root_creator,session_ref,workspace_digest,workspace) AS (" ++
        "SELECT session.session_ref,session.creator_ref,session.session_ref,session.workspace_digest,session.workspace FROM session " ++
        "WHERE session.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8) AND (?9 IS NULL OR (session.workspace_digest=?10 AND session.workspace=?9))" ++ archive_membership.filterSql("session", "?11") ++
        " UNION SELECT parent.origin,parent.root_creator,session.session_ref,session.workspace_digest,session.workspace FROM descendants parent CROSS JOIN session @index(session_creator) " ++
        "ON session.creator_ref=parent.session_ref AND session.workspace_digest=parent.workspace_digest AND session.workspace=parent.workspace " ++
        "WHERE 1=1" ++ archive_membership.filterSql("session", "?11") ++ ") " ++
        "SELECT member.origin,work_session.session_ref,work_session.created_at," ++
        "work_session.parent_ref AS own_parent,work_session.workspace AS own_workspace,work_session.provider AS own_provider,work_session.model AS own_model,work_session.label AS own_label," ++
        "work_session.permission_mode AS own_permission_mode,work_session.revision AS own_revision,work_session.archive_seq AS own_archive_seq," ++ requiredSql("work_session", "own_") ++ "," ++ clockColumnsSql("work_session.session_ref") ++
        ",(member.root_creator IS NOT NULL AND member.session_ref=member.root_creator) AS cycle," ++
        report_domain.workColumns() ++ " " ++
        "FROM descendants member CROSS JOIN session work_session ON work_session.session_ref=member.session_ref " ++
        report_domain.work_joins ++ "WHERE member.session_ref<>member.origin";
}
const DescendantRow = report_domain.WithWork(struct {
    origin: SessionText,
    session_ref: SessionText,
    created_at: rsql.Positive,
    own_parent: ?Bounded(session_id.bytes),
    own_workspace: Bounded(workspace_path.max_bytes),
    own_provider: connection.Name,
    own_model: Bounded(model_capability.max_model_bytes),
    own_label: ?Bounded(tool_presentation.max_label_bytes),
    own_permission_mode: u8,
    own_revision: rsql.Positive,
    own_archive_seq: ?rsql.Positive,
    own_tools: ?Bounded(tool_set.max_names_bytes),
    own_next_position: rsql.Positive,
    own_pin_order: ?rsql.Positive,
    own_from_person_at: ?rsql.Positive,
    clock_started_at: ?rsql.Positive,
    clock_approval_entered_at: ?rsql.Positive,
    clock_approval_left_at: ?rsql.Positive,
    cycle: bool,
});
pub const descendant_work = rsql.Read(.{
    .sql = descendant_work_source,
    .Args = struct {
        root0: Bounded(change_ring.id_bytes),
        root1: Bounded(change_ring.id_bytes),
        root2: Bounded(change_ring.id_bytes),
        root3: Bounded(change_ring.id_bytes),
        root4: Bounded(change_ring.id_bytes),
        root5: Bounded(change_ring.id_bytes),
        root6: Bounded(change_ring.id_bytes),
        root7: Bounded(change_ring.id_bytes),
        workspace: ?[]const u8,
        digest: ?[32]u8,
        archive: session_archive.Filter,
    },
    .Row = DescendantRow,
    .cardinality = .each,
    .compound = true,
});

fn subtreeArgs(request: *const session_list.ListSessions, roots: []const change_ring.Id) !descendant_work.Args {
    const slots = try page_slots.refSlots(roots);
    return .{
        .root0 = slots[0],
        .root1 = slots[1],
        .root2 = slots[2],
        .root3 = slots[3],
        .root4 = slots[4],
        .root5 = slots[5],
        .root6 = slots[6],
        .root7 = slots[7],
        .workspace = if (request.workspace) |*scope| scope.slice() else null,
        .digest = if (request.workspace) |*scope| store_core.workspaceDigest(scope.slice()) else null,
        .archive = request.archive,
    };
}

const Rollup = struct {
    subtree_state_change_at: u64 = 0,
    descendant_count: u64 = 0,
    descendant_needs_you_count: u64 = 0,
};

const SubtreeFold = struct {
    decoded: descendant_work.Row = undefined,
    work: WorkRead = undefined,
    roots: []const change_ring.Id = &.{},
    totals: []Rollup = &.{},
    now_ms: u64 = 0,
    names: [tool_name.max_tools][]const u8 = undefined,
    failure: ?error{CorruptStore} = null,

    pub fn visit(self: *SubtreeFold, row: *const descendant_work.Row) bool {
        self.fold(row) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    fn fold(self: *SubtreeFold, row: *const descendant_work.Row) error{CorruptStore}!void {
        if (row.origin.slice().len != change_ring.id_bytes or row.session_ref.slice().len != change_ring.id_bytes or row.cycle) return error.CorruptStore;
        var index: usize = 0;
        while (index < self.roots.len and !std.mem.eql(u8, row.origin.slice(), &self.roots[index])) : (index += 1) {}
        if (index == self.roots.len) return error.CorruptStore;
        self.count(row, &self.totals[index]) catch {};
    }

    pub fn unreadable(_: *SubtreeFold) bool {
        return true;
    }

    fn count(self: *SubtreeFold, row: *const descendant_work.Row, total: *Rollup) !void {
        _ = try configuration_domain.permissionMode(row.own_permission_mode);
        _ = try report_domain.sortedToolNames(if (row.own_tools) |*tools| tools.slice() else null, &self.names);
        if (!session_list.validLink(if (row.own_parent) |*parent| parent.slice() else null, row.session_ref.slice())) return error.CorruptStore;
        const label = saved_label.labelWords(row.own_label);
        if (!session_list.validSettings(row.own_workspace.slice(), row.own_model.slice(), if (label) |*words| words.slice() else null)) return error.CorruptStore;
        self.work = .{ .session = row.session_ref.slice() };
        try self.work.decode(row);
        const work = try self.work.work(row.created_at.get(), self.now_ms);
        const changed_at = try stateChangeAt(.of(row), &self.work, work);
        const members = std.math.add(u64, total.descendant_count, 1) catch return error.CorruptStore;
        total.subtree_state_change_at = @max(total.subtree_state_change_at, changed_at);
        total.descendant_count = members;
        if (session_work.standing(work.state, work.actions.decide != null) == .needs_you) total.descendant_needs_you_count += 1;
    }
};

fn requiredSql(comptime session: []const u8, comptime prefix: []const u8) []const u8 {
    return tool_set.currentNamesSql(session, false) ++ " AS " ++ prefix ++ "tools," ++
        "coalesce((SELECT state.next_position FROM session_state state WHERE state.session_ref=" ++ session ++ ".session_ref)," ++
        "(SELECT max(entry.session_position) FROM conversation_entry entry WHERE entry.session_ref=" ++ session ++ ".session_ref)+1,1) AS " ++ prefix ++ "next_position," ++
        "(SELECT pin_command.command_seq FROM command pin_command WHERE pin_command.command_key=" ++ session ++ ".pin_command_key) AS " ++ prefix ++ "pin_order," ++
        "(" ++ report_domain.personMessageSql(session ++ ".session_ref") ++ ") AS " ++ prefix ++ "from_person_at";
}

const settings_columns = "session.session_ref,session.archive_seq,session.parent_ref,session.creator_ref,session.workspace,session.provider,session.model,session.permission_mode,session.label,session.created_at,session.revision," ++ requiredSql("session", "") ++ "," ++
    archive_membership.stateSql("session") ++ " AS archive_state," ++
    "awaiting.action_id AS first_awaiting_action," ++ clockColumnsSql("session.session_ref") ++ ",";

const awaiting_join = " LEFT JOIN action_operation awaiting ON awaiting.action_id=(" ++ report_domain.firstApprovalSql("session.session_ref") ++ ") ";

pub const list_rows_source = "SELECT " ++ settings_columns ++ before_preview ++ report_domain.first_pick_columns ++ " FROM session" ++ report_domain.first_admission_join ++
    report_domain.first_pick_content_join ++ awaiting_join ++ " WHERE session.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8)";

pub const list_rows = rsql.Read(.{
    .sql = page_slots.statement(list_rows_source),
    .Args = page_slots.Args,
    .Row = ListRow,
    .cardinality = .each,
});

const ListRow = struct {
    session_ref: SessionText,
    archive_seq: ?rsql.Positive,
    parent_ref: ?Bounded(session_id.bytes),
    creator_ref: ?Bounded(session_id.bytes),
    workspace: Bounded(workspace_path.max_bytes),
    provider: connection.Name,
    model: Bounded(model_capability.max_model_bytes),
    permission_mode: u8,
    label: ?Bounded(tool_presentation.max_label_bytes),
    created_at: rsql.Positive,
    revision: rsql.Positive,
    tools: ?Bounded(tool_set.max_names_bytes),
    next_position: rsql.Positive,
    pin_order: ?rsql.Positive,
    from_person_at: ?rsql.Positive,
    archive_state: session_archive.State,
    first_awaiting_action: ?rsql.Positive,
    clock_started_at: ?rsql.Positive,
    clock_approval_entered_at: ?rsql.Positive,
    clock_approval_left_at: ?rsql.Positive,
    before_preview: bool,
    first_admission: ?rsql.Positive,
    first_position: ?rsql.Positive,
    first_admitted_at: ?rsql.Positive,
    first_sender: ?SessionText,
    first_content_ref: ?rsql.Positive,
    first_content_length: ?u64,
    first_content_digest: ?[32]u8,
    first_content_private: ?bool,
    first_content_form: ?u8,
};

const ListScratch = struct {
    works: [session_list.session_list_page_size]WorkRead,
    shown: [session_list.session_list_page_size]session_list.Row,
    names: [session_list.session_list_page_size][tool_name.max_tools][]const u8,
    rollups: [session_list.session_list_page_size]Rollup,
};

const ListRows = struct {
    decoded: list_rows.Row = undefined,
    rows: [session_list.session_list_page_size]ListRow = undefined,
    into: []ListRow = &.{},
    slots: page_slots.PageSlots(error{CorruptStore}) = .{},
    readable: [session_list.session_list_page_size]bool = undefined,

    fn queue(rows: *ListRows, a: anytype, references: []const change_ring.Id, from: usize) error{CorruptStore}!void {
        rows.into = rows.rows[from..];
        rows.readable = @splat(false);
        rows.decoded.before_preview = false;
        try rows.slots.bind(null, references);
        if (rows.slots.args()) |args| a.readEach(list_rows, args, std.math.maxInt(u64), rows);
    }

    pub fn visit(rows: *ListRows, row: *const list_rows.Row) bool {
        const slot = rows.slots.slotOf(row.session_ref.slice()) catch |err| return rows.slots.keep(err);
        const kept = &rows.into[slot];
        kept.* = row.*;
        rows.readable[slot] = true;
        rows.decoded.before_preview = false;
        return true;
    }

    pub fn unreadable(rows: *ListRows) bool {
        return if (withoutPreview(&rows.decoded)) rows.visit(&rows.decoded) else true;
    }
};

const list_work_rows = rsql.Read(.{
    .sql = page_slots.statement(report_domain.work_rows_source),
    .Args = page_slots.Args,
    .Row = report_domain.work_rows.Row,
    .cardinality = .each,
});

const ListWorks = struct {
    decoded: list_work_rows.Row = undefined,
    reads: []WorkRead = &.{},
    slots: page_slots.PageSlots(error{CorruptStore}) = .{},
    readable: [session_list.session_list_page_size]bool = undefined,

    fn queue(rows: *ListWorks, a: anytype, reads: []WorkRead) error{CorruptStore}!void {
        rows.reads = reads;
        rows.readable = @splat(false);
        try rows.slots.bind("session", reads);
        if (rows.slots.args()) |args| a.readEach(list_work_rows, args, std.math.maxInt(u64), rows);
    }

    pub fn visit(rows: *ListWorks, row: *const list_work_rows.Row) bool {
        const slot = rows.slots.slotOf(row.work_ref.slice()) catch |err| return rows.slots.keep(err);
        rows.readable[slot] = if (rows.reads[slot].decode(row)) true else |_| false;
        return true;
    }

    pub fn unreadable(_: *ListWorks) bool {
        return true;
    }
};

const ClockFacts = struct {
    created_at: u64,
    started_at: ?u64,
    approval_entered_at: ?u64,
    approval_left_at: ?u64,

    fn of(row: anytype) ClockFacts {
        return .{
            .created_at = row.created_at.get(),
            .started_at = if (row.clock_started_at) |value| value.get() else null,
            .approval_entered_at = if (row.clock_approval_entered_at) |value| value.get() else null,
            .approval_left_at = if (row.clock_approval_left_at) |value| value.get() else null,
        };
    }
};

fn stateChangeAt(facts: ClockFacts, read: *const WorkRead, work: @import("../../session_work.zig").Work) !u64 {
    const inputs = read.inputs;
    var clock = facts.created_at;
    if (inputs.latest) |latest| {
        clock = @max(clock, (facts.started_at orelse return error.CorruptStore));
        if (latest.terminal) |terminal| clock = @max(clock, terminal.at);
        if (latest.stopped_at) |stopped| clock = @max(clock, stopped);
        if (latest.terminal != null and work.state == .pending) clock = @max(clock, work.state.since());
    } else if (inputs.oldest_pending) |pending| clock = @max(clock, pending.at);
    if (inputs.excluded) |excluded| clock = @max(clock, excluded.stop_at);
    if (work.state == .working and (inputs.latest == null or inputs.latest.?.terminal != null)) {
        if (inputs.owed_since) |owed| clock = @max(clock, owed);
    }
    if (facts.approval_entered_at) |entered| clock = @max(clock, entered);
    if (facts.approval_left_at) |left| clock = @max(clock, left);
    return clock;
}

fn rowValues(reference: *const change_ring.Id, read: *const WorkRead, rollup: *const Rollup, now_ms: u64, row: *ListRow, sorted: *[tool_name.max_tools][]const u8) !session_list.Row {
    if (!std.mem.eql(u8, row.session_ref.slice(), reference)) return error.CorruptStore;
    const names = try report_domain.sortedToolNames(if (row.tools) |*tools| tools.slice() else null, sorted);
    row.label = saved_label.labelWords(row.label);
    const work = try read.work(row.created_at.get(), now_ms);
    if ((if (row.first_awaiting_action) |id| id.get() else null) != work.first_action) return error.CorruptStore;
    const permission_mode = try configuration_domain.permissionMode(row.permission_mode);
    const end = row.next_position.get() - 1;
    var first_message = listedFirst(row);
    if (first_message) |first| {
        if (first.position > end or (first.sender == null and row.from_person_at == null)) first_message = unreadable_first;
    }
    const clock = try stateChangeAt(.of(row), read, work);
    const values: session_list.Row = .{
        .archive_state = row.archive_state,
        .pin_order = if (row.pin_order) |rank| rank.get() else null,
        .reference = row.session_ref.slice(),
        .archive_seq = if (row.archive_seq) |key| key.get() else null,
        .parent = if (row.parent_ref) |*parent| parent.slice() else null,
        .creator = if (row.creator_ref) |*creator| creator.slice() else null,
        .workspace = row.workspace.slice(),
        .provider = row.provider,
        .model = row.model.slice(),
        .tools = names,
        .permission_mode = permission_mode,
        .label = if (row.label) |*label| label.slice() else null,
        .created_at = row.created_at.get(),
        .state_change_at = clock,
        .subtree_state_change_at = @max(clock, rollup.subtree_state_change_at),
        .descendant_count = rollup.descendant_count,
        .descendant_needs_you_count = rollup.descendant_needs_you_count,
        .revision = row.revision.get(),
        .end = end,
        .first_message = first_message,
        .work = work,
        .peers = .{ .from_person_at = if (row.from_person_at) |at| at.get() else null },
    };
    if (!session_list.validRow(values, values.reference, values.parent, values.creator, values.label, values.model, values.workspace)) return error.CorruptStore;
    return values;
}
