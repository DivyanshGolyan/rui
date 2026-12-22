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
    edits: usize = 0,
    deadline: transport.Deadline,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),

    fn now(_: *PollPeer) i64 {
        return 0;
    }

    fn stepDeadline(self: *PollPeer) transport.Deadline {
        return self.deadline;
    }

    fn publish(self: *PollPeer, notice: Text) !bool {
        if (std.mem.indexOf(u8, notice, "changed on page two") != null) {
            self.edits += 1;
            return false;
        }
        if (std.mem.indexOf(u8, notice, "AuthenticationFailed") == null) return error.UnexpectedDelivery;
        return false;
    }

    fn step(self: *PollPeer) !bool {
        try self.peer.pump();
        return self.done.load(.acquire);
    }

    pub fn exercise(comptime Scenario: type, requests: usize, comptime check: ?fn (*Peer) anyerror!void) !void {
        const io = std.testing.io;
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Scenario.respond });
        defer peer.stop();
        var fixture: PollPeer = .{ .peer = peer, .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
        var pending = try std.Io.concurrent(io, Scenario.run, .{&fixture});
        @import("test_poll").waitUntil(io, fixture.deadline, &fixture, step) catch |err| {
            fixture.cancel.store(true, .release);
            pending.cancel(io) catch {};
            return err;
        };
        try pending.await(io);
        try std.testing.expectEqual(requests, peer.streams.items.len);
        if (check) |verify| try verify(peer);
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
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            var fixture: backing.TestPool = undefined;
            var journal = Journal.init(try fixture.open());
            defer fixture.deinit();
            const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture-secret") };
            const url = self.peer.url();
            var limits: Limits = .{};
            var cache = Cache.init(std.testing.allocator);
            defer cache.clear();
            var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = arena, .origin = url[0 .. url.len - "/v1/responses".len] };
            const target = try @import("github_target.zig").parse("https://github.com/a/b/runs/18");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .check_run)).ok;
            const plan = try sources.plan(arena, .check_run, sub);
            var shared = try client.get(arena, .{ .resource = "/repos/a/b/check-runs/18" });
            shared.deinit(arena);
            const initial = try poll(arena, arena, &journal, &client, target, sub, plan, self, 0, 0);
            try std.testing.expect(initial == .wait);
            const reset = initial.wait + 10;
            limits.rest = reset;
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
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture-secret") };
            const url = self.peer.url();
            const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/42");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .pull_request)).ok;
            const thread = "pull_request_review_thread";
            const comment = "issue_comment";
            for ([_]bool{ true, false }) |graphql_first| {
                var fixture: backing.TestPool = undefined;
                var journal = Journal.init(try fixture.open());
                defer fixture.deinit();
                var limits: Limits = .{};
                var cache = Cache.init(std.testing.allocator);
                defer cache.clear();
                var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = arena, .origin = url[0 .. url.len - "/v1/responses".len] };
                var plan = [_]sources.Source{
                    .{ .name = if (graphql_first) thread else comment },
                    .{ .name = "merge_queue" },
                    .{ .name = if (graphql_first) comment else thread },
                };
                const result = try poll(arena, arena, &journal, &client, target, sub, &plan, self, self.now(), 0);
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

test "GitHub watch rejects a replacement issue at the old name after a rename" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
    var limits: Limits = .{};
    var cache = Cache.init(std.testing.allocator);
    defer cache.clear();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/7");
    const base = "/repos/a/b";
    const moved = "/repositories/44";
    var prior: ?sources.Checkpoint = null;
    for ([_]bool{ true, false, true }, 0..) |original, i| {
        var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake), .cancel = &cancel, .memory = arena, .origin = "http://127.0.0.1:1" };
        defer client.endPoll();
        const prefix: ?[]u8 = if (original) @constCast(moved) else null;
        try cache.store(base, .{ .status = 200, .redirected_repo = prefix, .body = @constCast(if (original) "{\"id\":44,\"full_name\":\"a/c\"}" else "{\"id\":45,\"full_name\":\"a/b\"}") });
        const body = try std.fmt.allocPrint(arena,
            \\{{"number":7,"state":"{s}","title":"x","body":null,"html_url":"https://github.com/a/{s}/issues/7","assignees":[]}}
        , .{ if (i == 0) "open" else "closed", if (original) "c" else "b" });
        try cache.store(base ++ "/issues/7", .{ .status = 200, .body = body, .redirected_repo = prefix });
        const result = sources.observe(arena, &client, target, "issues", prior);
        if (!original) {
            try std.testing.expectError(error.InvalidResponse, result);
            continue;
        }
        prior = try result;
        try std.testing.expectEqual(i != 0, prior.?.rows[0].terminal);
    }
}

test "GitHub conditional REST polls revalidate renamed pages and deliver only the changed second page" {
    const Scenario = struct {
        const path = "/issues/7/comments?per_page=100&page=";
        const named = "/repos/a/c" ++ path ++ "1";
        const numeric = "/repositories/44" ++ path ++ "2";
        const next = "<https://api.github.com" ++ numeric ++ ">; rel=\"next\"";
        const prev = "<https://api.github.com" ++ named ++ ">; rel=\"prev\"";
        const first = "W/\"page-one\"";
        const second = "\"page-two\"";
        const changed = "\"page-two-edited\"";

        fn comment(comptime id: Text, comptime body: Text) Text {
            return "[{\"id\":" ++ id ++ ",\"html_url\":\"https://github.com/a/c/issues/7#issuecomment-" ++ id ++ "\",\"user\":{\"login\":\"a\",\"type\":\"User\"},\"body\":\"" ++ body ++ "\"}]";
        }

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const request = stream.path.items;
            if (std.mem.eql(u8, request, "/repos/a/b" ++ path ++ "1")) return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = named }});
            if (std.mem.eql(u8, request, "/repos/a/b" ++ path ++ "2")) return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = numeric }});
            if (std.mem.eql(u8, request, "/repos/a/b")) return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = "/repositories/44" }});
            if (std.mem.eql(u8, request, "/repositories/44")) {
                if (stream.if_none_match.items.len != 0) return peer.respond(stream, 304, "");
                return peer.respondHeaders(stream, 200, "{\"id\":44,\"full_name\":\"a/c\"}", &.{.{ .name = "etag", .value = "\"repo\"" }});
            }
            const one = std.mem.eql(u8, request, named);
            if (!one and !std.mem.eql(u8, request, numeric)) return peer.respond(stream, 400, "{}");
            const edited = stream.index >= 12;
            const tag: Text = if (one) first else if (edited) changed else second;
            if (std.mem.eql(u8, stream.if_none_match.items, tag)) return peer.respond(stream, 304, "");
            if (one) return peer.respondHeaders(stream, 200, comment("1", "unchanged"), &.{ .{ .name = "etag", .value = tag }, .{ .name = "link", .value = next } });
            peer.respondHeaders(stream, 200, if (edited) comment("2", "changed on page two") else comment("2", "old"), &.{ .{ .name = "etag", .value = tag }, .{ .name = "link", .value = prev } });
        }

        fn checkReplies(peer: *Peer) !void {
            var full: usize = 0;
            for (peer.streams.items) |stream| if (stream.response.len > 0) {
                full += 1;
            };
            try std.testing.expectEqual(4, full);
            const repo = "\"repo\"";
            for ([_]Text{ "", second, second, changed }, 0..) |last, cycle| {
                const tags = [_]Text{ "", if (cycle == 0) "" else first, "", if (cycle == 0) "" else repo, "", last };
                for (peer.streams.items[cycle * tags.len ..][0..tags.len], tags) |stream, expected| {
                    try std.testing.expectEqualStrings(expected, stream.if_none_match.items);
                }
            }
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            var fixture: backing.TestPool = undefined;
            var journal = Journal.init(try fixture.open());
            defer fixture.deinit();
            const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture-secret") };
            const url = self.peer.url();
            var limits: Limits = .{};
            var cache = Cache.init(std.testing.allocator);
            defer cache.clear();
            var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = arena, .origin = url[0 .. url.len - "/v1/responses".len] };
            const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/7");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issue_comment\"]}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
            var plan = [_]sources.Source{.{ .name = "issue_comment" }};
            for ([_]usize{ 0, 0, 1, 1 }) |edits| {
                const result = try poll(arena, arena, &journal, &client, target, sub, &plan, self, plan[0].schedule.next, 0);
                try std.testing.expect(result == .wait);
                try std.testing.expectEqual(0, plan[0].schedule.failures);
                try std.testing.expectEqual(edits, self.edits);
            }
        }
    };
    try PollPeer.exercise(Scenario, 24, Scenario.checkReplies);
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

        fn checkReplies(peer: *Peer) !void {
            for (peer.streams.items, hops) |stream, hop| {
                try std.testing.expectEqualStrings(hop.path, stream.path.items);
                try std.testing.expectEqualStrings(hop.validator, stream.if_none_match.items);
            }
        }

        fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const a = memory.allocator();
            const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
            const url = self.peer.url();
            var limits: Limits = .{};
            var cache = Cache.init(a);
            defer cache.clear();
            var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = a, .origin = url[0 .. url.len - "/v1/responses".len] };
            for ([_]?Text{ "moved", "moved", null, null, "moved" }) |expected| {
                defer client.endPoll();
                try cache.store("/repos/a/b", .{ .status = 200, .body = @constCast("{\"id\":44,\"full_name\":\"a/c\"}"), .redirected_repo = @constCast("/repositories/44") });
                const result = client.get(a, .{ .resource = original });
                if (expected) |body| {
                    var response = try result;
                    defer response.deinit(a);
                    try std.testing.expectEqualStrings(body, response.body);
                    try std.testing.expectEqualStrings("/repositories/44", response.redirected_repo orelse return error.MissingRepository);
                } else try std.testing.expectError(error.InvalidResponse, result);
            }
        }
    };
    try PollPeer.exercise(Scenario, Scenario.hops.len, Scenario.checkReplies);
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
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const a = memory.allocator();
            const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
            const url = self.peer.url();
            var limits: Limits = .{};
            var cache = Cache.init(a);
            defer cache.clear();
            var client: Client = .{ .cache = &cache, .login = "a", .limits = &limits, .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = a, .origin = url[0 .. url.len - "/v1/responses".len], .poll_time = 2_000_000_000 };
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
