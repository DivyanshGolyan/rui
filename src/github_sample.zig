const std = @import("std");

pub const Observation = struct {
    identity: []const u8,
    payload: std.json.Value,
    comparison: ?std.json.Value = null,
    workflow_rotation: usize = 0,
    workflow_pending: bool = false,
    workflow_superseded: bool = false,
    terminal: bool = false,
    on_change: []const u8 = "",
    on_missing: []const u8 = "",
    terminal_if_missing: bool = false,
};

const Value = std.json.Value;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const Subscription = @import("github_selector.zig").Subscription;

pub const Delivery = struct {
    payload: Value,
    end: ?enum { target_terminal, until_matched } = null,
};

fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |v| v == b.bool,
        .integer => |v| v == b.integer,
        .float => |v| v == b.float,
        .number_string => |v| std.mem.eql(u8, v, b.number_string),
        .string => |v| std.mem.eql(u8, v, b.string),
        .object => |obj| equalFields(obj, b.object, null),
        .array => |items| blk: {
            if (items.items.len != b.array.items.len) break :blk false;
            for (items.items, b.array.items) |left, right| if (!equal(left, right)) break :blk false;
            break :blk true;
        },
    };
}

fn equalFields(a: std.json.ObjectMap, b: std.json.ObjectMap, comptime except: ?Text) bool {
    if (a.count() != b.count()) return false;
    var it = a.iterator();
    while (it.next()) |item| {
        const key = item.key_ptr.*;
        if (except != null and std.mem.eql(u8, key, except.?)) continue;
        if (!equal(item.value_ptr.*, b.get(key) orelse return false)) return false;
    }
    return true;
}

fn hasNewAssignee(sorted: []const Value, previous: []const Value) bool {
    var i: usize = 0;
    for (sorted) |person| {
        while (i < previous.len and !equal(person, previous[i])) i += 1;
        if (i == previous.len) return true;
    }
    return false;
}

pub fn closing(previous: ?Observation, closed: bool) bool {
    return closed and (previous == null or std.mem.eql(u8, previous.?.payload.object.get("action").?.string, "opened"));
}

const IssueActions = std.EnumSet(enum { assigned, unassigned, edited, closed });

fn issueActions(previous: Observation, current: Observation) IssueActions {
    const after = current.payload.object.get("issue").?.object;
    const closed = std.mem.eql(u8, after.get("state").?.string, "closed");
    if (closing(previous, closed)) return .initOne(.closed);
    const before = previous.payload.object.get("issue").?.object;
    const old = before.get("assignees").?.array.items;
    const new = after.get("assignees").?.array.items;
    return .init(.{
        .assigned = hasNewAssignee(new, old),
        .unassigned = hasNewAssignee(old, new),
        .edited = !equalFields(before, after, "assignees"),
    });
}

fn withAction(arena: Allocator, payload: Value, action: Text) !Value {
    if (action.len == 0) return payload;
    var copy: Value = .{ .object = .empty };
    var it = payload.object.iterator();
    while (it.next()) |item| try copy.object.put(arena, item.key_ptr.*, item.value_ptr.*);
    try copy.object.put(arena, "action", .{ .string = action });
    return copy;
}

pub const Changes = struct {
    active: bool = false,
    deliveries: std.ArrayList(Delivery) = .empty,

    fn consider(self: *Changes, arena: Allocator, subscription: Subscription, payload: Value, terminal: bool) !bool {
        self.active = true;
        const delivery: Delivery = .{ .payload = payload, .end = if (terminal) .target_terminal else if (subscription.untilMatched(payload)) .until_matched else null };
        if (delivery.end != null or subscription.selected(payload)) try self.deliveries.append(arena, delivery);
        return delivery.end != null;
    }
};

pub fn compare(arena: Allocator, subscription: Subscription, previous: ?[]const Observation, current: []const Observation) !Changes {
    var changes: Changes = .{};
    var prior: std.StringHashMapUnmanaged(*const Observation) = .empty;
    for (previous orelse &.{}) |*item| try prior.put(arena, item.identity, item);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (current) |item| {
        if ((try seen.getOrPut(arena, item.identity)).found_existing) return error.DuplicateIdentity;
    }
    for (current) |item| {
        if (!item.terminal and previous == null) continue;
        const old = prior.get(item.identity);
        if (!item.terminal and old != null) {
            const before = old.?;
            if (equal(before.comparison orelse before.payload, item.comparison orelse item.payload)) continue;
            if (std.mem.eql(u8, item.payload.object.get("event").?.string, "issues")) {
                var actions = issueActions(before.*, item).iterator();
                while (actions.next()) |action| {
                    const payload = try withAction(arena, item.payload, @tagName(action));
                    if (try changes.consider(arena, subscription, payload, false)) return changes;
                }
                continue;
            }
        }
        const payload = if (old == null) item.payload else try withAction(arena, item.payload, item.on_change);
        if (try changes.consider(arena, subscription, payload, item.terminal)) return changes;
    }
    for (previous orelse &.{}) |item| {
        if (item.on_missing.len == 0 or seen.contains(item.identity)) continue;
        const payload = try withAction(arena, item.payload, item.on_missing);
        if (try changes.consider(arena, subscription, payload, item.terminal_if_missing)) break;
    }
    return changes;
}

test "GitHub watcher baseline, future until and natural terminal take precedence over filtering" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"only":["reaction"],"until":[{"event":"issue_comment","match":{"action":"edited"}}]}
    , .{});
    const subscription = (try @import("github_selector.zig").parse(arena, args, .comment)).ok;
    const comment: Observation = .{ .identity = "42", .on_change = "edited", .on_missing = "deleted", .terminal_if_missing = true, .payload = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"event":"issue_comment","action":"created","comment":{"body":"a"}}
    , .{}) };
    const initial = [_]Observation{comment};
    try std.testing.expectEqual(0, (try compare(arena, subscription, null, &initial)).deliveries.items.len);
    try std.testing.expectEqual(0, (try compare(arena, subscription, &initial, &initial)).deliveries.items.len);
    var edited = comment;
    edited.payload = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"event":"issue_comment","action":"created","comment":{"body":"b"}}
    , .{});
    const change = try compare(arena, subscription, &initial, &.{edited});
    try std.testing.expectEqual(1, change.deliveries.items.len);
    try std.testing.expect(change.deliveries.items[0].end == .until_matched);
    const deleted = try compare(arena, subscription, &initial, &.{});
    try std.testing.expect(deleted.deliveries.items[0].end == .target_terminal);
    try std.testing.expectEqualStrings("deleted", deleted.deliveries.items[0].payload.object.get("action").?.string);
    try std.testing.expectEqualStrings("created", comment.payload.object.get("action").?.string);
    edited.terminal = true;
    try std.testing.expect((try compare(arena, subscription, null, &.{edited})).deliveries.items[0].end == .target_terminal);
}

test "GitHub duplicate page does not overwrite the baseline for the next successful sample" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, arena, "{}", .{});
    const selection = (try @import("github_selector.zig").parse(arena, args, .repository)).ok;
    const first: Observation = .{ .identity = "issue/1", .payload = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"event":"issues","action":"opened","issue":{"number":1}}
    , .{}) };
    const second: Observation = .{ .identity = "issue/2", .payload = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"event":"issues","action":"opened","issue":{"number":2}}
    , .{}) };
    const initial = [_]Observation{first};
    try std.testing.expectError(error.DuplicateIdentity, compare(arena, selection, &initial, &.{ second, first, first }));
    var ended = second;
    ended.terminal = true;
    try std.testing.expectError(error.DuplicateIdentity, compare(arena, selection, null, &.{ ended, first, first }));
    const until_args = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"until":["issues"]}
    , .{});
    const until = (try @import("github_selector.zig").parse(arena, until_args, .repository)).ok;
    try std.testing.expectError(error.DuplicateIdentity, compare(arena, until, &initial, &.{ second, first, first }));
    const changes = try compare(arena, selection, &initial, &.{ second, first });
    try std.testing.expectEqual(1, changes.deliveries.items.len);
    try std.testing.expectEqual(2, changes.deliveries.items[0].payload.object.get("issue").?.object.get("number").?.integer);
}
