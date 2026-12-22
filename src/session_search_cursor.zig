const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const api = @import("session_search.zig");

pub const stride: i64 = 1 << 24;

pub fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 128;
}

pub const Term = struct {
    text: []const u8,
    prefix: bool = false,
};

pub const Terms = struct {
    words: [api.max_terms]Term = undefined,
    count: usize = 0,

    pub fn parse(input: []const u8) error{InvalidQuery}!Terms {
        var terms: Terms = .{};
        var end: usize = 0;
        while (end < input.len) {
            if (!wordByte(input[end])) {
                end += 1;
                continue;
            }
            const start = end;
            while (end < input.len and wordByte(input[end])) end += 1;
            if (terms.count == terms.words.len) return error.InvalidQuery;
            terms.words[terms.count] = .{ .text = input[start..end] };
            terms.count += 1;
        }
        if (terms.count == 0) return error.InvalidQuery;
        terms.words[terms.count - 1].prefix = wordByte(input[input.len - 1]);
        return terms;
    }

    pub fn slice(self: *const Terms) []const Term {
        return self.words[0..self.count];
    }
};

pub fn matched(term: Term, token: []const u8) ?usize {
    if (term.prefix) return if (std.ascii.startsWithIgnoreCase(token, term.text)) term.text.len else null;
    return if (std.ascii.eqlIgnoreCase(term.text, token)) token.len else null;
}

fn anyMatched(words: []const Term, token: []const u8) ?usize {
    for (words) |word| if (matched(word, token)) |length| return length;
    return null;
}

pub const Excerpt = struct {
    start: usize,
    end: usize,
    highlights: api.Highlights,
};

pub fn excerpt(body: []const u8, anchor: Term, words: []const Term) ?Excerpt {
    var tokens = Tokens{ .text = body };
    const at = while (tokens.next()) |token| {
        if (matched(anchor, body[token.start..token.end]) != null) break token;
    } else return null;
    var start = at.start -| 40;
    while (start < at.start and (body[start] & 0xc0) == 0x80) start += 1;
    var end = @min(body.len, start + api.max_snippet_bytes);
    const shortest = end -| 3;
    while (end > shortest and end < body.len and (body[end] & 0xc0) == 0x80) end -= 1;
    var result: Excerpt = .{ .start = start, .end = end, .highlights = .{} };
    var shown = Tokens{ .text = body[start..end] };
    while (shown.next()) |token| {
        const from = start + token.start;
        const to = start + token.end;
        const cut = (from == start and start > 0 and wordByte(body[start - 1])) or (to == end and end < body.len and wordByte(body[end]));
        const anchor_token = from == at.start;
        const length = if (anchor_token) @min(to - from, matched(anchor, body[from..to]) orelse to - from) else if (cut) continue else anyMatched(words, body[from..to]) orelse continue;
        if (result.highlights.count == api.max_highlights) break;
        if (!anchor_token and from < at.start and result.highlights.count == api.max_highlights - 1) continue;
        result.highlights.spans[result.highlights.count] = .{ .offset = @intCast(token.start), .length = @intCast(length) };
        result.highlights.count += 1;
    }
    return result;
}

const Tokens = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *Tokens) ?struct { start: usize, end: usize } {
        while (self.index < self.text.len and !wordByte(self.text[self.index])) self.index += 1;
        if (self.index == self.text.len) return null;
        const start = self.index;
        while (self.index < self.text.len and wordByte(self.text[self.index])) self.index += 1;
        return .{ .start = start, .end = self.index };
    }
};

pub const Cursor = struct {
    start: api.Start,
    before: i64,
    labels_before: i64,
    generation: Bounded(32),

    pub fn decode(token: []const u8) error{InvalidCursor}!Cursor {
        const Decoder = std.base64.url_safe_no_pad.Decoder;
        var buffer: [api.max_cursor_bytes]u8 = undefined;
        const length = Decoder.calcSizeForSlice(token) catch return error.InvalidCursor;
        Decoder.decode(buffer[0..length], token) catch return error.InvalidCursor;
        var fields = std.mem.splitScalar(u8, buffer[0..length], ':');
        var issued: Bounded(32) = .{};
        const generation = fields.next() orelse return error.InvalidCursor;
        if (generation.len != 32) return error.InvalidCursor;
        issued.set(generation) catch return error.InvalidCursor;
        const before = std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
        if (before < 1 or before > std.math.maxInt(i64) / stride) return error.InvalidCursor;
        const labels_before = std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
        if (labels_before < 0) return error.InvalidCursor;
        const kinds = std.fmt.parseInt(@FieldType(@FieldType(api.Kinds, "bits"), "mask"), fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
        const archive = std.meta.stringToEnum(api.Archive, fields.next() orelse return error.InvalidCursor) orelse return error.InvalidCursor;
        const limit = std.fmt.parseInt(u8, fields.next() orelse return error.InvalidCursor, 10) catch return error.InvalidCursor;
        var start: api.Start = .{ .query = .{}, .kinds = .{ .bits = .{ .mask = kinds } }, .archive = archive, .limit = limit };
        start.query.set(fields.rest()) catch return error.InvalidCursor;
        return .{ .start = start, .before = before, .labels_before = labels_before, .generation = issued };
    }

    pub fn encode(state: *const Cursor, out: *api.Cursor) error{NoSpaceLeft}!void {
        var buffer: [384]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buffer, "{s}:{d}:{d}:{d}:{s}:{d}:{s}", .{ state.generation.slice(), state.before, state.labels_before, state.start.kinds.bits.mask, @tagName(state.start.archive), state.start.limit, state.start.query.slice() });
        out.len = std.base64.url_safe_no_pad.Encoder.encode(&out.bytes, raw).len;
    }
};

pub const Indexed = struct {
    generation: Bounded(32),
    indexed: i64,
    initial: i64,
    latest: i64,
};

pub fn soundCounts(indexed: i64, initial: i64, latest: i64) bool {
    return indexed >= 0 and initial >= 0 and latest >= initial and latest >= indexed and latest < std.math.maxInt(i64) / stride;
}

pub const Opening = union(enum) {
    restart,
    building,
    ready: struct { terms: Terms, catching_up: bool },
};

pub fn open(request: *const api.Request, at: Indexed, cursor: *Cursor) error{ InvalidQuery, InvalidCursor }!Opening {
    cursor.* = switch (request.*) {
        .start => |*start| .{
            .start = start.*,
            .generation = at.generation,
            .before = at.indexed + 1,
            .labels_before = if (start.kinds.contains(.label)) std.math.maxInt(i64) else 0,
        },
        .continue_from => |*token| from: {
            const decoded = try Cursor.decode(token.slice());
            if (!decoded.generation.eql(at.generation.slice())) return .restart;
            if (decoded.before > at.indexed + 1) return error.InvalidCursor;
            break :from decoded;
        },
    };
    const malformed = if (request.* == .start) error.InvalidQuery else error.InvalidCursor;
    const terms = Terms.parse(cursor.start.query.slice()) catch return malformed;
    if (!cursor.start.validBounds()) return malformed;
    if (at.indexed < at.initial) return .building;
    return .{ .ready = .{ .terms = terms, .catching_up = at.indexed < at.latest } };
}

test "a query's words are its runs of letters, digits and non-ASCII bytes, at most the limit and at least one; a last word the query ends inside is a prefix" {
    const Case = struct { query: []const u8, words: ?[]const []const u8, prefix: bool = false };
    for ([_]Case{
        .{ .query = "deploy", .words = &.{"deploy"}, .prefix = true },
        .{ .query = "deploy ", .words = &.{"deploy"} },
        .{ .query = "  fix--the_bug!", .words = &.{ "fix", "the", "bug" } },
        .{ .query = "héllo wörld", .words = &.{ "héllo", "wörld" }, .prefix = true },
        .{ .query = "a b c d e f g h", .words = &.{ "a", "b", "c", "d", "e", "f", "g", "h" }, .prefix = true },
        .{ .query = "a b c d e f g h i", .words = null },
        .{ .query = "", .words = null },
        .{ .query = " -_!? ", .words = null },
    }) |case| {
        const terms = Terms.parse(case.query) catch |err| {
            try std.testing.expectEqual(error.InvalidQuery, err);
            try std.testing.expect(case.words == null);
            continue;
        };
        const expected = case.words.?;
        try std.testing.expectEqual(expected.len, terms.count);
        for (expected, terms.slice(), 1..) |want, got, n| {
            try std.testing.expectEqualStrings(want, got.text);
            try std.testing.expectEqual(case.prefix and n == terms.count, got.prefix);
        }
    }
}

test "an excerpt centres on the anchor word and marks every query word it shows, case-blind, the last as a prefix while typed" {
    const Mark = struct { []const u8, usize };
    const Case = struct { body: []const u8, query: []const u8, anchor: usize = 0, shown: ?[]const u8, marks: []const Mark = &.{} };
    const long = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    for ([_]Case{
        .{ .body = "Chief of Staff", .query = "chief of staff", .shown = "Chief of Staff", .marks = &.{ .{ "Chief", 0 }, .{ "of", 6 }, .{ "Staff", 9 } } },
        .{ .body = "Chief of Staff", .query = "chief of st", .shown = "Chief of Staff", .marks = &.{ .{ "Chief", 0 }, .{ "of", 6 }, .{ "St", 9 } } },
        .{ .body = "Chief of Staff", .query = "chief of st ", .shown = "Chief of Staff", .marks = &.{ .{ "Chief", 0 }, .{ "of", 6 } } },
        .{ .body = "Chief of Staff", .query = "chie", .shown = "Chief of Staff", .marks = &.{.{ "Chie", 0 }} },
        .{ .body = "Chief of Staff", .query = "chie of", .shown = null },
        .{ .body = "staff meeting with the chief", .query = "chief staff ", .anchor = 1, .shown = "staff meeting with the chief", .marks = &.{ .{ "staff", 0 }, .{ "chief", 23 } } },
        .{ .body = "proof of chiefs", .query = "of chief ", .shown = "proof of chiefs", .marks = &.{.{ "of", 6 }} },
        .{ .body = "proof of chiefs", .query = "of chief", .shown = "proof of chiefs", .marks = &.{ .{ "of", 6 }, .{ "chief", 9 } } },
        .{ .body = "no match here", .query = "chief", .shown = null },
        .{ .body = "ab " ++ long ++ " of chief", .query = "chief ab of ", .shown = long[24..] ++ " of chief", .marks = &.{ .{ "of", 37 }, .{ "chief", 40 } } },
        .{ .body = "chief " ++ long ++ long ++ long ++ " staff", .query = "chief staff", .shown = ("chief " ++ long ++ long ++ long)[0..160], .marks = &.{.{ "chief", 0 }} },
        .{ .body = "a a a a a a a a a chief", .query = "a chief", .anchor = 1, .shown = "a a a a a a a a a chief", .marks = &.{ .{ "a", 0 }, .{ "a", 2 }, .{ "a", 4 }, .{ "a", 6 }, .{ "a", 8 }, .{ "a", 10 }, .{ "a", 12 }, .{ "chief", 18 } } },
        .{ .body = "a a a a a a a a a a", .query = "a", .shown = "a a a a a a a a a a", .marks = &.{ .{ "a", 0 }, .{ "a", 2 }, .{ "a", 4 }, .{ "a", 6 }, .{ "a", 8 }, .{ "a", 10 }, .{ "a", 12 }, .{ "a", 14 } } },
    }) |case| {
        const terms = try Terms.parse(case.query);
        const found = excerpt(case.body, terms.slice()[case.anchor], terms.slice()) orelse {
            try std.testing.expect(case.shown == null);
            continue;
        };
        const shown = case.body[found.start..found.end];
        try std.testing.expectEqualStrings(case.shown.?, shown);
        try std.testing.expect(found.highlights.sound(shown));
        try std.testing.expectEqual(case.marks.len, found.highlights.count);
        for (case.marks, found.highlights.slice()) |mark, span| {
            try std.testing.expectEqual(mark[1], span.offset);
            try std.testing.expectEqualStrings(mark[0], shown[span.offset..][0..span.length]);
        }
    }
}

test "an excerpt of broken text keeps its anchor, so the snippet's text check sees the damage" {
    const torn = "a" ++ @as([200]u8, @splat(0x80));
    const terms = try Terms.parse("a");
    const found = excerpt(torn, terms.slice()[0], terms.slice()).?;
    var snippet: Bounded(api.max_snippet_bytes) = .{};
    try std.testing.expectError(error.InvalidUtf8, snippet.set(torn[found.start..found.end]));
}

fn build(comptime text: *const [32]u8) Bounded(32) {
    var value: Bounded(32) = .{};
    value.set(text) catch unreachable;
    return value;
}

const current = build("0123456789abcdef0123456789abcdef");
const rebuilt = build("fedcba9876543210fedcba9876543210");

fn started(query: []const u8, kinds: api.Kinds, limit: u8) api.Request {
    var start: api.Start = .{ .query = .{}, .kinds = kinds, .limit = limit };
    start.query.set(query) catch unreachable;
    return .{ .start = start };
}

fn continued(issued: Bounded(32), query: []const u8, before: i64, labels_before: i64, limit: u8) api.Request {
    var cursor: Cursor = .{ .start = .{ .query = .{}, .limit = limit }, .before = before, .labels_before = labels_before, .generation = issued };
    cursor.start.query.set(query) catch unreachable;
    var token: api.Cursor = .{};
    cursor.encode(&token) catch unreachable;
    return .{ .continue_from = token };
}

test "a search page opens only on a current, well-formed request over a built corpus, and starts where its request says" {
    const built: Indexed = .{ .generation = current, .indexed = 40, .initial = 30, .latest = 40 };
    const behind: Indexed = .{ .generation = current, .indexed = 35, .initial = 30, .latest = 40 };
    const building: Indexed = .{ .generation = current, .indexed = 20, .initial = 30, .latest = 40 };
    const Expected = union(enum) { failed: anyerror, restart, building, ready: struct { catching_up: bool, before: i64, labels_before: i64 } };
    const Case = struct { request: api.Request, at: Indexed, expected: Expected };
    const all: api.Kinds = .full;
    const activity: api.Kinds = .initMany(&.{ .user, .call });
    var token: api.Cursor = .{};
    token.set("not a cursor") catch unreachable;
    for ([_]Case{
        .{ .request = started("deploy", all, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 41, .labels_before = std.math.maxInt(i64) } } },
        .{ .request = started("deploy", activity, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 41, .labels_before = 0 } } },
        .{ .request = started("deploy", all, 16), .at = behind, .expected = .{ .ready = .{ .catching_up = true, .before = 36, .labels_before = std.math.maxInt(i64) } } },
        .{ .request = started("deploy", all, 16), .at = building, .expected = .building },
        .{ .request = started(" !? ", all, 16), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", all, 0), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", all, api.max_hits + 1), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", .empty, 16), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started(" !? ", all, 16), .at = building, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = continued(current, "deploy", 12, 0, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 12, .labels_before = 0 } } },
        .{ .request = continued(current, "deploy", 37, 7, 16), .at = behind, .expected = .{ .failed = error.InvalidCursor } },
        .{ .request = continued(current, "deploy", 36, 7, 16), .at = behind, .expected = .{ .ready = .{ .catching_up = true, .before = 36, .labels_before = 7 } } },
        .{ .request = continued(rebuilt, "deploy", 12, 0, 16), .at = built, .expected = .restart },
        .{ .request = continued(rebuilt, " !? ", 12, 0, 16), .at = built, .expected = .restart },
        .{ .request = continued(current, " !? ", 12, 0, 16), .at = built, .expected = .{ .failed = error.InvalidCursor } },
        .{ .request = continued(rebuilt, "deploy", 12, 0, 255), .at = built, .expected = .restart },
        .{ .request = continued(current, "deploy", 12, 0, 255), .at = built, .expected = .{ .failed = error.InvalidCursor } },
        .{ .request = continued(current, "deploy", 12, 0, 0), .at = built, .expected = .{ .failed = error.InvalidCursor } },
        .{ .request = continued(current, "deploy", 12, 0, 16), .at = building, .expected = .building },
        .{ .request = .{ .continue_from = token }, .at = built, .expected = .{ .failed = error.InvalidCursor } },
    }) |case| {
        var cursor: Cursor = undefined;
        const opened = open(&case.request, case.at, &cursor) catch |err| {
            try std.testing.expectEqual(case.expected.failed, err);
            continue;
        };
        switch (case.expected) {
            .failed => return error.TestExpectedFailure,
            .restart => try std.testing.expect(opened == .restart),
            .building => try std.testing.expect(opened == .building),
            .ready => |ready| {
                try std.testing.expectEqual(ready.catching_up, opened.ready.catching_up);
                try std.testing.expectEqual(ready.before, cursor.before);
                try std.testing.expectEqual(ready.labels_before, cursor.labels_before);
                try std.testing.expectEqualStrings("deploy", opened.ready.terms.slice()[0].text);
                try std.testing.expectEqualStrings(current.slice(), cursor.generation.slice());
            },
        }
    }
}

test "a cursor reads back as it was written, and any field out of range or missing makes it invalid" {
    var cursor: Cursor = .{ .start = .{ .query = .{}, .kinds = .initMany(&.{ .label, .call }), .archive = .archived, .limit = 9 }, .before = 77, .labels_before = 5, .generation = current };
    cursor.start.query.set("two: words") catch unreachable;
    var token: api.Cursor = .{};
    try cursor.encode(&token);
    const back = try Cursor.decode(token.slice());
    try std.testing.expectEqual(cursor.before, back.before);
    try std.testing.expectEqual(cursor.labels_before, back.labels_before);
    try std.testing.expectEqual(cursor.start.kinds.bits.mask, back.start.kinds.bits.mask);
    try std.testing.expectEqual(cursor.start.archive, back.start.archive);
    try std.testing.expectEqual(cursor.start.limit, back.start.limit);
    try std.testing.expectEqualStrings("two: words", back.start.query.slice());
    const encoder = std.base64.url_safe_no_pad.Encoder;
    for ([_][]const u8{
        "0123456789abcdef0123456789abcdef:0:0:1:all:9:q",
        "0123456789abcdef0123456789abcdef:-1:0:1:all:9:q",
        "0123456789abcdef0123456789abcdef:549755813888:0:1:all:9:q",
        "0123456789abcdef0123456789abcdef:5:-1:1:all:9:q",
        "0123456789abcdef0123456789abcdef:5:0:1:some:9:q",
        "0123456789abcdef0123456789abcdef:5:0:1:all:300:q",
        "0123456789abcdef0123456789abcdef:5:0:1:all",
        "short:5:0:1:all:9:q",
    }) |raw| {
        var bad: api.Cursor = .{};
        bad.len = encoder.encode(&bad.bytes, raw).len;
        try std.testing.expectError(error.InvalidCursor, Cursor.decode(bad.slice()));
    }
    try std.testing.expectError(error.InvalidCursor, Cursor.decode("@@@"));
}

test "a corpus checkpoint is sound only with no negative count and its latest key at or past both others and within the row stride" {
    const Row = struct { indexed: i64, initial: i64, latest: i64, sound: bool };
    const top = std.math.maxInt(i64) / stride;
    for ([_]Row{
        .{ .indexed = 0, .initial = 0, .latest = 0, .sound = true },
        .{ .indexed = 3, .initial = 5, .latest = 9, .sound = true },
        .{ .indexed = 9, .initial = 2, .latest = 9, .sound = true },
        .{ .indexed = top - 1, .initial = top - 1, .latest = top - 1, .sound = true },
        .{ .indexed = 0, .initial = 0, .latest = top, .sound = false },
        .{ .indexed = -1, .initial = 0, .latest = 4, .sound = false },
        .{ .indexed = 0, .initial = -1, .latest = 4, .sound = false },
        .{ .indexed = 2, .initial = 5, .latest = 4, .sound = false },
        .{ .indexed = 5, .initial = 2, .latest = 4, .sound = false },
        .{ .indexed = 0, .initial = 0, .latest = -1, .sound = false },
    }) |row| try std.testing.expectEqual(row.sound, soundCounts(row.indexed, row.initial, row.latest));
}
