const std = @import("std");
const listen = @import("mcp/listen.zig");
const relist = @import("mcp/relist.zig");
const Subscription = @import("mcp/Subscription.zig");
const Connection = @import("mcp/Connection.zig");
const reply = @import("mcp/reply.zig");
const mcp_servers = @import("server_mcp_settings.zig");

pub const Listen = struct {
    line: listen.Line = .{},
    cell: ?Cell = null,
    observed_ms: u64 = 0,

    const Cell = union(enum) {
        http: *Subscription,
        stdio: struct { connection: *Connection, ticket: Connection.Ticket },

        fn open(allocator: std.mem.Allocator, server: *const mcp_servers.Server, id: u64) ?Cell {
            return switch (server.link()) {
                .http => .{ .http = Subscription.open(allocator, server.sendable() orelse return null, mcp_servers.client, id) orelse return null },
                .connected => |connection| .{ .stdio = .{ .connection = connection, .ticket = connection.queue(.subscribe_tools) catch return null } },
                .probing, .unavailable => null,
            };
        }

        fn advance(self: Cell) ?listen.Event {
            return switch (self) {
                .http => |stream| stream.advance(),
                .stdio => |stream| event: {
                    if (stream.connection.takeNotice(stream.ticket)) |notice| break :event switch (notice) {
                        .acknowledged => |tools| .{ .acknowledged = .{ .subscription = null, .tools = tools } },
                        .tools_changed => .{ .tools_changed = null },
                    };
                    const completion = stream.connection.take(stream.ticket) orelse return null;
                    break :event switch (completion) {
                        .reply => |answer| received: {
                            var owned = answer;
                            defer owned.deinit();
                            const event = reply.readNotice(owned.bytes, owned.id) catch break :received .dropped;
                            break :received switch (event) {
                                .ended => .{ .ended = null },
                                .refused => event,
                                else => .dropped,
                            };
                        },
                        .lost => .dropped,
                    };
                },
            };
        }

        fn close(self: Cell, allocator: std.mem.Allocator, now_ms: u64) void {
            switch (self) {
                .http => |stream| stream.close(allocator),
                .stdio => |stream| stream.connection.discard(stream.ticket, now_ms),
            }
        }
    };

    pub fn discard(self: *Listen, allocator: std.mem.Allocator) void {
        if (self.cell) |cell| cell.close(allocator, self.observed_ms);
        self.* = .{};
    }

    pub fn service(self: *Listen, allocator: std.mem.Allocator, seed: u64, index: usize, server: *mcp_servers.Server, now_ms: u64, can_start: bool) bool {
        self.observed_ms = now_ms;
        var asked = false;
        while (self.cell) |cell| {
            const event = cell.advance() orelse break;
            if (self.line.step(event, now_ms, relist.mix(seed, index, self.line.opens, now_ms))) asked = true;
            self.settleCell(allocator);
        }
        if (self.cell != null and self.line.wakeAt() != null and now_ms >= self.line.wakeAt().?) {
            _ = self.line.step(.timed_out, now_ms, relist.mix(seed, index, self.line.opens, now_ms));
            self.settleCell(allocator);
        }
        const link = server.link();
        if (can_start and self.cell == null and (link == .http or link == .connected) and self.line.due(now_ms)) {
            const id = self.line.begin(now_ms);
            self.cell = Cell.open(allocator, server, id);
            if (self.cell == null) {
                _ = self.line.step(.dropped, now_ms, relist.mix(seed, index, self.line.opens, now_ms));
                self.settleCell(allocator);
            }
        }
        return asked;
    }

    pub fn wakeAt(self: *const Listen, server: *const mcp_servers.Server) ?u64 {
        const link = server.link();
        if (self.line.state == .off and link != .http and link != .connected) return null;
        return self.line.wakeAt();
    }

    pub fn reset(self: *Listen, allocator: std.mem.Allocator, reason: union(enum) { reprobe, reconnect: u64 }) void {
        switch (reason) {
            .reprobe => self.line.reprobe(),
            .reconnect => |now_ms| {
                self.observed_ms = now_ms;
                _ = self.line.step(.reconnect, now_ms, 0);
                self.settleCell(allocator);
            },
        }
    }

    fn settleCell(self: *Listen, allocator: std.mem.Allocator) void {
        if (self.line.holdsStream()) return;
        if (self.cell) |open| open.close(allocator, self.observed_ms);
        self.cell = null;
    }
};
