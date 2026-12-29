const std = @import("std");
const Runner = @import("tool_record.zig").Runner;

pub const Facts = struct {
    turn_id: u64,
    runner: ?Runner,
    held: ?[]const u8,
    stopped: bool,
    direct_stop: bool,
};

pub const Settlement = union(enum) {
    as_reported,
    stopped: []const u8,
};

pub const direct_stop_text = "Action was stopped.";

pub fn settle(facts: Facts, bound_turn: u64, claimant: ?[]const u8, result: []const u8) error{StaleActionAttemptBinding}!Settlement {
    if (facts.turn_id != bound_turn) return error.StaleActionAttemptBinding;
    if (facts.runner == .app) {
        const claimed = claimant orelse return error.StaleActionAttemptBinding;
        const held = facts.held orelse return error.StaleActionAttemptBinding;
        if (!std.mem.eql(u8, held, claimed)) return error.StaleActionAttemptBinding;
    } else if (claimant != null) return error.StaleActionAttemptBinding;
    if (facts.direct_stop) return .{ .stopped = direct_stop_text };
    if (!facts.stopped or facts.runner == .mcp) return .as_reported;
    const runner = facts.runner orelse return .{ .stopped = direct_stop_text };
    return .{ .stopped = runner.stoppedText(result) };
}

test "only the bound turn's attempt settles, and an app call only by the claimant holding it" {
    const handle = "claimant-1";
    const other = "claimant-2";
    const Row = struct { runner: ?Runner, turn_id: u64 = 7, held: ?[]const u8 = null, claimant: ?[]const u8 = null, settles: bool };
    const rows = [_]Row{
        .{ .runner = .bash, .settles = true },
        .{ .runner = .bash, .turn_id = 8, .settles = false },
        .{ .runner = .bash, .claimant = handle, .settles = false },
        .{ .runner = .bash, .held = handle, .settles = true },
        .{ .runner = .mcp, .claimant = handle, .settles = false },
        .{ .runner = null, .settles = true },
        .{ .runner = null, .claimant = handle, .settles = false },
        .{ .runner = .app, .held = handle, .claimant = handle, .settles = true },
        .{ .runner = .app, .held = handle, .claimant = handle, .turn_id = 6, .settles = false },
        .{ .runner = .app, .held = handle, .claimant = null, .settles = false },
        .{ .runner = .app, .held = null, .claimant = handle, .settles = false },
        .{ .runner = .app, .held = null, .claimant = null, .settles = false },
        .{ .runner = .app, .held = handle, .claimant = other, .settles = false },
        .{ .runner = .app, .held = handle, .claimant = "claimant-", .settles = false },
    };
    for (rows) |row| {
        const facts: Facts = .{ .turn_id = row.turn_id, .runner = row.runner, .held = row.held, .stopped = false, .direct_stop = false };
        if (row.settles) {
            try std.testing.expectEqual(Settlement.as_reported, try settle(facts, 7, row.claimant, "result"));
        } else try std.testing.expectError(error.StaleActionAttemptBinding, settle(facts, 7, row.claimant, "result"));
    }
}

test "a direct stop or a stopped turn cancels an attempt with its runner's words, except an MCP call's own result" {
    const runners = [_]?Runner{ null, .bash, .read_image, .github_pr_watch, .timer, .mcp, .app };
    for (runners) |runner| for ([_]bool{ false, true }) |stopped| for ([_]bool{ false, true }) |direct_stop| {
        const facts: Facts = .{ .turn_id = 1, .runner = runner, .held = "h", .stopped = stopped, .direct_stop = direct_stop };
        const claimant: ?[]const u8 = if (runner == .app) "h" else null;
        const settled = try settle(facts, 1, claimant, "the result");
        if (direct_stop) {
            try std.testing.expectEqualStrings(direct_stop_text, settled.stopped);
        } else if (!stopped or runner == .mcp) {
            try std.testing.expectEqual(Settlement.as_reported, settled);
        } else if (runner) |known| {
            try std.testing.expectEqualStrings(known.stoppedText("the result"), settled.stopped);
        } else try std.testing.expectEqualStrings(direct_stop_text, settled.stopped);
    };
    const words = [_]struct { Runner, []const u8 }{
        .{ .read_image, "Stopped before this image read completed." },
        .{ .github_pr_watch, "Stopped before this GitHub watch completed." },
        .{ .timer, "Stopped the recurring timer." },
        .{ .core, "Stopped during an MCP server operation. Check the server status before retrying." },
        .{ .app, "Stopped before the app returned a result." },
        .{ .bash, @import("action_text.zig").stopped_before_admission },
    };
    for (words) |word| {
        const claimant: ?[]const u8 = if (word[0] == .app) "h" else null;
        const settled = try settle(.{ .turn_id = 1, .runner = word[0], .held = "h", .stopped = true, .direct_stop = false }, 1, claimant, "ignored");
        try std.testing.expectEqualStrings(word[1], settled.stopped);
    }
    const direct_mcp = try settle(.{ .turn_id = 1, .runner = .mcp, .held = null, .stopped = true, .direct_stop = true }, 1, null, "the result");
    try std.testing.expectEqualStrings(direct_stop_text, direct_mcp.stopped);
}
