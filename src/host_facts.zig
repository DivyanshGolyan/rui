//! What a viewer knows about its Host: the last read, and how the last start it asked for went.
//! One transition function (`HostFacts.apply`) takes each thing that happened, so the shell never
//! sets either fact by hand. Pure: no allocator, no I/O.

const std = @import("std");
const host_restart = @import("host_restart.zig");
const keymap = @import("keymap.zig");
const start_key = std.fmt.comptimePrint("{u}", .{keymap.letter(.start_host)});
const start_label = start_key ++ " start";
const retry_label = start_key ++ " retry";
const start_report = @import("start_report.zig");
const view = @import("overview_view.zig");

/// The last Host read.
pub const Observation = union(enum) {
    unread,
    ready: struct { facts: view.Host, paused: bool = false },
    stopped: host_restart.LastStop,
    unavailable,
    incompatible,
    unreadable,

    pub fn facts(self: Observation) ?view.Host {
        return switch (self) {
            .ready => |ready| ready.facts,
            else => null,
        };
    }

    pub fn restartSeen(self: Observation) host_restart.Seen {
        return switch (self) {
            .unread, .ready => .up,
            .stopped => |stop| .{ .stopped = stop },
            .unavailable, .incompatible, .unreadable => .held,
        };
    }

    /// The running Host's instance, once a read saw it ready.
    pub fn instance(self: Observation) ?[16]u8 {
        const host = self.facts() orelse return null;
        return host.instance;
    }

    /// The Host cannot serve requests now.
    pub fn held(self: Observation) bool {
        return switch (self) {
            .unread, .ready => false,
            .stopped, .unavailable, .incompatible, .unreadable => true,
        };
    }
};

/// How a Host start went.
pub const Launch = union(enum) {
    ready: void,
    failed: Failure,

    pub const Next = enum {
        start,
        retry,

        pub fn label(self: Launch.Next) []const u8 {
            return switch (self) {
                .start => start_label,
                .retry => retry_label,
            };
        }
    };
    pub const Failure = struct {
        kind: Kind,
        err: anyerror,
        /// The Host's own typed refusal, whose message says why it would not start.
        refusal: ?start_report.Failure = null,
        handover_words: ?[]const u8 = null,
        /// Set when the Host's last applied settings document can be put back.
        restorable: bool = false,

        pub const Kind = enum { setup, worker, os_launch, child_refused, child_closed, startup_full, readiness_timeout, incompatible, store_access, store_identity, mysql_unavailable, interrupted, provider_unserved, store_format, restore_failed };

        pub fn words(self: Failure) []const u8 {
            if (self.handover_words) |words_for_handover| return words_for_handover;
            if (self.refusal) |refusal| if (refusal.code == .settings_invalid) return "settings invalid";
            return switch (self.kind) {
                .setup, .worker, .os_launch => "could not start",
                .child_refused => "refused to start",
                .child_closed => "quit on start",
                .startup_full => "start unconfirmed",
                .readiness_timeout => "start timed out",
                .incompatible => "different Rui version",
                .store_access => "can't read Store",
                .store_identity => "not the same Store",
                .mysql_unavailable => "can't start from here",
                .interrupted => "start interrupted",
                .provider_unserved => "does not serve this provider",
                .store_format => "needs a compatible Rui",
                .restore_failed => "restore failed",
            };
        }

        /// Why a started Host refused its settings, in its own words; null for every other failure, a handover's included.
        pub fn reason(self: *const Failure) ?[]const u8 {
            if (self.handover_words != null) return null;
            if (self.refusal) |*refusal| if (refusal.code == .settings_invalid) return refusal.message.slice();
            return null;
        }

        /// Whether Restore can put back the settings that last started the Host: only for a settings refusal with an applied document.
        pub fn restore(self: *const Failure) bool {
            return self.restorable and self.reason() != null;
        }

        pub fn next(self: Failure) ?Launch.Next {
            return switch (self.kind) {
                .incompatible, .store_identity, .mysql_unavailable, .provider_unserved, .store_format => null,
                else => .retry,
            };
        }
    };
    pub fn words(self: Launch) []const u8 {
        return switch (self) {
            .ready => "",
            .failed => |failure| failure.words(),
        };
    }
};

pub const HostFacts = struct {
    observation: Observation = .unread,
    /// The failed start still worth showing; null once the Host is ready or a new start is asked.
    launch: ?Launch = null,

    pub const Event = union(enum) {
        /// A Host read answered.
        read: Observation,
        /// A start finished, after its own read was applied.
        launched: Launch,
        /// The worker could not run a start.
        worker_failed: anyerror,
        /// A new start was asked for.
        start_asked,
        /// The view stopped holding the Host (an upgrade released it): the Host is not known to serve.
        released,
        /// The live line dropped: a Host that looked able to serve is not known to now.
        lost,
    };

    pub fn apply(self: *HostFacts, event: Event) void {
        switch (event) {
            .read => |observation| {
                self.observation = observation;
                if (observation == .ready) self.launch = null;
            },
            .launched => |launch| self.launch = switch (launch) {
                .ready => null,
                .failed => if (self.observation == .ready) null else launch,
            },
            .worker_failed => |err| self.launch = .{ .failed = .{ .kind = .worker, .err = err } },
            .start_asked => self.launch = null,
            .released => self.observation = .unavailable,
            .lost => if (!self.observation.held()) {
                self.observation = .unavailable;
            },
        }
    }

    /// What the overview's Host line says, given whether an upgrade holds the Host and a start runs.
    pub const Shown = enum { ready, stopped, paused, incompatible, unreadable, starting };

    pub fn shown(self: HostFacts, upgrading: bool, starting: bool) Shown {
        if (upgrading) return .paused;
        if (starting) return .starting;
        return switch (self.observation) {
            .unread => .ready,
            .ready => |ready| if (ready.paused) .paused else .ready,
            .unavailable => .paused,
            .incompatible => .incompatible,
            .unreadable => .unreadable,
            .stopped => .stopped,
        };
    }

    /// The Host cannot serve requests now.
    pub fn held(self: HostFacts) bool {
        return self.observation.held();
    }

    /// Whether the failed start shown changed since `before`, which the Host line draws.
    pub fn startChanged(self: HostFacts, before: HostFacts) bool {
        return !std.meta.eql(self.launch, before.launch);
    }

    /// The failed start still worth showing, if any.
    pub fn failedStart(self: *const HostFacts) ?*const Launch {
        return if (self.launch) |*launch| launch else null;
    }

    /// What starting the Host would be offered as now: `start` unless the last start failed, and
    /// nothing after a failure no retry can fix.
    pub fn launchNext(self: HostFacts) ?Launch.Next {
        return if (self.launch) |launch| switch (launch) {
            .failed => |cause| cause.next(),
            .ready => .start,
        } else .start;
    }

    /// The start the person may ask for: only for a stopped Host that nothing else holds or starts.
    pub fn startable(self: HostFacts, holds_host: bool, starting: bool) ?Launch.Next {
        if (holds_host or starting or self.observation != .stopped) return null;
        return self.launchNext();
    }
};

const ready_host: Observation = .{ .ready = .{ .facts = .{ .started_at = 1, .slots = 4, .slots_in_use = 0 } } };
const retryable: Launch = .{ .failed = .{ .kind = .child_refused, .err = error.HostRefused } };
const final: Launch = .{ .failed = .{ .kind = .incompatible, .err = error.IncompatibleHost } };

test "Host facts keep a failed start until the Host is read ready or a new start is asked, over every observation" {
    const observations = [_]Observation{ .unread, ready_host, .{ .stopped = .asked }, .unavailable, .incompatible, .unreadable };
    const launches = [_]?Launch{ null, .ready, retryable, final };
    for (observations) |observation| for (launches) |launch| {
        const before: HostFacts = .{ .observation = observation, .launch = launch };

        var read = before;
        read.apply(.{ .read = observation });
        try std.testing.expectEqual(if (observation == .ready) null else launch, read.launch);

        var launched = before;
        launched.apply(.{ .launched = retryable });
        try std.testing.expectEqual(if (observation == .ready) null else retryable, launched.launch);
        launched.apply(.{ .launched = .ready });
        try std.testing.expectEqual(@as(?Launch, null), launched.launch);

        var asked = before;
        asked.apply(.{ .worker_failed = error.SystemResources });
        try std.testing.expectEqual(Launch.Failure.Kind.worker, asked.launch.?.failed.kind);
        try std.testing.expectEqual(Launch.Next.retry, asked.launchNext().?);
        asked.apply(.start_asked);
        try std.testing.expectEqual(@as(?Launch, null), asked.launch);
        try std.testing.expectEqual(Launch.Next.start, asked.launchNext().?);

        var released = before;
        released.apply(.released);
        try std.testing.expect(released.observation == .unavailable);

        var lost = before;
        lost.apply(.lost);
        try std.testing.expectEqual(std.meta.activeTag(if (observation.held()) observation else .unavailable), std.meta.activeTag(lost.observation));
        try std.testing.expectEqual(launch, lost.launch);

        for ([_]bool{ false, true }) |holds| for ([_]bool{ false, true }) |starting| {
            const offered = before.startable(holds, starting);
            if (holds or starting or observation != .stopped) {
                try std.testing.expect(offered == null);
            } else {
                try std.testing.expectEqual(before.launchNext(), offered);
            }
        };
    };
}

test "the start and retry labels both lead with the letter the Host start key reads" {
    for (std.enums.values(Launch.Next)) |next| try std.testing.expect(std.mem.startsWith(u8, next.label(), start_key));
}

test "a start that failed for good offers no retry" {
    const facts: HostFacts = .{ .observation = .{ .stopped = .unasked }, .launch = final };
    try std.testing.expect(facts.startable(false, false) == null);
    const retry: HostFacts = .{ .observation = .{ .stopped = .unasked }, .launch = retryable };
    try std.testing.expectEqual(Launch.Next.retry, retry.startable(false, false).?);
}

test "Host facts offer Restore only for a settings refusal with an applied document" {
    const refused: start_report.Failure = .init(.settings_invalid, "settings: bad");
    const restorable: Launch.Failure = .{ .kind = .child_refused, .err = error.HostStartupFailed, .refusal = refused, .restorable = true };
    try std.testing.expect(restorable.restore());
    var without_document = restorable;
    without_document.restorable = false;
    try std.testing.expect(!without_document.restore());
    var other_refusal = restorable;
    other_refusal.refusal = .init(.store_fenced, "store: fenced");
    try std.testing.expect(!other_refusal.restore());
    var handover = restorable;
    handover.handover_words = "failed at observation";
    try std.testing.expect(!handover.restore());
}

test "the Host line shows paused through an upgrade, then starting, then what the last read saw" {
    // `held`: whether the Host cannot serve requests. A Host that paused admission still serves.
    const Case = struct { observation: Observation, shown: HostFacts.Shown, held: bool };
    const cases = [_]Case{
        .{ .observation = .unread, .shown = .ready, .held = false },
        .{ .observation = ready_host, .shown = .ready, .held = false },
        .{ .observation = .{ .ready = .{ .facts = ready_host.ready.facts, .paused = true } }, .shown = .paused, .held = false },
        .{ .observation = .{ .stopped = .asked }, .shown = .stopped, .held = true },
        .{ .observation = .unavailable, .shown = .paused, .held = true },
        .{ .observation = .incompatible, .shown = .incompatible, .held = true },
        .{ .observation = .unreadable, .shown = .unreadable, .held = true },
    };
    for (cases) |case| {
        const facts: HostFacts = .{ .observation = case.observation };
        try std.testing.expectEqual(case.shown, facts.shown(false, false));
        try std.testing.expectEqual(HostFacts.Shown.starting, facts.shown(false, true));
        try std.testing.expectEqual(HostFacts.Shown.paused, facts.shown(true, true));
        try std.testing.expectEqual(case.held, facts.held());
        var read = facts;
        read.apply(.{ .read = case.observation });
        try std.testing.expect(!read.startChanged(facts));
        read.apply(.{ .worker_failed = error.SystemResources });
        try std.testing.expect(read.startChanged(facts) and read.failedStart() != null);
        try std.testing.expectEqual(if (case.observation == .ready) case.observation.ready.facts.instance else null, case.observation.instance());
    }
}
