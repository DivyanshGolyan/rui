const std = @import("std");
const discussion = @import("github_discussion.zig");
const compare = @import("github_discussion_compare.zig");
const requests = @import("github_discussion_request.zig");

const max_records = 256;
const max_scopes = 128;
const max_id_bytes = 96 * 1024;
const max_requests = 8;
const max_pages = 3;
const root_path = [_]discussion.Segment{ .{ .field = "repository" }, .{ .field = "pullRequest" } };
const Tag = std.meta.Tag(compare.Record);

pub const Poll = struct {
    records: []compare.Record,
    scopes: []compare.Sample,
    ids: discussion.IdBytes,
    used: usize = 0,
    len: usize = 0,

    pub fn deinit(self: Poll, allocator: std.mem.Allocator) void {
        allocator.free(self.ids.buffer.?);
        allocator.free(self.scopes);
        allocator.free(self.records);
    }

    pub fn samples(self: Poll) []const compare.Sample {
        return self.scopes[0..self.len];
    }

    fn add(self: *Poll, sample: compare.Sample) void {
        self.scopes[self.len] = sample;
        self.len += 1;
        self.used += sample.records.len;
    }
};

pub const Schedule = struct {
    root: usize = 0,
    inline_start: usize = 0,
    reaction_start: usize = 0,
};

/// Null means the root request was unavailable. Empty or partial scopes are
/// represented explicitly once their owner ID has been established.
pub fn collect(allocator: std.mem.Allocator, pull: requests.Pull, visibility: u64, schedule: *Schedule, reader: anytype) !?Poll {
    var limit: usize = max_requests;
    var root = (try read(reader, &limit, .{ .discussion = pull })) orelse return null;
    defer root.deinit();
    const raw_id = discussion.pullId(root.value, &root_path) orelse return null;
    const records = try allocator.alloc(compare.Record, max_records);
    errdefer allocator.free(records);
    const scopes = try allocator.alloc(compare.Sample, max_scopes);
    errdefer allocator.free(scopes);
    const id_storage = try allocator.alloc(u8, max_id_bytes);
    errdefer allocator.free(id_storage);
    var poll: Poll = .{ .records = records, .scopes = scopes, .ids = .{ .buffer = id_storage } };
    const id = poll.ids.copy(raw_id) catch unreachable;
    poll.add(compare.Sample.fromDecision(id, visibility, discussion.decision(root.value, &root_path), &records[0]));

    // Reserve a request for the first reaction batch. Continuations share the
    // remaining optional budget and keep positive rows when the tail is deferred.
    const reaction_reserve: usize = 1;
    limit -= reaction_reserve;
    {
        var thread_pages: ThreadPages = @splat(null);
        defer for (&thread_pages) |*page| {
            if (page.*) |*response| response.deinit();
        };
        const roots = [_]Tag{ .review_request, .review, .conversation, .thread };
        for (0..roots.len) |ordinal| {
            switch (roots[(schedule.root + ordinal) % roots.len]) {
                inline .review_request, .review, .conversation, .thread => |tag| {
                    const scope = @unionInit(compare.Scope, @tagName(tag), id);
                    try connection(tag, &poll, scope, visibility, root.value, &root_path, reader, &limit, if (tag == .thread) &thread_pages else null);
                },
                else => unreachable,
            }
        }
        if (limit == 0) schedule.root = (schedule.root + 1) % roots.len;
        const threads = for (poll.samples()) |reading| {
            if (reading.scope == .thread) break reading.records;
        } else &.{};
        if (threads.len != 0) {
            const start = schedule.inline_start % threads.len;
            for (0..threads.len) |ordinal| {
                const thread = threads[(start + ordinal) % threads.len].thread.id;
                if (try inlineConnection(&poll, root.value, &root_path, thread, visibility, reader, &limit)) continue;
                for (thread_pages) |page| {
                    if (page) |response| {
                        if (try inlineConnection(&poll, response.value, &.{.{ .field = "page0" }}, thread, visibility, reader, &limit)) break;
                    }
                }
            }
            if (limit == 0) schedule.inline_start = (start + 1) % threads.len;
        }
    }
    limit += reaction_reserve;
    try reactions(&poll, id, visibility, reader, &limit, &schedule.reaction_start);
    return poll;
}

const ThreadPages = [max_pages - 1]?std.json.Parsed(std.json.Value);

fn inlineConnection(poll: *Poll, value: std.json.Value, owner: []const discussion.Segment, thread: discussion.ThreadId, visibility: u64, reader: anytype, limit: *usize) !bool {
    // GraphQL error paths address wire indices, independent of compacted rows.
    var path: [root_path.len + 3]discussion.Segment = undefined;
    @memcpy(path[0..owner.len], owner);
    path[owner.len] = .{ .field = "reviewThreads" };
    path[owner.len + 1] = .{ .field = "nodes" };
    for (0..50) |index| {
        path[owner.len + 2] = .{ .index = index };
        const wire = path[0 .. owner.len + 3];
        const found = discussion.threadId(value, wire) orelse continue;
        if (!discussion.equal(thread, found)) continue;
        try connection(.inline_comment, poll, .{ .inline_comment = thread }, visibility, value, wire, reader, limit, null);
        return true;
    }
    return false;
}

fn read(reader: anytype, limit: *usize, request: requests.Request) !?std.json.Parsed(std.json.Value) {
    if (limit.* == 0) return null;
    limit.* -= 1;
    return reader.read(request);
}

fn connection(comptime tag: Tag, poll: *Poll, scope: compare.Scope, visibility: u64, initial: std.json.Value, path: []const discussion.Segment, reader: anytype, limit: *usize, thread_pages: ?*ThreadPages) !void {
    if (poll.len == poll.scopes.len) return;
    const start = poll.ids.used;
    const owned_scope = poll.ids.copy(scope) catch {
        poll.ids.used = start;
        return;
    };
    var traversal = compare.Read.init(owned_scope, visibility, poll.records[poll.used..]);
    const Row = @FieldType(compare.Record, @tagName(tag));
    const scratch = reader.allocator.alloc(Row, 50) catch {
        poll.add(traversal.sample);
        return;
    };
    defer reader.allocator.free(scratch);
    var cursor_storage: [requests.max_cursor_bytes]u8 = undefined;
    var cursor = append(tag, &traversal, initial, path, null, scratch, &cursor_storage, &poll.ids);
    for (1..max_pages) |index| {
        if (traversal.stopped) break;
        const after = cursor orelse break;
        const continuation: requests.Continuation = .{ .cursor = after, .target = switch (tag) {
            .review_request, .review, .thread, .conversation => .{ .root = .{ .pull_id = @field(scope, @tagName(tag)).bytes(), .connection = switch (tag) {
                .review_request => .review_requests,
                .review => .reviews,
                .thread => .threads,
                .conversation => .conversation,
                else => unreachable,
            } } },
            .inline_comment => .{ .thread = scope.inline_comment.bytes() },
            .reaction => .{ .reactions = requestTarget(&scope.reaction) },
            .decision => unreachable,
        } };
        var response = (try read(reader, limit, .{ .continuations = &.{continuation} })) orelse break;
        const page_path: []const discussion.Segment = &.{.{ .field = "page0" }};
        cursor = append(tag, &traversal, response.value, page_path, after, scratch, &cursor_storage, &poll.ids);
        if (comptime tag == .thread) {
            const parent = discussion.pullId(response.value, page_path);
            if (parent != null and discussion.equal(parent.?, scope.thread)) {
                thread_pages.?[index - 1] = response;
                continue;
            }
        }
        response.deinit();
    }
    poll.add(traversal.sample);
}

fn append(comptime tag: Tag, traversal: *compare.Read, value: std.json.Value, path: []const discussion.Segment, cursor: ?[]const u8, scratch: anytype, storage: *[requests.max_cursor_bytes]u8, ids: *discussion.IdBytes) ?[]const u8 {
    const offset = traversal.sample.records.len;
    const page = discussion.page(std.meta.Elem(@TypeOf(scratch)), value, path, offset, scratch);
    traversal.append(tag, page, offset, cursor, scratch[0..page.len], ids);
    const next = page.next_cursor orelse return null;
    @memcpy(storage[0..next.len], next);
    return storage[0..next.len];
}

fn requestTarget(target: *const discussion.ReactionTarget) requests.ReactionTarget {
    return switch (target.*) {
        inline else => |*id, tag| @unionInit(requests.ReactionTarget, @tagName(tag), id.bytes()),
    };
}

fn reactions(poll: *Poll, pull: discussion.PullId, visibility: u64, reader: anytype, limit: *usize, cursor: *usize) !void {
    const source = poll.records[0..poll.used];
    const start = if (source.len == 0) 0 else cursor.* % source.len;
    var visited: usize = 0;
    var include_pull = true;
    while (limit.* != 0 and poll.len < poll.scopes.len) {
        const before_batch = visited;
        var targets: [requests.max_batch]discussion.ReactionTarget = undefined;
        var serialized: [requests.max_batch]requests.ReactionTarget = undefined;
        var len: usize = 0;
        if (include_pull) {
            targets[0] = .{ .pull = pull };
            include_pull = false;
            len = 1;
        }
        while (visited < source.len and len < targets.len) : (visited += 1) {
            targets[len] = switch (source[(start + visited) % source.len]) {
                .review => |row| .{ .review = row.id },
                .conversation => |row| .{ .conversation = row.id },
                .inline_comment => |row| .{ .inline_comment = row.id },
                else => continue,
            };
            len += 1;
        }
        if (len == 0) break;
        for (targets[0..len], serialized[0..len]) |*target, *wire| wire.* = requestTarget(target);
        var response = (try read(reader, limit, .{ .reaction_first = serialized[0..len] })) orelse {
            for (targets[0..len]) |target| {
                if (poll.len == poll.scopes.len) break;
                poll.add(.{ .scope = .{ .reaction = target }, .visibility = visibility, .coverage = .unavailable });
            }
            visited = before_batch;
            break;
        };
        defer response.deinit();
        for (targets[0..len], 0..) |target, index| {
            try connection(.reaction, poll, .{ .reaction = target }, visibility, response.value, &.{ .{ .field = "nodes" }, .{ .index = index } }, reader, limit, null);
        }
    }
    cursor.* = if (visited == source.len) 0 else (start + visited) % source.len;
}

test "scope coverage and exact IDs survive parsed response disposal" {
    const Fixture = struct {
        allocator: std.mem.Allocator,
        step: usize = 0,

        pub fn read(self: *@This(), request: requests.Request) !?std.json.Parsed(std.json.Value) {
            self.step += 1;
            const raw = switch (request) {
                .discussion =>
                \\{"data":{"repository":{"pullRequest":{"__typename":"PullRequest","id":"PR_x","reviewDecision":null,"comments":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"opaque"},"nodes":[{"id":"C_first","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null}]}}}}}
                ,
                .continuations => |pages| continuation: {
                    try std.testing.expectEqualStrings("PR_x", pages[0].target.root.pull_id);
                    try std.testing.expectEqualStrings("opaque", pages[0].cursor);
                    break :continuation
                    \\{"data":{"page0":{"__typename":"PullRequest","id":"PR_x","comments":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"C_second","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null}]}}}}
                    ;
                },
                .reaction_first => |targets| {
                    try std.testing.expectEqualStrings("C_first", targets[1].conversation);
                    try std.testing.expectEqualStrings("C_second", targets[2].conversation);
                    return null;
                },
            };
            return try std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{ .allocate = .alloc_always });
        }
    };
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{ .allocator = allocator };
    var schedule: Schedule = .{};
    const poll = (try collect(allocator, .{ .owner = "o", .repo = "r", .number = 1 }, 1, &schedule, &fixture)).?;
    defer poll.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), fixture.step);
    const samples = poll.samples();
    try std.testing.expect(samples[1].coverage == .unavailable);
    try std.testing.expect(samples[3].coverage == .complete);
    try std.testing.expectEqualStrings("C_second", samples[3].records[1].conversation.id.bytes());
    try std.testing.expect(samples[5].coverage == .unavailable);
}

test "PRW-3 continued thread pages contribute their own inline comment scopes" {
    const Fixture = struct {
        allocator: std.mem.Allocator = std.testing.allocator,

        pub fn read(self: *@This(), request: requests.Request) !?std.json.Parsed(std.json.Value) {
            const raw = switch (request) {
                .discussion =>
                \\{"data":{"repository":{"pullRequest":{"__typename":"PullRequest","id":"PR","reviewThreads":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"threads"},"nodes":[{"__typename":"PullRequestReviewThread","id":"first","isResolved":false,"isOutdated":false,"resolvedBy":null}]}}}}}
                ,
                .continuations => |pages| continuation: {
                    try std.testing.expectEqual(.threads, pages[0].target.root.connection);
                    try std.testing.expectEqualStrings("threads", pages[0].cursor);
                    break :continuation
                    \\{"data":{"page0":{"__typename":"PullRequest","id":"PR","reviewThreads":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"__typename":"PullRequestReviewThread","id":"second","isResolved":false,"isOutdated":false,"resolvedBy":null,"comments":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"reply","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null,"replyTo":{"id":"parent"},"pullRequestReview":{"id":"review"}}]}}]}}}}
                    ;
                },
                .reaction_first => |targets| {
                    try std.testing.expectEqualStrings("reply", targets[1].inline_comment);
                    return null;
                },
            };
            return try std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{ .allocate = .alloc_always });
        }
    };
    const allocator = std.testing.allocator;
    var fixture: Fixture = .{};
    var schedule: Schedule = .{};
    const poll = (try collect(allocator, .{ .owner = "o", .repo = "r", .number = 1 }, 1, &schedule, &fixture)).?;
    defer poll.deinit(allocator);
    const found = for (poll.samples()) |reading| {
        if (reading.scope == .inline_comment and std.mem.eql(u8, "second", reading.scope.inline_comment.bytes())) break reading;
    } else return error.MissingContinuedThread;
    try std.testing.expectEqual(.complete, found.coverage);
    try std.testing.expectEqualStrings("parent", found.records[0].inline_comment.reply_to.?.bytes());
}

test "PRW-3 reaction batching stays within the request cap and revisits deferred parents" {
    const Fixture = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        count: usize,
        calls: usize = 0,
        parents: usize = 0,
        reaction_grants: usize = max_requests,

        const Comment = struct { id: []const u8, createdAt: []const u8 = "2025-01-01T00:00:00Z", lastEditedAt: ?[]const u8 = null, author: ?[]const u8 = null };
        const PageInfo = struct { hasNextPage: bool, endCursor: ?[]const u8 = null };
        const Pull = struct {
            __typename: []const u8 = "PullRequest",
            id: []const u8 = "PR",
            comments: struct { totalCount: usize, pageInfo: PageInfo, nodes: []const Comment },
        };
        const Target = struct {
            __typename: []const u8,
            id: []const u8,
            reactions: struct { totalCount: usize = 0, pageInfo: PageInfo = .{ .hasNextPage = false }, nodes: []const Comment = &.{} } = .{},
        };

        pub fn read(self: *@This(), request: requests.Request) !?std.json.Parsed(std.json.Value) {
            self.calls += 1;
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const wire = switch (request) {
                .discussion => try std.json.Stringify.valueAlloc(a, .{ .data = .{ .repository = .{ .pullRequest = try self.pullPage(a, 0) } } }, .{}),
                .continuations => |pages| continuation: {
                    try std.testing.expectEqual(.conversation, pages[0].target.root.connection);
                    try std.testing.expectEqualStrings("next", pages[0].cursor);
                    break :continuation try std.json.Stringify.valueAlloc(a, .{ .data = .{ .page0 = try self.pullPage(a, 50) } }, .{});
                },
                .reaction_first => |targets| reaction: {
                    if (self.reaction_grants == 0) return null;
                    self.reaction_grants -= 1;
                    const nodes = try a.alloc(Target, targets.len);
                    for (targets, nodes) |target, *node| node.* = switch (target) {
                        .pull => |id| .{ .__typename = "PullRequest", .id = id },
                        .conversation => |id| .{ .__typename = "IssueComment", .id = id },
                        else => return error.UnexpectedTarget,
                    };
                    self.parents += targets.len;
                    break :reaction try std.json.Stringify.valueAlloc(a, .{ .data = .{ .nodes = nodes } }, .{});
                },
            };
            return try std.json.parseFromSlice(std.json.Value, self.allocator, wire, .{ .allocate = .alloc_always });
        }

        fn pullPage(self: *@This(), a: std.mem.Allocator, offset: usize) !Pull {
            const len = @min(50, self.count - offset);
            const rows = try a.alloc(Comment, len);
            for (rows, offset..) |*row, index| row.* = .{ .id = try std.fmt.allocPrint(a, "comment-{d}", .{index}) };
            const more = offset + len < self.count;
            return .{ .comments = .{ .totalCount = self.count, .pageInfo = .{ .hasNextPage = more, .endCursor = if (more) "next" else null }, .nodes = rows } };
        }
    };
    const allocator = std.testing.allocator;
    const pull: requests.Pull = .{ .owner = "o", .repo = "r", .number = 1 };
    for ([_]usize{ 20, 100 }, [_]usize{ 3, 8 }) |count, calls| {
        var fixture: Fixture = .{ .count = count };
        var schedule: Schedule = .{};
        const poll = (try collect(allocator, pull, 1, &schedule, &fixture)).?;
        defer poll.deinit(allocator);
        var complete: usize = 0;
        for (poll.samples()) |reading| {
            if (reading.scope == .reaction and reading.coverage == .complete) complete += 1;
        }
        try std.testing.expectEqual(count + 1, fixture.parents);
        try std.testing.expectEqual(count + 1, complete);
        try std.testing.expectEqual(calls, fixture.calls);
    }
    var seen: [100]bool = @splat(false);
    var schedule: Schedule = .{};
    for (0..6) |_| {
        var fixture: Fixture = .{ .count = seen.len, .reaction_grants = 1 };
        const poll = (try collect(allocator, pull, 1, &schedule, &fixture)).?;
        defer poll.deinit(allocator);
        try std.testing.expectEqual(@as(usize, requests.max_batch), fixture.parents);
        for (poll.samples()) |reading| {
            if (reading.scope != .reaction or reading.scope.reaction != .conversation or reading.coverage != .complete) continue;
            const index = try std.fmt.parseInt(usize, reading.scope.reaction.conversation.bytes()["comment-".len..], 10);
            seen[index] = true;
        }
    }
    for (seen) |covered| try std.testing.expect(covered);
}
