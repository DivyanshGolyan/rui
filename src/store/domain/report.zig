const provider_route = @import("../../provider_route.zig");
const connection = @import("../../connection.zig");
const std = @import("std");
const obligation = @import("session_obligation.zig");
const attempt = @import("../../attempt.zig");
const named_scratch = @import("../../named_scratch.zig");
const session_report = @import("../../session_report.zig");
const workspace_path = @import("../../workspace_path.zig");
const outcome_code = @import("../../outcome_code.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const saved_label = @import("../../saved_label.zig");
const tool_name = @import("../../tool_name.zig");
const app_tools = @import("../../tool_record.zig").app_tools;
const Bounded = @import("../../bounded.zig").Bounded;
const mutation_answer = @import("../../mutation_answer.zig");
const provider_name = @import("../../provider_name.zig");
const session_archive = @import("../../session_archive.zig");
const archive_membership = @import("archive_membership.zig");
const session_id = @import("../../session_id.zig");
const session_list = @import("../../session_list.zig");
const ScratchBudget = @import("../../ScratchBudget.zig");
const model_capability = @import("../../model_capability.zig");
const tool_defs = @import("../../tool_record.zig");
const tool_set = @import("tool_set.zig");
const turn_policy = @import("../../turn_policy.zig");
const session_work = @import("../../session_work.zig");
const Quota = @import("../../transport_policy.zig").Quota;
const change_ring = @import("../../change_ring.zig");
const store_core = @import("../Store.zig");
const rsql = @import("../rsql.zig");
const action_read = @import("action_read.zig");
const store_access = @import("../access.zig");
const page_slots = @import("../page_slots.zig");
const Store = store_core.Store;
const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const sourced_input = @import("sourced_input.zig");
const command_domain = @import("command.zig");
const configuration_domain = @import("configuration.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const content_value = @import("../../content_value.zig");
const skills_domain = @import("skills.zig");
const agents_md_domain = @import("agents_md.zig");
const reads_domain = @import("reads.zig");
const store_schema = @import("../schema.zig");
const turn_domain = @import("turn.zig");
const AttemptBinding = store_core.AttemptBinding;
const TurnOutcome = turn_domain.TurnOutcome;
const max_action_resolution_code_bytes = action_domain.max_action_resolution_code_bytes;
const max_permission_decision_bytes = command_domain.max_permission_decision_bytes;
pub const ReadAccess = reads_domain.ReadAccess;
const EdgeReadAccess = reads_domain.EdgeReadAccess;
const SessionText = Bounded(session_id.max_reference_bytes);
const Code = Bounded(outcome_code.max_bytes);

pub const SessionReport = struct {
    pub const read_window_bytes = 64 * 1024;

    io: std.Io,
    file: std.Io.File,
    length: u64,
    charged: u64,
    budget: ScratchBudget,

    pub fn read(self: *SessionReport, start: u64, destination: []u8) !usize {
        if (destination.len > read_window_bytes) return error.WindowTooLarge;
        if (start > self.length) return error.RangeOutOfBounds;
        const wanted: usize = @intCast(@min(self.length - start, destination.len));
        return self.file.readPositionalAll(self.io, destination[0..wanted], start);
    }

    pub fn deinit(self: *SessionReport) void {
        self.file.close(self.io);
        self.budget.release(self.charged);
        self.* = undefined;
    }
};

pub const SessionReportCapture = struct {
    const buffer_bytes = 4096;

    io: std.Io,
    writer: ?std.Io.File,
    budget: ScratchBudget,
    buffer: [buffer_bytes]u8 = undefined,
    buffered: usize = 0,
    deferred: ?*std.ArrayList(u8) = null,
    length: u64 = 0,
    charged: u64 = 0,

    pub fn create(self: *SessionReportCapture, scratch_path: []const u8, request_number: u64, fail_unlink: bool) !void {
        std.debug.assert(self.writer == null and self.charged == 0);
        const io = self.io;
        var scratch = try std.Io.Dir.cwd().openDir(io, scratch_path, .{});
        defer scratch.close(io);
        var name_buffer: [96]u8 = undefined;
        const name = try named_scratch.NumericName.report.format(&name_buffer, request_number, 1);
        const writer = try scratch.createFile(io, name, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        errdefer writer.close(io);
        if (fail_unlink) return error.ReportScratchCleanupFailed;
        scratch.deleteFile(io, name) catch return error.ReportScratchCleanupFailed;
        self.writer = writer;
    }

    pub fn append(self: *SessionReportCapture, bytes: []const u8) !void {
        if (self.deferred) |fragments| return fragments.appendSlice(page_memory, bytes);
        var remaining = bytes;
        while (remaining.len != 0) {
            if (self.buffered == self.buffer.len) try self.flush();
            const count = @min(remaining.len, self.buffer.len - self.buffered);
            @memcpy(self.buffer[self.buffered..][0..count], remaining[0..count]);
            self.buffered += count;
            remaining = remaining[count..];
        }
    }

    pub const AppendError = ErrorOf(append);

    pub fn sink(self: *SessionReportCapture, buffer: []u8) Sink {
        return .{ .capture = self, .interface = .{ .vtable = &.{ .drain = Sink.drain }, .buffer = buffer } };
    }

    pub const Sink = struct {
        capture: *SessionReportCapture,
        failure: ?AppendError = null,
        interface: std.Io.Writer,

        fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Sink = @alignCast(@fieldParentPtr("interface", interface));
            try self.put(interface.buffer[0..interface.end]);
            interface.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try self.put(bytes);
                written += bytes.len;
            }
            for (0..splat) |_| {
                try self.put(data[data.len - 1]);
                written += data[data.len - 1].len;
            }
            return written;
        }

        fn put(self: *Sink, bytes: []const u8) std.Io.Writer.Error!void {
            self.capture.append(bytes) catch |err| {
                self.failure = err;
                return error.WriteFailed;
            };
        }
    };

    fn flush(self: *SessionReportCapture) !void {
        if (self.buffered == 0) return;
        const amount: u64 = self.buffered;
        const next_charged = std.math.add(u64, self.charged, amount) catch return error.ReportLengthOverflow;
        const next_length = std.math.add(u64, self.length, amount) catch return error.ReportLengthOverflow;
        if (!self.budget.allocate(amount)) return error.ReportScratchExhausted;
        self.charged = next_charged;
        const file = self.writer orelse unreachable;
        try file.writeStreamingAll(self.io, self.buffer[0..self.buffered]);
        self.length = next_length;
        self.buffered = 0;
    }

    pub fn rewind(self: *SessionReportCapture) !void {
        const file = self.writer.?;
        if (self.length != 0) {
            try file.setLength(self.io, 0);
            try self.io.vtable.fileSeekTo(self.io.userdata, file, 0);
        }
        self.budget.release(self.charged);
        self.* = .{ .io = self.io, .writer = file, .budget = self.budget };
    }

    pub fn seal(self: *SessionReportCapture) !SessionReport {
        try self.flush();
        const file = self.writer orelse unreachable;
        if (try file.length(self.io) != self.length) return error.ReportSealFailed;
        const report = SessionReport{
            .io = self.io,
            .file = file,
            .length = self.length,
            .charged = self.charged,
            .budget = self.budget,
        };
        self.writer = null;
        self.charged = 0;
        return report;
    }

    pub fn deinit(self: *SessionReportCapture) void {
        if (self.writer) |writer| writer.close(self.io);
        self.budget.release(self.charged);
    }
};

const failed_response_turn = rsql.Read(.{
    .sql = "SELECT turn_id FROM model_call WHERE operation_id=?1 AND session_ref=?2 AND attempt_ordinal>=?3",
    .Args = struct { operation: u64, session: []const u8, attempt: u64 },
    .Row = struct { turn_id: rsql.Positive },
    .cardinality = .optional,
});

pub fn failedResponseBinding(a: *EdgeReadAccess, session: []const u8, operation: u64, attempt_ordinal: u64) !AttemptBinding {
    var read: FailedBinding = .{ .session = session, .operation = operation, .attempt = attempt_ordinal };
    read.queue(a);
    try store_access.runAs(a, error.OperationReadFailed);
    return read.binding();
}

pub const FailedBinding = struct {
    session: []const u8,
    operation: u64,
    attempt: u64,
    found: failed_response_turn.Result = undefined,

    pub fn queue(self: *FailedBinding, a: anytype) void {
        a.read(failed_response_turn, .{ .operation = self.operation, .session = self.session, .attempt = self.attempt }, &self.found);
    }

    pub fn binding(self: *const FailedBinding) !AttemptBinding {
        const row = self.found orelse return error.ContentNotFound;
        return .{ .session = self.session[0..session_id.bytes].*, .turn_id = row.turn_id.get(), .operation_id = self.operation, .attempt_ordinal = self.attempt };
    }
};

pub const archive_state = rsql.Read(.{
    .sql = "SELECT " ++ archive_membership.stateSql("session") ++ " AS archive_state FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { archive_state: session_archive.State },
    .cardinality = .optional,
});

fn archiveStateFromIntent(intent: archive_state.Result) session_archive.State {
    return if (intent) |row| row.archive_state else .active;
}

pub fn archiveState(a: anytype, session: []const u8) !session_archive.State {
    var row: archive_state.Result = undefined;
    a.read(archive_state, .{ .session = session }, &row);
    try store_access.runAs(a, error.SessionReadFailed);
    return archiveStateFromIntent(row);
}

// MySQL: a correlated ORDER BY stops at the first matching row only when it leads with the index's first column.
pub const first_admission_join = " LEFT JOIN admission first_pick ON first_pick.admission_id=" ++
    "(SELECT m.admission_id FROM admission m @index(admission_session_id) " ++
    "WHERE m.session_ref=session.session_ref AND m.source_kind IS NOT NULL ORDER BY m.session_ref,m.admission_id LIMIT 1)";
pub const first_pick_position_columns = "first_pick.admission_id AS first_admission,first_pick.admission_position AS first_position";
pub const first_pick_content_columns = content_domain.Field.columns("first_content", "first_pick.content_id");
pub const first_pick_columns = first_pick_position_columns ++ ",first_pick.admitted_at AS first_admitted_at," ++
    "first_pick.sender_session_ref AS first_sender," ++ first_pick_content_columns;
pub const first_pick_content_join = " " ++ content_domain.Field.join("first_content", "first_pick.content_id");

pub fn personMessageSql(comptime session: []const u8) []const u8 {
    return "SELECT m.admitted_at FROM admission m @index(admission_activity) " ++
        "WHERE m.session_ref=" ++ session ++ " AND " ++ rules.render(sourced_input.person("m")) ++ " ORDER BY m.session_ref DESC,m.source_kind DESC,m.admission_position DESC LIMIT 1";
}

pub const person_message = rsql.Read(.{
    .sql = personMessageSql("?1"),
    .Args = struct { session: []const u8 },
    .Row = struct { admitted_at: rsql.Positive },
    .cardinality = .optional,
});

const FirstMessageColumns = struct {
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

pub const first_message = rsql.Read(.{
    .sql = "SELECT " ++ first_pick_columns ++ " FROM admission first_pick @index(admission_session_id)" ++ first_pick_content_join ++
        " WHERE first_pick.session_ref=?1 AND first_pick.source_kind IS NOT NULL ORDER BY first_pick.admission_id LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = FirstMessageColumns,
    .cardinality = .optional,
});

pub fn sortedToolNames(names: ?[]const u8, sorted: [][]const u8) ![]const []const u8 {
    var count: usize = 0;
    if (names) |joined| {
        var each = std.mem.splitScalar(u8, joined, ',');
        while (each.next()) |name| : (count += 1) {
            if (count == sorted.len or !tool_name.valid(name)) return error.CorruptStore;
            sorted[count] = name;
        }
    }
    std.mem.sortUnstable([]const u8, sorted[0..count], {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (sorted[0..count], 0..) |name, index| {
        if (index != 0 and std.mem.eql(u8, sorted[index - 1], name)) return error.CorruptStore;
    }
    return sorted[0..count];
}

pub fn firstMessage(row: anytype) error{CorruptStore}!?session_list.FirstMessage {
    const admission = (row.first_admission orelse return null).get();
    const content = try content_domain.Field.maybe(row, "first_content") orelse return error.CorruptStore;
    return .{
        .position = (row.first_position orelse return error.CorruptStore).get(),
        .admission = admission,
        .admitted_at = (row.first_admitted_at orelse return error.CorruptStore).get(),
        .sender = row.first_sender,
        .content = try @import("content_parts.zig").publicAvailable(content, .{ .message = admission }),
    };
}

const active_proposers_sql = "FROM turn active @index(turn_open) " ++
    "CROSS JOIN model_call operation @index(model_call_turn_history) ON operation.turn_id=active.turn_id " ++
    "WHERE active.outcome_at=0 AND active.session_ref=?1 AND (" ++ store_schema.resolutionIs("operation.resolution_code", .tool_proposals) ++ " " ++
    "OR EXISTS(SELECT 1 FROM model_output_item proposal WHERE proposal.operation_id=operation.operation_id AND proposal.item_kind=3))";

const active_proposer = rsql.Read(.{
    .sql = "SELECT operation.operation_id " ++ active_proposers_sql,
    .Args = struct { session: []const u8 },
    .Row = struct { operation_id: rsql.Positive },
    .cardinality = .each,
});

const active_tool_calls = reads_domain.ToolOutcome("", "SELECT DISTINCT operation.operation_id," ++
    reads_domain.expectedCallsSql("operation.operation_id") ++ " " ++ active_proposers_sql, struct { session: []const u8 }, false);

const action_count = rsql.Read(.{
    .sql = "SELECT count(*) AS actions FROM action_operation WHERE resolved_at=0 AND session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { actions: u64 },
    .cardinality = .each,
});

const rejected_call_count = rsql.Read(.{
    .sql = "SELECT count(*) AS rejected FROM turn active @index(turn_open) " ++
        "CROSS JOIN model_call operation @index(model_call_turn_history) ON operation.turn_id=active.turn_id " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=operation.operation_id " ++
        "WHERE active.outcome_at=0 AND active.session_ref=?1 AND tool_call.rejection_code IS NOT NULL",
    .Args = struct { session: []const u8 },
    .Row = struct { rejected: u64 },
    .cardinality = .each,
});

pub const session_count_failures = .{
    .{ active_proposer, error.CallReadFailed },
    .{ active_tool_calls, error.CallReadFailed },
    .{ action_count, error.ActionReadFailed },
    .{ rejected_call_count, error.CallReadFailed },
    .{ command_domain.pending_messages, error.MessageAdmissionReadFailed },
};

const ActiveToolCounts = struct {
    check: reads_domain.ToolOutcomeCheck = .{},
    settled: u64 = 0,
    failed: bool = false,

    pub fn visit(counts: *ActiveToolCounts, row: *const reads_domain.ToolOutcomeRow) bool {
        if (counts.failed or !counts.check.visit(row)) return false;
        if (row.ordinal != null and row.action_id != null and row.action_resolved) {
            counts.settled = std.math.add(u64, counts.settled, 1) catch {
                counts.failed = true;
                return false;
            };
        }
        return true;
    }

    fn finish(counts: *ActiveToolCounts) error{CorruptStore}!u64 {
        if (counts.failed) return error.CorruptStore;
        try counts.check.finish();
        return counts.settled;
    }
};

test "Session Action counts reuse certified active calls across Operations and refuse damaged groups" {
    const certificate = @import("../../activity_read.zig").FieldCertificate;
    var metadata: certificate.Bytes = undefined;
    for (0..3) |index| certificate.write(&metadata, index, .{ .length = 0, .digest = @splat(0) });
    const resolved: reads_domain.ToolOutcomeRow = .{
        .scope_operation = .of(1),
        .expected = 1,
        .ordinal = 0,
        .item_kind = 3,
        .call_acceptance = null,
        .action_resolved = true,
        .action_content = true,
        .action_acceptance = .of(10),
        .operation_id = .of(1),
        .turn_id = .of(1),
        .call_ordinal = 0,
        .action_id = .of(1),
        .rejection_code = null,
        .name_content_id = .of(1),
        .call_id_content_id = .of(2),
        .arguments_content_id = .of(3),
        .consistent = true,
        .field_metadata = metadata,
        .length0 = 0,
        .digest0 = @splat(0),
        .private0 = false,
        .length1 = 0,
        .digest1 = @splat(0),
        .private1 = false,
        .length2 = 0,
        .digest2 = @splat(0),
        .private2 = false,
    };
    var unresolved = resolved;
    unresolved.scope_operation = .of(2);
    unresolved.operation_id = .of(2);
    unresolved.action_id = .of(2);
    unresolved.action_resolved = false;
    unresolved.action_content = false;
    unresolved.action_acceptance = null;
    var later = resolved;
    later.scope_operation = .of(3);
    later.operation_id = .of(3);
    later.action_id = .of(3);
    var counted: ActiveToolCounts = .{};
    try std.testing.expect(counted.visit(&resolved));
    try std.testing.expect(counted.visit(&unresolved));
    try std.testing.expect(counted.visit(&later));
    try std.testing.expectEqual(@as(u64, 2), try counted.finish());
    var empty: ActiveToolCounts = .{};
    try std.testing.expectEqual(@as(u64, 0), try empty.finish());
    var duplicate: ActiveToolCounts = .{};
    try std.testing.expect(duplicate.visit(&resolved));
    try std.testing.expect(!duplicate.visit(&resolved));
    try std.testing.expectError(error.CorruptStore, duplicate.finish());
    var missing = resolved;
    missing.expected = 2;
    var incomplete: ActiveToolCounts = .{};
    try std.testing.expect(incomplete.visit(&missing));
    try std.testing.expect(!incomplete.visit(&unresolved));
    try std.testing.expectError(error.CorruptStore, incomplete.finish());
    inline for (.{ "consistent", "action_content", "action_resolved" }) |field| {
        var damaged = resolved;
        @field(damaged, field) = false;
        var rejected: ActiveToolCounts = .{};
        _ = rejected.visit(&damaged);
        try std.testing.expectError(error.CorruptStore, rejected.finish());
    }
    var overflow: ActiveToolCounts = .{ .settled = std.math.maxInt(u64) };
    try std.testing.expect(!overflow.visit(&resolved));
    try std.testing.expectError(error.CorruptStore, overflow.finish());
}

pub const SessionCounts = struct {
    session: []const u8,
    cutoff: reads_domain.First(command_domain.stop_cutoff.Row) = .{},
    proposer: reads_domain.First(active_proposer.Row) = .{},
    calls: ActiveToolCounts = .{},
    actions: reads_domain.First(action_count.Row) = .{},
    rejected: reads_domain.First(rejected_call_count.Row) = .{},
    pending: reads_domain.First(command_domain.pending_messages.Row) = .{},

    pub const Counted = struct { pending: u64, actions: u64, rejected: u64 };

    pub fn queue(counts: *SessionCounts, a: anytype) void {
        a.readEach(command_domain.stop_cutoff, .{ .session = counts.session }, 1, &counts.cutoff);
        a.readEach(active_proposer, .{ .session = counts.session }, 1, &counts.proposer);
    }

    pub fn stopCutoff(counts: *const SessionCounts) u64 {
        return if (counts.cutoff.row) |row| row.admission_cutoff else 0;
    }

    pub fn queuePending(counts: *SessionCounts, a: anytype) void {
        a.readEach(command_domain.pending_messages, .{ .session = counts.session, .cutoff = counts.stopCutoff() }, 1, &counts.pending);
        if (counts.proposer.row != null) a.readEach(active_tool_calls, .{ .session = counts.session }, std.math.maxInt(u64), &counts.calls);
        a.readEach(action_count, .{ .session = counts.session }, 1, &counts.actions);
        a.readEach(rejected_call_count, .{ .session = counts.session }, 1, &counts.rejected);
    }

    pub fn judge(counts: *SessionCounts) !Counted {
        const pending = counts.pending.row orelse return error.MessageAdmissionReadFailed;
        const settled = try counts.calls.finish();
        const actions = counts.actions.row orelse return error.ActionReadFailed;
        const rejected = counts.rejected.row orelse return error.CallReadFailed;
        return .{ .pending = pending.pending, .actions = std.math.add(u64, actions.actions, settled) catch return error.CorruptStore, .rejected = rejected.rejected };
    }
};

comptime {
    if (Quota.max_bytes > store_schema.content_chunk_bytes) @compileError("a quota diagnostic is more than one content chunk");
}

const unresolved_action = "a.resolution_code IS NULL";
const awaiting_action = unresolved_action ++ " AND a.authorized=0";
const running_action = unresolved_action ++ " AND " ++ action_read.inFlight("a");
const decided_action = unresolved_action ++ " AND r.permission_mode=0";

fn actionProbeSql(comptime select: []const u8, comptime operation: []const u8, comptime predicate: []const u8) []const u8 {
    return "(SELECT " ++ select ++ " FROM action_operation a @mysql_unique(parent_operation_id) WHERE a.parent_operation_id=" ++ operation ++ " AND " ++ predicate ++ ")";
}

fn resultBranchSql(comptime columns: []const u8, comptime session: []const u8, comptime operation: []const u8, comptime background: bool) []const u8 {
    return if (background)
        "SELECT " ++ columns ++ " FROM action_operation @index(action_operation_background_results) WHERE session_ref=" ++ session ++
            " AND parent_operation_id=" ++ operation ++ " AND background_position IS NOT NULL AND acceptance_position IS NOT NULL"
    else
        "SELECT " ++ columns ++ " FROM action_operation @index(action_operation_session_results) WHERE session_ref=" ++ session ++
            " AND parent_operation_id=" ++ operation ++ " AND acceptance_position IS NOT NULL AND background_position IS NULL";
}

fn resultLatestSql(comptime columns: []const u8, comptime session: []const u8, comptime operation: []const u8, comptime background: bool) []const u8 {
    return resultBranchSql(columns, session, operation, background) ++ " ORDER BY acceptance_position DESC LIMIT 1";
}

fn latestResolutionAtSql(comptime session: []const u8, comptime operation: []const u8) []const u8 {
    const foreground_position = "(" ++ resultLatestSql("acceptance_position", session, operation, false) ++ ")";
    const newer_background = resultBranchSql("resolved_at", session, operation, true) ++
        " AND acceptance_position>coalesce(" ++ foreground_position ++ ",0) ORDER BY acceptance_position DESC LIMIT 1";
    return "coalesce((" ++ newer_background ++ "),(" ++ resultLatestSql("resolved_at", session, operation, false) ++ "))";
}

const session_revision_of_action = "session_revision r ON r.session_ref=a.session_ref AND r.revision=a.permission_revision";

fn runningAt(comptime alias: []const u8) []const u8 {
    return "CASE WHEN " ++ alias ++ ".peer_outbox_id IS NULL THEN " ++ alias ++ ".attempt_at ELSE " ++ alias ++ ".updated_at END";
}

fn oldestRunningSql(comptime columns: []const u8, comptime joins: []const u8, comptime operation: []const u8) []const u8 {
    return "SELECT " ++ columns ++ " FROM action_operation a @mysql_unique(parent_operation_id) JOIN model_output_item tool_call ON tool_call.operation_id=a.parent_operation_id AND tool_call.call_ordinal=a.call_ordinal " ++ joins ++
        "WHERE a.parent_operation_id=" ++ operation ++ " AND " ++ running_action ++ " ORDER BY " ++ runningAt("a") ++ ",a.action_id LIMIT 1";
}

fn pendingAfterSql(comptime columns: []const u8, comptime session: []const u8, comptime cutoff: []const u8) []const u8 {
    return "SELECT " ++ columns ++ " FROM admission @index(admission_session_order) WHERE session_ref=" ++ session ++
        " AND turn_id IS NULL AND admission_id>" ++ cutoff ++ " ORDER BY session_ref,admission_id LIMIT 1";
}

fn excludedByCutoffSql(comptime columns: []const u8, comptime session: []const u8, comptime cutoff: []const u8) []const u8 {
    return "SELECT " ++ columns ++ " FROM admission @index(admission_session_order) WHERE session_ref=" ++ session ++
        " AND turn_id IS NULL AND admission_id<=" ++ cutoff ++ " ORDER BY session_ref DESC,admission_id DESC LIMIT 1";
}

fn stopAfterSql(comptime columns: []const u8, comptime session: []const u8, comptime admission: []const u8) []const u8 {
    return "SELECT " ++ columns ++ " FROM command @index(command_stop_exclusion) WHERE session_ref=" ++ session ++
        " AND admission_cutoff>=" ++ admission ++ " ORDER BY admission_cutoff,stop_position LIMIT 1";
}

const LatestArgs = struct { session: []const u8 };
const work_latest = WorkLatest(LatestArgs, "?1");

fn latestColumnsSql(comptime turn: []const u8, comptime operation: []const u8, comptime session: []const u8) []const u8 {
    const t = turn ++ ".";
    const o = operation ++ ".";
    const birth = if (comptime std.mem.eql(u8, session, work_session_ref)) "work_session.birth_id" else "(SELECT birth_id FROM session WHERE session_ref=" ++ t ++ "session_ref)";
    const remaining = obligation.remainingSql(t ++ "session_ref", birth);
    return t ++ "turn_id," ++ t ++ "operation_id," ++ t ++ "input_cutoff," ++ t ++ "outcome_code," ++ t ++ "outcome_content_id," ++ t ++ "outcome_at," ++ t ++ "outcome_position," ++
        o ++ "purpose AS compaction,coalesce(" ++ o ++ "resolution_code," ++ o ++ "last_failure_code) AS operation_code," ++ o ++ "retry_due_at_ms," ++ o ++ "attempt_ordinal," ++
        o ++ "attempt_at," ++ o ++ "retry_scheduled_at,nullif(" ++ o ++ "resolved_at,0) AS resolved_at," ++
        "(" ++ command_domain.unresolvedModelOperationSql(operation) ++ " AND " ++ command_domain.currentModelOperationSql(operation, turn) ++ ") AS interruptible," ++
        "CASE WHEN EXISTS(SELECT 1 FROM command WHERE selected_turn_id=" ++ t ++ "turn_id) THEN (" ++
        rules.render(command_domain.pendingAdmissionAfterStop(rules.of(session, .{}))) ++ " OR " ++
        "(" ++ remaining ++ " IS NOT NULL)) ELSE 0 END AS stop_remaining," ++
        content_domain.Field.boundedBytes(o ++ "resolution_content_id", Quota.max_bytes, t ++ "outcome_code NOT IN ('completed','cancelled')") ++ " AS diagnostic," ++
        "(SELECT stopped_at FROM command @index(command_stop_turn) WHERE selected_turn_id=" ++ t ++ "turn_id ORDER BY stop_position LIMIT 1) AS stopped_at," ++
        command_domain.retryOfferSql(turn, operation) ++ " AS retry_offer";
}

fn WorkLatest(comptime Args: type, comptime session: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ latestColumnsSql("t", "o", session) ++ " " ++ command_domain.latestTurnFromSql(session),
        .Args = Args,
        .Row = WorkLatestRow,
        .cardinality = .each,
    });
}

const WorkLatestRow = struct {
    turn_id: rsql.Positive,
    operation_id: rsql.Positive,
    input_cutoff: rsql.Positive,
    outcome_code: ?Code,
    outcome_content_id: ?rsql.Positive,
    outcome_at: u64,
    outcome_position: ?rsql.Positive,
    compaction: bool,
    operation_code: ?Code,
    retry_due_at_ms: ?u64,
    attempt_ordinal: ?rsql.Positive,
    attempt_at: ?rsql.Positive,
    retry_scheduled_at: ?rsql.Positive,
    resolved_at: ?rsql.Positive,
    interruptible: bool,
    stop_remaining: bool,
    diagnostic: ?rsql.Blob(Quota.max_bytes),
    stopped_at: ?rsql.Positive,
    retry_offer: ?rsql.Positive,
};

pub fn firstApprovalSql(comptime session: []const u8) []const u8 {
    return "SELECT approval.action_id FROM action_operation approval @index(action_operation_open) " ++
        "JOIN model_call source_operation ON source_operation.operation_id=approval.parent_operation_id " ++
        "JOIN turn source_turn ON source_turn.turn_id=source_operation.turn_id " ++
        "WHERE approval.session_ref=" ++ session ++ " AND " ++
        rules.render(action_domain.externalDecisionEligible("approval", "source_turn")) ++ " AND " ++
        "CASE WHEN " ++ rules.render(action_domain.directStop("approval")) ++ " THEN 0 " ++
        "WHEN source_turn.first_admission_id<=coalesce(" ++ rules.render(command_domain.newestStopCutoff(rules.of("approval.session_ref", .{}))) ++
        ",0) THEN NOT " ++ rules.render(action_domain.selectedBySessionStop("approval", "source_operation")) ++ " ELSE 1 END ORDER BY approval.action_id LIMIT 1";
}

const work_approval = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT (" ++ firstApprovalSql("?1") ++ ") AS first_action",
    .Args = struct { session: []const u8 },
    .Row = struct { first_action: ?rsql.Positive },
    .cardinality = .each,
});

const work_actions = WorkActions(struct { operation: u64, session: []const u8 }, "?1", "?2");

fn WorkActions(comptime Args: type, comptime operation: []const u8, comptime session: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT count(*) AS total,@count_where(" ++ unresolved_action ++ ") AS unresolved," ++
            "@count_where(" ++ awaiting_action ++ ") AS awaiting," ++
            "min(CASE WHEN " ++ awaiting_action ++ " THEN a.action_id END) AS first_awaiting," ++
            "(" ++ firstApprovalSql(session) ++ ") AS first_action," ++
            "@count_where(" ++ running_action ++ ") AS running," ++
            latestResolutionAtSql(session, operation) ++ " AS latest_resolution_at," ++
            "@max_where(a.decided_at," ++ decided_action ++ ") AS latest_decision_at " ++
            "FROM action_operation a LEFT JOIN " ++ session_revision_of_action ++ " " ++
            "WHERE a.parent_operation_id=" ++ operation,
        .Args = Args,
        .Row = WorkActionsRow,
        .cardinality = .each,
    });
}

const WorkActionsRow = struct {
    total: u64,
    unresolved: u64,
    awaiting: u64,
    first_awaiting: ?rsql.Positive,
    first_action: ?rsql.Positive,
    running: u64,
    latest_resolution_at: ?rsql.Positive,
    latest_decision_at: ?rsql.Positive,
};

const work_oldest = WorkOldest(struct { operation: u64 }, "?1");

fn WorkOldest(comptime Args: type, comptime operation: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = oldestRunningSql(runningAt("a") ++ " AS attempt_at,a.call_ordinal," ++ reads_domain.call_line_columns("tool_call", "call_name", "call_subject", "call_"), reads_domain.call_line_joins("tool_call", "call_name", "call_subject") ++ " ", operation),
        .Args = Args,
        .Row = WorkOldestRow,
        .cardinality = .each,
    });
}

const WorkOldestRow = struct {
    attempt_at: rsql.Positive,
    call_ordinal: u64,
    call_tool: ?reads_domain.CallTool,
    call_gone_name: ?[32]u8,
    call_rejection: ?tool_proposal.Rejection,
    call_label: ?Bounded(tool_presentation.max_description_bytes),
    call_subject: ?reads_domain.CallSubject,
    call_subject_label: ?Bounded(tool_presentation.max_label_bytes),
};

const pending_session_sql = "(SELECT pending.session_ref FROM admission pending LEFT JOIN turn own ON own.turn_id=pending.turn_id " ++
    "WHERE pending.command_key=?1 AND own.outcome_code IS NULL)";

const pending_operation_sql = "(SELECT CASE WHEN latest.outcome_code IS NULL THEN latest.operation_id END FROM turn latest @index(turn_session_latest) " ++
    "WHERE latest.session_ref=" ++ pending_session_sql ++ " ORDER BY latest.turn_id DESC LIMIT 1)";

const PendingArgs = struct { key: []const u8 };
const pending_latest = WorkLatest(PendingArgs, pending_session_sql);
const pending_actions = WorkActions(PendingArgs, pending_operation_sql, pending_session_sql);
const pending_oldest = WorkOldest(PendingArgs, pending_operation_sql);

const work_queued = rsql.Read(.{
    .sql = pendingAfterSql("admitted_at,CASE WHEN retry_turn_id IS NULL THEN coalesce(admission_position,0) END AS admission_position", "?1", "?2"),
    .Args = struct { session: []const u8, cutoff: u64 },
    .Row = struct { admitted_at: rsql.Positive, admission_position: ?rsql.Positive },
    .cardinality = .each,
});

const work_excluded = rsql.Read(.{
    .sql = excludedByCutoffSql("admission_id,admitted_at", "?1", "?2"),
    .Args = struct { session: []const u8, cutoff: u64 },
    .Row = struct { admission_id: rsql.Positive, admitted_at: rsql.Positive },
    .cardinality = .each,
});

const work_stop = rsql.Read(.{
    .sql = stopAfterSql("stop_position AS position,stopped_at", "?1", "?2"),
    .Args = struct { session: []const u8, admission: u64 },
    .Row = struct { position: rsql.Positive, stopped_at: rsql.Positive },
    .cardinality = .each,
});

const work_session_ref = "work_session.session_ref";
const work_live_operation = "(CASE WHEN work_turn.outcome_code IS NULL THEN work_turn.operation_id END)";
const work_cutoff = "coalesce(" ++ rules.render(command_domain.newestStopCutoff(rules.of(work_session_ref, .{}))) ++ ",0)";

pub fn workColumns() []const u8 {
    return latestColumnsSql("work_turn", "work_operation", work_session_ref) ++ "," ++
        "(" ++ firstApprovalSql(work_session_ref) ++ ") AS first_action," ++
        actionProbeSql("count(*)", work_live_operation, "a.action_id IS NOT NULL") ++ " AS actions_total," ++
        actionProbeSql("count(*)", work_live_operation, unresolved_action) ++ " AS actions_unresolved," ++
        actionProbeSql("count(*)", work_live_operation, awaiting_action) ++ " AS actions_awaiting," ++
        actionProbeSql("min(a.action_id)", work_live_operation, awaiting_action) ++ " AS actions_first_awaiting," ++
        actionProbeSql("count(*)", work_live_operation, running_action) ++ " AS actions_running," ++
        latestResolutionAtSql(work_session_ref, work_live_operation) ++ " AS actions_latest_resolution_at," ++
        "(SELECT max(a.decided_at) FROM action_operation a @mysql_unique(parent_operation_id) JOIN " ++ session_revision_of_action ++ " " ++
        "WHERE a.parent_operation_id=" ++ work_live_operation ++ " AND " ++ decided_action ++ ") AS actions_latest_decision_at," ++
        "work_running.action_id AS running_action," ++ runningAt("work_running") ++ " AS running_at," ++
        reads_domain.call_line_columns("work_running_call", "work_running_name", "work_running_subject", "running_") ++ ",work_running.call_ordinal AS running_call," ++
        rules.render(command_domain.newestStopCutoff(rules.of(work_session_ref, .{}))) ++ " AS stop_cutoff," ++
        "work_queued.admitted_at AS queued_at,CASE WHEN work_queued.retry_turn_id IS NULL THEN coalesce(work_queued.admission_position,0) END AS queued_position," ++
        "work_excluded.admission_id AS excluded_admission,work_excluded.admitted_at AS excluded_at," ++
        "work_stop.command_key IS NOT NULL AS stop_found,work_stop.stop_position AS stop_position,work_stop.stopped_at AS stop_at," ++
        "work_session.obligation_since AS owed_since," ++ obligation.backgroundSql(work_session_ref) ++ " AS background";
}

pub const work_joins = "LEFT JOIN turn work_turn ON work_turn.turn_id=(SELECT t.turn_id " ++ command_domain.latestTurnFromSql(work_session_ref) ++ ") " ++
    "LEFT JOIN model_call work_operation ON work_operation.operation_id=work_turn.operation_id " ++
    "LEFT JOIN action_operation work_running ON work_running.action_id=(" ++ oldestRunningSql("a.action_id", "", work_live_operation) ++ ") " ++
    "LEFT JOIN model_output_item work_running_call ON work_running_call.operation_id=work_running.parent_operation_id " ++
    "AND work_running_call.call_ordinal=work_running.call_ordinal " ++
    reads_domain.call_line_joins("work_running_call", "work_running_name", "work_running_subject") ++ " " ++
    "LEFT JOIN admission work_queued ON work_queued.admission_id=(" ++ pendingAfterSql("admission_id", work_session_ref, work_cutoff) ++ ") " ++
    "LEFT JOIN admission work_excluded ON work_excluded.admission_id=CASE WHEN (" ++ pendingAfterSql("admission_id", work_session_ref, "0") ++
    ")<=" ++ work_cutoff ++ " THEN (" ++ excludedByCutoffSql("admission_id", work_session_ref, work_cutoff) ++ ") END " ++
    "LEFT JOIN command work_stop ON work_stop.command_seq=CASE WHEN work_excluded.admission_id IS NOT NULL THEN (" ++ stopAfterSql("command_seq", work_session_ref, "work_excluded.admission_id") ++ ") END ";

pub const work_rows_source = workRowsSource();
fn workRowsSource() []const u8 {
    return "SELECT work_session.session_ref AS work_ref," ++ workColumns() ++ " FROM session work_session @mysql_primary(session_ref) " ++ work_joins ++
        "WHERE work_session.session_ref IN (?1,?2,?3,?4,?5,?6,?7,?8)";
}
pub const work_rows = rsql.Read(.{
    .sql = page_slots.statement(work_rows_source),
    .Args = page_slots.Args,
    .Row = WithWork(struct { work_ref: SessionText }),
    .cardinality = .each,
});

pub const WorkRows = struct {
    decoded: work_rows.Row = undefined,
    reads: []WorkRead = &.{},
    slots: page_slots.PageSlots(error{ CorruptStore, ActionReadFailed }) = .{},

    pub fn queue(rows: *WorkRows, a: anytype, reads: []WorkRead) error{CorruptStore}!void {
        rows.reads = reads;
        try rows.slots.bind("session", reads);
        if (rows.slots.args()) |args| {
            a.readEach(work_rows, args, std.math.maxInt(u64), rows);
        }
    }

    pub fn visit(rows: *WorkRows, row: *const work_rows.Row) bool {
        return rows.slots.keep(rows.take(row));
    }

    fn take(rows: *WorkRows, row: *const work_rows.Row) error{ CorruptStore, ActionReadFailed }!void {
        try rows.reads[try rows.slots.slotOf(row.work_ref.slice())].decode(row);
    }

    pub fn unreadable(rows: *WorkRows) bool {
        return rows.slots.keep(error.CorruptStore);
    }

    pub fn finish(rows: *const WorkRows) error{ CorruptStore, ActionReadFailed }!void {
        return rows.slots.finish();
    }
};

pub const WorkRow = struct {
    turn_id: ?rsql.Positive,
    operation_id: ?rsql.Positive,
    input_cutoff: ?rsql.Positive,
    outcome_code: ?Code,
    outcome_content_id: ?rsql.Positive,
    outcome_at: ?u64,
    outcome_position: ?rsql.Positive,
    compaction: ?bool,
    operation_code: ?Code,
    retry_due_at_ms: ?u64,
    attempt_ordinal: ?rsql.Positive,
    attempt_at: ?rsql.Positive,
    retry_scheduled_at: ?rsql.Positive,
    resolved_at: ?rsql.Positive,
    interruptible: ?bool,
    stop_remaining: ?bool,
    diagnostic: ?rsql.Blob(Quota.max_bytes),
    stopped_at: ?rsql.Positive,
    retry_offer: ?rsql.Positive,
    first_action: ?u64,
    actions_total: ?u64,
    actions_unresolved: ?u64,
    actions_awaiting: ?u64,
    actions_first_awaiting: ?rsql.Positive,
    actions_running: ?u64,
    actions_latest_resolution_at: ?rsql.Positive,
    actions_latest_decision_at: ?rsql.Positive,
    running_action: ?rsql.Positive,
    running_at: ?rsql.Positive,
    running_tool: ?reads_domain.CallTool,
    running_gone_name: ?[32]u8,
    running_rejection: ?tool_proposal.Rejection,
    running_label: ?Bounded(tool_presentation.max_description_bytes),
    running_subject: ?reads_domain.CallSubject,
    running_subject_label: ?Bounded(tool_presentation.max_label_bytes),
    running_call: ?u64,
    stop_cutoff: ?u64,
    queued_at: ?u64,
    queued_position: ?u64,
    excluded_admission: ?u64,
    excluded_at: ?u64,
    stop_found: bool,
    stop_position: ?u64,
    stop_at: ?u64,
    owed_since: ?u64,
    background: ?bool,
};

pub fn WithWork(comptime Head: type) type {
    const head = @typeInfo(Head).@"struct";
    const work = @typeInfo(WorkRow).@"struct";
    const count = head.field_names.len + work.field_names.len;
    var names: [count][]const u8 = undefined;
    var types: [count]type = undefined;
    for (head.field_names, head.field_types, 0..) |name, Field, index| {
        names[index] = name;
        types[index] = Field;
    }
    for (work.field_names, work.field_types, head.field_names.len..) |name, Field, index| {
        names[index] = name;
        types[index] = Field;
    }
    const attrs: [count]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, &names, &types, &attrs);
}

comptime {
    const made = @typeInfo(WithWork(struct {})).@"struct";
    const work = @typeInfo(WorkRow).@"struct";
    std.debug.assert(made.field_names.len == work.field_names.len);
    for (made.field_names, made.field_types, work.field_names, work.field_types) |name, Field, want, Want| {
        std.debug.assert(std.mem.eql(u8, name, want) and Field == Want);
    }
}

fn checkWorkFields(comptime Row: type) void {
    const work = @typeInfo(WorkRow).@"struct";
    for (work.field_names, work.field_types) |name, Field| {
        if (!@hasField(Row, name) or @FieldType(Row, name) != Field) @compileError(@typeName(Row) ++ " lacks the work field " ++ name);
    }
}

pub const work_rows_failures = .{.{ work_rows, error.TurnReadFailed }};

pub const report_failures = .{
    .{ person_message, error.SessionReadFailed },
    .{ first_message, error.CorruptStore },
} ++ work_failures;

pub const work_failures = .{
    .{ work_latest, error.TurnReadFailed },
    .{ work_actions, error.ActionReadFailed },
    .{ work_approval, error.ActionReadFailed },
    .{ command_domain.stop_cutoff, error.SessionStopReadFailed },
    .{ work_queued, error.MessageAdmissionReadFailed },
    .{ work_excluded, error.MessageAdmissionReadFailed },
};

pub const pending_failures = .{
    .{ pending_latest, error.TurnReadFailed },
    .{ pending_actions, error.ActionReadFailed },
};

fn runReport(a: anytype) !void {
    return store_access.runNamed(a, report_failures, error.CorruptStore);
}

pub const WorkRead = struct {
    session: []const u8,
    stage: Stage = .latest,
    count: reads_domain.RowCount = .{},
    ahead: ?[2]reads_domain.RowCount = null,
    approval: reads_domain.First(work_approval.Row) = .{},
    inputs: session_work.Inputs = .{ .now_ms = 0, .created_at = 0 },
    code: Code = .{},
    outcome_content_id: ?u64 = null,
    cause: Code = .{},
    description: ?Bounded(tool_presentation.max_description_bytes) = null,
    cutoff: u64 = 0,

    const Stage = enum { latest, actions, oldest, cutoff, queued, excluded, stop, owed, done };

    pub fn queue(w: *WorkRead, a: anytype) bool {
        if (w.stage == .latest and w.ahead != null) return false;
        switch (w.stage) {
            .latest => reads_domain.readFirst(a, work_latest, .{ .session = w.session }, w),
            .actions => reads_domain.readFirst(a, work_actions, .{ .operation = w.inputs.latest.?.operation_id, .session = w.session }, w),
            .oldest => reads_domain.readFirst(a, work_oldest, .{ .operation = w.inputs.latest.?.operation_id }, w),
            .cutoff => {
                if (w.cutoffApprovalDue()) a.readEach(work_approval, .{ .session = w.session }, 1, &w.approval);
                reads_domain.readFirst(a, command_domain.stop_cutoff, .{ .session = w.session }, w);
            },
            .queued => reads_domain.readFirst(a, work_queued, .{ .session = w.session, .cutoff = w.cutoff }, w),
            .excluded => reads_domain.readFirst(a, work_excluded, .{ .session = w.session, .cutoff = w.cutoff }, w),
            .stop => reads_domain.readFirst(a, work_stop, .{ .session = w.session, .admission = w.inputs.excluded.?.admission }, w),
            .owed => reads_domain.readFirst(a, obligation.read, .{ .session = w.session }, w),
            .done => return false,
        }
        return true;
    }

    pub fn queuePending(w: *WorkRead, a: anytype, key: []const u8) void {
        std.debug.assert(w.stage == .latest);
        w.count = .{};
        w.ahead = @splat(.{});
        a.readEach(pending_latest, .{ .key = key }, 1, w);
        a.readEach(pending_actions, .{ .key = key }, 1, w);
        a.readEach(pending_oldest, .{ .key = key }, 1, w);
    }

    pub fn visit(w: *WorkRead, row: anytype) bool {
        return reads_domain.countRow(w.rowCount(@TypeOf(row.*)), w, row);
    }

    fn rowCount(w: *WorkRead, comptime Row: type) *reads_domain.RowCount {
        if (w.ahead) |*ahead| {
            if (Row == WorkActionsRow) return &ahead[0];
            if (Row == WorkOldestRow) return &ahead[1];
        }
        return &w.count;
    }

    pub fn advanceFor(w: *WorkRead, session: []const u8) !void {
        w.session = session;
        try w.advance();
    }

    pub fn advance(w: *WorkRead) !void {
        if (w.stage == .cutoff and w.cutoffApprovalDue()) {
            const row = w.approval.row orelse return error.ActionReadFailed;
            w.takeApproval(row.first_action);
        }
        if (w.stage == .latest) if (w.ahead) |ahead| {
            try w.step(w.count);
            if (w.stage == .actions) try w.step(ahead[0]);
            if (w.stage == .oldest) try w.step(ahead[1]);
            return;
        };
        try w.step(w.count);
    }

    fn step(w: *WorkRead, count: reads_domain.RowCount) !void {
        const found = try count.found();
        w.stage = switch (w.stage) {
            .latest => if (found and w.inputs.latest.?.terminal == null) .actions else .cutoff,
            .actions => if (!found) return error.ActionReadFailed else if (w.inputs.latest.?.actions.running != 0) .oldest else .done,
            .oldest => if (!found) return error.CorruptStore else .done,
            .stop => if (!found) return error.CorruptStore else .owed,
            .cutoff => .queued,
            .queued => if (found) .done else if (w.cutoff == 0) .owed else .excluded,
            .excluded => if (found) .stop else .owed,
            .owed => if (!found) return error.CorruptStore else .done,
            .done => .done,
        };
    }

    pub fn keep(w: *WorkRead, row: anytype) error{CorruptStore}!void {
        const Row = @TypeOf(row.*);
        if (Row == WorkLatestRow) return w.keepLatest(row);
        if (Row == WorkActionsRow) {
            w.takeApproval(row.first_action);
            const turn = if (w.inputs.latest) |*latest| latest else return;
            if (turn.terminal != null) return;
            turn.actions = .{
                .total = row.total,
                .unresolved = row.unresolved,
                .awaiting = row.awaiting,
                .first_awaiting = optional(row.first_awaiting),
                .running = row.running,
                .latest_resolution_at = optional(row.latest_resolution_at),
                .latest_decision_at = optional(row.latest_decision_at),
            };
        } else if (Row == WorkOldestRow) {
            w.description = try reads_domain.StoredCall.of(row, "call_").text();
            w.inputs.latest.?.actions.oldest_running = .{ .at = row.attempt_at.get(), .call = row.call_ordinal, .description = null };
        } else if (Row == command_domain.stop_cutoff.Row) {
            w.cutoff = row.admission_cutoff;
        } else if (Row == work_queued.Row) {
            w.inputs.oldest_pending = .{ .at = row.admitted_at.get(), .position = optional(row.admission_position) };
        } else if (Row == work_excluded.Row) {
            w.inputs.excluded = .{ .admission = row.admission_id.get(), .stop_position = undefined, .stop_at = undefined };
        } else if (Row == work_stop.Row) {
            const excluded = &w.inputs.excluded.?;
            excluded.stop_position = row.position.get();
            excluded.stop_at = row.stopped_at.get();
        } else if (Row == obligation.read.Row) {
            w.inputs.owed_since = optional(row.owed_since);
            w.inputs.background = row.background;
        } else @compileError("WorkRead reads no " ++ @typeName(Row));
    }

    fn keepLatest(w: *WorkRead, row: *const WorkLatestRow) error{CorruptStore}!void {
        w.inputs.retry_offer = optional(row.retry_offer);
        var turn: session_work.Inputs.Turn = .{
            .turn_id = row.turn_id.get(),
            .operation_id = row.operation_id.get(),
            .input_cutoff = row.input_cutoff.get(),
            .compaction = row.compaction,
            .stopped_at = optional(row.stopped_at),
            .interruptible = row.interruptible,
            .stop_remaining = row.stop_remaining,
            .op = undefined,
        };
        if (row.resolved_at) |at| {
            const resolution = row.operation_code orelse return error.CorruptStore;
            turn.op = .{ .resolved = .{ .resolution = turn_policy.Resolution.parse(resolution.slice()), .at = at.get() } };
        } else if ((row.retry_due_at_ms orelse 0) == 0) {
            turn.op = .{ .in_flight = .{ .attempt_at = (row.attempt_at orelse return error.CorruptStore).get() } };
        } else {
            w.cause = row.operation_code orelse return error.CorruptStore;
            if (w.cause.len == 0) return error.CorruptStore;
            turn.op = .{ .waiting = .{
                .scheduled_at = (row.retry_scheduled_at orelse return error.CorruptStore).get(),
                .due_at_ms = row.retry_due_at_ms.?,
                .cause = "",
                .attempt = (row.attempt_ordinal orelse return error.CorruptStore).get(),
            } };
        }
        if (row.outcome_code) |*code| {
            w.code = code.*;
            w.outcome_content_id = optional(row.outcome_content_id);
            turn.terminal = .{
                .outcome = switch (try TurnOutcome.decode(code.slice(), if (row.outcome_content_id) |id| @intCast(id.get()) else null)) {
                    .completed => .completed,
                    .cancelled => .cancelled,
                    .retry_exhausted, .resource_exceeded, .failed => .failed,
                },
                .code = "",
                .at = if (row.outcome_at == 0) return error.CorruptStore else row.outcome_at,
                .position = (row.outcome_position orelse return error.CorruptStore).get(),
                .resets_at = session_work.quotaResetsAt(code.slice(), if (row.diagnostic) |*bytes| bytes.slice() else null),
            };
        }
        w.inputs.latest = turn;
    }

    pub fn outcome(w: *const WorkRead) ?struct { code: []const u8, content_id: ?u64 } {
        const turn = w.inputs.latest orelse return null;
        if (turn.terminal == null) return null;
        return .{ .code = w.code.slice(), .content_id = w.outcome_content_id };
    }

    pub fn work(w: *const WorkRead, created_at: u64, now_ms: u64) error{CorruptStore}!session_work.Work {
        std.debug.assert(w.stage == .done);
        var inputs = w.inputs;
        inputs.created_at = created_at;
        inputs.now_ms = now_ms;
        if (inputs.latest) |*turn| {
            if (turn.terminal) |*terminal| terminal.code = w.code.slice();
            switch (turn.op) {
                .waiting => |*waiting| waiting.cause = w.cause.slice(),
                .in_flight, .resolved => {},
            }
            if (turn.actions.oldest_running) |*running| running.description = if (w.description) |*text| text.slice() else null;
        }
        return session_work.derive(inputs);
    }

    fn cutoffApprovalDue(w: *const WorkRead) bool {
        return w.ahead == null and w.inputs.latest != null;
    }

    fn takeApproval(w: *WorkRead, first: ?rsql.Positive) void {
        w.inputs.first_action = optional(first);
    }

    pub fn decode(w: *WorkRead, row: anytype) error{ CorruptStore, ActionReadFailed }!void {
        comptime checkWorkFields(@TypeOf(row.*));
        std.debug.assert(w.stage == .latest and w.ahead == null);
        while (w.stage != .done) {
            var count: reads_domain.RowCount = .{};
            switch (w.stage) {
                .latest => if (row.turn_id != null) feed(w, &count, latestRow(row)),
                .actions => feed(w, &count, actionsRow(row)),
                .oldest => if (row.running_action != null) feed(w, &count, oldestRow(row)),
                .cutoff => {
                    if (w.cutoffApprovalDue()) w.takeApproval(try optionalPositive(row.first_action));
                    if (row.stop_cutoff) |cutoff| feed(w, &count, @as(error{CorruptStore}!command_domain.stop_cutoff.Row, .{ .admission_cutoff = cutoff }));
                },
                .queued => if (row.queued_at != null) feed(w, &count, queuedRow(row)),
                .excluded => if (row.excluded_admission != null) feed(w, &count, excludedRow(row)),
                .stop => if (row.stop_found) feed(w, &count, stopRow(row)),
                .owed => feed(w, &count, owedRow(row)),
                .done => unreachable,
            }
            try w.step(count);
        }
    }

    fn feed(w: *WorkRead, count: *reads_domain.RowCount, built: anytype) void {
        const stage_row = built catch |err| {
            count.rows += 1;
            count.failure = err;
            return;
        };
        _ = reads_domain.countRow(count, w, &stage_row);
    }

    fn latestRow(row: anytype) error{CorruptStore}!WorkLatestRow {
        return .{
            .turn_id = row.turn_id orelse return error.CorruptStore,
            .operation_id = row.operation_id orelse return error.CorruptStore,
            .input_cutoff = row.input_cutoff orelse return error.CorruptStore,
            .outcome_code = row.outcome_code,
            .outcome_content_id = row.outcome_content_id,
            .outcome_at = row.outcome_at orelse return error.CorruptStore,
            .outcome_position = row.outcome_position,
            .compaction = row.compaction orelse return error.CorruptStore,
            .operation_code = row.operation_code,
            .retry_due_at_ms = row.retry_due_at_ms,
            .attempt_ordinal = row.attempt_ordinal,
            .attempt_at = row.attempt_at,
            .retry_scheduled_at = row.retry_scheduled_at,
            .resolved_at = row.resolved_at,
            .interruptible = row.interruptible orelse return error.CorruptStore,
            .stop_remaining = row.stop_remaining orelse return error.CorruptStore,
            .diagnostic = row.diagnostic,
            .stopped_at = row.stopped_at,
            .retry_offer = row.retry_offer,
        };
    }

    fn actionsRow(row: anytype) error{CorruptStore}!WorkActionsRow {
        return .{
            .total = row.actions_total orelse return error.CorruptStore,
            .unresolved = row.actions_unresolved orelse return error.CorruptStore,
            .awaiting = row.actions_awaiting orelse return error.CorruptStore,
            .first_awaiting = row.actions_first_awaiting,
            .first_action = try optionalPositive(row.first_action),
            .running = row.actions_running orelse return error.CorruptStore,
            .latest_resolution_at = row.actions_latest_resolution_at,
            .latest_decision_at = row.actions_latest_decision_at,
        };
    }

    fn oldestRow(row: anytype) error{CorruptStore}!WorkOldestRow {
        return .{
            .attempt_at = row.running_at orelse return error.CorruptStore,
            .call_ordinal = row.running_call orelse return error.CorruptStore,
            .call_tool = row.running_tool,
            .call_gone_name = row.running_gone_name,
            .call_rejection = row.running_rejection,
            .call_label = row.running_label,
            .call_subject = row.running_subject,
            .call_subject_label = row.running_subject_label,
        };
    }

    fn queuedRow(row: anytype) error{CorruptStore}!work_queued.Row {
        return .{
            .admitted_at = try requiredPositive(row.queued_at),
            .admission_position = try optionalPositive(row.queued_position),
        };
    }

    fn excludedRow(row: anytype) error{CorruptStore}!work_excluded.Row {
        return .{
            .admission_id = try requiredPositive(row.excluded_admission),
            .admitted_at = try requiredPositive(row.excluded_at),
        };
    }

    fn stopRow(row: anytype) error{CorruptStore}!work_stop.Row {
        return .{
            .position = try requiredPositive(row.stop_position),
            .stopped_at = try requiredPositive(row.stop_at),
        };
    }

    fn owedRow(row: anytype) error{CorruptStore}!obligation.read.Row {
        return .{ .owed_since = try optionalPositive(row.owed_since), .background = row.background orelse return error.CorruptStore };
    }
};

const optional = rsql.Positive.optional;

fn optionalPositive(value: ?u64) error{CorruptStore}!?rsql.Positive {
    const present = value orelse return null;
    if (present == 0 or present > std.math.maxInt(i64)) return error.CorruptStore;
    return rsql.Positive.of(present);
}

fn requiredPositive(value: ?u64) error{CorruptStore}!rsql.Positive {
    return (try optionalPositive(value)) orelse return error.CorruptStore;
}

pub fn readWorks(a: anytype, works: []WorkRead) !void {
    while (true) {
        var queued = false;
        for (works) |*w| queued = w.queue(a) or queued;
        if (!queued) return;
        try runReport(a);
        for (works) |*w| try w.advance();
    }
}

const report_reply = @import("../../session_report_reply.zig");
pub const ReportReply = report_reply.Reply(SessionReportCapture);
pub fn Watched(comptime Visitor: type) type {
    return struct {
        visitor: Visitor,
        failed: bool = false,

        const Child = @typeInfo(Visitor).pointer.child;

        pub fn Result(comptime method: []const u8) type {
            return @typeInfo(@TypeOf(@field(Child, method))).@"fn".return_type.?;
        }

        pub fn call(w: *@This(), comptime method: []const u8, args: anytype) Result(method) {
            return @call(.auto, @field(Child, method), .{w.visitor} ++ args) catch |err| {
                w.failed = true;
                return err;
            };
        }
    };
}

const page_memory = if (@import("builtin").is_test) std.testing.allocator else std.heap.page_allocator;

pub const FullPages = struct {
    const Watcher = *Watched(*FullPages);
    const lists = blk: {
        var types: []const type = &.{};
        for (full_runs) |run| for (run) |L| {
            types = types ++ .{L};
        };
        break :blk types;
    };
    const TextAt = struct { offset: usize, value: session_report.Text };

    reply: *ReportReply,
    watched: Watched(*FullPages) = undefined,
    headers: Headers(Watcher) = undefined,
    session: []const u8,
    list: session_report.FullList = .session_revisions,
    after: full_revisions.Args = undefined,
    more: bool = false,
    fragments: std.ArrayList(u8) = .empty,
    texts: std.ArrayList(TextAt) = .empty,
    next: usize = 0,
    offset: usize = 0,
    buffer: [content_domain.verified_window_bytes]u8 = undefined,
    windows: ?content_domain.Windows = null,

    pub fn deinit(self: *FullPages) void {
        self.reply.capture.deferred = null;
        self.fragments.deinit(page_memory);
        self.texts.deinit(page_memory);
    }

    pub fn fullOpen(self: *FullPages, list: session_report.FullList) !void {
        try self.reply.fullOpen(list);
    }

    pub fn fullRow(self: *FullPages, row: *const session_report.FullRow, _: *FullText) !void {
        try self.reply.fullRow(row, self);
    }

    pub fn stream(self: *FullPages, value: session_report.Text, _: anytype) !void {
        if (value.length == 0) return;
        try self.texts.append(page_memory, .{ .offset = self.fragments.items.len, .value = value });
        self.reply.capture.deferred = &self.fragments;
    }

    pub fn start(self: *FullPages, a: *EdgeReadAccess) !void {
        self.watched = .{ .visitor = self };
        self.after = .{ .session = self.session };
        try self.watched.call("fullOpen", .{self.list});
        self.queue(a);
    }

    fn queue(self: *FullPages, a: *EdgeReadAccess) void {
        if (self.list == .session_revisions) {
            const chunk = a.lane.reportScratch(RevisionChunk(Watcher));
            chunk.* = .{ .a = a, .watched = &self.watched, .after = self.after };
            a.readEach(full_revisions, self.after, full_revisions.limit, chunk);
            return;
        }
        inline for (lists) |L| if (self.list == L.list) {
            const run = a.lane.reportScratch(ListRun(L, Watcher));
            if (!self.more) {
                self.headers = .{ .watched = &self.watched, .lists = &.{L.list} };
                run.* = .{ .after = .{ .session = self.session }, .status = .{ .previous = null } };
                if (@hasDecl(L, "First")) L.queueFirst(a, self.session, &run.first_read);
            }
            run.status = .{ .previous = null, .queued = true };
            run.chunk = .{ .a = a, .watched = &self.watched, .headers = &self.headers, .list = 0, .first = &run.first, .state = &run.state, .status = &run.status, .after = run.after };
            a.readEach(L.S, run.after, L.S.limit, &run.chunk);
            return;
        };
        unreachable;
    }

    fn finishPage(self: *FullPages, a: *EdgeReadAccess) !void {
        if (self.list == .session_revisions) {
            const chunk = a.lane.reportScratch(RevisionChunk(Watcher));
            if (chunk.failure) |err| return err;
            if (chunk.tail) |*tail| try tail.visit(a, &self.watched);
            self.after = chunk.after;
            self.more = chunk.more;
            return;
        }
        inline for (lists) |L| if (self.list == L.list) {
            const run = a.lane.reportScratch(ListRun(L, Watcher));
            if (@hasDecl(L, "First") and !self.more) try L.checkFirst(&run.first_read);
            if (run.chunk.failure) |err| return err;
            try self.headers.open(0);
            for (run.chunk.kept[0..run.chunk.count]) |*row| try run.chunk.emit(row);
            run.after = run.chunk.after;
            self.more = run.status.more;
            return;
        };
        unreachable;
    }

    pub fn failure(self: *FullPages) anyerror {
        inline for (lists) |L| if (self.list == L.list) return L.failed;
        return error.SessionReadFailed;
    }

    pub fn receive(self: *FullPages, access: anytype) !bool {
        const capture = self.reply.capture;
        if (self.windows) |*windows| {
            const bytes = try windows.window();
            try self.watched.call("window", .{bytes});
            if (try windows.next(access)) return false;
            self.windows = null;
        } else {
            try self.finishPage(&access.reader);
            capture.deferred = null;
        }
        if (self.next < self.texts.items.len) {
            const text = self.texts.items[self.next];
            try self.watched.call("appendTo", .{text.offset});
            self.next += 1;
            self.windows = .{ .content_id = text.value.id, .reference = .{ .length = text.value.length, .digest = text.value.digest }, .buffer = &self.buffer };
            if (!try self.windows.?.next(access)) unreachable;
            return false;
        }
        try self.watched.call("appendTo", .{self.fragments.items.len});
        self.fragments.clearRetainingCapacity();
        self.texts.clearRetainingCapacity();
        self.next = 0;
        self.offset = 0;
        if (!self.more) {
            if (self.list == .tool_results) {
                try self.watched.call("end", .{});
                return true;
            }
            self.list = @fromBackingInt(@backingInt(self.list) + 1);
        }
        self.queue(&access.reader);
        return false;
    }

    pub fn appendTo(self: *FullPages, limit: usize) !void {
        try self.reply.capture.append(self.fragments.items[self.offset..limit]);
        self.offset = limit;
    }

    pub fn window(self: *FullPages, bytes: []const u8) !void {
        try self.reply.writeTextWindow(bytes);
    }

    pub fn end(self: *FullPages) !void {
        try self.reply.fullEnd();
        try self.reply.tail();
    }
};

pub fn readFull(a: *EdgeReadAccess, session_ref: []const u8, watched: anytype) !void {
    try watched.call("fullOpen", .{session_report.FullList.session_revisions});
    try readRevisions(a, session_ref, watched);
    inline for (full_runs) |run| try readRun(a, run, session_ref, watched);
    try watched.call("fullEnd", .{});
}

pub const FullText = struct {
    a: *EdgeReadAccess,
    failed: bool = false,

    pub fn stream(text: *FullText, value: session_report.Text, sink: anytype) !void {
        var forward: Forward(@TypeOf(sink)) = .{ .sink = sink };
        content_domain.streamVerified(text.a, value.id, .{ .length = value.length, .digest = value.digest }, &forward) catch |err| {
            if (!forward.failed) text.failed = true;
            return err;
        };
    }

    fn Forward(comptime Sink: type) type {
        return struct {
            sink: Sink,
            failed: bool = false,

            pub fn write(forward: *@This(), bytes: []const u8) !void {
                forward.sink.write(bytes) catch |err| {
                    forward.failed = true;
                    return err;
                };
            }
        };
    }
};

fn visitRow(a: *EdgeReadAccess, watched: anytype, values: *const session_report.FullRow) RowError(@TypeOf(watched))!void {
    var text: FullText = .{ .a = a };
    watched.visitor.fullRow(values, &text) catch |err| {
        if (!text.failed) watched.failed = true;
        return err;
    };
}

fn RowError(comptime Watcher: type) type {
    const Visitor = @FieldType(@typeInfo(Watcher).pointer.child, "visitor");
    return @typeInfo(@TypeOf(@as(Visitor, undefined).fullRow(@as(*const session_report.FullRow, undefined), @as(*FullText, undefined)))).error_union.error_set;
}

fn OpenError(comptime Watcher: type) type {
    return @typeInfo(@typeInfo(Watcher).pointer.child.Result("fullOpen")).error_union.error_set;
}

pub const full_runs = .{ .{Messages}, .{ Conversation, Turns, Operations }, .{Calls}, .{Actions}, .{ Decisions, Stops, Interruptions, Results } };

pub const full_pages = blk: {
    var statements: []const type = &.{full_revisions};
    for (full_runs) |run| for (run) |L| {
        statements = statements ++ .{L.S};
    };
    break :blk statements;
};

const chunk_rows = 256;

fn takes(comptime kept_rows: u8) u16 {
    return if (kept_rows == 0) chunk_rows else kept_rows;
}

const ListStatus = struct {
    previous: ?*const ListStatus,
    done: bool = false,
    queued: bool = false,
    more: bool = false,
    kept: bool = false,
    failed: bool = false,
    empty: bool = false,

    fn finished(list: *const ListStatus) bool {
        if (list.done) return true;
        return (list.queued or list.empty) and list.previousFinished() and !list.more and !list.kept and !list.failed;
    }

    fn previousFinished(list: *const ListStatus) bool {
        return if (list.previous) |previous| previous.finished() else true;
    }
};

fn Headers(comptime Watcher: type) type {
    return struct {
        watched: Watcher,
        lists: []const session_report.FullList,
        opened: usize = 0,

        fn open(headers: *@This(), list: usize) OpenError(Watcher)!void {
            while (headers.opened <= list) : (headers.opened += 1) try headers.watched.call("fullOpen", .{headers.lists[headers.opened]});
        }
    };
}

fn checkList(comptime L: type) void {
    if (comptime listError(L)) |message| @compileError(message);
}

pub fn listError(comptime L: type) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        const required = [_][]const u8{ "S", "failed", "list", "kept_rows", "values" };
        const groups = [_][]const []const u8{ &.{ "State", "check" }, &.{ "First", "FirstRead", "queueFirst", "checkFirst" } };
        for (@typeInfo(L).@"struct".decl_names) |name| {
            var known = false;
            for (required) |each| known = known or std.mem.eql(u8, each, name);
            for (groups) |group| for (group) |each| {
                known = known or std.mem.eql(u8, each, name);
            };
            if (!known) return "a Full list declares only its statement, failed, list, kept_rows, values and its hooks, not " ++ name ++ ": " ++ @typeName(L);
        }
        for (required) |name| if (!declares(L, name)) return "a Full list declares pub " ++ name ++ ": " ++ @typeName(L);
        for (groups) |group| {
            const present = declares(L, group[0]);
            for (group) |name| {
                if (declares(L, name) != present) return "a Full list declares all of a group of hooks or none: " ++ name ++ " in " ++ @typeName(L);
            }
        }
        return null;
    }
}

fn declares(comptime L: type, comptime name: []const u8) bool {
    for (@typeInfo(L).@"struct".decl_names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

const ErrorOf = @import("../../error_set.zig").Of;

fn ListState(comptime L: type) type {
    return if (@hasDecl(L, "State")) L.State else struct {};
}

fn ListFirst(comptime L: type) type {
    return if (@hasDecl(L, "First")) L.First else void;
}

fn CheckError(comptime L: type) type {
    return if (@hasDecl(L, "check")) ErrorOf(L.check) else error{};
}

fn CheckFirstError(comptime L: type) type {
    return if (@hasDecl(L, "checkFirst")) ErrorOf(L.checkFirst) else error{};
}

fn Chunk(comptime L: type, comptime Watcher: type) type {
    comptime {
        checkList(L);
        if (!@hasDecl(L.S, "page_walk")) @compileError("a Full list's statement is an rsql.Page: " ++ @typeName(L));
        if (L.S.take != takes(L.kept_rows)) @compileError("a Full list's Page takes takes(kept_rows) rows: " ++ @typeName(L));
    }
    return struct {
        const Row = L.S.Row;
        const Failure = error{CorruptStore} || ErrorOf(L.values) || CheckError(L) || RowError(Watcher) || OpenError(Watcher);

        a: *EdgeReadAccess,
        watched: Watcher,
        headers: *Headers(Watcher),
        list: usize,
        first: *bool,
        state: *ListState(L),
        status: *ListStatus,
        after: L.S.Args,
        rows: u16 = 0,
        ready: ?bool = null,
        decoded: Row = undefined,
        kept: [L.kept_rows]Row = undefined,
        count: u8 = 0,
        failure: ?Failure = null,

        pub fn visit(chunk: *@This(), row: *const Row) bool {
            const ready = chunk.ready orelse chunk.status.previousFinished();
            chunk.ready = ready;
            if (!ready) return false;
            const next = L.S.next(chunk.after, row) orelse {
                chunk.failure = error.CorruptStore;
                chunk.status.failed = true;
                return false;
            };
            if (chunk.rows == L.S.take) {
                chunk.status.more = true;
                return false;
            }
            chunk.rows += 1;
            chunk.after = next;
            chunk.take(row) catch |err| {
                chunk.failure = err;
                chunk.status.failed = true;
                return false;
            };
            return true;
        }

        fn take(chunk: *@This(), row: *const Row) Failure!void {
            if (@hasDecl(L, "check")) try L.check(chunk.state, row);
            if (L.kept_rows == 0) return chunk.emit(row);
            chunk.kept[chunk.count] = row.*;
            chunk.count += 1;
            chunk.status.kept = true;
        }

        fn emit(chunk: *@This(), row: *const Row) Failure!void {
            try chunk.headers.open(chunk.list);
            chunk.first.* = false;
            const values = try L.values(chunk.a, row, chunk.state);
            try visitRow(chunk.a, chunk.watched, &values);
        }
    };
}

fn ListRun(comptime L: type, comptime Watcher: type) type {
    return struct {
        state: ListState(L) = .{},
        first: bool = true,
        after: L.S.Args,
        status: ListStatus,
        chunk: Chunk(L, Watcher) = undefined,
        first_read: ListFirst(L) = undefined,
        first_queued: bool = false,
        begun: bool = false,
    };
}

fn RunState(comptime Ls: anytype, comptime Watcher: type) type {
    var types: [Ls.len]type = undefined;
    for (Ls, 0..) |L, i| types[i] = ListRun(L, Watcher);
    const list = types;
    return @Tuple(&list);
}

fn RunError(comptime Ls: anytype, comptime Watcher: type) type {
    var set = ErrorOf(EdgeReadAccess.run);
    for (Ls) |L| set = set || @TypeOf(L.failed) || Chunk(L, Watcher).Failure || CheckFirstError(L);
    return set;
}

pub noinline fn readRun(a: *EdgeReadAccess, comptime Ls: anytype, session_ref: []const u8, watched: anytype) !void {
    comptime for (0..Ls.len - 1) |i| std.debug.assert(Ls[i].kept_rows == 0);
    const Watcher = @TypeOf(watched);
    const tags = comptime blk: {
        var list: [Ls.len]session_report.FullList = undefined;
        for (Ls, 0..) |L, i| list[i] = L.list;
        const result = list;
        break :blk result;
    };
    var headers: Headers(Watcher) = .{ .watched = watched, .lists = &tags };
    const lists = a.lane.reportScratch(RunState(Ls, Watcher));
    inline for (0..Ls.len) |i| lists[i] = .{
        .after = .{ .session = session_ref },
        .status = .{ .previous = if (i == 0) null else &lists.*[i - 1].status },
    };
    var current: usize = 0;
    while (current < Ls.len) {
        var ahead = false;
        inline for (0..Ls.len) |i| if (i == current) {
            ahead = lists.*[i].first;
        };
        inline for (Ls, 0..) |L, i| if (i >= current) {
            const list = &lists.*[i];
            list.status.queued = false;
            if (!list.status.empty and (i == current or ahead)) {
                list.status.queued = true;
                list.status.more = false;
                list.status.kept = false;
                list.status.failed = false;
                if (@hasDecl(L, "First") and !list.begun and !list.first_queued) {
                    L.queueFirst(a, session_ref, &list.first_read);
                    list.first_queued = true;
                }
                list.chunk = .{ .a = a, .watched = watched, .headers = &headers, .list = i, .first = &list.first, .state = &list.state, .status = &list.status, .after = list.after };
                a.readEach(L.S, list.after, L.S.limit, &list.chunk);
            }
        };
        a.run() catch |err| return runFailure(a, Ls, Watcher, lists, current, err);
        var blocked = false;
        inline for (Ls, 0..) |L, i| if (i >= current) {
            const list = &lists.*[i];
            if (!list.status.queued and !list.status.empty) {
                blocked = true;
            } else if (blocked or !list.status.previousFinished()) {
                blocked = true;
                if (list.status.queued and list.chunk.ready == null) list.status.empty = true;
            } else {
                if (@hasDecl(L, "checkFirst") and !list.begun) try L.checkFirst(&list.first_read);
                list.begun = true;
                if (list.status.queued) {
                    if (list.chunk.failure) |err| return err;
                    try headers.open(i);
                    for (list.chunk.kept[0..list.chunk.count]) |*row| try list.chunk.emit(row);
                    list.after = list.chunk.after;
                } else try headers.open(i);
                if (list.status.more) {
                    blocked = true;
                    current = i;
                } else {
                    list.status.done = true;
                    current = i + 1;
                }
            }
        };
    }
}

fn runFailure(a: *const EdgeReadAccess, comptime Ls: anytype, comptime Watcher: type, lists: *RunState(Ls, Watcher), current: usize, err: RunError(Ls, Watcher)) RunError(Ls, Watcher) {
    if (!store_access.statementRefused(err)) return err;
    var failed: ?usize = null;
    inline for (Ls, 0..) |L, i| if (failed == null and i >= current and lists[i].status.queued) {
        if (a.failedOn(L.S) or failedOnFirst(a, L)) failed = i;
    };
    const index = failed orelse return err;
    inline for (Ls, 0..) |L, i| if (i >= current and i <= index) {
        const list = &lists[i];
        if (i == index) return list.chunk.failure orelse L.failed;
        if (@hasDecl(L, "checkFirst") and !list.begun) L.checkFirst(&list.first_read) catch |check| return check;
        if (list.chunk.failure) |row| return row;
    };
    unreachable;
}

fn failedOnFirst(a: *const EdgeReadAccess, comptime L: type) bool {
    return if (@hasDecl(L, "FirstRead")) a.failedOn(L.FirstRead) else false;
}

fn stored(field: content_domain.Field, owner: ?content_value.Owner) error{CorruptStore}!session_report.Stored {
    const found = switch (field) {
        .present => |found| found,
        .unavailable => return .unavailable,
    };
    return switch (try content_parts.publicValue(&found.metadata, owner)) {
        .text => |reference| .{ .text = .{ .id = found.content_id, .length = reference.length, .digest = reference.digest } },
        .parts => |parts| .{ .parts = parts },
    };
}

fn outcomeContent(row: anytype) error{CorruptStore}!?content_value.Available {
    const field = try content_domain.Field.maybe(row, "outcome") orelse return null;
    return try content_parts.publicAvailable(field, null);
}

fn readEarlier(a: *EdgeReadAccess, earlier: []const session_report.Text) !void {
    if (a.lane.unit != null) return;
    for (earlier) |value| try content_domain.streamVerified(a, value.id, .{ .length = value.length, .digest = value.digest }, Discard{});
}

const Discard = struct {
    pub fn write(_: Discard, _: []const u8) error{}!void {}
};

pub const ContentOwner = struct {
    revision: u64,
    field: session_report.RevisionField,

    fn slot(owner: ContentOwner) u64 {
        return owner.revision * 2 + @as(u64, @intCast(@backingInt(owner.field)));
    }

    fn ofSlot(value: u64) ContentOwner {
        return .{ .revision = value / 2, .field = if (value % 2 == 0) .instructions else .output_schema };
    }
};

const RevisionRow = struct {
    revision: rsql.Positive,
    newest: rsql.Positive,
    command_key: Bounded(128),
    workspace: Bounded(workspace_path.max_bytes),
    provider: connection.Name,
    model: Bounded(model_capability.max_model_bytes),
    compaction_trigger: ?rsql.Positive,
    output_reservation: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    label: ?Bounded(tool_presentation.max_label_bytes),
    tools: ?Bounded(tool_set.max_names_bytes),
    loaded_tools: ?Bounded(tool_set.max_names_bytes),
    app_tools: ?Bounded(app_tools.max_names_bytes),
    permission_mode: u8,
    instructions_ref: rsql.Positive,
    instructions_length: ?u64,
    instructions_digest: ?[32]u8,
    instructions_private: ?bool,
    instructions_form: ?u8,
    output_schema_ref: ?rsql.Positive,
    output_schema_length: ?u64,
    output_schema_digest: ?[32]u8,
    output_schema_private: ?bool,
    output_schema_form: ?u8,
    instructions_owner: u64,
    output_schema_owner: ?u64,
};

pub const full_revisions = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .primary_key = "session_revision" },
        .alias = "r",
        .columns = "(SELECT max(revision) FROM session_revision WHERE session_ref=?1) AS newest,r.command_key,r.workspace,r.provider,r.model," ++
            "r.compaction_trigger,r.output_reservation,r.reasoning_effort,r.label," ++ tool_set.namesSql("r.tool_set_id") ++ " AS tools," ++ tool_set.namesSql(tool_set.offeredSetSql("r")) ++ " AS loaded_tools," ++
            tool_set.namesSql("r.app_tool_set_id") ++ " AS app_tools,r.permission_mode," ++
            content_domain.Field.columns("instructions", "r.instructions_content_id") ++ "," ++ content_domain.Field.columns("output_schema", "r.output_schema_content_id") ++ "," ++
            owner_column("instructions") ++ " AS instructions_owner," ++ owner_column("output_schema") ++ " AS output_schema_owner",
        .joins = content_domain.Field.join("instructions", "r.instructions_content_id") ++ content_domain.Field.join("output_schema", "r.output_schema_content_id"),
    }},
    .Row = RevisionRow,
    .take = 2,
});

fn owner_column(comptime field: []const u8) []const u8 {
    const as_instructions = "(SELECT min(revision)*2 FROM session_revision @index(session_revision_instructions) WHERE session_ref=?1 AND instructions_content_id=r." ++ field ++ "_content_id)";
    const as_output_schema = "(SELECT min(revision)*2+1 FROM session_revision @index(session_revision_output_schema) WHERE session_ref=?1 AND output_schema_content_id=r." ++ field ++ "_content_id)";
    const own = if (std.mem.eql(u8, field, "instructions")) as_instructions else as_output_schema;
    const other = if (std.mem.eql(u8, field, "instructions")) as_output_schema else as_instructions;
    return "min(" ++ own ++ ",coalesce(" ++ other ++ "," ++ own ++ "))";
}

fn availableText(field: content_domain.Field) error{CorruptStore}!session_report.AvailableText {
    return switch (try stored(field, null)) {
        .text => |text| .{ .text = text },
        .parts => error.CorruptStore,
        .unavailable => .unavailable,
    };
}

fn revisionContent(field: content_domain.Field, owner: ContentOwner, here: ContentOwner) error{CorruptStore}!session_report.RevisionContent {
    const text = switch (try availableText(field)) {
        .text => |text| text,
        .unavailable => return .unavailable,
    };
    if (owner.slot() == here.slot()) return .{ .text = text };
    return .{ .owned_by = .{ .text = text, .owner = .{ .revision = owner.revision, .field = owner.field } } };
}

const RevisionTail = struct {
    contents: session_report.RevisionContents,

    fn visit(tail: *const RevisionTail, a: *EdgeReadAccess, watched: anytype) !void {
        try visitRow(a, watched, &.{ .revision_contents = tail.contents });
    }

    fn streams(tail: *const RevisionTail) bool {
        const output_schema = if (tail.contents.output_schema) |content| streamsText(content) else false;
        return streamsText(tail.contents.instructions) or output_schema;
    }

    fn streamsText(content: session_report.RevisionContent) bool {
        return content == .text and content.text.length != 0;
    }
};

fn RevisionChunk(comptime Watcher: type) type {
    return struct {
        a: *EdgeReadAccess,
        watched: Watcher,
        after: full_revisions.Args,
        rows: u16 = 0,
        more: bool = false,
        tail: ?RevisionTail = null,
        failure: ?Failure = null,
        decoded: RevisionRow = undefined,
        tools: [tool_defs.max_tools][]const u8 = undefined,
        loaded_tools: [tool_defs.max_tools][]const u8 = undefined,
        app_tools: [app_tools.max_records][]const u8 = undefined,
        label: ?Bounded(tool_presentation.max_label_bytes) = null,

        const Failure = error{CorruptStore} || RowError(Watcher);

        pub fn visit(chunk: *@This(), row: *const RevisionRow) bool {
            const next = full_revisions.next(chunk.after, row) orelse {
                chunk.failure = error.CorruptStore;
                return false;
            };
            if (chunk.rows == full_revisions.take) {
                chunk.more = true;
                return false;
            }
            const tail = chunk.take(row) catch |err| {
                chunk.failure = err;
                return false;
            };
            chunk.rows += 1;
            chunk.after = next;
            if (!tail.streams()) {
                tail.visit(chunk.a, chunk.watched) catch |err| {
                    chunk.failure = err;
                    return false;
                };
                return true;
            }
            chunk.tail = tail;
            chunk.more = row.revision.get() < row.newest.get();
            return false;
        }

        fn take(chunk: *@This(), row: *const RevisionRow) Failure!RevisionTail {
            const revision = row.revision.get();
            const instructions_here: ContentOwner = .{ .revision = revision, .field = .instructions };
            const output_schema_here: ContentOwner = .{ .revision = revision, .field = .output_schema };
            const instructions = try revisionContent(try content_domain.Field.of(row, "instructions"), try ownerOf(row.instructions_owner, instructions_here), instructions_here);
            const output_schema: ?session_report.RevisionContent = if (try content_domain.Field.maybe(row, "output_schema")) |field|
                try revisionContent(field, try ownerOf(row.output_schema_owner orelse return error.CorruptStore, output_schema_here), output_schema_here)
            else
                null;
            try visitRow(chunk.a, chunk.watched, &.{ .revision = try chunk.settings(row) });
            return .{ .contents = .{ .instructions = instructions, .output_schema = output_schema } };
        }

        fn ownerOf(slot: u64, here: ContentOwner) error{CorruptStore}!ContentOwner {
            if (slot > here.slot()) return error.CorruptStore;
            return .ofSlot(slot);
        }

        fn settings(chunk: *@This(), row: *const RevisionRow) error{CorruptStore}!session_report.Revision {
            chunk.label = saved_label.labelWords(row.label);
            return .{
                .revision = row.revision.get(),
                .command_key = row.command_key.slice(),
                .workspace = row.workspace.slice(),
                .provider = row.provider,
                .model = row.model.slice(),
                .compaction_trigger = optional(row.compaction_trigger),
                .output_reservation = row.output_reservation,
                .reasoning_effort = row.reasoning_effort,
                .label = if (chunk.label) |*label| label.slice() else null,
                .tools = try sortedToolNames(if (row.tools) |*names| names.slice() else null, &chunk.tools),
                .loaded_tools = try sortedToolNames(if (row.loaded_tools) |*names| names.slice() else null, &chunk.loaded_tools),
                .app_tools = try sortedToolNames(if (row.app_tools) |*names| names.slice() else null, &chunk.app_tools),
                .permission_mode = try configuration_domain.permissionMode(row.permission_mode),
            };
        }
    };
}

noinline fn readRevisions(a: *EdgeReadAccess, session_ref: []const u8, watched: anytype) !void {
    var after: full_revisions.Args = .{ .session = session_ref };
    const chunk = a.lane.reportScratch(RevisionChunk(@TypeOf(watched)));
    while (true) {
        chunk.* = .{ .a = a, .watched = watched, .after = after };
        a.readEach(full_revisions, after, full_revisions.limit, chunk);
        const ran = store_access.runAs(a, error.SessionReadFailed);
        if (chunk.failure) |err| return err;
        try ran;
        if (chunk.tail) |*tail| try tail.visit(a, watched);
        if (!chunk.more) return;
        after = chunk.after;
    }
}

pub const full_messages = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "admission_position" },
        .alias = "m",
        .columns = "m.admission_id,m.session_ref,m.command_key,m.content_id," ++ content_domain.Field.columns("input", "m.content_id") ++ "," ++
            "m.turn_id,t.operation_id,o.attempt_ordinal,t.outcome_code,t.outcome_content_id," ++ content_domain.Field.columns("outcome", "t.outcome_content_id") ++ "," ++
            "CASE WHEN m.turn_id IS NULL THEN (SELECT stopped.command_key FROM command stopped " ++
            "WHERE stopped.session_ref=m.session_ref AND stopped.admission_cutoff>=m.admission_id " ++
            "ORDER BY stopped.admission_cutoff,stopped.stop_position LIMIT 1) END AS excluding_stop",
        .joins = content_domain.Field.join("input", "m.content_id") ++
            "LEFT JOIN turn t ON t.turn_id=m.turn_id LEFT JOIN model_call o ON o.operation_id=t.operation_id " ++
            content_domain.Field.join("outcome", "t.outcome_content_id"),
    }},
    .Row = struct {
        admission_position: rsql.Positive,
        admission_id: rsql.Positive,
        session_ref: Bounded(session_id.bytes),
        command_key: Bounded(128),
        content_id: rsql.Positive,
        input_ref: rsql.Positive,
        input_length: ?u64,
        input_digest: ?[32]u8,
        input_private: ?bool,
        input_form: ?u8,
        turn_id: ?rsql.Positive,
        operation_id: ?rsql.Positive,
        attempt_ordinal: ?rsql.Positive,
        outcome_code: ?Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        outcome_ref: ?rsql.Positive,
        outcome_length: ?u64,
        outcome_digest: ?[32]u8,
        outcome_private: ?bool,
        outcome_form: ?u8,
        excluding_stop: ?Bounded(128),
    },
    .take = takes(Messages.kept_rows),
});

const unpositioned_message = rsql.Read(.{
    .sql = "SELECT 1 AS found FROM " ++ reads_domain.unpositioned_admission ++ " LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { found: bool },
    .cardinality = .optional,
});

pub const Messages = struct {
    pub const S = full_messages;
    pub const failed = error.MessageReadFailed;
    pub const list = session_report.FullList.messages;
    pub const kept_rows = 4;
    pub const First = unpositioned_message.Result;
    pub const FirstRead = unpositioned_message;
    pub const State = struct { admission: u64 = 0 };

    pub fn queueFirst(a: *EdgeReadAccess, session: []const u8, found: *First) void {
        a.read(unpositioned_message, .{ .session = session }, found);
    }

    pub fn checkFirst(found: *const First) error{CorruptStore}!void {
        if (found.* != null) return error.CorruptStore;
    }

    pub fn check(state: *State, row: *const S.Row) error{CorruptStore}!void {
        if (row.admission_id.get() <= state.admission) return error.CorruptStore;
        state.admission = row.admission_id.get();
    }

    pub fn values(a: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) !session_report.FullRow {
        const projection = try command_domain.projectMessage(row, if (row.excluding_stop) |*stop| stop.slice() else null);
        const content = try stored(try content_domain.Field.of(row, "input"), .{ .message = projection.admission_id });
        return .{ .message = .{
            .admission = projection.admission_id,
            .command_key = row.command_key.slice(),
            .content = content,
            .application = switch (projection.state) {
                .applied => |applied| .{ .applied = .{
                    .turn = applied.binding.turn_id,
                    .outcome = if (row.outcome_code) |*code| .{
                        .code = code.slice(),
                        .content = outcomeContent(row) catch |err| {
                            if (content == .text) try readEarlier(a, &.{content.text});
                            return err;
                        },
                    } else null,
                } },
                .pending => .pending,
                .excluded => .{ .excluded = row.excluding_stop.?.slice() },
            },
        } };
    }
};

fn checkOutcome(code: anytype, content_id: ?rsql.Positive) error{CorruptStore}!void {
    if (code.* == null and content_id != null) return error.CorruptStore;
}

const full_conversation = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "conversation_entry_ordinal" },
        .alias = "e",
        .columns = "e.session_position,e.entry_kind,e.turn_id,coalesce(e.source_admission_id,e.source_skill_admission_id) AS source_admission_id,e.source_revision," ++
            "CASE WHEN e.catalog_content_id IS NOT NULL THEN e.session_position END AS source_catalog_position,e.source_skill_position,e.source_operation_id," ++
            content_domain.Field.columns("c", "e.content_id") ++ "," ++ reads_domain.publicEntryColumns("(e.entry_kind=2 AND (e.catalog_content_id IS NULL OR " ++ skills_domain.instructionConsistentSql("e") ++ ")) OR " ++
            reads_domain.skill_entry_consistent ++ agents_md_domain.entry_consistent_sql),
        .joins = reads_domain.public_entry_joins,
    }},
    .Row = struct {
        entry_ordinal: rsql.Positive,
        session_position: rsql.Positive,
        entry_kind: u8,
        turn_id: ?rsql.Positive,
        source_admission_id: ?rsql.Positive,
        source_revision: ?rsql.Positive,
        source_catalog_position: ?rsql.Positive,
        source_skill_position: ?rsql.Positive,
        source_operation_id: ?rsql.Positive,
        c_ref: rsql.Positive,
        c_length: ?u64,
        c_digest: ?[32]u8,
        c_private: ?bool,
        c_form: ?u8,
        consistent: bool,
    },
    .take = takes(Conversation.kept_rows),
});

const conversation_sources = rsql.Read(.{
    .sql = "SELECT " ++ skills_domain.sourcesConsistentSql("?1", "1=1") ++ " AS catalogs_consistent,NOT EXISTS(" ++
        reads_domain.missing_assistant_entry.made_from.sql ++ ") AS assistants_consistent",
    .Args = struct { session: []const u8, lower: u64, upper: u64 },
    .Row = struct { catalogs_consistent: bool, assistants_consistent: bool },
    .cardinality = .one,
});

pub const Conversation = struct {
    pub const S = full_conversation;
    pub const failed = error.ConversationReadFailed;
    pub const list = session_report.FullList.conversation;
    pub const kept_rows = 0;
    pub const First = conversation_sources.Row;
    pub const FirstRead = conversation_sources;

    pub fn queueFirst(a: *EdgeReadAccess, session: []const u8, missing: *First) void {
        a.read(conversation_sources, .{ .session = session, .lower = 0, .upper = std.math.maxInt(i64) }, missing);
    }

    pub fn checkFirst(missing: *const First) error{CorruptStore}!void {
        if (!missing.catalogs_consistent or !missing.assistants_consistent) return error.CorruptStore;
    }

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) error{CorruptStore}!session_report.FullRow {
        if (row.entry_kind < 1 or row.entry_kind > 5 or !row.consistent) return error.CorruptStore;
        return .{
            .conversation = .{
                .ordinal = row.entry_ordinal.get(),
                .position = row.session_position.get(),
                .kind = @fromBackingInt(@intCast(row.entry_kind - 1)),
                .turn = optional(row.turn_id),
                .source_admission = optional(row.source_admission_id),
                .source_revision = optional(row.source_revision),
                .source_catalog_position = optional(row.source_catalog_position),
                .source_skill_position = optional(row.source_skill_position),
                .source_operation = optional(row.source_operation_id),
                .content = try content_parts.publicAvailable(try content_domain.Field.of(row, "c"), if (row.entry_kind == 1) .{ .message = (row.source_admission_id orelse return error.CorruptStore).get() } else null),
            },
        };
    }
};

const full_turns = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "turn_session_latest" },
        .alias = "t",
        .columns = "t.first_admission_id,t.input_cutoff,t.operation_id,t.outcome_code," ++ content_domain.Field.columns("outcome", "t.outcome_content_id"),
        .joins = content_domain.Field.join("outcome", "t.outcome_content_id"),
    }},
    .Row = struct {
        turn_id: rsql.Positive,
        first_admission_id: rsql.Positive,
        input_cutoff: u64,
        operation_id: rsql.Positive,
        outcome_code: ?Bounded(outcome_code.max_bytes),
        outcome_ref: ?rsql.Positive,
        outcome_length: ?u64,
        outcome_digest: ?[32]u8,
        outcome_private: ?bool,
        outcome_form: ?u8,
    },
    .take = takes(Turns.kept_rows),
});

const Turns = struct {
    pub const S = full_turns;
    pub const failed = error.TurnReadFailed;
    pub const list = session_report.FullList.turns;
    pub const kept_rows = 0;

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) error{CorruptStore}!session_report.FullRow {
        if (row.input_cutoff < row.first_admission_id.get()) return error.CorruptStore;
        try checkOutcome(&row.outcome_code, row.outcome_ref);
        return .{ .turn = .{
            .turn = row.turn_id.get(),
            .first_admission = row.first_admission_id.get(),
            .input_cutoff = row.input_cutoff,
            .operation = row.operation_id.get(),
            .outcome = if (row.outcome_code) |*code| .{
                .code = code.slice(),
                .content = try outcomeContent(row),
            } else null,
        } };
    }
};

const full_operations = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "model_call_session_history" },
        .alias = "o",
        .columns = "o.turn_id,o.resolution_code," ++ content_domain.Field.columns("resolution", "o.resolution_content_id") ++ ",o.interrupted_by_command_key,o.settings_revision,o.request_id,o.reasoning_effort," ++
            tool_set.namesSql("o.tool_set_id") ++ " AS offered_tools",
        .joins = content_domain.Field.join("resolution", "o.resolution_content_id"),
    }},
    .Row = struct {
        operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        resolution_code: ?Bounded(outcome_code.max_bytes),
        resolution_ref: ?rsql.Positive,
        resolution_length: ?u64,
        resolution_digest: ?[32]u8,
        resolution_private: ?bool,
        resolution_form: ?u8,
        interrupted_by_command_key: ?Bounded(128),
        settings_revision: rsql.Positive,
        request_id: ?Bounded(256),
        reasoning_effort: ?model_capability.ReasoningEffort,
        offered_tools: ?Bounded(tool_set.max_offered_names_bytes),
    },
    .take = takes(Operations.kept_rows),
});

const Operations = struct {
    pub const S = full_operations;
    pub const failed = error.OperationReadFailed;
    pub const list = session_report.FullList.model_operations;
    pub const kept_rows = 2;
    pub const State = struct { names: [tool_name.max_offered_tools][]const u8 = undefined };

    pub fn check(_: *State, row: *const S.Row) error{CorruptStore}!void {
        try checkOutcome(&row.resolution_code, row.resolution_ref);
    }

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, state: *State) error{CorruptStore}!session_report.FullRow {
        return .{ .operation = .{
            .operation = row.operation_id.get(),
            .turn = row.turn_id.get(),
            .resolution = if (row.resolution_code) |*code| .{
                .code = code.slice(),
                .content = if (try content_domain.Field.maybe(row, "resolution")) |field| try availableText(field) else null,
            } else null,
            .interrupted_by = optionalSlice(&row.interrupted_by_command_key),
            .settings_revision = row.settings_revision.get(),
            .offered_tools = try sortedToolNames(if (row.offered_tools) |*names| names.slice() else null, &state.names),
            .request_id = optionalSlice(&row.request_id),
            .reasoning_effort = row.reasoning_effort,
        } };
    }
};

fn optionalSlice(text: anytype) ?[]const u8 {
    return if (text.*) |*value| value.slice() else null;
}

const call_contents = content_domain.Field.join("name", "tool_call.name_content_id") ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++
    content_domain.Field.join("arguments", "tool_call.arguments_content_id") ++ content_domain.Field.join("rejection", "tool_call.rejection_content_id");

pub const full_calls = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .sqlite_index = "model_output_call_order" },
        .alias = "tool_call",
        .columns = "tool_call.item_ordinal,tool_call.rejection_code,tool_call.acceptance_position," ++
            content_domain.Field.textColumns("name", "tool_call.name_content_id") ++ "," ++ content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ "," ++
            content_domain.Field.textColumns("arguments", "tool_call.arguments_content_id") ++ "," ++ content_domain.Field.textColumns("rejection", "tool_call.rejection_content_id"),
        .joins = call_contents,
    }},
    .Row = struct {
        operation_id: rsql.Positive,
        call_ordinal: u64,
        item_ordinal: u64,
        rejection_code: ?Bounded(32),
        acceptance_position: ?rsql.Positive,
        name_ref: rsql.Positive,
        name_length: ?u64,
        name_digest: ?[32]u8,
        name_private: ?bool,
        call_id_ref: rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        arguments_ref: rsql.Positive,
        arguments_length: ?u64,
        arguments_digest: ?[32]u8,
        arguments_private: ?bool,
        rejection_ref: ?rsql.Positive,
        rejection_length: ?u64,
        rejection_digest: ?[32]u8,
        rejection_private: ?bool,
    },
    .take = takes(Calls.kept_rows),
});

const Calls = struct {
    pub const S = full_calls;
    pub const failed = error.CallReadFailed;
    pub const list = session_report.FullList.tool_calls;
    pub const kept_rows = 8;

    pub fn values(a: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) !session_report.FullRow {
        const name = try availableText(try content_domain.Field.of(row, "name"));
        const call_id = try availableText(try content_domain.Field.of(row, "call_id"));
        const arguments = try availableText(try content_domain.Field.of(row, "arguments"));
        return .{ .call = .{
            .operation = row.operation_id.get(),
            .call_ordinal = row.call_ordinal,
            .item_ordinal = row.item_ordinal,
            .rejection = optionalSlice(&row.rejection_code),
            .acceptance_position = optional(row.acceptance_position),
            .name = name,
            .call_id = call_id,
            .arguments = arguments,
            .rejection_result = if (content_domain.Field.maybe(row, "rejection")) |field| if (field) |found| try availableText(found) else null else |err| {
                for ([_]session_report.AvailableText{ name, call_id, arguments }) |earlier| switch (earlier) {
                    .text => |value| try readEarlier(a, &.{value}),
                    .unavailable => {},
                };
                return err;
            },
        } };
    }
};

const full_actions = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "action_operation_session_order" },
        .alias = "action",
        .columns = "action.parent_operation_id,action.call_ordinal,action.permission_revision," ++
            "CASE WHEN @same(action.resolution_code,'denied') THEN 'denied' WHEN action.authorized=1 THEN 'authorized' ELSE 'requested' END AS permission," ++
            "action.resolution_code," ++ content_domain.Field.columns("result", "action.resolution_content_id") ++ ",action.acceptance_position",
        .joins = content_domain.Field.join("result", "action.resolution_content_id"),
    }},
    .Row = struct {
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        call_ordinal: u64,
        permission_revision: rsql.Positive,
        permission: Bounded(16),
        resolution_code: ?Bounded(max_action_resolution_code_bytes),
        result_ref: ?rsql.Positive,
        result_length: ?u64,
        result_digest: ?[32]u8,
        result_private: ?bool,
        result_form: ?u8,
        acceptance_position: ?rsql.Positive,
    },
    .take = takes(Actions.kept_rows),
});

const Actions = struct {
    pub const S = full_actions;
    pub const failed = error.ActionReadFailed;
    pub const list = session_report.FullList.actions;
    pub const kept_rows = 4;

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) error{CorruptStore}!session_report.FullRow {
        return .{
            .action = .{
                .action = row.action_id.get(),
                .parent_operation = row.parent_operation_id.get(),
                .call_ordinal = row.call_ordinal,
                .permission_revision = row.permission_revision.get(),
                .permission = std.meta.stringToEnum(session_report.Permission, row.permission.slice()) orelse return error.CorruptStore,
                .resolution = optionalSlice(&row.resolution_code),
                .result = if (try content_domain.Field.maybe(row, "result")) |field| try stored(field, .{ .action = row.action_id.get() }) else null,
                .acceptance_position = optional(row.acceptance_position),
            },
        };
    }
};

const full_decisions = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "command_target_order" },
        .alias = "command",
        .fixed = &.{.{ .column = "kind", .value = "5" }},
        .columns = "command.command_key,command.action_id,command.reply,command.accepted,command.code",
    }},
    .Row = struct {
        command_seq: rsql.Positive,
        command_key: Bounded(128),
        action_id: ?i64,
        reply: @import("command.zig").Reply.Saved,
        accepted: bool,
        code: Bounded(96),
    },
    .take = takes(Decisions.kept_rows),
});

const Decisions = struct {
    pub const S = full_decisions;
    pub const failed = error.PermissionReadFailed;
    pub const list = session_report.FullList.permission_decisions;
    pub const kept_rows = 0;
    pub const State = struct { action: [20]u8 = undefined };

    pub fn check(_: *State, row: *const S.Row) error{CorruptStore}!void {
        if (row.action_id == null or (try @import("command.zig").Reply.read(row.reply)).decision == null) return error.CorruptStore;
    }

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, state: *State) error{}!session_report.FullRow {
        return .{ .decision = .{
            .command_key = row.command_key.slice(),
            .action = idText(&state.action, row.action_id.?),
            .decision = (@import("command.zig").Reply.read(row.reply) catch unreachable).decision.?,
            .accepted = row.accepted,
            .code = row.code.slice(),
        } };
    }
};

pub const full_stops = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "command_target_order" },
        .alias = "command",
        .fixed = &.{.{ .column = "kind", .value = "3" }},
        .columns = "command.command_key,command.accepted,command.code,command.selected_turn_id,command.admission_cutoff",
    }},
    .Row = struct {
        command_seq: rsql.Positive,
        command_key: Bounded(128),
        accepted: bool,
        code: Bounded(96),
        selected_turn_id: ?rsql.Positive,
        admission_cutoff: ?u64,
    },
    .take = takes(Stops.kept_rows),
});

const Stops = struct {
    pub const S = full_stops;
    pub const failed = error.SessionStopReadFailed;
    pub const list = session_report.FullList.session_stops;
    pub const kept_rows = 0;

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) error{}!session_report.FullRow {
        return .{ .stop = .{
            .command_key = row.command_key.slice(),
            .accepted = row.accepted,
            .code = row.code.slice(),
            .selected_turn = optional(row.selected_turn_id),
            .admission_cutoff = row.admission_cutoff,
        } };
    }
};

pub const full_interruptions = rsql.Page(.{
    .arms = &.{.{
        .on = .{ .index = "command_target_order" },
        .alias = "command",
        .fixed = &.{.{ .column = "kind", .value = "4" }},
        .columns = "command.command_key,command.accepted,command.code,command.turn_id,command.operation_id",
    }},
    .Row = struct {
        command_seq: rsql.Positive,
        command_key: Bounded(128),
        accepted: bool,
        code: Bounded(96),
        turn_id: ?i64,
        operation_id: ?i64,
    },
    .take = takes(Interruptions.kept_rows),
});

const Interruptions = struct {
    pub const S = full_interruptions;
    pub const failed = error.InterruptionReadFailed;
    pub const list = session_report.FullList.model_interruptions;
    pub const kept_rows = 0;
    pub const State = struct { turn: [20]u8 = undefined, operation: [20]u8 = undefined };

    pub fn check(_: *State, row: *const S.Row) error{CorruptStore}!void {
        if (row.turn_id == null or row.operation_id == null) return error.CorruptStore;
    }

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, state: *State) error{}!session_report.FullRow {
        return .{ .interruption = .{
            .command_key = row.command_key.slice(),
            .accepted = row.accepted,
            .code = row.code.slice(),
            .turn = idText(&state.turn, row.turn_id.?),
            .operation = idText(&state.operation, row.operation_id.?),
        } };
    }
};

fn idText(buffer: *[20]u8, saved: i64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}", .{@as(u64, @bitCast(saved))}) catch unreachable;
}

pub const full_results = rsql.Page(.{
    .arms = &.{
        .{
            .on = .{ .sqlite_index = "model_output_call_results" },
            .alias = "tool_call",
            .columns = "tool_call.call_ordinal," ++ content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ ",tool_call.rejection_code AS code," ++
                content_domain.Field.columns("result", "tool_call.rejection_content_id") ++ ",NULL AS owner_action",
            .joins = content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join("result", "tool_call.rejection_content_id"),
        },
        .{
            .on = .{ .index = "action_operation_session_results" },
            .alias = "action",
            .keeps = "acceptance_position IS NOT NULL AND background_position IS NULL",
            .columns = "action.call_ordinal," ++ content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ ",action.resolution_code AS code," ++
                content_domain.Field.columns("result", "action.resolution_content_id") ++ ",action.action_id AS owner_action",
            .joins = "LEFT JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
                content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join("result", "action.resolution_content_id"),
        },
        .{
            .on = .{ .index = "action_operation_background_results" },
            .alias = "action",
            .keeps = "background_position IS NOT NULL",
            .columns = "action.call_ordinal," ++ content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ ",'background' AS code," ++
                content_domain.Field.columns("result", "action.background_content_id") ++ ",NULL AS owner_action",
            .joins = "LEFT JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
                content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join("result", "action.background_content_id"),
        },
    },
    .Row = struct {
        operation_id: rsql.Positive,
        acceptance_position: rsql.Positive,
        call_ordinal: u64,
        call_id_ref: rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        code: Bounded(32),
        result_ref: rsql.Positive,
        result_length: ?u64,
        result_digest: ?[32]u8,
        result_private: ?bool,
        result_form: ?u8,
        owner_action: ?rsql.Positive,
    },
    .take = takes(Results.kept_rows),
});

const Results = struct {
    pub const S = full_results;
    pub const failed = error.CallReadFailed;
    pub const list = session_report.FullList.tool_results;
    pub const kept_rows = 12;

    pub fn values(_: *EdgeReadAccess, row: *const S.Row, _: *ListState(@This())) error{CorruptStore}!session_report.FullRow {
        return .{ .result = .{
            .operation = row.operation_id.get(),
            .call_ordinal = row.call_ordinal,
            .acceptance_position = row.acceptance_position.get(),
            .call_id = try availableText(try content_domain.Field.of(row, "call_id")),
            .code = row.code.slice(),
            .result = try stored(try content_domain.Field.of(row, "result"), if (row.owner_action) |action| .{ .action = action.get() } else null),
        } };
    }
};
