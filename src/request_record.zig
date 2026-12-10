const std = @import("std");
const protocol = @import("protocol.zig");

const extension = ".json";

pub fn valid(handle: []const u8) bool {
    if (handle.len != 36) return false;
    for (handle, 0..) |byte, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (byte != '-') return false;
        } else if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return false;
    }
    return true;
}

pub fn path(directory: []const u8, handle: []const u8, buffer: []u8) error{ InvalidRequestHandle, NoSpaceLeft }![]const u8 {
    if (!valid(handle)) return error.InvalidRequestHandle;
    return std.fmt.bufPrint(buffer, "{s}/{s}" ++ extension, .{ directory, handle });
}

pub fn privateDirectory(mode: u32) error{InsecureRecordDirectory}!void {
    if (mode & 0o077 != 0) return error.InsecureRecordDirectory;
}

pub fn listed(is_file: bool, name: []const u8) ?[]const u8 {
    if (!is_file or !std.mem.endsWith(u8, name, extension)) return null;
    const handle = name[0 .. name.len - extension.len];
    return if (valid(handle)) handle else null;
}

pub const Saved = struct {
    store: []const u8,
    kind: protocol.CommandKind,
    session: []const u8,
};

pub const Observed = struct {
    accepted: bool,
    kind: ?protocol.CommandKind,
    target: ?protocol.Bounded(protocol.max_session_bytes),
};

pub const Belonging = enum {
    other,
    this_session,
    once_host_names_it,

    pub fn of(saved: Saved, store_identity: []const u8, session: []const u8) Belonging {
        if (!std.mem.eql(u8, saved.store, store_identity)) return .other;
        if ((saved.kind == .configure or saved.kind == .message) and saved.session.len == 0) return .once_host_names_it;
        return if (std.mem.eql(u8, saved.session, session)) .this_session else .other;
    }
};

pub fn named(saved: protocol.CommandKind, observed: Observed, session: []const u8) bool {
    if (!observed.accepted or observed.kind != saved) return false;
    const target = observed.target orelse return false;
    return target.eql(session);
}

test "a handle is 36 lowercase hex digits with dashes at 8, 13, 18 and 23" {
    const Row = struct { handle: []const u8, want: bool };
    for ([_]Row{
        .{ .handle = "01234567-89ab-4cde-8012-3456789abcde", .want = true },
        .{ .handle = "ffffffff-ffff-ffff-ffff-ffffffffffff", .want = true },
        .{ .handle = "", .want = false },
        .{ .handle = "01234567-89ab-4cde-8012-3456789abcd", .want = false },
        .{ .handle = "01234567-89ab-4cde-8012-3456789abcdef", .want = false },
        .{ .handle = "01234567-89AB-4cde-8012-3456789abcde", .want = false },
        .{ .handle = "01234567-89ab-4cde-8012-3456789abcdg", .want = false },
        .{ .handle = "0123456789ab-4cde-8012-3456789abcde-", .want = false },
        .{ .handle = "01234567x89ab-4cde-8012-3456789abcde", .want = false },
        .{ .handle = "01234567-89ab-4cde-8012-3456789abc/e", .want = false },
    }) |row| try std.testing.expectEqual(row.want, valid(row.handle));
}

test "a record's file is its valid handle with the json extension, and a listing reads it back" {
    var buffer: [64]u8 = undefined;
    const handle = "01234567-89ab-4cde-8012-3456789abcde";
    try std.testing.expectEqualStrings("/r/" ++ handle ++ ".json", try path("/r", handle, &buffer));
    try std.testing.expectError(error.InvalidRequestHandle, path("/r", "", &buffer));
    try std.testing.expectError(error.InvalidRequestHandle, path("/r", "../" ++ handle, &buffer));
    var short: [8]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, path("/r", handle, &short));
    const Row = struct { is_file: bool, name: []const u8, want: ?[]const u8 };
    for ([_]Row{
        .{ .is_file = true, .name = handle ++ ".json", .want = handle },
        .{ .is_file = false, .name = handle ++ ".json", .want = null },
        .{ .is_file = true, .name = handle, .want = null },
        .{ .is_file = true, .name = handle ++ ".json.tmp", .want = null },
        .{ .is_file = true, .name = "invalid.json", .want = null },
        .{ .is_file = true, .name = ".json", .want = null },
        .{ .is_file = true, .name = "01234567-89AB-4cde-8012-3456789abcde.json", .want = null },
    }) |row| {
        const got = listed(row.is_file, row.name);
        if (row.want) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
}

test "a record directory admits only its owner" {
    const Row = struct { mode: u32, want: error{InsecureRecordDirectory}!void };
    for ([_]Row{
        .{ .mode = 0o700, .want = {} },
        .{ .mode = 0o40700, .want = {} },
        .{ .mode = 0o500, .want = {} },
        .{ .mode = 0o000, .want = {} },
        .{ .mode = 0o710, .want = error.InsecureRecordDirectory },
        .{ .mode = 0o701, .want = error.InsecureRecordDirectory },
        .{ .mode = 0o720, .want = error.InsecureRecordDirectory },
        .{ .mode = 0o704, .want = error.InsecureRecordDirectory },
        .{ .mode = 0o777, .want = error.InsecureRecordDirectory },
        .{ .mode = 0o40755, .want = error.InsecureRecordDirectory },
    }) |row| try std.testing.expectEqual(row.want, privateDirectory(row.mode));
}

test "a saved request belongs to its own Store's Session, and a creation only once the Host names that Session" {
    const Row = struct { saved: Saved, want: Belonging };
    const store = "store-identity";
    for ([_]Row{
        .{ .saved = .{ .store = store, .kind = .session_stop, .session = "k7m2qx" }, .want = .this_session },
        .{ .saved = .{ .store = store, .kind = .session_stop, .session = "p1q2r3" }, .want = .other },
        .{ .saved = .{ .store = "other-store", .kind = .session_stop, .session = "k7m2qx" }, .want = .other },
        .{ .saved = .{ .store = store, .kind = .configure, .session = "k7m2qx" }, .want = .this_session },
        .{ .saved = .{ .store = store, .kind = .message, .session = "p1q2r3" }, .want = .other },
        .{ .saved = .{ .store = store, .kind = .configure, .session = "" }, .want = .once_host_names_it },
        .{ .saved = .{ .store = store, .kind = .message, .session = "" }, .want = .once_host_names_it },
        .{ .saved = .{ .store = "other-store", .kind = .message, .session = "" }, .want = .other },
        .{ .saved = .{ .store = store, .kind = .session_archive, .session = "" }, .want = .other },
    }) |row| try std.testing.expectEqual(row.want, Belonging.of(row.saved, store, "k7m2qx"));
}

test "the Host names a creation's Session only by accepting that same kind of command for it" {
    var mine: protocol.Bounded(protocol.max_session_bytes) = .{};
    try mine.set("k7m2qx");
    var theirs: protocol.Bounded(protocol.max_session_bytes) = .{};
    try theirs.set("p1q2r3");
    const Row = struct { saved: protocol.CommandKind, observed: Observed, want: bool };
    for ([_]Row{
        .{ .saved = .configure, .observed = .{ .accepted = true, .kind = .configure, .target = mine }, .want = true },
        .{ .saved = .message, .observed = .{ .accepted = true, .kind = .message, .target = mine }, .want = true },
        .{ .saved = .message, .observed = .{ .accepted = false, .kind = .message, .target = mine }, .want = false },
        .{ .saved = .message, .observed = .{ .accepted = true, .kind = .configure, .target = mine }, .want = false },
        .{ .saved = .message, .observed = .{ .accepted = true, .kind = null, .target = mine }, .want = false },
        .{ .saved = .message, .observed = .{ .accepted = true, .kind = .message, .target = theirs }, .want = false },
        .{ .saved = .message, .observed = .{ .accepted = true, .kind = .message, .target = null }, .want = false },
    }) |row| try std.testing.expectEqual(row.want, named(row.saved, row.observed, "k7m2qx"));
}
