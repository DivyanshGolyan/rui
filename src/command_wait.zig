const std = @import("std");
const client = @import("client.zig");
const host_link = @import("host_link.zig");
const line_client = @import("line_client.zig");
const line_wire = @import("line_wire.zig");
const platform = @import("platform.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const policy = @import("request_wait.zig");
const host_away = @import("host_away.zig");

pub const Disposition = policy.Disposition;

pub const WaitResult = union(enum) {
    observed: struct {
        disposition: Disposition,
        observation: ?protocol_reply.CommandObservation,
    },
    failure: protocol_reply.ReadFailure,
};

pub fn wait(io: std.Io, paths: *const platform.Paths, key: []const u8, timeout_seconds: u32, cancellation: *const client.Cancellation) !WaitResult {
    if (!policy.timeoutAccepted(timeout_seconds)) return error.InvalidArguments;
    var waiter: Waiter = .{
        .io = io,
        .paths = paths,
        .key = key,
        .requests = .{ .io = io, .cancellation = cancellation },
        .until = nowNs(io) + @as(i128, timeout_seconds) * std.time.ns_per_s,
    };
    defer if (waiter.line) |*line| line.close();
    while (true) {
        const waiting: policy.Waiting = .{
            .settled = waiter.result != null,
            .over = waiter.over(),
            .following = waiter.following,
            .session_known = waiter.session != null,
            .link_reads = host_link.reads(&waiter.link),
        };
        switch (policy.step(waiting, &waiter.direct, nowMs(io))) {
            .settle => return waiter.result.?,
            .give_up => return waiter.later(),
            .follow => {
                waiter.following = true;
                try waiter.step(.{ .interest = .command(waiter.session.?) });
            },
            .read => try waiter.readDirect(),
            .poll => try waiter.waitForEvent(),
        }
    }
}

const Observed = union(enum) {
    settled: WaitResult,
    pending,
    unavailable,
};

const Waiter = struct {
    io: std.Io,
    paths: *const platform.Paths,
    key: []const u8,
    requests: client.Requests,
    until: i128,
    link: host_link.State = .{},
    line: ?line_client.Line = null,
    line_ticket: ?host_link.Ticket = null,
    buffer: client.ObservationBuffer = .{},
    latest: ?protocol_reply.CommandObservation = null,
    since: ?protocol_reply.SessionToken = null,
    session: ?line_wire.Id = null,
    following: bool = false,
    result: ?WaitResult = null,
    direct: policy.DirectReads = .{},

    fn later(self: *const Waiter) WaitResult {
        return .{ .observed = .{ .disposition = .later, .observation = self.latest } };
    }

    fn over(self: *const Waiter) bool {
        self.requests.check() catch return true;
        return nowNs(self.io) >= self.until;
    }

    fn observe(self: *Waiter, instance: ?*const protocol.InstanceId) !Observed {
        const reply = self.requests.observeCommand(.{ .bound = self.paths }, self.key, self.since, &self.buffer, self.until, instance) catch |err| {
            if (settlesLater(err, nowNs(self.io) >= self.until)) return .{ .settled = self.later() };
            return err;
        };
        switch (reply) {
            .observation => |full| {
                self.latest = full.facts;
                self.since = full.since;
                if (full.facts.target) |target| {
                    if (target.slice().len == @sizeOf(line_wire.Id)) self.session = target.slice()[0..@sizeOf(line_wire.Id)].*;
                }
                if (policy.disposition(full.facts)) |disposition| {
                    return .{ .settled = .{ .observed = .{ .disposition = disposition, .observation = self.latest } } };
                }
            },
            .not_modified => |token| self.since = token,
            .failure => |failure| {
                if (!host_away.away(failure, self.buffer.slice())) return .{ .settled = .{ .failure = failure } };
                return .unavailable;
            },
        }
        return .pending;
    }

    fn step(self: *Waiter, first: host_link.Event) !void {
        var queue: [16]host_link.Event = undefined;
        var head: usize = 0;
        var tail: usize = 1;
        queue[0] = first;
        while (head < tail) : (head += 1) {
            var effects: host_link.Effects = .{};
            host_link.update(&self.link, queue[head], nowMs(self.io), null, &effects);
            for (effects.slice()) |effect| {
                const answer = try self.run(effect) orelse continue;
                if (self.result != null) return;
                std.debug.assert(tail < queue.len);
                queue[tail] = answer;
                tail += 1;
            }
            if (self.result != null) return;
        }
    }

    fn run(self: *Waiter, effect: host_link.Effect) !?host_link.Event {
        switch (effect) {
            .dial => |dial| {
                if (self.line) |*line| line.close();
                self.line = null;
                self.line_ticket = dial.ticket;
                const instance: ?*const protocol.InstanceId = if (dial.instance) |*id| id else null;
                const opened = line_client.open(self.requests, self.until, self.paths.socket.slice(), instance, .background) catch {
                    return .{ .dialed = .{ .ticket = dial.ticket, .outcome = .unreachable_host } };
                };
                return .{ .dialed = .{ .ticket = dial.ticket, .outcome = switch (opened) {
                    .line => |line| blk: {
                        self.line = line;
                        break :blk .open;
                    },
                    .refused => |failure| .{ .refused = line_client.refusal(failure) },
                } } };
            },
            .send_watch => |watch| {
                const line = &(self.line orelse return null);
                switch (watch) {
                    .all => line.watch(.all, &.{}) catch return self.lineClosed(),
                    .sessions => |ids| line.watch(.{ .sessions = ids.slice().len }, ids.slice()) catch return self.lineClosed(),
                }
                return null;
            },
            .close_line => {
                if (self.line) |*line| line.close();
                self.line = null;
                return null;
            },
            .reread => |read| {
                return switch (try self.observe(&read.instance)) {
                    .settled => |result| blk: {
                        self.result = result;
                        break :blk null;
                    },
                    .pending => .{ .read_done = read.ticket },
                    .unavailable => .{ .read_failed = read.ticket },
                };
            },
            .read_host => |ticket| return .{ .host_read = hostRead(self.io, self.paths, ticket, self.until) },
            .start_host => unreachable,
        }
    }

    fn lineClosed(self: *Waiter) ?host_link.Event {
        if (self.line) |*line| line.close();
        self.line = null;
        return .{ .closed = self.line_ticket orelse return null };
    }

    fn readDirect(self: *Waiter) !void {
        switch (try self.observe(null)) {
            .settled => |result| self.result = result,
            .pending, .unavailable => {},
        }
        self.direct.read(nowMs(self.io));
    }

    fn waitForEvent(self: *Waiter) !void {
        const timeout: c_int = @intCast(policy.pollWaitMs(nowNs(self.io), self.until, host_link.deadline(&self.link), self.direct.dueAt()));
        var fds: [1]std.c.pollfd = .{.{ .fd = -1, .events = std.c.POLL.IN, .revents = 0 }};
        if (self.line) |*line| fds[0].fd = line.fd();
        const ready = std.c.poll(&fds, 1, timeout);
        switch (std.posix.errno(ready)) {
            .SUCCESS => {},
            .INTR => return,
            else => return error.PollFailed,
        }
        switch (policy.woken(.{ .readable = ready > 0, .line_open = self.line != null, .link_due_ms = host_link.deadline(&self.link), .now_ms = nowMs(self.io) })) {
            .read_line => return self.readLine(),
            .tick => try self.step(.tick),
            .idle => {},
        }
    }

    fn readLine(self: *Waiter) !void {
        const line = &(self.line.?);
        const count = line.read() catch 0;
        if (count == 0) {
            const event = self.lineClosed() orelse return;
            return self.step(event);
        }
        while (true) {
            const frame = (line.next() catch {
                const event = self.lineClosed() orelse return;
                return self.step(event);
            }) orelse return;
            try self.step(.{ .frame = .{ .ticket = self.line_ticket.?, .frame = frame } });
            if (self.result != null or self.line == null) return;
        }
    }
};

fn hostRead(io: std.Io, paths: *const platform.Paths, ticket: host_link.Ticket, until: i128) host_link.HostRead {
    const status = client.hostStatus(io, .{ .bound = paths }, until);
    return .{
        .ticket = ticket,
        .seen = client.restartSeen(io, paths, status),
        .instance = switch (status) {
            .ready => |ready| ready.instance,
            else => null,
        },
        .start_available = false,
    };
}

fn nowNs(io: std.Io) i128 {
    return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
}

fn nowMs(io: std.Io) u64 {
    return @intCast(@divTrunc(nowNs(io), std.time.ns_per_ms));
}

fn settlesLater(err: anyerror, past_deadline: bool) bool {
    if (err == error.Cancelled) return true;
    return past_deadline and (err == error.TransferInactive or err == error.ResponseInactive);
}

test "a watch set the line cannot send closes the line and reports its ticket" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "line", .data = "" });
    const file = try tmp.dir.openFile(io, "line", .{ .mode = .read_only });
    const ticket: host_link.Ticket = .{ .slot = .line, .epoch = 7 };
    var waiter: Waiter = .{ .io = io, .paths = undefined, .key = "", .requests = .{ .io = io }, .until = 0 };
    waiter.line = .{ .socket = file.handle };
    waiter.line_ticket = ticket;
    const event = try waiter.run(.{ .send_watch = .all });
    try std.testing.expect(waiter.line == null);
    try std.testing.expectEqual(ticket, event.?.closed);
}

test "a failed command read settles the wait as later when cancelled or when it went quiet past the deadline, and otherwise fails" {
    const Row = struct { err: anyerror, past: bool, want: bool };
    for ([_]Row{
        .{ .err = error.Cancelled, .past = false, .want = true },
        .{ .err = error.Cancelled, .past = true, .want = true },
        .{ .err = error.TransferInactive, .past = true, .want = true },
        .{ .err = error.ResponseInactive, .past = true, .want = true },
        .{ .err = error.TransferInactive, .past = false, .want = false },
        .{ .err = error.ResponseInactive, .past = false, .want = false },
        .{ .err = error.ConnectionRefused, .past = true, .want = false },
        .{ .err = error.InvalidResponse, .past = false, .want = false },
    }) |row| try std.testing.expectEqual(row.want, settlesLater(row.err, row.past));
}
