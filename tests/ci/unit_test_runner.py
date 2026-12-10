#!/usr/bin/env python3
import json
import math
from pathlib import Path
import sys


def timing_source(name, times):
    rows = "".join(
        "    .{ .name = " + json.dumps(test, ensure_ascii=False) + ", .seconds = " + repr(seconds) + " },\n"
        for test, seconds in sorted((times or {}).items()))
    return "\nconst " + name + " = [_]@import(\"unit_test_partition\").Timing{\n" + rows + "};\n"


def generate(source, times=None, mysql_times=None):
    needle = "builtin.test_functions"
    if needle not in source:
        raise ValueError("Zig's test runner changed: review unit root ownership")
    signature = "pub fn main(init: std.process.Init.Minimal) void {"
    if signature not in source:
        raise ValueError("Zig's test runner changed: review unit environment initialization")
    source = source.replace(signature,
                            "pub fn main(init: std.process.Init.Minimal) void {\n    unit_environ = init.environ;")
    source = record_reach(source)
    timings = timing_source("unit_test_times", times) + timing_source("mysql_test_times", mysql_times)
    return source.replace(needle, "unitTests()").rstrip() + timings + r'''

var unit_environ: std.process.Environ = undefined;
var unit_tests: ?[]const std.builtin.TestFn = null;
fn unitTests() []const std.builtin.TestFn {
    if (unit_tests) |tests| return tests;
    const partition = @import("unit_test_partition");
    const root = @import("unit_test_options").root;
    const all = builtin.test_functions;
    const selected = std.heap.page_allocator.alloc(std.builtin.TestFn, all.len) catch @panic("OOM");
    var count: usize = 0;
    for (all) |test_fn| {
        if (@backingInt(partition.owner(test_fn.name)) != root) continue;
        selected[count] = test_fn;
        count += 1;
    }
    {
        var environ = unit_environ.createMap(std.heap.page_allocator) catch @panic("OOM");
        defer environ.deinit();
        if (environ.get("RUI_UNIT_ONLY")) |prefixes| {
            var only_count: usize = 0;
            for (selected[0..count]) |test_fn| {
                var listed = std.mem.tokenizeScalar(u8, prefixes, ' ');
                while (listed.next()) |prefix| {
                    if (!std.mem.startsWith(u8, test_fn.name, prefix)) continue;
                    selected[only_count] = test_fn;
                    only_count += 1;
                    break;
                }
            }
            count = only_count;
        }
        if (environ.get("RUI_UNIT_NAMES")) |path| {
            // Each name is a little-endian u32 length and its bytes (tests/ci/unit_reach.py names_file).
            const listed = std.Io.Dir.cwd().readFileAlloc(runner_threaded_io, path, std.heap.page_allocator, .limited(64 * 1024 * 1024)) catch
                @panic("cannot read the RUI_UNIT_NAMES file");
            defer std.heap.page_allocator.free(listed);
            var named_count: usize = 0;
            for (selected[0..count]) |test_fn| {
                var rest: []const u8 = listed;
                while (rest.len != 0) {
                    if (rest.len < 4) @panic("truncated RUI_UNIT_NAMES file");
                    const length = std.mem.readInt(u32, rest[0..4], .little);
                    if (rest.len - 4 < length) @panic("truncated RUI_UNIT_NAMES file");
                    const name = rest[4..][0..length];
                    rest = rest[4 + length ..];
                    if (!std.mem.eql(u8, test_fn.name, name)) continue;
                    selected[named_count] = test_fn;
                    named_count += 1;
                    break;
                }
            }
            count = named_count;
        }
        if (environ.get("RUI_UNIT_EXCLUSIVE")) |_| {
            var exclusive_count: usize = 0;
            for (selected[0..count]) |test_fn| {
                if (!partition.exclusive(test_fn.name)) continue;
                selected[exclusive_count] = test_fn;
                exclusive_count += 1;
            }
            count = exclusive_count;
        }
        if (environ.get("RUI_UNIT_SHARD")) |text| {
            const shard = partition.Shard.parse(text) catch @panic("invalid RUI_UNIT_SHARD; expected i/K with 0 <= i < K");
            const names = std.heap.page_allocator.alloc([]const u8, count) catch @panic("OOM");
            defer std.heap.page_allocator.free(names);
            for (selected[0..count], names) |test_fn, *name| name.* = test_fn.name;
            const times: []const partition.Timing = if (mysql_test_times.len != 0 and environ.get("RUI_TEST_MYSQL_SOCKET") != null)
                &mysql_test_times
            else
                &unit_test_times;
            const owned_times = partition.ownedTimings(std.heap.page_allocator, times, root) catch @panic("OOM");
            defer std.heap.page_allocator.free(owned_times);
            const placement = partition.assign(std.heap.page_allocator, names, owned_times, shard.count) catch @panic("unit shard assignment failed");
            defer std.heap.page_allocator.free(placement);
            var shard_count: usize = 0;
            // Exclusive mutations, histories and Handler comparison finish before peers start.
            // Keep them in the same shard-zero process; the launcher observes the
            // first ordinary terminal marker to release the shared-engine gate.
            const ordered = std.heap.page_allocator.dupe(std.builtin.TestFn, selected[0..count]) catch @panic("OOM");
            defer std.heap.page_allocator.free(ordered);
            for ([_]bool{ true, false }) |first| {
                for (ordered, placement) |test_fn, owner| {
                    if (owner != shard.index) continue;
                    if (partition.exclusive(test_fn.name) != first) continue;
                    selected[shard_count] = test_fn;
                    shard_count += 1;
                }
            }
            count = shard_count;
        }
    }
    unit_tests = selected[0..count];
    return unit_tests.?;
}
'''


REACH_EDITS = (
    ("    if (builtin.fuzz) {\n        const cache_dir", "    if (builtin.fuzz and unit_reach_prefix.len == 0) {\n        const cache_dir"),
    ("    if (builtin.fuzz) {\n        // Preserve the calling test's allocator state",
     "    if (builtin.fuzz and unit_reach_prefix.len == 0) {\n        // Preserve the calling test's allocator state"),
    ('    if (builtin.fuzz) @panic("fuzz test requires server");',
     '    if (builtin.fuzz and unit_reach_prefix.len == 0) @panic("fuzz test requires server");'),
    ("        is_fuzz_test = false;\n        if (test_fn.func()) |_| {\n            ok_count += 1;",
     "        is_fuzz_test = false;\n        unitReachBegin();\n        if (test_fn.func()) |_| {\n            ok_count += 1;"),
    ("        fuzz_count += @intFromBool(is_fuzz_test);\n    }",
     "        unitReachEnd(test_fn.name);\n        fuzz_count += @intFromBool(is_fuzz_test);\n    }"),
)


def record_reach(source):
    for old, new in REACH_EDITS:
        if source.count(old) != 1:
            raise ValueError("Zig's test runner changed: review per-test reach recording")
        source = source.replace(old, new)
    return source + r"""
const unit_reach_prefix = @import("unit_test_options").reach_prefix;
const UnitReachSections = struct {
    extern const __start___sancov_cntrs: u8;
    extern const __stop___sancov_cntrs: u8;
};
var unit_reach_fd: c_int = -1;

fn unitReachCounters() []volatile u8 {
    @disableInstrumentation();
    const start = @intFromPtr(&UnitReachSections.__start___sancov_cntrs);
    const counters: [*]volatile u8 = @ptrFromInt(start);
    return counters[0 .. @intFromPtr(&UnitReachSections.__stop___sancov_cntrs) - start];
}

fn unitReachWrite(bytes: []const u8) void {
    @disableInstrumentation();
    var rest = bytes;
    while (rest.len != 0) {
        const written = std.c.write(unit_reach_fd, rest.ptr, rest.len);
        if (written <= 0) @panic("cannot write the test reach record");
        rest = rest[@intCast(written)..];
    }
}

fn unitReachU32(list: *std.ArrayList(u8), value: usize) void {
    @disableInstrumentation();
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, @intCast(value), .little);
    list.appendSlice(std.heap.page_allocator, &bytes) catch @panic("OOM");
}

fn unitReachBegin() void {
    @disableInstrumentation();
    if (comptime unit_reach_prefix.len == 0) return;
    if (unit_reach_fd < 0) {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}{d}.reach", .{ unit_reach_prefix, std.c.getpid() }, 0) catch @panic("test reach path too long");
        unit_reach_fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o644));
        if (unit_reach_fd < 0) @panic("cannot create the test reach record");
        var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = std.c.readlink("/proc/self/exe", &exe_buffer, exe_buffer.len);
        if (length <= 0) @panic("cannot read the test binary's path");
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(std.heap.page_allocator);
        unitReachU32(&header, @intCast(length));
        header.appendSlice(std.heap.page_allocator, exe_buffer[0..@intCast(length)]) catch @panic("OOM");
        unitReachWrite(header.items);
    }
    for (unitReachCounters()) |*counter| counter.* = 0;
}

fn unitReachEnd(name: []const u8) void {
    @disableInstrumentation();
    if (comptime unit_reach_prefix.len == 0) return;
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(std.heap.page_allocator);
    unitReachU32(&record, name.len);
    record.appendSlice(std.heap.page_allocator, name) catch @panic("OOM");
    // Appending runs counted std code, so the edges are listed before their count is written.
    var edges: std.ArrayList(u32) = .empty;
    defer edges.deinit(std.heap.page_allocator);
    for (unitReachCounters(), 0..) |counter, index| {
        if (counter != 0) edges.append(std.heap.page_allocator, @intCast(index)) catch @panic("OOM");
    }
    unitReachU32(&record, edges.items.len);
    for (edges.items) |edge| unitReachU32(&record, edge);
    unitReachWrite(record.items);
}
"""


def generate_filtered(source):
    needle = "builtin.test_functions"
    if needle not in source:
        raise ValueError("Zig's test runner changed: review filtered test runs")
    server_failure = """                    error.SkipZigTest => .skip,
                    else => s: {
"""
    if source.count(server_failure) != 1:
        raise ValueError("Zig's test runner changed: review filtered server failure diagnostics")
    source = source.replace(server_failure, server_failure +
                            '                        std.debug.print("FAIL ({t})\\n", .{err});\n')
    return source.replace(needle, "filteredTests()").rstrip() + r'''

fn filteredTests() []const std.builtin.TestFn {
    const all = builtin.test_functions;
    for (all) |test_fn| {
        // Named tests are `module.test.name` or `module.decltest.name`;
        // anonymous discovery tests are `module.test_N`.
        if (std.mem.indexOf(u8, test_fn.name, ".test.") != null or
            std.mem.indexOf(u8, test_fn.name, ".decltest.") != null) return all;
    }
    std.debug.print("error: -Dtest-filter matched no named test in this step. Check the name and that this " ++
        "step's root imports the test's file; for check, filter the one step (test or test-logic) that owns it.\n", .{});
    std.process.exit(1);
}
'''


def read_times(path):
    times = json.loads(Path(path).read_text())
    if not isinstance(times, dict) or any(not isinstance(name, str) or not isinstance(seconds, (int, float))
                                          or not math.isfinite(seconds) or seconds < 0
                                          for name, seconds in times.items()):
        raise ValueError("test times must map names to finite nonnegative seconds")
    return times


if __name__ == "__main__":
    arguments = sys.argv[1:]
    filtered = arguments[:1] == ["--filtered"]
    arguments = arguments[1:] if filtered else arguments
    source, output = map(Path, arguments[:2])
    if filtered:
        runner = generate_filtered(source.read_text())
    else:
        runner = generate(source.read_text(), *map(read_times, arguments[2:]))
    output.write_text(runner)
