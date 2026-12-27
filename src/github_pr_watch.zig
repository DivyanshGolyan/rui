const std = @import("std");
const workflow_attempt = @import("github_workflow_attempt.zig");
const workflow_baseline = @import("github_workflow_attempt_baseline.zig");

pub const PrKey = struct {
    owner: []const u8,
    repo: []const u8,
    number: u64,
};

pub fn parseUrl(url: []const u8) error{InvalidUrl}!PrKey {
    const target = @import("github_target.zig").parse(url) catch return error.InvalidUrl;
    if (target.subject != .pull_request) return error.InvalidUrl;
    return .{ .owner = target.owner, .repo = target.repo, .number = target.subject.pull_request };
}

pub const Digest = workflow_attempt.Digest;
pub const Identity = [32]u8;
pub const Lifecycle = enum { open, draft, closed, merged };
pub const Coverage = workflow_attempt.Coverage;
pub const observation_page_size = @import("github_rest_link.zig").page_size;
pub const observation_page_limit = 10;

pub fn validatePage(page: u8) !void {
    if (page == 0 or page > observation_page_limit) return error.InvalidPage;
}

pub const Metadata = struct {
    title: ?Identity = null,
    body: ?Identity = null,
    labels: ?[]const u64 = null,
    assignees: ?[]const u64 = null,
    milestone: ?Milestone = null,
    locked: ?bool = null,
    base: ?Base = null,
    mergeable: ?bool = null,
    merge_state: ?MergeState = null,
    auto_merge: ?AutoMerge = null,
};

pub const MetadataSets = struct {
    labels: [observation_page_size]u64 = undefined,
    assignees: [observation_page_size]u64 = undefined,
};

pub const Milestone = union(enum) { none, id: u64 };
pub const MergeState = enum { behind, blocked, clean, dirty, draft, has_hooks, unstable };
pub const AutoMerge = enum { disabled, merge, squash, rebase };

pub const QueueState = enum { awaiting_checks, locked, mergeable, queued, unmergeable };
pub const QueueEntry = struct { id: Identity, state: QueueState };
pub const QueueMembership = union(enum) { absent, entry: QueueEntry };

pub const Base = struct {
    repository_id: u64,
    ref: Identity,
    sha: Digest,
};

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

test "PRW-1 URL accepts only bounded unambiguous GitHub pull requests" {
    _ = try parseUrl("https://github.com/alice_acme/repo/pull/1");
    try std.testing.expectError(error.InvalidUrl, parseUrl("https://github.com/_alice/repo/pull/1"));
    const key = try parseUrl("https://github.com/Octocat/a-repo_1.git/pull/42");
    try std.testing.expectEqualStrings("Octocat", key.owner);
    try std.testing.expectEqualStrings("a-repo_1.git", key.repo);
    try std.testing.expectEqual(@as(u64, 42), key.number);
    const bad = [_][]const u8{
        "http://github.com/a/b/pull/1",                     "https://GITHUB.com/a/b/pull/1",
        "https://github.com.evil/a/b/pull/1",               "https://x@github.com/a/b/pull/1",
        "https://github.com:443/a/b/pull/1",                "https://github.com/a/b/pull/0",
        "https://github.com/a/b/pull/01",                   "https://github.com/a/b/pull/1/",
        "https://github.com/a/b/pull/1?q=x",                "https://github.com/a/b/pull/1#x",
        "https://github.com/a/%62/pull/1",                  "https://github.com/a/../pull/1",
        "https://github.com/a/b/pull/18446744073709551616", "https://github.com/a--b/b/pull/1",
        "https://github.com/a/b/issues/1",                  "https://github.com/a/b/pull/+1",
        "https://github.com/a/b/pull/1#issuecomment-2",     "https://github.com/a/b/pull/1#discussion_r2",
        "https://github.com/a/b/pull/1/files#r2",           "https://github.com/a/b/pull/1/checks?check_run_id=2",
    };
    for (bad) |url| try std.testing.expectError(error.InvalidUrl, parseUrl(url));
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
