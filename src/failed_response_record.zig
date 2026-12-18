const std = @import("std");
const attempt = @import("attempt.zig");
const Text = @import("json_scalar.zig").Text;

pub const capture_cap_bytes: u64 = 16 * 1024 * 1024;
pub const total_cap_bytes: u64 = 64 * 1024 * 1024;
pub const max_records = 256;

pub const Limits = struct {
    capture_bytes: u64 = capture_cap_bytes,
    total_bytes: u64 = total_cap_bytes,
    records: usize = max_records,
};

pub const Transfer = enum {
    complete,
    interrupted,
    capture_failed,
};

pub const Status = enum {
    complete,
    partial,
    omitted,

    pub fn of(copied: bool, transfer: Transfer, kept: u64, length: u64) Status {
        if (!copied) return .omitted;
        return if (transfer == .complete and kept == length) .complete else .partial;
    }
};

pub const Failure = struct {
    binding: attempt.AttemptBinding,
    code: []const u8,
    diagnostic: ?[]const u8 = null,
    http_status: ?u16 = null,
    request_id: []const u8 = "",
};

pub const Metadata = struct {
    failure: Failure,
    transfer: Transfer,
    length: u64,
    kept: u64,
    digest: *const [32]u8,
    body: []const u8,
    omission: ?anyerror,
    time_ns: i96,

    pub fn status(self: Metadata) Status {
        return .of(self.omission == null, self.transfer, self.kept, self.length);
    }

    pub fn encode(self: Metadata, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const copied = self.omission == null;
        const failure = self.failure;
        try writer.print("{{\"operation\":\"{d}\",\"attempt\":\"{d}\",\"turn\":\"{d}\",\"code\":", .{
            failure.binding.operation_id, failure.binding.attempt_ordinal, failure.binding.turn_id,
        });
        try std.json.Stringify.value(failure.code, .{}, writer);
        try writer.writeAll(",\"diagnostic\":");
        try std.json.Stringify.value(failure.diagnostic, .{}, writer);
        try writer.writeAll(",\"http_status\":");
        try std.json.Stringify.value(failure.http_status, .{}, writer);
        try writer.writeAll(",\"request_id\":");
        const request_id: ?[]const u8 = if (failure.request_id.len != 0 and std.unicode.utf8ValidateSlice(failure.request_id))
            failure.request_id
        else
            null;
        try std.json.Stringify.value(request_id, .{}, writer);
        try writer.print(",\"status\":\"{t}\",\"transfer\":\"{t}\",\"captured_bytes\":\"{d}\",\"retained_bytes\":\"{d}\",\"truncated\":{},\"retained_sha256\":", .{
            self.status(),
            self.transfer,
            self.length,
            if (copied) self.kept else 0,
            copied and self.kept < self.length,
        });
        if (copied) try writer.print("\"{x}\"", .{self.digest}) else try writer.writeAll("null");
        try writer.writeAll(",\"body\":");
        try std.json.Stringify.value(if (copied) self.body else null, .{}, writer);
        try writer.writeAll(",\"omitted_reason\":");
        try std.json.Stringify.value(if (self.omission) |err| @errorName(err) else null, .{}, writer);
        try writer.print(",\"time_ns\":\"{d}\"}}\n", .{self.time_ns});
    }
};

const naming = @import("failed_response_name.zig");
pub const Part = naming.Part;
pub const NameBuffer = naming.NameBuffer;
pub const Name = naming.Name;
const nameFor = naming.nameFor;
const parse = naming.parse;

pub const Record = struct { sequence: u64, binding: naming.Key, bytes: u64 };

pub const Ledger = struct {
    records: []Record,
    count: usize = 0,
    next: u64 = 1,

    pub fn add(self: *Ledger, name: Name, size: u64) error{ TooManyFailedResponseRecords, FailedResponseSequenceExhausted }!void {
        const record = for (self.records[0..self.count]) |*record| {
            if (record.sequence == name.sequence) break record;
        } else record: {
            if (self.count == self.records.len) return error.TooManyFailedResponseRecords;
            self.records[self.count] = .{ .sequence = name.sequence, .binding = name.binding, .bytes = 0 };
            self.count += 1;
            break :record &self.records[self.count - 1];
        };
        record.bytes +|= size;
        self.next = @max(self.next, std.math.add(u64, name.sequence, 1) catch return error.FailedResponseSequenceExhausted);
    }

    pub fn evicted(self: *Ledger, limits: Limits, incoming: u64) []const Record {
        const records = self.records[0..self.count];
        std.mem.sort(Record, records, {}, struct {
            fn lessThan(_: void, left: Record, right: Record) bool {
                return left.sequence < right.sequence;
            }
        }.lessThan);
        return records[0..evictionCount(records, limits, incoming)];
    }
};

fn evictionCount(records: []const Record, limits: Limits, incoming: u64) usize {
    var total: u64 = 0;
    for (records) |record| total +|= record.bytes;
    var evicted: usize = 0;
    while (evicted < records.len and
        (records.len - evicted + 1 > limits.records or total +| incoming > limits.total_bytes)) : (evicted += 1)
        total -= records[evicted].bytes;
    return evicted;
}

pub const Selection = struct {
    binding: attempt.AttemptBinding,
    found: ?Name = null,
    ambiguous: bool = false,

    pub fn offer(self: *Selection, name: []const u8) void {
        const parsed = parse(name) orelse return;
        if (parsed.part != .metadata or parsed.binding.operation_id != self.binding.operation_id or parsed.binding.attempt_ordinal != self.binding.attempt_ordinal) return;
        if (self.found != null) self.ambiguous = true;
        self.found = parsed;
    }

    pub fn chosen(self: Selection) error{ AmbiguousFailedResponse, FailedResponseNotFound }!Name {
        if (self.ambiguous) return error.AmbiguousFailedResponse;
        return self.found orelse error.FailedResponseNotFound;
    }
};

pub const Body = struct { name: []const u8, length: u64, digest: [32]u8 };

pub const Invalid = error{ InvalidFailedResponseRecord, FailedResponseBodyOmitted };

pub fn judge(metadata: []const u8, binding: attempt.AttemptBinding, sequence: u64, metadata_only: bool, arena: []u8, name: *NameBuffer) Invalid!?Body {
    const Header = struct {
        operation: Text,
        attempt: Text,
        turn: Text,
        status: Status,
        body: ?Text,
        retained_bytes: Text,
        retained_sha256: ?Text,
    };
    var fixed = std.heap.FixedBufferAllocator.init(arena);
    const parsed = std.json.parseFromSlice(Header, fixed.allocator(), metadata, .{ .ignore_unknown_fields = true }) catch return error.InvalidFailedResponseRecord;
    const header = parsed.value;
    for ([_]struct { Text, u64 }{ .{ header.operation, binding.operation_id }, .{ header.attempt, binding.attempt_ordinal }, .{ header.turn, binding.turn_id } }) |field| {
        if ((std.fmt.parseInt(u64, field[0].slice, 10) catch return error.InvalidFailedResponseRecord) != field[1]) return error.InvalidFailedResponseRecord;
    }
    if (metadata_only) return null;
    if (header.status == .omitted) return error.FailedResponseBodyOmitted;
    const body_name = nameFor(name, sequence, binding, .body);
    if (!std.mem.eql(u8, (header.body orelse return error.InvalidFailedResponseRecord).slice, body_name)) return error.InvalidFailedResponseRecord;
    const length = std.fmt.parseInt(u64, header.retained_bytes.slice, 10) catch return error.InvalidFailedResponseRecord;
    if (length > capture_cap_bytes) return error.InvalidFailedResponseRecord;
    const hex = (header.retained_sha256 orelse return error.InvalidFailedResponseRecord).slice;
    if (hex.len != 64) return error.InvalidFailedResponseRecord;
    var digest: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&digest, hex) catch return error.InvalidFailedResponseRecord;
    return .{ .name = body_name, .length = length, .digest = digest };
}

test "failed response eviction is oldest first under both bounds" {
    const records = [_]Record{
        .{ .sequence = 1, .binding = undefined, .bytes = 10 },
        .{ .sequence = 2, .binding = undefined, .bytes = 30 },
        .{ .sequence = 3, .binding = undefined, .bytes = 5 },
    };
    try std.testing.expectEqual(@as(usize, 0), evictionCount(&records, .{ .total_bytes = 60, .records = 4 }, 15));
    try std.testing.expectEqual(@as(usize, 1), evictionCount(&records, .{ .total_bytes = 60, .records = 4 }, 16));
    try std.testing.expectEqual(@as(usize, 2), evictionCount(&records, .{ .total_bytes = 60, .records = 4 }, 46));
    try std.testing.expectEqual(@as(usize, 1), evictionCount(&records, .{ .total_bytes = 60, .records = 3 }, 0));
    try std.testing.expectEqual(@as(usize, 3), evictionCount(&records, .{ .total_bytes = 60, .records = 1 }, 0));
    try std.testing.expectEqual(@as(usize, 0), evictionCount(&.{}, .{ .total_bytes = 60, .records = 1 }, 60));
}

test "the ledger sums each record's files and takes the sequence after the highest" {
    var records: [2]Record = undefined;
    var ledger: Ledger = .{ .records = &records };
    const a: naming.Key = .{ .operation_id = 1, .attempt_ordinal = 1 };
    try ledger.add(.{ .sequence = 5, .binding = a, .part = .metadata }, 10);
    try ledger.add(.{ .sequence = 2, .binding = a, .part = .body }, 7);
    try ledger.add(.{ .sequence = 5, .binding = a, .part = .body }, 30);
    try std.testing.expectEqual(@as(u64, 6), ledger.next);
    try std.testing.expectEqual(@as(usize, 0), ledger.evicted(.{ .total_bytes = 61, .records = 3 }, 14).len);
    const evicted = ledger.evicted(.{ .total_bytes = 60, .records = 3 }, 14);
    try std.testing.expectEqual(@as(usize, 1), evicted.len);
    try std.testing.expectEqual(Record{ .sequence = 2, .binding = a, .bytes = 7 }, evicted[0]);
    try std.testing.expectEqual(@as(usize, 2), ledger.evicted(.{ .total_bytes = 60, .records = 1 }, 0).len);
    try std.testing.expectError(error.TooManyFailedResponseRecords, ledger.add(.{ .sequence = 9, .binding = a, .part = .body }, 1));
    var one: [1]Record = undefined;
    var full: Ledger = .{ .records = &one };
    try std.testing.expectError(error.FailedResponseSequenceExhausted, full.add(.{ .sequence = std.math.maxInt(u64), .binding = a, .part = .body }, 1));
}

test "an export picks its attempt's one metadata file" {
    const binding: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 11, .operation_id = 22, .attempt_ordinal = 3 };
    const Case = struct { names: []const []const u8, chosen: anyerror!u64 };
    const cases = [_]Case{
        .{ .names = &.{}, .chosen = error.FailedResponseNotFound },
        .{ .names = &.{ "response-4-22-3.body", "response-4-22-3.json", "response-5-22-4.json", "response-6-23-3.json", "notes.txt", "response-7-22-3.json.tmp" }, .chosen = 4 },
        .{ .names = &.{ "response-4-22-3.json", "response-9-22-3.json" }, .chosen = error.AmbiguousFailedResponse },
        .{ .names = &.{"response-4-22-3.body"}, .chosen = error.FailedResponseNotFound },
    };
    for (cases) |case| {
        var selection: Selection = .{ .binding = binding };
        for (case.names) |name| selection.offer(name);
        if (case.chosen) |sequence| {
            try std.testing.expectEqual(sequence, (try selection.chosen()).sequence);
        } else |err| try std.testing.expectError(err, selection.chosen());
    }
}

test "a body is complete only when copied whole from a complete transfer" {
    try std.testing.expectEqual(Status.complete, Status.of(true, .complete, 5, 5));
    try std.testing.expectEqual(Status.partial, Status.of(true, .complete, 4, 5));
    try std.testing.expectEqual(Status.partial, Status.of(true, .interrupted, 5, 5));
    try std.testing.expectEqual(Status.partial, Status.of(true, .capture_failed, 5, 5));
    try std.testing.expectEqual(Status.omitted, Status.of(false, .complete, 5, 5));
}

test "a record's metadata vouches for its own body only with its attempt, a capped length and a digest" {
    const binding: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 11, .operation_id = 22, .attempt_ordinal = 3 };
    const digest_hex = "abababababababababababababababababababababababababababababababab";
    const good = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"complete\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"9\",\"retained_sha256\":\"" ++ digest_hex ++ "\",\"extra\":1}";
    const Case = struct { metadata: []const u8, only: bool = false, want: Invalid!?u64 };
    const cases = [_]Case{
        .{ .metadata = good, .want = 9 },
        .{ .metadata = good, .only = true, .want = null },
        .{ .metadata = "not json", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "not json", .only = true, .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"21\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"complete\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .only = true, .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"4\",\"turn\":\"11\",\"status\":\"complete\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .only = true, .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"12\",\"status\":\"complete\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .only = true, .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"x\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"complete\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .only = true, .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"omitted\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .want = error.FailedResponseBodyOmitted },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"omitted\",\"body\":null,\"retained_bytes\":\"0\",\"retained_sha256\":null}", .only = true, .want = null },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":null,\"retained_bytes\":\"9\",\"retained_sha256\":\"" ++ digest_hex ++ "\"}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-5-22-3.body\",\"retained_bytes\":\"9\",\"retained_sha256\":\"" ++ digest_hex ++ "\"}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"16777216\",\"retained_sha256\":\"" ++ digest_hex ++ "\"}", .want = 16777216 },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"16777217\",\"retained_sha256\":\"" ++ digest_hex ++ "\"}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"nine\",\"retained_sha256\":\"" ++ digest_hex ++ "\"}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"9\",\"retained_sha256\":null}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"9\",\"retained_sha256\":\"abab\"}", .want = error.InvalidFailedResponseRecord },
        .{ .metadata = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"status\":\"partial\",\"body\":\"response-4-22-3.body\",\"retained_bytes\":\"9\",\"retained_sha256\":\"" ++ "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" ++ "\"}", .want = error.InvalidFailedResponseRecord },
    };
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        var arena: [8192 * 4]u8 = undefined;
        var name: NameBuffer = undefined;
        const got = judge(case.metadata, binding, 4, case.only, &arena, &name);
        if (case.want) |want| {
            const body = try got;
            if (want) |length| {
                try std.testing.expectEqual(length, body.?.length);
                try std.testing.expectEqualStrings("response-4-22-3.body", body.?.name);
                try std.testing.expectEqual(@as(u8, 0xab), body.?.digest[0]);
            } else try std.testing.expectEqual(null, body);
        } else |err| try std.testing.expectError(err, got);
    }
}

test "metadata vouches for a body only when it was copied, and names a request id only when it is UTF-8" {
    const digest: [32]u8 = @splat(0xab);
    const hex = "abababababababababababababababababababababababababababababababab";
    const binding: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 11, .operation_id = 22, .attempt_ordinal = 3 };
    const head = "{\"operation\":\"22\",\"attempt\":\"3\",\"turn\":\"11\",\"code\":\"c\",";
    const Row = struct { failure: Failure = .{ .binding = binding, .code = "c" }, transfer: Transfer = .complete, length: u64 = 10, kept: u64 = 10, omission: ?anyerror = null, status: Status, want: []const u8 };
    for ([_]Row{
        .{ .status = .complete, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"complete\",\"transfer\":\"complete\",\"captured_bytes\":\"10\",\"retained_bytes\":\"10\",\"truncated\":false,\"retained_sha256\":\"" ++ hex ++ "\",\"body\":\"b\",\"omitted_reason\":null,\"time_ns\":\"7\"}\n" },
        .{ .kept = 4, .status = .partial, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"partial\",\"transfer\":\"complete\",\"captured_bytes\":\"10\",\"retained_bytes\":\"4\",\"truncated\":true,\"retained_sha256\":\"" ++ hex ++ "\",\"body\":\"b\",\"omitted_reason\":null,\"time_ns\":\"7\"}\n" },
        .{ .transfer = .interrupted, .status = .partial, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"partial\",\"transfer\":\"interrupted\",\"captured_bytes\":\"10\",\"retained_bytes\":\"10\",\"truncated\":false,\"retained_sha256\":\"" ++ hex ++ "\",\"body\":\"b\",\"omitted_reason\":null,\"time_ns\":\"7\"}\n" },
        .{ .kept = 4, .omission = error.ShortResponseCaptureRead, .status = .omitted, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"omitted\",\"transfer\":\"complete\",\"captured_bytes\":\"10\",\"retained_bytes\":\"0\",\"truncated\":false,\"retained_sha256\":null,\"body\":null,\"omitted_reason\":\"ShortResponseCaptureRead\",\"time_ns\":\"7\"}\n" },
        .{ .transfer = .capture_failed, .omission = error.AccessDenied, .status = .omitted, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"omitted\",\"transfer\":\"capture_failed\",\"captured_bytes\":\"10\",\"retained_bytes\":\"0\",\"truncated\":false,\"retained_sha256\":null,\"body\":null,\"omitted_reason\":\"AccessDenied\",\"time_ns\":\"7\"}\n" },
        .{ .failure = .{ .binding = binding, .code = "c", .diagnostic = "{\"stage\":\"x\"}", .http_status = 502, .request_id = "req-1" }, .status = .complete, .want = head ++ "\"diagnostic\":\"{\\\"stage\\\":\\\"x\\\"}\",\"http_status\":502,\"request_id\":\"req-1\",\"status\":\"complete\",\"transfer\":\"complete\",\"captured_bytes\":\"10\",\"retained_bytes\":\"10\",\"truncated\":false,\"retained_sha256\":\"" ++ hex ++ "\",\"body\":\"b\",\"omitted_reason\":null,\"time_ns\":\"7\"}\n" },
        .{ .failure = .{ .binding = binding, .code = "c", .request_id = "request-\xff" }, .status = .complete, .want = head ++ "\"diagnostic\":null,\"http_status\":null,\"request_id\":null,\"status\":\"complete\",\"transfer\":\"complete\",\"captured_bytes\":\"10\",\"retained_bytes\":\"10\",\"truncated\":false,\"retained_sha256\":\"" ++ hex ++ "\",\"body\":\"b\",\"omitted_reason\":null,\"time_ns\":\"7\"}\n" },
    }) |row| {
        const metadata: Metadata = .{ .failure = row.failure, .transfer = row.transfer, .length = row.length, .kept = row.kept, .digest = &digest, .body = "b", .omission = row.omission, .time_ns = 7 };
        try std.testing.expectEqual(row.status, metadata.status());
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try metadata.encode(&writer);
        try std.testing.expectEqualStrings(row.want, writer.buffered());
    }
}
