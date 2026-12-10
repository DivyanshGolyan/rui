const std = @import("std");
const text_cut = @import("text_cut.zig");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const model_catalog = @import("model_catalog.zig");
const gwidth = @import("terminal_width");
const picker = @import("model_picker.zig");

pub const Read = enum { unread, read, unanswered, invalid };

const Columns = struct { context: bool = true };

pub const Line = struct { text: []const u8, id_shown: usize };

pub fn modelLine(arena: std.mem.Allocator, entry: picker.Entry, id_width: usize, width: usize, unicode: bool) !Line {
    const buffer = try arena.alloc(u8, @max(entry.id.len, id_width) + 256);
    var columns: Columns = .{};
    if (cells(format(buffer, entry, id_width, columns, .unicode, unicode).text) > width) columns.context = false;
    const reserved = cells(format(buffer, entry, 0, columns, .unicode, unicode).text);
    const line = format(buffer, entry, @min(id_width, width -| reserved), columns, .unicode, unicode);
    return .{ .text = try arena.dupe(u8, line.text), .id_shown = line.id_shown };
}

fn cells(text: []const u8) usize {
    return gwidth.gwidth(text, .unicode);
}

fn format(buffer: []u8, entry: picker.Entry, id_width: usize, columns: Columns, method: gwidth.Method, unicode: bool) Line {
    var out: std.Io.Writer = .fixed(buffer);
    const id = text_cut.fit(entry.id, id_width, .head, .of(unicode), .unicode);
    id.write(&out) catch unreachable;
    for (cells(out.buffered())..id_width) |_| out.writeByte(' ') catch unreachable;
    if (columns.context) {
        const fact = if (entry.known) model_catalog.find(model_catalog.shipped, entry.id) else null;
        const window = if (fact) |known| known.context_window else null;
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

test "model picker view uses the Host's known flag for the displayed limit" {
    var menu = try picker.testMenu(&.{.{ .provider = provider_route.nameOf(.openai), .list = .{ .live = .{ .bytes = "gpt-6.1-sol\n" } } }});
    defer menu.deinit(std.testing.allocator);
    var entries = [_]picker.Entry{menu.entries[0]};
    entries[0].known = false;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = (try modelLine(arena.allocator(), entries[0], entries[0].id.len, 100, true)).text;
    try std.testing.expect(std.mem.indexOf(u8, text, "1M") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "K") == null);
}

test "model picker shared ASCII model rows preserve id start and truncation within the width" {
    const entry: picker.Entry = .{ .id = "gpt-6.1-sol", .known = true, .catalogued = true, .providers = connection_names.NameSet.of(&.{provider_route.nameOf(.codex)}) };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..100) |width| {
        const line = try modelLine(arena.allocator(), entry, entry.id.len, width, false);
        const text = line.text;
        try std.testing.expect(std.mem.startsWith(u8, text, entry.id[0..line.id_shown]));
        if (line.id_shown < entry.id.len) try std.testing.expect(!std.mem.startsWith(u8, text[line.id_shown..], entry.id[line.id_shown..]));
        for (text) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expect(cells(text) <= width);
        if (width >= entry.id.len) try std.testing.expect(std.mem.startsWith(u8, text, entry.id));
    }
    const unicode = (try modelLine(arena.allocator(), entry, entry.id.len, 99, true)).text;
    try std.testing.expect(std.mem.startsWith(u8, unicode, "gpt-6.1-sol"));
    const ascii = (try modelLine(arena.allocator(), entry, entry.id.len, 99, false)).text;
    try std.testing.expect(std.mem.startsWith(u8, ascii, "gpt-6.1-sol"));
}
