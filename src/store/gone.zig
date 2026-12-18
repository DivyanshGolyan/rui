const std = @import("std");
const schema = @import("schema.zig");

pub const Outcome = enum {
    session_not_found,
    inbox_gone,
    content_unavailable,
    undecided,
};

pub fn outcome(comptime table: []const u8, comptime key: schema.ForeignKey) Outcome {
    if (std.mem.eql(u8, key.references, "content")) return .content_unavailable;
    if (std.mem.eql(u8, key.references, "session")) {
        const inbox = std.mem.eql(u8, table, "session_inbox");
        return if (inbox) .inbox_gone else .session_not_found;
    }
    return .undecided;
}

pub fn undecided() []const []const u8 {
    return comptime blk: {
        var names: []const []const u8 = &.{};
        for (schema.tables) |table| for (table.foreign_keys) |key| {
            if (outcome(table.name, key) != .undecided) continue;
            var columns: []const u8 = "";
            for (key.columns, 0..) |column, position| columns = columns ++ (if (position == 0) "" else ",") ++ column;
            names = names ++ .{table.name ++ "(" ++ columns ++ ")->" ++ key.references};
        };
        break :blk names;
    };
}

const expected = [_]struct { []const u8, Outcome }{
    .{ "store(host_tool_set_id)->tool_set", .undecided },
    .{ "content_chunk(content_id)->content", .content_unavailable },
    .{ "content_part(content_id)->content", .content_unavailable },
    .{ "content_part(part_content_id)->content", .content_unavailable },
    .{ "tool_record(description_content_id)->content", .content_unavailable },
    .{ "tool_record(input_schema_content_id)->content", .content_unavailable },
    .{ "tool_set_member(tool_set_id)->tool_set", .undecided },
    .{ "tool_set_member(tool_record_id)->tool_record", .undecided },
    .{ "session(instructions_content_id)->content", .content_unavailable },
    .{ "session(tool_set_id)->tool_set", .undecided },
    .{ "session(loaded_tool_set_id)->tool_set", .undecided },
    .{ "session(output_schema_content_id)->content", .content_unavailable },
    .{ "session(parent_ref)->session", .session_not_found },
    .{ "session(creator_ref)->session", .session_not_found },
    .{ "session(archive_seq)->command", .undecided },
    .{ "session(app_tool_set_id)->tool_set", .undecided },
    .{ "session(app_lane)->session", .session_not_found },
    .{ "session(pin_command_key)->command", .undecided },
    .{ "session_model_choice(session_ref)->session", .session_not_found },
    .{ "command(primary_content_id)->content", .content_unavailable },
    .{ "command(secondary_content_id)->content", .content_unavailable },
    .{ "command(session_ref)->session", .session_not_found },
    .{ "command(selected_turn_id)->turn", .undecided },
    .{ "session_revision(session_ref)->session", .session_not_found },
    .{ "session_revision(command_key)->command", .undecided },
    .{ "session_revision(instructions_content_id)->content", .content_unavailable },
    .{ "session_revision(tool_set_id)->tool_set", .undecided },
    .{ "session_revision(loaded_tool_set_id)->tool_set", .undecided },
    .{ "session_revision(app_tool_set_id)->tool_set", .undecided },
    .{ "session_revision(session_ref,effort_source_revision)->session_revision", .undecided },
    .{ "session_revision(output_schema_content_id)->content", .content_unavailable },
    .{ "session_revision(compaction_instructions_content_id)->content", .content_unavailable },
    .{ "session_revision(metadata_content_id)->content", .content_unavailable },
    .{ "session_revision(refused_operation_id,session_ref,revision)->model_call", .undecided },
    .{ "admission(session_ref)->session", .session_not_found },
    .{ "admission(command_key)->command", .undecided },
    .{ "admission(turn_id)->turn", .undecided },
    .{ "admission(retry_turn_id)->turn", .undecided },
    .{ "admission(content_id)->content", .content_unavailable },
    .{ "admission(sender_session_ref)->session", .session_not_found },
    .{ "admission(source_action_id)->action_operation", .undecided },
    .{ "action_value(action_id)->action_operation", .undecided },
    .{ "action_value(content_id)->content", .content_unavailable },
    .{ "action_value(admission_id)->admission", .undecided },
    .{ "turn(session_ref)->session", .session_not_found },
    .{ "turn(first_admission_id)->admission", .undecided },
    .{ "turn(outcome_content_id)->content", .content_unavailable },
    .{ "pending_child_result(payload_content_id)->content", .content_unavailable },
    .{ "session_mail(content_id)->content", .content_unavailable },
    .{ "session_create(instructions_content_id)->content", .content_unavailable },
    .{ "session_create(output_schema_content_id)->content", .content_unavailable },
    .{ "session_create(compaction_instructions_content_id)->content", .content_unavailable },
    .{ "session_create(metadata_content_id)->content", .content_unavailable },
    .{ "session_create(tool_set_id)->tool_set", .undecided },
    .{ "session_create(loaded_tool_set_id)->tool_set", .undecided },
    .{ "session_create(app_tool_set_id)->tool_set", .undecided },
    .{ "session_create(catalog_content_id)->content", .content_unavailable },
    .{ "session_create(instruction_entry_content_id)->content", .content_unavailable },
    .{ "session_create(task_content_id)->content", .content_unavailable },
    .{ "session_create_capture(content_id)->content", .content_unavailable },
    .{ "session_inbox(payload_content_id)->content", .content_unavailable },
    .{ "session_inbox(target_ref)->session", .inbox_gone },
    .{ "session_inbox(source_ref)->session", .inbox_gone },
    .{ "model_call(tool_set_id)->tool_set", .undecided },
    .{ "model_call(turn_id)->turn", .undecided },
    .{ "model_call(resolution_content_id)->content", .content_unavailable },
    .{ "model_call(interrupted_by_command_key)->command", .undecided },
    .{ "model_call(session_ref,settings_revision)->session_revision", .undecided },
    .{ "context_capture(session_ref)->session", .session_not_found },
    .{ "context_capture(admission_id)->admission", .undecided },
    .{ "context_capture(content_id)->content", .content_unavailable },
    .{ "conversation_entry(turn_id)->turn", .undecided },
    .{ "conversation_entry(source_admission_id)->admission", .undecided },
    .{ "conversation_entry(source_admission_id,source_kind)->admission", .undecided },
    .{ "conversation_entry(source_operation_id)->model_call", .undecided },
    .{ "conversation_entry(content_id)->content", .content_unavailable },
    .{ "conversation_entry(session_ref,source_revision)->session_revision", .undecided },
    .{ "conversation_entry(catalog_content_id)->content", .content_unavailable },
    .{ "conversation_entry(session_ref,source_capture_sequence)->context_capture", .undecided },
    .{ "conversation_entry(source_skill_admission_id,source_skill_position)->context_capture", .undecided },
    .{ "conversation_entry(source_operation_id,source_item_ordinal)->model_output_item", .undecided },
    .{ "conversation_entry(item_extras_content_id)->content", .content_unavailable },
    .{ "conversation_entry(call_name_content_id)->content", .content_unavailable },
    .{ "conversation_entry(call_id_content_id)->content", .content_unavailable },
    .{ "conversation_entry(call_arguments_content_id)->content", .content_unavailable },
    .{ "model_output_item(operation_id)->model_call", .undecided },
    .{ "model_output_item(message_content_id)->content", .content_unavailable },
    .{ "model_output_item(extras_content_id)->content", .content_unavailable },
    .{ "model_output_item(hosted_pattern_content_id)->content", .content_unavailable },
    .{ "model_output_part(text_content_id)->content", .content_unavailable },
    .{ "model_output_part(extras_content_id)->content", .content_unavailable },
    .{ "model_output_item(operation_id,session_ref)->model_call", .undecided },
    .{ "model_output_item(name_content_id)->content", .content_unavailable },
    .{ "model_output_item(call_id_content_id)->content", .content_unavailable },
    .{ "model_output_item(arguments_content_id)->content", .content_unavailable },
    .{ "model_output_item(rejection_content_id)->content", .content_unavailable },
    .{ "action_operation(parent_operation_id)->model_call", .undecided },
    .{ "action_operation(session_ref)->session", .session_not_found },
    .{ "action_operation(resolution_content_id)->content", .content_unavailable },
    .{ "action_operation(background_content_id)->content", .content_unavailable },
    .{ "action_operation(parent_operation_id,session_ref)->model_call", .undecided },
    .{ "action_operation(parent_operation_id,call_ordinal,tool_kind)->model_output_item", .undecided },
    .{ "action_operation(session_ref,permission_revision)->session_revision", .undecided },
    .{ "action_stop(source_action_id)->action_operation", .undecided },
    .{ "action_stop(target_action_id)->action_operation", .undecided },
};

test "SH-188 every reference of the schema has the independently written outcome for a gone target" {
    var seen: usize = 0;
    inline for (schema.tables) |table| inline for (table.foreign_keys) |key| {
        comptime var columns: []const u8 = "";
        inline for (key.columns, 0..) |column, position| columns = columns ++ (if (position == 0) "" else ",") ++ column;
        const name = table.name ++ "(" ++ columns ++ ")->" ++ key.references;
        const want = for (expected) |entry| {
            if (std.mem.eql(u8, entry[0], name)) break entry[1];
        } else return error.ReferenceNotInExpectedTable;
        try std.testing.expectEqual(want, comptime outcome(table.name, key));
        seen += 1;
    };
    try std.testing.expectEqual(expected.len, seen);
    var undecided_expected: usize = 0;
    for (expected) |entry| {
        if (entry[1] != .undecided) continue;
        undecided_expected += 1;
        var listed = false;
        for (undecided()) |name| listed = listed or std.mem.eql(u8, name, entry[0]);
        try std.testing.expect(listed);
    }
    try std.testing.expectEqual(undecided_expected, undecided().len);
}
