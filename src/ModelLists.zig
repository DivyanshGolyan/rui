const std = @import("std");
const provider_route = @import("provider_route.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const catalog = @import("model_catalog.zig");
const model_list = @import("model_list.zig");
const providers_module = @import("providers.zig");
const protocol = @import("protocol.zig");
const stderr = @import("stderr.zig");
const Self = @This();

io: std.Io = undefined,
allocator: std.mem.Allocator = undefined,
providers: *const providers_module.Providers = &providers_module.none,
mutex: std.Io.Mutex = .init,
live: connection_names.NameArray(model_list.List) = .{},
asked: std.atomic.Value(bool) = .init(false),
catalog_check: CatalogCheck = .{},
refreshes: connection_names.NameArray(Refresh) = .{},

const Refresh = @import("listing_refresh.zig").Refresh;

const CatalogCheck = @import("listing_refresh.zig").Catalog;

pub const Request = union(enum) {
    startup,
    list,
    use,
    manual: ?connection.Name,
    live: connection.Name,
};

pub const Receipt = struct {
    generation: ?u64 = null,
    wake: bool = false,
};

pub fn request(self: *Self, intent: Request) Receipt {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var receipt: Receipt = .{};
    const selected: ?connection.Name = switch (intent) {
        .live => |name| name,
        .manual => |name| name,
        .startup, .list, .use => null,
    };
    if (selected) |name| {
        const refresh = self.refreshes.findMut(name) orelse return .{};
        receipt.wake = self.live.find(name) != null;
        receipt.generation = refresh.ask(receipt.wake);
    } else if (intent != .use) {
        for (self.live.names[0..self.live.len]) |name| {
            _ = self.refreshes.findMut(name).?.ask(true);
            receipt.wake = true;
        }
    }
    const catalog_reason: ?CatalogCheck.Reason = switch (intent) {
        .live => null,
        .startup => .startup,
        .list, .use => .use,
        .manual => .manual,
    };
    if (catalog_reason) |reason| {
        if (self.catalog_check.ask(reason, std.Io.Clock.boot.now(self.io).toSeconds())) receipt.wake = true;
    }
    if (receipt.wake) self.asked.store(true, .release);
    return receipt;
}

pub const Completion = union(enum) {
    live: struct { name: connection.Name, generation: ?u64, body: anyerror![]const u8 },
    catalog: CatalogCheck.Result,
};

pub fn finish(self: *Self, completion: Completion) void {
    switch (completion) {
        .live => |list| self.publishGeneration(list.name, list.generation, list.body),
        .catalog => |result| {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.catalog_check.finish(result, std.Io.Clock.boot.now(self.io).toSeconds());
        },
    }
}

pub fn startRefresh(self: *Self, name: connection.Name) ?u64 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const refresh = self.refreshes.findMut(name) orelse return null;
    return refresh.start();
}

pub fn init(io: std.Io, allocator: std.mem.Allocator, providers: *const providers_module.Providers) Self {
    var lists: Self = .{ .io = io, .allocator = allocator, .providers = providers };
    for (0..providers.table.len) |index| {
        const name = providers.table.names[index];
        lists.refreshes.set(name, .{}) catch unreachable;
        if (providers.listed(.ofConnection(index))) |found| lists.live.set(found.name, .pending) catch unreachable;
    }
    return lists;
}

pub fn deinit(self: *Self) void {
    for (self.live.values[0..self.live.len]) |list| switch (list) {
        .live => |ids| self.allocator.free(ids.bytes),
        .catalog, .pending, .catalog_fallback => {},
    };
    self.* = .{};
}

fn publishGeneration(self: *Self, name: connection.Name, generation: ?u64, body: anyerror![]const u8) void {
    const served = self.providers.liveList(name).?;
    const bytes = keep(self.allocator, served.modelDiscovery().?.listing, body) catch |err| {
        stderr.print("rui: {s} model list unavailable ({s}); the last available models remain\n", .{ if (served.label.len != 0) served.label else name.slice(), @errorName(err) });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const refresh = self.refreshes.findMut(name) orelse return;
        if (!refresh.settle(generation, .{ .failed = @import("provider.zig").listingFailure(err) })) return;
        if (self.live.findMut(name)) |current| if (current.* == .pending) {
            current.* = .catalog_fallback;
        };
        return;
    };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const accepted = if (self.refreshes.findMut(name)) |refresh| refresh.settle(generation, .listed) else false;
    if (!accepted) {
        self.allocator.free(bytes);
        return;
    }
    if (self.live.findMut(name)) |old| switch (old.*) {
        .live => |ids| self.allocator.free(ids.bytes),
        else => {},
    };
    self.live.set(name, .{ .live = .{ .bytes = bytes } }) catch unreachable;
}

const model_observation = @import("model_observation.zig");
pub const Observation = model_observation.Observation;
const Availability = model_observation.Availability;

pub const Selector = struct { name: connection.Name, generation: u64 };
pub const View = union(enum) {
    status,
    providers: ?Selector,
    resolve: struct { name: connection.Name, id: []const u8 },
    discovery: Query,
};

noinline fn keep(allocator: std.mem.Allocator, listing: providers_module.Listing, body: anyerror![]const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const ids = try arena.allocator().create(model_list.IdBuffer);
    const parsed = try listing.parse(arena.allocator(), try body, ids);
    return allocator.dupe(u8, parsed.bytes);
}

pub const Query = union(enum) { connection: connection.Name, model: []const u8 };

pub fn capture(self: *Self, arena: std.mem.Allocator, view: View) !Snapshot {
    if (view == .status) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .view = .status, .catalog_status = self.catalog_check.status() };
    }
    const names = self.providers.table.names[0..self.providers.table.len];
    const routes = self.providers.served();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var result: Snapshot = .{ .view = view, .names = names, .connections = self.providers.configured, .catalog_status = self.catalog_check.status() };
    if (view == .providers) if (view.providers) |selected| {
        const refresh = self.refreshes.get(selected.name);
        result.observation = if (refresh) |value| value.observe(selected.generation) else .unknown;
        if (!result.observation.listed()) return result;
    };
    const only: ?connection.Name = switch (view) {
        .resolve => view.resolve.name,
        .discovery => if (view.discovery == .connection) view.discovery.connection else null,
        .status => unreachable,
        .providers => null,
    };
    const entries = try arena.alloc(model_list.Entry, if (only != null) 1 else names.len);
    var count: usize = 0;
    for (names) |name| {
        if (only) |target| if (!name.eql(target)) continue;
        const refresh = self.refreshes.get(name).?;
        var list: model_list.List = self.live.get(name) orelse .catalog;
        if (list == .live) {
            if (view == .resolve) {
                list.live.bytes = "";
            } else if (view == .discovery and view.discovery == .model) {
                const id = view.discovery.model;
                var it = list.live.iterator();
                list.live.bytes = while (it.next()) |candidate| {
                    if (std.mem.eql(u8, candidate, id)) break id;
                } else "";
            } else list.live.bytes = try arena.dupe(u8, list.live.bytes);
        }
        entries[count] = .{
            .provider = name,
            .list = list,
            .exact = if (view == .resolve) view.resolve.id else null,
            .policy = self.providers.get(name).?.policy,
            .catalog_provider = routes.binding(name.slice()).provider,
            .protocols = routes.protocols(name.slice()),
            .refresh = refresh.observe(refresh.generation),
        };
        count += 1;
    }
    result.entries = entries[0..count];
    return result;
}

pub const Snapshot = struct {
    view: View = .{ .providers = null },
    observation: Observation = .succeeded,
    catalog_status: model_list.CatalogStatus = .idle,
    names: []const connection.Name = &.{},
    connections: []const connection.Connections.Entry = &.{},
    entries: []const model_list.Entry = &.{},

    pub fn selection(self: Snapshot, arena: std.mem.Allocator) !catalog.Selection {
        const model = if (self.view == .discovery and self.view.discovery == .model) self.view.discovery.model else null;
        var providers: std.ArrayList([]const u8) = .empty;
        if (model == null) for (self.entries) |entry| {
            if (entry.list == .live or entry.exact != null) continue;
            const provider = entry.catalog_provider orelse continue;
            if (!includes(providers.items, provider)) try providers.append(arena, provider);
        };
        std.mem.sort([]const u8, providers.items, {}, providerLess);
        var keys: std.ArrayList(catalog.Key) = .empty;
        for (self.entries) |entry| {
            const provider = entry.catalog_provider orelse continue;
            if (includes(providers.items, provider)) continue;
            if (model) |id| {
                if (entry.list != .live) try keys.append(arena, .{ .provider = provider, .id = id });
            } else {
                var ids = model_list.Iterator.init(entry, &.{});
                while (ids.next()) |id| try keys.append(arena, .{ .provider = provider, .id = id });
            }
        }
        std.mem.sort(catalog.Key, keys.items, {}, catalog.Key.lessThan);
        var count: usize = 0;
        for (keys.items) |key| {
            if (count != 0 and !catalog.Key.lessThan({}, keys.items[count - 1], key)) continue;
            keys.items[count] = key;
            count += 1;
        }
        return .{ .providers = providers.items, .keys = keys.items[0..count] };
    }

    fn includes(providers: []const []const u8, provider: []const u8) bool {
        for (providers) |one| if (std.mem.eql(u8, one, provider)) return true;
        return false;
    }

    fn providerLess(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    pub fn manualBytes(self: Snapshot) usize {
        var extra: usize = 0;
        for (self.entries) |entry| extra += entry.manualBytes();
        return extra;
    }

    pub fn write(self: Snapshot, out: *std.Io.Writer, facts: []const catalog.Entry, refusals: anytype) !Observation {
        if (!self.observation.listed()) return self.observation;
        switch (self.view) {
            .status => {},
            .providers, .resolve => try model_list.writeProviders(out, facts, self.entries, refusals),
            .discovery => |query| try self.writeDiscovery(out, facts, refusals, query),
        }
        return self.observation;
    }

    fn availability(entry: model_list.Entry) Availability {
        return .{ .connection = entry.provider, .source = @as(model_list.Source, entry.list), .refresh = entry.refresh };
    }

    pub fn observeModel(self: Snapshot, facts: []const catalog.Entry, refusals: anytype, out: *[connection.max_served]Availability) []const Availability {
        const model = self.view.discovery.model;
        for (self.entries, out[0..self.entries.len]) |entry, *row| {
            row.* = availability(entry);
            var ids = model_list.Iterator.init(entry, facts);
            while (ids.next()) |id| {
                if (!std.mem.eql(u8, model, id)) continue;
                row.listed = true;
                break;
            }
            row.refused = refusals.modelRefused(entry.provider, model);
        }
        return out[0..self.entries.len];
    }

    fn configured(self: Snapshot, name: connection.Name) bool {
        for (self.connections) |*entry| if (entry.value.name.eql(name)) return true;
        return false;
    }

    fn writeDiscovery(self: Snapshot, out: *std.Io.Writer, facts: []const catalog.Entry, refusals: anytype, query: Query) !void {
        try out.writeAll("\"configured_connections\":[");
        var first = true;
        for (self.connections) |*entry| try writeName(out, &first, entry.value.name);
        for (self.names) |name| if (!self.configured(name)) try writeName(out, &first, name);
        try out.writeAll("],\"connections\":[");
        switch (query) {
            .connection => |name| {
                if (self.entries.len != 0 or self.configured(name)) {
                    const row: Availability = if (self.entries.len != 0) availability(self.entries[0]) else .{ .connection = name, .source = null, .refresh = .unknown };
                    try writeAvailability(out, row);
                    try out.writeAll(",\"models\":[");
                    if (self.entries.len != 0) try model_list.writeModels(out, facts, self.entries[0], refusals);
                    try out.writeAll("]}");
                }
            },
            .model => {
                var rows: [connection.max_served]Availability = undefined;
                for (self.observeModel(facts, refusals, &rows), 0..) |row, index| {
                    if (index != 0) try out.writeByte(',');
                    try writeAvailability(out, row);
                    try out.print(",\"listed\":{},\"refused\":{},\"confirmed\":{}}}", .{ row.listed, row.refused, row.confirmed() });
                }
            },
        }
        try out.writeByte(']');
    }
};

fn testWrite(self: *Self, out: *std.Io.Writer, facts: []const catalog.Entry, refusals: anytype, view: View) !Observation {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const snapshot = try self.capture(arena.allocator(), view);
    return snapshot.write(out, facts, refusals);
}

fn writeName(out: *std.Io.Writer, first: *bool, name: connection.Name) !void {
    if (!first.*) try out.writeByte(',');
    first.* = false;
    try std.json.Stringify.encodeJsonString(name.slice(), .{}, out);
}

fn writeAvailability(out: *std.Io.Writer, row: Availability) !void {
    try out.print("{{\"connection\":\"{s}\",\"active\":{},\"source\":", .{ row.connection.slice(), row.source != null });
    if (row.source) |source| try out.print("\"{s}\"", .{@tagName(source)}) else try out.writeAll("null");
    try out.print(",\"refresh_status\":\"{s}\",\"refresh_cause\":\"{s}\"", .{ @tagName(row.refresh.status()), @tagName(row.refresh.cause()) });
}

pub fn takeWork(self: *Self) ?bool {
    if (!self.asked.swap(false, .acq_rel)) return null;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.catalog_check.start();
}

test "EXR-100 each connection's model list is published and rendered on its own" {
    const codex = provider_route.nameOf(.codex);
    const openai = provider_route.nameOf(.openai);
    const chatgpt = provider_route.nameOf(.chatgpt);
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    var served: providers_module.Providers = .{};
    served.table.set(codex, .{ .formats = .testingResponses(providers_module.endpoint(.codex)), .credential = .{ .chatgpt_device = .{ .path = "/c" } } }) catch unreachable;
    served.table.set(openai, .{ .formats = .testingResponses(providers_module.endpoint(.openai)), .credential = .{ .key_file = .{ .key = "sk-test" } }, .list = .openai }) catch unreachable;
    served.table.set(chatgpt, .{ .formats = .testingResponses(providers_module.endpoint(.chatgpt)), .credential = .{ .chatgpt_plan = .{ .path = "/p" } }, .list = .chatgpt_plan }) catch unreachable;
    served.table.set(alpha, .{ .formats = .testingResponses("https://alpha.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-alpha" } }, .list = .openai }) catch unreachable;
    served.table.set(beta, .{ .formats = .testingResponses("https://beta.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-beta" } } }) catch unreachable;
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    const facts: []const catalog.Entry = &.{.{ .id = "gpt-6-sol", .context_window = null, .efforts = .{}, .provider = "openai" }};
    var bytes: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    _ = try lists.testWrite(&out, facts, model_list.unrefused, .{ .providers = null });
    const sol: []const ExpectedModel = &.{.{ .id = "gpt-6-sol", .known = true }};
    try expectLists(out.buffered(), &.{
        .{ .name = "codex", .source = .catalog, .models = sol },
        .{ .name = "openai", .source = .pending, .models = sol },
        .{ .name = "chatgpt", .source = .pending, .models = sol },
        .{ .name = "alpha", .source = .pending, .owner = null },
        .{ .name = "beta", .source = .catalog, .owner = null },
    });
    lists.publishGeneration(chatgpt, null, "{\"models\":[{\"slug\":\"gpt-6-terra\",\"visibility\":\"list\"},{\"slug\":\"secret\",\"visibility\":\"hide\"},{\"slug\":\"gpt-6-sol\",\"visibility\":\"list\"}]}");
    lists.publishGeneration(openai, null, error.ListingRefused);
    lists.publishGeneration(alpha, null, "{\"data\":[{\"id\":\"gpt-6-sol\"},{\"id\":\"alpha-only\"}]}");
    out = std.Io.Writer.fixed(&bytes);
    _ = try lists.testWrite(&out, facts, model_list.unrefused, .{ .providers = null });
    try expectLists(out.buffered(), &.{
        .{ .name = "codex", .source = .catalog, .models = sol },
        .{ .name = "openai", .source = .catalog_fallback, .models = sol },
        .{ .name = "chatgpt", .source = .live, .models = &.{ .{ .id = "gpt-6-terra" }, sol[0] } },
        .{ .name = "alpha", .source = .live, .owner = null, .models = &.{ .{ .id = "gpt-6-sol" }, .{ .id = "alpha-only" } } },
        .{ .name = "beta", .source = .catalog, .owner = null },
    });
    lists.publishGeneration(chatgpt, null, "{\"data\":[{\"id\":\"gpt-6-luna\"}]}");
    try std.testing.expectEqualStrings("gpt-6-terra\ngpt-6-sol\n", lists.live.get(chatgpt).?.live.bytes);
    lists.publishGeneration(openai, null, "{\"data\":[{\"id\":\"gpt-6-luna\"}]}");
    lists.publishGeneration(openai, null, "{\"data\":[{\"id\":\"gpt-6-mare\"}]}");
    try std.testing.expectEqualStrings("gpt-6-mare\n", lists.live.get(openai).?.live.bytes);
    try std.testing.expect(lists.live.get(codex) == null);
    try std.testing.expect(lists.live.get(beta) == null);
    try std.testing.expectEqualStrings("gpt-6-sol\nalpha-only\n", lists.live.get(alpha).?.live.bytes);
}

test "EXR-100 a request schedules the available lists and one shared validation" {
    var lists: Self = .init(std.testing.io, std.testing.allocator, &providers_module.none);
    defer lists.deinit();
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    try std.testing.expect(!lists.request(.{ .manual = connection.Name.parse("absent").? }).wake);
    try std.testing.expect(lists.request(.startup).wake);
    try std.testing.expect(!lists.request(.use).wake);
    try std.testing.expectEqual(.pending, (try lists.capture(alloc, .status)).catalog_status);
    try std.testing.expectEqual(@as(?bool, true), lists.takeWork());
    try std.testing.expect(!lists.request(.{ .manual = null }).wake);
    lists.finish(.{ .catalog = .validated });
    try std.testing.expectEqual(.validated, (try lists.capture(alloc, .status)).catalog_status);
    try std.testing.expect(!lists.request(.list).wake);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    try std.testing.expect(lists.request(.{ .manual = null }).wake);
    try std.testing.expectEqual(@as(?bool, true), lists.takeWork());
    lists.finish(.{ .catalog = .failed });
    try std.testing.expectEqual(.failed, (try lists.capture(alloc, .status)).catalog_status);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
}

test "an explicit connection check joins the shared validation without conflating their results" {
    const name = connection.Name.parse("work").?;
    var served: providers_module.Providers = .{};
    try served.table.set(name, .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    const intent: Request = .{ .manual = name };
    const receipt = lists.request(intent);
    try std.testing.expect(receipt.wake);
    try std.testing.expectEqual(receipt.generation, lists.request(intent).generation);
    try std.testing.expectEqual(@as(?bool, true), lists.takeWork());
    const generation = lists.startRefresh(name).?;
    try std.testing.expectEqual(receipt.generation.?, generation);
    lists.finish(.{ .live = .{ .name = name, .generation = generation, .body = error.ListingRefused } });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const view: View = .{ .providers = .{ .name = name, .generation = generation } };
    const pending = try lists.capture(arena.allocator(), view);
    try std.testing.expect(pending.observation == .failed);
    try std.testing.expectEqual(.pending, pending.catalog_status);
    lists.finish(.{ .catalog = .validated });
    const settled = try lists.capture(arena.allocator(), view);
    try std.testing.expectEqual(pending.observation, settled.observation);
    try std.testing.expectEqual(.validated, settled.catalog_status);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
}

test "refresh requests coalesce per connection without affecting another" {
    const a = connection.Name.parse("alpha").?;
    const b = connection.Name.parse("beta").?;
    var served: providers_module.Providers = .{};
    for ([_]connection.Name{ a, b }) |name| try served.table.set(name, .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    const catalog_only = connection.Name.parse("catalog-only").?;
    try served.table.set(catalog_only, .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .{ .key_file = .{ .key = "synthetic" } } });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    try std.testing.expectEqual(@as(?u64, 1), lists.request(.{ .live = catalog_only }).generation);
    var unlisted_bytes: [512]u8 = undefined;
    var unlisted_out = std.Io.Writer.fixed(&unlisted_bytes);
    try std.testing.expectEqual(Observation.unlisted, try lists.testWrite(&unlisted_out, &.{}, model_list.unrefused, .{ .providers = .{ .name = catalog_only, .generation = 1 } }));
    try std.testing.expect(std.mem.indexOf(u8, unlisted_out.buffered(), "\"catalog-only\"") != null);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    try std.testing.expectEqual(@as(?u64, 1), lists.request(.{ .live = a }).generation);
    try std.testing.expectEqual(@as(?u64, 1), lists.request(.{ .live = a }).generation);
    try std.testing.expectEqual(@as(?u64, 1), lists.startRefresh(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(.{ .live = a }).generation);
    var other_bytes: [4096]u8 = undefined;
    var other_out = std.Io.Writer.fixed(&other_bytes);
    try std.testing.expectEqual(Observation.unknown, try lists.testWrite(&other_out, &.{}, model_list.unrefused, .{ .providers = .{ .name = b, .generation = 0 } }));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(.{ .live = b }).generation);
    try std.testing.expectEqual(@as(?u64, null), lists.startRefresh(a));
    lists.publishGeneration(a, 1, "{\"data\":[{\"id\":\"old\"}]}");
    try std.testing.expectEqual(Observation.succeeded, try lists.testWrite(&other_out, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = 1 } }));
    try std.testing.expectEqual(@as(?u64, 2), lists.request(.{ .live = a }).generation);
    try std.testing.expectEqual(@as(?u64, 2), lists.startRefresh(a));
    lists.publishGeneration(a, 2, error.ListingRefused);
    try std.testing.expectEqual(Observation{ .failed = .refused }, try lists.testWrite(&other_out, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = 2 } }));
    try std.testing.expectEqualStrings("old\n", lists.live.get(a).?.live.bytes);
    try std.testing.expectEqual(@as(?u64, 3), lists.request(.{ .live = a }).generation);
    try std.testing.expectEqual(@as(?u64, 3), lists.startRefresh(a));
    lists.publishGeneration(a, 2, "{\"data\":[{\"id\":\"stale\"}]}");
    try std.testing.expectEqualStrings("old\n", lists.live.get(a).?.live.bytes);
    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.testing.expectEqual(Observation.superseded, try lists.testWrite(&writer, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = 2 } }));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqual(Observation.pending, try lists.testWrite(&writer, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = 3 } }));
    lists.publishGeneration(a, 3, "{\"data\":[{\"id\":\"fresh\"}]}");
    try std.testing.expectEqual(Observation.succeeded, try lists.testWrite(&writer, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = 3 } }));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "fresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "stale") == null);
}

test "picker efforts follow the assigned format of the requested model" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const document =
        \\{"name":"gateway","label":"Gateway","base_url":"https://gateway.example/v1",
        \\ "credential":{"kind":"key","source":{"kind":"saved"},"placement":"bearer"},"headers":[],"refusals":[],
        \\ "formats":[{"family":"responses","dialect":"openai-responses/3","web_search":true},
        \\            {"family":"messages","dialect":"anthropic-messages/1","web_search":false}],
        \\ "assign":[{"models":"all","family":"messages"}],"models":{"list":"catalog"}}
    ;
    var policy = (try connection.parse(arena.allocator(), document, @import("provider.zig").hostField)).ok;
    var route: providers_module.Served = .{ .formats = .{}, .policy = &policy, .credential = .{ .key_file = .{ .key = "test" } } };
    var urls: [2][256]u8 = undefined;
    for (policy.formats, &urls) |format, *url| route.formats.put(try connection.resolveEndpoint(&policy, format, url));
    var served: providers_module.Providers = .{};
    try served.table.set(policy.name, route);
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    for ([_]bool{ false, true }) |persistent| {
        if (persistent) policy.assign = &.{};
        var bytes: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        _ = try lists.testWrite(&out, &.{}, model_list.unrefused, .{ .resolve = .{ .name = policy.name, .id = catalog.persistent_reasoning_ids[0] } });
        const reply = try std.json.parseFromSliceLeaky([]const model_list.ProviderReply, arena.allocator(), out.buffered(), .{});
        try std.testing.expectEqual(persistent, std.mem.indexOfScalar(catalog.ReasoningEffort, reply[0].models[0].efforts, .persistent) != null);
    }
}

test "each connection filters every list source and observed refresh by its own model patterns" {
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    const base = connection.Connection{
        .name = alpha,
        .label = "Alpha",
        .base_url = "https://alpha.example/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/2", .web_search = false }},
        .assign = &.{},
        .models = .{ .list = .catalog, .catalog_provider = "openai", .allow = &.{"shared*"} },
    };
    var other = base;
    other.name = beta;
    other.models = .{ .list = .openai, .catalog_provider = "openai", .allow = &.{ "shared*", "unknown*" } };
    var served: providers_module.Providers = .{};
    try served.table.set(alpha, .{ .formats = .testingResponses("https://alpha.example/v1/responses"), .credential = .{ .key_file = .{ .key = "test" } }, .policy = &base });
    try served.table.set(beta, .{ .formats = .testingResponses("https://beta.example/v1/responses"), .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai, .policy = &other });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    const facts: []const @import("model_catalog.zig").Entry = &.{
        .{ .id = "denied", .context_window = null, .efforts = .{}, .provider = "openai" },
        .{ .id = "shared", .context_window = null, .efforts = .{}, .provider = "openai" },
    };
    var buffer: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    _ = try lists.testWrite(&out, facts, model_list.unrefused, .{ .providers = null });
    const shared: ExpectedModel = .{ .id = "shared", .known = true };
    const first: ExpectedList = .{ .name = "alpha", .source = .catalog, .models = &.{shared} };
    try expectLists(out.buffered(), &.{ first, .{ .name = "beta", .source = .pending, .models = &.{shared} } });
    lists.publishGeneration(beta, null, error.ListingRefused);
    out = std.Io.Writer.fixed(&buffer);
    _ = try lists.testWrite(&out, facts, model_list.unrefused, .{ .providers = null });
    try expectLists(out.buffered(), &.{ first, .{ .name = "beta", .source = .catalog_fallback, .models = &.{shared} } });
    const generation = lists.request(.{ .live = beta }).generation.?;
    _ = lists.startRefresh(beta).?;
    lists.publishGeneration(beta, generation, "{\"data\":[{\"id\":\"denied\"},{\"id\":\"unknown-model\"},{\"id\":\"shared\"}]}");
    out = std.Io.Writer.fixed(&buffer);
    try std.testing.expectEqual(Observation.succeeded, try lists.testWrite(&out, facts, model_list.unrefused, .{ .providers = .{ .name = beta, .generation = generation } }));
    try expectLists(out.buffered(), &.{ first, .{ .name = "beta", .source = .live, .models = &.{ .{ .id = "unknown-model" }, shared } } });
    for ([_]connection.Name{ alpha, beta }, [_]model_list.Source{ .catalog, .live }) |name, source| {
        for ([_][]const u8{ "denied", "shared" }, [_]bool{ false, true }) |id, allowed| {
            out = std.Io.Writer.fixed(&buffer);
            _ = try lists.testWrite(&out, facts, model_list.unrefused, .{ .resolve = .{ .name = name, .id = id } });
            try expectLists(out.buffered(), &.{.{ .name = name.slice(), .source = source, .models = if (allowed) &.{shared} else &.{} }});
        }
    }
}

test "a failed listing tells the person why, one cause per failure and none after success" {
    const a = connection.Name.parse("alpha").?;
    var served: providers_module.Providers = .{};
    try served.table.set(a, .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    const Case = struct { err: anyerror, cause: protocol.ModelRefreshCause };
    const cases = [_]Case{
        .{ .err = error.ListingTransportFailed, .cause = .no_answer },
        .{ .err = error.ListingUnavailable, .cause = .no_answer },
        .{ .err = error.ListingUnauthorized, .cause = .unauthorized },
        .{ .err = error.ListingNotFound, .cause = .not_found },
        .{ .err = error.ListingRefused, .cause = .refused },
        .{ .err = error.InvalidModelList, .cause = .unreadable },
    };
    var generation: u64 = 0;
    var bytes: [256]u8 = undefined;
    for (cases) |case| {
        generation = lists.request(.{ .live = a }).generation.?;
        try std.testing.expectEqual(generation, lists.startRefresh(a).?);
        lists.publishGeneration(a, generation, case.err);
        var out = std.Io.Writer.fixed(&bytes);
        const seen = try lists.testWrite(&out, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = generation } });
        try std.testing.expectEqual(Observation{ .failed = case.cause }, seen);
    }
    generation = lists.request(.{ .live = a }).generation.?;
    try std.testing.expectEqual(generation, lists.startRefresh(a).?);
    lists.publishGeneration(a, generation, "{\"data\":[{\"id\":\"m\"}]}");
    var out = std.Io.Writer.fixed(&bytes);
    try std.testing.expectEqual(Observation.succeeded, try lists.testWrite(&out, &.{}, model_list.unrefused, .{ .providers = .{ .name = a, .generation = generation } }));
}

test "discovery reports model availability per active connection and names inactive configurations" {
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    const inactive = connection.Name.parse("offline").?;
    var served: providers_module.Providers = .{};
    const config: providers_module.Served = .{ .formats = .testingResponses("https://example.com/v1/responses"), .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai };
    try served.table.set(alpha, config);
    try served.table.set(beta, config);
    served.configured = &.{.{ .value = .{ .name = inactive, .label = "", .base_url = "https://offline.example/v1", .credential = .none, .headers = &.{}, .refusals = &.{}, .formats = &.{}, .assign = &.{}, .models = .{ .list = .catalog, .allow = null } }, .document = .empty }};
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    lists.publishGeneration(alpha, null, "{\"data\":[{\"id\":\"gpt-6.2-sol\"}]}");
    lists.publishGeneration(beta, null, "{\"data\":[{\"id\":\"gpt-6.2-astra\"}]}");
    _ = lists.request(.{ .live = alpha });
    const generation = lists.startRefresh(alpha).?;
    lists.publishGeneration(alpha, generation, error.ListingRefused);
    const refusals = struct {
        pub fn modelRefused(_: @This(), name: connection.Name, _: []const u8) bool {
            return std.mem.eql(u8, name.slice(), "alpha");
        }
    }{};
    var buffer: [connection.max_served]Availability = undefined;
    const model = "gpt-6.2-sol";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const view: View = .{ .discovery = .{ .model = model } };
    const first = try lists.capture(arena.allocator(), view);
    try std.testing.expectEqual(0, (try first.selection(arena.allocator())).keys.len);
    const rows = first.observeModel(&.{}, refusals, &buffer);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(Availability{ .connection = alpha, .listed = true, .refused = true, .source = .live, .refresh = .{ .failed = .refused } }, rows[0]);
    try std.testing.expect(!rows[0].confirmed() and !rows[1].confirmed() and !rows[1].listed and !rows[1].refused);
    _ = lists.request(.{ .live = alpha });
    const pending = (try lists.capture(arena.allocator(), view)).observeModel(&.{}, model_list.unrefused, &buffer)[0];
    try std.testing.expect(pending.listed and pending.refresh == .pending and !pending.confirmed());
    const next_generation = lists.startRefresh(alpha).?;
    lists.publishGeneration(alpha, next_generation, "{\"data\":[{\"id\":\"gpt-6.2-sol\"}]}");
    const verified = (try lists.capture(arena.allocator(), view)).observeModel(&.{}, model_list.unrefused, &buffer)[0];
    try std.testing.expect(verified.confirmed());
    const refused = (try lists.capture(arena.allocator(), view)).observeModel(&.{}, refusals, &buffer)[0];
    try std.testing.expect(refused.listed and refused.refused and !refused.confirmed());
    var bytes: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    _ = try lists.testWrite(&out, &.{}, refusals, .{ .discovery = .{ .connection = inactive } });
    try std.testing.expectEqualStrings("\"configured_connections\":[\"offline\",\"alpha\",\"beta\"],\"connections\":[{\"connection\":\"offline\",\"active\":false,\"source\":null,\"refresh_status\":\"unknown\",\"refresh_cause\":\"none\",\"models\":[]}]", out.buffered());
}

const ExpectedModel = struct { id: []const u8, known: bool = false };
const ExpectedList = struct { name: []const u8, source: model_list.Source, owner: ?[]const u8 = "openai", models: []const ExpectedModel = &.{} };

fn expectLists(body: []const u8, expected: []const ExpectedList) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lists = try std.json.parseFromSliceLeaky([]const model_list.ProviderReply, arena.allocator(), body, .{});
    try std.testing.expectEqual(expected.len, lists.len);
    for (expected, lists) |want, list| {
        try std.testing.expectEqualStrings(want.name, list.connection);
        try std.testing.expectEqual(want.source, list.source);
        try std.testing.expectEqualDeep(want.owner, list.catalog_provider);
        try std.testing.expectEqual(want.models.len, list.models.len);
        for (want.models, list.models) |model, got| {
            try std.testing.expectEqualStrings(model.id, got.id);
            try std.testing.expectEqual(model.known, got.known);
            try std.testing.expectEqual(0, got.refused.len);
            try std.testing.expectEqual(null, got.context_window);
        }
    }
}

test "an unmapped gateway named openai lists literal choices until the first live success" {
    const name = provider_route.nameOf(.openai);
    const policy: connection.Connection = .{
        .name = name,
        .label = "Gateway",
        .base_url = "https://gateway.example/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/2", .web_search = false }},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{ "one", "one", "bad id", "family-*", "two" } },
    };
    var served: providers_module.Providers = .{};
    try served.table.set(name, .{ .formats = .testingResponses("https://gateway.example/v1/responses"), .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai, .policy = &policy });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var buf: [2048]u8 = undefined;
    for ([_]model_list.Source{ .pending, .catalog_fallback, .live }) |source| {
        switch (source) {
            .pending => {},
            .catalog_fallback => lists.publishGeneration(name, null, error.ListingRefused),
            .live => {
                const generation = lists.request(.{ .live = name }).generation.?;
                try std.testing.expectEqual(generation, lists.startRefresh(name).?);
                lists.publishGeneration(name, generation, "{\"data\":[]}");
            },
            .catalog => unreachable,
        }
        const snapshot = try lists.capture(arena.allocator(), .{ .providers = null });
        const selection = try snapshot.selection(arena.allocator());
        try std.testing.expectEqual(0, selection.providers.len + selection.keys.len);
        var writer = std.Io.Writer.fixed(&buf);
        _ = try snapshot.write(&writer, catalog.shipped, model_list.unrefused);
        try expectLists(writer.buffered(), &.{.{
            .name = "openai",
            .owner = null,
            .source = source,
            .models = if (source == .live) &.{} else &.{ .{ .id = "one" }, .{ .id = "two" } },
        }});
    }
}

test "a snapshot owns the original live list, reads exact keys once, and excludes pending tickets" {
    const name = provider_route.nameOf(.openai);
    var served: providers_module.Providers = .{};
    try served.table.set(name, .{ .formats = .testingResponses(providers_module.endpoint(.openai)), .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const view: View = .{ .providers = null };
    const initial = try lists.capture(a, view);
    try std.testing.expectEqualStrings("openai", (try initial.selection(a)).providers[0]);
    const single = try lists.capture(a, .{ .discovery = .{ .model = "m" } });
    const requested = try single.selection(a);
    try std.testing.expectEqual(0, requested.providers.len);
    try std.testing.expectEqual(1, requested.keys.len);
    try std.testing.expectEqualStrings("m", requested.keys[0].id);
    lists.publishGeneration(name, null, "{\"data\":[{\"id\":\"z\"},{\"id\":\"a\"},{\"id\":\"z\"}]}");
    const old = try lists.capture(a, view);
    const generation = lists.request(.{ .live = name }).generation.?;
    const pending = try lists.capture(a, .{ .providers = .{ .name = name, .generation = generation } });
    try std.testing.expectEqual(0, pending.entries.len);
    try std.testing.expectEqual(Observation.pending, pending.observation);
    _ = lists.startRefresh(name).?;
    lists.publishGeneration(name, generation, "{\"data\":[]}");
    const empty = try lists.capture(a, view);
    const none = try empty.selection(a);
    try std.testing.expectEqual(0, none.providers.len + none.keys.len);
    try std.testing.expectEqualStrings("", empty.entries[0].list.live.bytes);
    try std.testing.expectEqualStrings("z\na\nz\n", old.entries[0].list.live.bytes);
    const exact = try old.selection(a);
    try std.testing.expectEqual(0, exact.providers.len);
    try std.testing.expectEqual(2, exact.keys.len);
    try std.testing.expectEqualStrings("a", exact.keys[0].id);
    try std.testing.expectEqualStrings("z", exact.keys[1].id);
}

test "a passive exact lookup selects one key and leaves live membership unchanged" {
    const name = provider_route.nameOf(.openai);
    var served: providers_module.Providers = .{};
    try served.table.set(name, .{ .formats = .testingResponses(providers_module.endpoint(.openai)), .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served);
    defer lists.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |live| {
        if (live) lists.publishGeneration(name, null, "{\"data\":[{\"id\":\"visible\"}]}");
        for ([_][]const u8{ "gpt-4.1", "not-shipped" }) |id| {
            const exact = try lists.capture(a, .{ .resolve = .{ .name = name, .id = id } });
            const need = try exact.selection(a);
            try std.testing.expectEqual(0, need.providers.len);
            try std.testing.expectEqual(1, need.keys.len);
            try std.testing.expectEqualStrings("openai", need.keys[0].provider);
            try std.testing.expectEqualStrings(id, need.keys[0].id);
            try std.testing.expect(lists.takeWork() == null);
        }
    }
    const unchanged = try lists.capture(a, .{ .providers = null });
    try std.testing.expectEqualStrings("visible\n", unchanged.entries[0].list.live.bytes);
}
