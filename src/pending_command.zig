const std = @import("std");
const status = @import("status_page.zig");
const catalog = @import("model_catalog.zig");

pub const command_capacity = 65_536;

pub const Edit = union(enum) {
    effort: ?catalog.ReasoningEffort,
    permission: @FieldType(status.Session, "permission"),
    tools: @import("configuration_admission.zig").ToolEdit,
    model: []const u8,
    label: []const u8,

    pub fn copiedInto(self: Edit, buffer: []u8) error{ValueTooLong}!Edit {
        switch (self) {
            inline .label, .model => |text, tag| {
                if (text.len > buffer.len) return error.ValueTooLong;
                @memcpy(buffer[0..text.len], text);
                return @unionInit(Edit, @tagName(tag), buffer[0..text.len]);
            },
            else => return self,
        }
    }
};

pub const Pending = struct {
    command_bytes: [command_capacity]u8 = undefined,
    command_length: ?usize = null,
    message_copy: ?@import("feed_window.zig").MessageCopy = null,
    edit_bytes: [@max(status.max_label_bytes, status.max_model_bytes)]u8 = undefined,
    held_edit: ?Edit = null,

    pub fn admitsCommand(self: *const Pending) bool {
        return self.command_length == null and self.message_copy == null;
    }

    pub fn queueCommand(self: *Pending, text: []const u8) void {
        std.debug.assert(self.admitsCommand() and text.len <= command_capacity);
        @memcpy(self.command_bytes[0..text.len], text);
        self.command_length = text.len;
    }

    pub fn command(self: *const Pending) ?[]const u8 {
        return self.command_bytes[0 .. self.command_length orelse return null];
    }

    pub fn takeCommand(self: *Pending) ?[]const u8 {
        const text = self.command();
        self.command_length = null;
        return text;
    }

    pub fn queueEdit(self: *Pending, value: Edit) error{ValueTooLong}!void {
        self.held_edit = try value.copiedInto(&self.edit_bytes);
    }

    pub fn edit(self: *const Pending) ?Edit {
        return self.held_edit;
    }

    pub fn takeEdit(self: *Pending) ?Edit {
        defer self.held_edit = null;
        return self.held_edit;
    }
};

test "pending work keeps its own copies until taken, and each slot empties on take" {
    var pending: Pending = .{};
    try std.testing.expect(pending.admitsCommand() and pending.edit() == null);
    var draft = "/requests".*;
    pending.queueCommand(&draft);
    draft[1] = 'x';
    try std.testing.expect(!pending.admitsCommand());
    var label = "Renamed".*;
    try pending.queueEdit(.{ .label = &label });
    label[0] = 'x';
    try std.testing.expectEqualStrings("Renamed", pending.edit().?.label);
    try std.testing.expectEqualStrings("/requests", pending.takeCommand().?);
    try std.testing.expectEqual(null, pending.command());
    try std.testing.expect(pending.admitsCommand());
    try std.testing.expectEqualStrings("Renamed", pending.takeEdit().?.label);
    try std.testing.expectEqual(null, pending.edit());
    const long: [status.max_label_bytes + status.max_model_bytes]u8 = @splat('a');
    try std.testing.expectError(error.ValueTooLong, pending.queueEdit(.{ .model = &long }));
    try std.testing.expectEqual(null, pending.edit());
}
