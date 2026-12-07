//! Answers Bash group checks on a thread of its own. A check proves that a finished command
//! left no process in its group, which on Linux means reading every process's group id: about
//! 500 system calls per check with 1,000 commands running. The execution loop asks and later
//! takes the answers, so it never waits on a scan, and checks asked during one scan share the next.

const std = @import("std");
const bash = @import("bash.zig");

/// Checks that may be outstanding at once; a full scanner refuses, and the loop answers inline.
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
    /// Set after each scan, so a loop waiting for work takes the answers at once.
    wake: *std.Io.Event,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    asked: [capacity]Asked = undefined,
    asked_len: usize = 0,
    scanning: usize = 0,
    answers: [capacity]Answer = undefined,
    answers_len: usize = 0,
    stopping: bool = false,

    /// Queues `check` for the next scan. False when the scanner is full.
    pub fn ask(self: *Scanner, token: u32, check: bash.GroupCheck) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.asked_len + self.scanning + self.answers_len == capacity) return false;
        self.asked[self.asked_len] = .{ .token = token, .check = check };
        self.asked_len += 1;
        self.condition.signal(self.io);
        return true;
    }

    /// Moves every finished answer into `into`, which holds `capacity`.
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
            self.wake.set(self.io);
        }
    }
};

test "a scanner answers a lone exited leader as alone and a group with a live member as not" {
    const Process = struct {
        extern "c" fn pause() c_int;
        extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;
        extern fn rui_bash_exit_watch(pid: c_int) c_int;

        /// Forks a child that joins group `pgid` (0: its own) and then exits or waits forever.
        fn start(pgid: c_int, exits: bool) !c_int {
            const pid = std.c.fork();
            if (pid < 0) return error.TestForkFailed;
            if (pid == 0) {
                _ = setpgid(0, pgid);
                if (exits) std.c._exit(0);
                while (true) _ = pause();
            }
            _ = setpgid(pid, if (pgid == 0) pid else pgid);
            return pid;
        }

        /// Returns once `pid` has exited, leaving it unreaped so its group id stays taken.
        fn awaitExit(pid: c_int) !void {
            const watch = rui_bash_exit_watch(pid);
            if (watch < 0) return error.TestExitWatchFailed;
            defer _ = std.c.close(watch);
            var entry = [_]std.posix.pollfd{.{ .fd = watch, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&entry, 10_000) != 1) return error.TestExitNotSeen;
        }
    };
    const lone = try Process.start(0, true);
    defer _ = std.c.waitpid(lone, null, 0);
    const held = try Process.start(0, false);
    defer _ = std.c.waitpid(held, null, 0);
    const member = try Process.start(held, false);
    defer {
        _ = std.c.kill(member, std.posix.SIG.KILL);
        _ = std.c.waitpid(member, null, 0);
    }
    _ = std.c.kill(held, std.posix.SIG.KILL);
    try Process.awaitExit(lone);
    try Process.awaitExit(held);

    var event: std.Io.Event = .unset;
    var scanner: Scanner = .{ .io = std.testing.io, .wake = &event };
    const thread = try std.Thread.spawn(.{}, Scanner.run, .{&scanner});
    defer scanner.stop(thread);
    try std.testing.expect(scanner.ask(7, .{ .pgid = lone, .leader = lone }));
    try std.testing.expect(scanner.ask(9, .{ .pgid = held, .leader = held }));

    var into: [capacity]Answer = undefined;
    var seen: [2]?bool = .{ null, null };
    while (seen[0] == null or seen[1] == null) {
        try event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        event.reset();
        for (scanner.take(&into)) |answer| seen[@intFromBool(answer.token == 9)] = answer.alone;
    }
    try std.testing.expectEqual(@as(?bool, true), seen[0]);
    try std.testing.expectEqual(@as(?bool, false), seen[1]);
}

test "a full scanner refuses until its answers are taken" {
    var event: std.Io.Event = .unset;
    var scanner: Scanner = .{ .io = std.testing.io, .wake = &event };
    for (0..capacity) |index| try std.testing.expect(scanner.ask(@intCast(index), .{ .pgid = 1, .leader = 1 }));
    try std.testing.expect(!scanner.ask(capacity, .{ .pgid = 1, .leader = 1 }));
}
