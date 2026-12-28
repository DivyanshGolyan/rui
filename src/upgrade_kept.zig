const std = @import("std");
const upgrade_status = @import("upgrade_status.zig");
const UpgradeJob = @import("UpgradeJob.zig");

const Self = @This();

build: ?[]const u8 = null,
line: @import("bounded.zig").Bounded(upgrade_status.max_line_bytes) = .{},
report: ?std.Io.Writer.Allocating = null,
latest_start: usize = 0,
guidance: bool = false,
leaves_host: bool = false,

pub fn keep(self: *Self, gpa: std.mem.Allocator, job: *const UpgradeJob, script: upgrade_status.Script) !void {
    self.guidance = self.guidance or job.hasWindowGuidance();
    self.leaves_host = job.leavesHost();
    self.forget(gpa);
    if (job.relaunchBuild()) |build| {
        self.build = try gpa.dupe(u8, build);
        var line: [upgrade_status.max_line_bytes]u8 = undefined;
        try self.line.set(upgrade_status.relaunchLine(job.status(), &line, script));
    }
    self.latest_start = self.receipt().len;
    if (job.reports()) {
        if (self.report == null) self.report = .init(gpa);
        try job.writeAfter(&self.report.?.writer);
    }
}

pub fn receipt(self: *const Self) []const u8 {
    return if (self.report) |report| report.writer.buffered() else "";
}

pub fn relaunchReceipts(self: *const Self) struct { previous: []const u8, fallback: []const u8 } {
    const bytes = self.receipt();
    return .{ .previous = bytes[0..self.latest_start], .fallback = bytes[self.latest_start..] };
}

pub fn forget(self: *Self, gpa: std.mem.Allocator) void {
    if (self.build) |build| gpa.free(build);
    self.build = null;
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.forget(gpa);
    if (self.report) |*report| report.deinit();
    self.report = null;
    self.latest_start = 0;
}

test "nothing kept reads as no build, no report and no guidance" {
    var kept: Self = .{};
    defer kept.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, kept.build);
    try std.testing.expectEqualStrings("", kept.receipt());
    try std.testing.expect(!kept.guidance);
    kept.build = try std.testing.allocator.dupe(u8, "/build");
    kept.forget(std.testing.allocator);
    try std.testing.expectEqual(null, kept.build);
}
