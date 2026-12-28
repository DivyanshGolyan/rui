const std = @import("std");
const upgrade = @import("upgrade.zig");
const installation_path = @import("installation_path.zig");
const caller_error = @import("caller_error.zig");
const ClientTask = @import("ClientTask.zig");
const upgrade_status = @import("upgrade_status.zig");
const upgrade_run = @import("upgrade_run.zig");
const lifecycle = @import("upgrade_lifecycle.zig");
const Self = @This();
const Archive = @import("ReleaseWatch.zig").Archive;

pub const Outcome = @import("session_upgrade.zig").Outcome;
const Operation = lifecycle.Operation;

init: std.process.Init = undefined,
store: []const u8 = "",
allocator: std.mem.Allocator = undefined,
task: ClientTask = .{},
phase: std.atomic.Value(upgrade.Phase) = .init(.checking),
gate: std.atomic.Value(enum(u8) { open, cancelled, committed }) = .init(.open),
life: lifecycle.Lifecycle = .{},
checked: ?upgrade.Check = null,
result: ?upgrade.Result = null,
cleanup: upgrade.CleanupReceipts = .{},
download: upgrade.Download = .{},
archive: ?*Archive = null,
failure: ?anyerror = null,
outcome: Outcome = .unchanged,

pub fn begin(self: *Self, init: std.process.Init, store: []const u8, archive: ?*Archive) !void {
    self.archive = archive;
    std.debug.assert(self.task.thread == null);
    self.init = init;
    self.store = store;
    self.allocator = init.gpa;
    try self.run(self.life.step(.begin), workers);
}

const Workers = std.EnumArray(Operation, ClientTask.Run);
const workers: Workers = .init(.{ .check = checkWork, .install = installWork });

fn run(self: *Self, effect: lifecycle.Effect, given: Workers) !void {
    switch (effect) {
        .none => {},
        .start => |operation| {
            if (operation == .install) self.phase.store(.preparing, .release);
            self.task.start(self.init.io, self, given.get(operation)) catch |err| {
                self.failure = err;
                try self.run(self.life.step(.start_failed), given);
                return err;
            };
        },
        .cancel_worker => self.task.cancel(),
        .finish => self.finish(),
        .abandon => {
            self.task.cancel();
            self.joinWorker();
            try self.run(self.life.step(.{ .joined = .{ .installs = false } }), given);
        },
    }
}

fn checkWork(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    self.checked = try upgrade.check(self.init, self.allocator, self.store, task.readContext().cancellation, &self.download);
}

fn takeArchive(self: *Self) ?upgrade.CachedArchive {
    const archive = self.archive orelse return null;
    const checked = &self.checked.?;
    if (upgrade_run.next(resumed(checked)) != .prepare) {
        archive.cancel();
        return null;
    }
    return archive.take(upgrade.versionOf(checked.candidate.version));
}

fn installWork(raw: *anyopaque, task: *ClientTask) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    const cached = self.takeArchive();
    defer if (cached) |file| file.deinit(self.allocator);
    self.result = try upgrade.install(self.init, self.allocator, &self.checked.?, task.readContext().cancellation, .{ .context = self, .report = progress }, &self.cleanup, &self.download, cached);
}

fn progress(raw: *anyopaque, phase: upgrade.Phase) void {
    const self: *Self = @ptrCast(@alignCast(raw));
    std.debug.assert(self.phase.load(.acquire) != .finished);
    if (phase == .publishing) {
        if (self.gate.cmpxchgStrong(.open, .committed, .acq_rel, .acquire) != null) {
            self.task.cancel();
            return;
        }
    }
    self.phase.store(phase, .release);
}

pub fn advance(self: *Self) !bool {
    return self.advanceWith(workers);
}

fn advanceWith(self: *Self, given: Workers) !bool {
    std.debug.assert(self.life.started());
    if (self.life.finished()) return true;
    if (!self.task.completed()) return false;
    self.joinWorker();
    const installs = self.failure == null and if (self.checked) |*checked| upgrade_run.next(resumed(checked)) != .end else false;
    self.run(self.life.step(.{ .joined = .{ .installs = installs } }), given) catch {};
    return self.life.finished();
}

fn joinWorker(self: *Self) void {
    self.task.join() catch |err| {
        self.failure = err;
    };
}

fn finish(self: *Self) void {
    if (self.archive) |archive| archive.cancel();
    std.debug.assert(self.task.thread == null);
    self.outcome = upgrade_run.outcome(self.facts());
    self.phase.store(.finished, .release);
}

pub fn cancel(self: *Self) void {
    if (self.life.finished()) return;
    if (self.gate.cmpxchgStrong(.open, .cancelled, .acq_rel, .acquire)) |gate| if (gate == .committed) return;
    if (self.archive) |archive| archive.cancel();
    self.run(self.life.step(.cancel), workers) catch unreachable;
}

pub fn settle(self: *Self) void {
    if (self.archive) |archive| archive.cancel();
    self.run(self.life.step(.settle), workers) catch unreachable;
}

pub fn reports(self: *const Self) bool {
    return self.report() != .none;
}

pub fn writeAfter(self: *const Self, writer: *std.Io.Writer) !void {
    switch (self.report()) {
        .none => {},
        .receipt => try self.writeReceipt(writer),
        .detailed => try self.writeReport(writer),
    }
}

fn report(self: *const Self) lifecycle.Report {
    return lifecycle.report(self.failure != null, self.cleanup.any(), self.outcome == .incompatible, self.result != null);
}

pub fn deinit(self: *Self) void {
    self.settle();
    if (self.result) |*result| result.deinit(self.allocator);
    if (self.checked) |*checked| checked.deinit(self.allocator);
    self.download.deinit(self.allocator);
    self.* = .{};
}

fn resumed(checked: *const upgrade.Check) upgrade_run.Facts {
    return checked.facts(.install, true);
}

fn facts(self: *const Self) upgrade_run.Facts {
    const is_install = self.life.operation() == .install;
    var value: upgrade_run.Facts = .{ .mode = .install, .resumed = is_install };
    if (is_install or self.task.thread == null) {
        if (self.checked) |*check| value = check.facts(.install, is_install);
    }
    if (self.task.thread == null) {
        if (self.result) |*result| {
            if (self.checked) |*check| {
                value = result.facts(check);
            } else {
                result.addFacts(&value);
            }
        }
        if (self.failure) |err| {
            const cause = upgrade.causeOf(err);
            if (self.checked == null) value.selection = .{ .failed = cause } else value.prepared = .{ .failed = cause };
        }
    }
    return value;
}

pub fn status(self: *const Self) upgrade_status.Run {
    return upgrade_run.run(self.facts(), self.life.cancelling, self.life.finished(), self.phase.load(.acquire));
}

fn ending(self: *const Self) upgrade_status.Ended {
    return upgrade_run.ending(self.facts(), self.life.cancelling);
}

fn writeReceipt(self: *const Self, writer: *std.Io.Writer) !void {
    std.debug.assert(!self.life.started() or self.life.finished());
    if (self.result) |*result| try upgrade.writeResult(writer, result);
    if (self.checked) |*checked| try installation_path.write(writer, &checked.path, checked.home);
    try self.cleanup.write(writer);
}

pub fn relaunchBuild(self: *const Self) ?[]const u8 {
    std.debug.assert(!self.life.started() or self.life.finished());
    const result = &(self.result orelse return null);
    const selected = result.installation.receipt().selected_after;
    if (upgrade_run.installed(self.facts())) return selected;
    const published = self.facts().published orelse return null;
    if (published != .ok) return null;
    const checked = self.checked orelse return null;
    return if (runsFrom(checked.running_executable, selected)) null else selected;
}

fn runsFrom(executable: []const u8, build: []const u8) bool {
    return executable.len > build.len and std.mem.startsWith(u8, executable, build) and executable[build.len] == '/';
}

pub fn hasWindowGuidance(self: *const Self) bool {
    return upgrade_run.windowGuidance(self.facts(), self.cleanup.any(), if (self.checked) |checked| checked.path.state == .selected else true);
}

pub fn leavesHost(self: *const Self) bool {
    const result = &(self.result orelse return false);
    return result.hosts.summary(result.store).leavesOwn();
}

fn writeReport(self: *const Self, writer: *std.Io.Writer) !void {
    std.debug.assert(!self.life.started() or self.life.finished());
    if (self.checked) |*checked| try upgrade.writeCheck(writer, checked);
    if (self.result) |*result| {
        try writer.writeAll("\n");
        try upgrade.writeResult(writer, result);
    }
    switch (self.closing()) {
        .none => {},
        .cancelled => try writer.writeAll("\nUpgrade cancelled; nothing changed.\n"),
        .failed => |failed| {
            try writer.print("\nUpgrade {s} failed: {s}\n", .{ @as([]const u8, switch (failed.operation) {
                .check => "check",
                .install => "installation",
            }), failureWords(failed.err) });
            try self.download.write(writer);
            if (failed.unreceipted) try writer.writeAll("No completed installation receipt; inspect the selected command and Host before retrying.\n");
        },
    }
    try self.cleanup.write(writer);
    if (self.outcome == .incompatible) try writer.writeAll("\nThis client cannot safely resume Host requests. Keep the draft and recovery handles; use the selected Rui in a new terminal. Do not resend indeterminate work.\n");
}

const Closing = union(enum) {
    none,
    cancelled,
    failed: struct { operation: Operation, err: anyerror, unreceipted: bool },
};

fn closing(self: *const Self) Closing {
    if (self.result == null and !upgrade_run.failedBeyondCancel(self.facts()) and std.meta.activeTag(self.ending()) == .cancelled) return .cancelled;
    const err = self.failure orelse return .none;
    const operation = self.life.operation();
    return .{ .failed = .{ .operation = operation, .err = err, .unreceipted = operation == .install and self.result == null } };
}

test "a finished run's report closes on a clean cancellation, else on its failure, and names a missing install receipt" {
    const Row = struct { operation: Operation, cancelling: bool = false, failure: ?anyerror = null, result: bool = false, want: Closing };
    for ([_]Row{
        .{ .operation = .check, .want = .none },
        .{ .operation = .install, .result = true, .want = .none },
        .{ .operation = .check, .cancelling = true, .want = .cancelled },
        .{ .operation = .install, .cancelling = true, .want = .cancelled },
        .{ .operation = .install, .cancelling = true, .failure = error.Cancelled, .want = .cancelled },
        .{ .operation = .install, .cancelling = true, .result = true, .want = .none },
        .{ .operation = .check, .cancelling = true, .failure = error.ReleaseDownloadFailed, .want = .{ .failed = .{ .operation = .check, .err = error.ReleaseDownloadFailed, .unreceipted = false } } },
        .{ .operation = .check, .failure = error.InvalidReleaseVersion, .want = .{ .failed = .{ .operation = .check, .err = error.InvalidReleaseVersion, .unreceipted = false } } },
        .{ .operation = .install, .failure = error.ReleaseChecksumMismatch, .want = .{ .failed = .{ .operation = .install, .err = error.ReleaseChecksumMismatch, .unreceipted = true } } },
        .{ .operation = .install, .failure = error.ReleaseChecksumMismatch, .result = true, .want = .{ .failed = .{ .operation = .install, .err = error.ReleaseChecksumMismatch, .unreceipted = false } } },
    }) |row| {
        const job: Self = .{ .life = .{ .stage = .{ .finished = row.operation }, .cancelling = row.cancelling }, .failure = row.failure, .result = if (row.result) test_result else null };
        try std.testing.expectEqualDeep(row.want, job.closing());
    }
}

fn failureWords(err: anyerror) []const u8 {
    return switch (caller_error.of(err)) {
        .upgrade_download_failed, .upgrade_release_invalid, .upgrade_preparation_failed, .upgrade_ineligible => |code| caller_error.facts(code).says,
        else => "Rui could not finish it. Check network access and disk space, then select Version in app settings again.",
    };
}

const test_result: upgrade.Result = .{
    .installation = .{ .installed = .{ .operation_build = "/synthetic/installed", .selected_after = "/synthetic/installed", .selected_version = .{ .schema = 60, .patch = 1 } } },
    .hosts = .{ .version = .{ .schema = 1, .patch = 2 }, .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "/synthetic/store", .state = .{ .outcome = .cancelled } }}) },
    .store = "/synthetic/store",
};

test "joined installation cancellation retains the actual publication receipt" {
    var job: Self = .{ .life = .{ .stage = .{ .running = .install }, .cancelling = true }, .result = test_result };
    endForTest(&job);
    try std.testing.expectEqual(Outcome.compatible, job.outcome);
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try job.writeReport(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Upgraded to Rui 0.60.1. Complete build: /synthetic/installed") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Installation was not rolled back") != null);
    var receipt_bytes: [4096]u8 = undefined;
    var receipt = std.Io.Writer.fixed(&receipt_bytes);
    try job.writeReceipt(&receipt);
    try std.testing.expect(std.mem.indexOf(u8, receipt.buffered(), "Upgraded to Rui 0.60.1. Complete build: /synthetic/installed") != null);
    try std.testing.expect(std.mem.indexOf(u8, receipt.buffered(), "Installation was not rolled back") != null);
    job.result = null;
}

test "a failed run says why in plain words, not an error name" {
    const cases = [_]struct { Operation, anyerror, []const u8 }{
        .{ .check, error.ReleaseDownloadFailed, "Upgrade check failed: Rui could not download release information or the archive from GitHub." },
        .{ .check, error.InvalidReleaseVersion, "Upgrade check failed: Published stable release tag or platform checksums could not be validated." },
        .{ .install, error.ReleaseChecksumMismatch, "Upgrade installation failed: Release preparation or validation failed." },
        .{ .check, error.ConnectionRefused, "Upgrade check failed: Rui could not finish it." },
    };
    for (cases) |case| {
        const job: Self = .{ .life = .{ .stage = .{ .finished = case[0] } }, .failure = case[1] };
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try job.writeReport(&writer);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), case[2]) != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), @errorName(case[1])) == null);
    }
}

test "a failed download report retains curl's last stderr line" {
    const allocator = std.testing.allocator;
    var job: Self = .{ .allocator = allocator, .life = .{ .stage = .{ .finished = .check } }, .failure = error.ReleaseDownloadFailed };
    defer job.deinit();
    job.download.stderr = try allocator.dupe(u8, "earlier diagnostic\ncurl: (22) The requested URL returned error: 403\n");
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try job.writeReport(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "curl: (22) The requested URL returned error: 403\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "earlier diagnostic") == null);
}

test "cleanup report retains copied paths and the worker error" {
    var job: Self = .{ .life = .{ .stage = .{ .finished = .install } }, .failure = error.ReleaseChecksumMismatch };
    var source = "/synthetic/retained-stage".*;
    const reporter = job.cleanup.reporter(.preparation);
    reporter.report(reporter.context, .{ .primary = error.ReleaseChecksumMismatch, .secondary = error.AccessDenied, .retained_path = &source });
    @memset(&source, 'x');
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try job.writeReport(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "ReleaseChecksumMismatch") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "AccessDenied") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "$'/synthetic/retained-stage'") != null);
}

test "settle requests cancellation and joins before returning the failure" {
    const Gate = struct {
        entered: std.Io.Event = .unset,
        released: std.Io.Event = .unset,
        fn run(raw: *anyopaque, task: *ClientTask) !void {
            const gate: *@This() = @ptrCast(@alignCast(raw));
            gate.entered.set(task.io);
            gate.released.waitUncancelable(task.io);
            return error.Cancelled;
        }
    };
    var gate: Gate = .{};
    var job: Self = .{ .life = .{ .stage = .{ .running = .check } } };
    try job.task.start(std.testing.io, &gate, Gate.run);
    defer {
        gate.released.set(std.testing.io);
        job.task.join() catch {};
    }
    gate.entered.waitUncancelable(std.testing.io);
    job.cancel();
    try std.testing.expect(job.life.cancelling);
    try std.testing.expect(job.task.thread != null);
    gate.released.set(std.testing.io);
    job.settle();
    try std.testing.expect(job.life.finished() and job.task.thread == null);
    try std.testing.expectEqual(error.Cancelled, job.failure.?);
    job.deinit();
}

test "archive prefetch cancellation releases an install worker awaiting its download" {
    const Worker = struct {
        const test_poll = @import("test_poll");
        fn download(raw: *anyopaque, task: *ClientTask) !void {
            const stopped: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw));
            try test_poll.waitUntil(task.io, test_poll.after(task.io, .fromSeconds(10)), &task.cancellation.stopped, test_poll.isSet);
            stopped.store(true, .release);
            return error.Cancelled;
        }
        fn install(raw: *anyopaque, task: *ClientTask) !void {
            const context: *Context = @ptrCast(@alignCast(raw));
            context.entered.set(task.io);
            if (context.job.takeArchive() != null) return error.UnexpectedArchive;
            return error.Cancelled;
        }
        const Context = struct { job: *Self, entered: std.Io.Event = .unset };
    };
    const io = std.testing.io;
    var stopped: std.atomic.Value(bool) = .init(false);
    var archive: Archive = .{ .offer = upgrade.versionOf(news_check.candidate.version) };
    try archive.task.start(io, &stopped, Worker.download);
    defer {
        archive.cancel();
        archive.task.join() catch {};
    }
    var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .archive = &archive, .checked = news_check };
    var context: Worker.Context = .{ .job = &job };
    try job.task.start(io, &context, Worker.install);
    defer {
        job.checked = null;
        job.deinit();
    }
    context.entered.waitUncancelable(io);
    job.cancel();
    while (!try job.advance()) std.Thread.yield() catch {};
    try std.testing.expect(stopped.load(.acquire));
    try std.testing.expectEqual(upgrade_status.Ended.cancelled, job.ending());
}

test "Esc and publication race on one gate: whichever comes first holds" {
    {
        var job: Self = .{ .life = .{ .stage = .{ .running = .install } } };
        progress(&job, .preparing);
        progress(&job, .publishing);
        job.cancel();
        try std.testing.expect(!job.life.cancelling);
        try std.testing.expect(!job.task.cancellation.stopped.load(.acquire));
        try std.testing.expectEqual(upgrade.Phase.publishing, job.phase.load(.acquire));
    }
    {
        var job: Self = .{ .life = .{ .stage = .{ .running = .install } } };
        progress(&job, .preparing);
        job.cancel();
        try std.testing.expect(job.life.cancelling);
        progress(&job, .publishing);
        try std.testing.expect(job.task.cancellation.stopped.load(.acquire));
        try std.testing.expectEqual(upgrade.Phase.preparing, job.phase.load(.acquire));
    }
    {
        var job: Self = .{ .life = .{ .stage = .{ .running = .install } } };
        progress(&job, .publishing);
        job.settle();
        try std.testing.expect(job.life.cancelling and job.life.finished());
        try std.testing.expect(job.task.cancellation.stopped.load(.acquire));
    }
}

test "a cancel before the worker starts ends the run cancelled without checking" {
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    var job: Self = .{};
    job.cancel();
    try std.testing.expect(job.life.cancelling);
    try job.begin(init, "/store", null);
    try std.testing.expect(try job.advance());
    try std.testing.expect(job.task.thread == null and job.checked == null and job.result == null);
    try std.testing.expectEqual(upgrade_status.Ended.cancelled, job.ending());
    job.deinit();
}

test "a successful receipt keeps the check's PATH advice: a shadowed or missing install says how to fix it" {
    for ([_]@FieldType(@FieldType(upgrade.Check, "path"), "state"){ .shadowed, .missing, .selected }) |state| {
        var checked = news_check;
        checked.path = .{ .state = state, .other = if (state == .selected) null else "/usr/bin/rui" };
        const job: Self = .{ .life = .{ .stage = .{ .finished = .install } }, .checked = checked, .result = test_result };
        var bytes: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        try job.writeReceipt(&writer);
        const out = writer.buffered();
        try std.testing.expect(std.mem.indexOf(u8, out, "Installation unchanged") != null or std.mem.indexOf(u8, out, "Upgraded to Rui") != null);
        const advice = std.mem.indexOf(u8, out, "/usr/bin/rui") != null;
        try std.testing.expectEqual(state != .selected, advice);
    }
}

test "a job cancelled before its worker starts is marked finished at begin" {
    var init: std.process.Init = undefined;
    init.io = std.testing.io;
    init.gpa = std.testing.allocator;
    var job: Self = .{};
    job.cancel();
    try job.begin(init, "/store", null);
    try std.testing.expect(job.life.finished());
    try std.testing.expect(job.task.thread == null);
    try std.testing.expect(try job.advance());
    job.deinit();
}

test "failed check finishes without installation" {
    const Worker = struct {
        fn run(_: *anyopaque, _: *ClientTask) !void {
            return error.ReleaseChecksumMismatch;
        }
    };
    var job: Self = .{ .life = .{ .stage = .{ .running = .check } } };
    try job.task.start(std.testing.io, &job, Worker.run);
    while (!try job.advance()) std.Thread.yield() catch {};
    try std.testing.expect(job.life.operation() == .check);
    try std.testing.expectEqual(error.ReleaseChecksumMismatch, job.failure.?);
    try std.testing.expectEqual(Outcome.unchanged, job.outcome);
    job.deinit();
}

test "completed check starts install automatically only when eligible and not cancelled" {
    const check: upgrade.Check = .{
        .candidate = .{ .version = .{ .schema = 99, .patch = 1 }, .tag = "v0.99.1", .archive_name = "fixture", .archive_url = "fixture", .checksum_url = "fixture", .sha256 = @splat(0) },
        .selected = .{ .released = .{ .build = "/synthetic/build", .version = .{ .schema = 99, .patch = 0 } } },
        .hosts = .{},
        .home = "/synthetic/home",
        .store = "/synthetic/store",
        .running_executable = "/synthetic/rui",
    };
    const Worker = struct {
        fn checks(_: *anyopaque, _: *ClientTask) !void {}
        fn installs(raw: *anyopaque, _: *ClientTask) !void {
            const job: *Self = @ptrCast(@alignCast(raw));
            job.result = test_result;
        }
        const given: Workers = .init(.{ .check = checks, .install = installs });
    };
    for (0..3) |case| {
        var init: std.process.Init = undefined;
        init.io = std.testing.io;
        var job: Self = .{ .init = init, .life = .{ .stage = .{ .running = .check } }, .checked = check };
        if (case == 1) job.checked.?.selected = .absent;
        try job.task.start(init.io, &job, Worker.checks);
        while (!job.task.completed()) std.Thread.yield() catch {};
        if (case == 2) job.cancel();
        const finished = try job.advanceWith(Worker.given);
        if (case == 0) {
            try std.testing.expect(!finished and job.life.operation() == .install);
            while (!try job.advanceWith(Worker.given)) std.Thread.yield() catch {};
            try std.testing.expect(job.result != null);
            try std.testing.expectEqual(Outcome.compatible, job.outcome);
        } else {
            try std.testing.expect(finished and job.life.operation() == .check);
            try std.testing.expect(job.result == null);
        }
        job.checked = null;
        job.result = null;
        job.deinit();
    }
}

const news_check: upgrade.Check = .{
    .candidate = .{ .version = .{ .schema = 60, .patch = 1 }, .tag = "v0.60.1", .archive_name = "fixture", .archive_url = "fixture", .checksum_url = "fixture", .sha256 = @splat(0) },
    .selected = .{ .released = .{ .build = "/synthetic/build", .version = .{ .schema = 59, .patch = 7 } } },
    .hosts = .{},
    .home = "/synthetic/home",
    .store = "/synthetic/store",
    .running_executable = "/synthetic/rui",
};

test "the run's status: checking, the release found, each restart step, then how it ended" {
    var job: Self = .{ .life = .{ .stage = .{ .running = .check } }, .checked = news_check };
    try std.testing.expectEqual(upgrade_status.Run.checking, job.status());
    job.life.stage = .{ .running = .install };
    job.phase.store(.preparing, .release);
    const found: upgrade_status.Found = .{ .host = .none };
    try std.testing.expectEqualDeep(upgrade_status.Run{ .installing = .{ .found = found } }, job.status());
    job.checked.?.hosts = .{ .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "/s", .state = .{ .outcome = .{ .unsupported = .of(.incompatible) } } }}) };
    try std.testing.expectEqual(upgrade_status.Host{ .running = 1 }, job.status().installing.found.host);
    job.checked.?.hosts = .{};
    for ([_]struct { upgrade.Phase, upgrade_status.Step }{
        .{ .publishing, .publishing }, .{ .stopping, .restarting }, .{ .awaiting_retirement, .restarting }, .{ .starting, .restarting }, .{ .verifying, .restarting },
    }) |case| {
        job.phase.store(case[0], .release);
        try std.testing.expectEqualDeep(upgrade_status.Run{ .installing = .{ .found = found, .step = case[1] } }, job.status());
    }
    job.result = .{ .installation = .{ .installed = .{ .operation_build = "/b", .selected_after = "/b", .selected_version = .{ .schema = 60, .patch = 1 } } }, .hosts = .{ .version = .{ .schema = 1, .patch = 2 }, .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "/s", .state = .{ .outcome = .{ .ready = .{ .instance = @splat(0), .pid = 1, .settings_matched = true } } } }}) }, .store = "/s" };
    endForTest(&job);
    try std.testing.expectEqualDeep(upgrade_status.Run{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 60, .patch = 1 }, .restarted = true } }, .outcome = .compatible } }, job.status());
    job.result = null;
    job.checked = null;
}

test "a stop asked for shows until the run ends, before the worker starts and while it prepares, and not once it published" {
    var waiting: Self = .{};
    try std.testing.expectEqual(upgrade_status.Run.checking, waiting.status());
    waiting.cancel();
    try std.testing.expectEqual(upgrade_status.Run.cancelling, waiting.status());
    var preparing: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    progress(&preparing, .preparing);
    preparing.cancel();
    try std.testing.expectEqual(upgrade_status.Run.cancelling, preparing.status());
    preparing.checked = null;
    var published: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    progress(&published, .publishing);
    published.cancel();
    try std.testing.expectEqual(upgrade_status.Step.publishing, published.status().installing.step);
    published.checked = null;
}

test "a selected release still shows unresolved sources when discovery verified no Hosts" {
    var entries = [_]@import("host_restart_report.zig").Entry{
        .{ .socket = "/unknown.sock", .state = .{ .failed = .of(.discovery, error.AccessDenied) } },
    };
    var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    job.checked.?.selected.released.version = job.checked.?.candidate.version;
    job.checked.?.hosts = .{ .entries = &entries };
    var buffer: [upgrade_status.max_line_bytes]u8 = undefined;
    const text = upgrade_status.line(job.status(), &buffer, .unicode).text;
    try std.testing.expect(std.mem.indexOf(u8, text, "0 verified, 1 unresolved source") != null);
}

test "a selected release still shows the census while its Hosts are checked for restart" {
    var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    job.checked.?.selected = .{ .released = .{ .build = "/synthetic/build", .version = .{ .schema = 60, .patch = 1 } } };
    job.checked.?.hosts = .{ .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "/s", .state = .{ .outcome = .not_needed } }}) };
    job.phase.store(.stopping, .release);
    try std.testing.expectEqualDeep(upgrade_status.Run{ .installing = .{ .found = .{ .host = .{ .running = 1 } }, .step = .restarting } }, job.status());
    job.checked = null;
}

test "a newer build already selected installs quietly: no older release found, then superseded" {
    var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    job.checked.?.selected.released.version = .{ .schema = 60, .patch = 2 };
    job.phase.store(.publishing, .release);
    try std.testing.expectEqual(upgrade_status.Run.checking, job.status());
    job.result = .{ .installation = .{ .unchanged = .{ .operation_build = "/b", .selected_after = "/b", .selected_version = .{ .schema = 60, .patch = 2 } } }, .hosts = .{ .version = .{ .schema = 60, .patch = 2 }, .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "", .state = .{ .outcome = .superseded } }}) }, .store = "" };
    endForTest(&job);
    try std.testing.expectEqualDeep(upgrade_status.Run{ .ended = .{ .how = .{ .superseded = .{ .schema = 60, .patch = 2 } }, .outcome = .compatible } }, job.status());
    job.result = null;
    job.checked = null;
}

test "the selected build already current installs quietly: no found release, then up to date" {
    var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check };
    job.checked.?.selected.released.version = .{ .schema = 60, .patch = 1 };
    job.phase.store(.publishing, .release);
    try std.testing.expectEqual(upgrade_status.Run.checking, job.status());
    job.result = .{ .installation = .{ .unchanged = .{ .operation_build = "/b", .selected_after = "/b", .selected_version = .{ .schema = 60, .patch = 1 } } }, .hosts = .{ .version = .{ .schema = 1, .patch = 2 }, .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "", .state = .{ .outcome = .not_needed } }}) }, .store = "" };
    endForTest(&job);
    try std.testing.expectEqualDeep(upgrade_status.Run{ .ended = .{ .how = .{ .up_to_date = .{ .schema = 60, .patch = 1 } }, .outcome = .compatible } }, job.status());
    job.result = null;
    job.checked = null;
}

test "relaunch uses only an installed receipt selection and keeps every guidance category" {
    const Installation = @import("Installation.zig");
    const receipt: Installation.Receipt = .{ .operation_build = "/downloaded/target", .selected_after = "/published/selection", .selected_version = .{ .schema = 60, .patch = 1 } };
    for ([_]bool{ false, true }) |installed| {
        var job: Self = .{ .life = .{ .stage = .{ .finished = .install } }, .result = .{ .installation = if (installed) .{ .installed = receipt } else .{ .unchanged = receipt }, .hosts = .{ .version = .{ .schema = 1, .patch = 2 }, .entries = @constCast(&[_]@import("host_restart_report.zig").Entry{.{ .socket = "", .store = "/store", .state = .{ .outcome = .not_needed } }}) }, .store = "/store" } };
        if (installed) try std.testing.expectEqualStrings("/published/selection", job.relaunchBuild().?) else try std.testing.expect(job.relaunchBuild() == null);
        try std.testing.expect(!job.hasWindowGuidance());
        job.failure = error.ConnectionRefused;
        try std.testing.expect(job.hasWindowGuidance());
        job.failure = null;
        inline for (std.enums.values(upgrade.CleanupReceipts.Phase)) |phase| {
            job.cleanup = .{};
            const reporter = job.cleanup.reporter(phase);
            reporter.report(reporter.context, .{ .primary = null, .secondary = error.AccessDenied, .retained_path = "/retained" });
            try std.testing.expect(job.hasWindowGuidance());
        }
        job.cleanup = .{};
        var checked: upgrade.Check = news_check;
        inline for (.{ .selected, .shadowed, .missing, .unavailable }) |state| {
            checked.path = .{ .state = state };
            job.checked = checked;
            try std.testing.expectEqual(state != .selected, job.hasWindowGuidance());
        }
    }
}

test "window guidance ignores only other Store warnings after selected Host readiness, and only its own Host holds the window" {
    const Installation = @import("Installation.zig");
    const host_report = @import("host_restart_report.zig");
    const HostLifecycle = @import("HostLifecycle.zig");
    const receipt: Installation.Receipt = .{ .operation_build = "/prepared", .selected_after = "/selected", .selected_version = .{ .schema = 60, .patch = 1 } };
    const selected_rows = [_]struct { outcome: HostLifecycle.ActivationOutcome, ready: bool = false, guidance: bool = false }{
        .{ .outcome = .{ .ready = .{ .instance = @splat(1), .pid = 1, .settings_matched = true } }, .ready = true },
        .{ .outcome = .{ .already_ready = .{ .instance = @splat(1), .pid = 1, .settings_matched = false } }, .ready = true },
        .{ .outcome = .{ .client_incompatible = 1 }, .ready = true },
        .{ .outcome = .not_needed },
        .{ .outcome = .superseded },
        .{ .outcome = .{ .unsupported = .of(.application_owned) }, .guidance = true },
        .{ .outcome = .{ .failed = .starting }, .guidance = true },
    };
    const warnings = [_]struct { entry: ?host_report.Entry = null, failure: ?anyerror = null, scope: enum { none, other, local_or_unknown } }{
        .{ .scope = .none },
        .{ .entry = .{ .store = "/other", .state = .{ .outcome = .{ .unsupported = .of(.application_owned) } } }, .scope = .other },
        .{ .entry = .{ .store = "/other", .state = .{ .outcome = .{ .failed = .starting } } }, .scope = .other },
        .{ .entry = .{ .directory = "/other", .socket = "/other.sock", .pid = 2, .state = .{ .failed = .of(.discovery, error.ConnectionRefused) } }, .scope = .other },
        .{ .entry = .{ .store = "/store", .state = .{ .outcome = .{ .unsupported = .of(.application_owned) } } }, .scope = .local_or_unknown },
        .{ .entry = .{ .socket = "/unknown.sock", .state = .{ .failed = .of(.observation, error.AccessDenied) } }, .scope = .local_or_unknown },
        .{ .entry = .{ .directory = "store", .pid = 2, .state = .{ .failed = .of(.discovery, error.HostServeStoreRelative) } }, .scope = .local_or_unknown },
        .{ .entry = .{ .directory = "/unresolved", .pid = 2, .state = .{ .failed = .of(.discovery, error.AccessDenied) } }, .scope = .local_or_unknown },
        .{ .failure = error.HostRestartFailed, .scope = .local_or_unknown },
        .{ .failure = error.Cancelled, .scope = .local_or_unknown },
    };
    for (selected_rows) |row| for (warnings) |warning| for ([_]bool{ false, true }) |installed| {
        var entries = [_]host_report.Entry{
            .{ .store = "/store", .state = .{ .outcome = row.outcome } },
            warning.entry orelse .{ .state = .{ .outcome = .not_needed } },
        };
        const result: upgrade.Result = .{
            .installation = if (installed) .{ .installed = receipt } else .{ .unchanged = receipt },
            .hosts = .{ .entries = entries[0..if (warning.entry == null) 1 else 2], .failure = warning.failure },
            .store = "/store",
        };
        const job: Self = .{ .life = .{ .stage = .{ .finished = .check } }, .result = result };
        try std.testing.expectEqual(row.guidance or warning.scope != .none, upgrade.hasGuidance(&result));
        const expect_guidance = row.guidance or switch (warning.scope) {
            .none => false,
            .other => !row.ready,
            .local_or_unknown => true,
        };
        try std.testing.expectEqual(expect_guidance, job.hasWindowGuidance());
        try std.testing.expectEqual(row.guidance, job.leavesHost());
    };
}

test "a failed release check never offers a relaunch" {
    const job: Self = .{ .life = .{ .stage = .{ .finished = .check } }, .failure = error.ReleaseDownloadFailed };
    try std.testing.expect(job.relaunchBuild() == null);
    try std.testing.expect(!job.hasWindowGuidance());
    try std.testing.expectEqualDeep(upgrade_status.Ended{ .failed = .download }, job.ending());
}

test "an earlier failed run keeps its diagnostic without holding a later clean relaunch" {
    const gpa = std.testing.allocator;
    for ([_]Operation{ .check, .install }) |operation| for ([_]bool{ false, true }) |cleanup| for ([_]bool{ false, true }) |prior| {
        var kept: @import("upgrade_kept.zig") = .{ .guidance = prior };
        defer kept.deinit(gpa);
        var checked = news_check;
        checked.path.state = .selected;
        var failed: Self = .{
            .life = .{ .stage = .{ .finished = operation } },
            .checked = if (operation == .install) checked else null,
            .failure = error.ReleaseDownloadFailed,
        };
        if (cleanup) {
            const reporter = failed.cleanup.reporter(.preparation);
            reporter.report(reporter.context, .{ .primary = null, .secondary = error.AccessDenied, .retained_path = "/retained" });
        }
        try std.testing.expectEqual(operation == .install or cleanup, failed.hasWindowGuidance());
        try kept.keep(gpa, &failed, .unicode);
        try std.testing.expect(std.mem.indexOf(u8, kept.receipt(), if (operation == .check) "Upgrade check failed" else "Upgrade installation failed") != null);

        var retry: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = checked, .result = test_result };
        retry.result.?.hosts = .{};
        endForTest(&retry);
        try kept.keep(gpa, &retry, .unicode);
        try std.testing.expectEqualStrings("/synthetic/installed", kept.build.?);
        try std.testing.expectEqual(operation == .install or cleanup or prior, kept.guidance);
        try std.testing.expect(!kept.leaves_host);
    };
}

test "#1792 Esc while preparing ends cancelled without failure guidance" {
    const job: Self = .{ .life = .{ .stage = .{ .finished = .install }, .cancelling = true }, .failure = error.Cancelled };
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try job.writeReport(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Upgrade cancelled; nothing changed.") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "failed") == null);
    try std.testing.expect(!job.hasWindowGuidance());
    const raced: Self = .{ .life = .{ .stage = .{ .finished = .install }, .cancelling = true }, .failure = error.ReleaseChecksumMismatch };
    writer = std.Io.Writer.fixed(&buffer);
    try raced.writeReport(&writer);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "Upgrade installation failed:") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "nothing changed") == null);
    try std.testing.expect(raced.hasWindowGuidance());
}

test "the Upgrade ending uses every Host result not the selected Store supersession" {
    var entries = [_]@import("host_restart_report.zig").Entry{
        .{ .socket = "", .store = "/selected", .state = .{ .outcome = .superseded } },
        .{ .socket = "", .store = "/other", .state = .{ .outcome = .{ .ready = .{ .instance = @splat(1), .pid = 42, .settings_matched = true } } } },
    };
    const job: Self = .{ .life = .{ .stage = .{ .finished = .check } }, .checked = news_check, .result = .{
        .installation = .{ .installed = .{ .operation_build = "/build", .selected_after = "/build", .selected_version = .{ .schema = 60, .patch = 1 } } },
        .hosts = .{ .entries = &entries, .version = .{ .schema = 60, .patch = 1 } },
        .store = "/selected",
    } };
    try std.testing.expectEqualDeep(upgrade_status.Ended{ .upgraded = .{ .version = .{ .schema = 60, .patch = 1 }, .restarted = true } }, job.ending());
}

test "Upgrade publication version survives cancellation and restart discovery or transport failure" {
    for ([_]anyerror{ error.Cancelled, error.HostRestartFailed, error.AccessDenied }) |failure| {
        var job: Self = .{ .life = .{ .stage = .{ .running = .install } }, .checked = news_check, .result = .{
            .installation = .{ .installed = .{ .operation_build = "/operation", .selected_after = "/pinned/target", .selected_version = .{ .schema = 61, .patch = 2 } } },
            .hosts = .{ .failure = failure },
            .store = "/store",
        } };
        endForTest(&job);
        const ended = job.status().ended.how;
        try std.testing.expectEqualDeep(upgrade_status.Version{ .schema = 61, .patch = 2 }, if (failure == error.Cancelled) ended.upgraded.version else ended.incompatible);
        try std.testing.expect(job.hasWindowGuidance());
    }
}

test "SH-76 Upgrade job adapts joined errors and receipts through the shared owner" {
    const cases = [_]struct { anyerror, upgrade_run.Cause }{
        .{ error.Cancelled, .cancelled },
        .{ error.ReleaseDownloadFailed, .download },
        .{ error.InvalidReleaseVersion, .release },
        .{ error.ReleaseChecksumMismatch, .preparation },
        .{ error.AccessDenied, .other },
    };
    for (cases) |row| for ([_]bool{ false, true }) |has_check| {
        const job: Self = .{ .life = .{ .stage = .{ .finished = .install } }, .checked = if (has_check) news_check else null, .failure = row[0] };
        const value = job.facts();
        try std.testing.expectEqual(row[1], if (has_check) value.prepared.?.failed else value.selection.?.failed);
    };
    for ([_]bool{ false, true }) |changed| for ([_]bool{ false, true }) |has_check| {
        var result = test_result;
        if (!changed) result.installation = .{ .unchanged = result.installation.receipt() };
        const job: Self = .{ .life = .{ .stage = .{ .finished = .install } }, .checked = if (has_check) news_check else null, .result = result };
        const value = job.facts();
        try std.testing.expectEqualDeep(upgrade_run.Published{ .changed = changed, .selected = .{ .schema = 60, .patch = 1 } }, value.published.?.ok);
        try std.testing.expectEqual(@as(usize, 1), value.hosts.?.ok.counts.failed);
        try std.testing.expect(value.hosts.?.ok.guidance == .local_or_unknown);
    };
}

test "a window outside the selected build still relaunches when the build was already published" {
    try std.testing.expect(runsFrom("/lib/rui/b2/bin/rui", "/lib/rui/b2"));
    try std.testing.expect(!runsFrom("/lib/rui/b1/bin/rui", "/lib/rui/b2"));
    try std.testing.expect(!runsFrom("/lib/rui/b22/bin/rui", "/lib/rui/b2"));
    try std.testing.expect(!runsFrom("/lib/rui/b2", "/lib/rui/b2"));
}

fn endForTest(job: *Self) void {
    const effect = job.life.step(.{ .joined = .{ .installs = false } });
    std.debug.assert(effect == .finish);
    job.finish();
}
