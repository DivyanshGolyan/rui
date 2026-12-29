const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

pub const Events = struct {
    parser: vaxis.Parser = .{},
    bytes: []const u8,
    at: usize = 0,
    pasting: bool = false,

    pub fn init(bytes: []const u8) Events {
        return continuing(bytes, false);
    }

    pub fn continuing(bytes: []const u8, pasting: bool) Events {
        return .{ .bytes = bytes, .pasting = pasting };
    }

    pub fn next(self: *Events) ?vxfw.Event {
        while (self.at < self.bytes.len) {
            const result = self.parser.parse(self.bytes[self.at..], null) catch |err| std.debug.panic("a test sent keys that do not parse at byte {d}: {s}", .{ self.at, @errorName(err) });
            if (result.n == 0) std.debug.panic("a test sent an unfinished key sequence at byte {d}", .{self.at});
            self.at += result.n;
            const event: vxfw.Event = switch (result.event orelse continue) {
                .key_press => |key| .{ .key_press = key },
                .key_release => |key| .{ .key_release = key },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                .focus_in => .focus_in,
                .focus_out => .focus_out,
                else => continue,
            };
            switch (event) {
                .paste_start => self.pasting = true,
                .paste_end => self.pasting = false,
                else => {},
            }
            return event;
        }
        return null;
    }
};

pub fn send(ctx: *vxfw.EventContext, bytes: []const u8, root: vxfw.Widget, focused: vxfw.Widget) !void {
    var events: Events = .init(bytes);
    while (!ctx.quit) {
        const event = events.next() orelse return;
        try deliver(ctx, event, root, focused);
    }
}

pub fn deliver(ctx: *vxfw.EventContext, event: vxfw.Event, root: vxfw.Widget, focused: vxfw.Widget) !void {
    ctx.consume_event = false;
    ctx.batch_paste = false;
    if (event == .tick) {
        ctx.phase = .at_target;
        return root.handleEvent(ctx, event);
    }
    ctx.phase = .capturing;
    try root.captureEvent(ctx, event);
    if (ctx.consume_event) return;
    const root_focused = root.eql(focused);
    if (!root_focused) {
        try focused.captureEvent(ctx, event);
        if (ctx.consume_event) return;
    }
    ctx.phase = .at_target;
    try focused.handleEvent(ctx, event);
    if (ctx.consume_event or root_focused) return;
    ctx.phase = .bubbling;
    try root.handleEvent(ctx, event);
}

pub fn mouse(ctx: *vxfw.EventContext, frame: vxfw.Surface, report: vaxis.Mouse) !void {
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(ctx.alloc);
    if (report.row < 0 or report.col < 0 or report.row >= frame.size.height or report.col >= frame.size.width) return;
    try frame.hitTest(ctx.alloc, &hits, .{ .row = @intCast(report.row), .col = @intCast(report.col) });
    const target = hits.pop() orelse return;
    ctx.consume_event = false;
    ctx.phase = .capturing;
    for (hits.items) |hit| {
        try hit.widget.captureEvent(ctx, .{ .mouse = local(report, hit) });
        if (ctx.consume_event) return;
    }
    ctx.phase = .at_target;
    try target.widget.handleEvent(ctx, .{ .mouse = local(report, target) });
    if (ctx.consume_event) return;
    ctx.phase = .bubbling;
    while (hits.pop()) |hit| {
        try hit.widget.handleEvent(ctx, .{ .mouse = local(report, hit) });
        if (ctx.consume_event) return;
    }
}

fn local(report: vaxis.Mouse, hit: vxfw.HitResult) vaxis.Mouse {
    var moved = report;
    moved.col = @intCast(hit.local.col);
    moved.row = @intCast(hit.local.row);
    return moved;
}

test "Events continuing inside a paste keeps pasting until the paste end marker" {
    var events: Events = .continuing("a\x1b[201~b", true);
    try std.testing.expect(events.pasting);
    try std.testing.expectEqual(@as(?u21, 'a'), keyCodepoint(events.next()));
    try std.testing.expect(events.pasting);
    try std.testing.expectEqual(std.meta.Tag(vxfw.Event).paste_end, std.meta.activeTag(events.next().?));
    try std.testing.expect(!events.pasting);
    try std.testing.expectEqual(@as(?u21, 'b'), keyCodepoint(events.next()));
    try std.testing.expectEqual(@as(?vxfw.Event, null), events.next());
}

test "Events started with init are not pasting until the paste start marker" {
    var events: Events = .init("\x1b[200~c\x1b[201~");
    try std.testing.expect(!events.pasting);
    try std.testing.expectEqual(std.meta.Tag(vxfw.Event).paste_start, std.meta.activeTag(events.next().?));
    try std.testing.expect(events.pasting);
    try std.testing.expectEqual(@as(?u21, 'c'), keyCodepoint(events.next()));
    try std.testing.expectEqual(std.meta.Tag(vxfw.Event).paste_end, std.meta.activeTag(events.next().?));
    try std.testing.expect(!events.pasting);
    try std.testing.expectEqual(@as(?vxfw.Event, null), events.next());
}

fn keyCodepoint(event: ?vxfw.Event) ?u21 {
    return switch (event orelse return null) {
        .key_press => |key| key.codepoint,
        else => null,
    };
}
