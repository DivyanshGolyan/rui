const compaction_writer = @import("compaction_writer.zig");
const connection = @import("../../connection.zig");
const std = @import("std");
const replay_binding = @import("../../replay_binding.zig");
const replay_recipe = @import("../../replay_recipe.zig");
const provider_name = @import("../../provider_name.zig");
const model_capability = @import("../../model_capability.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const rsql = @import("../rsql.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const rules = @import("../rules/rule.zig");
const content_parts = @import("content_parts.zig");
const content_domain = @import("content.zig");
const store_core = @import("../Store.zig");
const store_access = @import("../access.zig");
const store_schema = @import("../schema.zig");
const replay_wire = @import("replay_wire.zig");

pub const levels = 3;
const bytes_per_token = 4;

pub fn target(window: u64, reservation: u64, level: u8) u64 {
    std.debug.assert(level >= 1 and level <= levels);
    const room = (window -| reservation) *| bytes_per_token;
    return room >> @intCast(2 * (level - 1));
}

pub const Choice = struct { floor: u64, level: u8 };

pub const Room = struct { choice: Choice, previous: u64, first_message: u64 };

pub const Walk = struct {
    targets: [levels]u64,
    floors: [levels]u64 = @splat(0),
    total: u64 = 0,
    units: u64 = 0,
    cursor: u64,
    page_rows: u64 = 0,

    pub fn init(window: u64, reservation: u64, boundary: u64) Walk {
        var targets: [levels]u64 = undefined;
        for (&targets, 1..) |*value, level| value.* = target(window, reservation, @intCast(level));
        return .{ .targets = targets, .cursor = boundary };
    }

    pub fn take(walk: *Walk, begin: u64, size: u64) bool {
        std.debug.assert(begin < walk.cursor);
        const newer = walk.cursor;
        walk.cursor = begin;
        walk.total +|= size;
        walk.units += 1;
        if (walk.units == 1) return true;
        for (walk.targets, &walk.floors) |limit, *floor| {
            if (floor.* == 0 and walk.total > limit) floor.* = newer - 1;
        }
        return walk.floors[0] == 0;
    }

    pub fn done(walk: *const Walk) bool {
        return walk.floors[0] != 0;
    }

    pub fn deeper(walk: *const Walk, from: u8, previous: u64) ?Choice {
        var level = from + 1;
        while (level <= levels) : (level += 1) {
            const floor = walk.floors[level - 1];
            if (floor > previous) return .{ .floor = floor, .level = level };
        }
        return null;
    }

    pub fn visit(walk: *Walk, row: *const units.Row) bool {
        walk.page_rows += 1;
        return walk.take(row.start.get(), row.size);
    }
};

const floor_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT current.session_ref,current.admission_position,current.history_floor,current.history_level,base.history_floor AS base_floor,coalesce(base.admission_position,0) AS frontier," ++
        "coalesce((SELECT min(first.session_position) FROM conversation_entry first @index(conversation_entry_activity_assistant) " ++
        "WHERE first.session_ref=current.session_ref AND first.entry_kind=1),0) AS first_message," ++
        "current.output_reservation,current.context_window," ++ replay_wire.operationBindingSql("r") ++ "," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++ compaction_writer.hostWroteSql("base") ++ " AS base_host FROM model_call current " ++
        "JOIN session_revision r ON r.session_ref=current.session_ref AND r.revision=current.settings_revision " ++
        "LEFT JOIN model_call base ON base.operation_id=(SELECT selected.operation_id " ++
        "FROM model_call selected @index(model_call_compaction_bases) WHERE selected.session_ref=current.session_ref AND selected.purpose=1 " ++
        "AND " ++ store_schema.resolutionIs("selected.resolution_code", .compacted) ++ " AND selected.admission_position<current.admission_position " ++
        "ORDER BY selected.admission_position DESC LIMIT 1) " ++
        "LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision " ++
        "WHERE current.operation_id=?1 AND current.purpose=1",
    .Args = struct { operation: u64 },
    .Row = struct {
        session_ref: Bounded(@import("../../session_id.zig").bytes),
        admission_position: rsql.Positive,
        history_floor: ?rsql.Positive,
        history_level: ?u8,
        base_floor: ?rsql.Positive,
        frontier: u64,
        first_message: u64,
        output_reservation: u64,
        context_window: u64,
        provider: connection.Name,
        codec: provider_name.Codec,
        model: Bounded(model_capability.max_model_bytes),
        base_provider: ?connection.Name,
        base_codec: ?provider_name.Codec,
        base_model: ?Bounded(model_capability.max_model_bytes),
        base_host: bool,
    },
    .cardinality = .one,
});

const page_rows = 16;

pub fn firstMessageSkillSql(comptime e: []const u8, comptime first_message: []const u8) []const u8 {
    return "(" ++ e ++ ".entry_kind=4 AND EXISTS(SELECT 1 FROM conversation_entry owner WHERE owner.source_admission_id=" ++ e ++
        ".source_skill_admission_id AND owner.session_position=" ++ first_message ++ "))";
}

pub const item_bytes_sql = "SELECT coalesce(sum(coalesce(item_extras.byte_length,0) + " ++
    "coalesce(parts.item_part_bytes,0) + " ++
    "coalesce(name.byte_length+call_id.byte_length+arguments.byte_length,0)),0) " ++
    "FROM model_output_item i LEFT JOIN conversation_entry parts ON parts.session_ref=i.session_ref AND parts.source_operation_id=i.operation_id AND parts.source_item_ordinal=i.item_ordinal " ++
    content_domain.Field.join("item_extras", "i.extras_content_id") ++
    content_domain.Field.join("name", "i.name_content_id") ++ content_domain.Field.join("call_id", "i.call_id_content_id") ++
    content_domain.Field.join("arguments", "i.arguments_content_id");

const units = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT e.session_position AS start,input.content_id,input.form,input.digest,input.byte_length,coalesce(input.byte_length,0)+coalesce((SELECT sum(body.byte_length) FROM context_capture skill " ++
        content_domain.Field.join("body", "skill.content_id") ++ "WHERE skill.admission_id=e.source_admission_id),0) AS size FROM model_call current " ++
        "JOIN conversation_entry e @index(conversation_entry_activity_assistant) ON e.session_ref=current.session_ref " ++
        content_domain.Field.join("input", "e.content_id") ++
        "WHERE current.operation_id=?1 AND e.session_position<?2 AND e.session_position>?3 AND e.entry_kind=1 AND e.session_position!=?4 UNION ALL " ++
        "SELECT o.admission_position,NULL,(SELECT max(result.form) FROM action_operation a " ++ content_domain.Field.join("result", rules.render(tool_fulfillment.actionContent("a"))) ++ "WHERE a.parent_operation_id=o.operation_id),NULL,NULL,(" ++ item_bytes_sql ++ " WHERE i.operation_id=o.operation_id)+" ++
        "coalesce((SELECT sum(result.byte_length) FROM action_operation a " ++ content_domain.Field.join("result", rules.render(tool_fulfillment.actionContent("a"))) ++
        "WHERE a.parent_operation_id=o.operation_id),0) FROM model_call current " ++
        "JOIN model_call o @index(model_call_context_history) ON o.session_ref=current.session_ref " ++
        "WHERE current.operation_id=?1 AND o.admission_position<?2 AND o.admission_position>?3 AND o.admission_position>?5 AND " ++
        store_schema.oneOf("o.resolution_code", &store_schema.accepted_resolutions) ++ " AND o.purpose=0 " ++
        std.fmt.comptimePrint("ORDER BY 1 DESC LIMIT {d}", .{page_rows}),
    .Args = struct { operation: u64, below: u64, above: u64, first_message: u64, frontier: u64 },
    .Row = struct { start: rsql.Positive, content_id: ?u64, form: ?u8, digest: ?[32]u8, byte_length: ?u64, size: u64 },
    .cardinality = .each,
    .compound = true,
});

const result_parts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT a.action_id,c.content_id,c.form,c.digest,c.byte_length FROM model_call current " ++
        "JOIN model_call parent ON parent.session_ref=current.session_ref AND parent.admission_position=?2 " ++
        "JOIN action_operation a ON a.parent_operation_id=parent.operation_id " ++
        content_domain.Field.join("c", rules.render(tool_fulfillment.actionContent("a"))) ++
        "WHERE current.operation_id=?1 AND a.action_id>?3 AND c.form<>0 ORDER BY a.action_id LIMIT 16",
    .Args = struct { operation: u64, position: u64, after: u64 },
    .Row = struct { action_id: u64, content_id: u64, form: u8, digest: [32]u8, byte_length: u64 },
    .cardinality = .{ .at_most = 16 },
});

const historical = @import("historical.zig");
const operation_effort = @import("operation_effort.zig");
const selected_request: replay_wire.Side = .{ .provider = "?3", .codec = "?4", .model = "?5" };
const same_base = compaction_writer.replaysSql("base", replay_wire.revisionSide("base_revision"), selected_request);
const selected_floor = replay_recipe.Recipe.floorSql(same_base, "base.history_floor", "?6");
const selected_anchor = replay_recipe.Recipe.anchorSql(same_base, historical.anchor_sql);
const change_in_suffix = "EXISTS(SELECT 1 FROM model_call earlier @index(model_call_admission) " ++
    "JOIN session_revision producer ON producer.session_ref=earlier.session_ref AND producer.revision=earlier.settings_revision " ++
    "WHERE earlier.session_ref=?1 AND earlier.admission_position<?2 " ++
    "AND earlier.admission_position>" ++ selected_floor ++ " AND earlier.admission_position>=" ++ selected_anchor ++ " " ++
    "AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("producer"), selected_request) ++ " " ++
    "AND @same(" ++ operation_effort.effectiveSql("earlier") ++ ",?7)<>?8)";

pub const base_floor_read = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT base.operation_id,coalesce(base.admission_position,0) AS frontier,base.history_floor AS base_floor," ++
        compaction_writer.hostWroteSql("base") ++ " AS base_host," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++
        ",CASE WHEN ?7 IS NOT NULL AND base.operation_id IS NOT NULL THEN " ++ historical.anchor_sql ++ " END AS anchor_position," ++
        "CASE WHEN ?7 IS NOT NULL THEN " ++ operation_effort.effectiveSql("base") ++ " END AS base_effort," ++
        "CASE WHEN ?7 IS NOT NULL AND (?9=1 OR (base.operation_id IS NOT NULL AND NOT " ++ compaction_writer.hostWroteSql("base") ++ " AND " ++ same_base ++ ")) THEN " ++ change_in_suffix ++ " ELSE 0 END AS changed " ++
        "FROM session s LEFT JOIN session_state state ON state.session_ref=s.session_ref " ++
        "LEFT JOIN model_call base ON base.operation_id=CASE WHEN ?7 IS NOT NULL THEN " ++ historical.selectedBaseSql("s.session_ref", "?2") ++ " ELSE " ++ compaction_writer.newestBaseSql("s.session_ref", "?2") ++ " END " ++
        "LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision WHERE s.session_ref=?1",
    .Args = struct { session: []const u8, boundary: u64, provider: ?[]const u8, codec: ?provider_name.Codec, model: ?[]const u8, floor: ?u64, target: ?model_capability.ReasoningEffort, matches: bool, inspect_suffix: bool },
    .Row = struct {
        operation_id: ?rsql.Positive,
        frontier: u64,
        base_floor: ?rsql.Positive,
        base_host: bool,
        base_provider: ?connection.Name,
        base_codec: ?provider_name.Codec,
        base_model: ?Bounded(model_capability.max_model_bytes),
        anchor_position: ?rsql.Positive,
        base_effort: ?model_capability.ReasoningEffort,
        changed: bool,
    },
    .cardinality = .one,
});

pub const InheritedFloor = struct {
    found: base_floor_read.Result = undefined,

    pub fn queue(read: *InheritedFloor, a: anytype, session: []const u8, boundary: u64) void {
        a.read(base_floor_read, .{ .session = session, .boundary = boundary, .provider = null, .codec = null, .model = null, .floor = null, .target = null, .matches = false, .inspect_suffix = false }, &read.found);
    }

    pub fn floor(read: *const InheritedFloor, request: replay_binding.Binding) ?u64 {
        const row = &read.found;
        if (row.operation_id == null) return null;
        const producer = replay_wire.bindingOf(replay_wire.wireOf(row.base_provider.?, row.base_codec.?), row.base_model.?.slice());
        if (!replay_recipe.Base.replays(if (row.base_host) .host else .provider, producer, request)) return null;
        return if (row.base_floor) |found| found.get() else null;
    }
};

pub const FloorSearch = struct {
    operation: u64,
    entry: ?*const store_core.Entry = null,
    prepared: ?*const Prepared = null,
    used_prepared: bool = false,
    weight: ?content_parts.Cursor.Weight = null,
    compound: ?units.Row = null,
    read: union { facts: floor_facts.Row, walk: Walk } = undefined,
    from: u8 = levels,
    paged: bool = false,
    base_floor: u64 = 0,
    previous: u64 = 0,
    first_message: u64 = 0,
    frontier: u64 = 0,

    pub fn start(search: *FloorSearch, a: anytype) void {
        search.read = .{ .facts = undefined };
        a.read(floor_facts, .{ .operation = search.operation }, &search.read.facts);
    }

    pub fn visit(search: *FloorSearch, row: *const units.Row) bool {
        search.read.walk.page_rows += 1;
        if ((row.form orelse 0) != 0) {
            search.compound = row.*;
            return false;
        }
        return search.read.walk.take(row.start.get(), row.size);
    }

    pub fn next(search: *FloorSearch, a: anytype) !bool {
        if (!search.paged) {
            const facts = &search.read.facts;
            if (search.prepared) |prepared| {
                if (!prepared.matches(search.operation, facts)) return error.FloorPreparationRequired;
                search.used_prepared = true;
                return false;
            }
            const from: u8 = facts.history_level orelse 0;
            if (from >= levels) return false;
            const request = replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice());
            const compatible = if (facts.base_model) |*model| replay_recipe.Base.replays(if (facts.base_host) .host else .provider, try replay_wire.optionalBinding(facts.base_provider, facts.base_codec, model.slice()), request) else true;
            search.from = from;
            search.base_floor = if (compatible) (if (facts.base_floor) |floor| floor.get() else 0) else 0;
            search.previous = if (facts.history_floor) |floor| floor.get() else search.base_floor;
            search.first_message = facts.first_message;
            search.frontier = if (compatible) facts.frontier else 0;
            const walk: Walk = .init(facts.context_window, facts.output_reservation, facts.admission_position.get());
            search.read = .{ .walk = walk };
        } else if (search.compound) |row| {
            const weight = search.weight orelse return error.FloorPreparationRequired;
            _ = search.read.walk.take(row.start.get(), row.size - row.byte_length.? +| weight.bytes);
            search.compound = null;
            search.weight = null;
        } else if (search.read.walk.page_rows < page_rows) return false;
        const walk = &search.read.walk;
        if (walk.done()) return false;
        walk.page_rows = 0;
        a.readEach(units, .{
            .operation = search.operation,
            .below = walk.cursor,
            .above = search.base_floor,
            .first_message = search.first_message,
            .frontier = search.frontier,
        }, page_rows, search);
        search.paged = true;
        return true;
    }

    pub fn room(search: *const FloorSearch) ?Room {
        if (search.used_prepared) return search.prepared.?.room;
        if (search.from >= levels) return null;
        const choice = search.read.walk.deeper(search.from, search.previous) orelse return null;
        return .{ .choice = choice, .previous = search.previous, .first_message = search.first_message };
    }
};

pub const Prepared = struct {
    operation: u64,
    facts: floor_facts.Row,
    room: ?Room,

    fn matches(self: *const Prepared, operation: u64, facts: *const floor_facts.Row) bool {
        return self.operation == operation and self.facts.session_ref.eql(facts.session_ref.slice()) and
            self.facts.admission_position == facts.admission_position and
            self.facts.history_floor == facts.history_floor and self.facts.history_level == facts.history_level and
            self.facts.base_floor == facts.base_floor and self.facts.frontier == facts.frontier and
            self.facts.first_message == facts.first_message and self.facts.output_reservation == facts.output_reservation and
            self.facts.context_window == facts.context_window and self.facts.provider.eql(facts.provider) and
            self.facts.codec == facts.codec and self.facts.model.eql(facts.model.slice()) and
            optionalModelEqual(self.facts.base_model, facts.base_model);
    }

    fn optionalModelEqual(left: ?Bounded(model_capability.max_model_bytes), right: ?Bounded(model_capability.max_model_bytes)) bool {
        if (left) |value| return if (right) |other| value.eql(other.slice()) else false;
        return right == null;
    }
};

pub const Preparation = struct {
    search: FloorSearch = undefined,
    facts: floor_facts.Row = undefined,
    cursor: ?@import("../../os/pages.zig").Mapped(content_parts.Cursor) = null,
    results: result_parts.Result = undefined,
    result_row: usize = 0,
    result_after: u64 = 0,
    results_loaded: bool = false,
    stage: enum { start, walk, done } = .start,
    ready: bool = false,
    prepared: ?Prepared = null,

    pub fn init(self: *Preparation, operation: u64) void {
        self.* = .{ .search = .{ .operation = operation } };
    }

    pub fn deinit(self: *Preparation) void {
        if (self.cursor) |cursor| cursor.unmap();
        self.cursor = null;
    }

    fn weigh(self: *Preparation, a: anytype, value: content_domain.Value) !?content_parts.Cursor.Weight {
        if (self.cursor == null) {
            const cursor = try @import("../../os/pages.zig").Mapped(content_parts.Cursor).map();
            cursor.value.init(value);
            self.cursor = cursor;
        }
        const cursor = self.cursor.?.value;
        switch (try cursor.step(a)) {
            .raw, .certified => {},
            .rows => try store_access.runAs(a, error.CorruptStore),
            .part, .done => unreachable,
        }
        if (!cursor.certified) return null;
        const weight = cursor.weight;
        self.deinit();
        return weight;
    }

    pub fn step(self: *Preparation, a: anytype) !bool {
        if (self.ready) return true;
        if (self.stage == .start) {
            self.search.start(a);
            try store_access.runAs(a, error.CorruptStore);
            self.facts = self.search.read.facts;
            self.stage = .walk;
            return false;
        }
        if (self.search.compound) |row| {
            if (self.search.weight == null) {
                if (row.content_id == null) {
                    if (!self.results_loaded) {
                        a.read(result_parts, .{ .operation = self.search.operation, .position = row.start.get(), .after = self.result_after }, &self.results);
                        try store_access.runAs(a, error.CorruptStore);
                        self.result_row = 0;
                        self.results_loaded = true;
                        return false;
                    }
                    if (self.result_row < self.results.len) {
                        const result = self.results.items[self.result_row];
                        const value = try content_domain.Value.of(result.content_id, result.form, result.byte_length, result.digest);
                        if (try self.weigh(a, value)) |weight| {
                            self.search.compound.?.size = row.size - result.byte_length +| weight.bytes;
                            self.result_after = result.action_id;
                            self.result_row += 1;
                        }
                        return false;
                    }
                    if (self.results.len == 16) {
                        self.results_loaded = false;
                        return false;
                    }
                    self.results_loaded = false;
                    self.result_after = 0;
                    self.search.compound.?.byte_length = 0;
                    self.search.weight = .{};
                } else {
                    const value = try content_domain.Value.of(row.content_id.?, row.form.?, row.byte_length.?, row.digest.?);
                    if (try self.weigh(a, value)) |weight| self.search.weight = weight;
                    return false;
                }
            }
        }
        if (try self.search.next(a)) {
            try store_access.runAs(a, error.CorruptStore);
            return false;
        }
        self.prepared = .{ .operation = self.search.operation, .facts = self.facts, .room = self.search.room() };
        self.ready = true;
        self.stage = .done;
        return true;
    }
};

const dropped_entries = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT count(*) AS dropped FROM model_call current " ++
        "JOIN conversation_entry e @index(conversation_entry_activity_assistant) ON e.session_ref=current.session_ref " ++
        "WHERE current.operation_id=?1 AND e.session_position>?2 AND e.session_position<=?3 AND e.entry_kind IN (1,3,4) AND e.session_position!=?4 " ++
        "AND NOT " ++ firstMessageSkillSql("e", "?4"),
    .Args = struct { operation: u64, above: u64, floor: u64, first_message: u64 },
    .Row = struct { dropped: u64 },
    .cardinality = .one,
});

pub const DroppedEntries = struct {
    row: dropped_entries.Row = undefined,

    pub fn queue(read: *DroppedEntries, a: anytype, operation: u64, room: Room) void {
        a.read(dropped_entries, .{ .operation = operation, .above = room.previous, .floor = room.choice.floor, .first_message = room.first_message }, &read.row);
    }

    pub fn dropped(read: *const DroppedEntries) u64 {
        return read.row.dropped;
    }
};

test "each level aims at a quarter of the room the one before it did" {
    try std.testing.expectEqual(@as(u64, (128000 - 8000) * 4), target(128000, 8000, 1));
    try std.testing.expectEqual(@as(u64, (128000 - 8000)), target(128000, 8000, 2));
    try std.testing.expectEqual(@as(u64, (128000 - 8000) / 4), target(128000, 8000, 3));
    try std.testing.expectEqual(@as(u64, 0), target(100, 200, 1));
}

test "the walk keeps the newest unit and finds each level's floor below it" {
    var walk: Walk = .init(100, 0, 100);
    try std.testing.expect(walk.take(90, 500));
    try std.testing.expect(!walk.take(80, 0));
    try std.testing.expectEqual([levels]u64{ 89, 89, 89 }, walk.floors);
    var spread: Walk = .init(100, 0, 100);
    for ([_]u64{ 10, 10, 10, 90, 300 }, 0..) |size, index| _ = spread.take(90 - 10 * index, size);
    try std.testing.expect(spread.done());
    try std.testing.expectEqual([levels]u64{ 59, 69, 79 }, spread.floors);
    try std.testing.expectEqual(Choice{ .floor = 59, .level = 1 }, spread.deeper(0, 0).?);
    try std.testing.expectEqual(Choice{ .floor = 69, .level = 2 }, spread.deeper(1, 59).?);
    try std.testing.expectEqual(Choice{ .floor = 79, .level = 3 }, spread.deeper(0, 69).?);
    try std.testing.expectEqual(@as(?Choice, null), spread.deeper(3, 0));
    try std.testing.expectEqual(@as(?Choice, null), spread.deeper(0, 79));
}

test "a catalog window four times the served one recovers within the levels" {
    const catalog: u64 = 1_050_000;
    const reservation: u64 = 8000;
    const served_bytes: u64 = 272_000 * 3;
    const unit: u64 = 2048;
    const count: u64 = 4000;
    var walk: Walk = .init(catalog, reservation, count + 1);
    var begin: u64 = count;
    while (begin > 0 and walk.take(begin, unit)) : (begin -= 1) {}
    const Kept = struct {
        fn bytes(floor: u64) u64 {
            return (count - floor) * unit;
        }
    };
    try std.testing.expect(count * unit > served_bytes);
    var previous: u64 = 0;
    var from: u8 = 0;
    var requests: u64 = 1;
    const recovered = while (walk.deeper(from, previous)) |choice| {
        requests += 1;
        if (Kept.bytes(choice.floor) <= served_bytes) break choice;
        previous = choice.floor;
        from = choice.level;
    } else null;
    try std.testing.expectEqual(@as(u8, 3), recovered.?.level);
    try std.testing.expect(requests <= 1 + levels);
}
