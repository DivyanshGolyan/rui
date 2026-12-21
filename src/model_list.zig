const std = @import("std");
const catalog = @import("model_catalog.zig");
const model_capability = @import("model_capability.zig");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
const model_effort = @import("model_effort.zig");

pub const Read = enum { list, snapshot };
pub const CatalogStatus = @import("model_observation.zig").CatalogStatus;
pub const Source = @import("model_observation.zig").Source;

pub const max_live_models = 512;
pub const max_live_id_bytes = 16 * 1024;
pub const max_response_bytes = 512 * 1024;

pub const IdBuffer = [max_live_id_bytes + max_live_models]u8;

pub const Ids = struct {
    bytes: []const u8,

    pub fn iterator(self: Ids) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, self.bytes, '\n');
    }
};

pub const Kept = struct {
    out: *IdBuffer,
    len: usize = 0,
    count: usize = 0,

    pub fn keep(self: *Kept, id: []const u8) error{ModelListTooLarge}!void {
        if (!model_capability.validModelSyntax(id)) return;
        if (self.count + 1 > max_live_models or self.len - self.count + id.len > max_live_id_bytes) return error.ModelListTooLarge;
        @memcpy(self.out[self.len..][0..id.len], id);
        self.out[self.len + id.len] = '\n';
        self.len += id.len + 1;
        self.count += 1;
    }

    pub fn ids(self: *const Kept) Ids {
        return .{ .bytes = self.out[0..self.len] };
    }
};

pub fn parseOpenAi(scratch: std.mem.Allocator, body: []const u8, out: *IdBuffer) !Ids {
    var scanner: std.json.Scanner = .initCompleteInput(scratch, body);
    var kept: Kept = .{ .out = out };
    var data_seen = false;
    if (try nextToken(&scanner, scratch) != .object_begin) return error.InvalidModelList;
    while (try objectKey(&scanner, scratch)) |key| {
        if (!std.mem.eql(u8, key, "data")) {
            scanner.skipValue() catch return error.InvalidModelList;
            continue;
        }
        data_seen = true;
        if (try nextToken(&scanner, scratch) != .array_begin) return error.InvalidModelList;
        while (true) {
            switch (try nextToken(&scanner, scratch)) {
                .array_end => break,
                .object_begin => {},
                else => return error.InvalidModelList,
            }
            var id: ?[]const u8 = null;
            while (try objectKey(&scanner, scratch)) |member| {
                if (!std.mem.eql(u8, member, "id")) {
                    scanner.skipValue() catch return error.InvalidModelList;
                    continue;
                }
                id = switch (try nextToken(&scanner, scratch)) {
                    .string, .allocated_string => |text| text,
                    else => return error.InvalidModelList,
                };
            }
            try kept.keep(id orelse return error.InvalidModelList);
        }
    }
    if (!data_seen or try nextToken(&scanner, scratch) != .end_of_document) return error.InvalidModelList;
    return kept.ids();
}

pub fn nextToken(scanner: *std.json.Scanner, scratch: std.mem.Allocator) !std.json.Token {
    return scanner.nextAlloc(scratch, .alloc_if_needed) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidModelList,
    };
}

pub fn objectKey(scanner: *std.json.Scanner, scratch: std.mem.Allocator) !?[]const u8 {
    return switch (try nextToken(scanner, scratch)) {
        .object_end => null,
        .string, .allocated_string => |key| key,
        else => error.InvalidModelList,
    };
}

const effort_bytes = blk: {
    var bytes: usize = 0;
    for (std.enums.values(catalog.ReasoningEffort)) |effort| bytes += @tagName(effort).len + 3;
    break :blk bytes;
};
const model_overhead = "{\"id\":\"\",\"known\":false,\"refused\":[\"\"],\"context_window\":4294967295,\"efforts\":[]},".len + connection.max_name_bytes + effort_bytes;
const provider_overhead = ",{\"connection\":\"\",\"source\":\"catalog_fallback\",\"catalog_provider\":\"\",\"models\":[]}".len + connection.max_name_bytes + 2 * catalog.max_provider_bytes;
const provider_count = connection.max_served;

pub fn providersBytes(facts: []const catalog.Entry) usize {
    @setEvalBranchQuota(2_000_000);
    var largest: usize = max_live_models * model_overhead + 2 * max_live_id_bytes;
    var group: usize = 0;
    for (facts, 0..) |row, index| {
        if (index != 0 and !std.mem.eql(u8, row.provider, facts[index - 1].provider)) group = 0;
        group += model_overhead + 2 * row.id.len;
        largest = @max(largest, group);
    }
    return "[]".len + provider_count * (provider_overhead + largest);
}

pub const max_providers_bytes = providersBytes(catalog.shipped);

pub const List = union(Source) {
    catalog,
    pending,
    catalog_fallback,
    live: Ids,
};

pub const Entry = struct {
    provider: connection.Name,
    list: List,
    exact: ?[]const u8 = null,
    catalog_provider: ?[]const u8,
    policy: ?*const connection.Connection = null,
    protocols: provider_route.Protocols = .{},
    refresh: @import("model_observation.zig").Observation = .unknown,

    fn manual(self: Entry) []const []const u8 {
        if (self.exact != null or self.list == .live or self.catalog_provider != null) return &.{};
        const policy = self.policy orelse return &.{};
        return policy.models.allow orelse &.{};
    }

    pub fn manualBytes(self: Entry) usize {
        var bound: usize = 0;
        for (self.manual()) |id| bound += model_overhead + 2 * id.len;
        return bound;
    }
};

pub const Unrefused = struct {
    pub fn modelRefused(_: Unrefused, _: connection.Name, _: []const u8) bool {
        return false;
    }
};
pub const unrefused: Unrefused = .{};

pub fn writeProviders(out: *std.Io.Writer, facts: []const catalog.Entry, entries: []const Entry, refusals: anytype) !void {
    try out.writeByte('[');
    for (entries, 0..) |entry, index| {
        if (index != 0) try out.writeByte(',');
        try out.print("{{\"connection\":\"{s}\",\"source\":\"{s}\",\"catalog_provider\":", .{ entry.provider.slice(), @tagName(entry.list) });
        if (entry.catalog_provider) |key| try std.json.Stringify.encodeJsonString(key, .{}, out) else try out.writeAll("null");
        try out.writeAll(",\"models\":[");
        try writeModels(out, facts, entry, refusals);
        try out.writeAll("]}");
    }
    try out.writeByte(']');
}

pub fn writeModels(out: *std.Io.Writer, facts: []const catalog.Entry, entry: Entry, refusals: anytype) !void {
    var first = true;
    var ids = Iterator.init(entry, facts);
    const scoped = ids.facts;
    while (ids.next()) |id| {
        if (!first) try out.writeByte(',');
        first = false;
        const fact = catalog.find(scoped, id);
        try out.writeAll("{\"id\":");
        try std.json.Stringify.encodeJsonString(id, .{}, out);
        try out.print(",\"known\":{},\"refused\":[", .{fact != null});
        if (refusals.modelRefused(entry.provider, id)) try out.print("\"{s}\"", .{entry.provider.slice()});
        try out.writeAll("],\"context_window\":");
        const window = if (fact) |row| row.context_window else null;
        if (window) |value| try out.print("{d}", .{value}) else try out.writeAll("null");
        try out.writeAll(",\"efforts\":[");
        const offered = model_effort.offered(scoped, entry.protocols, id);
        var efforts = offered.iterator();
        var initial = true;
        while (efforts.next()) |effort| {
            if (!initial) try out.writeByte(',');
            initial = false;
            try out.print("\"{s}\"", .{@tagName(effort)});
        }
        try out.writeAll("]}");
    }
}

pub const Iterator = struct {
    policy: ?*const connection.Connection,
    candidates: ?std.mem.TokenIterator(u8, .scalar),
    facts: []const catalog.Entry,
    manual: []const []const u8,
    at: usize = 0,

    pub fn init(entry: Entry, facts: []const catalog.Entry) Iterator {
        return .{
            .policy = entry.policy,
            .candidates = if (entry.exact) |id| (Ids{ .bytes = id }).iterator() else if (entry.list == .live) entry.list.live.iterator() else null,
            .facts = catalog.forProvider(facts, entry.catalog_provider),
            .manual = entry.manual(),
        };
    }

    pub fn next(self: *Iterator) ?[]const u8 {
        while (self.nextUnfiltered()) |id| {
            if (self.policy) |policy| if (!connection.allows(policy, id)) continue;
            return id;
        }
        return null;
    }

    fn nextUnfiltered(self: *Iterator) ?[]const u8 {
        if (self.candidates) |*ids| return ids.next();
        if (self.at < self.facts.len) {
            defer self.at += 1;
            return self.facts[self.at].id;
        }
        while (self.at < self.manual.len) {
            const index = self.at;
            self.at += 1;
            const id = self.manual[index];
            if (!connection.Models.literalId(id)) continue;
            for (self.manual[0..index]) |previous| {
                if (std.mem.eql(u8, previous, id)) break;
            } else return id;
        }
        return null;
    }
};

pub const ProviderReply = struct {
    connection: []const u8,
    source: Source,
    catalog_provider: ?[]const u8,
    models: []const struct {
        id: []const u8,
        known: bool,
        refused: []const []const u8,
        context_window: ?u32,
        efforts: []const catalog.ReasoningEffort,
    },
};

fn named(text: []const u8) connection.Name {
    return connection.Name.parse(text).?;
}

test "an OpenAI list keeps the provider's order and skips IDs Rui cannot select" {
    var out: IdBuffer = undefined;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body =
        \\{"object":"list","data":[{"id":"gpt-6-luna","object":"model","created":1,"owned_by":"openai"},
        \\{"id":"whisper-1"},{"id":"has space"},{"id":""},{"id":"my\"model"}]}
    ;
    const ids = try parseOpenAi(arena.allocator(), body, &out);
    try std.testing.expectEqualStrings("gpt-6-luna\nwhisper-1\nmy\"model\n", ids.bytes);
    try std.testing.expectError(error.InvalidModelList, parseOpenAi(arena.allocator(), "{\"data\":7}", &out));
    try std.testing.expectError(error.InvalidModelList, parseOpenAi(arena.allocator(), "<html>", &out));
    try std.testing.expectError(error.InvalidModelList, parseOpenAi(arena.allocator(), "{\"object\":\"list\"}", &out));
    try std.testing.expectError(error.InvalidModelList, parseOpenAi(arena.allocator(), "{\"data\":[{\"name\":\"x\"}]}", &out));
    try std.testing.expectError(error.InvalidModelList, parseOpenAi(arena.allocator(), "{\"data\":[]} {}", &out));
    try std.testing.expectEqualStrings("", (try parseOpenAi(arena.allocator(), "{\"data\":[{\"id\":\"\\u00e9\"}]}", &out)).bytes);
    try std.testing.expectEqualStrings("a/b\n", (try parseOpenAi(arena.allocator(), "{\"data\":[{\"id\":\"a\\/b\",\"created\":1.5e3}]}", &out)).bytes);
}

test "a list past either bound is refused, not cut" {
    var out: IdBuffer = undefined;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var body: std.Io.Writer.Allocating = .init(arena.allocator());
    try body.writer.writeAll("{\"data\":[");
    for (0..max_live_models + 1) |index| try body.writer.print("{s}{{\"id\":\"m{d}\"}}", .{ if (index == 0) "" else ",", index });
    try body.writer.writeAll("]}");
    try std.testing.expectError(error.ModelListTooLarge, parseOpenAi(arena.allocator(), body.written(), &out));

    body.clearRetainingCapacity();
    try body.writer.writeAll("{\"data\":[");
    for (0..64) |index| try body.writer.print("{s}{{\"id\":\"{d:0>256}\"}}", .{ if (index == 0) "" else ",", index });
    try body.writer.writeAll("]}");
    const ids = try parseOpenAi(arena.allocator(), body.written(), &out);
    try std.testing.expectEqual(@as(usize, 64 * 257), ids.bytes.len);
    const more = try std.mem.concat(arena.allocator(), u8, &.{ body.written()[0 .. body.written().len - 2], ",{\"id\":\"x\"}]}" });
    try std.testing.expectError(error.ModelListTooLarge, parseOpenAi(arena.allocator(), more, &out));
}

test "a reply lists each provider's models and whether the catalog knows them" {
    const bytes = try std.testing.allocator.alloc(u8, max_providers_bytes);
    defer std.testing.allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    try writeProviders(&out, catalog.shipped, &.{
        .{ .provider = named("codex"), .catalog_provider = "openai", .list = .catalog },
        .{ .provider = named("openai"), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "gpt-6-luna\nmy\"model\n" } } },
    }, unrefused);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const reply = try std.json.parseFromSliceLeaky([]const ProviderReply, arena.allocator(), out.buffered(), .{});
    try std.testing.expectEqual(2, reply.len);
    try std.testing.expectEqualStrings("openai", reply[0].catalog_provider.?);
    try std.testing.expectEqual(model_capability.default_ids.len, reply[0].models.len);
    for (model_capability.default_ids, reply[0].models) |id, model| {
        try std.testing.expectEqualStrings(id, model.id);
        try std.testing.expect(model.known);
        try std.testing.expectEqual(catalog.find(model_capability.default_facts, id).?.context_window, model.context_window);
    }
    try std.testing.expectEqual(2, reply[1].models.len);
    try std.testing.expect(reply[1].models[0].known);
    try std.testing.expect(!reply[1].models[1].known);
    try std.testing.expectEqualStrings("my\"model", reply[1].models[1].id);
}

test "the reply bound holds the largest lists" {
    const id: [max_live_id_bytes / max_live_models]u8 = @splat('"');
    var ids: IdBuffer = undefined;
    var len: usize = 0;
    for (0..max_live_models) |_| {
        @memcpy(ids[len..][0..id.len], &id);
        ids[len + id.len] = '\n';
        len += id.len + 1;
    }
    const bytes = try std.testing.allocator.alloc(u8, max_providers_bytes);
    defer std.testing.allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    var entries: [provider_count]Entry = undefined;
    for (&entries) |*entry|
        entry.* = .{ .provider = named("codex"), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = ids[0..len] } } };
    try writeProviders(&out, catalog.shipped, &entries, unrefused);
    entries[0] = .{ .provider = named("codex"), .catalog_provider = "openai", .list = .catalog_fallback };
    out = std.Io.Writer.fixed(bytes);
    try writeProviders(&out, catalog.shipped, &entries, unrefused);
}

test "provider lists use selected facts without merging shipped rows or sorting live IDs" {
    const facts: []const catalog.Entry = &.{
        .{ .id = "a-saved", .context_window = null, .efforts = .{}, .provider = "openai" },
        .{ .id = "z-saved", .context_window = null, .efforts = .{}, .provider = "openai" },
        .{ .id = "b-hidden", .context_window = null, .efforts = .{}, .provider = "other" },
    };
    var bytes: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    for ([_]Source{ .catalog, .pending, .catalog_fallback }) |source| {
        out = std.Io.Writer.fixed(&bytes);
        const list: List = switch (source) {
            .catalog => .catalog,
            .pending => .pending,
            .catalog_fallback => .catalog_fallback,
            .live => unreachable,
        };
        try writeProviders(&out, facts, &.{.{ .provider = named("codex"), .catalog_provider = "openai", .list = list }}, unrefused);
        var expected: [512]u8 = undefined;
        const row = ",\"known\":true,\"refused\":[],\"context_window\":null,\"efforts\":[]}";
        const prefix = try std.fmt.bufPrint(&expected, "[{{\"connection\":\"codex\",\"source\":\"{s}\",\"catalog_provider\":\"openai\",\"models\":[", .{@tagName(source)});
        try std.testing.expect(std.mem.startsWith(u8, out.buffered(), prefix));
        try std.testing.expectEqualStrings("{\"id\":\"a-saved\"" ++ row ++ ",{\"id\":\"z-saved\"" ++ row ++ "]}]", out.buffered()[prefix.len..]);
        out = std.Io.Writer.fixed(&bytes);
        try writeProviders(&out, &.{}, &.{.{ .provider = named("codex"), .catalog_provider = "openai", .list = list }}, unrefused);
        try std.testing.expect(std.mem.startsWith(u8, out.buffered(), prefix));
        try std.testing.expectEqualStrings("]}]", out.buffered()[prefix.len..]);
    }
    const entries: []const Entry = &.{.{ .provider = named("openai"), .catalog_provider = "openai", .list = .{ .live = .{ .bytes = "z-saved\nb-hidden\ngpt-6-luna\na-saved\n" } } }};
    out = std.Io.Writer.fixed(&bytes);
    try writeProviders(&out, facts, entries, unrefused);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const reply = try std.json.parseFromSliceLeaky([]const ProviderReply, arena.allocator(), out.buffered(), .{});
    const ids = [_][]const u8{ "z-saved", "b-hidden", "gpt-6-luna", "a-saved" };
    try std.testing.expectEqual(ids.len, reply[0].models.len);
    for (ids, reply[0].models, [_]bool{ true, false, false, true }) |id, model, known| {
        try std.testing.expectEqualStrings(id, model.id);
        try std.testing.expectEqual(known, model.known);
    }
}

test "the dynamic reply bound holds saved catalogs beyond the shipped bound" {
    const count = 1024;
    const allocator = std.testing.allocator;
    const ids = try allocator.alloc([catalog.max_model_bytes]u8, count);
    defer allocator.free(ids);
    const facts = try allocator.alloc(catalog.Entry, count);
    defer allocator.free(facts);
    for (facts, ids, 0..) |*row, *id, index| {
        @memset(id, '"');
        _ = try std.fmt.bufPrint(id[0..4], "{d:0>4}", .{index});
        row.* = .{ .id = id, .context_window = null, .efforts = .{}, .provider = "openai" };
    }
    const bound = providersBytes(facts);
    try std.testing.expect(bound > max_providers_bytes);
    const bytes = try allocator.alloc(u8, bound);
    defer allocator.free(bytes);
    var out = std.Io.Writer.fixed(bytes);
    var entries: [provider_count]Entry = undefined;
    for (&entries) |*entry|
        entry.* = .{ .provider = named("codex"), .catalog_provider = "openai", .list = .catalog_fallback };
    try writeProviders(&out, facts, &entries, unrefused);
    try std.testing.expect(out.buffered().len > max_providers_bytes);
    try std.testing.expect(out.buffered().len <= bound);
}
