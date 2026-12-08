//! Who writes a Session's compactions (#1650): the Host, when the Operation's settings revision had compaction
//! instructions, else the provider. A Host summary is a plain message, so it replays on any binding.
//! Every reader of that rule asks here, the settlement that accepts one output included, so a Session whose
//! compactions the Host writes is one fact and not two.
const std = @import("std");
const replay_wire = @import("replay_wire.zig");

/// The compaction instructions content in effect at `revision`: the latest change at or before it, NULL when none or cleared.
pub fn instructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "(SELECT ci.content_id FROM session_compaction_instructions ci WHERE ci.session_ref=" ++ session ++ " AND ci.revision<=" ++ revision ++ " ORDER BY ci.revision DESC LIMIT 1)";
}

/// Whether the Host writes the compaction of an Operation whose Session is `session` and settings revision
/// `revision`: that revision had compaction instructions. The rule itself, for a reader that names its own columns.
pub fn hostWritesSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return instructionsSql(session, revision) ++ " IS NOT NULL";
}

/// Whether the compaction Operation `base` was written by the Host: its settings revision had compaction instructions.
pub fn hostWrittenSql(comptime base: []const u8) []const u8 {
    return "(" ++ hostWritesSql(base ++ ".session_ref", base ++ ".settings_revision") ++ ")";
}

/// Whether the base Operation `base`, whose binding is `producer`, replays into `request`: a Host summary replays on any binding.
pub fn replaysSql(comptime base: []const u8, comptime producer: replay_wire.Side, comptime request: replay_wire.Side) []const u8 {
    return "(" ++ hostWrittenSql(base) ++ " OR " ++ replay_wire.sameBindingSql(producer, request) ++ ")";
}

/// The item kind that carries the base `base`: a Host summary is a message (2), a provider's compaction its own item (4).
pub fn itemKindSql(comptime base: []const u8) []const u8 {
    return "CASE WHEN " ++ hostWrittenSql(base) ++ " THEN 2 ELSE 4 END";
}

test "one rule says the Host writes a Session's compactions, for the Operation settling and the base replaying" {
    // The Operation being settled names its own columns; the base is read under its join alias.
    const settling = comptime hostWritesSql("o.session_ref", "o.settings_revision");
    try std.testing.expectEqualStrings(
        "(SELECT ci.content_id FROM session_compaction_instructions ci WHERE ci.session_ref=o.session_ref AND ci.revision<=o.settings_revision ORDER BY ci.revision DESC LIMIT 1) IS NOT NULL",
        settling,
    );
    const base = comptime hostWritesSql("base.session_ref", "base.settings_revision");
    try std.testing.expectEqualStrings("(" ++ base ++ ")", comptime hostWrittenSql("base"));
    // What the rule decides: the item kind the base's summary is stored and replayed as.
    try std.testing.expectEqualStrings("CASE WHEN (" ++ base ++ ") THEN 2 ELSE 4 END", comptime itemKindSql("base"));
}
