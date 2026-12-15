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
    const current = try sources.observe(arena, client, target, source.name, rows, runs);
    return .{ .rows = current, .changes = try sample.compare(arena, subscription, rows, current) };
}

pub fn poll(allocator: Allocator, client: *Client, target: Target, subscription: Subscription, plan: []sources.Source, sink: anytype, now: i64, seed: u64) !Outcome {
    var terminal: ?Text = null;
    var next: i64 = std.math.maxInt(i64);
    for (plan, 0..) |*source, i| {
        if (client.revoked or client.retry_at != null) break;
        const drain = terminal != null and source.checkpoint != null and source.schedule.failures == 0;
        if (source.schedule.next <= now or drain) {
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
                if (source.schedule.fail(@max(now, sink.now()), err, client.retry_at, jitter)) {
                    const notice = try std.json.Stringify.valueAlloc(arena, .{
                        .event = "watch.degraded",
                        .source = source.name,
                        .reason = @errorName(err),
                        .consecutive_failures = source.schedule.failures,
                        .retry_at = source.schedule.next,
                    }, .{});
                    if (try sink.publish(notice)) return .{ .finish = try client.memory.dupe(u8, notice) };
                }
                next = @min(next, source.schedule.next);
                if (client.retry_at != null) break;
                continue;
            };
            const changes = batch.changes;
            const recovered = source.schedule.success(@max(now, sink.now()), changes.active, sources.running(batch.rows), jitter);
            for (changes.deliveries.items) |delivery| {
                const encoded = try @import("github_delivery.zig").encode(arena, delivery, @import("github_pr_watch.zig").max_resolution_bytes);
                if (delivery.end == .target_terminal and previous != null) {
                    terminal = try client.memory.dupe(u8, encoded);
                    break;
                }
                if (terminal != null) {
                    _ = try sink.publish(encoded);
                } else if (delivery.end != null or try sink.publish(encoded)) return .{ .finish = try client.memory.dupe(u8, encoded) };
            }
            if (terminal != null) continue;
            if (recovered) {
                const notice = try std.json.Stringify.valueAlloc(arena, .{ .event = "watch.recovered", .source = source.name }, .{});
                if (try sink.publish(notice)) return .{ .finish = try client.memory.dupe(u8, notice) };
            }
            try source.save(allocator, .{ .rows = batch.rows, .runs = client.runs });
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
    try client.cache.put(arena, path ++ "2", .{ .status = 200, .body = try arena.dupe(u8, "[" ++ second ++ "," ++ first ++ "]") });
    const clean = "[" ++ second ++ "," ++ first ++ "]";
    for ([_]Text{ "[" ++ first ++ "]", "[" ++ second ++ "]", clean, clean }, 0..) |body, index| {
        try client.cache.put(arena, path ++ "1", .{ .status = 200, .body = try arena.dupe(u8, body), .link = if (index == 1) try arena.dupe(u8, "<https://api.github.com" ++ path ++ "2>; rel=\"next\"") else null });
        const outcome = try poll(arena, &client, target, sub, plan, &sink, plan[0].schedule.next, 0);
        try std.testing.expect(outcome == .wait);
        try std.testing.expectEqual(@as(u32, @intFromBool(index == 1)), plan[0].schedule.failures);
        try std.testing.expectEqual(@as(usize, @intFromBool(index >= 2)), sink.delivered);
    }
}
