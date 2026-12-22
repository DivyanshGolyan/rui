const transport = @import("github_transport.zig");
const backing = @import("github_checkpoint.zig");
const scratch = @import("github_watch_file.zig");
const comment_stream = @import("github_comment_stream.zig");
const std = @import("std");
const sources = @import("github_sources.zig");
const sample = @import("github_sample.zig");
const Cache = @import("github_rest_cache.zig");
const Client = @import("github_client.zig").Client;
const Limits = @import("github_client.zig").Limits;
const Subscription = @import("github_selector.zig").Subscription;
const Target = @import("github_target.zig").Target;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Outcome = union(enum) { wait: i64, finish: Text };

pub const Journal = struct {
    history: backing.Storage,
    events: *scratch.File,

    pub fn init(pool: *scratch.Pool) Journal {
        return .{ .history = backing.Storage.init(pool), .events = pool.file(.events) };
    }
};

const Batch = struct {
    staged: comment_stream.Batch,
    active_run: bool = false,
    gap: bool = false,
};

fn streamsComments(target: Target, event: Text) bool {
    return switch (target.subject) {
        .pull_request => std.mem.eql(u8, event, "issue_comment") or std.mem.eql(u8, event, "pull_request_review_comment"),
        .discussion => std.mem.eql(u8, event, "discussion_comment"),
        .issue => std.mem.eql(u8, event, "issue_comment"),
        else => false,
    };
}

fn read(arena: Allocator, client: *Client, target: Target, source: *const sources.Source, subscription: Subscription, journal: *Journal, index: usize) !Batch {
    try journal.events.truncate(0);
    try journal.history.begin(index);
    if (streamsComments(target, source.name)) {
        var sink = try comment_stream.Sink.init(arena, subscription, &journal.history, index, source.checkpoint != null, journal.events);
        if (target.subject == .discussion)
            try @import("github_forum.zig").comments(arena, client, target, &sink)
        else
            try @import("github_social.zig").streamComments(arena, client, target, source.name, null, &sink);
        return .{ .staged = try sink.finish() };
    }
    const previous = try source.previous(arena, &journal.history);
    const rows = if (previous) |p| p.rows else null;
    const current = try sources.observe(arena, client, target, source.name, previous);
    var staged: comment_stream.Batch = .{ .events = journal.events };
    try staged.stage(try sample.compare(arena, subscription, rows, current.rows));
    if (!staged.terminal) try std.json.Stringify.value(current, .{}, journal.history.writer());
    return .{ .staged = staged, .active_run = current.active(), .gap = incomplete(current) };
}

fn failure(arena: Allocator, source: *sources.Source, now: i64, err: anyerror, retry_at: ?i64, jitter: u32) !?Text {
    if (!source.schedule.fail(now, err, retry_at, jitter)) return null;
    return try std.json.Stringify.valueAlloc(arena, .{
        .event = "watch.degraded",
        .source = source.name,
        .reason = @errorName(err),
        .consecutive_failures = source.schedule.failures,
        .retry_at = source.schedule.next,
    }, .{});
}

fn incomplete(checkpoint: sources.Checkpoint) bool {
    for (checkpoint.runs orelse checkpoint.rows) |row| if (row.workflow_pending) return true;
    return false;
}

pub fn poll(allocator: Allocator, results: Allocator, journal: *Journal, client: *Client, target: Target, subscription: Subscription, plan: []sources.Source, sink: anytype, now: i64, seed: u64) !Outcome {
    defer client.endPoll();
    if (client.revoked) return error.AuthenticationFailed;
    var terminal: ?Text = null;
    for (plan, 0..) |*source, i| {
        if (client.revoked) break;
        const budget = source.budget(target.kind());
        if (client.limits.blockedUntil(budget, now) != null) continue;
        if (terminal != null and (source.checkpoint == null or source.schedule.failures != 0)) continue;
        if (source.schedule.next <= now or terminal != null) {
            var storage = std.heap.ArenaAllocator.init(allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            client.deadline = sink.stepDeadline();
            const jitter: u32 = @truncate(std.hash.Wyhash.hash(seed +% i, std.mem.asBytes(&now)));
            var batch = read(arena, client, target, source, subscription, journal, i) catch |err| {
                switch (err) {
                    error.Cancelled, error.OutOfMemory, error.WriteFailed, error.ReadFailed, error.EndOfStream, error.InvalidBaseline, error.InvalidRecord, error.ScratchCapacityExceeded, error.InvalidSourceIndex, error.EventTooLarge => return err,
                    else => {},
                }
                if (terminal != null) continue;
                const finished = @max(now, sink.now());
                if (try failure(arena, source, finished, err, client.retryAt(budget, err, finished), jitter)) |notice| {
                    if (try sink.publish(notice)) return .{ .finish = try results.dupe(u8, notice) };
                }
                if (client.revoked) return .{ .wait = source.schedule.next };
                continue;
            };
            _ = storage.reset(.free_all);
            var buffer: [@import("github_pr_watch.zig").max_resolution_bytes]u8 = undefined;
            while (try batch.staged.next(&buffer)) |item| {
                if (item.terminal and batch.staged.target_terminal) {
                    terminal = try results.dupe(u8, item.bytes);
                    break;
                }
                if (terminal != null) {
                    _ = try sink.publish(item.bytes);
                } else if (item.terminal or try sink.publish(item.bytes)) return .{ .finish = try results.dupe(u8, item.bytes) };
            }
            try journal.events.truncate(0);
            if (terminal != null) continue;
            try source.commit(&journal.history, i);
            const finished = @max(now, sink.now());
            if (batch.gap) {
                if (try failure(arena, source, finished, error.ObservationGap, client.limits.blockedUntil(budget, finished), jitter)) |notice| {
                    if (try sink.publish(notice)) return .{ .finish = try results.dupe(u8, notice) };
                }
            } else if (source.schedule.success(finished, batch.staged.active, batch.active_run, jitter)) {
                const notice = try std.json.Stringify.valueAlloc(arena, .{ .event = "watch.recovered", .source = source.name }, .{});
                if (try sink.publish(notice)) return .{ .finish = try results.dupe(u8, notice) };
            }
        }
    }
    if (terminal) |result| return .{ .finish = result };
    return .{ .wait = nextPoll(plan, target.kind(), client.limits.*, now) };
}

fn nextPoll(plan: []const sources.Source, target: @import("github_target.zig").Kind, limits: Limits, now: i64) i64 {
    var next: i64 = std.math.maxInt(i64);
    for (plan) |source| {
        const reset = limits.blockedUntil(source.budget(target), now) orelse now;
        next = @min(next, @max(source.schedule.next, reset));
    }
    return @max(next, now +| 1);
}

test "GitHub shifted repository page retries from the last complete sample" {
    const Sink = struct {
        delivered: usize = 0,
        pub fn now(_: *@This()) i64 {
            return 0;
        }
        pub fn stepDeadline(_: *@This()) transport.Deadline {
            return std.Io.Clock.Timestamp.now(std.testing.io, .awake);
        }
        pub fn publish(self: *@This(), bytes: Text) !bool {
            const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer value.deinit();
            try std.testing.expectEqualStrings("issues", value.value.object.get("event").?.string);
            try std.testing.expectEqual(2, value.value.object.get("issue").?.object.get("number").?.integer);
            self.delivered += 1;
            return false;
        }
    };
    var sink: Sink = .{};
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: backing.TestPool = undefined;
    var journal = Journal.init(try fixture.open());
    defer fixture.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
    var limits: Limits = .{};
    var cache = Cache.init(std.testing.allocator);
    defer cache.clear();
    var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = sink.stepDeadline(), .cancel = &cancel, .memory = arena, .origin = "http://127.0.0.1:1" };
    const target = try @import("github_target.zig").parse("https://github.com/a/b");
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issues\"]}", .{});
    const sub = (try @import("github_selector.zig").parse(arena, args, .repository)).ok;
    const plan = try sources.plan(arena, .repository, sub);
    const path = "/repos/a/b/issues?state=all&sort=created&direction=desc&per_page=100&page=";
    const first =
        \\{"number":1,"state":"open","title":"old","body":null,"html_url":"https://github.com/a/b/issues/1","assignees":[]}
    ;
    const second =
        \\{"number":2,"state":"open","title":"new","body":null,"html_url":"https://github.com/a/b/issues/2","assignees":[]}
    ;
    const clean = "[" ++ second ++ "," ++ first ++ "]";
    for ([_]Text{ "[" ++ first ++ "]", "[" ++ second ++ "]", clean, clean }, 0..) |body, index| {
        if (index == 1) try client.cache.store(path ++ "2", .{ .status = 200, .body = try arena.dupe(u8, clean) });
        try client.cache.store(path ++ "1", .{ .status = 200, .body = try arena.dupe(u8, body), .link = if (index == 1) try arena.dupe(u8, "<https://api.github.com" ++ path ++ "2>; rel=\"next\"") else null });
        const outcome = try poll(arena, arena, &journal, &client, target, sub, plan, &sink, plan[0].schedule.next, 0);
        try std.testing.expect(outcome == .wait);
        try std.testing.expectEqual(@as(u32, @intFromBool(index == 1)), plan[0].schedule.failures);
        try std.testing.expectEqual(@as(usize, @intFromBool(index >= 2)), sink.delivered);
    }
}

const Peer = @import("http").testing.Peer;
pub const PollPeer = struct {
    peer: *Peer,
    client: *Client,
    other: ?*Peer,
    expected: Text = "AuthenticationFailed",
    deliveries: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn now(_: *PollPeer) i64 {
        return 0;
    }

    fn stepDeadline(self: *PollPeer) transport.Deadline {
        return self.client.deadline;
    }

    fn publish(self: *PollPeer, notice: Text) !bool {
        if (std.mem.indexOf(u8, notice, self.expected) == null) return error.UnexpectedDelivery;
        self.deliveries += 1;
        return false;
    }

    fn pollComments(self: *PollPeer, comment: Text, expected: []const ?usize) anyerror!void {
        defer self.done.store(true, .release);
        self.expected = comment;
        const arena = self.client.memory;
        var fixture: backing.TestPool = undefined;
        var journal = Journal.init(try fixture.open());
        defer fixture.deinit();
        const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/7");
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issue_comment\"]}", .{});
        const sub = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
        var plan = [_]sources.Source{.{ .name = "issue_comment" }};
        for (expected, 1..) |deliveries, attempt| {
            const result = try poll(arena, arena, &journal, self.client, target, sub, &plan, self, plan[0].schedule.next, 0);
            try std.testing.expect(result == .wait);
            try std.testing.expectEqual(if (deliveries == null) attempt else 0, plan[0].schedule.failures);
            try std.testing.expectEqual(deliveries orelse 0, self.deliveries);
        }
    }

    fn step(self: *PollPeer) !bool {
        try self.peer.pump();
        if (self.other) |other| try other.pump();
        return self.done.load(.acquire);
    }

    pub fn exercise(comptime Scenario: type, requests: usize, other: ?*Peer) !void {
        const io = std.testing.io;
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Scenario.respond, .context = other });
        defer peer.stop();
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
        const url = peer.url();
        var limits: Limits = .{};
        var cache = Cache.init(std.testing.allocator);
        defer cache.clear();
        var cancel = std.atomic.Value(bool).init(false);
        const deadline: transport.Deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
        var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = io, .secret = &secret, .deadline = deadline, .cancel = &cancel, .memory = memory.allocator(), .origin = url[0 .. url.len - "/v1/responses".len] };
        var fixture: PollPeer = .{ .peer = peer, .other = other, .client = &client };
        var pending = try std.Io.concurrent(io, Scenario.run, .{&fixture});
        @import("test_poll").waitUntil(io, deadline, &fixture, step) catch |err| {
            cancel.store(true, .release);
            pending.cancel(io) catch {};
            return err;
        };
        try pending.await(io);
        try std.testing.expectEqual(requests, peer.streams.items.len);
        if (@hasDecl(Scenario, "check")) try Scenario.check(peer);
    }
};

test "GitHub poll shares reads within a cycle and observes a changed check after rate reset" {
    try PollPeer.exercise(struct {
        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (peer.streams.items.len == 3) return peer.respond(stream, 401, "{}");
            if (peer.streams.items.len == 1) return peer.respond(stream, 200,
                \\{"id":18,"name":"test","head_sha":"abc","status":"in_progress","conclusion":null,"html_url":"check-url"}
            );
            peer.respond(stream, 200,
                \\{"id":18,"name":"test","head_sha":"abc","status":"completed","conclusion":"success","html_url":"check-url"}
            );
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            var client = self.client.*;
            const arena = client.memory;
            var fixture: backing.TestPool = undefined;
            var journal = Journal.init(try fixture.open());
            defer fixture.deinit();
            const target = try @import("github_target.zig").parse("https://github.com/a/b/runs/18");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .check_run)).ok;
            const plan = try sources.plan(arena, .check_run, sub);
            var shared = try client.get(arena, .{ .resource = "/repos/a/b/check-runs/18" });
            shared.deinit(arena);
            const initial = try poll(arena, arena, &journal, &client, target, sub, plan, self, 0, 0);
            try std.testing.expect(initial == .wait);
            const reset = initial.wait + 10;
            client.limits.rest = reset;
            try std.testing.expectEqual(reset, (try poll(arena, arena, &journal, &client, target, sub, plan, self, reset - 1, 0)).wait);
            const last = try poll(arena, arena, &journal, &client, target, sub, plan, self, reset, 0);
            try std.testing.expect(last == .finish);
            const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, last.finish, .{});
            const rejected = try sources.plan(arena, .check_run, sub);
            const retry = try poll(arena, arena, &journal, &client, target, sub, rejected, self, reset, 0);
            try std.testing.expect(retry == .wait and retry.wait >= reset + 300 and retry.wait <= reset + 305);
            try std.testing.expectError(error.AuthenticationFailed, poll(arena, arena, &journal, &client, target, sub, rejected, self, retry.wait, 0));
            try std.testing.expectEqualStrings("success", result.object.get("check_run").?.object.get("conclusion").?.string);
        }
    }, 3, null);
}

test "GitHub poll continues across primary limits and wakes for the next usable source" {
    try PollPeer.exercise(struct {
        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const graphql = std.mem.eql(u8, stream.path.items, "/graphql");
            if (peer.streams.items.len % 2 == 1) {
                if (graphql) return peer.respond(stream, 200,
                    \\{"errors":[{"type":"RATE_LIMITED"}]}
                );
                return peer.respondHeaders(stream, 403, "{}", &.{.{ .name = "x-ratelimit-remaining", .value = "0" }});
            }
            peer.respond(stream, 200, if (graphql)
                \\{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}}}
            else
                "[]");
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            const arena = self.client.memory;
            const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/42");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .pull_request)).ok;
            const thread = "pull_request_review_thread";
            const comment = "issue_comment";
            for ([_]bool{ true, false }) |graphql_first| {
                var fixture: backing.TestPool = undefined;
                var journal = Journal.init(try fixture.open());
                defer fixture.deinit();
                self.client.limits.* = .{};
                var plan = [_]sources.Source{
                    .{ .name = if (graphql_first) thread else comment },
                    .{ .name = "merge_queue" },
                    .{ .name = if (graphql_first) comment else thread },
                };
                const result = try poll(arena, arena, &journal, self.client, target, sub, &plan, self, self.now(), 0);
                try std.testing.expectEqual(1, plan[0].schedule.failures);
                try std.testing.expectEqual(0, plan[1].schedule.failures);
                try std.testing.expect(plan[1].checkpoint == null);
                try std.testing.expect(plan[2].checkpoint != null);
                try std.testing.expectEqual(plan[2].schedule.next, result.wait);
                try std.testing.expect(result.wait < plan[0].schedule.next);
            }
        }
    }, 4, null);
}

test "GitHub incomplete attempts degrade run and job sources while preserving current deliveries" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const delayed: sample.Observation = .{ .identity = "workflow_run/1/1", .payload = .null, .workflow_pending = true };
    const current: sample.Observation = .{ .identity = "workflow_run/1/2", .payload = .null };
    const runs = [_]sample.Observation{ delayed, current };
    for ([_]sources.Checkpoint{ .{ .rows = &runs, .runs = null }, .{ .rows = &.{}, .runs = &runs } }) |checkpoint| {
        var source: sources.Source = .{ .name = if (checkpoint.runs == null) "workflow_run" else "workflow_job" };
        var fixture: backing.TestPool = undefined;
        var history = backing.Storage.init(try fixture.open());
        defer fixture.deinit();
        try source.save(&history, 0, checkpoint);
        const saved = (try source.previous(arena, &history)).?;
        try std.testing.expect(incomplete(saved));
        try std.testing.expectEqualStrings(current.identity, (saved.runs orelse saved.rows)[1].identity);
        for (1..4) |i| {
            const notice = try failure(arena, &source, source.schedule.next, error.ObservationGap, null, 0);
            try std.testing.expectEqual(i == 3, notice != null);
        }
        try std.testing.expect(!incomplete(.{ .rows = &.{current}, .runs = null }));
        try std.testing.expect(source.schedule.success(source.schedule.next, true, false, 0));
    }
}

test "GitHub closure drains healthy comments with or without a lifecycle baseline" {
    const Sink = struct {
        count: usize = 0,
        fn now(_: *@This()) i64 {
            return 0;
        }
        fn stepDeadline(_: *@This()) transport.Deadline {
            return std.Io.Clock.Timestamp.now(std.testing.io, .awake);
        }
        fn publish(self: *@This(), bytes: Text) !bool {
            const value = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer value.deinit();
            try std.testing.expectEqualStrings("issue_comment", value.value.object.get("event").?.string);
            self.count += 1;
            return false;
        }
    };
    const issue = "/repos/a/b/issues/1";
    const comments = issue ++ "/comments?per_page=100&page=1";
    const opened =
        \\{"number":1,"state":"open","title":"x","body":null,"html_url":"https://github.com/a/b/issues/1","assignees":[]}
    ;
    const closed =
        \\{"number":1,"state":"closed","title":"x","body":null,"html_url":"https://github.com/a/b/issues/1","assignees":[]}
    ;
    const last =
        \\[{"id":9,"html_url":"https://github.com/a/b/issues/1#issuecomment-9","body":"done","user":{"login":"bob","type":"User"}}]
    ;
    for ([_]bool{ false, true }) |available| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var fixture: backing.TestPool = undefined;
        var journal = Journal.init(try fixture.open());
        defer fixture.deinit();
        var sink: Sink = .{};
        var cancel = std.atomic.Value(bool).init(false);
        const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
        var limits: Limits = .{};
        var cache = Cache.init(std.testing.allocator);
        defer cache.clear();
        var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = sink.stepDeadline(), .cancel = &cancel, .memory = arena, .origin = "http://127.0.0.1:1" };
        const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/1");
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issue_comment\"]}", .{});
        const sub = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
        const plan = try sources.plan(arena, .issue, sub);
        try client.cache.store(issue, .{ .status = 200, .body = try arena.dupe(u8, if (available) opened else "{}") });
        try client.cache.store(comments, .{ .status = 200, .body = try arena.dupe(u8, "[]") });
        try std.testing.expect((try poll(arena, arena, &journal, &client, target, sub, plan, &sink, 0, 0)) == .wait);
        try std.testing.expectEqual(available, plan[0].checkpoint != null);
        try std.testing.expect(plan[1].checkpoint != null);
        plan[1].schedule.next = plan[0].schedule.next + 60;
        try client.cache.store(issue, .{ .status = 200, .body = try arena.dupe(u8, closed) });
        try client.cache.store(comments, .{ .status = 200, .body = try arena.dupe(u8, last) });
        const result = try poll(arena, arena, &journal, &client, target, sub, plan, &sink, plan[0].schedule.next, 0);
        try std.testing.expect(result == .finish);
        try std.testing.expectEqual(1, sink.count);
    }
}

test "GitHub poll waits for a source whose schedule and required budgets are ready" {
    const Case = struct { rest: i64, graphql: i64, pull: i64, thread: i64, expected: i64 };
    for ([_]Case{
        .{ .rest = 100, .graphql = 300, .pull = 0, .thread = 0, .expected = 100 },
        .{ .rest = 300, .graphql = 100, .pull = 0, .thread = 0, .expected = 100 },
        .{ .rest = 0, .graphql = 300, .pull = 200, .thread = 0, .expected = 200 },
        .{ .rest = 0, .graphql = 300, .pull = 400, .thread = 0, .expected = 300 },
        .{ .rest = 100, .graphql = 300, .pull = 400, .thread = 500, .expected = 300 },
    }) |case| {
        const plan = [_]sources.Source{
            .{ .name = "pull_request", .schedule = .{ .next = case.pull } },
            .{ .name = "pull_request_review_thread", .schedule = .{ .next = case.thread } },
            .{ .name = "merge_queue" },
        };
        try std.testing.expectEqual(case.expected, nextPoll(&plan, .pull_request, .{ .rest = case.rest, .graphql = case.graphql }, 50));
    }
}

test "GitHub conditional REST polls refresh full last pages and commit earlier edits up to the page limit" {
    inline for (.{ 1000, 999, 1001, 100, 200 }) |total| {
        const pages = @min(10, (total + 99) / 100);
        const grows = total == 100 or total == 200;
        const Scenario = struct {
            const path = "/repos/a/b/issues/7/comments?per_page=100&page=";

            fn respond(peer: *Peer, stream: *Peer.Stream) void {
                const raw = std.mem.cutPrefix(u8, stream.path.items, path) orelse return peer.respond(stream, 400, "");
                const page = std.fmt.parseInt(usize, raw, 10) catch return peer.respond(stream, 400, "");
                const changed = stream.index >= 2 * pages;
                const count: usize = total + @as(usize, @intFromBool(grows and changed));
                const edit_page = if (total == 999) 2 else 1;
                const edited = changed and !grows and page == edit_page;
                const tag: Text = if (edited) "\"edited\"" else if (page == 1) "W/\"first\"" else "\"original\"";
                if (std.mem.eql(u8, stream.if_none_match.items, tag)) return peer.respond(stream, 304, "");
                const start = (page - 1) * 100;
                if (start >= count) return peer.respond(stream, 400, "");
                for (start..@min(page * 100, count)) |i| {
                    stream.body.print(peer.allocator,
                        \\{c}{{"id":{d},"html_url":"https://github.com/a/b/issues/7#issuecomment-{d}","user":{{"login":"a","type":"User"}},"body":"{s}"}}
                    , .{ @as(u8, if (i == start) '[' else ','), i + 1, i + 1, if ((edited and i == start) or i == total) "changed" else "hello" }) catch unreachable;
                }
                stream.body.append(peer.allocator, ']') catch unreachable;
                const etag: Peer.Header = .{ .name = "etag", .value = tag };
                if (count == 100) return peer.respondHeaders(stream, 200, stream.body.items, &.{etag});
                const more = page * 100 < count;
                var buf: [128]u8 = undefined;
                const header = std.fmt.bufPrint(&buf, "<https://api.github.com" ++ path ++ "{d}>; rel=\"{s}\"", .{ if (more) page + 1 else page - 1, if (more) "next" else "prev" }) catch unreachable;
                peer.respondHeaders(stream, 200, stream.body.items, &.{ etag, .{ .name = "link", .value = header } });
            }

            fn run(self: *PollPeer) anyerror!void {
                return self.pollComments("changed", if (total > 1000) &.{ null, null } else &.{ 0, 0, 1, 1 });
            }

            fn check(peer: *Peer) !void {
                for (peer.streams.items[pages .. 2 * pages], 1..) |stream, page| {
                    const expected: Text = if (page * 100 == total) "" else if (page == 1) "W/\"first\"" else "\"original\"";
                    try std.testing.expectEqualStrings(expected, stream.if_none_match.items);
                }
            }
        };
        const requests = if (total > 1000) 2 * pages else if (grows) 4 * pages + 2 else 4 * pages;
        try PollPeer.exercise(Scenario, requests, null);
    }
}

test "GitHub conditional REST redirects revalidate only the address that answered" {
    const Scenario = struct {
        const original = "/repos/a/b/issues?page=1";
        const moved = "/repositories/44/issues?page=1";
        const other = "/repositories/45/issues?page=1";
        const tag = "\"same-tag\"";
        const Hop = struct { path: Text, validator: Text = "", status: u16, location: ?Text = null, body: Text = "" };
        const hops = [_]Hop{
            .{ .path = original, .status = 301, .location = moved },
            .{ .path = moved, .status = 200, .body = "moved" },
            .{ .path = original, .status = 301, .location = moved },
            .{ .path = moved, .validator = tag, .status = 304 },
            .{ .path = original, .status = 200, .body = "reused" },
            .{ .path = original, .validator = tag, .status = 302, .location = other },
            .{ .path = other, .status = 304 },
            .{ .path = original, .status = 307, .location = moved },
            .{ .path = moved, .validator = tag, .status = 304 },
        };

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (stream.index >= hops.len) return peer.respond(stream, 400, "");
            const hop = hops[stream.index];
            if (hop.location) |location| return peer.respondHeaders(stream, hop.status, "", &.{.{ .name = "location", .value = location }});
            peer.respondHeaders(stream, hop.status, hop.body, &.{.{ .name = "etag", .value = tag }});
        }

        fn check(peer: *Peer) !void {
            for (peer.streams.items, hops) |stream, hop| {
                try std.testing.expectEqualStrings(hop.path, stream.path.items);
                try std.testing.expectEqualStrings(hop.validator, stream.if_none_match.items);
            }
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            const client = self.client;
            const a = client.memory;
            for ([_]?Text{ "moved", "moved", "reused", null, "moved" }) |expected| {
                defer client.endPoll();
                const result = client.get(a, .{ .resource = original });
                if (expected) |body| {
                    var response = try result;
                    defer response.deinit(a);
                    try std.testing.expectEqualStrings(body, response.body);
                } else try std.testing.expectError(error.InvalidResponse, result);
            }
        }
    };
    try PollPeer.exercise(Scenario, Scenario.hops.len, null);
}

test "GitHub GET redirects wait for REST reset and follow Retry-After redirects immediately" {
    try PollPeer.exercise(struct {
        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (std.mem.eql(u8, stream.path.items, "/user")) return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = "/middle" }});
            if (std.mem.eql(u8, stream.path.items, "/middle")) {
                const next: Peer.Header = .{ .name = "location", .value = "/destination" };
                if (stream.index == 1) return peer.respondHeaders(stream, 307, "", &.{ next, .{ .name = "retry-after", .value = "180" }, .{ .name = "x-ratelimit-remaining", .value = "0" }, .{ .name = "x-ratelimit-reset", .value = "2000000120" } });
                return peer.respondHeaders(stream, 302, "", &.{ next, .{ .name = "retry-after", .value = "90" } });
            }
            peer.respond(stream, 200, "{}");
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            const client = self.client;
            const a = client.memory;
            const limits = client.limits;
            client.poll_time = 2_000_000_000;
            try std.testing.expectError(error.RateLimited, client.get(a, .identity));
            try std.testing.expectEqual(2_000_000_120, limits.blockedUntil(.rest, client.poll_time));
            try std.testing.expectEqual(null, limits.blockedUntil(.graphql, client.poll_time));
            client.poll_time = 2_000_000_120;
            var response = try client.get(a, .identity);
            defer response.deinit(a);
            try std.testing.expectEqualStrings("{}", response.body);
            try std.testing.expectEqual(null, limits.blockedUntil(.rest, client.poll_time));
        }
    }, 5, null);
}
