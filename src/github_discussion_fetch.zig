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

    /// Borrowed until deinit.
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

const Response = std.json.Parsed(std.json.Value);
const page_rows = 50;
const PageRows = struct {
    bytes: [page_rows * @sizeOf(compare.Record)]u8 align(@alignOf(compare.Record)),

    fn forType(self: *PageRows, comptime Row: type) *[page_rows]Row {
        return @ptrCast(&self.bytes);
    }
};
const Workspace = struct { roots: Wave, nested: Wave, rows: PageRows };

/// The caller owns the returned poll and releases its three bounded slabs with
/// deinit. A null root yields no poll. Slab allocation failure aborts collection.
pub fn collect(allocator: std.mem.Allocator, pull: requests.Pull, visibility: u64, schedule: *Schedule, reader: anytype) !?Poll {
    var limit: usize = max_requests;
    var root = (try read(reader, &limit, .{ .discussion = pull })) orelse return null;
    defer root.deinit();
    const raw_id = discussion.pullId(root.value, &root_path) orelse return null;
    const workspace = try allocator.create(Workspace);
    defer allocator.destroy(workspace);
    const records = try allocator.alloc(compare.Record, max_records);
    errdefer allocator.free(records);
    const scopes = try allocator.alloc(compare.Sample, max_scopes);
    errdefer allocator.free(scopes);
    const id_storage = try allocator.alloc(u8, max_id_bytes);
    errdefer allocator.free(id_storage);
    var poll: Poll = .{ .records = records, .scopes = scopes, .ids = .{ .buffer = id_storage } };
    const id = poll.ids.copy(raw_id) catch unreachable;
    poll.add(compare.Sample.fromDecision(id, visibility, discussion.decision(root.value, &root_path), &records[0]));

    // Keep one request for the pull's first reaction page and its first batch of parents.
    limit -= 1;
    var reads_available = true;
    {
        const roots = &workspace.roots;
        roots.init(&workspace.rows);
        defer roots.deinit();
        const scopes_to_read = [_]compare.Scope{ .{ .review_request = id }, .{ .review = id }, .{ .conversation = id }, .{ .thread = id } };
        for (0..scopes_to_read.len) |ordinal| {
            roots.first(&poll, scopes_to_read[(schedule.root + ordinal) % scopes_to_read.len], visibility, root.value, &root_path);
        }
        var thread_pages: ThreadPages = .{};
        reads_available = try roots.drain(&poll, reader, &limit, &thread_pages);
        if (limit == 0) schedule.root = (schedule.root + 1) % scopes_to_read.len;
        const threads = for (poll.samples()) |reading| {
            if (reading.scope == .thread) break reading.records;
        } else &.{};
        if (threads.len != 0) {
            const inline_pages = &workspace.nested;
            inline_pages.init(&workspace.rows);
            defer inline_pages.deinit();
            const start = schedule.inline_start % threads.len;
            for (0..threads.len) |ordinal| {
                const thread = threads[(start + ordinal) % threads.len].thread.id;
                if (inlineConnection(inline_pages, &poll, root.value, &root_path, thread, visibility)) continue;
                for (thread_pages.items[0..thread_pages.len]) |page| {
                    if (inlineConnection(inline_pages, &poll, page.value, &.{.{ .field = @tagName(page.alias) }}, thread, visibility)) break;
                }
            }
            if (!try inline_pages.drain(&poll, reader, &limit, null)) reads_available = false;
            if (limit == 0) schedule.inline_start = (start + 1) % threads.len;
        }
    }
    limit += 1;
    try reactions(&poll, id, visibility, reader, &limit, &schedule.reaction_start, reads_available, workspace);
    return poll;
}

const ThreadPages = struct {
    items: [max_pages - 1]struct { value: std.json.Value, alias: requests.Alias } = undefined,
    len: usize = 0,
};

noinline fn inlineConnection(wave: *Wave, poll: *Poll, value: std.json.Value, owner: []const discussion.Segment, thread: discussion.ThreadId, visibility: u64) bool {
    // GraphQL errors address wire indices, which can differ from compacted row indices.
    var path: [root_path.len + 3]discussion.Segment = undefined;
    @memcpy(path[0..owner.len], owner);
    path[owner.len] = .{ .field = "reviewThreads" };
    path[owner.len + 1] = .{ .field = "nodes" };
    for (0..50) |index| {
        path[owner.len + 2] = .{ .index = index };
        const wire = path[0 .. owner.len + 3];
        const found = discussion.threadId(value, wire) orelse continue;
        if (!discussion.equal(thread, found)) continue;
        wave.first(poll, .{ .inline_comment = thread }, visibility, value, wire);
        return true;
    }
    return false;
}

fn read(reader: anytype, limit: *usize, request: requests.Request) !?Response {
    if (limit.* == 0) return null;
    limit.* -= 1;
    return reader.read(request);
}

const Chain = struct {
    sample_index: usize,
    traversal: compare.Read = .{},
    cursor: ?[]const u8 = null,
    pages: usize = 0,

    fn next(self: *const Chain, scope: compare.Scope) ?requests.Continuation {
        if (!self.traversal.canContinue() or self.pages == max_pages) return null;
        return .{ .cursor = self.cursor orelse return null, .target = switch (scope) {
            .review_request => |id| .{ .root = .{ .pull_id = id.bytes(), .connection = .review_requests } },
            .review => |id| .{ .root = .{ .pull_id = id.bytes(), .connection = .reviews } },
            .thread => |id| .{ .root = .{ .pull_id = id.bytes(), .connection = .threads } },
            .conversation => |id| .{ .root = .{ .pull_id = id.bytes(), .connection = .conversation } },
            .inline_comment => |id| .{ .thread = id.bytes() },
            .reaction => |target| .{ .reactions = requestTarget(target) },
            .decision => unreachable,
        } };
    }

    fn append(self: *Chain, poll: *Poll, scratch: *PageRows, value: std.json.Value, path: []const discussion.Segment) void {
        switch (poll.scopes[self.sample_index].scope) {
            .decision => unreachable,
            inline else => |_, tag| self.appendTyped(@field(Tag, @tagName(tag)), poll, scratch, value, path),
        }
        self.pages += 1;
    }

    noinline fn appendTyped(self: *Chain, comptime tag: Tag, poll: *Poll, scratch: *PageRows, value: std.json.Value, path: []const discussion.Segment) void {
        const current = poll.scopes[self.sample_index];
        const offset = current.records.len;
        const Row = @FieldType(compare.Record, @tagName(tag));
        const rows = scratch.forType(Row);
        const page = discussion.page(Row, value, path, offset, rows);
        const start = (@intFromPtr(current.records.ptr) - @intFromPtr(poll.records.ptr)) / @sizeOf(compare.Record);
        const end = start + offset;
        const tail = poll.used - end;
        // Open space for this page in the packed slab. Read retains the owner's
        // contiguous prefix and downgrades coverage if records or ID bytes run out.
        const room = @min(page.len, poll.records.len - poll.used);
        if (room != 0) std.mem.copyBackwards(compare.Record, poll.records[end + room ..][0..tail], poll.records[end..][0..tail]);
        const sample = self.traversal.append(tag, page, current, poll.records[start .. end + room], offset, self.cursor, rows[0..page.len], &poll.ids);
        self.cursor = page.next_cursor;

        const added = sample.records.len - offset;
        if (added != room) std.mem.copyForwards(compare.Record, poll.records[end + added ..][0..tail], poll.records[end + room ..][0..tail]);
        poll.scopes[self.sample_index] = sample;
        if (added == 0) return;
        poll.used += added;
        var position = end + added;
        for (poll.scopes[self.sample_index + 1 .. poll.len]) |*scope| {
            scope.records = poll.records[position..][0..scope.records.len];
            position += scope.records.len;
        }
    }
};

const Wave = struct {
    chains: [max_scopes]Chain = undefined,
    len: usize = 0,
    // Borrow next cursors and continued thread paths from these parsed responses.
    // One response per spent request, released at the end of this traversal phase.
    responses: [max_requests - 1]Response = undefined,
    response_count: usize = 0,
    scratch: *PageRows,

    fn init(self: *Wave, scratch: *PageRows) void {
        self.len = 0;
        self.response_count = 0;
        self.scratch = scratch;
    }

    fn deinit(self: *Wave) void {
        for (self.responses[0..self.response_count]) |*response| response.deinit();
    }

    noinline fn first(self: *Wave, poll: *Poll, scope: compare.Scope, visibility: u64, value: std.json.Value, path: []const discussion.Segment) void {
        // With no sample slot, omit the owner. The owner ID is already in the
        // poll slab, so ID exhaustion during a page still leaves a sample.
        if (poll.len == poll.scopes.len) return;
        var chain: Chain = .{ .sample_index = poll.len };
        poll.add(.{ .scope = scope, .visibility = visibility, .coverage = .unavailable, .records = poll.records[poll.used..][0..0] });
        chain.append(poll, self.scratch, value, path);
        if (chain.next(poll.scopes[chain.sample_index].scope) == null) return;
        self.chains[self.len] = chain;
        self.len += 1;
    }

    // Select one pending cursor per owner before consuming any response. Round
    // robin puts unserved owners ahead of the just-advanced aliases next time.
    noinline fn drain(self: *Wave, poll: *Poll, reader: anytype, limit: *usize, threads: ?*ThreadPages) !bool {
        var start: usize = 0;
        while (limit.* != 0 and self.len != 0) {
            var pages: [requests.max_batch]requests.Continuation = undefined;
            var aliases: [requests.max_batch]*Chain = undefined;
            var count: usize = 0;
            for (0..self.len) |_| {
                const chain = &self.chains[start];
                start = (start + 1) % self.len;
                const page = chain.next(poll.scopes[chain.sample_index].scope) orelse continue;
                pages[count] = page;
                aliases[count] = chain;
                count += 1;
                if (count == pages.len) break;
            }
            if (count == 0) break;
            const response = (try read(reader, limit, .{ .continuations = pages[0..count] })) orelse return false;
            self.responses[self.response_count] = response;
            self.response_count += 1;
            for (aliases[0..count], 0..) |chain, index| {
                const alias = requests.Alias.at(index).?;
                const prior = poll.scopes[chain.sample_index].records.len;
                chain.append(poll, self.scratch, response.value, &.{.{ .field = @tagName(alias) }});
                if (threads) |saved| {
                    if (poll.scopes[chain.sample_index].scope == .thread and poll.scopes[chain.sample_index].records.len > prior) {
                        saved.items[saved.len] = .{ .value = response.value, .alias = alias };
                        saved.len += 1;
                    }
                }
            }
        }
        return true;
    }
};

fn requestTarget(target: discussion.ReactionTarget) requests.ReactionTarget {
    return switch (target) {
        inline else => |id, tag| @unionInit(requests.ReactionTarget, @tagName(tag), id.bytes()),
    };
}

fn reactionParent(record: compare.Record) ?discussion.ReactionTarget {
    return switch (record) {
        .review => |row| .{ .review = row.id },
        .conversation => |row| .{ .conversation = row.id },
        .inline_comment => |row| .{ .inline_comment = row.id },
        else => null,
    };
}

noinline fn reactions(poll: *Poll, pull: discussion.PullId, visibility: u64, reader: anytype, limit: *usize, cursor: *usize, discussion_reads_available: bool, workspace: *Workspace) !void {
    const source = poll.records[0..poll.used];
    const start = if (source.len == 0) 0 else cursor.* % source.len;
    var visited: usize = 0;
    var include_pull = true;
    var reads_available = discussion_reads_available;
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
            targets[len] = reactionParent(source[(start + visited) % source.len]) orelse continue;
            len += 1;
        }
        if (len == 0) break;
        for (targets[0..len], serialized[0..len]) |target, *wire| wire.* = requestTarget(target);
        var response = (try read(reader, limit, .{ .reaction_first = serialized[0..len] })) orelse {
            for (targets[0..len]) |target| {
                if (poll.len == poll.scopes.len) break;
                poll.add(.{ .scope = .{ .reaction = target }, .visibility = visibility, .coverage = .unavailable });
            }
            visited = before_batch;
            reads_available = false;
            break;
        };
        defer response.deinit();
        const wave = &workspace.nested;
        wave.init(&workspace.rows);
        defer wave.deinit();
        for (targets[0..len], 0..) |target, index| {
            wave.first(poll, .{ .reaction = target }, visibility, response.value, &.{ .{ .field = "nodes" }, .{ .index = index } });
        }
        if (!try wave.drain(poll, reader, limit, null)) {
            reads_available = false;
            break;
        }
    }
    cursor.* = if (visited == source.len) 0 else (start + visited) % source.len;
    // Only the poll's own cap proves intentional rotation. A failed read or a
    // full sample slab leaves all remaining parents omitted.
    if (reads_available and limit.* == 0) {
        while (visited < source.len and poll.len < poll.scopes.len) : (visited += 1) {
            const target = reactionParent(source[(start + visited) % source.len]) orelse continue;
            poll.add(.{ .scope = .{ .reaction = target }, .visibility = visibility, .coverage = .deferred });
        }
    }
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

test "PRW-3 a failed root alias preserves its prefix and the sibling thread's typed inline pages" {
    const Fixture = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        continuations: usize = 0,

        pub fn read(self: *@This(), request: requests.Request) !?std.json.Parsed(std.json.Value) {
            const raw = switch (request) {
                .discussion =>
                \\{"data":{"repository":{"pullRequest":{"__typename":"PullRequest","id":"PR","comments":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"conversation-cursor"},"nodes":[{"id":"conversation","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null}]},"reviewThreads":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"threads-cursor"},"nodes":[{"__typename":"PullRequestReviewThread","id":"first","isResolved":false,"isOutdated":false,"resolvedBy":null,"comments":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"first-cursor"},"nodes":[{"id":"first-initial","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null,"replyTo":{"id":"parent"},"pullRequestReview":{"id":"review"}}]}}]}}}}}
                ,
                .continuations => |pages| continuation: {
                    try std.testing.expectEqual(@as(usize, 2), pages.len);
                    self.continuations += 1;
                    if (self.continuations == 1) {
                        try std.testing.expectEqual(.conversation, pages[0].target.root.connection);
                        try std.testing.expectEqual(.threads, pages[1].target.root.connection);
                        try std.testing.expectEqualStrings("conversation-cursor", pages[0].cursor);
                        try std.testing.expectEqualStrings("threads-cursor", pages[1].cursor);
                        break :continuation
                        \\{"data":{"page0":null,"page1":{"__typename":"PullRequest","id":"PR","reviewThreads":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"__typename":"PullRequestReviewThread","id":"second","isResolved":false,"isOutdated":false,"resolvedBy":null,"comments":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"second-cursor"},"nodes":[{"id":"second-initial","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null,"replyTo":{"id":"parent"},"pullRequestReview":{"id":"review"}}]}}]}}},"errors":[{"path":["page0","comments"],"message":"fixture"}]}
                        ;
                    }
                    try std.testing.expectEqualStrings("first", pages[0].target.thread);
                    try std.testing.expectEqualStrings("second", pages[1].target.thread);
                    try std.testing.expectEqualStrings("first-cursor", pages[0].cursor);
                    try std.testing.expectEqualStrings("second-cursor", pages[1].cursor);
                    break :continuation
                    \\{"data":{"page0":{"__typename":"PullRequestReviewThread","id":"first","comments":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"first-continued","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null,"replyTo":{"id":"parent"},"pullRequestReview":{"id":"review"}}]}},"page1":{"__typename":"PullRequestReviewThread","id":"second","comments":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"second-continued","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null,"replyTo":{"id":"parent"},"pullRequestReview":{"id":"review"}}]}}}}
                    ;
                },
                .reaction_first => |targets| {
                    try std.testing.expectEqual(@as(usize, 6), targets.len);
                    try std.testing.expectEqualStrings("second-continued", targets[5].inline_comment);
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
    try std.testing.expectEqual(@as(usize, 2), fixture.continuations);
    var inline_count: usize = 0;
    for (poll.samples()) |sample| switch (sample.scope) {
        .conversation => {
            try std.testing.expectEqual(.partial, sample.coverage);
            try std.testing.expectEqual(@as(usize, 1), sample.records.len);
            try std.testing.expectEqualStrings("conversation", sample.records[0].conversation.id.bytes());
        },
        .thread => try std.testing.expectEqual(.complete, sample.coverage),
        .inline_comment => |thread_id| {
            try std.testing.expectEqual(.complete, sample.coverage);
            try std.testing.expectEqual(@as(usize, 2), sample.records.len);
            for (sample.records) |record| try std.testing.expectEqualStrings(thread_id.bytes(), record.inline_comment.thread.bytes());
            try std.testing.expectEqualStrings("parent", sample.records[1].inline_comment.reply_to.?.bytes());
            inline_count += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), inline_count);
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
                    const offset: usize = if (std.mem.eql(u8, "next", pages[0].cursor)) 50 else 100;
                    if (offset == 100) try std.testing.expectEqualStrings("last", pages[0].cursor);
                    break :continuation try std.json.Stringify.valueAlloc(a, .{ .data = .{ .page0 = try self.pullPage(a, offset) } }, .{});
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
            return .{ .comments = .{ .totalCount = self.count, .pageInfo = .{ .hasNextPage = more, .endCursor = if (!more) null else if (offset == 0) "next" else "last" }, .nodes = rows } };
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
    var capped: Fixture = .{ .count = 120 };
    var schedule: Schedule = .{};
    const capped_poll = (try collect(allocator, pull, 1, &schedule, &capped)).?;
    defer capped_poll.deinit(allocator);
    try std.testing.expectEqual(@as(usize, max_requests), capped.calls);
    try std.testing.expectEqual(@as(usize, 100), capped.parents);
    var deferred: usize = 0;
    for (capped_poll.samples()) |sample| {
        if (sample.coverage != .deferred) continue;
        try std.testing.expectEqual(@as(usize, 0), sample.records.len);
        const id = sample.scope.reaction.conversation.bytes();
        try std.testing.expectEqual(99 + deferred, try std.fmt.parseInt(usize, id["comment-".len..], 10));
        deferred += 1;
    }
    try std.testing.expectEqual(@as(usize, 21), deferred);
    var rotated: Fixture = .{ .count = 120 };
    const next = (try collect(allocator, pull, 1, &schedule, &rotated)).?;
    defer next.deinit(allocator);
    const first_child = for (next.samples()) |sample| {
        if (sample.scope == .reaction and sample.scope.reaction == .conversation) break sample;
    } else return error.MissingRotatedReaction;
    try std.testing.expectEqual(.complete, first_child.coverage);
    try std.testing.expectEqualStrings("comment-99", first_child.scope.reaction.conversation.bytes());
    schedule = .{};
    var seen: [100]bool = @splat(false);
    for (0..6) |_| {
        var fixture: Fixture = .{ .count = seen.len, .reaction_grants = 1 };
        const poll = (try collect(allocator, pull, 1, &schedule, &fixture)).?;
        defer poll.deinit(allocator);
        try std.testing.expectEqual(@as(usize, requests.max_batch), fixture.parents);
        for (poll.samples()) |reading| {
            try std.testing.expect(reading.coverage != .deferred);
            if (reading.scope != .reaction or reading.scope.reaction != .conversation or reading.coverage != .complete) continue;
            const index = try std.fmt.parseInt(usize, reading.scope.reaction.conversation.bytes()["comment-".len..], 10);
            seen[index] = true;
        }
    }
    for (seen) |covered| try std.testing.expect(covered);
}

test "PRW-3 reaction aliases complete only the matching typed owner chain" {
    const Fixture = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        requests_seen: usize = 0,

        pub fn read(self: *@This(), request: requests.Request) !?std.json.Parsed(std.json.Value) {
            self.requests_seen += 1;
            const raw = switch (request) {
                .discussion =>
                \\{"data":{"repository":{"pullRequest":{"__typename":"PullRequest","id":"PR","comments":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"comment","createdAt":"2025-01-01T00:00:00Z","lastEditedAt":null,"author":null}]}}}}}
                ,
                .reaction_first => |targets| first: {
                    try std.testing.expectEqual(@as(usize, 2), targets.len);
                    try std.testing.expectEqualStrings("PR", targets[0].pull);
                    try std.testing.expectEqualStrings("comment", targets[1].conversation);
                    break :first
                    \\{"data":{"nodes":[
                    \\{"__typename":"PullRequest","id":"PR","reactions":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"pull-after"},"nodes":[{"id":"pull-first","content":"HEART","user":null}]}},
                    \\{"__typename":"IssueComment","id":"comment","reactions":{"totalCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"comment-after"},"nodes":[{"id":"comment-first","content":"HEART","user":null}]}}]}}
                    ;
                },
                .continuations => |pages| continuation: {
                    try std.testing.expectEqual(@as(usize, 2), pages.len);
                    try std.testing.expectEqualStrings("PR", pages[0].target.reactions.pull);
                    try std.testing.expectEqualStrings("pull-after", pages[0].cursor);
                    try std.testing.expectEqualStrings("comment", pages[1].target.reactions.conversation);
                    try std.testing.expectEqualStrings("comment-after", pages[1].cursor);
                    break :continuation
                    \\{"data":{
                    \\"page0":{"__typename":"PullRequest","id":"PR","reactions":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"pull-last","content":"HEART","user":null}]}},
                    \\"page1":{"__typename":"PullRequestReviewComment","id":"comment","reactions":{"totalCount":2,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"wrong-type","content":"HEART","user":null}]}}}}
                    ;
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
    try std.testing.expectEqual(@as(usize, 3), fixture.requests_seen);
    const pull_reactions, const comment_reactions = poll.samples()[5..7].*;
    try std.testing.expectEqual(.complete, pull_reactions.coverage);
    try std.testing.expectEqual(@as(usize, 2), pull_reactions.records.len);
    try std.testing.expectEqualStrings("pull-last", pull_reactions.records[1].reaction.id.bytes());
    try std.testing.expectEqual(.partial, comment_reactions.coverage);
    try std.testing.expectEqual(@as(usize, 1), comment_reactions.records.len);
    try std.testing.expectEqualStrings("comment-first", comment_reactions.records[0].reaction.id.bytes());
}
