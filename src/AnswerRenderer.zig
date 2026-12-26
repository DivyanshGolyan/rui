const std = @import("std");
const Inline = @import("MarkdownInline.zig");
const MarkdownLink = @import("markdown_link.zig");
const TerminalText = @import("TerminalText.zig");
const Table = @import("markdown_table.zig");
const Block = @import("MarkdownBlock.zig");
const Fence = Block.Fence;
const citation_marker = @import("citation_marker.zig");
const session_id = @import("session_id.zig");
const display_text = @import("display_text.zig");
const Renderer = @This();
const skill_reference = @import("skill_reference.zig");

pub const Commands = struct {
    const Name = @import("bounded.zig").Bounded(skill_reference.max_name_bytes);
    const Entry = struct { name: Name, slash: u64 = 0 };
    first: [@import("activity_read.zig").ActivityPage.items]Entry = undefined,
    extra: std.ArrayList(Entry) = .empty,
    count: usize = 0,
    bound: usize = 0,
    seen: u64 = 0,
    preview: bool = false,
    visible: bool = true,
    matched: usize = 0,
    scanner: skill_reference.References = .{},
    cursor: Cursor = .{},

    const Cursor = struct {
        slash: u64 = 0,
        local: u64 = 0,
    };

    pub fn deinit(self: *Commands, allocator: std.mem.Allocator) void {
        self.extra.deinit(allocator);
    }

    pub fn add(self: *Commands, allocator: std.mem.Allocator, name: []const u8) !void {
        if (self.count == skill_reference.max_entries or !skill_reference.validName(name)) return error.InvalidActivityPage;
        const entry: Entry = .{ .name = Name.from(name) catch unreachable };
        if (self.count < self.first.len) {
            self.first[self.count] = entry;
        } else try self.extra.append(allocator, entry);
        self.count += 1;
    }

    fn at(self: *const Commands, index: usize) *const Entry {
        return if (index < self.first.len) &self.first[index] else &self.extra.items[index - self.first.len];
    }

    fn feed(self: *Commands, bytes: []const u8) void {
        self.scan(bytes, bytes.len);
    }

    fn scan(self: *Commands, bytes: []const u8, visible_bytes: usize) void {
        for (bytes, 0..) |byte, i| {
            if (self.bound == self.count) break;
            if (byte == '/') {
                self.visible = i < visible_bytes;
                if (self.visible) self.seen += 1;
            }
            if (self.scanner.feed(byte)) |name| self.bind(name);
        }
    }

    fn finish(self: *Commands) void {
        if (self.bound < self.count) if (self.scanner.finish()) |name| self.bind(name);
    }

    fn bind(self: *Commands, name: []const u8) void {
        const entry = self.at(self.bound);
        if (!entry.name.eql(name)) return;
        if (self.visible) {
            const slot = if (self.matched < self.first.len) &self.first[self.matched] else &self.extra.items[self.matched - self.first.len];
            slot.* = .{ .name = entry.name, .slash = self.seen };
            self.matched += 1;
        }
        self.bound += 1;
    }

    fn matches(self: *const Commands, slash: u64, label: []const u8) bool {
        if (label.len == 0 or label[0] != '/') return false;
        var low: usize = 0;
        var high = self.matched;
        while (low < high) {
            const mid = (low + high) / 2;
            const entry = self.at(mid);
            if (entry.slash == slash) {
                if (entry.name.eql(label[1..])) return true;
                return self.preview and @import("first_line.zig").clippedPrefix(label[1..], entry.name.slice());
            }
            if (entry.slash < slash) low = mid + 1 else high = mid;
        }
        return false;
    }
};

pub const Diagrams = struct {
    context: *anyopaque,
    capture: *const fn (*anyopaque, []const u8) void,
};

const prefix_limit = Block.prefix_limit;
const span_limit = Inline.limit;
const fence_limit = Block.payload_limit;
const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    code: bool = false,
    quiet: bool = false,
};
const Backticks = @import("MarkdownCode.zig");
const LinkEvent = enum { start_markdown, start_local, start_bare, start_autolink, local_literal, markdown_literal, end };
const Link = enum {
    none,
    markdown,
    autolink,
    bare,
    local,
    local_literal,
    markdown_literal,

    fn next(link: Link, event: LinkEvent) ?Link {
        return switch (event) {
            .start_markdown => if (link == .none) .markdown else null,
            .start_local => if (link == .none) .local else null,
            .start_bare => if (link == .none) .bare else null,
            .start_autolink => if (link == .none) .autolink else null,
            .local_literal => if (link == .local) .local_literal else null,
            .markdown_literal => if (link == .markdown) .markdown_literal else null,
            .end => .none,
        };
    }
};
const LinkNeighbor = enum(u8) {
    start = ' ',
    linked = 'a',
    literal_path = '.',
    _,

    fn beforeWeb(self: LinkNeighbor) bool {
        const byte = @backingInt(self);
        return byte < 0x80 and !std.ascii.isAlphanumeric(byte);
    }

    fn beforeLocal(self: LinkNeighbor) bool {
        const byte = @backingInt(self);
        return std.ascii.isWhitespace(byte) or std.mem.indexOfScalar(u8, "(<'\"[", byte) != null;
    }
};
const MethodContext = struct {
    word: [7]u8 = undefined,
    len: u8 = 0,
    separated: bool = false,

    fn push(self: *MethodContext, byte: u8) bool {
        if (byte == ' ' or byte == '\t') {
            self.separated = true;
            return false;
        }
        if (self.separated) {
            if (byte == '\'' or byte == '"') return false;
            self.separated = false;
            const length = self.len;
            self.len = 0;
            if (byte == '/' and length > 0 and length <= self.word.len) {
                for ([_][]const u8{ "GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH" }) |method| {
                    if (std.mem.eql(u8, self.word[0..length], method)) return true;
                }
            }
        }
        if (byte == '(' or byte == '\'' or byte == '"') {
            self.len = 0;
        } else if (self.len <= self.word.len) {
            if (self.len < self.word.len) self.word[self.len] = byte;
            self.len += 1;
        }
        return false;
    }
};

const LocalCandidate = struct {
    route: bool,
    quote: ?u8,

    fn ambiguous(path: []const u8) bool {
        var braces: usize = 0;
        var expansion = false;
        for (path, 0..) |byte, i| switch (byte) {
            '*' => return true,
            '{' => braces += 1,
            '}' => if (braces > 0) {
                if (expansion) return true;
                braces -= 1;
            },
            ',' => {
                if (i + 1 < path.len and path[i + 1] == '/') return true;
                if (braces > 0) expansion = true;
            },
            '.' => if (braces > 0 and path[i - 1] == '.') {
                expansion = true;
            },
            else => {},
        };
        return false;
    }
};

const LinkMode = enum { normal, replay, bare_only, bare_web, literal_emphasis, literal_ticks };
const LabelStyle = enum { none, link, image };

pub const Destination = display_text.Target;

out: *std.Io.Writer,
destination: Destination = .terminal,
colour: bool = true,
home: []const u8 = "",
commands: ?*Commands = null,
prefix: [prefix_limit]u8 = undefined,
prefix_len: u8 = 0,
span: [span_limit]u8 = undefined,
span_len: u16 = 0,
code_bytes: Inline.Bits = @splat(0),
syntax_bytes: Inline.Bits = @splat(0),
inline_state: Inline = .{},
diagrams: ?Diagrams = null,
source_line: u64 = 0,
opening_line: u64 = 0,
preview: enum { full, folded, code } = .full,
fence: ?Fence = null,
fence_literal: bool = false,
held: [fence_limit]u8 = undefined,
table_len: u16 = 0,
table_progress: union(enum) {
    header,
    separator: u16,
    confirmed,
    rejected,
    fallback: enum { rows, oversized, literal },
} = .header,
table_header: bool = false,
link: Link = .none,
link_len: u16 = 0,
inline_link: MarkdownLink.Parser = undefined,
adjacent: MarkdownLink.Adjacent = .{},
label_style: LabelStyle = .none,
link_neighbor: LinkNeighbor = .start,
method: MethodContext = .{},
local: LocalCandidate = undefined,
fence_len: u16 = 0,
fence_body_start: u16 = 0,
fence_line_start: u16 = 0,
fence_closer: Fence.Closer = .{},
line_style: bool = false,
label_parent: Style = .{},
active_style: Style = .{},
line_start: bool = true,
block: Block = .{},
line_mode: enum { prose, literal, indentation } = .prose,
terminal_text: TerminalText = .{ .mode = .multiline },
citations: citation_marker.Filter = .{},

pub fn citationFilter(destination: Destination, assistant: bool) citation_marker.Filter {
    return .{ .drop_printable = assistant and destination == .viewport };
}

pub fn feed(self: *Renderer, bytes: []const u8) !void {
    if (self.commands) |commands| if (!commands.preview) commands.feed(bytes);
    var drawn: Drawn = .{ .renderer = self };
    if (bytes.len == 1) return self.citations.feed(bytes[0], &drawn);
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (!self.line_start and self.block.retainedLength() != 0 and bytes.len - offset > 1) {
            const ordinary = self.citations.unchangedPrefix(bytes[offset..], '\n');
            if (ordinary.len != 0) {
                try self.appendParagraph(ordinary);
                offset += ordinary.len;
                continue;
            }
        }
        try self.citations.feed(bytes[offset], &drawn);
        offset += 1;
    }
}

const Drawn = struct {
    renderer: *Renderer,

    pub fn put(self: *Drawn, byte: u8) !void {
        try self.renderer.drawBytes(&.{byte});
        if (byte == '\n') self.renderer.source_line += 1;
    }
};

fn drawBytes(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| {
        if (self.table_progress == .fallback) {
            if (!self.line_start or byte == '|') {
                try self.fallbackByte(byte);
                continue;
            }
            try self.endTableFallback();
        }
        if (self.table_len != 0) {
            const offset = self.block.retainedLength();
            if (self.held[offset + self.table_len - 1] == '\n' and byte != '|') {
                try self.flushTable();
            } else {
                try self.collectTableByte(byte);
                continue;
            }
        }
        if (self.line_start and self.prefix_len == 0 and byte == '|' and (self.fence == null or self.fence.?.quote.depth != 0)) {
            if (self.fence != null) try self.interruptFence();
            try self.advanceTable(.begin);
            try self.collectTableByte(byte);
            continue;
        }
        try self.markdownByte(byte);
    }
}

fn markdownByte(self: *Renderer, byte: u8) !void {
    if (self.fence) |fence| {
        if (!self.line_start or fence.quote.depth == 0) return self.fencedByte(byte);
    }
    if (self.line_start) {
        if (byte != '\n') {
            self.prefix[self.prefix_len] = byte;
            self.prefix_len += 1;
            if (Block.holdPrefix(self.prefix[0..self.prefix_len])) return;
        }
        if (self.fence != null and try self.continueFence()) {
            if (byte == '\n') try self.fencedByte(byte);
            return;
        }
        if (byte != '\n') return self.flushPrefix(.held);
        try self.flushPrefix(.line_end);
    }
    if (self.block.retainedLength() != 0) {
        try self.appendParagraph(&.{byte});
    } else if (byte == '\n') {
        if (self.line_mode == .indentation) self.block.endIndentation(true);
        try self.endProseLine();
        if (self.fence != null) {
            self.held[self.fence_len] = byte;
            self.fence_len += 1;
            self.fence_body_start = self.fence_len;
            self.fence_line_start = self.fence_len;
        } else try self.safe(byte);
    } else switch (self.line_mode) {
        .prose => return self.sourceByte(byte),
        .literal => {
            self.skipSource(&.{byte});
            return self.safe(byte);
        },
        .indentation => {
            if (byte == ' ' or byte == '\t') return self.safe(byte);
            self.block.endIndentation(false);
            self.line_mode = .prose;
            return self.sourceByte(byte);
        },
    }
    if (byte == '\n') {
        self.line_mode = .prose;
        self.line_start = true;
    }
}

fn endProseLine(self: *Renderer) !void {
    try self.finishProse();
    self.resetProseContext();
    if (self.line_style) try self.headingStyle(false);
}

fn headingStyle(self: *Renderer, active: bool) !void {
    self.line_style = active;
    try self.transition(self.base());
}

fn paragraphText(self: *Renderer, bytes: []const u8, heading: bool) !void {
    var start: usize = 0;
    while (start < bytes.len) {
        if (heading) try self.headingStyle(true);
        const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        try self.sourceSlice(bytes[start..end]);
        if (end == bytes.len) break;
        try self.endProseLine();
        try self.safe('\n');
        start = end + 1;
    }
}

fn appendParagraph(self: *Renderer, bytes: []const u8) !void {
    const released = self.block.append(&self.held, bytes) orelse return;
    try self.releaseParagraph(released, false);
    try self.paragraphText(bytes, false);
}

fn releaseParagraph(self: *Renderer, length: u16, heading: bool) !void {
    if (length == 0) return;
    var storage: [fence_limit]u8 = undefined;
    const end = length - @intFromBool(heading);
    @memcpy(storage[0..end], self.held[0..end]);
    try self.paragraphText(storage[0..end], heading);
}

pub fn previewSource(self: *Renderer, bytes: []const u8, visible_bytes: usize) void {
    if (self.destination == .viewport) self.preview = .folded;
    if (self.commands) |commands| {
        commands.preview = true;
        commands.scan(bytes, visible_bytes);
    }
}

pub fn finish(self: *Renderer) !void {
    var drawn: Drawn = .{ .renderer = self };
    if (self.commands) |commands| commands.finish();
    try self.citations.finish(&drawn);
    if (self.table_progress == .fallback) try self.endTableFallback();
    if (self.table_len != 0) try self.flushTable();
    if (self.line_start and self.prefix_len != 0 and (self.fence == null or !try self.continueFence())) {
        if (self.preview == .folded and Fence.open(self.prefix[0..self.prefix_len]) != null) {
            try self.markdownByte('\n');
        } else try self.flushPrefix(.eof);
    }
    if (self.fence) |fence| {
        const closed = self.fence_closer.matches(fence);
        if (!self.fence_literal and (closed or self.preview == .folded)) {
            try self.renderFenceBody(if (closed) self.fence_line_start else self.fence_len);
        } else try self.interruptFence();
    }
    try self.releaseParagraph(self.block.release(.boundary), false);
    try self.endProseLine();
    try self.terminal_text.finish(self.out);
}

fn flushPrefix(self: *Renderer, end: Block.End) !void {
    self.line_start = false;
    const raw = self.prefix[0..self.prefix_len];
    self.prefix_len = 0;
    const line = self.block.classify(raw, end);
    const kind = line.kind;
    const prefix = raw[line.quote.offset..];
    if (kind == .paragraph) return self.appendParagraph(prefix);
    try self.releaseParagraph(self.block.release(.boundary), kind == .setext);
    if (kind != .fence) try self.quoteLeaders(raw, line.quote);
    switch (kind) {
        .paragraph => unreachable,
        .setext => {},
        .prose => try self.sourceSlice(prefix),
        .literal, .indentation => {
            self.line_mode = if (kind == .literal) .literal else .indentation;
            self.skipSource(prefix);
            try self.safeSlice(prefix);
        },
        .atx => |start| {
            try self.headingStyle(true);
            try self.sourceSlice(prefix[start..]);
        },
        .thematic_break => try self.safeSlice("───"),
        .list => |marker| {
            const bullet = self.destination == .viewport and marker.unordered;
            try self.safeSlice(prefix[0..marker.start]);
            if (bullet) try self.out.writeAll(TerminalText.leader_on);
            try self.transition(.{ .bold = true });
            try self.safeSlice(prefix[marker.start..marker.end]);
            if (bullet) try self.out.writeAll(TerminalText.leader_off);
            try self.transition(.{});
            try self.safeSlice(prefix[marker.end .. marker.end + 1]);
            try self.sourceSlice(prefix[marker.end + 1 ..]);
        },
        .fence => |fence| {
            self.skipSource(raw);
            @memcpy(self.held[0..raw.len], raw);
            self.fence_len = @intCast(raw.len);
            self.fence = fence;
            self.opening_line = self.source_line;
        },
    }
}

fn quoteLeaders(self: *Renderer, raw: []const u8, quote: Block.Quote) !void {
    if (self.destination == .terminal) return self.safeSlice(raw[0..quote.offset]);
    for (0..quote.depth) |_| try self.out.writeAll(TerminalText.quote_leader);
}

pub const LastCode = struct {
    pub const Range = @import("answer_copy.zig").Range;

    line: [prefix_limit]u8 = undefined,
    line_len: usize = 0,
    offset: u64 = 0,
    line_start: u64 = 0,
    citations: citation_marker.Filter = .{ .drop_printable = true },
    wanted: ?u64 = null,
    quote_depth: u8 = 0,
    source_line: u64 = 0,
    active: ?struct { body: u64, line: u64, fence: Fence, closer: Fence.Closer = .{} } = null,
    last: ?Range = null,

    pub fn feed(self: *LastCode, bytes: []const u8) void {
        for (bytes) |byte| {
            self.offset += 1;
            try self.citations.feed(byte, self);
        }
    }

    pub fn put(self: *LastCode, byte: u8) error{}!void {
        if (byte == '\n') {
            self.endLine(true);
            self.line_start = self.offset;
            self.source_line += 1;
            self.line_len = 0;
        } else if (self.line_len < prefix_limit) {
            self.line[self.line_len] = byte;
            self.line_len += 1;
            if (self.line_len == prefix_limit) self.startLine();
        } else if (self.active) |*active| active.closer.push(active.fence, byte);
    }

    fn startLine(self: *LastCode) void {
        if (self.active) |*active| {
            active.closer = Fence.Closer.start(active.fence, self.line[0..self.line_len]) orelse {
                self.active = null;
                return;
            };
        }
    }

    pub fn finish(self: *LastCode) ?Range {
        try self.citations.finish(self);
        self.endLine(false);
        return self.last;
    }

    fn endLine(self: *LastCode, opens: bool) void {
        if (self.line_len < prefix_limit) self.startLine();
        if (self.active) |active| {
            if (!active.closer.matches(active.fence)) return;
            if (self.wanted == null or self.wanted.? == active.line) {
                self.last = .{ .start = active.body, .length = (self.line_start - active.body) -| 1 };
                self.quote_depth = active.fence.quote.depth;
            }
            self.active = null;
        } else if (opens) {
            if (Fence.open(self.line[0..self.line_len])) |fence| {
                self.active = .{ .fence = fence, .body = self.offset, .line = self.source_line };
            }
        }
    }
};

fn continueFence(self: *Renderer) !bool {
    const line = self.prefix[0..self.prefix_len];
    self.fence_closer = Fence.Closer.start(self.fence.?, line) orelse {
        try self.interruptFence();
        return false;
    };
    self.prefix_len = 0;
    for (line) |byte| try self.keepFenceByte(byte);
    self.line_start = false;
    return true;
}

fn interruptFence(self: *Renderer) !void {
    if (self.fence_literal) {
        if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
    } else try self.literalBlock(self.held[0..self.fence_len]);
    self.fence_literal = false;
    self.fence = null;
}

fn keepFenceByte(self: *Renderer, byte: u8) !void {
    self.skipSource(&.{byte});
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
}

fn fencedByte(self: *Renderer, byte: u8) !void {
    try self.keepFenceByte(byte);
    const fence = self.fence.?;
    self.line_start = byte == '\n';
    if (!self.line_start) {
        self.fence_closer.push(fence, byte);
        return;
    }
    if (self.fence_closer.matches(fence)) {
        if (self.fence_literal) {
            try self.interruptFence();
        } else {
            try self.renderFenceBody(self.fence_line_start);
            self.fence = null;
        }
    }
    self.fence_closer = .{};
    self.fence_line_start = self.fence_len;
}

fn renderFenceBody(self: *Renderer, end: usize) !void {
    const fence = self.fence.?;
    const opening = self.held[0 .. self.fence_body_start - 1];
    const language = fence.language(opening);
    const body = stripFenceQuotes(self.held[self.fence_body_start..end], fence.quote.depth);
    const viewport = self.destination == .viewport;
    const capture = self.diagrams != null and viewport and self.preview == .full and body.len != 0 and std.ascii.eqlIgnoreCase(language, "mermaid");
    if (capture) {
        try self.out.flush();
        const diagrams = self.diagrams.?;
        diagrams.capture(diagrams.context, body);
    }
    if (viewport) {
        try self.out.writeAll(TerminalText.full_width_on);
        if (!capture) {
            try self.quoteLeaders(opening, fence.quote);
            if (self.preview == .folded) self.preview = .code;
            try (TerminalText.CodeHeader{ .language = language, .line = if (self.preview == .full) self.opening_line else null }).write(self.out);
        }
    }
    const zig = viewport and std.ascii.eqlIgnoreCase(language, "zig");
    var start: usize = 0;
    while (start < body.len) {
        const stop = std.mem.indexOfScalarPos(u8, body, start, '\n') orelse body.len;
        const line = body[start..stop];
        const content = line[@min(fence.indent, Fence.indentLength(line))..];
        try self.quoteLeaders(opening, fence.quote);
        if (viewport) try self.out.writeAll(Tone.plain.code()) else try self.safeSlice("  ");
        if (zig) try self.zigLine(content) else try self.safeSlice(content);
        try self.safe('\n');
        try self.terminal_text.finish(self.out);
        if (viewport) try self.out.writeAll("\x1b[0m");
        start = stop + 1;
    }
    if (viewport) try self.out.writeAll(TerminalText.full_width_off);
    self.line_start = true;
}

fn stripFenceQuotes(body: []u8, depth: u8) []u8 {
    if (depth == 0) return body;
    var start: usize = 0;
    var written: usize = 0;
    while (start < body.len) {
        const end = if (std.mem.indexOfScalarPos(u8, body, start, '\n')) |at| at + 1 else body.len;
        const line = body[start..end];
        const content = line[Block.Quote.strip(line, depth).?..];
        std.mem.copyForwards(u8, body[written..][0..content.len], content);
        written += content.len;
        start = end;
    }
    return body[0..written];
}

fn collectTableByte(self: *Renderer, byte: u8) !void {
    var offset = self.block.retainedLength();
    if (offset != 0 and offset + self.table_len == self.held.len) {
        try self.releaseTablePrefix(.overflow);
        offset = 0;
    }
    if (self.table_len == self.held.len) {
        _ = self.block.release(.table);
        if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_on);
        self.table_len = 0;
        try self.advanceTable(.overflow);
        if (self.table_progress.fallback == .rows) {
            const buffered = self.held;
            for (buffered) |held| try self.fallbackByte(held);
        } else {
            self.skipSource(&self.held);
            try self.literalBlock(&self.held);
        }
        return self.fallbackByte(byte);
    }
    self.held[offset + self.table_len] = byte;
    self.table_len += 1;
    if (byte == '\n') try self.advanceTable(.line_end);
}

fn fallbackByte(self: *Renderer, byte: u8) !void {
    if (self.table_progress.fallback == .rows) {
        if (byte == '\n') {
            try self.flushFallbackRow();
            return self.literalBlock("\n");
        }
        if (self.table_len < self.held.len) {
            self.held[self.table_len] = byte;
            self.table_len += 1;
            self.line_start = false;
            return;
        }
        self.skipSource(&self.held);
        try self.literalBlock(&self.held);
        self.table_len = 0;
        try self.advanceTable(.overflow);
    }
    self.skipSource(&.{byte});
    try self.literalBlock(&.{byte});
    if (byte == '\n') try self.advanceTable(.line_end);
}

fn flushFallbackRow(self: *Renderer) !void {
    var storage: [fence_limit]u8 = undefined;
    const line = storage[0..self.table_len];
    @memcpy(line, self.held[0..line.len]);
    self.table_len = 0;
    var cells: Table.Cells = .{ .line = line };
    var emitted: usize = 0;
    while (cells.next()) |cell| {
        const start = cell.ptr - line.ptr;
        try self.safeSlice(line[emitted..start]);
        try self.sourceSlice(cell);
        try self.endProseLine();
        emitted = start + cell.len;
    }
    try self.safeSlice(line[emitted..]);
}

fn endTableFallback(self: *Renderer) !void {
    if (self.table_len != 0) try self.flushFallbackRow();
    if (self.destination == .viewport) try self.out.writeAll(TerminalText.full_width_off);
    try self.advanceTable(.boundary);
}

fn advanceTable(self: *Renderer, event: enum { begin, line_end, boundary, overflow }) !void {
    const before = self.table_progress;
    self.table_progress = switch (event) {
        .begin => .header,
        .overflow => .{ .fallback = switch (before) {
            .confirmed => .rows,
            .fallback => .oversized,
            else => .literal,
        } },
        .line_end, .boundary => switch (before) {
            .header => if (event == .line_end) .{ .separator = @intCast(self.table_len) } else .rejected,
            .separator => |start| confirmed: {
                const length = self.table_len - @intFromBool(event == .line_end);
                const bytes = self.held[self.block.retainedLength()..][0..length];
                break :confirmed if (Table.confirms(bytes[0 .. start - 1], bytes[start..])) .confirmed else .rejected;
            },
            .confirmed, .rejected => before,
            .fallback => |mode| if (event == .boundary) .header else if (mode == .oversized) .{ .fallback = .rows } else before,
        },
    };
    if (before != .confirmed and self.table_progress == .confirmed) try self.releaseTablePrefix(.table);
}

fn releaseTablePrefix(self: *Renderer, reason: Block.Release) !void {
    const offset = self.block.release(reason);
    if (offset == 0) return;
    var storage: [fence_limit]u8 = undefined;
    const end = offset + self.table_len;
    @memcpy(storage[0..end], self.held[0..end]);
    try self.paragraphText(storage[0..offset], false);
    @memcpy(self.held[0..self.table_len], storage[offset..end]);
}

fn flushTable(self: *Renderer) !void {
    try self.advanceTable(.boundary);
    var storage: [fence_limit]u8 = undefined;
    const length = self.table_len;
    @memcpy(storage[0..length], self.held[self.block.retainedLength()..][0..length]);
    self.table_len = 0;
    const bytes = storage[0..length];
    if (self.table_progress != .confirmed) return self.replayProse(bytes);
    const before: Commands.Cursor = if (self.commands) |commands| commands.cursor else .{};
    if (self.destination == .viewport) {
        if (try self.writeGrid(bytes)) return;
        if (self.commands) |commands| commands.cursor = before;
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var widths: [fence_limit]u16 = @splat(0);
    var row: usize = 0;
    while (lines.next()) |line| : (row += 1) {
        if (row == 1 or line.len == 0) continue;
        var cells: Table.Cells = .{ .line = line };
        var column: usize = 0;
        while (cells.next()) |cell| : (column += 1) {
            widths[column] = @max(widths[column], try self.tableCell(cell, false));
        }
    }
    if (self.commands) |commands| commands.cursor = before;
    var start: usize = 0;
    row = 0;
    while (start < bytes.len) : (row += 1) {
        const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
        if (row != 1) {
            self.table_header = row == 0;
            try self.transition(self.base());
            try self.safeSlice("  ");
            try self.transition(.{});
            var cells: Table.Cells = .{ .line = bytes[start..end] };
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
}

fn writeGrid(self: *Renderer, bytes: []const u8) !bool {
    var buffer: [TerminalText.grid_bytes]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);
    var staged = self.*;
    staged.out = &fixed;
    const empty_grid_rows = staged.retainTable(bytes) catch |err| switch (err) {
        error.WriteFailed => return false,
        else => return err,
    };
    if (empty_grid_rows + 4 * fixed.buffered().len > std.math.maxInt(u16)) return false;
    try self.out.writeAll(fixed.buffered());
    staged.out = self.out;
    self.* = staged;
    return true;
}

fn retainTable(self: *Renderer, bytes: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next().?;
    var delimiters: Table.Cells = .{ .line = lines.next().? };
    var row: ?[]const u8 = header;
    var rows: usize = 0;
    var columns: usize = 0;
    self.table_header = true;
    while (row) |line| : (row = lines.next()) {
        if (line.len == 0) break;
        var cells: Table.Cells = .{ .line = line };
        var column: usize = 0;
        while (cells.next()) |cell| : (column += 1) {
            const mark: TerminalText.TableMark = if (self.table_header)
                switch (Table.alignment(delimiters.next().?).?) {
                    .left => .left,
                    .center => .center,
                    .right => .right,
                }
            else if (column == 0) .row else .left;
            try self.out.writeAll(mark.code());
            _ = try self.tableCell(cell, true);
        }
        rows += 1;
        columns = @max(columns, column);
        self.table_header = false;
    }
    self.line_start = bytes[bytes.len - 1] == '\n' or std.mem.count(u8, bytes, "\n") == 1;
    if (self.line_start) try self.safe('\n');
    return columns * (2 * rows + 2);
}

fn replayProse(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| try self.markdownByte(byte);
}

fn tableCell(self: *Renderer, bytes: []const u8, forward: bool) !u16 {
    var measured: CellWidth = undefined;
    const output = self.out;
    measured.init(if (forward) output else null);
    self.out = &measured.writer;
    defer self.out = output;
    try self.transition(self.base());
    try self.sourceSlice(bytes);
    try self.finishProse();
    try self.transition(.{});
    try self.terminal_text.finish(self.out);
    self.resetProseContext();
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

const Tone = TerminalText.CodeTone;

fn zigLine(self: *Renderer, line: []const u8) !void {
    var storage: [fence_limit:0]u8 = undefined;
    @memcpy(storage[0..line.len], line);
    storage[line.len] = 0;
    var tokens = std.zig.Tokenizer.init(storage[0..line.len :0]);
    var offset: usize = 0;
    var tone = Tone.plain;
    while (true) {
        const token = tokens.next();
        const gap = line[offset..token.loc.start];
        if (std.mem.indexOf(u8, gap, "//")) |comment| {
            try self.codePart(&tone, .plain, gap[0..comment]);
            return self.codePart(&tone, .comment, line[offset + comment ..]);
        }
        try self.codePart(&tone, .plain, gap);
        const next: Tone = switch (token.tag) {
            .eof, .invalid => return self.codePart(&tone, .plain, line[token.loc.start..]),
            .doc_comment, .container_doc_comment => .comment,
            .string_literal, .multiline_string_literal_line, .char_literal, .number_literal => .literal,
            .builtin => .keyword,
            else => if (std.mem.startsWith(u8, @tagName(token.tag), "keyword_")) .keyword else .plain,
        };
        try self.codePart(&tone, next, line[token.loc.start..token.loc.end]);
        offset = token.loc.end;
    }
}

fn codePart(self: *Renderer, tone: *Tone, next: Tone, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    if (tone.* != next) {
        try self.terminal_text.finish(self.out);
        try self.out.writeAll(next.code());
        tone.* = next;
    }
    try self.safeSlice(bytes);
}

fn literalBlock(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| {
        try self.safe(byte);
        self.line_start = byte == '\n';
    }
}

fn sourceSlice(self: *Renderer, bytes: []const u8) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    for (bytes) |byte| try self.sourceByte(byte);
}

fn sourceByte(self: *Renderer, byte: u8) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    self.sourceSlash(byte);
    try self.prose(byte);
}

fn sourceSlash(self: *Renderer, byte: u8) void {
    if (byte == '/') if (self.commands) |commands| {
        commands.cursor.slash += 1;
    };
}

fn skipSource(self: *Renderer, bytes: []const u8) void {
    if (self.commands) |commands| commands.cursor.slash += std.mem.countScalar(u8, bytes, '/');
}

fn rewindSource(self: *Renderer, bytes: []const u8) void {
    if (self.commands) |commands| commands.cursor.slash -= std.mem.countScalar(u8, bytes, '/');
}

fn prose(self: *Renderer, byte: u8) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    return self.proseWithLinks(.{ .byte = byte }, .normal);
}

fn proseWithLinks(self: *Renderer, input: MarkdownLink.Input, mode: LinkMode) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    try self.proseByte(input, mode);
    if (self.inline_state.settleLink(self.span[0..self.span_len], false)) |marker| {
        try self.retryEmphasis(marker, mode);
    }
}

fn retryEmphasis(self: *Renderer, marker: u8, mode: LinkMode) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    var saved: [span_limit]u8 = undefined;
    var cursor = saved.len;
    var retry: ?u8 = marker;
    while (retry != null or cursor < saved.len) {
        if (retry) |start| {
            const suffix = self.span[start..self.span_len];
            self.rewindSource(suffix);
            cursor -= suffix.len;
            @memcpy(saved[cursor..][0..suffix.len], suffix);
            self.span_len = start;
            self.link_neighbor = @fromBackingInt(@intCast(self.span[start - 1]));
        }
        self.sourceSlash(saved[cursor]);
        try self.proseByte(.{ .byte = saved[cursor] }, mode);
        cursor += 1;
        retry = self.inline_state.settleLink(self.span[0..self.span_len], false);
    }
}

fn proseByte(self: *Renderer, input: MarkdownLink.Input, mode: LinkMode) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    if (self.link != .none) return self.linkByte(input);
    const byte = input.byte;
    const route = self.method.push(byte);
    const before = self.link_neighbor;
    self.link_neighbor = @fromBackingInt(@intCast(byte));
    if (!self.inline_state.plainByte(byte) and
        try self.applyInline(.{ .byte = .{
            .value = byte,
            .literal_ticks = mode == .literal_ticks,
            .literal_emphasis = mode == .literal_emphasis,
            .code_bytes = if (self.label_style == .none) &self.code_bytes else null,
        } }) != .prose) return;
    if (self.label_style != .none) return self.safe(byte);
    const local = (mode == .normal or mode == .bare_only or mode == .literal_emphasis) and before.beforeLocal();
    switch (byte) {
        '[', '!' => if (mode != .bare_only and mode != .bare_web) {
            self.inline_link = MarkdownLink.Parser.start(byte, .top_level).?;
            return self.startLink(.start_markdown, byte);
        },
        '<' => return self.startLink(.start_autolink, byte),
        'h', 'H' => if (before.beforeWeb()) return self.startLink(.start_bare, byte),
        'f' => if (local) return self.startLink(.start_bare, byte),
        '/', '~' => if (local) {
            const neighbor = @backingInt(before);
            self.local = .{ .route = route, .quote = if (neighbor == '\'' or neighbor == '"') neighbor else null };
            return self.startLink(.start_local, byte);
        },
        else => {},
    }
    return self.safe(byte);
}

fn renderInlineCode(self: *Renderer, width: usize) !void {
    const parent = self.base();
    try self.transition(.{ .bold = parent.bold, .italic = parent.italic, .underline = parent.underline, .code = true, .quiet = parent.quiet });
    try self.safeSlice(Backticks.content(self.span[width .. self.span_len - width]));
    try self.transition(parent);
}

fn renderInlineEmphasis(self: *Renderer, width: u3) !void {
    const parent = self.base();
    const outer: Style = .{ .bold = parent.bold or width >= 2, .italic = parent.italic or width != 2, .underline = parent.underline, .quiet = parent.quiet };
    const end = self.span_len - width;
    var start: usize = width;
    if (self.label_style == .none) {
        const saved = self.span;
        var cursor = start;
        while (Inline.nextOpener(saved[0..end], &self.code_bytes, cursor)) |pos| {
            cursor = pos + 1;
            const bytes = saved[pos..end];
            var scratch: [span_limit]u8 = undefined;
            const link = MarkdownLink.inlineAt(bytes, .top_level) orelse continue;
            const target: ?Target = switch (link.kind) {
                .link => |raw| self.markdownTarget(raw, &scratch) orelse continue,
                .image => null,
                .angle => |uri| .{ .address = uri },
            };
            try self.renderRetained(outer, start, pos);
            try self.renderEmphasizedLabel(outer, link, target);
            self.span = saved;
            start = pos + link.end;
            cursor = start;
        }
    }
    try self.renderRetained(outer, start, end);
    try self.transition(parent);
}

fn renderEmphasizedLabel(self: *Renderer, outer: Style, link: MarkdownLink.InlineLink, target: ?Target) (std.Io.Writer.Error || error{NoSpaceLeft})!void {
    const len = self.span_len;
    const code = self.code_bytes;
    const syntax = self.syntax_bytes;
    const state = self.inline_state;
    const neighbor = self.link_neighbor;
    self.clearSpan();
    self.inline_state = .{};
    self.label_parent = outer;
    defer {
        self.label_parent = .{};
        self.span_len = len;
        self.code_bytes = code;
        self.syntax_bytes = syntax;
        self.inline_state = state;
        self.link_neighbor = neighbor;
    }
    if (link.kind == .angle) {
        try self.openTarget(target.?);
        try self.safeSlice(link.label);
        try self.finishLabel('>');
    } else try self.showText(link.label, target);
}

fn renderRetained(self: *Renderer, outer: Style, start: usize, end: usize) !void {
    try self.transition(outer);
    for (start..end) |i| {
        if (Inline.bit(&self.syntax_bytes, i)) {
            try self.transition(outer);
            continue;
        }
        var style = outer;
        style.code = Inline.bit(&self.code_bytes, i);
        try self.transition(style);
        try self.safe(self.span[i]);
    }
    try self.transition(outer);
}

fn base(self: *const Renderer) Style {
    return .{ .bold = self.line_style or self.label_parent.bold, .italic = self.label_parent.italic, .underline = self.label_style == .link, .quiet = self.table_header };
}

fn linkByte(self: *Renderer, input: MarkdownLink.Input) !void {
    const byte = input.byte;
    switch (self.link) {
        .none => unreachable,
        .autolink => {
            const target = self.held[1..self.link_len];
            switch (MarkdownLink.angleByte(target, byte)) {
                .hold => {},
                .reject => return self.dropLink(byte),
                .match => |uri| {
                    self.releaseHeld(.end);
                    try self.openTarget(.{ .address = uri });
                    try self.safeSlice(target);
                    try self.finishLabel('>');
                    return;
                },
            }
        },
        .bare, .local => {
            const quote = if (self.link == .local) self.local.quote else null;
            if (quote) |close| {
                if (byte == close) {
                    try self.showBare(true);
                    return self.prose(byte);
                }
            } else {
                const delimiter = if (self.link == .local) localEnds(byte) else switch (MarkdownLink.bareByte(self.held[0..self.link_len], byte)) {
                    .hold => false,
                    .reject => return self.dropLink(byte),
                    .end => true,
                };
                if (self.adjacent.step(&self.inline_link, self.held[0..self.link_len], input, delimiter)) |end| {
                    try self.finishBare(end);
                    return self.prose(byte);
                }
                if (self.link_len == self.held.len) {
                    if (self.adjacent.boundary) |end| {
                        try self.finishBare(end);
                        return self.prose(byte);
                    }
                    if (self.link == .bare) return self.dropLink(byte);
                }
            }
            if (self.link == .local and ((self.link_len == 1 and ((self.held[0] == '~' and byte != '/') or
                (self.held[0] == '/' and byte == '/'))) or self.link_len == self.held.len))
            {
                try self.literalLink(.local_literal);
                _ = self.inline_state.step(.{ .literal_byte = byte }, "");
                return self.safe(byte);
            }
        },
        .local_literal => {
            const end = if (self.local.quote) |close| byte == close else localEnds(byte);
            if (end) {
                self.moveLink(.end);
                self.link_neighbor = .literal_path;
                return self.prose(byte);
            }
            _ = self.inline_state.step(.{ .literal_byte = byte }, "");
            return self.safe(byte);
        },
        .markdown_literal => {
            switch (self.inline_link.literalByte(byte)) {
                .start_bare => return self.holdOverflowByte(byte),
                .more => if (self.link_len != 0) return self.holdOverflowByte(byte),
                .complete => try self.endOverflow(true),
                .reject => {
                    try self.endOverflow(false);
                    return self.prose(byte);
                },
            }
            return self.literalMarkdownByte(byte);
        },
        .markdown => switch (self.inline_link.step(self.held[0..self.link_len], input)) {
            .hold => |fallback| if (self.link_len == self.held.len) switch (fallback) {
                .literal => {
                    try self.literalLink(.markdown_literal);
                    return self.literalMarkdownByte(byte);
                },
                .bare => |start| {
                    self.link_len = start;
                    try self.literalLink(.markdown_literal);
                    const tail = self.held[start..];
                    std.mem.copyForwards(u8, self.held[0..tail.len], tail);
                    self.link_len = @intCast(tail.len);
                    return self.holdOverflowByte(byte);
                },
                .replay_image => return self.dropLink(byte),
            },
            .reject => return self.rejectMarkdown(byte),
            .match => |matched| {
                const label = self.held[matched.label.start..matched.label.end];
                if (matched.kind == .image) return self.showText(label, null);
                return self.showMarkdownAddress(label, self.held[matched.target.start..matched.target.end], byte);
            },
        },
    }
    if (self.link_len == self.held.len) return self.dropLink(byte);
    self.held[self.link_len] = byte;
    self.link_len += 1;
}

fn showMarkdownAddress(self: *Renderer, label: []const u8, raw: []const u8, closer: u8) !void {
    var scratch: [fence_limit]u8 = undefined;
    const target = self.markdownTarget(raw, &scratch) orelse return self.rejectMarkdown(closer);
    return self.showText(label, target);
}

fn markdownTarget(self: *const Renderer, raw: []const u8, scratch: []u8) ?Target {
    const target = MarkdownLink.decode(raw, scratch) orelse return null;
    if (MarkdownLink.Address.parse(raw, target)) |address| return .{ .address = address };
    if (self.markdownLocalParts(target)) |parts| return .{ .local = parts };
    if (self.destination == .viewport and session_id.fromLink(target) != null) return .{ .session = target };
    return null;
}

fn endLink(self: *Renderer) !void {
    var replayed_with_lookahead = false;
    while (self.link != .none) {
        switch (self.link) {
            .bare, .local => try self.finishBare(self.adjacent.boundary orelse self.link_len),
            .local_literal => self.moveLink(.end),
            .markdown_literal => try self.endOverflow(false),
            .markdown => switch (self.inline_link.finish(self.held[0..self.link_len], replayed_with_lookahead)) {
                .lookahead => {
                    replayed_with_lookahead = true;
                    try self.recoverLabel();
                },
                .bare_web => try self.dropHeld(.bare_web),
                .bare_only => try self.dropHeld(.bare_only),
                .replay => try self.abandonMarkdown(),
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
        try self.proseWithLinks(.{ .byte = byte, .suffix = bytes[index..] }, .replay);
    }
}

fn startLink(self: *Renderer, event: LinkEvent, opener: u8) void {
    if (event == .start_local) if (self.commands) |commands| {
        commands.cursor.local = commands.cursor.slash;
    };
    self.moveLink(event);
    self.adjacent = .{};
    self.held[0] = opener;
    self.link_len = 1;
}

fn moveLink(self: *Renderer, event: LinkEvent) void {
    self.link = self.link.next(event).?;
}

fn releaseHeld(self: *Renderer, event: LinkEvent) void {
    self.moveLink(event);
    self.link_len = 0;
}

fn rejectMarkdown(self: *Renderer, byte: u8) !void {
    try self.abandonMarkdown();
    try self.prose(byte);
}

fn abandonMarkdown(self: *Renderer) !void {
    if (self.inline_link.angleDestination(self.held[0..self.link_len])) return self.literalLink(.end);
    return self.dropHeld(.replay);
}

fn dropLink(self: *Renderer, byte: u8) !void {
    try self.dropHeld(.replay);
    try self.prose(byte);
}

fn dropHeld(self: *Renderer, mode: LinkMode) !void {
    const length = self.link_len;
    self.releaseHeld(.end);
    try self.safe(self.held[0]);
    self.link_neighbor = @fromBackingInt(@intCast(self.held[0]));
    _ = self.inline_state.step(.{ .literal_byte = self.held[0] }, "");
    if (mode == .bare_only) self.rewindSource(self.held[1..length]);
    for (1..length) |index| {
        const byte = self.held[index];
        if (mode == .bare_only) self.sourceSlash(byte);
        try self.proseWithLinks(.{ .byte = byte }, mode);
    }
}

fn finishBare(self: *Renderer, end: usize) !void {
    const bytes = self.held[0..self.link_len];
    const quoted = self.link == .local and self.local.quote != null;
    self.link_len = @intCast(if (quoted) unmatchedPathEnd(bytes[0..end]) else end);
    const tail = bytes[self.link_len..];
    try self.showBare(false);
    self.rewindSource(tail);
    try self.sourceSlice(tail);
}

fn showBare(self: *Renderer, quoted: bool) !void {
    const length = self.link_len;
    const file = self.link == .local or std.mem.startsWith(u8, self.held[0..length], "file:///");
    const punctuation: []const u8 = if (file) ".,:;!?'\"" else ".,:;!?'\"*";
    const end = if (quoted) length else trimmedEnd(self.held[0..length], 1, punctuation);
    const closer = if (quoted) end else self.inline_state.beforeCloser(self.held[0..end]);
    const label = self.held[0..if (closer < end) trimmedEnd(self.held[0..closer], 1, punctuation) else end];
    if (self.link == .local and (self.local.route or (self.local.quote != null and !quoted) or LocalCandidate.ambiguous(label))) return self.literalLink(.end);
    if (self.link == .local) if (self.commands) |commands| {
        if (commands.matches(commands.cursor.local, label)) return self.literalLink(.end);
    };
    const target: Target = switch (self.link) {
        .local => .{ .local = self.localParts(label) orelse return self.literalLink(.end) },
        .bare => .{ .address = MarkdownLink.Address.parse(label, label) orelse return self.literalLink(.end) },
        else => unreachable,
    };
    self.releaseHeld(.end);
    try self.openTarget(target);
    try self.safeSlice(label);
    try self.finishLabel(label[label.len - 1]);
    for (self.held[label.len..length]) |byte| try self.prose(byte);
}

fn trimmedEnd(bytes: []const u8, minimum: usize, punctuation: []const u8) usize {
    var end = bytes.len;
    const opens = "({[";
    const closes = ")}]";
    var excess: [opens.len]isize = @splat(0);
    for (bytes) |byte| {
        if (std.mem.indexOfScalar(u8, opens, byte)) |index| excess[index] -= 1;
        if (std.mem.indexOfScalar(u8, closes, byte)) |index| excess[index] += 1;
    }
    while (end > minimum) : (end -= 1) {
        const last = bytes[end - 1];
        if (std.mem.indexOfScalar(u8, closes, last)) |index| {
            if (excess[index] <= 0) break;
            excess[index] -= 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, punctuation, last) == null) break;
    }
    return end;
}

fn holdOverflowByte(self: *Renderer, byte: u8) !void {
    if (self.link_len >= TerminalText.max_link_bytes or byte <= ' ' or byte == '\\') {
        try self.safeSlice(self.held[0..self.link_len]);
        self.link_len = 0;
        return self.literalMarkdownByte(byte);
    }
    self.held[self.link_len] = byte;
    self.link_len += 1;
}

fn endOverflow(self: *Renderer, complete: bool) !void {
    const bytes = self.held[0..self.link_len];
    if (bytes.len == 0) return self.moveLink(.end);
    var scratch: [TerminalText.max_link_bytes]u8 = undefined;
    if (!complete or !TerminalText.linkTarget(bytes) or std.mem.indexOfAny(u8, bytes, "\\<>\"`") != null or
        !std.mem.eql(u8, bytes, MarkdownLink.decode(bytes, &scratch) orelse "")) return self.literalLink(.end);
    self.releaseHeld(.end);
    try self.openTarget(.{ .address = .{ .bytes = bytes } });
    try self.safeSlice(bytes);
    try self.finishLabel(bytes[bytes.len - 1]);
}

fn literalMarkdownByte(self: *Renderer, byte: u8) !void {
    self.link_neighbor = @fromBackingInt(@intCast(byte));
    _ = self.inline_state.step(.{ .literal_byte = byte }, "");
    try self.safe(byte);
}

fn literalLink(self: *Renderer, event: LinkEvent) !void {
    const length = self.link_len;
    self.releaseHeld(event);
    try self.safeSlice(self.held[0..length]);
    self.link_neighbor = @fromBackingInt(@intCast(self.held[length - 1]));
    _ = self.inline_state.step(.{ .literal_byte = self.held[length - 1] }, "");
}

const LocalParts = struct { home: []const u8, tail: []const u8 };

fn localParts(self: *const Renderer, path: []const u8) ?LocalParts {
    if (path.len == 0) return null;
    const tilde = path[0] == '~';
    if (path.len <= @as(usize, if (tilde) 2 else 1) or !MarkdownLink.validPath(path, tilde)) return null;
    var home = if (tilde) self.home else "";
    if (tilde and !MarkdownLink.validPath(home, false)) return null;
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

fn encodedSize(bytes: []const u8) ?usize {
    var size: usize = 0;
    for (bytes) |byte| {
        size += if (MarkdownLink.uriPlain(byte)) @as(usize, 1) else 3;
        if (size > TerminalText.max_link_bytes) return null;
    }
    return size;
}

fn writeEncoded(out: *std.Io.Writer, bytes: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (bytes) |byte| {
        if (MarkdownLink.uriPlain(byte)) try out.writeByte(byte) else try out.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] });
    }
}

fn unmatchedPathEnd(bytes: []const u8) usize {
    var escaped = false;
    for (bytes, 0..) |byte, i| {
        if (localEnds(byte) and (!escaped or std.ascii.isWhitespace(byte))) return i;
        escaped = byte == '\\' and !escaped;
    }
    return bytes.len;
}

fn localEnds(byte: u8) bool {
    return byte == ' ' or byte == '\t' or std.mem.indexOfScalar(u8, "<>\"`", byte) != null;
}

fn showText(self: *Renderer, label: []const u8, target: ?Target) !void {
    self.releaseHeld(.end);
    const outer = self.inline_state;
    if (outer.streamingEmphasis()) self.inline_state = .{};
    defer if (outer.streamingEmphasis()) {
        self.inline_state = outer;
        _ = self.inline_state.step(.{ .reset_context = ')' }, "");
    };
    if (target) |link| try self.openTarget(link) else try self.setLabelStyle(.image);
    _ = self.inline_state.step(.{ .literal_byte = ' ' }, "");
    try self.showLabel(label, target == null);
    _ = try self.applyInline(.{ .span_end = .label });
    try self.finishLabel(')');
}

fn showLabel(self: *Renderer, bytes: []const u8, in_alt: bool) !void {
    var index: usize = 0;
    while (index < bytes.len) {
        const byte = bytes[index];
        if (in_alt and byte == '`') {
            const width = try self.replayLiteralTicks(bytes[index..]);
            if (width != 0) {
                index += width;
                continue;
            }
        }
        const image = byte == '!';
        if ((image or (in_alt and byte == '[')) and
            try self.applyInline(.{ .label_neighbor = if (image) .bang else .bracket }) == .label_opener)
        {
            if (MarkdownLink.inlineAt(bytes[index..], .nested)) |nested| {
                _ = self.inline_state.step(.{ .reset_context = '[' }, "");
                try self.showLabel(nested.label, in_alt or image);
                _ = try self.applyInline(.{ .label_neighbor = .alt_end });
                index += nested.end;
                _ = self.inline_state.step(.{ .reset_context = bytes[index - 1] }, "");
                continue;
            }
        }
        try self.prose(byte);
        index += 1;
    }
}

const Target = union(enum) { local: LocalParts, address: MarkdownLink.Address, session: []const u8 };

fn openTarget(self: *Renderer, target: Target) !void {
    try self.terminal_text.finish(self.out);
    try self.out.writeAll(TerminalText.link_open);
    switch (target) {
        .local => |parts| {
            try self.out.writeAll("file://");
            try writeEncoded(self.out, parts.home);
            try writeEncoded(self.out, parts.tail);
        },
        .address => |address| try self.out.writeAll(address.bytes),
        .session => |uri| try self.out.writeAll(uri),
    }
    try self.out.writeAll(TerminalText.link_end);
    try self.setLabelStyle(.link);
}

fn setLabelStyle(self: *Renderer, style: LabelStyle) !void {
    self.label_style = style;
    try self.transition(self.base());
}

fn finishLabel(self: *Renderer, last_byte: u8) !void {
    _ = self.inline_state.step(.{ .reset_context = last_byte }, "");
    const linked_label = self.label_style == .link;
    try self.setLabelStyle(.none);
    try self.terminal_text.finish(self.out);
    if (linked_label) try self.out.writeAll(TerminalText.link_close);
    self.method = .{};
    self.link_neighbor = .linked;
}

fn transition(self: *Renderer, requested: Style) !void {
    if (std.meta.eql(self.active_style, requested)) return;
    try self.terminal_text.finish(self.out);
    var previous = self.active_style;
    var next = requested;
    if (!self.colour) {
        if (self.destination != .viewport) {
            previous.code = false;
            next.code = false;
        }
        previous.quiet = false;
        next.quiet = false;
    }
    if (!std.meta.eql(previous, Style{})) try self.out.writeAll("\x1b[0m");
    if (next.bold) try self.out.writeAll("\x1b[1m");
    if (next.italic) try self.out.writeAll("\x1b[3m");
    if (next.underline) try self.out.writeAll("\x1b[4m");
    if (next.code) {
        try self.out.writeAll(if (self.destination == .viewport) TerminalText.inline_code else "\x1b[94m");
    } else if (next.quiet) try self.out.writeAll("\x1b[90m");
    self.active_style = requested;
}

fn setBit(bits: *Inline.Bits, index: usize, value: bool) void {
    const mask = @as(u8, 1) << @intCast(index % 8);
    if (value) bits[index / 8] |= mask else bits[index / 8] &= ~mask;
}

const InlineContinuation = enum { handled, prose, label_opener };

fn applyInline(self: *Renderer, input: Inline.Input) (std.Io.Writer.Error || error{NoSpaceLeft})!InlineContinuation {
    const byte = if (input == .byte) input.byte.value else 0;
    while (true) {
        const next = self.inline_state.step(input, self.span[0..self.span_len]);
        switch (next.effect) {
            .done => return .handled,
            .prose => return .prose,
            .label_opener => return .label_opener,
            .text => try self.safe(byte),
            .append => {
                self.span[self.span_len] = byte;
                self.span_len += 1;
            },
            .overflow => if (self.label_style == .none and self.inline_state.streamingEmphasis()) {
                const width = self.inline_state.restartEmphasis();
                self.rewindSource(&.{byte});
                try self.replaySpanLinks(width, .normal);
                try self.sourceByte(byte);
            } else {
                try self.emitLiteralSpan();
                try self.safe(byte);
            },
            .reject_run => {
                try self.emitLiteralSpan();
                try self.safe(byte);
            },
            .emit_literal => try self.emitLiteralSpan(),
            .emit_unmatched_emphasis => {
                if (std.mem.allEqual(u8, &self.syntax_bytes, 0)) {
                    try self.emitLiteralSpan();
                } else {
                    try self.renderRetained(self.base(), 0, self.span_len);
                    self.clearSpan();
                }
            },
            .render_emphasis => |width| {
                try self.renderInlineEmphasis(width);
                self.clearSpan();
            },
            .render_code => |width| {
                try self.renderInlineCode(width);
                self.clearSpan();
            },
            .mark_code => |code| self.markInlineCode(code.start, code.width),
            .replay_code => |replay| try self.replayUnmatchedCode(replay.end_of_opener, replay.emit_prefix),
            .replay_links => |replay| {
                try self.replaySpanLinks(replay.width, if (replay.literal_emphasis) .literal_emphasis else .normal);
                try self.endLink();
            },
            .retry_emphasis => |marker| {
                try self.retryEmphasis(marker, .normal);
                try self.endLink();
            },
        }
        if (!next.again) return .handled;
    }
}

fn markInlineCode(self: *Renderer, start: usize, width: usize) void {
    const raw = self.span[start + width .. self.span_len - width];
    const content = Backticks.content(raw);
    const first = start + width + (raw.len - content.len) / 2;
    for (start..first) |i| setBit(&self.syntax_bytes, i, true);
    for (first..first + content.len) |i| setBit(&self.code_bytes, i, true);
    for (first + content.len..self.span_len) |i| setBit(&self.syntax_bytes, i, true);
}

fn clearSpan(self: *Renderer) void {
    self.span_len = 0;
    @memset(&self.code_bytes, 0);
    @memset(&self.syntax_bytes, 0);
}

fn emitLiteralSpan(self: *Renderer) !void {
    try self.safeSlice(self.span[0..self.span_len]);
    self.clearSpan();
}

fn resetProseContext(self: *Renderer) void {
    self.method = .{};
    self.link_neighbor = .start;
    _ = self.inline_state.step(.{ .reset_context = ' ' }, "");
}

fn finishProse(self: *Renderer) !void {
    try self.endLink();
    _ = try self.applyInline(.{ .span_end = .prose });
}

fn replaySpanLinks(self: *Renderer, width: u3, mode: LinkMode) !void {
    var saved: [span_limit]u8 = undefined;
    const bytes = saved[0..self.span_len];
    @memcpy(bytes, self.span[0..self.span_len]);
    self.clearSpan();
    try self.safeSlice(bytes[0..width]);
    self.link_neighbor = @fromBackingInt(@intCast(bytes[width - 1]));
    self.rewindSource(bytes[width..]);
    for (bytes[width..]) |byte| {
        self.sourceSlash(byte);
        try self.proseWithLinks(.{ .byte = byte }, mode);
    }
}

fn replayUnmatchedCode(self: *Renderer, end_of_opener: usize, emit_prefix: bool) !void {
    var storage: [span_limit]u8 = undefined;
    const suffix = storage[end_of_opener..self.span_len];
    @memcpy(suffix, self.span[end_of_opener..self.span_len]);
    self.rewindSource(suffix);
    self.span_len = @intCast(end_of_opener);
    if (emit_prefix) try self.emitLiteralSpan();
    self.link_neighbor = @fromBackingInt(@intCast('`'));
    var index: usize = 0;
    while (index < suffix.len) {
        const width = try self.replayLiteralTicks(suffix[index..]);
        if (width != 0) {
            index += width;
        } else {
            try self.sourceByte(suffix[index]);
            index += 1;
        }
    }
    try self.endLink();
}

fn replayLiteralTicks(self: *Renderer, bytes: []const u8) !usize {
    if (self.link != .none) return 0;
    const width = self.inline_state.literalTicks(bytes);
    for (bytes[0..width]) |tick| try self.proseWithLinks(.{ .byte = tick }, .literal_ticks);
    return width;
}

fn safeSlice(self: *Renderer, bytes: []const u8) !void {
    for (bytes) |byte| try self.safe(byte);
}

fn safe(self: *Renderer, byte: u8) !void {
    try self.terminal_text.feed(self.out, &.{byte});
}

test "bounded ordered list prefixes keep their indentation and marker when rendered" {
    const digits = "123456";
    for (0..5) |indent| {
        for (1..digits.len + 1) |width| {
            const spaces = "    "[0..indent];
            var input: [24]u8 = undefined;
            const line = try std.fmt.bufPrint(&input, "{s}{s}. item\n", .{ spaces, digits[0..width] });
            var styled: [32]u8 = undefined;
            const expected = if (indent <= 3 and width <= 5)
                try std.fmt.bufPrint(&styled, "{s}\x1b[1m{s}.\x1b[0m item\n", .{ spaces, digits[0..width] })
            else
                line;
            try expectSplitRendering(line, expected);
        }
    }
}

fn headerBytes(comptime line: ?u64, comptime language: []const u8) []const u8 {
    comptime {
        var storage: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        (TerminalText.CodeHeader{ .line = line, .language = language }).write(&writer) catch unreachable;
        const header = storage[0..writer.end].*;
        return &header;
    }
}

test "nested quote rails surround links, blank lines and the chosen fence at every split" {
    const rail = TerminalText.quote_leader;
    const pair = rail ++ rail;
    const body = "> # Outer\n>\n> > [docs](/x) `x`\n> > ```zig extra\n>>   return x > 0; // ok\n> >\n> > > 雪\t\x1b\n> > ```\n" ++
        "\\> escaped\n~~~other\n> return 4;\n~~~";
    const plain = comptime Tone.plain.code();
    const end = "\n\x1b[0m";
    const expected = comptime rail ++ "\x1b[1mOuter\x1b[0m\n" ++ rail ++ "\n" ++ pair ++ linked("file:///x", "docs") ++
        " " ++ TerminalText.inline_code ++ "x\x1b[0m\n" ++ TerminalText.full_width_on ++ pair ++ headerBytes(3, "zig") ++
        pair ++ plain ++ "  " ++ Tone.keyword.code() ++ "return" ++ plain ++ " x > " ++ Tone.literal.code() ++ "0" ++ plain ++ "; " ++ Tone.comment.code() ++ "// ok" ++ end ++
        pair ++ plain ++ end ++ pair ++ plain ++ "> 雪\t\\x1b" ++ end ++ TerminalText.full_width_off ++
        "\\> escaped\n" ++ TerminalText.full_width_on ++ headerBytes(9, "other") ++ plain ++ "> return 4;" ++ end ++ TerminalText.full_width_off;
    try expectRendered(body, expected);
    try expectCited(.{ .viewport = .unicode }, true, "【0†source】" ++ body, expected);
}

test "an interrupted or oversized quoted fence stays literal and releases the next block" {
    const broken = "> > ```zig\n> > \x1b\n";
    const literal = "> > ```zig\n> > \\x1b\n";
    try expectRendered(broken, literal);
    try expectRendered("> > Foo\n> > ---", TerminalText.quote_leader ++ TerminalText.quote_leader ++ "Foo\n" ++ TerminalText.quote_leader ++ TerminalText.quote_leader ++ "---");
    try expectRendered(broken ++ "> # Outside", literal ++ TerminalText.quote_leader ++ "\x1b[1mOutside\x1b[0m");
    try expectRendered(broken ++ "```\nok\n```", comptime literal ++ TerminalText.full_width_on ++ headerBytes(2, "") ++ Tone.plain.code() ++ "ok\n\x1b[0m" ++ TerminalText.full_width_off);
    const large = "> ~~~\n> " ++ @as([fence_limit]u8, @splat('x')) ++ "\n> ~~~\n";
    try expectRendered(large ++ "# Outside", TerminalText.full_width_on ++ large ++ TerminalText.full_width_off ++ "\x1b[1mOutside\x1b[0m");
}

test "Zig token colors preserve gaps, comments and malformed bytes without exposing terminal controls" {
    const input = "```Zig\nconst x = \"//\";\n/// docs\n\t\x00\x1b e\u{301} 雪\n```";
    const expected = comptime TerminalText.full_width_on ++ headerBytes(0, "Zig") ++ Tone.plain.code() ++ Tone.keyword.code() ++ "const" ++
        Tone.plain.code() ++ " x = " ++ Tone.literal.code() ++ "\"//\"" ++ Tone.plain.code() ++ ";\n\x1b[0m" ++
        Tone.plain.code() ++ Tone.comment.code() ++ "/// docs\n\x1b[0m" ++ Tone.plain.code() ++ "\t\\x00\\x1b e\u{301} 雪\n\x1b[0m" ++ TerminalText.full_width_off;
    try expectRendered(input, expected);
}

test "top-level fence display deindents complete blocks and replays incomplete or overlong input" {
    const code_on = comptime TerminalText.full_width_on ++ headerBytes(0, "sh") ++ Tone.plain.code();
    const code_off = "\x1b[0m" ++ TerminalText.full_width_off;
    const row_break = comptime "\x1b[0m" ++ Tone.plain.code();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "   ```sh extra-info\n    echo `hello`\n   ```  \t\n`inline`\n", code_on ++ " echo `hello`\n" ++ code_off ++ TerminalText.inline_code ++ "inline\x1b[0m\n" },
        .{ "   ```sh\n  echo hi\n   ```", code_on ++ "echo hi\n" ++ code_off },
        .{ "~~~~ example `quoted`\n~~~\n````\n    ~~~~\n~~~~ trailing\n ~~~~~ \t", comptime TerminalText.full_width_on ++ headerBytes(0, "example") ++ Tone.plain.code() ++ "~~~\n" ++ row_break ++ "````\n" ++ row_break ++ "    ~~~~\n" ++ row_break ++ "~~~~ trailing\n" ++ code_off },
        .{ "````\nx\n```\n`````\n", comptime TerminalText.full_width_on ++ headerBytes(0, "") ++ Tone.plain.code() ++ "x\n" ++ row_break ++ "```\n" ++ code_off },
        .{ "```bad `info`\n# Next\n", "```bad `info`\n\x1b[1mNext\x1b[0m\n" },
        .{ "    ~~~bad indent\n# Next\n", "    ~~~bad indent\n\x1b[1mNext\x1b[0m\n" },
        .{ "```\r\nx\r\n```\r\n# Next\n", "```\\x0d\nx\\x0d\n```\\x0d\n\x1b[1mNext\x1b[0m\n" },
        .{ "~~~\r\nx\r\n~~~\r\n# Next\n", "~~~\\x0d\nx\\x0d\n~~~\\x0d\n\x1b[1mNext\x1b[0m\n" },
        .{ "~~~ pending\n# Literal\n", "~~~ pending\n# Literal\n" },
        .{ "~~~", "~~~" },
        .{ "", "" },
        .{ "```\n```\n", comptime TerminalText.full_width_on ++ headerBytes(0, "") ++ TerminalText.full_width_off },
    };
    for (cases) |case| try expectRendered(case[0], case[1]);
    try expectSplitRendering("```\n```\n", "");

    const split_cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "```", .expected = "```" },
        .{ .input = "````x\n", .expected = "````x\n" },
        .{ .input = "```sh\n  echo hi\n", .expected = "```sh\n  echo hi\n" },
        .{ .input = "```sh\n\x1b[40mnot a marker\n```\n", .expected = "  \\x1b[40mnot a marker\n" },
    };
    for (split_cases) |case| try expectSplitRendering(case.input, case.expected);

    const prefix_fill: [125]u8 = @splat('i');
    const short = "```" ++ prefix_fill[0..124].*;
    const long = "```" ++ prefix_fill;
    try expectRendered(short ++ "\nx\n```\n# next\n", comptime TerminalText.full_width_on ++ headerBytes(0, "code") ++ Tone.plain.code() ++ "x\n" ++ code_off ++ "\x1b[1mnext\x1b[0m\n");
    try expectRendered(long ++ "\n# next\n", long ++ "\n\x1b[1mnext\x1b[0m\n");
    try expectSplitRendering(long ++ "\n", long ++ "\n");

    const fill: [4096]u8 = @splat('x');
    const opener = "```sh\n";
    const close = "\n```";
    const next = "# next\n";
    const styled_next = "\x1b[1mnext\x1b[0m\n";
    for (4095..4098) |size| {
        for ([_]bool{ false, true }) |at_eof| {
            const ending: []const u8 = if (at_eof) "" else "\n";
            const row = fill[0 .. size - opener.len - close.len - ending.len];
            const after: []const u8 = if (at_eof) "" else next;
            const after_shown: []const u8 = if (at_eof) "" else styled_next;
            var input: [4200]u8 = undefined;
            const raw = try std.fmt.bufPrint(&input, "{s}{s}{s}{s}{s}", .{ opener, row, close, ending, after });
            var expected: [4200]u8 = undefined;
            const shown = if (size <= 4096)
                try std.fmt.bufPrint(&expected, "  {s}\n{s}", .{ row, after_shown })
            else
                try std.fmt.bufPrint(&expected, "{s}{s}{s}{s}{s}", .{ opener, row, close, ending, after_shown });
            try expectBlockAtBoundaries(raw, shown, true);
        }
    }
    const midline = "~~~~sh\n" ++ fill[0 .. fill.len - "~~~~sh\n".len].* ++ "~~~~\n~~~\n````\n# still code\n~~~~~ \t\n";
    try expectBlockAtBoundaries(midline ++ next, midline ++ styled_next, true);
}

fn expectBlockAtBoundaries(input: []const u8, expected: []const u8, colour: bool) !void {
    for (0..input.len + 1) |split| {
        if (!windowEdge(input, split)) continue;
        var bytes: [8200]u8 = undefined;
        var output = std.Io.Writer.fixed(&bytes);
        var renderer: Renderer = .{ .out = &output, .colour = colour };
        try renderer.feed(input[0..split]);
        try renderer.feed(input[split..]);
        try renderer.finish();
        try std.testing.expectEqualStrings(expected, output.buffered());
    }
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
        .{ "```\r\nx\r\n```", null },
        .{ "~~~\r\nx\r\n~~~", null },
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
                try std.testing.expect(found != null);
                const range = found.?;
                try std.testing.expectEqualStrings(expected, case[0][@intCast(range.start)..][0..@intCast(range.length)]);
            } else try std.testing.expect(found == null);
        }
    }
}

test "chosen and latest fences use opening source lines and original quoted byte ranges" {
    const first = "> >   return x > 0;\n>>\n> > > literal【0†source】";
    const source = "\n> > ~~~zig【0†source】\n" ++ first ++ "\n> > " ++ @as([300]u8, @splat('~')) ++
        "\n> ```broken\n> interrupted\n```text\n> unquoted\n```";
    for ([_]struct { ?u64, ?[]const u8, u8 }{
        .{ 1, first, 2 }, .{ 2, null, 0 }, .{ 6, null, 0 }, .{ 8, "> unquoted", 0 }, .{ null, "> unquoted", 0 },
    }) |case| for (0..source.len + 1) |split| {
        var code: LastCode = .{ .wanted = case[0] };
        code.feed(source[0..split]);
        code.feed(source[split..]);
        const result = code.finish();
        try std.testing.expectEqual(case[2], code.quote_depth);
        if (case[1]) |expected| {
            const range = result orelse return error.MissingCode;
            try std.testing.expectEqualStrings(expected, source[range.start..][0..range.length]);
        } else try std.testing.expectEqual(null, result);
    };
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

test "SUI-167 an assistant answer leaves out printable citations wherever they stand" {
    const marker = "【0†source】";
    const templates = [_][]const u8{
        "Zig is fast. {}Rust too.",
        "# Title {}here\n",
        "**Bold {}** and *emphasis{}*",
        "[a link {}](https://example.test/a)",
        "| A {} |\n| --- |\n| b{} |\n",
        "- item\n  continued {}",
        "https://example.test/a{}",
        "https://example.test/a{} next",
        "\"/tmp/file.txt\"{}",
        "```\ncode\n```\nafter {}it",
        "`code{}` and\n```\nfenced{}\n```\n",
        "[a file](/tmp/x{})",
    };
    for (templates) |template| {
        var with: [256]u8 = undefined;
        var without: [256]u8 = undefined;
        const marked = try replaceAll(&with, template, marker);
        const bare = try replaceAll(&without, template, "");
        var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer expected.deinit();
        var plain: Renderer = .{ .out = &expected.writer, .destination = .{ .viewport = .wcwidth } };
        try plain.feed(bare);
        try plain.finish();
        try expectCited(.{ .viewport = .wcwidth }, true, marked, expected.written());
    }
    const unfiltered = [_]struct { Destination, bool }{ .{ .terminal, true }, .{ .{ .viewport = .wcwidth }, false } };
    for (unfiltered) |case| {
        var kept = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer kept.deinit();
        var renderer: Renderer = .{ .out = &kept.writer, .destination = case[0], .citations = citationFilter(case[0], case[1]) };
        try renderer.feed("a " ++ marker ++ " b");
        try renderer.finish();
        try std.testing.expect(std.mem.indexOf(u8, kept.written(), marker) != null);
    }

    const Capture = struct {
        body: [64]u8 = undefined,
        len: usize = 0,

        fn capture(raw: *anyopaque, body: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            @memcpy(self.body[0..body.len], body);
            self.len = body.len;
        }
    };
    const viewport: Destination = .{ .viewport = .unicode };
    const diagram = "```" ++ marker ++ "mermaid " ++ marker ++ "\nA -->" ++ marker ++ " B\n```" ++ marker ++ "\nafter" ++ marker ++ " it";
    for (0..diagram.len + 1) |split| {
        var captured: Capture = .{};
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .destination = viewport, .citations = citationFilter(viewport, true), .diagrams = .{ .context = &captured, .capture = Capture.capture } };
        try renderer.feed(diagram[0..split]);
        try renderer.feed(diagram[split..]);
        try renderer.finish();
        try std.testing.expectEqualStrings("A --> B\n", captured.body[0..captured.len]);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "after it") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), marker) == null);
    }
}

test "SUI-167 a marked fence opens, closes and copies as it is drawn" {
    const marker = "【0†source】";
    const Case = struct { text: []const u8, copied: ?[]const u8 };
    inline for (.{ "```", "~~~" }) |fence| for ([_]Case{
        .{ .text = fence ++ "\nold\n" ++ fence ++ "\n" ++ fence ++ "\nnew\n" ++ fence ++ marker, .copied = "new" },
        .{ .text = fence ++ marker ++ "\nnew\n" ++ marker ++ fence ++ "\n", .copied = "new" },
        .{ .text = fence ++ "\na" ++ marker ++ "\n" ++ fence, .copied = "a" ++ marker },
        .{ .text = fence ++ "\nnew\n  " ++ marker ++ "  " ++ fence ++ "\nafter", .copied = null },
    }) |case| for (0..case.text.len + 1) |split| {
        var code: LastCode = .{};
        code.feed(case.text[0..split]);
        code.feed(case.text[split..]);
        const range = code.finish();
        try std.testing.expectEqual(case.copied != null, range != null);
        if (case.copied) |copied| try std.testing.expectEqualStrings(copied, case.text[range.?.start..][0..range.?.length]);
    };
}

fn expectCited(destination: Destination, assistant: bool, input: []const u8, expected: []const u8) !void {
    for (0..input.len + 1) |split| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer, .destination = destination, .citations = citationFilter(destination, assistant) };
        try renderer.feed(input[0..split]);
        for (input[split..]) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        try std.testing.expectEqualStrings(expected, output.written());
    }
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
        try expectRendered("See [review](rui-session:k7m2qx).", "See " ++ comptime linked("rui-session:k7m2qx", "review") ++ ".");
        try expectRendered("[review](rui-session&#58;k7m2qx 'title')", comptime linked("rui-session:k7m2qx", "review"));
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
        const terminal_source = "[review](rui-session&#58;k7m2qx 'title')";
        try renderer.feed(terminal_source);
        try renderer.finish();
        try std.testing.expectEqualStrings(terminal_source, output.written());
    }
    {
        try expectRendered("See [github.com](https://github.com/a/b).", "See " ++ comptime linked("https://github.com/a/b", "github.com") ++ ".");
        try expectRendered("Zig 0.17 ([ziglang.org](https://ziglang.org/download/))\n", "Zig 0.17 (" ++ comptime linked("https://ziglang.org/download/", "ziglang.org") ++ ")\n");
        try expectRendered("[`main.zig`](https://x.dev/m) and [*a* b](http://y.dev/(1))", TerminalText.link_open ++ "https://x.dev/m" ++ TerminalText.link_end ++ "\x1b[4m\x1b[0m\x1b[4m" ++ TerminalText.inline_code ++ "main.zig\x1b[0m\x1b[4m\x1b[0m" ++ TerminalText.link_close ++ " and " ++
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
        try expectRendered("[a](./b) [c](https://d.dev)", "[a](./b) " ++ comptime linked("https://d.dev", "c"));
        try expectRendered("[a](https://x\x1b)", "[a](" ++ comptime linked("https://x", "https://x") ++ "\\x1b)");
        try expectRendered("`https://x.dev` ok", TerminalText.inline_code ++ "https://x.dev\x1b[0m ok");
        try expectRendered("[a](https://x\nnext", "[a](" ++ comptime linked("https://x", "https://x") ++ "\nnext");
    }
    {
        const long = "https://" ++ @as([TerminalText.max_link_bytes]u8, @splat('a'));
        try expectRendered(long ++ " ok", long ++ " ok");
        const angle_label = @as([fence_limit - "[](</tmp/ok>".len]u8, @splat('a'));
        const after = " " ++ comptime linked("file:///tmp/next", "next");
        try expectRendered("[" ++ angle_label ++ "](</tmp/ok>) [next](/tmp/next)", comptime linked("file:///tmp/ok", &angle_label) ++ after);
        const overflow = "[" ++ angle_label ++ "b](</tmp/ok>)";
        try expectRendered(overflow ++ " [next](/tmp/next)", overflow ++ after);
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
            "a/b x/tmp/a x~/a ./a ../a ~user/a //host/a ///tmp/a ftp://x/a httpx:/x file://host/tmp/a",
            "[label](file://host/tmp/a)",
            "\\/tmp/a \\~/a",
        }) |input| try expectRenderedHome(input, input, "/home/test");
        try expectRenderedHome("~user/a;/tmp/b //host/~/b /tmp/ok;", "~user/a;/tmp/b //host/~/b " ++ comptime linked("file:///tmp/ok", "/tmp/ok") ++ ";", "/home/test");
        try expectRenderedHome("`~/a` *~/b* **/tmp/c**\n```\n/tmp/d ~/e\n```\n", TerminalText.inline_code ++ "~/a\x1b[0m \x1b[3m~/b\x1b[0m \x1b[1m/tmp/c\x1b[0m\n" ++ comptime TerminalText.full_width_on ++ headerBytes(1, "") ++ Tone.plain.code() ++ "/tmp/d ~/e\n\x1b[0m" ++ TerminalText.full_width_off, "/home/test");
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
        try expectRendered("[x](</tmp/a\x1b>)", "[x](</tmp/a\\x1b>)");
        try expectRendered("[x](</tmp/a\u{202e}>)", "[x](</tmp/a\\u202e>)");
        const angle_body = @as([TerminalText.max_link_bytes - "file:///".len]u8, @splat('a'));
        try expectRendered("[x](</" ++ angle_body ++ ">)", comptime linked("file:///" ++ angle_body, "x"));
        try expectRendered("[x](</" ++ angle_body ++ "a>)", "[x](</" ++ angle_body ++ "a>)");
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
        try expectRendered("/tmp/name*;", "/tmp/name*;");
    }
    {
        try expectRenderedHome("/ ~/ /; ~/;", "/ ~/ /; ~/;", "/home/test");
    }
    {
        const cases = [_]struct { input: []const u8, home: []const u8, output: []const u8 }{
            .{ .input = "[here](~/é(a):2), [web](https://x) /tmp/z;", .home = "/home/test", .output = comptime linked("file:///home/test/%C3%A9%28a%29", "here") ++ ", " ++ linked("https://x", "web") ++ " " ++ linked("file:///tmp/z", "/tmp/z") ++ ";" },
            .{ .input = "[x](/tmp/a:12:3) [y](/tmp/a:abc)", .home = "", .output = comptime linked("file:///tmp/a", "x") ++ " " ++ linked("file:///tmp/a%3Aabc", "y") },
            .{ .input = "[design sketch](</tmp/Session retry.md>)", .home = "", .output = comptime linked("file:///tmp/Session%20retry.md", "design sketch") },
            .{ .input = "[note](</tmp/My [draft].md>)", .home = "", .output = comptime linked("file:///tmp/My%20%5Bdraft%5D.md", "note") },
            .{ .input = "[x](<~/a (b):12:3>)", .home = "/home/test", .output = comptime linked("file:///home/test/a%20%28b%29", "x") },
            .{ .input = "[x](<//host/a>) [y](<./a>)", .home = "", .output = "[x](<//host/a>) [y](<./a>)" },
            .{ .input = "[x](</tmp/a b> title) [ok](/tmp/ok)", .home = "", .output = "[x](</tmp/a b> title) " ++ comptime linked("file:///tmp/ok", "ok") },
            .{ .input = "[x](</tmp/a b", .home = "", .output = "[x](</tmp/a b" },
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

test "content_link_render emphasis preserves validated links and restores the surrounding style" {
    const reset = "\x1b[0m";
    inline for (.{ "*", "**", "***", "_", "__", "___" }) |marker| {
        const style = switch (marker.len) {
            1 => "\x1b[3m",
            2 => "\x1b[1m",
            else => "\x1b[1m\x1b[3m",
        };
        try expectRendered(marker ++ "[x](https://x.y) ok" ++ marker ++ ".", style ++ TerminalText.link_open ++ "https://x.y" ++ TerminalText.link_end ++ reset ++ style ++ "\x1b[4mx" ++ reset ++ style ++ TerminalText.link_close ++ " ok" ++ reset ++ ".");
    }
    try expectRendered("**`[x](/a)` [y](bad)**", "\x1b[1m\x1b[0m\x1b[1m" ++ TerminalText.inline_code ++ "[x](/a)\x1b[0m\x1b[1m [y](bad)\x1b[0m");
}

test "content_link_render emphasized images, autolinks and escaped brackets obey label boundaries" {
    try expectRendered("**![x [y](/b)](/a) \\[z](/z)**", "\x1b[1mx y \\[z](/z)\x1b[0m");
    const start = "\x1b[1m" ++ TerminalText.link_open ++ "https://x.y" ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4m";
    const end = "\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "\x1b[0m";
    try expectRendered("**<https://x.y>**", start ++ "https://x.y" ++ end);
    try expectRendered("**[![x](/b)](https://x.y)**", start ++ "x" ++ end);
}

test "content_link_render automatic paths distinguish HTTP routes from local files" {
    const local = comptime linked("file:///a/b", "/a/b");
    inline for (.{ "GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "TRACE", "OPTIONS", "CONNECT" }) |method| {
        try expectSplitRendering("try " ++ method ++ "   /a/b /a/b", "try " ++ method ++ "   /a/b " ++ local);
    }
    inline for (.{ "patch", "Patch", "TARGET", "FORGET", "GETTING", "re-GET", "don't" }) |word| {
        try expectRendered(word ++ " /a/b", word ++ " " ++ local);
    }
    try expectRendered("GET /a/b[next](/a/b)", "GET /a/b" ++ comptime linked("file:///a/b", "next"));
    try expectRendered("GET [x](/a/b) GET file:///a/b", "GET " ++ comptime linked("file:///a/b", "x") ++ " GET " ++ linked("file:///a/b", "file:///a/b"));
    try expectRendered("GET \"/a/b\"", "GET \"/a/b\"");
    try expectRendered("GET\n/a/b", "GET\n" ++ local);
    try expectRendered("*/a/b*", "\x1b[3m/a/b\x1b[0m");
}

test "content_link_render automatic paths leave patterns and joined names whole" {
    inline for (.{ "/a/*.js", "/a/**/b", "/a/{x,y}", "/a/{1..3}.txt", "/a,/b", "~/a/*" }) |pattern| {
        try expectRenderedHome(pattern ++ " /ok", pattern ++ " " ++ comptime linked("file:///ok", "/ok"), "/home/test");
    }
    try expectSplitRendering("[x](/a/*) [y](/a/{b,c}) file:///a/*", comptime linked("file:///a/%2A", "x") ++ " " ++ linked("file:///a/%7Bb%2Cc%7D", "y") ++ " " ++ linked("file:///a/*", "file:///a/*"));
}

test "content_link_render oversized Markdown labels never turn destinations into filenames" {
    const oversized = "[" ++ @as([fence_limit + 4]u8, @splat('a')) ++ " /tmp/demo.txt](https://example.org/p)";
    const shown = "[" ++ @as([fence_limit + 4]u8, @splat('a')) ++ " /tmp/demo.txt](" ++ comptime linked("https://example.org/p", "https://example.org/p") ++ ")";
    try expectRendered(oversized, shown);
    try expectRendered("See *open " ++ oversized, "See *open " ++ shown);
    try expectSplitRendering("/tmp/demo.txt[next](https://example.org/p)", comptime linked("file:///tmp/demo.txt", "/tmp/demo.txt") ++ linked("https://example.org/p", "next"));
    try expectRendered("\"/a[](b)\"", "\"" ++ comptime linked("file:///a%5B%5D%28b%29", "/a[](b)") ++ "\"");
    try expectRendered("[x](</a](b)>)", comptime linked("file:///a%5D%28b%29", "x"));
}

test "content_link_render oversized links and images keep destinations literal until prose resumes" {
    const padding = @as([fence_limit]u8, @splat('a'));
    const next = " " ++ comptime linked("file:///ok", "next");
    inline for (.{ "[", "![" }) |open| {
        inline for (.{
            padding ++ " /tmp/demo.txt](/chosen)",
            "open](</tmp/" ++ padding ++ " /tmp/demo.txt>)",
            "open](</tmp/" ++ padding ++ " \\> https://example.org/p>)",
            "open](</tmp/" ++ padding ++ " /tmp/demo.txt> 'title')",
        }) |body| {
            try expectRendered(open ++ body ++ " [next](/ok)", open ++ body ++ next);
        }
    }
    const unclosed = "[open](</tmp/" ++ padding ++ " /tmp/demo.txt\n";
    try expectRendered(unclosed ++ "/ok", unclosed ++ comptime linked("file:///ok", "/ok"));
}

test "content_link_render invalid angle destinations never expose an inner address" {
    inline for (.{ TerminalText.max_link_bytes, fence_limit - 46 }) |length| {
        const prefix = "[open](</tmp/" ++ @as([length]u8, @splat('a')) ++ " https://example.org/inner";
        inline for (.{ ">)", ">", "", "> bad)" }) |ending| {
            const text = prefix ++ ending;
            try expectRendered(text, text);
            try expectRendered(text ++ "\n\n[next](/ok)", text ++ "\n\n" ++ comptime linked("file:///ok", "next"));
        }
    }
}

test "content_link_render oversized Markdown requires a complete unchanged outer web address" {
    const uri = "https://example.org/a(b)";
    const next = " " ++ comptime linked("file:///ok", "next");
    inline for (.{ fence_limit - 16, fence_limit + 16 }) |length| {
        const prefix = "[" ++ @as([length]u8, @splat('a')) ++ "](";
        try expectRendered(prefix ++ uri ++ ") [next](/ok)", prefix ++ comptime linked(uri, uri) ++ ")" ++ next);
        try expectRendered("!" ++ prefix ++ uri ++ ")", "!" ++ prefix ++ uri ++ ")");
        inline for (.{ uri, "https://)", "https://example.org/a(b)", "https://example.org/a\\(b\\))", "https://example.org/a&amp;b)", uri ++ " 'title')", "https://example.org/ bad)" }) |tail| {
            try expectRendered(prefix ++ tail, prefix ++ tail);
        }
    }
}

test "content_link_render abandoned spans keep brace alternatives literal" {
    const patterns = " ~/dir/{a.md,b.md} ~/logs/run{a,b,c}.log";
    inline for (.{ "See *open", "See _open", "See [open" }) |prefix| {
        const long = prefix ++ @as([fence_limit]u8, @splat('a'));
        try expectRenderedHome(prefix ++ patterns, prefix ++ patterns, "/home/test");
        try expectRenderedHome(long ++ patterns, long ++ patterns, "/home/test");
    }
}

test "content_link_render file URI stars respect emphasis ownership at overflow" {
    try expectSplitRendering("*see file:///a/b*", "\x1b[3msee file:///a/b\x1b[0m");
    const long = "*" ++ @as([span_limit]u8, @splat('x')) ++ " file:///a/b*";
    try expectRendered(long, "*" ++ @as([span_limit]u8, @splat('x')) ++ " " ++ comptime linked("file:///a/b", "file:///a/b") ++ "*");
    try expectRendered("[x](file:///a/*)", comptime linked("file:///a/*", "x"));
}

test "content_link_render quoted filenames own inner Markdown until the closing quote" {
    const path = "/tmp/[draft](/other).txt";
    const target = comptime linked("file:///tmp/%5Bdraft%5D%28/other%29.txt", path);
    const next = comptime linked("file:///ok", "next");
    inline for (.{ "\"", "'" }) |quote| {
        const other = if (quote[0] == '"') "'" else "\"";
        try expectSplitRendering(quote ++ path ++ quote ++ "[next](/ok)", quote ++ target ++ quote ++ next);
        try expectRendered(quote ++ "/tmp/unfinished" ++ other ++ " [next](/ok)", quote ++ "/tmp/unfinished" ++ other ++ " " ++ next);
        const name = quote ++ "/tmp/a";
        inline for (.{ " ", "\t" }) |space| {
            const separated = name ++ space ++ "[next](/ok)";
            try expectSplitRendering(separated, name ++ space ++ next);
            const matched = separated ++ quote;
            const spaced = comptime linked("file:///tmp/a%20%5Bnext%5D%28/ok%29", "/tmp/a [next](/ok)");
            try expectSplitRendering(matched, if (space[0] == ' ') quote ++ spaced ++ quote else matched);
        }
        try expectSplitRendering(name ++ "`/other`", name ++ "\x1b[94m/other\x1b[0m");
        try expectSplitRendering(name ++ "<https://example.org>", name ++ comptime linked("https://example.org", "https://example.org"));
        inline for (.{ "[draft](/other).txt", "\\<https://example.org>", "\\`literal", "/other" }) |fragment| {
            try expectSplitRendering(name ++ fragment ++ " [next](/ok)", name ++ fragment ++ " " ++ next);
        }
        const full = quote ++ "/" ++ @as([fence_limit - 1]u8, @splat('x')) ++ " [inner](/other) /hidden " ++ quote;
        try expectRendered(full ++ " [next](/ok)", full ++ " " ++ next);
    }
    try expectSplitRendering("/tmp/a[next](/ok)", comptime linked("file:///tmp/a", "/tmp/a") ++ next);
}

test "content_link_render balanced quotes preserve exact local bytes" {
    inline for (.{ "\"", "'" }) |quote| {
        const path = "/a/λ %25(b):12:4.";
        const link = comptime linked("file:///a/%CE%BB%20%2525%28b%29%3A12%3A4.", path);
        try expectSplitRendering("(" ++ quote ++ path ++ quote ++ "),", "(" ++ quote ++ link ++ quote ++ "),");
        try expectRenderedHome(quote ++ "~/a b" ++ quote, quote ++ comptime linked("file:///home/test/a%20b", "~/a b") ++ quote, "/home/test");
        try expectRendered(quote ++ "/a b and /ok", quote ++ "/a b and " ++ comptime linked("file:///ok", "/ok"));
        try expectRendered(quote ++ "/a b [x](/ok)", quote ++ "/a b " ++ comptime linked("file:///ok", "x"));
    }
    const long = "\"/a " ++ @as([fence_limit]u8, @splat('x')) ++ "\" ";
    try expectRendered(long ++ "/ok", long ++ comptime linked("file:///ok", "/ok"));
    try expectRendered("\"/a/I'm here\"", "\"" ++ comptime linked("file:///a/I%27m%20here", "/a/I'm here") ++ "\"");
}

test "content_link_render delimiter ownership keeps markers in targets" {
    try expectRendered("**\\[x](**)", "\x1b[1m\\[x](\x1b[0m)");
    try expectRendered("**`[x](`**)", "\x1b[1m\x1b[0m\x1b[1m" ++ TerminalText.inline_code ++ "[x](\x1b[0m\x1b[1m\x1b[0m)");
    try expectRendered("**\\\\[x](/a**b)**", "\x1b[1m\\\\" ++ TerminalText.link_open ++ "file:///a%2A%2Ab" ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4mx\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "\x1b[0m");
    try expectRendered("**[x](bad** after", "\x1b[1m[x](bad\x1b[0m after");
    try expectRendered("*[x](https://x.y/a*b)*", "\x1b[3m" ++ TerminalText.link_open ++ "https://x.y/a*b" ++ TerminalText.link_end ++ "\x1b[0m\x1b[3m\x1b[4mx\x1b[0m\x1b[3m" ++ TerminalText.link_close ++ "\x1b[0m");
}

test "content_link_render labels own matching emphasis, escaped markers and code" {
    const reset = "\x1b[0m";
    inline for (.{ "*", "**", "***", "_", "__", "___" }) |marker| {
        const style = switch (marker.len) {
            1 => "\x1b[3m",
            2 => "\x1b[1m",
            else => "\x1b[1m\x1b[3m",
        };
        inline for (.{ "[", "![" }) |opener| {
            const linked_label = opener.len == 1;
            const prefix = if (linked_label) style ++ TerminalText.link_open ++ "https://x.y" ++ TerminalText.link_end ++ reset ++ style ++ "\x1b[4m" else style;
            const suffix = if (linked_label) reset ++ style ++ TerminalText.link_close else "";
            const start = marker ++ opener ++ "a ";
            const end = " c](https://x.y) tail" ++ marker;
            try expectRendered(start ++ marker ++ "b" ++ marker ++ end, prefix ++ "a b c" ++ suffix ++ " tail" ++ reset);
            const label_style = if (linked_label) style ++ "\x1b[4m" else style;
            try expectRendered(start ++ "`" ++ marker ++ "]`" ++ end, prefix ++ "a " ++ reset ++ label_style ++ TerminalText.inline_code ++ marker ++ "]" ++ reset ++ label_style ++ " c" ++ suffix ++ " tail" ++ reset);
            try expectRendered(start ++ "\\" ++ marker[0..1] ++ end, prefix ++ "a \\" ++ marker[0..1] ++ " c" ++ suffix ++ " tail" ++ reset);
            inline for (.{ "", "]" }) |closer| {
                const label = opener ++ "bad" ++ closer;
                try expectRendered(marker ++ label ++ marker ++ " after " ++ marker ++ "next" ++ marker, style ++ label ++ reset ++ " after " ++ style ++ "next" ++ reset);
            }
        }
    }
}

test "content_link_render both destination forms own internal emphasis markers" {
    const reset = "\x1b[0m";
    inline for (.{ "*", "**", "***", "_", "__", "___" }) |marker| {
        const style = switch (marker.len) {
            1 => "\x1b[3m",
            2 => "\x1b[1m",
            else => "\x1b[1m\x1b[3m",
        };
        const url = "https://x.y/a" ++ marker ++ "b";
        const start = style ++ TerminalText.link_open ++ url ++ TerminalText.link_end ++ reset ++ style ++ "\x1b[4m";
        const end = reset ++ style ++ TerminalText.link_close ++ reset;
        try expectRendered(marker ++ "<" ++ url ++ ">" ++ marker, start ++ url ++ end);
        try expectRendered(marker ++ "[x](" ++ url ++ ")" ++ marker, start ++ "x" ++ end);
        inline for (.{ "<https://x.y/a", "[x](https://x.y/a" }) |prefix| {
            const tail = if (prefix[0] == '<') ">" else ")";
            try expectRendered(marker ++ "\\" ++ prefix ++ marker ++ tail, style ++ "\\" ++ prefix ++ reset ++ tail);
            try expectRendered(marker ++ "`" ++ prefix ++ "`" ++ marker ++ tail, style ++ reset ++ style ++ TerminalText.inline_code ++ prefix ++ reset ++ style ++ reset ++ tail);
        }
    }
}

test "content_link_render rejected destinations release emphasis before following spans" {
    try expectRendered("**[x](bad** after **[y](https://x.y/a**b)**", "\x1b[1m[x](bad\x1b[0m after \x1b[1m" ++ TerminalText.link_open ++ "https://x.y/a**b" ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4my\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "\x1b[0m");
    const reset = "\x1b[0m";
    inline for (.{ "*", "**", "***", "_", "__", "___" }) |marker| {
        const style = switch (marker.len) {
            1 => "\x1b[3m",
            2 => "\x1b[1m",
            else => "\x1b[1m\x1b[3m",
        };
        inline for (.{ "[x](bad", "<https://x.y/bad" }) |prefix| {
            const input = prefix ++ marker ++ " after " ++ marker ++ "next" ++ marker;
            const expected = prefix ++ reset ++ " after " ++ style ++ "next" ++ reset;
            try expectRendered(marker ++ input, style ++ expected);
            const target = "https://x.y/a" ++ marker ++ "b";
            const linked_prefix = style ++ TerminalText.link_open ++ target ++ TerminalText.link_end ++ reset ++ style ++ "\x1b[4mok" ++ reset ++ style ++ TerminalText.link_close;
            try expectRendered(marker ++ "[ok](" ++ target ++ ") " ++ input, linked_prefix ++ " " ++ expected);
        }
    }
}

test "content_link_render IPv6 web targets survive every feed split" {
    inline for (.{ "http://[::1]", "http://[::1]?q=1#two", "HTTPS://[2001:db8::1]:8080/a(b)", "https://[::ffff:192.0.2.1]/" }) |url| {
        const expected_link = comptime linked(url, url);
        try expectSplitRendering(url, expected_link);
        try expectSplitRendering("(" ++ url ++ ").", "(" ++ expected_link ++ ").");
        try expectSplitRendering("<" ++ url ++ ">", expected_link);
        try expectSplitRendering("[dev](" ++ url ++ ")", comptime linked(url, "dev"));
    }
    inline for (.{ "http://[::1", "http://[bad]", "http://[]", "http://[::1]oops", "http://[::1]:99999", "http://[v1.test]", "http://[fe80::1%25eth0]", "https://?query", "https://#anchor" }) |bad| {
        try expectSplitRendering(bad, bad);
        try expectSplitRendering("[dev](" ++ bad ++ ")", "[dev](" ++ bad ++ ")");
        try expectSplitRendering("<" ++ bad ++ ">", "<" ++ bad ++ ">");
    }
}

test "content_link_render bare web punctuation preserves complete targets" {
    inline for (.{ "https://example.org/~", "https://example.org/?id=a_", "https://example.org/~user/a_~", "https://example.org/?a[]=1", "https://example.org/?a[]", "file:///tmp/x_", "file:///tmp/x~" }) |url| {
        const expected_link = comptime linked(url, url);
        try expectSplitRendering(url, expected_link);
        try expectSplitRendering("(" ++ url ++ ").", "(" ++ expected_link ++ ").");
        try expectSplitRendering("(" ++ url ++ "]);", "(" ++ expected_link ++ "]);");
        try expectSplitRendering("<" ++ url ++ ">", expected_link);
        try expectSplitRendering("[x](" ++ url ++ ")", comptime linked(url, "x"));
    }
}

test "content_link_render bare candidates retain brackets without consuming adjacent links" {
    const next = comptime linked("https://next.test", "next");
    inline for (.{
        .{ "https://example.test/café", "https://example.test/café" },
        .{ "https://example.test/?a[]=1", comptime linked("https://example.test/?a[]=1", "https://example.test/?a[]=1") },
        .{ "http://[::1]", comptime linked("http://[::1]", "http://[::1]") },
        .{ "/tmp/a[1].gif", comptime linked("file:///tmp/a%5B1%5D.gif", "/tmp/a[1].gif") },
        .{ "/tmp/a[1]", comptime linked("file:///tmp/a%5B1%5D", "/tmp/a[1]") },
    }) |case| {
        try expectSplitRendering(case[0], case[1]);
        try expectSplitRendering(case[0] ++ "[next](https://next.test)", case[1] ++ next);
        try expectSplitRendering(case[0] ++ "[two words](/x)", case[1] ++ comptime linked("file:///x", "two words"));
    }
}

test "content_link_render adjacent Markdown has its own length budget" {
    const limit = TerminalText.max_link_bytes;
    const next = comptime linked("file:///x", "next link");
    const short = comptime linked("file:///x", "next");
    inline for (.{ 0, 3, 9 }) |spare| {
        const url = "https://x/" ++ @as([limit - "https://x/".len - spare]u8, @splat('a'));
        const path = "/" ++ @as([limit - "file:///".len - spare]u8, @splat('a'));
        try expectRendered(url ++ "[next](/x)", comptime linked(url, url) ++ short);
        try expectRendered(path ++ "[next](/x)", comptime linked("file://" ++ path, path) ++ short);
        try expectRendered(url ++ "[next link](/x)", comptime linked(url, url) ++ next);
        try expectRendered(path ++ "[next link](/x)", comptime linked("file://" ++ path, path) ++ next);
        try expectRendered(url ++ "[123456789]", url ++ "[123456789]");
        try expectRendered(path ++ "[123456789]", path ++ "[123456789]");
    }
}

test "content_link_render unresolved bracket never activates a shorter target" {
    const follow = " " ++ comptime linked("https://next.test", "next");
    inline for (.{ "https://example.test[bad", "http://[::1", "http://[::1]oops" }) |bad| {
        try expectSplitRendering(bad ++ " [next](https://next.test)", bad ++ follow);
    }
    try expectSplitRendering("/tmp/a[1 [next](https://next.test)", comptime linked("file:///tmp/a%5B1", "/tmp/a[1") ++ follow);
}

test "content_link_render delimiter ownership for bare paths and URLs" {
    try expectRendered("{\\[x](/a)}", "{\\[x](" ++ comptime linked("file:///a", "/a") ++ ")}");
    try expectRendered("/a{b}", comptime linked("file:///a%7Bb%7D", "/a{b}"));
    try expectRendered("(https://x.y/a{b})}", "(" ++ comptime linked("https://x.y/a{b}", "https://x.y/a{b}") ++ ")}");
}

test "content_link_render SUI-26 inline destinations resolve labels and validated targets" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "see https://x.y.\n", .expected = "see \x1b]8;;https://x.y\x1b\\\x1b[4mhttps://x.y\x1b[0m\x1b]8;;\x1b\\.\n" },
        .{ .input = "[t](u)\n", .expected = "[t](u)\n" },
        .{ .input = "[t](\n", .expected = "[t](\n" },
        .{ .input = "/tmp/x\n", .expected = "\x1b]8;;file:///tmp/x\x1b\\\x1b[4m/tmp/x\x1b[0m\x1b]8;;\x1b\\\n" },
        .{ .input = "~x\n", .expected = "~x\n" },
        .{ .input = "[web]( https://x.test/a&amp;b \"title\" )", .expected = comptime linked("https://x.test/a&b", "web") },
        .{ .input = "[here](</tmp/My [draft].md:12:3> 'title')", .expected = comptime linked("file:///tmp/My%20%5Bdraft%5D.md", "here") },
        .{ .input = "[here](/tmp/a\\(b\\)&#58;12)", .expected = comptime linked("file:///tmp/a%28b%29", "here") },
        .{ .input = "[here](/tmp/a(b(c)) (title))", .expected = comptime linked("file:///tmp/a%28b%28c%29%29", "here") },
        .{ .input = "[bad](/tmp/a&#10;b) [next](/end)", .expected = "[bad](/tmp/a&#10;b) " ++ comptime linked("file:///end", "next") },
        .{ .input = "[bad](file&#58;///tmp/a) [next](/end)", .expected = "[bad](file&#58;///tmp/a) " ++ comptime linked("file:///end", "next") },
        .{ .input = "<https://x.test/a?b=x&c=y>", .expected = comptime linked("https://x.test/a?b=x&c=y", "https://x.test/a?b=x&c=y") },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);
}

test "content_link_render SUI-26 label brackets wait for an exact code closer" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "[outer [plain]](/end)", .expected = comptime linked("file:///end", "outer [plain]") },
        .{ .input = "[a `` ]`[ `` b](/x)", .expected = TerminalText.link_open ++ "file:///x" ++ TerminalText.link_end ++ "\x1b[4ma \x1b[0m\x1b[4m\x1b[94m]`[\x1b[0m\x1b[4m b\x1b[0m" ++ TerminalText.link_close },
        .{ .input = "[label ` unmatched](/x)", .expected = comptime linked("file:///x", "label ` unmatched") },
        .{ .input = "[label `` mismatch `](/x)", .expected = comptime linked("file:///x", "label `` mismatch `") },
        .{ .input = "[not a `link](/x`)", .expected = "[not a \x1b[94mlink](/x\x1b[0m)" },
        .{ .input = "[label ` unmatched](/x)\n[next](/end)", .expected = comptime linked("file:///x", "label ` unmatched") ++ "\n" ++ linked("file:///end", "next") },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);
}

test "content_link_render SUI-26 image labels only inherit confirmed outer link targets" {
    const inner = comptime linked("file:///p", "b");
    const outer = comptime linked("file:///outer", "/outer");
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "![a [b](/p)](/i)", .expected = "a b" },
        .{ .input = "[![a [b](/p)]( <img path> 'title')](/outer)", .expected = comptime linked("file:///outer", "a b") },
        .{ .input = "[![a [b](/p)] z](/outer)", .expected = "[![a " ++ inner ++ "] z](" ++ outer ++ ")" },
        .{ .input = "[![a [b](/p)](bad title)](/outer)", .expected = "[![a " ++ inner ++ "](bad title)](" ++ outer ++ ")" },
        .{ .input = "[![a ![b [c](/p)](bad title)](/i)](/outer)", .expected = comptime linked("file:///outer", "a ![b c](bad title)") },
        .{ .input = "![a `[b](/p)`](/i)", .expected = "a \x1b[94m[b](/p)\x1b[0m" },
        .{ .input = "![a \\[b\\](/p) [c](/q)](/i)", .expected = "a \\[b\\](/p) c" },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);
}

test "content_link_render SUI-26 alt links contribute only their label after an abandoned code run" {
    const follow = " [next](/next)";
    const next = " " ++ comptime linked("file:///next", "next");
    const cases = .{
        .{ "`open [ok](/p)", "`open ok" },
        .{ "``open ` [ok](/p)", "``open ` ok" },
        .{ "`open `` [ok](/p)", "`open `` ok" },
        .{ "` *open [ok](/p)", "` *open ok" },
        .{ "*open [ok](/p)", "*open ok" },
        .{ "\\`open [ok](/p)", "\\`open ok" },
        .{ "`open \\[plain\\] [ok](/p)", "`open \\[plain\\] ok" },
        .{ "`open ![nested [ok](/p)](/nested)", "`open nested ok" },
    };
    inline for (cases) |case| {
        try expectSplitRendering("![" ++ case[0] ++ "](/img)" ++ follow, case[1] ++ next);
        try expectSplitRendering("[before ![" ++ case[0] ++ "](/img) after](/outer)" ++ follow, comptime linked("file:///outer", "before " ++ case[1] ++ " after") ++ next);
    }

    const address = TerminalText.link_open ++ "file:///outer" ++ TerminalText.link_end;
    inline for (.{ "`", "``", "`````" }) |ticks| {
        const alt = ticks ++ " [literal](/p) " ++ ticks ++ " [ok](/q)";
        try expectSplitRendering("![" ++ alt ++ "](/img)" ++ follow, "\x1b[94m[literal](/p)\x1b[0m ok" ++ next);
        try expectSplitRendering("[before ![" ++ alt ++ "](/img) after](/outer)" ++ follow, address ++ "\x1b[4mbefore \x1b[0m\x1b[4m\x1b[94m[literal](/p)\x1b[0m\x1b[4m ok after\x1b[0m" ++ TerminalText.link_close ++ next);
    }
    try expectSplitRendering("[before `open [plain]](/outer)" ++ follow, comptime linked("file:///outer", "before `open [plain]") ++ next);
}

test "content_link_render SUI-26 retained inline candidates preserve bytes across their bounds" {
    const next = " [ok](/end)";
    const next_rendered = " " ++ comptime linked("file:///end", "ok");
    const prefix = "![a [b](/p)";
    const suffix = "](<img path> \"title\")";
    const padding = @as([fence_limit + 1 - prefix.len - suffix.len]u8, @splat('x'));
    try expectRendered(prefix ++ padding ++ suffix ++ next, "a b" ++ padding ++ next_rendered);
    try expectRendered(prefix ++ padding ++ "x" ++ suffix ++ next, "![a " ++ comptime linked("file:///p", "b") ++ padding ++ "x" ++ suffix ++ next_rendered);
    const unclosed = "[label ` " ++ @as([fence_limit - "[label ` ".len]u8, @splat('x'));
    try expectRendered(unclosed ++ " missing" ++ next, unclosed ++ " missing" ++ next_rendered);

    const image = "![";
    const image_end = "](i)";
    const nested = @as([64][image.len]u8, @splat(image.*));
    const ends = @as([64][image_end.len]u8, @splat(image_end.*));
    try expectSplitRendering("[" ++ std.mem.asBytes(&nested).* ++ "alt" ++ std.mem.asBytes(&ends).* ++ "](/outer)", comptime linked("file:///outer", "alt"));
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

test "overlong expanded table links keep their targets in the line-oriented fallback" {
    const home = "/" ++ @as([300]u8, @splat('h'));
    var raw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer raw.deinit();
    try raw.writer.writeAll("| Path |\n| --- |\n");
    for (0..50) |_| try raw.writer.writeAll("| [file](~/a) |\n");
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var answer: Renderer = .{ .out = &output.writer, .home = home, .destination = .{ .viewport = .unicode } };
    try answer.feed(raw.written());
    try answer.finish();
    try std.testing.expect(std.mem.indexOf(u8, output.written(), TerminalText.TableMark.left.code()) == null);
    try std.testing.expectEqual(@as(usize, 50), std.mem.count(u8, output.written(), "file://" ++ home ++ "/a"));
    try std.testing.expectEqual(@as(usize, 51), std.mem.count(u8, output.written(), "\n"));
}

test "tables at answer end align CJK and complete graphemes and isolate malformed cells" {
    const cases = .{
        .{ "| A | B |\n| --- | --- |\n| 雪 | x |\n| abc | y |", "  A    B\n  雪   x\n  abc  y" },
        .{ "| e\u{301} | X |\n| --- | --- |\n| yy | Z |\n", "  e\u{301}   X\n  yy  Z\n" },
        .{ "| A | B |\n| --- | --- |\n| `a|b` | c |\n| d | e |\n", "  A    B\n  a|b  c\n  d    e\n" },
        .{ "| A | B |\n| --- | --- |\n| *open | **closed** | extra |\n| [bad | `ok` |", "  A      B\n  *open  closed  extra\n  [bad   ok" },
        .{ "| **A** | *B* |\n| --- | --- |", "  A  B\n" },
        .{ "| A | B |\n| --- | --- |\n| `open | **ok** |", "  A      B\n  `open  ok" },
        .{ "| a | b |\n| --- nope | --- |\n", "| a | b |\n| --- nope | --- |\n" },
        .{ "| a | b |\n| --- |\n", "| a | b |\n| --- |\n" },
        .{ "| **a** |\n", "| a |\n" },
    };
    inline for (cases) |case| for ([_]bool{ false, true }) |colour| {
        for (0..case[0].len + 1) |split| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
            try renderer.feed(case[0][0..split]);
            try renderer.feed(case[0][split..]);
            try renderer.finish();
            var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer shown.deinit();
            try visible(output.written(), &shown.writer);
            try std.testing.expectEqualStrings(case[1], shown.written());
        }
    };
}

test "links around inline code retain their underline and restore plain prose without color" {
    const input = "> [`x`](https://example.org) `https://example.org` end";
    const expected = TerminalText.quote_leader ++ TerminalText.link_open ++ "https://example.org" ++ TerminalText.link_end ++
        "\x1b[4m\x1b[0m\x1b[4m" ++ TerminalText.inline_code ++ "x\x1b[0m\x1b[4m\x1b[0m" ++ TerminalText.link_close ++
        " " ++ TerminalText.inline_code ++ "https://example.org\x1b[0m end";
    for ([_]bool{ false, true }) |colour| {
        var buffer: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&buffer);
        var renderer: Renderer = .{ .out = &out, .destination = .{ .viewport = .wcwidth }, .colour = colour };
        for (input) |byte| try renderer.feed(&.{byte});
        try renderer.finish();
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}

test "code foreground and complete fenced rows distinguish only links by underline without colour too" {
    const input = "`name` **bold** *soft* [link](https://x.dev)\n```zig\nabc defghijklmnop\n\nz\n```\nafter\n";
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
        try std.testing.expectEqualStrings("name bold soft link\n\nabc defghijklmnop\n\nz\nafter\n", shown.written());
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "\x1b[4m"));
        try std.testing.expect(std.mem.startsWith(u8, output.written(), TerminalText.inline_code ++ "name\x1b[0m"));
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, output.written(), Tone.plain.code()));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), comptime Tone.plain.code() ++ "\n\x1b[0m") != null);
    };
}

test "inline style changes keep unsafe terminal bytes and partial UTF-8 escaped" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\xe2`\x82`\xac", .expected = "\\xe2\\x82\\xac" },
        .{ .input = "**v**\x1b\xe2\x82", .expected = "v\\x1b\\xe2\\x82" },
        .{ .input = "*bad \x1b]2;title\x07 \r \x7f \xe2\x80\xae café*\n", .expected = "bad \\x1b]2;title\\x07 \\x0d \\x7f \\u202e café\n" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |colour| {
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
            for (case.input) |byte| try renderer.feed(&.{byte});
            try renderer.finish();
            var shown = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer shown.deinit();
            try visible(output.written(), &shown.writer);
            try std.testing.expectEqualStrings(case.expected, shown.written());
        }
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
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "` x `", .expected = code ++ "x" ++ reset },
        .{ .input = "``  x  y  ``", .expected = code ++ " x  y " ++ reset },
        .{ .input = "`   `", .expected = code ++ "   " ++ reset },
        .{ .input = "` x` `y `", .expected = code ++ " x" ++ reset ++ " " ++ code ++ "y " ++ reset },
        .{ .input = "`\t x\t`", .expected = code ++ "\t x\t" ++ reset },
        .{ .input = "`` ` ``", .expected = code ++ "`" ++ reset },
        .{ .input = "`` a`b```c ``", .expected = code ++ "a`b```c" ++ reset },
        .{ .input = "text ````` x `````", .expected = "text " ++ code ++ "x" ++ reset },
        .{ .input = "``open ` x `", .expected = "``open " ++ code ++ "x" ++ reset },
        .{ .input = "`a\n b`", .expected = "`a\n b`" },
        .{ .input = "**a `` b`c***d``` `` e**", .expected = "\x1b[1ma " ++ reset ++ "\x1b[1m" ++ code ++ "b`c***d```" ++ reset ++ "\x1b[1m e" ++ reset },
        .{ .input = "**a `   ` b**", .expected = "\x1b[1ma " ++ reset ++ "\x1b[1m" ++ code ++ "   " ++ reset ++ "\x1b[1m b" ++ reset },
        .{ .input = "**a ``open ` x ` e**", .expected = "\x1b[1ma ``open " ++ reset ++ "\x1b[1m" ++ code ++ "x" ++ reset ++ "\x1b[1m e" ++ reset },
        .{ .input = "`\\`\n", .expected = "\x1b[94m\\\x1b[0m\n" },
        .{ .input = "`value`` then `ok`", .expected = "\x1b[94mvalue`` then \x1b[0mok`" },
        .{ .input = "``value`` then `ok`", .expected = "\x1b[94mvalue\x1b[0m then \x1b[94mok\x1b[0m" },
        .{ .input = "``\n`ok`", .expected = "``\n\x1b[94mok\x1b[0m" },
        .{ .input = "``*ok*", .expected = "``\x1b[3mok\x1b[0m" },
        .{ .input = "`C:\\`", .expected = "\x1b[94mC:\\\x1b[0m" },
        .{ .input = "`C:\\` tail\n", .expected = "\x1b[94mC:\\\x1b[0m tail\n" },
        .{ .input = "`C:\\tmp` then *ok*", .expected = "\x1b[94mC:\\tmp\x1b[0m then \x1b[3mok\x1b[0m" },
        .{ .input = "`C:\\", .expected = "`C:\\" },
    };
    for (cases) |case| try expectSplitRendering(case.input, case.expected);
}

test "SUI-214 matched emphasis runs style bounded single-line text at every feed split" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\\*\n", .expected = "\\*\n" },
        .{ .input = "\\\\*\n", .expected = "\\\\*\n" },
        .{ .input = "*a\\*b*\n", .expected = "\x1b[3ma\\*b\x1b[0m\n" },
        .{ .input = "\\\\*a*\n", .expected = "\\\\\x1b[3ma\x1b[0m\n" },
        .{ .input = "**value*** then **ok**", .expected = "**value*** then \x1b[1mok\x1b[0m" },
        .{ .input = "*value** then *ok*", .expected = "*value** then \x1b[3mok\x1b[0m" },
        .{ .input = "*v*", .expected = "\x1b[3mv\x1b[0m" },
        .{ .input = "**v**\n", .expected = "\x1b[1mv\x1b[0m\n" },
        .{ .input = "*v**", .expected = "*v**" },
        .{ .input = "**v***\n", .expected = "**v***\n" },
        .{ .input = "**a*b**", .expected = "\x1b[1ma*b\x1b[0m" },
        .{ .input = "*v*`ok`", .expected = "\x1b[3mv\x1b[0m\x1b[94mok\x1b[0m" },
        .{ .input = "**v**\\*literal*", .expected = "\x1b[1mv\x1b[0m\\*literal*" },
        .{ .input = "**a ``**", .expected = "\x1b[1ma ``\x1b[0m" },
        .{ .input = "**before `unclosed**\n", .expected = "\x1b[1mbefore `unclosed\x1b[0m\n" },
        .{ .input = "**a\\***", .expected = "\x1b[1ma\\*\x1b[0m" },
        .{ .input = "**a\\**\n**a\\***\n", .expected = "**a\\**\n\x1b[1ma\\*\x1b[0m\n" },
        .{ .input = "foo *****\n***value*** then **ok**\nfoo***bar***baz\n", .expected = "foo *****\n\x1b[1m\x1b[3mvalue\x1b[0m then \x1b[1mok\x1b[0m\nfoo\x1b[1m\x1b[3mbar\x1b[0mbaz\n" },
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
        .{ .input = "# **v*** then **ok**\n", .expected = "\x1b[1m**v*** then ok\x1b[0m\n" },
        .{ .input = "- **`README.md`** — after\n# **before `a**b` after** tail\n", .expected = "\x1b[1m-\x1b[0m \x1b[1m\x1b[0m\x1b[1m\x1b[94mREADME.md\x1b[0m\x1b[1m\x1b[0m — after\n" ++
            "\x1b[1mbefore \x1b[0m\x1b[1m\x1b[94ma**b\x1b[0m\x1b[1m after tail\x1b[0m\n" },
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
}

test "SUI-214 retained inline spans style only whole supported runs and recover after overflow" {
    const markers = [_]struct { byte: u8, width: usize, style: []const u8 }{
        .{ .byte = '*', .width = 1, .style = "\x1b[3m" },
        .{ .byte = '*', .width = 2, .style = "\x1b[1m" },
        .{ .byte = '*', .width = 3, .style = "\x1b[1m\x1b[3m" },
        .{ .byte = '_', .width = 1, .style = "\x1b[3m" },
        .{ .byte = '_', .width = 2, .style = "\x1b[1m" },
        .{ .byte = '_', .width = 3, .style = "\x1b[1m\x1b[3m" },
        .{ .byte = '`', .width = 1, .style = "\x1b[94m" },
        .{ .byte = '`', .width = 2, .style = "\x1b[94m" },
        .{ .byte = '`', .width = 17, .style = "\x1b[94m" },
        .{ .byte = '`', .width = 127, .style = "\x1b[94m" },
    };
    const padding: [span_limit + 32]u8 = @splat('x');
    for (markers) |marker| {
        var run: [128]u8 = @splat(marker.byte);
        const opener = run[0..marker.width];
        const boundary = span_limit - 2 * marker.width;
        for ([_]usize{ boundary - 1, boundary, boundary + 1, boundary + marker.width, padding.len }) |length| {
            for ([_]usize{ marker.width, marker.width + 1 }) |closer_width| {
                const closer = run[0..closer_width];
                const payload = padding[0..length];
                const fits = closer_width == marker.width and length <= boundary;
                const follow = if (closer_width != marker.width) "\n" else " then ";
                var input: [3 * span_limit]u8 = undefined;
                var expected: [3 * span_limit]u8 = undefined;
                const source = try std.fmt.bufPrint(&input, "text {s}{s}{s}{s}*ok*", .{ opener, payload, closer, follow });
                const output = try std.fmt.bufPrint(&expected, "text {s}{s}{s}{s}\x1b[3mok\x1b[0m", .{
                    if (fits) marker.style else opener,
                    payload,
                    if (fits) "\x1b[0m" else closer,
                    follow,
                });
                try expectSplitRendering(source, output);
            }
        }
    }

    const cases = [_]struct { prefix: []const u8, payload: usize, suffix: []const u8, rendered_suffix: []const u8 }{
        .{ .prefix = " ``", .payload = span_limit, .suffix = "` **literal** ``` `` then `ok`", .rendered_suffix = "` **literal** ``` `` then \x1b[94mok\x1b[0m" },
        .{ .prefix = "`", .payload = span_limit - 2, .suffix = "`` then `ok`", .rendered_suffix = "`` then `ok`" },
        .{ .prefix = "`", .payload = span_limit - 1, .suffix = "`` then `ok`", .rendered_suffix = "`` then `ok`" },
        .{ .prefix = "*", .payload = span_limit - 1, .suffix = "*tail*\n", .rendered_suffix = "*tail*\n" },
        .{ .prefix = "**`", .payload = span_limit - 2, .suffix = "`** then `ok`\n", .rendered_suffix = "`** then \x1b[94mok\x1b[0m\n" },
        .{ .prefix = "**", .payload = span_limit - 2, .suffix = "`x`** then `ok`\n", .rendered_suffix = "`x`** then \x1b[94mok\x1b[0m\n" },
        .{ .prefix = "**", .payload = span_limit - 2, .suffix = "*\\*** then **ok**", .rendered_suffix = "*\\*** then \x1b[1mok\x1b[0m" },
    };
    for (cases) |case| {
        var input: [3 * span_limit]u8 = undefined;
        var expected: [3 * span_limit]u8 = undefined;
        const payload = padding[0..case.payload];
        try expectSplitRendering(
            try std.fmt.bufPrint(&input, "{s}{s}{s}", .{ case.prefix, payload, case.suffix }),
            try std.fmt.bufPrint(&expected, "{s}{s}{s}", .{ case.prefix, payload, case.rendered_suffix }),
        );
    }
}

test "SUI-214 unsupported delimiter runs stream literally with bounded retention" {
    for ("*_`") |marker| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        const count = 100_000;
        try renderer.feed("text ");
        for (0..count) |_| try renderer.feed(&.{marker});
        try std.testing.expect(output.written().len >= "text ".len + count - span_limit);
        try renderer.feed(" then **ok**");
        try renderer.finish();
        try std.testing.expectEqualStrings("text ", output.written()[0.."text ".len]);
        try std.testing.expect(std.mem.allEqual(u8, output.written()["text ".len..][0..count], marker));
        try std.testing.expectEqualStrings(" then \x1b[1mok\x1b[0m", output.written()["text ".len + count ..]);
        try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
    }
}

test "content_link_render emphasis overflow streams whole targets and protects code and labels" {
    const padding = @as([500]u8, @splat('a'));
    const path = comptime linked("file:///tmp/demo.txt", "/tmp/demo.txt");
    const cases = [_]struct { source: []const u8, shown: []const u8 }{
        .{ .source = "/tmp/demo.txt", .shown = path },
        .{ .source = "~/demo.txt", .shown = comptime linked("file:///tmp/demo.txt", "~/demo.txt") },
        .{ .source = "file:///tmp/demo.txt", .shown = comptime linked("file:///tmp/demo.txt", "file:///tmp/demo.txt") },
        .{ .source = "https://example.org/p", .shown = comptime linked("https://example.org/p", "https://example.org/p") },
        .{ .source = "/tmp/λ.txt", .shown = comptime linked("file:///tmp/%CE%BB.txt", "/tmp/λ.txt") },
        .{ .source = "[/label](/chosen)", .shown = comptime linked("file:///chosen", "/label") },
        .{ .source = "`/tmp/demo.txt`", .shown = "`/tmp/demo.txt`" },
        .{ .source = "word/part", .shown = "word/part" },
    };
    for ("*_") |marker| {
        for ([_]usize{ 239, 245, 248, 253, 254, 255, 256, 257, 500 }) |length| {
            for (cases) |case| {
                var input: [640]u8 = undefined;
                var expected: [768]u8 = undefined;
                const format = "See {c}{s} {s}. then /tmp/demo.txt";
                try expectRenderedHome(
                    try std.fmt.bufPrint(&input, format, .{ marker, padding[0..length], case.source }),
                    try std.fmt.bufPrint(&expected, "See {c}{s} {s}. then {s}", .{ marker, padding[0..length], case.shown, path }),
                    "/tmp",
                );
            }
        }
    }
    inline for (.{ "*", "__" }) |marker| {
        const prefix = "See " ++ marker ++ "[/label](/chosen) " ++ padding ++ " ";
        const shown = "See " ++ marker ++ comptime linked("file:///chosen", "/label") ++ " " ++ padding ++ " ";
        try expectRendered(prefix ++ "(/tmp/demo.txt)." ++ marker ++ " *ok*", shown ++ "(" ++ path ++ ")." ++ marker ++ " \x1b[3mok\x1b[0m");
        try expectSplitRendering(prefix ++ "/tmp/demo.txt" ++ marker ++ " *ok*", shown ++ path ++ marker ++ " \x1b[3mok\x1b[0m");
    }
    const long_label = "*" ++ padding;
    try expectRendered("[" ++ long_label ++ "](/chosen) *ok*", comptime linked("file:///chosen", long_label) ++ " \x1b[3mok\x1b[0m");
    const oversized = "See *[label](/" ++ @as([TerminalText.max_link_bytes]u8, @splat('a')) ++ ") ";
    try expectRendered(oversized ++ "/tmp/demo.txt", oversized ++ path);
}

test "content_link_render abandoned openers release local paths only in prose" {
    const path = comptime linked("file:///tmp/demo.zig", "/tmp/demo.zig");
    inline for (.{ "text *open ", "text _open ", "text [open " }) |prefix| {
        try expectSplitRendering(prefix ++ "/tmp/demo.zig.", prefix ++ path ++ ".");
        try expectRendered(prefix ++ "`/code` word/no /tmp/demo.zig", prefix ++ TerminalText.inline_code ++ "/code\x1b[0m word/no " ++ path);
        try expectRenderedHome(prefix ++ "~/demo.zig", prefix ++ comptime linked("file:///tmp/demo.zig", "~/demo.zig"), "/tmp");
    }
    const repeated = comptime blk: {
        var text: [234]u8 = undefined;
        for (&text, 0..) |*byte, i| byte.* = "_x "[i % 3];
        break :blk text;
    };
    try expectRendered(repeated ++ "/tmp/demo.zig", repeated ++ path);
    try expectRendered("text [open [/label](/chosen) /tmp/demo.zig", "text [open " ++ comptime linked("file:///chosen", "/label") ++ " " ++ path);
    try expectRendered("text [open ![/alt](/image)", "text [open ![/alt](/image)");
    try expectRendered("text *open _styled_ [label](/chosen)", "text *open \x1b[3mstyled\x1b[0m " ++ comptime linked("file:///chosen", "label"));
    try expectRendered("text *open [/label](/chosen) /tmp/demo.zig", "text *open " ++ comptime linked("file:///chosen", "/label") ++ " " ++ path);
    try expectRendered("text [/label](/chosen)", "text " ++ comptime linked("file:///chosen", "/label"));
}

test "content_link_render SUI-26 abandoned spans replay eligible link syntax at prose boundaries" {
    const cases = .{
        .{ "[ok](/p)", comptime linked("file:///p", "ok") },
        .{ "![ok](/p)", "ok" },
        .{ "<https://x.test>", comptime linked("https://x.test", "https://x.test") },
        .{ "\\[ok\\]", "\\[ok\\]" },
    };
    inline for (.{ "`", "``", "`````" }) |ticks| {
        inline for (.{ "*", "__", "***", "___" }) |emphasis| {
            const prefix = "text " ++ ticks ++ " " ++ emphasis ++ "open ";
            inline for (cases) |case| {
                try expectSplitRendering(prefix ++ case[0], prefix ++ case[1]);
                try expectSplitRendering(prefix ++ case[0] ++ "\n", prefix ++ case[1] ++ "\n");
            }
        }
    }
}

test "Setext headings consume the entire bounded paragraph at every split" {
    try expectSplitRendering("one\ntwo\n---", "\x1b[1mone\x1b[0m\n\x1b[1mtwo\x1b[0m");
    try expectSplitRendering("one\n  = \t\nafter", "\x1b[1mone\x1b[0m\nafter");
    try expectSplitRendering("> Foo\n---\n> Foo\n> ---\n- Foo\n---", "> Foo\n───\n> Foo\n> ---\n\x1b[1m-\x1b[0m Foo\n───");
    try expectSplitRendering("- Foo\n\n  inside\n  ---\n\noutside\n===", "\x1b[1m-\x1b[0m Foo\n\n  inside\n  ---\n\n\x1b[1moutside\x1b[0m");
    try expectSplitRendering("> Foo\nlazy\n---", "> Foo\nlazy\n───");
    try expectSplitRendering("first\n\nsecond\n-\n", "first\n\n\x1b[1msecond\x1b[0m\n");
}

test "Setext uses the same inclusive paragraph bound for ordinary and rejected pipe lines" {
    const content: [4096]u8 = @splat('x');
    const after = "\n\nnext\n===";
    const after_shown = "\n\n\x1b[1mnext\x1b[0m";
    for ([_][]const u8{ "", "|ordinary prose\n" }) |candidate| {
        for (4095..4098) |size| {
            const first = content[0 .. size - 1 - candidate.len];
            const fits = size <= 4096;
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer };
            try renderer.feed(first);
            try renderer.feed("\n");
            try renderer.feed(candidate);
            const already_visible = if (fits) 0 else if (candidate.len == 0) size else first.len + 1;
            try std.testing.expectEqual(already_visible, output.written().len);
            try renderer.feed("---" ++ after);
            try renderer.finish();
            const heading_start = "\x1b[1m";
            const heading_end = "\x1b[0m";
            const expected = try std.mem.concat(std.testing.allocator, u8, if (!fits)
                &.{ first, "\n", candidate, "---", after_shown }
            else if (candidate.len != 0)
                &.{ heading_start, first, heading_end, "\n", heading_start, candidate[0 .. candidate.len - 1], heading_end, after_shown }
            else
                &.{ heading_start, first, heading_end, after_shown });
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, output.written());
        }
    }
}

test "Setext eligibility resumes only outside active list and quote continuations" {
    const continuations = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\n         continuation\nTitle\n===", .expected = "\n         continuation\nTitle\n===" },
        .{ .input = "\n          continuation\nTitle\n===", .expected = "\n          continuation\nTitle\n===" },
        .{ .input = "\n\n          continuation\nTitle\n===", .expected = "\n\n          continuation\nTitle\n===" },
        .{ .input = "\n          \nTitle\n===", .expected = "\n          \n\x1b[1mTitle\x1b[0m" },
        .{ .input = "\n|ordinary prose\n  ===", .expected = "\n|ordinary prose\n  ===" },
    };
    for ([_][]const u8{ "> item", "- item" }, [_][]const u8{ "> item", "\x1b[1m-\x1b[0m item" }) |opener, rendered| {
        for (continuations) |case| {
            var input: [80]u8 = undefined;
            var expected: [80]u8 = undefined;
            const raw = try std.fmt.bufPrint(&input, "{s}{s}", .{ opener, case.input });
            const shown = try std.fmt.bufPrint(&expected, "{s}{s}", .{ rendered, case.expected });
            try expectSplitRendering(raw, shown);
        }
    }
}

test "rejected pipe lines continue a retained paragraph at every split" {
    try expectSplitRendering("before\n|ordinary prose\n===", "\x1b[1mbefore\x1b[0m\n\x1b[1m|ordinary prose\x1b[0m");
    try expectSplitRendering("before\n| first |\n| another |\n---", "\x1b[1mbefore\x1b[0m\n\x1b[1m| first |\x1b[0m\n\x1b[1m| another |\x1b[0m");
    try expectSplitRendering("before\n|ordinary prose\n\nTitle\n===", "before\n|ordinary prose\n\n\x1b[1mTitle\x1b[0m");
}

test "confirmed table runs keep the full bound and render inline cells until a different block" {
    const quiet_head = "\x1b[90m  \x1b[0m\x1b[90mh\x1b[0m\n";
    try expectSplitRendering("before\n| h |\n| --- |", "before\n" ++ quiet_head);
    try expectSplitRendering("- item\n| h |\n| --- |\nTitle\n===", "\x1b[1m-\x1b[0m item\n" ++ quiet_head ++ "\x1b[1mTitle\x1b[0m");
    try expectSplitRendering("before\n| h |\n| --- |\n| cell |\nTitle\n===", "before\n" ++ quiet_head ++ "  cell\n\x1b[1mTitle\x1b[0m");

    const head = "| h |\n| --- |\n| ";
    const tail = " |\n";
    const fill: [4096]u8 = @splat('x');
    for ([_][]const u8{ "", "before\n", fill[0..4093].* ++ "\n", fill ++ "\n" }) |paragraph| {
        for (4095..4098) |size| {
            const row = fill[0 .. size - head.len - tail.len];
            for ([_]bool{ false, true }) |colour| {
                var output = std.Io.Writer.Allocating.init(std.testing.allocator);
                defer output.deinit();
                var renderer: Renderer = .{ .out = &output.writer, .colour = colour };
                try renderer.feed(paragraph);
                try renderer.feed(head);
                try std.testing.expectEqual(paragraph.len, output.written().len);
                try renderer.feed(row);
                try renderer.feed(tail);
                try renderer.finish();
                const expected = try std.mem.concat(std.testing.allocator, u8, if (size <= 4096)
                    &.{ paragraph, if (colour) quiet_head else "  h\n", "  ", row, "\n" }
                else
                    &.{ paragraph, head, row, tail });
                defer std.testing.allocator.free(expected);
                try std.testing.expectEqualStrings(expected, output.written());
                if (paragraph.len == 0) {
                    output.clearRetainingCapacity();
                    renderer = .{ .out = &output.writer, .colour = colour };
                    for ([_][]const u8{ head, row, tail }) |fragment| {
                        for (fragment) |byte| try renderer.feed(&.{byte});
                    }
                    try renderer.finish();
                    try std.testing.expectEqualStrings(expected, output.written());
                }
            }
        }
    }

    const columns = "| a | b |\n| --- | --- |\n| ";
    const rest = " | `literal` |\n| **bold** | x |\n";
    for ([_]bool{ false, true }) |line_boundary| {
        const row = fill[0 .. 4096 - columns.len - @intFromBool(line_boundary)];
        const boundary: []const u8 = if (line_boundary) "\n| next " else "";
        const literal = try std.mem.concat(std.testing.allocator, u8, &.{ columns, row, boundary, rest });
        defer std.testing.allocator.free(literal);
        var input: [4200]u8 = undefined;
        var expected: [4200]u8 = undefined;
        const raw = try std.fmt.bufPrint(&input, "{s}# after\n", .{literal});
        for ([_]bool{ false, true }) |colour| {
            const code: []const u8 = if (colour) "\x1b[94mliteral\x1b[0m" else "literal";
            const shown = try std.fmt.bufPrint(&expected, "{s}{s}{s} | {s} |\n| \x1b[1mbold\x1b[0m | x |\n\x1b[1mafter\x1b[0m\n", .{ columns, row, boundary, code });
            try expectBlockAtBoundaries(raw, shown, colour);
        }
    }
}

test "short and overflowing tables link each row once" {
    const row = "|[label](/target:9)|`/skip`|/path|\n";
    for ([_]usize{ 8, 250 }) |count| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed("|A|B|C|\n|-|-|-|\n");
        for (0..count) |_| try renderer.feed(row);
        try renderer.finish();
        try std.testing.expectEqual(count, std.mem.count(u8, output.written(), linked("file:///target", "label")));
        try std.testing.expectEqual(count, std.mem.count(u8, output.written(), linked("file:///path", "/path")));
        try std.testing.expectEqual(2 * count, std.mem.count(u8, output.written(), TerminalText.link_close));
    }
}

test "table overflow preserves cell targets across the buffer boundary and resumes after an oversized row" {
    const head = "|a|b|\n|-|-|\n";
    const row = "|`/skip|x`|[雪](/target:9)|\n";
    const fill = @as([Block.payload_limit]u8, @splat('x'));
    const prefix = "|" ++ fill[0 .. Block.payload_limit - head.len - row.len - 4].* ++ "|\n";
    const oversized = "|/skip " ++ fill ++ "|\n";
    const input = head ++ row ++ prefix ++ "|雪\\|x|/path|\n" ++ oversized ++ row ++ "|/last|";
    inline for ([_]bool{ false, true }) |colour| {
        const code = TerminalText.inline_code ++ "/skip|x\x1b[0m";
        const shown = comptime "|" ++ code ++ "|" ++ linked("file:///target", "雪") ++ "|\n";
        const rendered = comptime TerminalText.full_width_on ++ head ++ shown ++ prefix ++
            "|雪\\|x|" ++ linked("file:///path", "/path") ++ "|\n" ++ oversized ++ shown ++
            "|" ++ linked("file:///last", "/last") ++ "|" ++ TerminalText.full_width_off;
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        for ([_]bool{ false, true }) |single| {
            output.clearRetainingCapacity();
            var renderer: Renderer = .{ .out = &output.writer, .colour = colour, .destination = .{ .viewport = .unicode } };
            if (single) {
                for (input) |byte| try renderer.feed(&.{byte});
            } else try renderer.feed(input);
            try renderer.finish();
            try std.testing.expectEqualStrings(rendered, output.written());
        }
    }
}

test "thematic and Setext marker precedence is bounded at every split" {
    try expectSplitRendering("  * * *\n_\t_  _\n- - -\n", "───\n───\n───\n");
    try expectSplitRendering("Title\n---\n   ---\n    ---\n", "\x1b[1mTitle\x1b[0m\n───\n    ---\n");
    const marks: [128]u8 = @splat('-');
    try expectSplitRendering("Title\n" ++ marks[0..127].*, "\x1b[1mTitle\x1b[0m");
    try expectSplitRendering("Title\n" ++ marks ++ " *literal*\n", "Title\n" ++ marks ++ " *literal*\n");
    try expectSplitRendering("- item\n  - - -\n\n---", "\x1b[1m-\x1b[0m item\n  - - -\n\n───");
}

test "Setext keeps inline rendering and finishes the last line without adding a newline" {
    try expectSplitRendering("first *part*\nsecond [guide](https://example.test)\n===", "\x1b[1mfirst \x1b[0m\x1b[1m\x1b[3mpart\x1b[0m\x1b[1m\x1b[0m\n\x1b[1msecond \x1b]8;;https://example.test\x1b\\\x1b[0m\x1b[1m\x1b[4mguide\x1b[0m\x1b[1m\x1b]8;;\x1b\\\x1b[0m");
}

test "Setext paragraph chunks preserve citation filtering through every split" {
    try expectSplitRendering(
        "Retry policy before \u{e200}cite\u{e202}first\u{e201} rollout\n" ++
            "Verify the source \u{e200}cited but incomplete next\n===",
        "\x1b[1mRetry policy before  rollout\x1b[0m\n" ++
            "\x1b[1mVerify the source \u{e200}cited but incomplete next\x1b[0m",
    );
}

test "Setext lookahead leaves classified container lines live" {
    for ([_][]const u8{ "- list entry", "> quoted line" }) |opener| {
        var output = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer output.deinit();
        var renderer: Renderer = .{ .out = &output.writer };
        try renderer.feed(opener);
        try renderer.feed("\nLazy prose already visible");
        try std.testing.expect(std.mem.endsWith(u8, output.written(), "Lazy prose already visible"));
        try renderer.feed("\n\nOutside can still become a heading");
        try std.testing.expect(std.mem.endsWith(u8, output.written(), "Lazy prose already visible\n\n"));
        try renderer.feed("\n=");
        try renderer.finish();
        try std.testing.expect(std.mem.endsWith(u8, output.written(), "\x1b[1mOutside can still become a heading\x1b[0m"));
    }
}

test "Setext headings use the same inline link and code rendering as ATX headings" {
    const text = "[A label with `a]b`](https://example.test \"draft title\") and ``x`y``";
    var output: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&output);
    var renderer: Renderer = .{ .out = &writer };
    try renderer.feed("# " ++ text);
    try renderer.finish();
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "https://example.test") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "draft title") == null);
    try expectSplitRendering(text ++ "\n===", writer.buffered());
}

test "local file URI keeps its encoded address for bare and labelled links" {
    inline for (.{ "file:///tmp/clip%20%C3%A9.gif", "http://example.test/clip%20%C3%A9.gif", "https://example.test/clip%20%C3%A9.gif" }) |uri| {
        try expectRendered("[sample clip](" ++ uri ++ ")", comptime linked(uri, "sample clip"));
        try expectRendered(uri ++ ".", comptime linked(uri, uri) ++ ".");
        try expectRendered("<" ++ uri ++ ">", comptime linked(uri, uri));
        const start = "\x1b[1m" ++ TerminalText.link_open ++ uri ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4m";
        const end = "\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "\x1b[0m";
        try expectRendered("**<" ++ uri ++ ">**", start ++ uri ++ end);
        try expectRendered("**[clip](<" ++ uri ++ ">)**", start ++ "clip" ++ end);
    }
    try expectRendered("[clip](file:///tmp/a\\(b\\))", comptime linked("file:///tmp/a(b)", "clip"));
    const numbered = "file:///tmp/a%25:12:3";
    try expectRendered("[x](" ++ numbered ++ ")", comptime linked(numbered, "x"));
    try expectRendered("[x](file:///tmp/a&amp;b)", comptime linked("file:///tmp/a&b", "x"));
    try expectRendered("[x](file:///tmp/a&#10;b)", "[x](file:///tmp/a&#10;b)");
    const limit = "file:///" ++ @as([TerminalText.max_link_bytes - "file:///".len]u8, @splat('a'));
    try expectRendered(limit, comptime linked(limit, limit));
    try expectRendered(limit ++ "a", limit ++ "a");
}

test "local file URI rejects authorities, ambiguous paths and unsafe escapes" {
    inline for (.{ "file:///", "file:////host/a", "file://host/a", "file:///a%", "file:///a%GG", "file:///a%00", "file:///a%1B", "file:///a%2f", "file:///a%5C", "file:///a%C2%80", "file:///a%E2%80%AE", "file:///a%ff", "file:///a?q", "file:///a#b", "file:///aé", "https://example.test/aé" }) |uri| {
        try expectRendered(uri, uri);
        const angle = "<" ++ uri ++ ">";
        try expectRendered(angle, angle);
        const markdown = "[x](" ++ uri ++ ")";
        try expectRendered(markdown, markdown);
    }
}

test "nested angle links follow inner link priority outside images and code" {
    const outer = "file:///outer";
    inline for (.{ "https://a.example", "file:///tmp/inner%20link", "http://[::1]:8080/index" }) |address| {
        const angle = "<" ++ address ++ ">";
        const inner = comptime linked(address, address);
        const tail = "](" ++ comptime linked(outer, "/outer") ++ ")";
        try expectRendered("[see " ++ angle ++ "](/outer)", "[see " ++ inner ++ tail);
        try expectRendered("**[see " ++ angle ++ "](/outer)**", "\x1b[1m[see " ++ TerminalText.link_open ++ address ++ TerminalText.link_end ++ "\x1b[0m\x1b[1m\x1b[4m" ++ address ++ "\x1b[0m\x1b[1m" ++ TerminalText.link_close ++ "](/outer)\x1b[0m");
        try expectRendered("[see `unclosed " ++ angle ++ "](/outer)", "[see `unclosed " ++ inner ++ tail);
        try expectRendered("![see " ++ angle ++ "](/image)", "see " ++ angle);
        try expectRendered("[![see " ++ angle ++ "](/image)](/outer)", comptime linked(outer, "see " ++ angle));
        try expectRendered("[![see " ++ angle ++ "] z](/outer)", "[![see " ++ inner ++ "] z" ++ tail);
        try expectRendered("[\\" ++ angle ++ "](/outer)", comptime linked(outer, "\\" ++ angle));
        try expectRendered("[`" ++ angle ++ "`](/outer)", TerminalText.link_open ++ outer ++ TerminalText.link_end ++ "\x1b[4m\x1b[0m\x1b[4m" ++ TerminalText.inline_code ++ angle ++ "\x1b[0m\x1b[4m\x1b[0m" ++ TerminalText.link_close);
    }
    try expectRendered("[see <file://host/a>](/outer)", comptime linked(outer, "see <file://host/a>"));
}

test "nested angle candidates consume every byte of intervening image destinations" {
    inline for (.{ "</img>", "a`b", "img \"title\"" }) |destination| {
        const label = "<https://a/![x](" ++ destination ++ ")>";
        try expectRendered("[" ++ label ++ "](/outer)", comptime linked("file:///outer", "<https://a/x>"));
    }
    const invalid_image = "<https://a/![x](bad title)>";
    try expectRendered("[" ++ invalid_image ++ "](/outer)", comptime linked("file:///outer", invalid_image));
    inline for (.{ "https://a/![x](img)", "https://a/![x]foo" }) |address| {
        try expectRendered("[<" ++ address ++ ">](/outer)", "[" ++ comptime linked(address, address) ++ "](" ++ linked("file:///outer", "/outer") ++ ")");
    }
}

test "nested angle candidates follow opener ancestry across image boundaries" {
    const outer = "file:///outer";
    const tail = "](" ++ comptime linked(outer, "/outer") ++ ")";
    try expectRendered("[![<https://a/x](/img)>](/outer)", comptime linked(outer, "<https://a/x>"));
    try expectRendered("[![<https://a/x]oops>](/outer)", "[![" ++ comptime linked("https://a/x]oops", "https://a/x]oops") ++ tail);
    const entered = "https://a/![x";
    inline for (.{ "](img)", "]oops" }) |after| {
        try expectRendered("[<" ++ entered ++ ">" ++ after ++ "](/outer)", "[" ++ comptime linked(entered, entered) ++ after ++ tail);
    }
}

test "Mermaid captures only complete bounded fences with the source as drawn across feed splits" {
    const Probe = struct {
        seen: ?[]const u8 = null,
        fn capture(context: *anyopaque, bytes: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.seen = bytes;
        }

        fn check(input: []const u8, split: usize, expected: ?[]const u8) !void {
            var probe: @This() = .{};
            var output = std.Io.Writer.Allocating.init(std.testing.allocator);
            defer output.deinit();
            var renderer: Renderer = .{ .out = &output.writer, .destination = .{ .viewport = .unicode }, .diagrams = .{ .context = &probe, .capture = capture } };
            try renderer.feed(input[0..split]);
            if (split < input.len) try std.testing.expect(probe.seen == null);
            try renderer.feed(input[split..]);
            if (input[input.len - 1] != '\n') try std.testing.expect(probe.seen == null);
            try renderer.finish();
            if (expected) |source| {
                try std.testing.expectEqualStrings(source, probe.seen orelse return error.MissingSource);
                try std.testing.expect(std.mem.indexOf(u8, output.written(), TerminalText.link_open) == null);
            } else try std.testing.expect(probe.seen == null);
        }
    };
    const raw = "  flowchart LR\n  A-->B \u{e200}cite\u{e202}ref1\u{e201}\x1b\n";
    const input = "  ~~~~\tMeRmAiD extra\n" ++ raw ++ "~~~~~";
    for (0..input.len + 1) |split| try Probe.check(input, split, "  flowchart LR\n  A-->B \x1b\n");
    var copy: LastCode = .{};
    copy.feed(input);
    const range = copy.finish().?;
    try std.testing.expectEqualStrings(raw[0 .. raw.len - 1], input[range.start..][0..range.length]);
    for ([_][]const u8{ "```mermaid-js\nx\n```", "```text mermaid\nx\n```", "~~~mermaid\nx\n```", "```mermaid\nx", "```mermaid\nx\n```junk" }) |bad| try Probe.check(bad, 2, null);
    try Probe.check("> ```mermaid\n> graph LR\n> A --> B\n> ```", 7, "graph LR\nA --> B\n");
    const open = "```mermaid\n";
    for (4095..4098) |n| for ([_][]const u8{ "\n```", "\n```\n" }) |end| {
        var bytes: [4097]u8 = @splat('x');
        @memcpy(bytes[0..open.len], open);
        @memcpy(bytes[n - end.len .. n], end);
        try Probe.check(bytes[0..n], n - 1, if (n <= fence_limit) bytes[open.len .. n - end.len + 1] else null);
    };
}

test "captured commands suppress only the first bound local target across input splits" {
    try std.testing.expect(@sizeOf(Renderer) < 5 * 1024);
    const link = comptime linked("file:///demo", "/demo");
    const other = comptime linked("file:///tmp/x", "/tmp/x");
    const Case = struct { text: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .text = "/demo", .expected = "/demo" },
        .{ .text = "\"/tmp/a[n](/tmp/x) file\" /demo /demo", .expected = "\"" ++ comptime linked("file:///tmp/a%5Bn%5D%28/tmp/x%29%20file", "/tmp/a[n](/tmp/x) file") ++ "\" /demo " ++ link },
        .{ .text = "\"/tmp/open\t/demo /demo", .expected = "\"/tmp/open\t/demo " ++ link },
        .{ .text = "\"/tmp/open\t[tmp](/tmp/x) /demo /demo", .expected = "\"/tmp/open\t" ++ comptime linked("file:///tmp/x", "tmp") ++ " /demo " ++ link },
        .{ .text = "/demo /tmp/x /demo", .expected = "/demo " ++ other ++ " " ++ link },
        .{ .text = "try (/demo), /demo", .expected = "try (/demo), " ++ link },
        .{ .text = "[label](/demo) /demo", .expected = comptime linked("file:///demo", "label") ++ " " ++ link },
        .{ .text = "/demo [label](/demo)", .expected = "/demo " ++ comptime linked("file:///demo", "label") },
        .{ .text = "[Image 1]\n/demo\n/demo", .expected = "[Image 1]\n/demo\n" ++ link },
        .{ .text = "[bad /demo /demo", .expected = "[bad /demo " ++ link },
        .{ .text = "*bad /demo /demo", .expected = "*bad /demo " ++ link },
        .{ .text = "\"/demo\" /demo", .expected = "\"" ++ link ++ "\" /demo" },
        .{ .text = "```\n/demo\n```\n/demo", .expected = "  /demo\n" ++ link },
        .{ .text = " /demo.txt /demo", .expected = " " ++ comptime linked("file:///demo.txt", "/demo.txt") ++ " " ++ link },
    }) |case| {
        for (0..case.text.len + 1) |split| {
            var output: [1024]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&output);
            var commands: Commands = .{};
            try commands.add(std.testing.allocator, "demo");
            var renderer: Renderer = .{ .out = &writer, .commands = &commands };
            try renderer.feed(case.text[0..split]);
            for (case.text[split..]) |byte| try renderer.feed(&.{byte});
            try renderer.finish();
            try std.testing.expectEqualStrings(case.expected, writer.buffered());
        }
    }
    try expectRendered("/demo", link);
}

test "captured commands keep source order across code, multipart labels, citations and grids" {
    for ([_][]const u8{
        "| a | b |\n|---|---|\n| /path/a | /demo |\n/demo",
        "` /demo ` /demo",
        "[label](/path/a)\n[Image 1]\n/demo\n/demo",
        "a\xee\x88\x80cite\xee\x88\x82id\xee\x88\x81 /demo /demo",
        "```" ++ @as([prefix_limit]u8, @splat('z')) ++ "/foo\n/demo /demo",
        "[broken /foo /demo /demo",
        "*broken /foo /demo /demo",
        "`broken /foo /demo /demo",
        "\"/open /foo /demo /demo",
        "*" ++ @as([254]u8, @splat('x')) ++ " /demo /demo",
        "*x /demo " ++ @as([246]u8, @splat('x')) ++ " /demo",
        "| a | b |\n|---|---|\n| /path/a | " ++ @as([fence_limit]u8, @splat('x')) ++ " /foo |\n| /demo | /demo |\n",
        "| /other " ++ @as([fence_limit]u8, @splat('x')) ++ " /foo |\n/demo /demo",
        "[" ++ @as([fence_limit]u8, @splat('x')) ++ "](/path/a) /demo /demo",
        @as([fence_limit + 1]u8, @splat('x')) ++ " /demo /demo",
    }) |text| {
        for ([_]Destination{ .terminal, .{ .viewport = .wcwidth } }) |destination| {
            for ([_]bool{ false, true }) |bytewise| {
                var commands: Commands = .{};
                try commands.add(std.testing.allocator, "demo");
                var output: [8192]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&output);
                var renderer: Renderer = .{ .out = &writer, .commands = &commands, .destination = destination, .colour = false };
                if (bytewise) {
                    for (text) |byte| try renderer.feed(&.{byte});
                } else try renderer.feed(text);
                try renderer.finish();
                try std.testing.expectEqual(std.mem.countScalar(u8, text, '/'), commands.cursor.slash);
                try std.testing.expectEqual(1, std.mem.count(u8, writer.buffered(), TerminalText.link_open ++ "file:///demo"));
            }
        }
    }
}

test "captured commands retain ordered first references across Activity pages" {
    var commands: Commands = .{};
    defer commands.deinit(std.testing.allocator);
    const names = "abcdefghijklmnopq";
    for (names) |name| try commands.add(std.testing.allocator, &.{name});
    for (names, 1..) |name, ordinal| {
        const label = [_]u8{ '/', name };
        commands.feed(&label);
        commands.feed(" ");
        try std.testing.expect(commands.matches(ordinal, &label));
    }
    try std.testing.expectEqual(names.len, commands.bound);
}
