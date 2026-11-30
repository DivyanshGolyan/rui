const std = @import("std");
const tool_presentation = @import("tool_presentation.zig");
const vaxis = @import("vaxis");
const unicode = @import("terminal_unicode");
const viewport = @import("ConversationViewport.zig");
const View = @import("session_view.zig");
const keymap = @import("keymap.zig");
const Say = @import("marks.zig").Say;

pub const Key = struct {
    position: u64,
    ordinal: u64 = 0,

    pub fn order(a: Key, b: Key) std.math.Order {
        const primary = std.math.order(a.position, b.position);
        return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
    }
};
pub const Point = struct { key: Key, offset: usize };
pub const MessageTarget = struct { offset: usize, target: View.Collapsed };
pub const tail_key: Key = .{ .position = std.math.maxInt(u64), .ordinal = std.math.maxInt(u64) };
pub const Feed = @import("widgets/Feed.zig").Feed(Key);

pub const Text = struct {
    bytes: []const u8,
    styles: []const viewport.RetainedStyle = &.{},

    pub fn fromDocument(document: anytype) Text {
        std.debug.assert(!document.escapeOwed());
        const bytes = document.text();
        return .{ .bytes = bytes, .styles = document.styles[0..bytes.len] };
    }
};
pub const Entry = struct {
    key: Key,
    text: Text,
    tight: bool = false,
    provisional: bool = false,
    messages: []const MessageTarget = &.{},
    message_key: ?[36]u8 = null,
};

pub const row_capacity = 32 * 1024;
pub const entry_capacity = 512;
pub const byte_capacity = 65 * 1024;
pub const Opened = struct {
    pub const capacity = 64;
    keys: [capacity]Key = undefined,
    count: usize = 0,

    pub fn has(self: *const Opened, key: Key) bool {
        for (self.keys[0..self.count]) |item| if (item.order(key) == .eq) return true;
        return false;
    }

    pub fn full(self: *const Opened) bool {
        return self.count == capacity;
    }

    pub fn set(self: *Opened, key: Key, open: bool) void {
        for (self.keys[0..self.count], 0..) |item, i| {
            if (item.order(key) != .eq) continue;
            if (!open) {
                std.mem.copyForwards(Key, self.keys[i..], self.keys[i + 1 .. self.count]);
                self.count -= 1;
            }
            return;
        }
        if (!open) return;
        std.debug.assert(!self.full());
        self.keys[self.count] = key;
        self.count += 1;
    }
};

pub const LatestEnding = @import("feed_reads.zig").Ending(Key);
pub const RetryHit = union(enum) { link: Key, padding };
pub const message_note_capacity = 64 + 4 * @import("outcome_code.zig").max_bytes;
pub const MessageNote = struct { key: [36]u8, say: Say };
pub const Presentation = struct {
    latest_ending: ?LatestEnding = null,
    retry_actionable: bool = false,
    message_note: ?MessageNote = null,
};

const NoteLine = struct {
    document: viewport.Sized(message_note_capacity, true) = .{},
    fn init(self: *NoteLine, window: *const Window, entry: Window.Stored, offset: usize, presentation: Presentation) bool {
        const note = presentation.message_note orelse return false;
        const key = entry.message_key orelse return false;
        if (!std.mem.eql(u8, &key, &note.key) or window.document.lineEnd(offset) + 1 != entry.offset + entry.length) return false;
        self.document = .{ .width_method = window.document.width_method };
        self.document.append("\x1b[90m  ") catch unreachable;
        self.document.append(note.say.sign()) catch unreachable;
        self.document.append(note.say.words) catch unreachable;
        self.document.append("\x1b[0m\n") catch unreachable;
        self.document.prepare() catch unreachable;
        return true;
    }
};

const EndingLine = struct {
    key_start: usize = 0,
    key_end: usize = 0,
    document: viewport.Sized(512, true) = .{ .sidenotes = true, .quotes = true },

    fn init(self: *EndingLine, window: *const Window, entry: Window.Stored, offset: usize, presentation: Presentation) bool {
        if (!presentation.retry_actionable) return false;
        const latest = presentation.latest_ending orelse return false;
        if (!latest.matches(entry.key)) return false;
        if (!latest.cause.retry) return false;
        const key = keymap.retry_hint;
        const end = window.document.lineEnd(offset);
        if (end + 1 != entry.offset + entry.length) return false;
        const suffix = " · ";
        self.key_start = end - offset + suffix.len;
        self.key_end = self.key_start + key.len;
        self.document.copyLine(&window.document, offset, end, &.{ suffix, key });
        return true;
    }

    fn hit(self: *const EndingLine, row: u16, cells: []vaxis.Cell, col: usize) bool {
        if (col >= cells.len) return false;
        self.paint(row, cells);
        return self.linked(cells[col]);
    }

    fn paint(self: *const EndingLine, row: u16, cells: []vaxis.Cell) void {
        @memset(cells, .{});
        var screen: vaxis.Screen = .{ .width = @intCast(cells.len), .height = 1, .width_method = self.document.width_method, .buf = cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = 1, .screen = &screen };
        _ = self.document.draw(window, .{ .row = row }, true, false, .{}, .{});
    }

    fn linked(self: *const EndingLine, cell: vaxis.Cell) bool {
        const offset = self.document.cellOffset(cell) orelse return false;
        return offset >= self.key_start and offset < self.key_end;
    }
};

pub const Window = struct {
    const Document = viewport.Sized(byte_capacity, true);
    const Target = struct { point: Point, target: View.Collapsed };
    pub const Stored = struct {
        key: Key,
        offset: usize,
        length: usize,
        tight: bool,
        provisional: bool,
        message_key: ?[36]u8 = null,
    };

    document: Document = .{ .escaped = .{}, .sidenotes = true, .quotes = true },
    entries: [entry_capacity]Stored = undefined,
    count: usize = 0,
    revision: u64 = 0,
    opened: Opened = .{},
    at_start: bool = false,
    at_end: bool = false,
    forward_partial: bool = false,
    low: ?Key = null,
    high: ?Key = null,
    dimensions: [entry_capacity + 1]Feed.Entry = undefined,
    tail_rows: u32 = 0,
    tail_lines: [1]u32 = undefined,
    targets: [entry_capacity]Target = undefined,
    target_count: usize = 0,
    line_rows: [byte_capacity]u32 = undefined,

    pub const Error = error{WindowFull};

    pub fn edges(self: *const Window) Feed.Edges {
        return .{ .start = self.at_start, .end = self.at_end };
    }

    pub const Settled = struct { complete: bool, low: ?Key, high: ?Key, at_start: bool, at_end: bool };

    /// Records the edges a staged page reached; an incomplete page keeps the edge of the last entry it stored.
    pub fn settle(self: *Window, direction: enum { backward, forward }, opening: bool, page: Settled) void {
        if (direction == .backward) {
            self.low = if (page.complete) page.low else if (self.count != 0) self.entries[0].key else self.low;
            self.at_start = page.complete and page.at_start;
            if (opening) {
                self.high = page.high;
                self.at_end = page.at_end;
                self.forward_partial = false;
            }
        } else {
            self.high = if (page.complete) page.high else if (self.count != 0) self.entries[self.count - 1].key else self.high;
            self.at_end = page.complete and page.at_end;
            self.forward_partial = !self.at_end;
        }
    }

    pub fn prepend(self: *Window, entries: []const Entry) Error!void {
        try self.splice(0, 0, entries);
    }

    pub fn append(self: *Window, entries: []const Entry) Error!void {
        try self.splice(self.count, 0, entries);
    }

    pub fn replace(self: *Window, key: Key, new_text: Text) Error!void {
        const index = self.indexOf(key) orelse unreachable;
        const old = self.entries[index];
        try self.splice(index, 1, &.{.{ .key = key, .text = new_text, .tight = old.tight, .provisional = old.provisional, .message_key = old.message_key }});
    }

    pub fn replaceFrom(self: *Window, first: Key, entries: []const Entry) Error!void {
        const index = self.indexOf(first) orelse unreachable;
        std.debug.assert(self.entries[index].provisional);
        for (self.entries[0..index]) |entry| std.debug.assert(!entry.provisional);
        try self.splice(index, self.count - index, entries);
    }

    pub fn firstProvisional(self: *const Window) ?Key {
        for (self.entries[0..self.count]) |entry| if (entry.provisional) return entry.key;
        return null;
    }

    /// Whether an empty entry still stands for the message with this key (its answer has not arrived).
    pub fn holdsPlaceholder(self: *const Window, message_key: [36]u8) bool {
        for (self.entries[0..self.count]) |entry| {
            const key = entry.message_key orelse continue;
            if (entry.length == 0 and std.mem.eql(u8, &key, &message_key)) return true;
        }
        return false;
    }

    /// The open state a toggle of this tool row asks for; refuses to open a row past the open-rows cap.
    pub fn toolToggle(self: *const Window, key: Key) error{OpenToolsFull}!bool {
        const has = self.opened.has(key);
        if (!has and self.opened.full()) return error.OpenToolsFull;
        return !has;
    }

    /// Records the open state of a tool row and replaces its text when the row is resident; returns its index then.
    /// A row that is not resident records the state and returns null. A text that does not fit leaves the state unchanged.
    pub fn showTool(self: *Window, key: Key, open: bool, new_text: Text) Error!?usize {
        const index = self.indexOf(key) orelse {
            self.opened.set(key, open);
            return null;
        };
        try self.replace(key, new_text);
        self.opened.set(key, open);
        return index;
    }

    pub fn trim(self: *Window, drop_front: usize, drop_back: usize) void {
        if (drop_front != 0 or drop_back != 0) self.revision +%= 1;
        std.debug.assert(drop_front + drop_back <= self.count);
        const end = self.count - drop_back;
        const start_byte = if (drop_front < self.count) self.entries[drop_front].offset else self.document.length;
        const end_byte = if (end < self.count) self.entries[end].offset else self.document.length;
        self.document.retain(start_byte, end_byte);
        std.mem.copyForwards(Stored, &self.entries, self.entries[drop_front..end]);
        self.count = end - drop_front;
        for (self.entries[0..self.count]) |*entry| entry.offset -= start_byte;
        if (drop_front != 0) {
            self.at_start = false;
            self.low = if (self.count != 0) self.entries[0].key else null;
        }
        if (drop_back != 0) {
            self.at_end = false;
            self.forward_partial = false;
            self.high = if (self.count != 0) self.entries[self.count - 1].key else null;
        }
        var kept: usize = 0;
        for (self.targets[0..self.target_count]) |target| if (self.indexOf(target.point.key) != null) {
            self.targets[kept] = target;
            kept += 1;
        };
        self.target_count = kept;
    }

    pub fn text(self: *const Window, key: Key) Text {
        const entry = self.entries[self.indexOf(key) orelse unreachable];
        return .{ .bytes = self.document.bytes[entry.offset..][0..entry.length], .styles = self.document.styles[entry.offset..][0..entry.length] };
    }

    pub fn heights(self: *Window, layout: viewport.Layout) []const Feed.Entry {
        return self.heightsWith(layout, .{});
    }

    pub fn heightsWith(self: *Window, layout: viewport.Layout, presentation: Presentation) []const Feed.Entry {
        self.document.adoptWidthMethod(layout.method);
        var used: usize = 0;
        for (self.entries[0..self.count], 0..) |entry, i| {
            const start = used;
            var offset = entry.offset;
            const end = offset + entry.length;
            while (offset < end) {
                self.line_rows[used] = if (layout.width == 0) 1 else self.lineRows(entry, layout, offset, presentation);
                used += 1;
                offset = self.document.lineEnd(offset) + 1;
            }
            if (used > start) self.line_rows[used - 1] += self.gapAfter(i);
            self.dimensions[i] = .{ .key = entry.key, .lines = self.line_rows[start..used] };
        }
        return self.dimensions[0..self.count];
    }

    pub fn layoutEntries(self: *Window, layout: viewport.Layout) []const Feed.Entry {
        return self.layoutEntriesWith(layout, .{});
    }

    pub fn layoutEntriesWith(self: *Window, layout: viewport.Layout, presentation: Presentation) []const Feed.Entry {
        _ = self.heightsWith(layout, presentation);
        if (self.tail_rows == 0) return self.dimensions[0..self.count];
        self.tail_lines[0] = self.tail_rows;
        self.dimensions[self.count] = .{ .key = tail_key, .lines = &self.tail_lines };
        return self.dimensions[0 .. self.count + 1];
    }

    /// Reserves the tail's rows: a gap after a user message when the tail has height, then the tail's height.
    /// Returns the gap so the caller can place the tail below it.
    pub fn placeTail(self: *Window, height: u16) u1 {
        const last = if (self.count == 0) null else self.entries[self.count - 1];
        const gap: u1 = if (last) |entry| @intFromBool(height != 0 and self.document.endsUserMessage(entry.offset + entry.length)) else 0;
        self.tail_rows = @as(u32, gap) + height;
        return gap;
    }

    pub fn visibleFrom(self: *const Window, top: ?Point, row: u32, pad: u32, layout: viewport.Layout, presentation: Presentation) Feed.Visible {
        const first = top orelse return .{ .first = self.count };
        if (first.key.order(tail_key) == .eq) return .{ .first = self.count, .row = row, .pad = pad };
        const index = self.indexOf(first.key) orelse return .{ .first = self.count };
        const entry = self.entries[index];
        const end = entry.offset + @min(first.offset, entry.length -| 1);
        var offset = entry.offset;
        var line: u32 = 0;
        while (offset < end) {
            const next = self.document.lineEnd(offset) + 1;
            if (next > end) break;
            offset = next;
            line += 1;
        }
        const gap = if (self.document.lineEnd(offset) + 1 == entry.offset + entry.length) self.gapAfter(index) else 0;
        return .{ .first = index, .line = line, .row = @min(row, self.lineRows(entry, layout, offset, presentation) + gap -| 1), .pad = pad };
    }

    /// The entry-and-offset point at the top of a visible range, or the tail when the range starts at it.
    pub fn topOf(self: *const Window, visible: Feed.Visible) ?Point {
        if (visible.first < self.count) {
            const entry = self.entries[visible.first];
            var offset = entry.offset;
            for (0..visible.line) |_| offset = self.document.lineEnd(offset) + 1;
            return .{ .key = entry.key, .offset = offset - entry.offset };
        }
        if (visible.first == self.count and self.tail_rows != 0) return .{ .key = tail_key, .offset = 0 };
        return null;
    }

    pub fn lineRows(self: *const Window, entry: Stored, layout: viewport.Layout, offset: usize, presentation: Presentation) u16 {
        var ending: EndingLine = .{};
        const source = if (ending.init(self, entry, offset, presentation)) ending.document.lineRows(layout, 0) else self.document.lineRows(layout, offset);
        var note: NoteLine = .{};
        return source +| if (note.init(self, entry, offset, presentation)) note.document.lineRows(layout, 0) else 0;
    }

    pub fn pointAt(self: *const Window, offset: usize) ?Point {
        for (self.entries[0..self.count]) |entry| {
            if (offset >= entry.offset and offset < entry.offset + entry.length)
                return .{ .key = entry.key, .offset = offset - entry.offset };
        }
        if (self.count > 0 and offset == self.document.length) {
            const last = self.entries[self.count - 1];
            return .{ .key = last.key, .offset = last.length };
        }
        return null;
    }

    pub fn offsetOf(self: *const Window, point: Point) ?usize {
        const entry = self.entries[self.indexOf(point.key) orelse return null];
        return entry.offset + @min(point.offset, entry.length);
    }

    pub fn toolAt(self: *const Window, point: Point) ?Key {
        const offset = self.offsetOf(point) orelse return null;
        const entry = self.entries[self.indexOf(point.key).?];
        var line = offset;
        while (line > entry.offset and self.document.bytes[line - 1] != '\n') : (line -= 1) {}
        return if (self.document.toolHeading(line)) point.key else null;
    }

    pub fn messageAt(self: *const Window, point: Point) ?View.Collapsed {
        const offset = self.offsetOf(point) orelse return null;
        const entry = self.entries[self.indexOf(point.key).?];
        const end = self.document.lineEnd(offset);
        var line = offset;
        while (line > entry.offset and self.document.bytes[line - 1] != '\n') : (line -= 1) {}
        const mark = self.document.collapsed(line, end).last orelse return null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(point.key) == .eq and entry.offset + target.point.offset == mark)
                return target.target;
        }
        return null;
    }

    pub fn retryAt(self: *const Window, position: viewport.Position, cells: []vaxis.Cell, col: usize, presentation: Presentation) ?RetryHit {
        if (cells.len == 0) return null;
        const point = self.pointAt(position.offset) orelse return null;
        const entry = self.entries[self.indexOf(point.key) orelse return null];
        var ending: EndingLine = .{};
        if (!ending.init(self, entry, position.offset, presentation)) return null;
        if (ending.hit(position.row, cells, col)) return .{ .link = entry.key };
        const layout: viewport.Layout = .{ .width = @intCast(cells.len), .method = self.document.width_method };
        return if (position.row >= self.document.lineRows(layout, position.offset)) .padding else null;
    }

    pub fn retryColumns(self: *const Window, position: viewport.Position, cells: []vaxis.Cell, presentation: Presentation) ?struct { start: u16, end: u16 } {
        if (cells.len == 0) return null;
        const point = self.pointAt(position.offset) orelse return null;
        const entry = self.entries[self.indexOf(point.key) orelse return null];
        var ending: EndingLine = .{};
        if (!ending.init(self, entry, position.offset, presentation)) return null;
        ending.paint(position.row, cells);
        var start: ?u16 = null;
        var end: u16 = 0;
        for (cells, 0..) |cell, col| if (ending.linked(cell)) {
            if (start == null) start = @intCast(col);
            end = @intCast(col + 1);
        };
        return .{ .start = start orelse return null, .end = end };
    }

    pub fn positionAt(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout) ?viewport.Position {
        return self.positionAtWith(visible, row, layout, .{});
    }

    pub fn positionAtWith(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout, presentation: Presentation) ?viewport.Position {
        if (row < visible.pad or visible.first >= self.count) return null;
        var wanted = row - visible.pad;
        for (self.entries[visible.first..self.count], visible.first..) |entry, i| {
            var offset = entry.offset;
            var line: u32 = 0;
            while (offset < entry.offset + entry.length) : (line += 1) {
                const next = self.document.lineEnd(offset) + 1;
                if (i != visible.first or line >= visible.line) {
                    const skip = if (i == visible.first and line == visible.line) visible.row else 0;
                    const rows = self.lineRows(entry, layout, offset, presentation) - skip;
                    if (wanted < rows) return .{ .offset = offset, .row = @intCast(wanted + skip) };
                    wanted -= rows;
                    if (next == entry.offset + entry.length and self.gapAfter(i) != 0) {
                        if (wanted == 0) return null;
                        wanted -= 1;
                    }
                }
                offset = next;
            }
        }
        return null;
    }

    pub fn rowsWith(self: *const Window, visible: Feed.Visible, layout: viewport.Layout, presentation: Presentation) Rows {
        var rows: Rows = .{ .window = self, .layout = layout, .presentation = presentation, .pad = visible.pad, .index = @min(visible.first, self.count), .row = visible.row };
        if (rows.index == self.count) return rows;
        const entry = self.entries[rows.index];
        rows.offset = entry.offset;
        var line: u32 = 0;
        while (line < visible.line and rows.offset < entry.offset + entry.length) : (line += 1) rows.offset = self.document.lineEnd(rows.offset) + 1;
        return rows;
    }

    pub const Rows = struct {
        pub const Row = ?viewport.Position;

        window: *const Window,
        layout: viewport.Layout,
        presentation: Presentation,
        pad: u32,
        index: usize,
        offset: usize = 0,
        row: u32,
        used: ?u16 = null,

        pub fn next(self: *Rows) ?Row {
            if (self.pad != 0) {
                self.pad -= 1;
                return @as(Row, null);
            }
            const window = self.window;
            while (self.index < window.count) {
                const entry = window.entries[self.index];
                const end = entry.offset + entry.length;
                if (self.offset < end) {
                    const used = self.used orelse window.lineRows(entry, self.layout, self.offset, self.presentation);
                    self.used = used;
                    const row = self.row;
                    self.row += 1;
                    if (row < used) return .{ .offset = self.offset, .row = @intCast(row) };
                    const next_line = window.document.lineEnd(self.offset) + 1;
                    if (row == used and next_line == end and window.gapAfter(self.index) != 0) return @as(Row, null);
                    self.offset = next_line;
                } else {
                    self.index += 1;
                    if (self.index < window.count) self.offset = window.entries[self.index].offset;
                }
                self.row = 0;
                self.used = null;
            }
            return null;
        }
    };

    pub fn draw(self: *const Window, visible: Feed.Visible, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours) void {
        self.drawWith(visible, window, colour, plain, colours, .{}, null) catch unreachable;
    }

    pub fn drawWith(self: *const Window, visible: Feed.Visible, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !void {
        window.fill(.{ .style = plain });
        if (window.width == 0 or window.height == 0 or visible.first >= self.count) return;
        std.debug.assert(self.document.width_method == window.screen.width_method);
        var row: i32 = @intCast(visible.pad);
        for (self.entries[visible.first..self.count], visible.first..) |entry, i| {
            var offset = entry.offset;
            var line: u32 = 0;
            const end = offset + entry.length;
            while (offset < end) : (line += 1) {
                const next = self.document.lineEnd(offset) + 1;
                if (i != visible.first or line >= visible.line) {
                    const skip = if (i == visible.first and line == visible.line) visible.row else 0;
                    if (row >= window.height) return;
                    var ending: EndingLine = .{};
                    const top: i17 = @intCast(row - @as(i32, @intCast(skip)));
                    const height = if (ending.init(self, entry, offset, presentation)) decorated: {
                        const held = try arena.?.create(EndingLine);
                        held.* = ending;
                        break :decorated held.document.printLine(window, top, 0, true, colour, plain, colours);
                    } else self.document.printLine(window, top, offset, true, colour, plain, colours);
                    var note: NoteLine = .{};
                    const note_height: u16 = if (note.init(self, entry, offset, presentation)) decorated: {
                        const held = try arena.?.create(NoteLine);
                        held.* = note;
                        break :decorated held.document.printLine(window, @intCast(top + height), 0, true, colour, plain, colours);
                    } else 0;
                    row += @as(i32, height) + note_height - @as(i32, @intCast(skip));
                    if (next == end) row += self.gapAfter(i);
                }
                offset = next;
            }
        }
    }

    pub fn gapAfter(self: *const Window, index: usize) u1 {
        if (self.entries[index].length == 0) return 0;
        var next = index + 1;
        while (next < self.count and self.entries[next].length == 0) : (next += 1) {}
        return @intFromBool(next < self.count and View.gap(self.entries[index].tight, self.entries[next].tight, self.document.toolRow(self.entries[index].offset) and self.document.toolRow(self.entries[next].offset)));
    }

    pub fn indexOf(self: *const Window, key: Key) ?usize {
        for (self.entries[0..self.count], 0..) |entry, i| if (entry.key.order(key) == .eq) return i;
        return null;
    }

    const Plan = struct {
        head: usize,
        marker: [64]u8 = undefined,
        marker_length: usize = 0,
        length: usize,
    };

    fn plan(text_: Text) Plan {
        const bytes = text_.bytes;
        std.debug.assert(text_.styles.len == 0 or text_.styles.len == bytes.len);
        const newline = bytes.len == 0 or bytes[bytes.len - 1] != '\n';
        if (bytes.len + @intFromBool(newline) <= row_capacity)
            return .{ .head = bytes.len, .length = @max(1, bytes.len + @intFromBool(newline)) };
        const limit = row_capacity - 64;
        const head = if (std.mem.lastIndexOfScalar(u8, bytes[0..limit], '\n')) |end| end + 1 else blk: {
            var clusters = unicode.graphemeIterator(bytes);
            var end: usize = 0;
            while (clusters.next()) |cluster| {
                if (cluster.start + cluster.len > limit) break;
                end = cluster.start + cluster.len;
            }
            break :blk end;
        };
        const hidden_bytes = bytes[head..];
        const hidden = std.mem.count(u8, hidden_bytes, "\n") + @intFromBool(hidden_bytes.len != 0 and hidden_bytes[hidden_bytes.len - 1] != '\n');
        var result: Plan = .{ .head = head, .length = undefined };
        const marker = std.fmt.bufPrint(&result.marker, "{s}┄ {d} more line{s}\n", .{ if (head != 0 and bytes[head - 1] == '\n') "" else "\n", hidden, if (hidden == 1) "" else "s" }) catch unreachable;
        result.marker_length = marker.len;
        result.length = head + marker.len;
        return result;
    }

    fn entryPlan(entry: Entry) Plan {
        if (entry.provisional and entry.text.bytes.len == 0) return .{ .head = 0, .length = 0 };
        return plan(entry.text);
    }

    /// Writes the incoming entries' text into the gap a splice opens in the document.
    const Fill = struct {
        incoming: []const Entry,

        fn write(self: Fill, bytes: []u8, styles: []viewport.RetainedStyle) void {
            var offset: usize = 0;
            for (self.incoming) |entry| {
                const p = entryPlan(entry);
                @memcpy(bytes[offset..][0..p.head], entry.text.bytes[0..p.head]);
                if (entry.text.styles.len != 0) @memcpy(styles[offset..][0..p.head], entry.text.styles[0..p.head]) else @memset(styles[offset..][0..p.head], 0);
                if (p.marker_length != 0) {
                    @memcpy(bytes[offset + p.head ..][0..p.marker_length], p.marker[0..p.marker_length]);
                    @memset(styles[offset + p.head ..][0..p.marker_length], 0);
                } else if (p.length > p.head) {
                    bytes[offset + p.head] = '\n';
                    styles[offset + p.head] = 0;
                }
                if (p.length > 0) {
                    const last = offset + p.length - 1;
                    styles[last] = viewport.seamStyle(styles[last]);
                }
                offset += p.length;
            }
        }
    };

    fn splice(self: *Window, first: usize, remove: usize, incoming: []const Entry) Error!void {
        const count = self.count - remove + incoming.len;
        if (count > entry_capacity) return error.WindowFull;
        const old_start = if (first < self.count) self.entries[first].offset else self.document.length;
        const old_end = if (first + remove < self.count) self.entries[first + remove].offset else self.document.length;
        var added: usize = 0;
        for (incoming, 0..) |entry, i| {
            if (i != 0) std.debug.assert(incoming[i - 1].key.order(entry.key) == .lt);
            added += entryPlan(entry).length;
        }
        if (incoming.len != 0) {
            if (first != 0) std.debug.assert(self.entries[first - 1].key.order(incoming[0].key) == .lt);
            if (first + remove < self.count) std.debug.assert(incoming[incoming.len - 1].key.order(self.entries[first + remove].key) == .lt);
        }
        const length = self.document.length - (old_end - old_start) + added;
        if (length > byte_capacity) return error.WindowFull;
        var targets_needed: usize = 0;
        for (self.targets[0..self.target_count]) |target| {
            const index = self.indexOf(target.point.key) orelse continue;
            if (index < first or index >= first + remove) targets_needed += 1;
        }
        for (incoming) |entry| {
            const p = entryPlan(entry);
            for (entry.messages) |target| {
                if (target.offset < p.head) targets_needed += 1;
            }
        }
        if (targets_needed > self.targets.len) return error.WindowFull;
        var kept_targets: usize = 0;
        for (self.targets[0..self.target_count]) |target| {
            const index = self.indexOf(target.point.key) orelse continue;
            if (index >= first and index < first + remove) continue;
            self.targets[kept_targets] = target;
            kept_targets += 1;
        }
        self.target_count = kept_targets;
        const new_end = old_start + added;
        const rest = self.count - first - remove;
        if (incoming.len > remove) {
            std.mem.copyBackwards(Stored, self.entries[first + incoming.len ..][0..rest], self.entries[first + remove ..][0..rest]);
        } else {
            std.mem.copyForwards(Stored, self.entries[first + incoming.len ..][0..rest], self.entries[first + remove ..][0..rest]);
        }
        for (self.entries[first + incoming.len .. count]) |*entry| entry.offset = new_end + (entry.offset - old_end);
        var offset = old_start;
        for (incoming, 0..) |entry, i| {
            const p = entryPlan(entry);
            self.entries[first + i] = .{ .key = entry.key, .offset = offset, .length = p.length, .tight = entry.tight, .provisional = entry.provisional, .message_key = entry.message_key };
            for (entry.messages) |target| {
                if (target.offset >= p.head) continue;
                self.targets[self.target_count] = .{ .point = .{ .key = entry.key, .offset = target.offset }, .target = target.target };
                self.target_count += 1;
            }
            offset += p.length;
        }
        self.document.splice(old_start, old_end, added, Fill{ .incoming = incoming }, Fill.write);
        self.count = count;
        self.revision +%= 1;
    }
};

comptime {
    std.debug.assert(@sizeOf(Window) <= @sizeOf(viewport.Document));
}

const testing = std.testing;
const test_layout: viewport.Layout = .{ .width = 3, .method = .unicode };

fn testEntry(position: u64, bytes: []const u8) Entry {
    return .{ .key = .{ .position = position }, .text = .{ .bytes = bytes } };
}

fn expectAnchor(window: *Window, feed: *Feed, expected: Feed.Anchor, tail: u64) !void {
    const entries = window.heights(test_layout);
    const visible = feed.visible(entries, 1);
    try testing.expectEqualDeep(expected, feed.anchor);
    if (expected == .end) {
        try testing.expectEqual(tail, entries[visible.first].key.position);
        try testing.expectEqual(@as(u32, 1), visible.line);
        try testing.expectEqual(@as(u32, 1), visible.row);
    } else {
        try testing.expectEqualDeep(expected.at.key, entries[visible.first].key);
        try testing.expectEqual(expected.at.line, visible.line);
        try testing.expectEqual(expected.at.row, visible.row);
    }
}

test "feed_window edits preserve end and mid-entry Feed anchors" {
    const anchors: []const Feed.Anchor = &.{
        .end,
        .{ .at = .{ .key = .{ .position = 20 }, .line = 1, .row = 1 } },
        .{ .at = .{ .key = .{ .position = 30 }, .line = 1, .row = 1 } },
    };
    for (anchors) |anchor| {
        var window: Window = .{};
        var provisional = testEntry(30, "abcdef\n123456");
        provisional.provisional = true;
        try window.append(&.{ testEntry(20, "abcdef\n123456"), provisional });
        var feed: Feed = .{ .anchor = anchor };
        try expectAnchor(&window, &feed, anchor, 30);
        try window.prepend(&.{testEntry(10, "older")});
        feed.prepend(window.heights(test_layout), 1, window.edges());
        try expectAnchor(&window, &feed, anchor, 30);
        try window.append(&.{testEntry(40, "abcdef\n123456")});
        feed.append(window.heights(test_layout), 1, window.edges());
        try expectAnchor(&window, &feed, anchor, 40);
        for ([_]u64{ 20, 30 }) |key| {
            try window.replace(.{ .position = key }, .{ .bytes = "ghijkl\n789012" });
            const entries = window.heights(test_layout);
            feed.replace(entries[window.indexOf(.{ .position = key }).?]);
            try expectAnchor(&window, &feed, anchor, 40);
        }
        try testing.expectEqualDeep(@as(?Key, .{ .position = 30 }), window.firstProvisional());
        try window.replaceFrom(.{ .position = 30 }, &.{ testEntry(30, "settle\n789012"), testEntry(50, "abcdef\n123456") });
        feed.append(window.heights(test_layout), 1, window.edges());
        try expectAnchor(&window, &feed, anchor, 50);
        try testing.expectEqual(@as(?Key, null), window.firstProvisional());
        try testing.expectEqual(@as(usize, 4), window.count);
    }
}

test "feed_window replace clamps through Feed and suffix replacement can remove rows" {
    var window: Window = .{};
    var provisional = testEntry(30, "a\nb\nc");
    provisional.provisional = true;
    try window.append(&.{ testEntry(20, "a\nb\nc"), provisional, testEntry(40, "last") });
    var feed: Feed = .{ .anchor = .{ .at = .{ .key = .{ .position = 20 }, .line = 2, .row = 2 } } };
    try window.replace(.{ .position = 20 }, .{ .bytes = "x" });
    feed.replace(window.heights(test_layout)[0]);
    try testing.expectEqualDeep(Feed.Anchor{ .at = .{ .key = .{ .position = 20 }, .row = 1 } }, feed.anchor);
    try window.replaceFrom(.{ .position = 30 }, &.{});
    try testing.expectEqual(@as(usize, 1), window.count);
    try testing.expectEqualSlices(u32, &.{1}, window.heights(test_layout)[0].lines);
    try testing.expectEqualStrings("x\n", window.text(.{ .position = 20 }).bytes);
}

test "feed_window caps oversized rows at their head and counts omitted lines" {
    var window: Window = .{};
    const many: [20000][2]u8 = @splat("a\n".*);
    try window.append(&.{testEntry(10, std.mem.asBytes(&many))});
    const capped = window.text(.{ .position = 10 });
    try testing.expect(capped.bytes.len <= row_capacity);
    try testing.expect(std.mem.startsWith(u8, capped.bytes, "a\na\n"));
    try testing.expect(std.mem.endsWith(u8, capped.bytes, "┄ 3648 more lines\n"));
    try testing.expectEqual(@as(usize, 16353), window.heights(test_layout)[0].lines.len);
    const wide: [20000][3]u8 = @splat("界".*);
    try window.replace(.{ .position = 10 }, .{ .bytes = std.mem.asBytes(&wide) });
    const head = window.text(.{ .position = 10 });
    try testing.expect(head.bytes.len <= row_capacity);
    try testing.expect(std.unicode.utf8ValidateSlice(head.bytes));
    try testing.expect(std.mem.startsWith(u8, head.bytes, "界界"));
    try testing.expect(std.mem.endsWith(u8, head.bytes, "\n┄ 1 more line\n"));
}

test "SUI-238 a staged page moves only the edge it read, and an incomplete page stops at the last entry it stored" {
    const Row = struct {
        backward: bool,
        opening: bool,
        complete: bool,
        non_empty: bool,
        low: u64,
        high: u64,
        at_start: bool,
        at_end: bool,
        forward_partial: bool,
    };
    const rows = [_]Row{
        .{ .backward = true, .opening = false, .complete = true, .non_empty = false, .low = 3, .high = 9, .at_start = true, .at_end = false, .forward_partial = true },
        .{ .backward = true, .opening = false, .complete = true, .non_empty = true, .low = 3, .high = 9, .at_start = true, .at_end = false, .forward_partial = true },
        .{ .backward = true, .opening = false, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false, .forward_partial = true },
        .{ .backward = true, .opening = false, .complete = false, .non_empty = true, .low = 10, .high = 9, .at_start = false, .at_end = false, .forward_partial = true },
        .{ .backward = true, .opening = true, .complete = true, .non_empty = false, .low = 3, .high = 7, .at_start = true, .at_end = true, .forward_partial = false },
        .{ .backward = true, .opening = true, .complete = true, .non_empty = true, .low = 3, .high = 7, .at_start = true, .at_end = true, .forward_partial = false },
        .{ .backward = true, .opening = true, .complete = false, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = true, .opening = true, .complete = false, .non_empty = true, .low = 10, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = false, .opening = false, .complete = true, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = false, .opening = false, .complete = true, .non_empty = true, .low = 1, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = false, .opening = false, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false, .forward_partial = true },
        .{ .backward = false, .opening = false, .complete = false, .non_empty = true, .low = 1, .high = 20, .at_start = false, .at_end = false, .forward_partial = true },
        .{ .backward = false, .opening = true, .complete = true, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = false, .opening = true, .complete = true, .non_empty = true, .low = 1, .high = 7, .at_start = false, .at_end = true, .forward_partial = false },
        .{ .backward = false, .opening = true, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false, .forward_partial = true },
        .{ .backward = false, .opening = true, .complete = false, .non_empty = true, .low = 1, .high = 20, .at_start = false, .at_end = false, .forward_partial = true },
    };
    for (rows) |row| {
        var window: Window = .{};
        // Pre-state: low 1, high 9, neither edge reached, forward_partial set by the forward settle.
        window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 1 }, .high = .{ .position = 9 }, .at_start = false, .at_end = false });
        window.settle(.forward, false, .{ .complete = true, .low = null, .high = .{ .position = 9 }, .at_start = false, .at_end = false });
        if (row.non_empty) try window.append(&.{ testEntry(10, "a"), .{ .key = .{ .position = 20 }, .text = .{ .bytes = "b" }, .provisional = true } });
        const provisional = window.firstProvisional();
        window.settle(if (row.backward) .backward else .forward, row.opening, .{ .complete = row.complete, .low = .{ .position = 3 }, .high = .{ .position = 7 }, .at_start = true, .at_end = true });
        try testing.expectEqualDeep(@as(?Key, .{ .position = row.low }), window.low);
        try testing.expectEqualDeep(@as(?Key, .{ .position = row.high }), window.high);
        try testing.expectEqual(row.at_start, window.edges().start);
        try testing.expectEqual(row.at_end, window.edges().end);
        try testing.expectEqual(row.forward_partial, window.forward_partial);
        try testing.expectEqualDeep(provisional, window.firstProvisional());
    }
}

test "feed_window open keys survive trimming either edge and reloading" {
    var window: Window = .{};
    try window.append(&.{ testEntry(10, "old tool"), testEntry(20, "middle"), testEntry(30, "new tool") });
    window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 10 }, .high = .{ .position = 30 }, .at_start = true, .at_end = true });
    for ([_]u64{ 10, 30 }) |position| try testing.expect((try window.showTool(.{ .position = position }, true, .{ .bytes = "tool open" })) != null);
    window.trim(1, 1);
    try testing.expect(!window.at_start and !window.at_end);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 20 }), window.low);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 20 }), window.high);
    try window.prepend(&.{testEntry(10, "opened old tool")});
    try window.append(&.{testEntry(30, "opened new tool")});
    for ([_]u64{ 10, 30 }) |position| try testing.expect(toolIsOpen(&window, .{ .position = position }));
    window.trim(3, 0);
    try window.append(&.{testEntry(10, "opened again")});
    try testing.expect(toolIsOpen(&window, .{ .position = 10 }));
    try testing.expectEqual(@as(?usize, 0), try window.showTool(.{ .position = 10 }, false, .{ .bytes = "closed again" }));
    try testing.expect(!toolIsOpen(&window, .{ .position = 10 }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30, .ordinal = 1 }, true, .{ .bytes = "" }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30 }, false, .{ .bytes = "" }));
    try testing.expect(toolIsOpen(&window, .{ .position = 30, .ordinal = 1 }));
    var position: u64 = 100;
    while (window.toolToggle(.{ .position = position })) |open| : (position += 1) {
        try testing.expect(open);
        try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = position }, open, .{ .bytes = "" }));
    } else |err| try testing.expectEqual(error.OpenToolsFull, err);
    try testing.expectEqual(Opened.capacity, window.opened.count);
    try testing.expectError(error.OpenToolsFull, window.toolToggle(.{ .position = position }));
    try testing.expect(toolIsOpen(&window, .{ .position = 30, .ordinal = 1 }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 100 }, false, .{ .bytes = "" }));
    try testing.expect(!window.opened.full());
    try testing.expect(try window.toolToggle(.{ .position = position }));
}

fn toolIsOpen(window: *const Window, key: Key) bool {
    const opening = window.toolToggle(key) catch return false;
    return !opening;
}

test "feed_window showTool leaves the open state unchanged when the text does not fit" {
    // Two resident entries near row_capacity fill most of the byte budget; a tool row
    // whose expanded text would overflow byte_capacity must be refused and stay closed.
    var window: Window = .{};
    var large_a: [31744]u8 = undefined;
    var large_b: [31744]u8 = undefined;
    @memset(&large_a, 'x');
    @memset(&large_b, 'x');
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = &large_a } },
        .{ .key = .{ .position = 20 }, .text = .{ .bytes = &large_b } },
        testEntry(30, "tool"),
    });
    var expanded: [31744]u8 = undefined;
    @memset(&expanded, 'y');
    try testing.expectError(error.WindowFull, window.showTool(.{ .position = 30 }, true, .{ .bytes = &expanded }));
    try testing.expect(!toolIsOpen(&window, .{ .position = 30 }));
    try testing.expectEqualStrings("tool\n", window.text(.{ .position = 30 }).bytes);
}

test "feed_window placeTail reserves a gap only after a user message" {
    const terminal = @import("TerminalText.zig");
    const row_text = @import("testing/row_text.zig");
    var user: viewport.Sized(128, true) = .{};
    try user.append(terminal.user_message_on ++ row_text.user_line ++ "hello\n" ++ terminal.user_message_off);
    try user.prepare();
    var window: Window = .{};
    try window.append(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&user) }});
    try testing.expectEqual(@as(u1, 1), window.placeTail(1));
    const entries = window.layoutEntries(test_layout);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualDeep(tail_key, entries[1].key);
    try testing.expectEqualSlices(u32, &.{2}, entries[1].lines);
    var assistant: Window = .{};
    try assistant.append(&.{testEntry(10, "assistant\n")});
    try testing.expectEqual(@as(u1, 0), assistant.placeTail(1));
    try testing.expectEqualSlices(u32, &.{1}, assistant.layoutEntries(test_layout)[1].lines);
    try testing.expectEqual(@as(u1, 0), window.placeTail(0));
    try testing.expectEqual(@as(usize, 1), window.layoutEntries(test_layout).len);
}

test "feed_window topOf and visibleFrom round-trip a scroll point through the entries" {
    var window: Window = .{};
    try window.append(&.{ testEntry(10, "a\nb\nc"), testEntry(20, "d") });
    _ = window.layoutEntries(test_layout);
    try testing.expectEqualDeep(@as(?Point, .{ .key = .{ .position = 10 }, .offset = 4 }), window.topOf(.{ .first = 0, .line = 2 }));
    try testing.expectEqualDeep(Feed.Visible{ .first = 0, .line = 2, .row = 0, .pad = 0 }, window.visibleFrom(.{ .key = .{ .position = 10 }, .offset = 4 }, 0, 0, test_layout, .{}));
    try testing.expectEqualDeep(Feed.Visible{ .first = 2 }, window.visibleFrom(null, 0, 0, test_layout, .{}));
    _ = window.placeTail(1);
    try testing.expectEqualDeep(@as(?Point, .{ .key = tail_key, .offset = 0 }), window.topOf(.{ .first = 2 }));
}

test "feed_window holdsPlaceholder stands for a message until its text arrives" {
    const key: [36]u8 = @splat('m');
    var window: Window = .{};
    try window.append(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "" }, .provisional = true, .message_key = key }});
    try testing.expect(window.holdsPlaceholder(key));
    try testing.expect(!window.holdsPlaceholder(@as([36]u8, @splat('n'))));
    try window.replace(.{ .position = 10 }, .{ .bytes = "answer" });
    try testing.expect(!window.holdsPlaceholder(key));
}

fn totalRows(entries: []const Feed.Entry) u64 {
    var rows: u64 = 0;
    for (entries) |entry| for (entry.lines) |count| {
        rows += count;
    };
    return rows;
}

test "feed_window byte and entry bounds retain three typical screens without ping-pong" {
    const typical: viewport.Layout = .{ .width = 140, .method = .unicode };
    const screen_rows = 40;
    const line: [80]u8 = (@as([79]u8, @splat('x')) ++ "\n").*;
    for ([_]usize{ 1, 26 }) |lines| {
        var window: Window = .{};
        const repeated: [26][80]u8 = @splat(line);
        const bytes = std.mem.asBytes(&repeated);
        var position: u64 = 1;
        while (true) : (position += 1) {
            var entry = testEntry(position, bytes[0 .. lines * line.len]);
            entry.tight = true;
            window.append(&.{entry}) catch |err| {
                try testing.expectEqual(error.WindowFull, err);
                break;
            };
        }
        try testing.expect(window.document.length <= viewport.capacity);
        try testing.expect(window.count <= entry_capacity);
        try testing.expect(totalRows(window.heights(typical)) >= 3 * screen_rows);
        try testing.expect(if (lines == 1) window.count == entry_capacity else window.document.length + lines * line.len > byte_capacity);
        const count = window.count;
        const length = window.document.length;
        try testing.expectError(error.WindowFull, window.prepend(&.{testEntry(0, bytes)}));
        try testing.expectEqual(count, window.count);
        try testing.expectEqual(length, window.document.length);
    }
    var window: Window = .{};
    for (0..entry_capacity) |i| {
        var entry = testEntry(i, &line);
        entry.tight = true;
        try window.append(&.{entry});
    }
    const feed: Feed = .{ .anchor = .{ .at = .{ .key = .{ .position = 256 } } } };
    const before = feed.visible(window.heights(typical), screen_rows);
    const drops = feed.trim(window.heights(typical), screen_rows, 280);
    try testing.expect(drops.drop_front != 0 and drops.drop_back != 0);
    window.trim(drops.drop_front, drops.drop_back);
    const entries = window.heights(typical);
    const after = feed.visible(entries, screen_rows);
    try testing.expectEqual(@as(u64, 256), entries[after.first].key.position);
    try testing.expectEqual(before.line, after.line);
    try testing.expectEqual(before.row, after.row);
    try testing.expectEqual(Feed.Need.none, feed.need(entries, screen_rows, window.edges()));
    try testing.expectEqualDeep(Feed.Trim{}, feed.trim(entries, screen_rows, 280));
}

const TestScreen = struct {
    screen: vaxis.Screen = undefined,
    cells: [40 * 16]vaxis.Cell = undefined,

    fn window(self: *TestScreen, width: u16, height: u16) vaxis.Window {
        @memset(&self.cells, .{});
        self.screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = self.cells[0 .. @as(usize, width) * height] };
        return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &self.screen };
    }

    fn row(self: *const TestScreen, index: u16, storage: []u8) []const u8 {
        var used: usize = 0;
        var column: u16 = 0;
        while (column < self.screen.width) {
            const cell = self.screen.readCell(column, index).?;
            @memcpy(storage[used..][0..cell.char.grapheme.len], cell.char.grapheme);
            used += cell.char.grapheme.len;
            column += @max(1, cell.char.width);
        }
        return std.mem.trimEnd(u8, storage[0..used], " ");
    }
};

test "feed_window gaps derive from all tight loose adjacencies across prepend seam" {
    for ([_]bool{ false, true }) |a| for ([_]bool{ false, true }) |b| for ([_]bool{ false, true }) |c| {
        var window: Window = .{};
        var first = testEntry(10, "A");
        first.tight = a;
        var second = testEntry(20, "B");
        second.tight = b;
        var third = testEntry(30, "C");
        third.tight = c;
        try window.append(&.{ second, third });
        try window.prepend(&.{first});
        try testing.expectEqualStrings("B\n", window.text(second.key).bytes);
        const entries = window.heights(.{ .width = 8, .method = .unicode });
        const ab: u32 = @intFromBool(!(a and b));
        const bc: u32 = @intFromBool(!(b and c));
        try testing.expectEqualSlices(u32, &.{1 + ab}, entries[0].lines);
        try testing.expectEqualSlices(u32, &.{1 + bc}, entries[1].lines);
        var screen: TestScreen = .{};
        var buf: [64]u8 = undefined;
        window.draw(.{ .first = 0 }, screen.window(8, 8), true, .{}, .{});
        try testing.expectEqualStrings("A", screen.row(0, &buf));
        if (ab != 0) try testing.expectEqualStrings("", screen.row(1, &buf));
        try testing.expectEqualStrings("B", screen.row(@intCast(1 + ab), &buf));
        if (bc != 0) try testing.expectEqualStrings("", screen.row(@intCast(2 + ab), &buf));
        try testing.expectEqualStrings("C", screen.row(@intCast(2 + ab + bc), &buf));
        if (ab != 0) {
            window.draw(.{ .first = 0, .row = 1 }, screen.window(8, 3), true, .{}, .{});
            try testing.expectEqualStrings("", screen.row(0, &buf));
            try testing.expectEqualStrings("B", screen.row(1, &buf));
        }
    };
}

test "feed_window heights at two widths match drawing and keep Document colours and links" {
    const terminal = @import("TerminalText.zig");
    var rendered: viewport.Sized(256, true) = .{};
    try rendered.append("\x1b[1m\x1b[91mabcdefgh\x1b[0m\n" ++ terminal.link_open ++ "https://r.dev" ++ terminal.link_end ++ "xy" ++ terminal.link_close);
    try rendered.prepare();
    var window: Window = .{};
    try window.append(&.{ .{ .key = .{ .position = 10 }, .text = Text.fromDocument(&rendered) }, testEntry(20, "tail") });
    var screen: TestScreen = .{};
    var buffer: [64]u8 = undefined;
    for ([_]u16{ 4, 8 }) |width| {
        const entries = window.heights(.{ .width = width, .method = .unicode });
        const wraps: u32 = if (width == 4) 2 else 1;
        try testing.expectEqualSlices(u32, &.{ wraps, 2 }, entries[0].lines);
        try testing.expectEqualSlices(u32, &.{1}, entries[1].lines);
        const failure: vaxis.Color = .{ .index = 1 };
        window.draw(.{ .first = 0 }, screen.window(width, 8), true, .{}, .{ .failure = failure });
        try testing.expectEqualStrings(if (width == 4) "abcd" else "abcdefgh", screen.row(0, &buffer));
        const cell = screen.screen.readCell(0, 0).?;
        try testing.expect(cell.style.bold);
        try testing.expectEqualDeep(failure, cell.style.fg);
        try testing.expectEqualStrings("xy", screen.row(@intCast(wraps), &buffer));
        try testing.expectEqualStrings("https://r.dev", screen.screen.readCell(0, @intCast(wraps)).?.link.uri);
        try testing.expectEqualStrings("", screen.row(@intCast(wraps + 1), &buffer));
        try testing.expectEqualStrings("tail", screen.row(@intCast(wraps + 2), &buffer));
        if (width == 4) {
            window.draw(.{ .first = 0, .row = 1 }, screen.window(width, 2), true, .{}, .{});
            try testing.expectEqualStrings("efgh", screen.row(0, &buffer));
            try testing.expectEqualStrings("xy", screen.row(1, &buffer));
        }
        const feed: Feed = .{};
        const visible = feed.visible(entries, 8);
        window.draw(visible, screen.window(width, 8), true, .{}, .{});
        try testing.expectEqualStrings("tail", screen.row(7, &buffer));
    }
}

test "feed_window variable length splices move text and styles together atomically" {
    var window: Window = .{};
    var rendered: viewport.Sized(64, true) = .{};
    try rendered.append("\x1b[33mC\x1b[0m");
    try rendered.prepare();
    try window.append(&.{ testEntry(20, "b"), .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&rendered), .tight = true, .provisional = true } });
    try window.prepend(&.{testEntry(10, "a")});
    for ([_][]const u8{ "long\nmany", "z", "", "again" }) |replacement| {
        try window.replace(.{ .position = 20 }, .{ .bytes = replacement });
        const moved = window.text(.{ .position = 30 });
        try testing.expectEqualStrings("C\n", moved.bytes);
        try testing.expectEqualDeep(viewport.CellStyle{ .foreground = .attention }, viewport.cellStyle(moved.styles[0], true));
        try testing.expect(window.entries[2].tight and window.entries[2].provisional);
    }
    const huge: [row_capacity]u8 = @splat('x');
    try testing.expectError(error.WindowFull, window.replaceFrom(.{ .position = 30 }, &.{ testEntry(30, &huge), testEntry(40, &huge), testEntry(50, &huge) }));
    try testing.expectEqual(@as(usize, 3), window.count);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 30 }), window.firstProvisional());
    try testing.expectEqualStrings("a\n", window.text(.{ .position = 10 }).bytes);
    try testing.expectEqualStrings("again\n", window.text(.{ .position = 20 }).bytes);
    try testing.expectEqualStrings("C\n", window.text(.{ .position = 30 }).bytes);
    try window.replaceFrom(.{ .position = 30 }, &.{ testEntry(30, "settled"), testEntry(50, "e") });
    window.trim(1, 1);
    try testing.expectEqualStrings("again\n", window.text(.{ .position = 20 }).bytes);
    try testing.expectEqualStrings("settled\n", window.text(.{ .position = 30 }).bytes);
}

test "feed_window worst case newline scratch exact row cap empty edits and wide ordinals" {
    var window: Window = .{};
    try window.prepend(&.{});
    try window.append(&.{});
    window.trim(0, 0);
    try testing.expectEqual(@as(usize, 0), window.heights(test_layout).len);
    const blank: [row_capacity]u8 = @splat('\n');
    try window.append(&.{
        .{ .key = .{ .position = 5, .ordinal = 1 }, .text = .{ .bytes = &blank }, .tight = true },
        .{ .key = .{ .position = 5, .ordinal = std.math.maxInt(u64) - 1 }, .text = .{ .bytes = &blank }, .tight = true },
        .{ .key = .{ .position = 5, .ordinal = std.math.maxInt(u64) }, .text = .{ .bytes = blank[0 .. byte_capacity - 2 * row_capacity] }, .tight = true },
    });
    try testing.expectEqual(byte_capacity, window.document.length);
    const entries = window.heights(test_layout);
    try testing.expectEqual(@as(u64, byte_capacity), totalRows(entries));
    try testing.expectEqual(row_capacity, entries[0].lines.len);
    try testing.expectEqual(row_capacity, entries[1].lines.len);
    try testing.expectError(error.WindowFull, window.replace(.{ .position = 5, .ordinal = std.math.maxInt(u64) }, .{ .bytes = &blank }));
    try testing.expectEqual(byte_capacity, window.document.length);
    window.low = .{ .position = 1 };
    window.high = .{ .position = 9 };
    try window.append(&.{});
    try testing.expectEqualDeep(@as(?Key, .{ .position = 1 }), window.low);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 9 }), window.high);
}

test "feed_window preserves every Document foreground slot through prepend replace and trim" {
    const cases = .{
        .{ "\x1b[33m", viewport.CellStyle{ .foreground = .attention } },
        .{ "\x1b[90m", viewport.CellStyle{ .foreground = .quiet } },
        .{ "\x1b[91m", viewport.CellStyle{ .foreground = .failure } },
        .{ "\x1b[94m", viewport.CellStyle{ .foreground = .user } },
    };
    inline for (cases) |case| {
        var rendered: viewport.Sized(64, true) = .{};
        try rendered.append(case[0] ++ "X\x1b[0m");
        try rendered.prepare();
        var window: Window = .{};
        try window.append(&.{.{ .key = .{ .position = 20 }, .text = Text.fromDocument(&rendered) }});
        try window.prepend(&.{testEntry(10, "before")});
        try window.replace(.{ .position = 10 }, .{ .bytes = "longer before" });
        window.trim(1, 0);
        const text = window.text(.{ .position = 20 });
        try testing.expectEqualDeep(case[1], viewport.cellStyle(text.styles[0], true));
    }
}

test "feed_window styled newline drawing parity for every splice" {
    const plain: vaxis.Style = .{ .bg = .{ .index = 19 } };
    const colours: viewport.Colours = .{ .band = .{ .rgb = .{ 28, 29, 35 } } };
    for ([_][]const u8{ "\x1b[40m\n\x1b[0m", "\x1b[40mcode\n\x1b[0m" }) |input| {
        var source: viewport.Sized(256, true) = .{};
        try source.append(input);
        try source.prepare();
        for (0..4) |operation| {
            var window: Window = .{};
            const entry: Entry = .{ .key = .{ .position = 10 }, .text = Text.fromDocument(&source) };
            switch (operation) {
                0 => try window.append(&.{entry}),
                1 => try window.prepend(&.{entry}),
                2 => {
                    try window.append(&.{testEntry(10, "old")});
                    try window.replace(entry.key, entry.text);
                },
                3 => {
                    var old = testEntry(10, "old");
                    old.provisional = true;
                    try window.append(&.{old});
                    try window.replaceFrom(entry.key, &.{entry});
                },
                else => unreachable,
            }
            _ = window.heights(.{ .width = 8, .method = .unicode });
            for ([_]bool{ false, true }) |colour| {
                var expected: TestScreen = .{};
                const target = expected.window(8, 3);
                target.fill(.{ .style = plain });
                _ = source.draw(target, .{}, true, colour, plain, colours);
                var actual: TestScreen = .{};
                window.draw(.{ .first = 0 }, actual.window(8, 3), colour, plain, colours);
                for (0..3) |row| for (0..8) |column| {
                    const a = actual.screen.readCell(@intCast(column), @intCast(row)).?;
                    const b = expected.screen.readCell(@intCast(column), @intCast(row)).?;
                    try testing.expectEqualStrings(b.char.grapheme, a.char.grapheme);
                    try testing.expectEqualDeep(b.style, a.style);
                };
            }
        }
    }
}

test "feed_window invisible provisional keys own replay without adding rows or adjacency gaps" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.* = .{};
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "a\n" }, .tight = true },
        .{ .key = .{ .position = 20 }, .text = .{ .bytes = "" }, .provisional = true },
        .{ .key = .{ .position = 30 }, .text = .{ .bytes = "" }, .provisional = true },
        .{ .key = .{ .position = 40 }, .text = .{ .bytes = "b\n" }, .tight = true, .provisional = true },
    });
    try testing.expectEqualDeep(@as(?Key, .{ .position = 20 }), window.firstProvisional());
    try testing.expectEqual(@as(u64, 2), totalRows(window.heights(test_layout)));
    try testing.expectEqual(@as(usize, 0), window.heights(test_layout)[1].lines.len);
    window.forward_partial = true;
    try window.replaceFrom(.{ .position = 20 }, &.{testEntry(20, "z")});
    try testing.expect(window.firstProvisional() == null);
    try testing.expectEqual(@as(u64, 3), totalRows(window.heights(test_layout)));
    window.trim(0, 1);
    try testing.expect(!window.forward_partial);
    try testing.expectEqual(@as(usize, 1), window.count);
}

test "feed_window target capacity admits whole entries atomically across trim reload and replacement" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.* = .{};
    var prepared: viewport.Sized(1024, true) = .{};
    var targets: [16]MessageTarget = undefined;
    const reference: View.Collapsed = .{ .position = 1, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = false };
    for (&targets, 0..) |*target, index| {
        target.* = .{ .offset = index * "┄\n".len, .target = reference };
        try prepared.append(View.Mark.summary ++ "┄" ++ View.Mark.reset ++ "\n");
    }
    try prepared.prepare();
    for (0..32) |index| {
        for (&targets, 0..) |*target, ordinal| {
            target.target.position = 1000 + index * targets.len + ordinal;
            target.target.ordinal = ordinal;
        }
        try window.append(&.{.{ .key = .{ .position = index + 1 }, .text = Text.fromDocument(&prepared), .messages = &targets }});
    }
    try testing.expectEqual(@as(usize, 512), window.target_count);
    const length = window.document.length;
    const last = window.messageAt(.{ .key = .{ .position = 32 }, .offset = targets[15].offset }).?;
    try testing.expectEqual(@as(u64, 1511), last.position);
    const next: Entry = .{ .key = .{ .position = 33 }, .text = Text.fromDocument(&prepared), .messages = &targets, .provisional = true };
    try testing.expectError(error.WindowFull, window.append(&.{next}));
    try testing.expectError(error.WindowFull, window.prepend(&.{.{ .key = .{ .position = 0 }, .text = Text.fromDocument(&prepared), .messages = &targets }}));
    try testing.expectEqual(@as(usize, 32), window.count);
    try testing.expectEqual(length, window.document.length);
    try testing.expectEqual(@as(usize, 512), window.target_count);
    try testing.expectEqualDeep(last, window.messageAt(.{ .key = .{ .position = 32 }, .offset = targets[15].offset }).?);
    window.trim(1, 0);
    try testing.expect(window.messageAt(.{ .key = .{ .position = 1 }, .offset = 0 }) == null);
    try testing.expectEqual(@as(usize, 496), window.target_count);
    try window.append(&.{next});
    try testing.expectEqual(@as(usize, 512), window.target_count);
    const before_replacement = window.document.length;
    try testing.expectError(error.WindowFull, window.replaceFrom(next.key, &.{ next, .{ .key = .{ .position = 34 }, .text = Text.fromDocument(&prepared), .messages = &targets } }));
    try testing.expectEqual(before_replacement, window.document.length);
    try testing.expectEqualDeep(@as(?Key, next.key), window.firstProvisional());
    try testing.expectEqual(@as(usize, 512), window.target_count);
    targets[0].target.position = 9000;
    try window.replaceFrom(next.key, &.{.{ .key = next.key, .text = Text.fromDocument(&prepared), .messages = &targets }});
    try testing.expectEqual(@as(usize, 512), window.target_count);
    try testing.expectEqual(@as(u64, 9000), window.messageAt(.{ .key = next.key, .offset = 0 }).?.position);
    window.trim(0, 1);
    try testing.expect(window.messageAt(.{ .key = next.key, .offset = 0 }) == null);
    try window.prepend(&.{.{ .key = .{ .position = 1 }, .text = Text.fromDocument(&prepared), .messages = &targets }});
    try testing.expectEqual(@as(usize, 512), window.target_count);
    try testing.expectEqual(@as(u64, 9000), window.messageAt(.{ .key = .{ .position = 1 }, .offset = 0 }).?.position);
}

test "feed_window rows answer positionAtWith for every screen row from every first row" {
    const tool_fold = @import("tool_fold.zig");
    var tool: viewport.Sized(1024, true) = .{};
    try tool.append(tool_fold.heading_marker ++ "$ Bash done\n  wide 漢字漢字漢字 cells wrap here\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n");
    try tool.prepare();
    var window: Window = .{};
    var tight = testEntry(30, "tight one\ntight two two two\n");
    tight.tight = true;
    var empty = testEntry(35, "");
    empty.provisional = true;
    try window.append(&.{
        testEntry(10, "alpha beta gamma delta epsilon zeta\n\nshort\n"),
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&tool), .tight = true },
        tight,
        empty,
        testEntry(40, "× Provider unreachable\n"),
    });
    const presentation: Presentation = .{ .latest_ending = .{ .key = .{ .position = 40 }, .cause = @import("marks.zig").cause("provider_http_500", null) }, .retry_actionable = true };
    for ([_]u16{ 1, 3, 7, 16, 80 }) |width| {
        const layout: viewport.Layout = .{ .width = width, .method = .unicode };
        const entries = window.heightsWith(layout, presentation);
        var total: u32 = 0;
        for (entries) |entry| for (entry.lines) |rows| {
            total += rows;
        };
        for (0..window.count + 1) |first| {
            const lines = if (first < window.count) entries[first].lines else &[_]u32{1};
            for (lines, 0..) |line_rows, line| for (0..line_rows) |row| for ([_]u32{ 0, 2 }) |pad| {
                const visible: Feed.Visible = .{ .first = first, .line = @intCast(line), .row = @intCast(row), .pad = pad };
                var rows = window.rowsWith(visible, layout, presentation);
                for (0..total + pad + 2) |screen_row| {
                    try testing.expectEqual(window.positionAtWith(visible, @intCast(screen_row), layout, presentation), rows.next() orelse null);
                }
                try testing.expectEqual(@as(?Window.Rows.Row, null), rows.next());
            };
        }
    }
    const tall = try testing.allocator.create(Window);
    defer testing.allocator.destroy(tall);
    tall.* = .{};
    var entries: [200]Entry = undefined;
    for (&entries, 0..) |*entry, i| {
        entry.* = testEntry(100 + i, if (i % 3 == 0) "one\ntwo words wrap\n" else "row\n");
        entry.tight = i % 2 == 0;
    }
    try tall.append(&entries);
    const narrow: viewport.Layout = .{ .width = 5, .method = .unicode };
    var total: u32 = 0;
    for (tall.heights(narrow)) |entry| for (entry.lines) |rows| {
        total += rows;
    };
    try testing.expect(total > 400);
    var rows = tall.rowsWith(.{ .first = 0 }, narrow, .{});
    for (0..total + 1) |screen_row| try testing.expectEqual(tall.positionAt(.{ .first = 0 }, @intCast(screen_row), narrow), rows.next() orelse null);
}

const QuoteTestSink = struct {
    writer: *std.Io.Writer,
    in_body: bool = false,
    pub fn feed(self: *@This(), bytes: []const u8) !void {
        if (self.in_body) try self.writer.writeAll(@import("TerminalText.zig").body_off);
        self.in_body = false;
        try self.writer.writeAll(bytes);
    }
    pub fn body(self: *@This(), bytes: []const u8) !void {
        if (!self.in_body) try self.writer.writeAll(@import("TerminalText.zig").body_on);
        self.in_body = true;
        try self.writer.writeAll(bytes);
    }
};

test "selection extraction includes visible tool rows and keeps linked answer text" {
    const gpa = std.testing.allocator;
    const fold = @import("tool_fold.zig");
    var rendered: std.Io.Writer.Allocating = .init(gpa);
    defer rendered.deinit();
    var sink: QuoteTestSink = .{ .writer = &rendered.writer };
    try sink.feed(fold.heading_marker ++ "✓ Bash succeeded\n");
    var output: fold.Output = .{};
    try output.feed("    actual indent\n\nliteral ┄ authored\n");
    for (0..fold.max_lines) |_| try output.feed("tail\n");
    try output.finish(&sink);
    try sink.feed("Finished\n");
    var answer: View.Answer(*QuoteTestSink) = undefined;
    answer.init(&sink, "", false, .{ .viewport = .unicode });
    const linked = "[shown label](https://example.test/private-hidden-address)\n";
    for (linked) |byte| try answer.feed(&.{byte});
    try answer.finish();
    try sink.body("\n");
    try sink.feed("");
    var document: viewport.Sized(4096, true) = .{};
    try document.append(rendered.written());
    try document.prepare();
    const window = try gpa.create(Window);
    defer gpa.destroy(window);
    window.* = .{};
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = Text.fromDocument(&document) }});
    const result = try @import("transcript_selection.zig").copy(gpa, &window.document, .{ .from = 0, .to = window.document.length });
    defer gpa.free(result.text.bytes);
    const selected = result.text.bytes;
    errdefer std.debug.print("selected={s}\n", .{selected});
    for ([_][]const u8{ "Bash succeeded", "actual indent", "literal ┄ authored", "… 3 more lines", "Finished", "shown label" }) |visible| {
        try std.testing.expect(std.mem.indexOf(u8, selected, visible) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, selected, "private-hidden-address") == null);
}

test "selection extraction keeps collapsed UserBody preview text" {
    const gpa = std.testing.allocator;
    var source_storage: [2048]u8 = undefined;
    var source_writer = std.Io.Writer.fixed(&source_storage);
    const phrase = "Konstantin Oberhauser-Wettstein reviewed the Unicode selection boundary. ";
    for (0..2) |_| {
        for (0..8) |_| try source_writer.writeAll(phrase);
        try source_writer.writeByte('\n');
    }
    try source_writer.writeAll("private hidden remainder must not be quoted\n");
    const source = source_writer.buffered();
    var rendered: std.Io.Writer.Allocating = .init(gpa);
    defer rendered.deinit();
    var sink: QuoteTestSink = .{ .writer = &rendered.writer };
    try View.userPrefix(&sink, false, 0);
    var body: View.UserBody(*QuoteTestSink) = undefined;
    try body.init(&sink, source.len, false);
    try body.feed(source);
    try std.testing.expect(try body.finish());
    try sink.feed("\n");
    var document: viewport.Sized(2048, true) = .{};
    try document.append(rendered.written());
    try document.prepare();
    const window = try gpa.create(Window);
    defer gpa.destroy(window);
    window.* = .{};
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = Text.fromDocument(&document) }});
    const first = std.mem.indexOf(u8, window.document.text(), "Konstantin").?;
    const partial = try @import("transcript_selection.zig").copy(gpa, &window.document, .{ .from = first, .to = first + 100 });
    defer gpa.free(partial.text.bytes);
    try std.testing.expectEqualStrings(source[0..100], partial.text.bytes);
    const whole = try @import("transcript_selection.zig").copy(gpa, &window.document, .{ .from = 0, .to = window.document.length });
    defer gpa.free(whole.text.bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, whole.text.bytes, source[0..200]));
    try std.testing.expect(std.mem.indexOf(u8, whole.text.bytes, "private hidden remainder") == null);
}

test "feed_window consecutive tool rows stay adjacent folded or open across every outcome and page seam" {
    const fold = @import("tool_fold.zig");
    const protocol = @import("protocol.zig");
    const Sink = struct {
        document: *viewport.Sized(1024, true),
        pub fn feed(self: @This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
    };
    for (std.enums.values(protocol.ToolPresentation.Code)) |a| for (std.enums.values(protocol.ToolPresentation.Code)) |b| {
        for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |hosted| {
            var first: viewport.Sized(1024, true) = .{};
            var second: viewport.Sized(1024, true) = .{};
            try first.append(if (hosted) fold.row_marker else fold.heading_marker);
            try View.toolResult(.{ .line = null, .code = a, .sign = tool_presentation.signOf(a, .done), .publication_position = null }, Sink{ .document = &first }, false);
            if (open) try first.append(fold.output_marker ++ "    saved output\n");
            try second.append(fold.heading_marker);
            try View.toolResult(.{ .line = null, .code = b, .sign = tool_presentation.signOf(b, .done), .publication_position = null }, Sink{ .document = &second }, false);
            try first.prepare();
            try second.prepare();
            var window: Window = .{};
            try window.append(&.{.{ .key = .{ .position = 30 }, .text = Text.fromDocument(&second), .tight = b == .succeeded }});
            try window.prepend(&.{.{ .key = .{ .position = 20 }, .text = .{ .bytes = "" }, .provisional = true }});
            try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&first), .tight = a == .succeeded }});
            try window.append(&.{.{ .key = .{ .position = 40 }, .text = Text.fromDocument(&second), .tight = b == .succeeded }});
            try testing.expectEqual(@as(u1, 0), window.gapAfter(0));
            try testing.expectEqual(@as(u1, 0), window.gapAfter(2));
            _ = window.heights(.{ .width = 40, .method = .unicode });
            var screen: TestScreen = .{};
            window.draw(.{ .first = 0 }, screen.window(40, 8), false, .{}, .{});
            var row: [128]u8 = undefined;
            if (open) try testing.expectEqualStrings("    saved output", screen.row(1, &row));
            const next_row: u16 = if (open) 2 else 1;
            try testing.expect(std.mem.endsWith(u8, screen.row(next_row, &row), "Tool call") or std.mem.indexOf(u8, screen.row(next_row, &row), "Tool call · ") != null);
            var other: [128]u8 = undefined;
            try testing.expectEqualStrings(screen.row(next_row, &row), screen.row(next_row + 1, &other));
        };
    };
    for ([_][]const u8{ "user\n", "assistant\n" }) |message| {
        var tool: viewport.Sized(128, true) = .{};
        try tool.append(fold.heading_marker ++ "× Tool\n");
        try tool.prepare();
        var window: Window = .{};
        try window.append(&.{
            .{ .key = .{ .position = 1 }, .text = .{ .bytes = message } },
            .{ .key = .{ .position = 2 }, .text = Text.fromDocument(&tool) },
            .{ .key = .{ .position = 3 }, .text = .{ .bytes = message } },
        });
        try testing.expectEqual(@as(u1, 1), window.gapAfter(0));
        try testing.expectEqual(@as(u1, 1), window.gapAfter(1));
    }
}

test "feed message identity survives display replacement and trimming" {
    const window = try std.testing.allocator.create(Window);
    defer std.testing.allocator.destroy(window);
    window.* = .{};
    const original: [36]u8 = @splat('a');
    const next: [36]u8 = @splat('b');
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .text = .{ .bytes = "original\n" }, .message_key = original },
        .{ .key = .{ .position = 2 }, .text = .{ .bytes = "next\n" }, .message_key = next },
    });
    try window.replace(.{ .position = 2 }, .{ .bytes = "expanded\n" });
    try std.testing.expectEqual(next, window.entries[1].message_key.?);
    window.trim(1, 0);
    try std.testing.expectEqual(next, window.entries[0].message_key.?);
    try std.testing.expectEqual(@as(u64, 2), window.entries[0].key.position);
}

test "content_links SUI-26 rendered links wrap, hit and leave with their content" {
    const input = "See [Tool loading docs](/Users/divyanshgolyan/code/personal/rui/docs/using-rui.md:316).";
    const label = "Tool loading docs";
    const expected = "See " ++ label ++ ".";
    const uri = "file:///Users/divyanshgolyan/code/personal/rui/docs/using-rui.md";
    for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .home = "/home/test" };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try renderer.finish();
        var rendered: viewport.Sized(1024, true) = .{};
        try rendered.append(output.written());
        try rendered.prepare();
        var window: Window = .{};
        try window.append(&.{ .{ .key = .{ .position = 10 }, .text = Text.fromDocument(&rendered) }, testEntry(20, "tail") });
        var screen: TestScreen = .{};
        for ([_]u16{ 8, 40 }) |width| {
            _ = window.heights(.{ .width = width, .method = .unicode });
            window.draw(.{ .first = 0 }, screen.window(width, 8), true, .{}, .{});
            var seen: usize = 0;
            for (0..8) |row| for (0..width) |column| {
                if (seen == expected.len) break;
                const cell = screen.screen.readCell(@intCast(column), @intCast(row)).?;
                if (cell.char.grapheme.len == 0) continue;
                if (expected[seen] == ' ' and cell.char.grapheme[0] != ' ') seen += 1;
                if (cell.char.grapheme[0] == ' ' and expected[seen] != ' ') continue;
                try testing.expectEqualStrings(expected[seen .. seen + 1], cell.char.grapheme);
                const in_link = seen >= 4 and seen < 4 + label.len;
                try testing.expectEqualStrings(if (in_link) uri else "", cell.link.uri);
                try testing.expectEqual(in_link, cell.style.ul_style == .single);
                seen += 1;
            };
            try testing.expectEqual(expected.len, seen);
        }
        window.trim(1, 0);
        _ = window.heights(.{ .width = 8, .method = .unicode });
        window.draw(.{ .first = 0 }, screen.window(8, 3), true, .{}, .{});
        var row: [64]u8 = undefined;
        try testing.expectEqualStrings("tail", screen.row(0, &row));
        for (0..8) |column| try testing.expectEqualStrings("", screen.screen.readCell(@intCast(column), 0).?.link.uri);
    }
}
