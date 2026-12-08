const std = @import("std");
const catalog = @import("../../skills.zig");
const workspace_path = @import("../../workspace_path.zig");
const content_string = @import("../../content_string.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const mutation_answer = @import("../../mutation_answer.zig");
const message_admission = @import("../../message_admission.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const content = @import("content.zig");
const content_parts = @import("content_parts.zig");
const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const action_domain = @import("action.zig");
const agents_md = @import("agents_md.zig");

pub const Initial = union(enum) {
    ready: struct { encoded: []const u8, instruction: ?[]const u8 },
    unavailable,
};

/// A skills entry carries both the snapshot it announced and its instruction text, and each content row is public
/// unless a database team deleted it (#2371): a deleted catalog reads as empty and a deleted instruction as
/// unavailable, never as damage.
pub fn instructionConsistentSql(comptime e: []const u8) []const u8 {
    return "(" ++ e ++ ".entry_kind=2 AND " ++ e ++ ".turn_id IS NULL AND " ++
        e ++ ".source_revision IS NULL AND " ++ e ++ ".source_admission_id IS NULL AND " ++
        e ++ ".source_operation_id IS NULL AND " ++ e ++ ".catalog_content_id IS NOT NULL AND " ++
        content.Field.notPrivate(e ++ ".catalog_content_id") ++ " AND " ++ content.Field.notPrivate(e ++ ".content_id") ++ ")";
}

/// Whether every skills entry of `session` that `scope` keeps holds a consistent snapshot and instruction.
/// Whether the entry that announced the catalog the Session offers now holds a consistent snapshot and instruction.
/// The head is written only with that entry (#2369), so a head no entry announces is damage whatever the window.
pub fn headAnnouncedSql(comptime session: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM session catalog_head WHERE catalog_head.session_ref=" ++ session ++
        " AND catalog_head.skill_catalog_content_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM conversation_entry head_entry " ++
        "WHERE head_entry.session_ref=catalog_head.session_ref AND head_entry.catalog_content_id=catalog_head.skill_catalog_content_id " ++
        "AND " ++ instructionConsistentSql("head_entry") ++ "))";
}

/// Whether every skills entry of `session` that `scope` keeps holds a consistent snapshot and instruction, and the
/// catalog the Session offers now is still announced.
pub fn sourcesConsistentSql(comptime session: []const u8, comptime scope: []const u8) []const u8 {
    return "(NOT EXISTS(SELECT 1 FROM conversation_entry catalog_entry WHERE catalog_entry.session_ref=" ++ session ++
        " AND catalog_entry.catalog_content_id IS NOT NULL AND (" ++ scope ++ ") AND NOT " ++ instructionConsistentSql("catalog_entry") ++ ") " ++
        "AND " ++ headAnnouncedSql(session) ++ ")";
}

pub const latest = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.workspace," ++ content.Field.columns("catalog", "s.skill_catalog_content_id") ++ "," ++
        // A catalog that offers a skill was announced, so an entry of this Session names the head and holds its
        // instruction; a catalog that offers none was written without one and no entry names it (#2369).
        "CASE WHEN EXISTS(SELECT 1 FROM conversation_entry source_entry WHERE source_entry.session_ref=s.session_ref " ++
        "AND source_entry.catalog_content_id=s.skill_catalog_content_id AND " ++ instructionConsistentSql("source_entry") ++ ") THEN 1 ELSE 0 END AS source_consistent " ++
        "FROM session s " ++ content.Field.join("catalog", "s.skill_catalog_content_id") ++ "WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct {
        session: rsql.SessionHead,
        workspace: *Bounded(workspace_path.max_bytes),
        catalog_ref: ?rsql.Positive = null,
        catalog_length: ?u64 = null,
        catalog_digest: ?[32]u8 = null,
        catalog_private: ?bool = null,
        catalog_form: ?u8 = null,
        source_consistent: bool = false,
    },
    .cardinality = .optional,
});

const ordinal = rsql.Read(.{
    .sql = "SELECT coalesce(max(entry_ordinal),0) AS ordinal FROM conversation_entry WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { ordinal: u64 },
    .cardinality = .one,
});

/// The catalog the Session offers now. Its snapshot stays on the entry that announced it, so the head is the copy a
/// reload and a Session read take in one row (#2369).
const write_head = rsql.Write(.{
    .sql = "UPDATE session SET skill_catalog_content_id=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, catalog_content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const insert_instruction = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,catalog_content_id,content_id,recorded_at) " ++
        "VALUES(@session(?1),?2,?3,2,NULL,?4,?5,@now)",
    .Args = struct { session: rsql.SessionHead, ordinal: u64, position: u64, catalog_content_id: u64, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Appending = struct {
    session: rsql.SessionHead,
    encoded: []const u8,
    instruction: ?[]const u8,
    metadata: content.Import = undefined,
    text: content.Import = undefined,
    rows: content.Pair = undefined,
    last: ordinal.Row = undefined,

    pub fn initial(session: rsql.SessionHead, captured: ?*const Initial) error{SkillCatalogUnavailable}!?Appending {
        const value = captured orelse return null;
        const ready = switch (value.*) {
            .ready => |prepared| prepared,
            .unavailable => return error.SkillCatalogUnavailable,
        };
        return .{ .session = session, .encoded = ready.encoded, .instruction = ready.instruction };
    }

    pub fn queue(appending: *Appending, a: anytype) void {
        appending.metadata = .ofBytes(appending.encoded, false);
        appending.text = .ofBytes(appending.instruction orelse "", false);
        appending.rows = .{ .first = null, .second = null };
        content.lookupPair(a, &appending.metadata, &appending.text, &appending.rows);
        if (appending.instruction != null) a.read(ordinal, .{ .session = &appending.session.ref }, &appending.last);
    }

    pub fn finish(appending: *Appending, a: anytype, faults: store_core.Faults) !void {
        const session = appending.session;
        content.foundPair(&appending.rows, &appending.metadata, &appending.text);
        if (faults.content_import) return error.InjectedContentImportFailure;
        const metadata_id = try content.importBytes(a, &appending.metadata, appending.encoded);
        // A catalog that offers nothing is announced by nothing and reads as empty from no head at all, so the head
        // and its announcing entry are written together and a head always has one (#2369).
        if (appending.instruction) |bytes| {
            const position = try (try a.positions(session)).take(1);
            const text_id = try content.importBytes(a, &appending.text, bytes);
            a.write(write_head, .{ .session = session, .catalog_content_id = metadata_id });
            a.write(insert_instruction, .{ .session = session, .ordinal = appending.last.ordinal + 1, .position = position, .catalog_content_id = metadata_id, .content_id = text_id });
        }
    }
};

pub noinline fn read(a: anytype, allocator: std.mem.Allocator, session: []const u8) !catalog.Catalog {
    var reading: Reading = .{ .session = session, .allocator = allocator };
    defer reading.deinit();
    var ran: ?ReadRound = null;
    while (true) switch (try reading.step(a, ran)) {
        .round => |at| {
            if (at != .window) try a.run();
            ran = at;
        },
        .read => |value| return value,
    };
}

pub const ReadRound = enum { latest, window };

pub const Reading = struct {
    session: []const u8,
    allocator: std.mem.Allocator,
    row: latest.Row = undefined,
    found: @import("../access.zig").Found = .missing,
    bytes: []u8 = &.{},
    offset: usize = 0,

    pub const Step = union(enum) { round: ReadRound, read: catalog.Catalog };

    pub fn step(reading: *Reading, a: anytype, ran: ?ReadRound) !Step {
        const at = ran orelse {
            const workspace = try reading.allocator.create(Bounded(workspace_path.max_bytes));
            reading.row = .{ .workspace = workspace, .session = undefined };
            a.readInto(latest, .{ .session = reading.session }, &reading.row, &reading.found);
            return .{ .round = .latest };
        };
        if (at == .latest) {
            if (!reading.found.get()) return error.SessionNotFound;
            const row = &reading.row;
            const field = try content.Field.maybe(row, "catalog") orelse return .{ .read = .{ .entries = &.{} } };
            if (!row.source_consistent) return error.CorruptStore;
            // A catalog a database team deleted (#2371) reads as empty, so a reload offers every skill again.
            const text = switch (try content_parts.publicAvailable(field, null)) {
                .value => |value| value.identity(),
                .unavailable => return .{ .read = .{ .entries = &.{} } },
            };
            if (text.length > catalog.max_catalog_bytes) return error.CorruptStore;
            reading.bytes = try std.heap.c_allocator.alloc(u8, @intCast(text.length));
        }
        return reading.nextWindow(a);
    }

    fn nextWindow(reading: *Reading, a: anytype) !Step {
        const bytes = reading.bytes;
        const row = &reading.row;
        if (reading.offset < bytes.len) {
            const end = @min(reading.offset + content.verified_window_bytes, bytes.len);
            try a.readRaw(row.catalog_ref.?.get(), reading.offset, bytes[reading.offset..end]);
            reading.offset = end;
            return .{ .round = .window };
        }
        defer reading.deinit();
        if (!std.mem.eql(u8, &content_string.digest(bytes), &row.catalog_digest.?)) return error.CorruptStore;
        const decoded = catalog.decodeCatalog(reading.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptStore,
        };
        return .{ .read = decoded };
    }

    pub fn deinit(reading: *Reading) void {
        std.heap.c_allocator.free(reading.bytes);
        reading.bytes = &.{};
    }
};

pub const ReloadRound = enum { latest, window, append, capture };

/// Reloads a Session's skills catalog, then saves the AGENTS.md files the Host found changed, one paged round each, so
/// both commit with the reload's outcome.
pub const Reloading = struct {
    session: rsql.SessionHead,
    candidate: catalog.Catalog,
    allocator: std.mem.Allocator,
    phase: union(enum) { reading: Reading, appending: Appending, capturing: struct { result: Result, saving: *agents_md.Saving } },
    agents_md: []const agents_md.Candidate,

    pub const Step = union(enum) { round: ReloadRound, reloaded: Result };

    pub fn init(session: rsql.SessionHead, reload: Reload, allocator: std.mem.Allocator) Reloading {
        return .{ .session = session, .candidate = reload.catalog, .allocator = allocator, .phase = .{ .reading = .{ .session = &.{}, .allocator = allocator } }, .agents_md = reload.agents_md };
    }

    pub fn step(reloading: *Reloading, a: anytype, faults: store_core.Faults, ran: ?ReloadRound) !Step {
        const read_ran: ?ReadRound = if (ran) |at| switch (at) {
            .latest => .latest,
            .window => .window,
            .append => {
                try reloading.phase.appending.finish(a, faults);
                return reloading.advance(a, .{ .settled = .{ .bytes = "Skills catalog reloaded.", .succeeded = true, .reload_status = .reloaded } });
            },
            .capture => {
                try reloading.phase.capturing.saving.save(a, faults);
                return reloading.nextCapture(a);
            },
        } else null;
        const reading = &reloading.phase.reading;
        reading.session = &reloading.session.ref;
        const previous = switch (try reading.step(a, read_ran)) {
            .round => |at| return .{ .round = switch (at) {
                .latest => .latest,
                .window => .window,
            } },
            .read => |value| value,
        };
        const allocator = reloading.allocator;
        const delta = try catalog.diff(allocator, previous, reloading.candidate);
        if (delta.isEmpty()) return reloading.advance(a, .{ .settled = .{ .bytes = "Skills are unchanged.", .succeeded = true, .reload_status = .unchanged } });
        const encoded = try catalog.encodeCatalog(allocator, reloading.candidate);
        const instruction = try catalog.deltaInstruction(allocator, delta);
        return reloading.advance(a, .{ .changed = .{ .session = reloading.session, .encoded = encoded, .instruction = instruction } });
    }

    /// What the catalog step found: a changed catalog to append, or the reload's settled outcome.
    const Event = union(enum) { changed: Appending, settled: Result };

    /// The one place `phase` moves: a changed catalog appends first; a settled outcome saves the AGENTS.md files next.
    fn advance(reloading: *Reloading, a: anytype, event: Event) !Step {
        switch (event) {
            .changed => |appending| {
                reloading.phase = .{ .appending = appending };
                reloading.phase.appending.queue(a);
                return .{ .round = .append };
            },
            .settled => |result| {
                const saving = try reloading.allocator.create(agents_md.Saving);
                saving.* = .of(&reloading.session, reloading.agents_md);
                reloading.phase = .{ .capturing = .{ .result = result, .saving = saving } };
                return reloading.nextCapture(a);
            },
        }
    }

    fn nextCapture(reloading: *Reloading, a: anytype) Step {
        const capturing = &reloading.phase.capturing;
        if (capturing.saving.lookupNext(a)) return .{ .round = .capture };
        return .{ .reloaded = capturing.result };
    }

    pub fn deinit(reloading: *Reloading) void {
        switch (reloading.phase) {
            .reading => |*reading| reading.deinit(),
            .appending, .capturing => {},
        }
    }
};

pub const Failure = struct {
    code: enum { unknown_session, unknown_skill, skill_file_unavailable, skill_file_too_large, skill_text_invalid, skills_unavailable },
    bytes: []const u8,

    pub fn configurationRejection(self: Failure) configuration_admission.Rejection {
        return switch (self.code) {
            .unknown_session => .unknown_session,
            .skills_unavailable => .skills_unavailable,
            .unknown_skill, .skill_file_unavailable, .skill_file_too_large, .skill_text_invalid => unreachable,
        };
    }
};

pub const ImportingFailure = struct {
    bytes: []const u8,
    outcome: content.Import = undefined,

    pub fn lookup(importing: *ImportingFailure, a: anytype) void {
        importing.outcome = .ofBytes(importing.bytes, false);
        content.lookup(a, &importing.outcome);
    }

    pub fn import(importing: *ImportingFailure, a: anytype, faults: store_core.Faults) !u64 {
        if (faults.content_import) return error.InjectedContentImportFailure;
        return content.importBytes(a, &importing.outcome, importing.bytes);
    }
};

pub const Capture = union(enum) {
    invocation: []const u8,
    reload: Reload,
    failed: Failure,
};

/// What a reload re-read: the skills catalog, and the captured AGENTS.md files whose text changed.
pub const Reload = struct {
    catalog: catalog.Catalog,
    agents_md: []const agents_md.Candidate = &.{},
};

pub const BoundSkill = struct { name: []const u8, bytes: []const u8 };

/// What the Host read for one Message before its transaction: the skills the Message invokes, and the AGENTS.md files
/// its Session had not captured when the Host looked.
pub const Bound = struct {
    skills: []const BoundSkill = &.{},
    agents_md: []const agents_md.Candidate = &.{},
};

pub const MessageCapture = union(enum) {
    bound: Bound,
    failed: Failed,
};

/// A skill the Message invokes could not be read. A door that refuses the Message saves nothing; the child-ending door,
/// which cannot refuse, still saves `bound`, the AGENTS.md files read beside the skills.
pub const Failed = struct {
    skill: MessageFailure,
    bound: Bound = .{},
};

/// A skill a Message invokes, captured beside its admission. It takes the next capture sequence of the Session, which
/// its AGENTS.md captures share.
const insert_message_skill = rsql.Write(.{
    .sql = "INSERT INTO context_capture(session_ref,sequence,kind,admission_id,position,name,content_id,recorded_at) " ++
        "SELECT s.session_ref," ++ agents_md.next_sequence_sql ++ ",'skill',?2,?3,?4,?5,@now FROM session s WHERE s.session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, admission_id: u64, position: u64, name: []const u8, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Saves a Message's bound files beside its admission, one paged round each: skills first, then the AGENTS.md candidates
/// `agents_md.Saving` decides.
pub const SavingBound = struct {
    admission_id: u64 = 0,
    skills: []const BoundSkill = &.{},
    saved: u32 = 0,
    body: content.Import = undefined,
    agents_md: agents_md.Saving = .{},

    pub fn of(admission_id: u64, session: *const rsql.SessionHead, bound: *const Bound) SavingBound {
        return .{ .admission_id = admission_id, .skills = bound.skills, .agents_md = .of(session, bound.agents_md) };
    }

    pub fn lookupNext(saving: *SavingBound, a: anytype) bool {
        if (saving.saved == saving.skills.len) return saving.agents_md.lookupNext(a);
        saving.body = .ofBytes(saving.skills[saving.saved].bytes, false);
        content.lookup(a, &saving.body);
        return true;
    }

    pub fn save(saving: *SavingBound, a: anytype, faults: store_core.Faults) !void {
        if (saving.saved == saving.skills.len) return saving.agents_md.save(a, faults);
        if (faults.content_import) return error.InjectedContentImportFailure;
        const skill = saving.skills[saving.saved];
        saving.saved += 1;
        const content_id = try content.importSequential(a, &saving.body, skill.bytes);
        a.write(insert_message_skill, .{ .session = saving.agents_md.session, .admission_id = saving.admission_id, .position = saving.saved, .name = skill.name, .content_id = content_id });
    }
};

pub const MessageFailure = struct {
    code: enum { skill_file_unavailable, skill_file_too_large, skill_text_invalid },
    bytes: []const u8,

    pub fn rejection(self: MessageFailure) message_admission.Rejection {
        return switch (self.code) {
            inline else => |code| @field(message_admission.Rejection, @tagName(code)),
        };
    }
};

pub const Result = struct { bytes: []const u8, succeeded: bool, reload_status: ?mutation_answer.SkillsReloadStatus = null };

pub const SettleTool = struct {
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .skills = .{.branch},
        .skills_window = .{.raw},
        .skills_append = .{.branch},
        .capture = .{.paged},
        .outcome = .{.always},
    });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        binding: action_domain.ActionAttemptBinding,
        allocator: std.mem.Allocator,
        captured: *const Capture,
    };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{OutOfMemory};
    pub const Guards = store_core.Ordinary.action_attempt;
    pub const Declined = error{};

    input: Input,
    facts: action_domain.core_facts.Result = undefined,
    reloading: ?Reloading = null,
    bytes: []const u8 = &.{},
    succeeded: bool = false,
    outcome: content.Import = undefined,

    pub fn step(t: *SettleTool, r: *transition.Round(SettleTool), ran: ?rounds.At) !transition.Next(SettleTool) {
        const at = ran orelse {
            const binding = t.input.binding;
            const names: action_domain.CoreNames = .of();
            r.read(action_domain.core_facts, names.args(.{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .turn_id = binding.turn_id }), &t.facts);
            return .{ .round = .facts };
        };
        switch (at) {
            .facts => {
                const found = t.facts orelse return error.StaleActionAttemptBinding;
                if (found.stopped) return .{ .done = false };
                switch (t.input.captured.*) {
                    .invocation => |bytes| return t.lookupOutcome(r, bytes, true),
                    .failed => |failure| return t.lookupOutcome(r, failure.bytes, false),
                    .reload => |candidate| {
                        t.reloading = .init(found.session, candidate, t.input.allocator);
                        return t.reload(r, null);
                    },
                }
            },
            .skills => return t.reload(r, .latest),
            .skills_window => return t.reload(r, .window),
            .skills_append => return t.reload(r, .append),
            .capture => return t.reload(r, .capture),
            .outcome => {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                const outcome_id = try content.importBytes(r, &t.outcome, t.bytes);
                try action_domain.queueResolution(r, t.input.binding, t.facts.?.session, if (t.succeeded) .succeeded else .failed, outcome_id, .call_line);
                if (r.faults().before_commit) return error.InjectedCommitFailure;
                return .commit;
            },
        }
    }

    noinline fn reload(t: *SettleTool, r: *transition.Round(SettleTool), ran: ?ReloadRound) !transition.Next(SettleTool) {
        const result = switch (try t.reloading.?.step(r, r.faults(), ran)) {
            .round => |round| return .{ .round = switch (round) {
                .latest => .skills,
                .window => .skills_window,
                .append => .skills_append,
                .capture => .capture,
            } },
            .reloaded => |value| value,
        };
        return t.lookupOutcome(r, result.bytes, result.succeeded);
    }

    fn lookupOutcome(t: *SettleTool, r: *transition.Round(SettleTool), bytes: []const u8, succeeded: bool) transition.Next(SettleTool) {
        t.bytes = bytes;
        t.succeeded = succeeded;
        t.outcome = .ofBytes(bytes, false);
        content.lookup(r, &t.outcome);
        return .{ .round = .outcome };
    }

    pub fn committed(_: *const SettleTool) bool {
        return true;
    }

    pub fn deinit(t: *SettleTool) void {
        if (t.reloading) |*reloading| reloading.deinit();
    }
};
