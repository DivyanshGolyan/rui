const std = @import("std");
const hs = @import("host_settings.zig");
const protocol = @import("protocol.zig");
const secret_value = @import("secret_value.zig");
const http = @import("http1").request;
const post = @import("mcp/post.zig");
const system_path = @import("os/system_path.zig");
const Connection = @import("mcp/Connection.zig");
const retry = @import("mcp/relist.zig");
const stderr = @import("stderr.zig");

pub const Client = post.Client;
pub const client: Client = .{ .name = "rui", .version = protocol.wire_version };
pub const pollfds_per_child = 3;
pub const spawn_transient_fds = 4;

pub const default_timeout_ms = hs.default_mcp_call_timeout_ms;

pub const Server = struct {
    label: protocol.Bounded(hs.max_mcp_name_bytes) = .{},
    timeout_ms: u64 = default_timeout_ms,
    transport: union(enum) {
        http: Http,
        stdio: Stdio,
    } = .{ .http = .{} },

    const Http = struct {
        url: protocol.Bounded(http.max_url_bytes) = .{},
        token: secret_value.Key = .{},
    };

    pub fn name(self: *const Server) []const u8 {
        return self.label.slice();
    }

    pub fn httpTarget(self: *const Server) ?post.Server {
        const connection = switch (self.transport) {
            .http => |*value| value,
            .stdio => return null,
        };
        return .{
            .target = http.parseTarget(connection.url.slice()) catch return null,
            .bearer_token = connection.token.slice(),
            .label = self.name(),
        };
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
            .stdio => |*stdio| if (stdio.connection) |connection| connection.wakeAt() else stdio.retry_at_ms,
        };
    }

    pub fn pollfds(self: *const Server) [pollfds_per_child]std.posix.pollfd {
        return switch (self.transport) {
            .http => @splat(.{ .fd = -1, .events = 0, .revents = 0 }),
            .stdio => |*stdio| if (stdio.connection) |connection| connection.pollfds() else @splat(.{ .fd = -1, .events = 0, .revents = 0 }),
        };
    }

    pub fn testingHttp(name_: []const u8, url: []const u8, token: []const u8, timeout_ms: u64) !Server {
        if (!@import("builtin").is_test) @compileError("test-only MCP fixture");
        var server: Server = .{ .timeout_ms = timeout_ms };
        try server.label.set(name_);
        try server.transport.http.url.set(url);
        if (token.len > secret_value.max_key_bytes) return error.NoRoom;
        @memcpy(server.transport.http.token.bytes[0..token.len], token);
        server.transport.http.token.len = token.len;
        return server;
    }
};

const Stdio = struct {
    launch: StdioLaunch,
    next_generation: u64,
    connection: ?*Connection = null,
    retry_at_ms: ?u64 = 0,
    failures: u32 = 0,
    ready_since_ms: ?u64 = null,

    /// Returns true on the first successful probe of a generation.
    fn service(self: *Stdio, gpa: std.mem.Allocator, name: []const u8, now_ms: u64) bool {
        if (self.connection) |connection| {
            connection.step(now_ms);
            switch (connection.state()) {
                .probing => {},
                .ready => if (self.ready_since_ms == null) {
                    self.ready_since_ms = now_ms;
                    return true;
                },
                .closed => |failure| {
                    if (self.retry_at_ms == null) {
                        stderr.diagnostic("rui: MCP stdio server {s} disconnected ({s})\n", .{ name, @tagName(failure) });
                        self.backoff(now_ms);
                    }
                    if (connection.isReaped() and !connection.hasTickets()) {
                        connection.deinit();
                        self.connection = null;
                    }
                },
            }
            return false;
        }
        if (now_ms < self.retry_at_ms.?) return false;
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
            self.backoff(now_ms);
            return false;
        };
        self.retry_at_ms = null;
        return false;
    }

    fn backoff(self: *Stdio, now_ms: u64) void {
        if (self.ready_since_ms) |since| if (now_ms -| since >= 60_000) {
            self.failures = 0;
        };
        self.ready_since_ms = null;
        self.failures +|= 1;
        self.retry_at_ms = now_ms +| retry.jittered(retry.retryDelay(self.failures), retry.mix(0, 0, self.next_generation, now_ms));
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

    pub fn init(gpa: std.mem.Allocator, settings: *const hs.Settings, host_directory: []const u8) !Connections {
        const servers = try gpa.alloc(Server, settings.tools.mcp.len);
        var made: usize = 0;
        errdefer {
            for (servers[0..made]) |*server| freeServer(gpa, server);
            gpa.free(servers);
        }
        for (servers, settings.tools.mcp.names[0..settings.tools.mcp.len], settings.tools.mcp.slice(), 1..) |*dest, *name, *source, generation| {
            dest.* = .{ .timeout_ms = source.call_timeout_ms.value };
            dest.label.set(name.slice()) catch unreachable;
            if (source.stdio) |*options| {
                dest.transport = .{ .stdio = .{ .launch = try StdioLaunch.init(gpa, options, host_directory), .next_generation = generation } };
            } else {
                dest.transport.http.url.set(source.url.slice()) catch unreachable;
                dest.transport.http.token = source.bearer_token.bytes;
            }
            made += 1;
        }
        return .{ .servers = servers };
    }

    pub fn deinit(self: *Connections, gpa: std.mem.Allocator) void {
        for (self.servers) |*server| freeServer(gpa, server);
        gpa.free(self.servers);
        self.* = .{};
    }

    fn freeServer(gpa: std.mem.Allocator, server: *Server) void {
        switch (server.transport) {
            .http => |*connection| connection.token.wipe(),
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
        \\{"providers":{},"tools":{"mcp":{"web":{"url":"http://127.0.0.1:9/mcp","bearerToken":{"value":"web-key"}},
        \\"local":{"stdio":{"command":"local-mcp","args":["--one",""],"env":{"TOKEN":{"value":"local-key"}}},"callTimeoutMs":17}}}}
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
    var runtime = try Connections.init(gpa, (try hs.seal(settings, &failure)).get(), "/host");
    defer runtime.deinit(gpa);
    settings.deinit();
    const web = runtime.find("web").?.httpTarget().?;
    try std.testing.expectEqualStrings("127.0.0.1:9", web.target.authority);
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
}
