//! Connections reference over saved settings and host_info; nothing here reaches the Host. A window is named by its length
//! in minutes, never by its slot, because the provider chooses which slot carries which window. Each row is its own short
//! fact, so the longest one still fits the narrowest dialog.
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const projection = @import("connection_settings_rows.zig");
const provider_route = @import("provider_route.zig");
const Panel = @import("widgets/Panel.zig");
const Check = @import("model_refresh_state.zig").Check;

const max_line = 96;
const lines_per_connection = 10;
/// The widest account row the narrowest (40-column) dialog leaves after the row's border and indent.
const max_account_cells = 37;
// Plus the selected connection's buttons, and the tail: Add, the Host group and the notice, each after a blank line.
const max_lines = connection.max_served * (lines_per_connection + 1) + connection.max_list * 3 + 10;
const bar_cells = 10;
const max_named_days = 999;
const indent: [24]u8 = @splat(' ');

/// What a reorder just did to this connection's place in host.json; the running Host serves the old order until it restarts.
pub const Moved = enum { moving, up, down, first, last, absent, failed, uncertain };

/// What the last "restart now" came to; the Host belongs to no one connection, so its line sits under them all.
pub const Host = union(enum) { none, running, done: []const u8 };

/// What follows the connections: whether Add connection and Restart Host are offered, the last restart, and the page's
/// notice line, which is kept (empty) whenever the page can change anything so a passing notice never grows the page.
pub const Tail = struct { add: bool = false, restart: bool = false, host: Host = .none, notice: ?[]const u8 = null };

/// What Settings knows about one connection beyond the Host's facts.
pub const Note = struct { check: Check = .idle, moved: ?Moved = null };

pub const Rows = struct {
    fields: [max_lines]Panel.Field = undefined,
    lines: [max_lines][max_line]u8 = undefined,
    names: [projection.max_rows][connection.max_name_bytes]u8 = undefined,
    labels: [projection.max_rows][connection.max_label_bytes]u8 = undefined,
    spans: [projection.max_rows]Panel.Block = undefined,
    len: usize = 0,
    span_count: usize = 0,
    /// Lines kept empty for buttons, which the list draws over them: the selected connection's, Add connection's
    /// and Restart Host's.
    button_row: ?usize = null,
    add_row: ?usize = null,
    restart_row: ?usize = null,

    fn add(self: *Rows, label: []const u8, comptime format: []const u8, args: anytype) void {
        var out: std.Io.Writer = .fixed(&self.lines[self.len]);
        out.print(format, args) catch {};
        self.fields[self.len] = .{ .label = label, .value = out.buffered() };
        self.len += 1;
    }

    /// `notes` pair with the loaded facts, which form the leading part of the projection.
    /// `buttons_under` names the entry that gets an empty last line for its buttons, or null for none.
    pub fn build(rows: *Rows, entries: []const projection.Row, notes: []const Note, now: u64, unicode: bool, buttons_under: ?usize) []const Panel.Field {
        rows.len = 0;
        rows.span_count = entries.len;
        rows.button_row = null;
        for (entries, 0..) |row, index| {
            if (index > 0) rows.add("", "", .{});
            const first = rows.len;
            const name = row.name.slice();
            const label = row.label();
            @memcpy(rows.names[index][0..name.len], name);
            @memcpy(rows.labels[index][0..label.len], label);
            rows.add(rows.names[index][0..name.len], "", .{});
            rows.fields[rows.len - 1].right = rows.labels[index][0..label.len];
            const status: ?[]const u8 = switch (row.status()) {
                .active => if (row.saved != null) "Active" else null,
                .saved_only => "Saved, not active",
                .active_label_changed => "Active with previous name",
                .active_removal_saved => "Active, removal saved",
                .unavailable => "Unavailable",
            };
            if (status) |words| rows.add("", "  {s}", .{words});
            if (row.loaded) |fact| rows.addConnection(fact.*, if (index < notes.len) notes[index] else .{}, now, unicode);
            if (buttons_under == index) {
                rows.button_row = rows.len;
                rows.add("", "", .{});
            }
            rows.spans[index] = .{ .first = first, .end = rows.len };
        }
        return rows.fields[0..rows.len];
    }

    /// Starts the rows from fixed text with no connection blocks, so the Host line can follow it when the Host cannot be read.
    pub fn placeholder(rows: *Rows, fixed: []const Panel.Field) []const Panel.Field {
        std.debug.assert(fixed.len <= max_lines);
        rows.len = 0;
        rows.span_count = 0;
        rows.button_row = null;
        for (fixed) |field| {
            rows.fields[rows.len] = field;
            rows.len += 1;
        }
        return rows.fields[0..rows.len];
    }

    /// Ends the list: an Add connection line, then the Host's own group (a heading, its Restart Host line and what the
    /// last restart came to), then the page's notice. Each part follows a blank line and starts at the names' edge; the
    /// Host's lines sit one step in, as a connection's do.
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
                .running => rows.add("", "  {s}", .{if (unicode) "restarting the Host…" else "restarting the Host..."}),
                .done => |words| rows.add("", "  {s}", .{words}),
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

    fn addConnection(rows: *Rows, fact: protocol.ConnectionFact, note: Note, now: u64, unicode: bool) void {
        // The account tells two connections signed in to different ChatGPT accounts apart.
        if (fact.account) |account| {
            const email = account.slice();
            if (email.len <= max_account_cells) {
                rows.add("", "  {s}", .{email});
            } else {
                const mark = if (unicode) "…" else "...";
                const kept = max_account_cells - (if (unicode) 1 else mark.len);
                rows.add("", "  {s}{s}", .{ email[0..kept], mark });
            }
        }
        if (checkText(note.check, unicode)) |said| rows.add("", "  {s}", .{said});
        if (note.moved) |moved| rows.add("", "  {s}", .{movedText(moved)});
        const reading = fact.usage orelse {
            // Only a device-code sign-in reports usage windows; a browser sign-in sends no usage headers, and an API
            // key or a plain endpoint bills per use with no window to show.
            rows.add("", "  {s}", .{switch (fact.route) {
                .chatgpt_device => "no usage seen yet",
                .chatgpt_plan => "no usage for browser sign-ins",
                .key_file, .endpoint, .unserved => "no usage limits to show",
            }});
            return;
        };
        var age_bytes: [32]u8 = undefined;
        var age: std.Io.Writer = .fixed(&age_bytes);
        writeAge(&age, now -| reading.observed_at) catch {};
        rows.add("", "  updated {s}", .{age.buffered()});
        var widest: usize = 0;
        inline for (.{ reading.primary, reading.secondary }) |maybe| if (maybe) |window| {
            widest = @max(widest, nameWidth(window.minutes));
        };
        inline for (.{ reading.primary, reading.secondary }) |maybe| if (maybe) |window| {
            var bytes: [max_line]u8 = undefined;
            var out: std.Io.Writer = .fixed(&bytes);
            writeBar(&out, window, widest, unicode) catch {};
            rows.add("", "  {s}", .{out.buffered()});
            if (window.reset_at) |at| {
                var span_bytes: [32]u8 = undefined;
                var span: std.Io.Writer = .fixed(&span_bytes);
                writeSpan(&span, at -| now) catch {};
                rows.add("", "{s}resets in {s}", .{ indent[0 .. 4 + @min(widest, indent.len - 4)], span.buffered() });
            }
        };
    }
};

/// What a check says in one row, plain enough to act on: what to look at, not which code came back. Each is short enough
/// for the narrowest dialog.
fn checkText(check: Check, unicode: bool) ?[]const u8 {
    return switch (check) {
        .idle => null,
        .checking => if (unicode) "checking access…" else "checking access...",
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

fn movedText(moved: Moved) []const u8 {
    return switch (moved) {
        .moving => "saving the new order",
        .up => "moved up; restart to apply",
        .down => "moved down; restart to apply",
        .first => "already first",
        .last => "already last",
        .absent => "not in host.json; can't move",
        .failed => "could not save the new order",
        .uncertain => "saved, unconfirmed; check first",
    };
}

fn nameWidth(minutes: u64) usize {
    var bytes: [32]u8 = undefined;
    var out: std.Io.Writer = .fixed(&bytes);
    writeName(&out, minutes) catch unreachable;
    return out.buffered().len;
}

fn writeBar(out: *std.Io.Writer, window: protocol.UsageWindow, name_width: usize, unicode: bool) std.Io.Writer.Error!void {
    const start = out.end;
    try writeName(out, window.minutes);
    for (out.end - start..name_width + 2) |_| try out.writeByte(' ');
    const used = std.math.clamp(window.used_percent, 0, 100);
    const filled: usize = @intFromFloat(@round(used / 100.0 * bar_cells));
    for (0..bar_cells) |cell| try out.writeAll(if (cell < filled) (if (unicode) "█" else "#") else (if (unicode) "░" else "-"));
    // Always the part used, named as used, so it never reads as the part left; only a window at its limit says 100.
    const shown_percent: u8 = if (window.used_percent >= 100) 100 else @intFromFloat(@min(@round(used), 99));
    try out.print("  {d}% used", .{shown_percent});
}

fn writeName(out: *std.Io.Writer, minutes: u64) std.Io.Writer.Error!void {
    if (minutes == 10080) return out.writeAll("weekly");
    if (minutes == 300) return out.writeAll("5-hour");
    // A row has room for names up to `1438559-minute`; a longer window is named only by its order of magnitude.
    if (minutes >= max_named_days * 1440) return out.writeAll("999+ day");
    if (minutes % 1440 == 0) return out.print("{d}-day", .{minutes / 1440});
    if (minutes % 60 == 0) return out.print("{d}-hour", .{minutes / 60});
    return out.print("{d}-minute", .{minutes});
}

/// The two largest whole units of a span: `3 d 4 h`, `2 h 5 m`, `7 m`. Sized so the longest span fits the longest window name's row.
fn writeSpan(out: *std.Io.Writer, seconds: u64) std.Io.Writer.Error!void {
    const days = seconds / 86400;
    const hours = seconds % 86400 / 3600;
    const minutes = seconds % 3600 / 60;
    if (days >= 1000) return out.writeAll("over 999 d");
    if (days > 0) return out.print("{d} d {d} h", .{ days, hours });
    if (hours > 0) return out.print("{d} h {d} m", .{ hours, minutes });
    if (minutes > 0) return out.print("{d} m", .{minutes});
    try out.writeAll("< 1 m");
}

fn writeAge(out: *std.Io.Writer, seconds: u64) std.Io.Writer.Error!void {
    if (seconds < 60) return out.writeAll("just now");
    if (seconds >= 100 * 86400) return out.writeAll("over 99 d ago");
    try writeSpan(out, seconds);
    try out.writeAll(" ago");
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

fn buildServed(rows: *Rows, facts: []const protocol.ConnectionFact, notes: []const Note, now: u64, unicode: bool) []const Panel.Field {
    var entries: [projection.max_rows]projection.Row = undefined;
    return rows.build(projection.join(&entries, null, facts), notes, now, unicode, null);
}

test "SUI-183 the Connections reference draws each connection as a block with its kind on the name row and each window as a bar named by its length" {
    const now: u64 = 1_800_000_000;
    const week: protocol.UsageWindow = .{ .used_percent = 47.4, .minutes = 10080, .reset_at = now + 3 * 86400 + 4 * 3600 + 59 };
    const full: protocol.UsageWindow = .{ .used_percent = 100, .minutes = 300, .reset_at = now + 7 * 60 };
    const odd: protocol.UsageWindow = .{ .used_percent = 3, .minutes = 90, .reset_at = null };
    const facts = [_]protocol.ConnectionFact{
        signedIn(served("work", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now - 12 * 60, .primary = week, .secondary = full }), "ada@example.com"),
        served("home", "ChatGPT", .chatgpt_plan, null),
        served("lab", "ChatGPT (device code)", .chatgpt_device, null),
        served("odd", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now - 5, .primary = odd, .secondary = null }),
        served("team", "API key", .key_file, null),
    };
    const expected = [_][]const u8{
        "work||ChatGPT (device code)",
        "|  ada@example.com",
        "|  updated 12 m ago",
        "|  weekly  █████░░░░░  47% used",
        "|          resets in 3 d 4 h",
        "|  5-hour  ██████████  100% used",
        "|          resets in 7 m",
        "|",
        "home||ChatGPT",
        "|  no usage for browser sign-ins",
        "|",
        "lab||ChatGPT (device code)",
        "|  no usage seen yet",
        "|",
        "odd||ChatGPT (device code)",
        "|  updated just now",
        "|  90-minute  ░░░░░░░░░░  3% used",
        "|",
        "team||API key",
        "|  no usage limits to show",
    };
    var rows: Rows = .{};
    const shown = buildServed(&rows, &facts, &.{}, now, true);
    try std.testing.expectEqual(expected.len, shown.len);
    var buffer: [128]u8 = undefined;
    for (expected, shown) |want, got| try std.testing.expectEqualStrings(want, text(got, &buffer));
    var ascii: Rows = .{};
    try std.testing.expectEqualStrings("|  weekly  #####-----  47% used", text(buildServed(&ascii, &facts, &.{}, now, false)[3], &buffer));
}

test "SUI-183 the Connections blocks cover each connection's rows in served order for zero, one, many and sixteen connections" {
    const now: u64 = 1_800_000_000;
    const served_name = [_][]const u8{ "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "b0", "b1", "b2", "b3", "b4", "b5" };
    var facts: [connection.max_served]protocol.ConnectionFact = undefined;
    var rows: Rows = .{};
    try std.testing.expectEqual(@as(usize, 0), buildServed(&rows, facts[0..0], &.{}, now, true).len);
    try std.testing.expectEqual(@as(usize, 0), rows.blocks().len);
    facts[0] = served("a0", "ChatGPT", .chatgpt_plan, null);
    _ = buildServed(&rows, facts[0..1], &.{}, now, true);
    try std.testing.expectEqualSlices(Panel.Block, &.{.{ .first = 0, .end = 2 }}, rows.blocks());
    for ([_]usize{ 3, connection.max_served }) |count| {
        for (served_name[0..count], 0..) |name, index| facts[index] = served(name, "ChatGPT", .chatgpt_plan, null);
        const shown = buildServed(&rows, facts[0..count], &.{}, now, true);
        const blocks = rows.blocks();
        try std.testing.expectEqual(count, blocks.len);
        try std.testing.expectEqual(count * 2 + (count - 1), shown.len);
        for (blocks, 0..) |block, index| {
            try std.testing.expectEqual(index * 3, block.first);
            try std.testing.expectEqual(index * 3 + 2, block.end);
            try std.testing.expectEqualStrings(served_name[index], shown[block.first].label);
        }
    }
}

test "SUI-183 every Connections row fits the narrowest dialog for the longest name, label and window" {
    const now: u64 = 1_800_000_000;
    // 40 columns is the narrowest settings dialog (a 46-column terminal).
    const width = 40;
    const worst: protocol.UsageWindow = .{ .used_percent = 100, .minutes = 14 * 1440 + 60, .reset_at = now + 99 * 86400 + 23 * 3600 };
    const long_minutes: protocol.UsageWindow = .{ .used_percent = 100, .minutes = 999 * 1440 - 1, .reset_at = now + 99 * 86400 + 23 * 3600 };
    const unnamed: protocol.UsageWindow = .{ .used_percent = 0, .minutes = std.math.maxInt(u64), .reset_at = null };
    const facts = [_]protocol.ConnectionFact{
        signedIn(served("abcdefghijklmnop", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now - 400 * 86400, .primary = worst, .secondary = worst }), &(@as([protocol.max_account_bytes - 12]u8, @splat('a')) ++ "@example.com".*)),
        served("x", "ChatGPT", .chatgpt_plan, null),
        served("long", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now, .primary = long_minutes, .secondary = unnamed }),
    };
    var rows: Rows = .{};
    for ([_]bool{ true, false }) |unicode| {
        for (buildServed(&rows, &facts, &.{}, now, unicode)) |field| {
            if (!unicode) for (field.value) |byte| try std.testing.expect(byte < 0x80);
            try std.testing.expect(rowCells(field) <= width);
        }
    }
}

test "SUI-250 a check row sits under the connection it asked about, says what to look at, and fits the narrowest dialog for every outcome" {
    const now: u64 = 1_800_000_000;
    const facts = [_]protocol.ConnectionFact{
        served("work", "API key", .key_file, null),
        served("home", "ChatGPT", .chatgpt_plan, null),
    };
    const Case = struct { check: Check, want: []const u8 };
    const cases = [_]Case{
        .{ .check = .checking, .want = "|  checking access…" },
        .{ .check = .{ .done = .reachable }, .want = "|  access ok" },
        .{ .check = .{ .done = .unlisted }, .want = "|  no model list to check" },
        .{ .check = .{ .done = .unanswered }, .want = "|  no answer from the Host; try again" },
        .{ .check = .{ .done = .{ .failed = .no_answer } }, .want = "|  no answer from the base URL" },
        .{ .check = .{ .done = .{ .failed = .unauthorized } }, .want = "|  key or sign-in rejected" },
        .{ .check = .{ .done = .{ .failed = .not_found } }, .want = "|  address not found (404)" },
        .{ .check = .{ .done = .{ .failed = .refused } }, .want = "|  request refused" },
        .{ .check = .{ .done = .{ .failed = .unreadable } }, .want = "|  answered, but no model list" },
    };
    var rows: Rows = .{};
    var buffer: [128]u8 = undefined;
    for (cases) |case| {
        const shown = buildServed(&rows, &facts, &.{ .{ .check = case.check }, .{} }, now, true);
        // Name, check, usage line; a blank row; then the unchecked connection's two rows.
        try std.testing.expectEqual(@as(usize, 6), shown.len);
        try std.testing.expectEqualStrings(case.want, text(shown[1], &buffer));
        try std.testing.expectEqualSlices(Panel.Block, &.{ .{ .first = 0, .end = 3 }, .{ .first = 4, .end = 6 } }, rows.blocks());
        for ([_]bool{ true, false }) |unicode| {
            for (buildServed(&rows, &facts, &.{ .{}, .{ .check = case.check } }, now, unicode)) |field| {
                if (!unicode) for (field.value) |byte| try std.testing.expect(byte < 0x80);
                try std.testing.expect(rowCells(field) <= 40);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 5), buildServed(&rows, &facts, &.{}, now, true).len);
    try std.testing.expectEqual(@as(usize, 5), buildServed(&rows, &facts, &.{ .{}, .{} }, now, true).len);
}

test "SUI-252 a reorder result sits under the connection it moved, says whether a restart applies it, and fits the narrowest dialog" {
    const now: u64 = 1_800_000_000;
    const facts = [_]protocol.ConnectionFact{
        served("work", "API key", .key_file, null),
        served("home", "ChatGPT", .chatgpt_plan, null),
    };
    const Case = struct { moved: Moved, want: []const u8 };
    const cases = [_]Case{
        .{ .moved = .moving, .want = "|  saving the new order" },
        .{ .moved = .up, .want = "|  moved up; restart to apply" },
        .{ .moved = .down, .want = "|  moved down; restart to apply" },
        .{ .moved = .first, .want = "|  already first" },
        .{ .moved = .last, .want = "|  already last" },
        .{ .moved = .absent, .want = "|  not in host.json; can't move" },
        .{ .moved = .failed, .want = "|  could not save the new order" },
        .{ .moved = .uncertain, .want = "|  saved, unconfirmed; check first" },
    };
    var rows: Rows = .{};
    var buffer: [128]u8 = undefined;
    for (cases) |case| {
        const shown = buildServed(&rows, &facts, &.{ .{ .moved = case.moved }, .{} }, now, true);
        try std.testing.expectEqual(@as(usize, 6), shown.len);
        try std.testing.expectEqualStrings(case.want, text(shown[1], &buffer));
        // With a check too, the check reads first and the move second.
        const both = buildServed(&rows, &facts, &.{ .{ .check = .{ .done = .reachable }, .moved = case.moved }, .{} }, now, true);
        try std.testing.expectEqualStrings("|  access ok", text(both[1], &buffer));
        try std.testing.expectEqualStrings(case.want, text(both[2], &buffer));
        for (both) |field| try std.testing.expect(rowCells(field) <= 40);
    }
}

test "SUI-254 the Host's group sits under every connection after a blank row, its restart line one step in, and fits the narrowest dialog for every outcome the restart reports" {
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
    try std.testing.expectEqualStrings("|  restarting the Host…", text(running[plain + 2], &buffer));
    const ascii = rows.withTail(buildServed(&rows, &facts, &.{}, now, false), .{ .host = .running }, false);
    for (ascii[plain + 2].value) |byte| try std.testing.expect(byte < 0x80);
    // Every word the report can give for the Host's own outcome fits, wherever it falls.
    const outcomes = [_]activation.Outcome{
        .not_needed,                                        .superseded,                   .{ .already_ready = .{ .instance = @splat(0), .pid = 1 } },
        .{ .ready = .{ .instance = @splat(0), .pid = 1 } }, .{ .client_incompatible = 1 }, .replacement_observed,
        .cancelled,                                         .{ .failed = .stopping },      .{ .unconfirmed = .verifying },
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

test "SUI-183 an account row shows the whole email when it fits the narrowest dialog and cuts it with a mark when not" {
    const now: u64 = 1_800_000_000;
    const exact = &(@as([max_account_cells - 12]u8, @splat('a')) ++ "@example.com".*);
    const over = &(@as([max_account_cells - 11]u8, @splat('b')) ++ "@example.com".*);
    var buffer: [128]u8 = undefined;
    var rows: Rows = .{};
    const cases = [_]struct { email: []const u8, unicode: bool, want: []const u8 }{
        .{ .email = "x@y", .unicode = true, .want = "|  x@y" },
        .{ .email = exact, .unicode = true, .want = "|  " ++ exact },
        .{ .email = over, .unicode = true, .want = "|  " ++ over[0 .. max_account_cells - 1] ++ "…" },
        .{ .email = over, .unicode = false, .want = "|  " ++ over[0 .. max_account_cells - 3] ++ "..." },
    };
    for (cases) |case| {
        const facts = [_]protocol.ConnectionFact{signedIn(served("w", "ChatGPT (device code)", .chatgpt_device, null), case.email)};
        const shown = buildServed(&rows, &facts, &.{}, now, case.unicode);
        try std.testing.expectEqualStrings(case.want, text(shown[1], &buffer));
        try std.testing.expect(rowCells(shown[1]) <= 40);
    }
}

test "SUI-209 a Connections name is drawn whole and its sign-in label fits what the name leaves, for every name and label length at the narrowest and a wide dialog" {
    const now: u64 = 1_800_000_000;
    for ([_]u16{ 40, 100 }) |room| {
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
                var list: Panel.KeyList = .{ .fields = fields, .blocks = rows.blocks() };

                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .cell_arena = arena.allocator(), .min = .{}, .max = .{ .width = room, .height = 2 }, .cell_size = .{} };
                const surface = try list.widget().draw(ctx);
                // The list is only as wide as its row, so the label sits against the row's own right end.
                const width = surface.size.width;
                try std.testing.expect(width <= room);

                for (name, 0..) |byte, index| {
                    const cell = surface.readCell(@intCast(1 + index), 0);
                    try std.testing.expectEqualStrings(&.{byte}, cell.char.grapheme);
                }
                const name_end = 1 + name_len;
                const fits = name_end + 2 + label_len <= width;
                const right_start: usize = if (fits) width - label_len else name_end + 2;
                if (fits) try std.testing.expect(right_start >= name_end + 2);
                var visible: usize = 0;
                while (visible < label_len and right_start + visible < width) : (visible += 1) {
                    const cell = surface.readCell(@intCast(right_start + visible), 0);
                    try std.testing.expectEqualStrings(&.{label[visible]}, cell.char.grapheme);
                }
                try std.testing.expectEqual(@min(label_len, width - right_start), visible);
            }
        }
    }
}

test "SUI-183 a reset row fits the narrowest dialog for every window name against every reset span" {
    const now: u64 = 1_800_000_000;
    const lengths = [_]u64{ 300, 10080, 90, 999 * 1440 - 1, 999 * 1440, std.math.maxInt(u64) };
    const resets = [_]?u64{ null, 0, now - 5, now, now + 59, now + 3600, now + 99 * 86400 + 23 * 3600, now + 5000 * 86400, std.math.maxInt(u64) };
    var rows: Rows = .{};
    for (lengths) |minutes| for (resets) |reset_at| for ([_]bool{ true, false }) |unicode| {
        const window: protocol.UsageWindow = .{ .used_percent = 100, .minutes = minutes, .reset_at = reset_at };
        const facts = [_]protocol.ConnectionFact{served("abcdefghijklmnop", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now, .primary = window, .secondary = window })};
        for (buildServed(&rows, &facts, &.{}, now, unicode)) |field| try std.testing.expect(rowCells(field) <= 40);
    };
}

test "SUI-183 a bar names the part used, and only a window at its limit reads 100% used" {
    const now: u64 = 1_800_000_000;
    const cases = [_]struct { f64, []const u8 }{
        .{ 0, "|  5-hour  ░░░░░░░░░░  0% used" },
        .{ 0.4, "|  5-hour  ░░░░░░░░░░  0% used" },
        .{ 22, "|  5-hour  ██░░░░░░░░  22% used" },
        .{ 99.4, "|  5-hour  ██████████  99% used" },
        .{ 99.6, "|  5-hour  ██████████  99% used" },
        .{ 100, "|  5-hour  ██████████  100% used" },
        .{ 250, "|  5-hour  ██████████  100% used" },
    };
    for (cases) |case| {
        const window: protocol.UsageWindow = .{ .used_percent = case[0], .minutes = 300, .reset_at = null };
        const facts = [_]protocol.ConnectionFact{served("work", "ChatGPT (device code)", .chatgpt_device, .{ .observed_at = now, .primary = window, .secondary = null })};
        var rows: Rows = .{};
        const shown = buildServed(&rows, &facts, &.{}, now, true);
        var buffer: [128]u8 = undefined;
        try std.testing.expectEqualStrings("|  updated just now", text(shown[1], &buffer));
        try std.testing.expectEqualStrings(case[1], text(shown[2], &buffer));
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
        .{ .tail = .{ .add = true, .restart = true, .host = .{ .done = "restarted" }, .notice = "" }, .lines = &.{ "|", "|", "|", "Host|", "|", "|  restarted", "|", "|" }, .add = true, .restart = true },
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
