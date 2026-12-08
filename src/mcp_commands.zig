//! The `rui mcp` commands that read saved settings directly: `list`, and
//! `sign-in NAME` and `sign-out NAME`, the person's own sign-in to one saved
//! HTTP MCP server. A sign-in lives in a private file beside the Host, keyed by
//! the server's URL, where a running Host reads it on its next request to that
//! server.
const std = @import("std");
const http = @import("http");
const os = @import("os");
const hs = @import("host_settings.zig");
const host_start = @import("host_start.zig");
const start_report = @import("start_report.zig");
const stderr = @import("stderr.zig");
const auth_file = @import("mcp/auth_file.zig");
const auth_record = @import("mcp/auth_record.zig");
const protocol = @import("protocol.zig");
const flow = @import("mcp/sign_in_flow.zig");
const loopback = @import("oauth/loopback.zig");
const grant = @import("oauth/grant.zig");
const secret_value = @import("secret_value.zig");

pub const wait_minutes = 30;

pub const Command = enum {
    list,
    add,
    remove,
    sign_in,
    sign_out,

    fn words(self: Command) []const u8 {
        return switch (self) {
            .list => "rui mcp list",
            .add => "rui mcp add",
            .remove => "rui mcp remove",
            .sign_in => "rui mcp sign-in",
            .sign_out => "rui mcp sign-out",
        };
    }
};

/// How one saved HTTP server authenticates, as `rui mcp list` shows it.
pub const Auth = enum { none, bearer_token, signed_in, renewing, signed_out, unreadable };

/// A server with a token source never signs in; otherwise its sign-in record decides.
pub fn authOf(server: *const hs.McpServer, record: anyerror!?*const auth_record.Record) Auth {
    if (server.bearer_token.source != .default) return .bearer_token;
    const kept = (record catch return .unreadable) orelse return .none;
    return switch (kept.state) {
        .ready => .signed_in,
        .refresh_pending => .renewing,
        .signed_out => .signed_out,
    };
}

/// Writes every saved MCP server of `store`, how it is reached and how it signs in, as one JSON line.
pub fn list(init: std.process.Init, store: []const u8, directory: []const u8, writer: *std.Io.Writer) !void {
    const settings = try readSettings(init, .list, store);
    defer init.gpa.destroy(settings);
    defer std.crypto.secureZero(u8, std.mem.asBytes(settings));
    defer settings.deinit();
    const scratch = try init.gpa.create(auth_file.Scratch);
    defer init.gpa.destroy(scratch);
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    try writer.print("{{\"version\":\"{s}\",\"type\":\"mcp_list\",\"servers\":[", .{protocol.wire_version});
    const servers = &settings.tools.mcp;
    for (servers.names[0..servers.len], servers.values[0..servers.len], 0..) |*name, *server, index| {
        if (index != 0) try writer.writeAll(",");
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(name.slice(), .{}, writer);
        if (server.stdio) |stdio| {
            try writer.writeAll(",\"command\":");
            try std.json.Stringify.value(stdio.command.slice(), .{}, writer);
        } else {
            try writer.writeAll(",\"url\":");
            try std.json.Stringify.value(server.url.slice(), .{}, writer);
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const record: anyerror!?*const auth_record.Record = if (server.bearer_token.source != .default) null else auth_file.read(try auth_file.path(directory, server.url.slice(), &path_buffer), scratch);
            const auth = authOf(server, record);
            try writer.print(",\"auth\":\"{s}\"", .{@tagName(auth)});
            if (auth == .signed_in or auth == .renewing) {
                const kept = (record catch unreachable).?;
                if (kept.expires_at != 0) try writer.print(",\"expires_at\":{d}", .{kept.expires_at});
            }
            if (server.oauth_client != null) try writer.writeAll(",\"oauth_client\":true");
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("]}\n");
}

/// Where one server's sign-in is kept, and how to reach its sign-in server.
const Target = struct {
    url: [hs.Url.max_bytes]u8 = undefined,
    url_len: usize = 0,
    path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    ca_file: [hs.max_ca_file_bytes]u8 = undefined,
    ca_file_len: ?usize = null,
    client_id: [hs.max_mcp_client_id_bytes]u8 = undefined,
    client_id_len: usize = 0,
    client_secret: [secret_value.max_key_bytes]u8 = undefined,
    client_secret_len: ?usize = null,

    /// The client the person registered and configured, if any.
    fn client(self: *const Target) ?grant.Client {
        if (self.client_id_len == 0) return null;
        return .{ .id = self.client_id[0..self.client_id_len], .secret = if (self.client_secret_len) |len| self.client_secret[0..len] else null };
    }

    fn net(self: *const Target) flow.Net {
        return .{
            .trust = if (self.ca_file_len) |len| .{ .ca_file = self.ca_file[0..len] } else .system,
            .proxy = http.proxyFromEnvironment(),
        };
    }

    fn recordPath(self: *const Target) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub fn signIn(init: std.process.Init, store: []const u8, name: []const u8, directory: []const u8, paste: loopback.Paste, cancelled: *const fn () bool) !void {
    var target: Target = .{};
    defer std.crypto.secureZero(u8, std.mem.asBytes(&target));
    try find(init, .sign_in, store, name, directory, &target);
    const rooms = try init.gpa.create(flow.Rooms);
    defer init.gpa.destroy(rooms);
    std.debug.print("Sign in to MCP server {s}.\n", .{name});
    flow.run(init.io, target.url[0..target.url_len], target.client(), target.recordPath(), target.net(), .{
        .paste = paste,
        .cancelled = cancelled,
        .wait_ns = wait_minutes * std.time.ns_per_min,
        .opener = os.linkOpener(init.environ_map),
    }, rooms, display) catch |err| {
        if (err == error.LoginInterrupted) return err;
        var buffer: [512]u8 = undefined;
        return failed(.sign_in, failureText(&buffer, name, err));
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, "Rui: Signed in. A running Host uses this sign-in from its next request to the server.\n");
}

pub fn signOut(init: std.process.Init, store: []const u8, name: []const u8, directory: []const u8) !void {
    var target: Target = .{};
    try find(init, .sign_out, store, name, directory, &target);
    const room = try init.gpa.create(flow.Room);
    defer init.gpa.destroy(room);
    const ended = flow.signOut(init.io, target.recordPath(), target.net(), room) catch |err| return failed(.sign_out, signOutFailure(err));
    var buffer: [512]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try signedOutText(&buffer, name, ended));
}

fn signedOutText(buffer: []u8, name: []const u8, ended: flow.SignedOut) ![]const u8 {
    return switch (ended) {
        .absent => std.fmt.bufPrint(buffer, "Rui: no sign-in to MCP server {s} is kept here. Nothing was changed.\n", .{name}),
        .revoked => std.fmt.bufPrint(buffer, "Rui: Signed out of MCP server {s}; its sign-in server revoked the token.\n", .{name}),
        .unconfirmed => std.fmt.bufPrint(buffer, "Rui: Signed out of MCP server {s}. Its sign-in server did not confirm revoking the token, which may work there until it expires; disconnect Rui in that service's settings to end it now.\n", .{name}),
    };
}

fn display(shown: flow.Shown) !void {
    switch (shown) {
        .link => |link| std.debug.print(
            \\Open this link in your browser:
            \\
            \\{s}
            \\
            \\If the browser ends on a page that cannot load, copy its address and paste it here, then press Enter.
            \\Waiting for the browser (Ctrl+C cancels)...
            \\
        , .{link}),
        .stray_paste => |port| std.debug.print("rui: that is not the address the browser ended on. Paste the whole address, which starts with http://127.0.0.1:{d}/auth/callback\n", .{port}),
    }
}

/// Finds the saved HTTP server `name` and where its sign-in is kept.
fn find(init: std.process.Init, command: Command, store: []const u8, name: []const u8, directory: []const u8, target: *Target) !void {
    const settings = try readSettings(init, command, store);
    defer init.gpa.destroy(settings);
    defer std.crypto.secureZero(u8, std.mem.asBytes(settings));
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    const servers = &settings.tools.mcp;
    const server = for (servers.names[0..servers.len], servers.values[0..servers.len]) |*saved_name, *server| {
        if (std.mem.eql(u8, saved_name.slice(), name)) break server;
    } else return refuse(command, "no MCP server named {s} is saved in this Store's Host settings (tools.mcp). Nothing was changed.", .{name});
    if (server.stdio != null or server.url.slice().len == 0)
        return refuse(command, "MCP server {s} is a local process; only an HTTP server has a sign-in. Nothing was changed.", .{name});
    if (server.bearer_token.source != .default)
        return refuse(command, "MCP server {s} has a bearerToken setting, which it uses instead of a sign-in; run rui host unset tools.mcp.{s}.bearerToken first. Nothing was changed.", .{ name, name });
    const url = server.url.slice();
    @memcpy(target.url[0..url.len], url);
    target.url_len = url.len;
    if (command == .sign_in) if (server.oauth_client) |client| {
        const id = client.id.slice();
        @memcpy(target.client_id[0..id.len], id);
        target.client_id_len = id.len;
        host_start.resolveMcpClientSecret(init, name, server, &failure) catch |err| {
            if (err != error.SettingsInvalid) return err;
            return refuse(command, "{s}", .{failure.message.slice()});
        };
        if (client.secret.source != .default) {
            const secret = client.secret.value();
            @memcpy(target.client_secret[0..secret.len], secret);
            target.client_secret_len = secret.len;
        }
    };
    if (settings.network.ca_file) |*ca_file| {
        const bytes = ca_file.slice();
        @memcpy(target.ca_file[0..bytes.len], bytes);
        target.ca_file_len = bytes.len;
    }

    var private = try std.Io.Dir.cwd().createDirPathOpen(init.io, directory, .{ .permissions = .fromMode(0o700) });
    private.close(init.io);
    target.path_len = (try auth_file.path(directory, url, &target.path)).len;
}

/// The saved value of a new server reached at `target`: an http(s) URL, or else a local command run with `args`.
pub fn serverValue(writer: *std.Io.Writer, target: []const u8, args: []const []const u8) !void {
    if (std.mem.startsWith(u8, target, "https://") or std.mem.startsWith(u8, target, "http://")) {
        if (args.len != 0) return error.ArgumentsNeedCommand;
        try writer.writeAll("{\"url\":");
        try std.json.Stringify.value(target, .{}, writer);
        return writer.writeAll("}");
    }
    try writer.writeAll("{\"stdio\":{\"command\":");
    try std.json.Stringify.value(target, .{}, writer);
    try writer.writeAll(",\"args\":");
    try std.json.Stringify.value(args, .{}, writer);
    try writer.writeAll("}}");
}

/// `rui mcp add` and `rui mcp remove`: one saved server's whole setting, refused
/// when adding a name already saved or removing one that is not.
pub fn edit(init: std.process.Init, command: Command, store: []const u8, name: []const u8, target: ?[]const u8, args: []const []const u8, failure: *start_report.Failure) !void {
    const saved = saved: {
        const settings = try readSettings(init, command, store);
        defer init.gpa.destroy(settings);
        defer std.crypto.secureZero(u8, std.mem.asBytes(settings));
        defer settings.deinit();
        const servers = &settings.tools.mcp;
        for (servers.names[0..servers.len]) |*saved_name| {
            if (std.mem.eql(u8, saved_name.slice(), name)) break :saved true;
        }
        break :saved false;
    };
    if (command == .add and saved) return refuse(command, "MCP server {s} is already saved; run rui mcp remove {s} first to replace it. Nothing was changed.", .{ name, name });
    if (command == .remove and !saved) return refuse(command, "no MCP server named {s} is saved in this Store's Host settings. Nothing was changed.", .{name});
    var path_buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}", .{name}) catch return refuse(command, "{s} is too long for an MCP server name. Nothing was changed.", .{name});
    var value: std.Io.Writer.Allocating = .init(init.gpa);
    defer value.deinit();
    if (target) |given| serverValue(&value.writer, given, args) catch |err| switch (err) {
        error.ArgumentsNeedCommand => return refuse(command, "--arg passes arguments to a local command; a URL takes none. Nothing was changed.", .{}),
        else => return err,
    };
    try host_start.savedEdit(init, store, path, if (target != null) value.written() else null, failure);
}

/// The saved Host settings of `store`; the caller deinits, wipes and frees them.
fn readSettings(init: std.process.Init, command: Command, store: []const u8) !*hs.Settings {
    const settings = try init.gpa.create(hs.Settings);
    errdefer init.gpa.destroy(settings);
    settings.* = .{};
    var failure: start_report.Failure = undefined;
    host_start.readSaved(init, store, settings, &failure) catch |err| {
        settings.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(settings));
        if (err != error.SettingsInvalid) return err;
        return refuse(command, "the saved Host settings are invalid; run rui host settings --check to see why. Nothing was changed.", .{});
    };
    return settings;
}

fn refuse(command: Command, comptime format: []const u8, args: anytype) error{Reported} {
    stderr.diagnostic("{s}: " ++ format ++ "\n", .{command.words()} ++ args);
    return error.Reported;
}

fn failed(command: Command, message: []const u8) error{Reported} {
    stderr.diagnostic("{s}: {s}\n", .{ command.words(), message });
    return error.Reported;
}

/// What the person reads when a sign-in fails; every way it can fail has its words.
fn failureText(buffer: []u8, name: []const u8, err: flow.RunError) []const u8 {
    const again = " Nothing was saved; run rui mcp sign-in again.";
    return switch (err) {
        error.LoginInterrupted => "Sign-in cancelled. Nothing was saved.",
        error.NoMetadata => std.fmt.bufPrint(buffer, "MCP server {s} does not say where to sign in (it publishes no OAuth metadata). Nothing was saved.", .{name}),
        error.ResourceMismatch, error.InvalidMetadata, error.InvalidUrl => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in metadata names another server or cannot be read. Nothing was saved.", .{name}),
        error.NoRegistration => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server lets no app register itself: register one in that service, then set tools.mcp.{s}.oauthClient.id (and oauthClient.secret if it gave one). Nothing was saved.", .{ name, name }),
        error.RegistrationRefused => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server refused to register Rui." ++ again, .{name}),
        error.ClientAuthUnsupported => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server takes the client secret in no way Rui sends it (client_secret_basic or client_secret_post). Nothing was saved.", .{name}),
        error.Declined => std.fmt.bufPrint(buffer, "the sign-in was declined. Nothing was saved.", .{}),
        error.TimedOut => std.fmt.bufPrint(buffer, "no sign-in answer arrived in {d} minutes." ++ again, .{wait_minutes}),
        error.NoAnswerSource => std.fmt.bufPrint(buffer, "input ended and Rui could not listen for the browser, so no sign-in answer can arrive. Nothing was saved.", .{}),
        error.WaitFailed => std.fmt.bufPrint(buffer, "Rui could not wait for the browser's answer." ++ again, .{}),
        error.NotCallbackAddress, error.StateMismatch, error.InvalidCallback, error.MissingCode, error.IssuerMismatch, error.IssuerMissing => std.fmt.bufPrint(buffer, "the browser's answer was not a whole sign-in from MCP server {s}'s sign-in server." ++ again, .{name}),
        error.Unreachable, error.Unanswered, error.Unavailable => std.fmt.bufPrint(buffer, "could not reach MCP server {s}'s sign-in server." ++ again, .{name}),
        error.InvalidGrant, error.InvalidClient, error.Refused => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server refused the sign-in code." ++ again, .{name}),
        error.InvalidAnswer => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server answered with tokens Rui cannot keep." ++ again, .{name}),
        error.TooLong, error.LinkTooLong, error.OutOfMemory => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in addresses or answers are longer than Rui holds. Nothing was saved.", .{name}),
        error.NotStored => std.fmt.bufPrint(buffer, "could not save the sign-in in its private directory." ++ again, .{}),
    } catch "the sign-in failed. Nothing was saved.";
}

fn signOutFailure(err: flow.SignOutError) []const u8 {
    return switch (err) {
        error.Unreadable => "could not read the sign-in file. Nothing was changed.",
        error.NotStored => "could not change the sign-in file, so its tokens are still there; run rui mcp sign-out again.",
    };
}

test "each sign-in failure names its cause in the words the person reads" {
    var buffer: [512]u8 = undefined;
    for ([_]struct { flow.RunError, []const u8 }{
        .{ error.NoMetadata, "MCP server docs does not say where to sign in (it publishes no OAuth metadata). Nothing was saved." },
        .{ error.TimedOut, "no sign-in answer arrived in 30 minutes. Nothing was saved; run rui mcp sign-in again." },
        .{ error.InvalidGrant, "MCP server docs's sign-in server refused the sign-in code. Nothing was saved; run rui mcp sign-in again." },
        .{ error.Unanswered, "could not reach MCP server docs's sign-in server. Nothing was saved; run rui mcp sign-in again." },
        .{ error.Declined, "the sign-in was declined. Nothing was saved." },
        .{ error.InvalidAnswer, "MCP server docs's sign-in server answered with tokens Rui cannot keep. Nothing was saved; run rui mcp sign-in again." },
    }) |case| try std.testing.expectEqualStrings(case[1], failureText(&buffer, "docs", case[0]));
    for ([_]struct { flow.SignedOut, []const u8 }{
        .{ .absent, "Rui: no sign-in to MCP server docs is kept here. Nothing was changed.\n" },
        .{ .revoked, "Rui: Signed out of MCP server docs; its sign-in server revoked the token.\n" },
    }) |case| try std.testing.expectEqualStrings(case[1], try signedOutText(&buffer, "docs", case[0]));
}

test "rui mcp list says how each HTTP server authenticates, from its token setting and its sign-in record" {
    var http_server: hs.McpServer = .{};
    var record: auth_record.Record = .{ .generation = 1 };
    try std.testing.expectEqual(Auth.none, authOf(&http_server, null));
    try std.testing.expectEqual(Auth.unreadable, authOf(&http_server, error.InvalidRecord));
    for ([_]struct { auth_record.State, Auth }{ .{ .ready, .signed_in }, .{ .refresh_pending, .renewing }, .{ .signed_out, .signed_out } }) |case| {
        record.state = case[0];
        try std.testing.expectEqual(case[1], authOf(&http_server, &record));
    }
    // A token source wins over any sign-in record kept for the same URL.
    http_server.bearer_token.source = .literal;
    try std.testing.expectEqual(Auth.bearer_token, authOf(&http_server, &record));
    try std.testing.expectEqual(Auth.bearer_token, authOf(&http_server, null));
}

test "rui mcp add saves a URL as an HTTP server and anything else as a local command with its arguments" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serverValue(&writer, "https://mcp.example.test/mcp", &.{});
    try std.testing.expectEqualStrings("{\"url\":\"https://mcp.example.test/mcp\"}", writer.buffered());
    writer = .fixed(&buffer);
    try serverValue(&writer, "mcp-agent", &.{ "--flag", "a \"quoted\" arg" });
    try std.testing.expectEqualStrings("{\"stdio\":{\"command\":\"mcp-agent\",\"args\":[\"--flag\",\"a \\\"quoted\\\" arg\"]}}", writer.buffered());
    writer = .fixed(&buffer);
    try std.testing.expectError(error.ArgumentsNeedCommand, serverValue(&writer, "http://127.0.0.1:8765/mcp", &.{"x"}));
}
