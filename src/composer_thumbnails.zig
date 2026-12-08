//! The thumbnails a terminal holds for the images the composer and the history show. The held images decide which exist:
//! each reconcile uploads a PNG the terminal lacks and forgets one no longer held, so no flag tracks them.
const std = @import("std");
const vaxis = @import("vaxis");
const tile_layout = @import("tile_layout.zig");
const Self = @This();

/// A held image: the draft's pasted images first, then the history images on screen. Its bytes are named by `digest`.
pub const Held = tile_layout.Held;

/// A held image the terminal was sent; `image` is null when sending failed, so the image is not sent again while held.
const Entry = struct { digest: [32]u8, image: ?vaxis.Image };

/// The thumbnails the terminal holds at once. Images past the first `max_tiles` held get no thumbnail, so the terminal's
/// memory does not grow with the draft's cap or the history on screen.
pub const max_tiles = 32;

/// Each held image's thumbnail, in held order; null where the terminal shows none (no kitty graphics, not a PNG, bytes missing).
pub const Shown = [max_tiles]?vaxis.Image;

entries: [max_tiles]?Entry = @splat(null),

/// Brings `terminal`'s thumbnails in line with the first `max_tiles` of `held` and returns them. `terminal` has
/// `upload(gpa, png, width, height) !?vaxis.Image`, which calls `png.read(gpa)` only when it will send the bytes, and
/// `forget(id)`; `files.read(gpa, digest)` returns a held image's bytes.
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
        // A terminal without graphics answers null at no cost, so it is asked again; a failed send is remembered and not retried.
        // Bytes that cannot be read are not remembered either, so the next reconcile asks for them again.
        var unread = false;
        const sent: ?vaxis.Image = if (terminal.upload(gpa, Png(@TypeOf(files)){ .files = files, .digest = image.digest, .unread = &unread }, @intCast(media.width), @intCast(media.height))) |answer|
            answer orelse continue
        else |err| failed: {
            if (unread) continue;
            std.log.warn("sending an image thumbnail to the terminal: {}", .{err});
            break :failed null;
        };
        // Every entry outside the window was forgotten above, so a shown image without one finds a free slot.
        for (&self.entries) |*slot| if (slot.* == null) {
            slot.* = .{ .digest = image.digest, .image = sent };
            break;
        };
        thumbnail.* = sent;
    }
    return shown;
}

/// The thumbnail the terminal holds for a held image by its digest, null while it has none.
pub fn lookup(self: *const Self, digest: [32]u8) ?vaxis.Image {
    return if (self.remembered(digest)) |known| known.image else null;
}

/// One held image's bytes, read from `files` when the terminal asks for them. A read that fails sets `unread`.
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

/// Every held image's bytes are one byte, as the test terminal reads them before it sends.
const good_files = struct {
    fn read(_: @This(), gpa: std.mem.Allocator, _: [32]u8) ![]u8 {
        return gpa.dupe(u8, "p");
    }
}{};

/// Every held image's bytes are missing, as a file the draft image store lost would be.
const missing_files = struct {
    fn read(_: @This(), _: std.mem.Allocator, _: [32]u8) ![]u8 {
        return error.FileNotFound;
    }
}{};

fn testImage(format: @import("input_media.zig").Format, seed: u8) Held {
    return .{ .digest = @splat(seed), .media = .{ .format = format, .width = 3, .height = 2 } };
}

test "composer thumbnails upload each held PNG once, skip JPEG and plain terminals, and forget what is no longer held" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const a = testImage(.png, 1);
    const b = testImage(.png, 2);
    const jpeg = testImage(.jpeg, 3);

    // A JPEG gets no thumbnail; the same PNG pasted twice shares one upload.
    const first = thumbnails.reconcile(gpa, &.{ a, jpeg, a }, &terminal, good_files);
    try std.testing.expectEqual(1, terminal.uploads);
    try std.testing.expectEqual(1, first[0].?.id);
    try std.testing.expectEqual(null, first[1]);
    try std.testing.expectEqual(1, first[2].?.id);
    try std.testing.expectEqual(null, first[3]);

    // Another frame uploads nothing new; adding b uploads only b.
    _ = thumbnails.reconcile(gpa, &.{ a, jpeg, a }, &terminal, good_files);
    const second = thumbnails.reconcile(gpa, &.{ a, b }, &terminal, good_files);
    try std.testing.expectEqual(2, terminal.uploads);
    try std.testing.expectEqual(2, second[1].?.id);
    try std.testing.expectEqual(0, terminal.forgotten.items.len);

    // Dropping a forgets its upload; an empty draft forgets the rest.
    _ = thumbnails.reconcile(gpa, &.{b}, &terminal, good_files);
    try std.testing.expectEqualSlices(u32, &.{1}, terminal.forgotten.items);
    _ = thumbnails.reconcile(gpa, &.{}, &terminal, good_files);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, terminal.forgotten.items);

    // A terminal without graphics shows labels only and is sent nothing.
    var plain: FakeTerminal = .{ .graphics = false };
    defer plain.forgotten.deinit(gpa);
    var none: Self = .{};
    const held = [_]Held{ a, b, a, b, a };
    try std.testing.expectEqual(@as(Shown, @splat(null)), none.reconcile(gpa, &held, &plain, good_files));
    try std.testing.expectEqual(0, plain.uploads);

    // A failed send is tried once while the image stays held, and again only after it was dropped.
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

    // Dropping the first image moves the one past the window into it; the first image's thumbnail is forgotten.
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

    // The draft's images come first; the history image on screen shares the draft's first image's digest.
    const shown = thumbnails.reconcile(gpa, &.{ draft, other, history }, &terminal, good_files);
    try std.testing.expectEqual(2, terminal.uploads);
    try std.testing.expectEqual(shown[0].?.id, shown[2].?.id);
    try std.testing.expectEqual(shown[0].?.id, thumbnails.lookup(draft.digest).?.id);
    try std.testing.expectEqual(shown[1].?.id, thumbnails.lookup(other.digest).?.id);
    try std.testing.expectEqual(null, thumbnails.lookup(@splat(9)));
}

test "missing bytes show no tile, are not remembered as failed, and are read again by the next reconcile" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const a = testImage(.png, 1);

    try std.testing.expectEqual(null, thumbnails.reconcile(gpa, &.{a}, &terminal, missing_files)[0]);
    try std.testing.expectEqual(0, terminal.uploads);
    try std.testing.expectEqual(null, thumbnails.lookup(a.digest));

    // The file is back: the next reconcile reads it and sends it.
    try std.testing.expectEqual(1, thumbnails.reconcile(gpa, &.{a}, &terminal, good_files)[0].?.id);
    try std.testing.expectEqual(1, terminal.uploads);
}
