const std = @import("std");
const TerminalText = @import("TerminalText.zig");

pub const RetainedStyle = u16;

const user_bit: RetainedStyle = 1 << 6;
const summary_bit: RetainedStyle = 1 << 7;
pub const body_bit: RetainedStyle = 1 << 8;
pub const user_message_bit: RetainedStyle = 1 << 10;
pub const leader_bit: RetainedStyle = 1 << 9;
pub const user_start_bit: RetainedStyle = 1 << 11;
pub const user_end_bit: RetainedStyle = 1 << 12;
pub const full_width_bit: RetainedStyle = 1 << 13;
pub const tiles_bit: RetainedStyle = 1 << 14;
pub const quoted_bit: RetainedStyle = 1 << 15;

pub const foreground_mask: RetainedStyle = 0b111 << 3;
pub const code_index: u8 = 5;
pub const linked_index: u8 = 6;
pub const address_index: u8 = 7;

pub fn foregroundIndex(value: RetainedStyle) u8 {
    return @intCast((value & foreground_mask) >> 3);
}

const code_bits = @as(RetainedStyle, code_index) << 3;
const role_mask = user_bit | summary_bit;
const markdown_code = code_bits | summary_bit;

pub fn messageRole(value: RetainedStyle) enum { plain, quiet, sidenote, summary, inline_code, code_block } {
    return switch (value & role_mask) {
        user_bit => .quiet,
        summary_bit => if (foregroundIndex(value) == code_index) .inline_code else .sidenote,
        role_mask => if (foregroundIndex(value) == code_index) .code_block else .summary,
        else => .plain,
    };
}

fn withTone(value: RetainedStyle, tone: TerminalText.CodeTone) RetainedStyle {
    return (value & ~(foreground_mask | 7)) | markdown_code | user_bit | @backingInt(tone);
}

fn withInlineCode(value: RetainedStyle) RetainedStyle {
    return (value & ~(foreground_mask | user_bit)) | markdown_code;
}

fn codeTone(value: RetainedStyle) ?TerminalText.CodeTone {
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

pub fn seamStyle(value: RetainedStyle) RetainedStyle {
    const structural = value & (body_bit | user_message_bit | user_start_bit | user_end_bit | full_width_bit | leader_bit | quoted_bit);
    if (codeTone(value) != null) return withTone(structural, .plain);
    if (foregroundIndex(value) == code_index and messageRole(value) != .inline_code) return structural | (value & foreground_mask);
    return structural;
}

const CodeEffect = union(enum) { none, user_start, user_end, tiles, table: TerminalText.TableMark };

pub fn applyCode(style: *RetainedStyle, code: []const u8) CodeEffect {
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
    inline for (std.enums.values(TerminalText.TableMark)) |mark| {
        if (eql(u8, code, mark.code())) return .{ .table = mark };
    }
    inline for (std.enums.values(TerminalText.CodeTone)) |tone| {
        if (eql(u8, code, tone.code())) {
            style.* = withTone(style.*, tone);
            return .none;
        }
    }
    if (eql(u8, code, TerminalText.tiles_on)) return .tiles;
    style.* = if (eql(u8, code, TerminalText.inline_code))
        withInlineCode(style.*)
    else if (eql(u8, code, TerminalText.leader_on))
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

const colour_codes = [_][]const u8{ "\x1b[33m", "\x1b[90m", "\x1b[91m", "\x1b[94m", "\x1b[40m" };

pub const escapes_capacity = 64;

pub fn escapes(value: RetainedStyle, buffer: *[escapes_capacity]u8) []const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    const tone = codeTone(value);
    const style = if (tone != null) value & ~@as(RetainedStyle, 7) else value;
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
    out.writeAll(switch (messageRole(style)) {
        .plain, .inline_code, .code_block => "",
        .quiet => "\x1b[2m",
        .sidenote => "\x1b[8m",
        .summary => "\x1b[2;8m",
    }) catch unreachable;
    const index = foregroundIndex(style);
    if (tone) |token| {
        out.writeAll(token.code()) catch unreachable;
    } else if (messageRole(style) == .inline_code) {
        out.writeAll(TerminalText.inline_code) catch unreachable;
    } else if (index != 0) out.writeAll(colour_codes[index - 1]) catch unreachable;
    return out.buffered();
}
