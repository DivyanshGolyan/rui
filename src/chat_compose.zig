const std = @import("std");
const Kind = @import("submission_state.zig").Kind;
const MessageRejection = @import("protocol.zig").MessageRejection;

const submission = @import("submission_core.zig");
const Handle = @import("draft_loan.zig").Handle;
const Send = @import("session_keys.zig").Facts.Send;
const Retry = @import("session_work.zig").RetryOffer;
const Phase = @import("session_upgrade.zig").Phase;
const ActionConsent = @import("ActionConsent.zig");
const consent = @import("session_consent.zig");
const slash_route = @import("slash_route.zig");

pub const Intent = submission.Intent(Handle);

pub const Action = union(enum) {
    message: struct { loan: Handle, first: ?submission.FirstCreation, defaults_revision: ?u64 },
    retry: u64,
    recover: []const u8,
    shortcut: ?u64,
    approval: consent.Outcome,
};

pub const Operation = union(enum) {
    nothing,
    submit: Intent,
    recover: ?[]const u8,
    refresh,
    withdraw,
    preview_limit,
    needs_decision,
    upgrade: Phase,
    restore: Handle,
};

pub const View = struct {
    send: Send,
    copy_message: bool,
    retry: ?Retry,
    recoverable: ?[36]u8,
    approval: ?ActionConsent.Request,
};

pub const Inspection = struct {
    key: [36]u8,
    last_error: ?anyerror,
    guidance: enum { retry, discard, approval, unavailable },
};

pub const Facts = struct {
    command_queued: bool = false,
    inspecting: bool = false,
    upgrade: Phase = .active,
    saving: bool = false,
    host_held: bool = false,
    opening: bool = false,
    first_ready: bool = true,
    reading_permission: bool = false,
    original: ?submission.View = null,
    unconfirmed: bool = false,
    settled: bool = false,
    awaited: ?u64 = null,
    approvals: ActionConsent.Offers = .{},
    retry: ?Retry = null,

    pub fn waiting(self: Facts) bool {
        return self.awaited != null or self.approvals.pending != null or self.approvals.current != null;
    }

    pub fn inspection(self: Facts) ?Inspection {
        const original = self.original orelse return null;
        return .{
            .key = original.key,
            .last_error = original.last_error,
            .guidance = if (original.state == .rejected) .discard else switch (self.recovery(null, null)) {
                .recover => .retry,
                .needs_decision, .preview_limit => .approval,
                else => .unavailable,
            },
        };
    }

    fn permitsRetry(self: Facts, send: Send) bool {
        return !self.waiting() and send.allowed();
    }

    pub fn view(self: Facts) View {
        const send: Send = .{
            .command_active = self.command_queued or self.inspecting,
            .upgrade = self.upgrade != .active,
            .saving = self.saving,
            .rejected = if (self.original) |held| held.state == .rejected else false,
            .host_held = self.host_held,
            .opening = self.opening or !self.first_ready,
            .preparing = self.approvals.pending != null or self.reading_permission or self.approvals.current != null,
            .submitting = self.original != null or self.settled,
        };
        return .{
            .send = send,
            .copy_message = !send.host_held and !send.upgrade and !send.saving and !send.command_active,
            .retry = if (self.permitsRetry(send)) self.retry else null,
            .recoverable = if (self.original != null and slash_route.recoverOffered(self.waiting(), self.unconfirmed)) self.original.?.key else null,
            .approval = self.approvals.current,
        };
    }

    pub const Busy = union(enum) { refresh, missing, refused: ?Send.Refusal };

    pub fn busy(self: Facts) Busy {
        const refusal = self.view().send.refusal();
        if (refusal == .submitting and self.settled and self.original == null) return .refresh;
        if (refusal == .opening and !self.first_ready) return .missing;
        return .{ .refused = refusal };
    }

    pub fn step(self: Facts, action: Action) Operation {
        return switch (action) {
            .message => |draft| if (!self.view().send.allowed())
                .{ .restore = draft.loan }
            else
                .{ .submit = if (draft.first) |first| .first(draft.loan, first, draft.defaults_revision) else .{ .message = draft.loan } },
            .retry => |offer| self.retryTurn(offer),
            .recover => |key| self.recovery(key, null),
            .shortcut => |offer| self.recovery(null, offer),
            .approval => |answer| if (self.host_held) .withdraw else switch (answer) {
                .preview_limit => .preview_limit,
                .decision => |decision| if (self.upgrade != .active) .{ .upgrade = self.upgrade } else .{ .submit = .{ .decision = decision } },
            },
        };
    }

    fn retryTurn(self: Facts, displayed: u64) Operation {
        if (!self.permitsRetry(self.view().send)) return .nothing;
        return .{ .submit = .{ .session_retry = displayed } };
    }

    fn recovery(self: Facts, key: ?[]const u8, displayed: ?u64) Operation {
        if (self.upgrade != .active) return .{ .upgrade = self.upgrade };
        return switch (slash_route.recovery(.{
            .host_held = self.host_held,
            .card_waits = self.waiting(),
            .held_send = self.original != null or key != null,
            .settled = self.settled,
            .retry_offered = displayed != null,
        })) {
            .nothing => .nothing,
            .needs_decision => if (self.approvals.current != null and !self.approvals.current.?.complete) .preview_limit else .needs_decision,
            .recover => if (self.original == null) .nothing else .{ .recover = key },
            .refresh => .refresh,
            .retry => self.retryTurn(displayed.?),
        };
    }
};

pub const Show = union(enum) {
    nothing,
    cleared,
    decision_confirmed,
    first_rejected,
    retry_gone,
    rejection: enum { unserved, code },
    first_failure,
    too_large,
};

pub const Consequences = struct {
    show: Show,
    discard: bool = false,
    refresh: bool = false,
    attach: ?submission.Created = null,
    follow: Operation = .nothing,
};

pub fn ended(end: submission.End, phase: Phase) Consequences {
    switch (end) {
        .absent => return .{ .show = .nothing },
        .accepted => |accepted| {
            var result: Consequences = .{
                .show = if (accepted.confirmed and accepted.kind == .decision) .decision_confirmed else .cleared,
                .attach = accepted.created,
                .refresh = true,
            };
            if (accepted.denies) |action| result.follow = if (phase != .active) .{ .upgrade = phase } else .{ .submit = .{ .decision = .{ .action = action, .choice = .deny } } };
            return result;
        },
        .rejected => |rejected| {
            if (rejected.first_key != null) return .{ .show = .first_rejected };
            const code = rejected.code.slice();
            if (rejected.kind == .session_retry and std.mem.eql(u8, code, "retry_unavailable")) return .{ .show = .retry_gone, .discard = true, .refresh = true };
            const unserved = rejected.kind == .message and std.mem.eql(u8, code, @tagName(MessageRejection.model_capability_unavailable));
            return .{ .show = .{ .rejection = if (unserved) .unserved else .code } };
        },
        .failed => |failed| return .{ .show = if (failed.first_not_sent) .first_failure else if (failed.err == error.EnvironmentTooLarge) .too_large else .cleared },
    }
}

test "chat actions preserve the displayed retry and never substitute an unrelated original" {
    var facts: Facts = .{ .retry = .{ .turn = 7, .offer = 91 } };
    const shown = facts.view();
    for (0..4) |_| try std.testing.expectEqual(shown, facts.view());
    facts.retry.?.offer = 92;
    const offer = shown.retry.?.offer;
    for ([_]Action{ .{ .retry = offer }, .{ .shortcut = offer } }) |gesture| {
        try std.testing.expectEqual(@as(u64, 91), facts.step(gesture).submit.session_retry);
    }
    try std.testing.expect(facts.step(.{ .shortcut = null }) == .nothing);
    const key: [36]u8 = @splat('B');
    facts.original = .{ .kind = .message, .state = .unconfirmed, .key = key, .last_error = null };
    facts.unconfirmed = true;
    try std.testing.expectEqual(key, facts.view().recoverable.?);
    try std.testing.expect(facts.step(.{ .retry = offer }) == .nothing);
    try std.testing.expect(facts.step(.{ .shortcut = offer }).recover == null);
    try std.testing.expectEqualStrings(&key, facts.step(.{ .recover = &key }).recover.?);
    facts.approvals.current = .{ .action = 19, .complete = true };
    try std.testing.expect(facts.view().recoverable == null);
    try std.testing.expect(facts.step(.{ .recover = &key }) == .needs_decision);
    try std.testing.expect(facts.step(.{ .shortcut = offer }) == .needs_decision);
    facts.original = null;
    facts.unconfirmed = false;
    try std.testing.expect(facts.view().retry == null);
    try std.testing.expect(facts.step(.{ .retry = offer }) == .nothing);
    facts.approvals.current = null;
    facts.settled = true;
    try std.testing.expect(facts.step(.{ .shortcut = offer }) == .refresh);
    try std.testing.expect(facts.busy() == .refresh);
}

test "chat actions wait for an awaited or prepared Action before card adoption" {
    const key: [36]u8 = @splat('B');
    for ([_]Facts{ .{ .awaited = 17 }, .{ .approvals = .{ .pending = 17 } } }) |pending| {
        var facts = pending;
        facts.retry = .{ .turn = 7, .offer = 92 };
        try std.testing.expect(facts.view().retry == null);
        try std.testing.expect(facts.step(.{ .retry = 91 }) == .nothing);
        facts.original = .{ .kind = .message, .state = .unconfirmed, .key = key, .last_error = null };
        facts.unconfirmed = true;
        try std.testing.expect(facts.view().recoverable == null);
        try std.testing.expect(facts.step(.{ .recover = &key }) == .needs_decision);
        try std.testing.expect(facts.step(.{ .shortcut = 91 }) == .needs_decision);
        facts.awaited = null;
        facts.approvals = .{};
        try std.testing.expectEqual(key, facts.view().recoverable.?);
        try std.testing.expectEqualStrings(&key, facts.step(.{ .recover = &key }).recover.?);
    }
}

test "chat actions offer the inspection retry only when the shortcut would recover" {
    var facts: Facts = .{};
    try std.testing.expect(facts.inspection() == null);
    facts.original = .{ .kind = .decision, .state = .unconfirmed, .key = @splat('D'), .last_error = error.Cancelled };
    try std.testing.expect(facts.inspection().?.guidance == .retry);
    facts.approvals.current = .{ .action = 21, .complete = false };
    try std.testing.expect(facts.inspection().?.guidance == .approval);
    facts.approvals = .{ .pending = 21 };
    try std.testing.expect(facts.inspection().?.guidance == .approval);
    facts.approvals = .{};
    facts.upgrade = .blocked;
    try std.testing.expect(facts.inspection().?.guidance == .unavailable);
    facts.upgrade = .active;
    facts.host_held = true;
    try std.testing.expect(facts.inspection().?.guidance == .unavailable);
    facts.original.?.state = .rejected;
    try std.testing.expect(facts.inspection().?.guidance == .discard);
}

test "chat actions apply the same send constraints to displayed and activated offers" {
    const cases = [_]struct { Facts, Send.Refusal }{
        .{ .{ .command_queued = true }, .command },
        .{ .{ .inspecting = true }, .command },
        .{ .{ .upgrade = .reobserving }, .upgrade },
        .{ .{ .saving = true }, .saving },
        .{ .{ .original = .{ .kind = .decision, .state = .rejected, .key = @splat('B'), .last_error = null } }, .rejected },
        .{ .{ .host_held = true }, .host },
        .{ .{ .opening = true }, .opening },
        .{ .{ .first_ready = false }, .opening },
        .{ .{ .approvals = .{ .pending = 7 } }, .preparing },
        .{ .{ .reading_permission = true }, .preparing },
        .{ .{ .approvals = .{ .current = .{ .action = 17, .complete = false } } }, .preparing },
        .{ .{ .settled = true }, .submitting },
    };
    const loan: Handle = .{ .generation = 4, .serial = 2 };
    for (cases) |case| {
        var facts = case[0];
        facts.retry = .{ .turn = 7, .offer = 92 };
        const view = facts.view();
        try std.testing.expectEqual(case[1], view.send.refusal().?);
        try std.testing.expect(view.retry == null);
        const can_copy = switch (case[1]) {
            .command, .upgrade, .saving, .host => false,
            .rejected, .opening, .preparing, .submitting => true,
        };
        try std.testing.expectEqual(can_copy, view.copy_message);
        try std.testing.expect(facts.step(.{ .retry = 91 }) == .nothing);
        try std.testing.expectEqual(loan, facts.step(.{ .message = .{ .loan = loan, .first = null, .defaults_revision = null } }).restore);
        facts.host_held = true;
        try std.testing.expect(!facts.view().copy_message);
    }
    try std.testing.expect((Facts{}).view().copy_message);
    const first: submission.FirstCreation = .{ .route = .{ .connection = @import("connection.zig").Name.parse("codex").?, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
    const intent = (Facts{}).step(.{ .message = .{ .loan = loan, .first = first, .defaults_revision = 42 } }).submit;
    try std.testing.expectEqual(loan, intent.first_message.ticket);
    try std.testing.expectEqual(@as(?u64, 42), intent.first_message.creation.defaults_revision);
}

test "chat actions retain limited approvals until denial and withdraw on Host loss" {
    for ([_]bool{ false, true }) |complete| {
        var card: ActionConsent = .{};
        card.apply(.{ .adopt = .{ .action = 17, .complete = true } });
        try std.testing.expect(card.draw());
        card.apply(.{ .adopt = .{ .action = 19, .complete = complete } });
        const facts: Facts = .{ .approvals = card.offers() };
        const shown = facts.view().approval.?;
        try std.testing.expect(card.choose(.{ .action = shown.action, .choice = .allow_once }) == null);
        try std.testing.expect(card.choose(.{ .action = shown.action, .choice = .deny }) == null);
        try std.testing.expect(card.draw());
        try std.testing.expect(card.choose(.{ .action = 17, .choice = .allow_once }) == null);
        const allow = card.choose(.{ .action = shown.action, .choice = .allow_once }).?;
        if (!complete) {
            try std.testing.expect(facts.step(.{ .approval = allow }) == .preview_limit);
            try std.testing.expect(card.asking());
        }
        const answer = if (complete) allow else card.choose(.{ .action = shown.action, .choice = .deny }).?;
        const act: Action = .{ .approval = answer };
        try std.testing.expectEqual(consent.Decision{ .action = 19, .choice = if (complete) .allow_once else .deny }, facts.step(act).submit.decision);
        try std.testing.expect((Facts{ .host_held = true }).step(act) == .withdraw);
        try std.testing.expect((Facts{ .upgrade = .blocked }).step(act) == .upgrade);
        try std.testing.expect(!card.asking());
    }
}

test "a refused chat operation changes only its own retry or provider guidance" {
    const Case = struct { code: []const u8, retry_gone: bool, unserved: bool };
    for ([_]Case{
        .{ .code = "retry_unavailable", .retry_gone = true, .unserved = false },
        .{ .code = "model_capability_unavailable", .retry_gone = false, .unserved = true },
        .{ .code = "invalid_request", .retry_gone = false, .unserved = false },
        .{ .code = "", .retry_gone = false, .unserved = false },
    }) |case| for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |first| {
        const result = ended(.{ .rejected = .{ .kind = kind, .first_key = if (first) @splat('K') else null, .code = try .from(case.code) } }, .active);
        const gone = !first and kind == .session_retry and case.retry_gone;
        const want: Show = if (first) .first_rejected else if (gone) .retry_gone else .{ .rejection = if (kind == .message and case.unserved) .unserved else .code };
        try std.testing.expectEqual(want, result.show);
        try std.testing.expectEqual(gone, result.discard);
        try std.testing.expectEqual(gone, result.refresh);
        try std.testing.expect(result.follow == .nothing);
    };
}

test "chat acceptance refreshes and only an accepted reason can start the next denial" {
    try std.testing.expect(ended(.absent, .active).show == .nothing);
    for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |confirmed| {
        const accepted = ended(.{ .accepted = .{ .kind = kind, .confirmed = confirmed } }, .active);
        try std.testing.expectEqual(confirmed and kind == .decision, accepted.show == .decision_confirmed);
        try std.testing.expect(accepted.refresh and accepted.follow == .nothing);
    };
    const reason: submission.End = .{ .accepted = .{ .kind = .message, .confirmed = false, .denies = 19 } };
    try std.testing.expectEqual(consent.Decision{ .action = 19, .choice = .deny }, ended(reason, .active).follow.submit.decision);
    try std.testing.expect(ended(reason, .quiescing).follow == .upgrade);
    for ([_]bool{ false, true }) |first| for ([_]bool{ false, true }) |large| {
        const failed = ended(.{ .failed = .{ .first_not_sent = first, .err = if (large) error.EnvironmentTooLarge else error.Cancelled } }, .active);
        const want: Show = if (first) .first_failure else if (large) .too_large else .cleared;
        try std.testing.expectEqual(want, failed.show);
        try std.testing.expect(failed.follow == .nothing and !failed.refresh);
    };
}

test "chat actions recover one captured loan, refresh once and leave the next draft alone" {
    const loan: Handle = .{ .generation = 5, .serial = 1 };
    const key: [36]u8 = @splat('K');
    var core: submission.Core(Handle) = .{ .destination = .{ .existing = "k7m2qx" } };
    const draft = (Facts{}).step(.{ .message = .{ .loan = loan, .first = null, .defaults_revision = null } });
    _ = try core.step(.{ .begin = .{ .intent = draft.submit, .before = null } });
    const original = (try core.step(.{ .reserved = key })).launch.?;
    const wrong = (Facts{ .original = core.facts().view }).step(.{ .recover = "other" });
    try std.testing.expectError(error.OriginalBindingMismatch, core.step(.{ .recover = wrong.recover }));
    for (0..2) |_| {
        const facts: Facts = .{ .original = core.facts().view };
        const target = facts.step(.{ .shortcut = 91 }).recover;
        _ = try core.step(.{ .recover = target });
        try std.testing.expect((try core.step(.busy)).launch == null);
    }
    const lost = try core.step(.{ .joined = .{ .attempt = original.attempt, .capture = .published, .sealed = false, .result = error.ConnectionResetByPeer } });
    try std.testing.expect(lost.release == null and !ended(lost.end, .active).refresh);
    const retry = (try core.step(.idle)).launch.?;
    try std.testing.expectEqual(key, retry.attempt.key);
    try std.testing.expectEqual(loan, retry.intent.message);
    const receipt: submission.Joined = .{ .attempt = retry.attempt, .sealed = false, .result = .{ .answer = .{ .replayed = true, .result = .{ .accepted = .{ .message = .{ .admission = 8 } } } }, .session = "k7m2qx", .store = .{} } };
    const accepted = try core.step(.{ .joined = receipt });
    try std.testing.expectEqual(loan, accepted.release.?);
    try std.testing.expect(ended(accepted.end, .active).refresh);
    const duplicate = try core.step(.{ .joined = receipt });
    try std.testing.expect(duplicate.release == null and !ended(duplicate.end, .active).refresh);
    try std.testing.expect((try core.step(.idle)).launch == null);
    const next: Handle = .{ .generation = 5, .serial = 2 };
    const ready: Facts = .{ .original = core.facts().view, .settled = core.facts().message_settled };
    try std.testing.expectEqual(next, ready.step(.{ .message = .{ .loan = next, .first = null, .defaults_revision = null } }).submit.message);
}
