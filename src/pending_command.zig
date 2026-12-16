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

pub fn Pending(comptime MessageCopy: type) type {
    return struct {
        const Self = @This();
        const Queued = union(enum) { empty, text: usize, copy: MessageCopy };
        command_bytes: [command_capacity]u8 = undefined,
        queued: Queued = .empty,
        edit_bytes: [@max(status.max_label_bytes, status.max_model_bytes)]u8 = undefined,
        held_edit: ?Edit = null,

        fn transition(self: *Self, next: Queued) void {
            std.debug.assert(self.admitsCommand() != (next == .empty));
            self.queued = next;
        }

        pub fn admitsCommand(self: *const Self) bool {
            return self.queued == .empty;
        }

        pub fn queueCommand(self: *Self, text: []const u8) void {
            std.debug.assert(text.len <= command_capacity);
            @memcpy(self.command_bytes[0..text.len], text);
            self.transition(.{ .text = text.len });
        }

        pub fn command(self: *const Self) ?[]const u8 {
            return if (self.queued == .text) self.command_bytes[0..self.queued.text] else null;
        }

        pub fn takeCommand(self: *Self) ?[]const u8 {
            const text = self.command() orelse return null;
            self.transition(.empty);
            return text;
        }

        pub fn queueCopy(self: *Self, message: MessageCopy) void {
            self.transition(.{ .copy = message });
        }

        pub fn takeCopy(self: *Self) ?MessageCopy {
            if (self.queued != .copy) return null;
            defer self.transition(.empty);
            return self.queued.copy;
        }

        pub fn queueEdit(self: *Self, value: Edit) error{ValueTooLong}!void {
            self.held_edit = try value.copiedInto(&self.edit_bytes);
        }

        pub fn edit(self: *const Self) ?Edit {
            return self.held_edit;
        }

        pub fn takeEdit(self: *Self) ?Edit {
            defer self.held_edit = null;
            return self.held_edit;
        }
    };
}

test "pending work keeps its own copies until taken, and each slot empties on take" {
    var pending: Pending(u64) = .{};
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

test "pending work holds one command or one source copy until its consumer takes it" {
    var pending: Pending(u64) = .{};
    const copy: u64 = 3;
    pending.queueCopy(copy);
    try std.testing.expect(!pending.admitsCommand());
    try std.testing.expect(pending.takeCommand() == null);
    try std.testing.expectEqualDeep(copy, pending.takeCopy().?);
    try std.testing.expect(pending.admitsCommand());
    pending.queueCommand("/copy");
    try std.testing.expect(pending.takeCopy() == null);
    try std.testing.expectEqualStrings("/copy", pending.takeCommand().?);
    try std.testing.expect(pending.admitsCommand());
}
