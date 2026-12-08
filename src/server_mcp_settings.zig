const std = @import("std");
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
const server_mcp_auth = @import("server_mcp_auth.zig");

pub const Client = post.Client;
pub const client: Client = .{ .name = "rui", .version = protocol.wire_version };
pub const pollfds_per_child = 3;
pub const spawn_transient_fds = 4;

pub const default_timeout_ms = hs.default_mcp_call_timeout_ms;

pub const Server = struct {
    label: protocol.Bounded(hs.max_mcp_name_bytes) = .{},
    timeout_ms: u64 = default_timeout_ms,
    /// How long a call runs before it is backgrounded; null keeps it in the foreground.
    background_after_ms: ?u64,
    transport: union(enum) {
        http: Http,
        stdio: Stdio,
    } = .{ .http = .{} },

    const Http = struct {
        url: protocol.Bounded(hs.Url.max_bytes) = .{},
        token: secret_value.Key = .{},
        /// Set once the Host's MCP client has this server as an endpoint.
        route: ?Route = null,
        /// The person's sign-in, for a server configured without a token.
        sign_in: ?*SignedIn = null,
    };

    const Route = struct { transport: *Transport, endpoint: http.Endpoint };

    /// A sign-in with what reading its record file takes: the Connections' one
    /// scratch (the Host loop reads one file at a time) and the wall clock.
    pub const SignedIn = struct {
        state: server_mcp_auth.SignIn,
        scratch: *auth_file.Scratch,
        io: std.Io,

        fn nowSeconds(self: *const SignedIn) i64 {
            return @intCast(@divTrunc(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds, std.time.ns_per_s));
        }

        /// The server refused the token of `generation`.
        pub fn refused(self: *SignedIn, generation: u64, refusal: server_mcp_auth.Refusal) void {
            self.state.refused(self.scratch, generation, refusal, self.nowSeconds());
        }
    };

    /// What a request to an HTTP server may do now.
    pub const HttpTarget = union(enum) {
        /// Send; a refusal of `generation`'s token goes to `SignedIn.refused`.
        ready: struct { server: Transport.Server, generation: ?u64 = null },
        /// A refresh of the sign-in is out or due: send nothing now.
        hold,
        /// Only the person signing in again helps.
        sign_in: @import("mcp/auth_machine.zig").Reason,
    };

    pub fn name(self: *const Server) []const u8 {
        return self.label.slice();
    }

    /// Reads the server's sign-in afresh, so a sign-in, sign-out or another
    /// Host's refresh counts, and says what a request may carry.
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
        signed.state.load(signed.scratch, now);
        return switch (signed.state.bearer(now)) {
            .none => .{ .ready = .{ .server = server } },
            .token => |token| ready: {
                server.bearer_token = token.bytes;
                break :ready .{ .ready = .{ .server = server, .generation = token.generation } };
            },
            .hold => .hold,
            .refused => |reason| .{ .sign_in = reason },
        };
    }

    /// The server's target when a request may go now; null otherwise.
    pub fn sendable(self: *const Server) ?Transport.Server {
        const target = self.httpTarget() orelse return null;
        return if (target == .ready) target.ready.server else null;
    }

    /// Makes this HTTP server an endpoint of the Host's MCP client.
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

    pub fn service(self: *Server, gpa: std.mem.Allocator, now_ms: u64) bool {
        return switch (self.transport) {
            .http => false,
            .stdio => |*stdio| stdio.service(gpa, self.name(), now_ms),
        };
    }

    pub fn wakeAt(self: *const Server) ?u64 {
        return switch (self.transport) {
            .http => null,
            .stdio => |*stdio| if (stdio.connection) |connection| connection.wakeAt() else stdio.lifecycle.wakeAt(),
        };
    }

    pub fn pollfds(self: *const Server) [pollfds_per_child]std.posix.pollfd {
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
    next_generation: u64,
    connection: ?*Connection = null,
    lifecycle: reconnect.Slot = .{},

    /// Returns true on the first successful probe of a generation.
    fn service(self: *Stdio, gpa: std.mem.Allocator, name: []const u8, now_ms: u64) bool {
        if (self.connection) |connection| {
            connection.step(now_ms);
            const state = connection.state();
            const event: reconnect.Slot.Event = switch (state) {
                .probing => .probing,
                .ready => .ready,
                .closed => .{ .closed = .{ .reaped = connection.isReaped(), .drained = !connection.hasTickets() } },
            };
            const effect = self.lifecycle.apply(event, now_ms, self.next_generation);
            if (effect == .diagnose or effect == .diagnose_and_release) {
                stderr.diagnostic("rui: MCP stdio server {s} disconnected ({s})\n", .{ name, @tagName(state.closed) });
            }
            if (effect == .release or effect == .diagnose_and_release) {
                connection.deinit();
                self.connection = null;
            }
            return effect == .publish_ready;
        }
        if (self.lifecycle.apply(.idle, now_ms, self.next_generation) != .launch) return false;
        const generation = self.next_generation;
        self.next_generation += hs.max_mcp_servers;
        self.connection = Connection.start(gpa, .{
            .generation = generation,
            .argv = self.launch.argv.ptr,
            .envp = self.launch.envp.ptr,
            .cwd = self.launch.cwd.ptr,
            .client = client,
        }, now_ms) catch |err| {
            stderr.diagnostic("rui: MCP stdio server {s} could not start ({s})\n", .{ name, @errorName(err) });
            _ = self.lifecycle.apply(.launch_failed, now_ms, self.next_generation);
            return false;
        };
        _ = self.lifecycle.apply(.started, now_ms, self.next_generation);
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

pub const Connections = struct {
    servers: []Server = &.{},
    /// The Host's MCP client, present when any server is reached over HTTP.
    http_client: ?*Transport = null,
    /// Where sign-in record files are read, shared by every sign-in; present
    /// only when some server signs in.
    scratch: ?*auth_file.Scratch = null,
    /// How the Host reaches servers, and so their sign-ins' token endpoints.
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,

    /// A sign-in refresh for the auth worker: the record file, the generation to
    /// refresh, and the `server` whose `refreshEnded` takes the answer.
    pub const Refresh = struct { server: usize, path: []const u8, generation: u64, trust: http.Trust, proxy: ?http.Proxy };

    /// `sign_ins` is the directory of sign-in record files; null when the Host
    /// has none, and then a server without a token is reached without one.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, settings: *const hs.Settings, host_directory: []const u8, sign_ins: ?[]const u8) !Connections {
        const servers = try gpa.alloc(Server, settings.tools.mcp.len);
        var made: usize = 0;
        var http_client: ?*Transport = null;
        var scratch: ?*auth_file.Scratch = null;
        const trust: http.Trust = if (settings.network.ca_file) |*path| .{ .ca_file = path.slice() } else .system;
        const proxy = http.proxyFromEnvironment();
        errdefer {
            for (servers[0..made]) |*server| freeServer(gpa, server);
            gpa.free(servers);
            if (http_client) |owned| destroyClient(gpa, owned);
            if (scratch) |owned| destroyScratch(gpa, owned);
        }
        for (servers, settings.tools.mcp.names[0..settings.tools.mcp.len], settings.tools.mcp.slice(), 1..) |*dest, *name, *source, generation| {
            dest.* = .{ .timeout_ms = source.call_timeout_ms.value, .background_after_ms = backgroundAfter(settings, source) };
            dest.label.set(name.slice()) catch unreachable;
            if (source.stdio) |options| {
                dest.transport = .{ .stdio = .{ .launch = try StdioLaunch.init(gpa, options, host_directory), .next_generation = generation } };
            } else {
                dest.transport.http.url.set(source.url.slice()) catch unreachable;
                dest.transport.http.token = source.bearer_token.bytes;
                if (http_client == null) http_client = try createClient(gpa, io, trust, proxy);
                try dest.attach(http_client.?);
                if (source.bearer_token.value().len == 0) if (sign_ins) |directory| {
                    if (scratch == null) scratch = try createScratch(gpa);
                    const signed = try gpa.create(Server.SignedIn);
                    errdefer gpa.destroy(signed);
                    signed.* = .{ .state = undefined, .scratch = scratch.?, .io = io };
                    try signed.state.init(directory, source.url.slice());
                    dest.transport.http.sign_in = signed;
                };
            }
            made += 1;
        }
        return .{ .servers = servers, .http_client = http_client, .scratch = scratch, .trust = trust, .proxy = proxy };
    }

    /// The next sign-in that wants a refresh, handed over once.
    pub fn nextRefresh(self: Connections) ?Refresh {
        for (self.servers, 0..) |*server, index| {
            const signed = signedIn(server) orelse continue;
            const generation = signed.state.takeRefresh() orelse continue;
            return .{ .server = index, .path = signed.state.path.slice(), .generation = generation, .trust = self.trust, .proxy = self.proxy };
        }
        return null;
    }

    /// The auth worker's answer to `nextRefresh`'s hand-off for `server`.
    pub fn refreshEnded(self: Connections, server: usize, ended: @import("mcp/auth_machine.zig").Ended) void {
        const signed = signedIn(&self.servers[server]) orelse return;
        signed.state.refreshEnded(signed.scratch, ended, signed.nowSeconds());
    }

    fn signedIn(server: *const Server) ?*Server.SignedIn {
        return switch (server.transport) {
            .http => |*connection| connection.sign_in,
            .stdio => null,
        };
    }

    fn createScratch(gpa: std.mem.Allocator) !*auth_file.Scratch {
        return gpa.create(auth_file.Scratch);
    }

    fn destroyScratch(gpa: std.mem.Allocator, owned: *auth_file.Scratch) void {
        std.crypto.secureZero(u8, std.mem.asBytes(owned));
        gpa.destroy(owned);
    }

    fn createClient(gpa: std.mem.Allocator, io: std.Io, trust: http.Trust, proxy: ?http.Proxy) !*Transport {
        const made = try gpa.create(Transport);
        errdefer gpa.destroy(made);
        try made.init(gpa, io, .{ .trust = trust, .proxy = proxy });
        return made;
    }

    fn destroyClient(gpa: std.mem.Allocator, owned: *Transport) void {
        owned.deinit();
        gpa.destroy(owned);
    }

    pub fn deinit(self: *Connections, gpa: std.mem.Allocator) void {
        for (self.servers) |*server| freeServer(gpa, server);
        gpa.free(self.servers);
        if (self.http_client) |owned| destroyClient(gpa, owned);
        if (self.scratch) |owned| destroyScratch(gpa, owned);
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

    pub fn shutdown(self: Connections, io: std.Io) void {
        const now = nowMs(io);
        for (self.servers) |*server| if (server.transport == .stdio) {
            if (server.transport.stdio.connection) |connection| connection.shutdown(now);
        };
        while (true) {
            var next: ?u64 = null;
            const observed = nowMs(io);
            for (self.servers) |*server| if (server.transport == .stdio) {
                if (server.transport.stdio.connection) |connection| {
                    connection.step(observed);
                    if (connection.wakeAt()) |at| next = if (next) |prior| @min(prior, at) else at;
                }
            };
            const at = next orelse break;
            var empty: [0]std.posix.pollfd = .{};
            _ = std.posix.poll(&empty, @intCast(@min(25, at -| observed))) catch {};
        }
    }

    pub fn stdioCount(self: Connections) usize {
        var count: usize = 0;
        for (self.servers) |*server| count += @intFromBool(server.transport == .stdio);
        return count;
    }

    pub fn find(self: Connections, name: []const u8) ?*Server {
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
    var runtime = try Connections.init(gpa, std.testing.io, (try hs.seal(settings, &failure)).get(), "/host", null);
    defer runtime.deinit(gpa);
    settings.deinit();
    const web = runtime.find("web").?.sendable().?;
    try std.testing.expectEqual(runtime.http_client.?, web.transport);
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
    try std.testing.expectEqual(@as(u64, 17), local.timeout_ms);
    try std.testing.expectEqual(@as(?u64, 5), runtime.find("web").?.background_after_ms);
    try std.testing.expectEqual(@as(?u64, null), local.background_after_ms);
    try std.testing.expectEqual(@as(?u64, 120_000), runtime.find("slow").?.background_after_ms);
}

test "a server without a token sends what its sign-in file holds, and a refused sign-in sends nothing" {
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

    // No sign-in yet: the request goes without a token.
    const before = server.httpTarget().?.ready;
    try std.testing.expectEqualStrings("", before.server.bearer_token);
    try std.testing.expectEqual(@as(?u64, null), before.generation);

    // The person signs in: the next request reads the file and carries its token.
    var record: auth_record.Record = .{ .generation = 0 };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set("https://auth.example.test/token");
    try record.access_token.set("access.one");
    _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
    const after = server.httpTarget().?.ready;
    try std.testing.expectEqualStrings("access.one", after.server.bearer_token);
    try std.testing.expectEqual(@as(?u64, 1), after.generation);

    // The server refuses it and no refresh can help: nothing is sent until a new sign-in.
    signed.refused(after.generation.?, .unauthorized);
    try std.testing.expectEqual(Server.HttpTarget{ .sign_in = .refused }, server.httpTarget().?);
    try std.testing.expectEqual(@as(?Transport.Server, null), server.sendable());
}
