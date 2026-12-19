const vaxis = @import("vaxis");
const Chord = @This();

code: u21,
mods: vaxis.Key.Modifiers = .{},

pub const page_up: []const Chord = &.{ .{ .code = vaxis.Key.page_up }, .{ .code = vaxis.Key.page_up, .mods = .{ .shift = true } } };
pub const page_down: []const Chord = &.{ .{ .code = vaxis.Key.page_down }, .{ .code = vaxis.Key.page_down, .mods = .{ .shift = true } } };

pub fn matchesAny(key: vaxis.Key, choices: []const Chord) bool {
    for (choices) |chord| if (key.matchExact(chord.code, chord.mods)) return true;
    return false;
}
