const std = @import("std");

pub const page_size = 100;

const Relation = enum { next, last, prev, first };

const Link = struct { target: []const u8, relation: Relation };

const Iterator = struct {
    remaining: ?[]const u8,

    fn next(self: *Iterator) error{InvalidLink}!?Link {
        const text = std.mem.trim(u8, self.remaining orelse return null, " \t");
        const origin = "<https://api.github.com";
        if (!std.mem.startsWith(u8, text, origin ++ "/")) return error.InvalidLink;
        const end = std.mem.indexOfScalar(u8, text, '>') orelse return error.InvalidLink;
        const target = text[origin.len..end];
        for (target) |c| if (c <= ' ' or c >= 127 or c == '#' or c == '<') return error.InvalidLink;
        var tail = std.mem.splitScalar(u8, text[end + 1 ..], ',');
        const attribute = std.mem.trim(u8, tail.next().?, " \t");
        const prefix = "; rel=\"";
        const value = std.mem.cutPrefix(u8, attribute, prefix) orelse return error.InvalidLink;
        const name = std.mem.cutSuffix(u8, value, "\"") orelse return error.InvalidLink;
        const relation = std.meta.stringToEnum(Relation, name) orelse return error.InvalidLink;
        self.remaining = if (tail.index == null) null else tail.rest();
        return .{ .target = target, .relation = relation };
    }
};

fn positiveNumber(comptime T: type, text: []const u8) ?T {
    if (text.len == 0) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const number = std.fmt.parseUnsigned(T, text, 10) catch return null;
    return if (number > 0) number else null;
}

pub const Continuation = union(enum) {
    bounded_probe,
    sequential: usize,
};

pub const Repository = struct {
    name: ?[]const u8 = null,
    id: ?u64 = null,

    pub fn prefix(resource: []const u8) ?[]const u8 {
        const path = resource[0 .. std.mem.indexOfScalar(u8, resource, '?') orelse resource.len];
        var parts = std.mem.splitScalar(u8, std.mem.cutPrefix(u8, path, "/") orelse return null, '/');
        const kind = parts.next() orelse return null;
        if (std.mem.eql(u8, kind, "repos")) {
            if ((parts.next() orelse return null).len == 0) return null;
        } else if (!std.mem.eql(u8, kind, "repositories")) return null;
        if ((parts.next() orelse return null).len == 0) return null;
        return path[0 .. parts.index orelse path.len];
    }

    pub fn matches(self: Repository, path: []const u8) bool {
        if (std.mem.cutPrefix(u8, path, "/repos/")) |name| return std.ascii.eqlIgnoreCase(name, self.name orelse return false);
        const id = numericId(path) orelse return false;
        return self.id == id;
    }

    pub fn numericId(path: []const u8) ?u64 {
        const number = std.mem.cutPrefix(u8, path, "/repositories/") orelse return null;
        if (number.len == 0 or number[0] == '0') return null;
        return positiveNumber(u64, number);
    }
};

pub const Aliases = struct {
    name: ?[]const u8 = null,
    redirected: ?[]const u8 = null,
    id: ?u64 = null,
};

pub fn validate(header: []const u8, request_path: []const u8, aliases: Aliases, continuation: Continuation) error{InvalidLink}!bool {
    const path, const filters = std.mem.cutScalar(u8, request_path, '?') orelse return error.InvalidLink;
    const original = Repository.prefix(path) orelse return error.InvalidLink;
    const operation = path[original.len..];
    if (operation.len == 0) return error.InvalidLink;
    const resource = aliases.redirected orelse original;
    const id = Repository.numericId(resource);
    if (id != null and aliases.id != null and id != aliases.id) return error.InvalidLink;
    const repository: Repository = .{ .name = if (id != null) aliases.name else std.mem.cutPrefix(u8, resource, "/repos/"), .id = id orelse aliases.id };

    var entries: Iterator = .{ .remaining = header };
    var has_next = false;
    var later_last = false;
    while (try entries.next()) |entry| {
        const query = std.mem.indexOfScalar(u8, entry.target, '?') orelse return error.InvalidLink;
        const linked_repo = std.mem.cutSuffix(u8, entry.target[0..query], operation) orelse return error.InvalidLink;
        if (!repository.matches(linked_repo)) return error.InvalidLink;
        const number = matchingPage(entry.target[query + 1 ..], filters) orelse return error.InvalidLink;
        switch (continuation) {
            .bounded_probe => {
                if (number > std.math.maxInt(u16)) return error.InvalidLink;
            },
            .sequential => |current| switch (entry.relation) {
                .next => if (has_next or number - 1 != current) return error.InvalidLink,
                .last => {
                    if (number < current) return error.InvalidLink;
                    later_last = later_last or number > current;
                },
                .prev, .first => {},
            },
        }
        has_next = has_next or entry.relation == .next;
    }
    if (later_last and !has_next) return error.InvalidLink;
    return has_next;
}

fn matchingPage(query: []const u8, expected: []const u8) ?usize {
    const filter_count = std.mem.count(u8, expected, "&");
    if (filter_count >= @bitSizeOf(u8)) return null;
    var parts = std.mem.splitScalar(u8, query, '&');
    var page: ?usize = null;
    var seen: u8 = 0;
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, "page=")) {
            if (page != null) return null;
            page = positiveNumber(usize, part[5..]) orelse return null;
            continue;
        }
        var filters = std.mem.splitScalar(u8, expected, '&');
        var mask: u8 = 1;
        while (filters.next()) |filter| : (mask <<= 1) {
            if (std.mem.startsWith(u8, filter, "page=")) continue;
            if (!matchingFilter(part, filter)) continue;
            if (seen & mask != 0) return null;
            seen |= mask;
            break;
        } else return null;
    }
    return if (@popCount(seen) == filter_count) page else null;
}

fn matchingFilter(actual: []const u8, expected: []const u8) bool {
    const head = "head=";
    if (!std.mem.startsWith(u8, expected, head)) return std.mem.eql(u8, actual, expected);
    if (!std.mem.startsWith(u8, actual, head)) return false;
    // GitHub: can re-encode the head owner/ref value when it generates a Link.
    var actual_value = actual[head.len..];
    var expected_value = expected[head.len..];
    while (actual_value.len != 0 and expected_value.len != 0) {
        const actual_byte = queryByte(&actual_value) orelse return false;
        const expected_byte = queryByte(&expected_value) orelse return false;
        if (actual_byte != expected_byte) return false;
    }
    return actual_value.len == 0 and expected_value.len == 0;
}

fn queryByte(value: *[]const u8) ?u8 {
    const first = value.*[0];
    value.* = value.*[1..];
    if (first != '%') return if (first == '+') ' ' else first;
    if (value.*.len < 2) return null;
    const high = std.fmt.charToDigit(value.*[0], 16) catch return null;
    const low = std.fmt.charToDigit(value.*[1], 16) catch return null;
    value.* = value.*[2..];
    return high * 16 + low;
}

const test_sha = "0123456789abcdef0123456789abcdef01234567";

fn expectLink(operation: []const u8, serialized: []const u8, continuation: Continuation, id: ?u64, origin: []const u8, repo: []const u8, query: []const u8, relation: []const u8, expected: error{InvalidLink}!bool) !void {
    const a = std.testing.allocator;
    const request = try std.fmt.allocPrint(a, "/repos/org/repo{s}?{s}", .{ operation, serialized });
    defer a.free(request);
    const header = try std.fmt.allocPrint(a, "<{s}{s}{s}?{s}>; rel=\"{s}\"", .{ origin, repo, operation, query, relation });
    defer a.free(header);
    try std.testing.expectEqual(expected, validate(header, request, .{ .id = id }, continuation));
}

test "PRW-6 every REST pagination endpoint requires the request origin, repository, operation and filters" {
    const origin = "https://api.github.com";
    const named = "/repos/Org/RePo";
    const canonical = "/repositories/123456789012";
    const cases = [_]struct {
        operation: []const u8,
        serialized: []const u8,
        query: []const u8,
        wrong_queries: []const []const u8 = &.{},
        continuation: Continuation = .bounded_probe,
    }{
        .{
            .operation = "/commits/" ++ test_sha ++ "/check-runs",
            .serialized = "per_page=100&page=1&filter=all",
            .query = "filter=all&page=2&per_page=100",
            .wrong_queries = &.{ "per_page=100&page=2", "per_page=100&page=2&filter=latest" },
        },
        .{
            .operation = "/commits/" ++ test_sha ++ "/status",
            .serialized = "per_page=100&page=1",
            .query = "page=2&per_page=100",
            .wrong_queries = &.{"per_page=100&page=2&filter=all"},
        },
        .{
            .operation = "/pulls/5/reviews",
            .serialized = "per_page=100&page=1",
            .query = "per_page=100&page=2",
            .wrong_queries = &.{"page=2&per_page=100&filter=all"},
        },
        .{
            .operation = "/actions/runs",
            .serialized = "event=pull_request&head_sha=" ++ test_sha ++ "&per_page=100&page=1",
            .query = "head_sha=" ++ test_sha ++ "&page=2&per_page=100&event=pull_request",
            .wrong_queries = &.{
                "event=push&head_sha=" ++ test_sha ++ "&per_page=100&page=2",
                "event=pull_request&head_sha=0000000000000000000000000000000000000000&per_page=100&page=2",
                "event=pull_request&head_sha=" ++ test_sha ++ "&per_page=30&page=2",
            },
            .continuation = .{ .sequential = 1 },
        },
        .{
            .operation = "/pulls",
            .serialized = "state=all&head=fork%3Afeat%2Fa%2Bb&per_page=100&page=1",
            .query = "head=fork:feat/a%2bb&page=2&per_page=100&state=all",
            .wrong_queries = &.{
                "head=fork:feat/a%2Bb&state=open&per_page=100&page=2",
                "head=fork:Feat/a%2Bb&state=all&per_page=100&page=2",
                "head=fork:feat/a+b&state=all&per_page=100&page=2",
                "head=fork:feat/a%2&state=all&per_page=100&page=2",
            },
            .continuation = .{ .sequential = 1 },
        },
    };
    const id = 123456789012;
    const reject = error.InvalidLink;
    const a = std.testing.allocator;
    for (cases) |case| {
        try expectLink(case.operation, case.serialized, case.continuation, null, origin, named, case.query, "next", true);
        try expectLink(case.operation, case.serialized, case.continuation, id, origin, canonical, case.query, "next", true);
        try expectLink(case.operation, case.serialized, case.continuation, null, origin, canonical, case.query, "next", reject);
        try expectLink(case.operation, case.serialized, case.continuation, 0, origin, "/repositories/0", case.query, "next", reject);
        for ([_][]const u8{ "/repos/org/other", "/repositories/20", "/repositories/0123456789012" }) |other_repo| {
            try expectLink(case.operation, case.serialized, case.continuation, id, origin, other_repo, case.query, "next", reject);
        }
        for ([_][]const u8{ "http://api.github.com", "https://evil.example", "https://api.github.com.evil.example", "https://api.github.com:443" }) |other_origin| {
            try expectLink(case.operation, case.serialized, case.continuation, id, other_origin, named, case.query, "next", reject);
        }
        try expectLink(case.operation, case.serialized, case.continuation, id, origin, named, case.query, "other", reject);
        for (case.wrong_queries) |wrong| try expectLink(case.operation, case.serialized, case.continuation, id, origin, named, wrong, "next", reject);
        for ([_][]const u8{ "access_token=x", "page=3", "per_page=100", "", "x=#fragment" }) |extra| {
            const repeated = try std.fmt.allocPrint(a, "{s}&{s}", .{ case.query, extra });
            defer a.free(repeated);
            try expectLink(case.operation, case.serialized, case.continuation, id, origin, named, repeated, "next", reject);
        }
        const before_page = std.mem.indexOf(u8, case.query, "page=2").?;
        for ([_][]const u8{ "", "0", "+2", "-2", "2x", "999999999999999999999999999999" }) |number| {
            const invalid = try std.fmt.allocPrint(a, "{s}page={s}{s}", .{ case.query[0..before_page], number, case.query[before_page + "page=2".len ..] });
            defer a.free(invalid);
            try expectLink(case.operation, case.serialized, case.continuation, id, origin, named, invalid, "next", reject);
        }
        const wrong_operation = try std.fmt.allocPrint(a, "{s}/other", .{case.operation});
        defer a.free(wrong_operation);
        const request = try std.fmt.allocPrint(a, "/repos/org/repo{s}?{s}", .{ wrong_operation, case.serialized });
        defer a.free(request);
        const link = try std.fmt.allocPrint(a, "<{s}{s}{s}?{s}>; rel=\"next\"", .{ origin, named, case.operation, case.query });
        defer a.free(link);
        try std.testing.expectError(reject, validate(link, request, .{ .id = id }, case.continuation));
    }
}

test "PRW-6 bounded probes and sequential reads interpret continuation within their own rules" {
    const request = "/repos/org/repo/pulls/5/reviews?per_page=100&page=4";
    const prefix = "<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=";
    const next = prefix ++ "5>; rel=\"next\"";
    const previous_last = prefix ++ "3>; rel=\"last\"";
    const same_last = prefix ++ "4>; rel=\"last\"";
    const later_last = prefix ++ "6>; rel=\"last\"";
    const tail_other_repo = "<https://api.github.com/repositories/20/pulls/5/reviews?per_page=100&page=1>; rel=\"first\"";
    const cases = [_]struct { links: []const u8, probe: error{InvalidLink}!bool, sequential: error{InvalidLink}!bool }{
        .{ .links = next, .probe = true, .sequential = true },
        .{ .links = same_last, .probe = false, .sequential = false },
        .{ .links = later_last, .probe = false, .sequential = error.InvalidLink },
        .{ .links = prefix ++ "3>; rel=\"prev\"", .probe = false, .sequential = false },
        .{ .links = prefix ++ "1>; rel=\"first\"", .probe = false, .sequential = false },
        .{ .links = previous_last, .probe = false, .sequential = error.InvalidLink },
        .{ .links = later_last ++ ", " ++ next, .probe = true, .sequential = true },
        .{ .links = next ++ ", " ++ next, .probe = true, .sequential = error.InvalidLink },
        .{ .links = next ++ ", " ++ tail_other_repo, .probe = error.InvalidLink, .sequential = error.InvalidLink },
        .{ .links = prefix ++ "6>; rel=\"next\"", .probe = true, .sequential = error.InvalidLink },
        .{ .links = prefix ++ "65535>; rel=\"last\"", .probe = false, .sequential = error.InvalidLink },
        .{ .links = next ++ ", " ++ prefix ++ "65536>; rel=\"last\"", .probe = error.InvalidLink, .sequential = true },
        .{ .links = "", .probe = error.InvalidLink, .sequential = error.InvalidLink },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.probe, validate(case.links, request, .{ .id = 10 }, .bounded_probe));
        try std.testing.expectEqual(case.sequential, validate(case.links, request, .{ .id = 10 }, .{ .sequential = 4 }));
    }
}

test "GitHub GET redirects keep links scoped to the responding repository, operation and filters" {
    const path = "/repos/old/name/issues?state=open&page=1";
    const named = "/repos/new/name";
    const numeric = "/repositories/44";
    const origin = "<https://api.github.com";
    const next = "/issues?state=open&page=2>; rel=\"next\"";
    const Row = struct { aliases: Aliases, link: []const u8, want: error{InvalidLink}!bool };
    for ([_]Row{
        .{ .aliases = .{ .redirected = named }, .link = origin ++ named ++ next, .want = true },
        .{ .aliases = .{ .redirected = numeric }, .link = origin ++ numeric ++ next, .want = true },
        .{ .aliases = .{ .redirected = named, .id = 44 }, .link = origin ++ numeric ++ next, .want = true },
        .{ .aliases = .{ .redirected = numeric, .id = 45 }, .link = origin ++ numeric ++ next, .want = error.InvalidLink },
        .{ .aliases = .{ .redirected = named }, .link = origin ++ "/repos/other/name" ++ next, .want = error.InvalidLink },
        .{ .aliases = .{ .redirected = numeric }, .link = origin ++ "/repositories/45" ++ next, .want = error.InvalidLink },
        .{ .aliases = .{ .redirected = named }, .link = origin ++ named ++ "/pulls?state=open&page=2>; rel=\"next\"", .want = error.InvalidLink },
        .{ .aliases = .{ .redirected = named }, .link = origin ++ named ++ "/issues?state=closed&page=2>; rel=\"next\"", .want = error.InvalidLink },
    }) |row| try std.testing.expectEqual(row.want, validate(row.link, path, row.aliases, .{ .sequential = 1 }));
}
