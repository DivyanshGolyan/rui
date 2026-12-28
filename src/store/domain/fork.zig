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
const fork_cut = @import("fork_cut.zig");

pub const window_positions = 256;

pub const Refusal = enum {
    session_not_found,
    session_importing,
    message_not_found,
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

const forked_key = "@concat(batch.prefix,c.command_seq)";

const command_values = .{
    .command_key = forked_key,
    .command_seq = "batch.command_base+row_number() OVER (ORDER BY c.command_seq)-1",
    .turn_id = "c.turn_id",
    .operation_id = "c.operation_id",
    .action_id = "c.action_id",
    .resolution_position = beforeCut("c.resolution_position", "c.resolution_position"),
    .session_ref = "CASE WHEN c.session_ref IS NULL THEN NULL ELSE batch.session END",
    .target = "batch.session",
    .selected_turn_id = "c.selected_turn_id",
    .admission_cutoff = "c.admission_cutoff",
    .action_cutoff = "c.action_cutoff",
};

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
    .sql = copying("command", "c", command_values, "CROSS JOIN session_revision v CROSS JOIN command c " ++
        "WHERE v.session_ref=batch.source AND c.command_key=v.command_key"),
    .Args = OpeningRows,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const open_revisions = rsql.Write(.{
    .sql = copying("session_revision", "v", .{
        .command_key = forked_key,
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
        "VALUES(?2,?3,@bytes(@session(?1)),?4,1,'',0,0,?5,@session(?1),0,0,?6,@now,0)",
    .Args = struct { session: rsql.SessionHead, key: []const u8, kind: u8, digest: [32]u8, command_seq: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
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
                return t.draw(r);
            },
            .draw => {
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

const advance = rsql.Write(.{
    .sql = "UPDATE session SET import_next_ordinal=?3 WHERE session_ref=@session(?1) AND import_next_ordinal=?2 AND import_sealed_at IS NULL",
    .Args = struct { session: rsql.SessionHead, from: u64, to: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Copies the rows at positions [from, to) and moves `from` to `to` in one transaction.
pub const Page = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Page) transition.Owner {
        return transition.ownerOf(t.input.fork);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { fork: []const u8, window: u32 };
    pub const Result = Paged;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    more: bool = false,

    pub fn step(t: *Page, r: *transition.Round(Page), ran: ?rounds.At) !transition.Next(Page) {
        const at = ran orelse {
            r.read(fork_facts, .{ .session = t.input.fork }, &t.found);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.found orelse return .{ .done = .not_open };
                const origin = try Origin.parse(found.origin.slice());
                const from = found.next_position_to_copy;
                if (from >= origin.cut) return .{ .done = .complete };
                const to = @min(from + t.input.window, origin.cut);
                t.more = to < origin.cut;
                r.write(advance, .{ .session = found.session, .from = from, .to = to });
                return .commit;
            },
        }
    }

    pub fn committed(t: *const Page) Paged {
        return if (t.more) .more else .complete;
    }
};

const seal_session = rsql.Write(.{
    .sql = "UPDATE session SET import_sealed_at=@now WHERE session_ref=@session(?1) AND import_sealed_at IS NULL",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Seal = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .derived = .{.always} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Seal) transition.Owner {
        return transition.ownerOf(t.input);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = []const u8;
    pub const Result = Sealed;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    found: fork_facts.Result = null,
    derived: session_facts_domain.Derived(1) = .{},

    pub fn step(t: *Seal, r: *transition.Round(Seal), ran: ?rounds.At) !transition.Next(Seal) {
        const at = ran orelse {
            r.read(fork_facts, .{ .session = t.input }, &t.found);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.found orelse return .{ .done = .not_open };
                const origin = try Origin.parse(found.origin.slice());
                if (found.next_position_to_copy < origin.cut) return .{ .done = .pages_remain };
                r.write(seal_session, .{ .session = found.session });
                t.derived.queue(r, &.{found.session.ref});
                return .{ .round = .derived };
            },
            .derived => {
                const head = t.found.?.session;
                if (t.derived.head(0)) |state| {
                    (try r.positions(head)).derived(state);
                    r.obligationsChanged(head);
                }
                return .commit;
            },
        }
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
            try std.testing.expectEqual(Paged.complete, try storage.forkPage(&fork, window_positions, .{}));
            try std.testing.expectEqual(Paged.complete, try storage.forkPage(&fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.sealed, try storage.sealFork(&fork, .{}));
            try std.testing.expectEqual(Paged.not_open, try storage.forkPage(&fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.not_open, try storage.sealFork(&fork, .{}));
            try std.testing.expectEqual(Sealed.not_open, try storage.sealFork(source, .{}));
            try expectChecks(&storage);
            try std.testing.expectEqual(Refusal.message_not_found, (try storage.openFork(std.testing.io, source, 0, .{})).refused);
            try std.testing.expectEqual(Refusal.session_not_found, (try storage.openFork(std.testing.io, "zzzzzz", null, .{})).refused);
        }
    };
    try store_testing.forEachEngine(Case.run);
}
