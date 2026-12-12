const std = @import("std");

pub const ItemKind = @import("output_item.zig").Kind;
pub const HostedAction = @import("hosted_action.zig").HostedAction;

pub const Tag = enum(u8) {
    item = 1,
    text = 2,
    usage = 3,
    name = 5,
    call_id = 6,
    arguments = 7,
    part = 8,
    extras = 9,
    member = 10,
    action = 11,
    pattern = 12,
    target = 13,
};

pub const PartKind = enum(u8) { opaque_block = 0, output_text = 1, refusal = 2, summary_text = 3, reasoning_text = 4 };
pub const NeutralPhase = enum(u8) { unphased = 0, commentary = 1, final_answer = 2 };
pub const PartArray = enum(u8) { none = 0, content = 1, summary = 2 };
pub const BagScope = enum(u8) { item = 0, part = 1 };

pub const Usage = struct {
    uncached: u64,
    cache_read: u64,
    cache_write: u64,
    output: u64,

    pub fn pressure(self: Usage) u64 {
        return self.uncached +| self.cache_read +| self.cache_write +| self.output;
    }
};

pub const record_bytes = 104;

pub const Record = struct {
    tag: Tag,
    kind: ItemKind = .reasoning,
    ordinal: u64 = 0,
    start: u64,
    length: u64,
    decoded_length: u64 = 0,
    id_digest: [32]u8 = @splat(0),
    content_digest: [32]u8 = @splat(0),
    usage: ?Usage = null,
    omit_reasoning_text: bool = false,
    part_kind: PartKind = .opaque_block,
    part_array: PartArray = .none,
    scope: BagScope = .item,
    phase: NeutralPhase = .unphased,
    action: HostedAction = .none,
    call_failed: bool = false,

    pub fn end(self: *const Record) !u64 {
        return std.math.add(u64, self.start, self.length);
    }

    pub fn messageTextLength(self: *const Record) u64 {
        return if (self.tag == .part and self.kind == .message) self.decoded_length else 0;
    }

    pub fn holds(self: *const Record, written: u64, digest: *const [32]u8) bool {
        return written == self.decoded_length and std.mem.eql(u8, digest, &self.content_digest);
    }

    pub fn memberOf(self: *const Record, bag: *const Record) bool {
        return self.tag == .member and self.scope == bag.scope;
    }
};

pub fn encode(record: *const Record) [record_bytes]u8 {
    var bytes: [record_bytes]u8 = @splat(0);
    bytes[0] = @backingInt(record.tag);
    bytes[1] = @backingInt(record.kind);
    std.debug.assert(record.usage == null or record.tag == .usage);
    std.debug.assert(record.tag != .text or record.kind == .message);
    bytes[2] = @intFromBool(record.usage != null);
    std.debug.assert(!record.omit_reasoning_text or (record.tag == .item and record.kind == .reasoning));
    std.debug.assert((record.action == .none and !record.call_failed) or record.tag == .action);
    std.debug.assert((record.tag != .action and record.tag != .pattern and record.tag != .target) or record.kind == .web_search_call);
    bytes[3] = @intFromBool(record.omit_reasoning_text or record.call_failed);
    std.debug.assert(record.tag == .part or (record.part_kind == .opaque_block and record.part_array == .none));
    std.debug.assert(record.tag != .part or record.part_array != .none);
    std.debug.assert(record.scope == .item or record.tag == .extras or record.tag == .member);
    bytes[4] = if (record.tag == .action) @backingInt(record.action) else @backingInt(record.part_kind);
    bytes[5] = @backingInt(record.scope);
    bytes[6] = @backingInt(record.part_array);
    std.debug.assert(record.phase == .unphased or (record.tag == .item and record.kind == .message));
    bytes[7] = @backingInt(record.phase);
    std.mem.writeInt(u64, bytes[8..16], record.ordinal, .little);
    std.mem.writeInt(u64, bytes[16..24], record.start, .little);
    std.mem.writeInt(u64, bytes[24..32], record.length, .little);
    std.mem.writeInt(u64, bytes[32..40], record.decoded_length, .little);
    @memcpy(bytes[40..72], &record.id_digest);
    if (record.usage) |usage| {
        std.debug.assert(record.ordinal == 0 and record.decoded_length == 0 and std.mem.allEqual(u8, &record.id_digest, 0));
        std.mem.writeInt(u64, bytes[8..16], usage.uncached, .little);
        std.mem.writeInt(u64, bytes[32..40], usage.cache_read, .little);
        std.mem.writeInt(u64, bytes[40..48], usage.cache_write, .little);
        std.mem.writeInt(u64, bytes[48..56], usage.output, .little);
    }
    @memcpy(bytes[72..104], &record.content_digest);
    return bytes;
}

pub fn decode(bytes: *const [record_bytes]u8) !Record {
    if (bytes[2] > 1 or (bytes[2] == 1 and bytes[0] != @backingInt(Tag.usage))) return error.CorruptOutputMetadata;
    const is_action = bytes[0] == @backingInt(Tag.action);
    const is_hosted = is_action or bytes[0] == @backingInt(Tag.pattern) or bytes[0] == @backingInt(Tag.target);
    if (is_hosted and bytes[1] != @backingInt(ItemKind.web_search_call)) return error.CorruptOutputMetadata;
    if (bytes[3] > 1 or (bytes[3] == 1 and !is_action and (bytes[0] != @backingInt(Tag.item) or
        bytes[1] != @backingInt(ItemKind.reasoning)))) return error.CorruptOutputMetadata;
    const is_part = bytes[0] == @backingInt(Tag.part);
    const is_bag = bytes[0] == @backingInt(Tag.extras) or bytes[0] == @backingInt(Tag.member);
    if (bytes[4] > 4 or bytes[5] > 1 or bytes[6] > 2 or (!is_part and !is_action and (bytes[4] != 0 or bytes[6] != 0)) or
        (is_action and (bytes[4] > 3 or bytes[6] != 0)) or
        (is_part and bytes[6] == 0) or (!is_bag and bytes[5] != 0)) return error.CorruptOutputMetadata;
    if (bytes[7] > 2 or (bytes[7] != 0 and (bytes[0] != @backingInt(Tag.item) or
        bytes[1] != @backingInt(ItemKind.message)))) return error.CorruptOutputMetadata;
    if (bytes[0] == @backingInt(Tag.text) and bytes[1] != @backingInt(ItemKind.message)) return error.CorruptOutputMetadata;
    const usage: ?Usage = if (bytes[2] == 1) .{
        .uncached = std.mem.readInt(u64, bytes[8..16], .little),
        .cache_read = std.mem.readInt(u64, bytes[32..40], .little),
        .cache_write = std.mem.readInt(u64, bytes[40..48], .little),
        .output = std.mem.readInt(u64, bytes[48..56], .little),
    } else null;
    if (usage != null and !std.mem.allEqual(u8, bytes[56..72], 0)) return error.CorruptOutputMetadata;
    return .{
        .tag = switch (bytes[0]) {
            1 => .item,
            2 => .text,
            3 => .usage,
            5 => .name,
            6 => .call_id,
            7 => .arguments,
            8 => .part,
            9 => .extras,
            10 => .member,
            11 => .action,
            12 => .pattern,
            13 => .target,
            else => return error.CorruptOutputMetadata,
        },
        .kind = switch (bytes[1]) {
            1 => .reasoning,
            2 => .message,
            3 => .function_call,
            4 => .compaction,
            5 => .web_search_call,
            6 => .reasoning_deadline,
            7 => .current_time_reminder,
            8 => .clock_call,
            9 => .clock_call_output,
            else => return error.CorruptOutputMetadata,
        },
        .ordinal = if (usage == null) std.mem.readInt(u64, bytes[8..16], .little) else 0,
        .start = std.mem.readInt(u64, bytes[16..24], .little),
        .length = std.mem.readInt(u64, bytes[24..32], .little),
        .decoded_length = if (usage == null) std.mem.readInt(u64, bytes[32..40], .little) else 0,
        .id_digest = if (usage == null) bytes[40..72].* else @splat(0),
        .content_digest = bytes[72..104].*,
        .usage = usage,
        .omit_reasoning_text = bytes[3] == 1 and !is_action,
        .call_failed = bytes[3] == 1 and is_action,
        .action = if (is_action) @fromBackingInt(@intCast(bytes[4])) else .none,
        .part_kind = if (is_action) .opaque_block else @fromBackingInt(@intCast(bytes[4])),
        .scope = @fromBackingInt(@intCast(bytes[5])),
        .part_array = @fromBackingInt(@intCast(bytes[6])),
        .phase = @fromBackingInt(@intCast(bytes[7])),
    };
}

test "every record shape the writer may encode decodes to the same record" {
    const digest: [32]u8 = @splat(7);
    const rows = [_]Record{
        .{ .tag = .item, .kind = .reasoning, .ordinal = 3, .start = 10, .length = 20, .id_digest = digest, .content_digest = digest },
        .{ .tag = .item, .kind = .reasoning, .start = 0, .length = 0, .omit_reasoning_text = true },
        .{ .tag = .item, .kind = .message, .start = 1, .length = 2, .phase = .commentary },
        .{ .tag = .item, .kind = .message, .start = 1, .length = 2, .phase = .final_answer },
        .{ .tag = .item, .kind = .compaction, .start = 1, .length = 2 },
        .{ .tag = .item, .kind = .reasoning_deadline, .ordinal = 4, .start = 1, .length = 2, .id_digest = digest, .content_digest = digest },
        .{ .tag = .item, .kind = .current_time_reminder, .start = 1, .length = 2 },
        .{ .tag = .item, .kind = .clock_call, .start = 1, .length = 2 },
        .{ .tag = .item, .kind = .clock_call_output, .start = 1, .length = 2 },
        .{ .tag = .member, .kind = .clock_call_output, .start = 3, .length = 4 },
        .{ .tag = .extras, .kind = .reasoning_deadline, .start = 0, .length = 0 },
        .{ .tag = .text, .kind = .message, .start = 0, .length = 0, .decoded_length = 9, .content_digest = digest },
        .{ .tag = .usage, .start = 0, .length = 0, .usage = .{ .uncached = 1, .cache_read = 2, .cache_write = 3, .output = 4 } },
        .{ .tag = .usage, .start = 5, .length = 6, .usage = .{ .uncached = std.math.maxInt(u64), .cache_read = 0, .cache_write = 0, .output = 0 }, .content_digest = digest },
        .{ .tag = .name, .kind = .function_call, .start = 4, .length = 5, .decoded_length = 5 },
        .{ .tag = .call_id, .kind = .function_call, .start = 4, .length = 5 },
        .{ .tag = .arguments, .kind = .function_call, .start = 4, .length = 5, .decoded_length = 2 },
        .{ .tag = .part, .kind = .message, .start = 4, .length = 5, .part_kind = .output_text, .part_array = .content },
        .{ .tag = .part, .kind = .message, .start = 4, .length = 5, .part_kind = .refusal, .part_array = .content },
        .{ .tag = .part, .kind = .reasoning, .start = 4, .length = 5, .part_kind = .summary_text, .part_array = .summary },
        .{ .tag = .part, .kind = .reasoning, .start = 4, .length = 5, .part_kind = .reasoning_text, .part_array = .content },
        .{ .tag = .part, .kind = .reasoning, .start = 4, .length = 5, .part_kind = .opaque_block, .part_array = .summary },
        .{ .tag = .extras, .kind = .message, .start = 0, .length = 0, .scope = .part },
        .{ .tag = .extras, .kind = .message, .start = 0, .length = 0, .scope = .item },
        .{ .tag = .member, .kind = .reasoning, .start = 0, .length = 0, .scope = .part },
        .{ .tag = .action, .kind = .web_search_call, .start = 0, .length = 0, .action = .none },
        .{ .tag = .action, .kind = .web_search_call, .start = 0, .length = 0, .action = .search, .call_failed = true },
        .{ .tag = .action, .kind = .web_search_call, .start = 0, .length = 0, .action = .open_page },
        .{ .tag = .action, .kind = .web_search_call, .start = 0, .length = 0, .action = .find_in_page },
        .{ .tag = .pattern, .kind = .web_search_call, .start = 1, .length = 1 },
        .{ .tag = .target, .kind = .web_search_call, .start = 1, .length = 1, .ordinal = std.math.maxInt(u64) },
    };
    for (rows) |row| {
        const bytes = encode(&row);
        try std.testing.expectEqual(row, try decode(&bytes));
    }
}

test "the usage layout keeps its counts in the ordinal, decoded-length and id-digest bytes" {
    const bytes = encode(&.{ .tag = .usage, .start = 0, .length = 0, .usage = .{ .uncached = 1, .cache_read = 2, .cache_write = 3, .output = 4 } });
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, bytes[8..16], .little));
    try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, bytes[32..40], .little));
    try std.testing.expectEqual(@as(u64, 3), std.mem.readInt(u64, bytes[40..48], .little));
    try std.testing.expectEqual(@as(u64, 4), std.mem.readInt(u64, bytes[48..56], .little));
    var trailing = bytes;
    trailing[60] = 1;
    try std.testing.expectError(error.CorruptOutputMetadata, decode(&trailing));
}

test "a metadata record's replay-rule byte is set only on a reasoning item record" {
    for (0..256) |flag| for ([_]Tag{ .item, .member, .name }) |tag| for (std.enums.values(ItemKind)) |kind| {
        var bytes: [record_bytes]u8 = @splat(0);
        bytes[0] = @backingInt(tag);
        bytes[1] = @backingInt(kind);
        bytes[3] = @intCast(flag);
        const valid = flag == 0 or (flag == 1 and tag == .item and kind == .reasoning);
        if (decode(&bytes)) |record| {
            try std.testing.expect(valid);
            try std.testing.expectEqual(flag == 1, record.omit_reasoning_text);
        } else |err| {
            try std.testing.expect(!valid);
            try std.testing.expectEqual(error.CorruptOutputMetadata, err);
        }
    };
}

test "an action record holds its action and outcome, only on a web search call" {
    for ([_]Tag{ .action, .pattern, .target, .item }) |tag| for ([_]ItemKind{ .web_search_call, .function_call }) |kind| for (0..5) |action| for (0..2) |failed| {
        var bytes: [record_bytes]u8 = @splat(0);
        bytes[0] = @backingInt(tag);
        bytes[1] = @backingInt(kind);
        bytes[3] = @intCast(failed);
        bytes[4] = @intCast(action);
        const valid = switch (tag) {
            .action => kind == .web_search_call and action <= 3,
            .pattern, .target => kind == .web_search_call and action == 0 and failed == 0,
            else => action == 0 and failed == 0,
        };
        if (decode(&bytes)) |record| {
            try std.testing.expect(valid);
            try std.testing.expectEqual(tag == .action and failed == 1, record.call_failed);
            try std.testing.expectEqual(if (tag == .action) @as(HostedAction, @fromBackingInt(@intCast(action))) else .none, record.action);
        } else |err| {
            try std.testing.expect(!valid);
            try std.testing.expectEqual(error.CorruptOutputMetadata, err);
        }
    };
}

test "a header byte outside its record shape is corrupt" {
    const Row = struct { offset: usize, value: u8, tag: Tag, kind: ItemKind, valid: bool };
    const rows = [_]Row{
        .{ .offset = 0, .value = 4, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 0, .value = 14, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 1, .value = 0, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 1, .value = 9, .tag = .item, .kind = .message, .valid = true },
        .{ .offset = 1, .value = 10, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 2, .value = 1, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 2, .value = 2, .tag = .usage, .kind = .reasoning, .valid = false },
        .{ .offset = 2, .value = 1, .tag = .usage, .kind = .reasoning, .valid = true },
        .{ .offset = 4, .value = 1, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 4, .value = 5, .tag = .part, .kind = .message, .valid = false },
        .{ .offset = 6, .value = 1, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 6, .value = 0, .tag = .part, .kind = .message, .valid = false },
        .{ .offset = 6, .value = 3, .tag = .part, .kind = .message, .valid = false },
        .{ .offset = 6, .value = 2, .tag = .part, .kind = .message, .valid = true },
        .{ .offset = 6, .value = 1, .tag = .action, .kind = .web_search_call, .valid = false },
        .{ .offset = 5, .value = 1, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 5, .value = 1, .tag = .member, .kind = .message, .valid = true },
        .{ .offset = 5, .value = 2, .tag = .extras, .kind = .message, .valid = false },
        .{ .offset = 7, .value = 1, .tag = .item, .kind = .message, .valid = true },
        .{ .offset = 7, .value = 3, .tag = .item, .kind = .message, .valid = false },
        .{ .offset = 7, .value = 1, .tag = .item, .kind = .reasoning, .valid = false },
        .{ .offset = 7, .value = 1, .tag = .part, .kind = .message, .valid = false },
        .{ .offset = 1, .value = 1, .tag = .text, .kind = .message, .valid = false },
    };
    for (rows) |row| {
        var bytes: [record_bytes]u8 = @splat(0);
        bytes[0] = @backingInt(row.tag);
        bytes[1] = @backingInt(row.kind);
        if (row.tag == .part) bytes[6] = 1;
        bytes[row.offset] = row.value;
        if (decode(&bytes)) |_| {
            try std.testing.expect(row.valid);
        } else |err| {
            try std.testing.expect(!row.valid);
            try std.testing.expectEqual(error.CorruptOutputMetadata, err);
        }
    }
}

test "only a message part adds to the decoded message text length" {
    for (std.enums.values(Tag)) |tag| for (std.enums.values(ItemKind)) |kind| {
        const record: Record = .{ .tag = tag, .kind = kind, .start = 0, .length = 0, .decoded_length = 11 };
        const expected: u64 = if (tag == .part and kind == .message) 11 else 0;
        try std.testing.expectEqual(expected, record.messageTextLength());
    };
}

test "streamed content is a record's only at its decoded length and content digest" {
    const digest: [32]u8 = @splat(8);
    const other: [32]u8 = @splat(9);
    const record: Record = .{ .tag = .part, .start = 0, .length = 4, .decoded_length = 12, .content_digest = digest };
    const empty: Record = .{ .tag = .part, .start = 0, .length = 0 };
    const zero: [32]u8 = @splat(0);
    const Row = struct { record: *const Record, written: u64, digest: *const [32]u8, holds: bool };
    for ([_]Row{
        .{ .record = &record, .written = 12, .digest = &digest, .holds = true },
        .{ .record = &record, .written = 11, .digest = &digest, .holds = false },
        .{ .record = &record, .written = 13, .digest = &digest, .holds = false },
        .{ .record = &record, .written = 12, .digest = &other, .holds = false },
        .{ .record = &record, .written = 0, .digest = &other, .holds = false },
        .{ .record = &empty, .written = 0, .digest = &zero, .holds = true },
        .{ .record = &empty, .written = 0, .digest = &digest, .holds = false },
    }) |row| try std.testing.expectEqual(row.holds, row.record.holds(row.written, row.digest));
}

test "a bag's members are the member records of its own scope" {
    for (std.enums.values(BagScope)) |bag_scope| for (std.enums.values(Tag)) |tag| for (std.enums.values(BagScope)) |scope| {
        const bag: Record = .{ .tag = .extras, .start = 0, .length = 0, .scope = bag_scope };
        const record: Record = .{ .tag = tag, .start = 0, .length = 0, .scope = scope };
        try std.testing.expectEqual(tag == .member and scope == bag_scope, record.memberOf(&bag));
    };
}
