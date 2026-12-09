//! What a typed conversation command does in this chat: run here, queue for the Host, or say why not.
//! Pure: no allocator, no I/O. The shell reads the facts, runs the answer and writes nothing of its own.

const std = @import("std");
const slash_commands = @import("slash_commands.zig");
const session_upgrade = @import("session_upgrade.zig");
const ArchiveState = @import("session_archive.zig").State;
const Say = @import("marks.zig").Say;
const say_text = @import("testing/say_text.zig");

const conversation = slash_commands.conversation;

/// What a queued command reads once it runs.
pub const Inspection = union(enum) { requests, command, copy: slash_commands.Copy };

pub const Command = union(enum) {
    new_session,
    model,
    archive,
    unarchive,
    pin: bool,
    inspection: Inspection,
    discard,
    recover: []const u8,
    misused: conversation.Name,
    unknown,
};

pub fn parse(text: []const u8) Command {
    const command = switch (conversation.parse(text)) {
        .unknown => return .unknown,
        .misused => |name| return .{ .misused = name },
        .command => |command| command,
    };
    return switch (command.name) {
        .new, .clear => .new_session,
        .model => .model,
        .archive => .archive,
        .unarchive => .unarchive,
        .pin => .{ .pin = true },
        .unpin => .{ .pin = false },
        .requests => .{ .inspection = .requests },
        .copy => .{ .inspection = .{ .copy = if (command.argument.len == 0) .answer else std.meta.stringToEnum(slash_commands.Copy, command.argument).? } },
        .setup, .result, .rename, .effort, .@"reload-skills", .@"reload-tools" => .{ .inspection = .command },
        .recover => .{ .recover = command.argument },
        .discard => .discard,
    };
}

pub const Facts = struct {
    upgrade: session_upgrade.Phase = .active,
    /// The chat's first message is not sent yet, so there is nothing to inspect.
    first_pending: bool = false,
    /// Null until the chat opens.
    archive_state: ?ArchiveState = .active,
    /// A sent message is held for a decision, so /recover has something to recover.
    held_submission: bool = false,
};

pub const Do = union(enum) {
    say: Say,
    new_session,
    model,
    archive,
    unarchive,
    pin: bool,
    /// Queue the typed line for the Host.
    queue,
    discard,
    recover: []const u8,
    usage: conversation.Name,
    unknown,
};

/// A typed line that changes the chat's configuration; `remember` keeps the effort it sets for the connection.
pub const Configure = struct { remember: bool };

pub fn configures(text: []const u8) ?Configure {
    return switch (conversation.parse(text)) {
        .command => |command| switch (command.name) {
            .effort => .{ .remember = true },
            .rename, .@"reload-skills" => .{ .remember = false },
            else => null,
        },
        else => null,
    };
}

/// How the chat runs a typed line, before `route` says what it does.
pub const Line = union(enum) {
    /// A configuring line waits while a save awaits Current, so it never overwrites that save (SUI-136).
    busy: Say,
    /// `clears`: the draft gives the line up once it runs, except under an Upgrade hold, where the line stays to send again.
    run: Run,

    pub const Run = struct {
        configure: ?Configure,
        clears: bool,

        /// A configuring line's save ends once its command ran, or failed, with no command left
        /// waiting; one still waiting ends the save when it completes.
        pub fn configureEnds(run: Run, command_waits: bool) bool {
            return run.configure != null and !command_waits;
        }
    };
};

pub fn lineRun(text: []const u8, saving: bool, upgrade: session_upgrade.Phase) Line {
    const configure = configures(text);
    if (configure != null and saving) return .{ .busy = .attention("Busy; try again shortly.") };
    return .{ .run = .{ .configure = configure, .clears = upgrade == .active } };
}

pub fn route(text: []const u8, facts: Facts) Do {
    const command = parse(text);
    switch (command) {
        // The Host admits these during an update itself.
        .archive, .unarchive, .pin => {},
        else => if (facts.upgrade != .active) return .{ .say = session_upgrade.refusal(facts.upgrade) },
    }
    return switch (command) {
        .new_session => .new_session,
        .model => .model,
        .archive => if (slash_commands.conversationArchiveEligible(.archive, facts.archive_state)) .archive else .{ .say = archiveRefusal(facts.archive_state, true) },
        .unarchive => if (slash_commands.conversationArchiveEligible(.unarchive, facts.archive_state)) .unarchive else .{ .say = archiveRefusal(facts.archive_state, false) },
        .pin => |pinned| .{ .pin = pinned },
        .inspection => if (facts.first_pending) .{ .say = .quiet("Available after the first message is sent.") } else .queue,
        .discard => .discard,
        .recover => |key| if (facts.held_submission) .{ .recover = key } else .unknown,
        .misused => |name| .{ .usage = name },
        .unknown => .unknown,
    };
}

/// What recovering does, from what the chat holds when Ctrl-R, /recover or a retry link asks.
pub const Recovery = enum { nothing, needs_decision, recover, refresh, retry };

pub const RecoveryFacts = struct {
    host_held: bool = false,
    /// A permission card waits for its decision, so recovering would act behind it.
    card_waits: bool = false,
    /// A send is held unconfirmed or refused, or /recover named a key.
    held_send: bool = false,
    /// A message went in and only the chat's read of it is behind.
    settled: bool = false,
    /// The feed draws a retry offer.
    retry_offered: bool = false,
};

/// A held Host recovers nothing; a waiting card keeps the key for its decision; then the held send, a settled message's
/// read and a drawn retry offer, in that order.
pub fn recovery(facts: RecoveryFacts) Recovery {
    if (facts.host_held) return .nothing;
    if (facts.card_waits) return .needs_decision;
    if (facts.held_send) return .recover;
    if (facts.settled) return .refresh;
    if (facts.retry_offered) return .retry;
    return .nothing;
}

/// Whether the requests list leads with a row that recovers the unconfirmed send: never while a card waits.
pub fn recoverOffered(card_waits: bool, unconfirmed: bool) bool {
    return !card_waits and unconfirmed;
}

fn archiveRefusal(state: ?ArchiveState, archiving: bool) Say {
    const known = state orelse return .quiet("Archive actions are available once the chat opens.");
    if (known == .archiving) return .quiet("This chat is still archiving.");
    return .quiet(if (archiving) "This chat is already archived." else "Unarchive requires an archived chat.");
}

test "a typed command runs here, queues for the Host, or names its usage" {
    const Case = struct { []const u8, Do };
    for ([_]Case{
        .{ "/foo bar", .unknown },
        .{ "/\x1b[2J", .unknown },
        .{ "/result", .{ .usage = .result } },
        .{ "/rename", .{ .usage = .rename } },
        .{ "/rename lane four", .queue },
        .{ "/effort", .{ .usage = .effort } },
        .{ "/effort high", .queue },
        .{ "/recover 01234567-89ab-4cde-8012-0123456789ab", .unknown },
        .{ "/wait", .unknown },
        .{ "/model gpt-5.5", .{ .usage = .model } },
        .{ "/new unexpected", .{ .usage = .new } },
        .{ "/clear unexpected", .{ .usage = .clear } },
        .{ "/model unexpected", .{ .usage = .model } },
        .{ "/archive unexpected", .{ .usage = .archive } },
        .{ "/unarchive unexpected", .{ .usage = .unarchive } },
        .{ "/requests unexpected", .{ .usage = .requests } },
        .{ "/configure --permission-mode ask", .unknown },
        .{ "/result 01234567-89ab-4cde-8012-0123456789ab", .queue },
        .{ "/inspect-action", .unknown },
        .{ "/status", .unknown },
        .{ "/copy", .queue },
        .{ "/copy code", .queue },
        .{ "/copy file", .queue },
        .{ "/copy all", .{ .usage = .copy } },
        .{ "/new", .new_session },
        .{ "/clear", .new_session },
        .{ "/model", .model },
        .{ "/archive", .archive },
        .{ "/pin", .{ .pin = true } },
        .{ "/unpin", .{ .pin = false } },
        .{ "/discard", .discard },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], route(case[0], .{}));
    }
    try std.testing.expectEqualDeep(Command{ .inspection = .command }, parse("/reload-tools"));
    try std.testing.expectEqualDeep(Command{ .inspection = .{ .copy = .code } }, parse("/copy code"));
    try std.testing.expectEqualDeep(Do{ .recover = "01234567-89ab-4cde-8012-0123456789ab" }, route("/recover 01234567-89ab-4cde-8012-0123456789ab", .{ .held_submission = true }));
}

test "an update holds every command but archive and pin, and an unsent chat has nothing to inspect" {
    const lines = [_][]const u8{ "/new", "/model", "/archive", "/unarchive", "/pin", "/unpin", "/requests", "/copy", "/effort high", "/discard", "/foo" };
    for (std.enums.values(session_upgrade.Phase)) |phase| for ([_]bool{ false, true }) |first_pending| for (lines) |line| {
        errdefer std.debug.print("phase={s} first={} line={s}\n", .{ @tagName(phase), first_pending, line });
        const facts: Facts = .{ .upgrade = phase, .first_pending = first_pending, .archive_state = .archived };
        const done = route(line, facts);
        const plain = route(line, .{ .archive_state = .archived });
        const kept = switch (parse(line)) {
            .archive, .unarchive, .pin => true,
            else => false,
        };
        if (phase != .active and !kept) {
            try std.testing.expectEqualDeep(Do{ .say = session_upgrade.refusal(phase) }, done);
        } else if (first_pending and parse(line) == .inspection) {
            try say_text.expect("Available after the first message is sent.", done.say);
        } else try std.testing.expectEqualDeep(plain, done);
    };
}

test "archive and unarchive act only from the state they change, and say why not otherwise" {
    const Case = struct { ?ArchiveState, []const u8, []const u8 };
    for ([_]Case{
        .{ null, "Archive actions are available once the chat opens.", "Archive actions are available once the chat opens." },
        .{ .active, "", "Unarchive requires an archived chat." },
        .{ .archiving, "This chat is still archiving.", "This chat is still archiving." },
        .{ .archived, "This chat is already archived.", "" },
    }) |case| {
        const facts: Facts = .{ .archive_state = case[0] };
        const archive = route("/archive", facts);
        const unarchive = route("/unarchive", facts);
        if (case[1].len == 0) try std.testing.expectEqual(Do.archive, archive) else try say_text.expect(case[1], archive.say);
        if (case[2].len == 0) try std.testing.expectEqual(Do.unarchive, unarchive) else try say_text.expect(case[2], unarchive.say);
    }
}

test "every listed chat command dispatches to its existing owner" {
    const cases = .{
        .{ "/archive", Command.archive },                               .{ "/unarchive", Command.unarchive },
        .{ "/rename a name", Command{ .inspection = .command } },       .{ "/copy", Command{ .inspection = .{ .copy = .answer } } },
        .{ "/copy code", Command{ .inspection = .{ .copy = .code } } }, .{ "/copy file", Command{ .inspection = .{ .copy = .file } } },
        .{ "/effort high", Command{ .inspection = .command } },         .{ "/setup", Command{ .inspection = .command } },
        .{ "/requests", Command{ .inspection = .requests } },           .{ "/result key", Command{ .inspection = .command } },
        .{ "/reload-skills", Command{ .inspection = .command } },       .{ "/reload-tools", Command{ .inspection = .command } },
        .{ "/new", Command.new_session },                               .{ "/clear", Command.new_session },
        .{ "/model", Command.model },                                   .{ "/pin", Command{ .pin = true } },
        .{ "/unpin", Command{ .pin = false } },                         .{ "/configurex", Command.unknown },
    };
    inline for (cases) |case| try std.testing.expectEqualDeep(case[1], parse(case[0]));
}

test "recovering acts on the held send, a settled message or a drawn retry, and waits behind a card or a held Host" {
    for (0..32) |bits| {
        const facts: RecoveryFacts = .{
            .host_held = bits & 1 != 0,
            .card_waits = bits & 2 != 0,
            .held_send = bits & 4 != 0,
            .settled = bits & 8 != 0,
            .retry_offered = bits & 16 != 0,
        };
        errdefer std.debug.print("facts={any}\n", .{facts});
        const want: Recovery = if (facts.host_held)
            .nothing
        else if (facts.card_waits)
            .needs_decision
        else if (facts.held_send)
            .recover
        else if (facts.settled)
            .refresh
        else if (facts.retry_offered)
            .retry
        else
            .nothing;
        try std.testing.expectEqual(want, recovery(facts));
        try std.testing.expectEqual(!facts.card_waits and facts.held_send, recoverOffered(facts.card_waits, facts.held_send));
    }
}

test "a configuring line waits for a save that awaits Current, and an Upgrade hold keeps any line in the draft" {
    const Case = struct { text: []const u8, configure: ?Configure };
    for ([_]Case{
        .{ .text = "/effort high", .configure = .{ .remember = true } },
        .{ .text = "/rename lane four", .configure = .{ .remember = false } },
        .{ .text = "/reload-skills", .configure = .{ .remember = false } },
        .{ .text = "/archive", .configure = null },
        .{ .text = "/requests", .configure = null },
        .{ .text = "/foo", .configure = null },
    }) |case| for ([_]bool{ false, true }) |saving| for (std.enums.values(session_upgrade.Phase)) |upgrade| {
        errdefer std.debug.print("text={s} saving={} upgrade={s}\n", .{ case.text, saving, @tagName(upgrade) });
        try std.testing.expectEqual(case.configure, configures(case.text));
        const ran = lineRun(case.text, saving, upgrade);
        if (case.configure != null and saving) {
            try say_text.expect("! Busy; try again shortly.", ran.busy);
        } else try std.testing.expectEqual(Line{ .run = .{ .configure = case.configure, .clears = upgrade == .active } }, ran);
    };
}

test "a configuring line's save ends once its command ran or failed, unless a command still waits" {
    const Case = struct { configure: ?Configure, waits: bool, ends: bool };
    for ([_]Case{
        .{ .configure = null, .waits = false, .ends = false },
        .{ .configure = null, .waits = true, .ends = false },
        .{ .configure = .{ .remember = true }, .waits = false, .ends = true },
        .{ .configure = .{ .remember = true }, .waits = true, .ends = false },
        .{ .configure = .{ .remember = false }, .waits = false, .ends = true },
        .{ .configure = .{ .remember = false }, .waits = true, .ends = false },
    }) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        const run: Line.Run = .{ .configure = case.configure, .clears = true };
        try std.testing.expectEqual(case.ends, run.configureEnds(case.waits));
    }
}
