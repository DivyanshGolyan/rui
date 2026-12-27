const DispatchWake = @import("DispatchWake.zig");
const std = @import("std");
const bash = @import("bash.zig");

pub const capacity = 256;

pub const Answer = struct {
    token: u32,
    check: bash.GroupCheck,
    alone: bool,
};

const Asked = struct {
    token: u32,
    check: bash.GroupCheck,
};

pub const Scanner = struct {
    io: std.Io,
    wake: DispatchWake.Sender,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    asked: [capacity]Asked = undefined,
    asked_len: usize = 0,
    scanning: usize = 0,
    answers: [capacity]Answer = undefined,
    answers_len: usize = 0,
    stopping: bool = false,

    pub fn ask(self: *Scanner, tokens: []const u32, checks: []const bash.GroupCheck) usize {
        std.debug.assert(tokens.len == checks.len);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return 0;
        const count = @min(checks.len, capacity - self.asked_len - self.scanning - self.answers_len);
        if (count == 0) return 0;
        for (self.asked[self.asked_len..][0..count], tokens[0..count], checks[0..count]) |*asked, token, check| {
            asked.* = .{ .token = token, .check = check };
        }
        self.asked_len += count;
        self.condition.signal(self.io);
        return count;
    }

    pub fn take(self: *Scanner, into: *[capacity]Answer) []Answer {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const taken = self.answers_len;
        @memcpy(into[0..taken], self.answers[0..taken]);
        self.answers_len = 0;
        return into[0..taken];
    }

    pub fn stop(self: *Scanner, thread: std.Thread) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        thread.join();
    }

    pub fn run(self: *Scanner) void {
        var batch: [capacity]Asked = undefined;
        var checks: [bash.group_check_batch]bash.GroupCheck = undefined;
        var alone: [bash.group_check_batch]bool = undefined;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping and self.asked_len == 0) self.condition.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            const count = self.asked_len;
            @memcpy(batch[0..count], self.asked[0..count]);
            self.asked_len = 0;
            self.scanning = count;
            self.mutex.unlock(self.io);

            var answered: [capacity]Answer = undefined;
            var start: usize = 0;
            while (start < count) : (start += bash.group_check_batch) {
                const end = @min(count, start + bash.group_check_batch);
                for (batch[start..end], checks[0 .. end - start]) |asked, *check| check.* = asked.check;
                bash.groupsAlone(checks[0 .. end - start], alone[0 .. end - start]);
                for (batch[start..end], alone[0 .. end - start], answered[start..end]) |asked, is_alone, *answer| {
                    answer.* = .{ .token = asked.token, .check = asked.check, .alone = is_alone };
                }
            }

            self.mutex.lockUncancelable(self.io);
            @memcpy(self.answers[self.answers_len..][0..count], answered[0..count]);
            self.answers_len += count;
            self.scanning = 0;
            self.mutex.unlock(self.io);
            self.wake.signal();
        }
    }
};

test "Bash scanner answers one batch with each exact group and token" {
    const Process = struct {
        extern "c" fn pause() c_int;
        extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
        extern fn rui_bash_exit_watch(pid: c_int) c_int;

        pid: c_int,
        /// Darwin: refuses a watch on an exited process.
        watch: c_int,

        fn start(pgid: c_int) !@This() {
            const pid = std.c.fork();
            if (pid < 0) return error.TestForkFailed;
            if (pid == 0) {
                _ = setpgid(0, pgid);
                while (true) _ = pause();
            }
            _ = setpgid(pid, if (pgid == 0) pid else pgid);
            const watch = rui_bash_exit_watch(pid);
            if (watch < 0) {
                _ = std.c.kill(pid, std.posix.SIG.KILL);
                _ = std.c.waitpid(pid, null, 0);
                return error.TestExitWatchFailed;
            }
            return .{ .pid = pid, .watch = watch };
        }

        /// POSIX: an unreaped child keeps its process group id taken.
        fn exit(self: @This()) !void {
            _ = std.c.kill(self.pid, std.posix.SIG.KILL);
            var entry = [_]std.posix.pollfd{.{ .fd = self.watch, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&entry, 10_000) != 1) return error.TestExitNotSeen;
        }

        fn reap(self: @This()) void {
            _ = std.c.kill(self.pid, std.posix.SIG.KILL);
            _ = std.c.waitpid(self.pid, null, 0);
            _ = std.c.close(self.watch);
        }
    };
    const lone_child = try Process.start(0);
    defer lone_child.reap();
    const held_child = try Process.start(0);
    defer held_child.reap();
    const member = try Process.start(held_child.pid);
    defer member.reap();
    try lone_child.exit();
    try held_child.exit();
    const lone = lone_child.pid;
    const held = held_child.pid;

    var event = try DispatchWake.init();
    defer event.deinit();
    var scanner: Scanner = .{ .io = std.testing.io, .wake = event.sender() };
    const thread = try std.Thread.spawn(.{}, Scanner.run, .{&scanner});
    defer scanner.stop(thread);
    const tokens = [_]u32{ 7, 9 };
    const checks = [_]bash.GroupCheck{ .{ .pgid = lone, .leader = lone }, .{ .pgid = held, .leader = held } };
    try std.testing.expectEqual(tokens.len, scanner.ask(&tokens, &checks));

    var wait = event.waitUntil(DispatchWake.afterMs(10_000));
    try std.testing.expect(try wait.poll());
    var into: [capacity]Answer = undefined;
    const answers = scanner.take(&into);
    try std.testing.expectEqual(tokens.len, answers.len);
    for (answers, tokens, checks, [_]bool{ true, false }) |answer, token, check, alone| {
        try std.testing.expectEqual(Answer{ .token = token, .check = check, .alone = alone }, answer);
    }
}

test "Bash scanner stops accepting checks after shutdown" {
    var event = try DispatchWake.init();
    defer event.deinit();
    var scanner: Scanner = .{ .io = std.testing.io, .wake = event.sender() };
    const thread = try std.Thread.spawn(.{}, Scanner.run, .{&scanner});
    scanner.stop(thread);
    try std.testing.expectEqual(0, scanner.ask(&.{7}, &.{.{ .pgid = 1, .leader = 1 }}));
}
