//! `rui wait`: the shell that waits for a command to settle. It observes the command once,
//! then follows its Session through `host_link`, re-reading only when the Host's live line
//! says the Session changed (or on host_link's polling schedule when no line is available).
//! Decides nothing itself: every retry, timeout and fallback is host_link's.
const std = @import("std");
const client = @import("client.zig");
const host_link = @import("host_link.zig");
const line_client = @import("line_client.zig");
const line_wire = @import("line_wire.zig");
const platform = @import("platform.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const policy = @import("request_wait.zig");

pub const Disposition = policy.Disposition;

pub const WaitResult = union(enum) {
    observed: struct {
        disposition: Disposition,
        observation: ?protocol_reply.CommandObservation,
    },
    failure: protocol_reply.ReadFailure,
};

pub fn wait(io: std.Io, paths: *const platform.Paths, key: []const u8, timeout_seconds: u32, cancellation: *const client.Cancellation) !WaitResult {
    if (timeout_seconds == 0 or timeout_seconds > policy.max_timeout_seconds) return error.InvalidArguments;
    var waiter: Waiter = .{
        .io = io,
        .paths = paths,
        .key = key,
        .requests = .{ .io = io, .cancellation = cancellation },
        .until = nowNs(io) + @as(i128, timeout_seconds) * std.time.ns_per_s,
    };
    defer if (waiter.line) |*line| line.close();
    // Reads name the Session and settle a command that is absent or already done. An
    // unavailable Host names no Session yet, so those reads back off as a plain poll.
    var delay = policy.first_poll_ms;
    const session = while (true) {
        switch (try waiter.observe(null)) {
            .settled => |result| return result,
            .pending, .unavailable => {},
        }
        if (waiter.session) |session| break session;
        if (waiter.over()) return waiter.later();
        waiter.pause(@min(waiter.until, nowNs(io) + @as(i128, delay) * std.time.ns_per_ms));
        delay = policy.nextPoll(delay);
    };
    try waiter.step(.{ .interest = .command(session) });
    while (true) {
        if (waiter.result) |result| return result;
        if (waiter.over()) return waiter.later();
        try waiter.waitForEvent();
    }
}

const Observed = union(enum) {
    settled: WaitResult,
    pending,
    // Host unreachable or unavailable: host_link decides what follows.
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
    result: ?WaitResult = null,

    fn later(self: *const Waiter) WaitResult {
        return .{ .observed = .{ .disposition = .later, .observation = self.latest } };
    }

    fn over(self: *const Waiter) bool {
        return self.requests.cancellation.?.stopped.load(.acquire) or nowNs(self.io) >= self.until;
    }

    /// Sleeps until `at`, waking every 100 ms to see a cancellation.
    fn pause(self: *const Waiter, at: i128) void {
        while (!self.over()) {
            const left = at - nowNs(self.io);
            if (left <= 0) return;
            const milliseconds: c_int = @intCast(@min(100, @divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
            var none: [0]std.c.pollfd = .{};
            _ = std.c.poll(&none, 0, milliseconds);
        }
    }

    fn observe(self: *Waiter, instance: ?*const protocol.InstanceId) !Observed {
        const reply = self.requests.observeCommandAt(self.paths, self.key, self.since, &self.buffer, self.until, instance) catch |err| {
            const timed_out = (err == error.TransferInactive or err == error.ResponseInactive) and nowNs(self.io) >= self.until;
            if (err == error.Cancelled or timed_out) return .{ .settled = self.later() };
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
                const unavailable = failure.status == 503 and protocol_reply.validHostUnavailable(self.buffer.slice());
                const moved = failure.status == 409 and failure.diagnostic.code.eql("host_instance_changed");
                if (!unavailable and !moved) return .{ .settled = .{ .failure = failure } };
                return .unavailable;
            },
        }
        return .pending;
    }

    /// Feeds one event to host_link, then runs every effect it asks for until none is left.
    fn step(self: *Waiter, first: host_link.Event) !void {
        var queue: [16]host_link.Event = undefined;
        var head: usize = 0;
        var tail: usize = 1;
        queue[0] = first;
        while (head < tail) : (head += 1) {
            var effects: host_link.Effects = .{};
            host_link.update(&self.link, queue[head], nowMs(self.io), &effects);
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
                const opened = line_client.open(self.paths.socket.slice(), instance, .background) catch {
                    return .{ .dialed = .{ .ticket = dial.ticket, .outcome = .unreachable_host } };
                };
                return .{ .dialed = .{ .ticket = dial.ticket, .outcome = switch (opened) {
                    .line => |line| blk: {
                        self.line = line;
                        break :blk .open;
                    },
                    .refused => |failure| .{ .refused = refusalOf(failure) },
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
            .read_host => |ticket| {
                const read = hostRead(self.io, self.paths, ticket);
                // `rui wait` never starts a Host, so a stopped one ends the wait the way a
                // plain read of it does: that read's transport failure goes to the caller.
                if (read.seen == .stopped) switch (try self.observe(null)) {
                    .settled => |result| {
                        self.result = result;
                        return null;
                    },
                    .pending, .unavailable => {},
                };
                return .{ .host_read = read };
            },
            // `rui wait` never starts a Host (start_available is false), so this cannot arrive.
            .start_host => return null,
        }
    }

    fn lineClosed(self: *Waiter) ?host_link.Event {
        if (self.line) |*line| line.close();
        self.line = null;
        return .{ .closed = self.line_ticket orelse return null };
    }

    /// Sleeps until the line has bytes, host_link's deadline, or 100 ms (to see a cancellation).
    fn waitForEvent(self: *Waiter) !void {
        const now = nowNs(self.io);
        var until = self.until;
        if (host_link.deadline(&self.link)) |ms| until = @min(until, @as(i128, ms) * std.time.ns_per_ms);
        const left_ms = @max(0, @divTrunc(until - now + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        const timeout: c_int = @intCast(@min(100, left_ms));
        var fds: [1]std.c.pollfd = .{.{ .fd = -1, .events = std.c.POLL.IN, .revents = 0 }};
        if (self.line) |*line| fds[0].fd = line.fd();
        const ready = std.c.poll(&fds, 1, timeout);
        switch (std.posix.errno(ready)) {
            .SUCCESS => {},
            .INTR => return,
            else => return error.PollFailed,
        }
        if (ready > 0 and self.line != null) return self.readLine();
        if (host_link.deadline(&self.link)) |ms| {
            if (nowMs(self.io) >= ms) try self.step(.tick);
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

fn refusalOf(failure: protocol_reply.ReadFailure) host_link.Refusal {
    if (failure.diagnostic.code.eql("line_capacity_exhausted")) return .capacity;
    if (failure.diagnostic.code.eql("host_instance_changed")) return .instance_changed;
    if (failure.status == 404) return .no_line_route;
    return .other;
}

fn hostRead(io: std.Io, paths: *const platform.Paths, ticket: host_link.Ticket) host_link.HostRead {
    const status = client.hostStatusAt(io, paths, null);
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
