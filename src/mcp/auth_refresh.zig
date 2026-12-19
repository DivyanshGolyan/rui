const std = @import("std");
const grant_http = @import("grant_http.zig");
const http = @import("http");
const grant = @import("../oauth/grant.zig");
const auth_file = @import("auth_file.zig");
const auth_record = @import("auth_record.zig");
const auth_machine = @import("auth_machine.zig");
const refresh_outcome = @import("refresh_outcome.zig");
const pages = @import("../os/pages.zig");

const response_limit = 64 * 1024;

const Room = struct {
    file: auth_file.Scratch,
    current: auth_record.Record,
    form: [8 * 1024]u8,
    authorization: [grant.max_authorization_bytes]u8,
    response: [response_limit]u8,
    arena: [response_limit]u8,
};

pub const Timeouts = struct { connect_ns: u64 = 15 * std.time.ns_per_s, total_ns: u64 = 60 * std.time.ns_per_s };

pub fn refresh(io: std.Io, path: []const u8, generation: u64, trust: http.Trust, proxy: ?http.Proxy, timeouts: Timeouts, now_seconds: i64) auth_machine.Ended {
    const mapped = pages.Mapped(Room).map() catch return .unknown;
    defer mapped.unmap();
    const room = mapped.value;
    _ = auth_file.change(path, &room.file, generation, .refresh_claimed, now_seconds) catch |err| return switch (refresh_outcome.afterRefusedChange(err, .claim)) {
        .report_current => current(path, room),
        .unknown => .unknown,
    };
    const claimed = generation + 1;
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    if (!claimedHere(record, claimed)) return current(path, room);
    room.current = record.*;
    return switch (refresh_outcome.settlement(send(io, room, trust, proxy, timeouts))) {
        .settle => |event| settle(path, room, claimed, event, now_seconds),
        .report_current => current(path, room),
        .refused => .refused,
    };
}

fn send(io: std.Io, room: *Room, trust: http.Trust, proxy: ?http.Proxy, timeouts: Timeouts) refresh_outcome.Delivery {
    const record = &room.current;
    const form = grant.refresh(record.client(), record.refresh_token.slice(), record.resource.slice(), &room.form, &room.authorization) catch return .unsent;
    var fields_buffer: [2]http.Field = undefined;
    const outcome = http.exchange(io, .{
        .url = record.token_endpoint.slice(),
        .fields = grant_http.formFields(form, &fields_buffer),
        .body = form.body,
        .response = &room.response,
        .trust = trust,
        .proxy = proxy,
        .connect_timeout_ns = timeouts.connect_ns,
        .total_timeout_ns = timeouts.total_ns,
    }) catch |err| return .afterError(err);
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    return switch (outcome) {
        .answered => |answer| .{ .answered = grant.readTokens(arena.allocator(), answer.status, answer.body) },
        .failed => |end| .cutShort(end.request_sent),
        .timed_out => |timed_out| .cutShort(timed_out.request_sent),
    };
}

fn settle(path: []const u8, room: *Room, claimed: u64, event: auth_record.Event, now_seconds: i64) auth_machine.Ended {
    _ = auth_file.change(path, &room.file, claimed, event, now_seconds) catch |err| return switch (refresh_outcome.afterRefusedChange(err, .settle)) {
        .report_current => current(path, room),
        .unknown => .unknown,
    };
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    return refresh_outcome.ended(event, auth_machine.Loaded.of(record));
}

fn claimedHere(record: *const auth_record.Record, claimed: u64) bool {
    return record.generation == claimed and record.state == .refresh_pending;
}

fn current(path: []const u8, room: *Room) auth_machine.Ended {
    const record = (auth_file.read(path, &room.file) catch return .unknown) orelse return .unknown;
    return .{ .unsent = auth_machine.Loaded.of(record) };
}

const Script = @import("test_server.zig");
const io_for_tests = std.Io.Threaded.global_single_threaded.io();

fn testRecord(token_endpoint: []const u8) !auth_record.Record {
    return auth_record.testing("access.one", "refresh-one", 0, token_endpoint);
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
        .{ .reply = null, .want = .unsent, .state = .ready, .access = "access.one" },
    }) |case| {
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

        const ended = refresh(io_for_tests, path, generation, .system, null, .{ .connect_ns = std.time.ns_per_s, .total_ns = 5 * std.time.ns_per_s }, 1_000);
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
    var fresh = try testRecord("http://127.0.0.1:1/token");
    _ = try auth_file.signIn(path, scratch, &fresh);
    const generation = (try auth_file.read(path, scratch)).?.generation;
    _ = try auth_file.change(path, scratch, generation, .refresh_claimed, 0);
    const ended = refresh(io_for_tests, path, generation, .system, null, .{}, 0);
    try std.testing.expectEqual(auth_record.State.refresh_pending, ended.unsent.state);

    var private = try tmp.dir.openDir(io_for_tests, "private", .{});
    defer private.close(io_for_tests);
    try private.writeFile(io_for_tests, .{ .sub_path = std.fs.path.basename(path), .data = "not a record\n" });
    try std.testing.expectEqual(auth_machine.Ended.unknown, refresh(io_for_tests, path, generation + 1, .system, null, .{}, 0));
}

test "MCP grant fields exclude prior authorization on a public form" {
    var buffer: [2]http.Field = undefined;
    const basic = grant_http.formFields(.{ .body = "", .authorization = "Basic synthetic" }, &buffer);
    try std.testing.expectEqual(2, basic.len);
    try std.testing.expectEqualStrings("authorization", basic[1].name);
    try std.testing.expectEqualStrings("Basic synthetic", basic[1].value);
    const public = grant_http.formFields(.{ .body = "", .authorization = null }, &buffer);
    try std.testing.expectEqual(1, public.len);
    try std.testing.expectEqualStrings("content-type", public[0].name);
    try std.testing.expectEqualStrings(grant.content_type, public[0].value);
}
