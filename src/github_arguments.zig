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
    return validEnvelope(fixed.allocator(), bytes[0..length]) catch false;
}

fn validEnvelope(scratch: std.mem.Allocator, bytes: []const u8) !bool {
    var scanner = std.json.Scanner.initCompleteInput(scratch, bytes);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return false;
    var args: std.json.Value = .{ .object = .empty };
    const options: std.json.ParseOptions = .{ .max_value_len = max_bytes, .allocate = .alloc_if_needed };
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = try std.json.innerParse([]const u8, scratch, &scanner, options);
        const entry = try args.object.getOrPut(scratch, key);
        if (entry.found_existing) return false;
        const kind = try scanner.peekNextTokenType();
        switch (kind) {
            .object_begin, .array_begin => {
                try scanner.skipValue();
                entry.value_ptr.* = if (kind == .object_begin) .{ .object = .empty } else .null;
            },
            .number, .string, .true, .false, .null => entry.value_ptr.* = try std.json.innerParse(std.json.Value, scratch, &scanner, options),
            else => return false,
        }
    }
    _ = try scanner.next();
    return try scanner.next() == .end_of_document and request(args) != null;
}

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ?Request {
    if (bytes.len > max_bytes) return null;
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    return request(args);
}

fn request(args: std.json.Value) ?Request {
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

fn expectAdmission(bytes: []const u8, accepted: bool) !void {
    const Source = struct {
        remaining: []const u8,
        pub fn peek(self: *@This()) !?u8 {
            return if (self.remaining.len == 0) null else self.remaining[0];
        }
        pub fn take(self: *@This()) !u8 {
            defer self.remaining = self.remaining[1..];
            return self.remaining[0];
        }
    };
    var source: Source = .{ .remaining = bytes };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(accepted, parse(arena.allocator(), bytes) != null);
    try std.testing.expectEqual(accepted, try validSource(&source));
}

test "GitHub discovery and subscription admission accept dense alternatives through the byte limit" {
    var bytes: [max_bytes + 1]u8 = undefined;
    for ([_]bool{ false, true }) |strings| {
        var out = std.Io.Writer.fixed(&bytes);
        try out.writeAll(
            \\{"url":"https://github.com/a/b/runs/18","only":[{"event":"check_run","match":{"check_run":{
        );
        try out.writeAll(if (strings) "\"name\":[" else "\"id\":[");
        for (0..3000) |i| {
            if (i > 0) try out.writeByte(',');
            if (strings) try out.writeAll("\"x\"") else try out.print("{d}", .{i});
        }
        try out.writeAll("]}}}]}");
        try expectAdmission(out.buffered(), true);
        @memset(bytes[out.buffered().len..], ' ');
        try expectAdmission(bytes[0..max_bytes], true);
        try expectAdmission(&bytes, false);
    }
    try expectAdmission("{\"describe\":{}}", true);
    try expectAdmission("{\"describe\":[]}", false);
    try expectAdmission("{\"describe\":{},\"describe\":{}}", false);
    try expectAdmission("{\"describe\":{}}{}", false);
    try expectAdmission("{\"url\":\"https://github.com/a/b\",\"only\":[1,]}", false);
}
