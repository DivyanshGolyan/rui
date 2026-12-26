const std = @import("std");

pub const Engine = enum { sqlite, mysql };
pub var engine: ?Engine = null;
pub threadlocal var rows: u64 = 0;
var active = false;
var sample: usize = 0;

pub fn Inventory(comptime sql: []const u8, comptime run: []const u8) type {
    return struct {
        comptime {
            @setEvalBranchQuota(100 * (sql.len + run.len) + 100_000);
            const marker = "rui-growth\x1f" ++ sql ++ "\x1c" ++ run ++ "\x1c";
            const bytes = marker[0..marker.len].*;
            @export(&bytes, .{ .name = std.fmt.comptimePrint("growth_{x}", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, sql), run)}) });
        }
    };
}

pub fn shipped(comptime sql: [:0]const u8) [:0]const u8 {
    if (@import("builtin").is_test) _ = Inventory(sql, sql);
    return sql;
}

pub fn running() bool {
    return active;
}

pub fn mysql() bool {
    return active and engine == .mysql;
}

pub fn measure(scenario: *const fn () anyerror!void) !void {
    sample += 1;
    active = true;
    defer active = false;
    try scenario();
}

pub fn record(comptime sql: []const u8, work: u64) void {
    const Peak = struct {
        const statement = sql;
        threadlocal var last: usize = 0;
        threadlocal var best: f64 = 0;
    };
    const rate = @as(f64, @floatFromInt(work)) / @as(f64, @floatFromInt(@max(rows, 1)));
    if (Peak.last == sample and rate <= Peak.best) return;
    Peak.last = sample;
    Peak.best = rate;
    emit(Peak.statement, work);
}

fn emit(sql: []const u8, work: u64) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sql, &digest, .{});
    std.debug.print("W {s} {d} {d}\n", .{ std.fmt.bytesToHex(digest[0..5].*, .lower), work, rows });
}
