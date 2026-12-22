const std = @import("std");
const protocol = @import("protocol.zig");
const failure_report = @import("failure_report.zig");
const secrets = @import("secret_value.zig");
const max_report_bytes = @import("outcome_code.zig").max_report_bytes;

pub const max_document_bytes = @import("host_settings.zig").max_document_bytes;
const magic = "RuiCheck3";
pub const prefix_bytes = magic.len + 4 + 2;
const reply_head_bytes = 1 + 1 + 2 + 2 + 1;
pub const max_reply_bytes = reply_head_bytes + max_report_bytes;

pub const Result = struct {
    listing: Listing,
    request: ?Request = null,
};

pub const Listing = union(enum) {
    available,
    empty,
    unlisted,
    failed: protocol.ModelRefreshCause,
};

pub const Request = struct {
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

    pub fn requestBytes(self: Candidate) ?usize {
        if (!fits(self.document.len, self.pasted_key.len)) return null;
        return prefix_bytes + self.document.len + self.pasted_key.len;
    }

    pub fn encode(self: Candidate, out: []u8) []const u8 {
        std.debug.assert(out.len == prefix_bytes + self.document.len + self.pasted_key.len);
        @memcpy(out[0..magic.len], magic);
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

    pub fn of(prefix: *const [prefix_bytes]u8) ?Lengths {
        if (!std.mem.eql(u8, prefix[0..magic.len], magic)) return null;
        const lengths: Lengths = .{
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
        return .{ .document = input[0..self.document], .pasted_key = input[self.document..] };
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

    fn outcome(self: Report, request: ?Request) Outcome {
        return switch (self) {
            .invalid => .invalid,
            .credential_unavailable => .credential_unavailable,
            .available => .{ .observed = .{ .listing = .available, .request = request } },
            .empty => .{ .observed = .{ .listing = .empty, .request = request } },
            .unlisted => .{ .observed = .{ .listing = .unlisted, .request = request } },
            .no_answer => .{ .observed = .{ .listing = .{ .failed = .no_answer }, .request = request } },
            .unauthorized => .{ .observed = .{ .listing = .{ .failed = .unauthorized }, .request = request } },
            .not_found => .{ .observed = .{ .listing = .{ .failed = .not_found }, .request = request } },
            .refused => .{ .observed = .{ .listing = .{ .failed = .refused }, .request = request } },
            .unreadable => .{ .observed = .{ .listing = .{ .failed = .unreadable }, .request = request } },
        };
    }
};

const RequestReport = enum(u8) {
    untried = 1,
    accepted,
    no_answer,
    rejected,
};

pub fn encodeReply(answer: Outcome, out: *[max_reply_bytes]u8) []const u8 {
    const request = if (answer == .observed) answer.observed.request else null;
    out[0] = @backingInt(Report.of(answer));
    out[1] = @backingInt(@as(RequestReport, if (request) |sent| switch (sent.answer) {
        .accepted => .accepted,
        .no_answer => .no_answer,
        .rejected => .rejected,
    } else .untried));
    out[6] = if (request) |sent| @backingInt(sent.codec) else 255;
    var line: []const u8 = "";
    var status: u16 = 0;
    if (request) |sent| if (sent.answer == .rejected) {
        status = sent.answer.rejected.status;
        line = sent.answer.rejected.report.joined(out[reply_head_bytes..][0..max_report_bytes]);
    };
    std.mem.writeInt(u16, out[2..4], status, .little);
    std.mem.writeInt(u16, out[4..6], @intCast(line.len), .little);
    return out[0 .. reply_head_bytes + line.len];
}

pub fn decodeReply(bytes: []const u8) error{InvalidConnectionCheckReply}!Outcome {
    if (bytes.len < reply_head_bytes) return error.InvalidConnectionCheckReply;
    const listing = std.enums.fromInt(Report, bytes[0]) orelse return error.InvalidConnectionCheckReply;
    const kind = std.enums.fromInt(RequestReport, bytes[1]) orelse return error.InvalidConnectionCheckReply;
    const status = std.mem.readInt(u16, bytes[2..4], .little);
    const length = std.mem.readInt(u16, bytes[4..6], .little);
    if (bytes.len != reply_head_bytes + @as(usize, length)) return error.InvalidConnectionCheckReply;
    const line = bytes[reply_head_bytes..];
    if (kind != .rejected and (status != 0 or length != 0)) return error.InvalidConnectionCheckReply;
    if (kind == .untried) {
        if (bytes[6] != 255) return error.InvalidConnectionCheckReply;
        return listing.outcome(null);
    }
    if (listing == .invalid or listing == .credential_unavailable) return error.InvalidConnectionCheckReply;
    const codec = std.enums.fromInt(protocol.Codec, bytes[6]) orelse return error.InvalidConnectionCheckReply;
    const answer: Answer = switch (kind) {
        .untried => unreachable,
        .accepted => .accepted,
        .no_answer => .no_answer,
        .rejected => rejected: {
            if (status < 100 or status / 100 == 2 or status > 599) return error.InvalidConnectionCheckReply;
            const said = failure_report.Report.restore(null, false, if (line.len == 0) null else line, false) catch return error.InvalidConnectionCheckReply;
            break :rejected .{ .rejected = .{ .status = status, .report = said } };
        },
    };
    return listing.outcome(.{ .codec = codec, .answer = answer });
}

fn expectSameOutcome(expected: Outcome, actual: Outcome) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    if (expected != .observed) return;
    try std.testing.expectEqual(expected.observed.listing, actual.observed.listing);
    try std.testing.expectEqual(expected.observed.request == null, actual.observed.request == null);
    const request = expected.observed.request orelse return;
    try std.testing.expectEqual(request.codec, actual.observed.request.?.codec);
    const sent = request.answer;
    const got = actual.observed.request.?.answer;
    try std.testing.expectEqual(std.meta.activeTag(sent), std.meta.activeTag(got));
    if (sent != .rejected) return;
    try std.testing.expectEqual(sent.rejected.status, got.rejected.status);
    var want: [max_report_bytes]u8 = undefined;
    var have: [max_report_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(sent.rejected.report.joined(&want), got.rejected.report.joined(&have));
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
        const untried = wire.outcome(null);
        try expectSameOutcome(untried, try decodeReply(encodeReply(untried, &buffer)));
        if (wire == .invalid or wire == .credential_unavailable) continue;
        for (std.enums.values(protocol.Codec)) |codec| for (answers) |answer| {
            const observed = wire.outcome(.{ .codec = codec, .answer = answer });
            try expectSameOutcome(observed, try decodeReply(encodeReply(observed, &buffer)));
        };
    }
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 0));
    try std.testing.expectEqual(@as(?Report, null), std.enums.fromInt(Report, 255));
    const head = encodeReply(Report.available.outcome(.{ .codec = .@"open-responses/1", .answer = .accepted }), &buffer);
    try std.testing.expectEqual(@as(usize, reply_head_bytes), head.len);
    for ([_][]const u8{
        "",
        head[0..1],
        &.{ 0, 1, 0, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), 0, 0, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.accepted), 1, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 200, 0, 0, 0, 0 },
        &.{ @backingInt(Report.invalid), @backingInt(RequestReport.accepted), 0, 0, 0, 0, 0 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 144, 1, 2, 0, 0, 'o' },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.rejected), 144, 1, 1, 0, 0, '\n' },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.accepted), 0, 0, 0, 0, 255 },
        &.{ @backingInt(Report.available), @backingInt(RequestReport.untried), 0, 0, 0, 0, 0 },
    }) |bytes| try std.testing.expectError(error.InvalidConnectionCheckReply, decodeReply(bytes));
}

test "a check request frames a document and pasted key within their bounds, and its prefix reads back only with the magic and those bounds" {
    const document: [max_document_bytes + 1]u8 = @splat('d');
    const key: [secrets.max_key_bytes + 1]u8 = @splat('k');
    const Row = struct { candidate: Candidate, bytes: ?usize };
    for ([_]Row{
        .{ .candidate = .{ .document = "{}" }, .bytes = prefix_bytes + 2 },
        .{ .candidate = .{ .document = "", .pasted_key = "" }, .bytes = prefix_bytes },
        .{ .candidate = .{ .document = "{}", .pasted_key = "sk-1" }, .bytes = prefix_bytes + 6 },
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
        @memcpy(prefix[0..magic.len], row.magic);
        std.mem.writeInt(u32, prefix[magic.len..][0..4], row.document, .little);
        std.mem.writeInt(u16, prefix[magic.len + 4 ..][0..2], row.key, .little);
        try std.testing.expectEqual(row.want, Lengths.of(&prefix));
    }
}
