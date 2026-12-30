const std = @import("std");
const chat_core = @import("chat_core.zig");
const feed_reads = @import("feed_reads.zig");
const vaxis = @import("vaxis");
const Editor = @import("DraftEditor.zig");
const keypress = @import("keypress.zig");
const keymap = @import("keymap.zig");
const slash_commands = @import("slash_commands.zig").conversation;
const draft_recall = @import("draft_recall.zig");
const draft_loan = @import("draft_loan.zig");
const Self = @This();
const media = @import("input_media.zig");
const parts = @import("input_parts.zig");
const protocol = @import("protocol.zig");

pub const Image = struct {
    identity: parts.Identity,

    pub fn validate(bytes: []const u8) !Image {
        const metadata = try media.inspect(bytes, null, .{});
        return .{ .identity = .{ .length = bytes.len, .digest = protocol.contentDigest(bytes), .kind = .{ .image = .{ .media = metadata } } } };
    }

    pub fn digest(self: Image) [32]u8 {
        return self.identity.digest;
    }
};

pub const max_images = parts.max_parts - 1;
const images_gpa = std.heap.smp_allocator;
pub const Images = struct {
    items: std.ArrayList(Image) = .empty,

    pub fn slice(self: *const Images) []const Image {
        return self.items.items;
    }

    pub fn of(source: []const Image) !Images {
        if (source.len > max_images) return error.TooManyImages;
        var copied: Images = .{};
        try copied.items.appendSlice(images_gpa, source);
        return copied;
    }

    pub fn deinit(self: *Images) void {
        self.items.deinit(images_gpa);
        self.* = .{};
    }
};

pub const capacity = @import("pending_command.zig").command_capacity;
pub const Ticket = draft_loan.Handle;
var next_generation = std.atomic.Value(u64).init(1);
pub fn Event(comptime A: type) type {
    return union(enum) { editor: keymap.Outcome(A), message: Ticket, command, busy };
}
pub const View = struct { bytes: []const u8, cursor: usize };
pub const Snapshot = struct {
    bytes: []const u8,
    cursor: usize,
    anchor: ?Recalled = null,
    rejected: ?keymap.Refusal = null,
};
pub const Recalled = draft_recall.Recalled;
pub const Step = draft_recall.Step;
pub const Found = draft_recall.Found;
pub const Admits = struct { message: bool, command: bool };
pub const Landing = union(enum) {
    stale,
    oldest,
    emptied,
    show: Found,
};

const Position = struct { length: usize, cursor: usize };
const Paste = struct {
    start: Position,
    batch: ?*Batch = null,

    const Batch = struct {
        gpa: std.mem.Allocator,
        bytes: [2 * capacity]u8 = undefined,
        length: usize = 0,

        fn append(self: *Batch, key: vaxis.Key) bool {
            if (key.codepoint != vaxis.Key.multicodepoint) return false;
            const bytes = key.text orelse return false;
            if (bytes.len > self.bytes.len - self.length) return false;
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
            return true;
        }
    };
};
const Stash = struct { snapshot: Snapshot, images: Images = .{} };

banks: [2][capacity]u8 = undefined,
editors: [2]Editor = undefined,
attachments: [2]Images = @splat(.{}),
drafts: draft_loan.State = .{},
recall: draft_recall.Recall = .{},
revision: u64 = 0,
stash_bytes: [capacity]u8 = undefined,
stash: ?Stash = null,
undo_bytes: [capacity]u8 = undefined,
undo_position: ?Position = null,
paste: ?Paste = null,

pub fn init(self: *Self) void {
    self.* = .{ .drafts = .{ .generation = next_generation.fetchAdd(1, .monotonic) } };
    for (&self.editors, 0..) |*each, bank| each.* = self.empty(@intCast(bank));
}

fn empty(self: *Self, bank: u1) Editor {
    return .init(&self.banks[bank]);
}

pub fn append(self: *Self, text: []const u8) Editor.KeyOutcome {
    return self.tracked(Editor.KeyOutcome, Editor.append, .{text});
}

pub fn replace(self: *Self, change: Editor.Replacement) Editor.KeyOutcome {
    return self.tracked(Editor.KeyOutcome, Editor.replace, .{change});
}

pub const Insertion = struct { owner: *const Self, revision: u64, bank: u1, caret: usize };
pub const PasteTarget = struct { generation: u64, insertion: Insertion };

pub fn insertionTarget(self: *const Self) ?Insertion {
    const current = &self.editors[self.drafts.bank()];
    if (!current.takesInsertion()) return null;
    return .{ .owner = self, .revision = self.revision, .bank = self.drafts.bank(), .caret = current.cursor() };
}

pub fn insertQuote(self: *Self, gpa: std.mem.Allocator, target: Insertion, body: []const u8) !Editor.KeyOutcome {
    if (!std.meta.eql(self.insertionTarget(), @as(?Insertion, target)) or body.len == 0) return .none;
    const draft = self.composition();
    const prefix = draft.bytes[0..target.caret];
    const text = std.mem.trimEnd(u8, prefix, " \t\n");
    const leading: usize = if (text.len == 0) 0 else 2 -| std.mem.countScalar(u8, prefix[text.len..], '\n');
    var length = leading;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null and std.mem.endsWith(u8, body, "\n")) break;
        if (line.len > capacity or length > capacity - line.len) return .{ .refused = .overflow };
        length += line.len + 2 + @intFromBool(line.len != 0);
        if (length > capacity - draft.bytes.len) return .{ .refused = .overflow };
    }
    const markdown = try gpa.alloc(u8, length);
    defer gpa.free(markdown);
    var out = std.Io.Writer.fixed(markdown);
    try out.splatByteAll('\n', leading);
    lines.reset();
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null and std.mem.endsWith(u8, body, "\n")) break;
        try out.writeByte('>');
        if (line.len != 0) try out.writeByte(' ');
        try out.writeAll(line);
        try out.writeByte('\n');
    }
    return self.tracked(std.mem.Allocator.Error!Editor.KeyOutcome, Editor.insertMultiline, .{ gpa, out.buffered() });
}

fn tracked(self: *Self, comptime Outcome: type, comptime method: anytype, args: anytype) Outcome {
    const current = &self.editors[self.drafts.bank()];
    const edits = current.edits;
    const outcome = @call(.auto, method, .{current} ++ args);
    if (current.edits != edits) {
        if (current.pasting()) self.noteEdit() else self.changed();
    }
    return outcome;
}

pub fn editor(self: *Self) *Editor {
    return &self.editors[self.drafts.bank()];
}

pub fn composition(self: *const Self) View {
    const current = &self.editors[self.drafts.bank()];
    return .{ .bytes = current.text(), .cursor = current.cursor() };
}

pub fn isPasting(self: *const Self) bool {
    return self.editors[self.drafts.bank()].pasting();
}

pub fn snapshot(self: *const Self) Snapshot {
    const current = &self.editors[self.drafts.bank()];
    return .{
        .bytes = current.text(),
        .cursor = current.cursor(),
        .anchor = self.recall.shown,
        .rejected = current.rejected,
    };
}

pub const Kept = struct { snapshot: Snapshot, images: []const Image };

pub fn kept(self: *const Self) Kept {
    if (self.hiddenDraft()) |held| return .{
        .snapshot = held.snapshot,
        .images = held.images.slice(),
    };
    return .{ .snapshot = self.snapshot(), .images = self.images() };
}

pub fn restore(self: *Self, draft: Snapshot) void {
    self.restoreWithImages(draft, .{});
}

pub fn restoreWithImages(self: *Self, draft: Snapshot, attachments: Images) void {
    std.debug.assert(draft.bytes.len <= capacity and draft.cursor <= draft.bytes.len);
    self.discardDraft();
    self.attachments[self.drafts.bank()] = attachments;
    self.editors[self.drafts.bank()].restore(draft.bytes, draft.cursor, draft.rejected);
    self.changed();
    _ = self.recall.update(.{ .shows = draft.anchor });
}

pub fn batchPaste(self: *Self, gpa: std.mem.Allocator) !bool {
    const paste = if (self.paste) |*paste| paste else return false;
    if (paste.batch != null) return true;
    const batch = try gpa.create(Paste.Batch);
    batch.* = .{ .gpa = gpa };
    paste.batch = batch;
    return true;
}

fn discardPaste(self: *Self) void {
    if (self.paste) |paste| if (paste.batch) |batch| batch.gpa.destroy(batch);
    self.paste = null;
}

fn flushPaste(self: *Self) void {
    const paste = if (self.paste) |*paste| paste else return;
    const batch = paste.batch orelse return;
    paste.batch = null;
    defer batch.gpa.destroy(batch);
    if (batch.length == 0) return;
    const run: vaxis.vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = batch.bytes[0..batch.length] } };
    _ = self.tracked(Editor.KeyOutcome, Editor.appEvent, .{ keymap.every, run, true });
}

pub fn appEvent(self: *Self, comptime keys: anytype, event: vaxis.vxfw.Event, pasting: bool, admits: Admits) Event(@TypeOf(keys).Action) {
    if (self.paste) |paste| if (paste.batch) |batch| {
        if (pasting and event == .key_press and batch.append(event.key_press)) return .{ .editor = .none };
        self.flushPaste();
    };
    if (event == .key_press and !pasting) {
        if (self.isPasting()) {
            _ = self.editor().blur();
            self.finishPaste();
        }
        const key = event.key_press;
        if (keypress.composerUndo(key)) return .{ .editor = if (self.undo()) .redraw else .none };
        if (key.mods.ctrl) switch (keypress.classify(key)) {
            .edit => |edit| switch (edit) {
                .delete_to_line_start, .delete_to_line_end, .delete_word => return self.kill(keys, event, admits),
                else => {},
            },
            else => {},
        };
    }
    if (event == .paste_start) {
        self.finishPaste();
        _ = self.recall.update(.paste_started);
        self.settle();
        const draft = self.composition();
        self.paste = .{ .start = .{ .length = draft.bytes.len, .cursor = draft.cursor } };
    }
    const outcome = self.tracked(keymap.Outcome(@TypeOf(keys).Action), Editor.appEvent, .{ keys, event, pasting });
    if (event == .paste_end or event == .focus_out) self.finishPaste();
    if (outcome == .action and self.images().len != 0 and event == .key_press and keypress.named(event.key_press) == .ctrl_d)
        return .{ .editor = .none };
    return self.accept(@TypeOf(keys).Action, outcome, admits);
}

fn kill(self: *Self, comptime keys: anytype, event: vaxis.vxfw.Event, admits: Admits) Event(@TypeOf(keys).Action) {
    const before = self.composition();
    var scratch: [capacity]u8 = undefined;
    @memcpy(scratch[0..before.bytes.len], before.bytes);
    const outcome = self.tracked(keymap.Outcome(@TypeOf(keys).Action), Editor.appEvent, .{ keys, event, false });
    if (self.composition().bytes.len < before.bytes.len) {
        @memcpy(self.undo_bytes[0..before.bytes.len], scratch[0..before.bytes.len]);
        self.undo_position = .{ .length = before.bytes.len, .cursor = before.cursor };
    }
    return self.accept(@TypeOf(keys).Action, outcome, admits);
}

fn finishPaste(self: *Self) void {
    const start = (self.paste orelse return).start;
    self.discardPaste();
    const bytes = self.composition().bytes;
    if (bytes.len <= start.length) return;
    const added = bytes.len - start.length;
    @memcpy(self.undo_bytes[0..start.cursor], bytes[0..start.cursor]);
    @memcpy(self.undo_bytes[start.cursor..start.length], bytes[start.cursor + added ..]);
    self.undo_position = start;
}

fn undo(self: *Self) bool {
    const position = self.undo_position orelse return false;
    if (!self.editor().takesInsertion()) return false;
    self.editor().restore(self.undo_bytes[0..position.length], position.cursor, null);
    self.changed();
    return true;
}

pub fn typed(self: *Self, bytes: []const u8) Event(keymap.Key) {
    var events: @import("testing/app_events.zig").Events = .init(bytes);
    var last: Event(keymap.Key) = .{ .editor = .none };
    while (events.next()) |input| {
        const event = self.appEvent(keymap.every, input, events.pasting, .{ .message = true, .command = true });
        if (!(event == .editor and event.editor == .none)) last = event;
    }
    return last;
}

test "Ctrl-J inserts at the caret without submitting, in every encoding" {
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    for ([_][]const u8{ "\n", "\x1b[106;5u", "\x1b[106;5;106u", "\x1b[27;5;106~" }) |bytes| {
        errdefer std.debug.print("bytes={any}\n", .{bytes});
        self.init();
        _ = self.append("leftRIGHT");
        self.editors[self.drafts.bank()].setCursor(4);
        try std.testing.expect(self.typed(bytes) == .editor);
        try std.testing.expectEqualStrings("left\nRIGHT", self.composition().bytes);
        try std.testing.expectEqual(@as(usize, 5), self.composition().cursor);
        try std.testing.expect(!self.lent());
        try std.testing.expect(self.typed("\r") == .message);
    }
}

pub fn refuse(self: *Self, why: keymap.Refusal) void {
    if (why.endsLine()) self.clear();
}

fn accept(self: *Self, comptime Action: type, outcome: keymap.Outcome(Action), admits: Admits) Event(Action) {
    if (outcome == .refused) self.refuse(outcome.refused);
    if (outcome != .submit) return .{ .editor = outcome };
    const bytes = self.composition().bytes;
    if (self.draftEmpty()) return .{ .editor = outcome };
    switch (slash_commands.draftOf(bytes)) {
        .command => return if (admits.command) .command else .busy,
        .message, .word => {},
    }
    if (!admits.message or self.drafts.lent()) return .busy;
    return .{ .message = self.seal(bytes.len, self.composition().cursor) };
}

pub fn submitText(self: *Self, text: []const u8) Ticket {
    std.debug.assert(!self.drafts.lent() and text.len <= capacity);
    @memcpy(self.banks[self.drafts.bank()][0..text.len], text);
    return self.seal(text.len, text.len);
}

fn seal(self: *Self, length: usize, cursor: usize) Ticket {
    const typing = self.drafts.bank();
    const ticket = self.drafts.lend(length, cursor);
    self.editors[typing] = self.empty(typing);
    self.restoreStashOrClear();
    return ticket;
}

pub fn clear(self: *Self) void {
    self.attachments[self.drafts.bank()].deinit();
    self.clearText();
}

pub fn clearText(self: *Self) void {
    self.editors[self.drafts.bank()] = self.empty(self.drafts.bank());
    self.changed();
}

pub fn discardDraft(self: *Self) void {
    self.dropStash();
    self.clear();
}

pub fn addImage(self: *Self, attachment: Image) (error{TooManyImages} || std.mem.Allocator.Error)!void {
    const held = &self.attachments[self.drafts.bank()];
    if (held.items.items.len == max_images) return error.TooManyImages;
    try held.items.append(images_gpa, attachment);
    self.flushPaste();
    self.changed();
}

pub fn dropImage(self: *Self, index: usize) void {
    const held = &self.attachments[self.drafts.bank()];
    if (index >= held.items.items.len) return;
    _ = held.items.orderedRemove(index);
    self.flushPaste();
    self.changed();
}

pub fn images(self: *const Self) []const Image {
    return self.attachments[self.drafts.bank()].slice();
}

pub fn draftEmpty(self: *const Self) bool {
    return self.images().len == 0 and !self.textTyped();
}

pub fn textTyped(self: *const Self) bool {
    return self.composition().bytes.len != 0;
}

pub fn heldImages(self: *const Self) [3][]const Image {
    return .{
        self.attachments[0].slice(),
        self.attachments[1].slice(),
        if (self.stash) |*held| held.images.slice() else &.{},
    };
}

pub fn heldImageCount(self: *const Self) usize {
    var count: usize = 0;
    for (self.heldImages()) |held| count += held.len;
    return count;
}

test "dropping an image by its place keeps the others in paste order and ignores a place past the end" {
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    self.init();
    defer self.deinit();
    const image = try Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    var pasted: [3][32]u8 = undefined;
    for (&pasted, 0..) |*at, seed| {
        var copy = image;
        copy.identity.digest = @splat(@intCast(seed));
        at.* = copy.digest();
        try self.addImage(copy);
    }
    self.dropImage(3);
    try std.testing.expectEqual(3, self.images().len);
    self.dropImage(1);
    try std.testing.expectEqual(2, self.images().len);
    try std.testing.expectEqual(pasted[0], self.images()[0].digest());
    try std.testing.expectEqual(pasted[2], self.images()[1].digest());
    self.dropImage(1);
    self.dropImage(0);
    try std.testing.expectEqual(0, self.images().len);
}

test "a draft holds max_images images, refuses one more, and keeps every one in paste order" {
    const self = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(self);
    self.init();
    defer self.deinit();
    try std.testing.expectEqual(parts.max_parts - 1, max_images);
    const image = try Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    for (0..max_images) |seed| {
        var copy = image;
        std.mem.writeInt(u32, copy.identity.digest[0..4], @intCast(seed), .little);
        try self.addImage(copy);
    }
    try std.testing.expectEqual(max_images, self.images().len);
    try std.testing.expectError(error.TooManyImages, self.addImage(image));
    try std.testing.expectEqual(max_images, self.images().len);
    const last = self.images()[max_images - 1].digest();
    try std.testing.expectEqual(max_images - 1, std.mem.readInt(u32, last[0..4], .little));
    self.dropImage(0);
    try std.testing.expectEqual(max_images - 1, self.images().len);
    try self.addImage(image);
    try std.testing.expectEqual(max_images, self.images().len);
}

pub fn deinit(self: *Self) void {
    self.discardPaste();
    self.dropStash();
    for (&self.attachments) |*held| held.deinit();
}

fn changed(self: *Self) void {
    self.undo_position = null;
    self.discardPaste();
    self.noteEdit();
}

fn noteEdit(self: *Self) void {
    self.dropStash();
    self.revision +%= 1;
    _ = self.recall.update(.edited);
}

pub fn press(self: *Self, older: bool) void {
    if (!self.recalled() and self.stash == null) self.holdDraft();
    std.debug.assert(self.recall.update(.{ .pressed = older }) == .queued);
}

pub fn recalled(self: *const Self) bool {
    return self.recall.shown != null;
}

pub fn browsing(self: *const Self) bool {
    return self.recall.browsing();
}

pub fn stashed(self: *const Self) bool {
    return self.stash != null;
}

fn holdDraft(self: *Self) void {
    var draft = self.snapshot();
    const bytes = self.stash_bytes[0..draft.bytes.len];
    @memcpy(bytes, draft.bytes);
    draft.bytes = bytes;
    self.stash = .{ .snapshot = draft };
}

fn hiddenDraft(self: *const Self) ?Stash {
    return if (self.recalled()) self.stash else null;
}

fn restoreStashOrClear(self: *Self) void {
    const held = self.hiddenDraft() orelse return self.clear();
    self.stash = null;
    self.restoreWithImages(held.snapshot, held.images);
}

fn dropStash(self: *Self) void {
    const held = if (self.stash) |*held| held else return;
    held.images.deinit();
    self.stash = null;
}

fn settle(self: *Self) void {
    if (!self.browsing()) self.dropStash();
}

pub fn nextRead(self: *Self, chat: *chat_core.State, demand: feed_reads.Policy(feed_reads.PageKey).State, prefetch: feed_reads.Prefetch) ?chat_core.Launch {
    defer self.settle();
    return chat.next(&self.recall, self.revision, demand, prefetch);
}

pub fn nextStep(self: *Self) ?Step {
    defer self.settle();
    return self.recall.next(self.revision);
}

pub fn abandonStep(self: *Self) void {
    _ = self.recall.update(.abandoned);
    self.settle();
}

pub fn land(self: *Self, step: Step, found: ?Found) Landing {
    const effect = self.recall.update(.{ .landed = .{ .older = step.older, .same_draft = step.revision == self.revision, .found = found != null } });
    const landing: Landing = switch (effect) {
        .show => return .{ .show = found.? },
        .stale => .stale,
        .oldest => .oldest,
        .emptied => {
            self.restoreStashOrClear();
            return .emptied;
        },
        else => unreachable,
    };
    self.settle();
    return landing;
}

pub fn fill(self: *Self, io: std.Io, file: std.Io.File, found: Found) !void {
    errdefer self.settle();
    var scratch: [capacity]u8 = undefined;
    const length = found.length;
    if (try file.readPositionalAll(io, scratch[0..length], 0) != length) return error.TruncatedDisplayScratch;
    const bank = &self.banks[self.drafts.bank()];
    @memcpy(bank[0..length], scratch[0..length]);
    if (self.stash) |*held| {
        if (!self.recalled()) {
            held.images.deinit();
            held.images = self.attachments[self.drafts.bank()];
            self.attachments[self.drafts.bank()] = .{};
        }
    } else self.attachments[self.drafts.bank()].deinit();
    const current = &self.editors[self.drafts.bank()];
    current.* = self.empty(self.drafts.bank());
    std.debug.assert(current.set(bank[0..length], length) == null);
    self.undo_position = null;
    self.discardPaste();
    self.revision +%= 1;
    _ = self.recall.update(.{ .shows = found.at });
}

pub fn message(self: *const Self, ticket: Ticket) ![]const u8 {
    const submitted = try self.drafts.held(ticket);
    return self.banks[submitted.bank][0..submitted.length];
}

pub fn messageImages(self: *const Self, ticket: Ticket) ![]const Image {
    return self.attachments[(try self.drafts.held(ticket)).bank].slice();
}

pub fn release(self: *Self, ticket: Ticket) !void {
    const submitted = try self.drafts.release(ticket);
    self.editors[submitted.bank] = self.empty(submitted.bank);
    self.attachments[submitted.bank].deinit();
}

pub fn restoreSubmitted(self: *Self, ticket: Ticket) !void {
    _ = try self.drafts.held(ticket);
    self.flushPaste();
    if (!self.draftEmpty()) return self.release(ticket);
    const submitted = try self.drafts.reclaim(ticket);
    self.editors[submitted.bank].restore(self.banks[submitted.bank][0..submitted.length], submitted.cursor, null);
    self.changed();
}

pub fn lent(self: *const Self) bool {
    return self.drafts.lent();
}

test "SessionInput snapshot restore keeps recall anchor and submitted loan independent" {
    const gpa = std.testing.allocator;
    const input = try gpa.create(Self);
    defer gpa.destroy(input);
    input.init();
    _ = input.typed("original");
    const ticket = input.typed("\r").message;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "aéZ", 0);
    const found: Found = .{ .at = .{ .position = 7, .end = 9 }, .length = "aéZ".len };
    try input.fill(io, file, found);
    _ = input.typed("\x1b[D");
    var saved = input.snapshot();
    const bytes = try gpa.dupe(u8, saved.bytes);
    defer gpa.free(bytes);
    saved.bytes = bytes;
    input.press(true);
    const step = input.nextStep().?;
    input.clear();
    _ = input.typed("discarded");
    input.restore(saved);
    try std.testing.expectEqualStrings("aéZ", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, "aé".len), input.composition().cursor);
    try std.testing.expectEqual(found.at, input.snapshot().anchor.?);
    try std.testing.expectEqual(Landing.stale, input.land(step, found));
    try std.testing.expectEqualStrings("original", try input.message(ticket));
    try input.release(ticket);
    try std.testing.expectEqualStrings("aéZ", input.composition().bytes);
    input.press(true);
    try std.testing.expectEqual(found.at, input.nextStep().?.from.?);
    try std.testing.expectEqual(.redraw, input.typed("\t").editor);
    try std.testing.expectEqualStrings("aé\tZ", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, "aé\t".len), input.composition().cursor);
    try std.testing.expectEqual(null, input.snapshot().anchor);
}

test "SessionInput loan release preserves next Unicode draft and cursor" {
    var input: Self = undefined;
    input.init();
    _ = input.typed("aéZ\x1b[D");
    const ticket = input.typed("\r").message;
    _ = input.typed("next!\x1b[D\x1b[D");
    try std.testing.expectEqualStrings("aéZ", try input.message(ticket));
    try input.release(ticket);
    try std.testing.expectEqualStrings("next!", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 3), input.composition().cursor);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
}

test "SessionInput malformed rejection resets only the active composition" {
    var input: Self = undefined;
    input.init();
    _ = input.typed("original");
    const ticket = input.typed("\r").message;
    _ = input.typed("\xff");
    try std.testing.expect(std.meta.eql(input.typed("\r").editor, .{ .refused = .invalid }));
    try std.testing.expectEqualStrings("original", try input.message(ticket));
    _ = input.typed("valid");
    try std.testing.expectEqualStrings("valid", input.composition().bytes);
    try std.testing.expectEqualStrings("original", try input.message(ticket));
}

test "SessionInput retained loan and stale tickets cannot consume next composition" {
    var input: Self = undefined;
    input.init();
    _ = input.typed("old");
    const ticket = input.typed("\r").message;
    _ = input.typed("new\x1b[D");
    try std.testing.expectEqual(.busy, std.meta.activeTag(input.typed("\r")));
    try input.release(ticket);
    try std.testing.expectEqualStrings("new", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
    const next = input.typed("\r").message;
    try std.testing.expectError(error.SubmissionChanged, input.release(ticket));
    try std.testing.expectEqualStrings("new", try input.message(next));
}

test "SessionInput a recreated editor refuses the previous loan even at the same serial" {
    var input: Self = undefined;
    input.init();
    const old = input.submitText("before");
    try input.release(old);
    input.init();
    const current = input.submitText("after");
    _ = input.typed("next");
    try std.testing.expectError(error.SubmissionChanged, input.message(old));
    try std.testing.expectError(error.SubmissionChanged, input.release(old));
    try std.testing.expectError(error.SubmissionChanged, input.restoreSubmitted(old));
    try std.testing.expectEqualStrings("after", try input.message(current));
    try input.release(current);
    try std.testing.expectEqualStrings("next", input.composition().bytes);
}

test "typed slash messages submit verbatim and exact commands dispatch" {
    var input: Self = undefined;
    input.init();
    for ([_][]const u8{ "//new", "/architect all the changes" }) |text| {
        _ = input.typed(text);
        const ticket = input.typed("\r").message;
        try std.testing.expectEqualStrings(text, try input.message(ticket));
        try input.release(ticket);
    }
    _ = input.typed("/new");
    try std.testing.expect(input.typed("\r") == .command);
}

test "slash commands and verbatim slash messages have the same text semantics with images" {
    const gpa = std.testing.allocator;
    const input = try gpa.create(Self);
    defer gpa.destroy(input);
    input.init();
    defer input.deinit();
    const image = try Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    for ([_]bool{ false, true }) |attached| {
        if (attached) try input.addImage(image);
        try std.testing.expectEqual(.command, std.meta.activeTag(input.typed("/copy\r")));
        _ = input.typed("\x15");
        const entered = input.typed("//copy\r");
        try std.testing.expectEqual(.message, std.meta.activeTag(entered));
        const ticket = entered.message;
        try std.testing.expectEqualStrings("//copy", try input.message(ticket));
        const submitted_images = try input.messageImages(ticket);
        try std.testing.expectEqual(@intFromBool(attached), submitted_images.len);
        if (attached) try std.testing.expectEqual(image.digest(), submitted_images[0].digest());
        try input.release(ticket);
    }
}

test "a slash message filling the draft can be recalled and submitted verbatim" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    var text: [capacity]u8 = @splat('x');
    text[0] = '/';
    try file.writePositionalAll(io, &text, 0);
    const at: Recalled = .{ .position = 1, .end = 1 };
    const found = draft_recall.shows(at, .{ .length = text.len, .refused = false }).?;
    var input: Self = undefined;
    input.init();
    try input.fill(io, file, found);
    try std.testing.expectEqualStrings(&text, input.composition().bytes);
    try std.testing.expectEqualStrings(&text, try input.message(input.typed("\r").message));
}

test "a recalled Message is the draft until an edit, never a caret move" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "/copy\nagain", 0);
    var input: Self = undefined;
    input.init();
    const found: Found = .{ .at = .{ .position = 7, .end = 9 }, .length = "/copy\nagain".len };
    try input.fill(io, file, found);
    try std.testing.expectEqualStrings("/copy\nagain", input.composition().bytes);
    try std.testing.expectEqual(found.length, input.composition().cursor);
    _ = input.typed("\x1b[A\x1b[D\x1b[C\x01\x05\x1b[B");
    try std.testing.expectEqual(found.at, input.recall.shown.?);
    for ([_][]const u8{ "x", "\x7f", "\x01\x1b[3~", "\x15", "\x1b[200~p\x1b[201~", "\xff", "\xc3\xa9", "\x1b[200~\n\xcc\x81\x1b[201~" }) |edit| {
        try input.fill(io, file, found);
        const revision = input.revision;
        _ = input.typed(edit);
        try std.testing.expect(input.recall.shown == null);
        try std.testing.expect(input.revision != revision);
    }
    try input.fill(io, file, .{ .at = found.at, .length = 5 });
    try std.testing.expectEqualStrings("/copy", input.composition().bytes);
    try std.testing.expectEqual(.command, std.meta.activeTag(input.typed("\r")));
    input.clear();
    try std.testing.expect(input.recall.shown == null);
}

test "a restore replaces the whole draft: a held stash, an owed step and a read in flight all go" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    for ([_]bool{ false, true }) |shown| {
        var input: Self = undefined;
        input.init();
        _ = input.typed("abc");
        input.press(true);
        if (shown) {
            try std.testing.expectEqual(Landing{ .show = newest }, input.land(input.nextStep().?, newest));
            try input.fill(io, file, newest);
            input.press(true);
        }
        const step = input.nextStep().?;
        input.restore(.{ .bytes = "kept", .cursor = 2 });
        try std.testing.expect(!input.stashed() and !input.recalled() and !input.browsing());
        try std.testing.expectEqual(@as(?Step, null), input.nextStep());
        try std.testing.expectEqual(Landing.stale, input.land(step, newest));
        try std.testing.expectEqualStrings("kept", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
    }
}

test "a typed draft is stashed when browsing starts, and Down past the newest message brings it back with its caret" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    var input: Self = undefined;
    input.init();

    _ = input.typed("abc\x1b[D");
    input.press(true);
    try std.testing.expect(input.stashed());
    try std.testing.expectEqualStrings("abc", input.composition().bytes);
    var step = input.nextStep().?;
    try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
    try input.fill(io, file, newest);
    try std.testing.expectEqualStrings("newest", input.composition().bytes);

    input.press(false);
    step = input.nextStep().?;
    try std.testing.expectEqual(Landing.emptied, input.land(step, null));
    try std.testing.expect(!input.stashed());
    try std.testing.expect(!input.recalled());
    try std.testing.expectEqualStrings("abc", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
}

test "recall preserves whether Enter sends the original draft or refuses it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    const gpa = std.testing.allocator;
    const full = try gpa.alloc(u8, capacity);
    defer gpa.free(full);
    @memset(full, 'x');
    const Exit = enum { down, send, leave };
    for (std.enums.values(Exit)) |exit| {
        for ([_]?keymap.Refusal{ null, .invalid, .overflow }) |refusal| {
            errdefer std.debug.print("exit={s} refusal={any}\n", .{ @tagName(exit), refusal });
            var input: Self = undefined;
            input.init();
            defer input.deinit();
            const prefix = if (refusal == .overflow) full else "abc";
            _ = input.append(prefix);
            if (refusal) |why| _ = input.typed(if (why == .overflow) "x" else "\xff");
            input.press(true);
            try std.testing.expectEqual(Landing{ .show = newest }, input.land(input.nextStep().?, newest));
            try input.fill(io, file, newest);
            try std.testing.expectEqualStrings("newest", input.composition().bytes);
            switch (exit) {
                .down => {
                    input.press(false);
                    try std.testing.expectEqual(Landing.emptied, input.land(input.nextStep().?, null));
                },
                .send => try input.release(input.typed("\r").message),
                .leave => {
                    const kept_draft = input.kept();
                    const saved = try @import("session_drafts.zig").Draft.copy(gpa, kept_draft.snapshot, kept_draft.images);
                    defer saved.deinit(gpa);
                    input.restore(saved.snapshot);
                },
            }
            try std.testing.expectEqualStrings(prefix, input.composition().bytes);
            const event = input.typed("\r");
            if (refusal) |why| {
                try std.testing.expectEqual(Event(keymap.Key){ .editor = .{ .refused = why } }, event);
            } else {
                try std.testing.expectEqualStrings(prefix, try input.message(event.message));
            }
        }
    }
}

test "sending a recalled message, or leaving while one shows, keeps the typed draft it stood in for" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    const image = try Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png"));
    for ([_]enum { send, refused, leave, send_before_shown }{ .send, .refused, .leave, .send_before_shown }) |way| {
        const input = try std.testing.allocator.create(Self);
        defer std.testing.allocator.destroy(input);
        input.init();
        defer input.deinit();
        _ = input.typed("abc\x1b[D");
        try input.addImage(image);
        input.press(true);
        const step = input.nextStep().?;
        if (way != .send_before_shown) {
            try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
            try input.fill(io, file, newest);
            try std.testing.expectEqualStrings("newest", input.composition().bytes);
            try std.testing.expectEqual(1, input.heldImageCount());
        }
        switch (way) {
            .send => {
                const ticket = input.typed("\r").message;
                try std.testing.expectEqualStrings("newest", try input.message(ticket));
                try std.testing.expectEqual(0, (try input.messageImages(ticket)).len);
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
                try std.testing.expectEqual(1, input.images().len);
                try std.testing.expect(!input.stashed() and !input.recalled() and !input.browsing());
                try input.release(ticket);
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                try std.testing.expectEqual(1, input.heldImageCount());
                try std.testing.expectEqualStrings("abc", input.kept().snapshot.bytes);
            },
            .refused => {
                const ticket = input.typed("\r").message;
                try input.restoreSubmitted(ticket);
                try std.testing.expect(!input.lent());
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
                try std.testing.expectEqual(1, input.images().len);
                try std.testing.expectEqual(1, input.heldImageCount());
                try std.testing.expectEqualStrings("abc", input.kept().snapshot.bytes);
            },
            .leave => {
                const saved = input.kept();
                try std.testing.expectEqualStrings("abc", saved.snapshot.bytes);
                try std.testing.expectEqual(@as(usize, 2), saved.snapshot.cursor);
                try std.testing.expectEqual(null, saved.snapshot.anchor);
                try std.testing.expectEqual(1, saved.images.len);
            },
            .send_before_shown => {
                const ticket = input.typed("\r").message;
                try std.testing.expectEqualStrings("abc", try input.message(ticket));
                try std.testing.expectEqual(1, (try input.messageImages(ticket)).len);
                try std.testing.expect(input.draftEmpty() and !input.stashed());
                try input.release(ticket);
                _ = input.land(step, newest);
            },
        }
    }
}

test "browsing keeps typed text: Down past the newest message brings the draft back, and an edit or a typed key ends the browse" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    const Sequence = enum { typed_returns, edited_then_browses, typed_before_landing, empty_returns };
    for (std.enums.values(Sequence)) |sequence| {
        errdefer std.debug.print("sequence={s}\n", .{@tagName(sequence)});
        var input: Self = undefined;
        input.init();
        defer input.deinit();
        switch (sequence) {
            .typed_returns => {
                _ = input.typed("abc\x1b[D");
                input.press(true);
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                var step = input.nextStep().?;
                try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
                try input.fill(io, file, newest);
                try std.testing.expect(input.recalled() and input.browsing());
                input.press(false);
                step = input.nextStep().?;
                try std.testing.expectEqual(Landing.emptied, input.land(step, null));
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
                try std.testing.expect(!input.stashed() and !input.browsing());
            },
            .edited_then_browses => {
                _ = input.typed("abc");
                input.press(true);
                var step = input.nextStep().?;
                try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
                try input.fill(io, file, newest);
                _ = input.typed("\x7f\x7f\x7f\x7f\x7f\x7f" ++ "xyz");
                try std.testing.expectEqualStrings("xyz", input.composition().bytes);
                try std.testing.expect(!input.recalled() and !input.stashed() and !input.browsing());
                _ = input.typed("\x1b[B");
                try std.testing.expectEqualStrings("xyz", input.composition().bytes);
                try std.testing.expect(input.nextStep() == null);
                input.press(true);
                step = input.nextStep().?;
                try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
                try input.fill(io, file, newest);
                input.press(false);
                step = input.nextStep().?;
                try std.testing.expectEqual(Landing.emptied, input.land(step, null));
                try std.testing.expectEqualStrings("xyz", input.composition().bytes);
                try std.testing.expect(!input.stashed() and !input.browsing());
            },
            .typed_before_landing => {
                _ = input.typed("abc");
                input.press(true);
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                const step = input.nextStep().?;
                _ = input.typed("d");
                try std.testing.expectEqual(Landing.stale, input.land(step, newest));
                try std.testing.expectEqualStrings("abcd", input.composition().bytes);
                try std.testing.expect(!input.stashed() and !input.recalled() and !input.browsing());
                try std.testing.expect(input.nextStep() == null);
            },
            .empty_returns => {
                input.press(true);
                var step = input.nextStep().?;
                try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
                try input.fill(io, file, newest);
                input.press(false);
                step = input.nextStep().?;
                try std.testing.expectEqual(Landing.emptied, input.land(step, null));
                try std.testing.expectEqualStrings("", input.composition().bytes);
                try std.testing.expect(!input.stashed() and !input.recalled() and !input.browsing());
            },
        }
    }
}

test "a recall step lands only on the draft it began from, one at a time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6 };
    var input: Self = undefined;
    input.init();

    input.press(true);
    var step = input.nextStep().?;
    try std.testing.expectEqual(@as(?Recalled, null), step.from);
    try std.testing.expect(input.nextStep() == null);
    _ = input.typed("a");
    try std.testing.expectEqual(Landing.stale, input.land(step, newest));
    try std.testing.expectEqualStrings("a", input.composition().bytes);
    try std.testing.expectEqual(@as(i32, 0), input.recall.pending);

    input.clear();
    try std.testing.expect(!input.recalled());
    input.press(true);
    step = input.nextStep().?;
    try std.testing.expectEqual(Landing{ .show = newest }, input.land(step, newest));
    try input.fill(io, file, newest);
    try std.testing.expect(input.recalled());
    input.press(true);
    step = input.nextStep().?;
    try std.testing.expectEqual(@as(?Recalled, newest.at), step.from);
    const ticket = input.typed("\r").message;
    try std.testing.expectEqual(Landing.stale, input.land(step, newest));
    try std.testing.expectEqualStrings("", input.composition().bytes);
    try std.testing.expectEqualStrings("newest", try input.message(ticket));
    try input.release(ticket);

    input.press(true);
    input.press(false);
    try std.testing.expect(input.nextStep() == null);
    input.press(true);
    step = input.nextStep().?;
    for (0..2) |_| input.press(true);
    input.press(false);
    try input.fill(io, file, input.land(step, newest).show);
    step = input.nextStep().?;
    try std.testing.expect(step.older and input.nextStep() == null);
    input.press(false);
    try std.testing.expectEqual(Landing.oldest, input.land(step, null));
    try std.testing.expectEqualStrings("newest", input.composition().bytes);
    step = input.nextStep().?;
    try std.testing.expect(!step.older);
    try std.testing.expectEqual(Landing.emptied, input.land(step, null));
    try std.testing.expectEqualStrings("", input.composition().bytes);
    try std.testing.expect(input.recall.shown == null);
    input.press(false);
    try std.testing.expect(input.nextStep() == null);

    const Ending = enum { empty, text, blurred, overflow };
    const Arrival = enum { before_fragment, after_fragment, after_end };
    for (std.enums.values(Ending)) |ending| for (std.enums.values(Arrival)) |arrival| {
        if (ending == .empty and arrival == .after_fragment) continue;
        errdefer std.debug.print("paste ending={s}, recall arrival={s}\n", .{ @tagName(ending), @tagName(arrival) });
        input.restore(.{ .bytes = "abc", .cursor = 1, .anchor = newest.at });
        input.press(true);
        step = input.nextStep().?;
        input.press(true);
        _ = input.appEvent(keymap.every, .paste_start, true, .{ .message = false, .command = true });
        try std.testing.expect(try input.batchPaste(std.testing.allocator));
        if (arrival != .before_fragment) {
            _ = input.appEvent(keymap.every, .paste_start, true, .{ .message = false, .command = true });
            try std.testing.expect(try input.batchPaste(std.testing.allocator));
        }
        try std.testing.expectEqualStrings("abc", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 1), input.composition().cursor);
        try std.testing.expectEqual(@as(?Recalled, newest.at), input.snapshot().anchor);
        if (arrival == .before_fragment) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
        try std.testing.expect(input.nextStep() == null);

        switch (ending) {
            .empty => {},
            .text, .blurred => {
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "é" } }, true, .{ .message = false, .command = true });
                if (arrival == .after_fragment) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "y" } }, true, .{ .message = false, .command = true });
                if (ending == .blurred) _ = input.appEvent(keymap.every, .focus_out, true, .{ .message = false, .command = true });
            },
            .overflow => {
                const too_much: [capacity]u8 = @splat('x');
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = &too_much } }, true, .{ .message = false, .command = true });
                if (arrival == .after_fragment) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
            },
        }
        const end = input.appEvent(keymap.every, .paste_end, false, .{ .message = false, .command = true });
        if (ending == .overflow) try std.testing.expectEqual(keymap.Refusal.paste_overflow, end.editor.refused);
        const inserted = ending == .text or ending == .blurred;
        try std.testing.expectEqualStrings(if (inserted) "aéybc" else "abc", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, if (inserted) 4 else 1), input.composition().cursor);
        try std.testing.expect(input.nextStep() == null);

        const recall_again = ending == .empty and arrival == .after_end;
        if (recall_again) {
            try std.testing.expectEqual(@as(?Recalled, newest.at), input.snapshot().anchor);
            input.press(true);
            try std.testing.expect(input.nextStep() == null);
        }
        if (arrival == .after_end) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
        if (!recall_again) {
            try std.testing.expect(input.nextStep() == null);
            input.clear();
            input.press(true);
        }
        const fresh = input.nextStep().?;
        try std.testing.expectEqual(Landing{ .show = newest }, input.land(fresh, newest));
    };
}

test "quote insertion fills only missing breaks before each selection" {
    const gpa = std.testing.allocator;
    const input = try gpa.create(Self);
    defer gpa.destroy(input);
    for ([_]struct { prefix: []const u8, gap: []const u8 }{
        .{ .prefix = "", .gap = "" },
        .{ .prefix = "  ", .gap = "" },
        .{ .prefix = "\n \t", .gap = "" },
        .{ .prefix = "text  ", .gap = "\n\n" },
        .{ .prefix = "text\n", .gap = "\n" },
        .{ .prefix = "text\n  ", .gap = "\n" },
        .{ .prefix = "text\n \n", .gap = "" },
        .{ .prefix = "text\n\n\n", .gap = "" },
    }) |case| {
        input.init();
        input.editor().restore(case.prefix, case.prefix.len, null);
        for ([_][]const u8{ "one", "two" }) |body| {
            try std.testing.expectEqual(Editor.KeyOutcome.redraw, try input.insertQuote(gpa, input.insertionTarget().?, body));
        }
        const expected = try std.mem.concat(gpa, u8, &.{ case.prefix, case.gap, "> one\n\n> two\n" });
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, input.composition().bytes);
        try std.testing.expectEqual(expected.len, input.composition().cursor);
    }
}

test "quote insertion preserves draft banks revision and caret ownership" {
    const gpa = std.testing.allocator;
    const self = try gpa.create(Self);
    defer gpa.destroy(self);
    self.init();
    const ticket = self.submitText("loaned original");
    _ = self.append("leftRIGHT");
    self.editors[self.drafts.bank()].setCursor(4);
    const target = self.insertionTarget().?;
    const revision = self.revision;
    try std.testing.expectEqual(Editor.KeyOutcome.redraw, try self.insertQuote(gpa, target, "雪e\u{301}\n\n  indented"));
    try std.testing.expectEqualStrings("left\n\n> 雪e\u{301}\n>\n>   indented\nRIGHT", self.composition().bytes);
    try std.testing.expectEqual(@as(usize, "left\n\n> 雪e\u{301}\n>\n>   indented\n".len), self.composition().cursor);
    try std.testing.expectEqual(revision + 1, self.revision);
    try std.testing.expectEqualStrings("loaned original", try self.message(ticket));
    const after = self.composition();
    try std.testing.expectEqual(Editor.KeyOutcome.none, try self.insertQuote(gpa, target, "stale"));
    try std.testing.expectEqualStrings(after.bytes, self.composition().bytes);
    const moved = self.insertionTarget().?;
    self.editors[self.drafts.bank()].setCursor(0);
    try std.testing.expectEqual(Editor.KeyOutcome.none, try self.insertQuote(gpa, moved, "stale caret"));
    try std.testing.expectEqual(@as(usize, 0), self.composition().cursor);
}

test "quote insertion overflow leaves the draft usable and untouched" {
    const gpa = std.testing.allocator;
    const self = try gpa.create(Self);
    defer gpa.destroy(self);
    self.init();
    var text: [capacity - 1]u8 = @splat('a');
    _ = self.append(&text);
    self.editors[self.drafts.bank()].setCursor(3);
    const target = self.insertionTarget().?;
    const revision = self.revision;
    try std.testing.expectEqual(Editor.KeyOutcome{ .refused = .overflow }, try self.insertQuote(gpa, target, "a"));
    try std.testing.expectEqualStrings(&text, self.composition().bytes);
    try std.testing.expectEqual(@as(usize, 3), self.composition().cursor);
    try std.testing.expectEqual(revision, self.revision);
    try std.testing.expectEqual(null, self.editors[self.drafts.bank()].rejected);
    try std.testing.expect(self.typed("\r") == .message);
}

test "quote insertion never moves an existing regional indicator suffix into the quote" {
    const gpa = std.testing.allocator;
    const self = try gpa.create(Self);
    defer gpa.destroy(self);
    self.init();
    _ = self.append("🇧 original suffix");
    self.editors[self.drafts.bank()].setCursor(0);
    try std.testing.expectEqual(Editor.KeyOutcome.redraw, try self.insertQuote(gpa, self.insertionTarget().?, "🇦"));
    try std.testing.expectEqualStrings("> 🇦\n🇧 original suffix", self.composition().bytes);
    try std.testing.expectEqual(@as(usize, "> 🇦\n".len), self.composition().cursor);
}

test "composer undo restores the last kill and original Unicode caret once" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    const original = "α betaTAIL";
    const caret = "α beta".len;
    for ([_][]const u8{ "\x1f", "\x1b[95;5u", "\x1b[45;6u", "\x1b[45:95;6u", "\x1b[27;5;95~", "\x1a", "\x1b[122;5u" }) |undo_key| {
        errdefer std.debug.print("undo key {any}\n", .{undo_key});
        for ([_][]const u8{ "\x15", "\x0b", "\x17" }, [_][]const u8{ "TAIL", "α beta", "α TAIL" }) |kill_key, remaining| {
            input.restore(.{ .bytes = original, .cursor = caret });
            _ = input.typed(kill_key);
            try std.testing.expectEqualStrings(remaining, input.composition().bytes);
            _ = input.typed("\x01\x15\x1b[200~\x1b[201~");
            _ = input.typed(undo_key);
            try std.testing.expectEqualStrings(original, input.composition().bytes);
            try std.testing.expectEqual(caret, input.composition().cursor);
            _ = input.typed("\x01");
            _ = input.typed(undo_key);
            try std.testing.expectEqual(0, input.composition().cursor);
        }
    }
}

test "batched composer paste commits exactly once on end or blur and leaves the next key separate" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    defer input.deinit();
    for ([_][]const u8{ "\x1b[201~", "\x1b[O" }) |end| {
        input.restore(.{ .bytes = "leftTAIL", .cursor = 4 });
        const before = input.revision;
        _ = input.typed("\x1b[200~");
        try std.testing.expect(try input.batchPaste(std.testing.allocator));
        for ([_][]const u8{ "- **item**\r", "\n字\t", "👩‍💻e\u{301}" }) |part| {
            _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = part } }, true, .{ .message = true, .command = true });
            try std.testing.expectEqualStrings("leftTAIL", input.composition().bytes);
        }
        _ = input.typed(end);
        try std.testing.expectEqual(before + 1, input.revision);
        try std.testing.expectEqualStrings("left- **item**\n字\t👩‍💻e\u{301}TAIL", input.composition().bytes);
        _ = input.typed("\x1fZ");
        try std.testing.expectEqualStrings("leftZTAIL", input.composition().bytes);
    }
}

test "batched composer paste accepts capacity in CRLFs and rolls back the first excess byte without replacing undo" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    defer input.deinit();
    var line: [1024]u8 = undefined;
    for (&line, 0..) |*byte, i| byte.* = if (i % 2 == 0) '\r' else '\n';
    for ([_]bool{ false, true }) |over| {
        input.restore(.{ .bytes = "word", .cursor = 4 });
        _ = input.typed("\x17\x1b[200~");
        try std.testing.expect(try input.batchPaste(std.testing.allocator));
        for (0..capacity / 512) |_| {
            _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = &line } }, true, .{ .message = true, .command = true });
        }
        if (over) _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = 'x', .text = "x" } }, true, .{ .message = true, .command = true });
        const end = input.typed("\x1b[201~");
        if (over) try std.testing.expectEqual(keymap.Refusal.paste_overflow, end.editor.refused);
        try std.testing.expectEqual(if (over) @as(usize, 0) else capacity, input.composition().bytes.len);
        _ = input.typed("\x1f");
        try std.testing.expectEqualStrings(if (over) "word" else "", input.composition().bytes);
    }
}

test "batched composer paste keeps the same valid prefix and refusal on controls and malformed input" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    defer input.deinit();
    for ([_][]const u8{ "ab\x03cd", "ab\xffcd", "ab\u{200b}cd" }) |invalid| {
        for ([_]bool{ false, true }) |batched| {
            input.restore(.{ .bytes = "leftTAIL", .cursor = 4 });
            _ = input.typed("\x1b[200~");
            if (batched) {
                try std.testing.expect(try input.batchPaste(std.testing.allocator));
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = invalid[0..2] } }, true, .{ .message = true, .command = true });
                try std.testing.expectEqualStrings("leftTAIL", input.composition().bytes);
            }
            var events = @import("testing/app_events.zig").Events.continuing(if (batched) invalid[2..] else invalid, true);
            while (events.next()) |event| {
                const result = input.appEvent(keymap.every, event, events.pasting, .{ .message = true, .command = true });
                try std.testing.expect(result == .editor and result.editor != .action);
            }
            _ = input.typed("\x1b[201~");
            try std.testing.expectEqualStrings("leftabTAIL", input.composition().bytes);
            try std.testing.expectEqual(keymap.Refusal.invalid, input.snapshot().rejected.?);
            try std.testing.expectEqual(keymap.Refusal.invalid, input.typed("\x1f\r").editor.refused);
            try std.testing.expect(input.draftEmpty());
        }
    }
    _ = input.typed("\x1b[200~");
    try std.testing.expect(try input.batchPaste(std.testing.allocator));
}

test "restoring a failed submission preserves a newer pending paste" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    defer input.deinit();
    const ticket = input.typed("old\r").message;
    _ = input.typed("\x1b[200~");
    try std.testing.expect(try input.batchPaste(std.testing.allocator));
    _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = vaxis.Key.multicodepoint, .text = "new" } }, true, .{ .message = true, .command = true });
    try input.restoreSubmitted(ticket);
    _ = input.typed("\x1b[201~!");
    try std.testing.expectEqualStrings("new!", input.composition().bytes);
}

test "composer undo treats a multiline paste or blur as one edit and preserves images" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    defer input.deinit();
    for ([_][]const u8{ "\x1b[201~", "\x1b[O" }) |end| {
        input.restore(.{ .bytes = "leftTAIL", .cursor = 4 });
        try input.addImage(try Image.validate(@embedFile("codecs/fixtures/image-input/pixel.png")));
        _ = input.typed("\x1b[200~α\rb");
        _ = input.typed(end);
        try std.testing.expectEqualStrings("leftα\nbTAIL", input.composition().bytes);
        _ = input.typed("\x01\x1f");
        try std.testing.expectEqualStrings("leftTAIL", input.composition().bytes);
        try std.testing.expectEqual(4, input.composition().cursor);
        try std.testing.expectEqual(1, input.images().len);
    }
}

test "composer undo survives paste overflow after a partial insertion" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    _ = input.typed("keep word\x17\x1b[200~partial");
    const too_much: [capacity]u8 = @splat('x');
    _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = 0, .text = &too_much } }, true, .{ .message = true, .command = true });
    try std.testing.expectEqual(keymap.Refusal.paste_overflow, input.typed("\x1b[201~").editor.refused);
    try std.testing.expectEqualStrings("keep ", input.composition().bytes);
    _ = input.typed("\x1f");
    try std.testing.expectEqualStrings("keep word", input.composition().bytes);
}

test "composer undo expires on typing, send, restore and recall" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    _ = input.typed("keep word\x17x\x1f");
    try std.testing.expectEqualStrings("keep x", input.composition().bytes);
    const ticket = input.typed("\x17\r").message;
    _ = input.typed("\x1f");
    try std.testing.expect(input.draftEmpty());
    try std.testing.expectEqualStrings("keep ", try input.message(ticket));
    try input.release(ticket);
    _ = input.typed("old\x15");
    input.restore(.{ .bytes = "next", .cursor = 4 });
    _ = input.typed("\x1f");
    try std.testing.expectEqualStrings("next", input.composition().bytes);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "history", 0);
    const found: Found = .{ .at = .{ .position = 1, .end = 1 }, .length = 7 };
    _ = input.typed("\x15");
    input.press(true);
    try std.testing.expectEqual(Landing{ .show = found }, input.land(input.nextStep().?, found));
    try input.fill(io, file, found);
    _ = input.typed("\x1f");
    try std.testing.expectEqualStrings("history", input.composition().bytes);
}

test "composer undo redraws the chat once after a deletion" {
    const input = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(input);
    input.init();
    _ = input.typed("recover this\x15");
    const keys = @import("tui_keys.zig").session;
    const undo_key = vaxis.vxfw.Event{ .key_press = .{ .codepoint = 'z', .mods = .{ .ctrl = true } } };
    const admits = Admits{ .message = true, .command = true };
    try std.testing.expect(input.appEvent(keys, undo_key, false, admits).editor == .redraw);
    try std.testing.expectEqualStrings("recover this", input.composition().bytes);
    try std.testing.expect(input.appEvent(keys, undo_key, false, admits).editor == .none);
}
