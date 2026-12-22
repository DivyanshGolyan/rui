const std = @import("std");
const protocol = @import("protocol.zig");
const failure_report = @import("failure_report.zig");
const secrets = @import("secret_value.zig");
const max_report_bytes = @import("outcome_code.zig").max_report_bytes;

pub const max_document_bytes = @import("host_settings.zig").max_document_bytes;
const magic = "RuiCheck4";
pub const prefix_bytes = magic.len + 4 + 2 + 1;
pub const max_groups = 6;
pub const ModelId = protocol.Bounded(protocol.max_model_bytes);
const header = 8;
pub const max_reply_bytes = 2 + max_groups * (header + protocol.max_model_bytes + max_report_bytes);

pub const Result = struct {
    listing: Listing,
    count: usize = 0,
    requests: [max_groups]Request = undefined,

    pub fn rows(self: *const Result) []const Request {
        return self.requests[0..self.count];
    }

    pub fn append(self: *Result, row: Request) void {
        self.requests[self.count] = row;
        self.count += 1;
    }
};

pub const Listing = union(enum) {
    available,
    empty,
    unlisted,
    failed: protocol.ModelRefreshCause,
};

pub const Request = struct {
    model: ModelId,
    codec: protocol.Codec,
    answer: Answer,
};

pub const Answer = union(enum) {
    accepted,
    no_answer,
    rejected: Rejection,
};

pub const Rejection = struct {
    status: u16,
    report: failure_report.Report,
};

pub const Candidate = struct {
    document: []const u8,
    pasted_key: []const u8 = "",
    find: bool = false,

    pub fn requestBytes(self: Candidate) ?usize {
        if (!fits(self.document.len, self.pasted_key.len)) return null;
        return prefix_bytes + self.document.len + self.pasted_key.len;
    }

    pub fn encode(self: Candidate, out: []u8) []const u8 {
        std.debug.assert(out.len == prefix_bytes + self.document.len + self.pasted_key.len);
        @memcpy(out[0..magic.len], magic);
        out[prefix_bytes - 1] = @intFromBool(self.find);
        std.mem.writeInt(u32, out[magic.len..][0..4], @intCast(self.document.len), .little);
        std.mem.writeInt(u16, out[magic.len + 4 ..][0..2], @intCast(self.pasted_key.len), .little);
        @memcpy(out[prefix_bytes..][0..self.document.len], self.document);
        @memcpy(out[prefix_bytes + self.document.len ..], self.pasted_key);
        return out;
    }
};

pub const Lengths = struct {
    document: u32,
    key: u16,
    find: bool = false,

    pub fn of(prefix: *const [prefix_bytes]u8) ?Lengths {
        if (!std.mem.eql(u8, prefix[0..magic.len], magic) or prefix[prefix_bytes - 1] > 1) return null;
        const lengths: Lengths = .{
            .find = prefix[prefix_bytes - 1] == 1,
            .document = std.mem.readInt(u32, prefix[magic.len..][0..4], .little),
            .key = std.mem.readInt(u16, prefix[magic.len + 4 ..][0..2], .little),
        };
        if (!fits(lengths.document, lengths.key)) return null;
        return lengths;
    }

    pub fn body(self: Lengths) usize {
        return @as(usize, self.document) + self.key;
    }

    pub fn candidate(self: Lengths, input: []const u8) Candidate {
        return .{ .document = input[0..self.document], .pasted_key = input[self.document..], .find = self.find };
    }
};

fn fits(document_len: usize, key_len: usize) bool {
    return document_len <= max_document_bytes and key_len <= secrets.max_key_bytes;
}

pub const Outcome = union(enum) {
    observed: Result,
    invalid,
    credential_unavailable,
};

const Report = enum(u8) {
    invalid = 1,
    credential_unavailable,
    available,
    empty,
    unlisted,
    no_answer,
    unauthorized,
    not_found,
    refused,
    unreadable,

    fn of(answer: Outcome) Report {
        return switch (answer) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .observed => |result| switch (result.listing) {
                .available => .available,
                .empty => .empty,
                .unlisted => .unlisted,
                .failed => |cause| switch (cause) {
                    .none, .unreadable => .unreadable,
                    .no_answer => .no_answer,
                    .unauthorized => .unauthorized,
                    .not_found => .not_found,
                    .refused => .refused,
                },
            },
        };
    }

    fn outcome(self: Report) Outcome {
        return switch (self) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .available => .{ .observed = .{ .listing = .available } },
            .empty => .{ .observed = .{ .listing = .empty } },
            .unlisted => .{ .observed = .{ .listing = .unlisted } },
            .no_answer => .{ .observed = .{ .listing = .{ .failed = .no_answer } } },
            .unauthorized => .{ .observed = .{ .listing = .{ .failed = .unauthorized } } },
            .not_found => .{ .observed = .{ .listing = .{ .failed = .not_found } } },
            .refused => .{ .observed = .{ .listing = .{ .failed = .refused } } },
            .unreadable => .{ .observed = .{ .listing = .{ .failed = .unreadable } } },
        };
    }
};

const RequestReport = std.meta.Tag(Answer);

pub fn encodeReply(answer: Outcome, out: *[max_reply_bytes]u8) []const u8 {
    out[0] = @backingInt(Report.of(answer));
    const rows = if (answer == .observed) answer.observed.rows() else &[_]Request{};
    out[1] = @intCast(rows.len);
    var offset: usize = 2;
    for (rows) |*row| {
        const data = out[offset..];
        data[0] = @backingInt(row.codec);
        data[1] = @backingInt(std.meta.activeTag(row.answer));
        const rejected = row.answer == .rejected;
        std.mem.writeInt(u16, data[2..4], if (rejected) row.answer.rejected.status else 0, .little);
        std.mem.writeInt(u16, data[4..6], @intCast(row.model.len), .little);
        @memcpy(data[header..][0..row.model.len], row.model.slice());
        const line = if (rejected) row.answer.rejected.report.joined(data[header + row.model.len ..][0..max_report_bytes]) else "";
        std.mem.writeInt(u16, data[6..8], @intCast(line.len), .little);
        offset += header + row.model.len + line.len;
    }
    return out[0..offset];
}

pub fn decodeReply(bytes: []const u8) error{InvalidConnectionCheckReply}!Outcome {
    const invalid = error.InvalidConnectionCheckReply;
    if (bytes.len < 2 or bytes[1] > max_groups) return invalid;
    const listing = std.enums.fromInt(Report, bytes[0]) orelse return invalid;
    var result = listing.outcome();
    var data = bytes[2..];
    for (0..bytes[1]) |_| {
        if (result != .observed or data.len < header) return invalid;
        const codec = std.enums.fromInt(protocol.Codec, data[0]) orelse return invalid;
        const kind = std.enums.fromInt(RequestReport, data[1]) orelse return invalid;
        const status = std.mem.readInt(u16, data[2..4], .little);
        const n: usize = std.mem.readInt(u16, data[4..6], .little);
        const len: usize = std.mem.readInt(u16, data[6..8], .little);
        if (data.len < header + n + len or len > max_report_bytes) return invalid;
        const model = data[header..][0..n];
        if (!@import("connection.zig").Models.literalId(model)) return invalid;
        const line = data[header + n ..][0..len];
        if (kind != .rejected and (status != 0 or len != 0)) return invalid;
        const answer: Answer = switch (kind) {
            .accepted => .accepted,
            .no_answer => .no_answer,
            .rejected => blk: {
                if (status < 100 or status / 100 == 2 or status > 599) return invalid;
                const report = failure_report.Report.restore(null, false, if (len == 0) null else line, false) catch return invalid;
                break :blk .{ .rejected = .{ .status = status, .report = report } };
            },
        };
        result.observed.append(.{ .model = ModelId.from(model) catch return invalid, .codec = codec, .answer = answer });
        data = data[header + n + len ..];
    }
    if (data.len != 0) return invalid;
    return result;
}

fn expectSameOutcome(expected: Outcome, actual: Outcome) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    if (expected != .observed) return;
    try std.testing.expectEqual(expected.observed.listing, actual.observed.listing);
    try std.testing.expectEqual(expected.observed.count, actual.observed.count);
    for (expected.observed.rows(), actual.observed.rows()) |*request, *row| {
        try std.testing.expectEqualStrings(request.model.slice(), row.model.slice());
        try std.testing.expectEqual(request.codec, row.codec);
        const sent = request.answer;
        const got = row.answer;
        try std.testing.expectEqual(std.meta.activeTag(sent), std.meta.activeTag(got));
        if (sent != .rejected) continue;
        try std.testing.expectEqual(sent.rejected.status, got.rejected.status);
        var want: [max_report_bytes]u8 = undefined;
        var have: [max_report_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(sent.rejected.report.joined(&want), got.rejected.report.joined(&have));
    }
}

test "Draft connection worker reply is bounded and preserves every evidence class" {
    const long: [300]u8 = @splat('m');
    var cut: failure_report.Report = .{};
    _ = cut.code.append("invalid_request_error");
    _ = cut.message.append(&long);
    const answers = [_]Answer{
        .accepted,
        .no_answer,
        .{ .rejected = .{ .status = 400, .report = failure_report.Report.ofMessage("`input[3]` did not match any supported type") } },
        .{ .rejected = .{ .status = 401, .report = .{} } },
        .{ .rejected = .{ .status = 400, .report = cut } },
    };
    var buffer: [max_reply_bytes]u8 = undefined;
    for (std.enums.values(Report)) |wire| {
        const untried = wire.outcome();
        try expectSameOutcome(untried, try decodeReply(encodeReply(untried, &buffer)));
        if (wire == .invalid or wire == .credential_unavailable) continue;
        for (std.enums.values(protocol.Codec)) |codec| for (answers) |answer| {
            var observed = wire.outcome();
            for (0..max_groups) |_| observed.observed.append(.{ .model = try .from("model-a"), .codec = codec, .answer = answer });
            try expectSameOutcome(observed, try decodeReply(encodeReply(observed, &buffer)));
        };
    }
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 0));
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 255));
    var observed = Report.available.outcome();
    observed.observed.append(.{ .model = try .from("m"), .codec = .@"open-responses/1", .answer = .accepted });
    const head = encodeReply(observed, &buffer);
    try std.testing.expectEqual(2 + header + 1, head.len);
    for (0..head.len) |i| try std.testing.expectError(error.InvalidConnectionCheckReply, decodeReply(head[0..i]));
    for ([_][2]u8{ .{ 0, 0 }, .{ 0, @backingInt(Report.invalid) }, .{ 1, 0 }, .{ 1, 7 }, .{ 2, 255 }, .{ 3, 255 }, .{ 4, 1 }, .{ 8, 1 }, .{ 10, 10 } }) |change| {
        _ = encodeReply(observed, &buffer);
        buffer[change[0]] = change[1];
        try std.testing.expectError(error.InvalidConnectionCheckReply, decodeReply(head));
    }
    for ([_]u16{ 99, 200, 600, 401 }) |status| {
        observed.observed.requests[0].answer = .{ .rejected = .{ .status = status, .report = .ofMessage("x") } };
        const encoded = encodeReply(observed, &buffer);
        if (status == 401) buffer[encoded.len - 1] = '\n';
        try std.testing.expectError(error.InvalidConnectionCheckReply, decodeReply(encoded));
    }
}

test "a check request frames a document and pasted key within their bounds, and its prefix reads back only with the magic and those bounds" {
    const document: [max_document_bytes + 1]u8 = @splat('d');
    const key: [secrets.max_key_bytes + 1]u8 = @splat('k');
    const Row = struct { candidate: Candidate, bytes: ?usize };
    for ([_]Row{
        .{ .candidate = .{ .document = "{}" }, .bytes = prefix_bytes + 2 },
        .{ .candidate = .{ .document = "", .pasted_key = "" }, .bytes = prefix_bytes },
        .{ .candidate = .{ .document = "{}", .pasted_key = "sk-1", .find = true }, .bytes = prefix_bytes + 6 },
        .{ .candidate = .{ .document = document[0..max_document_bytes], .pasted_key = key[0..secrets.max_key_bytes] }, .bytes = prefix_bytes + max_document_bytes + secrets.max_key_bytes },
        .{ .candidate = .{ .document = &document }, .bytes = null },
        .{ .candidate = .{ .document = "{}", .pasted_key = &key }, .bytes = null },
        .{ .candidate = .{ .document = &document, .pasted_key = &key }, .bytes = null },
    }) |row| {
        try std.testing.expectEqual(row.bytes, row.candidate.requestBytes());
        const length = row.bytes orelse continue;
        const out = try std.testing.allocator.alloc(u8, length);
        defer std.testing.allocator.free(out);
        const framed = row.candidate.encode(out);
        const lengths = Lengths.of(framed[0..prefix_bytes]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(length - prefix_bytes, lengths.body());
        const read = lengths.candidate(framed[prefix_bytes..]);
        try std.testing.expectEqual(row.candidate.find, read.find);
        try std.testing.expectEqualStrings(row.candidate.document, read.document);
        try std.testing.expectEqualStrings(row.candidate.pasted_key, read.pasted_key);
    }
    const PrefixRow = struct { magic: []const u8, document: u32, key: u16, want: ?Lengths };
    for ([_]PrefixRow{
        .{ .magic = magic, .document = 0, .key = 0, .want = .{ .document = 0, .key = 0 } },
        .{ .magic = magic, .document = max_document_bytes, .key = secrets.max_key_bytes, .want = .{ .document = max_document_bytes, .key = secrets.max_key_bytes } },
        .{ .magic = magic, .document = max_document_bytes + 1, .key = 0, .want = null },
        .{ .magic = magic, .document = 0, .key = secrets.max_key_bytes + 1, .want = null },
        .{ .magic = "RuiCheck1", .document = 2, .key = 0, .want = null },
        .{ .magic = "ruiCheck3", .document = 2, .key = 0, .want = null },
    }) |row| {
        var prefix: [prefix_bytes]u8 = undefined;
        prefix[prefix_bytes - 1] = 0;
        @memcpy(prefix[0..magic.len], row.magic);
        std.mem.writeInt(u32, prefix[magic.len..][0..4], row.document, .little);
        std.mem.writeInt(u16, prefix[magic.len + 4 ..][0..2], row.key, .little);
        try std.testing.expectEqual(row.want, Lengths.of(&prefix));
    }
}
