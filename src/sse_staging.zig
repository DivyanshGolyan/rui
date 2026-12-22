const std = @import("std");
const codec_abi = @import("codec_abi.zig");

pub const Placement = enum {
    by_reference,
    shift_down,
    in_place,
    replace,
    append,
    restart,
};

pub const Event = struct {
    staged: bool,
    source_length: usize,
    nothing_pending: bool,
    pending_from_staged: bool,
};

pub fn place(normalized: *const codec_abi.Normalized, event: Event) error{UnsupportedNormalizedLayout}!Placement {
    const verbatim = wholeVerbatim(normalized, event.source_length);
    if (!event.staged) {
        if (event.nothing_pending and normalized.whole and !normalized.discard and !normalized.again and verbatim) return .by_reference;
        return if (normalized.discard) .replace else .append;
    }
    if (normalized.again) return error.UnsupportedNormalizedLayout;
    if (normalized.discard) {
        if (verbatim) return .shift_down;
        if (copies(normalized)) return error.UnsupportedNormalizedLayout;
        return .replace;
    }
    if (verbatim) return .in_place;
    if (!event.pending_from_staged) return error.UnsupportedNormalizedLayout;
    return if (copies(normalized)) .restart else .replace;
}

fn copies(normalized: *const codec_abi.Normalized) bool {
    for (normalized.slice()) |fragment| switch (fragment) {
        .copy => return true,
        .literal => {},
    };
    return false;
}

fn wholeVerbatim(normalized: *const codec_abi.Normalized, length: usize) bool {
    if (normalized.len != 1) return false;
    return switch (normalized.items[0]) {
        .copy => |range| range.start == 0 and range.length == length,
        .literal => false,
    };
}

test "a normalized event is placed by its layout, staging and pending bytes" {
    const Layout = enum { verbatim, partial_copy, longer_copy, literal, copy_and_literal, empty };
    const Row = struct {
        layout: Layout,
        whole: bool = true,
        discard: bool = false,
        again: bool = false,
        staged: bool,
        nothing_pending: bool = true,
        pending_from_staged: bool = true,
        want: error{UnsupportedNormalizedLayout}!Placement,
    };
    const rows = [_]Row{
        .{ .layout = .verbatim, .staged = false, .want = .by_reference },
        .{ .layout = .verbatim, .staged = false, .nothing_pending = false, .want = .append },
        .{ .layout = .verbatim, .whole = false, .staged = false, .want = .append },
        .{ .layout = .verbatim, .discard = true, .staged = false, .want = .replace },
        .{ .layout = .partial_copy, .staged = false, .want = .append },
        .{ .layout = .longer_copy, .staged = false, .want = .append },
        .{ .layout = .literal, .staged = false, .want = .append },
        .{ .layout = .literal, .discard = true, .staged = false, .want = .replace },
        .{ .layout = .copy_and_literal, .staged = false, .want = .append },
        .{ .layout = .empty, .whole = false, .staged = false, .want = .append },
        .{ .layout = .verbatim, .again = true, .staged = false, .want = .append },
        .{ .layout = .literal, .again = true, .staged = false, .want = .append },
        .{ .layout = .copy_and_literal, .whole = false, .again = true, .staged = false, .want = .append },
        .{ .layout = .literal, .discard = true, .again = true, .staged = false, .want = .replace },
        .{ .layout = .verbatim, .discard = true, .staged = true, .want = .shift_down },
        .{ .layout = .verbatim, .discard = true, .staged = true, .pending_from_staged = false, .want = .shift_down },
        .{ .layout = .partial_copy, .discard = true, .staged = true, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .copy_and_literal, .discard = true, .staged = true, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .literal, .discard = true, .staged = true, .want = .replace },
        .{ .layout = .empty, .discard = true, .staged = true, .want = .replace },
        .{ .layout = .verbatim, .staged = true, .want = .in_place },
        .{ .layout = .verbatim, .whole = false, .staged = true, .pending_from_staged = false, .want = .in_place },
        .{ .layout = .literal, .staged = true, .want = .replace },
        .{ .layout = .empty, .whole = false, .staged = true, .want = .replace },
        .{ .layout = .partial_copy, .staged = true, .want = .restart },
        .{ .layout = .literal, .staged = true, .pending_from_staged = false, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .empty, .whole = false, .staged = true, .pending_from_staged = false, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .verbatim, .again = true, .staged = true, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .literal, .again = true, .staged = true, .want = error.UnsupportedNormalizedLayout },
        .{ .layout = .literal, .discard = true, .again = true, .staged = true, .want = error.UnsupportedNormalizedLayout },
    };
    const length = 10;
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        var normalized: codec_abi.Normalized = .{ .whole = row.whole, .discard = row.discard, .again = row.again };
        switch (row.layout) {
            .verbatim => normalized.copy(.{ .start = 0, .length = length }),
            .partial_copy => normalized.copy(.{ .start = 1, .length = length - 1 }),
            .longer_copy => normalized.copy(.{ .start = 0, .length = length + 1 }),
            .literal => normalized.literal("x"),
            .copy_and_literal => {
                normalized.copy(.{ .start = 0, .length = length });
                normalized.literal("\n");
            },
            .empty => {},
        }
        const event: Event = .{ .staged = row.staged, .source_length = length, .nothing_pending = row.nothing_pending, .pending_from_staged = row.pending_from_staged };
        try std.testing.expectEqual(row.want, place(&normalized, event));
    }
}
