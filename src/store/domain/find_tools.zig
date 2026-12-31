const std = @import("std");
const command_input = @import("../../command_input.zig");
const content_string = @import("../../content_string.zig");
const tool_name = @import("../../tool_name.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const core = @import("../../find_tools_words.zig");
const tools = @import("../../tool_record.zig");
const word_search = @import("../../word_search.zig");
const rsql = @import("../rsql.zig");
const action = @import("action.zig");
const command = @import("command.zig");
const content = @import("content.zig");
const tool_set = @import("tool_set.zig");
const configuration = @import("configuration.zig");
const tool_offer = @import("tool_offer.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");

const settings = rsql.Read(.{
    .sql = "SELECT revision,discover_mcp," ++ tool_set.modeSql("s") ++ " AS tool_mode,app_lane FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { revision: rsql.Positive, discover_mcp: ?bool, tool_mode: u64, app_lane: ?Bounded(@import("../../session_id.zig").bytes) },
    .cardinality = .optional,
});

const lane_apps = rsql.Read(.{
    .sql = "SELECT app_tool_set_id FROM session_revision WHERE session_ref=?1 ORDER BY revision DESC LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { app_tool_set_id: ?rsql.Positive },
    .cardinality = .one,
});

const held_sets = rsql.Read(.{
    .sql = "SELECT revision,tool_set_id,loaded_tool_set_id FROM session_revision WHERE session_ref=?1 ORDER BY revision DESC LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { revision: rsql.Positive, tool_set_id: rsql.Positive, loaded_tool_set_id: ?rsql.Positive },
    .cardinality = .one,
});

const host_catalog = rsql.Read(.{
    .sql = "SELECT host_tool_set_id FROM store WHERE slot=1",
    .Args = struct {},
    .Row = struct { host_tool_set_id: ?rsql.Positive },
    .cardinality = .one,
});

const Candidate = struct { name: Bounded(tools.max_name_bytes), name_matches: bool, description: content.Field };

const Candidates = struct {
    arena: std.mem.Allocator,
    words: []const []const u8,
    rows: std.ArrayList(Candidate) = .empty,
    failure: ?error{ CorruptStore, OutOfMemory } = null,

    pub fn visit(self: *Candidates, row: *const tool_offer.OfferedRecord) bool {
        if (row.loaded) return true;
        const description = content.Field.of(row, "description") catch {
            self.failure = error.CorruptStore;
            return false;
        };
        const name_matches = for (self.words) |word| {
            if (std.ascii.findIgnoreCase(row.name.slice(), word) != null or
                std.ascii.findIgnoreCase(row.remote_name.slice(), word) != null) break true;
        } else false;
        self.rows.append(self.arena, .{ .name = row.name, .name_matches = name_matches, .description = description }) catch {
            self.failure = error.OutOfMemory;
            return false;
        };
        return true;
    }
};

const loaded_names = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool.name FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?1 AND NOT " ++ tools.sql.retired("tool.owner", "tool.name") ++ " ORDER BY tool.name",
    .Args = struct { set: u64 },
    .Row = struct { name: Bounded(tools.max_name_bytes) },
    .cardinality = .each,
});

const LoadedNames = struct {
    selection: union { saved: tool_set.SavedSelection, selected: tool_set.Selection } = undefined,
    names: command_input.ToolsField = .{ .state = .value },
    invalid: bool = false,

    fn queue(self: *LoadedNames, r: anytype, source: u64, host: u64, mode: u64, digests: *tool_set.SavedSelection.Digests) void {
        self.selection = .{ .saved = .of(&self.names, digests) };
        if (mode == 1) return self.selection.saved.queueWithDefaults(r, source, host);
        self.selection.saved.queueWithMcp(r, source, host);
    }

    fn select(self: *LoadedNames, r: anytype, arena: std.mem.Allocator) !void {
        const selected = try self.selection.saved.selection(try arena.create(tool_set.SelectionDetail));
        self.selection = .{ .selected = selected };
        tool_set.lookupSelection(r, &self.selection.selected);
    }

    pub fn visit(self: *LoadedNames, row: *const loaded_names.Row) bool {
        self.names.append(row.name.slice()) catch {
            self.invalid = true;
            return false;
        };
        return true;
    }
};

const Matches = struct {
    full: bool = false,
    rows: [8]Candidate = undefined,
    count: usize = 0,
    remaining: usize = 0,
};

const SearchScratch = struct {
    window: [content.ContentReader.content_window_bytes]u8 = undefined,
    matchers: [8]word_search.Matcher = undefined,
};

const advance_revision = rsql.Write(.{
    .sql = "UPDATE session SET revision=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, revision: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const FirstLine = struct {
    writer: *std.Io.Writer,
    ended: bool = false,

    pub fn write(self: *FirstLine, bytes: []const u8) !void {
        if (self.ended) return;
        const end = std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len;
        try grown(self.writer.writeAll(bytes[0..end]));
        self.ended = end != bytes.len;
    }
};

fn grown(result: std.Io.Writer.Error!void) error{OutOfMemory}!void {
    return result catch error.OutOfMemory;
}

pub const FindTools = struct {
    pub const answers_damaged = true;
    pub const pass: transition.Pass = .wide;
    pub const rounds = transition.rounds(.{
        .facts = .{.always},
        .settings = .{.always},
        .offer = .{.branch},
        .search = .{.raw},
        .loaded = .{.branch},
        .describe = .{.raw},
        .outcome = .{.always},
        .payload = .{.paged},
        .selection = .{.branch},
        .selected = .{.branch},
    });
    pub const round_budget = 4;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const FindTools) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        binding: action.ActionAttemptBinding,
        arena: std.mem.Allocator,
        words: *const core.FindTools,
        refusal: ?[]const u8,
    };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{OutOfMemory};
    pub const Guards = store_core.Ordinary.action_attempt;
    pub const Declined = error{};

    input: Input,
    key: []const u8 = &.{},
    facts: action.core_facts.Result = undefined,
    current: settings.Result = undefined,
    held: held_sets.Result = undefined,
    catalog: host_catalog.Result = .{ .host_tool_set_id = null },
    apps: lane_apps.Result = .{ .app_tool_set_id = null },
    matches: *Matches = undefined,
    pending: *Candidates = undefined,
    scratch: *SearchScratch = undefined,
    loaded: *LoadedNames = undefined,
    allowed: ?*LoadedNames = null,
    expansion: enum { unchanged, same_as_loaded, separate } = .unchanged,
    index: usize = 0,
    early: union {
        saved: command.saved_command.Result,
        reading: struct { windows: content.Windows, first: FirstLine },
    } = undefined,
    output: std.Io.Writer.Allocating = undefined,
    outcome: content.Import = undefined,
    answer: command.StoredAnswer = undefined,
    digest: [32]u8 = undefined,
    outcome_id: u64 = 0,

    pub fn step(t: *FindTools, r: *transition.Round(FindTools), ran: ?rounds.At) !transition.Next(FindTools) {
        const at = ran orelse return t.start(r);
        switch (at) {
            .facts => return t.decide(r),
            .settings => return t.offer(r),
            .offer => return t.searchFirst(r),
            .search => return t.searchWindow(r),
            .loaded => return t.includeLoaded(r),
            .describe => return t.describeWindow(r),
            .outcome, .payload => return t.settle(r),
            .selection => return t.select(r),
            .selected => return t.load(r),
        }
    }

    noinline fn start(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const binding = t.input.binding;
        t.key = try std.fmt.allocPrint(t.input.arena, "rui.core/find_tools/{d}", .{binding.action_id});
        t.early = .{ .saved = undefined };
        command.lookupCommand(r, t.key, &t.early.saved);
        r.read(action.core_facts, action.callArgs(&t.input.binding), &t.facts);
        r.read(settings, .{ .session = &t.input.binding.session }, &t.current);
        return .{ .round = .facts };
    }

    noinline fn decide(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        if (t.early.saved != null) return .{ .done = false };
        const found = if (t.facts) |*row| row else return error.StaleActionAttemptBinding;
        if (found.stopped) return .{ .done = false };
        const current = if (t.current) |*row| row else return error.CorruptStore;
        r.read(held_sets, .{ .session = &found.session.ref }, &t.held);
        if (current.tool_mode == tool_set.child_mode) {
            const lane = if (current.app_lane) |*ref| ref else return error.CorruptStore;
            r.read(lane_apps, .{ .session = lane.slice() }, &t.apps);
        } else if (current.discover_mcp orelse false) {
            r.read(host_catalog, .{}, &t.catalog);
        }
        return .{ .round = .settings };
    }

    fn discoverySet(t: *const FindTools) u64 {
        return rsql.Positive.optional(t.catalog.host_tool_set_id) orelse 0;
    }

    fn configured(t: *const FindTools) u64 {
        return t.held.tool_set_id.get();
    }

    fn loadedIntent(t: *const FindTools) ?u64 {
        return if (t.held.loaded_tool_set_id) |id| id.get() else null;
    }

    noinline fn offer(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        if (t.held.revision.get() != t.current.?.revision.get()) return error.CorruptStore;
        const arena = t.input.arena;
        t.matches = try arena.create(Matches);
        t.matches.* = .{};
        if (t.input.refusal != null or t.input.words.count == 0) return t.writeResult(r);
        t.pending = try arena.create(Candidates);
        t.pending.* = .{ .arena = arena, .words = t.input.words.words[0..t.input.words.count] };
        const apps = rsql.Positive.optional(t.apps.app_tool_set_id) orelse 0;
        tool_offer.project(r, t.configured(), t.loadedIntent(), apps, t.discoverySet(), t.current.?.tool_mode, t.pending);
        return .{ .round = .offer };
    }

    noinline fn searchFirst(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const pending = t.pending;
        if (pending.failure) |err| return err;
        t.matches.remaining = pending.rows.items.len;
        if (pending.rows.items.len == 0) return t.includeLoadedFirst(r);
        t.scratch = try t.input.arena.create(SearchScratch);
        t.index = 0;
        return t.search(r);
    }

    fn search(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const scratch = t.scratch;
        while (t.index < t.pending.rows.items.len) : (t.index += 1) {
            const row = &t.pending.rows.items[t.index];
            if (row.name_matches) {
                if (t.match()) break;
                continue;
            }
            const description = switch (row.description) {
                .present => |found| found,
                .unavailable => continue,
            };
            for (t.pending.words, 0..) |word, index| scratch.matchers[index].init(word);
            t.early = .{ .reading = .{ .windows = .{ .content_id = description.content_id, .reference = .{ .length = description.metadata.byte_length, .digest = description.metadata.digest }, .buffer = &scratch.window }, .first = undefined } };
            if (try t.early.reading.windows.next(r)) return .{ .round = .search };
        }
        return t.includeLoadedFirst(r);
    }

    noinline fn searchWindow(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const windows = &t.early.reading.windows;
        const bytes = try windows.window();
        for (t.scratch.matchers[0..t.pending.words.len]) |*matcher| {
            matcher.feed(bytes);
            if (matcher.count != 0) {
                if (t.match()) return t.includeLoadedFirst(r);
                t.index += 1;
                return t.search(r);
            }
        }
        if (try windows.next(r)) return .{ .round = .search };
        t.index += 1;
        return t.search(r);
    }

    fn match(t: *FindTools) bool {
        const matches = t.matches;
        matches.rows[matches.count] = t.pending.rows.items[t.index];
        matches.count += 1;
        matches.remaining -= 1;
        return matches.count == matches.rows.len;
    }

    fn includeLoadedFirst(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        if (t.matches.count == 0) return t.writeResult(r);
        t.loaded = try t.readNames(r, t.loadedIntent() orelse t.configured());
        if (t.discoverySet() != 0) t.allowed = try t.readNames(r, t.configured());
        return .{ .round = .loaded };
    }

    fn readNames(t: *FindTools, r: *transition.Round(FindTools), set: u64) !*LoadedNames {
        const result = try t.input.arena.create(LoadedNames);
        result.* = .{};
        r.readEach(loaded_names, .{ .set = set }, tool_name.max_tools + 1, result);
        return result;
    }

    noinline fn includeLoaded(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const matches = t.matches;
        if (t.loaded.invalid) return error.CorruptStore;
        if (t.allowed) |allowed| {
            if (allowed.invalid) return error.CorruptStore;
            const original = allowed.names.count;
            for (matches.rows[0..matches.count]) |*row| {
                const name = row.name.slice();
                if (!allowed.names.contains(name)) allowed.names.insert(name) catch {
                    matches.full = true;
                    matches.count = 0;
                    return t.writeResult(r);
                };
            }
            if (original != allowed.names.count) t.expansion = if (allowed.names.count == t.loaded.names.count + matches.count) .same_as_loaded else .separate;
        }
        for (matches.rows[0..matches.count]) |*row| t.loaded.names.insert(row.name.slice()) catch return error.CorruptStore;
        return t.writeResult(r);
    }

    fn writeResult(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        t.output = .init(t.input.arena);
        const out = &t.output.writer;
        const matches = t.matches;
        if (t.input.refusal) |reason| {
            try grown(out.print("Rui could not find tools: {s}. Nothing was loaded.", .{reason}));
            return t.lookupOutcome(r);
        }
        if (t.input.words.report) |report| {
            try grown(out.writeAll(report));
            if (t.input.words.count == 0) return t.lookupOutcome(r);
            try grown(out.writeAll("\n"));
        }
        if (matches.full) {
            try grown(out.writeAll("The Session tool list is full. Nothing was loaded."));
        } else if (matches.count == 0) {
            try grown(out.print("No tools matched. {d} tools are still not loaded.", .{matches.remaining}));
        } else {
            try grown(out.writeAll("Loaded these tools; they are available on your next request:\n"));
            t.index = 0;
            return t.describe(r);
        }
        return t.lookupOutcome(r);
    }

    fn describe(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const out = &t.output.writer;
        while (t.index < t.matches.count) : (t.index += 1) {
            const row = &t.matches.rows[t.index];
            try grown(out.print("- {s}: ", .{row.name.slice()}));
            const description = switch (row.description) {
                .present => |found| found,
                .unavailable => {
                    try grown(out.writeAll("\n"));
                    continue;
                },
            };
            t.early = .{ .reading = .{
                .windows = .{ .content_id = description.content_id, .reference = .{ .length = description.metadata.byte_length, .digest = description.metadata.digest }, .buffer = t.scratch.window[0..content.verified_window_bytes] },
                .first = .{ .writer = out },
            } };
            if (try t.early.reading.windows.next(r)) return .{ .round = .describe };
            try grown(out.writeAll("\n"));
        }
        return t.lookupOutcome(r);
    }

    noinline fn describeWindow(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const reading = &t.early.reading;
        try reading.first.write(try reading.windows.window());
        if (try reading.windows.next(r)) return .{ .round = .describe };
        try grown(t.output.writer.writeAll("\n"));
        t.index += 1;
        return t.describe(r);
    }

    fn lookupOutcome(t: *FindTools, r: *transition.Round(FindTools)) transition.Next(FindTools) {
        t.outcome = .ofBytes(t.output.written(), false);
        content.lookup(r, &t.outcome);
        return .{ .round = .outcome };
    }

    noinline fn settle(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const refused = t.input.refusal != null;
        const outcome_id = try content.ContentCopy.saveBytes(r, &t.outcome, t.output.written()) orelse return .{ .round = .payload };
        const revision = t.current.?.revision.get() + @as(u64, if (t.matches.count > 0) 1 else 0);
        t.answer = .{ .accepted = !refused, .revision = revision };
        if (refused) try t.answer.code.set("invalid_arguments");
        t.digest = content_string.digest(t.key);
        const found = &t.facts.?;
        if (t.matches.count > 0) {
            const digests: *[2]tool_set.SavedSelection.Digests = @ptrCast(t.scratch.window[0..@sizeOf([2]tool_set.SavedSelection.Digests)]);
            t.loaded.queue(r, t.configured(), t.discoverySet(), t.current.?.tool_mode, &digests[0]);
            if (t.expansion == .separate) t.allowed.?.queue(r, t.configured(), t.discoverySet(), t.current.?.tool_mode, &digests[1]);
            t.outcome_id = outcome_id;
            return .{ .round = .selection };
        }
        try command.queueCommand(r, t.key, .configure, &found.session.ref, &t.digest, null, null, &t.answer, .{});
        return t.resolve(r, outcome_id);
    }

    noinline fn select(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        try t.loaded.select(r, t.input.arena);
        if (t.expansion == .separate) try t.allowed.?.select(r, t.input.arena);
        return .{ .round = .selected };
    }

    noinline fn load(t: *FindTools, r: *transition.Round(FindTools)) !transition.Next(FindTools) {
        const found = &t.facts.?;
        const revision = t.answer.revision;
        const selected_set = try tool_set.finishSelection(r, &t.loaded.selection.selected, t.configured(), t.discoverySet(), null);
        const configured_set = switch (t.expansion) {
            .unchanged => t.configured(),
            .same_as_loaded => selected_set,
            .separate => try tool_set.finishSelection(r, &t.allowed.?.selection.selected, t.configured(), t.discoverySet(), null),
        };
        r.write(advance_revision, .{ .session = found.session, .revision = revision });
        const sets = try t.input.arena.create(configuration.ToolSets);
        sets.* = .{
            .set = configured_set,
            .loaded = if (t.loadedIntent() == null or (t.current.?.tool_mode != 1 and selected_set == configured_set)) null else selected_set,
        };
        const applied = try t.input.arena.create(configuration.Applied);
        applied.* = .{
            .session = .{},
            .head = found.session,
            .revision = revision,
            .settings = .{ .tools = sets },
            .instructions_id = null,
            .output_schema_id = null,
            .instructions_updated = false,
            .changes = .initOne(.loaded_tools),
        };
        if (t.expansion != .unchanged) applied.changes.insert(.tools);
        try applied.session.set(&found.session.ref);
        try configuration.queueConfiguredCommand(r, applied, t.key, .configure, &t.digest, null, null, &t.answer);
        return t.resolve(r, t.outcome_id);
    }

    fn resolve(t: *FindTools, r: *transition.Round(FindTools), outcome_id: u64) !transition.Next(FindTools) {
        const result: action.LocalResult = if (t.input.refusal == null) .{
            .code = .succeeded,
            .content_id = outcome_id,
            .sized = t.outcome.sized(),
            .shown = .call_line,
        } else .refused(outcome_id, t.outcome.sized());
        try action.queueLocalResolution(r, t.input.binding, t.facts.?.session, result, t.facts.?.background, null);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const FindTools) Result {
        return true;
    }
};
