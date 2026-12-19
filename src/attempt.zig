const std = @import("std");

pub const action_attempt_ordinal: u64 = 1;

pub const ActionAttemptBinding = struct {
    session: @import("change_ring.zig").Id,
    turn_id: u64,
    parent_operation_id: u64,
    action_id: u64,
};

pub const ActionDispatchPermit = DispatchPermitOf(ActionAttemptBinding);

pub const MessageCutoff = struct {
    cutoff: u64,
    session: [@import("change_ring.zig").id_bytes]u8,
    generation: u64 = 0,
    staged: u64 = 0,

    pub fn watch(cutoff: MessageCutoff) Watch {
        return .{ .session = cutoff.session, .generation = cutoff.generation, .staged = cutoff.staged };
    }
};

pub const Watch = struct {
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
