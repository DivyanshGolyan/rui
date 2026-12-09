const std = @import("std");
const say_text = @import("testing/say_text.zig");
const departure = @import("session_departure.zig");
const ReadPhase = departure.ReadPhase;
const Say = @import("marks.zig").Say;

pub const scan_interval_ns: i96 = 250_000_000;

pub fn scanDue(now_ns: i96, status_requested: bool) i96 {
    return if (status_requested) 0 else now_ns + scan_interval_ns;
}

pub fn settleMode(upgrade_requested: bool, command_queued: bool) departure.Mode {
    return if (upgrade_requested or command_queued) .inspection else .active;
}

pub const Inspection = enum { copy, command, other };

/// Where one tick of the chat screen left it: reading as usual, waiting on an update or a lost Host, or showing a
/// failed update to retry; and whether the tick changed what the screen shows.
pub const Progress = struct { phase: enum { active, waiting, retry }, changed: bool };

const Shows = enum {
    none,
    message,
    recalled,
    staged,
    copy,
    page,
    tool,
};

fn shows(phase: ReadPhase, inspection: Inspection) Shows {
    return switch (phase) {
        .message => .message,
        .tool => .tool,
        .recall => .recalled,
        .activity, .fill, .permission => .staged,
        .hint => .none,
        .inspection => if (inspection == .copy) .copy else .page,
    };
}

/// What a chat knew when its read ended, read before any step of settling it runs.
pub const Ended = struct {
    end: departure.ReadEnd,
    phase: ReadPhase,
    /// The Host fenced the chat's reads.
    fenced: bool,
    /// The read failed in the Host's transport.
    transport_failed: bool,
    /// A Host is linked to tell of a failure.
    host_linked: bool,

    /// What the panel waits to save: a configure that this read carries, a copy, or neither.
    panel: enum { configure, copy, other },
    /// The read put the copy on the clipboard.
    copied: bool,
    /// The read opened the chat or read its status for the info page.
    status_read: bool,
    /// The read stages a revealed Activity.
    reveal: bool,
    inspection: Inspection,
    /// The read carries the typed `/reload-skills` command.
    reloads_skills: bool,

    /// The read lost the Host: it was fenced, or failed in the Host's transport, and a Host is
    /// linked to tell. A transport failure on a read that ended otherwise is not the Host's.
    fn hostFailure(self: Ended) bool {
        return (self.fenced or (self.end == .failed and self.transport_failed)) and self.host_linked;
    }
};

/// What settling an ended read does, in the order the shell runs it. A lost Host or a reveal ends
/// the settle before the read's result applies.
pub const Settle = struct {
    lose_host: bool,
    abandon_recall: bool,
    panel: Panel,
    settle_open: bool,
    capture_failed: bool,
    then: Then,

    pub const Panel = union(enum) { none, configure, copied: bool };
    pub const Then = union(enum) {
        lost,
        reveal: struct { unavailable: bool },
        /// `reload_skills`: the `/reload-skills` command's page showed, so the chat drops the skills it loaded.
        show: struct { shows: Shows, command_settled: bool, reload_skills: bool },
    };
};

/// What a read that settled to its result knew about the chat it read.
pub const Applied = struct {
    end: departure.ReadEnd,
    phase: ReadPhase,
    /// The feed read was the opening read or a scan, which carry the chat's state.
    feed_landed: bool,
    /// A read diagnostic is pending and says what failed.
    diagnostic: bool,
    /// The chat still waits for a title hint and has no label.
    hint_owed: bool,
    /// The chat's first message is still the one the hint read.
    same_first: bool,
};

/// Which parts of a read's result the chat takes in.
pub const Apply = union(enum) {
    none,
    /// The read failed while preparing: a fill stops asking for its page, and without a
    /// diagnostic the chat says what is unavailable.
    unavailable: struct { fill: bool, say: bool },
    result: struct { withdraw_notice: bool, adopt: bool, prepared_action: bool, hint: bool },
};

pub fn apply(read: Applied) Apply {
    if (read.end.preparationFailure()) return .{ .unavailable = .{ .fill = read.phase == .fill, .say = !read.diagnostic } };
    if (read.end != .complete) return .none;
    return .{ .result = .{
        .withdraw_notice = read.phase == .message or read.phase == .tool,
        .adopt = read.phase == .permission or (read.phase == .activity and read.feed_landed),
        .prepared_action = read.phase == .permission,
        .hint = read.phase == .hint and read.hint_owed and read.same_first,
    } };
}

pub fn settle(ended: Ended) Settle {
    const complete = ended.end == .complete;
    return .{
        .lose_host = ended.hostFailure(),
        .abandon_recall = ended.phase == .recall and !complete,
        .panel = if (ended.phase != .inspection) .none else switch (ended.panel) {
            .configure => .configure,
            .copy => .{ .copied = complete and ended.copied },
            .other => .none,
        },
        .settle_open = ended.phase == .message or ended.phase == .tool,
        .capture_failed = ended.end == .failed and (ended.phase == .activity or ended.phase == .permission) and ended.status_read,
        .then = if (ended.hostFailure())
            .lost
        else if (ended.reveal and ended.phase == .fill)
            .{ .reveal = .{ .unavailable = ended.end.preparationFailure() } }
        else
            .{ .show = .{
                .shows = if (complete) shows(ended.phase, ended.inspection) else .none,
                .command_settled = !complete or ended.phase == .inspection,
                .reload_skills = complete and ended.phase == .inspection and ended.inspection == .command and ended.reloads_skills,
            } },
    };
}

pub const Unavailable = union(enum) { say: Say, copy };

pub fn unavailable(phase: ReadPhase, inspection: Inspection) Unavailable {
    return switch (phase) {
        .activity, .fill, .permission, .hint => .{ .say = .attention("Messages unavailable; scroll to retry.") },
        .message => .{ .say = .attention("Message unavailable.") },
        .tool => .{ .say = .attention("Tool output unavailable.") },
        .recall => .{ .say = .attention("Sent message unavailable.") },
        .inspection => if (inspection == .copy) .copy else .{ .say = .attention("Inspection unavailable.") },
    };
}

pub fn copyFailure(to_file: bool, err: anyerror) Say {
    if (to_file) switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return .attention("This directory is not writable."),
        else => {},
    };
    return copy_unavailable;
}

pub const copy_unavailable = Say.attention("Copy unavailable.");

pub const Place = enum { feed, elsewhere };

pub const Asked = struct { place: Place, sent: u64, generation: u64 };

pub fn messageShows(asked: Asked, now: Asked) bool {
    return asked.place != .elsewhere and std.meta.eql(asked, now);
}

test "the next scan waits its interval after a read, except for a chat-info capture asked during it" {
    try std.testing.expectEqual(@as(i96, 1_250_000_000), scanDue(1_000_000_000, false));
    try std.testing.expectEqual(@as(i96, 0), scanDue(1_000_000_000, true));
}

test "a Message page shows only over the place, sends and requests it was asked over" {
    const asked: Asked = .{ .place = .feed, .sent = 3, .generation = 7 };
    try std.testing.expect(messageShows(asked, asked));
    const changes = [_]Asked{
        .{ .place = .elsewhere, .sent = 3, .generation = 7 },
        .{ .place = .elsewhere, .sent = 3, .generation = 7 },
        .{ .place = .feed, .sent = 4, .generation = 7 },
        .{ .place = .feed, .sent = 3, .generation = 8 },
    };
    for (changes) |now| try std.testing.expect(!messageShows(asked, now));
    const live: Asked = .{ .place = .feed, .sent = 0, .generation = 0 };
    try std.testing.expect(messageShows(live, live));
    const elsewhere: Asked = .{ .place = .elsewhere, .sent = 0, .generation = 0 };
    try std.testing.expect(!messageShows(elsewhere, elsewhere));
}

test "a pending inspection or Upgrade supersedes the silent read it cancelled" {
    try std.testing.expectEqual(departure.Mode.active, settleMode(false, false));
    try std.testing.expectEqual(departure.Mode.inspection, settleMode(true, false));
    try std.testing.expectEqual(departure.Mode.inspection, settleMode(false, true));
}

test "a read loses the Host when fenced, or when it failed in the Host's transport, and only with a Host linked" {
    const failed: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = false } } };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .fill, .rendering = false } };
    const ends = [_]departure.ReadEnd{ .complete, .absent, cancelled, failed };
    for (ends) |end| for ([_]bool{ false, true }) |fenced| for ([_]bool{ false, true }) |transport_failed| for ([_]bool{ false, true }) |host_linked| {
        const ended: Ended = .{ .end = end, .phase = .activity, .fenced = fenced, .transport_failed = transport_failed, .host_linked = host_linked, .panel = .other, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false };
        const lost = host_linked and (fenced or (transport_failed and std.meta.activeTag(end) == .failed));
        const plan = settle(ended);
        try std.testing.expectEqual(lost, plan.lose_host);
        try std.testing.expectEqual(lost, plan.then == .lost);
    };
}

test "a settled read loses the Host, routes the panel, opens, reveals or shows by what it knew when it ended" {
    const failed: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = false } } };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .fill, .rendering = false } };
    const base: Ended = .{ .end = .complete, .phase = .activity, .fenced = false, .transport_failed = false, .host_linked = true, .panel = .other, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false };
    const Case = struct { name: []const u8, ended: Ended, want: Settle };
    const shown = Settle{ .lose_host = false, .abandon_recall = false, .panel = .none, .settle_open = false, .capture_failed = false, .then = Settle.Then{ .show = .{ .shows = .staged, .command_settled = false, .reload_skills = false } } };
    const cases = [_]Case{
        .{ .name = "a completed scan shows its rows", .ended = base, .want = shown },
        .{ .name = "a lost Host ends the settle", .ended = with(base, .{ .end = failed, .fenced = true }), .want = with(shown, .{ .lose_host = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a lost Host still settles an open", .ended = with(base, .{ .end = failed, .phase = .message, .fenced = true }), .want = with(shown, .{ .lose_host = true, .settle_open = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a lost recall gives up its step", .ended = with(base, .{ .end = cancelled, .phase = .recall, .fenced = true }), .want = with(shown, .{ .lose_host = true, .abandon_recall = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a failed scan with no Host lost shows nothing and settles a command", .ended = with(base, .{ .end = failed }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a failed status read captures the failure", .ended = with(base, .{ .end = failed, .phase = .permission, .status_read = true }), .want = with(shown, .{ .capture_failed = true, .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a cancelled status read captures nothing", .ended = with(base, .{ .end = cancelled, .status_read = true }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a completed recall fills the draft", .ended = with(base, .{ .phase = .recall }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .recalled, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a completed message opens its page", .ended = with(base, .{ .phase = .message, .inspection = .copy }), .want = with(shown, .{ .settle_open = true, .then = Settle.Then{ .show = .{ .shows = .message, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a completed tool opens its output", .ended = with(base, .{ .phase = .tool }), .want = with(shown, .{ .settle_open = true, .then = Settle.Then{ .show = .{ .shows = .tool, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a completed hint shows nothing", .ended = with(base, .{ .phase = .hint }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a revealed fill stages it", .ended = with(base, .{ .phase = .fill, .reveal = true }), .want = with(shown, .{ .then = Settle.Then{ .reveal = .{ .unavailable = false } } }) },
        .{ .name = "a reveal that failed preparing is unavailable", .ended = with(base, .{ .end = failed, .phase = .fill, .reveal = true }), .want = with(shown, .{ .then = Settle.Then{ .reveal = .{ .unavailable = true } } }) },
        .{ .name = "a reveal outside a fill is an ordinary read", .ended = with(base, .{ .reveal = true }), .want = shown },
        .{ .name = "a configure inspection saves", .ended = with(base, .{ .phase = .inspection, .panel = .configure, .inspection = .command }), .want = with(shown, .{ .panel = @as(Settle.Panel, .configure), .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a configure wait outside an inspection does nothing", .ended = with(base, .{ .panel = .configure }), .want = shown },
        .{ .name = "a copy to the clipboard is saved", .ended = with(base, .{ .phase = .inspection, .panel = .copy, .copied = true, .inspection = .copy }), .want = with(shown, .{ .panel = Settle.Panel{ .copied = true }, .then = Settle.Then{ .show = .{ .shows = .copy, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a copy that failed is not saved", .ended = with(base, .{ .end = failed, .phase = .inspection, .panel = .copy, .copied = true, .inspection = .copy }), .want = with(shown, .{ .panel = Settle.Panel{ .copied = false }, .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a command's page shows", .ended = with(base, .{ .phase = .inspection, .inspection = .command }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a /reload-skills page drops the chat's skills", .ended = with(base, .{ .phase = .inspection, .inspection = .command, .reloads_skills = true }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = true } } }) },
        .{ .name = "a /reload-skills that failed drops nothing", .ended = with(base, .{ .end = failed, .phase = .inspection, .inspection = .command, .reloads_skills = true }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a command that failed shows nothing", .ended = with(base, .{ .end = failed, .phase = .inspection, .inspection = .command }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "another inspection is not a command", .ended = with(base, .{ .phase = .inspection, .inspection = .other }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.want, settle(case.ended));
    }
    for (std.enums.values(ReadPhase)) |phase| for ([_]departure.ReadEnd{ failed, cancelled }) |end| {
        errdefer std.debug.print("lost in phase={s} end={s}\n", .{ @tagName(phase), @tagName(end) });
        const lost = settle(with(base, .{ .end = end, .phase = phase, .fenced = true, .reveal = true }));
        try std.testing.expect(lost.lose_host and lost.then == .lost);
    };
}

test "a read's result applies only when it completed, and its hint only to the first message still shown" {
    const failed = struct {
        fn at(phase: ReadPhase, rendering: bool) departure.ReadEnd {
            return .{ .failed = .{ .err = error.FileNotFound, .progress = .{ .phase = phase, .rendering = rendering } } };
        }
    }.at;
    const base: Applied = .{ .end = .complete, .phase = .activity, .feed_landed = true, .diagnostic = false, .hint_owed = true, .same_first = true };
    const none: Apply = .{ .result = .{ .withdraw_notice = false, .adopt = false, .prepared_action = false, .hint = false } };
    const Case = struct { name: []const u8, read: Applied, want: Apply };
    const cases = [_]Case{
        .{ .name = "a landed scan adopts the chat", .read = base, .want = .{ .result = with(none.result, .{ .adopt = true }) } },
        .{ .name = "a fill adopts nothing", .read = with(base, .{ .phase = .fill }), .want = none },
        .{ .name = "an activity read that did not land adopts nothing", .read = with(base, .{ .feed_landed = false }), .want = none },
        .{ .name = "a permission read adopts and prepares its action", .read = with(base, .{ .phase = .permission, .feed_landed = false }), .want = .{ .result = with(none.result, .{ .adopt = true, .prepared_action = true }) } },
        .{ .name = "a message withdraws the notice", .read = with(base, .{ .phase = .message }), .want = .{ .result = with(none.result, .{ .withdraw_notice = true }) } },
        .{ .name = "a tool withdraws the notice", .read = with(base, .{ .phase = .tool }), .want = .{ .result = with(none.result, .{ .withdraw_notice = true }) } },
        .{ .name = "an owed hint for the same first message applies", .read = with(base, .{ .phase = .hint }), .want = .{ .result = with(none.result, .{ .hint = true }) } },
        .{ .name = "a hint for a replaced first message does not", .read = with(base, .{ .phase = .hint, .same_first = false }), .want = none },
        .{ .name = "a hint no longer owed does not", .read = with(base, .{ .phase = .hint, .hint_owed = false }), .want = none },
        .{ .name = "a cancelled read applies nothing", .read = with(base, .{ .end = departure.ReadEnd{ .cancelled = .{ .phase = .hint, .rendering = false } }, .phase = .hint }), .want = .none },
        .{ .name = "an absent read applies nothing", .read = with(base, .{ .end = departure.ReadEnd.absent }), .want = .none },
        .{ .name = "a failure while rendering applies nothing", .read = with(base, .{ .end = failed(.fill, true), .phase = .fill }), .want = .none },
        .{ .name = "a fill that failed preparing stops and says so", .read = with(base, .{ .end = failed(.fill, false), .phase = .fill }), .want = .{ .unavailable = .{ .fill = true, .say = true } } },
        .{ .name = "a pending diagnostic speaks instead", .read = with(base, .{ .end = failed(.message, false), .phase = .message, .diagnostic = true }), .want = .{ .unavailable = .{ .fill = false, .say = false } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.want, apply(case.read));
    }
}

/// `base` with the fields `changes` names replaced.
fn with(base: anytype, changes: anytype) @TypeOf(base) {
    var result = base;
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(result, name) = @field(changes, name);
    return result;
}

test "a read that failed while preparing says which page is unavailable" {
    try say_text.expect("! Message unavailable.", unavailable(.message, .other).say);
    try say_text.expect("! Tool output unavailable.", unavailable(.tool, .other).say);
    try say_text.expect("! Sent message unavailable.", unavailable(.recall, .other).say);
    try say_text.expect("! Inspection unavailable.", unavailable(.inspection, .command).say);
    try std.testing.expect(unavailable(.inspection, .copy) == .copy);
    try say_text.expect("! Messages unavailable; scroll to retry.", unavailable(.fill, .copy).say);
    try say_text.expect("! This directory is not writable.", copyFailure(true, error.ReadOnlyFileSystem));
    try say_text.expect("! Copy unavailable.", copyFailure(false, error.AccessDenied));
    try say_text.expect("! Copy unavailable.", copyFailure(true, error.BrokenPipe));
}
