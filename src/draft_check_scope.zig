const std = @import("std");
const connection = @import("connection.zig");
const secret_value = @import("secret_value.zig");

pub const Unsupported = error{UnsupportedConnectionCheckScope};

pub const Pair = struct { inherited: ?[]const u8, given: ?[]const u8 };

pub const Named = struct { name: []const u8, inherited: ?[]const u8 };

pub const Client = struct {
    dir: []const u8,
    directory: bool,
    names: []const []const u8,
    home: Pair,
    credential: ?Pair = null,
};

pub fn loaderVariable(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "LD_") or std.mem.startsWith(u8, name, "DYLD_");
}

pub fn same(pair: Pair) bool {
    const value = pair.inherited orelse return pair.given == null;
    return pair.given != null and std.mem.eql(u8, value, pair.given.?);
}

pub fn clientSupported(client: Client) bool {
    if (!std.fs.path.isAbsolute(client.dir) or !client.directory) return false;
    const home = client.home.inherited orelse return false;
    if (!std.fs.path.isAbsolute(home)) return false;
    for (client.names) |name| if (loaderVariable(name)) return false;
    if (!same(client.home)) return false;
    const credential = client.credential orelse return true;
    return same(credential);
}

pub fn plainLaunch(settings_file: ?[]const u8, assignments: []const []const u8) bool {
    return settings_file == null and assignments.len == 0;
}

pub fn launchValue(environment: []const []const u8, name: []const u8) Unsupported!?[]const u8 {
    var found: ?[]const u8 = null;
    for (environment) |entry| {
        const separator = std.mem.indexOfScalar(u8, entry, '=') orelse return error.UnsupportedConnectionCheckScope;
        if (!std.mem.eql(u8, entry[0..separator], name)) continue;
        if (found != null) return error.UnsupportedConnectionCheckScope;
        found = entry[separator + 1 ..];
    }
    return found;
}

pub fn launchedAlike(environment: []const []const u8, inherited: []const Named) Unsupported!bool {
    for (inherited) |value| {
        if (!same(.{ .inherited = value.inherited, .given = try launchValue(environment, value.name) })) return false;
    }
    return true;
}

pub const Access = connection.Connection.Access;

pub const Refused = error{UnsupportedHostConfiguration};

pub const Candidate = struct { pasted: ?[]const u8 };

pub fn credentialVariable(access: Access, pasted: bool, saved_variable: ?[]const u8) Refused!?[]const u8 {
    if (!checkable(access)) return error.UnsupportedHostConfiguration;
    return switch (access) {
        .sign_in, .none => null,
        .key => |source| switch (source) {
            .env => |variable| variable,
            .saved => if (pasted) null else saved_variable,
            .file, .command => null,
        },
    };
}

pub fn admitCandidate(access: Access, pasted: []const u8) ?Candidate {
    if (!checkable(access)) return null;
    if (pasted.len == 0) return .{ .pasted = null };
    if (access != .key or access.key != .saved or !secret_value.valid(pasted)) return null;
    return .{ .pasted = pasted };
}

fn checkable(access: Access) bool {
    return access != .sign_in;
}

test "a draft check names the variable its key comes from: the named one, the saved key's own unless a key was pasted, and none otherwise" {
    const Row = struct { access: Access, pasted: bool, want: Refused!?[]const u8 };
    for ([_]Row{
        .{ .access = .{ .sign_in = .plan }, .pasted = false, .want = error.UnsupportedHostConfiguration },
        .{ .access = .{ .sign_in = .device }, .pasted = true, .want = error.UnsupportedHostConfiguration },
        .{ .access = .none, .pasted = false, .want = null },
        .{ .access = .{ .key = .{ .env = "OPENAI_API_KEY" } }, .pasted = false, .want = "OPENAI_API_KEY" },
        .{ .access = .{ .key = .{ .env = "OPENAI_API_KEY" } }, .pasted = true, .want = "OPENAI_API_KEY" },
        .{ .access = .{ .key = .saved }, .pasted = false, .want = "RUI_CONNECTION_ALPHA_KEY" },
        .{ .access = .{ .key = .saved }, .pasted = true, .want = null },
        .{ .access = .{ .key = .{ .file = "/keys/alpha" } }, .pasted = false, .want = null },
        .{ .access = .{ .key = .{ .command = "pass alpha" } }, .pasted = false, .want = null },
    }) |row| {
        const got = credentialVariable(row.access, row.pasted, "RUI_CONNECTION_ALPHA_KEY");
        if (row.want) |want| {
            const variable = try got;
            if (want) |name| try std.testing.expectEqualStrings(name, variable.?) else try std.testing.expectEqual(null, variable);
        } else |err| try std.testing.expectError(err, got);
    }
    try std.testing.expectEqual(null, try credentialVariable(.{ .key = .saved }, false, null));
}

test "a draft candidate checks a key or keyless connection, and a pasted key only for a saved key that is visible ASCII" {
    const Row = struct { access: Access, pasted: []const u8, admitted: bool, keeps: bool = false };
    for ([_]Row{
        .{ .access = .{ .sign_in = .plan }, .pasted = "", .admitted = false },
        .{ .access = .{ .sign_in = .device }, .pasted = "sk-synthetic", .admitted = false },
        .{ .access = .none, .pasted = "", .admitted = true },
        .{ .access = .none, .pasted = "sk-synthetic", .admitted = false },
        .{ .access = .{ .key = .saved }, .pasted = "", .admitted = true },
        .{ .access = .{ .key = .saved }, .pasted = "sk-synthetic", .admitted = true, .keeps = true },
        .{ .access = .{ .key = .saved }, .pasted = "sk synthetic", .admitted = false },
        .{ .access = .{ .key = .saved }, .pasted = "sk-\x7f", .admitted = false },
        .{ .access = .{ .key = .{ .env = "OPENAI_API_KEY" } }, .pasted = "", .admitted = true },
        .{ .access = .{ .key = .{ .env = "OPENAI_API_KEY" } }, .pasted = "sk-synthetic", .admitted = false },
        .{ .access = .{ .key = .{ .file = "/keys/alpha" } }, .pasted = "sk-synthetic", .admitted = false },
        .{ .access = .{ .key = .{ .command = "pass alpha" } }, .pasted = "sk-synthetic", .admitted = false },
    }) |row| {
        const candidate = admitCandidate(row.access, row.pasted);
        try std.testing.expectEqual(row.admitted, candidate != null);
        if (candidate) |admitted| {
            if (row.keeps) try std.testing.expectEqualStrings(row.pasted, admitted.pasted.?) else try std.testing.expectEqual(null, admitted.pasted);
        }
    }
}

test "loader variables are the LD_ and DYLD_ families and nothing that merely contains them" {
    const Row = struct { name: []const u8, loader: bool };
    for ([_]Row{
        .{ .name = "LD_PRELOAD", .loader = true },
        .{ .name = "LD_", .loader = true },
        .{ .name = "DYLD_INSERT_LIBRARIES", .loader = true },
        .{ .name = "DYLD_", .loader = true },
        .{ .name = "LD", .loader = false },
        .{ .name = "OLD_LD_PRELOAD", .loader = false },
        .{ .name = "ld_preload", .loader = false },
        .{ .name = "HOME", .loader = false },
        .{ .name = "", .loader = false },
    }) |row| try std.testing.expectEqual(row.loader, loaderVariable(row.name));
}

test "an inherited value matches only the same value, and absent matches only absent" {
    const Row = struct { pair: Pair, same: bool };
    for ([_]Row{
        .{ .pair = .{ .inherited = null, .given = null }, .same = true },
        .{ .pair = .{ .inherited = null, .given = "" }, .same = false },
        .{ .pair = .{ .inherited = "", .given = null }, .same = false },
        .{ .pair = .{ .inherited = "", .given = "" }, .same = true },
        .{ .pair = .{ .inherited = "/home/a", .given = "/home/a" }, .same = true },
        .{ .pair = .{ .inherited = "/home/a", .given = "/home/b" }, .same = false },
        .{ .pair = .{ .inherited = "/home/a", .given = null }, .same = false },
    }) |row| try std.testing.expectEqual(row.same, same(row.pair));
}

test "a draft check runs only for an absolute directory Store, an absolute inherited HOME, no loader variable and an environment the process inherited" {
    const home: Pair = .{ .inherited = "/home/a", .given = "/home/a" };
    const plain: Client = .{ .dir = "/store", .directory = true, .names = &.{ "HOME", "PATH" }, .home = home };
    const Row = struct { client: Client, supported: bool };
    var rows = [_]Row{
        .{ .client = plain, .supported = true },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = true },
        .{ .client = plain, .supported = false },
        .{ .client = plain, .supported = true },
        .{ .client = plain, .supported = true },
    };
    rows[1].client.dir = "store";
    rows[2].client.directory = false;
    rows[3].client.home = .{ .inherited = null, .given = null };
    rows[4].client.home = .{ .inherited = "home", .given = "home" };
    rows[5].client.names = &.{ "HOME", "LD_PRELOAD" };
    rows[6].client.names = &.{"DYLD_LIBRARY_PATH"};
    rows[7].client.home = .{ .inherited = "/home/a", .given = "/home/b" };
    rows[8].client.home = .{ .inherited = "/home/a", .given = null };
    rows[9].client.credential = .{ .inherited = "/keys/a", .given = "/keys/a" };
    rows[10].client.credential = .{ .inherited = "/keys/a", .given = "/keys/b" };
    rows[11].client.credential = .{ .inherited = null, .given = null };
    rows[12].client.names = &.{};
    for (rows) |row| try std.testing.expectEqual(row.supported, clientSupported(row.client));
}

test "a running Host is checked beside only when it launched without a settings file or assignments" {
    const Row = struct { settings_file: ?[]const u8, assignments: []const []const u8, plain: bool };
    for ([_]Row{
        .{ .settings_file = null, .assignments = &.{}, .plain = true },
        .{ .settings_file = "/settings.json", .assignments = &.{}, .plain = false },
        .{ .settings_file = "-", .assignments = &.{}, .plain = false },
        .{ .settings_file = null, .assignments = &.{"store.dir=/x"}, .plain = false },
        .{ .settings_file = "/settings.json", .assignments = &.{"store.dir=/x"}, .plain = false },
    }) |row| try std.testing.expectEqual(row.plain, plainLaunch(row.settings_file, row.assignments));
}

test "a launch value is absent, empty or exact by name, and a malformed or repeated entry refuses" {
    const environment = &.{ "KEY_SUFFIX=synthetic", "EMPTY=", "KEY=synthetic" };
    const Row = struct { environment: []const []const u8, name: []const u8, want: Unsupported!?[]const u8 };
    for ([_]Row{
        .{ .environment = environment, .name = "OTHER", .want = null },
        .{ .environment = environment, .name = "EMPTY", .want = "" },
        .{ .environment = environment, .name = "KEY", .want = "synthetic" },
        .{ .environment = environment, .name = "KEY_SUFFIX", .want = "synthetic" },
        .{ .environment = &.{}, .name = "KEY", .want = null },
        .{ .environment = &.{ "KEY=one", "KEY=two" }, .name = "KEY", .want = error.UnsupportedConnectionCheckScope },
        .{ .environment = &.{ "KEY=one", "MALFORMED" }, .name = "KEY", .want = error.UnsupportedConnectionCheckScope },
        .{ .environment = &.{"=value"}, .name = "", .want = "value" },
    }) |row| {
        const got = launchValue(row.environment, row.name);
        if (row.want) |want| {
            const value = try got;
            if (want) |text| try std.testing.expectEqualStrings(text, value.?) else try std.testing.expectEqual(@as(?[]const u8, null), value);
        } else |err| try std.testing.expectError(err, got);
    }
}

test "a running Host launched alike only when every named value matches what this process inherited" {
    const environment = &.{ "HOME=/home/a", "TMPDIR=/tmp", "EMPTY=" };
    const Row = struct { inherited: []const Named, want: Unsupported!bool, environment: []const []const u8 = environment };
    for ([_]Row{
        .{ .inherited = &.{}, .want = true },
        .{ .inherited = &.{ .{ .name = "HOME", .inherited = "/home/a" }, .{ .name = "TMPDIR", .inherited = "/tmp" } }, .want = true },
        .{ .inherited = &.{.{ .name = "HOME", .inherited = "/home/b" }}, .want = false },
        .{ .inherited = &.{.{ .name = "HTTPS_PROXY", .inherited = null }}, .want = true },
        .{ .inherited = &.{.{ .name = "HTTPS_PROXY", .inherited = "http://proxy" }}, .want = false },
        .{ .inherited = &.{.{ .name = "TMPDIR", .inherited = null }}, .want = false },
        .{ .inherited = &.{.{ .name = "EMPTY", .inherited = "" }}, .want = true },
        .{ .inherited = &.{.{ .name = "EMPTY", .inherited = null }}, .want = false },
        .{ .inherited = &.{ .{ .name = "HOME", .inherited = "/home/b" }, .{ .name = "TMPDIR", .inherited = "/tmp" } }, .want = error.UnsupportedConnectionCheckScope, .environment = &.{"MALFORMED"} },
        .{ .inherited = &.{.{ .name = "HOME", .inherited = "/home/a" }}, .want = error.UnsupportedConnectionCheckScope, .environment = &.{ "HOME=/home/a", "HOME=/home/a" } },
    }) |row| {
        const got = launchedAlike(row.environment, row.inherited);
        if (row.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
    }
}
