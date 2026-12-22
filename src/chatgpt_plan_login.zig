const std = @import("std");
const loopback = @import("oauth/loopback.zig");
const wire = @import("chatgpt_plan_wire.zig");
const policy = @import("codex_credential_policy.zig");
const credentials = @import("codex_credentials.zig");
const private_file = @import("private_file.zig");
const codex_auth = @import("codex_auth.zig");
const os = @import("os");
const pages = @import("os/pages.zig");
const Provider = @import("provider_name.zig").Provider;
const ConnectionName = @import("connection.zig").Name;
const provider_route = @import("provider_route.zig");

pub const preferred_port: u16 = 1455;
pub const wait_minutes = 30;
pub const max_link_bytes = 8 * 1024;
const wait_ns: i96 = wait_minutes * std.time.ns_per_min;
const revoke_attempts = 3;

pub const Issuer = union(enum) {
    openai,
    fixture: []const u8,

    fn fixtureUrl(base: []const u8, comptime path: []const u8, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}" ++ path, .{base});
    }
};

pub const Options = struct {
    credential_path: []const u8,
    host_id_path: []const u8,
    issuer: Issuer = .openai,
    opener: ?os.LinkOpener = null,
};

pub const Shown = union(enum) {
    link: []const u8,
    stray_paste: u16,
    failed: Failure,
};

pub const Failure = union(enum) {
    invalid_host_id: []const u8,
    refused: []const u8,
    timed_out,
    no_answer_source,
    callback: CallbackFailure,
    unreachable_service: []const u8,
    exchange: ExchangeFailure,
};

pub const CallbackFailure = enum { state_mismatch, client_id_mismatch, missing_client_id, damaged };
pub const ExchangeFailure = enum { plan_scope_missing, code_refused, not_for_this_sign_in, unreadable };

pub const Paste = loopback.Paste;

const Room = struct {
    saved: credentials.Scratch = undefined,
    attempt: wire.Attempt = undefined,
    callback: wire.Callback = undefined,
    link: [max_link_bytes]u8 = undefined,
    shown: [max_link_bytes]u8 = undefined,
    url: [1024]u8 = undefined,
    form: [32 * 1024]u8 = undefined,
    response: codex_auth.Response = undefined,
    scratch: wire.Scratch = undefined,
    loop: loopback.Room = .{},
};

pub fn login(io: std.Io, options: Options, display: anytype, paste: Paste, cancelled: *const fn () bool, record: *policy.Record, context: anytype, publish: anytype) !void {
    var host_id: [wire.host_id_len]u8 = undefined;
    hostId(io, options.host_id_path, &host_id) catch |err| {
        if (err == error.InvalidHostId) return fail(display, .{ .invalid_host_id = options.host_id_path });
        return err;
    };
    const mapped = try pages.Mapped(Room).map();
    defer mapped.unmap();
    const room = mapped.value;
    defer std.crypto.secureZero(u8, std.mem.asBytes(room));
    room.loop.open();
    defer room.loop.close(io);

    const saved = &room.saved.current;
    const returning = try credentials.readSnapshotInto(options.credential_path, saved, &room.saved) and saved.client_id.len != 0;

    var listener = loopback.listen(io, &.{ preferred_port, 0 });
    defer if (listener) |*server| server.deinit(io);
    const port = if (listener) |server| server.socket.address.getPort() else preferred_port;

    var random: [wire.random_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    try std.Io.randomSecure(io, &random);
    const issued = try wire.authorize(&random, port, &host_id, if (returning) saved else null, &room.attempt, &room.link);
    const link = switch (options.issuer) {
        .openai => issued,
        .fixture => |base| try std.fmt.bufPrint(&room.shown, "{s}/oauth/authorize{s}", .{ base, issued[wire.authorize_url.len..] }),
    };
    try display(Shown{ .link = link });
    if (options.opener) |opener| opener.open(io, link) catch {};

    const judge: Judge(display) = .{ .room = room };
    const browser: ?*loopback.Connection = switch (try loopback.wait(io, &room.loop, if (listener) |*server| server else null, paste, cancelled, wait_ns, judge)) {
        .browser => |connection| connection,
        .pasted => null,
        .timed_out => return fail(display, .timed_out),
        .no_answer_source => return fail(display, .no_answer_source),
    };
    errdefer if (browser) |connection| connection.answer(io, loopback.page_failed);
    const grant = switch (room.callback) {
        .granted => |*grant| grant,
        .refused => |*code| return fail(display, .{ .refused = code.slice() }),
    };
    if (options.issuer == .fixture and !std.mem.eql(u8, grant.client_id.slice(), policy.fixture_client_id))
        return error.FixtureRequiresSyntheticCredential;

    var request = try wire.exchangeRequest(&room.attempt, grant, &room.form);
    switch (options.issuer) {
        .openai => {},
        .fixture => |base| request.url = try Issuer.fixtureUrl(base, "/oauth/token", &room.url),
    }
    const status = codex_auth.post(io, request, &room.response, cancelled) catch |err| {
        if (err == error.LoginInterrupted) return err;
        return fail(display, .{ .unreachable_service = @errorName(err) });
    };
    wire.loginRecord(&room.attempt, grant, status, room.response.bytes[0..room.response.len], codex_auth.nowSeconds(io), record, &room.scratch) catch |err|
        return fail(display, .{ .exchange = exchangeFailure(err) });
    try publish(context, record);
    if (browser) |connection| connection.answer(io, loopback.page_signed_in);
}

fn fail(display: anytype, failure: Failure) anyerror {
    display(Shown{ .failed = failure }) catch |err| return err;
    return error.Reported;
}

fn exchangeFailure(err: anyerror) ExchangeFailure {
    return switch (err) {
        error.PlanScopeMissing => .plan_scope_missing,
        error.TokenExchangeRejected => .code_refused,
        error.IdTokenIssuerMismatch, error.IdTokenAudienceMismatch, error.IdTokenExpired, error.IdTokenNonceMismatch => .not_for_this_sign_in,
        else => .unreadable,
    };
}

fn hostId(io: std.Io, path: []const u8, host_id: *[wire.host_id_len]u8) !void {
    var buffer: [wire.host_id_len + 2]u8 = undefined;
    if (try private_file.read(io, path, &buffer) == null) {
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(io, &random);
        const made = wire.formatHostId(&random) ++ [_]u8{'\n'};
        var published = false;
        _ = try private_file.create(io, path, &made, &buffer, &published, null);
    }
    const bytes = try private_file.read(io, path, &buffer) orelse return error.InvalidHostId;
    const text = if (std.mem.endsWith(u8, bytes, "\n")) bytes[0 .. bytes.len - 1] else bytes;
    try wire.validateHostId(text);
    @memcpy(host_id, text);
}

fn Judge(comptime display: anytype) type {
    return struct {
        room: *Room,

        pub fn take(self: @This(), received: []const u8) !bool {
            return deliver(self.room, received) catch |err| fail(display, .{ .callback = callbackFailure(err) });
        }

        pub fn stray(self: @This()) !void {
            try display(Shown{ .stray_paste = self.room.attempt.port });
        }
    };
}

fn deliver(room: *Room, received: []const u8) !bool {
    wire.parseCallback(&room.attempt, received, &room.callback) catch |err| switch (err) {
        error.NotCallbackAddress => return false,
        else => return err,
    };
    return true;
}

fn callbackFailure(err: anyerror) CallbackFailure {
    return switch (err) {
        error.StateMismatch => .state_mismatch,
        error.ClientIdMismatch => .client_id_mismatch,
        error.MissingClientId => .missing_client_id,
        else => .damaged,
    };
}

pub const Browser = enum {
    absent,
    revoked,
    unconfirmed,
    unlocated,
    failed,
};

pub const DeviceCode = enum {
    absent,
    removed,
    unlocated,
    failed,
};

pub const BuiltinMethod = enum {
    browser,
    device_code,

    fn of(record: *const policy.Record) BuiltinMethod {
        return if (record.client_id.len == 0) .device_code else .browser;
    }

    pub fn provider(self: BuiltinMethod) Provider {
        return switch (self) {
            .browser => .chatgpt,
            .device_code => .codex,
        };
    }

    pub fn fromConnection(name: ConnectionName, route: provider_route.Route) ?BuiltinMethod {
        const method: BuiltinMethod = switch (route) {
            .chatgpt_plan => .browser,
            .chatgpt_device => .device_code,
            else => return null,
        };
        return if (name.eql(provider_route.nameOf(method.provider()))) method else null;
    }
};

pub const Logout = struct { browser: Browser, device_code: DeviceCode };
pub const Ended = union(enum) {
    browser: Browser,
    device_code: DeviceCode,

    pub const Status = enum { cleared, absent, unconfirmed, unlocated, failed };

    pub fn status(self: Ended) Status {
        return switch (self) {
            .browser => |ended| switch (ended) {
                .revoked => .cleared,
                .absent => .absent,
                .unconfirmed => .unconfirmed,
                .unlocated => .unlocated,
                .failed => .failed,
            },
            .device_code => |ended| switch (ended) {
                .removed => .cleared,
                .absent => .absent,
                .unlocated => .unlocated,
                .failed => .failed,
            },
        };
    }

    pub fn departureError(result: anyerror!Ended) ?anyerror {
        const ended = result catch |err| return err;
        return switch (ended.status()) {
            .cleared, .absent => null,
            .unconfirmed => error.SignOutRevocationUnconfirmed,
            .unlocated, .failed => error.SignOutFailed,
        };
    }
};

const Revoke = struct {
    credentials: credentials.Scratch = undefined,
    url: [1024]u8 = undefined,
    form: [32 * 1024]u8 = undefined,
    response: codex_auth.Response = undefined,
};

pub fn logout(io: std.Io, browser_path: ?[]const u8, device_code_path: ?[]const u8, issuer: Issuer) Logout {
    return .{
        .browser = logoutBuiltin(io, .browser, browser_path, issuer, false).browser,
        .device_code = logoutBuiltin(io, .device_code, device_code_path, issuer, false).device_code,
    };
}

pub fn logoutMethod(io: std.Io, method: BuiltinMethod, path: ?[]const u8, issuer: Issuer) Ended {
    return logoutBuiltin(io, method, path, issuer, true);
}

fn logoutBuiltin(io: std.Io, method: BuiltinMethod, path: ?[]const u8, issuer: Issuer, verify_kind: bool) Ended {
    return switch (method) {
        .browser => .{ .browser = if (path) |located| endBrowser(io, located, issuer, verify_kind) else .unlocated },
        .device_code => .{ .device_code = if (path) |located| endDeviceCode(located, verify_kind) else .unlocated },
    };
}

pub fn logoutRecord(io: std.Io, path: []const u8, issuer: Issuer) Ended {
    const mapped = pages.Mapped(Revoke).map() catch return .{ .device_code = .failed };
    defer mapped.unmap();
    const room = mapped.value;
    defer std.crypto.secureZero(u8, std.mem.asBytes(room));
    var context: Revocation = .{ .io = io, .issuer = issuer, .room = room };
    const ended = credentials.signOut(path, &room.credentials, &context, Revocation.revoke) catch |err| return switch (err) {
        error.FileNotFound => .{ .device_code = .absent },
        else => .{ .device_code = .failed },
    };
    if (!ended) return .{ .device_code = .absent };
    return if (context.device) .{ .device_code = .removed } else .{ .browser = context.outcome };
}

fn endBrowser(io: std.Io, path: []const u8, issuer: Issuer, verify_kind: bool) Browser {
    const mapped = pages.Mapped(Revoke).map() catch return .failed;
    defer mapped.unmap();
    const room = mapped.value;
    defer std.crypto.secureZero(u8, std.mem.asBytes(room));
    return revokeBrowser(io, path, issuer, room, verify_kind) catch |err| switch (err) {
        error.FileNotFound => .absent,
        else => .failed,
    };
}

fn endDeviceCode(path: []const u8, verify_kind: bool) DeviceCode {
    const mapped = pages.Mapped(credentials.Scratch).map() catch return .failed;
    defer mapped.unmap();
    const scratch = mapped.value;
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    const ended = credentials.signOut(path, scratch, verify_kind, keepDeviceCode) catch |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .failed,
    };
    return if (ended) .removed else .absent;
}

fn keepDeviceCode(verify_kind: bool, record: *const policy.Record) !void {
    if (verify_kind and BuiltinMethod.of(record) != .device_code) return error.SignInKindMismatch;
}

const Revocation = struct {
    io: std.Io,
    issuer: Issuer,
    room: *Revoke,
    outcome: Browser = .unconfirmed,
    device: bool = false,
    verify_browser: bool = false,

    fn revoke(self: *@This(), current: *const policy.Record) !void {
        if (BuiltinMethod.of(current) == .device_code) {
            if (self.verify_browser) return error.SignInKindMismatch;
            self.device = true;
            return;
        }
        if (self.issuer == .fixture) try policy.requireFixtureClient(current);
        var request = wire.revokeRequest(current, &self.room.form) catch return;
        switch (self.issuer) {
            .openai => {},
            .fixture => |base| request.url = try Issuer.fixtureUrl(base, "/oauth/revoke", &self.room.url),
        }
        for (0..revoke_attempts) |attempt| {
            if (attempt != 0) self.io.sleep(.fromSeconds(@intCast(attempt)), .awake) catch {};
            const status = codex_auth.post(self.io, request, &self.room.response, null) catch continue;
            switch (wire.revocation(status)) {
                .revoked => {
                    self.outcome = .revoked;
                    return;
                },
                .retry => continue,
                .refused => return,
            }
        }
    }
};

fn revokeBrowser(io: std.Io, credential_path: []const u8, issuer: Issuer, room: *Revoke, verify_kind: bool) !Browser {
    var context: Revocation = .{ .io = io, .issuer = issuer, .room = room, .verify_browser = verify_kind };
    if (!try credentials.signOut(credential_path, &room.credentials, &context, Revocation.revoke)) return .absent;
    return context.outcome;
}

test "logging out one built-in method leaves the other credential untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var browser_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const browser_path = try std.fmt.bufPrint(&browser_buffer, "{s}/private/chatgpt.json", .{root[0..root_len]});
    var device_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const device_path = try std.fmt.bufPrint(&device_buffer, "{s}/private/codex.json", .{root[0..root_len]});
    const head = "version=3\ngeneration=1\naccount_id=" ++ policy.fixture_account_id ++ "\n";
    const body = "fedramp=0\nid_token=" ++ policy.fixture_id_token ++ "\naccess_token=" ++ policy.fixture_access_token ++
        "\nrefresh_token=synthetic-refresh\nexpires_at=4102444800\nrefreshed_at=100\nstate=ready\n";
    const browser = head ++ "client_id=" ++ policy.fixture_client_id ++ "\n" ++ body;
    const device = head ++ body;
    const issuer: Issuer = .{ .fixture = "http://127.0.0.1:9" };
    try std.testing.expectEqual(Provider.chatgpt, BuiltinMethod.browser.provider());
    try std.testing.expectEqual(Provider.codex, BuiltinMethod.device_code.provider());
    for ([_]BuiltinMethod{ .browser, .device_code }) |method| {
        try tmp.dir.writeFile(io, .{ .sub_path = "private/chatgpt.json", .data = browser, .flags = .{ .permissions = .fromMode(0o600) } });
        try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = device, .flags = .{ .permissions = .fromMode(0o600) } });
        const path = if (method == .browser) browser_path else device_path;
        const other_path = if (method == .browser) device_path else browser_path;
        const sibling = if (method == .browser) "private/codex.json" else "private/chatgpt.json";
        const expected = if (method == .browser) device else browser;
        var bytes: [policy.max_file_bytes]u8 = undefined;
        try std.testing.expectEqual(if (method == .browser) Ended{ .browser = .failed } else Ended{ .device_code = .failed }, logoutMethod(io, method, other_path, issuer));
        try std.testing.expectEqualStrings(expected, try tmp.dir.readFile(io, sibling, &bytes));
        try std.testing.expectEqual(if (method == .browser) Ended{ .browser = .unconfirmed } else Ended{ .device_code = .removed }, logoutMethod(io, method, path, issuer));
        try std.testing.expectEqualStrings(expected, try tmp.dir.readFile(io, sibling, &bytes));
        try std.testing.expectEqual(if (method == .browser) Ended{ .browser = .absent } else Ended{ .device_code = .absent }, logoutMethod(io, method, path, issuer));
        try std.testing.expectEqual(if (method == .browser) Ended{ .browser = .unlocated } else Ended{ .device_code = .unlocated }, logoutMethod(io, method, null, issuer));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = device, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(Logout{ .browser = .unconfirmed, .device_code = .absent }, logout(io, device_path, device_path, issuer));
    try tmp.dir.writeFile(io, .{ .sub_path = "private/chatgpt.json", .data = browser, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(Logout{ .browser = .unlocated, .device_code = .removed }, logout(io, null, browser_path, issuer));
}

test "a connection's record says by itself whether its logout revokes a browser sign-in or only deletes a device-code one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/work.json", .{root[0..root_len]});
    const head = "version=3\ngeneration=1\naccount_id=" ++ policy.fixture_account_id ++ "\n";
    const body = "fedramp=0\nid_token=" ++ policy.fixture_id_token ++ "\naccess_token=" ++ policy.fixture_access_token ++
        "\nrefresh_token=synthetic-refresh\nexpires_at=4102444800\nrefreshed_at=100\nstate=ready\n";
    const issuer: Issuer = .{ .fixture = "http://127.0.0.1:9" };
    try std.testing.expectEqual(Ended{ .device_code = .absent }, logoutRecord(io, path, issuer));
    try tmp.dir.writeFile(io, .{ .sub_path = "private/work.json", .data = "not a credential\n", .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(Ended{ .device_code = .failed }, logoutRecord(io, path, issuer));
    try tmp.dir.writeFile(io, .{ .sub_path = "private/work.json", .data = head ++ body, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(Ended{ .device_code = .removed }, logoutRecord(io, path, issuer));
    try tmp.dir.writeFile(io, .{ .sub_path = "private/work.json", .data = head ++ "client_id=" ++ policy.fixture_client_id ++ "\n" ++ body, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectEqual(Ended{ .browser = .unconfirmed }, logoutRecord(io, path, issuer));
}

test "logout ends the device-code sign-in in each state it can be in, beside a browser one that is absent or unreadable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var browser_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const browser_path = try std.fmt.bufPrint(&browser_buffer, "{s}/private/chatgpt.json", .{root[0..root_len]});
    var device_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const device_path = try std.fmt.bufPrint(&device_buffer, "{s}/private/codex.json", .{root[0..root_len]});
    const ready = "version=3\ngeneration=1\naccount_id=" ++ policy.fixture_account_id ++ "\nfedramp=0\nid_token=" ++ policy.fixture_id_token ++
        "\naccess_token=" ++ policy.fixture_access_token ++ "\nrefresh_token=synthetic-refresh\nexpires_at=4102444800\nrefreshed_at=100\nstate=";
    const signed_out = "version=3\ngeneration=2\naccount_id=" ++ policy.fixture_account_id ++
        "\nfedramp=0\nid_token=\naccess_token=\nrefresh_token=\nexpires_at=0\nrefreshed_at=100\nstate=signed_out\n";
    const unreadable = "not a credential\n";
    for ([_]struct { ?[]const u8, DeviceCode }{
        .{ null, .absent },
        .{ signed_out, .absent },
        .{ ready ++ "ready\n", .removed },
        .{ ready ++ "refresh_pending\n", .removed },
        .{ unreadable, .failed },
    }) |case| {
        for ([_]struct { ?[]const u8, Browser }{ .{ null, .absent }, .{ unreadable, .failed } }) |browser| {
            tmp.dir.deleteFile(io, "private/codex.json") catch {};
            tmp.dir.deleteFile(io, "private/chatgpt.json") catch {};
            if (case[0]) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
            if (browser[0]) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = "private/chatgpt.json", .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
            try std.testing.expectEqual(Logout{ .browser = browser[1], .device_code = case[1] }, logout(io, browser_path, device_path, .{ .fixture = "http://127.0.0.1:9" }));
            if (case[1] == .removed) {
                try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = case[0].?, .flags = .{ .permissions = .fromMode(0o600) } });
                try std.testing.expectEqual(Logout{ .browser = .unlocated, .device_code = .removed }, logout(io, null, device_path, .{ .fixture = "http://127.0.0.1:9" }));
                try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = case[0].?, .flags = .{ .permissions = .fromMode(0o600) } });
                try std.testing.expectEqual(Logout{ .browser = browser[1], .device_code = .unlocated }, logout(io, browser_path, null, .{ .fixture = "http://127.0.0.1:9" }));
                try tmp.dir.writeFile(io, .{ .sub_path = "private/codex.json", .data = case[0].?, .flags = .{ .permissions = .fromMode(0o600) } });
                try std.testing.expectEqual(Logout{ .browser = browser[1], .device_code = case[1] }, logout(io, browser_path, device_path, .{ .fixture = "http://127.0.0.1:9" }));
            }
            var bytes: [policy.max_file_bytes]u8 = undefined;
            const after: ?[]const u8 = tmp.dir.readFile(io, "private/codex.json", &bytes) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            switch (case[1]) {
                .absent, .failed, .unlocated => if (case[0]) |before| try std.testing.expectEqualStrings(before, after.?) else try std.testing.expectEqual(@as(?[]const u8, null), after),
                .removed => {
                    try std.testing.expectEqualStrings("version=3\ngeneration=2\naccount_id=" ++ policy.fixture_account_id ++
                        "\nfedramp=0\nid_token=\naccess_token=\nrefresh_token=\nexpires_at=0\nrefreshed_at=100\nstate=signed_out\n", after.?);
                    try std.testing.expectEqual(policy.LocalStatus.missing, try codex_auth.localStatus(device_path, 0));
                },
            }
        }
    }
}

const FakeCaller = struct {
    const Script = *const fn (writer: *std.Io.Writer, state: []const u8, port: []const u8) std.Io.Writer.Error!void;
    var texts: [8][96]u8 = undefined;
    var lens: [8]usize = undefined;
    var count: usize = 0;
    var script: ?Script = null;
    var ends: bool = false;
    var cancel_on_link: bool = false;
    var linked: bool = false;
    var port: u16 = 0;
    var bytes: [4096]u8 = undefined;
    var len: usize = 0;
    var at: usize = 0;
    var pipe: ?[2]std.c.fd_t = null;

    fn reset(paste_script: ?Script, paste_ends: bool, cancel: bool) void {
        count = 0;
        script = paste_script;
        ends = paste_ends;
        cancel_on_link = cancel;
        linked = false;
        port = 0;
        len = 0;
        at = 0;
        pipe = null;
    }

    fn shown() []const []const u8 {
        const Lines = struct {
            var slices: [8][]const u8 = undefined;
        };
        for (0..count) |index| Lines.slices[index] = texts[index][0..lens[index]];
        return Lines.slices[0..count];
    }

    fn display(value: Shown) !void {
        var writer = std.Io.Writer.fixed(&texts[count]);
        switch (value) {
            .link => |link| {
                try writer.writeAll("link");
                linked = true;
                try pasteFor(link);
            },
            .stray_paste => |stray_port| try writer.print("stray paste, {s}", .{if (stray_port == port) "this port" else "another port"}),
            .failed => |failure| switch (failure) {
                .refused => |code| try writer.print("refused {s}", .{code}),
                .callback => |cause| try writer.print("callback {t}", .{cause}),
                .exchange => |cause| try writer.print("exchange {t}", .{cause}),
                .unreachable_service => |cause| try writer.print("unreachable_service {s}", .{cause}),
                else => try writer.print("{t}", .{failure}),
            },
        }
        lens[count] = writer.end;
        count += 1;
    }

    fn pasteFor(link: []const u8) !void {
        const state_at = (std.mem.indexOf(u8, link, "&state=") orelse return error.TestUnexpectedResult) + "&state=".len;
        const state = link[state_at .. std.mem.indexOfScalarPos(u8, link, state_at, '&') orelse link.len];
        const port_at = (std.mem.indexOf(u8, link, "127.0.0.1%3A") orelse return error.TestUnexpectedResult) + "127.0.0.1%3A".len;
        var port_end = port_at;
        while (port_end < link.len and std.ascii.isDigit(link[port_end])) port_end += 1;
        port = try std.fmt.parseInt(u16, link[port_at..port_end], 10);
        var writer = std.Io.Writer.fixed(&bytes);
        if (script) |write| try write(&writer, state, link[port_at..port_end]);
        len = writer.end;
        if (pipe) |fds| {
            if (std.c.write(fds[1], &bytes, len) != len) return error.TestUnexpectedResult;
            if (ends) {
                _ = std.c.close(fds[1]);
                pipe.?[1] = -1;
            }
        }
    }

    fn read(buffer: []u8) ?usize {
        if (pipe) |fds| return std.posix.read(fds[0], buffer) catch 0;
        if (at == len) return if (linked and ends) 0 else null;
        const end = if (std.mem.indexOfScalarPos(u8, bytes[0..len], at, '\n')) |newline| newline + 1 else len;
        const moved = @min(end - at, buffer.len);
        @memcpy(buffer[0..moved], bytes[at..][0..moved]);
        at += moved;
        return moved;
    }

    fn cancelled() bool {
        return cancel_on_link and linked;
    }

    fn publish(_: void, _: *policy.Record) !void {
        return error.TestUnexpectedResult;
    }
};

fn testLogin(issuer: Issuer, polled: bool, host_id: ?[]const u8) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer private.close(io);
    if (host_id) |bytes| try private.writeFile(io, .{ .sub_path = "host-id", .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var credential_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var host_id_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fds: [2]std.c.fd_t = undefined;
    if (polled) {
        if (std.c.pipe(&fds) != 0) return error.TestPipeFailed;
        FakeCaller.pipe = fds;
    }
    defer if (polled) {
        _ = std.c.close(fds[0]);
        if (FakeCaller.pipe.?[1] != -1) _ = std.c.close(fds[1]);
    };
    var record: policy.Record = undefined;
    return login(io, .{
        .credential_path = try std.fmt.bufPrint(&credential_buffer, "{s}/private/chatgpt.json", .{root[0..root_len]}),
        .host_id_path = try std.fmt.bufPrint(&host_id_buffer, "{s}/private/host-id", .{root[0..root_len]}),
        .issuer = issuer,
    }, FakeCaller.display, .{ .fd = if (polled) fds[0] else null, .read = FakeCaller.read }, FakeCaller.cancelled, &record, {}, FakeCaller.publish);
}

fn expectShown(expected: []const []const u8) !void {
    const shown = FakeCaller.shown();
    try std.testing.expectEqual(expected.len, shown.len);
    for (expected, shown) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a login shows its link, then each stray paste, then the refusal a paste carried, from either paste source" {
    const Script = struct {
        fn write(writer: *std.Io.Writer, state: []const u8, port: []const u8) std.Io.Writer.Error!void {
            try writer.print("hello\n\nhttp://127.0.0.1:{s}/auth/callback?state={s}&error=access_denied\n", .{ port, state });
        }
    };
    FakeCaller.reset(Script.write, false, false);
    try std.testing.expectError(error.Reported, testLogin(.openai, false, null));
    try expectShown(&.{ "link", "stray paste, this port", "refused access_denied" });
    FakeCaller.reset(Script.write, false, false);
    try std.testing.expectError(error.Reported, testLogin(.openai, true, null));
    try expectShown(&.{ "link", "refused access_denied" });
}

test "a login cancelled while it waits returns interrupted after showing only its link" {
    FakeCaller.reset(null, false, true);
    try std.testing.expectError(error.LoginInterrupted, testLogin(.openai, false, null));
    try expectShown(&.{"link"});
}

test "a pasted answer that is not this sign-in's grant ends the login by its cause" {
    const Scripts = struct {
        fn stale(writer: *std.Io.Writer, _: []const u8, port: []const u8) std.Io.Writer.Error!void {
            try writer.print("http://127.0.0.1:{s}/auth/callback?code=c&state=AAAA&client_id=oaiapp_x\n", .{port});
        }
        fn unnamed(writer: *std.Io.Writer, state: []const u8, port: []const u8) std.Io.Writer.Error!void {
            try writer.print("http://127.0.0.1:{s}/auth/callback?code=c&state={s}\n", .{ port, state });
        }
        fn codeless(writer: *std.Io.Writer, state: []const u8, port: []const u8) std.Io.Writer.Error!void {
            try writer.print("http://127.0.0.1:{s}/auth/callback?state={s}&client_id=oaiapp_x\n", .{ port, state });
        }
    };
    for ([_]struct { FakeCaller.Script, []const u8 }{
        .{ Scripts.stale, "callback state_mismatch" },
        .{ Scripts.unnamed, "callback missing_client_id" },
        .{ Scripts.codeless, "callback damaged" },
    }) |case| {
        FakeCaller.reset(case[0], false, false);
        try std.testing.expectError(error.Reported, testLogin(.openai, false, null));
        try expectShown(&.{ "link", case[1] });
    }
}

test "a granted paste whose token service cannot be reached shows that and saves nothing" {
    const Script = struct {
        fn write(writer: *std.Io.Writer, state: []const u8, port: []const u8) std.Io.Writer.Error!void {
            try writer.print("http://127.0.0.1:{s}/auth/callback?code=c&state={s}&client_id=" ++ policy.fixture_client_id ++ "\n", .{ port, state });
        }
    };
    var base: [64]u8 = undefined;
    const issuer: Issuer = .{ .fixture = try std.fmt.bufPrint(&base, "http://127.0.0.1:{d}", .{try @import("socket_fixture.zig").refusedPort()}) };
    FakeCaller.reset(Script.write, false, false);
    try std.testing.expectError(error.Reported, testLogin(issuer, false, null));
    try expectShown(&.{ "link", "unreachable_service TransportFailed" });
}

test "a host id file Rui did not write ends the login before any link" {
    FakeCaller.reset(null, false, false);
    try std.testing.expectError(error.Reported, testLogin(.openai, false, "not a host id\n"));
    try expectShown(&.{"invalid_host_id"});
}

test "each callback and exchange error maps to the failure the person is shown" {
    for ([_]struct { anyerror, CallbackFailure }{
        .{ error.StateMismatch, .state_mismatch },
        .{ error.ClientIdMismatch, .client_id_mismatch },
        .{ error.MissingClientId, .missing_client_id },
        .{ error.MissingCode, .damaged },
        .{ error.InvalidCallback, .damaged },
    }) |case| try std.testing.expectEqual(case[1], callbackFailure(case[0]));
    for ([_]struct { anyerror, ExchangeFailure }{
        .{ error.PlanScopeMissing, .plan_scope_missing },
        .{ error.TokenExchangeRejected, .code_refused },
        .{ error.IdTokenIssuerMismatch, .not_for_this_sign_in },
        .{ error.IdTokenAudienceMismatch, .not_for_this_sign_in },
        .{ error.IdTokenExpired, .not_for_this_sign_in },
        .{ error.IdTokenNonceMismatch, .not_for_this_sign_in },
        .{ error.InvalidTokenResponse, .unreadable },
    }) |case| try std.testing.expectEqual(case[1], exchangeFailure(case[0]));
}
