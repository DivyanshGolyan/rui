const std = @import("std");
const descriptor = @import("github_pr_watch_descriptor.zig");
const target = @import("github_target.zig");

pub const max_bytes = 16 * 1024;
const list =
    \\{"type":"array","minItems":1,"items":{"anyOf":[{"type":"string"},{"type":"object","properties":{"event":{"type":"string"},"match":{"type":"object"}},"required":["event"],"additionalProperties":false}]}}
;
pub const input_schema =
    \\{"type":"object","properties":{"describe":{"type":"object","properties":{"target":{"type":"string"},"event":{"type":"string"}},"additionalProperties":false},"url":{"type":"string","maxLength":2048},"account":{"type":"string","minLength":1,"maxLength":39},"timeout_ms":{"type":"integer","minimum":1,"maximum":9223372036854775807},"only":
++ list ++ ",\"include\":" ++ list ++ ",\"exclude\":" ++ list ++ ",\"until\":" ++ list ++ "},\"additionalProperties\":false}";

const Request = union(enum) {
    describe: std.json.Value,
    watch: struct {
        target: target.Target,
        args: std.json.Value,
        account: ?[]const u8,
        timeout_ms: ?i64,
    },
};

pub fn validSource(source: anytype) !bool {
    var bytes: [max_bytes]u8 = undefined;
    var length: usize = 0;
    while (try source.peek() != null) {
        if (length == bytes.len) return false;
        bytes[length] = try source.take();
        length += 1;
    }
    var memory: [4 * max_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    return parse(fixed.allocator(), bytes[0..length]) != null;
}

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ?Request {
    if (bytes.len > max_bytes) return null;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    if (args != .object) return null;
    if (args.object.get("describe")) |query| {
        if (query != .object or args.object.count() != 1) return null;
        return .{ .describe = args };
    }
    const url = args.object.get("url") orelse return null;
    if (url != .string or url.string.len > 2048) return null;
    const resource = target.parse(url.string) catch return null;
    var account: ?[]const u8 = null;
    var timeout: ?i64 = null;
    var known: usize = 1;
    if (args.object.get("account")) |login| {
        if (login != .string or !descriptor.validLogin(login.string)) return null;
        account = login.string;
        known += 1;
    }
    if (args.object.get("timeout_ms")) |limit| {
        if (limit != .integer or limit.integer <= 0) return null;
        timeout = limit.integer;
        known += 1;
    }
    for ([_][]const u8{ "only", "include", "exclude", "until" }) |key| {
        if (args.object.contains(key)) known += 1;
    }
    if (args.object.count() != known) return null;
    return .{ .watch = .{ .target = resource, .args = args, .account = account, .timeout_ms = timeout } };
}

test "GitHub discovery and subscription are exclusive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    _ = try std.json.parseFromSliceLeaky(std.json.Value, alloc, input_schema, .{});
    try std.testing.expect(parse(alloc, "{\"describe\":{}}").? == .describe);
    const url = "\"url\":\"https://github.com/org/repo/issues/42\"";
    const input = parse(alloc, "{" ++ url ++ ",\"only\":[\"issues\"],\"timeout_ms\":42}").?.watch;
    try std.testing.expectEqual(@as(i64, 42), input.timeout_ms.?);
    try std.testing.expectEqual(@as(u64, 42), input.target.subject.issue);
    for ([_][]const u8{ "\"describe\":{}", "\"timeout_ms\":0", "\"account\":\"-bad\"", "\"other\":1", url }) |extra| {
        const bytes = try std.fmt.allocPrint(alloc, "{{{s},{s}}}", .{ url, extra });
        try std.testing.expect(parse(alloc, bytes) == null);
    }
}
