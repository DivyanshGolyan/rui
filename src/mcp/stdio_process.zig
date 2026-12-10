const std = @import("std");
const posix = std.posix;
const c = std.c;
const process = @import("../os/process.zig");

const Observation = extern struct { kind: c_int, value: c_int };
extern fn rui_bash_observe(posix.pid_t, *Observation) c_int;
extern fn rui_bash_group_holds_only(posix.pid_t, posix.pid_t) c_int;
extern fn rui_bash_pipe_queued_bytes(posix.fd_t, *u64) c_int;

extern fn rui_stdio_spawn(
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    pid: *posix.pid_t,
    fds: *[3]posix.fd_t,
) c_int;
extern fn rui_write_launch_input(posix.fd_t, [*]const u8, usize) c_long;

pub const Command = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
};

pub const StartError = error{ EmptyCommand, FileNotFound, AccessDenied, InvalidExecutable, SystemResources, SpawnFailed };
pub const Stream = enum { input, output, diagnostic };

const exit_observation_ms = 1_000;
const shutdown_grace_ms = 250;
const reap_poll_ms = 50;
const tail_fallback_bytes = 64 * 1024;

const Retirement = struct {
    phase: enum { eof, term, kill } = .eof,
    due_ms: u64,
};
const Tail = struct { remaining: usize, deadline_ms: u64 };
const Lifecycle = union(enum) {
    live: u64,
    tail: Tail,
    retiring: Retirement,
    reaped,
};

pub const Child = struct {
    pid: ?posix.pid_t,
    fds: [3]posix.fd_t,
    lifecycle: Lifecycle,

    pub fn start(command: Command, now_ms: u64) StartError!Child {
        const path = command.argv[0] orelse return error.EmptyCommand;
        if (path[0] == 0) return error.EmptyCommand;
        var pid: posix.pid_t = undefined;
        var fds: [3]posix.fd_t = undefined;
        const code: posix.E = @fromBackingInt(@intCast(rui_stdio_spawn(command.argv, command.envp, command.cwd, &pid, &fds)));
        return switch (code) {
            .SUCCESS => .{ .pid = pid, .fds = fds, .lifecycle = .{ .live = now_ms +| exit_observation_ms } },
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOEXEC => error.InvalidExecutable,
            .AGAIN, .MFILE, .NFILE, .NOMEM => error.SystemResources,
            else => error.SpawnFailed,
        };
    }

    fn close(self: *Child, stream: Stream) void {
        const fd = &self.fds[@backingInt(stream)];
        if (fd.* >= 0) _ = c.close(fd.*);
        fd.* = -1;
    }

    pub fn acceptsWrites(self: *const Child) bool {
        return self.lifecycle == .live;
    }

    pub fn pollfds(self: *const Child, allow_write: bool) [3]posix.pollfd {
        return .{
            self.pollfd(.input, allow_write),
            self.pollfd(.output, true),
            self.pollfd(.diagnostic, true),
        };
    }

    fn pollfd(self: *const Child, stream: Stream, enabled: bool) posix.pollfd {
        return .{
            .fd = if (enabled) self.fds[@backingInt(stream)] else -1,
            .events = if (stream == .input) posix.POLL.OUT else posix.POLL.IN,
            .revents = 0,
        };
    }

    pub const Read = union(enum) {
        bytes: []const u8,
        idle,
        interrupted,
        eof,
        failed: posix.E,

        fn ofEmpty(count: isize, errno: posix.E, tail: bool) Read {
            if (count == 0) return .eof;
            return switch (errno) {
                .AGAIN => if (tail) .eof else .idle,
                .INTR => .interrupted,
                else => |code| .{ .failed = code },
            };
        }

        fn ends(self: Read) bool {
            return switch (self) {
                .eof, .failed => true,
                .bytes, .idle, .interrupted => false,
            };
        }
    };

    pub fn read(self: *Child, stream: Stream, buffer: []u8) Read {
        const fd = self.fds[@backingInt(stream)];
        if (fd < 0) return .eof;
        const tail = stream == .output and self.lifecycle == .tail;
        const limit = if (tail) @min(buffer.len, self.lifecycle.tail.remaining) else buffer.len;
        if (limit == 0) return .eof;
        const count = c.read(fd, buffer.ptr, limit);
        if (count > 0) {
            if (tail) self.service(.{ .drained = @intCast(count) });
            return .{ .bytes = buffer[0..@intCast(count)] };
        }
        const result: Read = .ofEmpty(count, posix.errno(count), tail);
        if (stream == .diagnostic and result.ends()) self.close(.diagnostic);
        return result;
    }

    pub const Write = union(enum) { bytes: usize, idle, failed: posix.E };

    pub fn write(self: *const Child, buffer: []const u8) Write {
        const count = rui_write_launch_input(self.fds[@backingInt(Stream.input)], buffer.ptr, buffer.len);
        if (count > 0) return .{ .bytes = @intCast(count) };
        if (count == 0) return .{ .failed = .IO };
        return switch (@as(posix.E, @fromBackingInt(@intCast(-count)))) {
            .AGAIN, .INTR => .idle,
            else => |code| .{ .failed = code },
        };
    }

    const Event = union(enum) { poll: u64, drained: usize, retire: u64 };

    pub fn service(self: *Child, event: Event) void {
        self.lifecycle = switch (event) {
            .poll => |now_ms| switch (self.lifecycle) {
                .live => if (self.exited()) .{ .tail = self.snapshotOutput(now_ms) } else .{ .live = now_ms +| exit_observation_ms },
                .tail => |tail| .{ .tail = .{
                    .remaining = if (now_ms >= tail.deadline_ms) 0 else tail.remaining,
                    .deadline_ms = tail.deadline_ms,
                } },
                .retiring => |retirement| self.advanceRetirement(retirement, now_ms),
                .reaped => .reaped,
            },
            .drained => |count| .{ .tail = .{
                .remaining = self.lifecycle.tail.remaining - count,
                .deadline_ms = self.lifecycle.tail.deadline_ms,
            } },
            .retire => |now_ms| switch (self.lifecycle) {
                .live, .tail => close_fds: {
                    self.closeAll();
                    break :close_fds .{ .retiring = .{ .due_ms = now_ms +| shutdown_grace_ms } };
                },
                .retiring, .reaped => self.lifecycle,
            },
        };
    }

    pub fn wakeAt(self: *const Child) ?u64 {
        return switch (self.lifecycle) {
            .live => |observe_at| observe_at,
            .tail => |tail| if (tail.remaining == 0) 0 else tail.deadline_ms,
            .retiring => |retirement| retirement.due_ms,
            .reaped => null,
        };
    }

    fn snapshotOutput(self: *Child, now_ms: u64) Tail {
        var queued: u64 = undefined;
        const output = self.fds[@backingInt(Stream.output)];
        const remaining = if (rui_bash_pipe_queued_bytes(output, &queued) == 0) @as(usize, @intCast(queued)) else tail_fallback_bytes;
        self.close(.input);
        return .{ .remaining = remaining, .deadline_ms = now_ms +| shutdown_grace_ms };
    }

    fn advanceRetirement(self: *Child, retirement: Retirement, now_ms: u64) Lifecycle {
        if (self.reap(retirement.phase == .kill)) return .reaped;
        if (now_ms < retirement.due_ms) return .{ .retiring = retirement };
        const next: Retirement = switch (retirement.phase) {
            .eof => term: {
                self.signal(.TERM);
                break :term .{ .phase = .term, .due_ms = now_ms +| shutdown_grace_ms };
            },
            .term => kill: {
                self.signal(.KILL);
                break :kill .{ .phase = .kill, .due_ms = now_ms +| reap_poll_ms };
            },
            .kill => .{ .phase = .kill, .due_ms = now_ms +| reap_poll_ms },
        };
        return .{ .retiring = next };
    }

    fn exited(self: *Child) bool {
        const pid = self.pid orelse return true;
        var observation: Observation = undefined;
        const result = rui_bash_observe(pid, &observation);
        if (result == -@as(c_int, @backingInt(posix.E.CHILD))) self.pid = null;
        return result > 0 or self.pid == null;
    }

    fn reap(self: *Child, escalated: bool) bool {
        if (!self.exited()) return false;
        const pid = self.pid orelse return true;
        // POSIX: the unreaped leader reserves its PID and the group's ID. Keep that
        // custody while launch-group members may still need TERM or KILL.
        if (!escalated and rui_bash_group_holds_only(pid, pid) != 1) return false;
        const result = c.waitpid(pid, null, c.W.NOHANG);
        if (result == pid or (result < 0 and posix.errno(result) == .CHILD)) self.pid = null;
        return self.pid == null;
    }

    fn signal(self: *const Child, sig: posix.SIG) void {
        const pid = self.pid orelse return;
        if (process.signalGroup(pid, sig) != .sent) _ = c.kill(pid, sig);
    }

    fn closeAll(self: *Child) void {
        self.close(.input);
        self.close(.output);
        self.close(.diagnostic);
    }

    pub fn deinit(self: *Child) void {
        self.closeAll();
        if (self.reap(false)) return;
        self.signal(.KILL);
        while (true) {
            const result = c.waitpid(self.pid.?, null, 0);
            if (result >= 0 or posix.errno(result) != .INTR) break;
        }
        self.pid = null;
    }
};

test "an empty stdio read ends at EOF, or when a tailing child has nothing left, and otherwise waits, retries or fails" {
    const Read = Child.Read;
    const Row = struct { count: isize, errno: posix.E, tail: bool, read: Read, ends: bool };
    for ([_]Row{
        .{ .count = 0, .errno = .SUCCESS, .tail = false, .read = .eof, .ends = true },
        .{ .count = 0, .errno = .SUCCESS, .tail = true, .read = .eof, .ends = true },
        .{ .count = -1, .errno = .AGAIN, .tail = false, .read = .idle, .ends = false },
        .{ .count = -1, .errno = .AGAIN, .tail = true, .read = .eof, .ends = true },
        .{ .count = -1, .errno = .INTR, .tail = false, .read = .interrupted, .ends = false },
        .{ .count = -1, .errno = .INTR, .tail = true, .read = .interrupted, .ends = false },
        .{ .count = -1, .errno = .BADF, .tail = false, .read = .{ .failed = .BADF }, .ends = true },
        .{ .count = -1, .errno = .IO, .tail = true, .read = .{ .failed = .IO }, .ends = true },
    }) |row| {
        const read = Read.ofEmpty(row.count, row.errno, row.tail);
        try std.testing.expectEqual(row.read, read);
        try std.testing.expectEqual(row.ends, read.ends());
    }
    try std.testing.expect(!(Read{ .bytes = "x" }).ends());
}
