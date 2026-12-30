const std = @import("std");
const submission = @import("submission_state.zig");
const Text = @import("TerminalText.zig");
const protocol = @import("protocol.zig");
const Say = @import("marks.zig").Say;
const keymap = @import("keymap.zig");
const say_text = @import("testing/say_text.zig");

const retry_words = keymap.retry_hint ++ " original";

pub const Held = struct { kind: submission.Kind, state: submission.State, failure: ?Failure = null };

pub const Failure = struct { say: Say, key: Key };

pub const Key = enum {
    retry,
    discard,
    status,

    pub fn words(self: Key, form: enum { full, compact }) []const u8 {
        return if (form == .compact and self == .retry) keymap.retry_hint else keyWords(self);
    }
};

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
    details: bool = false,
    details_available: bool = false,
    in_flight: bool = false,
    decision_pending: bool = false,
    repair: bool = false,
};

const rejection_suffix = " · " ++ keyWords(.discard);
pub const too_large: Say = .attention("Environment too large; nothing sent · " ++ keyWords(.status));

pub const Rejection = union(enum) {
    unserved: ?@import("connection.zig").Name,
    code: struct { kind: submission.Kind, code: []const u8 },
};

pub fn writeRejection(writer: *std.Io.Writer, why: Rejection) !void {
    switch (why) {
        .unserved => |provider| try writeUnserved(writer, provider),
        .code => |refused| {
            try writer.writeAll(switch (refused.kind) {
                .decision => "Decision rejected: ",
                .message => "Input rejected: ",
                .session_retry => "Retry rejected: ",
            });
            var text: Text = .{ .mode = .line };
            try text.feed(writer, refused.code);
            try text.finish(writer);
        },
    }
    try writer.writeAll(rejection_suffix);
}

fn writeUnserved(writer: *std.Io.Writer, provider: ?@import("connection.zig").Name) !void {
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

pub const Approval = union(enum) {
    none,
    here: struct { visible: bool },
    elsewhere: struct { stoppable: bool },

    fn guidance(self: Approval, comptime prefix: []const u8) Say {
        const words = prefix ++ "Decide in another viewer";
        return switch (self) {
            .none => unreachable,
            .here => |card| if (prefix.len == 0) decision(card.visible) else .attention(prefix ++ comptime keyWords(.status)),
            .elsewhere => |other| .attention(if (other.stoppable) words ++ " · " ++ @import("session_line.zig").stop_hint else words),
        };
    }
};

pub fn presentation(opening: bool, approval: Approval, held: ?Held) Presentation {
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
        if (original.failure) |failure| {
            std.debug.assert(std.mem.endsWith(u8, failure.say.words, keyWords(failure.key)));
            result.repair = failure.key == .status;
        }
        result.details = original.state != .submitting;
        result.details_available = true;
        result.in_flight = original.kind != .message and original.state == .submitting;
        result.decision_pending = original.kind == .decision and switch (original.state) {
            .submitting, .unconfirmed => true,
            .not_started, .rejected => false,
        };
    }
    if (approval != .none and result.action == .retry) {
        const original = held.?;
        const unsent = original.state == .not_started;
        result.action = .status;
        if (original.kind == .message) result.note = .quiet(if (unsent) "Not sent · " ++ comptime keyWords(.status) else "Not confirmed · " ++ comptime keyWords(.status));
        result.status = switch (original.kind) {
            .message => approval.guidance(""),
            .decision => if (unsent) approval.guidance("Decision not sent · ") else approval.guidance("Decision not confirmed · "),
            .session_retry => if (unsent) approval.guidance("Retry not sent · ") else approval.guidance("Retry not confirmed · "),
        };
    } else if (approval == .here) {
        result.status = .quiet("");
        result.in_flight = false;
    }
    if (opening) {
        result.status = .quiet("Opening…");
        result.in_flight = true;
    }
    return result;
}

pub const preview_limit: Say = .attention("Action exceeds in-app preview. Approval disabled.");

pub fn decision(visible: bool) Say {
    return .attention(if (visible) "Action needs a decision; esc returns to the choice." else "Action needs a decision; esc returns to it.");
}

pub const Refusal = @import("session_keys.zig").Facts.Send.Refusal;

pub const Busy = struct {
    refusal: ?Refusal,
    held: ?Held,
};

pub const host_not_ready: Say = .attention("Host not ready.");
pub const switch_rejection = "Input ignored while opening chat.";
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
    if (facts.held) |held| if (held.kind == .decision) return .attention("Decision pending. Keep editing; ctrl+r retries that decision.");
    return .attention("Input still pending. Keep editing; ctrl+r retries the original.");
}

pub const Close = union(enum) { leave, stay: []const u8 };

pub fn close(held: ?submission.State, published: bool, draft_empty: bool) Close {
    if (held) |state| switch (state) {
        .not_started => return .{ .stay = "Esc returns to the overview once ctrl+r retries the original." },
        .submitting => return .{ .stay = "Esc returns to the overview once the original is confirmed." },
        .unconfirmed => if (!published) return .{ .stay = "Esc returns to the overview once ctrl+r retries the original." },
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
    try std.testing.expectEqualDeep(Presentation{}, presentation(false, .none, null));
    for (std.enums.values(submission.Kind)) |kind| {
        for ([_]submission.State{ .not_started, .submitting, .unconfirmed, .rejected }) |state| {
            const held: Held = .{ .kind = kind, .state = state };
            const shown = presentation(false, .none, held);
            try std.testing.expect(shown.details_available);
            try std.testing.expectEqual(state != .submitting, shown.details);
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
            try std.testing.expectEqual(kind == .decision and (state == .submitting or state == .unconfirmed), shown.decision_pending);
        }
        const refused: Held = .{ .kind = kind, .state = .not_started, .failure = .{ .say = too_large, .key = .status } };
        const shown = presentation(false, .none, refused);
        try say_text.expect(too_large, (if (kind == .message) shown.note else shown.status).?);
        try std.testing.expect(shown.details and shown.details_available);
        try std.testing.expectEqualStrings("details", shown.action.?.words(.compact));
        try std.testing.expectEqual(@as(?Key, .status), shown.action);
        try std.testing.expect(!shown.decision_pending);
        const opening = presentation(true, .{ .here = .{ .visible = true } }, refused);
        try say_text.expect("Opening…", opening.status.?);
        try std.testing.expect(opening.in_flight);
        if (kind == .message) try say_text.expect(too_large, opening.note.?);
        const waiting = presentation(false, .{ .here = .{ .visible = true } }, refused);
        try say_text.expect("", waiting.status.?);
        try std.testing.expect(!waiting.in_flight);
    }
}

fn expectAttention(words: []const u8, said: Say) !void {
    try std.testing.expectEqualStrings(words, said.words);
    try std.testing.expect(said.tone == .attention);
}

test "every way Enter is refused names its own reason, whatever original is held" {
    const Send = @import("session_keys.zig").Facts.Send;
    const helds = [_]?Held{ null, .{ .kind = .message, .state = .unconfirmed }, .{ .kind = .decision, .state = .unconfirmed }, .{ .kind = .message, .state = .rejected } };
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
        if (expected) |words| for (helds) |held| {
            try expectAttention(words, busy(.{ .refusal = send.refusal(), .held = held }));
        };
        if (send.refusal() == .submitting) {
            try expectAttention("Input still pending. Keep editing; ctrl+r retries the original.", busy(.{ .refusal = .submitting, .held = null }));
            try expectAttention("Decision pending. Keep editing; ctrl+r retries that decision.", busy(.{ .refusal = .submitting, .held = helds[2] }));
        }
        if (bits == std.math.maxInt(u8)) break;
    }
    for ([_]Say{ host_not_ready, opening_not_ready, saving_not_ready }) |said| try std.testing.expect(said.sign().len + said.words.len <= 46);
}

test "Esc leaves the settled view with an empty draft unless the held original is not yet saved" {
    for ([_]?submission.State{ null, .unconfirmed, .rejected }) |held| {
        try std.testing.expectEqual(Close.leave, close(held, true, true));
        try std.testing.expectEqualStrings("Esc returns to the overview once the draft is empty.", close(held, true, false).stay);
    }
    try std.testing.expectEqualStrings("Esc returns to the overview once ctrl+r retries the original.", close(.unconfirmed, false, true).stay);
    for ([_]bool{ false, true }) |empty| {
        try std.testing.expectEqualStrings("Esc returns to the overview once ctrl+r retries the original.", close(.not_started, false, empty).stay);
        try std.testing.expectEqualStrings("Esc returns to the overview once the original is confirmed.", close(.submitting, false, empty).stay);
    }
}

test "SUI-14 message and decision notices retain their placement during opening and waiting" {
    const Case = struct {
        held: Held,
        note: ?[]const u8,
        status: ?[]const u8,
        waiting_note: ?[]const u8 = null,
        waiting_status: []const u8 = "",
        action: ?Key,
        details: bool,
        in_flight: bool,
    };
    const cases = [_]Case{
        .{ .held = .{ .kind = .message, .state = .not_started }, .note = "Not sent · ctrl+r retries original", .status = null, .waiting_note = "Not sent · details", .waiting_status = "! Action needs a decision; esc returns to the choice.", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .submitting }, .note = null, .status = null, .action = null, .details = false, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .unconfirmed }, .note = "Not confirmed · ctrl+r retries original", .status = null, .waiting_note = "Not confirmed · details", .waiting_status = "! Action needs a decision; esc returns to the choice.", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .message, .state = .rejected }, .note = "Rejected · /discard", .status = null, .action = .discard, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .not_started }, .note = null, .status = "Not sent · ctrl+r retries original", .waiting_status = "! Decision not sent · details", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .submitting }, .note = null, .status = "Sending…", .action = null, .details = false, .in_flight = true },
        .{ .held = .{ .kind = .decision, .state = .unconfirmed }, .note = null, .status = "! Decision not confirmed · ctrl+r retries original", .waiting_status = "! Decision not confirmed · details", .action = .retry, .details = true, .in_flight = false },
        .{ .held = .{ .kind = .decision, .state = .rejected }, .note = null, .status = "Rejected · /discard", .action = .discard, .details = true, .in_flight = false },
    };
    const checkText = say_text.expectOptional;
    for (cases) |case| {
        for ([_]bool{ false, true }) |opening| {
            for ([_]bool{ false, true }) |waiting| {
                const shown = presentation(opening, if (waiting) .{ .here = .{ .visible = true } } else .none, case.held);
                try checkText(if (waiting) case.waiting_note orelse case.note else case.note, shown.note);
                try checkText(if (opening) "Opening…" else if (waiting) case.waiting_status else case.status, shown.status);
                try std.testing.expectEqual(if (waiting and case.action == .retry) Key.status else case.action, shown.action);
                if (!opening and !waiting) if (case.action) |action| {
                    try std.testing.expectEqualStrings(if (action == .retry) "ctrl+r retries" else "/discard", action.words(.compact));
                    const line = (if (shown.note) |note| note else shown.status.?).words;
                    try std.testing.expect(std.mem.endsWith(u8, line, keyWords(action)));
                    try std.testing.expect(std.mem.endsWith(u8, line[0 .. line.len - keyWords(action).len], " · "));
                };
                try std.testing.expectEqual(case.details, shown.details);
                try std.testing.expect(shown.details_available);
                try std.testing.expectEqual(if (opening) true else if (waiting) false else case.in_flight, shown.in_flight);
            }
        }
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
            const shown = presentation(false, .none, .{ .kind = kind, .state = state });
            const line = (if (kind == .message) shown.note else shown.status) orelse continue;
            try std.testing.expect(!std.mem.startsWith(u8, line.words, "!"));
            try std.testing.expectEqualStrings(if (kind != .message and state == .unconfirmed) "! " else "", line.sign());
        }
        const refused = presentation(false, .none, .{ .kind = kind, .state = .rejected, .failure = .{ .say = too_large, .key = .status } });
        const line = (if (kind == .message) refused.note else refused.status).?;
        try std.testing.expect(!std.mem.startsWith(u8, line.words, "!"));
        try std.testing.expectEqualStrings("! ", line.sign());
    }
    var buffer: [unserved_capacity]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeUnserved(&writer, null);
    try std.testing.expect(!std.mem.startsWith(u8, writer.buffered(), "!"));
}

test "a refused send names what was refused by its kind, or the unserved provider, then how to discard it" {
    for ([_]struct { Rejection, []const u8 }{
        .{ .{ .code = .{ .kind = .message, .code = "busy" } }, "Input rejected: busy" },
        .{ .{ .code = .{ .kind = .decision, .code = "busy" } }, "Decision rejected: busy" },
        .{ .{ .code = .{ .kind = .session_retry, .code = "busy" } }, "Retry rejected: busy" },
        .{ .{ .code = .{ .kind = .message, .code = "x\x1b" } }, "Input rejected: x\\x1b" },
        .{ .{ .unserved = null }, "This Session's provider" ++ unserved_advice },
    }) |case| {
        errdefer std.debug.print("expected={s}\n", .{case[1]});
        var bytes: [max_line_bytes]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try writeRejection(&out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.buffered()[0 .. out.buffered().len - rejection_suffix.len]);
        try std.testing.expect(std.mem.endsWith(u8, out.buffered(), rejection_suffix));
    }
}
