const std = @import("std");
const hs = @import("host_settings.zig");
const listen = @import("mcp/listen.zig");
const relist = @import("mcp/relist.zig");
const Subscription = @import("mcp/Subscription.zig");
const Connection = @import("mcp/Connection.zig");
const reply = @import("mcp/reply.zig");
const mcp_servers = @import("server_mcp_settings.zig");

pub const Listen = struct {
    pub const Asked = std.StaticBitSet(hs.max_mcp_servers);

    allocator: std.mem.Allocator,
    seed: u64,
    lines: [hs.max_mcp_servers]listen.Line = @splat(.{}),
    cells: [hs.max_mcp_servers]?Cell = @splat(null),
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

    pub fn init(allocator: std.mem.Allocator, seed: u64) Listen {
        return .{ .allocator = allocator, .seed = seed };
    }

    pub fn deinit(self: *Listen) void {
        for (&self.cells) |*cell| {
            if (cell.*) |open| open.close(self.allocator, self.observed_ms);
            cell.* = null;
        }
    }

    pub fn discard(self: *Listen, index: usize, last: usize) void {
        if (self.cells[index]) |cell| cell.close(self.allocator, self.observed_ms);
        self.cells[index] = self.cells[last];
        self.lines[index] = self.lines[last];
        self.cells[last] = null;
        self.lines[last] = .{};
    }

    pub fn service(self: *Listen, servers: []const *mcp_servers.Server, now_ms: u64) Asked {
        self.observed_ms = now_ms;
        var asked: Asked = .empty;
        for (0..servers.len) |index| {
            while (self.cells[index]) |cell| {
                const event = cell.advance() orelse break;
                if (self.lines[index].step(event, now_ms, self.seedFor(index, now_ms))) asked.set(index);
                self.settleCell(index);
            }
            if (self.cells[index] != null and self.lines[index].wakeAt() != null and now_ms >= self.lines[index].wakeAt().?) {
                _ = self.lines[index].step(.timed_out, now_ms, self.seedFor(index, now_ms));
                self.settleCell(index);
            }
            const server = servers[index];
            const link = server.link();
            if (self.cells[index] == null and (link == .http or link == .connected) and self.lines[index].due(now_ms)) {
                const id = self.lines[index].begin(now_ms);
                self.cells[index] = Cell.open(self.allocator, server, id);
                if (self.cells[index] == null) {
                    _ = self.lines[index].step(.dropped, now_ms, self.seedFor(index, now_ms));
                    self.settleCell(index);
                }
            }
        }
        return asked;
    }

    pub fn wakeAt(self: *const Listen, servers: []const *mcp_servers.Server) ?u64 {
        var earliest: ?u64 = null;
        for (self.lines[0..servers.len], servers) |*line, server| {
            const link = server.link();
            if (line.state == .off and link != .http and link != .connected) continue;
            const at = line.wakeAt() orelse continue;
            earliest = if (earliest) |current| @min(current, at) else at;
        }
        return earliest;
    }

    pub fn reset(self: *Listen, index: usize, reason: union(enum) { reprobe, reconnect: u64 }) void {
        switch (reason) {
            .reprobe => self.lines[index].reprobe(),
            .reconnect => |now_ms| {
                self.observed_ms = now_ms;
                _ = self.lines[index].step(.reconnect, now_ms, 0);
                self.settleCell(index);
            },
        }
    }

    pub fn state(self: *const Listen, index: usize) listen.State {
        return self.lines[index].state;
    }

    fn settleCell(self: *Listen, index: usize) void {
        if (self.lines[index].holdsStream()) return;
        if (self.cells[index]) |open| open.close(self.allocator, self.observed_ms);
        self.cells[index] = null;
    }

    fn seedFor(self: *const Listen, index: usize, now_ms: u64) u64 {
        return relist.mix(self.seed, index, self.lines[index].opens, now_ms);
    }
};
