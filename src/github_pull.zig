const std = @import("std");
const Target = @import("github_target.zig").Target;
const Observation = @import("github_sample.zig").Observation;
const transport = @import("github_transport.zig");
const watch = @import("github_pr_watch.zig");
const parse = @import("github_observation.zig");
const rest = @import("github_pages.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Text = []const u8;
const invalid = error.InvalidResponse;

fn json(arena: Allocator, response: transport.Response) !Value {
    var owned = response;
    defer owned.deinit(arena);
    return rest.decode(Value, arena, response);
}

fn field(value: Value, key: Text) !Value {
    if (value != .object) return invalid;
    return value.object.get(key) orelse invalid;
}

fn text(value: Value, key: Text) !Text {
    const v = try field(value, key);
    if (v != .string or v.string.len == 0) return invalid;
    return v.string;
}

fn boolean(value: Value, key: Text) !bool {
    const v = try field(value, key);
    if (v != .bool) return invalid;
    return v.bool;
}

fn string(s: Text) Value {
    return .{ .string = s };
}

fn object(arena: Allocator, fields: anytype) !Value {
    var result: Value = .{ .object = .empty };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |key| try result.object.put(arena, key, @field(fields, key));
    return result;
}

fn getPull(arena: Allocator, client: anytype, target: Target) !Value {
    const n = target.subject.pull_request;
    const path = try std.fmt.allocPrint(arena, "/repos/{s}/{s}/pulls/{d}", .{ target.owner, target.repo, n });
    const raw = try json(arena, try client.get(arena, transport.Endpoint{ .resource = path }));
    const number = try field(raw, "number");
    if (number != .integer or number.integer != n) return invalid;
    return raw;
}

fn graphql(arena: Allocator, client: anytype, request: transport.GraphqlRequest) !Value {
    const root = try json(arena, try client.graphql(arena, request));
    if (parse.graphqlRateLimited(root)) return error.RateLimited;
    if (root != .object or root.object.contains("errors")) return invalid;
    return root;
}

fn ids(arena: Allocator, list: Value) !Value {
    if (list != .array) return invalid;
    var result: Value = .{ .array = .init(arena) };
    for (list.array.items) |entry| {
        const id = try field(entry, "id");
        if (id != .integer or id.integer <= 0) return invalid;
        try result.array.append(id);
    }
    std.mem.sort(Value, result.array.items, {}, struct {
        fn before(_: void, a: Value, b: Value) bool {
            return a.integer < b.integer;
        }
    }.before);
    return result;
}

fn summary(arena: Allocator, raw: Value, status: parse.Pull) !Value {
    return object(arena, .{
        .number = try field(raw, "number"),
        .merged = Value{ .bool = status.lifecycle == .merged },
        .draft = Value{ .bool = try boolean(raw, "draft") },
        .head = try object(arena, .{ .sha = try field(try field(raw, "head"), "sha") }),
    });
}

fn action(arena: Allocator, item: Value, verb: Text, identity: Text, comparison: Value) !Observation {
    return .{
        .identity = identity,
        .comparison = comparison,
        .payload = try object(arena, .{ .event = string("pull_request"), .action = string(verb), .pull_request = item }),
    };
}

fn pull(arena: Allocator, client: anytype, target: Target) ![]const Observation {
    const raw = try getPull(arena, client, target);
    const status = try parse.pull(raw);
    const item = try summary(arena, raw, status);
    if (status.lifecycle == .closed or status.lifecycle == .merged) {
        const result = try arena.alloc(Observation, 1);
        result[0] = try action(arena, item, "closed", "lifecycle", .null);
        result[0].terminal = true;
        return result;
    }
    var metadata: Value = .{ .object = .empty };
    inline for (.{ "title", "body", "locked", "mergeable", "mergeable_state" }) |key| {
        if (raw.object.get(key)) |value| try metadata.object.put(arena, key, value);
    }
    inline for (.{ "labels", "assignees", "requested_reviewers", "requested_teams" }) |key| {
        if (raw.object.get(key)) |list| try metadata.object.put(arena, key, try ids(arena, list));
    }
    if (raw.object.get("milestone")) |m| try metadata.object.put(arena, "milestone", if (m == .null) .null else try field(m, "id"));
    if (raw.object.get("auto_merge")) |m| try metadata.object.put(arena, "auto_merge", if (m == .null) .null else try field(m, "merge_method"));
    if (raw.object.get("base")) |base| try metadata.object.put(arena, "base", try object(arena, .{ .ref = try field(base, "ref"), .sha = try field(base, "sha") }));
    var edited = try summary(arena, raw, status);
    var it = metadata.object.iterator();
    while (it.next()) |entry| try edited.object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    const result = try arena.alloc(Observation, 3);
    result[0] = try action(arena, item, "synchronize", "head", try field(item, "head"));
    result[1] = try action(arena, item, if (status.lifecycle == .draft) "converted_to_draft" else "ready_for_review", "draft", try field(item, "draft"));
    result[2] = try action(arena, edited, "edited", "metadata", metadata);
    return result;
}

pub fn queue(arena: Allocator, client: anytype, target: Target, previous: ?[]const Observation) ![]const Observation {
    const raw = try getPull(arena, client, target);
    const status = try parse.pull(raw);
    if (status.lifecycle == .merged or status.lifecycle == .closed) return &.{};
    var sets: watch.MetadataSets = .{};
    const base = parse.metadata(raw, &sets).base orelse return invalid;
    const pr: watch.PrKey = .{ .owner = target.owner, .repo = target.repo, .number = target.subject.pull_request };
    const root = try graphql(arena, client, .{ .merge_queue = pr });
    const state: Value = switch (try parse.mergeQueue(root, status.head, base)) {
        .absent => .null,
        .entry => |entry| string(@tagName(entry.state)),
    };
    var item = try summary(arena, raw, status);
    try item.object.put(arena, "merge_queue", state);
    const last = previous orelse &.{};
    const prior: Value = if (last.len == 0) .null else try field(last[0].comparison orelse return invalid, "state");
    const verb: Text = if (state == .null) "dequeued" else if (prior == .null) "enqueued" else "edited";
    const result = try arena.alloc(Observation, 1);
    result[0] = try action(arena, item, verb, "queue", try object(arena, .{ .state = state }));
    return result;
}

const Fixture = struct {
    pull_json: Text = open_pull,
    response: Text = "[]",

    pub fn get(self: Fixture, arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
        const path = endpoint.resource;
        const body = if (std.mem.eql(u8, path, "/repos/o/r/pulls/7")) self.pull_json else self.response;
        return .{ .status = 200, .body = try arena.dupe(u8, body) };
    }

    pub fn graphql(self: Fixture, arena: Allocator, _: transport.GraphqlRequest) !transport.Response {
        return .{ .status = 200, .body = try arena.dupe(u8, self.response) };
    }
};

const pr_target: Target = .{ .owner = "o", .repo = "r", .subject = .{ .pull_request = 7 } };
const sha_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const sha_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const open_pull =
    \\{"number":7,"state":"open","merged_at":null,"draft":false,"requested_reviewers":[],"requested_teams":[],
    \\"head":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"base":{"repo":{"id":2},"ref":"main","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
;

fn deliveries(arena: Allocator, previous: ?[]const Observation, current: []const Observation) ![]const @import("github_sample.zig").Delivery {
    const args = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"only":["pull_request","pull_request_review","pull_request_review_thread"]}
    , .{});
    const subscription = (try @import("github_selector.zig").parse(arena, args, .pull_request)).ok;
    return (try @import("github_sample.zig").compare(arena, subscription, previous, current)).deliveries.items;
}

test "GitHub pull emits simultaneous head and draft transitions once and closes immediately" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const first = try pull(a, Fixture{}, pr_target);
    try std.testing.expectEqual(0, (try deliveries(a, null, first)).len);
    const moved = try std.mem.replaceOwned(u8, a, open_pull, sha_a, sha_b);
    const draft = try std.mem.replaceOwned(u8, a, moved, "false", "true");
    const next = try pull(a, Fixture{ .pull_json = draft }, pr_target);
    const changes = try deliveries(a, first, next);
    try std.testing.expectEqual(2, changes.len);
    try std.testing.expectEqualStrings("synchronize", try text(changes[0].payload, "action"));
    try std.testing.expectEqualStrings("converted_to_draft", try text(changes[1].payload, "action"));
    try std.testing.expectEqual(0, (try deliveries(a, next, next)).len);
    const closed = try std.mem.replaceOwned(u8, a, open_pull, "open", "closed");
    const merged = try std.mem.replaceOwned(u8, a, closed, "null", "\"2026-12-01T00:00:00Z\"");
    const end = try deliveries(a, null, try pull(a, Fixture{ .pull_json = merged }, pr_target));
    try std.testing.expect(end[0].end == .target_terminal);
    try std.testing.expect(try boolean(try field(end[0].payload, "pull_request"), "merged"));
}

test "GitHub pull queue matches head and base and distinguishes membership from state" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const absent =
        \\{"data":{"repository":{"pullRequest":{"headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","baseRefName":"main","baseRefOid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","mergeQueueEntry":null}}}}
    ;
    const present = try std.mem.replaceOwned(u8, a, absent, "null", "{\"id\":\"Q\",\"state\":\"QUEUED\"}");
    const first = try queue(a, Fixture{ .response = absent }, pr_target, null);
    const checkpoint = try std.json.Stringify.valueAlloc(a, first, .{});
    const restored = try std.json.parseFromSliceLeaky([]const Observation, a, checkpoint, .{});
    const still_absent = try queue(a, Fixture{ .response = absent }, pr_target, restored);
    try std.testing.expectEqual(0, (try deliveries(a, restored, still_absent)).len);
    const next = try queue(a, Fixture{ .response = present }, pr_target, restored);
    const same = try queue(a, Fixture{ .response = present }, pr_target, next);
    try std.testing.expectEqualStrings("enqueued", try text((try deliveries(a, first, next))[0].payload, "action"));
    try std.testing.expectEqual(0, (try deliveries(a, next, same)).len);
    try std.testing.expectEqualStrings("dequeued", try text((try deliveries(a, same, first))[0].payload, "action"));
    const stale = try std.mem.replaceOwned(u8, a, present, sha_a, sha_b);
    try std.testing.expectError(invalid, queue(a, Fixture{ .response = stale }, pr_target, next));
}

test "GitHub pull metadata ignores reviewer order and reports changed membership" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const assigned = try std.mem.replaceOwned(u8, a, open_pull, "[]", "[{\"id\":1},{\"id\":2}]");
    const reordered = try std.mem.replaceOwned(u8, a, assigned, "1},{\"id\":2", "2},{\"id\":1");
    const first = try pull(a, Fixture{ .pull_json = assigned }, pr_target);
    const same = try pull(a, Fixture{ .pull_json = reordered }, pr_target);
    try std.testing.expectEqual(0, (try deliveries(a, first, same)).len);
    const changes = try deliveries(a, same, try pull(a, Fixture{}, pr_target));
    try std.testing.expectEqual(1, changes.len);
    try std.testing.expectEqualStrings("edited", try text(changes[0].payload, "action"));
}

fn nodes(connection: Value) ![]const Value {
    const list = try field(connection, "nodes");
    if (list != .array or list.array.items.len > watch.observation_page_size) return invalid;
    return list.array.items;
}

pub fn threads(arena: Allocator, client: anytype, target: Target, root_id: ?u64) ![]const Observation {
    const number = switch (target.subject) {
        .pull_request => |n| n,
        .review_comment => |c| c.number,
        else => return error.UnsupportedTarget,
    };
    const pr: watch.PrKey = .{ .owner = target.owner, .repo = target.repo, .number = number };
    var result: std.ArrayList(Observation) = .empty;
    var cursor: ?Text = null;
    for (0..watch.observation_page_limit) |_| {
        const root = try graphql(arena, client, .{ .review_threads = .{ .pr = pr, .cursor = cursor } });
        const repo = try field(try field(root, "data"), "repository");
        const connection = try field(try field(repo, "pullRequest"), "reviewThreads");
        const rows = try nodes(connection);
        for (rows) |row| {
            const comments = try nodes(try field(row, "comments"));
            if (comments.len != 1) return invalid;
            const id = try field(comments[0], "databaseId");
            if (id != .integer or id.integer <= 0) return invalid;
            if (root_id) |anchor| if (id.integer != anchor) continue;
            const resolved = try boolean(row, "isResolved");
            const thread = try object(arena, .{ .node_id = try field(row, "id"), .root_comment_id = id, .resolved = Value{ .bool = resolved } });
            try result.append(arena, .{
                .identity = try text(row, "id"),
                .payload = try object(arena, .{
                    .event = string("pull_request_review_thread"),
                    .action = string(if (resolved) "resolved" else "unresolved"),
                    .thread = thread,
                }),
            });
            if (root_id != null) return result.items;
        }
        const info = try field(connection, "pageInfo");
        if (!try boolean(info, "hasNextPage")) return result.items;
        const next = try text(info, "endCursor");
        if (rows.len == 0 or std.mem.eql(u8, cursor orelse "", next)) return invalid;
        cursor = next;
    }
    return error.IncompleteObservation;
}

test "GitHub pull review threads track resolution by root comment for an anchored reply" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const body =
        \\{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[
        \\{"id":"first","isResolved":true,"comments":{"nodes":[{"databaseId":10}]}},
        \\{"id":"second","isResolved":false,"comments":{"nodes":[{"databaseId":20}]}}
        \\]}}}}}
    ;
    const anchored: Target = .{ .owner = "o", .repo = "r", .subject = .{ .review_comment = .{ .number = 7, .id = 25 } } };
    const first = try threads(a, Fixture{ .response = body }, anchored, 20);
    try std.testing.expectEqual(1, first.len);
    try std.testing.expectEqualStrings("second", first[0].identity);
    const resolved = try std.mem.replaceOwned(u8, a, body, "isResolved\":false", "isResolved\":true");
    const next = try threads(a, Fixture{ .response = resolved }, anchored, 20);
    try std.testing.expectEqualStrings("resolved", try text((try deliveries(a, first, next))[0].payload, "action"));
    try std.testing.expectEqualStrings("unresolved", try text((try deliveries(a, next, first))[0].payload, "action"));
    try std.testing.expectEqual(2, (try threads(a, Fixture{ .response = body }, pr_target, null)).len);
}

const Entry = struct {
    id: i64,
    commit_id: Text,
    user: ?struct { login: Text, type: ?Text = null },
    body: ?Text,
    html_url: Text,
    state: ?Text = null,

    fn payload(self: Entry, arena: Allocator) !Value {
        if (self.id <= 0) return invalid;
        var user: Value = .null;
        if (self.user) |actor| {
            user = try object(arena, .{ .login = string(actor.login) });
            if (actor.type) |kind| try user.object.put(arena, "type", string(kind));
        }
        return object(arena, .{
            .id = Value{ .integer = self.id },
            .commit_id = string(self.commit_id),
            .user = user,
            .body = if (self.body) |body| string(body) else Value.null,
            .html_url = string(self.html_url),
        });
    }
};

fn entries(arena: Allocator, client: anytype, target: Target) ![]const Observation {
    const reviews = target.kind() == .pull_request;
    const head = if (reviews) try text(try field(try getPull(arena, client, target), "head"), "sha") else target.subject.commit;
    const path = if (reviews)
        try std.fmt.allocPrint(arena, "/repos/{s}/{s}/pulls/{d}/reviews", .{ target.owner, target.repo, target.subject.pull_request })
    else
        try std.fmt.allocPrint(arena, "/repos/{s}/{s}/commits/{s}/comments", .{ target.owner, target.repo, head });
    var pages = try rest.Pages.init(arena, target, path);
    var result: std.ArrayList(Observation) = .empty;
    while (try pages.next(Entry, client)) |rows| {
        for (rows) |row| {
            if (!std.ascii.eqlIgnoreCase(row.commit_id, head)) {
                if (reviews) continue;
                return invalid;
            }
            const identity = try std.fmt.allocPrint(arena, "{d}", .{row.id});
            if (reviews) {
                const state = std.meta.stringToEnum(enum { APPROVED, COMMENTED, CHANGES_REQUESTED, DISMISSED, PENDING }, row.state orelse return invalid) orelse return invalid;
                if (state == .PENDING) continue;
                var review = try row.payload(arena);
                try review.object.put(arena, "state", string(try std.ascii.allocLowerString(arena, @tagName(state))));
                const dismissed = state == .DISMISSED;
                try result.append(arena, .{
                    .identity = identity,
                    .on_change = if (dismissed) "dismissed" else "edited",
                    .payload = try object(arena, .{
                        .event = string("pull_request_review"),
                        .action = string(if (dismissed) "dismissed" else "submitted"),
                        .review = review,
                    }),
                });
            } else {
                if (row.body == null) return invalid;
                try result.append(arena, .{
                    .identity = identity,
                    .comparison = .{ .integer = row.id },
                    .payload = try object(arena, .{
                        .event = string("commit_comment"),
                        .action = string("created"),
                        .comment = try row.payload(arena),
                    }),
                });
            }
        }
    }
    return result.items;
}

pub fn observe(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation) ![]const Observation {
    _ = previous;
    switch (target.subject) {
        .pull_request => {
            if (std.mem.eql(u8, event, "pull_request")) return pull(arena, client, target);
            if (std.mem.eql(u8, event, "pull_request_review_thread")) return threads(arena, client, target, null);
            if (std.mem.eql(u8, event, "pull_request_review")) return entries(arena, client, target);
        },
        .commit => if (std.mem.eql(u8, event, "commit_comment")) return entries(arena, client, target),
        else => {},
    }
    return error.UnsupportedEvent;
}

const example_entry =
    \\{"id":42,"user":{"login":"octo","type":"User"},"commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","html_url":"https://github.com/o/r/pull/7#pullrequestreview-42","body":"ok","state":"APPROVED"}
;

test "GitHub pull reviews limit approvals to current head and distinguish edits and dismissals" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const event = "pull_request_review";
    const pending = try std.mem.replaceOwned(u8, a, example_entry, "APPROVED", "PENDING");
    const stale = try std.mem.replaceOwned(u8, a, example_entry, sha_a, sha_b);
    const body = try std.fmt.allocPrint(a, "[{s},{s},{s}]", .{ pending, stale, example_entry });
    const first = try observe(a, Fixture{ .response = body }, pr_target, event, &.{});
    const changes = try deliveries(a, &.{}, first);
    try std.testing.expectEqual(1, changes.len);
    try std.testing.expectEqualStrings("submitted", try text(changes[0].payload, "action"));
    try std.testing.expectEqualStrings("approved", try text(try field(changes[0].payload, "review"), "state"));
    const edit = try std.mem.replaceOwned(u8, a, body, "ok", "updated");
    const second = try observe(a, Fixture{ .response = edit }, pr_target, event, first);
    try std.testing.expectEqualStrings("edited", try text((try deliveries(a, first, second))[0].payload, "action"));
    const dismissed = try std.mem.replaceOwned(u8, a, body, "APPROVED", "DISMISSED");
    const third = try observe(a, Fixture{ .response = dismissed }, pr_target, event, second);
    try std.testing.expectEqualStrings("dismissed", try text((try deliveries(a, second, third))[0].payload, "action"));
}

test "GitHub pull adapter reports commit comments once and rejects mismatched commits" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target: Target = .{ .owner = "o", .repo = "r", .subject = .{ .commit = sha_a } };
    const args = try std.json.parseFromSliceLeaky(Value, a, "{}", .{});
    const sub = (try @import("github_selector.zig").parse(a, args, .commit)).ok;
    const body = "[" ++ example_entry ++ "]";
    const first = try observe(a, Fixture{ .response = body }, target, "commit_comment", &.{});
    const compare = @import("github_sample.zig").compare;
    const created = try compare(a, sub, &.{}, first);
    try std.testing.expectEqualStrings("created", try text(created.deliveries.items[0].payload, "action"));
    const edit = try std.mem.replaceOwned(u8, a, body, "ok", "updated");
    const next = try observe(a, Fixture{ .response = edit }, target, "commit_comment", first);
    try std.testing.expectEqual(0, (try compare(a, sub, first, next)).deliveries.items.len);
    const mismatch = try std.mem.replaceOwned(u8, a, body, sha_a, sha_b);
    try std.testing.expectError(invalid, observe(a, Fixture{ .response = mismatch }, target, "commit_comment", first));
}
