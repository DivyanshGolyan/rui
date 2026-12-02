const std = @import("std");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const model_catalog = @import("model_catalog.zig");
const gwidth = @import("terminal_width");
const picker = @import("model_picker.zig");

pub const Read = enum { unread, read, unanswered, invalid };

const Columns = struct { context: bool = true };

/// The row text after the mark column: the model id, then its context column. `width` is the cells left after the mark
/// column; the id is cut to make room for the context column. The caller paints the mark (lit.mark) in its own cell.
pub fn modelLine(arena: std.mem.Allocator, entry: picker.Entry, id_width: usize, width: usize, unicode: bool) ![]const u8 {
    const buffer = try arena.alloc(u8, @max(entry.id.len, id_width) + 256);
    var columns: Columns = .{};
    if (cells(format(buffer, entry, id_width, columns, .unicode, unicode)) > width) columns.context = false;
    const reserved = cells(format(buffer, entry, 0, columns, .unicode, unicode));
    return arena.dupe(u8, format(buffer, entry, @min(id_width, width -| reserved), columns, .unicode, unicode));
}

fn cells(text: []const u8) usize {
    return gwidth.gwidth(text, .unicode);
}

fn format(buffer: []u8, entry: picker.Entry, id_width: usize, columns: Columns, method: gwidth.Method, unicode: bool) []const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    if (entry.id.len > id_width) {
        if (id_width > 0) {
            out.writeAll(entry.id[0 .. id_width - 1]) catch unreachable;
            out.writeAll(if (unicode) "…" else ".") catch unreachable;
        }
    } else {
        out.writeAll(entry.id) catch unreachable;
        for (entry.id.len..id_width) |_| out.writeByte(' ') catch unreachable;
    }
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
    return out.buffered();
}

test "model picker view uses the Host's known flag for the displayed limit" {
    var menu = try picker.testMenu(&.{.{ .provider = provider_route.nameOf(.openai), .list = .{ .live = .{ .bytes = "gpt-6.1-sol\n" } } }});
    defer menu.deinit(std.testing.allocator);
    var entries = [_]picker.Entry{menu.entries[0]};
    entries[0].known = false;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = try modelLine(arena.allocator(), entries[0], entries[0].id.len, 100, true);
    try std.testing.expect(std.mem.indexOf(u8, text, "1M") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "K") == null);
}

test "model picker shared ASCII model rows preserve id start and truncation within the width" {
    const entry: picker.Entry = .{ .id = "gpt-6.1-sol", .known = true, .catalogued = true, .providers = connection_names.NameSet.of(&.{provider_route.nameOf(.codex)}) };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..100) |width| {
        const text = try modelLine(arena.allocator(), entry, entry.id.len, width, false);
        for (text) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expect(cells(text) <= width);
        if (width >= entry.id.len) try std.testing.expect(std.mem.startsWith(u8, text, entry.id));
    }
    const unicode = try modelLine(arena.allocator(), entry, entry.id.len, 99, true);
    try std.testing.expect(std.mem.startsWith(u8, unicode, "gpt-6.1-sol"));
    const ascii = try modelLine(arena.allocator(), entry, entry.id.len, 99, false);
    try std.testing.expect(std.mem.startsWith(u8, ascii, "gpt-6.1-sol"));
}
