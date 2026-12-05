//! The failure bar a rejected or failed submission leaves: kept only while that submission is
//! still in the state it failed in. Pure: no allocator, no I/O.

const std = @import("std");
const submission = @import("submission_state.zig");
const session_notice = @import("session_notice.zig");

/// A submission's failure, which the bar keeps only while that submission is still in the state it
/// failed in.
pub fn Hold(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Kept = struct { key: [36]u8, state: submission.State, bar: session_notice.Failure, page: ?[]const u8 = null };

        kept: ?Kept = null,
        /// Where a failure's words are composed; the kept bar and page may point into it.
        text: [capacity]u8 = undefined,

        /// Releases the kept failure, whose words may point into the buffer this composes over.
        pub fn compose(self: *Self) std.Io.Writer {
            self.kept = null;
            return .fixed(&self.text);
        }

        pub fn hold(self: *Self, kept: Kept) void {
            self.kept = kept;
        }

        pub fn release(self: *Self) void {
            self.kept = null;
        }

        /// The kept failure, while the `submitted` submission is still in `state`.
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
    failures.hold(.{ .key = failed, .state = .rejected, .bar = .{ .say = .attention(writer.buffered()), .key = .discard } });
    try std.testing.expectEqualStrings("Input rejected", failures.current(failed, .rejected).?.bar.say.words);
    try std.testing.expect(failures.current(other, .rejected) == null);
    try std.testing.expect(failures.current(failed, .not_started) == null);
    failures.release();
    try std.testing.expect(failures.current(failed, .rejected) == null);
    failures.hold(.{ .key = failed, .state = .rejected, .bar = .{ .say = .attention("static"), .key = .discard } });
    _ = failures.compose();
    try std.testing.expect(failures.current(failed, .rejected) == null);
}
