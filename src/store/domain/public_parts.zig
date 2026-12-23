const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const content_value = @import("../../content_value.zig");
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const parts = @import("content_parts.zig");
const input_parts = @import("../../input_parts.zig");
const action_read = @import("action_read.zig");
const sourced_input = @import("sourced_input.zig");
const rules = @import("../rules/rule.zig");
const Mapped = @import("../../os/pages.zig").Mapped;

pub const Progress = union(enum) {
    pending,
    certified: content_value.Value.Parts,
    part: content_value.Part,
    done,
};

pub const Reader = struct {
    session: Bounded(session_id.max_reference_bytes),
    owner: content_value.Owner,
    phase: enum { resolve, parts, done } = .resolve,
    value: content.Value = undefined,
    cursor: ?Mapped(parts.Cursor) = null,

    pub fn init(session: Bounded(session_id.max_reference_bytes), owner: content_value.Owner) !Reader {
        return .{ .session = session, .owner = owner, .cursor = try Mapped(parts.Cursor).map() };
    }

    pub fn deinit(self: *Reader) void {
        if (self.cursor) |cursor| cursor.unmap();
        self.cursor = null;
        self.phase = .done;
    }
};

comptime {
    if (@sizeOf(Reader) > 512 or @sizeOf(Progress) > 512) @compileError("public part traversal must keep Host stack storage bounded");
}

pub const Reading = struct {
    session: []const u8,
    owner: content_value.Owner,
    target: union(enum) {
        list: struct { reader: *Reader, progress: Progress = .pending },
        part: struct { ordinal: u32, start: u64, stored: content.StoredContent = undefined },
    },
    admission: message.Result = null,
    action: action_read.metadata.Result = null,
    selected: part_row.Result = null,
    queued: bool = false,

    pub fn restart(self: *Reading) void {
        if (self.target == .list and self.target.list.reader.phase == .parts)
            self.target.list.reader.cursor.?.value.pending = .none;
    }

    pub fn step(self: *Reading, r: anytype, first: bool) !enum { rows, raw, done } {
        if (self.target == .list) {
            const list = &self.target.list;
            const reader = list.reader;
            switch (reader.phase) {
                .done => {
                    list.progress = .done;
                    return .done;
                },
                .parts => {
                    if (first) list.progress = switch (try reader.cursor.?.value.step(r)) {
                        .raw => return .raw,
                        .rows => return .rows,
                        .certified => .{ .certified = .{ .identity = reader.value.reference.parts, .owner = reader.owner } },
                        .part => |part| .{ .part = .{ .ordinal = part.ordinal, .kind = part.kind, .reference = part.reference } },
                        .done => blk: {
                            reader.deinit();
                            break :blk .done;
                        },
                    };
                    return .done;
                },
                .resolve => {},
            }
        }
        if (first) {
            self.queued = false;
            if (self.owner.id() == 0 or self.owner.id() > std.math.maxInt(i64)) return error.ContentNotFound;
            switch (self.owner) {
                .message => |id| r.read(message, .{ .session = self.session, .admission = id }, &self.admission),
                .action => |id| r.read(action_read.metadata, .{ .session = self.session, .action_id = id }, &self.action),
            }
            return .rows;
        }
        const value = try self.resolve();
        switch (self.target) {
            .list => |list| {
                list.reader.value = value;
                list.reader.cursor.?.value.init(value);
                list.reader.phase = .parts;
            },
            .part => |*target| {
                if (!self.queued) {
                    r.read(part_row, .{ .content_id = value.content_id, .ordinal = target.ordinal }, &self.selected);
                    self.queued = true;
                    return .rows;
                }
                const row = self.selected orelse return error.ContentNotFound;
                const part = switch (try content.Field.of(row, "part")) {
                    .present => |present| present,
                    .unavailable => return error.ContentNotFound,
                };
                if (part.metadata.private or try input_parts.Form.decode(part.metadata.form) != .bytes) return error.CorruptStore;
                if (target.start > part.metadata.byte_length) return error.RangeOutOfBounds;
                target.stored = .{ .content_id = part.content_id, .reference = .{ .length = part.metadata.byte_length, .digest = part.metadata.digest } };
            },
        }
        return .done;
    }

    fn resolve(self: *Reading) !content.Value {
        const value = switch (self.owner) {
            .message => blk: {
                const found = self.admission orelse return error.ContentNotFound;
                if (!found.consistent) return error.CorruptStore;
                break :blk switch (try content.Field.of(found, "message")) {
                    .present => |present| if (present.metadata.private) return error.CorruptStore else try present.value(),
                    .unavailable => return error.ContentNotFound,
                };
            },
            .action => try (try action_read.resolution(self.action orelse return error.ContentNotFound) orelse return error.ContentNotFound).value() orelse return error.ContentNotFound,
        };
        if (value.reference == .bytes) return error.ContentIsText;
        return value;
    }
};

const message = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ content.Field.columns("message", "m.content_id") ++ ",CASE WHEN " ++
        rules.render(sourced_input.consistent("m", "command")) ++
        " AND (m.turn_id IS NULL OR (t.session_ref=m.session_ref AND EXISTS(SELECT 1 FROM conversation_entry e " ++
        "WHERE e.source_admission_id=m.admission_id AND e.session_ref=m.session_ref AND e.turn_id=m.turn_id AND e.content_id=m.content_id))) " ++
        "THEN 1 ELSE 0 END AS consistent FROM admission m " ++
        content.Field.join("message", "m.content_id") ++ "LEFT JOIN command command ON command.command_key=m.command_key LEFT JOIN turn t ON t.turn_id=m.turn_id " ++
        "WHERE m.admission_id=?2 AND m.source_kind IS NOT NULL AND (m.session_ref=?1 OR m.sender_session_ref=?1)",
    .Args = struct { session: []const u8, admission: u64 },
    .Row = struct { message_ref: rsql.Positive, message_length: ?u64, message_digest: ?[32]u8, message_private: ?bool, message_form: ?u8, consistent: bool },
    .cardinality = .optional,
});

const part_row = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ content.Field.columns("part", "cp.part_content_id") ++ " FROM content_part cp " ++
        content.Field.join("part", "cp.part_content_id") ++ "WHERE cp.content_id=?1 AND cp.ordinal=?2",
    .Args = struct { content_id: u64, ordinal: u32 },
    .Row = struct { part_ref: rsql.Positive, part_length: ?u64, part_digest: ?[32]u8, part_private: ?bool, part_form: ?u8 },
    .cardinality = .optional,
});
