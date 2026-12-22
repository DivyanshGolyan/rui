const std = @import("std");
const codecs = @import("../../codecs.zig");
const Codec = @import("../../provider_name.zig").Codec;
const replay_wire = @import("replay_wire.zig");
const compaction_writer = @import("compaction_writer.zig");
const replay_recipe = @import("../../replay_recipe.zig");

fn refusedSql(comptime operation: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session_revision refusal WHERE refusal.session_ref=" ++ operation ++ ".session_ref AND refusal.revision=" ++ operation ++ ".effort_source_revision AND refusal.refused_operation_id=" ++ operation ++ ".operation_id)";
}

pub fn effectiveSql(comptime operation: []const u8) []const u8 {
    return "CASE WHEN " ++ refusedSql(operation) ++ " THEN " ++ operation ++ ".previous_reasoning_effort ELSE " ++ operation ++ ".reasoning_effort END";
}

pub fn emittedSql(comptime operation: []const u8) []const u8 {
    return operation ++ ".effort_update=1 AND NOT " ++ refusedSql(operation);
}

pub fn refusalEligibleSql(comptime operation: []const u8) []const u8 {
    return "(" ++ emittedSql(operation) ++ ") AND " ++ operation ++ ".effort_source_revision>1 AND NOT @same(" ++ operation ++ ".reasoning_effort," ++ operation ++ ".previous_reasoning_effort) AND NOT EXISTS(SELECT 1 FROM session_revision source_refusal WHERE source_refusal.session_ref=" ++ operation ++ ".session_ref AND source_refusal.revision=" ++ operation ++ ".effort_source_revision AND source_refusal.refused_operation_id IS NOT NULL)";
}

fn onBindingSql(comptime call: []const u8, comptime session: []const u8, comptime request: replay_wire.Side) []const u8 {
    const model = call ++ "_model";
    return " FROM model_call " ++ call ++ " @index(model_call_admission) WHERE " ++ call ++ ".session_ref=" ++ session ++
        " AND (SELECT 1 FROM session_revision " ++ model ++ " WHERE " ++ model ++ ".session_ref=" ++ call ++ ".session_ref AND " ++ model ++ ".revision=" ++ call ++ ".settings_revision AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide(model), request) ++ ") IS NOT NULL";
}

const first_order = " ORDER BY first.session_ref,first.admission_position LIMIT 1";

fn priorSql(comptime projection: []const u8, comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return "(SELECT " ++ projection ++ onBindingSql("prior_effort", session, request) ++ " AND prior_effort.admission_position<" ++ boundary ++
        " ORDER BY prior_effort.session_ref DESC,prior_effort.admission_position DESC LIMIT 1)";
}

fn previousSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return priorSql(effectiveSql("prior_effort"), session, boundary, request);
}

pub fn sourceOverrideSql(comptime session: []const u8, comptime source: []const u8) []const u8 {
    return "(SELECT CASE WHEN choice.refused_operation_id IS NOT NULL THEN refused.previous_effort_override ELSE choice.reasoning_effort END FROM session_revision choice LEFT JOIN model_call refused ON refused.operation_id=choice.refused_operation_id AND refused.session_ref=choice.session_ref WHERE choice.session_ref=" ++ session ++ " AND choice.revision=" ++ source ++ ")";
}

fn previousOverrideSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return priorSql(sourceOverrideSql("prior_effort.session_ref", "prior_effort.effort_source_revision"), session, boundary, request);
}

pub fn choiceRevisionSql(comptime revision: []const u8) []const u8 {
    return "(SELECT intent.effort_source_revision FROM session_revision intent WHERE intent.session_ref=" ++ revision ++ ".session_ref AND intent.revision=" ++ revision ++ ".revision)";
}

pub fn beforeSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side, comptime own_floor: []const u8, comptime first_effort: []const u8) []const u8 {
    return beforeWithBaseSql(session, boundary, request, own_floor, first_effort, compaction_writer.newestBaseSql(session, boundary));
}

fn carriesEffortSql(comptime codec: []const u8) []const u8 {
    comptime var list: []const u8 = "";
    inline for (std.meta.tags(Codec)) |tag| {
        if (comptime codecs.carriesEffort(tag)) list = list ++ (if (list.len == 0) "" else ",") ++ "'" ++ @tagName(tag) ++ "'";
    }
    return codec ++ " IN (" ++ list ++ ")";
}

fn beforeWithBaseSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side, comptime own_floor: []const u8, comptime first_effort: []const u8, comptime base: []const u8) []const u8 {
    const same = compaction_writer.replaysSql("effort_base", replay_wire.revisionSide("effort_base_model"), request);
    const floor = replay_recipe.Recipe.floorSql(same, "effort_base.history_floor", own_floor);
    const anchor = replay_recipe.Recipe.anchorSql(same, "(SELECT min(anchor.session_position) FROM model_output_item anchor @index(model_output_compaction_anchor) WHERE anchor.operation_id=effort_base.operation_id AND anchor.session_ref=" ++ session ++ " AND anchor.session_position>effort_base.admission_position AND anchor.item_kind=" ++ compaction_writer.itemKindSql("effort_base", null) ++ ")");
    const returned = "CASE WHEN " ++ same ++ " THEN effort_base.returned_effort END";
    return "(SELECT CASE WHEN NOT " ++ carriesEffortSql(request.codec) ++ " AND (" ++ returned ++ ") IS NULL THEN " ++ first_effort ++
        " WHEN retained.operation_id IS NOT NULL THEN " ++ effectiveSql("retained") ++ " ELSE coalesce(" ++ returned ++ ",CASE WHEN first_effort.operation_id IS NOT NULL THEN first_effort.reasoning_effort ELSE " ++ first_effort ++ " END) END FROM session effort_seed " ++
        "LEFT JOIN model_call effort_base ON effort_base.operation_id=" ++ base ++ " AND effort_base.session_ref=" ++ session ++ " " ++
        "LEFT JOIN session_revision effort_base_model ON effort_base_model.session_ref=effort_base.session_ref AND effort_base_model.revision=effort_base.settings_revision " ++
        "LEFT JOIN model_call retained ON retained.operation_id=(SELECT earlier.operation_id" ++ onBindingSql("earlier", session, request) ++ " AND earlier.admission_position<" ++ boundary ++ " AND earlier.admission_position>=max(" ++ floor ++ "+1," ++ anchor ++ ") ORDER BY earlier.session_ref DESC,earlier.admission_position DESC LIMIT 1) AND retained.session_ref=" ++ session ++ " " ++
        "LEFT JOIN model_call first_effort ON first_effort.operation_id=(SELECT first.operation_id" ++ onBindingSql("first", session, request) ++ " AND first.admission_position<" ++ boundary ++ first_order ++ ") AND first_effort.session_ref=" ++ session ++ " WHERE effort_seed.session_ref=" ++ session ++ ")";
}

pub fn Derived(comptime revision: []const u8, comptime boundary: []const u8, comptime own_floor: []const u8, comptime effort: []const u8) type {
    const session = revision ++ ".session_ref";
    const request = replay_wire.revisionSide(revision);
    return struct {
        const first = onBindingSql("first", session, request);
        pub const starting = "CASE WHEN EXISTS(SELECT 1" ++ first ++ ") THEN (SELECT first.reasoning_effort" ++ first ++ first_order ++ ") ELSE " ++ effort ++ " END";
        pub const source_revision = choiceRevisionSql(revision);
        pub const previous = previousSql(session, boundary, request);
        pub const override = previousOverrideSql(session, boundary, request);
        pub const update = updateSql(compaction_writer.newestBaseSql(session, boundary));

        pub fn openingUpdate(comptime import_ordinal: []const u8, comptime stored_base: []const u8) []const u8 {
            return updateSql("CASE WHEN " ++ import_ordinal ++ " IS NULL THEN " ++ stored_base ++ " ELSE " ++ compaction_writer.newestBaseSql(session, boundary) ++ " END");
        }

        fn updateSql(comptime base: []const u8) []const u8 {
            return "(" ++ effort ++ " IS NOT NULL AND NOT @same(" ++ effort ++ "," ++ beforeWithBaseSql(session, boundary, request, own_floor, effort, base) ++ "))";
        }
    };
}
