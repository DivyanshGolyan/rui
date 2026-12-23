const connection_display = @import("connection_display.zig");
const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const duration_text = @import("duration_text.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const projection = @import("connection_settings_rows.zig");
const provider_route = @import("provider_route.zig");
const Panel = @import("widgets/Panel.zig");
const Check = @import("model_refresh_state.zig").Check;

pub const max_line = 96;
const max_lines = 2 * projection.max_rows + 10;
const bar_cells = 8;

pub const Host = union(enum) { none, running, done: []const u8 };

pub const Tail = struct { add: bool = false, restart: bool = false, host: Host = .none, notice: ?[]const u8 = null };

pub const Note = struct { check: Check = .idle };

pub const Rows = struct {
    fields: [max_lines]Panel.Field = undefined,
    lines: [max_lines][max_line]u8 = undefined,
    names: [projection.max_rows][connection_display.max_bytes]u8 = undefined,
    labels: [projection.max_rows][protocol.max_account_bytes]u8 = undefined,
    rights: [projection.max_rows][max_line]u8 = undefined,
    spans: [projection.max_rows]Panel.Block = undefined,
    next_ms: [projection.max_rows]?u64 = undefined,
    len: usize = 0,
    span_count: usize = 0,
    add_row: ?usize = null,
    restart_row: ?usize = null,

    fn add(self: *Rows, label: []const u8, comptime format: []const u8, args: anytype) void {
        var out: std.Io.Writer = .fixed(&self.lines[self.len]);
        out.print(format, args) catch {};
        self.fields[self.len] = .{ .label = label, .value = out.buffered() };
        self.len += 1;
    }

    pub fn build(rows: *Rows, entries: []const projection.Row, notes: []const Note, now: u64, unicode: bool, ctx: vxfw.DrawContext) []const Panel.Field {
        rows.len = 0;
        rows.span_count = entries.len;
        var column: Panel.KeyList.Column = .{};
        for (entries) |*row| column.include(ctx, connection_display.title(&row.name));
        for (entries, 0..) |row, index| {
            const first = rows.len;
            const builtin = connection_display.builtin(row.name);
            const name = builtin orelse row.name.slice();
            const label = if (builtin == null) row.label() else if (row.loaded) |fact| if (fact.account) |*account| account.slice() else "" else "";
            @memcpy(rows.names[index][0..name.len], name);
            @memcpy(rows.labels[index][0..label.len], label);
            rows.fields[rows.len] = .{ .label = rows.names[index][0..name.len], .value = rows.labels[index][0..label.len] };
            const note = if (index < notes.len) notes[index] else Note{};
            const reading = if (row.loaded) |fact| fact.usage else null;
            rows.next_ms[index] = null;
            var clock_width: usize = 0;
            if (checkText(note.check, unicode)) |said| {
                rows.fields[rows.len].right = said;
            } else if (reading != null and any(reading.?)) {
                const shown = summary(&rows.rights[index], reading.?, now, unicode);
                rows.fields[rows.len].right = shown.text;
                rows.fields[rows.len].right_attention = shown.used_up;
                rows.next_ms[index] = shown.next_ms;
                clock_width = shown.text.len - shown.clock_start;
            } else {
                rows.fields[rows.len].right = statusText(row.status(), row.saved != null);
            }
            rows.len += 1;
            if (column.wrapRight(ctx, &rows.fields[first])) |next| {
                if (rows.next_ms[index] != null and column.rightOverflow(ctx, next) >= clock_width) rows.next_ms[index] = null;
                rows.fields[rows.len] = next;
                rows.len += 1;
            }
            rows.spans[index] = .{ .first = first, .end = rows.len };
        }
        return rows.fields[0..rows.len];
    }

    pub fn nextClockFrame(rows: *const Rows, list: *const Panel.KeyList) ?u64 {
        var earliest: ?u64 = null;
        for (rows.blocks(), rows.next_ms[0..rows.span_count]) |block, next| {
            const ms = next orelse continue;
            const row = block.end - 1;
            if (row < list.row_offset or row - list.row_offset >= list.viewport_height) continue;
            earliest = @min(earliest orelse ms, ms);
        }
        return earliest;
    }

    pub fn placeholder(rows: *Rows, fixed: []const Panel.Field) []const Panel.Field {
        std.debug.assert(fixed.len <= max_lines);
        rows.len = 0;
        rows.span_count = 0;
        for (fixed) |field| {
            rows.fields[rows.len] = field;
            rows.len += 1;
        }
        return rows.fields[0..rows.len];
    }

    pub fn withTail(rows: *Rows, shown: []const Panel.Field, tail: Tail, unicode: bool) []const Panel.Field {
        std.debug.assert(shown.len == rows.len);
        rows.add_row = null;
        rows.restart_row = null;
        if (tail.add) {
            if (rows.len > 0) rows.add("", "", .{});
            rows.add_row = rows.len;
            rows.add("", "", .{});
        }
        if (tail.restart or tail.host != .none) {
            if (rows.len > 0) rows.add("", "", .{});
            rows.add("Host", "", .{});
            if (tail.restart) {
                rows.restart_row = rows.len;
                rows.add("", "", .{});
            }
            switch (tail.host) {
                .none => {},
                .running => rows.add("", "{s}", .{glyphs.text(unicode, "restarting the Host…")}),
                .done => |words| rows.add("", "{s}", .{words}),
            }
        }
        if (tail.notice) |notice| {
            if (rows.len > 0) rows.add("", "", .{});
            rows.add("", "{s}", .{notice});
        }
        return rows.fields[0..rows.len];
    }

    pub fn blocks(rows: *const Rows) []const Panel.Block {
        return rows.spans[0..rows.span_count];
    }
};

pub fn checkText(check: Check, unicode: bool) ?[]const u8 {
    return switch (check) {
        .idle => null,
        .checking => glyphs.text(unicode, "checking access…"),
        .done => |found| switch (found) {
            .reachable => "access ok",
            .unlisted => "no model list to check",
            .unanswered => "no answer from the Host; try again",
            .failed => |cause| switch (cause) {
                .none => "access ok",
                .no_answer => "no answer from the base URL",
                .unauthorized => "key or sign-in rejected",
                .not_found => "address not found (404)",
                .refused => "request refused",
                .unreadable => "answered, but no model list",
            },
        },
    };
}

fn statusText(status: projection.Row.Status, saved: bool) ?[]const u8 {
    return switch (status) {
        .active => if (saved) "Active" else null,
        .saved_only => "Saved, not active",
        .active_label_changed => "Active with previous name",
        .active_removal_saved => "Active, removal saved",
        .unavailable => "Unavailable",
    };
}

fn any(reading: protocol.UsageReading) bool {
    return reading.primary != null or reading.secondary != null;
}

fn shownPercent(window: protocol.UsageWindow) u8 {
    if (window.used_percent >= 100) return 100;
    return @intFromFloat(@min(@round(std.math.clamp(window.used_percent, 0, 100)), 99));
}

pub const Line = struct {
    text: []const u8,
    used_up: bool = false,
    clock_start: usize = 0,
    next_ms: ?u64 = null,
};

fn countdown(out: *std.Io.Writer, at: u64, now: u64) Line {
    const seconds = at -| now;
    const start = out.buffered().len;
    var span: [duration_text.max_two_bytes]u8 = undefined;
    out.writeAll(duration_text.two(&span, seconds)) catch unreachable;
    var line: Line = .{ .text = out.buffered(), .clock_start = start };
    if (seconds == 0) return line;
    const due_ms = std.math.mul(u64, at, std.time.ms_per_s) catch return line;
    line.next_ms = duration_text.nextCountdownMs(due_ms, seconds, .pair);
    return line;
}

pub fn summary(buffer: *[max_line]u8, reading: protocol.UsageReading, now: u64, unicode: bool) Line {
    var out: std.Io.Writer = .fixed(buffer);
    const dot = glyphs.of(unicode).dot;
    var back: ?u64 = null;
    var used_up = false;
    var count: usize = 0;
    inline for (.{ reading.primary, reading.secondary }) |maybe| if (maybe) |window| {
        var name: [duration_text.max_two_bytes]u8 = undefined;
        if (count > 0) out.print(" {s} ", .{dot}) catch {};
        out.print("{s} {d}%", .{ windowName(&name, window), shownPercent(window) }) catch {};
        count += 1;
        if (window.used_percent >= 100) {
            used_up = true;
            if (window.reset_at) |at| back = @max(back orelse 0, at);
        }
    };
    if (back) |at| {
        out.print(" {s} back in ", .{dot}) catch unreachable;
        var line = countdown(&out, at, now);
        line.used_up = true;
        return line;
    }
    return .{ .text = out.buffered(), .used_up = used_up };
}

pub fn windowName(buffer: *[duration_text.max_two_bytes]u8, window: protocol.UsageWindow) []const u8 {
    return duration_text.two(buffer, window.minutes *| 60);
}

pub fn windowLine(buffer: *[max_line]u8, window: protocol.UsageWindow, unicode: bool) []const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    const filled: usize = @intFromFloat(@round(std.math.clamp(window.used_percent, 0, 100) / 100.0 * bar_cells));
    for (0..bar_cells) |cell| out.writeAll(if (cell < filled) (if (unicode) "█" else "#") else (if (unicode) "░" else "-")) catch {};
    out.print("  {d}% used", .{shownPercent(window)}) catch {};
    return out.buffered();
}

pub fn resetLine(buffer: *[max_line]u8, window: protocol.UsageWindow, now: u64) ?Line {
    const at = window.reset_at orelse return null;
    var out: std.Io.Writer = .fixed(buffer);
    out.writeAll("resets in ") catch unreachable;
    return countdown(&out, at, now);
}

pub fn updatedLine(buffer: *[max_line]u8, reading: protocol.UsageReading, now: u64) Line {
    const age = now -| reading.observed_at;
    if (age < 60) return .{
        .text = "just now",
        .next_ms = std.math.mul(u64, reading.observed_at +| 60, std.time.ms_per_s) catch null,
    };
    var span: [duration_text.max_two_bytes]u8 = undefined;
    return .{
        .text = std.fmt.bufPrint(buffer, "{s} ago", .{duration_text.two(&span, age)}) catch unreachable,
        .next_ms = duration_text.nextElapsedMs(reading.observed_at, age, .pair),
    };
}

fn served(name: []const u8, label: []const u8, route: protocol.Route, usage: ?protocol.UsageReading) protocol.ConnectionFact {
    return .{ .name = connection.Name.parse(name).?, .label = provider_route.Label.parse(label).?, .route = route, .usage = usage };
}

fn signedIn(fact: protocol.ConnectionFact, email: []const u8) protocol.ConnectionFact {
    var with = fact;
    with.account = .{};
    with.account.?.set(email) catch unreachable;
    return with;
}

fn rowCells(field: Panel.Field) usize {
    var width: usize = 1 + cellCount(field.label);
    if (field.label.len > 0 and field.value.len > 0) width += 3;
    width += cellCount(field.value);
    if (field.right) |right| width += 2 + cellCount(right);
    return width;
}

fn cellCount(value: []const u8) usize {
    var cells: usize = 0;
    var each = std.unicode.Utf8View.initUnchecked(value).iterator();
    while (each.nextCodepoint()) |_| cells += 1;
    return cells;
}

fn text(field: Panel.Field, buffer: []u8) []const u8 {
    if (field.right) |right| return std.fmt.bufPrint(buffer, "{s}|{s}|{s}", .{ field.label, field.value, right }) catch unreachable;
    return std.fmt.bufPrint(buffer, "{s}|{s}", .{ field.label, field.value }) catch unreachable;
}

fn testContext(width: u16) vxfw.DrawContext {
    return .{ .arena = std.testing.allocator, .cell_arena = std.testing.allocator, .min = .{}, .max = .{ .width = width, .height = 20 }, .cell_size = .{} };
}

fn buildServed(rows: *Rows, facts: []const protocol.ConnectionFact, notes: []const Note, now: u64, unicode: bool) []const Panel.Field {
    var entries: [projection.max_rows]projection.Row = undefined;
    return rows.build(projection.join(&entries, null, facts), notes, now, unicode, testContext(100));
}

test "SUI-183 each connection that fits is one row: its name, its kind, and at the right its usage, check or status, lit only when a window is used up" {
    const now: u64 = 1_800_000_000;
    const week: protocol.UsageWindow = .{ .used_percent = 47.4, .minutes = 10080, .reset_at = now + 3 * 86400 + 4 * 3600 + 59 };
    const full: protocol.UsageWindow = .{ .used_percent = 100, .minutes = 300, .reset_at = now + 7 * 60 };
    const odd: protocol.UsageWindow = .{ .used_percent = 3, .minutes = 90, .reset_at = null };
    const facts = [_]protocol.ConnectionFact{
        signedIn(served("work", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now - 12 * 60, .primary = week, .secondary = full }), "ada@example.com"),
        served("home", "ChatGPT", .chatgpt_plan, null),
        served("odd", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now - 5, .primary = odd, .secondary = null }),
        served("team", "API key", .key_file, null),
    };
    const Case = struct { unicode: bool, notes: []const Note, lines: [4][]const u8, lit: [4]bool };
    for ([_]Case{
        .{ .unicode = true, .notes = &.{}, .lines = .{ "work|ChatGPT (device code)|7d 47% · 5h 100% · back in 7m", "home|ChatGPT", "odd|ChatGPT (device code)|1h 30m 3%", "team|API key" }, .lit = .{ true, false, false, false } },
        .{ .unicode = false, .notes = &.{}, .lines = .{ "work|ChatGPT (device code)|7d 47% - 5h 100% - back in 7m", "home|ChatGPT", "odd|ChatGPT (device code)|1h 30m 3%", "team|API key" }, .lit = .{ true, false, false, false } },
        .{ .unicode = true, .notes = &.{ .{ .check = .checking }, .{}, .{}, .{ .check = .{ .done = .{ .failed = .unauthorized } } } }, .lines = .{ "work|ChatGPT (device code)|checking access…", "home|ChatGPT", "odd|ChatGPT (device code)|1h 30m 3%", "team|API key|key or sign-in rejected" }, .lit = .{ false, false, false, false } },
    }) |case| {
        var rows: Rows = .{};
        const shown = buildServed(&rows, &facts, case.notes, now, case.unicode);
        try std.testing.expectEqual(@as(usize, 4), shown.len);
        var buffer: [128]u8 = undefined;
        for (case.lines, case.lit, shown, 0..) |want, lit, got, index| {
            try std.testing.expectEqualStrings(want, text(got, &buffer));
            try std.testing.expectEqual(lit, got.right_attention);
            try std.testing.expectEqual(Panel.Block{ .first = index, .end = index + 1 }, rows.blocks()[index]);
        }
    }
}

test "SUI-183 a saved connection's row names its status at the right when it has no usage to show" {
    const cases = [_]struct { projection.Row.Status, bool, ?[]const u8 }{
        .{ .active, false, null },                                 .{ .active, true, "Active" },
        .{ .saved_only, true, "Saved, not active" },               .{ .active_label_changed, true, "Active with previous name" },
        .{ .active_removal_saved, true, "Active, removal saved" }, .{ .unavailable, false, "Unavailable" },
    };
    for (cases) |case| {
        const got = statusText(case[0], case[1]);
        if (case[2]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "Connections clocks report the first change of the displayed text" {
    const now = 100_000;
    const Case = struct { line: enum { back, reset, updated }, at: u64, text: []const u8, next_ms: ?u64 };
    for ([_]Case{
        .{ .line = .back, .at = now + 7_503, .text = "5h 100% · back in 2h 5m", .next_ms = 100_004_000 },
        .{ .line = .back, .at = now, .text = "5h 100% · back in 0s", .next_ms = null },
        .{ .line = .reset, .at = now + 1, .text = "resets in 1s", .next_ms = 100_001_000 },
        .{ .line = .reset, .at = now - 1, .text = "resets in 0s", .next_ms = null },
        .{ .line = .reset, .at = std.math.maxInt(u64), .text = "resets in 999d 23h", .next_ms = null },
        .{ .line = .updated, .at = now + 1, .text = "just now", .next_ms = 100_061_000 },
        .{ .line = .updated, .at = now - 59, .text = "just now", .next_ms = 100_001_000 },
        .{ .line = .updated, .at = now - 60, .text = "1m ago", .next_ms = 100_001_000 },
        .{ .line = .updated, .at = now - 7_503, .text = "2h 5m ago", .next_ms = 100_057_000 },
    }) |case| {
        const window: protocol.UsageWindow = .{ .used_percent = 100, .minutes = 300, .reset_at = case.at };
        const reading: protocol.UsageReading = .{ .observed_at = case.at, .primary = window, .secondary = null };
        var buffer: [max_line]u8 = undefined;
        const line = switch (case.line) {
            .back => summary(&buffer, reading, now, true),
            .reset => resetLine(&buffer, window, now).?,
            .updated => updatedLine(&buffer, reading, now),
        };
        try std.testing.expectEqualStrings(case.text, line.text);
        try std.testing.expectEqual(case.next_ms, line.next_ms);
    }
}

test "Connections takes the earliest countdown on a visible summary row after wrapping" {
    const facts = [_]protocol.ConnectionFact{
        served("work", "ChatGPT", .chatgpt_plan, .{ .observed_at = 0, .primary = .{ .used_percent = 100, .minutes = 300, .reset_at = 7_503 }, .secondary = null }),
        served("home", "ChatGPT", .chatgpt_plan, .{ .observed_at = 0, .primary = .{ .used_percent = 100, .minutes = 300, .reset_at = 60 }, .secondary = null }),
    };
    var entries: [projection.max_rows]projection.Row = undefined;
    var rows: Rows = .{};
    _ = rows.build(projection.join(&entries, null, &facts), &.{}, 0, true, testContext(34));
    const Case = struct { first: usize, height: usize, next_ms: ?u64 };
    for ([_]Case{
        .{ .first = 0, .height = 1, .next_ms = null },
        .{ .first = 0, .height = 3, .next_ms = 4_000 },
        .{ .first = 1, .height = 3, .next_ms = 1_000 },
        .{ .first = 3, .height = 1, .next_ms = 1_000 },
        .{ .first = 4, .height = 2, .next_ms = null },
    }) |case| {
        try std.testing.expectEqual(case.next_ms, rows.nextClockFrame(&.{ .row_offset = case.first, .viewport_height = case.height }));
    }
}

test "SUI-183 a usage summary and a window line stay inside one line for every window length, reset and percent, and plain text when not unicode" {
    const now: u64 = 1_800_000_000;
    const lengths = [_]u64{ 300, 10080, 90, 999 * 1440 - 1, 999 * 1440, std.math.maxInt(u64) };
    const resets = [_]?u64{ null, 0, now - 5, now, now + 59, now + 3600, now + 99 * 86400 + 23 * 3600, now + 5000 * 86400, std.math.maxInt(u64) };
    for (lengths) |minutes| for (resets) |reset_at| for ([_]f64{ 0, 99.6, 100, 250 }) |percent| for ([_]bool{ true, false }) |unicode| {
        const window: protocol.UsageWindow = .{ .used_percent = percent, .minutes = minutes, .reset_at = reset_at };
        var buffer: [max_line]u8 = undefined;
        const shown = summary(&buffer, .{ .observed_at = now, .primary = window, .secondary = window }, now, unicode);
        try std.testing.expectEqual(percent >= 100, shown.used_up);
        try std.testing.expect(cellCount(shown.text) <= 60);
        var line: [max_line]u8 = undefined;
        const drawn = windowLine(&line, window, unicode);
        try std.testing.expect(cellCount(drawn) <= 60);
        if (!unicode) for ([_][]const u8{ drawn, shown.text }) |part| for (part) |byte| try std.testing.expect(byte < 0x80);
    };
}

test "SUI-183 a window line's bar names the part used, only a window at its limit reads 100% used, and the reset sits on its own line" {
    const now: u64 = 1_800_000_000;
    const cases = [_]struct { f64, ?u64, []const u8, ?[]const u8 }{
        .{ 0, null, "░░░░░░░░  0% used", null },
        .{ 0.4, null, "░░░░░░░░  0% used", null },
        .{ 22, now + 2 * 3600 + 10 * 60, "██░░░░░░  22% used", "resets in 2h 10m" },
        .{ 99.4, null, "████████  99% used", null },
        .{ 99.6, null, "████████  99% used", null },
        .{ 100, now + 4 * 3600 + 22 * 60, "████████  100% used", "resets in 4h 22m" },
        .{ 250, now + 30, "████████  100% used", "resets in 30s" },
    };
    for (cases) |case| {
        const window: protocol.UsageWindow = .{ .used_percent = case[0], .minutes = 300, .reset_at = case[1] };
        var buffer: [max_line]u8 = undefined;
        try std.testing.expectEqualStrings(case[2], windowLine(&buffer, window, true));
        if (case[3]) |reset| try std.testing.expectEqualStrings(reset, resetLine(&buffer, window, now).?.text) else try std.testing.expectEqual(null, resetLine(&buffer, window, now));
    }
    var buffer: [max_line]u8 = undefined;
    try std.testing.expectEqualStrings("####----  47% used", windowLine(&buffer, .{ .used_percent = 47.4, .minutes = 10080, .reset_at = null }, false));
    var name: [duration_text.max_two_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("7d", windowName(&name, .{ .used_percent = 0, .minutes = 10080, .reset_at = null }));
    try std.testing.expectEqualStrings("just now", updatedLine(&buffer, .{ .observed_at = now - 59, .primary = null, .secondary = null }, now).text);
    try std.testing.expectEqualStrings("12m ago", updatedLine(&buffer, .{ .observed_at = now - 12 * 60, .primary = null, .secondary = null }, now).text);
}

test "SUI-209 a Connections name is drawn whole and its kind follows at the names' edge, clipped at the dialog's edge, for every name and label length at the narrowest and a wide dialog" {
    const now: u64 = 1_800_000_000;
    for ([_]u16{ 34, 100 }) |room| {
        for (1..connection.max_name_bytes + 1) |name_len| {
            for (1..connection.max_label_bytes + 1) |label_len| {
                var name_bytes: [connection.max_name_bytes]u8 = undefined;
                var label_bytes: [connection.max_label_bytes]u8 = undefined;
                for (name_bytes[0..name_len], 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
                for (label_bytes[0..label_len], 0..) |*byte, index| byte.* = 'A' + @as(u8, @intCast(index % 26));
                const name = name_bytes[0..name_len];
                const label = label_bytes[0..label_len];
                const facts = [_]protocol.ConnectionFact{served(name, label, .chatgpt_device, null)};
                var rows: Rows = .{};
                const fields = buildServed(&rows, &facts, &.{}, now, true);
                var list: Panel.KeyList = .{ .fields = fields, .blocks = rows.blocks(), .single_column = true };

                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = room }, .max = .{ .width = room, .height = 1 }, .cell_size = .{} };
                const surface = try list.widget().draw(ctx);
                try std.testing.expectEqual(room, surface.size.width);
                for (name, 0..) |byte, index| try std.testing.expectEqualStrings(&.{byte}, surface.readCell(@intCast(1 + index), 0).char.grapheme);
                const kind_start = 1 + name_len + 3;
                const visible = @min(label_len, room -| kind_start);
                for (label[0..visible], 0..) |byte, index| try std.testing.expectEqualStrings(&.{byte}, surface.readCell(@intCast(kind_start + index), 0).char.grapheme);
            }
        }
    }
}

test "SUI-254 the Host's group sits under every connection after a blank row, its lines at the names' edge, and fits the narrowest dialog for every outcome the restart reports" {
    const now: u64 = 1_800_000_000;
    const facts = [_]protocol.ConnectionFact{
        served("work", "API key", .key_file, null),
        served("home", "ChatGPT", .chatgpt_plan, null),
    };
    const activation = @import("host_activation.zig");
    var rows: Rows = .{};
    var buffer: [128]u8 = undefined;
    const plain = buildServed(&rows, &facts, &.{}, now, true).len;
    try std.testing.expectEqual(plain, rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{}, true).len);
    const running = rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{ .host = .running }, true);
    try std.testing.expectEqual(plain + 3, running.len);
    try std.testing.expectEqualStrings("|", text(running[plain], &buffer));
    try std.testing.expectEqualStrings("Host|", text(running[plain + 1], &buffer));
    try std.testing.expectEqualStrings("|restarting the Host…", text(running[plain + 2], &buffer));
    const ascii = rows.withTail(buildServed(&rows, &facts, &.{}, now, false), .{ .host = .running }, false);
    for (ascii[plain + 2].value) |byte| try std.testing.expect(byte < 0x80);
    const outcomes = [_]activation.Outcome{
        .not_needed,                                                                  .superseded,                   .{ .already_ready = .{ .instance = @splat(0), .pid = 1, .settings_matched = false } },
        .{ .ready = .{ .instance = @splat(0), .pid = 1, .settings_matched = true } }, .{ .client_incompatible = 1 }, .replacement_observed,
        .cancelled,                                                                   .{ .failed = .stopping },      .{ .unconfirmed = .verifying },
    };
    for (outcomes) |outcome| {
        const done = rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{ .host = .{ .done = activation.words(outcome) } }, true);
        for (done) |field| try std.testing.expect(rowCells(field) <= 40);
    }
    for (std.enums.values(activation.Limitation)) |limitation| {
        const done = rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{ .host = .{ .done = activation.words(.{ .unsupported = .of(limitation) }) } }, true);
        for (done) |field| try std.testing.expect(rowCells(field) <= 40);
    }
    for (std.enums.values(activation.Stage)) |stage| {
        for ([_]activation.Outcome{ .{ .failed = stage }, .{ .unconfirmed = stage } }) |outcome| {
            const done = rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{ .host = .{ .done = activation.words(outcome) } }, true);
            for (done) |field| try std.testing.expect(rowCells(field) <= 40);
        }
    }
    for ([_]activation.TargetStep{ .resolving, .checking }) |step| {
        const done = rows.withTail(buildServed(&rows, &facts, &.{}, now, true), .{ .host = .{ .done = activation.words(.{ .target_unusable = step }) } }, true);
        for (done) |field| try std.testing.expect(rowCells(field) <= 40);
    }
}

test "the list ends with Add connection, then the Host group with Restart Host, then the notice, each after one blank line" {
    const now: u64 = 1_800_000_000;
    const facts = [_]protocol.ConnectionFact{served("work", "API key", .key_file, null)};
    var buffer: [128]u8 = undefined;
    const Case = struct { tail: Tail, lines: []const []const u8, add: bool, restart: bool };
    for ([_]Case{
        .{ .tail = .{}, .lines = &.{}, .add = false, .restart = false },
        .{ .tail = .{ .add = true }, .lines = &.{ "|", "|" }, .add = true, .restart = false },
        .{ .tail = .{ .restart = true }, .lines = &.{ "|", "Host|", "|" }, .add = false, .restart = true },
        .{ .tail = .{ .add = true, .restart = true, .host = .{ .done = "restarted" }, .notice = "" }, .lines = &.{ "|", "|", "|", "Host|", "|", "|restarted", "|", "|" }, .add = true, .restart = true },
        .{ .tail = .{ .notice = "Saving to Host settings..." }, .lines = &.{ "|", "|Saving to Host settings..." }, .add = false, .restart = false },
    }) |case| {
        var rows: Rows = .{};
        const plain = buildServed(&rows, &facts, &.{}, now, true).len;
        const all = rows.withTail(rows.fields[0..plain], case.tail, true);
        try std.testing.expectEqual(plain + case.lines.len, all.len);
        for (case.lines, all[plain..]) |want, field| try std.testing.expectEqualStrings(want, text(field, &buffer));
        try std.testing.expectEqual(case.add, rows.add_row != null);
        try std.testing.expectEqual(case.restart, rows.restart_row != null);
        if (rows.add_row) |at| try std.testing.expectEqualStrings("|", text(all[at], &buffer));
        if (rows.restart_row) |at| try std.testing.expectEqualStrings("Host|", text(all[at - 1], &buffer));
    }
}

test "Connections keep each ChatGPT method, public account and usage in one selectable block" {
    const usage: protocol.UsageReading = .{ .observed_at = 10, .primary = .{ .used_percent = 100, .minutes = 300, .reset_at = null }, .secondary = null };
    const facts = [_]protocol.ConnectionFact{
        signedIn(served("codex", "ChatGPT (device code)", .chatgpt_device, usage), "ada@example.com"),
        signedIn(served("chatgpt", "ChatGPT", .chatgpt_plan, usage), "ben@example.com"),
        served("work", "Work plan", .chatgpt_plan, null),
    };
    var entries: [projection.max_rows]projection.Row = undefined;
    var rows: Rows = .{};
    for ([_]u16{ 34, 100 }) |width| {
        const fields = rows.build(projection.join(&entries, null, &facts), &.{}, 10, true, testContext(width));
        const blocks = rows.blocks();
        try std.testing.expectEqual(3, blocks.len);
        for (blocks[0..2], [_][]const u8{ connection_display.title(&facts[0].name), connection_display.title(&facts[1].name) }, facts[0..2]) |block, title, fact| {
            try std.testing.expectEqualStrings(title, fields[block.first].label);
            try std.testing.expectEqualStrings(fact.account.?.slice(), fields[block.first].value);
            try std.testing.expectEqualStrings("5h 100%", fields[block.end - 1].right.?);
            try std.testing.expect(fields[block.end - 1].right_attention);
            try std.testing.expectEqual(if (width == 34) @as(usize, 2) else 1, block.end - block.first);
        }
        try std.testing.expectEqualStrings("work", fields[blocks[2].first].label);
        try std.testing.expectEqualStrings("Work plan", fields[blocks[2].first].value);
    }
}

test "Connections wrap a saved status exactly when it would clip the label beside the widest title" {
    const facts = [_]protocol.ConnectionFact{served("codex", "ChatGPT (device code)", .chatgpt_device, null)};
    const Case = struct { label: []const u8, fits: u16, last: []const u8, offset: u16 };
    for ([_]Case{
        .{ .label = "AB", .fits = 46, .last = "B", .offset = 1 },
        .{ .label = "東京", .fits = 48, .last = "京", .offset = 2 },
    }) |case| for ([_]u16{ 40, 43, 44, 45, 46, 47, 48, 100 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{ .width = width }, .max = .{ .width = width, .height = 3 }, .cell_size = .{} };
        var saved: @import("host_start.zig").SavedConnections = .{ .len = 1 };
        saved.entries[0] = .{ .name = connection.Name.parse("work").?, .label = try .from(case.label), .credential = .keyless, .revision = @splat(0) };
        var entries: [projection.max_rows]projection.Row = undefined;
        var rows: Rows = .{};
        const fields = rows.build(projection.join(&entries, &saved, &facts), &.{}, 0, true, ctx);
        var list: Panel.KeyList = .{ .fields = fields, .blocks = rows.blocks(), .single_column = true };
        const surface = try list.widget().draw(ctx);
        const block = rows.blocks()[1];
        const status_row: u16 = if (width < case.fits) 2 else 1;
        try std.testing.expectEqual(Panel.Block{ .first = 1, .end = status_row + 1 }, block);
        try std.testing.expectEqualStrings(case.last, surface.readCell(25 + case.offset, 1).char.grapheme);
        for ("Saved, not active", 0..) |byte, index| try std.testing.expectEqualStrings(&.{byte}, surface.readCell(@intCast(width - "Saved, not active".len + index), status_row).char.grapheme);
    };
}
