//! Join the two Settings readings by connection name. Entry revisions belong to the saved file.
const std = @import("std");
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const Label = @import("provider_route.zig").Label;
const SavedConnections = @import("host_start.zig").SavedConnections;
const Saved = @import("host_start.zig").SavedConnection;

pub const max_rows = connection.max_served + connection.max_list;

pub const Row = struct {
    name: connection.Name,
    saved: ?*const Saved = null,
    loaded: ?*const protocol.ConnectionFact = null,
    retired: bool = false,

    pub const Status = enum {
        active,
        saved_only,
        active_label_changed,
        active_removal_saved,
        unavailable,
    };

    pub fn label(self: *const Row) []const u8 {
        if (self.saved) |saved| return saved.label.slice();
        return self.loaded.?.label.slice();
    }

    pub fn status(self: *const Row) Status {
        const fact = self.loaded orelse return .saved_only;
        if (fact.route == .unserved) return if (self.saved != null) .saved_only else .unavailable;
        if (self.retired) return .active_removal_saved;
        if (self.saved) |saved| if (!saved.label.eql(fact.label.slice())) return .active_label_changed;
        return .active;
    }
};

/// Keep the running Host's order and attach matching saved entries. Append entries only in the saved file in file order.
/// `snapshot` carries saved definitions and retirement from the same read.
pub fn join(out: *[max_rows]Row, snapshot: ?*const SavedConnections, loaded: []const protocol.ConnectionFact) []const Row {
    const saved = if (snapshot) |reading| reading.slice() else &.{};
    var len: usize = 0;
    var matched: std.StaticBitSet(connection.max_list) = .empty;
    for (loaded) |*fact| {
        var row: Row = .{ .name = fact.name, .loaded = fact };
        for (saved, 0..) |*item, index| {
            if (fact.name.eql(item.name)) {
                row.saved = item;
                matched.set(index);
                break;
            }
        } else if (snapshot) |reading| {
            row.retired = reading.isRetired(fact.name);
        }
        out[len] = row;
        len += 1;
    }
    for (saved, 0..) |*item, index| {
        if (matched.isSet(index)) continue;
        out[len] = .{ .name = item.name, .saved = item };
        len += 1;
    }
    return out[0..len];
}

fn testSaved(name: []const u8, label: []const u8) !Saved {
    return .{ .name = connection.Name.parse(name).?, .label = try .from(label), .revision = @splat(42), .credential = .keyless };
}

fn testLoaded(name: []const u8, label: []const u8, route: protocol.Route) protocol.ConnectionFact {
    return .{ .name = connection.Name.parse(name).?, .label = Label.parse(label).?, .route = route };
}

test "Connection settings rows retain actual routes alongside saved additions, edits, and retirement" {
    var saved: SavedConnections = .{ .len = 2, .retired_len = 1 };
    saved.entries[0] = try testSaved("new", "Same label");
    saved.entries[1] = try testSaved("keep", "New label");
    saved.retired[0] = connection.Name.parse("openai").?;
    const loaded = [_]protocol.ConnectionFact{
        testLoaded("openai", "Same label", .key_file),
        testLoaded("keep", "Old label", .endpoint),
        testLoaded("chatgpt", "ChatGPT", .chatgpt_device),
    };
    var out: [max_rows]Row = undefined;
    const rows = join(&out, &saved, &loaded);
    try std.testing.expectEqual(@as(usize, 4), rows.len);
    try std.testing.expectEqual(.active_removal_saved, rows[0].status());
    try std.testing.expectEqual(.active_label_changed, rows[1].status());
    try std.testing.expectEqualStrings("New label", rows[1].label());
    try std.testing.expectEqualStrings("Old label", rows[1].loaded.?.label.slice());
    try std.testing.expectEqual(.active, rows[2].status());
    try std.testing.expectEqual(.saved_only, rows[3].status());
    try std.testing.expectEqualStrings("new", rows[3].name.slice());

    const without_saved = join(&out, null, &loaded);
    for (without_saved) |row| {
        try std.testing.expectEqual(.active, row.status());
        try std.testing.expectEqual(null, row.saved);
    }
}

test "Connection settings rows can hold a full Host alongside a disjoint full saved list" {
    var saved: SavedConnections = .{ .len = connection.max_list };
    var loaded: [connection.max_served]protocol.ConnectionFact = undefined;
    var name: [connection.max_name_bytes]u8 = undefined;
    for (&saved.entries, 0..) |*entry, index| entry.* = try testSaved(try std.fmt.bufPrint(&name, "new-{d}", .{index}), "Saved");
    for (&loaded, 0..) |*entry, index| entry.* = testLoaded(try std.fmt.bufPrint(&name, "old-{d}", .{index}), "Active", .endpoint);
    var out: [max_rows]Row = undefined;
    const rows = join(&out, &saved, &loaded);
    try std.testing.expectEqual(max_rows, rows.len);
    for (rows[0..loaded.len], loaded) |row, fact| try std.testing.expect(row.name.eql(fact.name));
    for (rows[loaded.len..], saved.slice()) |row, item| try std.testing.expect(row.name.eql(item.name));
}
