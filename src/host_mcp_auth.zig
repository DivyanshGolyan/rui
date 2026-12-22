const std = @import("std");
const http = @import("http");
const hs = @import("host_settings.zig");
const host_start = @import("host_start.zig");
const start_report = @import("start_report.zig");
const secret_value = @import("secret_value.zig");
const grant = @import("oauth/grant.zig");
const auth_file = @import("mcp/auth_file.zig");
const flow = @import("mcp/sign_in_flow.zig");

pub const Target = struct {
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

    pub fn endpoint(self: *const Target) []const u8 {
        return self.url[0..self.url_len];
    }

    pub fn client(self: *const Target) ?grant.Client {
        if (self.client_id_len == 0) return null;
        return .{ .id = self.client_id[0..self.client_id_len], .secret = if (self.client_secret_len) |len| self.client_secret[0..len] else null };
    }

    pub fn net(self: *const Target) flow.Net {
        return .{
            .trust = if (self.ca_file_len) |len| .{ .ca_file = self.ca_file[0..len] } else .system,
            .proxy = http.proxyFromEnvironment(),
        };
    }

    pub fn recordPath(self: *const Target) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn stepUp(self: *const Target, requested: []const u8) ?flow.StepUp {
        if (requested.len == 0) return null;
        return .{ .path = self.recordPath(), .requested = requested };
    }

    pub fn load(target: *Target, init: std.process.Init, name: []const u8, server: *hs.McpServer, sign_in: bool, ca_file: ?[]const u8, directory: []const u8, failure: *start_report.Failure) !void {
        if (server.stdio != null or server.url.slice().len == 0)
            return error.NotHttp;
        if (server.bearer_token.source != .default)
            return error.BearerTokenConfigured;
        const url = server.url.slice();
        @memcpy(target.url[0..url.len], url);
        target.url_len = url.len;
        if (sign_in) if (server.oauth_client) |oauth| {
            const id = oauth.id.slice();
            @memcpy(target.client_id[0..id.len], id);
            target.client_id_len = id.len;
            try host_start.resolveMcpClientSecret(init, name, server, failure);
            if (oauth.secret.source != .default) {
                const secret = oauth.secret.value();
                @memcpy(target.client_secret[0..secret.len], secret);
                target.client_secret_len = secret.len;
            }
        };
        if (ca_file) |bytes| {
            if (bytes.len > target.ca_file.len) return error.PathTooLong;
            @memcpy(target.ca_file[0..bytes.len], bytes);
            target.ca_file_len = bytes.len;
        }

        var private = try std.Io.Dir.cwd().createDirPathOpen(init.io, directory, .{ .permissions = .fromMode(0o700) });
        private.close(init.io);
        target.path_len = (try auth_file.path(directory, url, &target.path)).len;
    }
};
