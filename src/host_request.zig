const std = @import("std");
const protocol = @import("protocol.zig");

pub const Request = struct {
    discovery: bool,
    store: []const u8,
    expected_store: []const u8,
    asked: ?protocol.InstanceId,
    host: protocol.InstanceId,
    needs_instance: bool,

    pub fn admit(request: Request) error{ WrongStoreIdentity, HostInstanceChanged, HostInstanceRequired }!void {
        const store_omitted = request.discovery and request.store.len == 0;
        if (!store_omitted and !std.mem.eql(u8, request.store, request.expected_store)) return error.WrongStoreIdentity;
        try sameInstance(request.asked, request.host);
        if (request.needs_instance and request.asked == null) return error.HostInstanceRequired;
    }
};

pub fn sameInstance(asked: ?protocol.InstanceId, host: protocol.InstanceId) error{HostInstanceChanged}!void {
    if (asked) |id| if (!std.mem.eql(u8, &id, &host)) return error.HostInstanceChanged;
}

test "a request reaches this Host's Store only by naming it, except a discovery that omits it, then only on the instance it names, and a route that needs the instance must name it" {
    const host: protocol.InstanceId = @splat(0xab);
    const other: protocol.InstanceId = @splat(0xcd);
    const store = "/canonical/sqlite";
    const Row = struct { discovery: bool = false, store: []const u8 = store, asked: ?protocol.InstanceId = null, needs_instance: bool = false, want: anyerror!void };
    for ([_]Row{
        .{ .want = {} },
        .{ .discovery = true, .want = {} },
        .{ .discovery = true, .store = "", .want = {} },
        .{ .store = "", .want = error.WrongStoreIdentity },
        .{ .store = "wrong-identity", .want = error.WrongStoreIdentity },
        .{ .discovery = true, .store = "wrong-identity", .want = error.WrongStoreIdentity },
        .{ .store = "/canonical/sqlite/", .want = error.WrongStoreIdentity },
        .{ .store = "wrong-identity", .asked = other, .needs_instance = true, .want = error.WrongStoreIdentity },
        .{ .asked = host, .want = {} },
        .{ .asked = other, .want = error.HostInstanceChanged },
        .{ .asked = other, .needs_instance = true, .want = error.HostInstanceChanged },
        .{ .discovery = true, .store = "", .asked = other, .want = error.HostInstanceChanged },
        .{ .needs_instance = true, .want = error.HostInstanceRequired },
        .{ .discovery = true, .store = "", .needs_instance = true, .want = error.HostInstanceRequired },
        .{ .asked = host, .needs_instance = true, .want = {} },
    }) |row| try std.testing.expectEqual(row.want, (Request{
        .discovery = row.discovery,
        .store = row.store,
        .expected_store = store,
        .asked = row.asked,
        .host = host,
        .needs_instance = row.needs_instance,
    }).admit());
}
