//! Plain values a chat read takes and gives back: the rows it renders, its image parts, what a
//! copy did, and the calls and files the read runs through.

const std = @import("std");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const status_page = @import("status_page.zig");
const content_value = @import("content_value.zig");
const input_media = @import("input_media.zig");
const slash_commands = @import("slash_commands.zig");
const AnswerRenderer = @import("AnswerRenderer.zig");
const ChatInfo = @import("chat_info.zig");
const View = @import("session_view.zig");
const feed_window = @import("feed_window.zig");
const Key = feed_window.Key;

pub const RenderedRow = struct {
    key: Key,
    offset: u64,
    length: u64,
    tight: bool,
    provisional: bool,
    collapsed_targets: [16]View.Collapsed = undefined,
    collapsed_count: usize = 0,
    ended_turn: ?u64 = null,
    message_key: ?[36]u8 = null,
    excluded_key: ?[36]u8 = null,
    queue_terminal: bool = false,
    at: u64 = 0,
    joins_group: bool = false,
    images: RowImages = .{},
    /// How many pieces the item's text was cut into; the row holds piece `key.piece`.
    pieces: u32 = 1,
    /// Lines at the end of a later piece's text that carry the item's lines for its pin.
    head_lines: u2 = 0,
};

pub const max_row_images = feed_window.max_row_images;

/// One image part of a sent message: where its bytes are read from and what they are. Holds no borrowed bytes.
pub const RowImage = struct {
    owner: content_value.Owner,
    ordinal: u32,
    reference: content_value.Reference,
    media: input_media.Metadata,

    pub fn part(self: RowImage) content_value.Part {
        return .{ .ordinal = self.ordinal, .kind = .{ .image = .{ .media = self.media } }, .reference = self.reference };
    }
};

/// A sent message's first `max_row_images` image parts in part order, and how many image parts it has in all.
pub const RowImages = struct {
    shown: [max_row_images]RowImage = undefined,
    count: u8 = 0,
    total: u32 = 0,

    pub fn slice(self: *const RowImages) []const RowImage {
        return self.shown[0..self.count];
    }

    /// The images as the feed window keeps them: digest and media, and the total.
    pub fn resident(self: *const RowImages) feed_window.Images {
        var images: feed_window.Images = .{ .total = self.total };
        for (self.slice()) |image| images.addPart(image.reference, image.media);
        return images;
    }
};

pub const ConfigureAttempt = union(enum) { edit: ChatInfo.Edit, slash: []u8 };

pub const Configure = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, ConfigureAttempt) anyerror!@import("configure_outcome.zig").Completion;

pub const Command = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, []u8) anyerror!void;

pub const Requests = *const fn (std.process.Init, client.ReadContext, []const u8, []const u8, *std.Io.Writer, *SavedRequests) anyerror!void;

pub const SavedRequests = slash_commands.Requests(protocol.max_key_bytes);

pub const Status = *const fn (std.Io, *const protocol_reply.Current, std.Io.File, *status_page.Session, ?*const status_page.Session, std.Io.File) anyerror!bool;

pub const Copied = union(enum) { no_answer, no_code, too_large, clipboard: AnswerRenderer.LastCode.Range, saved };

pub const Files = struct {
    scratch: std.Io.File,
    action: std.Io.File,
    inspection: std.Io.File,
    details: std.Io.File,
    actions: [2]std.Io.File,
    parts: std.Io.File,
    /// Where a long row is rendered whole and cut into pieces; without it a long row is cut with a notice.
    pieces: ?std.Io.File = null,
};

pub const Target = union(enum) {
    message: View.Collapsed,
    /// One tool row read again: open or closed, and which of its parts show whole.
    tool: struct { key: Key, open: bool, parts: @import("tool_fold.zig").Parts = .{} },
};
