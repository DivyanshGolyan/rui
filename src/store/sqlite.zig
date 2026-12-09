const std = @import("std");
const provider_route = @import("../provider_route.zig");
const Bounded = @import("../bounded.zig").Bounded;
const connection = @import("../connection.zig");
const isBounded = @import("../bounded.zig").isBounded;
const model_capability = @import("../model_capability.zig");
const provider_name = @import("../provider_name.zig");
const rsql = @import("rsql.zig");
const session_head = @import("../session_head.zig");
const isBlob = rsql.isBlob;
const store_schema = @import("schema.zig");
const change_ring = @import("../change_ring.zig");
pub const c = @import("sqlite");

pub const sqlite_heap_bytes: u64 = 16 * 1024 * 1024;

pub fn diagnosticSignedPragma(database: *c.sqlite3, sql: [:0]const u8) ?i64 {
    const statement = prepare(database, sql) catch return null;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return null;
    return c.sqlite3_column_int64(statement, 0);
}

pub fn diagnosticUnsignedPragma(database: *c.sqlite3, sql: [:0]const u8) ?u64 {
    const value = diagnosticSignedPragma(database, sql) orelse return null;
    if (value < 0) return null;
    return @intCast(value);
}

pub fn diagnosticTextPragma(
    database: *c.sqlite3,
    sql: [:0]const u8,
) ?Bounded(16) {
    const statement = prepare(database, sql) catch return null;
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return null;
    var value: Bounded(16) = .{};
    readText(statement, 0, &value) catch return null;
    return value;
}

pub fn pragmaInt(database: *c.sqlite3, sql: [:0]const u8) !u32 {
    const statement = try prepare(database, sql);
    defer _ = c.sqlite3_finalize(statement);
    if (c.sqlite3_step(statement) != c.SQLITE_ROW) return error.PragmaReadFailed;
    const value = c.sqlite3_column_int64(statement, 0);
    if (value < 0 or value > std.math.maxInt(u32)) return error.CorruptStore;
    return @intCast(value);
}

pub fn prepare(database: *c.sqlite3, sql: [:0]const u8) !*c.sqlite3_stmt {
    var statement: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v3(database, sql, -1, 0, &statement, null) != c.SQLITE_OK) {
        return error.StatementPrepareFailed;
    }
    return statement orelse error.StatementPrepareFailed;
}

pub var testing_fail_next_insert = false;

pub const StatementCache = struct {
    slots: []Slot = &.{},
    count: usize = 0,

    const Slot = struct { sql: ?[*:0]const u8 = null, statement: ?*c.sqlite3_stmt = null };

    pub fn find(self: *const StatementCache, sql: [*:0]const u8) ?*c.sqlite3_stmt {
        if (self.slots.len == 0) return null;
        return probe(self.slots, sql).statement;
    }

    pub fn insert(self: *StatementCache, sql: [*:0]const u8, statement: *c.sqlite3_stmt) !void {
        if (@import("builtin").is_test and testing_fail_next_insert) {
            testing_fail_next_insert = false;
            return error.OutOfMemory;
        }
        if ((self.count + 1) * 2 > self.slots.len) try self.grow();
        const slot = probe(self.slots, sql);
        std.debug.assert(slot.sql == null);
        slot.* = .{ .sql = sql, .statement = statement };
        self.count += 1;
    }

    fn probe(slots: []Slot, sql: [*:0]const u8) *Slot {
        const mask = slots.len - 1;
        var index = std.hash.int(@intFromPtr(sql)) & mask;
        while (true) : (index = (index + 1) & mask) {
            const slot = &slots[index];
            if (slot.sql == null or slot.sql.? == sql) return slot;
        }
    }

    fn grow(self: *StatementCache) !void {
        const len = @max(64, self.slots.len * 2);
        const memory = c.sqlite3_malloc64(len * @sizeOf(Slot)) orelse return error.OutOfMemory;
        const slots = @as([*]Slot, @ptrCast(@alignCast(memory)))[0..len];
        @memset(slots, .{});
        for (self.slots) |slot| {
            if (slot.sql) |sql| probe(slots, sql).* = slot;
        }
        if (self.slots.len != 0) c.sqlite3_free(self.slots.ptr);
        self.slots = slots;
    }

    pub fn remove(self: *StatementCache, sql: [*:0]const u8) void {
        if (self.slots.len == 0) return;
        const slot = probe(self.slots, sql);
        const statement = slot.statement orelse return;
        std.debug.assert(c.sqlite3_stmt_busy(statement) == 0);
        _ = c.sqlite3_finalize(statement);
        const mask = self.slots.len - 1;
        var index = (@intFromPtr(slot) - @intFromPtr(self.slots.ptr)) / @sizeOf(Slot);
        slot.* = .{};
        self.count -= 1;
        index = (index + 1) & mask;
        while (self.slots[index].sql) |key| {
            const displaced = self.slots[index];
            self.slots[index] = .{};
            probe(self.slots, key).* = displaced;
            index = (index + 1) & mask;
        }
    }

    pub fn assertIdle(self: *const StatementCache) void {
        for (self.slots) |slot| {
            if (slot.statement) |statement| std.debug.assert(c.sqlite3_stmt_busy(statement) == 0);
        }
    }

    pub fn deinit(self: *StatementCache) void {
        for (self.slots) |slot| _ = c.sqlite3_finalize(slot.statement);
        if (self.slots.len != 0) c.sqlite3_free(self.slots.ptr);
        self.* = undefined;
    }
};

pub fn resetCached(statement: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(statement);
    _ = c.sqlite3_clear_bindings(statement);
    const builtin = @import("builtin");
    if ((builtin.is_test or builtin.mode == .debug) and c.sqlite3_expired(statement) != 0) {
        std.debug.panic("cached statement plan depends on a bound value: {s}", .{c.sqlite3_sql(statement)});
    }
}

pub fn resetUnstepped(statement: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(statement);
    _ = c.sqlite3_clear_bindings(statement);
}

pub fn exec(database: *c.sqlite3, sql: [:0]const u8) !void {
    if (c.sqlite3_exec(database, sql, null, null, null) != c.SQLITE_OK) return error.SqliteExecFailed;
}

pub fn rollback(database: *c.sqlite3) void {
    _ = c.sqlite3_exec(database, "ROLLBACK", null, null, null);
}

pub fn dbConfig(database: *c.sqlite3, operation: c_int, value: c_int) !void {
    var prior: c_int = 0;
    if (c.sqlite3_db_config(database, operation, value, &prior) != c.SQLITE_OK) {
        return error.SqliteConfigurationFailed;
    }
}

pub const touch_oracle_tables = .{
    "session",    "session_revision", "admission",          "turn",              "command",
    "model_call", "action_operation", "conversation_entry", "model_output_item", "context_capture",
};

pub fn createTouchOracleForTesting(database: *c.sqlite3) !void {
    if (!@import("builtin").is_test) @compileError("test-only oracle");
    try setLimit(database, c.SQLITE_LIMIT_TRIGGER_DEPTH, 1);
    try exec(database, "CREATE TEMP TABLE touched_oracle(session_ref TEXT)");
    inline for (comptime touchOracleTriggers(.sqlite, "touched_oracle")) |text| try exec(database, text);
}

pub fn touchOracleTriggers(comptime dialect: rsql.Dialect, comptime oracle: []const u8) []const [:0]const u8 {
    comptime {
        var result: []const [:0]const u8 = &.{};
        for (touch_oracle_tables) |table| {
            const sessions = store_schema.sessionColumns(table);
            for ([_][]const u8{ "INSERT", "UPDATE", "DELETE" }) |event| {
                const columns = if (std.mem.eql(u8, event, "UPDATE")) sessions[0..1] else sessions;
                const body = oracleBody(event, columns, oracle);
                result = result ++ .{switch (dialect) {
                    .sqlite => std.fmt.comptimePrint("CREATE TEMP TRIGGER touched_{s}_{s} AFTER {s} ON main.{s} BEGIN {s} END", .{ table, event, event, table, body }),
                    .mysql => std.fmt.comptimePrint("CREATE TRIGGER touched_{s}_{s} AFTER {s} ON {s} FOR EACH ROW BEGIN {s} END", .{ table, event, event, table, body }),
                }};
            }
            const both = store_schema.readByBoth(table);
            if (both.len != 0) {
                const body = oracleBody("UPDATE", sessions[1..], oracle);
                result = result ++ .{switch (dialect) {
                    .sqlite => std.fmt.comptimePrint("CREATE TEMP TRIGGER touched_{s}_UPDATE_sender AFTER UPDATE OF {s} ON main.{s} BEGIN {s} END", .{ table, joined(both, ","), table, body }),
                    .mysql => std.fmt.comptimePrint("CREATE TRIGGER touched_{s}_UPDATE_sender AFTER UPDATE ON {s} FOR EACH ROW BEGIN IF {s} THEN {s} END IF; END", .{ table, table, changed(both), body }),
                }};
            }
        }
        return result;
    }
}

fn joined(comptime columns: []const []const u8, comptime separator: []const u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (columns) |column| text = text ++ (if (text.len == 0) "" else separator) ++ column;
        return text;
    }
}

fn changed(comptime columns: []const []const u8) []const u8 {
    comptime {
        var tests: []const []const u8 = &.{};
        for (columns) |column| tests = tests ++ .{"NOT (OLD." ++ column ++ " <=> NEW." ++ column ++ ")"};
        return joined(tests, " OR ");
    }
}

fn oracleBody(comptime event: []const u8, comptime columns: []const []const u8, comptime oracle: []const u8) []const u8 {
    var text: []const u8 = "";
    for (columns) |column| {
        if (!std.mem.eql(u8, event, "DELETE")) text = text ++ "INSERT INTO " ++ oracle ++ " VALUES(NEW." ++ column ++ ");";
        if (!std.mem.eql(u8, event, "INSERT")) text = text ++ "INSERT INTO " ++ oracle ++ " VALUES(OLD." ++ column ++ ");";
    }
    return text;
}

pub fn setLimit(database: *c.sqlite3, category: c_int, value: c_int) !void {
    _ = c.sqlite3_limit(database, category, value);
    if (c.sqlite3_limit(database, category, -1) != value) return error.SqliteLimitConfigurationFailed;
}

pub fn servedFunction(context: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    std.debug.assert(argc == 1);
    const served_set: *const provider_route.Served = @ptrCast(@alignCast(c.sqlite3_user_data(context)));
    const text = c.sqlite3_value_text(argv[0]);
    const length = c.sqlite3_value_bytes(argv[0]);
    const served = if (text == null or length < 0) false else served_set.route(text[0..@intCast(length)]) != .unserved;
    c.sqlite3_result_int(context, @intFromBool(served));
}

pub fn admitsFunction(context: ?*c.sqlite3_context, argc: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    std.debug.assert(argc == 1);
    const gate: *const @import("../connection_pause.zig").Gate = @ptrCast(@alignCast(c.sqlite3_user_data(context)));
    const text = c.sqlite3_value_text(argv[0]);
    const length = c.sqlite3_value_bytes(argv[0]);
    const admitted = if (text == null or length < 0) false else gate.admits(text[0..@intCast(length)]);
    c.sqlite3_result_int(context, @intFromBool(admitted));
}

pub fn bindText(statement: *c.sqlite3_stmt, index: c_int, value: []const u8) !void {
    if (c.sqlite3_bind_text64(statement, index, value.ptr, value.len, null, c.SQLITE_UTF8) != c.SQLITE_OK) {
        return error.BindFailed;
    }
}

pub fn bindOptionalText(statement: *c.sqlite3_stmt, index: c_int, value: []const u8) !void {
    if (value.len == 0) {
        if (c.sqlite3_bind_null(statement, index) != c.SQLITE_OK) return error.BindFailed;
    } else try bindText(statement, index, value);
}

pub fn bindBlob(statement: *c.sqlite3_stmt, index: c_int, value: []const u8) !void {
    if (c.sqlite3_bind_blob64(statement, index, value.ptr, value.len, null) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindI64(statement: *c.sqlite3_stmt, index: c_int, value: anytype) !void {
    if (c.sqlite3_bind_int64(statement, index, @intCast(value)) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindU64(statement: *c.sqlite3_stmt, index: c_int, value: u64) !void {
    if (value > std.math.maxInt(i64)) return error.IntegerOutOfRange;
    try bindI64(statement, index, value);
}

pub fn expectDone(statement: *c.sqlite3_stmt) !void {
    if (c.sqlite3_step(statement) != c.SQLITE_DONE) return error.StatementFailed;
}

pub fn readText(statement: *c.sqlite3_stmt, index: c_int, destination: anytype) !void {
    try destination.set(try columnText(statement, index));
}

fn columnText(statement: *c.sqlite3_stmt, index: c_int) ![]const u8 {
    const length = c.sqlite3_column_bytes(statement, index);
    if (length < 0) return error.CorruptStore;
    if (length == 0) return "";
    const pointer = c.sqlite3_column_text(statement, index) orelse return error.CorruptStore;
    const bytes: [*]const u8 = @ptrCast(pointer);
    return bytes[0..@intCast(length)];
}

pub fn maxEnumTagBytes(comptime Enum: type) usize {
    var maximum: usize = 0;
    for (std.meta.tags(Enum)) |value| maximum = @max(maximum, @tagName(value).len);
    return maximum;
}

pub fn readPositive(statement: *c.sqlite3_stmt, index: c_int) !u64 {
    return try readOptionalPositive(statement, index) orelse error.CorruptStore;
}

pub fn readOptionalPositive(statement: *c.sqlite3_stmt, index: c_int) !?u64 {
    if (c.sqlite3_column_type(statement, index) == c.SQLITE_NULL) return null;
    if (c.sqlite3_column_type(statement, index) != c.SQLITE_INTEGER) return error.CorruptStore;
    const value = c.sqlite3_column_int64(statement, index);
    if (value <= 0) return error.CorruptStore;
    return @intCast(value);
}

pub fn readCount(statement: *c.sqlite3_stmt, index: c_int) !u64 {
    if (c.sqlite3_column_type(statement, index) != c.SQLITE_INTEGER) return error.CorruptStore;
    const value = c.sqlite3_column_int64(statement, index);
    if (value < 0) return error.CorruptStore;
    return @intCast(value);
}

pub fn columnBytes(statement: *c.sqlite3_stmt, index: c_int) []const u8 {
    const length: usize = @intCast(c.sqlite3_column_bytes(statement, index));
    const pointer = c.sqlite3_column_blob(statement, index) orelse return "";
    return @as([*]const u8, @ptrCast(pointer))[0..length];
}

pub fn readNullableEffort(statement: *c.sqlite3_stmt, index: c_int) !?model_capability.ReasoningEffort {
    if (c.sqlite3_column_type(statement, index) == c.SQLITE_NULL) return null;
    if (c.sqlite3_column_type(statement, index) != c.SQLITE_TEXT) return error.CorruptStore;
    var value: Bounded(16) = .{};
    readText(statement, index, &value) catch return error.CorruptStore;
    return std.meta.stringToEnum(model_capability.ReasoningEffort, value.slice()) orelse error.CorruptStore;
}

pub const max_copied_bytes = 256;

var transient: extern union { bits: usize, destructor: c.sqlite3_destructor_type } = .{ .bits = std.math.maxInt(usize) };

pub fn bindArgs(statement: *c.sqlite3_stmt, comptime S: type, args: *const S.Args, now: i64) !void {
    const info = @typeInfo(S.Args).@"struct";
    inline for (info.field_names, info.field_types, 1..) |name, Field, index| {
        try bindValue(statement, index, Field, @field(args, name));
    }
    if (if (@hasDecl(S, "sqlite_uses_now")) S.sqlite_uses_now else S.uses_now) try bindI64(statement, info.field_names.len + 1, now);
}

pub fn borrows(comptime T: type) bool {
    if (T == []const u8 or T == rsql.Bytes) return true;
    return switch (@typeInfo(T)) {
        .optional => |optional| borrows(optional.child),
        else => false,
    };
}

pub fn borrowed(comptime T: type, value: T) ?[]const u8 {
    if (T == []const u8) return value;
    if (T == rsql.Bytes) return value.bytes;
    return switch (@typeInfo(T)) {
        .optional => |optional| if (value) |present| borrowed(optional.child, present) else null,
        else => null,
    };
}

fn bindCopied(statement: *c.sqlite3_stmt, index: c_int, bytes: []const u8, comptime text: bool) !void {
    const result = if (text)
        c.sqlite3_bind_text64(statement, index, bytes.ptr, bytes.len, transient.destructor, c.SQLITE_UTF8)
    else
        c.sqlite3_bind_blob64(statement, index, bytes.ptr, bytes.len, transient.destructor);
    if (result != c.SQLITE_OK) return error.BindFailed;
}

fn bindValue(statement: *c.sqlite3_stmt, index: c_int, comptime T: type, value: T) !void {
    if (T == []const u8) return bindText(statement, index, if (value.len == 0) "" else value);
    if (T == rsql.Positive) return bindU64(statement, index, value.get());
    if (T == rsql.Bytes) return bindBlob(statement, index, value.bytes);
    if (T == rsql.SessionHead) return bindCopied(statement, index, &value.ref, true);
    if (T == connection.Name) return bindCopied(statement, index, value.slice(), true);
    if (comptime isBounded(T)) {
        comptime std.debug.assert(@typeInfo(@FieldType(T, "bytes")).array.len <= max_copied_bytes);
        return bindCopied(statement, index, if (value.len == 0) "" else value.slice(), true);
    }
    switch (@typeInfo(T)) {
        .optional => |optional| if (value) |present| try bindValue(statement, index, optional.child, present) else {
            if (c.sqlite3_bind_null(statement, index) != c.SQLITE_OK) return error.BindFailed;
        },
        .bool => try bindI64(statement, index, @as(i64, @intFromBool(value))),
        .int => |info| if (info.signedness == .signed) try bindI64(statement, index, value) else try bindU64(statement, index, value),
        .@"enum" => try bindText(statement, index, @tagName(value)),
        .array => |array| {
            if (array.child != u8 or array.len > max_copied_bytes) @compileError("rsql: an Args array is [n]u8 of at most max_copied_bytes, bound by value");
            try bindCopied(statement, index, &value, false);
        },
        .pointer => @compileError("rsql: " ++ @typeName(T) ++ " would be read when its pass runs, after its owner may change it; bind a [n]u8 by value"),
        else => @compileError("rsql: " ++ @typeName(T) ++ " is not a typed statement value"),
    }
}

pub fn decodeRow(comptime Row: type, statement: *c.sqlite3_stmt, row: *Row, heads: ?*rsql.HeadsRead) error{CorruptStore}!void {
    comptime var column: c_int = 0;
    const info = @typeInfo(Row).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        decodeValue(Field, statement, column, &@field(row, name)) catch return error.CorruptStore;
        if (Field == rsql.SessionHead) if (heads) |read| read.record(&@field(row, name).ref, headAt(statement, column + 3));
        column += if (Field == rsql.SessionHead) rsql.session_head_names.len else 1;
    }
}

fn headAt(statement: *c.sqlite3_stmt, column: c_int) ?session_head.Head {
    if (c.sqlite3_column_type(statement, column) == c.SQLITE_NULL) return null;
    return session_head.encoding.decode(columnBytes(statement, column));
}

fn decodeValue(comptime T: type, statement: *c.sqlite3_stmt, column: c_int, out: *T) !void {
    if (T == rsql.SessionHead) {
        const ref = try columnText(statement, column);
        if (ref.len != @sizeOf(@FieldType(rsql.SessionHead, "ref"))) return error.CorruptStore;
        out.* = .{
            .ref = ref[0..@sizeOf(@FieldType(rsql.SessionHead, "ref"))].*,
            .workspace_key = .of(try readPositive(statement, column + 1)),
            .next_position = .of(try readPositive(statement, column + 2)),
        };
        return;
    }
    if (T == rsql.Positive) {
        out.* = .of(try readPositive(statement, column));
        return;
    }
    if (comptime isBounded(T)) return out.set(try columnText(statement, column));
    if (T == connection.Name) {
        out.* = connection.Name.parse(try columnText(statement, column)) orelse return error.CorruptStore;
        return;
    }
    if (comptime isBlob(T)) {
        if (c.sqlite3_column_type(statement, column) != c.SQLITE_BLOB) return error.CorruptStore;
        const bytes = columnBytes(statement, column);
        if (bytes.len > T.blob_capacity) return error.CorruptStore;
        @memcpy(out.bytes[0..bytes.len], bytes);
        out.len = @intCast(bytes.len);
        return;
    }
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .one);
            try decodeValue(pointer.child, statement, column, out.*);
        },
        .optional => |optional| {
            if (c.sqlite3_column_type(statement, column) == c.SQLITE_NULL) {
                out.* = null;
            } else if (comptime isBounded(optional.child) or isBlob(optional.child)) {
                out.* = optional.child{ .len = 0 };
                try decodeValue(optional.child, statement, column, &out.*.?);
            } else {
                var present: optional.child = undefined;
                try decodeValue(optional.child, statement, column, &present);
                out.* = present;
            }
        },
        .bool => out.* = switch (try readCount(statement, column)) {
            0 => false,
            1 => true,
            else => return error.CorruptStore,
        },
        .int => |info| out.* = if (info.signedness == .signed) signed: {
            if (c.sqlite3_column_type(statement, column) != c.SQLITE_INTEGER) return error.CorruptStore;
            break :signed std.math.cast(T, c.sqlite3_column_int64(statement, column)) orelse return error.CorruptStore;
        } else std.math.cast(T, try readCount(statement, column)) orelse return error.CorruptStore,
        .@"enum" => out.* = std.meta.stringToEnum(T, try columnText(statement, column)) orelse return error.CorruptStore,
        .array => |array| {
            comptime std.debug.assert(array.child == u8);
            if (c.sqlite3_column_type(statement, column) != c.SQLITE_BLOB) return error.CorruptStore;
            const bytes = columnBytes(statement, column);
            if (bytes.len != array.len) return error.CorruptStore;
            @memcpy(out, bytes);
        },
        else => @compileError("rsql: " ++ @typeName(T) ++ " is not a typed statement value"),
    }
}
