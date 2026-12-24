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
    scope: ?Bounded(catalog.max_provider_bytes) = null,
    origin: ?Bounded(64) = null,
};

pub const Fact = struct {
    context_window: ?u32,
    efforts: u8,
    generation: u64,
    output_limit: ?u32,
};

pub const source = rsql.Read(.{
    .sql = "SELECT catalog_etag AS etag,catalog_generation AS generation,catalog_fetched_at AS fetched_at,catalog_scope AS scope,catalog_origin AS origin FROM store WHERE slot=1 AND catalog_generation IS NOT NULL",
    .Args = struct {},
    .Row = Source,
    .cardinality = .optional,
});

pub fn coversSql(comptime alias: []const u8, comptime provider: []const u8) []const u8 {
    return "(" ++ alias ++ ".catalog_generation IS NOT NULL AND (" ++ alias ++ ".catalog_scope IS NULL OR @same(" ++ alias ++ ".catalog_scope," ++ provider ++ ")))";
}

const exact_join = " ON fact.provider=?1 AND fact.model_id=?2 AND fact.generation=source.catalog_generation";
pub const fact = rsql.Read(.{
    .sql = "SELECT fact.context_window,fact.efforts,fact.generation,fact.output_limit FROM store source JOIN provider_model_fact fact" ++ exact_join ++
        " WHERE source.slot=1 AND " ++ coversSql("source", "?1"),
    .Args = catalog.Key,
    .Row = Fact,
    .cardinality = .optional,
});

const SelectionRow = struct {
    provider: Bounded(catalog.max_provider_bytes),
    model_id: ?Bounded(catalog.max_model_bytes),
    saved: bool,
    context_window: ?u32,
    output_limit: ?u32,
    efforts: ?u8,
};

fn resolveFacts(row: anytype, provider: []const u8, id: ?[]const u8, single: *[1]catalog.Entry) []const catalog.Entry {
    if (!row.saved) {
        const shipped = catalog.forProvider(catalog.shipped, provider);
        single[0] = (catalog.find(shipped, id orelse return shipped) orelse return &.{}).*;
    } else {
        const efforts = row.efforts orelse return &.{};
        single[0] = .{
            .provider = provider,
            .id = id.?,
            .context_window = row.context_window,
            .output_limit = row.output_limit,
            .efforts = .{ .bits = .{ .mask = @intCast(efforts) } },
        };
    }
    return single;
}

const selected_model = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ coversSql("source", "?1") ++ " AS saved,fact.context_window,fact.output_limit,fact.efforts " ++
        "FROM store source LEFT JOIN provider_model_fact fact" ++ exact_join ++ " WHERE source.slot=1",
    .Args = catalog.Key,
    .Row = struct { saved: bool, context_window: ?u32, output_limit: ?u32, efforts: ?u8 },
    .cardinality = .optional,
});

pub const Model = struct {
    row: selected_model.Result = null,
    key: catalog.Key = undefined,
    entry: [1]catalog.Entry = undefined,

    pub fn read(self: *Model, a: anytype, provider: ?[]const u8, id: []const u8) void {
        self.row = null;
        self.key = .{ .provider = provider orelse return, .id = id };
        a.read(selected_model, self.key, &self.row);
    }

    pub fn facts(self: *Model) []const catalog.Entry {
        const row = if (self.row) |*row| row else return &.{};
        return resolveFacts(row, self.key.provider, self.key.id, &self.entry);
    }
};

const page_size = @import("../../model_list.zig").max_live_models;
const Requests = rsql.RowListOf(struct {
    provider: rsql.RowText(catalog.max_provider_bytes),
    model_id: ?rsql.RowText(catalog.max_model_bytes),
}, page_size);

const selected = rsql.Read(.{
    .sql = "SELECT k.provider,coalesce(k.model_id,whole.model_id) AS model_id,source.catalog_generation IS NOT NULL AS saved," ++
        "coalesce(exact.context_window,whole.context_window) AS context_window,coalesce(exact.output_limit,whole.output_limit) AS output_limit,coalesce(exact.efforts,whole.efforts) AS efforts " ++
        "FROM @rows(?1) k LEFT JOIN store source ON source.slot=1 AND " ++ coversSql("source", "k.provider") ++
        " LEFT JOIN provider_model_fact exact ON exact.provider=k.provider AND exact.model_id=k.model_id AND exact.generation=source.catalog_generation" ++
        " LEFT JOIN provider_model_fact whole ON whole.provider=CASE WHEN k.model_id IS NULL THEN k.provider ELSE NULL END AND whole.generation=source.catalog_generation",
    .Args = Requests,
    .Row = SelectionRow,
    .cardinality = .each,
});

const Selection = struct {
    arena: std.mem.Allocator,
    entries: std.ArrayList(catalog.Entry) = .empty,
    failed: bool = false,

    pub fn visit(self: *Selection, row: *const SelectionRow) bool {
        self.append(row) catch {
            self.failed = true;
            return false;
        };
        return true;
    }

    fn append(self: *Selection, row: *const SelectionRow) !void {
        var single: [1]catalog.Entry = undefined;
        const facts = resolveFacts(row, row.provider.slice(), if (row.model_id) |*id| id.slice() else null, &single);
        if (!row.saved) return self.entries.appendSlice(self.arena, facts);
        if (facts.len == 0) return;
        var entry = facts[0];
        const last = self.entries.getLastOrNull();
        entry.provider = if (last != null and std.mem.eql(u8, last.?.provider, entry.provider))
            last.?.provider
        else
            try self.arena.dupe(u8, entry.provider);
        entry.id = try self.arena.dupe(u8, entry.id);
        try self.entries.append(self.arena, entry);
    }

    fn lessThan(_: void, left: catalog.Entry, right: catalog.Entry) bool {
        return catalog.Key.lessThan({}, left.key(), right.key());
    }
};

fn requestPage(bytes: []u8, need: catalog.Selection, start: usize, count: usize) Requests {
    var requests: Requests.Slice = .init(bytes);
    for (start..start + count) |index| {
        if (index < need.providers.len) {
            requests.add(.{ .provider = .{ .bytes = need.providers[index] }, .model_id = null });
        } else {
            const key = need.keys[index - need.providers.len];
            requests.add(.{ .provider = .{ .bytes = key.provider }, .model_id = .{ .bytes = key.id } });
        }
    }
    return requests.args();
}

pub const ReadSelected = struct {
    pub const rounds = transition.rounds(.{ .page = .{.paged} });
    pub const round_budget = 0;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const path: transition.Path = .edge;
    pub const Ordinary = error{OutOfMemory};
    pub const Result = []const catalog.Entry;

    pages: *Reading,

    pub fn restart(t: *ReadSelected) void {
        t.pages.offset = 0;
        t.pages.selection.entries.clearRetainingCapacity();
    }

    pub fn step(t: *ReadSelected, r: *transition.Round(ReadSelected), _: ?rounds.At) !transition.Next(ReadSelected) {
        if (try t.pages.next(r)) return .{ .round = .page };
        return .{ .done = t.pages.result() };
    }
};

pub const Reading = struct {
    need: catalog.Selection,
    selection: Selection,
    offset: usize = 0,
    limit: usize = page_size,
    single: [Requests.bufferBytes(1)]u8 = undefined,
    buffer: ?[]u8 = null,
    scratch: ?std.mem.Allocator = null,

    pub fn init(arena: std.mem.Allocator, need: catalog.Selection) Reading {
        return .{ .need = need, .selection = .{ .arena = arena }, .scratch = std.heap.page_allocator };
    }

    pub fn deinit(self: *Reading) void {
        if (self.buffer) |bytes| (self.scratch orelse self.selection.arena).free(bytes);
    }

    pub fn next(self: *Reading, a: anytype) !bool {
        if (self.selection.failed) return error.OutOfMemory;
        const count = self.need.providers.len + self.need.keys.len;
        if (self.offset == count) return false;
        if (count > 1 and self.buffer == null) self.buffer = try (self.scratch orelse self.selection.arena).alloc(u8, Requests.bufferBytes(@min(count, page_size)));
        while (true) {
            const n = @min(count - self.offset, self.limit);
            const page = requestPage(self.buffer orelse &self.single, self.need, self.offset, n);
            if (!try a.readFits(selected, page)) {
                if (n == 1) return error.StatementFailed;
                self.limit = n / 2;
                continue;
            }
            a.readEach(selected, page, std.math.maxInt(u64), &self.selection);
            self.offset += n;
            return true;
        }
    }

    pub fn result(self: *Reading) []const catalog.Entry {
        const entries = self.selection.entries.items;
        std.mem.sortUnstable(catalog.Entry, entries, {}, Selection.lessThan);
        return entries;
    }
};

pub fn readSelected(a: anytype, arena: std.mem.Allocator, need: catalog.Selection) ![]const catalog.Entry {
    var read = Reading.init(arena, need);
    defer read.deinit();
    while (try read.next(a)) try a.run();
    return read.result();
}

const existing = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT provider,model_id FROM provider_model_fact",
    .Args = struct {},
    .Row = struct { provider: Bounded(catalog.max_provider_bytes), model_id: Bounded(catalog.max_model_bytes) },
    .cardinality = .each,
});
const FactArgs = struct { provider: []const u8, id: []const u8, generation: u64, context_window: ?u32, output_limit: ?u32, efforts: u8 };
const insert_fact = rsql.Write(.{
    .sql = "INSERT INTO provider_model_fact(provider,model_id,generation,context_window,output_limit,efforts) VALUES(?1,?2,?3,?4,?5,?6)",
    .Args = FactArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const update_fact = rsql.Write(.{
    .sql = "UPDATE provider_model_fact SET generation=?3,context_window=?4,output_limit=?5,efforts=?6 WHERE provider=?1 AND model_id=?2",
    .Args = FactArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const SourceArgs = struct { etag: ?[]const u8, generation: u64, origin: ?[]const u8 };
const update_source = rsql.Write(.{
    .sql = "UPDATE store SET catalog_etag=?1,catalog_generation=?2,catalog_origin=?3,catalog_scope=NULL,catalog_fetched_at=@now WHERE slot=1",
    .Args = SourceArgs,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const save_statements = .{ source, existing, insert_fact, update_fact, update_source };

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: catalog.Key) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, key.provider), key.id);
    }

    pub fn eql(_: KeyContext, a: catalog.Key, b: catalog.Key) bool {
        return std.mem.eql(u8, a.provider, b.provider) and std.mem.eql(u8, a.id, b.id);
    }
};

const Existing = struct {
    keys: std.HashMapUnmanaged(catalog.Key, bool, KeyContext, std.hash_map.default_max_load_percentage) = .{},

    pub fn visit(self: *Existing, row: *const existing.Row) bool {
        if (self.keys.getPtr(.{ .provider = row.provider.slice(), .id = row.model_id.slice() })) |found| found.* = true;
        return true;
    }
};

pub const SourceQuery = struct {
    pub const rounds = transition.rounds(.{ .source = .{.always} });
    pub const round_budget = 1;
    pub const begin: ?rounds.At = null;
    pub const commit: transition.Commit = .none;
    pub const Result = ?Source;
    pub const Ordinary = store_core.Ordinary.none;

    saved: ?Source = null,

    pub fn step(q: *SourceQuery, r: *transition.Round(SourceQuery), ran: ?rounds.At) !transition.Next(SourceQuery) {
        if (ran != null) return .{ .done = q.saved };
        r.read(source, .{}, &q.saved);
        return .{ .round = .source };
    }
};

pub const Save = struct {
    pub const client_operation = .catalog;
    pub fn fromClient(_: *const Save) bool {
        return false;
    }
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .entries = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const Save) transition.Owner {
        return .host;
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { entries: []const catalog.Entry, etag: ?[]const u8, origin: ?[]const u8 = null };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    known: Existing = .{},
    previous: ?Source = null,
    written: usize = 0,

    pub fn step(t: *Save, r: *transition.Round(Save), ran: ?rounds.At) !transition.Next(Save) {
        if (ran == null) {
            for (t.input.entries) |entry| try t.known.keys.put(std.heap.page_allocator, entry.key(), false);
            r.read(source, .{}, &t.previous);
            r.readEach(existing, .{}, std.math.maxInt(u64), &t.known);
            return .{ .round = .facts };
        }
        const generation = std.math.add(u64, if (t.previous) |p| p.generation else 0, 1) catch return error.CorruptStore;
        const capacity = @import("../pass_plan.zig").capacity(.write);
        const rest = t.input.entries[t.written..];
        const page = if (r.batchesContent()) rest[0..@min(rest.len, capacity)] else rest;
        for (page) |entry| {
            const args: FactArgs = .{
                .provider = entry.provider,
                .id = entry.id,
                .generation = generation,
                .context_window = entry.context_window,
                .output_limit = entry.output_limit,
                .efforts = @intCast(entry.efforts.bits.mask),
            };
            const old = t.known.keys.getPtr(entry.key()).?;
            if (old.*) r.write(update_fact, args) else r.write(insert_fact, args);
            old.* = true;
        }
        t.written += page.len;
        if (r.batchesContent() and page.len + 2 > capacity) return .{ .round = .entries };
        const args: SourceArgs = .{ .etag = t.input.etag, .generation = generation, .origin = t.input.origin };
        r.write(update_source, args);
        return .commit;
    }

    pub fn committed(_: *const Save) Result {}

    pub fn deinit(t: *Save) void {
        t.known.keys.deinit(std.heap.page_allocator);
    }
};
