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

pub const Metadata = watch.Metadata;
const Milestone = watch.Milestone;
const MergeState = watch.MergeState;
const AutoMerge = watch.AutoMerge;
const Base = watch.Base;

pub fn metadata(root: Value, sets: *watch.MetadataSets) Metadata {
    return .{
        .title = textDigest(root, "title"),
        .body = textDigest(root, "body"),
        .labels = idSet(field(root, "labels") catch .null, &sets.labels) catch null,
        .assignees = idSet(field(root, "assignees") catch .null, &sets.assignees) catch null,
        .milestone = pullMilestone(root) catch null,
        .locked = boolean(field(root, "locked") catch .null) catch null,
        .base = pullBase(root) catch null,
        .mergeable = boolean(field(root, "mergeable") catch .null) catch null,
        .merge_state = std.meta.stringToEnum(MergeState, string(field(root, "mergeable_state") catch .null) catch ""),
        .auto_merge = pullAutoMerge(root) catch null,
    };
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

fn textDigest(root: Value, name: []const u8) ?watch.Identity {
    const value = field(root, name) catch return null;
    if (value == .null and std.mem.eql(u8, name, "body")) return identity("body-null", "");
    if (value != .string) return null;
    return identity(name, value.string);
}

fn idSet(value: Value, buffer: *[watch.observation_page_size]u64) Invalid![]const u64 {
    const items = try array(value);
    const ids = buffer[0..items.len];
    for (items, ids) |item, *id| id.* = try number(try field(item, "id"));
    std.mem.sort(u64, ids, {}, idBefore);
    for (ids, 0..) |id, i| {
        if (i > 0 and id == ids[i - 1]) return error.InvalidResponse;
    }
    return ids;
}

fn idBefore(_: void, left: u64, right: u64) bool {
    return left < right;
}

fn pullMilestone(root: Value) Invalid!Milestone {
    const milestone = try field(root, "milestone");
    return if (milestone == .null) .none else .{ .id = try number(try field(milestone, "id")) };
}

fn baseRepositoryId(base: Value) Invalid!u64 {
    return number(try field(try field(base, "repo"), "id"));
}

fn pullBase(root: Value) Invalid!Base {
    const base = try field(root, "base");
    return .{
        .repository_id = try baseRepositoryId(base),
        .ref = identity("base-ref", try string(try field(base, "ref"))),
        .sha = try digest(try field(base, "sha")),
    };
}

fn pullAutoMerge(root: Value) Invalid!AutoMerge {
    const auto_merge = try field(root, "auto_merge");
    if (auto_merge == .null) return .disabled;
    const method = try string(try field(auto_merge, "merge_method"));
    if (std.mem.eql(u8, method, "disabled")) return error.InvalidResponse;
    return std.meta.stringToEnum(AutoMerge, method) orelse error.InvalidResponse;
}

fn testMetadata(sets: *watch.MetadataSets, json: []const u8) !Metadata {
    const doc = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer doc.deinit();
    return metadata(doc.value, sets);
}

test "PRW-201 REST metadata retains identities and private digests after JSON release" {
    var initial_sets: watch.MetadataSets = undefined;
    var next_sets: watch.MetadataSets = undefined;
    const initial = try testMetadata(&initial_sets,
        \\{"title":"private heading","body":"private body","labels":[{"id":8,"name":"a"},{"id":2,"name":"b"}],
        \\ "assignees":[{"id":9,"login":"a"},{"id":3,"login":"b"}],"milestone":{"id":7,"title":"private"},"locked":true,
        \\ "base":{"ref":"main","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo":{"id":10}},
        \\ "mergeable":false,"mergeable_state":"dirty","auto_merge":{"merge_method":"squash","commit_message":"private"}}
    );
    const next = try testMetadata(&next_sets,
        \\{"title":"edited heading","body":"private body","labels":[{"id":2,"name":"renamed"},{"id":8,"name":"a"}],
        \\ "assignees":[{"id":3,"login":"b"},{"id":15,"login":"a"}],"milestone":{"id":7,"title":"edited"},"locked":false,
        \\ "base":{"ref":"main","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","repo":{"id":10}},
        \\ "mergeable":true,"mergeable_state":"clean","auto_merge":null}
    );
    try std.testing.expect(!std.mem.eql(u8, &initial.title.?, &next.title.?));
    try std.testing.expectEqual(initial.body.?, next.body.?);
    try std.testing.expectEqualSlices(u64, &.{ 2, 8 }, initial.labels.?);
    try std.testing.expectEqualSlices(u64, initial.labels.?, next.labels.?);
    try std.testing.expectEqualSlices(u64, &.{ 3, 9 }, initial.assignees.?);
    try std.testing.expectEqualSlices(u64, &.{ 3, 15 }, next.assignees.?);
    try std.testing.expectEqual(Milestone{ .id = 7 }, initial.milestone.?);
    try std.testing.expectEqual(initial.milestone.?, next.milestone.?);
    try std.testing.expect(initial.locked.? and !next.locked.?);
    try std.testing.expect(!initial.mergeable.? and next.mergeable.?);
    try std.testing.expectEqual(MergeState.dirty, initial.merge_state.?);
    try std.testing.expectEqual(MergeState.clean, next.merge_state.?);
    try std.testing.expectEqual(AutoMerge.squash, initial.auto_merge.?);
    try std.testing.expectEqual(AutoMerge.disabled, next.auto_merge.?);
    try std.testing.expectEqual(initial.base.?.repository_id, next.base.?.repository_id);
    try std.testing.expectEqual(initial.base.?.ref, next.base.?.ref);
    try std.testing.expectEqual(@as(watch.Digest, @splat(0xbb)), next.base.?.sha);
    try std.testing.expect(std.mem.eql(u8, &next.base.?.ref, &identity("base-ref", "main")));
    try std.testing.expect(!std.mem.eql(u8, &next.base.?.ref, &identity("base-ref", "release")));

    const retargets = [_][]const u8{
        \\{"base":{"ref":"release","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","repo":{"id":10}}}
        ,
        \\{"base":{"ref":"main","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","repo":{"id":11}}}
        ,
    };
    for (retargets) |json| {
        const other = (try testMetadata(&initial_sets, json)).base.?;
        try std.testing.expect(other.repository_id != next.base.?.repository_id or !std.mem.eql(u8, &other.ref, &next.base.?.ref));
    }
}

test "PRW-202 REST metadata distinguishes an unavailable value from a definite clearing" {
    var sets: watch.MetadataSets = undefined;
    const incomplete = try testMetadata(&sets,
        \\{"title":null,"labels":[{"id":4},{}],"assignees":[{"id":9},{"id":9}],"milestone":{},
        \\ "locked":false,"base":{"ref":"main","repo":null},"mergeable":null,"mergeable_state":"unknown","auto_merge":{}}
    );
    var expected: Metadata = .{ .locked = false };
    try std.testing.expectEqualDeep(expected, incomplete);
    expected.locked = null;
    try std.testing.expectEqualDeep(expected, try testMetadata(&sets, "{}"));
    try std.testing.expectEqualDeep(expected, try testMetadata(&sets, "null"));

    const cleared = try testMetadata(&sets,
        \\{"body":null,"labels":[],"assignees":[],"milestone":null,"locked":false,"mergeable":false,"auto_merge":null}
    );
    try std.testing.expect(cleared.body != null);
    try std.testing.expectEqualSlices(u64, &.{}, cleared.labels.?);
    try std.testing.expectEqualSlices(u64, &.{}, cleared.assignees.?);
    try std.testing.expectEqual(Milestone.none, cleared.milestone.?);
    try std.testing.expectEqual(false, cleared.locked.?);
    try std.testing.expectEqual(false, cleared.mergeable.?);
    try std.testing.expectEqual(AutoMerge.disabled, cleared.auto_merge.?);
    const empty_body = try testMetadata(&sets, "{\"body\":\"\"}");
    try std.testing.expect(!std.mem.eql(u8, &cleared.body.?, &empty_body.body.?));
    const unknown = try testMetadata(&sets, "{\"mergeable_state\":\"future_state\",\"auto_merge\":{\"merge_method\":\"disabled\"}}");
    try std.testing.expectEqualDeep(expected, unknown);
}

test "PRW-206 GraphQL queue membership requires a matching complete observation" {
    const base: Base = .{ .repository_id = 1, .ref = identity("base-ref", "main"), .sha = @splat(0xbb) };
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
