const std = @import("std");
const rsql = @import("rsql.zig");
const inputs = @import("rsql_inputs.zig");
const Table = inputs.Table;
pub const Column = inputs.Column;
pub const Index = inputs.Index;
pub const tables = inputs.tables;
pub const indexes = inputs.indexes;
pub const mysqlCanForceIndex = inputs.mysqlCanForceIndex;

pub fn carriesSessions(comptime table: []const u8) bool {
    return comptime session_ownership.get(table) orelse @compileError("schema: no table named " ++ table);
}

const session_ownership = blk: {
    @setEvalBranchQuota(20_000);
    var entries: [tables.len]struct { []const u8, bool } = undefined;
    for (tables, &entries) |table, *entry| entry.* = .{ table.name, tableCarriesSessions(table) };
    break :blk std.StaticStringMap(bool).initComptime(entries);
};

pub const session_column_names = [_][]const u8{ "session_ref", "sender_session_ref" };

pub fn tableCarriesSessions(comptime table: Table) bool {
    for (table.columns) |column| if (contains(&session_column_names, column.name)) return true;
    return false;
}

pub fn lacks(comptime dialect: rsql.Dialect, comptime table: []const u8, comptime column: []const u8) bool {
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

pub fn sessionColumns(comptime table: []const u8) []const []const u8 {
    comptime {
        var columns: []const []const u8 = &.{};
        for (session_column_names) |column| {
            if (hasColumn(table, column)) columns = columns ++ .{column};
        }
        return columns;
    }
}

pub fn readByBoth(comptime table: []const u8) []const []const u8 {
    comptime {
        for (tables) |candidate| {
            if (!std.mem.eql(u8, candidate.name, table)) continue;
            var names: []const []const u8 = &.{};
            for (candidate.columns) |column| if (column.read_by == .both) {
                names = names ++ .{column.name};
            };
            if (names.len != 0 and sessionColumns(table).len != 2) @compileError("schema: only a table that names two Sessions reads a column by both: " ++ table);
            return names;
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

pub fn leadingColumnName(comptime index: Index) []const u8 {
    return leadingColumn(index);
}

pub const MysqlIndexForm = enum {
    leading,
    plain_unique,
};

pub fn mysqlIndexForm(comptime index: Index) ?MysqlIndexForm {
    const where = index.where orelse return null;
    if (!index.unique) return .leading;
    for (index.columns) |column| if (std.mem.eql(u8, where, column ++ " IS NOT NULL")) return .plain_unique;
    @compileError("schema: MySQL keeps no partial unique index, so " ++ index.name ++ " may only skip rows whose key column IS NULL; state any other rule as a relation check");
}

pub fn leadingColumn(comptime index: Index) []const u8 {
    const name = index.name ++ "_lead";
    checkIdentifier(name);
    if (name.len > 64) @compileError("schema: MySQL names are at most 64 characters: " ++ name);
    return name;
}

pub fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

pub fn checkIdentifier(comptime name: []const u8) void {
    if (rsql.identifierError(name, rsql.reserved_names_checked)) |message| @compileError(message);
}
