const std = @import("std");
const Request = @import("Request.zig");
const Transport = @import("Transport.zig");
const Connection = @import("Connection.zig");
const post = @import("post.zig");
const reply = @import("reply.zig");
const tool_name = @import("../tool_name.zig");
const shape = @import("../tool_schema.zig");
const document = @import("../codecs/json_document.zig");
const stderr = @import("../stderr.zig");

const Listing = @This();

pub const Entry = struct {
    name: []const u8,
    description: ?[]const u8,
    input_schema: []const u8,
};

const Capture = @import("AnswerCapture.zig");
pub const Backing = Capture.Storage;

pub fn testingBacking() Backing {
    const Counter = struct {
        var used: std.atomic.Value(u64) = .init(0);
    };
    return .{ .io = std.testing.io, .directory = "", .action = 1, .catalog = true, .budget = .{ .used = &Counter.used, .limit = std.math.maxInt(u64) } };
}

pub const Catalog = struct {
    allocator: std.mem.Allocator,
    backing: Backing,
    entries: std.ArrayList(Entry) = .empty,
    pages: std.ArrayList(Capture.Mapping) = .empty,

    pub fn init(allocator: std.mem.Allocator, backing: Backing) Catalog {
        return .{ .allocator = allocator, .backing = backing };
    }

    fn clear(self: *Catalog) void {
        for (self.pages.items) |page| page.deinit();
        self.pages.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
    }

    pub fn deinit(self: *Catalog) void {
        self.clear();
        self.pages.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }
};

pub const Storage = struct {
    catalog: *Catalog,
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
    http: struct { server: Transport.Server, request: Request = undefined, capture: Capture = undefined },
    stdio: struct { connection: *Connection, ticket: Connection.Ticket = undefined },
},
page_open: bool,
cursors: std.StringHashMapUnmanaged(void) = .empty,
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
        .left_out = 0,
        .ttl_ms = null,
    };
    storage.catalog.clear();
    try self.openPage(null);
}

pub fn deinit(self: *Listing, now_ms: u64) void {
    self.closePage(now_ms);
    self.cursors.deinit(self.storage.catalog.allocator);
    self.cursors = .empty;
}

fn closePage(self: *Listing, now_ms: u64) void {
    if (!self.page_open) return;
    switch (self.current) {
        .http => |*http| {
            http.request.deinit();
            http.capture.reset();
        },
        .stdio => |*stdio| stdio.connection.discard(stdio.ticket, now_ms),
    }
    self.page_open = false;
}

pub fn httpClient(self: *const Listing) ?*Transport {
    return if (self.page_open and self.current == .http) self.current.http.server.transport else null;
}

pub fn authRefusal(self: *const Listing) ?@import("auth_machine.zig").Refusal {
    if (!self.page_open or self.current != .http) return null;
    return self.current.http.request.authRefusal();
}

pub fn entries(self: *const Listing) []const Entry {
    return self.storage.catalog.entries.items;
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
            http.capture = .init(self.storage.catalog.backing, self.storage.answer, 0);
            http.request.capture = &http.capture;
        },
        .stdio => |*stdio| stdio.ticket = try stdio.connection.queueWithStorage(.{ .list = cursor }, self.storage.catalog.backing),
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
                .failed, .interrupted => return .unavailable,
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
        const cursor = try self.take(result);
        self.closePage(now_ms);
        try self.openPage(cursor orelse return .listed);
    }
}

fn take(self: *Listing, result: []const u8) Error!?[]const u8 {
    const list = reply.readList(result) catch return error.BadSchema;
    self.ttl_ms = list.shortestTtl(self.ttl_ms);
    if (list.next_cursor) |cursor| if (self.cursors.contains(cursor)) return error.RepeatedCursor;
    return self.stage(list) catch error.NoRoom;
}

noinline fn stage(self: *Listing, list: reply.ListPage) !?[]const u8 {
    const catalog = self.storage.catalog;
    const allocator = catalog.allocator;
    var buffer: [8192]u8 = undefined;
    var page = Capture.init(catalog.backing, &buffer, 0);
    defer page.reset();
    const writer = page.sink();
    const Span = struct { name: usize, description: ?usize, end: usize };
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);
    var tools = reply.Tools.init(list);
    while (tools.next()) |listed| switch (listed) {
        .left_out => |left| self.leave(left.name, "bad definition"),
        .tool => |tool| {
            var name_buffer: [tool_name.max_remote_bytes]u8 = undefined;
            const name = listedName(tool.name, &name_buffer) orelse {
                self.leave(tool.name, "bad definition");
                continue;
            };
            shape.writeSchema(writer, tool.input_schema) catch |err| switch (err) {
                error.WriteFailed => return err,
                error.NameTaken, error.Malformed => {
                    self.leave(name, "bad definition");
                    continue;
                },
            };
            try writer.writeAll(name);
            if (tool.description) |text| try writer.writeAll(text);
            try spans.append(allocator, .{ .name = name.len, .description = if (tool.description) |d| d.len else null, .end = @intCast(page.progress().received) });
        },
    };
    if (list.next_cursor) |cursor| try writer.writeAll(cursor);
    try catalog.entries.ensureUnusedCapacity(allocator, spans.items.len);
    try catalog.pages.ensureUnusedCapacity(allocator, 1);
    const mapping = try page.seal(.mapped);
    catalog.pages.appendAssumeCapacity(mapping);
    const bytes: []const u8 = mapping.bytes;
    var start: usize = 0;
    for (spans.items) |span| {
        const desc = span.end - (span.description orelse 0);
        const name = desc - span.name;
        catalog.entries.appendAssumeCapacity(.{ .name = bytes[name..desc], .description = if (span.description != null) bytes[desc..span.end] else null, .input_schema = bytes[start..name] });
        start = span.end;
    }
    if (list.next_cursor == null) return null;
    const kept = bytes[start..];
    try self.cursors.putNoClobber(allocator, kept, {});
    return kept;
}

fn leave(self: *Listing, name: ?[]const u8, reason: []const u8) void {
    self.left_out += 1;
    stderr.diagnostic("rui: MCP server {s}: tool {s} left out: {s}\n", .{ self.label, name orelse "(unnamed)", reason });
}

fn listedName(written: []const u8, buffer: *[tool_name.max_remote_bytes]u8) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    document.writeDecoded(&writer, written) catch return null;
    const name = writer.buffered();
    return if (tool_name.validRemote(name)) name else null;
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
    catalog: Catalog = .init(std.testing.allocator, testingBacking()),
    answer: [1024]u8 = undefined,
    request: [1024]u8 = undefined,
    token: [64]u8 = undefined,

    fn storage(self: *TestRoom) Storage {
        return .{ .catalog = &self.catalog, .answer = &self.answer, .request = &self.request, .token = &self.token };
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
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqualStrings("write", listing.entries()[0].name);
}

test "a listing rejects a cursor cycle and fails on scratch exhaustion" {
    var cycle: Script = .{ .reply = pageOf("", "a"), .more = &.{ numberedPage(2, "", "b"), numberedPage(3, "", "a") } };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectError(error.RepeatedCursor, run(&cycle, room.storage(), &listing));
    const tiny = room.storage();
    tiny.catalog.backing.budget.limit = 0;
    var script: Script = .{ .reply = pageOf("", "a") };
    try std.testing.expectError(error.NoRoom, run(&script, tiny, &listing));
}

test "a listing collects tools across pages and shapes their schemas" {
    var script: Script = .{ .reply = pageOf(search, "p2"), .more = &.{numberedPage(2, write, null)} };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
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
    defer room.catalog.deinit();
    var listing: Listing = .{
        .client = .{ .name = "rui", .version = "test" },
        .label = "docs",
        .storage = room.storage(),
        .current = undefined,
        .page_open = false,
        .left_out = std.math.maxInt(u32) - 1,
        .ttl_ms = null,
    };
    defer listing.deinit(0);
    try std.testing.expectEqualStrings("more", (try listing.take("{\"tools\":[null,{}],\"nextCursor\":\"more\"}")).?);
    try std.testing.expect(try listing.take("{\"tools\":[false]}") == null);
    try std.testing.expectEqual(@as(u64, 4_294_967_297), listing.leftOut());
}

test "MCP tool names are decoded while bad definitions are left out and counted" {
    const escaped =
        \\{"name":"get\u005fweather","inputSchema":{"type":"object"}},
    ;
    const bad = "{\"name\":\"has/slash\",\"inputSchema\":{\"type\":\"object\"}},{\"inputSchema\":{}},";
    var script: Script = .{ .reply = pageOf(bad ++ escaped ++ write, null) };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(2, listing.entries().len);
    try std.testing.expectEqualStrings("get_weather", listing.entries()[0].name);
    try std.testing.expectEqualStrings("write", listing.entries()[1].name);
    try std.testing.expectEqual(@as(u64, 2), listing.leftOut());
}

test "a tool whose schema is malformed is left out and its siblings are kept" {
    const malformed = "{\"name\":\"bad\",\"description\":\"x\",\"inputSchema\":{\"properties\":[]}},{\"name\":\"worse\",\"inputSchema\":{\"required\":\"q\"}},";
    var script: Script = .{ .reply = pageOf(malformed ++ write, null) };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 1), listing.entries().len);
    try std.testing.expectEqualStrings("write", listing.entries()[0].name);
    try std.testing.expectEqual(@as(u64, 2), listing.leftOut());
    try document.check(listing.entries()[0].input_schema);
}

test "two tools of one name are both listed; the merge leaves both out" {
    var script: Script = .{ .reply = pageOf(write ++ "," ++ write, null) };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 2), listing.entries().len);
    try std.testing.expectEqual(@as(u64, 0), listing.leftOut());
}

test "a schema that already names the description property leaves that tool out" {
    const taken = "{\"name\":\"t\",\"inputSchema\":{\"properties\":{\"rui_call_description\":{}}}}";
    var script: Script = .{ .reply = pageOf(taken ++ "," ++ write, null) };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectEqual(Outcome.listed, try run(&script, room.storage(), &listing));
    try std.testing.expectEqual(@as(usize, 1), listing.entries().len);
    try std.testing.expectEqual(@as(u64, 1), listing.leftOut());
}

test "a JSON-RPC error or a bad status leaves the server unavailable" {
    const failure = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32603,\"message\":\"down\"}}");
    var room: TestRoom = .{};
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    var rpc: Script = .{ .reply = failure };
    try std.testing.expectEqual(Outcome.unavailable, try run(&rpc, room.storage(), &listing));
    var status: Script = .{ .reply = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n" };
    try std.testing.expectEqual(Outcome.unavailable, try run(&status, room.storage(), &listing));
}

test "a listing fails if its entry allocation fails" {
    var script: Script = .{ .reply = pageOf(write, null) };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var room: TestRoom = .{ .catalog = .init(failing.allocator(), testingBacking()) };
    defer room.catalog.deinit();
    var listing: Listing = undefined;
    try std.testing.expectError(error.NoRoom, run(&script, room.storage(), &listing));
}

test "EXR-70 a listing keeps the smallest positive ttlMs over its pages" {
    const first = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ttlMs\":300000,\"nextCursor\":\"p2\",\"tools\":[" ++ search ++ "]}}");
    const second = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"ttlMs\":120000,\"tools\":[" ++ write ++ "]}}");
    var script: Script = .{ .reply = first, .more = &.{second} };
    var room: TestRoom = .{};
    defer room.catalog.deinit();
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
    defer room.catalog.deinit();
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

test "MCP discovery outlives page reuse beyond four MiB and releases scratch after a refused page" {
    var used: std.atomic.Value(u64) = .init(0);
    var room: TestRoom = .{};
    room.catalog.backing.budget = .{ .used = &used, .limit = 6 * 1024 * 1024 };
    {
        defer room.catalog.deinit();
        var listing: Listing = .{
            .client = .{ .name = "rui", .version = "test" },
            .label = "docs",
            .storage = room.storage(),
            .current = undefined,
            .page_open = false,
            .left_out = 0,
            .ttl_ms = null,
        };
        defer listing.deinit(0);
        const page = try std.testing.allocator.alloc(u8, 65 * 1024);
        defer std.testing.allocator.free(page);
        for (0..65) |index| {
            var out: std.Io.Writer = .fixed(page);
            try out.print("{{\"tools\":[{{\"name\":\"item{d}\",\"description\":\"", .{index});
            try out.splatByteAll('x', 64 * 1024);
            try out.print("\",\"inputSchema\":{{}}}}],\"nextCursor\":\"p{d}\"}}", .{index});
            _ = try listing.take(out.buffered());
        }
        @memset(page, 0);
        const charged = used.load(.acquire);
        try std.testing.expect(charged > 4 * 1024 * 1024);
        room.catalog.backing.budget.limit = charged;
        try std.testing.expectError(error.NoRoom, listing.take("{\"tools\":[" ++ write ++ "]}"));
        try std.testing.expectEqual(charged, used.load(.acquire));
        try std.testing.expectEqual(65, listing.entries().len);
        try std.testing.expectEqualStrings("item0", listing.entries()[0].name);
        try std.testing.expectEqualStrings("item64", listing.entries()[64].name);
        for (listing.entries()) |entry| {
            try std.testing.expectEqual(64 * 1024, entry.description.?.len);
            try std.testing.expect(std.mem.allEqual(u8, entry.description.?, 'x'));
            try document.check(entry.input_schema);
        }
    }
    try std.testing.expectEqual(0, used.load(.acquire));
}

test "MCP tool names use decoded JSON strings for identity and byte limits" {
    const full = @as([tool_name.max_remote_bytes]u8, @splat('a'));
    const Row = struct { written: []const u8, name: ?[]const u8 };
    for ([_]Row{
        .{ .written = "a\\u002eb", .name = "a.b" },
        .{ .written = "Get_Weather-2", .name = "Get_Weather-2" },
        .{ .written = "Get\\u005fWeather\\u002d2", .name = "Get_Weather-2" },
        .{ .written = @as([tool_name.max_remote_bytes - 1]u8, @splat('a')) ++ "\\u0061", .name = &full },
        .{ .written = full ++ "\\u0061", .name = null },
        .{ .written = "", .name = null },
        .{ .written = "bad name", .name = null },
        .{ .written = "bad\\u0020name", .name = null },
        .{ .written = "bad\\nname", .name = null },
    }) |row| {
        var buffer: [tool_name.max_remote_bytes]u8 = undefined;
        try std.testing.expectEqualDeep(row.name, listedName(row.written, &buffer));
    }
}

test "MCP listing reports the challenge at settlement regardless of body completion" {
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"denied\"}}";
    const Case = struct { status: u16, header: []const u8 = "", want: ?@import("auth_machine.zig").Refusal = null };
    const End = enum { complete, interrupted, stalled, capture_failed };
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    for ([_]Case{
        .{ .status = 401, .want = .unauthorized },
        .{ .status = 403, .header = "WWW-Authenticate: Bearer error=insufficient_scope, scope=write\r\n", .want = .{ .insufficient_scope = "write" } },
        .{ .status = 403, .header = "WWW-Authenticate: Bearer error=insufficient_scope\r\n", .want = .{ .insufficient_scope = null } },
        .{ .status = 403, .header = "WWW-Authenticate: Bearer error=invalid_token, scope=write\r\n" },
        .{ .status = 403 },
        .{ .status = 400 },
    }) |case| {
        for (std.enums.values(End)) |end| {
            errdefer std.debug.print("HTTP {d}, {s}\n", .{ case.status, @tagName(end) });
            const length = body.len + @as(usize, @intFromBool(end == .interrupted or end == .stalled));
            var buffer: [512]u8 = undefined;
            const wire = try std.fmt.bufPrint(&buffer, "HTTP/1.1 {d} Refused\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ case.status, case.header, length, body });
            var script: Script = .{ .reply = wire, .gate_request = @intFromBool(end == .stalled) };
            try script.start();
            defer script.stop();
            var room: TestRoom = .{};
            defer room.catalog.deinit();
            var storage = room.storage();
            if (end == .capture_failed) {
                storage.answer = storage.answer[0..1];
                storage.catalog.backing.budget.limit = 0;
            }
            var listing: Listing = undefined;
            try listing.init(.{ .http = try transport.testingServer(script.port, "t") }, "test", .{ .name = "rui", .version = "test" }, storage);
            defer listing.deinit(0);
            var sent = false;
            for (0..1000) |_| {
                const outcome = listing.advance(0) catch |err| {
                    if (end != .capture_failed or err != error.AnswerTooLarge) return err;
                    break;
                };
                if (end == .stalled) {
                    try std.testing.expect(outcome == .waiting);
                    if (listing.progress().received != 0) break;
                    if (!sent) sent = script.sendGated(wire);
                } else if (outcome != .waiting) {
                    try std.testing.expect(end != .capture_failed and outcome == .unavailable);
                    break;
                }
                transport.wait(10);
            } else return error.ConnectionLost;
            try std.testing.expectEqualDeep(case.want, listing.authRefusal());
        }
    }
}
