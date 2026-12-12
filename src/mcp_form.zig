const std = @import("std");
const Editor = @import("DraftEditor.zig");
const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Transport = enum {
    http,
    stdio,

    pub fn label(self: Transport) []const u8 {
        return if (self == .http) "HTTP" else "stdio";
    }
};

pub const Auth = enum {
    none,
    bearer_token,
    signed_in,
    renewing,
    signed_out,
    unreadable,
    pending,
    failed,

    pub fn label(self: Auth) []const u8 {
        return switch (self) {
            .none => "None",
            .bearer_token => "Bearer token",
            .signed_in => "Signed in",
            .renewing => "Renewing",
            .signed_out => "Signed out",
            .unreadable => "Unreadable",
            .pending => "Waiting for sign-in",
            .failed => "Sign-in failed",
        };
    }

    pub fn action(self: Auth) enum { sign_in, sign_out, none } {
        return switch (self) {
            .none, .signed_out, .unreadable, .failed => .sign_in,
            .signed_in, .renewing, .pending => .sign_out,
            .bearer_token => .none,
        };
    }
};
const OAuth = struct { id: []const u8, secret: ?Json = null };
const Stdio = struct {
    command: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    env: ?Json = null,
};
pub const Config = struct {
    url: ?[]const u8 = null,
    bearerToken: ?Json = null,
    oauthClient: ?OAuth = null,
    stdio: ?Stdio = null,
    callTimeoutMs: ?u32 = null,
    backgroundAfterMs: ?u64 = null,
};

const Field = struct {
    label: []const u8,
    hint: []const u8,
};
const name_field: Field = .{ .label = "Name", .hint = "Server name" };
const source_hint = "env:VARIABLE or file:/path";
const http = [_]Field{
    name_field,
    .{ .label = "URL", .hint = "https://host/mcp" },
    .{ .label = "Bearer token", .hint = source_hint },
    .{ .label = "OAuth client ID", .hint = "Optional" },
    .{ .label = "OAuth secret", .hint = source_hint },
};
const stdio = [_]Field{
    name_field,
    .{ .label = "Command", .hint = "Executable path" },
    .{ .label = "Arguments", .hint = "[\"--flag\"]" },
    .{ .label = "Directory", .hint = "Host directory" },
    .{ .label = "Environment", .hint = "{\"KEY\":{\"env\":\"KEY\"}}" },
};

pub const Draft = struct {
    transport: Transport,
    replacing: bool,
    timeout: ?u32,
    background_after: ?u64,
    storage: [http.len][8192]u8 = undefined,
    editors: [http.len]Editor = undefined,

    pub fn fields(self: *const Draft) []const Field {
        return if (self.transport == .stdio) &stdio else &http;
    }

    pub fn create(gpa: Allocator, transport: Transport, name: []const u8, existing: ?Config) !*Draft {
        const self = try gpa.create(Draft);
        errdefer self.destroy(gpa);
        self.* = .{
            .transport = transport,
            .replacing = existing != null,
            .timeout = if (existing) |saved| saved.callTimeoutMs else null,
            .background_after = if (existing) |saved| saved.backgroundAfterMs else null,
        };
        for (&self.editors, &self.storage) |*editor, *bytes| editor.* = .initLocked(bytes, .line_refusals_release);
        try self.fill(0, name);
        const config = existing orelse return self;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (config.stdio) |local| {
            try self.fill(1, local.command);
            try self.fill(2, try std.json.Stringify.valueAlloc(a, local.args, .{}));
            try self.fill(3, local.cwd orelse "");
            if (local.env) |env| try self.fill(4, try std.json.Stringify.valueAlloc(a, env, .{}));
        } else {
            try self.fill(1, config.url orelse "");
            try self.fill(2, try sourceText(a, config.bearerToken));
            if (config.oauthClient) |oauth| {
                try self.fill(3, oauth.id);
                try self.fill(4, try sourceText(a, oauth.secret));
            }
        }
        return self;
    }

    pub fn destroy(self: *Draft, gpa: Allocator) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        gpa.destroy(self);
    }

    fn fill(self: *Draft, at: usize, text: []const u8) !void {
        if (self.editors[at].set(text, text.len) != null) return error.FieldTooLong;
    }

    pub fn command(self: *const Draft, gpa: Allocator) ![]const u8 {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const name = self.editors[0].text();
        const endpoint = self.editors[1].text();
        const second = self.editors[2].text();
        const third = self.editors[3].text();
        const last = self.editors[4].text();
        if (name.len == 0) return error.NameRequired;
        if (endpoint.len == 0) return error.EndpointRequired;
        var config: Config = .{ .callTimeoutMs = self.timeout, .backgroundAfterMs = self.background_after };
        switch (self.transport) {
            .http => {
                if (second.len != 0 and third.len != 0) return error.MultipleCredentials;
                if (last.len != 0 and third.len == 0) return error.ClientIdRequired;
                config.url = endpoint;
                config.bearerToken = try source(a, second);
                if (third.len != 0) config.oauthClient = .{ .id = third, .secret = try source(a, last) };
            },
            .stdio => {
                const args = std.json.parseFromSliceLeaky([]const []const u8, a, if (second.len == 0) "[]" else second, .{}) catch return error.InvalidArguments;
                const env = std.json.parseFromSliceLeaky(Json, a, if (last.len == 0) "{}" else last, .{}) catch return error.InvalidEnvironment;
                if (env != .object) return error.InvalidEnvironment;
                for (env.object.values()) |value| if (reference(value) == null) return error.InvalidEnvironment;
                config.stdio = .{ .command = endpoint, .args = args, .cwd = if (third.len == 0) null else third, .env = env };
            },
        }
        return std.json.Stringify.valueAlloc(gpa, .{ .operation = if (self.replacing) "update" else "add", .name = name, .config = config }, .{ .emit_null_optional_fields = false });
    }
};

fn reference(value: Json) ?[]const u8 {
    if (value != .object or value.object.count() != 1) return null;
    const key = value.object.keys()[0];
    if (!std.mem.eql(u8, key, "env") and !std.mem.eql(u8, key, "file")) return null;
    if (value.object.values()[0] != .string) return null;
    return key;
}

fn sourceText(a: Allocator, credential: ?Json) ![]const u8 {
    const value = credential orelse return "";
    const key = reference(value) orelse return "<replace credential>";
    return std.fmt.allocPrint(a, "{s}:{s}", .{ key, value.object.values()[0].string });
}

fn source(a: Allocator, text: []const u8) !?Json {
    if (text.len == 0) return null;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidSource;
    var value: Json = .{ .object = .empty };
    try value.object.put(a, text[0..colon], .{ .string = text[colon + 1 ..] });
    if (reference(value) == null or colon + 1 == text.len) return error.InvalidSource;
    return value;
}

pub fn issue(err: anyerror) []const u8 {
    return switch (err) {
        error.NameRequired => "Enter a server name.",
        error.EndpointRequired => "Enter the URL or executable.",
        error.MultipleCredentials => "Choose a bearer token or OAuth.",
        error.ClientIdRequired => "Enter the OAuth client ID.",
        error.InvalidSource => "Use env:VARIABLE or file:/path for credentials.",
        error.InvalidArguments => "Arguments must be a JSON array of strings.",
        error.InvalidEnvironment => "Use JSON references like {\"KEY\":{\"env\":\"KEY\"}}.",
        else => "Could not prepare this server. Try again.",
    };
}
