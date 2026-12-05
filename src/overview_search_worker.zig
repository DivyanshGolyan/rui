const std = @import("std");
const ClientTask = @import("ClientTask.zig");
const host = @import("overview_search_host.zig");
const search = @import("overview_search.zig");

const Self = @This();

io: std.Io,
store: []const u8,
file: std.Io.File,
task: ClientTask = .{},
work: search.Work = undefined,
answer: ?host.Answer = null,

pub const Completion = struct { work: search.Work, outcome: anyerror!host.Answer };

pub fn start(self: *Self, work: search.Work) !void {
    std.debug.assert(self.task.thread == null);
    self.work = work;
    self.answer = null;
    try self.task.start(self.io, self, run);
}

pub fn cancel(self: *Self) void {
    if (self.task.thread != null) self.task.cancel();
}

pub fn take(self: *Self) ?Completion {
    if (self.task.thread == null or !self.task.completed()) return null;
    return self.join();
}

pub fn join(self: *Self) Completion {
    const joined = self.task.joinRead();
    joined.outcome catch |err| return .{ .work = self.work, .outcome = err };
    return .{ .work = self.work, .outcome = self.answer orelse error.InvalidSessionSearch };
}

pub fn deinit(self: *Self) void {
    if (self.task.thread != null) {
        self.task.cancel();
        self.task.join() catch {};
    }
    self.file.close(self.io);
}

fn run(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.answer = try host.read(task.requests(), self.store, self.file, self.work);
}
