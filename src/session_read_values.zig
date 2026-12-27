const std = @import("std");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const status_page = @import("status_page.zig");
const content_value = @import("content_value.zig");
const input_media = @import("input_media.zig");
const slash_commands = @import("slash_commands.zig");
const ChatInfo = @import("chat_info.zig");
const View = @import("session_view.zig");
const feed_window = @import("feed_window.zig");
const Key = feed_window.Key;

pub const RenderedRow = struct {
    key: Key,
    offset: u64,
    length: u64,
    tight: bool,
    collapsed_targets: [16]View.Collapsed = undefined,
    collapsed_count: usize = 0,
    ended_turn: ?u64 = null,
    error_copy: ?View.ErrorCopy = null,
    message_key: ?[36]u8 = null,
    has_source: bool = false,
    excluded_key: ?[36]u8 = null,
    queue_terminal: bool = false,
    at: u64 = 0,
    joins_group: bool = false,
    steps: feed_window.Steps = .ordinary,
    images: RowImages = .{},
    pieces: u32 = 1,
    head_bytes: u16 = 0,
    image_mode: @import("part_text.zig").ImageMode = .none,

    pub fn residentImages(self: *const RenderedRow) feed_window.Images {
        var images: feed_window.Images = .{ .total = self.images.total, .mode = self.image_mode };
        for (self.images.slice()) |image| images.addPart(image.reference, image.media);
        return images;
    }
};

pub const max_row_images = feed_window.max_row_images;

pub const RowImage = struct {
    owner: content_value.Owner,
    ordinal: u32,
    reference: content_value.Reference,
    media: input_media.Metadata,

    pub fn part(self: RowImage) content_value.Part {
        return .{ .ordinal = self.ordinal, .kind = .{ .image = .{ .media = self.media } }, .reference = self.reference };
    }
};

pub const RowImages = struct {
    failure: ?Failure = null,
    shown: [max_row_images]RowImage = undefined,
    count: u8 = 0,
    total: u32 = 0,

    const Failure = enum { list, content };

    pub fn failed(self: *RowImages, stage: Failure, err: anyerror) error{Cancelled}!void {
        if (err == error.Cancelled) return error.Cancelled;
        self.failure = stage;
    }

    pub fn add(self: *RowImages, image: RowImage) void {
        self.total += 1;
        if (self.count == max_row_images) return;
        self.shown[self.count] = image;
        self.count += 1;
    }

    pub fn slice(self: *const RowImages) []const RowImage {
        return self.shown[0..self.count];
    }
};

pub const ConfigureAttempt = union(enum) { edit: ChatInfo.Edit, slash: []u8 };

pub const Configure = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, ConfigureAttempt) anyerror!@import("configure_outcome.zig").Completion;

pub const Command = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, []u8) anyerror!void;

pub const Requests = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, *std.Io.Writer, *SavedRequests) anyerror!void;

pub const SavedRequests = slash_commands.Requests(protocol.max_key_bytes);

pub const Status = *const fn (std.Io, *const protocol_reply.Current, std.Io.File, *status_page.Session, ?*const status_page.Session, std.Io.File) anyerror!bool;

pub const Copied = @import("answer_copy.zig").Copied;

pub const Files = struct {
    scratch: std.Io.File,
    action: std.Io.File,
    inspection: std.Io.File,
    details: std.Io.File,
    actions: [2]std.Io.File,
    parts: std.Io.File,
    pieces: ?std.Io.File = null,
};

pub const Target = union(enum) {
    group: feed_window.StepRange,
    tool: struct { key: Key, open: bool, parts: @import("tool_fold.zig").Parts = .{} },
};

test "a row shows its first images up to the cap and counts every image it holds" {
    const Row = struct { added: u32, count: u8, last_shown: ?u32 };
    for ([_]Row{
        .{ .added = 0, .count = 0, .last_shown = null },
        .{ .added = 1, .count = 1, .last_shown = 0 },
        .{ .added = max_row_images - 1, .count = max_row_images - 1, .last_shown = max_row_images - 2 },
        .{ .added = max_row_images, .count = max_row_images, .last_shown = max_row_images - 1 },
        .{ .added = max_row_images + 1, .count = max_row_images, .last_shown = max_row_images - 1 },
        .{ .added = 3 * max_row_images, .count = max_row_images, .last_shown = max_row_images - 1 },
    }) |row| {
        var images: RowImages = .{};
        for (0..row.added) |ordinal| images.add(.{ .owner = .{ .message = 1 }, .ordinal = @intCast(ordinal), .reference = .{ .length = 1, .digest = @splat(0) }, .media = .{ .format = .png, .width = 1, .height = 1 } });
        try std.testing.expectEqual(row.added, images.total);
        try std.testing.expectEqual(row.count, images.count);
        try std.testing.expectEqual(row.last_shown, if (images.count == 0) null else images.slice()[images.count - 1].ordinal);
    }
}
