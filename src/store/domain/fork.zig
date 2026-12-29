const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const rules = @import("../rules/rule.zig");
const sourced_input = @import("sourced_input.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const catalog = @import("../catalog.zig");
const command_replay = @import("../command_replay.zig");
const change_ring = @import("../../change_ring.zig");
const session_state = @import("../../session_state.zig");
const session_id = @import("../../session_id.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const creation_domain = @import("creation.zig");
const configuration_domain = @import("configuration.zig");
const history_import = @import("history_import.zig");
const session_facts_domain = @import("session_facts.zig");
const model_admission = @import("model_admission.zig");
const compaction_writer = @import("compaction_writer.zig");
const history_floor = @import("history_floor.zig");
const content_domain = @import("content.zig");
const action_receipt = @import("../../action_receipt.zig");
const connection = @import("../../connection.zig");
const provider_name = @import("../../provider_name.zig");
const model_capability = @import("../../model_capability.zig");
const fork_cut = @import("fork_cut.zig");

pub const window_positions = 512;

pub const Refusal = enum {
    session_not_found,
    session_importing,
    message_not_found,
};

pub const Opened = union(enum) {
    opened: change_ring.Id,
    refused: Refusal,
};

pub const Paged = enum { more, complete, not_open, gone };

pub const Sealed = enum { sealed, not_open, pages_remain, gone };

const prefix_bytes = "rui.core/fork/".len + session_id.bytes + 1;
const source_id_bytes = 2 * session_id.bytes + 2 * 20 + 1 + 4;

const Ref = Bounded(session_id.bytes);

const Origin = struct {
    source: Ref,
    birth_id: u64,
    point: fork_cut.Point,

    fn format(source: []const u8, birth_id: u64, point: fork_cut.Point, fork: []const u8, buffer: *[source_id_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{d}/{d}/{d}/{s}", .{ source, point.position, @backingInt(point.unfinished), birth_id, fork }) catch unreachable;
    }

    fn parse(text: []const u8) !Origin {
        var parts = std.mem.splitScalar(u8, text, '/');
        const source = parts.next() orelse return error.CorruptStore;
        const cut = std.fmt.parseInt(u64, parts.next() orelse return error.CorruptStore, 10) catch return error.CorruptStore;
        const unfinished = std.fmt.parseInt(u8, parts.next() orelse return error.CorruptStore, 10) catch return error.CorruptStore;
        const birth_id = std.fmt.parseInt(u64, parts.next() orelse return error.CorruptStore, 10) catch return error.CorruptStore;
        return .{
            .source = Ref.from(source) catch return error.CorruptStore,
            .birth_id = birth_id,
            .point = .{ .position = cut, .unfinished = std.enums.fromInt(fork_cut.Point.Unfinished, unfinished) orelse return error.CorruptStore },
        };
    }
};

fn copyOf(comptime table: []const u8, comptime column: []const u8) catalog.Copy {
    return @field(@field(catalog.copies, table), column);
}

inline fn copiedColumns(comptime table: []const u8, comptime qualifier: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var list: []const u8 = "";
        for (catalog.tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            for (candidate.columns) |column| {
                if (column.stamp or copyOf(table, column.name) == .clear) continue;
                list = list ++ (if (list.len == 0) "" else ",") ++ qualifier ++ column.name;
            }
        }
        break :blk list;
    };
}

fn copying(comptime table: []const u8, comptime alias: []const u8, comptime set: anytype, comptime from: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(400_000);
        var columns: []const u8 = "";
        var values: []const u8 = "";
        var used: usize = 0;
        var each = std.mem.splitScalar(u8, copiedColumns(table, ""), ',');
        while (each.next()) |column| {
            const value: []const u8 = if (@hasField(@TypeOf(set), column)) value: {
                used += 1;
                break :value @field(set, column);
            } else switch (copyOf(table, column)) {
                .keep => alias ++ "." ++ column,
                .fork_session => "batch.session",
                else => @compileError(table ++ "." ++ column ++ ": a fork's copy does not say how to write it"),
            };
            const separator = if (columns.len == 0) "" else ",";
            columns = columns ++ separator ++ column;
            values = values ++ separator ++ value;
        }
        if (used != std.meta.fieldNames(@TypeOf(set)).len) @compileError(table ++ ": a fork's copy names a column it does not write");
        break :blk "INSERT INTO " ++ table ++ "(" ++ columns ++ ") SELECT " ++ values ++ " FROM @rows(?1) batch " ++ from;
    };
}

fn beforeCut(comptime position: []const u8, comptime value: []const u8) []const u8 {
    return "CASE WHEN " ++ position ++ "<batch.cut THEN " ++ value ++ " END";
}

fn forkedKey(comptime command: []const u8) []const u8 {
    return "@concat(batch.prefix," ++ command ++ ".command_seq)";
}

fn forkedOutcomePosition(comptime turn: []const u8) []const u8 {
    return "coalesce(" ++ beforeCut(turn ++ ".outcome_position", turn ++ ".outcome_position") ++ ",batch.closing)";
}

fn forkedTurn(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN turn " ++ source ++ " ON " ++ source ++ ".turn_id=" ++ id ++
        " LEFT JOIN turn " ++ as ++ " @index(turn_outcome_position) ON " ++ as ++ ".session_ref=batch.session AND " ++ as ++ ".outcome_position=" ++ forkedOutcomePosition(source) ++
        " AND " ++ source ++ ".turn_id IS NOT NULL";
}

fn forkedAdmission(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    const command = as ++ "k";
    return " LEFT JOIN admission " ++ source ++ " ON " ++ source ++ ".admission_id=" ++ id ++
        " LEFT JOIN command " ++ command ++ " ON " ++ command ++ ".command_key=" ++ source ++ ".command_key" ++
        " LEFT JOIN admission " ++ as ++ " ON " ++ as ++ ".command_key=" ++ forkedKey(command);
}

fn forkedCall(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN model_call " ++ source ++ " ON " ++ source ++ ".operation_id=" ++ id ++
        " LEFT JOIN model_call " ++ as ++ " @index(model_call_admission) ON " ++ as ++ ".session_ref=batch.session AND " ++ as ++ ".admission_position=" ++ source ++ ".admission_position";
}

fn forkedAction(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN action_operation " ++ source ++ " ON " ++ source ++ ".action_id=" ++ id ++
        forkedCall(as ++ "c", source ++ ".parent_operation_id") ++
        " LEFT JOIN action_operation " ++ as ++ " @mysql_unique(parent_operation_id) ON " ++ as ++ ".parent_operation_id=" ++ as ++ "c.operation_id AND " ++ as ++ ".call_ordinal=" ++ source ++ ".call_ordinal";
}

fn newId(comptime base: []const u8, comptime order: []const u8) []const u8 {
    return "batch." ++ base ++ "+row_number() OVER (ORDER BY " ++ order ++ ")-1";
}

const CommandValues = struct {
    command_key: []const u8,
    command_seq: []const u8,
    turn_id: []const u8,
    operation_id: []const u8,
    action_id: []const u8,
    resolution_position: []const u8,
    session_ref: []const u8,
    target: []const u8,
    selected_turn_id: []const u8,
    admission_cutoff: []const u8,
    action_cutoff: []const u8,
};

fn commandValues(comptime base: []const u8, comptime turn: []const u8, comptime selected: []const u8, comptime operation: []const u8, comptime action: []const u8) CommandValues {
    return .{
        .command_key = forkedKey("c"),
        .command_seq = newId(base, "c.command_seq"),
        .turn_id = turn,
        .operation_id = operation,
        .action_id = action,
        .resolution_position = beforeCut("c.resolution_position", "c.resolution_position"),
        .session_ref = "CASE WHEN c.session_ref IS NULL THEN NULL ELSE batch.session END",
        .target = "batch.session",
        .selected_turn_id = selected,
        .admission_cutoff = "CASE WHEN c.session_ref IS NOT NULL THEN 0 END",
        .action_cutoff = "CASE WHEN c.session_ref IS NOT NULL THEN 0 END",
    };
}

const Opening = struct {
    session: change_ring.Id,
    source: Ref,
    cut: u64,
    prefix: Bounded(prefix_bytes),
    source_id: Bounded(source_id_bytes),
    command_base: u64,
    birth_id: u64,
    created_seq: u64,
    import_id: u64,
};
const OpeningRows = rsql.RowListOf(Opening, 1);

const open_session = rsql.Write(.{
    .sql = "INSERT INTO session(session_ref,workspace,provider,revision,created_seq,birth_id,workspace_digest,workspace_key,app_lane,compaction_default_derived," ++
        "import_id,import_source_system,import_source_version,import_source_id,import_transcript_version,import_next_ordinal,discover_mcp,follow_defaults) " ++
        "SELECT batch.session,s.workspace,s.provider,s.revision,batch.created_seq,batch.birth_id,s.workspace_digest,s.workspace_key,batch.session,s.compaction_default_derived," ++
        "batch.import_id,'rui.fork','1',batch.source_id," ++ history_import.fork_version ++ ",1,s.discover_mcp,s.follow_defaults " ++
        "FROM @rows(?1) batch CROSS JOIN session s WHERE s.session_ref=batch.source",
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const open_state = rsql.Write(.{
    .sql = "INSERT INTO session_state(session_ref,next_position,detail) VALUES(@session(?1),?2,?3)",
    .Args = struct { session: rsql.SessionHead, next: u64, detail: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const open_model_choices = rsql.Write(.{
    .sql = "INSERT INTO session_model_choice(session_ref,model,provider) SELECT batch.session,m.model,m.provider FROM @rows(?1) batch " ++
        "CROSS JOIN session_model_choice m WHERE m.session_ref=batch.source",
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const open_revision_commands = rsql.Write(.{
    .sql = copying("command", "c", commandValues("command_base", "NULL", "NULL", "NULL", "NULL"), "CROSS JOIN session_revision v CROSS JOIN command c " ++
        "WHERE v.session_ref=batch.source AND c.command_key=v.command_key"),
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const open_revisions = rsql.Write(.{
    .sql = copying("session_revision", "v", .{
        .command_key = forkedKey("c"),
        .changed_fields = beforeCut("v.change_position", "v.changed_fields"),
        .change_position = beforeCut("v.change_position", "v.change_position"),
        .changed_at = beforeCut("v.change_position", "v.changed_at"),
        .refused_operation_id = "NULL",
        .refused_position = "NULL",
        .refused_at = "NULL",
    }, "CROSS JOIN session_revision v CROSS JOIN command c " ++
        "WHERE v.session_ref=batch.source AND c.command_key=v.command_key ORDER BY v.revision"),
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const open_stop = rsql.Write(.{
    .sql = "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq," ++
        "session_ref,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++
        "VALUES(?2,?3,@session(?1),?4,1,'',0,0,?5,@session(?1),?7,?8,?6,@now,0)",
    .Args = struct { session: rsql.SessionHead, key: []const u8, kind: u8, digest: [32]u8, command_seq: u64, position: u64, admission_cutoff: u64, action_cutoff: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const StopKey = [prefix_bytes + "stop".len]u8;

fn writeStop(r: anytype, head: rsql.SessionHead, key: *StopKey, position: u64, admission: u64, action: u64) !void {
    r.write(open_stop, .{
        .session = head,
        .key = std.fmt.bufPrint(key, "rui.core/fork/{s}/stop", .{head.ref}) catch unreachable,
        .kind = command_replay.codeOf(.session_stop),
        .digest = @splat(0),
        .command_seq = try r.identity(.command_seq),
        .position = position,
        .admission_cutoff = admission,
        .action_cutoff = action,
    });
}

const source_facts = rsql.Read(.{
    .sql = "SELECT workspace_key,birth_id," ++ history_import.importOpenSql("session") ++ " AS importing," ++
        "(SELECT count(*) FROM session_revision v WHERE v.session_ref=session.session_ref) AS revisions," ++
        "(SELECT count(*) FROM session_model_choice m WHERE m.session_ref=session.session_ref) AS model_choices " ++
        "FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { workspace_key: rsql.Positive, birth_id: rsql.Positive, importing: bool, revisions: u64, model_choices: u64 },
    .cardinality = .optional,
});

const Derived = session_facts_domain.Derived(1);

fn publishHead(r: anytype, head: rsql.SessionHead, derived: *const Derived) !void {
    const state = derived.head(0) orelse return error.CorruptStore;
    (try r.positions(head)).derived(state);
    r.obligationsChanged(head);
}

pub const Open = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .draw = .{.paged}, .publication = .{.always}, .derived = .{.always}, .fault = .{.branch} });
    pub const round_budget = 4;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Open) transition.Owner {
        return transition.ownerOf(t.input.source);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { source: []const u8, message: ?u64, io: std.Io };
    pub const Result = Opened;
    pub const Ordinary = error{InjectedCommitFailure};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    source: source_facts.Result = null,
    cut_facts: fork_cut.facts.Result = null,
    point: fork_cut.Point = undefined,
    reference: change_ring.Id = undefined,
    taken: creation_domain.reference_taken.Result = undefined,
    publication: configuration_domain.Publication = undefined,
    rows: [OpeningRows.bufferBytes(1)]u8 = undefined,
    stop_key: StopKey = undefined,
    derived: Derived = .{},

    pub fn step(t: *Open, r: *transition.Round(Open), ran: ?rounds.At) !transition.Next(Open) {
        const input = t.input;
        const at = ran orelse {
            r.read(source_facts, .{ .session = input.source }, &t.source);
            r.read(fork_cut.facts, .{ .session = input.source, .message = input.message }, &t.cut_facts);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.source orelse return .{ .done = .{ .refused = .session_not_found } };
                if (found.importing) return .{ .done = .{ .refused = .session_importing } };
                const cut_facts = t.cut_facts orelse return error.CorruptStore;
                t.point = fork_cut.point(cut_facts, input.message) orelse return .{ .done = .{ .refused = .message_not_found } };
                return t.draw(r);
            },
            .draw => {
                if (t.taken.taken) return t.draw(r);
                try t.publication.allocate(r, 1);
                return .{ .round = .publication };
            },
            .publication => {
                try t.write(r);
                t.derived.queue(r, &.{t.reference});
                return .{ .round = .derived };
            },
            .derived => {
                try publishHead(r, t.head(), &t.derived);
                if (r.faults().before_commit) return .{ .round = .fault };
                return .commit;
            },
            .fault => return error.InjectedCommitFailure,
        }
    }

    fn draw(t: *Open, r: *transition.Round(Open)) !transition.Next(Open) {
        try r.rootReference(t.input.io, &t.reference);
        r.read(creation_domain.reference_taken, .{ .reference = try .from(&t.reference) }, &t.taken);
        return .{ .round = .draw };
    }

    fn head(t: *const Open) rsql.SessionHead {
        return .{ .ref = t.reference, .workspace_key = .of(t.source.?.workspace_key.get()), .next_position = .of(t.point.closing() + 2) };
    }

    fn write(t: *Open, r: *transition.Round(Open)) !void {
        const source = t.source.?;
        const fork: []const u8 = &t.reference;
        const created = t.head();
        r.created(created, .idle);

        var prefix: [prefix_bytes]u8 = undefined;
        var source_id: [source_id_bytes]u8 = undefined;
        var rows: OpeningRows.Slice = .init(&t.rows);
        rows.add(.{
            .session = t.reference,
            .source = try Ref.from(t.input.source),
            .cut = t.point.position,
            .prefix = try .from(std.fmt.bufPrint(&prefix, "rui.core/fork/{s}/", .{fork}) catch unreachable),
            .source_id = try .from(Origin.format(t.input.source, source.birth_id.get(), t.point, fork, &source_id)),
            .command_base = try r.identities(.command_seq, source.revisions),
            .birth_id = try r.identity(.birth_id),
            .created_seq = (try t.publication.at(0)).value,
            .import_id = try r.identity(.import_id),
        });
        const args = rows.args();
        r.writeCount(open_session, args, 1);
        r.write(open_state, .{ .session = created, .next = created.next_position.get(), .detail = session_state.detail.idle_text });
        r.writeCount(open_model_choices, args, source.model_choices);
        r.writeCount(open_revision_commands, args, source.revisions);
        r.writeCount(open_revisions, args, source.revisions);
        if (t.point.unfinished != .none) try writeStop(r, created, &t.stop_key, t.point.closing() - 1, 0, 0);
    }

    pub fn committed(t: *const Open) Opened {
        return .{ .opened = t.reference };
    }
};

const fork_facts = rsql.Read(.{
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ ",session.import_next_ordinal AS next_position_to_copy,session.import_source_id AS origin " ++
        "FROM session LEFT JOIN session_state session_state ON session_state.session_ref=session.session_ref " ++
        "WHERE session.session_ref=?1 AND session.import_transcript_version=" ++ history_import.fork_version ++ " AND session.import_sealed_at IS NULL",
    .Args = struct { session: []const u8 },
    .Row = struct { session: rsql.SessionHead, next_position_to_copy: u64, origin: Bounded(source_id_bytes) },
    .cardinality = .optional,
});

const Window = struct {
    session: change_ring.Id,
    source: Ref,
    window_start: u64,
    window_end: u64,
    calls_start: u64,
    calls_end: u64,
    previous_turn: u64,
    previous_cutoff: u64,
    cut: u64,
    running: bool,
    closing: u64,
    prefix: Bounded(prefix_bytes),
    turn_base: u64,
    operation_base: u64,
    interrupt_base: u64,
    stop_base: u64,
    action_base: u64,
    lost_content_id: u64,
};
const WindowRows = rsql.RowListOf(Window, 1);

fn inWindow(comptime position: []const u8, comptime end: []const u8) []const u8 {
    return position ++ ">=batch.window_start AND " ++ position ++ "<batch." ++ end;
}

const calls = "model_call o @index(model_call_admission)";
const entries = "conversation_entry e @mysql_primary(session_ref)";
const items = "model_output_item i @mysql_unique(session_ref)";

const window_entries = "e.session_ref=batch.source AND " ++ inWindow("e.session_position", "window_end");
const window_calls = "o.session_ref=batch.source AND o.admission_position>=batch.calls_start AND o.admission_position<batch.calls_end";

const page_bounds = rsql.Read(.{
    .sql = "SELECT coalesce(f.admission_position,0) AS copied_call,coalesce(f.turn_id,0) AS previous_turn," ++
        "coalesce((SELECT p.input_cutoff FROM model_call p @index(model_call_admission) WHERE p.session_ref=?1 AND p.admission_position=f.admission_position),0) AS previous_cutoff," ++
        "CASE WHEN EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=?1 AND e.session_position>=?2 AND e.session_position<?3 AND e.turn_id=n.turn_id) " ++
        "AND n.operation_id=(SELECT min(m.operation_id) FROM model_call m WHERE m.turn_id=n.turn_id) THEN n.admission_position END AS opening_call " ++
        "FROM session s LEFT JOIN model_call f ON f.operation_id=(SELECT p.operation_id FROM model_call p @index(model_call_admission) " ++
        "WHERE p.session_ref=?5 ORDER BY p.admission_position DESC LIMIT 1) " ++
        "LEFT JOIN model_call n ON n.operation_id=(SELECT o.operation_id FROM model_call o @index(model_call_admission) " ++
        "WHERE o.session_ref=?1 AND o.admission_position>=?3 ORDER BY o.admission_position LIMIT 1) " ++
        "WHERE s.session_ref=?1 AND s.birth_id=?4",
    .Args = struct { source: []const u8, start: u64, end: u64, birth_id: u64, fork: []const u8 },
    .Row = struct { copied_call: u64, previous_turn: u64, previous_cutoff: u64, opening_call: ?u64 },
    .cardinality = .optional,
});

const turns_from = calls ++ " CROSS JOIN turn st ON st.turn_id=o.turn_id AND st.session_ref=o.session_ref WHERE " ++ window_calls ++
    " AND o.operation_id=(SELECT min(m.operation_id) FROM model_call m WHERE m.turn_id=st.turn_id)";

const named_admissions = rsql.Read(.{
    .sql = "WITH named(admission_id) AS (" ++
        "SELECT t.first_admission_id FROM " ++ calls ++ " CROSS JOIN turn t ON t.turn_id=o.turn_id " ++
        "WHERE o.session_ref=?1 AND o.admission_position>=?4 AND o.admission_position<?5 UNION " ++
        "SELECT coalesce(e.source_admission_id,e.source_skill_admission_id) FROM " ++ entries ++
        " WHERE e.session_ref=?1 AND e.session_position>=?2 AND e.session_position<?3) " ++
        "SELECT m.admission_id,held.command_seq IS NULL AS needs_command,@same(m.source_kind,4) AS has_value FROM named CROSS JOIN admission m ON m.admission_id=named.admission_id " ++
        "CROSS JOIN command c ON c.command_key=m.command_key LEFT JOIN command held ON held.command_key=@concat(?6,c.command_seq) " ++
        "LEFT JOIN admission copied ON copied.command_key=held.command_key WHERE m.session_ref=?1 AND copied.admission_id IS NULL",
    .Args = struct { source: []const u8, start: u64, end: u64, calls_start: u64, calls_end: u64, prefix: []const u8 },
    .Row = struct { admission_id: u64, needs_command: bool, has_value: bool },
    .cardinality = .{ .at_most = window_positions + 1 },
    .compound = true,
});

const AdmissionRows = rsql.RowListOf(struct {
    session: change_ring.Id,
    admission_id: u64,
    cut: u64,
    closing: u64,
    prefix: Bounded(prefix_bytes),
    command_base: u64,
    admission_base: u64,
}, window_positions + 1);

const held_command = " LEFT JOIN command held ON held.command_key=" ++ forkedKey("c");

// MySQL: matching commands by IN scans every command, and each against every call of the Session.
const interrupting = calls ++ " CROSS JOIN command c ON c.command_key=o.interrupted_by_command_key";
const interrupts_where = " WHERE " ++ window_calls ++ " AND o.admission_position<batch.cut AND held.command_seq IS NULL";
const interrupts_from = interrupting ++ held_command ++ interrupts_where;

const calls_joins = forkedTurn("ft", "o.turn_id") ++ " LEFT JOIN command ik ON ik.command_key=o.interrupted_by_command_key";
const calls_where = " WHERE " ++ window_calls;

const items_joins = forkedCall("fc", "i.operation_id");
const items_where = " WHERE i.session_ref=batch.source AND " ++ inWindow("i.session_position", "window_end");

fn pagesFrom(comptime source: []const u8, comptime start: []const u8, comptime end: []const u8, comptime fork: []const u8) []const u8 {
    return items ++ " CROSS JOIN model_output_page p ON p.operation_id=i.operation_id AND p.item_ordinal=i.item_ordinal " ++
        "LEFT JOIN model_call fcs ON fcs.operation_id=i.operation_id " ++
        "LEFT JOIN model_call fc @index(model_call_admission) ON fc.session_ref=" ++ fork ++ " AND fc.admission_position=fcs.admission_position " ++
        "WHERE i.session_ref=" ++ source ++ " AND i.session_position>=" ++ start ++ " AND i.session_position<" ++ end;
}

const admission_from = "CROSS JOIN admission m ON m.admission_id=batch.admission_id";
const admission_commands_from = admission_from ++ " CROSS JOIN command c ON c.command_key=m.command_key" ++
    forkedTurn("ft", "c.turn_id") ++ forkedCall("fc", "c.operation_id") ++ forkedAction("fx", "c.action_id") ++ held_command ++ " WHERE held.command_seq IS NULL";

const stops_joins = forkedTurn("ft", "c.turn_id") ++ forkedTurn("sel", "c.selected_turn_id") ++ forkedCall("fc", "c.operation_id") ++ forkedAction("fx", "c.action_id") ++ held_command;
const stops_where = " WHERE c.session_ref=batch.source AND " ++ inWindow("c.stop_position", "window_end") ++ " AND held.command_seq IS NULL AND " ++
    "NOT EXISTS(SELECT 1 FROM " ++ calls ++ " WHERE o.interrupted_by_command_key=c.command_key AND " ++ window_calls ++ ")";

const admissions_from = admission_from ++ " CROSS JOIN command k ON k.command_key=m.command_key" ++
    forkedTurn("ft", "m.turn_id") ++ forkedTurn("rt", "m.retry_turn_id") ++ forkedAction("fx", "m.source_action_id");

const entries_joins = forkedTurn("ft", "e.turn_id") ++ forkedAdmission("fa", "e.source_admission_id") ++
    forkedAdmission("sa", "e.source_skill_admission_id") ++ forkedCall("fc", "e.source_operation_id");
const entries_where = " WHERE " ++ window_entries;

const window_actions = items ++ " CROSS JOIN action_operation a ON a.parent_operation_id=i.operation_id AND a.call_ordinal=i.call_ordinal";

const settled = "a.acceptance_position<batch.cut";

fn whenSettled(comptime column: []const u8, comptime otherwise: []const u8) []const u8 {
    return "CASE WHEN " ++ settled ++ " THEN a." ++ column ++ " ELSE " ++ otherwise ++ " END";
}

const window_instructions = entries ++ " CROSS JOIN context_capture k ON k.session_ref=e.session_ref AND k.sequence=e.source_capture_sequence";
const window_skills = entries ++ " CROSS JOIN context_capture k ON k.admission_id=e.source_skill_admission_id AND k.position=e.source_skill_position";

fn valueAction(comptime fork: []const u8) []const u8 {
    return " CROSS JOIN model_call made ON made.operation_id=a.parent_operation_id " ++
        "CROSS JOIN model_call fc @index(model_call_admission) ON fc.session_ref=" ++ fork ++ " AND fc.admission_position=made.admission_position " ++
        "CROSS JOIN action_operation f @mysql_unique(parent_operation_id) ON f.parent_operation_id=fc.operation_id AND f.call_ordinal=a.call_ordinal";
}

fn heldValuesFrom(comptime source: []const u8, comptime start: []const u8, comptime end: []const u8, comptime cut: []const u8, comptime joins: []const u8) []const u8 {
    return window_actions ++ " CROSS JOIN action_value v ON v.action_id=a.action_id" ++ joins ++
        " WHERE i.session_ref=" ++ source ++ " AND i.session_position>=" ++ start ++ " AND i.session_position<" ++ end ++
        " AND v.admission_id IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("a")) ++ "<" ++ cut;
}

const Counts = struct {
    turns: u64,
    interrupts: u64,
    calls: u64,
    items: u64,
    pages: u64,
    stops: u64,
    entries: u64,
    actions: u64,
    unsettled_actions: u64,
    instructions: u64,
    skills: u64,
    held_values: u64,
};

fn counted(comptime from: []const u8, comptime as: []const u8) []const u8 {
    return "(SELECT @ordered count(*) FROM " ++ from ++ ") AS " ++ as;
}

const count_window = rsql.Read(.{
    .sql = "SELECT " ++ counted(turns_from, "turns") ++ "," ++ counted(interrupts_from, "interrupts") ++ "," ++
        counted(calls ++ calls_where, "calls") ++ "," ++ counted(items ++ items_where, "items") ++ "," ++
        counted(pagesFrom("batch.source", "batch.window_start", "batch.window_end", "batch.session"), "pages") ++ "," ++
        counted("command c @index(command_stop_position)" ++ stops_joins ++ stops_where, "stops") ++ "," ++ counted(entries ++ entries_where, "entries") ++ "," ++
        counted(window_actions ++ items_where, "actions") ++ "," ++
        counted(window_actions ++ items_where ++ " AND (a.acceptance_position IS NULL OR a.acceptance_position>=batch.cut)", "unsettled_actions") ++ "," ++
        counted(window_instructions ++ entries_where, "instructions") ++ "," ++ counted(window_skills ++ entries_where, "skills") ++ "," ++
        counted(heldValuesFrom("batch.source", "batch.window_start", "batch.window_end", "batch.cut", ""), "held_values") ++
        " FROM @rows(?1) batch",
    .Args = WindowRows,
    .Row = Counts,
    .cardinality = .one,
});

fn copy(comptime sql: []const u8) type {
    return copyRows(WindowRows, sql);
}

fn copyRows(comptime Args: type, comptime sql: []const u8) type {
    return rsql.Write(.{ .sql = sql, .Args = Args, .expect = .{ .counted = .{ .otherwise = error.CorruptStore } } });
}

const copy_turns = copy(copying("turn", "st", .{
    .turn_id = newId("turn_base", "st.turn_id"),
    .first_admission_id = "st.first_admission_id",
    .input_cutoff = "st.input_cutoff",
    .operation_id = "st.operation_id",
    .outcome_code = "CASE WHEN st.outcome_position<batch.cut THEN st.outcome_code ELSE 'cancelled' END",
    .outcome_content_id = beforeCut("st.outcome_position", "st.outcome_content_id"),
    .outcome_position = forkedOutcomePosition("st"),
    .outcome_at = "CASE WHEN st.outcome_position<batch.cut THEN st.outcome_at ELSE @now END",
    .outcome_report = beforeCut("st.outcome_position", "st.outcome_report"),
}, "CROSS JOIN " ++ turns_from));

const stopped = "(batch.running=1 AND o.admission_position=batch.cut)";

fn unsettled(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ stopped ++ " THEN NULL ELSE o." ++ column ++ " END";
}

const copy_interrupts = copy(copying("command", "c", commandValues(
    "interrupt_base",
    "ft.turn_id",
    "NULL",
    "CASE WHEN c.operation_id IS NOT NULL THEN (SELECT batch.operation_base+count(*) FROM " ++ calls ++ " WHERE " ++ window_calls ++ " AND o.operation_id<c.operation_id) END",
    "NULL",
), "CROSS JOIN " ++ interrupting ++ forkedTurn("ft", "c.turn_id") ++ held_command ++ interrupts_where));

const copy_calls = copy(copying("model_call", "o", .{
    .operation_id = newId("operation_base", "o.operation_id"),
    .turn_id = "ft.turn_id",
    .input_cutoff = "o.input_cutoff",
    .output_item_count = unsettled("output_item_count"),
    .resolution_code = "CASE WHEN " ++ stopped ++ " THEN 'interrupted' ELSE o.resolution_code END",
    .resolution_content_id = unsettled("resolution_content_id"),
    .model_evidence = unsettled("model_evidence"),
    .request_id = unsettled("request_id"),
    .usage_uncached_tokens = unsettled("usage_uncached_tokens"),
    .usage_cache_read_tokens = unsettled("usage_cache_read_tokens"),
    .usage_cache_write_tokens = unsettled("usage_cache_write_tokens"),
    .usage_output_tokens = unsettled("usage_output_tokens"),
    .interrupted_by_command_key = "CASE WHEN " ++ stopped ++ " THEN @concat(batch.prefix,'stop') ELSE " ++ forkedKey("ik") ++ " END",
    .resolved_at = "CASE WHEN " ++ stopped ++ " THEN @now ELSE o.resolved_at END",
    .latency_ms = unsettled("latency_ms"),
    .first_event_ms = unsettled("first_event_ms"),
    .returned_effort = unsettled("returned_effort"),
    .refusal_report = unsettled("refusal_report"),
}, "CROSS JOIN " ++ calls ++ calls_joins ++ calls_where));

const copy_items = copy(copying("model_output_item", "i", .{
    .operation_id = "fc.operation_id",
}, "CROSS JOIN " ++ items ++ items_joins ++ items_where));

const copy_pages = rsql.Write(.{
    .sql = "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) SELECT @ordered fc.operation_id,p.item_ordinal,p.first_ordinal,p.item_parts FROM " ++
        pagesFrom("?1", "?2", "?3", "?4"),
    .Args = struct { source: []const u8, start: u64, end: u64, fork: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const copy_admission_commands = copyRows(AdmissionRows, copying("command", "c", commandValues("command_base", "ft.turn_id", "NULL", "fc.operation_id", "fx.action_id"), admission_commands_from));

const copy_admissions = copyRows(AdmissionRows, copying("admission", "m", .{
    .admission_id = newId("admission_base", "m.admission_id"),
    .command_key = forkedKey("k"),
    .turn_id = "CASE WHEN m.source_kind IS NULL THEN ft.turn_id END",
    .retry_turn_id = "rt.turn_id",
    .source_action_id = "fx.action_id",
}, admissions_from));

const copy_stops = copy(copying("command", "c", commandValues("stop_base", "ft.turn_id", "sel.turn_id", "fc.operation_id", "fx.action_id"), "CROSS JOIN command c @index(command_stop_position)" ++
    stops_joins ++ stops_where));

const renew_stop_selection = rsql.Write(.{
    .sql = "UPDATE command @index(command_stop_position) SET selected_turn_id=coalesce(command.selected_turn_id," ++
        "(SELECT m.turn_id FROM model_call m WHERE m.interrupted_by_command_key=command.command_key AND m.session_ref=batch.session)," ++
        "(SELECT t.turn_id FROM turn t WHERE t.session_ref=batch.session AND t.outcome_position=batch.closing AND command.stop_position>=batch.cut))," ++
        "admission_cutoff=(SELECT coalesce(max(earlier.admission_id),0) FROM admission earlier " ++
        "WHERE earlier.session_ref=batch.session AND earlier.admission_position<command.stop_position)," ++
        "action_cutoff=(SELECT coalesce(max(acted.action_id),0) FROM action_operation acted JOIN model_output_item i " ++
        "ON i.operation_id=acted.parent_operation_id AND i.call_ordinal=acted.call_ordinal " ++
        "WHERE acted.session_ref=batch.session AND i.session_position<command.stop_position) " ++
        "FROM @rows(?1) batch WHERE command.target=batch.session AND command.session_ref=batch.session AND command.stop_position>=batch.window_start " ++
        "AND command.stop_position<CASE WHEN batch.window_end=batch.cut THEN batch.closing ELSE batch.window_end END",
    .Args = WindowRows,
    .expect = .{ .at_most = window_positions + 1 },
});

const copy_entries = copy(copying("conversation_entry", "e", .{
    .turn_id = "ft.turn_id",
    .source_admission_id = "fa.admission_id",
    .source_skill_admission_id = "sa.admission_id",
    .source_operation_id = "fc.operation_id",
}, "CROSS JOIN " ++ entries ++ entries_joins ++ entries_where));

const bind_messages = rsql.Write(.{
    .sql = "UPDATE admission @index(admission_session_order) SET turn_id=(SELECT e.turn_id FROM conversation_entry e WHERE e.source_admission_id=admission.admission_id) " ++
        "FROM @rows(?1) batch WHERE admission.session_ref=batch.session AND admission.turn_id IS NULL AND admission.admission_id IN " ++
        "(SELECT e.source_admission_id FROM conversation_entry e WHERE e.session_ref=batch.session AND " ++ inWindow("e.session_position", "window_end") ++ ")",
    .Args = WindowRows,
    .expect = .{ .at_most = window_positions },
});

const copy_actions = copy(copying("action_operation", "a", .{
    .action_id = newId("action_base", "a.action_id"),
    .parent_operation_id = "fc.operation_id",
    .resolution_code = whenSettled("resolution_code", "'indeterminate'"),
    .resolution_content_id = whenSettled("resolution_content_id", "batch.lost_content_id"),
    .acceptance_position = rules.render(tool_fulfillment.actionPosition("a")),
    .resolved_at = whenSettled("resolved_at", "@now"),
    .background_content_id = "NULL",
    .background_position = "NULL",
    .background_at = "NULL",
    .outcome_text = whenSettled("outcome_text", "NULL"),
    .outcome_link_at = whenSettled("outcome_link_at", "NULL"),
    .outcome_link_session = whenSettled("outcome_link_session", "NULL"),
    .outcome_completion = whenSettled("outcome_completion", "NULL"),
}, "CROSS JOIN " ++ window_actions ++ forkedCall("fc", "a.parent_operation_id") ++ items_where));

const copy_instructions = copy(copying("context_capture", "k", .{
    .admission_id = "NULL",
}, "CROSS JOIN " ++ window_instructions ++ entries_where));

const copy_skills = copy(copying("context_capture", "k", .{
    .admission_id = "fa.admission_id",
}, "CROSS JOIN " ++ window_skills ++ forkedAdmission("fa", "k.admission_id") ++ entries_where));

const value_columns = "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,admission_id,published_at) ";

fn handleSql(comptime prefix: []const u8) []const u8 {
    return "@concat(" ++ prefix ++ ",1000000000000000+f.action_id)";
}
const handle_random_bytes = 8;

// MySQL: a statement over plain parameters keeps its written join order only under @ordered.
const copy_held_values = rsql.Write(.{
    .sql = value_columns ++ "SELECT @ordered f.action_id,v.ordinal," ++ handleSql("?6") ++ ",v.publication_key,v.content_id,NULL,v.published_at FROM " ++
        heldValuesFrom("?1", "?2", "?3", "?5", valueAction("?4")),
    .Args = struct { source: []const u8, start: u64, end: u64, fork: []const u8, cut: u64, handle: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const copy_admitted_values = rsql.Write(.{
    .sql = value_columns ++ "SELECT @ordered f.action_id,v.ordinal," ++ handleSql("?5") ++ ",v.publication_key,v.content_id,fa.admission_id,v.published_at " ++
        "FROM admission fa @mysql_primary(admission_id) CROSS JOIN admission m @index(admission_activity) " ++
        "ON m.session_ref=?1 AND m.source_kind=fa.source_kind AND m.admission_position=fa.admission_position " ++
        "CROSS JOIN action_value v ON v.admission_id=m.admission_id CROSS JOIN action_operation a ON a.action_id=v.action_id" ++ valueAction("?2") ++
        " WHERE fa.session_ref=?2 AND fa.admission_id>=?3 AND fa.admission_id<?4 AND fa.source_kind=4",
    .Args = struct { source: []const u8, fork: []const u8, start: u64, end: u64, handle: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub const lost_result = "{\"error\":\"" ++ action_receipt.continued ++ "\"}";

const background_actions = rsql.Read(.{
    .sql = "SELECT DISTINCT f.action_id,a.background_position,a.background_at," ++ whenSettled("acceptance_position", "batch.closing+1") ++ " AS acceptance_position," ++
        "EXISTS(SELECT 1 FROM admission final JOIN conversation_entry heard ON heard.source_admission_id=final.admission_id " ++
        "WHERE final.source_action_id=a.action_id AND heard.session_position<batch.cut) AS delivered," ++
        "CASE WHEN f.resolution_code='indeterminate' THEN c.digest END AS uncertain_digest FROM @rows(?1) batch " ++ admission_from ++
        " CROSS JOIN action_operation a ON a.action_id=" ++ rules.render(sourced_input.actionId("m")) ++ valueAction("batch.session") ++
        " " ++ content_domain.Field.join("c", "f.resolution_content_id") ++
        "WHERE m.source_kind IN (3,4) AND f.background_position IS NULL ORDER BY f.action_id",
    .Args = AdmissionRows,
    .Row = struct {
        action_id: rsql.Positive,
        background_position: rsql.Positive,
        background_at: rsql.Positive,
        acceptance_position: rsql.Positive,
        delivered: bool,
        uncertain_digest: ?[32]u8,

        fn delivery(row: *const @This(), lost: *const content_domain.Import) action_receipt.Delivery {
            if (row.delivered) return .normal;
            if (row.uncertain_digest) |digest| {
                if (std.mem.eql(u8, &digest, &lost.digest)) return .continued_in_original;
            }
            return .recorded;
        }
    },
    .cardinality = .each,
});

const write_receipt = rsql.Write(.{
    .sql = "UPDATE action_operation SET background_content_id=?3,background_position=?4,background_at=?5,acceptance_position=?6 " ++
        "WHERE session_ref=@session(?1) AND action_id=?2",
    .Args = struct { session: rsql.SessionHead, action_id: u64, content_id: u64, position: u64, at: u64, acceptance: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const Receipts = struct {
    const capacity = 8;

    actions: [capacity]background_actions.Row = undefined,
    texts: [capacity]action_receipt.Bytes = undefined,
    count: u8 = 0,

    pub fn visit(receipts: *Receipts, row: *const background_actions.Row) bool {
        receipts.actions[receipts.count] = row.*;
        receipts.count += 1;
        return true;
    }
};

const advance = rsql.Write(.{
    .sql = "UPDATE session SET import_next_ordinal=?3 WHERE session_ref=@session(?1) AND import_next_ordinal=?2 AND import_sealed_at IS NULL",
    .Args = struct { session: rsql.SessionHead, from: u64, to: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Page = struct {
    pub const path: transition.Path = .edge;
    pub const pass: transition.Pass = .wide;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .bounds = .{.always}, .counts = .{.always}, .receipts = .{.paged}, .fault = .{.branch} });
    pub const round_budget = 4;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Page) transition.Owner {
        return transition.ownerOf(t.input.fork);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct {
        origin: Origin,
        rows: [WindowRows.bufferBytes(1)]u8,
        named: named_admissions.Result,
        admissions: AdmissionRows.Buffer,
        handle: [2 * handle_random_bytes]u8,
        lost: content_domain.Import,
        receipts: Receipts,
        derived: Derived,
    };
    pub const Input = struct { fork: []const u8, window: u32, scratch: *Scratch, io: std.Io };
    pub const Result = Paged;
    pub const Ordinary = error{InjectedCommitFailure};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    bounds: page_bounds.Result = undefined,
    counts: Counts = undefined,
    row: Window = undefined,

    pub fn step(t: *Page, r: *transition.Round(Page), ran: ?rounds.At) !transition.Next(Page) {
        const at = ran orelse {
            r.read(fork_facts, .{ .session = t.input.fork }, &t.found);
            t.input.scratch.lost = .ofBytes(lost_result, false);
            content_domain.lookup(r, &t.input.scratch.lost);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.found orelse return .{ .done = .not_open };
                t.input.scratch.origin = try Origin.parse(found.origin.slice());
                const origin = t.input.scratch.origin;
                const from = found.next_position_to_copy;
                const to = @min(from + t.input.window, origin.point.position);
                t.row = .{
                    .session = found.session.ref,
                    .source = origin.source,
                    .window_start = from,
                    .window_end = to,
                    .calls_start = from,
                    .calls_end = to + @intFromBool(origin.point.unfinished == .call and to == origin.point.position),
                    .previous_turn = 0,
                    .previous_cutoff = 0,
                    .cut = origin.point.position,
                    .running = origin.point.unfinished == .call,
                    .closing = origin.point.closing(),
                    .prefix = prefix: {
                        var buffer: [prefix_bytes]u8 = undefined;
                        break :prefix try .from(std.fmt.bufPrint(&buffer, "rui.core/fork/{s}/", .{found.session.ref}) catch unreachable);
                    },
                    .turn_base = 0,
                    .operation_base = 0,
                    .interrupt_base = 0,
                    .stop_base = 0,
                    .action_base = 0,
                    .lost_content_id = 0,
                };
                r.read(page_bounds, .{ .source = t.input.scratch.origin.source.slice(), .start = from, .end = to, .birth_id = origin.birth_id, .fork = t.input.fork }, &t.bounds);
                return .{ .round = .bounds };
            },
            .bounds => {
                const bounds = t.bounds orelse return .{ .done = .gone };
                if (t.row.window_start >= t.row.cut) return .{ .done = .complete };
                t.row.previous_turn = bounds.previous_turn;
                t.row.previous_cutoff = bounds.previous_cutoff;
                t.row.calls_start = @max(t.row.window_start, bounds.copied_call + 1);
                if (bounds.opening_call) |position| {
                    t.row.calls_end = @min(position + 1, t.row.cut + @intFromBool(t.row.running));
                }
                r.read(named_admissions, .{
                    .source = t.row.source.slice(),
                    .start = t.row.window_start,
                    .end = t.row.window_end,
                    .calls_start = t.row.calls_start,
                    .calls_end = t.row.calls_end,
                    .prefix = t.row.prefix.slice(),
                }, &t.input.scratch.named);
                r.read(count_window, t.bind(), &t.counts);
                return .{ .round = .counts };
            },
            .counts => {
                try t.write(r);
                t.input.scratch.derived.queue(r, &.{t.row.session});
                return t.readReceipts(r);
            },
            .receipts => {
                const receipts = &t.input.scratch.receipts;
                for (receipts.actions[0..receipts.count], receipts.texts[0..receipts.count]) |*action, *bytes| {
                    const id = action.action_id.get();
                    const text = action_receipt.formatFor(id, bytes, action.delivery(&t.input.scratch.lost));
                    var value: content_domain.Import = .ofBytes(text, false);
                    const content_id = try content_domain.singleChunk(r, &value, text);
                    r.write(write_receipt, .{
                        .session = t.found.?.session,
                        .action_id = id,
                        .content_id = content_id,
                        .position = action.background_position.get(),
                        .at = action.background_at.get(),
                        .acceptance = action.acceptance_position.get(),
                    });
                }
                if (receipts.count == Receipts.capacity) return t.readReceipts(r);
                try publishHead(r, t.found.?.session, &t.input.scratch.derived);
                if (r.faults().before_commit) return .{ .round = .fault };
                return .commit;
            },
            .fault => return error.InjectedCommitFailure,
        }
    }

    fn bind(t: *Page) WindowRows {
        var rows: WindowRows.Slice = .init(&t.input.scratch.rows);
        rows.add(t.row);
        return rows.args();
    }

    fn readReceipts(t: *Page, r: *transition.Round(Page)) transition.Next(Page) {
        const receipts = &t.input.scratch.receipts;
        receipts.count = 0;
        const admissions = &t.input.scratch.admissions;
        if (admissions.count != 0) r.readEach(background_actions, admissions.args(), Receipts.capacity, receipts);
        return .{ .round = .receipts };
    }

    fn write(t: *Page, r: *transition.Round(Page)) !void {
        const n = t.counts;
        t.row.turn_base = try r.identities(.turn_id, n.turns);
        t.row.operation_base = try r.identities(.operation_id, n.calls);
        const named = t.input.scratch.named.slice();
        var commands: u64 = 0;
        var values: u64 = 0;
        for (named) |row| {
            commands += @intFromBool(row.needs_command);
            values += @intFromBool(row.has_value);
        }
        const admission_base = try r.identities(.admission_id, named.len);
        t.row.interrupt_base = try r.identities(.command_seq, n.interrupts + commands + n.stops);
        const command_base = t.row.interrupt_base + n.interrupts;
        t.row.stop_base = command_base + commands;
        t.row.action_base = try r.identities(.action_id, n.actions);
        const scratch = t.input.scratch;
        if (n.unsettled_actions != 0) t.row.lost_content_id = try content_domain.singleChunk(r, &scratch.lost, lost_result);
        var random: [handle_random_bytes]u8 = undefined;
        try std.Io.randomSecure(t.input.io, &random);
        scratch.handle = std.fmt.bytesToHex(random, .lower);
        const rows = t.bind();
        r.writeCount(copy_turns, rows, n.turns);
        r.writeCount(copy_interrupts, rows, n.interrupts);
        r.writeCount(copy_calls, rows, n.calls);
        r.writeCount(copy_items, rows, n.items);
        r.writeCount(copy_actions, rows, n.actions);
        r.writeCount(copy_pages, .{
            .source = t.input.scratch.origin.source.slice(),
            .start = t.row.window_start,
            .end = t.row.window_end,
            .fork = &t.found.?.session.ref,
        }, n.pages);
        scratch.admissions = .{};
        if (named.len != 0) {
            for (named) |row| scratch.admissions.add(.{
                .session = t.row.session,
                .admission_id = row.admission_id,
                .cut = t.row.cut,
                .closing = t.row.closing,
                .prefix = t.row.prefix,
                .command_base = command_base,
                .admission_base = admission_base,
            });
            r.writeCount(copy_admission_commands, scratch.admissions.args(), commands);
            r.writeCount(copy_admissions, scratch.admissions.args(), named.len);
            if (values != 0) r.writeCount(copy_admitted_values, .{
                .source = scratch.origin.source.slice(),
                .fork = &t.found.?.session.ref,
                .start = admission_base,
                .end = admission_base + named.len,
                .handle = &scratch.handle,
            }, values);
        }
        r.writeCount(copy_stops, rows, n.stops);
        r.write(renew_stop_selection, rows);
        r.writeCount(copy_instructions, rows, n.instructions);
        r.writeCount(copy_skills, rows, n.skills);
        r.writeCount(copy_entries, rows, n.entries);
        r.write(bind_messages, rows);
        r.write(renew_turns, rows);
        r.write(renew_call_inputs, rows);
        r.writeCount(copy_held_values, .{
            .source = scratch.origin.source.slice(),
            .start = t.row.window_start,
            .end = t.row.window_end,
            .fork = &t.found.?.session.ref,
            .cut = t.row.cut,
            .handle = &scratch.handle,
        }, n.held_values);
        r.write(advance, .{ .session = t.found.?.session, .from = t.row.window_start, .to = t.row.window_end });
    }

    pub fn committed(t: *const Page) Paged {
        return if (t.row.window_end < t.row.cut) .more else .complete;
    }
};

// MySQL: takes no index range from the updated row, so "the latest entry before this call" reads the whole history.
fn renewedAdmission(comptime source: []const u8) []const u8 {
    return "SELECT f.admission_id FROM admission s JOIN command k ON k.command_key=s.command_key " ++
        "JOIN admission f ON f.command_key=" ++ forkedKey("k") ++ " WHERE s.admission_id=" ++ source;
}

const renewed_first = "CASE WHEN turn.turn_id>=batch.turn_base THEN (" ++ renewedAdmission("turn.first_admission_id") ++ ") ELSE turn.first_admission_id END";

const renew_turns = rsql.Write(.{
    .sql = "UPDATE turn @index(turn_session_latest) SET " ++
        "operation_id=(SELECT max(m.operation_id) FROM model_call m WHERE m.turn_id=turn.turn_id AND m.session_ref=batch.session)," ++
        "input_cutoff=coalesce((SELECT max(a.admission_id) FROM admission a WHERE a.session_ref=batch.session AND a.turn_id=turn.turn_id)," ++ renewed_first ++ ")," ++
        "first_admission_id=" ++ renewed_first ++ " FROM @rows(?1) batch WHERE turn.session_ref=batch.session AND turn.turn_id>=batch.previous_turn",
    .Args = WindowRows,
    .expect = .{ .at_most = window_positions + 2 },
});

const renew_call_inputs = rsql.Write(.{
    .sql = "UPDATE model_call @index(model_call_admission) SET input_cutoff=max(coalesce((" ++
        renewedAdmission("CASE WHEN model_call.admission_position<batch.calls_start THEN batch.previous_cutoff ELSE model_call.input_cutoff END") ++ "),0)," ++
        "(SELECT t.first_admission_id FROM turn t WHERE t.turn_id=model_call.turn_id)) FROM @rows(?1) batch " ++
        "WHERE model_call.session_ref=batch.session AND " ++ inWindow("model_call.admission_position", "calls_end"),
    .Args = WindowRows,
    .expect = .{ .at_most = window_positions + 1 },
});

const Refused = struct { revision: u64, call_position: u64, position: u64, at: u64 };

const source_refusals = rsql.Read(.{
    .sql = "SELECT r.revision,m.admission_position AS call_position,r.refused_position AS position,r.refused_at AS at " ++
        "FROM session_revision r JOIN model_call m ON m.operation_id=r.refused_operation_id " ++
        "WHERE r.session_ref=?1 AND r.refused_position<?2 AND r.revision>?3 ORDER BY r.revision",
    .Args = struct { session: []const u8, cut: u64, after: u64 },
    .Row = Refused,
    .cardinality = .each,
});

const renew_refusal = rsql.Write(.{
    .sql = "UPDATE session_revision SET refused_operation_id=(SELECT m.operation_id FROM model_call m WHERE m.session_ref=@session(?1) AND m.admission_position=?3)," ++
        "refused_position=?4,refused_at=?5 WHERE session_ref=@session(?1) AND revision=?2",
    .Args = struct { session: rsql.SessionHead, revision: u64, call_position: u64, position: u64, at: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const sealing_source = rsql.Read(.{
    .sql = "SELECT birth_id FROM session WHERE session_ref=?1 AND birth_id=?2",
    .Args = struct { source: []const u8, birth_id: u64 },
    .Row = struct { birth_id: u64 },
    .cardinality = .optional,
});

const entry_totals = "FROM conversation_entry e " ++ content_domain.Field.joinStored("c", "e.content_id") ++ "WHERE e.session_ref=?1 AND e.entry_kind IN (1,2,4,5)";
const rejection_totals = "FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id AND i.session_ref=o.session_ref AND i.item_kind=3 " ++
    content_domain.Field.joinStored("c", "i.rejection_content_id") ++ "WHERE o.session_ref=?1 AND o.resolution_code IN ('answer','compacted','tool_proposals') AND i.acceptance_position IS NOT NULL";
const background_totals = "FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.background_content_id") ++ "WHERE a.session_ref=?1 AND a.background_position IS NOT NULL";
const result_totals = "FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.resolution_content_id") ++ "WHERE a.session_ref=?1 AND a.background_position IS NULL AND a.acceptance_position IS NOT NULL";

const History = struct {
    entry_bytes: u64,
    entry_parts: u64,
    item_bytes: u64,
    rejection_bytes: u64,
    background_bytes: u64,
    background_parts: u64,
    result_bytes: u64,
    result_parts: u64,
    first_entry_parts: ?u64,
    first_background_parts: ?u64,
    first_result_parts: ?u64,
    queued: ?u64,
    last_action: u64,

    fn firstParts(history: *const History) ?u64 {
        var first: ?u64 = null;
        for ([_]?u64{ history.first_entry_parts, history.first_background_parts, history.first_result_parts }) |found| {
            const position = found orelse continue;
            first = @min(position, first orelse position);
        }
        return first;
    }
};

const history_read = rsql.Read(.{
    .sql = model_admission.queue_boundary ++ "SELECT (SELECT coalesce(sum(c.byte_length),0) " ++ entry_totals ++ ") AS entry_bytes," ++
        "(SELECT count(*) " ++ entry_totals ++ " AND c.form<>0) AS entry_parts," ++
        "(" ++ history_floor.item_bytes_sql ++ " WHERE i.session_ref=?1) AS item_bytes," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ rejection_totals ++ ") AS rejection_bytes," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ background_totals ++ ") AS background_bytes," ++
        "(SELECT count(*) " ++ background_totals ++ " AND c.form<>0) AS background_parts," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ result_totals ++ ") AS result_bytes," ++
        "(SELECT count(*) " ++ result_totals ++ " AND c.form<>0) AS result_parts," ++
        "(SELECT min(e.session_position) " ++ entry_totals ++ " AND e.entry_kind=1 AND c.form<>0) AS first_entry_parts," ++
        "(SELECT min(a.background_position) " ++ background_totals ++ " AND c.form<>0) AS first_background_parts," ++
        "(SELECT min(a.acceptance_position) " ++ result_totals ++ " AND c.form<>0) AS first_result_parts," ++
        "(SELECT max(m.admission_id) FROM admission m WHERE m.session_ref=?1 AND " ++ model_admission.queued_input_sql ++ ") AS queued," ++
        "(SELECT coalesce(max(a.action_id),0) FROM action_operation a WHERE a.session_ref=?1) AS last_action",
    .Args = struct { session: []const u8 },
    .Row = History,
    .cardinality = .one,
});

const Settled = struct {
    operation_id: rsql.Positive,
    admission_position: rsql.Positive,
    compacted: bool,
    uncached: ?u64,
    cache_read: ?u64,
    cache_write: ?u64,
    output: ?u64,
    floor: ?rsql.Positive,
    provider: connection.Name,
    codec: provider_name.Codec,
    model: Bounded(model_capability.max_model_bytes),
    compaction_instructions: bool,
    imported: bool,
    last_item: ?u64,

    fn binding(call: *const Settled) model_admission.StoredContext.Binding {
        return .{ .provider = call.provider, .codec = call.codec, .model = call.model };
    }

    fn base(call: *const Settled) model_admission.StoredContext.Base {
        return .{
            .position = call.admission_position.get(),
            .floor = if (call.floor) |value| value.get() else 0,
            .binding = call.binding(),
            .host = compaction_writer.hostWrote(call.imported, call.codec, call.compaction_instructions),
        };
    }
};

fn settledSql(comptime index: []const u8, comptime where: []const u8) []const u8 {
    return "SELECT m.operation_id,m.admission_position,m.resolution_code='compacted' AS compacted,m.usage_uncached_tokens AS uncached,m.usage_cache_read_tokens AS cache_read," ++
        "m.usage_cache_write_tokens AS cache_write,m.usage_output_tokens AS output,m.history_floor AS floor,r.provider,r.codec,coalesce(r.model,'') AS model," ++
        "r.compaction_instructions_content_id IS NOT NULL AS compaction_instructions,m.import_ordinal IS NOT NULL AS imported," ++
        "(SELECT max(i.session_position) FROM model_output_item i @mysql_primary(operation_id) WHERE i.operation_id=m.operation_id AND i.session_ref=m.session_ref) AS last_item " ++
        "FROM model_call m @index(" ++ index ++ ") JOIN session_revision r ON r.session_ref=m.session_ref AND r.revision=m.settings_revision WHERE m.session_ref=?1 AND " ++ where ++
        " ORDER BY m.admission_position DESC LIMIT 2";
}

const newest_settled = rsql.Read(.{
    .sql = settledSql("model_call_admission", "m.resolution_code IN ('answer','compacted','tool_proposals')"),
    .Args = struct { session: []const u8 },
    .Row = Settled,
    .cardinality = .each,
});

const newest_compacted = rsql.Read(.{
    .sql = settledSql("model_call_compaction_bases", "m.purpose=1 AND m.resolution_code='compacted'"),
    .Args = struct { session: []const u8 },
    .Row = Settled,
    .cardinality = .each,
});

const Newest = struct {
    calls: [2]Settled = undefined,
    count: u8 = 0,

    pub fn visit(newest: *Newest, row: *const Settled) bool {
        newest.calls[newest.count] = row.*;
        newest.count += 1;
        return true;
    }
};

const Refusals = struct {
    const capacity = 8;

    rows: [capacity]Refused = undefined,
    count: u8 = 0,

    pub fn visit(refusals: *Refusals, row: *const Refused) bool {
        refusals.rows[refusals.count] = row.*;
        refusals.count += 1;
        return true;
    }
};

const write_history = rsql.Write(.{
    .sql = "UPDATE session_state SET history_entry_bytes=?2,history_entry_parts=?3,history_item_bytes=?4,history_result_bytes=?5,history_result_parts=?6," ++
        "first_parts_position=?7,context=?8,context_base_position=?9,context_base_operation=?10 WHERE session_ref=@session(?1)",
    .Args = struct {
        session: rsql.SessionHead,
        entry_bytes: u64,
        entry_parts: u64,
        item_bytes: u64,
        result_bytes: u64,
        result_parts: u64,
        first_parts: ?u64,
        context: ?[]const u8,
        base_position: ?u64,
        base_operation: ?u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const seal_session = rsql.Write(.{
    .sql = "UPDATE session SET import_sealed_at=@now WHERE session_ref=@session(?1) AND import_sealed_at IS NULL",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Seal = struct {
    pub const path: transition.Path = .edge;
    pub const pass: transition.Pass = .wide;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .source = .{.always}, .history = .{.always}, .refusals = .{.paged}, .derived = .{.always}, .fault = .{.branch} });
    pub const round_budget = 5;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Seal) transition.Owner {
        return transition.ownerOf(t.input.fork);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct {
        origin: Origin,
        history: History,
        stop_key: StopKey,
        settled: Newest,
        compacted: Newest,
        refusals: Refusals,
        context: model_admission.StoredContext.Text,
        derived: Derived,
    };
    pub const Input = struct { fork: []const u8, scratch: *Scratch };
    pub const Result = Sealed;
    pub const Ordinary = error{InjectedCommitFailure};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    source: sealing_source.Result = null,
    refused_after: u64 = 0,

    pub fn step(t: *Seal, r: *transition.Round(Seal), ran: ?rounds.At) !transition.Next(Seal) {
        const scratch = t.input.scratch;
        const at = ran orelse {
            r.read(fork_facts, .{ .session = t.input.fork }, &t.found);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.found orelse return .{ .done = .not_open };
                scratch.origin = try Origin.parse(found.origin.slice());
                r.read(sealing_source, .{ .source = scratch.origin.source.slice(), .birth_id = scratch.origin.birth_id }, &t.source);
                return .{ .round = .source };
            },
            .source => {
                if (t.source == null) return .{ .done = .gone };
                if (t.found.?.next_position_to_copy < scratch.origin.point.position) return .{ .done = .pages_remain };
                scratch.settled = .{};
                scratch.compacted = .{};
                r.read(history_read, .{ .session = t.input.fork }, &scratch.history);
                r.readEach(newest_settled, .{ .session = t.input.fork }, 2, &scratch.settled);
                r.readEach(newest_compacted, .{ .session = t.input.fork }, 2, &scratch.compacted);
                return .{ .round = .history };
            },
            .history => {
                try t.writeHistory(r);
                return t.readRefusals(r);
            },
            .refusals => {
                const found = t.found.?;
                for (scratch.refusals.rows[0..scratch.refusals.count]) |refused| {
                    r.write(renew_refusal, .{ .session = found.session, .revision = refused.revision, .call_position = refused.call_position, .position = refused.position, .at = refused.at });
                    t.refused_after = refused.revision;
                }
                if (scratch.refusals.count == Refusals.capacity) return t.readRefusals(r);
                r.write(seal_session, .{ .session = found.session });
                scratch.derived.queue(r, &.{found.session.ref});
                return .{ .round = .derived };
            },
            .derived => {
                try publishHead(r, t.found.?.session, &scratch.derived);
                if (r.faults().before_commit) return .{ .round = .fault };
                return .commit;
            },
            .fault => return error.InjectedCommitFailure,
        }
    }

    fn readRefusals(t: *Seal, r: *transition.Round(Seal)) transition.Next(Seal) {
        const scratch = t.input.scratch;
        scratch.refusals = .{};
        r.readEach(source_refusals, .{ .session = scratch.origin.source.slice(), .cut = scratch.origin.point.position, .after = t.refused_after }, Refusals.capacity, &scratch.refusals);
        return .{ .round = .refusals };
    }

    fn writeHistory(t: *Seal, r: *transition.Round(Seal)) !void {
        const scratch = t.input.scratch;
        const history = &scratch.history;
        if (history.queued) |cutoff| try writeStop(r, t.found.?.session, &scratch.stop_key, scratch.origin.point.position, cutoff, history.last_action);
        const bases = scratch.compacted.calls[0..scratch.compacted.count];
        var context: model_admission.StoredContext = .{ .base = if (bases.len != 0) bases[0].base() else null };
        if (scratch.settled.count != 0) {
            const call = &scratch.settled.calls[0];
            const older: usize = @intFromBool(call.compacted);
            context.usage = .{
                .counts = if (call.uncached) |uncached| .{
                    .uncached = uncached,
                    .cache_read = call.cache_read orelse return error.CorruptStore,
                    .cache_write = call.cache_write orelse return error.CorruptStore,
                    .output = call.output orelse return error.CorruptStore,
                } else null,
                .position = call.last_item orelse call.admission_position.get(),
                .result = call.admission_position.get(),
                .floor = if (call.floor) |value| value.get() else 0,
                .binding = call.binding(),
                .base = if (bases.len > older) bases[older].base() else null,
            };
        }
        const stored = context.usage != null or context.base != null;
        if (stored) scratch.context = context.encode();
        r.write(write_history, .{
            .session = t.found.?.session,
            .entry_bytes = history.entry_bytes,
            .entry_parts = history.entry_parts,
            .item_bytes = history.item_bytes,
            .result_bytes = history.rejection_bytes + history.background_bytes + history.result_bytes,
            .result_parts = history.background_parts + history.result_parts,
            .first_parts = history.firstParts(),
            .context = if (stored) scratch.context.slice() else null,
            .base_position = if (context.base) |base| base.position else null,
            .base_operation = if (bases.len != 0) bases[0].operation_id.get() else null,
        });
    }

    pub fn committed(_: *const Seal) Sealed {
        return .sealed;
    }
};

test "a fork's copy writes every column but the cleared and stamped ones" {
    try std.testing.expectEqualStrings("s.operation_id,s.item_ordinal,s.first_ordinal,s.item_parts", copiedColumns("model_output_page", "s."));
    try std.testing.expectEqualStrings(
        "session_ref,revision,command_key,provider,codec,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode," ++
            "output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,effort_source_revision,app_tool_set_id," ++
            "compaction_instructions_content_id,metadata_content_id,changed_fields,change_position,changed_at,refused_operation_id,refused_position,refused_at",
        copiedColumns("session_revision", ""),
    );
}
