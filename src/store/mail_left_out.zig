const std = @import("std");
const Key = @import("session_mail.zig").Key;
const stderr = @import("../stderr.zig");

keys: std.AutoHashMapUnmanaged(Key, void) = .empty,

pub fn add(self: *@This(), key: Key) !void {
    try self.keys.put(std.heap.c_allocator, key, {});
    if (std.meta.eql(key, Key.results(key.target))) {
        stderr.print("rui: held results for Session {s} are left out until Rui restarts\n", .{&key.target});
    } else stderr.print("rui: mail from Session {s} to Session {s} is left out until Rui restarts\n", .{ &key.sender, &key.target });
}

pub fn deinit(self: *@This()) void {
    self.keys.deinit(std.heap.c_allocator);
}
