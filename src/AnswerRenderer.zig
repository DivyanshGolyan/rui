const std = @import("std");
const TerminalText = @import("TerminalText.zig");
const MarkdownLink = @import("markdown_link.zig");
const citation_marker = @import("citation_marker.zig");
const session_id = @import("session_id.zig");
const gwidth = @import("terminal_width");
const display_text = @import("display_text.zig");
const Renderer = @This();

const prefix_limit = 128;
const span_limit = 256;
const fence_limit = 4096;
const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    code: bool = false,
    quiet: bool = false,
};
const InlineKind = enum { none, emphasis, strong, strong_emphasis, code };
const InlineRetention = enum { candidate, literal };
const InlineState = struct { kind: InlineKind, retention: InlineRetention };
/// What the handler observed, including whether this byte extends the opener or exceeds retention.
/// `opener` is a marker byte outside a run, `end` closes a run that renders, `flush` closes a run as literal text.
const InlineInput = union(enum) {
    opener: u8,
    byte: struct { continues_opener: bool, full: bool },
    end,
    flush,
};
/// `render` is performed by the handler before the state is applied; the others are performed by `applyInline`.
const InlineEffect = enum { open, promote, append, literal, overflow, unsupported_run, render, reset };
const InlineOutcome = struct { state: InlineState, effect: InlineEffect };
const Backticks = @import("markdown_code.zig");
const LinkEvent = enum { start_image, start_text, start_local, start_bare, start_autolink, close_text, open_target, local_literal, end };
const Link = enum {
    none,
    image_mark,
    text,
    text_closed,
    target,
    autolink,
    bare,
    local,
    local_literal,

    fn next(link: Link, event: LinkEvent) ?Link {
        return switch (event) {
            .start_image => if (link == .none) .image_mark else null,
            .start_text => if (link == .none or link == .image_mark) .text else null,
            .start_local => if (link == .none) .local else null,
            .start_bare => if (link == .none) .bare else null,
            .start_autolink => if (link == .none) .autolink else null,
            .close_text => if (link == .text) .text_closed else null,
            .open_target => if (link == .text_closed) .target else null,
            .local_literal => if (link == .local) .local_literal else null,
            .end => .none,
        };
    }
};
const Boundary = enum { word, prose, other };
const LinkMode = enum { normal, replay, bare_web, literal_ticks };
const LabelStyle = enum { none, link, image };

pub const Destination = display_text.Target;

out: *std.Io.Writer,
destination: Destination = .terminal,
colour: bool = true,
home: []const u8 = "",
prefix: [prefix_limit]u8 = undefined,
prefix_len: usize = 0,
span: [span_limit]u8 = undefined,
span_len: usize = 0,
inline_count: u3 = 0,
code_bytes: [span_limit / 8]u8 = @splat(0),
syntax_bytes: [span_limit / 8]u8 = @splat(0),
inline_kind: InlineKind = .none,
inline_retention: InlineRetention = .candidate,
backticks: Backticks = .{},
code_start: usize = 0,
emphasis_marker: u8 = undefined,
emphasis_run: u3 = 0,
emphasis_left: u8 = undefined,
prose_previous: u8 = ' ',
escape_next: bool = false,
literal_run: ?u8 = null,
fence: ?Fence = null,
fence_literal: bool = false,
held: [fence_limit]u8 = undefined,
paragraph_len: usize = 0,
paragraph_overflow: bool = false,
container_indent: usize = 0,
container_blank: bool = false,
table_len: usize = 0,
table_literal: bool = false,
table_header: bool = false,
link: Link = .none,
link_len: usize = 0,
link_destination: MarkdownLink.Destination = .{},
link_label: MarkdownLink.Label = .{},
link_text_end: usize = 0,
label_style: LabelStyle = .none,
boundary: Boundary = .prose,
fence_len: usize = 0,
fence_body_start: usize = 0,
fence_line_start: usize = 0,
fence_closer: Fence.Closer = .{},
line_style: bool = false,
active_style: Style = .{},
line_start: bool = true,
literal_line: bool = false,
terminal_text: TerminalText = .{ .mode = .multiline },
citations: citation_marker.Filter = .{},

pub fn feed(self: *Renderer, bytes: []const u8) !void {
    var drawn: Drawn = .{ .renderer = self };
    for (bytes) |byte| try self.citations.feed(byte, &drawn);
}

const Drawn = struct {
    renderer: *Renderer,

    pub fn put(self: *Drawn, byte: u8) !void {
        try self.renderer.drawBytes(&.{byte});
    }
};

fn drawBytes(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| {
        if (self.table_len != 0) {
            if (self.held[self.table_len - 1] == '\n' and byte != '|') {
                try self.flushTable();
            } else if (self.table_len < self.held.len) {
                self.held[self.table_len] = byte;
                self.table_len += 1;
                continue;
            } else {
                if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_on);
                try self.literalBlock(self.held[0..self.table_len]);
                self.table_len = 0;
                self.table_literal = true;
            }
        }
        if (self.table_literal) {
            if (self.line_start and byte != '|') {
                if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
                self.table_literal = false;
            } else {
                try self.literalBlock(&.{byte});
                continue;
            }
        }
        if (self.line_start and self.prefix_len == 0 and self.fence == null and byte == '|') {
            try self.flushParagraph(false);
            self.container_indent = 0;
            self.held[0] = byte;
            self.table_len = 1;
            continue;
        }
        try self.markdownByte(byte);
    }
}

fn markdownByte(self: *Renderer, byte: u8) !void {
    if (self.fence != null) {
        try self.fencedByte(byte);
        return;
    }
    if (self.line_start) {
        if (byte != '\n' and self.prefix_len < prefix_limit) {
            self.prefix[self.prefix_len] = byte;
            self.prefix_len += 1;
            const prefix = self.prefix[0..self.prefix_len];
            if (prefix.len < 10 or (prefix.len < prefix_limit and (Fence.candidate(prefix) or Marker.parse(prefix) != null))) return;
            try self.flushPrefix(.held);
            return;
        }
        try self.flushPrefix(.line_end);
    }
    if (self.paragraph_len != 0) {
        try self.appendParagraph(&.{byte});
        self.line_start = byte == '\n';
        return;
    }
    if (byte == '\n') {
        try self.endProseLine();
        if (self.fence != null) {
            self.held[self.fence_len] = byte;
            self.fence_len += 1;
            self.fence_body_start = self.fence_len;
            self.fence_line_start = self.fence_len;
        } else try self.safe(byte);
        self.literal_line = false;
        self.line_start = true;
        return;
    }
    try self.prose(byte);
}

fn headingStyle(self: *Renderer, active: bool) !void {
    self.line_style = active;
    try self.transition(self.base());
}

fn endProseLine(self: *Renderer) !void {
    try self.finishProse();
    self.boundary = .prose;
    self.prose_previous = ' ';
    self.escape_next = false;
    self.literal_run = null;
    if (self.line_style) try self.headingStyle(false);
}

fn paragraphText(self: *Renderer, bytes: []const u8, heading: bool) !void {
    for (bytes) |byte| {
        if (heading and !self.line_style) {
            try self.headingStyle(true);
        }
        if (byte == '\n') {
            try self.endProseLine();
            try self.safe(byte);
        } else try self.prose(byte);
    }
}

fn flushParagraph(self: *Renderer, heading: bool) !void {
    // A heading's final line ending comes from its underline.
    const len = self.paragraph_len - @intFromBool(heading);
    if (len != 0) {
        // Inline links reuse held while rendering the committed paragraph.
        var storage: [fence_limit]u8 = undefined;
        @memcpy(storage[0..len], self.held[0..len]);
        try self.paragraphText(storage[0..len], heading);
    }
    self.paragraph_len = 0;
    self.paragraph_overflow = false;
}

fn appendParagraph(self: *Renderer, bytes: []const u8) !void {
    if (!self.paragraph_overflow and bytes.len <= self.held.len - self.paragraph_len) {
        @memcpy(self.held[self.paragraph_len..][0..bytes.len], bytes);
        self.paragraph_len += bytes.len;
    } else {
        if (!self.paragraph_overflow) {
            try self.flushParagraph(false);
            self.paragraph_overflow = true;
        }
        try self.paragraphText(bytes, false);
    }
}

pub fn finish(self: *Renderer) !void {
    var drawn: Drawn = .{ .renderer = self };
    try self.citations.finish(&drawn);
    if ((self.table_literal or self.fence_literal) and self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
    if (self.table_len != 0) try self.flushTable();
    if (self.line_start and self.prefix_len != 0) {
        try self.flushPrefix(.eof);
    }
    try self.flushParagraph(false);
    if (self.fence != null and !self.fence_literal) {
        if (self.fence_closer.matches(self.fence.?)) {
            try self.renderFenceBody();
        } else try self.literalBlock(self.held[0..self.fence_len]);
    }
    try self.finishProse();
    if (self.line_style) try self.transition(.{});
    try self.terminal_text.finish(self.out);
}

/// A full candidate streams literally. Newline and EOF both complete a marker line,
/// but only a newline can begin a fenced body.
fn flushPrefix(self: *Renderer, cause: enum { held, line_end, eof }) !void {
    if (!self.line_start) return;
    self.line_start = false;
    const prefix = self.prefix[0..self.prefix_len];
    self.prefix_len = 0;
    const content = std.mem.trimStart(u8, prefix, " \t");
    const indentation = prefix.len - content.len;
    if (content.len == 0) {
        try self.flushParagraph(false);
        self.container_blank = self.container_indent != 0;
        return self.safeSlice(prefix);
    }
    const nested = self.container_indent != 0 and (indentation >= self.container_indent or prefix[0] == '\t');
    if (self.container_blank and !nested) self.container_indent = 0;
    self.container_blank = false;
    if (Fence.candidate(prefix)) {
        if (!nested) self.container_indent = 0;
        try self.flushParagraph(false);
        if (cause != .line_end) self.literal_line = true;
        if (!self.literal_line) if (Fence.open(prefix)) |fence| {
            @memcpy(self.held[0..prefix.len], prefix);
            self.fence_len = prefix.len;
            self.fence = fence;
            return;
        };
        self.literal_line = true;
    }
    if (self.literal_line) return self.safeSlice(prefix);
    if (Marker.parse(prefix)) |marker| {
        if (cause == .held) {
            try self.flushParagraph(false);
            self.literal_line = true;
            return self.safeSlice(prefix);
        }
        if (nested) return self.safeSlice(prefix);
        if (!marker.separated and (marker.marker == '-' or marker.marker == '=')) {
            if (self.paragraph_len != 0) return self.flushParagraph(true);
            if (self.paragraph_overflow) {
                self.paragraph_overflow = false;
                return self.safeSlice(prefix);
            }
        }
        if (marker.thematic()) {
            self.container_indent = 0;
            try self.flushParagraph(false);
            return self.safeSlice("───");
        }
    }
    var hashes: usize = 0;
    while (hashes < prefix.len and hashes < 6 and prefix[hashes] == '#') : (hashes += 1) {}
    if (hashes != 0 and hashes < prefix.len and prefix[hashes] == ' ') {
        try self.flushParagraph(false);
        self.container_indent = 0;
        try self.headingStyle(true);
        try self.proseSlice(prefix[hashes + 1 ..]);
        return;
    }
    var indent: usize = 0;
    while (indent < prefix.len and indent < 3 and prefix[indent] == ' ') : (indent += 1) {}
    var end = indent;
    if (end < prefix.len and std.mem.indexOfScalar(u8, "-*+", prefix[end]) != null) {
        end += 1;
    } else {
        while (end < prefix.len and end - indent < 5 and std.ascii.isDigit(prefix[end])) : (end += 1) {}
        if (end == indent or end >= prefix.len or prefix[end] != '.') end = indent else end += 1;
    }
    if (end > indent and end < prefix.len and prefix[end] == ' ') {
        try self.flushParagraph(false);
        if (!nested) self.container_indent = end + 1;
        const bullet = self.destination == .viewport and end - indent == 1 and std.mem.indexOfScalar(u8, "-*+", prefix[indent]) != null;
        try self.safeSlice(prefix[0..indent]);
        if (bullet) try self.out.writeAll(TerminalText.leader_on);
        try self.transition(.{ .bold = true });
        try self.safeSlice(prefix[indent..end]);
        if (bullet) try self.out.writeAll(TerminalText.leader_off);
        try self.transition(.{});
        try self.safeSlice(prefix[end .. end + 1]);
        try self.proseSlice(prefix[end + 1 ..]);
        return;
    }
    if (content[0] == '>') self.container_indent = 1;
    if (self.container_indent != 0 or indentation > 3 or prefix[0] == '\t') {
        try self.flushParagraph(false);
        return self.proseSlice(prefix);
    }
    try self.appendParagraph(prefix);
}

const Marker = struct {
    marker: u8,
    count: usize,
    separated: bool,

    fn parse(line: []const u8) ?Marker {
        const content = std.mem.trimEnd(u8, line[Fence.indentLength(line)..], " \t");
        if (content.len == 0 or std.mem.indexOfScalar(u8, "-*_=", content[0]) == null) return null;
        var count: usize = 0;
        for (content) |byte| {
            if (byte == content[0]) count += 1 else if (byte != ' ' and byte != '\t') return null;
        }
        return .{ .marker = content[0], .count = count, .separated = count != content.len };
    }

    fn thematic(self: Marker) bool {
        return self.marker != '=' and self.count >= 3;
    }
};

const Fence = struct {
    marker: u8,
    run: u8,
    indent: u2,

    fn indentLength(line: []const u8) u2 {
        var indent: u2 = 0;
        while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
        return indent;
    }

    fn candidate(line: []const u8) bool {
        const content = line[indentLength(line)..];
        return std.mem.startsWith(u8, content, "```") or std.mem.startsWith(u8, content, "~~~");
    }

    fn open(line: []const u8) ?Fence {
        if (line.len >= prefix_limit or !candidate(line)) return null;
        const indent = indentLength(line);
        const content = line[indent..];
        const marker = content[0];
        var run: u8 = 3;
        while (run < content.len and content[run] == marker) : (run += 1) {}
        if (marker == '`' and std.mem.indexOfScalar(u8, content[run..], '`') != null) return null;
        return .{ .marker = marker, .run = run, .indent = indent };
    }

    const Closer = struct {
        phase: enum { indent, run, trailing, invalid } = .indent,
        indent: u2 = 0,
        run: u8 = 0,

        fn push(self: *Closer, fence: Fence, byte: u8) void {
            switch (self.phase) {
                .indent => if (byte == ' ' and self.indent < 3) {
                    self.indent += 1;
                } else if (byte == fence.marker) {
                    self.phase = .run;
                    self.run = 1;
                } else {
                    self.phase = .invalid;
                },
                .run => if (byte == fence.marker) {
                    self.run = @min(self.run + 1, fence.run);
                } else if (self.matches(fence) and (byte == ' ' or byte == '\t')) {
                    self.phase = .trailing;
                } else {
                    self.phase = .invalid;
                },
                .trailing => if (byte != ' ' and byte != '\t') {
                    self.phase = .invalid;
                },
                .invalid => {},
            }
        }

        fn matches(self: Closer, fence: Fence) bool {
            return self.phase != .invalid and self.run == fence.run;
        }
    };
};

pub const LastCode = struct {
    pub const Range = struct { start: u64, length: u64 };

    line: [prefix_limit]u8 = undefined,
    line_len: usize = 0,
    offset: u64 = 0,
    line_start: u64 = 0,
    active: ?struct { body: u64, fence: Fence, closer: Fence.Closer = .{} } = null,
    last: ?Range = null,

    pub fn feed(self: *LastCode, bytes: []const u8) void {
        for (bytes) |byte| {
            self.offset += 1;
            if (byte != '\n') {
                if (self.active) |*active| {
                    active.closer.push(active.fence, byte);
                } else if (self.line_len < prefix_limit) {
                    self.line[self.line_len] = byte;
                    self.line_len += 1;
                }
                continue;
            }
            self.endLine(true);
            self.line_start = self.offset;
            self.line_len = 0;
        }
    }

    pub fn finish(self: *LastCode) ?Range {
        self.endLine(false);
        return self.last;
    }

    fn endLine(self: *LastCode, opens: bool) void {
        if (self.active) |*active| {
            if (active.closer.matches(active.fence)) {
                self.last = .{ .start = active.body, .length = (self.line_start - active.body) -| 1 };
                self.active = null;
            } else active.closer = .{};
        } else if (opens) {
            if (Fence.open(self.line[0..self.line_len])) |fence| self.active = .{ .fence = fence, .body = self.offset };
        }
    }
};

fn fencedByte(self: *Renderer, byte: u8) !void {
    const fence = self.fence.?;
    if (!self.fence_literal and self.fence_len == fence_limit) {
        if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_on);
        try self.literalBlock(self.held[0..self.fence_len]);
        self.fence_literal = true;
    }
    if (self.fence_literal) {
        try self.literalBlock(&.{byte});
    } else {
        self.held[self.fence_len] = byte;
        self.fence_len += 1;
    }
    if (byte != '\n') {
        self.fence_closer.push(fence, byte);
        return;
    }
    if (self.fence_closer.matches(fence)) {
        if (self.fence_literal) {
            if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
        } else try self.renderFenceBody();
        self.fence = null;
        self.fence_literal = false;
    }
    self.fence_closer = .{};
    self.fence_line_start = self.fence_len;
}

fn renderFenceBody(self: *Renderer) !void {
    try self.codeBlock(self.held[self.fence_body_start..self.fence_line_start], self.fence.?.indent);
}

fn flushTable(self: *Renderer) !void {
    var storage: [fence_limit]u8 = undefined;
    const length = self.table_len;
    @memcpy(storage[0..length], self.held[0..length]);
    self.table_len = 0;
    const bytes = storage[0..length];
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next().?;
    const separator = lines.next() orelse return self.replayProse(bytes);
    if (!tableSeparator(header, separator)) return self.replayProse(bytes);

    var widths: [fence_limit]u16 = @splat(0);
    lines.reset();
    var row: usize = 0;
    while (lines.next()) |line| : (row += 1) {
        if (row == 1 or line.len == 0) continue;
        var cells: Cells = .{ .line = line };
        var column: usize = 0;
        while (cells.next()) |cell| : (column += 1) {
            widths[column] = @max(widths[column], try self.tableCell(cell, false));
        }
    }
    if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_on);
    var start: usize = 0;
    row = 0;
    while (start < bytes.len) : (row += 1) {
        const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        if (row != 1) {
            self.table_header = row == 0;
            try self.transition(self.base());
            try self.safeSlice("  ");
            try self.transition(.{});
            var cells: Cells = .{ .line = bytes[start..end] };
            var column: usize = 0;
            while (cells.next()) |cell| : (column += 1) {
                const width = try self.tableCell(cell, true);
                if (!cells.done) {
                    try self.transition(self.base());
                    for (0..widths[column] - width + 2) |_| try self.safe(' ');
                    try self.transition(.{});
                }
            }
            self.table_header = false;
            if (end < bytes.len) try self.safe('\n');
            self.line_start = end < bytes.len;
        }
        start = end + 1;
    }
    if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
}

fn replayProse(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| try self.markdownByte(byte);
}

const Cells = struct {
    line: []const u8,
    at: usize = 1,
    done: bool = false,

    fn next(self: *Cells) ?[]const u8 {
        if (self.done) return null;
        const start = self.at;
        var escaped = false;
        while (self.at < self.line.len) {
            const byte = self.line[self.at];
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '`') {
                const suffix = self.line[self.at..];
                self.at += Backticks.matchingEnd(suffix) orelse Backticks.runWidth(suffix);
                continue;
            } else if (byte == '|') {
                const end = self.at;
                self.at += 1;
                self.done = std.mem.trim(u8, self.line[self.at..], " \t\r").len == 0;
                return std.mem.trim(u8, self.line[start..end], " \t\r");
            }
            self.at += 1;
        }
        self.done = true;
        return std.mem.trim(u8, self.line[start..], " \t\r");
    }
};

fn tableSeparator(header: []const u8, separator: []const u8) bool {
    if (separator.len == 0 or separator[0] != '|') return false;
    var heads: Cells = .{ .line = header };
    var cells: Cells = .{ .line = separator };
    while (cells.next()) |cell| {
        if (heads.next() == null) return false;
        var marks = cell;
        if (std.mem.startsWith(u8, marks, ":")) marks = marks[1..];
        if (std.mem.endsWith(u8, marks, ":")) marks = marks[0 .. marks.len - 1];
        if (marks.len == 0) return false;
        for (marks) |byte| if (byte != '-') return false;
    }
    return heads.next() == null;
}

fn tableCell(self: *Renderer, bytes: []const u8, forward: bool) !u16 {
    var measured: CellWidth = undefined;
    const output = self.out;
    measured.init(if (forward) output else null);
    self.out = &measured.writer;
    defer self.out = output;
    try self.transition(self.base());
    try self.proseSlice(bytes);
    try self.finishProse();
    try self.transition(.{});
    try self.terminal_text.finish(self.out);
    self.escape_next = false;
    self.literal_run = null;
    self.boundary = .prose;
    self.prose_previous = ' ';
    @memcpy(measured.bytes[measured.length..][0..2], "  ");
    return display_text.width(measured.bytes[0 .. measured.length + 2], self.destination) - 4;
}

const CellWidth = struct {
    writer: std.Io.Writer,
    output: ?*std.Io.Writer,
    bytes: [4 + fence_limit * TerminalText.max_bytes_per_byte]u8 = undefined,
    length: usize = 0,
    control: enum { text, escape, sgr, osc, osc_escape } = .text,

    fn init(self: *CellWidth, output: ?*std.Io.Writer) void {
        self.* = .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .output = output };
        @memcpy(self.bytes[0..2], "  ");
        self.length = 2;
    }

    fn consume(self: *CellWidth, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.output) |output| {
            var parts = std.mem.splitScalar(u8, bytes, '\t');
            try output.writeAll(parts.next().?);
            while (parts.next()) |part| {
                try output.writeByte(' ');
                try output.writeAll(part);
            }
        }
        for (bytes) |byte| switch (self.control) {
            .text => if (byte == 0x1b) {
                self.control = .escape;
            } else {
                std.debug.assert(self.length < self.bytes.len);
                self.bytes[self.length] = if (byte == '\t') ' ' else byte;
                self.length += 1;
            },
            .escape => self.control = if (byte == '[') .sgr else .osc,
            .sgr => if (byte == 'm') {
                self.control = .text;
            },
            .osc => if (byte == 0x1b) {
                self.control = .osc_escape;
            },
            .osc_escape => self.control = if (byte == '\\') .text else .osc,
        };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CellWidth = @fieldParentPtr("writer", writer);
        try self.consume(writer.buffered());
        writer.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.consume(bytes);
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.consume(last);
        return consumed + last.len * splat;
    }
};

fn codeBlock(self: *Renderer, bytes: []const u8, indent: u2) !void {
    const band = self.destination == .viewport and self.colour;
    if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_on);
    var start: usize = 0;
    while (start < bytes.len) {
        const end = if (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |at| at + 1 else bytes.len;
        if (band) try self.out.writeAll("\x1b[40m") else try self.safeSlice("  ");
        const line = bytes[start..end];
        try self.literalBlock(line[@min(indent, Fence.indentLength(line))..]);
        try self.terminal_text.finish(self.out);
        if (band) try self.out.writeAll("\x1b[0m");
        start = end;
    }
    if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
}

fn literalBlock(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| {
        try self.safe(byte);
        self.line_start = byte == '\n';
    }
}

fn proseSlice(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| try self.prose(byte);
}

fn prose(self: *Renderer, byte: u8) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    return self.proseWithLinks(byte, .normal);
}

fn proseWithLinks(self: *Renderer, byte: u8, mode: LinkMode) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    if (self.literal_line) return self.safe(byte);
    if (self.link != .none) return self.linkByte(byte);
    const before = self.boundary;
    self.boundary = boundaryAfter(byte);
    const previous = self.prose_previous;
    self.prose_previous = byte;
    if (byte != '`') try self.endBacktickRun();
    if (self.emphasis_run != 0 and byte != self.emphasis_marker) try self.endEmphasisRun(byte);
    if (self.isEmphasis() and self.inline_count == self.delimiterWidth() and byte != self.emphasis_marker and
        (self.emphasis_marker == '_' or self.inline_kind == .strong_emphasis) and
        !leftFlanking(self.emphasis_left, byte)) try self.flushLiteralSpan();
    if (self.literal_run) |marker| {
        if (byte == marker) return self.safe(byte);
        self.literal_run = null;
    }
    if (self.inline_kind == .none) {
        if (self.escapedBy(byte, true) or byte == '\\') return self.safe(byte);
        if (byte == '_' and !underscoreBoundary(previous)) {
            self.literal_run = '_';
            try self.safe(byte);
        } else if (byte == '*' or byte == '_' or (byte == '`' and mode != .literal_ticks)) {
            self.emphasis_left = previous;
            try self.applyInline(inlineNext(self.inlineState(), .{ .opener = byte }), byte);
        } else if (self.label_style == .none and ((mode != .bare_web and (byte == '[' or byte == '!')) or byte == '<' or (before != .word and (byte == 'h' or byte == 'H')) or
            (mode == .normal and before == .prose and (byte == '/' or byte == '~'))))
        {
            self.moveLink(switch (byte) {
                '[' => .start_text,
                '!' => .start_image,
                '<' => .start_autolink,
                '/', '~' => .start_local,
                else => .start_bare,
            });
            self.held[0] = byte;
            self.link_len = 1;
            self.link_label = .{};
        } else try self.safe(byte);
        return;
    }
    try self.inlineByte(byte, previous, mode == .literal_ticks);
}

/// Whether `byte` is escaped; an unescaped backslash escapes the next byte while `active`.
fn escapedBy(self: *Renderer, byte: u8, active: bool) bool {
    const was = active and self.escape_next;
    self.escape_next = active and !was and byte == '\\';
    return was;
}

fn inlineByte(self: *Renderer, byte: u8, previous: u8, literal_ticks: bool) !void {
    const escaped = self.escapedBy(byte, self.isEmphasis() and !self.backticks.active());
    if (escaped) self.emphasis_run = 0;

    const outcome = inlineNext(self.inlineState(), .{ .byte = .{
        .continues_opener = self.isEmphasis() and byte == self.emphasis_marker and self.inline_count == self.delimiterWidth(),
        .full = self.span_len == span_limit,
    } });
    if (outcome.effect == .promote or outcome.effect == .unsupported_run) return self.applyInline(outcome, byte);

    if (!escaped) {
        if (byte == '`' and !literal_ticks) {
            if (!self.backticks.active()) self.code_start = self.span_len;
            self.backticks.tick();
        } else if (self.isEmphasis() and !self.backticks.active() and byte == self.emphasis_marker) {
            if (self.emphasis_run == 0) self.emphasis_left = previous;
            if (self.emphasis_run < 4) self.emphasis_run += 1;
            if (self.emphasis_marker == '*' and self.emphasis_run > self.delimiterWidth()) {
                try self.flushLiteralSpan();
                self.literal_run = byte;
                return self.safe(byte);
            }
        }
    }
    try self.applyInline(outcome, byte);
}

fn endBacktickRun(self: *Renderer) !void {
    const oversized_opener = self.inline_kind == .code and self.backticks.width == 0 and self.backticks.run > span_limit;
    if (oversized_opener) return self.flushLiteralSpan();
    if (!self.backticks.endRun()) return;
    if (self.inline_kind == .code) return self.renderInline();
    if (self.inline_retention == .candidate) {
        const start = self.code_start;
        const width = self.backticks.width;
        const raw = self.span[start + width .. self.span_len - width];
        const content = Backticks.content(raw);
        const first = start + width + (raw.len - content.len) / 2;
        for (start..first) |i| setBit(&self.syntax_bytes, i, true);
        for (first..first + content.len) |i| setBit(&self.code_bytes, i, true);
        for (first + content.len..self.span_len) |i| setBit(&self.syntax_bytes, i, true);
    }
    self.backticks = .{};
}

fn renderInline(self: *Renderer) !void {
    const outcome = inlineNext(self.inlineState(), .end);
    if (outcome.effect == .render) try self.renderSpan();
    try self.applyInline(outcome, 0);
}

fn renderSpan(self: *Renderer) !void {
    const parent = self.base();
    if (self.inline_kind == .code) {
        const width = self.backticks.width;
        try self.transition(.{ .bold = parent.bold, .underline = parent.underline, .code = true, .quiet = parent.quiet });
        try self.safeSlice(Backticks.content(self.span[width .. self.span_len - width]));
        return self.transition(parent);
    }
    const marker_len: usize = self.delimiterWidth();
    const outer: Style = .{ .bold = parent.bold or marker_len >= 2, .italic = marker_len != 2, .underline = parent.underline, .quiet = parent.quiet };
    try self.renderRetained(outer, marker_len, self.span_len - marker_len);
    try self.transition(parent);
}

fn renderRetained(self: *Renderer, outer: Style, start: usize, end: usize) !void {
    try self.transition(outer);
    for (start..end) |i| {
        if (bit(&self.syntax_bytes, i)) {
            try self.transition(outer);
            continue;
        }
        var style = outer;
        style.code = bit(&self.code_bytes, i);
        try self.transition(style);
        try self.safe(self.span[i]);
    }
    try self.transition(outer);
}

fn base(self: *const Renderer) Style {
    return .{ .bold = self.line_style, .underline = self.label_style == .link, .quiet = self.table_header };
}

fn linkByte(self: *Renderer, byte: u8) !void {
    switch (self.link) {
        .none => unreachable,
        .autolink => {
            if (byte == '>') {
                const target = self.held[1..self.link_len];
                if (!TerminalText.linkTarget(target)) return self.dropLink(byte);
                self.releaseHeld(.end);
                try self.openTarget(.{ .address = target });
                try self.safeSlice(target);
                try self.finishLabel();
                self.prose_previous = '>';
                return;
            }
            if (addressEnds(byte) or self.link_len > TerminalText.max_link_bytes) return self.dropLink(byte);
        },
        .bare => {
            const scheme: []const u8 = if (self.link_len > 4 and self.held[4] == ':') "http://" else "https://";
            if (self.link_len == 4) {
                if (byte != ':' and std.ascii.toLower(byte) != 's') return self.dropLink(byte);
            } else if (self.link_len < scheme.len) {
                if (std.ascii.toLower(byte) != scheme[self.link_len]) return self.dropLink(byte);
            } else if (self.link_len == scheme.len and (byte == '/' or addressEnds(byte))) {
                return self.dropLink(byte);
            } else if (addressEnds(byte)) {
                try self.showBare();
                return self.prose(byte);
            } else if (self.link_len == TerminalText.max_link_bytes) return self.dropLink(byte);
        },
        .local => {
            if (localEnds(byte)) {
                try self.showLocal();
                return self.prose(byte);
            }
            if ((self.link_len == 1 and ((self.held[0] == '~' and byte != '/') or
                (self.held[0] == '/' and byte == '/'))) or self.link_len == TerminalText.max_link_bytes)
            {
                try self.literalLink(.local_literal);
                self.prose_previous = byte;
                return self.safe(byte);
            }
        },
        .local_literal => {
            if (localEnds(byte)) {
                self.moveLink(.end);
                self.boundary = .other;
                return self.prose(byte);
            }
            self.prose_previous = byte;
            return self.safe(byte);
        },
        .image_mark => if (byte == '[') {
            self.moveLink(.start_text);
        } else return self.dropLink(byte),
        .text => switch (self.link_label.push(@intCast(self.link_len), byte, self.held[0] == '!')) {
            .hold => {},
            .reject => return self.dropLink(byte),
            .complete => {
                if (self.link_len == 1) return self.dropLink(byte);
                self.moveLink(.close_text);
                self.link_text_end = self.link_len;
            },
        },
        .text_closed => if (byte == '(') {
            self.moveLink(.open_target);
            self.link_destination = .{};
        } else return self.dropLink(byte),
        .target => switch (self.link_destination.push(@intCast(self.link_len), byte)) {
            .hold => {},
            .reject => return self.dropLink(byte),
            .complete => |range| {
                if (self.held[0] == '!') return self.showText(null);
                var scratch: [fence_limit]u8 = undefined;
                const raw = self.held[range.start..range.end];
                const target = MarkdownLink.decode(raw, &scratch) orelse return self.dropLink(byte);
                if (self.markdownLocalParts(target)) |parts| return self.showText(Target{ .local = parts });
                if (TerminalText.linkTarget(target) or
                    (self.destination == .viewport and session_id.fromLink(target) != null)) return self.showText(Target{ .address = target });
                return self.dropLink(byte);
            },
        },
    }
    if (self.link_len == self.held.len) {
        if (self.link == .text) {
            try self.literalLink(.end);
            return self.prose(byte);
        }
        return self.dropLink(byte);
    }
    self.held[self.link_len] = byte;
    self.link_len += 1;
}

fn endLink(self: *Renderer) !void {
    var replayed_label = false;
    while (self.link != .none) {
        switch (self.link) {
            .bare => try self.showBare(),
            .local => try self.showLocal(),
            .local_literal => self.moveLink(.end),
            .text => {
                if (!replayed_label and self.link_label.hasOpenCode() and
                    std.mem.indexOf(u8, self.held[0..self.link_len], "](") != null)
                {
                    replayed_label = true;
                    try self.recoverLabel();
                } else try self.dropHeld(.bare_web);
            },
            else => try self.dropHeld(.replay),
        }
    }
}

fn recoverLabel(self: *Renderer) !void {
    var storage: [fence_limit]u8 = undefined;
    const bytes = storage[0..self.link_len];
    @memcpy(bytes, self.held[0..self.link_len]);
    self.releaseHeld(.end);
    for (bytes, 0..) |byte, index| {
        if (self.link == .text and byte == '`') self.link_label.useCodeLookahead(bytes[index..]);
        try self.proseWithLinks(byte, .replay);
    }
}

fn moveLink(self: *Renderer, event: LinkEvent) void {
    self.link = self.link.next(event).?;
}

fn releaseHeld(self: *Renderer, event: LinkEvent) void {
    self.moveLink(event);
    self.link_len = 0;
}

fn dropLink(self: *Renderer, byte: u8) !void {
    try self.dropHeld(.replay);
    try self.prose(byte);
}

fn dropHeld(self: *Renderer, mode: LinkMode) !void {
    const length = self.link_len;
    self.releaseHeld(.end);
    try self.safe(self.held[0]);
    self.boundary = boundaryAfter(self.held[0]);
    self.prose_previous = self.held[0];
    for (1..length) |index| {
        const byte = self.held[index];
        try self.proseWithLinks(byte, mode);
    }
}

fn showBare(self: *Renderer) !void {
    const end = trimmedEnd(self.held[0..self.link_len], "http://".len, ".,:;!?'\"*_~]");
    const address = self.held[0..end];
    if (!TerminalText.linkTarget(address)) return self.dropHeld(.replay);
    const length = self.link_len;
    self.releaseHeld(.end);
    try self.openTarget(.{ .address = address });
    try self.safeSlice(address);
    try self.finishLabel();
    self.prose_previous = self.held[end - 1];
    for (self.held[end..length]) |byte| try self.prose(byte);
}

fn trimmedEnd(bytes: []const u8, minimum: usize, punctuation: []const u8) usize {
    var end = bytes.len;
    var unopened = @as(isize, @intCast(std.mem.count(u8, bytes, ")"))) - @as(isize, @intCast(std.mem.count(u8, bytes, "(")));
    while (end > minimum) : (end -= 1) {
        const last = bytes[end - 1];
        if (last == ')' and unopened > 0) {
            unopened -= 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, punctuation, last) == null) break;
    }
    return end;
}

fn literalLink(self: *Renderer, event: LinkEvent) !void {
    const length = self.link_len;
    self.releaseHeld(event);
    try self.safeSlice(self.held[0..length]);
    self.boundary = boundaryAfter(self.held[length - 1]);
    self.prose_previous = self.held[length - 1];
}

fn showLocal(self: *Renderer) !void {
    const length = self.link_len;
    const end = trimmedEnd(self.held[0..length], 1, ".,:;!?'\"]");
    const path = self.held[0..end];
    const parts = self.localParts(path) orelse return self.literalLink(.end);
    self.releaseHeld(.end);
    try self.openTarget(.{ .local = parts });
    try self.safeSlice(path);
    try self.finishLabel();
    self.prose_previous = self.held[end - 1];
    for (self.held[end..length]) |byte| try self.prose(byte);
}

const LocalParts = struct { home: []const u8, tail: []const u8 };

fn localParts(self: *const Renderer, path: []const u8) ?LocalParts {
    if (path.len == 0) return null;
    const tilde = path[0] == '~';
    if (path.len <= @as(usize, if (tilde) 2 else 1) or !validPath(path, tilde)) return null;
    var home = if (tilde) self.home else "";
    if (tilde and !validPath(home, false)) return null;
    while (home.len > 0 and home[home.len - 1] == '/') home = home[0 .. home.len - 1];
    const tail = if (tilde) path[1..] else path;
    const home_bytes = encodedSize(home) orelse return null;
    const tail_bytes = encodedSize(tail) orelse return null;
    if ("file://".len + home_bytes + tail_bytes > TerminalText.max_link_bytes) return null;
    return .{ .home = home, .tail = tail };
}

fn markdownLocalParts(self: *const Renderer, target: []const u8) ?LocalParts {
    var path = target;
    for (0..2) |_| {
        const colon = std.mem.lastIndexOfScalar(u8, path, ':') orelse break;
        const suffix = path[colon + 1 ..];
        if (suffix.len == 0) break;
        var digits = true;
        for (suffix) |byte| if (!std.ascii.isDigit(byte)) {
            digits = false;
            break;
        };
        if (!digits) break;
        path = path[0..colon];
    }
    return self.localParts(path);
}

fn validPath(path: []const u8, tilde: bool) bool {
    if (tilde) {
        if (!std.mem.startsWith(u8, path, "~/")) return false;
    } else if (path.len == 0 or path[0] != '/' or std.mem.startsWith(u8, path, "//")) return false;
    const view = std.unicode.Utf8View.init(path) catch return false;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |scalar| if (TerminalText.isControl(scalar)) return false;
    return true;
}

fn uriPlain(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-._~", byte) != null;
}

fn encodedSize(bytes: []const u8) ?usize {
    var size: usize = 0;
    for (bytes) |byte| {
        size += if (uriPlain(byte)) @as(usize, 1) else 3;
        if (size > TerminalText.max_link_bytes) return null;
    }
    return size;
}

fn writeEncoded(out: *std.Io.Writer, bytes: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (bytes) |byte| {
        if (uriPlain(byte)) try out.writeByte(byte) else try out.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] });
    }
}

fn boundaryAfter(byte: u8) Boundary {
    if (std.ascii.isAlphanumeric(byte) or byte >= 0x80) return .word;
    if (std.ascii.isWhitespace(byte) or std.mem.indexOfScalar(u8, "(<'\"[", byte) != null) return .prose;
    return .other;
}

fn localEnds(byte: u8) bool {
    return byte == ' ' or byte == '\t' or std.mem.indexOfScalar(u8, "<>\"`[", byte) != null;
}

fn showText(self: *Renderer, target: ?Target) !void {
    const text_start: usize = if (target == null) 2 else 1;
    const text_end = self.link_text_end;
    self.releaseHeld(.end);
    if (target) |link| try self.openTarget(link) else try self.setLabelStyle(.image);
    self.prose_previous = ' ';
    try self.showLabel(self.held[text_start..text_end]);
    try self.finishLabel();
    self.prose_previous = ')';
}

fn showLabel(self: *Renderer, bytes: []const u8) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        const byte = bytes[index];
        if (byte == '!') try self.endBacktickRun();
        if (byte == '!' and !self.escape_next and !self.backticks.active()) {
            if (MarkdownLink.imageAt(bytes[index..])) |image| {
                try self.showLabel(image.alt);
                index += image.end;
                continue;
            }
        }
        try self.prose(byte);
        index += 1;
    }
}

const Target = union(enum) { local: LocalParts, address: []const u8 };

fn openTarget(self: *Renderer, target: Target) !void {
    try self.terminal_text.finish(self.out);
    switch (target) {
        .local => |parts| {
            try self.out.writeAll(TerminalText.link_open ++ "file://");
            try writeEncoded(self.out, parts.home);
            try writeEncoded(self.out, parts.tail);
        },
        .address => |address| {
            try self.out.writeAll(TerminalText.link_open);
            try self.out.writeAll(address);
        },
    }
    try self.out.writeAll(TerminalText.link_end);
    try self.setLabelStyle(.link);
}

fn setLabelStyle(self: *Renderer, style: LabelStyle) !void {
    self.label_style = style;
    try self.transition(self.base());
}

fn finishLabel(self: *Renderer) !void {
    try self.flushSpan();
    self.escape_next = false;
    self.literal_run = null;
    const linked_label = self.label_style == .link;
    try self.setLabelStyle(.none);
    try self.terminal_text.finish(self.out);
    if (linked_label) try self.out.writeAll(TerminalText.link_close);
    self.boundary = .word;
}

fn addressEnds(byte: u8) bool {
    return byte <= ' ' or byte >= 0x7f or std.mem.indexOfScalar(u8, "<>\"`[", byte) != null;
}

fn transition(self: *Renderer, requested: Style) !void {
    if (std.meta.eql(self.active_style, requested)) return;
    try self.terminal_text.finish(self.out);
    var previous = self.active_style;
    var next = requested;
    if (!self.colour) {
        previous.code = false;
        previous.quiet = false;
        next.code = false;
        next.quiet = false;
    }
    if (!std.meta.eql(previous, Style{})) try self.out.writeAll("\x1b[0m");
    if (next.bold) try self.out.writeAll("\x1b[1m");
    if (next.italic) try self.out.writeAll("\x1b[3m");
    if (next.underline) try self.out.writeAll("\x1b[4m");
    if (next.code) try self.out.writeAll("\x1b[94m") else if (next.quiet) try self.out.writeAll("\x1b[90m");
    self.active_style = requested;
}

fn bit(bits: *const [span_limit / 8]u8, index: usize) bool {
    return bits[index / 8] & (@as(u8, 1) << @intCast(index % 8)) != 0;
}

fn setBit(bits: *[span_limit / 8]u8, index: usize, value: bool) void {
    const mask = @as(u8, 1) << @intCast(index % 8);
    if (value) bits[index / 8] |= mask else bits[index / 8] &= ~mask;
}

/// The one decision table for an inline run. Handlers observe, call this, then `applyInline`.
fn inlineNext(state: InlineState, input: InlineInput) InlineOutcome {
    const ended: InlineState = .{ .kind = .none, .retention = .candidate };
    switch (input) {
        .opener => |byte| return .{
            .state = .{ .kind = if (byte == '`') .code else .emphasis, .retention = .candidate },
            .effect = .open,
        },
        .end => return .{ .state = ended, .effect = if (state.retention == .literal) .reset else .render },
        .flush => return .{ .state = ended, .effect = .reset },
        .byte => |b| {
            if (b.continues_opener) return switch (state.kind) {
                .emphasis => .{ .state = .{ .kind = .strong, .retention = state.retention }, .effect = .promote },
                .strong => .{ .state = .{ .kind = .strong_emphasis, .retention = state.retention }, .effect = .promote },
                .strong_emphasis => .{ .state = state, .effect = .unsupported_run },
                else => unreachable,
            };
            if (state.retention == .literal) return .{ .state = state, .effect = .literal };
            if (b.full) return .{ .state = .{ .kind = state.kind, .retention = .literal }, .effect = .overflow };
            return .{ .state = state, .effect = .append };
        },
    }
}

/// Stores the outcome's state, then performs its effect on `byte`. `render` is performed by the caller before this.
fn applyInline(self: *Renderer, outcome: InlineOutcome, byte: u8) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    self.inline_kind = outcome.state.kind;
    self.inline_retention = outcome.state.retention;
    switch (outcome.effect) {
        .open => {
            self.span_len = 0;
            self.inline_count = 0;
            self.emphasis_marker = byte;
            if (byte == '`') self.backticks.tick();
            self.countRun();
            self.spanAppend(byte);
        },
        .promote, .append => {
            self.countRun();
            self.spanAppend(byte);
        },
        .literal => {
            self.countRun();
            try self.safe(byte);
        },
        .overflow => {
            self.countRun();
            try self.safeSlice(self.span[0..self.span_len]);
            self.span_len = 0;
            try self.safe(byte);
        },
        .unsupported_run => {
            try self.flushSpan();
            self.literal_run = byte;
            try self.safe(byte);
        },
        .render, .reset => self.clearInlineRun(),
    }
}

fn inlineState(self: *const Renderer) InlineState {
    return .{ .kind = self.inline_kind, .retention = self.inline_retention };
}

fn countRun(self: *Renderer) void {
    if (self.inline_count < 4) self.inline_count += 1;
}

fn spanAppend(self: *Renderer, byte: u8) void {
    self.span[self.span_len] = byte;
    self.span_len += 1;
}

fn clearInlineRun(self: *Renderer) void {
    self.span_len = 0;
    self.inline_count = 0;
    self.inline_kind = .none;
    self.inline_retention = .candidate;
    self.backticks = .{};
    self.code_start = 0;
    self.emphasis_run = 0;
    self.escape_next = false;
    @memset(&self.code_bytes, 0);
    @memset(&self.syntax_bytes, 0);
}

fn finishProse(self: *Renderer) !void {
    try self.endLink();
    while (self.isEmphasis() and self.inline_retention == .candidate and !self.closesEmphasis(' ')) {
        const width = self.delimiterWidth();
        if (self.span_len <= width or std.mem.indexOfAny(u8, self.span[width..self.span_len], "[<") == null) break;
        var saved: [span_limit]u8 = undefined;
        const bytes = saved[0..self.span_len];
        @memcpy(bytes, self.span[0..self.span_len]);
        self.clearInlineRun();
        try self.safeSlice(bytes[0..width]);
        self.boundary = boundaryAfter(bytes[width - 1]);
        self.prose_previous = bytes[width - 1];
        try self.proseSlice(bytes[width..]);
        try self.endLink();
    }
    try self.flushSpan();
}

fn flushSpan(self: *Renderer) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    try self.endBacktickRun();
    while (self.backticks.active() and self.inline_retention == .candidate) try self.replayUnmatchedCode();
    if (self.emphasis_run != 0 and self.closesEmphasis(' ')) return self.renderInline();
    if (self.isEmphasis() and self.inline_retention == .candidate and
        !std.mem.allEqual(u8, &self.syntax_bytes, 0))
    {
        try self.renderRetained(self.base(), 0, self.span_len);
        return self.applyInline(inlineNext(self.inlineState(), .flush), 0);
    }
    try self.flushLiteralSpan();
}

/// At a line boundary an unmatched opener is literal. Replay only its retained suffix.
fn replayUnmatchedCode(self: *Renderer) !void {
    var storage: [span_limit]u8 = undefined;
    const end = self.span_len;
    const suffix = storage[self.code_start + self.backticks.width .. end];
    @memcpy(suffix, self.span[self.code_start + self.backticks.width .. end]);
    if (self.inline_kind == .code) {
        self.span_len = self.backticks.width;
        try self.flushLiteralSpan();
    } else {
        self.span_len = self.code_start + self.backticks.width;
        self.backticks = .{};
    }
    self.prose_previous = '`';
    self.boundary = boundaryAfter('`');
    var index: usize = 0;
    while (index < suffix.len) {
        const byte = suffix[index];
        if (byte == '`' and self.link == .none and !self.escape_next and !self.backticks.active() and
            Backticks.matchingEnd(suffix[index..]) == null)
        {
            const width = Backticks.runWidth(suffix[index..]);
            for (suffix[index..][0..width]) |tick| try self.proseWithLinks(tick, .literal_ticks);
            index += width;
        } else {
            try self.prose(byte);
            index += 1;
        }
    }
    try self.endLink();
    try self.endBacktickRun();
}

fn isEmphasis(self: *const Renderer) bool {
    return switch (self.inline_kind) {
        .emphasis, .strong, .strong_emphasis => true,
        .none, .code => false,
    };
}

fn delimiterWidth(self: *const Renderer) u3 {
    return switch (self.inline_kind) {
        .none, .code, .emphasis => 1,
        .strong => 2,
        .strong_emphasis => 3,
    };
}

fn endEmphasisRun(self: *Renderer, following: u8) !void {
    if (self.closesEmphasis(following)) return self.renderInline();
    self.emphasis_run = 0;
}

fn closesEmphasis(self: *const Renderer, following: u8) bool {
    if (self.emphasis_run != self.delimiterWidth()) return false;
    if (self.emphasis_marker == '*') {
        return self.inline_kind != .strong_emphasis or leftFlanking(following, self.emphasis_left);
    }
    return !std.ascii.isWhitespace(self.emphasis_left) and underscoreBoundary(following);
}

// The bounded renderer classifies ASCII neighbors and treats UTF-8 as text.
fn leftFlanking(previous: u8, following: u8) bool {
    return !std.ascii.isWhitespace(following) and
        (!std.ascii.isPunctuation(following) or underscoreBoundary(previous));
}

fn underscoreBoundary(byte: u8) bool {
    return std.ascii.isWhitespace(byte) or std.ascii.isPunctuation(byte);
}

fn flushLiteralSpan(self: *Renderer) !void {
    try self.safeSlice(self.span[0..self.span_len]);
    try self.applyInline(inlineNext(self.inlineState(), .flush), 0);
}

fn safeSlice(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| try self.safe(byte);
}

fn safe(self: *Renderer, byte: u8) !void {
    try self.terminal_text.feed(self.out, &.{byte});
}

test "outer code closer owns its complete run at retained and streaming bounds" {
    inline for (.{ 5, 254, 255 }) |payload| {
        inline for (.{ 1, 2, 17 }) |ticks| {
            inline for (.{ "", "\n", " then `ok`", "\n`ok`" }) |tail| {
                var input: [1 + payload + ticks + tail.len]u8 = undefined;
                input[0] = '`';
                @memset(input[1..][0..payload], 'x');
                @memset(input[1 + payload ..][0..ticks], '`');
                @memcpy(input[1 + payload + ticks ..], tail);
                var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer expected.deinit();
                const end = 1 + payload + ticks;
                const fresh_line = comptime tail.len > 0 and tail[0] == '\n';
                const next_span = comptime std.mem.endsWith(u8, tail, "`ok`");
                if (ticks == 1 and payload < 255) {
                    try expected.writer.writeAll("\x1b[94m");
                    try expected.writer.writeAll(input[1..][0..payload]);
                    try expected.writer.writeAll("\x1b[0m");
                } else if (ticks != 1 and payload == 5 and next_span and !fresh_line) {
                    try expected.writer.writeAll("\x1b[94m");
                    try expected.writer.writeAll(input[1 .. input.len - 4]);
                    try expected.writer.writeAll("\x1b[0mok`");
                    try expectSplitRendering(&input, expected.written());
                    continue;
                } else try expected.writer.writeAll(input[0..end]);
                if (comptime next_span and (ticks == 1 or fresh_line)) {
                    try expected.writer.writeAll(tail[0 .. tail.len - 4]);
                    try expected.writer.writeAll("\x1b[94mok\x1b[0m");
                } else try expected.writer.writeAll(tail);
                for (0..input.len + 1) |split| {
                    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
                    defer output.deinit();
                    var renderer: Renderer = .{ .out = &output.writer };
                    try renderer.feed(input[0..split]);
                    for (input[split..]) |byte| try renderer.feed(&.{byte});
                    try renderer.finish();
                    try std.testing.expectEqualStrings(expected.written(), output.written());
                    try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
                }
            }
        }
    }
}

test "overflow consumes only an exact closer before resuming inline markup" {
    const prefix = " ``" ++ @as([span_limit]u8, @splat('x'));
    try expectSplitRendering(prefix ++ "` **literal** ``` `` then `ok`", prefix ++ "` **literal** ``` `` then \x1b[94mok\x1b[0m");
}

test "provisional closer at exact and overflowing bounds owns all run bytes" {
    inline for (.{ "*", "**" }) |marker| {
        inline for (.{ 0, 1 }) |overflow| {
            inline for (.{ 0, 1 }) |extra_star| {
                const payload = span_limit - 2 * marker.len + overflow;
                const tail = marker ++ (if (extra_star == 1) "*" else "") ++ " then `ok`";
                var input: [marker.len + payload + tail.len]u8 = undefined;
                @memcpy(input[0..marker.len], marker);
                @memset(input[marker.len..][0..payload], 'a');
                @memcpy(input[marker.len + payload ..], tail);
                var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer expected.deinit();
                const fits = overflow == 0 and extra_star == 0;
                try expected.writer.writeAll(if (fits) (if (marker.len == 1) "\x1b[3m" else "\x1b[1m") else marker);
                for (0..payload) |_| try expected.writer.writeByte('a');
                try expected.writer.writeAll(if (fits) "\x1b[0m" else marker ++ (if (extra_star == 1) "*" else ""));
                try expected.writer.writeAll(" then \x1b[94mok\x1b[0m");
                for (0..input.len + 1) |split| {
                    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
                    defer output.deinit();
                    var renderer: Renderer = .{ .out = &output.writer };
                    try renderer.feed(input[0..split]);
                    for (input[split..]) |byte| try renderer.feed(&.{byte});
                    try renderer.finish();
                    try std.testing.expectEqualStrings(expected.written(), output.written());
                }
            }
        }
    }
}

test "long unsupported delimiter runs stream literally and recover locally" {
    inline for (.{ '*', '`' }) |marker| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed("text ");
        for (0..100_000) |_| try renderer.feed(&.{marker});
        try renderer.feed(" then **ok**");
        try renderer.finish();
        try std.testing.expectEqualStrings("text ", output.written()[0..5]);
        for (output.written()[5..100_005]) |byte| try std.testing.expectEqual(marker, byte);
        try std.testing.expectEqualStrings(" then \x1b[1mok\x1b[0m", output.written()[100_005..]);
        try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
    }
}

test "chunked subset, malformed markup and terminal controls" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .destination = .{ .viewport = .wcwidth }, .out = &output.writer };
    const input = "# Heading\n- *item* and `code`\n**bold**\n```zig\n  x\t= 1\n```\nunfinished *mark\n\\*literal*\n" ++
        "bad \x1b]2;title\x07 \r \x7f \xe2\x80\xae café\n";
    for (input) |byte| try renderer.feed(&.{byte});
    try renderer.finish();
    try std.testing.expectEqualStrings("\x1b[1mHeading\x1b[0m\n" ++ TerminalText.leader_on ++ "\x1b[1m-" ++ TerminalText.leader_off ++ "\x1b[0m \x1b[3mitem\x1b[0m and \x1b[94mcode\x1b[0m\n" ++
        "\x1b[1mbold\x1b[0m\n" ++ TerminalText.full_width_on ++ "\x1b[40m  x\t= 1\n\x1b[0m" ++ TerminalText.full_width_off ++ "unfinished *mark\n\\*literal*\n" ++
        "bad \\x1b]2;title\\x07 \\x0d \\x7f \\u202e café\n", output.written());
}

test "ordered markers retain complete bounded prefix across one-byte feeds" {
    for (0..4) |indent| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        for (0..indent) |_| try renderer.feed(" ");
        for ("12345. item\n") |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var expected: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&expected, "{s}\x1b[1m12345.\x1b[0m item\n", .{("   ")[0..indent]});
        try std.testing.expectEqualStrings(line, output.written());
    }
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    for ("   123456. item\n") |byte| try renderer.feed(&.{byte});
    try renderer.finish();
    try std.testing.expectEqualStrings("   123456. item\n", output.written());
}

test "bold candidate overflow preserves the first closing star" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    var input: [2 + 254 + 2 + 1]u8 = undefined;
    @memcpy(input[0..2], "**");
    @memset(input[2 .. 2 + 254], 'a');
    @memcpy(input[2 + 254 ..], "**\n");
    for (input) |byte| try renderer.feed(&.{byte});
    try renderer.finish();
    try std.testing.expectEqualSlices(u8, &input, output.written());
}

test "inline closing delimiter counts toward the 256-byte candidate bound" {
    inline for (.{
        .{ .marker = "*", .payload = 254, .style = "\x1b[3m", .fits = true },
        .{ .marker = "*", .payload = 255, .style = "\x1b[3m", .fits = false },
        .{ .marker = "`", .payload = 254, .style = "\x1b[94m", .fits = true },
        .{ .marker = "`", .payload = 255, .style = "\x1b[94m", .fits = false },
        .{ .marker = "**", .payload = 252, .style = "\x1b[1m", .fits = true },
        .{ .marker = "**", .payload = 253, .style = "\x1b[1m", .fits = false },
    }) |case| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        for (case.marker) |byte| try renderer.feed(&.{byte});
        for (0..case.payload) |_| try renderer.feed("a");
        for (case.marker) |byte| try renderer.feed(&.{byte});
        try renderer.finish();

        var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer expected.deinit();
        try expected.writer.writeAll(if (case.fits) case.style else case.marker);
        for (0..case.payload) |_| try expected.writer.writeByte('a');
        try expected.writer.writeAll(if (case.fits) "\x1b[0m" else case.marker);
        try std.testing.expectEqualSlices(u8, expected.written(), output.written());
    }
}

test "strong overflow boundaries retain their closer and resume after every closer split" {
    inline for (.{ 253, 254 }) |payload| {
        var input: [2 + 254 + "** then `ok`\n".len]u8 = undefined;
        @memcpy(input[0..2], "**");
        @memset(input[2 .. 2 + payload], 'a');
        @memcpy(input[2 + payload ..][0.."** then `ok`\n".len], "** then `ok`\n");
        const source = input[0 .. 2 + payload + "** then `ok`\n".len];
        for (2 + payload..2 + payload + 3) |split| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer };
            try renderer.feed(source[0..split]);
            try renderer.feed(source[split..]);
            try renderer.finish();

            var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer expected.deinit();
            try expected.writer.writeAll(source[0 .. 2 + payload]);
            try expected.writer.writeAll("** then \x1b[94mok\x1b[0m\n");
            try std.testing.expectEqualSlices(u8, expected.written(), output.written());
        }
    }
}

test "overlong closer stays literal rather than opening markup in the suffix" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("*");
    for (0..255) |_| try renderer.feed("a");
    try renderer.feed("*tail*\n");
    try renderer.finish();
    var expected: [1 + 255 + 7]u8 = undefined;
    expected[0] = '*';
    @memset(expected[1..256], 'a');
    @memcpy(expected[256..], "*tail*\n");
    try std.testing.expectEqualSlices(u8, &expected, output.written());
}

test "payload overflow does not turn its closer into an opener" {
    inline for (.{ .{ "*", 255 }, .{ "`", 255 }, .{ "**", 254 } }) |case| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed(case[0]);
        for (0..case[1]) |_| try renderer.feed("a");
        try renderer.feed(case[0]);
        try renderer.feed(" then *ok*\n");
        try renderer.finish();

        var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer expected.deinit();
        try expected.writer.writeAll(case[0]);
        for (0..case[1]) |_| try expected.writer.writeByte('a');
        try expected.writer.writeAll(case[0] ++ " then \x1b[3mok\x1b[0m\n");
        try std.testing.expectEqualSlices(u8, expected.written(), output.written());
    }
}

test "unclosed nested code stays literal and oversized emphasis preserves every byte" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("**before `unclosed**\n");
    try renderer.feed("**");
    for (0..span_limit - 2) |_| try renderer.feed("a");
    try renderer.feed("**\n");
    try renderer.finish();
    const recovered = "\x1b[1mbefore `unclosed\x1b[0m\n";
    try std.testing.expect(std.mem.startsWith(u8, output.written(), recovered ++ "**"));
    try std.testing.expectEqual(recovered.len + span_limit + 2 + 1, output.written().len);
    try std.testing.expect(std.mem.endsWith(u8, output.written(), "aa**\n"));
}

test "overflow closing backtick stays literal and later code resumes after outer closer" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("**`");
    for (0..span_limit - 2) |_| try renderer.feed("a");
    try renderer.feed("`** then `ok`\n");
    try renderer.finish();
    var expected: [span_limit + 32]u8 = undefined;
    @memcpy(expected[0..3], "**`");
    @memset(expected[3 .. span_limit + 1], 'a');
    @memcpy(expected[span_limit + 1 ..][0.."`** then \x1b[94mok\x1b[0m\n".len], "`** then \x1b[94mok\x1b[0m\n");
    try std.testing.expectEqualStrings(expected[0 .. span_limit + 1 + "`** then \x1b[94mok\x1b[0m\n".len], output.written());
}

test "overflow before nested opener preserves both abandoned delimiter pairs" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("**");
    for (0..span_limit - 2) |_| try renderer.feed("a");
    for ("`x`** then `ok`\n") |byte| try renderer.feed(&.{byte});
    try renderer.finish();

    var expected: [span_limit + "`x`** then ".len + "\x1b[94mok\x1b[0m\n".len]u8 = undefined;
    @memcpy(expected[0..2], "**");
    @memset(expected[2..span_limit], 'a');
    @memcpy(expected[span_limit..][0.."`x`** then ".len], "`x`** then ");
    @memcpy(expected[span_limit + "`x`** then ".len ..], "\x1b[94mok\x1b[0m\n");
    try std.testing.expectEqualStrings(&expected, output.written());
}

test "overflow recovery requires adjacent unescaped strong closer" {
    const suffix = "*\\*** then **ok**";
    var input: [span_limit + suffix.len]u8 = undefined;
    @memcpy(input[0..2], "**");
    @memset(input[2..span_limit], 'a');
    @memcpy(input[span_limit..], suffix);
    const rendered_suffix = "*\\*** then \x1b[1mok\x1b[0m";
    var expected: [span_limit + rendered_suffix.len]u8 = undefined;
    @memcpy(expected[0..span_limit], input[0..span_limit]);
    @memcpy(expected[span_limit..], rendered_suffix);
    for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try renderer.finish();
        try std.testing.expectEqualStrings(&expected, output.written());
    }
}

test "bounded complete top-level fences render literal deindented rows at every feed split" {
    const code_on = TerminalText.full_width_on ++ "\x1b[40m";
    const code_off = "\x1b[0m" ++ TerminalText.full_width_off;
    const row_break = "\x1b[0m\x1b[40m";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "   ```sh extra-info\n    echo `hello`\n   ```  \t\n`inline`\n", code_on ++ " echo `hello`\n" ++ code_off ++ "\x1b[94minline\x1b[0m\n" },
        .{ "   ```sh\n  echo hi\n   ```", code_on ++ "echo hi\n" ++ code_off },
        .{ "~~~~ example `quoted`\n~~~\n````\n    ~~~~\n~~~~ trailing\n ~~~~~ \t", code_on ++ "~~~\n" ++ row_break ++ "````\n" ++ row_break ++ "    ~~~~\n" ++ row_break ++ "~~~~ trailing\n" ++ code_off },
        .{ "````\nx\n```\n`````\n", code_on ++ "x\n" ++ row_break ++ "```\n" ++ code_off },
        .{ "```bad `info`\n# Next\n", "```bad `info`\n\x1b[1mNext\x1b[0m\n" },
        .{ "    ~~~bad indent\n# Next\n", "    ~~~bad indent\n\x1b[1mNext\x1b[0m\n" },
        .{ "~~~ pending\n# Literal\n", "~~~ pending\n# Literal\n" },
        .{ "~~~", "~~~" },
    };
    for (cases) |case| try expectRendered(case[0], case[1]);
}

test "oversized fence candidate is literal and does not enter code state" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("```zig");
    for (0..128) |_| try renderer.feed("x");
    try renderer.feed("\n# heading\n");
    try renderer.finish();
    const expected = "```zig" ++ @as([128]u8, @splat('x')) ++ "\n\x1b[1mheading\x1b[0m\n";
    try std.testing.expectEqualStrings(expected, output.written());
}

test "empty assistant content and empty fence add no text" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.finish();
    try std.testing.expectEqualStrings("", output.written());
    var fenced = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer fenced.deinit();
    var empty_fence: Renderer = .{ .out = &fenced.writer };
    try empty_fence.feed("```\n```\n");
    try empty_fence.finish();
    try std.testing.expectEqualStrings("", fenced.written());
}

test "oversized fences remain literal and later headings still render" {
    var overflow = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer overflow.deinit();
    var second: Renderer = .{ .out = &overflow.writer };
    try second.feed("```sh\n");
    for (0..fence_limit) |_| try second.feed("x");
    try second.feed("\n```\n# next\n");
    try second.finish();
    const expected = "```sh\n" ++ @as([fence_limit]u8, @splat('x')) ++ "\n```\n\x1b[1mnext\x1b[0m\n";
    try std.testing.expectEqualStrings(expected, overflow.written());
}

test "fence overflow mid-line cannot reinterpret a suffix as the closing line" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("~~~~sh\n");
    for (0..fence_limit - "~~~~sh\n".len) |_| try renderer.feed("x");
    try renderer.feed("~~~~\n~~~\n```\n# still code\n~~~~~ \t\n# next\n");
    try renderer.finish();
    const expected = "~~~~sh\n" ++ @as([fence_limit - "~~~~sh\n".len]u8, @splat('x')) ++ "~~~~\n~~~\n```\n# still code\n~~~~~ \t\n\x1b[1mnext\x1b[0m\n";
    try std.testing.expectEqualStrings(expected, output.written());
}

test "fence overflow immediately after a closing marker resumes markup" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    const opener = "```sh\n";
    const body_len = fence_limit - opener.len - "\n```".len;
    try renderer.feed(opener);
    for (0..body_len) |_| try renderer.feed("x");
    try renderer.feed("\n```\n# next\n");
    try renderer.finish();

    const tail = "\n```\n\x1b[1mnext\x1b[0m\n";
    var expected: [opener.len + body_len + tail.len]u8 = undefined;
    @memcpy(expected[0..opener.len], opener);
    @memset(expected[opener.len .. opener.len + body_len], 'x');
    @memcpy(expected[opener.len + body_len ..], tail);
    try std.testing.expectEqualStrings(&expected, output.written());
}

test "overflow and long lines continue without retaining history" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer };
    try renderer.feed("`open");
    for (0..100_000) |_| try renderer.feed("x");
    try renderer.feed("\nend");
    try renderer.finish();
    var expected: [100_009]u8 = undefined;
    @memcpy(expected[0..5], "`open");
    @memset(expected[5..100_005], 'x');
    @memcpy(expected[100_005..], "\nend");
    try std.testing.expectEqualSlices(u8, &expected, output.written());
    try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
}

test "sixteen MiB answer uses fixed parser and output storage" {
    var buffer: [4096]u8 = undefined;
    var discard = std.Io.Writer.Discarding.init(&buffer);
    var renderer: Renderer = .{ .out = &discard.writer };
    const chunk = @as([4096]u8, @splat('a'));
    for (0..4096) |_| try renderer.feed(&chunk);
    try renderer.finish();
    try std.testing.expectEqual(@as(u64, 16 * 1024 * 1024), discard.fullCount());
    try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
}

test "the last code block is the last complete fenced block" {
    const long_opener = "```" ++ @as([prefix_limit - 3]u8, @splat('a'));
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "Run:\n```sh\nzig build\n```\nthen\n```\nfirst\nsecond\n```\nDone.\n", "first\nsecond" },
        .{ "No code here.\n", null },
        .{ "```py\nunclosed\n", null },
        .{ "```a\nA\n```\n```b\nunclosed\n", "A" },
        .{ "```\nx\n```", "x" },
        .{ "  ```zig\n  code\n   ```\n", "  code" },
        .{ "```\n```\n", "" },
        .{ "```", null },
        .{ "````\nx\n```\n`````\n", "x\n```" },
        .{ "```a b\nx\n```\n", "x" },
        .{ "```a `b`\nx\n", null },
        .{ "    ~~~\nx\n", null },
        .{ " ~~~~ info `word`\n   raw\n~~~\n````\n~~~~ info\n ~~~~~ \t", "   raw\n~~~\n````\n~~~~ info" },
        .{ "~~~\nx\n" ++ @as([300]u8, @splat('~')) ++ " \t", "x" },
        .{ "```\nx\n```  \ny\n```\n", "x" },
        .{ long_opener ++ "\nx\n```\n", null },
        .{ long_opener[0 .. prefix_limit - 1] ++ "\nx\n```\n", "x" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |bytewise| {
            var code: LastCode = .{};
            if (bytewise) {
                for (0..case[0].len) |index| code.feed(case[0][index..][0..1]);
            } else code.feed(case[0]);
            const found = code.finish();
            if (case[1]) |expected| {
                const range = found.?;
                try std.testing.expectEqualStrings(expected, case[0][@intCast(range.start)..][0..@intCast(range.length)]);
            } else try std.testing.expect(found == null);
        }
    }
}

fn expectRendered(input: []const u8, expected: []const u8) !void {
    try expectRenderedHome(input, expected, "");
}

fn expectRenderedHome(input: []const u8, expected: []const u8, home: []const u8) !void {
    for (0..input.len + 1) |split| {
        if (!windowEdge(input, split)) continue;
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .home = home, .destination = .{ .viewport = .wcwidth } };
        try renderer.feed(input[0..split]);
        for (input[split..]) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        try std.testing.expectEqualStrings(expected, output.written());
    }
}

fn windowEdge(input: []const u8, split: usize) bool {
    const near = 8;
    if (input.len <= 512 or split % 61 == 0) return true;
    if (split <= near or input.len - split <= near) return true;
    for (split - near..split + near) |index| {
        if (input[index] != input[index + 1]) return true;
    }
    return false;
}

fn linked(comptime address: []const u8, comptime text: []const u8) []const u8 {
    return TerminalText.link_open ++ address ++ TerminalText.link_end ++ "\x1b[4m" ++ text ++ "\x1b[0m" ++ TerminalText.link_close;
}

fn visible(output: []const u8, shown: *std.Io.Writer) !void {
    var index: usize = 0;
    while (index < output.len) {
        if (std.mem.startsWith(u8, output[index..], "\x1b[")) {
            index = std.mem.indexOfScalarPos(u8, output, index, 'm').? + 1;
        } else if (std.mem.startsWith(u8, output[index..], TerminalText.link_open)) {
            index = std.mem.indexOfPos(u8, output, index, TerminalText.link_end).? + TerminalText.link_end.len;
        } else {
            try shown.writeByte(output[index]);
            index += 1;
        }
    }
}

test "SUI-167 an answer is drawn without the provider's citation markers" {
    const marker = "\u{e200}cite\u{e202}turn0search0\u{e202}turn0search1\u{e201}";
    const surrounds = [_][]const u8{
        "Zig is fast.{} Rust too.",
        "**Bold{}** and [a link{}](https://example.test/a)",
        "`code{}` text",
        "```\nfenced{}\n```\n",
        "| A |\n| --- |\n| b{} |\n",
    };
    for (surrounds) |template| {
        var with: [256]u8 = undefined;
        var without: [256]u8 = undefined;
        const marked = try replaceAll(&with, template, marker);
        const bare = try replaceAll(&without, template, "");
        var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer expected.deinit();
        var plain: Renderer = .{ .out = &expected.writer, .destination = .{ .viewport = .wcwidth } };
        try plain.feed(bare);
        try plain.finish();
        try expectRendered(marked, expected.written());
    }
    try expectRendered("a\u{e200}cite and \u{e200}cite\u{e202}turn0", "a\u{e200}cite and \u{e200}cite\u{e202}turn0");
}

fn replaceAll(buffer: []u8, template: []const u8, with: []const u8) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var rest = template;
    while (std.mem.find(u8, rest, "{}")) |at| {
        try writer.writeAll(rest[0..at]);
        try writer.writeAll(with);
        rest = rest[at + 2 ..];
    }
    try writer.writeAll(rest);
    return writer.buffered();
}

test "content_link_render SUI-26 link targets and labels" {
    {
        const entity = "&nGt;";
        const references: [682][entity.len]u8 = @splat(entity.*);
        const path = "/abc" ++ std.mem.asBytes(&references).*;
        var exact: [4096]u8 = undefined;
        const decoded = MarkdownLink.decode(path, &exact).?;
        try std.testing.expectEqual(exact.len, decoded.len);
        try std.testing.expectEqualStrings("/abc", decoded[0..4]);
        var expanded = std.mem.window(u8, decoded[4..], 6, 6);
        while (expanded.next()) |reference| try std.testing.expectEqualStrings("\u{226b}\u{20d2}", reference);
        try std.testing.expect(MarkdownLink.decode(path ++ entity, &exact) == null);
        try std.testing.expect(MarkdownLink.decode(path ++ "x", &exact) == null);

        const overflow = "[x](" ++ path ++ entity ++ ")";
        try expectRendered(overflow ++ " [next](/tmp/next)", overflow ++ " " ++ comptime linked("file:///tmp/next", "next"));
    }
    {
        try expectRendered("See [review](rui-session:k7m2qx).", "See " ++ comptime linked("rui-session:k7m2qx", "review") ++ ".");
        for ([_][]const u8{
            "[x](rui-session:k7m2q)",                          "[x](rui-session:k7m2qxx)",
            "[x](rui-session:K7M2QX)",                         "[x](rui-session:k7m2qx?x)",
            "[x](rui-session:k7m2qx#x)",                       "[x](rui-session:%6b7m2qx)",
            "[x](rui-session://k7m2qx)",                       "[x](rui-session:k7m2qi)",
            "`[x](rui-session:k7m2qx)`",                       "```\n[x](rui-session:k7m2qx)\n```",
            "\x1b]8;;rui-session:k7m2qx\x1b\\x\x1b]8;;\x1b\\", "rui-session:k7m2qx",
            "k7m2qx",
        }) |input| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .destination = .{ .viewport = .wcwidth } };
            for (input) |byte| try renderer.feed(&.{byte});
            try renderer.finish();
            try std.testing.expect(std.mem.indexOf(u8, output.written(), TerminalText.link_open ++ TerminalText.session_link) == null);
        }
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .destination = .terminal };
        try renderer.feed("[review](rui-session:k7m2qx)");
        try renderer.finish();
        try std.testing.expectEqualStrings("[review](rui-session:k7m2qx)", output.written());
    }
    {
        try expectRendered("See [github.com](https://github.com/a/b).", "See " ++ comptime linked("https://github.com/a/b", "github.com") ++ ".");
        try expectRendered("Zig 0.17 ([ziglang.org](https://ziglang.org/download/))\n", "Zig 0.17 (" ++ comptime linked("https://ziglang.org/download/", "ziglang.org") ++ ")\n");
        try expectRendered("[`main.zig`](https://x.dev/m) and [*a* b](http://y.dev/(1))", TerminalText.link_open ++ "https://x.dev/m" ++ TerminalText.link_end ++ "\x1b[4m\x1b[0m\x1b[4m\x1b[94mmain.zig\x1b[0m\x1b[4m\x1b[0m" ++ TerminalText.link_close ++ " and " ++
            TerminalText.link_open ++ "http://y.dev/(1)" ++ TerminalText.link_end ++ "\x1b[4m\x1b[0m\x1b[3m\x1b[4ma\x1b[0m\x1b[4m b\x1b[0m" ++ TerminalText.link_close);
        try expectRendered("# [Rui](https://r.dev)\n", "\x1b[1m" ++ TerminalText.link_open ++ "https://r.dev" ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4mRui\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "\x1b[0m\n");
    }
    {
        try expectRendered("Docs: https://ziglang.org/doc/, then", "Docs: " ++ comptime linked("https://ziglang.org/doc/", "https://ziglang.org/doc/") ++ ", then");
        try expectRendered("(see https://en.wikipedia.org/wiki/Zig_(language)).", "(see " ++ comptime linked("https://en.wikipedia.org/wiki/Zig_(language)", "https://en.wikipedia.org/wiki/Zig_(language)") ++ ").");
        try expectRendered("- HTTP://A.dev\nhttp://b.dev", TerminalText.leader_on ++ "\x1b[1m-" ++ TerminalText.leader_off ++ "\x1b[0m " ++ comptime linked("HTTP://A.dev", "HTTP://A.dev") ++ "\n" ++ linked("http://b.dev", "http://b.dev"));
    }
    {
        inline for (.{
            .{ "[a](src/a.zig)", false },  .{ "[a](ftp://x)", false },           .{ "[a](javascript:alert(1))", false },
            .{ "xhttps://y.dev", false },  .{ "http:/x https:// httpx", false }, .{ "[a] (https://x)", true },
            .{ "[](https://x)", true },    .{ "[a](https://x y)", true },        .{ "[a](https://x\nnext", true },
            .{ "[a\n](https://x)", true }, .{ "\\[a](https://x)", true },        .{ "https:/// https://. x", false },
        }) |case| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer };
            try renderer.feed(case[0]);
            try renderer.finish();
            errdefer std.debug.print("input={s} output={f}\n", .{ case[0], std.zig.fmtString(output.written()) });
            var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer shown.deinit();
            try visible(output.written(), &shown.writer);
            try std.testing.expectEqualStrings(case[0], shown.written());
            try std.testing.expectEqual(case[1], std.mem.indexOf(u8, output.written(), TerminalText.link_open) != null);
        }
        try expectRendered("See _private in [docs](/tmp/guide)", "See _private in " ++ comptime linked("file:///tmp/guide", "docs"));
        try expectRendered("See _private in [docs](/tmp/guide)\nnext", "See _private in " ++ comptime linked("file:///tmp/guide", "docs") ++ "\nnext");
        try expectRendered("[![badge](/img)](https://outer.dev)", comptime linked("https://outer.dev", "badge"));
        try expectRendered("[outer [oops](bad title)](/valid)", comptime linked("file:///valid", "outer [oops](bad title)"));
        try expectRendered("[[a]](https://x)", comptime linked("https://x", "[a]"));
        try expectRendered("[a [b](/uri)](/other)", "[a " ++ comptime linked("file:///uri", "b") ++ "](" ++ linked("file:///other", "/other") ++ ")");
        try expectRendered("[not a `link](/foo`)", "[not a \x1b[94mlink](/foo\x1b[0m)");
        try expectRendered("[foo`](/uri)`", "[foo\x1b[94m](/uri)\x1b[0m");
        try expectRendered("[label ` unmatched](/uri)", comptime linked("file:///uri", "label ` unmatched"));
        try expectRendered("[label `` mismatch `](/uri)", comptime linked("file:///uri", "label `` mismatch `"));
        try expectRendered("[review](rui-session&#58;k7m2qx)", comptime linked("rui-session:k7m2qx", "review"));
        try expectRendered("![alt](/tmp/a.png) ![alt](image.png)", "alt alt");
        try expectRendered("<https://example.org/a?b=x&c=y>", comptime linked("https://example.org/a?b=x&c=y", "https://example.org/a?b=x&c=y"));
        try expectRendered("[a](./b) [c](https://d.dev)", "[a](./b) " ++ comptime linked("https://d.dev", "c"));
        try expectRendered("[a](https://x\x1b)", "[a](" ++ comptime linked("https://x", "https://x") ++ "\\x1b)");
        try expectRendered("`https://x.dev` ok", "\x1b[94mhttps://x.dev\x1b[0m ok");
        try expectRendered("[a](https://x\nnext", "[a](" ++ comptime linked("https://x", "https://x") ++ "\nnext");
    }
    {
        const long = "https://" ++ @as([TerminalText.max_link_bytes]u8, @splat('a'));
        try expectRendered(long ++ " ok", long ++ " ok");
        const text = @as([fence_limit - "[](https://x)".len + 1]u8, @splat('a'));
        try expectRendered("[" ++ text ++ "](https://x)", comptime linked("https://x", &text));
        try expectRendered("[" ++ text ++ "a](https://x)", "[" ++ text ++ "a](" ++ comptime linked("https://x", "https://x") ++ ")");
        const closers = "https://a" ++ @as([2000]u8, @splat(')'));
        try expectRendered(closers ++ " ", comptime linked("https://a", "https://a") ++ @as([2000]u8, @splat(')')) ++ " ");
    }
    {
        try expectRendered("The report is at /tmp/report.md;", "The report is at " ++ comptime linked("file:///tmp/report.md", "/tmp/report.md") ++ ";");
    }
    {
        try expectRenderedHome("The report is at ~/code/personal/rui-implicit-state-machines.md;", "The report is at " ++ comptime linked("file:///Users/test/code/personal/rui-implicit-state-machines.md", "~/code/personal/rui-implicit-state-machines.md") ++ ";", "/Users/test");
        try expectRendered("(/tmp/a;b(c)). /tmp/x?y#z%q;", "(" ++ comptime linked("file:///tmp/a%3Bb%28c%29", "/tmp/a;b(c)") ++ "). " ++ linked("file:///tmp/x%3Fy%23z%25q", "/tmp/x?y#z%q") ++ ";");
        try expectRenderedHome("~/é🙂;", comptime linked("file:///home/a%20b%25%23%3F/%C3%A9%F0%9F%99%82", "~/é🙂") ++ ";", "/home/a b%#?/");
        try expectRenderedHome("~/x", comptime linked("file:///x", "~/x"), "/");
        try expectRenderedHome("~/x", comptime linked("file:///home/%C3%A9/x", "~/x"), "/home/é///");
    }
    {
        try expectRendered("/tmp/a:12 /tmp/a:12:3", comptime linked("file:///tmp/a%3A12", "/tmp/a:12") ++ " " ++ linked("file:///tmp/a%3A12%3A3", "/tmp/a:12:3"));
        inline for (.{ "", "relative", "//host/home", "/bad\xff", "/bad\x1b", "/bad\u{202e}" }) |home| {
            try expectRenderedHome("~/a; /tmp/a;", "~/a; " ++ comptime linked("file:///tmp/a", "/tmp/a") ++ ";", home);
        }
    }
    {
        inline for (.{
            "a/b x/tmp/a x~/a ./a ../a ~user/a //host/a ///tmp/a ftp://x/a httpx:/x file:///tmp/a",
            "[label](file:///tmp/a)",
            "\\/tmp/a \\~/a",
        }) |input| try expectRenderedHome(input, input, "/home/test");
        try expectRenderedHome("~user/a;/tmp/b //host/~/b /tmp/ok;", "~user/a;/tmp/b //host/~/b " ++ comptime linked("file:///tmp/ok", "/tmp/ok") ++ ";", "/home/test");
        try expectRenderedHome("`~/a` *~/b* **/tmp/c**\n```\n/tmp/d ~/e\n```\n", "\x1b[94m~/a\x1b[0m \x1b[3m~/b\x1b[0m \x1b[1m/tmp/c\x1b[0m\n" ++ TerminalText.full_width_on ++ "\x1b[40m/tmp/d ~/e\n\x1b[0m" ++ TerminalText.full_width_off, "/home/test");
        try expectRendered("[a](https://x y)", "[a](" ++ comptime linked("https://x", "https://x") ++ " y)");
    }
    {
        inline for (.{
            .{ "/tmp/a\xff;", "/tmp/a\\xff;" },
            .{ "/tmp/a\xc3;", "/tmp/a\\xc3;" },
            .{ "/tmp/a\x1b\\b;", "/tmp/a\\x1b\\b;" },
            .{ "/tmp/a\x7f;", "/tmp/a\\x7f;" },
            .{ "/tmp/a\u{0085};", "/tmp/a\\u0085;" },
            .{ "/tmp/a\u{202e};", "/tmp/a\\u202e;" },
            .{ "/tmp/a\u{2066};", "/tmp/a\\u2066;" },
        }) |case| try expectRendered(case[0] ++ " /tmp/ok;", case[1] ++ " " ++ comptime linked("file:///tmp/ok", "/tmp/ok") ++ ";");
    }
    {
        const prefix = "file:///home/a%20%C3%A9/";
        const body = @as([TerminalText.max_link_bytes - prefix.len]u8, @splat('a'));
        try expectRenderedHome("~/" ++ body ++ ";", comptime linked(prefix ++ body, "~/" ++ body) ++ ";", "/home/a é");
        try expectRenderedHome("~/" ++ body ++ "a; /tmp/ok", "~/" ++ body ++ "a; " ++ comptime linked("file:///tmp/ok", "/tmp/ok"), "/home/a é");
        const absolute = "/" ++ @as([TerminalText.max_link_bytes - "file:///".len]u8, @splat('a'));
        try expectRendered(absolute ++ ";", comptime linked("file://" ++ absolute, absolute) ++ ";");
        try expectRendered(absolute ++ "a;", absolute ++ "a;");
    }
    {
        const long = "/" ++ @as([TerminalText.max_link_bytes]u8, @splat('a')) ++ "/tmp/no;~/no";
        try expectRenderedHome(long ++ " /tmp/ok;", long ++ " " ++ comptime linked("file:///tmp/ok", "/tmp/ok") ++ ";", "/home/test");
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed("/");
        const chunk = @as([4096]u8, @splat('a'));
        for (0..32) |_| try renderer.feed(&chunk);
        try renderer.feed("/tmp/no /tmp/ok;");
        try renderer.finish();
        try std.testing.expectEqual(@as(u8, '/'), output.written()[0]);
        for (output.written()[1..][0 .. 32 * chunk.len]) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
        try std.testing.expectEqualStrings("/tmp/no " ++ comptime linked("file:///tmp/ok", "/tmp/ok") ++ ";", output.written()[1 + 32 * chunk.len ..]);
    }
    {
        try expectRendered("/tmp/report_;", comptime linked("file:///tmp/report_", "/tmp/report_") ++ ";");
        try expectRendered("/tmp/backup~;", comptime linked("file:///tmp/backup~", "/tmp/backup~") ++ ";");
        try expectRendered("/tmp/name*;", comptime linked("file:///tmp/name%2A", "/tmp/name*") ++ ";");
    }
    {
        try expectRenderedHome("/ ~/ /; ~/;", "/ ~/ /; ~/;", "/home/test");
    }
    {
        const cases = [_]struct { input: []const u8, home: []const u8, output: []const u8 }{
            .{ .input = "[here](~/é(a):2), [web](https://x) /tmp/z;", .home = "/home/test", .output = comptime linked("file:///home/test/%C3%A9%28a%29", "here") ++ ", " ++ linked("https://x", "web") ++ " " ++ linked("file:///tmp/z", "/tmp/z") ++ ";" },
            .{ .input = "[x](/tmp/a:12:3) [y](/tmp/a:abc)", .home = "", .output = comptime linked("file:///tmp/a", "x") ++ " " ++ linked("file:///tmp/a%3Aabc", "y") },
            .{ .input = "[design sketch](</tmp/Session retry.md>)", .home = "", .output = comptime linked("file:///tmp/Session%20retry.md", "design sketch") },
            .{ .input = "[x](</tmp/a)b> \"title\")", .home = "", .output = comptime linked("file:///tmp/a%29b", "x") },
            .{ .input = "[x](  /tmp/a\\(b  )", .home = "", .output = comptime linked("file:///tmp/a%28b", "x") },
            .{ .input = "[x](/tmp/a&amp;b&#x20;c)", .home = "", .output = comptime linked("file:///tmp/a%26b%20c", "x") },
            .{ .input = "[x](https://example.org/?a=1&amp;b=2)", .home = "", .output = comptime linked("https://example.org/?a=1&b=2", "x") },
            .{ .input = "[x](/tmp/&NotEqualTilde;)", .home = "", .output = comptime linked("file:///tmp/%E2%89%82%CC%B8", "x") },
            .{ .input = "[x](/tmp/&unknown;)", .home = "", .output = comptime linked("file:///tmp/%26unknown%3B", "x") },
            .{ .input = "[x](/tmp/&#x1b;)", .home = "", .output = "[x](/tmp/&#x1b;)" },
            .{ .input = "[x](</tmp/a<b>)", .home = "", .output = "[x](</tmp/a<b>)" },
            .{ .input = "[x](~/a)", .home = "", .output = "[x](~/a)" },
            .{ .input = "[x](//host/a) [x](./a)", .home = "/home/test", .output = "[x](//host/a) [x](./a)" },
            .{ .input = "[Tool loading docs](/Users/divyanshgolyan/code/personal/rui/docs/using-rui.md:316)", .home = "", .output = comptime linked("file:///Users/divyanshgolyan/code/personal/rui/docs/using-rui.md", "Tool loading docs") },
        };
        for (cases) |case| try expectRenderedHome(case.input, case.output, case.home);
        inline for (.{ "", "relative", "//host/home", "/bad\xff", "/bad\x1b", "/bad\u{202e}" }) |home| {
            try expectRenderedHome("[x](~/a)", "[x](~/a)", home);
        }
        inline for (.{
            .{ "[x](/tmp/a\xff)", "[x](/tmp/a\\xff)" },
            .{ "[x](/tmp/a\xc3)", "[x](/tmp/a\\xc3)" },
            .{ "[x](/tmp/a\x1b)", "[x](/tmp/a\\x1b)" },
            .{ "[x](/tmp/a\u{202e})", "[x](/tmp/a\\u202e)" },
        }) |case| try expectRendered(case[0], case[1]);
        const prefix = "file:///home/a%20%C3%A9/";
        const body = @as([TerminalText.max_link_bytes - prefix.len]u8, @splat('a'));
        try expectRenderedHome("[x](~/" ++ body ++ ")", comptime linked(prefix ++ body, "x"), "/home/a é");
        try expectRenderedHome("[x](~/" ++ body ++ "a)", "[x](~/" ++ body ++ "a)", "/home/a é");
    }
}

test "tables buffer complete runs and retain every inline style at every feed split with and without colour" {
    const input = "| **Heading** `name` *soft* [docs](https://x.dev) | 值 |\n" ++
        "| --- | :-: |\n" ++
        "| `retry.zig` **bold** *em* [link](https://example.test/a) | 雪 |\n" ++
        "| short | abc |\n";
    const expected = "  Heading name soft docs  值\n  retry.zig bold em link  雪\n  short" ++ @as([19]u8, @splat(' ')) ++ "abc\nafter\n";
    for ([_]bool{ false, true }) |colour| for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try std.testing.expectEqualStrings("", output.written());
        try renderer.feed("after\n");
        try renderer.finish();
        var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer shown.deinit();
        try visible(output.written(), &shown.writer);
        try std.testing.expectEqualStrings(expected, shown.written());
        try std.testing.expectEqual(colour, std.mem.indexOf(u8, output.written(), "\x1b[94m") != null);
        try std.testing.expectEqual(colour, std.mem.indexOf(u8, output.written(), "\x1b[90m") != null);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, output.written(), "\x1b[4m"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "https://example.test/a"));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[1m") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[3m") != null);
    };
}

test "tables at answer end align CJK and complete graphemes and isolate malformed cells" {
    const cases = .{
        .{ "| A | B |\n| --- | --- |\n| 雪 | x |\n| abc | y |", "  A    B\n  雪   x\n  abc  y" },
        .{ "| e\u{301} | X |\n| --- | --- |\n| yy | Z |\n", "  e\u{301}   X\n  yy  Z\n" },
        .{ "| A | B |\n| --- | --- |\n| `a|b` | c |\n| d | e |\n", "  A    B\n  a|b  c\n  d    e\n" },
        .{ "| A | B |\n| --- | --- |\n| `` a|b `` | c |\n", "  A    B\n  a|b  c\n" },
        .{ "| A | B |\n| --- | --- |\n| *open | **closed** | extra |\n| [bad | `ok` |", "  A      B\n  *open  closed  extra\n  [bad   ok" },
        .{ "| **A** | *B* |\n| --- | --- |", "  A  B\n" },
        .{ "| A | B |\n| --- | --- |\n| `open | **ok** |", "  A      B\n  `open  ok" },
        .{ "| a | b |\n| --- nope | --- |\n", "| a | b |\n| --- nope | --- |\n" },
        .{ "| a | b |\n| --- |\n", "| a | b |\n| --- |\n" },
        .{ "| **a** |\n", "| a |\n" },
    };
    inline for (cases) |case| for ([_]bool{ false, true }) |colour| {
        for ([_]gwidth.Method{ .wcwidth, .unicode, .no_zwj }) |method| {
            for (0..case[0].len + 1) |split| {
                var output = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer output.deinit();
                var renderer: Renderer = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = method } };
                try renderer.feed(case[0][0..split]);
                try renderer.feed(case[0][split..]);
                try renderer.finish();
                var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer shown.deinit();
                try visible(output.written(), &shown.writer);
                try std.testing.expectEqualStrings(case[1], shown.written());
            }
        }
    };
}

test "table overflow replays every byte and stays literal until the first non-pipe line" {
    const head = "| a | b |\n| --- | --- |\n| ";
    const tail = " | `literal` |\n| **still literal** | x |\n";
    for ([_]bool{ false, true }) |colour| for ([_]bool{ false, true }) |line_boundary| {
        var input = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer input.deinit();
        try input.writer.writeAll(head);
        const payload = fence_limit - head.len - (if (line_boundary) @as(usize, 1) else 0);
        try input.writer.splatByteAll('x', payload);
        if (line_boundary) try input.writer.writeAll("\n| next ");
        try input.writer.writeAll(tail);
        const run = input.written().len;
        try input.writer.writeAll("# after\n");
        var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer expected.deinit();
        try expected.writer.writeAll(input.written()[0..run]);
        try expected.writer.writeAll("\x1b[1mafter\x1b[0m\n");
        for (0..input.written().len + 1) |split| {
            if (!windowEdge(input.written(), split)) continue;
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
            try renderer.feed(input.written()[0..split]);
            try renderer.feed(input.written()[split..]);
            try renderer.finish();
            try std.testing.expectEqualStrings(expected.written(), output.written());
        }
    };
}

test "code foreground and complete fenced rows distinguish only links by underline without colour too" {
    const input = "`` name `` **bold** *soft* [`` link ``](https://x.dev)\n```zig\nabc defghijklmnop\n\nz\n```\nafter\n";
    for ([_]bool{ false, true }) |colour| for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .destination = .{ .viewport = .wcwidth }, .out = &output.writer, .colour = colour };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try renderer.finish();
        var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer shown.deinit();
        try visible(output.written(), &shown.writer);
        try std.testing.expectEqualStrings(if (colour) "name bold soft link\nabc defghijklmnop\n\nz\nafter\n" else "name bold soft link\n  abc defghijklmnop\n  \n  z\nafter\n", shown.written());
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output.written(), "\x1b[4m"));
        const linked_code = if (colour) "\x1b[4m\x1b[94mlink" else "\x1b[4mlink";
        try std.testing.expect(std.mem.indexOf(u8, output.written(), linked_code) != null);
        try std.testing.expectEqual(colour, std.mem.indexOf(u8, output.written(), "\x1b[94m") != null);
        try std.testing.expectEqual(if (colour) @as(usize, 3) else 0, std.mem.count(u8, output.written(), "\x1b[40m"));
        if (colour) try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[40m\n\x1b[0m") != null);
    };
}

test "tables exactly at the held bound format but the next byte falls back without loss" {
    const head = "| a |\n| --- |\n| ";
    const tail = " |\n";
    for ([_]usize{ fence_limit - 1, fence_limit, fence_limit + 1 }) |size| for ([_]bool{ false, true }) |colour| {
        var input = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer input.deinit();
        try input.writer.writeAll(head);
        try input.writer.splatByteAll('x', size - head.len - tail.len);
        try input.writer.writeAll(tail);
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
        for (input.written()) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer shown.deinit();
        try visible(output.written(), &shown.writer);
        if (size > fence_limit) {
            try std.testing.expectEqualStrings(input.written(), shown.written());
        } else {
            var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer expected.deinit();
            try expected.writer.writeAll("  a\n  ");
            try expected.writer.splatByteAll('x', size - head.len - tail.len);
            try expected.writer.writeByte('\n');
            try std.testing.expectEqualStrings(expected.written(), shown.written());
        }
    };
}

test "NO_COLOR keeps terminal escaping boundaries around hidden inline code syntax" {
    for ([_]bool{ false, true }) |colour| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
        for ("\xe2`\x82`\xac") |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer shown.deinit();
        try visible(output.written(), &shown.writer);
        try std.testing.expectEqualStrings("\\xe2\\x82\\xac", shown.written());
    }
}

test "plain fenced code never emits a background with or without colour at every split" {
    const long = @as([130]u8, @splat('x'));
    const cases = .{
        .{ "before\n```zig\nbody\n\n  indented\n```\nafter\n", "before\n  body\n  \n    indented\nafter\n" },
        .{ "```\n" ++ long ++ "\n```", "  " ++ long ++ "\n" },
        .{ "```\n```\n", "" },
    };
    inline for (cases) |case| for ([_]bool{ false, true }) |colour| {
        for (0..case[0].len + 1) |split| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
            try renderer.feed(case[0][0..split]);
            try renderer.feed(case[0][split..]);
            try renderer.finish();
            try std.testing.expectEqualStrings(case[1], output.written());
            try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, output.written(), 0x1b));
        }
    };
}

test "terminal table padding measures emitted safe text without viewport-only escapes" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var renderer: Renderer = .{ .out = &output.writer, .colour = false, .destination = .terminal };
    try renderer.feed("| A | X |\n| --- | --- |\n| \u{200b} | X |\n| 雪 | X |\n| \x01 | X |\n");
    try renderer.finish();
    try std.testing.expectEqualStrings("  A     X\n  \u{200b}      X\n  雪    X\n  \\x01  X\n", output.written());
}

fn expectSplitRendering(input: []const u8, expected: []const u8) !void {
    for (0..input.len + 1) |split| {
        inline for (.{ false, true }) |bytewise| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer };
            try renderer.feed(input[0..split]);
            if (bytewise) {
                for (input[split..]) |byte| try renderer.feed(&.{byte});
            } else try renderer.feed(input[split..]);
            try renderer.finish();
            try std.testing.expectEqualStrings(expected, output.written());
        }
    }
}

test "SUI-214 single-line code spans match complete runs and normalize only surrounding spaces" {
    const code = "\x1b[94m";
    const reset = "\x1b[0m";
    const cases = .{
        .{ "` x `", code ++ "x" ++ reset },
        .{ "``  x  y  ``", code ++ " x  y " ++ reset },
        .{ "`   `", code ++ "   " ++ reset },
        .{ "` x` `y `", code ++ " x" ++ reset ++ " " ++ code ++ "y " ++ reset },
        .{ "`\t x\t`", code ++ "\t x\t" ++ reset },
        .{ "`` ` ``", code ++ "`" ++ reset },
        .{ "`` a`b```c ``", code ++ "a`b```c" ++ reset },
        .{ "text ````` x `````", "text " ++ code ++ "x" ++ reset },
        .{ "``open ` x `", "``open " ++ code ++ "x" ++ reset },
        .{ "`a\n b`", "`a\n b`" },
        .{ "**a `` b`c***d``` `` e**", "\x1b[1ma " ++ reset ++ "\x1b[1m" ++ code ++ "b`c***d```" ++ reset ++ "\x1b[1m e" ++ reset },
        .{ "**a `   ` b**", "\x1b[1ma " ++ reset ++ "\x1b[1m" ++ code ++ "   " ++ reset ++ "\x1b[1m b" ++ reset },
        .{ "**a ``open ` x ` e**", "\x1b[1ma ``open " ++ reset ++ "\x1b[1m" ++ code ++ "x" ++ reset ++ "\x1b[1m e" ++ reset },
    };
    inline for (cases) |case| try expectSplitRendering(case[0], case[1]);
}

test "SUI-214 escapes, inline spans, links and fence-like lines render the same at every feed split" {
    var fence_at_limit: [129]u8 = undefined;
    @memcpy(fence_at_limit[0..3], "```");
    @memset(fence_at_limit[3..128], 'x');
    fence_at_limit[128] = '\n';
    var overflow_emphasis: [303]u8 = undefined;
    overflow_emphasis[0] = '*';
    @memset(overflow_emphasis[1..301], 'x');
    @memcpy(overflow_emphasis[301..303], "*\n");
    var overflow_strong: [305]u8 = undefined;
    @memcpy(overflow_strong[0..2], "**");
    @memset(overflow_strong[2..302], 'x');
    @memcpy(overflow_strong[302..305], "**\n");
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\\*\n", .expected = "\\*\n" },
        .{ .input = "\\\\*\n", .expected = "\\\\*\n" },
        .{ .input = "*a\\*b*\n", .expected = "\x1b[3ma\\*b\x1b[0m\n" },
        .{ .input = "**v**\n", .expected = "\x1b[1mv\x1b[0m\n" },
        .{ .input = "\\\\*a*\n", .expected = "\\\\\x1b[3ma\x1b[0m\n" },
        .{ .input = "`\\`\n", .expected = "\x1b[94m\\\x1b[0m\n" },
        .{ .input = "see https://x.y.\n", .expected = "see \x1b]8;;https://x.y\x1b\\\x1b[4mhttps://x.y\x1b[0m\x1b]8;;\x1b\\.\n" },
        .{ .input = "[t](u)\n", .expected = "[t](u)\n" },
        .{ .input = "[t](\n", .expected = "[t](\n" },
        .{ .input = "/tmp/x\n", .expected = "\x1b]8;;file:///tmp/x\x1b\\\x1b[4m/tmp/x\x1b[0m\x1b]8;;\x1b\\\n" },
        .{ .input = "~x\n", .expected = "~x\n" },
        .{ .input = &fence_at_limit, .expected = &fence_at_limit },
        .{ .input = "```", .expected = "```" },
        .{ .input = "````x\n", .expected = "````x\n" },
        .{ .input = "```sh\n  echo hi\n", .expected = "```sh\n  echo hi\n" },
        .{ .input = "```sh\n\x1b[40mnot a marker\n```\n", .expected = "  \\x1b[40mnot a marker\n" },
        .{ .input = "`value`` then `ok`", .expected = "\x1b[94mvalue`` then \x1b[0mok`" },
        .{ .input = "``value`` then `ok`", .expected = "\x1b[94mvalue\x1b[0m then \x1b[94mok\x1b[0m" },
        .{ .input = "**value*** then **ok**", .expected = "**value*** then \x1b[1mok\x1b[0m" },
        .{ .input = "*value** then *ok*", .expected = "*value** then \x1b[3mok\x1b[0m" },
        .{ .input = "*v*", .expected = "\x1b[3mv\x1b[0m" },
        .{ .input = "**v**\n", .expected = "\x1b[1mv\x1b[0m\n" },
        .{ .input = "*v**", .expected = "*v**" },
        .{ .input = "**v***\n", .expected = "**v***\n" },
        .{ .input = "**a*b**", .expected = "\x1b[1ma*b\x1b[0m" },
        .{ .input = "*v*`ok`", .expected = "\x1b[3mv\x1b[0m\x1b[94mok\x1b[0m" },
        .{ .input = "**v**\\*literal*", .expected = "\x1b[1mv\x1b[0m\\*literal*" },
        .{ .input = "**v**\x1b\xe2\x82", .expected = "\x1b[1mv\x1b[0m\\x1b\\xe2\\x82" },
        .{ .input = "# **v*** then **ok**\n", .expected = "\x1b[1m**v*** then ok\x1b[0m\n" },
        .{ .input = "``\n`ok`", .expected = "``\n\x1b[94mok\x1b[0m" },
        .{ .input = "``*ok*", .expected = "``\x1b[3mok\x1b[0m" },
        .{ .input = "**a ``**", .expected = "\x1b[1ma ``\x1b[0m" },
        .{ .input = "**`a``b`**", .expected = "\x1b[1m\x1b[0m\x1b[1m\x1b[94ma``b\x1b[0m\x1b[1m\x1b[0m" },
        .{ .input = "**`a```**", .expected = "\x1b[1m`a```\x1b[0m" },
        .{ .input = "**a\\***", .expected = "\x1b[1ma\\*\x1b[0m" },
        .{ .input = "`C:\\`", .expected = "\x1b[94mC:\\\x1b[0m" },
        .{ .input = "`C:\\` tail\n", .expected = "\x1b[94mC:\\\x1b[0m tail\n" },
        .{ .input = "`C:\\tmp` then *ok*", .expected = "\x1b[94mC:\\tmp\x1b[0m then \x1b[3mok\x1b[0m" },
        .{ .input = "`C:\\", .expected = "`C:\\" },
        .{ .input = "**a\\**\n**a\\***\n", .expected = "**a\\**\n\x1b[1ma\\*\x1b[0m\n" },
        .{ .input = "foo *****\n***value*** then **ok**\nfoo***bar***baz\n", .expected = "foo *****\n\x1b[1m\x1b[3mvalue\x1b[0m then \x1b[1mok\x1b[0m\nfoo\x1b[1m\x1b[3mbar\x1b[0mbaz\n" },
        .{ .input = "- **`README.md`** — after\n# **before `a**b` after** tail\n", .expected = "\x1b[1m-\x1b[0m \x1b[1m\x1b[0m\x1b[1m\x1b[94mREADME.md\x1b[0m\x1b[1m\x1b[0m — after\n" ++
            "\x1b[1mbefore \x1b[0m\x1b[1m\x1b[94ma**b\x1b[0m\x1b[1m after tail\x1b[0m\n" },
        .{ .input = "foo *****\n***x*** then **ok**\nfoo***bar***baz\nfoo **\\***\n", .expected = "foo *****\n\x1b[1m\x1b[3mx\x1b[0m then \x1b[1mok\x1b[0m\n" ++
            "foo\x1b[1m\x1b[3mbar\x1b[0mbaz\nfoo \x1b[1m\\*\x1b[0m\n" },
        .{ .input = "*before `x**y` after*\n**bad \xe2\x82`code` good**\n", .expected = "\x1b[3mbefore \x1b[0m\x1b[3m\x1b[94mx**y\x1b[0m\x1b[3m after\x1b[0m\n" ++
            "\x1b[1mbad \\xe2\\x82\x1b[0m\x1b[1m\x1b[94mcode\x1b[0m\x1b[1m good\x1b[0m\n" },
        .{ .input = "**a `` b** and *x `` y*\n", .expected = "**a \x1b[94mb** and *x\x1b[0m y*\n" },
        .{ .input = "**a ``** then *ok*\n", .expected = "\x1b[1ma ``\x1b[0m then \x1b[3mok\x1b[0m\n" },
        .{ .input = "**a*\\**\n**`a\\`b**\n", .expected = "**a*\\**\n\x1b[1m\x1b[0m\x1b[1m\x1b[94ma\\\x1b[0m\x1b[1mb\x1b[0m\n" },
        .{ .input = "**`a``b`**\n*`x``y`*\n", .expected = "\x1b[1m\x1b[0m\x1b[1m\x1b[94ma``b\x1b[0m\x1b[1m\x1b[0m\n" ++
            "\x1b[3m\x1b[0m\x1b[3m\x1b[94mx``y\x1b[0m\x1b[3m\x1b[0m\n" },
        .{ .input = "**`a```**\n*`b```*\n", .expected = "\x1b[1m`a```\x1b[0m\n" ++
            "\x1b[3m`b```\x1b[0m\n" },
        .{ .input = "***a* b**\n", .expected = "***a* b**\n" },
        .{ .input = &overflow_emphasis, .expected = &overflow_emphasis },
        .{ .input = &overflow_strong, .expected = &overflow_strong },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);
}

test "SUI-214 matched emphasis runs style bounded single-line text at every feed split" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "(_a_) __b__ ___c___", .expected = "(\x1b[3ma\x1b[0m) \x1b[1mb\x1b[0m \x1b[1m\x1b[3mc\x1b[0m" },
        .{ .input = "a_b_c a__b__c 雪_月_日", .expected = "a_b_c a__b__c 雪_月_日" },
        .{ .input = "_a__b_ __c_d__", .expected = "\x1b[3ma__b\x1b[0m \x1b[1mc_d\x1b[0m" },
        .{ .input = "_a_b_", .expected = "\x1b[3ma_b\x1b[0m" },
        .{ .input = "_ x_\n_a _\n_a\nb_\n", .expected = "_ x_\n_a _\n_a\nb_\n" },
        .{ .input = "____a____ then _ok_", .expected = "____a____ then \x1b[3mok\x1b[0m" },
        .{ .input = "_a\\_b_ \\_literal_", .expected = "\x1b[3ma\\_b\x1b[0m \\_literal_" },
        .{ .input = "`_literal_` _`code_x`_", .expected = "\x1b[94m_literal_\x1b[0m \x1b[3m\x1b[0m\x1b[3m\x1b[94mcode_x\x1b[0m\x1b[3m\x1b[0m" },
        .{ .input = "x***.a***\n*** a***\n***a ***\n***a***", .expected = "x***.a***\n*** a***\n***a ***\n\x1b[1m\x1b[3ma\x1b[0m" },
        .{ .input = "_https://x.y_ [_t_](https://x.y)", .expected = "\x1b[3mhttps://x.y\x1b[0m \x1b]8;;https://x.y\x1b\\\x1b[4m\x1b[0m\x1b[3m\x1b[4mt\x1b[0m\x1b[4m\x1b[0m\x1b]8;;\x1b\\" },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);

    const body: [250]u8 = @splat('a');
    try expectSplitRendering("___" ++ body ++ "___ _ok_", "\x1b[1m\x1b[3m" ++ body ++ "\x1b[0m \x1b[3mok\x1b[0m");
    try expectSplitRendering("___" ++ body ++ "a___ _ok_", "___" ++ body ++ "a___ \x1b[3mok\x1b[0m");
}

test "heading style spans a hyperlink in the viewport at every feed split" {
    const input = "[Rui](https://rui.test) guide\n===\n\n***";
    const expected = "\x1b[1m" ++ TerminalText.link_open ++ "https://rui.test" ++ TerminalText.link_end ++
        "\x1b[0m\x1b[1m\x1b[4mRui\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ " guide\x1b[0m\n\n───";
    for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .destination = .{ .viewport = .wcwidth } };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try renderer.finish();
        try std.testing.expectEqualStrings(expected, output.written());
    }
}

test "top-level thematic breaks take precedence over list markers at every split" {
    try expectSplitRendering("***\n  _ \t_ _  \n- - -", "───\n───\n───");
    try expectSplitRendering("\\***\n    ---\n--\n", "\\***\n    ---\n--\n");
    const exact = @as([prefix_limit]u8, @splat('-'));
    try expectSplitRendering(exact[0 .. prefix_limit - 1], "───");
    try expectSplitRendering(&exact, &exact);
    try expectSplitRendering(exact ++ "-", exact ++ "-");
    try expectSplitRendering(exact ++ "*x*\n***", exact ++ "*x*\n───");
    try expectSplitRendering("before\n```\n---\n```\nTitle\n===", "before\n  ---\n\x1b[1mTitle\x1b[0m");
}

test "Setext headings consume the entire bounded paragraph at every split" {
    try expectSplitRendering("one\ntwo\n---", "\x1b[1mone\x1b[0m\n\x1b[1mtwo\x1b[0m");
    try expectSplitRendering("one\n  = \t\nafter", "\x1b[1mone\x1b[0m\nafter");
    try expectSplitRendering("> Foo\n---\n> Foo\n> ---\n- Foo\n---", "> Foo\n───\n> Foo\n> ---\n\x1b[1m-\x1b[0m Foo\n───");
    try expectSplitRendering("- Foo\n\n  inside\n  ---\n\noutside\n===", "\x1b[1m-\x1b[0m Foo\n\n  inside\n  ---\n\n\x1b[1moutside\x1b[0m");
    try expectSplitRendering("> Foo\nlazy\n---", "> Foo\nlazy\n───");
    try expectSplitRendering("first\n\nsecond\n-\n", "first\n\n\x1b[1msecond\x1b[0m\n");
}

test "Setext paragraph budget includes line endings and overflow makes forward progress" {
    const body = @as([fence_limit]u8, @splat('x'));
    for (fence_limit - 2..fence_limit + 1) |length| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed(body[0..length]);
        try renderer.feed("\n");
        const fits = length + 1 <= fence_limit;
        try std.testing.expectEqual(if (fits) 0 else length + 1, output.written().len);
        try renderer.feed("---\n\nnext\n===");
        try renderer.finish();
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ if (fits) "\x1b[1m" else "", body[0..length], if (fits) "\x1b[0m" else "\n---", "\n\n\x1b[1mnext\x1b[0m" });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, output.written());
    }
}
