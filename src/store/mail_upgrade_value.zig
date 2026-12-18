pub const confirms = "(t.outcome_code='cancelled' AND EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=t.turn_id AND st.parent_caused=1))";
const std = @import("std");

pub fn Encoding(comptime mysql: bool) type {
    return struct {
        pub const payload = if (mysql) "head" else "payload";
        pub const literal = if (mysql) "BINARY" else "BLOB";

        pub fn join(comptime parts: anytype) []const u8 {
            var result_sql: []const u8 = if (mysql) "CONCAT(" else "(";
            for (parts, 0..) |part, i| result_sql = result_sql ++ (if (i == 0) "" else if (mysql) "," else "||") ++ part;
            return result_sql ++ ")";
        }

        pub fn blob(comptime expression: []const u8) []const u8 {
            return "CAST(" ++ expression ++ " AS " ++ literal ++ ")";
        }

        pub fn hash(comptime expression: []const u8) []const u8 {
            if (mysql) return "UNHEX(SHA2(" ++ expression ++ ",256))";
            return "rui_upgrade_sha256(" ++ expression ++ ")";
        }

        pub const digest = hash(join(.{ "X'000000000000000e'", "'rui/content/v1'", "body" }));

        fn little(comptime value: []const u8, comptime width: usize) []const u8 {
            @setEvalBranchQuota(200000);
            if (mysql) return std.fmt.comptimePrint("REVERSE(UNHEX(LPAD(HEX({s}),{d},'0')))", .{ value, width * 2 });
            var args: []const u8 = "";
            const shift = [_][]const u8{ "0", "8", "16", "24", "32", "40", "48", "56" };
            for (shift[0..width]) |bits| args = args ++ ",((" ++ value ++ ")>>" ++ bits ++ ")&255";
            return "unhex(printf('" ++ "%02x%02x%02x%02x%02x%02x%02x%02x"[0 .. 4 * width] ++ "'" ++ args ++ "))";
        }

        fn id(comptime field: []const u8) []const u8 {
            return little(field, 8);
        }

        fn optional(comptime field: []const u8, comptime encoded: []const u8) []const u8 {
            return "CASE WHEN " ++ field ++ " IS NULL THEN X'00' ELSE " ++ join(.{ "X'01'", encoded }) ++ " END";
        }

        fn sized(comptime field: []const u8) []const u8 {
            return join(.{ little("length(" ++ blob(field) ++ ")", 4), field });
        }

        fn text(comptime field: []const u8) []const u8 {
            return optional(field, sized(field));
        }

        pub const stop = blob(join(.{ "X'021700'", "q.origin_ref", id("q.origin_seq"), id("q.cause_position"), "CASE WHEN broadcast.old_id IS NULL THEN X'01' ELSE X'00' END" }));
        pub const owed = "CASE WHEN q.since IS NULL THEN X'010000' ELSE " ++ blob(join(.{ "X'030800'", id("q.since") })) ++ " END";
        pub const gone = blob(join(.{ "X'040800'", id("q.old_id") }));
        const binding = join(.{ id("q.turn_id"), id("q.parent_operation_id"), id("q.cause_position") });
        pub const message = blob(join(.{ "X'02490001'", binding, id("c.content_id"), id("c.byte_length"), "c.digest" }));

        fn refusal() []const u8 {
            var cases: []const u8 = "CASE q.code WHEN '' THEN X'00'";
            for (std.meta.fieldNames(enum { unknown_session, session_archiving, session_importing, command_key_taken, skill_file_unavailable, skill_file_too_large, skill_text_invalid }), 0..) |name, i| {
                cases = cases ++ std.fmt.comptimePrint(" WHEN '{s}' THEN X'01{x:0>2}'", .{ name, i });
            }
            return cases ++ " END";
        }

        pub const answer = blob(join(.{
            "X'02'",              little("35+(q.code<>'')+CASE WHEN q.diagnostic IS NULL THEN 0 ELSE 4+length(q.diagnostic) END", 2),
            "X'02'",              id("q.old_id"),
            binding,              refusal(),
            text("q.diagnostic"),
        }));

        pub const result = blob(join(.{
            "X'01'",                                   "t.session_ref",                                                                   id("s.birth_id"),                 id("t.operation_id"),                           id("t.turn_id"),               id("t.outcome_at"),               id("m.admitted_at"),
            sized("t.outcome_code"),                   optional("t.outcome_content_id", id("t.outcome_content_id")),                      optional("c.digest", "c.digest"), optional("c.byte_length", id("c.byte_length")), text("t.outcome_report_code"), text("t.outcome_report_message"), little("t.outcome_report_code_cut", 1),
            little("t.outcome_report_message_cut", 1), little("EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=t.turn_id)", 1), little(confirms, 1),
        }));

        pub const approval = blob(join(.{
            "X'01'",                "a.session_ref",                id("s.birth_id"),     id("a.action_id"),      id("a.parent_operation_id"), id("a.call_ordinal"),    id("a.approval_position"), id("a.created_at"),
            sized("n." ++ payload), text("nullif(tool.server,'')"), text("i.call_label"), text("i.call_subject"), "X'01'",                     id("i.name_content_id"), "X'01'",                   id("i.call_id_content_id"),
            "X'01'",                id("i.arguments_content_id"),   "i.field_metadata",
        }));
    };
}
