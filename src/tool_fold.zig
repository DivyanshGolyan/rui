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

/// The two parts an open tool row shows: what the call asked for and what came back.
pub const Side = enum {
    input,
    output,

    /// The mark that starts each line of this part, so the band or well behind it knows which part it is.
    pub fn marker(side: Side) []const u8 {
        return switch (side) {
            .input => input_marker,
            .output => output_marker,
        };
    }
};

/// Which parts of an open tool row show whole; a closed part shows its first lines.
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

/// Two or more consecutive steps, as indices into the entries they were derived from.
pub const Group = struct {
    first: usize,
    last: usize,
    count: u32,
    seconds: u64,
};

/// The facts the run rules read from one row. A row's owner adapts its rows through Rows,
/// so this module never names the window that holds them.
pub const Row = struct {
    length: usize = 1,
    at: u64 = 0,
    joins_group: bool = false,
};

/// A read-only sequence of rows. The owner supplies the lookup; of() adapts a slice.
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

/// The nearest earlier row that draws text; zero-length rows are provisional placeholders.
fn shownBefore(entries: Rows, index: usize) ?usize {
    var i = index;
    while (i > 0) {
        i -= 1;
        if (entries.row(i).length != 0) return i;
    }
    return null;
}

/// Seconds from the previous shown row's stamp to this step's. Stamps are the last acceptance,
/// so parallel siblings read 0 and model time is included.
pub fn stepSeconds(entries: Rows, index: usize) u64 {
    const before = shownBefore(entries, index) orelse return 0;
    return entries.row(index).at -| entries.row(before).at;
}

/// The run of steps containing a shown step row, or null when it is not a step or the run has fewer than two shown steps.
pub fn groupAround(entries: Rows, index: usize) ?Group {
    if (index >= entries.count) return null;
    const here = entries.row(index);
    if (here.length == 0 or !here.joins_group) return null;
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
    var count: u32 = 0;
    for (first..last + 1) |i| {
        const member = entries.row(i);
        if (member.length == 0) continue;
        count += 1;
    }
    if (count < 2) return null;
    const base = if (shownBefore(entries, first)) |before| entries.row(before).at else entries.row(first).at;
    return .{ .first = first, .last = last, .count = count, .seconds = entries.row(last).at -| base };
}

/// "48s", "4m" or "2h": one unit, truncated. Hours are clamped so the text fits the buffer.
pub fn span(seconds: u64, buffer: *[8]u8) []const u8 {
    if (seconds < 60) return std.fmt.bufPrint(buffer, "{d}s", .{seconds}) catch unreachable;
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d}m", .{seconds / 60}) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d}h", .{@min(seconds / 3600, 9_999_999)}) catch unreachable;
}

/// A bounded set of open keys. Its update is the only place an open state changes.
pub fn Folds(comptime Key: type) type {
    return struct {
        const Self = @This();
        pub const capacity = 64;
        pub const Msg = union(enum) { toggle: Key };

        keys: [capacity]Key = undefined,
        count: usize = 0,

        pub fn has(self: *const Self, key: Key) bool {
            for (self.keys[0..self.count]) |item| if (std.meta.eql(item, key)) return true;
            return false;
        }

        pub fn full(self: *const Self) bool {
            return self.count == capacity;
        }

        /// Opening past capacity is refused; closing never fails.
        pub fn update(self: Self, msg: Msg) error{Full}!Self {
            var next = self;
            switch (msg) {
                .toggle => |key| {
                    for (next.keys[0..next.count], 0..) |item, i| {
                        if (!std.meta.eql(item, key)) continue;
                        std.mem.copyForwards(Key, next.keys[i..], next.keys[i + 1 .. next.count]);
                        next.count -= 1;
                        return next;
                    }
                    if (next.full()) return error.Full;
                    next.keys[next.count] = key;
                    next.count += 1;
                },
            }
            return next;
        }
    };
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

test "tool fold span uses one unit at each boundary" {
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("0s", span(0, &buffer));
    try std.testing.expectEqualStrings("59s", span(59, &buffer));
    try std.testing.expectEqualStrings("1m", span(60, &buffer));
    try std.testing.expectEqualStrings("59m", span(3599, &buffer));
    try std.testing.expectEqualStrings("1h", span(3600, &buffer));
    try std.testing.expectEqualStrings("9999999h", span(std.math.maxInt(u64), &buffer));
}

test "tool fold open set toggles keys and refuses an open past capacity" {
    var folds: Folds(u64) = .{};
    folds = try folds.update(.{ .toggle = 7 });
    try std.testing.expect(folds.has(7));
    folds = try folds.update(.{ .toggle = 7 });
    try std.testing.expect(!folds.has(7));
    var key: u64 = 0;
    while (!folds.full()) : (key += 1) folds = try folds.update(.{ .toggle = key });
    try std.testing.expectError(error.Full, folds.update(.{ .toggle = 1000 }));
    folds = try folds.update(.{ .toggle = 0 });
    try std.testing.expect(!folds.has(0) and folds.has(1) and folds.count == Folds(u64).capacity - 1);
}
