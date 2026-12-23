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
const frame = @import("connection_check_frame.zig");
const connection_rules = @import("connection_rules.zig");

pub const Result = frame.Result;
pub const Listing = frame.Listing;
pub const Request = frame.Request;

const ModelId = protocol.Bounded(codec_abi.max_model_bytes);
const listing_slot_index = 0;
const request_slot_index = 1;
const max_error_bytes = 64 * 1024;
pub const instruction = "This request checks a new connection. Reply with one word.";
pub const user_message = "hi";
const tool = [_][]const u8{ "check", "Not used.", "{\"type\":\"object\",\"properties\":{}}" };

const Sample = struct {
    models: [frame.max_groups]ModelId = @splat(.{}),
    count: usize = 0,

    fn include(self: *Sample, id: []const u8) void {
        if (self.count == self.models.len or !connection.Models.literalId(id)) return;
        const group = connection_rules.Rule.group(id);
        for (self.models[0..self.count]) |*previous| {
            if (std.mem.eql(u8, connection_rules.Rule.group(previous.slice()), group)) return;
        }
        self.models[self.count].set(id) catch unreachable;
        self.count += 1;
    }
};

const Trial = struct {
    answer: frame.Answer,
    next: enum { done, another_family, stop } = .done,

    fn refused(status: u16, configured: ?@import("error_response.zig").ErrorResponse, refusal: ?codec_abi.Refusal, report: failure_report.Report) Trial {
        return .{
            .answer = .{ .rejected = .{ .status = status, .report = report } },
            .next = if (configured) |meaning| (if (meaning == .credential) .stop else .done) else if (status == 401) .stop else if (refusal == .quota) .done else switch (status) {
                400, 404, 405, 415, 422 => .another_family,
                else => .done,
            },
        };
    }
};

const Attempts = struct {
    policy: ?*const connection.Connection,
    tried: std.EnumSet(connection.Family) = .empty,
    find: bool,

    fn next(self: *Attempts, last: protocol.Codec, trial: Trial) ?protocol.Codec {
        if (!self.find or trial.next != .another_family) return null;
        self.tried.insert(connection.codecFamily(last));
        for (std.enums.values(connection.Family)) |family| {
            if (self.tried.contains(family)) continue;
            if (self.policy.?.endpointFor(family)) |endpoint| return endpoint.dialect;
            return connection_rules.RequestFormat.first(family).dialect();
        }
        return null;
    }
};

pub fn probe(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), find: bool) error{Cancelled}!Result {
    var sample: Sample = .{};
    const listing: Listing = discover(allocator, io, served, ca_file, deadline, cancel, &sample) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => .{ .failed = provider.listingFailure(err) },
    };
    var result: Result = .{ .listing = listing };
    if (listing == .failed and listing.failed == .unauthorized) return result;
    if (sample.count == 0) if (namedModel(served.policy)) |named| sample.include(named);
    for (sample.models[0..sample.count]) |*model| {
        if (spent(io, deadline)) return result;
        var attempts: Attempts = .{ .policy = served.policy, .find = find and served.policy != null };
        var codec = if (served.policy) |policy| connection.formatFor(policy, model.slice()).dialect else served.formats.only().codec;
        var first: ?frame.Request = null;
        while (true) {
            const trial: Trial = send(allocator, io, served, ca_file, deadline, cancel, model.slice(), codec) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                else => .{ .answer = .no_answer },
            };
            const request: frame.Request = .{ .model = model.*, .codec = codec, .answer = trial.answer };
            if (first == null) first = request;
            if (if (spent(io, deadline)) null else attempts.next(codec, trial)) |other| {
                codec = other;
                continue;
            }
            result.append(if (trial.next == .another_family) first.? else request);
            if (trial.next == .stop) return result;
            break;
        }
    }
    return result;
}

fn spent(io: std.Io, deadline: std.Io.Clock.Timestamp) bool {
    return deadline.durationFromNow(io).raw.toMilliseconds() <= 0;
}

fn namedModel(policy: ?*const connection.Connection) ?[]const u8 {
    const candidate = policy orelse return null;
    for (candidate.models.allow orelse return null) |pattern| {
        if (connection.Models.literalId(pattern)) return pattern;
    }
    return null;
}

pub fn firstListedModel(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) !ModelId {
    var sample: Sample = .{};
    if (try discover(allocator, io, served, ca_file, deadline, cancel, &sample) != .available) return error.NoModels;
    return sample.models[0];
}

fn discover(allocator: std.mem.Allocator, io: std.Io, served: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), sample: *Sample) !Listing {
    if (cancel.load(.acquire)) return error.Cancelled;
    const discovery = served.modelDiscovery() orelse return .unlisted;
    if (served.credential.leased()) return error.ListingUnavailable;
    const url = try discovery.url(allocator);
    defer allocator.free(url);
    var credentials: provider.Credentials = .{ .allocator = allocator, .io = io };
    defer credentials.deinit();
    var headers: providers.Headers = .{};
    defer headers.deinit();
    try served.listingHeaders(url, ca_file, null, &credentials, &headers);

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
    return listEvidence(allocator, discovery.listing, served.policy, body, sample);
}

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

fn send(allocator: std.mem.Allocator, io: std.Io, source: *const providers.Served, ca_file: ?[]const u8, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), model: []const u8, codec: protocol.Codec) !Trial {
    if (cancel.load(.acquire)) return error.Cancelled;
    var served = source.*;
    const family = connection.codecFamily(codec);
    var buffer: [@import("endpoint_value.zig").max_endpoint_bytes]u8 = undefined;
    if (served.formats.url(family) == null) {
        served.formats.put(try connection.resolveEndpoint(served.policy.?, .{ .family = family, .dialect = codec, .web_search = false }, &buffer));
        try served.validate(ca_file);
    }
    if (served.credential.leased()) return error.ListingUnavailable;
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try encodeRequest(codec, model, &body.writer);

    var credentials: provider.Credentials = .{ .allocator = allocator, .io = io };
    defer credentials.deinit();
    var headers: providers.Headers = .{};
    defer headers.deinit();
    try served.requestHeaders(codec, ca_file, null, &credentials, &headers);
    var settings = requestSettings(model);
    var codec_headers: codec_abi.Headers = .{ .count = 0 };
    codecs.requestHeaders(codec, &settings, &codec_headers);
    var fields: [http.max_fields]http.Field = undefined;
    const sent = try provider.requestFields(codec, &codec_headers, headers.fields(), &fields);

    var isolated: Isolated = undefined;
    try isolated.start(allocator, io, ca_file, request_slot_index, try served.requestUrl(codec), &credentials);
    defer isolated.stop();
    const response = try allocator.alloc(u8, max_error_bytes);
    defer @import("secret_value.zig").wipeAndFree(allocator, response, .of(u8), @returnAddress());
    var fetch: provider.ListingFetch = undefined;
    try isolated.reactor.startProbe(isolated.slot, &fetch, sent, body.written(), response);
    defer isolated.reactor.endListing(isolated.slot);
    const answered = try isolated.reactor.waitForProbe(isolated.slot, deadline, cancel);
    const status = answered.stream.status() orelse return error.NoAnswer;
    if (status / 100 == 2) return .{ .answer = .accepted };
    if (answered.stream.end() == null) return error.NoAnswer;
    const bytes = response[0..@intCast(answered.stream.responseLength())];
    return readRejection(allocator, codec, status, bytes, if (served.policy) |policy| policy.refusals else &.{});
}

fn readRejection(allocator: std.mem.Allocator, codec: protocol.Codec, status: u16, body: []const u8, rules: []const connection.RefusalRule) !Trial {
    const scratch = try allocator.create(codecs.ClassifyScratch);
    defer allocator.destroy(scratch);
    var report: failure_report.Report = .{};
    const refusal = output_decode.errorReport(codec, scratch, body, &report);
    return .refused(status, @import("error_response.zig").configured(rules, status, body), refusal, report);
}

const output_limit: u32 = 1024;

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
            .base64, .object => return error.Declined,
        };
    }
}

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

fn listEvidence(allocator: std.mem.Allocator, listing: providers.Listing, policy: ?*const connection.Connection, body: []const u8, sample: *Sample) !Listing {
    var wiping: @import("secret_value.zig").WipingAllocator = .{ .backing = allocator };
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    const buffer = try arena.allocator().create(models.IdBuffer);
    const ids = try listing.parse(arena.allocator(), body, buffer);
    var each = ids.iterator();
    while (each.next()) |id| {
        if (policy) |candidate| if (!connection.allows(candidate, id)) continue;
        sample.include(id);
        if (sample.count == frame.max_groups) break;
    }
    return if (sample.count == 0) .empty else .available;
}

test "a draft's test request is the codec's own request with one instruction, one user message and one tool" {
    for (std.enums.values(protocol.Codec)) |codec| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        if (!connection.configurable(codec)) {
            try std.testing.expectError(error.Declined, encodeRequest(codec, "model-a", &out.writer));
            continue;
        }
        try encodeRequest(codec, "model-a", &out.writer);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
        defer parsed.deinit();
        const request = parsed.value.object;
        try std.testing.expectEqualStrings("model-a", request.get("model").?.string);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\"name\":\"check\""));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), instruction) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"" ++ user_message ++ "\"") != null);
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
        .models = .{ .list = .openai, .allow = &.{ "alpha-*", "", "bad id", "alpha-one", "alpha-two" } },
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
        var sample: Sample = .{};
        try std.testing.expectEqual(row.result, try listEvidence(allocator, .openai, &candidate, row.body, &sample));
        try std.testing.expectEqualStrings(row.model, sample.models[0].slice());
    }
    var sample: Sample = .{};
    try std.testing.expectError(error.InvalidModelList, listEvidence(allocator, .openai, &candidate, "{\"data\":[{\"error\":\"a provider message\"}]}", &sample));
}

pub fn runPeerCheck(comptime T: type, comptime work: anytype, peer: *http.testing.Peer, context: anytype) !T {
    const Pump = struct {
        peer: *http.testing.Peer,
        done: *const std.atomic.Value(bool),

        fn step(self: @This()) !bool {
            try self.peer.pump();
            return self.done.load(.acquire);
        }
    };
    const io = std.testing.io;
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    var cancel: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    var pending = try std.Io.concurrent(io, work, .{ context, deadline, &cancel, &done });
    @import("test_poll").waitUntil(io, deadline, Pump{ .peer = peer, .done = &done }, Pump.step) catch |err| {
        cancel.store(true, .release);
        _ = pending.cancel(io) catch {};
        return err;
    };
    return pending.await(io);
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
            legacy: bool = false,
            allow: ?[]const []const u8 = null,
            model: []const u8 = "draft-model",
            codec: protocol.Codec = .@"open-responses/1",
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
            return probe(std.testing.allocator, std.testing.io, served, null, deadline, cancel, false);
        }

        fn expectRequest(expected: Expected, observed: ?Request, codec: protocol.Codec) !void {
            if (expected == .untried) return std.testing.expect(observed == null);
            const sent = observed orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(codec, sent.codec);
            const actual = sent.answer;
            switch (expected) {
                .untried => unreachable,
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
    const meta_refusal = "{\"error\":{\"code\":null,\"message\":\"`input[3]` did not match any supported type\",\"param\":\"input[3]\",\"type\":\"invalid_request_error\"}}";
    for ([_]Fixture.Answer{
        .{ .listing_status = 200, .listing_body = "{\"data\":[{\"id\":\"alternate-one\"}]}", .listing = .available, .request = .accepted, .model = "alternate-one", .codec = .@"anthropic-messages/1" },
        .{ .listing_status = 200, .listing_body = "{\"data\":[{\"id\":\"draft-model\"}]}", .listing = .available, .request = .accepted, .legacy = true },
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
        .{ .listing_status = 403, .listing_body = "", .listing = .{ .failed = .unauthorized }, .allow = &.{"draft-model"}, .request = .untried },
        .{ .listing_status = 404, .listing_body = "", .listing = .{ .failed = .not_found }, .allow = &.{ "other-*", "draft-model" }, .request = .accepted },
        .{ .listing_status = 429, .listing_body = "", .listing = .{ .failed = .refused }, .allow = &.{"draft-model"}, .request = .accepted },
        .{ .listing_status = 403, .listing_body = "private response", .listing = .{ .failed = .unauthorized }, .request = .untried },
        .{ .listing_status = 404, .listing_body = "private response", .listing = .{ .failed = .not_found }, .request = .untried },
        .{ .listing_status = 429, .listing_body = "private response", .listing = .{ .failed = .refused }, .request = .untried },
    }) |answer| {
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Fixture.respond, .context = @constCast(&answer) });
        defer peer.stop();
        const policy: connection.Connection = .{
            .name = connection.Name.parse("alpha").?,
            .label = "Alpha",
            .base_url = std.mem.cutSuffix(u8, peer.url(), "/responses").?,
            .credential = .none,
            .headers = &.{},
            .refusals = &.{},
            .formats = &.{
                .{ .family = .responses, .dialect = .@"open-responses/1", .web_search = false },
                .{ .family = .messages, .dialect = .@"anthropic-messages/1", .web_search = false, .path = "/custom" },
            },
            .assign = &.{.{ .models = &.{"alternate-*"}, .family = .messages }},
            .models = .{ .list = .openai, .allow = answer.allow },
        };
        var served: providers.Served = .{ .policy = &policy, .formats = .{}, .credential = .none, .list = .openai };
        var urls: [2][2048]u8 = undefined;
        for (policy.formats, &urls) |endpoint, *buffer| served.formats.put(try connection.resolveEndpoint(&policy, endpoint, buffer));
        if (answer.legacy) served = .{ .formats = .one(.{ .url = peer.url(), .codec = .@"open-responses/1" }), .credential = .none, .list = .openai };
        const observed = try runPeerCheck(Result, Fixture.work, peer, &served);
        try std.testing.expectEqual(answer.listing, observed.listing);
        try std.testing.expectEqual(@as(usize, @intFromBool(answer.request != .untried)), observed.count);
        try Fixture.expectRequest(answer.request, if (observed.count == 0) null else observed.requests[0], answer.codec);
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
            try std.testing.expectEqualStrings(if (answer.codec == .@"anthropic-messages/1") "/v1/custom" else "/v1/responses", request.path.items);
            var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer expected.deinit();
            try encodeRequest(answer.codec, answer.model, &expected.writer);
            try std.testing.expectEqualStrings(expected.written(), request.body.items);
        }
    }
}

test "a check that ran out of time leaves out the models it never asked" {
    const policy: connection.Connection = .{
        .name = connection.Name.parse("alpha").?,
        .label = "Alpha",
        .base_url = "http://127.0.0.1:1/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"open-responses/1", .web_search = false }},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{"draft-model"} },
    };
    var served: providers.Served = .{ .policy = &policy, .formats = .{}, .credential = .none, .list = .openai };
    var url: [2048]u8 = undefined;
    served.formats.put(try connection.resolveEndpoint(&policy, policy.formats[0], &url));
    const io = std.testing.io;
    const cancel: std.atomic.Value(bool) = .init(false);
    const observed = try probe(std.testing.allocator, io, &served, null, .fromNow(io, .{ .raw = .fromSeconds(-1), .clock = .awake }), &cancel, true);
    try std.testing.expect(observed.listing == .failed);
    try std.testing.expectEqual(@as(usize, 0), observed.count);
}

test "a search that finds no format reports the first refusal, or the refusal that ended it" {
    const Peer = @import("http").testing.Peer;
    const Fixture = struct {
        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const other: *const u16 = @ptrCast(@alignCast(peer.options.context.?));
            const path = stream.path.items;
            if (std.mem.eql(u8, stream.method.items, "GET")) return peer.respond(stream, 200, "{\"data\":[{\"id\":\"draft-model\"},{\"id\":\"second-model\"}]}");
            if (std.mem.eql(u8, path, "/v1/responses")) return peer.respond(stream, 400, "{\"error\":{\"message\":\"own words\",\"type\":\"invalid_request_error\"}}");
            peer.respond(stream, if (std.mem.eql(u8, path, "/v1/chat/completions")) other.* else 404, "{}");
        }

        fn work(served: *const providers.Served, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) error{Cancelled}!Result {
            defer done.store(true, .release);
            return probe(std.testing.allocator, std.testing.io, served, null, deadline, cancel, true);
        }
    };
    for ([_]u16{ 404, 200, 401 }) |other| {
        const peer = try Peer.start(std.testing.allocator, .{ .on_request = Fixture.respond, .context = @constCast(&other) });
        defer peer.stop();
        const policy: connection.Connection = .{
            .name = connection.Name.parse("alpha").?,
            .label = "Alpha",
            .base_url = std.mem.cutSuffix(u8, peer.url(), "/responses").?,
            .credential = .none,
            .headers = &.{},
            .refusals = &.{},
            .formats = &.{.{ .family = .responses, .dialect = .@"open-responses/1", .web_search = false }},
            .assign = &.{},
            .models = .{ .list = .openai, .allow = null },
        };
        var served: providers.Served = .{ .policy = &policy, .formats = .{}, .credential = .none, .list = .openai };
        var url: [2048]u8 = undefined;
        served.formats.put(try connection.resolveEndpoint(&policy, policy.formats[0], &url));
        const observed = try runPeerCheck(Result, Fixture.work, peer, &served);
        try std.testing.expectEqual(@as(usize, if (other == 401) 1 else 2), observed.count);
        const request = observed.requests[0];
        if (other != 404) {
            try std.testing.expectEqual(protocol.Codec.@"openai-chat-completions/1", request.codec);
            if (other == 200) try std.testing.expect(request.answer == .accepted) else try std.testing.expectEqual(other, request.answer.rejected.status);
            continue;
        }
        try std.testing.expectEqual(protocol.Codec.@"open-responses/1", request.codec);
        try std.testing.expectEqual(@as(u16, 400), request.answer.rejected.status);
        var line: [@import("outcome_code.zig").max_report_bytes]u8 = undefined;
        try std.testing.expectEqualStrings("invalid_request_error: own words", request.answer.rejected.report.joined(&line));
    }
}

test "connection samples keep the first allowed id per group in listing order up to the limit" {
    var sample: Sample = .{};
    const ids = [_][]const u8{ "a-x", "a-y", "b:1", "a/other", "b:2", "a:other", "a", "d/z", "d:2", "e-a" };
    for (ids) |id| sample.include(id);
    const want = [_][]const u8{ "a-x", "b:1", "a/other", "a:other", "a", "d/z" };
    try std.testing.expectEqual(want.len, sample.count);
    for (sample.models[0..sample.count], want) |*model, expected| try std.testing.expectEqualStrings(expected, model.slice());
}

test "connection attempts follow status and refusal, stopping only for credentials" {
    const policy: connection.Connection = .{ .name = connection.Name.parse("work").?, .label = "Work", .base_url = "http://localhost", .credential = .none, .headers = &.{}, .refusals = &.{}, .formats = &.{}, .assign = &.{}, .models = .{ .list = .openai, .allow = null } };
    const Case = struct { status: u16, line: []const u8 = "", tries: usize = 1, stop: bool = false };
    for ([_]Case{
        .{ .status = 400, .line = "invalid body", .tries = 3 },
        .{ .status = 404, .line = "model unavailable", .tries = 3 },
        .{ .status = 404, .line = "{\"error\":{\"code\":\"model_not_found\",\"message\":\"Not found\"}}", .tries = 3 },
        .{ .status = 405, .tries = 3 },
        .{ .status = 415, .tries = 3 },
        .{ .status = 422, .tries = 3 },
        .{ .status = 401, .stop = true },
        .{ .status = 403 },
        .{ .status = 429 },
        .{ .status = 500 },
        .{ .status = 404, .line = "restricted: unknown path" },
        .{ .status = 401, .line = "restricted model" },
        .{ .status = 401, .line = "no key", .stop = true },
        .{ .status = 400, .line = "bad key", .stop = true },
        .{ .status = 403, .line = "expired", .stop = true },
    }) |case| {
        const refusal = try readRejection(std.testing.allocator, .@"open-responses/1", case.status, case.line, &.{
            .{ .status = 404, .body_contains = "restricted", .means = .refused_for_access },
            .{ .status = 401, .body_contains = "restricted", .means = .refused_for_access },
            .{ .status = 400, .body_contains = "bad key", .means = .key_rejected },
            .{ .status = 403, .body_contains = "expired", .means = .sign_in_required },
        });
        try std.testing.expectEqual(case.stop, refusal.next == .stop);
        var current: protocol.Codec = .@"open-responses/1";
        var attempts: Attempts = .{ .policy = &policy, .find = false };
        try std.testing.expectEqual(null, attempts.next(current, refusal));
        attempts.find = true;
        var tries: usize = 1;
        while (attempts.next(current, refusal)) |codec| {
            tries += 1;
            try std.testing.expect(tries <= case.tries);
            try std.testing.expect(!attempts.tried.contains(connection.codecFamily(codec)));
            current = codec;
        }
        try std.testing.expectEqual(case.tries, tries);
        try std.testing.expectEqual(null, attempts.next(current, .{ .answer = .accepted }));
    }
    try std.testing.expect(Trial.refused(400, null, .quota, .{}).next == .done);
}
