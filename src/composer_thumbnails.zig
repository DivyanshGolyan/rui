//! The thumbnails a terminal holds for the draft's pasted images. The held images decide which exist: each
//! reconcile uploads a PNG the terminal lacks and forgets one no longer held, so no flag tracks them.
const std = @import("std");
const vaxis = @import("vaxis");
const Input = @import("SessionInput.zig");
const Self = @This();

/// A held image the terminal was sent; `image` is null when sending failed, so the image is not sent again while held.
const Entry = struct { digest: [32]u8, image: ?vaxis.Image };

/// The thumbnails the composer shows and the terminal holds at once. Images past the first `max_tiles` in paste order
/// get a label only, so the terminal's memory does not grow with the draft's cap.
pub const max_tiles = 32;

/// Each shown image's thumbnail, in paste order; null where the terminal shows none (no kitty graphics, not a PNG).
pub const Shown = [max_tiles]?vaxis.Image;

entries: [max_tiles]?Entry = @splat(null),

/// Brings `terminal`'s thumbnails in line with the first `max_tiles` of `held` and returns them. `terminal` has
/// `upload(gpa, png, width, height) !?vaxis.Image`, which calls `png.read(gpa)` only when it will send the bytes, and
/// `forget(id)`; `files.read(gpa, digest)` returns a held image's bytes.
pub fn reconcile(self: *Self, gpa: std.mem.Allocator, held: []const Input.Image, terminal: anytype, files: anytype) Shown {
    const window = held[0..@min(held.len, max_tiles)];
    for (&self.entries) |*slot| if (slot.*) |entry| {
        if (heldDigest(window, entry.digest)) continue;
        if (entry.image) |image| terminal.forget(image.id);
        slot.* = null;
    };
    var shown: Shown = @splat(null);
    for (window, shown[0..window.len]) |image, *thumbnail| {
        if (self.remembered(image.identity.digest)) |known| {
            thumbnail.* = known.image;
            continue;
        }
        const media = image.identity.kind.image.media;
        if (media.format != .png or media.width > std.math.maxInt(u16) or media.height > std.math.maxInt(u16)) continue;
        // A terminal without graphics answers null at no cost, so it is asked again; a failed send is remembered and not retried.
        const sent: ?vaxis.Image = if (terminal.upload(gpa, Png(@TypeOf(files)){ .files = files, .digest = image.digest() }, @intCast(media.width), @intCast(media.height))) |answer|
            answer orelse continue
        else |err| failed: {
            std.log.warn("sending an image thumbnail to the terminal: {}", .{err});
            break :failed null;
        };
        // Every entry outside the window was forgotten above, so a shown image without one finds a free slot.
        for (&self.entries) |*slot| if (slot.* == null) {
            slot.* = .{ .digest = image.identity.digest, .image = sent };
            break;
        };
        thumbnail.* = sent;
    }
    return shown;
}

/// One held image's bytes, read from `files` when the terminal asks for them.
fn Png(comptime Files: type) type {
    return struct {
        files: Files,
        digest: [32]u8,

        pub fn read(self: @This(), gpa: std.mem.Allocator) ![]u8 {
            return self.files.read(gpa, self.digest);
        }
    };
}

fn remembered(self: *const Self, digest: [32]u8) ?Entry {
    for (self.entries) |slot| if (slot) |known| if (std.mem.eql(u8, &known.digest, &digest)) return known;
    return null;
}

fn heldDigest(held: []const Input.Image, digest: [32]u8) bool {
    for (held) |image| if (std.mem.eql(u8, &image.identity.digest, &digest)) return true;
    return false;
}

const FakeTerminal = struct {
    graphics: bool = true,
    fail: bool = false,
    next: u32 = 1,
    uploads: u32 = 0,
    forgotten: std.ArrayList(u32) = .empty,

    pub fn upload(self: *FakeTerminal, _: std.mem.Allocator, _: anytype, width: u16, height: u16) !?vaxis.Image {
        if (!self.graphics) return null;
        self.uploads += 1;
        if (self.fail) return error.WriteFailed;
        defer self.next += 1;
        return .init(self.next, width, height);
    }

    pub fn forget(self: *FakeTerminal, id: u32) void {
        self.forgotten.append(std.testing.allocator, id) catch unreachable;
    }
};

/// No test terminal reads the bytes it is sent.
const no_files = struct {
    fn read(_: @This(), _: std.mem.Allocator, _: [32]u8) ![]u8 {
        return error.Unread;
    }
}{};

fn testImage(bytes: []const u8, format: @import("input_media.zig").Format, seed: u8) Input.Image {
    return .{ .identity = .{ .length = bytes.len, .digest = @splat(seed), .kind = .{ .image = .{ .media = .{ .format = format, .width = 3, .height = 2 } } } } };
}

test "composer thumbnails upload each held PNG once, skip JPEG and plain terminals, and forget what is no longer held" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    const a = testImage("a", .png, 1);
    const b = testImage("b", .png, 2);
    const jpeg = testImage("j", .jpeg, 3);

    // A JPEG gets no thumbnail; the same PNG pasted twice shares one upload.
    const first = thumbnails.reconcile(gpa, &.{ a, jpeg, a }, &terminal, no_files);
    try std.testing.expectEqual(1, terminal.uploads);
    try std.testing.expectEqual(1, first[0].?.id);
    try std.testing.expectEqual(null, first[1]);
    try std.testing.expectEqual(1, first[2].?.id);
    try std.testing.expectEqual(null, first[3]);

    // Another frame uploads nothing new; adding b uploads only b.
    _ = thumbnails.reconcile(gpa, &.{ a, jpeg, a }, &terminal, no_files);
    const second = thumbnails.reconcile(gpa, &.{ a, b }, &terminal, no_files);
    try std.testing.expectEqual(2, terminal.uploads);
    try std.testing.expectEqual(2, second[1].?.id);
    try std.testing.expectEqual(0, terminal.forgotten.items.len);

    // Dropping a forgets its upload; an empty draft forgets the rest.
    _ = thumbnails.reconcile(gpa, &.{b}, &terminal, no_files);
    try std.testing.expectEqualSlices(u32, &.{1}, terminal.forgotten.items);
    _ = thumbnails.reconcile(gpa, &.{}, &terminal, no_files);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, terminal.forgotten.items);

    // A terminal without graphics shows labels only and is sent nothing.
    var plain: FakeTerminal = .{ .graphics = false };
    defer plain.forgotten.deinit(gpa);
    var none: Self = .{};
    const held = [_]Input.Image{ a, b, a, b, a };
    try std.testing.expectEqual(@as(Shown, @splat(null)), none.reconcile(gpa, &held, &plain, no_files));
    try std.testing.expectEqual(0, plain.uploads);

    // A failed send is tried once while the image stays held, and again only after it was dropped.
    var broken: FakeTerminal = .{ .fail = true };
    defer broken.forgotten.deinit(gpa);
    var failing: Self = .{};
    try std.testing.expectEqual(null, failing.reconcile(gpa, &.{a}, &broken, no_files)[0]);
    try std.testing.expectEqual(null, failing.reconcile(gpa, &.{a}, &broken, no_files)[0]);
    try std.testing.expectEqual(1, broken.uploads);
    _ = failing.reconcile(gpa, &.{}, &broken, no_files);
    try std.testing.expectEqual(0, broken.forgotten.items.len);
    broken.fail = false;
    try std.testing.expect(failing.reconcile(gpa, &.{a}, &broken, no_files)[0] != null);
    try std.testing.expectEqual(2, broken.uploads);
}

test "composer thumbnails cover only the first max_tiles held images and forget one that leaves that window" {
    const gpa = std.testing.allocator;
    var terminal: FakeTerminal = .{};
    defer terminal.forgotten.deinit(gpa);
    var thumbnails: Self = .{};
    var held: [max_tiles + 1]Input.Image = undefined;
    for (&held, 0..) |*image, seed| image.* = testImage("p", .png, @intCast(seed));

    const first = thumbnails.reconcile(gpa, &held, &terminal, no_files);
    try std.testing.expectEqual(max_tiles, terminal.uploads);
    try std.testing.expectEqual(max_tiles, first.len);
    try std.testing.expectEqual(max_tiles, first[max_tiles - 1].?.id);

    // Dropping the first image moves the one past the window into it; the first image's thumbnail is forgotten.
    const second = thumbnails.reconcile(gpa, held[1..], &terminal, no_files);
    try std.testing.expectEqual(max_tiles + 1, terminal.uploads);
    try std.testing.expectEqual(max_tiles + 1, second[max_tiles - 1].?.id);
    try std.testing.expectEqualSlices(u32, &.{1}, terminal.forgotten.items);
}
