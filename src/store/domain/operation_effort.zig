const replay_wire = @import("replay_wire.zig");

pub fn refusedSql(comptime operation: []const u8) []const u8 {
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

fn priorSql(comptime projection: []const u8, comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return "(SELECT " ++ projection ++ " FROM model_call prior_effort @index(model_call_admission) WHERE prior_effort.session_ref=" ++ session ++ " AND prior_effort.admission_position<" ++ boundary ++
        " AND (SELECT 1 FROM session_revision prior_model WHERE prior_model.session_ref=prior_effort.session_ref AND prior_model.revision=prior_effort.settings_revision AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("prior_model"), request) ++ ") IS NOT NULL" ++
        " ORDER BY prior_effort.admission_position DESC LIMIT 1)";
}

pub fn previousSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return priorSql(effectiveSql("prior_effort"), session, boundary, request);
}

pub fn sourceOverrideSql(comptime session: []const u8, comptime source: []const u8) []const u8 {
    return "(SELECT CASE WHEN choice.refused_operation_id IS NOT NULL THEN refused.previous_effort_override ELSE choice.reasoning_effort END FROM session_revision choice LEFT JOIN model_call refused ON refused.operation_id=choice.refused_operation_id AND refused.session_ref=choice.session_ref WHERE choice.session_ref=" ++ session ++ " AND choice.revision=" ++ source ++ ")";
}

pub fn previousOverrideSql(comptime session: []const u8, comptime boundary: []const u8, comptime request: replay_wire.Side) []const u8 {
    return priorSql(sourceOverrideSql("prior_effort.session_ref", "prior_effort.effort_source_revision"), session, boundary, request);
}
