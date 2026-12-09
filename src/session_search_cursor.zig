//! Opening one page of a chat search over the Store's search corpus: the words a request matches,
//! where its page starts, and whether the corpus can answer it yet.
const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const api = @import("session_search.zig");

/// Corpus rows of one publication: a publication key times `stride`, plus the row within it.
pub const stride: i64 = 1 << 24;

/// A word is a run of ASCII letters and digits, or of any non-ASCII bytes.
pub fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 128;
}

/// The query's words, each a slice of the query they came from.
pub const Terms = struct {
    words: [api.max_terms][]const u8 = undefined,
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
            terms.words[terms.count] = input[start..end];
            terms.count += 1;
        }
        if (terms.count == 0) return error.InvalidQuery;
        return terms;
    }

    pub fn slice(self: *const Terms) []const []const u8 {
        return self.words[0..self.count];
    }
};

/// Where a search goes on from: what it asked, and the newest publication and label it has not yet listed.
pub const Cursor = struct {
    start: api.Start,
    /// Activity matches still to list come from publications older than this key.
    before: i64,
    /// Label matches still to list come from Sessions created before this `created_seq`; 0 once they are all listed.
    labels_before: i64,
    /// The corpus build the cursor was issued from.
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

/// How far the corpus is indexed, as the Store's checkpoint holds it.
pub const Indexed = struct {
    generation: Bounded(32),
    /// The newest publication indexed.
    indexed: i64,
    /// The newest publication when the corpus build began; until it is indexed the corpus answers nothing.
    initial: i64,
    /// The newest publication.
    latest: i64,
};

pub const Opening = union(enum) {
    /// The corpus was rebuilt since the cursor was issued, so the search starts over.
    restart,
    /// The corpus is still indexing the chats that existed when its build began.
    building,
    /// `terms` are slices of the cursor's query. `catching_up`: publications newer than the index are not searched yet.
    ready: struct { terms: Terms, catching_up: bool },
};

/// Opens a page of `request` against the corpus `at`, filling `cursor` with where the page starts.
/// A bad request is the caller's: an invalid query for a new search, an invalid cursor for a continued one.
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
    if (cursor.start.limit == 0 or cursor.start.limit > api.max_hits or cursor.start.kinds.count() == 0) return malformed;
    if (at.indexed < at.initial) return .building;
    return .{ .ready = .{ .terms = terms, .catching_up = at.indexed < at.latest } };
}

test "a query's words are its runs of letters, digits and non-ASCII bytes, at most the limit and at least one" {
    const Case = struct { query: []const u8, words: ?[]const []const u8 };
    for ([_]Case{
        .{ .query = "deploy", .words = &.{"deploy"} },
        .{ .query = "  fix--the_bug!", .words = &.{ "fix", "the", "bug" } },
        .{ .query = "héllo wörld", .words = &.{ "héllo", "wörld" } },
        .{ .query = "a b c d e f g h", .words = &.{ "a", "b", "c", "d", "e", "f", "g", "h" } },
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
        for (expected, terms.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
    }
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
        // A new search starts past the newest indexed publication, and lists labels first when it asks for them.
        .{ .request = started("deploy", all, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 41, .labels_before = std.math.maxInt(i64) } } },
        .{ .request = started("deploy", activity, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 41, .labels_before = 0 } } },
        .{ .request = started("deploy", all, 16), .at = behind, .expected = .{ .ready = .{ .catching_up = true, .before = 36, .labels_before = std.math.maxInt(i64) } } },
        .{ .request = started("deploy", all, 16), .at = building, .expected = .building },
        .{ .request = started(" !? ", all, 16), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", all, 0), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", all, api.max_hits + 1), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        .{ .request = started("deploy", .empty, 16), .at = built, .expected = .{ .failed = error.InvalidQuery } },
        // A bad query is still the request's, not the corpus's: it fails while the corpus builds too.
        .{ .request = started(" !? ", all, 16), .at = building, .expected = .{ .failed = error.InvalidQuery } },
        // A continued search goes on from its cursor, unless the corpus was rebuilt under it.
        .{ .request = continued(current, "deploy", 12, 0, 16), .at = built, .expected = .{ .ready = .{ .catching_up = false, .before = 12, .labels_before = 0 } } },
        // A cursor can start no further on than one past the newest indexed publication.
        .{ .request = continued(current, "deploy", 37, 7, 16), .at = behind, .expected = .{ .failed = error.InvalidCursor } },
        .{ .request = continued(current, "deploy", 36, 7, 16), .at = behind, .expected = .{ .ready = .{ .catching_up = true, .before = 36, .labels_before = 7 } } },
        .{ .request = continued(rebuilt, "deploy", 12, 0, 16), .at = built, .expected = .restart },
        .{ .request = continued(rebuilt, " !? ", 12, 0, 16), .at = built, .expected = .restart },
        .{ .request = continued(current, " !? ", 12, 0, 16), .at = built, .expected = .{ .failed = error.InvalidCursor } },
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
                try std.testing.expectEqualStrings("deploy", opened.ready.terms.slice()[0]);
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
