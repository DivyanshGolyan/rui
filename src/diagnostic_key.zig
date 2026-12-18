const std = @import("std");
const read = @import("diagnostic_read.zig");
const Bounded = @import("bounded.zig").Bounded;

pub const Owner = enum { model, attempted, unattempted, legacy_terminal };

pub const Key = struct {
    owner: Owner,
    id: u64,
    occurrence: u64,

    pub fn of(subject: read.Subject) Key {
        return switch (subject) {
            .model => |m| .{ .owner = .model, .id = m.operation, .occurrence = m.attempt },
            .action => |a| .{ .owner = switch (a.edge) {
                .attempted => .attempted,
                .unattempted => .unattempted,
                .legacy_terminal => .legacy_terminal,
            }, .id = a.id, .occurrence = a.occurrence },
        };
    }

    pub fn subjectOf(self: Key) error{InvalidCursor}!read.Subject {
        const subject: read.Subject = switch (self.owner) {
            .model => .{ .model = .{ .operation = self.id, .attempt = self.occurrence } },
            else => .{ .action = .{ .id = self.id, .occurrence = self.occurrence, .edge = switch (self.owner) {
                .model => unreachable,
                .attempted => .attempted,
                .unattempted => .unattempted,
                .legacy_terminal => .legacy_terminal,
            } } },
        };
        if (!subject.valid()) return error.InvalidCursor;
        return subject;
    }
};

pub const cursor_bytes = 128;
pub const Token = Bounded(cursor_bytes);

pub fn encode(store: []const u8, cursor: read.Cursor) Token {
    const key = Key.of(cursor.after);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(store, &digest, .{});
    var token: Token = .{};
    const value = std.fmt.bufPrint(&token.bytes, "{s}.{s}.{d}.{s}.{d}.{d}", .{ std.fmt.bytesToHex(digest[0..16].*, .lower), cursor.session, cursor.created_seq, @tagName(key.owner), key.id, key.occurrence }) catch unreachable;
    token.len = value.len;
    return token;
}

fn number(text: ?[]const u8) error{InvalidCursor}!u64 {
    return std.fmt.parseInt(u64, text orelse return error.InvalidCursor, 10) catch error.InvalidCursor;
}

pub fn decode(store: []const u8, text: []const u8) error{InvalidCursor}!read.Cursor {
    var parts = std.mem.splitScalar(u8, text, '.');
    _ = parts.next();
    const session = parts.next() orelse return error.InvalidCursor;
    if (!@import("session_id.zig").valid(session)) return error.InvalidCursor;
    const created_seq = try number(parts.next());
    const owner = std.meta.stringToEnum(Owner, parts.next() orelse return error.InvalidCursor) orelse return error.InvalidCursor;
    const id = try number(parts.next());
    const key: Key = .{ .owner = owner, .id = id, .occurrence = try number(parts.next()) };
    const cursor: read.Cursor = .{ .session = session[0..6].*, .created_seq = created_seq, .after = try key.subjectOf() };
    try (read.Request{ .selector = .{ .list = cursor } }).validate();
    if (!encode(store, cursor).eql(text)) return error.InvalidCursor;
    return cursor;
}

test "diagnostics cursor binds Store and preserves each subject" {
    for (std.enums.values(Owner)) |owner| {
        const key: Key = .{ .owner = owner, .id = std.math.maxInt(i64), .occurrence = if (owner == .model) 4 else std.math.maxInt(i64) };
        const cursor: read.Cursor = .{ .session = "k7m2qx".*, .created_seq = std.math.maxInt(i64), .after = try key.subjectOf() };
        const token = encode("store-a", cursor);
        try std.testing.expectEqualDeep(cursor, try decode("store-a", token.slice()));
        try std.testing.expectError(error.InvalidCursor, decode("store-b", token.slice()));
        try std.testing.expectError(error.InvalidCursor, decode("store-a", token.slice()[1..]));
    }
}
