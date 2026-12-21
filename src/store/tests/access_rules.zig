const std = @import("std");

test "the Store prepares only typed statements, its transaction control and test fixtures" {
    const source = @embedFile("../engine/Sqlite.zig");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "sqlite3_" ++ "prepare"));
    const callers = [_][]const u8{ "controlStatement", "cachedTyped", "fixtureStatement" };
    var calls = std.mem.splitSequence(u8, source, "cachedStatic" ++ "(self, ");
    var before = calls.first();
    var found: usize = 0;
    while (calls.next()) |rest| : (found += 1) {
        const name_start = std.mem.lastIndexOf(u8, before, "fn ").? + 3;
        const name = before[name_start .. name_start + std.mem.indexOfScalar(u8, before[name_start..], '(').?];
        var allowed = false;
        for (callers) |caller| allowed = allowed or std.mem.eql(u8, name, caller);
        if (!allowed) std.debug.print("cachedStatic called from {s}\n", .{name});
        try std.testing.expect(allowed);
        before = rest;
    }
    try std.testing.expectEqual(callers.len, found);
    var execs = std.mem.splitSequence(u8, source, "sqlite.exec" ++ "(database.?, ");
    _ = execs.first();
    while (execs.next()) |rest| {
        const allowed = std.mem.startsWith(u8, rest, "\"PRAGMA ") or std.mem.startsWith(u8, rest, "cache_size") or
            std.mem.startsWith(u8, rest, "if (options.cache_spill) \"PRAGMA ") or std.mem.startsWith(u8, rest, "comptime portable(");
        try std.testing.expect(allowed);
    }
}

test "Store entry points queue and fence only through canonical access" {
    const access = @embedFile("../access.zig");
    const content = @embedFile("../domain/content.zig");
    const runner = @embedFile("../transition.zig");
    const unit = @embedFile("../unit.zig");
    const sources = .{
        @embedFile("../Store.zig"),
        access,
        @embedFile("../opening.zig"),
        @embedFile("../archive_tests.zig"),
        @embedFile("../pin_tests.zig"),
        @embedFile("../retry_tests.zig"),
        @embedFile("../creator_tests.zig"),
        @embedFile("../engine.zig"),
        @embedFile("../engine/Sqlite.zig"),
        @embedFile("../engine/Mysql.zig"),
        @embedFile("../engine/mysql_commit.zig"),
        @embedFile("../engine/mysql_content.zig"),
        @embedFile("../engine/mysql_metrics.zig"),
        @embedFile("../engine/mysql_open.zig"),
        @embedFile("../engine/mysql_prepared.zig"),
        @embedFile("../engine/mysql_refusal.zig"),
        @embedFile("../domain/action.zig"),
        @embedFile("../domain/action_control.zig"),
        @embedFile("../domain/action_stop.zig"),
        @embedFile("../domain/action_task.zig"),
        @embedFile("../domain/history_import.zig"),
        @embedFile("../domain/import_open.zig"),
        @embedFile("../domain/import_result.zig"),
        @embedFile("../domain/app_call.zig"),
        @embedFile("../domain/app_call_steps.zig"),
        @embedFile("../domain/action_read.zig"),
        @embedFile("../domain/action_value.zig"),
        @embedFile("../domain/agents_md.zig"),
        @embedFile("../domain/archive_membership.zig"),
        @embedFile("../domain/command.zig"),
        @embedFile("../domain/compaction_writer.zig"),
        @embedFile("../domain/configuration.zig"),
        @embedFile("../domain/creation.zig"),
        @embedFile("../domain/birth_claim.zig"),
        @embedFile("../domain/frozen_creation.zig"),
        @embedFile("../domain/creation_mail.zig"),
        @embedFile("../domain/saved_configuration.zig"),
        content,
        @embedFile("../content_sql.zig"),
        @embedFile("../domain/content_parts.zig"),
        @embedFile("../domain/diagnostic.zig"),
        @embedFile("../domain/diagnostic_read.zig"),
        @embedFile("../domain/public_parts.zig"),
        @embedFile("../domain/find_tools.zig"),
        @embedFile("../domain/head_derivation.zig"),
        @embedFile("../domain/historical.zig"),
        @embedFile("../domain/history_floor.zig"),
        @embedFile("../domain/model_admission.zig"),
        @embedFile("../domain/model_facts.zig"),
        @embedFile("../domain/model_attempt.zig"),
        @embedFile("../domain/model_settlement.zig"),
        @embedFile("../domain/output_fields.zig"),
        @embedFile("../domain/operation_effort.zig"),
        @embedFile("../domain/replay_wire.zig"),
        @embedFile("../domain/readiness.zig"),
        @embedFile("../domain/reads.zig"),
        @embedFile("../domain/report.zig"),
        @embedFile("../domain/mail.zig"),
        @embedFile("../domain/mail_activity.zig"),
        @embedFile("../domain/tree_mail.zig"),
        @embedFile("../domain/session_child.zig"),
        @embedFile("../domain/session_inbox.zig"),
        @embedFile("../domain/session_list_read.zig"),
        @embedFile("../domain/session_obligation.zig"),
        @embedFile("../domain/session_report_read.zig"),
        @embedFile("../domain/session_facts.zig"),
        @embedFile("../domain/skills.zig"),
        @embedFile("../domain/sourced_input.zig"),
        @embedFile("../domain/tool_fulfillment.zig"),
        @embedFile("../domain/tool_offer.zig"),
        @embedFile("../domain/tool_set.zig"),
        @embedFile("../domain/turn.zig"),
        @embedFile("../mysql_literal.zig"),
        @embedFile("../mysql_row.zig"),
        @embedFile("../rsql.zig"),
        @embedFile("../rsql_inputs.zig"),
        @embedFile("../rsql_table.zig"),
        @embedFile("../schema.zig"),
        @embedFile("../catalog.zig"),
        @embedFile("../store_check.zig"),
        @embedFile("../check_run.zig"),
        @embedFile("../gone.zig"),
        @embedFile("../rules/char_set.zig"),
        @embedFile("../rules/eval.zig"),
        @embedFile("../rules/rule.zig"),
        @embedFile("../rules/row.zig"),
        @embedFile("../sqlite.zig"),
        @embedFile("../testing.zig"),
        @embedFile("../column_rules.zig"),
        @embedFile("../column_rules_tests.zig"),
        @embedFile("../rule_probe_tests.zig"),
        @embedFile("../command_replay.zig"),
        @embedFile("../corpus_schema.zig"),
        @embedFile("../mail_ready.zig"),
        @embedFile("../mail_pump.zig"),
        @embedFile("../mail_round.zig"),
        @embedFile("../mail_seat.zig"),
        @embedFile("../migration_step.zig"),
        @embedFile("../mail_upgrade.zig"),
        @embedFile("../mail_upgrade_value.zig"),
        @embedFile("../mail_value.zig"),
        @embedFile("../page_slots.zig"),
        @embedFile("../pass_plan.zig"),
        @embedFile("../queue.zig"),
        @embedFile("../syncer.zig"),
        @embedFile("../ticket_timing.zig"),
        @embedFile("../round_order.zig"),
        @embedFile("../row_value.zig"),
        @embedFile("../schema_catalog.zig"),
        @embedFile("../session_mail.zig"),
        @embedFile("../sqlite_cell.zig"),
        @embedFile("../write_batch.zig"),
        runner,
        unit,
    };
    const test_sources = .{
        @embedFile("../history.zig"),
        @embedFile("../loop_plans.zig"),
        @embedFile("../lane_turns.zig"),
        @embedFile("../migrations.zig"),
        @embedFile("../mysql_dialect_check.zig"),
        @embedFile("../mysql_session_tests.zig"),
        @embedFile("../mysql_testing.zig"),
        @embedFile("../sqlite_tests.zig"),
        @embedFile("../sqlite_tests/access.zig"),
        @embedFile("../sqlite_tests/action.zig"),
        @embedFile("../sqlite_tests/activity.zig"),
        @embedFile("../sqlite_tests/agent.zig"),
        @embedFile("../sqlite_tests/allocation.zig"),
        @embedFile("../sqlite_tests/archive.zig"),
        @embedFile("../sqlite_tests/archive_membership.zig"),
        @embedFile("../sqlite_tests/cache.zig"),
        @embedFile("../sqlite_tests/compaction.zig"),
        @embedFile("../sqlite_tests/configuration.zig"),
        @embedFile("../sqlite_tests/constraints.zig"),
        @embedFile("../sqlite_tests/content.zig"),
        @embedFile("../sqlite_tests/content_unavailable.zig"),
        @embedFile("../sqlite_tests/context_window.zig"),
        @embedFile("../sqlite_tests/context_window_migration.zig"),
        @embedFile("../sqlite_tests/controls.zig"),
        @embedFile("../sqlite_tests/conversation.zig"),
        @embedFile("../sqlite_tests/effort.zig"),
        @embedFile("../sqlite_tests/forwarding.zig"),
        @embedFile("../sqlite_tests/full.zig"),
        @embedFile("../sqlite_tests/historical.zig"),
        @embedFile("../sqlite_tests/history_import.zig"),
        @embedFile("../sqlite_tests/inbox_gone.zig"),
        @embedFile("../sqlite_tests/mcp.zig"),
        @embedFile("../sqlite_tests/message.zig"),
        @embedFile("../sqlite_tests/migration.zig"),
        @embedFile("../sqlite_tests/model_admission.zig"),
        @embedFile("../sqlite_tests/model_facts.zig"),
        @embedFile("../sqlite_tests/model_settlement.zig"),
        @embedFile("../sqlite_tests/obligation.zig"),
        @embedFile("../sqlite_tests/observation.zig"),
        @embedFile("../sqlite_tests/open.zig"),
        @embedFile("../sqlite_tests/report.zig"),
        @embedFile("../sqlite_tests/retry.zig"),
        @embedFile("../sqlite_tests/rule_agreement.zig"),
        @embedFile("../sqlite_tests/schema.zig"),
        @embedFile("../sqlite_tests/search_activity.zig"),
        @embedFile("../sqlite_tests/session_list.zig"),
        @embedFile("../sqlite_tests/skills_migration.zig"),
        @embedFile("../sqlite_tests/tool_record_hint.zig"),
        @embedFile("../sqlite_tests/tool_set.zig"),
        @embedFile("../sqlite_tests/tool_set_migration.zig"),
        @embedFile("../tests.zig"),
        @embedFile("../engine_contract.zig"),
        @embedFile("access_rules.zig"),
        @embedFile("action.zig"),
        @embedFile("action_parts.zig"),
        @embedFile("activity.zig"),
        @embedFile("agents_md.zig"),
        @embedFile("agent.zig"),
        @embedFile("compaction.zig"),
        @embedFile("configuration.zig"),
        @embedFile("content.zig"),
        @embedFile("context_window.zig"),
        @embedFile("controls.zig"),
        @embedFile("conversation.zig"),
        @embedFile("creation.zig"),
        @embedFile("effort.zig"),
        @embedFile("fixtures.zig"),
        @embedFile("full.zig"),
        @embedFile("historical.zig"),
        @embedFile("mail.zig"),
        @embedFile("mail_upgrade.zig"),
        @embedFile("mcp.zig"),
        @embedFile("lane_reads.zig"),
        @embedFile("message.zig"),
        @embedFile("model_admission.zig"),
        @embedFile("model_call.zig"),
        @embedFile("model_facts.zig"),
        @embedFile("model_settlement.zig"),
        @embedFile("obligation.zig"),
        @embedFile("observation.zig"),
        @embedFile("preset.zig"),
        @embedFile("public_parts.zig"),
        @embedFile("report.zig"),
        @embedFile("retry.zig"),
        @embedFile("round_budget.zig"),
        @embedFile("session.zig"),
        @embedFile("session_list.zig"),
        @embedFile("session_list_read.zig"),
        @embedFile("skills.zig"),
        @embedFile("tool_set.zig"),
        @embedFile("transition.zig"),
        @embedFile("turn.zig"),
    };
    inline for (sources ++ test_sources) |source| {
        if (source.ptr == access.ptr or source.ptr == unit.ptr) continue;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, source, at, "Access" ++ "(")) |index| : (at = index + 1) {
            if (index > 0 and (std.ascii.isAlphanumeric(source[index - 1]) or source[index - 1] == '_')) continue;
            const mode = source[index + "Access".len + 1 ..];
            if (std.mem.startsWith(u8, mode, ".read,") or std.mem.startsWith(u8, mode, ".survey,")) continue;
            std.debug.print("an Access opened outside the transition runner: {s}\n", .{source[index..][0..@min(48, source.len - index)]});
            return error.WriterOutsideRunner;
        }
    }
    var locks: usize = 0;
    var fence_stores: usize = 0;
    var fence_loads: usize = 0;
    var entered: usize = 0;
    inline for (sources) |source| {
        if (source.ptr != content.ptr and source.ptr != runner.ptr) {
            try std.testing.expect(std.mem.indexOf(u8, source, ".writeContent" ++ "(") == null);
            try std.testing.expect(std.mem.indexOf(u8, source, ".contentSink" ++ "(") == null);
        }
        locks += std.mem.count(u8, source, "mutex.lock" ++ "Uncancelable(");
        fence_stores += std.mem.count(u8, source, "fenced.store" ++ "(true");
        fence_loads += std.mem.count(u8, source, "fenced.load" ++ "(");
        const enter = "enter" ++ "(lane, ";
        var entries = std.mem.splitSequence(u8, source, enter);
        _ = entries.next();
        while (entries.next()) |rest| : (entered += 1) {
            const body = rest[0 .. std.mem.indexOf(u8, rest, "\n    }\n") orelse rest.len];
            try std.testing.expect(std.mem.indexOf(u8, body, "entry.finish") != null or std.mem.indexOf(u8, body, ".leave" ++ "(") != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 5), locks);
    try std.testing.expectEqual(@as(usize, 1), fence_stores);
    try std.testing.expectEqual(@as(usize, 1), fence_loads);
    try std.testing.expect(entered > 0);
}
