const std = @import("std");

pub const Expr = union(enum) {
    col: Col,
    int: i64,
    text: []const u8,
    null_value,
    cmp: Cmp,
    is_null: *const Expr,
    is_not_null: *const Expr,
    not: *const Expr,
    all: []const Expr,
    any: []const Expr,
    one_of: OneOf,
    coalesce: []const Expr,
    case: Case,
    exists: *const Select,
    count: *const Select,
    scalar: *const Scalar,
    between: Between,
    in_list: InList,
    group: *const Expr,
    call: Call,
    param: u8,

    /// The searched form only: `CASE WHEN when THEN then ... [ELSE otherwise] END`; the first arm whose `when` is true gives its value.
    pub const Case = struct { arms: []const Arm, otherwise: ?*const Expr };
    pub const Arm = struct { when: Expr, then: Expr };
    pub const Between = struct { value: *const Expr, low: *const Expr, high: *const Expr };
    pub const InList = struct { value: *const Expr, items: []const Expr };
    pub const Call = struct {
        name: Name,
        args: []const Expr,

        pub const Name = enum {
            length,
            octets,
            same,
            distinct,
            initial,
            charset,

            pub fn spelling(self: Name) []const u8 {
                return switch (self) {
                    .length => "length",
                    .octets => "@octets",
                    .same => "@same",
                    .distinct => "@distinct",
                    .initial => "@initial",
                    .charset => "@charset",
                };
            }

            pub fn arity(self: Name) usize {
                return switch (self) {
                    .length, .octets => 1,
                    .same, .distinct, .initial, .charset => 2,
                };
            }
        };
    };
    pub const Col = struct { alias: []const u8, name: []const u8 };
    pub const Op = enum { eq, ne, bang_ne, lt, le, gt, ge };
    pub const Cmp = struct { op: Op, left: *const Expr, right: *const Expr };
    pub const OneOf = struct { value: *const Expr, set: []const []const u8 };
};

pub const Join = struct {
    pub const Kind = enum { inner, left };

    table: []const u8,
    alias: []const u8,
    on: Expr,
    kind: Kind = .left,
};

/// `alias` is empty when the FROM table has none; then the table's own columns read as bare names.
/// `index` is the base table's hint, written `@index(name)` after its alias; the rules read it not at all.
pub const Select = struct {
    table: []const u8,
    alias: []const u8,
    index: ?[]const u8 = null,
    joins: []const Join = &.{},
    where: Expr,
};

/// `(SELECT value FROM ... WHERE ... [ORDER BY term [DESC],...] [LIMIT 1])`: the first row's `value`, NULL when no row matches.
/// Without an ORDER BY two matching rows are refused, since SQL would pick either one.
pub const Scalar = struct {
    value: Expr,
    query: Select,
    order: []const Order = &.{},
    limit: bool = false,
};

/// An ORDER BY term: a column, ascending unless `desc`.
pub const Order = struct { column: Expr.Col, desc: bool = false };

/// The rule value written as `text`, the Rui SQL `render` gives back byte for byte. A `{name}` hole takes `holes.name`:
/// a rule value is spliced as a subtree, an integer is a literal, a string is a table alias (`{alias}.column`), and a list of
/// strings is the set after `IN`, and `@index({name})` takes a string or a null (no hint). The text is refused at compile time unless it is written exactly as `render` writes it.
pub fn of(comptime text: []const u8, comptime holes: anytype) Expr {
    comptime {
        @setEvalBranchQuota(20_000_000);
        var parser: Parser(@TypeOf(holes)) = .{ .text = text, .holes = holes };
        const expr = parser.disjunction();
        if (parser.at != text.len) parser.fail("unexpected text");
        if (@typeInfo(@TypeOf(holes)).@"struct".field_names.len == 0 and !std.mem.eql(u8, render(expr), text))
            @compileError("rule: `" ++ text ++ "` is not written as it renders: `" ++ render(expr) ++ "`");
        return expr;
    }
}

fn Parser(comptime Holes: type) type {
    return struct {
        text: []const u8,
        holes: Holes,
        at: usize = 0,

        const Self = @This();

        fn fail(self: *Self, comptime why: []const u8) noreturn {
            @compileError(std.fmt.comptimePrint("rule: {s} at byte {d} of `{s}`", .{ why, self.at, self.text }));
        }

        fn eat(self: *Self, comptime token: []const u8) bool {
            if (!std.mem.startsWith(u8, self.text[self.at..], token)) return false;
            self.at += token.len;
            return true;
        }

        fn expect(self: *Self, comptime token: []const u8) void {
            if (!self.eat(token)) self.fail("expected `" ++ token ++ "`");
        }

        fn peek(self: *Self) u8 {
            return if (self.at < self.text.len) self.text[self.at] else 0;
        }

        fn word(self: *Self) []const u8 {
            const start = self.at;
            if (self.peek() == '@') self.at += 1;
            while (std.ascii.isAlphanumeric(self.peek()) or self.peek() == '_') self.at += 1;
            if (self.at == start) self.fail("expected a name");
            return self.text[start..self.at];
        }

        fn disjunction(self: *Self) Expr {
            var parts: []const Expr = &.{self.conjunction()};
            while (self.eat(" OR ")) parts = parts ++ &[_]Expr{self.conjunction()};
            return if (parts.len == 1) parts[0] else .{ .any = parts };
        }

        fn conjunction(self: *Self) Expr {
            var parts: []const Expr = &.{self.negation()};
            while (self.eat(" AND ")) parts = parts ++ &[_]Expr{self.negation()};
            return if (parts.len == 1) parts[0] else .{ .all = parts };
        }

        fn negation(self: *Self) Expr {
            if (!self.eat("NOT ")) return self.predicate();
            const inner = self.operand();
            return .{ .not = &inner };
        }

        fn predicate(self: *Self) Expr {
            const left = self.operand();
            if (self.eat(" IS NOT NULL")) return .{ .is_not_null = &left };
            if (self.eat(" IS NULL")) return .{ .is_null = &left };
            if (self.eat(" BETWEEN ")) {
                const low = self.operand();
                self.expect(" AND ");
                const high = self.operand();
                return .{ .between = .{ .value = &left, .low = &low, .high = &high } };
            }
            if (self.eat(" IN ")) {
                if (self.eat("{")) {
                    const name = self.word();
                    self.expect("}");
                    if (!@hasField(Holes, name)) self.fail("no hole is named " ++ name);
                    const set: []const []const u8 = @field(self.holes, name);
                    return .{ .one_of = .{ .value = &left, .set = set } };
                }
                self.expect("(");
                const items = self.list();
                return .{ .in_list = .{ .value = &left, .items = items } };
            }
            inline for (.{ .{ "<=", .le }, .{ ">=", .ge }, .{ "<>", .ne }, .{ "!=", .bang_ne }, .{ "=", .eq }, .{ "<", .lt }, .{ ">", .gt } }) |pair| {
                if (self.eat(pair[0])) {
                    const right = self.operand();
                    return .{ .cmp = .{ .op = pair[1], .left = &left, .right = &right } };
                }
            }
            return left;
        }

        /// Comma-separated operands up to the closing parenthesis.
        fn list(self: *Self) []const Expr {
            var items: []const Expr = &.{self.operand()};
            while (self.eat(",")) items = items ++ &[_]Expr{self.operand()};
            self.expect(")");
            return items;
        }

        fn operand(self: *Self) Expr {
            const first = self.peek();
            if (self.eat("(SELECT count(*) FROM ")) {
                const query = self.select();
                self.expect(")");
                return .{ .count = &query };
            }
            if (self.eat("(SELECT ")) {
                const value = self.operand();
                self.expect(" FROM ");
                const query = self.select();
                const order = self.orderBy();
                const limit = self.eat(" LIMIT 1");
                self.expect(")");
                const scalar: Scalar = .{ .value = value, .query = query, .order = order, .limit = limit };
                return .{ .scalar = &scalar };
            }
            if (self.eat("(")) {
                const inner = self.disjunction();
                self.expect(")");
                return .{ .group = &inner };
            }
            if (first == '\'') {
                self.at += 1;
                const start = self.at;
                while (self.peek() != '\'') {
                    if (self.peek() == 0) self.fail("an unclosed text");
                    self.at += 1;
                }
                self.at += 1;
                return .{ .text = self.text[start .. self.at - 1] };
            }
            if (first == '?') {
                self.at += 1;
                const at = self.number(u8);
                if (at == 0) self.fail("a statement's parameters count from ?1");
                return .{ .param = at };
            }
            if (first == '-' or std.ascii.isDigit(first)) return .{ .int = self.number(i64) };
            if (first == '{') {
                self.at += 1;
                return self.spliced();
            }
            const name = self.word();
            if (std.mem.eql(u8, name, "NULL")) return .null_value;
            if (std.mem.eql(u8, name, "EXISTS")) {
                self.expect("(SELECT 1 FROM ");
                const query = self.select();
                self.expect(")");
                return .{ .exists = &query };
            }
            if (std.mem.eql(u8, name, "CASE")) return self.case();
            if (self.eat("(")) {
                if (std.mem.eql(u8, name, "coalesce")) return .{ .coalesce = self.list() };
                inline for (std.meta.tags(Expr.Call.Name)) |tag| {
                    if (std.mem.eql(u8, name, tag.spelling())) {
                        const args = self.list();
                        if (args.len != tag.arity()) self.fail(tag.spelling() ++ " takes a different number of arguments");
                        return .{ .call = .{ .name = tag, .args = args } };
                    }
                }
                self.fail("no rule function is named " ++ name);
            }
            if (self.eat(".")) return .{ .col = .{ .alias = name, .name = self.word() } };
            return .{ .col = .{ .alias = "", .name = name } };
        }

        /// The arms after `CASE`, then the optional ELSE, then `END`; the `CASE` word is already read.
        fn case(self: *Self) Expr {
            var arms: []const Expr.Arm = &.{};
            while (self.eat(" WHEN ")) {
                const when = self.disjunction();
                self.expect(" THEN ");
                const then = self.disjunction();
                arms = arms ++ &[_]Expr.Arm{.{ .when = when, .then = then }};
            }
            if (arms.len == 0) self.fail("expected a WHEN after CASE");
            if (self.eat(" ELSE ")) {
                const otherwise = self.disjunction();
                self.expect(" END");
                return .{ .case = .{ .arms = arms, .otherwise = &otherwise } };
            }
            self.expect(" END");
            return .{ .case = .{ .arms = arms, .otherwise = null } };
        }

        fn number(self: *Self, comptime T: type) T {
            const start = self.at;
            if (self.peek() == '-') self.at += 1;
            while (std.ascii.isDigit(self.peek())) self.at += 1;
            return std.fmt.parseInt(T, self.text[start..self.at], 10) catch self.fail("expected a number");
        }

        /// The hole whose name follows `{`: a rule value, an integer literal, or a table alias before `.column`.
        fn spliced(self: *Self) Expr {
            const name = self.word();
            self.expect("}");
            if (!@hasField(Holes, name)) self.fail("no hole is named " ++ name);
            const value = @field(self.holes, name);
            const T = @TypeOf(value);
            if (T == Expr) return value;
            switch (@typeInfo(T)) {
                .int, .comptime_int => return .{ .int = value },
                else => {
                    const alias: []const u8 = value;
                    self.expect(".");
                    return .{ .col = .{ .alias = alias, .name = self.word() } };
                },
            }
        }

        /// The name inside `@index(`: a word, or a `{hole}` whose value is the name (a null value writes no hint).
        fn indexHint(self: *Self) ?[]const u8 {
            const name: ?[]const u8 = if (self.eat("{")) blk: {
                const hole = self.word();
                self.expect("}");
                if (!@hasField(Holes, hole)) self.fail("no hole is named " ++ hole);
                break :blk @field(self.holes, hole);
            } else self.word();
            self.expect(")");
            return name;
        }

        /// True when the next word after a space is a table alias rather than a clause keyword, so a FROM table may have none.
        fn aliasAhead(self: *Self) bool {
            if (!std.mem.startsWith(u8, self.text[self.at..], " ")) return false;
            const saved = self.at;
            self.at += 1;
            const next = self.peekWord();
            self.at = saved;
            return next.len != 0 and !std.mem.eql(u8, next, "WHERE") and !std.mem.eql(u8, next, "JOIN") and !std.mem.eql(u8, next, "LEFT");
        }

        fn peekWord(self: *Self) []const u8 {
            var end = self.at;
            while (end < self.text.len and (std.ascii.isAlphanumeric(self.text[end]) or self.text[end] == '_')) end += 1;
            return self.text[self.at..end];
        }

        /// The optional ` ORDER BY term [DESC],...` of a scalar subquery; empty when absent.
        fn orderBy(self: *Self) []const Order {
            if (!self.eat(" ORDER BY ")) return &.{};
            var terms: []const Order = &.{self.orderTerm()};
            while (self.eat(",")) terms = terms ++ &[_]Order{self.orderTerm()};
            return terms;
        }

        /// One ORDER BY term: a column. SQL reads an integer, bare or in parentheses, as a projected column's position, and the
        /// Store orders only by columns, so the grammar takes nothing else.
        fn orderTerm(self: *Self) Order {
            const value = self.operand();
            if (value != .col) self.fail("an ORDER BY term is a column");
            return .{ .column = value.col, .desc = self.eat(" DESC") };
        }

        fn select(self: *Self) Select {
            const table = self.word();
            const alias = if (self.aliasAhead()) blk: {
                self.expect(" ");
                break :blk self.word();
            } else "";
            const index: ?[]const u8 = if (self.eat(" @index(")) self.indexHint() else null;
            var joins: []const Join = &.{};
            while (true) {
                const kind: Join.Kind = if (self.eat(" LEFT JOIN ")) .left else if (self.eat(" JOIN ")) .inner else break;
                const joined_table = self.word();
                self.expect(" ");
                const joined_alias = self.word();
                self.expect(" ON ");
                joins = joins ++ &[_]Join{.{ .table = joined_table, .alias = joined_alias, .on = self.disjunction(), .kind = kind }};
            }
            self.expect(" WHERE ");
            // A bare column reads an unaliased table, so that table stands alone: beside a join a bare name could mean either.
            if (alias.len == 0 and joins.len != 0) self.fail("a FROM table without an alias takes no JOIN");
            return .{ .table = table, .alias = alias, .index = index, .joins = joins, .where = self.disjunction() };
        }
    };
}

fn symbol(op: Expr.Op) []const u8 {
    return switch (op) {
        .eq => "=",
        .ne => "<>",
        .bang_ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
    };
}

pub fn render(comptime expr: Expr) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return switch (expr) {
            .col => |c| if (c.alias.len == 0) c.name else c.alias ++ "." ++ c.name,
            .int => |value| std.fmt.comptimePrint("{d}", .{value}),
            .text => |value| blk: {
                literalOk(value);
                break :blk "'" ++ value ++ "'";
            },
            .null_value => "NULL",
            .param => |n| std.fmt.comptimePrint("?{d}", .{n}),
            .cmp => |c| operand(c.left.*) ++ symbol(c.op) ++ operand(c.right.*),
            .is_null => |value| operand(value.*) ++ " IS NULL",
            .is_not_null => |value| operand(value.*) ++ " IS NOT NULL",
            .not => |value| "NOT " ++ operand(value.*),
            .all => |parts| joined(parts, " AND "),
            .any => |parts| joined(parts, " OR "),
            .one_of => |s| oneOfText(s),
            .coalesce => |parts| "coalesce(" ++ joined(parts, ",") ++ ")",
            .case => |c| "CASE" ++ armsText(c.arms) ++ (if (c.otherwise) |otherwise| " ELSE " ++ render(otherwise.*) else "") ++ " END",
            .between => |b| operand(b.value.*) ++ " BETWEEN " ++ operand(b.low.*) ++ " AND " ++ operand(b.high.*),
            .in_list => |l| operand(l.value.*) ++ " IN (" ++ joined(l.items, ",") ++ ")",
            .group => |inner| "(" ++ render(inner.*) ++ ")",
            .call => |c| c.name.spelling() ++ "(" ++ joined(c.args, ",") ++ ")",
            .exists => |query| "EXISTS(" ++ selectText("1", query.*, "") ++ ")",
            .count => |query| "(" ++ selectText("count(*)", query.*, "") ++ ")",
            .scalar => |s| scalarText(s.*),
        };
    }
}

fn scalarText(comptime s: Scalar) []const u8 {
    comptime {
        var tail: []const u8 = "";
        for (s.order, 0..) |term, index| tail = tail ++ (if (index == 0) " ORDER BY " else ",") ++ render(.{ .col = term.column }) ++ (if (term.desc) " DESC" else "");
        if (s.limit) tail = tail ++ " LIMIT 1";
        return "(" ++ selectText(operand(s.value), s.query, tail) ++ ")";
    }
}

fn operand(comptime expr: Expr) []const u8 {
    return switch (expr) {
        .col, .int, .text, .null_value, .param, .coalesce, .case, .count, .exists, .scalar, .call, .group => render(expr),
        .all, .any, .not, .cmp, .is_null, .is_not_null, .one_of, .between, .in_list => "(" ++ render(expr) ++ ")",
    };
}

/// The parts joined by `separator`; a disjunction inside a conjunction keeps its parentheses.
fn joined(comptime parts: []const Expr, comptime separator: []const u8) []const u8 {
    comptime {
        if (parts.len == 0) @compileError("rule: a list of operands needs a member");
        var out: []const u8 = "";
        for (parts, 0..) |part, index| {
            const nested = part == .any and std.mem.eql(u8, separator, " AND ");
            out = out ++ (if (index == 0) "" else separator) ++ (if (nested) "(" ++ render(part) ++ ")" else render(part));
        }
        return out;
    }
}

fn armsText(comptime arms: []const Expr.Arm) []const u8 {
    comptime {
        if (arms.len == 0) @compileError("rule: a CASE needs a WHEN arm");
        var out: []const u8 = "";
        for (arms) |arm| out = out ++ " WHEN " ++ render(arm.when) ++ " THEN " ++ render(arm.then);
        return out;
    }
}

fn oneOfText(comptime s: Expr.OneOf) []const u8 {
    comptime {
        if (s.set.len == 0) @compileError("rule: a set needs a member");
        for (s.set) |member| literalOk(member);
        const subject = operand(s.value.*);
        var out: []const u8 = "";
        if (s.set.len <= 2) {
            for (s.set, 0..) |member, index| out = out ++ (if (index == 0) "" else ",") ++ "'" ++ member ++ "'";
            return subject ++ " IN (" ++ out ++ ")";
        }
        for (s.set, 0..) |member, index| out = out ++ (if (index == 0) "" else " OR ") ++ subject ++ "='" ++ member ++ "'";
        return "(" ++ out ++ ")";
    }
}

fn literalOk(comptime value: []const u8) void {
    if (std.mem.indexOfScalar(u8, value, '\'') != null) @compileError("rule: a text literal holds no quote: " ++ value);
}

fn identifierOk(comptime name: []const u8) void {
    if (name.len == 0) @compileError("rule: an empty name");
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') @compileError("rule: a name is letters, digits and underscores: " ++ name);
}

/// The SELECT with its FROM table, hint, joins and WHERE clause; `tail` is the text after the WHERE (ORDER BY, LIMIT 1).
fn selectText(comptime projection: []const u8, comptime query: Select, comptime tail: []const u8) []const u8 {
    comptime {
        identifierOk(query.table);
        if (query.alias.len != 0) identifierOk(query.alias);
        var out: []const u8 = "SELECT " ++ projection ++ " FROM " ++ query.table ++ (if (query.alias.len == 0) "" else " " ++ query.alias);
        if (query.index) |name| {
            identifierOk(name);
            out = out ++ " @index(" ++ name ++ ")";
        }
        for (query.joins) |join| {
            identifierOk(join.table);
            identifierOk(join.alias);
            out = out ++ (if (join.kind == .left) " LEFT JOIN " else " JOIN ") ++ join.table ++ " " ++ join.alias ++ " ON " ++ render(join.on);
        }
        return out ++ " WHERE " ++ render(query.where) ++ tail;
    }
}

test "SH-181 rule text parses into the value it renders from, byte for byte: AND binds tighter than OR, a group keeps its parentheses, every operand keeps its structure" {
    const texts = .{
        "t.a=1 AND t.b IS NULL AND t.c IN ('x','y')",
        "t.a=1 AND (t.b=2 OR t.c=3)",
        "NOT (t.a=1 AND t.b=2)",
        "(t.a=1)=(t.a=2)",
        "(t.a BETWEEN 1 AND 3)=1",
        "(t.a IN (1,2)) IS NULL",
        "length(t.a)=2",
        "t.a=1 AND t.a=2 OR t.a=3",
        "(t.a=1 AND t.a=2) OR t.a=3",
        "@same(t.a,'x')",
        "coalesce(a,b,-1)>=0",
        "NOT EXISTS(SELECT 1 FROM c c WHERE c.p=p.id)",
        "(SELECT count(*) FROM c c LEFT JOIN d d ON d.c=c.id WHERE c.p=p.id AND d.id IS NULL)=0",
        "?3 IS NULL OR t.a<=?3",
        "?1=?255",
        "a<>b AND a!=b",
        "EXISTS(SELECT 1 FROM a x JOIN b y ON y.k=x.k WHERE y.v=1)",
        "EXISTS(SELECT 1 FROM a x LEFT JOIN b y ON y.k=x.k JOIN c z ON z.k=y.k WHERE z.v IS NULL)",
        "EXISTS(SELECT 1 FROM a x @index(a_by_k) WHERE x.k=1)",
    };
    inline for (texts) |text| try std.testing.expectEqualStrings(text, comptime render(of(text, .{})));
}

test "SH-181 an index hole renders the name it is given, and a null one writes no hint" {
    const named = comptime of("EXISTS(SELECT 1 FROM a x @index({idx}) WHERE x.k=1)", .{ .idx = @as(?[]const u8, "a_by_k") });
    try std.testing.expectEqualStrings("EXISTS(SELECT 1 FROM a x @index(a_by_k) WHERE x.k=1)", comptime render(named));
    const unnamed = comptime of("EXISTS(SELECT 1 FROM a x @index({idx}) WHERE x.k=1)", .{ .idx = null });
    try std.testing.expectEqualStrings("EXISTS(SELECT 1 FROM a x WHERE x.k=1)", comptime render(unnamed));
}

test "a hole splices a rule value, an integer, an alias or a set" {
    const inner = comptime of("m.id<=s.cutoff", .{});
    try std.testing.expectEqualStrings(
        "s.session_ref=m.session_ref AND m.id<=s.cutoff AND m.kind IN ('x','y') AND m.n<=5",
        comptime render(of("s.session_ref={m}.session_ref AND {inner} AND {m}.kind IN {kinds} AND {m}.n<={most}", .{ .m = "m", .inner = inner, .kinds = &[_][]const u8{ "x", "y" }, .most = 5 })),
    );
}

test "SH-180 a searched CASE renders the text it parses from, arms in order, with an optional ELSE and as an operand" {
    const texts = .{
        "CASE WHEN t.a=1 THEN t.b END",
        "CASE WHEN t.a IS NULL THEN 0 WHEN t.a>2 THEN t.a ELSE -1 END",
        "CASE WHEN t.a=1 AND t.b=2 THEN 'x' WHEN NOT (t.c IN ('p','q')) THEN NULL END=1",
        "CASE WHEN t.a=1 THEN coalesce(t.b,t.c) ELSE t.a END IS NULL",
    };
    inline for (texts) |text| try std.testing.expectEqualStrings(text, comptime render(of(text, .{})));
}

test "SH-180 a CASE hole splices a rule value, an alias and a set into its arms" {
    const inner = comptime of("m.id<=s.cutoff", .{});
    try std.testing.expectEqualStrings(
        "CASE WHEN m.kind IN ('x','y') THEN m.id<=s.cutoff ELSE m.n END=1",
        comptime render(of("CASE WHEN {m}.kind IN {kinds} THEN {inner} ELSE {m}.n END=1", .{ .m = "m", .inner = inner, .kinds = &[_][]const u8{ "x", "y" } })),
    );
}

test "SH-180 a scalar subquery renders the text it parses from, with an alias or without, an ORDER BY and LIMIT 1 as written" {
    const texts = .{
        "coalesce(m.source_action_id,(SELECT v.action_id FROM action_value v WHERE v.admission_id=m.admission_id))",
        "EXISTS(SELECT 1 FROM session_admission WHERE session_ref=?1 AND turn_id IS NULL AND admission_id>coalesce((SELECT admission_cutoff FROM session_stop WHERE session_ref=?1 ORDER BY admission_cutoff DESC LIMIT 1),0))",
        "(SELECT t.a FROM t t WHERE t.k=1 ORDER BY t.a,t.b DESC LIMIT 1)>0",
        "(SELECT t.a FROM t t WHERE t.k=1 ORDER BY t.a,t.b DESC)>0",
        "(SELECT t.a FROM t t WHERE t.k=1) IS NULL",
        "(SELECT 1 FROM t @index(t_by_k) WHERE k=1)=1",
    };
    inline for (texts) |text| try std.testing.expectEqualStrings(text, comptime render(of(text, .{})));
}
