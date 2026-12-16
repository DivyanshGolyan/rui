const std = @import("std");
const session_notice = @import("session_notice.zig");
const submission_state = @import("submission_state.zig");

pub const Outcome = enum {
    detached,
    interrupted,
    returned,
    list,
    new_session,

    pub fn staysInApp(self: Outcome) bool {
        return switch (self) {
            .returned, .list, .new_session => true,
            .detached, .interrupted => false,
        };
    }
};

pub const Presence = union(enum) {
    here,
    leaving: Outcome,

    pub const Ask = enum { close, list, follow, new_chat, detach };
    pub const Facts = struct {
        held: ?submission_state.State,
        published: bool,
        draft_empty: bool,
        action: bool,
        command: bool,
    };
    pub const Answer = union(enum) { ignored, stay: []const u8, leave: Outcome };

    pub fn update(presence: *Presence, ask: Ask, facts: Facts) Answer {
        const answer = presence.decide(ask, facts);
        if (answer == .leave) presence.* = .{ .leaving = answer.leave };
        return answer;
    }

    fn decide(presence: Presence, ask: Ask, facts: Facts) Answer {
        if (presence == .leaving) return .ignored;
        return switch (ask) {
            .detach => .{ .leave = .detached },
            .close, .list => switch (session_notice.close(facts.held, facts.published, facts.draft_empty)) {
                .leave => .{ .leave = if (ask == .list) .list else .returned },
                .stay => |why| .{ .stay = why },
            },
            .follow, .new_chat => switch (session_notice.follow(facts.held, facts.published, facts.draft_empty, facts.action, facts.command)) {
                .leave => .{ .leave = if (ask == .follow) .returned else .new_session },
                .stay => |why| .{ .stay = why },
            },
        };
    }
};

pub const ReadPhase = @import("read_phase.zig").ReadPhase;
pub const Mode = enum { active, inspection, final_exit };
pub const ReadEnd = union(enum) {
    absent,
    complete,
    cancelled: Progress,
    failed: struct { err: anyerror, progress: Progress },

    pub const Progress = struct { phase: ReadPhase, rendering: bool };

    pub fn preparationFailure(self: ReadEnd) bool {
        return self == .failed and self.failed.err != error.CanonicalStoreFailure and
            (self.failed.progress.phase == .fill or self.failed.progress.phase == .inspection or self.failed.progress.phase == .tool or self.failed.progress.phase == .images or self.failed.progress.phase == .recall) and
            !self.failed.progress.rendering;
    }

    pub fn failure(self: ReadEnd, mode: Mode) ?anyerror {
        return switch (self) {
            .absent, .complete => null,
            .cancelled => if (mode == .active) error.Cancelled else null,
            .failed => |failed| if (mode != .final_exit and self.preparationFailure()) null else failed.err,
        };
    }
};

pub const Settled = struct {
    restored: anyerror!void,
    reader: ReadEnd,
    admission_error: ?anyerror,
    skills_error: ?anyerror = null,

    pub fn failure(self: Settled, mode: Mode, cause: ?anyerror) ?anyerror {
        self.restored catch |err| return err;
        const reader_error = self.reader.failure(mode);
        if (reader_error) |err| if (err == error.CanonicalStoreFailure) return err;
        if (self.admission_error) |err| if (err == error.CanonicalStoreFailure) return err;
        if (self.skills_error) |err| return err;
        if (cause) |err| if (err != error.InteractiveInterrupted) return err;
        if (reader_error) |err| return err;
        if (mode == .final_exit) if (self.admission_error) |err| if (err != error.Cancelled) return err;
        return null;
    }
};

pub const Leaving = struct {
    unresolved: bool = false,
    action_view: bool = false,
    first_action: ?u64 = null,
    guidance: bool = false,

    pub fn guides(leaving: Leaving) bool {
        return leaving.guidance or leaving.unresolved or leaving.action_view;
    }
};

pub const Exit = struct {
    end: anyerror!Outcome,
    action: ?u64,
    failure: ?anyerror,
    recovery_before_notice: bool,
    failure_notice: bool,
    has_guidance: bool,

    pub fn advice(self: Exit) ?[]const u8 {
        const failure = self.failure orelse return null;
        return switch (failure) {
            error.TerminalTooSmall => "rui: Enlarge the terminal and resume this Session. Required instructions do not fit; nothing was authorized by the clipped view.\n",
            error.TerminalTooLarge => "rui: Rui supports at most 49,152 terminal cells (for example 256 × 192). Shrink the terminal and resume; saved content is unchanged.\n",
            error.OutOfMemory, error.UnrepresentableTerminalGrapheme, error.DisplayGraphemeTooLarge => "rui: This frame exceeds Rui's bounded display. Shrink the terminal and resume; saved content is unchanged. One-shot session, request and action commands remain available.\n",
            else => null,
        };
    }
};

pub fn exit(settled: Settled, ended: anyerror!Outcome, leaving: Leaving) Exit {
    const cause: ?anyerror = if (ended) |_| null else |err| err;
    const failure = settled.failure(.final_exit, cause);
    const recovery = failure != null or leaving.unresolved;
    const restored = if (settled.restored) |_| true else |_| false;
    return .{
        .end = if (failure) |err| err else ended,
        .action = if (leaving.action_view) leaving.first_action else null,
        .failure = failure,
        .recovery_before_notice = recovery,
        .failure_notice = leaving.action_view and restored,
        .has_guidance = leaving.guides() or recovery,
    };
}

pub const Close = struct {
    pub const Notice = enum { none, guide, hint };

    notice: Notice,
    err: ?anyerror = null,

    pub fn of(chat: anyerror!void, overview: anyerror!void, departure: ?Exit) Close {
        const failed: Notice = if (std.meta.isError(overview) and !std.meta.isError(chat)) .none else .hint;
        const err: ?anyerror = if (overview) |_| (if (chat) |_| null else |e| e) else |e| e;
        const settled = departure orelse return .{ .notice = if (err == null) .none else failed, .err = err };
        const end = settled.end catch |e| return .{ .notice = if (settled.failure_notice) .guide else failed, .err = e };
        return switch (end) {
            .detached, .interrupted => .{ .notice = .guide },
            .returned, .list, .new_session => unreachable,
        };
    }
};

test "leaving a chat prints one resume notice" {
    const Case = struct { chat: anyerror!void = {}, overview: anyerror!void = {}, end: ?(anyerror!Outcome) = null, failure_notice: bool = false, want: Close };
    const cases = [_]Case{
        .{ .want = .{ .notice = .none } },
        .{ .chat = error.Lent, .want = .{ .notice = .hint, .err = error.Lent } },
        .{ .end = .detached, .want = .{ .notice = .guide } },
        .{ .end = .interrupted, .chat = error.Ignored, .want = .{ .notice = .guide } },
        .{ .end = error.Lent, .want = .{ .notice = .hint, .err = error.Lent } },
        .{ .end = error.Lent, .failure_notice = true, .want = .{ .notice = .guide, .err = error.Lent } },
        .{ .overview = error.Listing, .want = .{ .notice = .none, .err = error.Listing } },
        .{ .chat = error.Lent, .overview = error.Listing, .want = .{ .notice = .hint, .err = error.Listing } },
        .{ .overview = error.Listing, .end = error.Listing, .want = .{ .notice = .none, .err = error.Listing } },
        .{ .overview = error.Listing, .end = error.Listing, .failure_notice = true, .want = .{ .notice = .guide, .err = error.Listing } },
        .{ .overview = error.Listing, .end = .detached, .want = .{ .notice = .guide } },
    };
    for (cases) |case| {
        const departure: ?Exit = if (case.end) |end| .{ .end = end, .action = 7, .failure = null, .recovery_before_notice = false, .failure_notice = case.failure_notice, .has_guidance = false } else null;
        const got = Close.of(case.chat, case.overview, departure);
        try std.testing.expectEqual(case.want.notice, got.notice);
        try std.testing.expectEqual(case.want.err, got.err);
    }
}

test "departure settlement precedence and reader exit policies retain independent facts" {
    for ([_]Mode{ .active, .inspection, .final_exit }) |mode| {
        const settled: Settled = .{ .restored = error.TerminalRestoreFailed, .reader = .absent, .admission_error = error.CanonicalStoreFailure };
        try std.testing.expectEqual(error.TerminalRestoreFailed, settled.failure(mode, error.InteractiveInterrupted).?);
        const restored: Settled = .{ .restored = {}, .reader = .absent, .admission_error = error.CanonicalStoreFailure };
        try std.testing.expectEqual(error.CanonicalStoreFailure, restored.failure(mode, error.InteractiveInterrupted).?);
    }
    for ([_]ReadPhase{ .fill, .tool, .images, .inspection, .recall }) |phase| {
        const preparation: ReadEnd = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = phase, .rendering = false } } };
        try std.testing.expect(preparation.failure(.active) == null);
        try std.testing.expect(preparation.failure(.inspection) == null);
        try std.testing.expectEqual(error.ConnectionResetByPeer, preparation.failure(.final_exit).?);
        var rendering = preparation;
        rendering.failed.progress.rendering = true;
        try std.testing.expectEqual(error.ConnectionResetByPeer, rendering.failure(.inspection).?);
    }
    for (std.enums.values(ReadPhase)) |phase| {
        const cancelled: ReadEnd = .{ .cancelled = .{ .phase = phase, .rendering = true } };
        try std.testing.expectEqual(error.Cancelled, cancelled.failure(.active).?);
        try std.testing.expect(cancelled.failure(.inspection) == null);
        try std.testing.expect(cancelled.failure(.final_exit) == null);
    }
}

test "departure interruption alone leaves a clean exit and substantive errors primary" {
    const clean: Settled = .{ .restored = {}, .reader = .complete, .admission_error = null };
    const finished = exit(clean, error.InteractiveInterrupted, .{});
    try std.testing.expect(finished.failure == null and !finished.recovery_before_notice);
    for ([_]anyerror{ error.CanonicalStoreFailure, error.WriteFailed, error.InvalidObservation }) |err| {
        try std.testing.expectEqual(err, exit(clean, err, .{}).failure.?);
    }
}

test "departure joined fact matrix preserves precedence and recovery" {
    const Row = struct {
        reader: ReadEnd,
        admission: ?anyerror = null,
        cause: ?anyerror = null,
        inspection_error: ?anyerror = null,
        exit_error: ?anyerror = null,
    };
    const cases = [_]Row{
        .{ .reader = .absent },
        .{ .reader = .complete, .admission = error.Cancelled },
        .{ .reader = .absent, .admission = error.ConnectionResetByPeer, .exit_error = error.ConnectionResetByPeer },
        .{ .reader = .complete, .admission = error.CanonicalStoreFailure, .cause = error.WriteFailed, .inspection_error = error.CanonicalStoreFailure, .exit_error = error.CanonicalStoreFailure },
        .{ .reader = .{ .failed = .{ .err = error.CanonicalStoreFailure, .progress = .{ .phase = .fill, .rendering = false } } }, .inspection_error = error.CanonicalStoreFailure, .exit_error = error.CanonicalStoreFailure },
        .{ .reader = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .tool, .rendering = false } } }, .exit_error = error.ConnectionResetByPeer },
        .{ .reader = .{ .failed = .{ .err = error.ConnectionResetByPeer, .progress = .{ .phase = .tool, .rendering = true } } }, .cause = error.WriteFailed, .inspection_error = error.ConnectionResetByPeer, .exit_error = error.WriteFailed },
        .{ .reader = .{ .cancelled = .{ .phase = .activity, .rendering = false } } },
        .{ .reader = .{ .cancelled = .{ .phase = .permission, .rendering = false } } },
    };
    for (cases) |row| {
        for ([_]?anyerror{ null, error.TerminalCleanupFailed, error.TerminalRestoreFailed }) |restore_error| {
            const facts: Settled = .{ .restored = if (restore_error) |err| err else {}, .reader = row.reader, .admission_error = row.admission };
            try std.testing.expectEqual(if (restore_error != null) restore_error else row.inspection_error, facts.failure(.inspection, null));
            for ([_]bool{ false, true }) |unresolved| {
                const plan = exit(facts, if (row.cause) |err| err else .detached, .{ .unresolved = unresolved });
                const expected_error: ?anyerror = if (restore_error != null) restore_error else row.exit_error;
                try std.testing.expectEqual(expected_error, plan.failure);
                try std.testing.expectEqual(expected_error != null or unresolved, plan.recovery_before_notice);
            }
        }
    }
}

test "departure only historical fill preparation recovers while live scans and canonical failures remain fatal" {
    for ([_]ReadPhase{ .fill, .activity, .permission }) |phase| {
        for ([_]bool{ false, true }) |rendering| {
            for ([_]anyerror{ error.ConnectionResetByPeer, error.CanonicalStoreFailure }) |err| {
                const end: ReadEnd = .{ .failed = .{ .err = err, .progress = .{ .phase = phase, .rendering = rendering } } };
                const recoverable = phase == .fill and !rendering and err != error.CanonicalStoreFailure;
                try std.testing.expectEqual(recoverable, end.preparationFailure());
                for ([_]Mode{ .active, .inspection }) |mode| {
                    if (recoverable) try std.testing.expect(end.failure(mode) == null) else try std.testing.expect(end.failure(mode).? == err);
                }
                try std.testing.expectEqual(err, end.failure(.final_exit).?);
                const cancelled: ReadEnd = .{ .cancelled = .{ .phase = phase, .rendering = rendering } };
                try std.testing.expect(!cancelled.preparationFailure());
                try std.testing.expectEqual(error.Cancelled, cancelled.failure(.active).?);
            }
        }
    }
}

fn expectedAnswer(presence: Presence, ask: Presence.Ask, facts: Presence.Facts) Presence.Answer {
    if (presence == .leaving) return .ignored;
    if (ask == .detach) return .{ .leave = .detached };
    if (ask == .follow or ask == .new_chat) {
        if (facts.action) return .{ .stay = "Links open once the Action is decided." };
        if (facts.command) return .{ .stay = "Links open once the command ends." };
    }
    const outcome: Outcome = switch (ask) {
        .list => .list,
        .new_chat => .new_session,
        .close, .follow => .returned,
        .detach => unreachable,
    };
    if (facts.held) |state| switch (state) {
        .not_started => return .{ .stay = "Esc returns to the overview once ctrl+r retries the original." },
        .submitting => return .{ .stay = "Esc returns to the overview once the original is confirmed." },
        .unconfirmed => if (!facts.published) return .{ .stay = "Esc returns to the overview once ctrl+r retries the original." },
        .rejected => {},
    };
    if (facts.draft_empty) return .{ .leave = outcome };
    return .{ .stay = "Esc returns to the overview once the draft is empty." };
}

test "SUI-231 a Session leaves only on a departure its guards allow, and never twice" {
    const held_states = [_]?submission_state.State{ null, .not_started, .submitting, .unconfirmed, .rejected };
    const presences = [_]Presence{ .here, .{ .leaving = .detached }, .{ .leaving = .interrupted }, .{ .leaving = .returned }, .{ .leaving = .list }, .{ .leaving = .new_session } };
    for (presences) |presence| for (std.enums.values(Presence.Ask)) |ask| for (held_states) |held| {
        for ([_]bool{ false, true }) |published| for ([_]bool{ false, true }) |draft_empty| for ([_]bool{ false, true }) |action| for ([_]bool{ false, true }) |command| {
            const facts: Presence.Facts = .{ .held = held, .published = published, .draft_empty = draft_empty, .action = action, .command = command };
            const want = expectedAnswer(presence, ask, facts);
            var after = presence;
            const got = after.update(ask, facts);
            try std.testing.expectEqual(if (got == .leave) Presence{ .leaving = got.leave } else presence, after);
            try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
            switch (want) {
                .ignored => {},
                .stay => |why| try std.testing.expectEqualStrings(why, got.stay),
                .leave => |outcome| try std.testing.expectEqual(outcome, got.leave),
            }
        };
    };
}

test "an Action's notice prints only on a restored terminal, and any guide, recovery or failure counts as guidance" {
    for ([_]?anyerror{ null, error.TerminalRestoreFailed }) |restore_error| for ([_]?anyerror{ null, error.WriteFailed }) |cause| for ([_]bool{ false, true }) |unresolved| for ([_]bool{ false, true }) |action_view| for ([_]bool{ false, true }) |guidance| {
        errdefer std.debug.print("restore={?} cause={?} unresolved={} action={} guidance={}\n", .{ restore_error, cause, unresolved, action_view, guidance });
        const settled: Settled = .{ .restored = if (restore_error) |err| err else {}, .reader = .complete, .admission_error = null };
        const plan = exit(settled, if (cause) |err| err else .detached, .{ .unresolved = unresolved, .action_view = action_view, .first_action = 9, .guidance = guidance });
        try std.testing.expectEqual(action_view and restore_error == null, plan.failure_notice);
        try std.testing.expectEqual(if (action_view) @as(?u64, 9) else null, plan.action);
        const end: anyerror!Outcome = if (plan.failure) |err| err else if (cause) |err| err else .detached;
        try std.testing.expectEqual(end, plan.end);
        try std.testing.expectEqual(guidance or unresolved or action_view or plan.failure != null, plan.has_guidance);
    };
}

test "a departure that failed on the terminal's size or Rui's bounded display tells the person how to resume, and no other departure does" {
    const too_small = "rui: Enlarge the terminal and resume this Session. Required instructions do not fit; nothing was authorized by the clipped view.\n";
    const too_large = "rui: Rui supports at most 49,152 terminal cells (for example 256 × 192). Shrink the terminal and resume; saved content is unchanged.\n";
    const bounded = "rui: This frame exceeds Rui's bounded display. Shrink the terminal and resume; saved content is unchanged. One-shot session, request and action commands remain available.\n";
    const Case = struct { failure: ?anyerror, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .failure = null, .want = null },
        .{ .failure = error.TerminalTooSmall, .want = too_small },
        .{ .failure = error.TerminalTooLarge, .want = too_large },
        .{ .failure = error.OutOfMemory, .want = bounded },
        .{ .failure = error.UnrepresentableTerminalGrapheme, .want = bounded },
        .{ .failure = error.DisplayGraphemeTooLarge, .want = bounded },
        .{ .failure = error.CanonicalStoreFailure, .want = null },
        .{ .failure = error.InteractiveInterrupted, .want = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        const left: Exit = .{ .end = .detached, .action = null, .failure = case.failure, .recovery_before_notice = false, .failure_notice = false, .has_guidance = false };
        try std.testing.expectEqualDeep(case.want, left.advice());
    }
}
