const std = @import("std");
const client = @import("rui_client");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(std.heap.c_allocator);
    defer std.heap.c_allocator.free(args);
    if (args.len == 2 and std.mem.eql(u8, args[1], "layout")) {
        var buffer: [128]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buffer, "activity page={d} cursor={d} bytes (fixed owned values)\n", .{ @sizeOf(client.protocol_reply.ActivityPage), @sizeOf(client.protocol_reply.ActivityCursor) }));
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "limits")) {
        const Facts = @FieldType(client.protocol_reply.ActivityPage, "facts");
        const CallActivity = @FieldType(@typeInfo(@FieldType(Facts, "aggregates")).optional.child, "call_activity");
        var buffer: [64]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buffer, "{d}\n", .{CallActivity.max_entries}));
        return;
    }
    const requests: client.Requests = .{ .io = init.io };
    if (args.len == 8 and std.mem.eql(u8, args[1], "page")) {
        const reply = try requests.activityPage(.{ .selected = args[2] }, args[3], .{
            .end = if (std.mem.eql(u8, args[4], "null")) null else try std.fmt.parseInt(u64, args[4], 10),
            .position = try std.fmt.parseInt(u64, args[5], 10),
            .ordinal = if (std.mem.eql(u8, args[6], "null")) null else try std.fmt.parseInt(u64, args[6], 10),
            .direction = std.meta.stringToEnum(@FieldType(client.protocol_reply.ActivityCursor, "direction"), args[7]) orelse return error.InvalidArguments,
        });
        const page = switch (reply) {
            .page => |page| page,
            .failure => return error.ActivityUnavailable,
        };
        var buffer: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buffer);
        try out.interface.writeAll("{\"page\":");
        try client.activity_reply.writePage(&out.interface, &page.facts);
        try out.interface.writeAll(",\"next\":");
        try std.json.Stringify.value(page.continuation(), .{}, &out.interface);
        try out.interface.writeByte('}');
        try out.interface.flush();
    } else if (args.len == 6 and std.mem.eql(u8, args[1], "content")) {
        if (try requests.readActivityContent(.{ .selected = args[2] }, args[3], try std.fmt.parseInt(u64, args[4], 10), try std.fmt.parseInt(u64, args[5], 10), null, std.Io.File.stdout()) != null) return error.ActivityUnavailable;
    } else if (args.len == 5 and std.mem.eql(u8, args[1], "prefix")) {
        var buffer: [4096]u8 = undefined;
        switch (try requests.readActivityPrefix(.{ .selected = args[2] }, args[3], try std.fmt.parseInt(u64, args[4], 10), &buffer)) {
            .line => |line| try std.Io.File.stdout().writeStreamingAll(init.io, line),
            .failure => return error.ActivityUnavailable,
        }
    } else return error.InvalidArguments;
}
