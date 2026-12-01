const std = @import("std");
const vxfw = @import("vaxis").vxfw;
const InputArea = @import("InputArea.zig");
const Stack = @import("widgets/Stack.zig");
const Layer = @import("widgets/Layer.zig");

pub const Overview = Screen(@import("GroupedList.zig"));
pub const Content = struct {
    shown: vxfw.Widget,

    pub fn widget(self: *Content) vxfw.Widget {
        return self.shown;
    }
};
pub const Session = Screen(Content);

fn Screen(comptime Body: type) type {
    return struct {
        const Self = @This();

        content: *Body,
        input: vxfw.Widget,
        style: @import("vaxis").Style = .{},
        header: ?vxfw.Widget = null,
        tail: ?vxfw.Widget = null,
        host: ?vxfw.Widget = null,
        /// The columns the content, the marker, the activity tail and the Host row are drawn in; null is the whole pane.
        /// Each is drawn exactly this wide, so nothing it paints passes the column's edges.
        column: ?@import("ConversationViewport.zig").Span = null,
        marker: ?vxfw.Widget = null,
        userdata: *anyopaque,
        on_event: *const fn (*anyopaque, *vxfw.EventContext, vxfw.Event) anyerror!void,

        pub const Part = enum { whole, list };

        pub fn widget(self: *Self) vxfw.Widget {
            return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
        }

        pub fn listWidget(self: *Self) vxfw.Widget {
            return .{ .userdata = self, .drawFn = drawList };
        }

        fn drawList(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(raw));
            return self.drawPart(ctx, .list);
        }

        fn event(raw: *anyopaque, ctx: *vxfw.EventContext, value: vxfw.Event) !void {
            const self: *Self = @ptrCast(@alignCast(raw));
            try self.on_event(self.userdata, ctx, value);
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *Self = @ptrCast(@alignCast(raw));
            return self.drawPart(ctx, .whole);
        }

        pub fn drawPart(self: *Self, ctx: vxfw.DrawContext, part: Part) std.mem.Allocator.Error!vxfw.Surface {
            const own = switch (part) {
                .whole => self.widget(),
                .list => self.listWidget(),
            };
            const size = ctx.max.size();
            if (size.width == 0 or size.height == 0) return .empty(own);
            const lower = try ctx.arena.create(Stack);
            const lower_children = try ctx.arena.alloc(Stack.Child, 4);
            var count: usize = 1;
            lower_children[0] = .{ .widget = self.content.widget(), .sizing = .fill };
            if (part == .whole) if (self.marker) |marker| {
                const row = try ctx.arena.create(Marker);
                row.* = .{ .child = marker, .style = self.style };
                lower_children[count] = .{ .widget = row.widget() };
                count += 1;
            };
            if (part == .whole) if (self.tail) |tail| {
                lower_children[count] = .{ .widget = tail };
                count += 1;
            };
            if (part == .whole) if (self.host) |host| {
                lower_children[count] = .{ .widget = host };
                count += 1;
            };
            lower.* = .{ .children = lower_children[0..count] };
            const feed: vxfw.Widget = if (self.column) |span| column: {
                const left = @min(span.x, size.width);
                const padding = try ctx.arena.create(vxfw.Padding);
                padding.* = .{ .child = lower.widget(), .padding = .{ .left = left, .right = size.width - left - @min(span.width, size.width - left) } };
                break :column padding.widget();
            } else lower.widget();
            const upper = try ctx.arena.create(Stack);
            const upper_children = try ctx.arena.alloc(Stack.Child, 2);
            count = 0;
            if (self.header) |header| {
                upper_children[count] = .{ .widget = header };
                count += 1;
            }
            upper_children[count] = .{ .widget = feed, .sizing = .fill };
            upper.* = .{ .children = upper_children[0 .. count + 1] };
            const column = try ctx.arena.create(Stack);
            const column_children = try ctx.arena.alloc(Stack.Child, if (part == .list) 1 else 2);
            column_children[0] = .{ .widget = upper.widget(), .sizing = .fill };
            if (part != .list) column_children[1] = .{ .widget = self.input };
            column.* = .{ .children = column_children };
            var base = try column.widget().draw(ctx);
            try groundBase(ctx, &base, self.style, null);
            const layer = try ctx.arena.create(Layer);
            layer.* = .{ .base = column.widget() };
            var surface = try layer.drawAbove(ctx, base);
            surface.widget = own;
            return surface;
        }
    };
}

fn groundBase(ctx: vxfw.DrawContext, base: *vxfw.Surface, style: @import("vaxis").Style, reserved: ?vxfw.Widget) std.mem.Allocator.Error!void {
    const arena = ctx.arena;
    var ground: Ground = .{ .arena = arena, .cell_arena = ctx.cell_arena, .style = style, .reserved = reserved };
    try ground.collect(base.*, .{ .row = 0, .col = 0 }, base.size);
    if (ground.strips.items.len == 0) return;
    const children = try arena.alloc(vxfw.SubSurface, base.children.len + ground.strips.items.len);
    @memcpy(children[0..base.children.len], base.children);
    @memcpy(children[base.children.len..], ground.strips.items);
    base.children = children;
}

const Ground = struct {
    arena: std.mem.Allocator,
    cell_arena: std.mem.Allocator,
    style: @import("vaxis").Style,
    reserved: ?vxfw.Widget,
    strips: std.ArrayList(vxfw.SubSurface) = .empty,
    const inert: vxfw.Text = .{ .text = "" };

    fn strip(self: *Ground, origin: vxfw.RelativePoint, size: vxfw.Size) std.mem.Allocator.Error!void {
        if (size.width == 0 or size.height == 0) return;
        const surface = try vxfw.Surface.init(self.cell_arena, inert.widget(), size);
        @memset(surface.buffer, .{ .style = self.style });
        try self.strips.append(self.arena, .{ .origin = origin, .surface = surface });
    }

    fn above(_: void, a: *const vxfw.SubSurface, b: *const vxfw.SubSurface) bool {
        return a.origin.row < b.origin.row;
    }

    fn collect(self: *Ground, surface: vxfw.Surface, origin: vxfw.RelativePoint, size: vxfw.Size) std.mem.Allocator.Error!void {
        if (size.width == 0 or size.height == 0 or surface.buffer.len != 0) return;
        if (self.reserved) |slot| if (surface.widget.eql(slot)) return;
        const rows = try self.arena.alloc(*const vxfw.SubSurface, surface.children.len);
        for (surface.children, rows) |*child, *row| row.* = child;
        std.mem.sort(*const vxfw.SubSurface, rows, {}, above);
        var bottom: u16 = 0;
        for (rows) |child| {
            std.debug.assert(child.origin.row >= 0 and child.origin.col >= 0);
            const top: u16 = @min(size.height, @as(u16, @intCast(child.origin.row)));
            const left: u16 = @min(size.width, @as(u16, @intCast(child.origin.col)));
            const height = @min(child.surface.size.height, size.height - top);
            const width = @min(child.surface.size.width, size.width - left);
            if (height == 0) continue;
            // A child wholly inside rows an earlier sibling covered (a footer on a painted box's bottom edge) needs no ground.
            if (top + height <= bottom) continue;
            std.debug.assert(top >= bottom);
            try self.strip(.{ .row = origin.row + bottom, .col = origin.col }, .{ .width = size.width, .height = top - bottom });
            try self.strip(.{ .row = origin.row + top, .col = origin.col }, .{ .width = left, .height = height });
            try self.collect(child.surface, .{ .row = origin.row + top, .col = origin.col + left }, .{ .width = width, .height = height });
            try self.strip(.{ .row = origin.row + top, .col = origin.col + left + width }, .{ .width = size.width - left - width, .height = height });
            bottom = top + height;
        }
        try self.strip(.{ .row = origin.row + bottom, .col = origin.col }, .{ .width = size.width, .height = size.height - bottom });
    }
};

const Marker = struct {
    child: vxfw.Widget,
    style: @import("vaxis").Style,

    fn widget(self: *Marker) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Marker = @ptrCast(@alignCast(raw));
        const width = ctx.max.width.?;
        if (width == 0 or ctx.max.height.? == 0) return .empty(self.widget());
        var row = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = width, .height = 1 });
        @memset(row.buffer, .{ .style = self.style });
        const drawn = try self.child.draw(ctx.withConstraints(.{}, .{ .width = width, .height = 1 }));
        const children = try ctx.arena.alloc(vxfw.SubSurface, 1);
        children[0] = .{ .origin = .{ .row = 0, .col = width - drawn.size.width }, .surface = drawn, .z_index = 1 };
        row.children = children;
        return row;
    }
};

test "App screens compose content input facts status and an overlay without owning the draft" {
    var bytes = "kept draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 4);
    var input: InputArea = .{ .composer = .{ .editor = &editor } };
    var list: @import("GroupedList.zig") = .{};
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    var transcript: @import("DocumentView.zig") = .{};
    transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
    var events: usize = 0;
    const Handler = struct {
        fn event(raw: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {
            const count: *usize = @ptrCast(@alignCast(raw));
            count.* += 1;
        }
    };
    var overview: Overview = .{ .content = &list, .input = input.widget(), .userdata = &events, .on_event = Handler.event };
    var facade: Content = .{ .shown = transcript.widget() };
    var session: Session = .{ .content = &facade, .input = input.widget(), .userdata = &events, .on_event = Handler.event };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var event_context: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]vxfw.Widget{ overview.widget(), session.widget() }) |screen| {
        try screen.handleEvent(&event_context, .tick);
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
        const drawn = try screen.draw(ctx);
        try std.testing.expectEqual(@as(usize, 1), drawn.children.len);
        const column = drawn.children[0].surface;
        try std.testing.expectEqual(@as(i17, 21), column.children[1].origin.row);
        try std.testing.expect(column.children[1].surface.widget.eql(input.widget()));
        for ([_]vxfw.Size{ .{ .width = 1, .height = 1 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 } }) |size| {
            const tiny = try screen.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
            try std.testing.expect(tiny.size.width <= size.width and tiny.size.height <= size.height);
        }
        try std.testing.expectEqualStrings("kept draft", editor.text());
        try std.testing.expectEqual(@as(usize, 4), editor.cursor());
    }
    try std.testing.expectEqual(@as(usize, 2), events);
    const header: vxfw.Text = .{ .text = "Counts" };
    const tail: vxfw.Text = .{ .text = "Working\nQueued" };
    const marker: vxfw.Text = .{ .text = "Up" };
    session.header = header.widget();
    session.tail = tail.widget();
    session.marker = marker.widget();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
    const active = try session.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 1), active.children.len);
    const column = active.children[0].surface;
    const upper = column.children[0].surface;
    const lower = upper.children[1];
    try std.testing.expectEqual(@as(i17, 19), lower.origin.row + lower.surface.children[2].origin.row);
    const marker_row = lower.surface.children[1];
    try std.testing.expectEqual(vxfw.RelativePoint{ .row = 18, .col = 0 }, vxfw.RelativePoint{ .row = lower.origin.row + marker_row.origin.row, .col = marker_row.origin.col });
    try std.testing.expectEqual(@as(u16, 80), marker_row.surface.size.width);
    try std.testing.expectEqual(@as(i17, 78), marker_row.surface.children[0].origin.col);
    try std.testing.expectEqual(@as(u8, 1), marker_row.surface.children[0].z_index);
    try std.testing.expectEqual(@as(u16, 17), lower.surface.children[0].surface.size.height);
    try std.testing.expectEqual(@as(i17, 21), column.children[1].origin.row);
    session.tail = null;
    const browsing = try session.widget().draw(ctx);
    const browsing_lower = browsing.children[0].surface.children[0].surface.children[1];
    const browsing_marker = browsing_lower.surface.children[1];
    try std.testing.expectEqual(vxfw.RelativePoint{ .row = 20, .col = 0 }, vxfw.RelativePoint{ .row = browsing_lower.origin.row + browsing_marker.origin.row, .col = browsing_marker.origin.col });
    try std.testing.expectEqual(@as(u16, 19), browsing_lower.surface.children[0].surface.size.height);
    for ([_]vxfw.Size{ .{ .width = 1, .height = 1 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 } }) |size| {
        const tiny = try session.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
        try std.testing.expect(tiny.size.width <= size.width and tiny.size.height <= size.height);
        for (tiny.children) |child| try std.testing.expect(child.z_index != 1);
    }
}

test "App screens render the original composition with painted marker rows" {
    const vaxis = @import("vaxis");
    const TestContent = struct {
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), ctx.max.size());
            @memset(surface.buffer, .{ .char = .{ .grapheme = "c", .width = 1 }, .style = .{ .dim = true } });
            return surface;
        }
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
    };
    var bytes = "draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 2);
    var input: InputArea = .{ .composer = .{ .editor = &editor } };
    var content: TestContent = .{};
    var screen: Screen(TestContent) = .{ .content = &content, .input = input.widget(), .userdata = &content, .on_event = TestContent.event, .style = .{ .bg = .{ .index = 4 } } };
    const header: vxfw.Text = .{ .text = "Header", .style = .{ .bold = true } };
    const tail: vxfw.Text = .{ .text = "Tail\nSecond" };
    const marker: vxfw.Text = .{ .text = "Up" };
    const overlay: vxfw.Text = .{ .text = "Panel" };
    vxfw.DrawContext.init(.unicode);
    var hash: std.hash.Wyhash = .init(0);
    for ([_]u16{ 0, 1, 2, 7, 46, 140 }) |width| for ([_]u16{ 0, 1, 2, 5, 10, 24 }) |height| for (0..16) |flags| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        screen.header = if (flags & 1 != 0) header.widget() else null;
        screen.tail = if (flags & 2 != 0) tail.widget() else null;
        screen.marker = if (flags & 4 != 0) marker.widget() else null;
        input.panel = if (flags & 8 != 0) .{ .inline_panel = overlay.widget() } else null;
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        const surface = try screen.widget().draw(ctx);
        try std.testing.expectEqual(@as(usize, 0), surface.buffer.len);
        var terminal: vaxis.Screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = try arena.allocator().alloc(vaxis.Cell, @as(usize, width) * height) };
        @memset(terminal.buf, .{});
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &terminal };
        try surface.render(window, input.composer.widget());
        if (screen.marker != null and input.panel == null and width > 0 and height > 0) {
            const upper = surface.children[0].surface.children[0].surface;
            const lower = upper.children[upper.children.len - 1];
            const row = lower.surface.children[1];
            if (row.surface.size.height > 0) {
                const y: u16 = @intCast(lower.origin.row + row.origin.row);
                const chip = row.surface.children[0];
                for (0..@intCast(chip.origin.col)) |x| {
                    try std.testing.expectEqual(screen.style.bg, terminal.readCell(@intCast(x), y).?.style.bg);
                }
            }
        }
        for (terminal.buf) |cell| {
            hash.update(cell.char.grapheme);
            std.hash.autoHash(&hash, cell.char.width);
            std.hash.autoHash(&hash, cell.style);
        }
    };
    // Digest refreshed for the closed composer box with a one-cell footer lead (2026-12-01).
    try std.testing.expectEqual(@as(u64, 3947209404781037085), hash.final());
}

test "App screens update layout state through exhausted resizes for every optional row combination" {
    const GroupedList = @import("GroupedList.zig");
    const Row = struct {
        text: vxfw.Text,
        calls: usize = 0,
        max: vxfw.Size = .{},

        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw };
        }

        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.max = ctx.max.size();
            return self.text.widget().draw(ctx);
        }

        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
    };
    var bytes = "draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 2);
    var input: InputArea = .{ .composer = .{ .editor = &editor } };
    const document = try std.testing.allocator.create(@import("ConversationViewport.zig").Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    const rows: [4]GroupedList.Row = @splat(.{ .segments = &.{.{ .text = "Session", .style = .{} }} });

    for (0..8) |flags| for (1..11) |small_height| {
        var all: []const GroupedList.Row = rows[0..3];
        var list: GroupedList = .{ .props = .{ .rows = .of(&all) } };
        var transcript: @import("DocumentView.zig") = .{};
        transcript.present(.{ .caps = .{ .width = .unicode }, .document = document });
        var overview: Overview = .{ .content = &list, .input = input.widget(), .userdata = &list, .on_event = Row.event };
        var facade: Content = .{ .shown = transcript.widget() };
        var session: Session = .{ .content = &facade, .input = input.widget(), .userdata = &transcript, .on_event = Row.event };
        inline for (.{ &overview, &session }) |screen| {
            var header: Row = .{ .text = .{ .text = "Header" } };
            var tail: Row = .{ .text = .{ .text = "Tail\nSecond" } };
            var marker: Row = .{ .text = .{ .text = "Up" } };
            screen.header = if (flags & 1 != 0) header.widget() else null;
            screen.tail = if (flags & 2 != 0) tail.widget() else null;
            screen.marker = if (flags & 4 != 0) marker.widget() else null;
            const heights = [_]u16{ 24, @intCast(small_height), @intCast(small_height), @intCast(small_height), @intCast(small_height), 24 };
            for (heights, [_]usize{ 3, 3, 0, 1, 4, 4 }) |height, count| {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                all = rows[0..count];
                list.props.rows = .of(&all);
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = height }, .cell_size = .{} };
                const input_height = (try input.widget().draw(ctx)).size.height;
                const header_room = height - input_height;
                const header_height = if (screen.header != null) @min(1, header_room) else 0;
                const tail_room = header_room - header_height;
                const tail_height = if (screen.tail != null) @min(2, tail_room) else 0;
                const marker_room = tail_room - tail_height;
                const marker_height: u16 = if (screen.marker != null and marker_room > 0) 1 else 0;
                const content_height = marker_room - marker_height;
                header.calls = 0;
                tail.calls = 0;
                marker.calls = 0;
                _ = try screen.widget().draw(ctx);
                try std.testing.expectEqual(@intFromBool(screen.header != null), header.calls);
                try std.testing.expectEqual(@intFromBool(screen.tail != null), tail.calls);
                try std.testing.expectEqual(marker_height, marker.calls);
                if (screen.header != null) try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = header_room }, header.max);
                if (screen.tail != null) try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = tail_room }, tail.max);
                if (marker_height > 0) try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = 1 }, marker.max);
                if (@TypeOf(screen) == *Session) {
                    try std.testing.expectEqual(vxfw.Size{ .width = 80, .height = content_height }, transcript.size);
                } else {
                    try std.testing.expectEqual(@as(?u32, @intCast(count)), list.list.item_count);
                    try std.testing.expectEqual(@as(u32, 0), list.shown.first);
                    try std.testing.expectEqual(@as(u32, @intCast(@min(count, content_height))), list.shown.end);
                    try std.testing.expectEqual(@min(count, content_height), list.shown_at.len);
                }
                try std.testing.expectEqualStrings("draft", editor.text());
                try std.testing.expectEqual(@as(usize, 2), editor.cursor());
            }
        }
    };
}

test "SUI-35 App screens retain one pane of cells in the cell arena" {
    const vaxis = @import("vaxis");
    const Body = struct {
        short: bool = false,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const size = ctx.max.size();
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = if (self.short) size.width / 2 else size.width, .height = if (self.short) size.height / 2 else size.height });
            @memset(surface.buffer, .{ .char = .{ .grapheme = "c", .width = 1 } });
            return surface;
        }
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
        fn cells(surface: vxfw.Surface, storage: []const u8) !usize {
            const start = @intFromPtr(storage.ptr);
            const end = start + storage.len;
            if (surface.buffer.len > 0) {
                const ptr = @intFromPtr(surface.buffer.ptr);
                try std.testing.expect(ptr >= start and ptr + std.mem.sliceAsBytes(surface.buffer).len <= end);
            }
            if (surface.children.len > 0) {
                const ptr = @intFromPtr(surface.children.ptr);
                try std.testing.expect(ptr < start or ptr >= end);
            }
            var count = surface.buffer.len;
            for (surface.children) |child| count += try cells(child.surface, storage);
            return count;
        }
        // A sibling that paints over another (a footer on a composer's bottom edge) is an intended double count.
        // Only siblings that hold their own cells count; a wrapper's rect is allocated in its descendants.
        fn painted(surface: vxfw.Surface) usize {
            var count: usize = 0;
            for (surface.children, 0..) |a, i| {
                for (surface.children[i + 1 ..]) |b| count += overlapArea(a, b);
                count += painted(a.surface);
            }
            return count;
        }
        fn overlapArea(a: vxfw.SubSurface, b: vxfw.SubSurface) usize {
            if (a.surface.buffer.len == 0 or b.surface.buffer.len == 0) return 0;
            const top = @max(@as(i32, a.origin.row), @as(i32, b.origin.row));
            const bottom = @min(@as(i32, a.origin.row) + a.surface.size.height, @as(i32, b.origin.row) + b.surface.size.height);
            const left = @max(@as(i32, a.origin.col), @as(i32, b.origin.col));
            const right = @min(@as(i32, a.origin.col) + a.surface.size.width, @as(i32, b.origin.col) + b.surface.size.width);
            if (bottom <= top or right <= left) return 0;
            return @as(usize, @intCast(bottom - top)) * @as(usize, @intCast(right - left));
        }
    };
    var bytes = "draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 0);
    var input: InputArea = .{ .composer = .{ .editor = &editor } };
    var body: Body = .{};
    var screen: Screen(Body) = .{ .content = &body, .input = input.widget(), .userdata = &body, .on_event = Body.event, .style = .{ .bg = .{ .index = 4 } } };
    for ([_]bool{ false, true }) |short| for ([_]u16{ 0, 1, 2 }) |inset| for ([_]u16{ 1, 2, 46, 120, 250 }) |width| for ([_]u16{ 1, 2, 5, 40, 70 }) |height| for ([_]Screen(Body).Part{ .whole, .list }) |part| {
        body.short = short;
        screen.column = .{ .x = inset, .width = width };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const storage = try std.testing.allocator.alignedAlloc(u8, .of(vaxis.Cell), 65536 + 4 * @as(usize, width) * height * @sizeOf(vaxis.Cell));
        defer std.testing.allocator.free(storage);
        var cell_arena: std.heap.FixedBufferAllocator = .init(storage);
        const widget = if (part == .whole) screen.widget() else screen.listWidget();
        const drawn = try widget.draw(.{ .arena = arena.allocator(), .cell_arena = cell_arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        try std.testing.expectEqual(@as(usize, width) * height, try Body.cells(drawn, storage) - Body.painted(drawn));
    };
}

test "SUI-32 App screens ground uncovered content and preserve content hit targets" {
    const vaxis = @import("vaxis");
    const Body = struct {
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
        }
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const size = ctx.max.size();
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = size.width / 2, .height = size.height / 2 });
            @memset(surface.buffer, .{ .char = .{ .grapheme = "x", .width = 1 }, .style = .{ .bg = .{ .index = 2 } } });
            return surface;
        }
    };
    const style: vaxis.Style = .{ .bg = .{ .index = 4 }, .fg = .{ .index = 7 } };
    const empty: vxfw.Text = .{ .text = "" };
    var body: Body = .{};
    var screen: Screen(Body) = .{ .content = &body, .input = empty.widget(), .userdata = &body, .on_event = Body.event, .style = style };
    for ([_]u16{ 0, 1, 2 }) |inset| for ([_]u16{ 1, 2, 7, 46, 120, 250 }) |width| for ([_]u16{ 1, 2, 5, 40, 70 }) |height| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        screen.column = .{ .x = inset, .width = width };
        const frame = try screen.listWidget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} });
        var terminal: vaxis.Screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = try alloc.alloc(vaxis.Cell, @as(usize, width) * height) };
        @memset(terminal.buf, .{});
        try frame.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &terminal }, empty.widget());
        const left = @min(inset, width);
        for (0..height) |y| for (0..width) |x| {
            const covered = x >= left and x < left + (width - left) / 2 and y < height / 2;
            const expected: vaxis.Cell = if (covered) .{ .char = .{ .grapheme = "x", .width = 1 }, .style = .{ .bg = .{ .index = 2 } } } else .{ .style = style };
            try std.testing.expectEqualDeep(expected, terminal.readCell(@intCast(x), @intCast(y)).?);
            var hits: std.ArrayList(vxfw.HitResult) = .empty;
            try frame.hitTest(alloc, &hits, .{ .row = @intCast(y), .col = @intCast(x) });
            var body_hit = false;
            for (hits.items) |hit| if (hit.widget.eql(body.widget())) {
                body_hit = true;
            };
            try std.testing.expectEqual(covered, body_hit);
        };
    };
}

test "App screens draw the content exactly as wide as its column, so nothing it paints passes either edge" {
    const vaxis = @import("vaxis");
    const Body = struct {
        width: u16 = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
        }
        fn event(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) !void {}
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // A body that fills all the room it is given, as a code band or a hover look does.
            const size = ctx.max.size();
            self.width = size.width;
            const surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
            @memset(surface.buffer, .{ .char = .{ .grapheme = "x", .width = 1 } });
            return surface;
        }
    };
    const empty: vxfw.Text = .{ .text = "" };
    var body: Body = .{};
    var screen: Screen(Body) = .{ .content = &body, .input = empty.widget(), .userdata = &body, .on_event = Body.event, .column = .{ .x = 3, .width = 10 } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const frame = try screen.widget().draw(.{ .arena = alloc, .cell_arena = alloc, .min = .{}, .max = .{ .width = 20, .height = 4 }, .cell_size = .{} });
    var terminal: vaxis.Screen = .{ .width = 20, .height = 4, .width_method = .unicode, .buf = try alloc.alloc(vaxis.Cell, 20 * 4) };
    @memset(terminal.buf, .{});
    try frame.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 4, .screen = &terminal }, empty.widget());
    // Hand-computed: the column is cells 3 to 12 of a 20-cell pane.
    try std.testing.expectEqual(@as(u16, 10), body.width);
    for (0..20) |x| try std.testing.expectEqual(x >= 3 and x < 13, std.mem.eql(u8, terminal.readCell(@intCast(x), 0).?.char.grapheme, "x"));
}
