const std = @import("std");

pub const State = enum { selected, shadowed, missing, unavailable };

pub fn directory(entry: []const u8) []const u8 {
    return if (entry.len == 0) "." else entry;
}

pub const Walk = struct {
    ours: ?[]const u8,
    shadowing: ?[]const u8 = null,

    pub fn found(self: *Walk, at: []const u8, physical: []const u8) ?State {
        if (self.ours) |ours| if (std.mem.eql(u8, physical, ours)) return if (self.shadowing == null) .selected else .shadowed;
        if (self.shadowing == null) self.shadowing = at;
        return null;
    }
};

test "an empty PATH entry searches the working directory and any other entry searches itself" {
    const Row = struct { entry: []const u8, want: []const u8 };
    for ([_]Row{
        .{ .entry = "", .want = "." },
        .{ .entry = ".", .want = "." },
        .{ .entry = "/usr/bin", .want = "/usr/bin" },
        .{ .entry = "bin", .want = "bin" },
    }) |row| try std.testing.expectEqualStrings(row.want, directory(row.entry));
}

test "the first executable rui on PATH selects ours, shadows it when another came first, and otherwise names the first other" {
    const Found = struct { at: []const u8, physical: []const u8 };
    const Row = struct { ours: ?[]const u8, found: []const Found, state: State, shadowing: ?[]const u8 };
    for ([_]Row{
        .{ .ours = "/home/a/.local/bin", .found = &.{}, .state = .missing, .shadowing = null },
        .{ .ours = "/home/a/.local/bin", .found = &.{.{ .at = "/alias", .physical = "/home/a/.local/bin" }}, .state = .selected, .shadowing = null },
        .{ .ours = "/home/a/.local/bin", .found = &.{ .{ .at = "/usr/bin", .physical = "/usr/bin" }, .{ .at = "/alias", .physical = "/home/a/.local/bin" } }, .state = .shadowed, .shadowing = "/usr/bin" },
        .{ .ours = "/home/a/.local/bin", .found = &.{ .{ .at = "/usr/bin", .physical = "/usr/bin" }, .{ .at = "/opt/bin", .physical = "/opt/bin" } }, .state = .missing, .shadowing = "/usr/bin" },
        .{ .ours = "/home/a/.local/bin", .found = &.{ .{ .at = "/usr/bin", .physical = "/usr/bin" }, .{ .at = "/opt/bin", .physical = "/opt/bin" }, .{ .at = ".", .physical = "/home/a/.local/bin" } }, .state = .shadowed, .shadowing = "/usr/bin" },
        .{ .ours = "/home/a/.local/bin", .found = &.{ .{ .at = "/alias", .physical = "/home/a/.local/bin" }, .{ .at = "/usr/bin", .physical = "/usr/bin" } }, .state = .selected, .shadowing = null },
        .{ .ours = "/home/a/.local/bin", .found = &.{.{ .at = "/home/a/.local", .physical = "/home/a/.local" }}, .state = .missing, .shadowing = "/home/a/.local" },
        .{ .ours = null, .found = &.{.{ .at = "/home/a/.local/bin", .physical = "/home/a/.local/bin" }}, .state = .missing, .shadowing = "/home/a/.local/bin" },
        .{ .ours = null, .found = &.{}, .state = .missing, .shadowing = null },
    }) |row| {
        var walk: Walk = .{ .ours = row.ours };
        const state = for (row.found) |found| {
            if (walk.found(found.at, found.physical)) |state| break state;
        } else .missing;
        try std.testing.expectEqual(row.state, state);
        if (row.shadowing) |at| try std.testing.expectEqualStrings(at, walk.shadowing.?) else try std.testing.expectEqual(null, walk.shadowing);
    }
}
