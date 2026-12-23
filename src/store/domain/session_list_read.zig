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
    .{ live_active_page, error.SessionReadFailed },
    .{ live_turn_page, error.SessionReadFailed },
    .{ live_action_page, error.SessionReadFailed },
    .{ workspace_list_page, error.SessionReadFailed },
    .{ workspace_key, error.SessionReadFailed },
    .{ list_rows, error.SessionReadFailed },
    .{ changed_ancestors, error.SessionReadFailed },
    .{ descendant_work, error.SessionReadFailed },
    .{ list_work_rows, error.TurnReadFailed },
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

const list_page = rsql.Read(.{
    .sql = "SELECT created_seq,session_ref FROM session WHERE created_seq>?1 AND created_seq<=?2" ++ archive_membership.filterSql("session", "?3") ++ " ORDER BY created_seq LIMIT " ++ std.fmt.comptimePrint("{d}", .{list_limit}),
    .Args = struct { after: u64, ceiling: u64, archive: session_archive.Filter },
    .Row = ListPage.Row,
    .cardinality = .each,
});

// MySQL: a UNION inside an IN list makes it scan session; one candidate set in the IN list is a seek.
fn livePageSql(comptime candidate: []const u8) []const u8 {
    return "SELECT s.created_seq,s.session_ref FROM session s WHERE s.session_ref IN (" ++ candidate ++ ") " ++
        "AND s.archive_seq IS NOT NULL AND s.created_seq>?1 AND s.created_seq<=?2 AND (" ++ archive_membership.stateSql("s") ++ ")='archiving' " ++
        "ORDER BY s.created_seq LIMIT " ++ std.fmt.comptimePrint("{d}", .{list_limit});
}

pub const live_active_page = rsql.Read(.{
    .sql = "SELECT created_seq,session_ref FROM session @index(session_tab) WHERE archive_seq IS NULL AND created_seq>?1 AND created_seq<=?2 ORDER BY created_seq LIMIT " ++ std.fmt.comptimePrint("{d}", .{list_limit}),
    .Args = struct { after: u64, ceiling: u64 },
    .Row = ListPage.Row,
    .cardinality = .each,
});

pub const live_turn_source = livePageSql(archive_membership.turn_candidates_sql);
pub const live_action_source = livePageSql(archive_membership.unaccepted_action_candidates_sql);

pub const live_turn_page = rsql.Read(.{
    .sql = live_turn_source,
    .Args = struct { after: u64, ceiling: u64 },
    .Row = ListPage.Row,
    .cardinality = .each,
});

pub const live_action_page = rsql.Read(.{
    .sql = live_action_source,
    .Args = struct { after: u64, ceiling: u64 },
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

const LiveCandidates = struct {
    refs: [list_limit]change_ring.Id = undefined,
    seqs: [list_limit]u64 = undefined,
    count: usize = 0,
    failure: ?error{CorruptStore} = null,

    pub fn visit(self: *LiveCandidates, row: *const ListPage.Row) bool {
        if (self.count == list_limit) return false;
        const ref = row.session_ref.slice();
        if (ref.len != change_ring.id_bytes) {
            self.failure = error.CorruptStore;
            return false;
        }
        self.refs[self.count] = ref[0..change_ring.id_bytes].*;
        self.seqs[self.count] = row.created_seq.get();
        self.count += 1;
        return true;
    }
};

const LivePages = struct {
    active: LiveCandidates = .{},
    turn: LiveCandidates = .{},
    action: LiveCandidates = .{},
};

fn mergeLive(live: *const LivePages, page: *ListPage) !void {
    if (live.active.failure) |err| return err;
    if (live.turn.failure) |err| return err;
    if (live.action.failure) |err| return err;
    const lists = [_]*const LiveCandidates{ &live.active, &live.turn, &live.action };
    var cursor = [_]usize{ 0, 0, 0 };
    while (true) {
        var chosen: ?usize = null;
        for (lists, 0..) |list, index| {
            if (cursor[index] == list.count) continue;
            if (chosen == null or list.seqs[cursor[index]] < lists[chosen.?].seqs[cursor[chosen.?]]) chosen = index;
        }
        const index = chosen orelse break;
        const seq = lists[index].seqs[cursor[index]];
        if (!(page.count > 0 and seq == page.last)) {
            const slot = page.nextSlot(seq) orelse break;
            slot.* = lists[index].refs[cursor[index]];
            page.last = seq;
            page.count += 1;
        }
        cursor[index] += 1;
    }
}

const ListPage = struct {
    const Row = struct { created_seq: rsql.Positive, session_ref: SessionText };

    refs: [session_list.session_list_page_size]change_ring.Id = undefined,
    count: usize = 0,
    last: u64 = 0,
    more: bool = false,
    failure: ?error{CorruptStore} = null,
    maximum: reads_domain.First(list_ceiling.Row) = .{},

    fn nextSlot(page: *ListPage, seq: u64) ?*change_ring.Id {
        const maximum = page.maximum.row orelse return null;
        if (seq > maximum.ceiling) return null;
        if (page.count < page.refs.len) return &page.refs[page.count];
        page.more = true;
        return null;
    }

    pub fn visit(page: *ListPage, row: *const Row) bool {
        const slot = page.nextSlot(row.created_seq.get()) orelse return false;
        const ref = row.session_ref.slice();
        if (ref.len != change_ring.id_bytes) {
            page.failure = error.CorruptStore;
            return false;
        }
        slot.* = ref[0..change_ring.id_bytes].*;
        page.last = row.created_seq.get();
        page.count += 1;
        return true;
    }
};

test "the first list page ignores later publications before deciding whether there is another page" {
    const width = session_list.session_list_page_size;
    var page: ListPage = .{ .maximum = .{ .row = .{ .ceiling = width } } };
    var merged = page;
    var live: LivePages = .{};
    for (1..width + 2) |seq| {
        const row: ListPage.Row = .{ .created_seq = .of(seq), .session_ref = try .from("d8mv7p") };
        try std.testing.expectEqual(seq <= width, page.visit(&row));
        try std.testing.expect(live.active.visit(&row));
    }
    try mergeLive(&live, &merged);
    for ([_]*const ListPage{ &page, &merged }) |result| {
        try std.testing.expectEqual(width, result.count);
        try std.testing.expectEqual(width, result.last);
        try std.testing.expect(!result.more);
    }
}

const retry_crossings = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.session_ref,s.workspace_key FROM model_call o @index(model_call_retry) " ++
        "JOIN turn t ON t.operation_id=o.operation_id AND t.outcome_at=0 " ++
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

fn Wide(comptime Row: type) type {
    @setEvalBranchQuota(20_000);
    const info = @typeInfo(Row).@"struct";
    var types: [info.field_names.len]type = undefined;
    for (info.field_types, &types) |Field, *wide| wide.* = switch (Field) {
        rsql.Positive, u64, bool => i64,
        ?rsql.Positive, ?u64, ?bool => ?i64,
        connection.Name => Bounded(@typeInfo(@FieldType(connection.Name, "bytes")).array.len),
        else => Field,
    };
    const attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, info.field_names, &types, &attrs);
}

fn narrow(wide: anytype, out: anytype) error{CorruptStore}!void {
    @setEvalBranchQuota(20_000);
    const info = @typeInfo(@TypeOf(out.*)).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        @field(out, name) = try narrowValue(Field, @field(wide, name));
    }
}

fn narrowValue(comptime Field: type, value: anytype) error{CorruptStore}!Field {
    return switch (Field) {
        rsql.Positive => if (value > 0) .of(@intCast(value)) else error.CorruptStore,
        u64 => std.math.cast(u64, value) orelse error.CorruptStore,
        bool => if (value == 0 or value == 1) value == 1 else error.CorruptStore,
        ?rsql.Positive => if (value) |found| try narrowValue(rsql.Positive, found) else null,
        ?u64 => if (value) |found| try narrowValue(u64, found) else null,
        ?bool => if (value) |found| try narrowValue(bool, found) else null,
        connection.Name => connection.Name.parse(value.slice()) orelse error.CorruptStore,
        else => value,
    };
}

const archived_page_capacity = session_list.max_window_rows + 1;

const archived_columns = "session.archive_seq,session.session_ref,ostop.stopped_at,session.label," ++
    report_domain.first_pick_columns ++ "," ++
    content_domain.Field.publicTextHead("first_content", 512) ++ " AS first_prefix";

const ArchivedRow = struct {
    archive_seq: rsql.Positive,
    session_ref: SessionText,
    stopped_at: ?rsql.Positive,
    label: ?Bounded(tool_presentation.max_label_bytes),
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

const ArchivedWindowRow = Wide(ArchivedRow);

const archived_window_join = " FROM session @index(session_tab) LEFT JOIN command ostop ON ostop.command_seq=session.archive_seq" ++ report_domain.first_admission_join ++
    report_domain.first_pick_content_join ++ " ";

pub const archived_newest_source = "SELECT " ++ archived_columns ++ archived_window_join ++
    "WHERE session.archive_seq<?1 AND (" ++ archive_membership.stateSql("session") ++ ")='archived' " ++
    "ORDER BY session.archive_seq DESC LIMIT ?2";
pub const archived_oldest_source = "SELECT " ++ archived_columns ++ archived_window_join ++
    "WHERE session.archive_seq>?1 AND (" ++ archive_membership.stateSql("session") ++ ")='archived' " ++
    "ORDER BY session.archive_seq LIMIT ?2";

pub const archived_newest_page = rsql.Read(.{
    .sql = archived_newest_source,
    .Args = struct { below: u64, limit: u64 },
    .Row = ArchivedWindowRow,
    .cardinality = .each,
});

pub const archived_oldest_page = rsql.Read(.{
    .sql = archived_oldest_source,
    .Args = struct { above: u64, limit: u64 },
    .Row = ArchivedWindowRow,
    .cardinality = .each,
});

const ArchivedPage = struct {
    decoded: ArchivedWindowRow = undefined,
    rows: [archived_page_capacity]ArchivedWindowRow = undefined,
    count: usize = 0,
    failure: ?error{CorruptStore} = null,

    pub fn visit(page: *ArchivedPage, row: *const ArchivedWindowRow) bool {
        if (page.count == page.rows.len or row.session_ref.slice().len != change_ring.id_bytes) {
            page.failure = error.CorruptStore;
            return false;
        }
        page.rows[page.count] = row.*;
        page.count += 1;
        return true;
    }

    fn reset(page: *ArchivedPage) void {
        page.count = 0;
        page.failure = null;
    }

    fn leaveOutUnreadable(page: *ArchivedPage, from: usize) void {
        var kept = from;
        for (page.rows[from..page.count]) |*row| {
            var checked: ArchivedRow = undefined;
            checkArchivedRow(row, &checked) catch continue;
            page.rows[kept] = row.*;
            kept += 1;
        }
        page.count = kept;
    }

    fn fill(page: *ArchivedPage, a: anytype, comptime statement: type, from: u64, size: usize) !bool {
        var key = from;
        while (true) {
            const kept = page.count;
            const wanted = size + 1 - kept;
            var args: statement.Args = undefined;
            args.limit = wanted;
            @field(args, @typeInfo(statement.Args).@"struct".field_names[0]) = key;
            a.readEach(statement, args, wanted, page);
            try store_access.runAs(a, error.SessionReadFailed);
            if (page.failure) |err| return err;
            const fetched = page.count - kept;
            if (fetched != 0) key = std.math.cast(u64, page.rows[page.count - 1].archive_seq) orelse 0;
            page.leaveOutUnreadable(kept);
            if (fetched < wanted or page.count > size) break;
        }
        const beyond = page.count > size;
        page.count = @min(page.count, size);
        return beyond;
    }

    fn held(page: *ArchivedPage) []ArchivedWindowRow {
        return page.rows[0..page.count];
    }

    fn edges(page: *const ArchivedPage) struct { first: ?u64, last: ?u64 } {
        if (page.count == 0) return .{ .first = null, .last = null };
        return .{ .first = @intCast(page.rows[0].archive_seq), .last = @intCast(page.rows[page.count - 1].archive_seq) };
    }
};

fn checkArchivedRow(row: *const ArchivedWindowRow, out: *ArchivedRow) error{CorruptStore}!void {
    try narrow(row, out);
    if (out.stopped_at == null) return error.CorruptStore;
    _ = try report_domain.firstMessage(out);
}

fn firstPrefix(blob: ?*const rsql.Blob(session_list.max_first_prefix_bytes)) ?[]const u8 {
    const bytes = utf8_validation.completePrefix((blob orelse return null).slice());
    return if (bytes.len == 0) null else bytes;
}

fn readArchivedWindow(a: anytype, window: session_list.ArchivedWindow, generation: u64, page: *ArchivedPage, visitor: anytype) !void {
    page.reset();
    const cursor = window.cursor;
    const size: usize = window.rows;
    var more_above = false;
    var more_below = false;
    const newest_below: ?u64 = switch (cursor) {
        .head => std.math.maxInt(i64),
        .below => |key| key,
        .tail, .above => null,
    };
    const oldest_above: ?u64 = switch (cursor) {
        .tail => 0,
        .above => |key| key,
        .head, .below => null,
    };
    if (newest_below) |below| {
        more_below = try page.fill(a, archived_newest_page, below, size);
        more_above = std.meta.activeTag(cursor) == .below;
    } else if (oldest_above) |above| {
        more_above = try page.fill(a, archived_oldest_page, above, size);
        more_below = std.meta.activeTag(cursor) == .above;
        std.mem.reverse(ArchivedWindowRow, page.held());
    }
    try visitor.head();
    for (page.held()) |*wide| {
        var row: ArchivedRow = undefined;
        try checkArchivedRow(wide, &row);
        row.label = saved_label.labelWords(row.label);
        var values: session_list.ArchivedRow = .{
            .reference = row.session_ref.slice(),
            .archive_seq = row.archive_seq.get(),
            .stopped_at = row.stopped_at.?.get(),
            .label = if (row.label) |*label| label.slice() else null,
            .first = try report_domain.firstMessage(&row),
            .first_prefix = firstPrefix(if (row.first_prefix) |*prefix| prefix else null),
        };
        try visitor.archivedRow(&values);
    }
    var token: [change_ring.Token.max_bytes]u8 = undefined;
    const since = (change_ring.Token{ .instance = a.lane.host.instance, .generation = generation }).format(&token);
    try visitor.tail(.{ .window = .{
        .since = since,
        .first = page.edges().first,
        .last = page.edges().last,
        .more_above = more_above,
        .more_below = more_below,
    } });
}

pub const Scratch = struct {
    archived: ArchivedPage = .{},
    page: ListPage = .{},
    live: LivePages = .{},
    changed: [change_ring.capacity]change_ring.Id = undefined,
    list_rows: ListRows = .{},
    work_rows: ListWorks = .{},
    subtree: SubtreeFold = .{},
};

pub fn readSessionList(a: anytype, request: *const session_list.ListSessions, scratch: *Scratch, visitor: anytype) !void {
    const self = a.lane.host;
    const generation = self.commit_generation.load(.acquire);
    switch (request.read(self.instance, generation)) {
        .window => |window| try readArchivedWindow(a, window, generation, &scratch.archived, visitor),
        .changed => |changed| try readChangedSessions(a, request, changed.since, changed.through, generation, scratch, visitor),
        .all => try readAllSessions(a, request, generation, scratch, visitor),
    }
}

fn selectSessions(a: anytype, request: *const session_list.ListSessions, after: u64, page: *ListPage, live: *LivePages) !void {
    const bound: u64 = if (request.after == 0) std.math.maxInt(i64) else request.ceiling;
    live.* = .{};
    page.more = false;
    if (page.maximum.row == null) {
        if (request.after == 0) a.readEach(list_ceiling, .{}, 1, &page.maximum) else page.maximum.row = .{ .ceiling = bound };
    }
    const live_tab = request.workspace == null and request.archive == .active;
    if (request.workspace) |*workspace|
        a.readEach(workspace_list_page, .{ .after = after, .ceiling = bound, .digest = store_core.workspaceDigest(workspace.slice()), .workspace = workspace.slice(), .archive = request.archive }, list_limit, page)
    else if (live_tab) {
        a.readEach(live_active_page, .{ .after = after, .ceiling = bound }, list_limit, &live.active);
        a.readEach(live_turn_page, .{ .after = after, .ceiling = bound }, list_limit, &live.turn);
        a.readEach(live_action_page, .{ .after = after, .ceiling = bound }, list_limit, &live.action);
    } else a.readEach(list_page, .{ .after = after, .ceiling = bound, .archive = request.archive }, list_limit, page);
    try store_access.runAs(a, error.SessionReadFailed);
    if (live_tab) try mergeLive(live, page);
    if (page.failure) |err| return err;
}

fn readAllSessions(a: anytype, request: *const session_list.ListSessions, generation: u64, scratch: *Scratch, visitor: anytype) !void {
    const page = &scratch.page;
    page.* = .{};
    const now = try readNow(a);
    var after = request.after;
    var kept: usize = 0;
    while (true) {
        try selectSessions(a, request, after, page, &scratch.live);
        after = page.last;
        page.count = try loadRows(a, request, scratch, page.refs[0..page.count], kept, now);
        kept = page.count;
        if (!page.more or page.count == page.refs.len) break;
    }
    const ceiling = (page.maximum.row orelse return error.SessionReadFailed).ceiling;
    try writeRows(a, scratch, page.refs[0..page.count], now, visitor);
    var token: [change_ring.Token.max_bytes]u8 = undefined;
    const since = (change_ring.Token{ .instance = a.lane.host.instance, .generation = generation }).format(&token);
    try visitor.tail(if (page.more)
        .{ .full = .{ .since = since, .after = page.last, .ceiling = ceiling } }
    else
        .{ .last = .{ .delta = .full, .since = since } });
}

pub const changed_ancestors_source = "WITH RECURSIVE ancestors(origin,session_ref,creator_ref) AS (" ++
    "SELECT seed.session_ref,session.session_ref,session.creator_ref FROM session JOIN session seed ON seed.creator_ref=session.session_ref " ++
    "WHERE seed.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8) AND (?9 IS NULL OR session.workspace=?9)" ++ archive_membership.filterSql("session", "?10") ++
    " UNION SELECT child.origin,session.session_ref,session.creator_ref FROM session JOIN ancestors child ON child.creator_ref=session.session_ref " ++
    "WHERE (?9 IS NULL OR session.workspace=?9)" ++ archive_membership.filterSql("session", "?10") ++ ") " ++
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

const ChangedCandidates = struct {
    refs: [session_list.session_list_page_size + 1]change_ring.Id = undefined,
    count: usize = 0,
    after: ?*const change_ring.Id,
    failure: ?error{CorruptStore} = null,

    fn add(self: *ChangedCandidates, ref: *const change_ring.Id) void {
        if (self.after) |after| if (std.mem.order(u8, ref, after) != .gt) return;
        var at: usize = 0;
        while (at < self.count and std.mem.order(u8, &self.refs[at], ref) == .lt) : (at += 1) {}
        if (at < self.count and std.mem.eql(u8, &self.refs[at], ref)) return;
        if (at == self.refs.len) return;
        const end = @min(self.count, self.refs.len - 1);
        var move = end;
        while (move > at) : (move -= 1) self.refs[move] = self.refs[move - 1];
        self.refs[at] = ref.*;
        self.count = @min(self.count + 1, self.refs.len);
    }

    pub fn visit(self: *ChangedCandidates, row: *const changed_ancestors.Row) bool {
        const ref = row.session_ref.slice();
        if (ref.len != change_ring.id_bytes or row.cycle) {
            self.failure = error.CorruptStore;
            return false;
        }
        const id = ref[0..change_ring.id_bytes].*;
        self.add(&id);
        return true;
    }
};

fn readChangedSessions(a: anytype, request: *const session_list.ListSessions, since: u64, through: u64, generation: u64, scratch: *Scratch, visitor: anytype) !void {
    var workspace: ?u64 = null;
    if (request.workspace) |*scope| {
        var key: workspace_key.Result = undefined;
        a.read(workspace_key, .{ .digest = store_core.workspaceDigest(scope.slice()), .workspace = scope.slice() }, &key);
        try store_access.runAs(a, error.SessionReadFailed);
        workspace = if (key) |row| row.workspace_key.get() else 0;
    }
    const self = a.lane.host;
    var cursor: change_ring.Id = undefined;
    var after: ?*const change_ring.Id = if (request.changed) |*changed| &changed.after_reference else null;
    const seeds = seeds: {
        const changes = self.lockChanges();
        defer self.unlockChanges();
        break :seeds changes.changed(since, through, workspace, null, &scratch.changed);
    } orelse return readAllSessions(a, request, generation, scratch, visitor);
    const scope: ?[]const u8 = if (request.workspace) |*workspace_scope| workspace_scope.slice() else null;
    const now = try readNow(a);
    const refs = &scratch.page.refs;
    var kept: usize = 0;
    var more = true;
    while (more and kept < refs.len) {
        var candidates: ChangedCandidates = .{ .after = after };
        var first: usize = 0;
        while (first < seeds.len) : (first += session_list.session_list_page_size) {
            const batch = seeds[first..@min(seeds.len, first + session_list.session_list_page_size)];
            for (batch) |*seed| candidates.add(seed);
            a.readEach(changed_ancestors, try changedAncestorArgs(batch, scope, request.archive), std.math.maxInt(u64), &candidates);
        }
        if (seeds.len != 0) try runList(a);
        if (candidates.failure) |err| return err;
        const taken = @min(candidates.count, refs.len - kept);
        more = candidates.count > taken;
        @memcpy(refs[kept..][0..taken], candidates.refs[0..taken]);
        if (taken != 0) {
            cursor = candidates.refs[taken - 1];
            after = &cursor;
        }
        kept = try loadRows(a, request, scratch, refs[0 .. kept + taken], kept, now);
    }
    const changed = refs[0..kept];
    try writeRows(a, scratch, changed, now, visitor);
    var token: [change_ring.Token.max_bytes]u8 = undefined;
    const next = (change_ring.Token{ .instance = self.instance, .generation = through }).format(&token);
    try visitor.tail(if (more)
        .{ .changed = .{ .since = next, .through = through, .after_reference = &changed[kept - 1] } }
    else
        .{ .last = .{ .delta = .changed, .since = next } });
}

fn clockColumnsSql(comptime session: []const u8) []const u8 {
    const latest_turn = "(SELECT turn_id FROM turn WHERE session_ref=" ++ session ++ " ORDER BY turn_id DESC LIMIT 1)";
    return "(SELECT COALESCE((SELECT e.recorded_at FROM conversation_entry e WHERE e.source_admission_id=t.first_admission_id AND e.entry_kind=1)," ++
        "CASE WHEN m.retry_turn_id IS NOT NULL OR (m.turn_id IS NULL AND (SELECT o.purpose FROM model_call o WHERE o.turn_id=t.turn_id ORDER BY o.operation_id DESC LIMIT 1)=1) THEN m.admitted_at END) " ++
        "FROM turn t JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE t.turn_id=" ++ latest_turn ++ ") AS clock_started_at," ++
        "(SELECT max(o.resolved_at) FROM model_call o JOIN turn t ON t.turn_id=o.turn_id " ++
        "WHERE t.turn_id=" ++ latest_turn ++ " " ++
        "AND EXISTS (SELECT 1 FROM action_operation a WHERE a.parent_operation_id=o.operation_id AND a.approval_position IS NOT NULL)) AS clock_approval_entered_at," ++
        "(SELECT max((SELECT max(COALESCE(a.decided_at,nullif(a.resolved_at,0))) FROM action_operation a " ++
        "WHERE a.parent_operation_id=o.operation_id AND a.approval_position IS NOT NULL)) FROM model_call o " ++
        "WHERE o.turn_id=" ++ latest_turn ++ " " ++
        "AND NOT EXISTS (SELECT 1 FROM action_operation pending WHERE pending.parent_operation_id=o.operation_id " ++
        "AND pending.approval_position IS NOT NULL AND pending.authorized=0 AND pending.resolution_code IS NULL)) AS clock_approval_left_at";
}

pub const descendant_work_source = descendantWorkSource();
fn descendantWorkSource() []const u8 {
    return "WITH RECURSIVE descendants(origin,root_creator,session_ref,workspace_digest,workspace) AS (" ++
        "SELECT session.session_ref,session.creator_ref,session.session_ref,session.workspace_digest,session.workspace FROM session " ++
        "WHERE session.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8) AND (?9 IS NULL OR (session.workspace_digest=?10 AND session.workspace=?9))" ++ archive_membership.filterSql("session", "?11") ++
        " UNION SELECT parent.origin,parent.root_creator,session.session_ref,session.workspace_digest,session.workspace FROM session @index(session_creator) JOIN descendants parent " ++
        "ON session.creator_ref=parent.session_ref AND session.workspace_digest=parent.workspace_digest AND session.workspace=parent.workspace " ++
        "WHERE 1=1" ++ archive_membership.filterSql("session", "?11") ++ ") " ++
        "SELECT member.origin,work_session.session_ref,work_session.created_at," ++ clockColumnsSql("work_session.session_ref") ++
        ",(member.root_creator IS NOT NULL AND member.session_ref=member.root_creator) AS cycle," ++
        report_domain.workColumns() ++ " " ++
        "FROM descendants member JOIN session work_session ON work_session.session_ref=member.session_ref " ++
        report_domain.work_joins ++ "WHERE member.session_ref<>member.origin";
}
const DescendantRow = report_domain.WithWork(struct {
    origin: SessionText,
    session_ref: SessionText,
    created_at: rsql.Positive,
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
    .Row = Wide(DescendantRow),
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
    narrowed: DescendantRow = undefined,
    work: WorkRead = undefined,
    roots: []const change_ring.Id = &.{},
    totals: []Rollup = &.{},
    now_ms: u64 = 0,
    failure: ?error{CorruptStore} = null,

    pub fn visit(self: *SubtreeFold, row: *const descendant_work.Row) bool {
        self.fold(row) catch |err| {
            self.failure = err;
            return false;
        };
        return true;
    }

    fn fold(self: *SubtreeFold, row: *const descendant_work.Row) error{CorruptStore}!void {
        if (row.origin.slice().len != change_ring.id_bytes or row.session_ref.slice().len != change_ring.id_bytes or row.cycle != 0) return error.CorruptStore;
        var index: usize = 0;
        while (index < self.roots.len and !std.mem.eql(u8, row.origin.slice(), &self.roots[index])) : (index += 1) {}
        if (index == self.roots.len) return error.CorruptStore;
        self.count(row, &self.totals[index]) catch {};
    }

    fn count(self: *SubtreeFold, row: *const descendant_work.Row, total: *Rollup) !void {
        const narrowed = &self.narrowed;
        try narrow(row, narrowed);
        self.work = .{ .session = row.session_ref.slice() };
        try self.work.decode(narrowed);
        const work = try self.work.work(narrowed.created_at.get(), self.now_ms);
        const changed_at = try stateChangeAt(.of(narrowed), &self.work, work);
        const members = std.math.add(u64, total.descendant_count, 1) catch return error.CorruptStore;
        total.subtree_state_change_at = @max(total.subtree_state_change_at, changed_at);
        total.descendant_count = members;
        if (session_work.standing(work.state, work.actions.decide != null) == .needs_you) total.descendant_needs_you_count += 1;
    }
};

const settings_columns = "session.session_ref,session.archive_seq,session.parent_ref,session.creator_ref,session.workspace,session.provider,session.model," ++ tool_set.currentNamesSql("session", false) ++ " AS tools,session.permission_mode,session.label,session.created_at,session.revision,coalesce((SELECT state.next_position FROM session_state state WHERE state.session_ref=session.session_ref),(SELECT max(entry.session_position) FROM conversation_entry entry WHERE entry.session_ref=session.session_ref)+1,1) AS next_position," ++
    archive_membership.stateSql("session") ++ " AS archive_state," ++
    "(SELECT pin_command.command_seq FROM command pin_command WHERE pin_command.command_key=session.pin_command_key) AS pin_order," ++
    "(" ++ report_domain.personMessageSql("session.session_ref") ++ ") AS from_person_at," ++
    "awaiting.action_id AS first_awaiting_action," ++ clockColumnsSql("session.session_ref") ++ ",";

const awaiting_join = " LEFT JOIN action_operation awaiting ON awaiting.action_id=(" ++ report_domain.firstApprovalSql("session.session_ref") ++ ") ";

pub const list_rows_source = "SELECT " ++ settings_columns ++ report_domain.first_pick_columns ++ " FROM session" ++ report_domain.first_admission_join ++
    report_domain.first_pick_content_join ++ awaiting_join ++ " WHERE session.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8)";

pub const list_rows = rsql.Read(.{
    .sql = page_slots.statement(list_rows_source),
    .Args = page_slots.Args,
    .Row = Wide(ListRow),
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
    tools: ?Bounded(tool_set.max_names_bytes),
    permission_mode: u8,
    label: ?Bounded(tool_presentation.max_label_bytes),
    created_at: rsql.Positive,
    revision: rsql.Positive,
    next_position: rsql.Positive,
    archive_state: session_archive.State,
    pin_order: ?rsql.Positive,
    from_person_at: ?rsql.Positive,
    first_awaiting_action: ?rsql.Positive,
    clock_started_at: ?rsql.Positive,
    clock_approval_entered_at: ?rsql.Positive,
    clock_approval_left_at: ?rsql.Positive,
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
    shown: [session_list.session_list_page_size]ShownRow,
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
        try rows.slots.bind(null, references);
        if (rows.slots.args()) |args| a.readEach(list_rows, args, std.math.maxInt(u64), rows);
    }

    pub fn visit(rows: *ListRows, row: *const list_rows.Row) bool {
        const slot = rows.slots.slotOf(row.session_ref.slice()) catch |err| return rows.slots.keep(err);
        const kept = &rows.into[slot];
        rows.readable[slot] = if (narrow(row, kept)) true else |_| false;
        if (rows.readable[slot]) kept.label = saved_label.labelWords(kept.label);
        return true;
    }
};

const list_work_rows = rsql.Read(.{
    .sql = page_slots.statement(report_domain.work_rows_source),
    .Args = page_slots.Args,
    .Row = Wide(report_domain.work_rows.Row),
    .cardinality = .each,
});

const ListWorks = struct {
    decoded: list_work_rows.Row = undefined,
    narrowed: report_domain.work_rows.Row = undefined,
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
        rows.readable[slot] = if (rows.take(row, &rows.reads[slot])) true else |_| false;
        return true;
    }

    fn take(rows: *ListWorks, row: *const list_work_rows.Row, work: *WorkRead) !void {
        try narrow(row, &rows.narrowed);
        try work.decode(&rows.narrowed);
    }
};

fn readNow(a: anytype) !u64 {
    return std.math.cast(u64, try store_core.readUnixMilliseconds(a.lane.host.io)) orelse error.IntegerOutOfRange;
}

noinline fn loadRows(a: anytype, request: *const session_list.ListSessions, scratch: *Scratch, references: []change_ring.Id, from: usize, now: u64) !usize {
    const list = a.lane.reportScratch(ListScratch);
    const batch = references[from..];
    const works = list.works[from..references.len];
    const rollups = list.rollups[from..references.len];
    @memset(rollups, .{});
    const subtree = &scratch.subtree;
    subtree.roots = batch;
    subtree.totals = rollups;
    subtree.now_ms = now;
    subtree.failure = null;
    if (batch.len != 0) {
        const args = try subtreeArgs(request, batch);
        a.readEach(descendant_work, args, std.math.maxInt(u64), subtree);
    }
    for (batch, works) |*reference, *work| work.* = .{ .session = reference };
    try scratch.work_rows.queue(a, works);
    try scratch.list_rows.queue(a, batch, from);
    try runList(a);
    if (scratch.work_rows.slots.failure) |err| return err;
    if (subtree.failure) |err| return err;
    if (scratch.list_rows.slots.failure) |err| return err;
    var kept = from;
    for (from..references.len) |at| {
        if (!scratch.list_rows.readable[at - from] or !scratch.work_rows.readable[at - from]) continue;
        if (!readable(list, &references[at], &scratch.list_rows.rows[at], references.len, at, now)) continue;
        references[kept] = references[at];
        list.works[kept] = list.works[at];
        list.rollups[kept] = list.rollups[at];
        scratch.list_rows.rows[kept] = scratch.list_rows.rows[at];
        kept += 1;
    }
    return kept;
}

noinline fn readable(list: *ListScratch, reference: *const change_ring.Id, row: *ListRow, count: usize, at: usize, now: u64) bool {
    list.shown[at] = .{ .reference = reference, .work = &list.works[at] };
    var sorted: [tool_name.max_tools][]const u8 = undefined;
    _ = rowValues(list.shown[0..count], list.rollups[0..count], at, now, row, &sorted) catch return false;
    return true;
}

fn writeRows(a: anytype, scratch: *Scratch, references: []const change_ring.Id, now: u64, visitor: anytype) !void {
    const list = a.lane.reportScratch(ListScratch);
    const shown = list.shown[0..references.len];
    for (references, list.works[0..references.len], shown) |*reference, *work, *row| row.* = .{ .reference = reference, .work = work };
    try visitor.head();
    try readRowSettings(a, shown, scratch.list_rows.rows[0..references.len], list.rollups[0..references.len], now, visitor);
}

const ShownRow = struct { reference: *const change_ring.Id, work: *const WorkRead };

noinline fn readRowSettings(a: anytype, rows: []const ShownRow, settings: []ListRow, rollups: []const Rollup, now_ms: u64, visitor: anytype) !void {
    const read_version: change_ring.Token = .{ .instance = a.lane.host.instance, .generation = a.lane.host.commitGeneration() };
    for (settings[0..rows.len], 0..) |*row, index| {
        var sorted: [tool_name.max_tools][]const u8 = undefined;
        var values = try rowValues(rows, rollups, index, now_ms, row, &sorted);
        values.read_version = read_version;
        try visitor.row(&values);
    }
}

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

fn rowValues(rows: []const ShownRow, rollups: []const Rollup, index: usize, now_ms: u64, row: *ListRow, sorted: *[tool_name.max_tools][]const u8) !session_list.Row {
    if (index == rows.len or !std.mem.eql(u8, row.session_ref.slice(), rows[index].reference)) return error.CorruptStore;
    const names = try report_domain.sortedToolNames(if (row.tools) |*tools| tools.slice() else null, sorted);
    const work = try rows[index].work.work(row.created_at.get(), now_ms);
    if ((if (row.first_awaiting_action) |id| id.get() else null) != work.first_action) return error.CorruptStore;
    const permission_mode = try configuration_domain.permissionMode(row.permission_mode);
    const first_message = try report_domain.firstMessage(row);
    const clock = try stateChangeAt(.of(row), rows[index].work, work);
    const end = row.next_position.get() - 1;
    if (first_message) |first| if (first.position > end) return error.CorruptStore;
    return .{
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
        .subtree_state_change_at = @max(clock, rollups[index].subtree_state_change_at),
        .descendant_count = rollups[index].descendant_count,
        .descendant_needs_you_count = rollups[index].descendant_needs_you_count,
        .revision = row.revision.get(),
        .end = end,
        .first_message = first_message,
        .work = work,
        .peers = .{ .from_person_at = if (row.from_person_at) |at| at.get() else null },
    };
}
