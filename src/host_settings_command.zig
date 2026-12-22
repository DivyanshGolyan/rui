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
    edit_document,
    check: Check,
    saved: Saved,
};

pub fn of(command: cli_args.Command, parsed: *const cli_args.Parsed) Plan {
    const shows = command == .host_settings;
    const attempt: start_report.Attempt = if (shows) .check else .save;
    if (parsed.has(settings_handoff.input_option) or (parsed.has(settings_handoff.check_option) and !parsed.has("check"))) return .{ .refuse_private_protocol = attempt };
    if (shows and parsed.has("edit")) return .edit_document;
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
        .{ .command = .host_settings, .args = &.{ "--store", "/s", "--edit" }, .want = .edit_document },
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

pub fn editor(visual: ?[]const u8, fallback: ?[]const u8) []const u8 {
    for ([_]?[]const u8{ visual, fallback }) |option| {
        const command = std.mem.trim(u8, option orelse continue, " \t");
        if (command.len != 0) return command;
    }
    return "vi";
}

pub const Document = struct {
    original: ?[]const u8,

    pub fn initial(self: Document) []const u8 {
        return self.original orelse "{}";
    }

    const Event = union(enum) {
        editor_succeeded: bool,
        draft: []const u8,
        invalid: bool,
        answer: ?[]const u8,
    };
    pub const Effect = union(enum) { open, editor_failed, read, unchanged, validate: []const u8, ask, refuse: ?start_report.Attempt };

    pub fn step(self: Document, event: Event) Effect {
        return switch (event) {
            .editor_succeeded => |success| if (success) .read else .editor_failed,
            .draft => |bytes| if (std.mem.eql(u8, self.initial(), bytes)) .unchanged else .{ .validate = bytes },
            .invalid => |interactive| if (interactive) .ask else .{ .refuse = .save },
            .answer => |line| {
                const answer = std.mem.trim(u8, line orelse return .{ .refuse = null }, " \t\r");
                return if (answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes")) .open else .{ .refuse = null };
            },
        };
    }

    pub const Replacement = struct {
        document: Document,
        bytes: []const u8,

        pub fn apply(self: Replacement, current: ?[]const u8) !?[]const u8 {
            if (self.document.original) |original| {
                if (!std.mem.eql(u8, original, current orelse return error.ContentChanged)) return error.ContentChanged;
            } else if (current != null) return error.ContentChanged;
            return self.bytes;
        }
    };
};

test "host settings document edit chooses the editor, retries only on consent and protects the original revision" {
    try std.testing.expectEqualStrings("code --wait", editor("code --wait", "nano"));
    try std.testing.expectEqualStrings("nano", editor("", "nano"));
    try std.testing.expectEqualStrings("vi", editor(null, null));
    const doc: Document = .{ .original = null };
    for ([_]struct { event: Document.Event, want: Document.Effect }{
        .{ .event = .{ .editor_succeeded = false }, .want = .editor_failed },
        .{ .event = .{ .editor_succeeded = true }, .want = .read },
        .{ .event = .{ .draft = "{}" }, .want = .unchanged },
        .{ .event = .{ .draft = "{}\n" }, .want = .{ .validate = "{}\n" } },
        .{ .event = .{ .invalid = false }, .want = .{ .refuse = .save } },
        .{ .event = .{ .invalid = true }, .want = .ask },
        .{ .event = .{ .answer = "" }, .want = .open },
        .{ .event = .{ .answer = "Y" }, .want = .open },
        .{ .event = .{ .answer = "yes" }, .want = .open },
        .{ .event = .{ .answer = "n" }, .want = .{ .refuse = null } },
        .{ .event = .{ .answer = null }, .want = .{ .refuse = null } },
    }) |row| try std.testing.expectEqualDeep(row.want, doc.step(row.event));
    const revisions = [_]?[]const u8{ null, "{}", "{}\n" };
    for (revisions, 0..) |before, i| {
        const change: Document.Replacement = .{ .document = .{ .original = before }, .bytes = "{ }" };
        for (revisions, 0..) |now, j| {
            if (i == j) try std.testing.expectEqualStrings(change.bytes, (try change.apply(now)).?) else try std.testing.expectError(error.ContentChanged, change.apply(now));
        }
    }
}
