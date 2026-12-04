const std = @import("std");
const posix = std.posix;
const c = std.c;
const process = @import("../os/process.zig");

const Observation = extern struct { kind: c_int, value: c_int };
extern fn rui_bash_observe(posix.pid_t, *Observation) c_int;
extern fn rui_bash_group_holds_only(posix.pid_t, posix.pid_t) c_int;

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

pub const Child = struct {
    pid: ?posix.pid_t = null,
    fds: [3]posix.fd_t = @splat(-1),

    pub fn start(command: Command) StartError!Child {
        const path = command.argv[0] orelse return error.EmptyCommand;
        if (path[0] == 0) return error.EmptyCommand;
        var pid: posix.pid_t = undefined;
        var fds: [3]posix.fd_t = undefined;
        const code: posix.E = @fromBackingInt(@intCast(rui_stdio_spawn(command.argv, command.envp, command.cwd, &pid, &fds)));
        return switch (code) {
            .SUCCESS => .{ .pid = pid, .fds = fds },
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOEXEC => error.InvalidExecutable,
            .AGAIN, .MFILE, .NFILE, .NOMEM => error.SystemResources,
            else => error.SpawnFailed,
        };
    }

    pub fn close(self: *Child, stream: Stream) void {
        const fd = &self.fds[@backingInt(stream)];
        if (fd.* >= 0) _ = c.close(fd.*);
        fd.* = -1;
    }

    pub fn pollfd(self: *const Child, stream: Stream, enabled: bool) posix.pollfd {
        return .{
            .fd = if (enabled) self.fds[@backingInt(stream)] else -1,
            .events = if (stream == .input) posix.POLL.OUT else posix.POLL.IN,
            .revents = 0,
        };
    }

    pub const Read = union(enum) { bytes: []const u8, idle, eof, failed: posix.E };

    pub fn read(self: *const Child, stream: Stream, buffer: []u8) Read {
        const fd = self.fds[@backingInt(stream)];
        if (fd < 0) return .eof;
        const count = c.read(fd, buffer.ptr, buffer.len);
        if (count > 0) return .{ .bytes = buffer[0..@intCast(count)] };
        if (count == 0) return .eof;
        return switch (posix.errno(count)) {
            .AGAIN, .INTR => .idle,
            else => |code| .{ .failed = code },
        };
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

    pub fn exited(self: *Child) bool {
        const pid = self.pid orelse return true;
        var observation: Observation = undefined;
        const result = rui_bash_observe(pid, &observation);
        if (result == -@as(c_int, @backingInt(posix.E.CHILD))) self.pid = null;
        return result > 0 or self.pid == null;
    }

    pub fn reap(self: *Child, escalated: bool) bool {
        if (!self.exited()) return false;
        const pid = self.pid orelse return true;
        // The unreaped leader reserves its PID and the group's ID. Keep that
        // custody while launch-group members may still need TERM or KILL.
        if (!escalated and rui_bash_group_holds_only(pid, pid) != 1) return false;
        const result = c.waitpid(pid, null, c.W.NOHANG);
        if (result == pid or (result < 0 and posix.errno(result) == .CHILD)) self.pid = null;
        return self.pid == null;
    }

    pub fn signal(self: *const Child, sig: posix.SIG) void {
        const pid = self.pid orelse return;
        if (process.signalGroup(pid, sig) != .sent) _ = c.kill(pid, sig);
    }

    pub fn deinit(self: *Child) void {
        self.close(.input);
        self.close(.output);
        self.close(.diagnostic);
        if (self.reap(false)) return;
        self.signal(.KILL);
        // Emergency disposal. Normal shutdown reaps without a blocking wait.
        while (true) {
            const result = c.waitpid(self.pid.?, null, 0);
            if (result >= 0 or posix.errno(result) != .INTR) break;
        }
        self.pid = null;
    }
};
