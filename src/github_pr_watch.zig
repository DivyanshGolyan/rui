const std = @import("std");
const workflow_attempt = @import("github_workflow_attempt.zig");
const workflow_baseline = @import("github_workflow_attempt_baseline.zig");

pub const PrKey = struct {
    owner: []const u8,
    repo: []const u8,
    number: u64,
};

pub const Digest = workflow_attempt.Digest;
pub const Identity = [32]u8;
pub const Lifecycle = enum { open, draft, closed, merged };
pub const Coverage = workflow_attempt.Coverage;
pub const observation_page_size = @import("github_rest_link.zig").page_size;
pub const observation_page_limit = 10;

pub fn validatePage(page: u8) !void {
    if (page == 0 or page > observation_page_limit) return error.InvalidPage;
}

pub const QueueState = enum { awaiting_checks, locked, mergeable, queued, unmergeable };
pub const QueueEntry = struct { id: Identity, state: QueueState };
pub const QueueMembership = union(enum) { absent, entry: QueueEntry };

pub const AttemptSample = struct {
    coverage: Coverage = .partial,
    attribution_incomplete: bool = false,
    current: []const workflow_attempt.Attempt = &.{},
    exact: []const workflow_attempt.Attempt = &.{},
    outstanding: []const workflow_attempt.Attempt.Key = &.{},
    retained: []const workflow_attempt.Attempt.Key = &.{},
};

pub const AttemptTracker = workflow_baseline.Baseline(observation_page_size * observation_page_limit);

pub const Failure = enum {
    resource_exhausted,
    account_unavailable,
    gh_unavailable,
    account_discovery_failed,
};

pub const Credential = enum { discovery, token };

pub fn credentialFailure(credential: Credential, err: anyerror) error{Cancelled}!Failure {
    if (err == error.Cancelled) return error.Cancelled;
    if (err == error.GhUnavailable) return .gh_unavailable;
    return switch (credential) {
        .discovery => .account_discovery_failed,
        .token => .account_unavailable,
    };
}

pub const max_retry_seconds: i64 = 3600;
pub const max_resolution_bytes = 8192;

pub fn encodeFailure(buffer: []u8, failure: Failure) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buffer, "{{\"outcome\":\"{s}\"}}", .{@tagName(failure)});
}

pub fn encodeAccountChoice(buffer: []u8, names: []const []const u8) error{NoSpaceLeft}![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    if (names.len == 0) {
        out.writeAll("{\"outcome\":\"auth_required\",\"host\":\"github.com\"}") catch return error.NoSpaceLeft;
        return out.buffered();
    }
    out.writeAll("{\"outcome\":\"account_required\",\"host\":\"github.com\",\"usernames\":[") catch return error.NoSpaceLeft;
    for (names, 0..) |name, i| out.print("{s}\"{s}\"", .{ if (i == 0) "" else ",", name }) catch return error.NoSpaceLeft;
    out.writeAll("]}") catch return error.NoSpaceLeft;
    return out.buffered();
}

test "PRW-63 an account choice lists the sorted logins or asks for authentication" {
    var buffer: [max_resolution_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"outcome\":\"auth_required\",\"host\":\"github.com\"}", try encodeAccountChoice(&buffer, &.{}));
    try std.testing.expectEqualStrings("{\"outcome\":\"account_required\",\"host\":\"github.com\",\"usernames\":[\"alice\",\"bob_2\"]}", try encodeAccountChoice(&buffer, &.{ "alice", "bob_2" }));
}

test "a gh that cannot run ends either credential step as gh_unavailable, a cancel passes on, and any other failure names the step" {
    const Row = struct { credential: Credential, err: anyerror, outcome: error{Cancelled}!Failure };
    const rows = [_]Row{
        .{ .credential = .discovery, .err = error.GhUnavailable, .outcome = .gh_unavailable },
        .{ .credential = .token, .err = error.GhUnavailable, .outcome = .gh_unavailable },
        .{ .credential = .discovery, .err = error.Cancelled, .outcome = error.Cancelled },
        .{ .credential = .token, .err = error.Cancelled, .outcome = error.Cancelled },
        .{ .credential = .discovery, .err = error.AccountDiscoveryFailed, .outcome = .account_discovery_failed },
        .{ .credential = .discovery, .err = error.GhFailed, .outcome = .account_discovery_failed },
        .{ .credential = .discovery, .err = error.Timeout, .outcome = .account_discovery_failed },
        .{ .credential = .token, .err = error.InvalidToken, .outcome = .account_unavailable },
        .{ .credential = .token, .err = error.GhFailed, .outcome = .account_unavailable },
        .{ .credential = .token, .err = error.Timeout, .outcome = .account_unavailable },
    };
    for (rows) |row| try std.testing.expectEqual(row.outcome, credentialFailure(row.credential, row.err));
}
