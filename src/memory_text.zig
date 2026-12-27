const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const Memory = @import("process_memory.zig").Memory;
const display_text = @import("display_text.zig");
const byte_size = @import("byte_size.zig");
const mib = 1024 * 1024;

pub fn fit(arena: std.mem.Allocator, memory: ?Memory, unicode: bool, columns: u16) error{OutOfMemory}![]const u8 {
    for (try choices(arena, memory, unicode)) |text| {
        if (display_text.width(text, .terminal) <= columns) return text;
    }
    return "";
}

pub fn sidebar(arena: std.mem.Allocator, memory: ?Memory, columns: u16) error{OutOfMemory}![]const u8 {
    const live = memory orelse return "";
    var buffer: [byte_size.max_text_bytes]u8 = undefined;
    const text = byte_size.text(live.rui, &buffer);
    const width = display_text.width(text, .terminal);
    for ([_][]const u8{ "Rui footprint ", "Footprint ", "" }) |prefix| {
        if (prefix.len + width <= columns) return std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, text });
    }
    return "";
}

fn choices(arena: std.mem.Allocator, memory: ?Memory, unicode: bool) error{OutOfMemory}![3][]const u8 {
    const live = memory orelse return .{ "", "", "" };
    var buffer: [byte_size.max_text_bytes]u8 = undefined;
    const rui = try std.fmt.allocPrint(arena, "rui {s}", .{byte_size.text(live.rui, &buffer)});
    const bytes = live.tools orelse return .{ rui, "", "" };
    const tools = try std.fmt.allocPrint(arena, "tools {s}", .{byte_size.text(bytes, &buffer)});
    return .{ try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ rui, glyphs.of(unicode).dot, tools }), rui, "" };
}

test "live memory text covers absent tools rounding and the GiB boundary" {
    const Case = struct { memory: ?Memory, full: []const u8, reduced: []const u8 = "" };
    const gib = 1024 * mib;
    const cases = [_]Case{
        .{ .memory = null, .full = "" },
        .{ .memory = .{ .rui = 0, .tools = null }, .full = "rui 0 B" },
        .{ .memory = .{ .rui = 38 * mib, .tools = null }, .full = "rui 38 MB" },
        .{ .memory = .{ .rui = 9 * mib, .tools = mib }, .full = "rui 9.0 MB · tools 1.0 MB", .reduced = "rui 9.0 MB" },
        .{ .memory = .{ .rui = 38 * mib, .tools = 120 * mib }, .full = "rui 38 MB · tools 120 MB", .reduced = "rui 38 MB" },
        .{ .memory = .{ .rui = mib / 2 - 1, .tools = mib / 2 }, .full = "rui 512 KB · tools 512 KB", .reduced = "rui 512 KB" },
        .{ .memory = .{ .rui = gib - 1, .tools = gib }, .full = "rui 1.0 GB · tools 1.0 GB", .reduced = "rui 1.0 GB" },
        .{ .memory = .{ .rui = gib + gib / 2, .tools = 0 }, .full = "rui 1.5 GB · tools 0 B", .reduced = "rui 1.5 GB" },
        .{ .memory = .{ .rui = std.math.maxInt(u64), .tools = null }, .full = "rui 16 EB" },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        const text = try choices(arena.allocator(), case.memory, true);
        try std.testing.expectEqualStrings(case.full, text[0]);
        try std.testing.expectEqualStrings(case.reduced, text[1]);
        try std.testing.expectEqualStrings("", text[2]);
    }
    const ascii = try choices(arena.allocator(), .{ .rui = 38 * mib, .tools = 120 * mib }, false);
    try std.testing.expectEqualStrings("rui 38 MB - tools 120 MB", ascii[0]);
    try std.testing.expectEqualStrings("rui 38 MB", ascii[1]);
}

test "memory fits its widest form: full, then rui alone, then nothing, at every width" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { memory: ?Memory, unicode: bool, full: []const u8, rui: []const u8 };
    const cases = [_]Case{
        .{ .memory = null, .unicode = true, .full = "", .rui = "" },
        .{ .memory = .{ .rui = 38 * mib, .tools = null }, .unicode = true, .full = "rui 38 MB", .rui = "rui 38 MB" },
        .{ .memory = .{ .rui = 38 * mib, .tools = 120 * mib }, .unicode = true, .full = "rui 38 MB · tools 120 MB", .rui = "rui 38 MB" },
        .{ .memory = .{ .rui = 38 * mib, .tools = 120 * mib }, .unicode = false, .full = "rui 38 MB - tools 120 MB", .rui = "rui 38 MB" },
    };
    for (cases) |case| for (0..40) |width| {
        const columns: u16 = @intCast(width);
        const expected = if (case.full.len > 0 and columns >= 24) case.full else if (case.rui.len > 0 and columns >= 9) case.rui else "";
        try std.testing.expectEqualStrings(expected, try fit(arena.allocator(), case.memory, case.unicode, columns));
    };
    try std.testing.expectEqualStrings("rui 38 MB", try fit(arena.allocator(), .{ .rui = 38 * mib, .tools = null }, true, 9));
    try std.testing.expectEqualStrings("", try fit(arena.allocator(), .{ .rui = 38 * mib, .tools = null }, true, 8));
}

test "sidebar memory is process-only and whole across widths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?u64{ null, 0, 120 * mib }) |tools| for (0..40) |width| {
        const columns: u16 = @intCast(width);
        const expected = if (width >= 19) "Rui footprint 38 MB" else if (width >= 15) "Footprint 38 MB" else if (width >= 5) "38 MB" else "";
        try std.testing.expectEqualStrings(expected, try sidebar(arena.allocator(), .{ .rui = 38 * mib, .tools = tools }, columns));
        try std.testing.expectEqualStrings("", try sidebar(arena.allocator(), null, columns));
    };
    const large: Memory = .{ .rui = 1023 * mib, .tools = null };
    try std.testing.expectEqualStrings("Rui footprint 1023 MB", try sidebar(arena.allocator(), large, 21));
    try std.testing.expectEqualStrings("Footprint 1023 MB", try sidebar(arena.allocator(), large, 20));
}
