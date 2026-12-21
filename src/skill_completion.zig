const std = @import("std");
const skill_reference = @import("skill_reference.zig");
const slash_commands = @import("slash_commands.zig");
const skill_suggestions = @import("skill_suggestions.zig");
const fuzzy = @import("fuzzy_match.zig");

pub const Word = struct {
    slash: usize,
    end: usize,

    pub fn name(self: Word, draft: []const u8) []const u8 {
        return draft[self.slash + 1 .. self.end];
    }
};

pub fn atCaret(draft: []const u8, caret: usize) ?Word {
    const References = skill_reference.References;
    const longest = @typeInfo(@FieldType(References, "name")).array.len;
    var start = caret;
    while (start > 0 and References.nameByte(draft[start - 1])) : (start -= 1) {
        if (caret - start == longest) return null;
    }
    if (start == 0 or draft[start - 1] != '/') return null;
    const slash = start - 1;
    if (slash != 0 and !References.opens(draft[slash - 1])) return null;
    var end = caret;
    while (end < draft.len and References.nameByte(draft[end])) : (end += 1) {
        if (end - start == longest) return null;
    }
    if (end < draft.len and !References.ends(draft[end])) return null;
    return .{ .slash = slash, .end = end };
}

pub fn skillWordAt(draft: []const u8, caret: usize) ?Word {
    const kind = slash_commands.conversation.draftOf(draft);
    if (atCaret(draft, caret)) |word| {
        return if (word.slash != 0 and kind == .command) null else word;
    }
    if (kind == .message) return null;
    const whole = atCaret(draft, draft.len) orelse return null;
    return if (whole.slash == 0) whole else null;
}

pub const Rank = enum { exact, prefix, inside, description };

pub const Match = struct { rank: Rank, score: i32 = 0, spans: slash_commands.MatchSpans };

pub fn match(typed: []const u8, name: []const u8, description: []const u8) ?Match {
    const named = fuzzy.match(typed, name);
    const description_at = std.ascii.findIgnoreCase(description, typed);
    const rank: Rank = if (named != null)
        (if (std.ascii.eqlIgnoreCase(name, typed)) .exact else if (std.ascii.startsWithIgnoreCase(name, typed)) .prefix else .inside)
    else if (description_at != null) .description else return null;
    var marked: fuzzy.Marked = .empty;
    if (named) |hit| {
        var spans = hit.spans();
        while (spans.next()) |span| marked.setRangeValue(.{ .start = 1 + span.start, .end = 1 + span.start + span.len }, true);
    }
    return .{ .rank = rank, .score = if (named) |hit| hit.score else 0, .spans = .{
        .name = marked,
        .description = if (description_at) |at| .{ .start = at, .len = typed.len } else null,
    } };
}

pub fn order(left: Match, left_name: []const u8, right: Match, right_name: []const u8) std.math.Order {
    const ranked = std.math.order(@backingInt(left.rank), @backingInt(right.rank));
    if (ranked != .eq) return ranked;
    const scored = std.math.order(right.score, left.score);
    return if (scored == .eq) std.mem.order(u8, left_name, right_name) else scored;
}

pub const max_prefix_bytes = 64;

pub const Prefix = struct {
    bytes: [max_prefix_bytes]u8 = undefined,
    len: u8 = 0,

    fn of(typed: []const u8) Prefix {
        var prefix: Prefix = .{ .len = @intCast(typed.len) };
        @memcpy(prefix.bytes[0..typed.len], typed);
        return prefix;
    }

    pub fn slice(self: *const Prefix) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Ask = struct {
    read: u64,
    prefix: Prefix,

    pub fn name(self: *const Ask) []const u8 {
        return self.prefix.slice();
    }
};

pub const Reads = struct {
    last: u64 = 0,
    pending: ?Ask = null,
    failed: ?Prefix = null,
    held: ?Held = null,

    pub const Held = struct {
        read: u64,
        prefix: Prefix,
        page: skill_suggestions.Page,

        fn covers(self: *const Held, typed: []const u8) bool {
            return std.mem.startsWith(u8, typed, self.prefix.slice()) and
                (typed.len == self.prefix.len or self.page.total == self.page.entries.len);
        }
    };

    fn covering(self: *const Reads, typed: []const u8) ?*const Held {
        const held = if (self.held) |*page| page else return null;
        return if (held.covers(typed)) held else null;
    }

    fn failedFor(self: *const Reads, typed: []const u8) bool {
        const failed = if (self.failed) |*prefix| prefix else return false;
        return std.mem.eql(u8, failed.slice(), typed);
    }

    pub fn waiting(self: *const Reads, draft: []const u8, caret: usize, context: slash_commands.Context) bool {
        const word = skillWordAt(draft, caret) orelse return false;
        const typed = word.name(draft);
        if (word.slash == 0) {
            const exact = slash_commands.conversation.nameOf(typed);
            if (exact) |name| if (!slash_commands.conversationArchiveEligible(name, context.archive_state)) return false;
        }
        return typed.len <= max_prefix_bytes and !self.failedFor(typed) and self.covering(typed) == null;
    }

    pub fn next(self: *Reads, typed: ?[]const u8, held: bool) ?Ask {
        if (held) return null;
        return self.ask(typed orelse return null);
    }

    pub const Ended = union(enum) {
        answered: skill_suggestions.Page,
        failed: struct { cancelled: bool = false, transport: bool = false, host_linked: bool = false },
    };

    pub const Settled = union(enum) {
        none,
        free: skill_suggestions.Page,
        host_lost,
    };

    pub fn accepted(self: *const Reads, asked: Ask) bool {
        const held = self.held orelse return false;
        return held.read == asked.read;
    }

    pub fn end(self: *Reads, asked: Ask, ended: Ended, typed: ?[]const u8) Settled {
        const read = asked.read;
        switch (ended) {
            .answered => |page| return if (self.answer(read, page, typed)) |unheld| .{ .free = unheld } else .none,
            .failed => |failed| {
                if (!failed.cancelled and failed.transport and failed.host_linked) {
                    self.retry(read);
                    return .host_lost;
                }
                self.fail(read);
                return .none;
            },
        }
    }

    fn ask(self: *Reads, typed: []const u8) ?Ask {
        if (typed.len > max_prefix_bytes or self.pending != null) return null;
        if (self.failedFor(typed) or self.covering(typed) != null) return null;
        self.last += 1;
        self.pending = .{ .read = self.last, .prefix = .of(typed) };
        return self.pending;
    }

    fn answer(self: *Reads, read: u64, page: skill_suggestions.Page, typed: ?[]const u8) ?skill_suggestions.Page {
        const pending = self.pending orelse return page;
        if (pending.read != read) return page;
        self.pending = null;
        self.failed = null;
        const now = typed orelse return page;
        const incoming: Held = .{ .read = read, .prefix = pending.prefix, .page = page };
        if (!incoming.covers(now)) return page;
        const replaced = if (self.held) |held| held.page else null;
        self.held = incoming;
        return replaced;
    }

    fn fail(self: *Reads, read: u64) void {
        const pending = self.pending orelse return;
        if (pending.read != read) return;
        self.failed = pending.prefix;
        self.pending = null;
    }

    fn retry(self: *Reads, read: u64) void {
        const pending = self.pending orelse return;
        if (pending.read == read) self.pending = null;
    }

    pub fn reset(self: *Reads) ?skill_suggestions.Page {
        const held = self.held;
        self.* = .{ .last = self.last };
        return if (held) |kept| kept.page else null;
    }

    pub fn knownWord(self: *const Reads, draft: []const u8, current: ?slash_commands.Shown) ?slash_commands.Span {
        if (current) |built| if (built.list.source_word) |word| {
            if (word.start == 0) return built.list.exactWord();
        };
        var rows: Rows = .{};
        const first = self.shown(&rows, draft, @min(1, draft.len), 0, .{}, null) orelse return null;
        const word = first.list.exactWord() orelse return null;
        return if (word.start == 0) word else null;
    }

    pub fn shown(self: *const Reads, rows: *Rows, draft: []const u8, caret: usize, revision: u64, context: slash_commands.Context, previous: ?slash_commands.Shown) ?slash_commands.Shown {
        const word = skillWordAt(draft, caret) orelse {
            var source = if (context.model) |model| std.hash.Wyhash.hash(0, model) else 0;
            if (context.provider) |provider| source = std.hash.Wyhash.hash(source, provider.slice());
            if (context.offered_efforts) |efforts| source = std.hash.Wyhash.hash(source, std.mem.asBytes(&efforts.bits.mask));
            if (context.effort) |effort| source = std.hash.Wyhash.hash(source, @tagName(effort));
            return slash_commands.Shown.nextOf(previous, revision, source, slash_commands.conversation.suggest(draft, context));
        };
        const typed = word.name(draft);
        if (word.slash == 0) {
            const exact = slash_commands.conversation.nameOf(typed);
            if (exact) |name| if (!slash_commands.conversationArchiveEligible(name, context.archive_state)) return null;
        }
        const held = self.covering(typed);
        const none: skill_suggestions.Page = .{};
        const page = if (held) |kept| &kept.page else &none;
        var source = ((if (held) |kept| kept.read else 0) << 32) | (@as(u32, @intCast(word.slash)) + 1);
        if (word.slash == 0) {
            source = std.hash.Wyhash.hash(source, if (context.archive_state) |state| @tagName(state) else "unavailable");
        }
        const commands = if (word.slash == 0) slash_commands.conversation.listedFor(context) else null;
        var listed = rows.list(typed, commands, page) orelse return null;
        listed.source_word = .{ .start = word.slash, .len = word.end - word.slash };
        return slash_commands.Shown.nextOf(previous, revision, source, listed);
    }
};

pub const Rows = struct {
    text: [slash_commands.List.capacity][1 + 64 + 1]u8 = undefined,

    pub fn list(self: *Rows, typed: []const u8, commands: ?slash_commands.List, page: *const skill_suggestions.Page) ?slash_commands.List {
        var rows: slash_commands.List = .{ .typed = typed, .column = if (commands) |listed| listed.column else null };
        for (std.enums.values(Rank)) |rank| {
            if (commands) |listed| {
                const first = rows.count;
                var scores: [slash_commands.List.capacity]i32 = undefined;
                for (listed.shown()) |entry| {
                    const matched = match(typed, entry.shown[1..], entry.description) orelse continue;
                    if (matched.rank != rank) continue;
                    if (rows.count == slash_commands.List.capacity) return rows;
                    var at = rows.count;
                    while (at > first and scores[at - 1] < matched.score) : (at -= 1) {
                        rows.entries[at] = rows.entries[at - 1];
                        scores[at] = scores[at - 1];
                    }
                    rows.entries[at] = entry;
                    rows.entries[at].matches = matched.spans;
                    scores[at] = matched.score;
                    rows.count += 1;
                }
                if (rank == .exact and rows.count > first and rows.exact == null) rows.exact = first;
            }
            if (rows.count == slash_commands.List.capacity) return rows;
            const Candidate = struct { entry: *const skill_suggestions.Entry, matched: Match };
            var selected: [slash_commands.List.capacity]Candidate = undefined;
            var count: usize = 0;
            const limit = slash_commands.List.capacity - rows.count;
            for (page.entries) |*entry| {
                if (commands != null and slash_commands.conversation.nameOf(entry.name) != null) continue;
                const matched = match(typed, entry.name, entry.description) orelse continue;
                if (matched.rank != rank) continue;
                var at: usize = 0;
                while (at < count and order(selected[at].matched, selected[at].entry.name, matched, entry.name) != .gt) : (at += 1) {}
                if (at == limit) continue;
                const next = @min(count + 1, limit);
                var move = next - 1;
                while (move > at) : (move -= 1) selected[move] = selected[move - 1];
                selected[at] = .{ .entry = entry, .matched = matched };
                count = next;
            }
            for (selected[0..count]) |candidate| {
                const entry = candidate.entry;
                const text = &self.text[rows.count];
                text[0] = '/';
                @memcpy(text[1..][0..entry.name.len], entry.name);
                text[1 + entry.name.len] = ' ';
                if (rank == .exact and rows.exact == null) rows.exact = rows.count;
                rows.entries[rows.count] = .{
                    .word = text[1 .. entry.name.len + 2],
                    .shown = text[0 .. entry.name.len + 1],
                    .description = entry.description,
                    .runs = false,
                    .matches = candidate.matched.spans,
                };
                rows.count += 1;
            }
        }
        return if (rows.count == 0) null else rows;
    }
};

pub const Replacement = struct { start: usize, end: usize, text: []const u8 };

pub fn complete(draft: []const u8, word: Word, entry: slash_commands.Entry) Replacement {
    const text = if (word.end == draft.len) entry.word else std.mem.trimEnd(u8, entry.word, " ");
    return .{ .start = word.slash + 1, .end = word.end, .text = text };
}

pub fn edit(draft: []const u8, caret: usize, shown: *const slash_commands.Shown) Replacement {
    if (skillWordAt(draft, caret)) |word| return complete(draft, word, shown.list.entries[shown.highlight]);
    return .{ .start = draft.len, .end = draft.len, .text = shown.completion() };
}

pub const Taken = union(enum) {
    run: Replacement,
    edit: Replacement,
};

pub fn enter(draft: []const u8, caret: usize, shown: *const slash_commands.Shown) Taken {
    const entry = shown.list.entries[shown.highlight];
    if (skillWordAt(draft, caret)) |word| {
        if (!entry.runs or word.end != draft.len) return .{ .edit = complete(draft, word, entry) };
        return .{ .run = .{ .start = word.slash + 1, .end = word.end, .text = std.mem.trimEnd(u8, entry.word, " ") } };
    }
    const taken = shown.list.enter(shown.highlight);
    if (taken.runs) return .{ .run = .{ .start = draft.len, .end = draft.len, .text = taken.rest } };
    return .{ .edit = edit(draft, caret, shown) };
}

fn expectWord(draft: []const u8, caret: usize, expected: ?[]const u8) !void {
    const word = atCaret(draft, caret);
    if (expected) |name| {
        try std.testing.expectEqualStrings(name, word.?.name(draft));
    } else try std.testing.expectEqual(@as(?Word, null), word);
}

test "skill completion finds the /word the caret is in by the Host's rule" {
    try expectWord("use /re on it", "use /re".len, "re");
    try expectWord("use /re on it", "use /r".len, "re");
    try expectWord("use /re on it", "use /".len, "re");
    try expectWord("hi /", 4, "");
    try expectWord("(/re", 4, "re");
    try expectWord("/st", 3, "st");
    try expectWord("a/re", 4, null);
    try expectWord("/tmp/x", 6, null);
    try expectWord("use /re/file", "use /re".len, null);
    try expectWord("use /re/file", "use /r".len, null);
    try expectWord("use /re_name", "use /re".len, null);
    try expectWord("use /re). ok", "use /re".len, "re");
    try expectWord("//c", 3, null);
    try expectWord("x /re", "x ".len, null);
    try expectWord("/Re", 3, null);
    try expectWord("", 0, null);
}

test "skill completion agrees with the Host on every name the Host binds" {
    const alphabet = "/a- (.x";
    var draft: [5]u8 = undefined;
    for (1..draft.len + 1) |len| {
        var counter: usize = 0;
        while (counter < std.math.pow(usize, alphabet.len, len)) : (counter += 1) {
            var rest = counter;
            for (draft[0..len]) |*byte| {
                byte.* = alphabet[rest % alphabet.len];
                rest /= alphabet.len;
            }
            const text = draft[0..len];
            var scanner: skill_reference.References = .{};
            for (text, 0..) |byte, index| if (scanner.feed(byte)) |name| try expectWord(text, index, name);
            if (scanner.finish()) |name| try expectWord(text, len, name);
        }
    }
}

test "skill completion lists matching page skills" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "recap", .description = "Summarise" },
        .{ .name = "review", .description = "Review a change" },
        .{ .name = "triage", .description = "Sort issues" },
    };
    const page: skill_suggestions.Page = .{ .entries = &entries, .revision = 3, .total = entries.len };
    var rows: Rows = .{};
    const mid = rows.list("re", null, &page).?;
    try std.testing.expectEqual(@as(usize, 2), mid.count);
    try std.testing.expectEqualStrings("/recap", mid.entries[0].shown);
    try std.testing.expectEqualStrings("recap ", mid.entries[0].word);
    try std.testing.expectEqualStrings("/review", mid.entries[1].shown);
    try std.testing.expectEqualStrings("Review a change", mid.entries[1].description);
    try std.testing.expect(!mid.entries[1].runs);
    try std.testing.expectEqual(@as(?slash_commands.List, null), rows.list("zz", null, &page));
}

test "skill completion bounds the ranked list, not its candidates" {
    var names: [slash_commands.List.capacity + 2][8]u8 = undefined;
    var entries: [names.len]skill_suggestions.Entry = undefined;
    for (&names, &entries, 0..) |*name, *entry, index| {
        name.* = "skill-00".*;
        name[6] = '0' + @as(u8, @intCast(index / 10));
        name[7] = '0' + @as(u8, @intCast(index % 10));
        entry.* = .{ .name = name, .description = "" };
    }
    entries[entries.len - 1].name = "skill";
    std.mem.reverse(skill_suggestions.Entry, entries[0 .. entries.len - 1]);
    const page: skill_suggestions.Page = .{ .entries = &entries, .total = entries.len };
    var rows: Rows = .{};
    const listed = rows.list("skill", null, &page).?;
    try std.testing.expectEqual(slash_commands.List.capacity, listed.count);
    try std.testing.expectEqualStrings("/skill", listed.entries[0].shown);
    try std.testing.expectEqualStrings("/skill-22", listed.entries[23].shown);
}

fn expectReplacement(expected: Replacement, actual: Replacement) !void {
    try std.testing.expectEqual(expected.start, actual.start);
    try std.testing.expectEqual(expected.end, actual.end);
    try std.testing.expectEqualStrings(expected.text, actual.text);
}

test "skill completion replaces the caret's name, spacing only at the draft's end" {
    const entry: slash_commands.Entry = .{ .word = "review ", .shown = "/review", .description = "", .runs = false };
    const middle = "use /re on it";
    const inner = complete(middle, atCaret(middle, "use /r".len).?, entry);
    try expectReplacement(.{ .start = "use /".len, .end = "use /re".len, .text = "review" }, inner);
    const last = "use /re";
    try expectReplacement(.{ .start = "use /".len, .end = last.len, .text = "review " }, complete(last, atCaret(last, last.len).?, entry));
}

fn markedBytes(buffer: []u8, text: []const u8, marked: fuzzy.Marked) []const u8 {
    var len: usize = 0;
    for (text, 0..) |byte, at| if (marked.isSet(at)) {
        buffer[len] = byte;
        len += 1;
    };
    return buffer[0..len];
}

test "a name matches by its letters in order, bolding each matched letter, and a description by the typed text" {
    const Case = struct { typed: []const u8, name: []const u8, description: []const u8 = "", rank: ?Rank, bold: []const u8 = "" };
    for ([_]Case{
        .{ .typed = "rt", .name = "reload-tools", .rank = .inside, .bold = "rt" },
        .{ .typed = "RelT", .name = "reload-tools", .rank = .inside, .bold = "relt" },
        .{ .typed = "rel", .name = "reload-tools", .rank = .prefix, .bold = "rel" },
        .{ .typed = "Help", .name = "help", .rank = .exact, .bold = "help" },
        .{ .typed = "rt", .name = "result", .rank = null },
        .{ .typed = "rt", .name = "result", .description = "Show a part", .rank = .description },
        .{ .typed = "-", .name = "reload-tools", .rank = null },
        .{ .typed = "-", .name = "help", .description = "a-b", .rank = .description },
    }) |case| {
        errdefer std.debug.print("typed={s} name={s}\n", .{ case.typed, case.name });
        const found = match(case.typed, case.name, case.description);
        try std.testing.expectEqual(case.rank, if (found) |hit| hit.rank else null);
        var shown_bytes: [65]u8 = undefined;
        const shown = std.fmt.bufPrint(&shown_bytes, "/{s}", .{case.name}) catch unreachable;
        var marks: [64]u8 = undefined;
        if (found) |hit| try std.testing.expectEqualStrings(case.bold, markedBytes(&marks, shown, hit.spans.name));
    }
}

test "within a rank, names whose letters run together on word starts come before names in alphabetical order" {
    const skills = [_]skill_suggestions.Entry{
        .{ .name = "t-o-o-l", .description = "Skill" },
        .{ .name = "z-tool", .description = "Skill" },
        .{ .name = "a-t-ool", .description = "Skill" },
    };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.answer(reads.ask("").?.read, testPage(&skills), "");
    const shown = reads.shown(&rows, "use /tool", "use /tool".len, 1, .{}, null).?.list;
    const expected = [_][]const u8{ "/z-tool", "/a-t-ool", "/t-o-o-l" };
    try std.testing.expectEqual(expected.len, shown.count);
    for (expected, shown.shown()) |name, entry| try std.testing.expectEqualStrings(name, entry.shown);
    try std.testing.expectEqual(std.math.Order.lt, order(match("tool", "z-tool", "").?, "z-tool", match("tool", "t-o-o-l", "").?, "t-o-o-l"));
}

test "a /word's list ranks exact, prefix, inside and description matches, commands first in each, and bolds the match" {
    const skills = [_]skill_suggestions.Entry{
        .{ .name = "triage", .description = "Ask for help sorting issues" },
        .{ .name = "review-help", .description = "Review a pull request" },
        .{ .name = "help-me", .description = "Pair on a task" },
        .{ .name = "help", .description = "Answer questions" },
        .{ .name = "model", .description = "A skill with help a command's name hides" },
        .{ .name = "renew", .description = "Renew a lease" },
        .{ .name = "news", .description = "Read the news" },
        .{ .name = "deploy", .description = "Ship it" },
    };
    const Row = struct { shown: []const u8, bold: []const u8, in_description: bool = false };
    const cases = [_]struct { draft: []const u8, rows: []const Row, known: ?[]const u8 = null }{
        .{ .draft = "/help", .known = "/help", .rows = &.{
            .{ .shown = "/help", .bold = "help" },
            .{ .shown = "/help-me", .bold = "help" },
            .{ .shown = "/review-help", .bold = "help" },
            .{ .shown = "/triage", .bold = "help", .in_description = true },
        } },
        .{ .draft = "/new", .known = "/new", .rows = &.{
            .{ .shown = "/new", .bold = "new" },
            .{ .shown = "/news", .bold = "new" },
            .{ .shown = "/renew", .bold = "new" },
            .{ .shown = "/clear", .bold = "new", .in_description = true },
            .{ .shown = "/setup", .bold = "new", .in_description = true },
        } },
        .{ .draft = "/ship", .rows = &.{.{ .shown = "/deploy", .bold = "Ship", .in_description = true }} },
        .{ .draft = "/model", .known = "/model", .rows = &.{.{ .shown = "/model", .bold = "model" }} },
        .{ .draft = "use /model", .rows = &.{.{ .shown = "/model", .bold = "model" }} },
        .{ .draft = "use /hel", .rows = &.{
            .{ .shown = "/help", .bold = "hel" },
            .{ .shown = "/help-me", .bold = "hel" },
            .{ .shown = "/review-help", .bold = "hel" },
            .{ .shown = "/model", .bold = "hel", .in_description = true },
            .{ .shown = "/triage", .bold = "hel", .in_description = true },
        } },
        .{ .draft = "/hel", .rows = &.{
            .{ .shown = "/help", .bold = "hel" },
            .{ .shown = "/help-me", .bold = "hel" },
            .{ .shown = "/review-help", .bold = "hel" },
            .{ .shown = "/triage", .bold = "hel", .in_description = true },
        } },
        .{ .draft = "/zzz", .rows = &.{} },
        .{ .draft = "use /zzz", .rows = &.{} },
    };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.answer(reads.ask("").?.read, testPage(&skills), "");
    for (cases) |case| {
        errdefer std.debug.print("draft={s}\n", .{case.draft});
        const shown = reads.shown(&rows, case.draft, case.draft.len, 1, .{}, null) orelse {
            try std.testing.expectEqual(@as(usize, 0), case.rows.len);
            try std.testing.expect(case.known == null);
            continue;
        };
        if (case.known) |known| {
            const span = reads.knownWord(case.draft, shown).?;
            try std.testing.expectEqualStrings(known, case.draft[span.start..][0..span.len]);
            try std.testing.expectEqualStrings(known, shown.list.entries[shown.list.exact.?].shown);
        } else try std.testing.expectEqual(@as(?slash_commands.Span, null), reads.knownWord(case.draft, shown));
        try std.testing.expectEqual(case.rows.len, shown.list.count);
        for (case.rows, shown.list.shown()) |expected, entry| {
            try std.testing.expectEqualStrings(expected.shown, entry.shown);
            var buffer: [64]u8 = undefined;
            const bold = if (expected.in_description) bold: {
                const span = entry.matches.description.?;
                break :bold entry.description[span.start..][0..span.len];
            } else markedBytes(&buffer, entry.shown, entry.matches.name);
            try std.testing.expectEqualStrings(expected.bold, bold);
        }
    }
    const Colour = struct { draft: []const u8, known: ?[]const u8 = null };
    for ([_]Colour{
        .{ .draft = "/new notes", .known = "/new" },
        .{ .draft = "/help notes", .known = "/help" },
        .{ .draft = "/unknown notes" },
        .{ .draft = "/hel notes" },
        .{ .draft = "/discard" },
        .{ .draft = "use /help" },
    }) |case| for (0..case.draft.len + 1) |caret| {
        const shown = reads.shown(&rows, case.draft, caret, 1, .{}, null);
        if (case.known) |known| {
            const span = reads.knownWord(case.draft, shown).?;
            try std.testing.expectEqualStrings(known, case.draft[span.start..][0..span.len]);
        } else try std.testing.expectEqual(@as(?slash_commands.Span, null), reads.knownWord(case.draft, shown));
    };
}

test "skills do not replace a command argument or invent an argument list" {
    var reads: Reads = .{};
    var rows: Rows = .{};
    for ([_][]const u8{ "/reload-skills ", "/recover " }) |draft| {
        try std.testing.expect(reads.shown(&rows, draft, draft.len, 5, .{}, null) == null);
    }
}

test "leading skill collisions use the complete grammar including hidden commands" {
    const names = [_][]const u8{ "archive", "clear", "copy", "discard", "effort", "model", "new", "pin", "recover", "reload-skills", "reload-tools", "rename", "requests", "result", "setup", "unarchive", "unpin" };
    var entries: [names.len]skill_suggestions.Entry = undefined;
    for (names, &entries) |name, *entry| entry.* = .{ .name = name, .description = "Colliding skill" };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.answer(reads.ask("").?.read, testPage(&entries), "");
    for (names) |name| {
        try std.testing.expect(slash_commands.conversation.nameOf(name) != null);
        for (0..name.len + 1) |length| {
            var buffer: [80]u8 = undefined;
            const draft = try std.fmt.bufPrint(&buffer, "/{s}", .{name[0..length]});
            const shown = reads.shown(&rows, draft, draft.len, 1, .{}, null);
            var expected: usize = 0;
            for (slash_commands.conversation.listedFor(.{ .archive_state = null }).shown()) |command| {
                if (match(name[0..length], command.shown[1..], command.description) != null) expected += 1;
            }
            try std.testing.expectEqual(expected, if (shown) |found| found.list.count else 0);
            if (shown) |found| for (found.list.shown()) |entry| {
                try std.testing.expect(!std.mem.eql(u8, entry.description, "Colliding skill"));
            };
        }
        var buffer: [80]u8 = undefined;
        const inline_draft = try std.fmt.bufPrint(&buffer, "use /{s}", .{name});
        const inline_rows = reads.shown(&rows, inline_draft, inline_draft.len, 1, .{}, null).?.list;
        try std.testing.expectEqualStrings(name, inline_rows.entries[0].shown[1..]);
        for (inline_rows.shown()) |entry| {
            try std.testing.expectEqualStrings("Colliding skill", entry.description);
            try std.testing.expect(!entry.runs);
        }
    }
    const lookalikes = [_]skill_suggestions.Entry{
        .{ .name = "discarded", .description = "Skill" },
        .{ .name = "recovering", .description = "Skill" },
        .{ .name = "model-extra", .description = "Skill" },
    };
    _ = reads.reset();
    _ = reads.answer(reads.ask("").?.read, testPage(&lookalikes), "");
    for (lookalikes) |skill| {
        try std.testing.expect(slash_commands.conversation.nameOf(skill.name) == null);
        var buffer: [80]u8 = undefined;
        const draft = try std.fmt.bufPrint(&buffer, "/{s}", .{skill.name});
        const shown = reads.shown(&rows, draft, draft.len, 1, .{}, null).?.list;
        try std.testing.expectEqual(@as(usize, 1), shown.count);
        try std.testing.expectEqualStrings("Skill", shown.entries[0].description);
        try std.testing.expect(slash_commands.conversation.parse(draft) == .unknown);
    }
}

test "chat table lists visible commands with substantive descriptions plus every loaded skill" {
    try std.testing.expect(!@hasDecl(slash_commands, "overview"));
    const names = [_][]const u8{ "clear", "copy", "effort", "mcp", "model", "new", "pin", "reload-skills", "reload-tools", "rename", "requests", "result", "setup", "unarchive", "unpin" };
    const descriptions = [_][]const u8{ "start a new chat", "copy the last answer", "", "manage MCP servers", "", "start a new chat", "", "", "", "", "recover a lost request", "show a saved answer", "defaults for new chats", "restore this chat", "" };
    var skill_names: [skill_suggestions.capacity][16]u8 = undefined;
    var entries: [skill_suggestions.capacity]skill_suggestions.Entry = undefined;
    for (&entries, &skill_names, 0..) |*entry, *name, index| entry.* = .{
        .name = try std.fmt.bufPrint(name, "skill-{d:0>2}", .{index}),
        .description = "A loaded skill",
    };
    for (0..entries.len + 1) |count| {
        var reads: Reads = .{};
        var rows: Rows = .{};
        _ = reads.ask("").?;
        _ = reads.answer(1, testPage(entries[0..count]), "");
        const listed = reads.shown(&rows, "/", 1, 1, .{ .archive_state = .archived }, null).?.list;
        try std.testing.expectEqual(names.len + count, listed.count);
        for (names, descriptions, listed.shown()[0..names.len]) |name, description, entry| {
            try std.testing.expectEqualStrings(name, entry.shown[1..]);
            try std.testing.expectEqualStrings(description, entry.description);
        }
        for (entries[0..count], listed.shown()[names.len..]) |skill, entry| {
            try std.testing.expectEqualStrings(skill.name, std.mem.trimEnd(u8, entry.word, " "));
            try std.testing.expect(!entry.runs);
        }
    }
    inline for (.{ "/discard", "/recover", "/configurex", "/status", "/configure" }) |name| {
        const list = slash_commands.conversation.suggest(name, .{}).?;
        try std.testing.expectEqual(@as(usize, 0), list.count);
    }
    try std.testing.expect(slash_commands.conversation.parse("/configurex") == .unknown);
    inline for (.{ "/new", "/clear", "/model" }) |name| {
        try std.testing.expect(slash_commands.conversation.parse(name) == .command);
        try std.testing.expect(slash_commands.conversation.parse(name ++ " foo") == .misused);
    }
}

test "a caret moved to another /word is another list, which no key takes until drawn" {
    const entries = [_]skill_suggestions.Entry{ .{ .name = "recap", .description = "" }, .{ .name = "review", .description = "" } };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.ask("re").?;
    _ = reads.answer(1, testPage(&entries), "re");
    const draft = "a /re b /re";
    var first = reads.shown(&rows, draft, "a /re".len, 7, .{}, null).?;
    first.highlight = 1;
    first.drew(true);
    const second = reads.shown(&rows, draft, draft.len, 7, .{}, first).?;
    try std.testing.expectEqual(@as(usize, 0), second.highlight);
    try std.testing.expectEqual(.hidden, second.seen);
    const again = reads.shown(&rows, draft, "a /re".len, 7, .{}, first).?;
    try std.testing.expectEqual(@as(usize, 1), again.highlight);
}

test "Tab or Enter on a row replaces the caret's name, or adds a later word's rest at the end" {
    const entries = [_]skill_suggestions.Entry{ .{ .name = "recap", .description = "" }, .{ .name = "review", .description = "" } };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.ask("re").?;
    _ = reads.answer(1, testPage(&entries), "re");
    const draft = "use /re on it";
    var shown = reads.shown(&rows, draft, "use /r".len, 1, .{}, null).?;
    shown.highlight = 1;
    try expectReplacement(.{ .start = "use /".len, .end = "use /re".len, .text = "review" }, edit(draft, "use /r".len, &shown));
    const command = "/rel";
    const listed = reads.shown(&rows, command, command.len, 2, .{}, null).?;
    try expectReplacement(.{ .start = 1, .end = command.len, .text = "reload-skills" }, edit(command, command.len, &listed));
}

test "every list row matches the word the list was built for, at every caret of every draft" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "archx", .description = "Skill" },
        .{ .name = "review", .description = "Skill" },
        .{ .name = "effort", .description = "Colliding skill" },
    };
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.answer(reads.ask("").?.read, testPage(&entries), "");
    const drafts = [_][]const u8{ "/", "/-", "/arch", "/arch.foo", "/arch foo", "/archive", "/archive now", "/effort hi", "/effort /re", "/review this", "use /re now", "//arch", "/re/view", "/copy code" };
    for (drafts) |draft| {
        for (0..draft.len + 1) |caret| {
            var shown = reads.shown(&rows, draft, caret, 1, .{ .model = "gpt-5.5" }, null) orelse continue;
            for (0..shown.list.count) |row| {
                shown.highlight = row;
                const entry = shown.list.entries[row];
                var marks: [64]u8 = undefined;
                if (entry.matches.name.count() != 0) {
                    try std.testing.expect(std.ascii.eqlIgnoreCase(shown.list.typed, markedBytes(&marks, entry.shown, entry.matches.name)));
                } else if (entry.matches.description) |span| {
                    try std.testing.expect(std.ascii.eqlIgnoreCase(shown.list.typed, entry.description[span.start..][0..span.len]));
                } else try std.testing.expect(std.mem.startsWith(u8, entry.word, shown.list.typed));
                var buffer: [96]u8 = undefined;
                const after = switch (enter(draft, caret, &shown)) {
                    .run, .edit => |change| try std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ draft[0..change.start], change.text, draft[change.end..] }),
                };
                switch (enter(draft, caret, &shown)) {
                    .run => {
                        try std.testing.expect(entry.runs);
                        try std.testing.expectEqual(slash_commands.conversation.Draft.command, slash_commands.conversation.draftOf(after));
                        try std.testing.expect(std.mem.endsWith(u8, after, std.mem.trimEnd(u8, entry.word, " ")));
                    },
                    .edit => try std.testing.expect(std.mem.indexOf(u8, after, std.mem.trimEnd(u8, entry.word, " ")) != null),
                }
            }
        }
    }
}

test "a list stays the drawn one only while its rows are the same, across every caret move and preview" {
    const entries = [_]skill_suggestions.Entry{
        .{ .name = "review", .description = "Skill" },
        .{ .name = "setup-report", .description = "Skill" },
    };
    const Preview = enum { absent, pending, failed, held };
    const drafts = [_][]const u8{ "/setup --permission-mode b", "/setup ", "/copy c", "/effort hi", "/re", "/review this /re", "use /re and /se", "/se /se", "/arch.foo" };
    for (std.enums.values(Preview)) |preview| {
        var reads: Reads = .{};
        var rows: Rows = .{};
        var other: Rows = .{};
        switch (preview) {
            .absent => {},
            .pending => _ = reads.ask("").?,
            .failed => reads.fail(reads.ask("").?.read),
            .held => _ = reads.answer(reads.ask("").?.read, testPage(&entries), ""),
        }
        for (drafts) |draft| {
            for (0..draft.len + 1) |from| {
                var drawn = reads.shown(&rows, draft, from, 1, .{ .model = "gpt-5.5" }, null) orelse continue;
                drawn.drew(true);
                for (0..draft.len + 1) |to| {
                    const next = reads.shown(&other, draft, to, 1, .{ .model = "gpt-5.5" }, drawn) orelse continue;
                    if (next.seen != .drawn) continue;
                    try std.testing.expectEqual(drawn.source, next.source);
                    try std.testing.expectEqualStrings(drawn.list.typed, next.list.typed);
                    try std.testing.expectEqual(drawn.list.count, next.list.count);
                    for (drawn.list.shown(), next.list.shown()) |before, after| {
                        try std.testing.expectEqualStrings(before.word, after.word);
                        try std.testing.expectEqual(before.runs, after.runs);
                    }
                    try std.testing.expectEqualDeep(enter(draft, from, &drawn), enter(draft, to, &next));
                }
            }
        }
    }
}

test "SUI-24 archive completion refreshes before accepting and preserves replacement boundaries" {
    const ArchiveState = @import("session_archive.zig").State;
    const entries = [_]skill_suggestions.Entry{.{ .name = "archx", .description = "Archive and unarchive notes" }};
    var reads: Reads = .{};
    var rows: Rows = .{};
    _ = reads.answer(reads.ask("").?.read, testPage(&entries), "");

    const cases = [_]struct { state: ?ArchiveState, words: []const []const u8 }{
        .{ .state = null, .words = &.{"/archx"} },
        .{ .state = .active, .words = &.{ "/archive", "/archx" } },
        .{ .state = .archiving, .words = &.{"/archx"} },
        .{ .state = .archived, .words = &.{ "/archx", "/unarchive" } },
        .{ .state = .active, .words = &.{ "/archive", "/archx" } },
    };
    var previous: ?slash_commands.Shown = null;
    for (cases) |case| {
        var shown = reads.shown(&rows, "/arch", 5, 1, .{ .archive_state = case.state }, previous).?;
        try std.testing.expectEqual(.hidden, shown.seen);
        try std.testing.expectEqual(case.words.len, shown.list.count);
        for (case.words, shown.list.shown(), 0..) |word, entry, index| {
            try std.testing.expectEqualStrings(word, entry.shown);
            shown.highlight = index;
            if (std.mem.eql(u8, word, "/archx")) {
                try expectReplacement(.{ .start = 1, .end = 5, .text = "archx " }, enter("/arch", 5, &shown).edit);
            } else {
                try expectReplacement(.{ .start = 1, .end = 5, .text = word[1..] }, enter("/arch", 5, &shown).run);
            }
        }
        shown.drew(true);
        previous = shown;
    }

    const unavailable = [_]struct { state: ?ArchiveState, draft: []const u8 }{
        .{ .state = null, .draft = "/archive" },
        .{ .state = null, .draft = "/unarchive" },
        .{ .state = .archiving, .draft = "/archive" },
        .{ .state = .archiving, .draft = "/unarchive" },
        .{ .state = .archived, .draft = "/archive" },
        .{ .state = .active, .draft = "/unarchive" },
    };
    for (unavailable) |case| {
        try std.testing.expect(reads.shown(&rows, case.draft, case.draft.len, 2, .{ .archive_state = case.state }, null) == null);
    }

    for ([_]struct { state: ArchiveState, exact: []const u8 }{
        .{ .state = .active, .exact = "/archive" },
        .{ .state = .archived, .exact = "/unarchive" },
    }) |case| {
        const shown = reads.shown(&rows, case.exact, case.exact.len, 3, .{ .archive_state = case.state }, null).?;
        try std.testing.expectEqualStrings(case.exact, shown.list.shown()[0].shown);
        try std.testing.expectEqualStrings("/archx", shown.list.shown()[1].shown);
    }

    for ([_][]const u8{ "/arch this change", "/arch.foo" }) |draft| {
        var shown = reads.shown(&rows, draft, 5, 1, .{ .archive_state = .active }, null).?;
        try std.testing.expectEqual(@as(usize, 2), shown.list.count);
        try expectReplacement(.{ .start = 1, .end = 5, .text = "archive" }, enter(draft, 5, &shown).edit);
        shown.highlight = 1;
        try expectReplacement(.{ .start = 1, .end = 5, .text = "archx" }, enter(draft, 5, &shown).edit);
    }
    const copy = reads.shown(&rows, "/copy c", 7, 1, .{}, null).?;
    try expectReplacement(.{ .start = 7, .end = 7, .text = "ode" }, enter("/copy c", 7, &copy).run);
}

fn testPage(entries: []const skill_suggestions.Entry) skill_suggestions.Page {
    return .{ .entries = entries, .total = entries.len };
}

test "skill ranking is identical for fresh and reused complete or truncated previews" {
    const Entry = skill_suggestions.Entry;
    const prior = [_]Entry{
        .{ .name = "re-review", .description = "Prefix becomes a name substring" },
        .{ .name = "recap", .description = "Review captured notes" },
        .{ .name = "rev", .description = "Prefix becomes exact" },
        .{ .name = "reverie", .description = "Prefix stays prefix" },
        .{ .name = "a-review", .description = "First lexical substring" },
        .{ .name = "b-review", .description = "Second lexical substring" },
        .{ .name = "z-task", .description = "Review issues" },
    };
    const narrowed = [_]Entry{ prior[2], prior[3], prior[4], prior[5], prior[0], prior[1], prior[6] };
    const old_names = [_][]const u8{ "re-review", "recap", "rev", "reverie", "a-review", "b-review", "z-task" };
    const new_names = [_][]const u8{ "rev", "reverie", "a-review", "b-review", "re-review", "recap", "z-task" };
    const Check = struct {
        fn lists(names: []const []const u8, catalog: []const Entry, draft: []const u8, fresh: slash_commands.Shown, cached: slash_commands.Shown) !void {
            try std.testing.expectEqual(names.len, fresh.list.count);
            try std.testing.expectEqual(names.len, cached.list.count);
            try std.testing.expectEqual(fresh.list.exact, cached.list.exact);
            try std.testing.expectEqualDeep(fresh.list.source_word, cached.list.source_word);
            for (names, fresh.list.shown(), cached.list.shown(), 0..) |name, direct, reused, index| {
                try std.testing.expectEqualStrings(name, direct.shown[1..]);
                try std.testing.expectEqualStrings(name, reused.shown[1..]);
                try std.testing.expectEqualStrings(name, std.mem.trimEnd(u8, reused.word, " "));
                try std.testing.expectEqualStrings(direct.word, reused.word);
                const description = for (catalog) |entry| {
                    if (std.mem.eql(u8, name, entry.name)) break entry.description;
                } else return error.TestUnexpectedResult;
                try std.testing.expectEqualStrings(description, reused.description);
                try std.testing.expectEqualStrings(direct.description, reused.description);
                try std.testing.expectEqualDeep(direct.matches, reused.matches);
                try std.testing.expectEqual(direct.runs, reused.runs);
                var fresh_pick = fresh;
                var cached_pick = cached;
                fresh_pick.highlight = index;
                cached_pick.highlight = index;
                try expectReplacement(enter(draft, draft.len, &fresh_pick).edit, enter(draft, draft.len, &cached_pick).edit);
            }
        }
    };
    const Case = struct { from: []const u8, query: []const u8, page: []const Entry, names: []const []const u8 };
    const cases = [_]Case{
        .{ .from = "re", .query = "re", .page = &prior, .names = &old_names },
        .{ .from = "r", .query = "re", .page = &prior, .names = &old_names },
        .{ .from = "re", .query = "rev", .page = &narrowed, .names = &new_names },
    };
    for (cases) |case| for ([_]bool{ true, false }) |complete_page| {
        for (0..prior.len) |rotation| for ([_]bool{ false, true }) |reverse| {
            errdefer std.debug.print("from={s} query={s} complete={} rotation={} reverse={}\n", .{ case.from, case.query, complete_page, rotation, reverse });
            var incoming: [prior.len]Entry = undefined;
            for (&incoming, 0..) |*entry, index| {
                const source = (rotation + index) % prior.len;
                entry.* = prior[if (reverse) prior.len - 1 - source else source];
            }
            var cached: Reads = .{};
            var cached_rows: Rows = .{};
            const read = cached.ask(case.from).?.read;
            _ = cached.answer(read, .{ .entries = &incoming, .total = incoming.len + @intFromBool(!complete_page) }, case.from);
            const next = cached.ask(case.query);
            const needs_read = !complete_page and !std.mem.eql(u8, case.from, case.query);
            try std.testing.expectEqual(needs_read, next != null);
            var fresh: Reads = .{};
            var fresh_rows: Rows = .{};
            _ = fresh.answer(fresh.ask(case.query).?.read, testPage(case.page), case.query);
            var text: [80]u8 = undefined;
            const draft = try std.fmt.bufPrint(&text, "use /{s}", .{case.query});
            const direct = fresh.shown(&fresh_rows, draft, draft.len, 1, .{}, null).?;
            try std.testing.expectEqual(needs_read, cached.waiting(draft, draft.len, .{}));
            const reused = cached.shown(&cached_rows, draft, draft.len, 1, .{}, null);
            if (needs_read) {
                try std.testing.expect(reused == null);
            } else try Check.lists(case.names, &prior, draft, direct, reused.?);
            if (next) |pending| {
                try std.testing.expect(cached.answer(pending.read, testPage(case.page), case.query) != null);
                const replaced = cached.shown(&cached_rows, draft, draft.len, 1, .{}, null).?;
                try Check.lists(case.names, &prior, draft, direct, replaced);
                try std.testing.expect(cached.ask(case.query) == null);
            }
        };
    };
    const short = [_]Entry{ prior[0], prior[4] };
    const full = [_]Entry{ prior[2], prior[4], prior[0] };
    var cached: Reads = .{};
    var cached_rows: Rows = .{};
    _ = cached.answer(cached.ask("re").?.read, .{ .entries = &short, .total = 3 }, "re");
    try std.testing.expect(cached.ask("re") == null);
    const next = cached.ask("rev").?;
    const draft = "use /rev";
    try std.testing.expect(cached.shown(&cached_rows, draft, draft.len, 1, .{}, null) == null);
    _ = cached.answer(next.read, testPage(&full), "rev");
    var fresh: Reads = .{};
    var fresh_rows: Rows = .{};
    _ = fresh.answer(fresh.ask("rev").?.read, testPage(&full), "rev");
    try Check.lists(&.{ "rev", "a-review", "re-review" }, &prior, draft, fresh.shown(&fresh_rows, draft, draft.len, 1, .{}, null).?, cached.shown(&cached_rows, draft, draft.len, 1, .{}, null).?);
}

test "skill reads ask once per name, one at a time, and not while the held page answers" {
    const entries = [_]skill_suggestions.Entry{ .{ .name = "recap", .description = "Summarise" }, .{ .name = "review", .description = "Review a change" } };
    var reads: Reads = .{};
    const first = reads.ask("re").?;
    try std.testing.expectEqual(@as(u64, 1), first.read);
    try std.testing.expectEqualStrings("re", first.prefix.slice());
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("rev"));
    try std.testing.expectEqual(@as(?skill_suggestions.Page, null), reads.answer(1, testPage(&entries), "rev"));
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("rev"));
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("re"));
    try std.testing.expectEqual(@as(u64, 2), reads.ask("r").?.read);
    const replaced = reads.answer(2, .{ .entries = entries[0..1], .total = 30 }, "r").?;
    try std.testing.expectEqual(@as(usize, 2), replaced.entries.len);
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("r"));
    try std.testing.expectEqual(@as(u64, 3), reads.ask("rev").?.read);
    var fresh: Reads = .{};
    try std.testing.expectEqual(@as(?Ask, null), fresh.ask(&@as([max_prefix_bytes + 1]u8, @splat('a'))));
    try std.testing.expect(fresh.ask(&@as([max_prefix_bytes]u8, @splat('a'))) != null);
}

test "skill reads drop an answer the word moved past, or one a reset left behind" {
    const entries = [_]skill_suggestions.Entry{.{ .name = "review", .description = "" }};
    var reads: Reads = .{};
    _ = reads.ask("re").?;
    const moved = reads.answer(1, testPage(&entries), "x").?;
    try std.testing.expectEqual(@as(usize, 1), moved.entries.len);
    try std.testing.expectEqual(@as(?Reads.Held, null), reads.held);
    try std.testing.expectEqual(@as(u64, 2), reads.ask("x").?.read);
    try std.testing.expect(reads.answer(2, testPage(&entries), null) != null);
    _ = reads.ask("re").?;
    try std.testing.expectEqual(@as(?skill_suggestions.Page, null), reads.reset());
    try std.testing.expectEqual(@as(u64, 4), reads.ask("re").?.read);
    try std.testing.expect(reads.answer(3, testPage(&entries), "re") != null);
    try std.testing.expectEqual(@as(?Reads.Held, null), reads.held);
    try std.testing.expectEqual(@as(?skill_suggestions.Page, null), reads.answer(4, testPage(&entries), "re"));
    const broader = reads.ask("r").?;
    try std.testing.expect(reads.answer(broader.read, .{ .entries = &entries, .total = 2 }, "re") != null);
    try std.testing.expect(reads.ask("re") == null);
    try std.testing.expectEqual(@as(usize, 1), reads.reset().?.entries.len);
}

test "a refreshed effort offer invalidates the drawn choice even with an unchanged draft" {
    const reads: Reads = .{};
    var rows: Rows = .{};
    const draft = "/effort ";
    try std.testing.expect(slash_commands.needsEfforts(draft));
    try std.testing.expect(!slash_commands.needsEfforts("/setup --reasoning-effort "));
    var context: slash_commands.Context = .{ .model = "shared", .offered_efforts = .init(.{ .low = true }) };
    var first = reads.shown(&rows, draft, draft.len, 1, context, null).?;
    try std.testing.expectEqualStrings("low", first.list.shown()[0].word);
    first.drew(true);
    try std.testing.expectEqual(.drawn, reads.shown(&rows, draft, draft.len, 1, context, first).?.seen);
    context.offered_efforts = .init(.{ .high = true });
    const next = reads.shown(&rows, draft, draft.len, 1, context, first).?;
    try std.testing.expectEqual(.hidden, next.seen);
    try std.testing.expectEqualStrings("high", next.list.shown()[0].word);
}

test "a failed skill read is not asked again for the same name" {
    var reads: Reads = .{};
    _ = reads.ask("re").?;
    reads.fail(1);
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("re"));
    try std.testing.expectEqual(@as(u64, 2), reads.ask("rev").?.read);
    reads.fail(1);
    try std.testing.expectEqual(@as(?Ask, null), reads.ask("rev"));
}

test "skill rows are the held page's, numbered by the read that made them" {
    const entries = [_]skill_suggestions.Entry{ .{ .name = "recap", .description = "Summarise" }, .{ .name = "review", .description = "Review a change" } };
    var reads: Reads = .{};
    var rows: Rows = .{};
    const draft = "use /re";
    try std.testing.expectEqual(@as(?slash_commands.Shown, null), reads.shown(&rows, draft, draft.len, 1, .{}, null));
    _ = reads.ask("re").?;
    _ = reads.answer(1, testPage(&entries), "re");
    const shown = reads.shown(&rows, draft, draft.len, 1, .{}, null).?;
    try std.testing.expectEqual(@as(usize, 2), shown.list.count);
    try std.testing.expect(shown.source != 0);
    try std.testing.expectEqual(.hidden, shown.seen);
    try std.testing.expectEqualStrings("/review", shown.list.entries[1].shown);
    try std.testing.expectEqual(@as(?slash_commands.Shown, null), reads.shown(&rows, "use it", 3, 2, .{}, null));
    const start = reads.shown(&rows, "/rel", 4, 3, .{}, null).?;
    try std.testing.expectEqual(@as(usize, 2), start.list.count);
    try std.testing.expectEqualStrings("/reload-skills", start.list.entries[0].shown);
    try std.testing.expectEqualStrings("/reload-tools", start.list.entries[1].shown);
    try std.testing.expect(start.source != 0);
}

test "a transport-interrupted skills read is retryable without discarding the held page" {
    for ([_]bool{ false, true }) |stale| {
        var reads: Reads = .{};
        const old = reads.ask("old").?;
        try std.testing.expect(reads.answer(old.read, .{}, "old") == null);
        const pending = reads.ask("re").?;
        reads.retry(if (stale) old.read else pending.read);
        try std.testing.expectEqual(stale, reads.pending != null);
        try std.testing.expectEqual(old.read, reads.held.?.read);
        try std.testing.expect(reads.failed == null);
        if (stale) reads.retry(pending.read);
        const next = reads.ask("re").?;
        try std.testing.expect(next.read > pending.read);
        reads.fail(next.read);
        try std.testing.expect(reads.ask("re") == null);
    }
}

test "a skill read that ends retries only when the Host's line dropped under it, and no read starts while the chat is held" {
    for ([_]bool{ false, true }) |cancelled| for ([_]bool{ false, true }) |transport| for ([_]bool{ false, true }) |host_linked| {
        errdefer std.debug.print("cancelled={} transport={} linked={}\n", .{ cancelled, transport, host_linked });
        var reads: Reads = .{};
        const first = reads.next("re", false).?;
        const lost = !cancelled and transport and host_linked;
        const settled = reads.end(first, .{ .failed = .{ .cancelled = cancelled, .transport = transport, .host_linked = host_linked } }, "re");
        try std.testing.expectEqual(lost, settled == .host_lost);
        try std.testing.expectEqual(!lost, settled == .none);
        try std.testing.expectEqual(lost, reads.next("re", false) != null);
        try std.testing.expect(reads.failed == null or !lost);
    };
    var reads: Reads = .{};
    try std.testing.expectEqual(@as(?Ask, null), reads.next("re", true));
    try std.testing.expectEqual(@as(?Ask, null), reads.next(null, false));
    const asked = reads.next("re", false).?;
    try std.testing.expect(reads.end(asked, .{ .answered = .{} }, "re") == .none);
    const broader = reads.next("r", false).?;
    try std.testing.expect(reads.end(broader, .{ .answered = .{} }, "r") == .free);
}
