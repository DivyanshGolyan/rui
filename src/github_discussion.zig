const std = @import("std");

const Value = std.json.Value;
const Invalid = error{InvalidResponse};

pub const max_node_id_bytes = 256;

fn Id(comptime kind: enum { pull, request, review, thread, conversation, inline_comment, reaction, actor }) type {
    return struct {
        pub const entity = kind;
        raw: []const u8,

        pub fn parse(raw: []const u8) Invalid!@This() {
            if (raw.len == 0 or raw.len > max_node_id_bytes) return error.InvalidResponse;
            for (raw) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidResponse;
            return .{ .raw = raw };
        }

        pub fn bytes(self: @This()) []const u8 {
            return self.raw;
        }
    };
}

pub const Actor = struct {
    kind: enum { bot, mannequin, organization, user, team, enterprise_team, enterprise_user_account },
    id: Id(.actor),
};
pub const ReviewDecision = enum { approved, changes_requested, review_required };
pub const ReviewState = enum { pending, commented, approved, changes_requested, dismissed };
pub const Emoji = enum { thumbs_up, thumbs_down, laugh, hooray, confused, heart, rocket, eyes };

pub const PullId = Id(.pull);
pub const ReviewId = Id(.review);
pub const ThreadId = Id(.thread);
pub const ConversationId = Id(.conversation);
pub const InlineId = Id(.inline_comment);

pub const ReactionTarget = union(enum) {
    pull: PullId,
    review: ReviewId,
    conversation: ConversationId,
    inline_comment: InlineId,
};

pub const ReviewRequest = struct {
    id: Id(.request),
    pull: PullId,
    reviewer: ?Actor,
};
pub const Review = struct {
    id: ReviewId,
    pull: PullId,
    author: ?Actor,
    state: ReviewState,
    submitted_at: ?Timestamp,
    edited_at: ?Timestamp,
};
pub const Thread = struct {
    id: ThreadId,
    pull: PullId,
    resolved: bool,
    outdated: bool,
    resolved_by: ?Actor,
};
pub const ConversationComment = struct {
    id: ConversationId,
    pull: PullId,
    author: ?Actor,
    edited_at: ?Timestamp,
};
pub const InlineComment = struct {
    id: InlineId,
    thread: ThreadId,
    review: ?ReviewId,
    reply_to: ?InlineId,
    author: ?Actor,
    edited_at: ?Timestamp,
};
pub const Reaction = struct {
    id: Id(.reaction),
    target: ReactionTarget,
    actor: ?Actor,
    emoji: Emoji,
};

pub const Segment = union(enum) { field: []const u8, index: usize };
pub fn Page(comptime Record: type) type {
    return struct {
        parent: ?Parent(Record) = null,
        len: usize = 0,
        total: usize = 0,
        next_cursor: ?[]const u8 = null,
        end: enum { unavailable, partial, more, last } = .unavailable,
    };
}

fn Parent(comptime Record: type) type {
    return switch (Record) {
        InlineComment => ThreadId,
        Reaction => ReactionTarget,
        else => PullId,
    };
}

// The path addresses the owning node under data. Only a contiguous chain of
// valid pages from offset zero through .last can establish complete coverage.
pub fn page(comptime Record: type, response: Value, owner_path: []const Segment, offset: usize, output: []Record) Page(Record) {
    const name = switch (Record) {
        ReviewRequest => "reviewRequests",
        Review => "reviews",
        Thread => "reviewThreads",
        ConversationComment, InlineComment => "comments",
        Reaction => "reactions",
        else => @compileError("Expected a GitHub discussion record"),
    };
    if (hasError(response, owner_path, name)) return .{};
    const owner = lookup(response, owner_path) catch return .{};
    const parent = switch (Record) {
        InlineComment => nodeId(ThreadId, owner, "PullRequestReviewThread"),
        Reaction => reactionTarget(owner),
        else => nodeId(PullId, owner, "PullRequest"),
    } catch return .{};
    const connection = field(owner, name) catch return .{};
    const nodes = field(connection, "nodes") catch return .{};
    if (nodes != .array) return .{};
    const count = field(connection, "totalCount") catch return .{};
    if (count != .integer) return .{};
    const total = std.math.cast(usize, count.integer) orelse return .{};
    const info = field(connection, "pageInfo") catch return .{};
    const has_next = boolean(info, "hasNextPage") catch return .{};
    var result: Page(Record) = .{ .parent = parent, .total = total, .end = .partial };
    for (nodes.array.items) |node| {
        if (result.len == output.len) break;
        const record = parseRecord(Record, node, parent) catch continue;
        for (output[0..result.len]) |seen| {
            if (equal(record.id, seen.id)) break;
        } else {
            output[result.len] = record;
            result.len += 1;
        }
    }
    const observed = std.math.add(usize, offset, result.len) catch return result;
    if (result.len != nodes.array.items.len) return result;
    if (!has_next and observed == total) result.end = .last;
    if (has_next and result.len != 0 and observed < total) {
        const cursor = string(field(info, "endCursor") catch return result) catch return result;
        if (cursor.len == 0 or cursor.len > 1024 or !std.unicode.utf8ValidateSlice(cursor)) return result;
        result.next_cursor = cursor;
        result.end = .more;
    }
    return result;
}

pub fn pullHeadMatches(response: Value, expected: [20]u8) bool {
    const path = [_]Segment{ .{ .field = "repository" }, .{ .field = "pullRequest" } };
    if (hasError(response, &path, "headRefOid")) return false;
    const owner = lookup(response, &path) catch return false;
    const raw = string(field(owner, "headRefOid") catch return false) catch return false;
    if (raw.len != 2 * expected.len) return false;
    var decoded: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&decoded, raw) catch return false;
    return std.mem.eql(u8, &decoded, &expected);
}

pub fn pullId(response: Value, path: []const Segment) ?PullId {
    if (hasError(response, path, "id")) return null;
    return nodeId(PullId, lookup(response, path) catch return null, "PullRequest") catch null;
}

pub fn threadId(response: Value, path: []const Segment) ?ThreadId {
    if (hasError(response, path, "id")) return null;
    return nodeId(ThreadId, lookup(response, path) catch return null, "PullRequestReviewThread") catch null;
}

pub const Decision = struct { pull: PullId, decision: ?ReviewDecision };

pub fn decision(response: Value, owner_path: []const Segment) ?Decision {
    if (hasError(response, owner_path, "reviewDecision")) return null;
    const owner = lookup(response, owner_path) catch return null;
    const pull = nodeId(PullId, owner, "PullRequest") catch return null;
    const value = field(owner, "reviewDecision") catch return null;
    return .{ .pull = pull, .decision = if (value == .null) null else enumValue(ReviewDecision, value) catch return null };
}

fn parseRecord(comptime Record: type, node: Value, parent: Parent(Record)) Invalid!Record {
    return switch (Record) {
        ReviewRequest => .{
            .id = try id(Id(.request), node),
            .pull = parent,
            .reviewer = try actor(try field(node, "requestedReviewer")),
        },
        Review => .{
            .id = try id(ReviewId, node),
            .pull = parent,
            .author = try actor(try field(node, "author")),
            .state = try enumValue(ReviewState, try field(node, "state")),
            .submitted_at = try Timestamp.optional(try field(node, "submittedAt")),
            .edited_at = try Timestamp.optional(try field(node, "lastEditedAt")),
        },
        Thread => .{
            .id = try id(ThreadId, node),
            .pull = parent,
            .resolved = try boolean(node, "isResolved"),
            .outdated = try boolean(node, "isOutdated"),
            .resolved_by = try actor(try field(node, "resolvedBy")),
        },
        ConversationComment => .{
            .id = try id(ConversationId, node),
            .pull = parent,
            .author = try actor(try field(node, "author")),
            .edited_at = try Timestamp.optional(try field(node, "lastEditedAt")),
        },
        InlineComment => .{
            .id = try id(InlineId, node),
            .thread = parent,
            .review = try optionalId(ReviewId, try field(node, "pullRequestReview")),
            .reply_to = try optionalId(InlineId, try field(node, "replyTo")),
            .author = try actor(try field(node, "author")),
            .edited_at = try Timestamp.optional(try field(node, "lastEditedAt")),
        },
        Reaction => .{
            .id = try id(Id(.reaction), node),
            .target = parent,
            .actor = try actor(try field(node, "user")),
            .emoji = try enumValue(Emoji, try field(node, "content")),
        },
        else => unreachable,
    };
}

fn lookup(response: Value, path: []const Segment) Invalid!Value {
    var value = try field(response, "data");
    for (path) |part| value = switch (part) {
        .field => |name| try field(value, name),
        .index => |index| if (value == .array and index < value.array.items.len) value.array.items[index] else return error.InvalidResponse,
    };
    return value;
}

fn hasError(response: Value, path: []const Segment, name: []const u8) bool {
    const errors = field(response, "errors") catch return false;
    if (errors != .array) return true;
    for (errors.array.items) |entry| {
        const value = field(entry, "path") catch return true;
        if (value != .array or value.array.items.len == 0) return true;
        const parts = value.array.items;
        for (parts) |part| {
            if (part != .string and (part != .integer or part.integer < 0)) return true;
        }
        for (parts[0..@min(path.len, parts.len)], path[0..@min(path.len, parts.len)]) |part, expected| {
            const matches = switch (expected) {
                .field => |key| part == .string and std.mem.eql(u8, part.string, key),
                .index => |index| part == .integer and @as(u64, @intCast(part.integer)) == index,
            };
            if (!matches) break;
        } else {
            if (parts.len <= path.len) return true;
            const key = parts[path.len];
            if (key != .string or std.mem.eql(u8, key.string, "id") or
                std.mem.eql(u8, key.string, "__typename")) return true;
            if (!std.mem.eql(u8, key.string, name)) continue;
            const suffix = parts[path.len + 1 ..];
            if (suffix.len >= 3 and suffix[0] == .string and std.mem.eql(u8, suffix[0].string, "nodes") and
                suffix[1] == .integer and suffix[2] == .string)
            {
                const child = suffix[2].string;
                if (std.mem.eql(u8, child, "comments") or std.mem.eql(u8, child, "reactions")) continue;
            }
            return true;
        }
    }
    return false;
}

fn field(value: Value, name: []const u8) Invalid!Value {
    if (value != .object) return error.InvalidResponse;
    return value.object.get(name) orelse error.InvalidResponse;
}

fn string(value: Value) Invalid![]const u8 {
    if (value != .string) return error.InvalidResponse;
    return value.string;
}

fn boolean(value: Value, name: []const u8) Invalid!bool {
    const v = try field(value, name);
    return if (v == .bool) v.bool else error.InvalidResponse;
}

fn id(comptime T: type, node: Value) Invalid!T {
    return T.parse(try string(try field(node, "id")));
}

fn optionalId(comptime T: type, node: Value) Invalid!?T {
    return if (node == .null) null else try id(T, node);
}

fn nodeId(comptime T: type, node: Value, name: []const u8) Invalid!T {
    if (!std.mem.eql(u8, try string(try field(node, "__typename")), name)) return error.InvalidResponse;
    return id(T, node);
}

fn actor(value: Value) Invalid!?Actor {
    if (value == .null) return null;
    const kinds = .{
        .{ "Bot", .bot },                                       .{ "Mannequin", .mannequin }, .{ "Organization", .organization },
        .{ "User", .user },                                     .{ "Team", .team },           .{ "EnterpriseTeam", .enterprise_team },
        .{ "EnterpriseUserAccount", .enterprise_user_account },
    };
    const name = try string(try field(value, "__typename"));
    inline for (kinds) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return .{ .id = try id(Id(.actor), value), .kind = entry[1] };
    }
    return error.InvalidResponse;
}

fn reactionTarget(node: Value) Invalid!ReactionTarget {
    const name = try string(try field(node, "__typename"));
    const names = .{
        .{ "PullRequest", .pull },          .{ "PullRequestReview", .review },
        .{ "IssueComment", .conversation }, .{ "PullRequestReviewComment", .inline_comment },
    };
    inline for (names) |entry| {
        const tag = @tagName(entry[1]);
        if (std.mem.eql(u8, name, entry[0])) return @unionInit(ReactionTarget, tag, try id(@FieldType(ReactionTarget, tag), node));
    }
    return error.InvalidResponse;
}

fn enumValue(comptime T: type, value: Value) Invalid!T {
    const s = try string(value);
    inline for (@typeInfo(T).@"enum".field_names) |name| {
        const upper = comptime upper: {
            var buf: [name.len]u8 = undefined;
            _ = std.ascii.upperString(&buf, name);
            break :upper buf;
        };
        if (std.mem.eql(u8, s, &upper)) return @field(T, name);
    }
    return error.InvalidResponse;
}

pub const Timestamp = struct {
    utc: u64,

    fn optional(value: Value) Invalid!?Timestamp {
        if (value == .null) return null;
        const s = try string(value);
        if (s.len != 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[19] != 'Z') return error.InvalidResponse;
        var n: u64 = 0;
        for (s, 0..) |c, i| {
            if (i == 4 or i == 7 or i == 10 or i == 13 or i == 16 or i == 19) continue;
            if (!std.ascii.isDigit(c)) return error.InvalidResponse;
            n = n * 10 + c - '0';
        }
        const year = n / 10_000_000_000;
        const month = (n / 100_000_000) % 100;
        const day = (n / 1_000_000) % 100;
        const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        if (year == 0 or month == 0 or month > days.len or day == 0) return error.InvalidResponse;
        const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
        if (day > days[month - 1] + @as(u8, @intFromBool(month == 2 and leap))) return error.InvalidResponse;
        if ((n / 10_000) % 100 > 23 or (n / 100) % 100 > 59 or n % 100 > 59) return error.InvalidResponse;
        return .{ .utc = n };
    }
};

const pull_path: []const Segment = &.{.{ .field = "pull" }};

fn fixture(json: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
}

test "PRW-3 GraphQL discussion retains typed identity and edit metadata without remote text" {
    const input = try fixture(
        \\{"data":{"pull":{"__typename":"PullRequest","id":"secret-pull","reviewDecision":"CHANGES_REQUESTED",
        \\ "reviewRequests":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[
        \\ {"id":"request1","requestedReviewer":{"__typename":"Team","id":"team","slug":"secret-team"}},
        \\ {"id":"request2","requestedReviewer":{"__typename":"User","id":"author","login":"secret-author"}}]},
        \\ "reviews":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[
        \\ {"id":"review","author":{"__typename":"User","id":"author"},"state":"DISMISSED","submittedAt":"2024-02-29T10:11:12Z","lastEditedAt":"2024-02-29T10:11:13Z","body":"secret-review"},
        \\ {"id":"pending","author":null,"state":"PENDING","submittedAt":null,"lastEditedAt":null}]},
        \\ "comments":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"comment","author":{"__typename":"Bot","id":"bot"},"lastEditedAt":null,"body":"secret-body"}]},
        \\ "reviewThreads":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[
        \\ {"__typename":"PullRequestReviewThread","id":"thread","isResolved":true,"isOutdated":true,"resolvedBy":{"__typename":"User","id":"author"},
        \\ "comments":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[
        \\ {"id":"first","pullRequestReview":{"id":"review"},"replyTo":null,"author":null,"lastEditedAt":null},
        \\ {"id":"reply","pullRequestReview":{"id":"review"},"replyTo":{"id":"first"},"author":null,"lastEditedAt":"2024-02-29T10:12:13Z"}]}}]}}}}
    );
    defer input.deinit();
    var requests: [2]ReviewRequest = undefined;
    var reviews: [2]Review = undefined;
    var comments: [1]ConversationComment = undefined;
    var threads: [1]Thread = undefined;
    var inline_comments: [2]InlineComment = undefined;
    const thread_path = pull_path ++ &[_]Segment{ .{ .field = "reviewThreads" }, .{ .field = "nodes" }, .{ .index = 0 } };
    try std.testing.expectEqual(.last, page(ReviewRequest, input.value, pull_path, 0, &requests).end);
    try std.testing.expectEqual(.last, page(Review, input.value, pull_path, 0, &reviews).end);
    try std.testing.expectEqual(.last, page(ConversationComment, input.value, pull_path, 0, &comments).end);
    try std.testing.expectEqual(.last, page(Thread, input.value, pull_path, 0, &threads).end);
    try std.testing.expectEqual(.last, page(InlineComment, input.value, thread_path, 0, &inline_comments).end);
    const overall = decision(input.value, pull_path).?;
    try std.testing.expectEqual(.changes_requested, overall.decision.?);
    try std.testing.expect(equal(overall.pull, requests[0].pull));
    try std.testing.expect(equal(overall.pull, reviews[0].pull));
    try std.testing.expect(equal(overall.pull, comments[0].pull));
    try std.testing.expect(equal(overall.pull, threads[0].pull));
    try std.testing.expectEqual(.team, requests[0].reviewer.?.kind);
    try std.testing.expect(equal(requests[1].reviewer, reviews[0].author));
    try std.testing.expect(equal(requests[1].reviewer, threads[0].resolved_by));
    try std.testing.expectEqual(.dismissed, reviews[0].state);
    try std.testing.expectEqual(@as(u64, 20240229101113), reviews[0].edited_at.?.utc);
    try std.testing.expectEqual(.pending, reviews[1].state);
    try std.testing.expectEqual(null, reviews[1].submitted_at);
    try std.testing.expectEqual(.bot, comments[0].author.?.kind);
    try std.testing.expect(threads[0].resolved and threads[0].outdated);
    try std.testing.expect(equal(threads[0].id, inline_comments[1].thread));
    try std.testing.expect(equal(reviews[0].id, inline_comments[1].review.?));
    try std.testing.expect(equal(inline_comments[0].id, inline_comments[1].reply_to.?));
    const serialized = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ requests, reviews, comments, threads, inline_comments }, .{});
    defer std.testing.allocator.free(serialized);
    try std.testing.expectEqualStrings("secret-pull", overall.pull.bytes());
    for ([_][]const u8{ "secret-team", "secret-author", "secret-review", "secret-body" }) |text| {
        try std.testing.expect(std.mem.indexOf(u8, serialized, text) == null);
    }
}

test "PRW-3 GraphQL reactions preserve each ID and its specific target" {
    const cases = .{
        .{ "PullRequest", .pull },          .{ "PullRequestReview", .review },
        .{ "IssueComment", .conversation }, .{ "PullRequestReviewComment", .inline_comment },
    };
    inline for (cases) |case| {
        const json = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"data":{{"node":{{"__typename":"{s}","id":"parent","reactions":{{"totalCount":2,"pageInfo":{{"hasNextPage":false}},"nodes":[
            \\{{"id":"one","content":"HEART","user":{{"__typename":"User","id":"actor"}}}},{{"id":"two","content":"HEART","user":null}}]}}}}}}}}
        , .{case[0]});
        defer std.testing.allocator.free(json);
        const input = try fixture(json);
        defer input.deinit();
        var reactions: [2]Reaction = undefined;
        const result = page(Reaction, input.value, &.{.{ .field = "node" }}, 0, &reactions);
        try std.testing.expectEqual(.last, result.end);
        try std.testing.expectEqual(case[1], std.meta.activeTag(result.parent.?));
        try std.testing.expect(equal(result.parent.?, reactions[0].target));
        try std.testing.expect(equal(result.parent.?, reactions[1].target));
        try std.testing.expect(!equal(reactions[0].id, reactions[1].id));
        try std.testing.expectEqual(.heart, reactions[0].emoji);
        try std.testing.expectEqual(.user, reactions[0].actor.?.kind);
        try std.testing.expectEqual(null, reactions[1].actor);
    }
}

test "PRW-3 GraphQL coverage distinguishes incomplete, absent and empty connections" {
    const input = try fixture(
        \\{"data":{"pull":{"__typename":"PullRequest","id":"p","reviewDecision":null,
        \\"comments":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[{"id":"c","author":null,"lastEditedAt":null}]},
        \\"reviewThreads":{"totalCount":0,"pageInfo":{"hasNextPage":false},"nodes":[]},
        \\"reviewRequests":null,"reviews":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[null]}}},
        \\"errors":[{"message":"secret-error","path":["pull","reviewRequests"]}]}
    );
    defer input.deinit();
    var comments: [1]ConversationComment = undefined;
    var reviews: [1]Review = undefined;
    try std.testing.expectEqual(.more, page(ConversationComment, input.value, pull_path, 0, &comments).end);
    try std.testing.expectEqual(.partial, page(ConversationComment, input.value, pull_path, 1, &comments).end);
    try std.testing.expectEqual(.partial, page(ConversationComment, input.value, pull_path, 0, &.{}).end);
    const empty = page(Thread, input.value, pull_path, 0, &.{});
    try std.testing.expectEqual(.last, empty.end);
    try std.testing.expect(equal(decision(input.value, pull_path).?.pull, empty.parent.?));
    try std.testing.expectEqual(null, decision(input.value, pull_path).?.decision);
    try std.testing.expectEqual(.unavailable, page(ReviewRequest, input.value, pull_path, 0, &.{}).end);
    try std.testing.expectEqual(.partial, page(Review, input.value, pull_path, 0, &reviews).end);
    const nested_error = try fixture(
        \\{"data":{"pull":{"__typename":"PullRequest","id":"p","reviewDecision":null}},"errors":[{"path":["pull","reviewDecision"]}]}
    );
    defer nested_error.deinit();
    try std.testing.expectEqual(null, decision(nested_error.value, pull_path));
    const global_error = try fixture(
        \\{"data":{"pull":{"__typename":"PullRequest","id":"p","reviewDecision":null}},"errors":[{"message":"secret"}]}
    );
    defer global_error.deinit();
    try std.testing.expectEqual(null, decision(global_error.value, pull_path));
}

test "PRW-3 malformed dates and states cannot certify review coverage" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "2023-02-29T01:02:03Z", "COMMENTED" },      .{ "1900-02-29T01:02:03Z", "APPROVED" },
        .{ "2024-04-31T01:02:03Z", "COMMENTED" },      .{ "2024-01-01T24:02:03Z", "COMMENTED" },
        .{ "2024-01-01T01:60:03Z", "COMMENTED" },      .{ "2024-01-01T01:02:60Z", "COMMENTED" },
        .{ "2024-01-01T01:02:03+00:00", "COMMENTED" }, .{ "2000-02-29T01:02:03Z", "UNKNOWN" },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(std.testing.allocator,
            \\{{"data":{{"pull":{{"__typename":"PullRequest","id":"p","reviews":{{"totalCount":1,"pageInfo":{{"hasNextPage":false}},"nodes":[{{"id":"r","author":null,"state":"{s}","submittedAt":null,"lastEditedAt":"{s}"}}]}}}}}}}}
        , .{ case[1], case[0] });
        defer std.testing.allocator.free(json);
        const input = try fixture(json);
        defer input.deinit();
        var reviews: [1]Review = undefined;
        const result = page(Review, input.value, pull_path, 0, &reviews);
        try std.testing.expectEqual(.partial, result.end);
        try std.testing.expectEqual(@as(usize, 0), result.len);
    }
}

test "PRW-3 a nested connection error preserves coverage for successfully read parents" {
    const input = try fixture(
        \\{"data":{"pull":{"__typename":"PullRequest","id":"p","comments":{
        \\ "totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[
        \\ {"__typename":"IssueComment","id":"c1","author":null,"lastEditedAt":null,"reactions":null},
        \\ {"__typename":"IssueComment","id":"c2","author":null,"lastEditedAt":null,
        \\  "reactions":{"totalCount":0,"pageInfo":{"hasNextPage":false},"nodes":[]}}]}}},
        \\ "errors":[{"path":["pull","comments","nodes",0,"reactions"],"message":"secret-error"}]}
    );
    defer input.deinit();
    var comments: [2]ConversationComment = undefined;
    try std.testing.expectEqual(.last, page(ConversationComment, input.value, pull_path, 0, &comments).end);
    for (0..2) |index| {
        const path = [_]Segment{ .{ .field = "pull" }, .{ .field = "comments" }, .{ .field = "nodes" }, .{ .index = index } };
        const result = page(Reaction, input.value, &path, 0, &.{});
        if (index == 0) {
            try std.testing.expectEqual(.unavailable, result.end);
        } else {
            try std.testing.expectEqual(.last, result.end);
            try std.testing.expect(equal(comments[index].id, result.parent.?.conversation));
        }
    }
}

test "PRW-3 node IDs retain exact checked bytes for follow-up queries" {
    const node = try ReviewId.parse("PRR_a/b+=");
    try std.testing.expectEqualStrings("PRR_a/b+=", node.bytes());
    for ([_][]const u8{ "", "a\nb", "é", &(@as([257]u8, @splat('a'))) }) |bad| {
        try std.testing.expectError(error.InvalidResponse, ReviewId.parse(bad));
    }
}

test "discussion root belongs to the validated REST head" {
    const raw =
        \\{"data":{"repository":{"pullRequest":{"headRefOid":"abababababababababababababababababababab"}}}}
    ;
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(pullHeadMatches(parsed.value, @splat(0xab)));
    try std.testing.expect(!pullHeadMatches(parsed.value, @splat(0xac)));
}

/// ID equality is by content, even when the two IDs belong to different arenas.
pub fn equal(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "entity")) return std.mem.eql(u8, a.bytes(), b.bytes());
    return switch (@typeInfo(T)) {
        .@"struct" => blk: {
            inline for (@typeInfo(T).@"struct".field_names) |name| {
                if (!equal(@field(a, name), @field(b, name))) break :blk false;
            }
            break :blk true;
        },
        .@"union" => switch (a) {
            inline else => |value, tag| blk: {
                const name = @tagName(tag);
                break :blk b == tag and equal(value, @field(b, name));
            },
        },
        .optional => if (a) |value| if (b) |other| equal(value, other) else false else b == null,
        else => std.meta.eql(a, b),
    };
}

/// Copies only checked Node ID bytes. A null buffer measures the same layout.
/// Rewind `used` to roll back any attempted append.
pub const IdBytes = struct {
    buffer: ?[]u8,
    used: usize = 0,

    pub fn fits(self: *const IdBytes, len: usize) bool {
        const buffer = self.buffer orelse return len == 0;
        return self.used <= buffer.len and len <= buffer.len - self.used;
    }

    pub fn copy(self: *IdBytes, value: anytype) error{IdBytesFull}!@TypeOf(value) {
        const T = @TypeOf(value);
        if (@typeInfo(T) == .@"struct" and @hasDecl(T, "entity")) {
            const end = self.used + value.bytes().len;
            const buffer = self.buffer orelse {
                self.used = end;
                return value;
            };
            if (end > buffer.len) return error.IdBytesFull;
            const owned = buffer[self.used..end];
            @memcpy(owned, value.bytes());
            self.used = end;
            return .{ .raw = owned };
        }
        return switch (@typeInfo(T)) {
            .@"struct" => blk: {
                var result: T = undefined;
                inline for (@typeInfo(T).@"struct".field_names) |name| {
                    @field(result, name) = try self.copy(@field(value, name));
                }
                break :blk result;
            },
            .@"union" => switch (value) {
                inline else => |payload, tag| @unionInit(T, @tagName(tag), try self.copy(payload)),
            },
            .optional => if (value) |payload| try self.copy(payload) else null,
            .pointer => @compileError("Only typed Node IDs may borrow bytes"),
            else => value,
        };
    }
};
