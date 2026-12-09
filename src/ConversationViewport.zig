const std = @import("std");
const utf8_validation = @import("utf8_validation.zig");
const vaxis = @import("vaxis");
const gwidth = @import("terminal_width");
const unicode = @import("terminal_unicode");
const state_marks = @import("marks.zig");
const TerminalText = @import("TerminalText.zig");
const session_id = @import("session_id.zig");
const tool_fold = @import("tool_fold.zig");
const display_text = @import("display_text.zig");
const tile_layout = @import("tile_layout.zig");
pub const Document = Sized(capacity, true);
pub const Method = gwidth.Method;

pub const column_width = 84;
/// Widest a sent message's text runs before it wraps; a bubble never grows past this many cells.
pub const bubble_text_width = 56;
/// Tinted cells either side of a bubble's text.
const bubble_padding = 2;
/// Bytes from which a sent message's widest line is measured once, when the document's text settles. Messages are disjoint
/// spans of the text, so a document of `limit` bytes holds at most `limit / measured_message_bytes` of them; a shorter message
/// is measured from its own few lines each time it is laid out.
const measured_message_bytes = 64;
pub const Span = struct { x: u16, width: u16 };
/// What a line says that a person can reveal: their sent message, or an answer.
pub const Said = enum { sent, answer };
/// Where one printed line sits in a view `width` wide. Pure; draw, lineRows and selection reach it only via printLine.
pub const Box = struct { band: Span, text: Span };
/// Where a line's tile band starts (`top` rows below the line's first row) and the columns its tiles are laid out in.
pub const TileBand = struct { top: u16, text: Span };

/// A view is exactly the feed column (`feedColumn` places it), so a line fills it and nothing it paints can pass the column's edges.
/// A line without `message` has its text and band fill the view. A sent message (`message` = its shown cells) is a bubble on the
/// view's right edge: its band hugs its text up to `bubble_text_width` with `bubble_padding` cells either side. A view too narrow
/// for the padding leaves the bubble unpadded.
pub fn box(width: u16, message: ?u16) Box {
    const whole: Span = .{ .x = 0, .width = width };
    const cells = message orelse return .{ .band = whole, .text = whole };
    if (width < 2 * bubble_padding + 1) return .{ .band = whole, .text = whole };
    const text_width = @max(1, @min(cells, bubble_text_width, width - 2 * bubble_padding));
    const band_width = text_width + 2 * bubble_padding;
    const band_x = width - band_width;
    return .{ .band = .{ .x = band_x, .width = band_width }, .text = .{ .x = band_x + bubble_padding, .width = text_width } };
}

/// The feed column in a pane `width` wide whose feed is inset `inset` cells from its left edge, in pane columns: at most
/// `column_width` cells, centred in the rest of the pane. The feed, the activity under it and the composer are each drawn
/// exactly this wide, so they share both edges.
pub fn feedColumn(width: u16, inset: u16) Span {
    const room = width -| inset;
    const w = @min(column_width, room);
    return .{ .x = @min(width, inset) + (room - w) / 2, .width = w };
}

pub const capacity = 256 * 1024;
pub const widest_cluster = display_text.widest_cluster;
pub const longest_cluster = display_text.longest_cluster;

pub const Position = @import("ViewportPosition.zig");

pub const Layout = struct {
    width: u16,
    method: gwidth.Method,

    fn measuring(self: Layout, screen: *vaxis.Screen) vaxis.Window {
        screen.* = .{ .width = self.width, .height = std.math.maxInt(u16), .width_method = self.method };
        return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = self.width, .height = std.math.maxInt(u16), .screen = screen };
    }
};

pub const representable = display_text.representable;

pub fn linkedSegment(text: []const u8, style: vaxis.Style, uri: []const u8) vaxis.Cell.Segment {
    return .{ .text = text, .style = style, .link = .{ .uri = uri } };
}

pub var measured_lines: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {};

fn rowsUsed(result: vaxis.Window.PrintResult) u16 {
    return if (result.col == 0 and result.row != 0 and !result.overflow) result.row else result.row +| 1;
}

pub const Colours = struct {
    quiet: vaxis.Color = .default,
    user: vaxis.Color = .default,
    attention: vaxis.Color = .default,
    failure: vaxis.Color = .default,
    band: vaxis.Color = .default,
    user_band: vaxis.Color = .default,
    /// The well a tool's output sits in, set apart from the band its input shares with the tool's line.
    well: vaxis.Color = .default,
    selection: vaxis.Color = .default,
    no_depth: bool = false,
};

pub const RetainedStyle = u16;
const body_bit: RetainedStyle = 1 << 8;

const user_message_bit: RetainedStyle = 1 << 10;
const user_start_bit: RetainedStyle = 1 << 11;
const user_end_bit: RetainedStyle = 1 << 12;
const full_width_bit: RetainedStyle = 1 << 13;
const leader_bit: RetainedStyle = 1 << 9;
const quoted_bit: RetainedStyle = 1 << 15;
/// On the first byte of a sent message whose images draw as tiles: its line reserves the tile band.
const tiles_bit: RetainedStyle = 1 << 14;

const foreground_mask: RetainedStyle = 0b111 << 3;
const code_index: u8 = 5;
const linked_index: u8 = 6;
const address_index: u8 = 7;

pub fn seamStyle(value: RetainedStyle) RetainedStyle {
    return (value & (body_bit | user_message_bit | user_start_bit | user_end_bit | full_width_bit | leader_bit | quoted_bit)) | (if (foregroundIndex(value) == code_index) @as(RetainedStyle, code_index) << 3 else 0);
}

fn foregroundIndex(value: RetainedStyle) u8 {
    return @intCast((value & foreground_mask) >> 3);
}

fn isLinked(value: RetainedStyle) bool {
    const index = foregroundIndex(value);
    return index == linked_index or (index >= 1 and index <= 4 and value & 4 != 0);
}
const user_bit: RetainedStyle = 1 << 6;
const summary_bit: RetainedStyle = 1 << 7;

fn isSidenote(value: RetainedStyle) bool {
    return value & (user_bit | summary_bit) == summary_bit;
}
pub const CellStyle = struct {
    bold: bool = false,
    quiet: bool = false,
    italic: bool = false,
    underline: bool = false,
    foreground: ?enum { attention, quiet, failure, user } = null,
};
pub fn cellStyle(value: RetainedStyle, colour: bool) CellStyle {
    const index = foregroundIndex(value);
    const quiet = colour and value & (user_bit | summary_bit) != 0;
    return .{
        .bold = value & 1 != 0,
        .quiet = quiet,
        .italic = value & 2 != 0 and value & (user_bit | user_message_bit) == 0,
        .underline = value & 4 != 0,
        .foreground = if (colour) switch (index) {
            1 => .attention,
            2 => .quiet,
            3 => .failure,
            4 => .user,
            else => null,
        } else null,
    };
}

pub const Summaries = struct { count: usize = 0, last: ?usize = null };

const LinkEvent = union(enum) { open, close: struct { empty: bool }, reset };

const Link = enum {
    none,
    address,
    text,

    fn next(link: Link, event: LinkEvent) Link {
        return switch (event) {
            .open => .address,
            .close => |close| {
                std.debug.assert(link == .address);
                return if (close.empty) .none else .text;
            },
            .reset => .none,
        };
    }
};

/// What an SGR escape does beyond the style it leaves: a sent message's first or last byte, or its tile band.
const CodeEffect = enum { none, user_start, user_end, tiles };

/// The one table of Rui's display escapes: how escape `code` changes `style`.
fn applyCode(style: *RetainedStyle, code: []const u8) CodeEffect {
    const eql = std.mem.eql;
    if (eql(u8, code, TerminalText.user_message_on)) {
        style.* |= user_message_bit;
        return .user_start;
    }
    if (eql(u8, code, TerminalText.user_message_resume)) {
        style.* |= user_message_bit;
        return .none;
    }
    if (eql(u8, code, TerminalText.user_message_off)) {
        style.* &= ~user_message_bit;
        return .user_end;
    }
    if (eql(u8, code, TerminalText.tiles_on)) return .tiles;
    style.* = if (eql(u8, code, TerminalText.leader_on))
        style.* | leader_bit
    else if (eql(u8, code, TerminalText.quoted_leader_on))
        style.* | leader_bit | quoted_bit
    else if (eql(u8, code, TerminalText.leader_off))
        style.* & ~(leader_bit | quoted_bit)
    else if (eql(u8, code, TerminalText.full_width_on))
        style.* | full_width_bit
    else if (eql(u8, code, TerminalText.full_width_off))
        style.* & ~full_width_bit
    else if (eql(u8, code, TerminalText.body_on))
        style.* | body_bit
    else if (eql(u8, code, TerminalText.body_off))
        style.* & ~(body_bit | full_width_bit)
    else if (eql(u8, code, "\x1b[0m"))
        style.* & (body_bit | user_message_bit | full_width_bit)
    else if (eql(u8, code, "\x1b[1m"))
        style.* | 1
    else if (eql(u8, code, "\x1b[3m"))
        style.* | 2
    else if (eql(u8, code, "\x1b[4m"))
        style.* | 4
    else if (eql(u8, code, "\x1b[2m"))
        style.* | user_bit
    else if (eql(u8, code, "\x1b[2;8m"))
        style.* | user_bit | summary_bit
    else if (eql(u8, code, "\x1b[8m"))
        (style.* & ~user_bit) | summary_bit
    else if (eql(u8, code, "\x1b[39m"))
        style.* & ~foreground_mask
    else
        (style.* & ~foreground_mask) | (@as(RetainedStyle, colourIndex(code)) << 3);
    return .none;
}

fn colourIndex(code: []const u8) u8 {
    for (colour_codes, 1..) |known, index| if (std.mem.eql(u8, code, known)) return @intCast(index);
    unreachable;
}

/// Foreground escapes by colour index, from 1: attention, quiet, failure, user, code.
const colour_codes = [_][]const u8{ "\x1b[33m", "\x1b[90m", "\x1b[91m", "\x1b[94m", "\x1b[40m" };

/// The styles an escape stream leaves open, so a text cut from it can start again looking the same.
/// A sent message resumes without its top edge: the cut falls inside it.
pub const Resume = struct {
    style: RetainedStyle = 0,
    control: [8]u8 = undefined,
    control_length: usize = 0,
    link: Link = .none,
    address_empty: bool = true,

    /// The longest `escapes` result.
    pub const escapes_capacity = 64;

    pub fn feed(self: *Resume, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.control_length == 0 and byte != 0x1b) {
                if (self.link == .address) self.address_empty = false;
                continue;
            }
            if (self.control_length == self.control.len) {
                self.control_length = 0;
                continue;
            }
            self.control[self.control_length] = byte;
            self.control_length += 1;
            const code = self.control[0..self.control_length];
            if (byte == 'm') {
                _ = applyCode(&self.style, code);
            } else if (std.mem.eql(u8, code, TerminalText.link_open)) {
                self.link = self.link.next(.open);
                self.address_empty = true;
            } else if (std.mem.eql(u8, code, TerminalText.link_end)) {
                self.link = self.link.next(.{ .close = .{ .empty = self.address_empty } });
            } else continue;
            self.control_length = 0;
        }
    }

    /// Whether the stream may be cut here: outside an escape and outside a link.
    pub fn atBoundary(self: *const Resume) bool {
        return self.control_length == 0 and self.link == .none;
    }

    /// The escapes that open this style again on a fresh text.
    pub fn escapes(self: *const Resume, buffer: *[escapes_capacity]u8) []const u8 {
        var out: std.Io.Writer = .fixed(buffer);
        const style = self.style;
        const flags = [_]struct { bit: RetainedStyle, code: []const u8 }{
            .{ .bit = body_bit, .code = TerminalText.body_on },
            .{ .bit = full_width_bit, .code = TerminalText.full_width_on },
            .{ .bit = user_message_bit, .code = TerminalText.user_message_resume },
            .{ .bit = 1, .code = "\x1b[1m" },
            .{ .bit = 2, .code = "\x1b[3m" },
            .{ .bit = 4, .code = "\x1b[4m" },
        };
        for (flags) |flag| if (style & flag.bit != 0) out.writeAll(flag.code) catch unreachable;
        if (style & leader_bit != 0) out.writeAll(if (style & quoted_bit != 0) TerminalText.quoted_leader_on else TerminalText.leader_on) catch unreachable;
        out.writeAll(switch (style & (user_bit | summary_bit)) {
            0 => "",
            user_bit => "\x1b[2m",
            summary_bit => "\x1b[8m",
            else => "\x1b[2;8m",
        }) catch unreachable;
        const index = foregroundIndex(style);
        if (index != 0) out.writeAll(colour_codes[index - 1]) catch unreachable;
        return out.buffered();
    }
};

pub fn Sized(comptime limit: usize, comptime styled: bool) type {
    return struct {
        const Self = @This();
        const Mark = struct { origin: u64 = 0, length: usize = 0, replacements: u32 = 0, width_method: gwidth.Method = .wcwidth };
        bytes: [limit]u8 = undefined,
        styles: [if (styled) limit else 0]RetainedStyle = undefined,
        style: RetainedStyle = 0,
        user_start_pending: bool = false,
        tiles_pending: bool = false,
        control: [8]u8 = undefined,
        control_length: usize = 0,
        link: Link = .none,
        address_length: usize = 0,
        length: usize = 0,
        origin: u64 = 0,
        top: ?Position = null,
        width_method: gwidth.Method = .wcwidth,
        escaped: ?Mark = null,
        quotes: bool = false,
        replacements: u32 = 0,
        measured: Measured = .{},

        /// The sent messages of at least `measured_message_bytes` bytes in the settled text, in document order: each one's line
        /// span and the cells of its widest shown line. It describes the text only while `escapeOwed()` is false.
        const Measured = struct {
            const most = if (styled) limit / measured_message_bytes else 0;
            comptime {
                std.debug.assert(limit <= std.math.maxInt(u32));
            }
            count: usize = 0,
            heads: [most]u32 = undefined,
            ends: [most]u32 = undefined,
            cells: [most]u16 = undefined,

            fn add(self: *Measured, head: usize, end: usize, cells: u16) void {
                if (most == 0) unreachable;
                std.debug.assert(self.count < most and (self.count == 0 or self.ends[self.count - 1] <= head));
                self.heads[self.count] = @intCast(head);
                self.ends[self.count] = @intCast(end);
                self.cells[self.count] = cells;
                self.count += 1;
            }

            /// The widest line of the measured message whose span holds `offset`, or null when no measured message does.
            fn cellsAt(self: *const Measured, offset: usize) ?u16 {
                if (most == 0) return null;
                var low: usize = 0;
                var high = self.count;
                while (low < high) {
                    const middle = low + (high - low) / 2;
                    if (self.heads[middle] <= offset) low = middle + 1 else high = middle;
                }
                if (low == 0 or offset >= self.ends[low - 1]) return null;
                return self.cells[low - 1];
            }
        };

        pub fn append(self: *Self, input: []const u8) !void {
            if (!styled) return self.appendText(input);
            var start: usize = 0;
            for (input, 0..) |byte, index| {
                if (self.control_length != 0 or byte == 0x1b) {
                    try self.appendText(input[start..index]);
                    std.debug.assert(self.control_length < self.control.len);
                    self.control[self.control_length] = byte;
                    self.control_length += 1;
                    if (byte == 'm') {
                        switch (applyCode(&self.style, self.control[0..self.control_length])) {
                            .none => {},
                            .user_start => self.user_start_pending = true,
                            .user_end => {
                                if (self.length != 0 and !self.user_start_pending and self.styles[self.length - 1] & user_message_bit != 0) self.styles[self.length - 1] |= user_end_bit;
                                self.user_start_pending = false;
                                self.tiles_pending = false;
                            },
                            .tiles => self.tiles_pending = true,
                        }
                        self.control_length = 0;
                    } else if (std.mem.eql(u8, self.control[0..self.control_length], TerminalText.link_open)) {
                        self.link = self.link.next(.open);
                        self.address_length = 0;
                        self.control_length = 0;
                    } else if (std.mem.eql(u8, self.control[0..self.control_length], TerminalText.link_end)) {
                        self.link = self.link.next(.{ .close = .{ .empty = self.address_length == 0 } });
                        self.control_length = 0;
                    }
                    start = index + 1;
                }
            }
            try self.appendText(input[start..]);
        }

        fn appendText(self: *Self, input: []const u8) !void {
            var position: usize = 0;
            while (position < input.len) {
                if (self.length == limit) {
                    const wanted = @min(input.len - position, limit);
                    var discard: usize = 0;
                    var clusters = unicode.graphemeIterator(self.text());
                    while (clusters.next()) |cluster| {
                        discard = cluster.start;
                        if (discard >= wanted) break;
                    }
                    if (discard == 0) return error.DisplayGraphemeTooLarge;
                    std.mem.copyForwards(u8, &self.bytes, self.bytes[discard..self.length]);
                    if (styled) std.mem.copyForwards(RetainedStyle, &self.styles, self.styles[discard..self.length]);
                    self.length -= discard;
                    self.origin += discard;
                }
                const count = @min(input.len - position, limit - self.length);
                @memcpy(self.bytes[self.length..][0..count], input[position..][0..count]);
                if (styled) {
                    @memset(self.styles[self.length..][0..count], self.cellValue());
                    if (self.user_start_pending) {
                        self.styles[self.length] |= user_start_bit;
                        self.user_start_pending = false;
                    }
                    if (self.tiles_pending) {
                        self.styles[self.length] |= tiles_bit;
                        self.tiles_pending = false;
                    }
                }
                if (self.link == .address) self.address_length += count;
                self.length += count;
                position += count;
            }
        }

        fn cellValue(self: *const Self) RetainedStyle {
            const index: u8 = switch (self.link) {
                .none => return self.style,
                .address => address_index,
                .text => if (self.style & 4 != 0 and foregroundIndex(self.style) >= 1 and foregroundIndex(self.style) <= 4) return self.style else linked_index,
            };
            return (self.style & ~foreground_mask) | (@as(RetainedStyle, index) << 3);
        }

        fn address(self: *const Self, position: usize) []const u8 {
            if (!isLinked(self.styles[position])) return "";
            var end = position;
            while (end > 0 and isLinked(self.styles[end - 1])) end -= 1;
            var start = end;
            while (start > 0 and foregroundIndex(self.styles[start - 1]) == address_index) start -= 1;
            if (start == 0 and self.origin != 0) return "";
            return self.bytes[start..end];
        }

        fn hidden(self: *const Self, position: usize) bool {
            return styled and foregroundIndex(self.styles[position]) == address_index;
        }

        fn cellLink(self: *const Self, position: usize) vaxis.Cell.Hyperlink {
            if (!styled) return .{};
            const uri = self.address(position);
            if (!std.mem.startsWith(u8, uri, TerminalText.session_link)) return .{ .uri = uri };
            return .{ .params = session_id.fromLink(uri) orelse "" };
        }

        pub fn sessionAt(self: *const Self, position: usize) ?[]const u8 {
            comptime std.debug.assert(styled);
            if (position >= self.text().len) return null;
            const uri = self.address(position);
            return session_id.fromLink(uri);
        }

        pub fn cellOffset(self: *const Self, cell: vaxis.Cell) ?usize {
            const at = @intFromPtr(cell.char.grapheme.ptr);
            const base = @intFromPtr(&self.bytes);
            if (cell.char.grapheme.len == 0 or at < base or at >= base + self.text().len) return null;
            return at - base;
        }

        pub fn shownText(self: *const Self, gpa: std.mem.Allocator, from: usize, to: usize, most: usize) !?[]u8 {
            comptime std.debug.assert(styled);
            const end = @min(to, self.text().len);
            const start = @min(from, end);
            var length: usize = 0;
            for (start..end) |index| {
                if (self.selectable(index)) length += 1;
            }
            if (length > most) return null;
            const out = try gpa.alloc(u8, length);
            length = 0;
            for (start..end) |index| {
                if (!self.selectable(index)) continue;
                out[length] = if (self.bytes[index] == '\t') ' ' else self.bytes[index];
                length += 1;
            }
            return out;
        }

        pub fn bodyAt(self: *const Self, position: usize) bool {
            return styled and position < self.text().len and self.styles[position] & body_bit != 0;
        }

        pub fn assistantWebLinkAt(self: *const Self, position: usize) ?[]const u8 {
            if (!self.bodyAt(position) or self.styles[position] & user_message_bit != 0 or !self.selectable(position)) return null;
            const uri = self.address(position);
            return if (TerminalText.linkTarget(uri)) uri else null;
        }

        pub fn selectable(self: *const Self, position: usize) bool {
            if (position >= self.length) return false;
            if (!styled) return true;
            const value = self.styles[position];
            return !isSidenote(value) and !self.hidden(position);
        }

        pub fn clear(self: *Self) void {
            self.replacements +%= 1;
            self.length = 0;
            self.origin = 0;
            self.top = null;
            self.style = 0;
            self.user_start_pending = false;
            self.tiles_pending = false;
            self.dropPartialControl();
        }

        fn dropPartialControl(self: *Self) void {
            self.control_length = 0;
            self.link = self.link.next(.reset);
        }

        fn currentMark(self: *const Self) Mark {
            return .{ .origin = self.origin, .length = self.length, .replacements = self.replacements, .width_method = self.width_method };
        }

        pub fn escapeOwed(self: *const Self) bool {
            return !std.meta.eql(self.escaped, self.currentMark());
        }

        pub fn text(self: *const Self) []const u8 {
            return utf8_validation.completePrefix(self.bytes[0..self.length]);
        }

        pub fn prepare(self: *Self) !void {
            if (!self.escapeOwed()) return;
            try self.escape();
            self.settle();
        }

        /// Records the resident text as escaped under the current mark and measures its long sent messages. Every change to
        /// the text ends here or changes the mark, so `measured` is current whenever no escape is owed. The one exception,
        /// closing the last message, marks the text's last byte user_end_bit, where every walk of that message already ends.
        fn settle(self: *Self) void {
            self.escaped = self.currentMark();
            if (!styled) return;
            self.measured.count = 0;
            var head: ?usize = null;
            var line: ?usize = if (self.text().len == 0) null else 0;
            while (line) |start| : (line = self.nextLine(start)) {
                const sent = self.lineKind(start, self.lineMarker(start)) == .user_message;
                if (head) |opened| if (!sent or self.lineHas(start, user_start_bit)) {
                    self.measureMessage(opened, start);
                    head = null;
                };
                if (sent and head == null) head = start;
            }
            if (head) |opened| self.measureMessage(opened, self.text().len);
        }

        fn measureMessage(self: *Self, head: usize, end: usize) void {
            if (end - head >= measured_message_bytes) self.measured.add(head, end, self.widestFrom(head));
        }

        fn escape(self: *Self) !void {
            var search = unicode.graphemeIterator(self.text());
            while (search.next()) |cluster| {
                const raw_cluster = cluster.bytes(self.text());
                if (std.mem.eql(u8, raw_cluster, "\n") or std.mem.eql(u8, raw_cluster, "\t") or representable(raw_cluster, self.width_method)) continue;
                const length = self.length;
                var bytes: [limit]u8 = undefined;
                var styles: [if (styled) limit else 0]RetainedStyle = undefined;
                @memcpy(bytes[0..length], self.bytes[0..length]);
                if (styled) @memcpy(styles[0..length], self.styles[0..length]);
                const complete = self.text().len;
                const saved_style = self.style;
                defer self.style = saved_style;
                const saved_link = self.link;
                const saved_address = self.address_length;
                self.link = self.link.next(.reset);
                defer {
                    self.link = saved_link;
                    self.address_length = saved_address;
                }
                self.length = 0;
                var clusters = unicode.graphemeIterator(bytes[0..complete]);
                while (clusters.next()) |value| {
                    if (styled) self.style = styles[value.start];
                    const raw = value.bytes(bytes[0..complete]);
                    if (std.mem.eql(u8, raw, "\n") or std.mem.eql(u8, raw, "\t") or representable(raw, self.width_method)) {
                        for (raw, value.start..) |byte, at| {
                            if (styled) self.style = styles[at];
                            try self.appendText(&.{byte});
                        }
                    } else {
                        if (styled) for (styles[value.start..][0..raw.len]) |original| {
                            if (original & body_bit == 0) self.style &= ~body_bit;
                        };
                        var displayed: display_text.Cluster = .{ .raw = raw, .method = self.width_method };
                        while (displayed.next()) |piece| try self.appendText(piece.bytes);
                    }
                }
                if (styled and complete < length) self.style = styles[complete];
                try self.appendText(bytes[complete..length]);
                return;
            }
        }

        const LineMarker = struct { marker: tool_fold.Marker, end: usize };

        fn lineMarker(self: *const Self, offset: usize) ?LineMarker {
            if (!styled or offset >= self.text().len or foregroundIndex(self.styles[offset]) != address_index) return null;
            var end = offset;
            while (end < self.text().len and foregroundIndex(self.styles[end]) == address_index) : (end += 1) {}
            return .{ .marker = tool_fold.Marker.of(self.bytes[offset..end]) orelse return null, .end = end };
        }

        fn markerAt(self: *const Self, offset: usize) ?tool_fold.Marker {
            return (self.lineMarker(offset) orelse return null).marker;
        }

        /// Which part of an open tool the line at `offset` belongs to, if any.
        pub fn partSide(self: *const Self, offset: usize) ?tool_fold.Side {
            return switch (self.markerAt(offset) orelse return null) {
                .input => .input,
                .output => .output,
                .heading, .row => null,
            };
        }

        /// The row of the line at `offset` its text starts on: below a sent message's top cap and its image tiles.
        pub fn textRow(self: *const Self, offset: usize) u16 {
            const sent = styled and self.lineKind(offset, self.lineMarker(offset)) == .user_message;
            const top: u16 = @intFromBool(sent and self.lineHas(offset, user_start_bit));
            return top + if (styled and self.lineHas(offset, tiles_bit)) tile_layout.band_rows else 0;
        }

        pub fn toolHeading(self: *const Self, offset: usize) bool {
            return self.markerAt(offset) == .heading;
        }

        pub fn toolRow(self: *const Self, offset: usize) bool {
            return self.activityTextStart(offset) != null;
        }

        pub fn activityTextStart(self: *const Self, offset: usize) ?usize {
            const line = self.lineMarker(offset) orelse return null;
            return switch (line.marker) {
                .heading, .row => line.end,
                .input, .output => null,
            };
        }

        fn headingOpen(self: *const Self, offset: usize) bool {
            const next = self.markerAt(self.nextLine(offset) orelse return false) orelse return false;
            return next == .input or next == .output;
        }

        pub fn toolIsOpen(self: *const Self, offset: usize) bool {
            return self.toolHeading(offset) and self.headingOpen(offset);
        }

        pub fn lineEnd(self: *const Self, offset: usize) usize {
            const bytes = self.text();
            return std.mem.indexOfScalarPos(u8, bytes, offset, '\n') orelse bytes.len;
        }

        pub fn nextLine(self: *const Self, offset: usize) ?usize {
            const next = self.lineEnd(offset) + 1;
            return if (next < self.text().len) next else null;
        }

        pub fn previousLine(self: *const Self, offset: usize) ?usize {
            if (offset == 0) return null;
            return if (std.mem.lastIndexOfScalar(u8, self.bytes[0 .. offset - 1], '\n')) |line| line + 1 else 0;
        }

        const Line = enum {
            plain,
            user_message,
            code,
            /// What a tool was asked: on the tool's band, in full ink.
            input,
            /// What a tool sent back: in the well below, quiet.
            output,
            selected,

            /// Whether the line's band is tinted: a coloured band for any non-plain kind, and the reverse-video band of a user message without colour.
            fn paintsBand(kind: Line, colour: bool) bool {
                return kind != .plain and (colour or kind == .user_message);
            }

            fn style(kind: Line, colour: bool, base: vaxis.Style, colours: Colours) vaxis.Style {
                var result = base;
                if (!colour) {
                    if (kind == .user_message) result.reverse = true;
                    return result;
                }
                result.bg = switch (kind) {
                    .plain => base.bg,
                    .user_message => colours.user_band,
                    .code, .input => colours.band,
                    .output => colours.well,
                    .selected => colours.selection,
                };
                if (kind == .output) result.fg = colours.quiet;
                return result;
            }
        };

        /// Whether any byte of the line at `offset`, its newline included, carries style bit `bit`.
        fn lineHas(self: *const Self, offset: usize, bit: RetainedStyle) bool {
            if (!styled) return false;
            const end = self.lineEnd(offset);
            const after = end + @intFromBool(end < self.length);
            for (self.styles[offset..after]) |value| {
                if (value & bit != 0) return true;
            }
            return false;
        }

        fn lineKind(self: *const Self, offset: usize, mark: ?LineMarker) Line {
            if (mark) |value| switch (value.marker) {
                .input => return .input,
                .output => return .output,
                .row => {},
                .heading => if (self.headingOpen(offset)) return .selected,
            };
            if (styled and offset < self.length and foregroundIndex(self.styles[offset]) == code_index) return .code;
            if (self.lineHas(offset, user_message_bit)) return .user_message;
            return .plain;
        }

        /// Cells the text in `from..end` shows: graphemes of hidden links are left out, as printRange leaves them out.
        fn shownCells(self: *const Self, from: usize, end: usize) usize {
            const text_bytes = self.bytes[from..end];
            var cells: usize = 0;
            var clusters = unicode.graphemeIterator(text_bytes);
            while (clusters.next()) |cluster| {
                const position = from + cluster.start;
                if (self.hidden(position) or (styled and isSidenote(self.styles[position]))) continue;
                cells += gwidth.gwidth(cluster.bytes(text_bytes), self.width_method);
            }
            return cells;
        }

        /// Cells of the sent message holding the line at `offset`: the widest shown line of the message.
        /// A message of `measured_message_bytes` or more was measured when the text settled; a shorter one walks its lines.
        fn messageCells(self: *const Self, offset: usize) u16 {
            if (!self.escapeOwed()) if (self.measured.cellsAt(offset)) |cells| return cells;
            var head = offset;
            while (!self.headsMessage(head)) head = self.previousLine(head).?;
            return self.widestFrom(head);
        }

        /// Whether the sent line at `offset` begins its message: it holds user_start_bit, or no sent line precedes it.
        fn headsMessage(self: *const Self, offset: usize) bool {
            if (self.lineHas(offset, user_start_bit)) return true;
            const previous = self.previousLine(offset) orelse return true;
            return self.lineKind(previous, self.lineMarker(previous)) != .user_message;
        }

        /// The widest shown line from the message head at `head` through its user_end_bit line, or through the last sent line.
        fn widestFrom(self: *const Self, head: usize) u16 {
            // A message with tiles takes the full bubble text width, so its band spans the same columns as its text.
            var widest: usize = if (self.lineHas(head, tiles_bit)) bubble_text_width else 0;
            var line: ?usize = head;
            while (line) |start| {
                widest = @max(widest, self.shownCells(start, self.lineEnd(start)));
                if (self.lineHas(start, user_end_bit)) break;
                line = self.nextLine(start);
                if (line) |next| if (self.lineKind(next, self.lineMarker(next)) != .user_message) break;
            }
            return std.math.cast(u16, widest) orelse std.math.maxInt(u16);
        }

        pub fn printLine(self: *const Self, window: vaxis.Window, row: i17, offset: usize, commit: bool, colour: bool, base: vaxis.Style, colours: Colours) u16 {
            return self.printLineWithSuffix(window, row, offset, commit, colour, base, colours, "");
        }

        /// Appends a plain suffix to a wrapping reading line in the same layout pass as its text.
        pub fn printLineWithSuffix(self: *const Self, window: vaxis.Window, row: i17, offset: usize, commit: bool, colour: bool, base: vaxis.Style, colours: Colours, suffix: []const u8) u16 {
            const end = self.lineEnd(offset);
            const after = end + @intFromBool(end < self.length);
            const kind = self.lineKind(offset, self.lineMarker(offset));
            var lower_cap = false;
            if (styled and kind == .user_message) {
                lower_cap = self.lineHas(offset, user_end_bit) or (after == self.length and self.style & user_message_bit != 0);
            }
            const text_row = self.textRow(offset);
            const tile_rows: u16 = if (styled and self.lineHas(offset, tiles_bit)) tile_layout.band_rows else 0;
            const top = text_row != tile_rows;
            const band_row = row + @as(i17, @intFromBool(top));
            const body_row = row + @as(i17, @intCast(text_row));
            const can_colour = colour and !colours.no_depth;
            // Geometry depends on the line kind and its text cells alone, so measuring, drawing and selection agree at every colour depth.
            const geometry = self.lineBox(window.width, offset, kind);
            const used = self.printBody(window, body_row, offset, commit, can_colour, base, colours, geometry, suffix);
            if (commit and can_colour and (kind == .input or kind == .output)) paintSpine(window, body_row, used, geometry.band.x, colours.selection);
            if (commit and kind == .user_message) {
                if (top) paintCap(window, row, 1, geometry.band, can_colour, base, colours);
                if (tile_rows != 0) paintCap(window, band_row, tile_rows, geometry.band, can_colour, base, colours);
                if (lower_cap) paintCap(window, body_row + @as(i17, @intCast(used)), 1, geometry.band, can_colour, base, colours);
            }
            return used + @as(u16, @intFromBool(top)) + tile_rows + @as(u16, @intFromBool(lower_cap));
        }

        fn lineBox(self: *const Self, width: u16, offset: usize, kind: Line) Box {
            return box(width, if (kind == .user_message) self.messageCells(offset) else null);
        }

        /// Paints `rows` rows of a sent message's bubble ground from `row`, clipped to the window.
        fn paintCap(window: vaxis.Window, row: i17, rows: u16, band: Span, colour: bool, base: vaxis.Style, colours: Colours) void {
            const from_row: i32 = @max(row, 0);
            const to_row: i32 = @min(@as(i32, row) + rows, window.height);
            if (to_row <= from_row) return;
            var style = base;
            if (colour) style.bg = colours.user_band else style.reverse = true;
            window.child(.{ .x_off = band.x, .y_off = @intCast(from_row), .width = band.width, .height = @intCast(to_row - from_row) }).fill(.{ .style = style });
        }

        /// The open tool line's colour runs down the first cell beside its Input and Output, so the parts read as the tool's own.
        /// Only the background changes: a mark hung in that cell (`┄`) keeps its glyph.
        fn paintSpine(window: vaxis.Window, row: i17, rows: u16, column: u16, colour: vaxis.Color) void {
            var at: i32 = @max(row, 0);
            while (at < @min(@as(i32, row) + rows, window.height)) : (at += 1) {
                var cell = window.readCell(column, @intCast(at)) orelse continue;
                cell.style.bg = colour;
                window.writeCell(column, @intCast(at), cell);
            }
        }

        fn printBody(self: *const Self, window: vaxis.Window, row: i17, offset: usize, commit: bool, colour: bool, base: vaxis.Style, colours: Colours, geometry: Box, suffix: []const u8) u16 {
            const end = self.lineEnd(offset);
            const mark = self.lineMarker(offset);
            const content_start = if (mark) |value| value.end else offset;
            const kind = self.lineKind(offset, mark);
            const output = kind == .output;
            const plain = kind.style(colour, base, colours);
            if (commit and kind.paintsBand(colour)) {
                const used = self.printBody(window, row, offset, false, colour, base, colours, geometry, suffix);
                const first_row: i32 = @max(row, 0);
                const last_row: i32 = @min(@as(i32, row) + used, window.height);
                if (last_row > first_row) window.child(.{ .x_off = geometry.band.x, .y_off = @intCast(first_row), .width = geometry.band.width, .height = @intCast(last_row - first_row) }).fill(.{ .style = plain });
            }
            if (kind == .code) {
                const line = window.child(.{ .x_off = geometry.text.x, .y_off = row, .width = geometry.text.width });
                var leading: usize = offset;
                while (leading < end and (self.bytes[leading] == ' ' or self.bytes[leading] == '\t')) leading += 1;
                const indent = @min(display_text.width(self.bytes[offset..leading], .{ .viewport = self.width_method }), line.width -| 1);
                if (commit) _ = self.printRange(line.child(.{ .width = indent, .height = 1 }), offset, leading, .word, false, true, colour, plain, colours, "");
                return rowsUsed(self.printRange(line.child(.{ .x_off = indent }), leading, end, .word, false, commit, colour, plain, colours, ""));
            }
            var single = styled and end != offset;
            var note: ?struct { start: usize, end: usize } = null;
            if (styled) for (self.styles[offset..end], offset..) |value, index| {
                if (!isSidenote(value)) {
                    if (value & (user_bit | summary_bit) != user_bit | summary_bit) single = false;
                    continue;
                }
                if (note == null) note = .{ .start = index, .end = index + 1 } else if (note.?.end == index) note.?.end += 1;
            };
            if (output) single = true;
            const shown = if (note) |range| (if (range.end == end) range.start else end) else end;
            const body = window.child(.{ .x_off = geometry.text.x, .width = geometry.text.width });
            if (single) {
                if (commit) {
                    const line = body.child(.{ .y_off = row, .height = 1 });
                    self.printTruncated(line, offset, shown, colour, plain, colours);
                }
                return 1;
            }
            const split = self.hanging(content_start, end, body.width);
            if (commit) _ = self.printRange(body.child(.{ .y_off = row, .height = 1 }), content_start, content_start + split.bytes, .none, false, true, colour, plain, colours, "");
            const rows = rowsUsed(self.printRange(body.child(.{ .x_off = split.cells, .y_off = row }), content_start + split.bytes, end, .word, false, commit, colour, plain, colours, suffix));
            if (commit and self.quotes and split.quoted) for (1..rows) |index| {
                const quote_mark = body.child(.{ .x_off = split.mark_column, .y_off = row + @as(i17, @intCast(index)), .width = 1, .height = 1 });
                _ = quote_mark.printSegment(.{ .text = "┆", .style = self.segmentStyle(split.mark, colour, plain, colours) }, .{ .wrap = .none });
            };
            return rows;
        }

        const Hang = struct { bytes: usize, cells: u16, quoted: bool = false, mark: usize = 0, mark_column: u16 = 0 };

        fn hanging(self: *const Self, from: usize, end: usize, width: u16) Hang {
            var bytes: usize = 0;
            while (from + bytes < end and self.bytes[from + bytes] == ' ') bytes += 1;
            var cells: usize = bytes;
            var hang: Hang = .{ .bytes = 0, .cells = 0 };
            if (styled) {
                const start = from + bytes;
                var stop = start;
                while (stop < end and self.styles[stop] & leader_bit != 0) stop += 1;
                if (stop > start and stop < end and self.bytes[stop] == ' ') {
                    const glyph = display_text.width(self.bytes[start..stop], .{ .viewport = self.width_method });
                    hang = .{ .bytes = stop + 1 - from, .cells = 0, .quoted = self.styles[start] & quoted_bit != 0, .mark = start, .mark_column = @intCast(@min(cells, std.math.maxInt(u16))) };
                    cells += glyph + 1;
                    bytes = hang.bytes;
                }
            }
            if (cells * 2 > width) return .{ .bytes = 0, .cells = 0 };
            hang.bytes = bytes;
            hang.cells = @intCast(cells);
            return hang;
        }

        fn printTruncated(self: *const Self, line: vaxis.Window, from: usize, end: usize, colour: bool, plain: vaxis.Style, colours: Colours) void {
            const text_bytes = self.bytes[from..end];
            if (self.shownCells(from, end) <= line.width) {
                _ = self.printRange(line, from, end, .none, false, true, colour, plain, colours, "");
            } else if (line.width != 0) {
                var clusters = unicode.graphemeIterator(text_bytes);
                var used: u16 = 0;
                var cut = from;
                while (clusters.next()) |cluster| {
                    const width = if (self.hidden(from + cluster.start)) 0 else gwidth.gwidth(cluster.bytes(text_bytes), self.width_method);
                    if (used + width > line.width - 1) break;
                    used += width;
                    cut = from + cluster.start + cluster.len;
                }
                _ = self.printRange(line, from, cut, .none, false, true, colour, plain, colours, "");
                _ = line.child(.{ .x_off = used, .width = 1 }).print(&.{.{ .text = "…", .style = self.segmentStyle(from, colour, plain, colours) }}, .{ .wrap = .none });
            }
        }

        fn printRange(self: *const Self, window: vaxis.Window, from: usize, end: usize, wrap: @FieldType(vaxis.PrintOptions, "wrap"), notes: bool, commit: bool, colour: bool, plain: vaxis.Style, colours: Colours, suffix: []const u8) vaxis.Window.PrintResult {
            var segments: [32]vaxis.Segment = undefined;
            var count: usize = 0;
            var result: vaxis.Window.PrintResult = .{ .row = 0, .col = 0, .overflow = false };
            var start = from;
            while (start < end) {
                var stop = end;
                if (styled) {
                    stop = start + 1;
                    const presentation = ~(body_bit | user_start_bit | user_end_bit | leader_bit | quoted_bit | tiles_bit);
                    while (stop < end and (self.styles[stop] & presentation) == (self.styles[start] & presentation)) stop += 1;
                }
                const shown = !styled or (isSidenote(self.styles[start]) == notes and foregroundIndex(self.styles[start]) != address_index);
                if (shown) {
                    segments[count] = .{ .text = self.bytes[start..stop], .style = self.segmentStyle(start, colour, plain, colours), .link = self.cellLink(start) };
                    count += 1;
                }
                start = stop;
                if (count == segments.len) {
                    result = window.print(segments[0..count], .{ .wrap = wrap, .row_offset = result.row, .col_offset = result.col, .commit = commit });
                    count = 0;
                    if (result.overflow) return result;
                }
            }
            if (suffix.len != 0) {
                segments[count] = .{ .text = suffix, .style = plain };
                count += 1;
            }
            if (count != 0) result = window.print(segments[0..count], .{ .wrap = wrap, .row_offset = result.row, .col_offset = result.col, .commit = commit });
            return result;
        }

        fn segmentStyle(self: *const Self, position: usize, colour: bool, plain: vaxis.Style, colours: Colours) vaxis.Style {
            if (!styled) return plain;
            const value = cellStyle(self.styles[position], colour);
            return .{
                .bold = value.bold,
                .italic = value.italic,
                .ul_style = if (value.underline) .single else .off,
                .fg = if (value.foreground) |role| switch (role) {
                    .attention => colours.attention,
                    .quiet => colours.quiet,
                    .failure => colours.failure,
                    .user => colours.user,
                } else if (value.quiet) colours.quiet else plain.fg,
                .bg = plain.bg,
                .reverse = plain.reverse,
                .dim = plain.dim,
            };
        }

        pub fn selectionLine(self: *const Self, layout: Layout, position: Position) usize {
            if (!styled or position.offset >= self.length) return position.offset;
            const end = self.lineEnd(position.offset);
            const after = end + @intFromBool(end < self.length);
            var lower = false;
            for (self.styles[position.offset..after]) |value| lower = lower or value & user_end_bit != 0;
            if (after == self.length and self.style & user_message_bit != 0) lower = true;
            return if (lower and position.row + 1 == self.lineRows(layout, position.offset)) end else position.offset;
        }

        /// What the line at `offset` says: a sent message's line, an answer's body line, or neither.
        pub fn saidAt(self: *const Self, offset: usize) ?Said {
            if (!styled or offset >= self.length) return null;
            if (self.lineKind(offset, self.lineMarker(offset)) == .user_message) return .sent;
            return if (self.lineMarker(offset) == null and self.lineHas(offset, body_bit)) .answer else null;
        }

        /// The first run of concealed sidenote text in `from..to`, such as a sent message's time.
        pub fn sidenote(self: *const Self, from: usize, to: usize) ?[]const u8 {
            if (!styled) return null;
            const end = @min(to, self.text().len);
            var start = from;
            while (start < end and !isSidenote(self.styles[start])) start += 1;
            var stop = start;
            while (stop < end and isSidenote(self.styles[stop])) stop += 1;
            return if (stop > start) self.bytes[start..stop] else null;
        }

        /// Whether the line at `offset` opens a band of image tiles: a sent message's, or an opened tool output's.
        pub fn tiled(self: *const Self, offset: usize) bool {
            return self.lineHas(offset, tiles_bit);
        }

        /// Where the tile band of the line at `offset` sits in a view `width` wide: `top` rows below the line's first row, and
        /// the columns of its tiles. A sent message's band follows its top cap, inside the bubble; an output's band opens the output.
        pub fn tileBand(self: *const Self, offset: usize, width: u16) ?TileBand {
            if (!self.tiled(offset)) return null;
            if (self.lineKind(offset, self.lineMarker(offset)) == .user_message) return .{
                .top = @intFromBool(self.lineHas(offset, user_start_bit)),
                .text = box(width, bubble_text_width).text,
            };
            return .{ .top = 0, .text = box(width, null).text };
        }

        pub fn lineRows(self: *const Self, layout: Layout, offset: usize) u16 {
            return self.lineRowsWithSuffix(layout, offset, "");
        }

        pub fn lineRowsWithSuffix(self: *const Self, layout: Layout, offset: usize, suffix: []const u8) u16 {
            if (@import("builtin").is_test) measured_lines += 1;
            var screen: vaxis.Screen = undefined;
            return self.printLineWithSuffix(layout.measuring(&screen), 0, offset, false, false, .{}, .{}, suffix);
        }

        pub fn draw(self: *const Self, window: vaxis.Window, from: Position, commit: bool, colour: bool, plain: vaxis.Style, colours: Colours) struct { rows: usize, next: Position } {
            if (self.text().len == 0) return .{ .rows = 0, .next = .end };
            var row: i32 = -@as(i32, from.row);
            var line: ?usize = from.offset;
            while (line) |offset| : (line = self.nextLine(offset)) {
                if (row >= window.height) return .{ .rows = window.height, .next = .{ .offset = offset } };
                const used = self.printLine(window, @intCast(row), offset, commit, colour, plain, colours);
                if (row + used > window.height) return .{ .rows = window.height, .next = .{ .offset = offset, .row = @intCast(window.height - row) } };
                row += used;
            }
            return .{ .rows = @intCast(row), .next = .end };
        }

        pub fn rowsFrom(self: *const Self, layout: Layout, from: Position) Rows {
            return .{ .document = self, .layout = layout, .position = if (self.text().len == 0) null else self.clamp(layout, from) };
        }

        pub const Rows = struct {
            document: *const Self,
            layout: Layout,
            position: ?Position,
            used: ?u16 = null,

            pub fn next(self: *Rows) ?Position {
                const position = self.position orelse return null;
                const used = self.used orelse self.document.lineRows(self.layout, position.offset);
                self.used = used;
                if (position.row + 1 < used) {
                    self.position.?.row += 1;
                } else {
                    self.position = if (self.document.nextLine(position.offset)) |offset| .{ .offset = offset } else null;
                    self.used = null;
                }
                return position;
            }
        };

        pub fn measure(self: *const Self, layout: Layout, from: Position, height: u16) struct { rows: usize, next: Position } {
            var screen: vaxis.Screen = undefined;
            var window = layout.measuring(&screen);
            window.height = height;
            const result = self.draw(window, from, false, false, .{}, .{});
            return .{ .rows = result.rows, .next = result.next };
        }

        pub fn clamp(self: *const Self, layout: Layout, position: Position) Position {
            if (position.offset >= self.text().len) return self.lastRow(layout);
            return .{ .offset = position.offset, .row = @min(position.row, self.lineRows(layout, position.offset) - 1) };
        }

        fn lastRow(self: *const Self, layout: Layout) Position {
            const bytes = self.text();
            if (bytes.len == 0) return .{};
            const last = self.previousLine(if (bytes[bytes.len - 1] == '\n') bytes.len else bytes.len + 1) orelse 0;
            return .{ .offset = last, .row = self.lineRows(layout, last) - 1 };
        }

        pub fn down(self: *const Self, layout: Layout, from: Position, moves: usize) Position {
            var position = self.clamp(layout, from);
            var remaining = moves;
            while (remaining != 0) {
                const used = self.lineRows(layout, position.offset);
                if (remaining < used - position.row) {
                    position.row += @intCast(remaining);
                    break;
                }
                remaining -= used - position.row;
                position = .{ .offset = self.nextLine(position.offset) orelse return .{ .offset = position.offset, .row = used - 1 } };
            }
            return position;
        }

        pub fn up(self: *const Self, layout: Layout, from: Position, moves: usize) Position {
            var position = self.clamp(layout, from);
            var remaining = moves;
            while (remaining > position.row) {
                remaining -= position.row + 1;
                const previous = self.previousLine(position.offset) orelse return .{ .offset = position.offset };
                position = .{ .offset = previous, .row = self.lineRows(layout, previous) - 1 };
            }
            position.row -= @intCast(remaining);
            return position;
        }

        pub fn bottom(self: *const Self, layout: Layout, height: usize) Position {
            return self.up(layout, self.lastRow(layout), height -| 1);
        }

        pub fn first(self: *const Self, layout: Layout, height: usize) Position {
            const last = self.bottom(layout, height);
            return if (self.top) |top| self.clamp(layout, top).min(last) else last;
        }

        pub fn browse(self: *Self, layout: Layout, down_: bool, rows_: usize, height: usize, first_unseen: ?Position) void {
            const current = self.first(layout, height);
            if (!down_) {
                self.top = self.up(layout, current, rows_);
                return;
            }
            const moved = self.down(layout, current, rows_).min(self.bottom(layout, height));
            self.top = if (first_unseen) |unseen| moved.min(unseen) else moved;
        }

        pub fn atTop(self: *const Self, layout: Layout, height: usize) bool {
            return self.first(layout, height).order(.{}) == .eq;
        }

        pub fn atBottom(self: *const Self, layout: Layout, height: usize) bool {
            return self.first(layout, height).order(self.bottom(layout, height)) != .lt;
        }

        pub fn collapsed(self: *const Self, from: usize, to: usize) Summaries {
            comptime std.debug.assert(styled);
            const run = user_bit | summary_bit;
            const bytes = self.text();
            var result: Summaries = .{};
            var index = from;
            const end = @min(to, bytes.len);
            while (std.mem.indexOfPos(u8, bytes[0..end], index, "┄")) |found| : (index = found + 1) {
                if (self.styles[found] & run != run) continue;
                if (found != 0 and self.styles[found - 1] & run == run) continue;
                result.count += 1;
                result.last = found;
            }
            return result;
        }

        pub fn summaryAt(self: *const Self, offset: usize) ?usize {
            if (offset >= self.text().len) return null;
            const found = self.collapsed(offset, self.lineEnd(offset)).last orelse return null;
            return self.collapsed(found + 1, self.text().len).count;
        }

        pub fn discardFront(self: *Self, position: u64) void {
            if (position <= self.origin) return;
            const count: usize = @intCast(@min(position - self.origin, self.length));
            std.mem.copyForwards(u8, &self.bytes, self.bytes[count..self.length]);
            if (styled) std.mem.copyForwards(RetainedStyle, &self.styles, self.styles[count..self.length]);
            self.length -= count;
            self.origin += count;
            self.top = null;
        }

        /// Sets the width method the text is escaped under. The text is then owed an escape pass, which the next prepare runs.
        pub fn setWidthMethod(self: *Self, method: gwidth.Method) void {
            self.width_method = method;
        }

        /// Adopts a width method for text that its sources already escaped under it, so the text stays valid without a pass.
        pub fn adoptWidthMethod(self: *Self, method: gwidth.Method) void {
            std.debug.assert(!self.escapeOwed());
            self.width_method = method;
            self.settle();
        }

        /// Retains the resident bytes [start, end), moved to the front. The text was escaped before, and a cut that keeps whole
        /// clusters leaves it escaped, so the mark is recorded without a pass.
        pub fn retain(self: *Self, start: usize, end: usize) void {
            std.debug.assert(!self.escapeOwed());
            std.debug.assert(start <= end and end <= self.length);
            std.mem.copyForwards(u8, &self.bytes, self.bytes[start..end]);
            if (styled) std.mem.copyForwards(RetainedStyle, &self.styles, self.styles[start..end]);
            self.length = end - start;
            self.settle();
        }

        /// Replaces the resident span [start, end) with `added` bytes. The tail moves, then `fill` writes the opened gap with
        /// text its source already escaped, so the mark is recorded without a pass.
        pub fn splice(self: *Self, start: usize, end: usize, added: usize, context: anytype, comptime fill: fn (@TypeOf(context), []u8, []RetainedStyle) void) void {
            comptime std.debug.assert(styled);
            std.debug.assert(!self.escapeOwed());
            std.debug.assert(start <= end and end <= self.length);
            const new_end = start + added;
            const tail = self.length - end;
            const length = new_end + tail;
            std.debug.assert(length <= limit);
            if (new_end > end) {
                std.mem.copyBackwards(u8, self.bytes[new_end..][0..tail], self.bytes[end..][0..tail]);
                std.mem.copyBackwards(RetainedStyle, self.styles[new_end..][0..tail], self.styles[end..][0..tail]);
            } else {
                std.mem.copyForwards(u8, self.bytes[new_end..][0..tail], self.bytes[end..][0..tail]);
                std.mem.copyForwards(RetainedStyle, self.styles[new_end..][0..tail], self.styles[end..][0..tail]);
            }
            self.length = length;
            fill(context, self.bytes[start..new_end], self.styles[start..new_end]);
            self.settle();
        }

        pub fn prepend(self: *Self, older: anytype, layout: Layout, height: usize) !bool {
            std.debug.assert(older.control_length == 0 and older.length <= limit);
            try self.prepare();
            const anchor = self.first(layout, height);
            var keep = self.text().len;
            if (older.length + keep > limit) {
                keep = limit - older.length;
                keep = if (std.mem.lastIndexOfScalar(u8, self.bytes[0..keep], '\n')) |line| line + 1 else 0;
            }
            const trimmed = keep != self.text().len or self.control_length != 0;
            std.mem.copyBackwards(u8, self.bytes[older.length..][0..keep], self.bytes[0..keep]);
            @memcpy(self.bytes[0..older.length], older.bytes[0..older.length]);
            if (styled) {
                std.mem.copyBackwards(RetainedStyle, self.styles[older.length..][0..keep], self.styles[0..keep]);
                @memcpy(self.styles[0..older.length], older.styles[0..older.length]);
            }
            self.length = older.length + keep;
            if (trimmed) self.dropPartialControl();
            self.origin = older.origin;
            self.escaped = null;
            try self.prepare();
            self.top = .{ .offset = anchor.offset + older.length, .row = anchor.row };
            return trimmed;
        }

        pub fn copyLine(self: *Self, source: anytype, start: usize, end: usize, tail: []const []const u8) void {
            self.length = 0;
            self.place(source, start, end);
            self.placePlain(tail);
            self.placePlain(&.{"\n"});
            self.seal(source.width_method);
        }

        /// Keeps the activity marker and an open heading's output marker so the copy retains its selection band.
        /// Returns the start of the copied text after the gutter.
        pub fn copyActivity(self: *Self, source: anytype, offset: usize, gutter: []const u8, tail: []const []const u8) usize {
            const start = source.activityTextStart(offset) orelse offset;
            self.length = 0;
            self.place(source, offset, start);
            self.placePlain(&.{gutter});
            const at = self.length;
            self.place(source, start, source.lineEnd(offset));
            if (styled) {
                if (std.mem.indexOfNone(u8, gutter, " ")) |column| {
                    // The chevron and status glyph share a hanging indent.
                    const glyph = at - gutter.len + column;
                    const joined = at < self.length and self.styles[at] & leader_bit != 0;
                    for (self.styles[glyph .. at - @intFromBool(!joined)]) |*style| style.* |= leader_bit;
                }
            }
            self.placePlain(tail);
            self.placePlain(&.{"\n"});
            if (source.toolIsOpen(offset)) {
                const next = source.nextLine(offset).?;
                self.place(source, next, source.lineMarker(next).?.end);
                self.placePlain(&.{"\n"});
            }
            self.seal(source.width_method);
            return at;
        }

        fn place(self: *Self, source: anytype, start: usize, end: usize) void {
            std.debug.assert(!source.escapeOwed());
            const count = end - start;
            std.debug.assert(self.length + count <= limit);
            @memcpy(self.bytes[self.length..][0..count], source.bytes[start..end]);
            if (styled) @memcpy(self.styles[self.length..][0..count], source.styles[start..end]);
            self.length += count;
        }

        fn placePlain(self: *Self, pieces: []const []const u8) void {
            for (pieces) |piece| {
                std.debug.assert(self.length + piece.len <= limit);
                @memcpy(self.bytes[self.length..][0..piece.len], piece);
                if (styled) @memset(self.styles[self.length..][0..piece.len], 0);
                self.length += piece.len;
            }
        }

        fn seal(self: *Self, width_method: gwidth.Method) void {
            self.width_method = width_method;
            self.settle();
        }

        /// Cells in start..end that are drawn: hidden address bytes count nothing.
        pub fn cellsBetween(self: *const Self, start: usize, end: usize) usize {
            const text_bytes = self.bytes[start..end];
            var cells: usize = 0;
            var clusters = unicode.graphemeIterator(text_bytes);
            while (clusters.next()) |cluster| {
                if (!self.hidden(start + cluster.start)) cells += gwidth.gwidth(cluster.bytes(text_bytes), self.width_method);
            }
            return cells;
        }
    };
}

const TestScreen = struct {
    screen: vaxis.Screen,
    cells: [140 * 20]vaxis.Cell = @splat(.{}),

    fn window(self: *TestScreen, width: u16, height: u16) vaxis.Window {
        @memset(&self.cells, .{});
        self.screen = .{ .width = width, .height = height, .width_method = .unicode, .buf = self.cells[0 .. @as(usize, width) * height] };
        return .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = height, .screen = &self.screen };
    }

    fn row(self: *TestScreen, index: u16, storage: []u8) []const u8 {
        var length: usize = 0;
        var column: u16 = 0;
        while (column < self.screen.width) {
            const cell = self.screen.readCell(column, index).?;
            @memcpy(storage[length..][0..cell.char.grapheme.len], cell.char.grapheme);
            length += cell.char.grapheme.len;
            column += @max(1, cell.char.width);
        }
        return std.mem.trimEnd(u8, storage[0..length], " ");
    }
};

fn lead(comptime glyph: []const u8) []const u8 {
    return TerminalText.leader_on ++ glyph ++ TerminalText.leader_off;
}

fn lead_quoted(comptime glyph: []const u8) []const u8 {
    return TerminalText.quoted_leader_on ++ glyph ++ TerminalText.leader_off;
}

test "a text cut at any line end and resumed with Resume's escapes styles its rest as the whole text does" {
    const T = TerminalText;
    const stream = T.user_message_on ++ T.body_on ++ "sent \x1b[1mbold\nstill bold\x1b[0m plain\n" ++ T.body_off ++ T.user_message_off ++
        T.body_on ++ T.leader_on ++ "\x1b[33mlead\nnext\x1b[39m\n" ++ T.leader_off ++ T.quoted_leader_on ++ "\x1b[2mquiet\n\x1b[8mnote\n" ++
        T.link_open ++ "https://x" ++ T.link_end ++ "link" ++ T.link_close ++ "\n" ++ T.full_width_on ++ "\x1b[40mcode\n\x1b[3m\x1b[4mlast\n";
    var whole: Sized(1024, true) = .{};
    try whole.append(stream);
    var tracker: Resume = .{};
    var cuts: usize = 0;
    for (stream, 0..) |byte, at| {
        tracker.feed(stream[at .. at + 1]);
        if (byte != '\n' or !tracker.atBoundary()) continue;
        var buffer: [Resume.escapes_capacity]u8 = undefined;
        var cut: Sized(1024, true) = .{};
        try cut.append(tracker.escapes(&buffer));
        try cut.append(stream[at + 1 ..]);
        cuts += 1;
        const rest = cut.text();
        const tail = whole.text()[whole.text().len - rest.len ..];
        try std.testing.expectEqualStrings(tail, rest);
        for (cut.styles[0..rest.len], whole.styles[whole.text().len - rest.len ..][0..rest.len]) |got, want|
            try std.testing.expectEqual(want & ~user_start_bit, got);
    }
    try std.testing.expectEqual(9, cuts);
}

test "an Action's wrapped description, command and stdin rows carry a wrap mark, so none passes for a field or a new line" {
    const pad: [30]u8 = @splat(' ');
    const text = comptime lead_quoted("?") ++ " Probe" ++ pad ++ "$ rm -rf x\n  " ++ lead_quoted("$") ++ " echo a" ++ pad ++ "Time limit: 1 min\n  " ++ lead_quoted("│") ++ " x" ++ pad ++ "stdin:\n  Time limit: 5 s\n";
    for ([_]bool{ false, true }) |quotes| {
        errdefer std.debug.print("quotes={}\n", .{quotes});
        var view: Sized(256, true) = .{ .quotes = quotes };
        try view.append(text);
        try view.prepare();
        const command = std.mem.indexOf(u8, view.bytes[0..view.length], "\n  $").? + 1;
        var test_screen: TestScreen = undefined;
        for ([_]Position{ .{}, .{ .offset = command, .row = 1 } }) |from| {
            const drawn = view.draw(test_screen.window(24, 20), from, true, false, .{}, .{});
            var storage: [128]u8 = undefined;
            var spoofs: usize = 0;
            for (0..drawn.rows) |index| {
                const row = test_screen.row(@intCast(index), &storage);
                if (std.mem.indexOf(u8, row, "Time limit: 1 min") == null and std.mem.indexOf(u8, row, "stdin:") == null) continue;
                spoofs += 1;
                try std.testing.expect(std.mem.startsWith(u8, row, if (quotes) "  ┆ " else "    "));
            }
            try std.testing.expectEqual(@as(usize, 2), spoofs);
            if (from.offset == 0) try std.testing.expectEqualStrings(if (quotes) "┆ $ rm -rf x" else "  $ rm -rf x", test_screen.row(1, &storage));
            var field = false;
            for (0..drawn.rows) |index| field = field or std.mem.eql(u8, test_screen.row(@intCast(index), &storage), "  Time limit: 5 s");
            try std.testing.expect(field);
        }
    }
}

test "APPROVAL-2 wrapped permission headings mark continuation rows in both scripts" {
    const approval = state_marks.marks.get(.needs_you);
    for ([_][]const u8{ approval.unicode, approval.ascii }) |glyph| {
        for ([_]bool{ false, true }) |quotes| {
            var text: [160]u8 = undefined;
            const line = try std.fmt.bufPrint(&text, TerminalText.quoted_leader_on ++ "{s}" ++ TerminalText.leader_off ++ " Approval description continues on another row\n", .{glyph});
            var view: Sized(256, true) = .{ .quotes = quotes };
            try view.append(line);
            try view.prepare();
            var screen: TestScreen = undefined;
            const drawn = view.draw(screen.window(20, 10), .{}, true, false, .{}, .{});
            try std.testing.expect(drawn.rows > 1);
            var storage: [128]u8 = undefined;
            try std.testing.expect(std.mem.startsWith(u8, screen.row(0, &storage), glyph));
            for (1..drawn.rows) |row| {
                try std.testing.expect(std.mem.startsWith(u8, screen.row(@intCast(row), &storage), if (quotes) "┆ " else "  "));
            }
        }
    }
}

test "SUI-173 only a row's tagged leader hangs and quotes its wrapped lines, whatever glyph the prose starts with" {
    var glyphs: [state_marks.marks.values.len * 2 + 4][]const u8 = undefined;
    var count: usize = 0;
    for (state_marks.marks.values) |mark| {
        if (mark.unicode[0] == ' ') continue;
        for ([_][]const u8{ mark.unicode, mark.ascii }) |glyph| {
            glyphs[count] = glyph;
            count += 1;
        }
    }
    for ([_][]const u8{ "$", "│", "›", "-" }) |glyph| {
        glyphs[count] = glyph;
        count += 1;
    }
    for (glyphs[0..count]) |glyph| for ([_]bool{ false, true }) |tagged| for ([_]bool{ false, true }) |quoted| {
        errdefer std.debug.print("glyph={s} tagged={} quoted={}\n", .{ glyph, tagged, quoted });
        var view: Sized(256, true) = .{ .quotes = true };
        var text: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&text, "{s}{s}{s} one two three four five\n", .{
            if (!tagged) "" else if (quoted) TerminalText.quoted_leader_on else TerminalText.leader_on,
            glyph,
            if (tagged) TerminalText.leader_off else "",
        });
        try view.append(line);
        try view.prepare();
        var screen: TestScreen = undefined;
        const drawn = view.draw(screen.window(16, 8), .{}, true, false, .{}, .{});
        try std.testing.expect(drawn.rows > 1);
        var storage: [128]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, screen.row(0, &storage), glyph));
        for (1..drawn.rows) |row| {
            const shown = screen.row(@intCast(row), &storage);
            if (!tagged) {
                try std.testing.expect(shown.len != 0 and shown[0] != ' ' and !std.mem.startsWith(u8, shown, "┆"));
            } else try std.testing.expect(std.mem.startsWith(u8, shown, if (quoted) "┆ " else "  "));
        }
    };
}

test "a copied activity hangs wrapped rows under its text, with or without a chevron or status glyph" {
    inline for (.{ "  › ", "  > ", "  ▾ ", "  v ", "    " }) |marker| inline for (.{ false, true }) |leader| {
        // The heading's text is the leader's glyph and space (when it has one) then the words.
        const source_heading = if (leader) comptime lead("✓") ++ " alpha bravo charlie delta echo" else "alpha bravo charlie delta echo";
        const plain = if (leader) "✓ alpha bravo charlie delta echo" else "alpha bravo charlie delta echo";
        const indent = if (leader) "      " else "    ";
        const head = if (leader) "✓ " else "";
        const cases = [_]struct { width: u16, rows: []const []const u8 }{
            .{ .width = 40, .rows = &.{marker ++ head ++ "alpha bravo charlie delta echo"} },
            .{ .width = 28, .rows = &.{ marker ++ head ++ "alpha bravo charlie", indent ++ "delta echo" } },
            .{ .width = 20, .rows = &.{ marker ++ head ++ "alpha bravo", indent ++ "charlie delta", indent ++ "echo" } },
        };
        for (cases) |case| {
            errdefer std.debug.print("marker={s} leader={} width={}\n", .{ marker, leader, case.width });
            var source: Sized(256, true) = .{};
            const source_marker = if (comptime std.mem.eql(u8, marker, "    ")) tool_fold.row_marker else tool_fold.heading_marker;
            try source.append(source_marker ++ source_heading ++ "\n");
            try source.prepare();
            var copy: Sized(256, true) = .{};
            const at = copy.copyActivity(&source, 0, marker, &.{});
            // The copied span starts right after the given marker (behind the source's own marker bytes) and covers exactly the heading's text, then the line's newline.
            try std.testing.expectEqualStrings(marker, copy.text()[at - marker.len .. at]);
            try std.testing.expectEqualStrings(plain ++ "\n", copy.text()[at..]);
            var screen: TestScreen = undefined;
            const drawn = copy.draw(screen.window(case.width, 6), .{}, true, false, .{}, .{});
            try std.testing.expectEqual(case.rows.len, drawn.rows);
            var storage: [128]u8 = undefined;
            for (case.rows, 0..) |want, row| try std.testing.expectEqualStrings(want, screen.row(@intCast(row), &storage));
        }
    };
}

test "vaxis wraps reading text at words with hanging indentation" {
    var view: Sized(256, true) = .{};
    try view.append(comptime "  The plain rui command isn't on PATH\n0123456789abcdef next\n" ++ lead("›") ++ " a longword\n  supercalifragilistic x\n" ++ lead("◝") ++ " one two three four\n中中中中中中中中Z\n  " ++ lead("│") ++ " alpha beta gamma");
    try view.prepare();
    const layout: Layout = .{ .width = 16, .method = .unicode };
    var test_screen: TestScreen = undefined;
    const drawn = view.draw(test_screen.window(16, 14), .{}, true, false, .{}, .{});
    const expected = [_][]const u8{
        "  The plain rui",  "  command isn't", "  on PATH",
        "0123456789abcdef", "next",
        "› a longword",
        "  supercalifragi", "  listic x",
        "◝ one two three",
        "  four",
        "中中中中中中中中",
        "Z",
        "  │ alpha beta",
        "    gamma",
    };
    try std.testing.expectEqual(@as(usize, 14), drawn.rows);
    try std.testing.expectEqual(Position.end, drawn.next);
    var storage: [64]u8 = undefined;
    for (expected, 0..) |text, index| try std.testing.expectEqualStrings(text, test_screen.row(@intCast(index), &storage));
    try std.testing.expectEqual(@as(usize, 14), view.measure(layout, .{}, 99).rows);
    var styled: Sized(64, true) = .{};
    try styled.append("ab \x1b[4mcd\x1b[0m.");
    _ = styled.draw(test_screen.window(5, 2), .{}, true, false, .{}, .{});
    try std.testing.expectEqualStrings("cd.", test_screen.row(1, &storage));
    var wide: Sized(64, false) = .{};
    try wide.append("abc中");
    try std.testing.expectEqual(@as(u16, 2), wide.lineRows(.{ .width = 4, .method = .unicode }, 0));
}

test "a clipped final wrapped line leaves an unread row in plain and styled documents" {
    inline for (.{ false, true }) |styled| {
        var document: Sized(128, styled) = .{};
        try document.append(if (styled) "first\nsecond \x1b[1mthird\x1b[0m fourth" else "first\nsecond third fourth");
        var screen: TestScreen = undefined;
        for ([_]Position{ .{ .offset = 6 }, .{ .offset = 6, .row = 1 }, .{ .offset = 6, .row = 2 }, .end }, 1..) |expected, height| {
            const drawn = document.draw(screen.window(8, @intCast(height)), .{}, true, true, .{}, .{});
            try std.testing.expectEqual(expected, drawn.next);
        }
        const resumed = document.draw(screen.window(8, 1), .{ .offset = 6, .row = 1 }, true, true, .{}, .{});
        try std.testing.expectEqual(Position{ .offset = 6, .row = 2 }, resumed.next);
    }
}

test "positions move by laid-out rows and never skip the first unseen row" {
    var view: Sized(256, false) = .{};
    try view.append("one two three four five six\nseven\neight\n");
    const layout: Layout = .{ .width = 10, .method = .unicode };
    try std.testing.expectEqual(@as(u16, 3), view.lineRows(layout, 0));
    try std.testing.expectEqual(Position{ .offset = 0, .row = 2 }, view.bottom(layout, 3));
    try std.testing.expectEqual(Position{ .offset = 28, .row = 0 }, view.down(layout, .{}, 3));
    try std.testing.expectEqual(Position{ .offset = 34, .row = 0 }, view.down(layout, .{}, 99));
    try std.testing.expectEqual(Position{ .offset = 0, .row = 1 }, view.up(layout, .{ .offset = 34 }, 3));
    try std.testing.expectEqual(Position{}, view.up(layout, .{ .offset = 34 }, 99));
    view.top = .{};
    view.browse(layout, true, 9, 2, .{ .offset = 0, .row = 2 });
    try std.testing.expectEqual(Position{ .offset = 0, .row = 2 }, view.first(layout, 2));
    view.browse(layout, true, 9, 2, null);
    try std.testing.expect(view.atBottom(layout, 2));
    try std.testing.expectEqual(Position{ .offset = 28 }, view.first(layout, 2));
    view.browse(layout, false, 9, 2, null);
    try std.testing.expect(view.atTop(layout, 2));
    view.top = .{ .offset = 0, .row = 2 };
    try std.testing.expectEqual(Position{}, view.first(.{ .width = 40, .method = .unicode }, 1));
    var empty: Sized(16, false) = .{};
    try std.testing.expectEqual(@as(usize, 0), empty.measure(layout, .{}, 9).rows);
    try std.testing.expect(empty.atTop(layout, 2) and empty.atBottom(layout, 2));
}

test "viewport retention is finite and split Unicode is not rendered early" {
    const view = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(view);
    view.* = .{};
    try view.append("A\xf0\x9f");
    try std.testing.expectEqualStrings("A", view.text());
    try view.append("\x98\x80Z");
    try std.testing.expectEqualStrings("A😀Z", view.text());
    const chunk = "0123456789\n";
    const block = comptime block: {
        var bytes: [chunk.len * 1000]u8 = undefined;
        for (0..1000) |index| @memcpy(bytes[index * chunk.len ..][0..chunk.len], chunk);
        break :block bytes;
    };
    for (0..30) |_| try view.append(&block);
    try view.prepare();
    try std.testing.expect(view.length <= capacity);
    try std.testing.expect(view.origin != 0);
    try std.testing.expect(std.mem.endsWith(u8, view.text(), chunk));
}

test "trusted renderer styles survive fragmented output retention" {
    const input = "plain \x1b[1mbold\x1b[0m \x1b[3mital\x1b[94mcode\x1b[0m \x1b[94muser\x1b[39m!";
    for (0..input.len + 1) |split| {
        var view: Sized(32, true) = .{};
        try view.append(input[0..split]);
        try view.append(input[split..]);
        try std.testing.expectEqualStrings("plain bold italcode user!", view.text());
        try std.testing.expect(cellStyle(view.styles[6], true).bold);
        try std.testing.expect(!cellStyle(view.styles[10], true).bold);
        const nested = cellStyle(view.styles[15], true);
        try std.testing.expect(nested.italic and !nested.underline and nested.foreground == .user);
        try std.testing.expect(cellStyle(view.styles[20], true).foreground == .user);
        try std.testing.expect(cellStyle(view.styles[20], false).foreground == null);
        try view.append(" extra words that evict the prefix");
        try std.testing.expect(view.origin != 0);
        try std.testing.expectEqualStrings("xtra words that evict the prefix", view.text());
        for (view.styles[0..view.length]) |style_value| try std.testing.expectEqual(CellStyle{}, cellStyle(style_value, true));
    }
    var marked: Sized(32, true) = .{};
    try marked.append("\x1b[94m›\x1b[39m hi");
    var test_screen: TestScreen = undefined;
    const colours: Colours = .{ .user = .{ .rgb = .{ 31, 45, 107 } } };
    _ = marked.draw(test_screen.window(8, 1), .{}, true, true, .{}, colours);
    try std.testing.expectEqual(colours.user, test_screen.screen.readCell(0, 0).?.style.fg);
    try std.testing.expectEqual(vaxis.Color.default, test_screen.screen.readCell(2, 0).?.style.fg);
    for ([_]bool{ false, true }) |colour| {
        _ = marked.draw(test_screen.window(8, 1), .{}, true, colour, .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } }, colours);
        try std.testing.expectEqual(if (colour) colours.user else vaxis.Color{ .index = 255 }, test_screen.screen.readCell(0, 0).?.style.fg);
        try std.testing.expectEqual(vaxis.Color{ .index = 255 }, test_screen.screen.readCell(2, 0).?.style.fg);
        try std.testing.expectEqual(vaxis.Color{ .index = 19 }, test_screen.screen.readCell(0, 0).?.style.bg);
        try std.testing.expectEqual(vaxis.Color{ .index = 19 }, test_screen.screen.readCell(2, 0).?.style.bg);
    }
}

test "every foreground slot draws its supplied role colour or the plain foreground without colour" {
    const palettes = [_]Colours{
        .{
            .user = .{ .rgb = .{ 17, 34, 51 } },
            .quiet = .{ .rgb = .{ 68, 85, 102 } },
            .attention = .{ .rgb = .{ 119, 136, 153 } },
            .failure = .{ .rgb = .{ 170, 187, 204 } },
        },
        .{
            .user = .{ .index = 61 },
            .quiet = .{ .index = 102 },
            .attention = .{ .index = 143 },
            .failure = .{ .index = 184 },
        },
        .{},
    };
    const plain: vaxis.Style = .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } };
    for (palettes) |colours| {
        const codes = [_][]const u8{ "\x1b[94m", "\x1b[90m", "\x1b[33m", "\x1b[91m" };
        const expected = [_]vaxis.Color{ colours.user, colours.quiet, colours.attention, colours.failure };
        for (codes, expected) |code, foreground| for ([_]bool{ true, false }) |colour| {
            for ([_][]const u8{ "", "\x1b[2m", "\x1b[2;8m" }) |prefix| {
                var view: Sized(16, true) = .{};
                try view.append(prefix);
                try view.append(code);
                try view.append("x\x1b[0m.");
                var screen: TestScreen = undefined;
                _ = view.draw(screen.window(4, 1), .{}, true, colour, plain, colours);
                try std.testing.expectEqual(if (colour) foreground else plain.fg, screen.screen.readCell(0, 0).?.style.fg);
                try std.testing.expectEqual(plain.fg, screen.screen.readCell(1, 0).?.style.fg);
                for (0..2) |column| try std.testing.expectEqual(plain.bg, screen.screen.readCell(@intCast(column), 0).?.style.bg);
            }
        };
    }
}

test "user text is upright with colour, and its wrapped rows start at the text edge like any text" {
    var view: Sized(128, true) = .{};
    try view.append("\x1b[2mhi \x1b[39mthere\x1b[0m\n\x1b[2;8m┄ 3 more lines\x1b[0m\nagent \x1b[3mx\x1b[0m");
    const at = struct {
        fn style(v: *const Sized(128, true), needle: []const u8, colour: bool) CellStyle {
            return cellStyle(v.styles[std.mem.indexOf(u8, v.text(), needle).?], colour);
        }
    };
    for ([_][]const u8{ "hi", "there" }) |word| {
        try std.testing.expectEqual(CellStyle{ .quiet = true }, at.style(&view, word, true));
        try std.testing.expectEqual(CellStyle{}, at.style(&view, word, false));
    }
    try std.testing.expectEqual(CellStyle{ .quiet = true }, at.style(&view, "┄", true));
    try std.testing.expectEqual(CellStyle{}, at.style(&view, "┄", false));
    try std.testing.expectEqual(CellStyle{}, at.style(&view, "agent", true));
    try std.testing.expectEqual(CellStyle{ .italic = true }, at.style(&view, "x", false));
    var test_screen: TestScreen = undefined;
    _ = view.draw(test_screen.window(20, 3), .{}, true, true, .{}, .{ .quiet = .{ .index = 59 } });
    const cell = test_screen.screen.readCell(0, 0).?.style;
    try std.testing.expect(!cell.dim and !cell.italic and cell.fg == .index and cell.fg.index == 59);

    const body = "          abc defgh ijk";
    var storage: [64]u8 = undefined;
    for ([_]bool{ true, false }) |colour| {
        for ([_]bool{ true, false }) |user| {
            var line: Sized(64, true) = .{};
            if (user) try line.append("\x1b[2m");
            try line.append(body);
            const drawn = line.draw(test_screen.window(12, 4), .{}, true, colour, .{}, .{});
            try std.testing.expectEqual(@as(usize, 3), drawn.rows);
            // Ten leading cells are too wide to hang at width 12, so wrapped rows start at the text edge.
            for (1..drawn.rows) |row| {
                const text = test_screen.row(@intCast(row), &storage);
                try std.testing.expectEqual(@as(usize, 0), std.mem.indexOfNone(u8, text, " ").?);
            }
        }
    }
    var narrow: Sized(64, true) = .{};
    try narrow.append("\x1b[2m   abc defg\x1b[0m\n   abc defg");
    const tiny: Layout = .{ .width = 3, .method = .unicode };
    try std.testing.expectEqual(narrow.lineRows(tiny, 12), narrow.lineRows(tiny, 0));
}

test "a user line's time is not drawn, and its rows fill the whole view in wide and narrow feeds" {
    const ys: [56]u8 = @splat('y');
    const xs: [60]u8 = @splat('x');
    var view: Sized(256, true) = .{};
    try view.append(TerminalText.leader_on ++ "\x1b[94m›" ++ TerminalText.leader_off ++ "\x1b[39m \x1b[8m14:05\x1b[0m\x1b[2m" ++ ys ++ "\x1b[0m\n" ++ xs);
    var test_screen: TestScreen = undefined;
    var storage: [96]u8 = undefined;
    const Case = struct { width: u16, rows: []const []const u8 };
    for ([_]Case{
        .{ .width = 64, .rows = &.{ "› " ++ ys, &xs } },
        .{ .width = 60, .rows = &.{ "› " ++ ys, &xs } },
        .{ .width = 59, .rows = &.{ "› " ++ ys, xs[0..59], "x" } },
        .{ .width = 46, .rows = &.{ "› " ++ ys[0..44], "  " ++ ys[0..12], xs[0..46], xs[0..14] } },
    }) |case| {
        const drawn = view.draw(test_screen.window(case.width, 4), .{}, true, true, .{}, .{});
        try std.testing.expectEqual(case.rows.len, drawn.rows);
        try std.testing.expectEqual(case.rows.len, view.measure(.{ .width = case.width, .method = .unicode }, .{}, 99).rows);
        for (case.rows, 0..) |text, index| try std.testing.expectEqualStrings(text, test_screen.row(@intCast(index), &storage));
    }
}

test "a peer line keeps one row in the view and draws no time, as a user block's" {
    const line = "← 9f8e7d · Please review…";
    const outbound = "→ 9f8e7d · " ++ @as([40]u8, @splat('x'));
    var view: Sized(256, true) = .{};
    try view.append("\x1b[2;8m" ++ line ++ "\x1b[8m08:00\x1b[0m\n\x1b[2;8m" ++ outbound ++ "\x1b[0m");
    var test_screen: TestScreen = undefined;
    var storage: [256]u8 = undefined;
    const Case = struct { width: u16, rows: [2][]const u8 };
    for ([_]Case{
        .{ .width = 80, .rows = .{ line, outbound } },
        .{ .width = 64, .rows = .{ line, outbound } },
        .{ .width = 60, .rows = .{ line, outbound } },
        .{ .width = 50, .rows = .{ line, "→ 9f8e7d · " ++ @as([38]u8, @splat('x')) ++ "…" } },
        .{ .width = 40, .rows = .{ line, "→ 9f8e7d · " ++ @as([28]u8, @splat('x')) ++ "…" } },
    }) |case| {
        const drawn = view.draw(test_screen.window(case.width, 2), .{}, true, false, .{}, .{});
        try std.testing.expectEqual(@as(u16, 2), drawn.rows);
        try std.testing.expectEqual(@as(u16, 2), view.measure(.{ .width = case.width, .method = .unicode }, .{}, 99).rows);
        for (case.rows, 0..) |text, index| try std.testing.expectEqualStrings(text, test_screen.row(@intCast(index), &storage));
    }
    _ = view.draw(test_screen.window(80, 2), .{}, true, true, .{}, .{ .quiet = .{ .index = 59 } });
    const style = test_screen.screen.readCell(0, 0).?.style;
    try std.testing.expect(!style.dim and !style.italic and style.fg == .index and style.fg.index == 59);
    var blocks: Sized(512, true) = .{};
    try blocks.append("\x1b[2;8m← Received message from x ┄ y\x1b[8m08:00\x1b[0m\n" ++
        "\x1b[2;8m→ Messaged Plan…\x1b[8m08:00\x1b[0m\n" ++
        "› \x1b[2m┄ typed\x1b[0m\n" ++
        "  \x1b[2;8m┄ 2 more lines\x1b[0m\n" ++
        "  \x1b[2;8m┄ 3 more lines\x1b[0m\n");
    const text = blocks.text();
    const found = blocks.collapsed(0, text.len);
    try std.testing.expectEqual(@as(usize, 2), found.count);
    try std.testing.expectEqual(std.mem.indexOf(u8, text, "┄ 3").?, found.last.?);
    try std.testing.expectEqual(@as(usize, 1), blocks.collapsed(std.mem.indexOf(u8, text, "┄ 2").? + 1, text.len).count);
    const rows = struct {
        fn start(bytes: []const u8, needle: []const u8) usize {
            const at = std.mem.indexOf(u8, bytes, needle).?;
            return if (std.mem.lastIndexOfScalar(u8, bytes[0..at], '\n')) |newline| newline + 1 else 0;
        }
    };
    try std.testing.expectEqual(@as(?usize, 1), blocks.summaryAt(rows.start(text, "┄ 2")));
    try std.testing.expectEqual(@as(?usize, 0), blocks.summaryAt(rows.start(text, "┄ 3")));
    for ([_][]const u8{ "← Received", "→ Messaged", "┄ typed" }) |other| try std.testing.expectEqual(@as(?usize, null), blocks.summaryAt(rows.start(text, other)));
    try std.testing.expectEqual(@as(?usize, null), blocks.summaryAt(text.len));
}

test "a peer's name links to its Session inside Rui, never through the terminal" {
    const name = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "\x1b[4mReview the WAL" ++ TerminalText.link_close ++ "\x1b[0m\x1b[2;8m";
    var view: Sized(512, true) = .{};
    try view.append("\x1b[2;8m→ Messaged " ++ name ++ "\x1b[8m08:00\x1b[0m\n");
    try view.prepare();
    var test_screen: TestScreen = undefined;
    var storage: [256]u8 = undefined;
    _ = view.draw(test_screen.window(60, 1), .{}, true, true, .{}, .{});
    try std.testing.expectEqualStrings("→ Messaged Review the WAL", test_screen.row(0, &storage));
    _ = view.draw(test_screen.window(20, 1), .{}, true, true, .{}, .{});
    try std.testing.expectEqualStrings("→ Messaged Review t…", test_screen.row(0, &storage));
    _ = view.draw(test_screen.window(25, 1), .{}, true, true, .{}, .{ .quiet = .{ .index = 59 } });
    try std.testing.expectEqualStrings("→ Messaged Review the WAL", test_screen.row(0, &storage));
    for (0..25) |column| {
        const cell = test_screen.screen.readCell(@intCast(column), 0).?;
        try std.testing.expectEqualStrings("", cell.link.uri);
        try std.testing.expectEqual(column >= 11, cell.style.ul_style == .single);
        try std.testing.expectEqual(vaxis.Color{ .index = 59 }, cell.style.fg);
    }
    const text = view.text();
    const at = std.mem.indexOf(u8, text, "Review").?;
    try std.testing.expectEqualStrings("k7m2qx", view.sessionAt(at).?);
    try std.testing.expectEqualStrings("k7m2qx", view.sessionAt(at + "Review the WA".len).?);
    try std.testing.expectEqual(@as(?[]const u8, null), view.sessionAt(at - 1));
    try std.testing.expectEqual(@as(?[]const u8, null), view.sessionAt(at + "Review the WAL".len));
    var answer: Sized(256, true) = .{};
    try answer.append(TerminalText.link_open ++ "https://r.dev" ++ TerminalText.link_end ++ "docs" ++ TerminalText.link_close);
    try expectLinks(&answer, .{}, 8, &.{ "https://r.dev", "https://r.dev", "https://r.dev", "https://r.dev", "-" });
    try std.testing.expectEqual(@as(?[]const u8, null), answer.sessionAt(0));
}

test "shown text joins wrapped rows and leaves out times and link addresses" {
    const name = TerminalText.link_open ++ TerminalText.session_link ++ "k7m2qx" ++ TerminalText.link_end ++ "\x1b[4mPlan" ++ TerminalText.link_close ++ "\x1b[0m\x1b[2;8m";
    var view: Sized(512, true) = .{};
    try view.append("› \x1b[2mfix\tthe flaky store test please\x1b[8m14:20\x1b[0m\n\x1b[2;8m← Received message from " ++ name ++ "\x1b[8m08:00\x1b[0m\nlast");
    try view.prepare();
    try std.testing.expect(view.lineRows(.{ .width = 16, .method = .unicode }, 0) > 1);
    const text = view.text();
    const copied = (try view.shownText(std.testing.allocator, 0, text.len, 1000)).?;
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("› fix the flaky store test please\n← Received message from Plan\nlast", copied);
    const from = std.mem.indexOf(u8, text, "store").?;
    const to = std.mem.indexOf(u8, text, "ast").?;
    const part = (try view.shownText(std.testing.allocator, from, to, 1000)).?;
    defer std.testing.allocator.free(part);
    try std.testing.expectEqualStrings("store test please\n← Received message from Plan\nl", part);
    const exact = (try view.shownText(std.testing.allocator, from, to, part.len)).?;
    std.testing.allocator.free(exact);
    try std.testing.expectEqual(@as(?[]u8, null), try view.shownText(std.testing.allocator, from, to, part.len - 1));
    try std.testing.expect(!view.selectable(std.mem.indexOf(u8, text, "14:20").?));
    try std.testing.expect(view.selectable(from));
}

test "a peer line's wide last cluster yields to the ellipsis instead of crossing the edge" {
    const kept = "→ 9f8e7d · " ++ @as([21]u8, @splat('x'));
    var test_screen: TestScreen = undefined;
    var storage: [256]u8 = undefined;
    for ([_]gwidth.Method{ .unicode, .wcwidth }) |method| {
        var view: Sized(256, true) = .{ .width_method = method };
        try view.append("\x1b[2;8m" ++ kept ++ "雪\x1b[0m");
        // The 32 cells before the wide cluster leave a 33-cell view: the 2-cell 雪 would cross its edge.
        const window = test_screen.window(33, 1);
        test_screen.screen.width_method = method;
        _ = view.draw(window, .{}, true, false, .{}, .{});
        try std.testing.expectEqualStrings(kept ++ "…", test_screen.row(0, &storage));
    }
}

test "retention never starts inside an extended grapheme across append windows" {
    const cases = .{
        .{ "é0123456789ABCD", "0123456789ABCD" },
        .{ "🇺🇸🇨🇦Z", "🇨🇦Z" },
        .{ "A🧑‍🌾UVWXYZ", "UVWXYZ" },
    };
    inline for (cases) |case| {
        for (0..case[0].len + 1) |split| {
            var view: Sized(16, true) = .{};
            try view.append(case[0][0..split]);
            try view.append(case[0][split..]);
            try std.testing.expectEqualStrings(case[1], view.text());
        }
    }
}

test "invisible and oversized output clusters become visible escapes" {
    const cases = .{
        .{ "hello\u{200b}world", "hello\\u{200b}world" },
        .{ "\u{feff}line", "\\u{feff}line" },
        .{ "co\u{ad}operate", "co\\u{ad}operate" },
        .{ "a\u{2060}b", "a\\u{2060}b" },
        .{ "x\n\u{301}y", "x\n\\u{301}y" },
        .{ "e\u{301}", "e\u{301}" },
        .{ "b" ++ "\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}\u{301}!", "\\u{62}\\u{301}×32!" },
        .{ "🧑‍🧑‍🧑‍🧑‍🧑", "\\u{1f9d1}\\u{200d}\\u{1f9d1}\\u{200d}\\u{1f9d1}\\u{200d}\\u{1f9d1}\\u{200d}\\u{1f9d1}" },
    };
    inline for (cases) |case| {
        for (0..case[0].len + 1) |split| {
            var view: Sized(256, true) = .{};
            try view.append(case[0][0..split]);
            try view.prepare();
            try view.append(case[0][split..]);
            try view.prepare();
            try std.testing.expectEqualStrings(case[1], view.text());
        }
    }
    try std.testing.expect(representable("🧑‍🧑‍🧑‍🧑‍🧑", .unicode));
    var marks: [1 + 2 * 32]u8 = undefined;
    marks[0] = 'e';
    for (0..32) |index| @memcpy(marks[1 + 2 * index ..][0..2], "\u{301}");
    try std.testing.expect(representable(marks[0..63], .unicode));
    try std.testing.expect(!representable(marks[0..65], .unicode));
}

test "older text prepends above the rows in view and trims newer text at capacity" {
    const layout: Layout = .{ .width = 20, .method = .unicode };
    var view: Sized(64, true) = .{};
    try view.append("live 1\nlive 2\nlive 3\n");
    view.top = .{ .offset = 7 };
    var older: Sized(64, true) = .{};
    try older.append("\x1b[90mold A\x1b[39m\nold B\n");
    try std.testing.expect(!try view.prepend(&older, layout, 2));
    try std.testing.expectEqualStrings("old A\nold B\nlive 1\nlive 2\nlive 3\n", view.text());
    const first = view.first(layout, 2);
    try std.testing.expectEqualStrings("live 2", view.bytes[first.offset..view.lineEnd(first.offset)]);
    try std.testing.expect(cellStyle(view.styles[0], true).foreground == .quiet);
    try std.testing.expect(cellStyle(view.styles[6], true).foreground == null);
    var full: Sized(64, true) = .{};
    for (0..8) |index| {
        var line: [8]u8 = undefined;
        try full.append(try std.fmt.bufPrint(&line, "new {d}\n", .{index}));
    }
    full.top = .{};
    var page: Sized(64, true) = .{};
    for (0..5) |index| {
        var line: [8]u8 = undefined;
        try page.append(try std.fmt.bufPrint(&line, "old {d}\n", .{index}));
    }
    try std.testing.expect(try full.prepend(&page, layout, 2));
    try std.testing.expect(full.length <= 64);
    try std.testing.expect(std.mem.startsWith(u8, full.text(), "old 0\n"));
    try std.testing.expect(std.mem.endsWith(u8, full.text(), "\n"));
    const kept = full.first(layout, 2);
    try std.testing.expectEqualStrings("new 0", full.bytes[kept.offset..full.lineEnd(kept.offset)]);
    full.discardFront(full.origin + 6);
    try std.testing.expect(std.mem.startsWith(u8, full.text(), "old 1\n"));
    try std.testing.expectEqual(@as(u64, 6), full.origin);
}

fn expectLinks(view: anytype, from: Position, width: u16, expected: []const []const u8) !void {
    var test_screen: TestScreen = undefined;
    _ = view.draw(test_screen.window(width, 1), from, true, true, .{}, .{});
    for (expected, 0..) |uri, column| {
        const cell = test_screen.screen.readCell(@intCast(column), 0).?;
        errdefer std.debug.print("column={d} grapheme={s} uri={s}\n", .{ column, cell.char.grapheme, cell.link.uri });
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, uri, "-")) "" else uri, cell.link.uri);
    }
}

fn linkBytes(comptime address_text: []const u8, comptime text: []const u8) []const u8 {
    return TerminalText.link_open ++ address_text ++ TerminalText.link_end ++ text ++ TerminalText.link_close;
}

test "a link's text carries its hidden address to the cells, however its bytes arrive" {
    const a = "https://g.dev/a";
    const b = "https://b.dev";
    const input = "See " ++ comptime linkBytes(a, "\x1b[4mg.\x1b[0m\x1b[3mdev\x1b[0m") ++ ". " ++ linkBytes(a, "x") ++ linkBytes(b, "y") ++ "!";
    for (0..input.len + 1) |split| {
        var view: Sized(256, true) = .{};
        try view.append(input[0..split]);
        try view.append(input[split..]);
        try view.prepare();
        var test_screen: TestScreen = undefined;
        _ = view.draw(test_screen.window(20, 1), .{}, true, true, .{}, .{});
        var row: [64]u8 = undefined;
        try std.testing.expectEqualStrings("See g.dev. xy!", std.mem.trimEnd(u8, test_screen.row(0, &row), " "));
        try expectLinks(&view, .{}, 20, &.{ "-", "-", "-", "-", a, a, a, a, a, "-", "-", a, b, "-" });
        const shown = test_screen.screen.readCell(4, 0).?.style;
        try std.testing.expect(shown.ul_style == .single and shown.fg == .default);
    }
}

test "a link keeps its address through wrapping, escaping, older pages and eviction" {
    const a = "https://a.dev";
    var wrapped: Sized(256, true) = .{};
    try wrapped.append(comptime linkBytes(a, "one two three"));
    try expectLinks(&wrapped, .{ .offset = 0, .row = 1 }, 8, &.{ a, a, a, a, a });
    var escaped: Sized(256, true) = .{};
    try escaped.append("\u{200b}" ++ comptime linkBytes(a, "b\u{200b}c") ++ "d" ++ TerminalText.link_open ++ a ++ TerminalText.link_end ++ "e");
    try escaped.prepare();
    const before: []const []const u8 = &.{ "-", "-", "-", "-", "-", "-", "-", "-" };
    const inside: []const []const u8 = &.{ a, a, a, a, a, a, a, a, a, a };
    try expectLinks(&escaped, .{}, 24, before ++ inside ++ &[_][]const u8{ "-", a });
    try escaped.append("f" ++ TerminalText.link_close ++ "g");
    try escaped.prepare();
    try expectLinks(&escaped, .{}, 24, before ++ inside ++ &[_][]const u8{ "-", a, a, "-" });
    const b = "https://b.dev";
    var view: Sized(256, true) = .{};
    try view.append("See " ++ comptime linkBytes(a, "docs") ++ "\n");
    var older: Sized(64, true) = .{};
    try older.append(comptime linkBytes(b, "old") ++ " page\n");
    try std.testing.expect(!try view.prepend(&older, .{ .width = 16, .method = .unicode }, 2));
    try expectLinks(&view, .{}, 16, &.{ b, b, b, "-", "-" });
    try expectLinks(&view, .{ .offset = view.nextLine(0).? }, 16, &.{ "-", "-", "-", "-", a, a, a, a, "-" });
    var evicted: Sized(32, true) = .{};
    try evicted.append(comptime linkBytes("https://abcdefghij.dev", "link") ++ " and more words");
    try std.testing.expect(evicted.origin != 0);
    try expectLinks(&evicted, .{}, 16, &.{ "-", "-", "-", "-" });
}

test "SUI-213 a document escapes again exactly when its text, origin, replacements or width changed since the last escape" {
    const Action = enum { none, append, clear, discard_none, discard_partial, discard_all, prepend_trimmed, prepend_untrimmed, width, prepare_again };
    for (std.meta.tags(Action)) |action| {
        var view: Sized(64, true) = .{};
        try view.append("one\ntwo\n");
        try view.prepare();
        try std.testing.expect(!view.escapeOwed());
        var older: Sized(64, true) = .{};
        const older_text: []const u8 = if (action == .prepend_trimmed) "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n" else "x\n";
        try older.append(older_text);
        try older.prepare();
        switch (action) {
            .none, .discard_none => {},
            .append => try view.append("four\n"),
            .clear => view.clear(),
            .discard_partial => view.discardFront(4),
            .discard_all => view.discardFront(1000),
            .prepend_trimmed, .prepend_untrimmed => _ = try view.prepend(&older, .{ .width = 16, .method = .unicode }, 2),
            .width => view.width_method = .unicode,
            .prepare_again => try view.prepare(),
        }
        const owed = switch (action) {
            .none, .discard_none, .prepend_trimmed, .prepend_untrimmed, .prepare_again => false,
            .append, .clear, .discard_partial, .discard_all, .width => true,
        };
        errdefer std.debug.print("action={s}\n", .{@tagName(action)});
        try std.testing.expectEqual(owed, view.escapeOwed());
        try view.prepare();
        try std.testing.expect(!view.escapeOwed());
        try view.prepare();
        try std.testing.expect(!view.escapeOwed());
    }
    var full: Sized(64, true) = .{};
    for (0..32) |_| try full.append("x\n");
    try full.prepare();
    try full.append("abcdefgh");
    try std.testing.expectEqual(@as(usize, 64), full.length);
    try std.testing.expectEqual(@as(u64, 8), full.origin);
    try std.testing.expect(full.escapeOwed());
    try full.prepare();
    try std.testing.expect(!full.escapeOwed());
    var linked: Sized(64, true) = .{};
    try linked.append(comptime linkBytes("https://a.dev", "link") ++ TerminalText.link_open ++ "https://b.dev");
    try linked.prepare();
    linked.clear();
    try linked.append("plain");
    try std.testing.expect(linked.escapeOwed());
    try linked.prepare();
    try std.testing.expect(!linked.escapeOwed());
    try expectLinks(&linked, .{}, 8, &.{ "-", "-", "-", "-", "-" });
    var empty: Sized(64, true) = .{};
    try empty.prepare();
    empty.clear();
    try std.testing.expect(empty.escapeOwed());
    var shifted: Sized(8, false) = .{};
    try shifted.append("xxxxxx");
    try shifted.prepare();
    var older: Sized(8, false) = .{};
    try older.append("\u{301}abcd");
    _ = try shifted.prepend(&older, .{ .width = 16, .method = .unicode }, 2);
    var fresh: Sized(8, false) = .{};
    try fresh.append("\u{301}abcd");
    try fresh.prepare();
    try std.testing.expect(!std.mem.eql(u8, fresh.text(), "\u{301}abcd"));
    try std.testing.expectEqualStrings(fresh.text(), shifted.text());
    try std.testing.expect(!shifted.escapeOwed());
}

test "resident text edited by splice, retain and width adoption stays escape-valid for copyLine" {
    const Fill = struct {
        text: []const u8,
        fn write(self: @This(), bytes: []u8, styles: []RetainedStyle) void {
            @memcpy(bytes, self.text);
            @memset(styles, 0);
        }
    };
    var document: Sized(64, true) = .{ .escaped = .{}, .quotes = true };
    try std.testing.expect(!document.escapeOwed());
    document.splice(0, 0, 8, Fill{ .text = "one\ntwo\n" }, Fill.write);
    try std.testing.expectEqualStrings("one\ntwo\n", document.text());
    try std.testing.expect(!document.escapeOwed());
    document.splice(4, 8, 6, Fill{ .text = "three\n" }, Fill.write);
    try std.testing.expectEqualStrings("one\nthree\n", document.text());
    try std.testing.expect(!document.escapeOwed());
    document.retain(4, 10);
    try std.testing.expectEqualStrings("three\n", document.text());
    try std.testing.expect(!document.escapeOwed());
    document.splice(document.length, document.length, 3, Fill{ .text = "go\n" }, Fill.write);
    try std.testing.expectEqualStrings("three\ngo\n", document.text());
    try std.testing.expect(!document.escapeOwed());
    document.adoptWidthMethod(.unicode);
    try std.testing.expect(!document.escapeOwed());
    var line: Sized(512, true) = .{ .quotes = true };
    line.copyLine(&document, 0, 5, &.{"!"});
    try std.testing.expectEqualStrings("three!\n", line.text());
    try std.testing.expectEqual(gwidth.Method.unicode, line.width_method);
    try std.testing.expect(!line.escapeOwed());
}

test "rendered local path cells carry the file URI but the sentence semicolon does not" {
    const prefix = "The report is at ";
    const path = "~/code/personal/rui-implicit-state-machines.md";
    const input = prefix ++ path ++ ";";
    const uri = "file:///home/test/code/personal/rui-implicit-state-machines.md";
    for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .home = "/home/test" };
        try renderer.feed(input[0..split]);
        for (input[split..]) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var view: Sized(512, true) = .{};
        try view.append(output.written());
        try view.prepare();
        var screen: TestScreen = undefined;
        _ = view.draw(screen.window(80, 1), .{}, true, true, .{}, .{});
        var row: [128]u8 = undefined;
        try std.testing.expectEqualStrings(input, std.mem.trimEnd(u8, screen.row(0, &row), " "));
        for (0..input.len) |column| {
            const cell = screen.screen.readCell(@intCast(column), 0).?;
            const in_path = column >= prefix.len and column < prefix.len + path.len;
            try std.testing.expectEqualStrings(if (in_path) uri else "", cell.link.uri);
            try std.testing.expectEqual(in_path, cell.style.ul_style == .single);
        }
    }
}

test "code bands cover blank and wrapped rows at every width and append split without retained metadata" {
    const input = "before\n\x1b[40mabcdefghijkl\n\x1b[0m\x1b[40m\n\x1b[0m\x1b[40mz\n\x1b[0mafter\n";
    const plain: vaxis.Style = .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } };
    const colours: Colours = .{ .band = .{ .rgb = .{ 28, 29, 35 } } };
    for (0..input.len + 1) |split| {
        var view: Sized(64, true) = .{};
        try view.append(input[0..split]);
        try view.append(input[split..]);
        try view.prepare();
        try std.testing.expectEqualStrings("before\nabcdefghijkl\n\nz\nafter\n", view.text());
        try std.testing.expectEqual(2 * @sizeOf(@TypeOf(view.bytes)), @sizeOf(@TypeOf(view.styles)));
        for (1..17) |width_value| {
            const width: u16 = @intCast(width_value);
            const wrapped: u16 = @intCast((12 + width_value - 1) / width_value);
            for ([_]bool{ false, true }) |colour| {
                for (0..wrapped) |skip| {
                    var screen: TestScreen = undefined;
                    const window = screen.window(width, 12);
                    window.fill(.{ .style = plain });
                    _ = view.draw(window, .{ .offset = 7, .row = @intCast(skip) }, true, colour, plain, colours);
                    const band_rows = wrapped - skip + 2;
                    for (0..12) |row| for (0..width) |column| {
                        const cell = screen.screen.readCell(@intCast(column), @intCast(row)).?;
                        try std.testing.expectEqual(if (colour and row < band_rows) colours.band else plain.bg, cell.style.bg);
                        if (view.cellOffset(cell) != null) {
                            try std.testing.expectEqual(plain.fg, cell.style.fg);
                            try std.testing.expect(cell.style.ul_style == .off);
                        }
                    };
                }
            }
        }
    }
    var old: Sized(32, true) = .{};
    try old.append("\x1b[40m0123456789012345678901234567890123456789\n\x1b[0m");
    try old.prepare();
    try std.testing.expect(old.origin != 0);
    var newer: Sized(32, true) = .{};
    try newer.append("after\n");
    _ = try newer.prepend(&old, .{ .width = 16, .method = .unicode }, 4);
    var screen: TestScreen = undefined;
    _ = newer.draw(screen.window(16, 4), .{}, true, true, plain, colours);
    try std.testing.expectEqual(colours.band, screen.screen.readCell(15, 0).?.style.bg);
}

test "rendered table headers restore quiet around inline styles and only linked text underlines" {
    const input = "| **Head** `code` *em* [link](https://x.dev) tail | N |\n| --- | --- |\n| plain | z |\n";
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .colour = colour };
        for (input) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var view: Sized(512, true) = .{};
        for (output.written()) |byte| try view.append(&.{byte});
        try view.prepare();
        const words = [_][]const u8{ "Head", "code", "em", "link", "tail", "plain" };
        for (words, 0..) |word, index| {
            const at = std.mem.indexOf(u8, view.text(), word).?;
            const value = cellStyle(view.styles[at], colour);
            try std.testing.expectEqual(index == 0, value.bold);
            try std.testing.expectEqual(index == 2, value.italic);
            try std.testing.expectEqual(index == 3, value.underline);
            const expected: @TypeOf(value.foreground) = if (!colour or index == 5) null else if (index == 1) .user else .quiet;
            try std.testing.expectEqual(expected, value.foreground);
        }
        const shown = (try view.shownText(std.testing.allocator, 0, view.length, 512)).?;
        defer std.testing.allocator.free(shown);
        try std.testing.expectEqualStrings("  Head code em link tail  N\n  plain                   z\n", shown);
    }
}

test "rendered fences carry blank and wrapped bands through the real renderer viewport boundary" {
    const plain: vaxis.Style = .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } };
    const colours: Colours = .{ .band = .{ .index = 61 } };
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = .wcwidth } };
        for ("```zig\nabcdefghijkl\n\nz\n```\nafter\n") |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var view: Sized(128, true) = .{};
        for (output.written()) |byte| try view.append(&.{byte});
        try view.prepare();
        try std.testing.expectEqualStrings(if (colour) "abcdefghijkl\n\nz\nafter\n" else "  abcdefghijkl\n  \n  z\nafter\n", view.text());
        for (1..17) |width_value| {
            var screen: TestScreen = undefined;
            const window = screen.window(@intCast(width_value), 12);
            window.fill(.{ .style = plain });
            _ = view.draw(window, .{}, true, colour, plain, colours);
            const band_rows = (12 + width_value - 1) / width_value + 2;
            for (0..12) |row| for (0..width_value) |column| {
                const cell = screen.screen.readCell(@intCast(column), @intCast(row)).?;
                try std.testing.expectEqual(if (colour and row < band_rows) colours.band else plain.bg, cell.style.bg);
            };
        }
    }
}

test "one link keeps its address across plain quiet and ink labels without storing another style byte" {
    const uri = "https://x.dev/a";
    const input = "!" ++ TerminalText.link_open ++ uri ++ TerminalText.link_end ++ "\x1b[4mp\x1b[90mq\x1b[94mc\x1b[0mn" ++ TerminalText.link_close ++ ".";
    for (0..input.len + 1) |split| {
        var view: Sized(128, true) = .{};
        try view.append(input[0..split]);
        try view.append(input[split..]);
        try view.prepare();
        try expectLinks(&view, .{}, 8, &.{ "-", uri, uri, uri, uri, "-" });
        const text = std.mem.indexOf(u8, view.text(), "pqcn").?;
        try std.testing.expect(cellStyle(view.styles[text + 1], true).foreground == .quiet);
        try std.testing.expect(cellStyle(view.styles[text + 2], true).foreground == .user);
        view.discardFront(3);
        try expectLinks(&view, .{}, 8, &.{ "-", "-", "-", "-", "-" });
    }
}

fn prepareAtEverySplit(comptime limit: usize, input: []const u8, reference: *Sized(limit, true)) !void {
    for (0..input.len + 1) |split| {
        errdefer std.debug.print("transcript split {d}/{d}\n", .{ split, input.len });
        var view: Sized(limit, true) = .{ .bytes = @splat(0), .styles = @splat(0), .control = @splat(0) };
        try view.append(input[0..split]);
        try view.append(input[split..]);
        try view.prepare();

        // Compare the entire prepared document with unused buffer space zeroed.
        @memset(view.bytes[view.length..], 0);
        @memset(view.styles[view.length..], 0);
        @memset(view.control[view.control_length..], 0);
        if (split == 0) {
            reference.* = view;
        } else {
            try std.testing.expectEqualDeep(reference.*, view);
        }
    }
}

test "wrapped code keeps its own indent across widths clipping and scripts without line metadata" {
    const Renderer = @import("AnswerRenderer.zig");
    const content = "abcdefghijkl";
    const plain: vaxis.Style = .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } };
    const colours: Colours = .{ .band = .{ .rgb = .{ 28, 29, 35 } } };
    for ([_][]const u8{ "", " ", "    ", "\t\t", "                                " }) |prefix| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .destination = .{ .viewport = .unicode } };
        try renderer.feed("```\n");
        try renderer.feed(prefix);
        try renderer.feed(content ++ "\n\n```\nafter\n");
        try renderer.finish();
        var view: Sized(256, true) = undefined;
        try prepareAtEverySplit(256, output.written(), &view);
        try std.testing.expectEqual(2 * @sizeOf(@TypeOf(view.bytes)), @sizeOf(@TypeOf(view.styles)));
        for (1..21) |width_value| {
            const width: u16 = @intCast(width_value);
            const indent = @min(if (std.mem.indexOfScalar(u8, prefix, '\t') != null) prefix.len * 8 else prefix.len, width - 1);
            const body_width = width - indent;
            const wrapped = (content.len + body_width - 1) / body_width;
            for ([_]bool{ false, true }) |colour| for (0..wrapped) |skip| {
                var screen: TestScreen = undefined;
                const window = screen.window(width, 14);
                window.fill(.{ .style = plain });
                const drawn = view.draw(window, .{ .row = @intCast(skip) }, true, colour, plain, colours);
                const measured = view.measure(.{ .width = width, .method = .unicode }, .{ .row = @intCast(skip) }, 14);
                try std.testing.expectEqual(measured.rows, drawn.rows);
                for (0..wrapped - skip) |row| {
                    for (0..indent) |col| try std.testing.expectEqualStrings(" ", screen.screen.readCell(@intCast(col), @intCast(row)).?.char.grapheme);
                    const from = (row + skip) * body_width;
                    for (0..@min(body_width, content.len - from)) |col| {
                        try std.testing.expectEqualStrings(content[from + col ..][0..1], screen.screen.readCell(@intCast(col + indent), @intCast(row)).?.char.grapheme);
                    }
                }
                for (0..wrapped - skip + 1) |row| for (0..width) |col| {
                    try std.testing.expectEqual(if (colour) colours.band else plain.bg, screen.screen.readCell(@intCast(col), @intCast(row)).?.style.bg);
                };
                try std.testing.expectEqual(plain.bg, screen.screen.readCell(0, @intCast(wrapped - skip + 1)).?.style.bg);
            };
        }
    }
}

test "one line band owner covers adjacent code, selected tool, its input band, its output well and plain rows" {
    const Sink = struct {
        bytes: [1024]u8 = undefined,
        length: usize = 0,
        pub fn feed(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }
    };
    var input: Sink = .{};
    try input.feed("before\n\x1b[40m  abcdefghijkl\n\x1b[0m\x1b[40m\n\x1b[0m");
    try input.feed(tool_fold.heading_marker ++ "✓ A\n" ++ tool_fold.input_marker ++ "  in\n" ++ tool_fold.output_marker ++ "    out\n" ++ tool_fold.output_marker ++ "    err\n" ++ tool_fold.output_marker ++ "    ┄ 2 more lines\n");
    try input.feed(tool_fold.heading_marker ++ "✓ B\nafter\n");
    const plain: vaxis.Style = .{ .fg = .{ .index = 255 }, .bg = .{ .index = 19 } };
    const colours: Colours = .{ .band = .{ .index = 61 }, .selection = .{ .index = 62 }, .quiet = .{ .index = 63 }, .well = .{ .index = 64 } };
    var view: Sized(1024, true) = undefined;
    try prepareAtEverySplit(1024, input.bytes[0..input.length], &view);
    for (8..18) |width_value| {
        const width: u16 = @intCast(width_value);
        const code_rows = (12 + width_value - 3) / (width_value - 2);
        const selected = 2 + code_rows;
        const plain_start = selected + 5;
        for ([_]bool{ false, true }) |colour| {
            var screen: TestScreen = undefined;
            const window = screen.window(width, 14);
            window.fill(.{ .style = plain });
            _ = view.draw(window, .{}, true, colour, plain, colours);
            for (0..14) |row| for (0..width) |column| {
                const cell = screen.screen.readCell(@intCast(column), @intCast(row)).?;
                const band = row > 0 and row < plain_start;
                const well = row > selected + 1 and row < plain_start;
                const part = row > selected and column == 0;
                const expected = if (!colour or !band) plain.bg else if (row == selected or part) colours.selection else if (well) colours.well else colours.band;
                try std.testing.expectEqual(expected, cell.style.bg);
                if (view.cellOffset(cell) != null) {
                    const quiet = colour and well;
                    try std.testing.expectEqual(if (quiet) colours.quiet else plain.fg, cell.style.fg);
                }
            };
            try std.testing.expectEqualStrings("✓", screen.screen.readCell(0, @intCast(selected)).?.char.grapheme);
            try std.testing.expectEqualStrings("✓", screen.screen.readCell(0, @intCast(plain_start)).?.char.grapheme);
        }
    }
}

test "Document rows answer down within measure for every row from every first row" {
    const document = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(document);
    document.* = .{};
    try document.append("a long user line that wraps \x1b[8m14:20\x1b[0m\n\n" ++ tool_fold.heading_marker ++ "$ Bash done\n  wide 漢字漢字漢字 cells wrap\n\x1b[2;8m┄ 9 more lines\x1b[0m\nlast");
    try document.prepare();
    for ([_]u16{ 1, 3, 7, 16, 80 }) |width| {
        const layout: Layout = .{ .width = width, .method = .unicode };
        const total = document.measure(layout, .{}, std.math.maxInt(u16)).rows;
        var from: ?Position = .{};
        while (from) |start| : (from = if (document.measure(layout, start, 2).rows == 2) document.down(layout, start, 1) else null) {
            var rows = document.rowsFrom(layout, start);
            for (0..total + 2) |row| {
                const expected = if (document.measure(layout, start, @intCast(row + 1)).rows > row) document.down(layout, start, row) else null;
                try std.testing.expectEqual(expected, rows.next());
            }
        }
    }
    const tall = try std.testing.allocator.create(Document);
    defer std.testing.allocator.destroy(tall);
    tall.* = .{};
    for (0..300) |line| try tall.append(if (line % 4 == 0) "words that wrap at five\n" else "x\n");
    try tall.prepare();
    const narrow: Layout = .{ .width = 5, .method = .unicode };
    const total = tall.measure(narrow, .{}, std.math.maxInt(u16)).rows;
    try std.testing.expectEqual(@as(usize, 600), total);
    var rows = tall.rowsFrom(narrow, .{});
    for (0..total) |row| try std.testing.expectEqual(tall.down(narrow, .{}, row), rows.next().?);
    try std.testing.expectEqual(@as(?Position, null), rows.next());
    tall.* = .{};
    var none = tall.rowsFrom(narrow, .{});
    try std.testing.expectEqual(@as(?Position, null), none.next());
}

test "quote body extraction retains metadata through split controls normalization links and eviction" {
    const input = "prefix " ++ TerminalText.body_on ++ "\u{301}body\x1b[1m bold\x1b[0m\n" ++ TerminalText.link_open ++ "https://example.test/" ++ TerminalText.link_end ++ "label" ++ TerminalText.link_close ++ "\n\u{200b}" ++ TerminalText.body_off ++ "status\n";
    for (0..input.len + 1) |split| {
        var document: Sized(256, true) = .{};
        try document.append(input[0..split]);
        try document.append(input[split..]);
        try document.prepare();
        try std.testing.expect(!document.bodyAt(0));
        const body = std.mem.indexOf(u8, document.text(), "body").?;
        try std.testing.expect(document.bodyAt(body));
        try std.testing.expect(document.bodyAt(body - "\u{301}".len));
        const label = std.mem.indexOf(u8, document.text(), "label").?;
        try std.testing.expect(document.bodyAt(label));
        try std.testing.expectEqualStrings("https://example.test/", document.cellLink(label).uri);
        try std.testing.expect(!document.bodyAt(std.mem.indexOf(u8, document.text(), "status").?));
        try std.testing.expect(seamStyle(document.styles[label]) & body_bit != 0);
        document.discardFront(document.origin + body);
        try std.testing.expect(document.bodyAt(0));
        document.clear();
        try document.append("unknown");
        try std.testing.expect(!document.bodyAt(0));
    }
}

test "quote body extraction metadata leaves grapheme layout and visual styles unchanged" {
    var marked: Sized(256, true) = .{};
    try marked.append("prefix " ++ TerminalText.body_on ++ "\u{301}body\n\u{200b}" ++ TerminalText.body_off ++ " status\n");
    try marked.prepare();
    var plain: Sized(256, true) = .{};
    try plain.append("prefix \u{301}body\n\u{200b} status\n");
    try plain.prepare();
    for (1..41) |width| for ([_]bool{ false, true }) |colour| {
        var actual: TestScreen = undefined;
        var expected: TestScreen = undefined;
        const a = marked.draw(actual.window(@intCast(width), 14), .{}, true, colour, .{}, .{});
        const b = plain.draw(expected.window(@intCast(width), 14), .{}, true, colour, .{}, .{});
        try std.testing.expectEqualDeep(b, a);
        try std.testing.expectEqualDeep(expected.cells[0 .. width * 14], actual.cells[0 .. width * 14]);
    };
}

fn wrappedBand() !void {
    var document: Sized(512, true) = .{};
    try document.append(TerminalText.user_message_on ++ "\x1b[2ma long user message spanning several rows\x1b[0m\n\x1b[2;8m┄ 3 more lines\x1b[0m\n" ++ TerminalText.user_message_off ++ "  Ran tool\n");
    for ([_]bool{ false, true }) |colour| {
        var screen: TestScreen = undefined;
        const window = screen.window(20, 8);
        const plain: vaxis.Style = .{ .bg = .{ .index = 1 } };
        const colours: Colours = .{ .user_band = .{ .index = 2 } };
        window.fill(.{ .style = plain });
        var offset: usize = 0;
        var row: u16 = 0;
        for (0..3) |index| {
            const used = document.printLine(window, @intCast(row), offset, true, colour, plain, colours);
            for (row..row + used) |y| {
                for (0..20) |x| {
                    const cell = screen.screen.readCell(@intCast(x), @intCast(y)).?;
                    try std.testing.expectEqual(if (colour and index < 2) colours.user_band else plain.bg, cell.style.bg);
                    try std.testing.expect(!cell.style.italic);
                }
            }
            row += used;
            offset = document.lineEnd(offset) + 1;
        }
    }
}

fn bandProvenance() !void {
    var document: Sized(256, true) = .{};
    try document.append(TerminalText.user_message_on ++ "\x1b[0m\n\x1b[3mupright\x1b[0m\n" ++ TerminalText.user_message_off ++ "\x1b[2;8m← Received message from peer\x1b[0m\n");
    var screen: TestScreen = undefined;
    const window = screen.window(40, 5);
    const plain: vaxis.Style = .{ .bg = .{ .index = 1 } };
    const colours: Colours = .{ .user_band = .{ .index = 2 } };
    window.fill(.{ .style = plain });
    _ = document.draw(window, .{}, true, true, plain, colours);
    // Hand-computed: the longest line is "upright" (7 cells), so the bubble is 11 wide at x 29.
    for (0..5) |row| for (0..40) |column| {
        const cell = screen.screen.readCell(@intCast(column), @intCast(row)).?;
        const tinted = row < 4 and column >= 29;
        try std.testing.expectEqual(if (tinted) colours.user_band else plain.bg, cell.style.bg);
        try std.testing.expect(!cell.style.italic);
    };
}

fn bandLines() !void {
    // Hand-computed. A bubble's text is its longest line's cells, at least 1 (an empty message keeps one cell)
    // and at most 56 and the width less 4; the band adds 2 cells either side. The longest lines are 2, 0, 6, 6 and 63 cells, so the bands
    // are 6, 5, 10, 10 and 20 wide at 20 columns (the 63-cell line is capped at 20 - 4 = 16 text cells), and 6, 5, 10, 10 and 46 at 46 columns.
    const Band = struct { x: u16, width: u16 };
    const cases = [_]struct { body: []const u8, lines: usize, wraps: bool, band20: Band, band46: Band }{
        .{ .body = "hi\n", .lines = 1, .wraps = false, .band20 = .{ .x = 14, .width = 6 }, .band46 = .{ .x = 40, .width = 6 } },
        .{ .body = "\n", .lines = 1, .wraps = false, .band20 = .{ .x = 15, .width = 5 }, .band46 = .{ .x = 41, .width = 5 } },
        .{ .body = "first\n\nsecond\n", .lines = 3, .wraps = false, .band20 = .{ .x = 10, .width = 10 }, .band46 = .{ .x = 36, .width = 10 } },
        .{ .body = "first\n   \nsecond\n", .lines = 3, .wraps = false, .band20 = .{ .x = 10, .width = 10 }, .band46 = .{ .x = 36, .width = 10 } },
        .{ .body = "a deliberately long message that wraps over several visual rows\n", .lines = 1, .wraps = true, .band20 = .{ .x = 0, .width = 20 }, .band46 = .{ .x = 0, .width = 46 } },
    };
    for (cases) |case| for ([_]u16{ 20, 46 }) |width| for ([_]bool{ false, true }) |colour| {
        const band = if (width == 20) case.band20 else case.band46;
        var document: Sized(512, true) = .{};
        try document.append(TerminalText.user_message_on);
        try document.append(case.body);
        try document.append(TerminalText.user_message_off ++ "  Ran tool\n");
        var screen: TestScreen = undefined;
        const window = screen.window(width, 12);
        const plain: vaxis.Style = .{ .bg = .{ .index = 1 } };
        const colours: Colours = .{ .user_band = .{ .index = 2 } };
        window.fill(.{ .style = plain });
        var offset: usize = 0;
        var row: u16 = 0;
        var line: usize = 0;
        while (offset < document.length) : (line += 1) {
            const user = line < case.lines;
            try std.testing.expectEqual(if (user) @as(@TypeOf(document.lineKind(0, null)), .user_message) else .plain, document.lineKind(offset, document.lineMarker(offset)));
            const used = document.printLine(window, @intCast(row), offset, true, colour, plain, colours);
            if (case.wraps and width == 20 and user) try std.testing.expect(used > 1);
            for (row..row + used) |y| for (0..width) |x| {
                const tinted = colour and user and x >= band.x and x < band.x + band.width;
                try std.testing.expectEqual(if (tinted) colours.user_band else plain.bg, screen.screen.readCell(@intCast(x), @intCast(y)).?.style.bg);
            };
            row += used;
            offset = @min(document.lineEnd(offset) + 1, document.length);
        }
        try std.testing.expectEqual(case.lines + 1, line);
    };
    var unfinished: Sized(32, true) = .{};
    try std.testing.expectEqual(@as(@TypeOf(unfinished.lineKind(0, null)), .plain), unfinished.lineKind(0, null));
    try unfinished.append(TerminalText.user_message_on ++ "unfinished");
    try std.testing.expectEqual(@as(@TypeOf(unfinished.lineKind(0, null)), .user_message), unfinished.lineKind(0, null));
    try std.testing.expectEqual(@as(@TypeOf(unfinished.lineKind(0, null)), .plain), unfinished.lineKind(unfinished.length, null));
}

pub fn testBandPadding() !void {
    const testing = std.testing;
    // Hand-computed: the viewport is drawn exactly as wide as its column, so the view is the column: 46 and 140 cells wide.
    // The short message "short" is 5 cells, so its bubble is 9 wide at the view's right edge with its text 2 cells in: x 37 w 9 and x 131 w 9.
    // The wrapped message is 75 cells at 46 and 265 at 140. Its text is capped by min(width - 4, 56), so it hugs 42 and 56 text cells:
    // x 0 w 46 at 46 and x 80 w 60 at 140, with the text 2 cells in. Each message has two cap rows and its body rows:
    // 75 cells in 42-cell rows is 2 body rows (4 rows), and 265 cells in 56-cell rows is 5 body rows (7 rows).
    const cases = [_]struct { width: u16, short: Span, short_text: u16, long: Span, long_text: u16, long_rows: u16 }{
        .{ .width = 46, .short = .{ .x = 37, .width = 9 }, .short_text = 39, .long = .{ .x = 0, .width = 46 }, .long_text = 2, .long_rows = 4 },
        .{ .width = 140, .short = .{ .x = 131, .width = 9 }, .short_text = 133, .long = .{ .x = 80, .width = 60 }, .long_text = 82, .long_rows = 7 },
    };
    for (cases) |case| for ([_]u8{ 0, 1, 2 }) |depth| for ([_]bool{ false, true }) |unicode_caps| {
        const width = case.width;
        const method: Method = if (unicode_caps) .unicode else .wcwidth;
        var document: Sized(1024, true) = .{ .width_method = method };
        try document.append(TerminalText.user_message_on ++ "\x1b[8m14:20\x1b[0mshort\n" ++ TerminalText.user_message_off ++
            TerminalText.user_message_on);
        const count: usize = if (width == 46) 75 else 265;
        for (0..count) |_| try document.append("x");
        try document.append("\n" ++ TerminalText.user_message_off);
        try document.prepare();
        const second = document.nextLine(0).?;
        const layout: Layout = .{ .width = width, .method = method };
        try testing.expectEqual(@as(u16, 3), document.lineRows(layout, 0));
        const second_rows = document.lineRows(layout, second);
        try testing.expectEqual(case.long_rows, second_rows);
        const colour = depth != 0;
        const band: vaxis.Color = if (depth == 1) .{ .index = 8 } else .{ .rgb = .{ 10, 20, 30 } };
        const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
        const colours: Colours = .{ .user_band = band, .no_depth = !colour };
        var screen: TestScreen = undefined;
        const height: u16 = 12;
        const window = screen.window(width, height);
        screen.screen.width_method = method;
        window.fill(.{ .style = ground });
        _ = document.draw(window, .{}, true, true, ground, colours);
        for ([_]u16{ 0, 2, 3, 3 + second_rows - 1 }) |row| for (0..width) |column| {
            const cell = screen.screen.readCell(@intCast(column), row).?;
            try testing.expect(document.cellOffset(cell) == null);
            try testing.expectEqualStrings(" ", cell.char.grapheme);
            const bubble = if (row < 3) case.short else case.long;
            if (column >= bubble.x and column < bubble.x + bubble.width) {
                if (colour) {
                    try testing.expectEqual(band, cell.style.bg);
                    try testing.expect(!cell.style.reverse);
                } else try testing.expect(cell.style.reverse);
            } else {
                try testing.expectEqual(ground.bg, cell.style.bg);
                try testing.expect(!cell.style.reverse);
            }
        };
        try testing.expectEqualStrings("s", screen.screen.readCell(case.short_text, 1).?.char.grapheme);
        var storage: [160]u8 = undefined;
        // The time is not drawn: row 1 holds the message's own text and no time.
        try testing.expect(std.mem.indexOf(u8, screen.row(1, &storage), "14:20") == null);
        // Tint never touches text: the two cells inside the bubble's left edge and the two right of the text are blank and tinted.
        const short_end = case.short.x + case.short.width;
        for ([_]u16{ case.short.x, case.short.x + 1, short_end - 2, short_end - 1 }) |column| {
            const cell = screen.screen.readCell(column, 1).?;
            try testing.expectEqualStrings(" ", cell.char.grapheme);
            if (colour) try testing.expectEqual(band, cell.style.bg) else try testing.expect(cell.style.reverse);
        }
        // The text's own cells carry the tint too.
        for (case.short_text..case.short_text + "short".len) |column| {
            const cell = screen.screen.readCell(@intCast(column), 1).?;
            if (colour) try testing.expectEqual(band, cell.style.bg) else try testing.expect(cell.style.reverse);
        }
        for ([_]Position{ .{ .row = 1 }, .{ .offset = second, .row = second_rows - 1 } }) |from| {
            window.fill(.{ .style = ground });
            const drawn = document.draw(window.child(.{ .height = 1 }), from, true, true, ground, colours);
            try testing.expectEqual(@as(usize, 1), drawn.rows);
            const text_x = if (from.offset == 0) case.short_text else case.long_text;
            const cell = screen.screen.readCell(text_x + 1, 0).?;
            if (from.offset == 0) {
                // The text row: the text starts at the text edge, and its cells are document bytes.
                try testing.expect(document.cellOffset(cell) != null);
                try testing.expectEqualStrings("s", screen.screen.readCell(text_x, 0).?.char.grapheme);
            } else {
                // A band padding row: its space is not a document byte.
                try testing.expect(document.cellOffset(cell) == null);
                try testing.expectEqualStrings(" ", cell.char.grapheme);
                if (colour) try testing.expectEqual(band, cell.style.bg) else try testing.expect(cell.style.reverse);
            }
        }
    };
}

fn legacyBandShape() !void {
    // Hand-computed: the viewport is drawn exactly as wide as its column, so a user line starts at x 0 at both widths and draws no time.
    for ([_]u16{ 46, 140 }) |width| {
        var document: Sized(1024, true) = .{};
        try document.append(TerminalText.leader_on ++ "\x1b[90m›" ++ TerminalText.leader_off ++ "\x1b[39m \x1b[8m14:20\x1b[0mshort\n");
        try document.append(TerminalText.leader_on ++ "\x1b[90m›" ++ TerminalText.leader_off ++ "\x1b[39m \x1b[8m14:21\x1b[0m");
        const count: usize = if (width == 46) 75 else 265;
        for (0..count) |_| try document.append("x");
        try document.append("\n");
        try document.prepare();
        const layout: Layout = .{ .width = width, .method = .unicode };
        try std.testing.expectEqual(@as(u16, 1), document.lineRows(layout, 0));
        // Hand-computed: a row holds `width` cells, and continuation rows hang at x+2 with `width - 2` cells.
        // The 77-cell line at 46 and the 267-cell line at 140 each take 2 rows.
        try std.testing.expectEqual(@as(u16, 2), document.lineRows(layout, document.nextLine(0).?));
        var screen: TestScreen = undefined;
        const window = screen.window(width, 5);
        _ = document.draw(window, .{}, true, true, .{}, .{});
        var storage: [160]u8 = undefined;
        // The first row is the message's leader and text, with no time after it.
        try std.testing.expectEqualStrings("› short", screen.row(0, &storage));
    }
}

pub fn testMessageLayout() !void {
    try wrappedBand();
    try bandProvenance();
    try bandLines();
    try legacyBandShape();
}

test "SUI-244 a line measures, draws and selects on one geometry at every colour depth" {
    const code_text = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = .unicode } };
        try renderer.feed("```\n" ++ code_text ++ "\n```\n");
        try renderer.finish();
        var view: Sized(1024, true) = .{};
        try view.append(TerminalText.body_on);
        try view.append(output.written());
        try view.append(TerminalText.body_off);
        try view.prepare();
        for ([_]u16{ 84, 160 }) |width| {
            const layout: Layout = .{ .width = width, .method = .unicode };
            var code: usize = 0;
            while (std.mem.indexOf(u8, view.bytes[code..view.lineEnd(code)], "xxx") == null) code = view.nextLine(code).?;
            // An 81-cell code line fits the 84-cell column in one row whether or not it is tinted.
            try std.testing.expectEqual(@as(u16, 1), view.lineRows(layout, code));
            var screen: TestScreen = undefined;
            const window = screen.window(width, 12);
            _ = view.draw(window, .{}, true, colour, .{}, .{});
            var drawn: u16 = 0;
            var row_buffer: [1024]u8 = undefined;
            for (0..12) |row| {
                if (std.mem.indexOf(u8, screen.row(@intCast(row), &row_buffer), "x") != null) drawn += 1;
            }
            try std.testing.expectEqual(@as(u16, 1), drawn);
        }
    }
}

test "SUI-31 answer prose, code and tables share the 84-column measure" {
    const word = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    const input = word ++ "\n- " ++ word ++ "\n> " ++ word ++ "\n# " ++ word ++ "\n```\n" ++ word ++ "\n```\n| " ++ word ++ " | z |\n| --- | --- |\n| " ++ word ++ " | z |\n";
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = .unicode } };
        try renderer.feed(input);
        try renderer.finish();
        var view: Sized(2048, true) = .{};
        try view.append(TerminalText.body_on);
        try view.append(output.written());
        try view.append(TerminalText.body_off);
        try view.prepare();
        const paragraph: usize = 0;
        const list = view.nextLine(paragraph).?;
        const quote = view.nextLine(list).?;
        const heading = view.nextLine(quote).?;
        const code = view.nextLine(heading).?;
        const table = view.nextLine(code).?;
        // A 100-cell line wraps at the view's own edge: row 0 fills the view, so it is `width` cells long.
        for ([_]struct { width: u16, row_len: usize }{ .{ .width = 84, .row_len = 84 }, .{ .width = 86, .row_len = 86 }, .{ .width = 88, .row_len = 88 }, .{ .width = 89, .row_len = 89 } }) |case| {
            const width = case.width;
            const layout: Layout = .{ .width = width, .method = .unicode };
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, paragraph));
            var screen: TestScreen = undefined;
            const window = screen.window(width, 12);
            _ = view.draw(window, .{}, true, colour, .{}, .{});
            var row_buffer: [512]u8 = undefined;
            try std.testing.expectEqual(case.row_len, screen.row(0, &row_buffer).len);
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, list));
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, quote));
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, heading));
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, code));
            try std.testing.expectEqual(@as(u16, 2), view.lineRows(layout, table));
        }
        var user: Sized(256, true) = .{};
        try user.append(TerminalText.user_message_on ++ TerminalText.body_on ++ word ++ TerminalText.body_off ++ TerminalText.user_message_off);
        try user.prepare();
        try std.testing.expectEqual(@as(u16, 4), user.lineRows(.{ .width = 120, .method = .unicode }, 0));
    }

    const long = @as([4200]u8, @splat('x'));
    for ([_][]const u8{ "```\n", "| h |\n| --- |\n| " }) |opening| {
        for ([_]bool{ false, true }) |colour| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: @import("AnswerRenderer.zig") = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = .unicode } };
            try renderer.feed(opening);
            for (long) |byte| try renderer.feed(&.{byte});
            try renderer.feed(if (opening[0] == '`') "\n```\n" else " |\n");
            try renderer.finish();
            var view: Sized(8192, true) = .{};
            try view.append(TerminalText.body_on);
            for (output.written()) |byte| try view.append(&.{byte});
            try view.append(TerminalText.body_off);
            try view.prepare();
            const at = std.mem.indexOf(u8, view.text(), "xxxxxxxx").?;
            // 4200 cells in the 84-cell column: a code line is 4200 / 84 = 50 rows; a table row has a 2-cell "| " lead, ceil(4202 / 84) = 51.
            const rows: u16 = if (opening[0] == '`') 50 else 51;
            try std.testing.expectEqual(rows, view.lineRows(.{ .width = 84, .method = .unicode }, view.previousLine(at + 1) orelse 0));
        }
    }
    var cut: Sized(512, true) = .{};
    try cut.append(TerminalText.body_on ++ TerminalText.full_width_on ++ "code\n" ++ TerminalText.body_off ++ "\x1b[0m\n" ++ TerminalText.body_on ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n");
    try cut.prepare();
    const prose = std.mem.indexOf(u8, cut.text(), "xxxxxxxx").?;
    // A 100-cell prose line in the 84-cell view wraps at its edge: 84 + 16 cells, so 2 rows.
    try std.testing.expectEqual(@as(u16, 2), cut.lineRows(.{ .width = 84, .method = .unicode }, prose));
}

test "SUI-244 the feed is one centred column, and every line and bubble stays inside the view the column is drawn in" {
    const testing = std.testing;
    // feedColumn places the column in the pane; box lays a line out in a view exactly that wide, so no band passes its edges.
    const messages = [_]?u16{ null, 0, 1, 4, 55, 56, 57, 300 };
    var width: u16 = 0;
    while (width <= 200) : (width += 1) for ([_]u16{ 0, 1, 2 }) |inset| {
        const span = feedColumn(width, inset);
        try testing.expect(span.width <= column_width and span.x + span.width <= width);
        if (width > inset) try testing.expectEqual(@min(column_width, width - inset), span.width);
        if (width > inset) try testing.expectEqual(inset + (width - inset - span.width) / 2, span.x);
        if (width == 0) continue;
        for (messages) |message| {
            const geometry = box(width, message);
            const band_end = geometry.band.x + geometry.band.width;
            // Every band ends on the view's right edge, a bubble's included.
            try testing.expectEqual(width, band_end);
            try testing.expect(geometry.text.width >= 1);
            try testing.expect(geometry.text.x >= geometry.band.x);
            try testing.expect(geometry.text.x + geometry.text.width <= band_end);
            if (message) |_| {
                try testing.expect(geometry.text.width <= bubble_text_width);
            } else {
                try testing.expectEqual(Span{ .x = 0, .width = width }, geometry.text);
                try testing.expectEqual(Span{ .x = 0, .width = width }, geometry.band);
            }
        }
    };

    // Hand-computed literals (never from the code under test).
    const columns = [_]struct { width: u16, inset: u16, span: Span }{
        .{ .width = 20, .inset = 1, .span = .{ .x = 1, .width = 19 } },
        .{ .width = 84, .inset = 0, .span = .{ .x = 0, .width = 84 } },
        .{ .width = 99, .inset = 2, .span = .{ .x = 8, .width = 84 } },
        .{ .width = 160, .inset = 1, .span = .{ .x = 38, .width = 84 } },
    };
    for (columns) |case| try testing.expectEqual(case.span, feedColumn(case.width, case.inset));
    const literal = [_]struct { width: u16, message: ?u16, text: Span, band: Span }{
        .{ .width = 4, .message = 1, .text = .{ .x = 0, .width = 4 }, .band = .{ .x = 0, .width = 4 } },
        .{ .width = 20, .message = null, .text = .{ .x = 0, .width = 20 }, .band = .{ .x = 0, .width = 20 } },
        .{ .width = 20, .message = 4, .text = .{ .x = 14, .width = 4 }, .band = .{ .x = 12, .width = 8 } },
        .{ .width = 20, .message = 72, .text = .{ .x = 2, .width = 16 }, .band = .{ .x = 0, .width = 20 } },
        .{ .width = 84, .message = null, .text = .{ .x = 0, .width = 84 }, .band = .{ .x = 0, .width = 84 } },
        .{ .width = 84, .message = 4, .text = .{ .x = 78, .width = 4 }, .band = .{ .x = 76, .width = 8 } },
        .{ .width = 84, .message = 72, .text = .{ .x = 26, .width = 56 }, .band = .{ .x = 24, .width = 60 } },
    };
    for (literal) |case| {
        const geometry = box(case.width, case.message);
        try testing.expectEqual(case.text, geometry.text);
        try testing.expectEqual(case.band, geometry.band);
    }
}

test "SUI-245 a sent message is a right bubble that hugs its text in a view as wide as its column" {
    const testing = std.testing;
    const Combo = struct { width: u16 };
    // The feed is drawn in a view exactly as wide as its column, so every bubble sits at the view's right edge.
    const combos = [_]Combo{ .{ .width = 20 }, .{ .width = 40 }, .{ .width = 84 }, .{ .width = 160 } };
    const Placed = struct { band: Span, text: Span };
    // "ok" is 2 cells in a 6-cell band: x = width - 6.
    const short = [_]Placed{
        .{ .band = .{ .x = 14, .width = 6 }, .text = .{ .x = 16, .width = 2 } },
        .{ .band = .{ .x = 34, .width = 6 }, .text = .{ .x = 36, .width = 2 } },
        .{ .band = .{ .x = 78, .width = 6 }, .text = .{ .x = 80, .width = 2 } },
        .{ .band = .{ .x = 154, .width = 6 }, .text = .{ .x = 156, .width = 2 } },
    };
    // A long body's text is min(width - 4, 56) cells: 16 at 20, 36 at 40, and the 56 cap at 84 and 160.
    const wrapped = [_]Placed{
        .{ .band = .{ .x = 0, .width = 20 }, .text = .{ .x = 2, .width = 16 } },
        .{ .band = .{ .x = 0, .width = 40 }, .text = .{ .x = 2, .width = 36 } },
        .{ .band = .{ .x = 24, .width = 60 }, .text = .{ .x = 26, .width = 56 } },
        .{ .band = .{ .x = 100, .width = 60 }, .text = .{ .x = 102, .width = 56 } },
    };
    // The widest line is 18 cells, so its band is 22 wide, capped at the view's width 20 at 20 cells.
    const lines = [_]Placed{
        .{ .band = .{ .x = 0, .width = 20 }, .text = .{ .x = 2, .width = 16 } },
        .{ .band = .{ .x = 18, .width = 22 }, .text = .{ .x = 20, .width = 18 } },
        .{ .band = .{ .x = 62, .width = 22 }, .text = .{ .x = 64, .width = 18 } },
        .{ .band = .{ .x = 138, .width = 22 }, .text = .{ .x = 140, .width = 18 } },
    };
    // `cjk` counts the 漢 and 字 glyphs the text must show whole. `wrap` is the text a 56-cell bubble carries onto its second row.
    const messages = [_]struct { body: []const u8, cjk: usize, placed: [4]Placed, wrap: ?[]const u8 = null }{
        .{ .body = "ok", .cjk = 0, .placed = short },
        .{ .body = "abcdefghi abcdefghi abcdefghi abcdefghi abcdefghi abcdefghi abcdefghi ", .cjk = 0, .placed = wrapped },
        .{ .body = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bcde", .cjk = 0, .placed = wrapped, .wrap = "bcde" },
        .{ .body = "first\nsecond longer line", .cjk = 0, .placed = lines },
        .{ .body = "漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字漢字", .cjk = 30, .placed = wrapped },
    };
    const band: vaxis.Color = .{ .index = 8 };
    const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
    inline for (messages) |message| for (combos, message.placed) |combo, placed| for ([_]bool{ false, true }) |colour| {
        var document: Sized(1024, true) = .{};
        try document.append(TerminalText.user_message_on ++ "\x1b[8m14:20\x1b[0m" ++ message.body ++ TerminalText.user_message_off ++ "\n");
        try document.append(TerminalText.body_on ++ "answer" ++ TerminalText.body_off);
        try document.prepare();
        const layout: Layout = .{ .width = combo.width, .method = .unicode };
        // The user message is one document line per printed line; its rows include the blank tinted rows above and below.
        var user_rows: u16 = 0;
        var answer: usize = 0;
        for (0..std.mem.count(u8, message.body, "\n") + 1) |_| {
            user_rows += document.lineRows(layout, answer);
            answer = document.nextLine(answer).?;
        }
        try testing.expectEqual(@as(u16, 1), document.lineRows(layout, answer));
        var cells: [160 * 14]vaxis.Cell = @splat(.{});
        var screen: vaxis.Screen = .{ .width = combo.width, .height = 14, .width_method = .unicode, .buf = cells[0 .. @as(usize, combo.width) * 14] };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = combo.width, .height = 14, .screen = &screen };
        window.fill(.{ .style = ground });
        const colours: Colours = .{ .user_band = band, .no_depth = !colour };
        const drawn = document.draw(window, .{}, true, true, ground, colours);
        try testing.expectEqual(@as(usize, user_rows) + 1, drawn.rows);
        try testing.expectEqual(drawn.rows, document.measure(layout, .{}, 14).rows);

        const band_end = placed.band.x + placed.band.width;
        const text_end = placed.text.x + placed.text.width;
        // Tint covers exactly the band on every user row, caps included; everything else is ground.
        // Only text cells carry glyphs: the time is not drawn, so every other cell is blank.
        for (0..user_rows) |row| for (0..combo.width) |column| {
            const cell = screen.readCell(@intCast(column), @intCast(row)).?;
            if (column >= placed.band.x and column < band_end) {
                if (colour) {
                    try testing.expectEqual(band, cell.style.bg);
                    try testing.expect(!cell.style.reverse);
                } else try testing.expect(cell.style.reverse);
            } else {
                try testing.expectEqual(ground.bg, cell.style.bg);
                try testing.expect(!cell.style.reverse);
            }
            const in_text = row >= 1 and row + 1 < user_rows and column >= placed.text.x and column < text_end;
            if (!in_text) try testing.expectEqualStrings(" ", cell.char.grapheme);
        };
        // The text starts at the text's left edge with no mark, and every wrapped or later row starts there too, with no hang.
        try testing.expect(std.mem.startsWith(u8, message.body, screen.readCell(placed.text.x, 1).?.char.grapheme));
        for (2..user_rows -| 1) |row| try testing.expect(!std.mem.eql(u8, " ", screen.readCell(placed.text.x, @intCast(row)).?.char.grapheme));
        // No glyph is split: every 漢 and 字 in the text is whole.
        var glyphs: usize = 0;
        for (1..user_rows -| 1) |row| for (placed.text.x..text_end) |column| {
            const grapheme = screen.readCell(@intCast(column), @intCast(row)).?.char.grapheme;
            if (std.mem.eql(u8, grapheme, "漢") or std.mem.eql(u8, grapheme, "字")) glyphs += 1;
        };
        try testing.expectEqual(message.cjk, glyphs);
        // A 57-cell line keeps its 52 a's on its first row and carries its last word to the text edge of the next.
        if (message.wrap) |rest| if (placed.text.width == bubble_text_width) {
            try testing.expectEqual(@as(u16, 4), user_rows);
            try testing.expectEqualStrings("a", screen.readCell(placed.text.x, 1).?.char.grapheme);
            try testing.expectEqualStrings("a", screen.readCell(placed.text.x + 51, 1).?.char.grapheme);
            for (rest, 0..) |byte, index| try testing.expectEqualStrings(&.{byte}, screen.readCell(placed.text.x + @as(u16, @intCast(index)), 2).?.char.grapheme);
        };
        // The untinted answer line lies in the view at its left edge.
        try testing.expectEqualStrings("a", screen.readCell(0, user_rows).?.char.grapheme);
        try testing.expectEqualStrings("r", screen.readCell(5, user_rows).?.char.grapheme);
    };
}

test "a sent message with tiles reserves a tile band above its text at the full bubble width" {
    const testing = std.testing;
    const band: vaxis.Color = .{ .index = 8 };
    const ground: vaxis.Style = .{ .bg = .{ .index = 1 } };
    const layout: Layout = .{ .width = 20, .method = .unicode };
    const plain_message = TerminalText.user_message_on ++ "\x1b[8m14:20\x1b[0mok" ++ TerminalText.user_message_off ++ "\n";
    // The tiles mark comes straight after the message's start mark, so its bit lands on the message's first byte.
    const tiled_message = TerminalText.user_message_on ++ TerminalText.tiles_on ++ "\x1b[8m14:20\x1b[0mok" ++ TerminalText.user_message_off ++ "\n";
    var plain: Sized(1024, true) = .{};
    try plain.append(plain_message);
    try plain.prepare();
    var tiled: Sized(1024, true) = .{};
    try tiled.append(tiled_message);
    try tiled.prepare();
    const plain_rows = plain.lineRows(layout, 0);
    try testing.expectEqual(plain_rows + tile_layout.band_rows, tiled.lineRows(layout, 0));

    var cells: [20 * 12]vaxis.Cell = @splat(.{});
    var screen: vaxis.Screen = .{ .width = 20, .height = 12, .width_method = .unicode, .buf = cells[0..] };
    const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 12, .screen = &screen };
    window.fill(.{ .style = ground });
    const colours: Colours = .{ .user_band = band, .no_depth = false };
    const drawn = tiled.draw(window, .{}, true, true, ground, colours);
    try testing.expectEqual(@as(usize, plain_rows + tile_layout.band_rows), drawn.rows);
    // The top cap is row 0, the band follows it, and the text sits under the band at its left edge with its padding.
    for (1..1 + tile_layout.band_rows) |row| for (0..20) |column| {
        try testing.expectEqual(band, screen.readCell(@intCast(column), @intCast(row)).?.style.bg);
    };
    try testing.expectEqualStrings("o", screen.readCell(2, 1 + tile_layout.band_rows).?.char.grapheme);
    try testing.expectEqualStrings(" ", screen.readCell(2, 1).?.char.grapheme);
}

test "SUI-245 a sent bubble hugs its message's widest resident line after every change to the text" {
    const testing = std.testing;
    // One printed line of the model: `id` names its sent message (null for an answer line), and `inside` puts its newline in the message.
    const Line = struct { id: ?u32, text: []const u8, inside: bool };
    const Shown = struct { id: ?u32, cells: u16 };
    const Model = struct {
        lines: [96]Line = undefined,
        count: usize = 0,
        pool: [8192]u8 = undefined,
        used: usize = 0,

        fn generate(self: *@This(), random: std.Random, first_id: u32, most: usize) void {
            var id = first_id;
            var bytes: usize = 0;
            while (self.count + 6 < self.lines.len) {
                const sent = random.boolean();
                const count = if (sent) random.intRangeAtMost(usize, 1, 5) else 1;
                const inside = random.boolean();
                const start = self.count;
                for (0..count) |index| {
                    const last = index + 1 == count;
                    const length = random.intRangeAtMost(usize, @intFromBool(sent and last and !inside), 80);
                    if (bytes + length + 1 > most) break;
                    const text = self.pool[self.used..][0..length];
                    for (text) |*byte| byte.* = if (random.uintLessThan(u8, 8) == 0) ' ' else 'a' + random.uintLessThan(u8, 26);
                    self.used += length;
                    bytes += length + 1;
                    self.lines[self.count] = .{ .id = if (sent) id else null, .text = text, .inside = inside };
                    self.count += 1;
                } else {
                    id += 1;
                    continue;
                }
                self.count = start;
                return;
            }
        }

        fn entries(self: *const @This()) []const Line {
            return self.lines[0..self.count];
        }

        /// Appends `lines` as the writer does; with `closed` false the last sent message is left open.
        fn write(lines: []const Line, document: anytype, closed: bool) !void {
            var index: usize = 0;
            while (index < lines.len) {
                const line = lines[index];
                const id = line.id orelse {
                    try document.append(TerminalText.body_on);
                    try document.append(line.text);
                    try document.append(TerminalText.body_off ++ "\n");
                    index += 1;
                    continue;
                };
                try document.append(TerminalText.user_message_on);
                while (index < lines.len and lines[index].id == id) : (index += 1) {
                    try document.append(lines[index].text);
                    const last = index + 1 == lines.len or lines[index + 1].id != id;
                    if (!last or lines[index].inside) try document.append("\n");
                }
                if (!closed and index == lines.len) return;
                try document.append(TerminalText.user_message_off);
                if (!lines[index - 1].inside) try document.append("\n");
            }
        }

        fn shown(lines: []const Line, out: []Shown) []Shown {
            for (lines, out[0..lines.len]) |line, *value| value.* = .{ .id = line.id, .cells = @intCast(line.text.len) };
            return out[0..lines.len];
        }

        /// Byte offset of line `index` in the text `write` leaves.
        fn offset(lines: []const Line, index: usize) usize {
            var at: usize = 0;
            for (lines[0..index]) |line| at += line.text.len + 1;
            return at;
        }
    };
    const Check = struct {
        const band_colour: vaxis.Color = .{ .index = 8 };

        /// The span the line at `offset` tints on its first drawn row of a 160-cell pane; empty when it draws no bubble.
        fn band(document: anytype, offset: usize) Span {
            var cells: [160 * 2]vaxis.Cell = @splat(.{});
            var screen: vaxis.Screen = .{ .width = 160, .height = 2, .width_method = .unicode, .buf = &cells };
            const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 160, .height = 2, .screen = &screen };
            _ = document.draw(window, .{ .offset = offset }, true, true, .{ .bg = .{ .index = 1 } }, .{ .user_band = band_colour });
            var first: ?u16 = null;
            var width: u16 = 0;
            for (0..160) |column| if (std.meta.eql(screen.readCell(@intCast(column), 0).?.style.bg, band_colour)) {
                if (first == null) first = @intCast(column);
                width += 1;
            };
            return .{ .x = first orelse 0, .width = width };
        }

        /// Every line of `document` draws the bubble of its message's widest line in `shown`, both from the widths
        /// measured when its text settled and from a walk of its lines in an unsettled copy.
        fn bubbles(document: anytype, shown: []const Shown) !void {
            try testing.expect(!document.escapeOwed());
            var walked = document.*;
            walked.escaped = null;
            var line: ?usize = if (document.text().len == 0) null else 0;
            var index: usize = 0;
            while (line) |offset| : ({
                line = document.nextLine(offset);
                index += 1;
            }) {
                if (index >= shown.len) return error.TestUnexpectedResult;
                errdefer std.debug.print("line {d} at {d}: \"{s}\"\n", .{ index, offset, document.text()[offset..document.lineEnd(offset)] });
                const expected: Span = if (shown[index].id) |id| expected: {
                    var first = index;
                    while (first > 0 and shown[first - 1].id == id) first -= 1;
                    var widest: u16 = 0;
                    for (shown[first..]) |other| {
                        if (other.id != id) break;
                        widest = @max(widest, other.cells);
                    }
                    break :expected box(160, widest).band;
                } else .{ .x = 0, .width = 0 };
                try testing.expectEqual(expected, band(document, offset));
                try testing.expectEqual(expected, band(&walked, offset));
            }
            try testing.expectEqual(shown.len, index);
        }
    };
    const Fill = struct {
        source: []const u8,
        styles: []const RetainedStyle,
        fn write(self: @This(), bytes: []u8, styles: []RetainedStyle) void {
            @memcpy(bytes, self.source);
            @memcpy(styles, self.styles);
        }
    };
    const Long = Sized(4096, true);
    var shown_buffer: [192]Shown = undefined;
    var prng: std.Random.DefaultPrng = .init(245);
    const random = prng.random();
    for (0..60) |_| {
        var model: Model = .{};
        model.generate(random, 0, 3000);
        const lines = model.entries();
        const document = try testing.allocator.create(Long);
        defer testing.allocator.destroy(document);

        // Written then settled, and again with its last message still open and then closed.
        document.* = .{};
        try Model.write(lines, document, true);
        try document.prepare();
        try Check.bubbles(document, Model.shown(lines, &shown_buffer));
        if (lines.len != 0 and lines[lines.len - 1].id != null) {
            document.* = .{};
            try Model.write(lines, document, false);
            try document.prepare();
            try Check.bubbles(document, Model.shown(lines, &shown_buffer));
            // Closing marks the last byte without changing the mark, so the settled widths stay current.
            try document.append(TerminalText.user_message_off);
            try Check.bubbles(document, Model.shown(lines, &shown_buffer));
            if (!lines[lines.len - 1].inside) {
                try document.append("\n");
                try document.prepare();
                try Check.bubbles(document, Model.shown(lines, &shown_buffer));
            }
        }

        // Retained between two line starts, and with its front discarded.
        if (lines.len >= 2) {
            const from = random.uintLessThan(usize, lines.len);
            const to = random.intRangeAtMost(usize, from + 1, lines.len);
            document.* = .{};
            try Model.write(lines, document, true);
            try document.prepare();
            document.retain(Model.offset(lines, from), Model.offset(lines, to));
            try Check.bubbles(document, Model.shown(lines[from..to], &shown_buffer));
            document.* = .{};
            try Model.write(lines, document, true);
            try document.prepare();
            document.discardFront(Model.offset(lines, from));
            try document.prepare();
            try Check.bubbles(document, Model.shown(lines[from..], &shown_buffer));
        }

        // Whole entries of a second document spliced over whole entries of the first, and that document prepended.
        var other: Model = .{};
        other.generate(random, 1000, 900);
        const others = other.entries();
        const source = try testing.allocator.create(Long);
        defer testing.allocator.destroy(source);
        source.* = .{};
        try Model.write(others, source, true);
        try source.prepare();
        {
            var from = random.uintAtMost(usize, lines.len);
            while (from > 0 and from < lines.len and lines[from].id != null and lines[from - 1].id == lines[from].id) from -= 1;
            var to = random.intRangeAtMost(usize, from, lines.len);
            while (to < lines.len and to > 0 and lines[to].id != null and lines[to - 1].id == lines[to].id) to += 1;
            var added_from = random.uintAtMost(usize, others.len);
            while (added_from > 0 and added_from < others.len and others[added_from].id != null and others[added_from - 1].id == others[added_from].id) added_from -= 1;
            const added_to = others.len;
            document.* = .{};
            try Model.write(lines, document, true);
            try document.prepare();
            const added_start = Model.offset(others, added_from);
            const added_end = Model.offset(others, added_to);
            document.splice(Model.offset(lines, from), Model.offset(lines, to), added_end - added_start, Fill{ .source = source.bytes[added_start..added_end], .styles = source.styles[added_start..added_end] }, Fill.write);
            var spliced: [192]Line = undefined;
            const kept = lines[0..from].len;
            @memcpy(spliced[0..kept], lines[0..from]);
            @memcpy(spliced[kept..][0 .. added_to - added_from], others[added_from..added_to]);
            @memcpy(spliced[kept + added_to - added_from ..][0 .. lines.len - to], lines[to..]);
            try Check.bubbles(document, Model.shown(spliced[0 .. kept + added_to - added_from + lines.len - to], &shown_buffer));
        }
        {
            document.* = .{};
            try Model.write(lines, document, true);
            try document.prepare();
            _ = try document.prepend(source, .{ .width = 160, .method = .unicode }, 20);
            var joined: [192]Line = undefined;
            @memcpy(joined[0..others.len], others);
            @memcpy(joined[others.len..][0..lines.len], lines);
            try Check.bubbles(document, Model.shown(joined[0 .. others.len + lines.len], &shown_buffer));
        }

        // Each line copied out in turn, with a tail on it, over a written message and then over the line copied before.
        document.* = .{};
        try Model.write(lines, document, true);
        try document.prepare();
        var copy: Sized(512, true) = .{};
        try copy.append(TerminalText.user_message_on ++ "wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww" ++ TerminalText.user_message_off ++ "\n");
        try copy.prepare();
        try Check.bubbles(&copy, &.{.{ .id = 0, .cells = 90 }});
        for (lines, 0..) |_, index| {
            const start = Model.offset(lines, index);
            copy.copyLine(document, start, document.lineEnd(start), &.{ " · ", "r" });
            const cells: u16 = @intCast(lines[index].text.len + 4);
            // The copied line leaves its newline behind, so an empty sent line keeps no sent byte.
            const id = if (lines[index].text.len == 0) null else lines[index].id;
            try Check.bubbles(&copy, &.{.{ .id = id, .cells = cells }});
        }
    }

    // A full document drops whole graphemes from its front, splitting a line, and an escape rewrites a control byte.
    var model: Model = .{};
    model.generate(random, 0, 3000);
    const lines = model.entries();
    var small: Sized(1024, true) = .{};
    try Model.write(lines, &small, true);
    try small.prepare();
    const dropped: usize = @intCast(small.origin);
    var first: usize = 0;
    while (Model.offset(lines, first + 1) <= dropped) first += 1;
    var resident: [96]Shown = undefined;
    const shown = Model.shown(lines[first..], &resident);
    shown[0].cells -= @intCast(@min(shown[0].cells, dropped - Model.offset(lines, first)));
    if (shown[0].id != null and shown[0].cells == 0 and !lines[first].inside and (first + 1 == lines.len or lines[first + 1].id != lines[first].id)) shown[0].id = null;
    try Check.bubbles(&small, shown);

    var escaped: Sized(1024, true) = .{};
    const control = "\x01xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    try escaped.append(TerminalText.user_message_on ++ control ++ "\nyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy" ++ TerminalText.user_message_off ++ "\n");
    try escaped.prepare();
    var cluster: display_text.Cluster = .{ .raw = "\x01", .method = escaped.width_method };
    var control_cells: u16 = 0;
    while (cluster.next()) |piece| control_cells += piece.cells;
    try Check.bubbles(&escaped, &.{ .{ .id = 0, .cells = control_cells + 60 }, .{ .id = 0, .cells = 59 } });
}
