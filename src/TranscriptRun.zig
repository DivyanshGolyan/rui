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

const retained = @import("transcript_style.zig");
pub const RetainedStyle = retained.RetainedStyle;

fn tableMark(value: RetainedStyle) ?TerminalText.TableMark {
    return if (value & (retained.quoted_bit | retained.leader_bit) == retained.quoted_bit) @fromBackingInt(@intCast(@as(u2, @truncate(value)))) else null;
}

pub fn mark(self: Run, position: usize) ?TerminalText.TableMark {
    if (position >= self.styles.len) return null;
    return tableMark(self.styles[position]);
}

pub fn address(self: Run, position: usize) []const u8 {
    if (!retained.isLinked(self.styles[position])) return "";
    var end = position;
    while (end > 0 and retained.isLinked(self.styles[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and retained.foregroundIndex(self.styles[start - 1]) == retained.address_index) start -= 1;
    if (start == 0 and self.origin != 0) return "";
    return self.bytes[start..end];
}

pub fn hidden(self: Run, position: usize) bool {
    return self.styles.len != 0 and retained.foregroundIndex(self.styles[position]) == retained.address_index;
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
    const value = retained.cellStyle(self.styles[position], colour);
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
        .bg = if (colour and retained.messageRole(self.styles[position]) == .inline_code) colours.band else plain.bg,
        .reverse = plain.reverse,
        .dim = plain.dim,
    };
}
