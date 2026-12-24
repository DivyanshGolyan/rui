const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_archive = @import("session_archive.zig");
const session_id = @import("session_id.zig");
const store_path = @import("store_path.zig");
const workspace_path = @import("workspace_path.zig");
const change_ring = @import("change_ring.zig");
const cli_value = @import("cli_value.zig");
const ToolsField = @import("command_input.zig").ToolsField;
const connection = @import("connection.zig");
const session_work = @import("session_work.zig");
const content_value = @import("content_value.zig");
const tool_presentation = @import("tool_presentation.zig");
const content_string = @import("content_string.zig");
const model_capability = @import("model_capability.zig");
const retry_policy = @import("retry_policy.zig");
const transport_policy = @import("transport_policy.zig");

pub const session_list_page_size: usize = 8;
pub const max_window_rows: usize = 40;
pub const max_first_prefix_bytes: usize = 512;
pub const ListDelta = enum { not_modified, changed, full, window };

pub const ListSessions = struct {
    archive: session_archive.Filter = .active,
    store: Bounded(store_path.max_bytes) = .{},
    workspace: ?Bounded(workspace_path.max_bytes) = null,
    after: u64 = 0,
    ceiling: u64 = 0,
    since: ?change_ring.Token = null,
    changed: ?ChangedCursor = null,
    window: ?ArchivedWindow = null,

    pub const ChangedCursor = struct { through: u64, after_reference: change_ring.Id };

    pub const Read = union(enum) {
        window: ArchivedWindow,
        changed: struct { since: u64, through: u64 },
        all,
    };

    pub fn read(self: *const ListSessions, instance: [16]u8, generation: u64) Read {
        if (self.window) |window| return .{ .window = window };
        const since = self.since orelse return .all;
        const through = if (self.changed) |changed| changed.through else generation;
        if (!std.mem.eql(u8, &since.instance, &instance) or through > generation) return .all;
        return .{ .changed = .{ .since = since.generation, .through = through } };
    }

    pub fn validate(self: *const ListSessions) error{InvalidCursor}!void {
        if (self.after > std.math.maxInt(i64) or self.ceiling > std.math.maxInt(i64) or
            (self.after == 0 and self.ceiling != 0) or
            (self.after != 0 and self.after > self.ceiling)) return error.InvalidCursor;
        if (self.since != null and self.after != 0) return error.InvalidCursor;
        if (self.window) |window| {
            if (self.archive != .archived or self.workspace != null or self.since != null or self.changed != null or self.after != 0 or self.ceiling != 0) return error.InvalidCursor;
            if (window.rows == 0 or window.rows > max_window_rows) return error.InvalidCursor;
            switch (window.cursor) {
                .head, .tail => {},
                .below, .above => |key| if (key == 0 or key > std.math.maxInt(i64)) return error.InvalidCursor,
            }
            return;
        }
        if (self.changed) |changed| {
            const since = self.since orelse return error.InvalidCursor;
            if (changed.through < since.generation or !session_id.valid(&changed.after_reference)) return error.InvalidCursor;
        }
    }
};

pub const Row = struct {
    read_version: change_ring.Token = .{ .instance = @splat(0), .generation = 0 },
    archive_state: session_archive.State,
    pin_order: ?@import("session_pin.zig").PinOrder = null,
    reference: []const u8,
    archive_seq: ?ArchiveSeq = null,
    parent: ?[]const u8,
    creator: ?[]const u8 = null,
    workspace: []const u8,
    provider: connection.Name,
    model: []const u8,
    tools: []const []const u8,
    permission_mode: cli_value.PermissionMode,
    label: ?[]const u8,
    created_at: u64,
    state_change_at: u64,
    subtree_state_change_at: u64,
    descendant_count: u64,
    descendant_needs_you_count: u64,
    revision: u64,
    end: u64,
    first_message: ?FirstMessage,
    work: session_work.Work,
    peers: Peers,
};

pub const RowText = struct {
    reference: []const u8,
    parent: ?[]const u8,
    creator: ?[]const u8,
    workspace: []const u8,
    model: []const u8,
    label: ?[]const u8,
};

pub fn validRow(row: *const Row) bool {
    if (connection.Name.parse(row.provider.slice()) == null) return false;
    _ = ToolsField.of(row.tools) catch return false;
    return validFields(row, .{ .reference = row.reference, .parent = row.parent, .creator = row.creator, .workspace = row.workspace, .model = row.model, .label = row.label });
}

pub fn validFields(row: anytype, text: RowText) bool {
    if (!session_id.valid(text.reference) or !validLink(text.parent, text.reference) or !validLink(text.creator, text.reference)) return false;
    if (!validText(text.workspace, workspace_path.max_bytes) or !validText(text.model, model_capability.max_model_bytes) or !validLabel(text.label)) return false;
    if (!validOptionalNumber(row.pin_order) or !validOptionalNumber(row.archive_seq) or !validOptionalNumber(row.peers.from_person_at)) return false;
    if (!validNumber(row.created_at) or !validNumber(row.state_change_at) or !validNumber(row.subtree_state_change_at) or !validNumber(row.revision)) return false;
    if (row.descendant_count > max_number or row.end > max_number) return false;
    if (row.state_change_at < row.created_at or row.subtree_state_change_at < row.state_change_at or row.descendant_needs_you_count > row.descendant_count) return false;
    if ((row.archive_state == .active) != (row.archive_seq == null)) return false;
    if (!validWork(row.work)) return false;
    const first = row.first_message orelse return row.peers.from_person_at == null and row.work.turn == null;
    return validFirst(first) and first.position <= row.end and (first.sender != null or row.peers.from_person_at != null);
}

pub fn validArchivedRow(row: *const ArchivedRow) bool {
    if (!session_id.valid(row.reference) or !validLabel(row.label)) return false;
    if (!validNumber(row.archive_seq) or !validNumber(row.stopped_at)) return false;
    if (row.first_prefix) |prefix| if (prefix.len > max_first_prefix_bytes or !std.unicode.utf8ValidateSlice(prefix)) return false;
    return if (row.first) |first| validFirst(first) else true;
}

const max_number: u64 = std.math.maxInt(i64);

fn validNumber(value: u64) bool {
    return value != 0 and value <= max_number;
}

fn validOptionalNumber(value: ?u64) bool {
    return if (value) |number| validNumber(number) else true;
}

fn validLink(link: ?[]const u8, reference: []const u8) bool {
    const other = link orelse return true;
    return session_id.valid(other) and !std.mem.eql(u8, other, reference);
}

fn validText(text: []const u8, max: usize) bool {
    return text.len != 0 and text.len <= max and std.unicode.utf8ValidateSlice(text);
}

fn validLabel(label: ?[]const u8) bool {
    return if (label) |words| tool_presentation.validLabel(words) else true;
}

fn validFirst(first: anytype) bool {
    if (!validNumber(first.position) or !validNumber(first.admission) or !validNumber(first.admitted_at)) return false;
    if (first.sender) |*sender| {
        const reference = if (@hasField(@TypeOf(sender.*), "session")) sender.session.slice() else sender.slice();
        if (!session_id.valid(reference)) return false;
    }
    return switch (first.content) {
        .unavailable => true,
        .value => |value| value.identity().length <= content_string.max_bytes and switch (value) {
            .text => true,
            .parts => |parts| switch (parts.owner) {
                inline else => |owner| validNumber(owner),
            },
        },
    };
}

fn validWork(work: anytype) bool {
    if ((work.turn == null) != (work.operation == null)) return false;
    if (!validOptionalNumber(work.turn) or !validOptionalNumber(work.operation) or !validOptionalNumber(work.first_action)) return false;
    if (work.actions.interrupt) |target| if (!validNumber(target.turn) or !validNumber(target.operation)) return false;
    if (!validOptionalNumber(work.actions.decide) or !validOptionalNumber(work.actions.retry_offer)) return false;
    if (!validNumber(work.state.since())) return false;
    return switch (work.state) {
        .retrying => |retry| validNumber(retry.due_at_ms) and validText(retry.cause.slice(), session_work.max_code_bytes) and validNumber(retry.attempt) and !retry_policy.isFinal(retry.attempt),
        .bash => |bash| validNumber(bash.running) and bash.approvals <= max_number and (bash.call orelse 0) <= max_number and
            (if (bash.description) |*text| tool_presentation.ToolPresentation.validDescription(text.slice()) else true),
        .failed => |failed| validText(failed.code.slice(), session_work.max_code_bytes) and validOptionalNumber(failed.resets_at) and
            (failed.resets_at == null or transport_policy.Quota.ofFailureCode(failed.code.slice()) != null),
        .idle, .pending, .working, .approval, .stopping, .finished, .stopped => true,
    };
}

pub const Snapshot = struct {
    read_version: change_ring.Token = .{ .instance = @splat(0), .generation = 0 },
    work: session_work.Work,
};

pub const FirstMessage = struct {
    position: u64,
    admission: u64,
    admitted_at: u64,
    sender: ?Bounded(session_id.max_reference_bytes),
    content: content_value.Available,
};

pub const Peers = struct { from_person_at: ?u64 };

pub const ArchiveSeq = u64;

pub const ArchivedCursor = union(enum) {
    head,
    tail,
    below: ArchiveSeq,
    above: ArchiveSeq,
};

pub const ArchivedWindow = struct { cursor: ArchivedCursor, rows: u8 };

pub const archived_cursor_text_bytes = "above:".len + std.fmt.count("{d}", .{std.math.maxInt(i64)});

pub fn formatArchivedCursor(cursor: ArchivedCursor, buffer: *[archived_cursor_text_bytes]u8) []const u8 {
    return switch (cursor) {
        .head => "head",
        .tail => "tail",
        .below => |key| std.fmt.bufPrint(buffer, "below:{d}", .{key}) catch unreachable,
        .above => |key| std.fmt.bufPrint(buffer, "above:{d}", .{key}) catch unreachable,
    };
}

pub fn parseArchivedCursor(text: []const u8) error{InvalidCursor}!ArchivedCursor {
    if (std.mem.eql(u8, text, "head")) return .head;
    if (std.mem.eql(u8, text, "tail")) return .tail;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidCursor;
    const digits = text[colon + 1 ..];
    if (digits.len == 0 or digits.len > 19 or (digits.len > 1 and digits[0] == '0')) return error.InvalidCursor;
    for (digits) |byte| if (byte < '0' or byte > '9') return error.InvalidCursor;
    const key = std.fmt.parseUnsigned(u64, digits, 10) catch return error.InvalidCursor;
    if (key == 0 or key > std.math.maxInt(i64)) return error.InvalidCursor;
    if (std.mem.eql(u8, text[0..colon], "below")) return .{ .below = key };
    if (std.mem.eql(u8, text[0..colon], "above")) return .{ .above = key };
    return error.InvalidCursor;
}

pub const ArchivedRow = struct {
    reference: []const u8,
    archive_seq: ArchiveSeq,
    stopped_at: u64,
    label: ?[]const u8,
    first: ?FirstMessage,
    first_prefix: ?[]const u8,

    pub const max_json_bytes: usize = 4911;
};

pub const Tail = union(enum) {
    full: struct { since: []const u8, after: u64, ceiling: u64 },
    changed: struct { since: []const u8, through: u64, after_reference: *const change_ring.Id },
    last: struct { delta: ListDelta, since: []const u8 },
    window: struct { since: []const u8, first: ?ArchiveSeq, last: ?ArchiveSeq, more_above: bool, more_below: bool },
};

test "a list reads its archived window, else the changes since a token this Store issued up to now, else every Session" {
    const here: [16]u8 = @splat(1);
    const there: [16]u8 = @splat(2);
    const after: change_ring.Id = @splat('a');
    const window: ArchivedWindow = .{ .cursor = .head, .rows = 5 };
    const Case = struct { request: ListSessions, want: ListSessions.Read };
    const rows = [_]Case{
        .{ .request = .{}, .want = .all },
        .{ .request = .{ .window = window, .archive = .archived }, .want = .{ .window = window } },
        .{ .request = .{ .window = window, .since = .{ .instance = here, .generation = 3 } }, .want = .{ .window = window } },
        .{ .request = .{ .since = .{ .instance = here, .generation = 3 } }, .want = .{ .changed = .{ .since = 3, .through = 9 } } },
        .{ .request = .{ .since = .{ .instance = here, .generation = 9 } }, .want = .{ .changed = .{ .since = 9, .through = 9 } } },
        .{ .request = .{ .since = .{ .instance = here, .generation = 12 } }, .want = .{ .changed = .{ .since = 12, .through = 9 } } },
        .{ .request = .{ .since = .{ .instance = there, .generation = 3 } }, .want = .all },
        .{ .request = .{ .since = .{ .instance = here, .generation = 3 }, .changed = .{ .through = 7, .after_reference = after } }, .want = .{ .changed = .{ .since = 3, .through = 7 } } },
        .{ .request = .{ .since = .{ .instance = here, .generation = 3 }, .changed = .{ .through = 9, .after_reference = after } }, .want = .{ .changed = .{ .since = 3, .through = 9 } } },
        .{ .request = .{ .since = .{ .instance = here, .generation = 3 }, .changed = .{ .through = 10, .after_reference = after } }, .want = .all },
        .{ .request = .{ .since = .{ .instance = there, .generation = 3 }, .changed = .{ .through = 7, .after_reference = after } }, .want = .all },
        .{ .request = .{ .changed = .{ .through = 7, .after_reference = after } }, .want = .all },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, row.request.read(here, 9));
}
