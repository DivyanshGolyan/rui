const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const catalog = @import("../../model_catalog.zig");
const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");

pub const Source = struct {
    etag: ?Bounded(512),
    generation: u64,
    fetched_at: i64,
};

pub const Fact = struct {
    context_window: ?u32,
    efforts: u8,
    openai_listed: bool,
    generation: u64,
    output_limit: ?u32,
};

pub const source = rsql.Read(.{
    .sql = "SELECT catalog_etag AS etag,catalog_generation AS generation,catalog_fetched_at AS fetched_at FROM store WHERE slot=1 AND catalog_generation IS NOT NULL",
    .Args = struct {},
    .Row = Source,
    .cardinality = .optional,
});

pub const fact = rsql.Read(.{
    .sql = "SELECT fact.context_window,fact.efforts,fact.openai_listed,fact.generation,fact.output_limit FROM model_fact fact JOIN store source ON source.catalog_generation=fact.generation WHERE source.slot=1 AND fact.model_id=?1",
    .Args = struct { id: []const u8 },
    .Row = Fact,
    .cardinality = .optional,
});

pub const openai_ids = rsql.Read(.{
    .sql = "SELECT fact.model_id FROM model_fact fact JOIN store source ON source.catalog_generation=fact.generation WHERE source.slot=1 AND fact.openai_listed=1 ORDER BY fact.model_id",
    .Args = struct {},
    .Row = struct { model_id: Bounded(256) },
    .cardinality = .each,
});

fn selectionSql(comptime columns: []const u8, comptime model: ?[]const u8) []const u8 {
    return "SELECT " ++ columns ++ " FROM store source LEFT JOIN model_fact fact " ++
        "ON fact.generation=source.catalog_generation" ++
        (if (model) |id| " AND fact.model_id=" ++ id else "") ++ " WHERE source.slot=1 AND source.catalog_generation IS NOT NULL";
}
const selection_columns = "fact.model_id,fact.context_window,fact.efforts,fact.openai_listed,fact.output_limit";

pub fn contextWindowSql(comptime model: []const u8, comptime shipped: []const u8, comptime unlisted: []const u8) []const u8 {
    return "coalesce((" ++ selectionSql("coalesce(fact.context_window," ++ unlisted ++ ")", model) ++ ")," ++ shipped ++ ")";
}
pub fn outputLimitSql(comptime model: []const u8, comptime shipped: []const u8, comptime unlisted: []const u8) []const u8 {
    return "coalesce((" ++ selectionSql("coalesce(fact.output_limit," ++ unlisted ++ ")", model) ++ ")," ++ shipped ++ ")";
}
const SelectionRow = struct {
    model_id: ?Bounded(256),
    context_window: ?u32,
    efforts: ?u8,
    openai_listed: ?bool,
    output_limit: ?u32,

    fn entry(self: *const SelectionRow, id: []const u8) catalog.Entry {
        return .{
            .id = id,
            .context_window = self.context_window,
            .output_limit = self.output_limit,
            .efforts = .{ .bits = .{ .mask = @intCast(self.efforts.?) } },
            .openai_listed = self.openai_listed.?,
        };
    }
};
const selected = rsql.Read(.{
    .sql = selectionSql(selection_columns, null) ++ " ORDER BY fact.model_id",
    .Args = struct {},
    .Row = SelectionRow,
    .cardinality = .each,
});
const selected_model = rsql.Read(.{
    .loop_debt = true,
    .sql = selectionSql(selection_columns, "?1"),
    .Args = struct { id: []const u8 },
    .Row = SelectionRow,
    .cardinality = .optional,
});

pub const Model = struct {
    row: ?SelectionRow = null,
    entry: [1]catalog.Entry = undefined,

    pub fn read(self: *Model, a: anytype, id: []const u8) void {
        a.read(selected_model, .{ .id = id }, &self.row);
    }

    pub fn facts(self: *Model) []const catalog.Entry {
        const row = if (self.row) |*row| row else return catalog.shipped;
        const id = if (row.model_id) |*id| id.slice() else return &.{};
        self.entry[0] = row.entry(id);
        return &self.entry;
    }
};

const Selection = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(catalog.Entry) = .empty,
    saved: bool = false,
    failed: bool = false,

    pub fn visit(self: *Selection, row: *const SelectionRow) bool {
        self.saved = true;
        const id = if (row.model_id) |*id| id.slice() else return true;
        const owned = self.allocator.dupe(u8, id) catch {
            self.failed = true;
            return false;
        };
        self.entries.append(self.allocator, row.entry(owned)) catch {
            self.allocator.free(owned);
            self.failed = true;
            return false;
        };
        return true;
    }

    fn deinit(self: *Selection) void {
        for (self.entries.items) |entry| self.allocator.free(entry.id);
        self.entries.deinit(self.allocator);
    }
};

pub fn readSelected(a: anytype, arena: std.mem.Allocator) ![]const catalog.Entry {
    var selection: Selection = .{ .allocator = arena };
    errdefer selection.deinit();
    a.readEach(selected, .{}, std.math.maxInt(u64), &selection);
    try a.run();
    if (selection.failed) return error.OutOfMemory;
    if (!selection.saved) return catalog.shipped;
    return selection.entries.toOwnedSlice(arena);
}

const existing = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT model_id FROM model_fact",
    .Args = struct {},
    .Row = struct { model_id: Bounded(256) },
    .cardinality = .each,
});
const FactArgs = struct { id: []const u8, context_window: ?u32, efforts: u8, openai_listed: bool, generation: u64, output_limit: ?u32 };
const insert_fact = rsql.Write(.{
    .sql = "INSERT INTO model_fact(model_id,context_window,efforts,openai_listed,generation,output_limit) VALUES(?1,?2,?3,?4,?5,?6)",
    .Args = FactArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const update_fact = rsql.Write(.{
    .sql = "UPDATE model_fact SET context_window=?2,efforts=?3,openai_listed=?4,generation=?5,output_limit=?6 WHERE model_id=?1",
    .Args = FactArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const SourceArgs = struct { etag: ?[]const u8, generation: u64 };
const update_source = rsql.Write(.{
    .sql = "UPDATE store SET catalog_etag=?1,catalog_generation=?2,catalog_fetched_at=@now WHERE slot=1",
    .Args = SourceArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const save_statements = .{ source, existing, insert_fact, update_fact, update_source };

const Existing = struct {
    ids: std.StringHashMap(bool),

    pub fn visit(self: *Existing, row: *const existing.Row) bool {
        if (self.ids.getPtr(row.model_id.slice())) |found| found.* = true;
        return true;
    }
};

pub const Save = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .entries = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const Save) transition.Owner {
        return .host;
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { entries: []const catalog.Entry, etag: ?[]const u8 };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    known: Existing = .{ .ids = .init(std.heap.page_allocator) },
    previous: ?Source = null,

    pub fn step(t: *Save, r: *transition.Round(Save), ran: ?rounds.At) !transition.Next(Save) {
        if (ran == null) {
            for (t.input.entries) |entry| try t.known.ids.put(entry.id, false);
            r.read(source, .{}, &t.previous);
            r.readEach(existing, .{}, std.math.maxInt(u64), &t.known);
            return .{ .round = .facts };
        }
        const generation = std.math.add(u64, if (t.previous) |p| p.generation else 0, 1) catch return error.CorruptStore;
        const capacity = @import("../pass_plan.zig").capacity(.write);
        const page = if (r.batchesContent()) t.input.entries[0..@min(t.input.entries.len, capacity)] else t.input.entries;
        for (page) |entry| {
            const args: FactArgs = .{
                .id = entry.id,
                .context_window = entry.context_window,
                .efforts = @intCast(entry.efforts.bits.mask),
                .openai_listed = entry.openai_listed,
                .generation = generation,
                .output_limit = entry.output_limit,
            };
            const old = t.known.ids.getPtr(entry.id).?;
            if (old.*) r.write(update_fact, args) else r.write(insert_fact, args);
            old.* = true;
        }
        t.input.entries = t.input.entries[page.len..];
        if (r.batchesContent() and page.len + 2 > capacity) return .{ .round = .entries };
        const args: SourceArgs = .{ .etag = t.input.etag, .generation = generation };
        r.write(update_source, args);
        return .commit;
    }

    pub fn committed(_: *const Save) Result {}

    pub fn deinit(t: *Save) void {
        t.known.ids.deinit();
    }
};
