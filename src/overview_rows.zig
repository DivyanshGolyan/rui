const std = @import("std");
const vaxis = @import("vaxis");
const view = @import("overview_view.zig");
const Caps = @import("terminal.zig").Caps;
const GroupedList = @import("GroupedList.zig");

const Self = @This();

state: *const view.State,
width: u16,
caps: Caps,
frame: u64,

pub fn find(raw: *const anyopaque, target: view.Click) ?u32 {
    const self: *const Self = @ptrCast(@alignCast(raw));
    return switch (target) {
        .open => |reference| if (view.lineOfReference(self.state, reference)) |line| @intCast(line) else null,
        .search_result => |choice| if (view.Lines.searchTarget(self.state, choice)) |line| @intCast(line) else null,
        else => null,
    };
}

pub fn count(raw: *const anyopaque, first: u32) u32 {
    const self: *const Self = @ptrCast(@alignCast(raw));
    return @intCast(view.Lines.sessionsFrom(self.state, first));
}

pub fn edge(raw: *const anyopaque, side: @import("widgets/List.zig").List(view.Target).Edge, range: @import("widgets/List.zig").List(view.Target).Range, counts: @import("widgets/List.zig").List(view.Target).Counts, arena: std.mem.Allocator) std.mem.Allocator.Error!?@import("widgets/List.zig").List(view.Target).Marker {
    const self: *const Self = @ptrCast(@alignCast(raw));
    const direction: view.Edge = if (side == .above) .above else .below;
    const question_count = view.edgeAttention(self.state, direction, range.first, range.end);
    const more_count = if (side == .above) counts.above else counts.below;
    const arrow = if (self.caps.drawsUnicode()) if (side == .above) "↑" else "↓" else if (side == .above) "^" else "v";
    if (question_count != 0) {
        const text = try std.fmt.allocPrint(arena, "{s} {d} needs you", .{ arrow, question_count });
        return .{ .line = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = @import("widget_style.zig").of(self.caps, .{ .colour = .attention }) }}), .target = .next_question };
    }
    const text = switch (view.edgeOverflow(self.state, direction, more_count)) {
        .none => return null,
        .directional => try std.fmt.allocPrint(arena, "{s} more", .{arrow}),
        .counted => try std.fmt.allocPrint(arena, "{s} {d} more", .{ arrow, more_count }),
    };
    return .{ .line = try arena.dupe(vaxis.Segment, &.{.{ .text = text, .style = @import("widget_style.zig").of(self.caps, .{ .colour = .quiet }) }}) };
}

pub fn row(raw: *const anyopaque, index: usize, arena: std.mem.Allocator) std.mem.Allocator.Error!GroupedList.Row {
    const self: *const Self = @ptrCast(@alignCast(raw));
    const built = (try view.Lines.at(arena, self.state, index, self.width, self.caps, self.frame)).?;
    const marked = if (built.target) |target| target == .open and self.state.showsMarks() and self.state.marked(target.open) else false;
    return .{ .marked = marked, .segments = built.segments, .excerpt = built.excerpt, .heading = built.heading, .date = built.date, .target = built.target, .alternate_target = built.alternate, .regions = built.regions };
}
