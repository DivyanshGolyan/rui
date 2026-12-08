//! What finished Upgrades leave the overview: the installed build to relaunch into, the line the relaunched TUI
//! shows, the report to print on leaving, and whether this window owes the person guidance. Runtime bookkeeping
//! kept from the job before it is freed, not a person's choice.
const std = @import("std");
const upgrade_status = @import("upgrade_status.zig");
const UpgradeJob = @import("UpgradeJob.zig");

const Self = @This();

/// The installed build's folder, while a relaunch into it is still wanted.
build: ?[]const u8 = null,
line: @import("bounded.zig").Bounded(upgrade_status.max_line_bytes) = .{},
report: ?std.Io.Writer.Allocating = null,
/// Some Upgrade left guidance this window must show before it goes.
guidance: bool = false,

/// Keeps what a finished `job` leaves: its build and relaunch line when it installed one, its report when it
/// writes one, and whether it owes guidance. A later job replaces the build and adds to the report.
pub fn keep(self: *Self, gpa: std.mem.Allocator, job: *const UpgradeJob, script: upgrade_status.Script) !void {
    self.guidance = self.guidance or job.hasWindowGuidance();
    self.forget(gpa);
    if (job.relaunchBuild()) |build| {
        self.build = try gpa.dupe(u8, build);
        var line: [upgrade_status.max_line_bytes]u8 = undefined;
        try self.line.set(upgrade_status.relaunchLine(job.status(), &line, script));
    }
    if (job.reports()) {
        if (self.report == null) self.report = .init(gpa);
        try job.writeAfter(&self.report.?.writer);
    }
}

/// The report written so far, or empty.
pub fn receipt(self: *const Self) []const u8 {
    return if (self.report) |report| report.writer.buffered() else "";
}

/// Drops the build: no relaunch into it is wanted any more.
pub fn forget(self: *Self, gpa: std.mem.Allocator) void {
    if (self.build) |build| gpa.free(build);
    self.build = null;
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.forget(gpa);
    if (self.report) |*report| report.deinit();
    self.report = null;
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
