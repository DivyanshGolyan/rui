const std = @import("std");
const statement_inputs = @import("rsql_inputs.zig");
const connection = statement_inputs.connection;
const change_ring = statement_inputs.change_ring;
const session_state = statement_inputs.session_state;
const readiness_rule = statement_inputs.readiness_rule;
pub const Dialect = statement_inputs.Dialect;

pub const reserved_names_checked = true;

const reserved_names = blk: {
    @setEvalBranchQuota(100_000);
    var words: []const []const u8 = &other_reserved;
    for (mysql_reserved) |word| {
        if (!isGrammarWord(word) or hasPlace(word)) words = words ++ .{word};
    }
    break :blk words;
};

const reserved_lookup = blk: {
    @setEvalBranchQuota(100_000);
    var pairs: [reserved_names.len]struct { []const u8 } = undefined;
    for (reserved_names, &pairs) |word, *pair| pair.* = .{word};
    break :blk std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(pairs);
};

const other_reserved = [_][]const u8{ "user", "offset" };

const mysql_reserved = [_][]const u8{
    "accessible",     "add",                 "all",                "alter",              "analyze",       "and",           "as",             "asc",
    "asensitive",     "before",              "between",            "bigint",             "binary",        "blob",          "both",           "by",
    "call",           "cascade",             "case",               "change",             "char",          "character",     "check",          "collate",
    "column",         "condition",           "constraint",         "continue",           "convert",       "create",        "cross",          "cube",
    "cume_dist",      "current_date",        "current_time",       "current_timestamp",  "current_user",  "cursor",        "database",       "databases",
    "day_hour",       "day_microsecond",     "day_minute",         "day_second",         "dec",           "decimal",       "declare",        "default",
    "delayed",        "delete",              "dense_rank",         "desc",               "describe",      "deterministic", "distinct",       "distinctrow",
    "div",            "double",              "drop",               "dual",               "each",          "else",          "elseif",         "empty",
    "enclosed",       "escaped",             "except",             "exists",             "exit",          "explain",       "false",          "fetch",
    "first_value",    "float",               "float4",             "float8",             "for",           "force",         "foreign",        "from",
    "fulltext",       "function",            "generated",          "get",                "grant",         "group",         "grouping",       "groups",
    "having",         "high_priority",       "hour_microsecond",   "hour_minute",        "hour_second",   "if",            "ignore",         "in",
    "index",          "infile",              "inner",              "inout",              "insensitive",   "insert",        "int",            "int1",
    "int2",           "int3",                "int4",               "int8",               "integer",       "intersect",     "interval",       "into",
    "io_after_gtids", "io_before_gtids",     "is",                 "iterate",            "join",          "json_table",    "key",            "keys",
    "kill",           "lag",                 "last_value",         "lateral",            "lead",          "leading",       "leave",          "left",
    "like",           "limit",               "linear",             "lines",              "load",          "localtime",     "localtimestamp", "lock",
    "long",           "longblob",            "longtext",           "loop",               "low_priority",  "match",         "maxvalue",       "mediumblob",
    "mediumint",      "mediumtext",          "middleint",          "minute_microsecond", "minute_second", "mod",           "modifies",       "natural",
    "not",            "no_write_to_binlog",  "nth_value",          "ntile",              "null",          "numeric",       "of",             "on",
    "optimize",       "optimizer_costs",     "option",             "optionally",         "or",            "order",         "out",            "outer",
    "outfile",        "over",                "partition",          "percent_rank",       "precision",     "primary",       "procedure",      "purge",
    "qualify",        "range",               "rank",               "read",               "reads",         "read_write",    "real",           "recursive",
    "references",     "regexp",              "release",            "rename",             "repeat",        "replace",       "require",        "resignal",
    "restrict",       "return",              "revoke",             "right",              "rlike",         "row",           "rows",           "row_number",
    "schema",         "schemas",             "second_microsecond", "select",             "sensitive",     "separator",     "set",            "show",
    "signal",         "smallint",            "spatial",            "specific",           "sql",           "sqlexception",  "sqlstate",       "sqlwarning",
    "sql_big_result", "sql_calc_found_rows", "sql_small_result",   "ssl",                "starting",      "stored",        "straight_join",  "system",
    "table",          "tablesample",         "terminated",         "then",               "tinyblob",      "tinyint",       "tinytext",       "to",
    "trailing",       "trigger",             "true",               "undo",               "union",         "unique",        "unlock",         "unsigned",
    "update",         "usage",               "use",                "using",              "utc_date",      "utc_time",      "utc_timestamp",  "values",
    "varbinary",      "varchar",             "varcharacter",       "varying",            "virtual",       "when",          "where",          "while",
    "window",         "with",                "write",              "xor",                "year_month",    "zerofill",
};

fn hasPlace(word: []const u8) bool {
    for (keywords) |keyword| if (std.ascii.eqlIgnoreCase(word, keyword.word)) return true;
    return false;
}

const Place = enum {
    before_by,
    before_count,
    after_with,
    call,
    window,
    cast_type,
};

const keywords = [_]struct { word: []const u8, place: Place }{
    .{ .word = "order", .place = .before_by },
    .{ .word = "limit", .place = .before_count },
    .{ .word = "offset", .place = .before_count },
    .{ .word = "recursive", .place = .after_with },
    .{ .word = "lead", .place = .call },
    .{ .word = "lag", .place = .call },
    .{ .word = "rank", .place = .call },
    .{ .word = "row_number", .place = .call },
    .{ .word = "rows", .place = .window },
    .{ .word = "range", .place = .window },
    .{ .word = "partition", .place = .before_by },
    .{ .word = "blob", .place = .cast_type },
    .{ .word = "integer", .place = .cast_type },
};

const forbidden_words = [_]struct { word: []const u8, fix: []const u8 }{
    .{ .word = "GLOB", .fix = "write @charset(column,'set') or @initial(column,'set')" },
    .{ .word = "typeof", .fix = "test IS NULL or IS NOT NULL" },
    .{ .word = "unixepoch", .fix = "write @now, the Host's second" },
    .{ .word = "INDEXED", .fix = "write @index(name)" },
    .{ .word = "RETURNING", .fix = "the Host allocates identities; read facts in an earlier round" },
    .{ .word = "last_insert_rowid", .fix = "take the identity from the Store" },
    .{ .word = "CONFLICT", .fix = "read in an earlier round, then guard the write" },
    .{ .word = "MATERIALIZED", .fix = "MySQL cannot update a table its CTE reads; key the writes from Zig" },
    .{ .word = "DEFERRABLE", .fix = "keys are checked as each row is written; write parents first" },
    .{ .word = "BEGIN", .fix = "the Access opens the transaction" },
    .{ .word = "COMMIT", .fix = "call Access.commit" },
    .{ .word = "ROLLBACK", .fix = "return the error; the entry point rolls back" },
    .{ .word = "printf", .fix = "format the text in Zig" },
    .{ .word = "randomblob", .fix = "draw the bytes in Zig" },
    .{ .word = "strftime", .fix = "write @now, the Host's second" },
    .{ .word = "julianday", .fix = "write @now, the Host's second" },
    .{ .word = "iif", .fix = "write CASE WHEN ... THEN ... ELSE ... END" },
};

pub fn portabilityError(comptime text: []const u8, comptime reserved: bool) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(500 * text.len + 1000);
        var index: usize = 0;
        var previous: []const u8 = "";
        var depth: usize = 0;
        var window_depth: ?usize = null;
        var cast_depth: ?usize = null;
        var leading_with = false;
        var first_word = true;
        while (index < text.len) {
            const byte = text[index];
            const pair: []const u8 = text[index..@min(index + 2, text.len)];
            if (std.ascii.isWhitespace(byte)) {
                index += 1;
                continue;
            }
            if (byte == '\'') {
                index = literalEnd(text, index);
            } else if (std.mem.eql(u8, pair, "||")) {
                return "rsql: '||' is OR on MySQL; compute the text in Zig";
            } else if (std.mem.eql(u8, pair, "--") or std.mem.eql(u8, pair, "/*")) {
                return "rsql: '" ++ pair ++ "' comments hide text from this check; write the note as a Zig comment";
            } else if (byte == '"') {
                return "rsql: '\"' quotes a name on Postgres but a string on MySQL; write names bare and strings in single quotes";
            } else if (isWordStart(byte)) {
                const word = text[index..wordEnd(text, index)];
                index += word.len;
                if (first_word) leading_with = std.ascii.eqlIgnoreCase(word, "WITH");
                first_word = false;
                if (leading_with and depth == 0) {
                    if (std.ascii.eqlIgnoreCase(word, "INSERT") or std.ascii.eqlIgnoreCase(word, "REPLACE"))
                        return "rsql: MySQL takes WITH only after INSERT INTO t(columns); write INSERT INTO t(columns) WITH ... SELECT";
                    if (std.ascii.eqlIgnoreCase(word, "SELECT") or std.ascii.eqlIgnoreCase(word, "UPDATE") or std.ascii.eqlIgnoreCase(word, "DELETE"))
                        leading_with = false;
                }
                for (forbidden_words) |forbidden| {
                    if (std.ascii.eqlIgnoreCase(word, forbidden.word)) return "rsql: '" ++ word ++ "' is not portable; " ++ forbidden.fix;
                }
                if (std.ascii.eqlIgnoreCase(previous, "INSERT") and std.ascii.eqlIgnoreCase(word, "OR"))
                    return "rsql: 'INSERT OR' is not portable; read in an earlier round, then guard the write";
                if (reserved) {
                    if (std.ascii.eqlIgnoreCase(word, "rowid")) return "rsql: 'rowid' is SQLite's hidden key; name an explicit INTEGER key column";
                    if (identifierError(word, true)) |message| {
                        const in_window = window_depth != null and window_depth.? == depth;
                        const in_cast = cast_depth != null and cast_depth.? == depth;
                        if (!isKeyword(text, word, index, previous, in_window, in_cast)) return message;
                    }
                }
                if (std.ascii.eqlIgnoreCase(word, "IS")) {
                    var next = nextWord(text, index);
                    if (std.ascii.eqlIgnoreCase(next, "NOT")) next = nextWord(text, skipSpace(text, index) + next.len);
                    if (!std.ascii.eqlIgnoreCase(next, "NULL")) return "rsql: 'IS' compares only with NULL; write @same(a,b) or @distinct(a,b)";
                }
                previous = word;
                continue;
            } else if (byte == '@' or std.ascii.isDigit(byte)) {
                index = wordEnd(text, index + 1);
            } else {
                if (byte == '(') {
                    depth += 1;
                    if (std.ascii.eqlIgnoreCase(previous, "OVER")) window_depth = depth;
                    if (std.ascii.eqlIgnoreCase(previous, "CAST")) cast_depth = depth;
                } else if (byte == ')') {
                    if (window_depth != null and window_depth.? == depth) window_depth = null;
                    if (cast_depth != null and cast_depth.? == depth) cast_depth = null;
                    depth -|= 1;
                }
                index += 1;
            }
            previous = "";
        }
        return null;
    }
}

fn isKeyword(comptime text: []const u8, comptime word: []const u8, comptime end: usize, comptime previous: []const u8, comptime in_window: bool, comptime in_cast: bool) bool {
    for (keywords) |keyword| {
        if (!std.ascii.eqlIgnoreCase(word, keyword.word)) continue;
        const next = skipSpace(text, end);
        return switch (keyword.place) {
            .before_by => std.ascii.eqlIgnoreCase(nextWord(text, end), "BY"),
            .before_count => next < text.len and (text[next] == '?' or std.ascii.isDigit(text[next])),
            .after_with => std.ascii.eqlIgnoreCase(previous, "WITH"),
            .call => end < text.len and text[end] == '(',
            .window => in_window,
            .cast_type => in_cast and std.ascii.eqlIgnoreCase(previous, "AS"),
        };
    }
    return false;
}

fn nextWord(comptime text: []const u8, comptime from: usize) []const u8 {
    const start = skipSpace(text, from);
    return text[start..wordEnd(text, start)];
}

pub fn identifierError(comptime name: []const u8, comptime reserved: bool) ?[]const u8 {
    if (!reserved) return null;
    if (reserved_lookup.has(name)) return "rsql: '" ++ name ++ "' is reserved on some engine; rename it";
    return null;
}

pub fn render(comptime dialect: Dialect, comptime text: []const u8) []const u8 {
    comptime {
        if (portabilityError(text, reserved_names_checked)) |message| @compileError(message ++ ": " ++ text);
        return switch (dialect) {
            .sqlite => renderSqlite(text),
            .mysql => {
                const template = mysqlTemplate(text);
                if (template.slots.len != 0) @compileError("rsql: this text binds nothing: " ++ text);
                return template.parts[0];
            },
        };
    }
}

pub const Bytes = struct { bytes: []const u8 };

pub const Blob = statement_inputs.Blob;
pub const isBlob = statement_inputs.isBlob;
pub const Spill = statement_inputs.Spill;
pub const spills = statement_inputs.spills;
pub const startSpills = statement_inputs.startSpills;
pub const Positive = statement_inputs.Positive;

pub fn sessionHeadColumnsOf(comptime session: []const u8) []const u8 {
    return session ++ ".session_ref," ++ session ++ ".workspace_key," ++ session ++ "_state.next_position," ++ session ++ "_state.detail," ++
        session ++ ".provider," ++ session ++ ".import_id IS NOT NULL AND " ++ session ++ ".import_sealed_at IS NULL AS importing";
}

pub const session_head_columns = sessionHeadColumnsOf("s");

pub fn headRevisionSql(comptime session: []const u8, comptime head: []const u8) []const u8 {
    return " LEFT JOIN session_revision " ++ head ++ " ON " ++ head ++ ".session_ref=" ++ session ++ ".session_ref AND " ++ head ++ ".revision=" ++ session ++ ".revision ";
}

pub const session_head_names = [_][]const u8{ "session_ref", "workspace_key", "next_position", "detail", "provider", "importing" };

pub const SessionHead = statement_inputs.SessionHead;

pub const HeadsRead = struct {
    pub const capacity = change_ring.Touched.max;

    refs: [capacity]change_ring.Id = undefined,
    heads: [capacity]Head = undefined,
    count: u8 = 0,
    oldest: u8 = 0,
    rows_moved: bool = false,

    pub const Head = struct { state: ?session_state.State, provider: ?connection.Name, importing: bool, handed: ?readiness_rule.Work = null };

    pub fn recordInto(heads: ?*HeadsRead, ref: *const change_ring.Id, head: Head) void {
        (heads orelse return).record(ref, head);
    }

    pub fn record(heads: *HeadsRead, ref: *const change_ring.Id, head: Head) void {
        for (heads.refs[0..heads.count], heads.heads[0..heads.count]) |*kept, *place| if (std.mem.eql(u8, kept, ref)) {
            place.* = head;
            return;
        };
        const at = if (heads.count < capacity) heads.count else heads.oldest;
        heads.refs[at] = ref.*;
        heads.heads[at] = head;
        if (heads.count < capacity) heads.count += 1 else heads.oldest = (heads.oldest + 1) % capacity;
    }

    pub fn wrote(heads: *HeadsRead, ref: *const change_ring.Id, state: session_state.State, handed: ?readiness_rule.Work) void {
        for (heads.refs[0..heads.count], heads.heads[0..heads.count]) |*kept, *place| if (std.mem.eql(u8, kept, ref)) {
            place.state = state;
            place.handed = handed;
        };
    }

    pub fn created(heads: *HeadsRead, ref: *const change_ring.Id, state: session_state.State) void {
        heads.record(ref, .{ .state = state, .provider = null, .importing = false });
    }

    pub fn find(heads: *const HeadsRead, ref: *const change_ring.Id) ?Found {
        for (heads.refs[0..heads.count], heads.heads[0..heads.count]) |*kept, head| if (std.mem.eql(u8, kept, ref)) return .{ .state = head.state };
        return null;
    }

    pub fn movedRows(heads: *HeadsRead) void {
        heads.rows_moved = true;
    }

    pub fn committed(heads: *const HeadsRead, ref: *const change_ring.Id) ?Head {
        if (heads.rows_moved) return null;
        for (heads.refs[0..heads.count], heads.heads[0..heads.count]) |*kept, head| if (std.mem.eql(u8, kept, ref)) {
            return if (head.state == null or head.provider == null) null else head;
        };
        return null;
    }

    pub const Found = struct { state: ?session_state.State };

    pub fn tell(heads: ?*const HeadsRead, touched: *change_ring.Touched) void {
        const read = heads orelse return;
        for (read.refs[0..read.count], read.heads[0..read.count]) |*ref, head| touched.mark(ref, .{ .actions = session_state.waitingActions(head.state) });
    }
};

pub const Cardinality = union(enum) {
    one,
    optional,
    at_most: u16,
    each,
};

pub fn Rows(comptime Row: type, comptime max: u16) type {
    return struct {
        items: [max]Row = undefined,
        len: u16 = 0,

        pub fn slice(self: *const @This()) []const Row {
            return self.items[0..self.len];
        }
    };
}

pub const Expect = union(enum) {
    exact: struct { rows: u32, otherwise: anyerror },
    at_most: u32,
    counted: struct { otherwise: anyerror },
};

pub const ReadSpec = struct {
    sql: []const u8,
    Args: type,
    Row: type,
    cardinality: Cardinality,
    compound: bool = false,
    loop_debt: bool = false,
    plan_debt: PlanDebt = .none,
};
pub const WriteSpec = struct { keep_existing: bool = false, sql: []const u8, Args: type, expect: Expect, loop_debt: bool = false, plan_debt: PlanDebt = .none };

pub const PlanDebt = enum {
    none,
    mysql,
    sqlite,
    both,

    pub fn owes(debt: PlanDebt, engine: statement_inputs.Engine) bool {
        return debt == .both or switch (engine) {
            .sqlite => debt == .sqlite,
            .mysql => debt == .mysql,
        };
    }
};

pub fn Read(comptime spec: ReadSpec) type {
    return ReadFrom(statement_table, spec);
}

pub fn Write(comptime spec: WriteSpec) type {
    @setEvalBranchQuota(100_000);
    const each_rows = " FROM @each(?1) ";
    if (comptime std.mem.indexOf(u8, spec.sql, each_rows)) |at| {
        const batch = comptime blk: {
            var normal = spec;
            normal.sql = spec.sql[0..at] ++ " FROM @rows(?1) " ++ spec.sql[at + each_rows.len ..];
            break :blk WriteFrom(statement_table, normal);
        };
        if (spec.expect != .at_most or !std.mem.startsWith(u8, spec.sql, "UPDATE ") or sqliteOne(batch) == null)
            @compileError("@each needs a bounded UPDATE with a single-row form");
        return struct {
            pub const Batch = batch;
            pub const sql = Batch.sql;
            pub const Args = struct {
                buffer: *Buffer,

                pub const Buffer = struct {
                    rows: Rows(batch.Args.Row, @intCast(spec.expect.at_most)) = .{},
                    encoded: batch.Args.Buffer = .{},

                    pub fn add(buffer: *Buffer, row: batch.Args.Row) void {
                        buffer.rows.items[buffer.rows.len] = row;
                        buffer.rows.len += 1;
                    }

                    pub fn args(buffer: *Buffer) Args {
                        return .{ .buffer = buffer };
                    }
                };
            };
        };
    }
    return WriteFrom(statement_table, spec);
}

pub fn RowText(comptime capacity: usize) type {
    return struct {
        pub const max = capacity;
        bytes: []const u8,
    };
}

pub fn RowList(comptime Item: type) type {
    return RowListOf(Item, HeadsRead.capacity);
}

pub fn RowListOf(comptime Item: type, comptime capacity: usize) type {
    @setEvalBranchQuota(100_000);
    const fields = @typeInfo(Item).@"struct";
    const width = comptime blk: {
        var bytes: usize = 2;
        for (fields.field_names, fields.field_types) |name, Field| {
            schema.checkIdentifier(name);
            const field_width: usize = rowWidth(name, Field);
            bytes += 1;
            bytes += if (@typeInfo(Field) == .optional) @max(4, field_width) else field_width;
        }
        break :blk bytes;
    };
    return struct {
        pub const Row = Item;
        pub const max = capacity;
        rows: []const u8,

        const session_column: ?usize = for (fields.field_names, fields.field_types, 0..) |name, Field, i| {
            if (rowKind(name, Field) == .session) break i;
        } else null;

        pub const Sessions = struct {
            rows: std.mem.SplitIterator(u8, .sequence),

            pub fn next(each: *Sessions) ?change_ring.Id {
                const column = session_column orelse return null;
                while (each.rows.next()) |row| {
                    var values = std.mem.splitScalar(u8, std.mem.trim(u8, row, "[]"), ',');
                    for (0..column) |_| _ = values.next();
                    const value = values.next() orelse unreachable;
                    if (std.mem.eql(u8, value, "null")) continue;
                    return value[1..][0..@sizeOf(change_ring.Id)].*;
                }
                return null;
            }
        };

        pub fn sessions(list: @This()) Sessions {
            return .{ .rows = std.mem.splitSequence(u8, list.rows[1 .. list.rows.len - 1], "],[") };
        }

        pub fn bufferBytes(n: usize) usize {
            std.debug.assert(n <= capacity);
            return 1 + width * n;
        }

        pub const Buffer = Builder([bufferBytes(capacity)]u8);
        pub const Slice = Builder([]u8);

        fn Builder(comptime Storage: type) type {
            return struct {
                pub const Args = RowListOf(Item, capacity);
                bytes: Storage = if (Storage == []u8) &.{} else undefined,
                end: usize = 0,
                count: usize = 0,

                pub fn init(bytes: Storage) @This() {
                    return .{ .bytes = bytes };
                }

                pub fn add(list: *@This(), row: Item) void {
                    std.debug.assert(bufferBytes(list.count + 1) <= list.bytes.len);
                    var w = std.Io.Writer.fixed(list.bytes[list.end..]);
                    w.writeAll(if (list.count == 0) "[[" else ",[") catch unreachable;
                    inline for (fields.field_names, fields.field_types, 0..) |name, Field, i| {
                        if (i != 0) w.writeByte(',') catch unreachable;
                        const value = @field(row, name);
                        if (comptime @typeInfo(Field) == .optional) {
                            if (value) |present| writeRowValue(name, @TypeOf(present), present, &w) else w.writeAll("null") catch unreachable;
                        } else writeRowValue(name, Field, value, &w);
                    }
                    w.writeByte(']') catch unreachable;
                    list.end += w.end;
                    list.count += 1;
                }

                pub fn args(list: *@This()) Args {
                    std.debug.assert(list.count > 0);
                    list.bytes[list.end] = ']';
                    return .{ .rows = list.bytes[0 .. list.end + 1] };
                }
            };
        }
    };
}

const RowKind = enum { number, session, binary, text, tag };

fn isRowText(comptime Value: type) bool {
    return @typeInfo(Value) == .@"struct" and @hasDecl(Value, "max") and Value == RowText(Value.max);
}

fn textMax(comptime Value: type) usize {
    if (comptime isRowText(Value)) return Value.max;
    return @sizeOf(@FieldType(Value, "bytes"));
}

fn Plain(comptime Field: type) type {
    return if (@typeInfo(Field) == .optional) @typeInfo(Field).optional.child else Field;
}

fn rowWidth(comptime name: []const u8, comptime Field: type) usize {
    const Value = Plain(Field);
    return switch (rowKind(name, Field)) {
        .number => if (Value == bool) 1 else std.fmt.comptimePrint("{d}", .{if (Value == i64) std.math.minInt(Value) else std.math.maxInt(Value)}).len,
        .session => 2 + @sizeOf(Value),
        .binary => 2 + 2 * @sizeOf(Value),
        .text => 2 + 2 * textMax(Value),
        .tag => blk: {
            var longest: usize = 0;
            for (std.meta.fieldNames(Value)) |tag| longest = @max(longest, tag.len);
            break :blk 2 + longest;
        },
    };
}

fn writeRowValue(comptime name: []const u8, comptime Value: type, value: Value, w: *std.Io.Writer) void {
    switch (comptime rowKind(name, Value)) {
        .number => w.print("{d}", .{if (Value == bool) @intFromBool(value) else value}) catch unreachable,
        .session => w.print("\"{s}\"", .{&value}) catch unreachable,
        .binary => w.print("\"{x}\"", .{&value}) catch unreachable,
        .text => {
            const bytes = if (comptime isRowText(Value)) value.bytes else value.slice();
            std.debug.assert(bytes.len <= textMax(Value));
            w.print("\"{x}\"", .{bytes}) catch unreachable;
        },
        .tag => w.print("\"{s}\"", .{@tagName(value)}) catch unreachable,
    }
}

fn rowKind(comptime name: []const u8, comptime Field: type) RowKind {
    const Value = Plain(Field);
    if (std.mem.eql(u8, name, "session") and Value == change_ring.Id) return .session;
    if (isRowText(Value) or statement_inputs.isBounded(Value)) return .text;
    if (Value == u64 or Value == i64 or Value == u32 or Value == u8 or Value == bool) return .number;
    if (@typeInfo(Value) == .@"enum") return .tag;
    if (@typeInfo(Value) == .array and @typeInfo(Value).array.child == u8) return .binary;
    @compileError("unsupported @rows column " ++ name ++ ": " ++ @typeName(Field));
}

fn isRowList(comptime Args: type) bool {
    return Args != void and @hasDecl(Args, "Row") and @hasDecl(Args, "max") and Args == RowListOf(Args.Row, Args.max);
}

fn rowMarker(comptime Args: type) ?ExpressionMarker {
    return rowMarkerWithInput(Args, arg_a, false);
}

fn sqliteRowColumn(comptime kind: RowKind, comptime value: []const u8, comptime cte: bool) []const u8 {
    return if (cte and kind == .session) "CAST(" ++ value ++ " AS TEXT)" else value;
}

fn rowMarkerWithInput(comptime Args: type, comptime input: []const u8, comptime cte: bool) ?ExpressionMarker {
    @setEvalBranchQuota(100_000);
    if (!isRowList(Args)) return null;
    const fields = @typeInfo(Args.Row).@"struct";
    var sqlite: []const u8 = "";
    var mysql: []const u8 = "";
    var columns: []const u8 = "";
    var binary = false;
    for (fields.field_names, fields.field_types, 0..) |name, Field, i| {
        const sep = if (i == 0) "" else ",";
        const path = std.fmt.comptimePrint("'$[{d}]'", .{i});
        const kind = rowKind(name, Field);
        const Value = Plain(Field);
        const sql_type = switch (kind) {
            .number => if (Value == i64) "BIGINT" else "BIGINT UNSIGNED",
            .session, .binary, .text => std.fmt.comptimePrint("VARBINARY({d})", .{rowWidth(name, Field) - 2}),
            .tag => std.fmt.comptimePrint("VARCHAR({d}) CHARACTER SET utf8mb4", .{rowWidth(name, Field) - 2}),
        };
        columns = columns ++ sep ++ name ++ " " ++ sql_type ++ " PATH " ++ path;
        const extract = "json_extract(value," ++ path ++ ")";
        binary = binary or kind == .binary or kind == .text;
        sqlite = sqlite ++ sep ++ switch (kind) {
            .binary => "unhex(" ++ extract ++ ")",
            .text => "CAST(unhex(" ++ extract ++ ") AS TEXT)",
            .number, .session, .tag => sqliteRowColumn(kind, extract, cte),
        } ++ " AS " ++ name;
        mysql = mysql ++ sep ++ switch (kind) {
            .binary => "UNHEX(" ++ name ++ ")",
            .text => "UNHEX(" ++ name ++ ")",
            .number, .session, .tag => name,
        } ++ " AS " ++ name;
    }
    const relation = "JSON_TABLE(CONVERT(" ++ input ++ " USING utf8mb4),'$[*]' COLUMNS(" ++ columns ++ "))";
    // MySQL: reads a one-row relation as constants, so bounds from it take an index range, only under LIMIT 1.
    const one_row = Args.max == 1 and input[0] == arg_a[0];
    const limit = if (one_row) " LIMIT 1" else "";
    return .{
        .name = "rows",
        .arity = 1,
        .sqlite = "(SELECT " ++ sqlite ++ " FROM json_each(" ++ input ++ "))",
        .mysql = if (binary or one_row) "(SELECT " ++ mysql ++ " FROM " ++ relation ++ " j" ++ limit ++ ")" else relation,
    };
}

fn independentPlanKeys(comptime sql: []const u8) bool {
    const tokens = tokenize(sql);
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const token = tokens[i];
        if (token.isSymbol("(") and tokens[i + 1].is("SELECT")) {
            i = closing(tokens, i);
            continue;
        }
        if (token.is("LIMIT") or token.is("GROUP") or token.is("OVER") or token.is("DISTINCT")) return false;
        if (token.kind == .marker and schema.named(&.{ "@count_where", "@max_where", "@list", "@json_list" }, token.text)) return false;
        if ((token.is("COUNT") or token.is("SUM") or token.is("MIN") or token.is("MAX")) and isCall(tokens, i, tokens.len)) {
            if (argumentRanges(tokens, i + 1, closing(tokens, i + 1)).len == 1) return false;
        }
    }
    return true;
}

fn disjointUpdate(comptime read: type, comptime write: type) bool {
    const statement = parse(write.text).accepted.statement;
    if (statement != .update) return false;
    for (.{ read.sql, read.mysql.prepared() }) |sql| {
        for (tokenize(sql)) |token| {
            if (token.kind != .word) continue;
            for (statement_inputs.stamp_columns) |stamp| if (token.is(stamp)) return false;
            for (statement.update.assigned) |column| if (token.is(column)) return false;
        }
    }
    return true;
}

fn planReadError(comptime S: type, comptime writes: anytype, comptime tables: []const []const u8) ?[]const u8 {
    if (cohortError(S, tables) == null) return null;
    var affecting: []const []const u8 = &.{};
    for (writes, tables) |W, table| {
        if (!disjointUpdate(S, W)) affecting = affecting ++ .{table};
    }
    return cohortError(S, affecting);
}

pub fn checkPlanRead(comptime S: type, comptime writes: anytype) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const parsed = accepted(.read, S.text, S.Args, S.Row, false);
        const root = parsed.statement.select.first;
        if (root.sources.len < 2 or !isRowList(S.Args))
            @compileError("a plan reads one relation rooted at @rows: " ++ S.text);
        if (!pinsOneRow(root, 0)) @compileError("a plan joins at most one row per input key: " ++ S.text);
        const id = root.results[0].value;
        if (parsed.uses[0] != 1 or id != .column or !std.mem.eql(u8, id.column.table orelse "", root.sources[0].alias) or !std.mem.eql(u8, id.column.name, "id"))
            @compileError("a plan returns the id of each key: " ++ S.text);
        if (!independentPlanKeys(S.text)) @compileError("a plan reads each key independently: " ++ S.text);
        var written: [writes.len][]const u8 = undefined;
        for (writes, &written) |W, *table| {
            if (!isRowList(W.Args) or W.expect != .counted)
                @compileError("plan writes count their @rows: " ++ W.text);
            table.* = targetOf(W.text);
        }
        if (planReadError(S, writes, &written)) |message| @compileError(message);
        for (writes) |W| if (cohortError(W, &written)) |message| @compileError(message);
    }
}

fn ReadFrom(comptime table: type, comptime spec: ReadSpec) type {
    const hit = comptime tableHit(table, .read, spec.sql, spec.Args, spec.Row, spec.compound);
    const parsed: ?Parsed = comptime if (hit == null) accepted(.read, spec.sql, spec.Args, spec.Row, spec.compound) else null;
    const facts: Facts = comptime if (hit) |found| found.facts else factsOf(parsed.?);
    comptime {
        if (fillsInPlace(spec.Row) and spec.cardinality != .optional and spec.cardinality != .each)
            @compileError("rsql: a Row that points into its caller's memory is read .optional, with Access.readInto, or .each into its visitor's decoded row: " ++ spec.sql);
    }
    const Made = struct {
        pub const kind: StatementKind = .read;
        pub const made_from = spec;
        pub const Args = spec.Args;
        pub const Row = spec.Row;
        pub const cardinality = spec.cardinality;
        pub const Result = switch (spec.cardinality) {
            .one => Row,
            .optional => ?Row,
            .at_most => |max| Rows(Row, max),
            .each => void,
        };
        pub const sql = statementText(if (hit) |found| found.sqlite else renderStatement(spec.sql, Args));
        pub const mysql: Template = if (hit) |found| found.mysql else typedTemplate(spec.sql, parsed.?.roles, Args);
        pub const uses_now = facts.uses_now;
        pub const single_row = facts.single_row;
        pub const simple = facts.simple and for (facts.bound) |key| {
            const Field = @typeInfo(Args).@"struct".field_types[key.arg - 1];
            if (@typeInfo(Field) != .int) break false;
        } else true;
        pub const loop_debt = spec.loop_debt;
        pub const plan_debt = spec.plan_debt;
        pub const text = spec.sql;
    };
    comptime if (Made.simple and spec.loop_debt) @compileError(simple_debt_message ++ spec.sql);
    comptime if (!Made.simple and spec.plan_debt != .none) @compileError(plan_debt_message ++ spec.sql);
    if (collecting()) collect(.read, spec.sql, signature(.read, spec.Args, spec.Row, spec.compound), Made.sql, Made.mysql, facts);
    return Made;
}

fn WriteFrom(comptime table: type, comptime spec: WriteSpec) type {
    const written = comptime stamped(.mysql, spec.sql);
    const written_sqlite = comptime stamped(.sqlite, sqliteColumns(spec));
    const hit = comptime tableHit(table, .write, spec.sql, spec.Args, void, false);
    const parsed: ?Parsed = comptime if (hit == null) accepted(.write, written, spec.Args, void, false) else null;
    const facts: Facts = comptime if (hit) |found| found.facts else factsOf(parsed.?);
    comptime if (shapeExpectError(facts.shape, spec.expect)) |message| @compileError(message ++ ": " ++ spec.sql);
    comptime if (shapeDeleteError(facts.shape, @import("builtin").is_test)) |message| @compileError(message ++ ": " ++ spec.sql);
    comptime if (facts.simple and spec.loop_debt) @compileError(simple_debt_message ++ spec.sql);
    comptime if (!facts.simple and spec.plan_debt != .none) @compileError(plan_debt_message ++ spec.sql);
    const Made = struct {
        pub const kind: StatementKind = .write;
        pub const made_from = spec;
        pub const Args = spec.Args;
        pub const expect = spec.expect;
        pub const guarded = facts.shape != .insert_row;
        pub const bound_columns = facts.bound;
        pub const sql = statementText(if (hit) |found| found.sqlite else renderStatement(written_sqlite, Args));
        const base: Template = if (hit) |found| found.mysql else typedTemplate(written, parsed.?.roles, Args);
        pub const mysql = if (spec.keep_existing) blk: {
            if (facts.shape != .insert_row or schema.ownerOf(target) != .interned or spec.expect != .at_most or spec.expect.at_most != 1)
                @compileError("keep_existing requires an interned row and an at-most-one insert");
            const key = schema.tables[schema.tableAt(target)].primary_key[0];
            break :blk base.suffix(" ON DUPLICATE KEY UPDATE " ++ key ++ "=" ++ key);
        } else base;
        pub const uses_now = facts.uses_now;
        pub const sqlite_uses_now = marksNow(written_sqlite);
        pub const simple = facts.simple;
        pub const loop_debt = spec.loop_debt;
        pub const plan_debt = spec.plan_debt;
        pub const text = spec.sql;
        pub const session_fields: []const []const u8 = sessionFields(Args);
        pub const target: []const u8 = targetOf(spec.sql);
    };
    if (collecting()) collect(.write, spec.sql, signature(.write, spec.Args, void, false), Made.sql, Made.base, facts);
    return Made;
}

const simple_debt_message = "rsql: a simple statement owes the per-call loop nothing; drop .loop_debt: ";
const plan_debt_message = "rsql: .plan_debt names a simple statement's plan; a statement that is not simple owes its shape first, as .loop_debt: ";

fn insertWithCte(comptime tokens: []const Token) bool {
    return tokens[0].is("INSERT") and tokens[3].isSymbol("(") and tokens[closing(tokens, 3) + 1].is("WITH");
}

pub fn sqliteOne(comptime S: type) ?[:0]const u8 {
    comptime {
        if (S.kind != .write or !isRowList(S.Args)) return null;
        const fields = @typeInfo(S.Args.Row).@"struct";
        if (fields.field_names.len + @intFromBool(S.sqlite_uses_now) > max_parameters) return null;
        const sql = stamped(.sqlite, sqliteColumns(S.made_from));
        @setEvalBranchQuota(500 * sql.len + 100_000);
        const tokens = tokenize(sql);
        const from = for (tokens, 0..) |tok, i| {
            if (tok.is("FROM") and std.mem.eql(u8, tokens[i + 1].text, "@rows")) break i;
        } else return null;
        const alias = tokens[from + 5];
        const next = from + 6;
        const insert = tokens[0].is("INSERT");
        const values = insert and next == tokens.len;
        if (insertWithCte(tokens)) {
            var row: []const u8 = "";
            for (fields.field_names, fields.field_types, 1..) |name, Field, index| {
                const value = std.fmt.comptimePrint("?{d}", .{index});
                row = row ++ (if (index == 1) "" else ",") ++ sqliteRowColumn(rowKind(name, Field), value, true) ++ " AS " ++ name;
            }
            return renderStatement(sql[0..tokens[from + 1].start] ++ "(SELECT " ++ row ++ ")" ++ sql[endOf(tokens[from + 4])..], S.Args.Row);
        }
        if (insert and !values) {
            if (next + 4 >= tokens.len or !tokens[next].is("JOIN") or !tokens[next + 3].is("ON")) return null;
            for (tokens[next + 4 ..]) |token| if (token.is("JOIN") or token.is("WHERE") or token.is("GROUP") or token.is("LIMIT")) return null;
        }
        if (!insert and (next == tokens.len or !tokens[next].is("WHERE"))) return null;
        const select = if (insert) closing(tokens, 3) + 1 else 0;
        var text: []const u8 = "";
        var start: usize = 0;
        var used: [fields.field_names.len]bool = @splat(false);
        var i: usize = 0;
        while (i < tokens.len) : (i += 1) {
            const token = tokens[i];
            if (values and i == select) {
                text = sql[0..token.start] ++ "VALUES(";
                start = endOf(token);
            } else if (i == from) {
                text = text ++ sql[start..token.start];
                if (insert and !values) {
                    text = text ++ "FROM " ++ sql[tokens[next + 1].start..tokens[next + 3].start] ++ "WHERE";
                    i = next + 3;
                } else {
                    if (values) text = text ++ ")";
                    i = next - 1;
                }
                start = endOf(tokens[i]);
            } else if (i + 2 < tokens.len and token.is(alias.text) and tokens[i + 1].isSymbol(".")) {
                const column = tokens[i + 2];
                const index = std.meta.fieldIndex(S.Args.Row, column.text) orelse return null;
                used[index] = true;
                text = text ++ sql[start..token.start] ++ std.fmt.comptimePrint("?{d}", .{index + 1});
                start = endOf(column);
                i += 2;
            }
        }
        for (used) |bound| if (!bound) return null;
        return renderStatement(text ++ sql[start..], S.Args.Row);
    }
}

pub fn sqlitePlanSource(comptime S: type) [:0]const u8 {
    if (S.kind != .write or !isRowList(S.Args)) return S.sql;
    const tokens = tokenize(S.sql);
    if (!tokens[0].is("INSERT")) return S.sql;
    // SQLite: EXPLAIN lists child scans behind FkIfZero for INSERT ... SELECT even when no foreign key needs repair.
    return S.sql[tokens[closing(tokens, 3) + 1].start..];
}

pub fn loopError(comptime S: type) ?[]const u8 {
    comptime {
        if (S.simple or S.loop_debt) return null;
        @setEvalBranchQuota(5000 * S.text.len + 1_000_000);
        const reason = switch (parse(S.text)) {
            .refused => |message| message,
            .accepted => |parsed| parsed.loop.reason() orelse "a range join with a non-integer key argument",
        };
        return "rsql: a statement on the per-call loop reads or writes one table by key or by one index range, and this one has " ++ reason ++
            "; reshape it, or mark it .loop_debt while the loop still needs it: " ++ (if (S.text.len > 160) S.text[0..160] ++ "..." else S.text);
    }
}

pub const Touch = struct {
    table: []const u8,
    owner: schema.Owner,
    write: bool,
    key: bool = false,
    seeds: [max_parameters + 1]bool = @splat(false),

    pub fn pinned(touch: Touch) bool {
        if (touch.key) return true;
        for (touch.seeds) |seed| if (seed) return true;
        return false;
    }
};

pub fn footprint(comptime S: type) []const Touch {
    comptime {
        @setEvalBranchQuota(5000 * S.text.len + 1_000_000);
        const parsed = switch (parse(S.text)) {
            .refused => |message| @compileError(message),
            .accepted => |accepted_parse| accepted_parse,
        };
        const refs = tableRefs(parsed.queries);
        var touches: [refs.len]Touch = undefined;
        const target = if (S.kind == .write) targetOf(S.text) else "";
        for (refs, &touches) |ref, *touch| {
            const table = parsed.queries[ref.query].sources[ref.source].table;
            touch.* = .{ .table = table, .owner = schema.ownerOf(table), .write = false };
        }
        for (0..max_parameters + 1) |seed| {
            if (seed != 0 and parsed.uses[seed - 1] == 0) continue;
            const tied = ownerTies(parsed.queries, refs, if (seed == 0) null else seed);
            for (&touches, tied.pinned, tied.keyed) |*touch, pinned, keyed| {
                touch.seeds[seed] = touch.seeds[seed] or pinned;
                touch.key = touch.key or keyed;
            }
        }
        var result: []const Touch = &touches;
        if (S.kind == .write) {
            var written: Touch = .{ .table = target, .owner = schema.ownerOf(target), .write = true };
            written.key = writesByKey(parsed);
            const named = distinct(parsed.sessions);
            if (named.len == 1) written.seeds[named[0]] = true;
            result = .{written} ++ result;
        }
        const final = result[0..result.len].*;
        return &final;
    }
}

pub fn cohortError(comptime S: type, comptime written: []const []const u8) ?[]const u8 {
    comptime {
        const touches = footprint(S);
        const shown = if (S.text.len > 160) S.text[0..160] ++ "..." else S.text;
        if (S.kind == .write) {
            const lead = "rsql: a cohort member writes only its own Session's rows of the tables it names in writes, and this statement ";
            const touch = touches[0];
            switch (touch.owner) {
                .interned => {
                    if (!std.mem.startsWith(u8, S.text, "INSERT ")) return lead ++ "changes " ++ touch.table ++ ", whose rows every Session shares: " ++ shown;
                    return sharedReadError(touches[1..], written, shown);
                },
                .store, .config => return lead ++ "writes " ++ touch.table ++ ", which no Session owns: " ++ shown,
                .parent => return lead ++ "writes " ++ touch.table ++ ", whose rows a parent row owns: " ++ shown,
                .sessions => if (schema.owningColumn(touch.table) == null) return lead ++ "writes " ++ touch.table ++ ", whose rows name Sessions but no one Session owns: " ++ shown,
            }
            if (!inTables(written, touch.table)) return lead ++ "writes " ++ touch.table ++ ", which writes does not name: " ++ shown;
            if (touch.key) return sharedReadError(touches[1..], written, shown);
            if (!touch.pinned()) return lead ++ "names two Sessions: " ++ shown;
            const own = for (touch.seeds, 0..) |seed, k| (if (seed) break k) else unreachable;
            for (touches[1..]) |read| {
                if (!inTables(written, read.table) or read.seeds[0] or read.seeds[own]) continue;
                return lead ++ "reads " ++ read.table ++ " beyond its own Session's rows: " ++ shown;
            }
            return null;
        }
        return sharedReadError(touches, written, shown);
    }
}

fn sharedReadError(comptime touches: []const Touch, comptime written: []const []const u8, comptime shown: []const u8) ?[]const u8 {
    const lead = "rsql: another cohort member may write this table, so a member reads only its own Session's rows of it, and this statement ";
    var shared: [max_parameters + 1]bool = @splat(true);
    shared[0] = false;
    for (touches) |touch| {
        if (!inTables(written, touch.table) or touch.key) continue;
        for (&shared, touch.seeds) |*each, seed| each.* = each.* and seed;
        for (shared) |each| (if (each) break) else return lead ++ "reads " ++ touch.table ++ " without tying it to one Session parameter: " ++ shown;
    }
    return null;
}

fn inTables(comptime tables: []const []const u8, comptime table: []const u8) bool {
    for (tables) |named| if (std.mem.eql(u8, named, table)) return true;
    return false;
}

const Ties = struct { pinned: []const bool, keyed: []const bool };

fn ownerTies(comptime queries: []const Query, comptime refs: []const Ref, comptime seed: ?usize) Ties {
    comptime {
        var pinned: [refs.len]bool = @splat(false);
        var keyed: [refs.len]bool = @splat(false);
        var changed = true;
        while (changed) {
            changed = false;
            for (refs, &pinned, &keyed) |ref, *pin, *key| {
                if (pin.* and key.*) continue;
                const found = ownerTie(queries, refs, &pinned, &keyed, ref, seed);
                if (found.pinned and !pin.*) {
                    pin.* = true;
                    changed = true;
                }
                if (found.keyed and !key.*) {
                    key.* = true;
                    changed = true;
                }
            }
        }
        const p = pinned;
        const k = keyed;
        return .{ .pinned = &p, .keyed = &k };
    }
}

const Tie = struct { pinned: bool = false, keyed: bool = false };

fn ownerTie(comptime queries: []const Query, comptime refs: []const Ref, comptime pinned: []const bool, comptime keyed: []const bool, comptime ref: Ref, comptime seed: ?usize) Tie {
    const query = queries[ref.query];
    var tie: Tie = .{};
    for (query.sources, 0..) |source, s| if (source.on) |on| if (source.join != .left or s == ref.source) {
        for (conjuncts(on)) |term| tie = merged(tie, ownerEquates(queries, refs, pinned, keyed, ref, term, seed));
    };
    if (query.where) |where| for (conjuncts(where)) |term| {
        tie = merged(tie, ownerEquates(queries, refs, pinned, keyed, ref, term, seed));
    };
    const table = query.sources[ref.source].table;
    if (schema.ownerOf(table) == .parent) tie = merged(tie, parentTie(queries, refs, pinned, keyed, ref));
    return tie;
}

fn merged(a: Tie, b: Tie) Tie {
    return .{ .pinned = a.pinned or b.pinned, .keyed = a.keyed or b.keyed };
}

fn ownerEquates(comptime queries: []const Query, comptime refs: []const Ref, comptime pinned: []const bool, comptime keyed: []const bool, comptime ref: Ref, comptime term: Expr, comptime seed: ?usize) Tie {
    if (term != .equality) return .{};
    const owning = schema.ownerColumns(queries[ref.query].sources[ref.source].table);
    const sides = term.equality.*;
    var tie: Tie = .{};
    for (sides, 0..) |side, which| {
        if (side != .column or !schema.named(owning, side.column.name)) continue;
        const named = resolve(queries, ref.query, side.column) orelse continue;
        if (named.query != ref.query or named.source != ref.source) continue;
        switch (sides[1 - which]) {
            .session => if (seed == null) {
                tie.pinned = true;
            },
            .parameter => |k| if (seed == k) {
                tie.pinned = true;
            },
            .column => |other| {
                const partner = resolve(queries, ref.query, other) orelse continue;
                if (partner.query == ref.query and partner.source == ref.source) continue;
                const source = queries[partner.query].sources[partner.source];
                if (std.mem.eql(u8, source.table, "@keys") or source.rows_query != null) {
                    if (std.mem.eql(u8, other.name, "session")) tie.keyed = true;
                    continue;
                }
                if (source.defined) continue;
                if (!schema.named(schema.ownerColumns(source.table), other.name)) continue;
                const at = refIndex(refs, partner);
                tie.pinned = tie.pinned or pinned[at];
                tie.keyed = tie.keyed or keyed[at];
            },
            else => {},
        }
    }
    return tie;
}

fn parentTie(comptime queries: []const Query, comptime refs: []const Ref, comptime pinned: []const bool, comptime keyed: []const bool, comptime ref: Ref) Tie {
    const query = queries[ref.query];
    const table = query.sources[ref.source].table;
    var tie: Tie = .{};
    for (schema.referencesOf(table)) |key| {
        if (schema.ownerOf(key.references) != .sessions and schema.ownerOf(key.references) != .parent) continue;
        for (refs, 0..) |partner, at| {
            if (partner.query != ref.query and !visible(queries, ref.query, partner.query)) continue;
            if (queries[partner.query].sources[partner.source].table.len == 0 or !std.mem.eql(u8, queries[partner.query].sources[partner.source].table, key.references)) continue;
            if (!pinned[at] and !keyed[at]) continue;
            const all = for (key.columns, key.referenced) |column, referenced| {
                if (!joinsOn(queries, ref, column, partner, referenced)) break false;
            } else true;
            if (!all) continue;
            tie.pinned = tie.pinned or pinned[at];
            tie.keyed = tie.keyed or keyed[at];
        }
    }
    return tie;
}

fn visible(comptime queries: []const Query, comptime from: usize, comptime to: usize) bool {
    var at: ?usize = from;
    while (at) |index| {
        if (index == to) return true;
        at = if (queries[index].parent) |parent| queryAt(queries, parent) else null;
    }
    return false;
}

fn joinsOn(comptime queries: []const Query, comptime ref: Ref, comptime column: []const u8, comptime partner: Ref, comptime referenced: []const u8) bool {
    const query = queries[ref.query];
    var terms: []const Expr = &.{};
    for (query.sources, 0..) |source, s| if (source.on) |on| if (source.join != .left or s == ref.source) {
        terms = terms ++ conjuncts(on);
    };
    if (query.where) |where| terms = terms ++ conjuncts(where);
    for (terms) |term| {
        if (term != .equality) continue;
        const sides = term.equality.*;
        if (sides[0] != .column or sides[1] != .column) continue;
        for (0..2) |which| {
            const mine = sides[which].column;
            const theirs = sides[1 - which].column;
            if (!std.mem.eql(u8, mine.name, column) or !std.mem.eql(u8, theirs.name, referenced)) continue;
            const a = resolve(queries, ref.query, mine) orelse continue;
            const b = resolve(queries, ref.query, theirs) orelse continue;
            if (a.query == ref.query and a.source == ref.source and b.query == partner.query and b.source == partner.source) return true;
        }
    }
    return false;
}

pub fn targetOf(comptime sql: []const u8) []const u8 {
    comptime {
        const rest = for ([_][]const u8{ "INSERT INTO ", "UPDATE ", "DELETE FROM " }) |lead| {
            if (std.mem.startsWith(u8, sql, lead)) break sql[lead.len..];
        } else return "";
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
        return rest[0..end];
    }
}

test "a write names the table it writes" {
    try std.testing.expectEqualStrings("session_inbox", comptime targetOf("INSERT INTO session_inbox(position) VALUES(?1)"));
    try std.testing.expectEqualStrings("session_inbox", comptime targetOf("UPDATE session_inbox SET position=1 WHERE target_ref=?1"));
    try std.testing.expectEqualStrings("session", comptime targetOf("UPDATE session SET head=?1"));
    try std.testing.expectEqualStrings("admission", comptime targetOf("DELETE FROM admission WHERE admission_id=?1"));
    try std.testing.expectEqualStrings("", comptime targetOf("SELECT 1"));
}

fn sqliteColumns(comptime spec: WriteSpec) []const u8 {
    @setEvalBranchQuota(100_000);
    if (!isRowList(spec.Args)) return spec.sql;
    const tokens = tokenize(spec.sql);
    const skips = switch (insertSkips(.sqlite, tokens)) {
        .refused => |message| @compileError(message ++ ": " ++ spec.sql),
        .skips => |found| found,
    };
    var text: []const u8 = "";
    var start: usize = 0;
    for (skips) |skip| {
        text = text ++ spec.sql[start..tokens[skip[0]].start];
        start = endOf(tokens[skip[1] - 1]);
    }
    return text ++ spec.sql[start..];
}

fn stamped(comptime dialect: Dialect, comptime sql: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100 * sql.len + 10_000);
        if (stampError(sql)) |message| @compileError(message ++ ": " ++ sql);
        const tokens = tokenize(sql);
        const target = if (tokens[0].is("UPDATE")) tokens[1].text else if (tokens[0].is("INSERT")) tokens[2].text else return sql;
        if (schema.lacks(dialect, target, "updated_at")) return sql;
        if (tokens[0].is("UPDATE")) {
            const set = setAt(tokens) orelse return sql;
            return spliced(sql, &.{.{ .at = endOf(tokens[set]), .text = " updated_at=@now," }});
        }
        if (!tokens[0].is("INSERT")) return sql;
        const columns_end = closing(tokens, 3);
        var splices: []const Splice = &.{.{ .at = endOf(tokens[columns_end - 1]), .text = ",created_at,updated_at" }};
        if (tokens[columns_end + 1].is("VALUES")) {
            splices = splices ++ .{Splice{ .at = endOf(tokens[closing(tokens, columns_end + 2) - 1]), .text = ",@now,@now" }};
            return spliced(sql, splices);
        }
        var depth: usize = 0;
        var in_results = false;
        for (tokens[columns_end + 1 ..], columns_end + 1..) |token, at| {
            if (token.isSymbol("(")) depth += 1;
            if (token.isSymbol(")")) depth -= 1;
            if (depth != 0) continue;
            if (token.is("SELECT")) {
                in_results = true;
            } else if (in_results and for (result_list_ends) |word| (if (token.is(word)) break true) else false) {
                splices = splices ++ .{Splice{ .at = endOf(tokens[at - 1]), .text = ",@now,@now" }};
                in_results = false;
            }
        }
        if (in_results) splices = splices ++ .{Splice{ .at = endOf(tokens[tokens.len - 1]), .text = ",@now,@now" }};
        return spliced(sql, splices);
    }
}

fn writtenColumns(comptime sql: []const u8) []const Token {
    comptime {
        @setEvalBranchQuota(100 * sql.len + 10_000);
        const tokens = tokenize(sql);
        if (tokens[0].is("INSERT")) return tokens[4..closing(tokens, 3)];
        if (!tokens[0].is("UPDATE")) return &.{};
        const set = setAt(tokens) orelse return &.{};
        var written: []const Token = &.{};
        var depth: usize = 0;
        for (tokens[set + 1 ..], set + 1..) |token, at| {
            if (token.isSymbol("(")) depth += 1;
            if (token.isSymbol(")")) depth -= 1;
            if (depth != 0) continue;
            if (token.is("WHERE")) break;
            if (tokens[at - 1].is("SET") or tokens[at - 1].isSymbol(",")) written = written ++ .{token};
        }
        return written;
    }
}

pub fn writesColumn(comptime sql: []const u8, comptime column: []const u8) bool {
    comptime {
        for (writtenColumns(sql)) |token| if (token.is(column)) return true;
        return false;
    }
}

pub const Input = struct { table: []const u8, columns: ?[]const []const u8 = null };

pub fn writesInput(comptime sql: []const u8, comptime inputs: []const Input) bool {
    comptime {
        const target = targetOf(sql);
        if (target.len == 0 or std.mem.startsWith(u8, sql, "DELETE")) return true;
        for (inputs) |input| if (std.mem.eql(u8, input.table, target)) {
            const columns = input.columns orelse return true;
            for (columns) |column| if (writesColumn(sql, column)) return true;
            return false;
        };
        return false;
    }
}

test "a write names the columns it writes" {
    try std.testing.expect(comptime writesColumn("UPDATE turn SET outcome_code=?2,outcome_at=@now WHERE turn_id=?1", "outcome_code"));
    try std.testing.expect(!comptime writesColumn("UPDATE turn SET input_cutoff=?2 WHERE turn_id=?1 AND outcome_code IS NULL", "outcome_code"));
    try std.testing.expect(!comptime writesColumn("UPDATE turn SET input_cutoff=(SELECT outcome_code FROM turn) WHERE turn_id=?1", "outcome_code"));
    try std.testing.expect(comptime writesColumn("INSERT INTO turn(turn_id,outcome_code) VALUES(?1,NULL)", "outcome_code"));
    try std.testing.expect(!comptime writesColumn("DELETE FROM turn WHERE outcome_code IS NULL", "outcome_code"));
}

fn stampError(comptime sql: []const u8) ?[]const u8 {
    comptime {
        for (writtenColumns(sql)) |token| for (statement_inputs.stamp_columns) |name| {
            if (token.is(name)) return "rsql: rsql writes " ++ name ++ " itself; drop it from the statement";
        };
        return null;
    }
}

fn marksNow(comptime sql: []const u8) bool {
    comptime {
        @setEvalBranchQuota(100 * sql.len + 10_000);
        for (tokenize(sql)) |token| if (token.kind == .marker and std.mem.eql(u8, token.text, "@now")) return true;
        return false;
    }
}

fn endOf(comptime token: Token) usize {
    return token.start + token.text.len;
}

fn setAt(comptime tokens: []const Token) ?usize {
    for (tokens, 0..) |token, at| if (token.is("SET")) return at;
    return null;
}

const result_list_ends = [_][]const u8{ "FROM", "WHERE", "GROUP", "ORDER", "LIMIT", "UNION", "EXCEPT", "INTERSECT" };

const Splice = struct { at: usize, text: []const u8 };

fn spliced(comptime sql: []const u8, comptime splices: []const Splice) []const u8 {
    var text: []const u8 = "";
    var from: usize = 0;
    for (splices) |splice| {
        text = text ++ sql[from..splice.at] ++ splice.text;
        from = splice.at;
    }
    return text ++ sql[from..];
}

fn closing(comptime tokens: []const Token, comptime open: usize) usize {
    var depth: usize = 0;
    for (tokens[open..], open..) |token, at| {
        if (token.isSymbol("(")) depth += 1;
        if (token.isSymbol(")")) {
            depth -= 1;
            if (depth == 0) return at;
        }
    }
    @compileError("rsql: unclosed ( in a write");
}

const statement_table = @import("rsql_table.zig");

pub const Shape = enum { select, select_one, insert_row, insert_select_one, insert_select_many, update, delete };

pub const Facts = struct {
    uses_now: bool,
    shape: Shape,
    single_row: bool = false,
    bound: []const BoundColumn = &.{},
    simple: bool = false,
};

pub const TableVariant = struct { signature: []const u8, sqlite: [:0]const u8 };

pub const TableEntry = struct {
    variants: []const TableVariant,
    mysql: Template,
    facts: Facts,
    key: Key,
};

pub const FixtureEntry = struct { template: Template, key: Key };

pub const schema = struct {
    const Table = statement_inputs.Table;
    pub const Column = statement_inputs.Column;
    pub const Index = statement_inputs.Index;
    pub const tables = statement_inputs.tables;
    pub const indexes = statement_inputs.indexes;
    pub const mysqlCanForceIndex = statement_inputs.mysqlCanForceIndex;
    pub const sqliteHasIndex = statement_inputs.sqliteHasIndex;

    pub const Owner = enum { sessions, parent, interned, config, store };

    pub const session_references = blk: {
        @setEvalBranchQuota(200_000);
        var found: [tables.len][]const []const u8 = @splat(&.{});
        found[tableAt("session")] = &.{"session_ref"};
        var changed = true;
        while (changed) {
            changed = false;
            for (tables, &found) |table, *columns| for (table.foreign_keys ++ table.owned_through) |key| {
                const target = found[tableAt(key.references)];
                for (key.columns, key.referenced) |column, referenced| {
                    if (!named(target, referenced) or named(columns.*, column)) continue;
                    columns.* = columns.* ++ .{column};
                    changed = true;
                }
            };
        }
        const result = found;
        break :blk result;
    };

    pub const owners = blk: {
        @setEvalBranchQuota(200_000);
        var result: [tables.len]?Owner = @splat(null);
        for (tables, &result, session_references) |table, *owner, references_| {
            if (table.class != .sessions) {
                if (references_.len != 0) @compileError("schema: " ++ table.name ++ " names a Session, so it is class .sessions");
                owner.* = @field(Owner, @tagName(table.class));
            } else if (references_.len != 0) owner.* = .sessions;
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (tables, &result) |table, *owner| if (owner.* == null) for (table.foreign_keys ++ table.owned_through) |key| {
                const parent = result[tableAt(key.references)] orelse continue;
                if (parent != .sessions and parent != .parent) continue;
                owner.* = .parent;
                changed = true;
                break;
            };
        }
        var owned: [tables.len]Owner = undefined;
        for (tables, result, &owned) |table, owner, *each| each.* = owner orelse
            @compileError("schema: no reference from " ++ table.name ++ " reaches a Session; declare its class");
        const final = owned;
        break :blk final;
    };

    fn tableAt(comptime name: []const u8) usize {
        for (tables, 0..) |table, at| if (std.mem.eql(u8, table.name, name)) return at;
        @compileError("schema: no table named " ++ name);
    }

    pub fn named(comptime columns: []const []const u8, comptime column: []const u8) bool {
        for (columns) |each| if (std.mem.eql(u8, each, column)) return true;
        return false;
    }

    fn renderOwners() []const u8 {
        comptime {
            @setEvalBranchQuota(200_000);
            var text: []const u8 = "";
            for (tables, owners, session_references) |table, owner, columns| {
                text = text ++ table.name ++ " " ++ @tagName(owner);
                const owning = owningColumn(table.name);
                if (owning) |column| text = text ++ " " ++ column;
                for (columns) |column| if (owning == null or !std.mem.eql(u8, column, owning.?)) {
                    text = text ++ " " ++ column;
                };
                text = text ++ "\n";
            }
            return text;
        }
    }

    pub fn ownerOf(comptime table: []const u8) Owner {
        return comptime owners[tableAt(table)];
    }

    pub fn owningColumn(comptime table: []const u8) ?[]const u8 {
        comptime {
            const column = tables[tableAt(table)].owner orelse "session_ref";
            if (!named(session_references[tableAt(table)], column)) {
                if (tables[tableAt(table)].owner != null) @compileError("schema: " ++ table ++ "'s owner " ++ column ++ " must reference a Session");
                return null;
            }
            return column;
        }
    }

    pub fn ownerColumns(comptime table: []const u8) []const []const u8 {
        comptime {
            const owning = owningColumn(table) orelse return &.{};
            if (std.mem.eql(u8, owning, "session_ref") or !named(session_references[tableAt(table)], "session_ref")) return &.{owning};
            return &.{ owning, "session_ref" };
        }
    }

    pub fn referencesOf(comptime table: []const u8) []const statement_inputs.ForeignKey {
        return comptime tables[tableAt(table)].foreign_keys ++ tables[tableAt(table)].owned_through;
    }

    pub fn carriesSessions(comptime table: []const u8) bool {
        return comptime named(session_references[tableAt(table)], "session_ref");
    }

    pub fn lacks(comptime dialect: Dialect, comptime table: []const u8, comptime column: []const u8) bool {
        comptime {
            @setEvalBranchQuota(10_000);
            for (tables) |candidate| if (std.mem.eql(u8, candidate.name, table)) {
                for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return !each.engines.on(dialect);
            };
            return false;
        }
    }

    pub fn hasColumn(comptime table: []const u8, comptime column: []const u8) bool {
        comptime {
            @setEvalBranchQuota(10_000);
            for (tables) |candidate| {
                if (!std.mem.eql(u8, candidate.name, table)) continue;
                for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return true;
                return false;
            }
            @compileError("schema: no table named " ++ table);
        }
    }

    pub fn isNullable(comptime table: []const u8, comptime column: []const u8) bool {
        comptime {
            for (tables) |candidate| {
                if (!std.mem.eql(u8, candidate.name, table)) continue;
                for (candidate.columns) |each| if (std.mem.eql(u8, each.name, column)) return each.nullable;
                @compileError("schema: no column " ++ column ++ " in " ++ table);
            }
            @compileError("schema: no table named " ++ table);
        }
    }

    pub fn keys(comptime table: []const u8) []const []const []const u8 {
        comptime {
            for (tables) |candidate| {
                if (!std.mem.eql(u8, candidate.name, table)) continue;
                var found: []const []const []const u8 = &.{candidate.primary_key};
                found = found ++ candidate.uniques;
                for (indexes) |index| {
                    if (index.unique and index.where == null and std.mem.eql(u8, index.table, table)) found = found ++ .{index.columns};
                }
                return found;
            }
            @compileError("schema: no table named " ++ table);
        }
    }

    pub const objects_quota = 120_000 * (tables.len + indexes.len);

    pub fn hasIndex(comptime name: []const u8) bool {
        comptime {
            for (indexes) |index| if (std.mem.eql(u8, index.name, name)) return true;
            return false;
        }
    }

    pub fn partialIndex(comptime name: []const u8) ?Index {
        comptime {
            for (indexes) |index| if (std.mem.eql(u8, index.name, name)) return if (index.where == null) null else index;
            return null;
        }
    }

    pub fn columnNullable(comptime table: []const u8, comptime column: []const u8) bool {
        comptime {
            for (tables) |candidate| {
                if (!std.mem.eql(u8, candidate.name, table)) continue;
                for (candidate.columns) |found| if (std.mem.eql(u8, found.name, column)) return found.nullable;
            }
            @compileError("schema: no column " ++ table ++ "." ++ column);
        }
    }

    pub const MysqlIndexForm = enum {
        filtered,
        plain_unique,
    };

    pub fn mysqlIndexForm(comptime index: Index) ?MysqlIndexForm {
        const where = index.where orelse return null;
        if (!index.unique) return .filtered;
        for (index.columns) |column| if (std.mem.eql(u8, where, column ++ " IS NOT NULL")) return .plain_unique;
        @compileError("schema: MySQL keeps no partial unique index, so " ++ index.name ++ " may only skip rows whose key column IS NULL; state any other rule as a relation check");
    }

    pub fn contains(comptime choices: []const []const u8, comptime name: []const u8) bool {
        for (choices) |each| if (std.mem.eql(u8, each, name)) return true;
        return false;
    }

    pub fn checkIdentifier(comptime name: []const u8) void {
        if (identifierError(name, reserved_names_checked)) |message| @compileError(message);
    }
};

pub const Key = struct { checker: []const u8, tables: []const TableKey };
pub const TableKey = struct { name: []const u8, digest: u64 };

const Hit = struct { sqlite: [:0]const u8, mysql: Template, facts: Facts };

fn checkerKey() []const u8 {
    return comptime checkerKeyFor(statement_inputs.max_served, &statement_inputs.stamp_columns);
}

fn checkerKeyFor(comptime slots: usize, comptime stamps: []const []const u8) []const u8 {
    return @import("build_options").rsql_checker ++ std.fmt.comptimePrint("{x}", .{valueDigest(.{
        .slots = slots,
        .stamps = stamps,
        .connection_bytes = connection.max_name_bytes,
        .provider_bytes = statement_inputs.max_provider_bytes,
        .forced_uniques = statement_inputs.mysql_forced_uniques,
    })});
}

fn keyHolds(comptime key: Key) bool {
    comptime {
        if (!std.mem.eql(u8, key.checker, checkerKey())) return false;
        for (key.tables) |table| if (tableDigest(table.name) != table.digest) return false;
        return true;
    }
}

fn keyOf(comptime texts: []const []const u8, comptime rendered: []const []const u8) Key {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var tables: []const TableKey = &.{};
        const tokens = tokenize(texts[0]);
        var with = false;
        var index_owners: []const []const u8 = &.{};
        for (tokens, 0..) |token, at| {
            if (token.is("WITH")) with = true;
            if (token.kind != .marker) continue;
            if (isMysqlKeyHint(token.text[1..])) continue;
            const hint = isIndexHint(token.text[1..]);
            if (!hint and !std.mem.eql(u8, token.text, "@in_index")) continue;
            const end = closingToken(tokens, at + 1, tokens.len).?;
            const arguments = argumentRanges(tokens, at + 1, end);
            const name = tokens[arguments[if (hint) 0 else 1][0]].text;
            if (hint) tables = tables ++ .{TableKey{ .name = index_key_prefix ++ name, .digest = indexDigest(name) }};
            for (schema.indexes) |index| if (std.mem.eql(u8, index.name, name)) {
                index_owners = index_owners ++ .{index.table};
                break;
            };
        }
        if (with) tables = tables ++ .{TableKey{ .name = table_names_key, .digest = table_names_digest }};
        for (schema.tables, table_digests) |table, digest| {
            const named = for (texts) |text| {
                if (namesWord(text, table.name)) break true;
            } else for (rendered) |text| {
                if (namesWord(text, table.name)) break true;
            } else schema.contains(index_owners, table.name);
            if (named) tables = tables ++ .{TableKey{ .name = table.name, .digest = digest }};
        }
        return .{ .checker = checkerKey(), .tables = tables };
    }
}

fn namesWord(comptime text: []const u8, comptime word: []const u8) bool {
    comptime {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, word)) |found| : (at = found + 1) {
            const before = found == 0 or (text[found - 1] != '@' and !isWordByte(text[found - 1]));
            const after = found + word.len == text.len or !isWordByte(text[found + word.len]);
            if (before and after) return true;
        }
        return false;
    }
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

const index_key_prefix = "@index/";
const table_names_key = "@tables";
const table_names_digest = blk: {
    @setEvalBranchQuota(100_000);
    var hash = std.hash.Wyhash.init(0);
    for (schema.tables) |table| digestValue(&hash, table.name);
    break :blk hash.final();
};

fn indexDigest(comptime name: []const u8) u64 {
    if (!schema.sqliteHasIndex(name)) return 2;
    return @intFromBool(schema.mysqlCanForceIndex(name));
}

pub fn tableDigest(comptime name: []const u8) ?u64 {
    comptime {
        @setEvalBranchQuota(100_000);
        if (std.mem.startsWith(u8, name, index_key_prefix)) return indexDigest(name[index_key_prefix.len..]);
        if (std.mem.eql(u8, name, table_names_key)) return table_names_digest;
        for (schema.tables, table_digests) |table, digest| if (std.mem.eql(u8, table.name, name)) return digest;
        return null;
    }
}

const table_digests = blk: {
    @setEvalBranchQuota(20_000_000);
    var digests: [schema.tables.len]u64 = undefined;
    for (schema.tables, &digests) |table, *digest| {
        digest.* = digestTable(table, &schema.indexes);
    }
    break :blk digests;
};

fn digestTable(comptime table: statement_inputs.Table, comptime indexes: []const schema.Index) u64 {
    comptime {
        @setEvalBranchQuota(20_000_000);
        var hash = std.hash.Wyhash.init(0);
        digestValue(&hash, table);
        for (table.columns) |column| {
            digestValue(&hash, column.engines.on(.sqlite));
            digestValue(&hash, column.engines.on(.mysql));
        }
        for (indexes) |index| if (std.mem.eql(u8, index.table, table.name)) {
            digestValue(&hash, index);
        };
        return hash.final();
    }
}

fn valueDigest(comptime value: anytype) u64 {
    comptime {
        @setEvalBranchQuota(2_000_000);
        var hash = std.hash.Wyhash.init(0);
        digestValue(&hash, value);
        return hash.final();
    }
}

fn digestValue(comptime hash: *std.hash.Wyhash, comptime value: anytype) void {
    comptime {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .@"struct" => |info| for (info.field_names) |field| {
                hash.update(field);
                hash.update("=");
                digestValue(hash, @field(value, field));
                hash.update(";");
            },
            .@"union" => switch (value) {
                inline else => |payload, tag| {
                    hash.update(@tagName(tag));
                    hash.update("=");
                    digestValue(hash, payload);
                },
            },
            .@"enum" => hash.update(@tagName(value)),
            .optional => if (value) |child| {
                hash.update("?");
                digestValue(hash, child);
            } else hash.update("null"),
            .pointer => |info| switch (info.size) {
                .one => digestValue(hash, value.*),
                .slice => {
                    digestValue(hash, value.len);
                    if (info.child == u8) hash.update(value) else for (value) |item| digestValue(hash, item);
                },
                else => @compileError("tableDigest cannot encode " ++ @typeName(T)),
            },
            .array => for (value) |item| digestValue(hash, item),
            .int, .comptime_int => {
                const wide: i128 = value;
                hash.update(std.mem.asBytes(&wide));
            },
            .bool => hash.update(if (value) "1" else "0"),
            .void => {},
            else => @compileError("tableDigest cannot encode " ++ @typeName(T)),
        }
    }
}

pub fn collecting() bool {
    return @import("build_options").rsql_collect;
}

fn tableHit(comptime table: type, comptime kind: StatementKind, comptime sql: []const u8, comptime Args: type, comptime Row: type, comptime compound: bool) ?Hit {
    comptime {
        if (collecting() or !@hasDecl(table.entries, sql)) return null;
        const entry: TableEntry = @field(table.entries, sql);
        if (!keyHolds(entry.key)) return null;
        const wanted = signature(kind, Args, Row, compound);
        for (entry.variants) |variant| {
            if (std.mem.eql(u8, variant.signature, wanted)) return .{ .sqlite = variant.sqlite, .mysql = entry.mysql, .facts = entry.facts };
        }
        return null;
    }
}

pub fn generatedSchema() ?type {
    return generatedSchemaFrom(statement_table);
}

fn generatedSchemaFrom(comptime table: type) ?type {
    if (collecting() or !@hasDecl(table, "schema") or !std.mem.eql(u8, table.schema.key, schemaKey())) return null;
    return table.schema;
}

fn schemaKey() []const u8 {
    return @import("build_options").rsql_schema;
}

pub fn collectSchema(comptime name: []const u8, comptime payload: []const u8) void {
    if (!collecting()) return;
    comptime {
        const record = "schema\x1f" ++ name ++ "\x1f" ++ payload ++ "\x1f" ++ schemaKey() ++ "\x1c";
        const bytes: [record.len]u8 = record[0..record.len].*;
        @export(&bytes, .{ .name = "rsqlstmt_schema_" ++ name });
    }
}

fn signature(comptime kind: StatementKind, comptime Args: type, comptime Row: type, comptime compound: bool) []const u8 {
    comptime {
        var text: []const u8 = (if (kind == .read) "r" else "w") ++ (if (compound) "1" else "0") ++ ":";
        for (@typeInfo(Args).@"struct".field_types) |Field| text = text ++ (if (Field == SessionHead) "H" else ".");
        if (rowMarker(Args)) |marker_spec| text = text ++ std.fmt.comptimePrint("{x}", .{std.hash.Wyhash.hash(0, marker_spec.mysql)});
        if (Row != void) {
            text = text ++ ":";
            const info = @typeInfo(Row).@"struct";
            for (info.field_names, info.field_types) |name, Field| text = text ++ (if (Field == SessionHead) "*H" else name) ++ ",";
        }
        return text;
    }
}

fn factsOf(comptime parsed: Parsed) Facts {
    const shape = shapeOf(parsed.statement);
    return .{
        .uses_now = parsed.uses_now,
        .shape = shape,
        .single_row = shape == .select_one,
        .bound = if (parsed.loop == .range) parsed.loop.range else boundOf(parsed.statement),
        .simple = parsed.loop != .complex,
    };
}

fn shapeOf(comptime statement: Statement) Shape {
    return switch (statement) {
        .select => |select| if (returnsOneRow(select)) .select_one else .select,
        .insert => |insert| switch (insert.values) {
            .row => .insert_row,
            .select => |select| if (returnsOneRow(select)) .insert_select_one else .insert_select_many,
        },
        .update => .update,
        .delete => .delete,
    };
}

fn shapeExpectError(comptime shape: Shape, comptime expect: Expect) ?[]const u8 {
    switch (shape) {
        .insert_row => return switch (expect) {
            .exact => |guard| if (guard.rows > 1) values_message else null,
            .at_most => null,
            .counted => values_message,
        },
        .insert_select_one, .insert_select_many => {
            const declares_one = switch (expect) {
                .exact => |guard| guard.rows == 1,
                .at_most => |rows| rows == 1,
                .counted => false,
            };
            if (shape == .insert_select_one) {
                if (!declares_one) return "rsql: an INSERT ... SELECT of at most one row declares .exact or .at_most 1";
            } else if (expect != .counted) return "rsql: an INSERT ... SELECT of more than one row declares .counted, so its caller states the count";
            return null;
        },
        else => return null,
    }
}

fn Exported(comptime record: []const u8) type {
    return struct {
        comptime {
            @setEvalBranchQuota(100 * record.len + 100_000);
            const bytes: [record.len]u8 = record[0..record.len].*;
            @export(&bytes, .{ .name = std.fmt.comptimePrint("rsqlstmt_{x}_{d}", .{ std.hash.Wyhash.hash(0, record), record.len }) });
        }
    };
}

fn collect(
    comptime kind: StatementKind,
    comptime sql: []const u8,
    comptime checked: []const u8,
    comptime sqlite: []const u8,
    comptime mysql: Template,
    comptime facts: Facts,
) void {
    comptime {
        @setEvalBranchQuota(100 * (sql.len + sqlite.len) + 1_000_000);
        _ = Exported(@tagName(kind) ++ "\x1f" ++ sql ++ "\x1f" ++ checked ++ "\x1f" ++ sqlite ++ "\x1f" ++ templateRecord(mysql) ++ "\x1f" ++
            (if (facts.uses_now) "1" else "0") ++ "\x1f" ++ @tagName(facts.shape) ++ "\x1f" ++ boundRecord(facts.bound) ++ "\x1f" ++
            (if (facts.simple) "1" else "0") ++ "\x1f" ++
            keyRecord(keyOf(&.{ sql, sqlite }, mysql.parts)) ++ "\x1c");
    }
}

fn keyRecord(comptime key: Key) []const u8 {
    comptime {
        var text: []const u8 = key.checker ++ "\x1e";
        for (key.tables) |table| text = text ++ std.fmt.comptimePrint("{s}:{d},", .{ table.name, table.digest });
        return text;
    }
}

pub fn fixtureTemplate(comptime text: []const u8) Template {
    return switch (comptime fixtureFrom(statement_table, text)) {
        .refused => |message| @compileError(message ++ ": " ++ text),
        .rendered => |template| template,
    };
}

pub fn sentTemplate(comptime text: []const u8) Template {
    return comptime servedFixture(statement_table, text) orelse mysqlTemplate(text);
}

fn servedFixture(comptime table: type, comptime text: []const u8) ?Template {
    comptime {
        if (collecting() or !@hasDecl(table.fixtures, text)) return null;
        const entry: FixtureEntry = @field(table.fixtures, text);
        return if (keyHolds(entry.key)) entry.template else null;
    }
}

fn fixtureFrom(comptime table: type, comptime text: []const u8) MysqlRendering {
    comptime {
        if (servedFixture(table, text)) |template| return .{ .rendered = template };
        const rendering = fixtureRendering(text);
        if (collecting() and rendering == .rendered) _ = Exported("fixture\x1f" ++ text ++ "\x1f" ++ templateRecord(rendering.rendered) ++ "\x1f" ++
            keyRecord(keyOf(&.{text}, rendering.rendered.parts)) ++ "\x1c");
        return rendering;
    }
}

pub fn fixtureRendering(comptime text: []const u8) MysqlRendering {
    comptime {
        if (fixtureTextError(text)) |message| return .{ .refused = message };
        if (fixtureError(text)) |message| return .{ .refused = "fixture: " ++ message };
        return switch (mysqlRendering(text)) {
            .refused => |message| .{ .refused = "fixture: MySQL rendering refuses it: " ++ message },
            .rendered => |template| .{ .rendered = template },
        };
    }
}

fn boundRecord(comptime bound: []const BoundColumn) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (bound, 0..) |one, i| text = text ++ (if (i == 0) "" else ",") ++ std.fmt.comptimePrint("{d}", .{one.arg}) ++ ":" ++ one.table ++ ":" ++ one.column;
        return text;
    }
}

fn templateRecord(comptime mysql: Template) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var parts: []const u8 = "";
        for (mysql.parts, 0..) |part, i| parts = parts ++ (if (i == 0) "" else "\x1e") ++ part;
        var slots: []const u8 = "";
        for (mysql.slots) |slot| slots = slots ++ switch (slot) {
            .exact => |n| std.fmt.comptimePrint("x{d},", .{n}),
            .argument => |n| std.fmt.comptimePrint("a{d},", .{n}),
            .now => "n,",
            .served => |position| std.fmt.comptimePrint("s{d},", .{position}),
            .admits => |position| std.fmt.comptimePrint("m{d},", .{position}),
            .catalog_providers => "p,",
        };
        return parts ++ "\x1f" ++ slots;
    }
}

pub const StatementKind = enum { read, write };

pub const BoundColumn = struct { arg: usize, table: []const u8, column: []const u8 };

fn boundOf(comptime statement: Statement) []const BoundColumn {
    comptime {
        var found: []const BoundColumn = &.{};
        switch (statement) {
            .insert => |insert| switch (insert.values) {
                .row => |row| for (insert.columns, 0..) |column, i| {
                    if (i >= row.len) break;
                    const value = row[i];
                    if (value == .parameter) found = found ++ .{BoundColumn{ .arg = value.parameter, .table = insert.table, .column = column }};
                },
                .select => |select| for (insert.columns, 0..) |column, i| {
                    if (i >= select.first.results.len) break;
                    const result = select.first.results[i];
                    if (result.value == .parameter) found = found ++ .{BoundColumn{ .arg = result.value.parameter, .table = insert.table, .column = column }};
                },
            },
            .update => |update| for (update.assigned, update.values) |column, value| {
                if (value == .parameter) found = found ++ .{BoundColumn{ .arg = value.parameter, .table = update.table, .column = column }};
            },
            else => {},
        }
        return found;
    }
}

pub fn isStatement(comptime S: type) bool {
    comptime {
        if (@typeInfo(S) != .@"struct" or !@hasDecl(S, "kind") or !@hasDecl(S, "made_from")) return false;
        if (@TypeOf(S.kind) != StatementKind) return false;
        return switch (S.kind) {
            .read => if (@TypeOf(S.made_from) == ReadSpec) S == Read(S.made_from) else @TypeOf(S.made_from) == PageSpec and S == Page(S.made_from),
            .write => @TypeOf(S.made_from) == WriteSpec and S == Write(S.made_from),
        };
    }
}

pub fn fillsInPlace(comptime Row: type) bool {
    comptime {
        for (@typeInfo(Row).@"struct".field_types) |Field| if (@typeInfo(Field) == .pointer) return true;
        return false;
    }
}

pub fn statementError(comptime kind: StatementKind, comptime sql: []const u8, comptime Args: type, comptime Row: type) ?[]const u8 {
    return switch (check(kind, sql, Args, Row, false)) {
        .refused => |message| message,
        .accepted => null,
    };
}

fn writeError(comptime sql: []const u8, comptime Args: type, comptime expect: Expect) ?[]const u8 {
    return switch (check(.write, sql, Args, void, false)) {
        .refused => |message| message,
        .accepted => |parsed| expectError(parsed.statement, expect),
    };
}

fn expectError(comptime statement: Statement, comptime expect: Expect) ?[]const u8 {
    return shapeExpectError(shapeOf(statement), expect);
}

fn deleteError(comptime statement: Statement, comptime is_test: bool) ?[]const u8 {
    return shapeDeleteError(shapeOf(statement), is_test);
}

fn shapeDeleteError(comptime shape: Shape, comptime is_test: bool) ?[]const u8 {
    if (shape != .delete or is_test) return null;
    return delete_message;
}

const delete_message = "rsql: the Store's MySQL login may not DELETE (D202); only tests delete";

const values_message = "rsql: an INSERT ... VALUES writes one row; it declares .at_most, or .exact of at most 1, never .counted";

const Checked = union(enum) { refused: []const u8, accepted: Parsed };

fn accepted(comptime kind: StatementKind, comptime sql: []const u8, comptime Args: type, comptime Row: type, comptime compound: bool) Parsed {
    return switch (check(kind, sql, Args, Row, compound)) {
        .refused => |message| @compileError(message ++ ": " ++ sql),
        .accepted => |parsed| parsed,
    };
}

fn check(comptime kind: StatementKind, comptime sql: []const u8, comptime Args: type, comptime Row: type, comptime compound: bool) Checked {
    comptime {
        @setEvalBranchQuota(1000 * sql.len + 20_000);
        if (portabilityError(sql, reserved_names_checked)) |message| return .{ .refused = message };
        const parsed = switch (parse(sql)) {
            .refused => |message| return .{ .refused = message },
            .accepted => |parsed| parsed,
        };
        if (kind == .read and parsed.statement != .select) return .{ .refused = "rsql: a read is a SELECT" };
        if (kind == .write and parsed.statement == .select) return .{ .refused = "rsql: a write is an INSERT, UPDATE or DELETE" };
        if (compoundError(kind, parsed, compound)) |message| return .{ .refused = message };
        if (parameterError(parsed.uses, Args)) |message| return .{ .refused = message };
        const list = rowSource(parsed.statement, parsed.queries);
        if ((list != null) != isRowList(Args)) return .{ .refused = "rsql: @rows binds a RowList" };
        if (list) |source| {
            if (parsed.uses[0] != 1) return .{ .refused = "rsql: @rows binds its argument once" };
            const alias = parsed.queries[source.query].sources[source.source].alias;
            for (parsed.columns) |column| {
                if (std.mem.eql(u8, column.table orelse "", alias) and !@hasField(Args.Row, column.name))
                    return .{ .refused = "rsql: no @rows column named " ++ column.name };
            }
        }
        const refusal: ?[]const u8 = switch (kind) {
            .read => if (readSessionError(parsed, Args)) |message| message else rowError(parsed.statement.select.first, Row),
            .write => sessionError(parsed, Args),
        };
        if (refusal) |message| return .{ .refused = message };
        return .{ .accepted = parsed };
    }
}

fn parse(comptime sql: []const u8) Checked {
    return parseAs(sql, false);
}

fn parseAs(comptime sql: []const u8, comptime fixture: bool) Checked {
    comptime {
        @setEvalBranchQuota(1000 * sql.len + 20_000);
        var p: Parser = .{ .tokens = tokenize(sql), .fixture = fixture };
        const statement = p.statement() catch return .{ .refused = p.message };
        for (p.partitions) |partition| {
            const sources = p.queries[queryAt(p.queries, partition.query)].sources;
            if (sources.len == 0 or sources[0].rows_query == null or !std.mem.eql(u8, sources[0].alias, partition.alias))
                return .{ .refused = "rsql: partition by the Session of the input rows" };
        }
        if (readsWrittenTable(statement, p.queries)) return .{ .refused = written_read_message };
        var roles: Roles = @splat(.unknown);
        if (!fixture) p.bindRoles(statement, &roles) catch return .{ .refused = p.message };
        return .{ .accepted = .{
            .roles = roles,
            .columns = p.columns,
            .statement = statement,
            .uses = p.uses,
            .sessions = p.sessions,
            .uses_now = p.uses_now,
            .compounds = p.compounds,
            .queries = p.queries,
            .loop = if (p.unsimple) |reason| .{ .complex = reason } else loopShape(statement, p.queries),
        } };
    }
}

fn rowSource(comptime statement: Statement, comptime queries: []const Query) ?Ref {
    const root = switch (statement) {
        .select => |select| select.first.query,
        .insert => |insert| if (insert.values == .select) insert.values.select.first.query else return null,
        .update => |update| update.query,
        .delete => return null,
    };
    const q = queryAt(queries, root);
    const sources = queries[q].sources;
    const index = if (statement == .update) 1 else 0;
    if (sources.len <= index) return null;
    const rows = sources[index].rows_query orelse return null;
    if (rows != root and statement != .insert and statement != .select) return null;
    return .{ .query = queryAt(queries, rows), .source = index };
}

fn writesByKey(comptime parsed: Parsed) bool {
    const list = rowSource(parsed.statement, parsed.queries) orelse return false;
    switch (parsed.statement) {
        .update => {
            const refs = tableRefs(parsed.queries);
            return ownerTies(parsed.queries, refs, null).keyed[refIndex(refs, .{ .query = list.query, .source = 0 })];
        },
        .insert => |insert| {
            const owner = schema.owningColumn(insert.table) orelse return false;
            const at = (sessionSlot(insert.columns, owner) catch return false) orelse return false;
            const core = insert.values.select.first;
            return at < core.results.len and names(core.results[at].value, core.sources, list.source, "session");
        },
        else => return false,
    }
}

const LoopShape = union(enum) {
    simple,
    range: []const BoundColumn,
    complex: []const u8,

    fn reason(self: LoopShape) ?[]const u8 {
        return if (self == .complex) self.complex else null;
    }
};

fn loopShape(comptime statement: Statement, comptime queries: []const Query) LoopShape {
    if (queries.len == 1) if (rowSource(statement, queries)) |fixed| {
        if (pinsOneRow(queries[0], fixed.source)) return .simple;
    };
    const own: usize = switch (statement) {
        .select => |select| if (select.compound) return .{ .complex = "a compound SELECT" } else 1,
        .insert => |insert| if (insert.values == .select) return .{ .complex = "an INSERT ... SELECT" } else 0,
        .update => 1,
        .delete => return .{ .complex = "a DELETE" },
    };
    if (queries.len > own) return .{ .complex = "a subquery" };
    if (statement == .select) if (rangeBindings(statement.select.first)) |keys| return .{ .range = keys };
    for (queries) |query| if (query.sources.len > 1) return .{ .complex = "a join" };
    for (queries) |query| if (query.sources.len == 1 and query.where == null) return .{ .complex = "no WHERE, so it reads every row" };
    return .simple;
}

const written_read_message = "rsql: MySQL refuses a write whose subquery reads the table it writes (error 1093); read the value first and bind it";

fn readsWrittenTable(comptime statement: Statement, comptime queries: []const Query) bool {
    const table: []const u8, const own: ?usize = switch (statement) {
        .select => return false,
        .insert => |insert| switch (insert.values) {
            .row => .{ insert.table, null },
            .select => return false,
        },
        .update => |update| .{ update.table, update.query },
        .delete => |delete| .{ delete.table, delete.query },
    };
    for (queries) |query| {
        if (own != null and query.id == own.?) continue;
        for (query.sources) |read| if (!read.defined and std.ascii.eqlIgnoreCase(read.table, table)) return true;
    }
    return false;
}

pub fn fixtureError(comptime text: []const u8) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(1000 * text.len + 20_000);
        if (portabilityError(text, reserved_names_checked)) |message| return message;
        var start: usize = 0;
        var index: usize = 0;
        while (index <= text.len) {
            if (index < text.len and text[index] == '\'') {
                index = literalEnd(text, index);
                continue;
            }
            if (index == text.len or text[index] == ';') {
                const statement = std.mem.trim(u8, text[start..index], &std.ascii.whitespace);
                if (statement.len != 0) switch (parseAs(statement, true)) {
                    .refused => |message| return message,
                    .accepted => {},
                };
                start = index + 1;
            }
            index += 1;
        }
        return null;
    }
}

pub const fixture_sqlite_words = [_][]const u8{
    "PRAGMA", "temp",      "CREATE", "ALTER",  "DROP",     "TRIGGER", "VIEW",
    "ATTACH", "SAVEPOINT", "BEGIN",  "COMMIT", "ROLLBACK", "VACUUM",
};

pub const fixture_sqlite_prefixes = [_][]const u8{ "sqlite_", "pragma_" };

pub fn fixtureTextError(comptime text: []const u8) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(1000 * text.len + 10000);
        if (portabilityError(text, reserved_names_checked)) |message| return message;
        var index: usize = 0;
        var previous: []const u8 = "";
        while (index < text.len) {
            if (text[index] == '\'') {
                index += 1;
                while (index < text.len) : (index += 1) {
                    if (text[index] != '\'') continue;
                    if (index + 1 < text.len and text[index + 1] == '\'') {
                        index += 1;
                        continue;
                    }
                    break;
                }
                index += 1;
                previous = "";
                continue;
            }
            if (!isFixtureWordByte(text[index])) {
                if (!std.ascii.isWhitespace(text[index])) previous = "";
                index += 1;
                continue;
            }
            var end = index;
            while (end < text.len and isFixtureWordByte(text[end])) end += 1;
            const word = text[index..end];
            index = end;
            for (fixture_sqlite_words) |sqlite_word| {
                if (std.ascii.eqlIgnoreCase(word, sqlite_word)) return "fixture: '" ++ word ++ "' is a SQLite mechanism; write the test under sqlite_tests/";
            }
            for (fixture_sqlite_prefixes) |prefix| {
                if (std.ascii.startsWithIgnoreCase(word, prefix)) return "fixture: '" ++ word ++ "' is a SQLite mechanism; write the test under sqlite_tests/";
            }
            if (std.ascii.eqlIgnoreCase(previous, "AS") and std.ascii.eqlIgnoreCase(word, "TEXT"))
                return "fixture: 'AS TEXT' is not a MySQL cast; compare the bytes another way";
            previous = word;
        }
        return null;
    }
}

fn isFixtureWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

pub const max_parameters = 65;

pub const max_sql_bytes = 32 * 1024;

pub const max_compound_terms = 4;

fn statementText(comptime text: anytype) @TypeOf(text) {
    if (text.len > max_sql_bytes) @compileError(std.fmt.comptimePrint("statement is {d} bytes, over the {d}-byte SQLite statement limit: ", .{ text.len, max_sql_bytes }) ++ text[0..200]);
    return text;
}

const Role = enum { unknown, exact, content };
const Roles = [max_parameters]Role;
const Operand = struct { query: usize, column: Column, parameter: usize };

const Parsed = struct {
    columns: []const Column,
    roles: Roles,
    statement: Statement,
    uses: [max_parameters]usize,
    sessions: []const usize,
    uses_now: bool,
    compounds: usize,
    queries: []const Query,
    loop: LoopShape,
};

const Query = struct { id: usize, parent: ?usize, sources: []const Source, where: ?Expr };

const Statement = union(enum) {
    select: Select,
    insert: struct {
        table: []const u8,
        columns: []const []const u8,
        values: union(enum) { row: []const Expr, select: Select },
    },
    update: struct { table: []const u8, assigned: []const []const u8, values: []const Expr, where: Expr, query: usize },
    delete: struct { table: []const u8, where: Expr, query: usize },
};

const Select = struct {
    first: Core,
    compound: bool,
    limit_one: bool,
};

const Core = struct { results: []const Result, sources: []const Source, where: ?Expr, query: usize, ordered: bool };

const Result = struct { value: Expr, alias: ?[]const u8 };

const Join = enum { first, left, inner, cross };

const Definition = struct {
    name: []const u8,
    rows_query: ?usize = null,
};

fn projectedRows(comptime select: Select) ?usize {
    const core = select.first;
    if (select.compound or core.sources.len == 0) return null;
    const rows = core.sources[0].rows_query orelse return null;
    const first = core.results[0];
    if (!std.mem.eql(u8, first.alias orelse "", "session") or !names(first.value, core.sources, 0, "session")) return null;
    return rows;
}

const Source = struct {
    rows_query: ?usize = null,
    table: []const u8,
    alias: []const u8,
    defined: bool,
    join: Join,
    index: ?[]const u8 = null,
    on: ?Expr,
};

const Column = struct { table: ?[]const u8, name: []const u8 };

const Expr = union(enum) {
    column: Column,
    scalar_inputs: []const Column,
    parameter: usize,
    constant: []const u8,
    session: usize,
    conjunction: []const Expr,
    equality: *const [2]Expr,
    integer_range: Column,
    is_null: Column,
    after: struct { columns: []const Column, parameters: []const usize },
    other,
};

const Token = struct {
    kind: enum { word, parameter, number, literal, marker, symbol, end },
    text: []const u8,
    start: usize = 0,

    fn is(token: Token, word: []const u8) bool {
        return token.kind == .word and std.ascii.eqlIgnoreCase(token.text, word);
    }

    fn isSymbol(token: Token, symbol: []const u8) bool {
        return token.kind == .symbol and std.mem.eql(u8, token.text, symbol);
    }
};

const two_byte_symbols = [_][]const u8{ "<=", ">=", "<>", "!=", "==", "||" };

fn tokenize(comptime sql: []const u8) []const Token {
    comptime {
        @setEvalBranchQuota(100 * sql.len + 1000);
        var tokens: []const Token = &.{};
        var index: usize = 0;
        while (index < sql.len) {
            const byte = sql[index];
            if (std.ascii.isWhitespace(byte)) {
                index += 1;
                continue;
            }
            const start = index;
            var kind: @FieldType(Token, "kind") = .symbol;
            if (byte == '\'') {
                kind = .literal;
                index = literalEnd(sql, index);
            } else if (isWordStart(byte)) {
                kind = .word;
                index = wordEnd(sql, index);
            } else if (byte == '?') {
                kind = .parameter;
                index = wordEnd(sql, index + 1);
            } else if (std.ascii.isDigit(byte)) {
                kind = .number;
                index = wordEnd(sql, index);
            } else if (byte == '@' and index + 1 < sql.len and isWordStart(sql[index + 1])) {
                kind = .marker;
                index = wordEnd(sql, index + 1);
            } else {
                index += 1;
                for (two_byte_symbols) |symbol| {
                    if (std.mem.startsWith(u8, sql[start..], symbol)) index = start + 2;
                }
            }
            tokens = tokens ++ .{Token{ .kind = kind, .text = sql[start..index], .start = start }};
        }
        return tokens;
    }
}

const grammar_words = [_][]const u8{
    "SELECT", "DISTINCT", "ALL",    "FROM",  "WHERE",   "GROUP",     "BY",      "HAVING",    "ORDER", "ASC",
    "DESC",   "LIMIT",    "OFFSET", "UNION", "EXCEPT",  "INTERSECT", "WITH",    "AS",        "JOIN",  "LEFT",
    "OUTER",  "INNER",    "CROSS",  "ON",    "AND",     "OR",        "NOT",     "IN",        "IS",    "NULL",
    "EXISTS", "CASE",     "WHEN",   "THEN",  "ELSE",    "END",       "CAST",    "INSERT",    "INTO",  "VALUES",
    "UPDATE", "SET",      "DELETE", "LIKE",  "BETWEEN", "ESCAPE",    "COLLATE", "RECURSIVE", "OVER",
};

fn isGrammarWord(text: []const u8) bool {
    for (grammar_words) |word| if (std.ascii.eqlIgnoreCase(text, word)) return true;
    return false;
}

fn bytesColumns(comptime name: []const u8) []const []const u8 {
    var bytes: []const []const u8 = &.{};
    for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) {
        for (table.columns) |column| if (column.type == .bytes) {
            bytes = bytes ++ .{column.name};
        };
    };
    return bytes;
}

fn isTable(name: []const u8) bool {
    for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) return true;
    return false;
}

fn isIndexHint(name: []const u8) bool {
    return std.mem.eql(u8, name, "index") or std.mem.eql(u8, name, "sqlite_index") or isMysqlKeyHint(name);
}

fn isMysqlKeyHint(name: []const u8) bool {
    return std.mem.eql(u8, name, "mysql_unique") or std.mem.eql(u8, name, "mysql_primary");
}

fn isPrimaryKey(table: []const u8, column: []const u8) bool {
    for (schema.tables) |each| if (std.mem.eql(u8, each.name, table)) return std.mem.eql(u8, each.primary_key[0], column);
    return false;
}

fn indexHintRefusal(comptime hint: []const u8, comptime name: []const u8) ?[]const u8 {
    if (!schema.hasIndex(name)) return "rsql: no index named " ++ name;
    if (!schema.sqliteHasIndex(name)) return "rsql: @" ++ hint ++ " cannot name " ++ name ++ "; SQLite does not create it";
    const required = if (schema.mysqlCanForceIndex(name)) "index" else "sqlite_index";
    if (std.mem.eql(u8, hint, required)) return null;
    return "rsql: @" ++ hint ++ " cannot name " ++ name ++ "; use @" ++ required ++ " or choose another index";
}

fn isIndexOf(table: []const u8, name: []const u8) bool {
    for (schema.indexes) |index| if (std.mem.eql(u8, index.name, name) and std.mem.eql(u8, index.table, table)) return true;
    return false;
}

const Refused = error{Refused};

const Parser = struct {
    tokens: []const Token,
    at: usize = 0,
    message: []const u8 = "",
    uses: [max_parameters]usize = @splat(0),
    sessions: []const usize = &.{},
    keys: []const usize = &.{},
    uses_now: bool = false,
    compounds: usize = 0,
    defined: []const Definition = &.{},
    queries: []const Query = &.{},
    explicit: []const BoundColumn = &.{},
    operands: []const Operand = &.{},
    scope: ?usize = null,
    next_query: usize = 0,
    partitions: []const Partition = &.{},
    columns: []const Column = &.{},
    bytes_columns: []const []const u8 = &.{},
    fixture: bool = false,
    unsimple: ?[]const u8 = null,

    fn notSimple(p: *Parser, what: []const u8) void {
        if (p.unsimple == null) p.unsimple = what;
    }

    const Partition = struct { query: usize, alias: []const u8 };
    const Opened = struct { id: usize, parent: ?usize };

    fn open(p: *Parser) Opened {
        const opened: Opened = .{ .id = p.next_query, .parent = p.scope };
        p.next_query += 1;
        p.scope = opened.id;
        return opened;
    }

    fn close(p: *Parser, opened: Opened, sources: []const Source, where: ?Expr) void {
        p.scope = opened.parent;
        p.queries = p.queries ++ .{Query{ .id = opened.id, .parent = opened.parent, .sources = sources, .where = where }};
    }

    fn writtenTable(table: []const u8, index: ?[]const u8) []const Source {
        return &.{Source{ .table = table, .index = index, .alias = table, .defined = false, .join = .first, .on = null }};
    }

    fn peek(p: *const Parser) Token {
        return p.peekAt(0);
    }

    fn peekAt(p: *const Parser, offset: usize) Token {
        return if (p.at + offset < p.tokens.len) p.tokens[p.at + offset] else .{ .kind = .end, .text = "" };
    }

    fn next(p: *Parser) Token {
        const token = p.peek();
        if (token.kind != .end) p.at += 1;
        return token;
    }

    fn accept(p: *Parser, word: []const u8) bool {
        if (!p.peek().is(word)) return false;
        p.at += 1;
        return true;
    }

    fn acceptSymbol(p: *Parser, symbol: []const u8) bool {
        if (!p.peek().isSymbol(symbol)) return false;
        p.at += 1;
        return true;
    }

    fn expect(p: *Parser, word: []const u8) Refused!void {
        if (!p.accept(word)) return p.refuse(word);
    }

    fn expectSymbol(p: *Parser, symbol: []const u8) Refused!void {
        if (!p.acceptSymbol(symbol)) return p.refuse("'" ++ symbol ++ "'");
    }

    fn refuse(p: *Parser, wanted: []const u8) error{Refused} {
        const token = p.peek();
        return p.refuseWith("rsql: expected " ++ wanted ++ (if (token.kind == .end) " at the end" else " at '" ++ token.text ++ "'"));
    }

    fn refuseWith(p: *Parser, message: []const u8) error{Refused} {
        p.message = message;
        return error.Refused;
    }

    fn name(p: *Parser) Refused![]const u8 {
        const token = p.peek();
        if (token.kind != .word or isGrammarWord(token.text)) return p.refuse("a name");
        p.at += 1;
        return token.text;
    }

    fn nameList(p: *Parser) Refused![]const []const u8 {
        var written: []const []const u8 = &.{try p.name()};
        while (p.acceptSymbol(",")) written = written ++ .{try p.name()};
        return written;
    }

    fn expressions(p: *Parser) Refused![]const Expr {
        var values: []const Expr = &.{try p.expr()};
        while (p.acceptSymbol(",")) values = values ++ .{try p.expr()};
        return values;
    }

    fn startsSelect(p: *const Parser) bool {
        return p.peek().is("SELECT") or p.peek().is("WITH");
    }

    fn statement(p: *Parser) Refused!Statement {
        const parsed: Statement = if (p.startsSelect())
            .{ .select = try p.select() }
        else if (p.accept("INSERT"))
            try p.insert()
        else if (p.accept("UPDATE")) update: {
            const target = try p.tableName();
            if (p.fixture) p.bytes_columns = bytesColumns(target);
            const index = try p.tableIndex(target, false);
            const opened = p.open();
            try p.expect("SET");
            var assigned: []const []const u8 = &.{};
            var values: []const Expr = &.{};
            while (true) {
                const column = try p.name();
                try p.expectSymbol("=");
                const read_from = p.columns.len;
                values = values ++ .{try p.expr()};
                if (readsAssigned(p.columns[read_from..], target, assigned)) |read|
                    return p.refuseWith("rsql: SET reads " ++ read ++ " after assigning it, and MySQL assigns left to right; read it before the write or assign it last");
                assigned = assigned ++ .{column};
                if (!p.acceptSymbol(",")) break;
            }
            var sources = writtenTable(target, index);
            if (p.accept("FROM")) {
                if (!std.mem.eql(u8, p.peek().text, "@rows")) return p.refuse("@rows");
                sources = sources ++ .{try p.keyList(.cross)};
            }
            const where = try p.writtenWhere();
            p.close(opened, sources, where);
            break :update .{ .update = .{ .table = target, .assigned = assigned, .values = values, .where = where, .query = opened.id } };
        } else if (p.accept("DELETE")) delete: {
            try p.expect("FROM");
            const target = try p.tableName();
            const opened = p.open();
            const where = try p.writtenWhere();
            p.close(opened, writtenTable(target, null), where);
            break :delete .{ .delete = .{ .table = target, .where = where, .query = opened.id } };
        } else return p.refuse("SELECT, WITH, INSERT, UPDATE or DELETE");
        if (p.peek().kind != .end) return p.refuse("the end");
        return parsed;
    }

    fn writtenWhere(p: *Parser) Refused!Expr {
        if (p.fixture and p.peek().kind == .end) return .other;
        try p.expect("WHERE");
        return p.expr();
    }

    fn tableName(p: *Parser) Refused![]const u8 {
        const written = try p.name();
        if (!isTable(written)) return p.refuseWith("rsql: no table named " ++ written);
        return written;
    }

    fn insert(p: *Parser) Refused!Statement {
        try p.expect("INTO");
        const table_name = try p.tableName();
        try p.expectSymbol("(");
        const columns = try p.nameList();
        try p.expectSymbol(")");
        if (p.accept("VALUES")) {
            try p.expectSymbol("(");
            const row = try p.expressions();
            try p.expectSymbol(")");
            if (p.peek().isSymbol(",")) return p.refuseWith("rsql: an INSERT writes one VALUES row");
            return .{ .insert = .{ .table = table_name, .columns = columns, .values = .{ .row = row } } };
        }
        if (!p.startsSelect()) return p.refuse("VALUES or SELECT");
        return .{ .insert = .{ .table = table_name, .columns = columns, .values = .{ .select = try p.select() } } };
    }

    fn select(p: *Parser) Refused!Select {
        const outer_defined = p.defined;
        if (p.accept("WITH")) {
            p.notSimple("a WITH");
            _ = p.accept("RECURSIVE");
            while (true) {
                const defined = try p.name();
                if (isTable(defined)) return p.refuseWith("rsql: a WITH name is never a table's: " ++ defined);
                const prior = p.defined;
                p.defined = prior ++ .{Definition{ .name = defined }};
                const renamed = p.acceptSymbol("(");
                if (renamed) {
                    _ = try p.nameList();
                    try p.expectSymbol(")");
                }
                try p.expect("AS");
                const body = try p.subquery();
                if (!renamed) p.defined = prior ++ .{Definition{ .name = defined, .rows_query = projectedRows(body) }};
                if (!p.acceptSymbol(",")) break;
            }
        }
        const first = try p.core();
        var terms: usize = 1;
        while (p.peek().is("UNION") or p.peek().is("INTERSECT") or p.peek().is("EXCEPT")) {
            if (p.accept("UNION")) _ = p.accept("ALL") else p.at += 1;
            _ = try p.core();
            terms += 1;
        }
        if (terms > max_compound_terms) return p.refuseWith(std.fmt.comptimePrint("rsql: a compound SELECT has {d} terms, over the {d} a SQLite Store prepares", .{ terms, max_compound_terms }));
        const compound = terms > 1;
        if (compound) p.compounds += 1;
        if (p.accept("ORDER")) {
            try p.expect("BY");
            while (true) {
                _ = try p.expr();
                if (!p.accept("ASC")) _ = p.accept("DESC");
                if (!p.acceptSymbol(",")) break;
            }
        }
        var limit_one = false;
        if (p.accept("LIMIT")) {
            const limit = try p.expr();
            limit_one = limit == .constant and std.mem.eql(u8, limit.constant, "1");
            if (p.accept("OFFSET")) _ = try p.expr();
        }
        p.defined = outer_defined;
        return .{ .first = first, .compound = compound, .limit_one = limit_one };
    }

    fn subquery(p: *Parser) Refused!Select {
        try p.expectSymbol("(");
        const body = try p.select();
        try p.expectSymbol(")");
        return body;
    }

    fn core(p: *Parser) Refused!Core {
        try p.expect("SELECT");
        const ordered = std.mem.eql(u8, p.peek().text, "@ordered");
        if (ordered) _ = p.next();
        const opened = p.open();
        if (p.accept("DISTINCT")) p.notSimple("DISTINCT") else _ = p.accept("ALL");
        var results: []const Result = &.{};
        while (true) {
            const value = try p.expr();
            const alias: ?[]const u8 = if (p.accept("AS")) try p.name() else null;
            results = results ++ .{Result{ .value = value, .alias = alias }};
            if (!p.acceptSymbol(",")) break;
        }
        var sources: []const Source = &.{};
        if (p.accept("FROM")) {
            sources = sources ++ .{try p.source(.first)};
            while (p.peek().is("JOIN") or p.peek().is("LEFT") or p.peek().is("INNER") or p.peek().is("CROSS")) {
                const join: Join = if (p.accept("LEFT")) left: {
                    _ = p.accept("OUTER");
                    break :left .left;
                } else if (p.accept("CROSS")) .cross else inner: {
                    _ = p.accept("INNER");
                    break :inner .inner;
                };
                try p.expect("JOIN");
                sources = sources ++ .{try p.source(join)};
            }
        }
        const where: ?Expr = if (p.accept("WHERE")) try p.expr() else null;
        if (p.accept("GROUP")) {
            p.notSimple("GROUP BY");
            try p.expect("BY");
            _ = try p.expressions();
            if (p.accept("HAVING")) _ = try p.expr();
        }
        p.close(opened, sources, where);
        return .{ .results = results, .sources = sources, .where = where, .query = opened.id, .ordered = ordered };
    }

    fn source(p: *Parser, join: Join) Refused!Source {
        if (p.peek().kind == .marker and (std.mem.eql(u8, p.peek().text, "@keys") or std.mem.eql(u8, p.peek().text, "@rows"))) return p.keyList(join);
        const written = try p.name();
        var definition: ?Definition = null;
        for (p.defined) |each| {
            if (std.mem.eql(u8, each.name, written)) definition = each;
        }
        const defined = definition != null;
        if (!defined and !isTable(written)) return p.refuseWith("rsql: no table named " ++ written);
        const alias = if (p.accept("AS")) try p.name() else if (p.peek().kind == .word and !isGrammarWord(p.peek().text)) p.next().text else written;
        const index = try p.tableIndex(written, defined);
        const on: ?Expr = if (p.accept("ON")) try p.expr() else null;
        return .{ .rows_query = if (definition) |d| d.rows_query else null, .table = written, .alias = alias, .defined = defined, .join = join, .index = index, .on = on };
    }

    fn tableIndex(p: *Parser, written: []const u8, defined: bool) Refused!?[]const u8 {
        if (p.peek().kind != .marker) return null;
        const hint = p.next().text;
        if (!isIndexHint(hint[1..])) return p.refuseWith("rsql: only @index(name), @sqlite_index(name), @mysql_unique(column) or @mysql_primary(column) follows a table");
        try p.expectSymbol("(");
        const named = try p.name();
        try p.expectSymbol(")");
        if (std.mem.eql(u8, hint, "@mysql_unique")) {
            if (defined or !statement_inputs.mysqlCanForceUnique(written, named)) return p.refuseWith("rsql: @mysql_unique names a key in schema.mysql_forced_uniques, and " ++ written ++ "." ++ named ++ " is not one");
            return named;
        }
        if (std.mem.eql(u8, hint, "@mysql_primary")) {
            if (defined or !isPrimaryKey(written, named)) return p.refuseWith("rsql: @mysql_primary names the first column of its table's primary key, and " ++ written ++ "." ++ named ++ " is not it");
            return named;
        }
        if (defined or !isIndexOf(written, named)) return p.refuseWith("rsql: " ++ hint ++ " names an index of its own table, and " ++ written ++ " has no index " ++ named);
        if (indexHintRefusal(hint[1..], named)) |message| return p.refuseWith(message);
        return named;
    }

    fn keyList(p: *Parser, join: Join) Refused!Source {
        const list_name = p.next().text;
        try p.expectSymbol("(");
        const token = p.next();
        if (token.kind != .parameter) return p.refuseWith("rsql: " ++ list_name ++ " takes one JSON parameter");
        const k = try p.parameter(token);
        try p.expectSymbol(")");
        p.keys = p.keys ++ .{k};
        const alias = if (p.accept("AS")) try p.name() else try p.name();
        const on: ?Expr = if (p.accept("ON")) try p.expr() else null;
        return .{ .rows_query = if (std.mem.eql(u8, list_name, "@rows")) p.scope else null, .table = list_name, .alias = alias, .defined = true, .join = join, .on = on };
    }

    fn expr(p: *Parser) Refused!Expr {
        const first = try p.conjunction();
        if (!p.peek().is("OR")) return first;
        while (p.accept("OR")) _ = try p.conjunction();
        return .other;
    }

    fn conjunction(p: *Parser) Refused!Expr {
        var terms: []const Expr = &.{};
        while (true) {
            const term = try p.negation();
            if (term == .conjunction) terms = terms ++ term.conjunction else terms = terms ++ .{term};
            if (!p.accept("AND")) break;
        }
        return if (terms.len == 1) terms[0] else .{ .conjunction = terms };
    }

    fn negation(p: *Parser) Refused!Expr {
        if (!p.accept("NOT")) return p.comparison();
        _ = try p.negation();
        return .other;
    }

    fn compare(p: *Parser, a: Expr, b: Expr) void {
        const query = p.scope orelse return;
        const column, const value = if (a == .column) .{ a.column, b } else if (b == .column) .{ b.column, a } else return;
        if (value == .parameter) p.operands = p.operands ++ .{Operand{ .query = query, .column = column, .parameter = value.parameter }};
    }

    fn bindRoles(p: *Parser, stmt: Statement, roles: *Roles) Refused!void {
        for (p.sessions ++ p.keys) |k| roles[k - 1] = .exact;
        for (p.operands) |binding| {
            const ref = resolve(p.queries, queryAt(p.queries, binding.query), binding.column) orelse continue;
            const target = p.queries[ref.query].sources[ref.source];
            if (!target.defined) try p.bindColumn(roles, target.table, binding.column.name, binding.parameter);
        }
        for (p.explicit ++ boundOf(stmt)) |bound| try p.bindColumn(roles, bound.table, bound.column, bound.arg);
    }

    fn bindColumn(p: *Parser, roles: *Roles, table_name: []const u8, field: []const u8, k: usize) Refused!void {
        for (schema.tables) |table| {
            if (!std.mem.eql(u8, table.name, table_name)) continue;
            for (table.columns) |column| {
                if (!std.mem.eql(u8, column.name, field)) continue;
                if (column.type != .text and column.type != .tag) return;
                const role: Role = if (statement_inputs.exactText(table, column)) .exact else .content;
                const previous = &roles[k - 1];
                if (previous.* != .unknown and previous.* != role) return p.refuseWith(std.fmt.comptimePrint("rsql: ?{d} mixes exact text and content", .{k}));
                previous.* = role;
                return;
            }
        }
    }

    fn comparison(p: *Parser) Refused!Expr {
        var left = try p.relation();
        while (true) {
            if (p.acceptSymbol("=") or p.acceptSymbol("==")) {
                const pair: [2]Expr = .{ left, try p.relation() };
                p.compare(left, pair[1]);
                left = .{ .equality = &pair };
            } else if (p.acceptSymbol("<>") or p.acceptSymbol("!=")) {
                p.compare(left, try p.relation());
                left = .other;
            } else if (p.accept("IS")) {
                const negated = p.accept("NOT");
                try p.expect("NULL");
                const tested = left;
                left = if (!negated and tested == .column) .{ .is_null = tested.column } else .other;
            } else if (p.peek().is("BETWEEN") or (p.peek().is("NOT") and p.peekAt(1).is("BETWEEN"))) {
                const negated = p.accept("NOT");
                try p.expect("BETWEEN");
                const first = try p.relation();
                p.compare(left, first);
                try p.expect("AND");
                const last = try p.relation();
                p.compare(left, last);
                left = if (negated) .other else boundedIntegerRange(left, first, last);
            } else if (p.peek().is("IN") or (p.peek().is("NOT") and p.peekAt(1).is("IN"))) {
                if (p.accept("NOT")) {}
                try p.expect("IN");
                try p.expectSymbol("(");
                if (p.startsSelect()) _ = try p.select() else {
                    for (try p.expressions()) |value| p.compare(left, value);
                }
                try p.expectSymbol(")");
                left = .other;
            } else return left;
        }
    }

    const max_join_range_rows = 128;

    fn boundedIntegerRange(column: Expr, first: Expr, last: Expr) Expr {
        if (column != .column or first != .constant or last != .constant) return .other;
        const from = std.fmt.parseInt(i64, first.constant, 10) catch return .other;
        const to = std.fmt.parseInt(i64, last.constant, 10) catch return .other;
        const width = @as(i128, to) - from + 1;
        return if (width > 0 and width <= max_join_range_rows) .{ .integer_range = column.column } else .other;
    }

    fn relation(p: *Parser) Refused!Expr {
        const left = try p.sum();
        var related = false;
        while (p.acceptSymbol("<") or p.acceptSymbol("<=") or p.acceptSymbol(">") or p.acceptSymbol(">=")) {
            p.compare(left, try p.sum());
            related = true;
        }
        return if (related) .other else left;
    }

    fn sum(p: *Parser) Refused!Expr {
        const left = try p.product();
        var summed = false;
        while (p.acceptSymbol("+") or p.acceptSymbol("-")) {
            _ = try p.product();
            summed = true;
        }
        return if (summed) .other else left;
    }

    fn product(p: *Parser) Refused!Expr {
        const left = try p.unary();
        var multiplied = false;
        while (p.acceptSymbol("*") or p.acceptSymbol("/") or p.acceptSymbol("%")) {
            _ = try p.unary();
            multiplied = true;
        }
        return if (multiplied) .other else left;
    }

    fn unary(p: *Parser) Refused!Expr {
        if (!p.acceptSymbol("-") and !p.acceptSymbol("+")) return p.operand();
        _ = try p.unary();
        return .other;
    }

    fn operand(p: *Parser) Refused!Expr {
        const token = p.peek();
        switch (token.kind) {
            .parameter => {
                p.at += 1;
                return .{ .parameter = try p.parameter(token) };
            },
            .number, .literal => {
                p.at += 1;
                return .{ .constant = token.text };
            },
            .marker => return p.marker(),
            .word => {},
            .symbol, .end => {
                if (!p.acceptSymbol("(")) return p.refuse("an expression");
                if (p.startsSelect()) {
                    const start = p.at;
                    const before = p.columns.len;
                    const queries = p.queries.len;
                    const selected = try p.select();
                    try p.expectSymbol(")");
                    if (p.keys.len != 0 and selected.limit_one and p.queries.len == queries + 1 and selected.first.results.len == 1)
                        return limitedValue(p.tokens[start..p.at], selected.first.sources, p.columns[before..]);
                    return .other;
                }
                const inner = try p.expr();
                if (p.peek().isSymbol(",")) return p.refuseWith(row_value_message);
                try p.expectSymbol(")");
                return inner;
            },
        }
        if (p.accept("NULL")) return .{ .constant = "NULL" };
        if (p.accept("EXISTS")) {
            _ = try p.subquery();
            return .other;
        }
        if (p.accept("CASE")) {
            if (!p.peek().is("WHEN")) _ = try p.expr();
            try p.expect("WHEN");
            while (true) {
                _ = try p.expr();
                try p.expect("THEN");
                _ = try p.expr();
                if (!p.accept("WHEN")) break;
            }
            if (p.accept("ELSE")) _ = try p.expr();
            try p.expect("END");
            return .other;
        }
        if (p.peek().is("CAST")) return p.refuseWith(cast_message);
        const quoted = p.peekAt(1);
        if (token.is("X") and quoted.kind == .literal and quoted.start == token.start + 1) {
            const digits = quoted.text[1 .. quoted.text.len - 1];
            for (digits) |digit| if (!std.ascii.isHex(digit)) return p.refuseWith("rsql: X'...' holds only hex digits");
            if (digits.len % 2 != 0) return p.refuseWith("rsql: X'...' holds an even count of hex digits");
            p.at += 2;
            return .other;
        }
        const first = try p.name();
        if (p.acceptSymbol("(")) {
            var values: []const Expr = &.{};
            var distinct_args = false;
            const count: usize = if (p.acceptSymbol("*")) 1 else if (p.peek().isSymbol(")")) 0 else count: {
                distinct_args = p.accept("DISTINCT");
                values = try p.expressions();
                break :count values.len;
            };
            try p.expectSymbol(")");
            if (std.ascii.eqlIgnoreCase(first, "length") and !p.lengthOfBytes(values)) return p.refuseWith(length_message);
            if (p.accept("OVER")) {
                p.notSimple("a window");
                try p.window(std.ascii.eqlIgnoreCase(first, "row_number") and count == 0, std.ascii.eqlIgnoreCase(first, "sum") and values.len == 1 and !distinct_args);
            } else if (knownFunction(first, count) == null) return p.refuseWith(functionMessage(first, count));
            return .other;
        }
        const column: Column = if (p.acceptSymbol(".")) .{ .table = first, .name = try p.name() } else .{ .table = null, .name = first };
        p.columns = p.columns ++ .{column};
        return .{ .column = column };
    }

    fn lengthOfBytes(p: *const Parser, values: []const Expr) bool {
        if (values.len != 1 or values[0] != .column or values[0].column.table != null) return false;
        for (p.bytes_columns) |bytes_column| if (std.mem.eql(u8, bytes_column, values[0].column.name)) return true;
        return false;
    }

    fn window(p: *Parser, row_number: bool, prefix_sum: bool) Refused!void {
        const refused = "rsql: row_number() orders rows without a frame, optionally partitioned by @rows.session";
        if (!row_number and !prefix_sum) return p.refuseWith(refused);
        try p.expectSymbol("(");
        if (p.accept("PARTITION")) {
            try p.expect("BY");
            const key = try p.expr();
            if (key != .column or key.column.table == null or !std.mem.eql(u8, key.column.name, "session") or p.scope == null) return p.refuseWith(refused);
            p.partitions = p.partitions ++ .{Partition{ .query = p.scope.?, .alias = key.column.table.? }};
        }
        if (!p.accept("ORDER")) return p.refuseWith(refused);
        try p.expect("BY");
        while (true) {
            _ = try p.expr();
            if (!p.accept("ASC")) _ = p.accept("DESC");
            if (!p.acceptSymbol(",")) break;
        }
        if (prefix_sum) {
            if (!p.accept("ROWS") or !p.accept("BETWEEN") or !p.accept("UNBOUNDED") or !p.accept("PRECEDING") or
                !p.accept("AND") or !std.mem.eql(u8, p.next().text, "1") or !p.accept("PRECEDING")) return p.refuseWith("rsql: sum() counts preceding rows with ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING");
        }
        if (!p.acceptSymbol(")")) return p.refuseWith(refused);
    }

    fn parameter(p: *Parser, token: Token) Refused!usize {
        const number = std.fmt.parseInt(usize, token.text[1..], 10) catch return p.refuseWith("rsql: write parameters as ?N");
        if (number == 0 or number > p.uses.len) return p.refuseWith(std.fmt.comptimePrint("rsql: a parameter is ?1 to ?{d}", .{max_parameters}));
        p.uses[number - 1] += 1;
        return number;
    }

    fn marker(p: *Parser) Refused!Expr {
        const written = p.next().text;
        const marker_name = written[1..];
        if (std.mem.eql(u8, marker_name, "now")) {
            if (p.peek().isSymbol("(")) return p.refuseWith("rsql: @now takes no arguments");
            p.uses_now = true;
            return .other;
        }
        if (isIndexHint(marker_name)) return p.refuseWith("rsql: " ++ written ++ "(name) stands only after its table");
        if (std.mem.eql(u8, marker_name, "after")) return p.after();
        if (std.mem.eql(u8, marker_name, "in_index")) {
            try p.expectSymbol("(");
            const alias = p.next();
            try p.expectSymbol(",");
            const index = p.next();
            try p.expectSymbol(")");
            if (alias.kind != .word or index.kind != .word) return p.refuseWith("rsql: @in_index takes an alias and an index name");
            if (inIndexRefusal(index.text)) |message| return p.refuseWith(message);
            return .other;
        }
        if (std.mem.eql(u8, marker_name, "session")) {
            try p.expectSymbol("(");
            const token = p.next();
            if (token.kind != .parameter) return p.refuseWith("rsql: @session takes one parameter, ?k");
            const k = try p.parameter(token);
            try p.expectSymbol(")");
            p.sessions = p.sessions ++ .{k};
            return .{ .session = k };
        }
        if (std.mem.eql(u8, marker_name, "operand")) {
            try p.expectSymbol("(");
            const table = try p.tableName();
            try p.expectSymbol(".");
            const field = try p.name();
            try p.expectSymbol(",");
            const token = p.next();
            if (token.kind != .parameter) return p.refuseWith("rsql: @operand takes a column and a parameter");
            const k = try p.parameter(token);
            try p.expectSymbol(")");
            if (!schema.hasColumn(table, field)) return p.refuseWith("rsql: no column " ++ table ++ "." ++ field);
            p.explicit = p.explicit ++ .{BoundColumn{ .arg = k, .table = table, .column = field }};
            return .{ .parameter = k };
        }
        const arity = (expressionMarker(marker_name) orelse return p.refuseWith("rsql: unknown marker " ++ written)).arity;
        try p.expectSymbol("(");
        const arguments = try p.expressions();
        try p.expectSymbol(")");
        if (arguments.len == 2 and (std.mem.eql(u8, marker_name, "same") or std.mem.eql(u8, marker_name, "distinct"))) p.compare(arguments[0], arguments[1]);
        if (arguments.len != arity) return p.refuseWith(std.fmt.comptimePrint("rsql: {s} takes {d} arguments", .{ written, arity }));
        if (std.mem.eql(u8, marker_name, "range_eq")) {
            if (arguments[0] != .column or arguments[1] != .column) return p.refuseWith("rsql: @range_eq takes two columns");
            const pair: [2]Expr = .{ arguments[0], arguments[1] };
            p.compare(pair[0], pair[1]);
            return .{ .equality = &pair };
        }
        if (std.mem.eql(u8, marker_name, "catalog_provider") and arguments[0] == .column) return .{ .scalar_inputs = &.{arguments[0].column} };
        return .other;
    }

    fn after(p: *Parser) Refused!Expr {
        const refused = "rsql: @after takes k qualified columns, then k parameters ?N";
        try p.expectSymbol("(");
        var columns: []const Column = &.{};
        var parameters: []const usize = &.{};
        while (true) {
            const token = p.next();
            if (token.kind == .parameter) {
                parameters = parameters ++ .{try p.parameter(token)};
            } else {
                if (token.kind != .word or isGrammarWord(token.text) or parameters.len != 0 or !p.acceptSymbol(".")) return p.refuseWith(refused);
                columns = columns ++ .{Column{ .table = token.text, .name = try p.name() }};
            }
            if (!p.acceptSymbol(",")) break;
        }
        try p.expectSymbol(")");
        if (columns.len == 0 or columns.len != parameters.len) return p.refuseWith(refused);
        for (columns, parameters) |column, k| p.compare(.{ .column = column }, .{ .parameter = k });
        return .{ .after = .{ .columns = columns, .parameters = parameters } };
    }
};

fn readsAssigned(comptime read: []const Column, comptime table: []const u8, comptime assigned: []const []const u8) ?[]const u8 {
    for (read) |column| {
        if (column.table) |qualifier| if (!std.mem.eql(u8, qualifier, table)) continue;
        for (assigned) |name| if (std.mem.eql(u8, name, column.name)) return name;
    }
    return null;
}

const row_value_message = "rsql: a row value is outside the grammar; write a keyset as an rsql.Page, with @after";

fn fieldCount(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

fn sessionFields(comptime Args: type) []const []const u8 {
    comptime {
        var fields: []const []const u8 = &.{};
        const info = @typeInfo(Args).@"struct";
        for (info.field_names, info.field_types) |name, Field| if (Field == SessionHead) {
            fields = fields ++ .{name};
        };
        return fields;
    }
}

fn compoundError(comptime kind: StatementKind, comptime parsed: Parsed, comptime compound: bool) ?[]const u8 {
    if (parsed.compounds == 0) return if (compound) "rsql: .compound = true, but the text has no compound SELECT" else null;
    if (kind == .write) return "rsql: a write holds no compound SELECT";
    return if (compound) null else "rsql: a read with a compound SELECT declares .compound = true";
}

fn parameterError(comptime uses: [max_parameters]usize, comptime Args: type) ?[]const u8 {
    const arguments = fieldCount(Args);
    var highest: usize = 0;
    for (uses, 1..) |count, number| {
        if (count != 0) highest = number;
    }
    if (highest != arguments) return std.fmt.comptimePrint("rsql: Args has {d} fields but the text binds up to ?{d}", .{ arguments, highest });
    for (uses[0..highest], 1..) |count, number| if (count == 0) return std.fmt.comptimePrint("rsql: ?{d} is never used", .{number});
    return null;
}

fn readSessionError(comptime parsed: Parsed, comptime Args: type) ?[]const u8 {
    if (sessionFields(Args).len != 0 or parsed.sessions.len != 0) return "rsql: a read binds no SessionHead; it names a Session by its reference text";
    return null;
}

fn rowError(comptime core: Core, comptime Row: type) ?[]const u8 {
    comptime {
        var expected: []const []const u8 = &.{};
        var heads: usize = 0;
        const info = @typeInfo(Row).@"struct";
        for (info.field_names, info.field_types) |name, Field| {
            if (Field == SessionHead) {
                heads += 1;
                expected = expected ++ session_head_names;
            } else expected = expected ++ .{name};
        }
        if (heads > 1) return "rsql: a Row holds at most one SessionHead";
        if (core.results.len != expected.len) return std.fmt.comptimePrint("rsql: the text selects {d} columns but Row has {d}", .{ core.results.len, expected.len });
        for (core.results, expected, 1..) |result, field, number| {
            const name = result.alias orelse switch (result.value) {
                .column => |column| column.name,
                else => return std.fmt.comptimePrint("rsql: name column {d} with AS", .{number}),
            };
            if (!std.mem.eql(u8, name, field)) return std.fmt.comptimePrint("rsql: column {d} is {s} but Row's field is {s}", .{ number, name, field });
        }
        return null;
    }
}

fn sessionError(comptime parsed: Parsed, comptime Args: type) ?[]const u8 {
    comptime {
        const table = switch (parsed.statement) {
            .select => unreachable,
            inline else => |written| written.table,
        };
        if (rowSource(parsed.statement, parsed.queries) != null) {
            if (parsed.statement == .insert and schema.ownerOf(table) == .interned) return null;
            if (!writesByKey(parsed)) return "rsql: a set write pins its owning Session to @rows.session";
            if (parsed.statement == .update) for (parsed.statement.update.assigned) |name| {
                if (std.mem.eql(u8, name, "session_ref")) return "rsql: a set update cannot move a Session";
            };
            return null;
        }
        const fields = @typeInfo(Args).@"struct".field_types;
        const heads = sessionFields(Args).len;
        if (!schema.carriesSessions(table)) {
            if (parsed.sessions.len != 0) return "rsql: " ++ table ++ " carries no Sessions; write no @session";
            if (heads != 0) return "rsql: " ++ table ++ " carries no Sessions; bind no SessionHead";
            return null;
        }
        const named = distinct(parsed.sessions);
        const sessionless = named.len == 0 and parsed.statement == .insert and parsed.statement.insert.values == .row and schema.isNullable(table, "session_ref");
        if ((named.len == 0 and !sessionless) or named.len > 1) return "rsql: a write to " ++ table ++ " names its Session exactly once, as @session(?k)";
        for (named) |k| {
            if (k > fields.len or fields[k - 1] != SessionHead or heads != 1) return "rsql: @session(?k) binds the one SessionHead field of Args";
            if (parsed.uses[k - 1] != occurrences(parsed.sessions, k)) return "rsql: the SessionHead ?k binds is used only in @session(?k)";
        }
        if (heads != named.len) return "rsql: every SessionHead of Args is bound by its own @session(?k)";
        const refs = tableRefs(parsed.queries);
        const tied = tiedRefs(parsed.queries, null);
        const misplaced = "rsql: an UPDATE or DELETE names its Session as the conjunct session_ref=@session(?k) of its WHERE";
        const refusal: ?[]const u8 = switch (parsed.statement) {
            .select => unreachable,
            .insert => |insert| switch (insert.values) {
                .row => |row| insertSessionError(table, insert.columns, row, named.len),
                .select => |select| copy: {
                    if (schema.isNullable(table, "session_ref"))
                        break :copy "rsql: an INSERT ... SELECT copies one Session's row; " ++ table ++ " names its Sessions otherwise";
                    const at = (sessionSlot(insert.columns, "session_ref") catch break :copy copied_message) orelse break :copy copied_message;
                    break :copy copyError(parsed.queries, select, at, insert.columns.len);
                },
            },
            .update => |update| update: {
                for (update.assigned) |name| if (std.mem.eql(u8, name, "session_ref")) break :update misplaced;
                break :update if (tied[refIndex(refs, .{ .query = queryAt(parsed.queries, update.query), .source = 0 })]) null else misplaced;
            },
            .delete => |delete| if (tied[refIndex(refs, .{ .query = queryAt(parsed.queries, delete.query), .source = 0 })]) null else misplaced,
        };
        if (refusal) |message| return message;
        for (refs, tied) |ref, done| {
            const source = parsed.queries[ref.query].sources[ref.source];
            if (!done and schema.carriesSessions(source.table)) return untiedMessage(source.table, source.alias);
        }
        return null;
    }
}

fn distinct(comptime markers: []const usize) []const usize {
    comptime {
        var named: []const usize = &.{};
        for (markers) |k| if (occurrences(named, k) == 0) {
            named = named ++ .{k};
        };
        return named;
    }
}

fn occurrences(comptime markers: []const usize, comptime k: usize) usize {
    var count: usize = 0;
    for (markers) |each| count += @intFromBool(each == k);
    return count;
}

fn untiedMessage(comptime table: []const u8, comptime alias: []const u8) []const u8 {
    comptime {
        const column = "session_ref";
        const named = if (std.mem.eql(u8, alias, table)) table else table ++ " " ++ alias;
        return "rsql: a write ties every table it reads to its Session; " ++ named ++ " needs, in its own query, the conjunct " ++
            alias ++ "." ++ column ++ "=@session(?k) or " ++ alias ++ "." ++ column ++ " equal to a tied table's Session column";
    }
}

fn sessionSlot(comptime listed: []const []const u8, comptime column: []const u8) error{Twice}!?usize {
    var slot: ?usize = null;
    for (listed, 0..) |name, index| if (std.mem.eql(u8, name, column)) {
        if (slot != null) return error.Twice;
        slot = index;
    };
    return slot;
}

fn insertSessionError(
    comptime table: []const u8,
    comptime listed: []const []const u8,
    comptime row: []const Expr,
    comptime heads: usize,
) ?[]const u8 {
    comptime {
        if (row.len != listed.len) return "rsql: an INSERT gives one value per column";
        const inserted = "rsql: an INSERT names its Session as the session_ref value of its VALUES row";
        var placed: usize = 0;
        const slot = sessionSlot(listed, "session_ref") catch return inserted;
        if (slot) |at| switch (row[at]) {
            .session => placed = 1,
            .constant => |text| if (!std.ascii.eqlIgnoreCase(text, "NULL") or !schema.isNullable(table, "session_ref")) return inserted,
            else => return inserted,
        } else if (!schema.isNullable(table, "session_ref")) return inserted;
        if (placed != heads) return "rsql: an INSERT gives each SessionHead as a Session column's value";
        return null;
    }
}

const copied_message = "rsql: an INSERT ... SELECT copies session_ref as the session_ref column of a table its SELECT reads";

fn copyError(comptime queries: []const Query, comptime select: Select, comptime column: usize, comptime columns: usize) ?[]const u8 {
    const core = select.first;
    if (core.results.len != columns) return "rsql: an INSERT gives one value per column";
    const value = core.results[column].value;
    if (value != .column or !std.mem.eql(u8, value.column.name, "session_ref")) return copied_message;
    const at = queryAt(queries, core.query);
    const ref = resolve(queries, at, value.column) orelse return copied_message;
    const source = queries[ref.query].sources[ref.source];
    if (source.defined or !schema.carriesSessions(source.table)) return copied_message;
    return null;
}

const Ref = struct { query: usize, source: usize };

fn tableRefs(comptime queries: []const Query) []const Ref {
    comptime {
        var refs: []const Ref = &.{};
        for (queries, 0..) |query, q| for (query.sources, 0..) |source, s| {
            if (!source.defined) refs = refs ++ .{Ref{ .query = q, .source = s }};
        };
        return refs;
    }
}

fn refIndex(comptime refs: []const Ref, comptime ref: Ref) usize {
    for (refs, 0..) |each, index| if (each.query == ref.query and each.source == ref.source) return index;
    unreachable;
}

fn queryAt(comptime queries: []const Query, comptime id: usize) usize {
    for (queries, 0..) |query, index| if (query.id == id) return index;
    unreachable;
}

fn resolve(comptime queries: []const Query, comptime q: usize, comptime column: Column) ?Ref {
    const qualifier = column.table orelse return if (queries[q].sources.len == 1) .{ .query = q, .source = 0 } else null;
    var at: ?usize = q;
    while (at) |index| {
        for (queries[index].sources, 0..) |source, s| if (std.mem.eql(u8, source.alias, qualifier)) return .{ .query = index, .source = s };
        at = if (queries[index].parent) |parent| queryAt(queries, parent) else null;
    }
    return null;
}

fn tiedRefs(comptime queries: []const Query, comptime seed: ?usize) []const bool {
    comptime {
        @setEvalBranchQuota(1_000_000);
        return ownerTies(queries, tableRefs(queries), seed).pinned;
    }
}

fn conjuncts(comptime condition: Expr) []const Expr {
    return if (condition == .conjunction) condition.conjunction else &[1]Expr{condition};
}

fn returnsOneRow(comptime select: Select) bool {
    comptime {
        if (select.compound) return false;
        return select.limit_one or select.first.sources.len == 0 or pinsOneRow(select.first, null);
    }
}

fn pinsOneRow(comptime core: anytype, comptime fixed_source: ?usize) bool {
    return pinsByKey(core, fixed_source, null) != null;
}

fn rangeBindings(comptime core: Core) ?[]const BoundColumn {
    if (!core.ordered or core.sources.len < 2) return null;
    for (core.sources) |source| if (source.defined or source.index != null or source.join == .left or source.join == .cross) return null;
    const where = core.where orelse return null;
    for (conjuncts(where)) |term| {
        if (term != .integer_range) continue;
        if (pinsByKey(core, null, term.integer_range)) |keys| return keys;
    }
    return null;
}

fn integerEquality(comptime term: Expr, comptime sources: []const Source) bool {
    for (term.equality.*) |side| {
        if (side == .parameter) continue;
        if (side != .column) return false;
        const alias = side.column.table orelse return false;
        for (sources) |source| {
            if (!std.mem.eql(u8, source.alias, alias)) continue;
            const field = schemaColumn(source.table, side.column.name) orelse return false;
            if (field.type != .int) return false;
            break;
        } else return false;
    }
    return true;
}

fn pinsByKey(comptime core: anytype, comptime fixed_source: ?usize, comptime range: ?Column) ?[]const BoundColumn {
    comptime {
        @setEvalBranchQuota(100_000);
        const Term = struct { condition: Expr, only: ?usize };
        var terms: []const Term = &.{};
        for (core.sources, 0..) |source, index| if (source.on) |on| {
            for (conjuncts(on)) |condition| terms = terms ++ .{Term{ .condition = condition, .only = if (source.join == .left) index else null }};
        };
        if (core.where) |where| for (conjuncts(where)) |condition| {
            terms = terms ++ .{Term{ .condition = condition, .only = null }};
        };
        var pinned: [core.sources.len]bool = @splat(false);
        if (fixed_source) |fixed| pinned[fixed] = true;
        var bindings: []const BoundColumn = &.{};
        var used_range = false;
        var changed = true;
        while (changed) {
            changed = false;
            for (core.sources, &pinned, 0..) |source, *done, index| {
                if (done.* or source.defined) continue;
                done.* = for (schema.keys(source.table)) |key| {
                    var candidate = bindings;
                    const all = for (key, 0..) |column, position| {
                        const fixed = for (terms) |term| {
                            if (term.only != null and term.only.? != index) continue;
                            if (!fixes(term.condition, core.sources, &pinned, index, column)) continue;
                            if (range == null) break true;
                            if (!integerEquality(term.condition, core.sources)) continue;
                            for (term.condition.equality.*) |side| if (side == .parameter) {
                                candidate = candidate ++ .{BoundColumn{ .arg = side.parameter, .table = source.table, .column = column }};
                            };
                            break true;
                        } else false;
                        if (fixed) continue;
                        if (range == null or used_range or key.len < 2 or position + 1 != key.len) break false;
                        if (!names(.{ .column = range.? }, core.sources, index, column)) break false;
                        const field = schemaColumn(source.table, column) orelse break false;
                        if (field.type != .int) break false;
                        used_range = true;
                    } else true;
                    if (all) {
                        bindings = candidate;
                        break true;
                    }
                } else false;
                if (range != null and !done.*) return null;
                changed = changed or done.*;
            }
        }
        if (range != null and !used_range) return null;
        for (pinned) |done| if (!done) return null;
        return bindings;
    }
}

fn limitedValue(comptime tokens: []const Token, comptime local: []const Source, comptime columns: []const Column) Expr {
    var ordered = false;
    for (tokens) |token| {
        if (token.kind == .marker and !isIndexHint(token.text[1..]) and !std.mem.eql(u8, token.text, "@range_eq")) return .other;
        if (token.is("ORDER")) ordered = true;
    }
    if (!ordered) return .other;
    var outer: []const Column = &.{};
    for (columns) |column| {
        const alias = column.table orelse return .other;
        for (local) |source| {
            if (std.mem.eql(u8, source.alias, alias)) break;
        } else outer = outer ++ .{column};
    }
    return .{ .scalar_inputs = outer };
}

fn pinnedColumn(comptime other: Column, comptime sources: []const Source, comptime pinned: []const bool, comptime index: usize) bool {
    for (sources, pinned, 0..) |source, done, at| {
        if (done and at != index and other.table != null and std.mem.eql(u8, other.table.?, source.alias)) return true;
    }
    return false;
}

fn fixes(comptime condition: Expr, comptime sources: []const Source, comptime pinned: []const bool, comptime index: usize, comptime column: []const u8) bool {
    if (condition != .equality) return false;
    const sides = condition.equality.*;
    for (sides, 0..) |side, which| {
        if (!names(side, sources, index, column)) continue;
        switch (sides[1 - which]) {
            .parameter, .session, .constant => return true,
            .column => |other| return pinnedColumn(other, sources, pinned, index),
            .scalar_inputs => |outer| {
                for (outer) |other| if (!pinnedColumn(other, sources, pinned, index)) return false;
                return true;
            },
            else => {},
        }
    }
    return false;
}

fn names(comptime side: Expr, comptime sources: []const Source, comptime index: usize, comptime column: []const u8) bool {
    if (side != .column or !std.mem.eql(u8, side.column.name, column)) return false;
    return if (side.column.table) |table| std.mem.eql(u8, table, sources[index].alias) else sources.len == 1;
}

fn renderStatement(comptime sql: []const u8, comptime Args: type) [:0]const u8 {
    comptime {
        @setEvalBranchQuota(200 * sql.len + 10_000 + schema.objects_quota);
        var pieces: [3 * std.mem.countScalar(u8, sql, '@') + 1][]const u8 = undefined;
        var count: usize = 0;
        var start: usize = 0;
        var index: usize = 0;
        while (index < sql.len) {
            if (sql[index] == '\'') {
                index = literalEnd(sql, index);
                continue;
            }
            if (sql[index] != '@') {
                index += 1;
                continue;
            }
            const name_end = wordEnd(sql, index + 1);
            const name = sql[index + 1 .. name_end];
            if (std.mem.eql(u8, name, "ordered")) {
                pieces[count] = sql[start..index];
                count += 1;
                index = name_end;
                start = index;
                continue;
            }
            if (std.mem.eql(u8, name, "now")) {
                pieces[count..][0..2].* = .{ sql[start..index], std.fmt.comptimePrint("?{d}", .{fieldCount(Args) + 1}) };
                count += 2;
                index = name_end;
                start = index;
                continue;
            }
            if (std.mem.eql(u8, name, "rows")) {
                const close = closingParenthesis(sql, name_end);
                const relation = rowMarkerWithInput(Args, arg_a, insertWithCte(tokenize(sql))).?.sqlite;
                const slot = std.mem.indexOfScalar(u8, relation, arg_a[0]).?;
                pieces[count..][0..2].* = .{ sql[start..index], relation[0..slot] ++ sql[name_end + 1 .. close] ++ relation[slot + 1 ..] };
                count += 2;
                index = close + 1;
                start = index;
                continue;
            }
            if (!isIndexHint(name) and !std.mem.eql(u8, name, "session")) {
                index = name_end;
                continue;
            }
            if (name_end >= sql.len or sql[name_end] != '(') @compileError("rsql: @" ++ name ++ " needs its argument in parentheses: " ++ sql);
            const close = closingParenthesis(sql, name_end);
            const argument = std.mem.trim(u8, sql[name_end + 1 .. close], " \n");
            if (isMysqlKeyHint(name)) {
                pieces[count] = sql[start..index];
                count += 1;
            } else if (isIndexHint(name)) {
                if (!schema.hasIndex(argument)) @compileError("rsql: no index named " ++ argument ++ " in the schema: " ++ sql);
                pieces[count..][0..3].* = .{ sql[start..index], "INDEXED BY ", argument };
                count += 3;
            } else {
                pieces[count..][0..2].* = .{ sql[start..index], argument };
                count += 2;
            }
            index = close + 1;
            start = index;
        }
        pieces[count] = sql[start..];
        count += 1;
        const text = renderSqlite(joinPieces(pieces[0..count])) ++ "\x00";
        return text[0 .. text.len - 1 :0];
    }
}

fn renderSqlite(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100 * text.len + 1000);
        var pieces: [2 * std.mem.countScalar(u8, text, '@') + 1][]const u8 = undefined;
        var count: usize = 0;
        var start: usize = 0;
        var index: usize = 0;
        while (index < text.len) {
            if (text[index] == '\'') {
                index = literalEnd(text, index);
                continue;
            }
            if (text[index] != '@') {
                index += 1;
                continue;
            }
            pieces[count] = text[start..index];
            count += 1;
            const name_end = wordEnd(text, index + 1);
            const name = text[index + 1 .. name_end];
            if (name_end >= text.len or text[name_end] != '(') @compileError("rsql: @" ++ name ++ " needs arguments in parentheses: " ++ text);
            const close = closingParenthesis(text, name_end);
            const arguments = splitArguments(text[name_end + 1 .. close]);
            pieces[count] = marker(name, arguments, text);
            count += 1;
            index = close + 1;
            start = index;
        }
        pieces[count] = text[start..];
        count += 1;
        return joinPieces(pieces[0..count]);
    }
}

const ExpressionMarker = struct { name: []const u8, arity: usize, sqlite: []const u8, mysql: []const u8 };
const arg_a = "\x01";
const arg_b = "\x02";
const arg_set = "\x03";
const served_slots = "\x04";
const admits_slots = "\x05";
const catalog_slot = "\x06";
pub const CatalogBinding = RowListOf(struct {
    route_name: RowText(connection.max_name_bytes),
    catalog_key: RowText(statement_inputs.max_provider_bytes),
}, 1);
const expression_markers = [_]ExpressionMarker{
    .{ .name = "operand", .arity = 2, .sqlite = arg_b, .mysql = arg_b },
    .{ .name = "concat", .arity = 2, .sqlite = "((" ++ arg_a ++ ")||(" ++ arg_b ++ "))", .mysql = "CONCAT(" ++ arg_a ++ "," ++ arg_b ++ ")" },
    .{ .name = "bytes", .arity = 1, .sqlite = "CAST(" ++ arg_a ++ " AS BLOB)", .mysql = "CAST(" ++ arg_a ++ " AS BINARY)" },
    .{ .name = "octets", .arity = 1, .sqlite = "length(CAST(" ++ arg_a ++ " AS BLOB))", .mysql = "OCTET_LENGTH(" ++ arg_a ++ ")" },
    .{
        .name = "charset",
        .arity = 2,
        .sqlite = "(" ++ arg_a ++ " NOT GLOB '*[^" ++ arg_set ++ "]*' AND length(" ++ arg_a ++ ")=length(CAST(" ++ arg_a ++ " AS BLOB)))",
        .mysql = "(NOT REGEXP_LIKE(CONVERT(" ++ arg_a ++ " USING utf8mb4),'[^" ++ arg_set ++ "]','c'))",
    },
    .{ .name = "initial", .arity = 2, .sqlite = arg_a ++ " GLOB '[" ++ arg_set ++ "]*'", .mysql = "REGEXP_LIKE(CONVERT(" ++ arg_a ++ " USING utf8mb4),'^[" ++ arg_set ++ "]','c')" },
    // MySQL: 8.4 chooses a prefix lookup for equality in a join. IN lets it plan the remaining index range for each outer row.
    .{ .name = "range_eq", .arity = 2, .sqlite = "(" ++ arg_a ++ "=" ++ arg_b ++ ")", .mysql = "(" ++ arg_a ++ " IN (" ++ arg_b ++ "," ++ arg_b ++ "))" },
    .{ .name = "same", .arity = 2, .sqlite = "(" ++ arg_a ++ " IS " ++ arg_b ++ ")", .mysql = "(" ++ arg_a ++ " <=> " ++ arg_b ++ ")" },
    .{ .name = "distinct", .arity = 2, .sqlite = "(" ++ arg_a ++ " IS NOT " ++ arg_b ++ ")", .mysql = "(NOT (" ++ arg_a ++ " <=> " ++ arg_b ++ "))" },
    .{ .name = "count_where", .arity = 1, .sqlite = "count(*) FILTER (WHERE " ++ arg_a ++ ")", .mysql = "count(CASE WHEN " ++ arg_a ++ " THEN 1 END)" },
    .{ .name = "max_where", .arity = 2, .sqlite = "max(" ++ arg_a ++ ") FILTER (WHERE " ++ arg_b ++ ")", .mysql = "max(CASE WHEN " ++ arg_b ++ " THEN " ++ arg_a ++ " END)" },
    .{ .name = "list", .arity = 1, .sqlite = "group_concat(" ++ arg_a ++ ",',')", .mysql = "GROUP_CONCAT(" ++ arg_a ++ " SEPARATOR ',')" },
    .{ .name = "json_list", .arity = 2, .sqlite = "json_group_array(" ++ arg_a ++ " ORDER BY " ++ arg_b ++ ")", .mysql = "CAST(CONCAT('[',GROUP_CONCAT(JSON_QUOTE(CONVERT(" ++ arg_a ++ " USING utf8mb4)) ORDER BY " ++ arg_b ++ " SEPARATOR ','),']') AS JSON)" },
    .{ .name = "json", .arity = 1, .sqlite = "json(" ++ arg_a ++ ")", .mysql = "CAST(" ++ arg_a ++ " AS JSON)" },
    .{
        .name = "keys",
        .arity = 1,
        .sqlite = "(SELECT json_extract(value,'$[0]') AS id,json_extract(value,'$[1]') AS session FROM json_each(" ++ arg_a ++ "))",
        .mysql = "JSON_TABLE(CONVERT(" ++ arg_a ++ " USING utf8mb4),'$[*]' COLUMNS(id BIGINT UNSIGNED PATH '$[0]',session VARBINARY(64) PATH '$[1]'))",
    },
    .{ .name = "json_int", .arity = 2, .sqlite = "json_extract(" ++ arg_a ++ "," ++ arg_b ++ ")", .mysql = "JSON_VALUE(" ++ arg_a ++ "," ++ arg_b ++ " RETURNING UNSIGNED)" },
    .{ .name = "json_length", .arity = 2, .sqlite = "json_array_length(" ++ arg_a ++ "," ++ arg_b ++ ")", .mysql = "JSON_LENGTH(" ++ arg_a ++ "," ++ arg_b ++ ")" },
    .{ .name = "served", .arity = 1, .sqlite = "rui_served(" ++ arg_a ++ ")", .mysql = "(" ++ arg_a ++ " IN (" ++ served_slots ++ "))" },
    .{ .name = "admits", .arity = 1, .sqlite = "rui_admits(" ++ arg_a ++ ")", .mysql = "(" ++ arg_a ++ " IN (" ++ admits_slots ++ "))" },
    .{
        .name = "catalog_provider",
        .arity = 1,
        .sqlite = "rui_catalog_provider(" ++ arg_a ++ ")",
        .mysql = "(SELECT routes.catalog_key FROM " ++ rowMarkerWithInput(CatalogBinding, catalog_slot, false).?.mysql ++ " routes WHERE routes.route_name=" ++ arg_a ++ " LIMIT 1)",
    },
    .{
        .name = "payload",
        .arity = 1,
        .sqlite = arg_a ++ ".payload",
        .mysql = "CASE WHEN " ++ arg_a ++ ".content_id IS NOT NULL THEN coalesce(" ++ arg_a ++ ".head,X'') END",
    },
};

fn expressionMarker(comptime name: []const u8) ?ExpressionMarker {
    for (expression_markers) |each| if (std.mem.eql(u8, each.name, name)) return each;
    return null;
}

fn marker(comptime name: []const u8, comptime arguments: []const []const u8, comptime text: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "after")) return renderAfterSqlite(arguments, text);
    if (std.mem.eql(u8, name, "in_index")) {
        if (comptime inIndexRefusal(arguments[1])) |message| @compileError(message ++ ": " ++ text);
        const index = comptime schema.partialIndex(arguments[1]).?;
        return "(" ++ qualify(arguments[0], index.table, index.where.?) ++ ")";
    }
    const kind = expressionMarker(name) orelse @compileError("rsql: unknown marker @" ++ name ++ ": " ++ text);
    if (arguments.len != kind.arity) @compileError("rsql: @" ++ name ++ " takes " ++ std.fmt.comptimePrint("{d}", .{kind.arity}) ++ " arguments: " ++ text);
    var pieces: [2 * kind.sqlite.len + 1][]const u8 = undefined;
    var count: usize = 0;
    var from: usize = 0;
    for (kind.sqlite, 0..) |byte, index| {
        if (byte > arg_set[0]) continue;
        pieces[count..][0..2].* = .{ kind.sqlite[from..index], switch (byte) {
            arg_a[0] => renderSqlite(arguments[0]),
            arg_b[0] => renderSqlite(arguments[1]),
            arg_set[0] => characterSet(arguments[1], text),
            else => unreachable,
        } };
        count += 2;
        from = index + 1;
    }
    pieces[count] = kind.sqlite[from..];
    count += 1;
    return joinPieces(pieces[0..count]);
}

fn joinPieces(comptime pieces: []const []const u8) []const u8 {
    comptime {
        return switch (pieces.len) {
            0 => "",
            1 => pieces[0],
            else => joinPieces(pieces[0 .. pieces.len / 2]) ++ joinPieces(pieces[pieces.len / 2 ..]),
        };
    }
}

fn ComptimeList(comptime T: type) type {
    return struct {
        storage: []T = &.{},
        len: usize = 0,

        fn append(list: *@This(), item: T) void {
            if (list.len == list.storage.len) {
                var grown: [@max(8, 2 * list.storage.len)]T = undefined;
                @memcpy(grown[0..list.len], list.storage);
                list.storage = &grown;
            }
            list.storage[list.len] = item;
            list.len += 1;
        }

        fn items(list: *const @This()) []const T {
            return list.storage[0..list.len];
        }

        fn finish(list: *const @This()) []const T {
            const final = list.storage[0..list.len].*;
            return &final;
        }
    };
}

pub const Slot = union(enum) {
    argument: usize,
    exact: usize,
    now,
    served: usize,
    admits: usize,
    catalog_providers,
};

pub const Template = struct {
    parts: []const []const u8,
    slots: []const Slot,

    fn suffix(comptime template: Template, comptime clause: []const u8) Template {
        const last = template.parts.len - 1;
        return .{ .parts = template.parts[0..last] ++ .{template.parts[last] ++ clause}, .slots = template.slots };
    }

    pub fn prepared(comptime template: Template) [:0]const u8 {
        comptime {
            var pieces: [2 * template.parts.len][]const u8 = undefined;
            for (template.parts, 0..) |part, index| pieces[2 * index ..][0..2].* = .{ if (index == 0) "" else "?", part };
            const text = joinPieces(&pieces);
            const terminated = text ++ "\x00";
            return terminated[0..text.len :0];
        }
    }
};

pub const MysqlRendering = union(enum) { refused: []const u8, rendered: Template };

fn mysqlTemplate(comptime text: []const u8) Template {
    return typedTemplate(text, @splat(.unknown), void);
}

fn typedTemplate(comptime text: []const u8, comptime roles: Roles, comptime Args: type) Template {
    return switch (comptime renderMysqlWithRoles(text, roles, rowMarker(Args))) {
        .refused => |message| @compileError(message ++ ": " ++ text),
        .rendered => |template| template,
    };
}

pub fn mysqlRendering(comptime text: []const u8) MysqlRendering {
    return renderMysqlWithRoles(text, @splat(.unknown), null);
}

fn renderMysqlWithRoles(comptime text: []const u8, comptime roles: Roles, comptime rows: ?ExpressionMarker) MysqlRendering {
    comptime {
        @setEvalBranchQuota(200 * text.len + 10_000);
        if (portabilityError(text, reserved_names_checked)) |message| return .{ .refused = message };
        const tokens = tokenize(text);
        const skips = switch (insertSkips(.mysql, tokens)) {
            .refused => |message| return .{ .refused = message },
            .skips => |found| found,
        };
        var renderer: MysqlRenderer = .{ .roles = roles, .rows = rows, .text = text, .tokens = tokens, .skips = skips };
        if (rows != null and tokens[0].is("UPDATE")) {
            const from = for (tokens, 0..) |token, i| {
                if (token.is("FROM") and i + 1 < tokens.len and std.mem.eql(u8, tokens[i + 1].text, "@rows")) break i;
            } else return .{ .refused = "an @rows update joins its list" };
            const where = for (tokens[from..], from..) |token, i| {
                if (token.is("WHERE")) break i;
            } else return .{ .refused = "an @rows update names its key" };
            const hinted = tokens[2].kind == .marker and isIndexHint(tokens[2].text[1..]);
            const hint_end: usize = if (hinted) (closingToken(tokens, 3, from) orelse return .{ .refused = "rsql: @index needs its arguments in parentheses" }) + 1 else 2;
            renderer.emit("UPDATE ");
            renderer.range(from + 1, where) catch return .{ .refused = renderer.message };
            renderer.emit(" STRAIGHT_JOIN " ++ tokens[1].text);
            if (hinted) {
                renderer.emit(" ");
                renderer.range(2, hint_end) catch return .{ .refused = renderer.message };
            }
            renderer.emit(" ON ");
            renderer.range(where + 1, tokens.len) catch return .{ .refused = renderer.message };
            renderer.emit(" ");
            var depth: usize = 0;
            var start: usize = hint_end;
            for (tokens[hint_end..from], hint_end..) |token, i| {
                if (token.isSymbol("(")) depth += 1;
                if (token.isSymbol(")")) depth -= 1;
                const target = depth == 0 and token.kind == .word and (tokens[i - 1].is("SET") or tokens[i - 1].isSymbol(",")) and tokens[i + 1].isSymbol("=");
                if (!target) continue;
                renderer.range(start, i) catch return .{ .refused = renderer.message };
                renderer.emit(" " ++ tokens[1].text ++ ".");
                start = i;
            }
            renderer.range(start, from) catch return .{ .refused = renderer.message };
        } else renderer.range(0, tokens.len) catch return .{ .refused = renderer.message };
        renderer.endPart();
        return .{ .rendered = .{ .parts = renderer.parts.finish(), .slots = renderer.slots.finish() } };
    }
}

const functions = [_]struct { name: []const u8, arguments: ?usize, mysql: []const u8, leading: []const u8 = "" }{
    .{ .name = "abs", .arguments = 1, .mysql = "abs" },
    .{ .name = "coalesce", .arguments = null, .mysql = "coalesce" },
    .{ .name = "count", .arguments = 1, .mysql = "count" },
    .{ .name = "json_object", .arguments = null, .mysql = "JSON_OBJECT" },
    .{ .name = "length", .arguments = 1, .mysql = "length" },
    .{ .name = "max", .arguments = 1, .mysql = "max" },
    .{ .name = "max", .arguments = 2, .mysql = "GREATEST" },
    .{ .name = "min", .arguments = 1, .mysql = "min" },
    .{ .name = "min", .arguments = 2, .mysql = "LEAST" },
    .{ .name = "nullif", .arguments = 2, .mysql = "NULLIF" },
    .{ .name = "row_number", .arguments = 0, .mysql = "row_number" },
    .{ .name = "sum", .arguments = 1, .mysql = "sum" },
    .{ .name = "substr", .arguments = 3, .mysql = "SUBSTRING" },
    .{ .name = "zeroblob", .arguments = 1, .mysql = "REPEAT", .leading = "X'00'," },
};

const Function = @typeInfo(@TypeOf(functions)).array.child;

fn knownFunction(comptime name: []const u8, comptime count: usize) ?Function {
    for (functions) |function| {
        if (!std.ascii.eqlIgnoreCase(function.name, name)) continue;
        if (function.arguments) |arguments| if (arguments != count) continue;
        return function;
    }
    return null;
}

fn functionMessage(comptime name: []const u8, comptime count: usize) []const u8 {
    return std.fmt.comptimePrint("rsql: no function {s} of {d} arguments; Rui SQL calls only `functions`", .{ name, count });
}

const cast_message = "rsql: CAST converts differently on each engine";
const length_message = "rsql: length() counts characters of text on SQLite and bytes on MySQL; write @octets(x)";

pub fn expressionError(comptime text: []const u8, comptime bytes_columns: []const []const u8) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(1000 * text.len + 20_000);
        if (portabilityError(text, reserved_names_checked)) |message| return message;
        var p: Parser = .{ .tokens = tokenize(text), .bytes_columns = bytes_columns };
        _ = p.expr() catch return p.message;
        if (p.peek().kind != .end) return switch (p.refuse("the end")) {
            error.Refused => p.message,
        };
        return null;
    }
}

fn insertSkips(comptime dialect: Dialect, comptime tokens: []const Token) union(enum) { refused: []const u8, skips: []const [2]usize } {
    comptime {
        if (tokens.len < 4 or !tokens[0].is("INSERT") or !tokens[1].is("INTO") or !tokens[3].isSymbol("(")) return .{ .skips = &.{} };
        const close = closingToken(tokens, 3, tokens.len) orelse return .{ .skips = &.{} };
        const columns = argumentRanges(tokens, 3, close);
        var lacked: []const usize = &.{};
        for (columns, 0..) |column, position| {
            if (column[1] == column[0] + 1 and schema.lacks(dialect, tokens[2].text, tokens[column[0]].text)) lacked = lacked ++ .{position};
        }
        if (lacked.len == 0) return .{ .skips = &.{} };
        const refused = "rsql: an INSERT with engine-specific columns uses VALUES or SELECT from @rows";
        if (close + 2 >= tokens.len) return .{ .refused = refused };
        const values = if (tokens[close + 1].is("SELECT")) selected: {
            for (tokens[close + 2 ..], close + 2..) |token, i| {
                if (token.is("FROM") and i + 1 < tokens.len and std.mem.eql(u8, tokens[i + 1].text, "@rows"))
                    break :selected argumentRanges(tokens, close + 1, i);
            }
            return .{ .refused = refused };
        } else row: {
            if (!tokens[close + 1].is("VALUES") or !tokens[close + 2].isSymbol("(")) return .{ .refused = refused };
            const values_close = closingToken(tokens, close + 2, tokens.len) orelse return .{ .refused = refused };
            if (values_close != tokens.len - 1) return .{ .refused = refused };
            break :row argumentRanges(tokens, close + 2, values_close);
        };
        if (values.len != columns.len) return .{ .refused = refused };
        if (lacked[0] == 0) return .{ .refused = "rsql: an INSERT's first column is on every engine" };
        var skips: []const [2]usize = &.{};
        for ([_][]const [2]usize{ columns, values }) |ranges| for (lacked) |position| {
            skips = skips ++ .{[2]usize{ ranges[position][0] - 1, ranges[position][1] }};
        };
        return .{ .skips = skips };
    }
}

fn inIndexRefusal(comptime name: []const u8) ?[]const u8 {
    comptime {
        if (schema.partialIndex(name) == null) return "rsql: @in_index names no partial index " ++ name;
        return null;
    }
}

fn inIndexMysql(comptime alias: []const u8, comptime index: schema.Index) []const u8 {
    var predicate: []const u8 = "";
    for (index.mysql_fixed) |fixed| {
        const test_value = if (fixed.value) |value| std.fmt.comptimePrint("={d}", .{value}) else " IS NULL";
        predicate = predicate ++ alias ++ "." ++ fixed.column ++ test_value ++ " AND ";
    }
    return "(" ++ predicate ++ render(.mysql, qualify(alias, index.table, index.where.?)) ++ ")";
}

const MysqlRenderer = struct {
    rows: ?ExpressionMarker,
    roles: Roles,
    text: []const u8,
    tokens: []const Token,
    skips: []const [2]usize = &.{},
    current: ComptimeList([]const u8) = .{},
    parts: ComptimeList([]const u8) = .{},
    slots: ComptimeList(Slot) = .{},
    message: []const u8 = "",

    fn emit(r: *MysqlRenderer, text: []const u8) void {
        if (text.len != 0) r.current.append(text);
    }

    fn endPart(r: *MysqlRenderer) void {
        r.parts.append(joinPieces(r.current.items()));
        r.current.len = 0;
    }

    fn slot(r: *MysqlRenderer, which: Slot) void {
        r.endPart();
        r.slots.append(which);
    }

    fn refuse(r: *MysqlRenderer, message: []const u8) error{Refused} {
        r.message = message;
        return error.Refused;
    }

    fn skipped(r: *const MysqlRenderer, at: usize) ?usize {
        for (r.skips) |skip| if (skip[0] == at) return skip[1];
        return null;
    }

    fn range(r: *MysqlRenderer, from: usize, to: usize) Refused!void {
        var at = from;
        while (at < to) {
            if (r.skipped(at)) |end| {
                at = end;
                continue;
            }
            if (at > from) {
                const previous = r.tokens[at - 1];
                r.emit(r.text[previous.start + previous.text.len .. r.tokens[at].start]);
            }
            at = try r.token(at, to);
        }
    }

    fn token(r: *MysqlRenderer, at: usize, to: usize) Refused!usize {
        const current = r.tokens[at];
        switch (current.kind) {
            .parameter => {
                const number = std.fmt.parseInt(usize, current.text[1..], 10) catch return r.refuse("rsql: write parameters as ?N");
                if (number == 0) return r.refuse("rsql: write parameters as ?N");
                const index = number - 1;
                r.slot(if (index < max_parameters and r.roles[index] == .exact) .{ .exact = index } else .{ .argument = index });
                return at + 1;
            },
            .marker => return r.marker(at, to),
            .word => {
                if (current.is("CROSS") and at + 1 < to and r.tokens[at + 1].is("JOIN") and
                    ((r.rows != null and r.tokens[0].is("INSERT")) or rangeJoin(r.tokens[at + 2 .. to])))
                {
                    r.emit("STRAIGHT_JOIN");
                    return at + 2;
                }
                if (isCall(r.tokens, at, to)) {
                    const arguments = argumentRanges(r.tokens, at + 1, closingToken(r.tokens, at + 1, to).?).len;
                    const function = knownFunction(current.text, arguments) orelse return r.refuse(functionMessage(current.text, arguments));
                    r.emit(function.mysql ++ "(" ++ function.leading);
                    return at + 2;
                }
            },
            .symbol => {
                if (current.isSymbol("==")) {
                    r.emit("=");
                    return at + 1;
                }
                if (current.isSymbol("/")) {
                    r.emit(" DIV ");
                    return at + 1;
                }
            },
            .number, .literal, .end => {},
        }
        r.emit(current.text);
        return at + 1;
    }

    fn rangeJoin(tokens: []const Token) bool {
        if (tokens.len == 0 or tokens[0].kind != .word) return false;
        var at: usize = 1;
        if (at < tokens.len and tokens[at].is("AS")) at += 1;
        if (at < tokens.len and tokens[at].kind == .word and !tokens[at].is("ON")) at += 1;
        if (at < tokens.len and tokens[at].kind == .marker and isIndexHint(tokens[at].text[1..])) {
            at = (closingToken(tokens, at + 1, tokens.len) orelse return false) + 1;
        }
        return at + 1 < tokens.len and tokens[at].is("ON") and std.mem.eql(u8, tokens[at + 1].text, "@range_eq");
    }

    fn marker(r: *MysqlRenderer, at: usize, to: usize) Refused!usize {
        const name = r.tokens[at].text[1..];
        if (std.mem.eql(u8, name, "ordered")) {
            r.emit("STRAIGHT_JOIN");
            return at + 1;
        }
        if (std.mem.eql(u8, name, "now")) {
            r.slot(.now);
            return at + 1;
        }
        const close = if (at + 1 < to and r.tokens[at + 1].isSymbol("(")) closingToken(r.tokens, at + 1, to) else null;
        const end = close orelse return r.refuse("rsql: @" ++ name ++ " needs its arguments in parentheses");
        const arguments = argumentRanges(r.tokens, at + 1, end);
        if (std.mem.eql(u8, name, "in_index")) {
            if (arguments.len != 2 or arguments[0][1] != arguments[0][0] + 1 or arguments[1][1] != arguments[1][0] + 1) return r.refuse("rsql: @in_index takes an alias and an index name");
            const index_name = r.tokens[arguments[1][0]].text;
            if (inIndexRefusal(index_name)) |message| return r.refuse(message);
            const index = schema.partialIndex(index_name).?;
            r.emit(comptime inIndexMysql(r.tokens[arguments[0][0]].text, index));
            return end + 1;
        }
        if (isIndexHint(name) or std.mem.eql(u8, name, "session")) {
            if (arguments.len != 1) return r.refuse("rsql: @" ++ name ++ " takes 1 arguments");
            if (std.mem.eql(u8, name, "session")) try r.range(arguments[0][0], arguments[0][1]);
            if (isIndexHint(name)) {
                if (arguments[0][1] != arguments[0][0] + 1 or r.tokens[arguments[0][0]].kind != .word) return r.refuse("rsql: @" ++ name ++ " takes one index name");
                const index_name = r.tokens[arguments[0][0]].text;
                if (!isMysqlKeyHint(name)) {
                    if (indexHintRefusal(name, index_name)) |message| return r.refuse(message);
                }
                const forced = if (std.mem.eql(u8, name, "mysql_primary")) "PRIMARY" else index_name;
                if (!std.mem.eql(u8, name, "sqlite_index")) r.emit("FORCE INDEX (" ++ forced ++ ")");
            }
            return end + 1;
        }
        if (std.mem.eql(u8, name, "after")) {
            try r.after(arguments);
            return end + 1;
        }
        const kind = (if (std.mem.eql(u8, name, "rows")) r.rows else expressionMarker(name)) orelse return r.refuse("rsql: unknown marker @" ++ name);
        if (arguments.len != kind.arity) return r.refuse(std.fmt.comptimePrint("rsql: @{s} takes {d} arguments", .{ name, kind.arity }));
        var from: usize = 0;
        for (kind.mysql, 0..) |byte, index| {
            if (byte > catalog_slot[0]) continue;
            r.emit(kind.mysql[from..index]);
            from = index + 1;
            switch (byte) {
                arg_a[0] => try r.range(arguments[0][0], arguments[0][1]),
                arg_b[0] => try r.range(arguments[1][0], arguments[1][1]),
                arg_set[0] => r.emit(try r.set(arguments[1])),
                served_slots[0] => for (0..statement_inputs.max_served) |position| {
                    if (position != 0) r.emit(",");
                    r.slot(.{ .served = position });
                },
                admits_slots[0] => for (0..statement_inputs.max_served) |position| {
                    if (position != 0) r.emit(",");
                    r.slot(.{ .admits = position });
                },
                catalog_slot[0] => r.slot(.catalog_providers),
                else => unreachable,
            }
        }
        r.emit(kind.mysql[from..]);
        return end + 1;
    }

    fn after(r: *MysqlRenderer, arguments: []const [2]usize) Refused!void {
        if (arguments.len < 2 or arguments.len % 2 != 0) return r.refuse("rsql: @after takes k columns, then k parameters");
        const k = arguments.len / 2;
        if (k > 1) r.emit("(");
        for (0..k) |last| {
            if (last != 0) r.emit(" OR ");
            if (k > 1 and last != 0) r.emit("(");
            for (0..last) |i| {
                try r.range(arguments[i][0], arguments[i][1]);
                r.emit("=");
                try r.range(arguments[k + i][0], arguments[k + i][1]);
                r.emit(" AND ");
            }
            try r.range(arguments[last][0], arguments[last][1]);
            r.emit(">");
            try r.range(arguments[k + last][0], arguments[k + last][1]);
            if (k > 1 and last != 0) r.emit(")");
        }
        if (k > 1) r.emit(")");
    }

    fn set(r: *MysqlRenderer, argument: [2]usize) Refused![]const u8 {
        if (argument[1] != argument[0] + 1 or r.tokens[argument[0]].kind != .literal) return r.refuse("rsql: a character set is one quoted literal");
        return characterSet(r.tokens[argument[0]].text, r.text);
    }
};

fn isCall(comptime tokens: []const Token, comptime at: usize, comptime to: usize) bool {
    const word = tokens[at];
    if (word.kind != .word or isGrammarWord(word.text)) return false;
    if (at + 1 >= to or !tokens[at + 1].isSymbol("(")) return false;
    if (at > 0 and tokens[at - 1].is("INTO")) return false;
    const close = closingToken(tokens, at + 1, to) orelse return false;
    return !(close + 2 < to and tokens[close + 1].is("AS") and tokens[close + 2].isSymbol("("));
}

fn closingToken(comptime tokens: []const Token, comptime open: usize, comptime to: usize) ?usize {
    var depth: usize = 0;
    for (tokens[open..to], open..) |each, index| {
        if (each.isSymbol("(")) depth += 1;
        if (each.isSymbol(")")) {
            depth -= 1;
            if (depth == 0) return index;
        }
    }
    return null;
}

fn argumentRanges(comptime tokens: []const Token, comptime open: usize, comptime close: usize) []const [2]usize {
    comptime {
        if (close == open + 1) return &.{};
        var ranges: []const [2]usize = &.{};
        var depth: usize = 0;
        var start = open + 1;
        for (tokens[open + 1 .. close], open + 1..) |each, index| {
            if (each.isSymbol("(")) depth += 1;
            if (each.isSymbol(")")) depth -= 1;
            if (depth == 0 and each.isSymbol(",")) {
                ranges = ranges ++ .{[2]usize{ start, index }};
                start = index + 1;
            }
        }
        return ranges ++ .{[2]usize{ start, close }};
    }
}

fn renderAfterSqlite(comptime arguments: []const []const u8, comptime text: []const u8) []const u8 {
    comptime {
        if (arguments.len < 2 or arguments.len % 2 != 0) @compileError("rsql: @after takes k columns, then k parameters: " ++ text);
        const k = arguments.len / 2;
        if (k == 1) return arguments[0] ++ ">" ++ arguments[1];
        var columns: []const u8 = "";
        var parameters: []const u8 = "";
        for (0..k) |i| {
            columns = columns ++ (if (i == 0) "" else ",") ++ arguments[i];
            parameters = parameters ++ (if (i == 0) "" else ",") ++ arguments[k + i];
        }
        return "(" ++ columns ++ ")>(" ++ parameters ++ ")";
    }
}

fn characterSet(comptime literal: []const u8, comptime text: []const u8) []const u8 {
    if (literal.len < 3 or literal[0] != '\'' or literal[literal.len - 1] != '\'') @compileError("rsql: a character set is one quoted literal: " ++ text);
    const set = literal[1 .. literal.len - 1];
    for (set) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') @compileError("rsql: a character set holds letters, digits, '_', '.' and ranges: " ++ text);
    }
    return set;
}

fn splitArguments(comptime inner: []const u8) []const []const u8 {
    comptime {
        var arguments: []const []const u8 = &.{};
        var depth: usize = 0;
        var start: usize = 0;
        var index: usize = 0;
        while (index < inner.len) {
            switch (inner[index]) {
                '\'' => {
                    index = literalEnd(inner, index);
                    continue;
                },
                '(' => depth += 1,
                ')' => depth -= 1,
                ',' => if (depth == 0) {
                    arguments = arguments ++ .{std.mem.trim(u8, inner[start..index], " \n")};
                    start = index + 1;
                },
                else => {},
            }
            index += 1;
        }
        return arguments ++ .{std.mem.trim(u8, inner[start..], " \n")};
    }
}

fn closingParenthesis(comptime text: []const u8, comptime open: usize) usize {
    var depth: usize = 0;
    var index = open;
    while (index < text.len) {
        switch (text[index]) {
            '\'' => {
                index = literalEnd(text, index);
                continue;
            },
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return index;
            },
            else => {},
        }
        index += 1;
    }
    @compileError("rsql: unclosed parenthesis: " ++ text);
}

fn literalEnd(comptime text: []const u8, comptime open: usize) usize {
    var index = open + 1;
    while (index < text.len) : (index += 1) {
        if (text[index] != '\'') continue;
        if (index + 1 < text.len and text[index + 1] == '\'') {
            index += 1;
            continue;
        }
        return index + 1;
    }
    @compileError("rsql: unclosed string literal: " ++ text);
}

fn isWordStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn wordEnd(comptime text: []const u8, comptime start: usize) usize {
    var index = start;
    while (index < text.len and (std.ascii.isAlphanumeric(text[index]) or text[index] == '_')) index += 1;
    return index;
}

fn skipSpace(comptime text: []const u8, comptime from: usize) usize {
    var index = from;
    while (index < text.len and std.ascii.isWhitespace(text[index])) index += 1;
    return index;
}

pub const Ordered = union(enum) {
    sqlite_index: []const u8,
    index: []const u8,
    primary_key: []const u8,
};

pub const Fixed = struct { column: []const u8, value: []const u8 };

pub const Arm = struct {
    on: Ordered,
    alias: []const u8,
    fixed: []const Fixed = &.{},
    keeps: ?[]const u8 = null,
    columns: []const u8,
    joins: []const u8 = "",
};

pub const PageSpec = struct {
    arms: []const Arm,
    Row: type,
    take: u16,
    loop_debt: bool = false,
    plan_debt: PlanDebt = .none,
};

pub const Walk = struct {
    pub const Arm = struct {
        table: []const u8,
        alias: []const u8,
        index: ?[]const u8,
        prefix: []const []const u8,
        key: []const []const u8,
        backward: bool,
    };
    names: []const []const u8,
    arms: []const Walk.Arm,
};

pub fn Page(comptime spec: PageSpec) type {
    const walk = comptime switch (keysetOf(spec)) {
        .refused => |message| @compileError(message),
        .walk => |walk| walk,
    };
    const page_text = comptime pageText(spec, walk);
    comptime if (pageError(page_text, walk)) |message| @compileError(message ++ ": " ++ page_text);
    const R = Read(.{
        .sql = page_text,
        .Args = KeyArgs(walk.names),
        .Row = spec.Row,
        .cardinality = .each,
        .compound = spec.arms.len > 1,
        .loop_debt = spec.loop_debt,
        .plan_debt = spec.plan_debt,
    });
    return struct {
        pub const kind = R.kind;
        pub const made_from = spec;
        pub const Args = R.Args;
        pub const Row = R.Row;
        pub const cardinality = R.cardinality;
        pub const Result = R.Result;
        pub const sql = R.sql;
        pub const mysql = R.mysql;
        pub const uses_now = R.uses_now;
        pub const single_row = R.single_row;
        pub const simple = R.simple;
        pub const loop_debt = R.loop_debt;
        pub const plan_debt = R.plan_debt;
        pub const text = R.text;

        pub const page_walk: Walk = walk;
        pub const take: u16 = spec.take;
        pub const limit: u16 = spec.take + 1;

        pub fn next(after: Args, row: *const Row) ?Args {
            var result: Args = .{ .session = after.session };
            var order: std.math.Order = .eq;
            inline for (walk.names) |name| {
                const value = keyValue(@field(row.*, name));
                @field(result, name) = value;
                if (order == .eq) order = std.math.order(value, @field(after, name));
            }
            return if (order == .gt) result else null;
        }
    };
}

fn keyValue(value: anytype) u64 {
    return if (@TypeOf(value) == Positive) value.get() else value;
}

pub fn pageSpecError(comptime spec: PageSpec) ?[]const u8 {
    comptime {
        const walk = switch (keysetOf(spec)) {
            .refused => |message| return message,
            .walk => |walk| walk,
        };
        const text = pageText(spec, walk);
        if (pageError(text, walk)) |message| return message;
        return switch (check(.read, text, KeyArgs(walk.names), spec.Row, spec.arms.len > 1)) {
            .refused => |message| message,
            .accepted => null,
        };
    }
}

const Keyset = union(enum) { refused: []const u8, walk: Walk };

const Walked = struct { table: []const u8, index: ?[]const u8, columns: []const []const u8, where: ?[]const u8 };

fn walkedBy(comptime on: Ordered) union(enum) { refused: []const u8, walked: Walked } {
    switch (on) {
        .index, .sqlite_index => |name| {
            for (schema.indexes) |index| if (std.mem.eql(u8, index.name, name))
                return .{ .walked = .{ .table = index.table, .index = name, .columns = index.columns, .where = index.where } };
            return .{ .refused = "rsql: a Page walks an index of the schema, and there is none named " ++ name };
        },
        .primary_key => |name| {
            for (schema.tables) |table| if (std.mem.eql(u8, table.name, name)) {
                if (!table.without_rowid) return .{ .refused = "rsql: a Page walks the primary key only of a WITHOUT ROWID table, and " ++ name ++ " has rowids" };
                return .{ .walked = .{ .table = name, .index = null, .columns = table.primary_key, .where = null } };
            };
            return .{ .refused = "rsql: no table named " ++ name };
        },
    }
}

fn schemaColumn(comptime table: []const u8, comptime name: []const u8) ?schema.Column {
    for (schema.tables) |candidate| if (std.mem.eql(u8, candidate.name, table)) {
        for (candidate.columns) |column| if (std.mem.eql(u8, column.name, name)) return column;
    };
    return null;
}

fn keptBy(comptime index_where: ?[]const u8, comptime keeps: ?[]const u8) ?[]const u8 {
    const left = index_where orelse return keeps;
    return left ++ " AND " ++ (keeps orelse return left);
}

fn states(comptime predicate: ?[]const u8, comptime term: []const u8) bool {
    var terms = std.mem.splitSequence(u8, predicate orelse return false, " AND ");
    while (terms.next()) |conjunct| if (std.mem.eql(u8, std.mem.trim(u8, conjunct, " "), term)) return true;
    return false;
}

fn keysetOf(comptime spec: PageSpec) Keyset {
    comptime {
        @setEvalBranchQuota(100_000);
        if (spec.arms.len == 0) return .{ .refused = "rsql: a Page has at least one arm" };
        if (spec.take == 0) return .{ .refused = "rsql: a Page takes at least one row" };
        var arms: []const Walk.Arm = &.{};
        for (spec.arms) |arm| {
            const walked = switch (walkedBy(arm.on)) {
                .refused => |message| return .{ .refused = message },
                .walked => |walked| walked,
            };
            const kept = keptBy(walked.where, arm.keeps);
            const after_prefix = 1 + arm.fixed.len;
            if (walked.columns.len <= after_prefix) return .{ .refused = "rsql: a Page's index has key columns after its Session column and fixed columns: " ++ (walked.index orelse walked.table) };
            for (arm.fixed, 1..) |fixed, i| if (!std.mem.eql(u8, fixed.column, walked.columns[i]))
                return .{ .refused = "rsql: a Page's fixed columns are its index's columns after the first, in order, and " ++ fixed.column ++ " is not" };
            var key: []const []const u8 = &.{};
            var descending: ?bool = null;
            for (walked.columns[after_prefix..], 0..) |written, k| {
                const desc = std.mem.endsWith(u8, written, " DESC");
                const name = if (desc) written[0 .. written.len - " DESC".len] else written;
                if (descending) |previous| if (previous != desc) return .{ .refused = "rsql: a Page's key is all ascending or all descending" };
                descending = desc;
                const column = schemaColumn(walked.table, name) orelse return .{ .refused = "rsql: no column " ++ name ++ " in " ++ walked.table };
                if (column.type != .int) return .{ .refused = "rsql: a Page's key columns are integers, and " ++ name ++ " is not" };
                if (k > 0 and column.nullable and !states(kept, name ++ " IS NOT NULL"))
                    return .{ .refused = "rsql: a Page's key column after the first is NOT NULL, or its index's predicate or its arm's keeps states it, and " ++ name ++ " is neither" };
                key = key ++ .{name};
            }
            if (arms.len > 0 and key.len != arms[0].key.len) return .{ .refused = "rsql: every arm of a Page has a key of one length" };
            arms = arms ++ .{Walk.Arm{
                .table = walked.table,
                .alias = arm.alias,
                .index = walked.index,
                .prefix = walked.columns[0..after_prefix],
                .key = key,
                .backward = descending.?,
            }};
        }
        const key_names = arms[0].key;
        const info = @typeInfo(spec.Row).@"struct";
        if (info.field_types.len < key_names.len) return .{ .refused = "rsql: a Page's Row starts with its key" };
        for (info.field_types[0..key_names.len], 0..) |Field, k| {
            if (k == 0 and Field != Positive) return .{ .refused = "rsql: a Page's Row starts with its first key column, a Positive, so the zero key is before every row" };
            if (Field != Positive and Field != u64) return .{ .refused = "rsql: a Page's key fields are Positive or u64" };
        }
        return .{ .walk = .{ .names = key_names, .arms = arms } };
    }
}

fn pageText(comptime spec: PageSpec, comptime walk: Walk) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var text: []const u8 = "";
        for (spec.arms, walk.arms, 0..) |arm, path, i| {
            const a = arm.alias;
            text = text ++ (if (i == 0) "SELECT " else " UNION ALL SELECT ");
            for (path.key, walk.names, 0..) |column, name, k| text = text ++ (if (k == 0) "" else ",") ++ a ++ "." ++ column ++ " AS " ++ name;
            if (arm.columns.len != 0) text = text ++ "," ++ arm.columns;
            text = text ++ " FROM " ++ path.table ++ " " ++ a;
            if (path.index) |index| text = text ++ " @" ++ @tagName(arm.on) ++ "(" ++ index ++ ")";
            const joins = std.mem.trim(u8, arm.joins, " ");
            if (joins.len != 0) text = text ++ " " ++ joins;
            text = text ++ " WHERE " ++ a ++ "." ++ path.prefix[0] ++ "=?1";
            for (arm.fixed) |fixed| text = text ++ " AND " ++ a ++ "." ++ fixed.column ++ "=" ++ fixed.value;
            if (walkedBy(arm.on).walked.where != null) text = text ++ " AND @in_index(" ++ a ++ "," ++ path.index.? ++ ")";
            if (arm.keeps) |kept| text = text ++ " AND " ++ qualify(a, path.table, kept);
            text = text ++ " AND @after(";
            for (path.key) |column| text = text ++ a ++ "." ++ column ++ ",";
            for (1..path.key.len + 1) |k| text = text ++ std.fmt.comptimePrint("?{d}", .{k + 1}) ++ (if (k == path.key.len) ")" else ",");
        }
        text = text ++ " ORDER BY ";
        for (walk.names, 0..) |name, k| text = text ++ (if (k == 0) "" else ",") ++ name;
        return text ++ std.fmt.comptimePrint(" LIMIT {d}", .{@as(u32, spec.take) + 1});
    }
}

fn qualify(comptime alias: []const u8, comptime table: []const u8, comptime predicate: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100 * predicate.len + 10_000);
        var out: []const u8 = "";
        var start: usize = 0;
        var index: usize = 0;
        var any_or = false;
        while (index < predicate.len) {
            const byte = predicate[index];
            if (byte == '\'') {
                index = literalEnd(predicate, index);
                continue;
            }
            if (std.ascii.isDigit(byte)) {
                index = wordEnd(predicate, index);
                continue;
            }
            if (!isWordStart(byte)) {
                index += 1;
                continue;
            }
            const end = wordEnd(predicate, index);
            const word = predicate[index..end];
            if (std.ascii.eqlIgnoreCase(word, "OR")) any_or = true;
            const after_dot_or_marker = index > 0 and (predicate[index - 1] == '.' or predicate[index - 1] == '@');
            const called = end < predicate.len and (predicate[end] == '(' or predicate[end] == '.');
            if (!after_dot_or_marker and !called and schema.hasColumn(table, word)) {
                out = out ++ predicate[start..index] ++ alias ++ "." ++ word;
                start = end;
            }
            index = end;
        }
        const qualified = out ++ predicate[start..];
        return if (any_or) "(" ++ qualified ++ ")" else qualified;
    }
}

fn KeyArgs(comptime key: []const []const u8) type {
    var field_names: [key.len + 1][]const u8 = undefined;
    var types: [key.len + 1]type = undefined;
    var attrs: [key.len + 1]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    field_names[0] = "session";
    types[0] = []const u8;
    const zero: u64 = 0;
    for (key, 1..) |name, i| {
        field_names[i] = name;
        types[i] = u64;
        attrs[i] = .{ .default_value_ptr = &zero };
    }
    return @Struct(.auto, null, &field_names, &types, &attrs);
}

fn pageError(comptime text: []const u8, comptime walk: Walk) ?[]const u8 {
    comptime {
        const parsed = switch (parse(text)) {
            .refused => |message| return message,
            .accepted => |parsed| parsed,
        };
        var arm: usize = 0;
        for (parsed.queries) |query| if (query.parent == null) {
            if (arm == walk.arms.len) return "rsql: a Page's text has a SELECT for each arm, and no more";
            const path = walk.arms[arm];
            const first = query.sources[0];
            const same_index = if (path.index) |index| first.index != null and std.mem.eql(u8, first.index.?, index) else first.index == null;
            if (!std.mem.eql(u8, first.table, path.table) or !std.mem.eql(u8, first.alias, path.alias) or !same_index)
                return "rsql: a Page's arm reads its walked table first, under its walked index";
            for (query.sources[1..]) |source| if (source.join != .left)
                return "rsql: a Page's joins are LEFT JOINs, so every row of its walked range is a row of the list";
            arm += 1;
        };
        if (arm != walk.arms.len) return "rsql: a Page's text has a SELECT for each arm";
        return null;
    }
}

test "each marker renders its SQLite spelling" {
    try std.testing.expectEqualStrings("length(CAST(workspace AS BLOB))<=4096", comptime render(.sqlite, "@octets(workspace)<=4096"));
    try std.testing.expectEqualStrings("(provider NOT GLOB '*[^a-z0-9_.-]*' AND length(provider)=length(CAST(provider AS BLOB)))", comptime render(.sqlite, "@charset(provider,'a-z0-9_.-')"));
    try std.testing.expectEqualStrings("provider GLOB '[a-z]*'", comptime render(.sqlite, "@initial(provider,'a-z')"));
    try std.testing.expectEqualStrings("(action_kind IS 1)", comptime render(.sqlite, "@same(action_kind,1)"));
    try std.testing.expectEqualStrings("(resolution_code IS NOT 'denied')", comptime render(.sqlite, "@distinct(resolution_code,'denied')"));
    try std.testing.expectEqualStrings("count(*) FILTER (WHERE a.authorized=0 AND (x IS 1))", comptime render(.sqlite, "@count_where(a.authorized=0 AND @same(x,1))"));
    try std.testing.expectEqualStrings("max(a.decided_at) FILTER (WHERE r.permission_mode=0)", comptime render(.sqlite, "@max_where(a.decided_at,r.permission_mode=0)"));
    try std.testing.expectEqualStrings("group_concat(tool.name,',')", comptime render(.sqlite, "@list(tool.name)"));
    try std.testing.expectEqualStrings("json_group_array(tool.name ORDER BY member.ordinal)", comptime render(.sqlite, "@json_list(tool.name,member.ordinal)"));
    try std.testing.expectEqualStrings("json_array_length(t.detail,'$.provider')", comptime render(.sqlite, "@json_length(t.detail,'$.provider')"));
    try std.testing.expectEqualStrings("json_extract(e.item_parts,'$[0][5]')", comptime render(.sqlite, "@json_int(e.item_parts,'$[0][5]')"));
}

test "canonical form classification keeps filtered count portable inside an aggregate case" {
    const text = "SELECT CASE WHEN @count_where(c.form<>0)=0 THEN coalesce(sum(c.byte_length),0) END AS bytes FROM content c";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, text, struct {}, struct { bytes: ?u64 }));
    try std.testing.expectEqualStrings(
        "SELECT CASE WHEN count(*) FILTER (WHERE c.form<>0)=0 THEN coalesce(sum(c.byte_length),0) END AS bytes FROM content c",
        comptime render(.sqlite, text),
    );
    try std.testing.expectEqualStrings(
        "SELECT CASE WHEN count(CASE WHEN c.form<>0 THEN 1 END)=0 THEN coalesce(sum(c.byte_length),0) END AS bytes FROM content c",
        comptime render(.mysql, text),
    );
}

fn repeated(comptime text: []const u8, comptime times: usize) []const u8 {
    comptime {
        var out: [text.len * times]u8 = undefined;
        for (0..times) |index| @memcpy(out[index * text.len ..][0..text.len], text);
        const final = out;
        return &final;
    }
}

test "SH-90 a statement renders the same SQLite and MySQL text whatever its pieces" {
    const Reordered = Write(.{
        .sql = "UPDATE turn SET outcome_at=@now WHERE turn_id=?2 AND session_ref=@session(?1) AND operation_id>?2",
        .Args = struct { session: SessionHead, turn_id: u64 },
        .expect = .{ .at_most = 1 },
    });
    const Indexed = Read(.{
        .sql = "SELECT operation_id FROM model_call @sqlite_index(model_call_context_history) WHERE operation_id>?1",
        .Args = struct { after: u64 },
        .Row = struct { operation_id: Positive },
        .cardinality = .optional,
    });
    const Quoted = Read(.{
        .sql = "SELECT content_id FROM content WHERE content_id=?1 AND digest<>'@now @octets(x) ?2'",
        .Args = struct { content_id: u64 },
        .Row = struct { content_id: Positive },
        .cardinality = .optional,
    });
    const nested = "x IS NULL OR (@same(@octets(x),6) AND @count_where(@charset(x,'a-f'))=1) AND '@octets(y)'='@'";
    const long_text = "@same(a,1)" ++ comptime repeated(" OR @same(a,1)", 80);
    const Case = struct { sqlite: []const u8, mysql: []const u8, slots: []const Slot, want_sqlite: []const u8, want_mysql: []const u8, want_slots: []const Slot };
    const cases = [_]Case{
        .{
            .sqlite = Reordered.sql,
            .mysql = comptime Reordered.mysql.prepared(),
            .slots = Reordered.mysql.slots,
            .want_sqlite = "UPDATE turn SET updated_at=?3, outcome_at=?3 WHERE turn_id=?2 AND session_ref=?1 AND operation_id>?2",
            .want_mysql = "UPDATE turn SET updated_at=?, outcome_at=? WHERE turn_id=? AND session_ref=? AND operation_id>?",
            .want_slots = &.{ .now, .now, .{ .argument = 1 }, .{ .exact = 0 }, .{ .argument = 1 } },
        },
        .{
            .sqlite = Indexed.sql,
            .mysql = comptime Indexed.mysql.prepared(),
            .slots = Indexed.mysql.slots,
            .want_sqlite = "SELECT operation_id FROM model_call INDEXED BY model_call_context_history WHERE operation_id>?1",
            .want_mysql = "SELECT operation_id FROM model_call  WHERE operation_id>?",
            .want_slots = &.{.{ .argument = 0 }},
        },
        .{
            .sqlite = Quoted.sql,
            .mysql = comptime Quoted.mysql.prepared(),
            .slots = Quoted.mysql.slots,
            .want_sqlite = "SELECT content_id FROM content WHERE content_id=?1 AND digest<>'@now @octets(x) ?2'",
            .want_mysql = "SELECT content_id FROM content WHERE content_id=? AND digest<>'@now @octets(x) ?2'",
            .want_slots = &.{.{ .argument = 0 }},
        },
        .{
            .sqlite = comptime render(.sqlite, nested),
            .mysql = comptime render(.mysql, nested),
            .slots = &.{},
            .want_sqlite = "x IS NULL OR ((length(CAST(x AS BLOB)) IS 6) AND count(*) FILTER (WHERE (x NOT GLOB '*[^a-f]*' AND length(x)=length(CAST(x AS BLOB))))=1) AND '@octets(y)'='@'",
            .want_mysql = "x IS NULL OR ((OCTET_LENGTH(x) <=> 6) AND count(CASE WHEN (NOT REGEXP_LIKE(CONVERT(x USING utf8mb4),'[^a-f]','c')) THEN 1 END)=1) AND '@octets(y)'='@'",
            .want_slots = &.{},
        },
        .{ .sqlite = comptime render(.sqlite, ""), .mysql = comptime render(.mysql, ""), .slots = &.{}, .want_sqlite = "", .want_mysql = "", .want_slots = &.{} },
        .{
            .sqlite = comptime render(.sqlite, long_text),
            .mysql = comptime render(.mysql, long_text),
            .slots = &.{},
            .want_sqlite = "(a IS 1)" ++ comptime repeated(" OR (a IS 1)", 80),
            .want_mysql = "(a <=> 1)" ++ comptime repeated(" OR (a <=> 1)", 80),
            .want_slots = &.{},
        },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.want_sqlite, case.sqlite);
        try std.testing.expectEqualStrings(case.want_mysql, case.mysql);
        try std.testing.expectEqualDeep(case.want_slots, case.slots);
    }
}

test "each marker renders its MySQL spelling" {
    try std.testing.expectEqualStrings("OCTET_LENGTH(workspace)<=4096", comptime render(.mysql, "@octets(workspace)<=4096"));
    try std.testing.expectEqualStrings("(NOT REGEXP_LIKE(CONVERT(provider USING utf8mb4),'[^a-z0-9_.-]','c'))", comptime render(.mysql, "@charset(provider,'a-z0-9_.-')"));
    try std.testing.expectEqualStrings("REGEXP_LIKE(CONVERT(provider USING utf8mb4),'^[a-z]','c')", comptime render(.mysql, "@initial(provider,'a-z')"));
    try std.testing.expectEqualStrings("(action_kind <=> 1)", comptime render(.mysql, "@same(action_kind,1)"));
    try std.testing.expectEqualStrings("(NOT (resolution_code <=> 'denied'))", comptime render(.mysql, "@distinct(resolution_code,'denied')"));
    try std.testing.expectEqualStrings("count(CASE WHEN a.authorized=0 AND (x <=> 1) THEN 1 END)", comptime render(.mysql, "@count_where(a.authorized=0 AND @same(x,1))"));
    try std.testing.expectEqualStrings("max(CASE WHEN r.permission_mode=0 THEN a.decided_at END)", comptime render(.mysql, "@max_where(a.decided_at,r.permission_mode=0)"));
    try std.testing.expectEqualStrings("GROUP_CONCAT(tool.name SEPARATOR ',')", comptime render(.mysql, "@list(tool.name)"));
    try std.testing.expectEqualStrings("CAST(CONCAT('[',GROUP_CONCAT(JSON_QUOTE(CONVERT(tool.name USING utf8mb4)) ORDER BY member.ordinal SEPARATOR ','),']') AS JSON)", comptime render(.mysql, "@json_list(tool.name,member.ordinal)"));
    try std.testing.expectEqualStrings("CAST(x AS JSON)", comptime render(.mysql, "@json(x)"));
    try std.testing.expectEqualStrings("SELECT k.id FROM JSON_TABLE(CONVERT(x USING utf8mb4),'$[*]' COLUMNS(id BIGINT UNSIGNED PATH '$[0]',session VARBINARY(64) PATH '$[1]')) k", comptime render(.mysql, "SELECT k.id FROM @keys(x) k"));
    try std.testing.expectEqualStrings("SELECT k.id FROM (SELECT json_extract(value,'$[0]') AS id,json_extract(value,'$[1]') AS session FROM json_each(x)) k", comptime render(.sqlite, "SELECT k.id FROM @keys(x) k"));
    try std.testing.expectEqualStrings("JSON_LENGTH(t.detail,'$.provider')", comptime render(.mysql, "@json_length(t.detail,'$.provider')"));
    try std.testing.expectEqualStrings("JSON_VALUE(e.item_parts,'$[0][5]' RETURNING UNSIGNED)", comptime render(.mysql, "@json_int(e.item_parts,'$[0][5]')"));
    try std.testing.expectEqualStrings("GREATEST(a, b)>LEAST(c,d) AND max(e)=1 AND f='@octets(g)'", comptime render(.mysql, "max(a, b)>min(c,d) AND max(e)==1 AND f='@octets(g)'"));
}

test "@served is the opening's function on SQLite and a slot per served position on MySQL" {
    const S = Read(.{
        .sql = "SELECT created_seq FROM session WHERE @served(provider) AND created_seq>?1",
        .Args = struct { after: u64 },
        .Row = struct { created_seq: u64 },
        .cardinality = .optional,
    });
    try std.testing.expectEqualStrings("SELECT created_seq FROM session WHERE rui_served(provider) AND created_seq>?1", S.sql);
    comptime var list: []const u8 = "";
    comptime var slots: []const Slot = &.{};
    inline for (0..statement_inputs.max_served) |index| {
        list = list ++ (if (index == 0) "?" else ",?");
        slots = slots ++ .{Slot{ .served = index }};
    }
    try std.testing.expectEqualStrings("SELECT created_seq FROM session WHERE (provider IN (" ++ list ++ ")) AND created_seq>?", comptime S.mysql.prepared());
    try std.testing.expectEqualDeep(slots ++ &[_]Slot{.{ .argument = 0 }}, S.mysql.slots);
}

test "@catalog_provider binds one row list per lookup regardless of connection count" {
    const sql = "SELECT @catalog_provider(s.provider) FROM session s";
    try std.testing.expectEqualStrings("SELECT rui_catalog_provider(s.provider) FROM session s", comptime render(.sqlite, sql));
    const mysql = comptime mysqlRendering(sql).rendered;
    try std.testing.expectEqualDeep(&[_]Slot{.catalog_providers}, mysql.slots);
}

test "@admits is rui_admits on SQLite and a slot per served position on MySQL, apart from @served" {
    const S = Read(.{
        .sql = "SELECT created_seq FROM session WHERE @admits(provider) AND created_seq>?1",
        .Args = struct { after: u64 },
        .Row = struct { created_seq: u64 },
        .cardinality = .optional,
    });
    try std.testing.expectEqualStrings("SELECT created_seq FROM session WHERE rui_admits(provider) AND created_seq>?1", S.sql);
    comptime var list: []const u8 = "";
    comptime var slots: []const Slot = &.{};
    inline for (0..statement_inputs.max_served) |index| {
        list = list ++ (if (index == 0) "?" else ",?");
        slots = slots ++ .{Slot{ .admits = index }};
    }
    try std.testing.expectEqualStrings("SELECT created_seq FROM session WHERE (provider IN (" ++ list ++ ")) AND created_seq>?", comptime S.mysql.prepared());
    try std.testing.expectEqualDeep(slots ++ &[_]Slot{.{ .argument = 0 }}, S.mysql.slots);
}

test "@payload is content's payload on SQLite and its head on MySQL, NULL on both when the row is absent" {
    const S = Read(.{
        .sql = "SELECT (SELECT @payload(content) FROM content WHERE content_id=t.outcome_content_id AND byte_length<=512) AS bytes FROM turn t WHERE t.turn_id=?1",
        .Args = struct { turn_id: u64 },
        .Row = struct { bytes: ?Blob(512) },
        .cardinality = .optional,
    });
    try std.testing.expectEqualStrings("SELECT (SELECT content.payload FROM content WHERE content_id=t.outcome_content_id AND byte_length<=512) AS bytes FROM turn t WHERE t.turn_id=?1", S.sql);
    try std.testing.expectEqualStrings(
        "SELECT (SELECT CASE WHEN content.content_id IS NOT NULL THEN coalesce(content.head,X'') END " ++
            "FROM content WHERE content_id=t.outcome_content_id AND byte_length<=512) AS bytes FROM turn t WHERE t.turn_id=?",
        comptime S.mysql.prepared(),
    );
}

test "MySQL's INSERT leaves out the columns only other engines have, with their values" {
    const W = Write(.{
        .sql = "INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,?3,zeroblob(?3),?4)",
        .Args = struct { content_id: u64, digest: [32]u8, length: u64, private: bool },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
    });
    try std.testing.expectEqualStrings("INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,?3,zeroblob(?3),?4)", W.sql);
    try std.testing.expectEqualStrings("INSERT INTO content(content_id,digest,byte_length,private,created_at,updated_at) VALUES(?,?,?,?,?,?)", comptime W.mysql.prepared());
    try std.testing.expectEqualDeep(@as([]const Slot, &.{ .{ .argument = 0 }, .{ .argument = 1 }, .{ .argument = 2 }, .{ .argument = 3 }, .now, .now }), W.mysql.slots);
    try std.testing.expectEqualStrings("INSERT INTO content(content_id,private) VALUES(1,0)", comptime mysqlRendering("INSERT INTO content(content_id,payload,private) VALUES(1,X'00',0)").rendered.parts[0]);
    try std.testing.expectEqualStrings("INSERT INTO content(content_id) VALUES(1)", comptime mysqlRendering("INSERT INTO content(content_id,payload) VALUES(1,X'')").rendered.parts[0]);
    try std.testing.expectEqualStrings(
        "rsql: an INSERT with engine-specific columns uses VALUES or SELECT from @rows",
        comptime mysqlRendering("INSERT INTO content(content_id,payload) SELECT content_id,X'' FROM content").refused,
    );
    try std.testing.expectEqualStrings("rsql: an INSERT's first column is on every engine", comptime mysqlRendering("INSERT INTO content(payload,content_id) VALUES(X'',1)").refused);
}

test "a typed DELETE builds only into tests (D202)" {
    const parsed = comptime accepted(.write, "DELETE FROM content WHERE content_id=?1", struct { content_id: u64 }, void, false);
    try std.testing.expectEqualStrings("rsql: the Store's MySQL login may not DELETE (D202); only tests delete", comptime deleteError(parsed.statement, false).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime deleteError(parsed.statement, true));
    const update = comptime accepted(.write, "UPDATE content SET private=1 WHERE content_id=?1", struct { content_id: u64 }, void, false);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime deleteError(update.statement, false));
}

test "a statement calls only the functions every engine spells, by argument count, and no CAST" {
    const Seq = struct { created_seq: u64 };
    try std.testing.expectEqualStrings(
        "rsql: no function rui_served of 1 arguments; Rui SQL calls only `functions`",
        comptime statementError(.read, "SELECT created_seq FROM session WHERE rui_served(provider)=1", struct {}, Seq).?,
    );
    try std.testing.expectEqualStrings(
        "rsql: no function max of 3 arguments; Rui SQL calls only `functions`",
        comptime statementError(.read, "SELECT created_seq FROM session WHERE max(created_seq,1,2)>0", struct {}, Seq).?,
    );
    try std.testing.expectEqualStrings(
        "rsql: CAST converts differently on each engine",
        comptime statementError(.read, "SELECT created_seq FROM session WHERE CAST(provider AS BLOB)=1", struct {}, Seq).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, "SELECT created_seq FROM session WHERE created_seq BETWEEN 1 AND 2", struct {}, Seq));
    try std.testing.expectEqualStrings("JSON_OBJECT('rui',CAST('[]' AS JSON))", comptime render(.mysql, "json_object('rui',@json('[]'))"));
    try std.testing.expectEqualStrings("payload=REPEAT(X'00',byte_length)", comptime render(.mysql, "payload=zeroblob(byte_length)"));
    try std.testing.expectEqualStrings("substr(content.payload,1,1024)", comptime render(.sqlite, "substr(@payload(content),1,1024)"));
    try std.testing.expectEqualStrings("SUBSTRING(CASE WHEN content.content_id IS NOT NULL THEN coalesce(content.head,X'') END,1,1024)", comptime render(.mysql, "substr(@payload(content),1,1024)"));
    const text = "INSERT INTO turn(turn_id) WITH recent(turn_id) AS (SELECT count(*) AS n FROM turn) SELECT turn_id FROM recent";
    try std.testing.expectEqualStrings(text, comptime mysqlRendering(text).rendered.parts[0]);
}

test "SH-92: a statement or fixture serves its table entry only while its text, signature and key all match" {
    const text = "SELECT next_position FROM session WHERE session_ref=?1";
    const written = "UPDATE session SET prefix_seal=?2 WHERE session_ref=@session(?1)";
    const fixture_text = "UPDATE session SET next_position=?1 WHERE session_ref=?2";
    const Args = struct { session: []const u8 };
    const Row = struct { next_position: Positive };
    const WriteArgs = struct { session: SessionHead, position: u64 };
    const served_template: Template = .{ .parts = &.{ "SERVED", "FROM THE TABLE" }, .slots = &.{.now} };
    const session = comptime tableDigest("session").?;
    const keys = struct {
        const current: Key = .{ .checker = checkerKey(), .tables = &.{.{ .name = "session", .digest = session }} };
        const other_checker: Key = .{ .checker = checkerKey() ++ "0", .tables = current.tables };
        const changed_table: Key = .{ .checker = checkerKey(), .tables = &.{.{ .name = "session", .digest = session +% 1 }} };
        const gone_table: Key = .{ .checker = checkerKey(), .tables = &.{ .{ .name = "session", .digest = session }, .{ .name = "no_such_table", .digest = 0 } } };
    };
    const entry = struct {
        fn of(comptime key: Key, comptime checked: []const u8, comptime shape: Shape) TableEntry {
            return .{
                .variants = &.{.{ .signature = checked, .sqlite = "SERVED FROM THE TABLE" }},
                .mysql = served_template,
                .facts = .{ .uses_now = true, .shape = shape, .single_row = shape == .select_one },
                .key = key,
            };
        }
    };
    const Table = struct {
        fn of(comptime key: Key, comptime read_signature: []const u8, comptime write_signature: []const u8) type {
            return struct {
                pub const entries = struct {
                    pub const @"SELECT next_position FROM session WHERE session_ref=?1": TableEntry = entry.of(key, read_signature, .select);
                    pub const @"UPDATE session SET prefix_seal=?2 WHERE session_ref=@session(?1)": TableEntry = entry.of(key, write_signature, .insert_row);
                };
                pub const fixtures = struct {
                    pub const @"UPDATE session SET next_position=?1 WHERE session_ref=?2": FixtureEntry = .{ .template = served_template, .key = key };
                };
            };
        }
    };
    const current_schema = @import("build_options").rsql_schema;
    const schema_tables = .{
        .{ struct {
            pub const schema = struct {
                pub const key = current_schema;
            };
        }, true },
        .{ struct {
            pub const schema = struct {
                pub const key = current_schema ++ "0";
            };
        }, false },
        .{ struct {}, false },
    };
    inline for (schema_tables) |case| {
        const served = comptime generatedSchemaFrom(case[0]);
        if (case[1]) {
            try std.testing.expect(served != null);
            try std.testing.expect(served.? == case[0].schema);
        } else {
            try std.testing.expect(served == null);
        }
    }
    const cases = .{
        .{ Table.of(keys.current, "r0:.:next_position,", "w0:H."), true, true },
        .{ Table.of(keys.other_checker, "r0:.:next_position,", "w0:H."), false, false },
        .{ Table.of(keys.changed_table, "r0:.:next_position,", "w0:H."), false, false },
        .{ Table.of(keys.gone_table, "r0:.:next_position,", "w0:H."), false, false },
        .{ Table.of(keys.current, "r0:.:other,", "w0:.."), false, true },
        .{ Table.of(keys.current, "r1:.:next_position,", "w0:H"), false, true },
        .{ struct {
            pub const entries = struct {};
            pub const fixtures = struct {
                pub const @"UPDATE session SET next_position=?1 WHERE session_ref=?3": FixtureEntry = .{ .template = served_template, .key = keys.current };
            };
        }, false, false },
    };
    inline for (cases) |case| {
        const R = ReadFrom(case[0], .{ .sql = text, .Args = Args, .Row = Row, .cardinality = .optional });
        const W = WriteFrom(case[0], .{ .sql = written, .Args = WriteArgs, .expect = .{ .at_most = 1 } });
        const fixture = comptime fixtureFrom(case[0], fixture_text).rendered;
        if (case[1]) {
            try std.testing.expectEqualStrings("SERVED FROM THE TABLE", R.sql);
            try std.testing.expectEqualStrings("SERVED?FROM THE TABLE", comptime R.mysql.prepared());
            try std.testing.expect(R.uses_now and !R.single_row);
            try std.testing.expectEqualStrings("SERVED FROM THE TABLE", W.sql);
            try std.testing.expect(W.uses_now and !W.guarded);
        } else {
            try std.testing.expectEqualStrings("SELECT next_position FROM session WHERE session_ref=?1", R.sql);
            try std.testing.expectEqualStrings("SELECT next_position FROM session WHERE session_ref=?", comptime R.mysql.prepared());
            try std.testing.expect(!R.uses_now and R.single_row);
            try std.testing.expectEqualStrings("UPDATE session SET updated_at=?3, prefix_seal=?2 WHERE session_ref=?1", W.sql);
            try std.testing.expect(W.uses_now and W.guarded);
        }
        try std.testing.expectEqualStrings(if (case[2]) "SERVED?FROM THE TABLE" else "UPDATE session SET next_position=? WHERE session_ref=?", comptime fixture.prepared());
    }
}

test "an entry's key names each table its text or rendering names, and no other" {
    const key = comptime keyOf(&.{"SELECT turn_id FROM turn WHERE session_ref=?1"}, &.{"SELECT coalesce((SELECT bytes FROM content_chunk),X'')"});
    try std.testing.expectEqualStrings(checkerKey(), key.checker);
    comptime var listed: []const u8 = "";
    inline for (key.tables) |table| {
        try std.testing.expectEqual(comptime tableDigest(table.name).?, table.digest);
        listed = listed ++ table.name ++ ",";
    }
    try std.testing.expectEqualStrings(comptime blk: {
        var expected: []const u8 = "";
        for (schema.tables) |table| {
            if (std.mem.eql(u8, table.name, "turn") or std.mem.eql(u8, table.name, "content_chunk")) expected = expected ++ table.name ++ ",";
        }
        break :blk expected;
    }, listed);
}

test "an index marker depends on its owner even when the SQL names only the index" {
    inline for (.{ "@in_index(m,model_output_call_acceptance)", "@index(model_output_kind_history)", "@sqlite_index(model_output_call_acceptance)" }) |marker_text| {
        const key = comptime keyOf(&.{marker_text}, &.{});
        const hint = comptime !std.mem.startsWith(u8, marker_text, "@in_index(");
        try std.testing.expectEqual(@as(usize, if (hint) 2 else 1), key.tables.len);
        try std.testing.expectEqualStrings("model_output_item", key.tables[key.tables.len - 1].name);
        if (hint) {
            const forced = key.tables[0];
            try std.testing.expect(!comptime keyHolds(.{ .checker = key.checker, .tables = &.{.{ .name = forced.name, .digest = forced.digest ^ 1 }} }));
        }
        try std.testing.expect(comptime keyHolds(key));
    }
}

test "a session parameter is not a reference to the session table" {
    const key = comptime keyOf(&.{"UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2)"}, &.{});
    try std.testing.expectEqual(@as(usize, 1), key.tables.len);
    try std.testing.expectEqualStrings("turn", key.tables[0].name);
}

test "a WITH name must stay distinct from newly added tables" {
    const key = comptime keyOf(&.{"with recent AS (SELECT 1 AS n) SELECT n FROM recent"}, &.{});
    try std.testing.expectEqual(@as(usize, 1), key.tables.len);
    try std.testing.expect(comptime keyHolds(key));
    const table_names = key.tables[0];
    try std.testing.expect(!comptime keyHolds(.{ .checker = key.checker, .tables = &.{.{ .name = table_names.name, .digest = table_names.digest +% 1 }} }));
}

test "the checker rejects entries rendered with different provider slots or stamp columns" {
    const slots = statement_inputs.max_served;
    const stamps = &statement_inputs.stamp_columns;
    inline for (comptime .{ checkerKeyFor(slots + 1, stamps), checkerKeyFor(slots, &.{"another_stamp"}) }) |checker| {
        try std.testing.expect(!comptime keyHolds(.{ .checker = checker, .tables = &.{} }));
    }
}

test "tableDigest moves with every field of a table, a column and an index, and with the table's indexes" {
    const catalog = @import("catalog.zig");
    const fixture = struct {
        const column: catalog.Column = .{
            .name = "c",
            .text_role = .exact,
            .type = .{ .text = .{ .min = 1, .max = 2 } },
            .nullable = true,
            .default = "'a'",
            .range = .{ .min = 1, .max = 2 },
            .initial = "a-z",
            .charset = "a-z",
            .check = .{ .int = 1 },
            .engines = .sqlite,
            .sqlite_added = true,
            .holds = .value,
        };
        const table: catalog.Table = .{
            .name = "t",
            .columns = &.{ column, column },
            .primary_key = &.{"c"},
            .uniques = &.{&.{"c"}},
            .foreign_keys = &.{catalog.references("c", "u", &.{"d"})},
            .owned_through = &.{catalog.references("c", "u", &.{"d"})},
            .owner = "c",
            .checks = &.{.{ .int = 1 }},
            .relation_checks = &.{.{ .name = "r", .rule = .{ .int = 1 } }},
            .without_rowid = true,
            .engines = .mysql,
        };
        const index: catalog.Index = .{ .mysql_fixed = &.{.{ .column = "c", .value = 1 }}, .name = "i", .table = "t", .columns = &.{"c"}, .unique = true, .where = "c IS NOT NULL" };
    };
    try expectEveryFieldMoves(fixture.column);
    try expectEveryFieldMoves(fixture.table);
    try expectEveryFieldMoves(fixture.index);
    const indexed = comptime for (schema.tables) |table| {
        if (std.mem.eql(u8, table.name, schema.indexes[0].table)) break table;
    } else unreachable;
    try std.testing.expect(comptime tableDigest(indexed.name).? != digestTable(indexed, &.{}));
    try std.testing.expect(comptime digestTable(fixture.table, &.{}) == digestTable(fixture.table, &schema.indexes));
    try std.testing.expectEqual(@as(?u64, null), comptime tableDigest("no_such_table"));
}

fn expectEveryFieldMoves(comptime value: anytype) !void {
    const T = @TypeOf(value);
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        const changed = comptime blk: {
            var copy = value;
            @field(copy, field) = mutated(@FieldType(T, field), @field(value, field));
            break :blk copy;
        };
        try std.testing.expect(comptime valueDigest(value) != valueDigest(changed));
    }
}

fn mutated(comptime T: type, comptime value: T) T {
    comptime {
        return switch (@typeInfo(T)) {
            .bool => !value,
            .int => value + 1,
            .@"enum" => |info| for (info.field_names) |name| {
                if (!std.mem.eql(u8, name, @tagName(value))) break @field(T, name);
            } else unreachable,
            .optional => if (value == null) @compileError("set the optional field non-null") else null,
            .pointer => if (T == []const u8) value ++ "x" else value[0 .. value.len - 1],
            .@"union" => |info| if (std.mem.eql(u8, @tagName(value), info.field_names[0])) @compileError("set the union to another tag") else @unionInit(T, info.field_names[0], {}),
            else => @compileError("no mutation for " ++ @typeName(T)),
        };
    }
}

test "fixture SQL meets the Store's own grammar, so MySQL takes what the build takes" {
    const written_read = "rsql: MySQL refuses a write whose subquery reads the table it writes (error 1093); read the value first and bind it";
    try std.testing.expectEqualStrings(written_read, comptime fixtureError("UPDATE session SET loaded_tool_set_id=(SELECT tool_set_id FROM session WHERE session_ref=?1) WHERE session_ref=?2").?);
    try std.testing.expectEqualStrings(written_read, comptime fixtureError("UPDATE admission SET admitted_at=2000 WHERE admission_id=(SELECT max(admission_id) FROM admission)").?);
    try std.testing.expectEqualStrings(written_read, comptime fixtureError("INSERT INTO command(command_key,command_seq) VALUES(?1,(SELECT coalesce(max(command_seq),0)+1 FROM command))").?);
    try std.testing.expectEqualStrings(written_read, comptime fixtureError("DELETE FROM turn WHERE turn_id IN (SELECT turn_id FROM turn)").?);
    try std.testing.expectEqualStrings(
        "rsql: MySQL takes WITH only after INSERT INTO t(columns); write INSERT INTO t(columns) WITH ... SELECT",
        comptime fixtureError("WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<2) INSERT INTO turn(turn_id) SELECT value FROM sequence").?,
    );
    try std.testing.expectEqualStrings("rsql: CAST converts differently on each engine", comptime fixtureError("SELECT CAST(store_id AS INTEGER) FROM store WHERE slot=1").?);
    try std.testing.expectEqualStrings("rsql: expected SELECT at 'VALUES'", comptime fixtureError("WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<2) SELECT value FROM sequence").?);
    try std.testing.expectEqualStrings("rsql: X'...' holds an even count of hex digits", comptime fixtureError("SELECT count(*) FROM content WHERE payload=X'ABC'").?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime fixtureError("INSERT INTO turn(turn_id) WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<2) SELECT value FROM sequence"));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime fixtureError("INSERT INTO model_call(operation_id,turn_id) SELECT 100+operation_id,turn_id FROM model_call WHERE operation_id=?1"));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime fixtureError("UPDATE session SET next_position=next_position+1; DELETE FROM action_operation"));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime fixtureError("UPDATE content_chunk SET bytes=zeroblob(length(bytes)) WHERE content_id=1"));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime fixtureError("SELECT count(*) FROM content WHERE payload=X'0A0b'"));
    try std.testing.expectEqualStrings(length_message, comptime fixtureError("UPDATE session SET workspace=zeroblob(length(workspace))").?);
}

test "a served slot never binds NULL, so NOT @served(x) agrees with rui_served" {
    const sqlite = @import("sqlite.zig");
    const c = sqlite.c;
    const text = comptime mysqlRendering("SELECT NOT @served(?1)").rendered.prepared();
    comptime var list: []const u8 = "?";
    inline for (1..statement_inputs.max_served) |_| list = list ++ ",?";
    try std.testing.expectEqualStrings("SELECT NOT (? IN (" ++ list ++ "))", text);
    var database: ?*c.sqlite3 = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open(":memory:", &database));
    defer _ = c.sqlite3_close(database);
    const statement = try sqlite.prepare(database.?, text);
    defer _ = c.sqlite3_finalize(statement);
    const providers = comptime std.enums.values(@import("../provider_name.zig").Provider);
    for (providers) |served_one| for (providers) |x| {
        _ = c.sqlite3_reset(statement);
        try sqlite.bindText(statement, 1, @tagName(x));
        for (0..statement_inputs.max_served) |slot| {
            const served_text = if (slot < providers.len and providers[slot] == served_one) @tagName(providers[slot]) else "";
            try sqlite.bindText(statement, @intCast(slot + 2), served_text);
        }
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
        try std.testing.expectEqual(c.SQLITE_INTEGER, c.sqlite3_column_type(statement, 0));
        try std.testing.expectEqual(@as(i64, @intFromBool(x != served_one)), c.sqlite3_column_int64(statement, 0));
    };
    _ = c.sqlite3_reset(statement);
    try sqlite.bindText(statement, 1, @tagName(providers[0]));
    for (2..statement_inputs.max_served + 2) |index| _ = c.sqlite3_bind_null(statement, @intCast(index));
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
    try std.testing.expectEqual(c.SQLITE_NULL, c.sqlite3_column_type(statement, 0));
}

test "MySQL expands @after, since it seeks only a row value's equality prefix" {
    try std.testing.expectEqualStrings("SELECT 1 WHERE c.a>?", comptime mysqlRendering("SELECT 1 WHERE @after(c.a,?2)").rendered.prepared());
    try std.testing.expectEqualStrings("SELECT 1 WHERE (c.a>? OR (c.a=? AND c.b>?))", comptime mysqlRendering("SELECT 1 WHERE @after(c.a,c.b,?2,?3)").rendered.prepared());
    const three = comptime mysqlRendering("SELECT 1 WHERE @after(a,b,c,?1,?2,?3)").rendered;
    try std.testing.expectEqualStrings("SELECT 1 WHERE (a>? OR (a=? AND b>?) OR (a=? AND b=? AND c>?))", comptime three.prepared());
    var arguments: [6]usize = undefined;
    var count: usize = 0;
    for (three.slots) |slot| switch (slot) {
        .argument, .exact => |k| {
            arguments[count] = k;
            count += 1;
        },
        else => unreachable,
    };
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 1, 0, 1, 2 }, arguments[0..count]);
}

test "MySQL rendering divides integers with DIV" {
    try std.testing.expectEqualStrings("(mask DIV 2)%2=1", comptime render(.mysql, "(mask/2)%2=1"));
}

test "a schema expression meets a statement's rules, and length() counts only a .bytes column" {
    const bytes: []const []const u8 = &.{"payload"};
    try std.testing.expectEqual(@as(?[]const u8, null), comptime expressionError("length(payload)=byte_length AND kind BETWEEN 1 AND 5", bytes));
    try std.testing.expectEqualStrings("rsql: length() counts characters of text on SQLite and bytes on MySQL; write @octets(x)", comptime expressionError("length(label)<=8", bytes).?);
    try std.testing.expectEqualStrings("rsql: no function ifnull of 2 arguments; Rui SQL calls only `functions`", comptime expressionError("ifnull(label,'')<>''", bytes).?);
    try std.testing.expectEqualStrings("rsql: CAST converts differently on each engine", comptime expressionError("CAST(label AS BLOB)=x", bytes).?);
}

test "length() and an UPDATE that reads what its SET already wrote are refused on every dialect" {
    const Id = struct { id: u64 };
    try std.testing.expectEqualStrings(
        "rsql: length() counts characters of text on SQLite and bytes on MySQL; write @octets(x)",
        comptime statementError(.read, "SELECT length(digest) AS n FROM content WHERE content_id=?1", Id, struct { n: u64 }).?,
    );
    const reads = "rsql: SET reads private after assigning it, and MySQL assigns left to right; read it before the write or assign it last";
    try std.testing.expectEqualStrings(reads, comptime statementError(.write, "UPDATE content SET private=1,byte_length=private WHERE content_id=?1", Id, void).?);
    try std.testing.expectEqualStrings(reads, comptime statementError(.write, "UPDATE content SET private=1,byte_length=(SELECT content.private) WHERE content_id=?1", Id, void).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "UPDATE content SET byte_length=private,private=1 WHERE private=0 AND content_id=?1", Id, void));
}

test "non-portable text names its fix" {
    try std.testing.expectEqualStrings("rsql: 'GLOB' is not portable; write @charset(column,'set') or @initial(column,'set')", comptime portabilityError("x NOT GLOB '*[^a]*'", false).?);
    try std.testing.expectEqualStrings("rsql: 'typeof' is not portable; test IS NULL or IS NOT NULL", comptime portabilityError("typeof(x)='blob'", false).?);
    try std.testing.expectEqualStrings("rsql: 'unixepoch' is not portable; write @now, the Host's second", comptime portabilityError("at<=unixepoch()", false).?);
    try std.testing.expectEqualStrings("rsql: '||' is OR on MySQL; compute the text in Zig", comptime portabilityError("a||b='ab'", false).?);
    try std.testing.expectEqualStrings("rsql: 'IS' compares only with NULL; write @same(a,b) or @distinct(a,b)", comptime portabilityError("code IS 'x'", false).?);
    try std.testing.expectEqualStrings("rsql: 'IS' compares only with NULL; write @same(a,b) or @distinct(a,b)", comptime portabilityError("code IS NOT 1", false).?);
    try std.testing.expectEqualStrings("rsql: 'rowid' is SQLite's hidden key; name an explicit INTEGER key column", comptime portabilityError("rowid>1", true).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("rowid>1", false));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("a IS NULL AND b IS NOT NULL AND c='GLOB || IS 1' AND isolated=1", true));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("a-1>0 AND b/2<3 AND c='-- /* \"'", true));
}

test "comments and double quotes cannot hide text from the check" {
    const comment = "rsql: '--' comments hide text from this check; write the note as a Zig comment";
    try std.testing.expectEqualStrings(comment, comptime portabilityError("a>0 -- it's\n AND b GLOB 'x'", false).?);
    try std.testing.expectEqualStrings(comment, comptime portabilityError("a>0 --", false).?);
    try std.testing.expectEqualStrings("rsql: '/*' comments hide text from this check; write the note as a Zig comment", comptime portabilityError("a>0 /* it's */ AND b GLOB 'x'", false).?);
    try std.testing.expectEqualStrings("rsql: '\"' quotes a name on Postgres but a string on MySQL; write names bare and strings in single quotes", comptime portabilityError("\"a'\" GLOB 'x'", false).?);
}

test "reserved names are refused once checked" {
    try std.testing.expectEqualStrings("rsql: 'key' is reserved on some engine; rename it", comptime identifierError("key", true).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime identifierError("key", false));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime identifierError("meta_key", true));
}

test "statements are held to reserved names, rowid and comments" {
    try std.testing.expectEqualStrings("rsql: 'call' is reserved on some engine; rename it", comptime portabilityError("SELECT call.x FROM model_output_item call", reserved_names_checked).?);
    try std.testing.expectEqualStrings("rsql: 'groups' is reserved on some engine; rename it", comptime portabilityError("WITH groups AS (SELECT 1) SELECT * FROM groups", reserved_names_checked).?);
    try std.testing.expectEqualStrings("rsql: 'rowid' is SQLite's hidden key; name an explicit INTEGER key column", comptime portabilityError("SELECT max(rowid) FROM session", reserved_names_checked).?);
    try std.testing.expectEqualStrings("rsql: '--' comments hide text from this check; write the note as a Zig comment", comptime portabilityError("SELECT 1 -- call", reserved_names_checked).?);
}

test "only a type Read, Write or Page made counts as a typed statement" {
    const Real = Read(.{ .sql = "SELECT content_id FROM content WHERE content_id=?1", .Args = struct { content_id: u64 }, .Row = struct { content_id: Positive }, .cardinality = .optional });
    const Written = Write(.{ .sql = "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2)", .Args = struct { turn_id: u64, session: SessionHead }, .expect = .{ .at_most = 1 } });
    try std.testing.expect(comptime isStatement(Real));
    try std.testing.expect(comptime isStatement(Written));
    try std.testing.expect(comptime isStatement(TestCalls));
    try std.testing.expect(!comptime isStatement(struct {
        pub const kind = Written.kind;
        pub const made_from = Written.made_from;
        pub const sql: [:0]const u8 = "UPDATE session SET parent_ref=NULL";
    }));
    try std.testing.expect(!comptime isStatement(struct {
        pub const kind: StatementKind = .write;
        pub const sql: [:0]const u8 = "ROLLBACK";
    }));
    try std.testing.expect(!comptime isStatement(struct {
        pub const kind = Real.kind;
        pub const made_from = Real.made_from;
        pub const Args = Real.Args;
        pub const Row = Real.Row;
        pub const sql: [:0]const u8 = "DELETE FROM session";
    }));
    try std.testing.expect(!comptime isStatement(struct {}));
}

test "every word MySQL 8.4 reserves is a name Rui SQL refuses, unless the grammar reads it as a keyword" {
    try std.testing.expectEqualStrings("rsql: 'usage' is reserved on some engine; rename it", comptime portabilityError("WITH usage AS (SELECT 1 AS x) SELECT x FROM usage", reserved_names_checked).?);
    try std.testing.expectEqualStrings("rsql: 'match' is reserved on some engine; rename it", comptime portabilityError("SELECT x AS match FROM turn", reserved_names_checked).?);
    inline for (mysql_reserved) |word| {
        try std.testing.expectEqual(!isGrammarWord(word) or hasPlace(word), comptime identifierError(word, true) != null);
    }
}

test "a reserved word is a keyword only in its own place, and a name anywhere else" {
    @setEvalBranchQuota(20_000);
    const Case = struct { sql: []const u8, word: []const u8 };
    inline for ([_]Case{
        .{ .sql = "SELECT o.x FROM model_call offset", .word = "offset" },
        .{ .sql = "SELECT 1 AS offset", .word = "offset" },
        .{ .sql = "SELECT o.offset FROM model_call o", .word = "offset" },
        .{ .sql = "SELECT x FROM turn of", .word = "of" },
        .{ .sql = "SELECT x FROM turn order", .word = "order" },
        .{ .sql = "SELECT x FROM turn LIMIT x", .word = "LIMIT" },
        .{ .sql = "SELECT recursive FROM turn", .word = "recursive" },
        .{ .sql = "SELECT lead FROM turn", .word = "lead" },
        .{ .sql = "SELECT x AS rows FROM turn", .word = "rows" },
        .{ .sql = "SELECT sum(x) OVER (ORDER BY (SELECT range FROM t)) FROM turn", .word = "range" },
    }) |case| {
        try std.testing.expectEqualStrings("rsql: '" ++ case.word ++ "' is reserved on some engine; rename it", comptime portabilityError(case.sql, reserved_names_checked).?);
    }
    inline for ([_][]const u8{
        "SELECT x FROM turn ORDER BY x LIMIT ?1 OFFSET ?2",
        "SELECT x FROM turn order\nby x limit 9",
        "WITH RECURSIVE n(i) AS (SELECT 1) SELECT i FROM n",
        "SELECT lead(x) OVER (PARTITION BY y ORDER BY z), lag(x,1) OVER (ORDER BY z), rank() OVER (ORDER BY z) FROM turn",
        "SELECT sum(x) OVER (ORDER BY z ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM turn",
        "SELECT sum(x) OVER (ORDER BY z RANGE BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM turn",
    }) |sql| {
        try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError(sql, reserved_names_checked));
    }
}

test "an UPDATE accepts only an index of its own table on both engines" {
    const sql = "UPDATE session_inbox @index(session_inbox_source) SET position=1 WHERE target_ref=?1";
    const S = Write(.{ .sql = sql, .Args = struct { target: []const u8 }, .expect = .{ .at_most = 1 } });
    try std.testing.expectEqualStrings("UPDATE session_inbox INDEXED BY session_inbox_source SET updated_at=?2, position=1 WHERE target_ref=?1", S.sql);
    try std.testing.expectEqualStrings("UPDATE session_inbox FORCE INDEX (session_inbox_source) SET position=1 WHERE target_ref=?", comptime mysqlRendering(sql).rendered.prepared());
    try std.testing.expectEqualStrings("rsql: @index names an index of its own table, and session_inbox has no index turn_open", comptime statementError(.write, "UPDATE session_inbox @index(turn_open) SET position=1 WHERE target_ref=?1", struct { target: []const u8 }, void).?);
}

test "an @rows UPDATE takes an index of its own table before its join on both engines" {
    const Args = RowList(struct { turn_id: u64, session: change_ring.Id, cutoff: u64 });
    const hinted = Write(.{
        .sql = "UPDATE admission @index(admission_session_order) SET turn_id=batch.turn_id FROM @rows(?1) batch WHERE admission.session_ref=batch.session AND admission_id<=batch.cutoff",
        .Args = Args,
        .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
    });
    const mysql = comptime hinted.mysql.prepared();
    try std.testing.expect(std.mem.startsWith(u8, mysql, "UPDATE JSON_TABLE("));
    try std.testing.expect(std.mem.indexOf(u8, mysql, " STRAIGHT_JOIN admission FORCE INDEX (admission_session_order) ON admission.session_ref=batch.session AND ") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql, " ON admission.session_ref=batch.session AND admission_id<=batch.cutoff SET admission.updated_at=?, admission.turn_id=batch.turn_id") != null);
    try std.testing.expect(std.mem.startsWith(u8, comptime sqliteOne(hinted).?, "UPDATE admission INDEXED BY admission_session_order SET "));
    const plain = Write(.{
        .sql = "UPDATE admission SET turn_id=batch.turn_id FROM @rows(?1) batch WHERE admission.session_ref=batch.session AND admission_id<=batch.cutoff",
        .Args = Args,
        .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
    });
    try std.testing.expect(std.mem.indexOf(u8, comptime plain.mysql.prepared(), "FORCE INDEX") == null);
    try std.testing.expect(std.mem.indexOf(u8, comptime plain.mysql.prepared(), " STRAIGHT_JOIN admission ON admission.session_ref=batch.session") != null);
}

test "a typed statement renders @now after its Args, @session as its parameter and @index as INDEXED BY" {
    const S = Read(.{
        .sql = "SELECT action_id FROM action_operation @index(action_operation_ready) WHERE action_id>?1 AND attempt_at<=@now",
        .Args = struct { after: u64 },
        .Row = struct { action_id: Positive },
        .cardinality = .optional,
    });
    try std.testing.expectEqualStrings("SELECT action_id FROM action_operation INDEXED BY action_operation_ready WHERE action_id>?1 AND attempt_at<=?2", S.sql);
    try std.testing.expect(S.uses_now);
    const W = Write(.{
        .sql = "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2)",
        .Args = struct { turn_id: u64, session: SessionHead },
        .expect = .{ .at_most = 1 },
    });
    try std.testing.expectEqualStrings("UPDATE turn SET updated_at=?3, outcome_at=?3 WHERE turn_id=?1 AND session_ref=?2", W.sql);
    try std.testing.expectEqualStrings("session", W.session_fields[0]);
}

test "rsql stamps every write: an INSERT sets created_at and updated_at to @now, an UPDATE sets updated_at" {
    try std.testing.expectEqualStrings("INSERT INTO turn(turn_id,code,created_at,updated_at) VALUES(?1,(SELECT 1),@now,@now)", comptime stamped(.sqlite, "INSERT INTO turn(turn_id,code) VALUES(?1,(SELECT 1))"));
    try std.testing.expectEqualStrings(
        "INSERT INTO turn(turn_id,created_at,updated_at) WITH n(v) AS (SELECT 1 FROM store) SELECT v,@now,@now FROM n WHERE v>(SELECT 0 FROM store) UNION ALL SELECT 2,@now,@now",
        comptime stamped(.sqlite, "INSERT INTO turn(turn_id) WITH n(v) AS (SELECT 1 FROM store) SELECT v FROM n WHERE v>(SELECT 0 FROM store) UNION ALL SELECT 2"),
    );
    try std.testing.expectEqualStrings("UPDATE turn SET updated_at=@now, outcome_at=@now WHERE turn_id=?1", comptime stamped(.sqlite, "UPDATE turn SET outcome_at=@now WHERE turn_id=?1"));
    try std.testing.expectEqualStrings("DELETE FROM turn WHERE turn_id=?1", comptime stamped(.sqlite, "DELETE FROM turn WHERE turn_id=?1"));
    try std.testing.expectEqualStrings("INSERT INTO content(content_id) VALUES(?1)", comptime stamped(.sqlite, "INSERT INTO content(content_id) VALUES(?1)"));
    try std.testing.expectEqualStrings("INSERT INTO content(content_id,created_at,updated_at) VALUES(?1,@now,@now)", comptime stamped(.mysql, "INSERT INTO content(content_id) VALUES(?1)"));
    try std.testing.expectEqualStrings("rsql: rsql writes created_at itself; drop it from the statement", comptime stampError("INSERT INTO session(session_ref,created_at) VALUES(?1,@now)").?);
    try std.testing.expectEqualStrings("rsql: rsql writes updated_at itself; drop it from the statement", comptime stampError("UPDATE turn SET code=?2, updated_at=?3 WHERE turn_id=?1").?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime stampError("UPDATE turn SET code=(SELECT created_at FROM session) WHERE turn_id=?1"));
}

test "@now inside a string literal is text, not the Host's second" {
    const S = Read(.{
        .sql = "SELECT content_id FROM content WHERE content_id=?1 AND digest<>'@now'",
        .Args = struct { content_id: u64 },
        .Row = struct { content_id: Positive },
        .cardinality = .optional,
    });
    try std.testing.expect(!S.uses_now);
    try std.testing.expectEqualStrings("SELECT content_id FROM content WHERE content_id=?1 AND digest<>'@now'", S.sql);
}

test "a typed statement's text must agree with its Args and Row" {
    const One = struct { a: u64 };
    const Two = struct { a: u64, b: u64 };
    try std.testing.expectEqualStrings("rsql: Args has 2 fields but the text binds up to ?1", comptime statementError(.read, "SELECT 1 FROM content WHERE content_id=?1", Two, One).?);
    try std.testing.expectEqualStrings("rsql: ?1 is never used", comptime statementError(.read, "SELECT 1 FROM content WHERE content_id=?2", Two, One).?);
    try std.testing.expectEqualStrings("rsql: the text selects 2 columns but Row has 1", comptime statementError(.read, "SELECT content_id,(SELECT max(a,b) FROM turn) FROM content WHERE content_id=?1", One, One).?);
    try std.testing.expectEqualStrings("rsql: the text selects 3 columns but Row has 1", comptime statementError(.read, "SELECT session_ref,workspace_key,next_position FROM session WHERE created_seq=?1", One, One).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, "SELECT " ++ session_head_columns ++ " FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE created_seq=?1", One, struct { head: SessionHead }));
    try std.testing.expectEqualStrings("rsql: a read is a SELECT", comptime statementError(.read, "UPDATE content SET private=0 WHERE content_id=1", struct {}, One).?);
}

test "a Row's fields are the SELECT's column names, in order" {
    const Id = struct { turn_id: u64 };
    const sql = "SELECT turn_id,operation_id FROM turn WHERE turn_id=?1";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, sql, Id, struct { turn_id: u64, operation_id: u64 }));
    try std.testing.expectEqualStrings("rsql: column 1 is turn_id but Row's field is operation_id", comptime statementError(.read, sql, Id, struct { operation_id: u64, turn_id: u64 }).?);
    try std.testing.expectEqualStrings("rsql: name column 1 with AS", comptime statementError(.read, "SELECT count(*) FROM turn WHERE turn_id=?1", Id, struct { total: u64 }).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, "SELECT count(*) AS total FROM turn WHERE turn_id=?1", Id, struct { total: u64 }));
    try std.testing.expectEqualStrings("rsql: column 2 is next_position but Row's field is workspace_key", comptime statementError(.read, "SELECT session_ref,next_position,workspace_key,head,provider,0 AS importing FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE created_seq=?1", Id, struct { head: SessionHead }).?);
    try std.testing.expectEqualStrings("rsql: a Row holds at most one SessionHead", comptime statementError(.read, "SELECT " ++ sessionHeadColumnsOf("session") ++ "," ++ sessionHeadColumnsOf("session") ++ " FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE created_seq=?1", Id, struct { a: SessionHead, b: SessionHead }).?);
}

test "a write names its Session with @session on its table's own session_ref" {
    const Turn = struct { turn_id: u64, session: SessionHead };
    const once = "rsql: a write to turn names its Session exactly once, as @session(?k)";
    const misplaced = "rsql: an UPDATE or DELETE names its Session as the conjunct session_ref=@session(?k) of its WHERE";
    try std.testing.expectEqualStrings(once, comptime statementError(.write, "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND ?2 IS NOT NULL", Turn, void).?);
    try std.testing.expectEqualStrings("rsql: the SessionHead ?k binds is used only in @session(?k)", comptime statementError(.write, "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2) AND ?2 IS NOT NULL", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE turn_id=?1 OR session_ref=@session(?2)", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE turn_id=?1 AND NOT session_ref=@session(?2)", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE turn_id=?1 AND session_ref<>@session(?2)", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE turn_id=?1 AND operation_id IN (SELECT operation_id FROM model_call WHERE session_ref=@session(?2))", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET session_ref=@session(?2) WHERE turn_id=?1", Turn, void).?);
    try std.testing.expectEqualStrings(misplaced, comptime statementError(.write, "UPDATE turn SET session_ref='x' WHERE turn_id=?1 AND session_ref=@session(?2)", Turn, void).?);
    try std.testing.expectEqualStrings("rsql: @session(?k) binds the one SessionHead field of Args", comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE session_ref=@session(?1) AND turn_id=?2", struct { turn_id: u64, session: SessionHead }, void).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2) AND (outcome_code IS NULL OR outcome_code='x')", Turn, void));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "DELETE FROM turn WHERE session_ref=@session(?2) AND turn_id=?1", Turn, void));

    const Stop = struct { key: []const u8, session: SessionHead, turn_id: u64 };
    const inserted = "rsql: an INSERT names its Session as the session_ref value of its VALUES row";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),?3,0,@now)", Stop, void));
    try std.testing.expectEqualStrings(inserted, comptime statementError(.write, "INSERT INTO command(session_ref,command_key,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),?3,0,@now)", Stop, void).?);
    try std.testing.expectEqualStrings(inserted, comptime statementError(.write, "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,coalesce(@session(?2),'x'),?3,0,@now)", Stop, void).?);
    const copied = copied_message;
    try std.testing.expectEqualStrings("rsql: an INSERT ... SELECT copies one Session's row; command names its Sessions otherwise", comptime statementError(.write, "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) SELECT ?1,@session(?2),?3,0,@now", Stop, void).?);

    const Copy = struct { session: SessionHead, key: []const u8 };
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE session_ref=@session(?1)", Copy, void));
    try std.testing.expectEqualStrings(copied, comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT ?2,revision,?2 FROM session WHERE session_ref=@session(?1)", Copy, void).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT s.session_ref,revision,?2 FROM session s WHERE session_ref=@session(?1)", Copy, void));
    try std.testing.expectEqualStrings(copied, comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session JOIN turn ON turn.session_ref=session.session_ref WHERE session_ref=@session(?1)", Copy, void).?);
    try std.testing.expectEqualStrings(comptime untiedMessage("session", "session"), comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE session_ref=@session(?1) OR revision=1", Copy, void).?);
    try std.testing.expectEqualStrings("rsql: an INSERT gives one value per column", comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision FROM session WHERE session_ref=@session(?1) AND ?2 IS NOT NULL", Copy, void).?);
    try std.testing.expectEqualStrings("rsql: an INSERT writes one VALUES row", comptime statementError(.write, "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),?3,0,@now),(?1,'other',?3,0,@now)", Stop, void).?);
}

test "a Message's write names only its target; the sender is data" {
    const Sent = struct { id: u64, session: SessionHead, key: []const u8, content_id: u64, position: u64, sender: []const u8 };
    const Person = struct { id: u64, session: SessionHead, key: []const u8, content_id: u64, position: u64 };
    const columns = "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,sender_session_ref) ";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, columns ++ "VALUES(?1,@session(?2),?3,?4,?5,@now,?6)", Sent, void));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, columns ++ "VALUES(?1,@session(?2),?3,?4,?5,@now,NULL)", Person, void));
    try std.testing.expectEqual(1, Write(.{ .sql = columns ++ "VALUES(?1,@session(?2),?3,?4,?5,@now,?6)", .Args = Sent, .expect = .{ .at_most = 1 } }).session_fields.len);

    const Both = struct { id: u64, session: SessionHead, key: []const u8, content_id: u64, position: u64, sender: SessionHead };
    try std.testing.expectEqualStrings("rsql: a write to admission names its Session exactly once, as @session(?k)", comptime statementError(.write, columns ++ "VALUES(?1,@session(?2),?3,?4,?5,@now,@session(?6))", Both, void).?);
    try std.testing.expectEqualStrings("rsql: an INSERT names its Session as the session_ref value of its VALUES row", comptime statementError(.write, columns ++ "VALUES(?1,NULL,?3,?4,?5,@now,@session(?2))", Person, void).?);
    try std.testing.expectEqualStrings("rsql: a write to admission names its Session exactly once, as @session(?k)", comptime statementError(.write, columns ++ "VALUES(?1,?2,?3,?4,?5,@now,NULL)", struct { id: u64, session: []const u8, key: []const u8, content_id: u64, position: u64 }, void).?);

    const Update = struct { turn_id: u64, session: SessionHead };
    const tie = "rsql: an UPDATE or DELETE names its Session as the conjunct session_ref=@session(?k) of its WHERE";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2) AND turn_id IS NULL", Update, void));
    try std.testing.expectEqualStrings(tie, comptime statementError(.write, "UPDATE admission SET turn_id=?1 WHERE sender_session_ref=@session(?2)", Update, void).?);
    try std.testing.expectEqualStrings("rsql: expected a name at '('", comptime statementError(.write, "UPDATE admission SET (sender_session_ref,turn_id)=(NULL,?1) WHERE session_ref=@session(?2)", Update, void).?);
    try std.testing.expectEqualStrings(tie, comptime statementError(.write, "UPDATE turn SET session_ref=(SELECT session_ref FROM session) WHERE turn_id=?1 AND session_ref=@session(?2)", Update, void).?);
}

test "a write to a table that carries no Sessions names no Session" {
    try std.testing.expectEqualStrings("rsql: content carries no Sessions; bind no SessionHead", comptime statementError(.write, "DELETE FROM content WHERE content_id=?1 AND ?2 IS NOT NULL", struct { id: u64, session: SessionHead }, void).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO content(content_id) VALUES(?1)", struct { turn_id: u64 }, void));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "DELETE FROM session_inbox WHERE target_ref=?1", struct { target: []const u8 }, void));
}

test "an INSERT of a row whose every Session column is null names no Session, and any other write to its table names one" {
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO command(command_key,kind,target) VALUES(?1,1,?2)", struct { key: []const u8, target: []const u8 }, void));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, "INSERT INTO command(command_key,session_ref) VALUES(?1,NULL)", struct { key: []const u8 }, void));
    try std.testing.expectEqualStrings("rsql: an INSERT names its Session as the session_ref value of its VALUES row", comptime statementError(.write, "INSERT INTO command(command_key,session_ref) VALUES(?1,?2)", struct { key: []const u8, session: []const u8 }, void).?);
    try std.testing.expectEqualStrings("rsql: a write to command names its Session exactly once, as @session(?k)", comptime statementError(.write, "DELETE FROM command WHERE command_key=?1", struct { key: []const u8 }, void).?);
}

test "typed statements are held to the dialect rules" {
    const None = struct {};
    try std.testing.expectEqualStrings("rsql: 'INDEXED' is not portable; write @index(name)", comptime statementError(.read, "SELECT 1 FROM turn INDEXED BY turn_unpositioned", None, struct { a: u64 }).?);
    try std.testing.expectEqualStrings("rsql: 'RETURNING' is not portable; the Host allocates identities; read facts in an earlier round", comptime statementError(.write, "DELETE FROM content RETURNING content_id", None, void).?);
    try std.testing.expectEqualStrings("rsql: 'unixepoch' is not portable; write @now, the Host's second", comptime statementError(.write, "UPDATE content SET private=unixepoch()", None, void).?);
    try std.testing.expectEqualStrings("rsql: 'INSERT OR' is not portable; read in an earlier round, then guard the write", comptime statementError(.write, "INSERT OR IGNORE INTO content(content_id) VALUES(1)", None, void).?);
    try std.testing.expectEqualStrings("rsql: 'IS' compares only with NULL; write @same(a,b) or @distinct(a,b)", comptime statementError(.write, "UPDATE content SET private=1 WHERE private IS 0", None, void).?);
}

fn oneRow(comptime sql: []const u8) bool {
    return returnsOneRow(parse(sql).accepted.statement.select);
}

test "a read is keyed to one row only when keys pin every table it reads" {
    try std.testing.expect(comptime oneRow("SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND private=?3 AND slot=?4"));
    try std.testing.expect(comptime oneRow("SELECT s.session_ref FROM turn t JOIN session s ON s.session_ref=t.session_ref WHERE t.turn_id=?1 AND (?2 IS NULL OR t.operation_id=?2)"));
    try std.testing.expect(comptime oneRow("SELECT o.turn_id FROM action_operation a JOIN model_call o ON o.operation_id=a.parent_operation_id WHERE a.action_id=?1"));
    try std.testing.expect(comptime oneRow("SELECT a.action_id FROM action_operation a LEFT JOIN turn t ON t.turn_id=?2 WHERE (a.action_id=?1)"));
    try std.testing.expect(!comptime oneRow("SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2"));
    try std.testing.expect(!comptime oneRow("SELECT turn_id FROM turn WHERE turn_id<=?1"));
    try std.testing.expect(!comptime oneRow("SELECT turn_id FROM turn WHERE turn_id=?1 OR turn_id=?2"));
    try std.testing.expect(!comptime oneRow("SELECT turn_id FROM turn WHERE session_ref=?1 AND outcome_code IS NULL"));
    try std.testing.expect(!comptime oneRow("SELECT o.turn_id FROM action_operation a JOIN model_call o ON o.operation_id=a.parent_operation_id WHERE action_id=?1"));
    try std.testing.expect(!comptime oneRow("SELECT a.action_id FROM model_call o JOIN action_operation a ON a.parent_operation_id=o.operation_id WHERE o.operation_id=?1"));
    try std.testing.expect(comptime oneRow("SELECT turn_id FROM turn WHERE turn_id<=?1 ORDER BY turn_id LIMIT 1"));
    try std.testing.expect(!comptime oneRow("SELECT turn_id FROM turn WHERE turn_id<=?1 ORDER BY turn_id LIMIT 2"));
    try std.testing.expect(!comptime oneRow("SELECT turn_id FROM turn WHERE turn_id IN (SELECT turn_id FROM turn LIMIT 1)"));
    try std.testing.expect(comptime oneRow("SELECT EXISTS(SELECT 1 FROM session WHERE session_ref=?1) AS taken"));
}

test "a copy's @session(?k) pins a key column as a parameter does" {
    const copy = "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE session_ref=@session(?1)";
    try std.testing.expect(comptime returnsOneRow(parse(copy).accepted.statement.insert.values.select));
    const turns = "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,turn_id,?2 FROM turn WHERE session_ref=@session(?1)";
    try std.testing.expect(!comptime returnsOneRow(parse(turns).accepted.statement.insert.values.select));
}

test "the review's two inputs are refused" {
    try std.testing.expectEqualStrings("rsql: a read with a compound SELECT declares .compound = true", comptime statementError(.read, "SELECT 1 AS a UNION ALL SELECT 2 AS a", struct {}, struct { a: u64 }).?);
    try std.testing.expectEqualStrings("rsql: a write holds no compound SELECT", comptime statementError(
        .write,
        "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE session_ref=@session(?1) AND 1 UNION ALL SELECT 'zzzzzz',1,?2",
        struct { session: SessionHead, key: []const u8 },
        void,
    ).?);
}

test "a compound SELECT stands only where the read declares it, and never counts as one row" {
    const Compound = Read(.{ .sql = "SELECT 1 AS a UNION ALL SELECT 2 AS a", .Args = struct {}, .Row = struct { a: u64 }, .cardinality = .{ .at_most = 2 }, .compound = true });
    try std.testing.expect(!Compound.single_row);
    try std.testing.expectEqualStrings("rsql: .compound = true, but the text has no compound SELECT", comptime check(.read, "SELECT 1 AS a", struct {}, struct { a: u64 }, true).refused);
    try std.testing.expectEqualStrings("rsql: a read with a compound SELECT declares .compound = true", comptime statementError(.read, "SELECT turn_id FROM turn WHERE turn_id IN (SELECT 1 UNION SELECT 2)", struct {}, struct { turn_id: u64 }).?);
}

test "the Session tie reads the WHERE's conjuncts, not the tokens around the marker" {
    try std.testing.expectEqualStrings(
        "rsql: an UPDATE or DELETE names its Session as the conjunct session_ref=@session(?k) of its WHERE",
        comptime statementError(.write, "UPDATE turn SET outcome_at=1 WHERE CASE WHEN turn_id=?1 AND session_ref=@session(?2) AND outcome_code IS NULL THEN 0 ELSE 1 END", struct { turn_id: u64, session: SessionHead }, void).?,
    );
}

test "a copy's SELECT is one Session's row" {
    const Copy = struct { session: SessionHead, key: []const u8 };
    try std.testing.expectEqualStrings(comptime untiedMessage("session", "session"), comptime statementError(.write, "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE CASE WHEN revision=0 AND session_ref=@session(?1) AND revision=0 THEN 0 ELSE 1 END", Copy, void).?);
}

test "a LEFT JOIN's ON pins only its own table" {
    try std.testing.expect(!comptime oneRow("SELECT a.action_id FROM action_operation a LEFT JOIN turn t ON a.action_id=?1 AND t.turn_id=?2"));
    try std.testing.expect(comptime oneRow("SELECT a.action_id FROM action_operation a LEFT JOIN turn t ON t.turn_id=a.action_id WHERE a.action_id=?1"));
    try std.testing.expect(!comptime oneRow("SELECT 1 AS a UNION ALL SELECT 2 AS a"));
}

test "a compound SELECT holds at most max_compound_terms terms, nested or not" {
    const four = "SELECT 1 AS a UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4";
    try std.testing.expect(comptime check(.read, four, struct {}, struct { a: u64 }, true) == .accepted);
    const refused = "rsql: a compound SELECT has 5 terms, over the 4 a SQLite Store prepares";
    try std.testing.expectEqualStrings(refused, comptime check(.read, four ++ " UNION ALL SELECT 5", struct {}, struct { a: u64 }, true).refused);
    try std.testing.expectEqualStrings(refused, comptime check(.read, "SELECT turn_id FROM turn WHERE turn_id IN (" ++ four ++ " UNION SELECT 5)", struct {}, struct { turn_id: u64 }, true).refused);
    try std.testing.expectEqualStrings(refused, comptime check(.read, "WITH t(a) AS (" ++ four ++ " UNION SELECT 5) SELECT a FROM t", struct {}, struct { a: u64 }, true).refused);
}

test "a compound's column names are its first SELECT's" {
    try std.testing.expectEqualStrings("rsql: column 1 is b but Row's field is a", comptime check(.read, "SELECT 1 AS b UNION ALL SELECT 2 AS a", struct {}, struct { a: u64 }, true).refused);
}

test "every parameter is ?N, so the count sees each one" {
    try std.testing.expectEqualStrings("rsql: expected an expression at ':'", comptime statementError(.read, "SELECT turn_id FROM turn WHERE turn_id=?1 AND operation_id=:x", struct { id: u64 }, struct { turn_id: u64 }).?);
    try std.testing.expectEqualStrings("rsql: write parameters as ?N", comptime statementError(.read, "SELECT turn_id FROM turn WHERE turn_id=?", struct { id: u64 }, struct { turn_id: u64 }).?);
}

test "a marker stands only where it means something" {
    try std.testing.expectEqualStrings("rsql: @now takes no arguments", comptime statementError(.write, "UPDATE content SET private=@now(1) WHERE content_id=?1", struct { id: u64 }, void).?);
    try std.testing.expectEqualStrings(
        "rsql: @index names an index of its own table, and turn has no index model_call_compaction_bases",
        comptime statementError(.read, "SELECT turn_id FROM turn @index(model_call_compaction_bases) WHERE turn_id=?1", struct { id: u64 }, struct { turn_id: u64 }).?,
    );
    try std.testing.expectEqualStrings("rsql: @index(name) stands only after its table", comptime statementError(.read, "SELECT turn_id FROM turn WHERE turn_id=?1 AND @index(turn_unpositioned) IS NULL", struct { id: u64 }, struct { turn_id: u64 }).?);
    try std.testing.expectEqualStrings("rsql: unknown marker @nope", comptime statementError(.read, "SELECT turn_id FROM turn WHERE turn_id=@nope(?1)", struct { id: u64 }, struct { turn_id: u64 }).?);
    try std.testing.expectEqualStrings("rsql: @same takes 2 arguments", comptime statementError(.read, "SELECT turn_id FROM turn WHERE @same(turn_id)", struct {}, struct { turn_id: u64 }).?);
    try std.testing.expectEqualStrings("rsql: @count_where takes 1 arguments", comptime statementError(.read, "SELECT @count_where(turn_id,1) AS n FROM turn", struct {}, struct { n: u64 }).?);
    try std.testing.expectEqualStrings("rsql: @max_where takes 2 arguments", comptime statementError(.read, "SELECT @max_where(turn_id) AS n FROM turn", struct {}, struct { n: u64 }).?);
}

test "text outside the grammar is refused at the token the parser stopped at" {
    const Id = struct { id: u64 };
    const Turn = struct { turn_id: u64 };
    try std.testing.expectEqualStrings("rsql: expected an expression at '*'", comptime statementError(.read, "SELECT * FROM turn WHERE turn_id=?1", Id, Turn).?);
    try std.testing.expectEqualStrings("rsql: expected the end at ','", comptime statementError(.read, "SELECT t.turn_id FROM turn t, session s WHERE t.turn_id=?1", Id, Turn).?);
    try std.testing.expectEqualStrings("rsql: no table named turns", comptime statementError(.read, "SELECT turn_id FROM turns WHERE turn_id=?1", Id, Turn).?);
    try std.testing.expectEqualStrings("rsql: expected WHERE at the end", comptime statementError(.write, "DELETE FROM content", struct {}, void).?);
    try std.testing.expectEqualStrings("rsql: expected the end at 'turn_id'", comptime statementError(.read, "SELECT turn_id FROM turn t turn_id", struct {}, Turn).?);
    try std.testing.expectEqualStrings("rsql: a WITH name is never a table's: session", comptime statementError(.read, "WITH session AS (SELECT 1 AS turn_id) SELECT turn_id FROM session", struct {}, Turn).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, "WITH recent(turn_id) AS (SELECT turn_id FROM turn) SELECT turn_id FROM recent WHERE turn_id=?1", Id, Turn));
}

test "@after is one comparison for one key column, and a row value for more" {
    try std.testing.expectEqualStrings("t.turn_id>?2", comptime render(.sqlite, "@after(t.turn_id,?2)"));
    try std.testing.expectEqualStrings("(c.operation_id,c.call_ordinal)>(?2,?3)", comptime render(.sqlite, "@after(c.operation_id,c.call_ordinal,?2,?3)"));
    const Turn = struct { turn_id: u64 };
    const Two = struct { session: []const u8, a: u64, b: u64 };
    try std.testing.expectEqualStrings(
        "rsql: @after takes k qualified columns, then k parameters ?N",
        comptime statementError(.read, "SELECT t.turn_id FROM turn t WHERE t.session_ref=?1 AND @after(t.turn_id,?2,?3)", Two, Turn).?,
    );
    try std.testing.expectEqualStrings(
        "rsql: @after takes k qualified columns, then k parameters ?N",
        comptime statementError(.read, "SELECT t.turn_id FROM turn t WHERE t.session_ref=?1 AND @after(turn_id,?2)", struct { session: []const u8, a: u64 }, Turn).?,
    );
    try std.testing.expectEqualStrings(row_value_message, comptime statementError(.read, "SELECT turn_id FROM turn WHERE session_ref=?1 AND (turn_id,input_cutoff)>(?2,?3)", Two, Turn).?);
}

const TestCalls = Page(.{
    .arms = &.{.{ .on = .{ .sqlite_index = "model_output_call_order" }, .alias = "tool_call", .columns = "tool_call.item_ordinal" }},
    .Row = struct { operation_id: Positive, call_ordinal: u64, item_ordinal: u64 },
    .take = 8,
});

test "a Page derives its text, Args and next keyset from the index it walks" {
    try std.testing.expectEqualStrings(
        "SELECT tool_call.operation_id AS operation_id,tool_call.call_ordinal AS call_ordinal,tool_call.item_ordinal " ++
            "FROM model_output_item tool_call INDEXED BY model_output_call_order " ++
            "WHERE tool_call.session_ref=?1 AND (tool_call.call_ordinal IS NOT NULL) AND (tool_call.operation_id,tool_call.call_ordinal)>(?2,?3) ORDER BY operation_id,call_ordinal LIMIT 9",
        TestCalls.sql,
    );
    try std.testing.expect(std.mem.indexOf(u8, comptime TestCalls.mysql.prepared(), "tool_call.item_kind=3 AND tool_call.call_ordinal IS NOT NULL") != null);
    try std.testing.expectEqual(@as(u16, 9), TestCalls.limit);
    const Results = Page(.{
        .arms = &.{
            .{ .on = .{ .sqlite_index = "model_output_call_results" }, .alias = "tool_call", .columns = "tool_call.call_ordinal" },
            .{ .on = .{ .index = "action_operation_session_results" }, .alias = "action", .keeps = "acceptance_position IS NOT NULL AND background_position IS NULL", .columns = "action.call_ordinal" },
        },
        .Row = struct { operation_id: Positive, acceptance_position: Positive, call_ordinal: u64 },
        .take = 8,
    });
    try std.testing.expectEqualStrings(
        "SELECT tool_call.operation_id AS operation_id,tool_call.acceptance_position AS acceptance_position,tool_call.call_ordinal " ++
            "FROM model_output_item tool_call INDEXED BY model_output_call_results " ++
            "WHERE tool_call.session_ref=?1 AND (tool_call.acceptance_position IS NOT NULL) AND (tool_call.operation_id,tool_call.acceptance_position)>(?2,?3) " ++
            "UNION ALL SELECT action.parent_operation_id AS operation_id,action.acceptance_position AS acceptance_position,action.call_ordinal " ++
            "FROM action_operation action INDEXED BY action_operation_session_results " ++
            "WHERE action.session_ref=?1 AND action.acceptance_position IS NOT NULL AND action.background_position IS NULL AND (action.parent_operation_id,action.acceptance_position)>(?2,?3) " ++
            "ORDER BY operation_id,acceptance_position LIMIT 9",
        Results.sql,
    );
    const mysql = comptime Results.mysql.prepared();
    try std.testing.expect(std.mem.indexOf(u8, mysql, "FORCE INDEX (model_output_call_results)") == null);
    try std.testing.expect(std.mem.indexOf(u8, mysql, "FORCE INDEX (action_operation_session_results)") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql, "tool_call.item_kind=3 AND tool_call.action_kind IS NULL AND tool_call.acceptance_position IS NOT NULL") != null);
    const Interruptions = Page(.{
        .arms = &.{.{ .on = .{ .index = "command_target_order" }, .alias = "command", .fixed = &.{.{ .column = "kind", .value = "4" }}, .columns = "command.accepted" }},
        .Row = struct { command_seq: Positive, accepted: bool },
        .take = 256,
    });
    try std.testing.expectEqualStrings(
        "SELECT command.command_seq AS command_seq,command.accepted FROM command command INDEXED BY command_target_order " ++
            "WHERE command.target=?1 AND command.kind=4 AND command.command_seq>?2 ORDER BY command_seq LIMIT 257",
        Interruptions.sql,
    );
    try std.testing.expect(Interruptions.page_walk.arms[0].prefix.len == 2);
}

test "a Page's next keyset is the row's key, and a row not after the last is refused" {
    const after: TestCalls.Args = .{ .session = "s", .operation_id = 4, .call_ordinal = 2 };
    const next = TestCalls.next(after, &.{ .operation_id = .of(4), .call_ordinal = 3, .item_ordinal = 0 }).?;
    try std.testing.expectEqualStrings("s", next.session);
    try std.testing.expectEqual(@as(u64, 4), next.operation_id);
    try std.testing.expectEqual(@as(u64, 3), next.call_ordinal);
    try std.testing.expectEqual(@as(u64, 0), TestCalls.next(.{ .session = "s" }, &.{ .operation_id = .of(5), .call_ordinal = 0, .item_ordinal = 0 }).?.call_ordinal);
    try std.testing.expect(TestCalls.next(after, &.{ .operation_id = .of(5), .call_ordinal = 0, .item_ordinal = 0 }) != null);
    try std.testing.expect(TestCalls.next(after, &.{ .operation_id = .of(4), .call_ordinal = 2, .item_ordinal = 0 }) == null);
    try std.testing.expect(TestCalls.next(after, &.{ .operation_id = .of(3), .call_ordinal = 9, .item_ordinal = 0 }) == null);
}

test "a Page refuses a key or a join that would let a chunk read rows it does not take" {
    const CallKey = struct { operation_id: Positive, call_ordinal: u64 };
    const calls: Ordered = .{ .sqlite_index = "model_output_call_order" };
    try std.testing.expectEqualStrings("rsql: a Page's joins are LEFT JOINs, so every row of its walked range is a row of the list", comptime pageSpecError(.{
        .arms = &.{.{ .on = calls, .alias = "tool_call", .columns = "", .joins = "CROSS JOIN content name_content ON name_content.content_id=tool_call.name_content_id" }},
        .Row = CallKey,
        .take = 8,
    }).?);
    try std.testing.expectEqualStrings("rsql: expected the end at 'WHERE'", comptime pageSpecError(.{
        .arms = &.{.{ .on = calls, .alias = "tool_call", .columns = "", .joins = "LEFT JOIN content name_content ON name_content.content_id=tool_call.name_content_id WHERE name_content.private=0" }},
        .Row = CallKey,
        .take = 8,
    }).?);
    try std.testing.expectEqualStrings("rsql: a Page's Row starts with its first key column, a Positive, so the zero key is before every row", comptime pageSpecError(.{
        .arms = &.{.{ .on = calls, .alias = "tool_call", .columns = "" }},
        .Row = struct { operation_id: u64, call_ordinal: u64 },
        .take = 8,
    }).?);
    try std.testing.expectEqualStrings("rsql: a Page's key column after the first is NOT NULL, or its index's predicate or its arm's keeps states it, and stop_position is neither", comptime pageSpecError(.{
        .arms = &.{.{ .on = .{ .index = "command_stop_exclusion" }, .alias = "stop", .columns = "" }},
        .Row = struct { admission_cutoff: Positive, stop_position: u64 },
        .take = 8,
    }).?);
    try std.testing.expectEqualStrings("rsql: a Page's fixed columns are its index's columns after the first, in order, and command_seq is not", comptime pageSpecError(.{
        .arms = &.{.{ .on = .{ .index = "command_target_order" }, .alias = "command", .fixed = &.{.{ .column = "command_seq", .value = "1" }}, .columns = "" }},
        .Row = struct { kind: Positive },
        .take = 8,
    }).?);
    try std.testing.expectEqualStrings("rsql: every arm of a Page has a key of one length", comptime pageSpecError(.{
        .arms = &.{ .{ .on = calls, .alias = "tool_call", .columns = "" }, .{ .on = .{ .index = "action_operation_session_order" }, .alias = "action", .columns = "" } },
        .Row = CallKey,
        .take = 8,
    }).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime pageSpecError(.{
        .arms = &.{.{ .on = calls, .alias = "tool_call", .columns = "", .joins = "LEFT JOIN content name_content ON name_content.content_id=tool_call.name_content_id" }},
        .Row = CallKey,
        .take = 8,
    }));
}

test "row_number() requires an order and no frame" {
    const Turn = struct { session: []const u8 };
    const Numbered = struct { turn_id: u64, n: u64 };
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.read, "SELECT turn_id,row_number() OVER (ORDER BY turn_id DESC,operation_id) AS n FROM turn WHERE session_ref=?1", Turn, Numbered));
    const window = "rsql: row_number() orders rows without a frame, optionally partitioned by @rows.session";
    try std.testing.expectEqualStrings(window, comptime statementError(.read, "SELECT turn_id,row_number() OVER (PARTITION BY session_ref ORDER BY turn_id) AS n FROM turn WHERE session_ref=?1", Turn, Numbered).?);
    try std.testing.expectEqualStrings(window, comptime statementError(.read, "SELECT turn_id,row_number() OVER (ORDER BY turn_id ROWS UNBOUNDED PRECEDING) AS n FROM turn WHERE session_ref=?1", Turn, Numbered).?);
    try std.testing.expectEqualStrings(window, comptime statementError(.read, "SELECT turn_id,rank() OVER (ORDER BY turn_id) AS n FROM turn WHERE session_ref=?1", Turn, Numbered).?);
    try std.testing.expectEqualStrings(window, comptime statementError(.read, "SELECT turn_id,row_number(turn_id) OVER (ORDER BY turn_id) AS n FROM turn WHERE session_ref=?1", Turn, Numbered).?);
    try std.testing.expectEqualStrings(window, comptime statementError(.read, "SELECT turn_id,row_number() OVER () AS n FROM turn WHERE session_ref=?1", Turn, Numbered).?);
}

fn messagesCopy(comptime select: []const u8, comptime source: []const u8) []const u8 {
    return comptime entry_columns ++ messagesSelect(select, source);
}

const entry_columns = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_operation_id,content_id,recorded_at) ";

fn messagesSelect(comptime select: []const u8, comptime source: []const u8) []const u8 {
    return comptime "SELECT " ++ select ++ ",?3+row_number() OVER (ORDER BY admission_id),?4+row_number() OVER (ORDER BY admission_id)-1,1,?2,admission_id,NULL,NULL,content_id,@now " ++ source;
}

const MessagesCopy = struct { session: SessionHead, turn_id: u64, ordinal_base: u64, position_base: u64, first_admission: u64 };
const counted_copy: Expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } };

const tied_messages = "FROM admission WHERE session_ref=@session(?1) AND turn_id=?2 AND admission_id>=?5";
const SessionCopy = struct { session: SessionHead, key: []const u8 };
const one_copy: Expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } };

fn messagesWithContent(comptime content: []const u8, comptime source: []const u8) []const u8 {
    return comptime entry_columns ++ "SELECT session_ref,?3+row_number() OVER (ORDER BY admission_id),?4+row_number() OVER (ORDER BY admission_id)-1,1,?2,admission_id,NULL,NULL," ++
        content ++ ",@now " ++ source;
}

const SessionCase = struct { name: []const u8, rule: []const u8, legal: []const u8, refused: []const u8, Args: type, expect: Expect, message: []const u8 };

const session_cases = [_]SessionCase{
    .{ .name = "1 a parameter in the slot", .rule = "slot", .legal = messagesCopy("session_ref", tied_messages), .refused = messagesCopy("?2", tied_messages), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{ .name = "2 the marker in the slot", .rule = "slot", .legal = messagesCopy("session_ref", tied_messages), .refused = messagesCopy("@session(?1)", tied_messages), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{ .name = "4 the sender's column in the slot", .rule = "slot", .legal = messagesCopy("session_ref", tied_messages), .refused = messagesCopy("sender_session_ref", tied_messages), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{
        .name = "11 a WITH name's column in the slot",
        .rule = "slot",
        .legal = entry_columns ++ "WITH m AS (SELECT session_ref,turn_id,admission_id,content_id FROM admission WHERE session_ref=@session(?1)) " ++
            messagesSelect("w.session_ref", "FROM m JOIN admission w ON w.admission_id=m.admission_id WHERE w.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5"),
        .refused = entry_columns ++ "WITH m AS (SELECT session_ref,turn_id,admission_id,content_id FROM admission WHERE session_ref=@session(?1)) " ++
            messagesSelect("m.session_ref", "FROM m JOIN admission w ON w.admission_id=m.admission_id WHERE w.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = copied_message,
    },
    .{
        .name = "12 a column of a table without Sessions in the slot",
        .rule = "slot",
        .legal = messagesSelectJoin("m.session_ref", "session_inbox i ON i.target_ref=m.session_ref"),
        .refused = messagesSelectJoin("i.target_ref", "session_inbox i ON i.target_ref=m.session_ref"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = copied_message,
    },
    .{ .name = "14a a qualifier that names no source", .rule = "slot", .legal = messagesSelectJoin("m.session_ref", "turn t ON t.session_ref=m.session_ref"), .refused = messagesSelectJoin("x.session_ref", "turn t ON t.session_ref=m.session_ref"), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{ .name = "14b a bare column among two sources", .rule = "slot", .legal = messagesSelectJoin("m.session_ref", "turn t ON t.session_ref=m.session_ref"), .refused = messagesSelectJoin("session_ref", "turn t ON t.session_ref=m.session_ref"), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{ .name = "15a an expression of the column", .rule = "slot", .legal = messagesCopy("session_ref", tied_messages), .refused = messagesCopy("coalesce(session_ref,'x')", tied_messages), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{ .name = "15b an aggregate of the column", .rule = "slot", .legal = messagesCopy("session_ref", tied_messages), .refused = messagesCopy("max(session_ref)", tied_messages), .Args = MessagesCopy, .expect = counted_copy, .message = copied_message },
    .{
        .name = "3 the tie on the sender's column",
        .rule = "walk",
        .legal = messagesCopy("session_ref", tied_messages),
        .refused = messagesCopy("session_ref", "FROM admission WHERE sender_session_ref=@session(?1) AND turn_id=?2 AND admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "admission"),
    },
    .{ .name = "5a a joined table not tied", .rule = "walk", .legal = messagesSelectJoin("m.session_ref", "turn t ON t.session_ref=m.session_ref AND t.turn_id=m.turn_id"), .refused = messagesSelectJoin("m.session_ref", "turn t ON t.turn_id=m.turn_id"), .Args = MessagesCopy, .expect = counted_copy, .message = untiedMessage("turn", "t") },
    .{
        .name = "5b the copied table tied only through a join on another column",
        .rule = "walk",
        .legal = messagesCopy("m.session_ref", "FROM admission m JOIN turn t ON t.session_ref=m.session_ref WHERE t.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5"),
        .refused = messagesCopy("m.session_ref", "FROM admission m JOIN turn t ON t.turn_id=m.turn_id WHERE t.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "m"),
    },
    .{
        .name = "6 a tie in a LEFT JOIN's ON, which keeps every row on its left",
        .rule = "outer",
        .legal = messagesCopy("m.session_ref", "FROM admission m LEFT JOIN turn t ON t.session_ref=m.session_ref WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5"),
        .refused = messagesCopy("m.session_ref", "FROM admission m LEFT JOIN turn t ON t.session_ref=m.session_ref AND m.session_ref=@session(?1) WHERE m.turn_id=?2 AND m.admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "m"),
    },
    .{
        .name = "7 the tie inside OR",
        .rule = "walk",
        .legal = messagesCopy("session_ref", tied_messages),
        .refused = messagesCopy("session_ref", "FROM admission WHERE session_ref=@session(?1) OR turn_id=?2 AND admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "admission"),
    },
    .{
        .name = "8 the tie only inside a subquery",
        .rule = "walk",
        .legal = messagesCopy("session_ref", "FROM admission WHERE admission_id IN (SELECT admission_id FROM admission WHERE session_ref=@session(?1)) AND session_ref=@session(?1) AND turn_id=?2 AND admission_id>=?5"),
        .refused = messagesCopy("session_ref", "FROM admission WHERE admission_id IN (SELECT admission_id FROM admission WHERE session_ref=@session(?1)) AND turn_id=?2 AND admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "admission"),
    },
    .{
        .name = "9 the tie under NOT",
        .rule = "walk",
        .legal = messagesCopy("session_ref", tied_messages),
        .refused = messagesCopy("session_ref", "FROM admission WHERE NOT (session_ref<>@session(?1)) AND turn_id=?2 AND admission_id>=?5"),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "admission"),
    },
    .{
        .name = "A a subquery that reads another Session's revisions",
        .rule = "walk",
        .legal = "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,(SELECT max(r.revision) FROM session_revision r WHERE r.session_ref=session.session_ref),?2 FROM session WHERE session_ref=@session(?1) AND ?3 IS NOT NULL",
        .refused = "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,(SELECT max(r.revision) FROM session_revision r WHERE r.session_ref=?3),?2 FROM session WHERE session_ref=@session(?1) AND ?3 IS NOT NULL",
        .Args = struct { session: SessionHead, key: []const u8, other: []const u8 },
        .expect = one_copy,
        .message = untiedMessage("session_revision", "r"),
    },
    .{
        .name = "B a subquery that reads another Session's Messages",
        .rule = "walk",
        .legal = messagesWithContent("(SELECT o.content_id FROM admission o WHERE o.session_ref=admission.session_ref AND ?6 IS NOT NULL LIMIT 1)", tied_messages),
        .refused = messagesWithContent("(SELECT o.content_id FROM admission o WHERE o.session_ref=?6 LIMIT 1)", tied_messages),
        .Args = struct { session: SessionHead, turn_id: u64, ordinal_base: u64, position_base: u64, first_admission: u64, other: []const u8 },
        .expect = counted_copy,
        .message = untiedMessage("admission", "o"),
    },
    .{
        .name = "C a subquery tied to the sender's column",
        .rule = "walk",
        .legal = messagesWithContent("(SELECT o.content_id FROM admission o WHERE o.session_ref=admission.session_ref LIMIT 1)", tied_messages),
        .refused = messagesWithContent("(SELECT o.content_id FROM admission o WHERE o.session_ref=admission.sender_session_ref LIMIT 1)", tied_messages),
        .Args = MessagesCopy,
        .expect = counted_copy,
        .message = untiedMessage("admission", "o"),
    },
    .{
        .name = "D an UPDATE's subquery not tied to the row it writes",
        .rule = "walk",
        .legal = "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2) AND turn_id IS NULL AND NOT EXISTS(SELECT 1 FROM command stopped " ++
            "WHERE stopped.session_ref=admission.session_ref AND admission.admission_id<=stopped.admission_cutoff)",
        .refused = "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2) AND turn_id IS NULL AND NOT EXISTS(SELECT 1 FROM command stopped " ++
            "WHERE stopped.command_key=admission.command_key AND admission.admission_id<=stopped.admission_cutoff)",
        .Args = struct { turn_id: u64, session: SessionHead },
        .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
        .message = untiedMessage("command", "stopped"),
    },
    .{
        .name = "E an INSERT's VALUES subquery not tied",
        .rule = "walk",
        .legal = "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),(SELECT max(turn_id) FROM turn WHERE session_ref=@session(?2) AND operation_id=?3),0,@now)",
        .refused = "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),(SELECT max(turn_id) FROM turn WHERE operation_id=?3),0,@now)",
        .Args = struct { key: []const u8, session: SessionHead, operation_id: u64 },
        .expect = one_copy,
        .message = untiedMessage("turn", "turn"),
    },
};

fn messagesSelectJoin(comptime select: []const u8, comptime join: []const u8) []const u8 {
    return comptime messagesCopy(select, "FROM admission m JOIN " ++ join ++ " WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?5");
}

test "a copy takes session_ref from a table its SELECT reads, and every table a write reads is tied to its Session" {
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError(messagesCopy("session_ref", tied_messages ++ " ORDER BY admission_id"), MessagesCopy, counted_copy));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError(
        entry_columns ++ "SELECT session_ref,?3+row_number() OVER (ORDER BY revision),?4+row_number() OVER (ORDER BY revision)-1,2,?2,NULL,revision,NULL,instructions_content_id,@now " ++
            "FROM session_revision WHERE session_ref=@session(?1) AND revision>?5 AND revision<=?6 AND instructions_updated=1 ORDER BY revision",
        struct { session: SessionHead, turn_id: u64, ordinal_base: u64, position_base: u64, frontier: u64, revision: u64 },
        .{ .counted = .{ .otherwise = error.InstructionSelectionFailed } },
    ));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError("INSERT INTO session_revision(session_ref,revision,command_key) SELECT s.session_ref,revision,?2 FROM session s WHERE s.session_ref=@session(?1)", SessionCopy, one_copy));
    inline for (session_cases) |case| {
        if (comptime writeError(case.legal, case.Args, case.expect)) |message| {
            std.debug.print("{s}: the legal twin is refused: {s}\n", .{ case.name, message });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings(case.message, comptime writeError(case.refused, case.Args, case.expect) orelse "accepted");
    }
}

test "a copy's other refusals come from the rule that owns each" {
    const tied = "FROM admission WHERE session_ref=@session(?1) AND turn_id=?2 AND admission_id>=?5";
    try std.testing.expectEqualStrings("rsql: a write holds no compound SELECT", comptime writeError(messagesCopy("session_ref", tied ++ " UNION ALL SELECT 'zzzzzz',1,1,1,?2,1,NULL,NULL,1,1"), MessagesCopy, counted_copy).?);
    try std.testing.expectEqualStrings("rsql: the SessionHead ?k binds is used only in @session(?k)", comptime writeError(
        entry_columns ++ "SELECT session_ref,coalesce((SELECT max(entry_ordinal) FROM conversation_entry WHERE session_ref=?1),0)+row_number() OVER (ORDER BY admission_id)," ++
            "?3+row_number() OVER (ORDER BY admission_id)-1,1,?2,admission_id,NULL,NULL,content_id,@now FROM admission WHERE session_ref=@session(?1) AND turn_id=?2 AND admission_id>=?4",
        struct { session: SessionHead, turn_id: u64, position_base: u64, first_admission: u64 },
        counted_copy,
    ).?);
    const window = "rsql: row_number() orders rows without a frame, optionally partitioned by @rows.session";
    inline for (comptime .{
        "row_number() OVER (PARTITION BY turn_id ORDER BY admission_id)",
        "row_number() OVER (ORDER BY admission_id ROWS UNBOUNDED PRECEDING)",
        "rank() OVER (ORDER BY admission_id)",
    }) |numbered| try std.testing.expectEqualStrings(window, comptime writeError(
        entry_columns ++ "SELECT session_ref,?3+" ++ numbered ++ ",?4,1,?2,admission_id,NULL,NULL,content_id,@now " ++ tied,
        MessagesCopy,
        counted_copy,
    ).?);
    try std.testing.expectEqualStrings("rsql: an INSERT ... SELECT of more than one row declares .counted, so its caller states the count", comptime writeError(messagesCopy("session_ref", tied), MessagesCopy, .{ .exact = .{ .rows = 1, .otherwise = error.ProjectionFailed } }).?);
    try std.testing.expectEqualStrings("rsql: an INSERT ... SELECT of at most one row declares .exact or .at_most 1", comptime writeError(
        "INSERT INTO session_revision(session_ref,revision,command_key) SELECT session_ref,revision,?2 FROM session WHERE session_ref=@session(?1)",
        struct { session: SessionHead, key: []const u8 },
        counted_copy,
    ).?);
    const Stop = struct { key: []const u8, session: SessionHead, turn_id: u64 };
    const stop = "INSERT INTO command(command_key,session_ref,selected_turn_id,admission_cutoff,stopped_at) VALUES(?1,@session(?2),?3,0,@now)";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError(stop, Stop, one_copy));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError(stop, Stop, .{ .at_most = 1 }));
    try std.testing.expectEqualStrings(values_message, comptime writeError(stop, Stop, .{ .counted = .{ .otherwise = error.CorruptStore } }).?);
    try std.testing.expectEqualStrings(values_message, comptime writeError(stop, Stop, .{ .exact = .{ .rows = 2, .otherwise = error.CorruptStore } }).?);
    const Bind = struct { turn_id: u64, session: SessionHead };
    const counted_bind: Expect = .{ .counted = .{ .otherwise = error.SelectionChanged } };
    try std.testing.expectEqual(@as(?[]const u8, null), comptime writeError("UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2) AND turn_id IS NULL", Bind, counted_bind));
}

test "SQLite-only spellings MySQL would refuse at PREPARE are refused at build time" {
    const with_insert = "rsql: MySQL takes WITH only after INSERT INTO t(columns); write INSERT INTO t(columns) WITH ... SELECT";
    try std.testing.expectEqualStrings(with_insert, comptime portabilityError("WITH n(v) AS (SELECT 1) INSERT INTO turn(turn_id) SELECT v FROM n", false).?);
    try std.testing.expectEqualStrings(with_insert, comptime portabilityError("with a AS (SELECT (1)), b AS (SELECT 2) insert INTO turn(turn_id) SELECT 1", false).?);
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("INSERT INTO turn(turn_id) WITH n(v) AS (SELECT 1) SELECT v FROM n", false));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("WITH n(v) AS (SELECT 1) UPDATE turn SET turn_id=(SELECT v FROM n)", false));
    try std.testing.expectEqual(@as(?[]const u8, null), comptime portabilityError("WITH n(v) AS (SELECT 1) SELECT v FROM n", false));
    inline for (.{ "printf('%d',1)", "randomblob(8)", "strftime('%s','now')", "julianday('now')", "iif(1,2,3)" }) |call| {
        try std.testing.expect(comptime std.mem.indexOf(u8, portabilityError("SELECT " ++ call, false).?, "is not portable") != null);
    }
}

test "bytes marker compares text with content payload across dialects" {
    try std.testing.expectEqualStrings("CAST(tool.name AS BLOB)=name.payload", comptime render(.sqlite, "@bytes(tool.name)=@payload(name)"));
    try std.testing.expectEqualStrings(
        "CAST(tool.name AS BINARY)=CASE WHEN name.content_id IS NOT NULL THEN coalesce(name.head,X'') END",
        comptime render(.mysql, "@bytes(tool.name)=@payload(name)"),
    );
}

test "@index forces only named real-column MySQL indexes, after the table or alias" {
    inline for (.{
        .{ "SELECT revision FROM session_revision @index(session_revision_instructions) WHERE session_ref=?1 AND instructions_content_id=?2", "SELECT revision FROM session_revision FORCE INDEX (session_revision_instructions) WHERE session_ref=? AND instructions_content_id=?" },
        .{ "SELECT r.revision FROM session_revision r @index(session_revision_output_schema) WHERE r.session_ref=?1 AND r.output_schema_content_id=?2", "SELECT r.revision FROM session_revision r FORCE INDEX (session_revision_output_schema) WHERE r.session_ref=? AND r.output_schema_content_id=?" },
        .{ "SELECT m.admission_id FROM admission AS m @index(admission_session_order) WHERE m.session_ref=?1 AND m.turn_id>?2", "SELECT m.admission_id FROM admission AS m FORCE INDEX (admission_session_order) WHERE m.session_ref=? AND m.turn_id>?" },
        .{ "SELECT b.operation_id FROM model_call b @sqlite_index(model_call_context_history) WHERE b.operation_id>?1 AND b.attempt_at<=?2", "SELECT b.operation_id FROM model_call b  WHERE b.operation_id>? AND b.attempt_at<=?" },
        .{ "SELECT t.turn_id FROM turn t @index(turn_open) WHERE t.outcome_at=0 AND t.session_ref=?1 AND t.turn_id>?2", "SELECT t.turn_id FROM turn t FORCE INDEX (turn_open) WHERE t.outcome_at=0 AND t.session_ref=? AND t.turn_id>?" },
    }) |case| {
        const actual = comptime mysqlRendering(case[0]).rendered;
        try std.testing.expectEqualStrings(case[1], comptime actual.prepared());
        try std.testing.expectEqualDeep(@as([]const Slot, &.{ .{ .argument = 0 }, .{ .argument = 1 } }), actual.slots);
    }
}

test "MySQL unique hints use the owning table's inline key and leave SQLite to choose its autoindex" {
    const Range = Read(.{
        .sql = "SELECT created_seq FROM session @mysql_unique(created_seq) WHERE created_seq>?1 ORDER BY created_seq LIMIT 9",
        .Args = struct { start: u64 },
        .Row = struct { created_seq: Positive },
        .cardinality = .each,
    });
    try std.testing.expectEqualStrings("SELECT created_seq FROM session FORCE INDEX (created_seq) WHERE created_seq>? ORDER BY created_seq LIMIT 9", comptime Range.mysql.prepared());
    try std.testing.expectEqualStrings("SELECT created_seq FROM session  WHERE created_seq>?1 ORDER BY created_seq LIMIT 9", Range.sql);
    const Keyed = Read(.{
        .sql = "SELECT created_seq FROM session s @mysql_primary(session_ref) WHERE s.session_ref=?1",
        .Args = struct { session: []const u8 },
        .Row = Range.Row,
        .cardinality = .optional,
    });
    try std.testing.expectEqualStrings("SELECT created_seq FROM session s FORCE INDEX (PRIMARY) WHERE s.session_ref=?", comptime Keyed.mysql.prepared());
    try std.testing.expectEqualStrings("SELECT created_seq FROM session s  WHERE s.session_ref=?1", Keyed.sql);
    try std.testing.expectEqualStrings("rsql: @mysql_primary names the first column of its table's primary key, and session.workspace is not it", comptime statementError(.read, "SELECT created_seq FROM session @mysql_primary(workspace) WHERE created_seq>?1", Range.Args, Range.Row).?);
    try std.testing.expectEqualStrings("rsql: @mysql_unique names a key in schema.mysql_forced_uniques, and session.workspace is not one", comptime statementError(.read, "SELECT created_seq FROM session @mysql_unique(workspace) WHERE created_seq>?1", Range.Args, Range.Row).?);
}

test "index hints require the right engine and owning table, including Page arms" {
    inline for (.{
        .{ "index", "model_call_context_history", "sqlite_index" },
        .{ "sqlite_index", "model_call_admission", "index" },
    }) |case| {
        const marker_text = "@" ++ case[0] ++ "(" ++ case[1] ++ ")";
        const sql = "SELECT b.operation_id FROM model_call b " ++ marker_text ++ " WHERE b.operation_id=?1";
        const expected = "rsql: @" ++ case[0] ++ " cannot name " ++ case[1] ++ "; use @" ++ case[2] ++ " or choose another index";
        try std.testing.expectEqualStrings(expected, comptime mysqlRendering(sql).refused);
        try std.testing.expectEqualStrings(expected, comptime statementError(.read, sql, struct { id: u64 }, struct { operation_id: Positive }).?);
        const update = "UPDATE model_call " ++ marker_text ++ " SET attempt_at=1 WHERE operation_id=?1";
        try std.testing.expectEqualStrings(expected, comptime statementError(.write, update, struct { id: u64 }, void).?);
        try std.testing.expectEqualStrings(expected, comptime pageSpecError(.{
            .arms = &.{.{ .on = @unionInit(Ordered, case[0], case[1]), .alias = "b", .columns = "" }},
            .Row = struct { admission_position: Positive },
            .take = 1,
        }).?);
    }
    try std.testing.expectEqualStrings(
        "rsql: @sqlite_index names an index of its own table, and turn has no index model_call_context_history",
        comptime statementError(.read, "SELECT turn_id FROM turn @sqlite_index(model_call_context_history) WHERE turn_id=?1", struct { id: u64 }, struct { turn_id: u64 }).?,
    );
}

test "an index hint cannot name an index SQLite does not create" {
    inline for (.{ "index", "sqlite_index" }) |hint| {
        const sql = "SELECT turn_id FROM turn @" ++ hint ++ "(turn_created_at) WHERE turn_id=?1";
        const expected = "rsql: @" ++ hint ++ " cannot name turn_created_at; SQLite does not create it";
        try std.testing.expectEqualStrings(expected, comptime mysqlRendering(sql).refused);
        try std.testing.expectEqualStrings(expected, comptime statementError(.read, sql, struct { id: u64 }, struct { turn_id: u64 }).?);
    }
}

test "a MySQL index hint is one name, not an expression" {
    try std.testing.expectEqualStrings(
        "rsql: @index takes one index name",
        comptime mysqlRendering("SELECT revision FROM session_revision @index(session_revision_instructions + bogus)").refused,
    );
}

test "@in_index states the partial index predicate on both engines" {
    try std.testing.expectEqualStrings(
        "SELECT b.operation_id FROM model_call b WHERE (b.purpose=1 AND b.resolution_code='compacted')",
        comptime render(.sqlite, "SELECT b.operation_id FROM model_call b WHERE @in_index(b, model_call_compaction_bases)"),
    );
    try std.testing.expectEqualStrings(
        "SELECT b.session_ref FROM model_call b FORCE INDEX (model_call_compaction_bases) WHERE (b.purpose=1 AND b.resolution_code='compacted')",
        comptime mysqlRendering("SELECT b.session_ref FROM model_call b @index(model_call_compaction_bases) WHERE @in_index(b, model_call_compaction_bases)").rendered.prepared(),
    );
    try std.testing.expectEqualStrings(
        "SELECT a.action_id FROM action_operation a WHERE (a.sender_handle IS NOT NULL)",
        comptime mysqlRendering("SELECT a.action_id FROM action_operation a WHERE @in_index(a, action_operation_sender_handle)").rendered.prepared(),
    );
    try std.testing.expectEqualStrings(
        "rsql: @in_index names no partial index turn_session_latest",
        comptime statementError(.read, "SELECT t.turn_id FROM turn t WHERE @in_index(t, turn_session_latest)", struct { id: u64 }, struct { turn_id: u64 }).?,
    );
}

test "a real-column index keeps its SQLite spelling and does not add MySQL slots" {
    const S = Read(.{
        .sql = "SELECT revision FROM session_revision @index(session_revision_instructions) WHERE session_ref=?1 AND instructions_content_id=?2",
        .cardinality = .each,
        .Args = struct { session: []const u8, content: u64 },
        .Row = struct { revision: u64 },
    });
    try std.testing.expectEqualStrings("SELECT revision FROM session_revision INDEXED BY session_revision_instructions WHERE session_ref=?1 AND instructions_content_id=?2", S.sql);
    try std.testing.expectEqualStrings("SELECT revision FROM session_revision FORCE INDEX (session_revision_instructions) WHERE session_ref=? AND instructions_content_id=?", comptime S.mysql.prepared());
    try std.testing.expectEqualDeep(@as([]const Slot, &.{ .{ .exact = 0 }, .{ .argument = 1 } }), S.mysql.slots);
}

fn testingHead(state: ?session_state.State) HeadsRead.Head {
    return .{ .state = state, .provider = connection.Name.parse("codex").?, .importing = false };
}

test "the heads a write reads keep the newest Sessions, each once" {
    var heads: HeadsRead = .{};
    var ids: [HeadsRead.capacity + 2]change_ring.Id = undefined;
    for (&ids, 0..) |*id, n| _ = std.fmt.bufPrint(id, "s{d:0>5}", .{n}) catch unreachable;
    for (&ids) |*id| heads.record(id, testingHead(null));
    heads.record(&ids[ids.len - 1], testingHead(.idle));
    try std.testing.expectEqual(@as(?HeadsRead.Found, null), heads.find(&ids[0]));
    try std.testing.expectEqual(@as(?HeadsRead.Found, null), heads.find(&ids[1]));
    try std.testing.expectEqual(@as(?HeadsRead.Found, .{ .state = null }), heads.find(&ids[2]));
    try std.testing.expectEqual(@as(?HeadsRead.Found, .{ .state = .idle }), heads.find(&ids[ids.len - 1]));
}

test "a commit's heads answer with the State it wrote, and with nothing once a write moved a Session row" {
    var heads: HeadsRead = .{};
    heads.record(&"000001".*, testingHead(.idle));
    heads.record(&"000002".*, testingHead(null));
    heads.wrote(&"000001".*, .{ .open_actions = 1 }, null);
    heads.wrote(&"000003".*, .idle, null);
    try std.testing.expectEqual(@as(?session_state.State, .{ .open_actions = 1 }), heads.committed(&"000001".*).?.state);
    try std.testing.expectEqual(@as(?HeadsRead.Head, null), heads.committed(&"000002".*));
    try std.testing.expectEqual(@as(?HeadsRead.Head, null), heads.committed(&"000003".*));
    heads.created(&"000004".*, .idle);
    try std.testing.expectEqual(@as(?HeadsRead.Found, .{ .state = .idle }), heads.find(&"000004".*));
    try std.testing.expectEqual(@as(?HeadsRead.Head, null), heads.committed(&"000004".*));
    heads.rows_moved = true;
    try std.testing.expectEqual(@as(?HeadsRead.Head, null), heads.committed(&"000001".*));
}

test "heads read in an Access tell the touched Sessions whether they hold unattempted Actions" {
    var heads: HeadsRead = .{};
    heads.record(&"000001".*, testingHead(.{ .open_actions = 2, .unattempted = 2 }));
    heads.record(&"000002".*, testingHead(.idle));
    heads.record(&"000003".*, testingHead(null));
    heads.record(&"000004".*, testingHead(.idle));
    var touched: change_ring.Touched = .{};
    for ([_]change_ring.Id{ "000001".*, "000002".*, "000003".* }) |id| touched.add(.{ .session = id, .workspace = 1 });
    HeadsRead.tell(&heads, &touched);
    HeadsRead.tell(null, &touched);
    try std.testing.expectEqual(change_ring.Actions.some, touched.actionsOf(&"000001".*));
    try std.testing.expectEqual(change_ring.Actions.none, touched.actionsOf(&"000002".*));
    try std.testing.expectEqual(change_ring.Actions.unknown, touched.actionsOf(&"000003".*));
    try std.testing.expectEqual(@as(u8, 3), touched.count);
}

test "a loop statement reads or writes one table by key or one index range, and every other shape names what it holds" {
    const cases = [_]struct { sql: []const u8, holds: ?[]const u8 }{
        .{ .sql = "SELECT turn_id FROM turn WHERE turn_id=?1", .holds = null },
        .{ .sql = "SELECT t.turn_id FROM turn t WHERE t.session_ref=?1 AND @after(t.turn_id,?2) ORDER BY t.turn_id LIMIT 8", .holds = null },
        .{ .sql = "SELECT max(turn_id) AS turn_id FROM turn WHERE session_ref=?1", .holds = null },
        .{ .sql = "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2)", .holds = null },
        .{ .sql = "INSERT INTO action_stop(source_action_id,target_action_id) VALUES(?1,?2)", .holds = null },
        .{ .sql = "SELECT t.turn_id FROM turn t JOIN model_call o ON o.operation_id=t.operation_id WHERE t.turn_id=?1", .holds = "a join" },
        .{ .sql = "SELECT t.turn_id FROM turn t LEFT JOIN model_call o ON o.operation_id=t.operation_id WHERE t.turn_id=?1", .holds = "a join" },
        .{ .sql = "SELECT (SELECT max(turn_id) FROM turn WHERE session_ref=?1) AS turn_id", .holds = "a subquery" },
        .{ .sql = "SELECT turn_id FROM turn WHERE EXISTS(SELECT 1 FROM model_call WHERE operation_id=?1)", .holds = "a subquery" },
        .{ .sql = "SELECT turn_id FROM turn WHERE operation_id IN (SELECT operation_id FROM model_call WHERE turn_id=?1)", .holds = "a subquery" },
        .{ .sql = "UPDATE turn SET outcome_at=(SELECT max(outcome_at) FROM model_call) WHERE turn_id=?1 AND session_ref=@session(?2)", .holds = "a subquery" },
        .{ .sql = "WITH latest AS (SELECT max(turn_id) AS turn_id FROM turn) SELECT turn_id FROM latest", .holds = "a WITH" },
        .{ .sql = "SELECT turn_id FROM turn WHERE turn_id=?1 UNION SELECT turn_id FROM turn WHERE turn_id=?2", .holds = "a compound SELECT" },
        .{ .sql = "SELECT session_ref,count(*) AS turns FROM turn GROUP BY session_ref", .holds = "GROUP BY" },
        .{ .sql = "SELECT row_number() OVER (ORDER BY turn_id) AS rank FROM turn WHERE session_ref=?1", .holds = "a window" },
        .{ .sql = "SELECT DISTINCT session_ref FROM turn WHERE outcome_code IS NULL", .holds = "DISTINCT" },
        .{ .sql = "SELECT @payload(content) AS bytes FROM content WHERE content_id=?1", .holds = null },
        .{ .sql = "INSERT INTO action_stop(source_action_id,target_action_id) SELECT action_id,?1 FROM action_operation WHERE action_id=?2", .holds = "an INSERT ... SELECT" },
        .{ .sql = "DELETE FROM action_stop WHERE source_action_id=?1", .holds = "a DELETE" },
        .{ .sql = "SELECT turn_id FROM turn", .holds = "no WHERE, so it reads every row" },
        .{ .sql = "SELECT turn_id FROM turn ORDER BY turn_id DESC LIMIT 1", .holds = "no WHERE, so it reads every row" },
    };
    inline for (cases) |case| {
        const parsed = comptime switch (parse(case.sql)) {
            .refused => |message| @compileError(message ++ ": " ++ case.sql),
            .accepted => |parsed| parsed,
        };
        if (case.holds) |holds| try std.testing.expectEqualStrings(holds, parsed.loop.reason().?) else try std.testing.expectEqual(null, parsed.loop.reason());
    }
}

test "loop range joins fix one key prefix and find one row per key on every other table" {
    const range_join = "SELECT @ordered t.name FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id ";
    const tool_join = "JOIN tool_record t ON t.tool_record_id=m.tool_record_id ";
    const operation = "WHERE o.operation_id=?1 AND ";
    const bounds = "m.ordinal BETWEEN 0 AND 127";
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ range_join ++ tool_join ++ operation ++ bounds, null },
        .{ "SELECT t.name FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id " ++ tool_join ++ operation ++ bounds, "a join" },
        .{ "SELECT @ordered t.name FROM tool_record t JOIN tool_set_member m ON m.tool_record_id=t.tool_record_id JOIN model_call o ON m.tool_set_id=o.tool_set_id " ++ operation ++ bounds, "a join" },
        .{ range_join ++ tool_join ++ "JOIN provider_model_fact f ON f.provider=m.tool_record_id AND f.model_id=?2 " ++ operation ++ bounds, "a join" },
        .{ "SELECT @ordered i.operation_id FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id " ++ operation ++ "i.item_ordinal BETWEEN 0 AND 0", null },
        .{ "SELECT @ordered i.operation_id FROM model_call o JOIN model_output_item i @index(model_output_kind_history) ON i.operation_id=o.operation_id " ++ operation ++ "i.item_ordinal BETWEEN 0 AND 0", "a join" },
        .{ range_join ++ tool_join ++ "WHERE " ++ bounds, "a join" },
        .{ range_join ++ tool_join ++ operation ++ "m.ordinal BETWEEN 0 AND ?2", "a join" },
        .{ range_join ++ tool_join ++ operation ++ "m.ordinal BETWEEN 0 AND 128", "a join" },
        .{ range_join ++ tool_join ++ operation ++ "m.ordinal NOT BETWEEN 0 AND 127", "a join" },
        .{ range_join ++ tool_join ++ operation ++ "(" ++ bounds ++ " OR m.ordinal=999)", "a join" },
        .{ range_join ++ tool_join ++ operation ++ "m.tool_record_id BETWEEN 0 AND 127", "a join" },
        .{ range_join ++ "JOIN tool_record t ON t.owner='mcp' " ++ operation ++ bounds, "a join" },
        .{ range_join ++ tool_join ++ "JOIN tool_set_member a ON a.tool_set_id=o.tool_set_id " ++ operation ++ bounds ++ " AND a.ordinal BETWEEN 0 AND 127", "a join" },
        .{ range_join ++ "LEFT " ++ tool_join ++ operation ++ bounds, "a join" },
        .{ "SELECT @ordered m.model FROM session s JOIN session_model_choice m ON m.session_ref=s.session_ref WHERE s.session_ref=?1 AND m.model BETWEEN 0 AND 127", "a join" },
    };
    inline for (cases) |case| {
        const parsed = comptime switch (parse(case[0])) {
            .refused => |message| @compileError(message ++ ": " ++ case[0]),
            .accepted => |parsed| parsed,
        };
        try std.testing.expectEqualStrings(case[1] orelse "", parsed.loop.reason() orelse "");
    }
}

test "loop range joins require integer key arguments even when served from the statement table" {
    const sql = "SELECT @ordered i.operation_id FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id WHERE o.operation_id=?2 AND i.item_ordinal BETWEEN 0 AND 1 AND i.session_ref=?1";
    const Id = struct { session: []const u8, operation: u64 };
    const Row = struct { operation_id: u64 };
    const Uncached = struct {
        pub const entries = struct {};
    };
    const Cached = struct {
        pub const entries = struct {
            pub const @"SELECT @ordered i.operation_id FROM model_call o JOIN model_output_item i ON i.operation_id=o.operation_id WHERE o.operation_id=?2 AND i.item_ordinal BETWEEN 0 AND 1 AND i.session_ref=?1": TableEntry = .{
                .variants = &.{.{ .signature = signature(.read, Id, Row, false), .sqlite = "cached" }},
                .mysql = .{ .parts = &.{"cached"}, .slots = &.{} },
                .facts = factsOf(accepted(.read, sql, Id, Row, false)),
                .key = .{ .checker = checkerKey(), .tables = &.{} },
            };
        };
    };
    inline for (.{ Uncached, Cached }) |Table| {
        const by_id = ReadFrom(Table, .{ .sql = sql, .Args = Id, .Row = Row, .cardinality = .{ .at_most = 2 } });
        const by_text = ReadFrom(Table, .{ .sql = sql, .Args = struct { session: []const u8, operation: []const u8 }, .Row = Row, .cardinality = .{ .at_most = 2 } });
        if (Table == Cached and !collecting()) {
            try std.testing.expectEqualStrings("cached", by_id.sql);
            try std.testing.expectEqualStrings("cached", by_text.sql);
        }
        try std.testing.expectEqual(null, comptime loopError(by_id));
        try std.testing.expect(comptime loopError(by_text) != null);
    }
}

test "the per-call loop takes a simple statement or one marked as debt, and names what any other holds" {
    const Args = struct { turn_id: u64 };
    const Row = struct { turn_id: u64 };
    const key = Read(.{ .sql = "SELECT turn_id FROM turn WHERE turn_id=?1", .Args = Args, .Row = Row, .cardinality = .optional });
    const join = "SELECT t.turn_id FROM turn t JOIN model_call o ON o.operation_id=t.operation_id WHERE t.turn_id=?1";
    const owed = Read(.{ .sql = join, .Args = Args, .Row = Row, .cardinality = .optional, .loop_debt = true });
    const heavy = Read(.{ .sql = join, .Args = Args, .Row = Row, .cardinality = .optional });
    try std.testing.expectEqual(null, comptime loopError(key));
    try std.testing.expectEqual(null, comptime loopError(owed));
    try std.testing.expectEqualStrings(
        "rsql: a statement on the per-call loop reads or writes one table by key or by one index range, and this one has a join; " ++
            "reshape it, or mark it .loop_debt while the loop still needs it: " ++ join,
        comptime loopError(heavy).?,
    );
}

test "a cohort member writes only its own Session's rows of the tables it names, and reads those tables only for its own Session" {
    const written: []const []const u8 = &.{ "turn", "model_call" };
    const cases = .{
        .{ .kind = StatementKind.read, .sql = "SELECT turn_id FROM turn WHERE session_ref=?1 AND turn_id=?2", .touches = null },
        .{ .kind = StatementKind.read, .sql = "SELECT t.turn_id FROM turn t JOIN model_call o ON o.session_ref=t.session_ref AND o.operation_id=t.operation_id WHERE t.session_ref=?1", .touches = null },
        .{ .kind = StatementKind.read, .sql = "SELECT @payload(content) AS bytes FROM content WHERE content_id=?1", .touches = null },
        .{ .kind = StatementKind.read, .sql = "SELECT action_id FROM action_operation WHERE action_id=?1", .touches = null },
        .{ .kind = StatementKind.read, .sql = "SELECT t.turn_id FROM turn t JOIN command c ON c.action_id=?2 WHERE t.session_ref=?1", .touches = null },
        .{ .kind = StatementKind.read, .sql = "SELECT turn_id FROM turn WHERE turn_id=?1", .touches = "reads turn without tying it to one Session parameter" },
        .{ .kind = StatementKind.read, .sql = "SELECT t.turn_id FROM turn t JOIN model_call o ON o.operation_id=t.operation_id WHERE t.session_ref=?1 AND o.session_ref=?2", .touches = "without tying it to one Session parameter" },
        .{ .kind = StatementKind.read, .sql = "SELECT t.turn_id FROM turn t WHERE t.session_ref=?1 AND EXISTS (SELECT 1 FROM model_call o WHERE o.operation_id=t.operation_id)", .touches = "reads model_call without tying it to one Session parameter" },
        .{ .kind = StatementKind.read, .sql = "SELECT next_position FROM session_state WHERE next_position>?1", .touches = "reads session_state without tying it to one Session parameter" },
        .{ .kind = StatementKind.write, .sql = "UPDATE turn SET outcome_at=@now WHERE turn_id=?1 AND session_ref=@session(?2)", .touches = null },
        .{ .kind = StatementKind.write, .sql = "UPDATE action_operation SET resolved_at=@now WHERE action_id=?1 AND session_ref=@session(?2)", .touches = "writes action_operation, which writes does not name" },
        .{ .kind = StatementKind.write, .sql = "UPDATE store SET epoch=?1 WHERE slot=1", .touches = "writes store, which no Session owns" },
    };
    inline for (cases) |case| {
        const S = struct {
            pub const kind = case.kind;
            pub const text = case.sql;
        };
        const found = comptime cohortError(S, written ++ [_][]const u8{"session_state"});
        const touches: ?[]const u8 = case.touches;
        if (touches) |part| {
            try std.testing.expect(std.mem.indexOf(u8, found.?, part) != null);
        } else try std.testing.expectEqual(null, found);
    }
}

test "SH-205 plan rows keep the action key separate from the ordinal and pin each write to its Session" {
    const actions = Read(.{
        .sql = "SELECT k.id,a.action_id FROM @rows(?1) k JOIN action_operation a ON a.session_ref=k.session AND a.action_id=k.action_id",
        .Args = RowList(struct { id: u64, session: change_ring.Id, action_id: u64 }),
        .Row = struct { id: u64, action_id: u64 },
        .cardinality = .{ .at_most = HeadsRead.capacity },
    });
    const Update = RowList(struct { session: change_ring.Id, action_id: u64, attempt: u64 });
    const update = "UPDATE action_operation SET attempt_ordinal=r.attempt FROM @rows(?1) r WHERE action_operation.action_id=r.action_id";
    const guarded = Write(.{
        .sql = update ++ " AND action_operation.session_ref=r.session",
        .Args = Update,
        .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
    });
    comptime checkPlanRead(actions, .{guarded});
    const one = comptime sqliteOne(guarded).?;
    try std.testing.expect(std.mem.indexOf(u8, one, "updated_at=?4, attempt_ordinal=?3") != null);
    try std.testing.expect(std.mem.endsWith(u8, one, "WHERE action_operation.action_id=?2 AND action_operation.session_ref=?1"));
    const mysql = comptime guarded.mysql.prepared();
    try std.testing.expect(std.mem.startsWith(u8, mysql, "UPDATE JSON_TABLE("));
    try std.testing.expect(std.mem.indexOf(u8, mysql, " STRAIGHT_JOIN action_operation ON ") != null);
    try std.testing.expect(comptime footprint(guarded)[0].key);
    try std.testing.expectEqualStrings("rsql: a set write pins its owning Session to @rows.session", comptime statementError(.write, update, Update, void).?);
    try std.testing.expectEqualStrings("rsql: no @rows column named other", comptime statementError(.write, update ++ " AND action_operation.session_ref=r.other", Update, void).?);
    var list: actions.Args.Buffer = .{};
    list.add(.{ .id = 0, .session = "012345".*, .action_id = 42 });
    try std.testing.expectEqualStrings("[[0,\"012345\",42]]", list.args().rows);
}

test "row list slices fit the widest rows at every batch size" {
    const List = RowListOf(struct { id: u64, value: ?i64, flag: bool, optional: ?bool, code: u8, count: u32 }, 4);
    try std.testing.expect(List.Buffer.Args == List and List.Slice.Args == List);
    var storage: [List.bufferBytes(List.max)]u8 = undefined;
    for (1..List.max + 1) |n| {
        const bytes = storage[0..List.bufferBytes(n)];
        var list = List.Slice.init(bytes);
        for (0..n) |_| list.add(.{
            .id = std.math.maxInt(u64),
            .value = std.math.minInt(i64),
            .flag = true,
            .optional = null,
            .code = std.math.maxInt(u8),
            .count = std.math.maxInt(u32),
        });
        try std.testing.expectEqual(n, list.count);
        try std.testing.expectEqual(bytes.len, list.args().rows.len);
        try std.testing.expect(bytes.ptr == list.args().rows.ptr);
    }
}

test "row list slices and buffers encode the same prefixes" {
    const List = RowListOf(struct { id: u64, value: ?u64 }, 3);
    var storage: [List.bufferBytes(2)]u8 = undefined;
    var slice = List.Slice.init(&storage);
    var buffer: List.Buffer = .{};
    for ([_]List.Row{ .{ .id = 1, .value = null }, .{ .id = 2, .value = 3 } }) |row| {
        slice.add(row);
        buffer.add(row);
        try std.testing.expectEqualStrings(buffer.args().rows, slice.args().rows);
    }
    try std.testing.expectEqualStrings("[[1,null],[2,3]]", slice.args().rows);
}

test "a row list gives back the Session of every row it encoded" {
    const List = RowListOf(struct { id: u64, text: RowText(4), session: ?change_ring.Id, digest: [2]u8 }, 4);
    var list: List.Buffer = .{};
    list.add(.{ .id = 1, .text = .{ .bytes = "],[," }, .session = "aaaaaa".*, .digest = "[]".* });
    list.add(.{ .id = 2, .text = .{ .bytes = "" }, .session = null, .digest = "\"\"".* });
    list.add(.{ .id = 3, .text = .{ .bytes = "x" }, .session = "zzzzzz".*, .digest = ",,".* });
    var found = list.args().sessions();
    try std.testing.expectEqualSlices(u8, "aaaaaa", &found.next().?);
    try std.testing.expectEqualSlices(u8, "zzzzzz", &found.next().?);
    try std.testing.expectEqual(null, found.next());
}

test "a projected read keeps the input Session and checks input columns" {
    const Args = RowList(struct { session: change_ring.Id, id: u64 });
    const Row = struct { id: u64 };
    const from = " FROM @rows(?1) k JOIN action_operation a ON a.session_ref=k.session) SELECT c.id FROM candidates c";
    const read = "WITH candidates AS (SELECT k.session AS session,";
    try std.testing.expectEqual(null, comptime statementError(.read, read ++ "k.id" ++ from, Args, Row));
    try std.testing.expectEqualStrings("rsql: no @rows column named missing", comptime statementError(.read, read ++ "k.missing AS id" ++ from, Args, Row).?);
    try std.testing.expectEqualStrings("rsql: @rows binds a RowList", comptime statementError(.read, "WITH candidates AS (SELECT a.session_ref AS session,k.id" ++ from, Args, Row).?);
}

test "a projection carries only the Session copied from its input through each named query" {
    const Args = RowList(struct { session: change_ring.Id });
    const insert = "INSERT INTO conversation_entry(session_ref) WITH bases AS (SELECT r.session AS session FROM @rows(?1) r),";
    const write = ") SELECT n.session FROM numbered n";
    const from = " FROM bases b JOIN admission m ON m.session_ref=b.session";
    try std.testing.expectEqual(null, comptime statementError(.write, insert ++ "numbered AS (SELECT b.session AS session" ++ from ++ write, Args, void));
    inline for (.{
        "numbered AS (SELECT m.session_ref AS session",
        "numbered(session) AS (SELECT m.session_ref AS other",
        "numbered(other,session) AS (SELECT b.session AS session,m.session_ref",
    }) |body| try std.testing.expect(comptime statementError(.write, insert ++ body ++ from ++ write, Args, void) != null);
}

test "a model projection sums exactly the rows before each admission" {
    const Args = RowList(struct { session: change_ring.Id });
    const Row = struct { n: u64 };
    const prefix = "SELECT sum(1) OVER (PARTITION BY r.session ORDER BY m.admission_id";
    const from = ") AS n FROM @rows(?1) r JOIN admission m ON m.session_ref=r.session";
    try std.testing.expectEqual(null, comptime statementError(.read, prefix ++ " ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING" ++ from, Args, Row));
    inline for (.{ "", " ROWS BETWEEN UNBOUNDED PRECEDING AND 2 PRECEDING", " ROWS UNBOUNDED PRECEDING" }) |frame| {
        try std.testing.expect(comptime statementError(.read, prefix ++ frame ++ from, Args, Row) != null);
    }
}

test "a model projection numbers each input Session independently" {
    const Args = RowList(struct { session: change_ring.Id });
    const Row = struct { n: u64 };
    const from = " ORDER BY m.admission_id) AS n FROM @rows(?1) r JOIN admission m ON m.session_ref=r.session";
    const window = "SELECT row_number() OVER (PARTITION BY ";
    try std.testing.expectEqual(null, comptime statementError(.read, window ++ "r.session" ++ from, Args, Row));
    try std.testing.expectEqualStrings("rsql: partition by the Session of the input rows", comptime statementError(.read, window ++ "m.session" ++ from, Args, Row).?);
}

test "SH-205 a plan rejects a fan-out even when the join is pinned by Session" {
    const root = "SELECT k.id FROM @rows(?1) k JOIN session s ON s.session_ref=k.session";
    const one = comptime parse(root ++ " LEFT JOIN session_state x ON x.session_ref=s.session_ref").accepted.statement.select.first;
    const many = comptime parse(root ++ " LEFT JOIN session_inbox i ON i.target_ref=s.session_ref").accepted.statement.select.first;
    try std.testing.expect(comptime pinsOneRow(one, 0));
    try std.testing.expect(!comptime pinsOneRow(many, 0));
}

test "catalog joins pin one fact only for a fixed connection and model" {
    const root = "SELECT k.id FROM @rows(?1) k JOIN session s ON s.session_ref=k.session LEFT JOIN provider_model_fact f ON ";
    const provider = "f.provider=@catalog_provider(s.provider)";
    const model = "f.model_id=s.model";
    try std.testing.expect(comptime pinsOneRow(parse(root ++ provider ++ " AND " ++ model).accepted.statement.select.first, 0));
    inline for (.{ provider, model, "f.provider=@catalog_provider(f.provider) AND " ++ model }) |condition| {
        try std.testing.expect(!comptime pinsOneRow(parse(root ++ condition).accepted.statement.select.first, 0));
    }
}

test "plan limits select a row per key only when the scalar depends on fixed sources" {
    const root = "SELECT k.id FROM @rows(?1) k JOIN session s ON s.session_ref=k.session";
    const join = root ++ " LEFT JOIN turn current ON current.session_ref=s.session_ref AND current.turn_id=";
    const latest = "(SELECT t.turn_id FROM turn t WHERE t.session_ref=s.session_ref ORDER BY t.turn_id DESC LIMIT 1)";
    const self = "(SELECT t.turn_id FROM turn t WHERE t.session_ref=s.session_ref AND t.turn_id=current.turn_id ORDER BY t.turn_id LIMIT 1)";
    const range = "(SELECT t.turn_id FROM turn t WHERE t.session_ref=s.session_ref ORDER BY t.turn_id)";
    const by_session = "(SELECT t.turn_id FROM turn t WHERE @range_eq(t.session_ref,s.session_ref) ORDER BY t.turn_id DESC LIMIT 1)";
    const by_self = "(SELECT t.turn_id FROM turn t WHERE @range_eq(t.session_ref,current.session_ref) ORDER BY t.turn_id DESC LIMIT 1)";
    try std.testing.expect(comptime pinsOneRow(parse(join ++ by_session).accepted.statement.select.first, 0));
    try std.testing.expect(!comptime pinsOneRow(parse(join ++ by_self).accepted.statement.select.first, 0));
    try std.testing.expect(comptime pinsOneRow(parse(join ++ latest).accepted.statement.select.first, 0));
    try std.testing.expect(!comptime pinsOneRow(parse(join ++ self).accepted.statement.select.first, 0));
    try std.testing.expect(!comptime pinsOneRow(parse(join ++ range).accepted.statement.select.first, 0));
    try std.testing.expect(comptime independentPlanKeys(join ++ latest));
    try std.testing.expect(!comptime independentPlanKeys(join ++ latest ++ " LIMIT 1"));
    try std.testing.expect(!comptime independentPlanKeys("SELECT k.id,count(*) FROM @rows(?1) k"));
    try std.testing.expect(comptime independentPlanKeys("SELECT k.id,(SELECT count(*) FROM turn t WHERE t.session_ref=k.session) FROM @rows(?1) k"));
}

test "a plan can read another Session's lane only when every write leaves its inputs unchanged" {
    const lane = Read(.{
        .sql = "SELECT k.id,l.app_tool_set_id FROM @rows(?1) k JOIN session s ON s.session_ref=k.session LEFT JOIN session l ON l.session_ref=s.app_lane",
        .Args = RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct { id: u64, app_tool_set_id: ?u64 },
        .cardinality = .each,
    });
    const update = struct {
        fn of(comptime column: []const u8) type {
            return Write(.{
                .sql = "UPDATE session SET " ++ column ++ "=r.value FROM @rows(?1) r WHERE session.session_ref=r.session",
                .Args = RowList(struct { session: change_ring.Id, value: ?u64 }),
                .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
            });
        }
    };
    const obligation = update.of("obligation_since");
    const app = update.of("app_tool_set_id");
    comptime checkPlanRead(lane, .{obligation});
    try std.testing.expect(comptime planReadError(lane, .{ obligation, app }, &.{ "session", "session" }) != null);
}

test "a footprint pins a row by its owning Session column, through a parent row's reference, or by the key list, and never by a link column" {
    const Case = struct { sql: []const u8, kind: StatementKind = .read, table: []const u8, owner: schema.Owner, pinned: bool, at: ?usize = null };
    const cases = [_]Case{
        .{ .sql = "SELECT turn_id FROM turn WHERE session_ref=?1", .table = "turn", .owner = .sessions, .pinned = true },
        .{ .sql = "SELECT turn_id FROM turn WHERE turn_id=?1", .table = "turn", .owner = .sessions, .pinned = false },
        .{ .sql = "SELECT s.source_action_id FROM action_operation a JOIN action_stop s ON s.target_action_id=a.action_id WHERE a.session_ref=?1", .table = "action_stop", .owner = .parent, .pinned = true },
        .{ .sql = "SELECT source_action_id FROM action_stop WHERE target_action_id=?1", .table = "action_stop", .owner = .parent, .pinned = false },
        .{ .sql = "SELECT position FROM session_inbox WHERE target_ref=?1", .table = "session_inbox", .owner = .sessions, .pinned = false },
        .{ .sql = "SELECT c.session_ref FROM session p JOIN session c ON c.parent_ref=p.session_ref WHERE p.session_ref=?1", .table = "session", .owner = .sessions, .pinned = false },
        .{ .sql = "SELECT k.id,t.turn_id FROM @keys(?1) k JOIN turn t ON t.session_ref=k.session", .table = "turn", .owner = .sessions, .pinned = true },
        .{ .sql = "SELECT @payload(content) AS bytes FROM content WHERE content_id=?1", .table = "content", .owner = .interned, .pinned = false },
        .{ .sql = "SELECT v.action_id FROM action_value v JOIN action_operation a ON v.action_id=a.action_id AND a.session_ref=?1", .table = "action_value", .owner = .parent, .pinned = true, .at = 0 },
        .{ .sql = "SELECT v.action_id FROM action_value v LEFT JOIN action_operation a ON v.action_id=a.action_id AND a.session_ref=?1", .table = "action_value", .owner = .parent, .pinned = false, .at = 0 },
        .{ .sql = "SELECT v.action_id FROM action_value v LEFT JOIN action_operation a ON v.action_id=a.action_id AND a.session_ref=?1", .table = "action_operation", .owner = .sessions, .pinned = true, .at = 1 },
        .{ .sql = "SELECT v.action_id FROM action_value v LEFT JOIN action_operation a ON v.action_id=a.action_id WHERE a.session_ref=?1", .table = "action_value", .owner = .parent, .pinned = false, .at = 0 },
        .{ .sql = "SELECT v.action_id FROM action_operation a LEFT JOIN action_value v ON v.action_id=a.action_id WHERE a.session_ref=?1", .table = "action_value", .owner = .parent, .pinned = true, .at = 1 },
        .{ .sql = "SELECT v.action_id FROM @keys(?1) k JOIN action_operation a ON a.session_ref=k.session JOIN action_value v ON v.action_id=a.action_id", .table = "action_value", .owner = .parent, .pinned = true },
    };
    inline for (cases) |case| {
        const S = struct {
            pub const kind = case.kind;
            pub const text = case.sql;
        };
        const touches = comptime footprint(S);
        const touch = touches[case.at orelse touches.len - 1];
        try std.testing.expectEqualStrings(case.table, touch.table);
        try std.testing.expectEqual(case.owner, touch.owner);
        try std.testing.expectEqual(case.pinned, touch.pinned());
    }
}

test "a cohort member neither writes nor reads a table whose rows name Sessions only as links" {
    const written: []const []const u8 = &.{"session_inbox"};
    const cases = .{
        .{ .kind = StatementKind.read, .sql = "SELECT position FROM session_inbox WHERE target_ref=?1", .touches = "reads session_inbox without tying it to one Session parameter" },
        .{ .kind = StatementKind.write, .sql = "UPDATE session_inbox SET position=@now WHERE source_id=?1", .touches = "writes session_inbox, whose rows name Sessions but no one Session owns" },
        .{ .kind = StatementKind.write, .sql = "UPDATE action_stop SET target_action_id=?2 WHERE source_action_id=?1", .touches = "writes action_stop, whose rows a parent row owns" },
    };
    inline for (cases) |case| {
        const S = struct {
            pub const kind = case.kind;
            pub const text = case.sql;
        };
        const found = comptime cohortError(S, written);
        try std.testing.expect(std.mem.indexOf(u8, found.?, case.touches) != null);
    }
}

test "a cohort member never changes the rows of an interned table every Session shares, and inserts only what its own Session's rows say" {
    const cases = .{
        "UPDATE tool_record SET name=?1 WHERE tool_record_id=?2",
        "UPDATE content SET private=1 FROM @rows(?1) r WHERE content.content_id=r.id",
        "DELETE FROM content WHERE content_id=?1",
    };
    inline for (cases) |sql| {
        const S = struct {
            pub const kind = StatementKind.write;
            pub const text = sql;
        };
        const found = comptime cohortError(S, &.{});
        try std.testing.expect(std.mem.indexOf(u8, found.?, "whose rows every Session shares") != null);
    }
    const Foreign = struct {
        pub const kind = StatementKind.write;
        pub const text = "INSERT INTO tool_set(tool_set_id,digest,member_count) SELECT ?1,?2,attempt_ordinal FROM action_operation WHERE action_id=?3";
    };
    try std.testing.expect(std.mem.indexOf(u8, (comptime cohortError(Foreign, &.{"action_operation"})).?, "reads action_operation without tying it to one Session parameter") != null);
    try std.testing.expectEqual(null, comptime cohortError(Foreign, &.{}));
}

test "a table carries Sessions when it names one in session_ref" {
    try std.testing.expect(comptime schema.carriesSessions("admission"));
    try std.testing.expect(!comptime schema.carriesSessions("session_inbox"));
    try std.testing.expect(!comptime schema.carriesSessions("action_stop"));
}

test "a command is owned by the Session it targets, and a stop's session_ref names that same Session" {
    try std.testing.expectEqualStrings("target", comptime schema.owningColumn("command").?);
    try std.testing.expect(comptime schema.carriesSessions("command"));
    const written: []const []const u8 = &.{"command"};
    const cases = .{
        .{ .sql = "SELECT command_seq FROM command WHERE target=?1", .refused = false },
        .{ .sql = "SELECT command_seq FROM command WHERE session_ref=?1", .refused = false },
        .{ .sql = "SELECT c.command_seq FROM turn t JOIN command c ON c.session_ref=t.session_ref WHERE t.session_ref=?1", .refused = false },
        .{ .sql = "SELECT command_seq FROM command WHERE kind=?1", .refused = true },
    };
    inline for (cases) |case| {
        const S = struct {
            pub const kind = StatementKind.read;
            pub const text = case.sql;
        };
        try std.testing.expectEqual(case.refused, comptime cohortError(S, written) != null);
    }
}

test "a cohort member's write reads only its own Session's rows of written tables, never through the key list" {
    const written: []const []const u8 = &.{ "turn", "session_state" };
    const cases = .{
        .{ .sql = "UPDATE turn SET outcome_at=(SELECT next_position FROM session_state x WHERE x.session_ref=@session(?1)) WHERE turn_id=?2 AND session_ref=@session(?1)", .touches = null },
        .{ .sql = "UPDATE turn SET outcome_at=(SELECT max(x.next_position) FROM @keys(?3) k JOIN session_state x ON x.session_ref=k.session) WHERE turn_id=?2 AND session_ref=@session(?1)", .touches = "reads session_state beyond its own Session's rows" },
        .{ .sql = "UPDATE turn SET outcome_at=(SELECT max(next_position) FROM session_state) WHERE turn_id=?2 AND session_ref=@session(?1)", .touches = "reads session_state beyond its own Session's rows" },
    };
    inline for (cases) |case| {
        const S = struct {
            pub const kind = StatementKind.write;
            pub const text = case.sql;
        };
        const found = comptime cohortError(S, written);
        const touches: ?[]const u8 = case.touches;
        if (touches) |part| {
            try std.testing.expect(std.mem.indexOf(u8, found.?, part) != null);
        } else try std.testing.expectEqual(null, found);
    }
}

test "every table's owner and Session references match owners.txt: a change to who owns rows shows in review" {
    try std.testing.expectEqualStrings(@embedFile("owners.txt"), comptime schema.renderOwners());
}

test "one parameter cannot compare both exact text and content" {
    const Args = struct { value: []const u8 };
    const Row = struct { created_seq: u64 };
    const sql = "SELECT created_seq FROM session WHERE ?1=provider OR label IN (?1)";
    try std.testing.expectEqualStrings("rsql: ?1 mixes exact text and content", comptime check(.read, sql, Args, Row, false).refused);
}

test "catalog text roles follow parameters across query scopes and rendered occurrences" {
    const sql = "SELECT s.created_seq FROM session s WHERE s.provider BETWEEN ?1 AND ?2 AND EXISTS (SELECT 1 FROM tool_record t WHERE t.name IN (?1,?3) AND @same(s.label,?4))";
    const roles = comptime parse(sql).accepted.roles;
    const template = comptime typedTemplate(sql, roles, void);
    try std.testing.expectEqualDeep(@as([]const Slot, &.{ .{ .exact = 0 }, .{ .exact = 1 }, .{ .exact = 0 }, .{ .exact = 2 }, .{ .argument = 3 } }), template.slots);
    try std.testing.expectEqual(Role.content, roles[3]);
}

test "catalog text roles use write targets and refuse conflicting comparisons" {
    const roles = comptime parse("INSERT INTO session(provider,label) VALUES(?1,?2)").accepted.roles;
    try std.testing.expectEqual(Role.exact, roles[0]);
    try std.testing.expectEqual(Role.content, roles[1]);
    try std.testing.expectEqualStrings("rsql: ?1 mixes exact text and content", comptime parse("UPDATE session SET label=?1 WHERE provider=?1").refused);
}

test "range equality compares two columns and preserves the Session owner" {
    const Args = RowList(struct { turn_id: u64, session: change_ring.Id, other: change_ring.Id });
    const update = "UPDATE admission SET turn_id=k.turn_id FROM @rows(?1) k WHERE @range_eq(admission.session_ref,k.";
    try std.testing.expectEqual(@as(?[]const u8, null), comptime statementError(.write, update ++ "session)", Args, void));
    try std.testing.expectEqualStrings("rsql: a set write pins its owning Session to @rows.session", comptime statementError(.write, update ++ "other)", Args, void).?);
    const predicate = "@range_eq(m.session_ref,k.session_ref)";
    try std.testing.expectEqualStrings("(m.session_ref=k.session_ref)", comptime render(.sqlite, predicate));
    try std.testing.expectEqualStrings("(m.session_ref IN (k.session_ref,k.session_ref))", comptime render(.mysql, predicate));
    try std.testing.expectEqualStrings("rsql: @range_eq takes two columns", comptime statementError(.read, "SELECT turn_id FROM turn WHERE @range_eq(turn_id,?1)", struct { id: u64 }, struct { turn_id: u64 }).?);
}

test "range equality fixes the driving side of its cross join only" {
    const sql = "SELECT m.admission_id FROM session_state q CROSS JOIN admission m @index(admission_session_order) ON @range_eq(m.session_ref,q.session_ref) CROSS JOIN command c ON c.command_key=m.command_key";
    const mysql = comptime render(.mysql, sql);
    try std.testing.expect(std.mem.indexOf(u8, mysql, "q STRAIGHT_JOIN admission m FORCE INDEX (admission_session_order) ON ") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql, " CROSS JOIN command c ON ") != null);
    try std.testing.expect(std.mem.indexOf(u8, comptime renderStatement(sql, struct {}), "q CROSS JOIN admission m INDEXED BY admission_session_order ON ") != null);
}
