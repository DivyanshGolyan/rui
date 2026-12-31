const std = @import("std");
const tools = @import("../../tool_record.zig");
const tool_name = @import("../../tool_name.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const rsql = @import("../rsql.zig");
const content = @import("content.zig");
const tool_set = @import("tool_set.zig");
const tool_offer = @This();

const projected = rsql.Read(.{
    .loop_debt = true,
    .compound = true,
    .sql = "SELECT tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms,input_schema.digest AS input_schema," ++
        content.Field.textColumns("description", "tool.description_content_id") ++ ",CASE WHEN tool.tool_record_id=intended.tool_record_id THEN member.tool_set_id ELSE host.host_tool_set_id END AS source," ++
        "(((?2=0 OR " ++ tool_set.missingDiscoverySql("?2", "host.host_tool_set_id") ++ ") AND (member.tool_set_id=?1 OR intended.owner<>'mcp')) OR " ++ tool_set.loadedSql("?2", "tool") ++ ") AS loaded " ++
        "FROM tool_set_member member JOIN tool_record intended ON intended.tool_record_id=member.tool_record_id " ++
        "JOIN store host ON host.slot=1 AND host.host_tool_set_id IS NOT NULL " ++
        "JOIN tool_record tool ON tool.tool_record_id=CASE WHEN " ++ tools.sql.privateRead("intended.owner", "intended.name") ++ " THEN intended.tool_record_id ELSE " ++
        tool_set.installedRecordSql("intended", "host.host_tool_set_id") ++ " END " ++
        "AND (?5<>" ++ tool_set.child_mode_sql ++ " OR intended.owner<>'mcp' OR tool.tool_record_id=intended.tool_record_id) " ++
        content.Field.join("description", "tool.description_content_id") ++ content.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE member.tool_set_id IN (?1,?4,host.host_tool_set_id) AND (" ++ tool_set.effectiveSql("intended", "?1", "host.host_tool_set_id", "?5") ++
        " OR " ++ tool_set.discoveredSql("intended", "?4") ++ ") AND intended.owner<>'app' AND " ++ tools.sql.offered("intended.owner") ++ " AND NOT " ++ tools.sql.retired("intended.owner", "intended.name") ++ " " ++
        "AND (tool.owner<>'mcp' OR " ++ eligibleExternalSql("?1", "tool") ++ ") " ++
        "UNION ALL SELECT tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms,input_schema.digest AS input_schema," ++
        content.Field.textColumns("description", "tool.description_content_id") ++ ",member.tool_set_id AS source," ++
        "(?2=0 OR " ++ appLoadedSql("tool", "?5", "?2") ++ " OR " ++ tool_set.missingDiscoverySql("?2", "(SELECT host_tool_set_id FROM store WHERE slot=1)") ++ ") AS loaded " ++
        "FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        content.Field.join("description", "tool.description_content_id") ++ content.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE member.tool_set_id=?3 AND tool.owner='app' AND " ++ eligibleAppSql("?1", "tool", "?5") ++ " ORDER BY name",
    .Args = struct { allowed: u64, loaded: u64, app: u64, discover: u64, mode: u64 },
    .Row = struct {
        name: Bounded(tools.max_name_bytes),
        remote_name: Bounded(tools.max_remote_bytes),
        owner: tools.Owner,
        server: Bounded(tools.max_server_bytes),
        replay: Bounded(6),
        restart_limit: u64,
        wait_ms: u64,
        input_schema: ?[32]u8,
        description_ref: rsql.Positive,
        description_length: ?u64,
        description_digest: ?[32]u8,
        description_private: ?bool,
        source: rsql.Positive,
        loaded: bool,
    },
    .cardinality = .each,
});
pub const OfferedRecord = projected.Row;

pub fn project(a: anytype, allowed: u64, loaded: ?u64, app: u64, discover: u64, mode: u64, sink: anytype) void {
    a.readEach(projected, .{ .allowed = allowed, .loaded = loaded orelse 0, .app = app, .discover = discover, .mode = mode }, if (discover == 0) tool_name.max_offered_tools + 1 else std.math.maxInt(u64), sink);
}

const Projection = struct {
    members: [tool_name.max_offered_tools]tool_set.Member = undefined,
    count: usize = 0,
    invalid: bool = false,

    pub fn visit(self: *Projection, row: *const OfferedRecord) bool {
        if (!row.loaded) return true;
        if (self.count == self.members.len) {
            self.invalid = true;
            return false;
        }
        const app = tool_set.storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.wait_ms) catch {
            self.invalid = true;
            return false;
        };
        const identity: tools.RecordIdentity = .{
            .name = row.name.slice(),
            .remote_name = row.remote_name.slice(),
            .owner = row.owner,
            .server = row.server.slice(),
            .description = tools.storedDigest(row.owner, .description, row.description_digest),
            .input_schema = tools.storedDigest(row.owner, .input_schema, row.input_schema),
            .app = app,
        };
        self.members[self.count] = .{ .name = row.name, .owner = row.owner, .source = row.source.get(), .digest = identity.digest() };
        self.count += 1;
        return true;
    }
};

pub fn roundTripDigestsOf(a: anytype, set: u64, freeze: *Freeze, selection: *tool_set.SavedSelection) !void {
    freeze.project(a, set, set, set, 0);
    selection.queue(a, set);
    try a.run();
}

pub fn laneAppSetSql(comptime session_alias: []const u8) []const u8 {
    return "(SELECT lane_head.app_tool_set_id FROM session lane" ++ rsql.headRevisionSql("lane", "lane_head") ++ "WHERE lane.session_ref=" ++ session_alias ++ ".app_lane)";
}

fn appNamesSql(comptime set: []const u8) []const u8 {
    return "SELECT an_tool.name FROM tool_set_member an_member JOIN tool_record an_tool ON an_tool.tool_record_id=an_member.tool_record_id " ++
        "WHERE an_member.tool_set_id=" ++ set ++ " AND an_tool.owner='app'";
}

fn eligibleExternalSql(comptime allowed: []const u8, comptime tool: []const u8) []const u8 {
    const private_read = "EXISTS(SELECT 1 FROM tool_set_member pm JOIN tool_record pt ON pt.tool_record_id=pm.tool_record_id " ++
        "WHERE pm.tool_set_id=" ++ allowed ++ " AND " ++ tools.sql.privateRead("pt.owner", "pt.name") ++ ")";
    return "NOT (" ++ tools.sql.reservedByPrivateRead(tool ++ ".name") ++ " AND " ++ private_read ++ ")";
}

fn hostShadowsSql(comptime alias: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM store host_s JOIN tool_set_member host_m ON host_m.tool_set_id=host_s.host_tool_set_id " ++
        "JOIN tool_record host_t ON host_t.tool_record_id=host_m.tool_record_id WHERE host_s.slot=1 AND host_t.name=" ++ alias ++ ".name)";
}

fn appLoadedSql(comptime tool: []const u8, comptime mode: []const u8, comptime loaded: []const u8) []const u8 {
    return "(" ++ mode ++ "<>" ++ tool_set.child_mode_sql ++ " OR " ++ tool ++ ".tool_record_id IN (SELECT loaded_app.tool_record_id FROM tool_set_member loaded_app WHERE loaded_app.tool_set_id=" ++ loaded ++ "))";
}

fn eligibleAppSql(comptime allowed: []const u8, comptime tool: []const u8, comptime mode: []const u8) []const u8 {
    return "((" ++ mode ++ "=" ++ tool_set.child_mode_sql ++ " AND " ++ tool ++ ".tool_record_id IN (SELECT granted.tool_record_id FROM tool_set_member granted WHERE granted.tool_set_id=" ++ allowed ++ ")) OR (" ++
        mode ++ "<>" ++ tool_set.child_mode_sql ++ " AND (NOT EXISTS(" ++ appNamesSql(allowed) ++ ") OR " ++ tool ++ ".name IN (" ++ appNamesSql(allowed) ++ ")))) AND NOT " ++ hostShadowsSql(tool) ++
        " AND " ++ eligibleExternalSql(allowed, tool);
}

pub const lane_join_sql = rsql.headRevisionSql("s", "head") ++ "LEFT JOIN session offer_lane ON offer_lane.session_ref=s.app_lane" ++ rsql.headRevisionSql("offer_lane", "offer_head");

const offered = tool_set.offeredSetSql("head");
const obsolete_record_sql = "EXISTS(SELECT 1 FROM tool_set_member tm JOIN tool_record tool ON tool.tool_record_id=tm.tool_record_id " ++
    "WHERE tm.tool_set_id=" ++ offered ++ " AND (" ++ tools.sql.retired("tool.owner", "tool.name") ++
    " OR (tool.owner IN ('rui','provider','mcp') AND NOT " ++ tools.sql.privateRead("tool.owner", "tool.name") ++ " AND tm.tool_record_id NOT IN " ++
    "(SELECT hm.tool_record_id FROM store host JOIN tool_set_member hm ON hm.tool_set_id=host.host_tool_set_id WHERE host.slot=1))" ++
    " OR (tool.owner='app' AND tm.tool_record_id NOT IN " ++
    "(SELECT am.tool_record_id FROM tool_set_member am WHERE am.tool_set_id=offer_head.app_tool_set_id))))";

fn offeredToModelSql(comptime session: []const u8, comptime head: []const u8, comptime tool: []const u8) []const u8 {
    const mode = tool_set.modeSql(session);
    return eligibleAppSql(head ++ ".tool_set_id", tool, mode) ++ " AND " ++ appLoadedSql(tool, mode, tool_set.offeredSetSql(head));
}

const lane_mismatch_sql = "EXISTS(SELECT 1 FROM tool_set_member lm JOIN tool_record lt ON lt.tool_record_id=lm.tool_record_id " ++
    "WHERE lm.tool_set_id=offer_head.app_tool_set_id AND lt.owner='app' AND (" ++ offeredToModelSql("s", "head", "lt") ++ ") <> " ++
    "(lm.tool_record_id IN (SELECT om.tool_record_id FROM tool_set_member om WHERE om.tool_set_id=" ++ offered ++ ")))";

const changed_defaults_sql = "(coalesce(s.follow_defaults,0)=1 AND EXISTS(SELECT 1 FROM tool_set_member member JOIN tool_record def ON def.tool_record_id=member.tool_record_id " ++
    "JOIN store catalog_defaults ON catalog_defaults.slot=1 WHERE member.tool_set_id IN (" ++ offered ++ ",catalog_defaults.host_tool_set_id) AND def.owner IN ('rui','provider') AND " ++
    tool_set.effectiveSql("def", offered, "catalog_defaults.host_tool_set_id", "(CASE WHEN head.loaded_tool_set_id IS NULL THEN " ++ tool_set.modeSql("s") ++ " ELSE 0 END)") ++ " <> (member.tool_set_id=" ++ offered ++ ")))";

pub const stale_sql = obsolete_record_sql ++ " OR " ++ lane_mismatch_sql ++ " OR " ++ changed_defaults_sql;

fn offeredAppSql(comptime set: []const u8) []const u8 {
    return "SELECT o_member.tool_record_id FROM tool_set_member o_member JOIN tool_record o_tool ON o_tool.tool_record_id=o_member.tool_record_id " ++
        "WHERE o_member.tool_set_id=" ++ set ++ " AND o_tool.owner='app'";
}

fn expectedAppSql(comptime session_alias: []const u8, comptime head_alias: []const u8) []const u8 {
    return "SELECT e_member.tool_record_id FROM tool_set_member e_member JOIN tool_record e_tool ON e_tool.tool_record_id=e_member.tool_record_id " ++
        "WHERE e_member.tool_set_id=" ++ laneAppSetSql(session_alias) ++ " AND e_tool.owner='app' AND " ++ offeredToModelSql(session_alias, head_alias, "e_tool");
}

pub const stale_oracle_sql = "EXISTS(SELECT 1 FROM tool_set_member rm JOIN tool_record rt ON rt.tool_record_id=rm.tool_record_id " ++
    "WHERE rm.tool_set_id=" ++ tool_set.offeredSetSql("head") ++ " AND " ++ tools.sql.retired("rt.owner", "rt.name") ++ ") OR " ++
    "EXISTS(SELECT 1 FROM tool_set_member tm JOIN tool_record tool ON tool.tool_record_id=tm.tool_record_id " ++
    "WHERE tm.tool_set_id=" ++ tool_set.offeredSetSql("head") ++ " AND tool.owner IN ('rui','provider','mcp') AND NOT " ++ tools.sql.privateRead("tool.owner", "tool.name") ++ " AND tm.tool_record_id NOT IN " ++
    "(SELECT hm.tool_record_id FROM store host JOIN tool_set_member hm ON hm.tool_set_id=host.host_tool_set_id WHERE host.slot=1)) OR " ++
    "EXISTS(" ++ offeredAppSql(tool_set.offeredSetSql("head")) ++ " AND o_member.tool_record_id NOT IN (" ++ expectedAppSql("s", "head") ++ ")) OR " ++
    "EXISTS(" ++ expectedAppSql("s", "head") ++ " AND e_member.tool_record_id NOT IN (" ++ offeredAppSql(tool_set.offeredSetSql("head")) ++ "))";

pub const Offered = struct {
    allowed: u64,
    loaded: ?u64,
    host: u64,
    app: u64,
    mode: u64,

    const rules = rules: {
        @setEvalBranchQuota(100_000);
        break :rules std.hash.Wyhash.hash(0, stale_sql ++ projected.sql);
    };

    pub fn key(sets: Offered) u64 {
        const ids = [_]u64{ sets.allowed, sets.loaded orelse 0, sets.host, sets.app, sets.mode };
        return std.hash.Wyhash.hash(rules, std.mem.sliceAsBytes(&ids)) >> 1 | 1;
    }

    pub fn decided(sets: Offered, stored_key: ?u64, stored_set: ?u64, oracle_stale: bool) error{CorruptStore}!?u64 {
        if (stored_set == null or stored_key != sets.key()) return null;
        if (@import("builtin").is_test and @import("../self_checks.zig").testing_on and oracle_stale == (stored_set == sets.loaded orelse sets.allowed)) return error.CorruptStore;
        return stored_set;
    }
};

pub const Stored = struct { key: u64, set: u64 };

pub fn created(allowed: u64, loaded: ?u64, host: u64, lane_apps: bool, mode: u64) ?Stored {
    if (lane_apps) return null;
    const sets: Offered = .{ .allowed = allowed, .loaded = loaded, .host = host, .app = 0, .mode = mode };
    return .{ .key = sets.key(), .set = loaded orelse allowed };
}

pub const Freeze = struct {
    projection: Projection = .{},
    interning: tool_set.Interning = .{},

    pub fn project(freeze: *Freeze, a: anytype, allowed: u64, loaded: ?u64, app: u64, mode: u64) void {
        freeze.* = .{};
        tool_offer.project(a, allowed, loaded, app, 0, mode, &freeze.projection);
    }

    pub fn intern(freeze: *Freeze, a: anytype) !void {
        if (freeze.projection.invalid) return error.CorruptStore;
        freeze.interning.queue(a, freeze.members());
    }

    pub fn save(freeze: *Freeze, a: anytype, concurrent: bool) !?u64 {
        return freeze.interning.save(a, freeze.members(), concurrent);
    }

    fn members(freeze: *const Freeze) []const tool_set.Member {
        return freeze.projection.members[0..freeze.projection.count];
    }
};
