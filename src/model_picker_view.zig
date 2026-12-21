const std = @import("std");
const text_cut = @import("text_cut.zig");
const gwidth = @import("terminal_width");

pub const Read = enum { unread, read, unanswered, invalid };

const Columns = struct { context: bool = true };

pub const Line = struct { text: []const u8, id_shown: usize };

pub fn modelLine(arena: std.mem.Allocator, model: []const u8, window: ?u32, id_width: usize, width: usize, unicode: bool) !Line {
    const buffer = try arena.alloc(u8, @max(model.len, id_width) + 256);
    var columns: Columns = .{};
    if (cells(format(buffer, model, window, id_width, columns, .unicode, unicode).text) > width) columns.context = false;
    const reserved = cells(format(buffer, model, window, 0, columns, .unicode, unicode).text);
    const line = format(buffer, model, window, @min(id_width, width -| reserved), columns, .unicode, unicode);
    return .{ .text = try arena.dupe(u8, line.text), .id_shown = line.id_shown };
}

fn cells(text: []const u8) usize {
    return gwidth.gwidth(text, .unicode);
}

fn format(buffer: []u8, model: []const u8, window: ?u32, id_width: usize, columns: Columns, method: gwidth.Method, unicode: bool) Line {
    var out: std.Io.Writer = .fixed(buffer);
    const id = text_cut.fit(model, id_width, .head, .of(unicode), .unicode);
    id.write(&out) catch unreachable;
    for (cells(out.buffered())..id_width) |_| out.writeByte(' ') catch unreachable;
    if (columns.context) {
        const start = gwidth.gwidth(out.buffered(), method);
        if (window) |limit| {
            if (limit >= 1_000_000) {
                out.print("  {d}M", .{limit / 1_000_000}) catch unreachable;
            } else out.print("  {d}K", .{limit / 1_000}) catch unreachable;
        }
        while (gwidth.gwidth(out.buffered(), method) - start < 7) out.writeByte(' ') catch unreachable;
    }
    return .{ .text = out.buffered(), .id_shown = id.kept.len };
}

test "model picker view uses the Host limit and leaves an absent limit blank" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const model = "gpt-6.1-sol";
    const blank = try modelLine(arena.allocator(), model, null, model.len, 100, true);
    try std.testing.expectEqualStrings(model, std.mem.trimEnd(u8, blank.text, " "));
    const small = try modelLine(arena.allocator(), model, 32_000, model.len, 100, true);
    try std.testing.expectEqualStrings(model ++ "  32K", std.mem.trimEnd(u8, small.text, " "));
}

test "model picker shared ASCII model rows preserve id start and truncation within the width" {
    const model = "gpt-6.1-sol";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..100) |width| {
        const line = try modelLine(arena.allocator(), model, 1_050_000, model.len, width, false);
        const text = line.text;
        try std.testing.expect(std.mem.startsWith(u8, text, model[0..line.id_shown]));
        if (line.id_shown < model.len) try std.testing.expect(!std.mem.startsWith(u8, text[line.id_shown..], model[line.id_shown..]));
        for (text) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expect(cells(text) <= width);
        if (width >= model.len) try std.testing.expect(std.mem.startsWith(u8, text, model));
    }
    const unicode = (try modelLine(arena.allocator(), model, 1_050_000, model.len, 99, true)).text;
    try std.testing.expect(std.mem.startsWith(u8, unicode, "gpt-6.1-sol"));
    const ascii = (try modelLine(arena.allocator(), model, 1_050_000, model.len, 99, false)).text;
    try std.testing.expect(std.mem.startsWith(u8, ascii, "gpt-6.1-sol"));
}
