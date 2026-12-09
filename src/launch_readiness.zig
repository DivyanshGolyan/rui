//! What a starting Host's launcher does after each read of the child's output: every choice the
//! launcher can make from what it has read and what the Host's status says, before any effect.

const std = @import("std");
const host_facts = @import("host_facts.zig");

const Kind = host_facts.Launch.Failure.Kind;
const ns_per_ms = 1_000_000;

pub const identity_mismatch_tag = "[store_identity_mismatch]\n";
pub const format_unsupported_tag = "[store_format_unsupported]\n";

/// What the Host's status reply says about the Store.
pub const Observed = enum { ready, incompatible, access_failure, unavailable };

/// What the child's typed start report said, if anything yet.
pub const Refusal = enum { none, store_locked, other };

pub const Facts = struct {
    refusal: Refusal,
    /// The child closed its startup output.
    startup_closed: bool,
    /// The startup output or the start report filled its buffer.
    full: bool,
    observed: Observed,
    /// What the child wrote to its startup output so far.
    startup: []const u8,
};

pub const Step = union(enum) {
    /// The Host answers: confirm it is the launched child and adopt it.
    ready,
    /// The child refused with a typed report.
    refused,
    failed: struct { kind: Kind, err: anyerror },
    /// Keep reading. `lock_gate` holds a test gate while another Host owns the Store and this
    /// child has closed its output.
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

/// The child has said all it will and the Host does not answer: why the start failed.
fn ended(facts: Facts) Step {
    if (facts.refusal != .none) return .refused;
    if (facts.full) return failed(.startup_full, error.HostReadinessUnconfirmed);
    if (std.mem.endsWith(u8, facts.startup, identity_mismatch_tag)) return failed(.store_identity, error.StoreIdentityMismatch);
    if (std.mem.endsWith(u8, facts.startup, format_unsupported_tag)) return failed(.store_format, error.HostStartupFailed);
    return failed(if (facts.startup.len == 0) .child_closed else .child_refused, error.HostStartupFailed);
}

fn failed(kind: Kind, err: anyerror) Step {
    return .{ .failed = .{ .kind = kind, .err = err } };
}

/// How long to sleep before the next read, or null to read again at once: while the settings
/// frame is still being written and moving, no sleep; while it is being written, 1 ms; after, 100 ms.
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
        // Still starting: keep reading; a contended Store holds the gate only once output closed.
        .{ .facts = base, .want = .{ .wait = .{ .lock_gate = false } } },
        .{ .facts = with(.store_locked, false, false, .unavailable, ""), .want = .{ .wait = .{ .lock_gate = false } } },
        .{ .facts = with(.store_locked, true, false, .unavailable, ""), .want = .{ .wait = .{ .lock_gate = true } } },
        // The Host answers, even after a refusal or a full buffer.
        .{ .facts = with(.none, false, false, .ready, ""), .want = .ready },
        .{ .facts = with(.other, true, true, .ready, "x"), .want = .ready },
        // The Host's status alone ends the start.
        .{ .facts = with(.none, false, false, .incompatible, ""), .want = failed(.incompatible, error.IncompatibleHost) },
        .{ .facts = with(.none, false, false, .access_failure, ""), .want = failed(.store_access, error.StoreAccessFailed) },
        // The child has said all it will: a refusal wins, then a full buffer, then the startup tags.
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
