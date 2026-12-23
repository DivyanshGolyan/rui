const std = @import("std");
const hs = @import("host_settings.zig");
const host = @import("host_start.zig");
const protocol = @import("protocol.zig");
const Lifecycle = @import("server_host.zig").Lifecycle;
const Failure = @import("start_report.zig").Failure;
const Store = @import("store.zig").Store;
const Auth = @import("McpAuth.zig");
const auth_file = @import("mcp/auth_file.zig");
const commands = @import("mcp_commands.zig");
const Relist = @import("server_mcp_relist.zig").Relist;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Operation = enum { list, get, add, update, enable, disable, remove, reload, sign_in, sign_out };
const Command = struct {
    operation: Operation,
    name: ?[]const u8 = null,
    config: ?std.json.Value = null,
    scope: ?[]const u8 = null,

    fn parse(arena: Allocator, bytes: []const u8) !Command {
        const request = try std.json.parseFromSliceLeaky(Command, arena, bytes, .{ .parse_numbers = false });
        if (request.name) |name| {
            if (!hs.validName(name) or request.operation == .list) return error.InvalidServerName;
        } else if (request.operation != .list and request.operation != .reload) return error.ServerNameRequired;
        if (request.scope != null and request.operation != .sign_in) return error.UnexpectedScope;
        if (request.operation == .add or request.operation == .update) {
            if (request.config == null or request.config.? != .object) return error.ServerConfigRequired;
        } else if (request.config != null) return error.UnexpectedServerConfig;
        return request;
    }
};

pub const Manager = struct {
    process: std.process.Init,
    saved_directory: ?[]const u8,
    settings: *hs.Settings,
    relist: *Relist,
    lifecycle: *Lifecycle,
    store: *Store,
    auth: Auth,
    mutex: std.Io.Mutex = .init,

    pub fn start(source: ?std.process.Init, directory: []const u8, persistent: bool, original: *const hs.Settings, relist: *Relist, lifecycle: *Lifecycle, store: *Store, sign_ins: ?[]const u8) !?*Manager {
        const process = source orelse return null;
        const manager = try process.gpa.create(Manager);
        errdefer process.gpa.destroy(manager);
        const copy = try process.gpa.create(hs.Settings);
        errdefer process.gpa.destroy(copy);
        copy.* = .{};
        errdefer copy.deinit();
        copy.network = original.network;
        copy.execution.background_after_ms = original.execution.background_after_ms;
        try hs.copyMcp(copy, original, process.gpa);
        manager.* = .{ .process = process, .saved_directory = if (persistent) directory else null, .settings = copy, .relist = relist, .lifecycle = lifecycle, .store = store, .auth = .{ .init = process, .directory = sign_ins orelse "", .capacity = relist.capacity, .on_signed_in = .{ .context = manager, .notify = onSignedIn } } };
        return manager;
    }

    pub fn stop(active: ?*Manager) void {
        const self = active orelse return;
        defer self.process.gpa.destroy(self);
        self.auth.deinit();
        self.settings.deinit();
        self.process.gpa.destroy(self.settings);
    }

    fn onSignedIn(context: *anyopaque, url: []const u8) void {
        const self: *Manager = @ptrCast(@alignCast(context));
        self.relist.signedIn(url);
        self.lifecycle.wakeDispatch();
    }

    pub fn execute(self: *Manager, allocator: Allocator, bytes: []const u8) ![]const u8 {
        var scratch = std.heap.ArenaAllocator.init(self.process.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const request = Command.parse(arena, bytes) catch |err| return refusal(allocator, @errorName(err));
        self.mutex.lockUncancelable(self.process.io);
        defer self.mutex.unlock(self.process.io);
        if (!self.lifecycle.launchAllowed()) return refusal(allocator, "Host is stopping");
        var failure: Failure = .init(.settings_invalid, "Invalid server configuration");
        const link = self.apply(arena, request, &failure) catch |err| return refusal(allocator, switch (err) {
            error.SettingsInvalid => failure.message.slice(),
            error.McpCapacityBusy => "Not enough open files available. Wait for running work to finish or raise the Host open-file limit.",
            error.UnknownMcpServer => "No MCP server has that name",
            error.ServerAlreadyExists => "An MCP server already has that name",
            error.SignInUnavailable => "Sign-in requires an HTTP server without a bearer token and a Host sign-in directory",
            error.SavedPresence => "Saved server settings changed. Check the Host settings before retrying.",
            error.RevocationUnconfirmed => "Signed out locally. The sign-in service did not confirm revocation.",
            else => @errorName(err),
        });
        var out: Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const writer = &out.writer;
        try writer.writeAll(prefix);
        var first = true;
        const servers = &self.settings.tools.mcp;
        for (servers.names[0..servers.len], servers.slice()) |*key, *server| {
            if (request.name) |only| if (!std.mem.eql(u8, only, key.slice())) continue;
            if (!first) try writer.writeByte(',');
            first = false;
            try self.writeServer(arena, writer, key.slice(), server);
            if (request.operation == .get) {
                try writer.writeAll(",\"tool_names\":[");
                var names: ServerNames = .{ .server = key.slice(), .enabled = server.enabled.value, .writer = writer };
                if (self.store.lanes().len > 1) {
                    if (names.enabled) for (try self.relist.publishedNames(arena, names.server)) |tool| try names.append(tool);
                } else try self.store.visitSavedHostTools(arena, &names, ServerNames.emit);
                try writer.writeAll("],\"config\":");
                try hs.writeMcp(server, writer);
            }
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
        if (link) |url| try field(writer, "authorization_url", url);
        try writer.writeByte('}');
        return out.toOwnedSlice();
    }

    fn apply(self: *Manager, arena: Allocator, request: Command, failure: *Failure) !?[]const u8 {
        const servers = &self.settings.tools.mcp;
        const name = request.name orelse "";
        const current = servers.get(name);
        if (request.operation == .add) {
            if (current != null) return error.ServerAlreadyExists;
            try hs.reserveMcp(self.settings, self.process.gpa, servers.len + 1);
        } else if (request.name != null and current == null) return error.UnknownMcpServer;
        switch (request.operation) {
            .list, .get => {},
            .reload => {
                const asks = try self.relist.askAll(arena, request.name);
                if (asks.len == 0 and current != null) return error.ServerNotActive;
                self.lifecycle.wakeDispatch();
            },
            .sign_in, .sign_out => {
                const server = current.?;
                if (self.auth.directory.len == 0 or server.stdio != null or server.bearer_token.source != .default) return error.SignInUnavailable;
                const ca_file = if (self.settings.network.ca_file) |*ca| ca.slice() else null;
                if (request.operation == .sign_in) return try self.auth.signIn(arena, name, server, request.scope, ca_file);
                const result = try self.auth.signOut(server, ca_file);
                for (servers.names[0..servers.len], servers.slice()) |*key, *peer| {
                    if (sharesSignIn(peer, server.url.slice())) try self.reconcile(self.settings, key.slice(), true);
                }
                if (result == .unconfirmed) return error.RevocationUnconfirmed;
            },
            .add, .update, .remove, .enable, .disable => try self.edit(arena, request, current, failure),
        }
        return null;
    }

    fn reconcile(self: *Manager, settings: *const hs.Settings, name: []const u8, force: bool) !void {
        try self.relist.reconcile(settings, name, force);
        self.lifecycle.wakeDispatch();
    }

    fn edit(self: *Manager, arena: Allocator, request: Command, current: ?*hs.McpServer, failure: *Failure) !void {
        const name = request.name.?;
        const config = if (request.config) |value| try std.json.Stringify.valueAlloc(arena, value, .{}) else null;
        const toggling = request.operation == .enable or request.operation == .disable;
        const enabled = request.operation == .enable;
        const candidate = try self.process.gpa.create(hs.Settings);
        defer self.process.gpa.destroy(candidate);
        candidate.* = .{};
        defer candidate.deinit();
        candidate.network = self.settings.network;
        candidate.execution.background_after_ms = self.settings.execution.background_after_ms;
        if (config) |bytes| {
            try host.configureMcp(self.process, candidate, name, bytes, if (current) |old| old.enabled.value else null, .live, failure);
        } else if (toggling) {
            if (current.?.enabled.value == enabled) return;
            try hs.copyMcp(candidate, self.settings, self.process.gpa);
            const next = candidate.tools.mcp.get(name).?;
            next.enabled.value = enabled;
            try host.resolveMcp(self.process, name, next, failure);
            try hs.checkMcp(name, next, failure);
        }
        var buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "tools.mcp.{s}.enabled", .{name});
        if (self.saved_directory) |directory| {
            if (toggling) {
                try host.savedEditExpecting(self.process, directory, path, if (enabled) "true" else "false", .present, failure);
            } else try host.replaceMcp(self.process, directory, name, config, if (current == null) .absent else .present, failure);
        }
        self.reconcile(candidate, name, false) catch |err| {
            if (self.saved_directory) |directory| {
                if (toggling) {
                    try host.savedEditExpecting(self.process, directory, path, if (enabled) "false" else "true", .present, failure);
                } else if (current) |old| {
                    var previous: Writer.Allocating = .init(arena);
                    try hs.writeMcp(old, &previous.writer);
                    try host.replaceMcp(self.process, directory, name, previous.written(), if (config == null) .absent else .present, failure);
                } else try host.replaceMcp(self.process, directory, name, null, .present, failure);
            }
            return err;
        };
        const old_url = if (current) |old| old.url else hs.Url{};
        hs.takeMcp(self.settings, name, candidate.tools.mcp.get(name));
        if (old_url.slice().len != 0) {
            for (self.settings.tools.mcp.slice()) |*peer| {
                if (sharesSignIn(peer, old_url.slice())) return;
            }
            self.auth.cancel(old_url.slice());
        }
    }

    fn writeServer(self: *Manager, arena: Allocator, writer: *Writer, name: []const u8, server: *const hs.McpServer) !void {
        const snapshot = self.relist.inspectServer(name);
        const state = if (!server.enabled.value) "disabled" else if (snapshot) |s| @tagName(s.status) else "disconnected";
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(name, .{}, writer);
        try writer.print(",\"enabled\":{},\"tools\":{d},\"left_out\":{d}", .{ server.enabled.value, if (snapshot) |s| s.tools else 0, if (snapshot) |s| s.left_out else 0 });
        try field(writer, "status", state);
        if (snapshot) |s| if (s.failure) |reason| try field(writer, "error", reason);
        if (server.stdio) |stdio| {
            try field(writer, "transport", "stdio");
            try field(writer, "command", stdio.command.slice());
            try field(writer, "auth", "none");
        } else {
            try field(writer, "transport", "http");
            try field(writer, "url", server.url.slice());
            try field(writer, "auth", try self.authState(arena, server));
        }
    }

    fn authState(self: *Manager, arena: Allocator, server: *const hs.McpServer) ![]const u8 {
        if (server.bearer_token.source != .default) return "bearer_token";
        if (self.auth.directory.len == 0) return "none";
        switch (self.auth.status(server.url.slice())) {
            .pending => return "pending",
            .failed => return "failed",
            .idle, .succeeded => {},
        }
        const scratch = try arena.create(auth_file.Scratch);
        defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try auth_file.path(self.auth.directory, server.url.slice(), &path_buf);
        return @tagName(commands.authOf(server, auth_file.read(path, scratch)));
    }
};

const ServerNames = struct {
    server: []const u8,
    enabled: bool,
    writer: *Writer,
    first: bool = true,

    fn emit(self: *ServerNames, event: Store.SavedToolEvent) !void {
        const header = switch (event) {
            .header => |header| header,
            .text, .digest => return,
        };
        if (!self.enabled or !std.mem.eql(u8, self.server, header.server)) return;
        try self.append(header.name);
    }
    fn append(self: *ServerNames, name: []const u8) !void {
        if (!self.first) try self.writer.writeByte(',');
        try std.json.Stringify.value(name, .{}, self.writer);
        self.first = false;
    }
};

const prefix = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"" ++ protocol.mcp_manage.reply_type ++ "\",\"servers\":[";

fn field(writer: *Writer, comptime key: []const u8, value: []const u8) !void {
    try writer.writeAll(",\"" ++ key ++ "\":");
    try std.json.Stringify.value(value, .{}, writer);
}

fn refusal(allocator: Allocator, reason: []const u8) ![]const u8 {
    var out: Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(prefix ++ "]");
    try field(&out.writer, "error", reason);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

test "MCP management emits only enabled server names in catalog order" {
    var bytes: [128]u8 = undefined;
    var writer: Writer = .fixed(&bytes);
    var names: ServerNames = .{ .writer = &writer, .server = "docs", .enabled = true };
    var header: Store.SavedToolHeader = .{ .name = "docs__bash", .remote_name = "bash", .server = "docs", .owner = .mcp, .app = .{}, .description_len = 0, .input_schema_len = 2, .description_unavailable = false, .input_schema_unavailable = false };
    try names.emit(.{ .header = header });
    header.server = "other";
    try names.emit(.{ .header = header });
    header.server = "docs";
    header.name = "lookup";
    try names.emit(.{ .header = header });
    names.enabled = false;
    try names.emit(.{ .header = header });
    try std.testing.expectEqualStrings("\"docs__bash\",\"lookup\"", writer.buffered());
}

test "MCP management rejects malformed edits before touching settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.ServerNameRequired, Command.parse(a, "{\"operation\":\"remove\"}"));
    try std.testing.expectError(error.InvalidServerName, Command.parse(a, "{\"operation\":\"get\",\"name\":\"a.b\"}"));
    try std.testing.expectError(error.ServerConfigRequired, Command.parse(a, "{\"operation\":\"add\",\"name\":\"docs\"}"));
    try std.testing.expectError(error.UnexpectedScope, Command.parse(a, "{\"operation\":\"sign_out\",\"name\":\"docs\",\"scope\":\"a\"}"));
    try std.testing.expectError(error.UnexpectedServerConfig, Command.parse(a, "{\"operation\":\"disable\",\"name\":\"docs\",\"config\":{}}"));
}

fn sharesSignIn(server: *const hs.McpServer, url: []const u8) bool {
    return server.stdio == null and server.bearer_token.source == .default and std.mem.eql(u8, server.url.slice(), url);
}

test "MCP management ties sign-in to the URL across server names, excluding bearer tokens" {
    const endpoint = "https://example.org/mcp";
    var first: hs.McpServer = .{};
    try first.url.text.set(endpoint);
    var second = first;
    second.enabled.value = false;
    try std.testing.expect(sharesSignIn(&first, endpoint));
    try std.testing.expect(sharesSignIn(&second, endpoint));
    try std.testing.expect(!sharesSignIn(&second, "https://other.example.org/mcp"));
    second.bearer_token.source = .{ .env = .{} };
    try std.testing.expect(!sharesSignIn(&second, endpoint));
}
