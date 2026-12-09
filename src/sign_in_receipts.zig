//! The sign-in screen's reports, kept until the person leaves: each finished attempt's receipt is staged into a
//! private scratch file, and leaving prints them all, then the current one. Runtime bookkeeping of written output
//! and its failures, not a person's choice.
const std = @import("std");
const vxfw = @import("vaxis").vxfw;
const host_launch = @import("host_launch.zig");

const Self = @This();

/// Where a settled attempt is shown: on the screen, into a departure writer, or straight to stderr.
pub const Presentation = union(enum) { screen: *vxfw.EventContext, departure: *std.Io.Writer, native_departure };
pub const max_receipt_bytes = @max(host_launch.max_report_bytes + 512, 4 * @import("host_settings.zig").max_path_bytes + 1024);
pub const max_deferred_bytes = 16 * max_receipt_bytes;

/// Why a receipt could not be kept: the scratch file was unavailable, or the report itself failed.
pub const Failure = union(enum) {
    unavailable: anyerror,
    internal: anyerror,
    pub fn cause(self: Failure) anyerror {
        return switch (self) {
            inline else => |cause_| cause_,
        };
    }
};

/// A test's cut: write only the first `after` bytes, then fail with `cause`.
pub const Fault = struct { after: usize, cause: anyerror };

const Kept = struct { file: std.Io.File, committed_end: u64 = 0, reported: u64 = 0, first_failure: ?anyerror = null };

kept: ?Kept = null,
/// Bytes of the current receipt already written on leaving.
reported_current: usize = 0,
retention_failure: ?Failure = null,
reporting_failure: ?anyerror = null,

/// Records why a receipt could not be kept and returns its cause.
pub fn retain(self: *Self, failure: Failure) anyerror {
    self.retention_failure = failure;
    return failure.cause();
}

/// Appends `receipt` (which ended with `failure`) to the scratch file, making the file on first use.
pub fn stage(self: *Self, init: ?std.process.Init, scratch: ?*const fn (std.process.Init) anyerror!std.Io.File, receipt: []const u8, failure: ?anyerror, fault: ?Fault) !void {
    const end = if (self.kept) |kept| kept.committed_end else 0;
    if (receipt.len > max_deferred_bytes - end) return self.retain(.{ .unavailable = error.SignInReceiptLimit });
    const init_ = init orelse return self.retain(.{ .internal = error.SignInReceiptUnavailable });
    if (self.kept == null) {
        const make = scratch orelse return self.retain(.{ .internal = error.SignInReceiptUnavailable });
        const file = make(init_) catch |err| return self.retain(.{ .unavailable = err });
        self.kept = .{ .file = file };
    }
    const kept = &self.kept.?;
    if (fault) |cut| {
        kept.file.writePositionalAll(init_.io, receipt[0..@min(cut.after, receipt.len)], end) catch |err| return self.retain(.{ .unavailable = err });
        return self.retain(.{ .unavailable = cut.cause });
    }
    kept.file.writePositionalAll(init_.io, receipt, end) catch |err| return self.retain(.{ .unavailable = err });
    kept.committed_end += receipt.len;
    if (kept.first_failure == null) kept.first_failure = failure;
    self.retention_failure = null;
}

/// Records the first failure to write a report and answers what the caller returns.
pub fn ioFailure(self: *Self, presentation: Presentation, cause: anyerror) anyerror {
    if (self.reporting_failure == null) self.reporting_failure = cause;
    return if (presentation == .native_departure) error.SignInReportingUnavailable else cause;
}

/// Writes every staged receipt not yet reported.
pub fn drain(self: *Self, init: ?std.process.Init, presentation: Presentation) !void {
    const kept = &(self.kept orelse return);
    drainKept(kept, init.?.io, presentation) catch |err| return self.ioFailure(presentation, err);
}

fn drainKept(kept: *Kept, io: std.Io, presentation: Presentation) !void {
    switch (presentation) {
        .native_departure => try @import("stderr.zig").writeReceiptFile(io, kept.file, kept.committed_end, &kept.reported),
        .departure => |writer| {
            var buffer: [4096]u8 = undefined;
            while (kept.reported < kept.committed_end) {
                const wanted: usize = @intCast(@min(buffer.len, kept.committed_end - kept.reported));
                const count = try kept.file.readPositional(io, &.{buffer[0..wanted]}, kept.reported);
                if (count == 0) return error.SignInReceiptReadFailed;
                var at: usize = 0;
                while (at < count) {
                    const written = try writer.write(buffer[at..count]);
                    if (written == 0) return error.WriteFailed;
                    kept.reported += written;
                    at += written;
                }
            }
        },
        .screen => unreachable,
    }
}

/// Writes the current receipt after the staged ones, closes the scratch file and forgets everything; answers the
/// first failure any receipt reported. An error means the writing itself failed.
pub fn finish(self: *Self, init: ?std.process.Init, presentation: Presentation, receipt: []const u8, current_failure: ?anyerror) !?anyerror {
    switch (presentation) {
        .native_departure => @import("stderr.zig").writeReceiptBytes(receipt, &self.reported_current) catch |err| return self.ioFailure(presentation, err),
        .departure => |output| while (self.reported_current < receipt.len) {
            const count = output.write(receipt[self.reported_current..]) catch |err| return self.ioFailure(presentation, err);
            if (count == 0) return self.ioFailure(presentation, error.WriteFailed);
            self.reported_current += count;
        },
        .screen => unreachable,
    }
    var failure: ?anyerror = current_failure;
    if (self.kept) |kept| if (kept.first_failure != null) {
        failure = kept.first_failure;
    };
    if (failure == null) if (self.retention_failure) |retained| {
        if (retained == .internal) failure = retained.cause();
    };
    self.reset(init);
    return failure;
}

/// Closes the scratch file and forgets every receipt and failure.
/// A scratch file exists only once `init` was given, so `init` is set whenever one must be closed.
pub fn reset(self: *Self, init: ?std.process.Init) void {
    if (self.kept) |kept| kept.file.close(init.?.io);
    self.* = .{};
}

/// A process whose HOME is a fresh directory, where `scratch` makes the receipts' unlinked file.
const TestHome = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    argv: [1][*:0]const u8 = .{"rui"},

    fn open(home: *TestHome) !std.process.Init {
        home.tmp = std.testing.tmpDir(.{});
        errdefer home.tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        home.env = .init(std.testing.allocator);
        errdefer home.env.deinit();
        try home.env.put("HOME", path[0..try home.tmp.dir.realPath(std.testing.io, &path)]);
        home.arena = .init(std.testing.allocator);
        return .{ .minimal = .{ .args = .{ .vector = &home.argv }, .environ = .empty }, .arena = &home.arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = &home.env, .preopens = .empty };
    }

    fn close(home: *TestHome) void {
        home.arena.deinit();
        home.env.deinit();
        home.tmp.cleanup();
    }

    fn scratch(init: std.process.Init) !std.Io.File {
        var directory = try std.Io.Dir.cwd().openDir(init.io, init.environ_map.get("HOME").?, .{});
        defer directory.close(init.io);
        const file = try directory.createFile(init.io, ".sign-in-receipts", .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        errdefer file.close(init.io);
        try directory.deleteFile(init.io, ".sign-in-receipts");
        return file;
    }

    fn unavailable(_: std.process.Init) !std.Io.File {
        return error.DiskQuota;
    }
};

test "a receipt is kept only whole and within the budget; a refused one keeps the earlier ones and names its cause" {
    const Want = union(enum) { kept, unavailable: anyerror, internal: anyerror };
    const Row = struct { process: bool = true, scratch: ?*const fn (std.process.Init) anyerror!std.Io.File = TestHome.scratch, earlier: bool = false, full: bool = false, fault: ?Fault = null, want: Want };
    const rows = [_]Row{
        .{ .want = .kept },
        .{ .earlier = true, .want = .kept },
        .{ .process = false, .want = .{ .internal = error.SignInReceiptUnavailable } },
        .{ .scratch = null, .want = .{ .internal = error.SignInReceiptUnavailable } },
        .{ .scratch = TestHome.unavailable, .want = .{ .unavailable = error.DiskQuota } },
        .{ .earlier = true, .full = true, .want = .{ .unavailable = error.SignInReceiptLimit } },
        .{ .earlier = true, .fault = .{ .after = 0, .cause = error.NoSpaceLeft }, .want = .{ .unavailable = error.NoSpaceLeft } },
        .{ .fault = .{ .after = 7, .cause = error.DiskQuota }, .want = .{ .unavailable = error.DiskQuota } },
    };
    for (rows) |row| {
        var home: TestHome = undefined;
        const init = try home.open();
        defer home.close();
        var receipts: Self = .{};
        defer receipts.reset(init);
        if (row.earlier) try receipts.stage(init, TestHome.scratch, "earlier\n", error.EarlierCause, null);
        const committed: u64 = if (receipts.kept) |kept| kept.committed_end else 0;
        if (row.full) receipts.kept.?.committed_end = max_deferred_bytes;
        const staged = receipts.stage(if (row.process) init else null, row.scratch, "current receipt\n", error.CurrentCause, row.fault);
        if (row.full) receipts.kept.?.committed_end = committed;
        switch (row.want) {
            .kept => {
                try staged;
                try std.testing.expectEqual(committed + "current receipt\n".len, receipts.kept.?.committed_end);
                try std.testing.expectEqual(@as(anyerror, if (row.earlier) error.EarlierCause else error.CurrentCause), receipts.kept.?.first_failure.?);
                try std.testing.expect(receipts.retention_failure == null);
            },
            .unavailable, .internal => |cause| {
                try std.testing.expectError(cause, staged);
                try std.testing.expectEqualStrings(@tagName(row.want), @tagName(receipts.retention_failure.?));
                try std.testing.expectEqual(cause, receipts.retention_failure.?.cause());
                if (receipts.kept) |kept| try std.testing.expectEqual(committed, kept.committed_end);
                try std.testing.expectEqual(row.earlier or row.fault != null, receipts.kept != null);
            },
        }
    }
}

test "leaving reports staged receipts, then the current one, and answers the first kept failure, else the current one, else an internal retention failure" {
    const Row = struct { staged: ?anyerror, current: ?anyerror, retention: ?Failure, want: ?anyerror };
    const rows = [_]Row{
        .{ .staged = null, .current = null, .retention = null, .want = null },
        .{ .staged = null, .current = error.Current, .retention = null, .want = error.Current },
        .{ .staged = error.Staged, .current = error.Current, .retention = null, .want = error.Staged },
        .{ .staged = null, .current = null, .retention = .{ .unavailable = error.DiskQuota }, .want = null },
        .{ .staged = null, .current = error.Current, .retention = .{ .unavailable = error.DiskQuota }, .want = error.Current },
        .{ .staged = null, .current = null, .retention = .{ .internal = error.Internal }, .want = error.Internal },
        .{ .staged = null, .current = error.Current, .retention = .{ .internal = error.Internal }, .want = error.Current },
        .{ .staged = error.Staged, .current = null, .retention = .{ .internal = error.Internal }, .want = error.Staged },
    };
    for (rows) |row| {
        var home: TestHome = undefined;
        const init = try home.open();
        defer home.close();
        var receipts: Self = .{};
        defer receipts.reset(init);
        try receipts.stage(init, TestHome.scratch, "staged\n", row.staged, null);
        if (row.retention) |failure| try std.testing.expectEqual(failure.cause(), receipts.retain(failure));
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        try receipts.drain(init, .{ .departure = &output.writer });
        try std.testing.expectEqual(row.want, try receipts.finish(init, .{ .departure = &output.writer }, "current\n", row.current));
        try std.testing.expectEqualStrings("staged\ncurrent\n", output.written());
        try std.testing.expect(receipts.kept == null and receipts.retention_failure == null);
    }
}

test "leaving reports only committed bytes, never the tail of a cut receipt that a shorter one overwrote" {
    var home: TestHome = undefined;
    const init = try home.open();
    defer home.close();
    var receipts: Self = .{};
    defer receipts.reset(init);
    try receipts.stage(init, TestHome.scratch, "first\n", null, null);
    try std.testing.expectError(error.NoSpaceLeft, receipts.stage(init, TestHome.scratch, "a long receipt cut by the disk\n", null, .{ .after = 30, .cause = error.NoSpaceLeft }));
    try receipts.stage(init, TestHome.scratch, "short\n", null, null);
    try std.testing.expect((try receipts.kept.?.file.stat(init.io)).size > receipts.kept.?.committed_end);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try receipts.drain(init, .{ .departure = &output.writer });
    try std.testing.expectEqualStrings("first\nshort\n", output.written());
}

test "leaving after a failed write resumes at the bytes the writer took, staged or current, and reports each byte once" {
    const Sink = struct {
        writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = accept } },
        bytes: [64]u8 = undefined,
        count: usize = 0,
        limit: usize,

        fn accept(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const sink: *@This() = @alignCast(@fieldParentPtr("writer", writer));
            std.debug.assert(data.len == 1 and splat == 1);
            if (sink.count == sink.limit) return error.WriteFailed;
            const count = @min(data[0].len, sink.limit - sink.count);
            @memcpy(sink.bytes[sink.count..][0..count], data[0][0..count]);
            sink.count += count;
            return count;
        }
    };
    const staged = "staged receipt\n";
    const current = "current receipt\n";
    for ([_]usize{ 7, staged.len + 7 }) |limit| {
        var home: TestHome = undefined;
        const init = try home.open();
        defer home.close();
        var receipts: Self = .{};
        defer receipts.reset(init);
        try receipts.stage(init, TestHome.scratch, staged, error.StagedCause, null);
        var sink: Sink = .{ .limit = limit };
        const presentation: Presentation = .{ .departure = &sink.writer };
        const first = if (receipts.drain(init, presentation)) receipts.finish(init, presentation, current, null) else |err| err;
        try std.testing.expectError(error.WriteFailed, first);
        try std.testing.expectEqual(error.WriteFailed, receipts.reporting_failure.?);
        try std.testing.expectEqual(@as(u64, @min(limit, staged.len)), receipts.kept.?.reported);
        try std.testing.expectEqual(limit -| staged.len, receipts.reported_current);
        sink.limit = sink.bytes.len;
        try receipts.drain(init, presentation);
        try std.testing.expectEqual(@as(?anyerror, error.StagedCause), try receipts.finish(init, presentation, current, null));
        try std.testing.expectEqualStrings(staged ++ current, sink.bytes[0..sink.count]);
    }
}

test "a write failure on leaving is kept by its first cause, and a native departure reports that it could not report" {
    for ([_]anyerror{ error.NoSpaceLeft, error.WriteFailed, error.AccessDenied, error.ReceiptReadFailed }) |cause| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var receipts: Self = .{};
        try std.testing.expectEqual(error.SignInReportingUnavailable, receipts.ioFailure(.native_departure, cause));
        try std.testing.expectEqual(error.Later, receipts.ioFailure(.{ .departure = &output.writer }, error.Later));
        try std.testing.expectEqual(cause, receipts.reporting_failure.?);
    }
    var receipts: Self = .{};
    try std.testing.expectEqual(error.SignInReceiptPartlyReported, receipts.retain(.{ .internal = error.SignInReceiptPartlyReported }));
    try std.testing.expectEqual(error.SignInReceiptPartlyReported, receipts.retention_failure.?.internal);
}

test "an unreadable staged receipt stays kept with its failure until reset closes the scratch file" {
    var home: TestHome = undefined;
    const init = try home.open();
    defer home.close();
    var receipts: Self = .{};
    try receipts.stage(init, TestHome.scratch, "kept\n", error.KeptCause, null);
    const fd = receipts.kept.?.file.handle;
    try receipts.kept.?.file.setLength(init.io, 0);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectError(error.SignInReceiptReadFailed, receipts.drain(init, .{ .departure = &output.writer }));
    try std.testing.expect(receipts.kept.?.reported == 0 and receipts.kept.?.first_failure.? == error.KeptCause);
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) >= 0);
    receipts.reset(init);
    try std.testing.expect(receipts.kept == null);
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) < 0);
}
