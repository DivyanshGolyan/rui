//! How a retained failed provider response's files are named.
const std = @import("std");
const attempt = @import("attempt.zig");

pub const Part = enum {
    body,
    metadata,
    body_tmp,
    metadata_tmp,

    /// A file left half-written by a retention that stopped.
    pub fn temporary(self: Part) bool {
        return self == .body_tmp or self == .metadata_tmp;
    }
};

pub const NameBuffer = [96]u8;
const suffixes = [_][]const u8{ ".body", ".json", ".body.tmp", ".json.tmp" };

pub const Name = struct { sequence: u64, binding: attempt.AttemptBinding, part: Part };

pub fn nameFor(buffer: *NameBuffer, sequence: u64, binding: attempt.AttemptBinding, part: Part) []const u8 {
    return std.fmt.bufPrint(buffer, "response-{d}-{d}-{d}{s}", .{
        sequence, binding.operation_id, binding.attempt_ordinal, suffixes[@backingInt(part)],
    }) catch unreachable;
}

/// A retained file's name, or null for any name retention never writes.
pub fn parse(name: []const u8) ?Name {
    const prefix = "response-";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const part: Part = for ([_]Part{ .body_tmp, .metadata_tmp, .body, .metadata }) |candidate| {
        if (std.mem.endsWith(u8, name, suffixes[@backingInt(candidate)])) break candidate;
    } else return null;
    var fields = std.mem.splitScalar(u8, name[prefix.len .. name.len - suffixes[@backingInt(part)].len], '-');
    var values: [3]u64 = undefined;
    for (&values) |*value| value.* = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    if (fields.next() != null or values[0] == 0) return null;
    const parsed: Name = .{ .sequence = values[0], .binding = .{
        .turn_id = 0,
        .operation_id = values[1],
        .attempt_ordinal = values[2],
    }, .part = part };
    var canonical: NameBuffer = undefined;
    if (!std.mem.eql(u8, name, nameFor(&canonical, parsed.sequence, parsed.binding, part))) return null;
    return parsed;
}

test "a failed response's files are named by sequence and attempt, and nothing else parses" {
    const binding: attempt.AttemptBinding = .{ .turn_id = 0, .operation_id = 22, .attempt_ordinal = 3 };
    for ([_]Part{ .body, .metadata, .body_tmp, .metadata_tmp }) |part| {
        var buffer: NameBuffer = undefined;
        const name = nameFor(&buffer, 7, binding, part);
        try std.testing.expectEqual(Name{ .sequence = 7, .binding = binding, .part = part }, parse(name).?);
        try std.testing.expectEqual(part == .body_tmp or part == .metadata_tmp, part.temporary());
    }
    for ([_][]const u8{ "response-0-22-3.json", "response-7-22.json", "response-7-22-3-1.json", "response-07-22-3.json", "response-7-22-3.txt", "other-7-22-3.json", "response-7-x-3.json" }) |name|
        try std.testing.expectEqual(null, parse(name));
}
