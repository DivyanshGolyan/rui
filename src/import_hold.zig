const std = @import("std");

pub const Hold = enum { admitted, unsaved, refused };

pub fn of(own_key: ?[]const u8, command_key: []const u8, importing: bool, next: bool) Hold {
    const own = own_key orelse return if (importing) .refused else .admitted;
    return if (importing and next and std.mem.eql(u8, command_key, own)) .admitted else .unsaved;
}

test "an importing Session admits only the import's own next step, answers any other import step unsaved, and refuses every other command" {
    const own = "rui.core/import/3/7";
    const Row = struct { own_key: ?[]const u8, command_key: []const u8 = own, importing: bool, next: bool, want: Hold };
    for ([_]Row{
        .{ .own_key = own, .importing = true, .next = true, .want = .admitted },
        .{ .own_key = own, .command_key = "rui.core/import/3/8", .importing = true, .next = true, .want = .unsaved },
        .{ .own_key = own, .importing = true, .next = false, .want = .unsaved },
        .{ .own_key = own, .importing = false, .next = true, .want = .unsaved },
        .{ .own_key = own, .importing = false, .next = false, .want = .unsaved },
        .{ .own_key = null, .importing = false, .next = false, .want = .admitted },
        .{ .own_key = null, .importing = false, .next = true, .want = .admitted },
        .{ .own_key = null, .importing = true, .next = false, .want = .refused },
        .{ .own_key = null, .importing = true, .next = true, .want = .refused },
    }) |row| try std.testing.expectEqual(row.want, of(row.own_key, row.command_key, row.importing, row.next));
}
