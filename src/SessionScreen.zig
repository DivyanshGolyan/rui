const std = @import("std");
const vaxis = @import("vaxis");
const Viewport = @import("ConversationViewport.zig");
const Document = Viewport.Document;
const Position = Viewport.Position;
const ConsentPolicy = @import("session_consent.zig");
const feed_window = @import("feed_window.zig");
const Self = @This();

pub const ViewKind = enum {
    feed,
    inspection,
    details,
    action,
    message,

    /// The one decision table for `view`; every writer of the screen's view goes through it.
    pub fn next(view: ViewKind, event: ViewEvent) ViewKind {
        return switch (event) {
            .show_message => .message,
            .leave_message => |back| back,
            .show_file => |file| switch (file) {
                .inspection => .inspection,
                .details => .details,
                .action => .action,
            },
            .latest_feed, .release_action => .feed,
            .withdraw_action => if (view == .action) .feed else view,
        };
    }
};
pub const FileView = enum { inspection, details, action };
pub const ViewEvent = union(enum) { show_message, leave_message: ViewKind, show_file: FileView, latest_feed, release_action, withdraw_action };

vx: vaxis.Vaxis = undefined,
memory: Memory = .{},
feed: feed_window.Window = .{},
anchor: feed_window.Feed = .{},
browsing: Document = .{},
staging: Document = .{},
view: ViewKind = .feed,
preview_complete: bool = true,
action_seen: Position = .{},
action_view: ?struct { io: std.Io, file: std.Io.File } = null,
consent: ?ConsentPolicy.Pending = null,
message_return: ViewKind = .feed,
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
    self.message_return = self.view;
    self.view = self.view.next(.show_message);
}

pub fn leaveMessage(self: *Self) !void {
    std.debug.assert(self.view == .message);
    self.staging.clear();
    if (self.action_view != null) return self.latest();
    self.view = self.view.next(.{ .leave_message = self.message_return });
}

pub fn viewed(self: *Self) *Document {
    return switch (self.view) {
        .feed => unreachable,
        .message => &self.staging,
        .inspection, .details, .action => &self.browsing,
    };
}

pub fn latest(self: *Self) !void {
    if (self.action_view) |action| {
        const seen = self.action_seen;
        try self.showFile(action.io, action.file, .action);
        self.action_seen = seen;
    } else self.view = self.view.next(.latest_feed);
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
    self.view = self.view.next(.{ .show_file = view });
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
    if (self.view == .feed) try self.showFile(io, file, .action);
}

pub fn releaseAction(self: *Self) void {
    self.action_view = null;
    self.view = self.view.next(.release_action);
}

pub fn withdrawAction(self: *Self) void {
    self.consent = null;
    self.action_view = null;
    self.view = self.view.next(.withdraw_action);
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

const Row = struct { ViewKind, ViewEvent, ViewKind };

fn reach(screen: *Self, file: std.Io.File, view: ViewKind) !void {
    switch (view) {
        .feed => {},
        .message => try screen.showMessage(std.testing.io, file),
        .inspection => try screen.showFile(std.testing.io, file, .inspection),
        .details => try screen.showFile(std.testing.io, file, .details),
        .action => try screen.showFile(std.testing.io, file, .action),
    }
}

fn fire(screen: *Self, file: std.Io.File, event: ViewEvent) !void {
    switch (event) {
        .show_message => try screen.showMessage(std.testing.io, file),
        .leave_message => try screen.leaveMessage(),
        .show_file => |view| try screen.showFile(std.testing.io, file, view),
        .latest_feed => try screen.latest(),
        .release_action => screen.releaseAction(),
        .withdraw_action => screen.withdrawAction(),
    }
}

test "SUI-242 the screen's view follows message, file, latest and action events, and a message always returns where it left" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "view", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, "one\ntwo\n", 0);
    // Every view against every event. The verbs assert their own from-states, so the
    // rows they cannot reach (show_message off the feed, leave_message off a message)
    // are checked on `next` alone.
    const rows = [_]Row{
        .{ .feed, .show_message, .message },
        .{ .feed, .{ .leave_message = .feed }, .feed },
        .{ .feed, .{ .show_file = .inspection }, .inspection },
        .{ .feed, .{ .show_file = .details }, .details },
        .{ .feed, .{ .show_file = .action }, .action },
        .{ .feed, .latest_feed, .feed },
        .{ .feed, .release_action, .feed },
        .{ .feed, .withdraw_action, .feed },
        .{ .inspection, .show_message, .message },
        .{ .inspection, .{ .leave_message = .feed }, .feed },
        .{ .inspection, .{ .show_file = .inspection }, .inspection },
        .{ .inspection, .{ .show_file = .details }, .details },
        .{ .inspection, .{ .show_file = .action }, .action },
        .{ .inspection, .latest_feed, .feed },
        .{ .inspection, .release_action, .feed },
        .{ .inspection, .withdraw_action, .inspection },
        .{ .details, .show_message, .message },
        .{ .details, .{ .leave_message = .feed }, .feed },
        .{ .details, .{ .show_file = .inspection }, .inspection },
        .{ .details, .{ .show_file = .details }, .details },
        .{ .details, .{ .show_file = .action }, .action },
        .{ .details, .latest_feed, .feed },
        .{ .details, .release_action, .feed },
        .{ .details, .withdraw_action, .details },
        .{ .action, .show_message, .message },
        .{ .action, .{ .leave_message = .feed }, .feed },
        .{ .action, .{ .show_file = .inspection }, .inspection },
        .{ .action, .{ .show_file = .details }, .details },
        .{ .action, .{ .show_file = .action }, .action },
        .{ .action, .latest_feed, .feed },
        .{ .action, .release_action, .feed },
        .{ .action, .withdraw_action, .feed },
        .{ .message, .show_message, .message },
        .{ .message, .{ .leave_message = .feed }, .feed },
        .{ .message, .{ .show_file = .inspection }, .inspection },
        .{ .message, .{ .show_file = .details }, .details },
        .{ .message, .{ .show_file = .action }, .action },
        .{ .message, .latest_feed, .feed },
        .{ .message, .release_action, .feed },
        .{ .message, .withdraw_action, .message },
    };
    const event_count = @typeInfo(std.meta.Tag(ViewEvent)).@"enum".field_names.len;
    var covered = std.mem.zeroes([event_count]bool);
    for (rows) |row| {
        const from, const event, const to = row;
        covered[@backingInt(std.meta.activeTag(event))] = true;
        try std.testing.expectEqual(to, from.next(event));
        const reachable = switch (event) {
            .show_message => from == .feed,
            .leave_message => from == .message,
            // An Action view always holds its Action, and `latest` shows a held Action, so the feed arm is never reached from `.action` through the verb.
            .latest_feed => from != .action,
            else => true,
        };
        if (!reachable) continue;
        const screen = try std.testing.allocator.create(Self);
        defer std.testing.allocator.destroy(screen);
        try screen.init(std.testing.io, &environ, false);
        defer screen.deinit();
        try reach(screen, file, from);
        try fire(screen, file, event);
        try std.testing.expectEqual(to, screen.view);
        try std.testing.expectEqual(to == .action, screen.actionVisible());
        if (to != .feed) try std.testing.expectEqual(to == .message, screen.viewed() == &screen.staging);
    }
    for (covered) |seen| try std.testing.expect(seen);

    // An Action adopted while a message is open is shown when the message is left.
    const screen = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    try screen.showMessage(std.testing.io, file);
    try screen.adopt(std.testing.io, file, 3, true);
    try std.testing.expectEqual(ViewKind.message, screen.view);
    try screen.leaveMessage();
    try std.testing.expectEqual(ViewKind.action, screen.view);
    try std.testing.expect(screen.actionVisible());
    // `latest` with an Action held shows that Action rather than the feed.
    try screen.latest();
    try std.testing.expectEqual(ViewKind.action, screen.view);
}

test "SUI-242 a frame's measured size is recorded, and the drawn document is only recorded off the feed" {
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
