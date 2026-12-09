//! A chat read as the task runs it: the handles it reads through, the request frozen when it
//! starts, and the slot its result lands in. Shells hold a Job only while its read runs.

const std = @import("std");
const reads = @import("session_read_values.zig");
const client = @import("client.zig");
const status_page = @import("status_page.zig");
const draft_image_store = @import("draft_image_store.zig");
const Viewport = @import("ConversationViewport.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const feed_reads = @import("feed_reads.zig");
const feed_window = @import("feed_window.zig");
const Input = @import("SessionInput.zig");
const Submission = @import("SessionSubmission.zig");
const ChatInfo = @import("chat_info.zig");
const slash_commands = @import("slash_commands.zig").conversation;
const background_list = @import("background_list.zig");
const session_line = @import("session_line.zig");
const queued_line = @import("queued_line.zig");
const ReadPhase = @import("session_departure.zig").ReadPhase;
const Key = feed_window.Key;
const FeedPolicy = feed_reads.Policy(Key);
const Files = reads.Files;
const Command = reads.Command;
const Configure = reads.Configure;
const Requests = reads.Requests;
const Status = reads.Status;
const Line = session_line.Line;
const Moment = session_line.Moment;
const Inspection = @import("slash_route.zig").Inspection;
const RenderedRow = reads.RenderedRow;
const Copied = reads.Copied;
const SavedRequests = reads.SavedRequests;
const Target = reads.Target;

/// The handles a read runs with: where it reads and writes, never what it decides to read.
pub const Env = struct {
    init: std.process.Init = undefined,
    home: []const u8 = "",
    store: []const u8 = "",
    session: []const u8 = "",
    files: Files = undefined,
    command: Command = undefined,
    configure: ?Configure = null,
    requests: Requests = undefined,
    status: Status = undefined,
    interrupted: *client.Cancellation = undefined,
    status_shown: ?*const status_page.Session = null,
    status_taken: ?*status_page.Session = null,
    status_actions: std.Io.File = undefined,
    /// Where shown images' bytes are put when `Request.tiles` is on; null leaves the bytes unread.
    images: ?draft_image_store.Store = null,
    /// Where a row too long for the feed is rendered whole and cut into pieces; null cuts it with a notice.
    pieces: ?Pieced = null,

    pub const Pieced = struct { file: std.Io.File, cache: *Pieces };
    pub const Pieces = @import("feed_pieces.zig").Pieces(RenderedRow);
    pub const Drawn = @import("feed_pieces.zig").Drawn;
};

/// What a read is asked to do, as plain values frozen when it starts.
pub const Request = struct {
    colour: bool = false,
    unicode_script: bool = true,
    width_method: Viewport.Method = .wcwidth,
    /// A chat-info edit to save; label and model text live in `command_text`, so a copied Request still reads its own text.
    info: ?Info = null,
    info_slash: bool = false,
    configure_keys: [@import("overview_view.zig").max_requests]@import("configure_outcome.zig").Original = undefined,
    configure_count: usize = 0,
    phase: ReadPhase = .activity,
    cursor: protocol_reply.ActivityCursor = .{},
    opening: bool = false,
    /// Which feed read this job makes, when its phase reads the feed.
    feed_read: feed_reads.Read = .opening,
    feed_page: ?FeedPolicy.Page = null,
    reveal: ?Key = null,
    target: ?Target = null,
    opened: feed_window.Opened = .{},
    parts: feed_window.OpenParts = .{},
    recall: ?Input.Step = null,
    queued_line: u64 = 0,
    local_message_key: ?[36]u8 = null,
    accepted: ?Submission.Probe = null,
    inspection_kind: Inspection = .requests,
    command_text: [@import("pending_command.zig").command_capacity]u8 = undefined,
    command_text_length: usize = 0,
    inspection_submission: ?Submission.View = null,
    open_status: bool = false,
    watch_status: bool = false,
    /// The composer's background list is open, so each read takes the running tools' rows, not only reads after a change.
    read_tools: bool = false,
    line_read: ?Moment = null,
    hint_first: ?Line.First = null,
    provider: ?@import("connection.zig").Name = null,
    /// Whether the read carries sent messages' images and puts the shown ones' bytes in the draft store.
    tiles: bool = false,

    const Info = union(enum) {
        value: ChatInfo.Edit,
        text: struct { kind: enum { model, label }, length: usize },
    };

    pub fn setInfoEdit(self: *Request, edit: ChatInfo.Edit) !void {
        self.info = switch (try edit.copiedInto(&self.command_text)) {
            .model => |text| .{ .text = .{ .kind = .model, .length = text.len } },
            .label => |text| .{ .text = .{ .kind = .label, .length = text.len } },
            else => |value| .{ .value = value },
        };
    }

    /// The read opened the chat or read its status for the info page.
    pub fn readsStatus(self: *const Request) bool {
        return self.opening or self.open_status or self.watch_status;
    }

    /// The read carries the typed `/reload-skills` command; a chat-info edit's text, or a read with no
    /// command text, is no command.
    pub fn reloadsSkills(self: *const Request) bool {
        const text = self.command_text[0..self.command_text_length];
        if (self.info != null or text.len == 0 or text[0] != '/') return false;
        return switch (slash_commands.parse(text)) {
            .command => |command| command.name == .@"reload-skills",
            else => false,
        };
    }

    pub fn infoEdit(self: *const Request) ?ChatInfo.Edit {
        return switch (self.info orelse return null) {
            .value => |value| value,
            .text => |text| switch (text.kind) {
                .model => .{ .model = self.command_text[0..text.length] },
                .label => .{ .label = self.command_text[0..text.length] },
            },
        };
    }
};

pub const Job = struct {
    env: Env = .{},
    request: Request = .{},
    result: Result = .{},

    pub const Result = struct {
        work: protocol.PageWork = .{},
        line: ?Line = null,
        hint: ?session_line.Hint.Found = null,
        status: bool = false,
        tools: ?background_list.Rows = null,
        rows: [16]RenderedRow = undefined,
        row_count: usize = 0,
        low: ?Key = null,
        high: ?Key = null,
        at_start: bool = false,
        at_end: bool = false,
        new_rows: usize = 0,
        queued: protocol.Queued = .{},
        queue_cutoff: ?u64 = null,
        queued_line: ?queued_line.Shown = null,
        accepted: ?Submission.Verdict = null,
        calls: protocol.CallActivity = .{},
        cursor: protocol_reply.ActivityCursor = .{},
        rendering: bool = false,
        reveal_detail: bool = false,
        /// The feed row a reveal landed on: the target itself, or the tool row that answers a call.
        landed: ?Key = null,
        command_stderr_restored: bool = false,
        configure: @import("configure_outcome.zig").Completion = .{},
        configure_resolved: [@import("overview_view.zig").max_requests]@import("configure_outcome.zig").Resolved = undefined,
        configure_resolved_count: usize = 0,
        action: ?u64 = null,
        output_length: u64 = 0,
        copied: Copied = .no_answer,
        requests: SavedRequests = .{},
        recalled: ?Input.Found = null,
        recall_passed: bool = false,

        /// The rows this read staged, in page order.
        pub fn shownRows(self: *const Result) []const RenderedRow {
            return self.rows[0..self.row_count];
        }

        /// The configure receipts this read found settled.
        pub fn resolvedConfigures(self: *const Result) []const @import("configure_outcome.zig").Resolved {
            return self.configure_resolved[0..self.configure_resolved_count];
        }
    };

    /// The row a reveal shows: the one it landed on, else the one asked for.
    pub fn revealed(self: *const Job) ?Key {
        return self.result.landed orelse self.request.reveal;
    }

    pub fn sessionProvider(self: *const Job) ?@import("connection.zig").Name {
        return if (self.result.line) |line| line.provider else self.request.provider;
    }
};

test "only a typed /reload-skills command reloads skills; other commands and a chat-info edit's text do not" {
    const Case = struct { text: []const u8, info: bool, reloads: bool };
    for ([_]Case{
        .{ .text = "/reload-skills", .info = false, .reloads = true },
        .{ .text = "/reload-tools", .info = false, .reloads = false },
        .{ .text = "reload-skills", .info = false, .reloads = false },
        .{ .text = "", .info = false, .reloads = false },
        .{ .text = "/reload-skills", .info = true, .reloads = false },
    }) |case| {
        // A Request is too large for a test thread's stack.
        const request = try std.testing.allocator.create(Request);
        defer std.testing.allocator.destroy(request);
        request.* = .{};
        @memcpy(request.command_text[0..case.text.len], case.text);
        request.command_text_length = case.text.len;
        if (case.info) request.info = .{ .text = .{ .kind = .label, .length = case.text.len } };
        try std.testing.expectEqual(case.reloads, request.reloadsSkills());
    }
}
