const std = @import("std");
const view = @import("overview_view.zig");
const new_session_selection = @import("new_session_selection.zig");
const handoff = @import("relaunch_handoff.zig");
const HostLaunch = @import("host_facts.zig").Launch;

const Self = @This();

store: []const u8,
workspace: []const u8,
home: []const u8,
directory: []const u8,
default: ?view.Default = null,
login_at: ?u64 = null,
sign_in: bool = false,
selectors: new_session_selection.Intent = .{},
open: ?view.Reference = null,
restoration: ?*const handoff.Payload = null,
launch: ?HostLaunch = null,

pub fn chatDefault(choice: ?new_session_selection.Binding) ?view.Default {
    const binding = choice orelse return null;
    return .{
        .provider = view.Provider.parse(binding.provider.slice()) orelse return null,
        .model = binding.model,
        .is_confirmed = binding.source == .confirmed,
    };
}

pub fn launchIntent(options: Self) view.LaunchIntent {
    if (options.open != null) return .explicit_session;
    if (options.restoration != null) return .restoring;
    if (options.selectors.namesBinding()) return .named;
    return .defaults;
}

test "launch intent maps the command line to one launch choice" {
    const payload: handoff.Payload = undefined;
    const selector_cases = [_]struct { provider: ?[]const u8, model: ?[]const u8 }{
        .{ .provider = null, .model = null },
        .{ .provider = "codex", .model = null },
        .{ .provider = null, .model = "gpt-6-luna" },
        .{ .provider = "codex", .model = "gpt-6-luna" },
    };
    for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |restore| for (selector_cases) |case| {
        const options: Self = .{
            .store = "/store",
            .workspace = "/work",
            .home = "/home",
            .directory = "/requests",
            .selectors = .{ .provider = case.provider, .model = case.model },
            .open = if (open) "abcdef".* else null,
            .restoration = if (restore) &payload else null,
        };
        const expected: view.LaunchIntent = if (open)
            .explicit_session
        else if (restore)
            .restoring
        else if (case.provider != null or case.model != null)
            .named
        else
            .defaults;
        try std.testing.expectEqual(expected, options.launchIntent());
    };
}
