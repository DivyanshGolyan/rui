//! Who writes a Session's compactions (#1650), as two questions with one owner each:
//! `hostCompactsSql` asks whether the Host writes the compactions of a Session at a settings revision, which is
//! whether that revision had compaction instructions; `hostWroteSql` asks who wrote the compaction an Operation
//! row already holds, which is the Host when an import wrote that Operation (#2081) or when its own settings
//! revision had instructions. A Host summary is a plain message, so it replays on any binding.
//! Every reader asks here, the settlement that accepts one output included, so who writes a Session's
//! compactions is one fact and not two.
const std = @import("std");
const replay_wire = @import("replay_wire.zig");

/// The compaction instructions content in effect at `revision`, NULL when none or cleared.
pub fn instructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "(SELECT ci.compaction_instructions_content_id FROM session_revision ci WHERE ci.session_ref=" ++ session ++ " AND ci.revision=" ++ revision ++ ")";
}

/// Whether the Host writes the compactions of the Session `session` at settings revision `revision`: that revision
/// had compaction instructions. The question a reader asks with no compaction Operation in hand.
pub fn hostCompactsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return instructionsSql(session, revision) ++ " IS NOT NULL";
}

/// Whether the Host wrote the compaction the Operation row `base` holds: an import wrote that Operation, so its
/// summary is the imported plain text, or its settings revision had compaction instructions.
pub fn hostWroteSql(comptime base: []const u8) []const u8 {
    return "(" ++ base ++ ".import_ordinal IS NOT NULL OR " ++ hostCompactsSql(base ++ ".session_ref", base ++ ".settings_revision") ++ ")";
}

/// Whether the base Operation `base`, whose binding is `producer`, replays into `request`: a Host summary replays on any binding.
pub fn replaysSql(comptime base: []const u8, comptime producer: replay_wire.Side, comptime request: replay_wire.Side) []const u8 {
    return "(" ++ hostWroteSql(base) ++ " OR " ++ replay_wire.sameBindingSql(producer, request) ++ ")";
}

/// The item kind that carries the base `base`: a Host summary is a message (2), a provider's compaction its own item (4).
pub fn itemKindSql(comptime base: []const u8) []const u8 {
    return "CASE WHEN " ++ hostWroteSql(base) ++ " THEN 2 ELSE 4 END";
}

test "one rule says the Host writes a Session's compactions, and an import wrote the Operations it opened" {
    // A Session's own question names its columns; the Operation's question is read under its join alias.
    const session = comptime hostCompactsSql("s.session_ref", "s.revision");
    try std.testing.expectEqualStrings(comptime instructionsSql("s.session_ref", "s.revision") ++ " IS NOT NULL", session);
    const instructions = comptime hostCompactsSql("base.session_ref", "base.settings_revision");
    try std.testing.expectEqualStrings("(base.import_ordinal IS NOT NULL OR " ++ instructions ++ ")", comptime hostWroteSql("base"));
    // What the rule decides: the item kind the base's summary is stored and replayed as.
    try std.testing.expectEqualStrings("CASE WHEN (base.import_ordinal IS NOT NULL OR " ++ instructions ++ ") THEN 2 ELSE 4 END", comptime itemKindSql("base"));
}
