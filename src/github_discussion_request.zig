const std = @import("std");

const Allocator = std.mem.Allocator;
const Invalid = error{InvalidDiscussionRequest};

pub const Alias = enum {
    page0,
    page1,
    page2,
    page3,
    page4,
    page5,
    page6,
    page7,
    page8,
    page9,
    page10,
    page11,
    page12,
    page13,
    page14,
    page15,
    page16,
    page17,
    page18,
    page19,

    pub fn at(index: usize) ?Alias {
        const aliases = std.enums.values(Alias);
        return if (index < aliases.len) aliases[index] else null;
    }
};
pub const max_batch = std.enums.values(Alias).len;
pub const max_node_id_bytes = 256;
pub const max_cursor_bytes = 1024;

pub const Pull = struct { owner: []const u8, repo: []const u8, number: u64 };

pub const RootConnection = enum { review_requests, reviews, threads, conversation };
pub const ReactionTarget = union(enum) {
    pull: []const u8,
    review: []const u8,
    conversation: []const u8,
    inline_comment: []const u8,
};
pub const Continuation = struct {
    cursor: []const u8,
    target: union(enum) {
        root: struct { pull_id: []const u8, connection: RootConnection },
        thread: []const u8,
        reactions: ReactionTarget,
    },
};

const actor = "{ __typename ... on Node { id } }";
const page_fields = "totalCount pageInfo { hasNextPage endCursor }";
const inline_fields = "id createdAt lastEditedAt author " ++ actor ++ " replyTo { id } pullRequestReview { id }";
const inline_first = "comments(first: 10) { " ++ page_fields ++ " nodes { " ++ inline_fields ++ " } }";
const reaction_fields = "id content createdAt user " ++ actor;

fn rootSelection(comptime connection: RootConnection) struct { []const u8, []const u8 } {
    const name, const fields = switch (connection) {
        .review_requests => .{ "reviewRequests", "id requestedReviewer " ++ actor },
        .reviews => .{ "reviews", "id state submittedAt lastEditedAt author " ++ actor },
        .threads => .{ "reviewThreads", "__typename id isResolved isOutdated resolvedBy " ++ actor ++ " " ++ inline_first },
        .conversation => .{ "comments", "id createdAt lastEditedAt author " ++ actor },
    };
    return .{ name ++ "(first: 50", ") { " ++ page_fields ++ " nodes { " ++ fields ++ " } }" };
}

fn rootFirst(comptime connection: RootConnection) []const u8 {
    const open, const close = rootSelection(connection);
    return open ++ close;
}

const discussion_query = "query PullRequestDiscussion($owner: String!, $repo: String!, $number: Int!) { " ++
    "repository(owner: $owner, name: $repo) { pullRequest(number: $number) { __typename id reviewDecision headRefOid " ++
    rootFirst(.review_requests) ++ " " ++ rootFirst(.reviews) ++ " " ++
    rootFirst(.threads) ++ " " ++ rootFirst(.conversation) ++ " } } }";

fn reactionType(target: ReactionTarget) []const u8 {
    return switch (target) {
        .pull => "PullRequest",
        .review => "PullRequestReview",
        .conversation => "IssueComment",
        .inline_comment => "PullRequestReviewComment",
    };
}

fn reactionId(target: ReactionTarget) []const u8 {
    return switch (target) {
        inline else => |id| id,
    };
}

pub const Request = union(enum) {
    discussion: Pull,
    reaction_first: []const ReactionTarget,
    continuations: []const Continuation,

    pub fn body(self: Request, allocator: Allocator) ![]u8 {
        return switch (self) {
            .discussion => |pull| discussionBody(allocator, pull),
            .reaction_first => |targets| reactionBody(allocator, targets),
            .continuations => |pages| continuationBody(allocator, pages),
        };
    }
};

fn discussionBody(allocator: Allocator, pull: Pull) ![]u8 {
    const number = std.math.cast(i32, pull.number) orelse return error.InvalidDiscussionRequest;
    if (number == 0) return error.InvalidDiscussionRequest;
    try validateOpaque(pull.owner, 39);
    try validateOpaque(pull.repo, 100);
    return std.json.Stringify.valueAlloc(allocator, .{
        .query = discussion_query,
        .variables = .{ .owner = pull.owner, .repo = pull.repo, .number = number },
    }, .{});
}

fn reactionBody(allocator: Allocator, targets: []const ReactionTarget) ![]u8 {
    if (targets.len == 0 or targets.len > max_batch) return error.InvalidDiscussionRequest;
    var ids: [max_batch][]const u8 = undefined;
    for (targets, ids[0..targets.len]) |target, *id| {
        id.* = reactionId(target);
        try validateOpaque(id.*, max_node_id_bytes);
    }
    const connection = " { reactions(first: 20) { " ++ page_fields ++ " nodes { " ++ reaction_fields ++ " } } } ";
    return std.json.Stringify.valueAlloc(allocator, .{
        .query = "query DiscussionReactions($ids: [ID!]!) { nodes(ids: $ids) { __typename id " ++
            "... on PullRequest" ++ connection ++ "... on PullRequestReview" ++ connection ++
            "... on IssueComment" ++ connection ++ "... on PullRequestReviewComment" ++ connection ++ "} }",
        .variables = .{ .ids = ids[0..targets.len] },
    }, .{});
}

fn continuationBody(allocator: Allocator, pages: []const Continuation) ![]u8 {
    if (pages.len == 0 or pages.len > max_batch) return error.InvalidDiscussionRequest;
    var query: std.Io.Writer.Allocating = .init(allocator);
    defer query.deinit();
    var variables: std.json.ObjectMap = .{};
    defer variables.deinit(allocator);
    try query.writer.writeAll("query DiscussionContinuations(");
    var names: [max_batch]struct { id: [16]u8, cursor: [16]u8 } = undefined;
    for (pages, names[0..pages.len], 0..) |page, *name, index| {
        const alias = @tagName(Alias.at(index).?);
        const id_key = try std.fmt.bufPrint(&name.id, "{s}Id", .{alias});
        const cursor_key = try std.fmt.bufPrint(&name.cursor, "{s}After", .{alias});
        const id = switch (page.target) {
            .root => |root| root.pull_id,
            .thread => |thread| thread,
            .reactions => |target| reactionId(target),
        };
        try validateOpaque(id, max_node_id_bytes);
        try validateOpaque(page.cursor, max_cursor_bytes);
        try variables.put(allocator, id_key, .{ .string = id });
        try variables.put(allocator, cursor_key, .{ .string = page.cursor });
        try query.writer.print("${s}: ID! ${s}: String! ", .{ id_key, cursor_key });
    }
    try query.writer.writeAll(") { ");
    for (pages, 0..) |page, index| {
        const alias = @tagName(Alias.at(index).?);
        const type_name = switch (page.target) {
            .root => "PullRequest",
            .thread => "PullRequestReviewThread",
            .reactions => |target| reactionType(target),
        };
        try query.writer.print("{s}: node(id: ${s}Id) {{ __typename id ... on {s} {{ ", .{ alias, alias, type_name });
        switch (page.target) {
            .root => |root| switch (root.connection) {
                inline else => |connection| {
                    const before, const after = comptime rootSelection(connection);
                    try query.writer.print("{s}, after: ${s}After{s}", .{ before, alias, after });
                },
            },
            .thread => try query.writer.print("comments(first: 10, after: ${s}After) {{ {s} nodes {{ {s} }} }}", .{ alias, page_fields, inline_fields }),
            .reactions => try query.writer.print("reactions(first: 20, after: ${s}After) {{ {s} nodes {{ {s} }} }}", .{ alias, page_fields, reaction_fields }),
        }
        try query.writer.writeAll(" } } ");
    }
    try query.writer.writeAll("}");
    return std.json.Stringify.valueAlloc(allocator, .{ .query = query.written(), .variables = std.json.Value{ .object = variables } }, .{});
}

fn validateOpaque(value: []const u8, max: usize) Invalid!void {
    if (value.len == 0 or value.len > max or !std.unicode.utf8ValidateSlice(value)) return error.InvalidDiscussionRequest;
}

test "PRW-3 discussion request selects each root and nested thread connection" {
    const a = std.testing.allocator;
    const body = try (Request{ .discussion = .{ .owner = "octocat", .repo = "repo", .number = 17 } }).body(a);
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const query = parsed.value.object.get("query").?.string;
    for ([_][]const u8{
        "repository(owner: $owner, name: $repo)",       "pullRequest(number: $number) { __typename id reviewDecision",
        "reviewRequests(first: 50)",                    "reviews(first: 50)",
        "reviewThreads(first: 50)",                     "comments(first: 50)",
        "resolvedBy { __typename ... on Node { id } }", "comments(first: 10)",
        "replyTo { id } pullRequestReview { id }",
    }) |expected| try std.testing.expect(std.mem.indexOf(u8, query, expected) != null);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, query, "totalCount pageInfo { hasNextPage endCursor }"));
    const vars = parsed.value.object.get("variables").?.object;
    try std.testing.expectEqualStrings("octocat", vars.get("owner").?.string);
    try std.testing.expectEqualStrings("repo", vars.get("repo").?.string);
    try std.testing.expectEqual(@as(i64, 17), vars.get("number").?.integer);
}

test "PRW-3 reaction first request selects all supported node types in one batch" {
    const a = std.testing.allocator;
    const targets: []const ReactionTarget = &.{ .{ .pull = "PR_1" }, .{ .review = "R_2" }, .{ .conversation = "C_3" }, .{ .inline_comment = "I_4" } };
    const body = try (Request{ .reaction_first = targets }).body(a);
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const query = parsed.value.object.get("query").?.string;
    try std.testing.expect(std.mem.indexOf(u8, query, "nodes(ids: $ids) { __typename id") != null);
    for ([_][]const u8{ "PullRequest", "PullRequestReview", "IssueComment", "PullRequestReviewComment" }) |name| {
        const fragment = try std.fmt.allocPrint(a, "... on {s} {{ reactions(first: 20)", .{name});
        defer a.free(fragment);
        try std.testing.expect(std.mem.indexOf(u8, query, fragment) != null);
    }
    const ids = parsed.value.object.get("variables").?.object.get("ids").?.array.items;
    try std.testing.expectEqual(targets.len, ids.len);
    for ([_][]const u8{ "PR_1", "R_2", "C_3", "I_4" }, ids) |expected, id| try std.testing.expectEqualStrings(expected, id.string);
}

test "PRW-3 continuations isolate each scope and preserve opaque variables" {
    const a = std.testing.allocator;
    const opaque_id = "opaque/node+=\"雪";
    const opaque_cursor = "opaque\nnext\\\"\x00é";
    const pages: []const Continuation = &.{
        .{ .target = .{ .root = .{ .pull_id = opaque_id, .connection = .review_requests } }, .cursor = opaque_cursor },
        .{ .target = .{ .root = .{ .pull_id = opaque_id, .connection = .reviews } }, .cursor = "reviews-next" },
        .{ .target = .{ .root = .{ .pull_id = opaque_id, .connection = .threads } }, .cursor = "threads-next" },
        .{ .target = .{ .root = .{ .pull_id = opaque_id, .connection = .conversation } }, .cursor = "conversation-next" },
        .{ .target = .{ .thread = "thread" }, .cursor = "inline-next" },
        .{ .target = .{ .reactions = .{ .inline_comment = "inline" } }, .cursor = "reactions-next" },
    };
    const body = try (Request{ .continuations = pages }).body(a);
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const query = parsed.value.object.get("query").?.string;
    const vars = parsed.value.object.get("variables").?.object;
    try std.testing.expect(std.mem.indexOf(u8, query, "opaque") == null);
    try std.testing.expectEqualStrings(opaque_id, vars.get("page0Id").?.string);
    try std.testing.expectEqual(pages.len * 2, vars.count());
    for (pages, [_][]const u8{ "reviewRequests(first: 50", "reviews(first: 50", "reviewThreads(first: 50", "comments(first: 50", "comments(first: 10", "reactions(first: 20" }, 0..) |page, field, index| {
        const alias = @tagName(Alias.at(index).?);
        var buffer: [96]u8 = undefined;
        const selection = try std.fmt.bufPrint(&buffer, "{s}, after: ${s}After)", .{ field, alias });
        try std.testing.expect(std.mem.indexOf(u8, query, selection) != null);
        const lookup = try std.fmt.bufPrint(&buffer, "{s}After", .{alias});
        try std.testing.expectEqualStrings(page.cursor, vars.get(lookup).?.string);
    }
}

test "PRW-3 request serialization enforces query and variable bounds" {
    const a = std.testing.allocator;
    const result = Request{ .discussion = .{ .owner = "a", .repo = "b", .number = @as(u64, std.math.maxInt(i32)) + 1 } };
    try std.testing.expectError(error.InvalidDiscussionRequest, result.body(a));
    const target: ReactionTarget = .{ .pull = "id" };
    const max_targets: [max_batch]ReactionTarget = @splat(target);
    const oversized: [max_batch + 1]ReactionTarget = @splat(target);
    const valid = try (Request{ .reaction_first = &max_targets }).body(a);
    a.free(valid);
    try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .reaction_first = &oversized }).body(a));
    try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .reaction_first = &.{} }).body(a));
    try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .continuations = &.{} }).body(a));
    try std.testing.expectEqual(.page19, Alias.at(max_batch - 1).?);
    try std.testing.expectEqual(null, Alias.at(max_batch));
    const page: Continuation = .{ .target = .{ .thread = "thread" }, .cursor = "cursor" };
    const max_pages: [max_batch]Continuation = @splat(page);
    const oversized_pages: [max_batch + 1]Continuation = @splat(page);
    const last_alias_body = try (Request{ .continuations = &max_pages }).body(a);
    defer a.free(last_alias_body);
    try std.testing.expect(std.mem.indexOf(u8, last_alias_body, "page19: node(id: $page19Id)") != null);
    try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .continuations = &oversized_pages }).body(a));
    const oversized_id: [max_node_id_bytes + 1]u8 = @splat(120);
    const oversized_cursor: [max_cursor_bytes + 1]u8 = @splat(120);
    for ([_][]const u8{ "", "\xff", &oversized_id }) |id| {
        try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .reaction_first = &.{.{ .pull = id }} }).body(a));
    }
    for ([_][]const u8{ "", "\xff", &oversized_cursor }) |cursor| {
        try std.testing.expectError(error.InvalidDiscussionRequest, (Request{ .continuations = &.{.{ .target = .{ .thread = "id" }, .cursor = cursor }} }).body(a));
    }
}
