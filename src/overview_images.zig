//! The draft image store as the overview keeps it: the open store and its folder's path, whether a relaunch took it
//! over, and how many images the open chat's input held at the last draw. Runtime bookkeeping, not a person's choice.
const std = @import("std");
const draft_image_store = @import("draft_image_store.zig");
const handoff = @import("relaunch_handoff.zig");

const Self = @This();

/// Where pasted draft images are kept, named by digest; null without a home folder or when it could not be opened.
store: ?draft_image_store.Store = null,
folder: [std.Io.Dir.max_path_bytes]u8 = undefined,
folder_len: usize = 0,
/// Set once the store's descriptor is handed to the relaunched TUI, which then owns the folder and its lock.
handed: bool = false,
held: usize = 0,

/// Opens a fresh store under `home`, or takes over the one a relaunching TUI handed over; a failure leaves no store.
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

/// The store's folder, or empty without a store.
pub fn directory(self: *const Self) []const u8 {
    return self.folder[0..self.folder_len];
}

/// Records how many images the open chat's input holds now; true when that is fewer than at the last draw, so the
/// caller sweeps the store once for the image that was removed or sent.
pub fn dropped(self: *Self, count: usize) bool {
    defer self.held = count;
    return count < self.held;
}

/// The store as the relaunch hand-off names it: its owner and descriptor.
pub fn handoffValue(self: *const Self) ?handoff.ImageStore {
    const store = if (self.store) |*held| held else return null;
    return .{ .owner = &store.owner, .fd = store.descriptor() };
}

/// Keeps the store's descriptor open across the relaunch's exec; the relaunched TUI then owns the folder.
pub fn handOver(self: *Self) !void {
    const store = self.store orelse return;
    try store.handOver();
    self.handed = true;
}

/// Forgets the store, deleting its folder unless a relaunch took it over.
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
