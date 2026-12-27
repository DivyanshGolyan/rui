const std = @import("std");
const codecs = @import("../../codecs.zig");
const provider_name = @import("../../provider_name.zig");
const Field = @import("content.zig").Field;
const replay_wire = @import("replay_wire.zig");
const store_schema = @import("../schema.zig");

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

/// SQLite, MySQL: `codec IN (...)` is NULL when a LEFT JOIN found no `joined_revision` row, where EXISTS reads false.
pub fn hostWroteSql(comptime base: []const u8, comptime joined_revision: ?[]const u8) []const u8 {
    const compacts = if (joined_revision) |revision| "coalesce(" ++ revisionCompactsSql(revision) ++ ",0)" else hostCompactsSql(base ++ ".session_ref", base ++ ".settings_revision");
    return "(" ++ base ++ ".import_ordinal IS NOT NULL OR " ++ compacts ++ ")";
}

pub fn newestBaseSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "(SELECT selected.operation_id FROM model_call selected @index(model_call_compaction_bases) " ++
        "WHERE selected.session_ref=" ++ session ++ " AND selected.purpose=1 AND " ++
        store_schema.resolutionIs("selected.resolution_code", .compacted) ++ " AND selected.admission_position<" ++ boundary ++
        " ORDER BY selected.admission_position DESC LIMIT 1)";
}

pub fn itemKindSql(comptime base: []const u8, comptime joined_revision: ?[]const u8) []const u8 {
    return "CASE WHEN " ++ hostWroteSql(base, joined_revision) ++ " THEN 2 ELSE 4 END";
}

pub fn Replay(comptime base: []const u8, comptime revision: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) type {
    const same_binding = replay_wire.sameBindingSql(replay_wire.revisionSide(revision), request);
    return struct {
        pub const compatible = "(" ++ hostWroteSql(base, revision) ++ " OR " ++ same_binding ++ ")";
        pub const returned_effort = "CASE WHEN settings_bag.byte_length>0 THEN " ++ base ++ ".returned_effort END";
        pub const columns = "anchor.session_position AS anchor_position,settings_entry.session_position AS update_position," ++ returned_effort ++ " AS returned_effort,";
        pub const joins = "LEFT JOIN model_output_item anchor_item ON anchor_item.operation_id=" ++ base ++ ".operation_id " ++
            "AND anchor_item.item_ordinal=(SELECT CASE WHEN count(*)=1 THEN min(candidate.item_ordinal) END FROM model_output_item candidate @index(model_output_compaction_anchor) " ++
            "WHERE candidate.operation_id=" ++ base ++ ".operation_id AND candidate.item_kind=" ++ itemKindSql(base, revision) ++ ") " ++
            "AND " ++ Field.stored("coalesce(anchor_item.extras_content_id,anchor_item.message_content_id)") ++ " " ++
            "LEFT JOIN conversation_entry anchor @index(conversation_entry_item) ON anchor.source_operation_id=anchor_item.operation_id AND anchor.source_item_ordinal=anchor_item.item_ordinal " ++
            "AND anchor.session_ref=" ++ base ++ ".session_ref AND anchor.session_ref=anchor_item.session_ref AND anchor.session_position=anchor_item.session_position " ++
            "AND anchor.session_position>" ++ base ++ ".admission_position AND anchor.session_position<" ++ boundary ++ " " ++
            "LEFT JOIN model_output_item settings_item ON settings_item.operation_id=anchor.source_operation_id " ++
            "AND settings_item.item_ordinal=anchor.source_item_ordinal+1 AND anchor_item.item_kind=4 AND settings_item.item_kind=10 AND " ++ same_binding ++ " " ++
            "LEFT JOIN conversation_entry settings_entry @index(conversation_entry_item) ON settings_entry.source_operation_id=settings_item.operation_id " ++
            "AND settings_entry.source_item_ordinal=settings_item.item_ordinal " ++
            "AND settings_entry.session_ref=anchor.session_ref AND settings_entry.session_ref=settings_item.session_ref AND settings_entry.session_position=settings_item.session_position " ++
            "AND settings_entry.session_position>anchor.session_position AND settings_entry.session_position<" ++ boundary ++ " " ++
            Field.join("settings_bag", "CASE WHEN settings_entry.source_item_ordinal IS NOT NULL THEN settings_item.extras_content_id END");
    };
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
    try std.testing.expectEqualStrings("(base.import_ordinal IS NOT NULL OR " ++ instructions ++ ")", comptime hostWroteSql("base", null));
    try std.testing.expectEqualStrings("CASE WHEN (base.import_ordinal IS NOT NULL OR " ++ instructions ++ ") THEN 2 ELSE 4 END", comptime itemKindSql("base", null));
    try std.testing.expectEqualStrings("CASE WHEN (base.import_ordinal IS NOT NULL OR coalesce((r.compaction_instructions_content_id IS NOT NULL OR " ++
        "r.codec IN ('anthropic-messages/1','open-responses/1','openai-chat-completions/1')),0)) THEN 2 ELSE 4 END", comptime itemKindSql("base", "r"));
    for ([_]bool{ false, true }) |imported| for ([_]bool{ false, true }) |has_instructions| {
        try std.testing.expectEqual(imported, hostWrote(imported, null, has_instructions));
        for (std.enums.values(provider_name.Codec)) |codec| {
            try std.testing.expectEqual(imported or hostCompacts(codec, has_instructions), hostWrote(imported, codec, has_instructions));
        }
    };
}
