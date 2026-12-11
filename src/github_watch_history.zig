const std = @import("std");
const watch = @import("github_pr_watch.zig");
const scratch = @import("github_watch_file.zig");
const File = scratch.File;
const RunState = watch.RunState;
const Watch = watch.Watch;

pub const History = struct {
    runs: RunIndex,
    statuses: StatusIndex,

    const Self = @This();
    const RunIndex = Index(8, 2);
    const StatusIndex = Index(32, 17);
    pub const max_run_bytes = RunIndex.max_bytes;
    pub const max_status_bytes = StatusIndex.max_bytes;

    pub fn init(runs: *File, statuses: *File) Self {
        return .{ .runs = .{ .file = runs }, .statuses = .{ .file = statuses } };
    }

    pub fn run(self: *const Self, id: u64) !?RunState {
        const value = (try self.runs.get(&runKey(id))) orelse return null;
        const tag = std.enums.fromInt(std.meta.Tag(RunState), value[0]) orelse return error.InvalidHistory;
        return switch (tag) {
            .queued => .queued,
            .in_progress => .in_progress,
            .waiting => .waiting,
            .requested => .requested,
            .pending => .pending,
            .completed => .{ .completed = std.enums.fromInt(watch.RunConclusion, value[1]) orelse return error.InvalidHistory },
        };
    }

    pub fn putRun(self: *const Self, id: u64, state: RunState) !void {
        try self.runs.put(&runKey(id), &.{ @backingInt(state), if (state == .completed) @backingInt(state.completed) else 0 });
    }

    pub fn status(self: *const Self, key: *const [32]u8) !?Watch.Status {
        const value = (try self.statuses.get(key)) orelse return null;
        return .{
            .id = std.mem.readInt(u64, value[0..8], .little),
            .created_at = std.mem.readInt(i64, value[8..16], .little),
            .state = std.enums.fromInt(watch.CommitState, value[16]) orelse return error.InvalidHistory,
        };
    }

    pub fn putStatus(self: *const Self, key: *const [32]u8, state: Watch.Status) !void {
        var value: [17]u8 = undefined;
        std.mem.writeInt(u64, value[0..8], state.id, .little);
        std.mem.writeInt(i64, value[8..16], state.created_at, .little);
        value[16] = @backingInt(state.state);
        try self.statuses.put(key, &value);
    }

    pub fn clearStatuses(self: *const Self) !void {
        try self.statuses.file.truncate(0);
    }
};

fn runKey(id: u64) [8]u8 {
    var key: [8]u8 = undefined;
    std.mem.writeInt(u64, &key, id, .little);
    return key;
}

const bucket_count = 16 * 1024;
const directory_bytes = bucket_count * 2;
const empty_directory: [directory_bytes]u8 = @splat(0);

fn bucketOffset(key: []const u8) u64 {
    return 2 * (std.hash.Wyhash.hash(0, key) % bucket_count);
}

fn Index(comptime key_bytes: usize, comptime value_bytes: usize) type {
    comptime std.debug.assert(Watch.max_source_history <= std.math.maxInt(u16));
    return struct {
        file: *File,

        const Self = @This();
        const Key = [key_bytes]u8;
        const Value = [value_bytes]u8;
        const value_offset = 2 + key_bytes;
        const record_bytes = value_offset + value_bytes;
        const max_bytes = directory_bytes + Watch.max_source_history * record_bytes;
        const Record = [record_bytes]u8;
        const Match = struct { offset: u64, value: Value };
        const Search = struct { head: u16 = 0, entry: ?Match = null };

        fn search(self: Self, key: *const Key, bucket: u64) !Search {
            const length = self.file.length;
            if (length == 0) return .{};
            if (length < directory_bytes or length > max_bytes or (length - directory_bytes) % record_bytes != 0) return error.InvalidHistory;
            const count = (length - directory_bytes) / record_bytes;
            var head_bytes: [2]u8 = undefined;
            try self.file.readAt(bucket, &head_bytes);
            const head = std.mem.readInt(u16, &head_bytes, .little);
            var link = head;
            if (link > count) return error.InvalidHistory;
            while (link != 0) {
                const offset = directory_bytes + (@as(u64, link) - 1) * record_bytes;
                var row: Record = undefined;
                try self.file.readAt(offset, &row);
                if (std.mem.eql(u8, row[2..value_offset], key)) return .{
                    .head = head,
                    .entry = .{ .offset = offset, .value = row[value_offset..].* },
                };
                const previous = std.mem.readInt(u16, row[0..2], .little);
                if (previous >= link) return error.InvalidHistory;
                link = previous;
            }
            return .{ .head = head };
        }

        fn get(self: Self, key: *const Key) !?Value {
            const result = try self.search(key, bucketOffset(key));
            return if (result.entry) |entry| entry.value else null;
        }

        fn put(self: Self, key: *const Key, value: *const Value) !void {
            const bucket = bucketOffset(key);
            const result = try self.search(key, bucket);
            if (result.entry) |entry| return self.file.writeAt(entry.offset + value_offset, value);
            if (self.file.length == max_bytes) return error.OutOfMemory;
            if (self.file.length == 0) try self.file.writeAt(0, &empty_directory);
            const offset = self.file.length;
            var row: Record = undefined;
            std.mem.writeInt(u16, row[0..2], result.head, .little);
            row[2..value_offset].* = key.*;
            row[value_offset..].* = value.*;
            try self.file.writeAt(offset, &row);
            const link = (offset - directory_bytes) / record_bytes + 1;
            var head: [2]u8 = undefined;
            std.mem.writeInt(u16, &head, @intCast(link), .little);
            try self.file.writeAt(bucket, &head);
        }
    };
}

pub const TestFiles = struct {
    usage: std.atomic.Value(u64),
    pool: scratch.Pool,
    disk: History,

    pub fn init(self: *TestFiles) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        self.usage = .init(0);
        self.pool = try scratch.Pool.open(std.testing.io, tmp.dir, 1, .{
            .used = &self.usage,
            .limit = History.max_run_bytes + History.max_status_bytes + 4096,
        });
        self.disk = .init(self.pool.file(.runs), self.pool.file(.statuses));
    }

    pub fn history(self: *TestFiles) Watch.History {
        return .of(&self.disk);
    }

    pub fn deinit(self: *TestFiles) void {
        self.pool.deinit();
    }
};

fn statusKey(id: u64) [32]u8 {
    var key: [32]u8 = @splat(0);
    std.mem.writeInt(u64, key[0..8], id, .little);
    return key;
}

test "PR watch history grows on insert, replaces colliding records, and clears statuses" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    const budget: @import("ScratchBudget.zig") = .{ .used = &usage, .limit = 128 * 1024 };
    var pool = try scratch.Pool.open(io, tmp.dir, 11, budget);
    defer pool.deinit();
    const runs = pool.file(.runs);
    const statuses = pool.file(.statuses);
    const history = History.init(runs, statuses);

    try std.testing.expectEqual(null, try history.run(0));
    try std.testing.expectEqual(null, try history.status(&statusKey(0)));
    try std.testing.expectEqual(0, usage.load(.acquire));
    var collision: u64 = 1;
    while (bucketOffset(&statusKey(collision)) != bucketOffset(&statusKey(0))) : (collision += 1) {}
    const old: Watch.Status = .{ .id = 10, .created_at = -20, .state = .pending };
    const newest: Watch.Status = .{ .id = std.math.maxInt(u64), .created_at = std.math.minInt(i64), .state = .@"error" };
    try history.putRun(0, .queued);
    try history.putStatus(&statusKey(0), old);
    try history.putStatus(&statusKey(collision), old);
    const before = usage.load(.acquire);
    try std.testing.expectEqual(directory_bytes + 12, runs.length);
    try std.testing.expectEqual(directory_bytes + 2 * 51, statuses.length);
    try history.putStatus(&statusKey(0), newest);
    try history.putRun(0, .{ .completed = .stale });
    try std.testing.expectEqual(before, usage.load(.acquire));

    const reopened = History.init(runs, statuses);
    try std.testing.expectEqual(newest, (try reopened.status(&statusKey(0))).?);
    try std.testing.expectEqual(old, (try reopened.status(&statusKey(collision))).?);
    try std.testing.expectEqual(@as(RunState, .{ .completed = .stale }), (try reopened.run(0)).?);
    try reopened.clearStatuses();
    try reopened.clearStatuses();
    try std.testing.expectEqual(directory_bytes + 12, usage.load(.acquire));
    try std.testing.expectEqual(null, try reopened.status(&statusKey(0)));
    try reopened.putStatus(&statusKey(collision), old);
    try std.testing.expectEqual(null, try reopened.status(&statusKey(0)));
    try std.testing.expectEqual(old, (try reopened.status(&statusKey(collision))).?);
    try std.testing.expectEqual(@as(RunState, .{ .completed = .stale }), (try reopened.run(0)).?);
}

test "PR watch history bounds both sources and permits replacement at capacity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    const budget: @import("ScratchBudget.zig") = .{ .used = &usage, .limit = History.max_run_bytes + History.max_status_bytes + 4096 };
    var pool = try scratch.Pool.open(io, tmp.dir, 12, budget);
    defer pool.deinit();
    const runs = pool.file(.runs);
    const statuses = pool.file(.statuses);
    const history = History.init(runs, statuses);

    const growth = [_]RunState{ .queued, .in_progress, .waiting, .requested, .pending, .{ .completed = .success } };
    for (0..Watch.max_source_history) |id| {
        try history.putRun(id, growth[id % growth.len]);
        try history.putStatus(&statusKey(id), .{ .id = id, .created_at = @intCast(id), .state = .success });
    }
    for (0..Watch.max_source_history) |id| {
        try std.testing.expectEqual(growth[id % growth.len], (try history.run(id)).?);
        try std.testing.expectEqual(Watch.Status{ .id = id, .created_at = @intCast(id), .state = .success }, (try history.status(&statusKey(id))).?);
    }
    const past_end = Watch.max_source_history;
    const replacement: Watch.Status = .{ .id = 42, .created_at = 100, .state = .failure };
    try std.testing.expectError(error.OutOfMemory, history.putRun(past_end, .pending));
    try std.testing.expectError(error.OutOfMemory, history.putStatus(&statusKey(past_end), replacement));
    try std.testing.expectEqual(null, try history.run(past_end));
    try std.testing.expectEqual(null, try history.status(&statusKey(past_end)));
    try history.putRun(0, .pending);
    try history.putStatus(&statusKey(0), replacement);
    try std.testing.expectEqual(@as(RunState, .pending), (try history.run(0)).?);
    try std.testing.expectEqual(replacement, (try history.status(&statusKey(0))).?);
    try std.testing.expectEqual(History.max_run_bytes, runs.length);
    try std.testing.expectEqual(History.max_status_bytes, statuses.length);
    try std.testing.expect(usage.load(.acquire) <= budget.limit);
}
