//! A fork is a new Session holding another's history up to a cut. One transaction opens it, one
//! copies each window of positions, and one seals it. Rows go from set to set in the Store.

const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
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

pub const window_positions = 256;

pub const Refusal = enum {
    session_not_found,
    session_importing,
    message_not_found,
    /// A value published by an Action still running at the cut is already in the history: the
    /// fork's settled Action could not own it.
    running_action_value,
};

pub const Opened = union(enum) {
    opened: change_ring.Id,
    refused: Refusal,
};

pub const Paged = enum { more, complete, not_open };

pub const Sealed = enum { sealed, not_open, pages_remain };

const prefix_bytes = "rui.core/fork/".len + session_id.bytes + 1;
const source_id_bytes = 2 * (session_id.bytes + 1) + 20 + 2;

const Ref = Bounded(session_id.bytes);

/// What an unsealed fork's `import_source_id` holds, so a page needs only the fork.
const Origin = struct {
    source: Ref,
    cut: u64,
    running: bool,

    fn format(source: []const u8, cut: u64, running: bool, fork: []const u8, buffer: *[source_id_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{d}/{d}/{s}", .{ source, cut, @intFromBool(running), fork }) catch unreachable;
    }

    fn parse(text: []const u8) !Origin {
        var parts = std.mem.splitScalar(u8, text, '/');
        const source = parts.next() orelse return error.CorruptStore;
        const cut = std.fmt.parseInt(u64, parts.next() orelse return error.CorruptStore, 10) catch return error.CorruptStore;
        const running = parts.next() orelse return error.CorruptStore;
        return .{ .source = Ref.from(source) catch return error.CorruptStore, .cut = cut, .running = std.mem.eql(u8, running, "1") };
    }
};

/// The INSERT of a copy from `@rows(?1) batch` and `from`: `set` names the columns whose value
/// is not the one `alias` holds or the fork's ref, as catalog.copies classifies them.
fn copying(comptime table: []const u8, comptime alias: []const u8, comptime set: anytype, comptime from: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(400_000);
        var columns: []const u8 = "";
        var values: []const u8 = "";
        var used: usize = 0;
        var each = std.mem.splitScalar(u8, catalog.copiedColumns(table, ""), ',');
        while (each.next()) |column| {
            const value: []const u8 = if (@hasField(@TypeOf(set), column)) value: {
                used += 1;
                break :value @field(set, column);
            } else switch (catalog.copyOf(table, column)) {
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

/// A fork's turn ends before the cut where the source's did, and is otherwise the one the cut ends.
fn forkedOutcomePosition(comptime turn: []const u8) []const u8 {
    return "coalesce(" ++ beforeCut(turn ++ ".outcome_position", turn ++ ".outcome_position") ++ ",batch.closing)";
}

/// Joins `as`, the fork's turn for the source turn `id`.
fn forkedTurn(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN turn " ++ source ++ " ON " ++ source ++ ".turn_id=" ++ id ++
        " LEFT JOIN turn " ++ as ++ " ON " ++ as ++ ".session_ref=batch.session AND " ++ as ++ ".outcome_position=" ++ forkedOutcomePosition(source) ++
        " AND " ++ source ++ ".turn_id IS NOT NULL";
}

/// Joins `as`, the fork's admission for the source admission `id`, by its command.
fn forkedAdmission(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    const command = as ++ "k";
    return " LEFT JOIN admission " ++ source ++ " ON " ++ source ++ ".admission_id=" ++ id ++
        " LEFT JOIN command " ++ command ++ " ON " ++ command ++ ".command_key=" ++ source ++ ".command_key" ++
        " LEFT JOIN admission " ++ as ++ " ON " ++ as ++ ".command_key=" ++ forkedKey(command);
}

/// Joins `as`, the fork's call for the source call `id`, by its position.
fn forkedCall(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN model_call " ++ source ++ " ON " ++ source ++ ".operation_id=" ++ id ++
        " LEFT JOIN model_call " ++ as ++ " ON " ++ as ++ ".session_ref=batch.session AND " ++ as ++ ".admission_position=" ++ source ++ ".admission_position";
}

/// Joins `as`, the fork's Action for the source Action `id`, by its call and ordinal.
fn forkedAction(comptime as: []const u8, comptime id: []const u8) []const u8 {
    const source = as ++ "s";
    return " LEFT JOIN action_operation " ++ source ++ " ON " ++ source ++ ".action_id=" ++ id ++
        forkedCall(as ++ "c", source ++ ".parent_operation_id") ++
        " LEFT JOIN action_operation " ++ as ++ " ON " ++ as ++ ".parent_operation_id=" ++ as ++ "c.operation_id AND " ++ as ++ ".call_ordinal=" ++ source ++ ".call_ordinal";
}

fn newId(comptime base: []const u8, comptime order: []const u8) []const u8 {
    return "batch." ++ base ++ "+row_number() OVER (ORDER BY " ++ order ++ ")-1";
}

/// A command's columns: `set` names what differs where the command is copied from.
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
        // A stop excludes what was admitted or proposed before it.
        .admission_cutoff = "CASE WHEN c.session_ref IS NULL THEN NULL ELSE (SELECT coalesce(max(earlier.admission_id),0) FROM admission earlier " ++
            "WHERE earlier.session_ref=batch.session AND earlier.admission_position<c.stop_position) END",
        .action_cutoff = "CASE WHEN c.session_ref IS NULL THEN NULL ELSE (SELECT coalesce(max(acted.action_id),0) FROM action_operation acted " ++
            "WHERE acted.session_ref=batch.session) END",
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
        "batch.import_id,'" ++ history_import.fork_source_system ++ "','1',batch.source_id,1,1,s.discover_mcp,s.follow_defaults " ++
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
        // A refusal names a call, which a page copies; the seal writes all three.
        .refused_operation_id = "NULL",
        .refused_position = "NULL",
        .refused_at = "NULL",
    }, "CROSS JOIN session_revision v CROSS JOIN command c " ++
        "WHERE v.session_ref=batch.source AND c.command_key=v.command_key ORDER BY v.revision"),
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

/// The command the stopped call of a running cut names, as a person's stop would.
const open_stop = rsql.Write(.{
    .sql = "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq," ++
        "session_ref,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++
        "VALUES(?2,?3,@session(?1),?4,1,'',0,0,?5,@session(?1),0,0,?6,@now,0)",
    .Args = struct { session: rsql.SessionHead, key: []const u8, kind: u8, digest: [32]u8, command_seq: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const running_value = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM action_operation a JOIN action_value v ON v.action_id=a.action_id " ++
        "JOIN conversation_entry e ON e.source_admission_id=v.admission_id WHERE a.session_ref=?1 AND a.background_position<?2 " ++
        "AND (a.acceptance_position IS NULL OR a.acceptance_position>=?2) AND e.session_position<?2) AS found",
    .Args = struct { session: []const u8, cut: u64 },
    .Row = struct { found: bool },
    .cardinality = .one,
});

const source_facts = rsql.Read(.{
    .sql = "SELECT workspace_key," ++ history_import.importOpenSql("session") ++ " AS importing," ++
        "(SELECT count(*) FROM session_revision v WHERE v.session_ref=session.session_ref) AS revisions," ++
        "(SELECT count(*) FROM session_model_choice m WHERE m.session_ref=session.session_ref) AS model_choices " ++
        "FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { workspace_key: rsql.Positive, importing: bool, revisions: u64, model_choices: u64 },
    .cardinality = .optional,
});

pub const Open = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .draw = .{.paged}, .publication = .{.always} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Open) transition.Owner {
        return transition.ownerOf(t.input.source);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { source: []const u8, message: ?u64, io: std.Io };
    pub const Result = Opened;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    source: source_facts.Result = null,
    cut_facts: fork_cut.facts.Result = null,
    point: fork_cut.Point = undefined,
    running: running_value.Result = undefined,
    reference: change_ring.Id = undefined,
    taken: creation_domain.reference_taken.Result = undefined,
    publication: configuration_domain.Publication = undefined,
    // Queued writes read their bytes in place.
    rows: [OpeningRows.bufferBytes(1)]u8 = undefined,
    stop_key: [prefix_bytes + "stop".len]u8 = undefined,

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
                r.read(running_value, .{ .session = input.source, .cut = t.point.position }, &t.running);
                return t.draw(r);
            },
            .draw => {
                if (t.running.found) return .{ .done = .{ .refused = .running_action_value } };
                if (t.taken.taken) return t.draw(r);
                try t.publication.allocate(r, 1);
                return .{ .round = .publication };
            },
            .publication => {
                try t.write(r);
                return .commit;
            },
        }
    }

    fn draw(t: *Open, r: *transition.Round(Open)) !transition.Next(Open) {
        try r.rootReference(t.input.io, &t.reference);
        r.read(creation_domain.reference_taken, .{ .reference = try .from(&t.reference) }, &t.taken);
        return .{ .round = .draw };
    }

    fn write(t: *Open, r: *transition.Round(Open)) !void {
        const source = t.source.?;
        const fork: []const u8 = &t.reference;
        const running: u64 = @intFromBool(t.point.running);
        // A cancelled turn takes the position after its stopped call.
        const next = t.point.position + running + 1;
        const head: rsql.SessionHead = .{ .ref = t.reference, .workspace_key = .of(source.workspace_key.get()), .next_position = .of(next) };
        r.created(head, .idle);

        var prefix: [prefix_bytes]u8 = undefined;
        var source_id: [source_id_bytes]u8 = undefined;
        var rows: OpeningRows.Slice = .init(&t.rows);
        rows.add(.{
            .session = t.reference,
            .source = try Ref.from(t.input.source),
            .cut = t.point.position,
            .prefix = try .from(std.fmt.bufPrint(&prefix, "rui.core/fork/{s}/", .{fork}) catch unreachable),
            .source_id = try .from(Origin.format(t.input.source, t.point.position, t.point.running, fork, &source_id)),
            .command_base = try r.identities(.command_seq, source.revisions),
            .birth_id = try r.identity(.birth_id),
            .created_seq = (try t.publication.at(0)).value,
            .import_id = try r.identity(.import_id),
        });
        const args = rows.args();
        r.writeCount(open_session, args, 1);
        r.write(open_state, .{ .session = head, .next = next, .detail = session_state.detail.idle_text });
        r.writeCount(open_model_choices, args, source.model_choices);
        r.writeCount(open_revision_commands, args, source.revisions);
        r.writeCount(open_revisions, args, source.revisions);
        if (t.point.running) {
            r.write(open_stop, .{
                .session = head,
                .key = std.fmt.bufPrint(&t.stop_key, "rui.core/fork/{s}/stop", .{fork}) catch unreachable,
                .kind = command_replay.codeOf(.session_stop),
                .digest = @splat(0),
                .command_seq = try r.identity(.command_seq),
                .position = t.point.position,
            });
        }
    }

    pub fn committed(t: *const Open) Opened {
        return .{ .opened = t.reference };
    }
};

const fork_facts = rsql.Read(.{
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ ",session.import_next_ordinal AS next_position_to_copy,session.import_source_id AS origin " ++
        "FROM session LEFT JOIN session_state session_state ON session_state.session_ref=session.session_ref " ++
        "WHERE session.session_ref=?1 AND session.import_source_system='" ++ history_import.fork_source_system ++ "' AND session.import_sealed_at IS NULL",
    .Args = struct { session: []const u8 },
    .Row = struct { session: rsql.SessionHead, next_position_to_copy: u64, origin: Bounded(source_id_bytes) },
    .cardinality = .optional,
});

/// One row every statement of a page reads: the window, and the first id it takes of each kind.
const Window = struct {
    session: change_ring.Id,
    source: Ref,
    window_start: u64,
    window_end: u64,
    /// Past `window_end` by the one call a running cut copies stopped.
    calls_end: u64,
    cut: u64,
    running: bool,
    /// The position the turn open at the cut ends at.
    closing: u64,
    prefix: Bounded(prefix_bytes),
    turn_base: u64,
    operation_base: u64,
    admission_base: u64,
    interrupt_base: u64,
    command_base: u64,
    stop_base: u64,
    action_base: u64,
    /// The result of an Action the cut leaves running.
    lost_content_id: u64,
};
const WindowRows = rsql.RowListOf(Window, 1);

fn inWindow(comptime position: []const u8, comptime end: []const u8) []const u8 {
    return position ++ ">=batch.window_start AND " ++ position ++ "<batch." ++ end;
}

const window_entries = "e.session_ref=batch.source AND " ++ inWindow("e.session_position", "window_end");
const window_calls = "o.session_ref=batch.source AND " ++ inWindow("o.admission_position", "calls_end");

fn namedTurn(comptime turn: []const u8) []const u8 {
    return "(" ++ turn ++ ".turn_id IN (SELECT e.turn_id FROM conversation_entry e WHERE " ++ window_entries ++ ") OR " ++
        turn ++ ".turn_id IN (SELECT o.turn_id FROM model_call o WHERE " ++ window_calls ++ "))";
}

const named_admission = "(m.admission_id IN (SELECT e.source_admission_id FROM conversation_entry e WHERE " ++ window_entries ++ ") OR " ++
    "m.admission_id IN (SELECT t.first_admission_id FROM turn t WHERE t.session_ref=batch.source AND " ++ namedTurn("t") ++ "))";

const held_command = " LEFT JOIN command held ON held.command_key=" ++ forkedKey("c");

// What each copy takes: the count and the insert share it.

const turns_from = "turn st LEFT JOIN turn held ON held.session_ref=batch.session AND held.outcome_position=" ++ forkedOutcomePosition("st") ++
    " WHERE st.session_ref=batch.source AND " ++ namedTurn("st") ++ " AND held.turn_id IS NULL";

const interrupts_from = "command c" ++ held_command ++
    " WHERE c.command_key IN (SELECT o.interrupted_by_command_key FROM model_call o WHERE " ++ window_calls ++ ") AND held.command_seq IS NULL";

const calls_joins = forkedTurn("ft", "o.turn_id") ++ " LEFT JOIN command ik ON ik.command_key=o.interrupted_by_command_key";
const calls_where = " WHERE " ++ window_calls;

const items_joins = forkedCall("fc", "i.operation_id");
const items_where = " WHERE i.session_ref=batch.source AND " ++ inWindow("i.session_position", "window_end");

/// The pages of the window's items. A page carries no Session, so this binds no rows.
fn pagesFrom(comptime source: []const u8, comptime start: []const u8, comptime end: []const u8, comptime fork: []const u8) []const u8 {
    return "model_output_item i CROSS JOIN model_output_page p ON p.operation_id=i.operation_id AND p.item_ordinal=i.item_ordinal " ++
        "LEFT JOIN model_call fcs ON fcs.operation_id=i.operation_id " ++
        "LEFT JOIN model_call fc ON fc.session_ref=" ++ fork ++ " AND fc.admission_position=fcs.admission_position " ++
        "WHERE i.session_ref=" ++ source ++ " AND i.session_position>=" ++ start ++ " AND i.session_position<" ++ end;
}

const admission_commands_joins = forkedTurn("ft", "c.turn_id") ++ forkedCall("fc", "c.operation_id") ++ forkedAction("fx", "c.action_id") ++ held_command;
const admission_commands_where = " WHERE c.command_key IN (SELECT m.command_key FROM admission m WHERE m.session_ref=batch.source AND " ++ named_admission ++
    ") AND held.command_seq IS NULL";

const stops_joins = forkedTurn("ft", "c.turn_id") ++ forkedTurn("sel", "c.selected_turn_id") ++ forkedCall("fc", "c.operation_id") ++ forkedAction("fx", "c.action_id") ++ held_command;
const stops_where = " WHERE c.session_ref=batch.source AND " ++ inWindow("c.stop_position", "window_end") ++ " AND held.command_seq IS NULL AND " ++
    "NOT EXISTS(SELECT 1 FROM model_call o WHERE o.interrupted_by_command_key=c.command_key AND " ++ window_calls ++ ")";

const admissions_joins = " LEFT JOIN command k ON k.command_key=m.command_key LEFT JOIN admission held ON held.command_key=" ++ forkedKey("k") ++
    forkedTurn("ft", "m.turn_id") ++ forkedTurn("rt", "m.retry_turn_id") ++
    forkedAction("fx", "m.source_action_id");
const admissions_where = " WHERE m.session_ref=batch.source AND " ++ named_admission ++ " AND held.admission_id IS NULL";

const entries_joins = forkedTurn("ft", "e.turn_id") ++ forkedAdmission("fa", "e.source_admission_id") ++
    forkedAdmission("sa", "e.source_skill_admission_id") ++ forkedCall("fc", "e.source_operation_id");
const entries_where = " WHERE " ++ window_entries;

const window_actions = "model_output_item i CROSS JOIN action_operation a ON a.parent_operation_id=i.operation_id AND a.call_ordinal=i.call_ordinal";

/// Whether the Action had its result before the cut. One without, past a settled call, runs in the background.
const settled = "a.acceptance_position<batch.cut";

fn whenSettled(comptime column: []const u8, comptime otherwise: []const u8) []const u8 {
    return "CASE WHEN " ++ settled ++ " THEN a." ++ column ++ " ELSE " ++ otherwise ++ " END";
}

const window_instructions = "conversation_entry e CROSS JOIN context_capture k ON k.session_ref=e.session_ref AND k.sequence=e.source_capture_sequence";
const window_skills = "conversation_entry e CROSS JOIN context_capture k ON k.admission_id=e.source_skill_admission_id AND k.position=e.source_skill_position";

/// The fork's Action `f` for the source's `a`.
fn valueAction(comptime fork: []const u8) []const u8 {
    return " CROSS JOIN model_call made ON made.operation_id=a.parent_operation_id " ++
        "CROSS JOIN model_call fc ON fc.session_ref=" ++ fork ++ " AND fc.admission_position=made.admission_position " ++
        "CROSS JOIN action_operation f ON f.parent_operation_id=fc.operation_id AND f.call_ordinal=a.call_ordinal";
}

/// Values no message carries, with their Action. A value carries no Session, so these bind no rows.
fn heldValuesFrom(comptime source: []const u8, comptime start: []const u8, comptime end: []const u8, comptime cut: []const u8, comptime joins: []const u8) []const u8 {
    return window_actions ++ " CROSS JOIN action_value v ON v.action_id=a.action_id" ++ joins ++
        " WHERE i.session_ref=" ++ source ++ " AND i.session_position>=" ++ start ++ " AND i.session_position<" ++ end ++
        " AND v.admission_id IS NULL AND a.acceptance_position<" ++ cut;
}

/// Values a message of the window carries, with that message.
fn sentValuesFrom(comptime source: []const u8, comptime start: []const u8, comptime end: []const u8, comptime joins: []const u8) []const u8 {
    return "conversation_entry e CROSS JOIN action_value v ON v.admission_id=e.source_admission_id" ++ joins ++
        " WHERE e.session_ref=" ++ source ++ " AND e.session_position>=" ++ start ++ " AND e.session_position<" ++ end ++ " AND e.entry_kind=1";
}

/// The joins from a sent value to the fork's Action and admission for it.
fn sentValueJoins(comptime fork: []const u8, comptime prefix: []const u8) []const u8 {
    return " CROSS JOIN action_operation a ON a.action_id=v.action_id" ++ valueAction(fork) ++
        " CROSS JOIN admission m ON m.admission_id=v.admission_id CROSS JOIN command k ON k.command_key=m.command_key " ++
        "CROSS JOIN admission fa ON fa.command_key=@concat(" ++ prefix ++ ",k.command_seq)";
}

const Counts = struct {
    turns: u64,
    interrupts: u64,
    calls: u64,
    items: u64,
    pages: u64,
    admission_commands: u64,
    admissions: u64,
    stops: u64,
    entries: u64,
    actions: u64,
    unsettled_actions: u64,
    instructions: u64,
    skills: u64,
    held_values: u64,
    sent_values: u64,
};

fn counted(comptime from: []const u8, comptime as: []const u8) []const u8 {
    return "(SELECT count(*) FROM " ++ from ++ ") AS " ++ as;
}

const count_window = rsql.Read(.{
    .sql = "SELECT " ++ counted(turns_from, "turns") ++ "," ++ counted(interrupts_from, "interrupts") ++ "," ++
        counted("model_call o" ++ calls_where, "calls") ++ "," ++ counted("model_output_item i" ++ items_where, "items") ++ "," ++
        counted(pagesFrom("batch.source", "batch.window_start", "batch.window_end", "batch.session"), "pages") ++ "," ++ counted("command c" ++ admission_commands_joins ++ admission_commands_where, "admission_commands") ++ "," ++
        counted("admission m" ++ admissions_joins ++ admissions_where, "admissions") ++ "," ++
        counted("command c" ++ stops_joins ++ stops_where, "stops") ++ "," ++ counted("conversation_entry e" ++ entries_where, "entries") ++ "," ++
        counted(window_actions ++ items_where, "actions") ++ "," ++
        counted(window_actions ++ items_where ++ " AND (a.acceptance_position IS NULL OR a.acceptance_position>=batch.cut)", "unsettled_actions") ++ "," ++
        counted(window_instructions ++ entries_where, "instructions") ++ "," ++ counted(window_skills ++ entries_where, "skills") ++ "," ++
        counted(heldValuesFrom("batch.source", "batch.window_start", "batch.window_end", "batch.cut", ""), "held_values") ++ "," ++
        counted(sentValuesFrom("batch.source", "batch.window_start", "batch.window_end", ""), "sent_values") ++
        " FROM @rows(?1) batch",
    .Args = WindowRows,
    .Row = Counts,
    .cardinality = .one,
});

fn copy(comptime sql: []const u8) type {
    return rsql.Write(.{ .sql = sql, .Args = WindowRows, .expect = .{ .counted = .{ .otherwise = error.CorruptStore } } });
}

const copy_turns = copy(copying("turn", "st", .{
    .turn_id = newId("turn_base", "st.turn_id"),
    // The seal renews these three, once what they name is copied.
    .first_admission_id = "st.first_admission_id",
    .input_cutoff = "st.input_cutoff",
    .operation_id = "st.operation_id",
    .outcome_code = "CASE WHEN st.outcome_position<batch.cut THEN st.outcome_code ELSE 'cancelled' END",
    .outcome_content_id = beforeCut("st.outcome_position", "st.outcome_content_id"),
    .outcome_position = forkedOutcomePosition("st"),
    .outcome_at = "CASE WHEN st.outcome_position<batch.cut THEN st.outcome_at ELSE @now END",
    .outcome_report = beforeCut("st.outcome_position", "st.outcome_report"),
}, "CROSS JOIN " ++ turns_from));

/// The call a running cut stands at, copied as a stop then would leave it.
const stopped = "(batch.running=1 AND o.admission_position=batch.cut)";

fn unsettled(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ stopped ++ " THEN NULL ELSE o." ++ column ++ " END";
}

const copy_interrupts = copy(copying("command", "c", commandValues(
    "interrupt_base",
    "ft.turn_id",
    "NULL",
    "(SELECT batch.operation_base+count(*) FROM model_call o WHERE " ++ window_calls ++ " AND o.operation_id<c.operation_id)",
    "NULL",
), "CROSS JOIN command c" ++ forkedTurn("ft", "c.turn_id") ++ held_command ++
    " WHERE c.command_key IN (SELECT o.interrupted_by_command_key FROM model_call o WHERE " ++ window_calls ++ ") AND held.command_seq IS NULL"));

const copy_calls = copy(copying("model_call", "o", .{
    .operation_id = newId("operation_base", "o.operation_id"),
    .turn_id = "ft.turn_id",
    // The seal renews it from the entries before the call.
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
}, "CROSS JOIN model_call o" ++ calls_joins ++ calls_where));

const copy_items = copy(copying("model_output_item", "i", .{
    .operation_id = "fc.operation_id",
}, "CROSS JOIN model_output_item i" ++ items_joins ++ items_where));

const copy_pages = rsql.Write(.{
    .sql = "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) SELECT fc.operation_id,p.item_ordinal,p.first_ordinal,p.item_parts FROM " ++
        pagesFrom("?1", "?2", "?3", "?4"),
    .Args = struct { source: []const u8, start: u64, end: u64, fork: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const copy_admission_commands = copy(copying("command", "c", commandValues("command_base", "ft.turn_id", "NULL", "fc.operation_id", "fx.action_id"), "CROSS JOIN command c" ++
    admission_commands_joins ++ admission_commands_where));

const copy_admissions = copy(copying("admission", "m", .{
    .admission_id = newId("admission_base", "m.admission_id"),
    .command_key = forkedKey("k"),
    .turn_id = "ft.turn_id",
    .retry_turn_id = "rt.turn_id",
    .source_action_id = "fx.action_id",
}, "CROSS JOIN admission m" ++ admissions_joins ++ admissions_where));

const copy_stops = copy(copying("command", "c", commandValues("stop_base", "ft.turn_id", "sel.turn_id", "fc.operation_id", "fx.action_id"), "CROSS JOIN command c" ++
    stops_joins ++ stops_where));

const copy_entries = copy(copying("conversation_entry", "e", .{
    .turn_id = "ft.turn_id",
    .source_admission_id = "fa.admission_id",
    .source_skill_admission_id = "sa.admission_id",
    .source_operation_id = "fc.operation_id",
}, "CROSS JOIN conversation_entry e" ++ entries_joins ++ entries_where));

const copy_actions = copy(copying("action_operation", "a", .{
    .action_id = newId("action_base", "a.action_id"),
    .parent_operation_id = "fc.operation_id",
    .resolution_code = whenSettled("resolution_code", "'indeterminate'"),
    .resolution_content_id = whenSettled("resolution_content_id", "batch.lost_content_id"),
    .acceptance_position = whenSettled("acceptance_position", "a.background_position"),
    .resolved_at = whenSettled("resolved_at", "@now"),
    // Written again under the new Action id below.
    .background_content_id = whenSettled("background_content_id", "NULL"),
    .background_position = whenSettled("background_position", "NULL"),
    .background_at = whenSettled("background_at", "NULL"),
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

/// A handle is unguessable and 32 hex digits: the page's random half, then the Action's id.
fn handleSql(comptime prefix: []const u8) []const u8 {
    return "@concat(" ++ prefix ++ ",1000000000000000+f.action_id)";
}
const handle_random_bytes = 8;

const copy_held_values = rsql.Write(.{
    .sql = value_columns ++ "SELECT f.action_id,v.ordinal," ++ handleSql("?6") ++ ",v.publication_key,v.content_id,NULL,v.published_at FROM " ++
        heldValuesFrom("?1", "?2", "?3", "?5", valueAction("?4")),
    .Args = struct { source: []const u8, start: u64, end: u64, fork: []const u8, cut: u64, handle: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const copy_sent_values = rsql.Write(.{
    .sql = value_columns ++ "SELECT f.action_id,v.ordinal," ++ handleSql("?6") ++ ",v.publication_key,v.content_id,fa.admission_id,v.published_at FROM " ++
        sentValuesFrom("?1", "?2", "?3", sentValueJoins("?4", "?5")),
    .Args = struct { source: []const u8, start: u64, end: u64, fork: []const u8, prefix: []const u8, handle: []const u8 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const lost_result = "{\"error\":\"This command was still running when this chat was forked. It kept running in the original chat, and its result is not available here.\"}";

/// The window's Actions whose background receipt still names the source's Action.
const background_actions = rsql.Read(.{
    .sql = "SELECT action_id FROM action_operation WHERE session_ref=?1 AND action_id>?2 AND action_id<?3 AND background_content_id IS NOT NULL ORDER BY action_id",
    .Args = struct { session: []const u8, after: u64, end: u64 },
    .Row = struct { action_id: rsql.Positive },
    .cardinality = .each,
});

const write_receipt = rsql.Write(.{
    .sql = "UPDATE action_operation SET background_content_id=?3 WHERE session_ref=@session(?1) AND action_id=?2",
    .Args = struct { session: rsql.SessionHead, action_id: u64, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const Receipts = struct {
    const capacity = 8;

    ids: [capacity]u64 = undefined,
    texts: [capacity]action_receipt.Bytes = undefined,
    count: u8 = 0,

    pub fn visit(receipts: *Receipts, row: *const background_actions.Row) bool {
        receipts.ids[receipts.count] = row.action_id.get();
        receipts.count += 1;
        return true;
    }
};

const advance = rsql.Write(.{
    .sql = "UPDATE session SET import_next_ordinal=?3 WHERE session_ref=@session(?1) AND import_next_ordinal=?2 AND import_sealed_at IS NULL",
    .Args = struct { session: rsql.SessionHead, from: u64, to: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Copies the rows at positions [from, to) and moves `from` to `to` in one transaction.
pub const Page = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .counts = .{.always}, .receipts = .{.paged} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Page) transition.Owner {
        return transition.ownerOf(t.input.fork);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct {
        origin: Origin,
        rows: [WindowRows.bufferBytes(1)]u8,
        handle: [2 * handle_random_bytes]u8,
        lost: content_domain.Import,
        receipts: Receipts,
    };
    pub const Input = struct { fork: []const u8, window: u32, scratch: *Scratch, io: std.Io };
    pub const Result = Paged;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    counts: Counts = undefined,
    row: Window = undefined,
    receipt_after: u64 = 0,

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
                if (from >= origin.cut) return .{ .done = .complete };
                const to = @min(from + t.input.window, origin.cut);
                t.row = .{
                    .session = found.session.ref,
                    .source = origin.source,
                    .window_start = from,
                    .window_end = to,
                    .calls_end = to + @intFromBool(origin.running and to == origin.cut),
                    .cut = origin.cut,
                    .running = origin.running,
                    .closing = origin.cut + @intFromBool(origin.running),
                    .prefix = prefix: {
                        var buffer: [prefix_bytes]u8 = undefined;
                        break :prefix try .from(std.fmt.bufPrint(&buffer, "rui.core/fork/{s}/", .{found.session.ref}) catch unreachable);
                    },
                    .turn_base = 0,
                    .operation_base = 0,
                    .admission_base = 0,
                    .interrupt_base = 0,
                    .command_base = 0,
                    .stop_base = 0,
                    .action_base = 0,
                    .lost_content_id = 0,
                };
                r.read(count_window, t.bind(), &t.counts);
                return .{ .round = .counts };
            },
            .counts => {
                try t.write(r);
                return t.readReceipts(r);
            },
            .receipts => {
                const receipts = &t.input.scratch.receipts;
                for (receipts.ids[0..receipts.count], receipts.texts[0..receipts.count]) |id, *bytes| {
                    const text = action_receipt.format(id, bytes);
                    const value: content_domain.Import = .ofBytes(text, false);
                    const content_id = try content_domain.insertRow(r, &value);
                    r.writeContent(content_id, text);
                    r.write(write_receipt, .{ .session = t.found.?.session, .action_id = id, .content_id = content_id });
                    t.receipt_after = id;
                }
                if (receipts.count == Receipts.capacity) return t.readReceipts(r);
                return .commit;
            },
        }
    }

    /// The bytes a queued statement reads in place; rewritten only between rounds.
    fn bind(t: *Page) WindowRows {
        var rows: WindowRows.Slice = .init(&t.input.scratch.rows);
        rows.add(t.row);
        return rows.args();
    }

    fn readReceipts(t: *Page, r: *transition.Round(Page)) transition.Next(Page) {
        const receipts = &t.input.scratch.receipts;
        receipts.count = 0;
        r.readEach(background_actions, .{
            .session = &t.found.?.session.ref,
            .after = @max(t.receipt_after, t.row.action_base -| 1),
            .end = t.row.action_base + t.counts.actions,
        }, Receipts.capacity, receipts);
        return .{ .round = .receipts };
    }

    fn write(t: *Page, r: *transition.Round(Page)) !void {
        const n = t.counts;
        t.row.turn_base = try r.identities(.turn_id, n.turns);
        t.row.operation_base = try r.identities(.operation_id, n.calls);
        t.row.admission_base = try r.identities(.admission_id, n.admissions);
        t.row.interrupt_base = try r.identities(.command_seq, n.interrupts + n.admission_commands + n.stops);
        t.row.command_base = t.row.interrupt_base + n.interrupts;
        t.row.stop_base = t.row.command_base + n.admission_commands;
        t.row.action_base = try r.identities(.action_id, n.actions);
        const scratch = t.input.scratch;
        if (n.unsettled_actions != 0) t.row.lost_content_id = try content_domain.singleChunk(r, &scratch.lost, lost_result);
        var random: [handle_random_bytes]u8 = undefined;
        try std.Io.randomSecure(t.input.io, &random);
        scratch.handle = std.fmt.bytesToHex(random, .lower);
        const rows = t.bind();
        // Each follows what it refers to.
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
        r.writeCount(copy_admission_commands, rows, n.admission_commands);
        r.writeCount(copy_admissions, rows, n.admissions);
        r.writeCount(copy_stops, rows, n.stops);
        r.writeCount(copy_instructions, rows, n.instructions);
        r.writeCount(copy_skills, rows, n.skills);
        r.writeCount(copy_entries, rows, n.entries);
        r.writeCount(copy_held_values, .{
            .source = scratch.origin.source.slice(),
            .start = t.row.window_start,
            .end = t.row.window_end,
            .fork = &t.found.?.session.ref,
            .cut = t.row.cut,
            .handle = &scratch.handle,
        }, n.held_values);
        r.writeCount(copy_sent_values, .{
            .source = scratch.origin.source.slice(),
            .start = t.row.window_start,
            .end = t.row.window_end,
            .fork = &t.found.?.session.ref,
            .prefix = t.row.prefix.slice(),
            .handle = &scratch.handle,
        }, n.sent_values);
        r.write(advance, .{ .session = t.found.?.session, .from = t.row.window_start, .to = t.row.window_end });
    }

    pub fn committed(t: *const Page) Paged {
        return if (t.row.window_end < t.row.cut) .more else .complete;
    }
};

// The seal renews what a page could only name by the source's id.

const Sealing = struct {
    session: change_ring.Id,
    prefix: Bounded(prefix_bytes),
};
const SealingRows = rsql.RowListOf(Sealing, 1);

const renew_turns = rsql.Write(.{
    .sql = "UPDATE turn SET " ++
        "operation_id=coalesce((SELECT f.operation_id FROM model_call s JOIN model_call f ON f.session_ref=batch.session AND f.admission_position=s.admission_position WHERE s.operation_id=turn.operation_id)," ++
        "(SELECT m.operation_id FROM model_call m WHERE m.session_ref=batch.session AND m.turn_id=turn.turn_id ORDER BY m.admission_position DESC LIMIT 1))," ++
        "input_cutoff=coalesce((SELECT max(a.admission_id) FROM admission a WHERE a.session_ref=batch.session AND a.turn_id=turn.turn_id),(" ++ renewed_first ++ "))," ++
        "first_admission_id=(" ++ renewed_first ++ ") " ++
        "FROM @rows(?1) batch WHERE turn.session_ref=batch.session",
    .Args = SealingRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const renewed_first = "SELECT f.admission_id FROM admission s JOIN command k ON k.command_key=s.command_key " ++
    "JOIN admission f ON f.command_key=" ++ forkedKey("k") ++ " WHERE s.admission_id=turn.first_admission_id";

const renew_call_inputs = rsql.Write(.{
    .sql = "UPDATE model_call SET input_cutoff=max(coalesce((SELECT e.source_admission_id FROM conversation_entry e " ++
        "WHERE e.session_ref=batch.session AND e.entry_kind=1 AND e.session_position<model_call.admission_position ORDER BY e.session_position DESC LIMIT 1),0)," ++
        "(SELECT t.first_admission_id FROM turn t WHERE t.turn_id=model_call.turn_id)) " ++
        "FROM @rows(?1) batch WHERE model_call.session_ref=batch.session",
    .Args = SealingRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const Refused = struct { revision: u64, call_position: u64, position: u64, at: u64 };

/// Revisions whose compaction refusal the cut keeps.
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

const Counted = struct { turns: u64, calls: u64 };

const sealing_counts = rsql.Read(.{
    .sql = "SELECT (SELECT count(*) FROM turn t WHERE t.session_ref=?1) AS turns,(SELECT count(*) FROM model_call m WHERE m.session_ref=?1) AS calls",
    .Args = struct { session: []const u8 },
    .Row = Counted,
    .cardinality = .one,
});

const entry_totals = "FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=?1 AND e.entry_kind IN (1,2,4,5)";
const rejection_totals = "FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id AND i.session_ref=o.session_ref AND i.item_kind=3 " ++
    "JOIN content c ON c.content_id=i.rejection_content_id WHERE o.session_ref=?1 AND o.resolution_code IN ('answer','compacted','tool_proposals') AND i.acceptance_position IS NOT NULL";
const background_totals = "FROM action_operation a JOIN content c ON c.content_id=a.background_content_id WHERE a.session_ref=?1 AND a.background_position IS NOT NULL";
const result_totals = "FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.session_ref=?1 AND a.background_position IS NULL AND a.acceptance_position IS NOT NULL";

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

    fn firstParts(history: *const History) ?u64 {
        var first: ?u64 = null;
        for ([_]?u64{ history.first_entry_parts, history.first_background_parts, history.first_result_parts }) |found| {
            const position = found orelse continue;
            first = @min(position, first orelse position);
        }
        return first;
    }
};

/// The totals a Session's writes add up, over the whole fork once.
const history_read = rsql.Read(.{
    .sql = "SELECT (SELECT coalesce(sum(c.byte_length),0) " ++ entry_totals ++ ") AS entry_bytes," ++
        "(SELECT count(*) " ++ entry_totals ++ " AND c.form<>0) AS entry_parts," ++
        "(" ++ history_floor.item_bytes_sql ++ " WHERE i.session_ref=?1) AS item_bytes," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ rejection_totals ++ ") AS rejection_bytes," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ background_totals ++ ") AS background_bytes," ++
        "(SELECT count(*) " ++ background_totals ++ " AND c.form<>0) AS background_parts," ++
        "(SELECT coalesce(sum(c.byte_length),0) " ++ result_totals ++ ") AS result_bytes," ++
        "(SELECT count(*) " ++ result_totals ++ " AND c.form<>0) AS result_parts," ++
        "(SELECT min(e.session_position) " ++ entry_totals ++ " AND e.entry_kind=1 AND c.form<>0) AS first_entry_parts," ++
        "(SELECT min(a.background_position) " ++ background_totals ++ " AND c.form<>0) AS first_background_parts," ++
        "(SELECT min(a.acceptance_position) " ++ result_totals ++ " AND c.form<>0) AS first_result_parts",
    .Args = struct { session: []const u8 },
    .Row = History,
    .cardinality = .one,
});

/// A call whose response the provider kept, as the Session's stored context names it.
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

fn settledSql(comptime where: []const u8) []const u8 {
    return "SELECT m.operation_id,m.admission_position,m.resolution_code='compacted' AS compacted,m.usage_uncached_tokens AS uncached,m.usage_cache_read_tokens AS cache_read," ++
        "m.usage_cache_write_tokens AS cache_write,m.usage_output_tokens AS output,m.history_floor AS floor,r.provider,r.codec,coalesce(r.model,'') AS model," ++
        "r.compaction_instructions_content_id IS NOT NULL AS compaction_instructions,m.import_ordinal IS NOT NULL AS imported," ++
        "(SELECT max(i.session_position) FROM model_output_item i WHERE i.operation_id=m.operation_id AND i.session_ref=m.session_ref) AS last_item " ++
        "FROM model_call m JOIN session_revision r ON r.session_ref=m.session_ref AND r.revision=m.settings_revision WHERE m.session_ref=?1 AND " ++ where ++
        " ORDER BY m.admission_position DESC LIMIT 2";
}

const newest_settled = rsql.Read(.{
    .sql = settledSql("m.resolution_code IN ('answer','compacted','tool_proposals')"),
    .Args = struct { session: []const u8 },
    .Row = Settled,
    .cardinality = .each,
});

const newest_compacted = rsql.Read(.{
    .sql = settledSql("m.purpose=1 AND m.resolution_code='compacted'"),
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

/// Renews late references, derives the head and lets the fork take input.
pub const Seal = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .counts = .{.always}, .history = .{.always}, .refusals = .{.paged}, .derived = .{.always} });
    pub const round_budget = 5;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Seal) transition.Owner {
        return transition.ownerOf(t.input.fork);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct {
        origin: Origin,
        rows: [SealingRows.bufferBytes(1)]u8,
        history: History,
        settled: Newest,
        compacted: Newest,
        refusals: Refusals,
        context: model_admission.StoredContext.Text,
        derived: session_facts_domain.Derived(1),
    };
    pub const Input = struct { fork: []const u8, scratch: *Scratch };
    pub const Result = Sealed;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    counts: Counted = undefined,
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
                if (found.next_position_to_copy < scratch.origin.cut) return .{ .done = .pages_remain };
                r.read(sealing_counts, .{ .session = t.input.fork }, &t.counts);
                return .{ .round = .counts };
            },
            .counts => {
                const found = t.found.?;
                var rows: SealingRows.Slice = .init(&scratch.rows);
                var prefix: [prefix_bytes]u8 = undefined;
                rows.add(.{
                    .session = found.session.ref,
                    .prefix = try .from(std.fmt.bufPrint(&prefix, "rui.core/fork/{s}/", .{found.session.ref}) catch unreachable),
                });
                // A call's input reads its turn's renewed first admission.
                r.writeCount(renew_turns, rows.args(), t.counts.turns);
                r.writeCount(renew_call_inputs, rows.args(), t.counts.calls);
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
                scratch.derived = .{};
                scratch.derived.queue(r, &.{found.session.ref});
                return .{ .round = .derived };
            },
            .derived => {
                const head = t.found.?.session;
                if (scratch.derived.head(0)) |state| {
                    (try r.positions(head)).derived(state);
                    r.obligationsChanged(head);
                }
                return .commit;
            },
        }
    }

    fn readRefusals(t: *Seal, r: *transition.Round(Seal)) transition.Next(Seal) {
        const scratch = t.input.scratch;
        scratch.refusals = .{};
        r.readEach(source_refusals, .{ .session = scratch.origin.source.slice(), .cut = scratch.origin.cut, .after = t.refused_after }, Refusals.capacity, &scratch.refusals);
        return .{ .round = .refusals };
    }

    /// The newest compacted response is the base; the newest response carries what it saw.
    fn writeHistory(t: *Seal, r: *transition.Round(Seal)) !void {
        const scratch = t.input.scratch;
        const history = &scratch.history;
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

const store_testing = @import("../testing.zig");
const store_check = @import("../store_check.zig");
const sqlite = @import("../sqlite.zig");
const protocol = @import("../../protocol.zig");
const Store = @import("../Store.zig").Store;

/// SQLite only: the check's statements are not in the portable dialect.
fn expectChecks(storage: *Store) !void {
    if (storage.kind() != .sqlite) return;
    var breaking: usize = 0;
    for (comptime store_check.checks(.sqlite)) |check| {
        const statement = try sqlite.prepare(storage.sqliteDatabase(), check.sql);
        defer _ = sqlite.c.sqlite3_finalize(statement);
        try std.testing.expectEqual(sqlite.c.SQLITE_ROW, sqlite.c.sqlite3_step(statement));
        const rows = try sqlite.readCount(statement, 0);
        if (rows == 0) continue;
        std.debug.print("{s}\t{d}\n", .{ check.name, rows });
        breaking += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), breaking);
}

test "a fork at the first message opens empty, takes no input until sealed, and passes the store check" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try store_testing.completeConfiguration("fork-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const created = (try storage.configure(&configuration, .{})).accepted.session;
            const source = created.slice();
            try store_testing.submitTestMessage(&storage, &tmp, "fork-first", "fork-first", source, "first");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            const first_at = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{source});

            const fork = (try storage.openFork(std.testing.io, source, first_at, .{})).opened;
            const import_id = try store_testing.queryU64(&storage, "SELECT import_id FROM session WHERE session_ref=?1", .{@as([]const u8, &fork)});
            try std.testing.expect((try storage.sealHistoryImport(import_id, 1, .{})) == .import_not_found);
            try std.testing.expectEqual(Sealed.pages_remain, try storage.sealFork(&fork, .{}));
            try std.testing.expectEqual(Paged.complete, try storage.forkPage(std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Paged.complete, try storage.forkPage(std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.sealed, try storage.sealFork(&fork, .{}));
            try std.testing.expectEqual(Paged.not_open, try storage.forkPage(std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.not_open, try storage.sealFork(&fork, .{}));
            try std.testing.expectEqual(Sealed.not_open, try storage.sealFork(source, .{}));
            try expectChecks(&storage);
            try std.testing.expectEqual(Refusal.message_not_found, (try storage.openFork(std.testing.io, source, 0, .{})).refused);
            try std.testing.expectEqual(Refusal.session_not_found, (try storage.openFork(std.testing.io, "zzzzzz", null, .{})).refused);
        }
    };
    try store_testing.forEachEngine(Case.run);
}

const fixtures = @import("../tests.zig");
const AttemptBinding = @import("../Store.zig").AttemptBinding;

/// Copies every page `window` positions at a time and seals.
fn forkWhole(storage: *Store, source: []const u8, message: ?u64, window: u32) !change_ring.Id {
    const fork = (try storage.openFork(std.testing.io, source, message, .{})).opened;
    while (try storage.forkPage(std.testing.io, &fork, window, .{}) == .more) {}
    try std.testing.expectEqual(Sealed.sealed, try storage.sealFork(&fork, .{}));
    expectChecks(storage) catch |err| {
        std.debug.print("fork of {s} at {?d}, window {d}\n", .{ source, message, window });
        return err;
    };
    return fork;
}

const Next = struct { binding: AttemptBinding, request: []const u8 };

/// Sends `texts` and renders what the Session's next call is given. The call stays open.
fn nextRequest(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, texts: []const []const u8, buffer: []u8) !Next {
    for (texts, 0..) |text, index| {
        var key_buffer: [64]u8 = undefined;
        const own = try std.fmt.bufPrint(&key_buffer, "{s}-{d}", .{ key, index });
        try store_testing.submitTestMessage(storage, tmp, own, own, session, text);
    }
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqualStrings(session, &binding.session);
    return .{ .binding = binding, .request = try fixtures.renderTestingRequest(storage, binding, buffer) };
}

test "a fork of text turns is given what the source's next call was given at that point" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try store_testing.completeConfiguration("text-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const created = (try storage.configure(&configuration, .{})).accepted.session;
            const source = created.slice();

            var saved: [3][2048]u8 = undefined;
            var requests: [3][]const u8 = undefined;
            const openings = [3][]const []const u8{ &.{"first"}, &.{ "second", "third" }, &.{"fourth"} };
            var running: AttemptBinding = undefined;
            for (openings, 0..) |texts, at| {
                var key: [16]u8 = undefined;
                const next = try nextRequest(&storage, &tmp, source, try std.fmt.bufPrint(&key, "source-{d}", .{at}), texts, &saved[at]);
                requests[at] = next.request;
                running = next.binding;
                if (at + 1 != openings.len) try fixtures.settleMessagesForTesting(&storage, &tmp, running, 1, false, null);
            }

            // A running Session forks with its open call stopped, as a stop would leave the source.
            const stopped_fork = try forkWhole(&storage, source, null, 3);
            var from_fork: [2048]u8 = undefined;
            var from_source: [2048]u8 = undefined;
            const forked = try nextRequest(&storage, &tmp, &stopped_fork, "stopped-fork", &.{"after"}, &from_fork);
            var stop = try fixtures.completeSessionStop("source-stop", source);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const after_stop = try nextRequest(&storage, &tmp, source, "after-stop", &.{"after"}, &from_source);
            try std.testing.expectEqualStrings(after_stop.request, forked.request);
            try fixtures.settleMessagesForTesting(&storage, &tmp, after_stop.binding, 1, false, null);
            try fixtures.settleMessagesForTesting(&storage, &tmp, forked.binding, 1, false, null);

            for ([_]u32{ 1, 3, window_positions }) |window| {
                var nth: u64 = 0;
                for (openings, requests, 0..) |texts, expected, at| {
                    errdefer std.debug.print("opening {d}, window {d}\n", .{ at, window });
                    for (texts) |text| {
                        const message = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 ORDER BY session_position LIMIT 1 OFFSET ?2", .{ source, nth });
                        nth += 1;
                        const fork = try forkWhole(&storage, source, message, window);
                        var key: [32]u8 = undefined;
                        const next = try nextRequest(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "{s}-{d}", .{ text, window }), texts, &from_fork);
                        try std.testing.expectEqualStrings(expected, next.request);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, next.binding, 1, false, null);

                        // A fork of the fork holds the same history.
                        const again = try forkWhole(&storage, &fork, null, window);
                        const follow = try nextRequest(&storage, &tmp, &again, try std.fmt.bufPrint(&key, "again-{s}-{d}", .{ text, window }), &.{"later"}, &from_fork);
                        const original = try nextRequest(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "fork-{s}-{d}", .{ text, window }), &.{"later"}, &from_source);
                        try std.testing.expectEqualStrings(original.request, follow.request);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, original.binding, 1, false, null);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, follow.binding, 1, false, null);
                    }
                }
            }
        }
    };
    try store_testing.forEachEngine(Case.run);
}

const ActionInput = @import("action.zig").ActionExecutionInput;

fn settleText(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding) !void {
    return fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
}

fn testingCall(comptime id: []const u8, comptime name: []const u8) fixtures.TestingCall {
    return .{
        .item_id = id,
        .name = name,
        .encoded_call_id = id,
        .decoded_call_id = id,
        .encoded_arguments = "{\\\"description\\\":\\\"" ++ id ++ "\\\",\\\"cmd\\\":\\\"true\\\"}",
        .decoded_arguments = "{\"description\":\"" ++ id ++ "\",\"cmd\":\"true\"}",
    };
}

/// `request` with every Action id masked, as two Sessions' ids differ.
fn masked(arena: std.mem.Allocator, request: []const u8) ![]const u8 {
    const mark = "\"action\":\"";
    var out: std.ArrayList(u8) = .empty;
    var rest = request;
    while (std.mem.indexOf(u8, rest, mark)) |at| {
        try out.appendSlice(arena, rest[0 .. at + mark.len]);
        rest = std.mem.trimStart(u8, rest[at + mark.len ..], "0123456789");
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

const rich_openings = [_][]const []const u8{ &.{"first"}, &.{ "second", "third" }, &.{"fourth"}, &.{"fifth"} };
const first_bound: @import("skills.zig").Bound = .{
    .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
    .agents_md = &.{.{ .directory = "/repo", .text = "root instructions" }},
};

/// Sends one of the source's openings again, with what each message carried.
fn sendOpening(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, opening: usize) !void {
    for (rich_openings[opening]) |text| {
        var key_buffer: [64]u8 = undefined;
        const own = try std.fmt.bufPrint(&key_buffer, "{s}-{s}", .{ key, text });
        if (opening == 0) {
            try store_testing.submitTestMessageBound(storage, tmp, own, own, session, text, first_bound);
        } else if (std.mem.eql(u8, text, "third")) {
            try store_testing.submitTestMessageParts(storage, tmp, own, session, &.{
                .{ .bytes = text, .kind = .text },
                .{ .bytes = @embedFile("../../testing/fixtures/input-baseline.jpg"), .kind = .{ .image = .{ .assertion = .jpeg } } },
            });
        } else try store_testing.submitTestMessage(storage, tmp, own, own, session, text);
    }
}

fn admit(storage: *Store, session: []const u8) !AttemptBinding {
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqualStrings(session, &binding.session);
    return binding;
}

fn renderCopy(arena: std.mem.Allocator, storage: *Store, binding: AttemptBinding) ![]const u8 {
    const buffer = try arena.alloc(u8, 256 * 1024);
    return fixtures.renderTestingRequest(storage, binding, buffer);
}

fn personMessage(storage: *Store, session: []const u8, nth: u64) !u64 {
    return store_testing.queryU64(storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 AND source_kind NOT IN (3,4) ORDER BY session_position LIMIT 1 OFFSET ?2", .{ session, nth });
}

fn deleteSession(storage: *Store, session: []const u8) !void {
    inline for (.{
        "DELETE FROM action_value WHERE action_id IN (SELECT action_id FROM action_operation WHERE session_ref=?1)",
        "DELETE FROM model_output_page WHERE operation_id IN (SELECT operation_id FROM model_call WHERE session_ref=?1)",
        "DELETE FROM conversation_entry WHERE session_ref=?1",
        "DELETE FROM context_capture WHERE session_ref=?1",
        "DELETE FROM action_operation WHERE session_ref=?1",
        "DELETE FROM model_output_item WHERE session_ref=?1",
        "DELETE FROM model_call WHERE session_ref=?1",
        "DELETE FROM turn WHERE session_ref=?1",
        "DELETE FROM admission WHERE session_ref=?1",
        "DELETE FROM session_revision WHERE session_ref=?1",
        "DELETE FROM command WHERE target=?1",
        "DELETE FROM session_state WHERE session_ref=?1",
        "DELETE FROM session WHERE session_ref=?1",
    }) |sql| try store_testing.handDelete(storage, sql, .{session});
}

test "a fork of a long chat is given what the source was given, and stands without the source" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            for ([_]u32{ 3, window_positions }) |window| try forks(engine, window);
        }

        fn forks(engine: *store_testing.Case, window: u32) !void {
            errdefer std.debug.print("window {d}\n", .{window});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const created = try fixtures.configureTestSessionWithMode(&storage, "rich-config", "bypass");
            const source = created.slice();
            var sent: [rich_openings.len][]const u8 = undefined;

            try sendOpening(&storage, &tmp, source, "source", 0);
            const first = try admit(&storage, source);
            sent[0] = try renderCopy(arena, &storage, first);
            try store_testing.settleItemsForTesting(&storage, &tmp, first, &.{
                "{\"type\":\"reasoning\",\"id\":\"r1\",\"summary\":[],\"encrypted_content\":\"private\"}",
                "{\"type\":\"message\",\"id\":\"a1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"one\"}]}",
            }, "one");

            try sendOpening(&storage, &tmp, source, "source", 1);
            const second = try admit(&storage, source);
            sent[1] = try renderCopy(arena, &storage, second);
            try fixtures.settleCallsForTesting(&storage, &tmp, second, "rich-calls", &.{
                testingCall("foreground", "bash"),
                testingCall("running", "bash"),
                testingCall("finishing", "bash"),
                testingCall("rejected", "no_such_tool"),
            });
            var after: [64 * 1024]u8 = undefined;
            {
                // Waiting for its Actions, the source forks with that call stopped.
                const fork = try forkWhole(&storage, source, null, window);
                try store_testing.submitTestMessage(&storage, &tmp, "waiting-fork", "waiting-fork", &fork, "after");
                const binding = try admit(&storage, &fork);
                try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s};after", .{sent[1]}), try fixtures.renderTestingRequest(&storage, binding, &after));
                try settleText(&storage, &tmp, binding);
            }

            var inputs: [3]ActionInput = undefined;
            var actions: [3]@import("action.zig").ActionAttemptBinding = undefined;
            for (&actions, &inputs) |*action, *input|
                action.* = (try storage.admitNextBash(.fromFree(3, true), 30_000, .{}, input)).?.permit.binding;
            for ([_]usize{ 1, 2 }) |at| {
                var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = actions[at].action_id };
                try command.session.set(source);
                try command.key.set(if (at == 1) "background-running" else "background-finishing");
                try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
            }
            _ = try storage.settleActionAttempt(actions[0], .succeeded, "foreground done", .{});
            try std.testing.expect((try storage.publishActionValueFrom(actions[2].session, inputs[2].sender_handle.slice(), "kept", "published by finishing", .{})) == .accepted);
            const continuation = try admit(&storage, source);
            try settleText(&storage, &tmp, continuation);
            _ = try storage.settleActionAttempt(actions[2], .succeeded, "finishing done", .{});
            try settleText(&storage, &tmp, try admit(&storage, source));

            try sendOpening(&storage, &tmp, source, "source", 2);
            const fourth = try admit(&storage, source);
            sent[2] = try renderCopy(arena, &storage, fourth);
            try storage.settleModelAttemptFailure(fourth, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            try store_testing.settleCompactionForTesting(&storage, &tmp, try admit(&storage, source), &.{.compaction});
            try settleText(&storage, &tmp, try admit(&storage, source));

            try sendOpening(&storage, &tmp, source, "source", 3);
            const fifth = try admit(&storage, source);
            sent[3] = try renderCopy(arena, &storage, fifth);

            var receipt_bytes: action_receipt.Bytes = undefined;
            const receipt = action_receipt.format(actions[1].action_id, &receipt_bytes);
            var last: AttemptBinding = undefined;
            var last_fork: change_ring.Id = undefined;
            var message: u64 = 0;
            for (rich_openings, 0..) |texts, opening| {
                for (texts) |_| {
                    errdefer std.debug.print("message {d}\n", .{message});
                    const fork = try forkWhole(&storage, source, try personMessage(&storage, source, message), window);
                    var key: [32]u8 = undefined;
                    try sendOpening(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "fork{d}-{d}", .{ message, window }), opening);
                    last = try admit(&storage, &fork);
                    last_fork = fork;
                    // The Action still running at the cut has its lost result where its receipt stood.
                    const expected = try std.mem.replaceOwned(u8, arena, sent[opening], receipt, lost_result);
                    try std.testing.expectEqualStrings(try masked(arena, expected), try masked(arena, try renderCopy(arena, &storage, last)));
                    message += 1;
                    if (message < 5) try settleText(&storage, &tmp, last);
                }
            }
            try expectChecks(&storage);
            try settleText(&storage, &tmp, last);

            // A fork cannot hold a value of the Action it shows as settled with its result lost.
            try std.testing.expect((try storage.publishActionValueFrom(actions[1].session, inputs[1].sender_handle.slice(), "late", "published while running", .{})) == .accepted);
            try settleText(&storage, &tmp, fifth);
            try settleText(&storage, &tmp, try admit(&storage, source));
            try std.testing.expectEqual(Refusal.running_action_value, (try storage.openFork(std.testing.io, source, null, .{})).refused);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value v JOIN action_operation a ON a.action_id=v.action_id WHERE a.session_ref=?1", .{source}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value v JOIN action_operation a ON a.action_id=v.action_id WHERE a.session_ref=?1", .{@as([]const u8, &last_fork)}));

            const again = try forkWhole(&storage, &last_fork, null, window);
            try store_testing.submitTestMessage(&storage, &tmp, "again", "again", &again, "later");
            const again_call = try admit(&storage, &again);
            const stands = try renderCopy(arena, &storage, again_call);
            try std.testing.expect(std.mem.endsWith(u8, stands, ";later"));
            try deleteSession(&storage, source);
            try deleteSession(&storage, &last_fork);
            try std.testing.expectEqualStrings(stands, try renderCopy(arena, &storage, again_call));
        }
    };
    try store_testing.forEachEngine(Case.run);
}
