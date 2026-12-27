const std = @import("std");
const Caps = @import("terminal.zig").Caps;
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Panel = @import("widgets/Panel.zig");
const keymap = @import("keymap.zig");
const tui_keys = @import("tui_keys.zig");
const Dialog = @import("Dialog.zig");

pub const fields: []const Panel.Field = blk: {
    var rows: []const Panel.Field = &.{};
    for (keymap.list) |row| rows = rows ++ [_]Panel.Field{.{ .label = row.key, .value = row.meaning }};
    for (std.enums.values(keymap.Screen)) |screen| {
        if (rows.len % 2 == 1) rows = rows ++ [_]Panel.Field{.{ .label = "", .value = "", .selectable = false }};
        rows = rows ++ [_]Panel.Field{
            .{ .label = "", .value = tui_keys.screenTitle(screen), .selectable = false },
            .{ .label = "", .value = "", .selectable = false },
        };
        for (keymap.screen_rows) |row| {
            if (row.screen != screen) continue;
            rows = rows ++ [_]Panel.Field{.{ .label = std.fmt.comptimePrint("{u}", .{row.letter}), .value = row.meaning }};
        }
    }
    break :blk rows;
};

pub fn panel(caps: Caps) Panel.KeyList {
    const look: Dialog.Look = .of(caps);
    return .{
        .fields = fields,
        .style = .{ .ground = look.ground, .quiet = look.quiet, .selection = look.selection, .hover = look.hover, .title = look.title },
        .strong = look.title,
    };
}

fn text(allocator: std.mem.Allocator, width: u16) ![]const u8 {
    var reference = panel(.{});
    const surface = try reference.widget().draw(.{ .arena = allocator, .cell_arena = allocator, .min = .{}, .max = .{ .width = width, .height = fields.len }, .cell_size = .{} });
    var output: std.Io.Writer.Allocating = .init(allocator);
    for (0..surface.size.height) |row| {
        var line: std.Io.Writer.Allocating = .init(allocator);
        for (0..surface.size.width) |col| try line.writer.writeAll(surface.readCell(@intCast(col), @intCast(row)).char.grapheme);
        try output.writer.writeAll(std.mem.trimEnd(u8, line.written(), " "));
        try output.writer.writeByte('\n');
    }
    return std.mem.trimEnd(u8, output.written(), "\n");
}

test "Keys panel uses every shared key row including both footer navigation directions" {
    const reference = panel(.{});
    try std.testing.expectEqual(fields.len, reference.fields.len);
    var tabs: usize = 0;
    var reverse_tabs: usize = 0;
    for (keymap.list, reference.fields[0..keymap.list.len]) |row, field| {
        try std.testing.expectEqualStrings(row.key, field.label);
        try std.testing.expectEqualStrings(row.meaning, field.value);
        tabs += @intFromBool(std.mem.eql(u8, row.key, "tab"));
        reverse_tabs += @intFromBool(std.mem.eql(u8, row.key, "⇧tab"));
    }
    try std.testing.expectEqual(@as(usize, 1), tabs);
    try std.testing.expectEqual(@as(usize, 1), reverse_tabs);
}

test "Keys panel lists each screen's letter keys under its heading, in table order" {
    const reference = panel(.{});
    for (std.enums.values(keymap.Screen)) |screen| {
        const heading = for (reference.fields, 0..) |field, index| {
            if (std.mem.eql(u8, field.value, tui_keys.screenTitle(screen))) break index;
        } else return error.TestUnexpectedResult;
        var at = heading + 2;
        try std.testing.expectEqualStrings("", reference.fields[heading + 1].value);
        for (keymap.screen_rows) |row| {
            if (row.screen != screen) continue;
            var buf: [4]u8 = undefined;
            const letter = buf[0..try std.unicode.utf8Encode(row.letter, &buf)];
            try std.testing.expectEqualStrings(letter, reference.fields[at].label);
            try std.testing.expectEqualStrings(row.meaning, reference.fields[at].value);
            at += 1;
        }
    }
}

test "Keys panel renders shared rows in two columns at 140 and one column at 46" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| {
        const rendered = try text(arena.allocator(), Dialog.bound(.{ .width = width, .height = 30 }).width);
        const columns: usize = if (width == 140) 2 else 1;
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        var index: usize = 0;
        while (lines.next()) |line| {
            const count = @min(columns, fields.len - index);
            var after: usize = 0;
            for (fields[index..][0..count]) |field| {
                const label = std.mem.indexOfPos(u8, line, after, field.label) orelse return error.TestUnexpectedResult;
                const meaning = std.mem.indexOfPos(u8, line, label + field.label.len, field.value) orelse return error.TestUnexpectedResult;
                after = meaning + field.value.len;
            }
            index += count;
        }
        try std.testing.expectEqual(fields.len, index);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered, "alt+?"));
        for ([_][]const u8{ "/help", "Ctrl-X twice", "Commands", "Marks", "press", "close", "ctrl+g", "ctrl+d", "ctrl+end", "pgup", "pgdn", "home", "latest", "select", "shift+enter or ctrl+j", "Esc returns", "‹ Rui · settings", "ctrl+c/d", "first session", "scroll / select" }) |absent| try std.testing.expect(std.mem.indexOf(u8, rendered, absent) == null);
    }
}

test "Keys panel aligns strong keys and plain meanings over every width through 160" {
    var key_widths = [_]usize{ 0, 0 };
    var value_widths = [_]usize{ 0, 0 };
    for (fields, 0..) |row, index| {
        key_widths[index % 2] = @max(key_widths[index % 2], vaxis.gwidth.gwidth(row.label, .unicode));
        value_widths[index % 2] = @max(value_widths[index % 2], vaxis.gwidth.gwidth(row.value, .unicode));
    }
    const left_width = 1 + key_widths[0] + 3 + value_widths[0];
    const right_width = 1 + key_widths[1] + 3 + value_widths[1];
    for (0..161) |room| for ([_]u16{ 0, 1, 6, 11, fields.len, 30 }) |room_height| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var reference = panel(.{});
        const surface = try reference.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(room), .height = room_height }, .cell_size = .{} });
        const columns: usize = if (room >= left_width + 2 + right_width) 2 else 1;
        const natural: usize = if (columns == 2) left_width + 2 + right_width else 1 + @max(key_widths[0], key_widths[1]) + 3 + @max(value_widths[0], value_widths[1]);
        try std.testing.expectEqual(@as(usize, @min(room, natural)), surface.size.width);
        try std.testing.expectEqual(@as(usize, @min(room_height, (fields.len + columns - 1) / columns)), surface.size.height);
        const width: usize = surface.size.width;
        const height: usize = surface.size.height;
        const occupied = try arena.allocator().alloc(bool, width * height);
        @memset(occupied, false);
        for (fields, 0..) |entry, index| {
            const row = index / columns;
            if (row >= height) break;
            const start: usize = if (index % columns == 0) 0 else left_width + 2;
            const key_width = if (columns == 1) @max(key_widths[0], key_widths[1]) else key_widths[index % columns];
            for ([_]struct { text: []const u8, col: usize, bold: bool }{
                .{ .text = entry.label, .col = start + 1, .bold = true },
                .{ .text = entry.value, .col = start + 1 + key_width + 3, .bold = false },
            }) |part| {
                var col = part.col;
                var iter = std.unicode.Utf8View.initUnchecked(part.text).iterator();
                while (iter.nextCodepointSlice()) |scalar| : (col += 1) {
                    if (col >= width) break;
                    const cell = surface.readCell(@intCast(col), @intCast(row));
                    occupied[row * width + col] = true;
                    try std.testing.expectEqualStrings(scalar, cell.char.grapheme);
                    try std.testing.expectEqual(part.bold, cell.style.bold);
                }
            }
        }
        for (surface.buffer, occupied) |cell, used| if (!used) {
            try std.testing.expectEqualStrings(" ", cell.char.grapheme);
            try std.testing.expect(!cell.style.bold);
        };
    };
}

const Picks = struct {
    selected: usize = 0,

    fn back(raw: *anyopaque, entry: usize) void {
        const picks: *Picks = @ptrCast(@alignCast(raw));
        picks.selected = entry;
    }

    fn of(picks: *Picks) Panel.KeyList.Picked {
        return .{ .selected = picks.selected, .on_pick = .{ .userdata = picks, .picked = back } };
    }
};

test "SUI-206 the keys panel takes the dialog palette at every colour depth, and a highlight keeps the ground's reverse and underline" {
    var blocks = [_]Panel.Block{ .{ .first = 0, .end = 1 }, .{ .first = 1, .end = 3 } };
    for (std.enums.values(Caps.Depth)) |depth| for ([_]bool{ true, false }) |unicode| {
        const caps: Caps = .{ .depth = depth, .unicode = unicode };
        const look: Dialog.Look = .of(caps);
        var list = panel(caps);
        var picks: Picks = .{};
        try std.testing.expect(std.meta.eql(look.ground, list.style.ground));
        try std.testing.expect(std.meta.eql(look.quiet, list.style.quiet));
        try std.testing.expect(std.meta.eql(look.selection, list.style.selection));
        try std.testing.expect(std.meta.eql(look.hover, list.style.hover));
        try std.testing.expect(std.meta.eql(look.title, list.style.title));
        try std.testing.expect(std.meta.eql(look.title, list.strong));

        list.blocks = &blocks;
        list.present(list, picks.of());
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = fields.len }, .cell_size = .{} };
        _ = try list.widget().draw(context);
        try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
        try list.widget().handleEvent(&events, .{ .mouse = .{ .button = .none, .type = .motion, .mods = .{}, .row = 0, .col = 5 } });
        list.present(list, picks.of());
        const surface = try list.widget().draw(context);
        try std.testing.expectEqual(@as(usize, 1), picks.selected);

        const selected = surface.readCell(0, 1).style;
        try std.testing.expect(std.meta.eql(look.selection.bg, selected.bg));
        try std.testing.expectEqual(look.ground.reverse or look.selection.reverse, selected.reverse);
        if (depth == .none) try std.testing.expect(selected.reverse);

        const hovered = surface.readCell(0, 0).style;
        try std.testing.expect(std.meta.eql(look.hover.bg, hovered.bg));
        try std.testing.expectEqual(look.hover.ul_style, hovered.ul_style);
        if (depth == .none) try std.testing.expectEqual(vaxis.Style.Underline.single, hovered.ul_style);

        const plain = surface.readCell(0, 3).style;
        try std.testing.expect(std.meta.eql(look.ground.bg, plain.bg));
        try std.testing.expectEqual(look.ground.reverse, plain.reverse);
        try std.testing.expectEqual(look.ground.ul_style, plain.ul_style);
    };
}

test "Keys page headings and spacers are the only rows that are not selectable, and ↓ and ↑ never select one from any start row" {
    for (fields) |field| try std.testing.expectEqual(field.label.len > 0, field.selectable);
    for (0..fields.len) |start| for ([_]u21{ vaxis.Key.down, vaxis.Key.up }) |codepoint| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var list = panel(.{});
        var picks: Picks = .{ .selected = start };
        list.present(list, picks.of());
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const context: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 140, .height = 20 }, .cell_size = .{} };
        _ = try list.widget().draw(context);
        try list.widget().handleEvent(&events, .{ .key_press = .{ .codepoint = codepoint } });
        try std.testing.expect(fields[picks.selected].selectable);
    };
}

test "Settings reference paging accepts exactly the named aliases for rows and oversized blocks" {
    const Events = @import("testing/app_events.zig").Events;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const blocks = [_]Panel.Block{ .{ .first = 0, .end = 5 }, .{ .first = 5, .end = 9 } };
    for ([_]bool{ false, true }) |connections| {
        var page: @import("app_settings.zig") = .{ .shown = .{ .open = if (connections) .connections else .keys } };
        page.reference_list = .{ .total_rows = 9, .viewport_height = 4, .blocks = if (connections) &blocks else &.{} };
        for ([_][]const u8{ "\x1b[6~\x1b[5~", "\x1b[6;2~\x1b[5;2~" }) |bytes| {
            page.reference_list.row_offset = 0;
            var keys: Events = .init(bytes);
            for ([_]bool{ true, false }) |down| {
                const key = keys.next().?.key_press;
                try std.testing.expect(page.inputFacts(key).takes_key);
                var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
                try page.widget().handleEvent(&ctx, .{ .key_press = key });
                try std.testing.expect(ctx.consume_event and ctx.redraw);
                try std.testing.expectEqual(@as(usize, @intFromBool(connections and down)), page.reference_list.picked.selected);
                const offset: usize = if (connections) (if (down) 5 else 1) else if (down) 4 else 0;
                try std.testing.expectEqual(offset, page.reference_list.row_offset);
            }
        }
        for ([_][]const u8{ "\x1b[5;3~", "\x1b[6;5~" }) |bytes| {
            var keys: Events = .init(bytes);
            const key = keys.next().?.key_press;
            try std.testing.expect(!page.inputFacts(key).takes_key);
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty, .redraw = false };
            try page.widget().handleEvent(&ctx, .{ .key_press = key });
            try std.testing.expect(!ctx.consume_event and !ctx.redraw);
        }
    }
}
