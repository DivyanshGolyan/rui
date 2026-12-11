const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const unicode = @import("terminal_unicode");
const gwidth = @import("terminal_width");

pub const Method = gwidth.Method;
pub const Keep = enum { head, tail };

pub const Cut = struct {
    kept: []const u8,
    mark: []const u8 = "",
    keep: Keep = .head,
    whole: bool = true,

    pub fn write(self: Cut, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.keep) {
            .head => try out.print("{s}{s}", .{ self.kept, self.mark }),
            .tail => try out.print("{s}{s}", .{ self.mark, self.kept }),
        }
    }

    pub fn text(self: Cut, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        if (self.mark.len == 0) return self.kept;
        return switch (self.keep) {
            .head => std.mem.concat(arena, u8, &.{ self.kept, self.mark }),
            .tail => std.mem.concat(arena, u8, &.{ self.mark, self.kept }),
        };
    }
};

pub const max_mark_bytes = max: {
    var bytes = 0;
    for (glyphs.table.values) |set| bytes = @max(bytes, set.ellipsis.len);
    break :max bytes;
};

pub fn isMark(text: []const u8, script: glyphs.Script) bool {
    const mark = glyphs.get(script).ellipsis;
    return text.len == mark.len and text.ptr == mark.ptr;
}

pub fn markCells(script: glyphs.Script, method: Method) usize {
    return gwidth.gwidth(glyphs.get(script).ellipsis, method);
}

pub const Plan = struct { mark: []const u8, budget: usize, whole: bool };

pub fn plan(total: usize, room: usize, script: glyphs.Script, method: Method) Plan {
    if (total <= room) return .{ .mark = "", .budget = total, .whole = true };
    const mark = glyphs.get(script).ellipsis;
    const mark_cells = markCells(script, method);
    if (mark_cells <= room) return .{ .mark = mark, .budget = room - mark_cells, .whole = false };
    return .{ .mark = if (script == .ascii) mark[0..room] else "", .budget = 0, .whole = false };
}

pub fn fit(text: []const u8, room: usize, keep: Keep, script: glyphs.Script, method: Method) Cut {
    const shown = plan(cells(text, method), room, script, method);
    if (shown.whole) return .{ .kept = text, .keep = keep };
    const kept = switch (keep) {
        .head => text[0..headLen(text, shown.budget, method)],
        .tail => text[tailStart(text, shown.budget, method)..],
    };
    return .{ .kept = kept, .mark = shown.mark, .keep = keep, .whole = false };
}

pub fn fitPath(path: []const u8, room: usize, script: glyphs.Script, method: Method) Cut {
    const whole = fit(path, room, .tail, script, method);
    if (whole.whole or whole.mark.len == 0) return whole;
    const mark_cells = gwidth.gwidth(whole.mark, method);
    for (path, 0..) |byte, at| {
        if (byte != '/' or at + 1 == path.len) continue;
        const tail = path[at..];
        if (mark_cells + cells(tail, method) <= room) return .{ .kept = tail, .mark = whole.mark, .keep = .tail, .whole = false };
    }
    const base = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |at| at + 1 else 0..];
    return .{ .kept = base[tailStart(base, room - mark_cells, method)..], .mark = whole.mark, .keep = .tail, .whole = false };
}

pub fn cells(text: []const u8, method: Method) usize {
    var total: usize = 0;
    var clusters = unicode.graphemeIterator(text);
    while (clusters.next()) |cluster| total += gwidth.gwidth(cluster.bytes(text), method);
    return total;
}

fn headLen(text: []const u8, budget: usize, method: Method) usize {
    var used: usize = 0;
    var end: usize = 0;
    var clusters = unicode.graphemeIterator(text);
    while (clusters.next()) |cluster| {
        used += gwidth.gwidth(cluster.bytes(text), method);
        if (used > budget) break;
        end = cluster.start + cluster.len;
    }
    return end;
}

fn tailStart(text: []const u8, budget: usize, method: Method) usize {
    var left = cells(text, method);
    var start: usize = 0;
    var clusters = unicode.graphemeIterator(text);
    while (left > budget) {
        const cluster = clusters.next() orelse return text.len;
        left -= @min(left, gwidth.gwidth(cluster.bytes(text), method));
        start = cluster.start + cluster.len;
    }
    return start;
}

test "a cut keeps whole text that fits and marks the side it removes" {
    const Case = struct { text: []const u8, room: usize, keep: Keep, script: glyphs.Script, shown: []const u8 };
    var buffer: [64]u8 = undefined;
    for ([_]Case{
        .{ .text = "rui", .room = 3, .keep = .head, .script = .unicode, .shown = "rui" },
        .{ .text = "", .room = 0, .keep = .head, .script = .ascii, .shown = "" },
        .{ .text = "ABCDEFGH", .room = 5, .keep = .head, .script = .unicode, .shown = "ABCD…" },
        .{ .text = "ABCDEFGH", .room = 5, .keep = .head, .script = .ascii, .shown = "AB..." },
        .{ .text = "ABCDEFGH", .room = 5, .keep = .tail, .script = .unicode, .shown = "…EFGH" },
        .{ .text = "ABCDEFGH", .room = 5, .keep = .tail, .script = .ascii, .shown = "...GH" },
        .{ .text = "ABCDEFGH", .room = 2, .keep = .head, .script = .ascii, .shown = ".." },
        .{ .text = "ABCDEFGH", .room = 1, .keep = .head, .script = .unicode, .shown = "…" },
        .{ .text = "ABCDEFGH", .room = 0, .keep = .head, .script = .unicode, .shown = "" },
        .{ .text = "日本語です", .room = 6, .keep = .head, .script = .unicode, .shown = "日本…" },
        .{ .text = "日本語です", .room = 6, .keep = .tail, .script = .unicode, .shown = "…です" },
        .{ .text = "e\u{301}e\u{301}e\u{301}", .room = 2, .keep = .head, .script = .unicode, .shown = "e\u{301}…" },
    }) |case| {
        var out = std.Io.Writer.fixed(&buffer);
        const shown = fit(case.text, case.room, case.keep, case.script, .unicode);
        try shown.write(&out);
        try std.testing.expectEqualStrings(case.shown, out.buffered());
        try std.testing.expect(gwidth.gwidth(out.buffered(), .unicode) <= case.room);
        try std.testing.expectEqual(std.mem.eql(u8, case.shown, case.text), shown.whole);
    }
}

test "a path cut keeps the longest folder tail that fits, else the end of its last name" {
    const Case = struct { path: []const u8, room: usize, shown: []const u8 };
    var buffer: [64]u8 = undefined;
    for ([_]Case{
        .{ .path = "~/src/rui", .room = 9, .shown = "~/src/rui" },
        .{ .path = "~/work/src/rui", .room = 9, .shown = "…/src/rui" },
        .{ .path = "~/work/src/rui", .room = 5, .shown = "…/rui" },
        .{ .path = "~/work/src/a-long-name", .room = 5, .shown = "…name" },
        .{ .path = "~/work/界界", .room = 4, .shown = "…界" },
        .{ .path = "~/work/src/rui", .room = 0, .shown = "" },
    }) |case| {
        var out = std.Io.Writer.fixed(&buffer);
        try fitPath(case.path, case.room, .unicode, .unicode).write(&out);
        try std.testing.expectEqualStrings(case.shown, out.buffered());
    }
}
