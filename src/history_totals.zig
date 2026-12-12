//! Running byte totals of a Session's request history, and how many of those bytes the
//! newest measured call did not see. Context pressure compares that uncovered count with
//! the model's limit before a call is admitted.
const std = @import("std");

/// Bytes appended to the request history so far, by how pressure bounds them.
/// Entries are user input, instructions, skills and AGENTS.md; items are model output;
/// results are rejected-call text and Action results. `*_parts` count non-text pieces.
pub const Totals = struct {
    entry: u64 = 0,
    entry_parts: u64 = 0,
    item: u64 = 0,
    result: u64 = 0,
    result_parts: u64 = 0,

    pub fn add(self: *Totals, piece: Piece) void {
        switch (piece) {
            .entry => |sized| {
                self.entry += sized.bytes;
                self.entry_parts += @intFromBool(sized.part);
            },
            .item => |bytes| self.item += bytes,
            .rejection => |bytes| self.result += bytes,
            .result => |sized| {
                self.result += sized.bytes;
                self.result_parts += @intFromBool(sized.part);
            },
        }
    }

    pub fn plus(self: Totals, more: Totals) Totals {
        return .{
            .entry = self.entry + more.entry,
            .entry_parts = self.entry_parts + more.entry_parts,
            .item = self.item + more.item,
            .result = self.result + more.result,
            .result_parts = self.result_parts + more.result_parts,
        };
    }
};

pub const Sized = struct { bytes: u64, part: bool = false };

pub const Piece = union(enum) { entry: Sized, item: u64, rejection: u64, result: Sized };

/// Input not yet in history that the next call will carry.
pub const Pending = struct { bytes: u64 = 0, parts: u64 = 0 };

/// What the request replays from: `covered` is the measured call's last item position
/// (0 when no call measured this request), `frontier` the compaction base's admission
/// position (0 without a base), and `snapshot` the totals through `covered`.
pub const Coverage = struct { covered: u64, frontier: u64, snapshot: ?Totals };

pub const Uncovered = union(enum) {
    /// The totals cannot answer: the base is newer than the measured call, or no
    /// snapshot was kept at the measured call.
    unknown,
    /// A non-text piece the measured call did not see needs the parts-aware weighing.
    parts,
    bytes: u64,
};

/// Bytes the next request carries beyond what the measured call saw. Output items older
/// than the base's anchor are compacted away, but every anchor sits at or before
/// `covered` once `covered >= frontier`, so the snapshot alone bounds every kind.
pub fn uncovered(totals: Totals, coverage: Coverage, pending: Pending) Uncovered {
    if (coverage.frontier > coverage.covered) return .unknown;
    const seen: Totals = if (coverage.covered == 0) .{} else coverage.snapshot orelse return .unknown;
    if (totals.entry < seen.entry or totals.item < seen.item or totals.result < seen.result or
        totals.entry_parts < seen.entry_parts or totals.result_parts < seen.result_parts) return .unknown;
    if (totals.entry_parts != seen.entry_parts or totals.result_parts != seen.result_parts or pending.parts != 0) return .parts;
    return .{ .bytes = (totals.entry - seen.entry) + (totals.item - seen.item) + (totals.result - seen.result) + pending.bytes };
}

test "uncovered bytes count what the measured call did not see" {
    var totals: Totals = .{};
    totals.add(.{ .entry = .{ .bytes = 100 } });
    totals.add(.{ .item = 40 });
    totals.add(.{ .rejection = 5 });
    totals.add(.{ .result = .{ .bytes = 7 } });
    const seen = totals;
    totals.add(.{ .entry = .{ .bytes = 10 } });
    totals.add(.{ .item = 4 });
    totals.add(.{ .result = .{ .bytes = 3 } });
    const cases = [_]struct { coverage: Coverage, pending: Pending, want: Uncovered }{
        .{ .coverage = .{ .covered = 0, .frontier = 0, .snapshot = null }, .pending = .{}, .want = .{ .bytes = 169 } },
        .{ .coverage = .{ .covered = 0, .frontier = 0, .snapshot = seen }, .pending = .{ .bytes = 1 }, .want = .{ .bytes = 170 } },
        .{ .coverage = .{ .covered = 9, .frontier = 0, .snapshot = seen }, .pending = .{}, .want = .{ .bytes = 17 } },
        .{ .coverage = .{ .covered = 9, .frontier = 9, .snapshot = seen }, .pending = .{ .bytes = 9 }, .want = .{ .bytes = 26 } },
        .{ .coverage = .{ .covered = 9, .frontier = 4, .snapshot = seen }, .pending = .{}, .want = .{ .bytes = 17 } },
        .{ .coverage = .{ .covered = 9, .frontier = 10, .snapshot = seen }, .pending = .{}, .want = .unknown },
        .{ .coverage = .{ .covered = 0, .frontier = 3, .snapshot = null }, .pending = .{}, .want = .unknown },
        .{ .coverage = .{ .covered = 9, .frontier = 0, .snapshot = null }, .pending = .{}, .want = .unknown },
        .{ .coverage = .{ .covered = 9, .frontier = 0, .snapshot = totals }, .pending = .{}, .want = .{ .bytes = 0 } },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, uncovered(totals, case.coverage, case.pending));
    try std.testing.expectEqual(Uncovered.unknown, uncovered(seen, .{ .covered = 9, .frontier = 0, .snapshot = totals }, .{}));
}

test "non-text pieces the measured call did not see need the parts-aware weighing" {
    var totals: Totals = .{};
    totals.add(.{ .entry = .{ .bytes = 500, .part = true } });
    const seen = totals;
    const at: Coverage = .{ .covered = 5, .frontier = 0, .snapshot = seen };
    try std.testing.expectEqual(Uncovered{ .bytes = 0 }, uncovered(totals, at, .{}));
    try std.testing.expectEqual(Uncovered.parts, uncovered(totals, .{ .covered = 0, .frontier = 0, .snapshot = null }, .{}));
    try std.testing.expectEqual(Uncovered.parts, uncovered(totals, at, .{ .bytes = 3, .parts = 1 }));
    var later = seen;
    later.add(.{ .result = .{ .bytes = 9, .part = true } });
    try std.testing.expectEqual(Uncovered.parts, uncovered(later, at, .{}));
    later = seen;
    later.add(.{ .rejection = 9 });
    try std.testing.expectEqual(Uncovered{ .bytes = 9 }, uncovered(later, at, .{}));
}
