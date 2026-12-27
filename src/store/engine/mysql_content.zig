const std = @import("std");
const wire = @import("../wire/mysql_connection.zig");
const literal = @import("../mysql_literal.zig");
const Failure = @import("../engine.zig").Failure;

pub const chunk_bytes = @import("../schema.zig").content_chunk_bytes;
pub const ContentSink = *SinkState;

pub const Observer = struct {
    context: *anyopaque,
    server_error: *const fn (*anyopaque, wire.mysql.ServerError) void,
    content_query: *const fn (*anyopaque) void,

    fn report(self: Observer, err: wire.mysql.ServerError) void {
        self.server_error(self.context, err);
    }
};

pub const insert_prefix = "INSERT INTO content_chunk(content_id,chunk_index,created_at,updated_at,bytes) VALUES({d},{d},{d},{d},X'";
pub const insert_suffix = "');";

const head_prefix = "INSERT INTO content(content_id,digest,byte_length,private,form,slot,created_at,updated_at,head) VALUES({d},X'";
const head_middle = "',{d},{d},{d},{d},{d},{d},X'";

pub fn writeHeadPrefix(w: *std.Io.Writer, row: *const ContentRow, now: i64) std.Io.Writer.Error!void {
    try w.print(head_prefix, .{row.content_id});
    try literal.writeHex(w, &row.digest);
    try w.print(head_middle, .{ row.length, @intFromBool(row.private), row.form, row.slot, now, now });
}

pub fn chunkStatementBytes(id: u64, index: u64, n: usize, now: i64) usize {
    const prefix = if (index == 0)
        std.fmt.count(head_prefix, .{id}) + 64 + std.fmt.count(head_middle, .{ std.math.maxInt(u64), 1, std.math.maxInt(u8), std.math.maxInt(u8), now, now })
    else
        std.fmt.count(insert_prefix, .{ id, index, now, now });
    return prefix + 2 * n + insert_suffix.len;
}

fn serverFailure(code: u16) Failure {
    return switch (code) {
        1114, 1021 => error.CanonicalStorageFull,
        else => error.StatementFailed,
    };
}

pub const Host = @import("../engine.zig").ContentHost;
const ContentRow = @import("../engine.zig").ContentRow;

pub fn openSink(state: *SinkState, id: u64, length: u64, host: Host) ContentSink {
    std.debug.assert(!state.open);
    state.* = .{ .open = true, .host = host, .id = id, .length = length };
    return state;
}

pub const SinkState = struct {
    open: bool = false,
    host: Host = undefined,
    id: u64 = 0,
    length: u64 = 0,
    position: u64 = 0,
    writer: ?*std.Io.Writer = null,
    remaining: usize = 0,
    failed: bool = false,

    fn append(self: *SinkState, bytes: []const u8) error{ContentWriteFailed}!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (self.writer == null) {
                const n: usize = @intCast(@min(chunk_bytes, self.length - self.position));
                self.writer = try self.host.chunk(self.host.context, self.id, self.position / chunk_bytes, n);
                self.remaining = n;
            }
            const w = self.writer.?;
            const n = @min(rest.len, self.remaining);
            literal.writeHex(w, rest[0..n]) catch unreachable;
            self.remaining -= n;
            self.position += n;
            rest = rest[n..];
            if (self.remaining == 0) self.endChunk();
        }
    }

    fn endChunk(self: *SinkState) void {
        self.writer.?.writeAll(insert_suffix) catch unreachable;
        self.writer = null;
    }

    pub fn write(self: ContentSink, bytes: []const u8, offset: u64) error{ ContentWriteFailed, ContentTooLarge }!void {
        if (!self.open or self.failed) return error.ContentWriteFailed;
        if (offset > self.length or bytes.len > self.length - offset) {
            return error.ContentTooLarge;
        }
        if (offset != self.position) {
            return error.ContentWriteFailed;
        }
        self.append(bytes) catch {
            self.failed = true;
            return error.ContentWriteFailed;
        };
    }

    pub fn close(self: ContentSink) void {
        if (!self.open) return;
        defer self.* = .{};
        if (self.writer) |w| {
            const zeros: [128]u8 = @splat(0);
            while (self.remaining > 0) {
                const n = @min(self.remaining, zeros.len);
                literal.writeHex(w, zeros[0..n]) catch unreachable;
                self.remaining -= n;
            }
            self.endChunk();
        }
    }
};

const select_piece = "SELECT {d} AS chunk_index,(SELECT SUBSTRING(bytes,{d},{d}) FROM content_chunk WHERE content_id={d} AND chunk_index={d}) AS part";
const select_head = "SELECT 0 AS chunk_index,(SELECT SUBSTRING(head,{d},{d}) FROM content WHERE content_id={d}) AS part";

fn pieceBytes(id: u64, piece: Pieces.Piece) usize {
    return if (piece.chunk == 0)
        std.fmt.count(select_head, .{ piece.from, piece.n, id })
    else
        std.fmt.count(select_piece, .{ piece.chunk, piece.from, piece.n, id, piece.chunk });
}

fn writePiece(writer: *std.Io.Writer, id: u64, piece: Pieces.Piece) !void {
    if (piece.chunk == 0)
        try writer.print(select_head, .{ piece.from, piece.n, id })
    else
        try writer.print(select_piece, .{ piece.chunk, piece.from, piece.n, id, piece.chunk });
}

const select_start = "SELECT part FROM (";
const select_end = ") AS chunks ORDER BY chunk_index";

pub fn sendRaw(connection: *wire.Connection, id: u64, offset: u64, length: usize, observer: Observer, buffered: bool) Failure!void {
    if (length == 0) return;
    if (length > std.math.maxInt(u64) - offset) return error.RangeOutOfBounds;
    var size: usize = select_start.len + select_end.len;
    var counted: Pieces = .of(offset, length);
    while (counted.next()) |piece| {
        if (piece.position != offset) size += " UNION ALL ".len;
        size += pieceBytes(id, piece);
    }
    observer.content_query(observer.context);
    writeRawQuery(connection, id, offset, length, size, buffered) catch return error.StoreConnectionLost;
}

pub fn receiveRaw(connection: *wire.Connection, offset: u64, dest: []u8, observer: Observer) Failure!void {
    if (dest.len == 0) return;
    var reply: RawReply = .{ .dest = dest, .offset = offset };
    while (!connection.isReady()) {
        const event = connection.next() catch return error.StoreConnectionLost;
        switch (event) {
            .columns => |n| reply.columnCount(n),
            .column => |column| reply.column(column),
            .row => reply.row(),
            .value => |n| reply.value(n),
            .bytes => |bytes| reply.bytes(bytes),
            .err => |err| {
                observer.report(err);
                reply.failure = serverFailure(err.code);
            },
            .rows_end, .ready => {},
            else => reply.failure = error.CorruptStore,
        }
    }
    return reply.finish();
}

fn writeRawQuery(connection: *wire.Connection, id: u64, offset: u64, length: usize, size: usize, buffered: bool) !void {
    if (buffered) try connection.reserveBatch(size);
    const writer = if (buffered) connection.batch() else try connection.beginQuery(size);
    try writer.writeAll(select_start);
    var pieces: Pieces = .of(offset, length);
    while (pieces.next()) |piece| {
        if (piece.position != offset) try writer.writeAll(" UNION ALL ");
        try writePiece(writer, id, piece);
    }
    try writer.writeAll(select_end);
    if (!buffered) try connection.endQuery();
}

const Pieces = struct {
    position: u64,
    left: usize,

    const Piece = struct { position: u64, chunk: u64, from: u64, n: usize };

    fn of(offset: u64, length: usize) Pieces {
        return .{ .position = offset, .left = length };
    }

    fn next(self: *Pieces) ?Piece {
        if (self.left == 0) return null;
        const n = @min(self.left, chunk_bytes - @as(usize, @intCast(self.position % chunk_bytes)));
        const piece: Piece = .{ .position = self.position, .chunk = self.position / chunk_bytes, .from = self.position % chunk_bytes + 1, .n = n };
        self.position += n;
        self.left -= n;
        return piece;
    }
};

const RawReply = struct {
    dest: []u8,
    offset: u64,
    failure: ?Failure = null,
    gone: bool = false,
    filled: usize = 0,
    value_left: usize = 0,
    rows: usize = 0,
    columns: usize = 0,
    awaiting_value: bool = false,

    fn columnCount(self: *RawReply, n: u16) void {
        if (n != 1) self.failure = error.CorruptStore;
    }

    fn column(self: *RawReply, described: wire.mysql.Column) void {
        self.columns += 1;
        if (described.charset != 63) self.failure = error.CorruptStore;
        switch (described.type) {
            .varchar, .var_string, .string, .tiny_blob, .medium_blob, .long_blob, .blob => {},
            else => self.failure = error.CorruptStore,
        }
    }

    fn row(self: *RawReply) void {
        if (self.awaiting_value or self.value_left != 0) self.failure = error.CorruptStore;
        self.awaiting_value = true;
        self.rows += 1;
    }

    fn value(self: *RawReply, length: ?u32) void {
        if (!self.awaiting_value) self.failure = error.CorruptStore;
        self.awaiting_value = false;
        const at = self.offset + self.filled;
        const expected = @min(self.dest.len - self.filled, chunk_bytes - @as(usize, @intCast(at % chunk_bytes)));
        const n = length orelse {
            self.gone = true;
            self.filled += expected;
            return;
        };
        if (n != expected or n == 0) self.failure = error.CorruptStore;
        self.value_left = @intCast(n);
    }

    fn bytes(self: *RawReply, part: []const u8) void {
        if (part.len > self.value_left or part.len > self.dest.len - self.filled) {
            self.failure = error.CorruptStore;
            return;
        }
        @memcpy(self.dest[self.filled..][0..part.len], part);
        self.filled += part.len;
        self.value_left -= part.len;
    }

    fn finish(self: RawReply) Failure!void {
        if (self.failure) |err| return err;
        if (self.gone) return error.ContentNotFound;
        const expected_rows = (self.offset % chunk_bytes + self.dest.len - 1) / chunk_bytes + 1;
        if (self.filled != self.dest.len or self.value_left != 0 or self.awaiting_value or self.rows != expected_rows or self.columns != 1) return error.CorruptStore;
    }
};

const TestHost = struct {
    buffer: [4096]u8 = undefined,
    writer: std.Io.Writer = undefined,
    chunks: usize = 0,

    fn chunk(context: *anyopaque, id: u64, index: u64, n: usize) error{ContentWriteFailed}!*std.Io.Writer {
        const self: *TestHost = @ptrCast(@alignCast(context));
        if (self.chunks == 0) self.writer = .fixed(&self.buffer);
        self.chunks += 1;
        if (index == 0) {
            const row: ContentRow = .{ .content_id = id, .digest = @splat(0xab), .length = n, .private = false, .form = 0 };
            writeHeadPrefix(&self.writer, &row, 9) catch unreachable;
        } else self.writer.print(insert_prefix, .{ id, index, 9, 9 }) catch unreachable;
        std.debug.assert(n <= self.writer.buffer.len);
        return &self.writer;
    }

    fn host(self: *TestHost) Host {
        return .{ .context = self, .chunk = chunk };
    }
};

test "content sink is one pointer and empty content queues no chunk" {
    try std.testing.expectEqual(@sizeOf(*SinkState), @sizeOf(ContentSink));
    var test_host: TestHost = .{};
    var state: SinkState = .{};
    const sink = openSink(&state, 1, 0, test_host.host());
    try sink.write("", 0);
    sink.close();
    try std.testing.expect(!state.open);
    try std.testing.expectEqual(@as(usize, 0), test_host.chunks);
}

test "content sink rejects nonsequential and oversized writes before queueing" {
    var test_host: TestHost = .{};
    var state: SinkState = .{};
    var sink = openSink(&state, 1, 5, test_host.host());
    try std.testing.expectError(error.ContentWriteFailed, sink.write("x", 1));
    sink.close();
    sink = openSink(&state, 1, 5, test_host.host());
    try std.testing.expectError(error.ContentTooLarge, sink.write("123456", 0));
    sink.close();
    try std.testing.expectEqual(@as(usize, 0), test_host.chunks);
}

test "a closed sink pads its unfinished head into the content row's whole text" {
    var test_host: TestHost = .{};
    var state: SinkState = .{};
    const sink = openSink(&state, 7, 3, test_host.host());
    try sink.write("a", 0);
    sink.close();
    try std.testing.expectEqualStrings("INSERT INTO content(content_id,digest,byte_length,private,form,slot,created_at,updated_at,head) VALUES(7,X'abababababababababababababababababababababababababababababababab',3,0,0,0,9,9,X'610000');", test_host.writer.buffered());
    try std.testing.expect(test_host.writer.buffered().len <= chunkStatementBytes(7, 0, 3, 9));
}

test "a raw read spans one piece per chunk it touches" {
    const Case = struct { offset: u64, length: usize, want: []const Pieces.Piece };
    const c = chunk_bytes;
    const cases = [_]Case{
        .{ .offset = 0, .length = 1, .want = &.{.{ .position = 0, .chunk = 0, .from = 1, .n = 1 }} },
        .{ .offset = 0, .length = c, .want = &.{.{ .position = 0, .chunk = 0, .from = 1, .n = c }} },
        .{ .offset = c - 1, .length = 2, .want = &.{ .{ .position = c - 1, .chunk = 0, .from = c, .n = 1 }, .{ .position = c, .chunk = 1, .from = 1, .n = 1 } } },
        .{ .offset = c + 3, .length = 2 * c, .want = &.{
            .{ .position = c + 3, .chunk = 1, .from = 4, .n = c - 3 },
            .{ .position = 2 * c, .chunk = 2, .from = 1, .n = c },
            .{ .position = 3 * c, .chunk = 3, .from = 1, .n = 3 },
        } },
    };
    for (cases) |case| {
        var pieces: Pieces = .of(case.offset, case.length);
        for (case.want) |want| try std.testing.expectEqual(want, pieces.next().?);
        try std.testing.expect(pieces.next() == null);
    }
}

test "a raw read's reply is one binary column and one row per piece, each value exactly its piece" {
    const c = chunk_bytes;
    const Event = union(enum) { columns: u16, column: u16, text_column, row, value: ?u32, bytes: usize };
    const Case = struct { offset: u64 = 0, length: usize = 4, events: []const Event, want: Failure!void };
    const cases = [_]Case{
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 4 }, .{ .bytes = 4 } }, .want = {} },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 4 }, .{ .bytes = 2 }, .{ .bytes = 2 } }, .want = {} },
        .{ .offset = c - 1, .length = 2, .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 1 }, .{ .bytes = 1 }, .row, .{ .value = 1 }, .{ .bytes = 1 } }, .want = {} },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = null } }, .want = error.ContentNotFound },
        .{ .events = &.{ .{ .columns = 2 }, .{ .column = 63 }, .row, .{ .value = 4 }, .{ .bytes = 4 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 33 }, .row, .{ .value = 4 }, .{ .bytes = 4 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .text_column, .row, .{ .value = 4 }, .{ .bytes = 4 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 3 }, .{ .bytes = 3 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 4 }, .{ .bytes = 5 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 4 }, .{ .bytes = 3 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .{ .value = 4 }, .{ .bytes = 4 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .row, .{ .value = 4 }, .{ .bytes = 4 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 } }, .want = error.CorruptStore },
        .{ .offset = c - 1, .length = 2, .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 2 }, .{ .bytes = 2 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .bytes = 1 } }, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = 0 } }, .want = error.CorruptStore },
        .{ .events = &.{.{ .columns = 0 }}, .want = error.CorruptStore },
        .{ .events = &.{ .{ .columns = 2 }, .{ .column = 63 }, .row, .{ .value = null } }, .want = error.CorruptStore },
        .{ .offset = c - 1, .length = 2, .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = null }, .row, .{ .value = 1 }, .{ .bytes = 1 } }, .want = error.ContentNotFound },
        .{ .offset = c - 1, .length = 2, .events = &.{ .{ .columns = 1 }, .{ .column = 63 }, .row, .{ .value = null }, .row, .{ .value = 2 }, .{ .bytes = 1 } }, .want = error.CorruptStore },
    };
    const source = "abcdefgh";
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var dest: [8]u8 = undefined;
        var reply: RawReply = .{ .dest = dest[0..case.length], .offset = case.offset };
        var sent: usize = 0;
        for (case.events) |event| switch (event) {
            .columns => |n| reply.columnCount(n),
            .column => |charset| reply.column(.{ .name = "v", .type = .long_blob, .flags = @bitCast(@as(u16, 0)), .charset = charset }),
            .text_column => reply.column(.{ .name = "v", .type = .longlong, .flags = @bitCast(@as(u16, 0)), .charset = 63 }),
            .row => reply.row(),
            .value => |n| reply.value(n),
            .bytes => |n| {
                reply.bytes(source[sent..][0..n]);
                sent += n;
            },
        };
        try std.testing.expectEqual(case.want, reply.finish());
        if (case.want) |_| try std.testing.expectEqualStrings(source[0..case.length], dest[0..case.length]) else |_| {}
    }
}

const chunk_text = std.fmt.comptimePrint("{d}", .{chunk_bytes});
pub const damage = [_]struct { table: []const u8, name: []const u8, condition: []const u8 }{
    .{ .table = "content", .name = "content.head_length", .condition = "COALESCE(LENGTH(head),0)<>LEAST(byte_length," ++ chunk_text ++ ")" },
    .{ .table = "content", .name = "content.chunk_count", .condition = "(SELECT COUNT(*) FROM content_chunk x WHERE x.content_id=content.content_id)<>CASE WHEN byte_length>0 THEN (byte_length-1) DIV " ++ chunk_text ++ " ELSE 0 END" },
    .{ .table = "content_chunk", .name = "content_chunk.length", .condition = "CASE WHEN chunk_index BETWEEN 1 AND " ++ std.fmt.comptimePrint("{d}", .{@divFloor(std.math.maxInt(u32), chunk_bytes)}) ++ " THEN EXISTS(SELECT 1 FROM content c WHERE c.content_id=content_chunk.content_id AND LENGTH(content_chunk.bytes)<>LEAST(" ++ chunk_text ++ ",c.byte_length-content_chunk.chunk_index*" ++ chunk_text ++ ")) ELSE 1 END" },
};
