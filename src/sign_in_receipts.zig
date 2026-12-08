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
