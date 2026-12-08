//! `rui host sign-in --server NAME` and `rui host sign-out --server NAME`: the
//! person's own sign-in to one saved HTTP MCP server. The sign-in lives in a
//! private file beside the Host, keyed by the server's URL, where a running
//! Host reads it on its next request to that server.
const std = @import("std");
const http = @import("http");
const os = @import("os");
const hs = @import("host_settings.zig");
const host_start = @import("host_start.zig");
const start_report = @import("start_report.zig");
const credential_location = @import("credential_location.zig");
const stderr = @import("stderr.zig");
const auth_file = @import("mcp/auth_file.zig");
const flow = @import("mcp/sign_in_flow.zig");
const loopback = @import("oauth/loopback.zig");
const grant = @import("oauth/grant.zig");
const secret_value = @import("secret_value.zig");

pub const wait_minutes = 30;

pub const Command = enum {
    sign_in,
    sign_out,

    fn words(self: Command) []const u8 {
        return switch (self) {
            .sign_in => "rui host sign-in",
            .sign_out => "rui host sign-out",
        };
    }
};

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

pub fn signIn(init: std.process.Init, store: []const u8, name: []const u8, paste: loopback.Paste, cancelled: *const fn () bool) !void {
    var target: Target = .{};
    defer std.crypto.secureZero(u8, std.mem.asBytes(&target));
    try find(init, .sign_in, store, name, &target);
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

pub fn signOut(init: std.process.Init, store: []const u8, name: []const u8) !void {
    var target: Target = .{};
    try find(init, .sign_out, store, name, &target);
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
fn find(init: std.process.Init, command: Command, store: []const u8, name: []const u8, target: *Target) !void {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer std.crypto.secureZero(u8, std.mem.asBytes(settings));
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    host_start.readSaved(init, store, settings, &failure) catch |err| {
        if (err != error.SettingsInvalid) return err;
        return refuse(command, "the saved Host settings are invalid; run rui host settings --check to see why. Nothing was changed.", .{});
    };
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
    if (command == .sign_in) {
        const id = server.client_id.slice();
        @memcpy(target.client_id[0..id.len], id);
        target.client_id_len = id.len;
        host_start.resolveMcpClientSecret(init, name, server, &failure) catch |err| {
            if (err != error.SettingsInvalid) return err;
            return refuse(command, "{s}", .{failure.message.slice()});
        };
        if (server.client_secret.source != .default) {
            const secret = server.client_secret.value();
            @memcpy(target.client_secret[0..secret.len], secret);
            target.client_secret_len = secret.len;
        }
    }
    if (settings.network.ca_file) |*ca_file| {
        const bytes = ca_file.slice();
        @memcpy(target.ca_file[0..bytes.len], bytes);
        target.ca_file_len = bytes.len;
    }

    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = credential_location.mcpDirectory(init.environ_map, &directory_buffer) catch |err| switch (err) {
        error.HomeRequired => return refuse(command, "HOME is not set, and sign-ins are kept in HOME/.config/rui/mcp unless " ++ credential_location.mcp_variable ++ " names a directory. Nothing was changed.", .{}),
        else => return refuse(command, "{s} must name an absolute directory. Nothing was changed.", .{credential_location.mcp_variable}),
    };
    var private = try std.Io.Dir.cwd().createDirPathOpen(init.io, directory, .{ .permissions = .fromMode(0o700) });
    private.close(init.io);
    target.path_len = (try auth_file.path(directory, url, &target.path)).len;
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
    const again = " Nothing was saved; run rui host sign-in again.";
    return switch (err) {
        error.LoginInterrupted => "Sign-in cancelled. Nothing was saved.",
        error.NoMetadata => std.fmt.bufPrint(buffer, "MCP server {s} does not say where to sign in (it publishes no OAuth metadata). Nothing was saved.", .{name}),
        error.ResourceMismatch, error.InvalidMetadata, error.InvalidUrl => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in metadata names another server or cannot be read. Nothing was saved.", .{name}),
        error.NoRegistration => std.fmt.bufPrint(buffer, "MCP server {s}'s sign-in server lets no app register itself: register one in that service, then set tools.mcp.{s}.clientId (and clientSecret if it gave one). Nothing was saved.", .{ name, name }),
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
        error.NotStored => "could not change the sign-in file, so its tokens are still there; run rui host sign-out again.",
    };
}

test "each sign-in failure names its cause in the words the person reads" {
    var buffer: [512]u8 = undefined;
    for ([_]struct { flow.RunError, []const u8 }{
        .{ error.NoMetadata, "MCP server docs does not say where to sign in (it publishes no OAuth metadata). Nothing was saved." },
        .{ error.TimedOut, "no sign-in answer arrived in 30 minutes. Nothing was saved; run rui host sign-in again." },
        .{ error.InvalidGrant, "MCP server docs's sign-in server refused the sign-in code. Nothing was saved; run rui host sign-in again." },
        .{ error.Unanswered, "could not reach MCP server docs's sign-in server. Nothing was saved; run rui host sign-in again." },
        .{ error.Declined, "the sign-in was declined. Nothing was saved." },
        .{ error.InvalidAnswer, "MCP server docs's sign-in server answered with tokens Rui cannot keep. Nothing was saved; run rui host sign-in again." },
    }) |case| try std.testing.expectEqualStrings(case[1], failureText(&buffer, "docs", case[0]));
    for ([_]struct { flow.SignedOut, []const u8 }{
        .{ .absent, "Rui: no sign-in to MCP server docs is kept here. Nothing was changed.\n" },
        .{ .revoked, "Rui: Signed out of MCP server docs; its sign-in server revoked the token.\n" },
    }) |case| try std.testing.expectEqualStrings(case[1], try signedOutText(&buffer, "docs", case[0]));
}
