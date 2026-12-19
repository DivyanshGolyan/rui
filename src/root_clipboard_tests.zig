const std = @import("std");
const vxfw = @import("vaxis").vxfw;
const Root = @import("Root.zig");
const Input = @import("SessionInput.zig");
const app_input = @import("app_input.zig");
const clipboard = vxfw.clipboard;

const Owner = struct {
    input: Input = undefined,
    failures: usize = 0,
    got_text: bool = false,

    fn changed(_: *anyopaque) void {}

    fn candidates(_: *anyopaque, _: *[std.enums.values(app_input.Target).len]Root.Candidate) Root.Projection {
        return .{ .len = 0 };
    }

    fn target(raw: *anyopaque) ?Input.Insertion {
        const self: *Owner = @ptrCast(@alignCast(raw));
        return self.input.insertionTarget();
    }

    fn paste(raw: *anyopaque, _: *vxfw.EventContext, result: *clipboard.Result) !void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        switch (result.outcome) {
            .failure => self.failures += 1,
            .text => |bytes| self.got_text = std.mem.eql(u8, bytes, "x"),
            .binary => return error.UnexpectedClipboardImage,
            .delegated => return error.UnexpectedLocalClipboard,
        }
    }
};

test "clipboard read drops when focus leaves and returns before synchronization" {
    var owner: Owner = .{};
    owner.input.init();
    defer owner.input.deinit();
    const text: vxfw.Text = .{ .text = "" };
    const widget = text.widget();
    var root: Root = .{
        .overview = widget,
        .list = widget,
        .session = widget,
        .session_focus = .{
            .context = &owner,
            .changed = Owner.changed,
            .candidates = Owner.candidates,
            .clipboard = .{ .target = Owner.target, .paste = Owner.paste },
        },
        .size = .{ .width = 120, .height = 24 },
    };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const receiver = root.widget();
    const generation = Root.clipboardGeneration(receiver) orelse return error.TestExpectedClipboardDestination;

    const insertion = owner.input.insertionTarget();
    try std.testing.expect(try root.focusList(&ctx));
    try root.focusInput(&ctx);
    try std.testing.expectEqual(insertion, owner.input.insertionTarget());
    var result: clipboard.Result = .{ .generation = generation, .outcome = .{ .text = "x" } };
    try receiver.handleEvent(&ctx, .{ .clipboard_read = &result });
    try std.testing.expect(!owner.got_text);
    try std.testing.expectEqual(@as(usize, 0), owner.failures);

    result.generation = Root.clipboardGeneration(receiver) orelse return error.TestExpectedClipboardDestination;
    try receiver.handleEvent(&ctx, .{ .clipboard_read = &result });
    try std.testing.expect(owner.got_text);
}
