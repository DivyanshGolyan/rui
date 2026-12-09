const std = @import("std");
const Bounded = @import("../bounded.zig").Bounded;
const store_path = @import("../store_path.zig");
const validStoreId = @import("../store_id.zig").valid;

pub const Object = struct { kind: enum { table, index, foreign_key }, name: []const u8, sql: []const u8 };

pub const Shadow = struct { name: []const u8, sql: []const u8 };

pub const Row = struct { kind: []const u8, name: []const u8, table: []const u8, sql: ?[]const u8 };

pub const Verdict = union(enum) { admitted, refused, differs: Object };

pub const Catalog = struct {
    expected: []const Object,
    shadows: []const Shadow,
    matched: usize = 0,
    shadow_matched: usize = 0,

    pub fn of(expected: []const Object, shadows: []const Shadow) Catalog {
        return .{ .expected = expected, .shadows = shadows };
    }

    pub fn take(self: *Catalog, row: Row) Verdict {
        const sql = row.sql orelse {
            if (!std.mem.eql(u8, row.kind, "index")) return .refused;
            for (self.expected) |object| {
                if (object.kind == .table and std.mem.eql(u8, object.name, row.table)) return .admitted;
            }
            return .refused;
        };
        for (self.shadows) |shadow| {
            if (!std.mem.eql(u8, row.name, shadow.name)) continue;
            if (!std.mem.eql(u8, row.kind, "table") or !std.mem.eql(u8, shadow.sql, sql)) return .refused;
            self.shadow_matched += 1;
            return .admitted;
        }
        for (self.expected) |object| {
            if (!std.mem.eql(u8, object.name, row.name)) continue;
            if (!std.mem.eql(u8, @tagName(object.kind), row.kind) or !Definition.same(object.kind == .table, object.sql, sql)) return .{ .differs = object };
            self.matched += 1;
            return .admitted;
        }
        return .refused;
    }

    pub fn complete(self: *const Catalog) bool {
        return self.matched == self.expected.len and self.shadow_matched == self.shadows.len;
    }
};

pub const Selector = Bounded(store_path.max_bytes);

pub const StoreRow = struct { format: ?i64, store_id: []const u8, selector: []const u8 };

pub const RowVerdict = union(enum) {
    current,
    refused: error{ WrongStoreVersion, WrongStoreIdentity, ValueTooLong, InvalidUtf8 },
    elsewhere: Selector,
};

pub fn storeRow(found: ?StoreRow, format: u32, selector: []const u8) RowVerdict {
    const row = found orelse return .{ .refused = error.WrongStoreVersion };
    const found_format = row.format orelse return .{ .refused = error.WrongStoreVersion };
    if (found_format != format) return .{ .refused = error.WrongStoreVersion };
    if (!validStoreId(row.store_id)) return .{ .refused = error.WrongStoreIdentity };
    const saved = Selector.from(row.selector) catch |err| return .{ .refused = err };
    return if (saved.eql(selector)) .current else .{ .elsewhere = saved };
}

pub const Opening = union(enum) { current, refused, migrate: u32 };

pub fn opening(found: u32, baseline: u32, current: u32) Opening {
    if (found == current) return .current;
    if (found < baseline or found > current) return .refused;
    return .{ .migrate = found - baseline };
}

pub const Definition = struct {
    pub fn same(clauses: bool, expected: []const u8, found: []const u8) bool {
        if (!clauses or std.mem.startsWith(u8, expected, "CREATE VIRTUAL TABLE")) return eqlCollapsed(expected, found);
        const left = split(expected) orelse return eqlCollapsed(expected, found);
        const right = split(found) orelse return false;
        if (!eqlCollapsed(left.head, right.head) or !eqlCollapsed(left.tail, right.tail)) return false;
        var count: usize = 0;
        var walk: Clauses = .{ .body = left.body };
        while (walk.next()) |clause| : (count += 1) {
            if (occurrences(left.body, clause) != occurrences(right.body, clause)) return false;
        }
        return occurrences(right.body, null) == count;
    }

    const Parts = struct { head: []const u8, body: []const u8, tail: []const u8 };

    fn split(text: []const u8) ?Parts {
        var scan: Scanner = .{ .text = text };
        var open: ?usize = null;
        while (scan.next()) |at| {
            if (scan.quote != null) continue;
            switch (text[at]) {
                '(' => {
                    if (scan.depth == 1 and open == null) open = at;
                },
                ')' => if (scan.depth == 0) {
                    const start = open orelse return null;
                    return .{ .head = text[0..start], .body = text[start + 1 .. at], .tail = text[at + 1 ..] };
                },
                else => {},
            }
        }
        return null;
    }

    fn occurrences(body: []const u8, clause: ?[]const u8) usize {
        var walk: Clauses = .{ .body = body };
        var count: usize = 0;
        while (walk.next()) |found| {
            if (clause == null or eqlCollapsed(found, clause.?)) count += 1;
        }
        return count;
    }

    const Clauses = struct {
        body: []const u8,
        at: usize = 0,

        fn next(self: *Clauses) ?[]const u8 {
            if (self.at > self.body.len) return null;
            var scan: Scanner = .{ .text = self.body, .at = self.at };
            while (scan.next()) |at| {
                if (scan.quote == null and scan.depth == 0 and self.body[at] == ',') {
                    defer self.at = at + 1;
                    return self.body[self.at..at];
                }
            }
            defer self.at = self.body.len + 1;
            return self.body[self.at..];
        }
    };

    const Scanner = struct {
        text: []const u8,
        at: usize = 0,
        depth: usize = 0,
        quote: ?u8 = null,

        fn next(self: *Scanner) ?usize {
            if (self.at >= self.text.len) return null;
            const at = self.at;
            const byte = self.text[at];
            self.at += 1;
            if (self.quote) |close| {
                if (byte == close) self.quote = null;
                return at;
            }
            switch (byte) {
                '\'', '"', '`' => self.quote = byte,
                '[' => self.quote = ']',
                '(' => self.depth += 1,
                ')' => self.depth -|= 1,
                else => {},
            }
            return at;
        }
    };

    fn eqlCollapsed(left: []const u8, right: []const u8) bool {
        var a: Collapsed = .{ .scan = .{ .text = left } };
        var b: Collapsed = .{ .scan = .{ .text = right } };
        while (true) {
            const x = a.next();
            const y = b.next();
            if (x == null or y == null) return x == null and y == null;
            if (x.? != y.?) return false;
        }
    }

    const Collapsed = struct {
        scan: Scanner,
        started: bool = false,
        space: bool = false,
        held: ?u8 = null,

        fn next(self: *Collapsed) ?u8 {
            if (self.held) |byte| {
                self.held = null;
                return byte;
            }
            while (true) {
                const outside = self.scan.quote == null;
                const at = self.scan.next() orelse return null;
                const byte = self.scan.text[at];
                if (outside and std.ascii.isWhitespace(byte)) {
                    self.space = self.started;
                    continue;
                }
                self.started = true;
                if (self.space) {
                    self.space = false;
                    self.held = byte;
                    return ' ';
                }
                return byte;
            }
        }
    };
};

test "a table definition matches by its clauses in any layout and order, and every changed clause refuses it" {
    const table = "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT";
    try std.testing.expect(Definition.same(true, table, table));
    try std.testing.expect(Definition.same(true, table, "CREATE TABLE t(\n    a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),   b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n UNIQUE(a,b), c INTEGER REFERENCES u(id) ON DELETE CASCADE\n)   STRICT"));
    try std.testing.expect(!Definition.same(true, table, "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x, y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT"));
    inline for (.{
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL,\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id),\n UNIQUE(a,b)\n) STRICT",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(b,a)\n) STRICT",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b),\n CHECK(a<>c)\n) STRICT",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n b TEXT COLLATE NOCASE CHECK(b<>'x,y)'),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT, WITHOUT ROWID",
        "CREATE TABLE t(\n a INTEGER PRIMARY KEY NOT NULL CHECK(a>0),\n c INTEGER REFERENCES u(id) ON DELETE CASCADE,\n UNIQUE(a,b)\n) STRICT",
    }) |changed| try std.testing.expect(!Definition.same(true, table, changed));
    try std.testing.expect(Definition.same(false, "CREATE INDEX i ON t(a,b) WHERE a>0", "CREATE INDEX i ON t(a,b)\n WHERE a>0"));
    try std.testing.expect(!Definition.same(false, "CREATE INDEX i ON t(a,b)", "CREATE INDEX i ON t(b,a)"));
    try std.testing.expect(!Definition.same(true, "CREATE VIRTUAL TABLE v USING fts5(a, b)", "CREATE VIRTUAL TABLE v USING fts5(b, a)"));
}

test "a catalog admits each expected object once by its definition, the shadow tables and auto-indexes, and nothing else" {
    const expected = [_]Object{
        .{ .kind = .table, .name = "t", .sql = "CREATE TABLE t(a INTEGER, b TEXT)" },
        .{ .kind = .index, .name = "i", .sql = "CREATE INDEX i ON t(a)" },
    };
    const shadows = [_]Shadow{.{ .name = "s", .sql = "CREATE TABLE 's'(k)" }};
    const Case = struct { row: Row, verdict: std.meta.Tag(Verdict) };
    const cases = [_]Case{
        .{ .row = .{ .kind = "table", .name = "t", .table = "t", .sql = "CREATE TABLE t(a INTEGER, b TEXT)" }, .verdict = .admitted },
        .{ .row = .{ .kind = "table", .name = "t", .table = "t", .sql = "CREATE TABLE t(\n b TEXT,\n a INTEGER\n)" }, .verdict = .admitted },
        .{ .row = .{ .kind = "table", .name = "t", .table = "t", .sql = "CREATE TABLE t(a ANY, b TEXT)" }, .verdict = .differs },
        .{ .row = .{ .kind = "index", .name = "t", .table = "t", .sql = "CREATE TABLE t(a INTEGER, b TEXT)" }, .verdict = .differs },
        .{ .row = .{ .kind = "index", .name = "i", .table = "t", .sql = "CREATE INDEX i ON t(a)" }, .verdict = .admitted },
        .{ .row = .{ .kind = "index", .name = "i", .table = "t", .sql = "CREATE  INDEX i\nON t(a)" }, .verdict = .admitted },
        .{ .row = .{ .kind = "index", .name = "i", .table = "t", .sql = "CREATE INDEX i ON t(b)" }, .verdict = .differs },
        .{ .row = .{ .kind = "table", .name = "stray", .table = "stray", .sql = "CREATE TABLE stray(a INTEGER)" }, .verdict = .refused },
        .{ .row = .{ .kind = "view", .name = "v", .table = "v", .sql = "CREATE VIEW v AS SELECT 1" }, .verdict = .refused },
        .{ .row = .{ .kind = "index", .name = "sqlite_autoindex_t_1", .table = "t", .sql = null }, .verdict = .admitted },
        .{ .row = .{ .kind = "index", .name = "sqlite_autoindex_i_1", .table = "i", .sql = null }, .verdict = .refused },
        .{ .row = .{ .kind = "index", .name = "sqlite_autoindex_u_1", .table = "u", .sql = null }, .verdict = .refused },
        .{ .row = .{ .kind = "table", .name = "t", .table = "t", .sql = null }, .verdict = .refused },
        .{ .row = .{ .kind = "table", .name = "s", .table = "s", .sql = "CREATE TABLE 's'(k)" }, .verdict = .admitted },
        .{ .row = .{ .kind = "table", .name = "s", .table = "s", .sql = "CREATE TABLE 's'(k, v)" }, .verdict = .refused },
        .{ .row = .{ .kind = "index", .name = "s", .table = "s", .sql = "CREATE TABLE 's'(k)" }, .verdict = .refused },
    };
    for (cases) |case| {
        var catalog: Catalog = .of(&expected, &shadows);
        const verdict = catalog.take(case.row);
        try std.testing.expectEqual(case.verdict, std.meta.activeTag(verdict));
        if (verdict == .differs) try std.testing.expectEqualStrings(case.row.name, verdict.differs.name);
        try std.testing.expect(!catalog.complete());
    }
}

test "a catalog is complete only when every expected object and shadow table was found" {
    const expected = [_]Object{
        .{ .kind = .table, .name = "t", .sql = "CREATE TABLE t(a)" },
        .{ .kind = .index, .name = "i", .sql = "CREATE INDEX i ON t(a)" },
    };
    const shadows = [_]Shadow{.{ .name = "s", .sql = "CREATE TABLE 's'(k)" }};
    const table: Row = .{ .kind = "table", .name = "t", .table = "t", .sql = "CREATE TABLE t(a)" };
    const index: Row = .{ .kind = "index", .name = "i", .table = "t", .sql = "CREATE INDEX i ON t(a)" };
    const shadow: Row = .{ .kind = "table", .name = "s", .table = "s", .sql = "CREATE TABLE 's'(k)" };
    const auto: Row = .{ .kind = "index", .name = "sqlite_autoindex_t_1", .table = "t", .sql = null };
    const cases = [_]struct { rows: []const Row, complete: bool }{
        .{ .rows = &.{ table, index, shadow }, .complete = true },
        .{ .rows = &.{ shadow, auto, index, table }, .complete = true },
        .{ .rows = &.{ table, index }, .complete = false },
        .{ .rows = &.{ table, shadow }, .complete = false },
        .{ .rows = &.{ index, shadow, auto }, .complete = false },
        .{ .rows = &.{ auto, auto, shadow }, .complete = false },
        .{ .rows = &.{}, .complete = false },
    };
    for (cases) |case| {
        var catalog: Catalog = .of(&expected, &shadows);
        for (case.rows) |row| try std.testing.expectEqual(Verdict.admitted, catalog.take(row));
        try std.testing.expectEqual(case.complete, catalog.complete());
    }
    var empty: Catalog = .of(&.{}, &.{});
    try std.testing.expect(empty.complete());
}

test "a store row is current only at the format, with a Store id, naming the selector it opens under" {
    const id = "0123456789abcdef0123456789abcdef";
    const long: [store_path.max_bytes + 1]u8 = @splat('s');
    const longest: [store_path.max_bytes]u8 = @splat('s');
    const Expect = union(enum) { current, refused: anyerror, elsewhere: []const u8 };
    const cases = [_]struct { row: ?StoreRow, selector: []const u8 = "/store", expect: Expect }{
        .{ .row = .{ .format = 140, .store_id = id, .selector = "/store" }, .expect = .current },
        .{ .row = .{ .format = 140, .store_id = id, .selector = &longest }, .selector = &longest, .expect = .current },
        .{ .row = null, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = null, .store_id = id, .selector = "/store" }, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = 139, .store_id = id, .selector = "/store" }, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = 141, .store_id = id, .selector = "/store" }, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = 140 + (1 << 32), .store_id = id, .selector = "/store" }, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = -140, .store_id = "", .selector = "\xff" }, .expect = .{ .refused = error.WrongStoreVersion } },
        .{ .row = .{ .format = 140, .store_id = "not-an-id", .selector = "/store" }, .expect = .{ .refused = error.WrongStoreIdentity } },
        .{ .row = .{ .format = 140, .store_id = "0123456789ABCDEF0123456789abcdef", .selector = "/store" }, .expect = .{ .refused = error.WrongStoreIdentity } },
        .{ .row = .{ .format = 140, .store_id = "", .selector = "\xff" }, .expect = .{ .refused = error.WrongStoreIdentity } },
        .{ .row = .{ .format = 140, .store_id = id, .selector = "\xff" }, .expect = .{ .refused = error.InvalidUtf8 } },
        .{ .row = .{ .format = 140, .store_id = id, .selector = &long }, .selector = &long, .expect = .{ .refused = error.ValueTooLong } },
        .{ .row = .{ .format = 140, .store_id = id, .selector = "/elsewhere" }, .expect = .{ .elsewhere = "/elsewhere" } },
        .{ .row = .{ .format = 140, .store_id = id, .selector = "" }, .expect = .{ .elsewhere = "" } },
        .{ .row = .{ .format = 140, .store_id = id, .selector = "/store" }, .selector = "/Store", .expect = .{ .elsewhere = "/store" } },
    };
    for (cases) |case| {
        switch (storeRow(case.row, 140, case.selector)) {
            .current => try std.testing.expect(case.expect == .current),
            .refused => |err| try std.testing.expectEqual(case.expect.refused, err),
            .elsewhere => |saved| try std.testing.expectEqualStrings(case.expect.elsewhere, saved.slice()),
        }
    }
}

test "an existing Store opens at the current format, migrates from the baseline up, and is refused outside that window" {
    const cases = [_]struct { u32, Opening }{
        .{ 140, .current },
        .{ 50, .{ .migrate = 0 } },
        .{ 51, .{ .migrate = 1 } },
        .{ 139, .{ .migrate = 89 } },
        .{ 49, .refused },
        .{ 0, .refused },
        .{ 141, .refused },
        .{ std.math.maxInt(u32), .refused },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], opening(case[0], 50, 140));
}
