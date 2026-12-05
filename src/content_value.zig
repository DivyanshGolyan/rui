const std = @import("std");
const input_parts = @import("input_parts.zig");

pub const Reference = input_parts.ContentReference;

pub const Owner = union(enum) {
    message: u64,
    action: u64,

    pub const Kind = std.meta.Tag(Owner);

    pub fn of(kind: Kind, value: u64) Owner {
        return switch (kind) {
            .message => .{ .message = value },
            .action => .{ .action = value },
        };
    }

    pub fn id(self: Owner) u64 {
        return switch (self) {
            inline else => |value| value,
        };
    }
};

pub const Value = union(enum) {
    text: Reference,
    parts: Parts,

    pub const Parts = struct { identity: Reference, owner: Owner };

    pub fn identity(self: Value) Reference {
        return switch (self) {
            .text => |reference| reference,
            .parts => |parts| parts.identity,
        };
    }
};

/// Content a database team may have deleted (#2371): its value, or that it is gone.
pub const Available = union(enum) {
    value: Value,
    unavailable,
};

pub const Part = struct {
    ordinal: u32,
    kind: input_parts.Kind,
    reference: Reference,
};

comptime {
    if (@sizeOf(Part) > 512) @compileError("a decoded part must stay stack-sized");
}
