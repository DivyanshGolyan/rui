const std = @import("std");

pub const Kind = enum {
    message,
    decision,
    session_retry,

    fn noun(self: Kind) []const u8 {
        return switch (self) {
            .message => "Message",
            .decision => "Decision",
            .session_retry => "Session retry",
        };
    }
};
pub const State = enum { not_started, submitting, unconfirmed, rejected };
pub const Publication = enum { not_sent, unknown, published };
pub const Accepted = struct { kind: Kind, key: [36]u8 };
pub const Recovery = union(enum) {
    none,
    not_sent: Kind,
    uncertain: [36]u8,
    saved: struct { original: Accepted, rejected: bool },
    accepted: Accepted,
};

pub const Original = struct { kind: Kind, state: State, publication: Publication, key: [36]u8 };

pub fn recovery(original: ?Original, accepted: ?Accepted) Recovery {
    const held = original orelse return if (accepted) |last| .{ .accepted = last } else .none;
    if (held.state == .not_started) return .{ .not_sent = held.kind };
    if (held.publication != .published) return .{ .uncertain = held.key };
    return .{ .saved = .{ .original = .{ .kind = held.kind, .key = held.key }, .rejected = held.state == .rejected } };
}

pub fn writeGuide(held: Recovery, out: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (held) {
        .none => {},
        .not_sent => |kind| try out.print("rui: {s} was not sent: capture did not begin. You may submit it again; no recovery record was published for this attempt.\n", .{kind.noun()}),
        .uncertain => |key| try out.print("rui: Capture not confirmed. Inspect rui request list for reserved key {s}; reservation does not prove publication. Recover only that original, never replacement input.\n", .{key}),
        .saved => |saved| {
            if (saved.rejected) {
                try out.print("rui: Original request rejected. Use rui request inspect {s} to inspect its saved outcome.\n", .{saved.original.key});
            } else try out.print("rui: {s} not confirmed. Use rui request recover {s} to retry the exact original; do not resubmit it.\n", .{ saved.original.kind.noun(), saved.original.key });
        },
        .accepted => |accepted| {
            if (accepted.kind == .message) {
                try out.print("rui: Message accepted; do not resubmit it. Use rui request read-result {s} for the same Message's answer.\n", .{accepted.key});
            } else try out.print("rui: {s} accepted; do not repeat it. Use rui request inspect {s} to inspect the same saved admission.\n", .{ accepted.kind.noun(), accepted.key });
        },
    }
}

/// How far the held original got: whether it was sent and whether its capture may have been published.
/// The worker reports capture and publication; the owner reports start, launch, failure, rejection and retirement.
pub const Progress = struct {
    state: State = .not_started,
    publication: Publication = .not_sent,

    pub const Event = enum {
        /// A new original begins: nothing sent, nothing published.
        begin,
        /// Its worker started.
        launched,
        /// The worker began a capture.
        capturing,
        /// The capture reached the Store.
        published,
        /// The worker failed; whether it may retry depends on how far the capture got.
        failed,
        /// The Host answered with a rejection.
        rejected,
        /// The original left; a later one starts unsent.
        retired,
    };

    pub fn update(self: *Progress, event: Event) void {
        switch (event) {
            .begin => self.* = .{},
            .launched => self.state = .submitting,
            .capturing => self.publication = capturing(self.publication),
            .published => self.publication = .published,
            .failed => self.state = failed(self.publication),
            .rejected => self.state = .rejected,
            .retired => self.publication = .not_sent,
        }
    }
};

fn failed(publication: Publication) State {
    return if (publication == .not_sent) .not_started else .unconfirmed;
}

pub fn retries(state: State) bool {
    return state != .rejected;
}

pub fn retriesAsMessage(state: State, plain_message: bool, in_flight: bool) bool {
    return !in_flight and plain_message and state == .unconfirmed;
}

pub fn discardable(state: State, in_flight: bool) bool {
    return !in_flight and state == .rejected;
}

fn capturing(publication: Publication) Publication {
    return if (publication == .not_sent) .unknown else publication;
}

test "an exit names the held original by how far it got, else the last accepted one" {
    const a: [36]u8 = @splat('A');
    const b: [36]u8 = @splat('B');
    const accepted: Accepted = .{ .kind = .message, .key = a };
    try std.testing.expectEqual(Recovery.none, recovery(null, null));
    try std.testing.expectEqual(Recovery{ .accepted = accepted }, recovery(null, accepted));
    for (std.enums.values(Publication)) |publication| {
        try std.testing.expectEqual(Recovery{ .not_sent = .decision }, recovery(.{ .kind = .decision, .state = .not_started, .publication = publication, .key = b }, accepted));
    }
    for ([_]State{ .submitting, .unconfirmed, .rejected }) |state| {
        for ([_]Publication{ .not_sent, .unknown }) |publication| {
            try std.testing.expectEqual(Recovery{ .uncertain = b }, recovery(.{ .kind = .message, .state = state, .publication = publication, .key = b }, accepted));
        }
        const saved = recovery(.{ .kind = .message, .state = state, .publication = .published, .key = b }, accepted);
        try std.testing.expectEqual(Accepted{ .kind = .message, .key = b }, saved.saved.original);
        try std.testing.expectEqual(state == .rejected, saved.saved.rejected);
    }
}

test "Ctrl-R resends any original not rejected, and only an unconfirmed plain Message with nothing in flight goes as a Message" {
    for (std.enums.values(State)) |state| {
        try std.testing.expectEqual(state != .rejected, retries(state));
        for ([_]bool{ false, true }) |plain| for ([_]bool{ false, true }) |in_flight| {
            try std.testing.expectEqual(state == .unconfirmed and plain and !in_flight, retriesAsMessage(state, plain, in_flight));
        };
    }
}

test "/discard drops only a rejected original once its worker joined" {
    for (std.enums.values(State)) |state| {
        try std.testing.expectEqual(state == .rejected, discardable(state, false));
        try std.testing.expect(!discardable(state, true));
    }
}

test "every progress event, from every state and publication, moves the original as its rule says" {
    for (std.enums.values(State)) |state| for (std.enums.values(Publication)) |publication| for (std.enums.values(Progress.Event)) |event| {
        errdefer std.debug.print("state={s} publication={s} event={s}\n", .{ @tagName(state), @tagName(publication), @tagName(event) });
        var progress: Progress = .{ .state = state, .publication = publication };
        progress.update(event);
        const want: Progress = switch (event) {
            .begin => .{},
            .launched => .{ .state = .submitting, .publication = publication },
            // A capture leaves an unsent original's publication unknown and keeps one an earlier capture reached.
            .capturing => .{ .state = state, .publication = if (publication == .published) .published else .unknown },
            .published => .{ .state = state, .publication = .published },
            // A failure before any capture leaves the original unsent; after one it may have been published.
            .failed => .{ .state = if (publication == .not_sent) .not_started else .unconfirmed, .publication = publication },
            .rejected => .{ .state = .rejected, .publication = publication },
            .retired => .{ .state = state, .publication = .not_sent },
        };
        try std.testing.expectEqual(want, progress);
    };
}

test "an exit guide names how to recover what it holds, and an accepted one says not to resend it" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const cases = [_]struct { Recovery, []const u8 }{
        .{ .none, "" },
        .{ .{ .not_sent = .message }, "rui: Message was not sent: capture did not begin. You may submit it again; no recovery record was published for this attempt.\n" },
        .{ .{ .not_sent = .session_retry }, "rui: Session retry was not sent: capture did not begin. You may submit it again; no recovery record was published for this attempt.\n" },
        .{ .{ .uncertain = key }, "rui: Capture not confirmed. Inspect rui request list for reserved key " ++ key ++ "; reservation does not prove publication. Recover only that original, never replacement input.\n" },
        .{ .{ .saved = .{ .original = .{ .kind = .decision, .key = key }, .rejected = true } }, "rui: Original request rejected. Use rui request inspect " ++ key ++ " to inspect its saved outcome.\n" },
        .{ .{ .saved = .{ .original = .{ .kind = .decision, .key = key }, .rejected = false } }, "rui: Decision not confirmed. Use rui request recover " ++ key ++ " to retry the exact original; do not resubmit it.\n" },
        .{ .{ .accepted = .{ .kind = .message, .key = key } }, "rui: Message accepted; do not resubmit it. Use rui request read-result " ++ key ++ " for the same Message's answer.\n" },
        .{ .{ .accepted = .{ .kind = .session_retry, .key = key } }, "rui: Session retry accepted; do not repeat it. Use rui request inspect " ++ key ++ " to inspect the same saved admission.\n" },
        .{ .{ .accepted = .{ .kind = .decision, .key = key } }, "rui: Decision accepted; do not repeat it. Use rui request inspect " ++ key ++ " to inspect the same saved admission.\n" },
    };
    for (cases) |case| {
        var bytes: [512]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try writeGuide(case[0], &out);
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}
