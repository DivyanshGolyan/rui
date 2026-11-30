const std = @import("std");
const line_wire = @import("line_wire.zig");
const client = @import("client.zig");
const host_link = @import("host_link.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");

pub const input_bytes = line_wire.max_frame_bytes + line_wire.prefix_bytes;

/// Decides nothing: retry, timeout and reconnect belong to the core machine that owns the line.
pub const Line = struct {
    socket: std.posix.fd_t,
    input: [input_bytes]u8 = undefined,
    filled: usize = 0,
    closed: bool = false,

    pub fn fd(self: *const Line) std.posix.fd_t {
        return self.socket;
    }

    pub fn read(self: *Line) !usize {
        std.debug.assert(!self.closed);
        std.debug.assert(self.filled < self.input.len);
        const count = try client.readLine(self.socket, self.input[self.filled..]);
        self.filled += count;
        return count;
    }

    pub fn next(self: *Line) !?line_wire.ServerFrame {
        const frame = line_wire.nextFrame(self.input[0..self.filled]) catch |err| {
            self.close();
            return err;
        } orelse return null;
        // The payload points into the buffer, so parse before the buffer shifts.
        const parsed = line_wire.parseServer(frame.payload) catch |err| {
            self.close();
            return err;
        };
        const rest = self.filled - frame.consumed;
        std.mem.copyForwards(u8, self.input[0..rest], self.input[frame.consumed..self.filled]);
        self.filled = rest;
        return parsed;
    }

    pub fn watch(self: *Line, mode: line_wire.Watch, sessions: []const line_wire.Id) !void {
        var payload: [line_wire.max_frame_bytes]u8 = undefined;
        var frame: [input_bytes]u8 = undefined;
        const text = line_wire.formatWatch(mode, sessions, &payload);
        const length = line_wire.writeFrame(&frame, text);
        try client.writeLine(self.socket, frame[0..length]);
    }

    pub fn close(self: *Line) void {
        if (self.closed) return;
        self.closed = true;
        client.closeLine(self.socket);
    }
};

/// What a refused upgrade means for host_link.
pub fn refusal(failure: protocol_reply.ReadFailure) host_link.Refusal {
    if (failure.diagnostic.code.eql("line_capacity_exhausted")) return .capacity;
    if (failure.diagnostic.code.eql("host_instance_changed")) return .instance_changed;
    if (failure.status == 404) return .no_line_route;
    return .other;
}

pub const Opened = union(enum) {
    line: Line,
    refused: protocol_reply.ReadFailure,
};

/// Opens a line; `requests`' cancellation and `until` bound the connect, the upgrade and its answer.
pub fn open(requests: client.Requests, until: ?i128, socket: []const u8, instance: ?*const protocol.InstanceId, use: line_wire.Use) !Opened {
    const fd = try client.connectLine(requests, socket, until);
    errdefer client.closeLine(fd);
    try client.sendLineUpgrade(requests, fd, instance, use, until);
    return switch (try client.readLineUpgrade(requests, fd, until)) {
        .switched => .{ .line = .{ .socket = fd } },
        .refused => |failure| blk: {
            client.closeLine(fd);
            break :blk .{ .refused = failure };
        },
    };
}
