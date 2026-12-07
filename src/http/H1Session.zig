const std = @import("std");
const http1 = @import("http1");
const http = @import("http.zig");
const policy = @import("policy.zig");
const Record = @import("Stream.zig");
const Origin = @import("Origin.zig");
const Env = @import("Env.zig");
const Wire = @import("Wire.zig");
const H1Session = @This();

env: *const Env = undefined,
inbox: []u8 = &.{},
held: usize = 0,
parser: http1.Parser = .{},
record: ?*Record = null,
request: []u8 = &.{},
request_sent: usize = 0,
fields: std.ArrayList(http.Field) = .empty,
reusable: bool = false,
cancelled: bool = false,
facts: Env.Report = .{},

pub fn start(self: *H1Session, env: *const Env, _: *Wire) Env.Report {
    self.env = env;
    self.inbox = env.allocator.alloc(u8, http1.Parser.max_head_bytes) catch return .{ .failure = .local_failure };
    return .{ .learned = .http1 };
}

pub fn submit(self: *H1Session, record: *Record, origin: *const Origin, path: []const u8) ?i32 {
    std.debug.assert(self.record == null);
    self.request = serialize(self.env.allocator, record, origin, path, self.env.http1_reuse) catch return null;
    self.record = record;
    return 1;
}

fn serialize(allocator: std.mem.Allocator, record: *const Record, origin: *const Origin, path: []const u8, reuse: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{s} {s} HTTP/1.1\r\nhost: {s}\r\n", .{ if (record.flags.get) "GET" else "POST", path, origin.authority });
    if (!record.flags.get) try writer.print("content-length: {d}\r\n", .{record.body_length});
    try writer.writeAll("accept-encoding: identity\r\n");
    if (!reuse) try writer.writeAll("connection: close\r\n");
    var entries = record.fieldEntries();
    while (entries.next()) |entry| try writer.print("{s}: {s}\r\n", .{ entry.name, entry.value });
    try writer.writeAll("\r\n");
    return out.toOwnedSlice();
}

pub fn send(self: *H1Session, wire: *Wire) Env.Report {
    const record = self.record orelse return self.finish(.drained, null);
    while (self.request_sent < self.request.len) {
        // Set before the first byte leaves: from then on the peer may act on the request, so it must not be replayed.
        if (self.request_sent == 0) _ = record.apply(.request_sent);
        switch (wire.writeSome(self.request[self.request_sent..])) {
            .bytes => |count| self.request_sent += count,
            .again => return self.finish(.drained, null),
            .closed => return self.finish(.drained, .connection_lost),
        }
    }
    self.dropRequest();
    while (record.body_offset < record.body_length) {
        const remaining: usize = @intCast(record.body_length - record.body_offset);
        const chunk = self.bodyChunk(record, remaining) orelse {
            self.endOpen(record, .body_failed);
            return self.finish(.drained, .local_failure);
        };
        switch (wire.writeSome(chunk)) {
            .bytes => |count| _ = record.apply(.{ .body_advanced = count }),
            .again => return self.finish(.drained, null),
            .closed => return self.finish(.drained, .connection_lost),
        }
    }
    if (!record.flags.body_done and record.apply(.body_done).retire_body) self.retireBody(record);
    return self.finish(.drained, null);
}

fn bodyChunk(self: *H1Session, record: *Record, remaining: usize) ?[]const u8 {
    if (record.flags.body_is_bytes) {
        const bytes: [*]const u8 = @ptrFromInt(record.body_source);
        return bytes[@intCast(record.body_offset)..][0..remaining];
    }
    const buffer = self.env.scratch.read_buffer[0..@min(remaining, self.env.scratch.read_buffer.len)];
    while (true) {
        const read = std.c.pread(@intCast(record.body_source), buffer.ptr, buffer.len, @intCast(record.body_offset));
        if (read > 0) return buffer[0..@intCast(read)];
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        return null;
    }
}

pub fn receive(self: *H1Session, wire: *Wire) Env.Report {
    var total: usize = 0;
    while (total < http.read_allowance_bytes) {
        const room = self.inbox[self.held..];
        if (room.len == 0) return self.finish(.drained, .protocol_error);
        const count = switch (wire.readSome(room)) {
            .bytes => |bytes| bytes,
            .again => return self.finish(.drained, null),
            .closed => return self.peerClosed(),
        };
        total += count;
        if (self.cancelled) continue;
        self.held += count;
        if (self.parseInbox()) |cause| return self.finish(.drained, cause);
    }
    return self.finish(.capped, null);
}

fn parseInbox(self: *H1Session) ?policy.Cause {
    var offset: usize = 0;
    defer self.keepUnparsed(offset);
    while (true) {
        const step = self.parser.next(self.inbox[offset..self.held]) catch |err| return responseFault(err);
        offset += step.used;
        const cause: ?policy.Cause = switch (step.event) {
            // Framing bytes consumed without an event: the inbox may already hold the next event.
            .more => if (step.used == 0) return null else continue,
            .head => |head| self.onHead(head),
            .body => |bytes| self.onBody(bytes),
            .end => {
                const cause = self.onEnd(offset < self.held);
                offset = self.held;
                self.parser = .{};
                return cause;
            },
        };
        if (cause) |failure| return failure;
    }
}

fn keepUnparsed(self: *H1Session, offset: usize) void {
    const rest = self.held - offset;
    std.mem.copyForwards(u8, self.inbox[0..rest], self.inbox[offset..self.held]);
    self.held = rest;
}

fn onHead(self: *H1Session, head: http1.Parser.Head) ?policy.Cause {
    const record = self.record orelse return .protocol_error;
    self.responseStarted(record);
    self.reusable = head.reusable();
    self.fields.clearRetainingCapacity();
    var lines = head.fieldLines();
    while (lines.next()) |line| {
        const name: []u8 = @constCast(line.name);
        for (name) |*byte| byte.* = std.ascii.toLower(byte.*);
        self.fields.append(self.env.allocator, .{ .name = name, .value = line.value }) catch return self.refuse(record, .local_failure);
    }
    const kind = record.apply(.{ .status = head.status }).head.?;
    const port = self.env.streams;
    const refused = port.head(port.context, record, .{
        .kind = kind,
        .status = head.status,
        .fields = self.fields.items,
    });
    self.fields.clearRetainingCapacity();
    if (refused) |cause| return self.refuse(record, cause);
    return null;
}

fn onBody(self: *H1Session, bytes: []const u8) ?policy.Cause {
    const record = self.record orelse return .protocol_error;
    var iovecs = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const port = self.env.streams;
    if (port.deliver(port.context, record, &iovecs, bytes.len)) |cause| return self.refuse(record, cause);
    return null;
}

fn onEnd(self: *H1Session, trailing: bool) ?policy.Cause {
    const record = self.record orelse return .protocol_error;
    // The whole request must be sent, and no byte of the next response may already sit behind this one.
    self.complete(record, reuseAfter(.{
        .head_reusable = self.reusable and self.env.http1_reuse,
        .request_sent = record.flags.body_done,
        .trailing_bytes = trailing,
    }));
    return null;
}

fn complete(self: *H1Session, record: *Record, reusable: bool) void {
    _ = record.apply(.end_stream);
    self.settle(record, policy.streamClosed(.no_error, record.facts()));
    self.record = null;
    self.dropRequest();
    self.facts.drain = !reusable;
}

fn peerClosed(self: *H1Session) Env.Report {
    _ = self.parser.finish() catch return self.finish(.drained, .connection_lost);
    if (self.record) |record| self.complete(record, false);
    return self.finish(.drained, .connection_lost);
}

fn refuse(self: *H1Session, record: *Record, cause: policy.Cause) policy.Cause {
    self.endOpen(record, cause);
    return .local_failure;
}

fn finish(self: *H1Session, outcome: Env.Outcome, failure: ?policy.Cause) Env.Report {
    var report = self.facts;
    self.facts = .{};
    report.outcome = outcome;
    report.failure = failure;
    return report;
}

pub fn ping(_: *H1Session) bool {
    return false;
}

pub fn wantsWrite(self: *const H1Session) bool {
    return if (self.record) |record| !record.flags.body_done else false;
}

pub fn inFlight(self: *const H1Session) u32 {
    return if (self.record == null) 0 else 1;
}

pub fn maxStreams(_: *const H1Session) u32 {
    return 1;
}

pub fn lostWith(_: *const H1Session, cause: policy.Cause) policy.Lost {
    return .{ .cause = cause, .goaway_last_stream_id = null };
}

pub fn detach(self: *H1Session, record: *Record) Env.Report {
    if (self.record != record) return .{};
    self.record = null;
    self.dropRequest();
    self.cancelled = true;
    return .{ .drain = true };
}

fn endOpen(self: *H1Session, record: *Record, cause: policy.Cause) void {
    _ = self.detach(record);
    self.settle(record, .{ .end = cause });
}

fn settle(self: *H1Session, record: *Record, outcome: policy.Settle) void {
    const port = self.env.streams;
    port.settle(port.context, record, outcome);
}

fn responseStarted(self: *H1Session, record: *Record) void {
    const effect = record.apply(.response_started);
    if (!effect.changed) return;
    record.releaseFields(self.env.allocator);
    if (effect.retire_body) self.retireBody(record);
}

fn retireBody(self: *H1Session, record: *Record) void {
    const port = self.env.streams;
    port.retireBody(port.context, record);
}

fn dropRequest(self: *H1Session) void {
    std.crypto.secureZero(u8, self.request);
    self.env.allocator.free(self.request);
    self.request = &.{};
    self.request_sent = 0;
}

fn responseFault(err: http1.Parser.Error) policy.Cause {
    return switch (err) {
        error.HeadTooLarge => .rejected_headers,
        error.TruncatedResponse => .connection_lost,
        else => .protocol_error,
    };
}

const ReuseFacts = struct {
    head_reusable: bool,
    request_sent: bool,
    trailing_bytes: bool,
};

fn reuseAfter(facts: ReuseFacts) bool {
    return facts.head_reusable and facts.request_sent and !facts.trailing_bytes;
}

pub fn close(self: *H1Session, _: *Wire, _: bool) void {
    self.dropRequest();
    self.env.allocator.free(self.inbox);
    self.fields.deinit(self.env.allocator);
}

test "a parser error ends a response with the cause its kind names" {
    const Row = struct { err: http1.Parser.Error, cause: policy.Cause };
    const rows = [_]Row{
        .{ .err = error.InvalidHead, .cause = .protocol_error },
        .{ .err = error.HeadTooLarge, .cause = .rejected_headers },
        .{ .err = error.InvalidFraming, .cause = .protocol_error },
        .{ .err = error.InvalidChunk, .cause = .protocol_error },
        .{ .err = error.LineTooLarge, .cause = .protocol_error },
        .{ .err = error.UnexpectedUpgrade, .cause = .protocol_error },
        .{ .err = error.TruncatedResponse, .cause = .connection_lost },
    };
    try std.testing.expectEqual(@typeInfo(http1.Parser.Error).error_set.error_names.?.len, rows.len);
    for (rows) |row| try std.testing.expectEqual(row.cause, responseFault(row.err));
}

test "a connection is reused only when head, request and inbox all allow it" {
    const Row = struct { head_reusable: bool, request_sent: bool, trailing_bytes: bool, want: bool };
    const rows = [_]Row{
        .{ .head_reusable = true, .request_sent = true, .trailing_bytes = false, .want = true },
        .{ .head_reusable = false, .request_sent = true, .trailing_bytes = false, .want = false },
        .{ .head_reusable = true, .request_sent = false, .trailing_bytes = false, .want = false },
        .{ .head_reusable = true, .request_sent = true, .trailing_bytes = true, .want = false },
        .{ .head_reusable = false, .request_sent = false, .trailing_bytes = false, .want = false },
        .{ .head_reusable = false, .request_sent = true, .trailing_bytes = true, .want = false },
        .{ .head_reusable = true, .request_sent = false, .trailing_bytes = true, .want = false },
        .{ .head_reusable = false, .request_sent = false, .trailing_bytes = true, .want = false },
    };
    for (rows) |row| {
        const facts: ReuseFacts = .{ .head_reusable = row.head_reusable, .request_sent = row.request_sent, .trailing_bytes = row.trailing_bytes };
        try std.testing.expectEqual(row.want, reuseAfter(facts));
    }
}
