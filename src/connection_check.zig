const std = @import("std");
const connection = @import("connection.zig");
const models = @import("model_list.zig");
const provider = @import("provider.zig");
const providers = @import("providers.zig");
const protocol = @import("protocol.zig");
const pages = @import("os/pages.zig");
const listing_slot = @import("listing_slot.zig");

/// Evidence from discovery alone. Provider data and resolved credentials never leave the check.
pub const Result = union(enum) {
    available,
    empty,
    unlisted,
    failed: protocol.ModelRefreshCause,
};

pub fn probe(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) error{Cancelled}!Result {
    return discover(allocator, io, served, ca_file, deadline, cancel) catch |err| switch (err) {
        error.Cancelled => error.Cancelled,
        else => .{ .failed = provider.listingFailure(err) },
    };
}

fn discover(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) !Result {
    if (cancel.load(.acquire)) return error.Cancelled;
    const discovery = served.modelDiscovery() orelse return .unlisted;
    // The custom endpoint editor can only test key and keyless candidates. Sign-in has its own owner.
    if (served.credential.leased()) return error.ListingUnavailable;
    const url = try discovery.url(allocator);
    defer allocator.free(url);
    var credentials: provider.Credentials = .{ .allocator = allocator, .io = io };
    defer credentials.deinit();
    var headers: providers.Headers = .{};
    defer headers.deinit();
    try served.requestHeaders(url, ca_file, null, &credentials, &headers);

    const mapped = try pages.Mapped(provider.Reactor).map();
    defer mapped.unmap();
    const reactor = mapped.value;
    const slot = listing_slot.ListingSlot.ofConnection(0);
    var urls: listing_slot.ListingArray(?[]const u8) = .initFill(null);
    urls.set(slot, url);
    var used: std.atomic.Value(u64) = .init(0);
    try reactor.init(allocator, io, .{
        .endpoints = .{},
        .ca_file = ca_file,
        .capacity = 0,
        .inactivity_seconds = 5,
        .scratch_path = "",
        .budget = .{ .used = &used, .limit = 0 },
        .credentials = &credentials,
        .listing_urls = urls,
    });
    defer reactor.deinit();
    const response = try allocator.alloc(u8, models.max_response_bytes);
    defer @import("secret_value.zig").wipeAndFree(allocator, response, .of(u8), @returnAddress());
    var fetch: provider.ListingFetch = undefined;
    try reactor.startListing(slot, &fetch, headers.fields(), response);
    defer reactor.endListing(slot);
    const finished = try reactor.waitForListing(slot, deadline, cancel);
    const body = try finished.answer(response, false);
    return listEvidence(allocator, discovery.listing, served.policy, body);
}

fn listEvidence(allocator: std.mem.Allocator, listing: providers.Listing, policy: ?*const connection.Connection, body: []const u8) !Result {
    var wiping: @import("secret_value.zig").WipingAllocator = .{ .backing = allocator };
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    const buffer = try arena.allocator().create(models.IdBuffer);
    const ids = try listing.parse(arena.allocator(), body, buffer);
    var each = ids.iterator();
    while (each.next()) |id| {
        if (policy) |candidate| if (!connection.allows(candidate, id)) continue;
        return .available;
    }
    return .empty;
}

test "Draft model discovery reports only usable list evidence" {
    const allocator = std.testing.allocator;
    const candidate: connection.Connection = .{
        .name = connection.Name.parse("alpha").?,
        .label = "Alpha",
        .base_url = "http://127.0.0.1/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{"alpha-*"} },
    };
    const cases = [_]struct { body: []const u8, result: Result }{
        .{ .body = "{\"data\":[{\"id\":\"different\"},{\"id\":\"alpha-model\"}]}", .result = .available },
        .{ .body = "{\"data\":[{\"id\":\"different\"},{\"id\":\"alpha- model\"}]}", .result = .empty },
        .{ .body = "{\"data\":[]}", .result = .empty },
    };
    for (cases) |row| try std.testing.expectEqual(row.result, try listEvidence(allocator, .openai, &candidate, row.body));
    try std.testing.expectError(error.InvalidModelList, listEvidence(allocator, .openai, &candidate, "{\"data\":[{\"error\":\"a provider message\"}]}"));
}

test "Draft model discovery sends one listing request and classifies the provider answer" {
    const Peer = @import("http").testing.Peer;
    const Fixture = struct {
        const Answer = struct { status: u16, body: []const u8, result: Result };

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const answer: *const Answer = @ptrCast(@alignCast(peer.options.context.?));
            peer.respond(stream, answer.status, answer.body);
        }

        fn work(served: *const providers.Served, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) error{Cancelled}!Result {
            defer done.store(true, .release);
            return probe(std.testing.allocator, std.testing.io, served, null, deadline, cancel);
        }

        const Pump = struct {
            peer: *Peer,
            done: *const std.atomic.Value(bool),

            fn step(self: @This()) !bool {
                try self.peer.pump();
                return self.done.load(.acquire);
            }
        };
    };
    const io = std.testing.io;
    for ([_]Fixture.Answer{
        .{ .status = 200, .body = "{\"data\":[{\"id\":\"draft-model\"}]}", .result = .available },
        .{ .status = 200, .body = "{\"data\":[]}", .result = .empty },
        .{ .status = 200, .body = "{\"data\":{}}", .result = .{ .failed = .unreadable } },
        .{ .status = 403, .body = "private response", .result = .{ .failed = .unauthorized } },
        .{ .status = 404, .body = "private response", .result = .{ .failed = .not_found } },
        .{ .status = 429, .body = "private response", .result = .{ .failed = .refused } },
    }) |answer| {
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Fixture.respond, .context = @constCast(&answer) });
        defer peer.stop();
        const served: providers.Served = .{ .endpoint = peer.url(), .credential = .none, .list = .openai };
        const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
        var cancel: std.atomic.Value(bool) = .init(false);
        var done: std.atomic.Value(bool) = .init(false);
        var pending = try std.Io.concurrent(io, Fixture.work, .{ &served, deadline, &cancel, &done });
        var joined = false;
        defer if (!joined) {
            cancel.store(true, .release);
            _ = pending.cancel(io) catch {};
        };
        try @import("test_poll").waitUntil(io, deadline, Fixture.Pump{ .peer = peer, .done = &done }, Fixture.Pump.step);
        const observed = pending.await(io);
        joined = true;
        try std.testing.expectEqual(answer.result, try observed);
        try std.testing.expectEqual(@as(usize, 1), peer.streams.items.len);
        const request = peer.streams.items[0];
        try std.testing.expectEqualStrings("GET", request.method.items);
        try std.testing.expectEqualStrings("/v1/models", request.path.items);
        try std.testing.expectEqualStrings("", request.authorization.items);
        try std.testing.expectEqualStrings("", request.body.items);
    }
}
