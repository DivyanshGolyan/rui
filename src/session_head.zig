const std = @import("std");
const readiness_rule = @import("readiness_rule.zig");
const session_state = @import("session_state.zig");
const turn_policy = @import("turn_policy.zig");

const Head = session_state.State;
const Queue = session_state.Queue;
const Turn = session_state.Turn;
const transition = session_state.transition;

pub const encoding = struct {
    pub const version: u8 = 3;
    pub const max_bytes = header + turn_bytes + 8 + 16;
    pub const room = 255;
    pub const idle_bytes = [header]u8{ version, 0, 0 };
    const header = 3;
    const turn_bytes = 1 + 10 * 8;

    comptime {
        std.debug.assert(max_bytes <= room);
    }

    const Flag = enum(u3) { open, continues, selected, retry_start, responded, current, retry_due };
    const Extra = enum(u3) { actions, queue };

    pub const Bytes = struct {
        buffer: [max_bytes]u8 = undefined,
        len: usize = 0,

        pub fn slice(bytes: *const Bytes) []const u8 {
            return bytes.buffer[0..bytes.len];
        }

        fn number(bytes: *Bytes, value: u64) void {
            std.mem.writeInt(u64, bytes.buffer[bytes.len..][0..8], value, .little);
            bytes.len += 8;
        }
    };

    pub fn encode(head: Head) Bytes {
        var out: Bytes = .{};
        out.buffer[0..header].* = idle_bytes;
        out.len = header;
        if (head.turn) |turn| encodeTurn(turn, &out);
        if (head.open_actions != 0) {
            out.buffer[2] |= extra(.actions);
            out.number(head.open_actions);
        }
        if (head.queue) |queue| {
            out.buffer[2] |= extra(.queue);
            out.number(queue.first);
            out.number(queue.last);
        }
        return out;
    }

    fn encodeTurn(turn: Turn, out: *Bytes) void {
        const facts = turn.facts;
        var flags: u8 = bit(.open);
        if (facts.continues) flags |= bit(.continues);
        if (facts.selected) flags |= bit(.selected);
        if (facts.retry_start) flags |= bit(.retry_start);
        if (facts.responded) flags |= bit(.responded);
        const current = facts.current orelse readiness_rule.Current{ .own = true, .resolution = .unresolved, .retry_due_at_ms = null, .attempt_ordinal = 0, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 };
        if (facts.current != null) flags |= bit(.current);
        if (current.retry_due_at_ms != null) flags |= bit(.retry_due);
        out.buffer[1] = flags;
        out.buffer[header] = resolutionByte(current.resolution);
        out.len = header + 1;
        const numbers = [_]u64{ turn.id, turn.first_admission, turn.input_cutoff, facts.operation, current.retry_due_at_ms orelse 0, current.attempt_ordinal, current.proposals, current.calls, current.unanswered, current.unbound };
        for (numbers) |number| out.number(number);
    }

    pub fn decode(bytes: []const u8) ?Head {
        if (bytes.len < header or bytes[0] != version) return null;
        const flags = bytes[1];
        const extras = bytes[2];
        const open = flags & bit(.open) != 0;
        if (flags & 0x80 != 0 or (!open and flags != 0)) return null;
        if (extras & ~(extra(.actions) | extra(.queue)) != 0) return null;
        const actions = extras & extra(.actions) != 0;
        const queued = extras & extra(.queue) != 0;
        const turn_end: usize = header + @as(usize, if (open) turn_bytes else 0);
        if (bytes.len != turn_end + @as(usize, if (actions) 8 else 0) + @as(usize, if (queued) 16 else 0)) return null;
        var head: Head = .idle;
        if (open) head.turn = decodeTurn(flags, bytes[header..turn_end][0..turn_bytes]) orelse return null;
        var at = turn_end;
        if (actions) {
            head.open_actions = std.mem.readInt(u64, bytes[at..][0..8], .little);
            if (head.open_actions == 0) return null;
            at += 8;
        }
        if (queued) {
            const first = std.mem.readInt(u64, bytes[at..][0..8], .little);
            const last = std.mem.readInt(u64, bytes[at + 8 ..][0..8], .little);
            if (first == 0 or first > last) return null;
            head.queue = .{ .first = first, .last = last };
        }
        return head;
    }

    fn decodeTurn(flags: u8, bytes: *const [turn_bytes]u8) ?Turn {
        const resolution = resolutionOf(bytes[0]) orelse return null;
        var numbers: [10]u64 = undefined;
        for (&numbers, 0..) |*number, index| number.* = std.mem.readInt(u64, bytes[1 + index * 8 ..][0..8], .little);
        const has = struct {
            fn flag(all: u8, comptime which: Flag) bool {
                return all & bit(which) != 0;
            }
        }.flag;
        return .{
            .id = numbers[0],
            .first_admission = numbers[1],
            .input_cutoff = numbers[2],
            .facts = .{
                .operation = numbers[3],
                .continues = has(flags, .continues),
                .selected = has(flags, .selected),
                .retry_start = has(flags, .retry_start),
                .responded = has(flags, .responded),
                .current = if (has(flags, .current)) .{
                    .own = true,
                    .resolution = resolution,
                    .retry_due_at_ms = if (has(flags, .retry_due)) numbers[4] else null,
                    .attempt_ordinal = numbers[5],
                    .proposals = numbers[6],
                    .calls = numbers[7],
                    .unanswered = numbers[8],
                    .unbound = numbers[9],
                } else null,
            },
        };
    }

    fn bit(comptime flag: Flag) u8 {
        return @as(u8, 1) << @backingInt(flag);
    }

    fn extra(comptime which: Extra) u8 {
        return @as(u8, 1) << @backingInt(which);
    }

    fn resolutionByte(resolution: readiness_rule.Resolution) u8 {
        return switch (resolution) {
            .unresolved => 0,
            .resolved => |code| if (code) |known| 2 + @as(u8, @backingInt(known)) else 1,
        };
    }

    fn resolutionOf(byte: u8) ?readiness_rule.Resolution {
        return switch (byte) {
            0 => .unresolved,
            1 => .{ .resolved = null },
            else => if (byte - 2 < std.enums.values(turn_policy.Resolution).len) .{ .resolved = @fromBackingInt(@intCast(byte - 2)) } else null,
        };
    }
};

fn openHead() Head {
    return transition(
        transition(Head.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = false } }),
        .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = true } },
    );
}

test "every head survives its encoding, and bytes of another version or shape are not a head" {
    var heads = [_]Head{ Head.idle, openHead(), transition(openHead(), .{ .resolved = .{ .operation = 40, .code = .tool_proposals } }), transition(openHead(), .{ .resolved = .{ .operation = 40, .code = null } }), .{ .open_actions = 3 }, openHead(), .{ .queue = .{ .first = 7, .last = 7 } }, openHead() };
    heads[1].turn.?.facts.continues = true;
    heads[1].turn.?.facts.selected = true;
    heads[2].turn.?.facts.current = null;
    heads[5].open_actions = std.math.maxInt(u64);
    heads[7].open_actions = 2;
    heads[7].queue = .{ .first = 9, .last = std.math.maxInt(u64) };
    for (heads) |head| {
        const bytes = encoding.encode(head);
        try std.testing.expectEqual(@as(?Head, head), encoding.decode(bytes.slice()));
    }
    try std.testing.expectEqualSlices(u8, &encoding.idle_bytes, encoding.encode(Head.idle).slice());
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{}));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ 0, 0 }));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ encoding.version, 1 }));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ encoding.version, 2 }));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ 1, 0 }));
    var no_actions = encoding.encode(.{ .open_actions = 1 });
    no_actions.buffer[2] = 0;
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(no_actions.slice()));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(no_actions.slice()[0..9]));
    const rejected = [_]struct { at: usize, byte: u8 }{
        .{ .at = 1, .byte = 0x81 },
        .{ .at = 2, .byte = 0x84 },
        .{ .at = 3, .byte = 200 },
    };
    for (rejected) |change| {
        var bad = encoding.encode(openHead());
        bad.buffer[change.at] = change.byte;
        try std.testing.expectEqual(@as(?Head, null), encoding.decode(bad.slice()));
    }
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ encoding.version, 2, 0 }));
    const queues = [_]Queue{ .{ .first = 0, .last = 3 }, .{ .first = 4, .last = 3 } };
    for (queues) |queue| {
        var unordered = encoding.encode(.{ .queue = .{ .first = 1, .last = 1 } });
        std.mem.writeInt(u64, unordered.buffer[3..11], queue.first, .little);
        std.mem.writeInt(u64, unordered.buffer[11..19], queue.last, .little);
        try std.testing.expectEqual(@as(?Head, null), encoding.decode(unordered.slice()));
    }
}
