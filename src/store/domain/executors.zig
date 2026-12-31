const std = @import("std");
const tools = @import("../../tool_record.zig");
const content = @import("../../content_string.zig");
const content_sql = @import("../content_sql.zig");
const Codec = @import("../../provider_name.zig").Codec;

const signatures = blk: {
    @setEvalBranchQuota(5_000_000);
    var out: [tools.registrations.len]content_sql.TextPair = undefined;
    for (tools.registrations, &out) |row, *value| {
        value.* = .{ .first = content.digest(row.record.description), .second = content.digest(row.record.input_schema) };
    }
    break :blk out;
};

const Projection = union(enum) {
    runner,
    accepts: []const tools.Runner,
};

pub const action: Offer = .{
    .tool = "tool",
    .codec = "(SELECT proposed.codec FROM session_revision proposed WHERE proposed.session_ref=operation.session_ref AND proposed.revision=operation.settings_revision)",
};

pub const Offer = struct {
    tool: []const u8,
    codec: []const u8,

    pub fn withTool(comptime offer: Offer, comptime tool: []const u8) Offer {
        return .{ .tool = tool, .codec = offer.codec };
    }

    fn requiredBy(comptime offer: Offer, comptime record: *const tools.Record) []const u8 {
        comptime {
            var codecs: []const u8 = "";
            for (std.enums.values(Codec)) |codec| {
                if (tools.requiredRead(codec) == record) codecs = codecs ++ (if (codecs.len == 0) "" else ",") ++ "'" ++ @tagName(codec) ++ "'";
            }
            if (codecs.len == 0) @compileError("no codec uses " ++ record.name);
            return offer.codec ++ " IN (" ++ codecs ++ ")";
        }
    }

    fn registered(comptime offer: Offer, comptime projection: Projection) ?[]const u8 {
        comptime {
            @setEvalBranchQuota(200_000);
            const tool = offer.tool;
            var cases: []const u8 = "";
            for (tools.registrations, signatures) |row, pair| {
                if (row.record.owner != .rui) continue;
                if (projection == .accepts and std.mem.indexOfScalar(tools.Runner, projection.accepts, row.runner) == null) continue;
                const value = if (projection == .runner) "'" ++ @tagName(row.runner) ++ "'" else "1";
                const required = if (tools.isPrivate(row.record)) " AND " ++ offer.requiredBy(row.record) else "";
                cases = cases ++ " WHEN '" ++ row.record.name ++ "' THEN CASE WHEN " ++ pair.matches() ++ required ++ " THEN " ++ value ++ " END";
            }
            if (cases.len == 0) return null;
            const installed = "(" ++ tool ++ ".tool_record_id IN (SELECT hm.tool_record_id FROM store host " ++
                "JOIN tool_set_member hm ON hm.tool_set_id=host.host_tool_set_id WHERE host.slot=1))=1";
            const enabled = tool ++ ".owner='rui' AND " ++ tool ++ ".server='' AND " ++ tool ++ ".remote_name='' AND (" ++
                tools.sql.privateRead(tool ++ ".owner", tool ++ ".name") ++ " OR " ++ installed ++ ")";
            const selected = content_sql.publicTextPair(tool ++ ".description_content_id", tool ++ ".input_schema_content_id", "CASE " ++ tool ++ ".name" ++ cases ++ " END");
            return switch (projection) {
                .runner => " WHEN " ++ enabled ++ " THEN " ++ selected,
                .accepts => "(" ++ enabled ++ " AND " ++ selected ++ " IS NOT NULL)",
            };
        }
    }

    pub fn available(comptime offer: Offer) []const u8 {
        return offer.registered(.{ .accepts = std.enums.values(tools.Runner) }) orelse "0";
    }

    pub fn runnerTest(comptime offer: Offer, comptime runner: tools.Runner) ?[]const u8 {
        return offer.anyRunner(&.{runner});
    }

    pub fn anyRunner(comptime offer: Offer, comptime runners: []const tools.Runner) ?[]const u8 {
        comptime {
            var test_sql = offer.registered(.{ .accepts = runners });
            for (tools.owner_runners) |rule| {
                if (std.mem.indexOfScalar(tools.Runner, runners, rule.runner) == null) continue;
                const owner = offer.tool ++ ".owner='" ++ @tagName(rule.owner) ++ "'";
                test_sql = if (test_sql) |prior| "(" ++ prior ++ " OR " ++ owner ++ ")" else owner;
            }
            return test_sql;
        }
    }

    pub fn runnerOf(comptime offer: Offer) []const u8 {
        comptime {
            var sql: []const u8 = "CASE";
            for (tools.owner_runners) |rule| {
                sql = sql ++ " WHEN " ++ offer.tool ++ ".owner='" ++ @tagName(rule.owner) ++ "' THEN '" ++ @tagName(rule.runner) ++ "'";
            }
            return sql ++ (offer.registered(.runner) orelse "") ++ " END";
        }
    }
};
