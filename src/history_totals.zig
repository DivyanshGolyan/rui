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

/// Totals at the compaction base the request replays from.
pub const Base = struct {
    /// Item bytes before the base's anchor item: older output is compacted away.
    items: u64,
    /// Result totals at the base's admission.
    results: u64,
    result_parts: u64,
};

/// Input not yet in history that the next call will carry.
pub const Pending = struct { bytes: u64 = 0, parts: u64 = 0 };

pub const Measure = struct {
    totals: Totals,
    /// Totals through the measured call's last item; null when no call measured this request.
    covered: ?Totals,
    base: ?Base,
    pending: Pending,
};

/// How entries are weighed: `plain` refuses to weigh non-text pieces (answers null);
/// `parts` replaces the entries' stored bytes of non-text pieces (manifest) with their
/// weighed text equivalent.
pub const Weighing = union(enum) { plain, parts: struct { manifest: u64, text: u64 } };

pub fn uncovered(m: Measure, weighing: Weighing) ?u64 {
    const covered = m.covered orelse Totals{};
    const base = m.base orelse Base{ .items = 0, .results = 0, .result_parts = 0 };
    const entry_parts = m.totals.entry_parts - covered.entry_parts;
    const result_parts = m.totals.result_parts - @max(covered.result_parts, base.result_parts);
    const entries = m.totals.entry - covered.entry;
    const weighed_entries = switch (weighing) {
        .plain => if (entry_parts != 0 or result_parts != 0 or m.pending.parts != 0) return null else entries,
        .parts => |parts| entries - parts.manifest + parts.text,
    };
    const items = m.totals.item -| @max(covered.item, base.items);
    const results = m.totals.result -| @max(covered.result, base.results);
    return weighed_entries + items + results + m.pending.bytes;
}

test "uncovered bytes count what the measured call did not see" {
    var totals: Totals = .{};
    totals.add(.{ .entry = .{ .bytes = 100 } });
    totals.add(.{ .item = 40 });
    totals.add(.{ .rejection = 5 });
    totals.add(.{ .result = .{ .bytes = 7 } });
    const covered = totals;
    totals.add(.{ .entry = .{ .bytes = 10 } });
    totals.add(.{ .item = 4 });
    totals.add(.{ .result = .{ .bytes = 3 } });
    const cases = [_]struct { covered: ?Totals, base: ?Base, pending: Pending, want: u64 }{
        .{ .covered = null, .base = null, .pending = .{}, .want = 169 },
        .{ .covered = covered, .base = null, .pending = .{}, .want = 17 },
        .{ .covered = covered, .base = null, .pending = .{ .bytes = 9 }, .want = 26 },
        .{ .covered = null, .base = .{ .items = 30, .results = 12, .result_parts = 0 }, .pending = .{}, .want = 110 + 14 + 3 },
        .{ .covered = covered, .base = .{ .items = 42, .results = 0, .result_parts = 0 }, .pending = .{}, .want = 10 + 2 + 3 },
    };
    for (cases) |case| try std.testing.expectEqual(@as(?u64, case.want), uncovered(.{ .totals = totals, .covered = case.covered, .base = case.base, .pending = case.pending }, .plain));
}

test "plain weighing refuses non-text pieces the measured call did not see; parts weighing swaps their bytes" {
    var totals: Totals = .{};
    totals.add(.{ .entry = .{ .bytes = 500, .part = true } });
    const covered = totals;
    try std.testing.expectEqual(@as(?u64, 0), uncovered(.{ .totals = totals, .covered = covered, .base = null, .pending = .{} }, .plain));
    try std.testing.expectEqual(@as(?u64, null), uncovered(.{ .totals = totals, .covered = null, .base = null, .pending = .{} }, .plain));
    try std.testing.expectEqual(@as(?u64, null), uncovered(.{ .totals = covered, .covered = covered, .base = null, .pending = .{ .bytes = 3, .parts = 1 } }, .plain));
    var later = covered;
    later.add(.{ .result = .{ .bytes = 9, .part = true } });
    try std.testing.expectEqual(@as(?u64, null), uncovered(.{ .totals = later, .covered = covered, .base = null, .pending = .{} }, .plain));
    try std.testing.expectEqual(@as(?u64, 500 - 480 + 20), uncovered(.{ .totals = totals, .covered = null, .base = null, .pending = .{} }, .{ .parts = .{ .manifest = 480, .text = 20 } }));
}
