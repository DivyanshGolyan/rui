const std = @import("std");
const tool_presentation = @import("tool_presentation.zig");
const tool_fold = @import("tool_fold.zig");
const vaxis = @import("vaxis");
const unicode = @import("terminal_unicode");
const viewport = @import("ConversationViewport.zig");
const View = @import("session_view.zig");
const keymap = @import("keymap.zig");
const feed_tools = @import("feed_tools.zig");
const input_media = @import("input_media.zig");
const Say = @import("marks.zig").Say;

pub const Key = struct {
    position: u64,
    ordinal: u64 = 0,
    /// Which piece of a long item's text the row holds: 0 for its first, or only, piece.
    piece: u32 = 0,

    pub fn order(a: Key, b: Key) std.math.Order {
        const primary = std.math.order(a.position, b.position);
        if (primary != .eq) return primary;
        const secondary = std.math.order(a.ordinal, b.ordinal);
        return if (secondary == .eq) std.math.order(a.piece, b.piece) else secondary;
    }

    /// The item the row shows, whichever piece of it the row holds: what opens, folds and reads from the Host.
    pub fn item(key: Key) Key {
        return .{ .position = key.position, .ordinal = key.ordinal };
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
    ended_turn: ?u64 = null,
    message_key: ?[36]u8 = null,
    at: u64 = 0,
    joins_group: bool = false,
    images: Images = .{},
    /// How many pieces the item's text was cut into; the row holds piece `key.piece`.
    pieces: u32 = 1,
    /// Lines at the end of a later piece's text it does not show: the item's lines a pin holds over it.
    head_lines: u2 = 0,
};

/// Bytes of the last `lines` lines of `bytes`, when it holds more lines than that.
fn lastLines(bytes: []const u8, lines: u2) usize {
    if (lines == 0 or bytes.len == 0) return 0;
    var found: u2 = 0;
    var at = bytes.len - 1;
    while (at > 0) {
        at -= 1;
        if (bytes[at] != '\n') continue;
        found += 1;
        if (found == lines) return bytes.len - at - 1;
    }
    return 0;
}

/// Most image parts a row holds for the draft image store; a row's further images are counted by the read, not kept.
pub const max_row_images = 8;
/// One image a row shows: its digest names the bytes in the draft image store, and its media sizes the tile.
pub const Image = @import("tile_layout.zig").Held;
/// A row's shown images in part order, and how many image parts the row has in all (more than shown gets a "+N" mark).
/// The feed holds them so the draft image store keeps their bytes.
pub const Images = struct {
    shown: [max_row_images]Image = undefined,
    count: u8 = 0,
    total: u32 = 0,

    /// Adds a row image by the content it names and its media.
    pub fn addPart(self: *Images, reference: @import("input_parts.zig").ContentReference, media: @import("input_media.zig").Metadata) void {
        self.add(.{ .digest = reference.digest, .media = media });
    }

    pub fn add(self: *Images, image: Image) void {
        std.debug.assert(self.count < max_row_images);
        self.shown[self.count] = image;
        self.count += 1;
    }

    pub fn slice(self: *const Images) []const Image {
        return self.shown[0..self.count];
    }
};

pub const row_capacity = 32 * 1024;
pub const entry_capacity = 512;
pub const byte_capacity = 65 * 1024;
pub const Tools = feed_tools.State(Key);
/// Open tool rows (one owner of the open-set type: tool_fold.Folds).
pub const Opened = Tools.Opened;
pub const OpenParts = Tools.OpenParts;

pub const RetryOffer = @import("session_work.zig").RetryOffer;

/// A click on a fold: a group's header toggles the group, a step row toggles that step's detail.
pub const FoldHit = union(enum) { group: Key, step: Key };
/// A message the feed can reveal, as the window holds it.
pub const Said = struct {
    kind: viewport.Said,
    /// "HH:MM": a sent message's concealed time, or an answer's acceptance time; null when the window holds none.
    time: ?[5]u8,
    /// Whether the window holds all of its text: a collapsed message holds only its first lines.
    whole: bool,
    /// Its text in the window's document, without the trailing newlines.
    from: usize,
    to: usize,
};
pub const message_note_capacity = 64 + 4 * @import("outcome_code.zig").max_bytes;
pub const MessageNote = struct { key: [36]u8, say: Say };
pub const Presentation = struct {
    retry: ?RetryOffer = null,
    message_note: ?MessageNote = null,
    /// Whether the terminal draws the Unicode fold glyphs (ASCII stand-ins otherwise).
    unicode: bool = true,
};

const NoteLine = struct {
    document: viewport.Sized(message_note_capacity, true) = .{},
    fn init(self: *NoteLine, window: *const Window, entry: Window.Stored, offset: usize, presentation: Presentation) bool {
        const note = presentation.message_note orelse return false;
        const key = entry.message_key orelse return false;
        if (entry.key.piece + 1 < entry.pieces) return false;
        if (!std.mem.eql(u8, &key, &note.key) or window.document.lineEnd(offset) + 1 != entry.shownEnd()) return false;
        self.document = .{ .width_method = window.document.width_method };
        self.document.append("\x1b[90m  ") catch unreachable;
        self.document.append(note.say.sign()) catch unreachable;
        self.document.append(note.say.words) catch unreachable;
        self.document.append("\x1b[0m\n") catch unreachable;
        self.document.prepare() catch unreachable;
        return true;
    }
};

const retry_separator = " · ";
const retry_suffix = retry_separator ++ keymap.retry_hint;

/// Identifies a decoration cell by its backing text, even when the conversation quotes the same hint.
/// A separator belongs to the decoration but does not activate retry.
pub fn retryCell(cell: vaxis.Cell) ?enum { separator, hint } {
    const at = @intFromPtr(cell.char.grapheme.ptr);
    const start = @intFromPtr(retry_suffix.ptr);
    if (cell.char.grapheme.len == 0 or at < start or at >= start + retry_suffix.len) return null;
    return if (at - start < retry_separator.len) .separator else .hint;
}

/// Fold text drawn in place of an entry's first line. Built at draw time from the window's facts; never stored.
const FoldDoc = viewport.Sized(512, true);
/// The longest step heading a step row can substitute; a longer heading draws its own text.
const step_heading_limit = 200;
/// Spaces that right-align a step row's duration; a wider gap drops the duration.
const fold_pad: [256]u8 = @splat(' ');
/// Cells a step row's marker takes before its heading ("  › ").
const marker_cells = 4;

/// Transcript text a substitute line copied: its `len` bytes at `at` are the window document's bytes at `source`.
const Copied = struct { at: usize, source: usize, len: usize };

/// A line drawn in place of an entry's first line. Only its `copied` span is transcript text; the rest is decoration.
const FoldLine = struct { doc: FoldDoc, copied: ?Copied = null };

/// Where an entry sits in a run of steps.
const Role = union(enum) {
    plain,
    /// The run's first member. A closed run draws its header in place of this row; an open run draws the header above this step.
    first: struct { group: tool_fold.Group, open: bool },
    /// A later member of an open run; `last` marks the run's final member.
    member: struct { last: bool },
    /// A later member of a closed run: its rows are hidden. Carries the run's first index.
    hidden: usize,
    /// A later piece of a long item, drawn on from the piece above it: under its tool's words in an open run.
    piece: struct { in_run: bool, last: bool },
};

/// What an entry draws: its own text up to `shown_end` (its offset when hidden), a header drawn above its first
/// line, the substitute for its first line, and the gap after its last shown line.
const Fold = struct {
    shown_end: usize,
    gap: u1 = 0,
    prefix: ?FoldDoc = null,
    first: ?FoldLine = null,
    /// Cells the entry's later lines start right of the window's edge: a step's open parts sit under its tool's words.
    inset: u16 = 0,
    /// The line `prefix` and `first` draw on when it is not the entry's first: a later piece's carried heading.
    lead: ?usize = null,

    fn leads(fold: *const Fold, entry: Window.Stored, offset: usize) bool {
        return offset == fold.lead orelse entry.offset;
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
        ended_turn: ?u64 = null,
        message_key: ?[36]u8 = null,
        at: u64 = 0,
        joins_group: bool = false,
        images: Images = .{},
        pieces: u32 = 1,
        head: u32 = 0,

        /// Where the entry's shown text ends: before the lines a later piece carries for its pin.
        fn shownEnd(entry: Stored) usize {
            return entry.offset + entry.length - entry.head;
        }
    };

    document: Document = .{ .escaped = .{}, .quotes = true },
    entries: [entry_capacity]Stored = undefined,
    count: usize = 0,
    revision: u64 = 0,
    /// What the person opened and unfolded; the window draws from it.
    tools: Tools = .{},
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

    /// Each image digest the held rows keep, in row order.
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

    /// The images of the held row whose text holds document `offset`, or null when no held row holds it. A tool row's
    /// tile band sits on a line inside its text, after the step's header line.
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

    /// Replaces the resident page while preserving opened tool state.
    pub fn beginReveal(self: *Window) void {
        self.trim(self.count, 0);
        self.low = null;
        self.high = null;
        self.at_start = false;
        self.at_end = false;
        self.forward_partial = false;
    }

    /// A reveal fills around its target, so both edges belong to the new page.
    pub fn settleReveal(self: *Window, page: Settled, started_at_start: bool) void {
        self.low = if (page.complete) page.low else if (self.count != 0) self.entries[0].key else null;
        self.at_start = page.complete and started_at_start;
        self.settle(.forward, false, page);
    }

    pub fn prepend(self: *Window, entries: []const Entry) Error!void {
        try self.splice(0, 0, entries);
    }

    pub fn append(self: *Window, entries: []const Entry) Error!void {
        try self.splice(self.count, 0, entries);
    }

    pub fn replace(self: *Window, key: Key, new_text: Text) Error!void {
        const index = self.indexOf(key) orelse unreachable;
        try self.replaceAt(index, key, new_text, self.entries[index].images, &.{}, self.entries[index].pieces);
    }

    fn replaceAt(self: *Window, index: usize, key: Key, new_text: Text, images: Images, messages: []const MessageTarget, pieces: u32) Error!void {
        const old = self.entries[index];
        try self.splice(index, 1, &.{.{ .key = key, .text = new_text, .tight = old.tight, .provisional = old.provisional, .ended_turn = old.ended_turn, .message_key = old.message_key, .at = old.at, .joins_group = old.joins_group, .images = images, .messages = messages, .pieces = pieces }});
    }

    /// The first resident row of the item `key` names, whichever of its pieces it holds.
    fn firstOfItem(self: *const Window, key: Key) ?usize {
        for (self.entries[0..self.count], 0..) |entry, index| if (entry.key.item().order(key.item()) == .eq) return index;
        return null;
    }

    /// Whether the window's last row is a piece of a long item with more pieces after it.
    pub fn highContinues(self: *const Window) bool {
        if (self.count == 0) return false;
        const last = self.entries[self.count - 1];
        return last.key.piece + 1 < last.pieces;
    }

    /// Whether the window's first row is a later piece of a long item.
    pub fn lowContinued(self: *const Window) bool {
        return self.count != 0 and self.entries[0].key.piece != 0;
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

    /// Opens or closes tool row `key`, or one part of it: how the row shows after.
    pub fn toggle(self: *const Window, key: Key, part: ?tool_fold.Side) error{OpenToolsFull}!Shown {
        if (part) |side| return .{ .open = true, .parts = try self.tools.partToggle(key, side) };
        return .{ .open = try self.tools.toolToggle(key), .parts = self.tools.partsOf(key) };
    }

    pub const Shown = struct { open: bool, parts: tool_fold.Parts };

    /// The tool rows the person opened, which a read renders with their detail, and the parts of them opened whole.
    pub fn openTools(self: *const Window) struct { rows: Opened, parts: OpenParts } {
        return .{ .rows = self.tools.openRows(), .parts = self.tools.openParts() };
    }

    /// Records the open state of a tool row and replaces its text when the row is resident; returns its index then.
    /// A row that is not resident records the state and returns null. A text that does not fit leaves the state unchanged.
    /// `images` replace the row's too: an opened tool row shows its output's images, a closed one none.
    /// `messages` are the marks in the new text that open or close something in place, as an appended row's are.
    /// A row whose new text is the first of several `pieces` drops every row after it, so its later pieces load below it
    /// as you scroll; any row shows its item's other pieces no longer. A row whose first piece left the window takes
    /// the place of its first piece the window holds.
    pub fn showTool(self: *Window, key: Key, open: bool, parts: tool_fold.Parts, new_text: Text, images: Images, messages: []const MessageTarget, pieces: u32) (Error || error{OpenToolsFull})!?usize {
        var tools = self.tools;
        try tools.setOpen(key, open);
        try tools.setParts(key, parts);
        const index = self.firstOfItem(key) orelse {
            self.tools = tools;
            return null;
        };
        var end = index + 1;
        while (end < self.count and self.entries[end].key.item().order(key) == .eq) end += 1;
        if (end > index + 1) {
            self.revision +%= 1;
            try self.splice(index + 1, end - index - 1, &.{});
        }
        try self.replaceAt(index, key, new_text, images, messages, pieces);
        if (index == 0) self.low = key;
        if (pieces > 1) {
            self.trim(0, self.count - index - 1);
            self.high = key;
            self.at_end = false;
        }
        self.tools = tools;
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
            const fold = self.foldFor(i, layout, presentation);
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

    /// The entries as a Feed measures them under `presentation`, tail included. Every reader of the Feed anchor measures
    /// through here, so an anchor on an entry this presentation folds away first moves to its run's header (line 0,
    /// row 0): the view stays on the run instead of jumping past it.
    pub fn anchored(self: *Window, anchor: *Feed, layout: viewport.Layout, presentation: Presentation) []const Feed.Entry {
        if (anchor.anchor == .at) if (self.indexOf(anchor.anchor.at.key)) |index| if (self.foldedInto(index)) |head| {
            anchor.anchor = .{ .at = .{ .key = self.entries[head].key } };
        };
        return self.layoutEntriesWith(layout, presentation);
    }

    /// The first entry of the closed run that hides entry `index`, if one does.
    fn foldedInto(self: *const Window, index: usize) ?usize {
        return switch (self.roleOf(index)) {
            .hidden => |head| head,
            else => null,
        };
    }

    /// Reserves the tail's rows: one blank row under a last sent message or answer, then the tail's height.
    /// Returns the gap so the caller can place the tail below it; the reveal draws in that row.
    pub fn placeTail(self: *Window, height: u16) u1 {
        const gap: u1 = if (self.count != 0 and self.sayingKind(self.entries[self.count - 1]) != null) 1 else 0;
        self.tail_rows = @as(u32, gap) + height;
        return gap;
    }

    pub fn visibleFrom(self: *const Window, top: ?Point, row: u32, pad: u32, layout: viewport.Layout, presentation: Presentation) Feed.Visible {
        const first = top orelse return .{ .first = self.count };
        if (first.key.order(tail_key) == .eq) return .{ .first = self.count, .row = row, .pad = pad };
        var index = self.indexOf(first.key) orelse return .{ .first = self.count };
        var at = first.offset;
        var anchor_row = row;
        // A hidden line anchors to the run's header, line 0, row 0.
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

    /// Rows of the line at `offset`: a fold's header and substitute on the entry's first line, else the line's own rows.
    pub fn lineRows(self: *const Window, entry: Stored, fold: *const Fold, layout: viewport.Layout, offset: usize, presentation: Presentation) u16 {
        var rows: u16 = 0;
        const leads = fold.leads(entry, offset);
        if (leads) {
            if (fold.prefix) |*prefix| rows +|= prefix.lineRows(layout, 0);
            if (fold.first) |*first| return rows +| first.doc.lineRows(layout, 0);
        }
        var inset = layout;
        if (!leads) inset.width -|= fold.inset;
        const source = self.document.lineRowsWithSuffix(inset, offset, self.endingSuffix(entry, offset, presentation));
        var note: NoteLine = .{};
        return rows +| source +| if (note.init(self, entry, offset, presentation)) note.document.lineRows(layout, 0) else 0;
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
        if (self.document.toolHeading(line)) return point.key.item();
        // An open message's first line, where its pin stands, closes it as its heading would.
        return if (line == self.leadLine(entry) and self.openMessage(entry)) point.key.item() else null;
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

    /// The kind of message the stored entry holds, if it is a sent message or an answer: the one test that `said` and
    /// the blank row under the last message (`placeTail`) both use.
    fn sayingKind(self: *const Window, entry: Stored) ?viewport.Said {
        if (entry.length == 0) return null;
        return self.document.saidAt(entry.offset);
    }

    /// The message the entry `key` holds, if it is a sent message or an answer.
    pub fn said(self: *const Window, key: Key) ?Said {
        const entry = self.entries[self.indexOf(key) orelse return null];
        const kind = self.sayingKind(entry) orelse return null;
        var to = entry.shownEnd();
        while (to > entry.offset and self.document.bytes[to - 1] == '\n') to -= 1;
        var time: ?[5]u8 = null;
        switch (kind) {
            .sent => if (self.document.sidenote(entry.offset, self.document.lineEnd(entry.offset))) |note| if (note.len == 5) {
                time = note[0..5].*;
            },
            // An answer carries no time in its text; the Host's acceptance stamp is its time, and 0 is no stamp.
            .answer => if (entry.at != 0) {
                var buffer: [5]u8 = undefined;
                if (View.clock(entry.at, &buffer)) |clock| time = clock[0..5].*;
            },
        }
        return .{ .kind = kind, .time = time, .whole = self.document.collapsed(entry.offset, to).last == null, .from = entry.offset, .to = to };
    }

    fn endingSuffix(self: *const Window, entry: Stored, offset: usize, presentation: Presentation) []const u8 {
        const retry = presentation.retry orelse return "";
        return if (entry.ended_turn == retry.turn and self.document.lineEnd(offset) + 1 == entry.shownEnd()) retry_suffix else "";
    }

    pub fn positionAt(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout) ?viewport.Position {
        return self.positionAtWith(visible, row, layout, .{});
    }

    pub fn positionAtWith(self: *const Window, visible: Feed.Visible, row: u32, layout: viewport.Layout, presentation: Presentation) ?viewport.Position {
        // The same walk drawing reads, so a pinned row answers for the line drawn on it.
        var rows = self.rowsWith(visible, layout, presentation);
        var at: u32 = 0;
        while (rows.next()) |position| : (at += 1) if (at == row) return position;
        return null;
    }

    /// Lines an opened item holds over the top of the feed while its first line is scrolled away: a sent message's first
    /// text row, marked ▾, or an open tool's heading and the label of the part the top is inside. `clicks` is what a click
    /// on each row acts on, as the item's own controls do: the heading, or the part's or the message's `┄` mark.
    pub const Pin = struct {
        rows: [2]viewport.Position = undefined,
        clicks: [2]Point = undefined,
        count: u2 = 0,
        mark: bool = false,

        /// What a click on screen row `row` acts on, when the row is pinned.
        pub fn clickAt(pin: Pin, row: i32) ?Point {
            return if (row >= 0 and row < pin.count) pin.clicks[@intCast(row)] else null;
        }
    };

    fn pinOf(self: *const Window, visible: Feed.Visible, layout: viewport.Layout, presentation: Presentation) Pin {
        if (visible.pad != 0 or visible.first >= self.count) return .{};
        const entry = self.entries[visible.first];
        const fold = self.foldFor(visible.first, layout, presentation);
        const lead = self.leadLine(entry) orelse return .{};
        const pin = if (self.document.toolHeading(lead)) self.toolPin(visible, &fold, layout, lead) else self.messagePin(visible, lead);
        // Pinned lines stand over the item's own rows, and at least one of its rows still shows below them.
        return if (pin.count != 0 and self.rowsLeft(visible, &fold, layout, presentation) > pin.count) pin else .{};
    }

    /// The item's first line as entry `entry` holds it: its own first line, or the copy a later piece carries for its
    /// pin, after the text it shows.
    fn leadLine(self: *const Window, entry: Stored) ?usize {
        _ = self;
        if (entry.key.piece == 0) return entry.offset;
        return if (entry.head != 0) entry.shownEnd() else null;
    }

    /// An open tool's heading (its own row, past a run's header) and the label of the part the top line is inside.
    /// A later piece starts inside the part whose label it carries.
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
        const lit = if (part.line == null) null else self.partLine(entry.key, part.side);
        const mark = if (lit) |at| at.offset else part.offset;
        return .{
            .rows = .{ .{ .offset = heading, .row = heading_row }, .{ .offset = part.offset, .row = 0 } },
            .clicks = .{ .{ .key = entry.key, .offset = heading - entry.offset }, .{ .key = entry.key, .offset = mark - entry.offset } },
            .count = 2,
        };
    }

    /// A sent message opened in place: its first text row, below the bubble's top cap. A click on it closes the
    /// message: on its `┄` mark when this piece holds it, else on the line itself, as `toolAt` reads it.
    fn messagePin(self: *const Window, visible: Feed.Visible, lead: usize) Pin {
        const entry = self.entries[visible.first];
        if (!self.openMessage(entry)) return .{};
        const text_row = self.document.textRow(lead);
        if (lead == entry.offset and visible.line == 0 and visible.row <= text_row) return .{};
        var mark: Point = .{ .key = entry.key, .offset = lead - entry.offset };
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(entry.key) == .eq and target.target.part == null) mark = target.point;
        }
        return .{ .rows = .{ .{ .offset = lead, .row = text_row }, undefined }, .clicks = .{ mark, undefined }, .count = 1, .mark = true };
    }

    /// Whether `entry` holds a sent message opened in place.
    fn openMessage(self: *const Window, entry: Stored) bool {
        return entry.length != 0 and self.tools.isOpen(entry.key.item()) and self.document.saidAt(entry.offset) == .sent;
    }

    /// Rows of the top entry from the top of the feed to its last shown line.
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
        rows.fold = self.foldFor(rows.index, layout, presentation);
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
        /// The opened item's lines held over the top rows; each stands in for the row it covers.
        pin: Pin = .{},
        pinned: u2 = 0,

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
                    self.fold = window.foldFor(self.index, self.layout, self.presentation);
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
                    // The line's rows are done; its entry's last shown line may be followed by a gap row.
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
        window.fill(.{ .style = plain });
        if (window.width == 0 or window.height == 0 or visible.first >= self.count) return;
        std.debug.assert(self.document.width_method == window.screen.width_method);
        const layout: viewport.Layout = .{ .width = window.width, .method = window.screen.width_method };
        try self.drawRows(visible, window, layout, colour, plain, colours, presentation, arena);
        try self.drawPin(self.pinOf(visible, layout, presentation), window, colour, plain, colours, presentation, arena);
    }

    fn drawRows(self: *const Window, visible: Feed.Visible, window: vaxis.Window, layout: viewport.Layout, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !void {
        var row: i32 = @intCast(visible.pad);
        for (self.entries[visible.first..self.count], visible.first..) |entry, i| {
            const fold = self.foldFor(i, layout, presentation);
            var offset = entry.offset;
            var line: u32 = 0;
            while (offset < fold.shown_end) : (line += 1) {
                const next = self.document.lineEnd(offset) + 1;
                if (i != visible.first or line >= visible.line) {
                    const skip = if (i == visible.first and line == visible.line) visible.row else 0;
                    if (row >= window.height) return;
                    const top: i17 = @intCast(row - @as(i32, @intCast(skip)));
                    const height = try self.drawLine(window, entry, &fold, offset, top, colour, plain, colours, presentation, arena);
                    row += @as(i32, height) - @as(i32, @intCast(skip));
                    if (next == fold.shown_end) row += @as(i32, fold.gap);
                }
                offset = next;
            }
        }
    }

    /// Draws the pinned lines over the top rows, each as the feed draws that row; a sent message's row is marked ▾ at
    /// its bubble's edge, which only its band reaches.
    fn drawPin(self: *const Window, pin: Pin, window: vaxis.Window, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !void {
        for (pin.rows[0..pin.count], 0..) |at, row| {
            if (row >= window.height) return;
            const line = window.child(.{ .y_off = @intCast(row), .height = 1 });
            line.fill(.{ .style = plain });
            const point = self.pointAt(at.offset) orelse return;
            const index = self.indexOf(point.key).?;
            const fold = self.foldFor(index, .{ .width = window.width, .method = window.screen.width_method }, presentation);
            _ = try self.drawLine(line, self.entries[index], &fold, at.offset, -@as(i17, @intCast(at.row)), colour, plain, colours, presentation, arena);
            if (!pin.mark) continue;
            for (0..line.width) |col| {
                const cell = line.readCell(@intCast(col), 0) orelse break;
                if (std.meta.eql(cell.style.bg, plain.bg) and cell.style.reverse == plain.reverse) continue;
                // A bubble too narrow for its padding starts with its text: the mark never covers a character.
                if (cell.char.grapheme.len != 0 and !std.mem.eql(u8, cell.char.grapheme, " ")) break;
                var style = cell.style;
                if (colour) style.fg = colours.quiet;
                line.writeCell(@intCast(col), 0, .{ .char = .{ .grapheme = if (presentation.unicode) "▾" else "v", .width = 1 }, .style = style });
                break;
            }
        }
    }

    /// Paints the row at `position` into `cells` exactly as drawWith draws it, fold rows and decorations included.
    /// Cells showing transcript text point into the document, so `document.cellOffset` maps each back to its byte;
    /// fold markers, padding, durations and headers map to none. `arena` holds substitute text and outlives the cells.
    pub fn paintRow(self: *const Window, cells: []vaxis.Cell, position: viewport.Position, presentation: Presentation, arena: std.mem.Allocator) !void {
        @memset(cells, .{});
        if (cells.len == 0) return;
        const point = self.pointAt(position.offset) orelse return;
        const index = self.indexOf(point.key).?;
        var screen: vaxis.Screen = .{ .width = @intCast(cells.len), .height = 1, .width_method = self.document.width_method, .buf = cells };
        const window: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = screen.width, .height = 1, .screen = &screen };
        const fold = self.foldFor(index, .{ .width = screen.width, .method = screen.width_method }, presentation);
        _ = try self.drawLine(window, self.entries[index], &fold, position.offset, -@as(i17, position.row), false, .{}, .{}, presentation, arena);
    }

    /// Draws one line of an entry and returns its rows. A fold's header and substitute draw on the entry's first line;
    /// otherwise the line's own text draws with its decorations.
    fn drawLine(self: *const Window, window: vaxis.Window, entry: Stored, fold: *const Fold, offset: usize, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !u16 {
        var height: u16 = 0;
        const leads = fold.leads(entry, offset);
        if (leads) {
            if (fold.prefix) |prefix| height += try self.printHeld(FoldDoc, prefix, null, window, top, colour, plain, colours, arena);
            if (fold.first) |first| return height +| try self.printHeld(FoldDoc, first.doc, first.copied, window, top + height, colour, plain, colours, arena);
        }
        if (leads or fold.inset == 0) return height +| try self.printOwn(window, entry, offset, top + height, colour, plain, colours, presentation, arena);
        const rows = try self.printOwn(window.child(.{ .x_off = fold.inset }), entry, offset, top, colour, plain, colours, presentation, arena);
        insetGround(window, top, rows, fold.inset);
        return rows;
    }

    /// How far a step's later lines sit in: under its words when its step row draws, at the edge when its heading is
    /// too long for one and draws as its own.
    fn stepInset(step: ?FoldLine) u16 {
        return if (step == null) 0 else marker_cells;
    }

    /// Cells the line at `offset` is drawn in from the view's edge: a step's later lines sit under its words.
    pub fn lineInset(self: *const Window, offset: usize, layout: viewport.Layout, presentation: Presentation) u16 {
        const point = self.pointAt(offset) orelse return 0;
        const index = self.indexOf(point.key).?;
        const fold = self.foldFor(index, layout, presentation);
        return if (fold.leads(self.entries[index], offset)) 0 else fold.inset;
    }

    /// Carries each row's ground under the cells a line was inset by, so a band or well still spans the view.
    fn insetGround(window: vaxis.Window, top: i17, rows: u16, inset: u16) void {
        var row: i32 = @max(top, 0);
        while (row < @min(@as(i32, top) + rows, window.height)) : (row += 1) {
            // The row's far edge: its first drawn cell may be the tool's spine, not the row's ground.
            const cell = window.readCell(window.width -| 1, @intCast(row)) orelse continue;
            const ground: vaxis.Style = .{ .bg = cell.style.bg, .reverse = cell.style.reverse };
            for (0..inset) |col| window.writeCell(@intCast(col), @intCast(row), .{ .style = ground });
        }
    }

    /// Prints a substitute line held in `arena` for as long as the drawn cells, then points its copied cells at the document.
    fn printHeld(self: *const Window, comptime Doc: type, doc: Doc, copied: ?Copied, window: vaxis.Window, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, arena: ?std.mem.Allocator) !u16 {
        const held = try arena.?.create(Doc);
        held.* = doc;
        const rows = held.printLine(window, top, 0, true, colour, plain, colours);
        if (copied) |span| self.adopt(window, top, rows, &held.bytes, span);
        return rows;
    }

    /// Points the cells drawn from a substitute's copied span at the document bytes they copy.
    fn adopt(self: *const Window, window: vaxis.Window, top: i17, rows: u16, line: []const u8, copied: Copied) void {
        const base = @intFromPtr(line.ptr) + copied.at;
        var row: i32 = @max(top, 0);
        while (row < @min(@as(i32, top) + rows, window.height)) : (row += 1) for (0..window.width) |col| {
            var cell = window.readCell(@intCast(col), @intCast(row)) orelse continue;
            const at = @intFromPtr(cell.char.grapheme.ptr);
            if (cell.char.grapheme.len == 0 or at < base or at >= base + copied.len) continue;
            cell.char.grapheme = self.document.bytes[copied.source + (at - base) ..][0..cell.char.grapheme.len];
            window.writeCell(@intCast(col), @intCast(row), cell);
        };
    }

    fn printOwn(self: *const Window, window: vaxis.Window, entry: Stored, offset: usize, top: i17, colour: bool, plain: vaxis.Style, colours: viewport.Colours, presentation: Presentation, arena: ?std.mem.Allocator) !u16 {
        const height = self.document.printLineWithSuffix(window, top, offset, true, colour, plain, colours, self.endingSuffix(entry, offset, presentation));
        var note: NoteLine = .{};
        const note_height: u16 = if (note.init(self, entry, offset, presentation))
            try self.printHeld(@TypeOf(note.document), note.document, null, window, @intCast(top + height), colour, plain, colours, arena)
        else
            0;
        return height + note_height;
    }

    /// The gap after an entry's last shown line, derived from its fold role.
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

    /// The gap a row takes before the next visible row when it draws as an ordinary row.
    fn gapPlain(self: *const Window, index: usize) u1 {
        if (self.entries[index].length == 0) return 0;
        // An item's pieces read as one text.
        if (index + 1 < self.count and self.entries[index + 1].key.item().order(self.entries[index].key.item()) == .eq) return 0;
        var next = index + 1;
        while (next < self.count and self.entries[next].length == 0) : (next += 1) {}
        return @intFromBool(next < self.count and View.gap(self.entries[index].tight, self.entries[next].tight, self.document.toolRow(self.entries[index].offset) and self.document.toolRow(self.entries[next].offset)));
    }

    /// The window's rows as the fold rules read them; the rules never see Stored.
    fn foldRows(self: *const Window) tool_fold.Rows {
        return .{ .context = self, .count = self.count, .rowFn = foldRowAt };
    }

    /// A later piece counts as no row: the fold rules see one row per item.
    fn foldRowAt(context: *const anyopaque, index: usize) tool_fold.Row {
        const window: *const Window = @ptrCast(@alignCast(context));
        const entry = window.entries[index];
        return .{ .length = if (entry.key.piece == 0) entry.length else 0, .at = entry.at, .joins_group = entry.joins_group };
    }

    /// The fold rows with entry `item` counted as its item's row: its first piece left the window.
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

    /// A later piece draws as its item does: hidden in a closed run, under the tool's words in an open one.
    fn pieceRole(self: *const Window, index: usize) Role {
        const head = self.firstOfItem(self.entries[index].key).?;
        const as_item: ItemRows = .{ .window = self, .item = head };
        if (!self.entries[head].joins_group) return .{ .piece = .{ .in_run = false, .last = true } };
        const group = tool_fold.groupAround(as_item.rows(), head) orelse return .{ .piece = .{ .in_run = false, .last = true } };
        if (!self.groupOpen(self.entries[group.first].key)) return .{ .hidden = group.first };
        return .{ .piece = .{ .in_run = true, .last = group.last == head } };
    }

    /// What a row is in a fold run, derived from the window's facts at draw time.
    fn roleOf(self: *const Window, index: usize) Role {
        const entry = self.entries[index];
        if (entry.key.piece != 0 and entry.length != 0) return self.pieceRole(index);
        if (entry.length == 0 or !entry.joins_group) return .plain;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return .plain;
        const open = self.groupOpen(self.entries[group.first].key);
        if (index == group.first) return .{ .first = .{ .group = group, .open = open } };
        if (!open) return .{ .hidden = group.first };
        return .{ .member = .{ .last = index == group.last } };
    }

    /// The fold an entry draws, from its role. Every line count and every draw reads this one value.
    fn foldFor(self: *const Window, index: usize, layout: viewport.Layout, presentation: Presentation) Fold {
        const entry = self.entries[index];
        const role = self.roleOf(index);
        const gap = gapFor(self, index, role);
        const end = entry.shownEnd();
        return switch (role) {
            .plain => .{ .shown_end = end, .gap = gap },
            .hidden => .{ .shown_end = entry.offset },
            .piece => |piece| piece: {
                // In an open run the carried heading draws as its step row, as the pin shows it.
                const head = end;
                const step = if (piece.in_run and entry.head != 0 and self.document.toolHeading(head)) self.stepAt(index, head, layout, presentation, false) else null;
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

    /// The group header, with the duration when it fits one row at this width.
    fn headerDoc(self: *const Window, layout: viewport.Layout, presentation: Presentation, group: tool_fold.Group, open: bool) FoldDoc {
        const timed = self.buildHeader(presentation, group, open, true);
        if (timed.lineRows(layout, 0) == 1) return timed;
        return self.buildHeader(presentation, group, open, false);
    }

    /// An empty fold line laid out as the window's own lines are: the same width and quotes.
    fn foldDoc(self: *const Window) FoldDoc {
        return .{ .quotes = self.document.quotes };
    }

    fn buildHeader(self: *const Window, presentation: Presentation, group: tool_fold.Group, open: bool, timed: bool) FoldDoc {
        var doc = self.foldDoc();
        var seconds: [8]u8 = undefined;
        const glyph: []const u8 = if (presentation.unicode) (if (open) "▾" else "✓") else (if (open) "v" else "+");
        appendFmt(&doc, "\x1b[90m{s} {d} steps", .{ glyph, group.count });
        if (timed) appendFmt(&doc, " · {s}", .{tool_fold.span(group.seconds, &seconds)});
        doc.append("\x1b[0m\n") catch unreachable;
        doc.prepare() catch unreachable;
        return doc;
    }

    /// The step row that replaces a run member's first line: marker, heading, and the right-aligned duration when it fits.
    fn stepDoc(self: *const Window, index: usize, layout: viewport.Layout, presentation: Presentation) ?FoldLine {
        return self.stepAt(index, self.entries[index].offset, layout, presentation, true);
    }

    /// The step row for the heading line at `line` of entry `index`; `timed` when the entry is the step's own row.
    fn stepAt(self: *const Window, index: usize, line: usize, layout: viewport.Layout, presentation: Presentation, timed_row: bool) ?FoldLine {
        const entry = self.entries[index];
        const start = self.document.activityTextStart(line) orelse line;
        const end = self.document.lineEnd(line);
        if (end < start or end - start > step_heading_limit) return null;
        const open = self.tools.isOpen(entry.key.item());
        const marker: []const u8 = if (!self.document.toolHeading(line))
            "    "
        else if (presentation.unicode)
            if (open) "  ▾ " else "  › "
        else if (open) "  v " else "  > ";
        if (timed_row) {
            const timed = self.stepLine(index, line, start, end, marker, layout, true);
            if (timed.doc.lineRows(layout, 0) == 1) return timed;
        }
        return self.stepLine(index, line, start, end, marker, layout, false);
    }

    /// The step row's heading keeps its marker, so an open step reads as an open heading wherever lines are drawn.
    /// The duration pads to the right edge of the view the row is drawn in.
    fn stepLine(self: *const Window, index: usize, line: usize, start: usize, end: usize, marker: []const u8, layout: viewport.Layout, timed: bool) FoldLine {
        var doc = self.foldDoc();
        var seconds: [8]u8 = undefined;
        const duration: []const u8 = if (timed) tool_fold.span(tool_fold.stepSeconds(self.foldRows(), index), &seconds) else "";
        const used = marker_cells + self.document.cellsBetween(start, end) + duration.len;
        const pad = @as(usize, layout.width) -| used;
        const fits = timed and pad >= 1 and pad <= fold_pad.len;
        const tail: []const []const u8 = if (fits) &.{ fold_pad[0..pad], duration } else &.{};
        const at = doc.copyActivity(&self.document, line, marker, tail);
        return .{ .doc = doc, .copied = .{ .at = at, .source = start, .len = end - start } };
    }

    /// Whether the row at `position` draws as an open tool heading: a fold row answers for the line it draws.
    pub fn toolOpenAt(self: *const Window, position: viewport.Position, layout: viewport.Layout, presentation: Presentation) bool {
        const point = self.pointAt(position.offset) orelse return false;
        const index = self.indexOf(point.key).?;
        if (position.offset == self.entries[index].offset) {
            const fold = self.foldFor(index, layout, presentation);
            var rows: u16 = 0;
            if (fold.prefix) |*prefix| rows = prefix.lineRows(layout, 0);
            if (position.row < rows) return false;
            if (fold.first) |*first| return first.doc.toolIsOpen(0);
        }
        return self.document.toolIsOpen(position.offset);
    }

    /// The fold row a click or Ctrl-O at `position` targets, if the row is a group header or a step row.
    pub fn foldAt(self: *const Window, position: viewport.Position, presentation: Presentation, layout: viewport.Layout) ?FoldHit {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.length == 0 or entry.offset != position.offset) continue;
            const fold = self.foldFor(i, layout, presentation);
            const expandable = fold.first != null and self.document.toolHeading(entry.offset);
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

    /// Keep the exact row visible when it belongs to a folded tool group.
    pub fn openGroupContaining(self: *Window, key: Key) error{Full}!void {
        const index = self.indexOf(key) orelse return;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return;
        const head = self.entries[group.first].key;
        for (self.entries[group.first .. group.last + 1]) |entry| {
            if (entry.key.order(head) != .eq and self.groupOpen(entry.key)) try self.toggleGroup(entry.key);
        }
        if (!self.groupOpen(head)) try self.toggleGroup(head);
    }

    pub fn groupOpenContaining(self: *const Window, key: Key) bool {
        const index = self.indexOf(key) orelse return false;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return false;
        return self.groupOpen(self.entries[group.first].key);
    }

    /// The head of the closed group that hides row `key`, when one does.
    pub fn closedGroupAround(self: *const Window, key: Key) ?Key {
        const index = self.indexOf(key) orelse return null;
        const group = tool_fold.groupAround(self.foldRows(), index) orelse return null;
        const head = self.entries[group.first].key;
        return if (self.groupOpen(head)) null else head;
    }

    pub fn toggleGroup(self: *Window, key: Key) error{Full}!void {
        try self.tools.toggleGroup(key);
    }

    pub fn groupOpen(self: *const Window, key: Key) bool {
        return self.tools.groupOpen(key);
    }

    fn appendFmt(doc: *FoldDoc, comptime fmt: []const u8, args: anytype) void {
        var buf: [96]u8 = undefined;
        doc.append(std.fmt.bufPrint(&buf, fmt, args) catch unreachable) catch unreachable;
    }

    pub const ItemStep = enum { newest, previous, next };

    /// The feed item the keys move to from `from`: a drawn entry, where a closed run's header stands for its whole run.
    /// Null when no item lies that way; an item no longer held counts as none, so the step starts at the newest.
    fn item(self: *const Window, from: ?Key, step: ItemStep) ?Key {
        const start: ?usize = if (step == .newest) null else if (from) |key| self.indexOf(key) else null;
        var index: usize = start orelse self.count;
        if (start == null or step == .previous) {
            while (index > 0) {
                index -= 1;
                if (self.isItem(index)) return self.entries[index].key;
            }
            return null;
        }
        while (index + 1 < self.count) {
            index += 1;
            if (self.isItem(index)) return self.entries[index].key;
        }
        return null;
    }

    /// Where the feed's keys stand: an item, or one long part of an open tool row.
    pub const Spot = struct { key: Key, part: ?tool_fold.Side = null };

    /// The spot the keys move to from `from`: item to item, stepping through an open tool row's long parts (the ones
    /// a mark opens) between its heading and the next item. A part no longer drawn counts as its item.
    pub fn spot(self: *const Window, from: ?Spot, step: ItemStep) ?Spot {
        const here = if (step == .newest) null else from;
        const at = here orelse return .{ .key = self.item(null, step) orelse return null };
        if (self.indexOf(at.key) == null) return .{ .key = self.item(null, .newest) orelse return null };
        const part = if (at.part) |side| if (self.partLine(at.key, side) != null) side else null else null;
        switch (step) {
            .newest => unreachable,
            .next => {
                for (std.enums.values(tool_fold.Side)) |side| {
                    if (part != null and @backingInt(side) <= @backingInt(part.?)) continue;
                    if (self.partLine(at.key, side) != null) return .{ .key = at.key, .part = side };
                }
                return .{ .key = self.item(at.key, .next) orelse return null };
            },
            .previous => {
                if (part) |current| {
                    if (current == .output and self.partLine(at.key, .input) != null) return .{ .key = at.key, .part = .input };
                    return .{ .key = at.key };
                }
                const before = self.item(at.key, .previous) orelse return null;
                for ([_]tool_fold.Side{ .output, .input }) |side| if (self.partLine(before, side) != null) return .{ .key = before, .part = side };
                return .{ .key = before };
            },
        }
    }

    /// Where the line of the mark that opens or closes part `side` of row `key` starts in the document (`┄ N more lines`
    /// or `┄ show less`), if that part is long enough to open.
    pub fn partLine(self: *const Window, key: Key, side: tool_fold.Side) ?PartLine {
        const entry = self.entries[self.indexOf(key) orelse return null];
        var first: ?usize = null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(key) != .eq or target.target.part != side) continue;
            // A later piece's carried label stands where nothing draws.
            if (entry.offset + target.point.offset >= entry.shownEnd()) continue;
            first = @min(first orelse target.point.offset, target.point.offset);
        }
        var line = entry.offset + (first orelse return null);
        while (line > entry.offset and self.document.bytes[line - 1] != '\n') : (line -= 1) {}
        return .{ .offset = line, .index = @intCast(std.mem.count(u8, self.document.bytes[entry.offset..line], "\n")) };
    }

    /// Where a part's lit line starts: its byte offset in the document, and which of its entry's lines it is.
    pub const PartLine = struct { offset: usize, index: u32 };

    fn isItem(self: *const Window, index: usize) bool {
        if (self.entries[index].length == 0) return false;
        return switch (self.roleOf(index)) {
            .plain, .first, .member => true,
            .hidden, .piece => false,
        };
    }

    pub const Act = union(enum) { group: Key, tool: Key, message: View.Collapsed };

    /// What opening or closing item `key` acts on, and whether it is open now. A run's first item stands for the run.
    pub fn itemAct(self: *const Window, key: Key) ?struct { act: Act, open: bool } {
        const index = self.indexOf(key) orelse return null;
        const entry = self.entries[index];
        if (entry.length == 0) return null;
        switch (self.roleOf(index)) {
            .first => |head| return .{ .act = .{ .group = key }, .open = head.open },
            .hidden, .piece => return null,
            .plain, .member => {},
        }
        // A sent message open in place closes as a tool row does, wherever its mark is: its text may be in pieces.
        if (self.document.toolHeading(entry.offset) or self.tools.isOpen(key)) return .{ .act = .{ .tool = key }, .open = self.tools.isOpen(key) };
        var found: ?View.Collapsed = null;
        for (self.targets[0..self.target_count]) |target| {
            if (target.point.key.order(key) == .eq) found = target.target;
        }
        const target = found orelse return null;
        return .{ .act = .{ .message = target }, .open = target.row and self.tools.isOpen(key) };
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
            self.entries[first + i] = .{ .key = entry.key, .offset = offset, .length = p.length, .tight = entry.tight, .provisional = entry.provisional, .ended_turn = entry.ended_turn, .message_key = entry.message_key, .at = entry.at, .joins_group = entry.joins_group, .images = entry.images, .pieces = entry.pieces, .head = if (p.head == entry.text.bytes.len) @intCast(lastLines(entry.text.bytes, entry.head_lines)) else 0 };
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
    try window.append(&.{testEntry(10, "tool")});
    var prepared: viewport.Sized(256, true) = .{};
    try prepared.append("tool\n" ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ "\n");
    try prepared.prepare();
    const offset = "tool\n".len;
    const part: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = false, .part = .output };
    _ = try window.showTool(.{ .position = 10 }, true, .{ .output = true }, Text.fromDocument(&prepared), .{}, &.{.{ .offset = offset, .target = part }}, 1);
    try testing.expectEqualDeep(part, window.messageAt(.{ .key = .{ .position = 10 }, .offset = offset }).?);
    try testing.expectEqual(tool_fold.Parts{ .output = true }, Tools.partsIn(window.openTools().parts, .{ .position = 10 }));
    _ = try window.showTool(.{ .position = 10 }, false, .{}, .{ .bytes = "tool" }, .{}, &.{}, 1);
    try testing.expectEqual(@as(?View.Collapsed, null), window.messageAt(.{ .key = .{ .position = 10 }, .offset = 0 }));
    try testing.expectEqual(tool_fold.Parts{}, Tools.partsIn(window.openTools().parts, .{ .position = 10 }));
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
                try testing.expectEqual(!complete, window.forward_partial);
                try testing.expect(window.indexOf(.{ .position = 90 }) == null);
            }
        }
    }
}

test "feed_window open keys survive trimming either edge and reloading" {
    var window: Window = .{};
    try window.append(&.{ testEntry(10, "old tool"), testEntry(20, "middle"), testEntry(30, "new tool") });
    window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 10 }, .high = .{ .position = 30 }, .at_start = true, .at_end = true });
    for ([_]u64{ 10, 30 }) |position| try testing.expect((try window.showTool(.{ .position = position }, true, .{}, .{ .bytes = "tool open" }, .{}, &.{}, 1)) != null);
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
    try testing.expectEqual(@as(?usize, 0), try window.showTool(.{ .position = 10 }, false, .{}, .{ .bytes = "closed again" }, .{}, &.{}, 1));
    try testing.expect(!toolIsOpen(&window, .{ .position = 10 }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30, .ordinal = 1 }, true, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 30 }, false, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    try testing.expect(toolIsOpen(&window, .{ .position = 30, .ordinal = 1 }));
    var position: u64 = 100;
    while (window.toggle(.{ .position = position }, null)) |shown| : (position += 1) {
        try testing.expect(shown.open);
        try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = position }, shown.open, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    } else |err| try testing.expectEqual(error.OpenToolsFull, err);
    try testing.expectEqual(Opened.capacity, window.tools.openRows().count);
    try testing.expectError(error.OpenToolsFull, window.toggle(.{ .position = position }, null));
    try testing.expect(toolIsOpen(&window, .{ .position = 30, .ordinal = 1 }));
    try testing.expectEqual(@as(?usize, null), try window.showTool(.{ .position = 100 }, false, .{}, .{ .bytes = "" }, .{}, &.{}, 1));
    try testing.expect(!window.tools.openFull());
    try testing.expect((try window.toggle(.{ .position = position }, null)).open);
}

test "feed_window refuses showing a tool open once the open rows filled after its toggle, and keeps the row as it was" {
    var window: Window = .{};
    try window.append(&.{ testEntry(10, "first"), testEntry(20, "second") });
    window.settle(.backward, true, .{ .complete = true, .low = .{ .position = 10 }, .high = .{ .position = 20 }, .at_start = true, .at_end = true });
    var position: u64 = 100;
    while (window.tools.openRows().count + 1 < Opened.capacity) : (position += 1) try window.tools.setOpen(.{ .position = position }, true);
    const first = try window.toggle(.{ .position = 10 }, null);
    const second = try window.toggle(.{ .position = 20 }, null);
    try testing.expect((try window.showTool(.{ .position = 10 }, first.open, first.parts, .{ .bytes = "first open" }, .{}, &.{}, 1)) != null);
    try testing.expectError(error.OpenToolsFull, window.showTool(.{ .position = 20 }, second.open, second.parts, .{ .bytes = "second open" }, .{}, &.{}, 1));
    try testing.expect(!toolIsOpen(&window, .{ .position = 20 }));
    try testing.expectEqualStrings("second\n", window.text(.{ .position = 20 }).bytes);
}

fn toolIsOpen(window: *const Window, key: Key) bool {
    const shown = window.toggle(key, null) catch return false;
    return !shown.open;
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
    try testing.expectError(error.WindowFull, window.showTool(.{ .position = 30 }, true, .{}, .{ .bytes = &expanded }, .{}, &.{}, 1));
    try testing.expect(!toolIsOpen(&window, .{ .position = 30 }));
    try testing.expectEqualStrings("tool\n", window.text(.{ .position = 30 }).bytes);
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
        const visible = feed.visible(entries, 8);
        window.draw(visible, screen.window(width, 8), true, .{}, .{}, null);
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

test "selection extraction includes visible tool rows and keeps linked answer text" {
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
    for ([_][]const u8{ "Bash succeeded", "Output", "actual indent", "literal ┄ authored", "┄ 3 more lines", "Finished", "shown label" }) |visible| {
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
            try window.prepend(&.{.{ .key = .{ .position = 20 }, .text = .{ .bytes = "" }, .provisional = true }});
            try window.prepend(&.{.{ .key = .{ .position = 10 }, .text = Text.fromDocument(&first), .tight = a == .succeeded }});
            try window.append(&.{.{ .key = .{ .position = 40 }, .text = Text.fromDocument(&second), .tight = b == .succeeded }});
            try testing.expectEqual(@as(u1, 0), window.gapAfter(0));
            try testing.expectEqual(@as(u1, 0), window.gapAfter(2));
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
    // Seconds: the first step counts from the user row (110 - 100), the failed one 5s, the last 45s; the group 60s.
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

    // Clicking the header (or Ctrl-O on it) opens the group: one row per step, each with its own duration when it fits.
    try window.toggleGroup(.{ .position = 20 });
    try testing.expect(window.groupOpen(.{ .position = 20 }));
    try window.drawWith(.{ .first = 0 }, screen.window(42, 7), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", screen.row(0, &storage));
    try testing.expectEqualStrings("▾ 3 steps · 1m", screen.row(1, &storage));
    // A 42-cell view: 4 + 35 cells of heading and the 3-cell duration are 42, leaving no space before the duration,
    // so this row has no duration.
    try testing.expectEqualStrings("  › Read the project configuration file", screen.row(2, &storage));
    const run = screen.row(3, &storage);
    try testing.expectEqual(@as(usize, 42), try std.unicode.utf8CountCodepoints(run)); // cells: the marker and the duration are single-width
    try testing.expect(std.mem.startsWith(u8, run, "  › Run zig build "));
    try testing.expect(std.mem.endsWith(u8, run, " 5s"));
    const edited = screen.row(4, &storage);
    try testing.expectEqual(@as(usize, 42), try std.unicode.utf8CountCodepoints(edited)); // cells: the marker and the duration are single-width
    try testing.expect(std.mem.startsWith(u8, edited, "  › Edit b.zig "));
    try testing.expect(std.mem.endsWith(u8, edited, " 45s"));
    try testing.expectEqualStrings("assistant", screen.row(5, &storage));

    // Narrow enough that the header loses its duration but keeps the count.
    var narrow: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, narrow.window(12, 3), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("user", narrow.row(0, &storage));
    try testing.expectEqualStrings("▾ 3 steps", narrow.row(1, &storage));

    // Wide enough for every step's duration: each one ends in the last cell of the 84-cell view, and the header keeps its text.
    var wide: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, wide.window(84, 6), false, .{}, .{}, .{}, arena.allocator());
    try testing.expectEqualStrings("▾ 3 steps · 1m", wide.row(1, &storage));
    const wide_read = wide.row(2, &storage);
    try testing.expect(std.mem.startsWith(u8, wide_read, "  › Read the project configuration file "));
    try testing.expect(std.mem.endsWith(u8, wide_read, " 10s"));
    const wide_run = wide.row(3, &storage);
    try testing.expectEqual(@as(usize, 84), try std.unicode.utf8CountCodepoints(wide_run));
    try testing.expect(std.mem.endsWith(u8, wide_run, " 5s"));

    // The live run, with nothing after it yet, folds as soon as it has two steps, and a new step joins its row.
    var live: Window = .{};
    try live.append(entries[0..3]);
    _ = live.heights(.{ .width = 40, .method = .unicode });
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
            try window.append(&entries);
            if (group_open) try window.toggleGroup(.{ .position = 20 });
            if (step_open) try window.tools.setOpen(.{ .position = 20 }, true);
            var total: u32 = 0;
            for (window.heightsWith(layout, presentation)) |entry| for (entry.lines) |rows| {
                total += rows;
            };
            // Rows.next, positionAtWith and the drawn height count the same rows.
            var counted: u32 = 0;
            var walk = window.rowsWith(.{ .first = 0 }, layout, presentation);
            while (walk.next() != null) counted += 1;
            try testing.expectEqual(total, counted);
            var rows = window.rowsWith(.{ .first = 0 }, layout, presentation);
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
                // 4 + 35 cells of heading, a space and the 3-cell duration is 43, one over the view, so the row has no duration.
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
    // A view is exactly as wide as its column, so the step row and its open band span the whole view.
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
        try window.append(&.{
            .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
            .{ .key = .{ .position = 20 }, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
            .{ .key = edit_key, .text = edit, .tight = true, .at = 125, .joins_group = true },
            .{ .key = .{ .position = 40 }, .text = .{ .bytes = "assistant\n" }, .tight = true, .at = 170 },
        });
        try window.toggleGroup(.{ .position = 20 });
        if (step_open) try window.tools.setOpen(edit_key, true);
        // The same heading as an ordinary row, not in a run: the band an open heading draws.
        var plain: Window = .{};
        try plain.append(&.{.{ .key = edit_key, .text = edit, .tight = true }});
        if (step_open) try plain.tools.setOpen(edit_key, true);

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
            // Only the step row reads as an open heading; the header above the run never does.
            try testing.expectEqual(step_open and at.offset == window.entries[window.indexOf(edit_key).?].offset, window.toolOpenAt(at, layout, .{}));
        }
        const step = step_row.?;
        var line: TestScreen = .{ .screen = screen };
        const shown = line.row(step, &storage);
        try testing.expect(std.mem.startsWith(u8, shown, if (step_open) "  ▾ Edit b.zig " else "  › Edit b.zig "));
        // The duration's last cell is the view's last cell.
        try testing.expectEqualStrings("15s", shown[shown.len - 3 ..]);
        try testing.expectEqualStrings("s", screen.readCell(width - 1, step).?.char.grapheme);
        for (0..width) |col| {
            const drawn = screen.readCell(@intCast(col), step).?.style.bg;
            const ordinary = reference.readCell(@intCast(col), 0).?.style.bg;
            try testing.expectEqual(ordinary, drawn);
            try testing.expectEqual(colour and step_open, std.meta.eql(drawn, colours.selection));
        }
        try testing.expectEqual(step_open, plain.toolOpenAt(.{ .offset = 0 }, layout, .{}));
        // An open step's output sits under the step's words, its ground carried to the view's edge.
        if (step_open and width >= 20) {
            try testing.expectEqualStrings("        edited", line.row(step + 1, &storage));
            const ground = screen.readCell(width - 1, step + 1).?.style.bg;
            for (0..marker_cells) |col| try testing.expectEqual(ground, screen.readCell(@intCast(col), step + 1).?.style.bg);
            // The tool's spine is the output's own first cell, under the step's words.
            try testing.expectEqual(if (colour) colours.selection else ground, screen.readCell(marker_cells, step + 1).?.style.bg);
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
    try window.append(&entries);
    try window.toggleGroup(.{ .position = 20 });
    // Dropping the user row leaves the group's first step on top; its key is unchanged, so it stays open.
    window.trim(1, 0);
    try testing.expect(window.groupOpen(.{ .position = 20 }));
    const layout: viewport.Layout = .{ .width = 48, .method = .unicode };
    const presentation: Presentation = .{};
    var total: u32 = 0;
    for (window.heightsWith(layout, presentation)) |entry| for (entry.lines) |rows| {
        total += rows;
    };
    // Header and first step (2 rows), second step (1 row), assistant (1 row).
    try testing.expectEqual(@as(u32, 4), total);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var storage: [128]u8 = undefined;
    var screen: TestScreen = .{};
    try window.drawWith(.{ .first = 0 }, screen.window(48, @intCast(total)), false, .{}, .{}, presentation, arena.allocator());
    // Top-edge group: its duration runs from its first step, 115 - 110 = 5s.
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
    // Each pin: the first step's heading and output, a later step's heading and output, and the last step.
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
        try window.append(&.{user});
        try window.append(&steps);
        try window.append(&.{answer});
        try window.toggleGroup(.{ .position = 20 });
        const presentation: Presentation = .{};
        var feed: Feed = .{ .anchor = .{ .at = pin } };
        const shown = feed.visible(window.anchored(&feed, layout, presentation), 4);
        try testing.expectEqualDeep(Feed.Anchor{ .at = pin }, feed.anchor);
        try testing.expectEqual(window.indexOf(pin.key).?, shown.first);
        try window.toggleGroup(.{ .position = 20 });
        const entries = window.anchored(&feed, layout, presentation);
        const visible = feed.visible(entries, 4);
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

test "an open Activity group follows its growing head without spending fold slots" {
    var window: Window = .{};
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
        try testing.expect(window.groupOpenContaining(target));
        try testing.expect(!window.groupOpen(previous));
        try testing.expect(window.groupOpen(head));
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
    try window.append(&entries);
    const at = struct {
        fn key(position: u64) Key {
            return .{ .position = position };
        }
    }.key;
    // Closed run: its first step stands for the run, and the hidden step is never an item.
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
    // Open run: every step is an item, the run's first step still folds it, a later step opens its own output.
    try window.toggleGroup(at(20));
    try testing.expectEqual(@as(?u64, 30), window.item(at(20), .next).?.position);
    try testing.expect(window.itemAct(at(20)).?.open);
    try testing.expectEqualDeep(Window.Act{ .tool = at(30) }, window.itemAct(at(30)).?.act);
    _ = try window.showTool(at(50), true, .{}, Text.fromDocument(&lone), .{}, &.{}, 1);
    try testing.expect(window.itemAct(at(50)).?.open);
    // An open tool row's long parts are spots between its heading and the next item; a short part is not.
    var parted: viewport.Sized(256, true) = .{};
    try parted.append(fold.heading_marker ++ "Edit b.zig\n" ++ "▸ Input\n" ++ "▸ Output\n");
    try parted.prepare();
    // Offsets count in the prepared text, which no longer holds the heading marker.
    const input_at = std.mem.indexOf(u8, Text.fromDocument(&parted).bytes, "▸ Input").?;
    const output_at = std.mem.indexOf(u8, Text.fromDocument(&parted).bytes, "▸ Output").?;
    const part = struct {
        fn of(side: tool_fold.Side) View.Collapsed {
            return .{ .position = 50, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = false, .part = side };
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
    // Only the output is long: the keys skip the input, and come back up from the next item onto the output.
    _ = try window.showTool(at(50), true, .{}, Text.fromDocument(&parted), .{}, both[1..], 1);
    try window.append(&.{.{ .key = at(60), .text = .{ .bytes = "after\n" }, .at = 190 }});
    for ([_]SpotStep{
        .{ .from = .{ .key = at(50) }, .step = .next, .to = .{ .key = at(50), .part = .output } },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .previous, .to = .{ .key = at(50) } },
        .{ .from = .{ .key = at(50), .part = .output }, .step = .next, .to = .{ .key = at(60) } },
        .{ .from = .{ .key = at(60) }, .step = .previous, .to = .{ .key = at(50), .part = .output } },
        // A part no longer drawn counts as its item.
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
    try window.append(&.{testEntry(10, "tool")});
    var prepared: viewport.Sized(512, true) = .{};
    try prepared.append(fold.heading_marker ++ "Run tests\n" ++ out ++ "  Output\n" ++ out ++ "  one\n" ++ out ++ "  two\n" ++ out ++ "  three\n" ++ out ++ "  four\n" ++ out ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ " show less\n");
    try prepared.prepare();
    const mark = std.mem.indexOf(u8, prepared.text(), "┄").?;
    const part: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = false, .part = .output };
    _ = try window.showTool(key, true, .{ .output = true }, Text.fromDocument(&prepared), .{}, &.{.{ .offset = mark, .target = part }}, 1);
    const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
    _ = window.heights(layout);
    const text = window.document.text();
    // The label still on top: nothing of the part has passed it, so nothing is pinned.
    try testing.expectEqual(@as(u2, 0), window.rowsWith(.{ .first = 0, .line = 1 }, layout, .{}).pin.count);
    // Inside the part: the heading and the label stand over the two rows they cover, and the walk carries on below.
    var rows = window.rowsWith(.{ .first = 0, .line = 3 }, layout, .{});
    try testing.expectEqual(@as(u2, 2), rows.pin.count);
    try testing.expectEqual(window.entries[0].offset, rows.next().?.?.offset);
    const label = rows.next().?.?.offset;
    try testing.expect(std.mem.indexOf(u8, text[label..window.document.lineEnd(label)], "Output") != null);
    const below = rows.next().?.?.offset;
    try testing.expect(std.mem.indexOf(u8, text[below..window.document.lineEnd(below)], "four") != null);
    // A click on the heading acts on the tool; one on the label acts on the part's mark.
    try testing.expectEqual(@as(?Key, key), window.toolAt(rows.pin.clicks[0]));
    try testing.expectEqualDeep(part, window.messageAt(rows.pin.clicks[1]).?);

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
    var prepared: viewport.Sized(512, true) = .{};
    try prepared.append(TerminalText.user_message_on ++ "first\nsecond\nthird\nfourth\n" ++ View.Mark.summary ++ "┄" ++ View.Mark.reset ++ " show less" ++ TerminalText.user_message_off ++ "\n");
    try prepared.prepare();
    const mark = std.mem.indexOf(u8, prepared.text(), "┄").?;
    const target: View.Collapsed = .{ .position = 10, .ordinal = 0, .content = .{ .text = .{ .length = 99, .digest = @splat(7) } }, .row = true };
    try window.append(&.{.{ .key = key, .text = Text.fromDocument(&prepared), .messages = &.{.{ .offset = mark, .target = target }} }});
    try window.tools.setOpen(key, true);
    const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
    _ = window.heights(layout);
    // The first line's text row (below the bubble's top cap) on top: nothing is pinned.
    try testing.expectEqual(@as(u2, 0), window.rowsWith(.{ .first = 0, .line = 0, .row = 1 }, layout, .{}).pin.count);
    var rows = window.rowsWith(.{ .first = 0, .line = 2 }, layout, .{});
    try testing.expectEqual(@as(u2, 1), rows.pin.count);
    try testing.expectEqual(viewport.Position{ .offset = window.entries[0].offset, .row = 1 }, rows.next().?.?);
    try testing.expectEqualDeep(target, window.messageAt(rows.pin.clicks[0]).?);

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
    try window.append(&.{
        .{ .key = .{ .position = 10 }, .text = .{ .bytes = "user\n" }, .tight = true, .at = 100 },
        .{ .key = read_key, .text = Text.fromDocument(&read), .tight = true, .at = 110, .joins_group = true },
        .{ .key = .{ .position = 30 }, .text = Text.fromDocument(&edit), .tight = true, .at = 125, .joins_group = true },
    });
    try window.toggleGroup(read_key);
    try window.tools.setOpen(read_key, true);
    const layout: viewport.Layout = .{ .width = 40, .method = .unicode };
    _ = window.heights(layout);
    const top: Feed.Visible = .{ .first = 1, .line = 3 };
    var rows = window.rowsWith(top, layout, .{});
    try testing.expectEqual(@as(u2, 2), rows.pin.count);
    // Row 0 of the run's first line is the run's header; the pinned heading is the step's own row below it.
    try testing.expectEqual(viewport.Position{ .offset = window.entries[1].offset, .row = 1 }, rows.next().?.?);
    try testing.expect(window.toolOpenAt(rows.pin.rows[0], layout, .{}));
    // Hit tests read the same rows as drawing.
    var drawn = window.rowsWith(top, layout, .{});
    var row: u32 = 0;
    while (drawn.next()) |position| : (row += 1) try testing.expectEqualDeep(position, window.positionAtWith(top, row, layout, .{}));
    // The top at the last line leaves no row of the step below a pin: nothing is pinned.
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
    for (cases) |case| {
        const item: Key = .{ .position = 10 };
        var prepared: viewport.Sized(512, true) = .{};
        try prepared.append(case.body);
        try prepared.append(case.head);
        try prepared.prepare();
        var window: Window = .{};
        try window.append(&.{.{ .key = .{ .position = 10, .piece = 1 }, .text = Text.fromDocument(&prepared), .pieces = 3, .head_lines = @intCast(case.pinned.len) }});
        try window.tools.setOpen(item, true);
        const layout: viewport.Layout = .{ .width = 30, .method = .unicode };
        // Only the piece's own four lines take rows.
        try testing.expectEqual(@as(usize, 4), window.heights(layout)[0].lines.len);
        const rows = window.rowsWith(.{ .first = 0, .line = 1 }, layout, .{});
        try testing.expectEqual(@as(u2, @intCast(case.pinned.len)), rows.pin.count);
        // A click on the carried first line acts on the item.
        try testing.expectEqual(@as(?Key, item), window.toolAt(rows.pin.clicks[0]));

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var screen: TestScreen = .{};
        try window.drawWith(.{ .first = 0, .line = 1 }, screen.window(30, 6), false, .{}, .{}, .{ .unicode = true }, arena.allocator());
        var storage: [256]u8 = undefined;
        for (case.pinned, 0..) |words, row| try testing.expect(std.mem.indexOf(u8, screen.row(@intCast(row), &storage), words) != null);
        const below = screen.row(@intCast(case.pinned.len), &storage);
        try testing.expect(std.mem.indexOf(u8, below, if (case.pinned.len == 2) "eight" else "seven") != null);
        // Pinned lines stand over the rows they cover; the carried lines never draw in the piece's own flow.
        for (case.pinned.len + 1..6) |row| try testing.expect(std.mem.indexOf(u8, screen.row(@intCast(row), &storage), case.pinned[0]) == null);
    }
}
