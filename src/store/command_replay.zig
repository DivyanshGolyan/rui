const std = @import("std");
const cli_value = @import("../cli_value.zig");
const SkillsReloadStatus = @import("../mutation_answer.zig").SkillsReloadStatus;

// MySQL: JSON text it builds has a space after each colon and comma.
const widest_reply = "{\"v\": 1, \"selection\": \"background\", \"position\": 18446744073709551615}";
pub const max_stored_reply_bytes = widest_reply.len;

pub fn codeOf(kind: cli_value.CommandKind) u8 {
    return switch (kind) {
        .configure => 1,
        .message => 2,
        .session_stop => 3,
        .model_interruption => 4,
        .permission_decision => 5,
        .session_archive => 6,
        .session_pin => 7,
        .action_background => 8,
        .action_stop => 9,
        .session_retry => 10,
    };
}
pub fn kindOf(code: u8) ?cli_value.CommandKind {
    for (std.enums.values(cli_value.CommandKind)) |candidate| {
        if (codeOf(candidate) == code) return candidate;
    }
    return null;
}

pub const Saved = struct {
    kind: cli_value.CommandKind,
    target: []const u8,
    digest: [32]u8,
    accepted: bool,
    code: []const u8,
};
pub fn Replay(comptime Rejection: type) type {
    return union(enum) { fresh, conflict, accepted, rejected: Rejection };
}
pub fn classify(
    comptime Rejection: type,
    saved: ?Saved,
    kind: cli_value.CommandKind,
    target: []const u8,
    digest: *const [32]u8,
) error{CorruptStore}!Replay(Rejection) {
    const existing = saved orelse return .fresh;
    if (existing.kind != kind or (!((kind == .configure or kind == .message) and target.len == 0) and !std.mem.eql(u8, existing.target, target)) or
        !std.mem.eql(u8, &existing.digest, digest)) return .conflict;
    if (existing.accepted) return .accepted;
    return .{ .rejected = rejectionOf(Rejection, existing.code) orelse return error.CorruptStore };
}

pub fn skillsCode(status: SkillsReloadStatus) []const u8 {
    return switch (status) {
        .reloaded => "skills_reloaded",
        .unchanged => "skills_unchanged",
    };
}

pub fn skillsOf(code: []const u8) ?SkillsReloadStatus {
    for (std.enums.values(SkillsReloadStatus)) |status| if (std.mem.eql(u8, skillsCode(status), code)) return status;
    return null;
}

pub fn owesChoice(created: bool, reloads_skills: bool) bool {
    return !created and !reloads_skills;
}

const renamed_codes = [_]struct { saved: []const u8, current: []const u8 }{
    .{ .saved = "unsupported_provider", .current = "unknown_connection" },
    .{ .saved = "provider_is_immutable", .current = "connection_is_immutable" },
};

fn rejectionOf(comptime Rejection: type, code: []const u8) ?Rejection {
    if (std.meta.stringToEnum(Rejection, code)) |tag| return tag;
    for (renamed_codes) |rename| if (std.mem.eql(u8, rename.saved, code)) return std.meta.stringToEnum(Rejection, rename.current);
    return null;
}

test "a refusal saved under a renamed code replays as its current name" {
    const Current = enum { unknown_connection, connection_is_immutable, other };
    const digest: [32]u8 = @splat(7);
    inline for (.{ cli_value.CommandKind.configure, cli_value.CommandKind.message }) |kind| {
        for (renamed_codes) |rename| {
            const saved: Saved = .{ .kind = kind, .target = "", .digest = digest, .accepted = false, .code = rename.saved };
            const replay = try classify(Current, saved, kind, "", &digest);
            try std.testing.expectEqual(std.meta.stringToEnum(Current, rename.current).?, replay.rejected);
        }
        const unknown: Saved = .{ .kind = kind, .target = "", .digest = digest, .accepted = false, .code = "never_a_code" };
        try std.testing.expectError(error.CorruptStore, classify(Current, unknown, kind, "", &digest));
    }
}

const TestRejection = enum { missing, stale };
const Outcome = union(enum) { fresh, conflict, accepted, rejected: TestRejection, corrupt };

fn outcomeOf(result: error{CorruptStore}!Replay(TestRejection)) Outcome {
    const replay = result catch return .corrupt;
    return switch (replay) {
        .fresh => .fresh,
        .conflict => .conflict,
        .accepted => .accepted,
        .rejected => |tag| .{ .rejected = tag },
    };
}

fn expectedOutcome(s: Saved, kind: cli_value.CommandKind, target: []const u8, digest: *const [32]u8) Outcome {
    if (s.kind != kind) return .conflict;
    const skips_target = (kind == .configure or kind == .message) and target.len == 0;
    if (!skips_target and !std.mem.eql(u8, s.target, target)) return .conflict;
    if (!std.mem.eql(u8, &s.digest, digest)) return .conflict;
    if (s.accepted) return .accepted;
    if (std.meta.stringToEnum(TestRejection, s.code)) |tag| return .{ .rejected = tag };
    return .corrupt;
}

test "SH-98 one key answers once" {
    const kinds = std.enums.values(cli_value.CommandKind);
    const saved_targets = [_][]const u8{ "session", "" };
    const incoming_targets = [_][]const u8{ "session", "other", "" };
    const codes = [_][]const u8{ "stale", "missing", "bogus" };
    const digests = [_][32]u8{ @splat(7), @splat(8) };

    var fresh: usize = 0;
    for (kinds) |kind| for (incoming_targets) |target| for (&digests) |*digest| {
        try std.testing.expectEqual(Outcome.fresh, outcomeOf(classify(TestRejection, null, kind, target, digest)));
        fresh += 1;
    };
    try std.testing.expectEqual(@as(usize, 60), fresh);

    const Tag = std.meta.Tag(Outcome);
    var tally: [std.enums.values(Tag).len]usize = @splat(0);
    for (kinds) |saved_kind| for (saved_targets) |saved_target| for (&digests) |*saved_digest|
        for ([_]bool{ false, true }) |accepted| for (codes) |code| {
            const saved: Saved = .{ .kind = saved_kind, .target = saved_target, .digest = saved_digest.*, .accepted = accepted, .code = code };
            for (kinds) |kind| for (incoming_targets) |target| for (&digests) |*digest| {
                const got = outcomeOf(classify(TestRejection, saved, kind, target, digest));
                try std.testing.expectEqual(expectedOutcome(saved, kind, target, digest), got);
                tally[@backingInt(std.meta.activeTag(got))] += 1;
            };
        };
    try std.testing.expectEqual(@as(usize, 14136), tally[@backingInt(Tag.conflict)]);
    try std.testing.expectEqual(@as(usize, 132), tally[@backingInt(Tag.accepted)]);
    try std.testing.expectEqual(@as(usize, 88), tally[@backingInt(Tag.rejected)]);
    try std.testing.expectEqual(@as(usize, 44), tally[@backingInt(Tag.corrupt)]);
    try std.testing.expectEqual(@as(usize, 0), tally[@backingInt(Tag.fresh)]);

    const saved_configure: Saved = .{ .kind = .configure, .target = "session", .digest = digests[0], .accepted = true, .code = "" };
    try std.testing.expectEqual(Outcome.accepted, outcomeOf(classify(TestRejection, saved_configure, .configure, "", &digests[0])));
    try std.testing.expectEqual(Outcome.conflict, outcomeOf(classify(TestRejection, saved_configure, .configure, "other", &digests[0])));
    const saved_stop: Saved = .{ .kind = .session_stop, .target = "session", .digest = digests[0], .accepted = true, .code = "" };
    try std.testing.expectEqual(Outcome.conflict, outcomeOf(classify(TestRejection, saved_stop, .session_stop, "", &digests[0])));

    var kind_count: usize = 0;
    for (0..256) |byte| {
        if (kindOf(@intCast(byte))) |kind| {
            try std.testing.expectEqual(@as(u8, @intCast(byte)), codeOf(kind));
            kind_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 10), kind_count);
    try std.testing.expectEqual(@as(u8, 1), codeOf(.configure));
    try std.testing.expectEqual(@as(u8, 9), codeOf(.action_stop));
    try std.testing.expectEqual(@as(?cli_value.CommandKind, null), kindOf(0));
    try std.testing.expectEqual(@as(?cli_value.CommandKind, null), kindOf(11));
}

test "an accepted configure answers with its saved choice only as a revision that reloaded no skills, and a reload saves its status as its code" {
    const codes = [_]struct { []const u8, ?SkillsReloadStatus }{
        .{ "skills_reloaded", .reloaded },
        .{ "skills_unchanged", .unchanged },
        .{ "", null },
        .{ "skills", null },
        .{ "skills_reloaded ", null },
        .{ "Skills_Reloaded", null },
        .{ "missing_settings", null },
    };
    for (codes) |row| try std.testing.expectEqual(row[1], skillsOf(row[0]));
    for (std.enums.values(SkillsReloadStatus)) |status| try std.testing.expectEqual(@as(?SkillsReloadStatus, status), skillsOf(skillsCode(status)));
    const choices = [_]struct { bool, bool, bool }{
        .{ false, false, true },
        .{ false, true, false },
        .{ true, false, false },
        .{ true, true, false },
    };
    for (choices) |row| try std.testing.expectEqual(row[2], owesChoice(row[0], row[1]));
}
