const std = @import("std");
const vaxis = @import("vaxis");
const terminal = @import("terminal.zig");
const alert = @import("attention.zig");
const session_id = @import("session_id.zig");
const stop_signals = @import("stop_signals.zig");
const Self = @This();

app: vaxis.vxfw.App = undefined,
output: [4096]u8 = undefined,
previous: stop_signals.Previous = undefined,
attention: Attention = undefined,

/// Returns the terminal side channel, valid until deinit.
pub fn init(self: *Self, io: std.Io, environ: *std.process.Environ.Map) !*Attention {
    self.* = .{};
    stop_signals.install(&self.previous);
    errdefer stop_signals.restore(&self.previous, .all);
    self.app = try .init(io, std.heap.page_allocator, environ, &self.output);
    self.attention = .{ .vx = &self.app.vx, .out = self.app.tty.writer() };
    return &self.attention;
}

pub fn deinit(self: *Self) void {
    self.app.deinit();
    stop_signals.restore(&self.previous, .keep_hangup);
}

pub fn run(self: *Self, root: vaxis.vxfw.Widget, options: vaxis.vxfw.App.Options) !void {
    try self.app.run(root, options);
}

pub fn detached(store: []const u8, opened: ?[]const u8, action: ?u64) void {
    const protocol = @import("protocol.zig");
    const session_notice = @import("session_notice.zig");
    var buffer: [4 * (4 * (protocol.max_store_bytes + protocol.max_session_bytes) + 128)]u8 = undefined;
    var notice = std.Io.Writer.fixed(&buffer);
    session_notice.writeDeparture(&notice, .{ .store = store, .opened = opened, .action = action }) catch unreachable;
    _ = @import("stderr.zig").write(notice.buffered());
}

pub const Attention = struct {
    vx: *vaxis.Vaxis,
    out: *std.Io.Writer,

    pub fn report(self: *Attention, session: *const [session_id.bytes]u8, name: []const u8, status: ?alert.Status) !bool {
        var id: ["rui/".len + session_id.bytes]u8 = undefined;
        @memcpy(id[0..4], "rui/");
        @memcpy(id[4..], session);
        if (status) |value| {
            const title = @import("session_line.zig").cut(alert.max_name_bytes, name);
            try self.vx.reportProgramStatus(self.out, .{
                .id = &id,
                .app = "rui",
                .state = switch (value) {
                    .idle => .idle,
                    .working => .working,
                    .done => .done,
                    .blocked => .blocked,
                    .failed => .@"error",
                },
                .kind = if (value == .blocked) .permission else null,
                .msg = title.slice(),
            });
        } else try self.vx.clearProgramStatus(self.out, &id);
        try self.out.flush();
        return true;
    }

    /// Clears every program status Rui put on the terminal.
    pub fn clear(self: *Attention) !void {
        try self.vx.clearProgramStatus(self.out, "rui");
    }

    /// Asks for the terminal background colour; `reset` first drops the one Rui painted, as a scheme change needs.
    pub fn queryGround(self: *Attention, reset: bool) !void {
        if (reset) try self.out.writeAll(vaxis.ctlseqs.osc11_reset);
        try self.vx.queryColor(self.out, .bg);
    }

    /// Tells a test's terminal that the TUI settled after fence `n` (src/tui_settle.zig).
    pub fn settled(self: *Attention, fence: u16) !void {
        const settle = @import("tui_settle.zig");
        try self.out.print(settle.report_prefix ++ "{d}" ++ settle.report_suffix, .{fence});
        try self.out.flush();
    }

    /// Puts bytes on the system clipboard through the terminal (OSC 52).
    pub fn copy(self: *Attention, gpa: std.mem.Allocator, bytes: []const u8) !void {
        try self.vx.copyToSystemClipboard(self.out, bytes, gpa);
    }

    /// Sends a PNG to the terminal's image store (kitty graphics), or returns null when the terminal did not answer the graphics query.
    /// `png.read(gpa)` returns the image's bytes; it runs only when the terminal shows images, and the bytes are freed here.
    pub fn upload(self: *Attention, gpa: std.mem.Allocator, png: anytype, width: u16, height: u16) !?vaxis.Image {
        if (!self.vx.caps.kitty_graphics) return null;
        const bytes = try png.read(gpa);
        defer gpa.free(bytes);
        return try self.vx.transmitImage(gpa, self.out, bytes, width, height, .png);
    }

    /// Deletes an uploaded image from the terminal's store.
    pub fn forget(self: *Attention, id: u32) void {
        self.vx.freeImage(self.out, id);
    }

    /// Paints the terminal's cursor or ground colour with `colour`.
    pub fn paint(self: *Attention, target: enum { cursor, ground }, colour: [3]u8) !void {
        switch (target) {
            .cursor => try self.vx.setTerminalCursorColor(self.out, colour),
            .ground => try self.vx.setTerminalBackgroundColor(self.out, colour),
        }
    }

    /// Copies what the terminal answered into `caps`: the width method it measures graphemes with, and whether it
    /// places images at a known cell size.
    pub fn readCaps(self: *const Attention, caps: *terminal.Caps) void {
        caps.width = self.vx.caps.unicode;
        caps.images = placesImagesOn(self.vx);
    }
};

pub fn interrupted() bool {
    return stop_signals.requested();
}

const TestMemory = struct {
    used: usize = 0,
    peak: usize = 0,

    fn allocator(self: *TestMemory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn charge(length: usize) usize {
        return std.mem.alignForward(usize, length, std.heap.pageSize());
    }

    fn account(self: *TestMemory, old: usize, new: usize) void {
        self.used = self.used - charge(old) + charge(new);
        self.peak = @max(self.peak, self.used);
    }

    fn alloc(raw: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *TestMemory = @ptrCast(@alignCast(raw));
        const bytes = std.heap.page_allocator.rawAlloc(length, alignment, address) orelse return null;
        self.account(0, length);
        return bytes;
    }

    fn resize(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, new: usize, address: usize) bool {
        const self: *TestMemory = @ptrCast(@alignCast(raw));
        if (!std.heap.page_allocator.rawResize(bytes, alignment, new, address)) return false;
        self.account(bytes.len, new);
        return true;
    }

    fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, new: usize, address: usize) ?[*]u8 {
        const self: *TestMemory = @ptrCast(@alignCast(raw));
        const result = std.heap.page_allocator.rawRemap(bytes, alignment, new, address) orelse return null;
        self.account(bytes.len, new);
        return result;
    }

    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *TestMemory = @ptrCast(@alignCast(raw));
        std.heap.page_allocator.rawFree(bytes, alignment, address);
        self.account(bytes.len, 0);
    }
};

test "App memory holds 49152-cell grids and a rendered Unicode widget surface" {
    var memory: TestMemory = .{};
    const allocator = memory.allocator();
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var bytes: [4096]u8 = undefined;
    var output: std.Io.Writer.Discarding = .init(&bytes);
    {
        var vx = try vaxis.init(std.testing.io, allocator, &environment, .{});
        defer vx.deinit(allocator, &output.writer);
        const text: vaxis.vxfw.Text = .{ .text = "" };
        for ([_]vaxis.vxfw.Size{ .{ .width = 2048, .height = 24 }, .{ .width = 256, .height = 192 } }) |size| {
            try vx.resize(allocator, &output.writer, .{ .cols = size.width, .rows = size.height, .x_pixel = 0, .y_pixel = 0 });
            var cell_arena: std.heap.ArenaAllocator = .init(allocator);
            defer cell_arena.deinit();
            const surface = try vaxis.vxfw.Surface.init(cell_arena.allocator(), text.widget(), size);
            @memset(surface.buffer, .{ .char = .{ .grapheme = "e\u{0301}", .width = 1 } });
            try surface.render(vx.window(), text.widget());
            try vx.render(&output.writer);
            std.debug.print("App {d}x{d} Unicode frame: live={d}, peak={d} page-rounded bytes\n", .{ size.width, size.height, memory.used, memory.peak });
            try std.testing.expect(memory.peak <= 32 * 1024 * 1024);
        }
    }
    try std.testing.expect(output.fullCount() > 49_152);
    try std.testing.expectEqual(@as(usize, 0), memory.used);
}

test "App memory reuses replacement text and links across rendered frames" {
    var memory: TestMemory = .{};
    const allocator = memory.allocator();
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var bytes: [4096]u8 = undefined;
    var output: std.Io.Writer.Discarding = .init(&bytes);
    {
        var vx = try vaxis.init(std.testing.io, allocator, &environment, .{});
        defer vx.deinit(allocator, &output.writer);
        try vx.resize(allocator, &output.writer, .{ .cols = 256, .rows = 192, .x_pixel = 0, .y_pixel = 0 });
        const text: vaxis.vxfw.Text = .{ .text = "" };
        var cell_arena: std.heap.ArenaAllocator = .init(allocator);
        defer cell_arena.deinit();
        const surface = try vaxis.vxfw.Surface.init(cell_arena.allocator(), text.widget(), .{ .width = 256, .height = 192 });
        const values = [_]vaxis.Cell{
            .{ .char = .{ .grapheme = "e\u{0301}", .width = 1 }, .link = .{ .uri = "https://x", .params = "id=a" } },
            .{ .char = .{ .grapheme = "A", .width = 1 } },
            .{ .char = .{ .grapheme = "o\u{0301}\u{0308}", .width = 1 }, .link = .{ .uri = "https://xy", .params = "id=bc" } },
        };
        var settled_peak: usize = 0;
        for (0..4) |cycle| {
            for (values) |value| {
                @memset(surface.buffer, value);
                try surface.render(vx.window(), text.widget());
                try vx.render(&output.writer);
                for (0..192) |row| for (0..256) |col| {
                    const actual = vx.screen_last.readCell(@intCast(col), @intCast(row)).?;
                    try std.testing.expectEqualStrings(value.char.grapheme, actual.char.grapheme);
                    try std.testing.expectEqualStrings(value.link.uri, actual.link.uri);
                    try std.testing.expectEqualStrings(value.link.params, actual.link.params);
                };
            }
            if (cycle == 0) settled_peak = memory.peak else try std.testing.expectEqual(settled_peak, memory.peak);
        }
        try std.testing.expect(memory.peak <= 32 * 1024 * 1024);
    }
    try std.testing.expectEqual(@as(usize, 0), memory.used);
}

test "SUI-256 a rendered frame leaves no colour or attribute set on the terminal" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    var captured: std.Io.Writer.Allocating = .init(allocator);
    defer captured.deinit();
    var vx = try vaxis.init(std.testing.io, allocator, &environment, .{});
    defer vx.deinit(allocator, &captured.writer);
    try vx.resize(allocator, &captured.writer, .{ .cols = 4, .rows = 2, .x_pixel = 0, .y_pixel = 0 });
    vx.window().fill(.{ .style = .{ .fg = .{ .index = 1 }, .bg = .{ .index = 4 }, .bold = true } });
    captured.clearRetainingCapacity();
    try vx.render(&captured.writer);
    try std.testing.expect(std.mem.endsWith(u8, captured.written(), "\x1b[m\x1b[?2026l"));
}

test "TerminalApp Attention reads and sends thumbnails only for a terminal that answered the graphics query" {
    const Png = struct {
        reads: *u32,
        fn read(self: @This(), gpa: std.mem.Allocator) ![]u8 {
            self.reads.* += 1;
            return gpa.dupe(u8, "png");
        }
    };
    var reads: u32 = 0;
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    var discard_bytes: [4096]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_bytes);
    var vx = try vaxis.init(std.testing.io, allocator, &environment, .{});
    defer vx.deinit(allocator, &discard.writer);
    var bytes: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    var attention: Attention = .{ .vx = &vx, .out = &out };
    try std.testing.expectEqual(null, try attention.upload(allocator, Png{ .reads = &reads }, 3, 2));
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqual(0, reads);
    vx.caps.kitty_graphics = true;
    const sent = (try attention.upload(allocator, Png{ .reads = &reads }, 3, 2)).?;
    try std.testing.expectEqual(1, reads);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&discard_bytes, "\x1b_Gf=100,s=3,v=2,i={d};cG5n\x1b\\", .{sent.id}), out.buffered());
    out.end = 0;
    attention.forget(sent.id);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&discard_bytes, "\x1b_Ga=d,d=I,i={d};\x1b\\", .{sent.id}), out.buffered());
}

test "TerminalApp Attention paints, queries and copies through the terminal's bytes" {
    const allocator = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    var discard_bytes: [4096]u8 = undefined;
    var discard: std.Io.Writer.Discarding = .init(&discard_bytes);
    var vx = try vaxis.init(std.testing.io, allocator, &environment, .{});
    defer vx.deinit(allocator, &discard.writer);
    var bytes: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    var attention: Attention = .{ .vx = &vx, .out = &out };

    try attention.queryGround(false);
    try std.testing.expectEqualStrings("\x1b]11;?\x1b\\", out.buffered());
    out.end = 0;
    try attention.queryGround(true);
    try std.testing.expectEqualStrings("\x1b]111\x1b\\\x1b]11;?\x1b\\", out.buffered());
    out.end = 0;
    try attention.copy(allocator, "hi");
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x1b\\", out.buffered());
    out.end = 0;
    try attention.paint(.cursor, .{ 0x12, 0x34, 0x56 });
    try std.testing.expectEqualStrings("\x1b]12;rgb:1212/3434/5656\x1b\\", out.buffered());
    out.end = 0;
    try attention.paint(.ground, .{ 0x12, 0x34, 0x56 });
    try std.testing.expectEqualStrings("\x1b]11;rgb:1212/3434/5656\x1b\\", out.buffered());
    vx.caps.unicode = .unicode;
    var read: terminal.Caps = .{};
    attention.readCaps(&read);
    try std.testing.expectEqual(vaxis.gwidth.Method.unicode, read.width);
    try std.testing.expect(!read.images);
}

/// Whether `vx` places images at a known cell size: kitty graphics answered, and a nonzero cell size in pixels.
fn placesImagesOn(vx: *const vaxis.Vaxis) bool {
    if (!vx.caps.kitty_graphics) return false;
    if (vx.screen.width == 0 or vx.screen.height == 0) return false;
    return vx.screen.width_pix / vx.screen.width != 0 and vx.screen.height_pix / vx.screen.height != 0;
}

test "a terminal places images only with kitty graphics and a known cell size" {
    var vx: vaxis.Vaxis = undefined;
    vx.caps = .{};
    vx.screen = .{};
    vx.screen.width = 80;
    vx.screen.height = 24;
    vx.screen.width_pix = 800;
    vx.screen.height_pix = 480;
    try std.testing.expect(!placesImagesOn(&vx));
    vx.caps.kitty_graphics = true;
    try std.testing.expect(placesImagesOn(&vx));
    vx.screen.width_pix = 79;
    try std.testing.expect(!placesImagesOn(&vx));
    vx.screen.width_pix = 800;
    vx.screen.height = 0;
    try std.testing.expect(!placesImagesOn(&vx));
}
