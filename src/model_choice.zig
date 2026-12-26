const std = @import("std");
const fuzzy = @import("fuzzy_match.zig");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const connection = @import("connection.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const List = @import("widgets/List.zig");
const picker = @import("model_picker.zig");
const picker_view = @import("model_picker_view.zig");
const catalog = @import("model_catalog.zig");
const Editor = @import("DraftEditor.zig");
const keymap = @import("keymap.zig");
const keypress = @import("keypress.zig");
const panel_editor = @import("panel_editor.zig");
const Panel = @import("widgets/Panel.zig");
const cell_line = vxfw.cell_line;
const Hover = @import("widgets/Hover.zig");
const step = @import("model_choice_step.zig");
const lit = @import("widgets/lit.zig");
const Self = @This();
const RowInset = @import("widgets/RowInset.zig");

pub const Snapshot = picker.Snapshot;
pub const Source = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque) Snapshot,
};

pub const Props = struct {
    unicode: bool = true,
    show_more: bool = true,
    userdata: ?*anyopaque = null,
    on_pick: ?*const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void = null,
    ground: vaxis.Style = .{},
    selection: vaxis.Style = .{ .reverse = true },
    hover_style: vaxis.Style = .{ .ul_style = .single },
    quiet: vaxis.Style = .{ .dim = true },
};

props: Props = .{},
state: step.State = .{},
source: ?Source = null,
revision: u64 = 0,
menu: *const picker.Menu = &picker.fallback,
filter_drawn: bool = false,
scroll: usize = 0,
query_bytes: [catalog.max_model_bytes]u8 = undefined,
editor: Editor = .initLocked(&.{}, .line_refusals_release),
paste_start_len: ?usize = null,
hits: []const usize = &.{},
hover: Hover = .{},
kept_bytes: [catalog.max_model_bytes]u8 = undefined,
kept_len: usize = 0,

pub fn present(self: *Self, props: Props) void {
    self.props = props;
}

fn keepFocus(self: *Self) void {
    self.kept_len = 0;
    if (!self.state.active) return;
    const at = self.state.focus.selected() orelse return;
    if (at >= self.menu.entries.len) return;
    const id = self.menu.entries[at].id;
    if (id.len > self.kept_bytes.len) return;
    @memcpy(self.kept_bytes[0..id.len], id);
    self.kept_len = id.len;
}

fn bind(self: *Self, menu: *const picker.Menu, revision: u64, bound: step.Bound) void {
    self.menu = menu;
    self.revision = revision;
    self.hits = &.{};
    self.hover.targets = &.{};
    _ = self.state.update(.{ .bind = bound });
    self.keepFocus();
}

fn context(self: *const Self) step.Context {
    return self.state.context(self.editor.text());
}

pub fn isActive(self: *const Self) bool {
    return self.state.active;
}

pub fn takesTyped(self: *const Self) bool {
    return self.state.active and self.state.accept_typed;
}

fn held(self: *const Self) step.Held {
    return .{
        .menu = self.menu,
        .revision = self.revision,
        .fallback = self.menu == &picker.fallback,
        .focused = self.state.focus.selected() != null,
        .kept = self.kept_bytes[0..self.kept_len],
    };
}

pub fn open(self: *Self, menu: ?*const picker.Menu, provider: connection.Name, current: []const u8) void {
    self.openWith(menu, provider, current, false);
}

fn openWith(self: *Self, menu: ?*const picker.Menu, provider: connection.Name, current: []const u8, accept_typed: bool) void {
    self.retireFrame();
    self.source = null;
    self.menu = menu orelse &picker.fallback;
    self.editor = .initLocked(&self.query_bytes, .line_refusals_release);
    self.paste_start_len = null;
    self.scroll = 0;
    self.state = .opened(self.menu.entries, provider, current, accept_typed);
    self.keepFocus();
}

pub fn openSource(self: *Self, source: Source, provider: connection.Name, current: []const u8) void {
    self.openSourceWith(source, provider, current, false);
}

fn openSourceWith(self: *Self, source: Source, provider: connection.Name, current: []const u8, accept_typed: bool) void {
    const snapshot = source.read(source.context);
    self.openWith(snapshot.menu, provider, current, accept_typed);
    self.source = source;
    self.revision = snapshot.revision;
}

pub fn openStartup(self: *Self, source: Source, provider: connection.Name) void {
    self.openSourceWith(source, provider, "", true);
}

pub fn validate(self: *Self) bool {
    if (!self.state.active) return false;
    if (self.source) |source| {
        const snapshot = source.read(source.context);
        const menu = snapshot.menu orelse &picker.fallback;
        const read: step.Read = .{ .menu = menu, .released = snapshot.menu == null, .revision = snapshot.revision };
        switch (step.settle(self.held(), read, self.context())) {
            .keep => {},
            .cancel => self.cancel(),
            .bind => |bound| self.bind(menu, snapshot.revision, bound),
        }
    }
    return self.state.active;
}

pub fn inPaste(self: *const Self) bool {
    return self.paste_start_len != null;
}

pub fn takesKey(key: vaxis.Key) bool {
    if (keypress.named(key)) |name| if (@import("tui_keys.zig").focus.get(name) != null) return true;
    return keypress.named(key) == null or key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{}) or key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{});
}

pub fn cancel(self: *Self) void {
    _ = self.editor.blur();
    _ = self.state.update(.cancel);
    self.retireFrame();
    self.keepFocus();
}

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
}

pub fn field(self: *Self, index: usize) Panel.CustomChoice {
    return .{ .field = index, .widget = self.widget(), .draw_with_value = drawField, .reset_draw = resetDraw };
}

fn resetDraw(raw: *anyopaque) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.retireFrame();
}

fn retireFrame(self: *Self) void {
    self.filter_drawn = false;
    self.hits = &.{};
    self.hover.targets = &.{};
}

const Input = struct { surface: vxfw.Surface, editable: bool };

fn drawInput(self: *Self, ctx: vxfw.DrawContext) std.mem.Allocator.Error!Input {
    const size = ctx.max.size();
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.props.ground });
    if (size.width == 0 or size.height == 0) return .{ .surface = surface, .editable = false };
    const original = self.editor.text();
    const bytes = try Panel.displayText(ctx.arena, original, self.props.unicode);
    const cursor = (try Panel.displayText(ctx.arena, original[0..self.editor.cursor()], self.props.unicode)).len;
    const tail = try Panel.displayText(ctx.arena, self.state.failure orelse if (self.state.no_match and !self.state.accept_typed) " · no matches" else "", self.props.unicode);
    const tail_width: u16 = @intCast(@min(ctx.stringWidth(tail), size.width));
    const edit_width = size.width - tail_width;
    const edit = cell_line.viewport(ctx, bytes, cursor, edit_width, .grapheme);
    _ = cell_line.paint(ctx, surface, edit.text, 0, 0, self.props.ground, edit_width);
    _ = cell_line.paint(ctx, surface, tail, edit_width, 0, self.props.quiet, size.width);
    if (edit_width > 0 and self.state.focus == .filter) surface.cursor = .{ .row = 0, .col = edit.caret };
    return .{ .surface = surface, .editable = edit_width > 0 };
}

pub fn pickProvider(self: *const Self) *const connection.Name {
    return &self.state.provider;
}

pub fn pickedForStartup(self: *const Self) bool {
    return !self.state.active and self.state.accept_typed;
}

fn row(self: *const Self, entry: picker.Entry) ?picker.Row {
    return step.row(self.context(), entry);
}

fn view(self: *const Self, editable: bool) step.View {
    return .{ .menu = self.menu, .query = self.editor.text(), .filter_drawn = editable };
}

fn move(self: *Self, down: bool) void {
    _ = self.state.update(.{ .move = .{ .view = self.view(self.filter_drawn), .hits = self.hits, .down = down } });
}

fn pick(self: *Self, ctx: *vxfw.EventContext) !void {
    var typed: [catalog.max_model_bytes]u8 = undefined;
    const id = switch (self.state.pick(self.view(self.filter_drawn))) {
        .none, .refused => return,
        .typed => |text| blk: {
            @memcpy(typed[0..text.len], text);
            break :blk typed[0..text.len];
        },
        .entry => |at| self.menu.entries[at].id,
    };
    self.cancel();
    if (self.props.on_pick) |callback| try callback(self.props.userdata.?, ctx, id);
}

fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
    if (input == .focus_in) return;
    const focus_left = input == .focus_out;
    const self: *Self = @ptrCast(@alignCast(raw));
    defer self.keepFocus();
    if (!self.validate()) {
        try self.hover.handleEvent(ctx, .mouse_leave);
        ctx.redraw = true;
        if (!focus_left) ctx.consumeEvent();
        return;
    }
    try self.hover.handleEvent(ctx, input);
    if (input == .key_press and !self.inPaste() and !takesKey(input.key_press)) return;
    if (input == .mouse) {
        const mouse = input.mouse;
        if (@import("widgets/pointer.zig").wheelDown(mouse.button)) |down| {
            self.move(down);
        } else if (mouse.button == .left) {
            if (mouse.type != .press or mouse.row < 0) return;
            const at: usize = @intCast(mouse.row);
            if (at >= self.hits.len or !self.hover.targets[at].contains(mouse.col, mouse.row)) return;
            _ = self.state.update(.{ .click = self.hits[at] });
            try self.pick(ctx);
        } else return;
        ctx.consumeAndRedraw();
        return;
    }
    if (input == .key_press and !self.inPaste()) {
        const key = input.key_press;
        if (@import("keypress.zig").named(key)) |name| if (@import("tui_keys.zig").focus.get(name)) |direction| {
            _ = self.state.update(.{ .tab = .{ .hits = self.hits, .filter_drawn = self.filter_drawn, .reverse = direction == .previous } });
            ctx.consumeAndRedraw();
            return;
        };
        if (key.matches(vaxis.Key.escape, .{})) return;
        if (key.matches(vaxis.Key.up, .{})) {
            self.move(false);
            ctx.consumeAndRedraw();
            return;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            self.move(true);
            ctx.consumeAndRedraw();
            return;
        }
    }
    var backup: [catalog.max_model_bytes]u8 = undefined;
    @memcpy(backup[0..self.editor.text().len], self.editor.text());
    const length = self.editor.text().len;
    const cursor = self.editor.cursor();
    const prior_len = if (self.state.accept_typed and self.editor.pasting()) self.paste_start_len.? else length;
    if (input == .paste_start) self.paste_start_len = length;
    defer if (input == .paste_end) {
        self.paste_start_len = null;
    };
    var note = self.state.failure;
    const outcome = panel_editor.event(&self.editor, input, self.inPaste(), &note);
    _ = self.state.update(.{ .noted = note });
    if (outcome == .submit) {
        try self.pick(ctx);
    } else if (outcome != .refused and (!self.state.accept_typed or self.editor.takesInsertion())) {
        if (self.editor.text().len != prior_len) {
            if (self.state.update(.{ .typed = .{ .entries = self.menu.entries, .query = self.editor.text() } }) == .revert) self.editor.revert(backup[0..length], cursor);
        } else if (self.editor.cursor() != cursor) _ = self.state.update(.caret);
    }
    ctx.redraw = true;
    if (!focus_left) ctx.consumeEvent();
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    return (try drawField(raw, ctx, 0)).rows;
}

fn drawField(raw: *anyopaque, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!Panel.CustomChoice.Drawn {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.retireFrame();
    if (!self.validate()) return .{ .rows = try vxfw.Surface.init(ctx.cell_arena, self.widget(), .{ .width = ctx.max.size().width, .height = 0 }) };
    const input = if (width > 0) try self.drawInput(ctx.withConstraints(.{}, .{ .width = width, .height = 1 })) else null;
    const editable = if (input) |shown| shown.editable else false;
    const enter = self.state.target(self.view(editable));
    const rows = try self.drawRows(ctx, enter);
    self.filter_drawn = editable;
    return .{ .rows = rows, .value = if (input) |shown| shown.surface else null };
}

fn drawRows(self: *Self, ctx: vxfw.DrawContext, enter: step.State.Pick) std.mem.Allocator.Error!vxfw.Surface {
    const limit = ctx.max.size();
    if (limit.height == 0) return vxfw.Surface.init(ctx.cell_arena, self.widget(), limit);
    var places: std.array_list.Managed(step.Place) = .init(ctx.arena);
    for (0..self.menu.entries.len) |at| if (step.place(self.context(), self.menu.entries, at)) |found| try places.append(found);
    std.mem.sort(step.Place, places.items, {}, struct {
        fn lessThan(_: void, left: step.Place, right: step.Place) bool {
            return left.before(right);
        }
    }.lessThan);
    var indices: std.array_list.Managed(usize) = .init(ctx.arena);
    const anchor = enter.anchor(self.state.focus);
    var selected_row: usize = 0;
    for (places.items) |found| {
        if (anchor == found.at) selected_row = indices.items.len;
        try indices.append(found.at);
    }
    const size: vxfw.Size = .{ .width = limit.width, .height = @intCast(@min(limit.height, indices.items.len)) };
    var surface = try vxfw.Surface.init(ctx.cell_arena, self.widget(), size);
    @memset(surface.buffer, .{ .style = self.props.ground });
    if (size.width == 0 or size.height == 0) return surface;
    const capacity = size.height - @intFromBool(self.props.show_more and indices.items.len > size.height and size.height > 1);
    var range = List.fixedRange(self.scroll, selected_row, indices.items.len, capacity);
    if (range.end == indices.items.len and capacity < size.height) {
        range = List.fixedRange(range.first, selected_row, indices.items.len, size.height);
    }
    self.scroll = range.first;
    const shown = indices.items[range.first..range.end];
    var widest: usize = 0;
    for (shown) |at| widest = @max(widest, self.menu.entries[at].id.len);
    self.hits = shown;
    const targets = try ctx.arena.alloc(Hover.Rect, shown.len);
    for (targets, 0..) |*target, y| target.* = .{ .row = @intCast(y), .width = size.width };
    self.hover.targets = targets;
    const limited = if (self.menu == &picker.fallback) connection_names.NameSet{} else if (self.source) |source| source.read(source.context).limited else connection_names.NameSet{};
    for (shown, 0..) |at, y| {
        const entry = self.menu.entries[at];
        const picked = self.row(entry).?;
        const facts: lit.Row = .{
            .live = .{
                .cursor = if (enter == .entry and enter.entry == at) .enter else .none,
                .hovered = self.hover.contains(targets[y]),
                .current = picked.current,
            },
        };
        const style = switch (lit.row(facts)) {
            .plain, .kept => self.props.ground,
            .cursor => self.props.selection,
            .hover => self.props.hover_style,
        };
        for (0..size.width) |x| surface.writeCell(@intCast(x), @intCast(y), .{ .style = style });
        const inset = RowInset.bounds(size.width);
        const mark_col: u16 = @min(3, inset.end);
        const text_col: u16 = mark_col + 2;
        const note_bytes = try ctx.arena.alloc(u8, picker.max_limit_note);
        const limit_note = picker.limitNote(note_bytes[0..picker.max_limit_note], entry.offers, picked.offer.provider, limited, self.props.unicode);
        const refusal = limit_note == null and picked.offer.refused;
        const note: ?[]const u8 = if (refusal) picker.refused_note else limit_note;
        const gap = 2;
        const room = inset.end -| text_col;
        const short = "refused";
        const reserve: usize = if (refusal and room >= ctx.stringWidth(entry.id) + gap + short.len) gap + short.len else 0;
        const line = try picker_view.modelLine(ctx.arena, entry.id, picked.offer.context_window, widest, room - reserve, self.props.unicode);
        _ = cell_line.paint(ctx, surface, lit.mark(facts, self.props.unicode), mark_col, @intCast(y), Panel.quietOn(self.props.quiet, style), inset.end);
        _ = cell_line.paint(ctx, surface, line.text, text_col, @intCast(y), style, inset.end);
        var marked = style;
        marked.bold = true;
        var spans = (fuzzy.Hit{ .score = 0, .marked = picked.marked }).spans();
        while (spans.next()) |span| {
            const stop = @min(span.start + span.len, line.id_shown);
            if (span.start >= stop) break;
            const column = @as(usize, text_col) + ctx.stringWidth(entry.id[0..span.start]);
            if (column < inset.end) _ = cell_line.paint(ctx, surface, entry.id[span.start..stop], @intCast(column), @intCast(y), marked, inset.end);
        }
        if (note) |text| {
            var dim = style;
            dim.dim = true;
            const start: usize = @as(usize, text_col) + ctx.stringWidth(line.text) + gap;
            const available = inset.end -| start;
            if (refusal and available < short.len) continue;
            const label = if (refusal and available < text.len) short else text;
            if (start < inset.end) _ = cell_line.paint(ctx, surface, label, @intCast(start), @intCast(y), dim, inset.end);
        }
    }
    if (self.props.show_more and range.end < indices.items.len and size.height > 1) {
        const more = try std.fmt.allocPrint(ctx.arena, "{s} {d} more", .{ if (self.props.unicode) "↓" else "v", indices.items.len - range.end });
        _ = cell_line.paint(ctx, surface, more, @min(3, size.width), size.height - 1, self.props.quiet, size.width);
    }
    return surface;
}

const test_offers = [_]picker.Offer{
    .{ .provider = provider_route.nameOf(.codex) },
    .{ .provider = provider_route.nameOf(.chatgpt) },
    .{ .provider = provider_route.nameOf(.openai) },
};

const Fixture = struct {
    picked: ?[]const u8 = null,
    fn pickModel(raw: *anyopaque, _: *vxfw.EventContext, id: []const u8) !void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.picked = id;
    }
};

fn press(choice: *Self, ctx: *vxfw.EventContext, key: u21) !void {
    try choice.widget().handleEvent(ctx, .{ .key_press = .{ .codepoint = key } });
}

fn styledRows(surface: vxfw.Surface, style: vaxis.Style) usize {
    var count: usize = 0;
    for (0..surface.size.height) |at_row| {
        if (std.meta.eql(surface.readCell(5, @intCast(at_row)).style, style)) count += 1;
    }
    return count;
}

const Second = struct {
    picked: ?[]const u8 = null,
    fn pickModel(raw: *anyopaque, _: *vxfw.EventContext, id: []const u8) !void {
        const self: *Second = @ptrCast(@alignCast(raw));
        self.picked = id;
    }
};

test "startup model entry lights the ID Enter will submit and leaves a different or invalid match unlit" {
    const provider = connection.Name.parse("loopback").?;
    const listed = [_]picker.Entry{.{ .id = "model-listed", .offers = &.{.{ .provider = provider }} }};
    const Case = struct {
        entries: []const picker.Entry,
        text: []const u8,
        key: ?u21 = null,
        width: u16 = 46,
        highlighted: ?bool = null,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .entries = &.{}, .text = "model", .expected = "model" },
        .{ .entries = &.{}, .text = "two words", .expected = "" },
        .{ .entries = &listed, .text = "model", .highlighted = false, .expected = "model" },
        .{ .entries = &listed, .text = "model listed", .highlighted = false, .expected = "" },
        .{ .entries = &listed, .text = "model-listed", .highlighted = true, .expected = "model-listed" },
        .{ .entries = &listed, .text = "model", .key = vaxis.Key.down, .highlighted = true, .expected = "model-listed" },
        .{ .entries = &listed, .text = "model", .key = vaxis.Key.tab, .highlighted = true, .expected = "model-listed" },
        .{ .entries = &listed, .text = "model", .width = 21, .highlighted = true, .expected = "model-listed" },
        .{ .entries = &listed, .text = "unlisted-id", .key = vaxis.Key.down, .expected = "unlisted-id" },
        .{ .entries = &listed, .text = "", .highlighted = true, .expected = "model-listed" },
        .{ .entries = &listed, .text = "", .key = vaxis.Key.down, .highlighted = true, .expected = "model-listed" },
    };
    const notifications = [_][]const vxfw.Event{
        &.{},
        &.{.focus_in},
        &.{.focus_out},
        &.{ .focus_out, .focus_in },
        &.{ .mouse_enter, .mouse_leave },
    };
    for (cases) |case| for (notifications) |sequence| {
        var live: Swap = .{};
        live.replace(case.entries);
        var picked: Picked = .{};
        var choice: Self = .{ .props = .{ .userdata = &picked, .on_pick = Picked.save } };
        choice.openStartup(.{ .context = &live, .read = Swap.read }, provider);
        var panel: Panel = .{ .props = .{ .fields = &.{.{ .label = "Model", .value = "" }}, .custom_choice = choice.field(0) } };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = 46 }, .max = .{ .width = 46, .height = 6 }, .cell_size = .{} };
        _ = try panel.widget().draw(draw_ctx);
        for (case.text) |char| try panel.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = char, .text = &.{char} } });
        if (case.key) |key| try press(&choice, &ctx, key);
        for (sequence) |focus_event| {
            ctx.consume_event = false;
            try choice.widget().handleEvent(&ctx, focus_event);
            if (focus_event == .focus_in or focus_event == .focus_out) try std.testing.expect(!ctx.consume_event);
        }
        const frame = try panel.widget().draw(draw_ctx.withConstraints(.{ .width = case.width }, .{ .width = case.width, .height = 6 }));
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .cols = case.width, .rows = 6, .x_pixel = 0, .y_pixel = 0 });
        try frame.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = case.width, .height = 6, .screen = &screen }, panel.widget());
        const cell = screen.readCell(5, 3).?;
        if (case.highlighted) |highlighted| {
            try std.testing.expectEqualStrings("m", cell.char.grapheme);
            try std.testing.expectEqual(highlighted, cell.style.reverse);
        } else try std.testing.expect(!cell.style.reverse);
        try press(&choice, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(case.expected, picked.id.slice());
        try std.testing.expectEqual(case.expected.len == 0, choice.isActive());
    };
}

test "SUI-185 a model choice uses the inputs it was last given, all of them at once" {
    const ids = [_][]const u8{ "gpt-5.1", "gpt-5.2", "gpt-5.3", "gpt-5.4", "gpt-5.5" };
    var entries: [ids.len]picker.Entry = undefined;
    for (ids, &entries) |id, *entry| entry.* = .{ .id = id, .offers = &test_offers };
    const menu: picker.Menu = .{ .entries = &entries };
    var first: Fixture = .{};
    var second: Second = .{};
    var choice: Self = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 3 }, .cell_size = .{} };
    const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
    const selection: vaxis.Style = .{ .bg = .{ .index = 2 } };
    const quiet: vaxis.Style = .{ .bg = .{ .index = 4 } };

    choice.present(.{ .unicode = false, .show_more = true, .userdata = &first, .on_pick = Fixture.pickModel, .ground = ground, .selection = selection, .quiet = quiet });
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.5");
    try press(&choice, &ctx, vaxis.Key.up);
    var drawn = try choice.widget().draw(draw_ctx);
    try std.testing.expectEqual(@as(usize, 1), styledRows(drawn, selection));
    try std.testing.expectEqual(@as(usize, 1), styledRows(drawn, ground));
    try std.testing.expectEqualStrings("v", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqual(quiet, drawn.readCell(3, 2).style);

    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("gpt-5.4", first.picked.?);
    choice.present(.{ .userdata = &second, .on_pick = Second.pickModel });
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.2");
    try press(&choice, &ctx, vaxis.Key.up);
    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("gpt-5.1", second.picked.?);
    try std.testing.expectEqualStrings("gpt-5.4", first.picked.?);

    choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.5");
    try press(&choice, &ctx, vaxis.Key.up);
    drawn = try choice.widget().draw(draw_ctx);
    try std.testing.expectEqualStrings("↓", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqual((Props{}).quiet, drawn.readCell(3, 2).style);
    try std.testing.expectEqual(@as(usize, 1), styledRows(drawn, (Props{}).selection));

    choice.present(.{ .show_more = false, .userdata = &second, .on_pick = Second.pickModel });
    drawn = try choice.widget().draw(draw_ctx);
    try std.testing.expect(!std.mem.eql(u8, "↓", drawn.readCell(3, 2).char.grapheme));
    try std.testing.expectEqual(@as(usize, 2), styledRows(drawn, (Props{}).ground));
}

test "Model choice marks the current value in quiet ink on its row's own background, never the row's tint" {
    const ids = [_][]const u8{ "gpt-5.1", "gpt-5.2", "gpt-5.3" };
    var entries: [ids.len]picker.Entry = undefined;
    for (ids, &entries) |id, *entry| entry.* = .{ .id = id, .offers = &test_offers };
    const menu: picker.Menu = .{ .entries = &entries };
    var fixture: Fixture = .{};
    var choice: Self = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 3 }, .cell_size = .{} };
    const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
    const selection: vaxis.Style = .{ .bg = .{ .index = 2 } };
    const quiet: vaxis.Style = .{ .fg = .{ .index = 5 }, .dim = true };
    choice.present(.{ .unicode = true, .userdata = &fixture, .on_pick = Fixture.pickModel, .ground = ground, .selection = selection, .quiet = quiet });
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.2");
    var drawn = try choice.widget().draw(draw_ctx);
    var on_selection = quiet;
    on_selection.bg = selection.bg;
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 1).char.grapheme);
    try std.testing.expectEqual(on_selection, drawn.readCell(3, 1).style);
    try std.testing.expectEqualStrings("g", drawn.readCell(5, 1).char.grapheme);
    try std.testing.expectEqual(selection, drawn.readCell(5, 1).style);
    try press(&choice, &ctx, vaxis.Key.down);
    drawn = try choice.widget().draw(draw_ctx);
    var on_ground = quiet;
    on_ground.bg = ground.bg;
    try std.testing.expectEqualStrings("✓", drawn.readCell(3, 1).char.grapheme);
    try std.testing.expectEqual(on_ground, drawn.readCell(3, 1).style);
    try std.testing.expectEqual(ground, drawn.readCell(5, 1).style);
    try std.testing.expectEqualStrings(" ", drawn.readCell(3, 2).char.grapheme);
    try std.testing.expectEqual(selection, drawn.readCell(5, 2).style);
    choice.present(.{ .unicode = false, .userdata = &fixture, .on_pick = Fixture.pickModel, .ground = ground, .selection = selection, .quiet = quiet });
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.2");
    drawn = try choice.widget().draw(draw_ctx);
    try std.testing.expectEqualStrings("+", drawn.readCell(3, 1).char.grapheme);
    try std.testing.expectEqualStrings("g", drawn.readCell(5, 1).char.grapheme);
}

test "Model choice bolds the letters of each row's ID that the typed words matched, and nothing else" {
    const ids = [_][]const u8{ "gpt-6.1-terra", "gpt-6.2-sol" };
    var entries: [ids.len]picker.Entry = undefined;
    for (ids, &entries) |id, *entry| entry.* = .{ .id = id, .offers = &test_offers };
    const menu: picker.Menu = .{ .entries = &entries };
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-6.1-terra");
    for ("sol 62") |byte| try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = byte, .text = &.{byte} } });
    for ([_]u16{ 40, 12 }) |width| {
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 3 }, .cell_size = .{} };
        const drawn = try choice.widget().draw(draw_ctx);
        try std.testing.expectEqualStrings("g", drawn.readCell(5, 0).char.grapheme);
        var bold: [16]u8 = undefined;
        var count: usize = 0;
        for (5..width) |x| {
            const cell = drawn.readCell(@intCast(x), 0);
            if (cell.style.bold) {
                bold[count] = cell.char.grapheme[0];
                count += 1;
            }
        }
        try std.testing.expectEqualStrings(if (width == 40) "62sol" else "", bold[0..count]);
    }
}

test "SUI-246 Model choice lights the row Enter picks from the moment it opens, while typing filters, and after moving" {
    const ids = [_][]const u8{ "gpt-5.1", "gpt-5.2", "gpt-5.3" };
    var entries: [ids.len]picker.Entry = undefined;
    for (ids, &entries) |id, *entry| entry.* = .{ .id = id, .offers = &test_offers };
    const menu: picker.Menu = .{ .entries = &entries };
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 6 }, .cell_size = .{} };
    const Step = enum { opened, typed, moved };
    const cases = [_]struct { step: Step, lit: u16, picks: []const u8 }{
        .{ .step = .opened, .lit = 1, .picks = "gpt-5.2" },
        .{ .step = .typed, .lit = 0, .picks = "gpt-5.3" },
        .{ .step = .moved, .lit = 2, .picks = "gpt-5.3" },
    };
    for (cases) |case| {
        choice.open(&menu, provider_route.nameOf(.codex), "gpt-5.2");
        switch (case.step) {
            .opened => {},
            .typed => try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = '3', .text = "3" } }),
            .moved => try press(&choice, &ctx, vaxis.Key.down),
        }
        const drawn = try choice.widget().draw(draw_ctx);
        try std.testing.expectEqual(@as(usize, 1), styledRows(drawn, (Props{}).selection));
        try std.testing.expectEqual((Props{}).selection, drawn.readCell(5, case.lit).style);
        try press(&choice, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(case.picks, fixture.picked.?);
    }
}

test "Model choice orders and draws shared IDs using the active connection's facts" {
    var menu = try picker.read(std.testing.allocator, .idle,
        \\[{"connection":"codex","source":"live","catalog_provider":"one","models":[
        \\{"id":"alpha","known":true,"refused":[],"context_window":32000,"efforts":["low"]},
        \\{"id":"beta","known":false,"refused":[],"context_window":null,"efforts":[]}]},
        \\{"connection":"work","source":"catalog_fallback","catalog_provider":"two","models":[
        \\{"id":"alpha","known":false,"refused":[],"context_window":null,"efforts":[]},
        \\{"id":"beta","known":true,"refused":[],"context_window":64000,"efforts":["high"]}]}]
    );
    defer menu.deinit(std.testing.allocator);
    const device = provider_route.nameOf(.codex);
    const work = connection.Name.parse("work").?;
    const snapshot: Snapshot = .{ .menu = &menu };
    try std.testing.expect(snapshot.offer(work, "beta").?.efforts.contains(.high));
    try std.testing.expect(!snapshot.efforts(device, "beta").contains(.high));
    try std.testing.expect(snapshot.efforts(work, "beta").contains(.high));
    try std.testing.expect(!snapshot.efforts(work, "gpt-6.3-astra").contains(.persistent));
    try std.testing.expect(snapshot.offer(device, "gpt-6.1-sol") == null);
    const offline: Snapshot = .{};
    try std.testing.expect(offline.offer(device, "gpt-6.1-sol").?.efforts.contains(.high));
    try std.testing.expect(offline.offer(work, "gpt-6.1-sol") == null);
    for ([_]struct { provider: connection.Name, first: []const u8, shown: []const u8, absent: []const u8, filter: []const u8 }{
        .{ .provider = device, .first = "alpha", .shown = "32K", .absent = "64K", .filter = "low" },
        .{ .provider = work, .first = "beta", .shown = "64K", .absent = "32K", .filter = "high" },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var choice: Self = .{};
        choice.open(&menu, case.provider, "");
        const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(usize, 2), choice.hits.len);
        try std.testing.expectEqualStrings(case.first, menu.entries[choice.hits[0]].id);
        try std.testing.expectEqual(choice.hits[0], choice.state.focus.selected().?);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (drawn.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), case.shown) != null);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), case.absent) == null);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = case.filter[0], .text = case.filter } });
        try std.testing.expect(!choice.state.no_match);
        try std.testing.expectEqualStrings(case.first, menu.entries[choice.state.focus.selected().?].id);
    }
}

test "Model choice shares picker rows filters never empty and picks only its provider" {
    const entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .context_window = 1_050_000 }} },
        .{ .id = "gpt-5.5", .offers = &test_offers },
        .{ .id = "api-only", .offers = &.{.{ .provider = provider_route.nameOf(.openai) }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-6.1-sol");
    try std.testing.expect(choice.state.active);
    try std.testing.expectEqual(@as(?usize, 0), choice.state.focus.selected());
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]u16{ 99, 46 }) |width| {
        const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 8 }, .cell_size = .{} });
        try std.testing.expectEqual(@as(usize, 2), choice.hits.len);
        try std.testing.expectEqualStrings("g", drawn.readCell(5, 0).char.grapheme);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (drawn.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "1M") != null);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "API key") == null);
    }
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = '5', .text = "5.5" } });
    try std.testing.expectEqual(@as(?usize, 1), choice.state.focus.selected());
    try std.testing.expectEqualStrings("5.5", choice.editor.text());
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'z', .text = "zzz" } });
    try std.testing.expect(choice.state.no_match);
    try std.testing.expectEqualStrings("5.5", choice.editor.text());
    try std.testing.expectEqual(@as(?usize, 1), choice.state.focus.selected());
    try press(&choice, &ctx, vaxis.Key.down);
    try std.testing.expectEqual(@as(?usize, 1), choice.state.focus.selected());
    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("gpt-5.5", fixture.picked.?);
    try std.testing.expect(!choice.state.active);
    choice.open(&menu, provider_route.nameOf(.openai), "api-only");
    try std.testing.expectEqual(@as(?usize, 2), choice.state.focus.selected());
    choice.cancel();
    try std.testing.expect(!choice.state.active);
    try std.testing.expectEqualStrings("gpt-5.5", fixture.picked.?);
    const empty: picker.Menu = .{};
    choice.open(&empty, provider_route.nameOf(.codex), "");
    try std.testing.expect(!choice.state.active);
}

test "Model choice keeps a chat on its own way into ChatGPT, and either ChatGPT word finds it" {
    const entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &test_offers },
        .{ .id = "browser-only", .offers = &.{.{ .provider = provider_route.nameOf(.chatgpt) }} },
        .{ .id = "device-only", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
        .{ .id = "key-only", .offers = &.{.{ .provider = provider_route.nameOf(.openai) }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    const Case = struct { provider: connection.Name, own: []const u8, found: [3]bool };
    const words = [3][]const u8{ "chatgpt", "codex", "api" };
    for ([_]Case{
        .{ .provider = provider_route.nameOf(.codex), .own = "device-only", .found = .{ true, true, false } },
        .{ .provider = provider_route.nameOf(.chatgpt), .own = "browser-only", .found = .{ true, true, false } },
        .{ .provider = provider_route.nameOf(.openai), .own = "key-only", .found = .{ false, false, true } },
    }) |case| {
        var fixture: Fixture = .{};
        var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
        choice.open(&menu, case.provider, case.own);
        try std.testing.expect(choice.state.active);
        try std.testing.expectEqualStrings(case.own, entries[choice.state.focus.selected().?].id);
        for (entries) |entry| {
            const offered = std.mem.eql(u8, entry.id, "gpt-6.1-sol") or std.mem.eql(u8, entry.id, case.own);
            try std.testing.expectEqual(offered, choice.row(entry) != null);
        }
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        for (words, case.found) |word, found| {
            choice.open(&menu, case.provider, case.own);
            try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = word[0], .text = word } });
            try std.testing.expectEqual(!found, choice.state.no_match);
            try std.testing.expectEqualStrings(case.own, entries[choice.state.focus.selected().?].id);
        }
    }
}

test "Model choice bounds scrolling and mouse picking use the visible list" {
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    choice.open(null, provider_route.nameOf(.codex), "");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for (0..8) |_| try press(&choice, &ctx, vaxis.Key.down);
    const wanted = choice.menu.entries[choice.state.focus.selected().?].id;
    const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 99, .height = 3 }, .cell_size = .{} });
    try std.testing.expectEqual(@as(u16, 99), drawn.size.width);
    try std.testing.expect(choice.scroll > 0);
    try choice.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 2, .col = 20 } });
    try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
    try choice.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(choice.hits.len - 1), .col = 20 } });
    try std.testing.expectEqualStrings(wanted, fixture.picked.?);
    for (0..9) |width| for (0..5) |height| {
        _ = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
    };
}

test "Model choice opened over a held menu while its list reads stays open on that menu, then rebinds when the read lands" {
    const entry = struct {
        fn of(id: []const u8) picker.Entry {
            return .{ .id = id, .offers = &test_offers };
        }
    };
    const held_entries = [_]picker.Entry{ entry.of("held-a"), entry.of("held-b") };
    const fresh = [_]picker.Entry{ entry.of("fresh-b"), entry.of("held-b") };
    const cached: picker.Menu = .{ .entries = &held_entries };
    const replaced: picker.Menu = .{ .entries = &fresh };
    const Reading = struct {
        menu: *const picker.Menu,
        revision: u64 = 1,
        fn read(raw: *anyopaque) Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .menu = self.menu, .revision = self.revision };
        }
    };
    var reading: Reading = .{ .menu = &cached };
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    choice.openSource(.{ .context = &reading, .read = Reading.read }, provider_route.nameOf(.codex), "held-b");
    try std.testing.expect(choice.state.active);
    reading.menu = &replaced;
    reading.revision = 2;
    try std.testing.expect(choice.validate());
    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("held-b", fixture.picked.?);
}

const swap_old = [_]picker.Entry{
    .{ .id = "old-a", .offers = &test_offers },
    .{ .id = "old-b", .offers = &test_offers },
};
const swap_new_a: picker.Entry = .{ .id = "new-a", .offers = &test_offers };
const swap_retained = [_][]const picker.Entry{
    &.{ swap_new_a, swap_old[1] },
    &.{ swap_old[1], swap_old[0] },
};
const swap_removed = [_][]const picker.Entry{
    &.{swap_old[0]},
    &.{},
    &.{ swap_new_a, swap_old[0] },
};
const Swap = struct {
    menu: ?picker.Menu = .{ .entries = &swap_old },
    revision: u64 = 0,
    fn read(raw: *anyopaque) Snapshot {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return .{ .menu = if (self.menu) |*menu| menu else null, .revision = self.revision };
    }
    fn replace(self: *@This(), entries: ?[]const picker.Entry) void {
        self.menu = if (entries) |list| .{ .entries = list } else null;
        self.revision += 1;
    }
};

const Picked = struct {
    id: @import("protocol.zig").Bounded(catalog.max_model_bytes) = .{},
    fn save(raw: *anyopaque, _: *vxfw.EventContext, id: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.id.set(id);
    }
};

fn expectRefreshedModel(ids: []const []const u8, action: ?vxfw.Event, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const entries = try arena.allocator().alloc(picker.Entry, ids.len);
    for (ids, entries) |id, *entry| entry.* = .{ .id = id, .offers = &test_offers };
    var live: Swap = .{};
    live.replace(entries[0..1]);
    var picked: Picked = .{};
    var choice: Self = .{ .props = .{ .userdata = &picked, .on_pick = Picked.save } };
    choice.openStartup(.{ .context = &live, .read = Swap.read }, provider_route.nameOf(.codex));
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
    _ = try drawField(&choice, draw_ctx, 46);
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'm', .text = "model" } });
    _ = try drawField(&choice, draw_ctx, 46);
    live.replace(entries);
    var rows = (try drawField(&choice, draw_ctx, 46)).rows;
    if (action) |input| {
        try choice.widget().handleEvent(&ctx, input);
        rows = (try drawField(&choice, draw_ctx, 46)).rows;
    }
    var highlighted: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..rows.size.height) |y| {
        if (!rows.readCell(5, @intCast(y)).style.reverse) continue;
        for (5..rows.size.width) |x| try highlighted.writer.writeAll(rows.readCell(@intCast(x), @intCast(y)).char.grapheme);
    }
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, highlighted.written(), " "));
    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings(expected, picked.id.slice());
}

test "startup model choice scrolls to the exact ID among refreshed ties" {
    const ids = [_][]const u8{ "a-model", "b-model", "c-model", "d-model", "e-model", "f-model", "g-model", "h-model", "model" };
    try expectRefreshedModel(&ids, null, "model");
    try expectRefreshedModel(&ids, .{ .key_press = .{ .codepoint = vaxis.Key.down } }, "model");
}

test "startup model choice navigates from the exact ID in the refreshed order" {
    const ids = [_][]const u8{ "a-model", "b-model", "model", "z-model" };
    try expectRefreshedModel(&ids, null, "model");
    try expectRefreshedModel(&ids, .{ .key_press = .{ .codepoint = vaxis.Key.down } }, "z-model");
    try expectRefreshedModel(&ids, .{ .key_press = .{ .codepoint = vaxis.Key.up } }, "b-model");
    try expectRefreshedModel(&ids, .{ .mouse = .{ .button = .wheel_down, .type = .press, .mods = .{}, .row = 0, .col = 5 } }, "z-model");
}

test "startup model choice shows exact IDs through the model length limit only on eligible connections" {
    const provider = provider_route.nameOf(.codex);
    const cases = [_]struct { offer: picker.Offer, visible: bool }{
        .{ .offer = .{ .provider = provider }, .visible = true },
        .{ .offer = .{ .provider = provider_route.nameOf(.openai) }, .visible = false },
        .{ .offer = .{ .provider = provider, .chat = false }, .visible = false },
    };
    const id: [catalog.max_model_bytes]u8 = @splat('m');
    for ([_]usize{ 64, 65, id.len }) |length| for (cases) |case| {
        var live: Swap = .{};
        live.replace(&.{.{ .id = id[0..length], .offers = &.{case.offer} }});
        var picked: Picked = .{};
        var choice: Self = .{ .props = .{ .userdata = &picked, .on_pick = Picked.save } };
        choice.openStartup(.{ .context = &live, .read = Swap.read }, provider);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 8 }, .cell_size = .{} };
        try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'm', .text = id[0..length] } });
        const rows = (try drawField(&choice, draw_ctx, 46)).rows;
        try std.testing.expectEqual(@as(u16, @intFromBool(case.visible)), rows.size.height);
        if (case.visible) try std.testing.expect(rows.readCell(5, 0).style.reverse);
        try press(&choice, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(id[0..length], picked.id.slice());
    };
}

test "startup Model choice submits only the offered ID it held or the exact typed ID across a source change" {
    const changes = [_]struct { entries: ?[]const picker.Entry, first: []const u8 = "", second: []const u8 = "" }{
        .{ .entries = &.{ swap_new_a, swap_old[0] }, .first = "old-a" },
        .{ .entries = &.{ swap_new_a, swap_old[1] }, .second = "old-b" },
        .{ .entries = &.{ swap_old[1], swap_old[0] }, .first = "old-a", .second = "old-b" },
        .{ .entries = &.{} },
        .{ .entries = null },
    };
    const Focus = enum { row, empty_filter, typed_filter, exact_filter, tab, down };
    for (changes) |change| for (std.enums.values(Focus)) |focus| for ([_]bool{ false, true }) |validate_first| {
        var live: Swap = .{};
        var picked: Picked = .{};
        var choice: Self = .{ .props = .{ .userdata = &picked, .on_pick = Picked.save } };
        choice.openStartup(.{ .context = &live, .read = Swap.read }, provider_route.nameOf(.codex));
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
        _ = try drawField(&choice, draw_ctx, 46);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        const text: []const u8 = switch (focus) {
            .row, .empty_filter => "",
            .typed_filter, .tab, .down => "old",
            .exact_filter => "old-a",
        };
        for (text) |char| try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = char, .text = &.{char} } });
        const expected: []const u8 = switch (focus) {
            .row, .tab => blk: {
                try press(&choice, &ctx, vaxis.Key.tab);
                break :blk change.first;
            },
            .down => blk: {
                try press(&choice, &ctx, vaxis.Key.down);
                break :blk change.second;
            },
            .empty_filter => change.first,
            .typed_filter, .exact_filter => text,
        };
        live.replace(change.entries);
        if (validate_first) try std.testing.expect(choice.validate());
        try press(&choice, &ctx, vaxis.Key.enter);
        try std.testing.expectEqualStrings(expected, picked.id.slice());
        if (expected.len == 0) {
            try std.testing.expect(choice.isActive());
            const drawn = (try drawField(&choice, draw_ctx, 46)).rows;
            try std.testing.expectEqual(@as(usize, 0), styledRows(drawn, choice.props.selection));
            try press(&choice, &ctx, vaxis.Key.enter);
            try std.testing.expectEqualStrings("", picked.id.slice());
            try std.testing.expect(choice.isActive());
            if (drawn.size.height != 0) {
                var first_row: std.Io.Writer.Allocating = .init(arena.allocator());
                for (0..drawn.size.width) |column| try first_row.writer.writeAll(drawn.readCell(@intCast(column), 0).char.grapheme);
                try press(&choice, &ctx, vaxis.Key.down);
                try press(&choice, &ctx, vaxis.Key.enter);
                try std.testing.expect(picked.id.slice().len != 0);
                try std.testing.expect(std.mem.indexOf(u8, first_row.written(), picked.id.slice()) != null);
            } else {
                for ("exact-id") |char| try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = char, .text = &.{char} } });
                try press(&choice, &ctx, vaxis.Key.enter);
                try std.testing.expectEqualStrings(if (text.len == 0) "exact-id" else "oldexact-id", picked.id.slice());
            }
        }
    };
}

test "Model choice keeps a focused entry the replacement still lists, by keyboard and by mouse" {
    for (swap_retained) |entries| {
        for (0..2) |operation| {
            var live: Swap = .{};
            var fixture: Fixture = .{};
            var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
            choice.openSource(.{ .context = &live, .read = Swap.read }, provider_route.nameOf(.codex), "old-b");
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
            _ = try choice.widget().draw(draw_ctx);
            live.replace(entries);
            try std.testing.expect(choice.validate());
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            if (operation == 0) {
                try press(&choice, &ctx, vaxis.Key.enter);
            } else {
                _ = try choice.widget().draw(draw_ctx);
                const y = for (entries, 0..) |entry, index| {
                    if (std.mem.eql(u8, entry.id, "old-b")) break index;
                } else unreachable;
                try choice.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(y), .col = 4 } });
            }
            try std.testing.expectEqualStrings("old-b", fixture.picked.?);
            try std.testing.expect(!choice.state.active);
        }
    }
}

test "Model choice cancels when a replacement drops its focused entry, by keyboard and by mouse" {
    for (swap_removed) |entries| {
        for (0..2) |operation| {
            var live: Swap = .{};
            var fixture: Fixture = .{};
            var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
            choice.openSource(.{ .context = &live, .read = Swap.read }, provider_route.nameOf(.codex), "old-b");
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
            _ = try choice.widget().draw(draw_ctx);
            live.replace(entries);
            var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
            if (operation == 0) {
                try press(&choice, &ctx, vaxis.Key.enter);
            } else {
                try choice.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 1, .col = 4 } });
            }
            try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
            try std.testing.expect(!choice.state.active);
            try std.testing.expect(!choice.validate());
        }
    }
}

test "Model choice cancels a released source before keys mouse or drawing" {
    const Live = struct {
        const old = [_]picker.Entry{
            .{ .id = "old-a", .offers = &test_offers },
            .{ .id = "old-b", .offers = &test_offers },
        };
        menu: picker.Menu = .{ .entries = &old },
        revision: u64 = 0,
        released: bool = false,
        fn read(raw: *anyopaque) Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .menu = if (self.released) null else &self.menu, .revision = self.revision };
        }
    };
    for (0..3) |operation| {
        var live: Live = .{};
        var fixture: Fixture = .{};
        var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
        choice.openSource(.{ .context = &live, .read = Live.read }, provider_route.nameOf(.codex), "old-b");
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} };
        _ = try choice.widget().draw(draw_ctx);
        live.released = true;
        live.revision += 1;
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        switch (operation) {
            0 => _ = try choice.widget().draw(draw_ctx),
            1 => try choice.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 2, .col = 4 } }),
            2 => try press(&choice, &ctx, vaxis.Key.enter),
            else => unreachable,
        }
        try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
        try std.testing.expect(!choice.state.active);
    }
}

const RejectedInput = enum { typed_overflow, invalid_utf8, invalid_scalar, paste_overflow };

fn expectFilterRecovery(failure: RejectedInput) !void {
    const entries = [_]picker.Entry{
        .{ .id = "alpha-one", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
        .{ .id = "alpha-two", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var fixture: Fixture = .{};
    var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
    choice.open(&menu, provider_route.nameOf(.codex), "alpha-one");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'a', .text = "alpha " } });
    try press(&choice, &ctx, vaxis.Key.left);
    const spaces = @as([catalog.max_model_bytes + 1]u8, @splat(' '));
    switch (failure) {
        .typed_overflow => try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = ' ', .text = &spaces } }),
        .invalid_utf8 => try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 0xfffd, .text = "\xff" } }),
        .invalid_scalar => try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 'z', .text = "zz\x01" } }),
        .paste_overflow => {
            try choice.widget().handleEvent(&ctx, .paste_start);
            try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = ' ', .text = &spaces } });
            try choice.widget().handleEvent(&ctx, .paste_end);
            try std.testing.expectEqualStrings("alpha ", choice.editor.text());
        },
    }
    const retained = try arena.allocator().dupe(u8, choice.editor.text());
    const cursor = choice.editor.cursor();
    if (failure != .paste_overflow) {
        try std.testing.expectEqual(@as(?keymap.Refusal, if (failure == .typed_overflow) .overflow else .invalid), choice.editor.rejected);
        try press(&choice, &ctx, vaxis.Key.enter);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
    try std.testing.expect(choice.state.active);
    try std.testing.expectEqualStrings(retained, choice.editor.text());
    try std.testing.expectEqual(cursor, choice.editor.cursor());
    try std.testing.expectEqual(@as(?keymap.Refusal, null), choice.editor.rejected);
    for ([_]u16{ 99, 46 }) |width| {
        const shown = (try choice.drawInput(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 1 }, .cell_size = .{} })).surface;
        var line: std.Io.Writer.Allocating = .init(arena.allocator());
        for (shown.buffer[0..width]) |cell| try line.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, line.written(), "text couldn't be entered") != null);
    }
    try press(&choice, &ctx, vaxis.Key.backspace);
    try std.testing.expectEqual(retained.len - 1, choice.editor.text().len);
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = ' ', .text = " " } });
    try std.testing.expectEqual(retained.len, choice.editor.text().len);
    try std.testing.expectEqual(@as(?[]const u8, null), choice.state.failure);
    _ = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 8 }, .cell_size = .{} });
    try press(&choice, &ctx, vaxis.Key.down);
    try press(&choice, &ctx, vaxis.Key.enter);
    try std.testing.expectEqualStrings("alpha-two", fixture.picked.?);
    try std.testing.expect(!choice.state.active);
}

test "Model choice recovers from typed overflow with its usable filter and caret" {
    try expectFilterRecovery(.typed_overflow);
}

test "Model choice recovers from malformed input before editing and picking" {
    for ([_]RejectedInput{ .invalid_utf8, .invalid_scalar }) |failure| {
        errdefer std.debug.print("model filter rejection={s}\n", .{@tagName(failure)});
        try expectFilterRecovery(failure);
    }
}

test "Model choice preserves paste overflow rollback before editing and picking" {
    try expectFilterRecovery(.paste_overflow);
}

test "Model choice Panel field keeps its input visible and compacts indented matches with quiet overflow" {
    const entries = blk: {
        var all: [10]picker.Entry = undefined;
        inline for (0..10) |i| all[i] = .{ .id = std.fmt.comptimePrint("model-{d}", .{i}), .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} };
        break :blk all;
    };
    const widths = [_]u16{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 46, 99 };
    for (widths) |width| for ([_]u16{ 0, 1, 2, 3, 4, 5, 6, 20 }) |height| for ([_]usize{ 0, 1, 8, 10 }) |count| for ([_]bool{ false, true }) |last| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const menu: picker.Menu = .{ .entries = entries[0..count] };
        var fixture: Fixture = .{};
        var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel } };
        choice.open(&menu, provider_route.nameOf(.codex), if (count == 0) "" else entries[if (last) count - 1 else 0].id);
        const fields = [_]Panel.Field{ .{ .label = "One", .value = "1" }, .{ .label = "Two", .value = "2" }, .{ .label = "Three", .value = "3" }, .{ .label = "Four", .value = "4" }, .{ .label = "Model", .value = "saved model" }, .{ .label = "After", .value = "next" } };
        var panel: Panel = .{ .props = .{ .title = "Title", .fields = &fields, .custom_choice = if (choice.state.active) choice.field(4) else null }, .cursor = .{ .selected = 4 } };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{} };
        const drawn = try panel.widget().draw(draw_ctx);
        for (drawn.children) |child| {
            try std.testing.expect(child.origin.row >= 0 and child.origin.col >= 0);
            try std.testing.expect(child.origin.row + child.surface.size.height <= height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= width);
        }
        if (count > 0 and width > 21 and height >= 3) try std.testing.expect(drawn.cursor != null);
        if (count > 0 and width > 0 and height >= 4) try std.testing.expect(std.mem.indexOfScalar(usize, choice.hits, choice.state.focus.selected().?) != null);
        if (drawn.cursor) |cursor| {
            try std.testing.expect(cursor.row < height and cursor.col < width);
            try std.testing.expectEqual(@as(u16, 19), cursor.col);
        }
        if (count == 0 or width <= 21 or height != 20) continue;
        var screen = try vaxis.Screen.init(arena.allocator(), .{ .cols = width, .rows = height, .x_pixel = 0, .y_pixel = 0 });
        try drawn.render(.{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &screen }, panel.widget());
        try std.testing.expect(screen.cursor_vis);
        try std.testing.expectEqual(@as(u16, 6), screen.cursor.row);
        try std.testing.expectEqual(@as(u16, 19), screen.cursor.col);
        try std.testing.expectEqualStrings(" ", screen.readCell(19, 6).?.char.grapheme);
        try std.testing.expectEqualStrings("M", screen.readCell(3, 6).?.char.grapheme);
        try std.testing.expectEqual(@as(u16, @intCast(@min(count, 8))), panel.custom_height);
        try std.testing.expectEqualStrings("A", screen.readCell(3, 7 + panel.custom_height).?.char.grapheme);
        for (choice.hits, 0..) |index, y| {
            try std.testing.expectEqualStrings(" ", screen.readCell(0, @intCast(7 + y)).?.char.grapheme);
            try std.testing.expectEqualStrings(if (std.mem.eql(u8, entries[index].id, choice.state.current)) "✓" else " ", screen.readCell(3, @intCast(7 + y)).?.char.grapheme);
            try std.testing.expectEqualStrings("m", screen.readCell(5, @intCast(7 + y)).?.char.grapheme);
            const mark_style = screen.readCell(3, @intCast(7 + y)).?.style;
            try std.testing.expectEqual(choice.props.quiet.dim, mark_style.dim);
            try std.testing.expectEqual(choice.props.quiet.fg, mark_style.fg);
            try std.testing.expectEqual(screen.readCell(5, @intCast(7 + y)).?.style.bg, mark_style.bg);
        }
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        if (count > 8) {
            try std.testing.expectEqual(@as(usize, if (last) 8 else 7), choice.hits.len);
            if (!last) {
                try std.testing.expectEqualStrings("↓", screen.readCell(3, 7 + panel.custom_height - 1).?.char.grapheme);
                try std.testing.expectEqualStrings("3", screen.readCell(5, 7 + panel.custom_height - 1).?.char.grapheme);
                try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = @intCast(7 + panel.custom_height - 1), .col = 10 } });
                try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
            }
            try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = '9', .text = "9" } });
            _ = try panel.widget().draw(draw_ctx);
            try std.testing.expectEqual(@as(u16, 1), panel.custom_height);
            try std.testing.expectEqual(@as(usize, 1), choice.hits.len);
            try std.testing.expectEqual(@as(u16, 20), (try panel.widget().draw(draw_ctx)).cursor.?.col);
            try press(&choice, &ctx, vaxis.Key.backspace);
            _ = try panel.widget().draw(draw_ctx);
            try std.testing.expectEqual(@as(u16, 8), panel.custom_height);
            try std.testing.expectEqual(@as(usize, 8), choice.hits.len);
        }
        _ = try panel.widget().draw(draw_ctx.withConstraints(.{}, .{ .width = width, .height = 0 }));
        try panel.widget().handleEvent(&ctx, .{ .mouse = .{ .button = .left, .type = .press, .mods = .{}, .row = 0, .col = 10 } });
        try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
        choice.cancel();
        var closed_props = panel.props;
        closed_props.custom_choice = null;
        panel.present(closed_props);
        try std.testing.expect((try panel.widget().draw(draw_ctx)).cursor == null);
    };
}

test "Model choice input scrolls by grapheme and reserves refusal without a label" {
    var choice: Self = .{};
    choice.open(null, provider_route.nameOf(.codex), "");
    const query = "sol e\u{301} 🧑‍🌾";
    _ = choice.editor.append(query);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?[]const u8{ null, " · text couldn't be entered" }) |failure| for ([_]usize{ 0, 4, 7, 8, query.len }) |caret| for (0..51) |width| {
        choice.state.failure = failure;
        choice.editor.setCursor(caret);
        const drawn = (try choice.drawInput(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = 1 }, .cell_size = .{} })).surface;
        errdefer std.debug.print("input width={d} caret={d} failure={any} cursor={any}\n", .{ width, caret, failure != null, drawn.cursor });
        const tail_width = @min(width, if (failure != null) 27 else @as(usize, 0));
        if (width > tail_width) {
            try std.testing.expect(drawn.cursor != null);
            try std.testing.expect(drawn.cursor.?.col < width - tail_width);
        } else try std.testing.expect(drawn.cursor == null);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (drawn.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text.written()));
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "Filter:") == null);
        if (width >= 27 and failure != null) try std.testing.expect(std.mem.indexOf(u8, text.written(), "text couldn't be entered") != null);
    };
}

test "Model choice size column follows only the longest shown name across widths and filters" {
    const entries = [_]picker.Entry{
        .{ .id = "a-very-long-hidden-chat-model-before", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
        .{ .id = "gpt-6.1-sol", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .context_window = 1_050_000 }} },
        .{ .id = "gpt-6.1-terra", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .context_window = 1_050_000 }} },
        .{ .id = "gpt-6-sol", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .context_window = 1_050_000 }} },
        .{ .id = "another-even-longer-hidden-chat-model-after", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    for (30..141) |width| for ([_]u16{ 1, 2, 3 }) |height| for ([_]bool{ false, true }) |filtered| {
        errdefer std.debug.print("size column width={d} height={d} filtered={any}\n", .{ width, height, filtered });
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var choice: Self = .{};
        choice.open(&menu, provider_route.nameOf(.codex), "gpt-6.1-terra");
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        if (filtered) try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = 's', .text = "sol" } });
        const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = height }, .cell_size = .{} });
        const column: u16 = if (filtered) 18 else 20;
        try std.testing.expectEqual(@as(usize, if (height == 1 or (!filtered and height == 2)) 1 else 2), choice.hits.len);
        for (choice.hits, 0..) |index, y| {
            try std.testing.expect(entries[index].offers[0].known);
            for (5 + entries[index].id.len..column) |x| try std.testing.expectEqualStrings(" ", drawn.readCell(@intCast(x), @intCast(y)).char.grapheme);
            try std.testing.expectEqualStrings("1", drawn.readCell(column, @intCast(y)).char.grapheme);
            try std.testing.expectEqualStrings("M", drawn.readCell(column + 1, @intCast(y)).char.grapheme);
        }
    };
}

test "Model choice shared ASCII inline input and compact matches preserve PR4 geometry" {
    const entries = [_]picker.Entry{.{ .id = "gpt-6.1-sol", .offers = &.{.{ .provider = provider_route.nameOf(.codex), .known = true, .context_window = 1_050_000 }} }};
    const menu: picker.Menu = .{ .entries = &entries };
    var choice: Self = .{ .props = .{ .unicode = false } };
    choice.open(&menu, provider_route.nameOf(.codex), entries[0].id);
    choice.state.no_match = true;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 46, 99 }) |width| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 8 }, .cell_size = .{} };
        const drawn = try choice.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 1), drawn.size.height);
        for (drawn.buffer) |cell| for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expectEqualStrings("+", drawn.readCell(3, 0).char.grapheme);
        try std.testing.expectEqualStrings("g", drawn.readCell(5, 0).char.grapheme);
        const input_surface = (try choice.drawInput(ctx.withConstraints(.{}, .{ .width = width, .height = 1 }))).surface;
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        for (input_surface.buffer) |cell| try out.writer.writeAll(cell.char.grapheme);
        for (out.written()) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "- no matches") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Filter:") == null);
        try std.testing.expect(input_surface.cursor != null);
    }
    choice.open(null, provider_route.nameOf(.codex), "");
    const overflow = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 3 }, .cell_size = .{} });
    try std.testing.expectEqualStrings("v", overflow.readCell(3, 2).char.grapheme);
    for (overflow.buffer) |cell| for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
}

test "Model choice ASCII cursor projection stays bounded across Unicode prefixes and reserved tails" {
    const cases = [_]struct { query: []const u8, caret: usize, projected: usize }{
        .{ .query = "界after", .caret = 0, .projected = 0 },
        .{ .query = "界after", .caret = "界".len, .projected = 1 },
        .{ .query = "界after", .caret = "界a".len, .projected = 2 },
        .{ .query = "界after", .caret = "界after".len, .projected = 6 },
        .{ .query = "é beforeASCII", .caret = "é be".len, .projected = 4 },
        .{ .query = "e\u{301} more", .caret = "e\u{301} ".len, .projected = 3 },
        .{ .query = "🧑‍🌾 after", .caret = "🧑‍🌾 ".len, .projected = 4 },
    };
    const State = enum { plain, no_match, refusal, both };
    for (cases) |case| for (std.enums.values(State)) |state| {
        var choice: Self = .{ .props = .{ .unicode = false } };
        choice.open(null, provider_route.nameOf(.codex), "");
        _ = choice.editor.append(case.query);
        choice.editor.setCursor(case.caret);
        choice.state.no_match = state == .no_match or state == .both;
        choice.state.failure = if (state == .refusal or state == .both) " · text couldn't be entered" else null;
        const expected_tail = switch (state) {
            .plain => "",
            .no_match => " - no matches",
            .refusal, .both => " - text couldn't be entered",
        };
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for (0..40) |width| {
            errdefer std.debug.print("ASCII cursor query={s} caret={d} projected={d} state={s} width={d}\n", .{ case.query, case.caret, case.projected, @tagName(state), width });
            const drawn = (try choice.drawInput(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = 1 }, .cell_size = .{} })).surface;
            const edit_width = width -| expected_tail.len;
            if (edit_width == 0) {
                try std.testing.expect(drawn.cursor == null);
            } else {
                try std.testing.expect(drawn.cursor != null);
                try std.testing.expectEqual(@as(u16, @intCast(@min(case.projected, edit_width - 1))), drawn.cursor.?.col);
            }
            var out: std.Io.Writer.Allocating = .init(arena.allocator());
            for (drawn.buffer) |cell| {
                for (cell.char.grapheme) |byte| try std.testing.expect(byte < 0x80);
                try out.writer.writeAll(cell.char.grapheme);
            }
            if (width >= expected_tail.len) try std.testing.expect(std.mem.endsWith(u8, out.written(), expected_tail));
            try std.testing.expectEqualStrings(case.query, choice.editor.text());
            try std.testing.expectEqual(case.caret, choice.editor.cursor());
        }
    };
}

test "Model choice hover and click follow full-width Panel matches without selecting overflow" {
    const entries = blk: {
        var all: [10]picker.Entry = undefined;
        inline for (0..10) |i| all[i] = .{ .id = std.fmt.comptimePrint("model-{d}", .{i}), .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} };
        break :blk all;
    };
    const menu: picker.Menu = .{ .entries = &entries };
    for ([_]u16{ 46, 140 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var fixture: Fixture = .{};
        var choice: Self = .{ .props = .{ .userdata = &fixture, .on_pick = Fixture.pickModel, .ground = .{ .bg = .{ .index = 1 } }, .selection = .{ .bg = .{ .index = 2 } }, .hover_style = .{ .bg = .{ .index = 3 } } } };
        choice.open(&menu, provider_route.nameOf(.codex), "model-0");
        var panel: Panel = .{ .props = .{ .title = "Title", .fields = &.{.{ .label = "Model", .value = "model-0" }} } };
        const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 8 }, .cell_size = .{} };
        _ = try panel.widget().draw(draw_ctx);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
        try panel.widget().handleEvent(&events, .mouse_enter);
        try panel.widget().handleEvent(&events, .{ .mouse = .{ .col = 1, .row = 2, .button = .none, .type = .motion, .mods = .{} } });
        try std.testing.expect(panel.hover.pointing);
        var custom_props = panel.props;
        custom_props.custom_choice = choice.field(0);
        panel.present(custom_props);
        _ = try panel.widget().draw(draw_ctx);
        var mouse: vaxis.Mouse = .{ .col = @intCast(width - 1), .row = @intCast(panel.custom_origin + 1), .button = .none, .type = .motion, .mods = .{} };
        for (0..2) |_| {
            try panel.widget().handleEvent(&events, .{ .mouse = mouse });
            const surface = try panel.widget().draw(draw_ctx);
            const child = surface.children[surface.children.len - 1].surface;
            try std.testing.expectEqual(choice.props.hover_style, child.readCell(width - 1, 1).style);
            try std.testing.expectEqual(@as(?usize, 0), choice.state.focus.selected());
            try std.testing.expectEqual(@as(usize, 0), panel.cursor.selected);
            try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
            try std.testing.expect(choice.hover.pointing);
            try std.testing.expect(!panel.hover.pointing);
        }
        try panel.widget().handleEvent(&events, .mouse_leave);
        const left = try panel.widget().draw(draw_ctx);
        try std.testing.expectEqual(choice.props.ground, left.children[left.children.len - 1].surface.readCell(width - 1, 1).style);
        try std.testing.expect(!choice.hover.pointing);
        mouse.row = @intCast(panel.custom_origin + panel.custom_height - 1);
        try panel.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expect(!choice.hover.pointing);
        mouse.button = .left;
        mouse.type = .press;
        try panel.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
        mouse.row = @intCast(panel.custom_origin + 1);
        mouse.col = @intCast(width);
        try panel.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expectEqual(@as(?[]const u8, null), fixture.picked);
        mouse.col -= 1;
        try panel.widget().handleEvent(&events, .{ .mouse = mouse });
        try std.testing.expectEqualStrings("model-1", fixture.picked.?);
        for (events.cmds.items) |cmd| try std.testing.expect(cmd != .request_focus);
    }
}

test "Model choice standalone rows use all bounded space without viewport hints" {
    const entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &test_offers },
        .{ .id = "gpt-5.5", .offers = &test_offers },
        .{ .id = "gpt-5.4", .offers = &test_offers },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var choice: Self = .{};
    choice.open(&menu, provider_route.nameOf(.codex), "gpt-6.1-sol");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 46, .height = 2 }, .cell_size = .{} };
    _ = try choice.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 1), choice.hits.len);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    try press(&choice, &events, vaxis.Key.down);
    const middle = try choice.widget().draw(ctx);
    try std.testing.expectEqual(@as(usize, 1), choice.hits.len);
    try std.testing.expectEqualStrings("1", middle.readCell(5, 1).char.grapheme);
    const previous = choice.hits[0];
    try press(&choice, &events, vaxis.Key.down);
    _ = try choice.widget().draw(ctx);
    try std.testing.expectEqualSlices(usize, &.{ previous, choice.state.focus.selected().? }, choice.hits);
    choice.props.show_more = false;
    for ([_]u16{ 0, 1, 2, 46, 140 }) |width| for (0..5) |height| {
        const drawn = try choice.widget().draw(ctx.withConstraints(.{}, .{ .width = width, .height = @intCast(height) }));
        try std.testing.expect(drawn.size.height <= height);
        if (width > 0 and height > 0) try std.testing.expectEqual(@min(height, entries.len), choice.hits.len);
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (drawn.buffer) |cell| try text.writer.writeAll(cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "more") == null);
    };
}

test "Model Tab includes its drawn filter and excludes clipped results" {
    const entries = [_]picker.Entry{
        .{ .id = "one", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
        .{ .id = "two", .offers = &.{.{ .provider = provider_route.nameOf(.codex) }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var choice: Self = .{};
    choice.open(&menu, provider_route.nameOf(.codex), "one");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 1 }, .cell_size = .{} };
    _ = try drawField(&choice, draw_ctx, 40);
    try std.testing.expectEqual(@as(usize, 1), choice.hits.len);
    const tab: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab } };
    try choice.widget().handleEvent(&ctx, tab);
    try std.testing.expect(choice.state.focus == .row);
    try std.testing.expectEqual(choice.hits[0], choice.state.focus.row);
    try choice.widget().handleEvent(&ctx, tab);
    try std.testing.expect(choice.state.focus == .filter);
    try choice.widget().handleEvent(&ctx, .{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } });
    try std.testing.expect(choice.state.focus == .row);
    try std.testing.expectEqual(choice.hits[0], choice.state.focus.row);
    resetDraw(&choice);
    try choice.widget().handleEvent(&ctx, tab);
    try std.testing.expectEqual(@as(usize, 0), choice.hits.len);
}

const Limits = struct {
    menu: *const picker.Menu,
    limited: connection_names.NameSet,
    fn read(raw: *anyopaque) Snapshot {
        const self: *Limits = @ptrCast(@alignCast(raw));
        return .{ .menu = self.menu, .limited = self.limited };
    }
};

test "SUI-186 a model on a limited connection says so and names another connection that serves it" {
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    const entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &.{ .{ .provider = work }, .{ .provider = home } } },
        .{ .id = "gpt-5.5", .offers = &.{.{ .provider = work }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |is_limited| for ([_]bool{ true, false }) |unicode| {
        var limits: Limits = .{ .menu = &menu, .limited = if (is_limited) connection_names.NameSet.of(&.{work}) else .{} };
        var choice: Self = .{ .props = .{ .unicode = unicode } };
        choice.openSource(.{ .context = &limits, .read = Limits.read }, work, "gpt-6.1-sol");
        const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} });
        var rows: [2][]const u8 = undefined;
        for (&rows, 0..) |*row_text, y| {
            var text: std.Io.Writer.Allocating = .init(arena.allocator());
            for (0..drawn.size.width) |x| try text.writer.writeAll(drawn.readCell(@intCast(x), @intCast(y)).char.grapheme);
            row_text.* = text.written();
        }
        try std.testing.expectEqual(is_limited, std.mem.indexOf(u8, rows[0], if (unicode) "limit reached on work · try home" else "limit reached on work - try home") != null);
        if (!unicode) for (rows) |row_text| for (row_text) |byte| try std.testing.expect(byte < 0x80);
        try std.testing.expectEqual(is_limited, std.mem.indexOf(u8, rows[1], "limit reached on work") != null);
        try std.testing.expect(std.mem.indexOf(u8, rows[1], "try") == null);
    };
    var limits: Limits = .{ .menu = &picker.fallback, .limited = connection_names.NameSet.of(&.{work}) };
    var choice: Self = .{};
    choice.openSource(.{ .context = &limits, .read = Limits.read }, work, "");
    const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} });
    for (0..drawn.size.height) |y| {
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..drawn.size.width) |x| try text.writer.writeAll(drawn.readCell(@intCast(x), @intCast(y)).char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.written(), "limit reached") == null);
    }
}

test "MRF-9 a model refused on this connection's last turn shows a quiet note and stays in the list" {
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    const entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &.{ .{ .provider = work, .refused = true }, .{ .provider = home } } },
        .{ .id = "long-adjacent-model-id", .offers = &.{.{ .provider = work }} },
    };
    const menu: picker.Menu = .{ .entries = &entries };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var limits: Limits = .{ .menu = &menu, .limited = .{} };
    var choice: Self = .{ .props = .{ .unicode = true } };
    choice.openSource(.{ .context = &limits, .read = Limits.read }, work, "gpt-6.1-sol");
    const drawn = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} });
    var rows: [2][]const u8 = undefined;
    for (&rows, 0..) |*row_text, y| {
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..drawn.size.width) |x| try text.writer.writeAll(drawn.readCell(@intCast(x), @intCast(y)).char.grapheme);
        row_text.* = text.written();
    }
    try std.testing.expect(std.mem.indexOf(u8, rows[0], "refused earlier") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[1], "refused earlier") == null);
    try std.testing.expectEqual(@as(usize, 2), choice.hits.len);
    const narrow = try choice.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 4 }, .cell_size = .{} });
    var row_text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..narrow.size.width) |x| try row_text.writer.writeAll(narrow.readCell(@intCast(x), 0).char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, row_text.written(), "gpt-6.1-sol") != null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, row_text.written(), " "), "refused"));
}

test "MRF-13 a same-chat refusal the Host later clears is gone on the next read, and the picker stays open on its entry" {
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    const refused_entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &.{ .{ .provider = work, .refused = true }, .{ .provider = home } } },
        .{ .id = "gpt-5.5", .offers = &.{.{ .provider = work }} },
    };
    const cleared_entries = [_]picker.Entry{
        .{ .id = "gpt-6.1-sol", .offers = &.{ .{ .provider = work }, .{ .provider = home } } },
        .{ .id = "gpt-5.5", .offers = &.{.{ .provider = work }} },
    };
    const refused_menu: picker.Menu = .{ .entries = &refused_entries };
    const cleared_menu: picker.Menu = .{ .entries = &cleared_entries };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Refresh = struct {
        menu: *const picker.Menu,
        revision: u64 = 1,
        fn read(raw: *anyopaque) Snapshot {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .menu = self.menu, .revision = self.revision };
        }
    };
    var refresh: Refresh = .{ .menu = &refused_menu };
    var choice: Self = .{ .props = .{ .unicode = true } };
    choice.openSource(.{ .context = &refresh, .read = Refresh.read }, work, "gpt-6.1-sol");
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{} };
    const first = try choice.widget().draw(draw_ctx);
    var first_text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..first.size.width) |x| try first_text.writer.writeAll(first.readCell(@intCast(x), 0).char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, first_text.written(), "refused earlier") != null);

    refresh.menu = &cleared_menu;
    refresh.revision += 1;
    const second = try choice.widget().draw(draw_ctx);
    var second_text: std.Io.Writer.Allocating = .init(arena.allocator());
    for (0..second.size.width) |x| try second_text.writer.writeAll(second.readCell(@intCast(x), 0).char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, second_text.written(), "refused earlier") == null);
    try std.testing.expect(choice.state.active);
}
