const std = @import("std");
const view = @import("overview_view.zig");
const session_id = @import("session_id.zig");
const feed_window = @import("feed_window.zig");
const Window = @import("relaunch_handoff.zig").Window;
const Self = @This();

version: u8,
width: u16,
overview: view.Snapshot,
chat: ?Chat,

pub const Chat = struct {
    focus: @import("app_input.zig").WindowFocus,
    reading: ?ReadingPosition = null,
};

pub const ReadingPosition = struct {
    session: [session_id.bytes]u8,
    pin: feed_window.Feed.Pin,

    pub fn valid(self: ReadingPosition) bool {
        const key = self.pin.key;
        return session_id.valid(&self.session) and key.position > 0 and key.position <= std.math.maxInt(i64) and key.ordinal <= std.math.maxInt(i64);
    }
};

pub fn encode(self: Self, temporary: std.mem.Allocator) Window {
    return .{ .bytes = std.json.Stringify.valueAlloc(temporary, self, .{}) catch return .{} };
}

pub fn restore(gpa: std.mem.Allocator, window: Window, state: *view.State) ?struct { width: u16, chat: ?Chat } {
    if (window.bytes.len == 0 or window.bytes.len > Window.limit) return null;
    const parsed = std.json.parseFromSlice(Self, gpa, window.bytes, .{}) catch return null;
    defer parsed.deinit();
    const saved = parsed.value;
    if (saved.version != 1 or !saved.overview.valid()) return null;
    view.restore(state, saved.overview) catch return null;
    return .{ .width = saved.width, .chat = saved.chat };
}
