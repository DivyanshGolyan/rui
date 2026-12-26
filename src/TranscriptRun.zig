const std = @import("std");
const vaxis = @import("vaxis");
const TerminalText = @import("TerminalText.zig");
const session_id = @import("session_id.zig");
const Run = @This();

bytes: []const u8,
styles: []const RetainedStyle,
origin: u64,

pub fn slice(self: Run, from: usize, to: usize) Run {
    return .{ .bytes = self.bytes[from..to], .styles = if (self.styles.len == 0) &.{} else self.styles[from..to], .origin = self.origin + from };
}

pub const Colours = struct {
    quiet: vaxis.Color = .default,
    user: vaxis.Color = .default,
    attention: vaxis.Color = .default,
    failure: vaxis.Color = .default,
    band: vaxis.Color = .default,
    user_band: vaxis.Color = .default,
    well: vaxis.Color = .default,
    selection: vaxis.Color = .default,
    no_depth: bool = false,
};

pub const RetainedStyle = u16;

pub const user_bit: RetainedStyle = 1 << 6;
pub const summary_bit: RetainedStyle = 1 << 7;
pub const body_bit: RetainedStyle = 1 << 8;
pub const user_message_bit: RetainedStyle = 1 << 10;
pub const leader_bit: RetainedStyle = 1 << 9;
pub const quoted_bit: RetainedStyle = 1 << 15;

pub const foreground_mask: RetainedStyle = 0b111 << 3;
pub const code_index: u8 = 5;
pub const linked_index: u8 = 6;
pub const address_index: u8 = 7;

pub fn foregroundIndex(value: RetainedStyle) u8 {
    return @intCast((value & foreground_mask) >> 3);
}

const code = @as(RetainedStyle, code_index) << 3;
const role_mask = user_bit | summary_bit;
const markdown_code = code | summary_bit;

pub fn messageRole(value: RetainedStyle) enum { plain, quiet, sidenote, summary, inline_code, code_block } {
    return switch (value & role_mask) {
        user_bit => .quiet,
        summary_bit => if (foregroundIndex(value) == code_index) .inline_code else .sidenote,
        role_mask => if (foregroundIndex(value) == code_index) .code_block else .summary,
        else => .plain,
    };
}

pub fn withTone(value: RetainedStyle, tone: TerminalText.CodeTone) RetainedStyle {
    return (value & ~(foreground_mask | 7)) | markdown_code | user_bit | @backingInt(tone);
}

pub fn withInlineCode(value: RetainedStyle) RetainedStyle {
    return (value & ~(foreground_mask | user_bit)) | markdown_code;
}

pub fn codeTone(value: RetainedStyle) ?TerminalText.CodeTone {
    if (messageRole(value) != .code_block) return null;
    return @fromBackingInt(@as(u2, @truncate(value)));
}

pub fn isLinked(value: RetainedStyle) bool {
    const index = foregroundIndex(value);
    return index == linked_index or (value & 4 != 0 and ((index >= 1 and index <= 4) or messageRole(value) == .inline_code));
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
    if (codeTone(value)) |tone| return .{
        .bold = tone == .keyword,
        .foreground = if (colour) switch (tone) {
            .plain => null,
            .keyword => .user,
            .literal => .attention,
            .comment => .quiet,
        } else null,
    };
    const sent_body = value & (body_bit | user_message_bit) == body_bit | user_message_bit;
    const role = messageRole(value);
    const quiet = colour and (sent_body or role == .quiet or role == .summary or role == .sidenote);
    return .{
        .bold = value & 1 != 0 or (!colour and role == .inline_code),
        .quiet = quiet,
        .italic = value & 2 != 0 and (role == .inline_code or sent_body or value & (user_bit | user_message_bit) == 0),
        .underline = value & 4 != 0,
        .foreground = if (colour) switch (index) {
            1 => .attention,
            2 => .quiet,
            3 => .failure,
            4 => .user,
            code_index => if (role == .inline_code) .user else null,
            else => null,
        } else null,
    };
}

fn tableMark(value: RetainedStyle) ?TerminalText.TableMark {
    return if (value & (quoted_bit | leader_bit) == quoted_bit) @fromBackingInt(@intCast(@as(u2, @truncate(value)))) else null;
}

pub fn mark(self: Run, position: usize) ?TerminalText.TableMark {
    if (position >= self.styles.len) return null;
    return tableMark(self.styles[position]);
}

pub fn address(self: Run, position: usize) []const u8 {
    if (!isLinked(self.styles[position])) return "";
    var end = position;
    while (end > 0 and isLinked(self.styles[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and foregroundIndex(self.styles[start - 1]) == address_index) start -= 1;
    if (start == 0 and self.origin != 0) return "";
    return self.bytes[start..end];
}

pub fn hidden(self: Run, position: usize) bool {
    return self.styles.len != 0 and foregroundIndex(self.styles[position]) == address_index;
}

pub fn segment(self: Run, at: usize, text: []const u8, colour: bool, plain: vaxis.Style, colours: Colours) vaxis.Cell.Segment {
    return .{ .text = text, .style = self.segmentStyle(at, colour, plain, colours), .link = self.cellLink(at) };
}

fn cellLink(self: Run, position: usize) vaxis.Cell.Hyperlink {
    if (self.styles.len == 0) return .{};
    const uri = self.address(position);
    if (!std.mem.startsWith(u8, uri, TerminalText.session_link)) return .{ .uri = uri };
    return .{ .params = session_id.fromLink(uri) orelse "" };
}

fn segmentStyle(self: Run, position: usize, colour: bool, plain: vaxis.Style, colours: Colours) vaxis.Style {
    if (self.styles.len == 0) return plain;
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
        .bg = if (colour and messageRole(self.styles[position]) == .inline_code) colours.band else plain.bg,
        .reverse = plain.reverse,
        .dim = plain.dim,
    };
}
