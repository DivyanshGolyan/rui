const std = @import("std");
const Connection = @import("Connection.zig");
const reply = @import("reply.zig");
const testing = std.testing;
const c = std.c;

const environment = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
const message = @import("message.zig");
const test_client: message.Client = .{ .name = "rui", .version = "test" };
const read_probe =
    \\IFS= read -r probe || exit 11
    \\case "$probe" in
    \\  *'"id":1,"method":"server/discover"'*'"io.modelcontextprotocol/protocolVersion":"2026-07-28"'*) ;;
    \\  *) exit 12 ;;
    \\esac
    \\
;
const discover_response =
    \\printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{},"ttlMs":0,"cacheScope":"private"}}'
    \\
;
pub const probe_script = read_probe ++ discover_response;

const caller: message.Caller = .{ .session_id = "child", .parent_session_id = null, .root_session_id = "root", .turn_id = "turn" };

pub fn begin(script: [:0]const u8, cwd: ?[*:0]const u8, generation: u64) !*Connection {
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    return Connection.start(testing.allocator, .{
        .generation = generation,
        .argv = &argv,
        .envp = &environment,
        .cwd = cwd,
        .client = test_client,
    }, 0);
}

fn waitForPipe(connection: *Connection) !void {
    var fds = connection.pollfds();
    while (true) {
        const count = c.poll(&fds, fds.len, 10_000);
        if (count > 0) return;
        if (count < 0 and std.posix.errno(count) == .INTR) continue;
        return error.FixtureWatchdog;
    }
}

pub fn ready(connection: *Connection) !void {
    while (true) {
        connection.step(0);
        switch (connection.state()) {
            .ready => return,
            .closed => |why| {
                std.debug.print("Discovery closed: {s}\n", .{@tagName(why)});
                return error.DiscoveryClosed;
            },
            .probing => try waitForPipe(connection),
        }
    }
}

fn take(connection: *Connection, ticket: Connection.Ticket) !Connection.Completion {
    while (true) {
        connection.step(0);
        if (connection.take(ticket)) |done| return done;
        try testing.expect(connection.state() != .closed);
        try waitForPipe(connection);
    }
}

fn takeNotice(connection: *Connection, ticket: Connection.Ticket) !Connection.Notice {
    while (true) {
        connection.step(0);
        if (connection.takeNotice(ticket)) |notice| return notice;
        try testing.expect(connection.state() != .closed);
        try waitForPipe(connection);
    }
}

fn queueCall(connection: *Connection, args: []const u8) !Connection.Ticket {
    return connection.queue(.{ .call = .{ .name = "hello", .arguments = args, .caller = caller } });
}

fn dispatch(connection: *Connection, ticket: Connection.Ticket) !void {
    while (true) switch (connection.advanceCall(ticket, 0)) {
        .blocked => try waitForPipe(connection),
        .pending => {},
        .sent => return,
        .ended => return error.CallEndedBeforeDispatch,
    };
}

pub fn expectReply(connection: *Connection, ticket: Connection.Ticket, expected: []const u8) !void {
    var completion = try take(connection, ticket);
    try testing.expect(completion == .reply);
    defer completion.reply.deinit();
    try testing.expectEqual(Connection.FrameExtent.complete, completion.reply.extent);
    const decoded = try reply.readMessage(completion.reply.bytes, ticket.id);
    try testing.expectEqualStrings(expected, decoded.result);
}

fn expectLoss(connection: *Connection, ticket: Connection.Ticket, delivery: Connection.Delivery, reason: Connection.Failure) !void {
    var completion = try take(connection, ticket);
    defer if (completion == .reply) completion.reply.deinit();
    try testing.expectEqualDeep(Connection.Completion{ .lost = .{ .delivery = delivery, .reason = reason } }, completion);
}

test "MCP stdio multiplexes calls and subscription notifications by their wire IDs" {
    const connection = try begin(probe_script ++
        \\IFS= read -r first && IFS= read -r second && IFS= read -r third || exit 13
        \\case "$first" in *'"id":2,"method":"subscriptions/listen"'*) ;; *) exit 14 ;; esac
        \\case "$second" in *'"id":3,"method":"tools/call"'*'"arguments":{  "message": "hello\n\"world\""}'*) ;; *) exit 15 ;; esac
        \\case "$third" in *'"id":4,"method":"tools/call"'*) ;; *) exit 16 ;; esac
        \\printf '%s\r\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":2}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":3},"notifications":{"toolsListChanged":true}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":2},"notifications":{"toolsListChanged":true}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":2},"notifications":{}}}'
        \\printf '%s' '{"jsonrpc":"2.0","id":4,"result":'
        \\printf '%s\n' '{"second":true}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"first":true}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":2}}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}'
    , null, 17);
    defer connection.deinit();
    try testing.expectError(error.ConnectionNotReady, connection.queue(.{ .list = null }));
    try ready(connection);
    const subscription = try connection.queue(.subscribe_tools);
    const first = try queueCall(connection, "{\n  \"message\": \"hello\\n\\\"world\\\"\"\r\n}");
    const second = try queueCall(connection, "{}");
    connection.step(0);
    try testing.expectEqual(Connection.WriteProgress.blocked, connection.advanceCall(second, 0));
    try testing.expectEqual(Connection.WriteProgress.ended, connection.advanceCall(.{ .generation = 16, .id = first.id }, 0));
    try dispatch(connection, first);
    try dispatch(connection, second);
    try testing.expectEqualDeep(Connection.Notice.tools_changed, try takeNotice(connection, subscription));
    try testing.expectEqualDeep(Connection.Notice{ .acknowledged = true }, try takeNotice(connection, subscription));
    try testing.expectEqualDeep(Connection.Notice{ .acknowledged = false }, try takeNotice(connection, subscription));
    try testing.expectEqualDeep(Connection.Notice.tools_changed, try takeNotice(connection, subscription));
    try expectReply(connection, second, "{\"second\":true}");
    connection.cancel(first, 0);
    try expectReply(connection, first, "{\"first\":true}");
    try expectLoss(connection, subscription, .possibly_sent, .server_cancelled);
    try testing.expect(!connection.hasTickets());
}

test "a tool change with an error retires the stdio connection" {
    const connection = try begin(probe_script ++
        \\IFS= read -r listen || exit 13
        \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed","error":{"code":-1,"message":"failed"},"params":{"_meta":{"io.modelcontextprotocol/subscriptionId":2}}}'
    , null, 1);
    defer connection.deinit();
    try ready(connection);
    const subscription = try connection.queue(.subscribe_tools);
    try expectLoss(connection, subscription, .possibly_sent, .invalid_frame);
    try testing.expectEqualDeep(Connection.State{ .closed = .invalid_frame }, connection.state());
}

fn waitReaped(connection: *Connection, now_ms: u64) !void {
    const watchdog = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(10));
    while (!connection.isReaped()) {
        connection.step(now_ms);
        if (std.Io.Clock.awake.now(testing.io).nanoseconds >= watchdog.nanoseconds) return error.FixtureWatchdog;
        try std.Thread.yield();
    }
}

test "MCP stdio cancels only sent IDs and leaves unrelated requests running" {
    const connection = try begin(probe_script ++
        \\IFS= read -r first && IFS= read -r second && IFS= read -r cancel || exit 13
        \\case "$first" in *'"id":3,"method":"tools/call"'*) ;; *) exit 14 ;; esac
        \\case "$second" in *'"id":4,"method":"tools/call"'*) ;; *) exit 15 ;; esac
        \\case "$cancel" in '{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}') ;; *) exit 16 ;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"ignored":true}}' '{"jsonrpc":"2.0","id":4,"result":{"finished":true}}'
    , null, 2);
    defer connection.deinit();
    try ready(connection);
    const unsent = try queueCall(connection, "{}");
    connection.step(0);
    connection.cancel(unsent, 0);
    try expectLoss(connection, unsent, .unsent, .cancelled);
    const sent = try queueCall(connection, "{}");
    const other = try queueCall(connection, "{}");
    try dispatch(connection, sent);
    try dispatch(connection, other);
    connection.cancel(sent, 0);
    try expectLoss(connection, sent, .possibly_sent, .cancelled);
    try expectReply(connection, other, "{\"finished\":true}");
}

const large_call_args = "{\"args\":\"" ++ @as([256 * 1024]u8, @splat('x')) ++ "\"}";

test "MCP stdio retires a partial Action frame without writing its remaining bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &path);
    const cwd = try testing.allocator.dupeSentinel(u8, path[0..len], 0);
    defer testing.allocator.free(cwd);
    var expected: ?u32 = null;
    for ([_]bool{ false, true }, 0..) |pump, generation| {
        const connection = try begin(probe_script ++
            \\wc -c > wire-bytes
        , cwd, generation);
        defer connection.deinit();
        try ready(connection);
        const partial = try queueCall(connection, large_call_args);
        const after = try queueCall(connection, "{}");
        try testing.expectEqual(Connection.WriteProgress.pending, connection.advanceCall(partial, 0));
        try testing.expectEqual(Connection.WriteProgress.blocked, connection.advanceCall(after, 0));
        if (pump) {
            try waitForPipe(connection);
            for (0..32) |_| connection.step(0);
        }
        connection.cancel(partial, 0);
        try expectLoss(connection, partial, .possibly_sent, .partial_cancel);
        try expectLoss(connection, after, .unsent, .partial_cancel);
        try waitReaped(connection, 0);
        const bytes = try tmp.dir.readFileAlloc(testing.io, "wire-bytes", testing.allocator, .limited(64));
        defer testing.allocator.free(bytes);
        const count = try std.fmt.parseInt(u32, std.mem.trim(u8, bytes, " \r\n"), 10);
        try testing.expect(count > 0 and count < large_call_args.len);
        if (expected) |value| try testing.expectEqual(value, count) else expected = count;
    }
}

test "MCP stdio returns on native pipe backpressure and escalates shutdown until the child is reaped" {
    const connection = try begin("trap '' TERM\n" ++ probe_script ++ "while :; do :; done\n", null, 3);
    defer connection.deinit();
    try ready(connection);
    const ticket = try queueCall(connection, "{\"args\":\"" ++ @as([2 * 1024 * 1024]u8, @splat('x')) ++ "\"}");
    var saw_progress = false;
    while (true) switch (connection.advanceCall(ticket, 0)) {
        .pending => saw_progress = true,
        .blocked => break,
        .sent, .ended => return error.FixtureDidNotBlock,
    };
    try testing.expect(saw_progress);
    connection.shutdown(1);
    try expectLoss(connection, ticket, .possibly_sent, .shutdown);
    try testing.expect(!connection.isReaped());
    const term_due = connection.wakeAt().?;
    connection.step(term_due - 1);
    try testing.expectEqual(term_due, connection.wakeAt().?);
    connection.step(term_due);
    try testing.expect(!connection.isReaped());
    const kill_due = connection.wakeAt().?;
    try testing.expect(kill_due > term_due);
    connection.step(kill_due);
    try waitReaped(connection, kill_due);
    try testing.expectEqual(null, connection.wakeAt());
}

test "MCP stdio keeps definite replies and attributes an overlong prefix only to an established top-level ID" {
    const preamble = probe_script ++
        \\IFS= read -r first && IFS= read -r second && IFS= read -r third || exit 13
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"definite":true}}'
        \\
    ;
    const padding =
        \\awk 'BEGIN { for (i = 0; i < 4194400; i++) printf "x" }'
        \\
    ;
    const scripts = [_][:0]const u8{
        preamble ++
            \\printf '%s' '{"jsonrpc":"2.0","id":3,"result":{"resultType":"complete","content":[],"isError":false,"padding":"'
            \\
        ++ padding ++
            \\printf '%s\n' '"}}'
        ,
        preamble ++
            \\printf '%s' '{"jsonrpc":"2.0","result":{"id":3,"content":[],"isError":false,"padding":"'
            \\
        ++ padding ++
            \\printf '%s\n' '"},"id":4}'
        ,
    };
    for (scripts, 0..) |script, index| {
        const connection = try begin(script, null, index);
        defer connection.deinit();
        try ready(connection);
        const first = try queueCall(connection, "{}");
        const second = try queueCall(connection, "{}");
        const third = try queueCall(connection, "{}");
        for ([_]Connection.Ticket{ first, second, third }) |ticket| try dispatch(connection, ticket);
        try expectReply(connection, first, "{\"definite\":true}");
        if (index == 0) {
            var outcome = try take(connection, second);
            defer if (outcome == .reply) outcome.reply.deinit();
            try testing.expect(outcome == .reply);
            try testing.expectEqual(Connection.FrameExtent.oversized, outcome.reply.extent);
            try testing.expectEqual(Connection.max_frame_bytes, outcome.reply.bytes.len);
            try testing.expectEqual(reply.Code.succeeded, reply.judgeCall(outcome.reply.answer()));
        } else try expectLoss(connection, second, .possibly_sent, .frame_too_large);
        try expectLoss(connection, third, .possibly_sent, .frame_too_large);
    }
}

test "MCP stdio rejects incompatible or malformed discovery without a legacy handshake" {
    const cases = [_]struct { response: [:0]const u8, failure: Connection.Failure }{
        .{ .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32022,\"message\":\"Unsupported version\"}}", .failure = .unsupported_version },
        .{ .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Unknown method\"}}", .failure = .{ .probe_rejected = -32601 } },
        .{ .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}", .failure = .probe_malformed },
        .{ .response = "unexpected stdout", .failure = .invalid_frame },
    };
    for (cases, 0..) |case, generation| {
        const script = try std.fmt.allocPrintSentinel(testing.allocator, "IFS= read -r probe && printf '%s\\n' '{s}'\nIFS= read -r unexpected && exit 41\n", .{case.response}, 0);
        defer testing.allocator.free(script);
        const connection = try begin(script, null, generation);
        defer connection.deinit();
        while (connection.state() == .probing) {
            connection.step(0);
            if (connection.state() == .probing) try waitForPipe(connection);
        }
        try testing.expectEqualDeep(Connection.State{ .closed = case.failure }, connection.state());
        try testing.expectError(error.ConnectionNotReady, connection.queue(.{ .list = null }));
    }
    const quiet = try begin("IFS= read -r probe; IFS= read -r unexpected\n", null, 10);
    defer quiet.deinit();
    quiet.step(0);
    try testing.expectEqual(Connection.State.probing, quiet.state());
    while (quiet.state() == .probing) quiet.step(quiet.wakeAt().?);
    try testing.expectEqualDeep(Connection.State{ .closed = .probe_timeout }, quiet.state());
}

test "MCP stdio retains replies and bounded diagnostics when the child exits" {
    const connection = try begin(read_probe ++
        \\awk 'BEGIN { for (i = 0; i < 100000; i++) printf "e" }' >&2
        \\
    ++ discover_response ++
        \\IFS= read -r listing && IFS= read -r subscription && IFS= read -r call || exit 13
        \\case "$listing" in *'"id":2,"method":"tools/list"'*'"cursor":"page\u0032"'*) ;; *) exit 14 ;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"resultType":"complete","_meta":{"io.modelcontextprotocol/subscriptionId":3}}}'
    , null, 1);
    defer connection.deinit();
    try ready(connection);
    const listing = try connection.queue(.{ .list = "page\\u0032" });
    const subscription = try connection.queue(.subscribe_tools);
    const call = try queueCall(connection, "{}");
    while (!connection.mayAdvanceCall(call)) {
        connection.step(0);
        if (!connection.mayAdvanceCall(call)) try waitForPipe(connection);
    }
    try dispatch(connection, call);
    try expectReply(connection, listing, "{\"tools\":[]}");
    try expectReply(connection, subscription, "{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":3}}");
    try expectLoss(connection, call, .possibly_sent, .eof);
    const diagnostic = connection.stderr();
    try testing.expect(diagnostic.len > 0 and diagnostic.len < 100_000);
    try testing.expect(std.mem.allEqual(u8, diagnostic, 'e'));
    try waitReaped(connection, 0);
}

test "MCP stdio survives a broken input pipe and classifies the rejected first write as unsent" {
    const connection = try begin(read_probe ++ "exec 0<&-\n" ++ discover_response ++ "while :; do :; done\n", null, 1);
    defer connection.deinit();
    try ready(connection);
    const ticket = try queueCall(connection, "{}");
    try testing.expectEqual(Connection.WriteProgress.ended, connection.advanceCall(ticket, 0));
    try expectLoss(connection, ticket, .unsent, .{ .write_error = .PIPE });
}

test "MCP stdio terminates inheriting workers after wrapper exit with quiet or active output" {
    for ([_][:0]const u8{ "mode=quiet\n", "mode=flood\n" }, 0..) |mode, generation| {
        try exerciseWrapperExit(mode, generation);
    }
}

fn exerciseWrapperExit(mode: []const u8, generation: u64) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &path);
    const cwd = try testing.allocator.dupeSentinel(u8, path[0..len], 0);
    defer testing.allocator.free(cwd);
    const script = try std.fmt.allocPrintSentinel(testing.allocator, "{s}{s}", .{
        mode,
        probe_script ++
            \\IFS= read -r list && IFS= read -r marker || exit 13
            \\(
            \\  trap '/usr/bin/printf stopped > status.tmp; mv status.tmp status; exit 0' TERM
            \\  trap '' PIPE
            \\  printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}' '{"jsonrpc":"2.0","id":3,"result":{"marker":true}}'
            \\  if [ "$mode" = flood ]; then
            \\    batch=$(awk 'BEGIN { for (i = 0; i < 4096; i++) print "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\",\"data\":\"noise\"}}" }')
            \\    while [ ! -f flood-go ]; do :; done
            \\    while printf '%s\n' "$batch"; do :; done
            \\  fi
            \\  while :; do :; done
            \\) &
            \\IFS= read -r buffered && IFS= read -r pending || exit 14
            \\printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"beforeExit":true}}'
            \\: > flood-go
            \\exit 0
    }, 0);
    defer testing.allocator.free(script);
    const connection = try begin(script, cwd, generation);
    defer connection.deinit();
    try ready(connection);
    const list = try connection.queue(.{ .list = null });
    const marker = try connection.queue(.{ .list = null });
    try expectReply(connection, marker, "{\"marker\":true}");
    try testing.expectEqual(Connection.State.ready, connection.state());
    const buffered = try connection.queue(.{ .list = null });
    const pending = try connection.queue(.{ .list = null });
    var now_ms: u64 = 0;
    connection.step(now_ms);
    connection.step(now_ms);
    const watchdog = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(10));
    while (connection.state() != .closed) {
        const due = connection.wakeAt() orelse return error.NoExitWake;
        var fds = connection.pollfds();
        const polled = c.poll(&fds, fds.len, @intCast(due -| now_ms));
        if (polled == 0) now_ms = due;
        if (polled < 0 and std.posix.errno(polled) != .INTR) return error.FixturePoll;
        connection.step(now_ms);
        if (std.Io.Clock.awake.now(testing.io).nanoseconds >= watchdog.nanoseconds) return error.FixtureWatchdog;
    }
    try expectLoss(connection, pending, .possibly_sent, .eof);
    try expectReply(connection, list, "{\"tools\":[]}");
    try expectReply(connection, buffered, "{\"beforeExit\":true}");
    try testing.expect(!connection.isReaped());
    const term_due = connection.wakeAt().?;
    connection.step(term_due);
    while (true) {
        _ = tmp.dir.statFile(testing.io, "status", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (std.Io.Clock.awake.now(testing.io).nanoseconds >= watchdog.nanoseconds) return error.FixtureWatchdog;
                try std.Thread.yield();
                continue;
            },
            else => return err,
        };
        break;
    }
    if (connection.wakeAt()) |kill_due| connection.step(kill_due);
    try waitReaped(connection, connection.wakeAt() orelse term_due);
    const stopped = try tmp.dir.readFileAlloc(testing.io, "status", testing.allocator, .limited(64));
    defer testing.allocator.free(stopped);
    try testing.expectEqualStrings("stopped", stopped);
}

const Running = @import("Running.zig");
const result_text = @import("result_text.zig");

fn runningInput(connection: *Connection, args: []const u8) Running.Input {
    return .{
        .target = .{ .stdio = connection },
        .client = test_client,
        .request = .{ .call = .{ .name = "hello", .input_schema = "{\"properties\":{\"args\":{}}}", .arguments = args, .caller = caller } },
        .id = 7,
        .server_name = "fixture",
        .timeout_ms = 10_000,
    };
}

test "launch arbitration keeps prepared stdio inert and revokes blocked writes without retaining frames" {
    const connection = try begin(probe_script ++
        \\IFS= read -r call || exit 13
        \\case "$call" in *'"id":5,"method":"tools/call"'*) ;; *) exit 14 ;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":5,"result":{"ok":true}}'
    , null, 21);
    defer connection.deinit();
    try ready(connection);
    var used: std.atomic.Value(u64) = .init(0);
    var input = runningInput(connection, "{}");
    input.storage = .{ .io = testing.io, .directory = ".", .action = 1, .budget = .{ .used = &used, .limit = 65536 } };
    for ([_]bool{ false, true }) |activate| {
        const blocker = if (activate) try queueCall(connection, "{}") else null;
        var running: Running = undefined;
        {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try running.prepare(testing.allocator, arena.allocator(), input, 0);
        }
        errdefer running.deinit();
        const charge = used.load(.acquire);
        try testing.expect(charge > 0);
        try testing.expect(!connection.mayAdvanceCall(running.channel.stdio.id));
        connection.step(0);
        if (blocker) |ticket| {
            running.activate(1);
            try testing.expectEqual(charge, used.load(.acquire));
            try testing.expectEqual(Running.Step.waiting, running.step(1, .write));
            try testing.expectEqualDeep(Running.Ended{ .stopped = false }, running.step(1, .stop).ended);
            connection.discard(ticket, 1);
        }
        running.deinit();
        try testing.expectEqual(0, used.load(.acquire));
        try testing.expect(!connection.hasTickets());
    }
    const next = try queueCall(connection, "{}");
    try dispatch(connection, next);
    try expectReply(connection, next, "{\"ok\":true}");
}

test "MCP shared call settles unsent stop, partial stop, and a reply already received before stop" {
    const connection = try begin(probe_script ++
        \\IFS= read -r call && IFS= read -r list || exit 13
        \\case "$call" in *'"id":3,"method":"tools/call"'*) ;; *) exit 14 ;; esac
        \\case "$list" in *'"id":4,"method":"tools/list"'*) ;; *) exit 15 ;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"kept"}]}}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"tools":[]}}'
        \\wc -c >/dev/null
    , null, 21);
    defer connection.deinit();
    try ready(connection);

    var unsent: Running = undefined;
    try unsent.start(testing.allocator, runningInput(connection, "{}"), 0);
    defer unsent.deinit();
    try testing.expectEqualDeep(Running.Ended{ .stopped = false }, unsent.step(0, .stop).ended);

    var definite: Running = undefined;
    try definite.start(testing.allocator, runningInput(connection, "{}"), 0);
    defer definite.deinit();
    try testing.expect(definite.step(0, .write).accepted());
    try testing.expect(!definite.mayWrite());
    try testing.expect(definite.step(0, .write) == .waiting);
    try expectReply(connection, try connection.queue(.{ .list = null }), "{\"tools\":[]}");
    const answered = definite.step(0, .stop).ended.answer.ended;
    try testing.expectEqual(result_text.Code.succeeded, result_text.classify(answered));
    try testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"kept\"}]", answered.outcome.result.content);

    var partial: Running = undefined;
    try partial.start(testing.allocator, runningInput(connection, large_call_args), 0);
    defer partial.deinit();
    const prefix = partial.step(0, .write);
    try testing.expect(!prefix.accepted());
    try testing.expectEqual(.partial, prefix.progress);
    try testing.expectEqualDeep(Running.Ended{ .stopped = true }, partial.step(0, .stop).ended);
    try testing.expectEqualDeep(Connection.State{ .closed = .partial_cancel }, connection.state());
    try testing.expect(!connection.hasTickets());
}

test "MCP shared call loses a pipe before or after a prefix without claiming acceptance" {
    for ([_]bool{ false, true }) |partial| {
        const connection = try begin(if (partial) probe_script ++ "wc -c >/dev/null\n" else read_probe ++ "exec 0<&-\n" ++ discover_response ++ "while :; do :; done\n", null, 1);
        defer connection.deinit();
        try ready(connection);
        var running: Running = undefined;
        try running.start(testing.allocator, runningInput(connection, large_call_args), 0);
        defer running.deinit();
        const first = running.step(0, .write);
        try testing.expect(!first.accepted());
        const terminal = if (partial) blk: {
            try testing.expectEqual(.partial, first.progress);
            connection.shutdown(1);
            break :blk running.step(1, .observe);
        } else first;
        try testing.expect(!terminal.accepted());
        const failure = terminal.ended.answer.ended;
        try testing.expectEqual(if (partial) result_text.Code.indeterminate else .spawn_failed, result_text.classify(failure));
        try testing.expect(running.step(2, .observe) == .waiting);
    }
}

test "MCP shared call distinguishes stdio deadlines by delivery evidence" {
    const connection = try begin(probe_script ++
        \\IFS= read -r call && IFS= read -r cancel || exit 13
        \\case "$call" in *'"id":3,"method":"tools/call"'*) ;; *) exit 14 ;; esac
        \\case "$cancel" in *'"method":"notifications/cancelled"'*'"requestId":3'*) ;; *) exit 15 ;; esac
        \\IFS= read -r list || exit 16
        \\printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"tools":[]}}'
    , null, 22);
    defer connection.deinit();
    try ready(connection);
    for ([_]bool{ false, true }) |sent| {
        var running: Running = undefined;
        try running.start(testing.allocator, runningInput(connection, "{}"), 0);
        defer running.deinit();
        if (sent) try testing.expect(running.step(0, .write).accepted());
        try testing.expectEqual(Running.Step.waiting, running.step(running.deadlineMs() - 1, .observe));
        const expired = running.step(running.deadlineMs(), .observe).ended.answer.ended;
        try testing.expectEqualDeep(result_text.Ending{ .timed_out = .{ .after_ms = 10_000, .sent = sent } }, expired);
        try testing.expectEqual(if (sent) result_text.Code.indeterminate else .spawn_failed, result_text.classify(expired));
    }
    try expectReply(connection, try connection.queue(.{ .list = null }), "{\"tools\":[]}");
}

test "MCP stdio asks about a server task without the dispatch handoff and reads the task's state" {
    const connection = try begin(probe_script ++
        \\IFS= read -r get || exit 13
        \\case "$get" in *'"id":2,"method":"tasks/get"'*'"taskId":"t-1"'*) ;; *) exit 14 ;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","taskId":"t-1","status":"working","ttlMs":null,"pollIntervalMs":10}}'
        \\wc -c >/dev/null
    , null, 31);
    defer connection.deinit();
    try ready(connection);
    var input = runningInput(connection, "{}");
    input.request = .{ .task = .{ .method = .get, .task_id = "t-1" } };
    var running: Running = undefined;
    try running.start(testing.allocator, input, 0);
    defer running.deinit();
    try testing.expect(!running.mayWrite());
    const ended = while (true) {
        connection.step(0);
        switch (running.step(0, .observe)) {
            .ended => |ended| break ended.answer.ended,
            .waiting, .progress => try waitForPipe(connection),
        }
    };
    try testing.expectEqualDeep(reply.Task{ .id = "t-1", .status = .working, .ttl_ms = null, .poll_interval_ms = 10 }, ended.outcome.task);
}

const Listing = @import("Listing.zig");

test "MCP stdio Listing settles complete pages across EOF and rejects incomplete lists" {
    const read_first =
        \\IFS= read -r first || exit 13
        \\case "$first" in *'"id":2,"method":"tools/list"'*) ;; *) exit 14 ;; esac
        \\
    ;
    const tool = "{\"name\":\"kept\",\"inputSchema\":{\"type\":\"object\"}}";
    const final_page = "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[" ++ tool ++ "]}}'\n";
    const first_page = "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[" ++ tool ++ "],\"nextCursor\":\"more\"}}'\n";
    const read_next =
        \\IFS= read -r second || exit 15
        \\
    ;
    const Case = struct {
        tail: [:0]const u8,
        eof_first: bool = false,
        eof_after: bool = false,
        listed: bool = false,
    };
    const cases = [_]Case{
        .{ .tail = final_page, .eof_first = true, .listed = true },
        .{ .tail = final_page ++ read_next, .eof_after = true, .listed = true },
        .{ .tail = "printf '%s' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[" ++ tool ++ "]'\n", .eof_first = true },
        .{ .tail = first_page, .eof_first = true },
        .{ .tail = first_page ++ read_next },
    };
    inline for (cases, 23..) |case, generation| {
        const connection = try begin(probe_script ++ read_first ++ case.tail, null, generation);
        defer connection.deinit();
        try ready(connection);
        var catalog = Listing.Catalog.init(testing.allocator, Listing.testingBacking());
        defer catalog.deinit();
        var listing: Listing = undefined;
        try listing.init(.{ .stdio = connection }, "fixture", test_client, .{
            .catalog = &catalog,
            .answer = &.{},
            .request = &.{},
            .token = &.{},
        });
        defer listing.deinit(0);
        if (case.eof_first) {
            while (connection.state() != .closed) {
                connection.step(0);
                if (connection.state() != .closed) try waitForPipe(connection);
            }
        }
        const outcome = while (true) {
            connection.step(0);
            const state = listing.advance(0) catch |err| switch (err) {
                error.ConnectionNotReady => Listing.Outcome.unavailable,
                else => return err,
            };
            if (state != .waiting) break state;
            try waitForPipe(connection);
        };
        try testing.expectEqual(if (case.listed) Listing.Outcome.listed else .unavailable, outcome);
        if (case.listed) {
            try testing.expectEqual(@as(usize, 1), listing.entries().len);
            try testing.expectEqualStrings("kept", listing.entries()[0].name);
        }
        if (case.eof_after) {
            try testing.expectEqual(Connection.State.ready, connection.state());
            const finish = try connection.queue(.{ .list = null });
            try expectLoss(connection, finish, .possibly_sent, .eof);
            try testing.expectEqualStrings("kept", listing.entries()[0].name);
        }
        try testing.expect(!connection.hasTickets());
    }
}

test "MCP stdio grows with live tickets and routes replies in reverse order" {
    const connection = try begin(probe_script ++
        \\i=2
        \\while [ "$i" -le 66 ]; do IFS= read -r request || exit 13; i=$((i+1)); done
        \\while [ "$i" -gt 2 ]; do
        \\  i=$((i-1))
        \\  printf '{"jsonrpc":"2.0","id":%d,"result":{"ticket":%d}}\n' "$i" "$i"
        \\done
    , null, 1);
    defer connection.deinit();
    try ready(connection);
    var tickets: [65]Connection.Ticket = undefined;
    for (&tickets) |*ticket| ticket.* = try queueCall(connection, "{}");
    for (tickets) |ticket| try dispatch(connection, ticket);
    for (tickets) |ticket| {
        var buffer: [64]u8 = undefined;
        try expectReply(connection, ticket, try std.fmt.bufPrint(&buffer, "{{\"ticket\":{d}}}", .{ticket.id}));
    }
    try testing.expect(!connection.hasTickets());
}

test "MCP stdio preserves a split ID-last listing across call cancellation and bounds discovery" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.posix.PATH_MAX]u8 = undefined;
    var used: std.atomic.Value(u64) = .init(0);
    const storage: @import("AnswerCapture.zig").Storage = .{ .io = io, .directory = path[0..try tmp.dir.realPath(io, &path)], .action = 1, .budget = .{ .used = &used, .limit = 6 * 1024 * 1024 } };
    const Case = enum { complete, oversized, abandoned, sibling };
    inline for ([_]Case{ .complete, .oversized, .abandoned, .sibling }) |case| {
        const connection = try begin(probe_script ++
            \\IFS= read -r call && IFS= read -r list || exit 13
            \\
        ++ (if (case == .sibling) "printf '%s' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{'\n" else "printf '%s' '{\"jsonrpc\":\"2.0\",\"result\":{\"tools\":[]},'\n") ++
            \\printf '%32768s' ''
            \\IFS= read -r cancel || exit 14
            \\
        ++ (if (case == .oversized) std.fmt.comptimePrint("awk 'BEGIN {{ for (i=0; i<{d}; i++) printf \" \" }}'\nIFS= read -r gate || exit 15\n", .{Connection.max_frame_bytes}) else "") ++
            \\printf '%s\n' '"id":3}'
        , null, 1);
        defer connection.deinit();
        try ready(connection);
        const call = try connection.queueWithStorage(.{ .call = .{ .name = "hello", .arguments = "{}", .caller = caller } }, storage);
        try dispatch(connection, call);
        const list = try connection.queue(.{ .list = null });
        while (used.load(.acquire) == 0) {
            connection.step(0);
            try testing.expect(connection.state() == .ready);
            if (used.load(.acquire) == 0) try waitForPipe(connection);
        }
        if (comptime case == .sibling) {
            try testing.expect(connection.partialReply(call) != null);
            try testing.expect(connection.partialReply(list) == null);
            continue;
        }
        try testing.expect(connection.partialReply(list) != null);
        connection.discard(call, 0);
        try testing.expect(used.load(.acquire) > 0);
        switch (case) {
            .complete => try expectReply(connection, list, "{\"tools\":[]}"),
            .oversized => {
                while (used.load(.acquire) <= Connection.max_frame_bytes) {
                    connection.step(0);
                    try testing.expect(connection.state() == .ready);
                    if (used.load(.acquire) <= Connection.max_frame_bytes) try waitForPipe(connection);
                }
                try testing.expect(connection.partialReply(list) == null);
                const gate = try connection.queue(.{ .list = null });
                try expectLoss(connection, list, .possibly_sent, .frame_too_large);
                connection.discard(gate, 0);
            },
            .sibling => unreachable,
            .abandoned => connection.discard(list, 0),
        }
        try testing.expectEqual(0, used.load(.acquire));
        try testing.expect(!connection.hasTickets());
    }
}

test "MCP stdio releases a cancelled recipient's spill and preserves sibling frames across donor cancellation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.posix.PATH_MAX]u8 = undefined;
    var used: std.atomic.Value(u64) = .init(0);
    const storage: @import("AnswerCapture.zig").Storage = .{ .io = io, .directory = path[0..try tmp.dir.realPath(io, &path)], .action = 1, .budget = .{ .used = &used, .limit = 64 * 1024 } };
    const Case = enum { recipient, before_spill, donor, unresolved };
    inline for ([_]Case{ .recipient, .before_spill, .donor, .unresolved }) |case| {
        const cancel_recipient = case == .recipient or case == .before_spill;
        const connection = try begin(probe_script ++
            \\IFS= read -r donor && IFS= read -r recipient && IFS= read -r sibling || exit 13
            \\
        ++ (if (case == .unresolved) "printf '%s' '{\"jsonrpc\":\"2.0\",\"result\":{},'\n" else "printf '%s' '{\"jsonrpc\":\"2.0\",\"id\":3,'\n") ++
            (if (case == .before_spill) "" else "printf '%32768s' ''\n") ++
            \\IFS= read -r cancel || exit 14
            \\
        ++ (if (cancel_recipient) "printf '%65536s' ''\n" else "") ++
            (if (case == .unresolved) "printf '%s\\n' '\"id\":3}'\n" else "printf '%s\\n' '\"result\":{}}'\n") ++
            \\printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"next":true}}'
            \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{}}'
        , null, 1);
        defer connection.deinit();
        try ready(connection);
        const request: Connection.Request = .{ .call = .{ .name = "hello", .arguments = "{}", .caller = caller } };
        const donor = try connection.queueWithStorage(request, storage);
        const recipient = try connection.queueWithStorage(request, storage);
        const sibling = try connection.queueWithStorage(request, storage);
        for ([_]Connection.Ticket{ donor, recipient, sibling }) |ticket| try dispatch(connection, ticket);
        while (true) {
            connection.step(0);
            try testing.expect(connection.state() == .ready);
            if (case == .before_spill) {
                if (connection.partialReply(recipient) != null and connection.partialReply(sibling) == null) break;
            } else if (used.load(.acquire) != 0) break;
            try waitForPipe(connection);
        }
        const charged = used.load(.acquire);
        connection.discard(if (cancel_recipient) recipient else donor, 0);
        try testing.expectEqual(if (cancel_recipient) @as(u64, 0) else charged, used.load(.acquire));
        try expectReply(connection, sibling, "{\"next\":true}");
        try expectReply(connection, if (cancel_recipient) donor else recipient, "{}");
        try testing.expectEqual(0, used.load(.acquire));
        try testing.expect(!connection.hasTickets());
    }
}

test "MCP stdio charges frames while held and transfers mapped answers without losing other tickets" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.posix.PATH_MAX]u8 = undefined;
    var used: std.atomic.Value(u64) = .init(0);
    const storage: @import("AnswerCapture.zig").Storage = .{ .io = io, .directory = path[0..try tmp.dir.realPath(io, &path)], .action = 1, .budget = .{ .used = &used, .limit = 6 * 1024 * 1024 } };
    const connection = try begin(probe_script ++
        \\IFS= read -r first && IFS= read -r second || exit 13
        \\printf '%s' '{"jsonrpc":"2.0","result":{"content":[],"padding":"'
        \\awk 'BEGIN { for (i = 0; i < 4194400; i++) printf "x" }'
        \\printf '%s\n' '"},"id":3}'
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"done":true}}'
    , null, 1);
    defer connection.deinit();
    try ready(connection);
    const request: Connection.Request = .{ .call = .{ .name = "hello", .arguments = "{}", .caller = caller } };
    var empty = storage;
    empty.budget.limit = 0;
    try testing.expectError(error.QueueFull, connection.queueWithStorage(request, empty));
    const first = try connection.queueWithStorage(request, storage);
    const second = try connection.queueWithStorage(request, storage);
    try testing.expect(used.load(.acquire) > 0);
    try dispatch(connection, first);
    try dispatch(connection, second);
    try testing.expectEqual(0, used.load(.acquire));
    try expectReply(connection, first, "{\"done\":true}");
    var complete = try take(connection, second);
    try testing.expect(complete == .reply);
    {
        defer complete.reply.deinit();
        try testing.expectEqual(Connection.FrameExtent.complete, complete.reply.extent);
        try testing.expect(complete.reply.bytes.len > Connection.max_frame_bytes);
        try testing.expectEqual(complete.reply.bytes.len, used.load(.acquire));
        try testing.expect(std.mem.endsWith(u8, complete.reply.bytes, "\"id\":3}"));
    }
    try testing.expectEqual(0, used.load(.acquire));
}

test "MCP stdio listing renews inactivity for a partial frame and for the next page" {
    try partialListing("{\"jsonrpc\":\"2.0\",\"id\":2,", "\"result\":{\"tools\":[],\"nextCursor\":\"next\"}}");
    try partialListing("{\"jsonrpc\":\"2.0\",\"result\":{\"tools\":[]", ",\"nextCursor\":\"next\"},\"id\":2}");
}

fn partialListing(comptime prefix: []const u8, comptime suffix: []const u8) !void {
    const Pending = @import("offered.zig").Pending;
    const connection = try begin(probe_script ++
        "IFS= read -r first || exit 1\n" ++
        "printf '%s' '" ++ prefix ++ "'\n" ++
        "IFS= read -r gate || exit 2\n" ++
        "printf '%s\\n' '" ++ suffix ++ "'\n" ++
        \\IFS= read -r second || exit 3
        \\printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"tools":[]}}'
    , null, 29);
    defer connection.deinit();
    try ready(connection);
    const pending = Pending.start(testing.allocator, @import("Listing.zig").testingBacking(), .{ .stdio = connection }, "fixture", test_client, 0) orelse return error.OutOfMemory;
    defer pending.finish();
    for ([_]u64{ 9000, 18000 }) |now| {
        while (true) {
            connection.step(now);
            try testing.expect(pending.advance(now) == .waiting);
            if (!pending.expired(now + 9000)) break;
            try waitForPipe(connection);
        }
        try testing.expect(pending.expired(now + 10000));
        if (now == 9000) _ = try connection.queue(.{ .list = null });
    }
    while (true) {
        connection.step(27000);
        switch (pending.advance(27000)) {
            .listed => return,
            .failed => return error.ConnectionLost,
            .waiting => try waitForPipe(connection),
        }
    }
}

test "MCP stdio split call replies cannot keep a silent listing alive" {
    const Pending = @import("offered.zig").Pending;
    const connection = try begin(probe_script ++
        \\IFS= read -r list && IFS= read -r call || exit 1
        \\printf '%s' '{"jsonrpc":"2.0","id":3,"result":{'
        \\IFS= read -r next || exit 2
        \\printf '%s\n' '}}'
        \\IFS= read -r gate || exit 3
        \\printf '%s' '{"jsonrpc":"2.0","result":{"id":2'
        \\IFS= read -r gate || exit 4
        \\printf '%s\n%s' '},"id":4}' '{"jsonrpc":"2.0","result":{'
        \\IFS= read -r gate || exit 5
    , null, 30);
    defer connection.deinit();
    try ready(connection);
    const pending = Pending.start(testing.allocator, @import("Listing.zig").testingBacking(), .{ .stdio = connection }, "fixture", test_client, 0) orelse return error.OutOfMemory;
    defer pending.finish();
    connection.step(0);
    const first = try queueCall(connection, "{}");
    try dispatch(connection, first);
    try waitForPipe(connection);
    connection.step(4000);
    try testing.expect(pending.advance(4000) == .waiting);
    try testing.expect(pending.expired(10000));
    const second = try queueCall(connection, "{}");
    try dispatch(connection, second);
    try expectReply(connection, first, "{}");
    try testing.expect(pending.advance(6000) == .waiting);
    try testing.expect(pending.expired(10000));
    try dispatch(connection, try queueCall(connection, "{}"));
    try waitForPipe(connection);
    connection.step(9000);
    try testing.expect(pending.advance(9000) == .waiting);
    try testing.expect(!pending.expired(11000));
    try dispatch(connection, try queueCall(connection, "{}"));
    try waitForPipe(connection);
    connection.step(12000);
    try testing.expect(pending.advance(12000) == .waiting);
    try testing.expect(pending.expired(12000));
    try expectReply(connection, second, "{\"id\":2}");
}
