const std = @import("std");
const say_text = @import("testing/say_text.zig");
const departure = @import("session_departure.zig");
const ReadPhase = departure.ReadPhase;
const Say = @import("marks.zig").Say;
const session_upgrade = @import("session_upgrade.zig");
const SaveEffect = @import("chat_info_save.zig").Effect;
const First = @import("session_line.zig").Line.First;

pub const scan_interval_ns: i96 = 250_000_000;

pub fn scanDue(now_ns: i96, status_requested: bool) i96 {
    return if (status_requested) 0 else now_ns + scan_interval_ns;
}

fn settleMode(upgrade_requested: bool, command_queued: bool) departure.Mode {
    return if (upgrade_requested or command_queued) .inspection else .active;
}

pub const Inspection = enum { copy, command, other };

pub const Progress = struct { phase: enum { active, waiting, retry }, changed: bool };

pub const Reader = session_upgrade.Chat.Reader;

pub const Tick = struct {
    reader: Reader,
    inspection_queued: bool,
    diagnostic_recoverable: bool,
    host_held: bool,
    edit_queued: bool,
    command_queued: bool,
    consent_preparing: bool,

    pub const Step = enum { cancel, settle, diagnose, hold, edit, command, read };

    fn due(facts: Tick, step: Step) bool {
        return switch (step) {
            .cancel => facts.inspection_queued and facts.reader == .running,
            .settle => facts.reader == .done,
            .diagnose => facts.diagnostic_recoverable,
            .hold => facts.host_held,
            .edit => facts.reader == .idle and facts.edit_queued,
            .command => facts.reader == .idle and facts.command_queued,
            .read => facts.reader == .idle and !facts.consent_preparing,
        };
    }
};

pub fn nextStep(after: ?Tick.Step, facts: Tick) ?Tick.Step {
    const from: usize = if (after) |done| @backingInt(done) + 1 else 0;
    for (std.enums.values(Tick.Step)[from..]) |step| if (facts.due(step)) return step;
    return null;
}

const Shows = enum {
    none,
    recalled,
    staged,
    images,
    copy,
    page,
    tool,
};

fn shows(phase: ReadPhase, inspection: Inspection) Shows {
    return switch (phase) {
        .tool => .tool,
        .images => .images,
        .recall => .recalled,
        .activity, .fill, .permission => .staged,
        .hint => .none,
        .inspection => if (inspection == .copy) .copy else .page,
    };
}

pub const Ended = struct {
    end: departure.ReadEnd,
    phase: ReadPhase,
    watch_valid: bool = true,
    fenced: bool,
    transport_failed: bool,
    host_linked: bool,

    save: SaveEffect,
    configure_job: bool,
    copied: bool,
    status_read: bool,
    reveal: bool,
    inspection: Inspection,
    reloads_skills: bool,
    quiescing: bool,
    inspection_queued: bool,

    fn hostFailure(self: Ended) bool {
        return (self.fenced or (self.end == .failed and self.transport_failed)) and self.host_linked;
    }
};

pub const Settle = struct {
    end: departure.ReadEnd,
    retry: bool,
    lose_host: bool,
    abandon_recall: bool,
    panel: Panel,
    settle_open: bool,
    capture_failed: bool,
    failure: ?anyerror,
    then: Then,

    pub const Panel = union(enum) { none, configure, copied: bool };
    pub const Then = union(enum) {
        lost,
        reveal: struct { unavailable: bool },
        show: struct { shows: Shows, command_settled: bool, reload_skills: bool },
    };
};

pub const Applied = struct {
    end: departure.ReadEnd,
    phase: ReadPhase,
    feed_landed: bool,
    diagnostic: bool,
    hint_owed: bool,
    labelled: bool,
    first: ?First,
    hint_first: ?First,
    status_adopted: bool,
    open_status: bool,
    watch_status: bool,
};

pub const Apply = union(enum) {
    none,
    unavailable: struct { fill: bool, say: bool },
    result: struct { withdraw_notice: bool, adopt: bool, status: bool, prepared_action: bool, hint: bool },
};

pub fn apply(read: Applied) Apply {
    if (read.end.preparationFailure()) return .{ .unavailable = .{ .fill = read.phase == .fill, .say = !read.diagnostic } };
    if (read.end != .complete) return .none;
    const adopt = read.phase == .permission or (read.phase == .activity and read.feed_landed);
    return .{ .result = .{
        .withdraw_notice = read.phase == .tool,
        .adopt = adopt,
        .status = adopt and (read.status_adopted or read.open_status or read.watch_status),
        .prepared_action = read.phase == .permission,
        .hint = read.phase == .hint and read.hint_owed and !read.labelled and read.first != null and std.meta.eql(read.first, read.hint_first),
    } };
}

pub fn settle(ended: Ended) Settle {
    const stale = ended.end == .complete and !ended.watch_valid;
    const end: departure.ReadEnd = if (stale) .absent else ended.end;
    const complete = end == .complete;
    return .{
        .end = end,
        .retry = stale and !ended.hostFailure() and !ended.quiescing,
        .lose_host = ended.hostFailure(),
        .abandon_recall = ended.phase == .recall and !complete,
        .panel = switch (ended.save) {
            .configure => if (ended.phase.readsConfigure(ended.configure_job)) .configure else .none,
            .copy => if (ended.phase == .inspection) .{ .copied = complete and ended.copied } else .none,
            else => .none,
        },
        .settle_open = ended.phase == .tool,
        .capture_failed = ended.end == .failed and ended.phase.readsFeed() and ended.status_read,
        .failure = if (ended.hostFailure()) null else end.failure(settleMode(ended.quiescing, ended.inspection_queued)),
        .then = if (ended.hostFailure())
            .lost
        else if (ended.reveal and ended.phase == .fill)
            .{ .reveal = .{ .unavailable = ended.end.preparationFailure() } }
        else
            .{ .show = .{
                .shows = if (complete) shows(ended.phase, ended.inspection) else .none,
                .command_settled = ended.end != .complete or ended.phase == .inspection,
                .reload_skills = complete and ended.phase == .inspection and ended.inspection == .command and ended.reloads_skills,
            } },
    };
}

pub const Unavailable = union(enum) { say: Say, copy };

pub fn unavailable(phase: ReadPhase, inspection: Inspection) Unavailable {
    return switch (phase) {
        .activity, .fill, .permission, .hint => .{ .say = .attention("Messages unavailable; scroll to retry.") },
        .images => .{ .say = .attention("Image preview unavailable.") },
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

pub fn answerShows(asked: Asked, now: Asked) bool {
    return asked.place != .elsewhere and std.meta.eql(asked, now);
}

test "the next scan waits its interval after a read, except for a chat-info capture asked during it" {
    try std.testing.expectEqual(@as(i96, 1_250_000_000), scanDue(1_000_000_000, false));
    try std.testing.expectEqual(@as(i96, 0), scanDue(1_000_000_000, true));
}

test "a read's answer shows only over the place, sends and requests it was asked over" {
    const asked: Asked = .{ .place = .feed, .sent = 3, .generation = 7 };
    try std.testing.expect(answerShows(asked, asked));
    const changes = [_]Asked{
        .{ .place = .elsewhere, .sent = 3, .generation = 7 },
        .{ .place = .elsewhere, .sent = 3, .generation = 7 },
        .{ .place = .feed, .sent = 4, .generation = 7 },
        .{ .place = .feed, .sent = 3, .generation = 8 },
    };
    for (changes) |now| try std.testing.expect(!answerShows(asked, now));
    const live: Asked = .{ .place = .feed, .sent = 0, .generation = 0 };
    try std.testing.expect(answerShows(live, live));
    const elsewhere: Asked = .{ .place = .elsewhere, .sent = 0, .generation = 0 };
    try std.testing.expect(!answerShows(elsewhere, elsewhere));
}

test "a settled read fails with its error unless a pending inspection or Upgrade superseded the read it cancelled, a preparation failure stands in, or the Host was lost" {
    const prepared: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = false } } };
    const rendering: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = true } } };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .fill, .rendering = false } };
    const Case = struct { end: departure.ReadEnd, quiescing: bool, inspection_queued: bool, fenced: bool, want: ?anyerror };
    const cases = [_]Case{
        .{ .end = .complete, .quiescing = false, .inspection_queued = false, .fenced = false, .want = null },
        .{ .end = .absent, .quiescing = false, .inspection_queued = false, .fenced = false, .want = null },
        .{ .end = cancelled, .quiescing = false, .inspection_queued = false, .fenced = false, .want = error.Cancelled },
        .{ .end = cancelled, .quiescing = true, .inspection_queued = false, .fenced = false, .want = null },
        .{ .end = cancelled, .quiescing = false, .inspection_queued = true, .fenced = false, .want = null },
        .{ .end = cancelled, .quiescing = false, .inspection_queued = false, .fenced = true, .want = null },
        .{ .end = prepared, .quiescing = false, .inspection_queued = false, .fenced = false, .want = null },
        .{ .end = prepared, .quiescing = true, .inspection_queued = true, .fenced = false, .want = null },
        .{ .end = rendering, .quiescing = false, .inspection_queued = false, .fenced = false, .want = error.ConnectionResetByPeer },
        .{ .end = rendering, .quiescing = true, .inspection_queued = true, .fenced = false, .want = error.ConnectionResetByPeer },
        .{ .end = rendering, .quiescing = false, .inspection_queued = false, .fenced = true, .want = null },
    };
    for (cases) |case| {
        const ended: Ended = .{ .end = case.end, .phase = .fill, .fenced = case.fenced, .transport_failed = false, .host_linked = true, .save = .idle, .configure_job = false, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false, .quiescing = case.quiescing, .inspection_queued = case.inspection_queued };
        try std.testing.expectEqual(case.want, settle(ended).failure);
    }
}

test "a reader tick cancels for a queued inspection, settles, diagnoses, holds for the Host, then starts an edit, a command or a read on an idle reader" {
    const idle: Tick = .{ .reader = .idle, .inspection_queued = false, .diagnostic_recoverable = false, .host_held = false, .edit_queued = false, .command_queued = false, .consent_preparing = false };
    const Case = struct { name: []const u8, after: ?Tick.Step, facts: Tick, want: ?Tick.Step };
    const cases = [_]Case{
        .{ .name = "an idle reader reads", .after = null, .facts = idle, .want = .read },
        .{ .name = "a preparing consent holds the read", .after = null, .facts = with(idle, .{ .consent_preparing = true }), .want = null },
        .{ .name = "a running reader does nothing", .after = null, .facts = with(idle, .{ .reader = .running }), .want = null },
        .{ .name = "a queued inspection cancels a running reader", .after = null, .facts = with(idle, .{ .reader = .running, .inspection_queued = true }), .want = .cancel },
        .{ .name = "a queued inspection leaves an idle reader alone", .after = null, .facts = with(idle, .{ .inspection_queued = true }), .want = .read },
        .{ .name = "a queued inspection does not cancel a finished reader", .after = null, .facts = with(idle, .{ .reader = .done, .inspection_queued = true }), .want = .settle },
        .{ .name = "after a cancel a reader that finished settles", .after = .cancel, .facts = with(idle, .{ .reader = .done }), .want = .settle },
        .{ .name = "after a cancel a running reader waits", .after = .cancel, .facts = with(idle, .{ .reader = .running, .inspection_queued = true }), .want = null },
        .{ .name = "a finished reader settles", .after = null, .facts = with(idle, .{ .reader = .done }), .want = .settle },
        .{ .name = "a recoverable diagnostic shows after the settle", .after = .settle, .facts = with(idle, .{ .diagnostic_recoverable = true }), .want = .diagnose },
        .{ .name = "a held Host stops the tick", .after = .diagnose, .facts = with(idle, .{ .host_held = true, .edit_queued = true }), .want = .hold },
        .{ .name = "a held Host stops even a running reader's tick", .after = null, .facts = with(idle, .{ .reader = .running, .host_held = true }), .want = .hold },
        .{ .name = "a queued edit starts first", .after = .hold, .facts = with(idle, .{ .edit_queued = true, .command_queued = true }), .want = .edit },
        .{ .name = "a queued command starts on an idle reader", .after = null, .facts = with(idle, .{ .command_queued = true }), .want = .command },
        .{ .name = "a queued command waits for a running reader", .after = null, .facts = with(idle, .{ .reader = .running, .command_queued = true }), .want = null },
        .{ .name = "an edit that started leaves no read", .after = .edit, .facts = with(idle, .{ .reader = .running, .command_queued = true }), .want = null },
        .{ .name = "a command that started leaves no read", .after = .command, .facts = with(idle, .{ .reader = .running }), .want = null },
        .{ .name = "an idle reader reads after a command it skipped", .after = .command, .facts = idle, .want = .read },
        .{ .name = "nothing follows a read", .after = .read, .facts = idle, .want = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        try std.testing.expectEqual(case.want, nextStep(case.after, case.facts));
    }
    for (std.enums.values(Reader)) |reader| for (0..64) |bits| {
        const facts: Tick = .{ .reader = reader, .inspection_queued = bits & 1 != 0, .diagnostic_recoverable = bits & 2 != 0, .host_held = bits & 4 != 0, .edit_queued = bits & 8 != 0, .command_queued = bits & 16 != 0, .consent_preparing = bits & 32 != 0 };
        var after: ?Tick.Step = null;
        while (nextStep(after, facts)) |step| {
            if (after) |before| try std.testing.expect(@backingInt(step) > @backingInt(before));
            try std.testing.expect(step != .hold or facts.host_held);
            after = step;
        }
    };
}

test "a read loses the Host when fenced, or when it failed in the Host's transport, and only with a Host linked; otherwise it fails with its end" {
    const failed: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = false } } };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .fill, .rendering = false } };
    const ends = [_]departure.ReadEnd{ .complete, .absent, cancelled, failed };
    for (ends) |end| for ([_]bool{ false, true }) |fenced| for ([_]bool{ false, true }) |transport_failed| for ([_]bool{ false, true }) |host_linked| for ([_]bool{ false, true }) |quiescing| for ([_]bool{ false, true }) |inspection_queued| {
        const ended: Ended = .{ .end = end, .phase = .activity, .fenced = fenced, .transport_failed = transport_failed, .host_linked = host_linked, .save = .idle, .configure_job = false, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false, .quiescing = quiescing, .inspection_queued = inspection_queued };
        const lost = host_linked and (fenced or (transport_failed and std.meta.activeTag(end) == .failed));
        const plan = settle(ended);
        try std.testing.expectEqual(lost, plan.lose_host);
        try std.testing.expectEqual(lost, plan.then == .lost);
        try std.testing.expectEqual(if (lost) null else end.failure(settleMode(quiescing, inspection_queued)), plan.failure);
    };
    const cancelled_on_host: Ended = .{ .end = cancelled, .phase = .activity, .fenced = false, .transport_failed = true, .host_linked = true, .save = .idle, .configure_job = false, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false, .quiescing = false, .inspection_queued = false };
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), settle(cancelled_on_host).failure);
    try std.testing.expect(!settle(cancelled_on_host).lose_host);
}

test "a settled read loses the Host, routes the panel, opens, reveals or shows by what it knew when it ended" {
    const failed: departure.ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .fill, .rendering = false } } };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .fill, .rendering = false } };
    const base: Ended = .{ .end = .complete, .phase = .activity, .fenced = false, .transport_failed = false, .host_linked = true, .save = .idle, .configure_job = false, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false, .quiescing = false, .inspection_queued = false };
    const Case = struct { name: []const u8, ended: Ended, want: Settle };
    const shown = Settle{ .end = .complete, .retry = false, .lose_host = false, .abandon_recall = false, .panel = .none, .settle_open = false, .capture_failed = false, .failure = null, .then = Settle.Then{ .show = .{ .shows = .staged, .command_settled = false, .reload_skills = false } } };
    const cases = [_]Case{
        .{ .name = "a completed scan shows its rows", .ended = base, .want = shown },
        .{ .name = "a lost Host ends the settle", .ended = with(base, .{ .end = failed, .fenced = true }), .want = with(shown, .{ .lose_host = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a lost Host still settles an open", .ended = with(base, .{ .end = failed, .phase = .tool, .fenced = true }), .want = with(shown, .{ .lose_host = true, .settle_open = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a lost recall gives up its step", .ended = with(base, .{ .end = cancelled, .phase = .recall, .fenced = true }), .want = with(shown, .{ .lose_host = true, .abandon_recall = true, .then = @as(Settle.Then, .lost) }) },
        .{ .name = "a failed scan with no Host lost shows nothing and settles a command", .ended = with(base, .{ .end = failed }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a failed status read captures the failure", .ended = with(base, .{ .end = failed, .phase = .permission, .status_read = true }), .want = with(shown, .{ .capture_failed = true, .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a cancelled status read captures nothing", .ended = with(base, .{ .end = cancelled, .status_read = true }), .want = with(shown, .{ .failure = @as(?anyerror, error.Cancelled), .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a completed recall fills the draft", .ended = with(base, .{ .phase = .recall }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .recalled, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a completed tool opens its output", .ended = with(base, .{ .phase = .tool }), .want = with(shown, .{ .settle_open = true, .then = Settle.Then{ .show = .{ .shows = .tool, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a completed hint shows nothing", .ended = with(base, .{ .phase = .hint }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = false, .reload_skills = false } } }) },
        .{ .name = "a revealed fill stages it", .ended = with(base, .{ .phase = .fill, .reveal = true }), .want = with(shown, .{ .then = Settle.Then{ .reveal = .{ .unavailable = false } } }) },
        .{ .name = "a reveal that failed preparing is unavailable", .ended = with(base, .{ .end = failed, .phase = .fill, .reveal = true }), .want = with(shown, .{ .then = Settle.Then{ .reveal = .{ .unavailable = true } } }) },
        .{ .name = "a reveal outside a fill is an ordinary read", .ended = with(base, .{ .reveal = true }), .want = shown },
        .{ .name = "a configure inspection saves", .ended = with(base, .{ .phase = .inspection, .save = .configure, .configure_job = true, .inspection = .command }), .want = with(shown, .{ .panel = @as(Settle.Panel, .configure), .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a configure wait outside an inspection does nothing", .ended = with(base, .{ .save = .configure, .configure_job = true }), .want = shown },
        .{ .name = "a configure wait for another job's inspection does nothing", .ended = with(base, .{ .phase = .inspection, .save = .configure, .inspection = .command }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a save in another state does nothing", .ended = with(base, .{ .phase = .inspection, .save = .saved, .configure_job = true, .copied = true, .inspection = .copy }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .copy, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a copy to the clipboard is saved", .ended = with(base, .{ .phase = .inspection, .save = .copy, .copied = true, .inspection = .copy }), .want = with(shown, .{ .panel = Settle.Panel{ .copied = true }, .then = Settle.Then{ .show = .{ .shows = .copy, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a copy outside an inspection does nothing", .ended = with(base, .{ .save = .copy, .copied = true, .inspection = .copy }), .want = shown },
        .{ .name = "a copy that failed is not saved", .ended = with(base, .{ .end = failed, .phase = .inspection, .save = .copy, .copied = true, .inspection = .copy }), .want = with(shown, .{ .panel = Settle.Panel{ .copied = false }, .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a command's page shows", .ended = with(base, .{ .phase = .inspection, .inspection = .command }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a /reload-skills page drops the chat's skills", .ended = with(base, .{ .phase = .inspection, .inspection = .command, .reloads_skills = true }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = true } } }) },
        .{ .name = "a /reload-skills that failed drops nothing", .ended = with(base, .{ .end = failed, .phase = .inspection, .inspection = .command, .reloads_skills = true }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "a command that failed shows nothing", .ended = with(base, .{ .end = failed, .phase = .inspection, .inspection = .command }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .none, .command_settled = true, .reload_skills = false } } }) },
        .{ .name = "another inspection is not a command", .ended = with(base, .{ .phase = .inspection, .inspection = .other }), .want = with(shown, .{ .then = Settle.Then{ .show = .{ .shows = .page, .command_settled = true, .reload_skills = false } } }) },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(with(case.want, .{ .end = case.ended.end }), settle(case.ended));
    }
    for (std.enums.values(ReadPhase)) |phase| for ([_]departure.ReadEnd{ failed, cancelled }) |end| {
        errdefer std.debug.print("lost in phase={s} end={s}\n", .{ @tagName(phase), @tagName(end) });
        const lost = settle(with(base, .{ .end = end, .phase = phase, .fenced = true, .reveal = true }));
        try std.testing.expect(lost.lose_host and lost.then == .lost);
    };
}

test "stale watched feed reads settle without showing and retry only while staying with the Host" {
    const base: Ended = .{ .end = .complete, .phase = .activity, .watch_valid = false, .fenced = false, .transport_failed = false, .host_linked = true, .save = .idle, .configure_job = false, .copied = false, .status_read = false, .reveal = false, .inspection = .other, .reloads_skills = false, .quiescing = false, .inspection_queued = false };
    for ([_]bool{ false, true }) |reveal| for ([_]bool{ false, true }) |fenced| for ([_]bool{ false, true }) |quiescing| for ([_]bool{ false, true }) |inspection_queued| {
        const ended = with(base, .{ .phase = if (reveal) ReadPhase.fill else ReadPhase.activity, .reveal = reveal, .fenced = fenced, .quiescing = quiescing, .inspection_queued = inspection_queued });
        const plan = settle(ended);
        try std.testing.expect(plan.end == .absent);
        try std.testing.expectEqual(!fenced and !quiescing, plan.retry);
        try std.testing.expectEqual(fenced, plan.lose_host);
        try std.testing.expectEqual(@as(?anyerror, null), plan.failure);
        if (fenced) {
            try std.testing.expect(plan.then == .lost);
        } else if (reveal) {
            try std.testing.expect(plan.then == .reveal);
            try std.testing.expect(!plan.then.reveal.unavailable);
        } else {
            try std.testing.expect(plan.then == .show);
            try std.testing.expect(plan.then.show.shows == .none);
            try std.testing.expect(!plan.then.show.command_settled);
        }
    };
    const cancelled: departure.ReadEnd = .{ .cancelled = .{ .phase = .activity, .rendering = false } };
    const plan = settle(with(base, .{ .end = cancelled }));
    try std.testing.expect(plan.end == .cancelled);
    try std.testing.expect(!plan.retry);
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), plan.failure);
}

test "a read's result applies only when it completed, and its hint only to the first message still shown" {
    const failed = struct {
        fn at(phase: ReadPhase, rendering: bool) departure.ReadEnd {
            return .{ .failed = .{ .err = error.FileNotFound, .progress = .{ .phase = phase, .rendering = rendering } } };
        }
    }.at;
    const first: First = .{ .position = 1, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(1) } } } };
    const replaced: First = .{ .position = 2, .content = first.content };
    const base: Applied = .{ .end = .complete, .phase = .activity, .feed_landed = true, .diagnostic = false, .hint_owed = true, .labelled = false, .first = first, .hint_first = first, .status_adopted = false, .open_status = false, .watch_status = false };
    const none: Apply = .{ .result = .{ .withdraw_notice = false, .adopt = false, .status = false, .prepared_action = false, .hint = false } };
    const Case = struct { name: []const u8, read: Applied, want: Apply };
    const cases = [_]Case{
        .{ .name = "a landed scan adopts the chat", .read = base, .want = .{ .result = with(none.result, .{ .adopt = true }) } },
        .{ .name = "a fill adopts nothing", .read = with(base, .{ .phase = .fill }), .want = none },
        .{ .name = "an activity read that did not land adopts nothing", .read = with(base, .{ .feed_landed = false }), .want = none },
        .{ .name = "a permission read adopts and prepares its action", .read = with(base, .{ .phase = .permission, .feed_landed = false }), .want = .{ .result = with(none.result, .{ .adopt = true, .prepared_action = true }) } },
        .{ .name = "a tool withdraws the notice", .read = with(base, .{ .phase = .tool }), .want = .{ .result = with(none.result, .{ .withdraw_notice = true }) } },
        .{ .name = "an owed hint for the same first message applies", .read = with(base, .{ .phase = .hint }), .want = .{ .result = with(none.result, .{ .hint = true }) } },
        .{ .name = "a hint for a replaced first message does not", .read = with(base, .{ .phase = .hint, .hint_first = replaced }), .want = none },
        .{ .name = "a hint for a first message with other content does not", .read = with(base, .{ .phase = .hint, .hint_first = First{ .position = 1, .content = .{ .value = .{ .text = .{ .length = 1, .digest = @splat(2) } } } } }), .want = none },
        .{ .name = "a hint asked with no first message does not", .read = with(base, .{ .phase = .hint, .hint_first = @as(?First, null) }), .want = none },
        .{ .name = "a hint whose first message is gone does not", .read = with(base, .{ .phase = .hint, .first = @as(?First, null) }), .want = none },
        .{ .name = "a hint with neither first message does not", .read = with(base, .{ .phase = .hint, .first = @as(?First, null), .hint_first = @as(?First, null) }), .want = none },
        .{ .name = "a hint for a chat labelled since does not", .read = with(base, .{ .phase = .hint, .labelled = true }), .want = none },
        .{ .name = "an adopted scan that read the status applies it", .read = with(base, .{ .status_adopted = true }), .want = .{ .result = with(none.result, .{ .adopt = true, .status = true }) } },
        .{ .name = "an adopted read for an open chat info applies the status", .read = with(base, .{ .open_status = true }), .want = .{ .result = with(none.result, .{ .adopt = true, .status = true }) } },
        .{ .name = "an adopted read for a watched status applies it", .read = with(base, .{ .phase = .permission, .watch_status = true }), .want = .{ .result = with(none.result, .{ .adopt = true, .status = true, .prepared_action = true }) } },
        .{ .name = "a read that adopts nothing applies no status", .read = with(base, .{ .feed_landed = false, .status_adopted = true, .open_status = true, .watch_status = true }), .want = none },
        .{ .name = "a hint no longer owed does not", .read = with(base, .{ .phase = .hint, .hint_owed = false }), .want = none },
        .{ .name = "a cancelled read applies nothing", .read = with(base, .{ .end = departure.ReadEnd{ .cancelled = .{ .phase = .hint, .rendering = false } }, .phase = .hint }), .want = .none },
        .{ .name = "an absent read applies nothing", .read = with(base, .{ .end = departure.ReadEnd.absent }), .want = .none },
        .{ .name = "a failure while rendering applies nothing", .read = with(base, .{ .end = failed(.fill, true), .phase = .fill }), .want = .none },
        .{ .name = "a fill that failed preparing stops and says so", .read = with(base, .{ .end = failed(.fill, false), .phase = .fill }), .want = .{ .unavailable = .{ .fill = true, .say = true } } },
        .{ .name = "a pending diagnostic speaks instead", .read = with(base, .{ .end = failed(.tool, false), .phase = .tool, .diagnostic = true }), .want = .{ .unavailable = .{ .fill = false, .say = false } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.want, apply(case.read));
    }
}

fn with(base: anytype, changes: anytype) @TypeOf(base) {
    var result = base;
    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(result, name) = @field(changes, name);
    return result;
}

test "a read that failed while preparing says which page is unavailable" {
    try say_text.expect("! Tool output unavailable.", unavailable(.tool, .other).say);
    try say_text.expect("! Sent message unavailable.", unavailable(.recall, .other).say);
    try say_text.expect("! Inspection unavailable.", unavailable(.inspection, .command).say);
    try std.testing.expect(unavailable(.inspection, .copy) == .copy);
    try say_text.expect("! Messages unavailable; scroll to retry.", unavailable(.fill, .copy).say);
    try say_text.expect("! This directory is not writable.", copyFailure(true, error.ReadOnlyFileSystem));
    try say_text.expect("! Copy unavailable.", copyFailure(false, error.AccessDenied));
    try say_text.expect("! Copy unavailable.", copyFailure(true, error.BrokenPipe));
}
