const std = @import("std");
const provider_route = @import("provider_route.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const model_list = @import("model_list.zig");
const providers_module = @import("providers.zig");
const protocol = @import("protocol.zig");
const stderr = @import("stderr.zig");
const Self = @This();

io: std.Io = undefined,
allocator: std.mem.Allocator = undefined,
providers: *const providers_module.Providers = &providers_module.none,
connections: []const connection.Connections.Entry = &.{},
mutex: std.Io.Mutex = .init,
live: connection_names.NameArray(model_list.List) = .{},
asked: std.atomic.Value(bool) = .init(false),
catalog_asked: std.atomic.Value(bool) = .init(false),
refreshes: connection_names.NameArray(Refresh) = .{},

const Refresh = @import("listing_refresh.zig").Refresh;

pub fn request(self: *Self, selected: ?connection.Name) ?u64 {
    const name = selected orelse {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.refreshes.names[0..self.refreshes.len], self.refreshes.values[0..self.refreshes.len]) |each, *refresh| {
            if (self.live.find(each) == null) continue;
            _ = refresh.ask(true);
        }
        self.catalog_asked.store(true, .release);
        self.asked.store(true, .release);
        return null;
    };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const refresh = self.refreshes.findMut(name) orelse return null;
    const listed = self.live.find(name) != null;
    const generation = refresh.ask(listed);
    if (listed) self.asked.store(true, .release);
    return generation;
}

pub fn startRefresh(self: *Self, name: connection.Name) ?u64 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const refresh = self.refreshes.findMut(name) orelse return null;
    return refresh.start();
}

pub fn init(io: std.Io, allocator: std.mem.Allocator, providers: *const providers_module.Providers, connections: []const connection.Connections.Entry) Self {
    var lists: Self = .{ .io = io, .allocator = allocator, .providers = providers, .connections = connections };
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

pub fn publishGeneration(self: *Self, name: connection.Name, generation: ?u64, body: anyerror![]const u8) void {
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

pub const Observation = @import("model_observation.zig").Observation;

pub const Selector = struct { name: connection.Name, generation: u64 };
pub fn render(self: *Self, out: *std.Io.Writer, facts: []const @import("model_catalog.zig").Entry, refusals: anytype, selector: ?Selector) !Observation {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const selected = selector orelse {
        try self.renderLocked(out, facts, refusals);
        return .succeeded;
    };
    const refresh = self.refreshes.get(selected.name) orelse return .unknown;
    const result = refresh.observe(selected.generation);
    if (result.listed()) try self.renderLocked(out, facts, refusals);
    return result;
}

noinline fn keep(allocator: std.mem.Allocator, listing: providers_module.Listing, body: anyerror![]const u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const ids = try arena.allocator().create(model_list.IdBuffer);
    const parsed = try listing.parse(arena.allocator(), try body, ids);
    return allocator.dupe(u8, parsed.bytes);
}

fn renderLocked(self: *Self, out: *std.Io.Writer, facts: []const @import("model_catalog.zig").Entry, refusals: anytype) !void {
    var entries: [connection.max_served]model_list.Entry = undefined;
    for (self.providers.table.names[0..self.providers.table.len], entries[0..self.providers.table.len]) |name, *entry| {
        entry.* = self.entryLocked(name);
    }
    try model_list.writeProviders(out, facts, entries[0..self.providers.table.len], refusals);
}

fn entryLocked(self: *Self, name: connection.Name) model_list.Entry {
    return .{ .provider = name, .list = self.live.get(name) orelse .catalog, .policy = self.configuredConnection(name) };
}

fn configuredConnection(self: *const Self, name: connection.Name) ?*const connection.Connection {
    for (self.connections) |*entry| if (entry.value.name.eql(name)) return &entry.value;
    return null;
}

pub const ConnectionStatus = enum { served, configured_unavailable, unknown };

pub fn connectionStatus(self: *const Self, name: connection.Name) ConnectionStatus {
    if (self.providers.get(name) != null) return .served;
    if (self.configuredConnection(name) != null) return .configured_unavailable;
    return .unknown;
}

pub const Query = union(enum) { connection: connection.Name, model: []const u8 };

pub const Availability = struct {
    connection: connection.Name,
    source: ?model_list.Source,
    refresh: Observation,
    listed: bool = false,
    refused: bool = false,

    pub fn confirmed(self: Availability) bool {
        return self.listed and !self.refused and self.source == .live and self.refresh == .succeeded;
    }
};

fn availabilityLocked(self: *Self, name: connection.Name, entry: ?model_list.Entry) Availability {
    return .{
        .connection = name,
        .source = if (entry) |value| @as(model_list.Source, value.list) else null,
        .refresh = if (self.refreshes.find(name)) |refresh| refresh.observe(refresh.generation) else .unknown,
    };
}

fn observeModelLocked(self: *Self, facts: []const @import("model_catalog.zig").Entry, refusals: anytype, model: []const u8, out: *[connection.max_served]Availability) []const Availability {
    const names = self.providers.table.names[0..self.providers.table.len];
    for (names, out[0..names.len]) |name, *row| {
        const entry = self.entryLocked(name);
        row.* = self.availabilityLocked(name, entry);
        var ids = model_list.Iterator.init(entry, facts);
        while (ids.next()) |id| {
            if (!std.mem.eql(u8, model, id)) continue;
            row.listed = true;
            break;
        }
        row.refused = refusals.modelRefused(name, model);
    }
    return out[0..names.len];
}

pub fn observeModel(self: *Self, facts: []const @import("model_catalog.zig").Entry, refusals: anytype, model: []const u8, out: *[connection.max_served]Availability) []const Availability {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.observeModelLocked(facts, refusals, model, out);
}

pub fn writeDiscovery(self: *Self, out: *std.Io.Writer, facts: []const @import("model_catalog.zig").Entry, refusals: anytype, query: Query) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try out.writeAll("\"configured_connections\":[");
    var first = true;
    for (self.connections) |*configured_entry| try writeName(out, &first, configured_entry.value.name);
    for (self.providers.table.names[0..self.providers.table.len]) |name| {
        if (self.configuredConnection(name) == null) try writeName(out, &first, name);
    }
    try out.writeAll("],\"connections\":[");
    switch (query) {
        .connection => |name| {
            const entry = if (self.refreshes.find(name) != null) self.entryLocked(name) else null;
            if (self.connectionStatus(name) != .unknown) {
                try writeAvailability(out, self.availabilityLocked(name, entry));
                try out.writeAll(",\"models\":[");
                if (entry) |value| try model_list.writeModels(out, facts, value, refusals);
                try out.writeAll("]}");
            }
        },
        .model => |id| {
            var rows: [connection.max_served]Availability = undefined;
            for (self.observeModelLocked(facts, refusals, id, &rows), 0..) |row, index| {
                if (index != 0) try out.writeByte(',');
                try writeAvailability(out, row);
                try out.print(",\"listed\":{},\"refused\":{},\"confirmed\":{}}}", .{ row.listed, row.refused, row.confirmed() });
            }
        },
    }
    try out.writeByte(']');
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
    return self.catalog_asked.swap(false, .acq_rel);
}

test "EXR-100 each connection's model list is published and rendered on its own" {
    const catalog = @import("model_catalog.zig");
    const codex = provider_route.nameOf(.codex);
    const openai = provider_route.nameOf(.openai);
    const chatgpt = provider_route.nameOf(.chatgpt);
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    var served: providers_module.Providers = .{};
    served.table.set(codex, .{ .endpoint = providers_module.endpoint(.codex), .credential = .{ .chatgpt_device = .{ .path = "/c" } } }) catch unreachable;
    served.table.set(openai, .{ .endpoint = providers_module.endpoint(.openai), .credential = .{ .key_file = .{ .key = "sk-test" } }, .list = .openai }) catch unreachable;
    served.table.set(chatgpt, .{ .endpoint = providers_module.endpoint(.chatgpt), .credential = .{ .chatgpt_plan = .{ .path = "/p" } }, .list = .chatgpt_plan }) catch unreachable;
    served.table.set(alpha, .{ .endpoint = "https://alpha.example/v1/responses", .credential = .{ .key_file = .{ .key = "sk-alpha" } }, .list = .openai }) catch unreachable;
    served.table.set(beta, .{ .endpoint = "https://beta.example/v1/responses", .credential = .{ .key_file = .{ .key = "sk-beta" } } }) catch unreachable;
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served, &.{});
    defer lists.deinit();
    const facts: []const catalog.Entry = &.{.{ .id = "gpt-6-sol", .context_window = null, .efforts = .{}, .openai_listed = true }};
    var bytes: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    _ = try lists.render(&out, facts, model_list.unrefused, null);
    const sol = "\"models\":[{\"id\":\"gpt-6-sol\",\"known\":true,\"refused\":[]}]}";
    try std.testing.expectEqualStrings(
        "[{\"connection\":\"codex\",\"source\":\"catalog\"," ++ sol ++ "," ++
            "{\"connection\":\"openai\",\"source\":\"pending\"," ++ sol ++ "," ++
            "{\"connection\":\"chatgpt\",\"source\":\"pending\"," ++ sol ++ "," ++
            "{\"connection\":\"alpha\",\"source\":\"pending\"," ++ sol ++ "," ++
            "{\"connection\":\"beta\",\"source\":\"catalog\"," ++ sol ++ "]",
        out.buffered(),
    );
    lists.publishGeneration(chatgpt, null, "{\"models\":[{\"slug\":\"gpt-6-terra\",\"visibility\":\"list\"},{\"slug\":\"secret\",\"visibility\":\"hide\"},{\"slug\":\"gpt-6-sol\",\"visibility\":\"list\"}]}");
    lists.publishGeneration(openai, null, error.ListingRefused);
    lists.publishGeneration(alpha, null, "{\"data\":[{\"id\":\"gpt-6-sol\"},{\"id\":\"alpha-only\"}]}");
    out = std.Io.Writer.fixed(&bytes);
    _ = try lists.render(&out, facts, model_list.unrefused, null);
    try std.testing.expectEqualStrings(
        "[{\"connection\":\"codex\",\"source\":\"catalog\"," ++ sol ++ "," ++
            "{\"connection\":\"openai\",\"source\":\"catalog_fallback\"," ++ sol ++ "," ++
            "{\"connection\":\"chatgpt\",\"source\":\"live\",\"models\":[{\"id\":\"gpt-6-terra\",\"known\":false,\"refused\":[]},{\"id\":\"gpt-6-sol\",\"known\":true,\"refused\":[]}]}," ++
            "{\"connection\":\"alpha\",\"source\":\"live\",\"models\":[{\"id\":\"gpt-6-sol\",\"known\":true,\"refused\":[]},{\"id\":\"alpha-only\",\"known\":false,\"refused\":[]}]}," ++
            "{\"connection\":\"beta\",\"source\":\"catalog\"," ++ sol ++ "]",
        out.buffered(),
    );
    lists.publishGeneration(chatgpt, null, "{\"data\":[{\"id\":\"gpt-6-luna\"}]}");
    try std.testing.expectEqualStrings("gpt-6-terra\ngpt-6-sol\n", lists.live.get(chatgpt).?.live.bytes);
    lists.publishGeneration(openai, null, "{\"data\":[{\"id\":\"gpt-6-luna\"}]}");
    lists.publishGeneration(openai, null, "{\"data\":[{\"id\":\"gpt-6-mare\"}]}");
    try std.testing.expectEqualStrings("gpt-6-mare\n", lists.live.get(openai).?.live.bytes);
    try std.testing.expect(lists.live.get(codex) == null);
    try std.testing.expect(lists.live.get(beta) == null);
    try std.testing.expectEqualStrings("gpt-6-sol\nalpha-only\n", lists.live.get(alpha).?.live.bytes);
}

test "EXR-100 model-list asks before one take fold into one true take" {
    var lists: Self = .init(std.testing.io, std.testing.allocator, &providers_module.none, &.{});
    defer lists.deinit();
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    _ = lists.request(null);
    _ = lists.request(null);
    try std.testing.expectEqual(@as(?bool, true), lists.takeWork());
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
}

test "refresh requests coalesce per connection without affecting another" {
    const a = connection.Name.parse("alpha").?;
    const b = connection.Name.parse("beta").?;
    var served: providers_module.Providers = .{};
    for ([_]connection.Name{ a, b }) |name| try served.table.set(name, .{ .endpoint = "https://example.test/v1/responses", .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    const catalog_only = connection.Name.parse("catalog-only").?;
    try served.table.set(catalog_only, .{ .endpoint = "https://example.test/v1/responses", .credential = .{ .key_file = .{ .key = "synthetic" } } });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served, &.{});
    defer lists.deinit();
    try std.testing.expectEqual(@as(?u64, 1), lists.request(catalog_only));
    var unlisted_bytes: [512]u8 = undefined;
    var unlisted_out = std.Io.Writer.fixed(&unlisted_bytes);
    try std.testing.expectEqual(Observation.unlisted, try lists.render(&unlisted_out, &.{}, model_list.unrefused, .{ .name = catalog_only, .generation = 1 }));
    try std.testing.expect(std.mem.indexOf(u8, unlisted_out.buffered(), "\"catalog-only\"") != null);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.startRefresh(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    var other_bytes: [4096]u8 = undefined;
    var other_out = std.Io.Writer.fixed(&other_bytes);
    try std.testing.expectEqual(Observation.unknown, try lists.render(&other_out, &.{}, model_list.unrefused, .{ .name = b, .generation = 0 }));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(b));
    try std.testing.expectEqual(@as(?u64, null), lists.startRefresh(a));
    lists.publishGeneration(a, 1, "{\"data\":[{\"id\":\"old\"}]}");
    try std.testing.expectEqual(Observation.succeeded, try lists.render(&other_out, &.{}, model_list.unrefused, .{ .name = a, .generation = 1 }));
    try std.testing.expectEqual(@as(?u64, 2), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 2), lists.startRefresh(a));
    lists.publishGeneration(a, 2, error.ListingRefused);
    try std.testing.expectEqual(Observation{ .failed = .refused }, try lists.render(&other_out, &.{}, model_list.unrefused, .{ .name = a, .generation = 2 }));
    try std.testing.expectEqualStrings("old\n", lists.live.get(a).?.live.bytes);
    try std.testing.expectEqual(@as(?u64, 3), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 3), lists.startRefresh(a));
    lists.publishGeneration(a, 2, "{\"data\":[{\"id\":\"stale\"}]}");
    try std.testing.expectEqualStrings("old\n", lists.live.get(a).?.live.bytes);
    var buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try std.testing.expectEqual(Observation.superseded, try lists.render(&writer, &.{}, model_list.unrefused, .{ .name = a, .generation = 2 }));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqual(Observation.pending, try lists.render(&writer, &.{}, model_list.unrefused, .{ .name = a, .generation = 3 }));
    lists.publishGeneration(a, 3, "{\"data\":[{\"id\":\"fresh\"}]}");
    try std.testing.expectEqual(Observation.succeeded, try lists.render(&writer, &.{}, model_list.unrefused, .{ .name = a, .generation = 3 }));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "fresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "stale") == null);
}

test "each connection filters every list source and observed refresh by its own model patterns" {
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    var a: connection.Connection = undefined;
    a.name = alpha;
    a.models = .{ .list = .catalog, .allow = &.{"shared*"} };
    var b: connection.Connection = undefined;
    b.name = beta;
    b.models = .{ .list = .openai, .allow = &.{ "shared*", "unknown*" } };
    const configured: []const connection.Connections.Entry = &.{
        .{ .value = a, .document = undefined },
        .{ .value = b, .document = undefined },
    };
    var served: providers_module.Providers = .{};
    try served.table.set(alpha, .{ .endpoint = "https://alpha.example/v1/responses", .credential = .{ .key_file = .{ .key = "test" } } });
    try served.table.set(beta, .{ .endpoint = "https://beta.example/v1/responses", .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served, configured);
    defer lists.deinit();
    const facts: []const @import("model_catalog.zig").Entry = &.{
        .{ .id = "denied", .context_window = null, .efforts = .{}, .openai_listed = true },
        .{ .id = "shared", .context_window = null, .efforts = .{}, .openai_listed = true },
    };
    var buffer: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    _ = try lists.render(&out, facts, model_list.unrefused, null);
    try std.testing.expectEqualStrings("[{\"connection\":\"alpha\",\"source\":\"catalog\",\"models\":[{\"id\":\"shared\",\"known\":true,\"refused\":[]}]},{\"connection\":\"beta\",\"source\":\"pending\",\"models\":[{\"id\":\"shared\",\"known\":true,\"refused\":[]}]}]", out.buffered());
    lists.publishGeneration(beta, null, error.ListingRefused);
    out = std.Io.Writer.fixed(&buffer);
    _ = try lists.render(&out, facts, model_list.unrefused, null);
    try std.testing.expectEqualStrings("[{\"connection\":\"alpha\",\"source\":\"catalog\",\"models\":[{\"id\":\"shared\",\"known\":true,\"refused\":[]}]},{\"connection\":\"beta\",\"source\":\"catalog_fallback\",\"models\":[{\"id\":\"shared\",\"known\":true,\"refused\":[]}]}]", out.buffered());
    const generation = lists.request(beta).?;
    _ = lists.startRefresh(beta).?;
    lists.publishGeneration(beta, generation, "{\"data\":[{\"id\":\"denied\"},{\"id\":\"unknown-model\"},{\"id\":\"shared\"}]}");
    out = std.Io.Writer.fixed(&buffer);
    try std.testing.expectEqual(Observation.succeeded, try lists.render(&out, facts, model_list.unrefused, .{ .name = beta, .generation = generation }));
    try std.testing.expectEqualStrings("[{\"connection\":\"alpha\",\"source\":\"catalog\",\"models\":[{\"id\":\"shared\",\"known\":true,\"refused\":[]}]},{\"connection\":\"beta\",\"source\":\"live\",\"models\":[{\"id\":\"unknown-model\",\"known\":false,\"refused\":[]},{\"id\":\"shared\",\"known\":true,\"refused\":[]}]}]", out.buffered());
}

test "a failed listing tells the person why, one cause per failure and none after success" {
    const a = connection.Name.parse("alpha").?;
    var served: providers_module.Providers = .{};
    try served.table.set(a, .{ .endpoint = "https://example.test/v1/responses", .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served, &.{});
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
        generation = lists.request(a).?;
        try std.testing.expectEqual(generation, lists.startRefresh(a).?);
        lists.publishGeneration(a, generation, case.err);
        var out = std.Io.Writer.fixed(&bytes);
        const seen = try lists.render(&out, &.{}, model_list.unrefused, .{ .name = a, .generation = generation });
        try std.testing.expectEqual(Observation{ .failed = case.cause }, seen);
    }
    generation = lists.request(a).?;
    try std.testing.expectEqual(generation, lists.startRefresh(a).?);
    lists.publishGeneration(a, generation, "{\"data\":[{\"id\":\"m\"}]}");
    var out = std.Io.Writer.fixed(&bytes);
    try std.testing.expectEqual(Observation.succeeded, try lists.render(&out, &.{}, model_list.unrefused, .{ .name = a, .generation = generation }));
}

test "discovery reports model availability per active connection and names inactive configurations" {
    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    const inactive = connection.Name.parse("offline").?;
    var served: providers_module.Providers = .{};
    const config: providers_module.Served = .{ .endpoint = "https://example.com/v1/responses", .credential = .{ .key_file = .{ .key = "test" } }, .list = .openai };
    try served.table.set(alpha, config);
    try served.table.set(beta, config);
    var lists: Self = .init(std.testing.io, std.testing.allocator, &served, &.{.{ .value = .{ .name = inactive, .label = "", .base_url = "https://offline.example/v1", .credential = .none, .headers = &.{}, .refusals = &.{}, .formats = &.{}, .assign = &.{}, .models = .{ .list = .catalog, .allow = null } }, .document = .empty }});
    defer lists.deinit();
    try std.testing.expectEqual(ConnectionStatus.served, lists.connectionStatus(alpha));
    try std.testing.expectEqual(ConnectionStatus.configured_unavailable, lists.connectionStatus(inactive));
    try std.testing.expectEqual(ConnectionStatus.unknown, lists.connectionStatus(connection.Name.parse("openai").?));
    lists.publishGeneration(alpha, null, "{\"data\":[{\"id\":\"gpt-6.2-sol\"}]}");
    lists.publishGeneration(beta, null, "{\"data\":[{\"id\":\"gpt-6.2-astra\"}]}");
    _ = lists.request(alpha);
    const generation = lists.startRefresh(alpha).?;
    lists.publishGeneration(alpha, generation, error.ListingRefused);
    const refusals = struct {
        pub fn modelRefused(_: @This(), name: connection.Name, _: []const u8) bool {
            return std.mem.eql(u8, name.slice(), "alpha");
        }
    }{};
    var buffer: [connection.max_served]Availability = undefined;
    const model = "gpt-6.2-sol";
    const rows = lists.observeModel(&.{}, refusals, model, &buffer);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(Availability{ .connection = alpha, .listed = true, .refused = true, .source = .live, .refresh = .{ .failed = .refused } }, rows[0]);
    try std.testing.expect(!rows[0].confirmed() and !rows[1].confirmed() and !rows[1].listed and !rows[1].refused);
    _ = lists.request(alpha);
    const pending = lists.observeModel(&.{}, model_list.unrefused, model, &buffer)[0];
    try std.testing.expect(pending.listed and pending.refresh == .pending and !pending.confirmed());
    const next_generation = lists.startRefresh(alpha).?;
    lists.publishGeneration(alpha, next_generation, "{\"data\":[{\"id\":\"gpt-6.2-sol\"}]}");
    const verified = lists.observeModel(&.{}, model_list.unrefused, model, &buffer)[0];
    try std.testing.expect(verified.confirmed());
    const refused = lists.observeModel(&.{}, refusals, model, &buffer)[0];
    try std.testing.expect(refused.listed and refused.refused and !refused.confirmed());
    var bytes: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try lists.writeDiscovery(&out, &.{}, refusals, .{ .connection = inactive });
    try std.testing.expectEqualStrings("\"configured_connections\":[\"offline\",\"alpha\",\"beta\"],\"connections\":[{\"connection\":\"offline\",\"active\":false,\"source\":null,\"refresh_status\":\"unknown\",\"refresh_cause\":\"none\",\"models\":[]}]", out.buffered());
}
