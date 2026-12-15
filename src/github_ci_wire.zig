const std = @import("std");
const Observation = @import("github_sample.zig").Observation;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidResponse;

pub const Kind = enum { workflow_run, workflow_job, check_run };

pub fn field(value: Value, key: Text) !Value {
    if (value != .object) return invalid;
    return value.object.get(key) orelse invalid;
}

pub fn number(value: Value, key: Text) !u64 {
    const item = try field(value, key);
    if (item != .integer or item.integer < 0) return invalid;
    return @intCast(item.integer);
}

pub fn id(value: Value, key: Text) !u64 {
    const n = try number(value, key);
    if (n == 0) return invalid;
    return n;
}

pub fn text(value: Value, key: Text, nullable: bool) !Value {
    const item = try field(value, key);
    if (item == .string or (nullable and item == .null)) return item;
    return invalid;
}

fn action(kind: Kind, status: Text) Text {
    if (std.mem.eql(u8, status, "completed")) return "completed";
    if (kind == .check_run) return "created";
    if (std.mem.eql(u8, status, "in_progress")) return "in_progress";
    if (kind == .workflow_run) return "requested";
    if (std.mem.eql(u8, status, "waiting")) return "waiting";
    return "queued";
}

pub fn observation(arena: Allocator, kind: Kind, raw: Value, direct: bool) !Observation {
    const event = @tagName(kind);
    const identifier = try id(raw, "id");
    const status = try text(raw, "status", false);
    const verb = action(kind, status.string);
    var item: std.json.ObjectMap = .{};
    try item.put(arena, "id", try field(raw, "id"));
    try item.put(arena, "name", try text(raw, "name", kind == .workflow_run));
    try item.put(arena, "status", status);
    try item.put(arena, "conclusion", try text(raw, "conclusion", true));
    try item.put(arena, "html_url", try text(raw, "html_url", kind == .check_run));
    if (kind != .workflow_job) try item.put(arena, "head_sha", try text(raw, "head_sha", false));
    if (kind == .workflow_job) {
        _ = try id(raw, "run_id");
        try item.put(arena, "run_id", try field(raw, "run_id"));
    }
    const identity = if (kind == .workflow_run) blk: {
        const attempt = try id(raw, "run_attempt");
        try item.put(arena, "head_branch", try text(raw, "head_branch", true));
        try item.put(arena, "run_attempt", try field(raw, "run_attempt"));
        break :blk try std.fmt.allocPrint(arena, "{s}/{d}/{d}", .{ event, identifier, attempt });
    } else try std.fmt.allocPrint(arena, "{s}/{d}", .{ event, identifier });
    var payload: std.json.ObjectMap = .{};
    try payload.put(arena, "event", .{ .string = event });
    try payload.put(arena, "action", .{ .string = verb });
    try payload.put(arena, event, .{ .object = item });
    return .{ .identity = identity, .payload = .{ .object = payload }, .terminal = direct and std.mem.eql(u8, verb, "completed") };
}
