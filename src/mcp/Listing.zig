const std = @import("std");
const Request = @import("Request.zig");
const Transport = @import("Transport.zig");
const Connection = @import("Connection.zig");
const post = @import("post.zig");
const reply = @import("reply.zig");
const shape = @import("../tool_schema.zig");
const document = @import("../codecs/json_document.zig");
const stderr = @import("../stderr.zig");

const Listing = @This();

pub const max_name_bytes = 64;

pub const Entry = struct {
    name: []const u8,
    description: ?[]const u8,
    input_schema: []const u8,
};

pub const Storage = struct {
    entries: *std.array_list.Managed(Entry),
    arena: []u8,
    answer: []u8,
    request: []u8,
    token: []u8,
};

pub const Error = Request.Error || post.Error || error{
    RepeatedCursor,
    NoRoom,
    BadSchema,
};

pub const Outcome = union(enum) {
    waiting,
    listed,
    unavailable,
};

pub const Target = union(enum) { http: Transport.Server, stdio: *Connection };

client: post.Client,
label: []const u8,
storage: Storage,
current: union(enum) {
    http: struct { server: Transport.Server, request: Request = undefined },
    stdio: struct { connection: *Connection, ticket: Connection.Ticket = undefined },
},
page_open: bool,
auth_refusal: ?enum { unauthorized, insufficient_scope } = null,
cursors: std.StringHashMapUnmanaged(void) = .empty,
arena: std.heap.FixedBufferAllocator,
left_out: u64,
ttl_ms: ?u64,

pub fn init(self: *Listing, source: Target, label: []const u8, client: post.Client, storage: Storage) !void {
    const current: @FieldType(Listing, "current") = switch (source) {
        .http => |server| http: {
            const token = server.bearer_token;
            if (token.len > storage.token.len) return error.NoRoom;
            @memcpy(storage.token[0..token.len], token);
            var kept = server;
            kept.bearer_token = storage.token[0..token.len];
            break :http .{ .http = .{ .server = kept } };
        },
        .stdio => |connection| .{ .stdio = .{ .connection = connection } },
    };
    self.* = .{
        .client = client,
        .label = label,
        .storage = storage,
        .current = current,
        .page_open = false,
        .arena = .init(storage.arena),
        .left_out = 0,
        .ttl_ms = null,
    };
    storage.entries.clearRetainingCapacity();
    try self.openPage(null);
}

pub fn deinit(self: *Listing, now_ms: u64) void {
    if (!self.page_open) return;
    switch (self.current) {
        .http => |*http| http.request.deinit(),
        .stdio => |*stdio| stdio.connection.discard(stdio.ticket, now_ms),
    }
    self.page_open = false;
}

pub fn httpClient(self: *const Listing) ?*Transport {
    return if (self.page_open and self.current == .http) self.current.http.server.transport else null;
}

pub fn entries(self: *const Listing) []const Entry {
    return self.storage.entries.items;
}

pub fn leftOut(self: *const Listing) u64 {
    return self.left_out;
}

pub fn ttlMs(self: *const Listing) ?u64 {
    return self.ttl_ms;
}

pub const Progress = struct { pages: usize, received: usize };

pub fn progress(self: *const Listing) Progress {
    return .{
        .pages = self.cursors.count(),
        .received = switch (self.current) {
            .http => |*http| http.request.received,
            .stdio => 0,
        },
    };
}

pub fn partialReply(self: *const Listing) ?Connection.Activity {
    return switch (self.current) {
        .http => null,
        .stdio => |stdio| stdio.connection.partialReply(stdio.ticket),
    };
}

fn openPage(self: *Listing, cursor: ?[]const u8) !void {
    const id = self.cursors.count() + 1;
    switch (self.current) {
        .http => |*http| {
            var writer: std.Io.Writer = .fixed(self.storage.request);
            const request = post.writeList(&writer, http.server.bearer_token, self.client, id, cursor) catch |err| switch (err) {
                error.WriteFailed => return error.NoRoom,
                else => |other| return other,
            };
            try http.request.init(http.server, request, id, self.storage.answer);
        },
        .stdio => |*stdio| stdio.ticket = try stdio.connection.queue(.{ .list = cursor }),
    }
    self.page_open = true;
}

pub fn advance(self: *Listing, now_ms: u64) !Outcome {
    while (true) {
        var owned: ?Connection.OwnedReply = null;
        defer if (owned) |*answer| answer.deinit();
        const result = switch (self.current) {
            .http => |*http| switch (try http.request.advance()) {
                .waiting => return .waiting,
                .failed => |failure| {
                    self.auth_refusal = switch (failure.status) {
                        401 => .unauthorized,
                        403 => .insufficient_scope,
                        else => null,
                    };
                    return .unavailable;
                },
                .answered => |message| reply.ListPage.result(message),
            },
            .stdio => |*stdio| found: {
                const completion = stdio.connection.take(stdio.ticket) orelse return .waiting;
                self.page_open = false;
                switch (completion) {
                    .reply => |answer| {
                        owned = answer;
                        break :found reply.ListPage.answerResult(answer.answer());
                    },
                    .lost => return .unavailable,
                }
            },
        } orelse return .unavailable;
        const cursor = try self.take(result) orelse return .listed;
        self.deinit(now_ms);
        try self.openPage(cursor);
    }
}

fn take(self: *Listing, result: []const u8) Error!?[]const u8 {
    const list = reply.readList(result) catch return error.BadSchema;
    self.ttl_ms = list.shortestTtl(self.ttl_ms);
    var tools = reply.Tools.init(list);
    while (tools.next()) |listed| switch (listed) {
        .left_out => |left| self.leave(left.name, "bad definition"),
        .tool => |tool| try self.add(tool),
    };
    const cursor = list.next_cursor orelse return null;
    if (self.cursors.contains(cursor)) return error.RepeatedCursor;
    const kept = try self.copy(cursor);
    self.cursors.putNoClobber(self.arena.allocator(), kept, {}) catch return error.NoRoom;
    return kept;
}

fn leave(self: *Listing, name: ?[]const u8, reason: []const u8) void {
    self.left_out += 1;
    stderr.diagnostic("rui: MCP server {s}: tool {s} left out: {s}\n", .{ self.label, name orelse "(unnamed)", reason });
}

fn add(self: *Listing, tool: reply.Tool) Error!void {
    if (!functionName(tool.name)) {
        self.leave(tool.name, "bad definition");
        return;
    }
    const mark = self.arena.end_index;
    const name = try self.copy(tool.name);
    const description: ?[]const u8 = if (tool.description) |text| try self.copy(text) else null;
    const room = self.storage.arena[self.arena.end_index..];
    var writer: std.Io.Writer = .fixed(room);
    shape.writeSchema(&writer, tool.input_schema) catch |err| switch (err) {
        error.WriteFailed => return error.NoRoom,
        error.NameTaken, error.Malformed => {
            self.arena.end_index = mark;
            self.leave(tool.name, "bad definition");
            return;
        },
    };
    const schema = writer.buffered();
    self.arena.end_index += schema.len;
    self.storage.entries.append(.{ .name = name, .description = description, .input_schema = schema }) catch return error.NoRoom;
}

fn copy(self: *Listing, bytes: []const u8) Error![]const u8 {
    return self.arena.allocator().dupe(u8, bytes) catch error.NoRoom;
}

fn functionName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    return true;
}

const Script = @import("test_server.zig");

fn run(script: *Script, storage: Storage, listing: *Listing) !Outcome {
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    try listing.init(.{ .http = try transport.testingServer(script.port, "t") }, "test", .{ .name = "rui", .version = "test" }, storage);
    defer listing.deinit(0);
    for (0..1000) |_| {
        const outcome = try listing.advance(0);
        if (outcome != .waiting) return outcome;
        transport.wait(10);
    }
    return error.ConnectionLost;
}

const TestRoom = struct {
    entries: std.array_list.Managed(Entry) = .init(std.testing.allocator),
    arena: [2048]u8 = undefined,
    answer: [1024]u8 = undefined,
    request: [1024]u8 = undefined,
    token: [64]u8 = undefined,

    fn storage(self: *TestRoom) Storage {
        return .{ .entries = &self.entries, .arena = &self.arena, .answer = &self.answer, .request = &self.request, .token = &self.token };
    }
};

fn pageOf(comptime tools: []const u8, comptime cursor: ?[]const u8) []const u8 {
    return numberedPage(1, tools, cursor);
}

fn numberedPage(comptime id: usize, comptime tools: []const u8, comptime cursor: ?[]const u8) []const u8 {
    const next = if (cursor) |c| ",\"nextCursor\":\"" ++ c ++ "\"" else "";
    return Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":" ++ std.fmt.comptimePrint("{d}", .{id}) ++ ",\"result\":{\"tools\":[" ++ tools ++ "]" ++ next ++ "}}");
}

const search = "{\"name\":\"search\",\"description\":\"Find things\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}},\"required\":[\"q\"]},\"annotations\":{\"readOnlyHint\":true}}";
const write = "{\"name\":\"write\",\"inputSchema\":{\"type\":\"object\"}}";

test "a listing follows distinct cursors through empty pages until the last tool" {
    var more: [16][]const u8 = undefined;
    inline for (0..15) |i| more[i] = numberedPage(i + 2, "", std.fmt.comptimePrint("p{d}", .{i + 3}));
    more[15] = numberedPage(17, write, null);
    var script: Script = .{ .reply = pageOf("", "p2"), .more = &more };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqualStrings("write", listing.entries()[0].name);
}

test "a listing rejects a cursor cycle and exhausts only the supplied arena" {
    var cycle: Script = .{ .reply = pageOf("", "a"), .more = &.{ numberedPage(2, "", "b"), numberedPage(3, "", "a") } };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectError(error.RepeatedCursor, run(&cycle, room.storage(), &listing));
    var tiny = room.storage();
    tiny.arena = tiny.arena[0..1];
    var script: Script = .{ .reply = pageOf("", "a") };
    try std.testing.expectError(error.NoRoom, run(&script, tiny, &listing));
}

test "a listing collects tools across pages and shapes their schemas" {
    var script: Script = .{ .reply = pageOf(search, "p2"), .more = &.{numberedPage(2, write, null)} };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    const found = listing.entries();
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("search", found[0].name);
    try std.testing.expectEqualStrings("Find things", found[0].description.?);
    try std.testing.expect(std.mem.indexOf(u8, found[0].input_schema, "rui_call_description") != null);
    try document.check(found[0].input_schema);
    try std.testing.expectEqualStrings("write", found[1].name);
    try std.testing.expect(found[1].description == null);
    try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "\"cursor\":\"p2\"") != null);
}

test "MCP malformed tools accumulate across pages beyond 32 bits" {
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = .{
        .client = .{ .name = "rui", .version = "test" },
        .label = "docs",
        .storage = room.storage(),
        .current = undefined,
        .page_open = false,
        .arena = .init(&room.arena),
        .left_out = std.math.maxInt(u32) - 1,
        .ttl_ms = null,
    };
    try std.testing.expectEqualStrings("more", (try listing.take("{\"tools\":[null,{}],\"nextCursor\":\"more\"}")).?);
    try std.testing.expect(try listing.take("{\"tools\":[false]}") == null);
    try std.testing.expectEqual(@as(u64, 4_294_967_297), listing.leftOut());
}

test "a tool with a bad definition or name is left out and counted" {
    const bad = "{\"name\":\"has.dot\",\"inputSchema\":{\"type\":\"object\"}},{\"inputSchema\":{}},";
    var script: Script = .{ .reply = pageOf(bad ++ write, null) };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 1), listing.entries().len);
    try std.testing.expectEqual(@as(u64, 2), listing.leftOut());
}

test "a tool whose schema is malformed is left out and its siblings are kept" {
    const malformed = "{\"name\":\"bad\",\"description\":\"x\",\"inputSchema\":{\"properties\":[]}},{\"name\":\"worse\",\"inputSchema\":{\"required\":\"q\"}},";
    var script: Script = .{ .reply = pageOf(malformed ++ write, null) };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 1), listing.entries().len);
    try std.testing.expectEqualStrings("write", listing.entries()[0].name);
    try std.testing.expectEqual(@as(u64, 2), listing.leftOut());
    try std.testing.expectEqual(listing.entries()[0].name.ptr, @as([*]const u8, &room.arena));
}

test "two tools of one name are both listed; the merge leaves both out" {
    var script: Script = .{ .reply = pageOf(write ++ "," ++ write, null) };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 2), listing.entries().len);
    try std.testing.expectEqual(@as(u64, 0), listing.leftOut());
}

test "a schema that already names the description property leaves that tool out" {
    const taken = "{\"name\":\"t\",\"inputSchema\":{\"properties\":{\"rui_call_description\":{}}}}";
    var script: Script = .{ .reply = pageOf(taken ++ "," ++ write, null) };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 1), listing.entries().len);
    try std.testing.expectEqual(@as(u64, 1), listing.leftOut());
}

test "a JSON-RPC error or a bad status leaves the server unavailable" {
    const failure = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"down\"}}");
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    var rpc: Script = .{ .reply = failure };
    try std.testing.expectEqual(Outcome.unavailable, try run(&rpc, room.storage(), &listing));
    var status: Script = .{ .reply = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n" };
    try std.testing.expectEqual(Outcome.unavailable, try run(&status, room.storage(), &listing));
}

test "a listing fails if its entry allocation fails" {
    var script: Script = .{ .reply = pageOf(write, null) };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var room: TestRoom = .{ .entries = .init(failing.allocator()) };
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectError(error.NoRoom, run(&script, room.storage(), &listing));
}

test "EXR-70 a listing keeps the smallest positive ttlMs over its pages" {
    const first = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":300000,\"nextCursor\":\"p2\",\"tools\":[" ++ search ++ "]}}");
    const second = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ttlMs\":120000,\"tools\":[" ++ write ++ "]}}");
    var script: Script = .{ .reply = first, .more = &.{second} };
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(?u64, 120_000), listing.ttlMs());
}

test "every page carries the token the listing started with, whatever its source holds later" {
    var script: Script = .{ .reply = pageOf(search, "p2"), .more = &.{numberedPage(2, write, null)} };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    var room: TestRoom = .{};
    defer room.entries.deinit();
    var listing: Listing = undefined;
    var source = "access.one".*;
    try listing.init(.{ .http = try transport.testingServer(script.port, &source) }, "test", .{ .name = "rui", .version = "test" }, room.storage());
    defer listing.deinit(0);
    @memset(&source, 0);
    const outcome = for (0..1000) |_| {
        const step = try listing.advance(0);
        if (step != .waiting) break step;
        transport.wait(10);
    } else return error.ConnectionLost;
    try std.testing.expectEqual(Outcome.listed, outcome);
    const page_two = script.seen[0..script.seen_len];
    try std.testing.expect(std.mem.indexOf(u8, page_two, "\"cursor\":\"p2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page_two, "authorization: Bearer access.one\r\n") != null);
}
