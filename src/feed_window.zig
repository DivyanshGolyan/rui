const std = @import("std");
const more_lines = @import("more_lines.zig");
const tool_presentation = @import("tool_presentation.zig");
const tool_fold = @import("tool_fold.zig");
const duration_text = @import("duration_text.zig");
const vaxis = @import("vaxis");
const unicode = @import("terminal_unicode");
const viewport = @import("ConversationViewport.zig");
const View = @import("session_view.zig");
const keymap = @import("keymap.zig");
const glyphs = @import("widgets/glyphs.zig");
const feed_tools = @import("feed_tools.zig");
const input_media = @import("input_media.zig");
const Say = @import("marks.zig").Say;

const activity_facts = @import("activity_facts.zig");
pub const StepRange = activity_facts.StepRange;

pub const Key = struct {
    position: u64,
    ordinal: u64 = 0,
    piece: u32 = 0,

    pub fn from(cursor: activity_facts.Search.Cursor) Key {
        return .{ .position = cursor.position, .ordinal = cursor.ordinal };
    }

    fn address(key: Key) activity_facts.Search.Cursor {
        return .{ .position = key.position, .ordinal = key.ordinal };
    }

    pub fn order(a: Key, b: Key) std.math.Order {
        const primary = std.math.order(a.position, b.position);
        if (primary != .eq) return primary;
        const secondary = std.math.order(a.ordinal, b.ordinal);
        return if (secondary == .eq) std.math.order(a.piece, b.piece) else secondary;
    }

    pub fn item(key: Key) Key {
        return .{ .position = key.position, .ordinal = key.ordinal };
    }
};
pub const MessageCopy = struct { key: Key, tiles: bool, code_line: ?u64 = null, selection_revision: u64 = 0 };
pub const CodeTarget = struct { key: Key, line: u64 };
pub const Point = struct { key: Key, offset: usize };
pub const MessageTarget = struct { offset: usize, target: View.Collapsed };
pub fn markTargets(document: anytype, written: []const View.Collapsed, targets: []MessageTarget) []const MessageTarget {
    var count: usize = 0;
    var at: usize = 0;
    while (count < @min(written.len, targets.len)) : (count += 1) {
        const mark = document.collapsed(at, document.length).first orelse break;
        targets[count] = .{ .offset = mark, .target = written[count] };
        at = mark + 1;
    }
    return targets[0..count];
}
pub const tail_key: Key = .{ .position = std.math.maxInt(u64), .ordinal = std.math.maxInt(u64) };
pub const Feed = @import("widgets/Feed.zig").Feed(Key);

pub const Text = struct {
    method: ?viewport.Method = null,
    bytes: []const u8,
    styles: []const viewport.RetainedStyle = &.{},
    tail: Tail = .{},

    const Tail = struct {
        pinned: u16 = 0,
        separator: u1 = 0,

        fn shownEnd(tail: Tail, end: usize) usize {
            return end - tail.pinned;
        }
    };

    fn body(text: Text) []const u8 {
        return text.bytes[0..text.tail.shownEnd(text.bytes.len)];
    }

    pub fn finishPiece(document: anytype, raw_head: []const u8) !Text {
        const separator = !std.mem.endsWith(u8, document.text(), "\n");
        if (separator) try document.append("\n");
        try document.prepare();
        const head_at = document.text().len;
        if (raw_head.len != 0) {
            try document.append(raw_head);
            try document.prepare();
        }
        var text = fromDocument(document);
        text.tail = .{ .pinned = @intCast(text.bytes.len - head_at), .separator = @intFromBool(separator) };
        return text;
    }

    pub fn fromDocument(document: anytype) Text {
        std.debug.assert(!document.escapeOwed());
        const bytes = document.text();
        return .{ .method = document.width_method, .bytes = bytes, .styles = document.styles[0..bytes.len] };
    }
};
pub const Steps = union(enum) {
    ordinary,
    single,
    collapsed: StepRange,
    member: StepRange,

    pub fn join(older: StepRange, newer: StepRange) StepRange {
        return .{ .first = older.first, .last = newer.last, .first_at = older.first_at, .last_at = newer.last_at, .count = older.count + newer.count };
    }

    pub fn one(key: Key, at: u64) StepRange {
        return .{ .first = key.address(), .last = key.address(), .first_at = at, .last_at = at, .count = 1 };
    }

    pub fn closed(self: Steps, key: Key, at: u64) ?StepRange {
        return switch (self) {
            .ordinary, .member => null,
            .collapsed => |range| range,
            .single => one(key, at),
        };
    }
};

pub const Entry = struct {
    key: Key,
    text: Text,
    tight: bool = false,
    messages: []const MessageTarget = &.{},
    ended_turn: ?u64 = null,
    error_copy: ?View.ErrorCopy = null,
    message_key: ?[36]u8 = null,
    has_source: bool = false,
    at: u64 = 0,
    joins_group: bool = false,
    steps: Steps = .ordinary,
    images: Images = .{},
    pieces: u32 = 1,

    pub fn summary(range: StepRange) Entry {
        return .{ .key = .from(range.first), .text = .{ .bytes = "\n" }, .at = range.last_at, .tight = true, .joins_group = true, .steps = .{ .collapsed = range } };
    }
};

pub const max_row_images = 8;
const tile_layout = @import("tile_layout.zig");
const part_text = @import("part_text.zig");
const Size = vaxis.vxfw.Size;
pub const Image = tile_layout.Held;
pub const Thumbnails = struct {
    userdata: *anyopaque,
    at: *const fn (*anyopaque, [32]u8) ?vaxis.Image,
};

const ImageStrip = struct {
    strip: tile_layout.Strip,
    sizes: [max_row_images]Size = undefined,
    placements: [max_row_images]?vaxis.Image.Placement = @splat(null),
    total: usize,
    keep: usize = 0,

    pub fn rows(self: *const ImageStrip) u16 {
        return self.strip.height + 1;
    }
};

pub const Images = struct {
    mode: part_text.ImageMode = .none,
    shown: [max_row_images]Image = undefined,
    count: u8 = 0,
    total: u32 = 0,

    pub fn addPart(self: *Images, reference: @import("input_parts.zig").ContentReference, media: @import("input_media.zig").Metadata) void {
        self.add(.{ .digest = reference.digest, .media = media });
    }

    pub fn add(self: *Images, image: Image) void {
        std.debug.assert(self.count < max_row_images);
        self.shown[self.count] = image;
        self.count += 1;
    }

    pub fn arrange(self: *const Images, room: u16, presentation: Presentation) ImageStrip {
        const cell = presentation.cell;
        const hook = presentation.previews();
        const total = @max(self.total, self.count, 1);
        const slots = if (self.count != 0) self.count else @min(total, max_row_images);
        var result: ImageStrip = .{ .strip = undefined, .total = total };
        var candidates: [max_row_images]Size = undefined;
        for (result.sizes[0..slots], 0..) |*size, index| {
            var buf: [part_text.max_compact_label_bytes]u8 = undefined;
            size.* = .{ .width = @intCast(part_text.compactLabel(@intCast(index + 1), &buf).len), .height = 1 };
            if (hook) |lookup| if (index < self.count) {
                const image = self.shown[index];
                const preview = tile_layout.preview(image.media.width, image.media.height, cell);
                candidates[index] = if (preview.size.width < size.width) preview.size else size.*;
                if (lookup.at(lookup.userdata, image.digest)) |known| {
                    size.* = preview.size;
                    result.placements[index] = .{ .img_id = known.id, .options = preview.options };
                }
            };
        }
        result.strip = tile_layout.pack(result.sizes[0..slots], total, room, .feed);
        if (hook != null and self.count != 0) {
            result.keep = tile_layout.pack(candidates[0..self.count], total, room, .feed).shown;
        }
        return result;
    }

    pub fn slice(self: *const Images) []const Image {
        return self.shown[0..self.count];
    }
};

pub const row_capacity = 32 * 1024;
pub const entry_capacity = 512;
pub const diagram_capacity = 32;
pub const byte_capacity = 65 * 1024;
pub const Tools = struct {
    const Self = @This();
    const Rows = std.AutoHashMapUnmanaged(Key, Shown);
    pub const Shown = feed_tools.Shown;

    pub const Read = struct {
        rows: *const Rows = &.empty,

        pub fn shown(self: Read, key: Key) Shown {
            return self.rows.get(key) orelse .{};
        }
    };

    allocator: std.mem.Allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator,
    rows: Rows = .empty,
    groups: std.AutoHashMapUnmanaged(Key, void) = .empty,

    pub fn deinit(self: *Self) void {
        self.rows.deinit(self.allocator);
        self.groups.deinit(self.allocator);
    }

    pub fn read(self: *const Self) Read {
        return .{ .rows = &self.rows };
    }

    pub fn isOpen(self: *const Self, key: Key) bool {
        return self.read().shown(key).open;
    }

    fn prepare(self: *Self, key: Key, next: Shown) !void {
        if (!self.rows.contains(key) and !std.meta.eql(next, Shown{})) try self.rows.ensureUnusedCapacity(self.allocator, 1);
    }

    fn commit(self: *Self, key: Key, next: Shown) void {
        if (std.meta.eql(next, Shown{})) {
            _ = self.rows.remove(key);
        } else self.rows.putAssumeCapacity(key, next);
    }

    pub fn set(self: *Self, key: Key, next: Shown) !void {
        if (!@import("builtin").is_test) @compileError("use Window.showTool to update resident tool rows");
        try self.prepare(key, next);
        self.commit(key, next);
    }

    fn toggleGroup(self: *Self, key: Key) !void {
        if (!self.groups.remove(key)) try self.groups.put(self.allocator, key, {});
    }

    pub fn groupOpen(self: *const Self, key: Key) bool {
        return self.groups.contains(key);
    }
};

test "expansion preferences survive beyond 64 entries" {
    var tools: Tools = .{};
    defer tools.deinit();
    const both: Tools.Shown = .{ .open = true, .parts = .{ .input = true, .output = true } };
    for (0..130) |i| try tools.set(.{ .position = i + 1 }, both);
    const read = tools.read();
    for (0..130) |i| try tools.toggleGroup(.{ .position = i + 1 });
    for (0..130) |i| {
        const key: Key = .{ .position = i + 1 };
        try std.testing.expectEqual(both, read.shown(key));
        try std.testing.expect(tools.groupOpen(key));
    }
    const key: Key = .{ .position = 1 };
    try tools.toggleGroup(key);
    try std.testing.expect(!tools.groupOpen(key));
    try std.testing.expectEqual(both, read.shown(key));
    try tools.set(key, tools.read().shown(key).toggle(.input));
    try std.testing.expectEqual(tool_fold.Parts{ .output = true }, tools.read().shown(key).parts);
    try std.testing.expectEqual(both, tools.read().shown(.{ .position = 2 }));
}

pub const RetryOffer = @import("session_work.zig").RetryOffer;

pub const FoldHit = union(enum) { group: Key, step: Key };
pub const Said = struct {
    tiled: bool = false,
    kind: viewport.Said,
    copyable: bool,
    time: ?[5]u8,
};
pub const message_note_capacity = 64 + 4 * @import("outcome_code.zig").max_bytes;
pub const MessageNote = struct { key: [36]u8, say: Say };
pub const DiagramSpace = struct {
    revision: u64,
    last: usize,
    rows: u16,
};

pub const Presentation = struct {
    space: []const DiagramSpace = &.{},
    cell: Size = .{},
    thumbnails: ?Thumbnails = null,
    retry: ?RetryOffer = null,
    message_note: ?MessageNote = null,
    unicode: bool = true,

    fn previews(self: Presentation) ?Thumbnails {
        return if (self.cell.width != 0 and self.cell.height != 0) self.thumbnails else null;
    }
};

const NoteLine = struct {
    document: viewport.Sized(message_note_capacity, true) = .{},
    fn init(self: *NoteLine, window: *const Window, entry: Window.Stored, offset: usize, presentation: Presentation) ?enum { error_count, message } {
        if (window.errors.get(entry.key)) |copy| {
            if (copy.failed_updates > 1 and window.document.lineEnd(offset) + 1 == entry.shownEnd()) {
                self.document = .{ .width_method = window.document.width_method };
                var buffer: [message_note_capacity]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "\x1b[90m  " ++ View.ErrorCopy.count_text ++ "\x1b[0m\n", .{copy.failed_updates}) catch unreachable;
                self.document.append(text) catch unreachable;
                self.document.prepare() catch unreachable;
                return .error_count;
            }
        }
        const note = presentation.message_note orelse return null;
        if (!carriesNote(entry, note.key) or window.document.lineEnd(offset) + 1 != entry.shownEnd()) return null;
        self.document = .{ .width_method = window.document.width_method };
        self.document.append("\x1b[90m  ") catch unreachable;
        self.document.append(note.say.sign()) catch unreachable;
        var spelled: [message_note_capacity]u8 = undefined;
        var words = std.Io.Writer.fixed(&spelled);
        glyphs.project(&words, note.say.words, .of(presentation.unicode)) catch unreachable;
        self.document.append(words.buffered()) catch unreachable;
        self.document.append("\x1b[0m\n") catch unreachable;
        self.document.prepare() catch unreachable;
        return .message;
    }
};

fn carriesNote(entry: Window.Stored, message_key: [36]u8) bool {
    const key = entry.message_key orelse return false;
    return !entry.continues() and std.mem.eql(u8, &key, &message_key);
}

const EndingSuffix = struct {
    text: []const u8,
    copy_end: usize,
    hint_start: usize,

    fn init(comptime script: glyphs.Script, comptime copy: []const u8) EndingSuffix {
        const sep = glyphs.get(script).separator;
        return .{ .text = copy ++ sep ++ keymap.retry_hint, .copy_end = copy.len, .hint_start = copy.len + sep.len };
    }
};

const ending_suffixes = std.enums.EnumArray(glyphs.Script, EndingSuffix).init(.{
    .unicode = .init(.unicode, " ⧉"),
    .ascii = .init(.ascii, " [Copy]"),
});

pub fn endingCell(cell: vaxis.Cell) ?enum { separator, hint, copy } {
    const at = @intFromPtr(cell.char.grapheme.ptr);
    if (cell.char.grapheme.len == 0) return null;
    for (std.enums.values(glyphs.Script)) |script| {
        const suffix = ending_suffixes.get(script);
        const start = @intFromPtr(suffix.text.ptr);
        if (at < start or at >= start + suffix.text.len) continue;
        if (at == start) return .separator;
        if (at - start < suffix.copy_end) return .copy;
        return if (at - start < suffix.hint_start) .separator else .hint;
    }
    return null;
}

const Document = viewport.Sized(byte_capacity, true);
const FoldDoc = viewport.Sized(512, true);
const step_heading_limit = 200;
const fold_pad: [256]u8 = @splat(' ');
const marker_cells = 4;

fn foldDoc(source: *const Document) FoldDoc {
    return .{ .quotes = source.quotes };
}

const ActivityHeading = struct {
    source: *const Document,
    offset: usize,
    disclosure: Disclosure,
    suffix: []const u8,

    fn grouped(self: ActivityHeading, layout: viewport.Layout, presentation: Presentation, elapsed: ?u64) ?FoldLine {
        const source = self.source;
        const start = source.activityTextStart(self.offset) orelse self.offset;
        const end = source.lineEnd(self.offset);
        if (end < start or end - start > step_heading_limit) return null;
        const marker = self.disclosure.gutter(presentation.unicode);
        var doc = foldDoc(source);
        const at = copied: {
            if (elapsed) |seconds| {
                var buffer: [duration_text.max_one_bytes]u8 = undefined;
                const duration = duration_text.one(&buffer, seconds);
                const used = marker_cells + source.shownCells(start, end, .word) + vaxis.gwidth.gwidth(self.suffix, layout.method) + duration.len;
                const pad = @as(usize, layout.width) -| used;
                if (pad >= 1 and pad <= fold_pad.len) {
                    const timed = doc.copyActivity(source, self.offset, marker, &.{ self.suffix, fold_pad[0..pad], duration });
                    if (doc.lineRows(layout, 0) == 1) break :copied timed;
                }
            }
            break :copied doc.copyActivity(source, self.offset, marker, &.{self.suffix});
        };
        return .{ .doc = doc, .copied = .{ .disclosure = self.disclosure, .at = at, .source = start, .len = end - start, .suffix = self.suffix } };
    }
};

const Disclosure = enum {
    none,
    closed,
    open,

    fn gutter(self: Disclosure, symbols: bool) []const u8 {
        return switch (self) {
            .none => "    ",
            .closed => if (symbols) "  › " else "  > ",
            .open => if (symbols) "  ▾ " else "  v ",
        };
    }
};

const Copied = struct {
    disclosure: Disclosure,
    at: usize,
    source: usize,
    len: usize,
    suffix: []const u8,

    fn disclosureOf(copy: ?Copied) Disclosure {
        return if (copy) |step| step.disclosure else .none;
    }

    fn suffixAt(copy: ?Copied, index: usize) ?[]const u8 {
        const span = copy orelse return null;
        const start = span.at + span.len;
        if (index < start or index >= start + span.suffix.len) return null;
        return span.suffix[index - start ..];
    }

    fn sourceAt(copy: ?Copied, index: usize) ?usize {
        const span = copy orelse return null;
        if (index < span.at or index >= span.at + span.len) return null;
        return span.source + (index - span.at);
    }
};

const FoldLine = struct { doc: FoldDoc, copied: ?Copied = null };

const selecting = @import("transcript_selection.zig");
const TextRange = @import("text_drag.zig").Range;
const TextSpot = @import("text_drag.zig").Spot;
const no_text: TextRange = .{ .from = 0, .to = 0 };
const Lines = selecting.Lines;

const Role = union(enum) {
    plain,
    first: struct { group: tool_fold.Group, open: bool },
    member: struct { last: bool },
    hidden: usize,
    piece: struct { in_run: bool, last: bool },
};

const Fold = struct {
    shown_end: usize,
    gap: u1 = 0,
    prefix: ?FoldDoc = null,
    first: ?FoldLine = null,
    inset: u16 = 0,
    lead: ?usize = null,

    fn sourceEnd(fold: *const Fold, entry: Window.Stored) usize {
        if (fold.first) |*first| if (first.copied == null) return entry.offset;
        if (!entry.continues()) return fold.shown_end;
        return @min(fold.shown_end, entry.shownEnd() - entry.tail.separator);
    }

    fn leads(fold: *const Fold, entry: Window.Stored, offset: usize) bool {
        return offset == fold.lead orelse entry.offset;
    }
};

pub const Window = struct {
    const Checked = struct { revision: u64, method: viewport.Method, tiles: bool };
    const Target = struct { point: Point, target: View.Collapsed };
    pub const Stored = struct {
        key: Key,
        inserted: u64,
        method: ?viewport.Method = null,
        refresh: enum { ready, failed, full } = .ready,
        blocked_reason: RowRefresh.Reason = .images,
        offset: usize,
        length: usize,
        tight: bool,
        ended_turn: ?u64 = null,
        message_key: ?[36]u8 = null,
        has_source: bool = false,
        at: u64 = 0,
        joins_group: bool = false,
        images: Images = .{},
        pieces: u32 = 1,
        tail: Text.Tail = .{},

        fn continues(entry: Stored) bool {
            return entry.key.piece + 1 < entry.pieces;
        }

        fn shownEnd(entry: Stored) usize {
            return entry.tail.shownEnd(entry.offset + entry.length);
        }
    };

    document: Document = Document.empty_feed,
    entries: [entry_capacity]Stored = undefined,
    count: usize = 0,
    revision: u64 = 0,
    refresh_checked: ?Checked = null,
    tools: Tools = .{},
    errors: std.AutoHashMapUnmanaged(Key, View.ErrorCopy) = .empty,
    projected: std.AutoHashMapUnmanaged(Key, union(enum) { step, collapsed: StepRange }) = .empty,
    open_ranges: std.ArrayList(StepRange) = .empty,
    reopen_above: ?StepRange = null,
    reopen_below: ?StepRange = null,
    last_scanned_step: ?Key = null,
    at_start: bool = false,
    at_end: bool = false,
    low: ?Key = null,
    high: ?Key = null,
    measured: ?Measurement = null,
    dimensions: [entry_capacity + 1]Feed.Entry = undefined,
    tail_rows: u32 = 0,
    tail_lines: [1]u32 = undefined,
    targets: [entry_capacity]Target = undefined,
    target_count: usize = 0,
    line_rows: [byte_capacity]u32 = undefined,

    pub fn initEmpty(self: *Window) void {
        const empty: Window = .{};
        inline for (std.enums.values(std.meta.FieldEnum(Window))) |field| switch (field) {
            .document => self.document.initEmpty(.feed),
            .entries, .dimensions, .tail_lines, .targets, .line_rows => {},
            else => @field(self, @tagName(field)) = @field(empty, @tagName(field)),
        };
    }

    pub fn deinit(self: *Window) void {
        self.open_ranges.deinit(self.tools.allocator);
        self.projected.deinit(self.tools.allocator);
        self.errors.deinit(self.tools.allocator);
        self.tools.deinit();
    }

    pub fn expansions(self: *const Window) Tools.Read {
        return self.tools.read();
    }

    pub const Error = error{WindowFull};

    pub const HeldImages = struct {
        entries: []const Stored,
        row: usize = 0,
        image: usize = 0,

        pub fn next(self: *HeldImages) ?Image {
            while (self.row < self.entries.len) {
                const images = self.entries[self.row].images;
                if (self.image < images.count) {
                    defer self.image += 1;
                    return images.shown[self.image];
                }
                self.row += 1;
                self.image = 0;
            }
            return null;
        }
    };

    pub const RowRefresh = struct {
        key: Key,
        inserted: u64,
        resident: u32 = 1,
        pieces: u32 = 1,

        reason: Reason = .images,
        const Reason = enum { images, width };

        pub fn replacementCount(self: RowRefresh, pieces: u32) u32 {
            return if (self.resident == self.pieces) pieces else @min(self.resident, pieces);
        }

        pub fn firstPiece(self: RowRefresh, pieces: u32) u32 {
            const last_start = pieces - self.replacementCount(pieces);
            if (self.key.piece + self.resident == self.pieces) return last_start;
            return @min(self.key.piece, last_start);
        }
    };

    fn itemSpan(self: *const Window, index: usize) RowRefresh {
        const entry = &self.entries[index];
        var end = index + 1;
        while (end < self.count and self.entries[end].key.item().order(entry.key.item()) == .eq) end += 1;
        return .{ .key = entry.key, .inserted = entry.inserted, .resident = @intCast(end - index), .pieces = entry.pieces };
    }

    pub fn pageTiles(self: *const Window, page: ?@import("feed_reads.zig").Policy(Key).Page, supported: bool) bool {
        const next = page orelse return supported;
        if (!next.piece) return supported;
        const index = self.indexOf(next.from.?) orelse return supported;
        return supported and self.entries[index].images.mode != .labelled;
    }

    pub fn settleRefreshFailure(self: *Window, request: ?RowRefresh, failed: bool) void {
        if (failed) self.stopRowRefresh(self.rowRefreshIndex(request orelse return) orelse return, request.?, .failed);
    }

    fn needsWidth(self: *const Window, index: usize, span: RowRefresh, method: viewport.Method) bool {
        const entry = &self.entries[index];
        if (entry.refresh != .ready and entry.blocked_reason == .width) return false;
        for (self.entries[index..][0..span.resident]) |piece| {
            if (piece.method != null and piece.method.? != method) return true;
        }
        return false;
    }

    pub fn beforeContinuation(self: *const Window, page: ?@import("feed_reads.zig").Policy(Key).Page, method: viewport.Method) ?RowRefresh {
        const next = page orelse return null;
        if (!next.piece) return null;
        const index = self.firstOfItem(next.from.?) orelse return null;
        var span = self.itemSpan(index);
        if (!self.needsWidth(index, span, method)) return null;
        span.reason = .width;
        return span;
    }

    pub fn nextRowRefresh(self: *Window, method: viewport.Method, tiles: bool) ?RowRefresh {
        const checked: Checked = .{ .revision = self.revision, .method = method, .tiles = tiles };
        if (self.refresh_checked) |last| if (std.meta.eql(last, checked)) return null;
        var index: usize = 0;
        while (index < self.count) {
            var span = self.itemSpan(index);
            defer index += span.resident;
            if (self.needsWidth(index, span, method)) {
                span.reason = .width;
                return span;
            }
            const entry = &self.entries[index];
            if (entry.refresh == .ready and tiles and entry.key.piece == 0 and entry.images.mode == .labelled) return span;
        }
        self.refresh_checked = checked;
        return null;
    }

    pub fn rowRefreshIndex(self: *const Window, request: RowRefresh) ?usize {
        const index = self.firstOfItem(request.key) orelse return null;
        var current = self.itemSpan(index);
        current.reason = request.reason;
        if (!std.meta.eql(request, current)) return null;
        return index;
    }

    pub fn stopRowRefresh(self: *Window, index: usize, request: RowRefresh, reason: enum { failed, full }) void {
        self.entries[index].blocked_reason = request.reason;
        self.entries[index].refresh = if (reason == .full) .full else .failed;
    }

    fn spaceReleased(self: *Window) void {
        for (self.entries[0..self.count]) |*entry| {
            if (entry.refresh == .full) entry.refresh = .ready;
        }
    }

    fn captionPin(self: *const Window, index: usize, pin: Feed.Pin, rows: []const Entry) ?Feed.Pin {
        const pinned = self.indexOf(pin.key) orelse return null;
        const start = self.topOf(.{ .first = pinned, .line = pin.line }) orelse return null;
        const at = self.entries[pinned].offset + start.offset;
        if (at >= self.entries[pinned].shownEnd()) return null;
        const bytes = self.document.text();
        const caption = bytes[at..self.document.lineEnd(at)];
        var skip: usize = 0;
        for (self.entries[index .. pinned + 1]) |entry| {
            var offset = entry.offset;
            while (offset < @min(at, entry.shownEnd())) {
                const end = self.document.lineEnd(offset);
                if (std.mem.eql(u8, bytes[offset..end], caption)) skip += 1;
                offset = end + 1;
            }
        }
        for (rows) |row| {
            const body = row.text.body();
            var offset: usize = 0;
            var line: u32 = 0;
            while (offset < body.len) : (line += 1) {
                const end = std.mem.indexOfScalarPos(u8, body, offset, '\n') orelse body.len;
                if (std.mem.eql(u8, body[offset..end], caption)) {
                    if (skip == 0) return .{ .key = row.key, .line = line, .row = pin.row };
                    skip -= 1;
                }
                offset = end + 1;
            }
        }
        return null;
    }

    pub fn refreshRows(self: *Window, index: usize, refresh: RowRefresh, rows: []Entry, anchor: *Feed, layout: viewport.Layout, presentation: Presentation) Error!void {
        const pinned = anchor.anchor == .at and anchor.anchor.at.key.item().order(refresh.key.item()) == .eq;
        const caption = if (pinned) self.captionPin(index, anchor.anchor.at, rows) else null;
        if (rows[0].error_copy) |*copy| {
            if (self.errors.get(rows[0].key)) |prior| copy.previous_failure = prior.previous_failure;
        }
        for (rows) |*row| row.steps = self.stepsAt(self.entries[index].key);
        try self.splice(index, refresh.resident, rows);
        if (self.low) |low| {
            if (low.order(refresh.key) == .eq) self.low = rows[0].key;
        }
        if (self.high) |high| {
            if (high.item().order(refresh.key.item()) == .eq) self.high = rows[rows.len - 1].key;
        }
        if (!pinned) return;
        const pin = &anchor.anchor.at;
        if (caption) |mapped| {
            pin.* = mapped;
            const first = index + mapped.key.piece - rows[0].key.piece;
            const entry = self.entries[first];
            const point = self.topOf(.{ .first = first, .line = mapped.line }).?;
            pin.row +|= self.tileRows(entry, entry.offset + point.offset, layout.width, presentation);
        } else pin.key = rows[@min(pin.key.piece - refresh.key.piece, rows.len - 1)].key;
        const selected = index + pin.key.piece - rows[0].key.piece;
        anchor.replace(self.anchored(anchor, layout, presentation)[selected]);
    }

    pub fn imagesAt(self: *const Window, offset: usize) ?Images {
        for (self.entries[0..self.count]) |entry| {
            if (offset >= entry.offset and offset < entry.offset + entry.length) return entry.images;
        }
        return null;
    }

    pub fn heldImages(self: *const Window) HeldImages {
        return .{ .entries = self.entries[0..self.count] };
    }

    pub fn edges(self: *const Window) Feed.Edges {
        return .{ .start = self.at_start, .end = self.at_end };
    }

    pub const Settled = struct { complete: bool, low: ?Key, high: ?Key, at_start: bool, at_end: bool };

    pub fn settle(self: *Window, direction: enum { backward, forward }, opening: bool, page: Settled) void {
        if (direction == .backward) {
            self.low = if (page.complete) page.low else if (self.count != 0) self.entries[0].key else self.low;
            self.at_start = page.complete and page.at_start;
            if (opening) {
                self.high = page.high;
                self.at_end = page.at_end;
            }
        } else {
            self.high = if (page.complete) page.high else if (self.count != 0) self.through(self.entries[self.count - 1].key) else self.high;
            self.at_end = page.complete and page.at_end;
        }
    }

    pub fn beginReveal(self: *Window) void {
        self.trim(self.count, 0);
        self.low = null;
        self.high = null;
        self.at_start = false;
        self.at_end = false;
    }

    pub fn settleReveal(self: *Window, page: Settled, started_at_start: bool) void {
        self.low = if (page.complete) page.low else if (self.count != 0) self.entries[0].key else null;
        self.at_start = page.complete and started_at_start;
        self.settle(.forward, false, page);
    }

    pub fn stepsAt(self: *const Window, key: Key) Steps {
        const projected = self.projected.get(key) orelse return .ordinary;
        if (projected == .collapsed) return .{ .collapsed = projected.collapsed };
        const index = self.openRangeIndex(key.item());
        if (index == self.open_ranges.items.len) return .single;
        const range = self.open_ranges.items[index];
        if (key.item().order(.from(range.first)) == .lt) return .single;
        return .{ .member = range };
    }

    fn through(self: *const Window, key: Key) Key {
        return switch (self.stepsAt(key)) {
            .collapsed => |range| .from(range.last),
            else => key,
        };
    }

    fn extendMembers(self: *Window, old: StepRange, combined: StepRange) void {
        self.open_ranges.items[self.openRangeIndex(.from(old.first))] = combined;
        self.revision +%= 1;
    }

    pub fn beginScan(self: *Window, read: @import("feed_reads.zig").Read) bool {
        switch (read) {
            .opening => self.last_scanned_step = null,
            .scan => {},
            .fill_above, .fill_below, .permission, .hint => return false,
        }
        return true;
    }

    pub fn observeTail(self: *Window, incoming: ?StepRange, detached: bool) void {
        const previous = self.last_scanned_step;
        self.last_scanned_step = if (incoming) |range| .from(range.last) else null;
        if (!detached) return;
        const last = previous orelse return;
        const next = incoming orelse return;
        const index = self.openRangeIndex(last);
        if (index == self.open_ranges.items.len) return;
        const open = self.open_ranges.items[index];
        if (last.order(.from(open.last)) == .eq and last.order(.from(next.first)) == .lt) {
            self.extendMembers(open, Steps.join(open, next));
        }
    }

    pub const Extension = enum { separate, joined, expand };

    pub fn extendGroup(self: *Window, entry: Entry, backward: bool, anchor: *Feed) Error!Extension {
        const incoming = entry.steps.closed(entry.key, entry.at) orelse return .separate;
        if ((backward or self.count != 0) and self.reopenRange(incoming, backward)) return .expand;
        if (self.count == 0) return .separate;
        const i = if (backward) 0 else self.count - 1;
        const edge = self.entries[i];
        if (edge.key.item().order(entry.key.item()) == .eq) return .separate;
        const existing = self.stepsAt(edge.key);
        const old = if (existing == .member) existing.member else existing.closed(edge.key, edge.at) orelse return .separate;
        const combined = if (backward) Steps.join(incoming, old) else Steps.join(old, incoming);
        if (existing == .member) {
            self.extendMembers(old, combined);
            return .expand;
        }
        if (existing == .single and (edge.pieces > 1 or entry.pieces > 1)) {
            try self.rememberGroup(combined);
            self.revision +%= 1;
            return .expand;
        }
        const summary = Entry.summary(combined);
        try self.splice(i, 1, &.{summary});
        if (anchor.anchor == .at and anchor.anchor.at.key.order(edge.key) == .eq) anchor.apply(.{ .pin = .{ .key = summary.key } });
        return .joined;
    }

    pub fn showMembers(self: *Window, range: StepRange, entries: []const Entry) ?usize {
        const key = Key.from(range.first);
        const index = self.indexOf(key) orelse return null;
        const steps = self.stepsAt(self.entries[index].key);
        if (steps != .collapsed or !std.meta.eql(steps.collapsed, range)) return null;
        if (entries.len == 0 or entries[0].key.order(key) != .eq) return null;
        const tail = entries[entries.len - 1];
        if (tail.key.order(.from(range.last)) == .eq and tail.pieces == 1) {
            if (self.splice(index, 1, entries)) |_| return entries.len else |_| {}
        }
        var at = index;
        var take = entries.len;
        while (true) {
            self.splice(at, self.count - at, entries[0..take]) catch {
                if (take > 1) {
                    take -= 1;
                } else {
                    if (at == 0) return null;
                    self.trim(1, 0);
                    at -= 1;
                }
                continue;
            };
            self.high = entries[take - 1].key;
            self.at_end = false;
            return take;
        }
    }

    fn openRangeIndex(self: *const Window, key: Key) usize {
        return std.sort.lowerBound(StepRange, self.open_ranges.items, key, struct {
            fn compare(at: Key, range: StepRange) std.math.Order {
                return at.order(.from(range.last));
            }
        }.compare);
    }

    fn openedRange(self: *const Window, incoming: StepRange) ?StepRange {
        const index = self.openRangeIndex(.from(incoming.first));
        if (index == self.open_ranges.items.len) return null;
        const saved = self.open_ranges.items[index];
        if (Key.from(incoming.last).order(.from(saved.first)) == .lt) return null;
        if (Key.from(incoming.first).order(.from(saved.first)) == .lt or Key.from(incoming.last).order(.from(saved.last)) == .gt) return incoming;
        return saved;
    }

    fn rememberGroup(self: *Window, range: StepRange) Error!void {
        const index = self.openRangeIndex(.from(range.first));
        if (self.openedRange(range)) |open| {
            self.open_ranges.items[index] = open;
        } else self.open_ranges.insert(self.tools.allocator, index, range) catch return error.WindowFull;
    }

    fn reopenRange(self: *Window, incoming: StepRange, backward: bool) bool {
        const range = self.openedRange(incoming) orelse return false;
        if (backward) self.reopen_above = range else self.reopen_below = range;
        return true;
    }

    pub fn pageMembers(self: *const Window, read: @import("feed_reads.zig").Read) ?StepRange {
        return switch (read) {
            .fill_above => self.moreMembers(true),
            .fill_below => self.moreMembers(false),
            .opening, .scan, .permission, .hint => null,
        };
    }

    pub fn moreMembers(self: *const Window, backward: bool) ?StepRange {
        if (if (backward) self.reopen_above else self.reopen_below) |range| return range;
        if (self.count == 0) return null;
        const edge = self.entries[if (backward) 0 else self.count - 1];
        const steps = self.stepsAt(edge.key);
        if (steps != .member) return null;
        const range = steps.member;
        if (if (backward) self.lowContinued() else self.highContinues()) return range;
        if (edge.key.item().order(.from(if (backward) range.first else range.last)) == .eq) return null;
        return range;
    }

    pub fn collapse(self: *Window, range: StepRange, anchor: *Feed) Error!void {
        const first = Key.from(range.first);
        const last = Key.from(range.last);
        var begin: usize = 0;
        while (begin < self.count and self.entries[begin].key.order(first) == .lt) begin += 1;
        var end = begin;
        while (end < self.count and self.entries[end].key.item().order(last) != .gt) end += 1;
        if (end == begin) return;
        try self.splice(begin, end - begin, &.{Entry.summary(range)});
        _ = self.open_ranges.orderedRemove(self.openRangeIndex(first));
        if (begin == 0) self.low = first;
        if (begin + 1 == self.count and !self.at_end) self.high = last;
        if (anchor.anchor == .at and anchor.anchor.at.key.order(first) != .lt and anchor.anchor.at.key.item().order(last) != .gt) anchor.apply(.{ .pin = .{ .key = first } });
    }

    pub fn prepend(self: *Window, entries: []const Entry) Error!void {
        try self.splice(0, 0, entries);
    }

    pub fn append(self: *Window, entries: []const Entry) Error!void {
        try self.splice(self.count, 0, entries);
    }

    pub fn replace(self: *Window, key: Key, new_text: Text) Error!void {
        const index = self.indexOf(key) orelse unreachable;
        try self.replaceAt(index, 1, key, new_text, self.entries[index].images, &.{}, self.entries[index].pieces);
    }

    fn replaceAt(self: *Window, index: usize, remove: usize, key: Key, new_text: Text, images: Images, messages: []const MessageTarget, pieces: u32) Error!void {
        const old = self.entries[index];
        try self.splice(index, remove, &.{.{ .key = key, .text = new_text, .tight = old.tight, .ended_turn = old.ended_turn, .error_copy = self.errors.get(old.key), .message_key = old.message_key, .has_source = old.has_source, .at = old.at, .joins_group = old.joins_group, .steps = self.stepsAt(old.key), .images = images, .messages = messages, .pieces = pieces }});
    }

    fn firstOfItem(self: *const Window, key: Key) ?usize {
        for (self.entries[0..self.count], 0..) |entry, index| if (entry.key.item().order(key.item()) == .eq) return index;
        return null;
    }

    pub fn highContinues(self: *const Window) bool {
        if (self.count == 0) return false;
        return self.entries[self.count - 1].continues();
    }

    pub fn lowContinued(self: *const Window) bool {
        return self.count != 0 and self.entries[0].key.piece != 0;
    }

    pub fn toggle(self: *const Window, key: Key, part: ?tool_fold.Side) Tools.Shown {
        return self.expansions().shown(key).toggle(part);
    }

    pub fn showTool(self: *Window, key: Key, open: bool, parts: tool_fold.Parts, new_text: Text, images: Images, messages: []const MessageTarget, pieces: u32) (Error || std.mem.Allocator.Error)!?usize {
        const next: Tools.Shown = .{ .open = open, .parts = parts };
        try self.tools.prepare(key, next);
        const index = self.firstOfItem(key) orelse {
            self.tools.commit(key, next);
            return null;
        };
        var end = if (pieces > 1) self.count else index + 1;
        while (end < self.count and self.entries[end].key.item().order(key) == .eq) end += 1;
        try self.replaceAt(index, end - index, key, new_text, images, messages, pieces);
        if (index == 0) self.low = key;
        if (pieces > 1) {
            self.high = key;
            self.at_end = false;
        } else if (self.high) |high| {
            if (high.item().order(key) == .eq) self.high = key;
        }
        self.tools.commit(key, next);
        return index;
    }

    pub const Room = union(enum) { prepend, append, replace: Key };

    pub fn retainViewport(window: *Window, anchor: *Feed, height: u16, layout: viewport.Layout, presentation: Presentation) void {
        if (window.count < 2 or height == 0 or anchor.banked_rows != 0) return;
        const entries = window.anchored(anchor, layout, presentation)[0..window.count];
        var drops = anchor.trim(entries, height, 1, window.edges());
        if (drops.drop_back != 0) drops.drop_back -= window.gapPlain(window.count - drops.drop_back - 1);
        if (!drops.dropsNothing()) window.trim(drops.drop_front, drops.drop_back);
    }

    pub fn makeRoom(window: *Window, need: Room, anchor: *Feed, height: u16, layout: viewport.Layout, presentation: Presentation) bool {
        const entries = window.anchored(anchor, layout, presentation)[0..window.count];
        var drops = anchor.trim(entries, height, window.count -| 1, window.edges());
        switch (need) {
            .prepend => {
                drops.drop_front = 0;
                if (drops.dropsNothing() and anchor.releaseOpposite(entries, height, window.edges(), .above)) drops.drop_back = 1;
            },
            .append => {
                drops.drop_back = 0;
                if (drops.dropsNothing() and window.count != 0 and (anchor.following() or anchor.releaseOpposite(entries, height, window.edges(), .below))) drops.drop_front = 1;
            },
            .replace => |key| {
                if (drops.drop_front != 0 and window.entries[0].key.item().order(key.item()) == .eq) drops.drop_front = 0;
                if (drops.drop_back != 0 and window.entries[window.count - 1].key.item().order(key.item()) == .eq) drops.drop_back = 0;
            },
        }
        if (drops.dropsNothing()) return false;
        window.trim(drops.drop_front, drops.drop_back);
        return true;
    }

    pub fn trim(self: *Window, drop_front: usize, drop_back: usize) void {
        if (drop_front != 0 or drop_back != 0) self.revision +%= 1;
        std.debug.assert(drop_front + drop_back <= self.count);
        const end = self.count - drop_back;
        const start_byte = if (drop_front < self.count) self.entries[drop_front].offset else self.document.length;
        const end_byte = if (end < self.count) self.entries[end].offset else self.document.length;
        self.forgetRows(self.entries[0..drop_front]);
        self.forgetRows(self.entries[end..self.count]);
        self.document.retain(start_byte, end_byte);
        std.mem.copyForwards(Stored, &self.entries, self.entries[drop_front..end]);
        self.count = end - drop_front;
        self.groupTimerFailures();
        for (self.entries[0..self.count]) |*entry| entry.offset -= start_byte;
        if (drop_front != 0) {
            self.reopen_above = null;
            self.at_start = false;
            self.low = if (self.count != 0) self.entries[0].key else null;
        }
        if (drop_back != 0) {
            self.reopen_below = null;
            self.at_end = false;
            self.high = if (self.count != 0) self.through(self.entries[self.count - 1].key) else null;
        }
        var kept: usize = 0;
        for (self.targets[0..self.target_count]) |target| if (self.indexOf(target.point.key) != null) {
            self.targets[kept] = target;
            kept += 1;
        };
        self.target_count = kept;
        if (drop_front != 0 or drop_back != 0) self.spaceReleased();
    }

    pub fn retained(self: *const Window, key: Key) ?struct { index: usize, inserted: u64, offset: usize, length: usize } {
        const index = self.indexOf(key) orelse return null;
        const entry = &self.entries[index];
        if (entry.pieces != 1) return null;
        return .{ .index = index, .inserted = entry.inserted, .offset = entry.offset, .length = entry.length };
    }

    pub fn text(self: *const Window, key: Key) Text {
        const entry = self.entries[self.indexOf(key) orelse unreachable];
        return .{ .method = entry.method, .bytes = self.document.bytes[entry.offset..][0..entry.length], .styles = self.document.styles[entry.offset..][0..entry.length], .tail = entry.tail };
    }

    const Measurement = struct {
        revision: u64,
        layout: viewport.Layout,
        unicode: bool,
        retry_turn: ?u64,
        note: ?Note,
        cell: Size,
        space: [diagram_capacity]DiagramSpace = undefined,
        spaces: usize = 0,
        pictured: std.StaticBitSet(entry_capacity) = .empty,
        available: [entry_capacity]u8 = undefined,

        const Note = struct {
            key: [36]u8,
            tone: @FieldType(Say, "tone"),
            words: [message_note_capacity]u8 = undefined,
            len: usize,

            fn copy(source: MessageNote) Note {
                const words = source.say.words;
                var note: Note = .{ .key = source.key, .tone = source.say.tone, .len = words.len };
                if (words.len <= note.words.len) @memcpy(note.words[0..words.len], words);
                return note;
            }

            fn matches(self: *const Note, source: MessageNote) bool {
                return self.tone == source.say.tone and std.mem.eql(u8, &self.key, &source.key) and
                    self.len <= self.words.len and std.mem.eql(u8, self.words[0..self.len], source.say.words);
            }
        };

        fn previews(images: *const Images, presentation: Presentation) u8 {
            const lookup = presentation.previews() orelse return 0;
            var mask: u8 = 0;
            for (images.slice(), 0..) |image, i| {
                if (lookup.at(lookup.userdata, image.digest) != null) mask |= @as(u8, 1) << @intCast(i);
            }
            return mask;
        }

        fn retryTurn(presentation: Presentation) ?u64 {
            return if (presentation.retry) |retry| retry.turn else null;
        }
    };

    fn measuredFor(self: *const Window, layout: viewport.Layout, presentation: Presentation) bool {
        const previous = if (self.measured) |*m| m else return false;
        if (previous.revision != self.revision or !std.meta.eql(previous.layout, layout)) return false;
        if (self.count != 0 and self.dimensions[0].lines.ptr != self.line_rows[0..].ptr) return false;
        if (previous.unicode != presentation.unicode or previous.retry_turn != Measurement.retryTurn(presentation)) return false;
        if (previous.note) |*note| {
            if (!note.matches(presentation.message_note orelse return false)) return false;
        } else if (presentation.message_note != null) return false;
        if (previous.spaces != presentation.space.len) return false;
        for (previous.space[0..previous.spaces], presentation.space) |old, new| if (!std.meta.eql(old, new)) return false;
        var it = previous.pictured.iterator(.{});
        while (it.next()) |i| {
            if (!std.meta.eql(previous.cell, presentation.cell) or previous.available[i] != Measurement.previews(&self.entries[i].images, presentation)) return false;
        }
        return true;
    }

    pub fn heights(self: *Window, layout: viewport.Layout) []const Feed.Entry {
        return self.heightsWith(layout, .{});
    }

    pub fn bindWidth(self: *Window, method: viewport.Method) void {
        if (self.document.width_method != method) self.document.adoptWidthMethod(method);
    }

    pub fn heightsWith(self: *Window, layout: viewport.Layout, presentation: Presentation) []const Feed.Entry {
        self.bindWidth(layout.method);
        if (self.measuredFor(layout, presentation)) return self.dimensions[0..self.count];
        self.measured = .{
            .revision = self.revision,
            .layout = layout,
            .unicode = presentation.unicode,
            .retry_turn = Measurement.retryTurn(presentation),
            .note = if (presentation.message_note) |note| Measurement.Note.copy(note) else null,
            .cell = presentation.cell,
            .spaces = presentation.space.len,
        };
        @memcpy(self.measured.?.space[0..presentation.space.len], presentation.space);
        var used: usize = 0;
        var pass: Pass = .{};
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.images.count != 0) {
                self.measured.?.pictured.set(i);
                self.measured.?.available[i] = Measurement.previews(&entry.images, presentation);
            }
            const start = used;
            const fold = self.foldIn(&pass, i, layout, presentation);
            var offset = entry.offset;
            while (offset < fold.shown_end) {
                self.line_rows[used] = if (layout.width == 0) 1 else self.lineRows(entry, &fold, layout, offset, presentation);
                used += 1;
                offset = self.document.lineEnd(offset) + 1;
            }
            if (used > start) self.line_rows[used - 1] += fold.gap;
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

    pub fn anchored(self: *Window, anchor: *Feed, layout: viewport.Layout, presentation: Presentation) []const Feed.Entry {
        if (anchor.anchor == .at) if (self.indexOf(anchor.anchor.at.key)) |index| if (self.foldedInto(index)) |head| {
            anchor.anchor = .{ .at = .{ .key = self.entries[head].key } };
        };
        return self.layoutEntriesWith(layout, presentation);
    }

    fn foldedInto(self: *const Window, index: usize) ?usize {
        return switch (self.roleOf(index)) {
            .hidden => |head| head,
            else => null,
        };
    }

    pub fn placeTail(self: *Window, height: u16) u1 {
        const gap: u1 = if (self.count != 0 and self.document.saidAt(self.entries[self.count - 1].offset) != null) 1 else 0;
        self.tail_rows = @as(u32, gap) + height;
        return gap;
    }

    pub fn visibleFrom(self: *const Window, top: ?Point, row: u32, pad: u32, layout: viewport.Layout, presentation: Presentation) Feed.Visible {
        const first = top orelse return .{ .first = self.count };
        if (first.key.order(tail_key) == .eq) return .{ .first = self.count, .row = row, .pad = pad };
        var index = self.indexOf(first.key) orelse return .{ .first = self.count };
        var at = first.offset;
        var anchor_row = row;
        if (self.foldedInto(index)) |head| {
            index = head;
            at = 0;
            anchor_row = 0;
        }
        const entry = self.entries[index];
        const fold = self.foldFor(index, layout, presentation);
        const wanted = entry.offset + @min(at, entry.length -| 1);
        const shown = wanted < fold.shown_end;
        const end = if (shown) wanted else entry.offset;
        var offset = entry.offset;
        var line: u32 = 0;
        while (offset < end) {
            const next = self.document.lineEnd(offset) + 1;
            if (next > end) break;
            offset = next;
            line += 1;
        }
        const gap: u1 = if (self.document.lineEnd(offset) + 1 == fold.shown_end) fold.gap else 0;
        const at_row: u32 = if (shown) anchor_row else 0;
        return .{ .first = index, .line = line, .row = @min(at_row, self.lineRows(entry, &fold, layout, offset, presentation) + gap -| 1), .pad = pad };
    }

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

    fn tileRows(self: *const Window, entry: Stored, offset: usize, width: u16, presentation: Presentation) u16 {
        for (presentation.space) |space| {
            if (self.revision == space.revision and offset == space.last) return space.rows;
        }
        const band = self.document.tileBand(offset, width) orelse return 0;
        return entry.images.arrange(band.text.width, presentation).rows();
    }

    pub fn diagramSpace(self: *const Window, index: usize, start: usize, last: usize, height: usize, layout: viewport.Layout, presentation: Presentation) ?DiagramSpace {
        const entry = self.entries[index];
        const fold = self.foldFor(index, layout, presentation);
        if (last >= fold.shown_end) return null;
        var remaining = height;
        var offset = start;
        while (offset <= last) : (offset = self.document.lineEnd(offset) + 1) {
            const used = self.lineRows(entry, &fold, layout, offset, presentation);
            if (used >= remaining) return null;
            remaining -= used;
        }
        return .{ .revision = self.revision, .last = last, .rows = @intCast(remaining) };
    }

    pub fn contentBand(self: *const Window, index: usize, offset: usize, layout: viewport.Layout, presentation: Presentation) ?viewport.ContentBand {
        const entry = self.entries[index];
        const fold = self.foldFor(index, layout, presentation);
        const leads = fold.leads(entry, offset);
        if (leads and fold.first != null) return null;
        const inset: u16 = if (leads) 0 else fold.inset;
        const width = layout.width -| inset;
        if (width == 0) return null;
        var content = self.document.contentBand(offset, width, self.tileRows(entry, offset, width, presentation));
        content.box.text.x += inset;
        content.box.band.x += inset;
        if (leads) if (fold.prefix) |*prefix| {
            content.top +|= prefix.lineRows(layout, 0);
        };
        var note: NoteLine = .{};
        if (note.init(self, entry, offset, presentation) != null) content.bottom +|= note.document.lineRows(layout, 0);
        return content;
    }

    pub fn lineRows(self: *const Window, entry: Stored, fold: *const Fold, layout: viewport.Layout, offset: usize, presentation: Presentation) u16 {
        var rows: u16 = 0;
        const leads = fold.leads(entry, offset);
        if (leads) {
            if (fold.prefix) |*prefix| rows +|= prefix.lineRows(layout, 0);
            if (fold.first) |*first| return rows +| first.doc.lineRows(layout, 0);
        }
        var inset = layout;
        if (!leads) inset.width -|= fold.inset;
        const source: u16 = @intCast(self.document.lineRowsWithSuffix(inset, offset, self.endingSuffix(entry, offset, presentation), self.tileRows(entry, offset, inset.width, presentation)));
        var note: NoteLine = .{};
        return rows +| source +| if (note.init(self, entry, offset, presentation) != null) note.document.lineRows(layout, 0) else 0;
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

    fn lineStart(self: *const Window, entry: Stored, offset: usize) usize {
        var line = offset;
        while (line > entry.offset and self.document.bytes[line - 1] != '\n') : (line -= 1) {}
        return line;
    }

    pub const MessageSpan = struct { start: usize, end: usize, target: View.Collapsed };

    pub fn errorAt(self: *const Window, point: Point) ?View.ErrorCopy {
        if (point.offset != 0) return null;
        return self.errors.get(point.key);
    }

    pub fn messageAt(self: *const Window, point: Point) ?View.Collapsed {
        return (self.messageSpan(point) orelse return null).target;
    }

    pub fn messageSpan(self: *const Window, point: Point) ?MessageSpan {
        const offset = self.offsetOf(point) orelse return null;
        const entry = self.entries[self.indexOf(point.key).?];
        const end = self.document.lineEnd(offset);
        const line = self.lineStart(entry, offset);
        const mark = self.document.collapsed(line, end).last orelse return null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(point.key) == .eq and entry.offset + target.point.offset == mark)
                return .{ .start = mark, .end = end, .target = target.target };
        }
        return null;
    }

    pub fn said(self: *const Window, key: Key) ?Said {
        const entry = self.entries[self.indexOf(key) orelse return null];
        const kind = self.document.saidAt(entry.offset) orelse if (entry.has_source) viewport.Said.answer else return null;
        var to = entry.shownEnd();
        while (to > entry.offset and self.document.bytes[to - 1] == '\n') to -= 1;
        var time: ?[5]u8 = null;
        switch (kind) {
            .sent => if (self.document.sidenote(entry.offset, self.document.lineEnd(entry.offset))) |note| if (note.len == 5) {
                time = note[0..5].*;
            },
            .answer => if (entry.at != 0) {
                var buffer: [5]u8 = undefined;
                if (View.clock(entry.at, &buffer)) |clock| time = clock[0..5].*;
            },
        }
        return .{ .kind = kind, .tiled = entry.images.mode == .tiled, .copyable = entry.has_source and (self.openMessage(entry) or self.document.collapsed(entry.offset, to).last == null), .time = time };
    }

    fn endingSuffix(self: *const Window, entry: Stored, offset: usize, presentation: Presentation) []const u8 {
        const copy = offset == entry.offset and self.errors.contains(entry.key);
        const retry = if (presentation.retry) |offer| entry.ended_turn == offer.turn and self.document.lineEnd(offset) + 1 == entry.shownEnd() else false;
        if (!copy and !retry) return "";
        const suffix = ending_suffixes.get(.of(presentation.unicode));
        return suffix.text[if (copy) 0 else suffix.copy_end..if (retry) suffix.text.len else suffix.copy_end];
    }

    pub fn positionAt(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout) ?viewport.Position {
        return self.positionAtWith(visible, row, layout, .{});
    }

    pub fn positionAtWith(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout, presentation: Presentation) ?viewport.Position {
        var rows = self.rowsWith(visible, layout, presentation);
        var at: u32 = 0;
        while (rows.next()) |position| : (at += 1) if (at == row) return position;
        return null;
    }

    pub const Pin = struct {
        rows: [2]viewport.Position = undefined,
        count: u2 = 0,
        caret_target: ?Point = null,
    };

    fn pinOf(self: *const Window, visible: Feed.Visible, layout: viewport.Layout, presentation: Presentation) Pin {
        if (visible.pad != 0 or visible.first >= self.count) return .{};
        const entry = self.entries[visible.first];
        const fold = self.foldFor(visible.first, layout, presentation);
        const lead = self.leadLine(entry) orelse return .{};
        const pin = if (self.document.toolHeading(lead)) self.toolPin(visible, &fold, layout, lead) else self.messagePin(visible, lead, layout, presentation);
        return if (pin.count != 0 and self.rowsLeft(visible, &fold, layout, presentation) > pin.count) pin else .{};
    }

    fn leadLine(self: *const Window, entry: Stored) ?usize {
        _ = self;
        if (entry.key.piece == 0) return entry.offset;
        return if (entry.tail.pinned != 0) entry.shownEnd() else null;
    }

    fn toolPin(self: *const Window, visible: Feed.Visible, fold: *const Fold, layout: viewport.Layout, heading: usize) Pin {
        const entry = self.entries[visible.first];
        if (!self.tools.isOpen(entry.key.item())) return .{};
        var label: ?struct { offset: usize, line: ?u32, side: tool_fold.Side } = null;
        const carried = self.document.lineEnd(heading) + 1;
        if (heading != entry.offset and carried < entry.offset + entry.length) {
            if (self.document.partSide(carried)) |side| label = .{ .offset = carried, .line = null, .side = side };
        }
        var offset = entry.offset;
        var line: u32 = 0;
        while (line <= visible.line and offset < fold.shown_end) : (line += 1) {
            if (self.document.partSide(offset)) |side| {
                if (label == null or label.?.side != side) label = .{ .offset = offset, .line = line, .side = side };
            }
            offset = self.document.lineEnd(offset) + 1;
        }
        const part = label orelse return .{};
        if (part.line == visible.line) return .{};
        const heading_row: u16 = if (heading != entry.offset) 0 else if (fold.prefix) |*prefix| prefix.lineRows(layout, 0) else 0;
        return .{
            .rows = .{ .{ .offset = heading, .row = heading_row }, .{ .offset = part.offset, .row = 0 } },
            .count = 2,
        };
    }

    fn messagePin(self: *const Window, visible: Feed.Visible, lead: usize, layout: viewport.Layout, presentation: Presentation) Pin {
        const entry = self.entries[visible.first];
        if (!self.openMessage(entry)) return .{};
        const text_row = self.document.textRow(lead, self.tileRows(entry, lead, layout.width, presentation));
        if (lead == entry.offset and visible.line == 0 and visible.row <= text_row) return .{};
        var mark: Point = .{ .key = entry.key, .offset = lead - entry.offset };
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(entry.key) == .eq and target.target.part == null) mark = target.point;
        }
        return .{ .rows = .{ .{ .offset = lead, .row = text_row }, undefined }, .count = 1, .caret_target = mark };
    }

    fn openMessage(self: *const Window, entry: Stored) bool {
        return self.tools.isOpen(entry.key.item()) and self.document.saidAt(entry.offset) == .sent;
    }

    fn rowsLeft(self: *const Window, visible: Feed.Visible, fold: *const Fold, layout: viewport.Layout, presentation: Presentation) u32 {
        const entry = self.entries[visible.first];
        var left: u32 = 0;
        var offset = entry.offset;
        var line: u32 = 0;
        while (offset < fold.shown_end) : (line += 1) {
            if (line >= visible.line) left += self.lineRows(entry, fold, layout, offset, presentation) - if (line == visible.line) visible.row else 0;
            offset = self.document.lineEnd(offset) + 1;
        }
        return left;
    }

    pub fn rowsWith(self: *const Window, visible: Feed.Visible, layout: viewport.Layout, presentation: Presentation) Rows {
        var rows: Rows = .{ .window = self, .layout = layout, .presentation = presentation, .pad = visible.pad, .index = @min(visible.first, self.count), .row = visible.row, .pin = self.pinOf(visible, layout, presentation) };
        if (rows.index == self.count) return rows;
        rows.fold = self.foldIn(&rows.pass, rows.index, layout, presentation);
        rows.fold_index = rows.index;
        rows.offset = self.entries[rows.index].offset;
        var line: u32 = 0;
        while (line < visible.line and rows.offset < rows.fold.shown_end) : (line += 1) rows.offset = self.document.lineEnd(rows.offset) + 1;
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
        fold: Fold = .{ .shown_end = 0 },
        fold_index: ?usize = null,
        pass: Pass = .{},
        pin: Pin = .{},
        pinned: u2 = 0,

        pub fn codeAt(self: *const Rows, position: viewport.Position) ?struct { target: CodeTarget, text: viewport.Span } {
            const entry = self.window.entries[self.index];
            if (!entry.has_source) return null;
            const header = self.window.document.codeHeader(position.offset) orelse return null;
            const line = header.line orelse return null;
            const content = self.window.contentBand(self.index, position.offset, self.layout, self.presentation) orelse return null;
            if (position.row != content.top) return null;
            return .{ .target = .{ .key = entry.key, .line = line }, .text = content.box.text };
        }

        pub fn recordPin(self: *const Rows, pinned: *PinnedText, y: usize, position: viewport.Position, cells: []const vaxis.Cell) void {
            if (self.pin.count == 0 or y > self.pin.count) return;
            const entry = self.window.entries[self.index];
            const row: selecting.RowFor(Document) = .{ .document = &self.window.document, .cells = cells, .line = .{ .offset = position.offset } };
            const start = row.spot(0).start - entry.offset;
            if (y == self.pin.count) {
                pinned.body = @intCast(start);
                return;
            }
            pinned.key = entry.key;
            pinned.inserted = entry.inserted;
            pinned.shown_end = entry.shownEnd() - entry.offset;
            pinned.lines[y] = .{ .from = start, .to = row.spot(self.layout.width).end - entry.offset };
            pinned.count += 1;
        }

        pub fn next(self: *Rows) ?Row {
            const below = self.walk() orelse return null;
            if (self.pinned == self.pin.count) return below;
            self.pinned += 1;
            return self.pin.rows[self.pinned - 1];
        }

        fn walk(self: *Rows) ?Row {
            if (self.pad != 0) {
                self.pad -= 1;
                return @as(Row, null);
            }
            const window = self.window;
            while (self.index < window.count) {
                if (self.fold_index != self.index) {
                    self.fold = window.foldIn(&self.pass, self.index, self.layout, self.presentation);
                    self.fold_index = self.index;
                }
                const entry = window.entries[self.index];
                if (self.offset < self.fold.shown_end) {
                    const used = self.used orelse window.lineRows(entry, &self.fold, self.layout, self.offset, self.presentation);
                    const row = self.row;
                    if (row < used) {
                        self.used = used;
                        self.row += 1;
                        return .{ .offset = self.offset, .row = @intCast(row) };
                    }
                    self.offset = window.document.lineEnd(self.offset) + 1;
                    self.row = 0;
                    self.used = null;
                    if (self.offset == self.fold.shown_end and self.fold.gap != 0) return @as(Row, null);
                } else {
                    self.index += 1;
                    if (self.index < window.count) self.offset = window.entries[self.index].offset;
                }
            }
            return null;
        }
    };

    pub fn draw(self: *const Window, visible: Feed.Visible, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, arena: ?std.mem.Allocator) void {
        self.drawWith(visible, window, colour, plain, colours, .{}, arena) catch unreachable;
    }

    pub fn drawWith(self: *const Window, visible: Feed.Visible, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !void {
        _ = try self.drawWithPin(visible, window, colour, plain, colours, presentation, arena, null);
    }

    pub const Projection = struct {
        grid: viewport.Grid.Projection,
        message_note: ?struct { text: []const u8, first: u16, end: u16 } = null,
    };

    pub fn drawWithPin(self: *const Window, visible: Feed.Visible, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator, projection: ?*Projection) !?u16 {
        window.fill(.{ .style = plain });
        if (window.width == 0 or window.height == 0 or visible.first >= self.count) return null;
        std.debug.assert(self.document.width_method == window.screen.width_method);
        const layout: viewport.Layout = .{ .width = window.width, .method = window.screen.width_method };
        try self.drawRows(visible, window, layout, colour, plain, colours, presentation, arena, projection);
        const pin = self.pinOf(visible, layout, presentation);
        if (projection) |map| map.grid.hide(window, pin.count);
        return self.drawPin(pin, window, colour, plain, colours, presentation, arena);
    }

    fn drawRows(self: *const Window, visible: Feed.Visible, window: vaxis.Window, layout: viewport.Layout, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator, projection: ?*Projection) !void {
        var row: i32 = @intCast(visible.pad);
        var pass: Pass = .{};
        for (self.entries[visible.first..self.count], visible.first..) |entry, i| {
            const fold = self.foldIn(&pass, i, layout, presentation);
            var offset = entry.offset;
            var line: u32 = 0;
            while (offset < fold.shown_end) : (line += 1) {
                const next = self.document.lineEnd(offset) + 1;
                if (i != visible.first or line >= visible.line) {
                    const skip = if (i == visible.first and line == visible.line) visible.row else 0;
                    if (row >= window.height) return;
                    const top: i17 = @intCast(row - @as(i32, @intCast(skip)));
                    const height = try self.drawLine(window, entry, &fold, offset, top, colour, plain, colours, presentation, arena, projection);
                    row += @as(i32, height) - @as(i32, @intCast(skip));
                    if (next == fold.shown_end) row += @as(i32, fold.gap);
                }
                offset = next;
            }
        }
    }

    fn drawPin(self: *const Window, pin: Pin, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !?u16 {
        for (pin.rows[0..pin.count], 0..) |at, row| {
            if (row >= window.height) return null;
            const line = window.child(.{ .y_off = @intCast(row), .height = 1 });
            line.fill(.{ .style = plain });
            const point = self.pointAt(at.offset) orelse return null;
            const index = self.indexOf(point.key).?;
            const fold = self.foldFor(index, .{ .width = window.width, .method = window.screen.width_method }, presentation);
            _ = try self.drawLine(line, self.entries[index], &fold, at.offset, -@as(i17, @intCast(at.row)), colour, plain, colours, presentation, arena, null);
            if (pin.caret_target == null) continue;
            for (0..line.width) |col| {
                const cell = line.readCell(@intCast(col), 0) orelse break;
                if (std.meta.eql(cell.style.bg, plain.bg) and cell.style.reverse == plain.reverse) continue;
                if (cell.char.grapheme.len != 0 and !std.mem.eql(u8, cell.char.grapheme, " ")) break;
                var style = cell.style;
                if (colour) style.fg = colours.quiet;
                line.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = if (presentation.unicode) "▾" else "v", .width = 1 }, .style = style });
                return @intCast(col);
            }
        }
        return null;
    }

    pub fn fitDisplayCells(self: *const Window, screen: vaxis.Screen) void {
        self.document.fitDisplayCells(screen.buf, screen.width -| marker_cells);
    }

    pub const PinnedText = struct {
        key: Key = undefined,
        inserted: u64 = undefined,
        shown_end: usize = undefined,
        lines: Lines = undefined,
        count: u2 = 0,
        body: ?usize = null,

        pub fn carried(self: *const PinnedText, row: usize) bool {
            return row < self.count and self.lines[row].from >= self.shown_end;
        }

        pub fn at(self: PinnedText, row: usize) ?PinnedText {
            return if (row < self.count) self else null;
        }
    };

    const ProjectedPin = struct {
        base: usize,
        body: ?usize,
        lines: Lines = @splat(no_text),
        count: u2,

        fn index(self: *const ProjectedPin, hit: TextSpot) ?usize {
            for (self.lines[0..self.count], 0..) |span, i| {
                if (hit.start >= span.from and hit.end <= span.to) return i;
            }
            return null;
        }

        fn clip(self: *const ProjectedPin, start: ?TextSpot, end: ?TextSpot) Lines {
            const first = if (start) |hit| self.index(hit).? else 0;
            const last = if (end) |hit| self.index(hit).? else self.count - 1;
            var result: Lines = @splat(no_text);
            for (first..last + 1) |i| result[i] = self.lines[i];
            if (start) |hit| result[first].from = hit.start;
            if (end) |hit| result[last].to = hit.end;
            return result;
        }

        fn within(self: *const ProjectedPin, anchor: TextSpot, head: TextSpot) ?Lines {
            const a = self.index(anchor) orelse return null;
            const b = self.index(head) orelse return null;
            if (a == b) {
                var result: Lines = @splat(no_text);
                result[a] = .of(anchor, head);
                return result;
            }
            return if (a < b) self.clip(anchor, head) else self.clip(head, anchor);
        }
    };

    pub fn insertedBetween(self: *const Window, anchor: Key, head: Key, since: u64) bool {
        const frame_age = self.revision -% since;
        if (frame_age == 0) return false;
        const first, const last = if (anchor.order(head) == .gt) .{ head, anchor } else .{ anchor, head };
        for (self.entries[0..self.count]) |entry| {
            const age = self.revision -% entry.inserted;
            if (age > frame_age) continue;
            if (entry.key.order(first) != .lt and entry.key.order(last) != .gt) return true;
        }
        return false;
    }

    pub fn extractSelection(self: *const Window, gpa: std.mem.Allocator, selected: selecting.Selection, layout: viewport.Layout, presentation: Presentation, format: selecting.Format) !selecting.Copy {
        var storage: [entry_capacity]TextRange = undefined;
        const gaps = if (selected.body == .text) self.selectionGaps(selected.body.text, layout, presentation, &storage) else &.{};
        return selecting.extract(gpa, &self.document, selected, format, gaps);
    }

    fn projectPin(self: *const Window, pinned: PinnedText, hit: TextSpot) ?ProjectedPin {
        const index = self.indexOf(pinned.key) orelse return null;
        const entry = self.entries[index];
        if (entry.inserted != pinned.inserted or !self.tools.isOpen(entry.key.item()) or self.foldedInto(index) != null) return null;
        var pin: ProjectedPin = .{ .base = entry.offset, .count = pinned.count, .body = if (pinned.body) |from| entry.offset + from else null };
        for (pinned.lines[0..pinned.count], 0..) |span, i| pin.lines[i] = .{ .from = entry.offset + span.from, .to = entry.offset + span.to };
        return if (pin.index(hit) != null) pin else null;
    }

    const Endpoint = struct {
        hit: TextSpot,
        pin: ?ProjectedPin,

        fn order(self: Endpoint) u64 {
            return if (self.pin) |pin| pin.body orelse pin.base else self.hit.start;
        }
    };

    pub fn selection(self: *const Window, anchor_pin: ?PinnedText, anchor: TextSpot, head_pin: ?PinnedText, head: TextSpot) ?selecting.Selection {
        if (anchor_pin == null and head_pin == null) return selecting.selection(&self.document, anchor, head);
        if (!selecting.valid(&self.document, anchor) or !selecting.valid(&self.document, head)) return null;
        const a: Endpoint = .{ .hit = anchor, .pin = if (anchor_pin) |pin| self.projectPin(pin, anchor) orelse return null else null };
        const b: Endpoint = .{ .hit = head, .pin = if (head_pin) |pin| self.projectPin(pin, head) orelse return null else null };
        for ([_]?ProjectedPin{ a.pin, b.pin }) |maybe| {
            const pin = maybe orelse continue;
            if (pin.within(anchor, head)) |lines| return .{ .before = lines };
        }
        const forward = a.order() < b.order() or (a.order() == b.order() and a.pin != null);
        const first = if (forward) a else b;
        const last = if (forward) b else a;
        var before: Lines = @splat(no_text);
        var after: Lines = @splat(no_text);
        var from = first.hit.start;
        var to = last.hit.end;
        if (first.pin) |pin| {
            before = pin.clip(first.hit, null);
            from = pin.body orelse return null;
        }
        if (last.pin) |pin| {
            after = pin.clip(null, last.hit);
            to = if (from < pin.base) pin.base else pin.body orelse return null;
        }
        return .ordered(&self.document, before, .{ .from = from, .to = @max(from, to) }, after);
    }

    fn selectionGaps(self: *const Window, range: TextRange, layout: viewport.Layout, presentation: Presentation, storage: *[entry_capacity]TextRange) []const TextRange {
        var count: usize = 0;
        var pass: Pass = .{};
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.offset >= range.to) break;
            const end = entry.offset + entry.length;
            if (end <= range.from) continue;
            const fold = self.foldIn(&pass, i, layout, presentation);
            const start = fold.sourceEnd(entry);
            if (start >= range.to or start == end) continue;
            if (count != 0 and storage[count - 1].to == start) {
                storage[count - 1].to = end;
            } else {
                storage[count] = .{ .from = start, .to = end };
                count += 1;
            }
        }
        return storage[0..count];
    }

    pub fn selectionLine(self: *const Window, layout: viewport.Layout, position: viewport.Position, presentation: Presentation) viewport.SelectionLine {
        if (!self.document.tiled(position.offset)) {
            var line = self.document.selectionLine(layout, position);
            if (line.blank) if (self.pointAt(position.offset)) |point| {
                if (self.stepsAt(point.key) == .collapsed) line.blank = false;
            };
            return line;
        }
        const point = self.pointAt(position.offset) orelse return .{ .offset = position.offset };
        const entry = self.entries[self.indexOf(point.key).?];
        var inset = layout;
        inset.width -|= self.lineInset(position.offset, layout, presentation);
        return self.document.selectionLineWithTiles(inset, position, self.tileRows(entry, position.offset, inset.width, presentation));
    }

    pub fn paintRow(self: *const Window, cells: []vaxis.Cell, position: viewport.Position, presentation: Presentation, arena: std.mem.Allocator) !void {
        @memset(cells, .{});
        if (cells.len == 0) return;
        const point = self.pointAt(position.offset) orelse return;
        const index = self.indexOf(point.key).?;
        var screen: vaxis.Screen = .{ .width = @intCast(cells.len), .height = 1, .width_method = self.document.width_method, .buf = cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = 1, .screen = &screen };
        const fold = self.foldFor(index, .{ .width = screen.width, .method = screen.width_method }, presentation);
        _ = try self.drawLine(window, self.entries[index], &fold, position.offset, -@as(i17, @intCast(position.row)), false, .{}, .{}, presentation, arena, null);
    }

    fn drawLine(self: *const Window, window: vaxis.Window, entry: Stored, fold: *const Fold, offset: usize, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator, projection: ?*Projection) !u16 {
        var height: u16 = 0;
        const leads = fold.leads(entry, offset);
        if (leads) {
            if (fold.prefix) |prefix| height += (try self.printHeld(FoldDoc, prefix, null, window, top, colour, plain, colours, arena)).rows;
            if (fold.first) |first| return height +| (try self.printHeld(FoldDoc, first.doc, first.copied, window, top + height, colour, plain, colours, arena)).rows;
        }
        if (leads or fold.inset == 0) return height +| try self.printOwn(window, entry, offset, top + height, colour, plain, colours, presentation, arena, projection);
        const rows = try self.printOwn(window.child(.{ .x_off = fold.inset }), entry, offset, top, colour, plain, colours, presentation, arena, projection);
        insetGround(window, top, rows, fold.inset);
        return rows;
    }

    fn stepInset(step: ?FoldLine) u16 {
        return if (step == null) 0 else marker_cells;
    }

    pub fn lineInset(self: *const Window, offset: usize, layout: viewport.Layout, presentation: Presentation) u16 {
        const point = self.pointAt(offset) orelse return 0;
        const index = self.indexOf(point.key).?;
        const fold = self.foldFor(index, layout, presentation);
        return if (fold.leads(self.entries[index], offset)) 0 else fold.inset;
    }

    fn insetGround(window: vaxis.Window, top: i17, rows: u16, inset: u16) void {
        var row: i32 = @max(top, 0);
        while (row < @min(@as(i32, top) + rows, window.height)) : (row += 1) {
            const cell = window.readCell(inset, @intCast(row)) orelse continue;
            const ground: vaxis.Style = .{ .bg = cell.style.bg, .reverse = cell.style.reverse };
            for (0..inset) |col| window.writeCell(@intCast(col), @intCast(row), .{ .style = ground });
        }
    }

    fn printHeld(self: *const Window, comptime Doc: type, doc: Doc, copied: ?Copied, window: vaxis.Window, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, arena: ?std.mem.Allocator) !struct { rows: u16, text: []const u8 } {
        const held = try arena.?.create(Doc);
        held.* = doc;
        const rows = held.printLineWithSuffix(window, top, 0, true, colour, plain, colours, "", 0, null, Copied.disclosureOf(copied) == .open);
        if (copied != null or std.mem.indexOfScalar(u8, held.text(), '\t') != null) self.adopt(window, top, rows, held, copied);
        return .{ .rows = rows, .text = held.text() };
    }

    fn adopt(self: *const Window, window: vaxis.Window, top: i17, rows: u16, held: anytype, copied: ?Copied) void {
        const source_bytes = self.document.text();
        var row: i32 = @max(top, 0);
        while (row < @min(@as(i32, top) + rows, window.height)) : (row += 1) for (0..window.width) |col| {
            var cell = window.readCell(@intCast(col), @intCast(row)) orelse continue;
            const at = held.cellOffset(cell) orelse continue;
            if (Copied.sourceAt(copied, at)) |source| {
                if (source_bytes[source] == '\t') {
                    cell.char = .tab(source_bytes[source..][0..1], source_bytes);
                } else cell.char.grapheme = source_bytes[source..][0..cell.char.grapheme.len];
            } else if (Copied.suffixAt(copied, at)) |suffix| {
                cell.char.grapheme = suffix[0..cell.char.grapheme.len];
            } else if (held.bytes[at] == '\t') {
                cell.char = .{};
            } else continue;
            window.writeCell(@intCast(col), @intCast(row), cell);
        };
    }

    fn printOwn(self: *const Window, window: vaxis.Window, entry: Stored, offset: usize, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator, projection: ?*Projection) !u16 {
        const line = self.activityHeading(entry, offset, presentation);
        const height: u16 = @intCast(line.source.printLineWithSuffix(window, top, line.offset, true, colour, plain, colours, line.suffix, self.tileRows(entry, offset, window.width, presentation), if (projection) |map| &map.grid else null, line.disclosure == .open));
        var note: NoteLine = .{};
        const kind = note.init(self, entry, offset, presentation) orelse return height;
        const start = top + height;
        const printed = try self.printHeld(@TypeOf(note.document), note.document, null, window, start, colour, plain, colours, arena);
        if (kind == .message) if (projection) |map| {
            const end = @as(i32, start) + printed.rows;
            if (start < window.height and end > 0) map.message_note = .{
                .text = std.mem.trimEnd(u8, printed.text, "\n"),
                .first = @intCast(@max(0, start)),
                .end = @intCast(@min(window.height, end)),
            };
        };
        return height + printed.rows;
    }

    pub fn gapAfter(self: *const Window, index: usize) u1 {
        return gapFor(self, index, self.roleOf(index));
    }

    fn gapFor(self: *const Window, index: usize, role: Role) u1 {
        return switch (role) {
            .plain => self.gapPlain(index),
            .first => |head| if (head.open) 0 else self.gapPlain(head.group.last),
            .member => |member| if (member.last) self.gapPlain(index) else 0,
            .piece => |piece| if (piece.last or !piece.in_run) self.gapPlain(index) else 0,
            .hidden => 0,
        };
    }

    fn gapPlain(self: *const Window, index: usize) u1 {
        const next = index + 1;
        if (next == self.count or self.entries[next].key.item().order(self.entries[index].key.item()) == .eq) return 0;
        return @intFromBool(View.gap(self.entries[index].tight, self.entries[next].tight, self.document.toolRow(self.entries[index].offset) and self.document.toolRow(self.entries[next].offset)));
    }

    fn foldRows(self: *const Window) tool_fold.Rows {
        return .{ .context = self, .count = self.count, .rowFn = foldRowAt };
    }

    fn foldRowAt(context: *const anyopaque, index: usize) tool_fold.Row {
        const window: *const Window = @ptrCast(@alignCast(context));
        const entry = window.entries[index];
        const steps = window.stepsAt(entry.key);
        return .{
            .length = if (entry.key.piece == 0) entry.length else 0,
            .at = entry.at,
            .joins_group = entry.joins_group and steps == .ordinary,
        };
    }

    const ItemRows = struct {
        window: *const Window,
        item: usize,

        fn rows(self: *const ItemRows) tool_fold.Rows {
            return .{ .context = self, .count = self.window.count, .rowFn = rowAt };
        }

        fn rowAt(context: *const anyopaque, index: usize) tool_fold.Row {
            const self: *const ItemRows = @ptrCast(@alignCast(context));
            const entry = self.window.entries[index];
            if (index != self.item) return foldRowAt(self.window, index);
            return .{ .length = entry.length, .at = entry.at, .joins_group = entry.joins_group };
        }
    };

    const Pass = struct {
        runs: tool_fold.Runs = .{},
        item: ?ItemGroup = null,
    };

    const ItemGroup = struct { head: usize, group: ?tool_fold.Group };

    fn itemGroup(self: *const Window, pass: *Pass, index: usize) ItemGroup {
        const key = self.entries[index].key;
        if (pass.item) |known| if (self.entries[known.head].key.item().order(key.item()) == .eq) return known;
        const head = self.firstOfItem(key).?;
        const as_item: ItemRows = .{ .window = self, .item = head };
        const group = if (!self.entries[head].joins_group)
            null
        else if (std.meta.eql(as_item.rows().row(head), self.foldRows().row(head)))
            pass.runs.groupAround(self.foldRows(), head)
        else
            tool_fold.groupAround(as_item.rows(), head);
        pass.item = .{ .head = head, .group = group };
        return pass.item.?;
    }

    fn pieceRole(self: *const Window, pass: *Pass, index: usize) Role {
        const of_item = self.itemGroup(pass, index);
        const group = of_item.group orelse return .{ .piece = .{ .in_run = false, .last = true } };
        if (!self.groupOpen(self.entries[group.first].key)) return .{ .hidden = group.first };
        return .{ .piece = .{ .in_run = true, .last = group.last == of_item.head } };
    }

    fn roleOf(self: *const Window, index: usize) Role {
        var pass: Pass = .{};
        return self.roleIn(&pass, index);
    }

    fn roleIn(self: *const Window, pass: *Pass, index: usize) Role {
        const entry = self.entries[index];
        const steps = self.stepsAt(entry.key);
        if (steps == .member or steps == .collapsed) {
            const range = if (steps == .member) steps.member else steps.collapsed;
            const last = entry.key.item().order(.from(range.last)) == .eq;
            if (entry.key.piece != 0) return .{ .piece = .{ .in_run = true, .last = last } };
            if (entry.key.order(.from(range.first)) != .eq) return .{ .member = .{ .last = last } };
            const base = if (index == 0) range.first_at else self.entries[index - 1].at;
            return .{ .first = .{ .open = steps == .member, .group = .{ .first = index, .last = index, .count = range.count, .seconds = range.last_at -| base } } };
        }
        if (entry.key.piece != 0) return self.pieceRole(pass, index);
        if (!entry.joins_group) return .plain;
        const group = pass.runs.groupAround(self.foldRows(), index) orelse return .plain;
        const open = self.groupOpen(self.entries[group.first].key);
        if (index == group.first) return .{ .first = .{ .group = group, .open = open } };
        if (!open) return .{ .hidden = group.first };
        return .{ .member = .{ .last = index == group.last } };
    }

    fn foldFor(self: *const Window, index: usize, layout: viewport.Layout, presentation: Presentation) Fold {
        var pass: Pass = .{};
        return self.foldIn(&pass, index, layout, presentation);
    }

    fn foldIn(self: *const Window, pass: *Pass, index: usize, layout: viewport.Layout, presentation: Presentation) Fold {
        const entry = self.entries[index];
        const role = self.roleIn(pass, index);
        const gap = gapFor(self, index, role);
        const end = entry.shownEnd();
        return switch (role) {
            .plain => .{ .shown_end = end, .gap = gap },
            .hidden => .{ .shown_end = entry.offset },
            .piece => |piece| piece: {
                const head = end;
                const step = if (piece.in_run and entry.tail.pinned != 0 and self.document.toolHeading(head)) self.activityHeading(entry, head, presentation).grouped(layout, presentation, null) else null;
                break :piece .{ .shown_end = end, .gap = gap, .inset = if (piece.in_run) marker_cells else 0, .first = step, .lead = if (step != null) head else null };
            },
            .member => member: {
                const step = self.stepDoc(index, layout, presentation);
                break :member .{ .shown_end = end, .gap = gap, .first = step, .inset = stepInset(step) };
            },
            .first => |head| if (head.open) open: {
                const step = self.stepDoc(index, layout, presentation);
                break :open .{
                    .shown_end = end,
                    .gap = gap,
                    .prefix = self.headerDoc(layout, presentation, head.group, true),
                    .first = step,
                    .inset = stepInset(step),
                };
            } else .{
                .shown_end = @min(self.document.lineEnd(entry.offset) + 1, end),
                .gap = gap,
                .first = .{ .doc = self.headerDoc(layout, presentation, head.group, false) },
            },
        };
    }

    fn headerDoc(self: *const Window, layout: viewport.Layout, presentation: Presentation, group: tool_fold.Group, open: bool) FoldDoc {
        const timed = self.buildHeader(presentation, group, open, true);
        if (timed.lineRows(layout, 0) == 1) return timed;
        return self.buildHeader(presentation, group, open, false);
    }

    fn buildHeader(self: *const Window, presentation: Presentation, group: tool_fold.Group, open: bool, timed: bool) FoldDoc {
        var doc = foldDoc(&self.document);
        var seconds: [duration_text.max_one_bytes]u8 = undefined;
        const glyph: []const u8 = if (presentation.unicode) (if (open) "▾" else "✓") else (if (open) "v" else "+");
        appendFmt(&doc, "\x1b[90m{s} {d} steps", .{ glyph, group.count });
        if (timed) appendFmt(&doc, "{s}{s}", .{ glyphs.of(presentation.unicode).separator, duration_text.one(&seconds, group.seconds) });
        doc.append("\x1b[0m\n") catch unreachable;
        doc.prepare() catch unreachable;
        return doc;
    }

    fn disclosure(self: *const Window, entry: Stored, offset: usize) Disclosure {
        if (!self.document.toolHeading(offset)) return .none;
        if (self.leadLine(entry) == offset and self.tools.isOpen(entry.key.item())) return .open;
        return if (self.document.toolIsOpen(offset)) .open else .closed;
    }

    fn activityHeading(self: *const Window, entry: Stored, offset: usize, presentation: Presentation) ActivityHeading {
        return .{ .source = &self.document, .offset = offset, .disclosure = self.disclosure(entry, offset), .suffix = self.endingSuffix(entry, offset, presentation) };
    }

    fn stepDoc(self: *const Window, index: usize, layout: viewport.Layout, presentation: Presentation) ?FoldLine {
        const entry = self.entries[index];
        const heading = self.activityHeading(entry, entry.offset, presentation);
        return heading.grouped(layout, presentation, tool_fold.stepSeconds(self.foldRows(), index));
    }

    pub fn toolOpenAt(self: *const Window, position: viewport.Position, layout: viewport.Layout, presentation: Presentation) bool {
        const point = self.pointAt(position.offset) orelse return false;
        const index = self.indexOf(point.key).?;
        if (position.offset == self.entries[index].offset) {
            const fold = self.foldFor(index, layout, presentation);
            var rows: u16 = 0;
            if (fold.prefix) |*prefix| rows = prefix.lineRows(layout, 0);
            if (position.row < rows) return false;
            if (fold.first) |*first| return Copied.disclosureOf(first.copied) == .open;
        }
        return self.disclosure(self.entries[index], position.offset) == .open;
    }

    pub fn foldAt(self: *const Window, position: viewport.Position, presentation: Presentation, layout: viewport.Layout) ?FoldHit {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.offset != position.offset) continue;
            const fold = self.foldFor(i, layout, presentation);
            const expandable = if (fold.first) |*line| Copied.disclosureOf(line.copied) != .none else false;
            switch (self.roleOf(i)) {
                .first => |head| {
                    if (!head.open) return .{ .group = self.entries[head.group.first].key };
                    if (fold.prefix) |*prefix| {
                        if (@as(u32, position.row) < prefix.lineRows(layout, 0)) return .{ .group = self.entries[head.group.first].key };
                    }
                    return if (expandable) .{ .step = entry.key } else null;
                },
                .member => return if (expandable) .{ .step = entry.key } else null,
                .plain, .hidden, .piece => return null,
            }
        }
        return null;
    }

    pub fn openGroupContaining(self: *Window, key: Key) !void {
        const index = self.indexOf(key) orelse return;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return;
        const head = self.entries[group.first].key;
        if (!self.groupOpen(head)) try self.toggleGroup(head);
        for (self.entries[group.first .. group.last + 1]) |entry| {
            if (entry.key.order(head) != .eq and self.groupOpen(entry.key)) try self.toggleGroup(entry.key);
        }
    }

    pub fn openGroupAt(self: *const Window, anchor: Feed.Anchor) ?Key {
        const key = switch (anchor) {
            .end => return null,
            .at => |at| at.key,
        };
        const index = self.indexOf(key) orelse return null;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return null;
        return if (self.groupOpen(self.entries[group.first].key)) key else null;
    }

    pub fn closedGroupAround(self: *const Window, key: Key) ?Key {
        if (self.stepsAt(key) == .collapsed) return key;
        const index = self.indexOf(key) orelse return null;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return null;
        const head = self.entries[group.first].key;
        return if (self.groupOpen(head)) null else head;
    }

    pub fn toggleGroup(self: *Window, key: Key) !void {
        try self.tools.toggleGroup(key);
        self.revision +%= 1;
    }

    pub fn groupOpen(self: *const Window, key: Key) bool {
        return switch (self.stepsAt(key)) {
            .member => true,
            .collapsed, .single => false,
            .ordinary => self.tools.groupOpen(key),
        };
    }

    fn appendFmt(doc: *FoldDoc, comptime fmt: []const u8, args: anytype) void {
        var buf: [96]u8 = undefined;
        doc.append(std.fmt.bufPrint(&buf, fmt, args) catch unreachable) catch unreachable;
    }

    pub const ItemStep = enum { newest, previous, next };

    fn item(self: *const Window, from: ?Key, step: ItemStep) ?Key {
        const start: ?usize = if (step == .newest) null else if (from) |key| self.indexOf(key) else null;
        var index: usize = start orelse self.count;
        var pass: Pass = .{};
        if (start == null or step == .previous) {
            while (index > 0) {
                index -= 1;
                if (self.isItem(&pass, index)) return self.entries[index].key;
            }
            return null;
        }
        while (index + 1 < self.count) {
            index += 1;
            if (self.isItem(&pass, index)) return self.entries[index].key;
        }
        return null;
    }

    pub const Spot = @import("message_reveal.zig").Reveal(Key, tool_fold.Side).Spot;

    pub fn separateCopy(self: *const Window, key: Key) bool {
        const entry = self.entries[self.indexOf(key) orelse return false];
        return entry.ended_turn == null and self.errors.contains(key);
    }

    fn entrySpot(self: *const Window, key: Key) Spot {
        return .{ .key = key, .group = self.roleOf(self.indexOf(key).?) == .first };
    }

    pub fn spot(self: *const Window, from: ?Spot, step: ItemStep) ?Spot {
        const here = if (step == .newest) null else from;
        const at = here orelse return self.entrySpot(self.item(null, step) orelse return null);
        const index = self.indexOf(at.key) orelse return self.entrySpot(self.item(null, .newest) orelse return null);
        const role = self.roleOf(index);
        const heading = role == .first and (at.group or !role.first.open);
        const part = if (at.part) |side| if (!heading and self.partLine(at.key, side) != null) side else null else null;
        switch (step) {
            .newest => unreachable,
            .next => {
                if (heading) {
                    if (role.first.open) return .{ .key = at.key };
                    return self.entrySpot(self.item(at.key, .next) orelse return null);
                }
                if (part == null and !at.copy and self.separateCopy(at.key)) return .{ .key = at.key, .copy = true };
                for (std.enums.values(tool_fold.Side)) |side| {
                    if (part != null and @backingInt(side) <= @backingInt(part.?)) continue;
                    if (self.partLine(at.key, side) != null) return .{ .key = at.key, .part = side };
                }
                return self.entrySpot(self.item(at.key, .next) orelse return null);
            },
            .previous => {
                if (at.copy) return .{ .key = at.key };
                if (part) |current| {
                    if (current == .output and self.partLine(at.key, .input) != null) return .{ .key = at.key, .part = .input };
                    return .{ .key = at.key, .copy = self.separateCopy(at.key) };
                }
                if (role == .first and !heading) return .{ .key = at.key, .group = true };
                const before = self.item(at.key, .previous) orelse return null;
                if (self.closedGroupAround(before) != null) return .{ .key = before, .group = true };
                for ([_]tool_fold.Side{ .output, .input }) |side| if (self.partLine(before, side) != null) return .{ .key = before, .part = side };
                return .{ .key = before, .copy = self.separateCopy(before) };
            },
        }
    }

    pub fn partLine(self: *const Window, key: Key, side: tool_fold.Side) ?PartLine {
        const entry = self.entries[self.indexOf(key) orelse return null];
        var first: ?usize = null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(key) != .eq or target.target.part != side) continue;
            if (entry.offset + target.point.offset >= entry.shownEnd()) continue;
            first = @min(first orelse target.point.offset, target.point.offset);
        }
        var line = entry.offset + (first orelse return null);
        while (line > entry.offset and self.document.bytes[line - 1] != '\n') : (line -= 1) {}
        return .{ .offset = line, .index = @intCast(std.mem.count(u8, self.document.bytes[entry.offset..line], "\n")) };
    }

    pub const PartLine = struct { offset: usize, index: u32 };

    fn isItem(self: *const Window, pass: *Pass, index: usize) bool {
        return switch (self.roleIn(pass, index)) {
            .plain, .first, .member => true,
            .hidden, .piece => false,
        };
    }

    pub const Act = union(enum) { group: Key, tool: Key, message: View.Collapsed, session: [6]u8 };

    const ItemAction = struct { act: Act, open: bool };

    pub fn itemAct(self: *const Window, key: Key) ?ItemAction {
        return self.spotAct(.{ .key = key, .group = true });
    }

    pub fn spotAct(self: *const Window, at: Spot) ?ItemAction {
        const key = at.key;
        const index = self.indexOf(key) orelse return null;
        const entry = self.entries[index];
        switch (self.roleOf(index)) {
            .first => |head| if (at.group or !head.open) return .{ .act = .{ .group = key }, .open = head.open },
            .hidden, .piece => return null,
            .plain, .member => {},
        }
        if (self.document.toolHeading(entry.offset) or self.tools.isOpen(key)) return .{ .act = .{ .tool = key }, .open = self.tools.isOpen(key) };
        var found: ?View.Collapsed = null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(key) == .eq) found = target.target;
        }
        if (found) |target| return .{ .act = .{ .message = target }, .open = self.tools.isOpen(key) };
        for (entry.offset..entry.offset + entry.length) |offset| if (self.document.sessionAt(offset)) |peer| if (peer.len == 6) return .{ .act = .{ .session = peer[0..6].* }, .open = false };
        return null;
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
        tail: Text.Tail = .{},
    };

    fn plan(text_: Text) Plan {
        var bytes = text_.bytes;
        var tail = text_.tail;
        std.debug.assert(text_.styles.len == 0 or text_.styles.len == bytes.len);
        if (bytes.len > row_capacity) {
            bytes = text_.body();
            tail.pinned = 0;
        }
        const newline = bytes.len == 0 or bytes[bytes.len - 1] != '\n';
        if (bytes.len + @intFromBool(newline) <= row_capacity)
            return .{ .head = bytes.len, .length = @max(1, bytes.len + @intFromBool(newline)), .tail = tail };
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
        var line: [more_lines.max_marker_bytes]u8 = undefined;
        const marker = std.fmt.bufPrint(&result.marker, "{s}{s}\n", .{ if (head != 0 and bytes[head - 1] == '\n') "" else "\n", more_lines.marker(&line, hidden) }) catch unreachable;
        result.marker_length = marker.len;
        result.length = head + marker.len;
        return result;
    }

    const Fill = struct {
        incoming: []const Entry,

        fn write(self: Fill, bytes: []u8, styles: []viewport.RetainedStyle) void {
            var offset: usize = 0;
            for (self.incoming) |entry| {
                const p = plan(entry.text);
                @memcpy(bytes[offset..][0..p.head], entry.text.bytes[0..p.head]);
                if (entry.text.styles.len != 0) @memcpy(styles[offset..][0..p.head], entry.text.styles[0..p.head]) else @memset(styles[offset..][0..p.head], 0);
                if (p.marker_length != 0) {
                    @memcpy(bytes[offset + p.head ..][0..p.marker_length], p.marker[0..p.marker_length]);
                    @memset(styles[offset + p.head ..][0..p.marker_length], 0);
                } else if (p.length > p.head) {
                    bytes[offset + p.head] = '\n';
                    styles[offset + p.head] = 0;
                }
                const last = offset + p.length - 1;
                styles[last] = viewport.seamStyle(styles[last]);
                offset += p.length;
            }
        }
    };

    fn forgetRows(self: *Window, removed: []const Stored) void {
        for (removed) |entry| {
            _ = self.errors.remove(entry.key);
            _ = self.projected.remove(entry.key);
        }
    }

    fn splice(self: *Window, first: usize, remove: usize, incoming: []const Entry) Error!void {
        const count = self.count - remove + incoming.len;
        if (count > entry_capacity) return error.WindowFull;
        const old_start = if (first < self.count) self.entries[first].offset else self.document.length;
        const old_end = if (first + remove < self.count) self.entries[first + remove].offset else self.document.length;
        var added: usize = 0;
        var new_errors: u32 = 0;
        var new_steps: u32 = 0;
        for (incoming, 0..) |entry, i| {
            if (i != 0) std.debug.assert(incoming[i - 1].key.order(entry.key) == .lt);
            added += plan(entry.text).length;
            if (entry.steps != .ordinary and !self.projected.contains(entry.key)) new_steps += 1;
            if (entry.key.piece == 0 and entry.error_copy != null and !self.errors.contains(entry.key)) new_errors += 1;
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
            const p = plan(entry.text);
            for (entry.messages) |target| {
                if (target.offset < p.head) targets_needed += 1;
            }
        }
        if (targets_needed > self.targets.len) return error.WindowFull;
        if (new_steps != 0) self.projected.ensureUnusedCapacity(self.tools.allocator, new_steps) catch return error.WindowFull;
        if (new_errors != 0) self.errors.ensureUnusedCapacity(self.tools.allocator, new_errors) catch return error.WindowFull;
        for (incoming) |entry| if (entry.steps == .member) try self.rememberGroup(entry.steps.member);
        if (first == 0) self.reopen_above = null;
        if (first + remove == self.count) self.reopen_below = null;
        self.forgetRows(self.entries[first..][0..remove]);
        if (remove > incoming.len or length < self.document.length or targets_needed < self.target_count) self.spaceReleased();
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
            const p = plan(entry.text);
            switch (entry.steps) {
                .ordinary => {},
                .single, .member => self.projected.putAssumeCapacity(entry.key, .step),
                .collapsed => |range| self.projected.putAssumeCapacity(entry.key, .{ .collapsed = range }),
            }
            if (entry.key.piece == 0) if (entry.error_copy) |copy| self.errors.putAssumeCapacity(entry.key, copy);
            self.entries[first + i] = .{ .key = entry.key, .inserted = self.revision, .method = entry.text.method, .offset = offset, .length = p.length, .tight = entry.tight, .ended_turn = entry.ended_turn, .message_key = entry.message_key, .has_source = entry.has_source, .at = entry.at, .joins_group = entry.joins_group, .images = entry.images, .pieces = entry.pieces, .tail = p.tail };
            for (entry.messages) |target| {
                if (target.offset >= p.head) continue;
                self.targets[self.target_count] = .{ .point = .{ .key = entry.key, .offset = target.offset }, .target = target.target };
                self.target_count += 1;
            }
            offset += p.length;
        }
        self.document.splice(old_start, old_end, added, Fill{ .incoming = incoming }, Fill.write);
        self.count = count;
        self.groupTimerFailures();
        self.revision +%= 1;
    }

    fn groupTimerFailures(self: *Window) void {
        if (self.errors.count() == 0) return;
        var last: ?struct { position: u64, copy: *View.ErrorCopy } = null;
        for (self.entries[0..self.count]) |*entry| {
            if (entry.ended_turn == null) continue;
            const copy = self.errors.getPtr(entry.key) orelse {
                last = null;
                continue;
            };
            copy.failed_updates = 1;
            const previous = last;
            last = .{ .position = entry.key.position, .copy = copy };
            const prior = previous orelse continue;
            if (copy.previous_failure != prior.position or !std.mem.eql(u8, &copy.session, &prior.copy.session)) continue;
            copy.failed_updates += prior.copy.failed_updates;
            prior.copy.failed_updates = 1;
        }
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

test "late image refresh follows a numbered caption across unchanged and reduced piece counts" {
    const key: Key = .{ .position = 4 };
    const second: Key = .{ .position = 4, .piece = 1 };
    for ([_]u32{ 2, 1 }) |pieces| {
        var window: Window = .{};
        defer window.deinit();
        var doc: viewport.Sized(128, true) = .{};
        try doc.append("caption 42\ncaption 43\n");
        try window.append(&.{
            .{ .key = key, .pieces = 2, .images = .{ .mode = .labelled }, .text = .{ .bytes = "caption 41\n[Image 1]\n" } },
            .{ .key = second, .pieces = 2, .text = try Text.finishPiece(&doc, "Output\n") },
        });
        var feed: Feed = .{};
        feed.apply(.{ .pin = .{ .key = second, .row = 1 } });
        const refresh = window.nextRowRefresh(.unicode, true).?;
        doc.clear();
        try doc.append("caption 43");
        var rows = [_]Entry{
            .{ .key = key, .pieces = pieces, .text = .{ .bytes = if (pieces == 2) "caption 41\ncaption 42\n" else "caption 41\ncaption 42\ncaption 43\n" } },
            .{ .key = second, .pieces = pieces, .text = try Text.finishPiece(&doc, "Output\n") },
        };
        try window.refreshRows(0, refresh, rows[0..pieces], &feed, test_layout, .{});
        try testing.expectEqualDeep(Feed.Pin{ .key = key, .line = 1, .row = 1 }, feed.anchor.at);
        const top = window.topOf(.{ .first = 0, .line = feed.anchor.at.line }).?;
        try testing.expect(std.mem.startsWith(u8, window.text(top.key).bytes[top.offset..], "caption 42\n"));
    }
}

fn expectAnchor(window: *Window, feed: *Feed, expected: Feed.Anchor, tail: u64) !void {
    const entries = window.heights(test_layout);
    const visible = feed.visible(entries, 1, window.edges());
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
        try window.append(&.{ testEntry(20, "abcdef\n123456"), testEntry(30, "abcdef\n123456") });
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
    }
}

test "feed_window replace clamps the Feed anchor and trimming removes its trailing gap" {
    var window: Window = .{};
    try window.append(&.{ testEntry(20, "a\nb\nc"), testEntry(30, "a\nb\nc"), testEntry(40, "last") });
    var feed: Feed = .{ .anchor = .{ .at = .{ .key = .{ .position = 20 }, .line = 2, .row = 2 } } };
    try window.replace(.{ .position = 20 }, .{ .bytes = "x" });
    feed.replace(window.heights(test_layout)[0]);
    try testing.expectEqualDeep(Feed.Anchor{ .at = .{ .key = .{ .position = 20 }, .row = 1 } }, feed.anchor);
    window.trim(0, 2);
    try testing.expectEqualSlices(u32, &.{1}, window.heights(test_layout)[0].lines);
    try testing.expectEqualStrings("x\n", window.text(.{ .position = 20 }).bytes);
}

test "feed_window keeps each held row's image digests through append and replace" {
    var window: Window = .{};
    var pictured = testEntry(20, "a\nb");
    pictured.images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    pictured.images.add(.{ .digest = @splat(2), .media = .{ .format = .jpeg, .width = 8, .height = 2 } });
    try window.append(&.{ testEntry(10, "text"), pictured });
    var held = window.heldImages();
    try testing.expectEqual(@as(usize, 0), held.row);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(1)), &held.next().?.digest);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(2)), &held.next().?.digest);
    try testing.expectEqual(@as(?Image, null), held.next());
    try window.replace(.{ .position = 20 }, .{ .bytes = "x" });
    var replaced = window.heldImages();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(1)), &replaced.next().?.digest);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(2)), &replaced.next().?.digest);
    try testing.expectEqual(@as(?Image, null), replaced.next());
}

test "feed_window showing a tool row sets its images: opened shows its output's, closed none" {
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{testEntry(10, "tool")});
    var output: Images = .{ .total = 1 };
    output.add(.{ .digest = @splat(7), .media = .{ .format = .png, .width = 4, .height = 3 } });
    _ = try window.showTool(.{ .position = 10 }, true, .{}, .{ .bytes = "tool open" }, output, &.{}, 1);
    var opened = window.heldImages();
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(7)), &opened.next().?.digest);
    try testing.expectEqual(@as(?Image, null), opened.next());
    _ = try window.showTool(.{ .position = 10 }, false, .{}, .{ .bytes = "tool" }, .{}, &.{}, 1);
    var closed = window.heldImages();
    try testing.expectEqual(@as(?Image, null), closed.next());
}

test "feed_window showing a tool row keeps the marks of its new text, which open or close its parts" {
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{testEntry(10, "tool")});
    var prepared: viewport.Sized(256, true) = .{};
    try prepared.append("tool\n" ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ "\n");
    try prepared.prepare();
    const offset = "tool\n".len;
    const part: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .part = .output };
    _ = try window.showTool(.{ .position = 10 }, true, .{ .output = true }, Text.fromDocument(&prepared), .{}, &.{.{ .offset = offset, .target = part }}, 1);
    try testing.expectEqualDeep(part, window.messageAt(.{ .key = .{ .position = 10 }, .offset = offset }).?);
    try testing.expectEqual(tool_fold.Parts{ .output = true }, window.expansions().shown(.{ .position = 10 }).parts);
    _ = try window.showTool(.{ .position = 10 }, false, .{}, .{ .bytes = "tool" }, .{}, &.{}, 1);
    try testing.expectEqual(@as(?View.Collapsed, null), window.messageAt(.{ .key = .{ .position = 10 }, .offset = 0 }));
    try testing.expectEqual(tool_fold.Parts{}, window.expansions().shown(.{ .position = 10 }).parts);
}

test "feed_window finds a row's images from any offset inside its text, as a tool row's band line inside it" {
    var window: Window = .{};
    var tool = testEntry(20, "Read an image\nband");
    tool.images.add(.{ .digest = @splat(3), .media = .{ .format = .png, .width = 1, .height = 1 } });
    try window.append(&.{ testEntry(10, "text"), tool });
    const start = window.entries[1].offset;
    try testing.expectEqual(@as(usize, 1), window.imagesAt(start + "Read an image\n".len).?.slice().len);
    try testing.expectEqual(@as(usize, 0), window.imagesAt(window.entries[0].offset).?.slice().len);
    try testing.expectEqual(@as(?Images, null), window.imagesAt(start + window.entries[1].length));
}

test "feed_window keeps each shown image's media and the row's total image count" {
    var window: Window = .{};
    var pictured = testEntry(20, "a\nb");
    pictured.images.total = 3;
    pictured.images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    pictured.images.add(.{ .digest = @splat(2), .media = .{ .format = .jpeg, .width = 8, .height = 2 } });
    try window.append(&.{pictured});
    const kept = window.entries[0].images;
    try testing.expectEqual(@as(u32, 3), kept.total);
    try testing.expectEqual(@as(usize, 2), kept.slice().len);
    try testing.expectEqual(input_media.Format.jpeg, kept.slice()[1].media.format);
    try testing.expectEqual(@as(u32, 8), kept.slice()[1].media.width);
    try testing.expectEqual(@as(u32, 2), kept.slice()[1].media.height);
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

test "feed_window keeps a full body ahead of its carry and joins only pieces of the same item" {
    var window: Window = .{};
    defer window.deinit();
    const body: [row_capacity - 1]u8 = @splat('x');
    var full: viewport.Sized(row_capacity + 64, true) = .{};
    try full.append(&body);
    var last: viewport.Sized(64, true) = .{};
    try last.append("end");
    try window.append(&.{
        .{ .key = .{ .position = 1, .piece = 1 }, .pieces = 3, .text = try Text.finishPiece(&full, "Heading\n") },
        .{ .key = .{ .position = 1, .piece = 2 }, .pieces = 3, .text = try Text.finishPiece(&last, "Heading\n") },
        testEntry(2, "next"),
    });
    const selected = window.selection(null, .point(0), null, .point(window.document.length)).?;
    const copy = try window.extractSelection(testing.allocator, selected, test_layout, .{}, .clipboard);
    defer testing.allocator.free(copy.text.bytes);
    try testing.expectEqualStrings(&body ++ "end\nnext", copy.text.bytes);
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
    };
    const rows = [_]Row{
        .{ .backward = true, .opening = false, .complete = true, .non_empty = false, .low = 3, .high = 9, .at_start = true, .at_end = false },
        .{ .backward = true, .opening = false, .complete = true, .non_empty = true, .low = 3, .high = 9, .at_start = true, .at_end = false },
        .{ .backward = true, .opening = false, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false },
        .{ .backward = true, .opening = false, .complete = false, .non_empty = true, .low = 10, .high = 9, .at_start = false, .at_end = false },
        .{ .backward = true, .opening = true, .complete = true, .non_empty = false, .low = 3, .high = 7, .at_start = true, .at_end = true },
        .{ .backward = true, .opening = true, .complete = true, .non_empty = true, .low = 3, .high = 7, .at_start = true, .at_end = true },
        .{ .backward = true, .opening = true, .complete = false, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = true, .opening = true, .complete = false, .non_empty = true, .low = 10, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = false, .opening = false, .complete = true, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = false, .opening = false, .complete = true, .non_empty = true, .low = 1, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = false, .opening = false, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false },
        .{ .backward = false, .opening = false, .complete = false, .non_empty = true, .low = 1, .high = 20, .at_start = false, .at_end = false },
        .{ .backward = false, .opening = true, .complete = true, .non_empty = false, .low = 1, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = false, .opening = true, .complete = true, .non_empty = true, .low = 1, .high = 7, .at_start = false, .at_end = true },
        .{ .backward = false, .opening = true, .complete = false, .non_empty = false, .low = 1, .high = 9, .at_start = false, .at_end = false },
        .{ .backward = false, .opening = true, .complete = false, .non_empty = true, .low = 1, .high = 20, .at_start = false, .at_end = false },
    };
    for (rows) |row| {
        var window: Window = .{};
        window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 1 }, .high = .{ .position = 9 }, .at_start = false, .at_end = false });
        window.settle(.forward, false, .{ .complete = true, .low = null, .high = .{ .position = 9 }, .at_start = false, .at_end = false });
        if (row.non_empty) try window.append(&.{ testEntry(10, "a"), .{ .key = .{ .position = 20 }, .text = .{ .bytes = "b" } } });
        window.settle(if (row.backward) .backward else .forward, row.opening, .{ .complete = row.complete, .low = .{ .position = 3 }, .high = .{ .position = 7 }, .at_start = true, .at_end = true });
        try testing.expectEqualDeep(@as(?Key, .{ .position = row.low }), window.low);
        try testing.expectEqualDeep(@as(?Key, .{ .position = row.high }), window.high);
        try testing.expectEqual(row.at_start, window.edges().start);
        try testing.expectEqual(row.at_end, window.edges().end);
    }
}

test "reveal replaces both page edges with the retained window" {
    for ([_]bool{ false, true }) |complete| {
        for ([_]bool{ false, true }) |started_at_start| {
            for ([_]bool{ false, true }) |non_empty| {
                var window: Window = .{};
                try window.append(&.{testEntry(90, "old")});
                window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 90 }, .high = .{ .position = 90 }, .at_start = true, .at_end = true });
                window.beginReveal();
                if (non_empty) try window.append(&.{ testEntry(20, "target"), testEntry(30, "next") });
                window.settleReveal(.{ .complete = complete, .low = .{ .position = 10 }, .high = .{ .position = 40 }, .at_start = false, .at_end = true }, started_at_start);
                const expected_low: ?Key = if (complete) .{ .position = 10 } else if (non_empty) .{ .position = 20 } else null;
                const expected_high: ?Key = if (complete) .{ .position = 40 } else if (non_empty) .{ .position = 30 } else null;
                try testing.expectEqualDeep(expected_low, window.low);
                try testing.expectEqualDeep(expected_high, window.high);
                try testing.expectEqual(complete and started_at_start, window.edges().start);
                try testing.expectEqual(complete, window.edges().end);
                try testing.expect(window.indexOf(.{ .position = 90 }) == null);
            }
        }
    }
}

test "feed_window open keys survive trimming either edge and reloading" {
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{ testEntry(10, "old tool"), testEntry(20, "middle"), testEntry(30, "new tool") });
    window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 10 }, .high = .{ .position = 30 }, .at_start = true, .at_end = true });
    for ([_]u64{ 10, 30 }) |position| try testing.expect((try window.showTool(.{ .position = position }, true, .{}, .{ .bytes = "tool open" }, .{}, &.{}, 1)) != null);
    window.trim(1, 1);
    try testing.expect(!window.at_start and !window.at_end);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 20 }), window.low);
    try testing.expectEqualDeep(@as(?Key, .{ .position = 20 }), window.high);
    try window.prepend(&.{testEntry(10, "opened old tool")});
    try window.append(&.{testEntry(30, "opened new tool")});
    for ([_]u64{ 10, 30 }) |position| try testing.expect(window.tools.isOpen(.{ .position = position }));
    window.trim(3, 0);
    try window.append(&.{testEntry(10, "opened again")});
    try testing.expect(window.tools.isOpen(.{ .position = 10 }));
    try testing.expectEqual(@as(?usize, 0), try window.showTool(.{ .position = 10 }, false, .{}, .{ .bytes = "closed again" }, .{}, &.{}, 1));
    try testing.expect(!window.tools.isOpen(.{ .position = 10 }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30, .ordinal = 1 }, true, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30 }, false, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    try testing.expect(window.tools.isOpen(.{ .position = 30, .ordinal = 1 }));
}

test "feed_window expansion preferences survive closing and reopening beyond 64 rows" {
    var window: Window = .{};
    defer window.deinit();
    const key: Key = .{ .position = 1 };
    try window.append(&.{testEntry(1, "first")});
    for ([_]?tool_fold.Side{ null, .input, .output, null }) |side| {
        const next = window.toggle(key, side);
        _ = try window.showTool(key, next.open, next.parts, .{ .bytes = "first" }, .{}, &.{}, 1);
    }
    try testing.expect(!window.tools.isOpen(key));
    const both: tool_fold.Parts = .{ .input = true, .output = true };
    for (2..132) |position| {
        const other: Key = .{ .position = position };
        _ = try window.showTool(other, true, both, .{ .bytes = "elsewhere" }, .{}, &.{}, 1);
        try window.toggleGroup(other);
    }
    try testing.expectEqual(@as(usize, 1), window.count);
    const reopen = window.toggle(key, null);
    try testing.expect(reopen.open);
    try testing.expectEqual(both, reopen.parts);
    _ = try window.showTool(key, reopen.open, reopen.parts, .{ .bytes = "both" }, .{}, &.{}, 1);
    try testing.expectEqual(reopen, window.expansions().shown(key));
}

test "feed_window allocation failure keeps the original tool text and preferences" {
    var window: Window = .{};
    defer window.deinit();
    window.tools.allocator = std.testing.failing_allocator;
    const key: Key = .{ .position = 1 };
    try window.append(&.{testEntry(1, "first")});
    try testing.expectError(error.OutOfMemory, window.showTool(key, true, .{ .input = true }, .{ .bytes = "open" }, .{}, &.{}, 1));
    try testing.expectEqualStrings("first\n", window.text(key).bytes);
    try testing.expectEqual(Tools.Shown{}, window.expansions().shown(key));
    try testing.expectError(error.OutOfMemory, window.toggleGroup(key));
    try testing.expect(!window.groupOpen(key));
}

test "feed_window showTool preserves the continuation and its paging edge on refusal until a retry fits" {
    var window: Window = .{};
    defer window.deinit();
    const large: [31744]u8 = @splat('x');
    const key: Key = .{ .position = 30 };
    const tail: Key = .{ .position = 30, .piece = 1 };
    try window.append(&.{
        testEntry(10, &large),
        testEntry(20, &large),
        .{ .key = key, .text = .{ .bytes = "tool" }, .pieces = 3 },
        .{ .key = tail, .text = .{ .bytes = "more" }, .pieces = 3 },
    });
    window.high = tail;
    try window.tools.set(key, .{ .open = true, .parts = .{ .output = true } });
    const shown = window.expansions().shown(key);
    const revision = window.revision;
    try testing.expectError(error.WindowFull, window.showTool(key, true, .{ .input = true }, .{ .bytes = &large }, .{}, &.{}, 1));
    try testing.expectEqualDeep(shown, window.expansions().shown(key));
    try testing.expectEqual(revision, window.revision);
    try testing.expectEqualStrings("tool\n", window.text(key).bytes);
    try testing.expectEqual(@as(?Key, tail), window.high);
    try testing.expectEqualStrings("more\n", window.text(window.high.?).bytes);
    try testing.expect(window.highContinues());

    window.trim(1, 0);
    _ = try window.showTool(key, true, .{ .input = true }, .{ .bytes = &large }, .{}, &.{}, 1);
    try testing.expectEqual(@as(?Key, key), window.high);
    try testing.expect(window.indexOf(tail) == null);
    try testing.expectEqualDeep(tool_fold.Parts{ .input = true }, window.expansions().shown(key).parts);
}

test "feed_window showTool charges only retained rows when opening into pieces" {
    var window: Window = .{};
    defer window.deinit();
    const large: [31744]u8 = @splat('x');
    const key: Key = .{ .position = 10 };
    try window.append(&.{ testEntry(10, "tool"), testEntry(20, &large), testEntry(30, &large) });
    _ = try window.showTool(key, true, .{ .output = true }, .{ .bytes = &large }, .{}, &.{}, 2);
    try testing.expectEqual(@as(usize, 1), window.count);
    try testing.expect(window.highContinues());
    try testing.expectEqual(@as(?Key, key), window.high);
}

test "feed_window placeTail puts one blank row under a last sent message or answer, at every tail height" {
    const terminal = @import("TerminalText.zig");
    var sent: viewport.Sized(128, true) = .{};
    try sent.append(terminal.user_message_on ++ "hello\n" ++ terminal.user_message_off);
    try sent.prepare();
    var answer: viewport.Sized(128, true) = .{};
    try answer.append(terminal.body_on ++ "answer\n" ++ terminal.body_off);
    try answer.prepare();
    const Last = enum { none, sent, answer, other };
    for (std.enums.values(Last)) |last| {
        for ([_]u16{ 0, 1, 3 }) |height| {
            var window: Window = .{};
            switch (last) {
                .none => {},
                .sent => try window.append(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&sent) }}),
                .answer => try window.append(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&answer) }}),
                .other => try window.append(&.{testEntry(10, "tool\n")}),
            }
            const gap: u1 = if (last == .sent or last == .answer) 1 else 0;
            try testing.expectEqual(gap, window.placeTail(height));
            try testing.expectEqual(@as(u32, gap) + height, window.tail_rows);
            const entries = window.layoutEntries(test_layout);
            if (gap + height == 0) {
                try testing.expectEqual(window.count, entries.len);
            } else {
                try testing.expectEqual(window.count + 1, entries.len);
                try testing.expectEqualDeep(tail_key, entries[window.count].key);
                try testing.expectEqualSlices(u32, &.{@as(u32, gap) + height}, entries[window.count].lines);
            }
        }
    }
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

fn totalRows(entries: []const Feed.Entry) u64 {
    var rows: u64 = 0;
    for (entries) |entry| for (entry.lines) |count| {
        rows += count;
    };
    return rows;
}

test "feed_window resident heights follow the current note bytes, message and retry turn" {
    var window: Window = .{};
    var entry = testEntry(1, "text");
    entry.message_key = @splat('a');
    entry.ended_turn = 5;
    try window.append(&.{entry});
    const layout: viewport.Layout = .{ .width = 8, .method = .unicode };
    const plain = totalRows(window.heights(layout));
    var words = "語語a".*;
    var presentation: Presentation = .{ .message_note = .{ .key = entry.message_key.?, .say = .quiet(&words) } };
    const short = totalRows(window.heightsWith(layout, presentation));
    try testing.expect(short > plain);
    presentation.message_note.?.say = .quiet("語語a");
    try testing.expectEqual(short, totalRows(window.heightsWith(layout, presentation)));
    presentation.message_note.?.say = .quiet(&words);
    try testing.expectEqual(short, totalRows(window.heightsWith(layout, presentation)));
    words = "abcdefg".*;
    try testing.expect(totalRows(window.heightsWith(layout, presentation)) > short);
    words = "語語a".*;
    try testing.expectEqual(short, totalRows(window.heightsWith(layout, presentation)));
    presentation.message_note.?.say = .attention(&words);
    try testing.expect(totalRows(window.heightsWith(layout, presentation)) > short);
    presentation.message_note.?.key = @splat('b');
    try testing.expectEqual(plain, totalRows(window.heightsWith(layout, presentation)));
    presentation.retry = .{ .turn = 5, .offer = 17 };
    try testing.expect(totalRows(window.heightsWith(layout, presentation)) > plain);
    presentation.retry.?.turn = 6;
    try testing.expectEqual(plain, totalRows(window.heightsWith(layout, presentation)));
}

test "feed_window resident tile heights track thumbnail arrival, cell size and eviction behind one lookup" {
    const Lookup = struct {
        fn at(raw: *anyopaque, _: [32]u8) ?vaxis.Image {
            const ready: *bool = @ptrCast(raw);
            return if (ready.*) vaxis.Image.init(7, 4, 3) else null;
        }
    };
    const terminal = @import("TerminalText.zig");
    var document: viewport.Sized(512, true) = .{};
    try document.append(terminal.tiles_on ++ terminal.user_message_on ++ "short\n" ++ terminal.user_message_off);
    try document.prepare();
    var entry: Entry = .{ .key = .{ .position = 1 }, .text = Text.fromDocument(&document) };
    entry.images.add(.{ .digest = @splat(1), .media = .{ .format = .png, .width = 4, .height = 3 } });
    var window: Window = .{};
    try window.append(&.{entry});
    const layout: viewport.Layout = .{ .width = 80, .method = .unicode };
    var ready = false;
    var presentation: Presentation = .{ .cell = .{ .width = 10, .height = 20 }, .thumbnails = .{ .userdata = &ready, .at = Lookup.at } };
    const label = totalRows(window.heightsWith(layout, presentation));
    ready = true;
    try testing.expectEqual(label + 2, totalRows(window.heightsWith(layout, presentation)));
    presentation.cell.height = 80;
    try testing.expectEqual(label + 1, totalRows(window.heightsWith(layout, presentation)));
    ready = false;
    try testing.expectEqual(label, totalRows(window.heightsWith(layout, presentation)));
}

test "feed_window resident rows stay with a moved window and follow height, tail and scroll independently" {
    const source = try testing.allocator.create(Window);
    defer testing.allocator.destroy(source);
    source.initEmpty();
    try source.append(&.{testEntry(1, "abcdefghijkl")});
    const original = totalRows(source.heights(test_layout));
    try testing.expectEqual(4, original);
    const moved = try testing.allocator.create(Window);
    defer testing.allocator.destroy(moved);
    moved.* = source.*;
    try source.replace(.{ .position = 1 }, .{ .bytes = "x" });
    try testing.expectEqual(1, totalRows(source.heights(test_layout)));
    var feed: Feed = .{};
    const rows = moved.anchored(&feed, test_layout, .{});
    viewport.measured_lines = 0;
    try testing.expectEqual(original, totalRows(rows));
    try testing.expectEqual(3, feed.visible(rows, 1, moved.edges()).row);
    try testing.expectEqual(1, feed.visible(rows, 3, moved.edges()).row);
    feed.scroll(rows, 1, -2, moved.edges());
    _ = moved.placeTail(2);
    const with_tail = moved.anchored(&feed, test_layout, .{});
    try testing.expectEqual(original + 2, totalRows(with_tail));
    try testing.expectEqual(1, feed.visible(with_tail, 1, moved.edges()).row);
    _ = moved.placeTail(0);
    try testing.expectEqual(original, totalRows(moved.anchored(&feed, test_layout, .{})));
    try testing.expectEqual(0, viewport.measured_lines);
    try testing.expectEqual(2, totalRows(moved.heights(.{ .width = 6, .method = .unicode })));
    try moved.replace(.{ .position = 1 }, .{ .bytes = "👩‍💻xy" });
    for ([_]viewport.Method{ .unicode, .wcwidth, .unicode }) |method| {
        const layout: viewport.Layout = .{ .width = 4, .method = method };
        const expected = if (vaxis.gwidth.gwidth("👩‍💻", method) > 2) @as(u64, 2) else 1;
        try testing.expectEqual(expected, totalRows(moved.heights(layout)));
    }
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
    const before = feed.visible(window.heights(typical), screen_rows, window.edges());
    const drops = feed.trim(window.heights(typical), screen_rows, 280, window.edges());
    try testing.expect(drops.drop_front != 0 and drops.drop_back != 0);
    window.trim(drops.drop_front, drops.drop_back);
    const entries = window.heights(typical);
    const after = feed.visible(entries, screen_rows, window.edges());
    try testing.expectEqual(@as(u64, 256), entries[after.first].key.position);
    try testing.expectEqual(before.line, after.line);
    try testing.expectEqual(before.row, after.row);
    try testing.expectEqual(Feed.Need.none, feed.need(entries, screen_rows, window.edges()));
    try testing.expectEqualDeep(Feed.Trim{}, feed.trim(entries, screen_rows, 280, window.edges()));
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

test "feed_window reads a long item's pieces as one item: no gaps inside it, one stop for the keys, edges that continue" {
    var window: Window = .{};
    const piece = struct {
        fn of(index: u32, bytes: []const u8) Entry {
            return .{ .key = .{ .position = 20, .piece = index }, .text = .{ .bytes = bytes }, .pieces = 3 };
        }
    }.of;
    try window.append(&.{ testEntry(10, "b\n"), piece(0, "x\n"), piece(1, "y\n") });
    try testing.expect(window.highContinues() and !window.lowContinued());
    const entries = window.heights(test_layout);
    try testing.expectEqual(@as(u32, 2), entries[0].lines[0]);
    try testing.expectEqual(@as(u32, 1), entries[1].lines[0]);
    try testing.expectEqual(@as(?Key, .{ .position = 20 }), window.item(.{ .position = 10 }, .next));
    try testing.expectEqual(@as(?Key, null), window.item(.{ .position = 20 }, .next));
    try testing.expectEqual(@as(?Key, .{ .position = 20 }), window.item(null, .newest));
    try window.append(&.{ piece(2, "z\n"), testEntry(30, "a\n") });
    try testing.expect(!window.highContinues());
    try testing.expectEqual(@as(u32, 2), window.heights(test_layout)[3].lines[0]);
    window.trim(2, 0);
    try testing.expect(window.lowContinued());
    try testing.expect(window.itemAct(.{ .position = 20, .piece = 1 }) == null);
}

test "feed_window opening an item into pieces drops the rows below it; closing it drops its other pieces" {
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{ testEntry(10, "a\n"), testEntry(20, "tool\n"), testEntry(30, "b\n"), testEntry(40, "c\n") });
    window.at_end = true;
    try testing.expectEqual(@as(?usize, 1), try window.showTool(.{ .position = 20 }, true, .{ .output = true }, .{ .bytes = "tool open\n" }, .{}, &.{}, 4));
    try testing.expectEqual(@as(usize, 2), window.count);
    try testing.expect(window.highContinues() and !window.at_end);
    try testing.expectEqual(@as(?Key, .{ .position = 20 }), window.high);
    try window.append(&.{.{ .key = .{ .position = 20, .piece = 1 }, .text = .{ .bytes = "more\n" }, .pieces = 4 }});
    window.trim(1, 0);
    try testing.expectEqual(@as(?usize, 0), try window.showTool(.{ .position = 20 }, false, .{}, .{ .bytes = "tool\n" }, .{}, &.{}, 1));
    try testing.expectEqual(@as(usize, 1), window.count);
    try testing.expectEqual(@as(?Key, .{ .position = 20 }), window.low);
    try testing.expectEqualStrings("tool\n", window.text(.{ .position = 20 }).bytes);
    try testing.expect(!window.highContinues() and !window.lowContinued());
}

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
        window.draw(.{ .first = 0 }, screen.window(8, 8), true, .{}, .{}, null);
        try testing.expectEqualStrings("A", screen.row(0, &buf));
        if (ab != 0) try testing.expectEqualStrings("", screen.row(1, &buf));
        try testing.expectEqualStrings("B", screen.row(@intCast(1 + ab), &buf));
        if (bc != 0) try testing.expectEqualStrings("", screen.row(@intCast(2 + ab), &buf));
        try testing.expectEqualStrings("C", screen.row(@intCast(2 + ab + bc), &buf));
        if (ab != 0) {
            window.draw(.{ .first = 0, .row = 1 }, screen.window(8, 3), true, .{}, .{}, null);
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
        window.draw(.{ .first = 0 }, screen.window(width, 8), true, .{}, .{ .failure = failure }, null);
        try testing.expectEqualStrings(if (width == 4) "abcd" else "abcdefgh", screen.row(0, &buffer));
        const cell = screen.screen.readCell(0, 0).?;
        try testing.expect(cell.style.bold);
        try testing.expectEqualDeep(failure, cell.style.fg);
        try testing.expectEqualStrings("xy", screen.row(@intCast(wraps), &buffer));
        try testing.expectEqualStrings("https://r.dev", screen.screen.readCell(0, @intCast(wraps)).?.link.uri);
        try testing.expectEqualStrings("", screen.row(@intCast(wraps + 1), &buffer));
        try testing.expectEqualStrings("tail", screen.row(@intCast(wraps + 2), &buffer));
        if (width == 4) {
            window.draw(.{ .first = 0, .row = 1 }, screen.window(width, 2), true, .{}, .{}, null);
            try testing.expectEqualStrings("efgh", screen.row(0, &buffer));
            try testing.expectEqualStrings("xy", screen.row(1, &buffer));
        }
        const feed: Feed = .{};
        const visible = feed.visible(entries, 8, window.edges());
        window.draw(visible, screen.window(width, 8), true, .{}, .{}, null);
        try testing.expectEqualStrings("tail", screen.row(7, &buffer));
    }
}

test "feed_window variable length splices move text and styles together atomically" {
    var window: Window = .{};
    var rendered: viewport.Sized(64, true) = .{};
    try rendered.append("\x1b[33mC\x1b[0m");
    try rendered.prepare();
    try window.append(&.{ testEntry(20, "b"), .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&rendered), .tight = true } });
    try window.prepend(&.{testEntry(10, "a")});
    for ([_][]const u8{ "long\nmany", "z", "", "again" }) |replacement| {
        try window.replace(.{ .position = 20 }, .{ .bytes = replacement });
        const moved = window.text(.{ .position = 30 });
        try testing.expectEqualStrings("C\n", moved.bytes);
        try testing.expectEqualDeep(viewport.CellStyle{ .foreground = .attention }, viewport.cellStyle(moved.styles[0], true));
        try testing.expect(window.entries[2].tight);
    }
    const huge: [row_capacity]u8 = @splat('x');
    try testing.expectError(error.WindowFull, window.append(&.{ testEntry(35, &huge), testEntry(40, &huge), testEntry(50, &huge) }));
    try testing.expectEqual(@as(usize, 3), window.count);
    try testing.expectEqualStrings("a\n", window.text(.{ .position = 10 }).bytes);
    try testing.expectEqualStrings("again\n", window.text(.{ .position = 20 }).bytes);
    try testing.expectEqualStrings("C\n", window.text(.{ .position = 30 }).bytes);
    try window.replace(.{ .position = 30 }, .{ .bytes = "settled" });
    try window.append(&.{testEntry(50, "e")});
    window.trim(1, 1);
    try testing.expectEqualStrings("again\n", window.text(.{ .position = 20 }).bytes);
    try testing.expectEqualStrings("settled\n", window.text(.{ .position = 30 }).bytes);
}

test "feed_window worst case newline scratch exact row cap empty edits and wide ordinals" {
    var window: Window = undefined;
    window.initEmpty();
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
    window.initEmpty();
    try window.append(&.{testEntry(1, "new")});
    try testing.expectEqualStrings("new\n", window.text(.{ .position = 1 }).bytes);
    try testing.expectEqual(@as(u64, 1), totalRows(window.heights(test_layout)));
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
        for (0..3) |operation| {
            var window: Window = .{};
            const entry: Entry = .{ .key = .{ .position = 10 }, .text = Text.fromDocument(&source) };
            switch (operation) {
                0 => try window.append(&.{entry}),
                1 => try window.prepend(&.{entry}),
                2 => {
                    try window.append(&.{testEntry(10, "old")});
                    try window.replace(entry.key, entry.text);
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
                window.draw(.{ .first = 0 }, actual.window(8, 3), colour, plain, colours, null);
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

test "feed_window target capacity admits whole entries atomically across trim reload and replacement" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.* = .{};
    defer window.deinit();
    var prepared: viewport.Sized(1024, true) = .{};
    var targets: [16]MessageTarget = undefined;
    const reference: View.Collapsed = .{ .position = 1, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } } };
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
    const next: Entry = .{ .key = .{ .position = 33 }, .text = Text.fromDocument(&prepared), .messages = &targets };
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
    targets[0].target.position = 9000;
    _ = try window.showTool(next.key, true, .{}, next.text, next.images, &targets, next.pieces);
    try testing.expectEqual(@as(usize, 512), window.target_count);
    try testing.expectEqual(@as(u64, 9000), window.messageAt(.{ .key = next.key, .offset = 0 }).?.position);
    window.trim(0, 1);
    try testing.expect(window.messageAt(.{ .key = next.key, .offset = 0 }) == null);
    try window.prepend(&.{.{ .key = .{ .position = 1 }, .text = Text.fromDocument(&prepared), .messages = &targets }});
    try testing.expectEqual(@as(usize, 512), window.target_count);
    try testing.expectEqual(@as(u64, 9000), window.messageAt(.{ .key = .{ .position = 1 }, .offset = 0 }).?.position);

    const tool: Key = .{ .position = 0 };
    const more: Key = .{ .position = 0, .piece = 1 };
    try window.prepend(&.{
        .{ .key = tool, .text = .{ .bytes = "tool" }, .pieces = 2 },
        .{ .key = more, .text = .{ .bytes = "more" }, .pieces = 2 },
    });
    try testing.expectError(error.WindowFull, window.showTool(tool, true, .{}, next.text, .{}, &targets, 1));
    try testing.expectEqualStrings("more\n", window.text(more).bytes);
    try testing.expect(!window.tools.isOpen(tool));
    try testing.expectEqualDeep(last, window.messageAt(.{ .key = .{ .position = 32 }, .offset = targets[15].offset }).?);
    _ = try window.showTool(tool, true, .{}, next.text, .{}, &targets, 2);
    try testing.expectEqual(@as(usize, targets.len), window.target_count);
    try testing.expectEqual(@as(u64, 9000), window.messageAt(.{ .key = tool, .offset = 0 }).?.position);
    window.deinit();
    window.initEmpty();
    try testing.expect(!window.tools.isOpen(next.key));
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = Text.fromDocument(&prepared) }});
    try testing.expect(window.messageAt(.{ .key = .{ .position = 1 }, .offset = 0 }) == null);
}

test "feed_window rows answer positionAtWith for every screen row from every first row" {
    var tool: viewport.Sized(1024, true) = .{};
    try tool.append(tool_fold.heading_marker ++ "$ Bash done\n  wide 漢字漢字漢字 cells wrap here\n" ++ View.Mark.summary ++ "┄ 9 more lines" ++ View.Mark.reset ++ "\n");
    try tool.prepare();
    var window: Window = .{};
    var tight = testEntry(30, "tight one\ntight two two two\n");
    tight.tight = true;
    const empty = testEntry(35, "");
    try window.append(&.{
        testEntry(10, "alpha beta gamma delta epsilon zeta\n\nshort\n"),
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&tool), .tight = true },
        tight,
        empty,
        .{ .key = .{ .position = 40 }, .ended_turn = 8, .text = .{ .bytes = "× Provider unreachable\n" } },
    });
    const presentation: Presentation = .{ .retry = .{ .turn = 8, .offer = 17 } };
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

test "selection extraction includes visible tool rows and keeps linked message labels" {
    const gpa = std.testing.allocator;
    const fold = @import("tool_fold.zig");
    var rendered: std.Io.Writer.Allocating = .init(gpa);
    defer rendered.deinit();
    var sink: QuoteTestSink = .{ .writer = &rendered.writer };
    try sink.feed(fold.heading_marker ++ "✓ Bash succeeded\n");
    try sink.feed(fold.output_marker ++ "  Output\n" ++ fold.output_marker ++ "      actual indent\n" ++ fold.output_marker ++ "\n" ++ fold.output_marker ++ "  literal ┄ authored\n" ++ fold.output_marker ++ "  ┄ 3 more lines\n");
    try sink.feed("Finished\n");
    var answer: View.Answer(*QuoteTestSink) = undefined;
    answer.init(&sink, "", false, .{ .viewport = .unicode });
    const linked = "[shown label](https://example.test/private-hidden-address)\n";
    for (linked) |byte| try answer.feed(&.{byte});
    try answer.finish();
    try sink.body("\n");
    try sink.feed("");
    const T = @import("TerminalText.zig");
    try sink.feed(T.user_message_on);
    answer.init(&sink, "", false, .{ .viewport = .unicode });
    try answer.feed("[sent label](https://example.test/private-hidden-address)");
    try answer.finish();
    try sink.body("\n");
    try sink.feed(T.user_message_off);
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
    for ([_][]const u8{ "Bash succeeded", "Output", "actual indent", "literal ┄ authored", "┄ 3 more lines", "Finished", "shown label", "sent label" }) |visible| {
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
    try View.userPrefix(&sink, 0);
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
            try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&first), .tight = a == .succeeded }});
            try window.append(&.{.{ .key = .{ .position = 40 }, .text = Text.fromDocument(&second), .tight = b == .succeeded }});
            try testing.expectEqual(@as(u1, 0), window.gapAfter(0));
            try testing.expectEqual(@as(u1, 0), window.gapAfter(1));
            _ = window.heights(.{ .width = 40, .method = .unicode });
            var screen: TestScreen = .{};
            window.draw(.{ .first = 0 }, screen.window(40, 8), false, .{}, .{}, null);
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

test "shared message Markdown only shows an opened peer body standalone or within an exchange" {
    var peer: @import("protocol.zig").NamedPeer = .{ .session = .{} };
    try peer.session.set("9f8e7d");
    try peer.label.set("Sender");
    var rendered: std.Io.Writer.Allocating = .init(testing.allocator);
    defer rendered.deinit();
    var sink: QuoteTestSink = .{ .writer = &rendered.writer };
    try sink.feed(tool_fold.heading_marker);
    try View.peerLine(&sink, peer, std.math.maxInt(u64));
    var header: viewport.Sized(512, true) = .{};
    try header.append(rendered.written());
    try header.prepare();
    var answer: View.Answer(*QuoteTestSink) = undefined;
    answer.init(&sink, "", true, .{ .viewport = .unicode });
    try answer.feed("**Run** now");
    try answer.finish();
    try sink.body("\n");
    try sink.feed("");
    var doc: viewport.Sized(512, true) = .{};
    try doc.append(rendered.written());
    try doc.prepare();
    const incoming: Entry = .{ .key = .{ .position = 1 }, .text = Text.fromDocument(&header), .tight = true, .joins_group = true };
    const outgoing: Entry = .{ .key = .{ .position = 2 }, .text = .{ .bytes = "→ Messaged Sender\n" }, .tight = true, .joins_group = true };
    for ([_]u16{ 18, 40 }) |width| {
        var window: Window = .{};
        defer window.deinit();
        try window.append(&.{incoming});
        for ([_]enum { alone, expanded, closed, grouped, reopened, collapsed }{ .alone, .expanded, .closed, .grouped, .reopened, .collapsed }) |state| {
            if (state == .expanded or state == .reopened) _ = try window.showTool(incoming.key, true, .{}, Text.fromDocument(&doc), .{}, &.{}, 1);
            if (state == .closed or state == .collapsed) _ = try window.showTool(incoming.key, false, .{}, incoming.text, .{}, &.{}, 1);
            if (state == .closed) try window.append(&.{outgoing});
            if (state == .grouped) try window.toggleGroup(incoming.key);
            _ = window.heights(.{ .width = width, .method = .unicode });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var screen: TestScreen = .{};
            try window.drawWith(.{ .first = 0 }, screen.window(width, 12), true, .{}, .{}, .{}, arena.allocator());
            var storage: [128]u8 = undefined;
            var visible = false;
            for (0..12) |row| {
                const line = screen.row(@intCast(row), &storage);
                if (std.mem.indexOf(u8, line, "Run now") != null) visible = true;
            }
            try testing.expectEqual(state == .expanded or state == .reopened, visible);
        }
    }
}

test "grouped activities share a gutter and only rows with details can open" {
    const protocol = @import("protocol.zig");
    const Sink = struct {
        document: *viewport.Sized(256, true),

        pub fn feed(self: @This(), bytes: []const u8) !void {
            try self.document.append(bytes);
        }
    };
    var brief: viewport.Sized(256, true) = .{};
    try brief.append(tool_fold.row_marker);
    try View.toolResult(.{ .line = try protocol.ToolLine.plain("Open example.com"), .code = .succeeded, .sign = .finished, .publication_position = null }, Sink{ .document = &brief }, false);
    try brief.prepare();
    var expandable: viewport.Sized(256, true) = .{};
    try expandable.append(tool_fold.heading_marker ++ "✓ Check local tools\n");
    try expandable.prepare();

    const layout: viewport.Layout = .{ .width = 28, .method = .unicode };
    for ([_]bool{ false, true }) |reverse| {
        var window: Window = .{};
        defer window.deinit();
        const brief_entry: Entry = .{ .key = .{ .position = if (reverse) 2 else 1 }, .text = Text.fromDocument(&brief), .tight = true, .joins_group = true };
        const expandable_entry: Entry = .{ .key = .{ .position = if (reverse) 1 else 2 }, .text = Text.fromDocument(&expandable), .tight = true, .joins_group = true };
        try window.append(if (reverse) &.{ expandable_entry, brief_entry } else &.{ brief_entry, expandable_entry });
        try window.toggleGroup(.{ .position = 1 });
        _ = window.heights(layout);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var screen: TestScreen = .{};
        try window.drawWith(.{ .first = 0 }, screen.window(layout.width, 4), false, .{}, .{}, .{}, arena.allocator());
        var storage: [128]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, screen.row(if (reverse) 2 else 1, &storage), "    ✓ Open example.com"));
        try testing.expect(std.mem.startsWith(u8, screen.row(if (reverse) 1 else 2, &storage), "  › ✓ Check local tools"));
        const brief_index: usize = @intFromBool(reverse);
        const with_details = 1 - brief_index;
        try testing.expect(window.foldAt(.{ .offset = window.entries[brief_index].offset, .row = @intFromBool(brief_index == 0) }, .{}, layout) == null);
        try testing.expectEqual(FoldHit{ .step = expandable_entry.key }, window.foldAt(.{ .offset = window.entries[with_details].offset, .row = @intFromBool(with_details == 0) }, .{}, layout).?);
    }
}

test "feed_window tool steps fold to one group row and open to one row per step" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker);
    try read.append("Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker);
    try build.append("Run zig build\n");
    try build.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker);
    try edit.append("Edit b.zig\n");
    try edit.prepare();
    const entries = [_]Entry{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = Text.fromDocument(&edit), .tight = true, .at = 160, .joins_group = true },
        .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var window: Window = .{};
    defer window.deinit();
    try window.append(&entries);
    _ = window.heights(.{ .width = 40, .method = .unicode });
    try testing.expectEqual(@as(u1, 0), window.gapAfter(1));
    try testing.expectEqual(@as(u1, 0), window.gapAfter(2));

    var screen: TestScreen = .{};
    var storage: [128]u8 = undefined;
    try window.drawWith(.{ .first = 0 }, screen.window(40, 6), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", screen.row(0, &storage));
    try testing.expectEqualStrings("✓ 3 steps · 1m", screen.row(1, &storage));
    try testing.expectEqualStrings("assistant", screen.row(2, &storage));

    try window.toggleGroup(.{ .position = 20 });
    try testing.expect(window.groupOpen(.{ .position = 20 }));
    try window.drawWith(.{ .first = 0 }, screen.window(42, 7), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", screen.row(0, &storage));
    try testing.expectEqualStrings("▾ 3 steps · 1m", screen.row(1, &storage));
    try testing.expectEqualStrings("  › Read the project configuration file", screen.row(2, &storage));
    const run = screen.row(3, &storage);
    try testing.expectEqual(@as(usize, 42), try std.unicode.utf8CountCodepoints(run));
    try testing.expect(std.mem.startsWith(u8, run, "  › Run zig build "));
    try testing.expect(std.mem.endsWith(u8, run, " 5s"));
    const edited = screen.row(4, &storage);
    try testing.expectEqual(@as(usize, 42), try std.unicode.utf8CountCodepoints(edited));
    try testing.expect(std.mem.startsWith(u8, edited, "  › Edit b.zig "));
    try testing.expect(std.mem.endsWith(u8, edited, " 45s"));
    try testing.expectEqualStrings("assistant", screen.row(5, &storage));

    var narrow: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, narrow.window(12, 3), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", narrow.row(0, &storage));
    try testing.expectEqualStrings("▾ 3 steps", narrow.row(1, &storage));

    var wide: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, wide.window(84, 6), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("▾ 3 steps · 1m", wide.row(1, &storage));
    const wide_read = wide.row(2, &storage);
    try testing.expect(std.mem.startsWith(u8, wide_read, "  › Read the project configuration file "));
    try testing.expect(std.mem.endsWith(u8, wide_read, " 10s"));
    const wide_run = wide.row(3, &storage);
    try testing.expectEqual(@as(usize, 84), try std.unicode.utf8CountCodepoints(wide_run));
    try testing.expect(std.mem.endsWith(u8, wide_run, " 5s"));

    var live: Window = .{};
    try live.append(entries[0..3]);
    const following: Feed = .{};
    const drops = following.trim(live.heights(.{ .width = 40, .method = .unicode }), 3, live.count - 1, live.edges());
    live.trim(drops.drop_front, drops.drop_back);
    var running: TestScreen = .{};
    try live.drawWith(.{ .first = 0 }, running.window(40, 3), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", running.row(0, &storage));
    try testing.expectEqualStrings("✓ 2 steps · 15s", running.row(1, &storage));
    try testing.expectEqualStrings("", running.row(2, &storage));
    try live.append(entries[3..4]);
    _ = live.heights(.{ .width = 40, .method = .unicode });
    var grown: TestScreen = .{};
    try live.drawWith(.{ .first = 0 }, grown.window(40, 3), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("✓ 3 steps · 1m", grown.row(1, &storage));
    try testing.expectEqualStrings("", grown.row(2, &storage));
}

test "feed_window steps fold matrix: rows agree at every width and open level, and headers keep their text" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker);
    try read.append("Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker);
    try build.append("Run zig build\n");
    try build.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker);
    try edit.append("Edit b.zig\n");
    try edit.prepare();
    const entries = [_]Entry{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = Text.fromDocument(&edit), .tight = true, .at = 160, .joins_group = true },
        .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const presentation: Presentation = .{};
    var storage: [128]u8 = undefined;
    for ([_]u16{ 20, 42, 84 }) |width| {
        const layout: viewport.Layout = .{ .width = width, .method = .unicode };
        for ([_]bool{ false, true }) |group_open| for ([_]bool{ false, true }) |step_open| {
            var window: Window = .{};
            defer window.deinit();
            try window.append(&entries);
            if (group_open) try window.toggleGroup(.{ .position = 20 });
            if (step_open) try window.tools.set(.{ .position = 20 }, .{ .open = true });
            var total: u32 = 0;
            for (window.heightsWith(layout, presentation)) |entry| for (entry.lines) |rows| {
                total += rows;
            };
            var counted: u32 = 0;
            var walk = window.rowsWith(.{ .first = 0 }, layout, presentation);
            while (walk.next() != null) counted += 1;
            try testing.expectEqual(total, counted);
            var rows = window.rowsWith(.{ .first = 0 }, layout, presentation);
            const selected = window.selection(null, .point(0), null, .point(window.document.length)).?;
            const expected = if (group_open) "user\nRead the project configuration file\nRun zig build\nEdit b.zig\nassistant" else "user\nassistant";
            for ([_]selecting.Format{ .clipboard, .quote }) |format| {
                const copied = try window.extractSelection(arena.allocator(), selected, layout, presentation, format);
                try testing.expectEqualStrings(expected, copied.text.bytes);
            }
            for (0..total + 1) |screen_row| {
                try testing.expectEqual(window.positionAtWith(.{ .first = 0 }, @intCast(screen_row), layout, presentation), rows.next() orelse null);
            }
            try testing.expectEqual(@as(?Window.Rows.Row, null), rows.next());

            var screen: TestScreen = .{};
            try window.drawWith(.{ .first = 0 }, screen.window(width, @intCast(total)), false, .{}, .{}, presentation, arena.allocator());
            try testing.expectEqualStrings("user", screen.row(0, &storage));
            const header = if (group_open) "▾ 3 steps · 1m" else "✓ 3 steps · 1m";
            try testing.expectEqualStrings(header, screen.row(1, &storage));
            try testing.expectEqualStrings("assistant", screen.row(@intCast(total - 1), &storage));
            if (group_open and width == 42) {
                try testing.expectEqualStrings(if (step_open) "  ▾ Read the project configuration file" else "  › Read the project configuration file", screen.row(2, &storage));
            }
            if (group_open and width == 84) {
                const read_row = screen.row(2, &storage);
                try testing.expect(std.mem.startsWith(u8, read_row, if (step_open) "  ▾ Read the project configuration file " else "  › Read the project configuration file "));
                try testing.expect(std.mem.endsWith(u8, read_row, " 10s"));
                try testing.expectEqual(@as(usize, 84), try std.unicode.utf8CountCodepoints(read_row));
            }
        };
    }
}

test "feed_window hosted Activity keeps its label without disclosure beside a peer or alone" {
    var hosted: viewport.Sized(256, true) = .{};
    try hosted.append(tool_fold.row_marker ++ "× Search failed\n");
    try hosted.prepare();
    var peer: viewport.Sized(256, true) = .{};
    try peer.append(tool_fold.heading_marker ++ View.peer_prefix ++ "Rui\n");
    try peer.prepare();
    const layout: viewport.Layout = .{ .width = 40, .method = .unicode };
    for ([_]bool{ false, true }) |grouped| for ([_]bool{ false, true }) |symbols| {
        var window: Window = .{};
        defer window.deinit();
        const presentation: Presentation = .{ .unicode = symbols };
        const first: Key = .{ .position = 1 };
        if (grouped) try window.append(&.{.{ .key = first, .text = Text.fromDocument(&peer), .joins_group = true, .at = 100 }});
        try window.append(&.{.{ .key = .{ .position = 2 }, .text = Text.fromDocument(&hosted), .joins_group = true, .at = 117 }});
        if (grouped) try window.toggleGroup(first);
        _ = window.heightsWith(layout, presentation);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var screen: TestScreen = .{};
        try window.drawWith(.{ .first = 0 }, screen.window(40, 5), false, .{}, .{}, presentation, arena.allocator());
        var storage: [128]u8 = undefined;
        const shown = screen.row(if (grouped) 2 else 0, &storage);
        const position: viewport.Position = .{ .offset = window.entries[@intFromBool(grouped)].offset, .row = 0 };
        try testing.expect(window.foldAt(position, presentation, layout) == null);
        try testing.expect(!window.toolOpenAt(position, layout, presentation));
        if (grouped) {
            try testing.expect(std.mem.startsWith(u8, shown, "    × Search failed"));
            try testing.expect(std.mem.endsWith(u8, shown, "17s"));
            try testing.expectEqual(first, window.foldAt(.{ .offset = 0, .row = 1 }, presentation, layout).?.step);
        } else try testing.expectEqualStrings("× Search failed", shown);
    };
}

test "feed_window grouped durations fit the visible heading and share the last column" {
    const T = @import("TerminalText.zig");
    var peer: viewport.Sized(256, true) = .{};
    try peer.append(tool_fold.heading_marker ++ View.Mark.summary ++ View.peer_prefix ++ T.link_open ++ T.session_link ++ "9f8e7d" ++ T.link_end ++ "\x1b[4mRui" ++ T.link_close ++ View.Mark.reset ++ View.Mark.summary ++ View.Mark.sidenote ++ "08:00" ++ View.Mark.reset ++ "\n");
    try peer.prepare();
    var tool: viewport.Sized(256, true) = .{};
    try tool.append(tool_fold.heading_marker ++ "Read\tfile\n");
    try tool.prepare();
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&peer), .tight = true, .at = 118, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&tool), .tight = true, .at = 142, .joins_group = true },
    });
    try window.toggleGroup(.{ .position = 20 });
    for ([_]u16{ 40, 35, 34 }) |width| for ([_]bool{ true, false }) |symbols| {
        const presentation: Presentation = .{ .unicode = symbols };
        _ = window.heightsWith(.{ .width = width, .method = .unicode }, presentation);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var screen: TestScreen = .{};
        try window.drawWith(.{ .first = 0 }, screen.window(width, 6), false, .{}, .{}, presentation, arena.allocator());
        var storage: [128]u8 = undefined;
        const received = screen.row(2, &storage);
        try testing.expect(std.mem.endsWith(u8, received, if (width == 34) "Rui" else "18s"));
        const sender = window.document.cellOffset(screen.screen.readCell(28, 2).?).?;
        try testing.expectEqualStrings("9f8e7d", window.document.sessionAt(sender).?);
        if (width >= 35) try testing.expectEqualStrings("s", screen.screen.readCell(width - 1, 2).?.char.grapheme);
        try testing.expect(std.mem.endsWith(u8, screen.row(3, &storage), "24s"));
        try testing.expectEqualStrings("s", screen.screen.readCell(width - 1, 3).?.char.grapheme);
    };
}

test "feed_window grouped step rows lie in the feed column: durations end at its right edge and an open step draws the open heading band" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read the project configuration file\n");
    try read.prepare();
    var edit_shut: viewport.Sized(256, true) = .{};
    try edit_shut.append(fold.heading_marker ++ "Edit b.zig\n");
    try edit_shut.prepare();
    var edit_open: viewport.Sized(256, true) = .{};
    try edit_open.append(fold.heading_marker ++ "Edit b.zig\n" ++ fold.output_marker ++ "    edited\n");
    try edit_open.prepare();
    const widths = [_]u16{ 20, 40, 48, 84, 90, 100, 140, 160 };
    const colours: viewport.Colours = .{ .quiet = .{ .rgb = .{ 120, 120, 120 } }, .band = .{ .rgb = .{ 30, 30, 50 } }, .selection = .{ .rgb = .{ 48, 55, 79 } } };
    const edit_key: Key = .{ .position = 30 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cells = try arena.allocator().alloc(vaxis.Cell, 160 * 8);
    var storage: [512]u8 = undefined;
    for (widths) |width| for ([_]bool{ false, true }) |step_open| for ([_]bool{ false, true }) |colour| {
        const layout: viewport.Layout = .{ .width = width, .method = .unicode };
        const edit = if (step_open) Text.fromDocument(&edit_open) else Text.fromDocument(&edit_shut);
        var window: Window = .{};
        defer window.deinit();
        try window.append(&.{
            .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
            .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
            .{ .key = edit_key, .text = edit, .tight = true, .at = 125, .joins_group = true },
            .{ .key = .{ .position = 40 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
        });
        try window.toggleGroup(.{ .position = 20 });
        if (step_open) try window.tools.set(edit_key, .{ .open = true });
        var plain: Window = .{};
        defer plain.deinit();
        try plain.append(&.{.{ .key = edit_key, .text = edit, .tight = true }});
        if (step_open) try plain.tools.set(edit_key, .{ .open = true });

        var screen: vaxis.Screen = .{ .width = width, .height = 8, .width_method = .unicode, .buf = cells[0 .. @as(usize, width) * 8] };
        const target: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 8, .screen = &screen };
        _ = window.heights(layout);
        try window.drawWith(.{ .first = 0 }, target, colour, .{}, colours, .{}, arena.allocator());
        var reference_cells: [160]vaxis.Cell = undefined;
        var reference: vaxis.Screen = .{ .width = width, .height = 1, .width_method = .unicode, .buf = reference_cells[0..width] };
        _ = plain.heights(layout);
        plain.draw(.{ .first = 0 }, .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = width, .height = 1, .screen = &reference }, colour, .{}, colours, arena.allocator());

        var walk = window.rowsWith(.{ .first = 0 }, layout, .{});
        var step_row: ?u16 = null;
        var row: u16 = 0;
        while (walk.next()) |position| : (row += 1) {
            const at = position orelse continue;
            if (at.offset == window.entries[window.indexOf(edit_key).?].offset and at.row == 0) step_row = row;
            try testing.expectEqual(step_open and at.offset == window.entries[window.indexOf(edit_key).?].offset, window.toolOpenAt(at, layout, .{}));
        }
        const step = step_row.?;
        var line: TestScreen = .{ .screen = screen };
        const shown = line.row(step, &storage);
        try testing.expect(std.mem.startsWith(u8, shown, if (step_open) "  ▾ Edit b.zig " else "  › Edit b.zig "));
        try testing.expectEqualStrings("15s", shown[shown.len - 3 ..]);
        try testing.expectEqualStrings("s", screen.readCell(width - 1, step).?.char.grapheme);
        for (0..width) |col| {
            const drawn = screen.readCell(@intCast(col), step).?.style.bg;
            const ordinary = reference.readCell(@intCast(col), 0).?.style.bg;
            try testing.expectEqual(ordinary, drawn);
            try testing.expectEqual(colour and step_open, std.meta.eql(drawn, colours.selection));
        }
        try testing.expectEqual(step_open, plain.toolOpenAt(.{ .offset = 0 }, layout, .{}));
        if (step_open and width >= 20) {
            try testing.expectEqualStrings("        edited", line.row(step + 1, &storage));
            const ground = screen.readCell(marker_cells, step + 1).?.style.bg;
            for (0..marker_cells) |col| try testing.expectEqual(ground, screen.readCell(@intCast(col), step + 1).?.style.bg);
        }
    };
}

test "feed_window group fold key survives trimming the rows above it" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker);
    try read.append("Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker);
    try build.append("Run zig build\n");
    try build.prepare();
    const entries = [_]Entry{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
    };
    var window: Window = .{};
    defer window.deinit();
    try window.append(&entries);
    try window.toggleGroup(.{ .position = 20 });
    window.trim(1, 0);
    try testing.expect(window.groupOpen(.{ .position = 20 }));
    const layout: viewport.Layout = .{ .width = 48, .method = .unicode };
    const presentation: Presentation = .{};
    var total: u32 = 0;
    for (window.heightsWith(layout, presentation)) |entry| for (entry.lines) |rows| {
        total += rows;
    };
    try testing.expectEqual(@as(u32, 4), total);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var storage: [128]u8 = undefined;
    var screen: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, screen.window(48, @intCast(total)), false, .{}, .{}, presentation, arena.allocator());
    try testing.expectEqualStrings("▾ 2 steps · 5s", screen.row(0, &storage));
    try testing.expectEqualStrings("assistant", screen.row(3, &storage));
}

test "feed_window anchored keeps a pin on a step that folds away on its run's header" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker ++ "Read the project configuration file\n  config read\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker ++ "Run zig build\n  build ok\n  all steps done\n");
    try build.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker ++ "Edit b.zig\n");
    try edit.prepare();
    const user: Entry = .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 };
    const steps = [_]Entry{
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = Text.fromDocument(&edit), .tight = true, .at = 160, .joins_group = true },
    };
    const answer: Entry = .{ .key = .{ .position = 50 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 };
    const layout: viewport.Layout = .{ .width = 40, .method = .unicode };
    const pins = [_]Feed.Pin{
        .{ .key = .{ .position = 20 } },
        .{ .key = .{ .position = 20 }, .line = 1 },
        .{ .key = .{ .position = 30 } },
        .{ .key = .{ .position = 30 }, .line = 1 },
        .{ .key = .{ .position = 30 }, .line = 2 },
        .{ .key = .{ .position = 40 } },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var storage: [128]u8 = undefined;
    for (pins) |pin| {
        var window: Window = .{};
        defer window.deinit();
        try window.append(&.{user});
        try window.append(&steps);
        try window.append(&.{answer});
        const presentation: Presentation = .{};
        const closed = totalRows(window.heightsWith(layout, presentation));
        try testing.expectEqual(3, closed);
        try window.toggleGroup(.{ .position = 20 });
        var feed: Feed = .{ .anchor = .{ .at = pin } };
        const opened = window.anchored(&feed, layout, presentation);
        try testing.expect(totalRows(opened) > closed);
        const shown = feed.visible(opened, 4, window.edges());
        try testing.expectEqualDeep(Feed.Anchor{ .at = pin }, feed.anchor);
        try testing.expectEqual(window.indexOf(pin.key).?, shown.first);
        try window.toggleGroup(.{ .position = 20 });
        const entries = window.anchored(&feed, layout, presentation);
        try testing.expectEqual(closed, totalRows(entries));
        const visible = feed.visible(entries, 4, window.edges());
        try testing.expectEqual(Feed.Visible{ .first = 1 }, visible);
        if (pin.key.position != 20) try testing.expectEqualDeep(Feed.Anchor{ .at = .{ .key = .{ .position = 20 } } }, feed.anchor);
        var screen: TestScreen = .{};
        try window.drawWith(visible, screen.window(40, 2), false, .{}, .{}, presentation, arena.allocator());
        try testing.expectEqualStrings("✓ 3 steps · 1m", screen.row(0, &storage));
        try testing.expectEqualStrings("assistant", screen.row(1, &storage));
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

test "feed draws a message's note only while it holds the message's last piece" {
    const window = try std.testing.allocator.create(Window);
    defer std.testing.allocator.destroy(window);
    window.* = .{};
    window.bindWidth(.unicode);
    const sent: [36]u8 = @splat('s');
    const painted = struct {
        fn check(feed: *const Window, key: [36]u8, expected: bool) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var screen: TestScreen = .{};
            const note: MessageNote = .{ .key = key, .say = .quiet("Not confirmed") };
            try feed.drawWith(.{ .first = 0 }, screen.window(40, 8), false, .{}, .{}, .{ .message_note = note }, arena.allocator());
            var buffer: [80]u8 = undefined;
            var count: usize = 0;
            for (0..8) |i| count += std.mem.count(u8, screen.row(@intCast(i), &buffer), note.say.words);
            try testing.expectEqual(@as(usize, @intFromBool(expected)), count);
        }
    }.check;
    try painted(window, sent, false);
    try window.append(&.{
        .{ .key = .{ .position = 1 }, .text = .{ .bytes = "other\n" }, .message_key = @splat('o') },
        .{ .key = .{ .position = 2 }, .text = .{ .bytes = "first piece\n" }, .message_key = sent, .pieces = 2 },
    });
    try painted(window, sent, false);
    try window.append(&.{.{ .key = .{ .position = 2, .piece = 1 }, .text = .{ .bytes = "last piece\n" }, .message_key = sent, .pieces = 2 }});
    try painted(window, sent, true);
    window.trim(0, 2);
    try painted(window, sent, false);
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
            window.draw(.{ .first = 0 }, screen.window(width, 8), true, .{}, .{}, null);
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
        window.draw(.{ .first = 0 }, screen.window(8, 3), true, .{}, .{}, null);
        var row: [64]u8 = undefined;
        try testing.expectEqualStrings("tail", screen.row(0, &row));
        for (0..8) |column| try testing.expectEqualStrings("", screen.screen.readCell(@intCast(column), 0).?.link.uri);
    }
}

test "an open Activity group follows its growing head and closes the old head" {
    var window: Window = .{};
    defer window.deinit();
    const target: Key = .{ .position = 201 };
    try window.append(&.{
        .{ .key = .{ .position = 200 }, .text = .{ .bytes = "first\n" }, .joins_group = true },
        .{ .key = target, .text = .{ .bytes = "target\n" }, .joins_group = true },
    });
    try window.openGroupContaining(target);
    for (0..80) |i| {
        const previous: Key = .{ .position = 200 - @as(u64, @intCast(i)) };
        const head: Key = .{ .position = previous.position - 1 };
        try window.prepend(&.{.{ .key = head, .text = .{ .bytes = "earlier\n" }, .joins_group = true }});
        try window.openGroupContaining(target);
        try testing.expectEqual(@as(?Key, target), window.openGroupAt(.{ .at = .{ .key = target } }));
        try testing.expect(!window.groupOpen(previous));
        try testing.expect(window.groupOpen(head));
    }
}

test "a staged page keeps open only the group its anchored row sits in while that group is open" {
    var window: Window = .{};
    defer window.deinit();
    const head: Key = .{ .position = 10 };
    const member: Key = .{ .position = 11 };
    const alone: Key = .{ .position = 12 };
    try window.append(&.{
        .{ .key = head, .text = .{ .bytes = "head\n" }, .joins_group = true },
        .{ .key = member, .text = .{ .bytes = "member\n" }, .joins_group = true },
        .{ .key = alone, .text = .{ .bytes = "alone\n" } },
    });
    const Case = struct { name: []const u8, anchor: Feed.Anchor, open: bool, want: ?Key };
    const cases = [_]Case{
        .{ .name = "following the end keeps nothing open", .anchor = .end, .open = true, .want = null },
        .{ .name = "a pin in an open group keeps it open", .anchor = .{ .at = .{ .key = member, .line = 2 } }, .open = true, .want = member },
        .{ .name = "a pin on an open group's head keeps it open", .anchor = .{ .at = .{ .key = head } }, .open = true, .want = head },
        .{ .name = "a pin in a closed group keeps nothing open", .anchor = .{ .at = .{ .key = member } }, .open = false, .want = null },
        .{ .name = "a pin outside any group keeps nothing open", .anchor = .{ .at = .{ .key = alone } }, .open = true, .want = null },
        .{ .name = "a pin on a row the window no longer holds keeps nothing open", .anchor = .{ .at = .{ .key = .{ .position = 99 } } }, .open = true, .want = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        if (window.groupOpen(head) != case.open) try window.toggleGroup(head);
        try testing.expectEqual(case.want, window.openGroupAt(case.anchor));
    }
}

test "feed_window items: the keys step over drawn rows, a closed run is one item, and each item names what opening it acts on" {
    const fold = @import("tool_fold.zig");
    var read: viewport.Sized(256, true) = .{};
    try read.append(fold.heading_marker);
    try read.append("Read the project configuration file\n");
    try read.prepare();
    var build: viewport.Sized(256, true) = .{};
    try build.append(fold.heading_marker);
    try build.append("Run zig build\n");
    try build.prepare();
    var lone: viewport.Sized(256, true) = .{};
    try lone.append(fold.heading_marker);
    try lone.append("Edit b.zig\n");
    try lone.prepare();
    const entries = [_]Entry{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&build), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
        .{ .key = .{ .position = 50 }, .text = Text.fromDocument(&lone), .tight = true, .at = 180 },
    };
    var window: Window = .{};
    defer window.deinit();
    try window.append(&entries);
    const at = struct {
        fn key(position: u64) Key {
            return .{ .position = position };
        }
    }.key;
    const Step = struct { from: ?u64, step: Window.ItemStep, to: ?u64 };
    for ([_]Step{
        .{ .from = null, .step = .newest, .to = 50 },
        .{ .from = 30, .step = .newest, .to = 50 },
        .{ .from = null, .step = .previous, .to = 50 },
        .{ .from = 50, .step = .previous, .to = 40 },
        .{ .from = 40, .step = .previous, .to = 20 },
        .{ .from = 20, .step = .previous, .to = 10 },
        .{ .from = 10, .step = .previous, .to = null },
        .{ .from = 20, .step = .next, .to = 40 },
        .{ .from = 50, .step = .next, .to = null },
        .{ .from = 99, .step = .next, .to = 50 },
    }) |case| {
        const got = window.item(if (case.from) |from| at(from) else null, case.step);
        try testing.expectEqual(case.to, if (got) |key| key.position else null);
    }
    try testing.expectEqualDeep(Window.Act{ .group = at(20) }, window.itemAct(at(20)).?.act);
    try testing.expect(!window.itemAct(at(20)).?.open);
    try testing.expectEqual(null, window.itemAct(at(30)));
    try testing.expectEqualDeep(Window.Act{ .tool = at(50) }, window.itemAct(at(50)).?.act);
    try testing.expect(!window.itemAct(at(50)).?.open);
    try testing.expectEqual(null, window.itemAct(at(40)));
    const heading: Window.Spot = .{ .key = at(20), .group = true };
    const first: Window.Spot = .{ .key = at(20) };
    try testing.expectEqualDeep(heading, window.spot(.{ .key = at(10) }, .next).?);
    try testing.expectEqualDeep(heading, window.spot(.{ .key = at(40) }, .previous).?);
    try testing.expectEqualDeep(Window.Spot{ .key = at(40) }, window.spot(heading, .next).?);
    try window.toggleGroup(at(20));
    try testing.expectEqualDeep(first, window.spot(heading, .next).?);
    try testing.expectEqualDeep(heading, window.spot(first, .previous).?);
    try testing.expectEqualDeep(Window.Act{ .tool = at(20) }, window.spotAct(first).?.act);
    try testing.expectEqualDeep(Window.Act{ .group = at(20) }, window.spotAct(heading).?.act);
    try testing.expectEqual(@as(?u64, 30), window.item(at(20), .next).?.position);
    try testing.expect(window.itemAct(at(20)).?.open);
    try testing.expectEqualDeep(Window.Act{ .tool = at(30) }, window.itemAct(at(30)).?.act);
    _ = try window.showTool(at(50), true, .{}, Text.fromDocument(&lone), .{}, &.{}, 1);
    try testing.expect(window.itemAct(at(50)).?.open);
    var parted: viewport.Sized(256, true) = .{};
    try parted.append(fold.heading_marker ++ "Edit b.zig\n" ++ "▸ Input\n" ++ "▸ Output\n");
    try parted.prepare();
    const input_at = std.mem.indexOf(u8, Text.fromDocument(&parted).bytes, "▸ Input").?;
    const output_at = std.mem.indexOf(u8, Text.fromDocument(&parted).bytes, "▸ Output").?;
    const part = struct {
        fn of(side: tool_fold.Side) View.Collapsed {
            return .{ .position = 50, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .part = side };
        }
    }.of;
    const Spot = Window.Spot;
    const SpotStep = struct { from: ?Spot, step: Window.ItemStep, to: ?Spot };
    const both = [_]MessageTarget{ .{ .offset = input_at, .target = part(.input) }, .{ .offset = output_at, .target = part(.output) } };
    _ = try window.showTool(at(50), true, .{}, Text.fromDocument(&parted), .{}, &both, 1);
    for ([_]SpotStep{
        .{ .from = null, .step = .newest, .to = .{ .key = at(50) } },
        .{ .from = .{ .key = at(40) }, .step = .next, .to = .{ .key = at(50) } },
        .{ .from = .{ .key = at(50) }, .step = .next, .to = .{ .key = at(50), .part = .input } },
        .{ .from = .{ .key = at(50), .part = .input }, .step = .next, .to = .{ .key = at(50), .part = .output } },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .next, .to = null },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .previous, .to = .{ .key = at(50), .part = .input } },
        .{ .from = .{ .key = at(50), .part = .input }, .step = .previous, .to = .{ .key = at(50) } },
        .{ .from = .{ .key = at(50) }, .step = .previous, .to = .{ .key = at(40) } },
    }) |case| try testing.expectEqualDeep(case.to, window.spot(case.from, case.step));
    try testing.expectEqual(window.entries[window.indexOf(at(50)).?].offset + output_at, window.partLine(at(50), .output).?.offset);
    _ = try window.showTool(at(50), true, .{}, Text.fromDocument(&parted), .{}, both[1..], 1);
    try window.append(&.{.{ .key = at(60), .text = .{ .bytes = "after\n" }, .at = 190 }});
    for ([_]SpotStep{
        .{ .from = .{ .key = at(50) }, .step = .next, .to = .{ .key = at(50), .part = .output } },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .previous, .to = .{ .key = at(50) } },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .next, .to = .{ .key = at(60) } },
        .{ .from = .{ .key = at(60) }, .step = .previous, .to = .{ .key = at(50), .part = .output } },
        .{ .from = .{ .key = at(50), .part = .input }, .step = .next, .to = .{ .key = at(50), .part = .output } },
    }) |case| try testing.expectEqualDeep(case.to, window.spot(case.from, case.step));
}

test "feed_window a step's later lines sit under its words only when its step row draws" {
    const fold = @import("tool_fold.zig");
    var short: viewport.Sized(512, true) = .{};
    try short.append(fold.heading_marker ++ "Edit b.zig\n" ++ fold.output_marker ++ "  edited\n");
    try short.prepare();
    var long: viewport.Sized(512, true) = .{};
    try long.append(fold.heading_marker ++ "Edit " ++ @as([step_heading_limit]u8, @splat('b')) ++ "\n" ++ fold.output_marker ++ "  edited\n");
    try long.prepare();
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{
        .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&short), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&long), .tight = true, .at = 115, .joins_group = true },
        .{ .key = .{ .position = 40 }, .text = Text.fromDocument(&short), .tight = true, .at = 120 },
    });
    try window.toggleGroup(.{ .position = 20 });
    const layout: viewport.Layout = .{ .width = 60, .method = .unicode };
    for ([_]struct { key: u64, inset: u16 }{ .{ .key = 20, .inset = marker_cells }, .{ .key = 30, .inset = 0 }, .{ .key = 40, .inset = 0 } }) |case| {
        const entry = window.entries[window.indexOf(.{ .position = case.key }).?];
        try testing.expectEqual(@as(u16, 0), window.lineInset(entry.offset, layout, .{}));
        try testing.expectEqual(case.inset, window.lineInset(window.document.lineEnd(entry.offset) + 1, layout, .{}));
    }
}

test "feed_window pins an open tool's heading and part label over the top rows once its part runs past them" {
    const fold = @import("tool_fold.zig");
    const out = fold.output_marker;
    const key: Key = .{ .position = 10 };
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{testEntry(10, "tool")});
    var prepared: viewport.Sized(512, true) = .{};
    try prepared.append(fold.heading_marker ++ "Run tests\n" ++ out ++ "  Output\n" ++ out ++ "  one\n" ++ out ++ "  two\n" ++ out ++ "  three\n" ++ out ++ "  four\n" ++ out ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ " show less\n");
    try prepared.prepare();
    const mark = std.mem.indexOf(u8, prepared.text(), "┄").?;
    const part: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .part = .output };
    _ = try window.showTool(key, true, .{ .output = true }, Text.fromDocument(&prepared), .{}, &.{.{ .offset = mark, .target = part }}, 1);
    const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
    _ = window.heights(layout);
    const text = window.document.text();
    try testing.expectEqual(@as(u2, 0), window.rowsWith(.{ .first = 0, .line = 1 }, layout, .{}).pin.count);
    var rows = window.rowsWith(.{ .first = 0, .line = 3 }, layout, .{});
    try testing.expectEqual(@as(u2, 2), rows.pin.count);
    const heading = rows.next().?.?.offset;
    try testing.expectEqual(window.entries[0].offset, heading);
    try testing.expectEqual(key, window.pointAt(heading).?.key.item());
    const label = rows.next().?.?.offset;
    try testing.expect(std.mem.indexOf(u8, text[label..window.document.lineEnd(label)], "Output") != null);
    const below = rows.next().?.?.offset;
    try testing.expect(std.mem.indexOf(u8, text[below..window.document.lineEnd(below)], "four") != null);
    try testing.expect(window.messageAt(window.pointAt(label).?) == null);
    const control = rows.next().?.?.offset;
    try testing.expect(std.mem.indexOf(u8, text[control..window.document.lineEnd(control)], "show less") != null);
    try testing.expectEqualDeep(part, window.messageAt(window.pointAt(control).?).?);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen: TestScreen = .{};
    const target = screen.window(30, 4);
    try window.drawWith(.{ .first = 0, .line = 3 }, target, false, .{}, .{}, .{}, arena.allocator());
    var storage: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, screen.row(0, &storage), "Run tests") != null);
    try testing.expect(std.mem.indexOf(u8, screen.row(1, &storage), "Output") != null);
    try testing.expect(std.mem.indexOf(u8, screen.row(2, &storage), "four") != null);
}

test "feed_window pins a sent message opened in place by its first line, marked at its bubble's edge" {
    const TerminalText = @import("TerminalText.zig");
    const key: Key = .{ .position = 10 };
    var window: Window = .{};
    defer window.deinit();
    var prepared: viewport.Sized(512, true) = .{};
    try prepared.append(TerminalText.user_message_on ++ "first\nsecond\nthird\nfourth\n" ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ " show less" ++ TerminalText.user_message_off ++ "\n");
    try prepared.prepare();
    const mark = std.mem.indexOf(u8, prepared.text(), "┄").?;
    const target: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } } };
    try window.append(&.{.{ .key = key, .text = Text.fromDocument(&prepared), .messages = &.{.{ .offset = mark, .target = target }} }});
    try window.tools.set(key, .{ .open = true });
    const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
    _ = window.heights(layout);
    try testing.expectEqual(@as(u2, 0), window.rowsWith(.{ .first = 0, .line = 0, .row = 1 }, layout, .{}).pin.count);
    var rows = window.rowsWith(.{ .first = 0, .line = 2 }, layout, .{});
    try testing.expectEqual(@as(u2, 1), rows.pin.count);
    try testing.expectEqual(viewport.Position{ .offset = window.entries[0].offset, .row = 1 }, rows.next().?.?);
    try testing.expectEqualDeep(target, window.messageAt(rows.pin.caret_target.?).?);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen: TestScreen = .{};
    const drawn = screen.window(30, 3);
    try window.drawWith(.{ .first = 0, .line = 2 }, drawn, true, .{}, .{ .user_band = .{ .index = 61 }, .quiet = .{ .index = 63 } }, .{ .unicode = true }, arena.allocator());
    var storage: [256]u8 = undefined;
    const top = screen.row(0, &storage);
    try testing.expect(std.mem.indexOf(u8, top, "▾") != null);
    try testing.expect(std.mem.indexOf(u8, top, "first") != null);
    try testing.expect(std.mem.indexOf(u8, screen.row(1, &storage), "fourth") != null);
}

test "feed_window pins the first step of an open run by its own heading row, below the run's header" {
    const fold = @import("tool_fold.zig");
    const out = fold.output_marker;
    var read: viewport.Sized(512, true) = .{};
    try read.append(fold.heading_marker ++ "Read a.zig\n" ++ out ++ "  Output\n" ++ out ++ "  one\n" ++ out ++ "  two\n" ++ out ++ "  three\n" ++ out ++ "  four\n");
    try read.prepare();
    var edit: viewport.Sized(256, true) = .{};
    try edit.append(fold.heading_marker ++ "Edit b.zig\n");
    try edit.prepare();
    const read_key: Key = .{ .position = 20 };
    var window: Window = .{};
    defer window.deinit();
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = read_key, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&edit), .tight = true, .at = 125, .joins_group = true },
    });
    try window.toggleGroup(read_key);
    try window.tools.set(read_key, .{ .open = true });
    const layout: viewport.Layout = .{ .width = 40, .method = .unicode };
    _ = window.heights(layout);
    const top: Feed.Visible = .{ .first = 1, .line = 3 };
    var rows = window.rowsWith(top, layout, .{});
    try testing.expectEqual(@as(u2, 2), rows.pin.count);
    try testing.expectEqual(viewport.Position{ .offset = window.entries[1].offset, .row = 1 }, rows.next().?.?);
    try testing.expect(window.toolOpenAt(rows.pin.rows[0], layout, .{}));
    var drawn = window.rowsWith(top, layout, .{});
    var row: u32 = 0;
    while (drawn.next()) |position| : (row += 1) try testing.expectEqualDeep(position, window.positionAtWith(top, row, layout, .{}));
    try testing.expectEqual(@as(u2, 0), window.rowsWith(.{ .first = 1, .line = 5 }, layout, .{}).pin.count);
}

test "feed_window pins a later piece of an open tool or message by the lines it carries, which it never draws as its own" {
    const fold = @import("tool_fold.zig");
    const TerminalText = @import("TerminalText.zig");
    const out = fold.output_marker;
    const reset = "\x1b[0m" ++ TerminalText.body_off;
    const carried_tool = reset ++ fold.heading_marker ++ "Run tests\n" ++ out ++ "  Output\n";
    const carried_message = reset ++ TerminalText.user_message_resume ++ "first\n";
    const cases = [_]struct { body: []const u8, head: []const u8, pinned: []const []const u8 }{
        .{ .body = out ++ "  five\n" ++ out ++ "  six\n" ++ out ++ "  seven\n" ++ out ++ "  eight\n", .head = carried_tool, .pinned = &.{ "Run tests", "Output" } },
        .{ .body = TerminalText.user_message_resume ++ "five\nsix\nseven\neight\n", .head = carried_message, .pinned = &.{"first"} },
    };
    for (cases) |case| for ([_]bool{ true, false }) |terminated| {
        const item: Key = .{ .position = 10 };
        var prepared: viewport.Sized(512, true) = .{};
        try prepared.append(if (terminated) case.body else case.body[0 .. case.body.len - 1]);
        const text = try Text.finishPiece(&prepared, case.head);
        var window: Window = .{};
        defer window.deinit();
        try window.append(&.{.{ .key = .{ .position = 10, .piece = 1 }, .text = text, .pieces = 3 }});
        try window.tools.set(item, .{ .open = true });
        const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
        try testing.expectEqual(@as(usize, 4), window.heights(layout)[0].lines.len);
        const rows = window.rowsWith(.{ .first = 0, .line = 1 }, layout, .{});
        try testing.expectEqual(@as(u2, @intCast(case.pinned.len)), rows.pin.count);

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var screen: TestScreen = .{};
        try window.drawWith(.{ .first = 0, .line = 1 }, screen.window(30, 6), false, .{}, .{}, .{ .unicode = true }, arena.allocator());
        var storage: [256]u8 = undefined;
        for (case.pinned, 0..) |words, row| try testing.expect(std.mem.indexOf(u8, screen.row(@intCast(row), &storage), words) != null);
        const below = screen.row(@intCast(case.pinned.len), &storage);
        try testing.expect(std.mem.indexOf(u8, below, if (case.pinned.len == 2) "eight" else "seven") != null);
        for (case.pinned.len + 1..6) |row| try testing.expect(std.mem.indexOf(u8, screen.row(@intCast(row), &storage), case.pinned[0]) == null);

        var pinned: Window.PinnedText = .{};
        var cursor = rows;
        for (0..case.pinned.len + 1) |row| {
            const position = cursor.next().?.?;
            try testing.expectEqual(item, window.pointAt(position.offset).?.key.item());
            cursor.recordPin(&pinned, row, position, screen.cells[row * 30 ..][0..30]);
        }
        const pin = pinned.at(0).?;
        try testing.expect(pinned.at(case.pinned.len) == null);
        try window.prepend(&.{testEntry(1, "earlier")});
        const key = window.entries[1].key;
        const from = TextSpot.point(window.offsetOf(.{ .key = key, .offset = @intCast(pin.lines[0].from) }).?);
        const to = TextSpot.point(window.document.lineEnd(window.offsetOf(.{ .key = key, .offset = pin.body.? }).?));
        const normal = window.selection(null, .point(0), null, .point(window.document.length)).?;
        var columns: [30]bool = undefined;
        const row: selecting.RowFor(@TypeOf(window.document)) = .{ .document = &window.document, .cells = screen.cells[0..30], .line = .{ .offset = from.start }, .carried = pinned.carried(0) };
        normal.covered(row, null, &columns);
        try testing.expect(std.mem.indexOfScalar(bool, &columns, true) == null);
        const selected = window.selection(pin, from, null, to).?;
        const copy = try window.extractSelection(arena.allocator(), selected, layout, .{}, .clipboard);
        try testing.expectEqualStrings(if (case.pinned.len == 2) "Run tests\n  Output\n  eight" else "first\nseven", copy.text.bytes);
        try window.replace(key, text);
        try testing.expect(window.selection(pin, from, null, to) == null);
        window.trim(0, 1);
        try testing.expect(window.selection(pin, from, null, to) == null);
    };
}

test "feed_window pins bound text before and after their exposed body in source order" {
    const fold = @import("tool_fold.zig");
    const out = fold.output_marker;
    const body = out ++ "  five\n" ++ out ++ "  six\n" ++ out ++ "  seven\n" ++ out ++ "  eight\n" ++ out ++ "  nine\n";
    const lead = fold.heading_marker ++ "Run tests\n" ++ out ++ "  Output\n";
    const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |first_carried| for ([_]bool{ true, false }) |last_carried| {
        var window: Window = .{};
        defer window.deinit();
        var pins: [2]Window.PinnedText = @splat(.{});
        var hits: [2]TextSpot = undefined;
        for ([_]bool{ first_carried, last_carried }, 0..) |carried, i| {
            var doc: viewport.Sized(512, true) = .{};
            try doc.append(if (carried) body else lead ++ body);
            const text = try Text.finishPiece(&doc, if (carried) "\x1b[0m" ++ @import("TerminalText.zig").body_off ++ lead else "");
            const key: Key = .{ .position = i + 1, .piece = @intFromBool(carried) };
            try window.append(&.{.{ .key = key, .text = text, .pieces = if (carried) 2 else 1 }});
            try window.tools.set(key.item(), .{ .open = true });
            _ = window.heights(layout);
            const visible: Feed.Visible = .{ .first = i, .line = if (carried) 1 else 3 };
            var screen: TestScreen = .{};
            try window.drawWith(visible, screen.window(30, 4), false, .{}, .{}, .{}, arena.allocator());
            var rows = window.rowsWith(visible, layout, .{});
            try testing.expectEqual(2, rows.pin.count);
            for (0..3) |y| {
                const position = rows.next().?.?;
                rows.recordPin(&pins[i], y, position, screen.cells[y * 30 ..][0..30]);
            }
            const at = window.entries[i].offset + pins[i].lines[0].from + 2;
            hits[i] = .{ .start = at, .end = at + 1 };
        }
        const earlier = TextSpot.point(std.mem.indexOf(u8, window.document.text(), "six").?);
        for ([_]bool{ true, false }) |reverse| {
            const a: usize = @intFromBool(reverse);
            const b = 1 - a;
            const both = window.selection(pins[a], hits[a], pins[b], hits[b]).?;
            const within = if (reverse) window.selection(pins[0], hits[0], null, earlier).? else window.selection(null, earlier, pins[0], hits[0]).?;
            for ([_]selecting.Format{ .clipboard, .quote }) |format| {
                const across = try window.extractSelection(arena.allocator(), both, layout, .{}, format);
                try testing.expectEqualStrings("n tests\n  Output\n  eight\n  nine\nRun", across.text.bytes);
                const same = try window.extractSelection(arena.allocator(), within, layout, .{}, format);
                try testing.expectEqualStrings("six\n  seven\nRun", same.text.bytes);
            }
        }
    };
}

test "error copy snapshots follow splice, replacement and trim atomically" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.initEmpty();
    defer window.deinit();
    const failure: View.ErrorCopy = .{ .session = "k7m2qx".*, .explanation = @import("failure_presentation.zig").legacy(.{ .legacy_code = "retry_exhausted" }) };
    var middle = testEntry(20, "middle");
    middle.error_copy = failure;
    try window.append(&.{testEntry(30, "last")});
    const revision = window.revision;
    window.tools.allocator = testing.failing_allocator;
    try testing.expectError(error.WindowFull, window.prepend(&.{middle}));
    window.tools.allocator = testing.allocator;
    try testing.expectEqual(revision, window.revision);
    try testing.expectEqualStrings("last\n", window.document.text());
    try testing.expectEqual(0, window.errors.count());
    try window.prepend(&.{middle});
    var first = testEntry(10, "first");
    first.error_copy = failure;
    try window.prepend(&.{first});
    try window.replace(middle.key, .{ .bytes = "edited" });
    try testing.expectEqualDeep(failure, window.errors.get(middle.key).?);
    try testing.expectEqual(2, window.errors.count());
    try testing.expectEqualDeep(failure, window.errorAt(.{ .key = middle.key, .offset = 0 }).?);
    try testing.expect(window.errorAt(.{ .key = middle.key, .offset = 1 }) == null);
    const snapshot = window.errors.get(first.key).?;
    window.trim(1, 1);
    try testing.expect(!window.errors.contains(first.key));
    try testing.expectEqualDeep(failure, snapshot);
    try testing.expectEqualDeep(failure, window.errors.get(middle.key).?);
    try window.splice(0, 1, &.{testEntry(20, "replacement")});
    try testing.expectEqual(0, window.errors.count());
    try window.append(&.{.{ .key = .{ .position = 40 }, .text = .{ .bytes = "last" }, .error_copy = failure }});
    window.trim(0, 1);
    try testing.expectEqual(0, window.errors.count());
}

test "timer failures keep individual copy targets and count only resident links on the latest row" {
    var window: Window = .{};
    defer window.deinit();
    var entries: [3]Entry = undefined;
    for (&entries, 1..) |*entry, n| {
        entry.* = testEntry(n * 7, "Timer update failed\n");
        entry.text.method = .wcwidth;
        entry.ended_turn = n;
        entry.error_copy = .{
            .session = "k7m2qx".*,
            .previous_failure = if (n == 1) null else (n - 1) * 7,
            .explanation = @import("failure_presentation.zig").describe(.{
                .subject = .{ .model = .{ .operation = n, .attempt = 1 } },
                .observed_at = 1,
                .evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered } },
            }, .{ .timer_update = true }),
        };
    }
    try window.append(entries[1..]);
    try testing.expectEqual(2, window.errors.get(window.entries[1].key).?.failed_updates);
    try window.prepend(entries[0..1]);
    var feed: Feed = .{};
    for (entries, 0..) |entry, i| {
        const refresh = window.nextRowRefresh(.unicode, false).?;
        var exact = entry;
        exact.text.method = .unicode;
        exact.error_copy.?.previous_failure = null;
        try window.refreshRows(i, refresh, (&exact)[0..1], &feed, test_layout, .{});
        try testing.expectEqual(3, window.errors.get(entries[2].key).?.failed_updates);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var screen: TestScreen = .{};
    _ = window.heights(.{ .width = 80, .method = .unicode });
    try window.drawWith(.{ .first = 0 }, screen.window(80, 8), false, .{}, .{}, .{}, arena.allocator());
    var storage: [1024]u8 = undefined;
    var copies: usize = 0;
    var counts: usize = 0;
    for (0..8) |i| {
        const line = screen.row(@intCast(i), &storage);
        if (std.mem.indexOf(u8, line, "⧉") != null) copies += 1;
        if (std.mem.indexOf(u8, line, "3 failed timer updates in this part of the conversation") != null) counts += 1;
    }
    try testing.expectEqual(3, copies);
    try testing.expectEqual(1, counts);
    for (window.entries[0..3], 1..) |entry, n| {
        var writer = std.Io.Writer.fixed(&storage);
        try window.errors.get(entry.key).?.write(&writer);
        try testing.expectEqual(n == 3, std.mem.indexOf(u8, writer.buffered(), "3 failed timer updates") != null);
        var key: [32]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, writer.buffered(), try std.fmt.bufPrint(&key, "--operation {d} ", .{n})) != null);
    }
    window.trim(0, 1);
    try testing.expectEqual(2, window.errors.get(window.entries[1].key).?.failed_updates);
    window.trim(1, 0);
    try testing.expectEqual(1, window.errors.get(window.entries[0].key).?.failed_updates);
    window.trim(1, 0);
    try window.append(&.{ entries[0], entries[2] });
    try testing.expectEqual(1, window.errors.get(window.entries[1].key).?.failed_updates);
}

test "late width refresh keeps the last partial piece pinned as the piece count changes" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.initEmpty();
    const old: Key = .{ .position = 7, .piece = 3 };
    try window.append(&.{.{ .key = old, .pieces = 4, .text = .{ .bytes = "tail", .method = .wcwidth } }});
    window.low = old;
    window.high = old;
    var anchor: Feed = .{};
    anchor.apply(.{ .pin = .{ .key = old } });
    const refresh = window.nextRowRefresh(.unicode, false).?;
    const page: @import("feed_reads.zig").Policy(Key).Page = .{ .direction = .backward, .kinds = .visible, .started_from = old, .from = old, .piece = true };
    try testing.expectEqual(refresh, window.beforeContinuation(page, .unicode).?);
    try testing.expect(window.beforeContinuation(page, .wcwidth) == null);
    try testing.expectEqual(1, refresh.firstPiece(2));
    const new: Key = .{ .position = 7, .piece = 1 };
    var rows = [_]Entry{.{ .key = new, .pieces = 2, .text = .{ .bytes = "tail", .method = .unicode } }};
    try window.refreshRows(0, refresh, &rows, &anchor, test_layout, .{});
    try testing.expectEqual(new, window.low.?);
    try testing.expectEqual(new, window.high.?);
    try testing.expectEqual(new, anchor.anchor.at.key);
    try testing.expect(window.nextRowRefresh(.unicode, false) == null);
    _ = window.heights(test_layout);
    window.bindWidth(.wcwidth);
    _ = window.heights(test_layout);
    try testing.expectEqual(test_layout.method, window.document.width_method);
}

test "late width refresh remains eligible after an image read failed" {
    const window = try testing.allocator.create(Window);
    defer testing.allocator.destroy(window);
    window.initEmpty();
    try window.append(&.{.{ .key = .{ .position = 1 }, .text = .{ .bytes = "caption", .method = .wcwidth }, .images = .{ .mode = .labelled } }});
    window.settleRefreshFailure(window.nextRowRefresh(.wcwidth, true).?, true);
    try testing.expect(window.nextRowRefresh(.wcwidth, true) == null);
    try testing.expect(window.nextRowRefresh(.unicode, true).?.reason == .width);
}

test "feed_window a 10,000-step range occupies one row, pages in either direction and closes without losing either edge" {
    var window: Window = .{};
    defer window.deinit();
    var anchor: Feed = .{};
    const range: StepRange = .{ .first = .{ .position = 4, .ordinal = 1 }, .last = .{ .position = 10003, .ordinal = 1 }, .count = 10000, .first_at = 200, .last_at = 365 };
    const head = Key.from(range.first);
    const tail = Key.from(range.last);
    try window.append(&.{ testEntry(3, "before"), Entry.summary(range), testEntry(10004, "after") });
    window.trim(1, 1);
    try testing.expectEqual(head, window.low.?);
    try testing.expectEqual(tail, window.high.?);
    try testing.expectEqual(1, window.count);
    try testing.expectEqual(1, window.document.length);
    const layout: viewport.Layout = .{ .width = 84, .method = .unicode };
    const fold = window.foldFor(0, layout, .{});
    try testing.expect(std.mem.indexOf(u8, fold.first.?.doc.text(), "10000 steps") != null);
    try testing.expectEqual(165, window.roleOf(0).first.group.seconds);
    var members: [16]Entry = undefined;
    for (&members, 0..) |*entry, i| {
        entry.* = .{ .key = .{ .position = 4 + i, .ordinal = 1 }, .text = .{ .bytes = "visible detail\n" }, .joins_group = true, .steps = .{ .member = range } };
    }
    try testing.expectEqual(members.len, window.showMembers(range, &members).?);
    try testing.expectEqual(range.count, window.roleOf(0).first.group.count);
    try testing.expectEqual(null, window.moreMembers(true));
    try testing.expectEqual(range, window.moreMembers(false).?);
    try testing.expectEqual(members[members.len - 1].key, window.high.?);
    anchor.apply(.{ .pin = .{ .key = members[5].key } });
    window.trim(4, 2);
    try testing.expect(window.roleOf(0) == .member);
    try testing.expectEqual(range, window.moreMembers(true).?);
    try testing.expectEqual(range, window.moreMembers(false).?);
    try window.collapse(range, &anchor);
    try testing.expectEqual(head, anchor.anchor.at.key);
    try testing.expectEqual(head, window.low.?);
    try testing.expectEqual(tail, window.high.?);
    try testing.expectEqual(1, window.count);
    try testing.expectEqual(1, window.document.length);
    const newer: Entry = .{ .key = .{ .position = 10004 }, .text = .{ .bytes = "latest step\n" }, .at = 400, .joins_group = true, .steps = .single };
    try testing.expectEqual(.joined, try window.extendGroup(newer, false, &anchor));
    try testing.expectEqual(10001, window.roleOf(0).first.group.count);
    try testing.expectEqual(null, window.showMembers(range, &members));
    try testing.expectEqual(head, window.entries[0].key);
    try testing.expectEqual(1, window.projected.count());
    window.trim(1, 0);
    try testing.expectEqual(0, window.projected.count());
}

test "feed_window both boundary items keep their group across piece eviction" {
    const range: StepRange = .{ .first = .{ .position = 2, .ordinal = 0 }, .last = .{ .position = 1026, .ordinal = 0 }, .first_at = 1, .last_at = 1025, .count = 1025 };
    for ([_]u64{ 2, 500, 1026 }) |position| {
        var window: Window = .{};
        defer window.deinit();
        const start: Entry = .{ .key = .{ .position = position }, .text = .{ .bytes = "first part\n" }, .pieces = 2, .joins_group = true, .steps = .{ .member = range } };
        try window.append(&.{start});
        try testing.expectEqual(range, window.moreMembers(false).?);
        const part: Entry = .{ .key = .{ .position = position, .piece = 1 }, .text = .{ .bytes = "last part\n" }, .pieces = 2, .joins_group = true, .steps = .{ .member = window.moreMembers(false).? } };
        try window.append(&.{part});
        window.trim(1, 0);
        try testing.expectEqual(range, window.moreMembers(true).?);
        try testing.expectEqual(position == range.last.position, window.moreMembers(false) == null);
        try window.prepend(&.{start});
        try testing.expectEqual(position == range.first.position, window.moreMembers(true) == null);
        if (position == range.first.position) try testing.expectEqual(range.count, window.roleOf(0).first.group.count);
    }
}

test "feed_window a split tool stays visible and counts once when adjacent steps arrive from either side" {
    for ([_]bool{ false, true }) |backward| {
        var window: Window = .{};
        defer window.deinit();
        const first: Entry = .{ .key = .{ .position = 2, .ordinal = 1 }, .text = .{ .bytes = "first\n" }, .at = 11, .joins_group = true, .steps = .single };
        const second: Entry = .{ .key = .{ .position = 4, .ordinal = 1 }, .text = .{ .bytes = "second\n" }, .at = 21, .joins_group = true, .steps = .single };
        var head = if (backward) second else first;
        head.pieces = 2;
        var tail = head;
        tail.key.piece = 1;
        tail.text = .{ .bytes = "detail\nlast line\n" };
        var anchor: Feed = .{};
        try window.append(&.{head});
        try testing.expectEqual(.separate, try window.extendGroup(tail, false, &anchor));
        try window.append(&.{tail});
        anchor.apply(.{ .pin = .{ .key = tail.key, .line = 1 } });
        if (!backward) window.trim(1, 0);
        const pin = anchor.anchor;
        const adjacent = if (backward) first else second;
        try testing.expectEqual(.separate, try window.extendGroup(testEntry(3, "message\n"), backward, &anchor));
        try testing.expectEqual(.expand, try window.extendGroup(adjacent, backward, &anchor));
        try testing.expectEqualDeep(pin, anchor.anchor);
        const range = window.moreMembers(backward).?;
        try testing.expectEqual(StepRange{ .first = first.key.address(), .last = second.key.address(), .first_at = 11, .last_at = 21, .count = 2 }, range);
        try testing.expect(window.groupOpen(tail.key));
        if (backward) try testing.expect(window.groupOpen(head.key));
        try window.collapse(range, &anchor);
        try testing.expectEqual(first.key, anchor.anchor.at.key);
        const third: Entry = .{ .key = .{ .position = 6, .ordinal = 1 }, .text = .{ .bytes = "third\n" }, .at = 31, .joins_group = true, .steps = .single };
        try testing.expectEqual(.joined, try window.extendGroup(third, false, &anchor));
        try testing.expectEqual(1, window.count);
        const heading = window.foldFor(0, .{ .width = 40, .method = .unicode }, .{});
        try testing.expectEqualStrings("✓ 3 steps · 20s", std.mem.trimEnd(u8, heading.first.?.doc.text(), "\n"));
    }
}

test "feed_window a live batch extends an open group without skipping newly published details" {
    var window: Window = .{};
    defer window.deinit();
    var anchor: Feed = .{};
    const range: StepRange = .{ .first = .{ .position = 3, .ordinal = 1 }, .last = .{ .position = 3, .ordinal = 2 }, .first_at = 5, .last_at = 6, .count = 2 };
    try window.append(&.{
        .{ .key = .from(range.first), .text = .{ .bytes = "one\n" }, .joins_group = true, .steps = .{ .member = range } },
        .{ .key = .from(range.last), .text = .{ .bytes = "two\n" }, .joins_group = true, .steps = .{ .member = range } },
    });
    anchor.apply(.{ .pin = .{ .key = .from(range.last) } });
    window.high = .from(range.last);
    window.at_end = true;
    const more: StepRange = .{ .first = .{ .position = 6, .ordinal = 1 }, .last = .{ .position = 6, .ordinal = 1024 }, .first_at = 8, .last_at = 8, .count = 1024 };
    try testing.expectEqual(.expand, try window.extendGroup(.summary(more), false, &anchor));
    window.settle(.forward, false, .{ .complete = false, .low = null, .high = .from(more.last), .at_start = false, .at_end = true });
    try testing.expectEqual(Key.from(range.last), anchor.anchor.at.key);
    try testing.expectEqual(Key.from(range.last), window.high.?);
    try testing.expect(!window.at_end);
    try testing.expectEqual(1026, window.roleOf(0).first.group.count);
    const joined = window.moreMembers(false).?;
    try testing.expectEqual(more.last, joined.last);
    try window.collapse(joined, &anchor);
    try testing.expectEqual(1, window.count);
    try testing.expectEqual(Key.from(more.last), window.high.?);
    try testing.expectEqual(1026, window.roleOf(0).first.group.count);
}

test "feed_window an idle fill settles at a margin ending in a gap" {
    var window: Window = .{};
    defer window.deinit();
    for (1..6) |i| try window.append(&.{testEntry(i, "a\n")});
    window.at_start = true;
    window.at_end = true;
    var anchor: Feed = .{};
    anchor.apply(.{ .pin = .{ .key = .{ .position = 1 } } });
    window.retainViewport(&anchor, 4, test_layout, .{});
    try testing.expect(anchor.need(window.heights(test_layout), 4, window.edges()) == .none);
}

test "feed_window falling back onto a summary never opens empty details" {
    var window: Window = .{};
    defer window.deinit();
    const range: StepRange = .{ .first = .{ .position = 1, .ordinal = 0 }, .last = .{ .position = 11, .ordinal = 0 }, .first_at = 1, .last_at = 11, .count = 11 };
    try window.append(&.{Entry.summary(range)});
    try window.openGroupContaining(.from(range.first));
    try testing.expect(!window.roleOf(0).first.open);
    try testing.expect(!window.groupOpen(.from(range.first)));
}

test "feed_window open steps reload from either side after eviction until explicitly collapsed" {
    const range: StepRange = .{ .first = .{ .position = 2, .ordinal = 0 }, .last = .{ .position = 3, .ordinal = 0 }, .first_at = 1, .last_at = 11, .count = 2 };
    const members = [_]Entry{
        .{ .key = .from(range.first), .text = .{ .bytes = "first\n" }, .joins_group = true, .steps = .{ .member = range } },
        .{ .key = .from(range.last), .text = .{ .bytes = "last\n" }, .joins_group = true, .steps = .{ .member = range } },
    };
    for ([_]bool{ true, false }) |backward| {
        var window: Window = .{};
        defer window.deinit();
        var anchor: Feed = .{};
        try window.append(&.{ testEntry(1, "before"), Entry.summary(range), testEntry(4, "after") });
        try testing.expectEqual(2, window.showMembers(range, &members).?);
        if (backward) window.trim(3, 0) else window.trim(0, 3);
        try testing.expectEqual(.expand, try window.extendGroup(Entry.summary(range), backward, &anchor));
        try testing.expectEqual(range, window.moreMembers(backward).?);
        if (backward) try window.prepend(&members) else try window.append(&members);
        try testing.expectEqual(null, window.moreMembers(backward));
        try window.collapse(range, &anchor);
        if (backward) window.trim(1, 0) else window.trim(0, 1);
        try testing.expectEqual(.separate, try window.extendGroup(Entry.summary(range), backward, &anchor));
        try testing.expectEqual(null, window.moreMembers(backward));
    }
}

test "feed_window a reopened range keeps its full count when the Host separates steps around undrawn rows" {
    const step = struct {
        fn part(at: u64, count: u64) Entry {
            const key: Key = .{ .position = at };
            if (count == 1) return .{ .key = key, .text = .{ .bytes = "step\n" }, .at = at, .joins_group = true, .steps = .single };
            return .summary(.{ .first = key.address(), .last = .{ .position = at + count - 1, .ordinal = 0 }, .first_at = at, .last_at = at + count - 1, .count = count });
        }
    }.part;
    for ([_]u64{ 1, 2 }) |left| for ([_]u64{ 1, 2 }) |right| for ([_]bool{ true, false }) |backward| {
        var window: Window = .{};
        defer window.deinit();
        var anchor: Feed = .{};
        const older = step(2, left);
        const newer = step(6, right);
        try window.append(&.{ testEntry(1, "before"), older });
        try testing.expectEqual(.joined, try window.extendGroup(newer, false, &anchor));
        try window.append(&.{testEntry(9, "after")});
        const range = window.stepsAt(older.key).collapsed;
        try testing.expectEqual(left + right, range.count);
        var details: [4]Entry = undefined;
        const members = details[0..range.count];
        for (members, 0..) |*entry, i| {
            const position = if (i < left) 2 + i else 6 + i - left;
            entry.* = step(position, 1);
            entry.steps = .{ .member = range };
        }
        try testing.expectEqual(members.len, window.showMembers(range, members).?);
        if (backward) window.trim(members.len + 1, 0) else window.trim(0, members.len + 1);
        const incoming = if (backward) newer else older;
        try testing.expectEqual(.expand, try window.extendGroup(incoming, backward, &anchor));
        try testing.expectEqual(range, window.moreMembers(backward).?);
        if (backward) try window.prepend(members) else try window.append(members);
        const heading = window.roleOf(window.indexOf(older.key).?).first;
        try testing.expect(heading.open);
        try testing.expectEqual(range.count, heading.group.count);
        try window.collapse(range, &anchor);
        if (backward) window.trim(1, 0) else window.trim(0, 1);
        try testing.expectEqual(.separate, try window.extendGroup(incoming, backward, &anchor));
    };
}

test "feed_window an evicted open range grows on a detached scan and survives a reveal of just its last batch" {
    var window: Window = .{};
    defer window.deinit();
    var anchor: Feed = .{};
    const old: StepRange = .{ .first = .{ .position = 2, .ordinal = 0 }, .last = .{ .position = 4, .ordinal = 0 }, .count = 2, .first_at = 1, .last_at = 2 };
    const more: StepRange = .{ .first = .{ .position = 6, .ordinal = 1 }, .last = .{ .position = 6, .ordinal = 3 }, .count = 3, .first_at = 3, .last_at = 3 };
    const all = Steps.join(old, more);
    try window.append(&.{ testEntry(1, "before"), .{ .key = .from(old.first), .text = .{ .bytes = "first\n" }, .steps = .{ .member = old } } });
    window.observeTail(old, false);
    window.trim(0, 1);
    window.observeTail(more, true);
    try testing.expectEqual(.expand, try window.extendGroup(.summary(old), false, &anchor));
    try testing.expectEqual(all, window.moreMembers(false).?);
    window.beginReveal();
    const last = Key.from(more.last);
    try window.append(&.{.{ .key = last, .text = .{ .bytes = "last\n" }, .steps = .{ .member = more } }});
    try testing.expectEqual(all, window.moreMembers(true).?);
    try testing.expectEqual(null, window.moreMembers(false));
    try window.collapse(window.stepsAt(last).member, &anchor);
    try testing.expectEqual(all, window.stepsAt(.from(old.first)).collapsed);
}
