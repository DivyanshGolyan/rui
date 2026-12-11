const std = @import("std");

pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub const encoded_bytes = 88;

pub const PrefixSeal = struct {
    anchor: ?u64,
    admission_position: u64,
    span_length: u64,
    digest: [Sha256.digest_length]u8,
    binding: [Sha256.digest_length]u8,

    pub fn binds(self: *const PrefixSeal, anchor: ?u64, admission: u64) bool {
        return self.anchor == anchor and self.admission_position <= admission;
    }

    pub fn encode(self: *const PrefixSeal) [encoded_bytes]u8 {
        var bytes: [encoded_bytes]u8 = undefined;
        std.debug.assert(self.anchor != 0 and self.admission_position != 0);
        std.mem.writeInt(u64, bytes[0..8], self.anchor orelse 0, .little);
        std.mem.writeInt(u64, bytes[8..16], self.admission_position, .little);
        std.mem.writeInt(u64, bytes[16..24], self.span_length, .little);
        bytes[24..56].* = self.digest;
        bytes[56..88].* = self.binding;
        return bytes;
    }

    pub fn decode(bytes: []const u8) !PrefixSeal {
        if (bytes.len != encoded_bytes) return error.CorruptStore;
        const anchor = std.mem.readInt(u64, bytes[0..8], .little);
        const admission = std.mem.readInt(u64, bytes[8..16], .little);
        if (admission == 0) return error.CorruptStore;
        return .{
            .anchor = if (anchor == 0) null else anchor,
            .admission_position = admission,
            .span_length = std.mem.readInt(u64, bytes[16..24], .little),
            .digest = bytes[24..56].*,
            .binding = bytes[56..88].*,
        };
    }
};

pub const Span = struct { anchor: ?u64, admission_position: u64, length: u64, binding: [Sha256.digest_length]u8 };

pub const Check = struct {
    start: u64,
    length: u64,
    full_length: u64,
    hashed: u64 = 0,
    hasher: Sha256 = .init(.{}),
    bound: ?PrefixSeal,
    record: bool,
    anchor: ?u64,
    admission_position: u64,
    binding: [Sha256.digest_length]u8,

    pub const Planned = struct { check: Check, drift: bool };

    pub fn plan(start: u64, stored: ?PrefixSeal, next: Span) ?Planned {
        const held = stored orelse return .{ .check = fresh(start, null, next), .drift = false };
        if (held.anchor == next.anchor and held.admission_position > next.admission_position) return null;
        if (!held.binds(next.anchor, next.admission_position) or !std.mem.eql(u8, &held.binding, &next.binding)) return .{ .check = fresh(start, null, next), .drift = false };
        if (held.span_length > next.length) return .{ .check = fresh(start, null, next), .drift = true };
        var check = fresh(start, held, next);
        check.record = next.length >= 2 * held.span_length and next.length != 0;
        if (!check.record) check.length = held.span_length;
        return .{ .check = check, .drift = false };
    }

    fn fresh(start: u64, bound: ?PrefixSeal, next: Span) Check {
        return .{ .start = start, .length = next.length, .full_length = next.length, .bound = bound, .record = true, .anchor = next.anchor, .admission_position = next.admission_position, .binding = next.binding };
    }

    pub fn wanted(self: *const Check) u64 {
        return (if (self.bound) |bound| bound.span_length else self.length) - self.hashed;
    }

    pub fn take(self: *Check, bytes: []const u8) void {
        std.debug.assert(bytes.len <= self.wanted());
        self.hasher.update(bytes);
        self.hashed += bytes.len;
    }

    pub fn compare(self: *Check) bool {
        const bound = self.bound orelse return false;
        if (self.hashed != bound.span_length) return false;
        self.bound = null;
        var at_seal = self.hasher;
        if (std.mem.eql(u8, &at_seal.finalResult(), &bound.digest)) return false;
        self.record = true;
        self.length = self.full_length;
        return true;
    }

    pub fn done(self: *const Check) bool {
        return self.hashed == self.length;
    }

    pub fn seal(self: *const Check) ?PrefixSeal {
        if (!self.record) return null;
        var hasher = self.hasher;
        return .{ .anchor = self.anchor, .admission_position = self.admission_position, .span_length = self.length, .digest = hasher.finalResult(), .binding = self.binding };
    }
};

test "a prefix seal round-trips and binds only its anchor and later views" {
    const seal: PrefixSeal = .{ .anchor = 7, .admission_position = 12, .span_length = 300, .digest = @splat(0xab), .binding = @splat(0xcd) };
    const decoded = try PrefixSeal.decode(&seal.encode());
    try std.testing.expectEqual(seal, decoded);
    try std.testing.expect(decoded.binds(7, 12));
    try std.testing.expect(decoded.binds(7, 40));
    try std.testing.expect(!decoded.binds(7, 11));
    try std.testing.expect(!decoded.binds(null, 40));
    try std.testing.expect(!decoded.binds(8, 40));
    const unanchored: PrefixSeal = .{ .anchor = null, .admission_position = 1, .span_length = 0, .digest = @splat(0), .binding = @splat(0) };
    try std.testing.expectEqual(unanchored, try PrefixSeal.decode(&unanchored.encode()));
    try std.testing.expectError(error.CorruptStore, PrefixSeal.decode(&@as([encoded_bytes]u8, @splat(0))));
    try std.testing.expectError(error.CorruptStore, PrefixSeal.decode(&@as([encoded_bytes - 1]u8, @splat(1))));
}

test "a rebuilt prefix checks a seal that binds it and its model, records one past twice its length, and skips a later one" {
    const seal: PrefixSeal = .{ .anchor = 7, .admission_position = 12, .span_length = 100, .digest = @splat(0), .binding = @splat(0) };
    const Expect = union(enum) { skip, check: struct { length: u64, bound: bool, record: bool, drift: bool = false } };
    const Case = struct { stored: ?PrefixSeal, next: Span, expect: Expect };
    const cases = [_]Case{
        .{ .stored = null, .next = .{ .anchor = 7, .admission_position = 12, .length = 150, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 150, .bound = false, .record = true } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 12, .length = 100, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 100, .bound = true, .record = false } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 40, .length = 199, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 100, .bound = true, .record = false } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 40, .length = 200, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 200, .bound = true, .record = true } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 40, .length = 99, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 99, .bound = false, .record = true, .drift = true } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 11, .length = 150, .binding = @splat(0) }, .expect = .skip },
        .{ .stored = seal, .next = .{ .anchor = 8, .admission_position = 11, .length = 150, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 150, .bound = false, .record = true } } },
        .{ .stored = seal, .next = .{ .anchor = null, .admission_position = 40, .length = 150, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 150, .bound = false, .record = true } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 40, .length = 150, .binding = @splat(1) }, .expect = .{ .check = .{ .length = 150, .bound = false, .record = true } } },
        .{ .stored = seal, .next = .{ .anchor = 7, .admission_position = 11, .length = 150, .binding = @splat(1) }, .expect = .skip },
        .{ .stored = .{ .anchor = 7, .admission_position = 12, .span_length = 0, .digest = @splat(0), .binding = @splat(0) }, .next = .{ .anchor = 7, .admission_position = 12, .length = 0, .binding = @splat(0) }, .expect = .{ .check = .{ .length = 0, .bound = true, .record = false } } },
    };
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        const planned = Check.plan(5, case.stored, case.next);
        switch (case.expect) {
            .skip => try std.testing.expectEqual(null, planned),
            .check => |want| {
                const got = planned.?;
                try std.testing.expectEqual(want.length, got.check.length);
                try std.testing.expectEqual(want.bound, got.check.bound != null);
                try std.testing.expectEqual(want.record, got.check.record);
                try std.testing.expectEqual(want.drift, got.drift);
                try std.testing.expectEqual(case.next.length, got.check.full_length);
                try std.testing.expectEqual(@as(u64, 5), got.check.start);
            },
        }
    }
}

test "a prefix check stops at the seal, keeps a matching one, and on drift hashes the whole span to record it" {
    const bytes = "abcdefghijklmnopqrs";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes[0..10], &digest, .{});
    const next: Span = .{ .anchor = 1, .admission_position = 2, .length = bytes.len, .binding = @splat(3) };
    for ([_]bool{ true, false }) |matches| {
        const stored: PrefixSeal = .{ .anchor = 1, .admission_position = 2, .span_length = 10, .digest = if (matches) digest else @splat(1), .binding = @splat(3) };
        var check = Check.plan(0, stored, next).?.check;
        try std.testing.expect(!check.record);
        try std.testing.expectEqual(@as(u64, 10), check.wanted());
        check.take(bytes[0..4]);
        try std.testing.expect(!check.compare());
        check.take(bytes[4..10]);
        try std.testing.expectEqual(!matches, check.compare());
        try std.testing.expect(!check.compare());
        if (matches) {
            try std.testing.expect(check.done());
            try std.testing.expectEqual(null, check.seal());
            continue;
        }
        try std.testing.expect(!check.done());
        try std.testing.expectEqual(@as(u64, bytes.len - 10), check.wanted());
        check.take(bytes[10..]);
        try std.testing.expect(check.done());
        var whole: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &whole, .{});
        try std.testing.expectEqual(PrefixSeal{ .anchor = 1, .admission_position = 2, .span_length = bytes.len, .digest = whole, .binding = @splat(3) }, check.seal().?);
    }
}
