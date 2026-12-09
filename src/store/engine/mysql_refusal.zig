const std = @import("std");
const store_path = @import("../../store_path.zig");
const validStoreId = @import("../../store_id.zig").valid;

pub const Facts = struct {
    server_version: []const u8,
    version_comment: []const u8,
    read_only: bool,
    super_read_only: bool,
    innodb_flush_log_at_trx_commit: u64,
    sync_binlog: u64,
    log_bin: bool,
    binlog_format: []const u8,
    doublewrite: []const u8 = "ON",
};
const version_policy = @import("../../store/wire/mysql.zig");
pub const VersionError = version_policy.VersionError;
pub const StartError = VersionError || error{ MysqlReadOnly, MysqlFlushLogUnsafe, MysqlSyncBinlogUnsafe, MysqlStatementBinlog };

pub fn refusal(facts: Facts) ?StartError {
    if (version_policy.versionRefusal(facts.server_version, facts.version_comment)) |err| return err;
    if (facts.read_only or facts.super_read_only) return error.MysqlReadOnly;
    if (facts.innodb_flush_log_at_trx_commit != 1) return error.MysqlFlushLogUnsafe;
    if (facts.log_bin and facts.sync_binlog != 1) return error.MysqlSyncBinlogUnsafe;
    if (std.ascii.eqlIgnoreCase(facts.binlog_format, "STATEMENT")) return error.MysqlStatementBinlog;
    return null;
}

pub const IdentityError = error{WrongStoreIdentity};

/// The names an open asks for. The database name is also the connection-owned lock's name, and GET_LOCK
/// takes at most 64 characters: a longer name must not be truncated into another Store's lock.
pub fn namesRefusal(database: []const u8, selector: []const u8) ?IdentityError {
    if (database.len == 0 or database.len > 64) return error.WrongStoreIdentity;
    if (selector.len > store_path.max_bytes or !std.unicode.utf8ValidateSlice(selector)) return error.WrongStoreIdentity;
    return null;
}

pub const LockError = error{ StoreConnectionLost, StoreLocked, CorruptStore };

/// GET_LOCK's answer: 1 holds the lock, 0 means another connection holds it, NULL that the attempt failed.
pub fn lockRefusal(acquired: ?u64) ?LockError {
    return switch (acquired orelse return error.StoreConnectionLost) {
        1 => null,
        0 => error.StoreLocked,
        else => error.CorruptStore,
    };
}

pub const FormatError = error{ MalformedStoreFormat, StoreSchemaAhead, StoreSchemaBehind, StoreSchemaMissing };

/// What a Store's format says: the format found, when it is a number a build can name, and why an open refuses.
pub const Format = struct {
    found: ?u32,
    refusal: ?(FormatError || IdentityError),
};

/// The store row an open reads, as text: a negative format must still name itself.
pub const StoreRow = struct {
    format: []const u8,
    store_id: []const u8,
    selector_matches: bool,
};

/// Judges the store row against the build's format `current`: the format first, then the row's identity.
pub fn storeRow(row: StoreRow, current: u32) Format {
    const format = std.fmt.parseInt(i64, row.format, 10) catch return .{ .found = null, .refusal = error.MalformedStoreFormat };
    const found = std.math.cast(u32, format) orelse
        return .{ .found = null, .refusal = if (format < 0) error.MalformedStoreFormat else error.StoreSchemaAhead };
    const refused: ?(FormatError || IdentityError) = if (found < current)
        error.StoreSchemaBehind
    else if (found > current)
        error.StoreSchemaAhead
    else if (!row.selector_matches or !validStoreId(row.store_id))
        error.WrongStoreIdentity
    else
        null;
    return .{ .found = found, .refusal = refused };
}

/// A format kept in store_meta, which always refuses.
pub const MetaFormat = struct { found: ?u32, refusal: FormatError };

/// A Store from before the store row kept its format in store_meta: behind when its format is older than
/// `current`, and otherwise missing the store row.
pub fn metaFormat(text: []const u8, current: u32) MetaFormat {
    const found = std.fmt.parseInt(u32, text, 10) catch return .{ .found = null, .refusal = error.MalformedStoreFormat };
    return .{ .found = found, .refusal = if (found < current) error.StoreSchemaBehind else error.StoreSchemaMissing };
}

test "store.mysql an open refuses database names its lock cannot hold and selectors a Store cannot name" {
    const long_selector: [store_path.max_bytes + 1]u8 = @splat('s');
    const longest_database: [64]u8 = @splat('d');
    const long_database: [65]u8 = @splat('d');
    const cases = [_]struct { database: []const u8, selector: []const u8, refused: bool }{
        .{ .database = "rui", .selector = "rui", .refused = false },
        .{ .database = &longest_database, .selector = "", .refused = false },
        .{ .database = &longest_database, .selector = long_selector[0..store_path.max_bytes], .refused = false },
        .{ .database = "", .selector = "rui", .refused = true },
        .{ .database = &long_database, .selector = "rui", .refused = true },
        .{ .database = "rui", .selector = &long_selector, .refused = true },
        .{ .database = "rui", .selector = "\xff", .refused = true },
        .{ .database = "rui", .selector = "caf\xc3", .refused = true },
        .{ .database = "rui", .selector = "café", .refused = false },
    };
    for (cases) |case| {
        const expected: ?IdentityError = if (case.refused) error.WrongStoreIdentity else null;
        try std.testing.expectEqual(expected, namesRefusal(case.database, case.selector));
    }
}

test "store.mysql GET_LOCK's answer holds, refuses or loses the lock" {
    const cases = [_]struct { ?u64, ?LockError }{
        .{ 1, null },
        .{ 0, error.StoreLocked },
        .{ null, error.StoreConnectionLost },
        .{ 2, error.CorruptStore },
        .{ std.math.maxInt(u64), error.CorruptStore },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], lockRefusal(case[0]));
}

test "store.mysql a store row admits an open only at the build's format and the Store's own identity" {
    const id = "0123456789abcdef0123456789abcdef";
    const Case = struct { format: []const u8, store_id: []const u8 = id, matches: bool = true, found: ?u32, refusal: ?(FormatError || IdentityError) };
    const cases = [_]Case{
        .{ .format = "140", .found = 140, .refusal = null },
        .{ .format = "1", .found = 1, .refusal = error.StoreSchemaBehind },
        .{ .format = "139", .found = 139, .refusal = error.StoreSchemaBehind },
        .{ .format = "0", .found = 0, .refusal = error.StoreSchemaBehind },
        .{ .format = "141", .found = 141, .refusal = error.StoreSchemaAhead },
        .{ .format = "4294967295", .found = 4294967295, .refusal = error.StoreSchemaAhead },
        .{ .format = "4294967296", .found = null, .refusal = error.StoreSchemaAhead },
        .{ .format = "-1", .found = null, .refusal = error.MalformedStoreFormat },
        .{ .format = "-4294967296", .found = null, .refusal = error.MalformedStoreFormat },
        .{ .format = "", .found = null, .refusal = error.MalformedStoreFormat },
        .{ .format = "1x", .found = null, .refusal = error.MalformedStoreFormat },
        .{ .format = "99999999999999999999", .found = null, .refusal = error.MalformedStoreFormat },
        // The format is judged before the identity, and still reported when the identity refuses.
        .{ .format = "1", .matches = false, .found = 1, .refusal = error.StoreSchemaBehind },
        .{ .format = "140", .matches = false, .found = 140, .refusal = error.WrongStoreIdentity },
        .{ .format = "140", .store_id = "not-an-id", .found = 140, .refusal = error.WrongStoreIdentity },
        .{ .format = "140", .store_id = "0123456789ABCDEF0123456789abcdef", .found = 140, .refusal = error.WrongStoreIdentity },
        .{ .format = "140", .store_id = "", .found = 140, .refusal = error.WrongStoreIdentity },
    };
    for (cases) |case| {
        const format = storeRow(.{ .format = case.format, .store_id = case.store_id, .selector_matches = case.matches }, 140);
        try std.testing.expectEqual(case.found, format.found);
        try std.testing.expectEqual(case.refusal, format.refusal);
    }
}

test "store.mysql a store_meta format always refuses, naming the format to migrate from" {
    const cases = [_]struct { []const u8, ?u32, FormatError }{
        .{ "1", 1, error.StoreSchemaBehind },
        .{ "139", 139, error.StoreSchemaBehind },
        .{ "140", 140, error.StoreSchemaMissing },
        .{ "141", 141, error.StoreSchemaMissing },
        .{ "-1", null, error.MalformedStoreFormat },
        .{ "4294967296", null, error.MalformedStoreFormat },
        .{ "", null, error.MalformedStoreFormat },
    };
    for (cases) |case| {
        const format = metaFormat(case[0], 140);
        try std.testing.expectEqual(case[1], format.found);
        try std.testing.expectEqual(case[2], format.refusal);
    }
}

test "store.mysql refusal exhausts version, durability and replica combinations" {
    const versions = [_]struct { server_version: []const u8, comment: []const u8 = "MySQL", err: ?VersionError = null }{
        .{ .server_version = "8.4.0" },
        .{ .server_version = "8.4.13-commercial" },
        .{ .server_version = "9.0.1" },
        .{ .server_version = "5.7.44", .err = error.MysqlTooOld },
        .{ .server_version = "8.0.40", .err = error.MysqlTooOld },
        .{ .server_version = "8.3.0", .err = error.MysqlTooOld },
        .{ .server_version = "garbage", .err = error.MysqlTooOld },
        .{ .server_version = "8", .err = error.MysqlTooOld },
        .{ .server_version = "", .err = error.MysqlTooOld },
        .{ .server_version = "+9.1.0", .err = error.MysqlTooOld },
        .{ .server_version = "8.0_4.0", .err = error.MysqlTooOld },
        .{ .server_version = "8..0", .err = error.MysqlTooOld },
        .{ .server_version = "4294967296.4.0", .err = error.MysqlTooOld },
        .{ .server_version = "5.5.5-10.11.0-MariaDB", .err = error.MysqlIsMariadb },
        .{ .server_version = "10.11.0-mArIaDb", .err = error.MysqlIsMariadb },
        .{ .server_version = "8.4.0", .comment = "MariaDB Server", .err = error.MysqlIsMariadb },
        .{ .server_version = "garbage", .comment = "mariadb", .err = error.MysqlIsMariadb },
    };
    for (versions) |version| for (0..2) |read_only| for (0..2) |super_read_only| for (0..3) |flush| for (0..3) |sync| for (0..2) |bin| for ([_][]const u8{ "ROW", "MIXED", "STATEMENT", "statement" }) |format| {
        const facts: Facts = .{ .server_version = version.server_version, .version_comment = version.comment, .read_only = read_only != 0, .super_read_only = super_read_only != 0, .innodb_flush_log_at_trx_commit = flush, .sync_binlog = sync, .log_bin = bin != 0, .binlog_format = format };
        const expected: ?StartError = if (version.err) |err| err else if (read_only != 0 or super_read_only != 0) error.MysqlReadOnly else if (flush != 1) error.MysqlFlushLogUnsafe else if (bin != 0 and sync != 1) error.MysqlSyncBinlogUnsafe else if (std.ascii.eqlIgnoreCase(format, "STATEMENT")) error.MysqlStatementBinlog else null;
        try std.testing.expectEqual(expected, refusal(facts));
    };
}

test "store.mysql doublewrite is diagnostic only" {
    for ([_][]const u8{ "ON", "OFF", "DETECT_ONLY", "DETECT_AND_RECOVER" }) |doublewrite| {
        const facts: Facts = .{ .server_version = "8.4.3", .version_comment = "MySQL", .read_only = false, .super_read_only = false, .innodb_flush_log_at_trx_commit = 1, .sync_binlog = 1, .log_bin = true, .binlog_format = "ROW", .doublewrite = doublewrite };
        try std.testing.expectEqual(@as(?StartError, null), refusal(facts));
    }
}
