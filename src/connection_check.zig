const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const codecs = @import("codecs.zig");
const connection = @import("connection.zig");
const failure_report = @import("failure_report.zig");
const request_encoding = @import("request_encoding.zig");
const http = @import("http");
const models = @import("model_list.zig");
const output_decode = @import("output_decode.zig");
const provider = @import("provider.zig");
const providers = @import("providers.zig");
const protocol = @import("protocol.zig");
const pages = @import("os/pages.zig");
const listing_slot = @import("listing_slot.zig");

/// What a draft connection's Test observed. Resolved credentials never leave the check, and of the provider's
/// data only a refused test request's own code and message do, read as a Turn's failure reads them.
pub const Result = struct {
    listing: Listing,
    request: Request = .untried,
};

/// Evidence from model discovery alone.
pub const Listing = union(enum) {
    available,
    empty,
    unlisted,
    failed: protocol.ModelRefreshCause,
};

/// The answer to one real request in the connection's request format: one instruction, one user message, one tool.
pub const Request = union(enum) {
    /// No model ID to send it with: the list gave none and the connection's allowed models name none outright.
    untried,
    accepted,
    no_answer,
    rejected: Rejection,
};

pub const Rejection = struct {
    status: u16,
    report: failure_report.Report,
};

const ModelId = protocol.Bounded(codec_abi.max_model_bytes);
const listing_slot_index = 0;
const request_slot_index = 1;
const max_error_bytes = 64 * 1024;
pub const instruction = "This request checks a new connection. Reply with one word.";
pub const user_message = "hi";
const tool = [_][]const u8{ "check", "Not used.", "{\"type\":\"object\",\"properties\":{}}" };

pub fn probe(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) error{Cancelled}!Result {
    var model: ModelId = .{};
    const listing: Listing = discover(allocator, io, served, ca_file, deadline, cancel, &model) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => .{ .failed = provider.listingFailure(err) },
    };
    if (model.len == 0) if (namedModel(served.policy)) |named| model.set(named) catch {};
    if (model.len == 0) return .{ .listing = listing };
    // The listing can fail and the request still answer: a server need not list models to serve them.
    const request: Request = send(allocator, io, served, ca_file, deadline, cancel, model.slice()) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => .no_answer,
    };
    return .{ .listing = listing, .request = request };
}

/// The first allowed model the connection names outright, for a Test without a usable model list.
fn namedModel(policy: ?*const connection.Connection) ?[]const u8 {
    const candidate = policy orelse return null;
    for (candidate.models.allow orelse return null) |pattern| {
        if (pattern.len == 0 or pattern.len > codec_abi.max_model_bytes) continue;
        if (std.mem.indexOfScalar(u8, pattern, '*') == null) return pattern;
    }
    return null;
}

fn discover(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), model: *ModelId) !Listing {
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

    var isolated: Isolated = undefined;
    try isolated.start(allocator, io, ca_file, listing_slot_index, url, &credentials);
    defer isolated.stop();
    const response = try allocator.alloc(u8, models.max_response_bytes);
    defer @import("secret_value.zig").wipeAndFree(allocator, response, .of(u8), @returnAddress());
    var fetch: provider.ListingFetch = undefined;
    try isolated.reactor.startListing(isolated.slot, &fetch, headers.fields(), response);
    defer isolated.reactor.endListing(isolated.slot);
    const finished = try isolated.reactor.waitForListing(isolated.slot, deadline, cancel);
    const body = try finished.answer(response, false);
    return listEvidence(allocator, discovery.listing, served.policy, body, model);
}

/// One Reactor for one fetch, with no background driver or model work.
const Isolated = struct {
    mapped: pages.Mapped(provider.Reactor),
    reactor: *provider.Reactor,
    slot: listing_slot.ListingSlot,
    used: std.atomic.Value(u64),

    fn start(self: *Isolated, allocator: std.mem.Allocator, io: std.Io, ca_file: ?[]const u8, index: usize, url: []const u8, credentials: *provider.Credentials) !void {
        self.mapped = try pages.Mapped(provider.Reactor).map();
        errdefer self.mapped.unmap();
        self.reactor = self.mapped.value;
        self.slot = listing_slot.ListingSlot.ofConnection(index);
        self.used = .init(0);
        var urls: listing_slot.ListingArray(?[]const u8) = .initFill(null);
        urls.set(self.slot, url);
        try self.reactor.init(allocator, io, .{
            .endpoints = .{},
            .ca_file = ca_file,
            .capacity = 0,
            .inactivity_seconds = 10,
            .scratch_path = "",
            .budget = .{ .used = &self.used, .limit = 0 },
            .credentials = credentials,
            .listing_urls = urls,
        });
    }

    fn stop(self: *Isolated) void {
        self.reactor.deinit();
        self.mapped.unmap();
    }
};

fn send(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), model: []const u8) !Request {
    if (cancel.load(.acquire)) return error.Cancelled;
    if (served.credential.leased()) return error.ListingUnavailable;
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try encodeRequest(served.codec, model, &body.writer);

    var credentials: provider.Credentials = .{ .allocator = allocator, .io = io };
    defer credentials.deinit();
    var headers: providers.Headers = .{};
    defer headers.deinit();
    try served.requestHeaders(served.endpoint, ca_file, null, &credentials, &headers);
    var settings = requestSettings(model);
    var codec_headers: codec_abi.Headers = .{ .count = 0 };
    codecs.requestHeaders(served.codec, &settings, &codec_headers);
    var fields: [http.max_fields]http.Field = undefined;
    const sent = try provider.requestFields(served.codec, &codec_headers, headers.fields(), &fields);

    var isolated: Isolated = undefined;
    try isolated.start(allocator, io, ca_file, request_slot_index, served.endpoint, &credentials);
    defer isolated.stop();
    const response = try allocator.alloc(u8, max_error_bytes);
    defer @import("secret_value.zig").wipeAndFree(allocator, response, .of(u8), @returnAddress());
    var fetch: provider.ListingFetch = undefined;
    try isolated.reactor.startProbe(isolated.slot, &fetch, sent, body.written(), response);
    defer isolated.reactor.endListing(isolated.slot);
    const answered = try isolated.reactor.waitForProbe(isolated.slot, deadline, cancel);
    const status = answered.stream.status() orelse return .no_answer;
    if (status / 100 == 2) return .accepted;
    if (answered.stream.end() == null) return .no_answer;
    return .{ .rejected = .{ .status = status, .report = try readRejection(allocator, served.codec, response[0..@intCast(answered.stream.responseLength())]) } };
}

fn readRejection(allocator: std.mem.Allocator, codec: protocol.Codec, body: []const u8) !failure_report.Report {
    const scratch = try allocator.create(codecs.ClassifyScratch);
    defer allocator.destroy(scratch);
    var report: failure_report.Report = .{};
    output_decode.errorReport(codec, scratch, body, &report);
    return report;
}

/// A cap for codecs that must name one (Messages' `max_tokens`); a one-word reply needs little.
const output_limit: u32 = 1024;

/// A Turn always names an effort; the test asks for the least that still reasons.
const effort: codec_abi.Effort = .low;

fn requestSettings(model: []const u8) codec_abi.Settings {
    var settings: codec_abi.Settings = .{
        .effort = effort,
        .starting_effort = effort,
        .session_affinity = @splat(0),
        .output_limit = output_limit,
        .model_length = @intCast(model.len),
    };
    @memcpy(settings.model[0..model.len], model);
    return settings;
}

const Item = struct {
    item: codec_abi.Item,
    handles: []const []const u8 = &.{},
};

/// The test request in `codec`'s own shape, built by the encoder every Turn uses.
pub fn encodeRequest(codec: protocol.Codec, model: []const u8, out: *std.Io.Writer) !void {
    std.debug.assert(model.len <= codec_abi.max_model_bytes);
    var encoder = codecs.resumeFrom(codecs.initialCarry(codec, effort));
    const declared = codecs.declaresTools(codec);
    const model_handle = [_][]const u8{model};
    const items = [_]?Item{
        .{ .item = .{ .settings = requestSettings(model) }, .handles = &model_handle },
        .{ .item = .{ .message = .instruction }, .handles = &.{instruction} },
        .{ .item = .history_start },
        .{ .item = .{ .message = .user }, .handles = &.{user_message} },
        .{ .item = .history_end },
        .{ .item = .{ .operation = effort } },
        if (declared) .{ .item = .declare_open } else null,
        if (declared) .{ .item = .declared_tool, .handles = &tool } else null,
        if (declared) .{ .item = .declare_close } else null,
        .{ .item = .tools_start },
        if (declared) null else .{ .item = .tool, .handles = &tool },
        .{ .item = .text_format },
        .{ .item = .request_end },
    };
    for (items) |maybe| {
        const each = maybe orelse continue;
        const header: codec_abi.ItemHeader = .{ .item = each.item, .handles = @intCast((@as(u16, 1) << @intCast(each.handles.len)) - 1) };
        var pieces: codec_abi.Pieces = .{ .len = 0 };
        try codecs.encodeItem(&encoder, &header, &pieces);
        for (pieces.slice()) |piece| switch (piece) {
            .literal => |bytes| try out.writeAll(bytes),
            .content => |content| try writeContent(each.handles[content.handle], content.escape, out),
            .base64 => return error.Declined,
        };
    }
}

/// Writes one handle's bytes through the cursors a Turn's request writer uses, so the escaping is the Turn's.
fn writeContent(bytes: []const u8, escape: codec_abi.Escape, out: *std.Io.Writer) !void {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn write(self: @This(), chunk: []const u8) !void {
            try self.out.writeAll(chunk);
        }
    };
    const source: request_encoding.MemorySource = .{ .bytes = bytes };
    var unbounded: usize = std.math.maxInt(usize);
    switch (escape) {
        .verbatim => {
            var cursor: request_encoding.RawCursor = .{};
            while (!try cursor.advance(source, Sink{ .out = out }, &unbounded)) {}
        },
        .json_string_v1 => {
            var cursor: request_encoding.JsonCursor = .{};
            while (!try cursor.advance(source, Sink{ .out = out }, &unbounded)) {}
        },
    }
}

fn listEvidence(allocator: std.mem.Allocator, listing: providers.Listing, policy: ?*const connection.Connection, body: []const u8, model: *ModelId) !Listing {
    var wiping: @import("secret_value.zig").WipingAllocator = .{ .backing = allocator };
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    const buffer = try arena.allocator().create(models.IdBuffer);
    const ids = try listing.parse(arena.allocator(), body, buffer);
    var each = ids.iterator();
    while (each.next()) |id| {
        if (policy) |candidate| if (!connection.allows(candidate, id)) continue;
        model.set(id) catch continue;
        return .available;
    }
    return .empty;
}

test "a draft's test request is the codec's own request with one instruction, one user message and one tool" {
    for (std.enums.values(protocol.Codec)) |codec| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try encodeRequest(codec, "model-a", &out.writer);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
        defer parsed.deinit();
        const request = parsed.value.object;
        try std.testing.expectEqualStrings("model-a", request.get("model").?.string);
        // At the top level, or declared in the input where the codec declares tools there.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\"name\":\"check\""));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), instruction) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"" ++ user_message ++ "\"") != null);
        // Nothing beyond what a Turn sends: no compaction request and no forbidden tool choice.
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "compaction_trigger") == null);
        try std.testing.expect(request.get("tool_choice") == null);
    }
    var plain: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try encodeRequest(.@"open-responses/1", "m", &plain.writer);
    try std.testing.expect(std.mem.indexOf(u8, plain.written(), "additional_tools") == null);
}

test "a test request writes handles with a Turn's own cursors and sends a Turn's own headers" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeContent("a\"\\\n\x01é", .json_string_v1, &out.writer);
    try writeContent("{\"raw\":1}", .verbatim, &out.writer);
    try writeContent("", .json_string_v1, &out.writer);
    try std.testing.expectEqualStrings("a\\\"\\\\\\n\\u0001é{\"raw\":1}", out.written());

    var settings = requestSettings("m");
    var codec_headers: codec_abi.Headers = .{ .count = 0 };
    codecs.requestHeaders(.@"open-responses/1", &settings, &codec_headers);
    const extra = [_]http.Field{.{ .name = "authorization", .value = "Bearer x", .sensitive = true }};
    var fields: [http.max_fields]http.Field = undefined;
    const sent = try provider.requestFields(.@"open-responses/1", &codec_headers, &extra, &fields);
    try std.testing.expectEqual(@as(usize, 1 + codec_headers.count + extra.len), sent.len);
    try std.testing.expectEqualStrings("content-type", sent[0].name);
    try std.testing.expectEqualStrings("accept", sent[1].name);
    try std.testing.expectEqualStrings("text/event-stream", sent[1].value);
    try std.testing.expectEqualStrings("authorization", sent[sent.len - 1].name);
}

test "a Test without a usable list sends its request with the first allowed model named outright" {
    var candidate: connection.Connection = .{
        .name = connection.Name.parse("alpha").?,
        .label = "Alpha",
        .base_url = "http://127.0.0.1/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{ "alpha-*", "", "alpha-one", "alpha-two" } },
    };
    try std.testing.expectEqualStrings("alpha-one", namedModel(&candidate).?);
    candidate.models.allow = &.{"alpha-*"};
    try std.testing.expectEqual(@as(?[]const u8, null), namedModel(&candidate));
    candidate.models.allow = null;
    try std.testing.expectEqual(@as(?[]const u8, null), namedModel(&candidate));
    try std.testing.expectEqual(@as(?[]const u8, null), namedModel(null));
}

test "Draft model discovery reports only usable list evidence and the model a test request uses" {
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
    const cases = [_]struct { body: []const u8, result: Listing, model: []const u8 }{
        .{ .body = "{\"data\":[{\"id\":\"different\"},{\"id\":\"alpha-model\"}]}", .result = .available, .model = "alpha-model" },
        .{ .body = "{\"data\":[{\"id\":\"different\"},{\"id\":\"alpha- model\"}]}", .result = .empty, .model = "" },
        .{ .body = "{\"data\":[]}", .result = .empty, .model = "" },
    };
    for (cases) |row| {
        var model: ModelId = .{};
        try std.testing.expectEqual(row.result, try listEvidence(allocator, .openai, &candidate, row.body, &model));
        try std.testing.expectEqualStrings(row.model, model.slice());
    }
    var model: ModelId = .{};
    try std.testing.expectError(error.InvalidModelList, listEvidence(allocator, .openai, &candidate, "{\"data\":[{\"error\":\"a provider message\"}]}", &model));
}

test "Draft Test lists models, sends one test request, and reports the provider's answer" {
    const Peer = @import("http").testing.Peer;
    const Fixture = struct {
        const Expected = union(enum) { untried, accepted, rejected: struct { status: u16, line: []const u8 } };
        const Answer = struct {
            listing_status: u16,
            listing_body: []const u8,
            request_status: u16 = 200,
            request_body: []const u8 = "data: {}\n\n",
            listing: Listing,
            request: Expected,
        };

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const answer: *const Answer = @ptrCast(@alignCast(peer.options.context.?));
            if (std.mem.eql(u8, stream.method.items, "GET"))
                peer.respond(stream, answer.listing_status, answer.listing_body)
            else
                peer.respond(stream, answer.request_status, answer.request_body);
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

        fn expectRequest(expected: Expected, actual: Request) !void {
            switch (expected) {
                .untried => try std.testing.expect(actual == .untried),
                .accepted => try std.testing.expect(actual == .accepted),
                .rejected => |rejected| {
                    try std.testing.expect(actual == .rejected);
                    try std.testing.expectEqual(rejected.status, actual.rejected.status);
                    var line: [@import("outcome_code.zig").max_report_bytes]u8 = undefined;
                    try std.testing.expectEqualStrings(rejected.line, actual.rejected.report.joined(&line));
                },
            }
        }
    };
    const io = std.testing.io;
    const meta_refusal = "{\"error\":{\"code\":null,\"message\":\"`input[3]` did not match any supported type\",\"param\":\"input[3]\",\"type\":\"invalid_request_error\"}}";
    for ([_]Fixture.Answer{
        .{ .listing_status = 200, .listing_body = "{\"data\":[{\"id\":\"draft-model\"}]}", .listing = .available, .request = .accepted },
        .{
            .listing_status = 200,
            .listing_body = "{\"data\":[{\"id\":\"draft-model\"}]}",
            .request_status = 400,
            .request_body = meta_refusal,
            .listing = .available,
            .request = .{ .rejected = .{ .status = 400, .line = "invalid_request_error: `input[3]` did not match any supported type" } },
        },
        .{ .listing_status = 200, .listing_body = "{\"data\":[{\"id\":\"draft-model\"}]}", .request_status = 401, .request_body = "not json", .listing = .available, .request = .{ .rejected = .{ .status = 401, .line = "" } } },
        .{ .listing_status = 200, .listing_body = "{\"data\":[]}", .listing = .empty, .request = .untried },
        .{ .listing_status = 200, .listing_body = "{\"data\":{}}", .listing = .{ .failed = .unreadable }, .request = .untried },
        .{ .listing_status = 403, .listing_body = "private response", .listing = .{ .failed = .unauthorized }, .request = .untried },
        .{ .listing_status = 404, .listing_body = "private response", .listing = .{ .failed = .not_found }, .request = .untried },
        .{ .listing_status = 429, .listing_body = "private response", .listing = .{ .failed = .refused }, .request = .untried },
    }) |answer| {
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Fixture.respond, .context = @constCast(&answer) });
        defer peer.stop();
        const served: providers.Served = .{ .endpoint = peer.url(), .credential = .none, .codec = .@"open-responses/1", .list = .openai };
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
        const observed = try pending.await(io);
        joined = true;
        try std.testing.expectEqual(answer.listing, observed.listing);
        try Fixture.expectRequest(answer.request, observed.request);
        const sent: usize = if (answer.request == .untried) 1 else 2;
        try std.testing.expectEqual(sent, peer.streams.items.len);
        const listing = peer.streams.items[0];
        try std.testing.expectEqualStrings("GET", listing.method.items);
        try std.testing.expectEqualStrings("/v1/models", listing.path.items);
        try std.testing.expectEqualStrings("", listing.authorization.items);
        try std.testing.expectEqualStrings("", listing.body.items);
        if (sent == 2) {
            const request = peer.streams.items[1];
            try std.testing.expectEqualStrings("POST", request.method.items);
            try std.testing.expectEqualStrings("/v1/responses", request.path.items);
            var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer expected.deinit();
            try encodeRequest(.@"open-responses/1", "draft-model", &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), request.body.items);
        }
    }
}
