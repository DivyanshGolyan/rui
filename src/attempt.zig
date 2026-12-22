const std = @import("std");

pub const action_attempt_ordinal: u64 = 1;

pub const ActionAttemptBinding = struct {
    session: @import("change_ring.zig").Id,
    turn_id: u64,
    parent_operation_id: u64,
    action_id: u64,
};

pub const ActionDispatchPermit = DispatchPermitOf(ActionAttemptBinding);

pub const MessageCutoff = Watch;

pub const Watch = struct {
    cutoff: u64 = 0,
    session: [@import("change_ring.zig").id_bytes]u8,
    generation: u64 = 0,
    staged: u64 = 0,
};

pub const AttemptBinding = struct {
    session: @import("change_ring.zig").Id,
    turn_id: u64,
    operation_id: u64,
    attempt_ordinal: u64,
};

pub const LaunchBinding = union(enum) {
    model: AttemptBinding,
    action: ActionAttemptBinding,

    pub fn of(binding: anytype) LaunchBinding {
        return if (@TypeOf(binding) == AttemptBinding) .{ .model = binding } else .{ .action = binding };
    }

    pub fn session(self: LaunchBinding) @import("change_ring.zig").Id {
        return switch (self) {
            inline else => |binding| binding.session,
        };
    }
};

pub const DispatchPermit = DispatchPermitOf(AttemptBinding);

fn DispatchPermitOf(comptime Binding: type) type {
    return struct {
        binding: Binding,
        available: bool = true,

        pub fn consume(self: *@This()) error{DispatchPermitConsumed}!Binding {
            if (!self.available) return error.DispatchPermitConsumed;
            self.available = false;
            return self.binding;
        }
    };
}
