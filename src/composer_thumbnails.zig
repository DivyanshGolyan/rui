const std = @import("std");
const vaxis = @import("vaxis");
const tile_layout = @import("tile_layout.zig");
const Self = @This();

pub const Held = tile_layout.Held;

const Entry = struct { digest: [32]u8, image: ?vaxis.Image, unread: bool = false };

pub const max_tiles = 32;

pub const Holding = struct {
    images: [max_tiles]Held = undefined,
    count: usize = 0,

    pub fn add(self: *Holding, image: Held, how: enum { any, distinct }) void {
        if (self.count == max_tiles) return;
        if (how == .distinct and heldDigest(self.slice(), image.digest)) return;
        self.images[self.count] = image;
        self.count += 1;
    }

    pub fn slice(self: *const Holding) []const Held {
        return self.images[0..self.count];
    }

    pub fn misses(self: *const Holding, shown: []const Held) bool {
        for (shown) |image| if (!heldDigest(self.slice(), image.digest)) return true;
        return false;
    }
};

pub const Shown = [max_tiles]?vaxis.Image;

entries: [max_tiles]?Entry = @splat(null),

pub fn reconcile(self: *Self, gpa: std.mem.Allocator, held: []const Held, terminal: anytype, files: anytype) Shown {
    const window = held[0..@min(held.len, max_tiles)];
    for (&self.entries) |*slot| if (slot.*) |entry| {
        if (heldDigest(window, entry.digest)) continue;
        if (entry.image) |image| terminal.forget(image.id);
        slot.* = null;
    };
    var shown: Shown = @splat(null);
    for (window, shown[0..window.len]) |image, *thumbnail| {
        if (self.remembered(image.digest)) |known| {
            thumbnail.* = known.image;
            continue;
        }
        const media = image.media;
        if (media.format != .png or media.width > std.math.maxInt(u16) or media.height > std.math.maxInt(u16)) continue;
        var unread = false;
        const answer = terminal.upload(gpa, Png(@TypeOf(files)){ .files = files, .digest = image.digest, .unread = &unread }, @intCast(media.width), @intCast(media.height)) catch |err| {
            if (!unread) std.log.warn("sending an image thumbnail to the terminal: {}", .{err});
            self.store(image.digest, null, unread);
            continue;
        };
        const sent = answer orelse continue;
        self.store(image.digest, sent, false);
        thumbnail.* = sent;
    }
    return shown;
}

pub fn liveBytes(self: *const Self) u64 {
    var bytes: u64 = 0;
    for (self.entries) |slot| if (slot) |entry| if (entry.image) |image| {
        bytes += 4 * @as(u64, image.width) * image.height;
    };
    return bytes;
}

pub fn clearUnread(self: *Self) void {
    for (&self.entries) |*slot| if (slot.*) |entry| {
        if (entry.unread) slot.* = null;
    };
}

pub fn lookup(self: *const Self, digest: [32]u8) ?vaxis.Image {
    return if (self.remembered(digest)) |known| known.image else null;
}

fn Png(comptime Files: type) type {
    return struct {
        files: Files,
        digest: [32]u8,
        unread: *bool,

        pub fn read(self: @This(), gpa: std.mem.Allocator) ![]u8 {
            return self.files.read(gpa, self.digest) catch |err| {
                self.unread.* = true;
                return err;
            };
        }
    };
}

fn store(self: *Self, digest: [32]u8, image: ?vaxis.Image, unread: bool) void {
    for (&self.entries) |*slot| if (slot.* == null) {
        slot.* = .{ .digest = digest, .image = image, .unread = unread };
        return;
    };
    unreachable;
}

fn remembered(self: *const Self, digest: [32]u8) ?Entry {
    for (self.entries) |slot| if (slot) |known| if (std.mem.eql(u8, &known.digest, &digest)) return known;
    return null;
}

fn heldDigest(held: []const Held, digest: [32]u8) bool {
    for (held) |image| if (std.mem.eql(u8, &image.digest, &digest)) return true;
    return false;
}

const FakeTerminal = struct {
    graphics: bool = true,
    fail: bool = false,
    next: u32 = 1,
    uploads: u32 = 0,
    forgotten: std.ArrayList(u32) = .empty,

    pub fn upload(self: *FakeTerminal, gpa: std.mem.Allocator, png: anytype, width: u16, height: u16) !?vaxis.Image {
        if (!self.graphics) return null;
        const bytes = try png.read(gpa);
        defer gpa.free(bytes);
        self.uploads += 1;
        if (self.fail) return error.WriteFailed;
        defer self.next += 1;
        return .init(self.next, width, height);
    }

    pub fn forget(self: *FakeTerminal, id: u32) void {
        self.forgotten.append(std.testing.allocator, id) catch unreachable;
    }
};

const good_files = struct {
    fn read(_: @This(), gpa: std.mem.Allocator, _: [32]u8) ![]u8 {
        return gpa.dupe(u8, "p");
    }
}{};

const CountingFiles = struct {
    reads: u32 = 0,
    missing: bool = true,

    pub fn read(self: *CountingFiles, gpa: std.mem.Allocator, _: [32]u8) ![]u8 {
        self.reads += 1;
        if (self.missing) return error.FileNotFound;
        return gpa.dupe(u8, "p");
    }
};

fn testImage(format: @import("input_media.zig").Format, seed: u8) Held {
    return .{ .digest = @splat(seed), .media = .{ .format = format, .width = 3, .height = 2 } };
}

test "composer thumbnails upload each held PNG once, skip other formats and plain terminals, and forget what is no longer held" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const a = testImage(.png, 1);
    const b = testImage(.png, 2);
    const jpeg = testImage(.jpeg, 3);

    const first = thumbnails.reconcile(gpa, &.{ a, jpeg, a, testImage(.gif, 4), testImage(.webp, 5) }, &terminal, good_files);
    try std.testing.expectEqual(1, terminal.uploads);
    try std.testing.expectEqual(1, first[0].?.id);
    try std.testing.expectEqual(null, first[1]);
    try std.testing.expectEqual(1, first[2].?.id);
    try std.testing.expectEqual(null, first[3]);
    try std.testing.expectEqual(null, first[4]);

    _ = thumbnails.reconcile(gpa, &.{ a, jpeg, a }, &terminal, good_files);
    const second = thumbnails.reconcile(gpa, &.{ a, b }, &terminal, good_files);
    try std.testing.expectEqual(2, terminal.uploads);
    try std.testing.expectEqual(2, second[1].?.id);
    try std.testing.expectEqual(0, terminal.forgotten.items.len);

    _ = thumbnails.reconcile(gpa, &.{b}, &terminal, good_files);
    try std.testing.expectEqualSlices(u32, &.{1}, terminal.forgotten.items);
    _ = thumbnails.reconcile(gpa, &.{}, &terminal, good_files);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, terminal.forgotten.items);

    var plain: FakeTerminal = .{ .graphics = false };
    defer plain.forgotten.deinit(gpa);
    var none: Self = .{};
    const held = [_]Held{ a, b, a, b, a };
    try std.testing.expectEqual(@as(Shown, @splat(null)), none.reconcile(gpa, &held, &plain, good_files));
    try std.testing.expectEqual(0, plain.uploads);

    var broken: FakeTerminal = .{ .fail = true };
    defer broken.forgotten.deinit(gpa);
    var failing: Self = .{};
    try std.testing.expectEqual(null, failing.reconcile(gpa, &.{a}, &broken, good_files)[0]);
    try std.testing.expectEqual(null, failing.reconcile(gpa, &.{a}, &broken, good_files)[0]);
    try std.testing.expectEqual(1, broken.uploads);
    _ = failing.reconcile(gpa, &.{}, &broken, good_files);
    try std.testing.expectEqual(0, broken.forgotten.items.len);
    broken.fail = false;
    try std.testing.expect(failing.reconcile(gpa, &.{a}, &broken, good_files)[0] != null);
    try std.testing.expectEqual(2, broken.uploads);
}

test "composer thumbnails cover only the first max_tiles held images and forget one that leaves that window" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    var held: [max_tiles + 1]Held = undefined;
    for (&held, 0..) |*image, seed| image.* = testImage(.png, @intCast(seed));

    const first = thumbnails.reconcile(gpa, &held, &terminal, good_files);
    try std.testing.expectEqual(max_tiles, terminal.uploads);
    try std.testing.expectEqual(max_tiles, first.len);
    try std.testing.expectEqual(max_tiles, first[max_tiles - 1].?.id);

    const second = thumbnails.reconcile(gpa, held[1..], &terminal, good_files);
    try std.testing.expectEqual(max_tiles + 1, terminal.uploads);
    try std.testing.expectEqual(max_tiles + 1, second[max_tiles - 1].?.id);
    try std.testing.expectEqualSlices(u32, &.{1}, terminal.forgotten.items);
}

test "one upload per digest serves a draft image and a history image of the same bytes" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const draft = testImage(.png, 1);
    const other = testImage(.png, 2);
    const history: Held = .{ .digest = draft.digest, .media = draft.media };

    const shown = thumbnails.reconcile(gpa, &.{ draft, other, history }, &terminal, good_files);
    try std.testing.expectEqual(2, terminal.uploads);
    try std.testing.expectEqual(shown[0].?.id, shown[2].?.id);
    try std.testing.expectEqual(shown[0].?.id, thumbnails.lookup(draft.digest).?.id);
    try std.testing.expectEqual(shown[1].?.id, thumbnails.lookup(other.digest).?.id);
    try std.testing.expectEqual(null, thumbnails.lookup(@splat(9)));
}

test "an unread digest is read once across reconciles until clearUnread, then read again" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const a = testImage(.png, 1);
    var files: CountingFiles = .{};

    try std.testing.expectEqual(null, thumbnails.reconcile(gpa, &.{a}, &terminal, &files)[0]);
    try std.testing.expectEqual(null, thumbnails.reconcile(gpa, &.{a}, &terminal, &files)[0]);
    try std.testing.expectEqual(null, thumbnails.reconcile(gpa, &.{a}, &terminal, &files)[0]);
    try std.testing.expectEqual(1, files.reads);
    try std.testing.expectEqual(0, terminal.uploads);
    try std.testing.expectEqual(null, thumbnails.lookup(a.digest));

    thumbnails.clearUnread();
    try std.testing.expectEqual(null, thumbnails.reconcile(gpa, &.{a}, &terminal, &files)[0]);
    try std.testing.expectEqual(2, files.reads);
    _ = thumbnails.reconcile(gpa, &.{a}, &terminal, &files);
    try std.testing.expectEqual(2, files.reads);

    files.missing = false;
    thumbnails.clearUnread();
    try std.testing.expectEqual(1, thumbnails.reconcile(gpa, &.{a}, &terminal, &files)[0].?.id);
    try std.testing.expectEqual(3, files.reads);
    try std.testing.expectEqual(1, terminal.uploads);
}

test "a holding keeps the draft's images as given, skips history images it holds, and detects replacements at capacity" {
    const media: @import("input_media.zig").Metadata = undefined;
    var holding: Holding = .{};
    holding.add(.{ .digest = @splat(1), .media = media }, .any);
    holding.add(.{ .digest = @splat(1), .media = media }, .any);
    holding.add(.{ .digest = @splat(1), .media = media }, .distinct);
    try std.testing.expectEqual(@as(usize, 2), holding.slice().len);
    const shown = [_]Held{ .{ .digest = @splat(1), .media = media }, .{ .digest = @splat(2), .media = media } };
    try std.testing.expect(holding.misses(&shown));
    try std.testing.expect(!holding.misses(shown[0..1]));
    for (0..max_tiles) |_| holding.add(.{ .digest = @splat(3), .media = media }, .any);
    try std.testing.expectEqual(@as(usize, max_tiles), holding.slice().len);
    try std.testing.expect(holding.misses(&shown));
}
