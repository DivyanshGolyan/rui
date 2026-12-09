const std = @import("std");
const parts = @import("input_parts.zig");

pub const Walk = struct {
    count: u32,
    length: u64,
    digest: [32]u8,
    single_text: ?parts.ContentReference,
    ordinal: u32 = 0,
    offset: u64 = 0,
    running: parts.Digest = .init(),

    pub fn of(count: u32, length: u64, digest: [32]u8, single_text: ?parts.ContentReference) Walk {
        return .{ .count = count, .length = length, .digest = digest, .single_text = single_text };
    }

    pub fn done(self: *const Walk) bool {
        return self.ordinal == self.count;
    }

    pub fn recordOffset(self: *const Walk) u64 {
        return @as(u64, self.ordinal) * parts.Record.byte_length;
    }

    pub fn take(self: *Walk, record: *const parts.Record) error{ ContentChanged, TooManyInputParts, EmptyInput }!void {
        if (record.offset != self.offset) return error.ContentChanged;
        self.offset = std.math.add(u64, self.offset, record.identity.length) catch return error.ContentChanged;
        if (self.offset > self.length) return error.ContentChanged;
        try self.running.append(&record.identity);
        self.ordinal += 1;
        if (self.ordinal != self.count) return;
        if (self.offset != self.length or !std.mem.eql(u8, &try self.running.finish(), &self.digest)) return error.ContentChanged;
    }

    pub fn closes(self: *const Walk, last: *const parts.Identity) bool {
        if (self.count == 1 and last.kind == .text) {
            const text = self.single_text orelse return false;
            return text.length == last.length and std.mem.eql(u8, &text.digest, &last.digest);
        }
        return self.single_text == null;
    }
};

test "a loan walk accepts contiguous records only when they end at the sealed length and digest" {
    const content_string = @import("content_string.zig");
    const a: parts.Identity = .{ .length = 2, .digest = content_string.digest("ab"), .kind = .text };
    const b: parts.Identity = .{ .length = 3, .digest = content_string.digest("cde"), .kind = .{ .image = .{ .media = .{ .format = .png, .width = 1, .height = 1 } } } };
    var sealed = parts.Digest.init();
    try sealed.append(&a);
    try sealed.append(&b);
    const digest = try sealed.finish();
    var other_digest = digest;
    other_digest[0] ^= 1;
    var long = b;
    long.length = std.math.maxInt(u64);
    const first: parts.Record = .{ .offset = 0, .identity = a };
    const second: parts.Record = .{ .offset = 2, .identity = b };
    const Damage = enum { none, wrong_offset, past_length, overflow, short_of_length, wrong_digest, reordered };
    const cases = [_]struct { damage: Damage, length: u64, digest: [32]u8, first: parts.Record, second: parts.Record, refused_at: ?u32 }{
        .{ .damage = .none, .length = 5, .digest = digest, .first = first, .second = second, .refused_at = null },
        .{ .damage = .wrong_offset, .length = 5, .digest = digest, .first = first, .second = .{ .offset = 3, .identity = b }, .refused_at = 1 },
        .{ .damage = .wrong_offset, .length = 5, .digest = digest, .first = .{ .offset = 1, .identity = a }, .second = second, .refused_at = 0 },
        .{ .damage = .past_length, .length = 4, .digest = digest, .first = first, .second = second, .refused_at = 1 },
        .{ .damage = .past_length, .length = 1, .digest = digest, .first = first, .second = second, .refused_at = 0 },
        .{ .damage = .overflow, .length = std.math.maxInt(u64), .digest = digest, .first = first, .second = .{ .offset = 2, .identity = long }, .refused_at = 1 },
        .{ .damage = .short_of_length, .length = 6, .digest = digest, .first = first, .second = second, .refused_at = 1 },
        .{ .damage = .wrong_digest, .length = 5, .digest = other_digest, .first = first, .second = second, .refused_at = 1 },
        .{ .damage = .reordered, .length = 5, .digest = digest, .first = .{ .offset = 0, .identity = b }, .second = .{ .offset = 3, .identity = a }, .refused_at = 1 },
    };
    for (cases) |case| {
        var walk: Walk = .of(2, case.length, case.digest, null);
        try std.testing.expect(!walk.done());
        for ([_]parts.Record{ case.first, case.second }, 0..) |record, at| {
            if (if (case.refused_at) |refused| refused == at else false) {
                try std.testing.expectError(error.ContentChanged, walk.take(&record));
                break;
            }
            try walk.take(&record);
            try std.testing.expectEqual(at == 1, walk.done());
            try std.testing.expectEqual(@as(u64, at + 1) * parts.Record.byte_length, walk.recordOffset());
        } else try std.testing.expectEqual(Damage.none, case.damage);
    }
}

test "a loan walk closes only on the single text identity its loan names" {
    const content_string = @import("content_string.zig");
    const text: parts.Identity = .{ .length = 2, .digest = content_string.digest("ab"), .kind = .text };
    const image: parts.Identity = .{ .length = 2, .digest = text.digest, .kind = .{ .image = .{ .media = .{ .format = .png, .width = 1, .height = 1 } } } };
    const named: parts.ContentReference = .{ .length = 2, .digest = text.digest };
    const longer: parts.ContentReference = .{ .length = 3, .digest = text.digest };
    var other_digest = text.digest;
    other_digest[31] ^= 1;
    const forged: parts.ContentReference = .{ .length = 2, .digest = other_digest };
    const cases = [_]struct { count: u32, last: parts.Identity, single_text: ?parts.ContentReference, closes: bool }{
        .{ .count = 1, .last = text, .single_text = named, .closes = true },
        .{ .count = 1, .last = text, .single_text = null, .closes = false },
        .{ .count = 1, .last = text, .single_text = longer, .closes = false },
        .{ .count = 1, .last = text, .single_text = forged, .closes = false },
        .{ .count = 1, .last = image, .single_text = null, .closes = true },
        .{ .count = 1, .last = image, .single_text = named, .closes = false },
        .{ .count = 2, .last = text, .single_text = null, .closes = true },
        .{ .count = 2, .last = text, .single_text = named, .closes = false },
        .{ .count = 2, .last = image, .single_text = null, .closes = true },
        .{ .count = 2, .last = image, .single_text = named, .closes = false },
    };
    for (cases) |case| {
        const walk: Walk = .of(case.count, 2, text.digest, case.single_text);
        try std.testing.expectEqual(case.closes, walk.closes(&case.last));
    }
}
