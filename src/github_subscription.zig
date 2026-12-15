const std = @import("std");
const sources = @import("github_sources.zig");
const sample = @import("github_sample.zig");
const Client = @import("github_client.zig").Client;
const Subscription = @import("github_selector.zig").Subscription;
const Target = @import("github_target.zig").Target;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Outcome = union(enum) { wait: i64, finish: Text };

const Batch = struct { rows: []const sample.Observation, changes: sample.Changes };

fn read(arena: Allocator, client: *Client, target: Target, source: *const sources.Source, subscription: Subscription, previous: ?sources.Checkpoint) !Batch {
    const rows = if (previous) |p| p.rows else null;
    const runs = if (previous) |p| p.runs else null;
    client.workflow_state = if (previous) |p| p.workflow_state else null;
    const current = try sources.observe(arena, client, target, source.name, rows, runs);
    return .{ .rows = current, .changes = try sample.compare(arena, subscription, rows, current) };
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

pub fn poll(allocator: Allocator, client: *Client, target: Target, subscription: Subscription, plan: []sources.Source, sink: anytype, now: i64, seed: u64) !Outcome {
    defer client.endPoll();
    if (client.revoked) return error.AuthenticationFailed;
    if (client.blockedUntil(now)) |deadline| return .{ .wait = deadline };
    var terminal: ?Text = null;
    var next: i64 = std.math.maxInt(i64);
    for (plan, 0..) |*source, i| {
        if (client.revoked or client.retry_at != null) break;
        if (terminal != null and (source.checkpoint == null or source.schedule.failures != 0)) continue;
        if (source.schedule.next <= now or terminal != null) {
            var storage = std.heap.ArenaAllocator.init(allocator);
            defer storage.deinit();
            const arena = storage.allocator();
            client.runs = null;
            client.deadline = sink.stepDeadline();
            const jitter: u32 = @truncate(std.hash.Wyhash.hash(seed +% i, std.mem.asBytes(&now)));
            const previous = try source.previous(arena);
            const batch = read(arena, client, target, source, subscription, previous) catch |err| {
                if (err == error.Cancelled or err == error.OutOfMemory) return err;
                if (terminal != null) continue;
                if (try failure(arena, source, @max(now, sink.now()), err, client.retry_at, jitter)) |notice| {
                    if (try sink.publish(notice)) return .{ .finish = try client.memory.dupe(u8, notice) };
                }
                next = @min(next, source.schedule.next);
                if (client.retry_at != null) break;
                continue;
            };
            const changes = batch.changes;
            for (changes.deliveries.items) |delivery| {
                const encoded = try @import("github_delivery.zig").encode(arena, delivery, @import("github_pr_watch.zig").max_resolution_bytes);
                if (delivery.end == .target_terminal) {
                    terminal = try client.memory.dupe(u8, encoded);
                    break;
                }
                if (terminal != null) {
                    _ = try sink.publish(encoded);
                } else if (delivery.end != null or try sink.publish(encoded)) return .{ .finish = try client.memory.dupe(u8, encoded) };
            }
            if (terminal != null) continue;
            const checkpoint: sources.Checkpoint = .{ .rows = batch.rows, .runs = client.runs, .workflow_state = client.workflow_state };
            const finished = @max(now, sink.now());
            if (incomplete(checkpoint)) {
                if (try failure(arena, source, finished, error.ObservationGap, client.retry_at, jitter)) |notice| {
                    if (try sink.publish(notice)) return .{ .finish = try client.memory.dupe(u8, notice) };
                }
            } else if (source.schedule.success(finished, changes.active, checkpoint.active(), jitter)) {
                const notice = try std.json.Stringify.valueAlloc(arena, .{ .event = "watch.recovered", .source = source.name }, .{});
                if (try sink.publish(notice)) return .{ .finish = try client.memory.dupe(u8, notice) };
            }
            try source.save(allocator, checkpoint);
        }
        next = @min(next, source.schedule.next);
        if (client.retry_at != null) break;
    }
    if (terminal) |result| return .{ .finish = result };
    return .{ .wait = client.retry_at orelse @max(next, now + 1) };
}

test "GitHub shifted repository page retries from the last complete sample" {
    const transport = @import("github_transport.zig");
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
    var cancel = std.atomic.Value(bool).init(false);
    const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
    var client: Client = .{ .io = std.testing.io, .secret = &secret, .deadline = sink.stepDeadline(), .cancel = &cancel, .memory = arena, .origin = "http://127.0.0.1:1" };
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
        if (index == 1) try client.cache.put(arena, try arena.dupe(u8, path ++ "2"), .{ .status = 200, .body = try arena.dupe(u8, clean) });
        try client.cache.put(arena, try arena.dupe(u8, path ++ "1"), .{ .status = 200, .body = try arena.dupe(u8, body), .link = if (index == 1) try arena.dupe(u8, "<https://api.github.com" ++ path ++ "2>; rel=\"next\"") else null });
        const outcome = try poll(arena, &client, target, sub, plan, &sink, plan[0].schedule.next, 0);
        try std.testing.expect(outcome == .wait);
        try std.testing.expectEqual(@as(u32, @intFromBool(index == 1)), plan[0].schedule.failures);
        try std.testing.expectEqual(@as(usize, @intFromBool(index >= 2)), sink.delivered);
    }
}

test "GitHub poll shares reads within a cycle and observes a changed check after rate reset" {
    const transport = @import("github_transport.zig");
    const Peer = @import("http").testing.Peer;
    const Fixture = struct {
        peer: *Peer,
        deadline: transport.Deadline,
        done: std.atomic.Value(bool) = .init(false),
        cancel: std.atomic.Value(bool) = .init(false),

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (peer.streams.items.len == 3) return peer.respond(stream, 401, "{}");
            if (peer.streams.items.len == 1) return peer.respond(stream, 200,
                \\{"id":18,"name":"test","head_sha":"abc","status":"in_progress","conclusion":null,"html_url":"check-url"}
            );
            peer.respond(stream, 200,
                \\{"id":18,"name":"test","head_sha":"abc","status":"completed","conclusion":"success","html_url":"check-url"}
            );
        }

        fn now(_: *@This()) i64 {
            return 0;
        }
        fn stepDeadline(self: *@This()) transport.Deadline {
            return self.deadline;
        }
        fn publish(_: *@This(), notice: Text) !bool {
            if (std.mem.indexOf(u8, notice, "AuthenticationFailed") == null) return error.UnexpectedDelivery;
            return false;
        }
        fn step(self: *@This()) !bool {
            try self.peer.pump();
            return self.done.load(.acquire);
        }

        fn run(self: *@This()) anyerror!void {
            defer self.done.store(true, .release);
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture-secret") };
            const url = self.peer.url();
            var client: Client = .{ .io = std.testing.io, .secret = &secret, .deadline = self.deadline, .cancel = &self.cancel, .memory = arena, .origin = url[0 .. url.len - "/v1/responses".len] };
            const target = try @import("github_target.zig").parse("https://github.com/a/b/runs/18");
            const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
            const sub = (try @import("github_selector.zig").parse(arena, args, .check_run)).ok;
            const plan = try sources.plan(arena, .check_run, sub);
            var shared = try client.get(arena, .{ .resource = "/repos/a/b/check-runs/18" });
            shared.deinit(arena);
            const initial = try poll(arena, &client, target, sub, plan, self, 0, 0);
            try std.testing.expect(initial == .wait);
            const reset = initial.wait + 10;
            client.retry_at = reset;
            try std.testing.expectEqual(reset, (try poll(arena, &client, target, sub, plan, self, reset - 1, 0)).wait);
            const last = try poll(arena, &client, target, sub, plan, self, reset, 0);
            try std.testing.expect(last == .finish);
            const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, last.finish, .{});
            const rejected = try sources.plan(arena, .check_run, sub);
            const retry = try poll(arena, &client, target, sub, rejected, self, reset, 0);
            try std.testing.expect(retry == .wait and retry.wait >= reset + 300 and retry.wait <= reset + 305);
            try std.testing.expectError(error.AuthenticationFailed, poll(arena, &client, target, sub, rejected, self, retry.wait, 0));
            try std.testing.expectEqualStrings("success", result.object.get("check_run").?.object.get("conclusion").?.string);
        }
    };
    const io = std.testing.io;
    const peer = try Peer.start(std.testing.allocator, .{ .on_request = Fixture.respond });
    defer peer.stop();
    var fixture: Fixture = .{ .peer = peer, .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
    var pending = try std.Io.concurrent(io, Fixture.run, .{&fixture});
    @import("test_poll").waitUntil(io, fixture.deadline, &fixture, Fixture.step) catch |err| {
        fixture.cancel.store(true, .release);
        pending.cancel(io) catch {};
        return err;
    };
    try pending.await(io);
    try std.testing.expectEqual(3, peer.streams.items.len);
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
        defer source.deinit(std.testing.allocator);
        try source.save(std.testing.allocator, checkpoint);
        const saved = (try source.previous(arena)).?;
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
    const transport = @import("github_transport.zig");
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
        var sink: Sink = .{};
        var cancel = std.atomic.Value(bool).init(false);
        const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
        var client: Client = .{ .io = std.testing.io, .secret = &secret, .deadline = sink.stepDeadline(), .cancel = &cancel, .memory = arena, .origin = "http://127.0.0.1:1" };
        const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/1");
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"only\":[\"issue_comment\"]}", .{});
        const sub = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
        const plan = try sources.plan(arena, .issue, sub);
        try client.cache.put(arena, try arena.dupe(u8, issue), .{ .status = if (available) 200 else 503, .body = try arena.dupe(u8, if (available) opened else "{}") });
        try client.cache.put(arena, try arena.dupe(u8, comments), .{ .status = 200, .body = try arena.dupe(u8, "[]") });
        try std.testing.expect((try poll(arena, &client, target, sub, plan, &sink, 0, 0)) == .wait);
        try std.testing.expectEqual(available, plan[0].checkpoint != null);
        try std.testing.expect(plan[1].checkpoint != null);
        plan[1].schedule.next = plan[0].schedule.next + 60;
        try client.cache.put(arena, try arena.dupe(u8, issue), .{ .status = 200, .body = try arena.dupe(u8, closed) });
        try client.cache.put(arena, try arena.dupe(u8, comments), .{ .status = 200, .body = try arena.dupe(u8, last) });
        const result = try poll(arena, &client, target, sub, plan, &sink, plan[0].schedule.next, 0);
        try std.testing.expect(result == .finish);
        try std.testing.expectEqual(1, sink.count);
    }
}
