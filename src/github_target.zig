const std = @import("std");

pub const Subject = union(enum) {
    repository,
    pull_request: u64,
    issue: u64,
    discussion: u31,
    comment: struct { number: u64, id: u64, is_pr: bool },
    review_comment: struct { number: u64, id: u64 },
    workflow: []const u8,
    workflow_run: u64,
    check_run: u64,
    job: struct { run_id: u64, id: u64 },
    commit: []const u8,
    branch: []const u8,
};

pub const Kind = std.meta.Tag(Subject);

pub const Target = struct {
    owner: []const u8,
    repo: []const u8,
    subject: Subject,

    pub fn kind(self: Target) Kind {
        return self.subject;
    }
};

const Invalid = error{UnsupportedTarget};
const Parts = std.mem.SplitIterator(u8, .scalar);
const invalid = error.UnsupportedTarget;

pub fn parse(url: []const u8) Invalid!Target {
    const prefix = "https://github.com/";
    if (!std.mem.startsWith(u8, url, prefix)) return invalid;
    var parts = std.mem.splitScalar(u8, url[prefix.len..], '/');
    const owner = parts.next() orelse return invalid;
    const repo = parts.next() orelse return invalid;
    if (!validRepository(owner, repo)) return invalid;
    const subject = try parseSubject(&parts);
    if (parts.next() != null) return invalid;
    return .{ .owner = owner, .repo = repo, .subject = subject };
}

fn parseSubject(parts: *Parts) Invalid!Subject {
    const route = parts.next() orelse return .repository;
    if (route.len == 0) return .repository;
    if (std.mem.eql(u8, route, "tree")) {
        const branch = parts.rest();
        if (branch.len == 0 or branch[0] == '-' or branch[branch.len - 1] == '.' or std.mem.indexOf(u8, branch, "..") != null) return invalid;
        while (parts.next()) |segment| {
            if (!validSegment(segment) or segment[0] == '.' or std.mem.endsWith(u8, segment, ".lock")) return invalid;
        }
        return .{ .branch = branch };
    }
    const value = parts.next() orelse return invalid;
    if (std.mem.eql(u8, route, "pull")) return discussion(parts, value, true);
    if (std.mem.eql(u8, route, "issues")) return discussion(parts, value, false);
    if (std.mem.eql(u8, route, "discussions")) return .{ .discussion = std.math.cast(u31, try positiveId(value)) orelse return invalid };
    if (std.mem.eql(u8, route, "actions")) {
        const item = parts.next() orelse return invalid;
        if (std.mem.eql(u8, value, "workflows")) {
            if (!validSegment(item) or (!std.mem.endsWith(u8, item, ".yml") and !std.mem.endsWith(u8, item, ".yaml"))) return invalid;
            return .{ .workflow = item };
        }
        if (!std.mem.eql(u8, value, "runs")) return invalid;
        const run_id = try positiveId(item);
        const child = parts.next() orelse return .{ .workflow_run = run_id };
        if (!std.mem.eql(u8, child, "job")) return invalid;
        return .{ .job = .{ .run_id = run_id, .id = try positiveId(parts.next() orelse return invalid) } };
    }
    if (std.mem.eql(u8, route, "runs")) {
        const focus = "?check_suite_focus=true";
        const id = if (std.mem.endsWith(u8, value, focus)) value[0 .. value.len - focus.len] else value;
        return .{ .check_run = try positiveId(id) };
    }
    if (std.mem.eql(u8, route, "commit")) {
        if (value.len != 40) return invalid;
        for (value) |c| if (!std.ascii.isHex(c)) return invalid;
        return .{ .commit = value };
    }
    return invalid;
}

fn discussion(parts: *Parts, value: []const u8, is_pr: bool) Invalid!Subject {
    var split = std.mem.splitScalar(u8, value, '#');
    const number = try positiveId(split.next() orelse return invalid);
    if (split.next()) |anchor| {
        if (split.next() != null) return invalid;
        const comment = "issuecomment-";
        if (std.mem.startsWith(u8, anchor, comment)) {
            return .{ .comment = .{ .number = number, .id = try positiveId(anchor[comment.len..]), .is_pr = is_pr } };
        }
        const review = "discussion_r";
        if (!is_pr or !std.mem.startsWith(u8, anchor, review)) return invalid;
        return .{ .review_comment = .{ .number = number, .id = try positiveId(anchor[review.len..]) } };
    }
    if (!is_pr) return .{ .issue = number };
    const tab = parts.next() orelse return .{ .pull_request = number };
    const files = "files#r";
    if (std.mem.startsWith(u8, tab, files)) return .{ .review_comment = .{ .number = number, .id = try positiveId(tab[files.len..]) } };
    const checks = "checks?check_run_id=";
    if (std.mem.startsWith(u8, tab, checks)) return .{ .check_run = try positiveId(tab[checks.len..]) };
    return invalid;
}

pub fn positiveId(text: []const u8) Invalid!u64 {
    if (text.len == 0 or text.len > 20 or text[0] == '0') return invalid;
    for (text) |c| if (!std.ascii.isDigit(c)) return invalid;
    return std.fmt.parseInt(u64, text, 10) catch invalid;
}

pub fn validRepository(owner: []const u8, repo: []const u8) bool {
    return validOwner(owner) and repo.len <= 100 and validSegment(repo);
}

fn validOwner(s: []const u8) bool {
    if (s.len == 0 or s.len > 39 or !std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    for (s, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        if (c == '-' and i > 0 and s[i - 1] == '-') return false;
    }
    return true;
}

fn validSegment(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

test "GitHub target preserves repository and subject identity" {
    const base = "https://github.com/Octo_acme/a.repo-1";
    const sha = "0123456789abcdef0123456789abcdef01234567";
    const cases = [_]struct { []const u8, Subject }{
        .{ base, .repository },
        .{ base ++ "/", .repository },
        .{ base ++ "/pull/42", .{ .pull_request = 42 } },
        .{ base ++ "/discussions/434", .{ .discussion = 434 } },
        .{ base ++ "/issues/18446744073709551615", .{ .issue = std.math.maxInt(u64) } },
        .{ base ++ "/pull/42#issuecomment-55", .{ .comment = .{ .number = 42, .id = 55, .is_pr = true } } },
        .{ base ++ "/issues/12#issuecomment-56", .{ .comment = .{ .number = 12, .id = 56, .is_pr = false } } },
        .{ base ++ "/pull/42#discussion_r98", .{ .review_comment = .{ .number = 42, .id = 98 } } },
        .{ base ++ "/pull/42/files#r98", .{ .review_comment = .{ .number = 42, .id = 98 } } },
        .{ base ++ "/actions/workflows/ci.yml", .{ .workflow = "ci.yml" } },
        .{ base ++ "/actions/workflows/test-build.yaml", .{ .workflow = "test-build.yaml" } },
        .{ base ++ "/actions/runs/8", .{ .workflow_run = 8 } },
        .{ base ++ "/actions/runs/8/job/9", .{ .job = .{ .run_id = 8, .id = 9 } } },
        .{ base ++ "/pull/42/checks?check_run_id=99", .{ .check_run = 99 } },
        .{ base ++ "/runs/99?check_suite_focus=true", .{ .check_run = 99 } },
        .{ base ++ "/runs/99", .{ .check_run = 99 } },
        .{ base ++ "/commit/" ++ sha, .{ .commit = sha } },
        .{ base ++ "/tree/feature/ci-2.0", .{ .branch = "feature/ci-2.0" } },
    };
    for (cases) |case| {
        const target = try parse(case[0]);
        try std.testing.expectEqualStrings("Octo_acme", target.owner);
        try std.testing.expectEqualStrings("a.repo-1", target.repo);
        try std.testing.expectEqual(std.meta.activeTag(case[1]), target.kind());
        try std.testing.expectEqualDeep(case[1], target.subject);
    }
}

test "GitHub target rejects noncanonical origins and invalid repository coordinates" {
    for ([_][]const u8{
        "http://github.com/a/b",
        "https://github.com.evil/a/b",
        "https://x@github.com/a/b",
        "https://github.com:443/a/b",
        "https://github.com/a",
        "https://github.com/a/",
        "https://github.com/a--b/c",
        "https://github.com/_a/b",
        "https://github.com/a/%62",
        "https://github.com/a/..",
        "https://github.com/a/b//pull/1",
        "https://github.com/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/b",
        "https://github.com/a/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    }) |url| try std.testing.expectError(error.UnsupportedTarget, parse(url));
}

test "GitHub target never falls back to a parent for unsupported children or ambiguous anchors" {
    const base = "https://github.com/a/b/";
    inline for (.{
        "pull/0",
        "pull/01",
        "pull/+2",
        "pull/1_2",
        "discussions/0",
        "discussions/01",
        "discussions/2147483648",
        "discussions/434#discussioncomment-17",
        "discussions/434/replies",
        "issues/18446744073709551616",
        "pull/1/",
        "pull/1?q=x",
        "pull/1#pullrequestreview-3",
        "pull/1#issuecomment-",
        "issues/1#discussion_r5",
        "issues/1#issuecomment-2#x",
        "issues/1/files#r7",
        "pull/1/files#r0",
        "pull/1/checks?check_run_id=2&check_run_id=3",
        "runs/2#x",
        "actions/workflows/ci",
        "actions/workflows/../ci.yml",
        "actions/runs/2/attempts/3",
        "actions/runs/2/job",
        "actions/runs/2/job/0",
        "actions/runs/2/job/3/logs",
        "commit/abc1234",
        "commit/0123456789abcdef0123456789abcdef0123456z",
        "tree",
        "tree/",
        "tree/feature/",
        "tree/a//b",
        "tree/a/../b",
        "tree/foo.lock",
        "tree/main#x",
        "tree/main%2Fdir",
        "tree/.hidden",
        "tree/a..b",
        "tree/main?x",
        "releases",
    }) |suffix| try std.testing.expectError(error.UnsupportedTarget, parse(base ++ suffix));
}
