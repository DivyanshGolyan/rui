const std = @import("std");
const rsql = @import("../rsql.zig");
const store_testing = @import("../testing.zig");

test "RUI_TEST_REQUIRE_ENGINES names engines by exact token" {
    const Name = store_testing.EngineName;
    try std.testing.expectEqual(0, (try store_testing.parseRequiredEngines("")).count());
    const listed = try store_testing.parseRequiredEngines("mysql,sqlite");
    try std.testing.expect(listed.contains(Name.mysql) and listed.contains(Name.sqlite));
    const only = try store_testing.parseRequiredEngines("sqlite");
    try std.testing.expect(only.contains(Name.sqlite) and !only.contains(Name.mysql));
    for ([_][]const u8{ "mysqlx", "my", " mysql", "mysql,", ",sqlite", "sqlite,,mysql", "postgres", "MySQL", "oracle" }) |list| {
        try std.testing.expectError(error.UnknownRequiredEngine, store_testing.parseRequiredEngines(list));
    }
}

test "a fixture's SQL is portable Rui SQL and names no SQLite mechanism" {
    inline for (store_testing.fixture_text_cases) |case| {
        const message = comptime rsql.fixtureTextError(case.text);
        if ((message != null) != case.refused) {
            std.debug.print("fixtureTextError({s}) = {?s}\n", .{ case.text, message });
            return error.FixtureVerdictChanged;
        }
    }
    try std.testing.expectEqualStrings("fixture: 'pragma' is a SQLite mechanism; write the test under sqlite_tests/", comptime rsql.fixtureTextError("DELETE FROM turn; pragma ignore_check_constraints=ON").?);
    try std.testing.expectEqualStrings("rsql: 'INSERT OR' is not portable; read in an earlier round, then guard the write", comptime rsql.fixtureTextError("INSERT OR IGNORE INTO turn VALUES(1)").?);
}
