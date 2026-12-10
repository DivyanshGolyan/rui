const std = @import("std");
const cli_args = @import("cli_args.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const start_report = @import("start_report.zig");

pub const Edit = struct {
    path: []const u8,
    value: ?[]const u8,
};

pub const Saved = struct {
    attempt: start_report.Attempt,
    edit: ?Edit,
};

pub const Check = enum { layered, frozen };

pub const Plan = union(enum) {
    refuse_private_protocol: start_report.Attempt,
    list_paths,
    check: Check,
    saved: Saved,
};

pub fn of(command: cli_args.Command, parsed: *const cli_args.Parsed) Plan {
    const shows = command == .host_settings;
    const attempt: start_report.Attempt = if (shows) .check else .save;
    if (parsed.has(settings_handoff.input_option) or (parsed.has(settings_handoff.check_option) and !parsed.has("check"))) return .{ .refuse_private_protocol = attempt };
    if (shows and parsed.has("paths")) return .list_paths;
    if (shows and parsed.has("check")) return .{ .check = if (parsed.has(settings_handoff.check_option)) .frozen else .layered };
    if (shows) return .{ .saved = .{ .attempt = attempt, .edit = null } };
    return .{ .saved = .{ .attempt = attempt, .edit = .{ .path = parsed.positional.?, .value = if (command == .host_set) parsed.positional_tail.? else null } } };
}

test "host settings show, list, check or edit the saved settings, and refuse a private launch option outside its check" {
    const Row = struct { command: cli_args.Command, args: []const []const u8, want: Plan };
    const handoff_input = "--" ++ settings_handoff.input_option;
    const handoff_check = "--" ++ settings_handoff.check_option;
    for ([_]Row{
        .{ .command = .host_settings, .args = &.{}, .want = .{ .saved = .{ .attempt = .check, .edit = null } } },
        .{ .command = .host_settings, .args = &.{ "--store", "/s" }, .want = .{ .saved = .{ .attempt = .check, .edit = null } } },
        .{ .command = .host_settings, .args = &.{"--paths"}, .want = .list_paths },
        .{ .command = .host_settings, .args = &.{"--check"}, .want = .{ .check = .layered } },
        .{ .command = .host_settings, .args = &.{ "--check", "--set", "a=1" }, .want = .{ .check = .layered } },
        .{ .command = .host_settings, .args = &.{ "--check", handoff_check }, .want = .{ .check = .frozen } },
        .{ .command = .host_settings, .args = &.{handoff_check}, .want = .{ .refuse_private_protocol = .check } },
        .{ .command = .host_settings, .args = &.{ "--paths", handoff_check }, .want = .{ .refuse_private_protocol = .check } },
        .{ .command = .host_settings, .args = &.{ handoff_input, "0" }, .want = .{ .refuse_private_protocol = .check } },
        .{ .command = .host_settings, .args = &.{ "--check", handoff_input, "0" }, .want = .{ .refuse_private_protocol = .check } },
        .{ .command = .host_settings, .args = &.{ "--check", handoff_check, handoff_input, "0" }, .want = .{ .refuse_private_protocol = .check } },
        .{ .command = .host_set, .args = &.{ "model.default", "\"gpt-5\"" }, .want = .{ .saved = .{ .attempt = .save, .edit = .{ .path = "model.default", .value = "\"gpt-5\"" } } } },
        .{ .command = .host_unset, .args = &.{"model.default"}, .want = .{ .saved = .{ .attempt = .save, .edit = .{ .path = "model.default", .value = null } } } },
    }) |row| {
        var storage: [2048]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var refusal: cli_args.Refusal = undefined;
        const parsed = try row.command.definition().parse(row.args, fixed.allocator(), &refusal);
        try std.testing.expectEqualDeep(row.want, of(row.command, &parsed));
    }
}
