const std = @import("std");
const draft_image_store = @import("draft_image_store.zig");
const handoff = @import("relaunch_handoff.zig");

const Self = @This();

store: ?draft_image_store.Store = null,
folder: [std.Io.Dir.max_path_bytes]u8 = undefined,
folder_len: usize = 0,
handed: bool = false,
held: usize = 0,

pub fn open(self: *Self, io: std.Io, home: []const u8, inherited: ?handoff.ImageStore) void {
    const store = (if (inherited) |held| draft_image_store.Store.inherit(io, home, held.owner, held.fd) else draft_image_store.Store.open(io, home)) catch |err| {
        std.log.warn("opening the draft image store: {}", .{err});
        return;
    };
    const path = store.path(io, &self.folder) catch |err| {
        std.log.warn("naming the draft image store: {}", .{err});
        store.remove(io) catch {};
        return;
    };
    self.folder_len = path.len;
    self.store = store;
}

pub fn directory(self: *const Self) []const u8 {
    return self.folder[0..self.folder_len];
}

pub fn dropped(self: *Self, count: usize) bool {
    defer self.held = count;
    return count < self.held;
}

pub fn handoffValue(self: *const Self) ?handoff.ImageStore {
    const store = if (self.store) |*held| held else return null;
    return .{ .owner = &store.owner, .fd = store.descriptor() };
}

pub fn handOver(self: *Self) !void {
    const store = self.store orelse return;
    try store.handOver();
    self.handed = true;
}

pub fn close(self: *Self, io: std.Io) void {
    const store = self.store orelse return;
    self.store = null;
    if (self.handed) return;
    store.remove(io) catch |err| std.log.warn("removing the draft image store: {}", .{err});
}

test "a drop is counted once, against the images held at the last draw" {
    var images: Self = .{};
    try std.testing.expect(!images.dropped(2));
    try std.testing.expect(!images.dropped(2));
    try std.testing.expect(images.dropped(1));
    try std.testing.expect(!images.dropped(1));
    try std.testing.expect(!images.dropped(3));
    try std.testing.expectEqualStrings("", images.directory());
    try std.testing.expectEqual(null, images.handoffValue());
}
