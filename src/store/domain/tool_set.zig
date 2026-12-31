const std = @import("std");
const defaults = @import("../../configuration_defaults.zig");
const command_input = @import("../../command_input.zig");
const content_string = @import("../../content_string.zig");
const tool_name = @import("../../tool_name.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const tool_record = @import("../../tool_record.zig");
const app_tools = @import("../../tool_record.zig").app_tools;
const rsql = @import("../rsql.zig");
const content_domain = @import("content.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");

const lookup_set = rsql.Read(.{
    .sql = "SELECT tool_set_id FROM tool_set WHERE digest=?1",
    .Args = struct { digest: [32]u8 },
    .Row = struct { tool_set_id: rsql.Positive },
    .cardinality = .optional,
});

const lookup_record = rsql.Read(.{
    .sql = "SELECT tool_record_id FROM tool_record WHERE name=?1 AND remote_name=?2 AND owner=?3 AND server=?4 AND replay=?5 AND restart_limit=?6 AND wait_ms=?7 AND description_content_id=?8 AND input_schema_content_id=?9",
    .Args = struct { name: []const u8, remote: []const u8, owner: tool_record.Owner, server: []const u8, replay: []const u8, restart_limit: u64, wait_ms: u64, description: u64, input_schema: u64 },
    .Row = struct { tool_record_id: rsql.Positive },
    .cardinality = .optional,
});

const insert_record = rsql.Write(.{
    .sql = "INSERT INTO tool_record(tool_record_id,name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
    .Args = struct { id: u64, name: []const u8, remote: []const u8, owner: tool_record.Owner, server: []const u8, replay: []const u8, restart_limit: u64, wait_ms: u64, description: u64, input_schema: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const insert_set = rsql.Write(.{
    .sql = "INSERT INTO tool_set(tool_set_id,digest,member_count,detail) VALUES(?1,?2,?3,?4)",
    .Args = struct { id: u64, digest: [32]u8, count: u64, detail: ?[]const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn detailSql(comptime set_column: []const u8) []const u8 {
    comptime {
        var members: []const u8 = "";
        for (std.enums.values(tool_record.Owner)) |owner| {
            members = members ++ (if (members.len == 0) "" else ",") ++ "'" ++ @tagName(owner) ++ "',@json(coalesce((SELECT @json_list(tool.name,member.ordinal) FROM tool_set_member member " ++
                "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=" ++ set_column ++ " AND tool.owner='" ++ @tagName(owner) ++ "'),'[]'))";
        }
        return "json_object(" ++ members ++ ")";
    }
}

const write_detail = rsql.Write(.{
    .sql = "UPDATE tool_set SET detail=" ++ detailSql("?1") ++ " WHERE tool_set_id=?1",
    .Args = struct { id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn providerCountSql(comptime set_alias: []const u8) []const u8 {
    return "@json_length(" ++ set_alias ++ ".detail,'$.provider')";
}

pub fn declarableCountSql(comptime set_alias: []const u8) []const u8 {
    comptime var out: []const u8 = "(" ++ set_alias ++ ".member_count-" ++ providerCountSql(set_alias);
    inline for (std.enums.values(tool_record.Owner)) |owner| {
        if (comptime !owner.offered()) out = out ++ "-@json_length(" ++ set_alias ++ ".detail,'$." ++ @tagName(owner) ++ "')";
    }
    return out ++ ")";
}

pub fn offeredSetSql(comptime revision_alias: []const u8) []const u8 {
    return "coalesce(" ++ revision_alias ++ ".loaded_tool_set_id," ++ revision_alias ++ ".tool_set_id)";
}

pub fn namesSql(comptime set_column: []const u8) []const u8 {
    return matchingNamesSql(set_column, "");
}

pub fn currentNamesSql(comptime session: []const u8, comptime head: []const u8, comptime loaded: bool) []const u8 {
    const host = "(SELECT host_tool_set_id FROM store WHERE slot=1)";
    const mode = modeSql(session);
    const defaults_set = "(CASE WHEN " ++ mode ++ "=1 THEN " ++ host ++ " END)";
    const saved = head ++ ".tool_set_id";
    const filter = if (loaded) " AND (" ++ loadedSql(head ++ ".loaded_tool_set_id", "tool") ++ " OR " ++ missingDiscoverySql(head ++ ".loaded_tool_set_id", host) ++ ")" else "";
    return "(SELECT @ordered @list(tool.name) FROM tool_set_member member CROSS JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        "WHERE member.tool_set_id IN (" ++ saved ++ "," ++ defaults_set ++ ") AND " ++ effectiveSql("tool", saved, host, mode) ++ filter ++
        " AND NOT " ++ uninstalledSql("tool", host) ++ " AND NOT " ++ tool_record.sql.privateRead("tool.owner", "tool.name") ++
        " AND NOT " ++ tool_record.sql.retired("tool.owner", "tool.name") ++ ")";
}

pub fn missingDiscoverySql(comptime loaded: []const u8, comptime host: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM tool_set_member dm JOIN tool_record dt ON dt.tool_record_id=dm.tool_record_id WHERE dm.tool_set_id=" ++ loaded ++
        " AND dt.owner='rui' AND dt.name='" ++ defaults.discovery_tool ++ "' AND " ++ uninstalledSql("dt", host) ++ ")";
}

pub fn loadedSql(comptime loaded: []const u8, comptime record: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM tool_set_member lm JOIN tool_record lt ON lt.tool_record_id=lm.tool_record_id WHERE lm.tool_set_id=" ++ loaded ++ " AND lt.name=" ++ record ++ ".name)";
}

fn matchingNamesSql(comptime set_column: []const u8, comptime filter: []const u8) []const u8 {
    return "(SELECT @list(tool.name) FROM tool_set_member member " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=" ++ set_column ++ filter ++ " AND NOT " ++ tool_record.sql.retired("tool.owner", "tool.name") ++ ")";
}

pub fn hostShadowsSql(comptime alias: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM store host_s JOIN tool_set_member host_m ON host_m.tool_set_id=host_s.host_tool_set_id " ++
        "JOIN tool_record host_t ON host_t.tool_record_id=host_m.tool_record_id WHERE host_s.slot=1 AND host_t.name=" ++ alias ++ ".name)";
}

pub const max_names_bytes = tool_name.max_names_bytes;
pub const max_offered_names_bytes = tool_name.max_offered_names_bytes;
pub const max_app_names_bytes = tool_name.max_app_names_bytes;

const insert_selected_member = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) SELECT ?1,?2,member.tool_record_id " ++
        "FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id IN (?3,?5) AND tool.name=?4 " ++
        "AND (member.tool_set_id=?3 OR NOT EXISTS(SELECT 1 FROM tool_set_member host_member JOIN tool_record host_tool ON host_tool.tool_record_id=host_member.tool_record_id " ++
        "WHERE host_member.tool_set_id=?3 AND host_tool.name=?4))",
    .Args = struct { set: u64, ordinal: u64, source: u64, name: []const u8, app: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const insert_tool_set_member = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) SELECT ?1,?2,tool.tool_record_id FROM tool_record tool " ++
        "WHERE tool.name=?3 AND tool.owner=?4 AND tool.server=?5 AND tool.description_content_id IN " ++ content_domain.publicIdsOf("?6", "?7", "?14") ++ " " ++
        "AND tool.input_schema_content_id IN " ++ content_domain.publicIdsOf("?8", "?9", "?14") ++ " AND tool.remote_name=?10 AND tool.replay=?11 AND tool.restart_limit=?12 AND tool.wait_ms=?13",
    .Args = struct {
        set: u64,
        ordinal: u64,
        name: []const u8,
        owner: tool_record.Owner,
        server: []const u8,
        description: [32]u8,
        description_bytes: u64,
        input_schema: [32]u8,
        input_schema_bytes: u64,
        remote: []const u8,
        replay: []const u8,
        restart_limit: u64,
        wait_ms: u64,
        slot: u8,
    },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn toolSetDigest(tool_set: *const tool_record.HostToolSet) [32]u8 {
    var digest: tool_record.SetDigest = .init();
    for (tool_set.digests) |*each| digest.add(each);
    return digest.final();
}

pub fn SavingRecordsOf(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        records: []const tool_record.Record,
        pairs: [capacity]content_domain.Pair = undefined,
        descriptions: [capacity]content_domain.Import = undefined,
        schemas: [capacity]content_domain.Import = undefined,
        content_ids: [capacity][2]u64 = undefined,
        existing: [capacity]lookup_record.Result = undefined,

        pub fn lookup(saving: *Self, a: anytype) void {
            std.debug.assert(saving.records.len <= capacity);
            for (saving.records, 0..) |*each, index| {
                saving.descriptions[index] = .ofBytes(each.description, false);
                saving.schemas[index] = .ofBytes(each.input_schema, false);
                content_domain.lookupPair(a, &saving.descriptions[index], &saving.schemas[index], &saving.pairs[index]);
            }
        }

        pub fn importTexts(saving: *Self, a: anytype) !enum { more, lookup, done } {
            for (saving.records, 0..) |*each, index| {
                const description = &saving.descriptions[index];
                const schema = &saving.schemas[index];
                if (description.found == null) content_domain.foundPair(&saving.pairs[index], description, schema);
                const ids = &saving.content_ids[index];
                ids[0] = try content_domain.ContentCopy.saveBytes(a, description, each.description) orelse return .more;
                ids[1] = try content_domain.ContentCopy.saveBytes(a, schema, each.input_schema) orelse return .more;
            }
            var known = false;
            for (saving.records, 0..) |*each, index| {
                const pair = saving.pairs[index];
                saving.existing[index] = null;
                if (pair.first != null and pair.second != null) {
                    const ids = &saving.content_ids[index];
                    known = true;
                    const policy = storedPolicy(each);
                    a.read(lookup_record, .{ .name = each.name, .remote = each.storedRemoteName(), .owner = each.owner, .server = each.server, .replay = policy.replay, .restart_limit = policy.restart_limit, .wait_ms = policy.wait_ms, .description = ids[0], .input_schema = ids[1] }, &saving.existing[index]);
                }
            }
            return if (known) .lookup else .done;
        }

        pub fn insert(saving: *Self, a: anytype) !void {
            for (saving.records, 0..) |*each, index| if (saving.existing[index] == null) {
                const ids = saving.content_ids[index];
                const id = try a.identity(.tool_record_id);
                const policy = storedPolicy(each);
                a.write(insert_record, .{ .id = id, .name = each.name, .remote = each.storedRemoteName(), .owner = each.owner, .server = each.server, .replay = policy.replay, .restart_limit = policy.restart_limit, .wait_ms = policy.wait_ms, .description = ids[0], .input_schema = ids[1] });
            };
        }
    };
}

pub const AppSaving = SavingRecordsOf(app_tools.max_records);

pub const SaveHostToolSet = struct {
    const records_per_transaction = 2;

    pub const client_operation = .import_tools;
    pub fn fromClient(t: *const SaveHostToolSet) bool {
        return !t.input.point;
    }
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .set = .{.branch}, .texts = .{.paged}, .records = .{.branch}, .claim = .{.branch}, .members = .{.paged} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const SaveHostToolSet) transition.Owner {
        return .host;
    }
    pub const begin: ?rounds.At = .set;
    pub const Input = struct {
        offered: *const tool_record.HostToolSet,
        digest: *const [32]u8,
        start: ?usize = null,
        point: bool = true,
    };
    pub const Result = union(enum) { more: usize, saved: u64 };
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    set: lookup_tool_set.Result = null,
    winner: winning_set.Result = undefined,
    saving: SavingRecordsOf(records_per_transaction) = undefined,
    next_member: usize = 0,
    result: Result = undefined,

    pub fn step(t: *SaveHostToolSet, r: *transition.Round(SaveHostToolSet), ran: ?rounds.At) !transition.Next(SaveHostToolSet) {
        const offered = t.input.offered;
        const at = ran orelse {
            if (t.input.start) |start| if (start < offered.records.len) {
                const end = @min(offered.records.len, start + records_per_transaction);
                t.saving = .{ .records = offered.records[start..end] };
                t.result = .{ .more = end };
                t.saving.lookup(r);
                return .{ .round = .texts };
            };
            lookupHostToolSet(r, t.input.digest, &t.set);
            return .{ .round = .set };
        };
        switch (at) {
            .set => {
                const row = t.set orelse {
                    if (t.input.start == null) return .{ .done = .{ .more = 0 } };
                    const proposed = try r.identity(.tool_set_id);
                    t.result = .{ .saved = proposed };
                    r.write(keep_set, .{ .id = proposed, .digest = t.input.digest.*, .count = offered.records.len, .detail = null });
                    r.read(winning_set, .{ .digest = t.input.digest.* }, &t.winner);
                    return .{ .round = .claim };
                };
                t.result = .{ .saved = row.tool_set_id.get() };
                if (row.current or !t.input.point) return .{ .done = t.result };
                pointHostToolSet(r, t.result.saved);
                return .commit;
            },
            .texts => switch (try t.saving.importTexts(r)) {
                .more => return .{ .round = .texts },
                .lookup => return .{ .round = .records },
                .done => {},
            },
            .records => {},
            .claim => {
                const winner = t.winner.tool_set_id.get();
                if (winner == t.result.saved) return t.members(r);
                t.result = .{ .saved = winner };
                if (t.input.point) pointHostToolSet(r, winner);
                return .commit;
            },
            .members => return t.members(r),
        }
        try t.saving.insert(r);
        return .commit;
    }

    fn members(t: *SaveHostToolSet, r: *transition.Round(SaveHostToolSet)) transition.Next(SaveHostToolSet) {
        const offered = t.input.offered;
        const set_id = t.result.saved;
        const per_pass = @import("../pass_plan.zig").capacity(.write) - 4;
        const end = @min(offered.records.len, t.next_member + per_pass);
        insertRecordRange(r, offered.records[t.next_member..end], set_id, t.next_member);
        t.next_member = end;
        if (end < offered.records.len) return .{ .round = .members };
        r.write(write_detail, .{ .id = set_id });
        if (t.input.point) pointHostToolSet(r, set_id);
        return .commit;
    }

    pub fn committed(t: *const SaveHostToolSet) Result {
        return t.result;
    }
};

const lookup_tool_set = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool_set_id,EXISTS(SELECT 1 FROM store host WHERE host.host_tool_set_id=tool_set.tool_set_id) AS current FROM tool_set WHERE digest=?1",
    .Args = struct { digest: [32]u8 },
    .Row = struct { tool_set_id: rsql.Positive, current: bool },
    .cardinality = .optional,
});

const update_host_tool_set = rsql.Write(.{
    .sql = "UPDATE store SET host_tool_set_id=?1 WHERE slot=1",
    .Args = struct { set: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn lookupHostToolSet(a: anytype, digest: *const [32]u8, set: *lookup_tool_set.Result) void {
    a.read(lookup_tool_set, .{ .digest = digest.* }, set);
}

pub fn pointHostToolSet(a: anytype, set_id: u64) void {
    a.write(update_host_tool_set, .{ .set = set_id });
}

const ToolSetHead = struct { tool_set_id: rsql.Positive, member_count: u64, actual_count: u64 };
const tool_set_head = "SELECT tool_set.tool_set_id,tool_set.member_count," ++ @import("../catalog.zig").saved_member_count ++ " AS actual_count ";

const saved_tool_set = rsql.Read(.{
    .sql = tool_set_head ++ "FROM store host JOIN tool_set ON tool_set.tool_set_id=host.host_tool_set_id WHERE host.slot=1",
    .Args = struct {},
    .Row = ToolSetHead,
    .cardinality = .optional,
});

pub const SavedHostToolSet = saved_tool_set.Result;

pub const tool_set_by_digest = rsql.Read(.{
    .sql = tool_set_head ++ "FROM tool_set WHERE digest=?1",
    .Args = struct { digest: [32]u8 },
    .Row = ToolSetHead,
    .cardinality = .optional,
});

pub const ToolSetKey = union(enum) { host, digest: [32]u8 };

pub fn savedToolSetOf(a: anytype, key: ToolSetKey) !SavedHostToolSet {
    var set: SavedHostToolSet = null;
    switch (key) {
        .host => a.read(saved_tool_set, .{}, &set),
        .digest => |digest| a.read(tool_set_by_digest, .{ .digest = digest }, &set),
    }
    try a.run();
    return checkedHead(set);
}

pub fn checkedHead(set: SavedHostToolSet) !SavedHostToolSet {
    if (set) |head| if (head.member_count != head.actual_count) return error.CorruptStore;
    return set;
}

pub fn hostToolRecordsOf(a: anytype, set: u64, ordinal: usize, rows: []host_tool_records.Row) !usize {
    var batch: RecordBatch = .{ .rows = rows };
    batch.queue(a, set, ordinal);
    try a.run();
    return batch.count;
}

pub const RecordBatch = struct {
    rows: []host_tool_records.Row,
    count: usize = 0,

    pub fn queue(batch: *RecordBatch, a: anytype, set: u64, ordinal: usize) void {
        batch.count = 0;
        a.readEach(host_tool_records, .{ .set = set, .ordinal = ordinal }, @min(batch.rows.len, host_tool_record_batch), batch);
    }

    pub fn visit(batch: *RecordBatch, row: *const host_tool_records.Row) bool {
        batch.rows[batch.count] = row.*;
        batch.count += 1;
        return true;
    }
};

pub const host_tool_records = rsql.Read(.{
    .sql = "SELECT member.ordinal,tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms," ++
        content_domain.Field.textColumns("description", "tool.description_content_id") ++ "," ++ content_domain.Field.textColumns("input_schema", "tool.input_schema_content_id") ++ " " ++
        "FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        content_domain.Field.join("description", "tool.description_content_id") ++ content_domain.Field.join("input_schema", "tool.input_schema_content_id") ++
        std.fmt.comptimePrint("WHERE member.tool_set_id=?1 AND member.ordinal>=?2 ORDER BY member.ordinal LIMIT {d}", .{host_tool_record_batch}),
    .Args = struct { set: u64, ordinal: u64 },
    .Row = struct {
        ordinal: u64,
        name: Bounded(tool_record.max_name_bytes),
        remote_name: Bounded(tool_record.max_remote_bytes),
        owner: tool_record.Owner,
        server: Bounded(tool_record.max_server_bytes),
        replay: Bounded(6),
        restart_limit: u64,
        wait_ms: u64,
        description_ref: rsql.Positive,
        description_length: ?u64,
        description_digest: ?[32]u8,
        description_private: ?bool,
        input_schema_ref: rsql.Positive,
        input_schema_length: ?u64,
        input_schema_digest: ?[32]u8,
        input_schema_private: ?bool,
    },
    .cardinality = .each,
});

pub const host_tool_record_batch = 16;

const tool_prefix_bytes = 4096;
const prefix_ids = content_domain.IdBatch(host_tool_record_batch * 2);
const tool_prefixes = rsql.Read(.{
    .sql = "SELECT c.content_id,CASE WHEN c.private=0 AND c.form=0 THEN coalesce(" ++ content_domain.Field.head("c", tool_prefix_bytes) ++ ",X'') END AS prefix" ++ prefix_ids.from,
    .Args = prefix_ids.Args,
    .Row = struct { content_id: rsql.Positive, prefix: ?rsql.Blob(tool_prefix_bytes) },
    .cardinality = .each,
});

pub const ToolPrefixes = struct {
    args: tool_prefixes.Args = undefined,
    rows: [host_tool_record_batch * 2]tool_prefixes.Row,
    decoded: tool_prefixes.Row,
    count: usize,

    pub fn read(self: *ToolPrefixes, a: anytype, records: []const host_tool_records.Row) !void {
        self.queue(a, records);
        try a.run();
    }

    pub fn queue(self: *ToolPrefixes, a: anytype, records: []const host_tool_records.Row) void {
        std.debug.assert(records.len > 0 and records.len <= host_tool_record_batch);
        inline for (@typeInfo(tool_prefixes.Args).@"struct".field_names, 0..) |name, index| {
            const record = &records[@min(index / 2, records.len - 1)];
            @field(self.args, name) = if (index % 2 == 0) record.description_ref.get() else record.input_schema_ref.get();
        }
        self.count = 0;
        a.readEachFrom(tool_prefixes, &self.args, self.rows.len, self);
    }

    pub fn visit(self: *ToolPrefixes, row: *const tool_prefixes.Row) bool {
        self.rows[self.count] = row.*;
        self.count += 1;
        return true;
    }

    pub fn get(self: *const ToolPrefixes, id: u64, length: usize) error{CorruptStore}![]const u8 {
        for (self.rows[0..self.count]) |*row| {
            if (row.content_id.get() != id) continue;
            const prefix = if (row.prefix) |*value| value.slice() else return error.CorruptStore;
            if (prefix.len != @min(length, tool_prefix_bytes)) return error.CorruptStore;
            return prefix;
        }
        return error.CorruptStore;
    }
};

fn insertHostToolSet(a: anytype, tool_set: *const tool_record.HostToolSet, digest: *const [32]u8, set_id: u64, detail: ?[]const u8, start: usize, end: usize) void {
    if (start == 0) a.write(insert_set, .{ .id = set_id, .digest = digest.*, .count = tool_set.records.len, .detail = detail });
    insertRecordRange(a, tool_set.records[start..end], set_id, start);
}

fn insertRecordRange(a: anytype, records: []const tool_record.Record, set_id: u64, start: usize) void {
    for (records, start..) |*each, ordinal| insertRecordMember(a, set_id, ordinal, each);
}

fn insertRecordMember(a: anytype, set_id: u64, ordinal: u64, each: *const tool_record.Record) void {
    const policy = storedPolicy(each);
    a.writeCount(insert_tool_set_member, .{
        .set = set_id,
        .ordinal = ordinal,
        .name = each.name,
        .owner = each.owner,
        .server = each.server,
        .description = content_string.digest(each.description),
        .description_bytes = each.description.len,
        .input_schema = content_string.digest(each.input_schema),
        .input_schema_bytes = each.input_schema.len,
        .remote = each.storedRemoteName(),
        .replay = policy.replay,
        .restart_limit = policy.restart_limit,
        .wait_ms = policy.wait_ms,
        .slot = a.contentSlot(),
    }, 1);
}

const Proposal = struct {
    id: u64,
    winner: winning_set.Result = undefined,

    fn queue(slot: *?Proposal, batch: *Batch, row: insert_set.Args) void {
        slot.* = .{ .id = row.id };
        batch.rows[batch.count] = .{ .row = row, .winner = &slot.*.?.winner };
        batch.count += 1;
    }
};

const Batch = struct {
    rows: [3]Claim = undefined,
    count: usize = 0,
};

pub fn claimConfiguration(a: anytype, apps: *AppSet, tools: ?*Selection, loaded: ?*Selection, arena: std.mem.Allocator) !bool {
    if (a.contentCopies() <= 1) return false;
    var batch: Batch = .{};
    if (apps.phase == .saving) Proposal.queue(&apps.phase.saving, &batch, try appRow(a, apps, arena));
    for ([_]?*Selection{ tools, loaded }) |candidate| {
        const selection = candidate orelse continue;
        if (selection.set == null) Proposal.queue(&selection.proposal, &batch, try selection.row(a));
    }
    if (batch.count == 0) return false;
    Claim.queueAll(a, batch.rows[0..batch.count]);
    return true;
}

pub const AppSet = struct {
    declaration: ?app_tools.Declaration = null,
    phase: union(enum) { idle, required, declaring, looking, saving: ?Proposal, done } = .idle,
    digest: [32]u8 = undefined,
    set: lookup_tool_set.Result = null,
    saving: AppSaving = undefined,
    set_id: ?u64 = null,
};

fn appRow(a: anytype, apps: *AppSet, detail_arena: std.mem.Allocator) !insert_set.Args {
    const set_id = try a.identity(.tool_set_id);
    const declared = apps.declaration.?.toolSet();
    var members: [app_tools.max_records]tool_record.DetailMember = undefined;
    if (declared.records.len > members.len) return error.CorruptStore;
    for (declared.records, members[0..declared.records.len]) |*record, *member| member.* = .{ .owner = record.owner, .name = record.name };
    const detail = try detail_arena.create([tool_record.setDetailBytes(app_tools.max_records)]u8);
    return .{ .id = set_id, .digest = apps.digest, .count = declared.records.len, .detail = tool_record.setDetail(detail, members[0..declared.records.len]) };
}

pub fn insertAppToolSet(a: anytype, apps: *AppSet, detail_arena: std.mem.Allocator) !u64 {
    const declared = apps.declaration.?.toolSet();
    if (apps.phase.saving) |proposal| {
        const id = proposal.winner.tool_set_id.get();
        if (proposal.id == id) insertRecordRange(a, declared.records, id, 0);
        return id;
    }
    const row = try appRow(a, apps, detail_arena);
    insertHostToolSet(a, &declared, &apps.digest, row.id, row.detail, 0, declared.records.len);
    return row.id;
}

pub const StoredPolicy = struct { replay: []const u8, restart_limit: u64, wait_ms: u64 };

pub fn storedPolicy(record: *const tool_record.Record) StoredPolicy {
    if (record.owner != .app) return .{ .replay = "", .restart_limit = 0, .wait_ms = 0 };
    const policy = record.app.canonical();
    return .{ .replay = @tagName(policy.replay), .restart_limit = policy.restart_limit, .wait_ms = policy.wait_ms };
}

pub fn storedAppPolicy(owner: tool_record.Owner, replay: []const u8, restart_limit: u64, wait_ms: u64) error{CorruptStore}!?tool_record.AppPolicy {
    if (owner != .app) return null;
    const policy: tool_record.AppPolicy = .{
        .replay = std.meta.stringToEnum(tool_record.Replay, replay) orelse return error.CorruptStore,
        .restart_limit = std.math.cast(u8, restart_limit) orelse return error.CorruptStore,
        .wait_ms = std.math.cast(u32, wait_ms) orelse return error.CorruptStore,
    };
    if (!policy.valid()) return error.CorruptStore;
    return policy;
}

pub const SelectionDetail = Bounded(tool_record.namesDetailBytes(tool_name.max_names_bytes, tool_name.max_tools));

pub const Selection = struct {
    names: *const command_input.ToolsField,
    digest: [32]u8,
    detail: []const u8,
    set: lookup_set.Result = null,
    proposal: ?Proposal = null,

    fn row(selection: *const Selection, a: anytype) !insert_set.Args {
        return .{ .id = try a.identity(.tool_set_id), .digest = selection.digest, .count = selection.names.count, .detail = selection.detail };
    }

    pub fn reuse(selection: *Selection, apps: *const AppSet) void {
        if (!std.mem.eql(u8, &selection.digest, &apps.digest)) return;
        const saved: lookup_set.Row = .{ .tool_set_id = .of(apps.set_id.?) };
        selection.set = saved;
    }

    pub fn of(tool_set: *const tool_record.HostToolSet, names: *const command_input.ToolsField, detail: *SelectionDetail) ?Selection {
        var digest: tool_record.SetDigest = .init();
        var owners: [tool_name.max_tools]tool_record.Owner = undefined;
        var count: usize = 0;
        var each = names.iterator();
        while (each.next()) |name| : (count += 1) {
            if (count == owners.len) return null;
            owners[count] = switch (tool_set.resolve(name)) {
                .found => |index| found: {
                    digest.add(&tool_set.digests[index]);
                    break :found tool_set.records[index].owner;
                },
                .app => |index| app: {
                    digest.add(&tool_set.app_digests[index]);
                    break :app tool_set.apps[index].owner;
                },
                .matched => |hit| matched: {
                    digest.add(&hit.digest);
                    break :matched hit.owner;
                },
                .unknown_tool, .mcp_server_unavailable => return null,
            };
        }
        return .init(names, digest.final(), owners[0..count], detail);
    }

    pub fn init(names: *const command_input.ToolsField, digest: [32]u8, owners: []const tool_record.Owner, detail: *SelectionDetail) Selection {
        var members: [tool_name.max_tools]tool_record.DetailMember = undefined;
        var each = names.iterator();
        for (owners, members[0..owners.len]) |owner, *member| member.* = .{ .owner = owner, .name = each.next().? };
        detail.len = tool_record.setDetail(&detail.bytes, members[0..owners.len]).len;
        return .{ .names = names, .digest = digest, .detail = detail.slice() };
    }
};

pub fn modeSql(comptime session: []const u8) []const u8 {
    return "(CASE WHEN " ++ session ++ ".follow_defaults=1 THEN CASE WHEN " ++ session ++ ".app_lane=" ++ session ++ ".session_ref THEN 1 ELSE 2 END ELSE 0 END)";
}

fn productNames(comptime profile: *const command_input.ToolsField) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var names: []const u8 = "";
        var each = profile.iterator();
        while (each.next()) |name| names = names ++ (if (names.len == 0) "" else ",") ++ "'" ++ name ++ "'";
        return if (names.len == 0) "(NULL)" else "(" ++ names ++ ")";
    }
}

fn absentSql(comptime record: []const u8, comptime saved: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM tool_set_member sm JOIN tool_record st ON st.tool_record_id=sm.tool_record_id WHERE sm.tool_set_id=" ++ saved ++ " AND st.name=" ++ record ++ ".name)";
}

const retained_defaults = blk: {
    @setEvalBranchQuota(20_000);
    var names = defaults.all_default_tools.*;
    for (std.enums.values(@import("../../provider_name.zig").Codec)) |tag| {
        if (tool_record.requiredRead(tag)) |record| {
            if (!names.contains(record.name)) names.insert(record.name) catch unreachable;
        }
    }
    break :blk names;
};

fn sameIdentitySql(comptime current: []const u8, comptime saved: []const u8) []const u8 {
    return current ++ ".owner=" ++ saved ++ ".owner AND " ++ current ++ ".name=" ++ saved ++ ".name AND " ++
        current ++ ".server=" ++ saved ++ ".server AND " ++ current ++ ".remote_name=" ++ saved ++ ".remote_name";
}

pub fn installedRecordSql(comptime record: []const u8, comptime host: []const u8) []const u8 {
    return "(SELECT im.tool_record_id FROM tool_set_member im JOIN tool_record it ON it.tool_record_id=im.tool_record_id WHERE im.tool_set_id=" ++ host ++
        " AND " ++ sameIdentitySql("it", record) ++ ")";
}

fn uninstalledSql(comptime record: []const u8, comptime host: []const u8) []const u8 {
    return "(" ++ record ++ ".owner IN ('rui','provider') AND " ++ installedRecordSql(record, host) ++ " IS NULL)";
}

pub fn effectiveSql(comptime record: []const u8, comptime saved: []const u8, comptime host: []const u8, comptime mode: []const u8) []const u8 {
    return "((member.tool_set_id=" ++ saved ++ " AND (" ++ mode ++ "=0 OR " ++ record ++ ".owner NOT IN ('rui','provider') OR " ++ record ++ ".name IN " ++ productNames(&retained_defaults) ++ ")) OR " ++
        "(member.tool_set_id=" ++ host ++ " AND " ++ mode ++ "=1 AND " ++ record ++ ".owner IN ('rui','provider') AND " ++ record ++ ".name IN " ++ productNames(defaults.unconditional_tools) ++ " AND " ++ absentSql(record, saved) ++ "))";
}

pub fn discoveredSql(comptime record: []const u8, comptime host: []const u8) []const u8 {
    return "(member.tool_set_id=" ++ host ++ " AND " ++ record ++ ".owner='mcp' AND " ++ absentSql(record, "?1") ++ ")";
}

const selection_records = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms,description.digest AS description,input_schema.digest AS input_schema " ++
        "FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
        content_domain.Field.join("description", "tool.description_content_id") ++ content_domain.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE member.tool_set_id IN (?1,?2) AND (member.tool_set_id=?1 OR " ++ discoveredSql("tool", "?2") ++
        " OR (?3=1 AND tool.owner IN ('rui','provider') AND " ++ absentSql("tool", "?1") ++ ")) ORDER BY member.tool_set_id,member.ordinal",
    .Args = struct { set: u64, host: u64, defaults: bool = false },
    .Row = struct {
        name: Bounded(tool_record.max_name_bytes),
        remote_name: Bounded(tool_record.max_remote_bytes),
        owner: tool_record.Owner,
        server: Bounded(tool_record.max_server_bytes),
        replay: Bounded(6),
        restart_limit: u64,
        wait_ms: u64,
        description: ?[32]u8,
        input_schema: ?[32]u8,
    },
    .cardinality = .each,
});

pub const RequestedHost = struct {
    id: u64,
    view: tool_record.HostToolSet,
    matches: tool_record.RequestedNames = undefined,
    expected: usize,
    seen: usize = 0,
    checking: bool = false,
    previous: Bounded(tool_name.max_bytes) = .{},
    declaration: []const tool_record.Record = &.{},
    invalid: bool = false,
    clash: bool = false,

    pub fn prepare(self: *RequestedHost, a: anytype, host: *const store_core.HostTools, requested: *const command_input.ToolsField) void {
        self.* = .{
            .id = host.set_id,
            .expected = host.member_count,
            .view = .{ .records = host.records[0..host.bundled], .digests = host.digests[0..host.bundled], .unavailable = &host.unavailable },
        };
        if (requested.state != .value or !self.dynamic()) return;
        var it = requested.iterator();
        while (it.next()) |name| {
            if (self.view.find(name) != null) continue;
            self.borrow(requested);
            self.scan(a);
            break;
        }
    }

    fn dynamic(self: *const RequestedHost) bool {
        return self.id != 0 and self.expected > self.view.records.len;
    }

    pub fn borrow(self: *RequestedHost, names: *const command_input.ToolsField) void {
        if (!self.dynamic()) return;
        self.matches.init(names.names.slice());
        self.view.requested = &self.matches;
    }

    pub fn appendSaved(self: *RequestedHost, names: *const command_input.ToolsField, row: anytype) !void {
        if (self.view.requested == null) return;
        self.matches.extend(names.names.slice());
        if (row.available) try self.add(row);
    }

    pub fn checked(self: *const RequestedHost) error{CorruptStore}!*const tool_record.HostToolSet {
        if (self.invalid or (self.checking and self.seen != self.expected)) return error.CorruptStore;
        return &self.view;
    }

    pub fn savedSelection(self: *RequestedHost, names: *const command_input.ToolsField) SavedSelection {
        self.view.requested = null;
        return .of(names, &self.matches.digests);
    }

    pub fn checkDeclaration(self: *RequestedHost, a: anytype, records: []const tool_record.Record) bool {
        if (!self.dynamic()) return false;
        for (records) |record| {
            if (self.view.requested) |names| if (names.covers(record.name)) continue;
            self.declaration = records;
            self.scan(a);
            return true;
        }
        return false;
    }

    fn scan(self: *RequestedHost, a: anytype) void {
        self.checking = true;
        self.previous = .{};
        self.seen = 0;
        a.readEach(selection_records, .{ .set = self.id, .host = 0 }, self.expected + 1, self);
    }

    pub fn visit(self: *RequestedHost, row: *const selection_records.Row) bool {
        self.accept(row) catch {
            self.invalid = true;
            return false;
        };
        return true;
    }

    fn accept(self: *RequestedHost, row: *const selection_records.Row) !void {
        if (self.seen >= self.expected or std.mem.order(u8, self.previous.slice(), row.name.slice()) != .lt) return error.CorruptStore;
        self.previous = row.name;
        self.seen += 1;
        if (self.declaration.len != 0) {
            for (self.declaration) |record| if (row.name.eql(record.name)) {
                self.clash = true;
                break;
            };
        }
        try self.add(row);
    }

    pub fn add(self: *RequestedHost, row: anytype) !void {
        const name = row.name.slice();
        const policy = try storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.wait_ms);
        const record: tool_record.Record = .{ .name = name, .remote_name = row.remote_name.slice(), .server = row.server.slice(), .owner = row.owner, .app = policy orelse .{} };
        if (!record.validMetadata() or row.owner == .imported) return error.CorruptStore;
        if (self.declaration.len != 0 or self.view.requested == null or !self.matches.covers(name)) return;
        const identity: tool_record.RecordIdentity = .{ .name = name, .remote_name = record.remote_name, .owner = row.owner, .server = record.server, .description = tool_record.storedDigest(row.owner, .description, row.description), .input_schema = tool_record.storedDigest(row.owner, .input_schema, row.input_schema), .app = policy };
        try self.matches.save(name, row.owner, identity.digest());
    }
};

pub const SavedSelection = struct {
    names: *const command_input.ToolsField,
    digest: tool_record.SetDigest = .init(),
    owner_bits: [owner_tag_bits]Positions = @splat(.empty),
    matched: Positions = .empty,
    digests: *Digests,
    invalid: bool = false,

    pub const Digests = [tool_name.max_tools][32]u8;

    pub fn of(names: *const command_input.ToolsField, digests: *Digests) SavedSelection {
        return .{ .names = names, .digests = digests };
    }

    pub fn queue(self: *SavedSelection, a: anytype, source_set: u64) void {
        self.queueWithMcp(a, source_set, 0);
    }

    pub fn queueWithDefaults(self: *SavedSelection, a: anytype, source_set: u64, host: u64) void {
        a.readEach(selection_records, .{ .set = source_set, .host = host, .defaults = true }, std.math.maxInt(u64), self);
    }

    pub fn queueWithMcp(self: *SavedSelection, a: anytype, source_set: u64, host: u64) void {
        a.readEach(selection_records, .{ .set = source_set, .host = host }, if (host == 0) tool_name.max_tools + 1 else std.math.maxInt(u64), self);
    }

    const owner_tag_bits = @bitSizeOf(@typeInfo(tool_record.Owner).@"enum".tag_type);
    const Positions = std.bit_set.IntegerBitSet(tool_name.max_tools);

    pub fn selection(self: *SavedSelection, detail: *SelectionDetail) !Selection {
        if (self.invalid or self.matched.count() != self.names.count) return error.CorruptStore;
        var owners: [tool_name.max_tools]tool_record.Owner = undefined;
        for (owners[0..self.names.count], 0..) |*owner, position| {
            self.digest.add(&self.digests[position]);
            var tag: @typeInfo(tool_record.Owner).@"enum".tag_type = 0;
            for (self.owner_bits, 0..) |bits, bit| tag |= @as(@TypeOf(tag), @intFromBool(bits.isSet(position))) << @intCast(bit);
            owner.* = std.enums.fromInt(tool_record.Owner, tag) orelse return error.CorruptStore;
        }
        return .init(self.names, self.digest.final(), owners[0..self.names.count], detail);
    }

    pub fn visit(self: *SavedSelection, row: *const selection_records.Row) bool {
        var names = self.names.iterator();
        var position: usize = 0;
        while (names.next()) |name| : (position += 1) if (std.mem.eql(u8, name, row.name.slice())) {
            if (position == tool_name.max_tools) {
                self.invalid = true;
                return false;
            }
            if (self.matched.isSet(position)) self.invalid = true;
            self.matched.set(position);
            for (&self.owner_bits, 0..) |*bits, bit| bits.setValue(position, (@backingInt(row.owner) >> @intCast(bit)) & 1 == 1);
            const app = storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.wait_ms) catch {
                self.invalid = true;
                return false;
            };
            const identity: tool_record.RecordIdentity = .{
                .name = row.name.slice(),
                .remote_name = row.remote_name.slice(),
                .owner = row.owner,
                .server = row.server.slice(),
                .description = tool_record.storedDigest(row.owner, .description, row.description),
                .input_schema = tool_record.storedDigest(row.owner, .input_schema, row.input_schema),
                .app = app,
            };
            self.digests[position] = identity.digest();
            break;
        };
        return true;
    }
};

pub fn lookupSelection(a: anytype, selection: *Selection) void {
    a.read(lookup_set, .{ .digest = selection.digest }, &selection.set);
}

pub fn finishSelection(a: anytype, selection: *const Selection, source_set: u64, app_set: u64, required: ?*const tool_record.Record) !u64 {
    if (selection.set) |row| return row.tool_set_id.get();
    const set_id = if (selection.proposal) |proposal| id: {
        const winner = proposal.winner.tool_set_id.get();
        if (winner != proposal.id) return winner;
        break :id winner;
    } else id: {
        const row = try selection.row(a);
        a.write(insert_set, row);
        break :id row.id;
    };
    var names = selection.names.iterator();
    var ordinal: u64 = 0;
    while (names.next()) |name| : (ordinal += 1) {
        if (required) |record| if (std.mem.eql(u8, name, record.name)) {
            insertRecordMember(a, set_id, ordinal, record);
            continue;
        };
        a.writeCount(insert_selected_member, .{ .set = set_id, .ordinal = ordinal, .source = source_set, .name = name, .app = app_set }, 1);
    }
    return set_id;
}

pub const AppOffer = struct {
    lane: @import("../../change_ring.zig").Id,
    set_id: ?u64,
};

const AppMember = struct {
    set_id: u64,
    shadowed: bool,
    name: Bounded(tool_record.max_name_bytes),
    remote_name: Bounded(tool_record.max_remote_bytes),
    owner: tool_record.Owner,
    server: Bounded(tool_record.max_server_bytes),
    replay: Bounded(6),
    restart_limit: u64,
    wait_ms: u64,
    description: ?[32]u8,
    input_schema: ?[32]u8,
};

fn appMembers(comptime frozen: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT member.tool_set_id AS set_id,EXISTS(SELECT 1 FROM tool_set_member sm JOIN tool_record st ON st.tool_record_id=sm.tool_record_id WHERE sm.tool_set_id=?2 AND st.name=tool.name) AS shadowed,tool.name,tool.remote_name,tool.owner,tool.server,tool.replay,tool.restart_limit,tool.wait_ms," ++
            "description.digest AS description,input_schema.digest AS input_schema " ++
            (if (frozen) "FROM tool_set_member member " else "FROM session lane" ++ rsql.headRevisionSql("lane", "head") ++ "JOIN tool_set_member member ON member.tool_set_id=head.app_tool_set_id ") ++
            "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++
            content_domain.Field.join("description", "tool.description_content_id") ++ content_domain.Field.join("input_schema", "tool.input_schema_content_id") ++
            (if (frozen) "WHERE member.tool_set_id=?1 " else "WHERE lane.session_ref=?1 ") ++ "AND tool.owner='app' ORDER BY tool.name",
        .Args = if (frozen) struct { set: u64, host: u64 } else struct { lane: []const u8, host: u64 },
        .Row = AppMember,
        .cardinality = .each,
    });
}

const lane_app_members = appMembers(false);

pub fn offeredAppNamesTo(view: *const tool_record.HostToolSet, parent_names: []const u8, out: *Bounded(max_app_names_bytes)) void {
    var narrowed = false;
    for (view.apps) |*app| {
        if (!view.hasHost(app.name) and listsName(parent_names, app.name)) narrowed = true;
    }
    var buffer: [max_app_names_bytes]u8 = undefined;
    var length: usize = 0;
    for (view.apps) |*app| {
        if (view.hasHost(app.name)) continue;
        if (narrowed and !listsName(parent_names, app.name)) continue;
        if (length != 0) {
            buffer[length] = ',';
            length += 1;
        }
        @memcpy(buffer[length..][0..app.name.len], app.name);
        length += app.name.len;
    }
    out.* = .{};
    out.set(buffer[0..length]) catch unreachable;
}

pub const LaneApps = struct {
    set: u64 = 0,
    count: usize = 0,
    invalid: bool = false,
    names: [app_tools.max_records]Bounded(tool_record.max_name_bytes) = undefined,
    policies: [app_tools.max_records]tool_record.AppPolicy = undefined,
    digests: [app_tools.max_records][32]u8 = undefined,
    records: [app_tools.max_records]tool_record.Record = undefined,

    pub fn queue(self: *LaneApps, a: anytype, lane: []const u8, host: u64) void {
        a.readEach(lane_app_members, .{ .lane = lane, .host = host }, app_tools.max_records + 1, self);
    }

    pub fn queueOffer(self: *LaneApps, a: anytype, offer: AppOffer, host: u64) void {
        a.readEach(appMembers(true), .{ .set = offer.set_id orelse 0, .host = host }, app_tools.max_records + 1, self);
    }

    pub fn visit(self: *LaneApps, row: *const lane_app_members.Row) bool {
        if (self.count == self.names.len) {
            self.invalid = true;
            return false;
        }
        const app = (storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.wait_ms) catch {
            self.invalid = true;
            return false;
        }) orelse {
            self.invalid = true;
            return false;
        };
        const identity: tool_record.RecordIdentity = .{
            .name = row.name.slice(),
            .remote_name = row.remote_name.slice(),
            .owner = row.owner,
            .server = row.server.slice(),
            .description = tool_record.storedDigest(row.owner, .description, row.description),
            .input_schema = tool_record.storedDigest(row.owner, .input_schema, row.input_schema),
            .app = app,
        };
        self.set = row.set_id;
        if (row.shadowed) return true;
        self.names[self.count] = row.name;
        self.policies[self.count] = app;
        self.digests[self.count] = identity.digest();
        self.count += 1;
        return true;
    }

    pub fn check(self: *const LaneApps) error{CorruptStore}!void {
        if (self.invalid) return error.CorruptStore;
    }

    pub fn view(self: *LaneApps, host: *const tool_record.HostToolSet) tool_record.HostToolSet {
        for (self.records[0..self.count], self.names[0..self.count], self.policies[0..self.count]) |*record, *name, policy| {
            record.* = .{ .name = name.slice(), .owner = .app, .app = policy };
        }
        return .{
            .records = host.records,
            .digests = host.digests,
            .requested = host.requested,
            .unavailable = host.unavailable,
            .apps = self.records[0..self.count],
            .app_digests = self.digests[0..self.count],
        };
    }
};

pub const Member = struct {
    name: Bounded(tool_record.max_name_bytes),
    owner: tool_record.Owner,
    source: u64,
    digest: [32]u8,
};

const keep_set = rsql.Write(.{ .sql = insert_set.text, .Args = insert_set.Args, .expect = .{ .at_most = 1 }, .keep_existing = true });
const winning_set = rsql.Read(.{ .sql = lookup_set.text, .Args = lookup_set.Args, .Row = lookup_set.Row, .cardinality = .one });

const Claim = struct {
    row: insert_set.Args,
    winner: *winning_set.Result,

    fn before(_: void, left: Claim, right: Claim) bool {
        return std.mem.lessThan(u8, &left.row.digest, &right.row.digest);
    }

    fn queueAll(a: anytype, claims: []Claim) void {
        std.mem.sort(Claim, claims, {}, before);
        for (claims) |*claim| {
            a.write(keep_set, claim.row);
            a.read(winning_set, .{ .digest = claim.row.digest }, claim.winner);
        }
    }
};

pub const Interning = struct {
    digest: [32]u8 = undefined,
    detail: Bounded(tool_record.setDetailBytes(tool_name.max_offered_tools)) = .{},
    saved: lookup_set.Result = null,
    proposal: ?Proposal = null,

    pub fn queue(interning: *Interning, a: anytype, members: []const Member) void {
        var digest: tool_record.SetDigest = .init();
        for (members) |*member| digest.add(&member.digest);
        interning.digest = digest.final();
        a.read(lookup_set, .{ .digest = interning.digest }, &interning.saved);
    }

    pub fn save(interning: *Interning, a: anytype, members: []const Member, concurrent: bool) !?u64 {
        const id = if (interning.proposal) |proposal| won: {
            const winner = proposal.winner.tool_set_id.get();
            if (winner != proposal.id) return winner;
            break :won winner;
        } else create: {
            const proposed = try a.identity(.tool_set_id);
            var named: [tool_name.max_offered_tools]tool_record.DetailMember = undefined;
            if (members.len > named.len) return error.CorruptStore;
            for (members, named[0..members.len]) |*member, *each| each.* = .{ .owner = member.owner, .name = member.name.slice() };
            const row: insert_set.Args = .{ .id = proposed, .digest = interning.digest, .count = members.len, .detail = tool_record.setDetail(&interning.detail.bytes, named[0..members.len]) };
            if (concurrent) {
                var batch: Batch = .{};
                Proposal.queue(&interning.proposal, &batch, row);
                Claim.queueAll(a, batch.rows[0..batch.count]);
                return null;
            }
            a.write(insert_set, row);
            break :create proposed;
        };
        var ordinal: u64 = 0;
        for (members) |*member| {
            a.writeCount(insert_selected_member, .{ .set = id, .ordinal = ordinal, .source = member.source, .name = member.name.slice(), .app = 0 }, 1);
            ordinal += 1;
        }
        return id;
    }
};

fn listsName(list: []const u8, name: []const u8) bool {
    var names = std.mem.tokenizeAny(u8, list, ", ");
    while (names.next()) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

const SelectedMemberRecorder = struct {
    const Row = struct { set: u64, ordinal: u64, source: u64, name: []const u8, app: u64 };

    count: usize = 0,
    rows: [4]Row = undefined,
    written_slot: ?u8 = null,

    pub fn contentSlot(_: *const SelectedMemberRecorder) u8 {
        return 3;
    }

    pub fn identity(self: *SelectedMemberRecorder, comptime column: anytype) !u64 {
        _ = self;
        _ = column;
        return 41;
    }

    pub fn write(self: *SelectedMemberRecorder, comptime S: type, args: S.Args) void {
        _ = self;
        _ = args;
    }

    pub fn writeCount(self: *SelectedMemberRecorder, comptime S: type, args: S.Args, rows: u64) void {
        _ = rows;
        if (S == insert_tool_set_member) self.written_slot = args.slot;
        if (S != insert_selected_member) return;
        self.rows[self.count] = .{ .set = args.set, .ordinal = args.ordinal, .source = args.source, .name = args.name, .app = args.app };
        self.count += 1;
    }
};

test "Selection finishSelection writes the required read in the lane's content slot" {
    const required: tool_record.Record = .{ .name = "required_read", .owner = .rui };
    const names = try command_input.ToolsField.of(&.{required.name});
    var detail: SelectionDetail = .{};
    const selection: Selection = .init(&names, @splat(0), &.{.rui}, &detail);
    var recorder: SelectedMemberRecorder = .{};

    _ = try finishSelection(&recorder, &selection, 17, 0, &required);

    try std.testing.expectEqual(@as(?u8, 3), recorder.written_slot);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
}

test "Selection finishSelection writes each selected member with the given source set and app set in name order" {
    var names = try command_input.ToolsField.of(&.{ "ask", "read_transcript" });
    var detail: SelectionDetail = .{};
    const selection: Selection = .init(&names, @splat(0), &.{ .rui, .rui }, &detail);
    var recorder: SelectedMemberRecorder = .{};

    const set_id = try finishSelection(&recorder, &selection, 17, 23, null);

    try std.testing.expectEqual(@as(u64, 41), set_id);
    try std.testing.expectEqual(@as(usize, 2), recorder.count);
    try std.testing.expectEqual(@as(u64, 41), recorder.rows[0].set);
    try std.testing.expectEqual(@as(u64, 0), recorder.rows[0].ordinal);
    try std.testing.expectEqual(@as(u64, 17), recorder.rows[0].source);
    try std.testing.expectEqual(@as(u64, 23), recorder.rows[0].app);
    try std.testing.expectEqualStrings("ask", recorder.rows[0].name);
    try std.testing.expectEqual(@as(u64, 1), recorder.rows[1].ordinal);
    try std.testing.expectEqual(@as(u64, 23), recorder.rows[1].app);
    try std.testing.expectEqualStrings("read_transcript", recorder.rows[1].name);
}

test "Selection finishSelection writes app set zero for a selection that names no app lane" {
    var names = try command_input.ToolsField.of(&.{"ask"});
    var detail: SelectionDetail = .{};
    const selection: Selection = .init(&names, @splat(0), &.{.rui}, &detail);
    var recorder: SelectedMemberRecorder = .{};

    _ = try finishSelection(&recorder, &selection, 17, 0, null);

    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    try std.testing.expectEqual(@as(u64, 17), recorder.rows[0].source);
    try std.testing.expectEqual(@as(u64, 0), recorder.rows[0].app);
}

test "a saved selection built from names is corrupt until the store has read the rows it names" {
    const names = try command_input.ToolsField.of(&.{"ask"});
    var digests: SavedSelection.Digests = undefined;
    var saved = SavedSelection.of(&names, &digests);
    var detail: SelectionDetail = .{};

    try std.testing.expectError(error.CorruptStore, saved.selection(&detail));
}

test "saved selection hashes requested names in canonical order across reversed source and discovered rows" {
    const names = try command_input.ToolsField.of(&.{ "alpha", "beta", "gamma" });
    const records = [_]tool_record.Record{
        .{ .name = "alpha", .owner = .mcp, .server = "host" },
        .{ .name = "beta", .owner = .rui },
        .{ .name = "gamma", .owner = .mcp, .server = "source" },
    };
    var rows: [records.len]selection_records.Row = undefined;
    var expected: tool_record.SetDigest = .init();
    for (&records, &rows) |*record, *row| {
        expected.add(&tool_record.recordDigest(record));
        row.* = .{ .name = try .from(record.name), .remote_name = .{}, .server = try .from(record.server), .owner = record.owner, .replay = .{}, .restart_limit = 0, .wait_ms = 0, .description = content_string.digest(""), .input_schema = content_string.digest("") };
    }
    const digest = expected.final();
    for ([_][3]usize{ .{ 2, 1, 0 }, .{ 1, 2, 0 }, .{ 0, 2, 1 } }) |order| {
        var digests: SavedSelection.Digests = undefined;
        var saved = SavedSelection.of(&names, &digests);
        for (order) |index| try std.testing.expect(saved.visit(&rows[index]));
        var detail: SelectionDetail = .{};
        const selection = try saved.selection(&detail);
        try std.testing.expectEqualSlices(u8, &digest, &selection.digest);
        try std.testing.expectEqualStrings("{\"rui\":[\"beta\"],\"provider\":[],\"mcp\":[\"alpha\",\"gamma\"],\"app\":[],\"imported\":[]}", selection.detail);
        _ = saved.visit(&rows[0]);
        try std.testing.expectError(error.CorruptStore, saved.selection(&detail));
    }
}

test "tool set claims take the same lock order for reversed batches and retain each answer destination" {
    const Recorder = struct {
        order: [3]u8 = undefined,
        destinations: [3]*winning_set.Result = undefined,
        count: usize = 0,

        pub fn write(self: *@This(), comptime S: type, args: S.Args) void {
            self.order[self.count] = args.digest[31];
        }

        pub fn read(self: *@This(), comptime S: type, args: S.Args, destination: *S.Result) void {
            std.debug.assert(args.digest[31] == self.order[self.count]);
            self.destinations[self.count] = destination;
            self.count += 1;
        }
    };
    for ([_][3]u8{ .{ 2, 0, 1 }, .{ 1, 0, 2 } }) |input| {
        var answers: [3]winning_set.Result = undefined;
        var claims: [3]Claim = undefined;
        for (&claims, input) |*claim, key| {
            claim.* = .{ .row = .{ .id = key + 1, .digest = @splat(0), .count = 0, .detail = null }, .winner = &answers[key] };
            claim.row.digest[31] = key;
        }
        var recorder: Recorder = .{};
        Claim.queueAll(&recorder, &claims);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, &recorder.order);
        for (recorder.destinations, &answers) |destination, *answer| try std.testing.expect(destination == answer);
    }
}
