const std = @import("std");
const pages = @import("os/pages.zig");
const hs = @import("host_settings.zig");
const protocol = @import("protocol.zig");
const secret_value = @import("secret_value.zig");
const http = @import("http");
const post = @import("mcp/post.zig");
const Transport = @import("mcp/Transport.zig");
const system_path = @import("os/system_path.zig");
const Connection = @import("mcp/Connection.zig");
const reconnect = @import("mcp/reconnect.zig");
const stderr = @import("stderr.zig");
const auth_file = @import("mcp/auth_file.zig");
const auth_machine = @import("mcp/auth_machine.zig");
const Running = @import("mcp/Running.zig");
const server_mcp_auth = @import("server_mcp_auth.zig");

pub const Client = post.Client;
pub const client = post.rui;
pub const pollfds_per_child = 3;
pub const spawn_transient_fds = 4;

pub const default_timeout_ms = hs.default_mcp_call_timeout_ms;

pub const Registry = struct {
    entries: []*Server = &.{},
    next_generation: u64 = 1,
    len: usize = 0,
    retired: ?*Server = null,

    pub fn slice(self: *const Registry) []const *Server {
        return self.entries[0..self.len];
    }

    pub fn indexOf(self: *const Registry, name: []const u8) ?usize {
        for (self.slice(), 0..) |server, index| if (std.mem.eql(u8, server.name(), name)) return index;
        return null;
    }

    pub fn service(self: *Registry, gpa: std.mem.Allocator, server: *Server, now_ms: u64) bool {
        if (server.fallback) |old| _ = old.service(gpa, now_ms, &self.next_generation);
        return server.service(gpa, now_ms, &self.next_generation);
    }

    pub fn serviceRetired(self: *Registry, gpa: std.mem.Allocator, now_ms: u64) void {
        var retired = self.retired;
        while (retired) |server| : (retired = server.next_retired) {
            if (server.pins != 0) _ = server.service(gpa, now_ms, &self.next_generation);
        }
    }

    pub fn wakeAt(self: *const Registry) ?u64 {
        var earliest: ?u64 = null;
        for (self.slice()) |server| {
            if (server.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
            if (server.fallback) |old| {
                if (old.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
            }
        }
        var retired = self.retired;
        while (retired) |server| : (retired = server.next_retired) {
            if (server.wakeAt()) |at| earliest = if (earliest) |prior| @min(prior, at) else at;
        }
        return earliest;
    }

    const Targets = struct {
        current: []const *Server,
        fallback: ?*Server = null,
        retired: ?*Server,

        fn next(self: *Targets) ?*Server {
            if (self.fallback) |old| {
                self.fallback = null;
                return old;
            }
            if (self.current.len != 0) {
                const server = self.current[0];
                self.current = self.current[1..];
                self.fallback = server.fallback;
                return server;
            }
            while (self.retired) |server| {
                self.retired = server.next_retired;
                if (server.pins != 0) return server;
            }
            return null;
        }
    };

    fn targets(self: *const Registry) Targets {
        return .{ .current = self.slice(), .retired = self.retired };
    }

    pub fn pollCapacity(self: *const Registry) usize {
        var count: usize = 0;
        var it = self.targets();
        while (it.next()) |server| count += @intFromBool(server.transport == .stdio);
        return count * pollfds_per_child;
    }

    pub fn pollfds(self: *const Registry, fds: []std.posix.pollfd) []std.posix.pollfd {
        var polled: usize = 0;
        var it = self.targets();
        while (it.next()) |server| polled += appendPollfds(server, fds[polled..]);
        return fds[0..polled];
    }

    fn appendPollfds(server: *Server, fds: []std.posix.pollfd) usize {
        const child_fds = server.pollfds();
        if (child_fds[0].fd < 0) return 0;
        @memcpy(fds[0..child_fds.len], &child_fds);
        return child_fds.len;
    }
};

pub const Server = struct {
    pins: usize = 0,
    fallback: ?*Server = null,
    next_retired: ?*Server = null,
    dynamic: bool = false,
    listing_auth: ?auth_machine.Authorization = null,

    label: protocol.Bounded(hs.max_mcp_name_bytes) = .{},
    timeout_ms: u64 = default_timeout_ms,
    background_after_ms: ?u64,
    transport: union(enum) {
        http: Http,
        stdio: Stdio,
    } = .{ .http = .{} },

    const Sha256 = std.crypto.hash.sha2.Sha256;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const task_prefix = "@1:";
    const TaskKey = [task_prefix.len + encoder.calcSize(Sha256.digest_length)]u8;

    comptime {
        std.debug.assert(@sizeOf(TaskKey) <= @import("tool_record.zig").max_server_bytes);
    }

    fn hashField(hash: *Sha256, value: []const u8) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, value.len, .big);
        hash.update(&length);
        hash.update(value);
    }

    pub fn taskKey(self: *const Server) TaskKey {
        var hash = Sha256.init(.{});
        defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
        hashField(&hash, self.name());
        switch (self.transport) {
            .http => |*connection| {
                hashField(&hash, "http");
                hashField(&hash, connection.url.slice());
            },
            .stdio => |*stdio| {
                const launch = &stdio.launch;
                hashField(&hash, "stdio");
                hashField(&hash, launch.cwd);
                var count: [8]u8 = undefined;
                std.mem.writeInt(u64, &count, launch.argv.len, .big);
                hash.update(&count);
                for (launch.argv) |arg| hashField(&hash, std.mem.span(arg.?));
                var environment: [hs.McpStdio.max_environment + 1][]const u8 = undefined;
                const entries = environment[0..launch.envp.len];
                for (launch.envp, entries) |env, *entry| entry.* = std.mem.span(env.?);
                std.mem.sort([]const u8, entries, {}, struct {
                    fn less(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.lessThan(u8, a, b);
                    }
                }.less);
                for (entries) |entry| hashField(&hash, entry);
            },
        }
        var digest: [Sha256.digest_length]u8 = undefined;
        hash.final(&digest);
        var key: TaskKey = undefined;
        @memcpy(key[0..task_prefix.len], task_prefix);
        _ = encoder.encode(key[task_prefix.len..], &digest);
        return key;
    }

    pub fn pin(self: *Server) *Server {
        self.pins += 1;
        return self;
    }

    pub fn release(self: *Server) void {
        self.pins -= 1;
    }

    const Http = struct {
        url: protocol.Bounded(hs.Url.max_bytes) = .{},
        token: secret_value.Key = .{},
        route: ?Route = null,
        sign_in: ?*SignedIn = null,
    };

    const Route = struct { transport: *Transport, endpoint: http.Endpoint };

    pub const SignedIn = struct {
        state: server_mcp_auth.SignIn,
        scratch: *auth_file.Scratch,
        io: std.Io,

        fn nowSeconds(self: *const SignedIn) i64 {
            return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds, std.time.ns_per_s));
        }

        pub fn refused(self: *SignedIn, generation: u64, refusal: server_mcp_auth.Refusal) void {
            self.state.refused(self.scratch, generation, refusal, self.nowSeconds()) catch |err| diagnoseLoadFailure(err);
        }

        fn requestRefused(sign_in: *anyopaque, generation: u64, refusal: auth_machine.Refusal) void {
            const self: *SignedIn = @ptrCast(@alignCast(sign_in));
            self.refused(generation, refusal);
        }

        fn diagnoseLoadFailure(err: anyerror) void {
            stderr.diagnostic("rui: could not reload saved MCP sign-in ({s})\n", .{@errorName(err)});
        }
    };

    pub const HttpTarget = union(enum) {
        ready: Running.HttpTarget,
        hold,
        sign_in: auth_machine.Reason,
        load_failed: anyerror,
    };

    pub fn name(self: *const Server) []const u8 {
        return self.label.slice();
    }

    pub fn httpTarget(self: *const Server) ?HttpTarget {
        const connection = switch (self.transport) {
            .http => |*value| value,
            .stdio => return null,
        };
        const route = connection.route orelse return null;
        var server: Transport.Server = .{
            .transport = route.transport,
            .endpoint = route.endpoint,
            .bearer_token = connection.token.slice(),
            .label = self.name(),
        };
        const signed = connection.sign_in orelse return .{ .ready = .{ .server = server } };
        const now = signed.nowSeconds();
        const bearer = signed.state.load(signed.scratch, now) catch |err| return .{ .load_failed = err };
        return switch (bearer) {
            .none => .{ .ready = .{ .server = server } },
            .token => |token| ready: {
                server.bearer_token = token.bytes;
                break :ready .{ .ready = .{ .server = server, .auth = .{ .sign_in = signed, .generation = token.generation, .refused = SignedIn.requestRefused } } };
            },
            .hold => .hold,
            .refused => |reason| .{ .sign_in = reason },
        };
    }

    pub fn sendable(self: *const Server) ?Transport.Server {
        const target = self.httpTarget() orelse return null;
        return if (target == .ready) target.ready.server else null;
    }

    pub fn attach(self: *Server, transport: *Transport) http.EndpointError!void {
        const connection = &self.transport.http;
        connection.route = .{ .transport = transport, .endpoint = try transport.addServer(connection.url.slice()) };
    }

    pub const Link = union(enum) { http, probing, connected: *Connection, unavailable };

    pub fn link(self: *const Server) Link {
        const stdio = switch (self.transport) {
            .http => return .http,
            .stdio => |*value| value,
        };
        const connection = stdio.connection orelse return .unavailable;
        return switch (connection.state()) {
            .probing => .probing,
            .ready => .{ .connected = connection },
            .closed => .unavailable,
        };
    }

    fn service(self: *Server, gpa: std.mem.Allocator, now_ms: u64, next_generation: *u64) bool {
        return switch (self.transport) {
            .http => false,
            .stdio => |*stdio| stdio.service(gpa, self.name(), now_ms, next_generation),
        };
    }

    fn wakeAt(self: *const Server) ?u64 {
        return switch (self.transport) {
            .http => null,
            .stdio => |*stdio| if (stdio.connection) |connection| connection.wakeAt() else stdio.lifecycle.wakeAt(),
        };
    }

    fn pollfds(self: *const Server) [pollfds_per_child]std.posix.pollfd {
        return switch (self.transport) {
            .http => @splat(.{ .fd = -1, .events = 0, .revents = 0 }),
            .stdio => |*stdio| if (stdio.connection) |connection| connection.pollfds() else @splat(.{ .fd = -1, .events = 0, .revents = 0 }),
        };
    }

    pub fn testingHttp(transport: *Transport, name_: []const u8, url: []const u8, token: []const u8, timeout_ms: u64) !Server {
        if (!@import("builtin").is_test) @compileError("test-only MCP fixture");
        var server: Server = .{ .timeout_ms = timeout_ms, .background_after_ms = hs.default_background_after_ms };
        try server.label.set(name_);
        try server.transport.http.url.set(url);
        if (token.len > secret_value.max_key_bytes) return error.NoRoom;
        @memcpy(server.transport.http.token.bytes[0..token.len], token);
        server.transport.http.token.len = token.len;
        try server.attach(transport);
        return server;
    }
};

const Stdio = struct {
    launch: StdioLaunch,
    connection: ?*Connection = null,
    lifecycle: reconnect.Slot = .{},

    fn service(self: *Stdio, gpa: std.mem.Allocator, name: []const u8, now_ms: u64, next_generation: *u64) bool {
        if (self.connection) |connection| {
            connection.step(now_ms);
            const state = connection.state();
            const event: reconnect.Slot.Event = switch (state) {
                .probing => .probing,
                .ready => .ready,
                .closed => .{ .closed = .{ .reaped = connection.isReaped(), .drained = !connection.hasTickets() } },
            };
            const effect = self.lifecycle.apply(event, now_ms, next_generation.*);
            if (effect == .diagnose or effect == .diagnose_and_release) {
                stderr.diagnostic("rui: MCP stdio server {s} disconnected ({s})\n", .{ name, @tagName(state.closed) });
            }
            if (effect == .release or effect == .diagnose_and_release) {
                connection.deinit();
                self.connection = null;
            }
            return effect == .publish_ready;
        }
        if (self.lifecycle.apply(.idle, now_ms, next_generation.*) != .launch) return false;
        const generation = next_generation.*;
        next_generation.* += 1;
        self.connection = Connection.start(gpa, .{
            .generation = generation,
            .argv = self.launch.argv.ptr,
            .envp = self.launch.envp.ptr,
            .cwd = self.launch.cwd.ptr,
            .client = client,
        }, now_ms) catch |err| {
            stderr.diagnostic("rui: MCP stdio server {s} could not start ({s})\n", .{ name, @errorName(err) });
            _ = self.lifecycle.apply(.launch_failed, now_ms, next_generation.*);
            return false;
        };
        _ = self.lifecycle.apply(.started, now_ms, next_generation.*);
        return false;
    }
};

const StdioLaunch = struct {
    argv: [:null]?[*:0]const u8,
    envp: [:null]?[*:0]const u8,
    cwd: [:0]u8,

    fn init(gpa: std.mem.Allocator, options: *const hs.McpStdio, host_directory: []const u8) !StdioLaunch {
        const argv = try gpa.allocSentinel(?[*:0]const u8, 1 + options.args.entries.len, null);
        @memset(argv, null);
        errdefer freeVector(gpa, argv);
        argv[0] = try gpa.dupeSentinel(u8, options.command.slice(), 0);
        for (argv[1..], options.args.entries) |*slot, arg| slot.* = try gpa.dupeSentinel(u8, arg, 0);

        const sources = options.env.slice();
        const names = options.env.names[0..sources.len];
        const has_path = for (names) |*name| {
            if (std.mem.eql(u8, name.slice(), "PATH")) break true;
        } else false;
        const envp = try gpa.allocSentinel(?[*:0]const u8, sources.len + @intFromBool(!has_path), null);
        @memset(envp, null);
        errdefer freeVector(gpa, envp);
        for (envp[0..sources.len], names, sources) |*slot, *name, *source| {
            slot.* = try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ name.slice(), source.value() }, 0);
        }
        if (!has_path) envp[sources.len] = try gpa.dupeSentinel(u8, "PATH=" ++ system_path.fixed, 0);
        const cwd = try gpa.dupeSentinel(u8, if (options.cwd) |*path| path.slice() else host_directory, 0);
        return .{ .argv = argv, .envp = envp, .cwd = cwd };
    }

    fn deinit(self: *StdioLaunch, gpa: std.mem.Allocator) void {
        freeVector(gpa, self.envp);
        freeVector(gpa, self.argv);
        gpa.free(self.cwd);
    }

    fn freeVector(gpa: std.mem.Allocator, vector: [:null]?[*:0]const u8) void {
        for (vector) |item| if (item) |z| {
            const bytes = std.mem.span(z);
            secret_value.wipeAndFree(gpa, @constCast(bytes[0 .. bytes.len + 1]), .of(u8), @returnAddress());
        };
        gpa.free(vector);
    }
};

pub const Live = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    connections: Connections,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, connections: *Connections, registry: *Registry) Live {
        connections.live = registry;
        return .{ .allocator = allocator, .io = io, .connections = connections.* };
    }

    pub fn prepare(self: *const Live, settings: *const hs.Settings, index: usize) !*Server {
        const gpa = self.allocator;
        const dest = try gpa.create(Server);
        errdefer gpa.destroy(dest);
        const transport = if (settings.tools.mcp.slice()[index].stdio == null) try self.connections.createClient(gpa, self.io, 1) else null;
        errdefer if (transport) |owned| Connections.destroyClient(gpa, owned);
        try self.connections.configure(gpa, self.io, dest, settings, index, transport);
        dest.dynamic = true;
        return dest;
    }
};

pub const Population = struct {
    children: usize = 0,
    endpoints: usize = 0,

    pub fn fromSettings(settings: *const hs.Settings) Population {
        var result: Population = .{};
        for (settings.tools.mcp.slice()) |*source| {
            if (!source.enabled.value) continue;
            if (source.stdio == null) result.endpoints += 1 else result.children += 1;
        }
        return result;
    }

    pub fn batchCount(endpoints: usize) usize {
        return std.math.divCeil(usize, endpoints, http.max_endpoints) catch unreachable;
    }

    pub fn backgroundStreams(endpoints: usize) usize {
        return 2 * endpoints;
    }
};

pub const Connections = struct {
    servers: []Server = &.{},
    http_clients: []*Transport = &.{},
    call_capacity: usize = 0,
    scratch: ?*auth_file.Scratch = null,
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,

    live: ?*Registry = null,
    host_directory: []const u8 = "",
    sign_ins: ?[]const u8 = null,

    pub const Refresh = struct { server: *Server, path: []const u8, generation: u64, trust: http.Trust, proxy: ?http.Proxy };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, settings: *const hs.Settings, host_directory: []const u8, sign_ins: ?[]const u8) !Connections {
        return initWithCapacity(gpa, io, settings, host_directory, sign_ins, Population.fromSettings(settings), 1);
    }

    pub fn initWithCapacity(gpa: std.mem.Allocator, io: std.Io, settings: *const hs.Settings, host_directory: []const u8, sign_ins: ?[]const u8, hosts: Population, call_capacity: usize) !Connections {
        var result: Connections = .{
            .servers = try gpa.alloc(Server, hosts.children + hosts.endpoints),
            .call_capacity = call_capacity,
            .host_directory = host_directory,
            .sign_ins = sign_ins,
            .trust = if (settings.network.ca_file) |*path| .{ .ca_file = path.slice() } else .system,
            .proxy = http.proxyFromEnvironment(),
        };
        var made: usize = 0;
        errdefer {
            for (result.servers[0..made]) |*server| freeServer(gpa, server);
            gpa.free(result.servers);
            result.destroyClients(gpa);
            if (result.scratch) |owned| destroyScratch(owned);
        }
        result.http_clients = try result.createClients(gpa, io, hosts.endpoints);
        var endpoint: usize = 0;
        if (sign_ins != null) result.scratch = try createScratch();
        for (settings.tools.mcp.slice(), 0..) |*source, index| {
            if (!source.enabled.value) continue;
            const transport = if (source.stdio == null) result.clientFor(endpoint) else null;
            try result.configure(gpa, io, &result.servers[made], settings, index, transport);
            endpoint += @intFromBool(transport != null);
            made += 1;
        }
        return result;
    }

    fn configure(self: Connections, gpa: std.mem.Allocator, io: std.Io, dest: *Server, settings: *const hs.Settings, index: usize, transport: ?*Transport) !void {
        const source = &settings.tools.mcp.slice()[index];
        dest.* = .{ .timeout_ms = source.call_timeout_ms.value, .background_after_ms = backgroundAfter(settings, source) };
        dest.label.set(settings.tools.mcp.names[index].slice()) catch unreachable;
        if (source.stdio) |options| {
            dest.transport = .{ .stdio = .{ .launch = try StdioLaunch.init(gpa, options, self.host_directory) } };
        } else {
            dest.transport.http.url.set(source.url.slice()) catch unreachable;
            dest.transport.http.token = source.bearer_token.bytes;
            errdefer dest.transport.http.token.wipe();
            try dest.attach(transport.?);
            if (source.bearer_token.value().len == 0) if (self.sign_ins) |directory| {
                const signed = try gpa.create(Server.SignedIn);
                errdefer gpa.destroy(signed);
                signed.* = .{ .state = undefined, .scratch = self.scratch.?, .io = io };
                try signed.state.init(directory, source.url.slice());
                dest.transport.http.sign_in = signed;
            };
        }
    }

    pub fn dispose(gpa: std.mem.Allocator, server: *Server) void {
        freeServer(gpa, server);
        if (server.dynamic) {
            if (server.transport == .http) destroyClient(gpa, server.transport.http.route.?.transport);
            gpa.destroy(server);
        } else server.* = .{ .background_after_ms = null };
    }

    pub fn anySignIn(self: Connections) bool {
        for (self.servers) |*server| if (signedIn(server) != null) return true;
        return false;
    }

    pub fn nextRefresh(self: Connections) ?Refresh {
        if (self.live) |live| {
            var it = live.targets();
            while (it.next()) |server| if (self.refreshFor(server)) |refresh| return refresh;
        } else for (self.servers) |*server| if (self.refreshFor(server)) |refresh| return refresh;
        return null;
    }

    fn refreshFor(self: Connections, server: *Server) ?Refresh {
        const signed = signedIn(server) orelse return null;
        const generation = signed.state.takeRefresh() orelse return null;
        return .{ .server = server.pin(), .path = signed.state.path.slice(), .generation = generation, .trust = self.trust, .proxy = self.proxy };
    }

    pub fn refreshEnded(_: Connections, server: *Server, ended: @import("mcp/auth_machine.zig").Ended) void {
        defer server.release();
        const signed = signedIn(server).?;
        signed.state.refreshEnded(signed.scratch, ended, signed.nowSeconds()) catch |err| Server.SignedIn.diagnoseLoadFailure(err);
    }

    fn signedIn(server: *const Server) ?*Server.SignedIn {
        return switch (server.transport) {
            .http => |*connection| connection.sign_in,
            .stdio => null,
        };
    }

    fn createScratch() !*auth_file.Scratch {
        return (try pages.Mapped(auth_file.Scratch).map()).value;
    }

    fn destroyScratch(owned: *auth_file.Scratch) void {
        (pages.Mapped(auth_file.Scratch){ .value = owned }).unmap();
    }

    fn createClients(self: Connections, gpa: std.mem.Allocator, io: std.Io, endpoints: usize) ![]*Transport {
        const clients = try gpa.alloc(*Transport, Population.batchCount(endpoints));
        var made: usize = 0;
        errdefer {
            for (clients[0..made]) |transport| destroyClient(gpa, transport);
            gpa.free(clients);
        }
        for (clients) |*transport| {
            const count = @min(http.max_endpoints, endpoints - made * http.max_endpoints);
            transport.* = try self.createClient(gpa, io, count);
            made += 1;
        }
        return clients;
    }

    fn clientFor(self: Connections, endpoint: usize) *Transport {
        return self.http_clients[endpoint / http.max_endpoints];
    }

    fn destroyClients(self: Connections, gpa: std.mem.Allocator) void {
        for (self.http_clients) |owned| destroyClient(gpa, owned);
        gpa.free(self.http_clients);
    }

    fn createClient(self: Connections, gpa: std.mem.Allocator, io: std.Io, endpoints: usize) !*Transport {
        const streams = std.math.cast(u32, self.call_capacity +| Population.backgroundStreams(endpoints)) orelse return error.TransportCapacityTooLarge;
        const made = try gpa.create(Transport);
        errdefer gpa.destroy(made);
        try made.init(gpa, io, .{ .trust = self.trust, .proxy = self.proxy, .stream_capacity = streams });
        return made;
    }

    fn destroyClient(gpa: std.mem.Allocator, owned: *Transport) void {
        owned.deinit();
        gpa.destroy(owned);
    }

    pub fn deinit(self: *Connections, gpa: std.mem.Allocator) void {
        for (self.servers) |*server| freeServer(gpa, server);
        gpa.free(self.servers);
        self.destroyClients(gpa);
        if (self.scratch) |owned| destroyScratch(owned);
        self.* = .{};
    }

    fn freeServer(gpa: std.mem.Allocator, server: *Server) void {
        switch (server.transport) {
            .http => |*connection| {
                connection.token.wipe();
                if (connection.sign_in) |signed| {
                    signed.state.deinit();
                    gpa.destroy(signed);
                }
            },
            .stdio => |*stdio| {
                if (stdio.connection) |connection| connection.deinit();
                stdio.launch.deinit(gpa);
            },
        }
    }

    pub fn recoverTask(self: Connections, key: []const u8) ?*Server {
        if (hs.validName(key)) return self.find(key);
        if (!std.mem.startsWith(u8, key, Server.task_prefix)) return null;
        if (self.live) |live| {
            for (live.slice()) |server| {
                if (std.mem.eql(u8, &server.taskKey(), key)) return server;
                if (server.fallback) |old| if (std.mem.eql(u8, &old.taskKey(), key)) return old;
            }
        } else for (self.servers) |*server| {
            if (std.mem.eql(u8, &server.taskKey(), key)) return server;
        }
        return null;
    }

    pub fn find(self: Connections, name: []const u8) ?*Server {
        if (self.live) |live| {
            const server = live.entries[live.indexOf(name) orelse return null];
            return server.fallback orelse server;
        }
        for (self.servers) |*server| if (std.mem.eql(u8, server.name(), name)) return server;
        return null;
    }
};

fn backgroundAfter(settings: *const hs.Settings, server: *const hs.McpServer) ?u64 {
    const own = server.background_after_ms orelse return settings.execution.background_after_ms.value;
    return if (own.value == 0) null else own.value;
}

pub fn nowMs(io: std.Io) u64 {
    return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

test "MCP startup checks configured sign-ins even when scratch is available" {
    const gpa = std.testing.allocator;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var connections = try Connections.init(gpa, std.testing.io, settings, "/host", "/home");
    defer connections.deinit(gpa);
    try std.testing.expect(!connections.anySignIn());
}

test "MCP Host runtime owns HTTP targets and the child's argv, cwd and envp" {
    const gpa = std.testing.allocator;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: @import("start_report.zig").Failure = undefined;
    try hs.apply(settings, gpa,
        \\{"providers":{},"execution":{"backgroundAfterMs":5},"tools":{"mcp":{"web":{"url":"http://127.0.0.1:9/mcp","bearerToken":{"value":"web-key"}},
        \\"local":{"stdio":{"command":"local-mcp","args":["--one",""],"env":{"TOKEN":{"value":"local-key"}}},"callTimeoutMs":17,"backgroundAfterMs":0},
        \\"slow":{"url":"http://127.0.0.1:9/mcp","bearerToken":{"value":"slow-key"},"backgroundAfterMs":120000}}}}
    , .pipe, .{
        .preset = struct {
            fn check(_: std.mem.Allocator, _: std.json.ObjectMap) error{OutOfMemory}!?[]const u8 {
                return null;
            }
        }.check,
        .host_field = struct {
            fn none(_: []const u8) bool {
                return false;
            }
        }.none,
    }, &failure);
    try hs.anchor(settings, "/host");
    var runtime = try Connections.init(gpa, std.testing.io, (try hs.seal(settings, &failure)).get(), "/host", "/home");
    defer runtime.deinit(gpa);
    try std.testing.expect(!runtime.anySignIn());
    settings.deinit();
    const web = runtime.find("web").?.sendable().?;
    try std.testing.expectEqual(runtime.find("slow").?.sendable().?.transport, web.transport);
    try std.testing.expect(web.endpoint != runtime.find("slow").?.sendable().?.endpoint);
    try std.testing.expectEqualStrings("web-key", web.bearer_token);
    const local = runtime.find("local").?;
    const launch = &local.transport.stdio.launch;
    try std.testing.expectEqualStrings("local-mcp", std.mem.span(launch.argv[0].?));
    try std.testing.expectEqualStrings("--one", std.mem.span(launch.argv[1].?));
    try std.testing.expectEqualStrings("", std.mem.span(launch.argv[2].?));
    try std.testing.expectEqualStrings("TOKEN=local-key", std.mem.span(launch.envp[0].?));
    try std.testing.expectEqualStrings("PATH=" ++ system_path.fixed, std.mem.span(launch.envp[1].?));
    try std.testing.expectEqualStrings("/host", launch.cwd);
    const key = local.taskKey();
    try std.testing.expect(!hs.validName(&key));
    try std.testing.expect(std.mem.indexOf(u8, &key, "local-key") == null);
    try std.testing.expect(runtime.recoverTask("local") == local);
    try std.testing.expect(runtime.recoverTask(&key) == local);
    try std.testing.expect(runtime.recoverTask("@2:unknown") == null);
    std.mem.swap(?[*:0]const u8, &launch.envp[0], &launch.envp[1]);
    try std.testing.expect(runtime.recoverTask(&key) == local);
    std.mem.swap(?[*:0]const u8, &launch.argv[1], &launch.argv[2]);
    try std.testing.expect(runtime.recoverTask(&key) == null);
    try std.testing.expectEqual(@as(u64, 17), local.timeout_ms);
    try std.testing.expectEqual(@as(?u64, 5), runtime.find("web").?.background_after_ms);
    try std.testing.expectEqual(@as(?u64, null), local.background_after_ms);
    try std.testing.expectEqual(@as(?u64, 120_000), runtime.find("slow").?.background_after_ms);
}

test "a server without a token sends what its sign-in file holds, and a refused sign-in sends nothing" {
    try checkSignInFile(null);
}

test "malformed sign-in file blocks HTTP until repaired" {
    try checkSignInFile(error.InvalidRecord);
}

test "unreadable sign-in file blocks HTTP until repaired" {
    try checkSignInFile(error.InsecureCredentialFile);
}

fn checkSignInFile(failure: ?anyerror) !void {
    const gpa = std.testing.allocator;
    const auth_record = @import("mcp/auth_record.zig");
    var transport: Transport = undefined;
    try transport.init(gpa, std.testing.io, .{});
    defer transport.deinit();
    var server = try Server.testingHttp(&transport, "docs", "https://mcp.example.test/mcp", "", 1_000);
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var signed: Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = std.testing.io };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(std.testing.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root);
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try signed.state.init(try std.fmt.bufPrint(&directory, "{s}/mcp", .{root[0..root_len]}), "https://mcp.example.test/mcp");
    defer signed.state.deinit();
    server.transport.http.sign_in = &signed;

    const before = server.httpTarget().?.ready;
    try std.testing.expectEqualStrings("", before.server.bearer_token);
    try std.testing.expect(before.auth == null);

    var record: auth_record.Record = .{ .generation = 0 };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set("https://auth.example.test/token");
    try record.access_token.set("access.one");
    if (failure) |expected| {
        const path = signed.state.path.slice();
        for ([_]bool{ false, true }) |prior| {
            if (prior) try std.testing.expectEqualStrings("access.one", server.httpTarget().?.ready.server.bearer_token);
            try auth_file.writeMalformedForTesting(path);
            if (expected == error.InsecureCredentialFile) {
                const file = try std.Io.Dir.openFileAbsolute(std.testing.io, path, .{});
                defer file.close(std.testing.io);
                try file.setPermissions(std.testing.io, .fromMode(0o644));
            }
            try std.testing.expectEqual(Server.HttpTarget{ .load_failed = expected }, server.httpTarget().?);
            try std.testing.expect(server.sendable() == null);
            try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&signed.state.token), 0));
            try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&scratch.record), 0));
            try std.Io.Dir.deleteFileAbsolute(std.testing.io, path);
            if (prior) {
                try record.access_token.set("access.two");
            } else try std.testing.expectEqualStrings("", server.httpTarget().?.ready.server.bearer_token);
            _ = try auth_file.signIn(path, scratch, &record);
        }
        try std.testing.expectEqualStrings("access.two", server.httpTarget().?.ready.server.bearer_token);
        return;
    }
    _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
    const after = server.httpTarget().?.ready;
    try std.testing.expectEqualStrings("access.one", after.server.bearer_token);
    try std.testing.expectEqual(1, after.auth.?.generation);

    after.auth.?.report(.unauthorized);
    try std.testing.expectEqual(Server.HttpTarget{ .sign_in = .refused }, server.httpTarget().?);
    try std.testing.expectEqual(@as(?Transport.Server, null), server.sendable());
}

test "MCP startup assigns every HTTP endpoint a transport across complete and partial batches" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, http.max_endpoints, http.max_endpoints + 1, 2 * http.max_endpoints }) |count| {
        var connections: Connections = .{ .call_capacity = 100 };
        connections.http_clients = try connections.createClients(gpa, std.testing.io, count);
        defer connections.destroyClients(gpa);
        for (0..count) |index| {
            const transport = connections.clientFor(index);
            _ = try transport.addServer("http://127.0.0.1:1/mcp");
            if (index != 0) try std.testing.expectEqual(index % http.max_endpoints == 0, transport != connections.clientFor(index - 1));
        }
    }
}

test "live MCP polling reserves stdio slots and emits connected children in registry order until unpinned" {
    const argv = [_:null]?[*:0]const u8{"/bin/cat"};
    const envp = [_:null]?[*:0]const u8{};
    var children: [3]Server = @splat(.{ .background_after_ms = null, .transport = .{ .stdio = .{ .launch = undefined } } });
    defer for (&children) |*server| {
        if (server.transport.stdio.connection) |connection| connection.deinit();
    };
    for (&children) |*server| {
        server.transport.stdio.connection = try Connection.start(std.testing.allocator, .{ .generation = 1, .argv = &argv, .envp = &envp, .client = client }, 0);
    }
    children[0].fallback = &children[1];
    var idle: Server = .{ .background_after_ms = null, .transport = .{ .stdio = .{ .launch = undefined } } };
    var web: Server = .{ .background_after_ms = null, .next_retired = &children[2] };
    var http_target: Server = .{ .background_after_ms = null };
    var entries = [_]*Server{ &children[0], &http_target, &idle };
    const registry: Registry = .{ .entries = &entries, .len = entries.len, .retired = &web };
    _ = children[2].pin();
    var fds: [4 * pollfds_per_child]std.posix.pollfd = undefined;
    for ([_]usize{ 3, 2 }) |connected| {
        try std.testing.expectEqual((connected + 1) * pollfds_per_child, registry.pollCapacity());
        const actual = registry.pollfds(fds[0..registry.pollCapacity()]);
        try std.testing.expectEqual(connected * pollfds_per_child, actual.len);
        for (children[0..connected], 0..) |*server, i| {
            for (server.pollfds(), 0..) |expected, j| try std.testing.expectEqual(expected.fd, actual[i * pollfds_per_child + j].fd);
        }
        if (connected == 3) children[2].release();
    }
}

test "live MCP refresh visits each current and fallback before pinned retirees and preserves skipped requests" {
    var signed: [5]Server.SignedIn = undefined;
    var servers: [5]Server = @splat(.{ .background_after_ms = null });
    for (&servers, &signed) |*server, *auth| {
        auth.state = .{ .refresh = 1 };
        server.transport.http.sign_in = auth;
    }
    servers[0].fallback = &servers[1];
    servers[3].next_retired = servers[4].pin();
    defer servers[4].release();
    var entries = [_]*Server{ &servers[0], &servers[2] };
    var registry: Registry = .{ .entries = &entries, .len = entries.len, .retired = &servers[3] };
    var connections: Connections = .{ .servers = &servers, .live = &registry };
    try std.testing.expect(connections.anySignIn());
    for ([_]usize{ 0, 1, 2, 4 }) |i| {
        const refresh = connections.nextRefresh().?;
        defer refresh.server.release();
        try std.testing.expectEqual(&servers[i], refresh.server);
    }
    try std.testing.expect(connections.nextRefresh() == null);
    connections.live = null;
    const remaining = connections.nextRefresh().?;
    defer remaining.server.release();
    try std.testing.expectEqual(&servers[3], remaining.server);
}
