const std = @import("std");
const change_ring = @import("../change_ring.zig");

pub fn Blob(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: std.math.IntFittingRange(0, capacity) = 0,

        pub const blob_capacity = capacity;

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// Bytes decoded into a reader's free memory instead of a fixed array. One row's Spills share
/// a Room in column order; bytes that do not fit read as absent, the same as NULL.
pub const Spill = struct {
    room: *Room,
    bytes: ?[]const u8 = null,

    pub const Room = struct {
        free: []u8 = &.{},
        taken: usize = 0,

        pub fn take(room: *Room, len: usize) ?[]u8 {
            if (len > room.free.len - room.taken) return null;
            defer room.taken += len;
            return room.free[room.taken..][0..len];
        }

        pub fn end(room: *const Room) [*]const u8 {
            return room.free.ptr + room.taken;
        }
    };
};

pub fn spills(comptime Row: type) bool {
    for (@typeInfo(Row).@"struct".field_types) |Field| if (Field == Spill) return true;
    return false;
}

pub fn startSpills(comptime Row: type, row: *Row, room: *Spill.Room) void {
    room.taken = 0;
    inline for (@typeInfo(Row).@"struct".field_names, @typeInfo(Row).@"struct".field_types) |name, Field| {
        if (Field == Spill) @field(row, name) = .{ .room = room };
    }
}

pub fn isBlob(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "blob_capacity") and T == Blob(T.blob_capacity);
}

pub const Positive = enum(u64) {
    _,

    pub fn of(value: u64) Positive {
        std.debug.assert(value > 0 and value <= std.math.maxInt(i64));
        return @fromBackingInt(@intCast(value));
    }

    pub fn get(self: Positive) u64 {
        return @backingInt(self);
    }

    pub fn optional(value: ?Positive) ?u64 {
        return if (value) |positive| positive.get() else null;
    }
};

pub const SessionHead = struct {
    ref: change_ring.Id,
    workspace_key: Positive,
    next_position: Positive,
};
