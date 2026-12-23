const std = @import("std");

pub const Effect = enum(u8) { unknown = 0, excluded = 1, possible = 2, answered = 3, committed = 4 };
pub const Capture = enum(u8) { unknown = 0, inapplicable = 1, disabled = 2, empty = 3, complete = 4, partial = 5, omitted = 6, failed = 7 };

pub const Cause = union(enum(u8)) {
    unknown: void = 1,
    credential: enum(u8) { unknown = 0, read = 1, lock = 2, validation = 3, renewal = 4, publication = 5, login_required = 6 } = 2,
    codec: enum(u8) { unknown = 0, unsupported_feature = 1, unsupported_item = 2, web_search = 3, incompatible_connection = 4, model_not_allowed = 5 } = 3,
    transport: enum(u8) { unknown = 0, timeout = 1, trust = 2, proxy = 3, connection = 4 } = 4,
    http: u16 = 5,
    tool: enum(u8) { unknown = 0, prepare = 1, spawn = 2, denied = 3, superseded = 4, capture = 5, disconnected = 6 } = 6,
    storage: enum(u8) { unknown = 0, capacity = 1, unavailable = 2 } = 7,
    interrupted: void = 8,
    provider: enum(u8) { unknown = 0, quota = 1, policy = 2, plan = 3, unavailable = 4, malformed_output = 5, unsupported_output = 6 } = 9,

    fn write(self: Cause, out: *[3]u8) void {
        out[0] = @backingInt(std.meta.activeTag(self));
        switch (self) {
            .unknown, .interrupted => {},
            .http => |status| std.mem.writeInt(u16, out[1..3], status, .little),
            inline else => |value| out[1] = @backingInt(value),
        }
    }

    fn read(bytes: *const [3]u8) ?Cause {
        const tag = std.enums.fromInt(std.meta.Tag(Cause), bytes[0]) orelse return null;
        return switch (tag) {
            .unknown => .unknown,
            .interrupted => .interrupted,
            .http => .{ .http = httpStatus(bytes[1..3]) orelse return null },
            inline else => |kind| @unionInit(Cause, @tagName(kind), std.enums.fromInt(@FieldType(Cause, @tagName(kind)), bytes[1]) orelse return null),
        };
    }
};

fn httpStatus(bytes: *const [2]u8) ?u16 {
    const status = std.mem.readInt(u16, bytes, .little);
    return if (status >= 100 and status <= 599) status else null;
}

pub const Fact = struct {
    cause: Cause = .unknown,
    effect: Effect = .unknown,
    status: ?u16 = null,
    declaration: ?u16 = null,

    fn write(self: Fact, out: *[9]u8) void {
        self.cause.write(out[0..3]);
        out[3] = @backingInt(self.effect);
        std.mem.writeInt(u16, out[4..6], self.status orelse 0, .little);
        if (self.declaration) |index| {
            out[6] = 1;
            std.mem.writeInt(u16, out[7..9], index, .little);
        }
    }

    fn read(bytes: *const [9]u8) ?Fact {
        const cause = Cause.read(bytes[0..3]) orelse return null;
        const effect = std.enums.fromInt(Effect, bytes[3]) orelse return null;
        const status = httpStatus(bytes[4..6]);
        if (cause == .http and status != null) return null;
        if ((cause == .http or status != null) and effect != .answered) return null;
        return .{
            .cause = cause,
            .effect = effect,
            .status = status,
            .declaration = if (bytes[6] == 1) std.mem.readInt(u16, bytes[7..9], .little) else null,
        };
    }
};

pub const Evidence = struct {
    primary: Fact = .{},
    renewal: ?Fact = null,
    cleanup: ?Cause = null,
    capture: Capture = .unknown,
    dropped: u16 = 0,

    pub const encoded_len = 64;
    pub fn encode(self: Evidence) [encoded_len]u8 {
        var out: [encoded_len]u8 = @splat(0);
        out[0] = 1;
        out[1] = @backingInt(self.capture);
        std.mem.writeInt(u16, out[2..4], self.dropped, .little);
        self.primary.write(out[4..13]);
        if (self.renewal) |fact| fact.write(out[13..22]);
        if (self.cleanup) |cause| cause.write(out[22..25]);
        return out;
    }

    pub fn decode(bytes: []const u8) ?Evidence {
        if (bytes.len != encoded_len or bytes[0] != 1) return null;
        const value: Evidence = .{
            .capture = std.enums.fromInt(Capture, bytes[1]) orelse return null,
            .dropped = std.mem.readInt(u16, bytes[2..4], .little),
            .primary = Fact.read(bytes[4..13]) orelse return null,
            .renewal = if (bytes[13] == 0) null else Fact.read(bytes[13..22]) orelse return null,
            .cleanup = if (bytes[22] == 0) null else Cause.read(bytes[22..25]) orelse return null,
        };
        return if (std.mem.eql(u8, bytes, &value.encode())) value else null;
    }
};

test "diagnostic evidence keeps exchange effects separate from request delivery" {
    const cases = [_]Evidence{
        .{ .primary = .{ .cause = .{ .credential = .publication }, .effect = .excluded }, .renewal = .{ .cause = .{ .http = 200 }, .effect = .answered }, .capture = .inapplicable },
        .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered }, .renewal = .{ .cause = .{ .transport = .timeout }, .effect = .possible }, .cleanup = .{ .storage = .capacity }, .dropped = 3 },
        .{ .primary = .{ .cause = .{ .codec = .incompatible_connection }, .effect = .excluded } },
        .{ .primary = .{ .cause = .{ .codec = .model_not_allowed }, .effect = .excluded } },
        .{ .primary = .{ .cause = .{ .codec = .unsupported_item }, .effect = .excluded, .declaration = 0 } },
        .{ .primary = .{ .cause = .{ .provider = .quota }, .status = 429, .effect = .answered }, .capture = .partial },
        .{ .primary = .{ .cause = .{ .tool = .capture }, .effect = .committed }, .cleanup = .interrupted },
        .{},
    };
    for (cases) |value| try std.testing.expectEqualDeep(value, Evidence.decode(&value.encode()).?);
    const golden = [_]u8{ 1, 0, 3, 0, 5, 0x91, 1, 3, 0, 0, 0, 0, 0, 4, 1, 0, 2, 0, 0, 0, 0, 0, 7, 1, 0 } ++ @as([39]u8, @splat(0));
    try std.testing.expectEqualSlices(u8, &golden, &cases[1].encode());
}

test "diagnostic evidence rejects corrupt, noncanonical and unknown records" {
    const empty = (Evidence{}).encode();
    for (0..empty.len) |len| try std.testing.expect(Evidence.decode(empty[0..len]) == null);
    for ([_]usize{ 0, 1, 4, 5, 7, 9, 10, 11, 13, 14, 22, 23, 25, 63 }) |i| {
        var bad = empty;
        bad[i] = 255;
        try std.testing.expect(Evidence.decode(&bad) == null);
    }
    for ([_]u16{ 0, 99, 600, 65535 }) |status| {
        const invalid: Evidence = .{ .primary = .{ .cause = .{ .http = status }, .effect = .answered } };
        try std.testing.expect(Evidence.decode(&invalid.encode()) == null);
    }
}

test "diagnostic evidence requires an answer for every recorded HTTP status" {
    for (std.enums.values(Effect)) |effect| {
        const quota: Fact = .{ .cause = .{ .provider = .quota }, .status = 429, .effect = effect };
        const response: Fact = .{ .cause = .{ .http = 401 }, .effect = effect };
        for ([_]Fact{ quota, response }) |fact| {
            for ([_]Evidence{ .{ .primary = fact }, .{ .renewal = fact } }) |value| {
                try std.testing.expectEqual(effect == .answered, Evidence.decode(&value.encode()) != null);
            }
        }
    }
    const duplicate: Evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .status = 429, .effect = .answered } };
    try std.testing.expect(Evidence.decode(&duplicate.encode()) == null);
}
