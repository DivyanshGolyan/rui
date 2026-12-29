const std = @import("std");
const watch = @import("github_pr_watch.zig");

const Value = std.json.Value;
const Invalid = error{InvalidResponse};

fn field(v: Value, name: []const u8) Invalid!Value {
    if (v != .object) return error.InvalidResponse;
    return v.object.get(name) orelse error.InvalidResponse;
}
fn string(v: Value) Invalid![]const u8 {
    if (v != .string or v.string.len == 0 or v.string.len > 1024) return error.InvalidResponse;
    return v.string;
}
fn number(v: Value) Invalid!u64 {
    if (v != .integer or v.integer <= 0) return error.InvalidResponse;
    return @intCast(v.integer);
}
fn boolean(v: Value) Invalid!bool {
    if (v != .bool) return error.InvalidResponse;
    return v.bool;
}
fn array(v: Value) Invalid![]const Value {
    if (v != .array or v.array.items.len > watch.observation_page_size) return error.InvalidResponse;
    return v.array.items;
}
fn digest(v: Value) Invalid!watch.Digest {
    const s = try string(v);
    if (s.len != 40) return error.InvalidResponse;
    var out: watch.Digest = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch return error.InvalidResponse;
    return out;
}
fn identity(a: []const u8, b: []const u8) watch.Identity {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(a);
    hash.update(&.{0});
    hash.update(b);
    var result: watch.Identity = undefined;
    hash.final(&result);
    return result;
}

pub const Pull = struct { head: watch.Digest, lifecycle: watch.Lifecycle, review_requested: bool };
pub fn pull(root: Value) Invalid!Pull {
    const head = try digest(try field(try field(root, "head"), "sha"));
    const state = try string(try field(root, "state"));
    const merged = try field(root, "merged_at");
    if (merged != .null and merged != .string) return error.InvalidResponse;
    const lifecycle: watch.Lifecycle = if (std.mem.eql(u8, state, "closed")) (if (merged == .string) .merged else .closed) else if (std.mem.eql(u8, state, "open") and merged == .null) (if (try boolean(try field(root, "draft"))) .draft else .open) else return error.InvalidResponse;
    const users = try array(try field(root, "requested_reviewers"));
    const teams = try array(try field(root, "requested_teams"));
    return .{ .head = head, .lifecycle = lifecycle, .review_requested = users.len + teams.len > 0 };
}

pub fn mergeQueue(root: Value, head: watch.Digest, base: Base) Invalid!watch.QueueMembership {
    if (root != .object or root.object.contains("errors")) return error.InvalidResponse;
    const pr = try field(try field(try field(root, "data"), "repository"), "pullRequest");
    const queue_head = try digest(try field(pr, "headRefOid"));
    const queue_base = try digest(try field(pr, "baseRefOid"));
    const queue_ref = identity("base-ref", try string(try field(pr, "baseRefName")));
    if (!std.mem.eql(u8, &head, &queue_head) or !std.mem.eql(u8, &base.sha, &queue_base) or
        !std.mem.eql(u8, &base.ref, &queue_ref)) return error.InvalidResponse;
    const entry = try field(pr, "mergeQueueEntry");
    if (entry == .null) return .absent;
    const id = try string(try field(entry, "id"));
    const GraphqlState = enum { AWAITING_CHECKS, LOCKED, MERGEABLE, QUEUED, UNMERGEABLE };
    const state = std.meta.stringToEnum(GraphqlState, try string(try field(entry, "state"))) orelse return error.InvalidResponse;
    return .{ .entry = .{ .id = identity("merge-queue-entry", id), .state = switch (state) {
        .AWAITING_CHECKS => .awaiting_checks,
        .LOCKED => .locked,
        .MERGEABLE => .mergeable,
        .QUEUED => .queued,
        .UNMERGEABLE => .unmergeable,
    } } };
}

pub fn graphqlRateLimited(root: Value) bool {
    const errors = array(field(root, "errors") catch return false) catch return false;
    for (errors) |item| {
        const kind = string(field(item, "type") catch continue) catch continue;
        if (std.mem.eql(u8, kind, "RATE_LIMITED")) return true;
    }
    return false;
}

const Base = struct { ref: watch.Identity, sha: watch.Digest };

pub fn pullBase(root: Value) Invalid!Base {
    const base = try field(root, "base");
    _ = try number(try field(try field(base, "repo"), "id"));
    return .{
        .ref = identity("base-ref", try string(try field(base, "ref"))),
        .sha = try digest(try field(base, "sha")),
    };
}

test "pullBase requires a positive base repository ID" {
    const prefix =
        \\{"base":{"ref":"main","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","repo":
    ;
    const valid = try std.json.parseFromSlice(Value, std.testing.allocator, prefix ++ "{\"id\":1}}}", .{});
    defer valid.deinit();
    _ = try pullBase(valid.value);

    inline for (.{ "{}", "{\"id\":null}", "{\"id\":0}", "{\"id\":-1}" }) |repo| {
        const doc = try std.json.parseFromSlice(Value, std.testing.allocator, prefix ++ repo ++ "}}", .{});
        defer doc.deinit();
        try std.testing.expectError(error.InvalidResponse, pullBase(doc.value));
    }
}

test "PRW-206 GraphQL queue membership requires a matching complete observation" {
    const base: Base = .{ .ref = identity("base-ref", "main"), .sha = @splat(0xbb) };
    const prefix = "{\"data\":{\"repository\":{\"pullRequest\":{\"headRefOid\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"baseRefOid\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"baseRefName\":\"main\"";
    const suffix = "}}}}";
    const Case = struct { json: []const u8, state: ?watch.QueueState = null, absent: bool = false };
    for ([_]Case{
        .{ .json = prefix ++ ",\"mergeQueueEntry\":null" ++ suffix, .absent = true },
        .{ .json = prefix ++ ",\"mergeQueueEntry\":{\"id\":\"private-id\",\"state\":\"QUEUED\"}}}}}", .state = .queued },
        .{ .json = prefix ++ ",\"mergeQueueEntry\":{\"id\":\"private-id\",\"state\":\"NEW_STATE\"}}}}}" },
        .{ .json = prefix ++ ",\"mergeQueueEntry\":{\"state\":\"QUEUED\"}}}}}" },
        .{ .json = prefix ++ suffix },
        .{ .json = prefix ++ ",\"mergeQueueEntry\":null}}},\"errors\":[{\"type\":\"FORBIDDEN\"}]}" },
        .{ .json = "{\"data\":{\"repository\":{\"pullRequest\":null}}}" },
    }) |case| {
        const doc = try std.json.parseFromSlice(Value, std.testing.allocator, case.json, .{});
        defer doc.deinit();
        const membership = mergeQueue(doc.value, @splat(0xaa), base);
        if (case.state) |state| {
            try std.testing.expectEqualDeep(watch.QueueMembership{ .entry = .{ .id = identity("merge-queue-entry", "private-id"), .state = state } }, try membership);
        } else if (case.absent) {
            try std.testing.expectEqual(watch.QueueMembership.absent, try membership);
        } else {
            try std.testing.expectError(error.InvalidResponse, membership);
        }
        try std.testing.expectError(error.InvalidResponse, mergeQueue(doc.value, @splat(1), base));
        var retarget = base;
        retarget.ref = identity("base-ref", "other");
        try std.testing.expectError(error.InvalidResponse, mergeQueue(doc.value, @splat(0xaa), retarget));
        retarget = base;
        retarget.sha = @splat(2);
        try std.testing.expectError(error.InvalidResponse, mergeQueue(doc.value, @splat(0xaa), retarget));
    }
}

pub fn reflects(secret: []const u8, fields: []const ?[]const u8) bool {
    if (secret.len == 0) return false;
    for (fields) |candidate| if (candidate) |text| if (std.mem.indexOf(u8, text, secret) != null) return true;
    return false;
}

test "a reply reflects the token when any kept field holds it, and an empty token never" {
    const Row = struct { secret: []const u8, fields: []const ?[]const u8, want: bool };
    for ([_]Row{
        .{ .secret = "tok", .fields = &.{}, .want = false },
        .{ .secret = "tok", .fields = &.{ "body", null, null }, .want = false },
        .{ .secret = "tok", .fields = &.{ "a tok b", null, null }, .want = true },
        .{ .secret = "tok", .fields = &.{ "body", "W/\"tok\"", null }, .want = true },
        .{ .secret = "tok", .fields = &.{ "body", null, "<https://x/?t=tok>" }, .want = true },
        .{ .secret = "tok", .fields = &.{ "body", "etag", "link" }, .want = false },
        .{ .secret = "tok", .fields = &.{"to"}, .want = false },
        .{ .secret = "", .fields = &.{ "anything", "etag", "link" }, .want = false },
    }) |row| try std.testing.expectEqual(row.want, reflects(row.secret, row.fields));
}

pub fn sameLogin(reply: std.json.Value, login: []const u8) bool {
    if (reply != .object) return false;
    const actual = reply.object.get("login") orelse return false;
    return actual == .string and std.ascii.eqlIgnoreCase(actual.string, login);
}

test "the identity reply must name the signed-in login, ignoring case" {
    const Row = struct { body: []const u8, want: bool };
    for ([_]Row{
        .{ .body = "{\"login\":\"Octo\"}", .want = true },
        .{ .body = "{\"login\":\"octo\"}", .want = true },
        .{ .body = "{\"login\":\"OCTO\",\"id\":1}", .want = true },
        .{ .body = "{\"login\":\"octopus\"}", .want = false },
        .{ .body = "{\"login\":\"\"}", .want = false },
        .{ .body = "{\"login\":1}", .want = false },
        .{ .body = "{\"login\":null}", .want = false },
        .{ .body = "{\"name\":\"octo\"}", .want = false },
        .{ .body = "[\"octo\"]", .want = false },
        .{ .body = "\"octo\"", .want = false },
    }) |row| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, row.body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(row.want, sameLogin(parsed.value, "octo"));
    }
}
