const std = @import("std");
const vaxis = @import("vaxis");
const Viewport = @import("ConversationViewport.zig");
const Document = Viewport.Document;
const Position = Viewport.Position;
const ConsentPolicy = @import("session_consent.zig");
const feed_window = @import("feed_window.zig");
const Self = @This();

pub const ViewKind = enum { feed, inspection, details, action, message };
pub const FileView = enum { inspection, details, action };

/// What the view decision reads: the current view and whether an Action is held.
pub const ViewState = struct { view: ViewKind, held: bool };
pub const ViewEvent = union(enum) { show_message, leave_message, show_file: FileView, latest, adopt_action, release_action, withdraw_action };
/// `open` loads a file into the browsing document; `reopen_action` reloads the held Action and keeps how far it was read.
pub const ViewStep = union(enum) { view: ViewKind, open: FileView, reopen_action };

/// The one decision table for the screen's view; every writer of `view` goes through it.
pub fn nextView(state: ViewState, event: ViewEvent) ViewStep {
    return switch (event) {
        .show_message => .{ .view = .message },
        .leave_message, .latest => if (state.held) .reopen_action else .{ .view = .feed },
        .show_file => |file| .{ .open = file },
        .adopt_action => if (state.view == .feed) .{ .open = .action } else .{ .view = state.view },
        .release_action => .{ .view = .feed },
        .withdraw_action => .{ .view = if (state.view == .action) .feed else state.view },
    };
}

vx: vaxis.Vaxis = undefined,
memory: Memory = .{},
feed: feed_window.Window = .{},
anchor: feed_window.Feed = .{},
browsing: Document = .{},
staging: Document = .{},
view: ViewKind = .feed,
preview_complete: bool = true,
action_seen: Position = .{},
action_view: ?Source = null,
consent: ?ConsentPolicy.Pending = null,
drawn: struct { first: Position = .{}, rows: u16 = 0 } = .{},
height: u16 = 1,
colour: bool,

pub fn init(self: *Self, io: std.Io, environ: *std.process.Environ.Map, colour: bool) !void {
    self.* = .{ .colour = colour };
    self.vx = try vaxis.init(io, self.memory.allocator(), environ, .{});
    self.vx.caps.no_color = !colour;
}

pub fn deinit(self: *Self) void {
    self.vx.screen.deinit(self.memory.allocator());
    self.vx.screen_last.deinit(self.memory.allocator());
    std.debug.assert(self.memory.used == 0);
}

pub fn textLayout(self: *const Self) Viewport.Layout {
    return .{ .width = @max(1, self.vx.screen.width), .method = self.vx.caps.unicode };
}

pub fn setWidth(self: *Self, method: vaxis.gwidth.Method) void {
    if (self.vx.caps.unicode == method) return;
    self.invalidateLayout();
    self.vx.caps.unicode = method;
    self.vx.screen.width_method = method;
    inline for (.{ &self.browsing, &self.staging }) |document| {
        document.setWidthMethod(method);
    }
    self.vx.queueRefresh();
}

pub fn actionVisible(self: *const Self) bool {
    return self.view == .action;
}

pub fn actionRead(self: *const Self) bool {
    return self.action_seen.order(.end) == .eq;
}

fn invalidateLayout(self: *Self) void {
    self.action_seen = .{};
}

fn shownAction(self: *const Self) ConsentPolicy.Shown {
    return .{ .action_page = self.actionVisible(), .read = self.actionRead() };
}

pub fn adopt(self: *Self, io: std.Io, file: std.Io.File, action: u64, draft_empty: bool) !void {
    std.debug.assert(self.consent == null);
    self.consent = .{ .action = action, .presentation = .preview, .row = if (draft_empty) .selector else .draft };
    try self.prepareAction(io, file);
}

pub fn moveRow(self: *Self, row: ConsentPolicy.Row) void {
    const pending = &(self.consent orelse return);
    pending.row = row;
}

pub fn liveApproval(self: *const Self, command_blocked: bool) ConsentPolicy.Approval {
    return ConsentPolicy.project(self.consent, self.shownAction(), command_blocked).approval;
}

pub fn browse(self: *Self, down: bool, page: bool) void {
    std.debug.assert(self.view != .feed);
    self.viewed().browse(self.textLayout(), down, if (page) self.height else 1, self.height, null);
}

pub fn scrollFeed(self: *Self, rows: i32) void {
    self.anchor.scroll(self.feed.layoutEntries(self.textLayout()), self.height, rows, self.feed.edges());
}

pub fn dragScroll(self: *Self, up: bool) void {
    if (self.view == .feed) self.scrollFeed(if (up) -1 else 1) else self.browse(!up, false);
}

pub fn revealLine(self: *Self, line: usize) void {
    std.debug.assert(self.view == .inspection);
    const document = &self.browsing;
    const start = lineStart(document, line) orelse return;
    const layout = self.textLayout();
    const first = document.first(layout, self.height);
    if (start < first.offset or (start == first.offset and first.row != 0)) {
        document.top = .{ .offset = start };
    } else if (document.measure(layout, first, self.height).next.order(.{ .offset = start }) != .gt) {
        document.top = document.up(layout, .{ .offset = start }, self.height -| 1);
    }
}

fn lineStart(document: *const Document, line: usize) ?usize {
    var offset: usize = 0;
    for (0..line) |_| offset = document.nextLine(offset) orelse return null;
    return offset;
}

pub fn showMessage(self: *Self, io: std.Io, file: std.Io.File) !void {
    std.debug.assert(self.view == .feed);
    _ = try self.load(&self.staging, io, file);
    self.staging.top = .{};
    try self.step(.show_message, null);
}

pub fn leaveMessage(self: *Self) !void {
    std.debug.assert(self.view == .message);
    self.staging.clear();
    try self.step(.leave_message, null);
}

pub fn viewed(self: *Self) *Document {
    return switch (self.view) {
        .feed => unreachable,
        .message => &self.staging,
        .inspection, .details, .action => &self.browsing,
    };
}

pub fn latest(self: *Self) !void {
    try self.step(.latest, null);
}

const Source = struct { io: std.Io, file: std.Io.File };

fn viewState(self: *const Self) ViewState {
    return .{ .view = self.view, .held = self.action_view != null };
}

fn step(self: *Self, event: ViewEvent, source: ?Source) !void {
    switch (nextView(self.viewState(), event)) {
        .view => |view| self.view = view,
        .open => |view| try self.open(source.?, view),
        .reopen_action => {
            const seen = self.action_seen;
            try self.open(self.action_view.?, .action);
            self.action_seen = seen;
        },
    }
}

fn load(self: *Self, document: *Document, io: std.Io, file: std.Io.File) !bool {
    const length = (try file.stat(io)).size;
    document.clear();
    document.sidenotes = false;
    document.quotes = false;
    var buffer: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (offset < length and document.length < Viewport.capacity) {
        const wanted: usize = @intCast(@min(buffer.len, length - offset, Viewport.capacity - document.length));
        if (try file.readPositionalAll(io, buffer[0..wanted], offset) != wanted) return error.TruncatedDisplayScratch;
        try document.append(buffer[0..wanted]);
        offset += wanted;
    }
    document.setWidthMethod(self.vx.caps.unicode);
    try document.prepare();
    return offset == length;
}

pub fn showFile(self: *Self, io: std.Io, file: std.Io.File, view: FileView) !void {
    try self.step(.{ .show_file = view }, .{ .io = io, .file = file });
}

fn open(self: *Self, source: Source, view: FileView) !void {
    const io = source.io;
    const file = source.file;
    self.view = switch (view) {
        .inspection => .inspection,
        .details => .details,
        .action => .action,
    };
    const action = view == .action;
    const whole = try self.load(&self.browsing, io, file);
    self.browsing.quotes = action;
    self.browsing.top = .{};
    self.preview_complete = whole;
    if (action) {
        self.action_seen = .{};
        self.action_view = .{ .io = io, .file = file };
        if (self.consent) |*pending| pending.presentation = if (whole) .complete else .preview;
    }
}

pub fn refreshFile(self: *Self, io: std.Io, file: std.Io.File) !void {
    std.debug.assert(self.view == .inspection);
    const document = &self.browsing;
    const first = document.first(self.textLayout(), self.height).offset;
    const line = std.mem.count(u8, document.bytes[0..@min(first, document.length)], "\n");
    const whole = try self.load(document, io, file);
    var offset: usize = 0;
    for (0..line) |_| offset = 1 + (std.mem.indexOfScalarPos(u8, document.bytes[0..document.length], offset, '\n') orelse break);
    document.top = .{ .offset = offset };
    self.preview_complete = whole;
}

fn prepareAction(self: *Self, io: std.Io, file: std.Io.File) !void {
    self.invalidateLayout();
    self.action_view = .{ .io = io, .file = file };
    try self.step(.adopt_action, .{ .io = io, .file = file });
}

pub fn releaseAction(self: *Self) void {
    self.view = nextView(self.viewState(), .release_action).view;
    self.action_view = null;
}

pub fn withdrawAction(self: *Self) void {
    self.consent = null;
    self.view = nextView(self.viewState(), .withdraw_action).view;
    self.action_view = null;
    self.invalidateLayout();
}

/// The one record of a frame's size; `first` is the drawn document's top and is only read off the feed.
pub fn measured(self: *Self, size: vaxis.vxfw.Size, first: ?Position) void {
    self.height = size.height;
    self.vx.screen.width = size.width;
    if (self.view != .feed) self.drawn = .{ .first = first.?, .rows = size.height };
}

const Memory = struct {
    used: usize = 0,
    peak: usize = 0,
    const limit = 32 * 1024 * 1024;

    fn allocator(self: *Memory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn charge(length: usize) usize {
        const page = if (@import("builtin").is_test) @max(16384, std.heap.pageSize()) else std.heap.pageSize();
        return std.mem.alignForward(usize, length, page);
    }

    fn alloc(raw: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (length > limit) return null;
        const amount = charge(length);
        if (amount > limit - self.used) return null;
        const result = std.heap.page_allocator.rawAlloc(length, alignment, address) orelse return null;
        self.used += amount;
        if (@import("builtin").is_test) self.peak = @max(self.peak, self.used);
        return result;
    }

    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        self.used -= charge(bytes.len);
        std.heap.page_allocator.rawFree(bytes, alignment, address);
    }
};

test "SessionScreen feed scrolling includes tail and latest only changes the view" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    screen.vx.screen.width = 16;
    screen.height = 3;
    screen.feed.at_start = true;
    screen.feed.at_end = true;
    try screen.feed.append(&.{.{ .key = .{ .position = 10 }, .text = .{ .bytes = "0\n1\n2\n3\n" } }});
    screen.feed.tail_rows = 2;
    screen.scrollFeed(-1);
    try std.testing.expectEqual(@as(u32, 2), screen.anchor.anchor.at.line);
    const held = screen.anchor.anchor;
    screen.feed.at_end = false;
    screen.view = .inspection;
    try screen.latest();
    try std.testing.expectEqual(ViewKind.feed, screen.view);
    try std.testing.expectEqualDeep(held, screen.anchor.anchor);
    try std.testing.expect(!screen.anchor.following());
    try screen.browsing.append("one\ntwo\nthree\nfour\n");
    screen.view = .inspection;
    screen.browsing.top = .{};
    screen.browse(true, false);
    try std.testing.expectEqualDeep(held, screen.anchor.anchor);
    try std.testing.expectEqual(@as(usize, 4), screen.browsing.top.?.offset);
}

test "SUI-177 an Action is complete when its shown text fits, however many leader tags its raw file carries" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "\x1b[210m│\x1b[209m x\n";
    const text_per_line = "│ x\n".len;
    const fitting = Viewport.capacity / text_per_line;
    const file = try tmp.dir.createFile(std.testing.io, "action", .{ .read = true });
    defer file.close(std.testing.io);
    for ([_]struct { lines: usize, presentation: ConsentPolicy.Presentation }{
        .{ .lines = fitting, .presentation = .complete },
        .{ .lines = fitting + 1, .presentation = .preview },
    }) |case| {
        try file.setLength(std.testing.io, 0);
        var offset: u64 = 0;
        for (0..case.lines) |_| {
            try file.writePositionalAll(std.testing.io, line, offset);
            offset += line.len;
        }
        try std.testing.expect(offset > Viewport.capacity or case.presentation == .preview);
        screen.consent = null;
        screen.releaseAction();
        try screen.adopt(std.testing.io, file, 3, true);
        try std.testing.expectEqual(case.presentation, screen.consent.?.presentation);
        try std.testing.expectEqual(case.presentation == .complete, screen.preview_complete);
    }
}

const Row = struct { ViewKind, bool, ViewEvent, ViewStep };

/// Puts a fresh screen in `view` with or without a held Action, through the verbs; null when no verb sequence reaches it.
fn reach(screen: *Self, file: std.Io.File, view: ViewKind, held: bool) !?void {
    switch (view) {
        .feed => if (held) return null,
        .message => try screen.showMessage(std.testing.io, file),
        .inspection => try screen.showFile(std.testing.io, file, .inspection),
        .details => try screen.showFile(std.testing.io, file, .details),
        // An Action view always holds its Action.
        .action => if (held) try screen.showFile(std.testing.io, file, .action) else return null,
    }
    if (held and view != .action) try screen.prepareAction(std.testing.io, file);
}

fn fire(screen: *Self, file: std.Io.File, event: ViewEvent) !void {
    switch (event) {
        .show_message => try screen.showMessage(std.testing.io, file),
        .leave_message => try screen.leaveMessage(),
        .show_file => |view| try screen.showFile(std.testing.io, file, view),
        .latest => try screen.latest(),
        .adopt_action => try screen.prepareAction(std.testing.io, file),
        .release_action => screen.releaseAction(),
        .withdraw_action => screen.withdrawAction(),
    }
}

test "SUI-242 the screen's view follows message, file, latest and Action events, and a held Action is shown on leaving a message or asking for the latest" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "view", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, "one\ntwo\n", 0);
    const feed: ViewStep = .{ .view = .feed };
    const reopen: ViewStep = .reopen_action;
    const views = [_]ViewKind{ .feed, .inspection, .details, .action, .message };
    // Every view, held or not, against every event, with hand-written steps.
    var rows: [views.len * 2 * 9]Row = undefined;
    var count: usize = 0;
    for (views) |view| for ([_]bool{ false, true }) |held| {
        const stay: ViewStep = .{ .view = view };
        const off_action: ViewStep = if (view == .action) feed else stay;
        const adopted: ViewStep = if (view == .feed) .{ .open = .action } else stay;
        const left: ViewStep = if (held) reopen else feed;
        for ([_]struct { ViewEvent, ViewStep }{
            .{ .show_message, .{ .view = .message } },
            .{ .leave_message, left },
            .{ .{ .show_file = .inspection }, .{ .open = .inspection } },
            .{ .{ .show_file = .details }, .{ .open = .details } },
            .{ .{ .show_file = .action }, .{ .open = .action } },
            .{ .latest, left },
            .{ .adopt_action, adopted },
            .{ .release_action, feed },
            .{ .withdraw_action, off_action },
        }) |pair| {
            rows[count] = .{ view, held, pair[0], pair[1] };
            count += 1;
        }
    };
    var covered: std.EnumSet(std.meta.Tag(ViewEvent)) = .empty;
    for (rows) |row| {
        const view, const held, const event, const want = row;
        covered.insert(std.meta.activeTag(event));
        try std.testing.expectEqualDeep(want, nextView(.{ .view = view, .held = held }, event));
        // The verbs assert their own from-states: a message opens off the feed and is left from itself.
        switch (event) {
            .show_message => if (view != .feed) continue,
            .leave_message => if (view != .message) continue,
            else => {},
        }
        const screen = try std.testing.allocator.create(Self);
        defer std.testing.allocator.destroy(screen);
        try screen.init(std.testing.io, &environ, false);
        defer screen.deinit();
        (try reach(screen, file, view, held)) orelse continue;
        screen.action_seen = .{ .offset = 3 };
        try fire(screen, file, event);
        const to: ViewKind = switch (want) {
            .view => |kind| kind,
            .open => |kind| switch (kind) {
                .inspection => .inspection,
                .details => .details,
                .action => .action,
            },
            .reopen_action => .action,
        };
        try std.testing.expectEqual(to, screen.view);
        try std.testing.expectEqual(to == .action, screen.actionVisible());
        if (to != .feed) try std.testing.expectEqual(to == .message, screen.viewed() == &screen.staging);
        // Reopening the held Action keeps how far it was read; opening an Action starts it unread.
        if (want == .reopen_action) try std.testing.expectEqual(@as(usize, 3), screen.action_seen.offset);
        if (want == .open and want.open == .action) try std.testing.expectEqual(@as(usize, 0), screen.action_seen.offset);
    }
    try std.testing.expect(covered.eql(.full));
}

test "SessionScreen records a frame's measured size, and the drawn document only off the feed" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "measure", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, "one\ntwo\nthree\n", 0);
    var screen: Self = undefined;
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    screen.measured(.{ .width = 20, .height = 4 }, null);
    try std.testing.expectEqual(@as(u16, 20), screen.textLayout().width);
    try std.testing.expectEqual(@as(u16, 4), screen.height);
    try std.testing.expectEqual(@as(u16, 0), screen.drawn.rows);
    try screen.showFile(std.testing.io, file, .inspection);
    screen.measured(.{ .width = 12, .height = 3 }, .{ .offset = 5 });
    try std.testing.expectEqual(@as(u16, 12), screen.textLayout().width);
    try std.testing.expectEqual(@as(u16, 3), screen.drawn.rows);
    try std.testing.expectEqual(@as(usize, 5), screen.drawn.first.offset);
}
