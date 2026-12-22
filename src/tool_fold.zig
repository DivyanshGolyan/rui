const std = @import("std");
const Text = @import("TerminalText.zig");
const protocol = @import("protocol.zig");

pub const heading_uri = "rui-tool";
pub const row_uri = "rui-tool-row";
pub const row_marker = Text.link_open ++ row_uri ++ Text.link_end ++ Text.link_close;
pub const input_uri = "rui-tool-input";
pub const output_uri = "rui-tool-output";
pub const heading_marker = Text.link_open ++ heading_uri ++ Text.link_end ++ Text.link_close;
pub const input_marker = Text.link_open ++ input_uri ++ Text.link_end ++ Text.link_close;
pub const output_marker = Text.link_open ++ output_uri ++ Text.link_end ++ Text.link_close;
pub const Marker = enum {
    heading,
    row,
    input,
    output,

    pub fn of(uri: []const u8) ?Marker {
        if (std.mem.eql(u8, uri, heading_uri)) return .heading;
        if (std.mem.eql(u8, uri, row_uri)) return .row;
        if (std.mem.eql(u8, uri, input_uri)) return .input;
        if (std.mem.eql(u8, uri, output_uri)) return .output;
        return null;
    }
};

pub const Side = enum {
    input,
    output,

    pub fn marker(side: Side) []const u8 {
        return switch (side) {
            .input => input_marker,
            .output => output_marker,
        };
    }
};

pub const Parts = struct {
    input: bool = false,
    output: bool = false,

    pub fn of(self: Parts, side: Side) bool {
        return switch (side) {
            .input => self.input,
            .output => self.output,
        };
    }

    pub fn with(self: Parts, side: Side, open: bool) Parts {
        var next = self;
        switch (side) {
            .input => next.input = open,
            .output => next.output = open,
        }
        return next;
    }
};

pub const Group = struct {
    first: usize,
    last: usize,
    count: u64,
    seconds: u64,
};

pub const Row = struct {
    length: usize = 1,
    at: u64 = 0,
    joins_group: bool = false,
};

pub const Rows = struct {
    context: *const anyopaque,
    count: usize,
    rowFn: *const fn (context: *const anyopaque, index: usize) Row,

    pub fn row(self: Rows, index: usize) Row {
        return self.rowFn(self.context, index);
    }

    pub fn of(items: []const Row) Rows {
        return .{ .context = @ptrCast(items.ptr), .count = items.len, .rowFn = struct {
            fn get(context: *const anyopaque, index: usize) Row {
                const base: [*]const Row = @ptrCast(@alignCast(context));
                return base[index];
            }
        }.get };
    }
};

fn shownBefore(entries: Rows, index: usize) ?usize {
    var i = index;
    while (i > 0) {
        i -= 1;
        if (entries.row(i).length != 0) return i;
    }
    return null;
}

pub fn stepSeconds(entries: Rows, index: usize) u64 {
    const before = shownBefore(entries, index) orelse return 0;
    return entries.row(index).at -| entries.row(before).at;
}

const Run = struct {
    first: usize,
    last: usize,
    group: ?Group,
};

pub const Runs = struct {
    found: ?Run = null,

    pub fn groupAround(self: *Runs, entries: Rows, index: usize) ?Group {
        if (index >= entries.count) return null;
        const here = entries.row(index);
        if (here.length == 0 or !here.joins_group) return null;
        if (self.found) |run| if (index >= run.first and index <= run.last) return run.group;
        const run = runThrough(entries, index);
        self.found = run;
        return run.group;
    }
};

pub fn groupAround(entries: Rows, index: usize) ?Group {
    var runs: Runs = .{};
    return runs.groupAround(entries, index);
}

fn runThrough(entries: Rows, index: usize) Run {
    var first = index;
    var back = index;
    while (back > 0) {
        back -= 1;
        const prior = entries.row(back);
        if (prior.length == 0) continue;
        if (!prior.joins_group) break;
        first = back;
    }
    var last = index;
    var forward = index + 1;
    while (forward < entries.count) : (forward += 1) {
        const next = entries.row(forward);
        if (next.length == 0) continue;
        if (!next.joins_group) break;
        last = forward;
    }
    var count: u64 = 0;
    for (first..last + 1) |i| {
        const member = entries.row(i);
        if (member.length == 0) continue;
        count += 1;
    }
    if (count < 2) return .{ .first = first, .last = last, .group = null };
    const base = if (shownBefore(entries, first)) |before| entries.row(before).at else entries.row(first).at;
    return .{ .first = first, .last = last, .group = .{ .first = first, .last = last, .count = count, .seconds = entries.row(last).at -| base } };
}

test "tool fold groups finished steps and splits on rows that are not steps" {
    const run = [_]Row{ .{ .at = 10, .joins_group = false }, .{ .at = 20, .joins_group = true }, .{ .at = 30, .joins_group = true }, .{ .at = 40, .joins_group = true }, .{ .at = 50, .joins_group = true }, .{ .at = 60, .joins_group = false } };
    const group = groupAround(Rows.of(run[0..]), 1).?;
    try std.testing.expectEqual(@as(usize, 1), group.first);
    try std.testing.expectEqual(@as(usize, 4), group.last);
    try std.testing.expectEqual(@as(u32, 4), group.count);
    try std.testing.expectEqual(@as(u64, 40), group.seconds);
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(run[0..]), 0));

    const single = [_]Row{ .{ .at = 10, .joins_group = false }, .{ .at = 20, .joins_group = true }, .{ .at = 30, .joins_group = false } };
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(single[0..]), 1));

    const split = [_]Row{ .{ .at = 10, .joins_group = true }, .{ .at = 20, .joins_group = true }, .{ .at = 25, .joins_group = false }, .{ .at = 30, .joins_group = true }, .{ .at = 40, .joins_group = true } };
    const before = groupAround(Rows.of(split[0..]), 0).?;
    try std.testing.expectEqual(@as(usize, 1), before.last);
    const after = groupAround(Rows.of(split[0..]), 4).?;
    try std.testing.expectEqual(@as(usize, 3), after.first);
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(split[0..]), 2));

    const placeholder = [_]Row{ .{ .at = 10, .joins_group = true }, .{ .at = 15, .joins_group = true, .length = 0 }, .{ .at = 20, .joins_group = true } };
    const inside = groupAround(Rows.of(placeholder[0..]), 2).?;
    try std.testing.expectEqual(@as(usize, 0), inside.first);
    try std.testing.expectEqual(@as(u32, 2), inside.count);
    try std.testing.expectEqual(@as(u64, 10), inside.seconds);

    const top = [_]Row{ .{ .at = 10, .joins_group = true }, .{ .at = 20, .joins_group = true } };
    const edge = groupAround(Rows.of(top[0..]), 0).?;
    try std.testing.expectEqual(@as(u64, 10), edge.seconds);
    try std.testing.expectEqual(@as(u64, 0), stepSeconds(Rows.of(top[0..]), 0));
    try std.testing.expectEqual(@as(u64, 10), stepSeconds(Rows.of(top[0..]), 1));
}

test "tool fold measures the full run on either side of a member" {
    const many = [_]Row{ .{ .at = 0, .joins_group = true }, .{ .at = 5, .joins_group = true }, .{ .at = 9, .joins_group = true }, .{ .at = 30, .joins_group = true }, .{ .at = 31, .joins_group = false } };
    const group = groupAround(Rows.of(many[0..]), 2).?;
    try std.testing.expectEqual(@as(usize, 0), group.first);
    try std.testing.expectEqual(@as(usize, 3), group.last);
    try std.testing.expectEqual(@as(u32, 4), group.count);
    try std.testing.expectEqual(@as(u64, 30), group.seconds);
}

test "tool fold skips placeholder rows inside a run and measures a top-edge group from its first step" {
    const run = [_]Row{ .{ .at = 10, .joins_group = true }, .{ .at = 12, .joins_group = true, .length = 0 }, .{ .at = 20, .joins_group = true }, .{ .at = 50, .joins_group = true } };
    try std.testing.expect(groupAround(Rows.of(run[0..]), 1) == null);
    const group = groupAround(Rows.of(run[0..]), 3).?;
    try std.testing.expectEqual(@as(usize, 0), group.first);
    try std.testing.expectEqual(@as(usize, 3), group.last);
    try std.testing.expectEqual(@as(u32, 3), group.count);
    try std.testing.expectEqual(@as(u64, 40), group.seconds);
}

test "tool fold reusing a run answers every index as a fresh read does" {
    const Kind = enum { plain, joined, placeholder };
    var buffer: [7]Row = undefined;
    for (0..buffer.len + 1) |length| {
        for (0..std.math.powi(usize, 3, length) catch unreachable) |code| {
            var rest = code;
            for (buffer[0..length], 0..) |*row, i| {
                const kind = std.enums.values(Kind)[rest % 3];
                rest /= 3;
                row.* = .{ .length = @intFromBool(kind != .placeholder), .at = i * i, .joins_group = kind != .plain };
            }
            const rows = Rows.of(buffer[0..length]);
            var in_order: Runs = .{};
            for (0..length + 1) |index| try std.testing.expectEqualDeep(groupAround(rows, index), in_order.groupAround(rows, index));
            for (0..length + 1) |before| {
                for (0..length + 1) |index| {
                    var runs: Runs = .{};
                    _ = runs.groupAround(rows, before);
                    try std.testing.expectEqualDeep(groupAround(rows, index), runs.groupAround(rows, index));
                }
            }
        }
    }
}

test "tool fold reads a long run once across a pass over it" {
    const Counted = struct {
        items: []const Row,
        reads: *usize,

        fn row(context: *const anyopaque, index: usize) Row {
            const self: *const @This() = @ptrCast(@alignCast(context));
            self.reads.* += 1;
            return self.items[index];
        }
    };
    var items: [512]Row = @splat(.{ .joins_group = true });
    var reads: usize = 0;
    const counted: Counted = .{ .items = &items, .reads = &reads };
    const rows: Rows = .{ .context = &counted, .count = items.len, .rowFn = Counted.row };
    var steps: Runs = .{};
    for (0..items.len) |index| try std.testing.expectEqual(items.len, steps.groupAround(rows, index).?.count);
    try std.testing.expect(reads <= 4 * items.len);

    @memset(items[1..], .{ .length = 0, .joins_group = true });
    reads = 0;
    var alone: Runs = .{};
    for (0..items.len) |_| try std.testing.expectEqual(null, alone.groupAround(rows, 0));
    try std.testing.expect(reads <= 4 * items.len);
}
