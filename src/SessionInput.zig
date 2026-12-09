const std = @import("std");
const Editor = @import("DraftEditor.zig");
const keymap = @import("keymap.zig");
const slash_commands = @import("slash_commands.zig").conversation;
const draft_recall = @import("draft_recall.zig");
const draft_loan = @import("draft_loan.zig");
const Self = @This();
const media = @import("input_media.zig");
const parts = @import("input_parts.zig");
const protocol = @import("protocol.zig");

/// A pasted image as the draft holds it: its identity alone. Its bytes live in the TUI's draft image store, named by
/// the digest, so a draft holds any size of image without holding its bytes.
pub const Image = struct {
    identity: parts.Identity,

    /// Checks `bytes` is a whole PNG or JPEG within the per-message image limit the Host enforces.
    pub fn validate(bytes: []const u8) !Image {
        var scanner = try media.Scanner.init(bytes.len, null, .{});
        var allowance = bytes.len;
        _ = try scanner.advance(bytes, &allowance);
        return .{ .identity = .{ .length = bytes.len, .digest = protocol.contentDigest(bytes), .kind = .{ .image = .{ .media = try scanner.finish() } } } };
    }

    pub fn digest(self: Image) [32]u8 {
        return self.identity.digest;
    }
};

/// The caption text takes one of the Host's `max_parts`, so a draft holds at most one image fewer than that.
pub const max_images = parts.max_parts - 1;
/// Draft image lists are heap-held from this allocator; `Images.deinit` returns them.
const images_gpa = std.heap.smp_allocator;
/// The images a draft holds, in paste order.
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
pub const Ticket = struct { owner: *const Self, serial: u64 };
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
pub const Step = struct { from: ?Recalled, older: bool, revision: u64 };
pub const Found = struct { at: Recalled, length: usize, slash: bool };
/// What a submit may start: a message to the selected chat, and a slash command.
pub const Admits = struct { message: bool, command: bool };
pub const Landing = union(enum) {
    stale,
    oldest,
    emptied,
    show: Found,
};

/// The typed draft held while the keys browse: Down past the newest message brings it back. The bytes
/// are copied at the first Up, because the box keeps the typed text until a sent message replaces it;
/// the images stay in the box until that replacement too, then move here.
const Stash = struct { bytes: [capacity]u8, length: usize, cursor: usize, images: Images };

banks: [2][capacity]u8 = undefined,
editors: [2]Editor = undefined,
attachments: [2]Images = @splat(.{}),
drafts: draft_loan.State = .{},
recall: draft_recall.Recall = .{},
revision: u64 = 0,
stash: ?Stash = null,

pub fn init(self: *Self) void {
    self.* = .{};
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
/// Where a clipboard read lands: the draft position, and app_input's paste destination generation,
/// which changes whenever the draft stopped taking pastes in between.
pub const PasteTarget = struct { generation: u64, insertion: Insertion };

pub fn insertionTarget(self: *const Self) ?Insertion {
    const current = &self.editors[self.drafts.bank()];
    if (!current.takesInsertion()) return null;
    return .{ .owner = self, .revision = self.revision, .bank = self.drafts.bank(), .caret = current.cursor() };
}

pub fn insertQuote(self: *Self, gpa: std.mem.Allocator, target: Insertion, body: []const u8) !Editor.KeyOutcome {
    if (!std.meta.eql(self.insertionTarget(), @as(?Insertion, target)) or body.len == 0) return .none;
    const draft = self.composition();
    const leading = target.caret != 0 and draft.bytes[target.caret - 1] != '\n';
    var length: usize = @intFromBool(leading);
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
    if (leading) try out.writeByte('\n');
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
    if (current.edits != edits) self.changed();
    return outcome;
}

/// The editor the draft is typed into now; the other bank holds a sent message until it is released.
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

/// The draft to keep when the chat is left: the person's typed text, and the images that go with it. A sent
/// message shown while browsing is only a view, so the typed draft it stands in for is what is kept.
pub fn kept(self: *const Self) Kept {
    if (self.recalled()) if (self.stash) |*held| return .{
        .snapshot = .{ .bytes = held.bytes[0..held.length], .cursor = held.cursor },
        .images = held.images.slice(),
    };
    return .{ .snapshot = self.snapshot(), .images = self.images() };
}

pub fn restore(self: *Self, draft: Snapshot) void {
    self.restoreWithImages(draft, .{});
}

/// Takes ownership of `attachments`. A held stash goes back into the box first, so nothing it holds is
/// released unseen; the snapshot then replaces the box. Snapshot() does not carry the stash, so a typed
/// draft held mid-browse is not kept across a restore: it is returned to the box, then replaced.
pub fn restoreWithImages(self: *Self, draft: Snapshot, attachments: Images) void {
    std.debug.assert(draft.bytes.len <= capacity and draft.cursor <= draft.bytes.len);
    self.restoreStash();
    self.clear();
    self.attachments[self.drafts.bank()] = attachments;
    const current = &self.editors[self.drafts.bank()];
    current.restore(draft.bytes, draft.cursor, draft.rejected);
    _ = self.recall.update(.{ .shows = draft.anchor });
}

pub fn appEvent(self: *Self, comptime keys: anytype, event: @import("vaxis").vxfw.Event, pasting: bool, admits: Admits) Event(@TypeOf(keys).Action) {
    if (event == .paste_start) {
        _ = self.recall.update(.paste_started);
        self.settle();
    }
    const outcome = self.tracked(keymap.Outcome(@TypeOf(keys).Action), Editor.appEvent, .{ keys, event, pasting });
    if (outcome == .action and self.images().len != 0 and event == .key_press and @import("keypress.zig").named(event.key_press) == .ctrl_d)
        return .{ .editor = .none };
    return self.accept(@TypeOf(keys).Action, outcome, admits);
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

fn accept(self: *Self, comptime Action: type, outcome: keymap.Outcome(Action), admits: Admits) Event(Action) {
    if (outcome == .refused and outcome.refused.endsLine()) self.clear();
    if (outcome != .submit) return .{ .editor = outcome };
    const bytes = self.composition().bytes;
    if (self.draftEmpty()) return .{ .editor = outcome };
    if (self.images().len == 0) switch (slash_commands.draftOf(bytes)) {
        .command => return if (admits.command) .command else .busy,
        .message, .word => {},
    };
    if (!admits.message or self.drafts.lent()) return .busy;
    return .{ .message = self.seal(false, bytes.len) };
}

pub fn submitText(self: *Self, text: []const u8) Ticket {
    std.debug.assert(!self.drafts.lent() and text.len <= capacity);
    @memcpy(self.banks[self.drafts.bank()][0..text.len], text);
    return self.seal(true, text.len);
}

/// Sending a recalled message leaves the typed draft it stood in for: the stash comes back into the emptied box.
fn seal(self: *Self, literal: bool, length: usize) Ticket {
    var held = self.stash;
    self.stash = null;
    if (!self.recalled()) if (held) |*draft| {
        draft.images.deinit();
        held = null;
    };
    const typing = self.drafts.bank();
    const serial = self.drafts.lend(literal, length, if (literal) length else self.composition().cursor);
    self.editors[typing] = self.empty(typing);
    self.clear();
    if (held) |draft| {
        self.attachments[self.drafts.bank()] = draft.images;
        self.editors[self.drafts.bank()].restore(draft.bytes[0..draft.length], draft.cursor, null);
        self.changed();
    }
    return .{ .owner = self, .serial = serial };
}

pub fn clear(self: *Self) void {
    self.editors[self.drafts.bank()] = self.empty(self.drafts.bank());
    self.dropImages();
}

/// Clears the box and the typed draft held while browsing: Escape twice in a row asks for this.
pub fn discardDraft(self: *Self) void {
    self.dropStash();
    self.clear();
}

/// Adds `attachment` after the held images, unless the draft already holds `max_images`.
pub fn addImage(self: *Self, attachment: Image) (error{TooManyImages} || std.mem.Allocator.Error)!void {
    const held = &self.attachments[self.drafts.bank()];
    if (held.items.items.len == max_images) return error.TooManyImages;
    try held.items.append(images_gpa, attachment);
    self.changed();
}

/// Removes the image at `index` in paste order, if the draft holds one there; later images move up.
pub fn dropImage(self: *Self, index: usize) void {
    const held = &self.attachments[self.drafts.bank()];
    if (index >= held.items.items.len) return;
    _ = held.items.orderedRemove(index);
    self.changed();
}

fn dropImages(self: *Self) void {
    self.attachments[self.drafts.bank()].deinit();
    self.changed();
}

pub fn images(self: *const Self) []const Image {
    return self.attachments[self.drafts.bank()].slice();
}

pub fn draftEmpty(self: *const Self) bool {
    return self.images().len == 0 and !self.textTyped();
}

/// The draft holds text; an image alone is not typing.
pub fn textTyped(self: *const Self) bool {
    return self.composition().bytes.len != 0;
}

/// Every image this composer holds: the draft being typed and a submitted Message not yet released.
pub fn heldImages(self: *const Self) [2][]const Image {
    return .{ self.attachments[0].slice(), self.attachments[1].slice() };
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
    self.dropStash();
    for (&self.attachments) |*held| held.deinit();
}

/// An edit makes the draft the person's own: a shown message is forgotten, owed steps drop, and the
/// stash goes with them, because the box now holds the edited text.
fn changed(self: *Self) void {
    self.dropStash();
    self.revision +%= 1;
    _ = self.recall.update(.edited);
}

/// Up (older) or Down was pressed on a draft that browses sent messages: the caller has decided
/// it does (see session_keys.editorAction). The first Up holds the typed draft in the stash.
/// Up (older) or Down was pressed on a draft that browses sent messages: the caller has decided
/// it does (see session_keys.editorAction). The first press on a typed draft holds it in the stash.
pub fn press(self: *Self, older: bool) void {
    if (!self.recalled() and self.stash == null) self.holdDraft();
    std.debug.assert(self.recall.update(.{ .pressed = older }) == .queued);
}

/// The draft shows a sent message the person has not edited.
pub fn recalled(self: *const Self) bool {
    return self.recall.shown != null;
}

/// The keys browse: a sent message is shown or a recall is pending. Exactly then the stash is held.
pub fn browsing(self: *const Self) bool {
    return self.recall.browsing();
}

/// The typed draft is held while the keys browse.
pub fn stashed(self: *const Self) bool {
    return self.stash != null;
}

/// Copies the typed draft into the stash. The box keeps its text and images until a sent message replaces it.
fn holdDraft(self: *Self) void {
    const draft = self.composition();
    var held: Stash = .{ .bytes = undefined, .length = draft.bytes.len, .cursor = draft.cursor, .images = .{} };
    @memcpy(held.bytes[0..draft.bytes.len], draft.bytes);
    self.stash = held;
}

/// Puts the held draft back in the box, with its caret and its images, and drops the stash. A typed box
/// still holds its own images; a box showing a sent message has had them moved into the stash.
fn restoreStash(self: *Self) void {
    var held = self.stash orelse return;
    self.stash = null;
    if (self.recalled()) {
        self.attachments[self.drafts.bank()].deinit();
        self.attachments[self.drafts.bank()] = held.images;
    } else held.images.deinit();
    self.editors[self.drafts.bank()].restore(held.bytes[0..held.length], held.cursor, null);
    self.changed();
}

fn dropStash(self: *Self) void {
    if (self.stash) |*held| held.images.deinit();
    self.stash = null;
}

/// Ends the stash once the keys no longer browse. The box then keeps what it shows, which is the typed
/// draft: a sent message in the box keeps the browse going.
fn settle(self: *Self) void {
    if (!self.browsing()) self.dropStash();
}

pub fn nextStep(self: *Self) ?Step {
    const effect = self.recall.update(.poll);
    self.settle();
    return switch (effect) {
        .read => |read| .{ .from = read.from, .older = read.older, .revision = self.revision },
        .none => null,
        else => unreachable,
    };
}

pub fn abandonStep(self: *Self) void {
    _ = self.recall.update(.abandoned);
    self.settle();
}

pub fn land(self: *Self, step: Step, found: ?Found) Landing {
    const effect = self.recall.update(.{ .landed = .{ .older = step.older, .same_draft = step.revision == self.revision, .found = found != null } });
    // A show keeps the browse going (its fill shows the message), so only the other answers settle here.
    const landing: Landing = switch (effect) {
        .show => return .{ .show = found.? },
        .stale => .stale,
        .oldest => .oldest,
        .emptied => {
            if (self.stashed()) self.restoreStash() else self.clear();
            return .emptied;
        },
        else => unreachable,
    };
    self.settle();
    return landing;
}

/// Shows the sent message `found` in the box. The read lands in a scratch buffer, so a failed read leaves
/// the box, and a held typed draft, as they were. A typed box moves its images into the stash first.
pub fn fill(self: *Self, io: std.Io, file: std.Io.File, found: Found) !void {
    errdefer self.settle();
    var scratch: [capacity]u8 = undefined;
    const start = @intFromBool(found.slash);
    if (found.slash) scratch[0] = '/';
    if (try file.readPositionalAll(io, scratch[start..][0..found.length], 0) != found.length) return error.TruncatedDisplayScratch;
    const length = start + found.length;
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
    self.revision +%= 1;
    _ = self.recall.update(.{ .shows = found.at });
}

pub fn message(self: *const Self, ticket: Ticket) ![]const u8 {
    const submitted = try self.checked(ticket);
    const bytes = self.banks[submitted.bank][0..submitted.length];
    return if (!submitted.literal and self.attachments[submitted.bank].slice().len == 0 and std.mem.startsWith(u8, bytes, "//")) bytes[1..] else bytes;
}

pub fn messageImages(self: *const Self, ticket: Ticket) ![]const Image {
    return self.attachments[(try self.checked(ticket)).bank].slice();
}

pub fn release(self: *Self, ticket: Ticket) !void {
    try self.owns(ticket);
    const submitted = try self.drafts.release(ticket.serial);
    self.editors[submitted.bank] = self.empty(submitted.bank);
    self.attachments[submitted.bank].deinit();
}

/// Reclaim a submitted draft when its composer has held editing during admission. A refused recalled message
/// does not come back: the box already holds the typed draft it stood in for (see seal), and the message stays
/// in the chat's sent history, where Up finds it again.
pub fn restoreSubmitted(self: *Self, ticket: Ticket) !void {
    _ = try self.checked(ticket);
    if (!self.draftEmpty()) return self.release(ticket);
    const submitted = try self.drafts.reclaim(ticket.serial);
    self.editors[submitted.bank].restore(self.banks[submitted.bank][0..submitted.length], submitted.cursor, null);
    self.changed();
}

fn checked(self: *const Self, ticket: Ticket) !draft_loan.Loan {
    try self.owns(ticket);
    return self.drafts.held(ticket.serial);
}

fn owns(self: *const Self, ticket: Ticket) error{SubmissionChanged}!void {
    if (ticket.owner != self) return error.SubmissionChanged;
}

/// A submitted message is out and the chat has not taken or returned it.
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
    const found: Found = .{ .at = .{ .position = 7, .end = 9 }, .length = "aéZ".len, .slash = false };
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

test "a recalled Message is the draft until an edit, never a caret move" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "/copy\nagain", 0);
    var input: Self = undefined;
    input.init();
    const found: Found = .{ .at = .{ .position = 7, .end = 9 }, .length = "/copy\nagain".len, .slash = true };
    try input.fill(io, file, found);
    try std.testing.expectEqualStrings("//copy\nagain", input.composition().bytes);
    try std.testing.expectEqual(@as(usize, 12), input.composition().cursor);
    _ = input.typed("\x1b[A\x1b[D\x1b[C\x01\x05\x1b[B");
    try std.testing.expectEqual(found.at, input.recall.shown.?);
    for ([_][]const u8{ "x", "\x7f", "\x01\x1b[3~", "\x15", "\x1b[200~p\x1b[201~", "\xff", "\xc3\xa9", "\x1b[200~\n\xcc\x81\x1b[201~" }) |edit| {
        try input.fill(io, file, found);
        const revision = input.revision;
        _ = input.typed(edit);
        try std.testing.expect(input.recall.shown == null);
        try std.testing.expect(input.revision != revision);
    }
    try input.fill(io, file, .{ .at = found.at, .length = 5, .slash = false });
    try std.testing.expectEqualStrings("/copy", input.composition().bytes);
    try std.testing.expectEqual(.command, std.meta.activeTag(input.typed("\r")));
    input.clear();
    try std.testing.expect(input.recall.shown == null);
}

test "a typed draft is stashed when browsing starts, and Down past the newest message brings it back with its caret" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6, .slash = false };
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

test "sending a recalled message, or leaving while one shows, keeps the typed draft it stood in for" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "recalled", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "newest", 0);
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6, .slash = false };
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
                const held = input.heldImages();
                try std.testing.expectEqual(1, held[0].len + held[1].len);
                try std.testing.expectEqualStrings("abc", input.kept().snapshot.bytes);
            },
            .refused => {
                const ticket = input.typed("\r").message;
                try input.restoreSubmitted(ticket);
                try std.testing.expect(!input.lent());
                try std.testing.expectEqualStrings("abc", input.composition().bytes);
                try std.testing.expectEqual(@as(usize, 2), input.composition().cursor);
                try std.testing.expectEqual(1, input.images().len);
                const held = input.heldImages();
                try std.testing.expectEqual(1, held[0].len + held[1].len);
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
                // The box still holds the typed draft, so that is what is sent, and nothing is left behind.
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
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6, .slash = false };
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
    const newest: Found = .{ .at = .{ .position = 9, .end = 9 }, .length = 6, .slash = false };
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
        if (arrival != .before_fragment) _ = input.appEvent(keymap.every, .paste_start, true, .{ .message = false, .command = true });
        try std.testing.expectEqualStrings("abc", input.composition().bytes);
        try std.testing.expectEqual(@as(usize, 1), input.composition().cursor);
        try std.testing.expectEqual(@as(?Recalled, newest.at), input.snapshot().anchor);
        if (arrival == .before_fragment) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
        try std.testing.expect(input.nextStep() == null);

        switch (ending) {
            .empty => {},
            .text, .blurred => {
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = 0, .text = "é" } }, true, .{ .message = false, .command = true });
                if (arrival == .after_fragment) try std.testing.expectEqual(Landing.stale, input.land(step, newest));
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = 0, .text = "y" } }, true, .{ .message = false, .command = true });
                if (ending == .blurred) _ = input.appEvent(keymap.every, .focus_out, true, .{ .message = false, .command = true });
            },
            .overflow => {
                const too_much: [capacity]u8 = @splat('x');
                _ = input.appEvent(keymap.every, .{ .key_press = .{ .codepoint = 0, .text = &too_much } }, true, .{ .message = false, .command = true });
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
    try std.testing.expectEqualStrings("left\n> 雪e\u{301}\n>\n>   indented\nRIGHT", self.composition().bytes);
    try std.testing.expectEqual(@as(usize, "left\n> 雪e\u{301}\n>\n>   indented\n".len), self.composition().cursor);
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
