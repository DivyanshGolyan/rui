const Bounded = @import("../../bounded.zig").Bounded;
const cli_value = @import("../../cli_value.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const connection = @import("../../connection.zig");
const model_capability = @import("../../model_capability.zig");
const provider_name = @import("../../provider_name.zig");
const saved_label = @import("../../saved_label.zig");
const session_id = @import("../../session_id.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const workspace_path = @import("../../workspace_path.zig");

pub const Birth = struct { ref: [session_id.bytes]u8, seq: u64 };

pub fn permissionMode(code: u8) error{CorruptStore}!cli_value.PermissionMode {
    return switch (code) {
        0 => .ask,
        1 => .bypass,
        else => error.CorruptStore,
    };
}

pub const CurrentConfiguration = struct {
    workspace: Bounded(workspace_path.max_bytes) = .{},
    provider: connection.Name = undefined,
    codec: provider_name.Codec = undefined,
    model: Bounded(model_capability.max_model_bytes) = .{},
    instructions_id: ?u64 = null,
    tool_set_id: u64 = 0,
    loaded_tool_set_id: ?u64 = null,
    permission_mode: u8 = 0,
    output_schema_id: ?u64 = null,
    revision: u64 = 0,
    next_position: u64 = 1,
    compaction_trigger: ?u64 = null,
    output_reservation: ?u64 = null,
    reasoning_effort: ?model_capability.ReasoningEffort = null,
    label: ?Bounded(tool_presentation.max_label_bytes) = null,
    created_at: u64 = 0,
    workspace_key: u64 = 0,
    parent_ref: ?Bounded(session_id.bytes) = null,
    app_tool_set_id: ?u64 = null,
    app_lane: ?Bounded(session_id.bytes) = null,
    compaction_instructions_id: ?u64 = null,
    metadata_id: ?u64 = null,
    previous_reasoning_effort: ?model_capability.ReasoningEffort = null,
    discover_mcp: ?bool = null,
    follow_defaults: ?bool = null,

    pub fn savedConnection(self: *const CurrentConfiguration) configuration_admission.SavedConnection {
        return .{ .provider = self.provider, .model = self.model.slice(), .codec = self.codec };
    }

    pub fn checkForReport(self: *CurrentConfiguration) error{CorruptStore}!void {
        try checkSaved(self);
        self.label = saved_label.labelWords(self.label);
    }
};

pub fn checkSaved(current: *const CurrentConfiguration) error{CorruptStore}!void {
    const instructions = current.instructions_id orelse return error.CorruptStore;
    if (instructions == 0 or current.output_schema_id == @as(?u64, 0) or current.revision == 0 or current.next_position == 0 or
        current.compaction_trigger == @as(?u64, 0) or current.created_at == 0 or current.workspace_key == 0 or current.tool_set_id == 0 or current.loaded_tool_set_id == @as(?u64, 0)) return error.CorruptStore;
    _ = try permissionMode(current.permission_mode);
}
