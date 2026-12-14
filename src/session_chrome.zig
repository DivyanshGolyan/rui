const connection_display = @import("connection_display.zig");
const std = @import("std");
const session_line = @import("session_line.zig");
const glyphs = @import("widgets/glyphs.zig");
const text_cut = @import("text_cut.zig");
const utf8_validation = @import("utf8_validation.zig");
const TerminalText = @import("TerminalText.zig");
const marks = @import("marks.zig");
const say_text = @import("testing/say_text.zig");

pub const Say = marks.Say;
pub const sent_to_clipboard = "Sent to clipboard";

pub const Method = session_line.Method;

pub const FooterField = @import("app_input.zig").FooterField;
pub const EdgeView = enum { connection, model, effort, tools };
pub const FooterFocus = @import("app_input.zig").Field;
pub const FooterInput = @import("app_input.zig").FooterInput;
pub const FooterDecision = @import("app_input.zig").FooterDecision;
pub const footerInput = @import("app_input.zig").footerInput;

pub const Footer = struct {
    pending: ?FooterField = null,

    pub fn step(self: *Footer, focus: *@import("app_input.zig").State, has_effort: bool, input: FooterInput) FooterDecision {
        const was_waiting = self.waiting();
        var decision = @import("app_input.zig").step(focus, .{}, .{ .footer = .{ .has_effort = has_effort, .input = input } }).footer.?;
        self.pending = decision.open_choice;
        if (was_waiting and input == .escape) decision.forward = false;
        return decision;
    }

    pub fn waiting(self: *const Footer) bool {
        return self.pending != null;
    }

    pub fn waitsForModels(self: *const Footer) bool {
        return self.pending == .model;
    }

    pub fn offersEffort(facts: ?session_line.Facts) bool {
        const shown = facts orelse return false;
        return shown.effort != null or shown.show_default_effort;
    }

    pub const Readiness = struct { info_read: bool, busy: bool, models_ready: bool };

    pub const Event = union(enum) {
        settle: Readiness,
        drop,
    };

    pub fn update(self: *Footer, event: Event) ?FooterField {
        const ready = switch (event) {
            .drop => {
                self.pending = null;
                return null;
            },
            .settle => |ready| ready,
        };
        const field = self.pending orelse return null;
        if (!ready.info_read) return null;
        if (ready.busy) {
            self.pending = null;
            return null;
        }
        if (field == .model and !ready.models_ready) return null;
        self.pending = null;
        return field;
    }
};

pub const ChoiceAction = enum { pick, close };
pub const ChoiceKey = struct { text: []const u8, action: ChoiceAction };
pub const ChoiceKeys = struct { actions: [2]ChoiceKey };
pub const ChoiceState = enum { closed, pick, retry, edit };

pub fn choiceKeys(choice: ChoiceState) ChoiceKeys {
    const action = switch (choice) {
        .pick => "enter pick",
        .retry => "enter retry",
        .edit => "enter edit",
        .closed => unreachable,
    };
    const close = "esc close";
    return .{
        .actions = .{
            .{ .text = action, .action = .pick },
            .{ .text = close, .action = .close },
        },
    };
}

pub const FooterKeys = struct {
    text: []const u8,
    action: enum { info, pick },
    other_actions: bool,
    choice: ?ChoiceKeys = null,
};

pub fn footerKeys(choice: ChoiceState) FooterKeys {
    if (choice == .closed) return .{ .text = "", .action = .info, .other_actions = true };
    const keys = choiceKeys(choice);
    return .{ .text = keys.actions[0].text, .action = .pick, .other_actions = false, .choice = keys };
}

pub const FooterSpan = struct { text: []const u8, field: ?FooterField = null };
pub const FooterSpans = struct {
    text: []const u8 = "",
    spans: [12]FooterSpan = undefined,
    len: usize = 0,

    fn append(self: *FooterSpans, text: []const u8, field: ?FooterField) void {
        if (text.len == 0) return;
        self.spans[self.len] = .{ .text = text, .field = field };
        self.len += 1;
    }
};

pub const notice_ms = 5_000;

pub const NoticeAnswers = enum { other, panel_copy };

pub fn Notice(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = undefined,
        len: usize = 0,
        tone: @FieldType(Say, "tone") = .quiet,
        shown_ms: ?u64 = null,
        answers: NoticeAnswers = .other,

        pub fn show(self: *Self, say: Say, now_ms: u64) void {
            self.answers = .other;
            const len = utf8_validation.scalarStart(say.words, @min(say.words.len, capacity));
            std.mem.copyForwards(u8, self.bytes[0..len], say.words[0..len]);
            self.len = len;
            self.tone = say.tone;
            self.shown_ms = now_ms;
        }

        pub fn showCopy(self: *Self, now_ms: u64, answers: NoticeAnswers) void {
            self.show(Say.quiet(sent_to_clipboard), now_ms);
            self.answers = answers;
        }

        pub fn showsPanelCopy(self: *const Self, now_ms: u64) bool {
            return self.answers == .panel_copy and self.current(now_ms) != null;
        }

        pub fn dismiss(self: *Self) void {
            self.shown_ms = null;
        }

        pub fn current(self: *const Self, now_ms: u64) ?Say {
            const shown = self.shown_ms orelse return null;
            return if (now_ms -| shown < notice_ms) .{ .words = self.bytes[0..self.len], .tone = self.tone } else null;
        }

        pub fn expire(self: *Self, now_ms: u64) bool {
            if (self.shown_ms == null or self.current(now_ms) != null) return false;
            self.shown_ms = null;
            return true;
        }
    };
}

pub fn Board(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        posted: ?Say = null,
        text: [capacity]u8 = undefined,
        shown: Notice(capacity) = .{},

        pub const Event = union(enum) {
            post: Say,
            offer: Say,
            withdraw,
            show: struct { say: Say, now_ms: u64 },
            copied: struct { now_ms: u64, answers: NoticeAnswers },
            dismiss,
        };

        pub fn update(self: *Self, event: Event) void {
            switch (event) {
                .post => |say| self.posted = say,
                .offer => |say| if (self.posted == null) {
                    self.posted = say;
                },
                .withdraw => self.posted = null,
                .show => |shown| self.shown.show(shown.say, shown.now_ms),
                .copied => |copied| self.shown.showCopy(copied.now_ms, copied.answers),
                .dismiss => self.shown.dismiss(),
            }
        }

        pub fn pending(self: *const Self) ?Say {
            return self.posted;
        }

        pub fn compose(self: *Self) std.Io.Writer {
            return .fixed(&self.text);
        }

        pub fn scratch(self: *Self, comptime len: usize) *[len]u8 {
            return self.text[0..len];
        }

        pub fn present(self: *Self, now_ms: u64) bool {
            const say = self.posted orelse return false;
            self.shown.show(say, now_ms);
            self.posted = null;
            return true;
        }

        pub fn showsPanelCopy(self: *const Self, now_ms: u64) bool {
            return self.shown.showsPanelCopy(now_ms);
        }

        pub fn current(self: *const Self, now_ms: u64) ?Say {
            return self.shown.current(now_ms);
        }

        pub fn expire(self: *Self, now_ms: u64) bool {
            return self.shown.expire(now_ms);
        }
    };
}

test "which notice the chat bar shows across posts, offers, withdraws, immediate shows, input and time" {
    const Step = union(enum) { post: []const u8, offer: []const u8, withdraw, show: []const u8, dismiss, present, wait: u64 };
    const Case = struct { name: []const u8, steps: []const Step, pending: ?[]const u8, shown: ?[]const u8 };
    const cases = [_]Case{
        .{ .name = "a post waits for present", .steps = &.{.{ .post = "a" }}, .pending = "a", .shown = null },
        .{ .name = "a later post replaces it", .steps = &.{ .{ .post = "a" }, .{ .post = "b" }, .present }, .pending = null, .shown = "b" },
        .{ .name = "a withdraw takes it back", .steps = &.{ .{ .post = "a" }, .withdraw, .present }, .pending = null, .shown = null },
        .{ .name = "an offer yields to a waiting post", .steps = &.{ .{ .post = "a" }, .{ .offer = "b" }, .present }, .pending = null, .shown = "a" },
        .{ .name = "an offer posts when nothing waits", .steps = &.{ .{ .offer = "b" }, .present }, .pending = null, .shown = "b" },
        .{ .name = "an immediate show, then a post that presents over it", .steps = &.{ .{ .show = "now" }, .{ .post = "a" }, .present }, .pending = null, .shown = "a" },
        .{ .name = "a post, then an immediate show it presents over", .steps = &.{ .{ .post = "a" }, .{ .show = "now" }, .present }, .pending = null, .shown = "a" },
        .{ .name = "an immediate show with nothing waiting stays", .steps = &.{ .{ .show = "now" }, .present }, .pending = null, .shown = "now" },
        .{ .name = "input dismisses the shown notice but not a waiting one", .steps = &.{ .{ .show = "now" }, .{ .post = "a" }, .dismiss }, .pending = "a", .shown = null },
        .{ .name = "time takes the shown notice down", .steps = &.{ .{ .show = "now" }, .{ .wait = notice_ms } }, .pending = null, .shown = null },
        .{ .name = "it shows until its time runs out", .steps = &.{ .{ .show = "now" }, .{ .wait = notice_ms - 1 } }, .pending = null, .shown = "now" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var board: Board(16) = .{};
        var now: u64 = 100;
        for (case.steps) |step| switch (step) {
            .post => |words| board.update(.{ .post = Say.quiet(words) }),
            .offer => |words| board.update(.{ .offer = Say.quiet(words) }),
            .withdraw => board.update(.withdraw),
            .show => |words| board.update(.{ .show = .{ .say = Say.quiet(words), .now_ms = now } }),
            .dismiss => board.update(.dismiss),
            .present => _ = board.present(now),
            .wait => |ms| {
                now += ms;
                _ = board.expire(now);
            },
        };
        if (case.pending) |words| try std.testing.expectEqualStrings(words, board.pending().?.words) else try std.testing.expect(board.pending() == null);
        if (case.shown) |words| try std.testing.expectEqualStrings(words, board.current(now).?.words) else try std.testing.expect(board.current(now) == null);
    }
}

test "a composed notice is copied when it shows, so the buffer can compose the next" {
    var board: Board(64) = .{};
    var writer = board.compose();
    try writer.print("composed {d}", .{2});
    board.update(.{ .post = Say.attention(writer.buffered()) });
    try std.testing.expect(board.present(10));
    try std.testing.expect(!board.present(11));
    writer = board.compose();
    try writer.writeAll("next one!!");
    try std.testing.expectEqualStrings("composed 2", board.current(11).?.words);
}

pub fn noticeLine(arena: std.mem.Allocator, say: Say, script: glyphs.Script) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(!std.mem.startsWith(u8, say.words, "!"));
    const sign = say.sign();
    var spelled: std.Io.Writer = .fixed(try arena.alloc(u8, say.words.len));
    glyphs.project(&spelled, say.words, script) catch unreachable;
    const words = spelled.buffered();
    const capacity = std.math.add(usize, sign.len, std.math.mul(usize, words.len, TerminalText.max_bytes_per_byte) catch return error.OutOfMemory) catch return error.OutOfMemory;
    var out: std.Io.Writer = .fixed(try arena.alloc(u8, capacity));
    out.writeAll(sign) catch unreachable;
    var text: TerminalText = .{ .mode = .label };
    for (words) |byte| {
        if (byte == '\n' or byte == '\r') {
            text.finish(&out) catch unreachable;
            out.writeByte(' ') catch unreachable;
        } else text.feed(&out, &.{byte}) catch unreachable;
    }
    text.finish(&out) catch unreachable;
    return out.buffered();
}
test "SUI-172 a chat notice draws the sign from its tone, and no other tone carries one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("! Busy", try noticeLine(arena.allocator(), Say.attention("Busy"), .unicode));
    try std.testing.expectEqualStrings("Busy", try noticeLine(arena.allocator(), Say.quiet("Busy"), .unicode));
    try std.testing.expectEqualStrings("! ", Say.attention("").sign());
    try std.testing.expectEqualStrings("! Not sent - ctrl+r retries", try noticeLine(arena.allocator(), Say.attention("Not sent · ctrl+r retries"), .ascii));
}

test "notice text flattens result lines and escapes terminal controls before Footer draws it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Saved. ! warning\\x1b", try noticeLine(arena.allocator(), Say.quiet("Saved.\n! warning\x1b"), .unicode));
    try std.testing.expectEqualStrings("界e\u{301}", try noticeLine(arena.allocator(), Say.quiet("界e\u{301}"), .unicode));
}

pub const stop_key = session_line.stop_hint;

pub const Send = struct { needs: ?Say = null, progress: ?Say = null };

pub fn send(status: ?Say, in_flight: bool) Send {
    const said = status orelse return .{};
    return if (said.words.len == 0) .{} else if (in_flight) .{ .progress = said } else .{ .needs = said };
}

pub const facts_bytes = @import("model_capability.zig").max_model_bytes + connection_display.max_bytes + text_cut.max_mark_bytes + session_line.max_effort_bytes + 3 * glyphs.get(.unicode).separator.len + @import("session_archive.zig").State.longest_badge;

pub const facts_right_bytes = @max(session_line.Context.footer_bytes, @import("protocol.zig").max_workspace_bytes + 1);

const stop_mark_unicode = marks.marks.get(.stopped).unicode;
const stop_mark_ascii = marks.marks.get(.stopped).ascii;

pub fn stopChip(unicode: bool) []const u8 {
    return if (unicode) stop_mark_unicode ++ " stop" else stop_mark_ascii ++ " stop";
}

pub const background_bytes = "& ".len + std.fmt.count("{d}", .{std.math.maxInt(u64)});

pub fn backgroundWords(buffer: *[background_bytes]u8, facts: ?session_line.Facts) ?[]const u8 {
    const count = (facts orelse return null).background;
    if (count == 0) return null;
    return std.fmt.bufPrint(buffer, "& {d}", .{count}) catch unreachable;
}

test "SUI-248 the bottom edge counts running background Actions as & N and shows nothing when none run" {
    var buffer: [background_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), backgroundWords(&buffer, null));
    try std.testing.expectEqual(@as(?[]const u8, null), backgroundWords(&buffer, .{ .model = "m" }));
    try std.testing.expectEqualStrings("& 1", backgroundWords(&buffer, .{ .model = "m", .background = 1 }).?);
    try std.testing.expectEqualStrings("& 18446744073709551615", backgroundWords(&buffer, .{ .model = "m", .background = std.math.maxInt(u64) }).?);
}

pub fn factsRight(buffer: *[facts_right_bytes]u8, facts: ?session_line.Facts) ?[]const u8 {
    const value = facts orelse return null;
    if (value.context) |context| if (context.footerWords(buffer[0..session_line.Context.footer_bytes])) |words| return words;
    const path = value.folder orelse return null;
    const short = @import("home_path.zig").shortPath(value.home, path);
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ short.prefix, short.rest }) catch unreachable;
}

test "SUI-174 the facts row's room holds the widest model, effort and archive badge" {
    const protocol = @import("protocol.zig");
    var buffer: [facts_bytes]u8 = undefined;
    var model: [@import("model_capability.zig").max_model_bytes]u8 = undefined;
    @memset(&model, 'm');
    const facts: session_line.Facts = .{ .model = &model, .effort = .high };
    for (std.enums.values(protocol.SessionArchiveState)) |state| {
        const row = factsRow(&buffer, facts, state.badge(), 1 << 20, .unicode, .unicode);
        try std.testing.expect(row.len <= facts_bytes);
        if (state.badge()) |words| try std.testing.expect(std.mem.endsWith(u8, row, words));
    }
}

pub fn factsRow(buffer: *[facts_bytes]u8, facts: ?session_line.Facts, badge: ?[]const u8, width: usize, script: glyphs.Script, method: Method) []const u8 {
    return factsSpans(buffer, facts, badge, width, script, method).text;
}

pub fn factsSpans(buffer: *[facts_bytes]u8, facts: ?session_line.Facts, badge: ?[]const u8, width: usize, script: glyphs.Script, method: Method) FooterSpans {
    var result: FooterSpans = .{};
    const between = glyphs.get(script).separator;
    const separator = session_line.cells(between, method);
    const tail = if (badge) |text| separator + session_line.cells(text, method) else 0;
    const room = width -| tail;
    const parts: [3]?[]const u8 = if (facts) |value| .{
        value.connection,
        value.model,
        if (value.effort) |effort| @tagName(effort) else if (value.show_default_effort) "default" else null,
    } else @splat(null);
    var kept: [3]?[]const u8 = @splat(null);
    var used: usize = 0;
    var count: usize = 0;
    var model_buffer: [facts_bytes]u8 = undefined;
    var spelled_model: [facts_bytes]u8 = undefined;
    for ([_]usize{ 2, 0, 1 }) |index| {
        const written = parts[index] orelse continue;
        if (written.len == 0) continue;
        var spelled = std.Io.Writer.fixed(&spelled_model);
        glyphs.project(&spelled, written, script) catch unreachable;
        const text = if (index == 1) spelled.buffered() else written;
        const join = if (count != 0) separator else 0;
        const available = room -| used -| join;
        var shown = text;
        if (session_line.cells(text, method) > available) {
            if (index == 1) {
                const cut = text_cut.fit(text, available, .head, script, method);
                var model = std.Io.Writer.fixed(&model_buffer);
                cut.write(&model) catch unreachable;
                shown = model.buffered();
            } else continue;
        }
        if (shown.len == 0) continue;
        kept[index] = shown;
        used += join + session_line.cells(shown, method);
        count += 1;
    }
    var out = std.Io.Writer.fixed(buffer);
    for (kept, 0..) |part, index| if (part) |text| {
        if (out.end != 0) {
            const start = out.end;
            out.writeAll(between) catch unreachable;
            result.append(buffer[start..out.end], null);
        }
        const start = out.end;
        out.writeAll(text) catch unreachable;
        result.append(buffer[start..out.end], switch (index) {
            0 => if (facts.?.choose_connection) .connection else null,
            1 => if (facts.?.choose_settings) .model else null,
            2 => if (facts.?.choose_settings) .effort else null,
            else => null,
        });
    };
    if (badge) |text| {
        const start = out.end;
        if (out.end != 0) out.writeAll(between) catch unreachable;
        text_cut.fit(text, width -| session_line.cells(out.buffered(), method), .head, script, method).write(&out) catch unreachable;
        result.append(buffer[start..out.end], null);
    }
    result.text = out.buffered();
    return result;
}

test "the facts row ends with the archive badge, which stays when the row is short" {
    var buffer: [facts_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("", factsRow(&buffer, null, null, 78, .unicode, .unicode));
    try std.testing.expectEqualStrings("Archived · /unarchive", factsRow(&buffer, null, "Archived · /unarchive", 78, .unicode, .unicode));
    const facts: session_line.Facts = .{ .model = "gpt-6.1-sol" };
    const wide = factsRow(&buffer, facts, "Archived · /unarchive", 78, .unicode, .unicode);
    try std.testing.expectEqualStrings("gpt-6.1-sol · Archived · /unarchive", wide);
    const short = factsRow(&buffer, facts, "Archived · /unarchive", 30, .unicode, .unicode);
    try std.testing.expect(std.mem.endsWith(u8, short, " · Archived · /unarchive"));
    try std.testing.expect(session_line.cells(short, .unicode) <= 30);
}

test "a short facts row preserves editable words and never carries context" {
    var buffer: [facts_bytes]u8 = undefined;
    const facts: session_line.Facts = .{ .model = "gpt-6.1-sol", .effort = .high, .context = session_line.Context.atLeft(100) };
    try std.testing.expectEqualStrings("gpt-6.1-sol · high", factsRow(&buffer, facts, null, 140, .unicode, .unicode));
    try std.testing.expectEqualStrings("gpt-6.1-sol · high", factsRow(&buffer, facts, null, 19, .unicode, .unicode));
    try std.testing.expectEqualStrings("gpt-6.1-… · high", factsRow(&buffer, facts, null, 16, .unicode, .unicode));
    try std.testing.expectEqualStrings("gpt-6.1-sol · high · Archived", factsRow(&buffer, facts, "Archived", 30, .unicode, .unicode));
    const pressed: session_line.Facts = .{ .model = "gpt-6.1-sol", .effort = .high, .context = session_line.Context.atLeft(40) };
    try std.testing.expectEqualStrings("gpt-6.1-sol · high", factsRow(&buffer, pressed, null, 140, .unicode, .unicode));
    try std.testing.expectEqualStrings("gpt-6.1-sol · high", factsRow(&buffer, pressed, null, 30, .unicode, .unicode));
    for (0..141) |width| {
        const fitted = factsSpans(&buffer, facts, null, width, .unicode, .unicode);
        try std.testing.expect(session_line.cells(fitted.text, .unicode) <= width);
        if (width >= 16) {
            try std.testing.expect(std.mem.endsWith(u8, fitted.text, "high"));
            var fields: usize = 0;
            for (fitted.spans[0..fitted.len]) |span| fields += @intFromBool(span.field != null);
            try std.testing.expectEqual(@as(usize, 2), fields);
        }
    }
}

pub const Tone = enum { quiet, attention };

pub const Bar = struct {
    notice: ?Say = null,
    left: Say = .quiet(""),
    tone: Tone = .quiet,
    stop: bool = false,
    stop_column: u16 = 0,
};

pub const Facts = struct {
    needs: ?Say = null,
    progress: ?Say = null,
    notice: ?Say = null,
    stoppable: bool = false,
    width: u16,
    method: Method = .unicode,
};

const gap = 2;

pub fn bar(facts: Facts) Bar {
    var result: Bar = .{ .notice = facts.notice orelse facts.progress };
    if (facts.needs) |needs| {
        result.left = needs;
        result.tone = .attention;
    }
    if (!facts.stoppable) return result;
    const stop_cells = session_line.cells(stop_key, facts.method);
    const left_cells = session_line.cells(result.left.sign(), facts.method) + session_line.cells(result.left.words, facts.method);
    const used = if (left_cells == 0) 0 else left_cells + gap;
    if (used + stop_cells + 1 > facts.width) return result;
    result.stop = true;
    result.stop_column = @intCast(facts.width - stop_cells - 1);
    return result;
}

pub fn halfScreen(height: usize) usize {
    return @max(1, height / 2);
}

const newer_mark = @import("marks.zig").marks.get(.newer).unicode;
pub const marker_bytes = newer_mark.len + 1 + 20 + " new".len;

pub fn marker(buffer: *[marker_bytes]u8, new_entries: u64) []const u8 {
    if (new_entries == 0) return newer_mark;
    return std.fmt.bufPrint(buffer, "{s} {d} new", .{ newer_mark, new_entries }) catch unreachable;
}

pub const title_name_bytes = 80;
pub const name_bytes = TerminalText.max_bytes_per_byte * title_name_bytes;
pub const title_bytes = name_bytes + 2 * glyphs.get(.unicode).separator.len + "rui".len + 20 + " needs you".len;

pub fn name(buffer: *[name_bytes]u8, session: []const u8) []const u8 {
    var out = std.Io.Writer.fixed(buffer);
    var text: TerminalText = .{ .mode = .label };
    text.feed(&out, session_line.cut(title_name_bytes, session).slice()) catch unreachable;
    text.finish(&out) catch unreachable;
    return out.buffered();
}

pub fn title(buffer: *[title_bytes]u8, session: ?[]const u8, needs_you: u64, script: glyphs.Script) []const u8 {
    const between = glyphs.get(script).separator;
    var out = std.Io.Writer.fixed(buffer);
    if (session) |text| {
        var named: [name_bytes]u8 = undefined;
        out.writeAll(name(&named, text)) catch unreachable;
        out.writeAll(between) catch unreachable;
    }
    out.writeAll("rui") catch unreachable;
    if (needs_you != 0) out.print("{s}{d} needs you", .{ between, needs_you }) catch unreachable;
    return out.buffered();
}

pub const Title = struct {
    bytes: [title_bytes]u8 = undefined,
    len: ?usize = null,

    pub fn next(self: *Title, session: ?[]const u8, needs_you: u64, script: glyphs.Script) ?[]const u8 {
        var buffer: [title_bytes]u8 = undefined;
        const text = title(&buffer, session, needs_you, script);
        if (self.len) |len| if (std.mem.eql(u8, self.bytes[0..len], text)) return null;
        @memcpy(self.bytes[0..text.len], text);
        self.len = text.len;
        return self.bytes[0..text.len];
    }
};

test "a notice goes after about five seconds or at the next key; the newest replaces it; what needs the person stays" {
    var notice: Notice(256) = .{};
    try std.testing.expectEqual(@as(?Say, null), notice.current(0));
    notice.show(Say.quiet("Copied 12 lines"), 10_000);
    try std.testing.expectEqualStrings("Copied 12 lines", notice.current(10_000).?.words);
    try std.testing.expectEqualStrings("Copied 12 lines", notice.current(14_999).?.words);
    try std.testing.expectEqual(@as(?Say, null), notice.current(15_000));
    try std.testing.expect(!notice.expire(14_999));
    try std.testing.expect(notice.expire(15_000));
    try std.testing.expect(!notice.expire(15_001));
    notice.show(Say.quiet("Copied 12 lines"), 10_000);
    try std.testing.expect(notice.current(9_000) != null);
    notice.show(Say.attention("Unknown command /x"), 12_000);
    try std.testing.expectEqualStrings("Unknown command /x", notice.current(16_000).?.words);
    try std.testing.expect(notice.current(16_000).?.tone == .attention);
    notice.dismiss();
    try std.testing.expectEqual(@as(?Say, null), notice.current(12_001));
    notice.show(Say.quiet(comptime repeat("é", 200)), 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(notice.current(0).?.words));
    try std.testing.expectEqual(@as(usize, 256), notice.current(0).?.words.len);

    try std.testing.expectEqual(Tone.quiet, bar(.{ .notice = Say.quiet("Copied 12 lines"), .width = 80 }).tone);
    try std.testing.expectEqualStrings("Unknown command /x", bar(.{ .notice = Say.attention("Unknown command /x"), .width = 80 }).notice.?.words);
    const unconfirmed = bar(.{ .needs = .attention("Not confirmed · ctrl+r retries"), .notice = Say.quiet("Copied 12 lines"), .width = 80 });
    try say_text.expect("! Not confirmed · ctrl+r retries", unconfirmed.left);
    try std.testing.expectEqual(Tone.attention, unconfirmed.tone);
}

test "the stop key shows on the right while work can be stopped, and drops first when the row is short" {
    const alone = bar(.{ .stoppable = true, .width = 80 });
    try std.testing.expect(alone.stop);
    try std.testing.expectEqual(@as(u16, 80 - 11 - 1), alone.stop_column);
    try std.testing.expectEqualStrings("", alone.left.words);

    const needs: Say = .attention("Not confirmed · ctrl+r retries");
    const both = bar(.{ .needs = needs, .stoppable = true, .width = 80 });
    try std.testing.expect(both.stop);
    try say_text.expect(needs, both.left);
    try std.testing.expect(bar(.{ .needs = needs, .stoppable = true, .width = 46 }).stop);
    const narrow = bar(.{ .needs = needs, .stoppable = true, .width = 45 });
    try std.testing.expect(!narrow.stop);
    try say_text.expect(needs, narrow.left);
    try std.testing.expect(!bar(.{ .stoppable = true, .width = 11 }).stop);
    try std.testing.expect(bar(.{ .stoppable = true, .width = 12 }).stop);
    try std.testing.expect(!bar(.{ .stoppable = false, .width = 80 }).stop);
}

test "Shift-Up/Down move half the transcript, at least a row" {
    try std.testing.expectEqual(@as(usize, 10), halfScreen(20));
    try std.testing.expectEqual(@as(usize, 10), halfScreen(21));
    try std.testing.expectEqual(@as(usize, 1), halfScreen(1));
    try std.testing.expectEqual(@as(usize, 1), halfScreen(0));
}

test "the marker says how many new entries arrived below" {
    var buffer: [marker_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("↓", marker(&buffer, 0));
    try std.testing.expectEqualStrings("↓ 3 new", marker(&buffer, 3));
    try std.testing.expectEqualStrings("↓ 18446744073709551615 new", marker(&buffer, std.math.maxInt(u64)));
}

test "the title leads with the Session, says how many need the person, and never carries a control" {
    var buffer: [title_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("rui", title(&buffer, null, 0, .unicode));
    try std.testing.expectEqualStrings("rui · 2 needs you", title(&buffer, null, 2, .unicode));
    try std.testing.expectEqualStrings("Fix flaky store test - rui - 2 needs you", title(&buffer, "Fix flaky store test", 2, .ascii));
    try std.testing.expectEqualStrings("Fix flaky store test · rui", title(&buffer, "Fix flaky store test", 0, .unicode));
    try std.testing.expectEqualStrings("Fix flaky store test · rui · 1 needs you", title(&buffer, "Fix flaky store test", 1, .unicode));
    const hostile = title(&buffer, "a\x07b\x1b\\c\x9c", 0, .unicode);
    for (hostile) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    try std.testing.expect(std.unicode.utf8ValidateSlice(hostile));
    const long = comptime repeat("é", 60);
    const cut = title(&buffer, long, 0, .unicode);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expectEqualStrings(comptime repeat("é", 38) ++ "… · rui", cut);
    const worst = title(&buffer, &(@as([200]u8, @splat(0x1b))), std.math.maxInt(u64), .unicode);
    try std.testing.expect(std.mem.endsWith(u8, worst, "… · rui · 18446744073709551615 needs you"));
    var shown: Title = .{};
    try std.testing.expectEqualStrings("Fix flaky store test · rui", shown.next("Fix flaky store test", 0, .unicode).?);
    try std.testing.expectEqual(@as(?[]const u8, null), shown.next("Fix flaky store test", 0, .unicode));
    try std.testing.expectEqualStrings("Fix flaky store test · rui · 1 needs you", shown.next("Fix flaky store test", 1, .unicode).?);
    try std.testing.expectEqualStrings("rui · 1 needs you", shown.next(null, 1, .unicode).?);
}

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    var joined: []const u8 = "";
    for (0..count) |_| joined = joined ++ text;
    return joined;
}

test "footer focus domain routes opening escape text and drawn click identity" {
    const Case = struct { input: FooterInput, want: FooterDecision };
    for ([_]bool{ false, true }) |effort| {
        for (std.enums.values(FooterFocus)) |focus| {
            const cases = [_]Case{
                .{ .input = .escape, .want = .{ .focus = .input, .forward = focus == .input } },
                .{ .input = .text, .want = .{ .focus = .input, .forward = true } },
                .{ .input = .other, .want = .{ .focus = focus, .forward = true } },
                .{ .input = .enter, .want = .{ .focus = if (focus == .feed) .feed else .input, .open_choice = switch (focus) {
                    .feed, .input => null,
                    .model => .model,
                    .effort => if (effort) .effort else null,
                }, .forward = focus == .input or focus == .feed } },
                .{ .input = .{ .click = .model }, .want = .{ .focus = .input, .open_choice = .model } },
                .{ .input = .{ .click = .effort }, .want = .{ .focus = .input, .open_choice = .effort } },
                .{ .input = .{ .click = null }, .want = .{ .focus = .input, .forward = true } },
            };
            for (cases) |case| try std.testing.expectEqualDeep(case.want, footerInput(focus, effort, case.input));
        }
    }
}

test "footer spans identify only whole model and effort words across widths efforts and permissions" {
    for ([_]usize{ 140, 46 }) |width| for ([_]?session_line.ReasoningEffort{ null, .low, .xhigh }) |effort| {
        var buffer: [facts_bytes]u8 = undefined;
        const facts: session_line.Facts = .{ .model = "model", .effort = effort, .context = session_line.Context.atLeft(62) };
        const fitted = factsSpans(&buffer, facts, null, width, .unicode, .unicode);
        var expected: [facts_bytes]u8 = undefined;
        const want = try std.fmt.bufPrint(&expected, "model{s}{s}", .{ if (effort != null) " · " else "", if (effort) |value| @tagName(value) else "" });
        try std.testing.expectEqualStrings(want, fitted.text);
        var offset: usize = 0;
        var model_count: usize = 0;
        var effort_count: usize = 0;
        for (fitted.spans[0..fitted.len]) |span| {
            try std.testing.expectEqualStrings(fitted.text[offset..][0..span.text.len], span.text);
            offset += span.text.len;
            if (span.field) |field| switch (field) {
                .connection => return error.UnexpectedConnectionControl,
                .model => {
                    model_count += 1;
                    try std.testing.expectEqualStrings("model", span.text);
                },
                .effort => {
                    effort_count += 1;
                    try std.testing.expectEqualStrings(@tagName(effort.?), span.text);
                },
            };
        }
        try std.testing.expectEqual(fitted.text.len, offset);
        try std.testing.expectEqual(@as(usize, 1), model_count);
        try std.testing.expectEqual(@as(usize, @intFromBool(effort != null)), effort_count);
    };
    for (0..40) |width| {
        var buffer: [facts_bytes]u8 = undefined;
        const fitted = factsSpans(&buffer, .{ .model = "model", .effort = .low }, null, width, .unicode, .unicode);
        for (fitted.spans[0..fitted.len]) |span| if (span.field) |field| {
            if (field == .effort) try std.testing.expectEqualStrings("low", span.text) else {
                try std.testing.expect(std.mem.eql(u8, span.text, "model") or std.mem.endsWith(u8, span.text, @import("first_line.zig").ellipsis));
            }
        };
        try std.testing.expect(session_line.cells(fitted.text, .unicode) <= width);
    }
}

test "a narrow footer keeps the model chip as its mark alone in both scripts, beside effort and the archive badge" {
    for ([_]glyphs.Script{ .unicode, .ascii }) |script| for ([_][]const u8{ "model", "界model" }) |model| for ([_]?session_line.ReasoningEffort{ null, .low }) |effort| for ([_]?[]const u8{ null, "Archived" }) |badge| for (0..24) |width| {
        var buffer: [facts_bytes]u8 = undefined;
        const facts: session_line.Facts = .{ .model = model, .effort = effort, .choose_settings = true };
        const fitted = factsSpans(&buffer, facts, badge, width, script, .unicode);
        try std.testing.expect(session_line.cells(fitted.text, .unicode) <= width);
        const sep = session_line.cells(glyphs.get(script).separator, .unicode);
        const tail = if (badge) |words| sep + words.len else 0;
        const effort_fits = if (effort) |value| @tagName(value).len <= width -| tail else false;
        const before = if (effort_fits) @tagName(effort.?).len + sep else 0;
        const room = width -| tail -| before;
        var model_spans: usize = 0;
        for (fitted.spans[0..fitted.len]) |span| if (span.field == .model) {
            model_spans += 1;
            const mark = glyphs.get(script).ellipsis;
            try std.testing.expect(std.mem.eql(u8, span.text, model) or std.mem.endsWith(u8, mark, span.text) or std.mem.endsWith(u8, span.text, mark));
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(room > 0)), model_spans);
    };
}

test "deferred footer effect is superseded by interaction without making invisible content modal" {
    const inputs: []const FooterInput = &.{ .escape, .text, .other, .{ .click = null }, .enter };
    for (std.enums.values(FooterField)) |field| for (inputs) |input| {
        var owner: @import("app_input.zig").State = .{};
        var footer: Footer = .{ .pending = field };
        const decision = footer.step(&owner, true, input);
        try std.testing.expectEqual(@as(?FooterField, null), footer.pending);
        try std.testing.expectEqual(@as(?FooterField, null), decision.open_choice);
        try std.testing.expectEqual(input == .text or input == .other or input == .click or input == .enter, decision.forward);
    };
    var owner: @import("app_input.zig").State = .{};
    var footer: Footer = .{ .pending = .model };
    const decision = footer.step(&owner, true, .{ .click = .effort });
    try std.testing.expectEqual(@as(?FooterField, .effort), footer.pending);
    try std.testing.expectEqual(@as(?FooterField, .effort), decision.open_choice);
}

test "a waiting footer choice opens once chat info has read the page and the model list is ready, and a busy chat drops it" {
    const fields = [_]?FooterField{ null, .connection, .model, .effort };
    for (fields) |pending| for ([_]bool{ false, true }) |info_read| for ([_]bool{ false, true }) |busy| for ([_]bool{ false, true }) |models_ready| {
        errdefer std.debug.print("pending={?} info_read={} busy={} models_ready={}\n", .{ pending, info_read, busy, models_ready });
        var footer: Footer = .{ .pending = pending };
        const opened = footer.update(.{ .settle = .{ .info_read = info_read, .busy = busy, .models_ready = models_ready } });
        const waits = !info_read or (!busy and pending == .model and !models_ready);
        const opens = !waits and !busy;
        try std.testing.expectEqual(if (opens) pending else null, opened);
        try std.testing.expectEqual(if (waits) pending else null, footer.pending);
    };
    for (fields) |pending| {
        var footer: Footer = .{ .pending = pending };
        try std.testing.expectEqual(@as(?FooterField, null), footer.update(.drop));
        try std.testing.expectEqual(@as(?FooterField, null), footer.pending);
    }
}

test "footer standalone actions describe pick retry and close from one owner" {
    for ([_]ChoiceState{ .pick, .retry, .edit }) |state| {
        const keys = footerKeys(state);
        try std.testing.expect(!keys.other_actions);
        try std.testing.expectEqual(.pick, keys.action);
        const choice = keys.choice.?;
        const expected = switch (state) {
            .pick => "enter pick",
            .retry => "enter retry",
            .edit => "enter edit",
            .closed => unreachable,
        };
        try std.testing.expectEqualStrings(expected, choice.actions[0].text);
        try std.testing.expectEqualStrings("esc close", choice.actions[1].text);
        try std.testing.expectEqual(ChoiceAction.pick, choice.actions[0].action);
        try std.testing.expectEqual(ChoiceAction.close, choice.actions[1].action);
    }
    try std.testing.expect(footerKeys(.closed).choice == null);
}

pub const StandaloneCases = struct {
    pub const Screen = enum { new_chat, chat };
    pub const Phase = enum { open, pending, read_failed, save_failed };
    pub const Ending = enum { escape, close_click, navigate, refresh };
    pub const Case = struct { screen: Screen, field: FooterField, phase: Phase, ending: Ending };

    pub const all: [64]Case = blk: {
        var result: [64]Case = undefined;
        var index: usize = 0;
        for (std.enums.values(Screen)) |screen| for ([_]FooterField{ .model, .effort }) |field| for (std.enums.values(Phase)) |phase| for (std.enums.values(Ending)) |ending| {
            result[index] = .{ .screen = screen, .field = field, .phase = phase, .ending = ending };
            index += 1;
        };
        break :blk result;
    };
};

test "copy success shares short reply next-key replacement and expiry owner" {
    var notice: Notice(64) = .{};
    notice.showCopy(10, .panel_copy);
    try std.testing.expect(notice.showsPanelCopy(10));
    notice.dismiss();
    try std.testing.expect(!notice.showsPanelCopy(10));
    notice.showCopy(10, .panel_copy);
    notice.show(Say.quiet("failure reply"), 11);
    try std.testing.expect(!notice.showsPanelCopy(11));
    notice.showCopy(10, .panel_copy);
    notice.showCopy(11, .other);
    try std.testing.expectEqualStrings("Sent to clipboard", notice.current(11).?.words);
    try std.testing.expect(!notice.showsPanelCopy(11));
    notice.showCopy(10, .panel_copy);
    try std.testing.expect(!notice.showsPanelCopy(10 + notice_ms));
}

test "empty chat facts fit model and effort on the left; the folder moves to the bottom edge's right side" {
    const facts: session_line.Facts = .{ .model = "gpt-6.1-sol", .effort = .low, .folder = "/home/u/code/rui", .home = "/home/u", .context = session_line.Context.atLeft(100) };
    var right_buffer: [facts_right_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("~/code/rui", factsRight(&right_buffer, facts).?);
    for ([_]usize{ 33, 46, 140 }) |width| {
        var buffer: [facts_bytes]u8 = undefined;
        const shown = factsSpans(&buffer, facts, null, width, .unicode, .unicode);
        try std.testing.expectEqualStrings("gpt-6.1-sol · low", shown.text);
        var model: usize = 0;
        var effort: usize = 0;
        for (shown.spans[0..shown.len]) |span| if (span.field) |field| {
            switch (field) {
                .connection => return error.UnexpectedConnectionControl,
                .model => model += 1,
                .effort => effort += 1,
            }
        };
        try std.testing.expectEqual(@as(usize, 1), model);
        try std.testing.expectEqual(@as(usize, 1), effort);
    }
    for (0..47) |width| {
        var buffer: [facts_bytes]u8 = undefined;
        const shown = factsSpans(&buffer, facts, null, width, .unicode, .unicode);
        try std.testing.expect(session_line.cells(shown.text, .unicode) <= width);
    }
}

test "footer facts domain keeps model and effort left and the context threshold right at both widths, never a name" {
    for ([_]usize{ 46, 140 }) |width| for ([_]u8{ 49, 50, 51 }) |used| {
        var buffer: [facts_bytes]u8 = undefined;
        const facts: session_line.Facts = .{ .model = "model", .effort = .high, .context = session_line.Context.atLeft(100 - used) };
        const shown = factsSpans(&buffer, facts, null, width, .unicode, .unicode);
        try std.testing.expectEqualStrings("model · high", shown.text);
        var right_buffer: [facts_right_bytes]u8 = undefined;
        const right = factsRight(&right_buffer, facts);
        if (used < 50) {
            try std.testing.expect(right == null);
        } else {
            var expected: [facts_right_bytes]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}% context left", .{100 - used}), right.?);
        }
        try std.testing.expect(session_line.cells(shown.text, .unicode) <= width);
        var fields: usize = 0;
        for (shown.spans[0..shown.len]) |span| if (span.field) |field| {
            fields += 1;
            try std.testing.expectEqualStrings(if (field == .model) "model" else "high", span.text);
        };
        try std.testing.expectEqual(@as(usize, 2), fields);
    };
}

test "SUI-14 send state and transient notice occupy their intended footer slots" {
    const Case = struct {
        status: ?Say,
        in_flight: bool,
        needs: ?Say,
        progress: ?Say,
    };
    const cases = [_]Case{
        .{ .status = null, .in_flight = false, .needs = null, .progress = null },
        .{ .status = null, .in_flight = true, .needs = null, .progress = null },
        .{ .status = .quiet(""), .in_flight = false, .needs = null, .progress = null },
        .{ .status = .quiet(""), .in_flight = true, .needs = null, .progress = null },
        .{ .status = .quiet("Opening…"), .in_flight = true, .needs = null, .progress = .quiet("Opening…") },
        .{ .status = .quiet("Sending…"), .in_flight = true, .needs = null, .progress = .quiet("Sending…") },
        .{ .status = .attention("Decision not confirmed · ctrl+r retries original"), .in_flight = false, .needs = .attention("Decision not confirmed · ctrl+r retries original"), .progress = null },
        .{ .status = .quiet("Rejected · /discard"), .in_flight = false, .needs = .quiet("Rejected · /discard"), .progress = null },
    };
    const checkSay = struct {
        fn check(expected: ?Say, actual: ?Say) !void {
            try std.testing.expectEqual(expected == null, actual == null);
            if (expected) |said| try say_text.expect(said, actual.?);
        }
    }.check;
    for (cases) |case| {
        const result = send(case.status, case.in_flight);
        try checkSay(case.needs, result.needs);
        try checkSay(case.progress, result.progress);
        for ([_]u16{ 46, 140 }) |width| {
            const ordinary = bar(.{ .needs = result.needs, .progress = result.progress, .width = width });
            try say_text.expect(case.needs orelse Say.quiet(""), ordinary.left);
            try checkSay(case.progress, ordinary.notice);
            try std.testing.expectEqual(if (case.needs == null) Tone.quiet else Tone.attention, ordinary.tone);
            const with_notice = bar(.{ .needs = result.needs, .progress = result.progress, .notice = Say.attention("Usage: /new"), .width = width });
            try say_text.expect(case.needs orelse Say.quiet(""), with_notice.left);
            try std.testing.expectEqualStrings("Usage: /new", with_notice.notice.?.words);
        }
    }
    var notice: Notice(64) = .{};
    notice.show(Say.attention("Usage: /new"), 100);
    try std.testing.expectEqualStrings("Usage: /new", notice.current(100).?.words);
    notice.dismiss();
    try std.testing.expectEqual(@as(?Say, null), notice.current(101));
}

test "the footer says whether a choice waits, whether it waits for models, and whether it offers an effort" {
    for ([_]?FooterField{ null, .model, .effort }) |pending| {
        const footer: Footer = .{ .pending = pending };
        try std.testing.expectEqual(pending != null, footer.waiting());
        try std.testing.expectEqual(pending == .model, footer.waitsForModels());
    }
    const Case = struct { facts: ?session_line.Facts, offers: bool };
    const cases = [_]Case{
        .{ .facts = null, .offers = false },
        .{ .facts = .{ .model = "m" }, .offers = false },
        .{ .facts = .{ .model = "m", .effort = .high }, .offers = true },
        .{ .facts = .{ .model = "m", .show_default_effort = true }, .offers = true },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.offers, Footer.offersEffort(case.facts));
    }
}
