const std = @import("std");
const tools = @import("../../tool_record.zig");
const content = @import("../../content_string.zig");
const content_sql = @import("../content_sql.zig");

const signatures = blk: {
    @setEvalBranchQuota(5_000_000);
    var out: [tools.registrations.len]content_sql.TextPair = undefined;
    for (tools.registrations, &out, 0..) |row, *value, index| {
        value.* = .{ .first = content.digest(row.record.description), .second = content.digest(row.record.input_schema) };
        for (tools.registrations[0..index], out[0..index]) |prior, key| {
            if (row.record.owner != .rui or prior.record.owner != .rui) continue;
            if (tools.isPrivate(row.record) or tools.isPrivate(prior.record)) continue;
            if (row.runner != prior.runner and std.meta.eql(key, value.*))
                @compileError("ambiguous local executor metadata for " ++ prior.record.name ++ " and " ++ row.record.name);
        }
    }
    break :blk out;
};

const Projection = union(enum) {
    runner,
    accepts: []const tools.Runner,
};

fn registered(comptime tool: []const u8, comptime private: bool, comptime projection: Projection) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var cases: []const u8 = "";
        for (tools.registrations, signatures) |row, pair| {
            if (row.record.owner != .rui or tools.isPrivate(row.record) != private) continue;
            if (projection == .accepts and std.mem.indexOfScalar(tools.Runner, projection.accepts, row.runner) == null) continue;
            const value = if (projection == .runner) "'" ++ @tagName(row.runner) ++ "'" else "1";
            cases = cases ++ " WHEN " ++ pair.matches() ++ " THEN " ++ value;
        }
        if (cases.len == 0) return null;
        const enabled = if (private)
            tools.sql.privateRead(tool ++ ".owner", tool ++ ".name") ++ " AND " ++ tool ++ ".server='' AND " ++ tool ++ ".remote_name=''"
        else
            tool ++ ".owner='rui' AND (" ++ tool ++ ".tool_record_id IN (SELECT hm.tool_record_id FROM store host " ++
                "JOIN tool_set_member hm ON hm.tool_set_id=host.host_tool_set_id WHERE host.slot=1))=1";
        const selected = content_sql.publicTextPair(tool ++ ".description_content_id", tool ++ ".input_schema_content_id", "CASE" ++ cases ++ " END");
        return switch (projection) {
            .runner => " WHEN " ++ enabled ++ " THEN " ++ selected,
            .accepts => "(" ++ enabled ++ " AND " ++ selected ++ " IS NOT NULL)",
        };
    }
}

pub fn privateRead(comptime tool: []const u8) []const u8 {
    return registered(tool, true, .{ .accepts = std.enums.values(tools.Runner) }) orelse "0";
}

pub fn available(comptime tool: []const u8) []const u8 {
    return local(tool, std.enums.values(tools.Runner)) orelse "0";
}

fn local(comptime tool: []const u8, comptime runners: []const tools.Runner) ?[]const u8 {
    const private = registered(tool, true, .{ .accepts = runners });
    const public = registered(tool, false, .{ .accepts = runners }) orelse return private;
    return if (private) |read| "(" ++ public ++ " OR " ++ read ++ ")" else public;
}

pub fn runnerTest(comptime tool: []const u8, comptime runner: tools.Runner) ?[]const u8 {
    return anyRunner(tool, &.{runner});
}

pub fn anyRunner(comptime tool: []const u8, comptime runners: []const tools.Runner) ?[]const u8 {
    comptime {
        var test_sql = local(tool, runners);
        for (tools.owner_runners) |rule| {
            if (std.mem.indexOfScalar(tools.Runner, runners, rule.runner) == null) continue;
            const owner = tool ++ ".owner='" ++ @tagName(rule.owner) ++ "'";
            test_sql = if (test_sql) |prior| "(" ++ prior ++ " OR " ++ owner ++ ")" else owner;
        }
        return test_sql;
    }
}

pub fn runnerOf(comptime tool: []const u8) []const u8 {
    comptime {
        var sql: []const u8 = "CASE";
        for (tools.owner_runners) |rule| {
            sql = sql ++ " WHEN " ++ tool ++ ".owner='" ++ @tagName(rule.owner) ++ "' THEN '" ++ @tagName(rule.runner) ++ "'";
        }
        for ([_]bool{ true, false }) |private| sql = sql ++ (registered(tool, private, .runner) orelse "");
        return sql ++ " END";
    }
}
