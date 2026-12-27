const std = @import("std");
const vaxis = @import("vaxis");
const Composer = @import("Composer.zig");
const Editor = @import("DraftEditor.zig");
const View = @import("session_view.zig");
const Text = @import("TerminalText.zig");
const Viewport = @import("ConversationViewport.zig");
const Allocator = std.mem.Allocator;

const Rows = []const []const u8;
const Size = struct { width: u16, height: u16 };

fn rows(gpa: Allocator, cells: []const vaxis.Cell, width: u16, used: usize, last: ?u16) !Rows {
    const lines = try gpa.alloc([]const u8, used);
    for (lines, 0..) |*line, y| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        var x: usize = 0;
        const end = if (y + 1 == used) last orelse width else width;
        while (x < end) {
            const cell = cells[y * width + x];
            try out.writer.writeAll(cell.char.grapheme);
            x += @max(1, cell.char.width);
        }
        line.* = if (last != null and y + 1 == used) out.written() else std.mem.trimEnd(u8, out.written(), " ");
    }
    return lines;
}

fn draft(gpa: Allocator, size: Size, input: []const u8) !Rows {
    var editor: Editor = .init(try gpa.alloc(u8, input.len));
    if (editor.set(input, input.len) != null) return error.InvalidDraft;
    const width = size.width - 2 * Composer.box_side;
    const drawn = try editor.draw(.{
        .arena = gpa,
        .cell_arena = gpa,
        .min = .{},
        .max = .{ .width = width, .height = size.height },
        .cell_size = .{},
    }, .{}, .unicode);
    if (drawn.shown.hidden_above != 0) return &.{};
    return rows(gpa, drawn.surface.buffer, width, drawn.surface.size.height, drawn.surface.cursor.?.col);
}

const Sink = struct {
    document: Viewport.Document = .{},
    pub fn feed(self: *Sink, bytes: []const u8) !void {
        try self.document.append(bytes);
    }
};

fn message(gpa: Allocator, size: Size, role: Viewport.Said, input: []const u8) !Rows {
    const sink = try gpa.create(Sink);
    sink.* = .{ .document = .{ .width_method = .unicode } };
    var markdown: View.Answer(*Sink) = undefined;
    markdown.init(sink, "", true, .{ .viewport = .unicode });
    if (role == .sent) {
        try sink.feed(Text.user_message_on);
        var body: View.UserBody(*Sink) = undefined;
        try body.init(sink, input.len, false);
        body.markdown = &markdown;
        try body.feed(input);
        _ = try body.finish();
        try sink.feed("\n" ++ Text.user_message_off);
    } else {
        try markdown.feed(input);
        try markdown.finish();
    }
    try sink.document.prepare();
    const cells = try gpa.alloc(vaxis.Cell, @as(usize, size.width) * size.height);
    @memset(cells, .{});
    var screen: vaxis.Screen = .{ .width = size.width, .height = size.height, .width_method = .unicode, .buf = cells };
    const window: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = size.width,
        .height = size.height,
        .screen = &screen,
    };
    const drawn = sink.document.draw(window, .{}, true, true, .{}, .{});
    if (drawn.next.order(.end) != .eq) return &.{};
    return rows(gpa, cells, size.width, drawn.rows, null);
}

const Request = struct { size: Size, text: []const u8, answer: ?[]const u8 = null };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    var buf: [4096]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const bytes = try in.interface.allocRemaining(gpa, .limited(4 * Viewport.capacity));
    const req = try std.json.parseFromSliceLeaky(Request, gpa, bytes, .{});
    const size = req.size;
    if (size.width <= 2 * Composer.box_side or size.width > Viewport.column_width or size.height == 0) return error.InvalidSize;
    const output = if (req.answer) |answer| try std.json.Stringify.valueAlloc(gpa, .{
        .prompt = try message(gpa, size, .sent, req.text),
        .reply = try message(gpa, size, .answer, answer),
    }, .{}) else try std.json.Stringify.valueAlloc(gpa, try draft(gpa, size, req.text), .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, output);
}

test "draft projection requires the entire draft to be visible" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const size: Size = .{ .width = 46, .height = 2 };
    const visible = try draft(arena.allocator(), size, "second\nlast ");
    try std.testing.expectEqual(2, visible.len);
    try std.testing.expectEqualStrings("second", visible[0]);
    try std.testing.expectEqualStrings("last ", visible[1]);
    const clipped = try draft(arena.allocator(), size, "hidden\nsecond\nlast ");
    try std.testing.expectEqual(0, clipped.len);
}
