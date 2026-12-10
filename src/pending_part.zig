const std = @import("std");
const content_string = @import("content_string.zig");
const parts = @import("input_parts.zig");
const media = @import("input_media.zig");
const Utf8 = @import("utf8_validation.zig").State;

pub const Pending = struct {
    offset: u64,
    length: u64,
    written: u64 = 0,
    unknown_length: bool = false,
    hash: std.crypto.hash.sha2.Sha256 = content_string.hasher(),
    kind: union(enum) { text: Utf8, image: struct { scanner: media.Scanner, name: ?parts.Name } },

    pub const Refusal = error{ InvalidInputPart, ContentChanged, InvalidUtf8 } || media.Error;

    pub fn identity(self: *const Pending, assertion: ?media.Format) Refusal!parts.Identity {
        if (self.unknown_length and self.kind == .image and assertion == null) return error.InvalidInputPart;
        if (!self.unknown_length and self.written != self.length) return error.ContentChanged;
        const kind: parts.Kind = switch (self.kind) {
            .text => |*text| if (text.complete()) .text else return error.InvalidUtf8,
            .image => |*image| image: {
                var scanner = image.scanner;
                scanner.length = self.written;
                const metadata = try scanner.finish();
                if (assertion) |expected| if (metadata.format != expected) return error.ImageMimeMismatch;
                break :image .{ .image = .{ .media = metadata, .name = image.name } };
            },
        };
        var hash = self.hash;
        return .{ .length = self.written, .digest = hash.finalResult(), .kind = kind };
    }
};

const TestKind = enum { text, image };

fn testPending(kind: TestKind, bytes: []const u8, length: u64, unknown_length: bool, assertion: ?media.Format, name: ?parts.Name) !Pending {
    var pending: Pending = .{ .offset = 0, .length = length, .unknown_length = unknown_length, .kind = switch (kind) {
        .text => .{ .text = .{} },
        .image => .{ .image = .{ .scanner = try .init(length, assertion, .{}), .name = name } },
    } };
    switch (pending.kind) {
        .text => |*text| try text.feed(bytes),
        .image => |*image| {
            var allowance = bytes.len;
            _ = try image.scanner.advance(bytes, &allowance);
        },
    }
    pending.hash.update(bytes);
    pending.written = bytes.len;
    return pending;
}

test "a part closes at the length it wrote, as complete text or as an image of the format it asserts" {
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const jpeg = @embedFile("testing/fixtures/input-baseline.jpg");
    const Want = union(enum) { text, image: media.Format, refused: Pending.Refusal };
    const Row = struct { kind: TestKind, bytes: []const u8, length: ?u64 = null, unknown: bool = false, assertion: ?media.Format = null, name: ?[]const u8 = null, want: Want };
    const rows = [_]Row{
        .{ .kind = .text, .bytes = "", .want = .text },
        .{ .kind = .text, .bytes = "caf\xc3\xa9", .want = .text },
        .{ .kind = .text, .bytes = "caf\xc3\xa9", .unknown = true, .want = .text },
        .{ .kind = .text, .bytes = "caf\xc3", .want = .{ .refused = error.InvalidUtf8 } },
        .{ .kind = .text, .bytes = "caf\xc3", .unknown = true, .want = .{ .refused = error.InvalidUtf8 } },
        .{ .kind = .text, .bytes = "cafe", .length = 5, .want = .{ .refused = error.ContentChanged } },
        .{ .kind = .text, .bytes = "caf\xc3", .length = 5, .want = .{ .refused = error.ContentChanged } },
        .{ .kind = .image, .bytes = png, .want = .{ .image = .png } },
        .{ .kind = .image, .bytes = png, .assertion = .png, .want = .{ .image = .png } },
        .{ .kind = .image, .bytes = jpeg, .assertion = .jpeg, .want = .{ .image = .jpeg } },
        .{ .kind = .image, .bytes = png, .unknown = true, .assertion = .png, .want = .{ .image = .png } },
        .{ .kind = .image, .bytes = jpeg, .unknown = true, .assertion = .jpeg, .want = .{ .image = .jpeg } },
        .{ .kind = .image, .bytes = png, .name = "pixel.png", .want = .{ .image = .png } },
        .{ .kind = .image, .bytes = png, .unknown = true, .assertion = .jpeg, .want = .{ .refused = error.ImageMimeMismatch } },
        .{ .kind = .image, .bytes = jpeg, .unknown = true, .want = .{ .refused = error.InvalidInputPart } },
        .{ .kind = .image, .bytes = jpeg[0 .. jpeg.len - 1], .unknown = true, .assertion = .jpeg, .want = .{ .refused = error.TruncatedImage } },
        .{ .kind = .image, .bytes = jpeg[0 .. jpeg.len - 1], .length = jpeg.len, .assertion = .jpeg, .want = .{ .refused = error.ContentChanged } },
        .{ .kind = .image, .bytes = png[0..8], .unknown = true, .assertion = .png, .want = .{ .refused = error.TruncatedImage } },
    };
    for (rows, 0..) |row, index| {
        errdefer std.debug.print("pending part row {d}\n", .{index});
        const unknown: u64 = switch (row.kind) {
            .text => content_string.max_bytes,
            .image => @min((media.Limits{}).max_bytes, content_string.max_bytes),
        };
        const length = if (row.unknown) unknown else row.length orelse row.bytes.len;
        const name: ?parts.Name = if (row.name) |text| try parts.Name.from(text) else null;
        const pending = try testPending(row.kind, row.bytes, length, row.unknown, if (row.unknown) null else row.assertion, name);
        const got = pending.identity(row.assertion);
        switch (row.want) {
            .refused => |err| try std.testing.expectError(err, got),
            .text => {
                const value = try got;
                try std.testing.expect(value.kind == .text);
                try std.testing.expectEqual(@as(u64, row.bytes.len), value.length);
                try std.testing.expectEqualSlices(u8, &content_string.digest(row.bytes), &value.digest);
            },
            .image => |format| {
                const value = try got;
                try std.testing.expectEqual(format, value.kind.image.media.format);
                if (row.name) |text| try std.testing.expectEqualStrings(text, value.kind.image.name.?.slice()) else try std.testing.expectEqual(null, value.kind.image.name);
                try std.testing.expectEqual(@as(u64, row.bytes.len), value.length);
                try std.testing.expectEqualSlices(u8, &content_string.digest(row.bytes), &value.digest);
            },
        }
    }
}
