const std = @import("std");
const os = @import("os");
const Phase = @import("profile_record.zig").Phase;
const Atomic = std.atomic.Value;
const absent = std.math.maxInt(u64);
pub const header = "X-Rui-Memory";
pub const usage_header = "X-Rui-Usage";
pub const interval_ns = 250 * std.time.ns_per_ms;

extern "c" fn rui_profile_memory(bytes: *c_ulonglong, swap: *c_ulonglong, dirty: *c_ulonglong) void;

pub fn now() u64 {
    return @intCast(@max(1, std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds));
}

fn value(n: u64) ?u64 {
    return if (n == absent) null else n;
}

pub const Heap = extern struct {
    in_use: u64 = absent,
    reserved: u64 = absent,

    extern "c" fn rui_profile_allocator(in_use: *c_ulonglong, reserved: *c_ulonglong) void;
};

pub const Work = extern struct {
    at_ns: u64 = 0,
    sqlite_cache: u64 = absent,
    held_tasks: u64 = absent,
};

pub const Roster = extern struct {
    count: u32 = 0,
    capacity: u32 = 0,
    rows: u32 = 0,
    row_capacity: u32 = 0,
};

pub const Reading = extern struct {
    at_ns: u64 = 0,
    cost_ns: u64 = 0,
    footprint: u64 = absent,
    swap: u64 = absent,
    dirty: u64 = absent,

    pub fn capture(heap: *Heap) Reading {
        var result: Reading = .{ .at_ns = now() };
        rui_profile_memory(&result.footprint, &result.swap, &result.dirty);
        Heap.rui_profile_allocator(&heap.in_use, &heap.reserved);
        result.cost_ns = now() -| result.at_ns;
        return result;
    }

    const Fields = struct {
        sampled_ns: u64,
        sample_cost_ns: u64,
        linux_display_bytes: ?u64,
        linux_swap_bytes: ?u64,
        linux_private_dirty_bytes: ?u64,
        macos_phys_footprint_bytes: ?u64,
        allocator_in_use_bytes: ?u64,
        allocator_reserved_bytes: ?u64,
    };

    fn fields(self: Reading, linux: bool, heap: Heap) Fields {
        return .{
            .sampled_ns = self.at_ns,
            .sample_cost_ns = self.cost_ns,
            .linux_display_bytes = if (linux) value(self.footprint) else null,
            .linux_swap_bytes = if (linux) value(self.swap) else null,
            .linux_private_dirty_bytes = if (linux) value(self.dirty) else null,
            .macos_phys_footprint_bytes = if (linux) null else value(self.footprint),
            .allocator_in_use_bytes = value(heap.in_use),
            .allocator_reserved_bytes = value(heap.reserved),
        };
    }
};

pub const Dispatch = packed struct(u64) {
    occupied: u30 = 0,
    listing: bool = false,
    indexing: bool = false,
    releases: u32 = 0,
};

pub const HostSample = extern struct {
    lifetime: u64 = 0,
    reading: Reading = .{},
    dispatch: u64 = 0,
    heap: Heap = .{},
    work: Work = .{},

    pub fn parse(headers: []const u8, id: u64) ?HostSample {
        if (id == 0) return null;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        var result: ?HostSample = null;
        var usage: ?[]const u8 = null;
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], usage_header)) {
                if (usage != null) return null;
                usage = std.mem.trim(u8, line[colon + 1 ..], " \t");
                continue;
            }
            if (!std.ascii.eqlIgnoreCase(line[0..colon], header)) continue;
            if (result != null) return null;
            var parts = std.mem.splitScalar(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), ',');
            var sample: HostSample = .{};
            var echo: u64 = 0;
            for ([_]*u64{ &echo, &sample.lifetime, &sample.reading.at_ns, &sample.reading.cost_ns, &sample.reading.footprint, &sample.reading.swap, &sample.reading.dirty, &sample.dispatch }) |field| {
                field.* = @import("profile_header.zig").decimal(parts.next() orelse return null) orelse return null;
            }
            if (echo != id or sample.lifetime == 0 or sample.reading.at_ns == 0 or parts.next() != null) return null;
            result = sample;
        }
        var sample = result orelse return null;
        if (usage) |text| {
            var fields = std.mem.splitScalar(u8, text, ',');
            var echo: u64 = 0;
            for ([_]*u64{ &echo, &sample.heap.in_use, &sample.heap.reserved, &sample.work.at_ns, &sample.work.sqlite_cache, &sample.work.held_tasks }) |field| {
                field.* = @import("profile_header.zig").decimal(fields.next() orelse return null) orelse return null;
            }
            if (echo != id or fields.next() != null) return null;
        }
        return sample;
    }
};

pub const Host = struct {
    dispatch: Atomic(u64) = .init(0),
    sampling: Atomic(bool) = .init(false),
    cached: HostSample = .{},
    requested: Atomic(bool) = .init(false),
    work: Work = .{},

    pub fn requestWork(self: *Host) void {
        self.requested.store(true, .release);
    }

    pub fn wantsWork(self: *Host) bool {
        if (!self.requested.load(.acquire)) return false;
        return self.work.at_ns == 0 or now() -| self.work.at_ns >= interval_ns;
    }

    pub fn publishWork(self: *Host, cache: ?u64, held: usize) void {
        if (self.sampling.swap(true, .acquire)) return;
        defer self.sampling.store(false, .release);
        self.work = .{ .at_ns = now(), .sqlite_cache = cache orelse absent, .held_tasks = held };
        self.requested.store(false, .release);
    }

    pub fn publish(self: *Host, state: Dispatch) void {
        const next: u64 = @bitCast(state);
        if (self.dispatch.load(.monotonic) != next) self.dispatch.store(next, .monotonic);
    }

    pub fn sample(self: *Host, io: std.Io) ?HostSample {
        if (self.sampling.swap(true, .acquire)) return null;
        defer self.sampling.store(false, .release);
        if (self.cached.lifetime == 0) {
            io.random(std.mem.asBytes(&self.cached.lifetime));
            self.cached.lifetime = @max(1, self.cached.lifetime);
        } else if (now() -| self.cached.reading.at_ns < interval_ns) return self.cached;
        self.cached.dispatch = self.dispatch.load(.monotonic);
        self.cached.reading = Reading.capture(&self.cached.heap);
        self.cached.work = self.work;
        return self.cached;
    }
};

pub const Record = extern struct {
    unix_ms: i64,
    participant: u64,
    phase: Phase,
    trigger_ns: u64,
    events: u64,
    platform: u64 = @intFromBool(os.proc_memory),
    terminal: Reading,
    attempt: u64,
    host: HostSample,
    terminal_heap: Heap = .{},
    roster: Roster = .{},

    pub const legacy_size = 152;

    pub fn fromLegacy(bytes: *const [legacy_size]u8) Record {
        comptime std.debug.assert(@offsetOf(Record, "host") + @offsetOf(HostSample, "heap") == legacy_size);
        var record: Record = .{ .unix_ms = 0, .participant = 0, .phase = .paint, .trigger_ns = 0, .events = 0, .terminal = .{}, .attempt = 0, .host = .{} };
        @memcpy(std.mem.asBytes(&record)[0..legacy_size], bytes);
        return record;
    }

    pub fn write(self: Record, writer: *std.Io.Writer) !void {
        const context: Dispatch = @bitCast(self.host.dispatch);
        const linux = self.platform == 1;
        var participant_buf: [16]u8 = undefined;
        var attempt_buf: [16]u8 = undefined;
        var host_buf: [16]u8 = undefined;
        try std.json.Stringify.value(.{
            .kind = "memory",
            .unix_ms = self.unix_ms,
            .participant = try std.fmt.bufPrint(&participant_buf, "{x}", .{self.participant}),
            .trigger = self.phase,
            .trigger_ns = self.trigger_ns,
            .timing_records = self.events,
            .terminal = self.terminal.fields(linux, self.terminal_heap),
            .roster = if (self.roster.row_capacity == 0) null else self.roster,
            .attempt = if (self.attempt != 0) try std.fmt.bufPrint(&attempt_buf, "{x}", .{self.attempt}) else null,
            .host = if (self.host.lifetime != 0) .{
                .lifetime = try std.fmt.bufPrint(&host_buf, "{x}", .{self.host.lifetime}),
                .memory = self.host.reading.fields(linux, self.host.heap),
                .occupied = context.occupied,
                .listing = context.listing,
                .indexing = context.indexing,
                .heap_release_attempts = context.releases,
                .work_sampled_ns = if (self.host.work.at_ns == 0) null else self.host.work.at_ns,
                .sqlite_cache_bytes = value(self.host.work.sqlite_cache),
                .held_mcp_tasks = value(self.host.work.held_tasks),
            } else null,
        }, .{}, writer);
        try writer.writeByte('\n');
    }
};

test "memory profile validates the echo and rejects duplicate or malformed samples" {
    const good = header ++ ": 42,7,13,1,4096,0,1024,3\r\n";
    try std.testing.expectEqual(4096, HostSample.parse(good, 42).?.reading.footprint);
    for ([_][]const u8{ good ++ good, header ++ ": 42,7,13,1,4096,0,1024", header ++ ": 42,7,13,1,4096,0,1024,3,4", header ++ ": 42,7,13,1,4096,0,1024,+1" }) |input| try std.testing.expect(HostSample.parse(input, 42) == null);
    try std.testing.expect(HostSample.parse(good, 43) == null);
}

test "memory profile matches optional usage to the same request and reads legacy Hosts" {
    const base = header ++ ": 42,7,13,1,4096,0,1024,3\r\n";
    const usage = usage_header ++ ": 42,100,150,12,60,2\r\n";
    const old = HostSample.parse(base, 42).?;
    try std.testing.expectEqual(Heap{}, old.heap);
    try std.testing.expectEqual(Work{}, old.work);
    for ([_][]const u8{ base ++ usage, usage ++ base }) |input| {
        const sample = HostSample.parse(input, 42).?;
        try std.testing.expectEqual(Heap{ .in_use = 100, .reserved = 150 }, sample.heap);
        try std.testing.expectEqual(Work{ .at_ns = 12, .sqlite_cache = 60, .held_tasks = 2 }, sample.work);
    }
    for ([_][]const u8{ usage, base ++ usage ++ usage, base ++ usage_header ++ ": 41,100,150,12,60,2", base ++ usage_header ++ ": 42,100,150,12,60", base ++ usage_header ++ ": 42,100,150,12,60,2,1" }) |input| {
        try std.testing.expect(HostSample.parse(input, 42) == null);
    }
}
