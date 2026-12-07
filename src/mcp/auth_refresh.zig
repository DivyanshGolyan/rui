//! Refreshes one MCP server's sign-in, blocking, off the Host's loop: claim the
//! refresh in the record file, send the refresh token to the server's token
//! endpoint, and store the answer. What happened is told as `auth_machine.Ended`.
const std = @import("std");
const http = @import("http");
const grant = @import("../oauth/grant.zig");
const auth_file = @import("auth_file.zig");
const auth_record = @import("auth_record.zig");
const auth_machine = @import("auth_machine.zig");

const response_limit = 64 * 1024;

/// Everything one refresh needs; large, so the caller keeps it off the stack.
pub const Room = struct {
    file: auth_file.Scratch,
    current: auth_record.Record,
    form: [8 * 1024]u8,
    authorization: [grant.max_authorization_bytes]u8,
    response: [response_limit]u8,
    arena: [response_limit]u8,

    fn wipe(self: *Room) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

pub const Timeouts = struct { connect_ns: u64 = 15 * std.time.ns_per_s, total_ns: u64 = 60 * std.time.ns_per_s };

/// Refreshes the record at `path` if it is still `generation`. `trust` and
/// `proxy` are the Host's, as for the server's own requests.
pub fn refresh(io: std.Io, path: []const u8, generation: u64, room: *Room, trust: http.Trust, proxy: ?http.Proxy, timeouts: Timeouts, now_seconds: i64) auth_machine.Ended {
    defer room.wipe();
    _ = auth_file.change(path, &room.file, generation, .refresh_claimed, now_seconds) catch |err| return switch (err) {
        // Another Host's claim, a newer sign-in, or a sign-out: read what is there.
        error.Superseded, error.RefreshRequiresSignIn, error.SignedOut => current(path, room),
        else => .unknown,
    };
    const claimed = generation + 1;
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    // Only the record this call claimed: a sign-in may have replaced it since, and
    // its refresh token is not ours to spend.
    if (record.generation != claimed or record.state != .refresh_pending) return current(path, room);
    room.current = record.*;
    const sent = send(io, room, trust, proxy, timeouts) orelse
        return settle(path, room, claimed, .refresh_rolled_back, now_seconds);
    const answer = sent orelse return current(path, room);
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const tokens = grant.readTokens(arena.allocator(), answer.status, answer.body) catch |err| return switch (err) {
        // The server could not take the request: the refresh token is unspent.
        error.Unavailable => settle(path, room, claimed, .refresh_rolled_back, now_seconds),
        // Refused, or an answer that may have spent the refresh token: only a new
        // sign-in can help, and the claim stays so no Host retries it.
        error.InvalidGrant, error.InvalidClient, error.Refused, error.InvalidAnswer, error.OutOfMemory => .refused,
    };
    return settle(path, room, claimed, .{ .refreshed = tokens }, now_seconds);
}

const Answer = struct { status: u16, body: []const u8 };
const unsent: ??Answer = null;
const no_answer: ??Answer = @as(?Answer, null);

/// Null when the request never left; an inner null when it may have reached the
/// server but no answer came, so the refresh token may be spent.
fn send(io: std.Io, room: *Room, trust: http.Trust, proxy: ?http.Proxy, timeouts: Timeouts) ??Answer {
    const record = &room.current;
    const form = grant.refresh(record.client(), record.refresh_token.slice(), record.resource.slice(), &room.form, &room.authorization) catch return unsent;
    var fields_buffer: [2]http.Field = undefined;
    fields_buffer[0] = .{ .name = "content-type", .value = grant.content_type };
    var fields: []const http.Field = fields_buffer[0..1];
    if (form.authorization) |value| {
        fields_buffer[1] = .{ .name = "authorization", .value = value };
        fields = fields_buffer[0..2];
    }
    const outcome = http.exchange(io, .{
        .url = record.token_endpoint.slice(),
        .fields = fields,
        .body = form.body,
        .response = &room.response,
        .trust = trust,
        .proxy = proxy,
        .connect_timeout_ns = timeouts.connect_ns,
        .total_timeout_ns = timeouts.total_ns,
    }) catch |err| switch (err) {
        // Interrupted while driving: the request may have left.
        error.Interrupted, error.PollFailed => return no_answer,
        else => return unsent,
    };
    return switch (outcome) {
        .answered => |answer| .{ .status = answer.status, .body = answer.body },
        .failed => |end| if (end.request_sent) no_answer else unsent,
        .timed_out => |timed_out| if (timed_out.request_sent) no_answer else unsent,
    };
}

fn settle(path: []const u8, room: *Room, claimed: u64, event: auth_record.Event, now_seconds: i64) auth_machine.Ended {
    _ = auth_file.change(path, &room.file, claimed, event, now_seconds) catch |err| return switch (err) {
        error.Superseded, error.RefreshRequiresSignIn, error.SignedOut, error.NotSignedIn => current(path, room),
        else => .unknown,
    };
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    const loaded = auth_machine.Loaded.of(record);
    return switch (event) {
        .refreshed => .{ .refreshed = loaded },
        else => .{ .unsent = loaded },
    };
}

/// The record as it stands, for a refresh that did not change it.
fn current(path: []const u8, room: *Room) auth_machine.Ended {
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    return .{ .unsent = auth_machine.Loaded.of(record) };
}

const Script = @import("test_server.zig");
const io_for_tests = std.Io.Threaded.global_single_threaded.io();

fn testRecord(token_endpoint: []const u8) !auth_record.Record {
    var record: auth_record.Record = .{ .generation = 0 };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set(token_endpoint);
    try record.access_token.set("access.one");
    try record.refresh_token.set("refresh-one");
    return record;
}

fn testPath(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    var private = try tmp.dir.createDirPathOpen(io_for_tests, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io_for_tests);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io_for_tests, &root);
    return std.fmt.bufPrint(buffer, "{s}/private/mcp-test", .{root[0..len]});
}

test "a refresh stores the server's new tokens, rolls back when unsent, and keeps the claim when refused" {
    const gpa = std.testing.allocator;
    const room = try gpa.create(Room);
    defer gpa.destroy(room);
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, &path_buffer);

    const Case = struct { reply: ?[]const u8, want: std.meta.Tag(auth_machine.Ended), state: auth_record.State, access: []const u8 };
    for ([_]Case{
        .{ .reply = Script.jsonReply("{\"access_token\":\"access.two\",\"token_type\":\"Bearer\",\"expires_in\":60}"), .want = .refreshed, .state = .ready, .access = "access.two" },
        .{ .reply = "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n", .want = .unsent, .state = .ready, .access = "access.one" },
        .{ .reply = "HTTP/1.1 400 Bad\r\nContent-Type: application/json\r\nContent-Length: 25\r\n\r\n{\"error\":\"invalid_grant\"}", .want = .refused, .state = .refresh_pending, .access = "access.one" },
        .{ .reply = "HTTP/1.1 429 Slow\r\nContent-Length: 0\r\n\r\n", .want = .unsent, .state = .ready, .access = "access.one" },
        .{ .reply = Script.jsonReply("{\"access_token\":\"\",\"token_type\":\"Bearer\"}"), .want = .refused, .state = .refresh_pending, .access = "access.one" },
        .{ .reply = null, .want = .unsent, .state = .ready, .access = "access.one" },
    }) |case| {
        // The first connection is http.exchange's HTTP/2 prior-knowledge try, which
        // the HTTP/1.1 answer turns down; the second carries the request.
        const again = [_][]const u8{case.reply orelse ""};
        var script: Script = .{ .reply = case.reply orelse "", .more = if (case.reply != null) &again else &.{} };
        var url_buffer: [64]u8 = undefined;
        const url = if (case.reply != null) url: {
            try script.start();
            break :url try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/token", .{script.port});
        } else "http://127.0.0.1:1/token";
        defer if (case.reply != null) script.stop();
        var fresh = try testRecord(url);
        _ = try auth_file.signIn(path, scratch, &fresh);
        const generation = (try auth_file.read(path, scratch)).?.generation;

        const ended = refresh(io_for_tests, path, generation, room, .system, null, .{ .connect_ns = std.time.ns_per_s, .total_ns = 5 * std.time.ns_per_s }, 1_000);
        try std.testing.expectEqual(case.want, std.meta.activeTag(ended));
        const stored = (try auth_file.read(path, scratch)).?;
        try std.testing.expectEqual(case.state, stored.state);
        try std.testing.expectEqualStrings(case.access, stored.access_token.slice());
        try std.testing.expectEqualStrings("refresh-one", stored.refresh_token.slice());
        if (case.want == .refreshed) {
            try std.testing.expect(stored.refreshed);
            try std.testing.expectEqual(@as(i64, 1_060), stored.expires_at);
            try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "grant_type=refresh_token") != null);
            try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "refresh_token=refresh-one") != null);
        }
        if (case.want != .refused) try std.testing.expectEqual(generation + 2, stored.generation);
    }
    // A record already claimed by another Host is not claimed again.
    var fresh = try testRecord("http://127.0.0.1:1/token");
    _ = try auth_file.signIn(path, scratch, &fresh);
    const generation = (try auth_file.read(path, scratch)).?.generation;
    _ = try auth_file.change(path, scratch, generation, .refresh_claimed, 0);
    const ended = refresh(io_for_tests, path, generation, room, .system, null, .{}, 0);
    try std.testing.expectEqual(auth_record.State.refresh_pending, ended.unsent.state);

    // A file this Host cannot read is a local failure, never the server's refusal.
    var private = try tmp.dir.openDir(io_for_tests, "private", .{});
    defer private.close(io_for_tests);
    try private.writeFile(io_for_tests, .{ .sub_path = std.fs.path.basename(path), .data = "not a record\n" });
    try std.testing.expectEqual(auth_machine.Ended.unknown, refresh(io_for_tests, path, generation + 1, room, .system, null, .{}, 0));
}
