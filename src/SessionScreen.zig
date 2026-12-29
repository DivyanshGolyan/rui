const std = @import("std");
const vaxis = @import("vaxis");
const Viewport = @import("ConversationViewport.zig");
const Document = Viewport.Document;
const Position = Viewport.Position;
const feed_window = @import("feed_window.zig");
const Self = @This();

const screen_view = @import("screen_view.zig");
pub const ViewKind = screen_view.Kind;

vx: vaxis.Vaxis = undefined,
memory: Memory = .{},
feed: feed_window.Window = .{},
anchor: feed_window.Feed = .{},
browsing: Document = .{},
view: ViewKind = .feed,
height: u16 = 1,
colour: bool,
live: bool = false,
lent: bool = false,

pub fn init(self: *Self, io: std.Io, environ: *std.process.Environ.Map, colour: bool) !void {
    const empty: Self = .{ .colour = false };
    inline for (std.enums.values(std.meta.FieldEnum(Self))) |field| switch (field) {
        .vx => {},
        .colour => self.colour = colour,
        .feed => self.feed.initEmpty(),
        .browsing => self.browsing.initEmpty(.browsing),
        else => @field(self, @tagName(field)) = @field(empty, @tagName(field)),
    };
    self.vx = try vaxis.init(io, self.memory.allocator(), environ, .{});
    self.vx.caps.no_color = !colour;
    self.live = true;
}

pub fn deinit(self: *Self) void {
    if (!self.live) return;
    self.live = false;
    self.feed.deinit();
    self.vx.screen.deinit(self.memory.allocator());
    self.vx.screen_last.deinit(self.memory.allocator());
    std.debug.assert(self.memory.used == 0);
}

pub fn lend(self: *Self, io: std.Io, environ: *std.process.Environ.Map) !void {
    if (self.lent) self.deinit();
    if (!self.live) try self.init(io, environ, self.colour);
    self.lent = true;
}

pub fn textLayout(self: *const Self) Viewport.Layout {
    return .{ .width = @max(1, self.vx.screen.width), .method = self.vx.caps.unicode };
}

pub fn setWidth(self: *Self, method: vaxis.gwidth.Method) void {
    if (self.vx.caps.unicode == method) return;
    self.vx.caps.unicode = method;
    self.vx.screen.width_method = method;
    self.browsing.setWidthMethod(method);
    self.vx.queueRefresh();
}

pub fn browse(self: *Self, down: bool) void {
    std.debug.assert(self.view != .feed);
    self.browsing.browse(self.textLayout(), down, 1, self.height, null);
}

fn scrollFeed(self: *Self, rows: i32) void {
    self.anchor.scroll(self.feed.layoutEntries(self.textLayout()), self.height, rows, self.feed.edges());
}

pub fn shownPage(self: *Self) *const Document {
    return &self.browsing;
}

pub fn continuePreview(self: *Self, next: Position) void {
    self.browsing.top = next;
}

pub fn prepare(self: *Self) !void {
    try self.browsing.prepare();
}

const FileSource = struct { io: std.Io, file: std.Io.File };
const Source = union(enum) { file: FileSource, text: []const u8 };

pub const Page = union(enum) {
    feed,
    withdraw_action,
    action: FileSource,
    inspection: FileSource,
    details: Source,

    fn kind(page: Page, current: ViewKind) ViewKind {
        return switch (page) {
            .feed => .feed,
            .withdraw_action => if (current == .action) .feed else current,
            .action => .action,
            .inspection => .inspection,
            .details => .details,
        };
    }

    fn source(page: Page) ?Source {
        return switch (page) {
            .feed, .withdraw_action => null,
            .action, .inspection => |file| .{ .file = file },
            .details => |details| details,
        };
    }
};

pub fn show(self: *Self, page: Page) !bool {
    const view = page.kind(self.view);
    const whole = if (page.source()) |source| try self.load(source, view) else true;
    self.view = view;
    return whole;
}

fn load(self: *Self, source: Source, view: ViewKind) !bool {
    const document = &self.browsing;
    document.clear();
    document.quotes = false;
    const whole = switch (source) {
        .file => |input| try appendFile(document, input.io, input.file),
        .text => |text| blk: {
            try document.append(text);
            break :blk true;
        },
    };
    document.setWidthMethod(self.vx.caps.unicode);
    try document.prepare();
    document.quotes = view == .action;
    document.top = .{};
    return whole;
}

fn appendFile(document: *Document, io: std.Io, file: std.Io.File) !bool {
    const length = (try file.stat(io)).size;
    var buffer: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (offset < length and document.length < Viewport.capacity) {
        const wanted: usize = @intCast(@min(buffer.len, length - offset, Viewport.capacity - document.length));
        if (try file.readPositionalAll(io, buffer[0..wanted], offset) != wanted) return error.TruncatedDisplayScratch;
        try document.append(buffer[0..wanted]);
        offset += wanted;
    }
    return offset == length;
}

pub fn measured(self: *Self, size: vaxis.vxfw.Size) void {
    self.height = size.height;
    self.vx.screen.width = size.width;
}

const Memory = struct {
    used: usize = 0,
    peak: usize = 0,
    const limit = 32 * 1024 * 1024;
    threadlocal var testing_exhausted: ?*Memory = null;

    fn allocator(self: *Memory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn charge(length: usize) usize {
        const page = if (@import("builtin").is_test) @max(16384, std.heap.pageSize()) else std.heap.pageSize();
        return std.mem.alignForward(usize, length, page);
    }

    fn alloc(raw: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (@import("builtin").is_test and testing_exhausted == self) return null;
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

test "SessionScreen loans start at the latest empty feed without a prior preview, inspection or selection" {
    const io = std.testing.io;
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "page", .{ .read = true });
    defer file.close(io);
    const screen = try @import("heap_unfilled.zig").createUnfilled(std.testing.allocator, Self);
    defer std.testing.allocator.destroy(screen);
    @memset(std.mem.asBytes(screen), 0x53);
    try screen.init(io, &environ, true);
    defer screen.deinit();
    const key: feed_window.Key = .{ .position = 1 };
    const Loan = enum { first, reuse, retry, after_deinit };
    for (std.enums.values(Loan)) |loan| {
        switch (loan) {
            .first, .reuse => {},
            .retry => {
                Memory.testing_exhausted = &screen.memory;
                defer Memory.testing_exhausted = null;
                try std.testing.expectError(error.OutOfMemory, screen.lend(io, &environ));
                try std.testing.expect(!screen.live);
                screen.deinit();
                try std.testing.expectEqual(@as(usize, 0), screen.memory.used);
            },
            .after_deinit => screen.deinit(),
        }
        try screen.lend(io, &environ);
        try std.testing.expect(screen.live);
        try std.testing.expect(screen.anchor.following());
        try std.testing.expectEqual(ViewKind.feed, screen.view);
        try std.testing.expectEqual(@as(u16, 1), screen.height);
        try std.testing.expectEqual(@as(usize, 0), screen.feed.layoutEntries(screen.textLayout()).len);
        try std.testing.expect(screen.feed.indexOf(key) == null);
        try std.testing.expect(screen.feed.low == null and screen.feed.high == null);
        try std.testing.expect(!screen.feed.at_start and !screen.feed.at_end);
        try std.testing.expectEqualStrings("", screen.shownPage().text());
        try std.testing.expect(!screen.shownPage().selectable(0));
        try std.testing.expect(screen.shownPage().top == null and !screen.shownPage().quotes);
        try std.testing.expect(!screen.vx.caps.no_color);
        _ = try screen.show(.feed);
        try screen.browsing.append("x");
        try screen.prepare();
        try std.testing.expectEqualStrings("x", screen.shownPage().text());
        try std.testing.expectEqual(@as(Viewport.RetainedStyle, 0), screen.shownPage().styles[0]);
        if (loan == .after_deinit) break;
        const text: []const u8 = if (loan == .first) "old text\nsecond line\n" else "new\n";
        screen.setWidth(.no_zwj);
        try screen.feed.append(&.{.{ .key = key, .text = .{ .bytes = text } }});
        try std.testing.expectEqualStrings(text, screen.feed.text(key).bytes);
        screen.feed.settle(.backward, true, .{ .complete = true, .low = key, .high = key, .at_start = true, .at_end = true });
        _ = screen.feed.placeTail(3);
        screen.anchor.apply(.{ .pin = .{ .key = key } });
        try file.setLength(io, 0);
        try file.writePositionalAll(io, text, 0);
        try std.testing.expect(try screen.show(.{ .action = .{ .io = io, .file = file } }));
        try std.testing.expect(screen.view == .action and screen.shownPage().quotes);
        try std.testing.expectEqualStrings(text, screen.shownPage().text());
        if (loan == .first) _ = try screen.show(.{ .inspection = .{ .io = io, .file = file } });
        screen.measured(.{ .width = 20, .height = 2 });
        try screen.browsing.append("\x1b[91m\x1b[");
    }
}

test "SessionScreen keeps a usable grid on resize failure and releases it before the next loan" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const screen = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(screen);
    try screen.init(std.testing.io, &environ, false);
    defer screen.deinit();
    var bytes: [256]u8 = undefined;
    var out: std.Io.Writer.Discarding = .init(&bytes);
    for ([_]u16{ 120, 240, 120 }) |width| {
        try screen.lend(std.testing.io, &environ);
        try std.testing.expect(screen.vx.caps.no_color);
        try std.testing.expectEqual(@as(u16, 1), screen.textLayout().width);
        const alloc = screen.memory.allocator();
        try screen.vx.resize(alloc, &out.writer, .{ .cols = width, .rows = 40, .x_pixel = 0, .y_pixel = 0 });
        try std.testing.expectError(error.OutOfMemory, screen.vx.resize(alloc, &out.writer, .{ .cols = 2048, .rows = 512, .x_pixel = 0, .y_pixel = 0 }));
        try std.testing.expectEqual(width, screen.textLayout().width);
    }
    screen.deinit();
    try std.testing.expectEqual(@as(usize, 0), screen.memory.used);
}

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
    _ = screen.feed.placeTail(2);
    screen.scrollFeed(-1);
    try std.testing.expectEqual(@as(u32, 2), screen.anchor.anchor.at.line);
    const held = screen.anchor.anchor;
    screen.feed.at_end = false;
    screen.view = .inspection;
    _ = try screen.show(.feed);
    try std.testing.expectEqual(ViewKind.feed, screen.view);
    try std.testing.expectEqualDeep(held, screen.anchor.anchor);
    try std.testing.expect(!screen.anchor.following());
    try screen.browsing.append("one\ntwo\nthree\nfour\n");
    screen.view = .inspection;
    screen.browsing.top = .{};
    screen.browse(true);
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
    for ([_]struct { lines: usize, complete: bool }{
        .{ .lines = fitting, .complete = true },
        .{ .lines = fitting + 1, .complete = false },
    }) |case| {
        try file.setLength(std.testing.io, 0);
        var offset: u64 = 0;
        for (0..case.lines) |_| {
            try file.writePositionalAll(std.testing.io, line, offset);
            offset += line.len;
        }
        try std.testing.expect(offset > Viewport.capacity);
        try std.testing.expectEqual(case.complete, try screen.show(.{ .action = .{ .io = std.testing.io, .file = file } }));
    }
}

test "SessionScreen records the measured frame size on the feed and an inspection" {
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
    screen.measured(.{ .width = 20, .height = 4 });
    try std.testing.expectEqual(@as(u16, 20), screen.textLayout().width);
    try std.testing.expectEqual(@as(u16, 4), screen.height);
    _ = try screen.show(.{ .inspection = .{ .io = std.testing.io, .file = file } });
    screen.measured(.{ .width = 12, .height = 3 });
    try std.testing.expectEqual(@as(u16, 12), screen.textLayout().width);
    try std.testing.expectEqual(@as(u16, 3), screen.height);
}
