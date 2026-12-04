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

pub const Refresh = struct {
    generation: u64 = 0,
    phase: enum { idle, queued, running, succeeded, unlisted, failed } = .idle,
    cause: protocol.ModelRefreshCause = .none,
};

/// The one place a failed listing's error becomes what the person is told.
fn causeOf(err: anyerror) protocol.ModelRefreshCause {
    return switch (err) {
        error.ListingTransportFailed, error.ListingUnavailable => .no_answer,
        error.ListingUnauthorized => .unauthorized,
        error.ListingNotFound => .not_found,
        error.ListingRefused => .refused,
        else => .unreadable,
    };
}

/// Coalesce requests while a connection's discovery is queued or running.
pub fn request(self: *Self, selected: ?connection.Name) ?u64 {
    const name = selected orelse {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.refreshes.names[0..self.refreshes.len], self.refreshes.values[0..self.refreshes.len]) |each, *refresh| {
            if (self.live.find(each) == null) continue;
            switch (refresh.phase) {
                .queued, .running => {},
                .idle, .succeeded, .unlisted, .failed => {
                    refresh.generation +%= 1;
                    if (refresh.generation == 0) refresh.generation = 1;
                    refresh.phase = .queued;
                    refresh.cause = .none;
                },
            }
        }
        self.catalog_asked.store(true, .release);
        self.asked.store(true, .release);
        return null;
    };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const refresh = self.refreshes.findMut(name) orelse return null;
    if (self.live.find(name) == null) {
        refresh.generation +%= 1;
        if (refresh.generation == 0) refresh.generation = 1;
        refresh.phase = .unlisted;
        return refresh.generation;
    }
    switch (refresh.phase) {
        .queued, .running => {},
        .idle, .succeeded, .unlisted, .failed => {
            refresh.generation +%= 1;
            if (refresh.generation == 0) refresh.generation = 1;
            refresh.phase = .queued;
            refresh.cause = .none;
        },
    }
    self.asked.store(true, .release);
    return refresh.generation;
}

pub fn startRefresh(self: *Self, name: connection.Name) ?u64 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const refresh = self.refreshes.findMut(name) orelse return null;
    if (refresh.phase != .queued) return null;
    refresh.phase = .running;
    return refresh.generation;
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
    const bytes = keep(self.allocator, served.list.?, body) catch |err| {
        stderr.print("rui: {s} model list unavailable ({s}); the last available models remain\n", .{ if (served.label.len != 0) served.label else name.slice(), @errorName(err) });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.matches(name, generation)) return;
        if (self.live.findMut(name)) |current| if (current.* == .pending) {
            current.* = .catalog_fallback;
        };
        if (self.refreshes.findMut(name)) |refresh| if (refresh.phase == .running) {
            refresh.phase = .failed;
            refresh.cause = causeOf(err);
        };
        return;
    };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (!self.matches(name, generation)) {
        self.allocator.free(bytes);
        return;
    }
    if (self.live.findMut(name)) |old| switch (old.*) {
        .live => |ids| self.allocator.free(ids.bytes),
        else => {},
    };
    self.live.set(name, .{ .live = .{ .bytes = bytes } }) catch unreachable;
    if (self.refreshes.findMut(name)) |refresh| if (refresh.phase == .running) {
        refresh.phase = .succeeded;
        refresh.cause = .none;
    };
}

fn matches(self: *Self, name: connection.Name, generation: ?u64) bool {
    const refresh = self.refreshes.find(name) orelse return false;
    if (generation) |expected| return refresh.phase == .running and refresh.generation == expected;
    return refresh.phase == .idle;
}

pub const Observation = union(enum) { pending, succeeded, unlisted, failed: protocol.ModelRefreshCause, superseded, unknown };

/// The status and menu are rendered under one lock so the list belongs to the observed generation.
pub const Selector = struct { name: connection.Name, generation: u64 };
pub fn render(self: *Self, out: *std.Io.Writer, facts: []const @import("model_catalog.zig").Entry, refusals: anytype, selector: ?Selector) !Observation {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const selected = selector orelse {
        try self.renderLocked(out, facts, refusals);
        return .succeeded;
    };
    const refresh = self.refreshes.get(selected.name) orelse return .unknown;
    if (selected.generation != refresh.generation) return .superseded;
    const result: Observation = switch (refresh.phase) {
        .idle => .unknown,
        .queued, .running => .pending,
        .succeeded => .succeeded,
        .unlisted => .unlisted,
        .failed => .{ .failed = refresh.cause },
    };
    if (result != .pending and result != .superseded and result != .unknown) try self.renderLocked(out, facts, refusals);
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
        entry.* = .{ .provider = name, .list = self.live.get(name) orelse .catalog };
        for (self.connections) |*configured| {
            if (configured.value.name.eql(name)) {
                entry.policy = &configured.value;
                break;
            }
        }
    }
    try model_list.writeProviders(out, facts, entries[0..self.providers.table.len], refusals);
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
    try std.testing.expectEqual(@as(@FieldType(Refresh, "phase"), .unlisted), lists.refreshes.get(catalog_only).?.phase);
    var unlisted_bytes: [512]u8 = undefined;
    var unlisted_out = std.Io.Writer.fixed(&unlisted_bytes);
    try std.testing.expectEqual(Observation.unlisted, try lists.render(&unlisted_out, &.{}, model_list.unrefused, .{ .name = catalog_only, .generation = 1 }));
    try std.testing.expect(std.mem.indexOf(u8, unlisted_out.buffered(), "\"catalog-only\"") != null);
    try std.testing.expectEqual(@as(?bool, null), lists.takeWork());
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.startRefresh(a));
    try std.testing.expectEqual(@as(?u64, 1), lists.request(a));
    try std.testing.expectEqual(@as(@FieldType(Refresh, "phase"), .idle), lists.refreshes.get(b).?.phase);
    try std.testing.expectEqual(@as(?u64, 1), lists.request(b));
    try std.testing.expectEqual(@as(?u64, null), lists.startRefresh(a));
    lists.publishGeneration(a, 1, "{\"data\":[{\"id\":\"old\"}]}");
    try std.testing.expectEqual(@as(@FieldType(Refresh, "phase"), .succeeded), lists.refreshes.get(a).?.phase);
    try std.testing.expectEqual(@as(?u64, 2), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 2), lists.startRefresh(a));
    lists.publishGeneration(a, 2, error.ListingRefused);
    try std.testing.expectEqual(@as(@FieldType(Refresh, "phase"), .failed), lists.refreshes.get(a).?.phase);
    try std.testing.expectEqualStrings("old\n", lists.live.get(a).?.live.bytes);
    try std.testing.expectEqual(@as(?u64, 3), lists.request(a));
    try std.testing.expectEqual(@as(?u64, 3), lists.startRefresh(a));
    lists.publishGeneration(a, 2, "{\"data\":[{\"id\":\"stale\"}]}");
    try std.testing.expectEqual(@as(@FieldType(Refresh, "phase"), .running), lists.refreshes.get(a).?.phase);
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
