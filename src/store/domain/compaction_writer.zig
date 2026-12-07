//! Who writes a Session's compactions (#1650): the Host, when the Operation's settings revision had compaction
//! instructions, else the provider. A Host summary is a plain message, so it replays on any binding.
const replay_wire = @import("replay_wire.zig");

/// The compaction instructions content in effect at `revision`: the latest change at or before it, NULL when none or cleared.
pub fn instructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "(SELECT ci.content_id FROM session_compaction_instructions ci WHERE ci.session_ref=" ++ session ++ " AND ci.revision<=" ++ revision ++ " ORDER BY ci.revision DESC LIMIT 1)";
}

/// Whether the compaction Operation `base` was written by the Host: its settings revision had compaction instructions.
pub fn hostWrittenSql(comptime base: []const u8) []const u8 {
    return "(" ++ instructionsSql(base ++ ".session_ref", base ++ ".settings_revision") ++ " IS NOT NULL)";
}

/// Whether the base Operation `base`, whose binding is `producer`, replays into `request`: a Host summary replays on any binding.
pub fn replaysSql(comptime base: []const u8, comptime producer: replay_wire.Side, comptime request: replay_wire.Side) []const u8 {
    return "(" ++ hostWrittenSql(base) ++ " OR " ++ replay_wire.sameBindingSql(producer, request) ++ ")";
}

/// The item kind that carries the base `base`: a Host summary is a message (2), a provider's compaction its own item (4).
pub fn itemKindSql(comptime base: []const u8) []const u8 {
    return "CASE WHEN " ++ hostWrittenSql(base) ++ " THEN 2 ELSE 4 END";
}
