//! What the options of `rui defaults configure` and `/setup` ask to change in the saved preferences.
const std = @import("std");
const cli_args = @import("cli_args.zig");
const cli_value = @import("cli_value.zig");
const document = @import("preference_document.zig");

pub const Refusal = error{InvalidArguments};

/// The preference edit the options name; an option left out keeps its saved value. The grammar
/// admits only the effort and permission choices, so those always map.
pub fn edit(parsed: *const cli_args.Parsed) Refusal!document.Edit {
    var result: document.Edit = .{};
    if (parsed.get("store")) |store| result.store = .{ .set = store };
    if (parsed.get("connection")) |name| result.provider = .{ .set = name };
    if (parsed.get("model")) |model| result.model = .{ .set = model };
    if (parsed.has("clear-model")) result.model = .clear;
    if (parsed.get("notifications")) |choice| result.notifications = switch (std.meta.stringToEnum(cli_value.Notification, choice) orelse return error.InvalidArguments) {
        .on => true,
        .off => false,
    };
    if (parsed.get("reasoning-effort")) |text| result.reasoning_effort = document.EffortEdit.fromText(text).?;
    if (parsed.get("permission-mode")) |text| result.permission_mode = .{ .set = std.meta.stringToEnum(cli_value.PermissionMode, text).? };
    return result;
}

test "setup options name the preferences they change and keep the rest" {
    const Row = struct { args: []const []const u8, want: Refusal!document.Edit };
    for ([_]Row{
        .{ .args = &.{ "--store", "/s" }, .want = .{ .store = .{ .set = "/s" } } },
        .{ .args = &.{ "--connection", "work" }, .want = .{ .provider = .{ .set = "work" } } },
        .{ .args = &.{ "--model", "gpt-5" }, .want = .{ .model = .{ .set = "gpt-5" } } },
        .{ .args = &.{"--clear-model"}, .want = .{ .model = .clear } },
        .{ .args = &.{ "--notifications", "on" }, .want = .{ .notifications = true } },
        .{ .args = &.{ "--notifications", "off" }, .want = .{ .notifications = false } },
        .{ .args = &.{ "--reasoning-effort", "high" }, .want = .{ .reasoning_effort = .{ .set = .high } } },
        .{ .args = &.{ "--reasoning-effort", "default" }, .want = .{ .reasoning_effort = .clear } },
        .{ .args = &.{ "--permission-mode", "bypass" }, .want = .{ .permission_mode = .{ .set = .bypass } } },
        .{ .args = &.{ "--store", "/s", "--notifications", "off", "--permission-mode", "ask" }, .want = .{ .store = .{ .set = "/s" }, .notifications = false, .permission_mode = .{ .set = .ask } } },
    }) |row| {
        var storage: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var refusal: cli_args.Refusal = undefined;
        const parsed = try cli_args.Command.defaults_configure.definition().parse(row.args, fixed.allocator(), &refusal);
        try std.testing.expectEqualDeep(row.want, edit(&parsed));
    }
}

test "the grammar refuses an unknown notification, effort or permission mode before setup reads it" {
    for ([_][2][]const u8{ .{ "--notifications", "maybe" }, .{ "--reasoning-effort", "bogus" }, .{ "--permission-mode", "never" } }) |args| {
        var storage: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var refusal: cli_args.Refusal = undefined;
        if (cli_args.Command.defaults_configure.definition().parse(&args, fixed.allocator(), &refusal)) |_| return error.ExpectedRefusal else |_| {}
    }
}
