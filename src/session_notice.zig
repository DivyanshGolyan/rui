const std = @import("std");
const submission = @import("submission_state.zig");
const ConsentPolicy = @import("session_consent.zig");
const Text = @import("TerminalText.zig");
const protocol = @import("protocol.zig");
const Say = @import("marks.zig").Say;
const keymap = @import("keymap.zig");
const say_text = @import("testing/say_text.zig");

const retry_words = keymap.retry_hint ++ " original";

pub const Held = struct { kind: submission.Kind, state: submission.State, failure: ?Failure = null };

pub const Failure = struct { say: Say, key: Key };

pub const Key = enum { retry, discard, status };

/// A submission's failure, which the bar keeps only while that submission is still in the state it
/// failed in.
pub fn Hold(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Kept = struct { key: [36]u8, state: submission.State, bar: Failure, page: ?[]const u8 = null };

        kept: ?Kept = null,
        /// Where a failure's words are composed; the kept bar and page may point into it.
        text: [capacity]u8 = undefined,

        /// Releases the kept failure, whose words may point into the buffer this composes over.
        pub fn compose(self: *Self) std.Io.Writer {
            self.kept = null;
            return .fixed(&self.text);
        }

        pub fn hold(self: *Self, kept: Kept) void {
            self.kept = kept;
        }

        pub fn release(self: *Self) void {
            self.kept = null;
        }

        /// The kept failure, while the `submitted` submission is still in `state`.
        pub fn current(self: *const Self, submitted: [36]u8, state: submission.State) ?Kept {
            const kept = self.kept orelse return null;
            return if (kept.state == state and std.mem.eql(u8, &kept.key, &submitted)) kept else null;
        }
    };
}

test "a held failure shows only while its submission stays in the state it failed in" {
    var failures: Hold(32) = .{};
    const failed: [36]u8 = @splat('a');
    const other: [36]u8 = @splat('b');
    try std.testing.expect(failures.current(failed, .rejected) == null);
    var writer = failures.compose();
    try writer.writeAll("Input rejected");
    failures.hold(.{ .key = failed, .state = .rejected, .bar = .{ .say = .attention(writer.buffered()), .key = .discard } });
    try std.testing.expectEqualStrings("Input rejected", failures.current(failed, .rejected).?.bar.say.words);
    try std.testing.expect(failures.current(other, .rejected) == null);
    try std.testing.expect(failures.current(failed, .not_started) == null);
    failures.release();
    try std.testing.expect(failures.current(failed, .rejected) == null);
    failures.hold(.{ .key = failed, .state = .rejected, .bar = .{ .say = .attention("static"), .key = .discard } });
    _ = failures.compose();
    try std.testing.expect(failures.current(failed, .rejected) == null);
}

fn keyWords(action: Key) []const u8 {
    return switch (action) {
        .retry => retry_words,
        .discard => "/discard",
        .status => "details",
    };
}

pub const Presentation = struct {
    note: ?Say = null,
    status: ?Say = null,
    action: ?Key = null,
    action_words: []const u8 = "",
    recovery_notice: []const u8 = "",
    details: bool = false,
    details_available: bool = false,
    repair_details: bool = false,
    in_flight: bool = false,
};

pub const rejection_suffix = " · " ++ keyWords(.discard);
pub const too_large: Say = .attention("Environment too large; nothing sent · " ++ keyWords(.status));

pub fn writeUnserved(writer: *std.Io.Writer, provider: ?@import("connection.zig").Name) !void {
    const shown = if (provider) |name| if (@import("provider_route.zig").builtInOf(name)) |built_in| built_in.facts().shown else name.slice() else "This Session's provider";
    try writer.print("{s}{s}", .{ shown, unserved_advice });
}

const unserved_advice = " isn't served by this Host. Check rui host settings, then rui host pause and rui host start.";
pub const unserved_capacity = blk: {
    var longest: usize = "This Session's provider".len;
    for (std.meta.tags(protocol.Provider)) |provider| longest = @max(longest, provider.facts().shown.len);
    longest = @max(longest, @import("connection.zig").max_name_bytes);
    break :blk longest + unserved_advice.len;
};

pub const max_line_bytes = @max(
    "Decision rejected: ".len + 4 * protocol.max_code_bytes + rejection_suffix.len,
    unserved_capacity + rejection_suffix.len,
    too_large.words.len,
);

pub fn presentation(opening: bool, waiting: bool, held: ?Held) Presentation {
    var result: Presentation = .{};
    if (held) |original| {
        const shown: struct { line: ?Say, action: ?Key } = if (original.failure) |failure|
            .{ .line = failure.say, .action = failure.key }
        else switch (original.state) {
            .not_started => .{ .line = .quiet("Not sent · " ++ comptime keyWords(.retry)), .action = .retry },
            .submitting => .{ .line = switch (original.kind) {
                .message => null,
                .decision => .quiet("Sending…"),
                .session_retry => .quiet("Retrying…"),
            }, .action = null },
            .unconfirmed => .{ .line = switch (original.kind) {
                .decision => .attention("Decision not confirmed · " ++ comptime keyWords(.retry)),
                .session_retry => .attention("Retry not confirmed · " ++ comptime keyWords(.retry)),
                .message => .quiet("Not confirmed · " ++ comptime keyWords(.retry)),
            }, .action = .retry },
            .rejected => .{ .line = .quiet("Rejected · " ++ comptime keyWords(.discard)), .action = .discard },
        };
        if (original.kind == .message) result.note = shown.line else result.status = shown.line;
        result.action = shown.action;
        result.action_words = if (shown.action) |action| keyWords(action) else "";
        result.recovery_notice = if (shown.action) |action| switch (action) {
            .retry => keymap.retry_hint,
            .discard => keyWords(.discard),
            .status => "alt+d details",
        } else "";
        if (original.failure) |failure| std.debug.assert(std.mem.endsWith(u8, failure.say.words, keyWords(failure.key)));
        result.details = original.state != .submitting;
        result.details_available = true;
        result.repair_details = result.details and original.failure != null and shown.action == .status;
        result.in_flight = original.kind != .message and original.state == .submitting;
    }
    if (opening) {
        result.status = .quiet("Opening…");
        result.in_flight = true;
    } else if (waiting) {
        result.status = .quiet("");
        result.in_flight = false;
    }
    return result;
}

pub fn key(held: Held) ?Key {
    return presentation(false, false, held).action;
}

pub const Action = struct {
    preview: bool,
    visible: bool,
    reason: bool,
};

pub fn decision(action: Action) Say {
    if (action.preview) return .attention("Action exceeds in-app preview. Approval disabled.");
    return .attention(if (action.visible) "Action needs a decision; Esc returns to the choice." else "Action needs a decision; Esc returns to it.");
}

pub const reason_not_ready: Say = .attention("Not ready; nothing denied · " ++ ConsentPolicy.deny_words);

pub const Refusal = @import("session_keys.zig").Facts.Send.Refusal;

pub const Busy = struct {
    refusal: ?Refusal,
    held: ?Held,
    action: ?Action,
    letter: bool,
};

pub const host_not_ready: Say = .attention("Host not ready.");
pub const opening_not_ready: Say = .attention("Chat still opening.");
pub const saving_not_ready: Say = .attention("Chat info still saving.");

pub fn busy(facts: Busy) Say {
    if (facts.refusal) |refusal| switch (refusal) {
        .command => return .attention("Command still running."),
        .saving => return saving_not_ready,
        .upgrade => unreachable,
        .rejected => return .attention("Original rejected. Keep editing; /discard releases it."),
        .host => return host_not_ready,
        .opening => return opening_not_ready,
        .preparing => return .attention("Action needs a decision."),
        .submitting => {},
    };
    if (facts.action) |action| {
        if (!action.reason) return decision(action);
        return if (facts.letter) .attention("Use ←→ and Enter to choose; a message denies the call.") else reason_not_ready;
    }
    if (facts.held) |held| if (held.kind == .decision) return .attention("Decision pending. Keep editing; Ctrl-R retries that decision.");
    return .attention("Input still pending. Keep editing; Ctrl-R retries the original.");
}

pub const Close = union(enum) { leave, stay: []const u8 };

pub fn close(held: ?submission.State, published: bool, draft_empty: bool) Close {
    if (held) |state| switch (state) {
        .not_started => return .{ .stay = "Esc returns to the overview once Ctrl-R retries the original." },
        .submitting => return .{ .stay = "Esc returns to the overview once the original is confirmed." },
        .unconfirmed => if (!published) return .{ .stay = "Esc returns to the overview once Ctrl-R retries the original." },
        .rejected => {},
    };
    return if (draft_empty) .leave else .{ .stay = "Esc returns to the overview once the draft is empty." };
}

pub fn follow(held: ?submission.State, published: bool, draft_empty: bool, action: bool, command: bool) Close {
    if (action) return .{ .stay = "Links open once the Action is decided." };
    if (command) return .{ .stay = "Links open once the command ends." };
    return close(held, published, draft_empty);
}

test "SUI-14 a held original fixes its slot, action, details and in-flight over every kind and state, and opening or waiting supersedes it" {
    try std.testing.expectEqualDeep(Presentation{}, presentation(false, false, null));
    for (std.enums.values(submission.Kind)) |kind| {
        for ([_]submission.State{ .not_started, .submitting, .unconfirmed, .rejected }) |state| {
            const held: Held = .{ .kind = kind, .state = state };
            const shown = presentation(false, false, held);
            try std.testing.expect(shown.details_available);
            try std.testing.expectEqual(state != .submitting, shown.details);
            try std.testing.expect(!shown.repair_details);
            try std.testing.expectEqual(kind != .message and state == .submitting, shown.in_flight);
            const words: ?[]const u8 = switch (state) {
                .not_started => "Not sent · ctrl+r retries original",
                .submitting => switch (kind) {
                    .message => null,
                    .decision => "Sending…",
                    .session_retry => "Retrying…",
                },
                .unconfirmed => switch (kind) {
                    .message => "Not confirmed · ctrl+r retries original",
                    .decision => "! Decision not confirmed · ctrl+r retries original",
                    .session_retry => "! Retry not confirmed · ctrl+r retries original",
                },
                .rejected => "Rejected · /discard",
            };
            const line = if (kind == .message) shown.note else shown.status;
            try std.testing.expectEqual(words == null, line == null);
            try say_text.expectOptional(words, line);
            try std.testing.expect((if (kind == .message) shown.status else shown.note) == null);
            const action: ?Key = switch (state) {
                .not_started, .unconfirmed => .retry,
                .submitting => null,
                .rejected => .discard,
            };
            try std.testing.expectEqual(action, shown.action);
            try std.testing.expectEqual(action, key(held));
        }
        const refused: Held = .{ .kind = kind, .state = .not_started, .failure = .{ .say = too_large, .key = .status } };
        const shown = presentation(false, false, refused);
        try say_text.expect(too_large, (if (kind == .message) shown.note else shown.status).?);
        try std.testing.expect(shown.details and shown.details_available and shown.repair_details);
        try std.testing.expectEqual(@as(?Key, .status), shown.action);
        try std.testing.expectEqual(@as(?Key, .status), key(refused));
        const opening = presentation(true, true, refused);
        try say_text.expect("Opening…", opening.status.?);
        try std.testing.expect(opening.in_flight);
        if (kind == .message) try say_text.expect(too_large, opening.note.?);
        const waiting = presentation(false, true, refused);
        try say_text.expect("", waiting.status.?);
        try std.testing.expect(!waiting.in_flight);
    }
}

fn expectAttention(words: []const u8, said: Say) !void {
    try std.testing.expectEqualStrings(words, said.words);
    try std.testing.expect(said.tone == .attention);
}

test "Enter in the draft says the most pressing reason it sent nothing" {
    const reason: Action = .{ .preview = false, .visible = true, .reason = true };
    const rejected: Held = .{ .kind = .message, .state = .rejected };
    const pending: Held = .{ .kind = .decision, .state = .unconfirmed };
    const cases = [_]struct { Busy, []const u8 }{
        .{ .{ .refusal = .command, .held = rejected, .action = reason, .letter = false }, "Command still running." },
        .{ .{ .refusal = .rejected, .held = rejected, .action = reason, .letter = false }, "Original rejected. Keep editing; /discard releases it." },
        .{ .{ .refusal = .preparing, .held = pending, .action = reason, .letter = false }, "Action needs a decision." },
        .{ .{ .refusal = null, .held = pending, .action = reason, .letter = false }, reason_not_ready.words },
        .{ .{ .refusal = null, .held = null, .action = reason, .letter = true }, "Use ←→ and Enter to choose; a message denies the call." },
        .{ .{ .refusal = null, .held = null, .action = .{ .preview = false, .visible = false, .reason = false }, .letter = true }, "Action needs a decision; Esc returns to it." },
        .{ .{ .refusal = null, .held = pending, .action = null, .letter = true }, "Decision pending. Keep editing; Ctrl-R retries that decision." },
        .{ .{ .refusal = .submitting, .held = .{ .kind = .message, .state = .unconfirmed }, .action = null, .letter = false }, "Input still pending. Keep editing; Ctrl-R retries the original." },
    };
    for (cases) |case| try expectAttention(case[1], busy(case[0]));
    try std.testing.expect(reason_not_ready.tone == .attention);
    try std.testing.expect(std.mem.indexOf(u8, reason_not_ready.words, ConsentPolicy.deny_words) != null);
}

test "every way Enter is refused names its own reason, whatever original or Action is held" {
    const Send = @import("session_keys.zig").Facts.Send;
    const helds = [_]?Held{ null, .{ .kind = .message, .state = .unconfirmed }, .{ .kind = .decision, .state = .unconfirmed }, .{ .kind = .message, .state = .rejected } };
    const actions = [_]?Action{ null, .{ .preview = false, .visible = true, .reason = true }, .{ .preview = true, .visible = false, .reason = false } };
    var bits: u8 = 0;
    while (true) : (bits += 1) {
        const send: Send = .{ .command_active = bits & 1 != 0, .upgrade = bits & 2 != 0, .saving = bits & 4 != 0, .rejected = bits & 8 != 0, .host_held = bits & 16 != 0, .opening = bits & 32 != 0, .preparing = bits & 64 != 0, .submitting = bits & 128 != 0 };
        errdefer std.debug.print("send={any}\n", .{send});
        try std.testing.expectEqual(bits == 0, send.allowed());
        const expected: ?[]const u8 = if (send.command_active)
            "Command still running."
        else if (send.upgrade)
            null
        else if (send.saving)
            saving_not_ready.words
        else if (send.rejected)
            "Original rejected. Keep editing; /discard releases it."
        else if (send.host_held)
            host_not_ready.words
        else if (send.opening)
            opening_not_ready.words
        else if (send.preparing)
            "Action needs a decision."
        else
            null;
        if (expected) |words| for (helds) |held| for (actions) |action| for ([_]bool{ false, true }) |letter| {
            try expectAttention(words, busy(.{ .refusal = send.refusal(), .held = held, .action = action, .letter = letter }));
        };
        if (send.refusal() == .submitting) {
            try expectAttention("Input still pending. Keep editing; Ctrl-R retries the original.", busy(.{ .refusal = .submitting, .held = null, .action = null, .letter = false }));
            try expectAttention("Decision pending. Keep editing; Ctrl-R retries that decision.", busy(.{ .refusal = .submitting, .held = helds[2], .action = null, .letter = false }));
        }
        if (bits == std.math.maxInt(u8)) break;
    }
    for ([_]Say{ host_not_ready, opening_not_ready, saving_not_ready }) |said| try std.testing.expect(said.sign().len + said.words.len <= 46);
}

test "a waiting Action that is a preview says it is decided in the shell, whether or not it is on screen" {
    for ([_]bool{ false, true }) |visible| {
        try expectAttention("Action exceeds in-app preview. Approval disabled.", decision(.{ .preview = true, .visible = visible, .reason = false }));
    }
    try expectAttention("Action needs a decision; Esc returns to the choice.", decision(.{ .preview = false, .visible = true, .reason = false }));
}

test "Esc leaves the settled view with an empty draft unless the held original is not yet saved" {
    for ([_]?submission.State{ null, .unconfirmed, .rejected }) |held| {
        try std.testing.expectEqual(Close.leave, close(held, true, true));
        try std.testing.expectEqualStrings("Esc returns to the overview once the draft is empty.", close(held, true, false).stay);
    }
    try std.testing.expectEqualStrings("Esc returns to the overview once Ctrl-R retries the original.", close(.unconfirmed, false, true).stay);
    for ([_]bool{ false, true }) |empty| {
        try std.testing.expectEqualStrings("Esc returns to the overview once Ctrl-R retries the original.", close(.not_started, false, empty).stay);
        try std.testing.expectEqualStrings("Esc returns to the overview once the original is confirmed.", close(.submitting, false, empty).stay);
    }
}

test "SUI-14 message and decision notices retain their placement during opening and waiting" {
    const Case = struct {
        held: Held,
        note: ?[]const u8,
        status: ?[]const u8,
        action: ?Key,
        details: bool,
        in_flight: bool,
    };
    const cases = [_]Case{
        .{ .held = .{ .kind = .message, .state = .not_started }, .note = "Not sent · ctrl+r retries original", .status = null, .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .submitting }, .note = null, .status = null, .action = null, .details = false, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .unconfirmed }, .note = "Not confirmed · ctrl+r retries original", .status = null, .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .rejected }, .note = "Rejected · /discard", .status = null, .action = .discard, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .not_started }, .note = null, .status = "Not sent · ctrl+r retries original", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .submitting }, .note = null, .status = "Sending…", .action = null, .details = false, .in_flight = true },
        .{ .held = .{ .kind = .decision, .state = .unconfirmed }, .note = null, .status = "! Decision not confirmed · ctrl+r retries original", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .rejected }, .note = null, .status = "Rejected · /discard", .action = .discard, .details = true, .in_flight = false },
    };
    const checkText = say_text.expectOptional;
    for (cases) |case| {
        for ([_]bool{ false, true }) |opening| {
            for ([_]bool{ false, true }) |waiting| {
                const shown = presentation(opening, waiting, case.held);
                try checkText(case.note, shown.note);
                try checkText(if (opening) "Opening…" else if (waiting) "" else case.status, shown.status);
                try std.testing.expectEqual(case.action, shown.action);
                if (!opening and !waiting) if (case.action) |action| {
                    try std.testing.expectEqualStrings(keyWords(action), shown.action_words);
                    const line = (if (shown.note) |note| note else shown.status.?).words;
                    try std.testing.expect(std.mem.endsWith(u8, line, keyWords(action)));
                    try std.testing.expect(std.mem.endsWith(u8, line[0 .. line.len - keyWords(action).len], " · "));
                } else try std.testing.expectEqualStrings("", shown.action_words);
                try std.testing.expectEqual(case.details, shown.details);
                try std.testing.expect(shown.details_available);
                try std.testing.expect(!shown.repair_details);
                try std.testing.expectEqual(if (opening) true else if (waiting) false else case.in_flight, shown.in_flight);
            }
        }
    }
}

pub const Departure = struct { store: []const u8, opened: ?[]const u8, action: ?u64 };

pub fn writeDeparture(writer: *std.Io.Writer, facts: Departure) !void {
    try writer.writeAll("\nYour chats keep working while you are away.\nCome back with: rui\n");
    if (facts.opened) |session| {
        try writer.writeAll("Resume: rui session resume --store ");
        try Text.writeShellWord(writer, facts.store);
        try Text.writeShellSession(writer, session, true);
        try writer.writeByte('\n');
        if (facts.action) |id| {
            try writer.writeAll("Pending Action: inspect the complete proposal before deciding.\n");
            for ([_][]const u8{ "inspect", "allow", "deny" }) |command| {
                try writer.print("rui action {s} --store ", .{command});
                try Text.writeShellWord(writer, facts.store);
                try Text.writeShellSession(writer, session, false);
                try writer.print(" --action {d}\n", .{id});
            }
        }
    } else {
        try writer.writeAll("Overview: rui --store ");
        try Text.writeShellWord(writer, facts.store);
        try writer.writeByte('\n');
    }
}

test "SUI-62 departure names the Store, the Session and the pending Action" {
    const decodeWord = struct {
        fn decode(text: []const u8, out: []u8) !struct { value: []const u8, end: usize } {
            if (!std.mem.startsWith(u8, text, "$'")) return error.NotQuotedWord;
            var index: usize = 2;
            var length: usize = 0;
            while (true) {
                if (index >= text.len) return error.UnterminatedWord;
                const byte = text[index];
                if (byte == '\'') return .{ .value = out[0..length], .end = index + 1 };
                if (byte == '\\') {
                    if (index + 1 >= text.len) return error.UnterminatedWord;
                    const escaped = text[index + 1];
                    if (escaped == '\\' or escaped == '\'') {
                        out[length] = escaped;
                        index += 2;
                    } else {
                        if (index + 4 > text.len) return error.UnterminatedWord;
                        out[length] = try std.fmt.parseInt(u8, text[index + 1 .. index + 4], 8);
                        index += 4;
                    }
                } else {
                    out[length] = byte;
                    index += 1;
                }
                length += 1;
            }
        }
    }.decode;
    var storage: [64 * 1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    const ordinary = "\nYour chats keep working while you are away.\nCome back with: rui\n";
    try writeDeparture(&out, .{ .store = "/s", .opened = "k7m2qx", .action = 7 });
    try std.testing.expectEqualStrings(ordinary ++
        "Resume: rui session resume --store $'/s' k7m2qx\n" ++
        "Pending Action: inspect the complete proposal before deciding.\n" ++
        "rui action inspect --store $'/s' --session k7m2qx --action 7\n" ++
        "rui action allow --store $'/s' --session k7m2qx --action 7\n" ++
        "rui action deny --store $'/s' --session k7m2qx --action 7\n", out.buffered());
    out.end = 0;
    try writeDeparture(&out, .{ .store = "/s", .opened = "k7m2qx", .action = null });
    try std.testing.expectEqualStrings(ordinary ++ "Resume: rui session resume --store $'/s' k7m2qx\n", out.buffered());
    out.end = 0;
    try writeDeparture(&out, .{ .store = "/s", .opened = null, .action = 7 });
    try std.testing.expectEqualStrings(ordinary ++ "Overview: rui --store $'/s'\n", out.buffered());

    const hostile_store = "it's a \\ \n\xe2\x80\xae ";
    var long_buffer: [4095]u8 = undefined;
    for (&long_buffer, 0..) |*byte, index| byte.* = "a'\\\n "[index % 5];
    const long_store: []const u8 = &long_buffer;
    const stores = [_][]const u8{ "/plain/store", "/with space", "/quote'd", hostile_store, long_store };
    const sessions = [_][]const u8{ "k7m2qx", "09azvw" };
    const actions = [_]?u64{ null, 7, std.math.maxInt(u64) };
    for (stores) |store| for (sessions) |session| for (actions) |action| {
        out.end = 0;
        try writeDeparture(&out, .{ .store = store, .opened = session, .action = action });
        var rest = out.buffered()[ordinary.len..];
        var decoded: [4096]u8 = undefined;
        const resume_prefix = "Resume: rui session resume --store ";
        try std.testing.expect(std.mem.startsWith(u8, rest, resume_prefix));
        const resumed = try decodeWord(rest[resume_prefix.len..], &decoded);
        try std.testing.expectEqualSlices(u8, store, resumed.value);
        rest = rest[resume_prefix.len + resumed.end ..];
        try std.testing.expectEqual(@as(u8, ' '), rest[0]);
        try std.testing.expectEqualStrings(session, rest[1 .. 1 + session.len]);
        rest = rest[1 + session.len ..];
        try std.testing.expectEqual(@as(u8, '\n'), rest[0]);
        rest = rest[1..];
        if (action) |id| {
            try std.testing.expect(std.mem.startsWith(u8, rest, "Pending Action: inspect the complete proposal before deciding.\n"));
            rest = rest["Pending Action: inspect the complete proposal before deciding.\n".len..];
            for ([_][]const u8{ "inspect", "allow", "deny" }) |command| {
                const command_prefix = try std.fmt.allocPrint(std.testing.allocator, "rui action {s} --store ", .{command});
                defer std.testing.allocator.free(command_prefix);
                try std.testing.expect(std.mem.startsWith(u8, rest, command_prefix));
                const word = try decodeWord(rest[command_prefix.len..], &decoded);
                try std.testing.expectEqualSlices(u8, store, word.value);
                rest = rest[command_prefix.len + word.end ..];
                try std.testing.expect(std.mem.startsWith(u8, rest, " --session "));
                rest = rest[" --session ".len..];
                try std.testing.expectEqualStrings(session, rest[0..session.len]);
                rest = rest[session.len..];
                const action_text = try std.fmt.allocPrint(std.testing.allocator, " --action {d}\n", .{id});
                defer std.testing.allocator.free(action_text);
                try std.testing.expect(std.mem.startsWith(u8, rest, action_text));
                rest = rest[action_text.len..];
            }
        }
        try std.testing.expectEqual(@as(usize, 0), rest.len);
    };

    for (stores) |store| {
        out.end = 0;
        try writeDeparture(&out, .{ .store = store, .opened = null, .action = null });
        var decoded: [4096]u8 = undefined;
        const prefix = "Overview: rui --store ";
        const rest = out.buffered()[ordinary.len..];
        try std.testing.expect(std.mem.startsWith(u8, rest, prefix));
        const word = try decodeWord(rest[prefix.len..], &decoded);
        try std.testing.expectEqualSlices(u8, store, word.value);
        try std.testing.expectEqualStrings("\n", rest[prefix.len + word.end ..]);
    }
}

test "a refused chat Message names its unserved provider and the settings fix" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeUnserved(&writer, @import("connection.zig").Name.parse("openai"));
    try std.testing.expectEqualStrings("OpenAI isn't served by this Host. Check rui host settings, then rui host pause and rui host start.", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    try writeUnserved(&writer, null);
    try std.testing.expectEqualStrings("This Session's provider isn't served by this Host. Check rui host settings, then rui host pause and rui host start.", writer.buffered());
}

test "SUI-172 a held original's line draws the sign from its tone: a failure or unconfirmed control needs attention" {
    for (std.enums.values(submission.Kind)) |kind| {
        for ([_]submission.State{ .not_started, .submitting, .unconfirmed, .rejected }) |state| {
            const shown = presentation(false, false, .{ .kind = kind, .state = state });
            const line = (if (kind == .message) shown.note else shown.status) orelse continue;
            try std.testing.expect(!std.mem.startsWith(u8, line.words, "!"));
            try std.testing.expectEqualStrings(if (kind != .message and state == .unconfirmed) "! " else "", line.sign());
        }
        const refused = presentation(false, false, .{ .kind = kind, .state = .rejected, .failure = .{ .say = too_large, .key = .status } });
        const line = (if (kind == .message) refused.note else refused.status).?;
        try std.testing.expect(!std.mem.startsWith(u8, line.words, "!"));
        try std.testing.expectEqualStrings("! ", line.sign());
    }
    var buffer: [unserved_capacity]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeUnserved(&writer, null);
    try std.testing.expect(!std.mem.startsWith(u8, writer.buffered(), "!"));
}
