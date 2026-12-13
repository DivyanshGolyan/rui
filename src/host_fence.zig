const std = @import("std");
const protocol = @import("protocol.zig");
const Bounded = protocol.Bounded;

pub const Cause = struct {
    phase: Bounded(64),
    detail: Bounded(144),

    pub fn init(phase: []const u8, detail: []const u8) Cause {
        return .{ .phase = Bounded(64).from(phase) catch unreachable, .detail = Bounded(144).from(detail) catch unreachable };
    }

    pub fn next(self: *const Cause) []const u8 {
        return if (std.mem.startsWith(u8, self.detail.slice(), "Disk full (ENOSPC)"))
            "Free disk space, run rui host pause, then rui host start. Inspect saved requests before retrying."
        else
            "Resolve the cleanup failure, run rui host pause, then rui host start. Inspect saved requests before retrying.";
    }
};

pub const Status = struct {
    store: Bounded(protocol.max_store_bytes),
    instance: protocol.InstanceId,
    cause: Cause,

    pub fn refusal(self: *const Status) @import("start_report.zig").Failure {
        var buffer: [@import("start_report.zig").max_refusal_message_bytes]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "Host fenced during {s}: {s}. {s}", .{ self.cause.phase.slice(), self.cause.detail.slice(), self.cause.next() }) catch
            std.fmt.bufPrint(&buffer, "{s}: {s}. See rui host status.", .{ self.cause.phase.slice(), self.cause.detail.slice() }) catch unreachable;
        return .init(.store_locked, text);
    }
};

const shape = .{ "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"host_unavailable\",\"code\":\"dispatch_fenced\",\"store\":", protocol.Hole{ .string = protocol.max_store_bytes }, ",\"instance\":\"", protocol.Hole{ .hex = 16 }, "\",\"phase\":", protocol.Hole{ .string = 64 }, ",\"detail\":", protocol.Hole{ .string = 144 }, "}" };
pub const max_bytes = protocol.shapeBytes(shape);

pub fn render(out: protocol.JsonOut, store: []const u8, instance: protocol.InstanceId, cause: Cause) !void {
    try out.appendShape(shape, .{ store, instance, cause.phase.slice(), cause.detail.slice() });
}

pub fn parse(body: []const u8, expected: ?[]const u8) ?Status {
    if (body.len > max_bytes) return null;
    var memory: [max_bytes * 2]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const reply = std.json.parseFromSliceLeaky(struct {
        version: []const u8,
        type: []const u8,
        code: []const u8,
        store: []const u8,
        instance: []const u8,
        phase: []const u8,
        detail: []const u8,
    }, fixed.allocator(), body, .{}) catch return null;
    const eql = std.mem.eql;
    if (!eql(u8, reply.version, protocol.wire_version) or !eql(u8, reply.type, "host_unavailable") or !eql(u8, reply.code, "dispatch_fenced")) return null;
    if (expected) |store| {
        if (!eql(u8, store, reply.store)) return null;
    } else if (!@import("store_id.zig").valid(reply.store)) return null;
    if (reply.phase.len == 0 or reply.detail.len == 0) return null;
    return .{
        .store = Bounded(protocol.max_store_bytes).from(reply.store) catch return null,
        .instance = protocol.parseInstanceId(reply.instance) catch return null,
        .cause = .{ .phase = Bounded(64).from(reply.phase) catch return null, .detail = Bounded(144).from(reply.detail) catch return null },
    };
}
