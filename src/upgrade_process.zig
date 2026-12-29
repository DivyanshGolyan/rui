const std = @import("std");
const launch_transfer = @import("host_launch_transfer.zig");
const Cancellation = @import("cancellation.zig");
const policy = @import("download_policy.zig");
const stderr_limit = 4096;

pub fn check(cancellation: ?*const Cancellation) error{Cancelled}!void {
    if (cancellation) |token| if (token.stopped.load(.acquire)) return error.Cancelled;
}

pub fn waitForTestGate(allocator: std.mem.Allocator, io: std.Io, selected_gate: ?[]const u8, cancellation: ?*const Cancellation, timeout: std.Io.Duration) !void {
    const gate = selected_gate orelse return;
    try check(cancellation);
    const held = std.Io.Dir.cwd().openFile(io, gate, .{}) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    held.close(io);
    const entered = try std.fmt.allocPrint(allocator, "{s}.entered", .{gate});
    defer allocator.free(entered);
    const signal = try std.Io.Dir.cwd().createFile(io, entered, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    signal.close(io);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
    while (true) {
        try check(cancellation);
        const file = std.Io.Dir.cwd().openFile(io, gate, .{}) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };
        file.close(io);
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

pub const Result = std.process.RunResult;

pub const Context = struct {
    environ_map: ?*const std.process.Environ.Map = null,
    cwd: std.process.Child.Cwd = .inherit,
    input: ?[]const u8 = null,
};

pub fn dispose(allocator: std.mem.Allocator, result: Result) void {
    allocator.free(result.stdout);
    allocator.free(result.stderr);
}

fn capture(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, limit: usize, deadline: std.Io.Clock.Timestamp, context: Context, done: *std.atomic.Value(bool)) std.process.RunError!Result {
    defer done.store(true, .release);
    const result = if (context.input) |bytes| try captureInput(allocator, io, argv, limit, deadline, context, bytes) else try std.process.run(allocator, io, .{
        .argv = argv,
        .environ_map = context.environ_map,
        .cwd = context.cwd,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(stderr_limit),
        .timeout = .{ .deadline = deadline },
    });
    errdefer dispose(allocator, result);
    if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
    return result;
}

fn captureInput(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, limit: usize, deadline: std.Io.Clock.Timestamp, context: Context, bytes: []const u8) std.process.RunError!Result {
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = context.environ_map, .cwd = context.cwd, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    const input = child.stdin.?.handle;
    launch_transfer.nonblocking(input) catch return error.Unexpected;
    launch_transfer.nonblocking(child.stdout.?.handle) catch return error.Unexpected;
    launch_transfer.nonblocking(child.stderr.?.handle) catch return error.Unexpected;
    var delivery: launch_transfer.Transfer = .{ .input = input, .bytes = bytes };
    child.stdin = null;
    defer delivery.deinit();
    var stdout: std.ArrayList(u8) = .empty;
    defer stdout.deinit(allocator);
    var stderr_bytes: std.ArrayList(u8) = .empty;
    defer stderr_bytes.deinit(allocator);
    var closed = [2]bool{ false, false };
    var buffers: [2][8192]u8 = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&buffers));
    while (delivery.input >= 0 or !closed[0] or !closed[1]) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        const moved = delivery.step(.{}, .{
            .{ .fd = if (closed[0]) -1 else child.stdout.?.handle, .buffer = &buffers[0] },
            .{ .fd = if (closed[1]) -1 else child.stderr.?.handle, .buffer = &buffers[1] },
        }) catch return error.Unexpected;
        if (stdout.items.len + moved.counts[0] > limit or stderr_bytes.items.len + moved.counts[1] > stderr_limit) return error.StreamTooLong;
        try stdout.appendSlice(allocator, buffers[0][0..moved.counts[0]]);
        try stderr_bytes.appendSlice(allocator, buffers[1][0..moved.counts[1]]);
        for (0..2) |i| closed[i] = closed[i] or moved.closed[i];
        if (!moved.progressed and (delivery.input >= 0 or !closed[0] or !closed[1])) try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const term = try child.wait(io);
    const captured_stdout = try stdout.toOwnedSlice(allocator);
    errdefer allocator.free(captured_stdout);
    return .{ .term = term, .stdout = captured_stdout, .stderr = try stderr_bytes.toOwnedSlice(allocator) };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize) !Result {
    return runWithTimeout(allocator, io, argv, cancellation, limit, .fromSeconds(300));
}

pub fn runWithTimeout(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize, timeout: std.Io.Duration) !Result {
    return runIn(allocator, io, argv, cancellation, limit, timeout, .{});
}

pub fn runIn(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize, timeout: std.Io.Duration, context: Context) !Result {
    try check(cancellation);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = timeout, .clock = .awake });
    return runUntilIn(allocator, io, argv, cancellation, limit, deadline, context);
}

fn runUntil(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize, deadline: std.Io.Clock.Timestamp) !Result {
    return runUntilIn(allocator, io, argv, cancellation, limit, deadline, .{});
}

pub fn runUntilIn(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize, deadline: std.Io.Clock.Timestamp, context: Context) !Result {
    try check(cancellation);
    if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
    var done: std.atomic.Value(bool) = .init(false);
    var future = try io.concurrent(capture, .{ allocator, io, argv, limit, deadline, context, &done });
    while (!done.load(.acquire)) {
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
            if (future.cancel(io)) |result| dispose(allocator, result) else |_| {}
            return error.Timeout;
        }
        check(cancellation) catch |err| {
            if (future.cancel(io)) |result| dispose(allocator, result) else |_| {}
            return err;
        };
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch |err| {
            if (future.cancel(io)) |result| dispose(allocator, result) else |_| {}
            return err;
        };
    }
    return future.await(io);
}

pub fn output(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cancellation: ?*const Cancellation, limit: usize) ![]u8 {
    const result = try run(allocator, io, argv, cancellation, limit);
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (!result.term.success()) return error.UpgradeChildFailed;
    return result.stdout;
}

pub const Download = struct {
    family: policy.Family = .automatic,
    stderr: ?[]u8 = null,

    pub const Request = policy.Request;

    pub fn deinit(self: *Download, allocator: std.mem.Allocator) void {
        if (self.stderr) |bytes| allocator.free(bytes);
        self.* = .{};
    }

    pub fn write(self: *const Download, writer: *std.Io.Writer) !void {
        try policy.writeDiagnostic(writer, self.stderr orelse return);
    }

    pub fn output(self: *Download, allocator: std.mem.Allocator, io: std.Io, request: Request, cancellation: ?*const Cancellation, limit: usize) ![]u8 {
        return self.outputUntil(allocator, io, request, cancellation, limit, "curl", .fromNow(io, .{ .raw = .fromNanoseconds(policy.download_timeout_ns), .clock = .awake }));
    }

    pub fn outputUntil(self: *Download, allocator: std.mem.Allocator, io: std.Io, request: Request, cancellation: ?*const Cancellation, limit: usize, executable: []const u8, deadline: std.Io.Clock.Timestamp) ![]u8 {
        var family = self.family;
        while (true) {
            try check(cancellation);
            const remaining_ms = deadline.durationFromNow(io).raw.toMilliseconds();
            if (remaining_ms <= 0) return error.Timeout;
            var storage: policy.Arguments = .{};
            const argv = policy.arguments(&storage, executable, request, family, @intCast(remaining_ms));
            const result = try runUntil(allocator, io, argv, cancellation, limit, deadline);
            const exit_code: ?u8 = switch (result.term) {
                .exited => |code| code,
                else => null,
            };
            switch (policy.after(family, exit_code, deadline.durationFromNow(io).raw.nanoseconds)) {
                .done => |kept| {
                    self.family = kept;
                    if (self.stderr) |bytes| allocator.free(bytes);
                    self.stderr = null;
                    allocator.free(result.stderr);
                    return result.stdout;
                },
                .retry_ipv4 => {
                    dispose(allocator, result);
                    family = .ipv4;
                },
                .failed => {
                    allocator.free(result.stdout);
                    if (self.stderr) |bytes| allocator.free(bytes);
                    self.stderr = result.stderr;
                    return error.ReleaseDownloadFailed;
                },
            }
        }
    }
};

pub fn downloadOutput(allocator: std.mem.Allocator, io: std.Io, request: Download.Request, cancellation: ?*const Cancellation, limit: usize, download: ?*Download) ![]u8 {
    var local: Download = .{};
    defer local.deinit(allocator);
    return (download orelse &local).output(allocator, io, request, cancellation, limit);
}

fn downloadFixture(allocator: std.mem.Allocator, script: []const u8, download: *Download) ![]u8 {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{ .sub_path = "curl", .data = script, .flags = .{ .permissions = .fromMode(0o700) } });
    const executable = try temporary.dir.realPathFileAlloc(io, "curl", allocator);
    defer allocator.free(executable);
    return download.outputUntil(allocator, io, .{ .url = "https://fixture.invalid" }, null, 1024, executable, .fromNow(io, .{ .raw = .fromNanoseconds(policy.download_timeout_ns), .clock = .awake }));
}

test "upgrade process download failure retains only the last attempt's diagnostic for reports" {
    const allocator = std.testing.allocator;
    var diagnostic: Download = .{};
    defer diagnostic.deinit(allocator);
    try std.testing.expectError(error.ReleaseDownloadFailed, downloadFixture(allocator,
        \\#!/bin/sh
        \\for argument; do [ "$argument" = --ipv4 ] && { printf 'retry earlier line\nretry last failure\n' >&2; exit 28; }; done
        \\printf 'first attempt failure\n' >&2; exit 6
        \\
    , &diagnostic));
    try std.testing.expectEqualStrings("retry earlier line\nretry last failure\n", diagnostic.stderr.?);
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try diagnostic.write(&writer);
    try std.testing.expectEqualStrings("retry last failure\n", writer.buffered());
    try std.testing.expectError(error.ReleaseDownloadFailed, downloadFixture(allocator, "#!/bin/sh\nprintf replacement >&2; exit 1\n", &diagnostic));
    try std.testing.expectEqualStrings("replacement", diagnostic.stderr.?);
    try std.testing.expectError(error.UpgradeChildFailed, output(allocator, std.testing.io, &.{ "sh", "-c", "exit 1" }, null, 1024));
}

test "upgrade process pre-cancellation starts no child" {
    var token: Cancellation = .{};
    token.requestStop();
    try std.testing.expectError(error.Cancelled, run(std.testing.allocator, std.testing.io, &.{"definitely-not-a-program"}, &token, 10));
}

test "upgrade process cancellation kills a child after it records readiness" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const marker = try std.fmt.allocPrint(allocator, "{s}/ready", .{directory});
    defer allocator.free(marker);
    const Worker = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        marker: []const u8,
        token: *const Cancellation,
        input: ?[]const u8,
        failure: ?anyerror = null,
        fn execute(self: *@This()) void {
            const result = runIn(self.allocator, self.io, &.{ "sh", "-c", ": > \"$1\"; exec sleep 300", "upgrade-child", self.marker }, self.token, 1024, .fromSeconds(300), .{ .input = self.input }) catch |err| {
                self.failure = err;
                return;
            };
            dispose(self.allocator, result);
        }
        fn ready(self: *@This()) !bool {
            _ = std.Io.Dir.cwd().statFile(self.io, self.marker, .{}) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            return true;
        }
    };
    const input = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(input);
    @memset(input, 'i');
    for ([_]?[]const u8{ null, input }) |pending| {
        var token: Cancellation = .{};
        var worker: Worker = .{ .allocator = allocator, .io = io, .marker = marker, .token = &token, .input = pending };
        {
            const thread = try std.Thread.spawn(.{}, Worker.execute, .{&worker});
            defer thread.join();
            defer token.requestStop();
            const poll = @import("test_poll");
            try poll.waitUntil(io, poll.after(io, .fromSeconds(5)), &worker, Worker.ready);
            token.requestStop();
        }
        try std.testing.expectEqual(error.Cancelled, worker.failure.?);
        try std.Io.Dir.cwd().deleteFile(io, marker);
    }
}

test "upgrade process deadline covers wait after child closes its output pipes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const marker = try std.fmt.allocPrint(allocator, "{s}/ready", .{directory});
    defer allocator.free(marker);
    try std.testing.expectError(error.Timeout, runWithTimeout(allocator, io, &.{ "sh", "-c", ": > \"$1\"; exec 1>&- 2>&-; exec sleep 300", "upgrade-child", marker }, null, 1024, .fromSeconds(1)));
    _ = try std.Io.Dir.cwd().statFile(io, marker, .{});
}

test "upgrade process accepts a completed capture only before the deadline, even with earlier pipe EOF" {
    const Completion = struct {
        var time: std.Io.Timestamp = undefined;
        var waited: bool = false;

        fn wait(_: ?*anyopaque, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
            const term = try child.wait(std.testing.io);
            waited = true;
            return term;
        }

        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .awake and waited) return time;
            return clock.now(std.testing.io);
        }
    };
    const allocator = std.testing.allocator;
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.childWait = Completion.wait;
    vtable.now = Completion.now;
    io.vtable = &vtable;
    const argv = &.{ "/bin/sh", "-c", "printf out; printf err >&2; exec 1>&- 2>&-; exit 0" };
    for ([_]?[]const u8{ null, "" }) |input| {
        for ([_]i64{ -1, 0, 1 }) |offset| {
            const deadline: std.Io.Clock.Timestamp = .fromNow(std.testing.io, .{ .raw = .fromSeconds(5), .clock = .awake });
            Completion.time = deadline.raw.addDuration(.fromNanoseconds(offset));
            Completion.waited = false;
            var done: std.atomic.Value(bool) = .init(false);
            const result = capture(allocator, io, argv, 1024, deadline, .{ .input = input }, &done);
            defer if (result) |value| dispose(allocator, value) else |_| {};
            if (offset < 0) {
                const value = try result;
                try std.testing.expect(value.term.success());
                try std.testing.expectEqualStrings("out", value.stdout);
                try std.testing.expectEqualStrings("err", value.stderr);
            } else try std.testing.expectError(error.Timeout, result);
        }
    }
}

test "upgrade process context is scoped to one invocation and closes stdin" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("RUI_CONTEXT_TEST", "captured\xff");
    const result = try runIn(gpa, std.testing.io, &.{ "/bin/sh", "-c", "printf '%s:' \"$RUI_CONTEXT_TEST\"; pwd; if read line; then exit 9; fi" }, null, 1024, .fromSeconds(5), .{ .environ_map = &env, .cwd = .{ .path = "/" } });
    defer dispose(gpa, result);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("captured\xff:/\n", result.stdout);
}

test "upgrade process refuses input-fed output past either stream's limit and keeps output at the limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fed: Context = .{ .input = "x" };
    try std.testing.expectError(error.StreamTooLong, runIn(gpa, io, &.{ "/bin/sh", "-c", "cat >/dev/null; printf 01234567890" }, null, 10, .fromSeconds(5), fed));
    try std.testing.expectError(error.StreamTooLong, runIn(gpa, io, &.{ "/bin/sh", "-c", "cat >/dev/null; head -c 4097 /dev/zero >&2" }, null, 10, .fromSeconds(5), fed));
    const result = try runIn(gpa, io, &.{ "/bin/sh", "-c", "cat >/dev/null; printf 0123456789; head -c 4096 /dev/zero >&2" }, null, 10, .fromSeconds(5), fed);
    defer dispose(gpa, result);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("0123456789", result.stdout);
    try std.testing.expectEqual(@as(usize, 4096), result.stderr.len);
}

test "upgrade process download retry shares its deadline and retains IPv4 only for its run" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{ .sub_path = "curl", .data =
        \\#!/bin/sh
        \\family=automatic
        \\while [ "$#" -gt 0 ]; do
        \\  case "$1" in
        \\    --ipv4) family=ipv4 ;;
        \\    --max-time) shift; budget=$1 ;;
        \\  esac
        \\  shift
        \\done
        \\printf '%s %s\n' "$family" "$budget" >> "$0.log"
        \\if [ "$family" = automatic ]; then sleep 0.02; exit 6; fi
        \\printf recovered
    , .flags = .{ .permissions = .fromMode(0o700) } });
    const executable = try temporary.dir.realPathFileAlloc(io, "curl", allocator);
    defer allocator.free(executable);
    var download: Download = .{};
    defer download.deinit(allocator);
    for (0..2) |_| {
        const bytes = try download.outputUntil(allocator, io, .{ .url = "https://fixture.invalid" }, null, 1024, executable, .fromNow(io, .{ .raw = .fromNanoseconds(policy.download_timeout_ns), .clock = .awake }));
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings("recovered", bytes);
        try std.testing.expectEqual(policy.Family.ipv4, download.family);
    }
    const log = try temporary.dir.readFileAlloc(io, "curl.log", allocator, .limited(1024));
    defer allocator.free(log);
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "automatic "));
    try std.testing.expect(std.mem.startsWith(u8, second, "ipv4 "));
    const first_budget = try std.fmt.parseFloat(f64, first["automatic ".len..]);
    const second_budget = try std.fmt.parseFloat(f64, second["ipv4 ".len..]);
    try std.testing.expect(second_budget < first_budget);
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "ipv4 "));
    try std.testing.expect(lines.next() == null);
}

test "upgrade process download with no connection budget or exhausted deadline never retries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const executable = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(executable);
    const script_path = try std.fmt.allocPrint(allocator, "{s}/curl", .{executable});
    defer allocator.free(script_path);
    var download: Download = .{};
    defer download.deinit(allocator);
    for ([_]struct { script: []const u8, failure: anyerror }{
        .{ .script = "#!/bin/sh\nprintf attempt >> \"$0.log\"\nprintf 'connection timeout' >&2\nexit 28\n", .failure = error.ReleaseDownloadFailed },
        .{ .script = "#!/bin/sh\nprintf attempt >> \"$0.log\"\nprintf partial-body\nexec sleep 300\n", .failure = error.Timeout },
    }) |case| {
        try temporary.dir.writeFile(io, .{ .sub_path = "curl", .data = case.script, .flags = .{ .permissions = .fromMode(0o700) } });
        try std.testing.expectError(case.failure, download.outputUntil(allocator, io, .{ .url = "https://fixture.invalid" }, null, 1024, script_path, .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake })));
        const log = try temporary.dir.readFileAlloc(io, "curl.log", allocator, .limited(1024));
        defer allocator.free(log);
        try std.testing.expectEqualStrings("attempt", log);
        try temporary.dir.deleteFile(io, "curl.log");
    }
}

test "upgrade process download cancellation and expired deadline start no child" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var download: Download = .{};
    defer download.deinit(allocator);
    var cancellation: Cancellation = .{};
    cancellation.requestStop();
    const request: Download.Request = .{ .url = "https://fixture.invalid" };
    const missing = "/nonexistent/rui-download-child";
    try std.testing.expectError(error.Cancelled, download.outputUntil(allocator, io, request, &cancellation, 1024, missing, .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake })));
    try std.testing.expectError(error.Timeout, download.outputUntil(allocator, io, request, null, 1024, missing, .fromNow(io, .{ .raw = .fromSeconds(-1), .clock = .awake })));
}

test "upgrade test gate is opt-in, acknowledges only held gates and bounds cancellation and timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const gate = try std.fmt.allocPrint(allocator, "{s}/held", .{directory});
    defer allocator.free(gate);
    const entered = try std.fmt.allocPrint(allocator, "{s}.entered", .{gate});
    defer allocator.free(entered);
    var token: Cancellation = .{};
    token.requestStop();
    try waitForTestGate(allocator, io, null, &token, .fromSeconds(0));
    try waitForTestGate(allocator, io, gate, null, .fromSeconds(0));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, entered, .{}));
    const file = try std.Io.Dir.cwd().createFile(io, gate, .{});
    file.close(io);
    try std.testing.expectError(error.Cancelled, waitForTestGate(allocator, io, gate, &token, .fromSeconds(0)));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, entered, .{}));
    try std.testing.expectError(error.Timeout, waitForTestGate(allocator, io, gate, null, .fromSeconds(0)));
    _ = try std.Io.Dir.cwd().statFile(io, entered, .{});
    _ = try std.Io.Dir.cwd().statFile(io, gate, .{});
}

test "frozen launch forwarding drains both diagnostics before oversized-pipe input and reaps early refusal" {
    const gpa = std.testing.allocator;
    const input = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(input);
    @memset(input, 'i');
    const result = try runIn(gpa, std.testing.io, &.{ "/bin/sh", "-c", "printf 'out:'; printf 'err:' >&2; cat" }, null, input.len + 4, .fromSeconds(10), .{ .input = input });
    defer dispose(gpa, result);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("err:", result.stderr);
    try std.testing.expectEqualStrings("out:", result.stdout[0..4]);
    try std.testing.expectEqualSlices(u8, input, result.stdout[4..]);
    const quiet = try runIn(gpa, std.testing.io, &.{ "/bin/sh", "-c", "exec 1>&- 2>&-; cat >/dev/null" }, null, 1024, .fromSeconds(5), .{ .input = input });
    defer dispose(gpa, quiet);
    try std.testing.expect(quiet.term.success());
    try std.testing.expectEqual(@as(usize, 0), quiet.stdout.len);
    try std.testing.expectEqual(@as(usize, 0), quiet.stderr.len);
    const refused = try runIn(gpa, std.testing.io, &.{ "/bin/sh", "-c", "exec 0<&-; printf 'refused'; printf 'reason' >&2; exit 2" }, null, 1024, .fromSeconds(5), .{ .input = input });
    defer dispose(gpa, refused);
    try std.testing.expect(!refused.term.success());
    try std.testing.expectEqualStrings("refused", refused.stdout);
    try std.testing.expectEqualStrings("reason", refused.stderr);
}

test "frozen launch forwarding deadline covers an unread pipe and a child with closed diagnostics" {
    const gpa = std.testing.allocator;
    const input = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(input);
    @memset(input, 'i');
    for ([_][]const u8{ "exec sleep 300", "exec 1>&- 2>&-; exec sleep 300" }) |script| {
        try std.testing.expectError(error.Timeout, runIn(gpa, std.testing.io, &.{ "/bin/sh", "-c", script }, null, 1024, .fromMilliseconds(100), .{ .input = input }));
    }
}
