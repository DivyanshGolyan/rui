const std = @import("std");
const theme = @import("theme.zig");
const feed = @import("feed_window.zig");
const Caps = @import("terminal.zig").Caps;
const Size = @import("vaxis").vxfw.Size;
const limit = @import("MarkdownBlock.zig").payload_limit;
const Digest = [32]u8;

const Source = struct {
    key: feed.Key,
    first: usize,
    bytes: [limit]u8 = undefined,
    length: usize,

    fn body(self: *const Source) []const u8 {
        return self.bytes[0..self.length];
    }
};

pub const Batch = struct {
    items: [16]Source = undefined,
    count: usize = 0,

    pub fn discardRow(self: *Batch, key: feed.Key) void {
        while (self.count > 0 and self.items[self.count - 1].key.order(key) == .eq) self.count -= 1;
    }

    pub fn add(self: *Batch, key: feed.Key, first: usize, body: []const u8) void {
        if (self.count == self.items.len or body.len > limit) return;
        const item = &self.items[self.count];
        item.* = .{ .key = key, .first = first, .length = body.len };
        @memcpy(item.bytes[0..body.len], body);
        self.count += 1;
    }
};

pub const Profile = struct {
    renderer: []const u8,
    backend: []const u8,
    options: []const u8,
    fonts: []const u8,
    metrics: []const u8,
};

pub fn utcDay(now_ms: u64) i64 {
    const day = std.time.ms_per_day;
    return @intCast(now_ms - now_ms % day);
}

fn isGantt(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, source, " \n\r\t"), '\n');
    var front = false;
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if ((first or front) and std.mem.eql(u8, line, "---")) {
            first = false;
            front = !front;
            continue;
        }
        first = false;
        if (front or line.len == 0 or std.mem.startsWith(u8, line, "%%")) continue;
        var tokens = std.mem.tokenizeAny(u8, line, " \t;:");
        return std.ascii.eqlIgnoreCase(tokens.next() orelse return false, "gantt");
    }
    return false;
}

fn diagramSeries(mode: theme.Mode) [8]theme.Rgb {
    const colors: [8]u24 = switch (mode) {
        .light => .{ 0x495682, 0x93541f, 0x506840, 0x9e4141, 0x316869, 0x725184, 0x795947, 0x635d48 },
        .dark => .{ 0xa3b2e6, 0xe1aa60, 0xa2bf87, 0xe88f79, 0x7bbfbb, 0xc8a2d9, 0xd4ae97, 0xb7ad8d },
    };
    var result: [8]theme.Rgb = undefined;
    for (colors, &result) |color, *rgb| std.mem.writeInt(u24, rgb, color, .big);
    return result;
}

test "Mermaid series keep paper-colored labels legible in both themes" {
    for (std.enums.values(theme.Mode)) |mode| {
        const paper = theme.relativeLuminance(theme.background(mode, .direct, .ground).direct);
        for (diagramSeries(mode)) |color| {
            const ink = theme.relativeLuminance(color);
            try std.testing.expect((@max(paper, ink) + 0.05) / (@min(paper, ink) + 0.05) >= 4.5);
        }
    }
}

pub const Viewing = struct {
    key: Digest,
    pixels: Size,

    pub fn init(key: Digest, cell: Size, screen: Size) ?Viewing {
        if (cell.width == 0 or cell.height == 0 or screen.width == 0 or screen.height == 0) return null;
        return .{ .key = key, .pixels = .{
            .width = @min(4096, cell.width *| screen.width),
            .height = @min(4096, cell.height *| screen.height),
        } };
    }
};

pub const Request = struct {
    source: []const u8,
    pixels: Size,
    inline_cell_height: ?u16 = null,
    light: bool = false,
    indexed: bool = false,
    sent: bool = false,
    gantt_day_ms: ?i64 = null,

    pub fn copyInto(self: Request, buffer: *[limit]u8) Request {
        var copy = self;
        const body = buffer[0..self.source.len];
        @memcpy(body, self.source);
        copy.source = body;
        return copy;
    }

    pub fn fits(self: Request, width: u32, height: u32) bool {
        return width != 0 and height != 0 and width <= self.pixels.width and height <= self.pixels.height;
    }

    fn presented(self: Request, caps: Caps) Request {
        var request = self;
        request.light = caps.skin() == .day;
        request.indexed = caps.depth == .indexed;
        return request;
    }

    pub fn expanded(self: Request, caps: Caps, day_ms: i64, pixels: Size) Request {
        var request = self.presented(caps);
        request.pixels = pixels;
        request.inline_cell_height = null;
        if (request.gantt_day_ms != null) request.gantt_day_ms = day_ms;
        return request;
    }

    pub fn png(self: Request, comptime pele: type, profile: Profile, scratch: std.mem.Allocator, output: std.mem.Allocator, control: struct {
        cache: ?*@import("render_scratch.zig").Cache = null,
        stop: ?struct { context: *anyopaque, check: *const fn (?*anyopaque) bool } = null,
    }) ![]u8 {
        const key = self.digest(profile);
        if (control.cache) |files| if (files.get(output, key) catch null) |bytes| return bytes;
        const mode: theme.Mode = if (self.light) .light else .dark;
        const paper = switch (theme.background(mode, if (self.indexed) .indexed else .direct, if (self.sent) .user_message else .ground)) {
            .direct => |rgb| rgb,
            .indexed => |index| theme.xtermRgb(index),
        };
        const bytes = try pele.renderPng(scratch, output, self.source, .{
            .cancelled = if (control.stop) |stop| stop.check else null,
            .cancel_context = if (control.stop) |stop| stop.context else null,
            .max_width = self.pixels.width,
            .max_height = self.pixels.height,
            .max_scale = if (self.inline_cell_height) |height| @as(f64, @floatFromInt(height)) / 20 else null,
            .now_ms = self.gantt_day_ms,
            .monospace = true,
            .readable_labels = true,
            .mark_missing_glyphs = true,
            .colors = .{
                .background = paper,
                .series = diagramSeries(mode),
                .foreground = theme.text(mode, .direct, .body, .ground).direct,
                .muted = theme.text(mode, .direct, .quiet, .ground).direct,
                .line = theme.text(mode, .direct, .quiet, .ground).direct,
                .surface = theme.background(mode, .direct, .selvedge).direct,
                .alternate = theme.background(mode, .direct, .selection).direct,
                .border = theme.thread(mode, .direct).direct,
                .accent = theme.text(mode, .direct, .indigo, .ground).direct,
            },
        });
        if (control.cache) |files| files.put(key, bytes) catch {};
        return bytes;
    }

    pub fn digest(self: Request, profile: Profile) Digest {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("rui-mermaid-v1");
        for ([_][]const u8{ self.source, profile.renderer, profile.backend, profile.options, profile.fonts, profile.metrics }) |field| {
            var length: [8]u8 = undefined;
            std.mem.writeInt(u64, &length, field.len, .little);
            hash.update(&length);
            hash.update(field);
        }
        var dimensions: [6]u8 = undefined;
        std.mem.writeInt(u16, dimensions[0..2], self.pixels.width, .little);
        std.mem.writeInt(u16, dimensions[2..4], self.pixels.height, .little);
        std.mem.writeInt(u16, dimensions[4..6], self.inline_cell_height orelse 0, .little);
        hash.update(&dimensions);
        hash.update(&.{ @intFromBool(self.light), @intFromBool(self.indexed), @intFromBool(self.sent) });
        if (self.gantt_day_ms) |ms| {
            var date: [8]u8 = undefined;
            std.mem.writeInt(i64, &date, ms, .little);
            hash.update(&date);
        }
        return hash.finalResult();
    }
};

pub const Block = struct {
    source: Source,
    inserted: u64,
    start: usize,
    end: usize,
    measured: ?struct { digest: Digest, pixels: Size } = null,

    pub fn dimensions(self: *Block, digest: Digest, image: ?@import("vaxis").Image) ?Size {
        if (image) |ready| self.measured = .{ .digest = digest, .pixels = .{ .width = ready.width, .height = ready.height } };
        const known = self.measured orelse return null;
        return if (std.mem.eql(u8, &digest, &known.digest)) known.pixels else null;
    }

    pub fn request(self: *const Block, cell: Size, columns: u16, presentation: struct { caps: Caps = .{}, sent: bool = false }, day_ms: i64) Request {
        const captured: Request = .{
            .source = self.source.body(),
            .sent = presentation.sent,
            .pixels = .{ .width = @min(2560, cell.width *| columns), .height = 2560 },
            .inline_cell_height = cell.height,
            .gantt_day_ms = if (isGantt(self.source.body())) day_ms else null,
        };
        return captured.presented(presentation.caps);
    }
};

pub const capacity = feed.diagram_capacity;

pub const Demand = struct {
    visible: usize = 0,
    items: [capacity]Request = undefined,
    count: usize = 0,
    unavailable: bool = false,
    rejected: [capacity]Digest = undefined,
    rejected_count: usize = 0,
    reject_next: usize = 0,

    pub fn invalid(self: *const Demand, digest: Digest) bool {
        for (self.rejected[0..self.rejected_count]) |known| if (std.mem.eql(u8, &digest, &known)) return true;
        return false;
    }

    fn reject(self: *Demand, digest: Digest) void {
        self.rejected[self.reject_next] = digest;
        self.reject_next = (self.reject_next + 1) % capacity;
        self.rejected_count = @min(capacity, self.rejected_count + 1);
    }

    fn clearRequests(self: *Demand) void {
        self.visible = 0;
        self.count = 0;
    }

    pub fn showSource(self: *const Demand, digest: Digest) bool {
        return self.unavailable or self.invalid(digest);
    }

    pub fn add(self: *Demand, request: Request) void {
        if (self.visible < self.count) self.items[self.count] = self.items[self.visible];
        self.items[self.visible] = request;
        self.visible += 1;
        self.count += 1;
    }

    pub fn nearby(self: *Demand, request: Request) void {
        self.items[self.count] = request;
        self.count += 1;
    }

    pub fn requests(self: *const Demand) []const Request {
        return self.items[0..self.count];
    }
};

pub const Diagrams = struct {
    staging: Batch = .{},
    viewer: ?*const fn (*anyopaque, Digest) ?@import("vaxis").Image = null,
    frame: ?*const fn (*anyopaque, *Diagrams, *const Demand, ?Viewing, Caps) Submission = null,
    demand: Demand = .{},
    day_ms: i64 = 0,
    blocks: [capacity]Block = undefined,
    count: usize = 0,
    context: *anyopaque,
    profile: Profile,
    active_source: [limit]u8 = undefined,
    start: *const fn (*anyopaque, Ticket, Request) void,
    cancel: *const fn (*anyopaque, Ticket) void,
    running: ?Ticket = null,
    cancelled: bool = false,
    sequence: u64 = 0,

    pub const Ticket = struct { sequence: u64, digest: Digest };
    pub const Submission = struct { action: Frame = .stable, unavailable: bool = false };
    pub const Frame = enum { stable, repaint, remeasure };
    pub const Outcome = enum { ready, invalid, retry };

    pub fn beginRead(self: *Diagrams) *Batch {
        self.staging.count = 0;
        return &self.staging;
    }

    pub fn beginFrame(self: *Diagrams, now_ms: ?u64) *Demand {
        if (now_ms) |ms| self.day_ms = utcDay(ms);
        self.demand.clearRequests();
        return &self.demand;
    }

    pub fn retainedBlocks(self: *Diagrams) []Block {
        return self.blocks[0..self.count];
    }

    pub fn finishFrame(self: *Diagrams, viewing: ?Viewing, caps: Caps, covered: bool) Frame {
        const submit = self.frame orelse return .stable;
        if (!caps.placesImages() or covered) self.demand.clearRequests();
        const result = submit(self.context, self, &self.demand, viewing, caps);
        const changed = self.demand.unavailable != result.unavailable;
        self.demand.unavailable = result.unavailable;
        return if (result.action == .stable and changed) .repaint else result.action;
    }

    pub fn reconcile(self: *Diagrams, missing: []const Request) void {
        if (self.running) |ticket| {
            if (self.cancelled) return;
            for (missing) |request| if (std.mem.eql(u8, &ticket.digest, &request.digest(self.profile))) return;
            self.cancelled = true;
            self.cancel(self.context, ticket);
            return;
        }
        for (missing) |request| {
            const digest = request.digest(self.profile);
            if (self.demand.invalid(digest)) continue;
            self.sequence +%= 1;
            const ticket: Ticket = .{ .sequence = self.sequence, .digest = digest };
            self.running = ticket;
            self.start(self.context, ticket, request.copyInto(&self.active_source));
            return;
        }
    }

    pub fn settle(self: *Diagrams, ticket: Ticket, outcome: Outcome) bool {
        if (!std.meta.eql(self.running orelse return false, ticket)) return false;
        self.running = null;
        if (self.cancelled) {
            self.cancelled = false;
            return false;
        }
        if (outcome == .invalid) self.demand.reject(ticket.digest);
        return outcome == .ready;
    }

    pub fn install(self: *Diagrams, window: *const feed.Window, key: feed.Key) void {
        var kept: usize = 0;
        for (self.blocks[0..self.count], 0..) |*block, i| {
            if (block.source.key.order(key) == .eq) continue;
            const current = window.retained(block.source.key) orelse continue;
            if (current.inserted != block.inserted) continue;
            if (kept != i) self.blocks[kept] = block.*;
            kept += 1;
        }
        self.count = kept;
        const entry = window.retained(key) orelse return;
        const text = window.document.text()[entry.offset..][0..entry.length];
        for (self.staging.items[0..self.staging.count]) |*source| {
            if (source.key.order(key) != .eq) continue;
            const start = afterLines(text, source.first) orelse continue;
            const length = afterLines(text[start..], std.mem.count(u8, source.body(), "\n")) orelse continue;
            if (length == 0) continue;
            if (self.count == capacity) {
                std.mem.copyForwards(Block, &self.blocks, self.blocks[1..]);
                self.count -= 1;
            }
            self.blocks[self.count] = .{ .source = source.*, .inserted = entry.inserted, .start = start, .end = start + length };
            self.count += 1;
        }
    }

    fn afterLines(text: []const u8, count: usize) ?usize {
        var pos: usize = 0;
        for (0..count) |_| pos = (std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse return null) + 1;
        return pos;
    }
};

test "Mermaid render cache keys separate exact source, palette, profiles and pixel targets" {
    const profile: Profile = .{ .renderer = "pele", .backend = "direct", .options = "default", .fonts = "a", .metrics = "b" };
    const request: Request = .{ .source = "A --> B", .light = false, .pixels = .{ .width = 800, .height = 400 } };
    const digest = request.digest(profile);
    inline for (@typeInfo(Profile).@"struct".field_names) |field| {
        var changed = profile;
        @field(changed, field) = "changed";
        try std.testing.expect(!std.mem.eql(u8, &digest, &request.digest(changed)));
    }
    var changed = request;
    changed.source = "A --> B\n";
    try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    changed = request;
    changed.sent = true;
    try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    changed = request;
    changed.indexed = true;
    try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    changed = request;
    changed.light = true;
    try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    changed = request;
    changed.inline_cell_height = 20;
    try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    inline for (.{ "width", "height" }) |field| {
        changed = request;
        @field(changed.pixels, field) -= 1;
        try std.testing.expect(!std.mem.eql(u8, &digest, &changed.digest(profile)));
    }
}

test "Mermaid conversions coalesce, cancel on last departure, reject stale work and retry only transient failures" {
    const Probe = struct {
        starts: usize = 0,
        stops: usize = 0,
        fn start(raw: *anyopaque, _: Diagrams.Ticket, _: Request) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.starts += 1;
        }
        fn cancel(raw: *anyopaque, _: Diagrams.Ticket) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.stops += 1;
        }
    };
    var probe: Probe = .{};
    var jobs: Diagrams = .{ .context = &probe, .profile = .{ .renderer = "pele", .backend = "direct", .options = "default", .fonts = "a", .metrics = "b" }, .start = Probe.start, .cancel = Probe.cancel };
    const one: Request = .{ .source = "A --> B", .light = false, .pixels = .{ .width = 800, .height = 400 } };
    var other = one;
    other.pixels.width -= 1;
    jobs.reconcile(&.{ one, one, other });
    const first = jobs.running.?;
    jobs.reconcile(&.{ one, other });
    try std.testing.expectEqual(1, probe.starts);
    try std.testing.expectEqual(0, probe.stops);
    jobs.reconcile(&.{other});
    jobs.reconcile(&.{});
    try std.testing.expectEqual(1, probe.stops);
    try std.testing.expect(!jobs.settle(first, .ready));
    jobs.reconcile(&.{other});
    try std.testing.expect(!jobs.settle(first, .ready));
    try std.testing.expect(!jobs.settle(jobs.running.?, .invalid));
    jobs.reconcile(&.{other});
    try std.testing.expectEqual(2, probe.starts);
    jobs.reconcile(&.{ other, one });
    try std.testing.expect(!jobs.settle(jobs.running.?, .retry));
    jobs.reconcile(&.{one});
    try std.testing.expect(jobs.settle(jobs.running.?, .ready));
    try std.testing.expectEqual(4, probe.starts);
}

test "Mermaid Gantt clock is fixed within a UTC day and only Gantt cache keys change at midnight" {
    const profile: Profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" };
    const day = std.time.ms_per_day;
    const cell: Size = .{ .width = 10, .height = 20 };
    for ([_]struct { source: []const u8, gantt: bool }{
        .{ .source = "gantt\nBuild: 1d\n", .gantt = true },
        .{ .source = "\n---\ntitle: Plan\n---\n%% comment\r\n GaNtT \r\n", .gantt = true },
        .{ .source = "sequenceDiagram\nA->>B: gantt\n", .gantt = false },
        .{ .source = "%% gantt\npie\n\"gantt\": 1\n", .gantt = false },
        .{ .source = "ganttExtra\n", .gantt = false },
    }) |case| {
        var batch: Batch = .{};
        batch.add(.{ .position = 1 }, 0, case.source);
        const block: Block = .{ .source = batch.items[0], .inserted = 1, .start = 0, .end = case.source.len };
        const morning = block.request(cell, 80, .{}, utcDay(day + 1));
        const evening = block.request(cell, 80, .{}, utcDay(2 * day - 1));
        const tomorrow = block.request(cell, 80, .{}, utcDay(2 * day));
        try std.testing.expectEqual(@as(?i64, if (case.gantt) day else null), morning.gantt_day_ms);
        try std.testing.expectEqual(morning.digest(profile), evening.digest(profile));
        try std.testing.expectEqual(case.gantt, !std.mem.eql(u8, &morning.digest(profile), &tomorrow.digest(profile)));
    }
}

test "Mermaid Gantt renders with the frontend clock and misses yesterday's cached PNG" {
    const pele = @import("pele");
    if (!@hasDecl(pele, "renderPng")) return error.SkipZigTest;
    const t = std.testing;
    const profile: Profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" };
    const source = "gantt\nBuild: 1970-01-01, 4d\n";
    var batch: Batch = .{};
    batch.add(.{ .position = 1 }, 0, source);
    const block: Block = .{ .source = batch.items[0], .inserted = 1, .start = 0, .end = source.len };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "cache", .{ .read = true });
    defer file.close(t.io);
    var cache = @import("render_scratch.zig").Cache.init(t.io, file, 1024 * 1024);
    const cell: Size = .{ .width = 10, .height = 20 };
    const day = std.time.ms_per_day;
    const first = block.request(cell, 80, .{}, utcDay(day));
    const png = try first.png(pele, profile, t.allocator, t.allocator, .{ .cache = &cache });
    defer t.allocator.free(png);
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    const same = block.request(cell, 80, .{}, utcDay(day + 100));
    const hit = try same.png(pele, profile, empty.allocator(), t.allocator, .{ .cache = &cache });
    defer t.allocator.free(hit);
    try t.expectEqualSlices(u8, png, hit);
    const next = block.request(cell, 80, .{}, utcDay(day * 2));
    const changed = try next.png(pele, profile, t.allocator, t.allocator, .{ .cache = &cache });
    defer t.allocator.free(changed);
    try t.expect(!std.mem.eql(u8, png, changed));
}

test "Mermaid paper matches the feed in direct and indexed light and dark modes" {
    const pele = @import("pele");
    if (!@hasDecl(pele, "renderPng")) return error.SkipZigTest;
    const t = std.testing;
    const profile: Profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" };
    for (std.enums.values(theme.Mode)) |mode| for (std.enums.values(theme.Depth)) |depth| for ([_]bool{ false, true }) |sent| {
        const request: Request = .{ .source = "graph TD\nA --> B", .light = mode == .light, .indexed = depth == .indexed, .sent = sent, .pixels = .{ .width = 320, .height = 160 } };
        const png = try request.png(pele, profile, t.allocator, t.allocator, .{});
        defer t.allocator.free(png);
        const paper = switch (theme.background(mode, depth, if (sent) .user_message else .ground)) {
            .direct => |rgb| rgb,
            .indexed => |index| theme.xtermRgb(index),
        };
        const palette = (std.mem.indexOf(u8, png, "PLTE") orelse return error.MissingPalette) + 4;
        try t.expectEqualSlices(u8, &paper, png[palette..][0..3]);
    };
}

test "Mermaid retention replaces a streaming row without evicting a neighbor and reclaims departed rows" {
    const t = std.testing;
    const window = try t.allocator.create(feed.Window);
    defer t.allocator.destroy(window);
    window.initEmpty();
    defer window.deinit();
    var diagrams: Diagrams = .{ .context = undefined, .start = undefined, .cancel = undefined, .profile = undefined };
    const first: feed.Key = .{ .position = 1 };
    const live: feed.Key = .{ .position = 2 };
    const body = "graph TD\nA --> B\n";
    try window.append(&.{ .{ .key = first, .text = .{ .bytes = body } }, .{ .key = live, .text = .{ .bytes = body } } });
    diagrams.beginRead().add(first, 0, body);
    diagrams.install(window, first);
    const held = window.retained(first).?.inserted;
    for (0..capacity + 1) |_| {
        try window.replace(live, .{ .bytes = body ++ body });
        const batch = diagrams.beginRead();
        batch.add(live, 0, body);
        batch.add(live, 2, body);
        diagrams.install(window, live);
    }
    const blocks = diagrams.retainedBlocks();
    try t.expectEqual(3, blocks.len);
    try t.expectEqual(held, blocks[0].inserted);
    try t.expectEqual(window.retained(live).?.inserted, blocks[1].inserted);
    try t.expectEqual(body.len, blocks[2].start);
    window.trim(1, 0);
    diagrams.install(window, live);
    try t.expectEqual(2, diagrams.retainedBlocks().len);
    for (diagrams.retainedBlocks()) |block| try t.expectEqual(window.retained(live).?.inserted, block.inserted);
    try window.replace(live, .{ .bytes = "plain\n" });
    _ = diagrams.beginRead();
    diagrams.install(window, live);
    try t.expectEqual(0, diagrams.retainedBlocks().len);
}

test "Mermaid wraps a styled box like an explicit break in the feed and viewer" {
    const pele = @import("pele");
    if (!@hasDecl(pele, "renderPng")) return error.SkipZigTest;
    const t = std.testing;
    const profile: Profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" };
    const prefix = "flowchart TD\nA[Remote access available] --> B[Security agent";
    const suffix = "verifies health]\nstyle B fill:#252943,stroke:#e9b741,color:#e9b741";
    const preview: Request = .{ .source = prefix ++ " " ++ suffix, .pixels = .{ .width = 968, .height = 4096 }, .inline_cell_height = 48 };
    for ([_]Request{ preview, preview.expanded(.{}, 0, .{ .width = 1980, .height = 1920 }) }) |request| {
        const automatic = try request.png(pele, profile, t.allocator, t.allocator, .{});
        defer t.allocator.free(automatic);
        var manual = request;
        manual.source = prefix ++ "<br/>" ++ suffix;
        const expected = try manual.png(pele, profile, t.allocator, t.allocator, .{});
        defer t.allocator.free(expected);
        try t.expectEqualSlices(u8, expected, automatic);
    }
}

test "Mermaid pixels follow feed width, terminal type size and the open viewer on resize" {
    const pele = @import("pele");
    if (!@hasDecl(pele, "renderPng")) return error.SkipZigTest;
    const t = std.testing;
    const render = struct {
        fn size(request: Request) !Size {
            const profile: Profile = .{ .renderer = "test", .backend = "test", .options = "", .fonts = "", .metrics = "" };
            const png = try request.png(pele, profile, t.allocator, t.allocator, .{});
            defer t.allocator.free(png);
            const width = std.mem.readInt(u32, png[16..20], .big);
            const height = std.mem.readInt(u32, png[20..24], .big);
            try t.expect(request.fits(width, height));
            try t.expect(@as(u64, width) * height <= pele.raster.Options.max_pixels);
            return .{ .width = @intCast(width), .height = @intCast(height) };
        }
    }.size;
    const source = "flowchart LR\nA[Select new chat] --> B[Old row flashes for 33 ms] --> C[New chat opens]\n";
    var batch: Batch = .{};
    batch.add(.{ .position = 1 }, 0, source);
    const block: Block = .{ .source = batch.items[0], .inserted = 1, .start = 0, .end = source.len };
    const cell: Size = .{ .width = 22, .height = 48 };
    const request = block.request(cell, 90, .{}, 0);
    const wide = try render(request);
    const narrow = try render(block.request(cell, 40, .{}, 0));
    try t.expect(wide.width > 800 and wide.width > narrow.width);
    try t.expect(@as(u32, narrow.height) * wide.width > @as(u32, wide.height) * narrow.width);
    const smaller = try render(block.request(.{ .width = 11, .height = 24 }, 180, .{}, 0));
    try t.expect(smaller.width < wide.width);
    const view = Viewing.init(@splat(1), cell, .{ .width = 220, .height = 100 }).?;
    try t.expectEqual(Size{ .width = 4096, .height = 4096 }, view.pixels);
    const full = try render(request.expanded(.{}, 0, view.pixels));
    try t.expect(full.width > wide.width);
    const resized = Viewing.init(view.key, cell, .{ .width = 60, .height = 24 }).?;
    const fit = try render(request.expanded(.{}, 0, resized.pixels));
    try t.expect(fit.width <= 60 * cell.width and fit.width < full.width);
    try t.expect(Viewing.init(view.key, .{}, view.pixels) == null);
}
