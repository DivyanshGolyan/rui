const std = @import("std");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const platform = @import("platform.zig");
const wire_request = @import("wire_request.zig");
const providers_module = @import("providers.zig");
const provider_route = @import("provider_route.zig");
const output_retention = @import("output_retention.zig");
const named_scratch = @import("named_scratch.zig");
const server_host = @import("server_host.zig");
const server_reply = @import("server_reply.zig");
const server_replies = @import("server_replies.zig");
const server_execution = @import("server_execution.zig");
const execution_owner = @import("execution_owner.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const HostDiagnostics = @import("HostDiagnostics.zig");
const store_module = @import("store.zig");

const Store = store_module.Store;
const testing = store_module.testing;
const sqlite = store_module.testingSqlite;
const c = sqlite.c;
const Fixture = @import("server_host_testing.zig").Fixture;
const TestParts = @import("server_host_testing.zig").TestParts;
const Allocator = std.mem.Allocator;
const io = std.testing.io;
const gpa = std.heap.c_allocator;

const selector = "damage-sweep";
const long_bytes = 600 * 1024;
const image = @embedFile("codecs/fixtures/image-input/pixel.png");

const Variant = enum { partial, unindexed, indexed };

const Id = protocol.Bounded(protocol.max_session_bytes);

const Provider = struct {
    listener: std.posix.fd_t = -1,
    port: u16 = 0,
    thread: ?std.Thread = null,
    served: std.atomic.Value(u64) = .init(0),
    replied: std.Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),

    fn start(self: *Provider) !void {
        const server = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{});
        self.listener = server.socket.handle;
        self.port = server.socket.address.getPort();
        errdefer _ = std.c.close(self.listener);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *Provider) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        _ = std.c.close(self.listener);
    }

    fn serve(self: *Provider) void {
        var arrivals = [_]std.posix.pollfd{.{ .fd = self.listener, .events = std.posix.POLL.IN, .revents = 0 }};
        while (!self.stopping.load(.acquire)) {
            if ((std.posix.poll(&arrivals, 20) catch 0) == 0) continue;
            const fd = std.c.accept(self.listener, null, null);
            if (fd < 0) continue;
            defer _ = std.c.close(fd);
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (!drainRequest(fd, &fds)) continue;
            const number = self.served.fetchAdd(1, .acq_rel);
            var body: [1024]u8 = undefined;
            const text = std.fmt.bufPrint(&body, "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"id\":\"sweep-{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"provider answer\"}}]}}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"sweep-r{d}\",\"status\":\"completed\",\"output\":[]}}}}\n\n", .{ number, number }) catch unreachable;
            var reply: [1400]u8 = undefined;
            const bytes = std.fmt.bufPrint(&reply, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ text.len, text }) catch unreachable;
            _ = std.c.write(fd, bytes.ptr, bytes.len);
            self.replied.set(io);
        }
    }

    fn drainRequest(fd: std.posix.fd_t, fds: []std.posix.pollfd) bool {
        var buffer: [16 * 1024]u8 = undefined;
        var head: usize = 0;
        const body_start, const length = while (true) {
            if ((std.posix.poll(fds, 2000) catch 0) == 0) return false;
            const got = std.c.recv(fd, buffer[head..].ptr, buffer.len - head, 0);
            if (got <= 0) return false;
            head += @intCast(got);
            const end = std.mem.indexOf(u8, buffer[0..head], "\r\n\r\n") orelse continue;
            var lines = std.mem.splitSequence(u8, buffer[0..end], "\r\n");
            const length = while (lines.next()) |line| {
                if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
                    break std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " "), 10) catch return false;
            } else 0;
            break .{ end + 4, length };
        };
        var seen = head - body_start;
        while (seen < length) {
            if ((std.posix.poll(fds, 2000) catch 0) == 0) return false;
            const got = std.c.recv(fd, &buffer, buffer.len, 0);
            if (got <= 0) return false;
            seen += @intCast(got);
        }
        return true;
    }
};

const Row = struct {
    table: []const u8,
    where: [:0]const u8,
    order: []const u8 = "",

    fn before(_: void, left: Row, right: Row) bool {
        return std.mem.lessThan(u8, left.order, right.order);
    }
};

const Column = struct { name: []const u8, not_null: bool, text: bool, blob: bool };

const Table = struct { name: []const u8, columns: []const Column, key: []const usize };

const Position = struct { session: Id, value: u64 };

const Seed = struct {
    path: []const u8,
    healthy: Id,
    victim: Id,
    waiting: Id,
    victims: []const Id,
    tables: []const Table,
    rows: []const Row,
    positions: []const Position,
    admissions: []const Position,
    actions: []const Position,
    keys: []const []const u8,
    operations: []const Position,
    pending_action: u64,
    chunks: []const []const u8,
};

fn query(arena: Allocator, database: *c.sqlite3, sql: []const u8) ![]const []const []const u8 {
    const statement = try sqlite.prepare(database, try arena.dupeSentinel(u8, sql, 0));
    defer _ = c.sqlite3_finalize(statement);
    var rows: std.ArrayList([]const []const u8) = .empty;
    while (true) switch (c.sqlite3_step(statement)) {
        c.SQLITE_DONE => break,
        c.SQLITE_ROW => {
            const count: usize = @intCast(c.sqlite3_column_count(statement));
            const row = try arena.alloc([]const u8, count);
            for (row, 0..) |*field, index| {
                const at: c_int = @intCast(index);
                const text = c.sqlite3_column_text(statement, at);
                const length: usize = @intCast(c.sqlite3_column_bytes(statement, at));
                field.* = if (text == null) "" else try arena.dupe(u8, text[0..length]);
            }
            try rows.append(arena, row);
        },
        else => return error.StatementFailed,
    };
    return rows.items;
}

fn schemaTables(arena: Allocator, database: *c.sqlite3) ![]const Table {
    var tables: std.ArrayList(Table) = .empty;
    for (try query(arena, database, "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'corpus_fts%' ORDER BY name")) |found| {
        const info = try query(arena, database, try std.fmt.allocPrint(arena, "SELECT name,type,\"notnull\",pk FROM pragma_table_info('{s}')", .{found[0]}));
        const columns = try arena.alloc(Column, info.len);
        var key: std.ArrayList(usize) = .empty;
        for (info, columns, 0..) |column, *out, index| {
            out.* = .{ .name = column[0], .not_null = !std.mem.eql(u8, column[2], "0"), .text = std.mem.eql(u8, column[1], "TEXT"), .blob = std.mem.eql(u8, column[1], "BLOB") };
            if (!std.mem.eql(u8, column[3], "0")) try key.append(arena, index);
        }
        try tables.append(arena, .{ .name = found[0], .columns = columns, .key = key.items });
    }
    return tables.items;
}

fn rowKeys(arena: Allocator, database: *c.sqlite3, table: Table) ![]const [:0]const u8 {
    var select: std.ArrayList(u8) = .empty;
    try select.appendSlice(arena, "SELECT ");
    if (table.key.len == 0) try select.appendSlice(arena, "'rowid='||rowid") else for (table.key, 0..) |column, index| {
        try select.print(arena, "{s}'{s}{s} IS '||quote({s})", .{ if (index == 0) "" else "||", if (index == 0) "" else " AND ", table.columns[column].name, table.columns[column].name });
    }
    try select.print(arena, " FROM {s}", .{table.name});
    var keys: std.ArrayList([:0]const u8) = .empty;
    for (try query(arena, database, select.items)) |row| try keys.append(arena, try arena.dupeSentinel(u8, row[0], 0));
    return keys.items;
}

fn catchUp(storage: *Store) !void {
    while (try storage.catchUpCorpus()) {}
}

fn configure(storage: *Store, key: []const u8, tools: []const []const u8, mode: []const u8, skills: bool) !Id {
    var buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try testing.canonicalCwd(io, &buffer);
    var command = try testing.completeConfiguration(key, "", workspace, "model-a");
    command.configuration.tools = if (tools.len == 3) try .of(&.{ "bash", "message_agent", "read_transcript" }) else try .of(&.{"bash"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set(mode);
    command.configuration.label.state = .value;
    try command.configuration.label.value.set(key);
    const catalog: store_module.InitialSkills = .{ .ready = .{
        .encoded = "{\"entries\":[{\"name\":\"audit\",\"description\":\"Audit a change\",\"path\":\"/skills/audit/SKILL.md\"}]}",
        .instruction = "Available skills: audit with skillword at /skills/audit/SKILL.md",
    } };
    const reply = try storage.configureWithInitialSkills(&command, null, if (skills) &catalog else null, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

fn admit(storage: *Store) !store_module.AttemptBinding {
    return (try storage.admitNextModelAttempt(.{})).?.permit.binding;
}

fn answer(storage: *Store, tmp: *std.testing.TmpDir, binding: store_module.AttemptBinding, comptime name: []const u8, text: []const u8) !void {
    try testing.settleAnswerTestTurn(storage, tmp, binding, name, &.{.{ .encoded = text, .decoded = text }});
}

const run_arguments = "{\"description\":\"Run\",\"cmd\":\"true\"}";
const run_encoded = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}";

fn bashCall(comptime id: []const u8) store_module.TestingCall {
    return .{ .item_id = id, .name = "bash", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = run_encoded, .decoded_arguments = run_arguments };
}

fn longText(arena: Allocator, first: []const u8, last: []const u8) ![]u8 {
    const text = try arena.alloc(u8, long_bytes);
    @memset(text, ' ');
    @memcpy(text[0..first.len], first);
    @memcpy(text[text.len - last.len ..], last);
    return text;
}

fn seed(arena: Allocator, tmp: *std.testing.TmpDir, path: []const u8, variant: Variant) !Seed {
    var storage: Store = undefined;
    try store_module.opening.open(&storage, io, path, selector);
    var closed = false;
    defer if (!closed) storage.close() catch {};
    const database = storage.sqliteDatabase();
    const all_tools: []const []const u8 = &.{ "bash", "message_agent", "read_transcript" };

    const healthy = try configure(&storage, "healthy", &.{"bash"}, "bypass", false);
    try testing.submitTestMessage(&storage, tmp, "h1", "h1", healthy.slice(), "healthy heron asks");
    try answer(&storage, tmp, try admit(&storage), "h1a", "healthy heron answered");
    try catchUp(&storage);
    try storage.settle();

    const tables = try schemaTables(arena, database);
    var before: std.StringHashMapUnmanaged(void) = .empty;
    for (tables) |table| for (try rowKeys(arena, database, table)) |key|
        try before.put(arena, try std.fmt.allocPrint(arena, "{s}|{s}", .{ table.name, key }), {});

    var victims: std.ArrayList(Id) = .empty;
    const victim = try configure(&storage, "victim", all_tools, "bypass", true);
    try victims.append(arena, victim);

    try testing.submitTestMessageParts(&storage, tmp, "v-parts", victim.slice(), &.{ .{ .bytes = "walrus picture" }, .{ .bytes = image, .kind = .{ .image = .{} } } });
    {
        const binding = try admit(&storage);
        try testing.settleItemsForTesting(&storage, tmp, binding, &.{
            "{\"type\":\"reasoning\",\"id\":\"why\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"walrus thinking\"}],\"encrypted_content\":\"opaque\"}",
            "{\"type\":\"message\",\"id\":\"said\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"walrus answered\"}]}",
        }, "walrus answered");
    }

    try testing.submitTestMessage(&storage, tmp, "v-tool", "v-tool", victim.slice(), "walrus runs a tool");
    try store_module.settleCallsForTesting(&storage, tmp, try admit(&storage), "v-calls", &.{bashCall("first-run")});
    {
        const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
        _ = try storage.settleActionAttempt(action, .succeeded, "walrus tool output", .{});
    }
    try answer(&storage, tmp, try admit(&storage), "v-after-tool", "walrus tool done");

    const child = try configure(&storage, "victim-child", &.{"bash"}, "bypass", false);
    try victims.append(arena, child);
    try testing.attach(&storage, victim.slice(), child.slice());
    try testing.submitTestMessage(&storage, tmp, "v-send", "v-send", victim.slice(), "walrus sends mail");
    {
        const sent = try std.json.Stringify.valueAlloc(arena, .{ .id = child.slice(), .text = "walrus mail body" }, .{});
        const quoted = try std.json.Stringify.valueAlloc(arena, sent, .{});
        const message: store_module.TestingCall = .{ .item_id = "mail-call", .name = "message_agent", .encoded_call_id = "mail-call", .decoded_call_id = "mail-call", .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = sent };
        try store_module.settleCallsForTesting(&storage, tmp, try admit(&storage), "v-mail", &.{message});
        const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action.binding;
        _ = try storage.postAgentMessage(action, child.slice(), "walrus mail body", .{});
        try testing.drainPeerMail(&storage);
    }
    {
        var turns: usize = 0;
        while (try storage.admitNextModelAttempt(.{})) |admitted| : (turns += 1) {
            std.debug.assert(turns < 8);
            try answer(&storage, tmp, admitted.permit.binding, "v-drain", "walrus child answered");
            try testing.drainPeerMail(&storage);
        }
    }

    try testing.submitTestMessage(&storage, tmp, "v-over", "v-over", victim.slice(), "walrus overflows");
    {
        try storage.settleModelAttemptFailure(try admit(&storage), .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
        try testing.settleCompactionForTesting(&storage, tmp, try admit(&storage), &.{.compaction});
        try answer(&storage, tmp, try admit(&storage), "v-compacted", "walrus after compaction");
    }

    {
        var buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try testing.canonicalCwd(io, &buffer);
        var update = try testing.completeConfiguration("victim-update", victim.slice(), workspace, "model-b");
        try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    }

    const waiting = try configure(&storage, "victim-waiting", &.{"bash"}, "ask", false);
    try victims.append(arena, waiting);
    try testing.submitTestMessage(&storage, tmp, "w-ask", "w-ask", waiting.slice(), "walrus wants approval");
    try store_module.settleCallsForTesting(&storage, tmp, try admit(&storage), "w-calls", &.{bashCall("needs-approval")});
    try testing.submitTestMessage(&storage, tmp, "w-queued", "w-queued", waiting.slice(), "walrus queued behind approval");

    const running = try configure(&storage, "victim-running", &.{"bash"}, "bypass", false);
    try victims.append(arena, running);
    try testing.submitTestMessage(&storage, tmp, "u-run", "u-run", running.slice(), "walrus runs when the host stops");
    try store_module.settleCallsForTesting(&storage, tmp, try admit(&storage), "u-calls", &.{bashCall("in-flight")});
    _ = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;

    const asking = try configure(&storage, "victim-asking", &.{"bash"}, "bypass", false);
    try victims.append(arena, asking);
    try testing.submitTestMessage(&storage, tmp, "m-ask", "m-ask", asking.slice(), "walrus model call in flight");
    _ = try admit(&storage);

    try catchUp(&storage);
    const medium = try longText(arena, "walrus middle", "midtail");
    try testing.submitTestMessage(&storage, tmp, "v-mid", "v-mid", victim.slice(), try std.mem.concat(arena, u8, &.{ "walrus middle", medium[medium.len - 400 ..] }));
    try testing.submitTestMessage(&storage, tmp, "v-long", "v-long", victim.slice(), try longText(arena, "walrus longhead", "longtail"));
    switch (variant) {
        .partial => {
            try std.testing.expect(try storage.catchUpCorpus());
            try std.testing.expect(try storage.catchUpCorpus());
        },
        .unindexed => {},
        .indexed => try catchUp(&storage),
    }
    try storage.settle();

    var rows: std.ArrayList(Row) = .empty;
    for (tables) |table| for (try rowKeys(arena, database, table)) |key| {
        if (before.contains(try std.fmt.allocPrint(arena, "{s}|{s}", .{ table.name, key }))) continue;
        var order: []const u8 = try std.fmt.allocPrint(arena, "{s}|{s}", .{ table.name, key });
        for (victims.items, 0..) |*id, role| order = try std.mem.replaceOwned(u8, arena, order, id.slice(), try std.fmt.allocPrint(arena, "session{d}", .{role}));
        try rows.append(arena, .{ .table = table.name, .where = key, .order = order });
    };
    std.mem.sort(Row, rows.items, {}, Row.before);

    var positions: std.ArrayList(Position) = .empty;
    var admissions: std.ArrayList(Position) = .empty;
    var actions: std.ArrayList(Position) = .empty;
    var keys: std.ArrayList([]const u8) = .empty;
    var operations: std.ArrayList(Position) = .empty;
    for (try query(arena, database, "SELECT session_ref,session_position FROM conversation_entry UNION SELECT session_ref,admission_position FROM admission WHERE admission_position IS NOT NULL")) |row| {
        const owner = try Id.from(row[0]);
        if (!owner.eql(victim.slice())) continue;
        try positions.append(arena, .{ .session = owner, .value = std.fmt.parseInt(u64, row[1], 10) catch continue });
    }
    for (try query(arena, database, "SELECT session_ref,admission_id,command_key FROM admission")) |row| {
        const owner = try Id.from(row[0]);
        if (owner.eql(healthy.slice())) continue;
        try admissions.append(arena, .{ .session = owner, .value = try std.fmt.parseInt(u64, row[1], 10) });
        if (row[2].len != 0 and owner.eql(victim.slice())) try keys.append(arena, row[2]);
    }
    for (try query(arena, database, "SELECT session_ref,action_id FROM action_operation")) |row|
        try actions.append(arena, .{ .session = try Id.from(row[0]), .value = try std.fmt.parseInt(u64, row[1], 10) });
    for (try query(arena, database, try std.fmt.allocPrint(arena, "SELECT operation_id FROM model_call WHERE session_ref='{s}' ORDER BY operation_id LIMIT 4", .{victim.slice()}))) |row|
        try operations.append(arena, .{ .session = victim, .value = try std.fmt.parseInt(u64, row[0], 10) });

    const pending = try query(arena, database, try std.fmt.allocPrint(arena, "SELECT action_id FROM action_operation WHERE session_ref='{s}'", .{waiting.slice()}));

    var chunks: std.ArrayList([]const u8) = .empty;
    for (try query(arena, database, try std.fmt.allocPrint(arena, "SELECT min(f.rowid) FROM corpus_fts f JOIN corpus_publication p ON p.key=f.rowid/16777216 WHERE p.session_ref<>'{s}' GROUP BY p.key", .{healthy.slice()}))) |row|
        try chunks.append(arena, row[0]);

    closed = true;
    try storage.close();
    return .{
        .chunks = chunks.items,
        .path = path,
        .healthy = healthy,
        .victim = victim,
        .waiting = waiting,
        .victims = victims.items,
        .tables = tables,
        .rows = rows.items,
        .positions = positions.items,
        .admissions = admissions.items,
        .actions = actions.items,
        .keys = keys.items,
        .operations = operations.items,
        .pending_action = try std.fmt.parseInt(u64, pending[0][0], 10),
    };
}

const Mutation = struct {
    class: enum { row, table, column, text, queue },
    table: []const u8,
    column: []const u8 = "",
    value: []const u8 = "",
    where: []const u8 = "",
    sql: [:0]const u8,
    ignore_checks: bool = false,
    variant: Variant = .partial,
};

fn tableOf(plan: *const Seed, name: []const u8) Table {
    for (plan.tables) |table| if (std.mem.eql(u8, table.name, name)) return table;
    unreachable;
}

const integer_values = [_]struct { name: []const u8, sql: []const u8 }{
    .{ .name = "null", .sql = "NULL" },
    .{ .name = "zero", .sql = "0" },
    .{ .name = "minus-one", .sql = "-1" },
    .{ .name = "past-u32", .sql = "4294967296" },
    .{ .name = "largest", .sql = "9223372036854775807" },
    .{ .name = "dangling", .sql = "999999937" },
};

fn columnMutations(arena: Allocator, out: *std.ArrayList(Mutation), table: Table, column: Column, where: []const u8, variant: Variant, class: @FieldType(Mutation, "class")) !void {
    if (column.text or column.blob) {
        const n = column.name;
        const cast = if (column.blob) "BLOB" else "TEXT";
        const damaged = [_]struct { name: []const u8, expression: []const u8 }{
            .{ .name = "null", .expression = "NULL" },
            .{ .name = "cut-short", .expression = try std.fmt.allocPrint(arena, "substr({s},1,length({s})/2)", .{ n, n }) },
            .{ .name = "emptied", .expression = if (column.blob) "x''" else "''" },
            .{ .name = "one-byte", .expression = try std.fmt.allocPrint(arena, "CAST(substr(CAST({s} AS BLOB),1,length(CAST({s} AS BLOB))/2)||CASE WHEN substr(CAST({s} AS BLOB),length(CAST({s} AS BLOB))/2+1,1)=x'5A' THEN x'59' ELSE x'5A' END||substr(CAST({s} AS BLOB),length(CAST({s} AS BLOB))/2+2) AS {s})", .{ n, n, n, n, n, n, cast }) },
            .{ .name = "malformed-utf8", .expression = "" },
            .{ .name = "malformed-same-length", .expression = try std.fmt.allocPrint(arena, "CAST(x'61'||unhex(replace(hex(zeroblob(length(CAST({s} AS BLOB))-1)),'00','80')) AS {s})", .{ n, cast }) },
        };
        for (damaged) |damage| {
            if (column.not_null and std.mem.eql(u8, damage.name, "null")) continue;
            var expression = damage.expression;
            if (std.mem.eql(u8, damage.name, "malformed-utf8")) {
                var hex: std.ArrayList(u8) = .empty;
                try hex.appendSlice(arena, "CAST(x'61");
                for (0..160) |_| try hex.appendSlice(arena, "80");
                try hex.print(arena, "' AS {s})", .{cast});
                expression = hex.items;
            }
            const guard = if (std.mem.eql(u8, damage.name, "null")) "" else try std.fmt.allocPrint(arena, " AND {s} IS NOT NULL", .{n});
            try out.append(arena, .{
                .class = if (class == .column) .text else class,
                .table = table.name,
                .column = n,
                .value = damage.name,
                .where = where,
                .sql = try std.fmt.allocPrintSentinel(arena, "UPDATE {s} SET {s}={s} WHERE ({s}){s}", .{ table.name, n, expression, where, guard }, 0),
                .ignore_checks = true,
                .variant = variant,
            });
        }
        return;
    }
    for (integer_values) |value| {
        if (column.not_null and std.mem.eql(u8, value.name, "null")) continue;
        try out.append(arena, .{
            .class = class,
            .table = table.name,
            .column = column.name,
            .value = value.name,
            .where = where,
            .sql = try std.fmt.allocPrintSentinel(arena, "UPDATE {s} SET {s}={s} WHERE ({s}) AND {s} IS NOT {s}", .{ table.name, column.name, value.sql, where, column.name, value.sql }, 0),
            .variant = variant,
        });
    }
}

fn mutations(arena: Allocator, plans: *const std.EnumArray(Variant, Seed), variants: []const Variant) ![]const Mutation {
    const plan = plans.getPtrConst(.partial);
    var out: std.ArrayList(Mutation) = .empty;
    for (plan.rows) |row| {
        try out.append(arena, .{ .class = .row, .table = row.table, .where = row.where, .sql = try std.fmt.allocPrintSentinel(arena, "DELETE FROM {s} WHERE {s}", .{ row.table, row.where }, 0) });
    }
    for (plan.tables) |table| {
        var all: std.ArrayList(u8) = .empty;
        for (plan.rows) |row| if (std.mem.eql(u8, row.table, table.name)) try all.print(arena, "{s}({s})", .{ if (all.items.len == 0) "" else " OR ", row.where });
        if (all.items.len == 0) continue;
        try out.append(arena, .{ .class = .table, .table = table.name, .sql = try std.fmt.allocPrintSentinel(arena, "DELETE FROM {s} WHERE {s}", .{ table.name, all.items }, 0) });
    }
    for (plan.tables) |table| for (plan.rows) |row| {
        if (!std.mem.eql(u8, row.table, table.name)) continue;
        for (table.columns) |column| try columnMutations(arena, &out, table, column, row.where, .partial, .column);
    };
    for (variants) |variant| {
        const state = plans.getPtrConst(variant);
        const newest = "key=(SELECT max(key) FROM corpus_publication)";
        const oldest_victim = try std.fmt.allocPrint(arena, "key=(SELECT key FROM corpus_publication WHERE session_ref='{s}' ORDER BY key DESC LIMIT 1)", .{state.victim.slice()});
        for ([_]struct { []const u8, []const u8 }{ .{ "newest", newest }, .{ "victim-newest", oldest_victim }, .{ "all", "1" } }) |deletion| {
            try out.append(arena, .{ .class = .queue, .table = "corpus_publication", .value = deletion[0], .sql = try std.fmt.allocPrintSentinel(arena, "DELETE FROM corpus_publication WHERE {s}", .{deletion[1]}, 0), .variant = variant });
        }
        const store = tableOf(state, "store");
        for (store.columns) |column| {
            if (!std.mem.startsWith(u8, column.name, "corpus_")) continue;
            try columnMutations(arena, &out, store, column, "1", variant, .queue);
            for ([_]struct { []const u8, []const u8 }{ .{ "one", "1" }, .{ "2^24", "16777216" } }) |extra| {
                try out.append(arena, .{ .class = .queue, .table = "store", .column = column.name, .value = extra[0], .sql = try std.fmt.allocPrintSentinel(arena, "UPDATE store SET {s}={s} WHERE {s} IS NOT {s}", .{ column.name, extra[1], column.name, extra[1] }, 0), .variant = variant });
            }
        }
        const publication = tableOf(state, "corpus_publication");
        for (publication.columns) |column| try columnMutations(arena, &out, publication, column, newest, variant, .queue);
    }
    for (variants) |variant| {
        const store = tableOf(plans.getPtrConst(variant), "store");
        var checkpoints: std.ArrayList(Mutation) = .empty;
        for (store.columns) |column| if (std.mem.startsWith(u8, column.name, "corpus_")) try columnMutations(arena, &checkpoints, store, column, "1", variant, .queue);
        for (checkpoints.items) |checkpoint| {
            for ([_]struct { []const u8, []const u8 }{ .{ "newest", "key=(SELECT max(key) FROM corpus_publication)" }, .{ "all", "1" } }) |deletion| {
                var pair = checkpoint;
                pair.value = try std.fmt.allocPrint(arena, "{s}+{s}-publication-deleted", .{ checkpoint.value, deletion[0] });
                pair.sql = try std.fmt.allocPrintSentinel(arena, "DELETE FROM corpus_publication WHERE {s}; {s}", .{ deletion[1], checkpoint.sql }, 0);
                try out.append(arena, pair);
            }
        }
    }
    if (std.mem.indexOfScalar(Variant, variants, .unindexed) != null) {
        const state = plans.getPtrConst(.unindexed);
        const content = tableOf(state, "content");
        for (state.rows) |row| {
            if (!std.mem.eql(u8, row.table, content.name)) continue;
            for (content.columns) |column| {
                if (std.mem.eql(u8, column.name, "payload")) try columnMutations(arena, &out, content, column, row.where, .unindexed, .column);
            }
        }
    }
    if (std.mem.indexOfScalar(Variant, variants, .indexed) != null) {
        const eighty: [160][2]u8 = @splat("80".*);
        const broken = "CAST(x'61" ++ @as([320]u8, @bitCast(eighty)) ++ "' AS TEXT)";
        for (plans.getPtrConst(.indexed).chunks) |chunk| {
            try out.append(arena, .{ .class = .text, .table = "corpus_fts", .column = "body", .value = "malformed-utf8-reindexed", .where = chunk, .sql = try std.fmt.allocPrintSentinel(arena, "UPDATE corpus_fts SET body=" ++ broken ++ " WHERE rowid={s}", .{chunk}, 0), .variant = .indexed });
        }
    }
    for (plan.rows) |row| if (std.mem.eql(u8, row.table, "session_state")) inline for (.{ "detail", "context" }) |column| try savedStateMutations(arena, &out, row.where, column);
    return out.items;
}

const saved_state_scalars = 40;

fn savedStateMutations(arena: Allocator, out: *std.ArrayList(Mutation), where: []const u8, comptime column: []const u8) !void {
    for (0..saved_state_scalars) |at| {
        const scalar = try std.fmt.allocPrint(arena, "(SELECT fullkey FROM json_tree(nullif(" ++ column ++ ",'')) WHERE type IN ('integer','true','false') AND key IS NOT 'v' ORDER BY id LIMIT 1 OFFSET {d})", .{at});
        for ([_]struct { name: []const u8, json: []const u8 }{
            .{ .name = "zero", .json = "0" },
            .{ .name = "one", .json = "1" },
            .{ .name = "largest-count", .json = "281474976710655" },
            .{ .name = "largest", .json = "9223372036854775807" },
            .{ .name = "true", .json = "json('true')" },
            .{ .name = "false", .json = "json('false')" },
        }) |value| try out.append(arena, .{
            .class = .text,
            .table = "session_state",
            .column = column,
            .value = try std.fmt.allocPrint(arena, "{s}-at-{d}", .{ value.name, at }),
            .where = where,
            .sql = try std.fmt.allocPrintSentinel(arena, "UPDATE session_state SET " ++ column ++ "=json_set(" ++ column ++ ",{s},{s}) WHERE ({s}) AND {s} IS NOT NULL AND json_set(" ++ column ++ ",{s},{s}) IS NOT " ++ column, .{ scalar, value.json, where, scalar, scalar, value.json }, 0),
            .ignore_checks = true,
        });
    }
}

const Outcome = struct {
    status: u16 = 0,
    code: []const u8 = "",
    count: usize = 0,
};

const World = struct {
    arena: Allocator,
    plan: *const Seed,
    dir: std.testing.TmpDir,
    root: []const u8,
    database: []const u8,
    storage: *Store,
    open: bool,
    ended_fenced: bool,
    lease: platform.StoreLease,
    host: Fixture,
    parts: TestParts,
    records: [8]@import("execution.zig").CustodyRecord,
    execution: execution_owner.Execution,
    retention: output_retention.Queue,
    served: *providers_module.Providers,
    diagnostics: HostDiagnostics,
    stream: *HostDiagnostics,
    next_key: usize,

    fn create(arena: Allocator, plan: *const Seed, served: *providers_module.Providers) !*World {
        const w = try arena.create(World);
        w.arena = arena;
        w.plan = plan;
        w.dir = std.testing.tmpDir(.{ .iterate = true });
        errdefer w.dir.cleanup();
        w.served = served;
        w.next_key = 0;
        var buffer: [protocol.max_store_bytes]u8 = undefined;
        w.root = try arena.dupe(u8, buffer[0..try w.dir.dir.realPath(io, &buffer)]);
        w.database = try std.fmt.allocPrint(arena, "{s}/store.sqlite3", .{w.root});
        try std.Io.Dir.copyFileAbsolute(plan.path, w.database, io, .{});
        w.storage = try arena.create(Store);
        w.open = false;
        w.ended_fenced = false;
        return w;
    }

    fn openStore(w: *World) !void {
        try store_module.opening.openTarget(w.storage, io, .{ .sqlite = w.database }, selector, .{ .testing_oracles = false });
        errdefer w.storage.close() catch {};
        w.lease = .{ .io = io, .paths = .{}, .store_dir = w.dir.dir, .lock_file = null };
        try w.lease.paths.store_identity.set(w.root);
        try w.lease.paths.scratch.set(w.root);
        w.host = .{ .io = io, .allocator = gpa, .lease = &w.lease, .store = w.storage, .providers = w.served, .model_lists = .init(io, gpa, w.served) };
        errdefer w.host.model_lists.deinit();
        w.diagnostics = try HostDiagnostics.open(io, w.dir.dir, HostDiagnostics.default_cap_bytes);
        w.restartLifecycle();
        w.retention = output_retention.Queue.initialize(io, w.root, .{ .used = &w.host.scratch_used, .limit = 64 << 20 }, &.{});
        w.host.retention = &w.retention;
        w.open = true;
    }

    fn close(w: *World) !void {
        if (!w.open) return;
        w.open = false;
        w.host.model_lists.deinit();
        w.diagnostics.close();
        try w.storage.close();
    }

    fn restartLifecycle(w: *World) void {
        w.parts.attach(&w.host, &w.lease);
        w.host.lifecycle.attachDiagnostics(&w.diagnostics);
        w.records = @splat(.{});
        w.execution.init(&w.records, null, &w.parts.lifecycle, &w.host.scratch_used, null);
    }

    fn destroy(w: *World) void {
        w.close() catch {};
        w.dir.cleanup();
    }

    fn fenced(w: *World) bool {
        const phase = w.host.lifecycle.phase.load(.acquire);
        return w.ended_fenced or w.storage.isFenced() or phase == .fenced or phase == .stopping;
    }

    fn fenceCause(w: *World) ![]const u8 {
        const line = w.dir.dir.readFileAlloc(io, "diagnostics/host-1.jsonl", w.arena, .limited(1 << 20)) catch return "store fenced, no line";
        const at = std.mem.indexOf(u8, line, "\"phase\":") orelse return "store fenced, no line";
        const end = std.mem.indexOfAnyPos(u8, line, at, "}\n") orelse line.len;
        return line[at..end];
    }
};

const Kind = enum { list, current, full, page, search_activity, activity_content, parts, part_content, result, command, action, arguments, call_id, failed_response, skills, search, diagnostics, message, configure, permission, stop, archive, pin, retry };

const Step = struct {
    name: []const u8,
    action: union(enum) {
        request: struct { kind: Kind, request: wire_request.Request, healthy: bool = false },
        host,
        index,
        healthy_message: struct { word: []const u8, run_host: bool },
    },
};

fn readRequest(arena: Allocator, out: *std.ArrayList(Step), kind: Kind, healthy: bool, request: wire_request.Request, comptime format: []const u8, args: anytype) !void {
    try out.append(arena, .{ .name = try std.fmt.allocPrint(arena, format, args), .action = .{ .request = .{ .kind = kind, .request = request, .healthy = healthy } } });
}

fn sessionReads(arena: Allocator, out: *std.ArrayList(Step), plan: *const Seed, session: Id, healthy: bool, deep: bool, who: []const u8) !void {
    _ = plan;
    try readRequest(arena, out, .current, healthy, .{ .inspect_session = .{ .session = session, .profile = .current } }, "{s} inspect current", .{who});
    try readRequest(arena, out, .page, healthy, .{ .activity_page = .{ .session = session, .direction = .backward } }, "{s} history newest", .{who});
    if (!deep) return;
    try readRequest(arena, out, .full, healthy, .{ .inspect_session = .{ .session = session, .profile = .full } }, "{s} inspect full", .{who});
    try readRequest(arena, out, .page, healthy, .{ .activity_page = .{ .session = session } }, "{s} history oldest", .{who});
    try readRequest(arena, out, .page, healthy, .{ .activity_page = .{ .session = session, .direction = .backward, .view = .grouped } }, "{s} history grouped", .{who});
    try readRequest(arena, out, .page, healthy, .{ .activity_page = .{ .session = session, .direction = .backward, .view = .expanded } }, "{s} history expanded", .{who});
    var search: protocol.ActivitySearch = .{ .session = session };
    try search.query.set(if (healthy) "heron" else "walrus");
    try readRequest(arena, out, .search_activity, healthy, .{ .activity_search = search }, "{s} search within", .{who});
    try readRequest(arena, out, .diagnostics, healthy, .{ .diagnostics = .{ .store = .{}, .request = .{ .session = session } } }, "{s} diagnostics", .{who});
}

fn sessionSearch(arena: Allocator, out: *std.ArrayList(Step), phase: []const u8) !void {
    for ([_][]const u8{ "heron", "walrus", "longtail", "victim", "a" }) |word| {
        const api = @import("session_search.zig");
        try readRequest(arena, out, .search, std.mem.eql(u8, word, "heron"), .{ .session_search = .{ .request = .{ .start = .{ .query = try api.Query.from(word) } } } }, "session search {s} {s}", .{ word, phase });
    }
}

fn steps(arena: Allocator, plan: *const Seed) ![]const Step {
    var out: std.ArrayList(Step) = .empty;
    try readRequest(arena, &out, .list, true, .{ .list_sessions = .{} }, "session list", .{});
    try sessionReads(arena, &out, plan, plan.healthy, true, true, "healthy");
    try sessionReads(arena, &out, plan, plan.victim, false, true, "victim");
    for (plan.victims[1..], 1..) |other, index| try sessionReads(arena, &out, plan, other, false, false, try std.fmt.allocPrint(arena, "victim-other-{d}", .{index}));
    for (plan.positions) |position| {
        try readRequest(arena, &out, .activity_content, false, .{ .activity_content = .{ .session = position.session, .position = position.value } }, "victim content at {d}", .{position.value});
    }
    for (plan.admissions) |admission| {
        if (!admission.session.eql(plan.victim.slice())) continue;
        try readRequest(arena, &out, .parts, false, .{ .public_parts = .{ .session = admission.session, .owner = .{ .message = admission.value } } }, "victim parts of message {d}", .{admission.value});
        try readRequest(arena, &out, .part_content, false, .{ .public_part_content = .{ .session = admission.session, .owner = .{ .message = admission.value }, .part = 0, .stream = true } }, "victim part 0 of message {d}", .{admission.value});
    }
    for (plan.keys) |key| {
        var result: protocol.ReadResult = .{};
        try result.key.set(key);
        try readRequest(arena, &out, .result, false, .{ .read_result = result }, "victim result {s}", .{key});
        var observe: protocol.ObserveCommand = .{};
        try observe.key.set(key);
        try readRequest(arena, &out, .command, false, .{ .observe_command = observe }, "victim command {s}", .{key});
    }
    for (plan.actions) |action| {
        const read: protocol.ReadActionArguments = .{ .session = action.session, .action_id = action.value };
        try readRequest(arena, &out, .action, false, .{ .read_action = .{ .session = action.session, .action_id = action.value } }, "victim action {d}", .{action.value});
        try readRequest(arena, &out, .arguments, false, .{ .read_action_arguments = read }, "victim arguments {d}", .{action.value});
        try readRequest(arena, &out, .call_id, false, .{ .read_action_call_id = read }, "victim call id {d}", .{action.value});
    }
    for (plan.operations) |operation|
        try readRequest(arena, &out, .failed_response, false, .{ .inspect_session = .{ .session = operation.session, .failed_response = .{ .operation = operation.value, .attempt = 1, .part = .body } } }, "victim failed response of call {d}", .{operation.value});
    try readRequest(arena, &out, .skills, true, .{ .skill_suggestions = .{ .session = plan.healthy } }, "healthy skills", .{});
    try readRequest(arena, &out, .skills, false, .{ .skill_suggestions = .{ .session = plan.victim } }, "victim skills", .{});
    try sessionSearch(arena, &out, "before host");
    try out.append(arena, .{ .name = "healthy message before host", .action = .{ .healthy_message = .{ .word = "osprey", .run_host = false } } });
    try out.append(arena, .{ .name = "index", .action = .index });
    try readRequest(arena, &out, .search, false, .{ .session_search = .{ .request = .{ .start = .{ .query = try @import("session_search.zig").Query.from("a") } } } }, "session search a after index", .{});
    try out.append(arena, .{ .name = "host run", .action = .host });
    try sessionSearch(arena, &out, "after host");
    try readRequest(arena, &out, .list, true, .{ .list_sessions = .{} }, "session list after host", .{});
    try sessionReads(arena, &out, plan, plan.victim, false, true, "victim after host");

    var decision: protocol.PermissionDecisionCommand = .{ .action_id = plan.pending_action, .decision = .allow_once };
    try decision.session.set(plan.waiting.slice());
    try decision.key.set("sweep-allow");
    try readRequest(arena, &out, .permission, false, .{ .permission_decision = decision }, "allow victim action", .{});
    for ([_]Id{ plan.victim, plan.waiting }, 0..) |session, index| {
        var message: wire_request.MessageCommand = .{};
        try message.session.set(session.slice());
        try message.key.set(try std.fmt.allocPrint(arena, "sweep-message-{d}", .{index}));
        try readRequest(arena, &out, .message, false, .{ .message = message }, "message victim {d}", .{index});
    }
    var buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try testing.canonicalCwd(io, &buffer);
    const update = try testing.completeConfiguration("sweep-update", plan.victim.slice(), workspace, "model-c");
    try readRequest(arena, &out, .configure, false, .{ .configure = update }, "configure victim", .{});
    try out.append(arena, .{ .name = "host run after victim commands", .action = .host });
    for ([_]Id{ plan.victim, plan.waiting }, 0..) |session, index| {
        var stop: protocol.SessionStopCommand = .{};
        try stop.session.set(session.slice());
        try stop.key.set(try std.fmt.allocPrint(arena, "sweep-stop-{d}", .{index}));
        try readRequest(arena, &out, .stop, false, .{ .session_stop = stop }, "stop victim {d}", .{index});
    }
    try out.append(arena, .{ .name = "host run after stop", .action = .host });
    try out.append(arena, .{ .name = "healthy message then search", .action = .{ .healthy_message = .{ .word = "kestrel", .run_host = true } } });
    try sessionReads(arena, &out, plan, plan.healthy, true, true, "healthy at end");
    return out.items;
}

fn errorCode(arena: Allocator, body: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, body, "\"code\":\"") orelse return "";
    const start = at + "\"code\":\"".len;
    const end = std.mem.indexOfScalarPos(u8, body, start, '"') orelse return "";
    return arena.dupe(u8, body[start..end]);
}

const Sink = struct {
    pub fn visit(_: *@This(), _: protocol_reply.Current.Attention) !void {}
};

fn decodeReply(w: *World, kind: Kind, request: *const wire_request.Request, status: u16, body: []const u8) !usize {
    const arena = w.arena;
    const file = try w.dir.dir.createFile(io, "client-reply", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, body, 0);
    const report: protocol_reply.ReportReply = if (status == 200) .{ .report = .{ .bytes = body.len } } else .{ .command = .{ .status = status, .body = body } };
    const command: protocol_reply.CommandReply = .{ .status = status, .body = body };
    switch (kind) {
        .list => {
            if (status != 200) {
                _ = try protocol_reply.decodeReadFailure(command, false);
                return 0;
            }
            const list = try protocol_reply.SessionListReply.decode(io, file, null, .{}, report);
            return list.page.count;
        },
        .current => {
            const current = try protocol_reply.CurrentReply.decode(io, file, request.inspect_session.session.slice(), report);
            if (current != .current) return 0;
            var sink: Sink = .{};
            try current.current.traverse(io, file, &sink);
            return 1;
        },
        .page => {
            if (status != 200) {
                _ = try protocol_reply.decodeReadFailure(command, false);
                return 0;
            }
            const asked = &request.activity_page;
            const page = try arena.create(protocol_reply.ActivityPage);
            page.* = try protocol_reply.ActivityPage.parse(body, .{ .end = asked.end, .position = asked.position, .ordinal = asked.ordinal, .direction = asked.direction, .view = asked.view, .kinds = asked.kinds, .limit = asked.limit });
            return @import("activity_window.zig").Row.count(&page.facts);
        },
        .parts => {
            const asked = &request.public_parts;
            const decoded = try protocol_reply.PublicPartsReply.decode(io, file, report, .{ .session = asked.session.slice(), .owner = asked.owner });
            return if (decoded == .list) decoded.list.count else 0;
        },
        .search => {
            const decoded = try protocol_reply.SessionSearchReply.decode(io, file, report);
            if (decoded != .page) return error.SearchRefused;
            const page = &decoded.page;
            var healthy: usize = 0;
            for (page.hits[0..page.count]) |*hit| if (hit.session.eql(w.plan.healthy.slice())) {
                healthy += 1;
            };
            return healthy * 100 + page.count + @as(usize, if (page.status != .ready or page.catching_up) 1000 else 0);
        },
        .command => {
            _ = try protocol_reply.ObservationReply.parse(command, request.observe_command.key.slice(), null);
            return 0;
        },
        .message => {
            const sent = &request.message;
            const target: protocol_reply.MutationTarget = .{ .message = .{ .bytes = sent.text.length, .digest = sent.text.digest, .creates_session = false } };
            return mutationCount(protocol_reply.decodeMutationReply(command, sent.session.slice(), target));
        },
        .configure => return mutationCount(protocol_reply.decodeMutationReply(command, request.configure.session.slice(), .configure)),
        .stop => return mutationCount(protocol_reply.decodeMutationReply(command, request.session_stop.session.slice(), .session_stop)),
        .permission => {
            const sent = &request.permission_decision;
            return mutationCount(protocol_reply.decodeMutationReply(command, sent.session.slice(), .{ .permission_decision = .{ .action = sent.action_id, .decision = sent.decision } }));
        },
        else => {
            if (status != 200) {
                _ = try protocol_reply.decodeReadFailure(command, kind == .result);
                return 0;
            }
            return body.len;
        },
    }
}

fn mutationCount(reply: protocol_reply.MutationReply) !usize {
    if (reply.answer) |_| return @intFromBool(reply.isAccepted()) else |err| switch (err) {
        error.InvalidResponse, error.RequestBindingMismatch => return err,
        else => return 0,
    }
}

fn send(w: *World, step: anytype) !Outcome {
    return (try exchange(w, step)).outcome;
}

const Exchange = struct { outcome: Outcome, body: []const u8 = "" };

fn exchange(w: *World, step: anytype) !Exchange {
    const arena = w.arena;
    var request = step.request;
    var offer = try SessionEnvironments.Offer.init(gpa, 0);
    var offered = false;
    defer if (!offered) offer.deinit(gpa);
    var message_file: ?std.Io.File = null;
    defer if (message_file) |file| file.close(io);
    if (request == .message) {
        const text = "sweep walrus again";
        const file = try w.dir.dir.createFile(io, "sweep-input", .{ .read = true });
        try file.writeStreamingAll(io, text);
        message_file = file;
        request.message.text = .{ .state = .value, .file = file, .length = text.len, .digest = protocol.contentDigest(text) };
        offered = true;
    }
    switch (request) {
        inline else => |*payload| if (@typeInfo(@TypeOf(payload.*)) == .@"struct" and @hasField(@TypeOf(payload.*), "store")) try payload.store.set(w.root),
    }
    var replies = server_replies.Replies.init(server_replies.testing_parts.sharedOf(&w.host), server_replies.testing_parts.factsOf(&w.host), &w.execution);
    var retained: ?named_scratch.Owner = null;
    var reply: server_reply.Reply = undefined;
    reply.init(io, gpa, null);
    defer reply.deinit();
    try server_replies.testing_parts.prepare(&replies, &reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 1, .accepted_at_ns = 0, .request = &request, .environment = if (request == .message) &offer else null, .parts = null, .retained_scratch = &retained });
    const wire = server_reply.sentWire(io, gpa, &reply) catch |err| {
        if (w.storage.isFenced()) w.host.lifecycle.fenceDispatch("public content", err);
        return .{ .outcome = .{ .status = 1, .code = @errorName(err) } };
    };
    defer gpa.free(wire);
    if (wire.len < 12) return .{ .outcome = .{ .status = 2, .code = "no reply" } };
    const status = try std.fmt.parseInt(u16, wire[9..12], 10);
    const body = try arena.dupe(u8, server_reply.bodyOf(wire));
    var outcome: Outcome = .{ .status = status, .code = if (status == 200) "" else try errorCode(arena, body) };
    if (w.fenced()) return .{ .outcome = outcome, .body = body };
    switch (step.kind) {
        .activity_content, .part_content, .arguments, .call_id => outcome.count = if (status == 200) body.len else 0,
        else => outcome.count = decodeReply(w, step.kind, &request, status, body) catch |err| {
            return .{ .outcome = .{ .status = 3, .code = try std.fmt.allocPrint(arena, "client refused {d} reply: {s}", .{ status, @errorName(err) }) } };
        },
    }
    return .{ .outcome = outcome, .body = body };
}

const Drive = struct {
    w: *World,
    provider: *Provider,
    waits: usize = 0,
    quiet: usize = 0,
    last: [3]u64 = .{ 0, 0, 0 },
    busy: bool = false,

    const max_waits = 1500;
    const quiet_waits = 12;

    fn wait(context: *anyopaque) void {
        const self: *Drive = @ptrCast(@alignCast(context));
        self.waits += 1;
        const occupied = self.w.execution.facts().custody_occupied;
        const now: [3]u64 = .{ self.w.storage.commitGeneration(), self.provider.served.load(.acquire), occupied };
        self.quiet = if (std.meta.eql(now, self.last) and occupied == 0) self.quiet + 1 else 0;
        self.last = now;
        if (self.waits >= max_waits) self.busy = true;
        if (self.busy or self.quiet >= quiet_waits) {
            self.w.ended_fenced = self.w.fenced();
            _ = self.w.host.lifecycle.advance(.ending);
            return;
        }
        self.w.storage.settle() catch {};
        self.provider.replied.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) catch {};
        self.provider.replied.reset();
    }
};

const Watchdog = struct {
    lifecycle: *server_host.Lifecycle,
    done: std.Io.Event = .unset,
    fired: std.atomic.Value(bool) = .init(false),

    fn watch(self: *Watchdog) void {
        if (self.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } })) |_| return else |_| {}
        self.fired.store(true, .release);
        _ = self.lifecycle.advance(.ending);
    }
};

fn runHost(w: *World, provider: *Provider) !Outcome {
    w.restartLifecycle();
    var drive: Drive = .{ .w = w, .provider = provider };
    w.host.lifecycle.testing_wait = .{ .context = &drive, .run = Drive.wait };
    var watchdog: Watchdog = .{ .lifecycle = w.host.lifecycle };
    const thread = try std.Thread.spawn(.{}, Watchdog.watch, .{&watchdog});
    var settings = server_execution.testing_parts.settingsOf(&w.host);
    settings.catalog_url = .off;
    server_execution.executionMain(server_execution.testing_parts.sharedOf(&w.host), settings, &w.execution);
    watchdog.done.set(io);
    thread.join();
    w.host.lifecycle.testing_wait = null;
    if (watchdog.fired.load(.acquire)) return .{ .status = 5, .code = "host loop never went quiet or waited" };
    if (drive.busy) return .{ .status = 4, .code = "host loop still busy after its wait budget" };
    if (w.ended_fenced) return .{ .status = 8, .code = "fence" };
    if (!w.fenced()) w.restartLifecycle();
    if (!w.fenced()) server_execution.drainCorpus(w.storage, server_host.nowNs(io) + 5 * std.time.ns_per_s) catch |err| {
        w.host.lifecycle.fenceDispatch("session search indexing", err);
    };
    return .{ .status = 200 };
}

fn indexAll(w: *World) Outcome {
    server_execution.drainCorpus(w.storage, server_host.nowNs(io) + 5 * std.time.ns_per_s) catch |err| {
        w.host.lifecycle.fenceDispatch("session search indexing", err);
    };
    return .{ .status = 200 };
}

fn healthyMessage(w: *World, provider: *Provider, word: []const u8, run_host: bool) !Outcome {
    w.restartLifecycle();
    w.next_key += 1;
    var key: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&key, "healthy-end-{d}", .{w.next_key});
    const text = try std.fmt.allocPrint(w.arena, "healthy {s} arrives", .{word});
    const file = try w.dir.dir.createFile(io, "healthy-input", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, text);
    var command = try testing.completeMessage(name, w.plan.healthy.slice(), file, text);
    const reply = w.storage.submitMessageWithModel(&command, null, .{});
    if (reply == .infrastructure_failure) w.host.lifecycle.fenceDispatch("message", error.CanonicalStoreFailure);
    if (w.fenced()) return .{ .status = 6, .code = "healthy message refused" };
    if (reply != .accepted) return .{ .status = 6, .code = try std.fmt.allocPrint(w.arena, "healthy message {s}", .{@tagName(reply)}) };
    const host = if (run_host) try runHost(w, provider) else indexAll(w);
    if (w.fenced() or host.status != 200) return host;
    const api = @import("session_search.zig");
    const page = try w.arena.create(api.Page);
    if (run_host and !try healthyAnswered(w, name)) return .{ .status = 6, .code = if (w.fenced()) "fence" else "healthy message never answered" };
    w.storage.searchSessions(&.{ .start = .{ .query = try api.Query.from(word) } }, page) catch |err| {
        if (w.storage.isFenced()) w.host.lifecycle.fenceDispatch("session search", err);
        return .{ .status = 6, .code = try std.fmt.allocPrint(w.arena, "healthy search {s}", .{@errorName(err)}) };
    };
    if (page.status != .ready or page.catching_up) return .{ .status = 6, .code = "search never finished indexing" };
    for (page.hits[0..page.count]) |*hit| if (hit.session.eql(w.plan.healthy.slice())) return .{ .status = 200, .count = 1 };
    return .{ .status = 6, .code = "healthy message not found by search" };
}

fn healthyAnswered(w: *World, key: []const u8) !bool {
    var read: protocol.ReadResult = .{};
    try read.key.set(key);
    const reply = try exchange(w, .{ .kind = Kind.result, .request = wire_request.Request{ .read_result = read } });
    return reply.outcome.status == 200 and std.mem.eql(u8, reply.body, "provider answer");
}

const Mode = enum { live, reopened };

fn apply(w: *World, mutation: *const Mutation) !?[]const u8 {
    const database = w.storage.sqliteDatabase();
    try sqlite.exec(database, "PRAGMA foreign_keys=OFF");
    defer sqlite.exec(database, "PRAGMA foreign_keys=ON") catch {};
    if (mutation.ignore_checks) try sqlite.exec(database, "PRAGMA ignore_check_constraints=ON");
    defer sqlite.exec(database, "PRAGMA ignore_check_constraints=OFF") catch {};
    const changed = c.sqlite3_total_changes64(database);
    if (c.sqlite3_exec(database, mutation.sql, null, null, null) != c.SQLITE_OK)
        return try w.arena.dupe(u8, std.mem.span(c.sqlite3_errmsg(database)));
    if (c.sqlite3_total_changes64(database) == changed) return "no row changed";
    return null;
}

const Report = struct {
    file: ?std.Io.File,
    offset: u64 = 0,
    quiet: bool = false,
    failures: usize = 0,

    fn failed(report: *Report, comptime format: []const u8, args: anytype) !void {
        report.failures += 1;
        if (report.quiet) return std.debug.print(format ++ "\n", args);
        return report.line(format, args);
    }

    fn line(report: *Report, comptime format: []const u8, args: anytype) !void {
        if (report.quiet) return;
        var buffer: [4096]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format ++ "\n", args) catch return;
        const file = report.file orelse return std.debug.print("{s}", .{text});
        try file.writePositionalAll(io, text, report.offset);
        report.offset += text.len;
    }
};

fn failedReply(outcome: *const Outcome, answers_damage: bool) bool {
    if (outcome.status < 100) return true;
    return outcome.status >= 500 and !(answers_damage and std.mem.eql(u8, outcome.code, "SessionDamaged"));
}

const Runner = struct {
    plan: *const Seed,
    steps: []const Step,
    served: *providers_module.Providers,
    provider: *Provider,
    baseline: []Outcome,

    fn enter(runner: *const Runner, arena: Allocator, mutation: ?*const Mutation, mode: Mode, refused: *?[]const u8) !?*World {
        const w = try World.create(arena, runner.plan, runner.served);
        errdefer w.destroy();
        w.openStore() catch |err| {
            refused.* = try std.fmt.allocPrint(arena, "open failed before damage: {s}", .{@errorName(err)});
            return err;
        };
        const change = mutation orelse return w;
        if (try apply(w, change)) |reason| {
            refused.* = reason;
            w.destroy();
            return null;
        }
        if (mode == .reopened) {
            try w.close();
            w.dir.dir.deleteFile(io, "diagnostics/host-1.jsonl") catch {};
            try w.openStore();
            w.storage.validateRetryWaits((server_host.Limits{}).retry_waits_ms) catch |err| {
                w.host.lifecycle.fenceDispatch("startup retry waits", err);
            };
        }
        return w;
    }

    fn runApplied(runner: *const Runner, mutation: *const Mutation, mode: Mode, report: *Report, prefix: []const u8) !void {
        if (try runner.run(mutation, mode, report, prefix)) return;
        std.debug.print("{s}\t{t}\tdamage was not applied\n", .{ prefix, mode });
        return error.DamageNotApplied;
    }

    fn run(runner: *const Runner, mutation: ?*const Mutation, mode: Mode, record: ?*Report, prefix: []const u8) !bool {
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const arena = memory.allocator();
        var refused: ?[]const u8 = null;
        var world: ?*World = null;
        defer if (world) |w| w.destroy();
        var noticed = false;
        for (runner.steps, runner.baseline) |*step, *expected| {
            if (world == null) {
                world = runner.enter(arena, mutation, mode, &refused) catch |err| {
                    if (mutation == null) return err;
                    if (record) |out| try out.failed("{s}\t{t}\t{s}\topen\tstore does not open: {s}", .{ prefix, mode, step.name, @errorName(err) });
                    return true;
                };
                if (world == null) {
                    if (record) |out| try out.line("{s}\t{t}\t-\tinapplicable\t{s}", .{ prefix, mode, refused.? });
                    return false;
                }
                if (world.?.fenced()) {
                    if (record) |out| try out.failed("{s}\t{t}\tstartup\tfence\t{s}", .{ prefix, mode, try world.?.fenceCause() });
                    return true;
                }
            }
            const w = world.?;
            w.storage.testing_content_work.rounds = 0;
            w.storage.testing_content_work.content_rounds = 0;
            const outcome: Outcome = switch (step.action) {
                .request => |request| send(w, request) catch |err| .{ .status = 7, .code = @errorName(err) },
                .host => try runHost(w, runner.provider),
                .healthy_message => |sent| try healthyMessage(w, runner.provider, sent.word, sent.run_host),
                .index => indexAll(w),
            };
            if (mutation == null) {
                if (w.fenced()) {
                    std.debug.print("baseline fenced at {s}: {s}\n", .{ step.name, try w.fenceCause() });
                    return error.BaselineFenced;
                }
                if (failedReply(&outcome, false)) {
                    std.debug.print("baseline failed at {s}: status={d} {s}\n", .{ step.name, outcome.status, outcome.code });
                    return error.BaselineFailed;
                }
                expected.* = .{ .status = outcome.status, .code = try gpa.dupe(u8, outcome.code), .count = outcome.count };
                continue;
            }
            if (w.fenced()) {
                noticed = true;
                if (record) |out| try out.failed("{s}\t{t}\t{s}\tfence\t{s} reply={d} {s}", .{ prefix, mode, step.name, try w.fenceCause(), outcome.status, outcome.code });
                w.destroy();
                world = null;
                continue;
            }
            const same = outcome.status == expected.status and std.mem.eql(u8, outcome.code, expected.code) and switch (step.action) {
                .request => |request| switch (request.kind) {
                    .page, .list, .search, .parts, .message, .configure, .stop, .permission => outcome.count == expected.count,
                    else => true,
                },
                else => outcome.count == expected.count,
            };
            if (same) continue;
            noticed = true;
            const healthy = switch (step.action) {
                .request => |request| request.healthy,
                .host => false,
                .healthy_message => true,
                .index => false,
            };
            const kind: []const u8 = if (outcome.status == 3) "client-refused" else if (outcome.status == 4 or outcome.status == 5) "endless" else if (outcome.status == 7) "harness-error" else if (failedReply(&outcome, !healthy)) "reply-failed" else if (healthy) "healthy-differs" else "victim-differs";
            const failure = failedReply(&outcome, !healthy) or step.action == .healthy_message;
            const format = "{s}\t{t}\t{s}\t{s}\tstatus={d}/{d} code={s} count={d}/{d}";
            const args = .{ prefix, mode, step.name, kind, outcome.status, expected.status, outcome.code, outcome.count, expected.count };
            if (record) |out| try if (failure) out.failed(format, args) else out.line(format, args);
            if (outcome.status == 4 or outcome.status == 5) {
                w.destroy();
                world = null;
            }
        }
        if (mutation != null and !noticed) if (record) |out| try out.line("{s}\t{t}\t-\tunnoticed\t", .{ prefix, mode });
        return true;
    }
};

const Sweep = struct {
    memory: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    plans: std.EnumArray(Variant, Seed),
    runners: std.EnumArray(Variant, Runner),
    provider: Provider,
    served: providers_module.Providers,
    list: []const Mutation,
    variants: []const Variant,

    fn init(sweep: *Sweep, variants: []const Variant, names: ?[]const []const u8) !void {
        testing.self_checks.testing_on = false;
        errdefer testing.self_checks.testing_on = true;
        sweep.memory = .init(gpa);
        errdefer sweep.memory.deinit();
        sweep.variants = variants;
        const arena = sweep.memory.allocator();
        sweep.tmp = std.testing.tmpDir(.{});
        errdefer sweep.tmp.cleanup();
        sweep.provider = .{};
        try sweep.provider.start();
        errdefer sweep.provider.stop();
        sweep.served = .{};
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/responses", .{sweep.provider.port});
        try sweep.served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses(url), .credential = .none });
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try sweep.tmp.dir.realPath(io, &root_buffer)];
        for (variants) |variant| {
            const path = try std.fmt.allocPrint(arena, "{s}/{t}.sqlite3", .{ root, variant });
            sweep.plans.set(variant, try seed(arena, &sweep.tmp, path, variant));
            const plan = sweep.plans.getPtr(variant);
            var list = try steps(arena, plan);
            if (names) |wanted| list = try chosen(arena, list, wanted);
            const baseline = try arena.alloc(Outcome, list.len);
            const runner = sweep.runners.getPtr(variant);
            runner.* = .{ .plan = plan, .steps = list, .served = &sweep.served, .provider = &sweep.provider, .baseline = baseline };
            _ = try runner.run(null, .live, null, "baseline");
        }
    }

    fn deinit(sweep: *Sweep) void {
        testing.self_checks.testing_on = true;
        sweep.provider.stop();
        sweep.tmp.cleanup();
        sweep.memory.deinit();
    }

    fn enumerate(sweep: *Sweep) !void {
        const arena = sweep.memory.allocator();
        sweep.list = try mutations(arena, &sweep.plans, sweep.variants);
    }
};

fn chosen(arena: Allocator, list: []const Step, wanted: []const []const u8) ![]const Step {
    var out: std.ArrayList(Step) = .empty;
    for (list) |step| for (wanted) |name| {
        if (std.mem.eql(u8, step.name, name)) try out.append(arena, step);
    };
    std.debug.assert(out.items.len == wanted.len);
    return out.items;
}

fn checkpointDamage(mutation: *const Mutation) bool {
    if (mutation.class != .queue or mutation.variant == .unindexed) return false;
    if (std.mem.eql(u8, mutation.table, "corpus_publication")) return mutation.column.len == 0;
    const chunk = std.mem.eql(u8, mutation.column, "corpus_chunk");
    if (chunk and std.mem.eql(u8, mutation.value, "2^24")) return true;
    if (chunk and std.mem.eql(u8, mutation.value, "null+newest-publication-deleted")) return true;
    return std.mem.eql(u8, mutation.column, "corpus_field") and std.mem.eql(u8, mutation.value, "past-u32");
}

test "damage sweep: a lost search publication or an out-of-range position never stops the Host or hides a new message" {
    const sweep = try gpa.create(Sweep);
    defer gpa.destroy(sweep);
    try sweep.init(&.{ .partial, .indexed }, &.{ "healthy message before host", "session search a before host", "host run", "session search a after host", "healthy message then search" });
    defer sweep.deinit();
    try sweep.enumerate();
    var report: Report = .{ .file = null, .quiet = true };
    var completed: usize = 0;
    for (sweep.list, 0..) |*mutation, index| {
        if (!checkpointDamage(mutation)) continue;
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const prefix = try prefixOf(memory.allocator(), index, mutation);
        for (std.enums.values(Mode)) |mode| {
            try sweep.runners.getPtr(mutation.variant).runApplied(mutation, mode, &report, prefix);
        }
        completed += 1;
    }
    try std.testing.expectEqual(12, completed);
    try std.testing.expectEqual(0, report.failures);
}

test "damage sweep: broken indexed text never leaves a search page the client refuses" {
    const sweep = try gpa.create(Sweep);
    defer gpa.destroy(sweep);
    try sweep.init(&.{ .partial, .indexed }, &.{"session search a before host"});
    defer sweep.deinit();
    try sweep.enumerate();
    var report: Report = .{ .file = null, .quiet = true };
    var completed: usize = 0;
    for (sweep.list, 0..) |*mutation, index| {
        if (!std.mem.eql(u8, mutation.value, "malformed-utf8-reindexed")) continue;
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const prefix = try prefixOf(memory.allocator(), index, mutation);
        try sweep.runners.getPtr(.indexed).runApplied(mutation, .live, &report, prefix);
        completed += 1;
    }
    try std.testing.expect(completed != 0);
    try std.testing.expectEqual(0, report.failures);
}

fn environment(name: []const u8) ?[]const u8 {
    return std.process.Environ.getPosix(std.testing.environ, name);
}

fn prefixOf(arena: Allocator, index: usize, mutation: *const Mutation) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d}\t{t}\t{s}\t{s}\t{s}\t{t}\t{s}", .{ index, mutation.class, mutation.table, mutation.column, mutation.value, mutation.variant, mutation.where });
}

test "damage sweep full" {
    const directory = environment("RUI_DAMAGE_SWEEP") orelse return error.SkipZigTest;
    const sweep = try gpa.create(Sweep);
    defer gpa.destroy(sweep);
    try sweep.init(std.enums.values(Variant), null);
    defer sweep.deinit();
    try sweep.enumerate();

    const from = try std.fmt.parseInt(usize, environment("RUI_DAMAGE_FROM") orelse "0", 10);
    const stride = try std.fmt.parseInt(usize, environment("RUI_DAMAGE_STRIDE") orelse "1", 10);
    const limit = if (environment("RUI_DAMAGE_TO")) |text| try std.fmt.parseInt(usize, text, 10) else sweep.list.len;
    var out_dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
    defer out_dir.close(io);
    var name: [64]u8 = undefined;
    const file = try out_dir.createFile(io, try std.fmt.bufPrint(&name, "results-{d}-{d}.tsv", .{ from % stride, from }), .{});
    defer file.close(io);
    var report: Report = .{ .file = file };
    std.debug.print("damage sweep: {d} mutations, {d} steps, {d} victim rows\n", .{ sweep.list.len, sweep.runners.getPtr(.partial).steps.len, sweep.plans.getPtr(.partial).rows.len });
    for (sweep.runners.getPtr(.partial).steps, sweep.runners.getPtr(.partial).baseline) |step, expected| {
        if (environment("RUI_DAMAGE_BASELINE") != null) std.debug.print("baseline\t{s}\t{d}\t{s}\t{d}\n", .{ step.name, expected.status, expected.code, expected.count });
    }

    const only = environment("RUI_DAMAGE_TABLES");
    var index = from;
    while (index < @min(limit, sweep.list.len)) : (index += stride) {
        const mutation = &sweep.list[index];
        if (only) |names| if (std.mem.indexOf(u8, names, mutation.table) == null) continue;
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const prefix = try prefixOf(memory.allocator(), index, mutation);
        for (std.enums.values(Mode)) |mode| {
            try report.line("{s}\t{t}\t-\tstart\t", .{ prefix, mode });
            if (!try sweep.runners.getPtr(mutation.variant).run(mutation, mode, &report, prefix)) break;
        }
    }
    try report.line("done\t{d}", .{index});
}
