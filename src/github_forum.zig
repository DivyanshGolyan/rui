const std = @import("std");
const Target = @import("github_target.zig").Target;
const Observation = @import("github_sample.zig").Observation;
const watch = @import("github_pr_watch.zig");
const graphql = @import("github_pages.zig").graphql;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const invalid = error.InvalidResponse;
const gap = error.IncompleteObservation;

fn parse(comptime T: type, a: Allocator, value: Value) !T {
    return std.json.parseFromValueLeaky(T, a, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
}

fn payload(a: Allocator, data: anytype) !Value {
    return std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, data, .{}), .{});
}

const Root = struct {
    id: Text,
    number: u31,
    url: Text,

    fn validate(self: Root, a: Allocator, target: Target) !void {
        const url = try std.fmt.allocPrint(a, "https://github.com/{s}/{s}/discussions/{d}", .{ target.owner, target.repo, target.subject.discussion });
        if (self.number != target.subject.discussion or self.id.len == 0 or !std.ascii.eqlIgnoreCase(self.url, url)) return invalid;
    }
};

fn discussion(a: Allocator, response: Value) !Value {
    const Envelope = struct { data: struct { repository: struct { discussion: Value } } };
    return (try parse(Envelope, a, response)).data.repository.discussion;
}

pub fn observe(a: Allocator, client: anytype, target: Target) ![]const Observation {
    const raw = try discussion(a, try graphql(a, client, .{ .forum = .{ .state = .{ .owner = target.owner, .repo = target.repo, .number = target.subject.discussion } } }));
    const root = try parse(Root, a, raw);
    try root.validate(a, target);
    const State = struct { title: Text, body: Text, locked: bool, closed: bool, category: struct { name: Text }, answer: ?struct { url: Text } };
    const state = try parse(State, a, raw);
    const item = .{ .number = root.number, .html_url = root.url, .title = state.title, .body = state.body, .category = state.category, .locked = state.locked, .state = @as(Text, if (state.closed) "closed" else "open"), .answer_html_url = if (state.answer) |answer| answer.url else null };
    const rows = try a.alloc(Observation, 5);
    const event = try payload(a, .{ .event = "discussion", .action = "edited", .discussion = item });
    const fields = event.object.get("discussion").?.object;
    const Change = struct { identity: Text, action: Text, comparison: Value };
    const changes = [_]Change{
        .{ .identity = "content", .action = "edited", .comparison = try payload(a, .{ .title = state.title, .body = state.body }) },
        .{ .identity = "category", .action = "category_changed", .comparison = fields.get("category").? },
        .{ .identity = "lock", .action = if (state.locked) "locked" else "unlocked", .comparison = fields.get("locked").? },
        .{ .identity = "answer", .action = if (state.answer != null) "answered" else "unanswered", .comparison = try payload(a, .{ .answer = state.answer }) },
        .{ .identity = "state", .action = "closed", .comparison = fields.get("state").? },
    };
    for (rows, changes) |*row, change| {
        row.* = .{ .identity = change.identity, .payload = event, .comparison = change.comparison, .on_change = change.action };
    }
    if (state.closed) {
        rows[rows.len - 1].terminal = true;
        rows[rows.len - 1].payload = try payload(a, .{ .event = "discussion", .action = "closed", .discussion = item });
    }
    return rows;
}

const Page = struct {
    totalCount: usize,
    pageInfo: struct { hasNextPage: bool, endCursor: ?Text },
    nodes: []const Value,
};

const Cursor = struct {
    after: ?Text = null,
    count: usize = 0,
    total: ?usize = null,
    pages: usize = 0,

    fn advance(self: *Cursor, a: Allocator, page: Page) !bool {
        self.pages += 1;
        if (page.nodes.len > watch.observation_page_size) return invalid;
        if (self.total) |total| if (total != page.totalCount) return gap;
        self.total = page.totalCount;
        self.count += page.nodes.len;
        if (!page.pageInfo.hasNextPage) {
            if (self.count != page.totalCount) return gap;
            return false;
        }
        if (page.nodes.len == 0 or self.count >= page.totalCount or self.pages >= watch.observation_page_limit) return gap;
        const next = page.pageInfo.endCursor orelse return gap;
        if (next.len == 0 or next.len > 1024 or std.mem.eql(u8, self.after orelse "", next)) return gap;
        self.after = try a.dupe(u8, next);
        return true;
    }
};

const Comment = struct {
    id: Text,
    databaseId: u64,
    url: Text,
    author: ?struct { login: Text },
    body: Text,

    fn emit(self: Comment, a: Allocator, root: Root, parent: ?u64, sink: anytype) !void {
        if (self.id.len == 0 or self.databaseId == 0) return invalid;
        const expected = try std.fmt.allocPrint(a, "{s}#discussioncomment-{d}", .{ root.url, self.databaseId });
        if (!std.ascii.eqlIgnoreCase(expected, self.url)) return invalid;
        const item = .{ .id = self.databaseId, .html_url = self.url, .user = self.author, .body = self.body, .parent_id = parent };
        try sink.append(.{ .identity = try std.fmt.allocPrint(a, "discussion_comment/{d}", .{self.databaseId}), .payload = try payload(a, .{ .event = "discussion_comment", .action = "created", .comment = item }), .comparison = .{ .string = self.body }, .on_change = "edited", .on_missing = "deleted" });
    }
};

const Limit = struct {
    remaining: usize = watch.observation_page_limit * watch.observation_page_size,
    fn take(self: *Limit, n: usize) !void {
        if (n > self.remaining) return gap;
        self.remaining -= n;
    }
};

fn replies(a: Allocator, client: anytype, root: Root, parent: Comment, first: Page, sink: anytype, limit: *Limit) !void {
    const Continuation = struct { data: struct { node: struct { id: Text, databaseId: u64, discussion: struct { id: Text }, replies: Page } } };
    var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer memory.deinit();
    var cursor: Cursor = .{};
    var page = first;
    while (true) {
        const window = memory.allocator();
        try limit.take(page.nodes.len);
        for (page.nodes) |raw| {
            const reply = try parse(struct { replyTo: struct { databaseId: u64 } }, window, raw);
            if (reply.replyTo.databaseId != parent.databaseId) return invalid;
            try (try parse(Comment, window, raw)).emit(window, root, parent.databaseId, sink);
        }
        if (!try cursor.advance(a, page)) return;
        _ = memory.reset(.retain_capacity);
        const result = try graphql(window, client, .{ .forum = .{ .replies = .{ .id = parent.id, .after = cursor.after.? } } });
        const node = (try parse(Continuation, window, result)).data.node;
        if (!std.mem.eql(u8, node.id, parent.id) or node.databaseId != parent.databaseId or !std.mem.eql(u8, node.discussion.id, root.id)) return invalid;
        page = node.replies;
    }
}

pub fn comments(a: Allocator, client: anytype, target: Target, sink: anytype) !void {
    var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer memory.deinit();
    var cursor: Cursor = .{};
    var limit: Limit = .{};
    var identity: ?Text = null;
    while (true) {
        const window = memory.allocator();
        const raw = try discussion(window, try graphql(window, client, .{ .forum = .{ .comments = .{ .discussion = .{ .owner = target.owner, .repo = target.repo, .number = target.subject.discussion }, .after = cursor.after } } }));
        const root = try parse(Root, window, raw);
        try root.validate(window, target);
        if (identity == null) identity = try a.dupe(u8, root.id);
        if (!std.mem.eql(u8, identity.?, root.id)) return gap;
        const page = (try parse(struct { comments: Page }, window, raw)).comments;
        try limit.take(page.nodes.len);
        for (page.nodes) |node| {
            const item = try parse(Comment, window, node);
            try item.emit(window, root, null, sink);
            const children = (try parse(struct { replies: Page }, window, node)).replies;
            if (children.totalCount != 0 or children.nodes.len != 0 or children.pageInfo.hasNextPage) try replies(window, client, root, item, children, sink, &limit);
        }
        if (!try cursor.advance(a, page)) return;
        _ = memory.reset(.retain_capacity);
    }
}

const Fixture = struct {
    const transport = @import("github_transport.zig");
    const selector = @import("github_selector.zig");
    const sample = @import("github_sample.zig");
    const url = "https://github.com/rockorager/libvaxis/discussions/475";
    const target = @import("github_target.zig").parse(url) catch unreachable;
    state: Text = "",
    first: Text = "",
    next: Text = "",
    children: Text = "",

    pub fn graphql(self: Fixture, a: Allocator, request: transport.GraphqlRequest) !transport.Response {
        const response = switch (request.forum) {
            .state => self.state,
            .comments => |page| if (page.after) |after| blk: {
                try std.testing.expectEqualStrings("page2", after);
                break :blk self.next;
            } else self.first,
            .replies => |page| blk: {
                try std.testing.expectEqualStrings("C1", page.id);
                try std.testing.expectEqualStrings("reply2", page.after);
                break :blk self.children;
            },
        };
        return .{ .status = 200, .body = try a.dupe(u8, response) };
    }

    fn subscription(a: Allocator, args: Text) !selector.Subscription {
        return (try selector.parse(a, try std.json.parseFromSliceLeaky(Value, a, args, .{}), .discussion)).ok;
    }

    fn snapshot(a: Allocator, changed: bool, closed: bool) ![]const Observation {
        const data = try std.json.Stringify.valueAlloc(a, .{ .data = .{ .repository = .{ .discussion = .{ .number = 475, .id = "D", .url = url, .locked = changed, .closed = closed, .title = "Question", .body = @as(Text, if (changed) "new" else "old"), .category = .{ .name = @as(Text, if (changed) "Help" else "General") }, .answer = if (changed) .{ .url = url ++ "#discussioncomment-1" } else null } } } }, .{});
        return observe(a, Fixture{ .state = data }, target);
    }
};

test "GitHub Discussion state tracks independent edits, lock, category and answer, with terminal precedence" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const sub = try Fixture.subscription(a, "{}");
    const original = try Fixture.snapshot(a, false, false);
    const changed = try Fixture.snapshot(a, true, false);
    const compare = Fixture.sample.compare;
    try std.testing.expect(!(try compare(a, sub, null, original)).active);
    const saved = try std.json.Stringify.valueAlloc(a, original, .{});
    const restored = try std.json.parseFromSliceLeaky([]const Observation, a, saved, .{});
    try std.testing.expect(!(try compare(a, sub, restored, original)).active);
    const updates = (try compare(a, sub, restored, changed)).deliveries.items;
    try std.testing.expectEqual(4, updates.len);
    for (updates, [_]Text{ "edited", "category_changed", "locked", "answered" }) |update, action| try std.testing.expectEqualStrings(action, update.payload.object.get("action").?.string);
    try std.testing.expect(!(try compare(a, sub, changed, changed)).active);
    const filtered = try Fixture.subscription(a,
        \\{"only":[{"event":"discussion","match":{"action":"unlocked"}}],"until":[{"event":"discussion","match":{"action":"unanswered"}}]}
    );
    const reverted = (try compare(a, filtered, changed, original)).deliveries.items;
    try std.testing.expectEqual(2, reverted.len);
    try std.testing.expect(reverted[1].end == .until_matched);
    const closed = try Fixture.snapshot(a, false, true);
    const terminal = (try compare(a, filtered, null, closed)).deliveries.items;
    try std.testing.expect(terminal.len == 1 and terminal[0].end == .target_terminal);
    try std.testing.expectEqualStrings("closed", terminal[0].payload.object.get("action").?.string);
}

test "GitHub Discussion validates both cursors before publishing filtered replies and keeps a good baseline on gaps" {
    const backing = @import("github_checkpoint.zig");
    const stream = @import("github_comment_stream.zig");
    var files: backing.TestPool = undefined;
    const pool = try files.open();
    defer files.deinit();
    var history = backing.Storage.init(pool);
    const events = pool.file(.events);
    const prefix = "{\"data\":{\"repository\":{\"discussion\":{\"id\":\"D\",\"number\":475,\"url\":\"" ++ Fixture.url ++ "\",\"comments\":{\"totalCount\":2,";
    const last = "\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null},\"nodes\":[";
    const html = "\"url\":\"" ++ Fixture.url ++ "#discussioncomment-";
    const first = prefix ++ "\"pageInfo\":{\"hasNextPage\":true,\"endCursor\":\"page2\"},\"nodes\":[{\"id\":\"C1\",\"databaseId\":1," ++ html ++ "1\",\"author\":null,\"body\":\"root\",\"replies\":{\"totalCount\":2,\"pageInfo\":{\"hasNextPage\":true,\"endCursor\":\"reply2\"},\"nodes\":[{\"id\":\"C2\",\"databaseId\":2," ++ html ++ "2\",\"author\":null,\"body\":\"first reply\",\"replyTo\":{\"databaseId\":1}}]}}]}}}}}";
    const next = prefix ++ last ++ "{\"id\":\"C4\",\"databaseId\":4," ++ html ++ "4\",\"author\":null,\"body\":\"second root\",\"replies\":{\"totalCount\":0," ++ last ++ "]}}]}}}}}";
    const child = "{\"data\":{\"node\":{\"id\":\"C1\",\"databaseId\":1,\"discussion\":{\"id\":\"D\"},\"replies\":{\"totalCount\":2," ++ last ++ "{\"id\":\"C3\",\"databaseId\":3," ++ html ++ "3\",\"author\":{\"login\":\"alice\"},\"replyTo\":{\"databaseId\":1},\"body\":\"";
    const suffix = "\"}]}}}}";
    for (0..5) |i| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const a = memory.allocator();
        const sub = try Fixture.subscription(a,
            \\{"only":[{"event":"discussion_comment","match":{"comment":{"parent_id":1,"user":{"login":"alice"}}}}]}
        );
        try history.begin(0);
        try events.truncate(0);
        var sink = try stream.Sink.init(a, sub, &history, 0, i != 0, events);
        const client = Fixture{ .first = first, .next = if (i == 2) "{\"errors\":[{}]}" else next, .children = switch (i) {
            0 => child ++ "old" ++ suffix,
            1 => "{\"data\":{\"node\":null}}",
            else => child ++ "updated" ++ suffix,
        } };
        if (i == 1 or i == 2) {
            try std.testing.expectError(invalid, comments(a, client, Fixture.target, &sink));
            continue;
        }
        try comments(a, client, Fixture.target, &sink);
        var batch = try sink.finish();
        var buffer: [watch.max_resolution_bytes]u8 = undefined;
        if (i == 3) {
            const event = (try batch.next(&buffer)) orelse return error.MissingReply;
            const value = try std.json.parseFromSliceLeaky(Value, a, event.bytes, .{});
            try std.testing.expectEqualStrings("edited", value.object.get("action").?.string);
            try std.testing.expectEqual(3, value.object.get("comment").?.object.get("id").?.integer);
        }
        try std.testing.expect(try batch.next(&buffer) == null);
        try history.commit(0);
    }
}
