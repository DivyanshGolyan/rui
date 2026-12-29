const DispatchWake = @import("DispatchWake.zig");
const std = @import("std");
const catalog_etag = @import("catalog_etag.zig");
const http = @import("http");
const named_scratch = @import("named_scratch.zig");
const protocol = @import("protocol.zig");
const connection = @import("connection.zig");
const listing_slot = @import("listing_slot.zig");
const ListingSlot = listing_slot.ListingSlot;
const ListingArray = listing_slot.ListingArray;
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const host_headers = @import("host_headers.zig");
const attempt = @import("attempt.zig");
const transport_policy = @import("transport_policy.zig");
const codec_abi = @import("codec_abi.zig");
const codecs = @import("codecs.zig");
const pages = @import("os/pages.zig");

pub const nghttp2_version = http.nghttp2_version;
pub const openssl_version = http.openssl_version;
pub const max_endpoint_bytes = @import("endpoint_value.zig").max_endpoint_bytes;
pub const checkLibraries = http.checkLibraries;

pub const ScratchBudget = @import("ScratchBudget.zig");

pub const PreparedRequest = struct {
    file: std.Io.File,
    length: u64,
    charged: u64,
    structured_output: bool,
    effort_input: ?u32 = null,
    provider: connection.Name,
    codec: protocol.Codec,
    headers: codec_abi.Headers,

    pub fn deinit(self: *PreparedRequest, io: std.Io, budget: ScratchBudget) void {
        self.file.close(io);
        budget.release(self.charged);
        self.* = undefined;
    }
};

pub const hostField = host_headers.hostField;

const content_type: http.Field = .{ .name = host_headers.content_type, .value = "application/json", .borrowed = true };

pub fn requestFields(codec: protocol.Codec, headers: *const codec_abi.Headers, extra: []const http.Field, out: *[http.max_fields]http.Field) error{TooManyProviderHeaders}![]http.Field {
    const count = 1 + @as(usize, headers.count) + extra.len;
    if (count > out.len) return error.TooManyProviderHeaders;
    out[0] = content_type;
    for (out[1..][0..headers.count], 0..) |*field, index|
        field.* = .{ .name = codecs.headerName(codec, headers.name(index)), .value = headers.value(index) };
    @memcpy(out[1 + headers.count ..][0..extra.len], extra);
    return out[0..count];
}

test "the host-owned header list agrees with its owners" {
    for (http.owned_fields) |owned| try std.testing.expect(host_headers.hostField(owned));
    for (std.enums.values(protocol.Codec)) |codec| {
        const name = codecs.manifest(codec).observe.turn_state;
        if (name.len != 0) try std.testing.expect(host_headers.hostField(name));
    }
    try std.testing.expect(host_headers.hostField(host_headers.content_type));
}

pub const max_turn_state_bytes = 4096;

pub const TurnStateSink = struct {
    context: *anyopaque,
    capture: *const fn (context: *anyopaque, key: TurnStateKey, value: []const u8) void,
    replay: *const fn (context: *anyopaque, served: connection.Name, turn_id: u64, owner: RoutingOwner) Replay,
    bind: *const fn (context: *anyopaque, served: connection.Name, owner: RoutingOwner) u64,

    pub const Replay = struct { epoch: u64, value: []const u8 };
};

pub const RoutingOwner = [32]u8;

pub const Routing = struct { turn_id: u64, owner: RoutingOwner };

pub const TurnStateKey = struct {
    provider: connection.Name,
    turn_id: u64,
    epoch: u64,
};

pub fn AllowanceField(comptime T: type) type {
    return union(enum) {
        missing,
        invalid,
        value: T,

        fn add(self: *@This(), value: ?T) void {
            const parsed = value orelse {
                self.* = .invalid;
                return;
            };
            switch (self.*) {
                .missing => self.* = .{ .value = parsed },
                .invalid => {},
                .value => |previous| if (previous != parsed) {
                    self.* = .invalid;
                },
            }
        }
    };
}

pub const AllowanceWindow = struct {
    used: AllowanceField(f64) = .missing,
    minutes: AllowanceField(u64) = .missing,
    reset_at: AllowanceField(u64) = .missing,
};

pub const AccountEmail = struct {
    email: protocol.AccountEmail = .{},

    pub fn of(text: []const u8) AccountEmail {
        var account: AccountEmail = .{};
        if (protocol.plainAccount(text)) account.email.set(text) catch unreachable;
        return account;
    }

    pub fn slice(self: *const AccountEmail) ?[]const u8 {
        const text = self.email.slice();
        return if (text.len == 0) null else text;
    }
};

pub const AllowanceObservation = struct {
    binding: attempt.AttemptBinding,
    provider: connection.Name,
    epoch: u64 = 0,
    status: u16,
    observed_at: i64,
    seen: i64 = 0,
    primary: AllowanceWindow = .{},
    secondary: AllowanceWindow = .{},

    fn field(self: *AllowanceObservation, names: *const codec_abi.ObservedHeaders, name: []const u8, value: []const u8) void {
        const fields = .{
            .{ names.primary_used, &self.primary.used },
            .{ names.secondary_used, &self.secondary.used },
        };
        inline for (fields) |entry| {
            if (entry[0].len != 0 and std.mem.eql(u8, name, entry[0])) {
                const number = std.fmt.parseFloat(f64, value) catch {
                    entry[1].add(null);
                    return;
                };
                entry[1].add(if (std.math.isFinite(number) and number >= 0) number else null);
                return;
            }
        }
        const integers = .{
            .{ names.primary_minutes, &self.primary.minutes },
            .{ names.primary_reset_at, &self.primary.reset_at },
            .{ names.secondary_minutes, &self.secondary.minutes },
            .{ names.secondary_reset_at, &self.secondary.reset_at },
        };
        inline for (integers) |entry| {
            if (entry[0].len != 0 and std.mem.eql(u8, name, entry[0])) {
                const number = std.fmt.parseUnsigned(u64, value, 10) catch {
                    entry[1].add(null);
                    return;
                };
                entry[1].add(if (number > 0) number else null);
                return;
            }
        }
    }
};

pub const AllowanceSource = struct { binding: attempt.AttemptBinding, provider: connection.Name, epoch: u64 = 0 };

pub const HeaderObservation = struct {
    turn_state: ?TurnStateSink = null,
};

pub const Formats = struct {
    by_family: std.EnumMap(connection.Family, connection.Resolved) = .empty,

    pub fn one(format: connection.Resolved) Formats {
        var formats: Formats = .{};
        formats.put(format);
        return formats;
    }

    pub fn testingResponses(target: []const u8) Formats {
        if (!@import("builtin").is_test) @compileError("test-only Responses format");
        return .one(.{ .url = target, .codec = .@"openai-responses/2" });
    }

    pub fn url(self: *const Formats, family: connection.Family) ?[]const u8 {
        return (self.by_family.get(family) orelse return null).url;
    }

    pub fn put(self: *Formats, format: connection.Resolved) void {
        self.by_family.put(format.family(), format);
    }

    pub fn only(self: *const Formats) connection.Resolved {
        std.debug.assert(self.by_family.count() == 1);
        for (std.enums.values(connection.Family)) |family| {
            if (self.by_family.get(family)) |format| return format;
        }
        unreachable;
    }
};

pub const Endpoints = connection_names.NameArray(Formats);

pub const Options = struct {
    endpoints: Endpoints,
    ca_file: ?[]const u8 = null,
    capacity: usize,
    inactivity_seconds: i64,
    observation: HeaderObservation = .{},
    scratch_path: []const u8,
    budget: ScratchBudget,
    credentials: *Credentials,
    listing_urls: ListingArray(?[]const u8) = .initFill(null),
    wake: ?DispatchWake.Sender = null,
};

pub fn listingFailure(err: anyerror) protocol.ModelRefreshCause {
    return switch (err) {
        error.ListingTransportFailed, error.ListingUnavailable => .no_answer,
        error.ListingUnauthorized => .unauthorized,
        error.ListingNotFound => .not_found,
        error.ListingRefused => .refused,
        else => .unreadable,
    };
}

pub const ListingFetch = struct {
    stream: http.Stream,
    finished: bool,
    etag: ?catalog_etag.Etag = null,

    pub fn answer(self: *const ListingFetch, response: []const u8, not_modified: bool) ![]const u8 {
        if (self.stream.end().?.cause != .complete) return error.ListingTransportFailed;
        return switch (self.stream.status() orelse return error.ListingTransportFailed) {
            200 => response[0..@intCast(self.stream.responseLength())],
            304 => if (not_modified) response[0..@intCast(self.stream.responseLength())] else error.ListingRefused,
            401, 403 => error.ListingUnauthorized,
            404 => error.ListingNotFound,
            else => error.ListingRefused,
        };
    }
};

pub const Faults = struct {
    request_read: bool = false,
    response_acquire: bool = false,
    response_unlink: bool = false,
    response_write: bool = false,
};

pub const Completion = struct {
    transfer: *Transfer,
    fact: @import("diagnostic.zig").Fact,
    outcome: transport_policy.TransferOutcome,
    queued_after: usize,
};

pub const ProtocolObservation = struct {
    new_connections: u1,
    replays: u8,
};

pub const SharedCredential = struct {
    next: ?*SharedCredential,
    users: u32,
    authorization_len: u32,
    account_id_len: u32,

    const scheme = "Bearer ";

    pub fn headerValue(self: *SharedCredential, placement: connection.Key.Placement) []const u8 {
        const value = self.authorization();
        return switch (placement) {
            .bearer => value,
            .@"x-api-key" => value[scheme.len..],
        };
    }

    fn authorization(self: *SharedCredential) []const u8 {
        return self.bytes()[0..self.authorization_len];
    }

    pub fn accountId(self: *SharedCredential) []const u8 {
        return self.bytes()[self.authorization_len..];
    }

    fn bytes(self: *SharedCredential) []u8 {
        return self.allocation()[@sizeOf(SharedCredential)..];
    }

    fn allocation(self: *SharedCredential) []align(@alignOf(SharedCredential)) u8 {
        const base: [*]align(@alignOf(SharedCredential)) u8 = @ptrCast(self);
        return base[0 .. @sizeOf(SharedCredential) + self.authorization_len + self.account_id_len];
    }
};

pub const Credentials = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    head: ?*SharedCredential = null,

    pub fn deinit(self: *Credentials) void {
        std.debug.assert(self.head == null);
        self.* = undefined;
    }

    pub fn share(self: *Credentials, access_token: []const u8, account_id: []const u8) error{OutOfMemory}!*SharedCredential {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const scheme = SharedCredential.scheme;
        var node = self.head;
        while (node) |shared| : (node = shared.next) {
            const authorization = shared.authorization();
            if (authorization.len == scheme.len + access_token.len and
                std.mem.eql(u8, authorization[scheme.len..], access_token) and
                std.mem.eql(u8, shared.accountId(), account_id))
            {
                shared.users += 1;
                return shared;
            }
        }
        const authorization_len = scheme.len + access_token.len;
        const memory = try self.allocator.alignedAlloc(u8, .of(SharedCredential), @sizeOf(SharedCredential) + authorization_len + account_id.len);
        const shared: *SharedCredential = @ptrCast(memory.ptr);
        shared.* = .{
            .next = self.head,
            .users = 1,
            .authorization_len = @intCast(authorization_len),
            .account_id_len = @intCast(account_id.len),
        };
        const destination = shared.bytes();
        @memcpy(destination[0..scheme.len], scheme);
        @memcpy(destination[scheme.len..authorization_len], access_token);
        @memcpy(destination[authorization_len..], account_id);
        self.head = shared;
        return shared;
    }

    pub fn release(self: *Credentials, shared: *SharedCredential) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        shared.users -= 1;
        if (shared.users != 0) return;
        var link = &self.head;
        while (link.* != shared) link = &link.*.?.next;
        link.* = shared.next;
        const memory = shared.allocation();
        std.crypto.secureZero(u8, memory);
        self.allocator.free(memory);
    }
};

pub const Reactor = struct {
    comptime {
        const required_origins = connection.max_served + ListingSlot.count;
        if (http.max_endpoints < required_origins)
            @compileError("provider requests and independent listings exceed H2 origin capacity");
    }

    const FamilyEndpoints = std.EnumMap(connection.Family, http.Endpoint);
    const endpoint_limit = connection.max_served * std.enums.values(connection.Family).len + ListingSlot.count;

    client: http.Client,
    endpoints: connection_names.NameArray(FamilyEndpoints),
    io: std.Io,
    observation: HeaderObservation,
    scratch_path: []const u8,
    budget: ScratchBudget,
    credentials: *Credentials,
    listing_endpoints: ListingArray(?http.Endpoint),
    catalog_endpoint_error: ?http.EndpointError,
    listings: ListingArray(?*ListingFetch),
    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    failure: ?http.DriveError = null,
    wake: ?DispatchWake.Sender,

    pub fn bindOwner(self: *Reactor, served: connection.Name, owner: RoutingOwner) u64 {
        const table = self.observation.turn_state orelse return 0;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return table.bind(table.context, served, owner);
    }

    pub fn init(self: *Reactor, allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
        return self.initWithProxy(allocator, io, options, http.proxyFromEnvironment());
    }

    pub fn initForTesting(self: *Reactor, allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
        if (!@import("builtin").is_test) @compileError("test-only direct Reactor initialization");
        return self.initWithProxy(allocator, io, options, null);
    }

    fn initWithProxy(self: *Reactor, allocator: std.mem.Allocator, io: std.Io, options: Options, proxy: ?http.Proxy) !void {
        if (options.inactivity_seconds <= 0) return error.InvalidTransportTimeout;
        const interval_ns = std.math.mul(u64, @intCast(options.inactivity_seconds), std.time.ns_per_s) catch
            return error.InvalidTransportTimeout;
        if (options.ca_file) |path| if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidProviderCaFile;
        self.* = .{
            .client = undefined,
            .endpoints = .{},
            .io = io,
            .observation = options.observation,
            .scratch_path = options.scratch_path,
            .budget = options.budget,
            .credentials = options.credentials,
            .listing_endpoints = .initFill(null),
            .catalog_endpoint_error = null,
            .listings = .initFill(null),
            .wake = options.wake,
        };
        var streams = options.capacity;
        for (options.listing_urls.values) |url| {
            streams = std.math.add(usize, streams, @intFromBool(url != null)) catch return error.TransportCapacityTooLarge;
        }
        try self.client.init(allocator, io, .{
            .endpoint_limit = endpoint_limit,
            .stream_capacity = std.math.cast(u32, streams) orelse return error.TransportCapacityTooLarge,
            .inactivity_ns = interval_ns,
            .connect_timeout_ns = interval_ns,
            .trust = if (options.ca_file) |path| .{ .ca_file = path } else .system,
            .proxy = proxy,
        });
        errdefer self.client.deinit();
        for (options.endpoints.names[0..options.endpoints.len], options.endpoints.values[0..options.endpoints.len]) |name, formats| {
            var registered: FamilyEndpoints = .empty;
            for (std.enums.values(connection.Family)) |family| {
                const format = formats.by_family.get(family) orelse continue;
                registered.put(family, try self.client.addEndpoint(format.url));
            }
            try self.endpoints.set(name, registered);
        }
        for (options.listing_urls.values, &self.listing_endpoints.values, ListingSlot.all) |url, *endpoint, kind| {
            if (url) |value| endpoint.* = self.client.addEndpoint(value) catch |err| {
                if (kind != .catalog) return err;
                self.catalog_endpoint_error = err;
                continue;
            };
        }
    }

    pub fn requestEndpoint(self: *const Reactor, name: connection.Name, codec: connection.Codec) error{IncompatibleConnection}!http.Endpoint {
        const registered = self.endpoints.find(name) orelse return error.IncompatibleConnection;
        return registered.get(connection.codecFamily(codec)) orelse error.IncompatibleConnection;
    }

    pub fn startListing(self: *Reactor, kind: ListingSlot, fetch: *ListingFetch, fields: []const http.Field, response: []u8) !void {
        return self.startFetch(kind, fetch, .get, fields, "", response);
    }

    pub fn startProbe(self: *Reactor, kind: ListingSlot, fetch: *ListingFetch, fields: []const http.Field, body: []const u8, response: []u8) !void {
        return self.startFetch(kind, fetch, .post, fields, body, response);
    }

    fn startFetch(self: *Reactor, kind: ListingSlot, fetch: *ListingFetch, method: http.Method, fields: []const http.Field, body: []const u8, response: []u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.unlockWaking();
        std.debug.assert(self.listings.get(kind) == null);
        fetch.* = .{ .stream = .idle, .finished = false };
        try self.client.prepare(&fetch.stream, .{
            .endpoint = self.listing_endpoints.get(kind).?,
            .method = method,
            .fields = fields,
            .body = .{ .bytes = body },
            .sink = .{ .buffer = response },
        });
        self.listings.set(kind, fetch);
        self.client.launch(&fetch.stream);
    }

    pub fn finishedListing(self: *Reactor, kind: ListingSlot) ?*ListingFetch {
        const fetch = self.listings.get(kind) orelse return null;
        return if (fetch.finished) fetch else null;
    }

    pub fn waitForListing(self: *Reactor, kind: ListingSlot, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) !*const ListingFetch {
        return self.waitForFetch(kind, deadline, cancel, false);
    }

    pub fn waitForProbe(self: *Reactor, kind: ListingSlot, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) !*const ListingFetch {
        return self.waitForFetch(kind, deadline, cancel, true);
    }

    fn waitForFetch(self: *Reactor, kind: ListingSlot, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool), accepted_at_head: bool) !*const ListingFetch {
        while (true) {
            if (cancel.load(.acquire)) return error.Cancelled;
            if (deadline.durationFromNow(self.io).raw.toMilliseconds() <= 0) return error.ListingTransportFailed;
            self.client.drive(self) catch return error.ListingTransportFailed;
            const completion = try self.nextCompletion(false);
            std.debug.assert(completion == null);
            if (self.finishedListing(kind)) |fetch| return fetch;
            if (accepted_at_head) if (self.listings.get(kind)) |fetch| if (fetch.stream.status()) |status| if (status / 100 == 2) return fetch;
            self.client.waitForProgress(deadline, cancel.load(.acquire), .down) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                error.Timeout, error.PollFailed => return error.ListingTransportFailed,
            };
        }
    }

    pub fn listingPending(self: *const Reactor) bool {
        for (self.listings.values) |fetch| if (fetch != null) return true;
        return false;
    }

    pub fn endListing(self: *Reactor, kind: ListingSlot) void {
        const fetch = self.listings.get(kind) orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.unlockWaking();
        self.client.cancel(&fetch.stream);
        fetch.stream.deinit();
        self.listings.set(kind, null);
        if (kind == .catalog) self.client.retireConnections(self.listing_endpoints.get(kind).?);
    }

    pub fn deinit(self: *Reactor) void {
        std.debug.assert(!self.listingPending());
        self.client.deinit();
        self.* = undefined;
    }

    pub fn launch(self: *Reactor, transfer: *Transfer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.unlockWaking();
        self.launchLocked(transfer);
    }

    pub fn submit(self: *Reactor, transfer: *Transfer, context: anytype, comptime consume: anytype) !void {
        if (!self.mutex.tryLock()) return error.LaunchDeferred;
        defer self.unlockWaking();
        if (self.stopping or self.failure != null) return error.HostDispatchSuppressed;
        try consume(context);
        self.launchLocked(transfer);
    }

    fn launchLocked(self: *Reactor, transfer: *Transfer) void {
        if (transfer.timing) |timing| timing.begin(std.Io.Clock.awake.now(self.io));
        self.client.launch(&transfer.stream);
    }

    pub noinline fn serve(self: *Reactor) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping) {
            self.client.drive(self) catch |err| return self.fail(err);
            if (self.client.finishedCount() != 0) self.signalFinished();
            const armed = self.client.armWait(std.math.maxInt(u32));
            self.mutex.unlock(self.io);
            const blocked = armed.block();
            self.mutex.lockUncancelable(self.io);
            blocked catch |err| return self.fail(err);
        }
    }

    fn fail(self: *Reactor, err: http.DriveError) void {
        self.failure = err;
        self.signalFinished();
    }

    fn signalFinished(self: *Reactor) void {
        if (self.wake) |wake| wake.signal();
    }

    pub fn stop(self: *Reactor) void {
        self.mutex.lockUncancelable(self.io);
        defer self.unlockWaking();
        self.stopping = true;
    }

    pub fn failed(self: *Reactor) ?http.DriveError {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.failure;
    }

    fn unlockWaking(self: *Reactor) void {
        self.mutex.unlock(self.io);
        self.client.wake();
    }

    pub fn finishedCount(self: *Reactor) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.client.finishedCount();
    }

    pub fn finishedModelCount(self: *Reactor) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var listings: ListingArray(Finished) = .initFill(.{});
        for (self.listings.values, &listings.values) |maybe, *seen| if (maybe) |fetch| {
            seen.* = .{ .ended = fetch.stream.end() != null, .collected = fetch.finished };
        };
        return modelsAmongFinished(self.client.finishedCount(), &listings.values);
    }

    pub fn hasConnections(self: *Reactor) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.client.hasConnections();
    }

    pub fn nextCompletion(self: *Reactor, fail_seal: bool) error{InvalidHttpEvidence}!?Completion {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stream = next: while (self.client.nextFinished()) |stream| {
            for (self.listings.values) |listing| {
                if (listing) |fetch| if (stream == &fetch.stream) {
                    fetch.finished = true;
                    continue :next;
                };
            }
            break :next stream;
        } else return null;
        const transfer: *Transfer = @fieldParentPtr("stream", stream);
        var outcome = try transfer.outcome();
        switch (outcome) {
            .transport_finished => |evidence| if (evidence.disposition.retainsResponse()) {
                transfer.response.seal(self.io, fail_seal, stream.responseLength()) catch {
                    outcome = .{ .response_capture_failed = .seal_failed };
                };
            },
            else => {},
        }
        return .{
            .transfer = transfer,
            .fact = @import("provider_diagnostics.zig").transfer(stream.end().?, stream.status(), outcome),
            .outcome = outcome,
            .queued_after = self.client.finishedCount(),
        };
    }

    pub fn observe(self: *Reactor, stream: *http.Stream, event: http.Event) http.Verdict {
        for (self.listings.values, ListingSlot.all) |listing, kind| {
            if (listing) |fetch| if (stream == &fetch.stream) {
                if (kind == .catalog and event == .head and event.head.kind == .final) switch (catalog_etag.read(fetch.etag, event.head.fields)) {
                    .keep => |etag| fetch.etag = etag,
                    .refuse => return .refuse,
                };
                return .accept;
            };
        }
        const transfer: *Transfer = @fieldParentPtr("stream", stream);
        if (event == .head or event == .body) {
            if (transfer.timing) |timing| timing.responseEvent(std.Io.Clock.awake.now(self.io));
        }
        switch (event) {
            .head => |head| {
                transfer.releaseCredential();
                if (head.kind != .final) return .accept;
                const now_seconds = std.Io.Clock.real.now(self.io).toSeconds();
                if (transfer.headers.readFinal(head, transfer.observe, self.observation.turn_state, now_seconds) == .refuse) return .refuse;
                if (transfer.allowance == null) if (transfer.allowance_source) |source| {
                    var snapshot: AllowanceObservation = .{
                        .binding = source.binding,
                        .provider = source.provider,
                        .epoch = source.epoch,
                        .status = head.status,
                        .observed_at = now_seconds,
                        .seen = @intCast(std.Io.Clock.awake.now(self.io).nanoseconds),
                    };
                    for (head.fields) |field| snapshot.field(transfer.observe, field.name, field.value);
                    transfer.allowance = snapshot;
                };
                return .accept;
            },
            .body => |length| {
                const next = std.math.add(u64, transfer.response.length, length) catch return .refuse;
                if (next > transfer.response.charged) {
                    if (!self.budget.allocate(next - transfer.response.charged)) return .refuse;
                    transfer.response.charged = next;
                }
                transfer.response.length = next;
                return .accept;
            },
            .body_retired => {
                transfer.retireRequest();
                return .accept;
            },
        }
    }
};

pub const ResponseCapture = struct {
    file: std.Io.File,
    readonly: ?std.Io.File,
    length: u64 = 0,
    charged: u64 = 0,
    workspace: []align(std.heap.page_size_min) u8 = &.{},

    pub fn init(
        io: std.Io,
        scratch_path: []const u8,
        budget: ScratchBudget,
        binding: attempt.AttemptBinding,
        fail_acquire: bool,
        fail_unlink: bool,
        retained: *?named_scratch.Owner,
        reserve_bytes: usize,
    ) !ResponseCapture {
        retained.* = null;
        if (fail_acquire) return error.InjectedResponseAcquireFailure;
        var scratch = try std.Io.Dir.cwd().openDir(io, scratch_path, .{});
        defer scratch.close(io);
        var name_buffer: [96]u8 = undefined;
        const name = try named_scratch.NumericName.response.format(
            &name_buffer,
            binding.operation_id,
            binding.attempt_ordinal,
        );
        const file = try scratch.createFile(io, name, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        });
        const readonly = scratch.openFile(io, name, .{}) catch |err| {
            retained.* = .init(io, file, null, name, budget, 0, .native);
            return err;
        };
        if (fail_unlink) {
            retained.* = .init(io, file, readonly, name, budget, 0, .injected_failure);
            return error.InjectedResponseUnlinkFailure;
        }
        scratch.deleteFile(io, name) catch |err| {
            retained.* = .init(io, file, readonly, name, budget, 0, .native);
            return err;
        };
        errdefer file.close(io);
        errdefer readonly.close(io);
        if (reserve_bytes != 0 and !budget.allocate(reserve_bytes)) return error.ResponseScratchExhausted;
        errdefer budget.release(reserve_bytes);
        if (reserve_bytes != 0) try file.setLength(io, reserve_bytes);
        const workspace = try pages.mapWritable(io, file, reserve_bytes);
        return .{ .file = file, .readonly = readonly, .charged = reserve_bytes, .workspace = workspace };
    }

    fn sink(self: *const ResponseCapture, fail_write: bool) http.Sink {
        return .{ .file = if (fail_write) self.readonly.?.handle else self.file.handle };
    }

    pub fn seal(self: *ResponseCapture, io: std.Io, fail: bool, written: u64) !void {
        std.debug.assert(self.readonly != null);
        if (fail) return error.InjectedResponseSealFailure;
        if (self.length != written or self.charged != @max(@as(u64, self.workspace.len), written) or
            try self.file.length(io) != self.charged) return error.ResponseSealFailed;
        if (self.workspace.len == 0) {
            self.file.close(io);
            self.file = self.readonly.?;
        } else {
            self.readonly.?.close(io);
        }
        self.readonly = null;
    }

    pub fn deinit(self: *ResponseCapture, io: std.Io, budget: ScratchBudget) void {
        if (self.workspace.len != 0) pages.unmapReadOnly(self.workspace);
        self.file.close(io);
        if (self.readonly) |readonly| readonly.close(io);
        budget.release(self.charged);
        self.* = undefined;
    }
};

pub const SealedResponse = struct {
    io: std.Io,
    file: std.Io.File,
    length: u64,
    charged: u64,
    budget: ScratchBudget,
    workspace: []align(std.heap.page_size_min) u8 = &.{},

    pub fn state(self: *const SealedResponse, comptime T: type) *T {
        std.debug.assert(self.workspace.len >= @sizeOf(T));
        return @ptrCast(@alignCast(self.workspace.ptr));
    }

    pub fn deinit(self: *SealedResponse) void {
        if (self.workspace.len != 0) pages.unmapReadOnly(self.workspace);
        self.file.close(self.io);
        self.budget.release(self.charged);
        self.* = undefined;
    }
};

pub const RetryDelay = transport_policy.RetryDelay;

const RetryFields = struct {
    after: RetryDelay = .{},
    after_ms: ?u64 = null,
    should_retry: ?bool = null,

    fn consume(self: *RetryFields, name: []const u8, value: []const u8, now_seconds: i64) bool {
        // RFC 9113 8.2.1: field names are lowercase, and nghttp2 enforces it.
        if (std.mem.eql(u8, name, "retry-after")) {
            if (transport_policy.parseRetryAfter(value, now_seconds)) |constraint| switch (constraint) {
                .delay_ms => |delay| self.after.ms = @max(self.after.ms orelse 0, delay),
                .deadline_ms => |deadline| self.after.deadline_ms = @max(self.after.deadline_ms orelse 0, deadline),
            };
        } else if (std.mem.eql(u8, name, "retry-after-ms")) {
            if (transport_policy.parseRetryAfterMs(value, now_seconds)) |delay| self.after_ms = @max(self.after_ms orelse 0, delay);
        } else if (std.mem.eql(u8, name, "x-should-retry")) {
            if (std.mem.eql(u8, value, "false")) self.should_retry = false;
            if (std.mem.eql(u8, value, "true") and self.should_retry == null) self.should_retry = true;
        } else return false;
        return true;
    }

    fn retryDelay(self: RetryFields) RetryDelay {
        return if (self.after_ms) |ms| .{ .ms = ms } else self.after;
    }
};

const HeaderContext = struct {
    observed: Observed = .{},
    turn_state: ?TurnStateKey = null,
    should_retry: ?bool = null,
    delay: RetryDelay = .{},
    local_failure: bool = false,

    fn readFinal(self: *HeaderContext, head: http.Head, names: *const codec_abi.ObservedHeaders, turn_state_sink: ?TurnStateSink, now_seconds: i64) http.Verdict {
        var retry: RetryFields = .{};
        var verdict: http.Verdict = .accept;
        var want_turn_state = head.status >= 200 and head.status < 300;
        fields: for (head.fields) |field| {
            const value = std.mem.trim(u8, field.value, " \t");
            if (retry.consume(field.name, value, now_seconds)) continue;
            if (verdict == .refuse) continue;
            if (names.turn_state.len != 0 and std.mem.eql(u8, field.name, names.turn_state)) {
                if (!want_turn_state) continue;
                want_turn_state = false;
                if (value.len == 0 or value.len > max_turn_state_bytes) continue;
                for (value) |byte| if (!std.ascii.isPrint(byte)) continue :fields;
                if (turn_state_sink) |sink| if (self.turn_state) |key| sink.capture(sink.context, key, value);
                continue;
            }
            self.observed.capture(names, field.name, value) catch |err| {
                if (err == error.OutOfMemory) self.local_failure = true;
                verdict = .refuse;
            };
        }
        self.should_retry = retry.should_retry;
        self.delay = retry.retryDelay();
        return verdict;
    }

    fn outcome(self: *const HeaderContext, cause: transport_policy.Cause, status: ?u16) error{InvalidHttpEvidence}!transport_policy.TransferOutcome {
        return transport_policy.outcome(.{
            .cause = cause,
            .status = status,
            .headers_local_failure = self.local_failure,
            .should_retry = self.should_retry,
            .retry_after_ms = self.delay.ms,
            .retry_after_deadline_ms = self.delay.deadline_ms,
        });
    }
};

const Observed = struct {
    const Name = enum { request_id, model, alternate_model };
    const capacity = std.EnumArray(Name, usize).init(.{
        .request_id = 256,
        .model = protocol.max_model_bytes,
        .alternate_model = protocol.max_model_bytes,
    });
    const Span = struct { start: u16 = 0, len: u16 = 0 };

    bytes: []u8 = &.{},
    spans: std.EnumArray(Name, Span) = .initFill(.{}),

    fn get(self: *const Observed, name: Name) []const u8 {
        const span = self.spans.get(name);
        return self.bytes[span.start..][0..span.len];
    }

    fn capture(self: *Observed, names: *const codec_abi.ObservedHeaders, field: []const u8, value: []const u8) error{ InvalidValue, OutOfMemory }!void {
        const name: Name = if (names.request_id.len != 0 and std.mem.eql(u8, field, names.request_id))
            .request_id
        else if (names.model.len != 0 and std.mem.eql(u8, field, names.model))
            .model
        else if (names.alternate_model.len != 0 and std.mem.eql(u8, field, names.alternate_model))
            .alternate_model
        else
            return;
        if (value.len == 0 or value.len > capacity.get(name) or !std.unicode.utf8ValidateSlice(value)) return error.InvalidValue;
        if (self.spans.get(name).len != 0)
            return if (std.mem.eql(u8, self.get(name), value)) {} else error.InvalidValue;
        const start = self.bytes.len;
        self.bytes = try std.heap.c_allocator.realloc(self.bytes, start + value.len);
        @memcpy(self.bytes[start..], value);
        self.spans.set(name, .{ .start = @intCast(start), .len = @intCast(value.len) });
    }

    fn deinit(self: *Observed) void {
        std.heap.c_allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const AttemptTiming = @import("model_timing.zig").Attempt;

pub const Transfer = struct {
    timing: ?*AttemptTiming = null,
    stream: http.Stream,
    reactor: *Reactor,
    observe: *const codec_abi.ObservedHeaders,
    request: RetainedRequest,
    request_open: bool = true,
    response: ResponseCapture,
    response_owned: bool = true,
    headers: HeaderContext,
    credential: ?*SharedCredential,
    allowance_source: ?AllowanceSource = null,
    allowance: ?AllowanceObservation = null,

    pub const StartOptions = struct {
        fields: []const http.Field = &.{},
        credential: ?*SharedCredential = null,
        routing: ?Routing = null,
        faults: Faults = .{},
        timing: ?*AttemptTiming = null,
        response_workspace_bytes: usize = 0,
        observe_allowance: bool = false,
    };

    const RetainedRequest = struct {
        file: std.Io.File,
        charged: u64,
        structured_output: bool,
        effort_input: ?u32 = null,
        codec: protocol.Codec,
    };

    pub fn allowanceEpoch(self: *const Transfer) ?u64 {
        return if (self.allowance_source) |source| source.epoch else null;
    }

    pub fn start(
        self: *Transfer,
        reactor: *Reactor,
        request: *const PreparedRequest,
        binding: attempt.AttemptBinding,
        options: StartOptions,
        retained_response: *?named_scratch.Owner,
    ) !void {
        errdefer if (options.credential) |shared| reactor.credentials.release(shared);
        var fields: [http.max_fields]http.Field = undefined;
        var count = (try requestFields(request.codec, &request.headers, options.fields, &fields)).len;
        if (count + @intFromBool(options.routing != null) > http.max_fields) return error.TooManyProviderHeaders;
        const endpoint = try reactor.requestEndpoint(request.provider, request.codec);
        const response = ResponseCapture.init(
            reactor.io,
            reactor.scratch_path,
            reactor.budget,
            binding,
            options.faults.response_acquire,
            options.faults.response_unlink,
            retained_response,
            options.response_workspace_bytes,
        ) catch return error.ResponseCaptureAcquisitionFailed;
        self.* = .{
            .stream = .idle,
            .reactor = reactor,
            .observe = &codecs.manifest(request.codec).observe,
            .request = .{ .file = request.file, .charged = request.charged, .structured_output = request.structured_output, .effort_input = request.effort_input, .codec = request.codec },
            .response = response,
            .headers = .{},
            .credential = options.credential,
            .timing = options.timing,
            .allowance_source = if (options.observe_allowance)
                .{ .binding = binding, .provider = request.provider }
            else
                null,
        };
        errdefer {
            self.response.deinit(reactor.io, reactor.budget);
            self.* = undefined;
        }
        reactor.mutex.lockUncancelable(reactor.io);
        defer reactor.mutex.unlock(reactor.io);
        if (options.routing) |routing| if (reactor.observation.turn_state) |table| {
            const replay = table.replay(table.context, request.provider, routing.turn_id, routing.owner);
            self.headers.turn_state = .{ .provider = request.provider, .turn_id = routing.turn_id, .epoch = replay.epoch };
            if (self.allowance_source) |*source| source.epoch = replay.epoch;
            const name = self.observe.turn_state;
            if (name.len != 0 and replay.value.len != 0) {
                fields[count] = .{ .name = name, .value = replay.value };
                count += 1;
            }
        };
        try reactor.client.prepare(&self.stream, .{
            .endpoint = endpoint,
            .fields = fields[0..count],
            .body = .{ .file = .{
                .handle = request.file.handle,
                .length = request.length + @intFromBool(options.faults.request_read),
            } },
            .sink = self.response.sink(options.faults.response_write),
        });
    }

    pub fn deinit(self: *Transfer) void {
        const reactor = self.reactor;
        reactor.mutex.lockUncancelable(reactor.io);
        defer reactor.unlockWaking();
        reactor.client.cancel(&self.stream);
        self.stream.deinit();
        self.retireRequest();
        self.headers.observed.deinit();
        if (self.response_owned) self.response.deinit(reactor.io, reactor.budget);
        self.releaseCredential();
        self.* = undefined;
    }

    fn releaseCredential(self: *Transfer) void {
        const shared = self.credential orelse return;
        self.credential = null;
        self.reactor.credentials.release(shared);
    }

    fn retireRequest(self: *Transfer) void {
        if (!self.request_open) return;
        self.request_open = false;
        self.request.file.close(self.reactor.io);
        self.reactor.budget.release(self.request.charged);
    }

    pub fn rateLimit(self: *const Transfer) ?RetryDelay {
        return if (self.stream.status() == 429) self.headers.delay else null;
    }

    fn outcome(self: *const Transfer) error{InvalidHttpEvidence}!transport_policy.TransferOutcome {
        const end = self.stream.end().?;
        return self.headers.outcome(@import("provider_diagnostics.zig").policyCause(end.cause), self.stream.status());
    }

    pub fn takeResponse(self: *Transfer) SealedResponse {
        std.debug.assert(self.response_owned);
        std.debug.assert(self.response.readonly == null);
        self.response_owned = false;
        return .{
            .io = self.reactor.io,
            .file = self.response.file,
            .length = self.response.length,
            .charged = self.response.charged,
            .budget = self.reactor.budget,
            .workspace = self.response.workspace,
        };
    }

    pub fn capturedResponse(self: *const Transfer) struct { file: std.Io.File, length: u64 } {
        std.debug.assert(self.response_owned);
        return .{ .file = self.response.file, .length = if (self.response.readonly == null) self.response.length else self.stream.responseLength() };
    }

    pub fn requestId(self: *const Transfer) []const u8 {
        return self.headers.observed.get(.request_id);
    }

    pub fn routedTurn(self: *const Transfer) ?TurnStateKey {
        return self.headers.turn_state;
    }

    pub fn protocolObservation(self: *const Transfer) ProtocolObservation {
        return .{
            .new_connections = @intFromBool(self.stream.openedConnection()),
            .replays = self.stream.replays(),
        };
    }

    const ModelHeaders = struct {
        openai: protocol.Bounded(protocol.max_model_bytes) = .{},
        alternate: protocol.Bounded(protocol.max_model_bytes) = .{},
    };

    pub fn modelHeaders(self: *const Transfer) ModelHeaders {
        var headers: ModelHeaders = .{};
        headers.openai.set(self.headers.observed.get(.model)) catch unreachable;
        headers.alternate.set(self.headers.observed.get(.alternate_model)) catch unreachable;
        return headers;
    }

    pub fn hasStructuredOutput(self: *const Transfer) bool {
        return self.request.structured_output;
    }

    pub fn codec(self: *const Transfer) protocol.Codec {
        return self.request.codec;
    }
};

pub const validateEndpoint = @import("endpoint_value.zig").validateEndpoint;

test "idle reactor reports zero finished transfers and no completion" {
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: Reactor = undefined;
    try reactor.init(std.testing.allocator, std.testing.io, .{
        .credentials = &credentials,
        .endpoints = builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }),
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = .{ .used = &used, .limit = 1 },
    });
    defer reactor.deinit();
    const transport = try std.Thread.spawn(.{}, Reactor.serve, .{&reactor});
    try std.testing.expectEqual(@as(usize, 0), reactor.finishedCount());
    try std.testing.expectEqual(@as(?Completion, null), try reactor.nextCompletion(false));
    reactor.stop();
    transport.join();
    try std.testing.expectEqual(@as(?http.DriveError, null), reactor.failed());
}

test "EXR-109 Reactor signals the dispatch wake it was given when a failure is recorded, and no other" {
    for ([_]bool{ false, true }) |given| {
        var used: std.atomic.Value(u64) = .init(0);
        var event = try DispatchWake.init();
        defer event.deinit();
        var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer credentials.deinit();
        var reactor: Reactor = undefined;
        try reactor.initForTesting(std.testing.allocator, std.testing.io, .{
            .credentials = &credentials,
            .endpoints = .{},
            .capacity = 1,
            .inactivity_seconds = 1,
            .scratch_path = "/nonexistent",
            .budget = .{ .used = &used, .limit = 1 },
            .wake = if (given) event.sender() else null,
        });
        defer reactor.deinit();
        reactor.fail(error.PollFailed);
        try std.testing.expectEqual(given, event.isSet());
        try std.testing.expectEqual(@as(?http.DriveError, error.PollFailed), reactor.failed());
    }
}

test "Reactor refuses a non-positive or overflowing inactivity, an unusable CA path and more streams than the client holds" {
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    const max_seconds: i64 = @intCast(std.math.maxInt(u64) / std.time.ns_per_s);
    const Row = struct { inactivity_seconds: i64 = 1, ca_file: ?[]const u8 = null, capacity: usize = 1, listing: bool = false, want: anyerror };
    for ([_]Row{
        .{ .inactivity_seconds = 0, .want = error.InvalidTransportTimeout },
        .{ .inactivity_seconds = -1, .ca_file = "", .want = error.InvalidTransportTimeout },
        .{ .inactivity_seconds = max_seconds + 1, .want = error.InvalidTransportTimeout },
        .{ .ca_file = "", .want = error.InvalidProviderCaFile },
        .{ .ca_file = "/etc/ca\x00.pem", .capacity = std.math.maxInt(usize), .listing = true, .want = error.InvalidProviderCaFile },
        .{ .capacity = @as(usize, std.math.maxInt(u32)) + 1, .want = error.TransportCapacityTooLarge },
        .{ .capacity = std.math.maxInt(u32), .listing = true, .want = error.TransportCapacityTooLarge },
        .{ .capacity = std.math.maxInt(usize), .listing = true, .want = error.TransportCapacityTooLarge },
    }) |row| {
        var listing_urls: ListingArray(?[]const u8) = .initFill(null);
        if (row.listing) listing_urls.set(.catalog, "http://127.0.0.1:4/catalog");
        var reactor: Reactor = undefined;
        try std.testing.expectError(row.want, reactor.initForTesting(std.testing.allocator, std.testing.io, .{
            .credentials = &credentials,
            .endpoints = .{},
            .ca_file = row.ca_file,
            .capacity = row.capacity,
            .inactivity_seconds = row.inactivity_seconds,
            .scratch_path = "/nonexistent",
            .budget = .{ .used = &used, .limit = 1 },
            .listing_urls = listing_urls,
        }));
    }
}

test "Reactor registers every provider and independent listing subset without endpoint exhaustion" {
    const request_urls = [_][]const u8{
        "http://127.0.0.1:1/codex/responses",
        "http://127.0.0.1:2/openai/responses",
        "http://127.0.0.1:3/chatgpt/responses",
    };
    const listing_slots = [_]ListingSlot{ .catalog, .ofConnection(1), .ofConnection(2) };
    const listing_urls = [_][]const u8{
        "http://127.0.0.1:4/catalog",
        "http://127.0.0.1:5/openai/models",
        "http://127.0.0.1:6/chatgpt/models",
    };
    for (0..8) |served_mask| for (0..8) |listing_mask| {
        var used: std.atomic.Value(u64) = .init(0);
        var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer credentials.deinit();
        var reactor: Reactor = undefined;
        var options: Options = .{
            .endpoints = .{},
            .capacity = 1,
            .inactivity_seconds = 1,
            .scratch_path = "/nonexistent",
            .budget = .{ .used = &used, .limit = 1 },
            .credentials = &credentials,
        };
        for (request_urls, provider_route.built_in_names, 0..) |value, name, bit| {
            if (served_mask & (@as(usize, 1) << @intCast(bit)) != 0) try options.endpoints.set(name, .testingResponses(value));
        }
        for (listing_slots, listing_urls, 0..) |slot, value, bit| {
            if (listing_mask & (@as(usize, 1) << @intCast(bit)) != 0) options.listing_urls.set(slot, value);
        }
        try reactor.init(std.testing.allocator, std.testing.io, options);
        defer reactor.deinit();
        try std.testing.expectEqual(@as(?http.EndpointError, null), reactor.catalog_endpoint_error);
        for (provider_route.built_in_names, 0..) |name, bit| {
            try std.testing.expectEqual(served_mask & (@as(usize, 1) << @intCast(bit)) != 0, reactor.endpoints.get(name) != null);
        }
        for (ListingSlot.all) |slot| {
            const bit = std.mem.indexOfScalar(ListingSlot, &listing_slots, slot);
            const wanted = if (bit) |index| listing_mask & (@as(usize, 1) << @intCast(index)) != 0 else false;
            try std.testing.expectEqual(wanted, reactor.listing_endpoints.get(slot) != null);
        }
    };
}

test "EXR-102 Reactor registers every served connection's request and listing endpoint with the catalog" {
    var options: Options = .{
        .endpoints = .{},
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = undefined,
        .credentials = undefined,
    };
    var used: std.atomic.Value(u64) = .init(0);
    options.budget = .{ .used = &used, .limit = 1 };
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    options.credentials = &credentials;
    var request_urls: [connection.max_served][std.enums.values(connection.Family).len][48]u8 = undefined;
    var listing_urls: [connection.max_served][48]u8 = undefined;
    var names: [connection.max_served][8]u8 = undefined;
    for (0..connection.max_served) |index| {
        const name = try std.fmt.bufPrint(&names[index], "c{d}", .{index});
        var formats: Formats = .{};
        for (std.enums.values(connection.Family), &request_urls[index]) |family, *buffer| {
            const url = try std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}{s}", .{ index + 1, family.defaultPath() });
            const codec = for (connection.configurable_codecs) |codec| {
                if (connection.codecFamily(codec) == family) break codec;
            } else return error.TestUnexpectedResult;
            formats.put(.{ .url = url, .codec = codec });
        }
        const listing = try std.fmt.bufPrint(&listing_urls[index], "http://127.0.0.1:{d}/models", .{index + 1});
        try options.endpoints.set(connection.Name.parse(name).?, formats);
        options.listing_urls.set(ListingSlot.ofConnection(index), listing);
    }
    options.listing_urls.set(.catalog, "http://127.0.0.1:99/catalog");
    var reactor: Reactor = undefined;
    try reactor.init(std.testing.allocator, std.testing.io, options);
    defer reactor.deinit();
    try std.testing.expectEqual(@as(?http.EndpointError, null), reactor.catalog_endpoint_error);
    try std.testing.expectEqual(@as(usize, connection.max_served), reactor.endpoints.len);
    try std.testing.expectError(error.TooManyEndpoints, reactor.client.addEndpoint("http://127.0.0.1:1/extra"));
    for (reactor.endpoints.values[0..reactor.endpoints.len]) |registered| try std.testing.expectEqual(std.enums.values(connection.Family).len, registered.count());
    for (ListingSlot.all) |slot| try std.testing.expect(reactor.listing_endpoints.get(slot) != null);
}

test "EXR-102 Reactor holds an endpoint for every name of a full served set" {
    var endpoints: Endpoints = .{};
    var urls: [connection.max_served][40]u8 = undefined;
    var names: [connection.max_served][8]u8 = undefined;
    for (0..connection.max_served) |index| {
        const name = try std.fmt.bufPrint(&names[index], "c{d}", .{index});
        const url = try std.fmt.bufPrint(&urls[index], "http://127.0.0.1:{d}/responses", .{index + 1});
        try endpoints.set(connection.Name.parse(name).?, .testingResponses(url));
    }
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{
        .credentials = &credentials,
        .endpoints = endpoints,
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = .{ .used = &used, .limit = 1 },
    });
    defer reactor.deinit();
    for (0..connection.max_served) |index| {
        const name = try std.fmt.bufPrint(&names[index], "c{d}", .{index});
        try std.testing.expect(reactor.endpoints.get(connection.Name.parse(name).?) != null);
    }
    try std.testing.expectError(error.IncompatibleConnection, reactor.requestEndpoint(connection.Name.parse("absent").?, .@"openai-responses/2"));
}

pub fn builtInEndpoints(fields: anytype) Endpoints {
    if (!@import("builtin").is_test) @compileError("test-only endpoint table");
    var endpoints: Endpoints = .{};
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        if (@as(?[]const u8, @field(fields, name))) |url| {
            endpoints.set(connection.Name.parse(name).?, .testingResponses(url)) catch unreachable;
        }
    }
    return endpoints;
}

fn checkPartialFetch(event: http.testing.PartialResponse.Event, kind: enum { listing, probe }, status: u16, expected: ?anyerror) !void {
    var partial: http.testing.PartialResponse = undefined;
    try partial.start(event, status);
    defer partial.stop();
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = partial.io };
    defer credentials.deinit();
    const slot = ListingSlot.ofConnection(0);
    var urls: ListingArray(?[]const u8) = .initFill(null);
    urls.set(slot, partial.peer.url());
    var reactor: Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, partial.io, .{
        .credentials = &credentials,
        .endpoints = .{},
        .capacity = 0,
        .inactivity_seconds = 10,
        .scratch_path = "",
        .budget = .{ .used = &used, .limit = 0 },
        .listing_urls = urls,
    });
    defer reactor.deinit();
    var response: [64]u8 = undefined;
    var fetch: ListingFetch = undefined;
    switch (kind) {
        .listing => try reactor.startListing(slot, &fetch, &.{}, &response),
        .probe => try reactor.startProbe(slot, &fetch, &.{}, "{}", &response),
    }
    defer reactor.endListing(slot);
    const result = switch (kind) {
        .listing => reactor.waitForListing(slot, partial.deadline, &partial.cancel),
        .probe => reactor.waitForProbe(slot, partial.deadline, &partial.cancel),
    };
    try partial.expectWaitAfterHead(if (event == .shorten) 19 else null);
    if (expected) |err| return std.testing.expectError(err, result);
    try std.testing.expectEqual(status, (try result).stream.status().?);
}

test "a listing cancels a partial response before another wait" {
    try checkPartialFetch(.cancel, .listing, 200, error.Cancelled);
}

test "a probe checks the deadline after a partial response to a refused request" {
    try checkPartialFetch(.deadline, .probe, 401, error.ListingTransportFailed);
}

test "a listing charges time spent reading a partial response to the next wait" {
    try checkPartialFetch(.shorten, .listing, 200, error.ListingTransportFailed);
}

test "a successful probe accepts a partial response before cancellation or expiry" {
    try checkPartialFetch(.cancel, .probe, 200, null);
    try checkPartialFetch(.deadline, .probe, 200, null);
}

test "catalog endpoint setup failure leaves HTTP provider and listing usable" {
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: Reactor = undefined;
    const options: Options = .{
        .credentials = &credentials,
        .endpoints = builtInEndpoints(.{ .codex = null, .openai = "http://127.0.0.1:1/responses", .chatgpt = null }),
        .ca_file = "/nonexistent/rui-catalog-ca.pem",
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = .{ .used = &used, .limit = 1 },
        .listing_urls = listing_urls: {
            var urls: ListingArray(?[]const u8) = .initFill(null);
            urls.set(ListingSlot.ofConnection(1), "http://127.0.0.1:1/models");
            urls.set(.catalog, "https://models.dev/api.json");
            break :listing_urls urls;
        },
    };
    try reactor.init(std.testing.allocator, std.testing.io, options);
    {
        defer reactor.deinit();
        try std.testing.expectEqual(error.InvalidCaFile, reactor.catalog_endpoint_error.?);
        try std.testing.expect(reactor.endpoints.get(provider_route.nameOf(.openai)) != null);
        try std.testing.expect(reactor.listing_endpoints.get(.catalog) == null);
        var fetch: ListingFetch = undefined;
        var response: [1]u8 = undefined;
        try reactor.startListing(ListingSlot.ofConnection(1), &fetch, &.{}, &response);
        defer reactor.endListing(ListingSlot.ofConnection(1));
        try std.testing.expectEqual(@as(?Completion, null), try reactor.nextCompletion(false));
    }
    var required = options;
    try required.endpoints.set(provider_route.nameOf(.openai), .testingResponses("https://example.com/responses"));
    try std.testing.expectError(error.InvalidCaFile, reactor.init(std.testing.allocator, std.testing.io, required));
}

test "Transfers presenting one credential share one copy, freed with the last use" {
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const first = try credentials.share("token-a", "account");
    const second = try credentials.share("token-a", "account");
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqualStrings("Bearer token-a", first.headerValue(.bearer));
    try std.testing.expectEqualStrings("account", first.accountId());
    const refreshed = try credentials.share("token-b", "account");
    const other = try credentials.share("token-a", "other");
    try std.testing.expect(refreshed != first and other != first and other != refreshed);
    try std.testing.expectEqualStrings("Bearer token-b", refreshed.headerValue(.bearer));
    credentials.release(first);
    try std.testing.expectEqual(first, try credentials.share("token-a", "account"));
    credentials.release(first);
    credentials.release(refreshed);
    credentials.release(second);
    credentials.release(other);
    try std.testing.expectEqual(@as(?*SharedCredential, null), credentials.head);
}

test "a Transfer's credential use ends at its first response head, once" {
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.observation = .{};
    reactor.listings = .initFill(null);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    var transfer: Transfer = undefined;
    transfer.reactor = &reactor;
    transfer.observe = &.{};
    transfer.allowance_source = null;
    transfer.allowance = null;
    var timing: AttemptTiming = .{};
    transfer.timing = &timing;
    transfer.headers = .{};
    transfer.credential = try reactor.credentials.share("token", "account");
    const sibling = try reactor.credentials.share("token", "account");
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .head = .{ .kind = .interim, .status = 100, .fields = &.{} } }));
    try std.testing.expectEqual(@as(?*SharedCredential, null), transfer.credential);
    try std.testing.expectEqual(@as(u32, 1), sibling.users);
    _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &.{} } });
    transfer.releaseCredential();
    try std.testing.expectEqual(@as(u32, 1), sibling.users);
    reactor.credentials.release(sibling);
    try std.testing.expectEqual(@as(?*SharedCredential, null), reactor.credentials.head);
}

fn responseField(name: []const u8, value: []const u8) http.Field {
    return .{ .name = name, .value = value };
}

const HeadFixture = struct {
    reactor: Reactor = undefined,
    transfer: Transfer = undefined,

    fn init(self: *HeadFixture, names: *const codec_abi.ObservedHeaders) void {
        self.reactor.io = std.testing.io;
        self.reactor.observation = .{};
        self.reactor.listings = .initFill(null);
        self.transfer = .{
            .stream = .idle,
            .reactor = &self.reactor,
            .observe = names,
            .request = undefined,
            .response = undefined,
            .headers = .{},
            .credential = null,
        };
    }

    fn deinit(self: *HeadFixture) void {
        self.transfer.headers.observed.deinit();
    }

    fn head(self: *HeadFixture, status: u16, fields: []const http.Field) http.Verdict {
        const stream = &self.transfer.stream;
        const kind = http.test_access.recordOf(stream).apply(.{ .status = status }).head.?;
        return self.reactor.observe(stream, .{ .head = .{ .kind = kind, .status = if (kind == .trailers) 0 else status, .fields = fields } });
    }
};

test "a Transfer reports a rate limit from its stream's final status after refused headers or trailers" {
    const delayed = responseField("retry-after", "7");
    const date = responseField("retry-after", "Tue, 14 Nov 2023 22:13:31 GMT");
    const ms = responseField("retry-after-ms", "3456");
    const shorter = responseField("retry-after-ms", "5");
    const oversized = responseField("correlation", &@as([257]u8, @splat('x')));
    const cases = [_]struct { status: ?u16, fields: []const http.Field = &.{}, verdict: http.Verdict = .accept, limit: ?RetryDelay }{
        .{ .status = 429, .fields = &.{delayed}, .limit = .{ .ms = 7000 } },
        .{ .status = 429, .fields = &.{ delayed, oversized }, .verdict = .refuse, .limit = .{ .ms = 7000 } },
        .{ .status = 429, .fields = &.{ oversized, delayed }, .verdict = .refuse, .limit = .{ .ms = 7000 } },
        .{ .status = 429, .fields = &.{ oversized, date }, .verdict = .refuse, .limit = .{ .deadline_ms = 1_700_000_011_000 } },
        .{ .status = 429, .fields = &.{ date, oversized }, .verdict = .refuse, .limit = .{ .deadline_ms = 1_700_000_011_000 } },
        .{ .status = 429, .fields = &.{ oversized, ms }, .verdict = .refuse, .limit = .{ .ms = 3456 } },
        .{ .status = 429, .fields = &.{ ms, oversized }, .verdict = .refuse, .limit = .{ .ms = 3456 } },
        .{ .status = 429, .fields = &.{ date, oversized, delayed }, .verdict = .refuse, .limit = .{ .ms = 7000, .deadline_ms = 1_700_000_011_000 } },
        .{ .status = 429, .fields = &.{ delayed, shorter, oversized, ms, date }, .verdict = .refuse, .limit = .{ .ms = 3456 } },
        .{ .status = 429, .fields = &.{oversized}, .verdict = .refuse, .limit = .{} },
        .{ .status = 200, .fields = &.{delayed}, .limit = null },
        .{ .status = 503, .fields = &.{delayed}, .limit = null },
        .{ .status = null, .limit = null },
    };
    const ignored = [_]http.Field{ oversized, responseField("retry-after-ms", "600000") };
    for (cases) |case| {
        var fixture: HeadFixture = .{};
        fixture.init(&.{ .request_id = "correlation" });
        defer fixture.deinit();
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(103, &ignored));
        if (case.status) |status| {
            try std.testing.expectEqual(case.verdict, fixture.head(status, case.fields));
            try std.testing.expectEqual(http.Verdict.accept, fixture.head(200, &ignored));
        }
        try std.testing.expectEqual(case.status, fixture.transfer.stream.status());
        try std.testing.expectEqual(case.limit, fixture.transfer.rateLimit());
    }
}

test "a Transfer that fails to start releases its credential use" {
    var reactor: Reactor = undefined;
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    var transfer: Transfer = undefined;
    var retained: ?named_scratch.Owner = null;
    var request: PreparedRequest = undefined;
    request.provider = provider_route.nameOf(.codex);
    request.codec = .@"openai-responses/1";
    const settings: codec_abi.Settings = .{ .effort = null, .session_affinity = @splat(0), .model_length = 0 };
    codecs.requestHeaders(request.codec, &settings, &request.headers);
    const too_many: [http.max_fields - 1]http.Field = @splat(.{ .name = "x-field", .value = "" });
    try std.testing.expectError(error.TooManyProviderHeaders, transfer.start(&reactor, &request, undefined, .{
        .fields = &too_many,
        .credential = try reactor.credentials.share("token", "account"),
    }, &retained));
    try std.testing.expectEqual(@as(?*SharedCredential, null), reactor.credentials.head);
}

test "scratch reservation is bounded and releases exact charge" {
    var used = std.atomic.Value(u64).init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 10 };
    try std.testing.expect(budget.charge(7));
    try std.testing.expect(!budget.charge(4));
    budget.release(7);
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "retry directives override the default for HTTP errors only" {
    const yes = responseField("x-should-retry", "true");
    const no = responseField("x-should-retry", "false");
    const cases = [_]struct { status: u16, fields: []const http.Field, want: transport_policy.Disposition, interrupted: transport_policy.Disposition = .temporary_connection }{
        .{ .status = 503, .fields = &.{no}, .want = .permanent_http, .interrupted = .permanent_transport },
        .{ .status = 429, .fields = &.{no}, .want = .permanent_http, .interrupted = .permanent_transport },
        .{ .status = 408, .fields = &.{no}, .want = .permanent_http, .interrupted = .permanent_transport },
        .{ .status = 400, .fields = &.{no}, .want = .permanent_http, .interrupted = .permanent_transport },
        .{ .status = 400, .fields = &.{}, .want = .permanent_http },
        .{ .status = 400, .fields = &.{yes}, .want = .temporary_http },
        .{ .status = 401, .fields = &.{yes}, .want = .permanent_http },
        .{ .status = 401, .fields = &.{no}, .want = .permanent_http },
        .{ .status = 200, .fields = &.{yes}, .want = .success },
        .{ .status = 302, .fields = &.{yes}, .want = .permanent_http },
        .{ .status = 503, .fields = &.{responseField("x-should-retry", "0")}, .want = .temporary_http },
        .{ .status = 400, .fields = &.{responseField("x-should-retry", "yes")}, .want = .permanent_http },
        .{ .status = 503, .fields = &.{ no, yes }, .want = .permanent_http, .interrupted = .permanent_transport },
        .{ .status = 429, .fields = &.{ yes, no }, .want = .permanent_http, .interrupted = .permanent_transport },
    };
    for (cases) |case| {
        var fixture: HeadFixture = .{};
        fixture.init(&.{});
        defer fixture.deinit();
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(103, &.{no}));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(case.status, case.fields));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(0, &.{no}));
        const headers = &fixture.transfer.headers;
        const status = fixture.transfer.stream.status();
        const result = try headers.outcome(.complete, status);
        try std.testing.expectEqual(case.want, result.transport_finished.disposition);
        const interrupted = try headers.outcome(.reset_by_peer, status);
        try std.testing.expectEqual(case.interrupted, interrupted.transport_finished.disposition);
    }
}

test "Retry-After-Ms takes precedence over Retry-After seconds and dates in either order" {
    const date = responseField("retry-after", "Tue, 14 Nov 2023 22:13:21 GMT");
    const cases = [_]struct { fields: []const http.Field, delay: ?u64 = null, deadline: ?i64 = null }{
        .{ .fields = &.{responseField("retry-after-ms", "30000")}, .delay = 30_000 },
        .{ .fields = &.{ responseField("retry-after-ms", "30000"), responseField("retry-after-ms", "1") }, .delay = 30_000 },
        .{ .fields = &.{ responseField("retry-after", "60"), responseField("retry-after-ms", "1234") }, .delay = 1234 },
        .{ .fields = &.{ responseField("retry-after-ms", "1234"), responseField("retry-after", "60") }, .delay = 1234 },
        .{ .fields = &.{ date, responseField("retry-after-ms", "0") }, .delay = 0 },
        .{ .fields = &.{ responseField("retry-after-ms", "0"), date }, .delay = 0 },
        .{ .fields = &.{ responseField("retry-after-ms", "1_0"), date }, .deadline = 1_700_000_001_000 },
        .{ .fields = &.{ responseField("retry-after", "2"), responseField("retry-after-ms", "9223372036854775807") }, .delay = 2000 },
        .{ .fields = &.{ responseField("retry-after-ms", "-1"), responseField("retry-after-ms", "+2"), responseField("retry-after-ms", "1.5"), responseField("retry-after-ms", "invalid") } },
        .{ .fields = &.{
            responseField("retry-after", "12"),
            date,
            responseField("retry-after", "3"),
            responseField("retry-after", "9223372036854775"),
            responseField("retry-after", "Tue, 14 Nov 2023 22:13:19 GMT"),
            responseField("retry-after", "invalid"),
        }, .delay = 12_000, .deadline = 1_700_000_001_000 },
    };
    const ignored = [_]http.Field{ responseField("retry-after", "600"), responseField("retry-after-ms", "600000") };
    for (cases) |case| {
        var fixture: HeadFixture = .{};
        fixture.init(&.{});
        defer fixture.deinit();
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(103, &ignored));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(429, case.fields));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(0, &ignored));
        const evidence = (try fixture.transfer.headers.outcome(.complete, fixture.transfer.stream.status())).transport_finished;
        try std.testing.expectEqual(case.delay, evidence.retry_after_ms);
        try std.testing.expectEqual(case.deadline, evidence.retry_after_deadline_ms);
        try std.testing.expectEqual(RetryDelay{ .ms = case.delay, .deadline_ms = case.deadline }, fixture.transfer.rateLimit());
    }
}

test "response observations use caller-selected names only on the final head" {
    var fixture: HeadFixture = .{};
    fixture.init(&.{ .request_id = "correlation", .model = "served-model", .alternate_model = "other-model" });
    defer fixture.deinit();
    const ignored = [_]http.Field{responseField("correlation", "other")};
    try std.testing.expectEqual(http.Verdict.accept, fixture.head(103, &ignored));
    try std.testing.expectEqual(http.Verdict.accept, fixture.head(200, &.{
        responseField("openai-model", "unrelated"),
        responseField("served-model", " alpha "),
        responseField("other-model", "beta"),
        responseField("correlation", "ref-1"),
        responseField("served-model", "alpha"),
    }));
    try std.testing.expectEqual(http.Verdict.accept, fixture.head(0, &ignored));
    const models = fixture.transfer.modelHeaders();
    try std.testing.expectEqualStrings("alpha", models.openai.slice());
    try std.testing.expectEqualStrings("beta", models.alternate.slice());
    try std.testing.expectEqualStrings("ref-1", fixture.transfer.requestId());
}

test "a refused observation preserves earlier observations and stops later captures" {
    var fixture: HeadFixture = .{};
    fixture.init(&.{ .request_id = "correlation", .model = "served-model", .turn_state = "state" });
    defer fixture.deinit();
    var record: TurnStateRecord = .{};
    fixture.reactor.observation.turn_state = record.sink();
    fixture.transfer.headers.turn_state = .{ .provider = provider_route.nameOf(.openai), .turn_id = 7, .epoch = 3 };
    try std.testing.expectEqual(http.Verdict.refuse, fixture.head(200, &.{
        responseField("served-model", "alpha"),
        responseField("served-model", "gamma"),
        responseField("correlation", "late"),
        responseField("state", "late"),
    }));
    const models = fixture.transfer.modelHeaders();
    try std.testing.expectEqualStrings("alpha", models.openai.slice());
    try std.testing.expectEqualStrings("", fixture.transfer.requestId());
    try std.testing.expectEqual(0, record.captures);
    const result = try fixture.transfer.headers.outcome(.rejected_headers, fixture.transfer.stream.status());
    try std.testing.expectEqual(transport_policy.Disposition.invalid_headers, result.transport_finished.disposition);
}

test "response observations keep their real length and reject empty, invalid UTF-8 or oversized values" {
    const names: codec_abi.ObservedHeaders = .{ .request_id = "correlation", .model = "served-model" };
    var observed: Observed = .{};
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 0), observed.bytes.len);
    try observed.capture(&names, "served-model", "m");
    try observed.capture(&names, "correlation", &@as([256]u8, @splat('r')));
    try observed.capture(&names, "served-model", "m");
    try std.testing.expectEqual(@as(usize, 257), observed.bytes.len);
    try std.testing.expectEqualStrings("m", observed.get(.model));
    try std.testing.expectEqualStrings(&@as([256]u8, @splat('r')), observed.get(.request_id));
    try std.testing.expectEqualStrings("", observed.get(.alternate_model));
    for ([_][]const u8{ "", "caf\xc3", &@as([protocol.max_model_bytes + 1]u8, @splat('m')) }) |value| {
        var rejected: Observed = .{};
        defer rejected.deinit();
        try std.testing.expectError(error.InvalidValue, rejected.capture(&names, "served-model", value));
        try std.testing.expectEqual(@as(usize, 0), rejected.bytes.len);
    }
}

test "turn state observation keeps only the first value of a successful final block" {
    const name = "x-codex-turn-state";
    const exact = &@as([max_turn_state_bytes]u8, @splat('v'));
    const oversized = &@as([max_turn_state_bytes + 1]u8, @splat('v'));
    const later = responseField(name, "later");
    const cases = [_]struct { status: u16 = 200, fields: []const http.Field, expected: []const u8 = "" }{
        .{ .fields = &.{ responseField(name, "  first value "), later }, .expected = "first value" },
        .{ .status = 503, .fields = &.{responseField(name, "error")} },
        .{ .status = 401, .fields = &.{responseField(name, "denied")} },
        .{ .fields = &.{} },
        .{ .fields = &.{ responseField(name, " "), later } },
        .{ .fields = &.{ responseField(name, "a\x01b"), later } },
        .{ .fields = &.{ responseField(name, "a\x7fb"), later } },
        .{ .fields = &.{responseField(name, " \t! ~\t ")}, .expected = "! ~" },
        .{ .fields = &.{responseField(name, "caf\xc3\xa9")} },
        .{ .fields = &.{responseField(name, oversized)} },
        .{ .fields = &.{responseField(name, exact)}, .expected = exact },
        .{ .fields = &.{ responseField("x-codex-turn-states", "prefix"), responseField("x-codex-turn-stat", "prefix") } },
    };
    const key: TurnStateKey = .{ .provider = provider_route.nameOf(.openai), .turn_id = 7, .epoch = 3 };
    for (cases) |case| {
        var fixture: HeadFixture = .{};
        fixture.init(&.{ .turn_state = name });
        defer fixture.deinit();
        var record: TurnStateRecord = .{};
        fixture.reactor.observation.turn_state = record.sink();
        fixture.transfer.headers.turn_state = key;
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(100, &.{responseField(name, "interim")}));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(case.status, case.fields));
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(0, &.{later}));
        try std.testing.expectEqualStrings(case.expected, record.value.slice());
        try std.testing.expectEqual(@intFromBool(case.expected.len != 0), record.captures);
        if (record.captures != 0) try std.testing.expectEqual(key, record.key.?);
    }
    for ([_]bool{ false, true }) |keyed| {
        var fixture: HeadFixture = .{};
        fixture.init(if (keyed) &.{} else &.{ .turn_state = name });
        defer fixture.deinit();
        var record: TurnStateRecord = .{};
        fixture.reactor.observation.turn_state = record.sink();
        if (keyed) fixture.transfer.headers.turn_state = key;
        try std.testing.expectEqual(http.Verdict.accept, fixture.head(200, &.{later}));
        try std.testing.expectEqual(@as(usize, 0), record.captures);
    }
}

const TurnStateRecord = struct {
    value: protocol.Bounded(max_turn_state_bytes) = .{},
    key: ?TurnStateKey = null,
    captures: usize = 0,

    fn sink(self: *TurnStateRecord) TurnStateSink {
        return .{ .context = self, .capture = capture, .replay = replay, .bind = bind };
    }

    fn replay(_: *anyopaque, _: connection.Name, _: u64, _: RoutingOwner) TurnStateSink.Replay {
        unreachable;
    }

    fn bind(_: *anyopaque, _: connection.Name, _: RoutingOwner) u64 {
        unreachable;
    }

    fn capture(context: *anyopaque, key: TurnStateKey, value: []const u8) void {
        const self: *TurnStateRecord = @ptrCast(@alignCast(context));
        self.captures += 1;
        self.key = key;
        self.value.set(value) catch unreachable;
    }
};

test "catalog listing captures a bounded ETag and rejects duplicates without observing provider headers" {
    var reactor: Reactor = undefined;
    reactor.listings = .initFill(null);
    var fetch: ListingFetch = .{ .stream = .idle, .finished = false };
    reactor.listings.set(.catalog, &fetch);
    const head: http.Event = .{ .head = .{
        .kind = .final,
        .status = 200,
        .fields = &.{.{ .name = "etag", .value = "W/\"catalog\"" }},
    } };
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&fetch.stream, head));
    try std.testing.expectEqualStrings("W/\"catalog\"", fetch.etag.?.slice());
    try std.testing.expectEqual(http.Verdict.refuse, reactor.observe(&fetch.stream, head));
    fetch.etag = null;
    reactor.listings.set(.catalog, null);
    reactor.listings.set(ListingSlot.ofConnection(1), &fetch);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&fetch.stream, head));
    try std.testing.expect(fetch.etag == null);
}

test "model timings start at handoff and capture only the first HTTP response event on each retry" {
    const Clock = struct {
        var awake_ns: i96 = 0;

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock == .awake) return .fromNanoseconds(awake_ns);
            return std.testing.io.vtable.now(userdata, clock);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clock.now;
    var io = std.testing.io;
    io.vtable = &vtable;
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = io };
    defer credentials.deinit();
    var reactor: Reactor = undefined;
    try reactor.init(std.testing.allocator, io, .{
        .credentials = &credentials,
        .endpoints = builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }),
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = .{ .used = &used, .limit = 0 },
    });
    defer reactor.deinit();
    var transfer: Transfer = undefined;
    transfer.stream = .idle;
    transfer.reactor = &reactor;
    transfer.observe = &.{};
    transfer.allowance_source = null;
    transfer.allowance = null;
    var timing: AttemptTiming = .{};
    transfer.timing = &timing;
    transfer.headers = .{};
    transfer.credential = null;
    transfer.request_open = false;
    transfer.response.charged = 0;
    transfer.response.length = 0;
    var sink: [1]u8 = undefined;
    try std.testing.expectEqual(@as(?u64, null), transfer.timing.?.elapsedMs(.fromNanoseconds(99)));
    for (0..4) |ordinal| {
        Clock.awake_ns = @as(i96, @intCast(ordinal + 1)) * std.time.ns_per_s;
        try reactor.client.prepare(&transfer.stream, .{
            .endpoint = try reactor.requestEndpoint(provider_route.nameOf(.codex), .@"openai-responses/2"),
            .fields = &.{},
            .body = .{ .bytes = "" },
            .sink = .{ .buffer = &sink },
        });
        defer {
            reactor.client.cancel(&transfer.stream);
            transfer.stream.deinit();
        }
        reactor.launch(&transfer);
        const sent_at = Clock.awake_ns;
        try std.testing.expectEqual(@as(i64, @intCast(@divTrunc(sent_at, std.time.ns_per_ms))), transfer.timing.?.sent_at_ms.load(.acquire));
        try std.testing.expectEqual(@as(?u64, null), transfer.timing.?.firstEventMs());
        _ = reactor.observe(&transfer.stream, .body_retired);
        try std.testing.expectEqual(@as(?u64, null), transfer.timing.?.firstEventMs());
        switch (ordinal) {
            0 => {
                Clock.awake_ns = sent_at + 5 * std.time.ns_per_ms;
                _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .interim, .status = 100, .fields = &.{} } });
                Clock.awake_ns = sent_at + 9 * std.time.ns_per_ms;
                _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &.{} } });
                try std.testing.expectEqual(http.Verdict.refuse, reactor.observe(&transfer.stream, .{ .body = 1 }));
                try std.testing.expectEqual(@as(?u64, 5), transfer.timing.?.firstEventMs());
            },
            1 => {
                Clock.awake_ns = sent_at + 7 * std.time.ns_per_ms;
                try std.testing.expectEqual(http.Verdict.refuse, reactor.observe(&transfer.stream, .{ .body = 1 }));
                Clock.awake_ns = sent_at + 11 * std.time.ns_per_ms;
                _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 503, .fields = &.{} } });
                try std.testing.expectEqual(@as(?u64, 7), transfer.timing.?.firstEventMs());
            },
            2 => {
                Clock.awake_ns = sent_at;
                _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &.{} } });
                Clock.awake_ns = sent_at + 3 * std.time.ns_per_ms;
                _ = reactor.observe(&transfer.stream, .{ .head = .{ .kind = .trailers, .status = 0, .fields = &.{} } });
                try std.testing.expectEqual(@as(?u64, 0), transfer.timing.?.firstEventMs());
            },
            else => try std.testing.expectEqual(@as(?u64, null), transfer.timing.?.firstEventMs()),
        }
        Clock.awake_ns = sent_at + 19 * std.time.ns_per_ms + 999_999;
        try std.testing.expectEqual(@as(?u64, 19), transfer.timing.?.elapsedMs(.fromNanoseconds(Clock.awake_ns)));
    }
}

test "response continuation reservation accounts for bodies below and above its extent" {
    for ([_]usize{ 0, 128 }) |reserve| for ([_]usize{ 0, 3, 200 }) |body_length| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root: [protocol.max_store_bytes]u8 = undefined;
        const path = root[0..try tmp.dir.realPath(std.testing.io, &root)];
        var used: std.atomic.Value(u64) = .init(17);
        const budget: ScratchBudget = .{ .used = &used, .limit = 217 };
        var retained: ?named_scratch.Owner = null;
        const capture = try ResponseCapture.init(std.testing.io, path, budget, .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, false, false, &retained, reserve);
        var reactor: Reactor = undefined;
        reactor.io = std.testing.io;
        reactor.budget = budget;
        reactor.listings = .initFill(null);
        var transfer: Transfer = .{ .stream = .idle, .reactor = &reactor, .observe = &.{}, .request = undefined, .response = capture, .headers = .{}, .credential = null };
        var owned = true;
        defer if (owned) transfer.response.deinit(std.testing.io, budget);
        try std.testing.expectEqual(@as(u64, 17 + reserve), used.load(.acquire));
        const body: [200]u8 = @splat('r');
        if (body_length != 0) {
            try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .body = @intCast(body_length) }));
            try transfer.response.file.writePositionalAll(std.testing.io, body[0..body_length], 0);
        }
        try transfer.response.seal(std.testing.io, false, body_length);
        var sealed = transfer.takeResponse();
        owned = false;
        var sealed_owned = true;
        defer if (sealed_owned) sealed.deinit();
        try std.testing.expectEqual(@as(u64, body_length), sealed.length);
        try std.testing.expectEqual(@as(u64, @max(reserve, body_length)), sealed.charged);
        try std.testing.expectEqual(@as(u64, 17 + @max(reserve, body_length)), used.load(.acquire));
        const mapped = try pages.mapReadOnly(std.testing.io, sealed.file, sealed.length);
        try std.testing.expectEqualSlices(u8, body[0..body_length], mapped);
        pages.unmapReadOnly(mapped);
        if (reserve == 0) {
            try std.testing.expectError(error.NotOpenForWriting, sealed.file.writePositionalAll(std.testing.io, "x", 0));
        } else {
            const state = sealed.state([128]u8);
            state.* = @splat('s');
            try std.testing.expectEqual(@as(u64, 17 + @max(reserve, body_length)), used.load(.acquire));
        }
        sealed.deinit();
        sealed_owned = false;
        try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
    };
}

test "response continuation reservation fails before launch and cancellation returns every charge" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [protocol.max_store_bytes]u8 = undefined;
    const path = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    var used: std.atomic.Value(u64) = .init(17);
    const budget: ScratchBudget = .{ .used = &used, .limit = 144 };
    var retained: ?named_scratch.Owner = null;
    const binding: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 };
    try std.testing.expectError(error.ResponseScratchExhausted, ResponseCapture.init(std.testing.io, path, budget, binding, false, false, &retained, 128));
    try std.testing.expect(retained == null);
    try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "response-1-1.tmp", .{}));
    const enough: ScratchBudget = .{ .used = &used, .limit = 145 };
    var capture = try ResponseCapture.init(std.testing.io, path, enough, binding, false, false, &retained, 128);
    try std.testing.expectEqual(@as(u64, 145), used.load(.acquire));
    capture.deinit(std.testing.io, enough);
    try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
    try std.testing.expectError(error.InjectedResponseUnlinkFailure, ResponseCapture.init(std.testing.io, path, enough, binding, false, true, &retained, 128));
    try std.testing.expect(retained != null);
    try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
    retained.?.resources.?.removal = .native;
    _ = try retained.?.reclaim(path);
    try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
}

test "response continuation reservation rejects a mismatched semantic body length" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [protocol.max_store_bytes]u8 = undefined;
    const path = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    var used: std.atomic.Value(u64) = .init(17);
    const budget: ScratchBudget = .{ .used = &used, .limit = 145 };
    var retained: ?named_scratch.Owner = null;
    const capture = try ResponseCapture.init(std.testing.io, path, budget, .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, false, false, &retained, 128);
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.budget = budget;
    reactor.listings = .initFill(null);
    var transfer: Transfer = .{ .stream = .idle, .reactor = &reactor, .observe = &.{}, .request = undefined, .response = capture, .headers = .{}, .credential = null };
    defer transfer.response.deinit(std.testing.io, budget);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .body = 3 }));
    try transfer.response.file.writePositionalAll(std.testing.io, "abc", 0);
    for ([_]u64{ 2, 5 }) |reported| {
        try std.testing.expectError(error.ResponseSealFailed, transfer.response.seal(std.testing.io, false, reported));
        try std.testing.expectEqual(@as(u64, 3), transfer.response.length);
        try std.testing.expect(transfer.response.readonly != null);
        try std.testing.expectEqual(@as(u64, 145), used.load(.acquire));
    }
    try transfer.response.seal(std.testing.io, false, 3);
    try std.testing.expectEqual(@as(u64, 3), transfer.response.length);
    try std.testing.expectEqual(@as(u64, 128), transfer.response.charged);
}

test "CM-50 allowance final head stays bound to its issued attempt" {
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.observation = .{};
    reactor.listings = .initFill(null);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    var a: Transfer = undefined;
    var b: Transfer = undefined;
    for ([_]*Transfer{ &a, &b }) |transfer| {
        transfer.reactor = &reactor;
        transfer.timing = null;
        transfer.headers = .{};
        transfer.credential = null;
        transfer.observe = &codecs.manifest(.@"openai-responses/2").observe;
        transfer.allowance = null;
    }
    const other_names: codec_abi.ObservedHeaders = .{ .primary_used = "example-usage" };
    b.observe = &other_names;
    var issued: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 11, .attempt_ordinal = 1 };
    a.allowance_source = .{ .binding = issued, .provider = provider_route.nameOf(.codex) };
    issued.operation_id = 99;
    b.allowance_source = .{ .binding = .{ .session = "abcdef".*, .turn_id = 2, .operation_id = 22, .attempt_ordinal = 2 }, .provider = provider_route.nameOf(.chatgpt) };
    const fields = [_]http.Field{
        .{ .name = "x-codex-primary-used-percent", .value = "25.5" },
        .{ .name = "x-codex-primary-window-minutes", .value = "300" },
        .{ .name = "x-codex-primary-reset-at", .value = "1700000000" },
        .{ .name = "x-codex-secondary-used-percent", .value = "101" },
        .{ .name = "x-codex-secondary-window-minutes", .value = "bad" },
        .{ .name = "x-codex-secondary-reset-at", .value = "7" },
        .{ .name = "x-codex-secondary-reset-at", .value = "8" },
        .{ .name = "unrelated", .value = "private" },
    };
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&a.stream, .{ .head = .{ .kind = .interim, .status = 100, .fields = &fields } }));
    try std.testing.expect(a.allowance == null);
    const other_fields = [_]http.Field{ .{ .name = "x-codex-primary-used-percent", .value = "99" }, .{ .name = "example-usage", .value = "12" } };
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&b.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &other_fields } }));
    try std.testing.expectEqual(@as(f64, 12), b.allowance.?.primary.used.value);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&a.stream, .{ .head = .{ .kind = .final, .status = 429, .fields = &fields } }));
    try std.testing.expectEqual(@as(u64, 11), a.allowance.?.binding.operation_id);
    try std.testing.expect(provider_route.nameOf(.codex).eql(a.allowance.?.provider));
    try std.testing.expectEqual(@as(u64, 22), b.allowance.?.binding.operation_id);
    try std.testing.expect(provider_route.nameOf(.chatgpt).eql(b.allowance.?.provider));
    try std.testing.expectEqual(@as(f64, 25.5), a.allowance.?.primary.used.value);
    try std.testing.expectEqual(@as(u64, 300), a.allowance.?.primary.minutes.value);
    try std.testing.expectEqual(@as(f64, 101), a.allowance.?.secondary.used.value);
    try std.testing.expect(a.allowance.?.secondary.minutes == .invalid);
    try std.testing.expect(a.allowance.?.secondary.reset_at == .invalid);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&a.stream, .{ .head = .{ .kind = .trailers, .status = 0, .fields = &.{} } }));
    try std.testing.expectEqual(@as(u16, 429), a.allowance.?.status);
    const original_time = a.allowance.?.observed_at;
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&a.stream, .{ .head = .{ .kind = .final, .status = 201, .fields = &.{} } }));
    try std.testing.expectEqual(@as(u16, 429), a.allowance.?.status);
    try std.testing.expectEqual(original_time, a.allowance.?.observed_at);
    try std.testing.expectEqual(@as(f64, 25.5), a.allowance.?.primary.used.value);
    a.allowance_source = null;
    a.allowance = null;
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&a.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &fields } }));
    try std.testing.expect(a.allowance == null);
}

test "CM-51 allowance numeric fields reject invalid and conflicting values without refusing" {
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.observation = .{};
    reactor.listings = .initFill(null);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    var transfer: Transfer = undefined;
    transfer.reactor = &reactor;
    transfer.timing = null;
    transfer.headers = .{};
    transfer.credential = null;
    transfer.observe = &codecs.manifest(.@"openai-responses/2").observe;
    transfer.allowance = null;
    transfer.allowance_source = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, .provider = provider_route.nameOf(.codex) };
    const fields = [_]http.Field{
        .{ .name = "x-codex-primary-used-percent", .value = "NaN" },
        .{ .name = "x-codex-primary-used-percent", .value = "4" },
        .{ .name = "x-codex-primary-window-minutes", .value = "0" },
        .{ .name = "x-codex-primary-reset-at", .value = "-1" },
        .{ .name = "x-codex-secondary-used-percent", .value = "3" },
        .{ .name = "x-codex-secondary-used-percent", .value = "3" },
    };
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &fields } }));
    const observed = transfer.allowance.?;
    try std.testing.expect(observed.primary.used == .invalid and observed.primary.minutes == .invalid and observed.primary.reset_at == .invalid);
    try std.testing.expectEqual(@as(f64, 3), observed.secondary.used.value);
    try std.testing.expect(observed.secondary.minutes == .missing);
}

test "allowance field repeated with two different valid values stays invalid" {
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.observation = .{};
    reactor.listings = .initFill(null);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    var transfer: Transfer = undefined;
    transfer.reactor = &reactor;
    transfer.timing = null;
    transfer.headers = .{};
    transfer.credential = null;
    transfer.observe = &codecs.manifest(.@"openai-responses/2").observe;
    transfer.allowance = null;
    transfer.allowance_source = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, .provider = provider_route.nameOf(.codex) };
    const fields = [_]http.Field{
        .{ .name = "x-codex-primary-used-percent", .value = "4" },
        .{ .name = "x-codex-primary-used-percent", .value = "5" },
    };
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &fields } }));
    try std.testing.expect(transfer.allowance.?.primary.used == .invalid);
}

test "CM-52 allowance Transfer start freezes native attempt and defaults off" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 4096 };
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = io };
    defer credentials.deinit();
    var reactor: Reactor = undefined;
    var endpoints = builtInEndpoints(.{
        .codex = "http://127.0.0.1:1/codex",
        .chatgpt = "http://127.0.0.1:1/chatgpt",
        .openai = "http://127.0.0.1:1/openai",
    });
    try endpoints.set(connection.Name.parse("alpha").?, .testingResponses("http://127.0.0.1:1/alpha"));
    try reactor.initForTesting(std.testing.allocator, io, .{
        .endpoints = endpoints,
        .credentials = &credentials,
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = root,
        .budget = budget,
    });
    defer reactor.deinit();
    const cases = [_]struct { served: connection.Name, enabled: bool, expected: bool }{
        .{ .served = provider_route.nameOf(.codex), .enabled = true, .expected = true },
        .{ .served = provider_route.nameOf(.chatgpt), .enabled = true, .expected = true },
        .{ .served = connection.Name.parse("alpha").?, .enabled = true, .expected = true },
        .{ .served = provider_route.nameOf(.openai), .enabled = false, .expected = false },
        .{ .served = provider_route.nameOf(.codex), .enabled = false, .expected = false },
    };
    for (cases, 0..) |case, index| {
        const file = try tmp.dir.createFile(io, "request", .{ .read = true });
        try file.writeStreamingAll(io, "{}");
        try std.testing.expect(budget.charge(2));
        var request: PreparedRequest = .{
            .file = file,
            .length = 2,
            .charged = 2,
            .structured_output = false,
            .provider = case.served,
            .codec = .@"openai-responses/1",
            .headers = .{ .count = 0 },
        };
        var binding: attempt.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = @intCast(index + 1), .attempt_ordinal = 1 };
        var transfer: Transfer = undefined;
        var retained: ?named_scratch.Owner = null;
        const options: Transfer.StartOptions = if (case.enabled) .{ .observe_allowance = true } else .{};
        try transfer.start(&reactor, &request, binding, options, &retained);
        defer transfer.deinit();
        request.provider = provider_route.nameOf(.openai);
        binding.operation_id = 999;
        const fields = [_]http.Field{.{ .name = "x-codex-primary-used-percent", .value = "14" }};
        try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &fields } }));
        try std.testing.expectEqual(case.expected, transfer.allowance != null);
        if (transfer.allowance) |snapshot| {
            try std.testing.expect(case.served.eql(snapshot.provider));
            try std.testing.expectEqual(@as(u64, @intCast(index + 1)), snapshot.binding.operation_id);
            try std.testing.expectEqual(@as(f64, 14), snapshot.primary.used.value);
        }
    }
}

test "CM-53 allowance callback handles extreme and sparse final heads" {
    var reactor: Reactor = undefined;
    reactor.io = std.testing.io;
    reactor.observation = .{};
    reactor.listings = .initFill(null);
    var credentials: Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    reactor.credentials = &credentials;
    const cases = [_]struct { value: []const u8, invalid: bool }{
        .{ .value = "-1", .invalid = true },
        .{ .value = "inf", .invalid = true },
        .{ .value = "1e9999", .invalid = true },
        .{ .value = "1.7976931348623157e308", .invalid = false },
    };
    for (cases) |case| {
        var transfer: Transfer = undefined;
        transfer.reactor = &reactor;
        transfer.timing = null;
        transfer.headers = .{};
        transfer.credential = null;
        transfer.observe = &codecs.manifest(.@"openai-responses/2").observe;
        transfer.allowance = null;
        transfer.allowance_source = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, .provider = provider_route.nameOf(.codex) };
        const fields = [_]http.Field{.{ .name = "x-codex-primary-used-percent", .value = case.value }};
        try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&transfer.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &fields } }));
        try std.testing.expectEqual(case.invalid, transfer.allowance.?.primary.used == .invalid);
        if (!case.invalid) try std.testing.expectEqual(std.math.floatMax(f64), transfer.allowance.?.primary.used.value);
    }
    var sparse: Transfer = undefined;
    sparse.reactor = &reactor;
    sparse.timing = null;
    sparse.headers = .{};
    sparse.credential = null;
    sparse.observe = &codecs.manifest(.@"openai-responses/2").observe;
    sparse.allowance = null;
    sparse.allowance_source = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 }, .provider = provider_route.nameOf(.chatgpt) };
    const reset = [_]http.Field{.{ .name = "x-codex-primary-reset-at", .value = "42" }};
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&sparse.stream, .{ .head = .{ .kind = .final, .status = 200, .fields = &reset } }));
    try std.testing.expect(sparse.allowance.?.primary.used == .missing);
    try std.testing.expect(sparse.allowance.?.primary.minutes == .missing);
    try std.testing.expectEqual(@as(u64, 42), sparse.allowance.?.primary.reset_at.value);
    try std.testing.expect(sparse.allowance.?.secondary.used == .missing);
}

const Finished = struct { ended: bool = false, collected: bool = false };

fn modelsAmongFinished(finished: usize, listings: []const Finished) usize {
    var waiting: usize = 0;
    for (listings) |listing| waiting += @intFromBool(listing.ended and !listing.collected);
    return finished - waiting;
}

test "model completions waiting exclude listing fetches that ended and are not collected yet" {
    const Case = struct { finished: usize, listings: []const Finished, models: usize };
    const cases = [_]Case{
        .{ .finished = 3, .listings = &.{}, .models = 3 },
        .{ .finished = 1, .listings = &.{.{ .ended = true }}, .models = 0 },
        .{ .finished = 4, .listings = &.{ .{ .ended = true }, .{}, .{ .ended = true, .collected = true } }, .models = 3 },
        .{ .finished = 0, .listings = &.{.{}}, .models = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.models, modelsAmongFinished(case.finished, case.listings));
}
