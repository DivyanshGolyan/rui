const std = @import("std");
const storage = @import("profile_storage.zig");
const memory = @import("profile_memory.zig");
const schema = @import("profile_record.zig");
const Record = schema.Record;
pub const Phase = schema.Phase;
pub const Request = schema.Request;
const Io = std.Io;
const Atomic = std.atomic.Value;
const capacity = 4096;

const Batch = struct {
    records: [capacity]Record = undefined,
    len: usize = 0,
    sample: ?struct { client_index: usize, host: memory.HostSample } = null,
    roster: memory.Roster = .{},
};

var active: Atomic(bool) = .init(false);
var busy: Atomic(bool) = .init(false);
var lost: Atomic(u64) = .init(0);
var pending: Batch = .{};
var roster_available: Atomic(bool) = .init(false);
var participant: u64 = 0;
var since: Atomic(u64) = .init(0);
var writing_generation: Atomic(u64) = .init(0);

const now = memory.now;
var sampling: Atomic(bool) = .init(false);
var last_request: Atomic(u64) = .init(0);
var memory_losses: Atomic(u64) = .init(0);

pub fn publishRoster(current: memory.Roster) void {
    if (!sampling.load(.acquire)) return;
    if (busy.swap(true, .acquire)) {
        roster_available.store(false, .release);
        return;
    }
    defer busy.store(false, .release);
    pending.roster = current;
    roster_available.store(true, .release);
}

pub fn requestMemory(started: u64) bool {
    if (started == 0 or !sampling.load(.acquire)) return false;
    const last = last_request.load(.monotonic);
    if (last != 0 and started -| last < memory.interval_ns) return false;
    return last_request.cmpxchgStrong(last, started, .monotonic, .monotonic) == null;
}

pub fn begin() u64 {
    return if (active.load(.acquire)) now() else 0;
}

pub fn end(started: u64, phase: Phase, attempt: u64) void {
    if (started == 0) return;
    span(started, phase, attempt, now() -| started);
}

const Measurement = struct { phase: Phase, ns: u64 };

pub fn span(start_ns: u64, phase: Phase, attempt: u64, ns: u64) void {
    enqueue(start_ns, attempt, null, &.{.{ .phase = phase, .ns = ns }}, null);
}

const CompletedAttempt = struct {
    start: u64,
    elapsed: u64,
    id: u64,
    timing: ?@import("profile_header.zig").Timing,
    request: ?Request = null,
    requested_sample: ?memory.HostSample = null,
};

pub fn recordAttempt(attempt: CompletedAttempt) void {
    const client: Measurement = .{ .phase = .client_attempt, .ns = attempt.elapsed };
    enqueue(attempt.start, attempt.id, attempt.request, if (attempt.timing) |timing| &.{
        client,
        .{ .phase = .host_queue, .ns = timing.queue_ns },
        .{ .phase = .host_handler, .ns = timing.handler_ns },
        .{ .phase = .host_store, .ns = timing.store_ns },
    } else &.{ client, .{ .phase = .host_unavailable, .ns = 0 } }, attempt.requested_sample);
}

test "profile attempt keeps supplied client spans and emits either Host measurements or a gap" {
    testStart();
    defer testStop();
    const started = begin();
    recordAttempt(.{ .start = started + 50, .elapsed = 40, .id = 12, .timing = .{ .queue_ns = 10, .handler_ns = 20, .store_ns = 15 } });
    recordAttempt(.{ .start = started, .elapsed = 100, .id = 13, .timing = null });
    var batch: Batch = .{};
    try std.testing.expectEqual(0, take(&batch));
    try std.testing.expectEqual(6, batch.len);
    const phases = [_]Phase{ .client_attempt, .host_queue, .host_handler, .host_store, .client_attempt, .host_unavailable };
    const durations = [_]u64{ 40, 10, 20, 15, 100, 0 };
    for (batch.records[0..batch.len], phases, durations, 0..) |record, phase, ns, index| {
        try std.testing.expectEqual(phase, record.phase);
        try std.testing.expectEqual(ns, record.duration_ns);
        try std.testing.expectEqual(@as(u64, if (index < 4) 12 else 13), record.attempt);
        try std.testing.expectEqual(if (index == 0) started + 50 else if (index == 4) started else 0, record.startNs());
    }
}

fn enqueue(started: u64, attempt: u64, request: ?Request, measurements: []const Measurement, requested_sample: ?memory.HostSample) void {
    if (started == 0 or !enabled()) return;
    const ms = Io.Clock.real.now(Io.Threaded.global_single_threaded.io()).toMilliseconds();
    const acquired = !busy.swap(true, .acquire);
    defer if (acquired) busy.store(false, .release);
    if (!enabled() or started < since.load(.acquire)) return;
    const sample = if (sampling.load(.acquire)) requested_sample else null;
    if (!acquired or measurements.len > capacity - pending.len) {
        drop(measurements.len);
        if (sample != null) _ = memory_losses.fetchAdd(1, .monotonic);
        return;
    }
    if (sample) |host| {
        if (pending.sample != null) _ = memory_losses.fetchAdd(1, .monotonic);
        pending.sample = .{ .client_index = pending.len, .host = host };
    }
    const code = if (request) |kind| @backingInt(kind) else 0;
    for (measurements) |measurement| {
        pending.records[pending.len] = .{
            .unix_ms = ms,
            .start_or_request = if (measurement.phase.host()) code else started,
            .duration_ns = measurement.ns,
            .attempt = attempt,
            .participant = participant,
            .phase = measurement.phase,
        };
        pending.len += 1;
    }
}

fn take(batch: *Batch) u64 {
    while (busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer busy.store(false, .release);
    batch.sample = pending.sample;
    pending.sample = null;
    batch.roster = if (roster_available.load(.acquire)) pending.roster else .{};
    batch.len = pending.len;
    @memcpy(batch.records[0..batch.len], pending.records[0..pending.len]);
    pending.len = 0;
    return lost.swap(0, .monotonic);
}

pub fn testStart() void {
    pending.len = 0;
    pending.sample = null;
    lost.store(0, .monotonic);
    active.store(true, .release);
}

pub fn testStop() void {
    active.store(false, .release);
    pending.len = 0;
    pending.sample = null;
}

pub fn testRecord(phase: Phase) ?Record {
    while (busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer busy.store(false, .release);
    for (pending.records[0..pending.len]) |record| {
        if (record.phase == phase) return record;
    }
    return null;
}

pub fn testCount(phase: Phase) usize {
    while (busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer busy.store(false, .release);
    var count: usize = 0;
    for (pending.records[0..pending.len]) |r| {
        if (r.phase == phase) count += 1;
    }
    return count;
}

test "profile bounded producer reports lost measurements and ignores disabled spans" {
    const testing = std.testing;
    try testing.expectEqual(0, begin());
    testStart();
    defer testStop();
    end(0, .paint, 0);
    end(begin(), .input_route, 0);
    for (0..capacity) |_| span(begin(), .host_queue, 17, 500);
    try testing.expectEqual(0, testCount(.paint));
    try testing.expectEqual(1, testCount(.input_route));
    var batch: Batch = .{};
    try testing.expectEqual(1, take(&batch));
    try testing.expectEqual(capacity, batch.len);
    try testing.expectEqual(17, batch.records[1].attempt);
    try testing.expectEqual(500, batch.records[1].duration_ns);
    try testing.expectEqual(0, take(&batch));
    try testing.expectEqual(0, batch.len);
}

pub fn enabled() bool {
    return active.load(.acquire);
}

pub fn drop(count: u64) void {
    if (!enabled()) return;
    var current = lost.load(.monotonic);
    while (true) {
        current = lost.cmpxchgWeak(current, current +| count, .monotonic, .monotonic) orelse return;
    }
}

pub const Mode = enum { off, timings, timings_memory };

pub const Status = struct {
    enabled: bool,
    limit_bytes: u64,
    used_bytes: u64,
    records: u64,
    evicted: u64,
    dropped: u64,
    oldest_ms: ?i64,
    newest_ms: ?i64,
    host: storage.Host,
    path: []const u8,
    local_writer: enum { unknown, inactive, recording, failed },
    unpersisted_drops: ?u64,
    unpersisted_memory_drops: ?u64 = null,
    memory_profile: storage.Status = .{ .limit_bytes = storage.min_bytes },

    pub fn mode(self: Status) Mode {
        if (!self.enabled) return .off;
        return if (self.memory_profile.enabled) .timings_memory else .timings;
    }
};

fn filePath(home: []const u8, buffer: []u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(home) or std.mem.indexOfScalar(u8, home, 0) != null) return error.InvalidHome;
    return std.fmt.bufPrint(buffer, "{s}/.rui-profile/profile.bin", .{home});
}

pub fn status(io: Io, home: []const u8, allocator: std.mem.Allocator) !Status {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &buf);
    const s = try storage.status(io, path);
    const local = terminal_path != null and std.mem.eql(u8, terminal_path.?, path);
    return .{
        .enabled = s.enabled,
        .unpersisted_memory_drops = if (local) memory_losses.load(.acquire) else null,
        .memory_profile = (try storage.memory(io, path, allocator, 0)).status,
        .local_writer = if (!local) .unknown else if (writerFailed()) .failed else if (enabled()) .recording else .inactive,
        .unpersisted_drops = if (local) unresolved.load(.acquire) else null,
        .limit_bytes = s.limit_bytes,
        .used_bytes = s.used_bytes,
        .records = s.records,
        .evicted = s.evicted,
        .dropped = s.dropped,
        .oldest_ms = s.oldest_ms,
        .newest_ms = s.newest_ms,
        .host = s.host,
        .path = try allocator.dupe(u8, path),
    };
}

pub fn writeStatus(io: Io, home: []const u8, allocator: std.mem.Allocator, writer: *Io.Writer) !void {
    const info = try status(io, home, allocator);
    defer allocator.free(info.path);
    try std.json.Stringify.value(info, .{ .escape_unicode = true }, writer);
    try writer.writeByte('\n');
}

pub fn writeRecent(io: Io, home: []const u8, allocator: std.mem.Allocator, max_records: usize, writer: *Io.Writer) !void {
    if (max_records == 0 or max_records > 100_000) return error.InvalidProfileCount;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const snapshot = try storage.read(io, try filePath(home, &buf), allocator, max_records);
    defer allocator.free(snapshot.records);
    try std.json.Stringify.value(.{ .status = snapshot.status }, .{}, writer);
    try writer.writeByte('\n');
    for (snapshot.records, 0..) |r, i| {
        try writer.print("{{\"unix_ms\":{d},\"participant\":\"{x}\",\"phase\":\"{s}\",\"attempt\":\"{x}\",\"start_ns\":{d},\"duration_ns\":{d}", .{ r.unix_ms, r.participant, @tagName(r.phase), r.attempt, r.startNs(), r.duration_ns });
        var request = r.request();
        if (r.phase == .client_attempt and i + 1 < snapshot.records.len) {
            const next = snapshot.records[i + 1];
            if (next.participant == r.participant and next.attempt == r.attempt) request = next.request();
        }
        if (request) |kind| try writer.print(",\"request\":\"{s}\"", .{@tagName(kind)});
        try writer.writeAll("}\n");
    }
}

pub fn writeMemory(io: Io, home: []const u8, allocator: std.mem.Allocator, max_records: usize, writer: *Io.Writer) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const snapshot = try storage.memory(io, try filePath(home, &buf), allocator, max_records);
    defer allocator.free(snapshot.records);
    try std.json.Stringify.value(.{ .memory_status = snapshot.status }, .{}, writer);
    try writer.writeByte('\n');
    for (snapshot.records) |r| try r.write(writer);
}

pub fn advice(err: anyerror) []const u8 {
    return switch (err) {
        error.WriteFailed => "Could not write profile output. Check the destination and run rui profile status.",
        error.ProfileClearRequired => "Changing the limit requires empty history. To discard it, run rui profile disable and rui profile clear first.",
        error.InvalidProfile => "The recording is damaged. Run rui profile clear to discard its history.",
        error.ProfileBusy => "Another client is using the recording. Try again shortly.",
        error.InsecureProfile, error.InsecureCredentialDirectory, error.InsecureCredentialFile => "Check ownership and private permissions on the profiling directory and recording file.",
        else => "Check local disk space and permissions, then retry rui profile status.",
    };
}

pub const Action = storage.Action;
pub const Changes = storage.Changes;

pub fn outcome(comptime view: enum { cli, settings }, publication: ?Changes) []const u8 {
    const changes = publication orelse return "";
    return switch (changes.timings) {
        inline else => |timings| switch (changes.memory) {
            inline else => |mem| comptime switch (view) {
                .cli => " Timings " ++ outcomeText(timings) ++ ", memory " ++ outcomeText(mem) ++ ".",
                .settings => " Time " ++ compactOutcome(timings) ++ " Mem " ++ compactOutcome(mem),
            },
        },
    };
}

fn outcomeText(comptime value: anytype) []const u8 {
    return if (value == .cleanup_uncertain) "committed (cleanup uncertain)" else @tagName(value);
}

fn compactOutcome(comptime value: anytype) []const u8 {
    return switch (value) {
        .unchanged => "same",
        .committed => "saved",
        .uncertain => "?",
        .cleanup_uncertain => "trim?",
    };
}

pub fn setMode(io: Io, home: []const u8, mode: Mode, changes: *Changes) !void {
    try configure(io, home, switch (mode) {
        .off => .disable,
        .timings => .timings,
        .timings_memory => .memory,
    }, changes);
}

pub fn configure(io: Io, home: []const u8, action: Action, changes: *Changes) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &buf);
    const result = storage.configure(io, path, action, changes);
    if (terminal_path) |current| {
        if (std.mem.eql(u8, current, path)) {
            const next = result catch |err| blk: {
                if (changes.unchanged()) return err;
                break :blk storage.status(io, path) catch |read_err| {
                    if (!stopWriter()) earlier_failure = true;
                    return read_err;
                };
            };
            if (enabled() and next.enabled and writing_generation.load(.acquire) == next.generation) {
                if (action == .memory or action == .timings) try refreshSampling(io, current, next.generation);
            } else {
                if (!stopWriter()) earlier_failure = true;
                if (next.enabled) try startWriter(io, current, next.generation, .follow);
            }
        }
    }
    _ = try result;
}

var terminal_path: ?[]const u8 = null;
var worker: ?std.Thread = null;
var stopping: Atomic(bool) = .init(false);
var earlier_failure = false;

const Recording = enum { follow, pinned };

pub fn start(io: Io, home: []const u8) !void {
    return startWithPolicy(io, home, .follow);
}

pub fn startPinned(io: Io, home: []const u8) !void {
    return startWithPolicy(io, home, .pinned);
}

fn startWithPolicy(io: Io, home: []const u8, recording: Recording) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &buf);
    if (terminal_path != null) return error.AlreadyStarted;
    terminal_path = try std.heap.page_allocator.dupe(u8, path);
    earlier_failure = false;
    errdefer stop();
    const current = try storage.status(io, path);
    if (current.enabled) try startWriter(io, terminal_path.?, current.generation, recording);
}

fn refreshSampling(io: Io, path: []const u8, generation: u64) !void {
    const current = (try storage.memory(io, path, std.heap.page_allocator, 0)).status;
    const requested = current.enabled and current.generation == generation;
    if (requested == sampling.load(.acquire)) return;
    last_request.store(0, .monotonic);
    while (busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer busy.store(false, .release);
    roster_available.store(false, .release);
    sampling.store(requested, .release);
}

fn startWriter(io: Io, path: []const u8, generation: u64, recording: Recording) !void {
    stopping.store(false, .release);
    unresolved.store(0, .release);
    degraded.store(false, .release);
    since.store(if (recording == .pinned) 0 else now(), .release);
    writing_generation.store(generation, .release);
    io.random(std.mem.asBytes(&participant));
    memory_losses.store(0, .monotonic);
    if (recording == .follow) try refreshSampling(io, path, generation);
    errdefer sampling.store(false, .release);
    worker = try @import("signal_stack.zig").spawn(.{}, run, .{ path, generation, recording });
    active.store(true, .release);
}

var degraded: Atomic(bool) = .init(false);
var unresolved: Atomic(u64) = .init(0);

pub fn writerFailed() bool {
    return degraded.load(.acquire) or memory_losses.load(.acquire) != 0;
}

fn failed(losses: u64) void {
    unresolved.store(losses, .release);
    degraded.store(true, .release);
}

fn stopWriter() bool {
    active.store(false, .release);
    stopping.store(true, .release);
    if (worker) |thread| thread.join();
    active.store(false, .release);
    worker = null;
    sampling.store(false, .release);
    return !writerFailed();
}

pub fn stop() void {
    _ = stopChecked();
}

pub fn stopChecked() bool {
    const ok = stopWriter() and !earlier_failure;
    if (terminal_path) |path| std.heap.page_allocator.free(path);
    terminal_path = null;
    if (!ok and !@import("builtin").is_test) @import("stderr.zig").diagnosticBytes("rui: performance recording incomplete. Check disk space and permissions, then run rui profile status.\n");
    return ok;
}

fn run(path: []const u8, initial: u64, recording: Recording) void {
    var threaded: Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var generation = initial;
    var batch: Batch = .{};
    var ticks: u8 = 0;
    while (true) {
        io.sleep(.fromMilliseconds(100), .awake) catch {};
        const final = stopping.load(.acquire);
        ticks += 1;
        const changed = flush(io, path, generation, &batch);
        if (final) return;
        if (changed or ticks >= 10) {
            ticks = 0;
            poll(io, path, &generation, &batch, recording);
        }
    }
}

fn flush(io: Io, path: []const u8, generation: u64, batch: *Batch) bool {
    const gaps = unresolved.load(.acquire) +| take(batch);
    if (sampling.load(.acquire)) flushMemory(io, path, generation, batch) catch |err| {
        if (err == error.ProfileChanged) sampling.store(false, .release);
        if (err != error.ProfileChanged and err != error.ProfileBatchDropped and batch.len > 0) _ = memory_losses.fetchAdd(1, .monotonic);
    };
    if (batch.len == 0 and gaps == 0) return false;
    storage.append(io, path, generation, batch.records[0..batch.len], gaps) catch |err| {
        if (err == error.ProfileChanged) return true;
        failed(if (err == error.ProfileBatchDropped) 0 else gaps +| batch.len);
        return false;
    };
    unresolved.store(0, .release);
    degraded.store(false, .release);
    return false;
}

fn flushMemory(io: Io, path: []const u8, generation: u64, batch: *const Batch) !void {
    const losses = memory_losses.load(.monotonic);
    var saved = false;
    defer if (saved) {
        _ = memory_losses.fetchSub(losses, .monotonic);
    };
    if (batch.len == 0) {
        if (losses != 0) try storage.appendMemory(io, path, generation, &.{}, losses);
        saved = true;
        return;
    }
    const sampled = if (batch.sample) |s| &batch.records[s.client_index] else null;
    var trigger = sampled orelse &batch.records[0];
    for (batch.records[0..batch.len]) |*r| {
        if (r.startNs() == 0) continue;
        if (trigger.startNs() == 0 or r.phase == .input_route or r.phase == .switch_published or r.phase == .switch_published_input_rejected) trigger = r;
    }
    var heap: memory.Heap = .{};
    const terminal = memory.Reading.capture(&heap);
    const record: memory.Record = .{
        .unix_ms = Io.Clock.real.now(io).toMilliseconds(),
        .participant = trigger.participant,
        .phase = trigger.phase,
        .trigger_ns = trigger.startNs(),
        .events = batch.len,
        .terminal = terminal,
        .attempt = if (sampled) |r| r.attempt else 0,
        .host = if (batch.sample) |s| s.host else .{},
        .terminal_heap = heap,
        .roster = batch.roster,
    };
    storage.appendMemory(io, path, generation, &.{record}, losses) catch |err| {
        saved = err == error.ProfileBatchDropped;
        return err;
    };
    saved = true;
}

fn poll(io: Io, path: []const u8, generation: *u64, batch: *Batch, recording: Recording) void {
    const state = storage.status(io, path) catch {
        active.store(false, .release);
        failed(unresolved.load(.acquire));
        return;
    };
    if (generation.* != state.generation) {
        active.store(false, .release);
        _ = take(batch);
        unresolved.store(0, .release);
        if (recording == .pinned) return;
        sampling.store(false, .release);
        memory_losses.store(0, .monotonic);
        generation.* = state.generation;
        writing_generation.store(state.generation, .release);
        since.store(now(), .release);
    }
    if (recording == .follow and state.enabled) {
        refreshSampling(io, path, state.generation) catch {
            sampling.store(false, .release);
            failed(unresolved.load(.acquire));
            return;
        };
    }
    active.store(state.enabled and !stopping.load(.acquire), .release);
}

test "profile admits the requested sample and all attempt timings together at the capacity boundary" {
    const t = std.testing;
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(buf[0..try tmp.dir.realPath(t.io, &buf)], &name);
    const initial = try storage.testConfigure(t.io, path, .memory);
    testStart();
    defer testStop();
    try refreshSampling(t.io, path, initial.generation);
    defer sampling.store(false, .release);
    var batch: Batch = .{};
    const Attempt = @import("client.zig").Attempt;
    const first: Attempt = .{ .start = begin(), .id = 11, .timing = .{ .queue_ns = 1, .handler_ns = 2, .store_ns = 1 }, .memory = true, .sample = .{ .lifetime = 17 } };
    for ([_]bool{ false, true }) |measured| {
        const count: usize = if (measured) 4 else 2;
        const attempt: Attempt = .{
            .start = first.start + 10,
            .id = 22,
            .timing = if (measured) first.timing else null,
            .memory = true,
            .sample = if (measured) .{ .lifetime = 18 } else null,
        };
        for (0..5) |remaining| {
            const generation = (try storage.testConfigure(t.io, path, .clear)).generation;
            first.finish();
            for (4..capacity - remaining) |_| span(first.start, .paint, 0, 1);
            attempt.finish();
            try t.expect(!flush(t.io, path, generation, &batch));
            const fits = count <= remaining;
            const timings = try storage.status(t.io, path);
            try t.expectEqual(capacity - remaining + (if (fits) count else 0), timings.records);
            try t.expectEqual(if (fits) 0 else count, timings.dropped);
            try t.expectEqual(if (fits and !measured) storage.Host.mixed else .observed, timings.host);
            const samples = try storage.memory(t.io, path, t.allocator, 1);
            defer t.allocator.free(samples.records);
            try t.expectEqual(1, samples.status.dropped);
            try t.expectEqual(1, samples.records.len);
            const row = samples.records[0];
            try t.expectEqual(timings.records, row.events);
            try t.expectEqual(Phase.client_attempt, row.phase);
            const kept = if (fits) attempt else first;
            try t.expectEqual(kept.start, row.trigger_ns);
            try t.expectEqual(kept.id, row.attempt);
            try t.expectEqual((kept.sample orelse memory.HostSample{}).lifetime, row.host.lifetime);
        }
    }
}

test "profile timing losses saturate and drain once across SDK reports and rejected attempts" {
    const t = std.testing;
    testStart();
    defer testStop();
    const max = std.math.maxInt(u64);
    var batch: Batch = .{};
    for ([_][3]u64{ .{ max, 1, max }, .{ 1, max, max }, .{ 2, 3, 5 } }) |pair| {
        drop(pair[0]);
        drop(pair[1]);
        try t.expectEqual(pair[2], take(&batch));
        try t.expectEqual(0, take(&batch));
    }
    const attempt: @import("client.zig").Attempt = .{ .start = begin(), .id = 22 };
    for ([_]u64{ 3, max - 1 }) |gaps| {
        drop(gaps);
        busy.store(true, .release);
        attempt.finish();
        busy.store(false, .release);
        try t.expectEqual(gaps +| 2, take(&batch));
        try t.expectEqual(0, batch.len);
        try t.expectEqual(0, take(&batch));
    }
}

test "profile counts incoming gaps and failed records exactly once through recovery" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try configure(t.io, home, .{ .enable = null }, &changes);
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &name);
    const generation = (try storage.status(t.io, path)).generation;
    var batch: Batch = .{};
    testStart();
    defer testStop();
    defer storage.test_fault = .none;
    var total: u64 = 0;
    for ([_]@TypeOf(storage.test_fault){ .reserve, .payload, .finalize }) |fault| {
        storage.test_fault = fault;
        drop(2);
        end(begin(), .paint, 0);
        try t.expect(!flush(t.io, path, generation, &batch));
        try t.expect(writerFailed());
        try t.expectEqual(@as(u64, if (fault == .reserve) 3 else 0), unresolved.load(.acquire));
        storage.test_fault = .none;
        end(begin(), .write, 0);
        try t.expect(!flush(t.io, path, generation, &batch));
        total += 3;
        try t.expectEqual(total, (try storage.status(t.io, path)).dropped);
        try t.expect(!writerFailed());
    }
}

test "profile persistent append failure survives a successful poll and reports final flush loss" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try configure(t.io, home, .{ .enable = null }, &changes);
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &name);
    const lock = try Io.Dir.openFileAbsolute(t.io, path, .{ .mode = .read_write });
    defer lock.close(t.io);
    var generation = (try storage.status(t.io, path)).generation;
    var batch: Batch = .{};
    testStart();
    defer testStop();
    stopping.store(false, .release);
    defer {
        degraded.store(false, .release);
        unresolved.store(0, .release);
    }
    try lock.lock(t.io, .shared);
    for (1..3) |n| {
        end(begin(), .paint, 0);
        try t.expect(!flush(t.io, path, generation, &batch));
        poll(t.io, path, &generation, &batch, .follow);
        try t.expect(writerFailed());
        try t.expectEqual(n, unresolved.load(.acquire));
    }
    lock.unlock(t.io);
    end(begin(), .paint, 0);
    try t.expect(!flush(t.io, path, generation, &batch));
    try t.expect(!writerFailed());
    try t.expectEqual(2, (try storage.status(t.io, path)).dropped);
    try lock.lock(t.io, .exclusive);
    poll(t.io, path, &generation, &batch, .follow);
    try t.expect(!enabled() and writerFailed());
    lock.unlock(t.io);
    try start(t.io, home);
    try lock.lock(t.io, .shared);
    defer lock.unlock(t.io);
    end(begin(), .paint, 0);
    try t.expect(!stopChecked());
    try t.expectEqual(1, unresolved.load(.acquire));
}

test "profile failure is still reported at stop after recording is turned off and on" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try configure(t.io, home, .{ .enable = null }, &changes);
    try start(t.io, home);
    defer stop();
    const lock = try Io.Dir.openFileAbsolute(t.io, terminal_path.?, .{ .mode = .read_write });
    defer lock.close(t.io);
    var generation = writing_generation.load(.acquire);
    var batch: Batch = .{};
    try lock.lock(t.io, .exclusive);
    poll(t.io, terminal_path.?, &generation, &batch, .follow);
    try t.expect(writerFailed());
    lock.unlock(t.io);
    try setMode(t.io, home, .off, &changes);
    try setMode(t.io, home, .timings, &changes);
    try t.expect(!stopChecked());
    try start(t.io, home);
    try t.expect(stopChecked());
}

test "profile live enable, flush on shutdown, private snapshot and restart" {
    const t = std.testing;
    var changes: Changes = .{};
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    {
        try start(t.io, home);
        defer stop();
        try t.expect(!enabled());
        try configure(t.io, home, .{ .enable = null }, &changes);
        try t.expect(enabled());
        const prior = begin();
        try configure(t.io, home, .clear, &changes);
        end(prior, .task_wait, 0);
        span(prior, .host_handler, 10, 500);
        try t.expectEqual(0, testCount(.task_wait));
        try t.expectEqual(0, testCount(.host_handler));
        span(begin(), .host_handler, 21, 500);
        end(begin(), .client_attempt, 21);
    }
    try start(t.io, home);
    defer stop();
    try t.expect(enabled());
    var output: Io.Writer.Allocating = .init(t.allocator);
    defer output.deinit();
    try writeRecent(t.io, home, t.allocator, 10, &output.writer);
    try t.expect(std.mem.indexOf(u8, output.written(), "host_handler") != null);
    try t.expect(std.mem.indexOf(u8, output.written(), home) == null);
    try t.expectEqual(2, (try storage.status(t.io, terminal_path.?)).records);
    try configure(t.io, home, .disable, &changes);
    try t.expect(!enabled());
    try configure(t.io, home, .clear, &changes);
    const info = try status(t.io, home, t.allocator);
    defer t.allocator.free(info.path);
    try t.expectEqual(0, info.records);
}

test "profile read names known requests without exposing a Host timestamp or labeling SDK attempts" {
    const t = std.testing;
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &path_buf);
    const generation = (try storage.testConfigure(t.io, path, .timings)).generation;
    testStart();
    defer testStop();
    const started = begin();
    recordAttempt(.{ .start = started, .elapsed = 50, .id = 1, .request = .inspect_session, .timing = .{ .queue_ns = 1, .handler_ns = 3, .store_ns = 2 } });
    recordAttempt(.{ .start = started, .elapsed = 60, .id = 2, .timing = null });
    recordAttempt(.{ .start = started, .elapsed = 70, .id = 3, .request = .activity_page, .timing = null });
    var batch: Batch = .{};
    try t.expectEqual(0, take(&batch));
    try storage.append(t.io, path, generation, batch.records[0..batch.len], 0);
    const Row = struct { start_ns: u64, request: ?[]const u8 = null };
    for ([_]usize{ 8, 5, 1 }) |last| {
        var output: Io.Writer.Allocating = .init(t.allocator);
        defer output.deinit();
        try writeRecent(t.io, home, t.allocator, last, &output.writer);
        var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
        _ = lines.next().?;
        for (8 - last..8) |index| {
            const row = try std.json.parseFromSlice(Row, t.allocator, lines.next().?, .{ .ignore_unknown_fields = true });
            defer row.deinit();
            try t.expectEqual(if (index == 0 or index == 4 or index == 6) started else 0, row.value.start_ns);
            switch (index) {
                0...3 => try t.expectEqualStrings("inspect_session", row.value.request.?),
                4, 5 => try t.expect(row.value.request == null),
                else => try t.expectEqualStrings("activity_page", row.value.request.?),
            }
        }
        try t.expect(lines.next() == null);
    }
}

test "profile modes reconcile an open client with CLI changes and retain both histories" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try configure(t.io, home, .{ .enable = storage.min_bytes }, &changes);
    try start(t.io, home);
    defer stop();
    const path = terminal_path.?;
    try t.expect(!requestMemory(begin()));
    _ = try storage.testConfigure(t.io, path, .memory);
    try setMode(t.io, home, .timings_memory, &changes);
    try t.expect(requestMemory(begin()));
    end(begin(), .paint, 0);
    try t.expect(stopChecked());
    try start(t.io, home);
    try configure(t.io, home, .{ .enable = null }, &changes);
    const on = try status(t.io, home, t.allocator);
    defer t.allocator.free(on.path);
    try t.expectEqual(Mode.timings_memory, on.mode());
    try setMode(t.io, home, .timings, &changes);
    try t.expect(enabled());
    try t.expect(!requestMemory(begin() + memory.interval_ns));
    const timings = try status(t.io, home, t.allocator);
    defer t.allocator.free(timings.path);
    try t.expectEqual(Mode.timings, timings.mode());
    try t.expectEqual(storage.min_bytes, timings.limit_bytes);
    try t.expectEqual(1, timings.records);
    try t.expectEqual(1, timings.memory_profile.records);
    try setMode(t.io, home, .timings_memory, &changes);
    try t.expect(requestMemory(begin()));
    try setMode(t.io, home, .off, &changes);
    try t.expect(!enabled());
    const off = try status(t.io, home, t.allocator);
    defer t.allocator.free(off.path);
    try t.expectEqual(Mode.off, off.mode());
    try t.expectEqual(1, off.records);
    try t.expectEqual(1, off.memory_profile.records);
    try setMode(t.io, home, .timings, &changes);
    try t.expect(!requestMemory(begin()));
}

test "profile memory transitions keep queued and in-flight timings until Off" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &path_buf);
    try setMode(t.io, home, .timings, &changes);
    try start(t.io, home);
    defer stop();
    const Attempt = @import("client.zig").Attempt;
    var attempts: [2]Attempt = undefined;
    var cutoff: u64 = 0;
    for ([_]Mode{ .timings_memory, .timings }, &attempts) |mode, *attempt| {
        attempt.* = Attempt.begin(t.io, "/v1/activity-page");
        attempt.memory = requestMemory(attempt.start);
        try t.expectEqual(mode == .timings, attempt.memory);
        end(attempt.start, .paint, attempt.id);
        try setMode(t.io, home, mode, &changes);
        if (mode == .timings) cutoff = (try storage.memory(t.io, path, t.allocator, 0)).status.records;
        attempt.finish();
    }
    try t.expect(!requestMemory(begin() + memory.interval_ns));
    try t.expect(stopChecked());
    try t.expectEqual(cutoff, (try storage.memory(t.io, path, t.allocator, 0)).status.records);
    try start(t.io, home);
    const prior = Attempt.begin(t.io, "/v1/activity-page");
    try setMode(t.io, home, .off, &changes);
    try t.expectEqual(0, begin());
    try setMode(t.io, home, .timings, &changes);
    prior.finish();
    try t.expect(stopChecked());
    const history = try storage.read(t.io, path, t.allocator, 10);
    defer t.allocator.free(history.records);
    try t.expectEqual(6, history.records.len);
    try t.expectEqual(0, history.status.dropped);
    for (history.records, 0..) |record, index| {
        const attempt = attempts[index / 3];
        const phase = ([_]Phase{ .paint, .client_attempt, .host_unavailable })[index % 3];
        try t.expectEqual(phase, record.phase);
        try t.expectEqual(attempt.id, record.attempt);
        try t.expectEqual(history.records[0].participant, record.participant);
        if (phase != .host_unavailable) try t.expectEqual(attempt.start, record.startNs());
    }
}

test "profile modes follow external memory changes while timings stay enabled" {
    const t = std.testing;
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(buf[0..try tmp.dir.realPath(t.io, &buf)], &name);
    var generation = (try storage.testConfigure(t.io, path, .timings)).generation;
    var batch: Batch = .{};
    stopping.store(false, .release);
    defer stop();
    _ = try storage.testConfigure(t.io, path, .memory);
    poll(t.io, path, &generation, &batch, .follow);
    try t.expect(requestMemory(begin()));
    _ = try storage.testConfigure(t.io, path, .timings);
    poll(t.io, path, &generation, &batch, .follow);
    try t.expect(enabled());
    try t.expect(!requestMemory(begin() + memory.interval_ns));
}

test "memory profile never repeats a stale roster after an update overlaps a timing batch" {
    if (!@import("os").supported) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var changes: Changes = .{};
    try configure(t.io, home, .memory, &changes);
    var name: [std.fs.max_path_bytes]u8 = undefined;
    const path = try filePath(home, &name);
    const generation = (try storage.status(t.io, path)).generation;
    testStart();
    defer testStop();
    try refreshSampling(t.io, path, generation);
    defer sampling.store(false, .release);
    const large: memory.Roster = .{ .count = 770, .capacity = 1024, .rows = 770, .row_capacity = 4692 };
    const small: memory.Roster = .{ .count = 2, .capacity = 1024, .rows = 2, .row_capacity = 80 };
    var batch: Batch = .{};
    const frames = [_]struct { update: ?memory.Roster, contended: bool = false, expected: ?memory.Roster }{
        .{ .update = large, .expected = large },
        .{ .update = null, .expected = large },
        .{ .update = small, .contended = true, .expected = null },
        .{ .update = null, .expected = null },
        .{ .update = small, .expected = small },
    };
    for (frames) |frame| {
        if (frame.update) |update| {
            busy.store(frame.contended, .release);
            defer busy.store(false, .release);
            publishRoster(update);
        }
        end(begin(), .paint, 0);
        try t.expect(!flush(t.io, path, generation, &batch));
    }
    var bytes: Io.Writer.Allocating = .init(t.allocator);
    defer bytes.deinit();
    try writeMemory(t.io, home, t.allocator, frames.len, &bytes.writer);
    var lines = std.mem.tokenizeScalar(u8, bytes.written(), '\n');
    _ = lines.next().?;
    for (frames) |frame| {
        const sample = try std.json.parseFromSlice(struct { roster: ?memory.Roster }, t.allocator, lines.next().?, .{ .ignore_unknown_fields = true });
        defer sample.deinit();
        try t.expectEqual(frame.expected, sample.value.roster);
    }
    try t.expect(lines.next() == null);
}

test "memory profile coalesces Host requests and separates terminal bytes from timing history" {
    const t = std.testing;
    var changes: Changes = .{};
    if (!@import("os").supported) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    try configure(t.io, home, .memory, &changes);
    var host: memory.Host = .{};
    host.publish(.{ .occupied = 3, .releases = 4 });
    try t.expect(!host.wantsWork());
    host.requestWork();
    try t.expect(host.wantsWork());
    host.publishWork(65536, 7);
    const sample = host.sample(t.io).?;
    try t.expect(sample.lifetime != 0);
    try t.expect(sample.reading.footprint > 0 and sample.reading.footprint != std.math.maxInt(u64));
    if (@import("os").proc_memory) try t.expect(sample.reading.dirty != std.math.maxInt(u64));
    host.sampling.store(true, .release);
    try t.expect(host.sample(t.io) == null);
    host.sampling.store(false, .release);
    {
        try start(t.io, home);
        defer stop();
        const ts = begin();
        try t.expect(requestMemory(ts));
        try t.expect(!requestMemory(ts + 1));
        publishRoster(.{ .count = 17, .capacity = 32, .rows = 12, .row_capacity = 128 });
        recordAttempt(.{
            .start = ts,
            .elapsed = 200,
            .id = 42,
            .timing = .{ .handler_ns = 12, .store_ns = 5, .queue_ns = 1 },
            .requested_sample = sample,
        });
        end(ts, .switch_published, 0);
    }
    var bytes: Io.Writer.Allocating = .init(t.allocator);
    defer bytes.deinit();
    try writeMemory(t.io, home, t.allocator, 10, &bytes.writer);
    for ([_][]const u8{ "\"occupied\":3", "\"heap_release_attempts\":4", "\"sqlite_cache_bytes\":65536", "\"held_mcp_tasks\":7", "\"roster\":{", "\"count\":17", "\"capacity\":32", "\"rows\":12", "\"row_capacity\":128", "switch_published", "\"attempt\":\"2a\"" }) |text| try t.expect(std.mem.indexOf(u8, bytes.written(), text) != null);
    for ([_][]const u8{ home, "duration_ns", "pid" }) |text| try t.expect(std.mem.indexOf(u8, bytes.written(), text) == null);
    var timings: Io.Writer.Allocating = .init(t.allocator);
    defer timings.deinit();
    try writeRecent(t.io, home, t.allocator, 10, &timings.writer);
    try t.expect(std.mem.indexOf(u8, timings.written(), "duration_ns") != null);
    try t.expect(std.mem.indexOf(u8, timings.written(), "footprint") == null);
}
