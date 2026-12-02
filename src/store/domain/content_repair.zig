const std = @import("std");
const rsql = @import("../rsql.zig");
const store_check = @import("../store_check.zig");
const content_domain = @import("content.zig");
const transition = @import("../transition.zig");

/// Content rows recreated per transaction. The open-time repair repeats the transition until one finds nothing.
/// Small because the marker bytes live in the transition until commit, and a transition holds at most 1 KiB.
pub const batch = 8;
const marker_capacity = 48;

const MissingRow = struct { content_id: rsql.Positive };

fn missingRead(comptime sql: []const u8) type {
    @setEvalBranchQuota(100_000_000);
    return rsql.Read(.{
        .sql = sql,
        .Args = struct {},
        .Row = MissingRow,
        .cardinality = .each,
    });
}

const missing_reads: []const type = blk: {
    @setEvalBranchQuota(100_000_000);
    var result: []const type = &.{};
    for (store_check.missing_content_sqls) |sql| result = result ++ .{missingRead(sql)};
    break :blk result;
};

/// Collects up to `batch` distinct missing ids. Once full, it returns false, so the remaining reads stop after one row.
const Batch = struct {
    ids: [batch]u64 = undefined,
    count: usize = 0,

    pub fn visit(self: *Batch, row: *const MissingRow) bool {
        if (self.count == batch) return false;
        const id = row.content_id.get();
        if (std.mem.indexOfScalar(u64, self.ids[0..self.count], id) == null) {
            self.ids[self.count] = id;
            self.count += 1;
        }
        return self.count < batch;
    }
};

/// Recreates each content row that a reference still names but the content table lacks, holding a plain-text marker in
/// place of the bytes that were lost. Result is the number of rows restored by this transaction.
pub const Repair = struct {
    pub const rounds = transition.rounds(.{ .find = .{.branch} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .find;
    pub const Input = struct {};
    pub const Result = u64;
    pub const Ordinary = error{};
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    found: Batch = .{},
    // The queued content writes read these bytes at commit, so they live in the transition until then.
    markers: [batch][marker_capacity]u8 = undefined,

    pub fn step(t: *Repair, r: *transition.Round(Repair), ran: ?rounds.At) !transition.Next(Repair) {
        _ = ran orelse {
            t.found.count = 0;
            inline for (missing_reads) |Read| r.readEach(Read, .{}, batch, &t.found);
            return .{ .round = .find };
        };
        if (t.found.count == 0) return .{ .done = 0 };
        for (t.found.ids[0..t.found.count], 0..) |id, slot| {
            const text = try std.fmt.bufPrint(&t.markers[slot], "[removed content {d}]", .{id});
            var value: content_domain.Import = .ofBytes(text, false);
            content_domain.insertAt(r, id, &value);
            r.writeContent(id, text);
        }
        return .commit;
    }

    pub fn committed(t: *const Repair) Result {
        return t.found.count;
    }
};
