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
    const resume_notice = @import("resume_notice.zig");
    var buffer: [4 * (4 * (protocol.max_store_bytes + protocol.max_session_bytes) + 128)]u8 = undefined;
    var notice = std.Io.Writer.fixed(&buffer);
    resume_notice.writeDeparture(&notice, .{ .store = store, .opened = opened, .action = action }) catch unreachable;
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

    pub fn clear(self: *Attention) !void {
        try self.vx.clearProgramStatus(self.out, "rui");
    }

    pub fn queryGround(self: *Attention, reset: bool) !void {
        if (reset) try self.vx.resetTerminalBackgroundColor(self.out);
        try self.vx.queryColor(self.out, .bg);
    }

    pub fn settled(self: *Attention, fence: u16) !void {
        const settle = @import("tui_settle.zig");
        try self.out.print(settle.report_prefix ++ "{d}" ++ settle.report_suffix, .{fence});
        try self.out.flush();
    }

    pub fn images(self: *const Attention) Images {
        return .{ .vx = self.vx, .out = self.out };
    }

    pub fn paint(self: *Attention, target: enum { cursor, ground }, colour: [3]u8) !void {
        switch (target) {
            .cursor => try self.vx.setTerminalCursorColor(self.out, colour),
            .ground => try self.vx.setTerminalBackgroundColor(self.out, colour),
        }
    }

    pub fn readCaps(self: *const Attention, caps: *terminal.Caps) void {
        const screen = &self.vx.screen;
        caps.answered(self.vx.caps.unicode, .{ .kitty = self.vx.caps.kitty_graphics, .columns = screen.width, .rows = screen.height, .width_pix = screen.width_pix, .height_pix = screen.height_pix });
    }
};

pub const Images = struct {
    vx: *vaxis.Vaxis,
    out: *std.Io.Writer,

    pub fn upload(self: Images, gpa: std.mem.Allocator, png: anytype, width: u16, height: u16) !?vaxis.Image {
        if (!self.vx.caps.kitty_graphics) return null;
        const bytes = try png.read(gpa);
        defer gpa.free(bytes);
        return try self.vx.transmitImage(gpa, self.out, bytes, width, height, .png);
    }

    pub fn uploadEncoded(self: Images, encoded: []const u8, width: u16, height: u16) !vaxis.Image {
        if (!self.vx.caps.kitty_graphics) return error.NoGraphicsCapability;
        const full_kitty_chunk = 4096;
        if (encoded.len != full_kitty_chunk) return self.vx.transmitPreEncodedImage(self.out, encoded, width, height, .png);
        const id = self.vx.next_img_id;
        self.vx.next_img_id += 1;
        try self.out.print("\x1b_Gf=100,s={d},v={d},i={d};{s}\x1b\\", .{ width, height, id, encoded });
        try self.out.flush();
        return .init(id, width, height);
    }

    pub fn forget(self: Images, id: u32) void {
        self.vx.freeImage(self.out, id);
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
    try std.testing.expectEqual(null, try attention.images().upload(allocator, Png{ .reads = &reads }, 3, 2));
    try std.testing.expectEqualStrings("", out.buffered());
    try std.testing.expectEqual(0, reads);
    vx.caps.kitty_graphics = true;
    const sent = (try attention.images().upload(allocator, Png{ .reads = &reads }, 3, 2)).?;
    try std.testing.expectEqual(1, reads);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&discard_bytes, "\x1b_Gf=100,s=3,v=2,i={d};cG5n\x1b\\", .{sent.id}), out.buffered());
    out.end = 0;
    attention.images().forget(sent.id);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&discard_bytes, "\x1b_Ga=d,d=I,i={d};\x1b\\", .{sent.id}), out.buffered());
}

test "TerminalApp Attention paints and queries through the terminal's bytes" {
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
    try attention.paint(.cursor, .{ 0x12, 0x34, 0x56 });
    try std.testing.expectEqualStrings("\x1b]12;rgb:1212/3434/5656\x1b\\", out.buffered());
    out.end = 0;
    try attention.paint(.ground, .{ 0x12, 0x34, 0x56 });
    try std.testing.expectEqualStrings("\x1b]11;rgb:1212/3434/5656\x1b\\", out.buffered());
    vx.caps.unicode = .unicode;
    vx.caps.kitty_graphics = true;
    vx.screen.width = 80;
    vx.screen.height = 24;
    vx.screen.width_pix = 800;
    vx.screen.height_pix = 480;
    var read: terminal.Caps = .{};
    attention.readCaps(&read);
    try std.testing.expectEqual(vaxis.gwidth.Method.unicode, read.width);
    try std.testing.expect(read.placesImages());
}

test "Mermaid terminal upload closes the Kitty transfer on either side of one full chunk" {
    const a = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(a);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var vx = try vaxis.init(std.testing.io, a, &environment, .{});
    defer vx.deinit(a, &output.writer);
    var attention: Attention = .{ .vx = &vx, .out = &output.writer };
    vx.caps.kitty_graphics = true;
    const payload: [4100]u8 = @splat('A');
    for ([_]usize{ 4092, 4096, 4100 }) |n| {
        const start = output.written().len;
        _ = try attention.images().uploadEncoded(payload[0..n], 10, 10);
        const sent = output.written()[start..];
        try std.testing.expectEqual(n, std.mem.count(u8, sent, "A"));
        try std.testing.expectEqual(@as(usize, if (n > 4096) 2 else 1), std.mem.count(u8, sent, "\x1b\\"));
        try std.testing.expectEqual(n > 4096, std.mem.indexOf(u8, sent, ",m=1;") != null);
        if (n > 4096) try std.testing.expect(std.mem.endsWith(u8, sent, "\x1b_Gm=0;AAAA\x1b\\"));
    }
}
