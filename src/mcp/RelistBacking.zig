const std = @import("std");
const Capture = @import("AnswerCapture.zig");
const Listing = @import("Listing.zig");
const pages = @import("../os/pages.zig");
const RelistBacking = @This();
const Hash = std.crypto.hash.sha2.Sha256;

sealed: Capture.SealedFile,

pub const Range = struct {
    offset: usize,
    end: usize,
    count: usize,
    digest: [32]u8,
};

pub const Builder = struct {
    capture: Capture,

    pub fn init(storage: Capture.Storage, window: []u8) Builder {
        return .{ .capture = .init(storage, window, 0) };
    }

    pub fn deinit(self: *Builder) void {
        self.capture.reset();
    }

    pub fn append(self: *Builder, entries: []const Listing.Entry) !Range {
        const offset = self.capture.progress().received;
        var hash = Hash.init(.{});
        for (entries) |entry| {
            const description = entry.description orelse "";
            var header: [17]u8 = undefined;
            header[0] = @intCast(entry.name.len);
            std.mem.writeInt(u64, header[1..9], description.len, .little);
            std.mem.writeInt(u64, header[9..17], entry.input_schema.len, .little);
            for ([_][]const u8{ &header, entry.name, description, entry.input_schema }) |part| {
                hash.update(part);
                try self.capture.sink().writeAll(part);
            }
        }
        return .{ .offset = @intCast(offset), .end = @intCast(self.capture.progress().received), .count = entries.len, .digest = hash.finalResult() };
    }

    pub fn finish(self: *Builder) !RelistBacking {
        return .{ .sealed = try self.capture.seal(.file) };
    }
};

pub const View = struct {
    bytes: []align(std.heap.page_size_min) const u8 = &.{},

    pub fn deinit(self: View) void {
        pages.unmapReadOnly(self.bytes);
    }

    fn take(bytes: *[]const u8, length: u64) ![]const u8 {
        if (length > bytes.len) return error.BadCatalogBacking;
        const n: usize = @intCast(length);
        const part = bytes.*[0..n];
        bytes.* = bytes.*[n..];
        return part;
    }

    pub fn read(self: View, allocator: std.mem.Allocator, range: Range) ![]const Listing.Entry {
        if (range.end > self.bytes.len or range.offset > range.end) return error.BadCatalogBacking;
        var bytes: []const u8 = self.bytes[range.offset..range.end];
        var digest: [32]u8 = undefined;
        Hash.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &range.digest) or range.count > bytes.len / 17) return error.BadCatalogBacking;
        const entries = try allocator.alloc(Listing.Entry, range.count);
        errdefer allocator.free(entries);
        for (entries) |*entry| {
            const header = try take(&bytes, 17);
            const name = try take(&bytes, header[0]);
            const description = try take(&bytes, std.mem.readInt(u64, header[1..9], .little));
            const schema = try take(&bytes, std.mem.readInt(u64, header[9..17], .little));
            entry.* = .{ .name = name, .description = description, .input_schema = schema };
        }
        if (bytes.len != 0) return error.BadCatalogBacking;
        return entries;
    }
};

pub fn view(self: RelistBacking) !View {
    return .{ .bytes = try self.sealed.map() };
}

pub fn deinit(self: RelistBacking) void {
    self.sealed.deinit();
}

test "MCP relist backing releases all mappings between refreshes and rejects damaged ranges" {
    var used: std.atomic.Value(u64) = .init(0);
    var storage = Listing.testingBacking();
    storage.budget.used = &used;
    var window: [8]u8 = undefined;
    var writer = Builder.init(storage, &window);
    defer writer.deinit();
    const empty = try writer.append(&.{});
    const pair = try writer.append(&.{
        .{ .name = "same", .description = null, .input_schema = "{}" },
        .{ .name = "same", .description = "other", .input_schema = "{}" },
    });
    {
        const backing = try writer.finish();
        defer backing.deinit();
        for (0..2) |_| {
            const mapped = try backing.view();
            defer mapped.deinit();
            try std.testing.expectEqual(0, (try mapped.read(std.testing.allocator, empty)).len);
            const entries = try mapped.read(std.testing.allocator, pair);
            defer std.testing.allocator.free(entries);
            try std.testing.expectEqualStrings("same", entries[0].name);
            try std.testing.expectEqualStrings("other", entries[1].description.?);
            var bad = pair;
            bad.end -= 1;
            try std.testing.expectError(error.BadCatalogBacking, mapped.read(std.testing.allocator, bad));
        }
        try std.testing.expectEqual(pair.end, used.load(.acquire));
    }
    try std.testing.expectEqual(0, used.load(.acquire));
}
