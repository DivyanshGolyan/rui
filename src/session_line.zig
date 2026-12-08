const std = @import("std");
const TerminalText = @import("TerminalText.zig");
const Bounded = @import("bounded.zig").Bounded;
const utf8_validation = @import("utf8_validation.zig");
const first_line = @import("first_line.zig");
const model_capability = @import("model_capability.zig");
const unicode = @import("terminal_unicode");
const gwidth = @import("terminal_width");
const protocol = @import("protocol.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const model_catalog = @import("model_catalog.zig");
const content_value = @import("content_value.zig");

pub const Method = gwidth.Method;
pub const ReasoningEffort = model_capability.ReasoningEffort;

pub const max_line_bytes = first_line.max_line_bytes;

pub const separator = " · ";
pub const ellipsis = first_line.ellipsis;
pub const stop_hint = "ctrl+x stop";

pub const Name = struct { text: []const u8, hint: bool };

pub fn name(label: ?[]const u8, line: ?[]const u8, reference: []const u8) Name {
    if (label) |text| return .{ .text = text, .hint = false };
    if (line) |text| if (text.len != 0) return .{ .text = text, .hint = true };
    return .{ .text = reference, .hint = true };
}

pub const firstLine = first_line.firstLine;
pub const cut = first_line.cut;

pub fn plain(comptime limit: usize, bytes: []const u8) Bounded(limit) {
    var value: Bounded(limit) = .{ .len = 0 };
    var text: TerminalText = .{ .mode = .multiline };
    var room: usize = 0;
    for (bytes, 1..) |byte, count| {
        var storage: [32]u8 = undefined;
        var piece = std.Io.Writer.fixed(&storage);
        text.feed(&piece, &.{byte}) catch unreachable;
        if (count == bytes.len) text.finish(&piece) catch unreachable;
        const shown = piece.buffered();
        if (value.len + shown.len > limit) {
            value.len = room;
            @memcpy(value.bytes[room..][0..ellipsis.len], ellipsis);
            value.len += ellipsis.len;
            return value;
        }
        for (shown, value.bytes[value.len..][0..shown.len]) |from, *to| to.* = if (from == '\n' or from == '\t') ' ' else from;
        value.len += shown.len;
        if (value.len + ellipsis.len <= limit) room = value.len;
    }
    return value;
}

pub const Context = struct {
    estimate: u64,
    trigger: u64,

    pub const footer_bytes = "100% context left".len;

    pub fn of(estimate: ?u64, trigger: ?u64) ?Context {
        const tokens = estimate orelse return null;
        const limit = trigger orelse return null;
        if (limit == 0) return null;
        return .{ .estimate = tokens, .trigger = limit };
    }

    pub fn left(self: Context) u8 {
        const remaining: u128 = self.trigger - @min(self.estimate, self.trigger);
        return @intCast((remaining * 100 + self.trigger - 1) / self.trigger);
    }

    pub fn footerWords(self: Context, buffer: *[footer_bytes]u8) ?[]const u8 {
        const percent = self.left();
        if (percent > 50) return null;
        return std.fmt.bufPrint(buffer, "{d}% context left", .{percent}) catch unreachable;
    }

    pub fn atLeft(percent: u8) Context {
        comptime std.debug.assert(@import("builtin").is_test);
        std.debug.assert(percent <= 100);
        return .{ .estimate = 100 - percent, .trigger = 100 };
    }
};

pub const Facts = struct {
    connection: ?[]const u8 = null,
    choose_connection: bool = false,
    choose_settings: bool = true,
    show_default_effort: bool = false,
    model: []const u8,
    folder: ?[]const u8 = null,
    home: []const u8 = "",
    effort: ?ReasoningEffort = null,
    context: ?Context = null,
    /// Running background Actions; the bottom edge counts them.
    background: u64 = 0,
};

fn draftFacts(draft: Line.Draft, at: Line.Footer) Facts {
    const ready = draft.pending or draft.ready;
    const names = namesConnection(at.served, draft.connection.*);
    const capability = model_catalog.find(model_catalog.shipped, draft.model);
    return .{
        .connection = if (names) draft.connection.slice() else null,
        .choose_connection = names and !draft.pending,
        .choose_settings = !draft.pending,
        .model = if (draft.model.len == 0) "Choose model" else draft.model,
        .effort = draft.shownEffort(),
        .show_default_effort = ready and (capability == null or capability.?.efforts.count() != 0),
        .folder = draft.folder,
        .home = at.home,
    };
}

/// Whether the footer names a connection: more than one is served, or the served ones leave it out.
fn namesConnection(served: *const connection_names.NameSet, provider: connection.Name) bool {
    return served.len > 1 or (served.len != 0 and !served.contains(provider));
}

pub const max_name_bytes = max_line_bytes;

pub const max_effort_bytes = blk: {
    var longest = 0;
    for (std.meta.fieldNames(ReasoningEffort)) |tag| longest = @max(longest, tag.len);
    break :blk longest;
};

pub fn cells(bytes: []const u8, method: Method) usize {
    return gwidth.gwidth(bytes, method);
}

pub fn fit(bytes: []const u8, limit: usize, method: Method) struct { len: usize, cells: usize } {
    var used: usize = 0;
    var end: usize = 0;
    var clusters = unicode.graphemeIterator(bytes);
    while (clusters.next()) |cluster| {
        const taken = cells(cluster.bytes(bytes), method);
        if (used + taken > limit) break;
        used += taken;
        end = cluster.start + cluster.len;
    }
    return .{ .len = end, .cells = used };
}

pub const Moment = struct { revision: u64, end: u64 };

/// What the chat's line shows about its Session, as the last current read found it. Before any
/// read it holds only the route a new chat was created with.
pub const Line = struct {
    comptime {
        std.debug.assert(@max(protocol.max_label_bytes, protocol.max_session_bytes) <= max_name_bytes);
    }

    read: ?Moment = null,
    label: ?Bounded(protocol.max_label_bytes) = null,
    first: ?First = null,
    folder: ?Bounded(protocol.max_workspace_bytes) = null,
    model: Bounded(protocol.max_model_bytes) = .{},
    provider: ?connection.Name = null,
    effort: ?protocol.ReasoningEffort = null,
    context: ?Context = null,
    archive_state: protocol.SessionArchiveState = .active,
    background: u64 = 0,

    pub const First = struct { position: u64, content: content_value.Available };
    /// `read`: a current read's line replaces this one. `created`: the chat was created on a route.
    pub const Event = union(enum) { read: Line, created: @import("chat_choice.zig").Choice };

    pub fn update(self: *Line, event: Event) void {
        switch (event) {
            .read => |line| self.* = line,
            .created => |created| {
                self.provider = created.connection;
                self.model = created.model;
                self.effort = created.effort;
            },
        }
    }

    /// The moment the line was read at, if it was.
    pub fn moment(self: *const Line) ?Moment {
        return self.read;
    }

    pub fn labelled(self: *const Line) bool {
        return self.label != null;
    }

    pub fn firstMessage(self: *const Line) ?First {
        return self.first;
    }

    /// Whether a read found an empty chat, which shows its folder.
    pub fn empty(self: *const Line) bool {
        return self.read != null and self.folder != null;
    }

    pub fn archive(self: *const Line) protocol.SessionArchiveState {
        return self.archive_state;
    }

    pub fn connectionName(self: *const Line) ?*const connection.Name {
        return if (self.provider) |*provider| provider else null;
    }

    /// The model and effort, once a read or a creation named them.
    pub fn route(self: *const Line) struct { model: []const u8, effort: ?protocol.ReasoningEffort } {
        return .{ .model = self.model.slice(), .effort = self.effort };
    }

    /// `hint` is the first message's line, when one was read.
    pub fn title(self: *const Line, hint: ?[]const u8, reference: []const u8) []const u8 {
        if (self.read == null) return reference;
        const label: ?[]const u8 = if (self.label) |*text| text.slice() else null;
        return name(label, hint, reference).text;
    }

    /// A chat not yet created. `pending` while its creation is under way; `ready` once its model
    /// is chosen and its connection served.
    pub const Draft = struct {
        connection: *const connection.Name,
        model: []const u8,
        effort: ?ReasoningEffort,
        saved_effort: ?ReasoningEffort,
        folder: []const u8,
        pending: bool,
        ready: bool,

        /// The effort shows once creation can go ahead, falling back to the one its model starts at.
        pub fn shownEffort(self: Draft) ?ReasoningEffort {
            if (!self.pending and !self.ready) return null;
            return self.effort orelse model_capability.startEffort(model_catalog.shipped, self.saved_effort, self.model);
        }
    };

    /// `updating` while a saved change is not yet read back; `draft` for a chat not yet created.
    pub const Footer = struct { home: []const u8, served: *const connection_names.NameSet, updating: bool, draft: ?Draft = null };

    /// The footer's facts. A draft's effort shows once its creation can go ahead, falling back to
    /// the effort its model starts at. A created chat's show once a read or its creation named its
    /// route, and say "Updating…" while a saved change is unread. Each names its connection when
    /// the served ones call for it.
    pub fn footer(self: *const Line, at: Footer) ?Facts {
        if (at.draft) |draft| return draftFacts(draft, at);
        var shown = self.facts(at.home) orelse if (self.provider != null) Facts{ .model = self.model.slice(), .effort = self.effort } else return null;
        if (self.provider) |provider| if (namesConnection(at.served, provider)) {
            shown.connection = self.provider.?.slice();
        };
        if (at.updating) {
            shown.model = "Updating…";
            shown.effort = null;
        }
        return shown;
    }

    pub fn facts(self: *const Line, home: []const u8) ?Facts {
        if (self.read == null) return null;
        return .{
            .model = self.model.slice(),
            .folder = if (self.folder) |*folder| folder.slice() else null,
            .home = home,
            .effort = self.effort,
            .context = self.context,
            .background = self.background,
        };
    }
};

test "a chat's line takes a created route, then each read whole, and says what it knows" {
    var model: Bounded(protocol.max_model_bytes) = .{};
    try model.set("gpt");
    const provider = connection.Name.parse("codex").?;
    const created: Line.Event = .{ .created = .{ .connection = provider, .model = model, .effort = .high } };
    var folder: Bounded(protocol.max_workspace_bytes) = .{};
    try folder.set("/w");
    var label: Bounded(protocol.max_label_bytes) = .{};
    try label.set("Fix CI");
    const empty_read: Line = .{ .read = .{ .revision = 1, .end = 2 }, .folder = folder, .archive_state = .archived };
    const labelled_read: Line = .{ .read = .{ .revision = 2, .end = 3 }, .label = label, .first = .{ .position = 1, .content = .unavailable } };
    const Case = struct { events: []const Line.Event, moment: ?Moment, empty: bool, labelled: bool, first: bool, model: []const u8, provider: bool, archive: protocol.SessionArchiveState, title: []const u8 };
    const cases = [_]Case{
        .{ .events = &.{}, .moment = null, .empty = false, .labelled = false, .first = false, .model = "", .provider = false, .archive = .active, .title = "ref" },
        .{ .events = &.{created}, .moment = null, .empty = false, .labelled = false, .first = false, .model = "gpt", .provider = true, .archive = .active, .title = "ref" },
        .{ .events = &.{ created, .{ .read = empty_read } }, .moment = .{ .revision = 1, .end = 2 }, .empty = true, .labelled = false, .first = false, .model = "", .provider = false, .archive = .archived, .title = "ref" },
        .{ .events = &.{ .{ .read = empty_read }, .{ .read = labelled_read } }, .moment = .{ .revision = 2, .end = 3 }, .empty = false, .labelled = true, .first = true, .model = "", .provider = false, .archive = .active, .title = "Fix CI" },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var line: Line = .{};
        for (case.events) |event| line.update(event);
        try std.testing.expectEqual(case.moment, line.moment());
        try std.testing.expectEqual(case.empty, line.empty());
        try std.testing.expectEqual(case.labelled, line.labelled());
        try std.testing.expectEqual(case.first, line.firstMessage() != null);
        try std.testing.expectEqualStrings(case.model, line.route().model);
        try std.testing.expectEqual(case.provider, line.connectionName() != null);
        try std.testing.expectEqual(case.archive, line.archive());
        try std.testing.expectEqualStrings(case.title, line.title(null, "ref"));
    }
}

/// The first message's line, which names a chat that has no Label. It is read once; a read that
/// finds no line, or cannot start, leaves the chat named by its Label or reference.
pub const Hint = struct {
    state: union(enum) { unread, absent, line: Bounded(max_line_bytes) } = .unread,

    /// What a read of the first message found.
    pub const Found = union(enum) { absent, line: Bounded(max_line_bytes) };
    /// `found`: a read answered. `unavailable`: the read could not start, so none will.
    pub const Event = union(enum) { found: Found, unavailable };

    pub fn update(self: *Hint, event: Event) void {
        self.state = switch (event) {
            .found => |found| switch (found) {
                .absent => .absent,
                .line => |text| .{ .line = text },
            },
            .unavailable => .absent,
        };
    }

    /// Whether the line is still to read.
    pub fn owed(self: *const Hint) bool {
        return self.state == .unread;
    }

    pub fn line(self: *const Hint) ?[]const u8 {
        return switch (self.state) {
            .line => |*text| text.slice(),
            .unread, .absent => null,
        };
    }
};

test "a chat's title hint is owed until a read finds a line or none, or cannot start" {
    const Case = struct { events: []const Hint.Event, owed: bool, line: ?[]const u8 };
    var text: Bounded(max_line_bytes) = .{};
    try text.set("Summarize CI");
    const cases = [_]Case{
        .{ .events = &.{}, .owed = true, .line = null },
        .{ .events = &.{.{ .found = .{ .line = text } }}, .owed = false, .line = "Summarize CI" },
        .{ .events = &.{.{ .found = .absent }}, .owed = false, .line = null },
        .{ .events = &.{.unavailable}, .owed = false, .line = null },
        .{ .events = &.{ .{ .found = .{ .line = text } }, .{ .found = .absent } }, .owed = false, .line = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var hint: Hint = .{};
        for (case.events) |event| hint.update(event);
        try std.testing.expectEqual(case.owed, hint.owed());
        if (case.line) |want| try std.testing.expectEqualStrings(want, hint.line().?) else try std.testing.expect(hint.line() == null);
    }
}

test "the name is the Label, else a first line that is not blank, else the reference" {
    for ([_]?[]const u8{ "Fix it", null }) |label| for ([_]?[]const u8{ "first", "", null }) |line| {
        const named = name(label, line, "a1b2c3");
        const shown_line: ?[]const u8 = if (line != null and line.?.len == 0) null else line;
        try std.testing.expectEqualStrings(label orelse shown_line orelse "a1b2c3", named.text);
        try std.testing.expectEqual(label == null, named.hint);
    };
    try std.testing.expectEqualStrings("a1b2c3", name(null, firstLine("\nFix it"), "a1b2c3").text);
    try std.testing.expectEqualStrings("short", firstLine("  short \r\nrest"));
}

test "a long line keeps whole code points and ends in an ellipsis" {
    var line: [400]u8 = undefined;
    for (0..200) |at| @memcpy(line[at * 2 ..][0..2], "é");
    const kept = cut(max_line_bytes, &line);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept.slice()));
    try std.testing.expect(std.mem.endsWith(u8, kept.slice(), ellipsis));
    try std.testing.expect(kept.len <= max_line_bytes);
    try std.testing.expect(!std.mem.endsWith(u8, cut(max_line_bytes, line[0..max_line_bytes]).slice(), ellipsis));
}

fn leftOf(trigger: u64, pressure: u64) u8 {
    return Context.of(pressure, trigger).?.left();
}

test "SUI-171 a context reading exists only with both numbers and shows its footer words from half used" {
    try std.testing.expectEqual(@as(u8, 100), leftOf(244_800, 0));
    try std.testing.expectEqual(@as(u8, 69), leftOf(244_800, 75_888));
    try std.testing.expectEqual(@as(u8, 1), leftOf(244_800, 244_799));
    try std.testing.expectEqual(@as(u8, 0), leftOf(244_800, 244_800));
    try std.testing.expectEqual(@as(u8, 0), leftOf(244_800, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(u8, 100), leftOf(std.math.maxInt(u64), 1));
    for (1..120) |trigger| for (0..trigger + 2) |pressure| {
        const value = leftOf(trigger, pressure);
        const remaining = trigger -| pressure;
        try std.testing.expectEqual(remaining == 0, value == 0);
        try std.testing.expect(@as(u64, value) * trigger >= remaining * 100);
        if (value != 0) try std.testing.expect(@as(u64, value - 1) * trigger < remaining * 100);
    };
    for ([_]?u64{ null, 1, 244_800 }) |trigger| {
        const half: u64 = (trigger orelse 0) / 2;
        for ([_]?u64{ null, 0, half -| 1, half, half + 1, trigger, if (trigger) |limit| limit + 1 else null }) |estimate| {
            const reading = Context.of(estimate, trigger);
            try std.testing.expectEqual(estimate != null and trigger != null, reading != null);
            const context = reading orelse continue;
            var buffer: [Context.footer_bytes]u8 = undefined;
            const percent = context.left();
            if (context.footerWords(&buffer)) |words| {
                try std.testing.expect(percent <= 50);
                var expected: [Context.footer_bytes]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}% context left", .{percent}), words);
            } else try std.testing.expect(percent > 50);
        }
    }
    try std.testing.expect(Context.of(5, 0) == null);
    var buffer: [Context.footer_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("50% context left", Context.of(122_400, 244_800).?.footerWords(&buffer).?);
    try std.testing.expect(Context.of(122_399, 244_800).?.footerWords(&buffer) == null);
    for (0..101) |percent| try std.testing.expectEqual(@as(u8, @intCast(percent)), Context.atLeft(@intCast(percent)).left());
}

test "a first Message names its Session by its first physical line, and a leading blank line names nothing" {
    try std.testing.expectEqualStrings("", firstLine("\nFix CI"));
    try std.testing.expectEqualStrings("", firstLine("\r\nFix CI"));
    try std.testing.expectEqualStrings("Fix CI", firstLine("  Fix CI \r\nmore"));
}

test "a draft's footer offers choices until its creation is under way, and shows an effort once it can go ahead" {
    const no_efforts = "@cf/aisingapore/gemma-sea-lion-v4-27b-it";
    const efforts = "@cf/deepseek-ai/deepseek-v4-flash-0731";
    const codex = connection.Name.parse("codex").?;
    const Case = struct { model: []const u8, names: bool, effort: ?ReasoningEffort, pending: bool, ready: bool, facts: Facts };
    const cases = [_]Case{
        .{ .model = "", .names = false, .effort = null, .pending = false, .ready = false, .facts = .{ .model = "Choose model", .folder = "/w", .home = "/h" } },
        .{ .model = "custom", .names = false, .effort = .high, .pending = false, .ready = false, .facts = .{ .model = "custom", .folder = "/w", .home = "/h" } },
        .{ .model = efforts, .names = false, .effort = .high, .pending = false, .ready = true, .facts = .{ .model = efforts, .effort = .high, .show_default_effort = true, .folder = "/w", .home = "/h" } },
        .{ .model = efforts, .names = true, .effort = .low, .pending = true, .ready = false, .facts = .{ .connection = "codex", .choose_settings = false, .model = efforts, .effort = .low, .show_default_effort = true, .folder = "/w", .home = "/h" } },
        .{ .model = "custom", .names = true, .effort = null, .pending = false, .ready = false, .facts = .{ .connection = "codex", .choose_connection = true, .model = "custom", .folder = "/w", .home = "/h" } },
        .{ .model = no_efforts, .names = false, .effort = .low, .pending = false, .ready = true, .facts = .{ .model = no_efforts, .effort = .low, .folder = "/w", .home = "/h" } },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        const served: connection_names.NameSet = if (case.names) .of(&.{connection.Name.parse("claude").?}) else .{};
        const line: Line = .{};
        const shown = line.footer(.{ .home = "/h", .served = &served, .updating = false, .draft = .{ .connection = &codex, .model = case.model, .effort = case.effort, .saved_effort = null, .folder = "/w", .pending = case.pending, .ready = case.ready } }).?;
        try std.testing.expectEqualDeep(case.facts, shown);
    }
}

test "the footer names a connection when more than one is served or the served ones leave it out" {
    const codex = connection.Name.parse("codex").?;
    const claude = connection.Name.parse("claude").?;
    const Case = struct { served: []const connection.Name, named: bool };
    const cases = [_]Case{
        .{ .served = &.{}, .named = false },
        .{ .served = &.{codex}, .named = false },
        .{ .served = &.{claude}, .named = true },
        .{ .served = &.{ codex, claude }, .named = true },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        const served: connection_names.NameSet = .of(case.served);
        try std.testing.expectEqual(case.named, namesConnection(&served, codex));
        var model: Bounded(protocol.max_model_bytes) = .{};
        try model.set("gpt");
        var line: Line = .{};
        line.update(.{ .created = .{ .connection = codex, .model = model, .effort = .high } });
        const shown = line.footer(.{ .home = "/h", .served = &served, .updating = false }).?;
        try std.testing.expectEqualStrings("gpt", shown.model);
        try std.testing.expectEqual(@as(?ReasoningEffort, .high), shown.effort);
        if (case.named) try std.testing.expectEqualStrings("codex", shown.connection.?) else try std.testing.expectEqual(@as(?[]const u8, null), shown.connection);
    }
}

test "a created chat's footer waits for its route, and says Updating while a saved change is unread" {
    const served: connection_names.NameSet = .{};
    const unnamed: Line = .{};
    try std.testing.expectEqual(@as(?Facts, null), unnamed.footer(.{ .home = "/h", .served = &served, .updating = false }));
    var model: Bounded(protocol.max_model_bytes) = .{};
    try model.set("gpt");
    var line: Line = .{};
    line.update(.{ .created = .{ .connection = connection.Name.parse("codex").?, .model = model, .effort = .high } });
    const updating = line.footer(.{ .home = "/h", .served = &served, .updating = true }).?;
    try std.testing.expectEqualStrings("Updating…", updating.model);
    try std.testing.expectEqual(@as(?ReasoningEffort, null), updating.effort);
}
