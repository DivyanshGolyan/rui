const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Composer = @import("Composer.zig");
const PermissionCard = @import("PermissionCard.zig");
const widget_style = @import("widget_style.zig");
const Span = @import("ConversationViewport.zig").Span;
const Self = @This();
const empty: vxfw.Text = .{ .text = "" };
const status_lines = @import("slash_commands.zig").short_result_lines;

/// What the box shows besides the draft: a panel above it, a full page, or a panel `instead` of the draft, which stays as it was.
pub const Panel = union(enum) { inline_panel: vxfw.Widget, full: vxfw.Widget, instead: vxfw.Widget };

composer: Composer,
permission: ?*PermissionCard = null,
panel: ?Panel = null,
facts: vxfw.Widget = empty.widget(),
status: ?vxfw.Widget = empty.widget(),
/// The way back to the end of the feed, drawn in the middle of the box's top edge; null while the feed is at its end.
marker: ?vxfw.Widget = null,
/// Where a draw reports the fixed bottom rows it laid out (footer, status, the box's rule), for tests
/// that check the layout; nothing reads it in a running app.
bottom: ?*@import("draft_layout.zig").FixedBottom = null,
/// The columns the box and its footer sit in; null is the whole pane. The feed sets this to its message column.
column: ?Span = null,

pub fn widget(self: *Self) vxfw.Widget {
    return .{ .userdata = self, .drawFn = draw };
}

fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    const self: *Self = @ptrCast(@alignCast(raw));
    const size = ctx.max.size();
    if (size.width == 0 or size.height == 0) return vxfw.Surface.init(ctx.cell_arena, self.widget(), .{});
    const layout = @import("draft_layout.zig");
    const permission = if (self.panel) |panel| switch (panel) {
        .inline_panel => self.permission,
        .full, .instead => null,
    } else self.permission;
    // The box sits on `column`, holding the draft or a permission card's choices; the footer sits on its bottom edge
    // and the box keeps min_rule_height rows under any status.
    const at: Span = self.column orelse .{ .x = 0, .width = size.width };
    const edge = Composer.edged(at.width, layout.min_rule_height);
    const status_room = if (edge) size.height -| layout.min_rule_height else layout.fixedBottom(size.height, status_lines, .chat).status_rows;
    const status = if (status_room == 0) null else if (self.status) |shown| status: {
        const drawn = try shown.draw(ctx.withConstraints(.{ .width = at.width }, .{ .width = at.width, .height = status_room }));
        break :status if (drawn.size.height == 0) null else drawn;
    } else null;
    const status_rows: u16 = if (status) |drawn| drawn.size.height else 0;
    const on_edge = edge and Composer.edged(at.width, size.height - status_rows);
    const bottom: layout.FixedBottom = if (on_edge)
        .{ .footer_rows = 0, .status_rows = status_rows, .rule = size.height - status_rows - layout.min_rule_height }
    else
        layout.fixedBottom(size.height, status_rows, .chat);
    if (self.bottom) |shared| shared.* = bottom;
    const facts_rows = bottom.footer_rows;
    const footer_rows = facts_rows + bottom.status_rows;
    const facts_drawn = on_edge or facts_rows == 1;
    const children = try ctx.arena.alloc(vxfw.SubSurface, 1 + @as(usize, @intFromBool(facts_drawn)) + @as(usize, @intFromBool(status != null)));
    const room = size.height - footer_rows;
    const composer = self.composer.frame(if (self.panel) |panel| switch (panel) {
        .inline_panel, .full, .instead => |widget_| widget_,
    } else null, if (self.panel != null and self.panel.? == .instead) .hidden else .shown, self.marker, size.height);
    const content = if (permission) |card|
        try card.drawInput(ctx.withConstraints(.{}, .{ .width = at.width, .height = room }), if (card.consent.row == .draft) composer else null)
    else
        try composer.draw(ctx.withConstraints(.{}, .{ .width = at.width, .height = room }));
    children[0] = .{ .origin = .{ .row = 0, .col = at.x }, .surface = content };
    const status_row = content.size.height + facts_rows;
    if (facts_drawn) {
        // On the edge the footer runs over the box's bottom edge row from the cell after its ╰ to the cell before its ─╯.
        const facts_row = if (on_edge) content.size.height -| 1 else content.size.height;
        const facts_x = at.x + @intFromBool(on_edge);
        const facts_width = if (on_edge) at.width -| 3 else at.width;
        const row = ctx.withConstraints(.{ .width = facts_width, .height = 1 }, .{ .width = facts_width, .height = 1 });
        const foot = if (self.composer.selecting()) try self.selectionHint(row, on_edge) else try self.facts.draw(row);
        children[1] = .{ .origin = .{ .row = facts_row, .col = facts_x }, .surface = foot };
    }
    if (status) |drawn| children[1 + @as(usize, @intFromBool(facts_drawn))] = .{ .origin = .{ .row = status_row, .col = at.x }, .surface = drawn };
    return .{ .widget = self.widget(), .size = .{ .width = size.width, .height = content.size.height + footer_rows }, .buffer = &.{}, .children = children };
}

/// The footer while an image tile is selected: the keys that act on it, in place of the facts, set into the box's bottom
/// edge when the footer runs over it, as the facts are. The text lives in the frame's arena, which outlives the surface.
fn selectionHint(self: *Self, ctx: vxfw.DrawContext, on_edge: bool) std.mem.Allocator.Error!vxfw.Surface {
    const hint = try ctx.arena.create(vxfw.Text);
    hint.* = .{
        .text = if (self.composer.ascii) "  <-> choose - enter open - bksp remove - esc back" else "  ←→ choose · enter open · ⌫ remove · esc back",
        .style = widget_style.of(self.composer.caps, .{ .colour = .quiet }),
        .softwrap = false,
        .width_basis = .parent,
    };
    const surface = try hint.draw(ctx);
    if (on_edge) @import("card_box.zig").edge(surface, 0, self.composer.caps, self.composer.caret);
    return surface;
}

test "InputArea seats the footer on the composer's bottom edge and lets a notice replace only the status" {
    var bytes: [128]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "new Session · gpt-6.1-sol · high · ~/rui" }}, .softwrap = false, .width_basis = .parent };
    var status: vxfw.RichText = .{ .text = &.{.{ .text = "enter sends" }}, .softwrap = false, .width_basis = .parent };
    var input: Self = .{
        .composer = .{ .editor = &editor, .placeholder = "What shall we work on?" },
        .facts = facts.widget(),
        .status = status.widget(),
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]vxfw.Size{ .{ .width = 80, .height = 24 }, .{ .width = 40, .height = 10 } }) |size| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} };
        status.text = &.{.{ .text = "enter sends" }};
        const idle = try input.widget().draw(ctx);
        const box = idle.children[0].surface.size.height;
        try std.testing.expectEqual(@as(u16, 3), box);
        try std.testing.expectEqual(box + 1, idle.size.height);
        try std.testing.expectEqual(@as(i17, box - 1), idle.children[1].origin.row);
        // On the edge the footer starts the cell after the box's ╰, so it sits in column 1.
        try std.testing.expectEqual(@as(i17, 1), idle.children[1].origin.col);
        try std.testing.expectEqualStrings("n", idle.children[1].surface.readCell(0, 0).char.grapheme);
        try std.testing.expectEqual(@as(i17, box), idle.children[2].origin.row);
        try std.testing.expectEqualStrings("e", idle.children[2].surface.readCell(0, 0).char.grapheme);
        status.text = &.{.{ .text = "Configured.\n! label saved locally only" }};
        const two = try input.widget().draw(ctx);
        try std.testing.expectEqual(box + 2, two.size.height);
        try std.testing.expectEqual(@as(u16, 2), two.children[2].surface.size.height);
        try std.testing.expectEqualStrings("!", two.children[2].surface.readCell(0, 1).char.grapheme);
        status.text = &.{.{ .text = "Not sent: this Action needs a decision", .style = .{ .bold = true } }};
        const notice = try input.widget().draw(ctx);
        try std.testing.expectEqual(idle.size.height, notice.size.height);
        try std.testing.expectEqualDeep(idle.children[1].surface.buffer, notice.children[1].surface.buffer);
        try std.testing.expectEqualStrings("N", notice.children[2].surface.readCell(0, 0).char.grapheme);
        try std.testing.expect(notice.children[2].surface.readCell(0, 0).style.bold);
    }
    const draft = "one\ntwo\nthree\nfour\nfive\nsix";
    std.debug.assert(editor.set(draft, draft.len) == null);
    const small = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 5 }, .cell_size = .{} });
    const box = small.children[0].surface.size.height;
    try std.testing.expectEqual(@as(u16, 3), box);
    try std.testing.expectEqual(box + 1, small.size.height);
    // "six" starts at the box's text column (2, past the side line and its ground), so its third letter is at column 4.
    try std.testing.expectEqualStrings("x", small.children[0].surface.readCell(4, 1).char.grapheme);
    try std.testing.expectEqualStrings("n", small.children[1].surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqualStrings("N", small.children[2].surface.readCell(0, 0).char.grapheme);
}

test "InputArea survives one-cell and empty resizes without changing the draft or caret" {
    var bytes = "left\nrightTAIL".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 10);
    var input: Self = .{ .composer = .{ .editor = &editor } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} };
    const before = try input.widget().draw(ctx);
    for ([_]vxfw.Size{ .{ .width = 1, .height = 1 }, .{ .width = 0, .height = 1 }, .{ .width = 1, .height = 0 }, .{ .width = 2, .height = 2 }, .{ .width = 3, .height = 4 } }) |size| {
        const surface = try input.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
        try std.testing.expect(surface.size.width <= size.width and surface.size.height <= size.height);
        if (size.width == 0 or size.height == 0) {
            try std.testing.expectEqual(@as(usize, 0), surface.children.len);
        } else {
            const composer = surface.children[0].surface;
            try std.testing.expect(composer.cursor.?.col < composer.size.width);
            try std.testing.expect(composer.cursor.?.row < composer.size.height);
        }
        try std.testing.expectEqualStrings("left\nrightTAIL", editor.text());
        try std.testing.expectEqual(@as(usize, 10), editor.cursor());
    }
    const restored = try input.widget().draw(ctx);
    try std.testing.expectEqualDeep(before.children[0].surface.buffer, restored.children[0].surface.buffer);
    try std.testing.expectEqualDeep(before.children[0].surface.cursor, restored.children[0].surface.cursor);
}

test "InputArea permission hides and restores the draft and its caret after deciding" {
    const Consent = @import("ActionConsent.zig");
    const Owner = struct {
        decision: ?@import("session_consent.zig").Decision = null,
        fn decide(raw: *anyopaque, _: *vxfw.EventContext, decision: @import("session_consent.zig").Decision) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.decision = decision;
        }
    };
    var owner: Owner = .{};
    var bytes = "only the retry tests".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 9);
    var consent: Consent = .{};
    const command: vxfw.Text = .{ .text = "$ zig build test-store" };
    var card: PermissionCard = .{ .consent = &consent, .body = command.widget(), .userdata = &owner, .on_decision = Owner.decide };
    var input: Self = .{ .composer = .{ .editor = &editor } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 7 }, .cell_size = .{} };
    const before = try input.widget().draw(ctx);
    consent.apply(.{ .adopt = 37 });
    input.permission = &card;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    for ([_]vxfw.Size{ .{ .width = 40, .height = 7 }, .{ .width = 1, .height = 1 }, .{ .width = 40, .height = 7 } }) |size| {
        const shown = try input.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height }));
        try std.testing.expect(shown.children[0].surface.widget.eql(card.widget()));
        try std.testing.expectEqual(null, shown.children[0].surface.cursor);
        try card.take(&events, .other, false);
        try std.testing.expectEqualStrings("only the retry tests", editor.text());
        try std.testing.expectEqual(@as(usize, 9), editor.cursor());
    }
    try card.take(&events, .enter, false);
    try std.testing.expectEqual(@as(u64, 37), owner.decision.?.action);
    input.permission = null;
    const after = try input.widget().draw(ctx);
    try std.testing.expectEqualDeep(before.children[0].surface.buffer, after.children[0].surface.buffer);
    try std.testing.expectEqualDeep(before.children[0].surface.cursor, after.children[0].surface.cursor);
}

test "a draft grows to a third of the screen at most, and the content keeps the rest" {
    var bytes: [128]u8 = undefined;
    const draft = "1\n2\n3\n4\n5\n6\n7\n8\n9";
    var editor: @import("DraftEditor.zig") = .initText(&bytes, draft, draft.len);
    var input: Self = .{ .composer = .{ .editor = &editor } };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 10, 24, 60 }) |height| {
        errdefer std.debug.print("height={d}\n", .{height});
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = height }, .cell_size = .{} };
        const drawn = try input.widget().draw(ctx);
        const draft_rows = drawn.children[0].surface.size.height - 2;
        try std.testing.expectEqual(@min(@as(u16, 9), @import("draft_layout.zig").cap(height)), draft_rows);
    }
}

test "InputArea sets its box and footer on the feed column and leaves the cells outside it alone" {
    var bytes: [128]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "new Session · gpt-6.1-sol · high" }}, .softwrap = false, .width_basis = .parent };
    var input: Self = .{ .composer = .{ .editor = &editor, .placeholder = "What shall we work on?" }, .facts = facts.widget() };
    input.column = .{ .x = 10, .width = 40 };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const idle = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 24 }, .cell_size = .{} });
    try std.testing.expectEqual(@as(i17, 10), idle.children[0].origin.col);
    try std.testing.expectEqual(@as(u16, 40), idle.children[0].surface.size.width);
    try std.testing.expectEqualStrings("╮", idle.children[0].surface.readCell(39, 0).char.grapheme);
    try std.testing.expectEqualStrings("╯", idle.children[0].surface.readCell(39, 2).char.grapheme);
    try std.testing.expectEqual(@as(i17, 11), idle.children[1].origin.col);
    try std.testing.expectEqual(@as(i17, 2), idle.children[1].origin.row);
    // The footer is inline on the bottom rule: it starts after the "╰" and leaves two cells for the rule's "─" and the closing "╯".
    try std.testing.expectEqual(@as(u16, 37), idle.children[1].surface.size.width);
    try std.testing.expectEqualStrings("─", idle.children[0].surface.readCell(38, 2).char.grapheme);
}

test "InputArea approval has one document title above a choice in the composer's box at 140 and 46 columns" {
    const Owner = struct {
        fn decide(_: *anyopaque, _: *vxfw.EventContext, _: @import("session_consent.zig").Decision) !void {}
    };
    var owner: u8 = 0;
    var bytes = "kept draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 4);
    var consent: @import("ActionConsent.zig") = .{};
    const document: vxfw.Text = .{ .text = "● Record thirty progress steps\n$ set -eu\n│ printf 'step 01'" };
    var card: PermissionCard = .{ .consent = &consent, .body = document.widget(), .userdata = &owner, .on_decision = Owner.decide };
    var input: Self = .{ .composer = .{ .editor = &editor }, .permission = &card };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 140, 46 }) |width| {
        consent.apply(.{ .adopt = width });
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{} };
        const shown = try input.widget().draw(ctx);
        var screen: vaxis.Screen = try .init(arena.allocator(), .{ .rows = shown.size.height, .cols = width, .x_pixel = 0, .y_pixel = 0 });
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = shown.size.height, .screen = &screen };
        try shown.render(window, card.widget());
        var text: std.Io.Writer.Allocating = .init(arena.allocator());
        for (0..shown.size.height) |row| {
            for (0..width) |col| try text.writer.writeAll(screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
            try text.writer.writeByte('\n');
        }
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.written(), "Record thirty progress steps"));
        const choice = card.choice_row.?;
        try std.testing.expect(choice > 2);
        try std.testing.expectEqualStrings("●", screen.readCell(2, 0).?.char.grapheme);
        try std.testing.expectEqualStrings("$", screen.readCell(2, 1).?.char.grapheme);
        try std.testing.expectEqualStrings("│", screen.readCell(0, choice).?.char.grapheme);
        try std.testing.expectEqualStrings("│", screen.readCell(width - 1, choice).?.char.grapheme);
        try std.testing.expectEqualStrings(" ", screen.readCell(1, choice).?.char.grapheme);
        try std.testing.expectEqualStrings("A", screen.readCell(3, choice).?.char.grapheme);
        try std.testing.expect(!screen.readCell(3, choice).?.style.reverse);
        try std.testing.expectEqual(vaxis.Style.Underline.single, screen.readCell(3, choice).?.style.ul_style);
        // The top edge is whole; the bottom edge is the footer's row, so only its corners are the box's here.
        for (0..width) |col| {
            const corner: ?[]const u8 = if (col == 0) "╭" else if (col == width - 1) "╮" else null;
            try std.testing.expectEqualStrings(corner orelse "─", screen.readCell(@intCast(col), choice - 1).?.char.grapheme);
        }
        try std.testing.expectEqualStrings("╰", screen.readCell(0, choice + 1).?.char.grapheme);
        try std.testing.expectEqualStrings("╯", screen.readCell(width - 1, choice + 1).?.char.grapheme);
        _ = consent.route(.printable);
        const drafting = try input.widget().draw(ctx);
        try std.testing.expectEqual(null, card.choice_row);
        const composed = drafting.children[0].surface.children[1];
        try std.testing.expect(composed.surface.widget.eql(input.composer.widget()));
        // The caret is after the four letters of "kept", which start two columns in, after the box's left "│" and padding.
        try std.testing.expectEqual(@as(u16, 6), composed.surface.cursor.?.col);
        try std.testing.expect(composed.origin.row > 0);
        try std.testing.expectEqualStrings("kept draft", editor.text());
        _ = consent.route(.escape);
        _ = try input.widget().draw(ctx);
        try std.testing.expectEqual(choice, card.choice_row.?);
    }
}

test "InputArea has no empty status row under the footer on the box's bottom edge" {
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    const footer: @import("widgets/Footer.zig") = .{ .left = "Chat · model", .right = "ctrl+x stop" };
    var notice: vxfw.Text = .{ .text = "" };
    var input: Self = .{ .composer = .{ .editor = &editor }, .facts = footer.widget(), .status = notice.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]vxfw.Size{ .{ .width = 140, .height = 40 }, .{ .width = 46, .height = 30 } }) |size| {
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{} };
        const idle = try input.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 3), idle.size.height);
        try std.testing.expectEqual(@as(usize, 2), idle.children.len);
        try std.testing.expectEqual(@as(i17, 2), idle.children[1].origin.row);
        try std.testing.expectEqual(@as(i17, 1), idle.children[1].origin.col);
        notice.text = "Copied 12 lines";
        const noticed = try input.widget().draw(ctx);
        try std.testing.expectEqual(@as(u16, 4), noticed.size.height);
        try std.testing.expectEqual(@as(i17, 3), noticed.children[2].origin.row);
        try std.testing.expectEqual(@as(i17, 0), noticed.children[0].origin.row);
        try std.testing.expectEqualDeep(idle.children[1].surface.buffer, noticed.children[1].surface.buffer);
        notice.text = "";
    }
}

test "InputArea puts the status rows under the footer, which stays on the box's bottom edge" {
    var bytes: [16]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "facts" }}, .softwrap = false, .width_basis = .parent };
    const status: vxfw.RichText = .{ .text = &.{.{ .text = "Configured.\n! warning" }}, .softwrap = false, .width_basis = .parent };
    var input: Self = .{ .composer = .{ .editor = &editor }, .facts = facts.widget(), .status = status.widget() };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const drawn = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 10 }, .cell_size = .{} });
    const box = drawn.children[0].surface.size.height;
    try std.testing.expectEqual(@as(u16, 3), box);
    try std.testing.expectEqual(box + 2, drawn.size.height);
    try std.testing.expectEqual(@as(i17, box - 1), drawn.children[1].origin.row);
    try std.testing.expectEqual(@as(i17, 1), drawn.children[1].origin.col);
    try std.testing.expectEqualStrings("f", drawn.children[1].surface.readCell(0, 0).char.grapheme);
    try std.testing.expectEqual(@as(i17, box), drawn.children[2].origin.row);
    try std.testing.expectEqualStrings("!", drawn.children[2].surface.readCell(0, 1).char.grapheme);
}

test "InputArea a modal footer replaces status and sits on the box's bottom edge" {
    var bytes = "kept draft".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, bytes.len);
    const footer: vxfw.Text = .{ .text = "Fix retry deadline · info    esc close", .softwrap = false, .width_basis = .parent };
    var input: Self = .{ .composer = .{ .editor = &editor }, .facts = footer.widget(), .status = null };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 46, 99, 140 }) |width| {
        const drawn = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 30 }, .cell_size = .{} });
        const box = drawn.children[0].surface.size.height;
        try std.testing.expectEqual(box, drawn.size.height);
        try std.testing.expectEqual(@as(usize, 2), drawn.children.len);
        try std.testing.expectEqual(@as(i17, box - 1), drawn.children[1].origin.row);
        try std.testing.expectEqual(@as(i17, 1), drawn.children[1].origin.col);
        try std.testing.expectEqual(@as(u16, 1), drawn.children[1].surface.size.height);
    }
}

test "InputArea footer lands on the box's bottom edge with or without a card, and status rows fit the room left" {
    const Owner = struct {
        fn decide(_: *anyopaque, _: *vxfw.EventContext, _: @import("session_consent.zig").Decision) !void {}
    };
    var owner: u8 = 0;
    var bytes = "kept".*;
    var editor: @import("DraftEditor.zig") = .initText(&bytes, &bytes, 4);
    var consent: @import("ActionConsent.zig") = .{};
    consent.apply(.{ .adopt = 40 });
    const body: vxfw.Text = .{ .text = "$ zig build test-store" };
    var card: PermissionCard = .{ .consent = &consent, .body = body.widget(), .userdata = &owner, .on_decision = Owner.decide };
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "facts" }}, .softwrap = false, .width_basis = .parent };
    var status: vxfw.RichText = .{ .text = &.{.{ .text = "" }}, .softwrap = false, .width_basis = .parent };
    var input: Self = .{ .composer = .{ .editor = &editor }, .facts = facts.widget(), .status = status.widget() };
    var bottom: @import("draft_layout.zig").FixedBottom = undefined;
    input.bottom = &bottom;
    const layout = @import("draft_layout.zig");
    const statuses = [_][]const u8{ "", "enter sends", "Configured.\n! label saved locally only" };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]u16{ 1, 2, 3, 5, 10, 30 }) |height| for ([_]bool{ false, true }) |carded| for (statuses, 0..) |text, lines| {
        errdefer std.debug.print("height={d} carded={} lines={d}\n", .{ height, carded, lines });
        input.permission = if (carded) &card else null;
        status.text = &.{.{ .text = text }};
        const drawn = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = height }, .cell_size = .{} });
        const on_edge = height >= 3;
        const status_rows: u16 = @intCast(@min(lines, height -| 3));
        const expected: layout.FixedBottom = if (on_edge)
            .{ .footer_rows = 0, .status_rows = status_rows, .rule = height - status_rows - layout.min_rule_height }
        else
            layout.fixedBottom(height, status_rows, .chat);
        try std.testing.expectEqualDeep(expected, bottom);
        const box = drawn.children[0].surface.size.height;
        try std.testing.expectEqual(box + expected.footer_rows + expected.status_rows, drawn.size.height);
        const facts_drawn = on_edge or expected.footer_rows == 1;
        try std.testing.expectEqual(1 + @as(usize, @intFromBool(facts_drawn)) + @as(usize, @intFromBool(status_rows > 0)), drawn.children.len);
        if (on_edge) {
            try std.testing.expectEqual(@as(i17, box - 1), drawn.children[1].origin.row);
            try std.testing.expectEqual(@as(i17, 1), drawn.children[1].origin.col);
        }
        try std.testing.expectEqualStrings("kept", editor.text());
    };
}

test "InputArea seats the footer on the box's bottom edge exactly when the composer closes its box, at every size" {
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "facts" }}, .softwrap = false, .width_basis = .parent };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "kept" }) |draft| for (1..9) |width| for (1..7) |height| {
        errdefer std.debug.print("draft={s} width={d} height={d}\n", .{ draft, width, height });
        var bytes: [8]u8 = undefined;
        @memcpy(bytes[0..draft.len], draft);
        var editor: @import("DraftEditor.zig") = .initText(&bytes, bytes[0..draft.len], draft.len);
        var input: Self = .{ .composer = .{ .editor = &editor }, .facts = facts.widget(), .status = null };
        const drawn = try input.widget().draw(.{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = @intCast(width), .height = @intCast(height) }, .cell_size = .{} });
        const box = drawn.children[0].surface.size.height;
        // The footer covers a box row only when that row is the closed box's bottom edge; otherwise it takes its own row.
        const boxed = Composer.edged(@intCast(width), box);
        if (drawn.children.len > 1) {
            const row = drawn.children[1].origin.row;
            try std.testing.expectEqual(@as(i17, if (boxed) box - 1 else box), row);
        } else try std.testing.expect(!boxed);
        try std.testing.expectEqualStrings(draft, editor.text());
    };
}

test "InputArea sets the tile keys into the box's bottom edge while a tile is selected, keeping the edge's line around them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var bytes: [8]u8 = undefined;
    var editor: @import("DraftEditor.zig") = .init(&bytes);
    const thumbnails = [_]?vaxis.Image{ .init(7, 1920, 1080), null };
    var ignored: u8 = 0;
    const ignore = struct {
        fn act(_: *anyopaque, _: *vxfw.EventContext, _: usize) !void {}
    }.act;
    const facts: vxfw.RichText = .{ .text = &.{.{ .text = "new Session" }}, .softwrap = false, .width_basis = .parent };
    var input: Self = .{ .composer = .{ .editor = &editor }, .facts = facts.widget() };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = 60, .height = 20 }, .cell_size = .{ .width = 10, .height = 20 } };
    for ([_]?usize{ 1, null }) |selected| {
        input.composer.present(.{ .caps = .{ .unicode = true }, .editor = &editor, .images = 2, .thumbnails = &thumbnails, .on_images = .{ .userdata = &ignored, .removed = ignore, .opened = ignore }, .selected = selected });
        const drawn = try input.widget().draw(ctx);
        const foot = drawn.children[1].surface;
        if (selected == null) {
            try std.testing.expectEqualStrings("n", foot.readCell(0, 0).char.grapheme);
            continue;
        }
        // The cell after the box's ╰ is its line, one cell of ground parts it from the keys, and the line runs on to the ─╯.
        try std.testing.expectEqualStrings("─", foot.readCell(0, 0).char.grapheme);
        try std.testing.expectEqualStrings(" ", foot.readCell(1, 0).char.grapheme);
        try std.testing.expectEqualStrings("←", foot.readCell(2, 0).char.grapheme);
        try std.testing.expectEqualStrings("─", foot.readCell(foot.size.width - 1, 0).char.grapheme);
    }
}
