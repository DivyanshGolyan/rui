//! The browser's way back to a browser sign-in: the loopback listener and the
//! person's paste, waited on together. The sign-in that waits judges each
//! address that arrives, so this file knows nothing of any one sign-in.
const std = @import("std");
const authorize = @import("authorize.zig");

pub const max_connections = 8;
const wake_ms = 250;

/// Where the person can paste the address the browser ended on. `read` returns
/// null when nothing is ready and 0 when input ended.
pub const Paste = struct {
    fd: ?std.posix.fd_t = null,
    read: *const fn (buffer: []u8) ?usize,
};

/// A browser request to the listener; answered with a page once judged.
pub const Connection = struct {
    stream: ?std.Io.net.Stream = null,
    bytes: [authorize.max_request_line_bytes]u8 = undefined,
    len: usize = 0,

    fn close(self: *Connection, io: std.Io) void {
        if (self.stream) |stream| stream.close(io);
        self.stream = null;
        self.len = 0;
    }

    pub fn answer(self: *Connection, io: std.Io, reply: []const u8) void {
        if (self.stream) |stream| {
            var writer = stream.writer(io, &.{});
            writer.interface.writeAll(reply) catch {};
        }
        self.close(io);
    }
};

/// Holds what the browser and the person sent; it may carry a sign-in code, so
/// its owner keeps it off the stack and wipes it.
pub const Room = struct {
    connections: [max_connections]Connection = undefined,
    paste: [authorize.max_request_line_bytes]u8 = undefined,
    paste_len: usize = 0,

    pub fn open(self: *Room) void {
        self.paste_len = 0;
        for (&self.connections) |*connection| connection.* = .{};
    }

    pub fn close(self: *Room, io: std.Io) void {
        for (&self.connections) |*connection| connection.close(io);
    }
};

/// The target of a GET once its request line has ended, or null while it may still come.
pub fn requestTarget(received: []const u8) error{NotCallbackAddress}!?[]const u8 {
    const end = std.mem.indexOf(u8, received, "\r\n") orelse {
        if (received.len >= authorize.max_request_line_bytes) return error.NotCallbackAddress;
        return null;
    };
    var words = std.mem.splitScalar(u8, received[0..end], ' ');
    const method = words.next().?;
    const target = words.next() orelse return error.NotCallbackAddress;
    const version = words.next() orelse return error.NotCallbackAddress;
    if (!std.mem.eql(u8, method, "GET") or words.next() != null or !std.mem.startsWith(u8, version, "HTTP/1.") or target.len == 0)
        return error.NotCallbackAddress;
    return target;
}

pub const page_signed_in = page("200 OK", "Signed in. You can close this tab.\n");
pub const page_failed = page("400 Bad Request", "Sign-in did not finish. Go back to Rui.\n");
pub const page_not_found = page("404 Not Found", "Not found.\n");

fn page(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body });
}

/// Listens on the first of `ports` that is free; 0 asks for any port.
pub fn listen(io: std.Io, ports: []const u16) ?std.Io.net.Server {
    for (ports) |port| {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        if (address.listen(io, .{})) |server| return server else |_| {}
    }
    return null;
}

pub const Arrived = union(enum) {
    /// The browser brought the address: answer it with a page once the sign-in ends.
    browser: *Connection,
    pasted,
    timed_out,
    /// Input ended and nothing listens, so no address can arrive.
    no_answer_source,
};

/// Waits up to `wait_ns` for the address that ends the sign-in. `judge.take(received)`
/// says whether `received` (a request target or a pasted line) is it: false
/// leaves the wait going, and an error ends it (the browser is shown that the
/// sign-in failed). `judge.stray()` hears of a pasted line that was not it.
pub fn wait(io: std.Io, room: *Room, listener: ?*std.Io.net.Server, paste: Paste, cancelled: *const fn () bool, wait_ns: i96, judge: anytype) !Arrived {
    var paste_open = true;
    const started = std.Io.Clock.Timestamp.now(io, .boot);
    const Source = union(enum) { listener, paste, connection: usize };
    while (true) {
        if (cancelled()) return error.LoginInterrupted;
        if (started.durationTo(std.Io.Clock.Timestamp.now(io, .boot)).raw.nanoseconds >= wait_ns) return .timed_out;
        var fds: [2 + max_connections]std.posix.pollfd = undefined;
        var sources: [fds.len]Source = undefined;
        var count: usize = 0;
        if (listener) |server| {
            fds[count] = .{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 };
            sources[count] = .listener;
            count += 1;
        }
        const unpolled_paste = paste_open and paste.fd == null;
        if (paste_open) if (paste.fd) |fd| {
            fds[count] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            sources[count] = .paste;
            count += 1;
        };
        for (&room.connections, 0..) |*connection, index| if (connection.stream) |stream| {
            fds[count] = .{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 };
            sources[count] = .{ .connection = index };
            count += 1;
        };
        if (count == 0 and !unpolled_paste) return .no_answer_source;
        const ready = try std.posix.poll(fds[0..count], wake_ms);
        if (unpolled_paste and try readPaste(room, paste, &paste_open, judge)) return .pasted;
        if (ready == 0) continue;
        for (fds[0..count], sources[0..count]) |fd, source| {
            if (fd.revents == 0) continue;
            switch (source) {
                .listener => {
                    const stream = listener.?.accept(io) catch continue;
                    for (&room.connections) |*connection| {
                        if (connection.stream == null) {
                            connection.stream = stream;
                            connection.len = 0;
                            break;
                        }
                    } else stream.close(io);
                },
                .paste => if (try readPaste(room, paste, &paste_open, judge)) return .pasted,
                .connection => |index| {
                    const connection = &room.connections[index];
                    const read = std.posix.read(fd.fd, connection.bytes[connection.len..]) catch 0;
                    if (read == 0) {
                        connection.close(io);
                        continue;
                    }
                    connection.len += read;
                    const target = requestTarget(connection.bytes[0..connection.len]) catch {
                        connection.answer(io, page_not_found);
                        continue;
                    } orelse continue;
                    const taken = judge.take(target) catch |err| {
                        connection.answer(io, page_failed);
                        return err;
                    };
                    if (taken) return .{ .browser = connection };
                    connection.answer(io, page_not_found);
                },
            }
        }
    }
}

fn readPaste(room: *Room, paste: Paste, open: *bool, judge: anytype) !bool {
    const read = paste.read(room.paste[room.paste_len..]) orelse return false;
    if (read == 0) open.* = false;
    room.paste_len += read;
    const pasted = try takeLines(room, !open.*, judge);
    if (pasted.taken) return true;
    if (pasted.strays != 0) try judge.stray();
    return false;
}

const Pasted = struct { taken: bool = false, strays: usize = 0 };

/// Judges each whole pasted line; a line still being typed waits for its end.
fn takeLines(room: *Room, ended: bool, judge: anytype) !Pasted {
    var pasted: Pasted = .{};
    while (room.paste_len != 0) {
        const end = std.mem.indexOfScalar(u8, room.paste[0..room.paste_len], '\n') orelse
            if (ended or room.paste_len == room.paste.len) room.paste_len else return pasted;
        const line = std.mem.trim(u8, room.paste[0..end], " \t\r");
        if (line.len != 0) {
            if (try judge.take(line)) {
                pasted.taken = true;
                return pasted;
            }
            pasted.strays += 1;
        }
        const consumed = @min(end + 1, room.paste_len);
        std.crypto.secureZero(u8, room.paste[0..consumed]);
        std.mem.copyForwards(u8, room.paste[0 .. room.paste_len - consumed], room.paste[consumed..room.paste_len]);
        room.paste_len -= consumed;
    }
    return pasted;
}

/// Takes text holding "ok", refuses text holding "bad", and counts strays.
const TestJudge = struct {
    taken: [64]u8 = undefined,
    taken_len: usize = 0,
    strays: usize = 0,

    pub fn take(self: *TestJudge, received: []const u8) !bool {
        if (std.mem.indexOf(u8, received, "bad") != null) return error.StateMismatch;
        if (std.mem.indexOf(u8, received, "ok") == null) return false;
        @memcpy(self.taken[0..received.len], received);
        self.taken_len = received.len;
        return true;
    }

    pub fn stray(self: *TestJudge) !void {
        self.strays += 1;
    }
};

test "pasted lines are judged whole, and a line that is not the address leaves the wait going" {
    var room: Room = .{};
    room.open();
    var judge: TestJudge = .{};
    const typed = "\n  \nhello\nok answer\r\n";
    @memcpy(room.paste[0..typed.len], typed);
    room.paste_len = typed.len;
    try std.testing.expectEqual(Pasted{ .taken = true, .strays = 1 }, try takeLines(&room, false, &judge));
    try std.testing.expectEqualStrings("ok answer", judge.taken[0..judge.taken_len]);

    const unfinished = "ok again";
    @memcpy(room.paste[0..unfinished.len], unfinished);
    room.paste_len = unfinished.len;
    try std.testing.expectEqual(Pasted{}, try takeLines(&room, false, &judge));
    try std.testing.expectEqual(unfinished.len, room.paste_len);
    try std.testing.expectEqual(Pasted{ .taken = true }, try takeLines(&room, true, &judge));

    const strays = "one\ntwo\n";
    @memcpy(room.paste[0..strays.len], strays);
    room.paste_len = strays.len;
    try std.testing.expectEqual(Pasted{ .strays = 2 }, try takeLines(&room, false, &judge));
    try std.testing.expectEqual(@as(usize, 0), room.paste_len);

    const refused = "bad answer\n";
    @memcpy(room.paste[0..refused.len], refused);
    room.paste_len = refused.len;
    try std.testing.expectError(error.StateMismatch, takeLines(&room, false, &judge));
}

const TestPaste = struct {
    var ended: bool = false;

    fn read(_: []u8) ?usize {
        return if (ended) 0 else null;
    }

    fn never() bool {
        return false;
    }
};

test "the wait ends when its time is up or no source is left to answer" {
    var room: Room = .{};
    room.open();
    var judge: TestJudge = .{};
    TestPaste.ended = false;
    try std.testing.expectEqual(Arrived.timed_out, try wait(std.testing.io, &room, null, .{ .read = TestPaste.read }, TestPaste.never, 0, &judge));
    TestPaste.ended = true;
    try std.testing.expectEqual(Arrived.no_answer_source, try wait(std.testing.io, &room, null, .{ .read = TestPaste.read }, TestPaste.never, std.time.ns_per_min, &judge));
}

test "a browser request is judged by its target and answered by what the judge said" {
    const io = std.testing.io;
    var listener = listen(io, &.{0}) orelse return error.SkipZigTest;
    defer listener.deinit(io);
    var room: Room = .{};
    room.open();
    defer room.close(io);
    var judge: TestJudge = .{};
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(listener.socket.address.getPort()) };

    var stray = try address.connect(io, .{ .mode = .stream });
    defer stray.close(io);
    var stray_writer = stray.writer(io, &.{});
    try stray_writer.interface.writeAll("GET /favicon.ico HTTP/1.1\r\n\r\n");
    var browser = try address.connect(io, .{ .mode = .stream });
    defer browser.close(io);
    var browser_writer = browser.writer(io, &.{});
    try browser_writer.interface.writeAll("GET /ok?code=c HTTP/1.1\r\n\r\n");

    TestPaste.ended = false;
    const arrived = try wait(io, &room, &listener, .{ .read = TestPaste.read }, TestPaste.never, std.time.ns_per_min, &judge);
    try std.testing.expectEqualStrings("/ok?code=c", judge.taken[0..judge.taken_len]);
    arrived.browser.answer(io, page_signed_in);
    var answered: [256]u8 = undefined;
    var reader = browser.reader(io, &answered);
    try std.testing.expect(std.mem.startsWith(u8, try reader.interface.peekGreedy(1), "HTTP/1.1 200"));
}

test "the listener reads a GET's target once its request line ends" {
    try std.testing.expectEqualStrings("/auth/callback?code=c", (try requestTarget("GET /auth/callback?code=c HTTP/1.1\r\nHost: 127.0.0.1\r\n")).?);
    try std.testing.expectEqualStrings("/favicon.ico", (try requestTarget("GET /favicon.ico HTTP/1.0\r\n")).?);
    for ([_][]const u8{ "", "GET /auth/callback?code=c HTTP/1.1", "GET /auth/callback?code=c HTTP/1.1\r" }) |partial|
        try std.testing.expectEqual(@as(?[]const u8, null), try requestTarget(partial));
    for ([_][]const u8{
        "POST /auth/callback HTTP/1.1\r\n",
        "GET /auth/callback\r\n",
        "GET  HTTP/1.1\r\n",
        "GET /a b HTTP/1.1\r\n",
        "GET /auth/callback HTTP/2\r\n",
        "\r\n",
    }) |refused| try std.testing.expectError(error.NotCallbackAddress, requestTarget(refused));
    const endless: [authorize.max_request_line_bytes]u8 = @splat('a');
    try std.testing.expectEqual(@as(?[]const u8, null), try requestTarget(endless[0 .. endless.len - 1]));
    try std.testing.expectError(error.NotCallbackAddress, requestTarget(&endless));
}

test "the listener's pages are one plain line each" {
    for ([_][]const u8{ page_signed_in, page_failed, page_not_found }) |answer| {
        const head_end = std.mem.indexOf(u8, answer, "\r\n\r\n").? + 4;
        const body = answer[head_end..];
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\n"));
        try std.testing.expect(std.mem.endsWith(u8, body, "\n"));
        var length: [32]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, answer[0..head_end], try std.fmt.bufPrint(&length, "Content-Length: {d}\r\n", .{body.len})) != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "terminal") == null);
    }
}
