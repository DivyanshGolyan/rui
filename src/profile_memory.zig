const std = @import("std");
const os = @import("os");
const Phase = @import("profile_record.zig").Phase;
const Atomic = std.atomic.Value;
const absent = std.math.maxInt(u64);
pub const header = "X-Rui-Memory";
pub const interval_ns = 250 * std.time.ns_per_ms;

extern "c" fn rui_profile_memory(bytes: *c_ulonglong, swap: *c_ulonglong, dirty: *c_ulonglong) void;

pub fn now() u64 {
    return @intCast(@max(1, std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds));
}

fn value(n: u64) ?u64 {
    return if (n == absent) null else n;
}

pub const Reading = extern struct {
    at_ns: u64 = 0,
    cost_ns: u64 = 0,
    footprint: u64 = absent,
    swap: u64 = absent,
    dirty: u64 = absent,

    pub fn capture() Reading {
        var result: Reading = .{ .at_ns = now() };
        rui_profile_memory(&result.footprint, &result.swap, &result.dirty);
        result.cost_ns = now() -| result.at_ns;
        return result;
    }

    fn fields(self: Reading, linux: bool) struct { sampled_ns: u64, sample_cost_ns: u64, linux_display_bytes: ?u64, linux_swap_bytes: ?u64, linux_private_dirty_bytes: ?u64, macos_phys_footprint_bytes: ?u64 } {
        return .{ .sampled_ns = self.at_ns, .sample_cost_ns = self.cost_ns, .linux_display_bytes = if (linux) value(self.footprint) else null, .linux_swap_bytes = if (linux) value(self.swap) else null, .linux_private_dirty_bytes = if (linux) value(self.dirty) else null, .macos_phys_footprint_bytes = if (linux) null else value(self.footprint) };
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

    pub fn parse(headers: []const u8, id: u64) ?HostSample {
        if (id == 0) return null;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        var result: ?HostSample = null;
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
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
        return result;
    }
};

pub const Host = struct {
    dispatch: Atomic(u64) = .init(0),
    sampling: Atomic(bool) = .init(false),
    cached: HostSample = .{},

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
        self.cached.reading = Reading.capture();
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
            .terminal = self.terminal.fields(linux),
            .attempt = if (self.attempt != 0) try std.fmt.bufPrint(&attempt_buf, "{x}", .{self.attempt}) else null,
            .host = if (self.host.lifetime != 0) .{ .lifetime = try std.fmt.bufPrint(&host_buf, "{x}", .{self.host.lifetime}), .memory = self.host.reading.fields(linux), .occupied = context.occupied, .listing = context.listing, .indexing = context.indexing, .heap_release_attempts = context.releases } else null,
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
