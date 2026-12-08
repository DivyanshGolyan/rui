//! The failure bar a rejected or failed submission leaves: kept only while that submission is
//! still in the state it failed in. Pure: no allocator, no I/O.

const std = @import("std");
const submission = @import("submission_state.zig");
const session_notice = @import("session_notice.zig");

pub const Failure = union(enum) {
    /// The Host refused the submission; the words say why.
    refused: []const u8,
    /// The environment was too large to send; the page, when composed, names its largest variables.
    too_large: ?[]const u8,
};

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

        /// Keeps `failure` for the `submitted` submission while it stays in `state`. A refusal is
        /// cleared with /discard; a too-large environment points at details naming its largest variables.
        pub fn hold(self: *Self, submitted: [36]u8, state: submission.State, failure: Failure) void {
            self.kept = .{ .key = submitted, .state = state, .bar = switch (failure) {
                .refused => |words| .{ .say = .attention(words), .key = .discard },
                .too_large => session_notice.Failure{ .say = session_notice.too_large, .key = .status },
            }, .page = switch (failure) {
                .refused => null,
                .too_large => |page| page,
            } };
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
    failures.hold(failed, .rejected, .{ .refused = writer.buffered() });
    try std.testing.expectEqualStrings("Input rejected", failures.current(failed, .rejected).?.bar.say.words);
    try std.testing.expect(failures.current(other, .rejected) == null);
    try std.testing.expect(failures.current(failed, .not_started) == null);
    failures.release();
    try std.testing.expect(failures.current(failed, .rejected) == null);
    failures.hold(failed, .rejected, .{ .refused = "static" });
    _ = failures.compose();
    try std.testing.expect(failures.current(failed, .rejected) == null);
}

test "a refusal is cleared with /discard, and a too-large environment points at its details" {
    var failures: Hold(32) = .{};
    const failed: [36]u8 = @splat('a');
    failures.hold(failed, .rejected, .{ .refused = "Input rejected: busy" });
    const refused = failures.current(failed, .rejected).?;
    try std.testing.expectEqual(session_notice.Key.discard, refused.bar.key);
    try std.testing.expectEqualStrings("Input rejected: busy", refused.bar.say.words);
    try std.testing.expectEqual(@as(?[]const u8, null), refused.page);
    failures.hold(failed, .not_started, .{ .too_large = "PATH 9 KiB" });
    const large = failures.current(failed, .not_started).?;
    try std.testing.expectEqual(session_notice.Key.status, large.bar.key);
    try std.testing.expectEqualStrings(session_notice.too_large.words, large.bar.say.words);
    try std.testing.expectEqualStrings("PATH 9 KiB", large.page.?);
}
