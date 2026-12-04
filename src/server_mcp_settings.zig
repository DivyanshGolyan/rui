const std = @import("std");
const hs = @import("host_settings.zig");
const protocol = @import("protocol.zig");
const secret_value = @import("secret_value.zig");
const http = @import("http1").request;
const post = @import("mcp/post.zig");
const system_path = @import("os/system_path.zig");

pub const default_timeout_ms = hs.default_mcp_call_timeout_ms;

pub const Server = struct {
    label: protocol.Bounded(hs.max_mcp_name_bytes) = .{},
    timeout_ms: u64 = default_timeout_ms,
    transport: union(enum) {
        http: Http,
        stdio: StdioLaunch,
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

const StdioLaunch = struct {
    argv: [:null]?[*:0]const u8,
    envp: [:null]?[*:0]const u8,
    cwd: [:0]u8,

    fn init(gpa: std.mem.Allocator, options: *const hs.McpStdio, host_directory: []const u8) !StdioLaunch {
        const argv = try gpa.allocSentinel(?[*:0]const u8, 1 + options.args.entries.len, null);
        @memset(argv, null);
        errdefer freeVector(gpa, argv);
        argv[0] = try gpa.dupeZ(u8, options.command.slice());
        for (argv[1..], options.args.entries) |*slot, arg| slot.* = try gpa.dupeZ(u8, arg);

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
        if (!has_path) envp[sources.len] = try gpa.dupeZ(u8, "PATH=" ++ system_path.fixed);
        const cwd = try gpa.dupeZ(u8, if (options.cwd) |*path| path.slice() else host_directory);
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
        var made: Connections = .{ .servers = servers[0..0] };
        errdefer {
            for (made.servers) |*server| freeServer(gpa, server);
            gpa.free(servers);
        }
        for (servers, settings.tools.mcp.names[0..settings.tools.mcp.len], settings.tools.mcp.slice()) |*dest, *name, *source| {
            dest.* = .{ .timeout_ms = source.call_timeout_ms.value };
            dest.label.set(name.slice()) catch unreachable;
            if (source.stdio) |*options| {
                dest.transport = .{ .stdio = try StdioLaunch.init(gpa, options, host_directory) };
            } else {
                dest.transport.http.url.set(source.url.slice()) catch unreachable;
                dest.transport.http.token = source.bearer_token.bytes;
            }
            made.servers.len += 1;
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
            .stdio => |*launch| launch.deinit(gpa),
        }
    }

    pub fn find(self: Connections, name: []const u8) ?*Server {
        for (self.servers) |*server| if (std.mem.eql(u8, server.name(), name)) return server;
        return null;
    }
};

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
    const launch = &local.transport.stdio;
    try std.testing.expectEqualStrings("local-mcp", std.mem.span(launch.argv[0].?));
    try std.testing.expectEqualStrings("--one", std.mem.span(launch.argv[1].?));
    try std.testing.expectEqualStrings("", std.mem.span(launch.argv[2].?));
    try std.testing.expectEqualStrings("TOKEN=local-key", std.mem.span(launch.envp[0].?));
    try std.testing.expectEqualStrings("PATH=" ++ system_path.fixed, std.mem.span(launch.envp[1].?));
    try std.testing.expectEqualStrings("/host", launch.cwd);
    try std.testing.expectEqual(@as(u64, 17), local.timeout_ms);
}
