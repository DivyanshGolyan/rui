const std = @import("std");
const catalog = @import("../../skills.zig");
const workspace_path = @import("../../workspace_path.zig");
const content_string = @import("../../content_string.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const mutation_answer = @import("../../mutation_answer.zig");
const message_admission = @import("../../message_admission.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const content = @import("content.zig");
const creation = @import("creation.zig");
const content_parts = @import("content_parts.zig");
const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const action_domain = @import("action.zig");
const agents_md = @import("agents_md.zig");
const skill_catalog_head = @import("../../skill_catalog_head.zig");

pub const Initial = union(enum) {
    ready: struct { encoded: []const u8, instruction: ?[]const u8 },
    unavailable,
};

pub fn instructionConsistentSql(comptime e: []const u8) []const u8 {
    return "(" ++ e ++ ".entry_kind=2 AND " ++ e ++ ".turn_id IS NULL AND " ++
        e ++ ".source_revision IS NULL AND " ++ e ++ ".source_admission_id IS NULL AND " ++
        e ++ ".source_operation_id IS NULL AND " ++ e ++ ".catalog_content_id IS NOT NULL AND " ++
        content.Field.notPrivate(e ++ ".catalog_content_id") ++ " AND " ++ content.Field.notPrivate(e ++ ".content_id") ++ ")";
}

pub fn sourcesConsistentSql(comptime session: []const u8, comptime scope: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM conversation_entry catalog_entry WHERE catalog_entry.session_ref=" ++ session ++
        " AND catalog_entry.catalog_content_id IS NOT NULL AND (" ++ scope ++ ") AND NOT " ++ instructionConsistentSql("catalog_entry") ++ ")";
}

pub const latest = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",s.workspace," ++ content.Field.columns("catalog", "head.catalog_content_id") ++ "," ++
        "CASE WHEN head.entry_ordinal IS NOT NULL AND " ++ instructionConsistentSql("head") ++ " THEN 1 ELSE 0 END AS source_consistent " ++
        "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref LEFT JOIN conversation_entry head ON head.session_ref=s.session_ref AND head.session_position=" ++
        "(SELECT max(newest.session_position) FROM conversation_entry newest WHERE newest.session_ref=s.session_ref AND newest.catalog_content_id IS NOT NULL) " ++
        content.Field.join("catalog", "head.catalog_content_id") ++ "WHERE s.session_ref=?1",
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

const insert_instruction = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,catalog_content_id,content_id,recorded_at) " ++
        "VALUES(@session(?1),?2,?3,2,NULL,?4,?5,@now)",
    .Args = struct { session: rsql.SessionHead, ordinal: u64, position: u64, catalog_content_id: u64, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Entry = struct {
    catalog_content_id: u64,
    content_id: u64,
    text: @import("../../history_totals.zig").Sized,

    pub fn insert(entry: *const Entry, a: anytype, session: rsql.SessionHead, entry_ordinal: u64) !void {
        const positions = try a.positions(session);
        const position = try positions.take(1);
        positions.added(.{ .entry = entry.text });
        a.write(insert_instruction, .{ .session = session, .ordinal = entry_ordinal, .position = position, .catalog_content_id = entry.catalog_content_id, .content_id = entry.content_id });
    }
};

pub const Saving = struct {
    encoded: []const u8,
    instruction: []const u8,
    metadata: content.Import = undefined,
    text: content.Import = undefined,
    rows: content.Pair = undefined,

    pub fn initial(captured: ?*const Initial) error{SkillCatalogUnavailable}!?Saving {
        const value = captured orelse return null;
        const ready = switch (value.*) {
            .ready => |prepared| prepared,
            .unavailable => return error.SkillCatalogUnavailable,
        };
        return .{ .encoded = ready.encoded, .instruction = ready.instruction orelse return null };
    }

    pub fn queue(saving: *Saving, a: anytype) void {
        saving.metadata = .ofBytes(saving.encoded, false);
        saving.text = .ofBytes(saving.instruction, false);
        saving.rows = .{ .first = null, .second = null };
        content.lookupPair(a, &saving.metadata, &saving.text, &saving.rows);
    }

    pub fn save(saving: *Saving, a: anytype, faults: store_core.Faults) !?Entry {
        if (saving.metadata.found == null) content.foundPair(&saving.rows, &saving.metadata, &saving.text);
        if (faults.content_import) return error.InjectedContentImportFailure;
        const metadata_id = try content.ContentCopy.saveBytes(a, &saving.metadata, saving.encoded) orelse return null;
        const text_id = try content.ContentCopy.saveBytes(a, &saving.text, saving.instruction) orelse return null;
        return .{ .catalog_content_id = metadata_id, .content_id = text_id, .text = saving.text.sized() };
    }
};

const Appending = struct {
    session: rsql.SessionHead,
    saving: Saving,
    last: ordinal.Row = undefined,

    fn queue(appending: *Appending, a: anytype) void {
        appending.saving.queue(a);
        a.read(ordinal, .{ .session = &appending.session.ref }, &appending.last);
    }

    fn finish(appending: *Appending, a: anytype, faults: store_core.Faults) !bool {
        const entry = try appending.saving.save(a, faults) orelse return false;
        try entry.insert(a, appending.session, appending.last.ordinal + 1);
        return true;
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

pub const ToolContext = struct {
    pub const rounds = transition.rounds(.{ .latest = .{.always}, .window = .{.raw} });
    pub const round_budget = 1;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const Ordinary = error{ SessionNotFound, OutOfMemory };
    pub const Result = struct { workspace: []const u8, catalog: catalog.Catalog, latest: []const agents_md.Latest };

    reading: Reading,
    instructions: ?*agents_md.LatestList,

    pub fn step(t: *ToolContext, r: *transition.Round(ToolContext), ran: ?rounds.At) !transition.Next(ToolContext) {
        if (ran == null) {
            if (t.instructions) |list| list.queue(r, t.reading.session);
        } else if (ran == .latest and !t.reading.found.get()) return error.SessionNotFound;
        return switch (try t.reading.step(r, if (ran) |at| switch (at) {
            .latest => .latest,
            .window => .window,
        } else null)) {
            .round => |at| .{ .round = switch (at) {
                .latest => .latest,
                .window => .window,
            } },
            .read => |found| .{ .done = .{ .workspace = t.reading.row.workspace.slice(), .catalog = found, .latest = if (t.instructions) |list| try list.result() else &.{} } },
        };
    }
};

pub const ReadRound = enum { latest, window };

pub const Reading = struct {
    session: []const u8,
    allocator: std.mem.Allocator,
    workspace: ?*Bounded(workspace_path.max_bytes) = null,
    row: latest.Row = undefined,
    found: @import("../access.zig").Found = .missing,
    bytes: []u8 = &.{},
    offset: usize = 0,

    pub const Step = union(enum) { round: ReadRound, read: catalog.Catalog };

    pub fn step(reading: *Reading, a: anytype, ran: ?ReadRound) !Step {
        const at = ran orelse {
            reading.deinit();
            reading.offset = 0;
            if (reading.workspace == null) reading.workspace = try reading.allocator.create(Bounded(workspace_path.max_bytes));
            reading.row = .{ .workspace = reading.workspace.?, .session = undefined };
            a.readInto(latest, .{ .session = reading.session }, &reading.row, &reading.found);
            return .{ .round = .latest };
        };
        if (at == .latest) {
            const row = &reading.row;
            const field = try content.Field.maybe(row, "catalog");
            const captured: ?skill_catalog_head.Head.Captured = if (field) |value| .{ .source_consistent = row.source_consistent, .available = try content_parts.publicAvailable(value, null) } else null;
            const length = try skill_catalog_head.catalogLength(if (reading.found.get()) .{ .found = captured } else .missing) orelse return .{ .read = .{ .entries = &.{} } };
            reading.bytes = try std.heap.c_allocator.alloc(u8, @intCast(length));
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

    pub fn workspacePath(reading: *const Reading) []const u8 {
        return reading.row.workspace.slice();
    }

    pub fn deinit(reading: *Reading) void {
        std.heap.c_allocator.free(reading.bytes);
        reading.bytes = &.{};
    }
};

test "restarting a catalog window retains one workspace across read attempts" {
    const Reader = struct {
        fn readInto(_: @This(), comptime S: type, _: S.Args, row: *S.Row, found: *@import("../access.zig").Found) void {
            found.* = .found;
            row.catalog_ref = rsql.Positive.of(1);
            row.catalog_length = 1;
            row.catalog_digest = @as([32]u8, @splat(0));
            row.catalog_private = false;
            row.catalog_form = 0;
            row.source_consistent = true;
        }

        fn readRaw(_: @This(), _: u64, _: u64, _: []u8) !void {}
    };
    var out: store_core.Store.SkillsState = .{};
    for ([_]?@TypeOf(&out.workspace){ &out.workspace, null }) |workspace| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var counter = std.testing.FailingAllocator.init(arena.allocator(), .{});
        var reading: Reading = .{ .session = "session", .allocator = counter.allocator(), .workspace = workspace };
        defer reading.deinit();
        const retained: usize = if (workspace == null) @sizeOf(@TypeOf(out.workspace)) else 0;
        for (0..8) |_| {
            try std.testing.expectEqual(ReadRound.latest, (try reading.step(Reader{}, null)).round);
            try std.testing.expectEqual(ReadRound.window, (try reading.step(Reader{}, .latest)).round);
            try std.testing.expectEqual(retained, counter.allocated_bytes);
        }
    }
}

pub const ReloadRound = enum { latest, window, append, capture };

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
                if (!try reloading.phase.appending.finish(a, faults)) return .{ .round = .append };
                return reloading.advance(a, .{ .settled = .{ .bytes = "Skills catalog reloaded.", .succeeded = true, .reload_status = .reloaded } });
            },
            .capture => {
                if (!try reloading.phase.capturing.saving.saveBounded(a, faults, null)) return .{ .round = .capture };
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
        return reloading.advance(a, .{ .changed = .{ .session = reloading.session, .saving = .{ .encoded = encoded, .instruction = instruction } } });
    }

    const Event = union(enum) { changed: Appending, settled: Result };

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

    pub fn import(importing: *ImportingFailure, a: anytype, faults: store_core.Faults) !?u64 {
        if (faults.content_import) return error.InjectedContentImportFailure;
        return content.ContentCopy.saveBytes(a, &importing.outcome, importing.bytes);
    }
};

pub const Capture = union(enum) {
    invocation: []const u8,
    reload: Reload,
    failed: Failure,
};

pub const Reload = struct {
    catalog: catalog.Catalog,
    agents_md: []const agents_md.Candidate = &.{},
};

pub const BoundSkill = struct { name: []const u8, bytes: []const u8 };

pub const Bound = struct {
    skills: []const BoundSkill = &.{},
    agents_md: []const agents_md.Candidate = &.{},
};

pub const MessageCapture = union(enum) {
    bound: Bound,
    failed: Failed,
};

pub const Failed = struct {
    skill: MessageFailure,
    bound: Bound = .{},
};

const insert_message_skill = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO context_capture(session_ref,sequence,kind,admission_id,position,name,content_id,recorded_at) " ++
        "SELECT s.session_ref," ++ agents_md.next_sequence_sql ++ ",'skill',?2,?3,?4,?5,@now FROM session s WHERE s.session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, admission_id: u64, position: u64, name: []const u8, content_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn insertBound(a: anytype, session: rsql.SessionHead, admission_id: u64, position: u64, name: []const u8, content_id: u64) void {
    a.write(insert_message_skill, .{ .session = session, .admission_id = admission_id, .position = position, .name = name, .content_id = content_id });
}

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

    fn importNext(saving: *SavingBound, a: anytype, faults: store_core.Faults) !agents_md.Saving.Imported {
        if (saving.saved == saving.skills.len) return saving.agents_md.importNext(a, faults);
        if (faults.content_import) return error.InjectedContentImportFailure;
        const skill = saving.skills[saving.saved];
        const id = try content.ContentCopy.saveSequential(a, &saving.body, skill.bytes) orelse return .more;
        saving.saved += 1;
        return .{ .done = .{
            .kind = .skill,
            .name_or_directory = skill.name,
            .content_id = id,
            .bytes = saving.body.length,
        } };
    }

    pub fn save(saving: *SavingBound, a: anytype, faults: store_core.Faults) !bool {
        const capture = switch (try saving.importNext(a, faults)) {
            .more => return false,
            .done => |result| result orelse return true,
        };
        const session = saving.agents_md.session.?;
        switch (capture.kind) {
            .skill => insertBound(a, session, saving.admission_id, saving.saved, capture.name_or_directory, capture.content_id),
            .agents_md => try agents_md.insert(a, session, capture.name_or_directory, capture.content_id, capture.bytes),
        }
        return true;
    }
};

pub const ImportingBound = struct {
    saving: SavingBound,
    captures: std.ArrayList(creation.Capture),

    pub fn init(arena: std.mem.Allocator, bound: *const Bound) !ImportingBound {
        return .{
            .saving = .{ .skills = bound.skills, .agents_md = .{ .candidates = bound.agents_md } },
            .captures = try .initCapacity(arena, bound.skills.len + bound.agents_md.len),
        };
    }

    pub fn lookupNext(importing: *ImportingBound, a: anytype) bool {
        return importing.saving.lookupNext(a);
    }

    pub fn save(importing: *ImportingBound, a: anytype, faults: store_core.Faults) !bool {
        switch (try importing.saving.importNext(a, faults)) {
            .more => return false,
            .done => |result| if (result) |capture| importing.captures.appendAssumeCapacity(capture),
        }
        return true;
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
    pub const answers_damaged = true;
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .skills = .{.branch},
        .skills_window = .{.raw},
        .skills_append = .{.paged},
        .capture = .{.paged},
        .outcome = .{.always},
        .payload = .{.paged},
    });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const SettleTool) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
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
            const names: action_domain.CoreNames = .of();
            r.read(action_domain.core_facts, names.call(&t.input.binding), &t.facts);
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
            .outcome, .payload => {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                const outcome_id = try content.ContentCopy.saveBytes(r, &t.outcome, t.bytes) orelse return .{ .round = .payload };
                try action_domain.queueResolution(r, t.input.binding, t.facts.?.session, if (t.succeeded) .succeeded else .failed, outcome_id, t.outcome.sized(), .call_line, t.facts.?.background);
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
