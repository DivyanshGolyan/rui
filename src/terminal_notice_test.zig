const std = @import("std");
pub const panic = @import("vaxis").Panic;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "app-resize")) {
        var runtime: @import("TerminalApp.zig") = .{};
        _ = try runtime.init(init.io, init.environ_map);
        var probe: ResizeProbe = .{};
        var root: @import("Root.zig") = .{ .overview = probe.widget(), .list = probe.widget() };
        try runtime.deinit(runtime.run(root.widget(), .{}, null));
        return;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "consent-replaced") or std.mem.eql(u8, args[1], "consent-live"))) {
        var runtime: @import("TerminalApp.zig") = .{};
        _ = try runtime.init(init.io, init.environ_map);
        var probe: ConsentProbe = .{ .replace_request = std.mem.eql(u8, args[1], "consent-replaced") };
        var root: @import("Root.zig") = .{ .overview = probe.widget(), .list = probe.widget() };
        root.overview_keys = .{ .context = &probe, .take = ConsentProbe.key };
        try runtime.deinit(runtime.run(root.widget(), .{}, null));
        if (probe.decision) |decision|
            std.debug.print("decision={d}:{s}\n", .{ decision.action, @tagName(decision.choice) })
        else
            std.debug.print("decision=none\n", .{});
        return;
    }
    const late_hangup = args.len == 2 and std.mem.eql(u8, args[1], "app-late-hangup");
    if (late_hangup or (args.len == 2 and std.mem.eql(u8, args[1], "app-signal"))) {
        var runtime: @import("TerminalApp.zig") = .{};
        _ = try runtime.init(init.io, init.environ_map);
        defer if (late_hangup) std.posix.raise(.HUP) catch {};
        const text: @import("vaxis").vxfw.Text = .{ .text = "App signal fixture" };
        var screen = text.widget();
        screen.eventHandler = struct {
            fn event(_: *anyopaque, _: *@import("vaxis").vxfw.EventContext, _: @import("vaxis").vxfw.Event) !void {}
        }.event;
        var root: @import("Root.zig") = .{ .overview = screen, .list = screen };
        try runtime.deinit(runtime.run(root.widget(), .{}, null));
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "app-init-oom")) {
        var memory: std.testing.FailingAllocator = .init(std.heap.page_allocator, .{ .fail_index = 0 });
        var output: [4096]u8 = undefined;
        var app = @import("vaxis").vxfw.App.init(init.io, memory.allocator(), init.environ_map, &output) catch |err| {
            if (err != error.OutOfMemory) return err;
            try std.Io.File.stderr().writeStreamingAll(init.io, "App.init: OutOfMemory\n");
            return;
        };
        app.deinit();
        return error.ExpectedAllocationFailure;
    }
    return error.InvalidArguments;
}

const ResizeProbe = struct {
    const vxfw = @import("vaxis").vxfw;
    empty_drawn: bool = false,
    text: vxfw.Text = .{ .text = "App resize restored" },

    fn widget(self: *ResizeProbe) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }

    fn event(_: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        if (input == .key_press and input.key_press.matchExact(@import("vaxis").Key.enter, .{})) ctx.quit = true;
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *ResizeProbe = @ptrCast(@alignCast(raw));
        const size = ctx.max.size();
        if (size.width == 0 or size.height == 0) {
            if (!self.empty_drawn) std.debug.print("empty={d}x{d}\n", .{ size.width, size.height });
            self.empty_drawn = true;
            return .empty(self.widget());
        }
        var surface = try self.text.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
};

const ConsentProbe = struct {
    const vxfw = @import("vaxis").vxfw;
    consent: @import("ActionConsent.zig") = .{},
    card: @import("PermissionCard.zig") = undefined,
    replace_request: bool,
    decision: ?@import("session_consent.zig").Decision = null,
    text: vxfw.Text = .{ .text = "$ true" },

    fn widget(self: *ConsentProbe) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = event, .drawFn = draw };
    }

    fn event(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *ConsentProbe = @ptrCast(@alignCast(raw));
        switch (input) {
            .init => {
                self.consent.apply(.{ .adopt = .{ .action = 17, .complete = true } });
                self.card = .{ .consent = &self.consent, .body = self.text.widget(), .userdata = self, .on_outcome = decided };
            },
            .tick => try self.card.widget().handleEvent(ctx, input),
            else => {},
        }
    }

    fn key(raw: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event, delivery: @import("app_input.zig").Effects.Delivery) anyerror!void {
        const self: *ConsentProbe = @ptrCast(@alignCast(raw));
        const choice: @import("ActionConsent.zig").Input = switch (input) {
            .key_press => |pressed| if (@import("keypress.zig").isEnter(pressed)) .enter else .other,
            else => return,
        };
        if (self.replace_request) self.consent.apply(.{ .adopt = .{ .action = 29, .complete = true } });
        try self.card.take(ctx, choice, delivery.pasted);
        ctx.quit = true;
    }

    fn decided(raw: *anyopaque, _: *vxfw.EventContext, outcome: @import("session_consent.zig").Outcome) !void {
        const self: *ConsentProbe = @ptrCast(@alignCast(raw));
        self.decision = outcome.decision;
    }

    fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *ConsentProbe = @ptrCast(@alignCast(raw));
        var surface = try self.card.widget().draw(ctx);
        surface.widget = self.widget();
        return surface;
    }
};
