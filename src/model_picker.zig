const connection_display = @import("connection_display.zig");
const std = @import("std");
const fuzzy = @import("fuzzy_match.zig");
const glyphs = @import("widgets/glyphs.zig");
const connection_names = @import("connection_names.zig");
const catalog = @import("model_catalog.zig");
const product_defaults = @import("product_defaults.zig");
const model_capability = @import("model_capability.zig");
const model_list = @import("model_list.zig");
const model_effort = @import("model_effort.zig");
const connection = @import("connection.zig");
const provider_name = @import("provider_name.zig");
const provider_route = @import("provider_route.zig");
const Text = @import("json_scalar.zig").Text;
const field = @import("wire_field.zig");

pub const Providers = connection_names.NameSet;

pub const Offer = struct {
    provider: connection.Name,
    known: bool = false,
    catalogued: bool = false,
    refused: bool = false,
    context_window: ?u32 = null,
    efforts: catalog.Efforts = .empty,
    chat: bool = true,

    pub fn rank(self: Offer) u2 {
        return (@as(u2, @intFromBool(self.known)) << 1) | @as(u2, @intFromBool(self.catalogued));
    }
};

pub const Entry = struct {
    id: []const u8,
    offers: []const Offer,

    pub fn offer(self: Entry, provider: connection.Name) ?Offer {
        for (self.offers) |item| if (item.provider.eql(provider)) return item;
        return null;
    }

    fn preferred(self: Entry) Offer {
        const provider = comptime connection.Name.parse(product_defaults.provider).?;
        return self.offer(provider) orelse self.offers[0];
    }

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        const left = a.preferred().rank();
        const right = b.preferred().rank();
        if (left != right) return left > right;
        return std.mem.order(u8, a.id, b.id) == .lt;
    }
};

pub const Sources = connection_names.NameArray(model_list.Source);

pub const Menu = struct {
    entries: []const Entry = &.{},
    offers: []const Offer = &.{},
    ids: []u8 = &.{},
    sources: Sources = .{},
    catalog_status: model_list.CatalogStatus = .idle,
    others: usize = 0,
    widest: usize = 0,

    pub fn deinit(self: *Menu, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        gpa.free(self.offers);
        gpa.free(self.ids);
        self.* = .{};
    }

    pub fn find(self: *const Menu, id: []const u8) ?usize {
        for (self.entries, 0..) |entry, at| if (std.mem.eql(u8, entry.id, id)) return at;
        return null;
    }

    pub fn offer(self: *const Menu, provider: connection.Name, id: []const u8) ?Offer {
        const at = self.find(id) orelse return null;
        return self.entries[at].offer(provider);
    }

    pub fn loading(self: *const Menu) bool {
        for (self.sources.values[0..self.sources.len]) |source| if (source == .pending) return true;
        return false;
    }

    pub fn shown(self: *const Menu, default: ?[]const u8) Shown {
        return .{ .menu = self, .lead = if (default) |id| self.find(id) else null };
    }
};

pub const Target = struct {
    provider: connection.Name,
    model: @import("bounded.zig").Bounded(catalog.max_model_bytes),

    pub fn init(provider: ?connection.Name, id: []const u8) ?Target {
        if (!model_capability.validModelSyntax(id)) return null;
        return .{ .provider = provider orelse return null, .model = @FieldType(Target, "model").from(id) catch return null };
    }

    fn matches(self: *const Target, provider: connection.Name, id: []const u8) bool {
        return self.provider.eql(provider) and self.model.eql(id);
    }
};

pub const ReadFailure = enum {
    invalid,
    unanswered,

    pub fn of(err: anyerror) ReadFailure {
        return switch (err) {
            error.InvalidModelList, error.InvalidResponse, error.ResponseTooLarge => .invalid,
            else => .unanswered,
        };
    }
};

pub const Lookup = struct {
    target: Target,
    revision: u64,

    fn matches(self: *const Lookup, revision: u64, provider: connection.Name, id: []const u8) bool {
        return self.revision == revision and self.target.matches(provider, id);
    }

    pub fn complete(self: Lookup, reply: anyerror!*const Menu) Selection {
        const outcome: Selection.Outcome = if (reply) |menu|
            .{ .answered = menu.offer(self.target.provider, self.target.model.slice()) }
        else |err|
            .{ .failed = .of(err) };
        return .{ .active = .{ .lookup = self, .outcome = outcome } };
    }
};

pub const Selection = struct {
    const Outcome = union(enum) { pending, answered: ?Offer, failed: ReadFailure };
    const Read = struct { lookup: Lookup, outcome: Outcome };
    active: ?Read = null,

    fn find(self: *const Selection, revision: u64, provider: connection.Name, id: []const u8) ?*const Read {
        const match = if (self.active) |*active| active else return null;
        return if (match.lookup.matches(revision, provider, id)) match else null;
    }

    pub fn request(self: *Selection, models: Snapshot, wanted: ?Target) ?Lookup {
        const target = wanted orelse return null;
        const menu = models.menu orelse return null;
        if (self.find(models.revision, target.provider, target.model.slice()) != null) return null;
        if (menu.sources.get(target.provider) == null) return null;
        const lookup: Lookup = .{ .target = target, .revision = models.revision };
        const offered = menu.offer(target.provider, target.model.slice());
        self.active = .{ .lookup = lookup, .outcome = if (offered) |item| .{ .answered = item } else .pending };
        return if (offered == null) lookup else null;
    }

    pub fn retry(self: *Selection, drawn: Lookup) void {
        const match = self.find(drawn.revision, drawn.target.provider, drawn.target.model.slice()) orelse return;
        if (match.outcome == .failed) self.active = null;
    }
};

pub const EffortRead = union(enum) {
    offered: catalog.Efforts,
    failed: struct { lookup: Lookup, reason: ReadFailure },
};

pub const Snapshot = struct {
    selected: ?*const Selection = null,
    menu: ?*const Menu = null,
    revision: u64 = 0,
    ready: bool = true,
    limited: connection_names.NameSet = .{},

    fn exact(self: *const Snapshot, provider: ?connection.Name, id: []const u8) ?*const Selection.Read {
        const selection = self.selected orelse return null;
        return selection.find(self.revision, provider orelse return null, id);
    }

    pub fn offer(self: *const Snapshot, provider: connection.Name, id: []const u8) ?Offer {
        if (self.exact(provider, id)) |match| return switch (match.outcome) {
            .answered => |answer| answer,
            .pending, .failed => null,
        };
        return (self.menu orelse &fallback).offer(provider, id);
    }

    pub fn effortRead(self: *const Snapshot, provider: ?connection.Name, id: []const u8) EffortRead {
        if (self.exact(provider, id)) |match| {
            if (match.outcome == .failed) return .{ .failed = .{ .lookup = match.lookup, .reason = match.outcome.failed } };
        }
        return .{ .offered = self.efforts(provider, id) };
    }

    pub fn efforts(self: *const Snapshot, provider: ?connection.Name, id: []const u8) catalog.Efforts {
        if (provider) |name| {
            if (self.offer(name, id)) |item| return item.efforts;
            if (self.menu) |menu| if (menu.sources.get(name) != null) return .empty;
        }
        var unlisted: catalog.Efforts = .full;
        unlisted.remove(.persistent);
        return unlisted;
    }
};

fn builtInOffers(comptime fact: catalog.Entry) [provider_route.built_in_names.len]Offer {
    var offers: [provider_route.built_in_names.len]Offer = undefined;
    const chat = catalog.canChat(fact.provider, fact.id);
    for (provider_route.built_in_names, &offers) |name, *offer| {
        offer.* = .{
            .provider = name,
            .known = true,
            .catalogued = true,
            .context_window = fact.context_window,
            .efforts = model_effort.offered(&.{fact}, .ofProvider(provider_route.builtInOf(name).?), fact.id),
            .chat = chat,
        };
    }
    return offers;
}

const fallback_entries = blk: {
    @setEvalBranchQuota(1_000_000);
    var entries: [model_capability.default_facts.len]Entry = undefined;
    for (model_capability.default_facts, &entries) |fact, *entry| entry.* = .{ .id = fact.id, .offers = &builtInOffers(fact) };
    break :blk entries;
};
pub const fallback: Menu = .{ .entries = &fallback_entries };

pub const Shown = struct {
    menu: *const Menu,
    lead: ?usize,

    pub fn entry(self: Shown, at_row: usize) Entry {
        const lead = self.lead orelse return self.menu.entries[at_row];
        if (at_row == 0) return self.menu.entries[lead];
        return self.menu.entries[if (at_row <= lead) at_row - 1 else at_row];
    }

    pub fn row(self: Shown, at: usize) usize {
        const lead = self.lead orelse return at;
        return if (at == lead) 0 else if (at < lead) at + 1 else at;
    }

    pub fn others(self: Shown) usize {
        const lead = self.lead orelse return self.menu.others;
        return self.menu.others + @intFromBool(lead >= self.menu.others);
    }
};

pub const ReasoningEffort = model_capability.ReasoningEffort;

pub const Defaults = struct {
    model: ?[]const u8 = null,
    provider: ?connection.Name = null,
    effort: ?ReasoningEffort = null,
};

pub const Row = struct {
    effort: ?ReasoningEffort,
    offer: Offer,
    current: bool,
    marked: fuzzy.Marked = .empty,
    score: i32 = 0,
};

pub const Query = struct {
    words: []const u8,
    effort: ?ReasoningEffort = null,
    provider: ?connection.Name = null,

    pub fn parse(words: []const u8) Query {
        var query: Query = .{ .words = words };
        var each = std.mem.tokenizeScalar(u8, words, ' ');
        while (each.next()) |word| {
            for (std.enums.values(ReasoningEffort)) |effort| {
                if (std.ascii.eqlIgnoreCase(@tagName(effort), word)) query.effort = effort;
            }
            for (std.enums.values(provider_name.Provider)) |provider| {
                const named = provider_route.nameOf(provider);
                for (signInWords(&named)) |name| {
                    if (std.ascii.eqlIgnoreCase(name, word)) query.provider = named;
                }
            }
        }
        return query;
    }

    pub fn row(self: Query, entry: Entry, defaults: Defaults) ?Row {
        if (entry.offers.len == 0) return null;
        const selected = for ([_]?connection.Name{ self.provider, defaults.provider }) |wanted| {
            if (entry.offer(wanted orelse continue)) |item| break item;
        } else entry.preferred();
        if (!selected.chat) return null;
        var marked: fuzzy.Marked = .empty;
        var score: i32 = 0;
        var each = std.mem.tokenizeScalar(u8, self.words, ' ');
        while (each.next()) |word| {
            if (fuzzy.match(word, entry.id)) |hit| {
                marked.setUnion(hit.marked);
                score += hit.score;
                continue;
            }
            if (beginsOne(word, selected.efforts, entry.offers)) continue;
            return null;
        }
        const effort = self.effort orelse defaults.effort;
        return .{
            .effort = if (effort != null and selected.efforts.contains(effort.?)) effort else null,
            .offer = selected,
            .current = if (defaults.model) |model| std.mem.eql(u8, model, entry.id) else false,
            .marked = marked,
            .score = score,
        };
    }

    fn beginsOne(word: []const u8, efforts: catalog.Efforts, offers: []const Offer) bool {
        var efforts_offered = efforts.iterator();
        while (efforts_offered.next()) |effort| if (std.ascii.startsWithIgnoreCase(@tagName(effort), word)) return true;
        for (offers) |*item| {
            const provider = &item.provider;
            for ([_]?connection.Name{ provider.*, sameAccount(provider) }) |one| {
                var named = one orelse continue;
                for (signInWords(&named)) |name| if (std.ascii.startsWithIgnoreCase(name, word)) return true;
            }
        }
        return false;
    }
};

pub const max_limit_note = 2 * connection_display.max_bytes + 40;

pub fn limitNote(buffer: *[max_limit_note]u8, serving: []const Offer, provider: connection.Name, limited: Providers, unicode: bool) ?[]const u8 {
    if (!limited.contains(provider)) return null;
    const other = for (serving) |item| {
        if (item.chat and !item.provider.eql(provider) and !limited.contains(item.provider)) break item.provider;
    } else null;
    var out: std.Io.Writer = .fixed(buffer);
    out.print("limit reached on {s}", .{connection_display.title(&provider)}) catch unreachable;
    if (other) |name| out.print(" {s} try {s}", .{ glyphs.of(unicode).dot, connection_display.title(&name) }) catch unreachable;
    return out.buffered();
}

pub const refused_note = "refused earlier";

fn sameAccount(name: *const connection.Name) ?connection.Name {
    const provider = provider_route.builtInOf(name.*) orelse return null;
    return provider_route.nameOf(provider.facts().same_account orelse return null);
}

fn signInWords(name: *const connection.Name) [2][]const u8 {
    const provider = provider_route.builtInOf(name.*) orelse return .{ name.slice(), name.slice() };
    const label = provider.facts().sign_in;
    const first = label[0 .. std.mem.indexOfScalar(u8, label, ' ') orelse label.len];
    return .{ first, if (provider.facts().same_account != null) name.slice() else first };
}

const WireWindow = struct {
    value: u32,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !WireWindow {
        if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse(u32, allocator, source, options) };
    }
};

const WireModel = struct {
    id: Text,
    known: bool,
    refused: []const Text,
    context_window: ?WireWindow,
    efforts: field.JsonArray(field.JsonEnum(ReasoningEffort), std.enums.values(ReasoningEffort).len),

    fn offer(self: *const WireModel, provider: connection.Name, owner: ?[]const u8, facts: []const catalog.Entry) error{InvalidModelList}!Offer {
        if (!model_capability.validModelSyntax(self.id.slice) or self.refused.len > connection.max_served) return error.InvalidModelList;
        var refused = false;
        for (self.refused) |name| {
            const other = connection.Name.parse(name.slice) orelse return error.InvalidModelList;
            if (other.eql(provider)) refused = true;
        }
        var efforts: catalog.Efforts = .empty;
        for (self.efforts.slice(), 0..) |item, i| {
            if (i != 0 and @backingInt(self.efforts.values[i - 1].value) >= @backingInt(item.value)) return error.InvalidModelList;
            efforts.insert(item.value);
        }
        return .{
            .provider = provider,
            .known = self.known,
            .catalogued = model_capability.supportsModel(facts, self.id.slice),
            .refused = refused,
            .context_window = if (self.context_window) |window| window.value else null,
            .efforts = efforts,
            .chat = catalog.canChat(owner, self.id.slice),
        };
    }
};

const WireConnection = struct {
    connection: Text,
    source: field.JsonEnum(model_list.Source),
    catalog_provider: ?Text,
    models: []const WireModel,
};

const Listed = struct {
    id: []const u8,
    offer: Offer,

    fn lessThan(_: void, a: Listed, b: Listed) bool {
        return std.mem.order(u8, a.id, b.id) == .lt;
    }
};

pub fn read(gpa: std.mem.Allocator, catalog_status: model_list.CatalogStatus, providers: []const u8) error{ OutOfMemory, InvalidModelList }!Menu {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    const lists = std.json.parseFromSliceLeaky([]const WireConnection, temporary, providers, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModelList,
    };
    var count: usize = 0;
    for (lists) |list| count += list.models.len;
    const listed = try temporary.alloc(Listed, count);
    var menu: Menu = .{ .catalog_status = catalog_status };
    errdefer menu.deinit(gpa);
    var index: usize = 0;
    for (lists) |list| {
        const provider = connection.Name.parse(list.connection.slice) orelse return error.InvalidModelList;
        if (menu.sources.get(provider) != null) return error.InvalidModelList;
        menu.sources.set(provider, list.source.value) catch return error.InvalidModelList;
        const owner = if (list.catalog_provider) |key| key.slice else null;
        if (owner) |key| if (!catalog.Key.validProvider(key)) return error.InvalidModelList;
        const facts = catalog.forProvider(catalog.shipped, owner);
        for (list.models) |*model| {
            listed[index] = .{ .id = model.id.slice, .offer = try model.offer(provider, owner, facts) };
            index += 1;
        }
    }
    std.mem.sort(Listed, listed, {}, Listed.lessThan);
    var distinct: usize = 0;
    var len: usize = 0;
    var id_bytes: usize = 0;
    for (listed) |item| {
        if (distinct == 0 or !std.mem.eql(u8, listed[distinct - 1].id, item.id)) {
            len += 1;
            id_bytes += item.id.len;
        } else if (listed[distinct - 1].offer.provider.eql(item.offer.provider)) {
            if (!std.meta.eql(listed[distinct - 1].offer, item.offer)) return error.InvalidModelList;
            continue;
        }
        listed[distinct] = item;
        distinct += 1;
    }
    const entries = try gpa.alloc(Entry, len);
    menu.entries = entries;
    const offers = try gpa.alloc(Offer, distinct);
    menu.offers = offers;
    menu.ids = try gpa.alloc(u8, id_bytes);
    var at: usize = 0;
    var start: usize = 0;
    for (entries) |*entry| {
        const id = listed[start].id;
        var end = start;
        while (end < distinct and std.mem.eql(u8, listed[end].id, id)) : (end += 1) offers[end] = listed[end].offer;
        const saved = menu.ids[at..][0..id.len];
        @memcpy(saved, id);
        entry.* = .{ .id = saved, .offers = offers[start..end] };
        at += id.len;
        start = end;
        menu.widest = @max(menu.widest, id.len);
        menu.others += @intFromBool(entry.preferred().known);
    }
    std.mem.sort(Entry, entries, {}, Entry.lessThan);
    return menu;
}

pub fn testMenu(lists: []const model_list.Entry) !Menu {
    var bytes: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer bytes.deinit();
    try model_list.writeProviders(&bytes.writer, catalog.shipped, lists, model_list.unrefused);
    return read(std.testing.allocator, .idle, bytes.written());
}

fn expectOrder(shown: Shown, ids: []const []const u8) !void {
    try std.testing.expectEqual(ids.len, shown.menu.entries.len);
    for (ids, 0..) |id, row| {
        try std.testing.expectEqualStrings(id, shown.entry(row).id);
        try std.testing.expectEqual(row, shown.row(shown.menu.find(id).?));
    }
}

test "the default leads, known models follow in catalog order, then the others by name, each once with every sign-in that offers it" {
    var menu = try testMenu(&.{
        .{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .catalog },
        .{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "zz-unlisted\ngpt-6-luna\naa-unlisted\ngpt-5.5\n" } } },
    });
    defer menu.deinit(std.testing.allocator);
    var expected: [model_capability.default_ids.len + 2][]const u8 = undefined;
    expected[0] = "gpt-6-sol";
    var at: usize = 1;
    for (model_capability.default_ids) |id| if (!std.mem.eql(u8, id, "gpt-6-sol")) {
        expected[at] = id;
        at += 1;
    };
    expected[at..][0..2].* = .{ "aa-unlisted", "zz-unlisted" };
    try expectOrder(menu.shown("gpt-6-sol"), &expected);
    for (menu.entries) |entry| {
        const both = std.mem.eql(u8, entry.id, "gpt-6-luna") or std.mem.eql(u8, entry.id, "gpt-5.5");
        const live_only = std.mem.eql(u8, entry.id, "aa-unlisted") or std.mem.eql(u8, entry.id, "zz-unlisted");
        try std.testing.expectEqual(!live_only, entry.offer(provider_route.nameOf(.codex)) != null);
        try std.testing.expectEqual(both or live_only, entry.offer(provider_route.nameOf(.openai)) != null);
        for (entry.offers) |item| try std.testing.expectEqual(!live_only, item.known);
    }
    try std.testing.expectEqual(model_capability.default_ids.len, menu.shown("gpt-6-sol").others());
    var widest: usize = "zz-unlisted".len;
    for (model_capability.default_ids) |id| widest = @max(widest, id.len);
    try std.testing.expectEqual(widest, menu.widest);
    try std.testing.expectEqual(@as(?model_list.Source, .live), menu.sources.get(provider_route.nameOf(.openai)));
    try std.testing.expect(!menu.loading());
    expected[0] = "gpt-5.5";
    at = 1;
    for (model_capability.default_ids) |id| if (!std.mem.eql(u8, id, "gpt-5.5")) {
        expected[at] = id;
        at += 1;
    };
    try expectOrder(menu.shown("gpt-5.5"), &expected);
    const unlisted_first = menu.shown("zz-unlisted");
    try std.testing.expectEqualStrings("zz-unlisted", unlisted_first.entry(0).id);
    try std.testing.expectEqual(model_capability.default_ids.len + 1, unlisted_first.others());
    try std.testing.expectEqualStrings("aa-unlisted", unlisted_first.entry(unlisted_first.others()).id);
    for ([_]?[]const u8{ null, "o9" }) |absent| {
        const plain = menu.shown(absent);
        try std.testing.expectEqualStrings(model_capability.default_ids[0], plain.entry(0).id);
        try std.testing.expectEqualStrings("zz-unlisted", plain.entry(menu.entries.len - 1).id);
    }
}

test "the Host decides which models are known and the scoped catalog orders them" {
    var menu = try read(std.testing.allocator, .idle,
        \\[{"connection":"openai","source":"live","catalog_provider":"openai","models":[
        \\{"id":"o9","known":false,"refused":[],"context_window":null,"efforts":[]},
        \\{"id":"gpt-6-luna","known":false,"refused":[],"context_window":null,"efforts":[]},
        \\{"id":"zz-next","known":true,"refused":[],"context_window":null,"efforts":[]},
        \\{"id":"gpt-5.5","known":true,"refused":[],"context_window":null,"efforts":[]}]}]
    );
    defer menu.deinit(std.testing.allocator);
    try expectOrder(menu.shown(null), &.{ "gpt-5.5", "zz-next", "gpt-6-luna", "o9" });
    try std.testing.expectEqual(@as(usize, 2), menu.others);
    try std.testing.expect(menu.entries[1].offers[0].known and !menu.entries[2].offers[0].known);
}

test "a sign-in the Host does not serve has no source, and a pending list asks again" {
    var menu = try testMenu(&.{.{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .pending }});
    defer menu.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?model_list.Source, null), menu.sources.get(provider_route.nameOf(.codex)));
    try std.testing.expect(menu.loading());
    try std.testing.expectEqualStrings(model_capability.default_ids[0], menu.entries[0].id);
    try std.testing.expect(menu.find("gpt-6.1-sol") != null);
    try std.testing.expectEqual(menu.entries.len, menu.others);
    var nothing = try testMenu(&.{});
    defer nothing.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), nothing.entries.len);
}

test "repeated live IDs yield one offer and conflicting facts invalidate the reply" {
    const head = "[{\"connection\":\"work\",\"source\":\"live\",\"catalog_provider\":null,\"models\":[";
    const item = "{\"id\":\"alpha\",\"known\":true,\"refused\":[],\"context_window\":null,\"efforts\":[]}";
    const conflict = "{\"id\":\"alpha\",\"known\":false,\"refused\":[],\"context_window\":null,\"efforts\":[]}";
    var menu = try read(std.testing.allocator, .idle, head ++ item ++ "," ++ item ++ "]}]");
    defer menu.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), menu.entries.len);
    try std.testing.expectEqual(@as(usize, 1), menu.entries[0].offers.len);
    try std.testing.expectError(error.InvalidModelList, read(std.testing.allocator, .idle, head ++ item ++ "," ++ conflict ++ "]}]"));
}

test "a reply Rui cannot read is refused whole" {
    const head = "[{\"connection\":\"openai\",\"source\":\"live\",\"catalog_provider\":null,\"models\":[";
    const tail = "]}]";
    const model = "{\"id\":\"x\",\"known\":true,\"refused\":[],";
    for ([_][]const u8{
        "",
        "{}",
        "[{\"connection\":\"codex\",\"source\":\"table\",\"catalog_provider\":null,\"models\":[]}]",
        "[{\"connection\":\"openai\",\"source\":\"table_fallback\",\"catalog_provider\":null,\"models\":[]}]",
        "[{\"connection\":\"Claude\",\"source\":\"catalog\",\"catalog_provider\":null,\"models\":[]}]",
        "[{\"connection\":\"openai\",\"source\":\"live\",\"models\":[]}]",
        "[{\"connection\":\"openai\",\"source\":\"live\",\"catalog_provider\":\"bad key\",\"models\":[]}]",
        "[{\"connection\":\"openai\",\"source\":\"live\",\"catalog_provider\":null}]",
        head ++ "]},{\"connection\":\"openai\",\"source\":\"catalog\",\"catalog_provider\":null,\"models\":[" ++ tail,
        head ++ "{\"id\":\"a b\",\"known\":false,\"refused\":[],\"context_window\":null,\"efforts\":[]}" ++ tail,
        head ++ "{\"id\":\"gpt-6-luna\"}" ++ tail,
        head ++ model ++ "\"efforts\":[]}" ++ tail,
        head ++ model ++ "\"context_window\":null}" ++ tail,
        head ++ model ++ "\"context_window\":\"123\",\"efforts\":[]}" ++ tail,
        head ++ model ++ "\"context_window\":4294967296,\"efforts\":[]}" ++ tail,
        head ++ model ++ "\"context_window\":null,\"efforts\":[\"off\"]}" ++ tail,
        head ++ model ++ "\"context_window\":null,\"efforts\":[\"high\",\"low\"]}" ++ tail,
        head ++ model ++ "\"context_window\":null,\"efforts\":[\"low\",\"low\"]}" ++ tail,
        "[] []",
    }) |reply| try std.testing.expectError(error.InvalidModelList, read(std.testing.allocator, .idle, reply));
}

fn pickerMenu() !Menu {
    return testMenu(&.{
        .{ .provider = provider_route.nameOf(.codex), .catalog_provider = "openai", .list = .catalog },
        .{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-6.1-terra\ngpt-6.1-sol\ngpt-6.1-sol-2026-10-14\nft:custom\n" ++
            "@cf/deepseek-ai/deepseek-v4-flash-0731\nazure/gpt-5-pro\nopenai/gpt-4.1\nalibaba/qwen-max\nauto/mistralai/mistral-medium-3.5\n" } } },
    });
}

fn entryOf(menu: *const Menu, id: []const u8) Entry {
    return menu.entries[menu.find(id).?];
}

fn plainRow(menu: *const Menu, id: []const u8, defaults: Defaults) Row {
    return Query.parse("").row(entryOf(menu, id), defaults).?;
}

test "a row previews only typed or saved effort and keeps provider selection" {
    var menu = try pickerMenu();
    defer menu.deinit(std.testing.allocator);
    const Case = struct { id: []const u8, effort: ?ReasoningEffort, provider: connection.Name };
    const saved: Defaults = .{ .model = "gpt-6.1-sol", .provider = provider_route.nameOf(.openai), .effort = .none };
    for ([_]Case{
        .{ .id = "gpt-6.1-terra", .effort = .none, .provider = provider_route.nameOf(.openai) },
        .{ .id = "gpt-6.1-sol", .effort = null, .provider = provider_route.nameOf(.openai) },
        .{ .id = "gpt-6-astra", .effort = null, .provider = provider_route.nameOf(.codex) },
        .{ .id = "gpt-5.5-pro", .effort = null, .provider = provider_route.nameOf(.codex) },
        .{ .id = "ft:custom", .effort = .none, .provider = provider_route.nameOf(.openai) },
        .{ .id = "azure/gpt-5-pro", .effort = .none, .provider = provider_route.nameOf(.openai) },
        .{ .id = "openai/gpt-4.1", .effort = .none, .provider = provider_route.nameOf(.openai) },
    }) |case| {
        const row = plainRow(&menu, case.id, saved);
        try std.testing.expectEqual(case.effort, row.effort);
        try std.testing.expect(row.offer.provider.eql(case.provider));
    }
    for ([_]Case{
        .{ .id = "gpt-6.1-sol", .effort = null, .provider = provider_route.nameOf(.codex) },
        .{ .id = "gpt-5.5-pro", .effort = null, .provider = provider_route.nameOf(.codex) },
        .{ .id = "ft:custom", .effort = null, .provider = provider_route.nameOf(.openai) },
        .{ .id = "azure/gpt-5-pro", .effort = null, .provider = provider_route.nameOf(.openai) },
    }) |case| {
        const row = plainRow(&menu, case.id, .{});
        try std.testing.expectEqual(case.effort, row.effort);
        try std.testing.expect(row.offer.provider.eql(case.provider));
    }
    try std.testing.expectEqual(@as(?ReasoningEffort, .high), plainRow(&menu, "gpt-5.5-pro", .{ .effort = .high }).effort);
    try std.testing.expectEqual(@as(?ReasoningEffort, .high), plainRow(&menu, "gpt-6.1-sol", .{ .effort = .high }).effort);
}

test "the ✓ marks the row of the model new Sessions use, whatever its sign-in" {
    var menu = try pickerMenu();
    defer menu.deinit(std.testing.allocator);
    var marked: usize = 0;
    for (menu.entries) |entry| {
        const row = Query.parse("").row(entry, .{ .model = "gpt-6.1-sol", .provider = provider_route.nameOf(.codex) }) orelse continue;
        try std.testing.expectEqual(std.mem.eql(u8, entry.id, "gpt-6.1-sol"), row.current);
        marked += @intFromBool(row.current);
        try std.testing.expect(!Query.parse("").row(entry, .{ .provider = provider_route.nameOf(.codex), .effort = .high }).?.current);
    }
    try std.testing.expectEqual(@as(usize, 1), marked);
}

fn expectRows(menu: *const Menu, typed: []const u8, ids: []const []const u8) !void {
    const query = Query.parse(typed);
    var at: usize = 0;
    for (menu.entries) |entry| if (query.row(entry, .{}) != null) {
        try std.testing.expect(at < ids.len);
        try std.testing.expectEqualStrings(ids[at], entry.id);
        at += 1;
    };
    try std.testing.expectEqual(ids.len, at);
}

test "/model terra low api leaves one row, set to low on the API key, whatever was saved" {
    var menu = try pickerMenu();
    defer menu.deinit(std.testing.allocator);
    const saved: Defaults = .{ .model = "gpt-6.1-sol", .provider = provider_route.nameOf(.codex), .effort = .high };
    for ([_][]const u8{ "terra low api", "api low terra", "  TERRA  Low API ", "terra high low api codex api" }) |typed| {
        try expectRows(&menu, typed, &.{"gpt-6.1-terra"});
        const row = Query.parse(typed).row(entryOf(&menu, "gpt-6.1-terra"), saved).?;
        try std.testing.expectEqual(@as(?ReasoningEffort, .low), row.effort);
        try std.testing.expect(row.offer.provider.eql(provider_route.nameOf(.openai)));
        try std.testing.expect(!row.current);
    }
    try expectRows(&menu, "terra low", &.{ "gpt-5.6-terra", "gpt-6.1-terra" });
    try expectRows(&menu, "terra codex", &.{ "gpt-5.6-terra", "gpt-6.1-terra" });
    const codex = Query.parse("terra codex").row(entryOf(&menu, "gpt-6.1-terra"), .{ .provider = provider_route.nameOf(.openai), .effort = .medium }).?;
    try std.testing.expect(codex.offer.provider.eql(provider_route.nameOf(.codex)));
    try std.testing.expectEqual(@as(?ReasoningEffort, .medium), codex.effort);
}

test "MRF-8 a shared ID keeps the chosen connection's efforts, known flag, limit and refusal" {
    const device = provider_route.nameOf(.codex);
    const browser = provider_route.nameOf(.chatgpt);
    const first =
        \\{"connection":"codex","source":"live","catalog_provider":"custom","models":[
        \\{"id":"gpt-6.3-astra","known":true,"refused":["codex"],"context_window":32768,"efforts":["low"]}]}
    ;
    const second =
        \\{"connection":"chatgpt","source":"catalog_fallback","catalog_provider":"openai","models":[
        \\{"id":"gpt-6.3-astra","known":false,"refused":[],"context_window":null,"efforts":["high","persistent"]}]}
    ;
    for ([_][]const u8{ "[" ++ first ++ "," ++ second ++ "]", "[" ++ second ++ "," ++ first ++ "]" }) |reply| {
        var menu = try read(std.testing.allocator, .idle, reply);
        defer menu.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), menu.entries.len);
        const entry = menu.entries[0];
        const low = Query.parse("low").row(entry, .{ .provider = device }).?;
        try std.testing.expect(low.offer.provider.eql(device));
        try std.testing.expect(low.offer.known and low.offer.refused);
        try std.testing.expectEqual(@as(?u32, 32768), low.offer.context_window);
        try std.testing.expectEqual(@as(?ReasoningEffort, .low), low.effort);
        try std.testing.expect(Query.parse("low").row(entry, .{ .provider = browser }) == null);
        const persistent = Query.parse("persistent").row(entry, .{ .provider = browser }).?;
        try std.testing.expect(persistent.offer.provider.eql(browser));
        try std.testing.expect(!persistent.offer.known and !persistent.offer.refused);
        try std.testing.expect(persistent.offer.context_window == null);
        try std.testing.expectEqual(@as(?ReasoningEffort, .persistent), persistent.effort);
        try std.testing.expect(Query.parse("persistent").row(entry, .{ .provider = device }) == null);
        try std.testing.expect(plainRow(&menu, entry.id, .{ .provider = device, .effort = .high }).effort == null);
        try std.testing.expect(menu.offer(provider_route.nameOf(.openai), entry.id) == null);
    }
}

test "the Host's catalog key determines chat eligibility even for a built-in name" {
    var menu = try read(std.testing.allocator, .idle,
        \\[{"connection":"openai","source":"live","catalog_provider":null,"models":[
        \\{"id":"gpt-image-2","known":false,"refused":[],"context_window":null,"efforts":[]}]},
        \\{"connection":"work","source":"catalog","catalog_provider":"openai","models":[
        \\{"id":"gpt-image-2","known":true,"refused":[],"context_window":0,"efforts":[]}]}]
    );
    defer menu.deinit(std.testing.allocator);
    const entry = menu.entries[0];
    try std.testing.expect(Query.parse("").row(entry, .{ .provider = provider_route.nameOf(.openai) }) != null);
    try std.testing.expect(Query.parse("").row(entry, .{ .provider = connection.Name.parse("work").? }) == null);
}

test "a word narrows to the rows whose ID matches it or that offer the effort or sign-in it begins" {
    var menu = try pickerMenu();
    defer menu.deinit(std.testing.allocator);
    for ([_][]const u8{ "6.1-terra l", "6.1-terra lo", "6.1-terra ap", "6.1-terra AP" }) |typed| {
        try expectRows(&menu, typed, &.{"gpt-6.1-terra"});
        const row = Query.parse(typed).row(entryOf(&menu, "gpt-6.1-terra"), .{ .provider = provider_route.nameOf(.codex), .effort = .high }).?;
        try std.testing.expectEqual(@as(?ReasoningEffort, .high), row.effort);
        try std.testing.expect(row.offer.provider.eql(provider_route.nameOf(.codex)));
    }
    try expectRows(&menu, "6.1-sol none", &.{"gpt-6.1-sol-2026-10-14"});
    try expectRows(&menu, "astra api", &.{});
    try expectRows(&menu, "6.1-terra q", &.{});
    try expectRows(&menu, "qwen max", &.{"alibaba/qwen-max"});
    try std.testing.expectEqual(@as(?ReasoningEffort, .max), Query.parse("qwen max").row(entryOf(&menu, "alibaba/qwen-max"), .{ .effort = .low }).?.effort);
    try expectRows(&menu, "mistral medium", &.{"auto/mistralai/mistral-medium-3.5"});
    const mistral = entryOf(&menu, "auto/mistralai/mistral-medium-3.5");
    try std.testing.expectEqual(@as(?ReasoningEffort, .medium), Query.parse("mistral medium").row(mistral, .{ .effort = .high }).?.effort);
    try std.testing.expectEqual(@as(?ReasoningEffort, .medium), Query.parse("mistral medium").row(mistral, .{ .effort = .xhigh }).?.effort);
    var all: usize = 0;
    for (menu.entries) |entry| all += @intFromBool(Query.parse(" ").row(entry, .{}) != null);
    var chat_count: usize = 0;
    for (menu.entries) |entry| if (catalog.canChat("openai", entry.id)) {
        chat_count += 1;
    };
    try std.testing.expectEqual(chat_count, all);
}

test "a word's letters match the ID in order with punctuation skipped, and the row marks the letters that matched" {
    var menu = try pickerMenu();
    defer menu.deinit(std.testing.allocator);
    try expectRows(&menu, "61terra", &.{"gpt-6.1-terra"});
    try expectRows(&menu, "terra 61", &.{"gpt-6.1-terra"});
    try expectRows(&menu, "qwenmax", &.{"alibaba/qwen-max"});
    try expectRows(&menu, "stral med", &.{"auto/mistralai/mistral-medium-3.5"});
    const row = Query.parse("terra 61 low").row(entryOf(&menu, "gpt-6.1-terra"), .{}).?;
    var spans = (fuzzy.Hit{ .score = 0, .marked = row.marked }).spans();
    for ([_][]const u8{ "6", "1", "terra" }) |want| {
        const span = spans.next().?;
        try std.testing.expectEqualStrings(want, "gpt-6.1-terra"[span.start..][0..span.len]);
    }
    try std.testing.expect(spans.next() == null);
}

test "model picker domain admits chat and unknown live IDs but not catalog-proven non-chat families" {
    var menu = try testMenu(&.{.{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .{ .live = .{
        .bytes = "gpt-6.1-sol\ngpt-4.1\nfuture-chat\ngpt-imagery-next\n" ++
            "gpt-image-2\ngpt-image-1-mini\ntext-embedding-3-large\ngpt-realtime-2.1\n" ++
            "gpt-image-next\ntext-embedding-next\ngpt-realtime-next\n",
    } } }});
    defer menu.deinit(std.testing.allocator);
    try expectRows(&menu, "", &.{ "gpt-4.1", "gpt-6.1-sol", "future-chat", "gpt-imagery-next" });
    try std.testing.expect(!menu.offer(provider_route.nameOf(.openai), "future-chat").?.known);

    var whole = try testMenu(&.{.{ .provider = provider_route.nameOf(.openai), .catalog_provider = "openai", .list = .catalog }});
    defer whole.deinit(std.testing.allocator);
    for (model_capability.default_facts) |entry| {
        const listed = entryOf(&whole, entry.id);
        try std.testing.expect(listed.offers[0].known);
        try std.testing.expectEqual(catalog.canChat(entry.provider, entry.id), Query.parse("").row(listed, .{}) != null);
    }
}

test "SUI-186 a limited connection's row names it and the first other connection serving the model that is not limited" {
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    const lab = connection.Name.parse("lab").?;
    var buffer: [max_limit_note]u8 = undefined;
    const all: []const Offer = &.{ .{ .provider = work }, .{ .provider = home }, .{ .provider = lab } };
    try std.testing.expectEqual(@as(?[]const u8, null), limitNote(&buffer, all, work, .{}, true));
    try std.testing.expectEqualStrings("limit reached on work · try home", limitNote(&buffer, all, work, Providers.of(&.{work}), true).?);
    try std.testing.expectEqualStrings("limit reached on work - try home", limitNote(&buffer, all, work, Providers.of(&.{work}), false).?);
    try std.testing.expectEqualStrings("limit reached on work · try lab", limitNote(&buffer, all, work, Providers.of(&.{ work, home }), true).?);
    try std.testing.expectEqualStrings("limit reached on work", limitNote(&buffer, all, work, Providers.of(&.{ work, home, lab }), true).?);
    try std.testing.expectEqualStrings("limit reached on work", limitNote(&buffer, all[0..1], work, Providers.of(&.{work}), true).?);
    const sixteen = connection.Name.parse("abcdefghijklmnop").?;
    try std.testing.expect(limitNote(&buffer, &.{.{ .provider = sixteen }}, sixteen, Providers.of(&.{sixteen}), true).?.len <= max_limit_note);
}

test "an omitted model gets a separate exact offer, including an unrestricted unknown ID" {
    const api = provider_route.nameOf(.openai);
    const work = connection.Name.parse("work").?;
    const empty: model_list.List = .{ .live = .{ .bytes = "" } };
    var menu = try testMenu(&.{
        .{ .provider = api, .list = empty, .catalog_provider = "openai" },
        .{ .provider = work, .list = .{ .live = .{ .bytes = "gpt-4.1" } }, .catalog_provider = null },
    });
    defer menu.deinit(std.testing.allocator);
    var current: Selection = .{};
    var snapshot: Snapshot = .{ .menu = &menu, .selected = &current };
    try std.testing.expect(current.request(snapshot, .init(work, "gpt-4.1")) == null);
    try std.testing.expect(snapshot.efforts(work, "gpt-4.1").contains(.high));
    for ([_][]const u8{ "gpt-4.1", "unlisted-custom" }, [_]bool{ true, false }) |id, known| {
        const wanted = Target.init(api, id);
        const lookup = current.request(snapshot, wanted).?;
        try std.testing.expectEqual(0, snapshot.efforts(api, id).count());
        var selected = try testMenu(&.{.{ .provider = api, .list = empty, .catalog_provider = "openai", .exact = id }});
        defer selected.deinit(std.testing.allocator);
        current = lookup.complete(&selected);
        try std.testing.expectEqual(known, snapshot.offer(api, id).?.known);
        try std.testing.expectEqual(!known, snapshot.efforts(api, id).contains(.high));
        try std.testing.expect(current.request(snapshot, wanted) == null);
        try std.testing.expect(menu.offer(api, id) == null);
        try std.testing.expect(snapshot.efforts(work, id).contains(.high) == known);
        snapshot.revision += 1;
        try std.testing.expect(snapshot.offer(api, id) == null);
        try std.testing.expect(current.request(snapshot, wanted) != null);
    }
}

test "only a failed exact read accepts a retry for its connection, model and menu revision" {
    const work = connection.Name.parse("work").?;
    const other = connection.Name.parse("other").?;
    const id = "unlisted-custom";
    const policy: connection.Connection = .{
        .name = work,
        .label = "Work",
        .base_url = "http://127.0.0.1/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{"allowed-*"} },
    };
    const live: model_list.List = .{ .live = .{ .bytes = "allowed-one" } };
    var menu = try testMenu(&.{.{ .provider = work, .list = live, .catalog_provider = null }});
    defer menu.deinit(std.testing.allocator);
    var filtered = try testMenu(&.{.{ .provider = work, .list = live, .catalog_provider = null, .exact = id, .policy = &policy }});
    defer filtered.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, filtered.entries.len);
    const wanted = Target.init(work, id).?;
    var current: Selection = .{};
    const snapshot: Snapshot = .{ .menu = &menu, .selected = &current, .revision = 2 };
    var lookup = current.request(snapshot, wanted).?;
    for ([_]anyerror{ error.ConnectionResetByPeer, error.InvalidModelList }, [_]ReadFailure{ .unanswered, .invalid }) |err, expected| {
        current = lookup.complete(err);
        const failure = snapshot.effortRead(work, id).failed;
        try std.testing.expectEqual(expected, failure.reason);
        try std.testing.expectEqual(0, snapshot.efforts(work, id).count());
        for ([_]Lookup{
            .{ .target = Target.init(other, id).?, .revision = 2 },
            .{ .target = Target.init(work, "other-model").?, .revision = 2 },
            .{ .target = wanted, .revision = 1 },
        }) |stale| {
            current.retry(stale);
            try std.testing.expect(current.request(snapshot, wanted) == null);
        }
        current.retry(failure.lookup);
        lookup = current.request(snapshot, wanted).?;
        current.retry(failure.lookup);
        try std.testing.expect(current.request(snapshot, wanted) == null);
    }
    current = lookup.complete(&filtered);
    try std.testing.expectEqual(0, snapshot.effortRead(work, id).offered.count());
    current.retry(lookup);
    try std.testing.expect(current.request(snapshot, wanted) == null);
    try std.testing.expectEqualStrings("allowed-one", menu.entries[0].id);
}
