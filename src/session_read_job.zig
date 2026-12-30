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
const slash_route = @import("slash_route.zig");
const RenderedRow = reads.RenderedRow;
const Copied = reads.Copied;
const SavedRequests = reads.SavedRequests;
const Target = reads.Target;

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
    images: ?draft_image_store.Store = null,
    pieces: ?Pieced = null,
    diagrams: ?*@import("diagram_feed.zig").Batch = null,

    pub const Pieced = struct { file: std.Io.File, cache: *Pieces };
    pub const Pieces = @import("feed_pieces.zig").Pieces(RenderedRow);
    pub const Drawn = @import("feed_pieces.zig").Drawn;
};

pub const Scan = struct {
    page: FeedPolicy.Page,
    end: ?u64 = null,
    queued_line: u64 = 0,
    line_read: ?Moment = null,
    open_status: bool = false,
    watch_status: bool = false,
    read_tools: bool = false,
};

pub const Activity = struct {
    scan: Scan,
    accepted: ?Submission.Probe = null,
};

pub const Permission = struct {
    scan: Scan,
    opening_owed: bool = false,
};

pub const Asked = struct {
    scan: Scan,
    accepted: ?Submission.Probe,
    reads_status: bool,
};

pub const Fill = struct {
    page: FeedPolicy.Page,
    members: ?feed_window.StepRange = null,
};

pub const Reveal = struct { key: Key, restore: bool = false };

pub const Info = union(enum) {
    value: ChatInfo.Edit,
    text: struct { kind: enum { model, label }, length: usize },

    pub fn of(edit: ChatInfo.Edit) Info {
        return switch (edit) {
            .model => |value| .{ .text = .{ .kind = .model, .length = value.len } },
            .label => |value| .{ .text = .{ .kind = .label, .length = value.len } },
            else => .{ .value = edit },
        };
    }
};

pub const Inspect = union(enum) {
    command: struct { length: usize = 0, slash: bool = false },
    edit: Info,
    copy_answer: @FieldType(slash_route.Inspection, "copy"),
    copy_message: feed_window.MessageCopy,
    requests: struct { configure_count: usize = 0, submission: ?@import("chat_compose.zig").Inspection = null },
};

pub const Read = union(enum) {
    activity: Activity,
    permission: Permission,
    fill: Fill,
    reveal: Reveal,
    tool: Target,
    images: feed_window.Window.RowRefresh,
    recall: Input.Step,
    hint: Line.First,
    inspection: Inspect,

    pub fn phase(self: *const Read) ReadPhase {
        return switch (self.*) {
            .activity => .activity,
            .permission => .permission,
            .fill, .reveal => .fill,
            .tool => .tool,
            .images => .images,
            .recall => .recall,
            .hint => .hint,
            .inspection => .inspection,
        };
    }

    pub fn feed(self: *const Read) ?feed_reads.Read {
        return switch (self.*) {
            .activity => |activity| if (activity.scan.page.direction == .backward) .opening else .scan,
            .permission => .scan,
            .fill => |fill| if (fill.page.direction == .backward) .fill_above else .fill_below,
            .reveal => .fill_below,
            .tool, .images, .recall, .hint, .inspection => null,
        };
    }

    pub fn activityPage(self: *const Read) ?*const Scan {
        return switch (self.*) {
            .activity => |*activity| &activity.scan,
            .permission => |*permission| &permission.scan,
            else => null,
        };
    }

    pub fn activityOrIdle(self: *const Read) Asked {
        const scan: Scan = if (self.activityPage()) |asked| asked.* else .{ .page = (FeedPolicy.Cycle{}).page() };
        const opening = switch (self.*) {
            .activity => self.feed().? == .opening,
            .permission => |permission| permission.opening_owed,
            else => false,
        };
        return .{
            .scan = scan,
            .accepted = if (self.* == .activity) self.activity.accepted else null,
            .reads_status = opening or scan.open_status or scan.watch_status,
        };
    }

    pub fn rowRefresh(self: *const Read) ?feed_window.Window.RowRefresh {
        return if (self.* == .images) self.images else null;
    }

    pub fn hintFirst(self: *const Read) ?Line.First {
        return if (self.* == .hint) self.hint else null;
    }

    pub fn messageCopy(self: *const Read) ?feed_window.MessageCopy {
        return if (self.* == .inspection and self.inspection == .copy_message) self.inspection.copy_message else null;
    }
};

pub const Request = struct {
    colour: bool = false,
    unicode_script: bool = true,
    width_method: Viewport.Method = .wcwidth,
    tiles: bool = false,
    expansions: feed_window.Tools.Read = .{},
    provider: ?@import("connection.zig").Name = null,
    local_message_key: ?[36]u8 = null,
    read: Read = .{ .activity = .{ .scan = .{ .page = (FeedPolicy.Cycle{}).page() } } },
    text: [@import("pending_command.zig").command_capacity]u8 = undefined,
    configure_keys: [@import("overview_view.zig").max_requests]@import("configure_outcome.zig").Original = undefined,

    pub fn holdCommand(self: *Request, line: []const u8) void {
        @memcpy(self.text[0..line.len], line);
    }

    pub fn holdEdit(self: *Request, edit: ChatInfo.Edit) !void {
        _ = try edit.copiedInto(&self.text);
    }

    pub fn reloadsSkills(self: *const Request) bool {
        const length = switch (self.read) {
            .inspection => |inspection| if (inspection == .command) inspection.command.length else return false,
            else => return false,
        };
        const line = self.text[0..length];
        if (line.len == 0 or line[0] != '/') return false;
        return switch (slash_commands.parse(line)) {
            .command => |command| command.name == .@"reload-skills",
            else => false,
        };
    }

    pub fn infoEdit(self: *const Request) ?ChatInfo.Edit {
        const info = switch (self.read) {
            .inspection => |inspection| if (inspection == .edit) inspection.edit else return null,
            else => return null,
        };
        return switch (info) {
            .value => |value| value,
            .text => |held| switch (held.kind) {
                .model => .{ .model = self.text[0..held.length] },
                .label => .{ .label = self.text[0..held.length] },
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
        page: ?FeedPolicy.Page = null,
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
        watched_admission: ?@import("queue_lifecycle.zig").WatchedAdmission = null,
        queued_line: ?queued_line.Shown = null,
        accepted: ?Submission.Verdict = null,
        calls: protocol.CallActivity = .{},
        cursor: protocol_reply.ActivityCursor = .{},
        rendering: bool = false,
        landed: ?Key = null,
        near: bool = false,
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

        pub fn shownRows(self: *const Result) []const RenderedRow {
            return self.rows[0..self.row_count];
        }

        pub fn resolvedConfigures(self: *const Result) []const @import("configure_outcome.zig").Resolved {
            return self.configure_resolved[0..self.configure_resolved_count];
        }
    };

    pub fn revealed(self: *const Job) ?Key {
        if (self.result.landed) |key| return key;
        return switch (self.request.read) {
            .reveal => |reveal| reveal.key,
            else => null,
        };
    }
};

test "each read gives its phase" {
    const key: Key = .{ .position = 1 };
    const page = (FeedPolicy.Cycle{}).page();
    const cases = [_]struct { read: Read, phase: ReadPhase }{
        .{ .read = .{ .activity = .{ .scan = .{ .page = page } } }, .phase = .activity },
        .{ .read = .{ .permission = .{ .scan = .{ .page = page } } }, .phase = .permission },
        .{ .read = .{ .fill = .{ .page = page } }, .phase = .fill },
        .{ .read = .{ .reveal = .{ .key = key } }, .phase = .fill },
        .{ .read = .{ .tool = .{ .tool = .{ .key = key, .open = true } } }, .phase = .tool },
        .{ .read = .{ .images = .{ .key = key, .inserted = 0 } }, .phase = .images },
        .{ .read = .{ .recall = .{ .from = null, .older = true, .revision = 0 } }, .phase = .recall },
        .{ .read = .{ .hint = .{ .position = 1, .content = .unavailable } }, .phase = .hint },
        .{ .read = .{ .inspection = .{ .command = .{} } }, .phase = .inspection },
    };
    try std.testing.expectEqual(@typeInfo(Read).@"union".field_names.len, cases.len);
    for (cases) |case| try std.testing.expectEqual(case.phase, case.read.phase());
}

test "only a typed /reload-skills command reloads skills; other commands and a chat-info edit's text do not" {
    const Case = struct { text: []const u8, info: bool, reloads: bool };
    for ([_]Case{
        .{ .text = "/reload-skills", .info = false, .reloads = true },
        .{ .text = "/reload-tools", .info = false, .reloads = false },
        .{ .text = "reload-skills", .info = false, .reloads = false },
        .{ .text = "", .info = false, .reloads = false },
        .{ .text = "/reload-skills", .info = true, .reloads = false },
    }) |case| {
        const request = try std.testing.allocator.create(Request);
        defer std.testing.allocator.destroy(request);
        request.* = .{};
        const edit: ChatInfo.Edit = .{ .label = case.text };
        request.read = .{ .inspection = if (case.info) .{ .edit = .of(edit) } else .{ .command = .{ .length = case.text.len } } };
        if (case.info) try request.holdEdit(edit) else request.holdCommand(case.text);
        try std.testing.expectEqual(case.reloads, request.reloadsSkills());
    }
}
