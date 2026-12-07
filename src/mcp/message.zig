const std = @import("std");
const document = @import("../codecs/json_document.zig");

pub const protocol_version = "2026-07-28";

pub const Client = struct {
    name: []const u8,
    version: []const u8,
};

pub const Caller = struct {
    session_id: []const u8,
    parent_session_id: ?[]const u8,
    root_session_id: []const u8,
    turn_id: []const u8,
    /// The Session's app metadata in force when the calling Operation was admitted (#1654): a validated flat JSON
    /// object, written unchanged under `dev.rui/sessionMetadata`.
    metadata: ?[]const u8 = null,
};

/// The per-request capabilities Rui declares: none, or the tasks extension, which lets a
/// server answer with a task handle (`io.modelcontextprotocol/tasks`).
pub const Capabilities = enum {
    none,
    tasks,

    fn json(self: Capabilities) []const u8 {
        return switch (self) {
            .none => "{}",
            .tasks => "{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}",
        };
    }
};

fn writeMeta(writer: *std.Io.Writer, client: Client) std.Io.Writer.Error!void {
    return writeMetaWith(writer, client, .none);
}

fn writeMetaWith(writer: *std.Io.Writer, client: Client, capabilities: Capabilities) std.Io.Writer.Error!void {
    try writer.writeAll("\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"" ++ protocol_version ++ "\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":");
    try writer.writeAll(capabilities.json());
    try writer.writeAll(",\"io.modelcontextprotocol/clientInfo\":{\"name\":");
    try document.writeString(writer, client.name);
    try writer.writeAll(",\"version\":");
    try document.writeString(writer, client.version);
    try writer.writeByte('}');
}

pub const Discover = struct {
    client: Client,
    id: u64,

    pub fn write(self: Discover, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"server/discover\",\"params\":{{", .{self.id});
        try writeMeta(writer, self.client);
        try writer.writeAll("}}}");
    }

    pub fn length(self: Discover) usize {
        var counter: std.Io.Writer.Discarding = .init(&.{});
        self.write(&counter.writer) catch unreachable;
        return @intCast(counter.fullCount());
    }
};

pub fn writeCancellation(writer: *std.Io.Writer, id: u64) std.Io.Writer.Error!void {
    try writer.print("{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}", .{id});
}

pub const List = struct {
    client: Client,
    id: u64,
    cursor: ?[]const u8,

    pub fn write(self: List, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{", .{self.id});
        try writeMeta(writer, self.client);
        try writer.writeByte('}');
        if (self.cursor) |cursor| try writer.print(",\"cursor\":\"{s}\"", .{cursor});
        try writer.writeAll("}}");
    }

    pub fn length(self: List) usize {
        var counter: std.Io.Writer.Discarding = .init(&.{});
        self.write(&counter.writer) catch unreachable;
        return @intCast(counter.fullCount());
    }
};

pub const Listen = struct {
    client: Client,
    id: u64,

    pub fn write(self: Listen, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"subscriptions/listen\",\"params\":{{", .{self.id});
        try writeMeta(writer, self.client);
        try writer.writeByte('}');
        try writer.writeAll(",\"notifications\":{\"toolsListChanged\":true}}}");
    }

    pub fn length(self: Listen) usize {
        var counter: std.Io.Writer.Discarding = .init(&.{});
        self.write(&counter.writer) catch unreachable;
        return @intCast(counter.fullCount());
    }
};

pub const Call = struct {
    client: Client,
    id: u64,
    name: []const u8,
    arguments: []const u8,
    caller: Caller,

    pub fn write(self: Call, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const caller = self.caller;
        try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{", .{self.id});
        // Every call may become a task: an HTTP server gets no discover to learn it once.
        try writeMetaWith(writer, self.client, .tasks);
        try writer.writeAll(",\"dev.rui/sessionId\":");
        try document.writeString(writer, caller.session_id);
        if (caller.parent_session_id) |parent| {
            try writer.writeAll(",\"dev.rui/parentSessionId\":");
            try document.writeString(writer, parent);
        }
        try writer.writeAll(",\"dev.rui/rootSessionId\":");
        try document.writeString(writer, caller.root_session_id);
        try writer.writeAll(",\"dev.rui/turnId\":");
        try document.writeString(writer, caller.turn_id);
        if (caller.metadata) |metadata| {
            try writer.writeAll(",\"dev.rui/sessionMetadata\":");
            try writer.writeAll(metadata);
        }
        try writer.writeAll("},\"name\":");
        try document.writeString(writer, self.name);
        try writer.writeAll(",\"arguments\":");
        try writer.writeAll(self.arguments);
        try writer.writeAll("}}");
    }

    pub fn length(self: Call) usize {
        var counter: std.Io.Writer.Discarding = .init(&.{});
        self.write(&counter.writer) catch unreachable;
        return @intCast(counter.fullCount());
    }
};

/// `tasks/get` or `tasks/cancel` for one task. `task_id` is the escaped string contents
/// the server sent, written back unchanged.
pub const Task = struct {
    pub const Method = enum {
        get,
        cancel,

        pub fn name(self: Method) []const u8 {
            return switch (self) {
                .get => "tasks/get",
                .cancel => "tasks/cancel",
            };
        }
    };

    client: Client,
    id: u64,
    method: Method,
    task_id: []const u8,

    pub fn write(self: Task, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{{", .{ self.id, self.method.name() });
        try writeMetaWith(writer, self.client, .tasks);
        try writer.print("}},\"taskId\":\"{s}\"}}}}", .{self.task_id});
    }

    pub fn length(self: Task) usize {
        var counter: std.Io.Writer.Discarding = .init(&.{});
        self.write(&counter.writer) catch unreachable;
        return @intCast(counter.fullCount());
    }
};

test "a task request names the task and declares the tasks extension" {
    const client: Client = .{ .name = "rui", .version = "test-version" };
    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}}";
    var buf: [1024]u8 = undefined;
    inline for (.{ .{ Task.Method.get, "tasks/get" }, .{ Task.Method.cancel, "tasks/cancel" } }) |case| {
        var writer: std.Io.Writer = .fixed(&buf);
        const task: Task = .{ .client = client, .id = 4, .method = case[0], .task_id = "t\\u002d1" };
        try task.write(&writer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"" ++ case[1] ++ "\",\"params\":{" ++ meta ++ ",\"taskId\":\"t\\u002d1\"}}", writer.buffered());
        try std.testing.expectEqual(writer.buffered().len, task.length());
        try document.check(writer.buffered());
    }
}

test "MCP message bodies preserve request bytes independently of transport" {
    const client: Client = .{ .name = "rui", .version = "test-version" };
    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}";
    const tasks_meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"," ++
        "\"io.modelcontextprotocol/clientCapabilities\":{\"extensions\":{\"io.modelcontextprotocol/tasks\":{}}}," ++
        "\"io.modelcontextprotocol/clientInfo\":{\"name\":\"rui\",\"version\":\"test-version\"}";
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const list: List = .{ .client = client, .id = 2, .cursor = "page\\u0032" };
    try list.write(&writer);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{" ++ meta ++ "},\"cursor\":\"page\\u0032\"}}", writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, list.length());
    writer = .fixed(&buf);
    const listen: Listen = .{ .client = client, .id = 1 };
    try listen.write(&writer);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscriptions/listen\",\"params\":{" ++ meta ++ "},\"notifications\":{\"toolsListChanged\":true}}}", writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, listen.length());
    writer = .fixed(&buf);
    const call: Call = .{ .client = client, .id = 9, .name = "execute_sql", .arguments = "{\"q\":\"select \\\"1\\\"\"}", .caller = .{ .session_id = "child", .parent_session_id = "parent", .root_session_id = "root", .turn_id = "turn" } };
    try call.write(&writer);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{" ++ tasks_meta ++ ",\"dev.rui/sessionId\":\"child\",\"dev.rui/parentSessionId\":\"parent\",\"dev.rui/rootSessionId\":\"root\",\"dev.rui/turnId\":\"turn\"},\"name\":\"execute_sql\",\"arguments\":{\"q\":\"select \\\"1\\\"\"}}}", writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, call.length());
    writer = .fixed(&buf);
    const tagged: Call = .{ .client = client, .id = 10, .name = "map", .arguments = "{}", .caller = .{ .session_id = "root", .parent_session_id = null, .root_session_id = "root", .turn_id = "turn", .metadata = "{\"drift/map\":\"1234\"}" } };
    try tagged.write(&writer);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{" ++ tasks_meta ++ ",\"dev.rui/sessionId\":\"root\",\"dev.rui/rootSessionId\":\"root\",\"dev.rui/turnId\":\"turn\",\"dev.rui/sessionMetadata\":{\"drift/map\":\"1234\"}},\"name\":\"map\",\"arguments\":{}}}", writer.buffered());
    try std.testing.expectEqual(writer.buffered().len, tagged.length());
}
