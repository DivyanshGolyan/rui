const std = @import("std");

const start_report = @import("start_report.zig");

pub const Launch = union(enum) {
    ready: void,
    failed: Failure,

    pub const Next = enum { start, retry };
    pub const Failure = struct {
        kind: Kind,
        err: anyerror,
        refusal: ?start_report.Failure = null,
        handover_words: ?[]const u8 = null,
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

        pub fn reason(self: *const Failure) ?[]const u8 {
            if (self.handover_words != null) return null;
            if (self.refusal) |*refusal| if (refusal.code == .settings_invalid) return refusal.message.slice();
            return null;
        }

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

const ns_per_ms = 1_000_000;

pub const identity_mismatch_tag = "[store_identity_mismatch]\n";
pub const format_unsupported_tag = "[store_format_unsupported]\n";

pub const Observed = enum { ready, incompatible, access_failure, unavailable };

pub const Refusal = enum { none, store_locked, other };

pub const Facts = struct {
    refusal: Refusal,
    startup_closed: bool,
    full: bool,
    observed: Observed,
    startup: []const u8,
};

pub const Step = union(enum) {
    ready,
    refused,
    failed: struct { kind: Launch.Failure.Kind, err: anyerror },
    wait: struct { lock_gate: bool },
};

pub fn step(facts: Facts) Step {
    const contended = facts.refusal == .store_locked;
    const settled = (!contended and (facts.refusal != .none or facts.startup_closed)) or facts.full;
    if (settled and facts.observed != .ready) return ended(facts);
    return switch (facts.observed) {
        .ready => .ready,
        .incompatible => failed(.incompatible, error.IncompatibleHost),
        .access_failure => failed(.store_access, error.StoreAccessFailed),
        .unavailable => .{ .wait = .{ .lock_gate = contended and facts.startup_closed } },
    };
}

fn ended(facts: Facts) Step {
    if (facts.refusal != .none) return .refused;
    if (facts.full) return failed(.startup_full, error.HostReadinessUnconfirmed);
    if (std.mem.endsWith(u8, facts.startup, identity_mismatch_tag)) return failed(.store_identity, error.StoreIdentityMismatch);
    if (std.mem.endsWith(u8, facts.startup, format_unsupported_tag)) return failed(.store_format, error.HostStartupFailed);
    return failed(if (facts.startup.len == 0) .child_closed else .child_refused, error.HostStartupFailed);
}

fn failed(kind: Launch.Failure.Kind, err: anyerror) Step {
    return .{ .failed = .{ .kind = kind, .err = err } };
}

pub fn pauseNs(delivering: bool, progressed: bool, remaining_ns: i128) ?u64 {
    if (delivering and progressed) return null;
    if (remaining_ns <= 0) return null;
    const step_ms: i128 = if (delivering) 1 else 100;
    return @intCast(@min(remaining_ns, step_ms * ns_per_ms));
}

test "each read's step over the whole domain of what the launcher has seen" {
    const Case = struct { facts: Facts, want: Step };
    const base: Facts = .{ .refusal = .none, .startup_closed = false, .full = false, .observed = .unavailable, .startup = "" };
    const with = struct {
        fn f(refusal: Refusal, closed: bool, full: bool, observed: Observed, startup: []const u8) Facts {
            return .{ .refusal = refusal, .startup_closed = closed, .full = full, .observed = observed, .startup = startup };
        }
    }.f;
    const cases = [_]Case{
        .{ .facts = base, .want = .{ .wait = .{ .lock_gate = false } } },
        .{ .facts = with(.store_locked, false, false, .unavailable, ""), .want = .{ .wait = .{ .lock_gate = false } } },
        .{ .facts = with(.store_locked, true, false, .unavailable, ""), .want = .{ .wait = .{ .lock_gate = true } } },
        .{ .facts = with(.none, false, false, .ready, ""), .want = .ready },
        .{ .facts = with(.other, true, true, .ready, "x"), .want = .ready },
        .{ .facts = with(.none, false, false, .incompatible, ""), .want = failed(.incompatible, error.IncompatibleHost) },
        .{ .facts = with(.none, false, false, .access_failure, ""), .want = failed(.store_access, error.StoreAccessFailed) },
        .{ .facts = with(.other, false, false, .unavailable, ""), .want = .refused },
        .{ .facts = with(.other, true, true, .incompatible, ""), .want = .refused },
        .{ .facts = with(.store_locked, false, true, .unavailable, ""), .want = .refused },
        .{ .facts = with(.none, false, true, .unavailable, identity_mismatch_tag), .want = failed(.startup_full, error.HostReadinessUnconfirmed) },
        .{ .facts = with(.none, true, false, .unavailable, "x" ++ identity_mismatch_tag), .want = failed(.store_identity, error.StoreIdentityMismatch) },
        .{ .facts = with(.none, true, false, .unavailable, format_unsupported_tag), .want = failed(.store_format, error.HostStartupFailed) },
        .{ .facts = with(.none, true, false, .unavailable, ""), .want = failed(.child_closed, error.HostStartupFailed) },
        .{ .facts = with(.none, true, false, .access_failure, "bye\n"), .want = failed(.child_refused, error.HostStartupFailed) },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case.want, step(case.facts));
}

test "the launcher reads again at once while the frame moves, else sleeps within what is left" {
    try std.testing.expectEqual(@as(?u64, null), pauseNs(true, true, 50 * ns_per_ms));
    try std.testing.expectEqual(@as(?u64, ns_per_ms), pauseNs(true, false, 50 * ns_per_ms));
    try std.testing.expectEqual(@as(?u64, 100 * ns_per_ms), pauseNs(false, false, 500 * ns_per_ms));
    try std.testing.expectEqual(@as(?u64, 100 * ns_per_ms), pauseNs(false, true, 500 * ns_per_ms));
    try std.testing.expectEqual(@as(?u64, 7), pauseNs(false, false, 7));
    try std.testing.expectEqual(@as(?u64, null), pauseNs(false, false, 0));
    try std.testing.expectEqual(@as(?u64, null), pauseNs(true, false, -3));
}
