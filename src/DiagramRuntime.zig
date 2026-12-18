const std = @import("std");
const vaxis = @import("vaxis");
const pele = @import("pele");
const feed = @import("diagram_feed.zig");
const Diagrams = feed.Diagrams;
const Request = feed.Request;
const Caps = @import("terminal.zig").Caps;
const Key = [32]u8;
const Cache = @import("render_scratch.zig").Cache;
const ClientTask = @import("ClientTask.zig");
const Self = @This();
const limit = @import("MarkdownBlock.zig").payload_limit;
const terminal_limit = 32 * 1024 * 1024;
pub const enabled = @hasDecl(pele, "renderPng");
const profile: feed.Profile = .{ .renderer = @import("build_options").pele_hash, .backend = "restricted-svg-indexed-v2", .options = "feed-paper-v1", .fonts = "jetbrains-mono-2.304", .metrics = "mono" };

io: std.Io,
terminal: @import("TerminalApp.zig").Images,
attachments: *const @import("composer_thumbnails.zig"),
cache: ?Cache = null,
task: ClientTask = .{},
job: Job = undefined,
current: ?*Diagrams = null,
live: [feed.capacity + 1]Live = undefined,
count: usize = 0,
expanded: ?struct { view: feed.Viewing, key: Key } = null,

const Source = struct {
    request: Request,
    bytes: [limit]u8 = undefined,

    fn set(self: *Source, request: Request) void {
        self.request = request.copyInto(&self.bytes);
    }
};

const Live = struct {
    key: Key,
    image: vaxis.Image,
    source: Source,
};

const Job = struct {
    ticket: Diagrams.Ticket,
    source: Source = undefined,
    encoded: []const u8 = &.{},
    width: u16 = 0,
    height: u16 = 0,
};

pub fn create(init: std.process.Init, terminal: @import("TerminalApp.zig").Images, attachments: *const @import("composer_thumbnails.zig"), scratch: *const fn (std.process.Init) anyerror!std.Io.File, wakeup: @FieldType(ClientTask, "on_complete")) ?*Self {
    if (!enabled) return null;
    const self = init.gpa.create(Self) catch return null;
    self.* = .{
        .io = init.io,
        .terminal = terminal,
        .attachments = attachments,
        .task = .{ .on_complete = wakeup },
        .cache = if (scratch(init)) |file| .init(init.io, file, 64 * 1024 * 1024) else |_| null,
    };
    return self;
}

pub fn destroy(maybe: ?*Self, gpa: std.mem.Allocator) void {
    const self = maybe orelse return;
    self.deinit();
    gpa.destroy(self);
}

pub fn attach(self: *Self, diagrams: *Diagrams) void {
    self.detach();
    self.current = diagrams;
    diagrams.* = .{ .context = self, .profile = profile, .start = start, .cancel = cancel, .frame = frame, .viewer = viewer };
}

pub fn detach(self: *Self) void {
    if (self.current) |d| d.reconcile(&.{});
    self.current = null;
    self.expanded = null;
    while (self.count != 0) self.release(self.count - 1);
}

pub fn deinit(self: *Self) void {
    self.detach();
    if (self.task.thread != null) self.finish(null);
    if (self.cache) |*cache| cache.close();
}

fn runtime(raw: *anyopaque) *Self {
    return @ptrCast(@alignCast(raw));
}

fn start(raw: *anyopaque, ticket: Diagrams.Ticket, request: Request) void {
    const self = runtime(raw);
    if (self.task.thread != null) {
        _ = self.current.?.settle(ticket, .retry);
        return;
    }
    self.job = .{ .ticket = ticket };
    self.job.source.set(request);
    self.task.start(self.io, self, convert) catch {
        _ = self.current.?.settle(ticket, .retry);
    };
}

fn cancel(raw: *anyopaque, _: Diagrams.Ticket) void {
    runtime(raw).task.cancel();
}

const graph_limit = 512 * 1024;
const raster_limit = 4 * 1024 * 1024;

const Workspace = struct {
    task: *ClientTask,
    budget: usize,
    used: usize = 0,
    backing: std.mem.Allocator = std.heap.page_allocator,

    fn allocator(self: *Workspace) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn fits(self: *const Workspace, old: usize, len: usize) bool {
        self.task.requests().check() catch return false;
        return len <= self.budget - (self.used - old);
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Workspace = @ptrCast(@alignCast(raw));
        if (!self.fits(0, len)) return null;
        const ptr = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.used += len;
        return ptr;
    }

    fn resize(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Workspace = @ptrCast(@alignCast(raw));
        if (!self.fits(bytes.len, len) or !self.backing.rawResize(bytes, alignment, len, ret)) return false;
        self.used = self.used - bytes.len + len;
        return true;
    }

    fn remap(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Workspace = @ptrCast(@alignCast(raw));
        if (!self.fits(bytes.len, len)) return null;
        const ptr = self.backing.rawRemap(bytes, alignment, len, ret) orelse return null;
        self.used = self.used - bytes.len + len;
        return ptr;
    }

    fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Workspace = @ptrCast(@alignCast(raw));
        self.backing.rawFree(bytes, alignment, ret);
        self.used -= bytes.len;
    }
};

fn stopped(raw: ?*anyopaque) bool {
    const task: *ClientTask = @ptrCast(@alignCast(raw.?));
    task.requests().check() catch return true;
    return false;
}

fn convert(raw: *anyopaque, task: *ClientTask) !void {
    if (!enabled) return error.Disabled;
    const self = runtime(raw);
    const job = &self.job;
    const request = job.source.request;
    const page = std.heap.page_allocator;
    var graph: Workspace = .{ .budget = graph_limit, .task = task };
    var raster: Workspace = .{ .budget = raster_limit, .task = task };
    defer std.debug.assert(graph.used == 0 and raster.used == 0);
    try task.requests().check();
    while (self.terminal.uploading()) {
        try self.io.sleep(.fromMilliseconds(4), .awake);
        try task.requests().check();
    }
    const png = try request.png(pele, profile, graph.allocator(), raster.allocator(), .{
        .cache = if (self.cache) |*cache| cache else null,
        .stop = .{ .context = task, .check = stopped },
    });
    defer raster.allocator().free(png);
    try task.requests().check();
    if (png.len < 24 or png.len > 256 * 1024 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, png[12..16], "IHDR")) return error.InvalidImage;
    const width = std.mem.readInt(u32, png[16..20], .big);
    const height = std.mem.readInt(u32, png[20..24], .big);
    if (!request.fits(width, height) or @as(u64, width) * height > pele.raster.Options.max_pixels) return error.InvalidImage;
    job.width = @intCast(width);
    job.height = @intCast(height);
    const encoder = std.base64.standard.Encoder;
    job.encoded = encoder.encode(try page.alloc(u8, encoder.calcSize(png.len)), png);
}

pub fn completed(self: *Self) bool {
    return self.task.thread != null and self.task.completed();
}

pub fn wake(self: *Self) bool {
    if (!self.completed()) return false;
    if (self.current != null) return true;
    self.finish(null);
    return false;
}

fn finish(self: *Self, owner: ?*Diagrams) void {
    const result = self.task.join();
    defer std.heap.page_allocator.free(self.job.encoded);
    const d = owner orelse return;
    const ticket = self.job.ticket;
    result catch {
        _ = d.settle(ticket, .invalid);
        return;
    };
    if (!d.settle(ticket, .ready)) return;
    if (self.count == self.live.len or self.used() + charge(self.job.width, self.job.height) > terminal_limit) return;
    const image = self.terminal.uploadEncoded(self.job.encoded, self.job.width, self.job.height) catch return;
    const live = &self.live[self.count];
    live.* = .{ .key = ticket.digest, .image = image, .source = undefined };
    live.source.set(self.job.source.request);
    self.count += 1;
}

fn charge(width: u16, height: u16) u64 {
    return 4 * @as(u64, width) * height;
}

fn reservation(request: Request) u64 {
    return @min(charge(request.pixels.width, request.pixels.height), 4 * pele.raster.Options.max_pixels);
}

fn used(self: *const Self) u64 {
    var bytes = self.attachments.liveBytes();
    for (self.live[0..self.count]) |entry| bytes += charge(entry.image.width, entry.image.height);
    return bytes;
}

fn release(self: *Self, index: usize) void {
    self.terminal.forget(self.live[index].image.id);
    self.count -= 1;
    if (index == self.count) return;
    const last = &self.live[self.count];
    self.live[index] = .{ .key = last.key, .image = last.image, .source = undefined };
    self.live[index].source.set(last.source.request);
}

fn find(self: *const Self, key: Key) ?*const Live {
    for (self.live[0..self.count]) |*entry| if (std.mem.eql(u8, &entry.key, &key)) return entry;
    return null;
}

pub fn lookup(self: *const Self, key: Key) ?vaxis.Image {
    return (self.find(key) orelse return null).image;
}

fn viewer(raw: *anyopaque, key: Key) ?vaxis.Image {
    const self = runtime(raw);
    const expanded = self.expanded orelse return null;
    if (!std.mem.eql(u8, &expanded.view.key, &key)) return null;
    return self.lookup(expanded.key);
}

fn frame(raw: *anyopaque, d: *Diagrams, visible: []const Request, viewing: ?feed.Viewing, caps: Caps) bool {
    const self = runtime(raw);
    if (self.current != d) return false;
    var redraw = false;
    self.expanded = null;
    if (caps.placesImages()) if (viewing) |view| if (self.find(view.key)) |entry| {
        const request = entry.source.request.expanded(caps, d.day_ms, view.pixels);
        self.expanded = .{ .view = view, .key = request.digest(profile) };
    };
    var keys: [feed.capacity]Key = undefined;
    for (visible, 0..) |request, index| keys[index] = request.digest(profile);
    var i = self.count;
    while (i != 0) {
        i -= 1;
        const key = self.live[i].key;
        const held = if (self.expanded) |pair| std.mem.eql(u8, &pair.view.key, &key) or std.mem.eql(u8, &pair.key, &key) else false;
        const present = for (keys[0..visible.len]) |candidate| {
            if (std.mem.eql(u8, &candidate, &key)) break true;
        } else false;
        if ((present or held) and self.used() <= terminal_limit) continue;
        self.release(i);
        redraw = redraw or present;
    }
    var missing: [feed.capacity + 1]Request = undefined;
    var n: usize = 0;
    const available = terminal_limit -| self.used();
    if (self.expanded) |pair| if (self.find(pair.view.key)) |entry| {
        const request = entry.source.request.expanded(caps, d.day_ms, pair.view.pixels);
        if (self.find(pair.key) == null and available >= reservation(request)) {
            missing[n] = request;
            n += 1;
        }
    };
    const priority = n;
    for (visible, keys[0..visible.len]) |request, key| {
        if (self.find(key) != null or available < reservation(request)) continue;
        missing[n] = request;
        n += 1;
    }
    var attempted: ?Key = null;
    if (self.task.thread != null) {
        if (d.running != null) d.reconcile(missing[0..if (priority != 0) priority else n]);
        if (!self.completed()) return redraw;
        if (d.running != null and !d.cancelled) attempted = self.job.ticket.digest;
        self.finish(if (d.running != null) d else null);
        redraw = true;
    }
    var pending: usize = 0;
    for (missing[0..n]) |request| {
        const digest = request.digest(profile);
        if (attempted) |key| if (std.mem.eql(u8, &digest, &key)) continue;
        if (self.find(digest) != null) continue;
        missing[pending] = request;
        pending += 1;
    }
    d.reconcile(missing[0..pending]);
    return redraw;
}

test "Mermaid workspaces charge live bytes independently and free after cancellation" {
    const t = std.testing;
    var task: ClientTask = .{ .io = t.io };
    var graph: Workspace = .{ .budget = graph_limit, .task = &task, .backing = t.allocator };
    var raster: Workspace = .{ .budget = raster_limit, .task = &task, .backing = t.allocator };
    const nodes = graph.allocator();
    const pixels = raster.allocator();
    const full = try nodes.alloc(u8, graph_limit);
    try t.expectError(error.OutOfMemory, nodes.alloc(u8, 1));
    try t.expect(!nodes.resize(full, graph_limit + 1));
    try t.expect(nodes.remap(full, graph_limit + 1) == null);
    const image = try pixels.alloc(u8, 123);
    try t.expectEqual(123, raster.used);
    try t.expectError(error.OutOfMemory, pixels.alloc(u8, raster_limit - 122));
    nodes.free(full);
    try t.expectEqual(0, graph.used);
    const smaller = try nodes.alloc(u8, 16);
    task.cancel();
    try t.expectError(error.OutOfMemory, nodes.alloc(u8, 1));
    try t.expect(!pixels.resize(image, 128));
    nodes.free(smaller);
    pixels.free(image);
    try t.expectEqual(0, graph.used);
    try t.expectEqual(0, raster.used);
}

test "Mermaid scratch hit needs only PNG bytes and failed rasterization releases the graph" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    var task: ClientTask = .{ .io = t.io };
    var graph: Workspace = .{ .budget = graph_limit, .task = &task, .backing = t.allocator };
    var raster: Workspace = .{ .budget = 1, .task = &task, .backing = t.allocator };
    const request: Request = .{ .source = "flowchart LR\nLoad --> Save\n", .pixels = .{ .width = 800, .height = 400 }, .light = false };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "cache", .{ .read = true });
    defer file.close(t.io);
    var cache = Cache.init(t.io, file, 1024 * 1024);
    try t.expectError(error.OutOfMemory, request.png(pele, profile, graph.allocator(), raster.allocator(), .{ .cache = &cache }));
    try t.expectEqual(0, graph.used);
    try t.expectEqual(0, raster.used);
    raster.budget = raster_limit;
    var obsolete: ClientTask = .{ .io = t.io };
    obsolete.cancel();
    try t.expectError(error.Canceled, request.png(pele, profile, t.allocator, t.allocator, .{
        .cache = &cache,
        .stop = .{ .context = &obsolete, .check = stopped },
    }));
    try t.expect(try cache.get(t.allocator, request.digest(profile)) == null);
    const cold = try request.png(pele, profile, graph.allocator(), raster.allocator(), .{ .cache = &cache });
    const len = cold.len;
    const digest = std.hash.Wyhash.hash(0, cold);
    try t.expectEqual(0, graph.used);
    try t.expectEqual(len, raster.used);
    raster.allocator().free(cold);
    graph.budget = 0;
    raster.budget = len;
    const hit = try request.png(pele, profile, graph.allocator(), raster.allocator(), .{ .cache = &cache });
    try t.expectEqual(digest, std.hash.Wyhash.hash(0, hit));
    try t.expectEqual(len, raster.used);
    raster.allocator().free(hit);
    try t.expectEqual(0, raster.used);
}

test "Mermaid Session switch cannot replace a previous conversion until join" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    const poll = @import("test_poll");
    const attachments: @import("composer_thumbnails.zig") = .{};
    var self: Self = .{ .io = t.io, .terminal = .{ .out = undefined, .vx = undefined }, .attachments = &attachments };
    defer self.deinit();
    var first: Diagrams = undefined;
    var second: Diagrams = undefined;
    const old: Request = .{ .source = "flowchart LR\nStart --> End\n", .pixels = .{ .width = 800, .height = 400 }, .light = false };
    var next = old;
    next.source = "flowchart LR\nNew --> Session\n";
    self.attach(&first);
    first.reconcile(&.{old});
    const original = first.running.?;
    self.attach(&second);
    second.reconcile(&.{next});
    try t.expect(second.running == null);
    try t.expectEqualDeep(original, self.job.ticket);
    try t.expectEqualStrings(old.source, self.job.source.request.source);
    try poll.waitUntil(t.io, poll.after(t.io, .fromSeconds(10)), &self, completed);
    second.beginFrame(0).add(next);
    _ = second.finishFrame(null, .{ .images = true }, false);
    try t.expectEqual(next.digest(profile), second.running.?.digest);
    try t.expectEqual(0, self.count);
    self.detach();
    try poll.waitUntil(t.io, poll.after(t.io, .fromSeconds(10)), &self, completed);
    try t.expect(!self.wake());
    try t.expect(self.task.thread == null);
}

test "Mermaid conversion follows identical visible content through row replacement and duplicate departure" {
    const t = std.testing;
    const Held = struct {
        fn capture(raw: *anyopaque, ticket: Diagrams.Ticket, request: Request) void {
            const owner = runtime(raw);
            owner.job = .{ .ticket = ticket };
            owner.job.source.set(request);
        }

        fn wait(raw: *anyopaque, task: *ClientTask) !void {
            const resume_gate: *std.Io.Event = @ptrCast(@alignCast(raw));
            resume_gate.waitUncancelable(task.io);
            return error.Cancelled;
        }

        fn renderRequest(block: *const feed.Block) Request {
            return block.request(.{ .width = 10, .height = 20 }, 80, .{}, 0);
        }
    };
    const attachments: @import("composer_thumbnails.zig") = .{};
    var self: Self = .{ .io = t.io, .terminal = undefined, .attachments = &attachments };
    var diagrams: Diagrams = undefined;
    self.attach(&diagrams);
    defer self.deinit();
    diagrams.start = Held.capture;
    const body = "flowchart LR\nStart --> End\n";
    const batch = diagrams.beginRead();
    batch.add(.{ .position = 1 }, 0, body);
    batch.add(.{ .position = 2 }, 0, body);
    var original: feed.Block = .{ .source = batch.items[0], .inserted = 1, .start = 0, .end = body.len };
    const duplicate: feed.Block = .{ .source = batch.items[1], .inserted = 2, .start = 0, .end = body.len };
    const initial = diagrams.beginFrame(0);
    initial.add(Held.renderRequest(&original));
    initial.add(Held.renderRequest(&duplicate));
    _ = diagrams.finishFrame(null, .{ .images = true }, false);
    const ticket = diagrams.running.?;
    var resume_gate: std.Io.Event = .unset;
    try self.task.start(t.io, &resume_gate, Held.wait);
    defer resume_gate.set(t.io);

    original.inserted = 3;
    for ([_]*const feed.Block{ &original, &duplicate }) |remaining| {
        diagrams.beginFrame(0).add(Held.renderRequest(remaining));
        _ = diagrams.finishFrame(null, .{ .images = true }, false);
        try t.expectEqualDeep(ticket, diagrams.running.?);
        try t.expect(!diagrams.cancelled);
    }
    _ = diagrams.beginFrame(0);
    _ = diagrams.finishFrame(null, .{ .images = true }, false);
    try t.expect(diagrams.cancelled);
}
