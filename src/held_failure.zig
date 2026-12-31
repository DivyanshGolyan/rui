const std = @import("std");
const View = @import("submission_core.zig").View;
const submission = @import("submission_state.zig");
const session_notice = @import("session_notice.zig");

pub fn Hold(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Kept = struct { key: [36]u8, state: submission.State, bar: session_notice.Failure };

        kept: ?Kept = null,
        text: [capacity]u8 = undefined,

        pub fn compose(self: *Self) std.Io.Writer {
            self.kept = null;
            return .fixed(&self.text);
        }

        pub fn hold(self: *Self, submitted: [36]u8, state: submission.State, words: []const u8) void {
            self.kept = .{ .key = submitted, .state = state, .bar = .{ .say = .attention(words), .key = .discard } };
        }

        pub fn release(self: *Self) void {
            self.kept = null;
        }

        pub fn original(self: *const Self, view: ?View) ?session_notice.Held {
            const held = view orelse return null;
            const failure = self.current(held.key, held.state);
            return .{ .kind = held.kind, .state = held.state, .failure = if (failure) |kept| kept.bar else null };
        }

        pub fn current(self: *const Self, submitted: [36]u8, state: submission.State) ?Kept {
            const kept = self.kept orelse return null;
            return if (kept.state == state and std.mem.eql(u8, &kept.key, &submitted)) kept else null;
        }
    };
}

test "a held failure shows only while its submission stays in the state it failed in" {
    var failures: Hold(32) = .{};
    const failed: [36]u8 = @splat('a');
    const other: [36]u8 = @splat('b');
    try std.testing.expect(failures.current(failed, .rejected) == null);
    var writer = failures.compose();
    try writer.writeAll("Input rejected");
    failures.hold(failed, .rejected, writer.buffered());
    try std.testing.expectEqualStrings("Input rejected", failures.current(failed, .rejected).?.bar.say.words);
    try std.testing.expect(failures.current(other, .rejected) == null);
    try std.testing.expect(failures.current(failed, .not_started) == null);
    failures.release();
    try std.testing.expect(failures.current(failed, .rejected) == null);
    failures.hold(failed, .rejected, "static");
    _ = failures.compose();
    try std.testing.expect(failures.current(failed, .rejected) == null);
}

test "a refusal is cleared with /discard" {
    var failures: Hold(32) = .{};
    const failed: [36]u8 = @splat('a');
    failures.hold(failed, .rejected, "Input rejected: busy");
    const refused = failures.current(failed, .rejected).?;
    try std.testing.expectEqual(session_notice.Key.discard, refused.bar.key);
    try std.testing.expectEqualStrings("Input rejected: busy", refused.bar.say.words);
}
