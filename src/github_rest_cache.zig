const std = @import("std");
const Response = @import("github_response.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Cache = @This();
pub const max_bytes = 2 * Response.max_body;

allocator: Allocator,
owner: ?[32]u8 = null,
entries: [32]Entry = undefined,
len: usize = 0,

const retained_fields = .{ "etag", "link" };

const Entry = struct {
    path: []u8,
    reply: Response,
    current: bool,

    fn size(path: Text, reply: Response) usize {
        var bytes = path.len + reply.body.len;
        inline for (retained_fields) |field| {
            if (@field(reply, field)) |value| bytes += value.len;
        }
        return bytes;
    }
};

pub fn init(allocator: Allocator) Cache {
    return .{ .allocator = allocator };
}

pub fn clear(self: *Cache) void {
    while (self.len != 0) self.remove(self.len - 1);
    self.owner = null;
}

pub fn bind(self: *Cache, origin: Text, login: Text, token: Text) void {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_]Text{ origin, login, token }) |part| {
        hash.update(part);
        hash.update("\x00");
    }
    const owner = hash.finalResult();
    if (self.owner) |previous| if (!std.mem.eql(u8, &previous, &owner)) self.clear();
    self.owner = owner;
}

pub fn endPoll(self: *Cache) void {
    var i = self.len;
    while (i != 0) {
        i -= 1;
        const entry = &self.entries[i];
        if (entry.reply.etag == null) self.remove(i) else entry.current = false;
    }
}

fn find(self: *const Cache, path: Text) ?usize {
    for (self.entries[0..self.len], 0..) |*entry, i| {
        if (std.mem.eql(u8, path, entry.path)) return i;
    }
    return null;
}

fn moveToEnd(self: *Cache, i: usize) *Entry {
    const entry = self.entries[i];
    const last = self.len - 1;
    @memmove(self.entries[i..last], self.entries[i + 1 .. self.len]);
    self.entries[last] = entry;
    return &self.entries[last];
}

fn remove(self: *Cache, i: usize) void {
    const entry = self.moveToEnd(i);
    entry.reply.deinit(self.allocator);
    @import("secret_value.zig").wipeAndFree(self.allocator, entry.path, .fromByteUnits(1), @returnAddress());
    self.len -= 1;
}

pub fn forget(self: *Cache, path: Text) void {
    if (self.find(path)) |i| self.remove(i);
}

pub fn retained(self: *const Cache) usize {
    var size: usize = @sizeOf(Cache);
    for (self.entries[0..self.len]) |*entry| size += Entry.size(entry.path, entry.reply);
    return size;
}

pub const Fetch = struct {
    cache: *Cache,
    path: Text,
    buffer: @import("github_reply.zig").Reply.PathBuffer = undefined,

    pub fn reuse(self: *const Fetch, mode: Read) ?Response {
        if (mode == .fresh) return null;
        const i = self.cache.find(self.path) orelse return null;
        if (!self.cache.entries[i].current) return null;
        return self.cache.moveToEnd(i).reply;
    }

    pub fn validator(self: *const Fetch) ?Text {
        const i = self.cache.find(self.path) orelse return null;
        return self.cache.entries[i].reply.etag;
    }

    pub fn discardValidator(self: *const Fetch) void {
        const i = self.cache.find(self.path) orelse return;
        const reply = &self.cache.entries[i].reply;
        const tag = reply.etag orelse return;
        @import("secret_value.zig").wipeAndFree(self.cache.allocator, tag, .fromByteUnits(1), @returnAddress());
        reply.etag = null;
    }

    pub fn follow(self: *Fetch, target: Text) void {
        self.cache.forget(self.path);
        @memcpy(self.buffer[0..target.len], target);
        self.path = self.buffer[0..target.len];
    }
};

pub const Read = enum { shared, fresh };

fn request(self: *Cache, path: Text) Fetch {
    return .{ .cache = self, .path = path };
}

fn validTag(tag: Text) bool {
    const quoted = std.mem.cutPrefix(u8, tag, "W/") orelse tag;
    if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return false;
    for (quoted[1 .. quoted.len - 1]) |byte| if (byte < 0x20 or byte == '"' or byte == 0x7f) return false;
    return true;
}

pub fn copy(allocator: Allocator, reply: Response) !Response {
    var result: Response = .{ .status = reply.status, .body = try allocator.dupe(u8, reply.body) };
    errdefer result.deinit(allocator);
    inline for (retained_fields) |field| {
        if (@field(reply, field)) |value| @field(result, field) = try allocator.dupe(u8, value);
    }
    return result;
}

pub fn store(self: *Cache, path: Text, reply: Response) !void {
    self.forget(path);
    if (reply.status != 200) return;
    var saved = reply;
    if (saved.etag) |tag| if (!validTag(tag)) {
        saved.etag = null;
    };
    const size = Entry.size(path, saved);
    if (size > max_bytes - @sizeOf(Cache)) return;
    while (self.len == self.entries.len or self.retained() + size > max_bytes) self.remove(0);
    const key = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(key);
    self.entries[self.len] = .{ .path = key, .reply = try copy(self.allocator, saved), .current = true };
    self.len += 1;
}

pub fn accept(self: *Cache, arena: Allocator, path: Text, response: *Response) !void {
    if (response.status != 304) return self.store(path, response.*);
    errdefer self.forget(path);
    const entry = self.moveToEnd(self.find(path) orelse return error.InvalidResponse);
    const tag = entry.reply.etag orelse return error.InvalidResponse;
    if (response.body.len != 0) return error.InvalidResponse;
    if (response.etag) |sent| {
        const candidate = if (std.mem.startsWith(u8, tag, "W/")) sent else std.mem.cutPrefix(u8, sent, "W/") orelse sent;
        if (!std.mem.eql(u8, tag, candidate)) return error.InvalidResponse;
    }
    var saved = entry.reply;
    var changed = false;
    inline for (retained_fields) |field| {
        if (@field(response, field)) |value| {
            const previous = @field(saved, field);
            if (previous == null or !std.mem.eql(u8, previous.?, value)) changed = true;
            @field(saved, field) = value;
        }
    }
    const replay = try copy(arena, saved);
    response.deinit(arena);
    response.* = replay;
    if (changed) return self.store(path, replay);
    entry.current = true;
}

test "GitHub conditional REST cache decides reuse, replacement and invalidation per URL" {
    const a = std.testing.allocator;
    var cache = Cache.init(a);
    defer cache.clear();
    const path = "/repos/a/b/issues?page=1";
    const next = "<https://api.github.com/repos/a/b/issues?page=2>; rel=\"next\"";
    const weak = "W/\"first tag\"";
    const strong = "\"second\"";
    const Case = struct {
        link: ?Text = null,
        continuation: ?Text = null,
        before: ?Text,
        status: u16,
        tag: ?Text = null,
        body: Text = "",
        want: Text = "",
        invalid: bool = false,
        login: Text = "a",
        token: Text = "one",
        origin: Text = "host",
    };
    for ([_]Case{
        .{ .before = null, .status = 304, .tag = weak, .invalid = true },
        .{ .before = null, .status = 200, .tag = weak, .body = "first", .want = "first" },
        .{ .before = weak, .status = 304, .link = next, .continuation = next, .want = "first" },
        .{ .before = weak, .status = 304, .continuation = next, .want = "first" },
        .{ .before = weak, .status = 200, .tag = strong, .body = "second", .want = "second" },
        .{ .before = strong, .status = 304, .tag = strong, .want = "second" },
        .{ .before = strong, .status = 304, .tag = "W/" ++ strong, .want = "second" },
        .{ .before = "W/" ++ strong, .status = 304, .tag = strong, .invalid = true },
        .{ .before = null, .status = 200, .tag = strong },
        .{ .before = strong, .status = 503, .tag = weak, .body = "busy", .want = "busy" },
        .{ .before = null, .status = 304, .invalid = true },
        .{ .before = null, .status = 200, .tag = strong },
        .{ .before = strong, .status = 304, .tag = weak, .invalid = true },
        .{ .before = null, .status = 200, .tag = strong },
        .{ .before = strong, .status = 304, .body = "invalid", .invalid = true },
        .{ .before = null, .status = 200, .tag = "*" },
        .{ .before = null, .status = 200, .tag = weak },
        .{ .before = null, .status = 200, .tag = strong, .token = "two" },
        .{ .before = null, .status = 200, .tag = weak, .token = "two", .login = "b" },
        .{ .before = null, .status = 304, .token = "two", .login = "b", .origin = "other", .invalid = true },
    }) |case| {
        cache.bind(case.origin, case.login, case.token);
        const tag = cache.request(path).validator();
        if (case.before) |expected| try std.testing.expectEqualStrings(expected, tag.?) else try std.testing.expect(tag == null);
        try std.testing.expect(cache.request("/repos/a/b/issues?page=2").validator() == null);
        var response: Response = .{ .status = case.status, .body = try a.dupe(u8, case.body), .etag = if (case.tag) |value| try a.dupe(u8, value) else null };
        defer response.deinit(a);
        if (case.link) |header| response.link = try a.dupe(u8, header);
        const result = cache.accept(a, path, &response);
        if (case.invalid) {
            try std.testing.expectError(error.InvalidResponse, result);
            try std.testing.expect(cache.request(path).validator() == null);
        } else {
            try result;
            try std.testing.expectEqualStrings(case.want, response.body);
            try std.testing.expectEqualDeep(case.continuation, @as(?Text, response.link));
            try std.testing.expectEqual(if (case.status == 304) @as(u16, 200) else case.status, response.status);
        }
        cache.endPoll();
    }
}

test "GitHub conditional REST cache revalidates active heads after more changes than slots" {
    const a = std.testing.allocator;
    var cache = Cache.init(a);
    defer cache.clear();
    const tag = "\"active\"";
    const shared = "/repos/a/b/pulls/7";
    var reply: Response = .{ .status = 200, .etag = @constCast(tag), .body = @constCast("{}") };
    try cache.store(shared, reply);
    const changes = cache.entries.len + 2;
    for (0..changes) |head| {
        var buffer: [80]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "/repos/a/b/actions/runs?head_sha={x:0>40}", .{head});
        if (head + 1 == changes) reply.body = @constCast("{\"total_count\":0,\"workflow_runs\":[]}");
        try cache.store(path, reply);
        cache.endPoll();
        for ([_]Text{ shared, path }) |key| {
            try std.testing.expectEqualStrings(tag, cache.request(key).validator() orelse return error.MissingValidator);
            var fresh: Response = .{ .status = 304, .body = &.{} };
            defer fresh.deinit(a);
            try cache.accept(a, key, &fresh);
            if (std.mem.eql(u8, key, path)) try std.testing.expectEqualStrings(reply.body, fresh.body);
        }
        try std.testing.expect(cache.retained() <= max_bytes);
    }
}

test "GitHub conditional REST cache evicts the least recently used pages to stay within the byte budget" {
    const a = std.testing.allocator;
    var cache = Cache.init(a);
    defer cache.clear();
    const big = try a.alloc(u8, Response.max_body);
    defer a.free(big);
    @memset(big, 'a');
    var response: Response = .{ .status = 200, .etag = try a.dupe(u8, "\"tag\""), .body = big };
    defer a.free(response.etag.?);
    for ([_]Text{ "/small", "/big", "/medium" }, [_]usize{ 64, big.len, big.len - 32 }) |path, length| {
        response.body = big[0..length];
        try cache.accept(a, path, &response);
        try std.testing.expect(cache.request("/small").reuse(.shared) != null);
        try std.testing.expect(cache.retained() <= max_bytes);
    }
    cache.endPoll();
    try std.testing.expect(cache.request("/small").validator() != null);
    try std.testing.expect(cache.request("/big").validator() == null);
    try std.testing.expect(cache.request("/medium").validator() != null);
    response.body = big[0..128];
    try cache.accept(a, "/big", &response);
    try std.testing.expect(cache.request("/big").reuse(.shared) != null);
    try std.testing.expect(cache.request("/big").reuse(.fresh) == null);
    try std.testing.expectEqualStrings("\"tag\"", cache.request("/big").validator().?);
    cache.endPoll();
    try std.testing.expect(cache.request("/big").validator() != null);
    const room = max_bytes - cache.retained() - "/fill".len - response.etag.?.len;
    response.body = big[0..room];
    try cache.store("/fill", response);
    try std.testing.expectEqual(max_bytes, cache.retained());
    var updated: Response = .{ .status = 304, .body = &.{}, .link = try a.dupe(u8, "new link") };
    defer updated.deinit(a);
    try cache.accept(a, "/big", &updated);
    try std.testing.expectEqualStrings("new link", updated.link.?);
    try std.testing.expect(cache.retained() <= max_bytes);
}
