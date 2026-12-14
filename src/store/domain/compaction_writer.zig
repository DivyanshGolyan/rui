const std = @import("std");
const codecs = @import("../../codecs.zig");
const provider_name = @import("../../provider_name.zig");
const replay_wire = @import("replay_wire.zig");
const store_schema = @import("../schema.zig");

pub fn instructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "(SELECT ci.compaction_instructions_content_id FROM session_revision ci WHERE ci.session_ref=" ++ session ++ " AND ci.revision=" ++ revision ++ ")";
}

pub fn hostCompactsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session_revision hc WHERE hc.session_ref=" ++ session ++ " AND hc.revision=" ++ revision ++ " AND " ++ revisionCompactsSql("hc") ++ ")";
}

fn revisionCompactsSql(comptime revision: []const u8) []const u8 {
    return "(" ++ revision ++ ".compaction_instructions_content_id IS NOT NULL OR " ++ revision ++ ".codec IN (" ++ summarizingCodecsSql() ++ "))";
}

fn hostCompacts(codec: provider_name.Codec, has_instructions: bool) bool {
    return has_instructions or codecs.summarizes(codec);
}

fn summarizingCodecsSql() []const u8 {
    comptime var out: []const u8 = "";
    inline for (std.meta.tags(provider_name.Codec)) |tag| {
        if (comptime codecs.summarizes(tag)) out = out ++ (if (out.len == 0) "" else ",") ++ "'" ++ @tagName(tag) ++ "'";
    }
    return out;
}

pub fn hostWrote(imported: bool, codec: ?provider_name.Codec, has_instructions: bool) bool {
    const revision_codec = codec orelse return imported;
    return imported or hostCompacts(revision_codec, has_instructions);
}

pub fn hostWroteSql(comptime base: []const u8) []const u8 {
    return "(" ++ base ++ ".import_ordinal IS NOT NULL OR " ++ hostCompactsSql(base ++ ".session_ref", base ++ ".settings_revision") ++ ")";
}

/// SQLite, MySQL: `codec IN (...)` is NULL when a LEFT JOIN found no revision row, where EXISTS reads false.
pub fn joinedHostWroteSql(comptime base: []const u8, comptime revision: []const u8) []const u8 {
    return "(" ++ base ++ ".import_ordinal IS NOT NULL OR coalesce(" ++ revisionCompactsSql(revision) ++ ",0))";
}

pub fn replaysSql(comptime base: []const u8, comptime producer: replay_wire.Side, comptime request: replay_wire.Side) []const u8 {
    return "(" ++ hostWroteSql(base) ++ " OR " ++ replay_wire.sameBindingSql(producer, request) ++ ")";
}

pub fn newestBaseSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "(SELECT selected.operation_id FROM model_call selected @index(model_call_compaction_bases) " ++
        "WHERE selected.session_ref=" ++ session ++ " AND selected.purpose=1 AND " ++
        store_schema.resolutionIs("selected.resolution_code", .compacted) ++ " AND selected.admission_position<" ++ boundary ++
        " ORDER BY selected.admission_position DESC LIMIT 1)";
}

pub fn itemKindSql(comptime base: []const u8) []const u8 {
    return itemKindOfSql(hostWroteSql(base));
}

pub fn joinedItemKindSql(comptime base: []const u8, comptime revision: []const u8) []const u8 {
    return itemKindOfSql(joinedHostWroteSql(base, revision));
}

fn itemKindOfSql(comptime host_wrote: []const u8) []const u8 {
    return "CASE WHEN " ++ host_wrote ++ " THEN 2 ELSE 4 END";
}

test "one rule says the Host writes a Session's compactions, and an import wrote the Operations it opened" {
    const session = comptime hostCompactsSql("s.session_ref", "s.revision");
    try std.testing.expectEqualStrings("EXISTS(SELECT 1 FROM session_revision hc WHERE hc.session_ref=s.session_ref AND hc.revision=s.revision AND " ++
        "(hc.compaction_instructions_content_id IS NOT NULL OR hc.codec IN ('anthropic-messages/1','open-responses/1','openai-chat-completions/1')))", session);
    for (std.enums.values(provider_name.Codec)) |codec| {
        try std.testing.expect(hostCompacts(codec, true));
        try std.testing.expectEqual(codec == .@"open-responses/1" or codec == .@"anthropic-messages/1" or codec == .@"openai-chat-completions/1", hostCompacts(codec, false));
    }
    const instructions = comptime hostCompactsSql("base.session_ref", "base.settings_revision");
    try std.testing.expectEqualStrings("(base.import_ordinal IS NOT NULL OR " ++ instructions ++ ")", comptime hostWroteSql("base"));
    try std.testing.expectEqualStrings("CASE WHEN (base.import_ordinal IS NOT NULL OR " ++ instructions ++ ") THEN 2 ELSE 4 END", comptime itemKindSql("base"));
    try std.testing.expectEqualStrings("CASE WHEN (base.import_ordinal IS NOT NULL OR coalesce((r.compaction_instructions_content_id IS NOT NULL OR " ++
        "r.codec IN ('anthropic-messages/1','open-responses/1','openai-chat-completions/1')),0)) THEN 2 ELSE 4 END", comptime joinedItemKindSql("base", "r"));
    for ([_]bool{ false, true }) |imported| for ([_]bool{ false, true }) |has_instructions| {
        try std.testing.expectEqual(imported, hostWrote(imported, null, has_instructions));
        for (std.enums.values(provider_name.Codec)) |codec| {
            try std.testing.expectEqual(imported or hostCompacts(codec, has_instructions), hostWrote(imported, codec, has_instructions));
        }
    };
}
