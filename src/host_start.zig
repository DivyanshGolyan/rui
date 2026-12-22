const provider_selection = @import("provider_selection.zig");
const credential_location = @import("credential_location.zig");
const std = @import("std");
const hs = @import("host_settings.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const checkpoint = @import("host_settings_checkpoint.zig");
const private_file = @import("private_file.zig");
const transfer = @import("host_launch_transfer.zig");
const launch_readiness = @import("launch_readiness.zig");
const cli_args = @import("cli_args.zig");
const providers = @import("providers.zig");
const served_connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const api_key = @import("api_key.zig");
const provider_login = @import("provider_login.zig");
const platform = @import("platform.zig");
const stderr = @import("stderr.zig");

const secret_value = @import("secret_value.zig");
const codex_auth = @import("codex_auth.zig");
const start_report = @import("start_report.zig");
pub const ShutdownPolicy = hs.Interface.Lifetime;

const checks: hs.Checks = .{ .preset = @import("host_settings_file.zig").checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };

fn assign(settings: *hs.Settings, gpa: std.mem.Allocator, path: []const u8, value: []const u8, failure: *start_report.Failure) !void {
    try hs.assign(settings, gpa, path, value, checks, failure);
}

fn text(settings: *hs.Settings, gpa: std.mem.Allocator, path: []const u8, value: []const u8, failure: *start_report.Failure) !void {
    for (hs.leaves) |leaf| if (std.mem.eql(u8, leaf.pattern, path) and std.mem.eql(u8, leaf.kind, "path")) return assign(settings, gpa, path, value, failure);
    var wiping: secret_value.WipingAllocator = .{ .backing = gpa };
    const json = try std.json.Stringify.valueAlloc(wiping.allocator(), value, .{});
    defer wiping.allocator().free(json);
    try assign(settings, gpa, path, json, failure);
}

fn parse(gpa: std.mem.Allocator, bytes: []const u8, failure: *start_report.Failure) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, gpa, bytes, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return invalid(failure, "settings", "must be a JSON document");
    };
}

fn encoded(gpa: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}

fn complete(gpa: std.mem.Allocator, settings: *const hs.Settings, failure: *start_report.Failure) !std.json.Value {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try hs.write(settings, &out.writer);
    return parse(gpa, out.written(), failure);
}

fn lookup(root: std.json.Value, path: []const u8) ?std.json.Value {
    if (path.len == 0) return root;
    if (root != .object) return null;
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const child = root.object.get(path[0 .. dot orelse path.len]) orelse return null;
    return if (dot) |at| lookup(child, path[at + 1 ..]) else child;
}

fn put(gpa: std.mem.Allocator, root: *std.json.Value, path: []const u8, value: std.json.Value) !void {
    if (root.* != .object) root.* = .{ .object = .{} };
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    if (dot) |at| {
        if (!root.object.contains(head)) try root.object.put(gpa, try gpa.dupe(u8, head), .{ .object = .{} });
        try put(gpa, root.object.getPtr(head).?, path[at + 1 ..], value);
    } else try root.object.put(gpa, try gpa.dupe(u8, head), value);
}

fn remove(root: *std.json.Value, path: []const u8) void {
    if (root.* != .object) return;
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    if (dot) |at| {
        const child = root.object.getPtr(head) orelse return;
        remove(child, path[at + 1 ..]);
    } else _ = root.object.swapRemove(head);
}

fn input(init: std.process.Init, settings: *hs.Settings, path: []const u8, value: []const u8, failure: *start_report.Failure) !void {
    if (!std.mem.startsWith(u8, value, "@")) return assign(settings, init.gpa, path, value, failure);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, value[1..], gpa, .limited(hs.max_document_bytes)) catch return invalid(failure, "settings", "@FILE must be readable within the document byte bound");
    defer {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
    const json = try parse(gpa, bytes, failure);
    if (hs.pathLeaf(path)) |leaf| {
        try assign(settings, init.gpa, path, leaf.sample_text, failure);
        const dot = std.mem.lastIndexOfScalar(u8, path, '.').?;
        var child: std.json.Value = .{ .object = .{} };
        try child.object.put(gpa, path[dot + 1 ..], json);
        return assign(settings, init.gpa, path[0..dot], try encoded(gpa, child), failure);
    }
    try assign(settings, init.gpa, path, bytes, failure);
}

fn savedPath(init: std.process.Init, gpa: std.mem.Allocator, dir: []const u8) ![]const u8 {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const host = try platform.canonicalStoreDestination(init.io, dir, &canonical);
    return std.fs.path.join(gpa, &.{ host, "host.json" });
}

fn saved(init: std.process.Init, gpa: std.mem.Allocator, dir: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !std.json.Value {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const host = try platform.canonicalStoreDestination(init.io, dir, &canonical);
    return @import("host_settings_file.zig").read(init.io, init.gpa, gpa, host, settings, checks, failure, null);
}

pub fn resolveMcpClientSecret(init: std.process.Init, name: []const u8, server: *hs.McpServer, failure: *start_report.Failure) !void {
    const client = server.oauth_client orelse return;
    if (client.secret.source == .default) return;
    resolve(init, &client.secret) catch |err| {
        var path_buffer: [128]u8 = undefined;
        return resolutionFailure(failure, try std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}.oauthClient.secret", .{name}), client.secret.source, err);
    };
}

pub fn readSaved(init: std.process.Init, dir: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !void {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    _ = try saved(init, memory.allocator(), dir, settings, failure);
}

pub fn savedEdit(init: std.process.Init, dir: []const u8, path: []const u8, value: ?[]const u8, failure: *start_report.Failure) !void {
    return savedEditExpecting(init, dir, path, value, .any, failure);
}

pub const Expect = enum { any, absent, present, add_mcp, replace_mcp };

pub fn replaceMcp(init: std.process.Init, dir: []const u8, name: []const u8, value: ?[]const u8, expect: Expect, failure: *start_report.Failure) !void {
    if (!hs.validName(name)) return invalid(failure, "tools.mcp", "invalid server name");
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "tools.mcp.{s}", .{name});
    const edit: Expect = if (value == null) expect else switch (expect) {
        .absent => .add_mcp,
        .present => .replace_mcp,
        else => unreachable,
    };
    try savedEditExpecting(init, dir, path, value, edit, failure);
}

pub fn configureMcp(init: std.process.Init, settings: *hs.Settings, name: []const u8, config: []const u8, enabled: ?bool, mode: enum { saved, live }, failure: *start_report.Failure) !void {
    if (!hs.validName(name)) return invalid(failure, "tools.mcp", "invalid server name");
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "tools.mcp.{s}", .{name});
    try assign(settings, init.gpa, path, config, failure);
    const server = settings.tools.mcp.get(name) orelse return invalid(failure, "tools.mcp", "expected a server object");
    if (enabled) |value| server.enabled.value = value;
    if (mode == .saved) return hs.checkMcpShape(name, server, failure);
    try resolveMcp(init, name, server, failure);
    try hs.checkMcp(name, server, failure);
}

pub fn savedEditExpecting(init: std.process.Init, dir: []const u8, path: []const u8, value: ?[]const u8, expect: Expect, failure: *start_report.Failure) !void {
    if (std.mem.eql(u8, path, "connections")) {
        std.debug.assert(expect == .any);
        _ = try publishConnectionChange(init, dir, .{ .replace = value }, failure, .{});
        return;
    }
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const target = try savedWritePath(init, gpa, dir);
    const Edit = struct {
        init: std.process.Init,
        gpa: std.mem.Allocator,
        path: []const u8,
        value: ?[]const u8,
        expect: Expect,
        failure: *start_report.Failure,
        fn apply(ctx: @This(), current: ?[]const u8) !?[]const u8 {
            const init_ = ctx.init;
            return editSaved(init_, ctx.gpa, ctx.path, ctx.value, ctx.expect, ctx.failure, current);
        }
    };
    switch (try saveSettings(init.io, gpa, target, Edit{ .init = init, .gpa = gpa, .path = path, .value = value, .expect = expect, .failure = failure })) {
        .committed => {},
        .unconfirmed => |cause| return cause,
    }
}

fn savedWritePath(init: std.process.Init, gpa: std.mem.Allocator, dir: []const u8) ![]const u8 {
    const target = try savedPath(init, gpa, dir);
    var directory = try std.Io.Dir.cwd().createDirPathOpen(init.io, std.fs.path.dirname(target).?, .{ .permissions = .fromMode(0o700) });
    directory.close(init.io);
    return target;
}

fn saveSettings(io: std.Io, gpa: std.mem.Allocator, target: []const u8, change: anytype) !private_file.Publication {
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    return private_file.edit(io, target, buffer, change, @TypeOf(change).apply, null);
}

pub const SettingsDraft = struct {
    const Document = @import("host_settings_command.zig").Document;
    document: Document,
    path: []const u8,
    target: []const u8,

    pub fn open(init: std.process.Init, arena: std.mem.Allocator, dir: []const u8) !SettingsDraft {
        const target = try savedWritePath(init, arena, dir);
        const document: Document = .{ .original = try private_file.readAlloc(init.io, target, arena, hs.max_document_bytes + 1) };
        const path = try private_file.createDraft(init.io, arena, target, document.initial());
        return .{ .document = document, .path = path, .target = target };
    }

    pub fn save(self: SettingsDraft, init: std.process.Init, arena: std.mem.Allocator, bytes: []const u8, failure: *start_report.Failure) !private_file.Publication {
        const settings = try init.gpa.create(hs.Settings);
        defer init.gpa.destroy(settings);
        settings.* = .{};
        defer settings.deinit();
        var validation = checks;
        validation.show_json_line = true;
        try validateSaved(init, bytes, settings, validation, failure);
        try hs.checkServedConnections(settings, failure);
        return saveSettings(init.io, arena, self.target, Document.Replacement{ .document = self.document, .bytes = bytes });
    }
};

pub const Restore = enum { restored, unchanged, no_checkpoint };

pub fn restoreApplied(init: std.process.Init, dir: []const u8) !Restore {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const host = try platform.canonicalStoreDestination(init.io, dir, &canonical);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const document = try appliedDocument(init.io, gpa, host) orelse return .no_checkpoint;
    const target = try savedPath(init, gpa, dir);
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    const Restoring = struct {
        document: []const u8,
        changed: bool = false,

        fn apply(self: *@This(), current: ?[]const u8) !?[]const u8 {
            if (current) |bytes_now| if (std.mem.eql(u8, bytes_now, self.document)) return null;
            self.changed = true;
            return self.document;
        }
    };
    var restoring: Restoring = .{ .document = document };
    switch (try private_file.edit(init.io, target, buffer, &restoring, Restoring.apply, null)) {
        .committed => {},
        .unconfirmed => |cause| return cause,
    }
    return if (restoring.changed) .restored else .unchanged;
}

fn appliedDocument(io: std.Io, gpa: std.mem.Allocator, host: []const u8) error{OutOfMemory}!?[]const u8 {
    const path = try std.fs.path.join(gpa, &.{ host, checkpoint.filename });
    const buffer = try gpa.alloc(u8, checkpoint.max_bytes + 1);
    const bytes = (private_file.read(io, path, buffer) catch return null) orelse return null;
    const snapshot = checkpoint.inspect(bytes, host) catch return null;
    return snapshot.document orelse "{}";
}

fn restorable(init: std.process.Init, directory: []const u8) bool {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const host = platform.canonicalStoreDestination(init.io, directory, &canonical) catch return false;
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    return (appliedDocument(init.io, memory.allocator(), host) catch return false) != null;
}

fn setRefusal(init: std.process.Init, result: *HostLaunchResult, failure: start_report.Failure, directory: []const u8) void {
    result.outcome.failed.detail = .{ .refusal = failure };
    if (failure.code == .settings_invalid) result.outcome.failed.cause.restorable = restorable(init, directory);
}

fn editSaved(init: std.process.Init, gpa: std.mem.Allocator, path: []const u8, value: ?[]const u8, expect: Expect, failure: *start_report.Failure, current: ?[]const u8) !?[]const u8 {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var document: std.json.Value = .{ .object = .{} };
    if (current) |bytes| {
        try hs.apply(settings, init.gpa, bytes, .file, checks, failure);
        document = try parse(gpa, bytes, failure);
    }
    if (expect != .any) {
        const present = lookup(try complete(gpa, settings, failure), path) != null;
        if (present != (expect != .absent and expect != .add_mcp)) return error.SavedPresence;
    }
    var automatic_buffer: AutomaticBuffer = undefined;
    const automatic_set: []const protocol.Provider = if (!document.object.contains("providers")) automaticProviders(init, &automatic_buffer) else &.{};
    if (value) |given| {
        if (expect == .replace_mcp or expect == .add_mcp) {
            const name = path["tools.mcp.".len..];
            const enabled = if (settings.tools.mcp.get(name)) |old| old.enabled.value else null;
            if (enabled != null) try assign(settings, init.gpa, path, "null", failure);
            try configureMcp(init, settings, name, given, enabled, .saved, failure);
        } else try input(init, settings, path, given, failure);
        const all = try complete(gpa, settings, failure);
        const admitted = lookup(all, path) orelse return invalid(failure, "settings", "assignment did not produce a setting");
        if (hs.supersededStoreKind(path, &document, all)) |superseded| superseded.drop();
        try editProviders(gpa, &document, path, admitted, automatic_set);
    } else {
        const all = try complete(gpa, settings, failure);
        const saved_value = if (lookup(all, path)) |existing| try encoded(gpa, existing) else null;
        try assign(settings, init.gpa, path, hs.unsetSample(path, saved_value), failure);
        try editProviders(gpa, &document, path, null, automatic_set);
    }
    return try encodeSaved(init, gpa, document, settings, failure);
}

fn encodeSaved(init: std.process.Init, gpa: std.mem.Allocator, document: std.json.Value, settings: *hs.Settings, failure: *start_report.Failure) ![]const u8 {
    const bytes = try encoded(gpa, document);
    if (bytes.len > hs.max_document_bytes) return invalid(failure, "settings", "saved document exceeds the document byte bound");
    settings.deinit();
    try validateSaved(init, bytes, settings, checks, failure);
    return bytes;
}

fn validateSaved(init: std.process.Init, bytes: []const u8, settings: *hs.Settings, validation: hs.Checks, failure: *start_report.Failure) !void {
    try hs.apply(settings, init.gpa, bytes, .file, validation, failure);
    try detachedPaths(settings, failure);
}

fn newConnectionKeyPath(init: std.process.Init, gpa: std.mem.Allocator, parent: []const u8, name: []const u8) ![]const u8 {
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(init.io, &random);
    return std.fmt.allocPrint(gpa, "{s}/.{s}-{s}.key", .{ parent, name, std.fmt.bytesToHex(random, .lower) });
}

pub const SavedRevision = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const SavedConnection = struct {
    name: served_connection.Name,
    label: protocol.Bounded(served_connection.max_label_bytes),
    revision: SavedRevision,
    credential: SavedCredentialKind,
};

pub const SavedConnections = struct {
    entries: [served_connection.max_list]SavedConnection = undefined,
    len: usize = 0,
    retired: [@FieldType(hs.Settings, "retired_connections").max]served_connection.Name = undefined,
    retired_len: usize = 0,

    pub fn slice(self: *const SavedConnections) []const SavedConnection {
        return self.entries[0..self.len];
    }

    pub fn admitsNew(self: *const SavedConnections, name: served_connection.Name) bool {
        const listed = for (self.slice()) |entry| {
            if (entry.name.eql(name)) break true;
        } else false;
        return addRefusal(listed, self.isRetired(name), name.slice()) == null;
    }

    pub fn isRetired(self: *const SavedConnections, name: served_connection.Name) bool {
        for (self.retired[0..self.retired_len]) |reserved| {
            if (reserved.eql(name)) return true;
        }
        return false;
    }
};

pub fn addRefusal(listed: bool, retired: bool, name: []const u8) ?enum { conflict, reserved } {
    if (listed) return .conflict;
    if (retired or std.meta.stringToEnum(protocol.Provider, name) != null) return .reserved;
    return null;
}

test "a new connection's name is refused when saved, removed or built in, and the editor's pick follows the same rule" {
    var connections: SavedConnections = .{};
    connections.entries[0] = .{ .name = served_connection.Name.parse("work").?, .label = .{}, .revision = @splat(0), .credential = .keyless };
    connections.len = 1;
    connections.retired[0] = served_connection.Name.parse("old").?;
    connections.retired_len = 1;
    const Case = struct { name: []const u8, want: @typeInfo(@TypeOf(addRefusal)).@"fn".return_type.? };
    var cases: std.ArrayList(Case) = .empty;
    defer cases.deinit(std.testing.allocator);
    try cases.appendSlice(std.testing.allocator, &.{ .{ .name = "work", .want = .conflict }, .{ .name = "old", .want = .reserved }, .{ .name = "free", .want = null } });
    for (std.enums.values(protocol.Provider)) |provider| try cases.append(std.testing.allocator, .{ .name = @tagName(provider), .want = .reserved });
    for (cases.items) |case| {
        const name = served_connection.Name.parse(case.name).?;
        const refusal = addRefusal(connections.slice().len > 0 and connections.entries[0].name.eql(name), connections.isRetired(name), case.name);
        try std.testing.expectEqual(case.want, refusal);
        try std.testing.expectEqual(case.want == null, connections.admitsNew(name));
    }
}

pub fn inspectSavedConnections(init: std.process.Init, dir: []const u8, failure: *start_report.Failure) !SavedConnections {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const scratch = memory.allocator();
    const settings = try readSavedConnectionSettings(init, dir, scratch, failure);
    defer settings.deinit();
    var result: SavedConnections = .{};
    for (settings.retired_connections.entries, 0..) |name, i| {
        result.retired[i] = served_connection.Name.parse(name).?;
    }
    result.retired_len = settings.retired_connections.entries.len;
    for (settings.connections.entries) |*entry| {
        var row: SavedConnection = .{
            .name = entry.value.name,
            .label = .{},
            .revision = try entryRevision(scratch, .{ .object = entry.document }),
            .credential = .fromAccess(entry.value.access()),
        };
        try row.label.set(entry.value.label);
        result.entries[result.len] = row;
        result.len += 1;
    }
    return result;
}

pub const SavedCredentialKind = enum {
    keyless,
    key,
    sign_in,

    fn fromAccess(access: served_connection.Connection.Access) SavedCredentialKind {
        return switch (access) {
            .none => .keyless,
            .key => .key,
            .sign_in => .sign_in,
        };
    }
};

pub const SavedConnectionDetail = struct {
    name: served_connection.Name,
    label: []const u8,
    base_url: []const u8,
    request_path: ?protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes),
    catalog_provider: served_connection.CatalogProvider = .{},
    dialect: ?protocol.Codec,
    revision: SavedRevision,
    credential: SavedCredentialKind,

    pub fn deinit(self: *SavedConnectionDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.base_url);
        self.* = undefined;
    }
};

fn editableFormat(saved_entry: *const served_connection.Connection) ?served_connection.Endpoint {
    return if (saved_entry.assign.len == 0) saved_entry.only() else null;
}

pub fn inspectSavedConnection(init: std.process.Init, dir: []const u8, name: served_connection.Name, allocator: std.mem.Allocator, failure: *start_report.Failure) !?SavedConnectionDetail {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const scratch = memory.allocator();
    const settings = try readSavedConnectionSettings(init, dir, scratch, failure);
    defer settings.deinit();
    for (settings.connections.entries) |*entry| {
        if (!entry.value.name.eql(name)) continue;
        const revision = try entryRevision(scratch, .{ .object = entry.document });
        const format = editableFormat(&entry.value);
        const label = try allocator.dupe(u8, entry.value.label);
        errdefer allocator.free(label);
        return .{
            .name = name,
            .label = label,
            .request_path = if (entry.value.only()) |endpoint| try .from(endpoint.requestPath()) else null,
            .dialect = if (format) |endpoint| endpoint.dialect else null,
            .catalog_provider = try .from(entry.value.models.catalog_provider orelse ""),
            .base_url = try allocator.dupe(u8, entry.value.base_url),
            .revision = revision,
            .credential = .fromAccess(entry.value.access()),
        };
    }
    return null;
}

fn readSavedConnectionSettings(init: std.process.Init, dir: []const u8, scratch: std.mem.Allocator, failure: *start_report.Failure) !*hs.Settings {
    if (platform.resolveClientSelection(dir) == .mysql) return invalid(failure, "settings", "a local Host settings directory is required");
    const settings = try scratch.create(hs.Settings);
    settings.* = .{};
    errdefer settings.deinit();
    _ = try saved(init, scratch, dir, settings, failure);
    return settings;
}

pub const CredentialEdit = union(enum) {
    keyless,
    pasted_key: []const u8,
    file: []const u8,
    environment: []const u8,
    command: []const u8,
};

pub const ConnectionPatch = struct {
    label: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    credential: ?CredentialEdit = null,
    dialect: ?protocol.Codec = null,
    catalog_provider: union(enum) { keep, clear, set: []const u8 } = .keep,
};

const anthropic_preset = @embedFile("connection_presets/anthropic.json");

pub const ConnectionChange = union(enum) {
    key_login: struct { endpoint: EndpointEdit, key: ConnectionKey, publish: *const fn () bool },
    anthropic: []const u8,
    add: struct {
        label: []const u8,
        base_url: []const u8,
        credential: CredentialEdit,
        dialect: protocol.Codec,
        catalog_provider: ?[]const u8 = null,
    },
    edit: struct { expected: SavedRevision, patch: ConnectionPatch },
    remove: SavedRevision,
};

pub const PublicationCheck = struct {
    name: served_connection.Name,
    expected: union(enum) { entry: SavedRevision, retired },
    intended: ?Connection = null,
};

pub const ConnectionPublication = union(enum) {
    unchanged,
    committed: PublicationCheck,
    conflict: ?SavedRevision,
    reserved,
    unconfirmed: struct { check: PublicationCheck, cause: anyerror },
    failed: ConnectionFailure,
};

pub fn editSavedConnection(init: std.process.Init, dir: []const u8, name: served_connection.Name, change: ConnectionChange, failure: *start_report.Failure) !ConnectionPublication {
    return publishNamedConnection(init, dir, .{ .named = .{ .name = name, .change = change } }, failure, .{});
}

pub fn confirmSavedConnection(init: std.process.Init, dir: []const u8, check: PublicationCheck, failure: *start_report.Failure) !ConnectionPublication {
    return publishNamedConnection(init, dir, .{ .confirm = check }, failure, .{});
}

fn entryRevision(gpa: std.mem.Allocator, entry: std.json.Value) !SavedRevision {
    return connectionRevision(try encoded(gpa, entry));
}

fn connectionRevision(bytes: []const u8) SavedRevision {
    var revision: SavedRevision = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &revision, .{});
    return revision;
}

fn jsonValue(gpa: std.mem.Allocator, value: anytype, failure: *start_report.Failure) !std.json.Value {
    return parse(gpa, try std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false }), failure);
}

const ConnectionIntent = union(enum) {
    named: Named,
    replace: ?[]const u8,
    confirm: PublicationCheck,

    const Named = struct { name: served_connection.Name, change: ConnectionChange };
    const Files = struct { parent: enum { create, open, open_or_conflict }, key_name: ?[]const u8 };

    fn files(self: *const ConnectionIntent) Files {
        return switch (self.*) {
            .replace => .{ .parent = .create, .key_name = null },
            .confirm => |check| .{ .parent = if (check.intended != null) .open else .open_or_conflict, .key_name = null },
            .named => |*named| .{
                .parent = switch (named.change) {
                    .add, .anthropic, .key_login => .create,
                    .edit, .remove => .open_or_conflict,
                },
                .key_name = if (stagesKey(named.change)) named.name.slice() else null,
            },
        };
    }

    fn stagesKey(change: ConnectionChange) bool {
        const credential = switch (change) {
            .anthropic, .key_login => return true,
            .add => |add| add.credential,
            .edit => |edit| edit.patch.credential orelse return false,
            .remove => return false,
        };
        return credential == .pasted_key;
    }
};

fn allowPublication() bool {
    return true;
}

fn testOpenAiKey(base: []const u8, key: []const u8) ConnectionChange {
    return .{ .key_login = .{ .endpoint = .{ .base = base }, .key = .{ .provided = key }, .publish = allowPublication } };
}

test "a connection publication creates the settings directory only for a new entry, names a key file only when staging a key, and preserves vanished-directory handling on confirmation" {
    const name = served_connection.Name.parse("gateway").?;
    const revision: SavedRevision = @splat(7);
    const add = struct {
        fn of(credential: CredentialEdit) ConnectionChange {
            return .{ .add = .{ .label = "Gateway", .base_url = "https://example.test/v1", .credential = credential, .dialect = .@"open-responses/1" } };
        }
    }.of;
    const edit = struct {
        fn of(credential: ?CredentialEdit) ConnectionChange {
            return .{ .edit = .{ .expected = @splat(7), .patch = .{ .credential = credential } } };
        }
    }.of;
    const login = testOpenAiKey("https://example.test/v1", "sk");
    const Row = struct { intent: ConnectionIntent, parent: @FieldType(ConnectionIntent.Files, "parent"), key_name: ?[]const u8 };
    const rows = [_]Row{
        .{ .intent = .{ .named = .{ .name = openai_name, .change = login } }, .parent = .create, .key_name = "openai" },
        .{ .intent = .{ .replace = null }, .parent = .create, .key_name = null },
        .{ .intent = .{ .replace = "[]" }, .parent = .create, .key_name = null },
        .{ .intent = .{ .confirm = .{ .name = openai_name, .expected = .{ .entry = revision }, .intended = .{} } }, .parent = .open, .key_name = null },
        .{ .intent = .{ .confirm = .{ .name = name, .expected = .{ .entry = revision } } }, .parent = .open_or_conflict, .key_name = null },
        .{ .intent = .{ .confirm = .{ .name = name, .expected = .retired } }, .parent = .open_or_conflict, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = add(.{ .pasted_key = "sk" }) } }, .parent = .create, .key_name = "gateway" },
        .{ .intent = .{ .named = .{ .name = name, .change = add(.keyless) } }, .parent = .create, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = add(.{ .file = "/key" }) } }, .parent = .create, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = add(.{ .environment = "KEY" }) } }, .parent = .create, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = add(.{ .command = "pass" }) } }, .parent = .create, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = edit(.{ .pasted_key = "sk" }) } }, .parent = .open_or_conflict, .key_name = "gateway" },
        .{ .intent = .{ .named = .{ .name = name, .change = edit(.keyless) } }, .parent = .open_or_conflict, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = edit(null) } }, .parent = .open_or_conflict, .key_name = null },
        .{ .intent = .{ .named = .{ .name = name, .change = .{ .remove = revision } } }, .parent = .open_or_conflict, .key_name = null },
    };
    for (&rows) |*row| {
        const files = row.intent.files();
        try std.testing.expectEqual(row.parent, files.parent);
        if (row.key_name) |want| try std.testing.expectEqualStrings(want, files.key_name.?) else try std.testing.expectEqual(null, files.key_name);
    }
}

const ConnectionPlan = union(enum) {
    settled: ConnectionPublication,
    write: struct {
        document: std.json.Value,
        check: ?PublicationCheck,
        key: ?ConnectionKey = null,
        publish: ?*const fn () bool = null,
    },
};

fn connectionIndex(items: []const std.json.Value, name: []const u8) ?usize {
    for (items, 0..) |item, at| {
        if (item != .object) continue;
        const found = item.object.get("name") orelse continue;
        if (found == .string and std.mem.eql(u8, found.string, name)) return at;
    }
    return null;
}

fn replaceConnectionList(gpa: std.mem.Allocator, document: *std.json.Value, list: ?std.json.Value) !void {
    const remaining = if (list) |next| next.array.items else &.{};
    var reservations: ?std.json.Array = null;
    if (lookup(document.*, "connections")) |prior| {
        for (prior.array.items) |item| {
            const name = item.object.get("name").?.string;
            if (connectionIndex(remaining, name) != null) continue;
            if (reservations == null) reservations = if (lookup(document.*, "retiredConnections")) |saved_names|
                try saved_names.array.clone()
            else
                .init(gpa);
            try reservations.?.append(.{ .string = name });
        }
    }
    if (reservations) |retired| try put(gpa, document, "retiredConnections", .{ .array = retired });
    if (list) |next| try put(gpa, document, "connections", next) else remove(document, "connections");
}

fn planNamedConnection(gpa: std.mem.Allocator, document: *std.json.Value, settings: *const hs.Settings, intent: ConnectionIntent.Named, key_path: ?[]const u8, failure: *start_report.Failure) !ConnectionPlan {
    const name = intent.name.slice();
    const prior = lookup(document.*, "connections") orelse std.json.Value{ .array = .init(gpa) };
    const index = connectionIndex(prior.array.items, name);
    const revision = if (index) |i| try entryRevision(gpa, prior.array.items[i]) else null;
    const retired = settings.retired_connections.contains(name);
    const change = intent.change;
    switch (change) {
        .key_login => |login| {
            if (!intent.name.eql(openai_name) or retired) return .{ .settled = .reserved };
            if (login.key == .provided and !api_key.valid(login.key.provided)) return error.InvalidApiKey;
            const path = key_path orelse return error.UnsupportedHostConfiguration;
            const entry = try putOpenAiConnection(gpa, document, &settings.connections, login.endpoint, path, failure);
            const intended = Connection.from(try encoded(gpa, entry)) catch return invalid(failure, "connections", "the saved connection exceeds the connection byte bound");
            return .{ .write = .{
                .document = document.*,
                .check = .{ .name = intent.name, .expected = .{ .entry = connectionRevision(intended.entry.slice()) }, .intended = intended },
                .key = login.key,
                .publish = login.publish,
            } };
        },
        .add, .anthropic => {
            if (addRefusal(revision != null, retired, name)) |refusal| return .{ .settled = switch (refusal) {
                .conflict => .{ .conflict = revision },
                .reserved => .reserved,
            } };
        },
        .remove, .edit => {
            const expected = if (change == .remove) change.remove else change.edit.expected;
            if (revision == null or !std.mem.eql(u8, &expected, &revision.?)) return .{ .settled = .{ .conflict = revision } };
        },
    }
    var list: std.json.Value = .{ .array = try prior.array.clone() };
    var check: PublicationCheck = .{ .name = intent.name, .expected = .retired };
    var key: ?ConnectionKey = null;
    if (change == .remove) {
        _ = list.array.orderedRemove(index.?);
    } else if (change == .anthropic) {
        var entry = try parse(gpa, anthropic_preset, failure);
        try put(gpa, &entry, "name", .{ .string = try gpa.dupe(u8, name) });
        try put(gpa, &entry, "credential.source", try pastedKeySource(gpa, change.anthropic, key_path, failure));
        try list.array.append(entry);
        key = .{ .provided = change.anthropic };
        check.expected = .{ .entry = try entryRevision(gpa, entry) };
    } else {
        const patch: ConnectionPatch = if (change == .edit) change.edit.patch else .{
            .label = change.add.label,
            .base_url = change.add.base_url,
            .credential = change.add.credential,
            .dialect = change.add.dialect,
        };
        const entry = if (index) |i| edit: {
            const slot = &list.array.items[i];
            slot.object = try slot.object.clone(gpa);
            if (patch.dialect) |dialect| try putDialect(gpa, slot, &settings.connections.entries[i].value, dialect, failure);
            if (patch.catalog_provider != .keep) {
                const models = slot.object.getPtr("models").?;
                models.object = try models.object.clone(gpa);
                if (patch.catalog_provider == .clear) {
                    remove(models, "catalog_provider");
                } else try put(gpa, models, "catalog_provider", .{ .string = patch.catalog_provider.set });
            }
            break :edit slot;
        } else add: {
            try list.array.append(try jsonValue(gpa, .{
                .name = name,
                .formats = .{.{ .family = @tagName(served_connection.codecFamily(patch.dialect.?)), .dialect = @tagName(patch.dialect.?), .web_search = false }},
                .headers = &[_]std.json.Value{},
                .refusals = &[_]std.json.Value{},
                .assign = &[_]std.json.Value{},
                .models = .{
                    .list = switch (served_connection.codecFamily(patch.dialect.?)) {
                        .responses, .chat_completions => "openai",
                        .messages => "anthropic",
                    },
                    .catalog_provider = change.add.catalog_provider,
                },
            }, failure));
            break :add &list.array.items[list.array.items.len - 1];
        };
        if (patch.label) |label| try put(gpa, entry, "label", .{ .string = label });
        if (patch.base_url) |url| try put(gpa, entry, "base_url", .{ .string = url });
        if (patch.credential) |credential| {
            try put(gpa, entry, "credential", try savedCredentialValue(gpa, credential, savedKeyPlacement(settings, name), key_path, failure));
            if (credential == .pasted_key) key = .{ .provided = credential.pasted_key };
        }
        const next = try entryRevision(gpa, entry.*);
        if (key == null and revision != null and std.mem.eql(u8, &next, &revision.?)) return .{ .settled = .unchanged };
        check.expected = .{ .entry = next };
    }
    try replaceConnectionList(gpa, document, list);
    return .{ .write = .{ .document = document.*, .check = check, .key = key } };
}

fn putDialect(gpa: std.mem.Allocator, entry: *std.json.Value, prior: *const served_connection.Connection, dialect: protocol.Codec, failure: *start_report.Failure) !void {
    const editable = editableFormat(prior) orelse return invalid(failure, "formats", "edit multiple formats or assignment rules in Host settings");
    if (editable.family != served_connection.codecFamily(dialect))
        return invalid(failure, "formats", "a request format changes only within its family; add a new connection for another");
    var format: std.json.Value = .{ .object = try entry.object.get("formats").?.array.items[0].object.clone(gpa) };
    try put(gpa, &format, "dialect", .{ .string = @tagName(dialect) });
    var list: std.json.Array = .init(gpa);
    try list.append(format);
    try put(gpa, entry, "formats", .{ .array = list });
}

const check_worker = @import("connection_check_worker.zig");
const draft_scope = @import("draft_check_scope.zig");

pub const DraftConnection = struct {
    input: check_worker.Candidate,
    credential_env_name: ?[]const u8,
};

const NamedCandidate = struct {
    settings: *hs.Settings,
    entry: *const served_connection.Connections.Entry,
    key: []const u8,

    fn caFile(self: NamedCandidate) ?[]const u8 {
        return if (self.settings.network.ca_file) |*ca| ca.slice() else null;
    }

    fn firstModel(self: NamedCandidate, init: std.process.Init, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) !protocol.Bounded(protocol.max_model_bytes) {
        var connected: providers.Connected = .{ .allocator = init.gpa };
        defer connected.wipe();
        var failure: start_report.Failure = undefined;
        const entry = &self.entry.value;
        try resolveConnection(init, self.settings, entry, &connected, &failure, .{ .serving = .{ .deadline = deadline, .cancel = cancel } }, self.key);
        const served = connected.served(entry) orelse return error.SettingsInvalid;
        return @import("connection_check.zig").firstListedModel(init.gpa, init.io, &served, self.caFile(), deadline, cancel);
    }
};

fn prepareNamedCandidate(init: std.process.Init, scratch: std.mem.Allocator, dir: []const u8, name: served_connection.Name, change: ConnectionChange, failure: *start_report.Failure) !NamedCandidate {
    if (change == .remove) return invalid(failure, "connections", "Remove has no draft to test");
    if (!std.fs.path.isAbsolute(dir) or platform.resolveClientSelection(dir) != .directory) return error.UnsupportedHostConfiguration;
    const settings = try scratch.create(hs.Settings);
    settings.* = .{};
    errdefer settings.deinit();
    const current = try saved(init, scratch, dir, settings, failure);
    if (settings.store != .sqlite) return error.UnsupportedHostConfiguration;
    var document: std.json.Value = .{ .object = try current.object.clone(scratch) };
    const plan = try planNamedConnection(scratch, &document, settings, .{ .name = name, .change = change }, null, failure);
    const key = switch (plan) {
        .settled => |settled| switch (settled) {
            .unchanged => "",
            .conflict => return error.ConnectionSuperseded,
            .reserved => return invalid(failure, "connections", "that connection name is reserved"),
            else => unreachable,
        },
        .write => |write| written: {
            _ = try encodeSaved(init, scratch, write.document, settings, failure);
            break :written if (write.key) |secret| secret.provided else "";
        },
    };
    try detachedPaths(settings, failure);
    try hs.checkServedConnections(settings, failure);
    const entry = for (settings.connections.entries) |*candidate| {
        if (candidate.value.name.eql(name)) break candidate;
    } else unreachable;
    return .{ .settings = settings, .entry = entry, .key = key };
}

pub fn prepareDraftConnection(init: std.process.Init, scratch: std.mem.Allocator, dir: []const u8, name: served_connection.Name, change: ConnectionChange, failure: *start_report.Failure) !DraftConnection {
    const prepared = try prepareNamedCandidate(init, scratch, dir, name, change, failure);
    defer prepared.settings.deinit();
    var candidate_entries: std.json.Array = .init(scratch);
    try candidate_entries.append(.{ .object = prepared.entry.document });
    var candidate: std.json.Value = .{ .object = .{} };
    try put(scratch, &candidate, "connections", .{ .array = candidate_entries });
    if (prepared.caFile()) |ca| try put(scratch, &candidate, "network.caFile", .{ .string = ca });
    const payload = try encoded(scratch, candidate);
    var saved_variable: [credential_location.max_variable_bytes]u8 = undefined;
    const variable = try draft_scope.credentialVariable(prepared.entry.value.access(), prepared.key.len != 0, credential_location.connectionKeyVariable(name.slice(), &saved_variable));
    return .{
        .input = .{ .document = payload, .pasted_key = prepared.key },
        .credential_env_name = if (variable) |named| try scratch.dupe(u8, named) else null,
    };
}

pub fn discoverAnthropic(init: std.process.Init, dir: []const u8, name: served_connection.Name, key: []const u8, cancel: *const std.atomic.Value(bool)) !protocol.Bounded(protocol.max_model_bytes) {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer arena.deinit();
    var failure: start_report.Failure = undefined;
    const prepared = try prepareNamedCandidate(init, arena.allocator(), dir, name, .{ .anthropic = key }, &failure);
    defer prepared.settings.deinit();
    const deadline: std.Io.Clock.Timestamp = .fromNow(init.io, .{ .raw = .fromSeconds(20), .clock = .awake });
    return prepared.firstModel(init, deadline, cancel);
}

pub fn runDraftConnectionCheck(init: std.process.Init) !void {
    return check_worker.run(init, evaluateDraftConnection);
}

fn evaluateDraftConnection(init: std.process.Init, payload: check_worker.Candidate, deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool)) check_worker.Outcome {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    const gpa = wiping.allocator();
    const settings = gpa.create(hs.Settings) catch return .invalid;
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    hs.apply(settings, gpa, payload.document, .file, checks, &failure) catch return .invalid;
    detachedPaths(settings, &failure) catch return .invalid;
    hs.checkServedConnections(settings, &failure) catch return .invalid;
    if (settings.connections.entries.len != 1) return .invalid;
    const entry = &settings.connections.entries[0].value;
    const pasted = (draft_scope.admitCandidate(entry.access(), payload.pasted_key) orelse return .invalid).pasted;
    var connected: providers.Connected = .{ .allocator = init.gpa };
    defer connected.wipe();
    resolveConnection(init, settings, entry, &connected, &failure, .{ .serving = .{ .deadline = deadline, .cancel = cancel } }, pasted) catch return .credential_unavailable;
    const served = connected.served(entry) orelse return .invalid;
    const ca_file = if (settings.network.ca_file) |*ca| ca.slice() else null;
    const observed = @import("connection_check.zig").probe(init.gpa, init.io, &served, ca_file, deadline, cancel) catch return .credential_unavailable;
    return .{ .observed = observed };
}

fn savedKeyPlacement(settings: *const hs.Settings, name: []const u8) served_connection.Key.Placement {
    for (settings.connections.entries) |*entry| {
        if (std.mem.eql(u8, entry.value.name.slice(), name)) return entry.value.keyPlacement();
    }
    return .bearer;
}

fn fileKeySource(gpa: std.mem.Allocator, path: []const u8, failure: *start_report.Failure) !std.json.Value {
    return jsonValue(gpa, .{ .kind = "file", .path = path }, failure);
}

fn pastedKeySource(gpa: std.mem.Allocator, key: []const u8, key_path: ?[]const u8, failure: *start_report.Failure) !std.json.Value {
    if (!api_key.valid(key)) return error.InvalidApiKey;
    if (key_path) |path| return fileKeySource(gpa, path, failure);
    return jsonValue(gpa, .{ .kind = "saved" }, failure);
}

fn savedCredentialValue(gpa: std.mem.Allocator, credential: CredentialEdit, placement: served_connection.Key.Placement, key_path: ?[]const u8, failure: *start_report.Failure) !std.json.Value {
    if (credential == .keyless) return jsonValue(gpa, .{ .kind = "none" }, failure);
    const source = switch (credential) {
        .keyless => unreachable,
        .pasted_key => |key| try pastedKeySource(gpa, key, key_path, failure),
        .file => |path| try fileKeySource(gpa, path, failure),
        .environment => |env| try jsonValue(gpa, .{ .kind = "env", .name = env }, failure),
        .command => |command| try jsonValue(gpa, .{ .kind = "command", .command = command }, failure),
    };
    return jsonValue(gpa, .{ .kind = "key", .placement = @tagName(placement), .source = source }, failure);
}

const ConnectionTransaction = struct {
    init: std.process.Init,
    gpa: std.mem.Allocator,
    dir: []const u8,
    directory: std.Io.Dir,
    key_path: KeyPath = .{},
    intent: ConnectionIntent,
    failure: *start_report.Failure,
    fault: ConnectionFault,
    outcome: ?ConnectionPublication = null,
    staged: bool = false,

    fn apply(ctx: *@This(), current: ?[]const u8) !?[]const u8 {
        const settings = try ctx.init.gpa.create(hs.Settings);
        defer ctx.init.gpa.destroy(settings);
        settings.* = .{};
        defer settings.deinit();
        var document: std.json.Value = .{ .object = .{} };
        if (current) |bytes| {
            try hs.apply(settings, ctx.init.gpa, bytes, .file, checks, ctx.failure);
            document = try parse(ctx.gpa, bytes, ctx.failure);
        }
        var next: std.json.Value = .{ .object = try document.object.clone(ctx.gpa) };
        const plan: ConnectionPlan = switch (ctx.intent) {
            .confirm => |check| return ctx.confirm(settings, document, current, check),
            .named => |named| try planNamedConnection(ctx.gpa, &next, settings, named, ctx.key_path.slice(), ctx.failure),
            .replace => |value| replace: {
                const list = if (value) |given| list: {
                    try input(ctx.init, settings, "connections", given, ctx.failure);
                    break :list lookup(try complete(ctx.gpa, settings, ctx.failure), "connections") orelse
                        return invalid(ctx.failure, "settings", "assignment did not produce a setting");
                } else null;
                try replaceConnectionList(ctx.gpa, &next, list);
                break :replace .{ .write = .{ .document = next, .check = null } };
            },
        };
        switch (plan) {
            .settled => |outcome| ctx.outcome = outcome,
            .write => |write| {
                if (write.publish != null) try checkStart(ctx.init, .{ .dir = ctx.dir }, ctx.failure);
                const key_bytes = if (write.key) |key| switch (key) {
                    .provided => |bytes| bytes,
                    .existing => |source| try ctx.existingKey(settings, document, source, (try write.check.?.intended.?.identity(ctx.gpa)).endpoint),
                } else null;
                const bytes = try encodeSaved(ctx.init, ctx.gpa, write.document, settings, ctx.failure);
                try hs.checkServedConnections(settings, ctx.failure);
                if (key_bytes) |secret| {
                    const path = ctx.key_path.slice();
                    if (write.publish) |publish| {
                        if (std.Io.Dir.cwd().statFile(ctx.init.io, path, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| switch (err) {
                            error.FileNotFound => {},
                            else => return err,
                        }
                        if (!publish()) return error.LoginInterrupted;
                    }
                    if (!try api_key.create(path, secret, &ctx.staged, ctx.fault.key)) return error.PathAlreadyExists;
                }
                if (write.check) |check| ctx.outcome = .{ .committed = check };
                return bytes;
            },
        }
        return null;
    }

    fn confirm(ctx: *@This(), settings: *const hs.Settings, document: std.json.Value, current: ?[]const u8, check: PublicationCheck) !?[]const u8 {
        const name = check.name.slice();
        const entries: []const std.json.Value = if (lookup(document, "connections")) |list| list.array.items else &.{};
        const revision = if (connectionIndex(entries, name)) |i| try entryRevision(ctx.gpa, entries[i]) else null;
        const matches = if (check.intended) |*pair| try matchesOpenAiConnection(ctx.init, settings, try pair.identity(ctx.gpa)) else switch (check.expected) {
            .entry => |want| revision != null and std.mem.eql(u8, &want, &revision.?),
            .retired => revision == null and settings.retired_connections.contains(name),
        };
        if (!matches) {
            ctx.outcome = .{ .conflict = revision };
            return null;
        }
        ctx.outcome = .{ .committed = check };
        if (check.intended != null) return current;
        private_file.syncDirectory(ctx.directory) catch |cause| {
            ctx.outcome = .{ .unconfirmed = .{ .check = check, .cause = cause } };
        };
        return null;
    }

    fn existingKey(ctx: *@This(), settings: *hs.Settings, document: std.json.Value, source: *const ConnectionInfo, endpoint: []const u8) ![]const u8 {
        const automatic = !document.object.contains("providers");
        var served: hs.ProviderEntry(.api_key) = .{};
        defer served.key.bytes.wipe();
        if (try servedOpenAi(settings, &served)) |connection| {
            try setOpenAiSource(ctx.init, connection, &served);
            try matchConnectionSource(ctx.init, source, endpoint, &served);
            try resolve(ctx.init, &served.key);
            if (!api_key.valid(served.key.value())) return error.ApiKeyMissing;
            return ctx.gpa.dupe(u8, served.key.value());
        }
        if (automatic) {
            try matchConnectionSource(ctx.init, source, endpoint, &served);
            try defaultProviders(ctx.init, settings, ctx.failure);
        } else {
            const entry = if (settings.providers.entries.openai) |*entry| entry else return error.ConnectionSuperseded;
            try matchConnectionSource(ctx.init, source, endpoint, entry);
        }
        try resolveProviders(ctx.init, settings, ctx.failure);
        const entry = settings.providers.entries.openai orelse return error.ApiKeyMissing;
        if (!api_key.valid(entry.key.value())) return error.ApiKeyMissing;
        return ctx.gpa.dupe(u8, entry.key.value());
    }
};

fn publishConnectionChange(init: std.process.Init, dir: []const u8, intent: ConnectionIntent, failure: *start_report.Failure, fault: ConnectionFault) !?ConnectionPublication {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const target = try savedPath(init, gpa, dir);
    const parent = std.fs.path.dirname(target).?;
    const open: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    const files = intent.files();
    var directory = switch (files.parent) {
        .create => try std.Io.Dir.cwd().createDirPathOpen(init.io, parent, .{ .permissions = .fromMode(0o700), .open_options = open }),
        .open => try std.Io.Dir.cwd().openDir(init.io, parent, open),
        .open_or_conflict => std.Io.Dir.cwd().openDir(init.io, parent, open) catch |err| switch (err) {
            error.FileNotFound => return .{ .conflict = null },
            else => return err,
        },
    };
    defer directory.close(init.io);
    var ctx: ConnectionTransaction = .{ .init = init, .gpa = gpa, .dir = dir, .directory = directory, .intent = intent, .failure = failure, .fault = fault };
    if (files.key_name) |name| try ctx.key_path.set(try newConnectionKeyPath(init, gpa, parent, name));
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    const publication = private_file.edit(init.io, target, buffer, &ctx, ConnectionTransaction.apply, fault.document) catch |cause| {
        if (!ctx.staged) return cause;
        discardStagedKey(init, directory, ctx.key_path.slice(), fault) catch |cleanup| {
            return .{ .failed = .{ .cause = cause, .cleanup = .{ .cause = cleanup, .key_file = ctx.key_path } } };
        };
        if (intent.named.change != .key_login) return cause;
        return .{ .failed = .{ .cause = cause } };
    };
    if (publication == .unconfirmed) {
        const outcome = ctx.outcome orelse return publication.unconfirmed;
        return .{ .unconfirmed = .{ .check = outcome.committed, .cause = publication.unconfirmed } };
    }
    return ctx.outcome;
}

fn publishNamedConnection(init: std.process.Init, dir: []const u8, intent: ConnectionIntent, failure: *start_report.Failure, fault: ConnectionFault) !ConnectionPublication {
    if (platform.resolveClientSelection(dir) == .mysql) return invalid(failure, "settings", "a local Host settings directory is required");
    return (try publishConnectionChange(init, dir, intent, failure, fault)).?;
}

const openai_name = @import("provider_route.zig").nameOf(.openai);
pub const openai_base = @import("provider_name.zig").api_base;
pub const openai_endpoint = @import("provider_name.zig").api_endpoint;
pub const default_responses_path = served_connection.Family.responses.defaultPath();
pub const EndpointEdit = union(enum) {
    builtin,
    url: []const u8,
    base: []const u8,

    fn keepsSettings(self: EndpointEdit, connection: *const served_connection.Connection) !bool {
        var buffer: [providers.Connected.max_url_bytes]u8 = undefined;
        const url = try responsesUrl(connection, &buffer) orelse return false;
        return self != .builtin or std.mem.eql(u8, url, openai_endpoint);
    }

    fn newEndpoint(self: EndpointEdit, gpa: std.mem.Allocator) !SplitEndpoint {
        return switch (self) {
            .builtin => .{ .base = openai_base },
            .url => |endpoint| blk: {
                try @import("endpoint_value.zig").validateEndpointUrl(endpoint);
                break :blk splitEndpoint(endpoint);
            },
            .base => |base| .{ .base = try validatedBase(gpa, base, default_responses_path) },
        };
    }
};

pub fn validatedBase(gpa: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    const endpoint = try @import("endpoint_value.zig").endpointUnder(gpa, base, path, .refused);
    defer gpa.free(endpoint);
    return std.mem.trimEnd(u8, base, "/");
}

pub const ConnectionKey = union(enum) { provided: []const u8, existing: *const ConnectionInfo };
pub const KeyPath = protocol.Bounded(hs.max_path_bytes);
pub const Connection = struct {
    entry: protocol.Bounded(served_connection.max_document_bytes) = .{},

    const Identity = struct { endpoint: []const u8, key_file: []const u8 };

    fn from(bytes: []const u8) !Connection {
        var connection: Connection = .{};
        try connection.entry.set(bytes);
        return connection;
    }

    pub fn identity(self: *const Connection, arena: std.mem.Allocator) !Identity {
        const value = switch (try served_connection.parse(arena, self.entry.slice(), checks.host_field)) {
            .ok => |value| value,
            .refused => return error.SettingsInvalid,
        };
        const responses = value.endpointFor(.responses) orelse return error.ConnectionUnserved;
        return .{
            .endpoint = try @import("endpoint_value.zig").endpointUnder(arena, value.base_url, responses.requestPath(), .refused),
            .key_file = value.credential.key.source.file,
        };
    }

    pub fn forTest(endpoint: []const u8, key_file: []const u8) !Connection {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        return from(try openAiConnectionText(arena.allocator(), splitEndpoint(endpoint), key_file));
    }
};
pub const ConnectionFailure = struct {
    cause: anyerror,
    cleanup: ?struct { cause: anyerror, key_file: KeyPath } = null,

    pub fn writeReport(self: *const ConnectionFailure, writer: *std.Io.Writer) !void {
        try writer.print("Connection not saved ({s})", .{@errorName(self.cause)});
        if (self.cleanup) |*cleanup| {
            try writer.print("; private key cleanup unconfirmed ({s}). Remove the unreferenced staged key with: rm -f -- ", .{@errorName(cleanup.cause)});
            try @import("TerminalText.zig").writeShellWord(writer, cleanup.key_file.slice());
        }
        try writer.writeByte('\n');
    }
};

const ConnectionFault = struct { key: ?private_file.Fault = null, document: ?private_file.Fault = null, cleanup: ?anyerror = null, cleanup_sync: ?anyerror = null };

fn discardStagedKey(init: std.process.Init, directory: std.Io.Dir, path: []const u8, fault: ConnectionFault) !void {
    if (fault.cleanup) |cause| return cause;
    std.Io.Dir.cwd().deleteFile(init.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (fault.cleanup_sync) |cause| return cause;
    try private_file.syncDirectory(directory);
}

fn openAiConnectionText(gpa: std.mem.Allocator, split: SplitEndpoint, key_file: []const u8) ![]const u8 {
    var path_field: std.Io.Writer.Allocating = .init(gpa);
    defer path_field.deinit();
    if (split.path) |path| try path_field.writer.print(",\"path\":{f}", .{std.json.fmt(path, .{})});
    return std.fmt.allocPrint(gpa, "{{\"name\":\"openai\",\"label\":\"OpenAI\",\"base_url\":{f},\"credential\":{{\"kind\":\"key\",\"source\":{{\"kind\":\"file\",\"path\":{f}}},\"placement\":\"bearer\"}},\"headers\":[],\"refusals\":[],\"formats\":[{{\"family\":\"responses\",\"dialect\":\"openai-responses/2\"{s},\"web_search\":true}}],\"assign\":[],\"models\":{{\"list\":\"openai\"}}}}", .{ std.json.fmt(split.base, .{}), std.json.fmt(key_file, .{}), path_field.written() });
}

const SplitEndpoint = struct { base: []const u8, path: ?[]const u8 = null };

fn splitEndpoint(endpoint: []const u8) SplitEndpoint {
    if (std.mem.endsWith(u8, endpoint, "/responses")) return .{ .base = endpoint[0 .. endpoint.len - "/responses".len], .path = null };
    const authority = (std.mem.indexOf(u8, endpoint, "://") orelse return .{ .base = endpoint, .path = null }) + 3;
    const slash = std.mem.indexOfScalarPos(u8, endpoint, authority, '/') orelse return .{ .base = endpoint, .path = "/" };
    return .{ .base = endpoint[0..slash], .path = endpoint[slash..] };
}

test "a saved sign-in endpoint resolves back to exactly the admitted URL" {
    const cases = [_][]const u8{ "https://api.openai.com/v1/responses", "https://gateway.example/custom", "https://gateway.example/v2/chat/run", "https://gateway.example:8443/responses" };
    for (cases) |endpoint| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const document = try openAiConnectionText(arena.allocator(), splitEndpoint(endpoint), "/keys/openai.key");
        const NoHostField = struct {
            fn none(_: []const u8) bool {
                return false;
            }
        };
        const parsed = switch (try served_connection.parse(arena.allocator(), document, NoHostField.none)) {
            .ok => |value| value,
            .refused => |found| {
                std.debug.print("{s}: refused {s} {s}\n", .{ endpoint, found.field, @tagName(found.reason) });
                return error.TestUnexpectedResult;
            },
        };
        var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
        const resolved = try served_connection.resolveEndpoint(&parsed, parsed.only().?, &url_buffer);
        try std.testing.expectEqualStrings(endpoint, resolved.url);
    }
}

fn responsesUrl(connection: *const served_connection.Connection, buffer: []u8) !?[]const u8 {
    const responses = connection.endpointFor(.responses) orelse return null;
    return (try served_connection.resolveEndpoint(connection, responses, buffer)).url;
}

fn putOpenAiConnection(gpa: std.mem.Allocator, document: *std.json.Value, saved_connections: *const served_connection.Connections, edit: EndpointEdit, key_file: []const u8, failure: *start_report.Failure) !std.json.Value {
    var list: std.json.Value = .{ .array = if (lookup(document.*, "connections")) |existing| try existing.array.clone() else .init(gpa) };
    const index = connectionIndex(list.array.items, "openai");
    if (index != null and edit == .url) return error.ConnectionSuperseded;
    const retained = if (index) |i| try edit.keepsSettings(&saved_connections.entries[i].value) else false;
    if (retained) {
        const i = index.?;
        const saved_entry = &saved_connections.entries[i].value;
        const entry = &list.array.items[i];
        entry.object = try entry.object.clone(gpa);
        if (edit == .base) {
            const base = try validatedBase(gpa, edit.base, saved_entry.endpointFor(.responses).?.requestPath());
            try put(gpa, entry, "base_url", .{ .string = base });
        }
        if (saved_entry.credential == .key) {
            const credential = entry.object.getPtr("credential").?;
            credential.object = try credential.object.clone(gpa);
            try put(gpa, credential, "source", try fileKeySource(gpa, key_file, failure));
        } else {
            try put(gpa, entry, "credential", try savedCredentialValue(gpa, .{ .file = key_file }, .bearer, null, failure));
            if (saved_entry.models.list == .chatgpt_plan) {
                const models = entry.object.getPtr("models").?;
                models.object = try models.object.clone(gpa);
                try put(gpa, models, "list", .{ .string = "openai" });
            }
        }
    } else {
        const endpoint = try edit.newEndpoint(gpa);
        const standard = try parse(gpa, try openAiConnectionText(gpa, endpoint, key_file), failure);
        if (index) |i| list.array.items[i] = standard else try list.array.append(standard);
    }
    try put(gpa, document, "connections", list);
    return list.array.items[index orelse list.array.items.len - 1];
}

pub fn connectionAssignment(init: std.process.Init, gpa: std.mem.Allocator, dir: []const u8, connection: *const Connection) ![]const u8 {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    const document = try saved(init, gpa, dir, settings, &failure);
    var list = lookup(document, "connections") orelse std.json.Value{ .array = .init(gpa) };
    const entry = try parse(gpa, connection.entry.slice(), &failure);
    if (connectionIndex(list.array.items, "openai")) |i| {
        list.array.items[i] = entry;
    } else try list.array.append(entry);
    return std.fmt.allocPrint(gpa, "connections={s}", .{try encoded(gpa, list)});
}

fn matchesOpenAiConnection(init: std.process.Init, settings: *const hs.Settings, connection: Connection.Identity) !bool {
    var entry: hs.ProviderEntry(.api_key) = .{};
    const saved_connection = try servedOpenAi(settings, &entry) orelse return false;
    try setOpenAiSource(init, saved_connection, &entry);
    const endpoint = if (entry.endpoint) |*value| value.slice() else openai_endpoint;
    return entry.key.source == .file and !entry.unauthenticated.value and
        std.mem.eql(u8, endpoint, connection.endpoint) and
        std.mem.eql(u8, entry.key.source.file.slice(), connection.key_file);
}

pub const ConnectionInfo = struct {
    response_path_start: ?usize = null,
    endpoint: protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes) = .{},
    readiness: @import("provider_selection.zig").Readiness = .missing,
    key_source: ?@FieldType(hs.Secret(.provider_saved), "source") = null,
    unauthenticated: bool = false,
    pub fn savedBase(self: *const @This()) ?[]const u8 {
        const end = self.response_path_start orelse return null;
        return self.endpoint.slice()[0..end];
    }
    pub fn initialBase(self: *const @This()) []const u8 {
        if (self.savedBase()) |base| return base;
        const split = splitEndpoint(self.endpoint.slice());
        return if (split.path == null) split.base else self.endpoint.slice();
    }
    pub fn responsesPath(self: *const @This()) []const u8 {
        const start = self.response_path_start orelse return default_responses_path;
        return self.endpoint.slice()[start..];
    }
    pub fn reusable(self: *const @This()) bool {
        return self.readiness.usable() and !self.unauthenticated and self.key_source != null;
    }
    pub fn servedKey(self: *const @This()) @FieldType(@This(), "key_source") {
        return if (self.unauthenticated) null else self.key_source;
    }
    pub fn custom(self: *const @This()) bool {
        return !std.mem.eql(u8, self.endpoint.slice(), openai_endpoint);
    }
};

fn servedOpenAi(settings: *const hs.Settings, entry: *hs.ProviderEntry(.api_key)) !?*const served_connection.Connection {
    for (settings.connections.entries) |*item| {
        const served = &item.value;
        if (!std.mem.eql(u8, served.name.slice(), "openai")) continue;
        var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
        const url = (responsesUrl(served, &url_buffer) catch return error.ConnectionUnserved) orelse return error.ConnectionUnserved;
        entry.endpoint = .{};
        try entry.endpoint.?.text.set(url);
        return served;
    }
    return null;
}

fn setOpenAiSource(init: std.process.Init, served: *const served_connection.Connection, entry: *hs.ProviderEntry(.api_key)) !void {
    if (std.meta.activeTag(served.access()) == .none) {
        entry.unauthenticated.value = true;
        return;
    }
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    switch (try connectionKeySource(init, served.name.slice(), served.access(), &path_buffer)) {
        .file => |path| try entry.key.useFile(path),
        .env => |name| {
            entry.key.source = .{ .env = .{} };
            try entry.key.source.env.set(name);
        },
    }
}

fn matchConnectionSource(init: std.process.Init, expected: *const ConnectionInfo, endpoint: []const u8, entry: *hs.ProviderEntry(.api_key)) !void {
    const current_endpoint = if (entry.endpoint) |*value| value.slice() else openai_endpoint;
    if (!expected.reusable() or entry.unauthenticated.value or !std.mem.eql(u8, expected.endpoint.slice(), endpoint) or !std.mem.eql(u8, current_endpoint, endpoint)) return error.ConnectionSuperseded;
    try defaultKeySource(init, &entry.key);
    const source = expected.key_source.?;
    if (std.meta.activeTag(source) != std.meta.activeTag(entry.key.source)) return error.ConnectionSuperseded;
    const same = switch (source) {
        .file => |*file| std.mem.eql(u8, file.slice(), entry.key.source.file.slice()),
        .env => |*name| std.mem.eql(u8, name.slice(), entry.key.source.env.slice()),
        .default, .literal => false,
    };
    if (!same) return error.ConnectionSuperseded;
}

fn defaultKeySource(init: std.process.Init, key: *hs.Secret(.provider_saved)) !void {
    if (key.source != .default) return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = credential_location.default(init.environ_map, .openai, &path_buffer) catch |err| return if (err == error.HomeRequired) error.HomeUnavailable else err;
    try key.useFile(path);
}

pub fn inspectConnections(init: std.process.Init, dir: []const u8, readiness: *provider_selection.Readinesses) !void {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var problem: cli_args.Refusal = undefined;
    const parsed = try cli_args.Command.host_serve.definition().parse(&.{}, init.arena.allocator(), &problem);
    var failure: start_report.Failure = undefined;
    try fillAt(init, &parsed, dir, settings, &failure);
    for (@import("provider_route.zig").built_in_names) |name| {
        if (settings.retired_connections.contains(name.slice())) readiness.set(name, .missing);
    }
    for (settings.connections.entries) |*entry| {
        const served = &entry.value;
        readiness.set(served.name, connectionReadiness(init, served));
    }
}

fn connectionReadiness(init: std.process.Init, served: *const served_connection.Connection) provider_selection.Readiness {
    const access = served.access();
    switch (access) {
        .none => return .configured,
        .sign_in => {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = credential_location.connectionCredentialFile(init.environ_map, served.name.slice(), &path_buffer) catch return .credential_error;
            const status = codex_auth.localStatus(path, codex_auth.nowSeconds(init.io)) catch return .credential_error;
            return switch (status) {
                .missing => .missing,
                .configured => .configured,
                .renewal_due => .renewal_due,
                .refresh_required => .refresh_required,
            };
        },
        .key => |source| if (source == .command) return .deferred_command,
    }
    var key_buffer: [api_key.max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buffer);
    _ = loadConnectionKey(init, served.name.slice(), access, &key_buffer) catch |err| return if (err == error.ApiKeyMissing) .missing else .credential_error;
    return .configured;
}

pub fn formStart(init: ?std.process.Init, dir: []const u8) !ConnectionInfo {
    const host = init orelse return defaultConnection();
    if (dir.len == 0) return defaultConnection();
    return inspectConnection(host, dir);
}

fn defaultConnection() !ConnectionInfo {
    var info: ConnectionInfo = .{};
    try info.endpoint.set(openai_endpoint);
    return info;
}

pub fn inspectConnection(init: std.process.Init, dir: []const u8) !ConnectionInfo {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var problem: cli_args.Refusal = undefined;
    const parsed = try cli_args.Command.host_serve.definition().parse(&.{}, init.arena.allocator(), &problem);
    var failure: start_report.Failure = undefined;
    try fillAt(init, &parsed, dir, settings, &failure);
    var result: ConnectionInfo = .{};
    var served: hs.ProviderEntry(.api_key) = .{};
    const named = servedOpenAi(settings, &served) catch {
        result.readiness = .credential_error;
        return result;
    };
    const entry = if (named != null) &served else if (settings.providers.entries.openai) |*value| value else {
        try result.endpoint.set(openai_endpoint);
        return result;
    };
    try result.endpoint.set(if (entry.endpoint) |*value| value.slice() else openai_endpoint);
    if (named) |connection| {
        result.response_path_start = std.mem.trimEnd(u8, connection.base_url, "/").len;
        setOpenAiSource(init, connection, entry) catch |err| {
            if (err == error.OutOfMemory) return err;
            result.readiness = .credential_error;
            return result;
        };
    }
    result.unauthenticated = entry.unauthenticated.value;
    if (entry.unauthenticated.value) {
        result.readiness = .configured;
        return result;
    }
    try defaultKeySource(init, &entry.key);
    result.key_source = entry.key.source;
    resolve(init, &entry.key) catch |err| {
        result.readiness = if (err == error.ApiKeyMissing) .missing else if (err == error.OutOfMemory) return err else .credential_error;
        return result;
    };
    result.readiness = .configured;
    return result;
}

pub fn showSaved(init: std.process.Init, dir: []const u8, out: *std.Io.Writer, failure: *start_report.Failure) !void {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const document = try saved(init, memory.allocator(), dir, settings, failure);
    if (!document.object.contains("providers")) {
        try defaultProviders(init, settings, failure);
        suppressRetiredProviders(settings);
    }
    try hs.write(settings, out);
    try out.writeByte('\n');
}

pub fn listPaths(out: *std.Io.Writer) !void {
    for (hs.leaves) |leaf| try out.print("{s}\t{s}\t{s}\t{s}\n", .{ leaf.pattern, leaf.kind, leaf.default, leaf.doc });
}

const AutomaticBuffer = [std.enums.values(protocol.Provider).len]protocol.Provider;

fn automaticProviders(init: std.process.Init, buffer: *AutomaticBuffer) []const protocol.Provider {
    var count: usize = 0;
    inline for (std.enums.values(protocol.Provider)) |provider| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const usable = switch (comptime provider.facts().credential) {
            .sign_in => if (comptime provider.facts().model_list == .catalog) true else usable: {
                const path = credential_location.default(init.environ_map, provider, &path_buffer) catch break :usable false;
                const status = codex_auth.localStatus(path, codex_auth.nowSeconds(init.io)) catch break :usable false;
                break :usable status == .configured or status == .renewal_due;
            },
            .api_key => usable: {
                const path = credential_location.default(init.environ_map, .openai, &path_buffer) catch break :usable false;
                break :usable api_key.present(path) catch false;
            },
        };
        if (usable) {
            buffer[count] = provider;
            count += 1;
        }
    }
    return buffer[0..count];
}

fn defaultProviders(init: std.process.Init, settings: *hs.Settings, failure: *start_report.Failure) !void {
    var buffer: AutomaticBuffer = undefined;
    const automatic = automaticProviders(init, &buffer);
    try assign(settings, init.gpa, "providers", "{}", failure);
    inline for (std.enums.values(protocol.Provider)) |provider| {
        if (std.mem.indexOfScalar(protocol.Provider, automatic, provider) != null) try assign(settings, init.gpa, "providers." ++ @tagName(provider), "{}", failure);
    }
}

fn editProviders(gpa: std.mem.Allocator, document: *std.json.Value, path: []const u8, value: ?std.json.Value, automatic: []const protocol.Provider) !void {
    if (std.mem.startsWith(u8, path, "providers.") and !document.object.contains("providers")) {
        const name = path["providers.".len..];
        const leaf = std.mem.indexOfScalar(u8, name, '.') == null;
        if (value == null and !(leaf and automaticNamed(automatic, name))) return;
        var set: std.json.Value = .{ .object = .{} };
        for (automatic) |provider| try set.object.put(gpa, try gpa.dupe(u8, @tagName(provider)), .{ .object = .{} });
        try put(gpa, document, "providers", set);
    }
    if (value) |given| try put(gpa, document, path, given) else remove(document, path);
}

fn automaticNamed(automatic: []const protocol.Provider, name: []const u8) bool {
    for (automatic) |provider| if (std.mem.eql(u8, @tagName(provider), name)) return true;
    return false;
}

pub fn fillAt(init: std.process.Init, parsed: *const cli_args.Parsed, dir: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !void {
    const intent = try readSources(init, .{ .dir = dir, .settings_file = parsed.get("settings"), .assignments = parsed.all("set") }, settings, failure);
    try finishSources(init, settings, intent, failure);
}

pub fn anchorPlacement(init: std.process.Init, settings: *hs.Settings, dir: []const u8, failure: *start_report.Failure) !void {
    return platform.anchorPlacement(init.io, settings, dir, failure);
}

fn existingPlacement(io: std.Io, dir: []const u8) !platform.Paths {
    return (platform.ClientSelection{ .directory = dir }).paths(io);
}

pub const savedPlacement = platform.savedPlacement;

fn testHostDir(tmp: *std.testing.TmpDir, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    var host = try tmp.dir.createDirPathOpen(std.testing.io, "host-dir", .{ .permissions = .fromMode(0o700) });
    defer host.close(std.testing.io);
    return buffer[0..try host.realPath(std.testing.io, buffer)];
}

fn invalid(failure: *start_report.Failure, comptime path: []const u8, comptime reason: []const u8) error{SettingsInvalid} {
    failure.* = .init(.settings_invalid, path ++ ": " ++ reason);
    return error.SettingsInvalid;
}

pub noinline fn readDocument(init: std.process.Init, source: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !void {
    _ = try readDocumentAt(init, source, settings, failure);
}

pub fn readPrivateDocument(io: std.Io, path: []const u8, buffer: []u8, failure: *start_report.Failure) error{SettingsInvalid}![]const u8 {
    const bytes = private_file.read(io, path, buffer) catch return invalid(failure, "settings", "must be a readable private file within the document byte bound");
    return bytes orelse return invalid(failure, "settings", "file does not exist");
}

fn readDocumentAt(init: std.process.Init, source: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !bool {
    if (std.mem.eql(u8, source, "-")) return readPipeAt(init, .stdin(), settings, failure);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    var cwd: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = if (std.fs.path.isAbsolute(source)) source else try std.fs.path.join(gpa, &.{ cwd[0..try std.Io.Dir.cwd().realPath(init.io, &cwd)], source });
    const document = try readPrivateDocument(init.io, path, buffer, failure);
    try hs.apply(settings, init.gpa, document, .file, checks, failure);
    const json = try parse(gpa, document, failure);
    return json.object.contains("providers");
}

fn readPipe(init: std.process.Init, file: std.Io.File, settings: *hs.Settings, failure: *start_report.Failure) !void {
    _ = try readPipeAt(init, file, settings, failure);
}

fn readPipeAt(init: std.process.Init, file: std.Io.File, settings: *hs.Settings, failure: *start_report.Failure) !bool {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    var prefix: [4]u8 = undefined;
    readExact(init.io, file, &prefix) catch return invalid(failure, "settings", "stdin closed before the 4-byte document length");
    const length = std.mem.readInt(u32, &prefix, .big);
    if (length == 0 or length > hs.max_document_bytes) return invalid(failure, "settings", "document length must be 1 to 1048576 bytes");
    const bytes = try memory.allocator().alloc(u8, length);
    readExact(init.io, file, bytes) catch return invalid(failure, "settings", "stdin closed before the whole document arrived");
    try hs.apply(settings, init.gpa, bytes, .pipe, checks, failure);
    const json = try parse(memory.allocator(), bytes, failure);
    return json.object.contains("providers");
}

fn readExact(io: std.Io, file: std.Io.File, buffer: []u8) !void {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const count = try file.readStreaming(io, &.{buffer[filled..]});
        if (count == 0) return error.EndOfStream;
        filled += count;
    }
}

pub const Attempt = start_report.Attempt;

pub noinline fn report(io: std.Io, sentence_for: ?Attempt, failure: *const start_report.Failure) void {
    var buffer: [start_report.max_line_bytes]u8 = undefined;
    std.Io.File.stdout().writeStreamingAll(io, start_report.line(failure, &buffer)) catch {};
    const attempt = sentence_for orelse return;
    var writer = std.Io.Writer.fixed(&buffer);
    @import("host_launch.zig").writeSentence(&writer, attempt, failure) catch unreachable;
    const sentence = writer.buffered();
    std.Io.File.stderr().writeStreamingAll(io, sentence) catch {};
}

pub fn prepare(init: std.process.Init, settings: *hs.Settings, failure: *start_report.Failure) !hs.Prepared {
    var cwd: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (settings.store == .mysql and settings.interface.dir.anchored)
        try anchorPlacement(init, settings, cwd[0..try std.Io.Dir.cwd().realPath(init.io, &cwd)], failure);
    hs.anchor(settings, cwd[0..try std.Io.Dir.cwd().realPath(init.io, &cwd)]) catch return invalid(failure, "store.sqlite.dir", "Host directory exceeds the path byte bound");
    supersedeProviders(settings);
    try resolveProviders(init, settings, failure);
    if (settings.store == .mysql) resolve(init, &settings.store.mysql.url) catch |err| return resolutionFailure(failure, "store.mysql.url", settings.store.mysql.url.source, err);
    for (settings.tools.mcp.names[0..settings.tools.mcp.len], settings.tools.mcp.values[0..settings.tools.mcp.len]) |*name, *server| {
        try resolveMcp(init, name.slice(), server, failure);
    }
    return hs.seal(settings, failure);
}

pub fn resolveMcp(init: std.process.Init, name: []const u8, server: *hs.McpServer, failure: *start_report.Failure) !void {
    if (!server.enabled.value) return;
    if (server.stdio) |stdio| {
        for (stdio.env.names[0..stdio.env.len], stdio.env.values[0..stdio.env.len]) |*key, *source| {
            resolve(init, source) catch |err| {
                var path_buffer: [start_report.max_refusal_message_bytes]u8 = undefined;
                const path = try std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}.stdio.env.{s}", .{ name, key.slice() });
                return resolutionFailure(failure, path, source.source, err);
            };
        }
    } else if (server.url.slice().len != 0 and server.bearer_token.source != .default) {
        resolve(init, &server.bearer_token) catch |err| {
            var path_buffer: [128]u8 = undefined;
            return resolutionFailure(failure, try std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}.bearerToken", .{name}), server.bearer_token.source, err);
        };
    }
}

pub const ConnectionResolution = union(enum) { admission, serving: struct { deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool) } };

pub fn mcpSignIns(environ: *const std.process.Environ.Map, buffer: []u8) ?[]const u8 {
    return credential_location.mcpDirectory(environ, buffer) catch null;
}

pub fn resolveConnections(init: std.process.Init, settings: *const hs.Settings, connected: *providers.Connected, mode: ConnectionResolution) !?start_report.Failure {
    connected.wipe();
    for (settings.connections.entries) |*entry| {
        var failure: start_report.Failure = undefined;
        resolveConnection(init, settings, &entry.value, connected, &failure, mode, null) catch |err| {
            if (err == error.SettingsInvalid) return failure;
            return err;
        };
    }
    return null;
}

fn resolveConnection(init: std.process.Init, settings: *const hs.Settings, served: *const served_connection.Connection, connected: *providers.Connected, failure: *start_report.Failure, mode: ConnectionResolution, pasted_key: ?[]const u8) !void {
    const name = served.name.slice();
    const access = served.access();
    const field: []const u8 = switch (access) {
        .sign_in, .none => "credential",
        .key => "key",
    };
    var urls: [std.enums.values(served_connection.Family).len][providers.Connected.max_url_bytes]u8 = undefined;
    const fixture = hs.fixtureEndpoint(settings, served.base_url);
    var presentation: providers.Connected.Presentation = .{
        .label = served.label,
        .formats = .{},
        .list = switch (served.models.list) {
            .openai => .openai,
            .chatgpt_plan => .chatgpt_plan,
            .anthropic => .anthropic,
            .catalog => null,
        },
    };
    for (served.formats, 0..) |endpoint, index| {
        const resolved = served_connection.resolveEndpoint(served, endpoint, &urls[index]) catch |err| return connectionFailure(failure, name, field, err);
        presentation.formats.put(resolved);
    }
    switch (access) {
        .sign_in => |kind| {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = credential_location.connectionCredentialFile(init.environ_map, name, &path_buffer) catch |err| return connectionFailure(failure, name, field, err);
            connected.add(served.name, presentation, .{ .sign_in = .{ .kind = kind, .path = path } }, fixture) catch |err| return connectionFailure(failure, name, field, err);
            return;
        },
        .none => {
            connected.add(served.name, presentation, .none, fixture) catch |err| return connectionFailure(failure, name, field, err);
            return;
        },
        .key => {},
    }
    var key_buffer: [api_key.max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buffer);
    const bytes = pasted_key orelse if (access.key == .command) switch (mode) {
        .admission => "admission-placeholder",
        .serving => |serving| @import("command_key.zig").load(init, access.key.command, &key_buffer, serving.deadline, serving.cancel) catch |err| return connectionFailure(failure, name, field, err),
    } else loadConnectionKey(init, name, access, &key_buffer) catch |err| return connectionFailure(failure, name, field, err);
    connected.add(served.name, presentation, .{ .key = bytes }, fixture) catch |err| return connectionFailure(failure, name, field, err);
}

fn connectionFailure(failure: *start_report.Failure, name: []const u8, field: []const u8, err: anyerror) anyerror {
    if (err == error.OutOfMemory or err == error.Cancelled) return err;
    var message: [start_report.max_refusal_message_bytes]u8 = undefined;
    failure.* = .init(.settings_invalid, std.fmt.bufPrint(&message, "connections.{s}.{s}: {s}", .{ name, field, @errorName(err) }) catch "connections: a connection cannot be served");
    return error.SettingsInvalid;
}

fn supersedeProviders(settings: *hs.Settings) void {
    suppressRetiredProviders(settings);
    for (settings.connections.entries) |*entry| {
        inline for (std.enums.values(protocol.Provider)) |named| {
            if (std.mem.eql(u8, entry.value.name.slice(), @tagName(named))) @field(settings.providers.entries, @tagName(named)) = null;
        }
    }
}

fn suppressRetiredProviders(settings: *hs.Settings) void {
    inline for (std.enums.values(protocol.Provider)) |provider| {
        const name = @tagName(provider);
        if (settings.retired_connections.contains(name)) @field(settings.providers.entries, name) = null;
    }
}

pub fn resolveProviders(init: std.process.Init, settings: *hs.Settings, failure: *start_report.Failure) !void {
    inline for (std.enums.values(protocol.Provider)) |provider| {
        if (@field(settings.providers.entries, @tagName(provider))) |*entry| {
            switch (comptime provider.facts().credential) {
                .api_key => if (!entry.unauthenticated.value) {
                    if (entry.key.source == .default) {
                        try defaultKeySource(init, &entry.key);
                        resolve(init, &entry.key) catch |err| {
                            if (err == error.ApiKeyMissing) stderr.diagnostic("rui: no OpenAI API key; save one with `" ++ comptime protocol.Provider.openai.facts().login ++ "`, then start the Host again.\n", .{});
                            return err;
                        };
                    } else resolve(init, &entry.key) catch |err| return resolutionFailure(failure, "providers." ++ @tagName(provider) ++ ".key", entry.key.source, err);
                },
                .sign_in => if (!entry.unauthenticated.value) {
                    if (entry.credential_file == null) {
                        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                        const path = credential_location.default(init.environ_map, provider, &path_buffer) catch |err| return if (err == error.HomeRequired) error.HomeUnavailable else err;
                        entry.credential_file = .{};
                        try entry.credential_file.?.text.set(path);
                    }
                },
            }
        }
    }
}

fn resolutionFailure(failure: *start_report.Failure, path: []const u8, source: anytype, err: anyerror) anyerror {
    if (err == error.OutOfMemory) return err;
    failure.code = .settings_invalid;
    failure.message.len = sourceRefusal(&failure.message.bytes, path, source, err).len;
    return error.SettingsInvalid;
}

fn sourceRefusal(buffer: *[start_report.max_refusal_message_bytes]u8, path: []const u8, source: anytype, err: anyerror) []const u8 {
    const named = switch (source) {
        .env => |*name| switch (err) {
            error.ApiKeyMissing => std.fmt.bufPrint(buffer, "{s}: environment variable {s} is not set", .{ path, name.slice() }),
            error.InvalidApiKey, error.SettingsInvalid => std.fmt.bufPrint(buffer, "{s}: environment variable {s} is empty or not a valid value for this setting", .{ path, name.slice() }),
            else => std.fmt.bufPrint(buffer, "{s}: environment variable {s} is unusable ({s})", .{ path, name.slice(), @errorName(err) }),
        },
        .file => |*file| switch (err) {
            error.ApiKeyMissing => std.fmt.bufPrint(buffer, "{s}: file {s} does not exist", .{ path, file.slice() }),
            error.InvalidApiKey, error.SettingsInvalid => std.fmt.bufPrint(buffer, "{s}: file {s} is empty or not a valid value for this setting", .{ path, file.slice() }),
            else => std.fmt.bufPrint(buffer, "{s}: file {s} is unreadable or not private ({s})", .{ path, file.slice(), @errorName(err) }),
        },
        .default, .literal => std.fmt.bufPrint(buffer, "{s}: credential source is unusable ({s})", .{ path, @errorName(err) }),
    } catch null;
    return named orelse std.fmt.bufPrint(buffer, "{s}: credential source is unusable ({s})", .{ path, @errorName(err) }) catch unreachable;
}

test "a secret source refusal names the variable or file and why it gave no usable value" {
    const Source = hs.Secret(.provider_saved).Source;
    var env: Source = .{ .env = .{} };
    try env.env.set("OPENAI_API_KEY");
    var file: Source = .{ .file = .{} };
    try file.file.text.set("/home/me/.config/rui/openai.key");
    var long: Source = .{ .file = .{} };
    try long.file.text.set("/" ++ &@as([300]u8, @splat('d')));
    const cases = [_]struct { source: Source, err: anyerror, text: []const u8 }{
        .{ .source = env, .err = error.ApiKeyMissing, .text = "providers.openai.key: environment variable OPENAI_API_KEY is not set" },
        .{ .source = env, .err = error.InvalidApiKey, .text = "providers.openai.key: environment variable OPENAI_API_KEY is empty or not a valid value for this setting" },
        .{ .source = env, .err = error.SettingsInvalid, .text = "providers.openai.key: environment variable OPENAI_API_KEY is empty or not a valid value for this setting" },
        .{ .source = file, .err = error.ApiKeyMissing, .text = "providers.openai.key: file /home/me/.config/rui/openai.key does not exist" },
        .{ .source = file, .err = error.InvalidApiKey, .text = "providers.openai.key: file /home/me/.config/rui/openai.key is empty or not a valid value for this setting" },
        .{ .source = file, .err = error.SettingsInvalid, .text = "providers.openai.key: file /home/me/.config/rui/openai.key is empty or not a valid value for this setting" },
        .{ .source = file, .err = error.InsecureCredentialFile, .text = "providers.openai.key: file /home/me/.config/rui/openai.key is unreadable or not private (InsecureCredentialFile)" },
        .{ .source = long, .err = error.ApiKeyMissing, .text = "providers.openai.key: credential source is unusable (ApiKeyMissing)" },
        .{ .source = .default, .err = error.HomeUnavailable, .text = "providers.openai.key: credential source is unusable (HomeUnavailable)" },
    };
    for (cases) |case| {
        var buffer: [start_report.max_refusal_message_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(case.text, sourceRefusal(&buffer, "providers.openai.key", case.source, case.err));
    }
}

pub const KeySource = union(enum) {
    env: []const u8,
    file: []const u8,
};

fn keyBytes(init: std.process.Init, source: KeySource, buffer: []u8) ![]const u8 {
    return switch (source) {
        .env => |name| init.environ_map.get(name) orelse error.ApiKeyMissing,
        .file => |path| api_key.trimNewline(try private_file.read(init.io, path, buffer) orelse return error.ApiKeyMissing),
    };
}

pub fn connectionKeySource(init: std.process.Init, name: []const u8, access: served_connection.Connection.Access, path_buffer: []u8) !KeySource {
    const source = switch (access) {
        .key => |source| source,
        .sign_in, .none => return error.ConnectionUnserved,
    };
    return switch (source) {
        .saved => .{ .file = try credential_location.connectionKeyFile(init.environ_map, name, path_buffer) },
        .file => |path| .{ .file = path },
        .env => |variable| .{ .env = variable },
        .command => error.ConnectionUnserved,
    };
}

pub fn loadConnectionKey(init: std.process.Init, name: []const u8, access: served_connection.Connection.Access, buffer: []u8) ![]const u8 {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = try keyBytes(init, try connectionKeySource(init, name, access, &path_buffer), buffer);
    if (!api_key.valid(bytes)) return error.InvalidApiKey;
    return bytes;
}

fn resolve(init: std.process.Init, secret: anytype) !void {
    const Secret = @typeInfo(@TypeOf(secret)).pointer.child;
    if (secret.source == .literal) return;
    if (comptime Secret.default_source == .mysql) {
        if (secret.bytes.parsed != null) return;
    } else if (secret.bytes.len != 0) return;
    const buffer = try init.arena.allocator().alloc(u8, if (Secret.default_source == .mysql) hs.max_document_bytes + 2 else api_key.max_key_bytes + 2);
    defer {
        std.crypto.secureZero(u8, buffer);
        init.arena.allocator().free(buffer);
    }
    const bytes = switch (secret.source) {
        .literal => unreachable,
        .default => return error.ApiKeyMissing,
        .env => |*name| try keyBytes(init, .{ .env = name.slice() }, buffer),
        .file => |*file| try keyBytes(init, .{ .file = file.slice() }, buffer),
    };
    if (Secret.default_source == .mysql) {
        try secret.bytes.set(init.arena.allocator(), bytes);
    } else {
        if (!api_key.valid(bytes)) return error.InvalidApiKey;
        secret.bytes.wipe();
        @memcpy(secret.bytes.bytes[0..bytes.len], bytes);
        secret.bytes.len = bytes.len;
    }
}

pub noinline fn selectStore(init: std.process.Init, settings: *hs.Settings, selected: []const u8, from_document: bool, failure: *start_report.Failure) !void {
    _ = from_document;
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const value = platform.canonicalStoreDestination(init.io, selected, &canonical) catch |err| switch (err) {
        error.StorePathTooLong, error.NameTooLong => return invalid(failure, "store.sqlite.dir", "canonical path exceeds the Store byte bound"),
        else => return err,
    };
    if (settings.store == .mysql) {
        if (settings.interface.dir.anchored) try text(settings, init.gpa, "interface.dir", value, failure);
    } else try text(settings, init.gpa, "store.sqlite.dir", value, failure);
}

pub fn shutdownPolicy(settings: *const hs.Settings) ShutdownPolicy {
    return settings.interface.lifetime.value;
}

pub fn storeKind(settings: *const hs.Settings) start_report.Store {
    return if (settings.store == .mysql) .mysql else .sqlite;
}

pub const Admission = enum { foreground, detached };

pub fn intake(init: std.process.Init, parsed: *const cli_args.Parsed, dir: []const u8, settings: *hs.Settings, failure: *start_report.Failure, admission: Admission) !void {
    switch (admission) {
        .foreground => try fillAt(init, parsed, dir, settings, failure),
        .detached => {
            const intent = try readStart(init, .{ .dir = dir, .settings_file = parsed.get("settings"), .assignments = parsed.all("set") }, settings, failure);
            try finishSources(init, settings, intent, failure);
        },
    }
    try resolveProviders(init, settings, failure);
}

pub fn admitSelected(init: std.process.Init, dir: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !hs.Prepared {
    try anchorPlacement(init, settings, dir, failure);
    return prepare(init, settings, failure);
}

fn parseForTest(gpa: std.mem.Allocator, args: []const []const u8) !cli_args.Parsed {
    var problem: cli_args.Refusal = undefined;
    return cli_args.Command.host_serve.definition().parse(args, gpa, &problem);
}

fn initForTest(arena: *std.heap.ArenaAllocator, env: *std.process.Environ.Map) std.process.Init {
    return .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = arena, .gpa = std.testing.allocator, .io = std.testing.io, .environ_map = env, .preopens = .empty };
}

test "sign-in leaf overrides environment location before dispatch" {
    inline for (.{ .codex, .chatgpt }) |provider| {
        for ([_]bool{ false, true }) |leaf| {
            for ([_]bool{ false, true }) |named| {
                var environment: std.process.Environ.Map = .init(std.testing.allocator);
                defer environment.deinit();
                try environment.put("HOME", "/home/fixture");
                if (named) try environment.put(credential_location.variable(provider), "/named/credential");
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const init = initForTest(&arena, &environment);
                const settings = try std.testing.allocator.create(hs.Settings);
                defer std.testing.allocator.destroy(settings);
                settings.* = .{};
                defer settings.deinit();
                var failure: start_report.Failure = undefined;
                try hs.apply(settings, arena.allocator(), "{\"providers\":{}}", .file, checks, &failure);
                try assign(settings, arena.allocator(), "providers." ++ @tagName(provider), "{}", &failure);
                if (leaf) try assign(settings, arena.allocator(), "providers." ++ @tagName(provider) ++ ".credentialFile", "/explicit/credential", &failure);
                try resolveProviders(init, settings, &failure);
                const expected = if (leaf) "/explicit/credential" else if (named) "/named/credential" else "/home/fixture/.config/rui/" ++ @tagName(provider) ++ ".json";
                try std.testing.expectEqualStrings(expected, @field(settings.providers.entries, @tagName(provider)).?.credential_file.?.slice());
            }
        }
    }
}

test "Host start resolves environment private file and saved credential sources" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOST_START_TEST_\xff", "env-key");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    try hs.apply(settings, gpa, "{\"providers\":{}}", .file, checks, &failure);
    try assign(settings, gpa, "providers.openai.key", "env:HOST_START_TEST_\xff", &failure);
    _ = try prepare(init, settings, &failure);
    try std.testing.expectEqualStrings("env-key", settings.providers.entries.openai.?.key.value());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "private", .{ .permissions = .fromMode(0o700) });
    defer private.close(std.testing.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // APFS: rejects malformed UTF-8 filenames.
    const path = try std.fmt.allocPrint(arena.allocator(), "{s}/private/openai.key", .{root[0..try tmp.dir.realPath(std.testing.io, &root)]});
    try api_key.install(path, "file-key");
    try assign(settings, arena.allocator(), "providers.openai.key", "null", &failure);
    try environment.put(credential_location.variable(.openai), path);
    try environment.put("RUI_CODEX_CREDENTIAL_FILE", "/tmp/./codex-\xff.json");
    try environment.put("RUI_CHATGPT_CREDENTIAL_FILE", "/tmp/./chatgpt-\xff.json");
    try assign(settings, arena.allocator(), "providers.codex", "{}", &failure);
    try assign(settings, arena.allocator(), "providers.chatgpt", "{}", &failure);
    _ = try prepare(init, settings, &failure);
    try std.testing.expectEqualStrings("file-key", settings.providers.entries.openai.?.key.value());
    try std.testing.expectEqualStrings(path, settings.providers.entries.openai.?.key.source.file.slice());
    try std.testing.expectEqualStrings("/tmp/./codex-\xff.json", settings.providers.entries.codex.?.credential_file.?.slice());
    try std.testing.expectEqualStrings("/tmp/./chatgpt-\xff.json", settings.providers.entries.chatgpt.?.credential_file.?.slice());
    try private.setFilePermissions(std.testing.io, "openai.key", .fromMode(0o644), .{});
    try assign(settings, arena.allocator(), "providers.openai.key", "null", &failure);
    try std.testing.expectError(error.InsecureCredentialFile, prepare(init, settings, &failure));
    try assign(settings, arena.allocator(), "providers.openai.key", try std.fmt.allocPrint(arena.allocator(), "file:{s}", .{path}), &failure);
    try std.testing.expectError(error.SettingsInvalid, prepare(init, settings, &failure));
    try std.testing.expect(std.mem.startsWith(u8, failure.message.slice(), "providers.openai.key:"));
}

test "Host start canonical Store leaf accepts a long raw alias" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var private = try tmp.dir.createDirPathOpen(std.testing.io, "store", .{ .permissions = .fromMode(0o700) });
    defer private.close(std.testing.io);
    const canonical = root[0..try private.realPath(std.testing.io, &root)];
    const alias = try arena.allocator().alloc(u8, canonical.len + 540);
    @memcpy(alias[0..canonical.len], canonical);
    for (0..180) |i| @memcpy(alias[canonical.len + i * 3 ..][0..3], "/./");
    try std.testing.expect(alias.len >= 580);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    try selectStore(init, settings, alias, false, &failure);
    try std.testing.expectEqualStrings(canonical, settings.store.sqlite.dir.slice());
    try savedEdit(init, alias, "execution.paused", "true", &failure);
    var shown: std.Io.Writer.Allocating = .init(gpa);
    defer shown.deinit();
    try showSaved(init, alias, &shown.writer, &failure);
    const json = try parse(arena.allocator(), shown.written(), &failure);
    try std.testing.expect(lookup(json, "execution.paused").?.bool);
}

test "Host start pipe reads one bounded document without implying lifetime" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const document = "{\"providers\":{\"openai\":{\"key\":{\"value\":\"pipe-key\"}}},\"tools\":{\"bash\":{\"timeoutMs\":17}}}";
    var bytes: [4 + document.len]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], document.len, .big);
    @memcpy(bytes[4..], document);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    for ([_]usize{ bytes.len, 2, 4, bytes.len - 1 }) |sent| {
        settings.* = .{};
        defer settings.deinit();
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        defer reader.close(init.io);
        const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        try writer.writeStreamingAll(init.io, bytes[0..sent]);
        writer.close(init.io);
        var failure: start_report.Failure = undefined;
        if (sent == bytes.len) {
            try readPipe(init, reader, settings, &failure);
            try std.testing.expectEqualStrings("pipe-key", settings.providers.entries.openai.?.key.value());
            try std.testing.expectEqual(@as(u64, 17), settings.tools.bash.timeout_ms.value);
            try std.testing.expectEqual(hs.Interface.Lifetime.detached, settings.interface.lifetime.value);
        } else {
            try std.testing.expectError(error.SettingsInvalid, readPipe(init, reader, settings, &failure));
            try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
            try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "pipe-key") == null);
        }
    }
    for ([_]u32{ 0, hs.max_document_bytes + 1, std.math.maxInt(u32) }) |length| {
        settings.* = .{};
        defer settings.deinit();
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.PipeFailed;
        const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        defer reader.close(init.io);
        const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer writer.close(init.io);
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, length, .big);
        try writer.writeStreamingAll(init.io, &prefix);
        var failure: start_report.Failure = undefined;
        try std.testing.expectError(error.SettingsInvalid, readPipe(init, reader, settings, &failure));
    }
}

test "Host start private file origin refuses literal secrets and assignments override document leaves" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var host_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var private = try tmp.dir.createDirPathOpen(init.io, "private", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.allocPrint(arena.allocator(), "{s}/host.json", .{root[0..try private.realPath(init.io, &root)]});
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    try private.writeFile(init.io, .{ .sub_path = "host.json", .data = "{\"providers\":{\"openai\":{\"key\":{\"value\":\"never-print-this\"}}}}" });
    try private.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
    try std.testing.expectError(error.SettingsInvalid, readDocument(init, path, settings, &failure));
    try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "providers.openai.key") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "never-print-this") == null);
    try private.writeFile(init.io, .{ .sub_path = "host.json", .data = "{\"providers\":{},\"tools\":{\"bash\":{\"timeoutMs\":17}},\"execution\":{\"backgroundAfterMs\":3},\"interface\":{\"lifetime\":\"stdin\"}}" });
    const parsed = try parseForTest(arena.allocator(), &.{ "--settings", path, "--set", "tools.bash.timeoutMs=99", "--set", "execution.backgroundAfterMs=4", "--set", "providers.codex={}" });
    try fillAt(init, &parsed, try testHostDir(&tmp, &host_root), settings, &failure);
    try std.testing.expectEqual(@as(u64, 99), settings.tools.bash.timeout_ms.value);
    try std.testing.expectEqual(@as(u64, 4), settings.execution.background_after_ms.value);
    try std.testing.expectEqual(hs.Interface.Lifetime.stdin, settings.interface.lifetime.value);
    try std.testing.expect(settings.providers.entries.codex != null);
    try private.setFilePermissions(init.io, "host.json", .fromMode(0o644), .{});
    try std.testing.expectError(error.SettingsInvalid, readDocument(init, path, settings, &failure));
}

test "Host start pipe file and assignment admissions retain source values" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var host_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var private = try tmp.dir.createDirPathOpen(init.io, "private", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer private.close(init.io);
    const document = "{\"providers\":{},\"tools\":{\"bash\":{\"timeoutMs\":17}}}";
    try private.writeFile(init.io, .{ .sub_path = "host.json", .data = document });
    try private.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.allocPrint(arena.allocator(), "{s}/host.json", .{root[0..try private.realPath(init.io, &root)]});
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    for ([_]enum { pipe, file, assignments }{ .pipe, .file, .assignments }) |source| {
        settings.* = .{};
        defer settings.deinit();
        var admission_failure: start_report.Failure = undefined;
        switch (source) {
            .pipe => {
                var bytes: [4 + document.len]u8 = undefined;
                std.mem.writeInt(u32, bytes[0..4], document.len, .big);
                @memcpy(bytes[4..], document);
                var fds: [2]std.posix.fd_t = undefined;
                if (std.c.pipe(&fds) != 0) return error.PipeFailed;
                const reader: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
                defer reader.close(init.io);
                const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
                defer writer.close(init.io);
                try writer.writeStreamingAll(init.io, &bytes);
                try readPipe(init, reader, settings, &admission_failure);
            },
            .file => {
                const parsed = try parseForTest(arena.allocator(), &.{ "--settings", path });
                try fillAt(init, &parsed, try testHostDir(&tmp, &host_root), settings, &admission_failure);
            },
            .assignments => {
                const parsed = try parseForTest(arena.allocator(), &.{ "--set", "tools.bash.timeoutMs=17" });
                try fillAt(init, &parsed, try testHostDir(&tmp, &host_root), settings, &admission_failure);
            },
        }
        try std.testing.expectEqual(@as(u64, 17), settings.tools.bash.timeout_ms.value);
    }
}

test "CLI-26 Host refusal presentation" {
    const Probe = struct {
        var output: [2][4096]u8 = undefined;
        var used: [2]usize = .{ 0, 0 };
        var refused: ?usize = null;
        var attempted: [2]bool = .{ false, false };
        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_write_streaming) {
                const write = operation.file_write_streaming;
                if (write.file.handle == 1 or write.file.handle == 2) {
                    const index: usize = @intCast(write.file.handle - 1);
                    attempted[index] = true;
                    if (refused == index) return .{ .file_write_streaming = error.NoSpaceLeft };
                    var out = std.Io.Writer.fixed(output[index][used[index]..]);
                    out.writeAll(write.header) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                    for (write.data, 0..) |part, i| {
                        const repeats = if (i == write.data.len - 1) write.splat else 1;
                        for (0..repeats) |_| out.writeAll(part) catch return .{ .file_write_streaming = error.NoSpaceLeft };
                    }
                    used[index] += out.buffered().len;
                    return .{ .file_write_streaming = out.buffered().len };
                }
            }
            return std.testing.io.vtable.operate(userdata, operation);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.operate = Probe.operate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const Message = struct { raw: []const u8, json: []const u8, sentence: []const u8 };
    inline for ([_]Message{
        .{ .raw = "message", .json = "\"message\"", .sentence = "message" },
        .{ .raw = "line\n\r\t\x1b", .json = "\"line\\n\\r\\t\\u001b\"", .sentence = "line\\n\\r\\t\\x1b" },
        .{ .raw = "literal\\n\\x1b\"", .json = "\"literal\\\\n\\\\x1b\\\"\"", .sentence = "literal\\\\n\\\\x1b\\\"" },
        .{ .raw = "\u{0085}\u{2028}\u{2029}\u{feff}", .json = "\"\u{0085}\u{2028}\u{2029}\u{feff}\"", .sentence = "\\xc2\\x85\\xe2\\x80\\xa8\\xe2\\x80\\xa9\\xef\\xbb\\xbf" },
    }) |message| {
        inline for (comptime std.meta.tags(start_report.StartError)) |code| {
            for ([_]?usize{ null, 0, 1 }) |refused| {
                Probe.used = .{ 0, 0 };
                Probe.attempted = .{ false, false };
                Probe.refused = refused;
                const failure: start_report.Failure = .init(code, message.raw);
                for (std.enums.values(Attempt)) |attempt| {
                    Probe.used = .{ 0, 0 };
                    Probe.attempted = .{ false, false };
                    report(io, attempt, &failure);
                    try std.testing.expect(Probe.attempted[0]);
                    try std.testing.expect(Probe.attempted[1]);
                    if (refused != 0) try std.testing.expectEqualStrings("{\"rui_start_error\":{\"code\":\"" ++ @tagName(code) ++ "\",\"message\":" ++ message.json ++ "}}\n", Probe.output[0][0..Probe.used[0]]);
                    const prefix = switch (attempt) {
                        .start => "the Host did not start",
                        .save => "the setting was not saved",
                        .check => "these settings would not start a Host",
                    };
                    var expected: [4096]u8 = undefined;
                    const sentence = try std.fmt.bufPrint(&expected, "rui: {s}: {s} [{s}]\n", .{ prefix, message.sentence, @tagName(code) });
                    if (refused != 1) try std.testing.expectEqualStrings(sentence, Probe.output[1][0..Probe.used[1]]);
                }
            }
        }
    }
}

fn concreteLeaf(gpa: std.mem.Allocator, pattern: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, gpa, pattern, "*", "sample");
}

fn expectJsonEqual(expected: std.json.Value, actual: std.json.Value) !void {
    const a = try encoded(std.testing.allocator, expected);
    defer std.testing.allocator.free(a);
    const b = try encoded(std.testing.allocator, actual);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "SH-47 saved path admission" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const cases = [_]struct { path: []const u8, reason: []const u8 }{
        .{ .path = "store.sqlite.dir", .reason = "a Host started in / has no base for a relative path; give an absolute path" },
        .{ .path = "providers.codex.credentialFile", .reason = "must be an absolute path" },
        .{ .path = "providers.chatgpt.credentialFile", .reason = "must be an absolute path" },
        .{ .path = "network.caFile", .reason = "a Host started in / has no base for a relative path; give an absolute path" },
        .{ .path = "tools.bash.path", .reason = "a Host started in / has no base for a relative path; give an absolute path" },
        .{ .path = "tools.mcp.*.stdio.cwd", .reason = "must be an absolute path" },
        .{ .path = "interface.dir", .reason = "must be an absolute path" },
    };
    var schema_paths: usize = 0;
    for (hs.leaves) |leaf| {
        if (!std.mem.eql(u8, leaf.kind, "path")) continue;
        schema_paths += 1;
        var present = false;
        for (cases) |case| if (std.mem.eql(u8, leaf.pattern, case.path)) {
            present = true;
            break;
        };
        try std.testing.expect(present);
    }
    try std.testing.expectEqual(cases.len, schema_paths);
    for (cases, 0..) |case, index| {
        const name = try std.fmt.allocPrint(arena.allocator(), "path-{d}", .{index});
        var host = try tmp.dir.createDirPathOpen(init.io, name, .{ .permissions = .fromMode(0o700) });
        defer host.close(init.io);
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = root[0..try host.realPath(init.io, &root)];
        const path = try concreteLeaf(arena.allocator(), case.path);
        var failure: start_report.Failure = .init(.settings_invalid, "");
        errdefer std.debug.print("path leaf {s}: {s}\n", .{ path, failure.message.slice() });
        try savedEdit(init, dir, path, "/tmp/pr7c-path", &failure);
        var before_buffer: [hs.max_document_bytes + 1]u8 = undefined;
        const saved_path = try savedPath(init, arena.allocator(), dir);
        const before = try arena.allocator().dupe(u8, (try private_file.read(std.testing.io, saved_path, &before_buffer)).?);
        try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, path, "relative/path", &failure));
        try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
        const expected = try std.fmt.allocPrint(arena.allocator(), "{s}: {s}", .{ path, case.reason });
        try std.testing.expectEqualStrings(expected, failure.message.slice());
        var after_buffer: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(before, (try private_file.read(std.testing.io, saved_path, &after_buffer)).?);
    }
}

test "Host start every generated leaf saves shows loads and unsets to defaults" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    const effective = try gpa.create(hs.Settings);
    defer gpa.destroy(effective);
    const expected = try gpa.create(hs.Settings);
    defer gpa.destroy(expected);
    const parsed = try parseForTest(arena.allocator(), &.{});
    for (hs.leaves) |leaf| {
        const path = try concreteLeaf(arena.allocator(), leaf.pattern);
        var failure: start_report.Failure = .init(.settings_invalid, "");
        errdefer std.debug.print("saved Host leaf: {s}; {s}\n", .{ path, failure.message.slice() });
        try savedEdit(init, dir, path, leaf.sample_text, &failure);
        try std.testing.expectEqual(@as(u16, 0o600), (try private.statFile(init.io, "host.json", .{})).permissions.toMode() & 0o777);
        var shown: std.Io.Writer.Allocating = .init(gpa);
        defer shown.deinit();
        try showSaved(init, dir, &shown.writer, &failure);
        const json = try parse(arena.allocator(), shown.written(), &failure);
        expected.* = .{};
        defer expected.deinit();
        try assign(expected, gpa, path, leaf.sample_text, &failure);
        const canonical = try complete(arena.allocator(), expected, &failure);
        try expectJsonEqual(lookup(canonical, path).?, lookup(json, path).?);
        effective.* = .{};
        defer effective.deinit();
        try fillAt(init, &parsed, dir, effective, &failure);
        const loaded = try complete(arena.allocator(), effective, &failure);
        try expectJsonEqual(lookup(canonical, path).?, lookup(loaded, path).?);
        try savedEdit(init, dir, path, null, &failure);
        shown.clearRetainingCapacity();
        try showSaved(init, dir, &shown.writer, &failure);
        const restored = try parse(arena.allocator(), shown.written(), &failure);
        const default_value: std.json.Value = if (std.mem.eql(u8, leaf.default, "null") or std.mem.eql(u8, leaf.default, "(Host directory)") or (std.mem.eql(u8, leaf.kind, "url") and leaf.default.len == 0)) .null else if (leaf.json_schema.type == .array or std.mem.eql(u8, leaf.kind, "count") or std.mem.eql(u8, leaf.kind, "flag") or std.mem.eql(u8, leaf.kind, "connections")) try parse(arena.allocator(), leaf.default, &failure) else .{ .string = leaf.default };
        try expectJsonEqual(default_value, lookup(restored, path) orelse .null);
        const sparse = try private.readFileAlloc(init.io, "host.json", gpa, .limited(hs.max_document_bytes));
        defer gpa.free(sparse);
        try std.testing.expect(lookup(try parse(arena.allocator(), sparse, &failure), path) == null);
        try private.deleteFile(init.io, "host.json");
    }
    var listed: std.Io.Writer.Allocating = .init(gpa);
    defer listed.deinit();
    try listPaths(&listed.writer);
    for (hs.leaves) |leaf| try std.testing.expect(std.mem.indexOf(u8, listed.written(), leaf.pattern) != null);
}

test "MCP replacement keeps disabled state, drops old transport and leaves adjacent settings alone" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    var failure: start_report.Failure = undefined;
    try savedEdit(init, dir, "tools.bash.timeoutMs", "17", &failure);
    const original =
        \\{"url":"https://example.org/mcp","bearerToken":{"env":"UNSET"}}
    ;
    try std.testing.expectError(error.SettingsInvalid, replaceMcp(init, dir, "sample", "{}", .absent, &failure));
    try replaceMcp(init, dir, "sample", original, .absent, &failure);
    try replaceMcp(init, dir, "sample", original, .present, &failure);
    try std.testing.expectError(error.SavedPresence, replaceMcp(init, dir, "sample", original, .absent, &failure));
    try savedEditExpecting(init, dir, "tools.mcp.sample.enabled", "false", .present, &failure);
    const replacement =
        \\{"stdio":{"command":"example","env":{"TOKEN":{"env":"UNSET"}}}}
    ;
    try replaceMcp(init, dir, "sample", replacement, .present, &failure);
    try std.testing.expectError(error.SettingsInvalid, replaceMcp(init, dir, "sample", "{}", .present, &failure));
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    try readSaved(init, dir, settings, &failure);
    const server = settings.tools.mcp.get("sample").?;
    try std.testing.expect(!server.enabled.value);
    try std.testing.expectEqualStrings("", server.url.slice());
    try std.testing.expectEqualStrings("example", server.stdio.?.command.slice());
    try std.testing.expect(server.bearer_token.source == .default);
    try std.testing.expectEqual(17, settings.tools.bash.timeout_ms.value);
    try replaceMcp(init, dir, "sample", null, .present, &failure);
    try std.testing.expectError(error.SavedPresence, replaceMcp(init, dir, "sample", null, .present, &failure));
}

test "Host start saved input is sparse ordered private and JSON files carry OS paths" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700), .open_options = .{ .iterate = true } });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    var failure: start_report.Failure = undefined;
    try savedEdit(init, dir, "tools.bash.timeoutMs", "17", &failure);
    try private.writeFile(init.io, .{ .sub_path = "input.json", .data = "{\"hex\":\"2f746d702fff\"}" });
    const at_file = try std.fmt.allocPrint(arena.allocator(), "@{s}/input.json", .{dir});
    try savedEdit(init, dir, "tools.bash.path", at_file, &failure);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const document = try std.fmt.allocPrint(arena.allocator(), "{s}/override.json", .{dir});
    try private.writeFile(init.io, .{ .sub_path = "override.json", .data = "{\"tools\":{\"bash\":{\"timeoutMs\":18}}}" });
    try private.setFilePermissions(init.io, "override.json", .fromMode(0o600), .{});
    const parsed = try parseForTest(arena.allocator(), &.{ "--settings", document, "--set", "tools.bash.timeoutMs=19", "--set", "tools.bash.timeoutMs=20" });
    try fillAt(init, &parsed, dir, settings, &failure);
    try std.testing.expectEqual(@as(u64, 20), settings.tools.bash.timeout_ms.value);
    try std.testing.expectEqualStrings("/tmp/\xff", settings.tools.bash.path.slice());
    try savedEdit(init, dir, "tools.bash.path", "/{raw-path", &failure);
    try private.writeFile(init.io, .{ .sub_path = "input.json", .data = "\"/{json-path\"" });
    try savedEdit(init, dir, "tools.bash.path", at_file, &failure);
    var shown: std.Io.Writer.Allocating = .init(gpa);
    defer shown.deinit();
    try showSaved(init, dir, &shown.writer, &failure);
    const json = try parse(arena.allocator(), shown.written(), &failure);
    try std.testing.expectEqualStrings("/{json-path", lookup(json, "tools.bash.path").?.string);
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "tools.bash.timoutMs", "22", &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "tools.bash.timeoutMs") != null);
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "providers.openai.key", "{\"value\":\"never-print-secret\"}", &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "never-print-secret") == null);
    try private.writeFile(init.io, .{ .sub_path = "input.json", .data = "{\"hex\":\"00\"}" });
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "tools.bash.path", at_file, &failure));
    try private.writeFile(init.io, .{ .sub_path = "input.json", .data = "not-json-never-print-secret" });
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "tools.bash.path", at_file, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "never-print-secret") == null);
    try private.setFilePermissions(init.io, "host.json", .fromMode(0o644), .{});
    try std.testing.expectError(error.SettingsInvalid, showSaved(init, dir, &shown.writer, &failure));
}

test "Host start explicit providers replace automatic defaults and MySQL keeps its Adapter" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-host-start-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    var failure: start_report.Failure = undefined;
    for ([_][]const []const u8{ &.{}, &.{ "--set", "providers={}" }, &.{ "--set", "providers.openai.unauthenticated=true" }, &.{ "--set", "providers.codex={}", "--set", "providers.openai={}" } }, 0..) |args, index| {
        settings.* = .{};
        defer settings.deinit();
        const parsed = try parseForTest(arena.allocator(), args);
        try fillAt(init, &parsed, dir, settings, &failure);
        inline for (std.enums.values(protocol.Provider)) |provider| {
            const served = @field(settings.providers.entries, @tagName(provider)) != null;
            const wanted = switch (index) {
                0 => provider == .codex,
                1 => false,
                2 => provider == .openai,
                else => provider == .codex or provider == .openai,
            };
            try std.testing.expectEqual(wanted, served);
        }
    }
    settings.* = .{};
    defer settings.deinit();
    const parsed = try parseForTest(arena.allocator(), &.{ "--store", dir, "--set", "store.mysql.url=env:MYSQL_TEST_URL" });
    try fillAt(init, &parsed, dir, settings, &failure);
    try std.testing.expectEqual(start_report.Store.mysql, storeKind(settings));
    try anchorPlacement(init, settings, dir, &failure);
    var runtime: [platform.max_interface_directory_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(try platform.interfaceFor(dir, &runtime), settings.interface.dir.slice());
    try selectStore(init, settings, dir, false, &failure);
    try std.testing.expectEqual(start_report.Store.mysql, storeKind(settings));
}

test "named settings edits preserve order and raw fields, and conflict only on the addressed entry" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &host_path);
    var failure: start_report.Failure = undefined;
    const alpha = served_connection.Name.parse("alpha").?;
    const beta = served_connection.Name.parse("beta").?;
    const add: ConnectionChange = .{ .add = .{ .label = "Beta", .base_url = "http://localhost:42069/v1", .credential = .keyless, .dialect = .@"open-responses/1", .catalog_provider = "wafer.ai" } };
    const raw_alpha =
        \\[{
        \\ "name":"alpha", "label":"Alpha", "base_url":"https://example.test/v1",
        \\ "credential":{"kind":"key","source":{"kind":"command","command":"exit 1"},"placement":"bearer"},
        \\ "formats":[{"family":"responses","dialect":"openai-responses/3","path":"/custom","web_search":true}],
        \\ "headers":[{"name":"x-team","from":{"kind":"literal","value":"ops"}}],
        \\ "refusals":[{"status":403,"body_contains":"denied","means":"refused_for_access"}],
        \\ "assign":[], "models":{"list":"openai","allow":["sample","family-*"],"catalog_provider":"other"}
        \\}]
    ;
    try savedEdit(init, dir, "connections", raw_alpha, &failure);
    const initial = try inspectSavedConnections(init, dir, &failure);
    const alpha_revision = initial.slice()[0].revision;
    var alpha_detail = (try inspectSavedConnection(init, dir, alpha, gpa, &failure)).?;
    defer alpha_detail.deinit(gpa);
    try std.testing.expectEqual(alpha_revision, alpha_detail.revision);
    try std.testing.expectEqualStrings("other", alpha_detail.catalog_provider.slice());
    try std.testing.expectEqualStrings("/custom", alpha_detail.request_path.?.slice());
    const added = try editSavedConnection(init, dir, beta, add, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(added));
    const duplicate = try editSavedConnection(init, dir, beta, add, &failure);
    try std.testing.expectEqual(added.committed.expected.entry, duplicate.conflict.?);
    try savedEdit(init, dir, "execution.backgroundAfterMs", "7", &failure);
    const patch: ConnectionChange = .{ .edit = .{ .expected = alpha_revision, .patch = .{ .label = "Alpha renamed" } } };
    const edited = try editSavedConnection(init, dir, alpha, patch, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(edited));
    const stale = try editSavedConnection(init, dir, alpha, patch, &failure);
    try std.testing.expectEqual(edited.committed.expected.entry, stale.conflict.?);
    const stale_remove = try editSavedConnection(init, dir, alpha, .{ .remove = alpha_revision }, &failure);
    try std.testing.expectEqual(stale.conflict, stale_remove.conflict);
    const current = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(alpha, current.slice()[0].name);
    try std.testing.expectEqualStrings("Alpha renamed", current.slice()[0].label.slice());
    try std.testing.expectEqual(beta, current.slice()[1].name);
    try std.testing.expectEqual(added.committed.expected.entry, current.slice()[1].revision);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const doc = try saved(init, arena.allocator(), dir, settings, &failure);
    try std.testing.expectEqual(@as(u64, 7), settings.execution.background_after_ms.value);
    var expected = (try parse(arena.allocator(), raw_alpha, &failure)).array.items[0];
    try put(arena.allocator(), &expected, "label", .{ .string = "Alpha renamed" });
    try expectJsonEqual(expected, lookup(doc, "connections").?.array.items[0]);
    try std.testing.expectEqualStrings("wafer.ai", settings.connections.entries[1].value.models.catalog_provider.?);

    const mapped = try editSavedConnection(init, dir, alpha, .{ .edit = .{
        .expected = edited.committed.expected.entry,
        .patch = .{ .catalog_provider = .{ .set = "wafer.ai" } },
    } }, &failure);
    var remapped = (try inspectSavedConnection(init, dir, alpha, gpa, &failure)).?;
    defer remapped.deinit(gpa);
    try std.testing.expectEqual(mapped.committed.expected.entry, remapped.revision);
    try std.testing.expectEqualStrings("wafer.ai", remapped.catalog_provider.slice());
    _ = try editSavedConnection(init, dir, alpha, .{ .edit = .{
        .expected = remapped.revision,
        .patch = .{ .catalog_provider = .clear },
    } }, &failure);
    remove(&expected, "models.catalog_provider");
    const cleared = try saved(init, arena.allocator(), dir, settings, &failure);
    try expectJsonEqual(expected, lookup(cleared, "connections").?.array.items[0]);

    const cli_alpha = try std.mem.replaceOwned(u8, arena.allocator(), raw_alpha, "Alpha", "CLI Alpha");
    try savedEdit(init, dir, "connections", cli_alpha, &failure);
    const stale_after_cli = try editSavedConnection(init, dir, alpha, .{ .remove = edited.committed.expected.entry }, &failure);
    const after_cli = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(after_cli.slice()[0].revision, stale_after_cli.conflict.?);
    try std.testing.expectEqualStrings("CLI Alpha", after_cli.slice()[0].label.slice());
    try std.testing.expectEqual(.reserved, std.meta.activeTag(try editSavedConnection(init, dir, beta, add, &failure)));
}

test "the connection form saves the request format it shows, and changes only the dialect of a saved format within its family" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const gateway = served_connection.Name.parse("gateway").?;
    _ = try editSavedConnection(init, dir, gateway, .{ .add = .{
        .label = "Gateway",
        .base_url = "http://localhost:42069/v1",
        .credential = .keyless,
        .dialect = .@"openai-responses/2",
    } }, &failure);
    var added = (try inspectSavedConnection(init, dir, gateway, gpa, &failure)).?;
    defer added.deinit(gpa);
    try std.testing.expectEqual(@as(?protocol.Codec, .@"openai-responses/2"), added.dialect);
    const messages = served_connection.Name.parse("messages").?;
    _ = try editSavedConnection(init, dir, messages, .{ .add = .{
        .label = "Messages",
        .base_url = "http://localhost:42069/v1",
        .credential = .keyless,
        .dialect = .@"anthropic-messages/1",
    } }, &failure);
    var claude = (try inspectSavedConnection(init, dir, messages, gpa, &failure)).?;
    defer claude.deinit(gpa);
    try std.testing.expectEqual(@as(?protocol.Codec, .@"anthropic-messages/1"), claude.dialect);
    try std.testing.expectEqualStrings("/messages", claude.request_path.?.slice());
    try std.testing.expectError(error.SettingsInvalid, editSavedConnection(init, dir, messages, .{ .edit = .{
        .expected = claude.revision,
        .patch = .{ .dialect = .@"open-responses/1" },
    } }, &failure));

    const alpha = served_connection.Name.parse("alpha").?;
    const raw_alpha =
        \\[{
        \\ "name":"alpha", "label":"Alpha", "base_url":"https://example.test/v1",
        \\ "credential":{"kind":"key","source":{"kind":"command","command":"exit 1"},"placement":"bearer"},
        \\ "formats":[{"family":"responses","dialect":"openai-responses/3","path":"/custom","web_search":true}],
        \\ "headers":[], "refusals":[], "assign":[], "models":{"list":"openai"}
        \\}]
    ;
    try savedEdit(init, dir, "connections", raw_alpha, &failure);
    var before = (try inspectSavedConnection(init, dir, alpha, gpa, &failure)).?;
    defer before.deinit(gpa);
    try std.testing.expectError(error.SettingsInvalid, editSavedConnection(init, dir, alpha, .{ .edit = .{
        .expected = before.revision,
        .patch = .{ .dialect = .@"anthropic-messages/1" },
    } }, &failure));
    const edited = try editSavedConnection(init, dir, alpha, .{ .edit = .{
        .expected = before.revision,
        .patch = .{ .dialect = .@"open-responses/1" },
    } }, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(edited));
    var after = (try inspectSavedConnection(init, dir, alpha, gpa, &failure)).?;
    defer after.deinit(gpa);
    try std.testing.expectEqual(@as(?protocol.Codec, .@"open-responses/1"), after.dialect);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const doc = try saved(init, arena.allocator(), dir, settings, &failure);
    var expected = (try parse(arena.allocator(), raw_alpha, &failure)).array.items[0];
    try put(arena.allocator(), &expected.object.getPtr("formats").?.array.items[0], "dialect", .{ .string = "open-responses/1" });
    try expectJsonEqual(expected, lookup(doc, "connections").?.array.items[0]);
}

test "guided key setup saves the chosen endpoint and keeps settings only for the same service" {
    const Form = @import("sign_in_form.zig").Form;
    const Destination = @import("sign_in.zig").ApiDestination;
    const cases = [_]struct { base: []const u8, path: ?[]const u8 = null, next_path: ?[]const u8 = null, canonical: bool = false, responses: bool = true }{
        .{ .base = "https://gateway.test/v1" },
        .{ .base = "https://api.openai.com/v1", .path = "/custom" },
        .{ .base = "https://gateway.test", .path = "/v1/responses" },
        .{ .base = "https://gateway.test", .path = "/v1/responses", .next_path = "/responses" },
        .{ .base = "https://gateway.test/v1/responses" },
        .{ .base = "https://gateway.test/v1", .responses = false },
        .{ .base = "https://api.openai.com/v1", .canonical = true },
        .{ .base = "https://api.openai.com", .path = "/v1/responses", .canonical = true },
    };
    const gpa = std.testing.allocator;
    for (cases) |case| for ([_]Destination{ .builtin, .custom }) |destination| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        const init = initForTest(&arena, &env);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try testHostDir(&tmp, &path);
        try env.put("HOME", dir);
        var failure: start_report.Failure = undefined;
        const path_field = if (case.path) |value| try std.fmt.allocPrint(scratch, "\"path\":\"{s}\",", .{value}) else "";
        const responses = if (case.responses) try std.fmt.allocPrint(scratch, "{{\"family\":\"responses\",\"dialect\":\"open-responses/1\",{s}\"web_search\":false}},", .{path_field}) else "";
        const raw = try std.fmt.allocPrint(scratch,
            \\[{{"name":"openai","label":"Gateway","base_url":"{s}",
            \\ "credential":{{"kind":"key","placement":"x-api-key","source":{{"kind":"saved"}}}},
            \\ "formats":[{s}{{"family":"messages","dialect":"anthropic-messages/1","web_search":false}}],
            \\ "headers":[{{"name":"x-team","from":{{"kind":"literal","value":"blue"}}}}],
            \\ "refusals":[{{"status":403,"body_contains":"denied","means":"key_rejected"}}],
            \\ "assign":[{{"models":["group-*"],"family":"messages"}}],"models":{{"list":"openai"}}}},{s}]
        , .{ case.base, responses, @embedFile("connection_presets/anthropic.json") });
        try savedEdit(init, dir, "connections", raw, &failure);
        const form = try scratch.create(Form);
        form.init(try inspectConnection(init, dir), null);
        form.chooseEndpoint(destination);
        const base = "https://new.test/v2";
        if (destination == .custom) _ = form.base.set(base, base.len);
        const endpoint = try form.freezeEndpoint(scratch);
        _ = form.base.set("changed", 7);
        const current = if (case.next_path) |next| blk: {
            const edited = try std.mem.replaceOwned(u8, scratch, raw, case.path.?, next);
            try savedEdit(init, dir, "connections", edited, &failure);
            break :blk edited;
        } else raw;
        const expected: []const u8 = if (destination == .builtin) openai_endpoint else try std.mem.concat(scratch, u8, &.{ base, case.next_path orelse case.path orelse default_responses_path });
        const result = try editSavedConnection(init, dir, openai_name, .{ .key_login = .{ .endpoint = endpoint, .key = .{ .provided = "replacement-key" }, .publish = allowPublication } }, &failure);
        const identity = try result.committed.intended.?.identity(scratch);
        try std.testing.expectEqualStrings(expected, identity.endpoint);
        const settings = try scratch.create(hs.Settings);
        settings.* = .{};
        defer settings.deinit();
        const entries = lookup(try saved(init, scratch, dir, settings, &failure), "connections").?.array.items;
        const prior = (try parse(scratch, current, &failure)).array.items;
        try std.testing.expectEqual(2, entries.len);
        try expectJsonEqual(prior[1], entries[1]);
        if (!case.responses or (destination == .builtin and !case.canonical)) {
            try expectJsonEqual(try parse(scratch, try openAiConnectionText(scratch, splitEndpoint(expected), identity.key_file), &failure), entries[0]);
        } else {
            if (destination == .custom) {
                const connection = connectionOpenAi(settings);
                try std.testing.expectEqualStrings(base, connection.base_url);
                try std.testing.expectEqualStrings(case.next_path orelse case.path orelse default_responses_path, connection.endpointFor(.responses).?.requestPath());
                var buffer: [providers.Connected.max_url_bytes]u8 = undefined;
                const messages = try served_connection.resolveEndpoint(connection, connection.endpointFor(.messages).?, &buffer);
                try std.testing.expectEqualStrings(base ++ "/messages", messages.url);
                try put(scratch, &prior[0], "base_url", .{ .string = base });
            }
            try put(scratch, prior[0].object.getPtr("credential").?, "source", try fileKeySource(scratch, identity.key_file, &failure));
            try expectJsonEqual(prior[0], entries[0]);
        }
    };
}

test "format rules and ordered families survive edits, draft checks and guided key setup" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const scratch = memory.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&memory, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    try env.put("HOME", dir);
    var failure: start_report.Failure = undefined;
    const messages =
        \\{"family":"messages","dialect":"anthropic-messages/1","web_search":false},
    ;
    const rule =
        \\{"models":["group-*","exact"],"family":"responses"}
    ;
    for ([_]struct { extra: []const u8, rules: []const u8, custom: bool = true }{
        .{ .extra = messages, .rules = rule, .custom = false },
        .{ .extra = "", .rules = rule },
        .{ .extra = messages, .rules = "" },
        .{ .extra = messages, .rules = rule ++ "," ++
            \\{"models":"all","family":"messages"}
        },
    }) |case| {
        const raw = try std.fmt.allocPrint(scratch,
            \\[{{"name":"openai","label":"Gateway","base_url":"https://example.test/v1",
            \\ "credential":{{"kind":"key","placement":"x-api-key","source":{{"kind":"saved"}}}},
            \\ "formats":[{s}{{"family":"responses","dialect":"open-responses/1",{s}"web_search":true}}],
            \\ "headers":[{{"name":"x-team","from":{{"kind":"literal","value":"blue"}}}}],
            \\ "refusals":[{{"status":403,"body_contains":"denied","means":"key_rejected"}}],"assign":[{s}],"models":{{"list":"openai"}}}}]
        , .{ case.extra, if (case.custom) "\"path\":\"/custom\"," else "", case.rules });
        try savedEdit(init, dir, "connections", raw, &failure);
        var detail = (try inspectSavedConnection(init, dir, openai_name, gpa, &failure)).?;
        defer detail.deinit(gpa);
        try std.testing.expectEqual(null, detail.dialect);
        try std.testing.expectError(error.SettingsInvalid, editSavedConnection(init, dir, openai_name, .{ .edit = .{
            .expected = detail.revision,
            .patch = .{ .dialect = .@"openai-responses/2" },
        } }, &failure));
        const change: ConnectionChange = .{ .edit = .{ .expected = detail.revision, .patch = .{ .label = "Changed", .catalog_provider = .{ .set = "example" } } } };
        const draft = try prepareDraftConnection(init, scratch, dir, openai_name, change, &failure);
        const edited = try editSavedConnection(init, dir, openai_name, change, &failure);
        try std.testing.expect(edited == .committed);
        const settings = try scratch.create(hs.Settings);
        settings.* = .{};
        defer settings.deinit();
        const document = try saved(init, scratch, dir, settings, &failure);
        var served: hs.ProviderEntry(.api_key) = .{};
        try std.testing.expect(try servedOpenAi(settings, &served) != null);
        try std.testing.expectEqualStrings(if (case.custom) "https://example.test/v1/custom" else "https://example.test/v1/responses", served.endpoint.?.slice());
        const prior = (try parse(scratch, raw, &failure)).array.items[0];
        const candidate = lookup(try parse(scratch, draft.input.document, &failure), "connections").?.array.items[0];
        const committed = lookup(document, "connections").?.array.items[0];
        try expectJsonEqual(candidate, committed);
        try std.testing.expectEqualStrings("Changed", committed.object.get("label").?.string);
        const result = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://new.example/v2/", "replacement-key"), &failure);
        try std.testing.expect(result == .committed);
        const intended = &result.committed.intended.?;
        const identity = try intended.identity(scratch);
        try std.testing.expectEqualStrings(if (case.custom) "https://new.example/v2/custom" else "https://new.example/v2/responses", identity.endpoint);
        const after = try inspectConnection(init, dir);
        try std.testing.expectEqualStrings(identity.endpoint, after.endpoint.slice());
        try std.testing.expect(after.reusable());
        settings.deinit();
        settings.* = .{};
        const login = lookup(try saved(init, scratch, dir, settings, &failure), "connections").?.array.items[0];
        try std.testing.expectEqualStrings("Changed", lookup(login, "label").?.string);
        try std.testing.expectEqualStrings("x-api-key", lookup(login, "credential.placement").?.string);
        try std.testing.expectEqualStrings(identity.key_file, lookup(login, "credential.source.path").?.string);
        try std.testing.expectEqualStrings("https://new.example/v2", login.object.get("base_url").?.string);
        for ([_][]const u8{ "formats", "assign", "headers", "refusals" }) |field| {
            try expectJsonEqual(prior.object.get(field).?, committed.object.get(field).?);
            try expectJsonEqual(prior.object.get(field).?, login.object.get(field).?);
        }
        const later =
            \\[{"name":"openai","label":"Later","base_url":"http://localhost:8000",
            \\ "credential":{"kind":"none"},"headers":[],"refusals":[],"models":{"list":"openai"},
            \\ "formats":[{"family":"responses","dialect":"open-responses/1","path":"/later","web_search":false},
            \\ {"family":"messages","dialect":"anthropic-messages/1","web_search":false}],
            \\ "assign":[{"models":["changed-*"],"family":"messages"}]}]
        ;
        try savedEdit(init, dir, "connections", later, &failure);
        const assignment = try connectionAssignment(init, scratch, dir, intended);
        const launched = (try parse(scratch, std.mem.cutPrefix(u8, assignment, "connections=").?, &failure)).array.items[0];
        try std.testing.expect(std.mem.eql(u8, try encoded(scratch, login), try encoded(scratch, launched)));
    }
}

test "a key changed from the form keeps the header its connection saved" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const claude = served_connection.Name.parse("claude").?;
    const raw =
        \\[{
        \\ "name":"claude", "label":"Claude", "base_url":"https://api.anthropic.example/v1",
        \\ "credential":{"kind":"key","source":{"kind":"env","name":"OLD_KEY"},"placement":"x-api-key"},
        \\ "formats":[{"family":"messages","dialect":"anthropic-messages/1","web_search":false}],
        \\ "headers":[], "refusals":[], "assign":[], "models":{"list":"anthropic"}
        \\}]
    ;
    try savedEdit(init, dir, "connections", raw, &failure);
    var before = (try inspectSavedConnection(init, dir, claude, gpa, &failure)).?;
    defer before.deinit(gpa);
    _ = try editSavedConnection(init, dir, claude, .{ .edit = .{
        .expected = before.revision,
        .patch = .{ .credential = .{ .environment = "NEW_KEY" } },
    } }, &failure);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const doc = try saved(init, arena.allocator(), dir, settings, &failure);
    const credential = lookup(doc, "connections").?.array.items[0].object.get("credential").?.object;
    try std.testing.expectEqualStrings("x-api-key", credential.get("placement").?.string);
    try std.testing.expectEqualStrings("NEW_KEY", credential.get("source").?.object.get("name").?.string);
}

test "saved connection detail is safe to read offline and carries the entry revision" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = served_connection.Name.parse("local-endpoint").?;
    try std.testing.expectEqual(null, try inspectSavedConnection(init, dir, name, gpa, &failure));
    const added = try editSavedConnection(init, dir, name, .{ .add = .{
        .label = "Command endpoint",
        .base_url = "https://example.test/v1",
        .credential = .{ .command = "exit 1" },
        .dialect = .@"open-responses/1",
    } }, &failure);
    var before = (try inspectSavedConnection(init, dir, name, gpa, &failure)).?;
    defer before.deinit(gpa);
    try std.testing.expectEqual(name, before.name);
    try std.testing.expectEqual(.key, before.credential);
    try std.testing.expectEqualStrings("/responses", before.request_path.?.slice());
    try std.testing.expectEqual(@as(?protocol.Codec, .@"open-responses/1"), before.dialect);
    try std.testing.expectEqual(added.committed.expected.entry, before.revision);
    {
        var document_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const document = try std.Io.Dir.cwd().readFileAlloc(init.io, try std.fmt.bufPrint(&document_path, "{s}/host.json", .{dir}), arena.allocator(), .limited(hs.max_document_bytes));
        const written = try parse(arena.allocator(), document, &failure);
        const format = lookup(written, "connections").?.array.items[0].object.get("formats").?.array.items[0].object;
        try std.testing.expectEqualStrings("open-responses/1", format.get("dialect").?.string);
    }
    const edited = try editSavedConnection(init, dir, name, .{ .edit = .{
        .expected = before.revision,
        .patch = .{ .label = "Local endpoint", .base_url = "http://localhost:42069/v1", .credential = .keyless },
    } }, &failure);
    const rows = try inspectSavedConnections(init, dir, &failure);
    var after = (try inspectSavedConnection(init, dir, name, gpa, &failure)).?;
    defer after.deinit(gpa);
    try std.testing.expectEqualStrings("Command endpoint", before.label);
    try std.testing.expectEqualStrings("https://example.test/v1", before.base_url);
    try std.testing.expectEqualStrings(rows.slice()[0].label.slice(), after.label);
    try std.testing.expectEqualStrings("http://localhost:42069/v1", after.base_url);
    try std.testing.expectEqual(.keyless, after.credential);
    try std.testing.expectEqual(rows.slice()[0].credential, after.credential);
    try std.testing.expectEqual(edited.committed.expected.entry, after.revision);
    try std.testing.expectEqual(rows.slice()[0].revision, after.revision);
    try std.testing.expect(!rows.isRetired(name));
    try std.testing.expectEqual(after.revision, (try editSavedConnection(init, dir, name, .{ .remove = before.revision }, &failure)).conflict.?);

    const managed =
        \\[{
        \\ "name":"team", "label":"Team", "base_url":"https://chatgpt.com/backend-api/codex",
        \\ "credential":{"kind":"openai-device","client_id":"app_x","audience":"https://chatgpt.com/backend-api/codex"},
        \\ "formats":[{"family":"responses","dialect":"openai-responses/2","web_search":false}],
        \\ "headers":[], "refusals":[], "assign":[], "models":{"list":"catalog"}
        \\}]
    ;
    try savedEdit(init, dir, "connections", managed, &failure);
    const managed_rows = try inspectSavedConnections(init, dir, &failure);
    var managed_detail = (try inspectSavedConnection(init, dir, managed_rows.slice()[0].name, gpa, &failure)).?;
    defer managed_detail.deinit(gpa);
    try std.testing.expectEqual(.sign_in, managed_rows.slice()[0].credential);
    try std.testing.expectEqual(managed_rows.slice()[0].credential, managed_detail.credential);
    try std.testing.expect(managed_rows.isRetired(name));
}

test "Draft connection preview preserves saved fields and keeps a replacement key out of its document" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const scratch = memory.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&memory, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = served_connection.Name.parse("gateway").?;
    try savedEdit(init, dir, "connections",
        \\[{"name":"gateway","label":"Gateway","base_url":"https://old.example/v1",
        \\ "credential":{"kind":"key","placement":"bearer","source":{"kind":"saved"}},
        \\ "formats":[{"family":"responses","dialect":"openai-responses/3","path":"/custom","web_search":false}],
        \\ "headers":[{"name":"x-team","from":{"kind":"literal","value":"fixture"}}],
        \\ "refusals":[],"assign":[],"models":{"list":"openai","allow":["fixture-model"]}}]
    , &failure);
    const rows = try inspectSavedConnections(init, dir, &failure);
    const revision = rows.slice()[0].revision;
    const key = "synthetic-draft-key";
    const only_key = try prepareDraftConnection(init, scratch, dir, name, .{ .edit = .{
        .expected = revision,
        .patch = .{ .credential = .{ .pasted_key = key } },
    } }, &failure);
    try std.testing.expectEqualStrings(key, only_key.input.pasted_key);
    try std.testing.expectEqual(null, std.mem.indexOf(u8, only_key.input.document, key));
    try std.testing.expectEqual(null, only_key.credential_env_name);
    const draft = try prepareDraftConnection(init, scratch, dir, name, .{ .edit = .{
        .expected = revision,
        .patch = .{ .base_url = "https://draft.example/v1" },
    } }, &failure);
    var saved_variable: [credential_location.max_variable_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(credential_location.connectionKeyVariable("gateway", &saved_variable).?, draft.credential_env_name.?);
    const candidate = (try parse(scratch, draft.input.document, &failure)).object.get("connections").?.array.items[0];
    try std.testing.expectEqualStrings("https://draft.example/v1", candidate.object.get("base_url").?.string);
    try std.testing.expectEqualStrings("/custom", candidate.object.get("formats").?.array.items[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("x-team", candidate.object.get("headers").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("fixture-model", candidate.object.get("models").?.object.get("allow").?.array.items[0].string);
    const after = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(revision, after.slice()[0].revision);
    try std.testing.expectError(error.ConnectionSuperseded, prepareDraftConnection(init, scratch, dir, name, .{ .edit = .{
        .expected = @splat(0),
        .patch = .{},
    } }, &failure));
}

test "named settings publication serializes simultaneous CLI and entry edits" {
    const Worker = struct {
        init: std.process.Init,
        dir: []const u8,
        start: *std.Io.Event,
        job: union(enum) { cli, change: ConnectionChange },
        result: anyerror!ConnectionPublication = .unchanged,
        fn run(self: *@This()) void {
            self.start.waitUncancelable(self.init.io);
            var failure: start_report.Failure = undefined;
            self.result = switch (self.job) {
                .cli => run_cli: {
                    savedEdit(self.init, self.dir, "execution.backgroundAfterMs", "3", &failure) catch |err| break :run_cli err;
                    break :run_cli .unchanged;
                },
                .change => |change| editSavedConnection(self.init, self.dir, served_connection.Name.parse("alpha").?, change, &failure),
            };
        }
    };
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = served_connection.Name.parse("alpha").?;
    const add: ConnectionChange = .{ .add = .{ .label = "Alpha", .base_url = "http://localhost/v1", .credential = .keyless, .dialect = .@"open-responses/1" } };
    const first = try editSavedConnection(init, dir, name, add, &failure);
    const revision = first.committed.expected.entry;
    var start: std.Io.Event = .unset;
    var workers = [_]Worker{
        .{ .init = init, .dir = dir, .start = &start, .job = .cli },
        .{ .init = init, .dir = dir, .start = &start, .job = .{ .change = .{ .edit = .{ .expected = revision, .patch = .{ .label = "First" } } } } },
        .{ .init = init, .dir = dir, .start = &start, .job = .{ .change = .{ .edit = .{ .expected = revision, .patch = .{ .label = "Second" } } } } },
    };
    var threads: [workers.len]std.Thread = undefined;
    var started: usize = 0;
    errdefer {
        start.set(init.io);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&threads, &workers) |*thread, *worker| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
    start.set(init.io);
    for (threads) |thread| thread.join();
    started = 0;
    _ = try workers[0].result;
    const one = try workers[1].result;
    const two = try workers[2].result;
    try std.testing.expect((one == .committed and two == .conflict) or (one == .conflict and two == .committed));
    const winner = if (one == .committed) one.committed else two.committed;
    const loser = if (one == .conflict) one.conflict else two.conflict;
    try std.testing.expectEqual(winner.expected.entry, loser.?);
    const rows = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(winner.expected.entry, rows.slice()[0].revision);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    _ = try saved(init, arena.allocator(), dir, settings, &failure);
    try std.testing.expectEqual(@as(u64, 3), settings.execution.background_after_ms.value);
}

test "named settings keeps private key generations across uncertain publication and removal" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = served_connection.Name.parse("private").?;
    const key = "test-pasted-key-unique";
    const add: ConnectionIntent = .{ .named = .{ .name = name, .change = .{ .add = .{ .label = "Private", .base_url = "https://example.test/v1", .credential = .{ .pasted_key = key }, .dialect = .@"open-responses/1" } } } };
    try std.testing.expectError(error.InjectedCredentialWriteFailure, publishNamedConnection(init, dir, add, &failure, .{ .document = .write }));
    const cleanup_failure = try publishNamedConnection(init, dir, add, &failure, .{ .document = .write, .cleanup = error.AccessDenied });
    try std.testing.expectEqual(error.InjectedCredentialWriteFailure, cleanup_failure.failed.cause);
    try std.testing.expectEqual(error.AccessDenied, cleanup_failure.failed.cleanup.?.cause);
    const retained = cleanup_failure.failed.cleanup.?.key_file.slice();
    try std.testing.expect(try api_key.present(retained));
    const empty = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(@as(usize, 0), empty.slice().len);
    const uncertain = try publishNamedConnection(init, dir, add, &failure, .{ .document = .directory_sync });
    try std.testing.expectEqual(.unconfirmed, std.meta.activeTag(uncertain));
    const confirmed = try confirmSavedConnection(init, dir, uncertain.unconfirmed.check, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(confirmed));
    const target = try savedPath(init, arena.allocator(), dir);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, target, arena.allocator(), .limited(hs.max_document_bytes));
    try std.testing.expect(std.mem.indexOf(u8, bytes, key) == null);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    _ = try saved(init, arena.allocator(), dir, settings, &failure);
    const file = settings.connections.entries[0].value.credential.key.source.file;
    try std.testing.expect(!std.mem.eql(u8, file, retained));
    var stored: api_key.Key = .{};
    defer stored.wipe();
    try std.testing.expect(try api_key.read(file, &stored));
    try std.testing.expectEqualStrings(key, stored.slice());
    const removed = try publishNamedConnection(init, dir, .{ .named = .{ .name = name, .change = .{ .remove = confirmed.committed.expected.entry } } }, &failure, .{ .document = .directory_sync });
    try std.testing.expectEqual(.unconfirmed, std.meta.activeTag(removed));
    const settled = try confirmSavedConnection(init, dir, removed.unconfirmed.check, &failure);
    try std.testing.expectEqual(.retired, std.meta.activeTag(settled.committed.expected));
    const superseded = try confirmSavedConnection(init, dir, uncertain.unconfirmed.check, &failure);
    try std.testing.expectEqual(@as(?SavedRevision, null), superseded.conflict);
    try std.testing.expect(try api_key.read(file, &stored));
    try std.testing.expectEqual(.reserved, std.meta.activeTag(try publishNamedConnection(init, dir, add, &failure, .{})));
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "connections", try encoded(arena.allocator(), lookup(try parse(arena.allocator(), bytes, &failure), "connections").?), &failure));
}

test "named settings retirement suppresses shadowed OpenAI across the frozen settings handoff" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = openai_name;
    try env.put("HOME", dir);
    const login = testOpenAiKey("https://example.test/v1", "test-key");
    const saved_key = try editSavedConnection(init, dir, name, login, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(saved_key));
    try env.put("RUI_OPENAI_KEY_FILE", (try saved_key.committed.intended.?.identity(arena.allocator())).key_file);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var before = try freezeStart(init, .{ .dir = dir }, settings, &failure);
    defer before.deinit(gpa);
    settings.deinit();
    try intakeFrozen(init, before.bytes, dir, settings, &failure);
    try std.testing.expectEqual(name, settings.connections.entries[0].value.name);
    const rows = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expect(!rows.isRetired(name));
    try std.testing.expectEqual(name, saved_key.committed.name);
    try std.testing.expectEqual(rows.slice()[0].revision, saved_key.committed.expected.entry);
    const removed = try editSavedConnection(init, dir, name, .{ .remove = rows.slice()[0].revision }, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(removed));
    const after = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(@as(usize, 0), after.slice().len);
    try std.testing.expect(after.isRetired(name));
    try std.testing.expect((try editSavedConnection(init, dir, name, login, &failure)) == .reserved);
    try std.testing.expect(!after.isRetired(served_connection.Name.parse("codex").?));
    try std.testing.expectEqual(null, try inspectSavedConnection(init, dir, name, gpa, &failure));
    var readiness = provider_selection.Readinesses.initFill(.configured);
    try inspectConnections(init, dir, &readiness);
    try std.testing.expectEqual(.missing, readiness.get(name));
    for ([_]?[]const u8{ null, "{\"openai\":{},\"codex\":{}}" }) |providers_value| {
        if (providers_value) |value| try savedEdit(init, dir, "providers", value, &failure);
        settings.deinit();
        var frame = try freezeStart(init, .{ .dir = dir }, settings, &failure);
        defer frame.deinit(gpa);
        settings.deinit();
        const intent = try decodeStart(init, frame.bytes, dir, settings, &failure);
        try finishSources(init, settings, intent, &failure);
        try std.testing.expectEqual(@as(usize, 0), settings.connections.entries.len);
        try std.testing.expect(settings.providers.entries.openai == null);
        try std.testing.expect(settings.providers.entries.codex != null);
    }
    try savedEdit(init, dir, "retiredConnections", "[]", &failure);
    const connection = saved_key.committed.intended.?.entry.slice();
    const list = try std.fmt.allocPrint(arena.allocator(), "[{s}]", .{connection});
    try savedEdit(init, dir, "connections", list, &failure);
    try savedEdit(init, dir, "connections", null, &failure);
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "connections", list, &failure));
}

test "Host start saved edits below providers materialize the automatic set and only providers replaces it" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-host-start-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    const Start = enum { automatic, explicit };
    const Change = enum { endpoint, whole, unset };
    const cases = [_]struct { start: Start, change: Change, served: []const []const u8 }{
        .{ .start = .automatic, .change = .endpoint, .served = &.{ "codex", "openai" } },
        .{ .start = .automatic, .change = .whole, .served = &.{"chatgpt"} },
        .{ .start = .automatic, .change = .unset, .served = &.{} },
        .{ .start = .explicit, .change = .endpoint, .served = &.{ "codex", "chatgpt", "openai" } },
        .{ .start = .explicit, .change = .whole, .served = &.{"chatgpt"} },
        .{ .start = .explicit, .change = .unset, .served = &.{"chatgpt"} },
    };
    for (cases) |case| {
        errdefer std.debug.print("providers edit case {s} {s}\n", .{ @tagName(case.start), @tagName(case.change) });
        try private.writeFile(init.io, .{ .sub_path = "host.json", .data = switch (case.start) {
            .automatic => "{}",
            .explicit => "{\"providers\":{\"codex\":{},\"chatgpt\":{}}}",
        } });
        try private.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
        var failure: start_report.Failure = undefined;
        switch (case.change) {
            .endpoint => try savedEdit(init, dir, "providers.openai.endpoint", "https://example.test/v1", &failure),
            .whole => try savedEdit(init, dir, "providers", "{\"chatgpt\":{}}", &failure),
            .unset => try savedEdit(init, dir, "providers.codex", null, &failure),
        }
        const bytes = try private.readFileAlloc(init.io, "host.json", arena.allocator(), .limited(hs.max_document_bytes));
        const json = try parse(arena.allocator(), bytes, &failure);
        const providers_object = lookup(json, "providers").?;
        try std.testing.expectEqual(case.served.len, providers_object.object.count());
        for (case.served) |name| try std.testing.expect(providers_object.object.contains(name));
    }
}

test "Host start saved provider edits have one owner over the automatic set" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Start = enum { automatic, explicit };
    const Edit = enum { set_endpoint, set_whole, unset_codex, unset_openai, unset_codex_endpoint };
    const Row = struct { start: Start, edit: Edit, expected: [2]?[]const u8 };
    const rows = [_]Row{
        .{ .start = .automatic, .edit = .set_endpoint, .expected = .{ "{\"codex\":{},\"openai\":{\"endpoint\":\"https://example.test/v1\"}}", "{\"codex\":{},\"chatgpt\":{},\"openai\":{\"endpoint\":\"https://example.test/v1\"}}" } },
        .{ .start = .automatic, .edit = .set_whole, .expected = .{ "{\"chatgpt\":{}}", "{\"chatgpt\":{}}" } },
        .{ .start = .automatic, .edit = .unset_codex, .expected = .{ "{}", "{\"openai\":{},\"chatgpt\":{}}" } },
        .{ .start = .automatic, .edit = .unset_openai, .expected = .{ null, "{\"codex\":{},\"chatgpt\":{}}" } },
        .{ .start = .automatic, .edit = .unset_codex_endpoint, .expected = .{ null, null } },
        .{ .start = .explicit, .edit = .set_endpoint, .expected = .{ "{\"codex\":{},\"chatgpt\":{},\"openai\":{\"endpoint\":\"https://example.test/v1\"}}", "{\"codex\":{},\"chatgpt\":{},\"openai\":{\"endpoint\":\"https://example.test/v1\"}}" } },
        .{ .start = .explicit, .edit = .set_whole, .expected = .{ "{\"chatgpt\":{}}", "{\"chatgpt\":{}}" } },
        .{ .start = .explicit, .edit = .unset_codex, .expected = .{ "{\"chatgpt\":{}}", "{\"chatgpt\":{}}" } },
        .{ .start = .explicit, .edit = .unset_openai, .expected = .{ "{\"codex\":{},\"chatgpt\":{}}", "{\"codex\":{},\"chatgpt\":{}}" } },
        .{ .start = .explicit, .edit = .unset_codex_endpoint, .expected = .{ "{\"codex\":{},\"chatgpt\":{}}", "{\"codex\":{},\"chatgpt\":{}}" } },
    };
    const sets = [_][]const protocol.Provider{ &.{.codex}, &.{ .codex, .chatgpt, .openai } };
    for (rows) |row| {
        for (sets, 0..) |automatic, index| {
            errdefer std.debug.print("providers edit {s} {s} automatic set {d}\n", .{ @tagName(row.start), @tagName(row.edit), index });
            var failure: start_report.Failure = undefined;
            var document = try parse(arena.allocator(), switch (row.start) {
                .automatic => "{}",
                .explicit => "{\"providers\":{\"codex\":{},\"chatgpt\":{}}}",
            }, &failure);
            const whole = try parse(arena.allocator(), "{\"chatgpt\":{}}", &failure);
            const endpoint: std.json.Value = .{ .string = "https://example.test/v1" };
            switch (row.edit) {
                .set_endpoint => try editProviders(arena.allocator(), &document, "providers.openai.endpoint", endpoint, automatic),
                .set_whole => try editProviders(arena.allocator(), &document, "providers", whole, automatic),
                .unset_codex => try editProviders(arena.allocator(), &document, "providers.codex", null, automatic),
                .unset_openai => try editProviders(arena.allocator(), &document, "providers.openai", null, automatic),
                .unset_codex_endpoint => try editProviders(arena.allocator(), &document, "providers.codex.endpoint", null, automatic),
            }
            if (row.expected[index]) |expected| {
                const providers_object = lookup(document, "providers").?;
                try std.testing.expectEqualStrings(expected, try encoded(arena.allocator(), providers_object));
            } else try std.testing.expect(lookup(document, "providers") == null);
        }
    }
}

test "Host start saved openai edit carries a usable key into the saved automatic set" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-host-start-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    var key_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const key_file = try std.fmt.bufPrint(&key_root, "{s}/openai.key", .{dir});
    try api_key.install(key_file, "sk-synthetic-usable-key");
    try environment.put(credential_location.variable(.openai), key_file);
    try private.writeFile(init.io, .{ .sub_path = "host.json", .data = "{}" });
    try private.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
    var failure: start_report.Failure = undefined;
    try savedEdit(init, dir, "providers.openai.endpoint", "https://example.test/v1", &failure);
    const bytes = try private.readFileAlloc(init.io, "host.json", arena.allocator(), .limited(hs.max_document_bytes));
    const json = try parse(arena.allocator(), bytes, &failure);
    const providers_object = lookup(json, "providers").?;
    try std.testing.expectEqual(@as(usize, 2), providers_object.object.count());
    try std.testing.expect(providers_object.object.contains("codex") and providers_object.object.contains("openai"));
}

test "a document without connections adds none: OpenAI stays with the built-in selection" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home = try tmp.dir.createDirPathOpen(std.testing.io, "home", .{});
    defer home.close(std.testing.io);
    var home_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_path = home_root[0..try home.realPath(std.testing.io, &home_root)];
    try environment.put("HOME", home_path);
    const init = initForTest(&arena, &environment);
    var config = try home.createDirPathOpen(init.io, ".config/rui", .{ .permissions = .fromMode(0o700) });
    defer config.close(init.io);
    var key_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const key_file = try std.fmt.bufPrint(&key_root, "{s}/.config/rui/openai.key", .{home_path});
    try api_key.install(key_file, "sk-synthetic-automatic-key");
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    try hs.apply(settings, arena.allocator(), "{}", .file, checks, &failure);
    var connected: providers.Connected = .{ .allocator = init.gpa };
    defer connected.wipe();
    try std.testing.expect((try resolveConnections(init, settings, &connected, .admission)) == null);
    try std.testing.expectEqual(@as(usize, 0), connected.len);
}

test "SH-176 a connection under a non-built-in name is served at its own URL and key, and one under a built-in name supersedes that provider's entry" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try environment.put("HOME", "/nonexistent-home");
    try environment.put("RUI_TEST_CONNECTION_KEY", "sk-synthetic-connection-key-0001");
    const init = initForTest(&arena, &environment);
    const connection_text = "{{\"name\":\"{s}\",\"label\":\"Alpha\",\"base_url\":\"https://alpha.example/v1\",\"credential\":{{\"kind\":\"key\",\"source\":{{\"kind\":\"env\",\"name\":\"RUI_TEST_CONNECTION_KEY\"}},\"placement\":\"bearer\"}},\"headers\":[],\"refusals\":[],\"formats\":[{{\"family\":\"responses\",\"dialect\":\"openai-responses/3\",\"web_search\":false}}],\"assign\":[],\"models\":{{\"list\":\"openai\"}}}}";
    inline for (.{ "alpha", "openai" }) |name| {
        const settings = try gpa.create(hs.Settings);
        defer gpa.destroy(settings);
        settings.* = .{};
        defer settings.deinit();
        var failure: start_report.Failure = undefined;
        const document = try std.fmt.allocPrint(arena.allocator(), "{{\"providers\":{{\"openai\":{{\"key\":{{\"env\":\"RUI_TEST_UNSET_PROVIDER_KEY\"}}}}}},\"connections\":[" ++ connection_text ++ "]}}", .{name});
        try hs.apply(settings, arena.allocator(), document, .file, checks, &failure);
        var connected: providers.Connected = .{ .allocator = init.gpa };
        defer connected.wipe();
        try std.testing.expect((try resolveConnections(init, settings, &connected, .admission)) == null);
        try std.testing.expectEqual(@as(usize, 1), connected.len);
        const entry = &connected.entries[0];
        try std.testing.expectEqualStrings(name, entry.name.slice());
        try std.testing.expectEqualStrings("https://alpha.example/v1/responses", entry.formats.only().url);
        try std.testing.expectEqualStrings("sk-synthetic-connection-key-0001", entry.key.bytes[0..entry.key.len]);
        supersedeProviders(settings);
        try std.testing.expectEqual(std.mem.eql(u8, name, "openai"), settings.providers.entries.openai == null);
    }
}

test "Host start refused JSON input allocations erase secret bytes before release" {
    const Observer = struct {
        child: std.mem.Allocator,
        stale: bool = false,
        frees: usize = 0,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.child.rawAlloc(len, alignment, ret);
        }
        fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.stale = self.stale or std.mem.indexOf(u8, bytes, "never-release-secret") != null;
            self.frees += 1;
            self.child.rawFree(bytes, alignment, ret);
        }
    };
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var observer: Observer = .{ .child = gpa };
    var init = initForTest(&arena, &environment);
    init.gpa = observer.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    try private.writeFile(init.io, .{ .sub_path = "value.json", .data = "{\"value\":\"never-release-secret\"}" });
    const value = try std.fmt.allocPrint(arena.allocator(), "@{s}/value.json", .{dir});
    var failure: start_report.Failure = undefined;
    try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, "providers.openai.key", value, &failure));
    try std.testing.expect(observer.frees > 0);
    try std.testing.expect(!observer.stale);
}

test "Host start unset retains exact provider sets and selected Store arms" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer private.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try private.realPath(init.io, &root)];
    var failure: start_report.Failure = undefined;
    try savedEdit(init, dir, "providers.openai.endpoint", "https://example.test/responses", &failure);
    try savedEdit(init, dir, "providers.openai.endpoint", null, &failure);
    var shown: std.Io.Writer.Allocating = .init(gpa);
    defer shown.deinit();
    try showSaved(init, dir, &shown.writer, &failure);
    var json = try parse(arena.allocator(), shown.written(), &failure);
    try std.testing.expect(lookup(json, "providers.openai") != null);
    try std.testing.expect(lookup(json, "providers.codex") != null);
    try savedEdit(init, dir, "providers.openai", null, &failure);
    shown.clearRetainingCapacity();
    try showSaved(init, dir, &shown.writer, &failure);
    json = try parse(arena.allocator(), shown.written(), &failure);
    try std.testing.expect(lookup(json, "providers") != null);
    try std.testing.expect(lookup(json, "providers.openai") == null);
    try std.testing.expect(lookup(json, "providers.codex") != null);
    try savedEdit(init, dir, "store.mysql.url", "env:MYSQL_TEST_URL", &failure);
    try savedEdit(init, dir, "store.mysql.url", null, &failure);
    shown.clearRetainingCapacity();
    try showSaved(init, dir, &shown.writer, &failure);
    json = try parse(arena.allocator(), shown.written(), &failure);
    try std.testing.expect(lookup(json, "store.mysql") != null);
    try std.testing.expect(lookup(json, "store.sqlite") == null);
}

const HostLaunchResult = @import("host_launch.zig").Result;
extern "c" fn rui_launch_detached_reported(executable: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize, settings_read: c_int, startup_read: *c_int, report_read: *c_int, launched_pid: *c_int, launched_started: *c_ulonglong) c_int;
pub const Progress = struct { context: *anyopaque, report: *const fn (*anyopaque, []const u8) void };
pub const Spawn = struct { dir: []const u8, settings_file: ?[]const u8 = null, assignments: []const []const u8 = &.{}, frozen: ?[]const u8 = null };

pub fn restartSources(allocator: std.mem.Allocator, sources: Spawn) !Spawn {
    return .{ .dir = sources.dir, .settings_file = sources.settings_file, .assignments = try allocator.dupe([]const u8, sources.assignments) };
}

pub const Ops = struct {
    context: ?*anyopaque = null,
    observe: *const fn (?*anyopaque, std.Io, *const platform.Paths, ?i128) @import("protocol_reply.zig").HostStatus = nativeObserve,
    launch: *const fn (?*anyopaque, [*:0]const u8, [*:null]const ?[*:0]const u8, usize, c_int, *c_int, *c_int, *c_int, *c_ulonglong) c_int = nativeLaunch,
    verify: *const fn (?*anyopaque, std.Io, *const platform.Paths, c_int, u64, []const u8, ?i128, *@import("protocol_reply.zig").HostInfoFacts) bool = nativeVerify,
    read: *const fn (?*anyopaque, c_int, []u8) isize = nativeRead,
    now: *const fn (?*anyopaque, std.Io) i96 = nativeNow,
    pause: *const fn (?*anyopaque, std.Io, u64) anyerror!void = nativePause,

    fn nativeObserve(_: ?*anyopaque, io: std.Io, paths: *const platform.Paths, until: ?i128) @import("protocol_reply.zig").HostStatus {
        return @import("client.zig").hostStatus(io, .{ .bound = paths }, until);
    }
    fn nativeLaunch(_: ?*anyopaque, executable: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize, settings_read: c_int, startup_read: *c_int, report_read: *c_int, pid: *c_int, started: *c_ulonglong) c_int {
        return rui_launch_detached_reported(executable, argv, argc, settings_read, startup_read, report_read, pid, started);
    }
    fn nativeVerify(_: ?*anyopaque, io: std.Io, paths: *const platform.Paths, pid: c_int, started: u64, executable: []const u8, until: ?i128, facts: *@import("protocol_reply.zig").HostInfoFacts) bool {
        if (pid <= 0 or started == 0) return false;
        const observed = @import("client.zig").observeHostProcess(io, .{ .bound = paths }, until) catch return false;
        if (observed.pid != pid) return false;
        const identity = @import("host_identity.zig");
        var snapshot = identity.snapshot(std.heap.c_allocator, observed.pid) catch return false;
        defer snapshot.deinit(std.heap.c_allocator);
        if (!identity.matchesLaunch(pid, started, &snapshot, executable)) return false;
        facts.* = observed.ready;
        return true;
    }
    fn nativeRead(_: ?*anyopaque, fd: c_int, bytes: []u8) isize {
        return transfer.Ops.nativeRead(null, fd, bytes);
    }
    fn nativeNow(_: ?*anyopaque, io: std.Io) i96 {
        return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    }
    fn nativePause(_: ?*anyopaque, io: std.Io, ns: u64) !void {
        try std.Io.sleep(io, .fromNanoseconds(ns), .awake);
    }
};

pub fn launchFailure(result: *HostLaunchResult, kind: HostLaunchResult.Cause.Kind, err: anyerror, store: ?[]const u8) void {
    result.outcome = .{ .failed = .{ .cause = .{ .kind = kind, .err = err }, .store = .{ .len = 0 } } };
    if (store) |canonical| result.outcome.failed.store.set(canonical) catch unreachable;
}

pub fn handoverFailed(result: *HostLaunchResult, selected: @import("host_activation.zig").Selected) void {
    switch (selected) {
        .failed => launchFailure(result, .setup, error.HostRestartFailed, null),
        .outcome => |outcome| if (outcome == .refused) {
            launchFailure(result, .child_refused, error.HostStartupFailed, null);
        } else {
            const err: anyerror = if (@import("caller_exit.zig").selectedHandover(selected) == .unconfirmed) error.HostRestartUnconfirmed else error.HostRestartFailed;
            launchFailure(result, .setup, err, null);
        },
    }
    result.outcome.failed.detail = .{ .handover = selected };
}

test "SH-132 a failed Store entry reports its stage and cause as an ordinary failure" {
    const host_launch = @import("host_launch.zig");
    var result: HostLaunchResult = .failed(.setup, error.HostRestartUnconfirmed);
    handoverFailed(&result, .{ .failed = .of(.observation, error.OutOfMemory) });
    try std.testing.expectEqual(error.HostRestartFailed, result.outcome.failed.cause.err);
    try std.testing.expectEqualStrings("observation failed", result.summary().failed.words());
    var bytes: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try host_launch.writeDiagnostics(&result, &writer, 0);
    try std.testing.expectEqualStrings("Host handover: failed at observation (OutOfMemory): could not confirm this Host; inspect with its owning client, then retry.\n", writer.buffered());
}

fn launchRefusal(init: std.process.Init, result: *HostLaunchResult, failure: start_report.Failure, selector: []const u8) void {
    launchFailure(result, if (failure.code == .store_schema_behind) .store_format else if (failure.code == .store_fenced) .store_identity else .child_refused, if (failure.code == .store_fenced) error.StoreIdentityMismatch else error.HostStartupFailed, selector);
    setRefusal(init, result, failure, selector);
}

pub fn launchReady(result: *HostLaunchResult, ready: @import("protocol_reply.zig").HostInfoFacts, paths: *const platform.Paths, adopted: bool) void {
    result.outcome = .{ .ready = .{ .facts = ready, .selector = .{ .len = 0 }, .diagnostics_directory = .{ .len = 0 }, .adopted = adopted } };
    result.outcome.ready.selector.set(paths.selector()) catch unreachable;
    result.outcome.ready.diagnostics_directory.set(paths.diagnosticsDirectory()) catch unreachable;
}

pub const ProviderIntent = settings_handoff.ProviderIntent;

pub fn readSources(init: std.process.Init, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure) !ProviderIntent {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, request.dir, &canonical);
    return readSourcesAt(init, directory, request, settings, failure, null);
}

fn readSourcesAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, source: ?*?[]u8) !ProviderIntent {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const document = try @import("host_settings_file.zig").read(init.io, init.gpa, memory.allocator(), directory, settings, checks, failure, source);
    var intent: ProviderIntent = if (document == .object and document.object.contains("providers")) .explicit else .automatic;
    if (request.settings_file) |file| {
        if (try readDocumentAt(init, file, settings, failure)) intent = .explicit;
    }
    for (request.assignments) |assignment| {
        const equals = std.mem.indexOfScalar(u8, assignment, '=') orelse return invalid(failure, "settings", "--set requires PATH=VALUE");
        const path = assignment[0..equals];
        const selects_providers = std.mem.eql(u8, path, "providers") or std.mem.startsWith(u8, path, "providers.");
        if (selects_providers and intent == .automatic) try assign(settings, init.gpa, "providers", "{}", failure);
        try input(init, settings, path, assignment[equals + 1 ..], failure);
        if (selects_providers) intent = .explicit;
    }
    try hs.checkRetiredConnections(settings, failure);
    return intent;
}

pub fn finishSources(init: std.process.Init, settings: *hs.Settings, intent: ProviderIntent, failure: *start_report.Failure) !void {
    if (intent == .automatic) try defaultProviders(init, settings, failure);
    suppressRetiredProviders(settings);
}

pub const Cwd = struct {
    io: std.Io,
    path: ?[]const u8 = null,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,

    fn get(self: *Cwd) ?[]const u8 {
        if (self.path == null) self.path = self.buffer[0 .. std.Io.Dir.cwd().realPath(self.io, &self.buffer) catch return null];
        return self.path;
    }
};

pub fn anchorTyped(gpa: std.mem.Allocator, cwd: *Cwd, request: Spawn, failure: *start_report.Failure) !Spawn {
    var anchored = request;
    if (request.settings_file) |file| {
        if (hs.relativeDocument(file)) anchored.settings_file = try std.fs.path.join(gpa, &.{ try cwdBase(cwd, "settings", failure), file });
    }
    const assignments = try gpa.alloc([]const u8, request.assignments.len);
    for (request.assignments, assignments) |assignment, *out| out.* = try anchorAssignment(gpa, cwd, assignment, failure);
    anchored.assignments = assignments;
    return anchored;
}

fn cwdBase(cwd: *Cwd, leaf: []const u8, failure: *start_report.Failure) error{SettingsInvalid}![]const u8 {
    if (cwd.get()) |path| return path;
    var buffer: [start_report.max_refusal_message_bytes]u8 = undefined;
    const reason = "the current directory no longer exists, so a relative path has no base; give an absolute path";
    failure.* = .init(.settings_invalid, std.fmt.bufPrint(&buffer, "{s}: {s}", .{ leaf, reason }) catch "settings: " ++ reason);
    return error.SettingsInvalid;
}

fn anchorAssignment(gpa: std.mem.Allocator, cwd: *Cwd, assignment: []const u8, failure: *start_report.Failure) ![]const u8 {
    const named = hs.relativeFile(assignment) orelse return assignment;
    return std.fmt.allocPrint(gpa, "{s}={s}{s}", .{ named.setting, named.prefix, try std.fs.path.join(gpa, &.{ try cwdBase(cwd, named.setting, failure), named.file }) });
}

fn readDetachedAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, source: ?*?[]u8) !ProviderIntent {
    if (request.settings_file) |file| {
        if (std.mem.eql(u8, file, "-")) return invalid(failure, "settings", "a Host started by bare rui or rui host start has no stdin; pass a document on stdin with rui host serve --settings -");
        if (!std.fs.path.isAbsolute(file)) return invalid(failure, "settings", relative);
    }
    for (request.assignments) |assignment| {
        const equals = std.mem.indexOfScalar(u8, assignment, '=') orelse return invalid(failure, "settings", "--set requires PATH=VALUE");
        const value = assignment[equals + 1 ..];
        if (std.mem.startsWith(u8, value, "@") and !std.fs.path.isAbsolute(value[1..])) return invalid(failure, "settings", "@FILE " ++ relative);
    }
    const intent = try readSourcesAt(init, directory, request, settings, failure, source);
    try detachedValue(settings, failure);
    return intent;
}

fn detachedValue(settings: *const hs.Settings, failure: *start_report.Failure) !void {
    if (settings.interface.lifetime.value == .stdin) return invalid(failure, "interface.lifetime", "a Host started by bare rui or rui host start has no stdin; use detached, or run rui host serve");
    try detachedPaths(settings, failure);
}

fn detachedPaths(settings: *const hs.Settings, failure: *start_report.Failure) !void {
    var name: LeafName = .{};
    if (relativeLeaf(hs.Settings, settings, &name)) {
        var buffer: [start_report.max_refusal_message_bytes]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{s}: {s}", .{ name.slice(), relative }) catch "settings: " ++ relative;
        failure.* = .init(.settings_invalid, message);
        return error.SettingsInvalid;
    }
    return;
}

const relative = "a Host started in / has no base for a relative path; give an absolute path";

const LeafName = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,
    fn push(self: *LeafName, part: []const u8) void {
        const dot: usize = if (self.len == 0) 0 else 1;
        if (self.len + dot + part.len > self.bytes.len) return;
        if (dot == 1) self.bytes[self.len] = '.';
        @memcpy(self.bytes[self.len + dot ..][0..part.len], part);
        self.len += dot + part.len;
    }
    fn slice(self: *const LeafName) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn relativeLeaf(comptime T: type, value: *const T, name: *LeafName) bool {
    const at = name.len;
    if (relativeBelow(T, value, name)) return true;
    name.len = at;
    return false;
}

fn relativeConnections(value: *const @import("connection.zig").Connections, name: *LeafName) bool {
    const at = name.len;
    for (value.entries) |*entry| {
        const key = switch (entry.value.credential) {
            .key => |*key| key,
            else => continue,
        };
        const file = switch (key.source) {
            .file => |path| path,
            else => continue,
        };
        if (!std.fs.path.isAbsolute(file)) {
            name.len = at;
            name.push("connections");
            return true;
        }
    }
    return false;
}

fn relativeBelow(comptime T: type, value: *const T, name: *LeafName) bool {
    if (@typeInfo(T) == .optional) {
        const present = hs.presentOf(value) orelse return false;
        return relativeLeaf(hs.Held(T), present, name);
    }
    if (T == @import("connection.zig").Connections) return relativeConnections(value, name);
    const at = name.len;
    if (@hasDecl(T, "kind")) {
        return switch (T.kind) {
            .path => !(value.anchored or (value.slice().len == 0 and T.allow_empty) or std.fs.path.isAbsolute(value.slice())),
            .secret => switch (value.source) {
                .file => |*file| relativeLeaf(@TypeOf(file.*), file, name),
                else => false,
            },
            .named => for (value.names[0..value.len], value.values[0..value.len]) |*entry_name, *entry| {
                name.len = at;
                name.push(entry_name.slice());
                if (relativeLeaf(T.Child, entry, name)) break true;
            } else false,
            .providers => relativeLeaf(T.Table, &value.entries, name),
            else => false,
        };
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types) |field, Field| {
            name.len = at;
            name.push(comptime hs.camel(field));
            if (relativeLeaf(Field, &@field(value, field), name)) return true;
        },
        .@"union" => switch (value.*) {
            inline else => |*payload, tag| {
                name.push(comptime hs.camel(@tagName(tag)));
                return relativeLeaf(@TypeOf(payload.*), payload, name);
            },
        },
        else => @compileError("not a Host settings kind"),
    }
    return false;
}

pub fn checkStart(init: std.process.Init, request: Spawn, failure: *start_report.Failure) !void {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    _ = try readStart(init, request, settings, failure);
}

pub fn freezeStart(init: std.process.Init, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure) !settings_handoff.Owned {
    return freezeStartWithCheckpoint(init, request, settings, failure, null);
}

fn freezeStartWithCheckpoint(init: std.process.Init, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, pending: ?*?checkpoint.Pending) !settings_handoff.Owned {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, request.dir, &canonical);
    if (pending) |slot| {
        if (request.settings_file == null and request.assignments.len == 0) {
            slot.* = checkpoint.Pending.begin(init.io, init.gpa, directory) catch |err| result: {
                reportCheckpointFailure(err);
                break :result null;
            };
        }
    }
    const source = if (pending) |slot| if (slot.*) |*candidate| &candidate.document else null else null;
    const intent = try readStartAt(init, directory, request, settings, failure, source);
    return settings_handoff.freeze(init.gpa, directory, settings, intent, failure);
}

pub fn decodeStart(init: std.process.Init, bytes: []const u8, selected: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !ProviderIntent {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, selected, &canonical);
    const intent = try settings_handoff.decode(bytes, directory, settings, init.gpa, checks, failure);
    try detachedValue(settings, failure);
    try anchorPlacement(init, settings, directory, failure);
    return intent;
}

pub fn intakeFrozen(init: std.process.Init, bytes: []const u8, selected: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !void {
    const intent = try decodeStart(init, bytes, selected, settings, failure);
    try finishDetached(init, settings, intent, failure);
}

pub fn finishDetached(init: std.process.Init, settings: *hs.Settings, intent: ProviderIntent, failure: *start_report.Failure) !void {
    try finishSources(init, settings, intent, failure);
    try resolveProviders(init, settings, failure);
}

fn readStart(init: std.process.Init, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure) !ProviderIntent {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, request.dir, &canonical);
    return readStartAt(init, directory, request, settings, failure, null);
}

fn readStartAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, source: ?*?[]u8) !ProviderIntent {
    const intent = try readDetachedAt(init, directory, request, settings, failure, source);
    try anchorPlacement(init, settings, directory, failure);
    if (request.settings_file == null and request.assignments.len == 0) return intent;
    const saved_settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(saved_settings);
    saved_settings.* = .{};
    defer saved_settings.deinit();
    _ = try readSourcesAt(init, directory, .{ .dir = directory }, saved_settings, failure, null);
    try anchorPlacement(init, saved_settings, directory, failure);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var comparison: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer comparison.deinit();
    const current = try complete(comparison.allocator(), settings, failure);
    const persisted = try complete(comparison.allocator(), saved_settings, failure);
    for ([_][]const u8{ "store", "interface.dir" }) |path| {
        const a = try encoded(comparison.allocator(), lookup(current, path).?);
        const b = try encoded(comparison.allocator(), lookup(persisted, path).?);
        if (!std.mem.eql(u8, a, b)) {
            failure.* = .init(.settings_invalid, "unsaved Store or interface placement cannot be found by later clients; save it with rui host set --store DIR, then retry");
            return error.SettingsInvalid;
        }
    }
    return intent;
}

pub noinline fn spawn(init: std.process.Init, typed: Spawn, ops: Ops, progress: ?Progress, result: *HostLaunchResult) void {
    const settings = init.gpa.create(hs.Settings) catch |err| return launchFailure(result, .setup, err, null);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var reach_failure: start_report.Failure = .init(.settings_invalid, "settings: could not be read");
    if (preflight(init, typed, ops, settings, &reach_failure, result) == .settled) return;
    var wiping: secret_value.WipingAllocator = .{ .backing = std.heap.c_allocator };
    var anchoring: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer anchoring.deinit();
    var cwd: Cwd = .{ .io = init.io };
    var frozen: ?settings_handoff.Owned = null;
    defer if (frozen) |*owned_frame| owned_frame.deinit(init.gpa);
    var pending: ?checkpoint.Pending = null;
    defer if (pending) |*candidate| candidate.deinit(init.gpa);
    const request = admitStart(init, anchoring.allocator(), &cwd, typed, settings, &reach_failure, &frozen, &pending) catch |err| {
        var canonical: [protocol.max_store_bytes]u8 = undefined;
        launchFailure(result, .child_refused, if (err == error.SettingsInvalid) error.HostStartupFailed else err, platform.canonicalStoreDestination(init.io, typed.dir, &canonical) catch null);
        setRefusal(init, result, reach_failure, typed.dir);
        return;
    };
    const frame_bytes = typed.frozen orelse frozen.?.bytes;
    var paths = platform.placementPaths(init.io, settings) catch |err| return launchFailure(result, .store_access, err, null);
    paths.host_directory.set((settings_handoff.inspect(frame_bytes) catch unreachable).directory) catch unreachable;
    launchChild(init, request, ops, progress, result, &paths, frame_bytes, &pending) catch |err| return launchFailure(result, .setup, err, paths.selector());
}

const Preflight = enum { launch, settled };

fn preflight(init: std.process.Init, typed: Spawn, ops: Ops, settings: *hs.Settings, reach_failure: *start_report.Failure, result: *HostLaunchResult) Preflight {
    const io = init.io;
    if (typed.frozen) |bytes| {
        _ = decodeStart(init, bytes, typed.dir, settings, reach_failure) catch |err| {
            launchFailure(result, .child_refused, err, null);
            setRefusal(init, result, reach_failure.*, typed.dir);
            return .settled;
        };
    }
    const selection = platform.resolveClientSelection(typed.dir);
    var resolved = selectedPaths(io, typed, settings, selection) catch {
        launchFailure(result, .store_access, error.StoreAccessFailed, null);
        return .settled;
    };
    const status: HostStatus = if (resolved) |*paths| ops.observe(ops.context, io, paths, null) else .unavailable;
    switch (launchDecision(status, selection)) {
        .fenced => |refusal| {
            launchFailure(result, .setup, error.StoreAlreadyOwned, null);
            result.outcome.failed.detail = .{ .refusal = refusal };
        },
        .launch => return .launch,
        .ready => |ready| launchReady(result, ready, &resolved.?, true),
        .failure => |failure| launchFailure(result, failure.kind, failure.err, null),
    }
    return .settled;
}

const HostStatus = @import("protocol_reply.zig").HostStatus;

const LaunchDecision = union(enum) {
    fenced: start_report.Failure,
    launch,
    ready: @import("protocol_reply.zig").HostInfoFacts,
    failure: struct { kind: HostLaunchResult.Cause.Kind, err: anyerror },
};

fn launchDecision(status: HostStatus, selection: std.meta.Tag(platform.ClientSelection)) LaunchDecision {
    return switch (status) {
        .ready => |ready| .{ .ready = ready },
        .fenced => |fence| .{ .fenced = fence.refusal() },
        .incompatible => .{ .failure = .{ .kind = .incompatible, .err = error.IncompatibleHost } },
        .access_failure => .{ .failure = .{ .kind = .store_access, .err = error.StoreAccessFailed } },
        .unavailable, .owned_unavailable => switch (selection) {
            .directory => .launch,
            .mysql => .{ .failure = .{ .kind = .mysql_unavailable, .err = error.MysqlHostUnavailable } },
        },
    };
}

test "a launcher starts a Host only when none answers for a directory Store" {
    const ready: HostStatus = .{ .ready = .{ .store = .{}, .instance = undefined, .active_capacity = 1, .started_at = 0, .custody_occupied = 0, .paused = false, .capabilities = undefined } };
    const store_access: LaunchDecision = .{ .failure = .{ .kind = .store_access, .err = error.StoreAccessFailed } };
    const incompatible: LaunchDecision = .{ .failure = .{ .kind = .incompatible, .err = error.IncompatibleHost } };
    const mysql_unavailable: LaunchDecision = .{ .failure = .{ .kind = .mysql_unavailable, .err = error.MysqlHostUnavailable } };
    const Case = struct { status: HostStatus, selection: std.meta.Tag(platform.ClientSelection), want: LaunchDecision };
    for ([_]Case{
        .{ .status = ready, .selection = .directory, .want = .{ .ready = ready.ready } },
        .{ .status = ready, .selection = .mysql, .want = .{ .ready = ready.ready } },
        .{ .status = .unavailable, .selection = .directory, .want = .launch },
        .{ .status = .owned_unavailable, .selection = .directory, .want = .launch },
        .{ .status = .unavailable, .selection = .mysql, .want = mysql_unavailable },
        .{ .status = .owned_unavailable, .selection = .mysql, .want = mysql_unavailable },
        .{ .status = .incompatible, .selection = .directory, .want = incompatible },
        .{ .status = .incompatible, .selection = .mysql, .want = incompatible },
        .{ .status = .access_failure, .selection = .directory, .want = store_access },
        .{ .status = .access_failure, .selection = .mysql, .want = store_access },
    }) |case| {
        const decision = launchDecision(case.status, case.selection);
        try std.testing.expectEqual(std.meta.activeTag(case.want), std.meta.activeTag(decision));
        if (case.want == .failure) {
            try std.testing.expectEqual(case.want.failure.kind, decision.failure.kind);
            try std.testing.expectEqual(case.want.failure.err, decision.failure.err);
        }
    }
}

fn selectedPaths(io: std.Io, typed: Spawn, settings: *hs.Settings, selection: platform.ClientSelection) !?platform.Paths {
    var resolved: platform.Paths = (if (typed.frozen != null) platform.placementPaths(io, settings) else if (selection == .mysql) selection.paths(io) else existingPlacement(io, typed.dir)) catch |err| switch (err) {
        error.FileNotFound, error.SettingsInvalid => return null,
        else => return err,
    };
    if (typed.frozen) |bytes| resolved.host_directory.set((settings_handoff.inspect(bytes) catch unreachable).directory) catch unreachable;
    return resolved;
}

fn admitStart(init: std.process.Init, arena: std.mem.Allocator, cwd: *Cwd, typed: Spawn, settings: *hs.Settings, reach_failure: *start_report.Failure, frozen: *?settings_handoff.Owned, pending: *?checkpoint.Pending) !Spawn {
    const anchored = try anchorTyped(arena, cwd, typed, reach_failure);
    if (typed.frozen == null) frozen.* = try freezeStartWithCheckpoint(init, anchored, settings, reach_failure, pending);
    return anchored;
}

const ServeArgv = struct {
    argv: [:null]?[*:0]const u8,
    directory: [:0]u8,
    settings_file: ?[:0]u8 = null,
    owned: usize = 0,
    first: usize,

    fn init(gpa: std.mem.Allocator, executable: [:0]const u8, directory: []const u8, request: Spawn) !ServeArgv {
        const first: usize = if (request.settings_file == null) 5 else 7;
        const provenance_argc = first + 2 * request.assignments.len;
        var self: ServeArgv = .{ .argv = try gpa.allocSentinel(?[*:0]const u8, provenance_argc + 2, null), .directory = undefined, .first = first };
        errdefer gpa.free(self.argv);
        self.directory = try gpa.dupeSentinel(u8, directory, 0);
        errdefer self.deinitValues(gpa);
        self.argv[0] = executable.ptr;
        self.argv[1] = "host";
        self.argv[2] = "serve";
        self.argv[3] = "--store";
        self.argv[4] = self.directory.ptr;
        if (request.settings_file) |file| {
            self.settings_file = try gpa.dupeSentinel(u8, file, 0);
            self.argv[5] = "--settings";
            self.argv[6] = self.settings_file.?.ptr;
        }
        for (request.assignments, 0..) |assignment, index| {
            self.argv[first + index * 2] = "--set";
            self.argv[first + 1 + index * 2] = (try gpa.dupeSentinel(u8, assignment, 0)).ptr;
            self.owned += 1;
        }
        self.argv[provenance_argc] = "--" ++ settings_handoff.input_option;
        self.argv[provenance_argc + 1] = "5";
        return self;
    }

    fn deinitValues(self: *ServeArgv, gpa: std.mem.Allocator) void {
        for (0..self.owned) |index| {
            const value = std.mem.span(self.argv[self.first + 1 + index * 2].?);
            std.crypto.secureZero(u8, @constCast(value));
            gpa.free(value[0..value.len :0]);
        }
        if (self.settings_file) |file| gpa.free(file);
        gpa.free(self.directory);
    }

    fn deinit(self: *ServeArgv, gpa: std.mem.Allocator) void {
        self.deinitValues(gpa);
        gpa.free(self.argv);
    }
};

const StartReport = struct {
    bytes: [HostLaunchResult.max_startup_bytes]u8 = undefined,
    len: usize = 0,
    refusal: ?start_report.Failure = null,

    fn space(self: *StartReport) []u8 {
        return if (self.refusal == null) self.bytes[self.len..] else &.{};
    }

    fn take(self: *StartReport, gpa: std.mem.Allocator, count: usize) !void {
        self.len += count;
        if (self.refusal != null) return;
        var lines = std.mem.splitScalar(u8, self.bytes[0..self.len], '\n');
        var offset: usize = 0;
        while (lines.next()) |line_bytes| {
            const end = offset + line_bytes.len + 1;
            if (end > self.len) return;
            self.refusal = try start_report.parseLine(gpa, self.bytes[offset..end]);
            if (self.refusal != null) return;
            offset = end;
        }
    }

    fn refused(self: *const StartReport) launch_readiness.Refusal {
        const failure = self.refusal orelse return .none;
        return if (failure.code == .store_locked) .store_locked else .other;
    }

    fn filled(self: *const StartReport, result: *const HostLaunchResult) bool {
        return self.len == self.bytes.len or result.startup_len == HostLaunchResult.max_startup_bytes;
    }
};

fn launchChild(init: std.process.Init, request: Spawn, ops: Ops, progress: ?Progress, result: *HostLaunchResult, paths: *platform.Paths, frame_bytes: []const u8, pending: *?checkpoint.Pending) !void {
    const io = init.io;
    const gpa = std.heap.c_allocator;
    @import("upgrade_process.zig").waitForTestGate(init.gpa, io, init.environ_map.get("RUI_TEST_HOST_AFTER_FREEZE_GATE"), null, .fromSeconds(300)) catch |err| return launchFailure(result, .interrupted, err, null);
    var dir = std.Io.Dir.cwd().createDirPathOpen(io, paths.host_directory.slice(), .{ .permissions = .fromMode(0o700) }) catch |err| return launchFailure(result, .setup, err, null);
    dir.close(io);
    const executable = try @import("self_executable.zig").path(io);
    var args: ServeArgv = try .init(gpa, executable, paths.host_directory.slice(), request);
    defer args.deinit(gpa);
    var input_pipe = try transfer.Pipe.init();
    defer input_pipe.close();
    var delivery: transfer.Transfer = .{ .input = input_pipe.writer, .bytes = frame_bytes };
    input_pipe.writer = -1;
    defer delivery.deinit();
    var child: Child = .{ .executable = executable };
    const launched = ops.launch(ops.context, args.argv[0].?, args.argv.ptr, args.argv.len, input_pipe.reader, &child.startup_read, &child.report_read, &child.pid, &child.started);
    defer child.close();
    if (launched != 0) {
        launchFailure(result, .os_launch, error.HostLaunchFailed, paths.selector());
        result.outcome.failed.os_error = launched;
        return;
    }
    _ = std.c.close(input_pipe.reader);
    input_pipe.reader = -1;
    awaitReadiness(init, ops, progress, result, paths, &delivery, &child, frame_bytes, pending);
}

const Child = struct {
    executable: [:0]const u8,
    startup_read: c_int = -1,
    report_read: c_int = -1,
    pid: c_int = 0,
    started: c_ulonglong = 0,

    fn close(self: *Child) void {
        if (self.report_read >= 0) _ = std.c.close(self.report_read);
        if (self.startup_read >= 0) _ = std.c.close(self.startup_read);
    }
};

fn awaitReadiness(init: std.process.Init, ops: Ops, progress: ?Progress, result: *HostLaunchResult, paths: *platform.Paths, delivery: *transfer.Transfer, child: *Child, frame_bytes: []const u8, pending: *?checkpoint.Pending) void {
    const io = init.io;
    var start: StartReport = .{};
    result.wait = .init(ops.now(ops.context, io));
    while (!result.wait.?.expired(ops.now(ops.context, io))) {
        const moved = delivery.step(.{ .context = ops.context, .read = ops.read }, .{
            .{ .fd = child.startup_read, .buffer = result.startup_bytes[result.startup_len..] },
            .{ .fd = child.report_read, .buffer = start.space() },
        }) catch |err| return launchFailure(result, .interrupted, err, paths.selector());
        result.startup_len += moved.counts[0];
        start.take(std.heap.c_allocator, moved.counts[1]) catch |err| return launchFailure(result, .setup, err, paths.selector());
        const now = ops.now(ops.context, io);
        result.wait.?.observe(result.startup(), now);
        const until: i128 = result.wait.?.until(now);
        if (progress) |hook| hook.report(hook.context, result.startup());
        const status = ops.observe(ops.context, io, paths, until);
        switch (launch_readiness.step(.{
            .refusal = start.refused(),
            .startup_closed = moved.closed[0],
            .full = start.filled(result),
            .observed = observedOf(status),
            .startup = result.startup(),
        })) {
            .ready => return adoptLaunched(init, ops, result, paths, child, status.ready, start.refusal, until, frame_bytes, pending),
            .refused => return launchRefusal(init, result, start.refusal.?, paths.selector()),
            .failed => |failed| return launchFailure(result, failed.kind, failed.err, paths.selector()),
            .wait => |wait| if (wait.lock_gate and !holdForLockGate(init, ops, result, paths, until)) return,
        }
        const pause = launch_readiness.pauseNs(delivery.input >= 0, moved.progressed, until - ops.now(ops.context, io)) orelse continue;
        ops.pause(ops.context, io, pause) catch |err| return launchFailure(result, .interrupted, err, paths.selector());
    }
    if (start.refusal) |failure| return launchRefusal(init, result, failure, paths.selector());
    return launchFailure(result, .readiness_timeout, error.HostReadinessUnconfirmed, paths.selector());
}

fn observedOf(status: @import("protocol_reply.zig").HostStatus) launch_readiness.Observed {
    return switch (status) {
        .ready => .ready,
        .incompatible => .incompatible,
        .access_failure => .access_failure,
        .fenced, .unavailable, .owned_unavailable => .unavailable,
    };
}

fn holdForLockGate(init: std.process.Init, ops: Ops, result: *HostLaunchResult, paths: *platform.Paths, until: i128) bool {
    const remaining = @max(0, until - ops.now(ops.context, init.io));
    @import("upgrade_process.zig").waitForTestGate(std.heap.c_allocator, init.io, init.environ_map.get("RUI_TEST_HOST_STORE_LOCKED_GATE"), null, .fromNanoseconds(@intCast(remaining))) catch |err| {
        launchFailure(result, .interrupted, err, paths.selector());
        return false;
    };
    return true;
}

fn adoptLaunched(init: std.process.Init, ops: Ops, result: *HostLaunchResult, paths: *platform.Paths, child: *Child, ready: @import("protocol_reply.zig").HostInfoFacts, refusal: ?start_report.Failure, until: i128, frame_bytes: []const u8, pending: *?checkpoint.Pending) void {
    const io = init.io;
    const final_count = ops.read(ops.context, child.startup_read, result.startup_bytes[result.startup_len..]);
    if (final_count > 0) result.startup_len += @intCast(final_count);
    result.wait.?.observe(result.startup(), ops.now(ops.context, io));
    const lost = refusal != null and refusal.?.code == .store_locked;
    if (lost) result.startup_len = 0;
    var facts = ready;
    const exact = !lost and ops.verify(ops.context, io, paths, child.pid, child.started, child.executable, until, &facts);
    if (exact and refusal == null) if (pending.*) |*candidate| saveCheckpoint(init, candidate, .{
        .ops = ops,
        .io = io,
        .paths = paths,
        .pid = child.pid,
        .generation = child.started,
        .executable = child.executable,
        .until = until,
        .instance = facts.instance,
        .store = facts.store.slice(),
        .digest = settings_handoff.digest(frame_bytes),
    }, facts);
    return launchReady(result, facts, paths, !exact);
}

const CheckpointProof = struct {
    ops: Ops,
    io: std.Io,
    paths: *const platform.Paths,
    pid: c_int,
    generation: u64,
    executable: []const u8,
    until: i128,
    instance: protocol.InstanceId,
    store: []const u8,
    digest: settings_handoff.Digest,

    fn matches(self: @This(), observed: @import("protocol_reply.zig").HostInfoFacts) bool {
        const digest = observed.settings_digest orelse return false;
        return std.mem.eql(u8, &self.instance, &observed.instance) and
            std.mem.eql(u8, self.store, observed.store.slice()) and
            std.mem.eql(u8, &self.digest, &digest);
    }

    fn reobserve(self: @This()) bool {
        var observed: @import("protocol_reply.zig").HostInfoFacts = undefined;
        return self.ops.verify(self.ops.context, self.io, self.paths, self.pid, self.generation, self.executable, self.until, &observed) and self.matches(observed);
    }
};

fn saveCheckpoint(init: std.process.Init, candidate: *const checkpoint.Pending, proof: CheckpointProof, facts: @import("protocol_reply.zig").HostInfoFacts) void {
    if (!proof.matches(facts)) return;
    publishCheckpoint(init.io, candidate, init.gpa, .{
        .host_directory = proof.paths.selector(),
        .kind = proof.paths.kind,
        .store = proof.store,
        .socket = proof.paths.socket.slice(),
        .instance = proof.instance,
        .applied = proof.digest,
        .document = candidate.document,
    }, proof, CheckpointProof.reobserve) catch |err| reportCheckpointFailure(err);
}

fn publishCheckpoint(io: std.Io, pending: *const checkpoint.Pending, gpa: std.mem.Allocator, snapshot: checkpoint.Snapshot, proof: anytype, comptime reobserve: anytype) !void {
    var record = try checkpoint.encode(gpa, snapshot);
    defer record.deinit(gpa);
    const buffer = try gpa.alloc(u8, checkpoint.max_bytes + 1);
    defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
    const Edit = struct {
        pending: *const checkpoint.Pending,
        proof: @TypeOf(proof),
        bytes: []const u8,

        fn apply(ctx: @This(), current: ?[]const u8) !?[]const u8 {
            if (!ctx.pending.matches(current)) return null;
            if (!reobserve(ctx.proof)) return null;
            return ctx.bytes;
        }
    };
    const context: Edit = .{ .pending = pending, .proof = proof, .bytes = record.bytes };
    switch (try private_file.edit(io, pending.path, buffer, context, Edit.apply, null)) {
        .committed => {},
        .unconfirmed => |cause| return cause,
    }
}

fn reportCheckpointFailure(err: anyerror) void {
    stderr.diagnostic("rui: could not confirm the Host settings checkpoint ({s}).\n", .{@errorName(err)});
}

test "applied Host checkpoint advances only with current revision and renewed proof" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(io, "host", .{ .permissions = .fromMode(0o700) });
    defer host.close(io);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path[0..try host.realPath(io, &path)];
    const proof = struct {
        fn observe(verified: bool) bool {
            return verified;
        }
    }.observe;
    var first = try checkpoint.Pending.begin(io, gpa, directory);
    defer first.deinit(gpa);
    var delayed = try checkpoint.Pending.begin(io, gpa, directory);
    defer delayed.deinit(gpa);
    var snapshot: checkpoint.Snapshot = .{
        .host_directory = directory,
        .kind = .sqlite,
        .store = "/history/first",
        .socket = "/first/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = "{}",
    };
    try publishCheckpoint(std.testing.io, &first, gpa, snapshot, false, proof);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, first.path, .{}));
    try publishCheckpoint(std.testing.io, &first, gpa, snapshot, true, proof);
    snapshot.instance = @splat(3);
    snapshot.store = "/history/later";
    snapshot.socket = "/later/rui.sock";
    try publishCheckpoint(std.testing.io, &delayed, gpa, snapshot, true, proof);
    const buffer = try gpa.alloc(u8, checkpoint.max_bytes + 1);
    defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
    const unchanged = try checkpoint.inspect((try private_file.read(io, first.path, buffer)).?, directory);
    try std.testing.expectEqualStrings("/history/first", unchanged.store);
    try std.testing.expectEqual(@as(protocol.InstanceId, @splat(1)), unchanged.instance);
    var later = try checkpoint.Pending.begin(io, gpa, directory);
    defer later.deinit(gpa);
    try publishCheckpoint(std.testing.io, &later, gpa, snapshot, true, proof);
    try std.testing.expectEqualDeep(snapshot, try checkpoint.inspect((try private_file.read(io, later.path, buffer)).?, directory));
}

test "restoreApplied puts back the last applied settings document once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(io, "host", .{ .permissions = .fromMode(0o700) });
    defer host.close(io);
    var host_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = host_path[0..try host.realPath(io, &host_path)];
    var idle = try tmp.dir.createDirPathOpen(io, "idle", .{ .permissions = .fromMode(0o700) });
    defer idle.close(io);
    var idle_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const idle_directory = idle_path[0..try idle.realPath(io, &idle_path)];
    const proof = struct {
        fn observe(verified: bool) bool {
            return verified;
        }
    }.observe;
    const document = "{\"providers\":{}}\n";
    var pending = try checkpoint.Pending.begin(io, gpa, directory);
    defer pending.deinit(gpa);
    try publishCheckpoint(std.testing.io, &pending, gpa, .{
        .host_directory = directory,
        .kind = .sqlite,
        .store = "/history/applied",
        .socket = "/applied/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = document,
    }, true, proof);
    const json_path = try std.fs.path.join(gpa, &.{ directory, "host.json" });
    defer gpa.free(json_path);
    try private_file.publish(std.testing.io, json_path, "{\"edited\":true}\n");
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-host-start-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    try std.testing.expectEqual(Restore.restored, try restoreApplied(init, directory));
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
    try std.testing.expectEqualStrings(document, (try private_file.read(io, json_path, buffer)).?);
    try std.testing.expectEqual(Restore.unchanged, try restoreApplied(init, directory));
    try std.testing.expectEqual(Restore.no_checkpoint, try restoreApplied(init, idle_directory));
}

test "Host start source provider intent distinguishes omission empty and exact sets in every layer" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-host-start-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    const Layer = enum { saved, document, set, file };
    const cases = [_]struct { document: []const u8, path: []const u8, value: []const u8, intent: ProviderIntent, before: [3]bool, after: [3]bool }{
        .{ .document = "{}", .path = "execution.paused", .value = "true", .intent = .automatic, .before = .{ true, true, true }, .after = .{ false, true, false } },
        .{ .document = "{\"providers\":{}}", .path = "providers", .value = "{}", .intent = .explicit, .before = .{ false, false, false }, .after = .{ false, false, false } },
        .{ .document = "{\"providers\":{\"openai\":{}}}", .path = "providers", .value = "{\"openai\":{}}", .intent = .explicit, .before = .{ true, false, false }, .after = .{ true, false, false } },
        .{ .document = "{\"providers\":{\"codex\":{},\"chatgpt\":{}}}", .path = "providers", .value = "{\"codex\":{},\"chatgpt\":{}}", .intent = .explicit, .before = .{ false, true, true }, .after = .{ false, true, true } },
    };
    for (cases, 0..) |case, index| for (std.enums.values(Layer)) |layer| {
        settings.* = .{};
        defer settings.deinit();
        var name: [48]u8 = undefined;
        var host = try tmp.dir.createDirPathOpen(init.io, try std.fmt.bufPrint(&name, "host-{d}-{s}", .{ index, @tagName(layer) }), .{ .permissions = .fromMode(0o700) });
        defer host.close(init.io);
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = root[0..try host.realPath(init.io, &root)];
        var request: Spawn = .{ .dir = dir };
        switch (layer) {
            .saved, .document => {
                const filename = if (layer == .saved) "host.json" else "document.json";
                try host.writeFile(init.io, .{ .sub_path = filename, .data = case.document });
                try host.setFilePermissions(init.io, filename, .fromMode(0o600), .{});
                if (layer == .document) request.settings_file = try std.fs.path.join(arena.allocator(), &.{ dir, filename });
            },
            .set, .file => {
                const value = if (layer == .set) case.value else value: {
                    try host.writeFile(init.io, .{ .sub_path = "value.json", .data = case.value });
                    break :value try std.fmt.allocPrint(arena.allocator(), "@{s}/value.json", .{dir});
                };
                const assignments = try arena.allocator().alloc([]const u8, 1);
                assignments[0] = try std.fmt.allocPrint(arena.allocator(), "{s}={s}", .{ case.path, value });
                request.assignments = assignments;
            },
        }
        var failure: start_report.Failure = undefined;
        const intent = try readSources(init, request, settings, &failure);
        try std.testing.expectEqual(case.intent, intent);
        try std.testing.expectEqual(case.before, [3]bool{ settings.providers.entries.openai != null, settings.providers.entries.codex != null, settings.providers.entries.chatgpt != null });
        try finishSources(init, settings, intent, &failure);
        try std.testing.expectEqual(case.after, [3]bool{ settings.providers.entries.openai != null, settings.providers.entries.codex != null, settings.providers.entries.chatgpt != null });
    };
}

test "Host start source layers preserve explicit provider intent and assignment order" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    const cases = [_]struct { saved: []const u8, document: []const u8, assignments: []const []const u8, providers: [3]bool }{
        .{ .saved = "{\"providers\":{\"codex\":{},\"chatgpt\":{}}}", .document = "{}", .assignments = &.{"providers.openai={}"}, .providers = .{ true, true, true } },
        .{ .saved = "{\"providers\":{\"openai\":{}}}", .document = "{\"providers\":{}}", .assignments = &.{ "providers.codex={}", "providers.chatgpt={}", "providers.codex=null" }, .providers = .{ false, false, true } },
        .{ .saved = "{\"providers\":{\"codex\":{}}}", .document = "{\"providers\":{\"openai\":{}}}", .assignments = &.{"providers.openai=null"}, .providers = .{ false, false, false } },
        .{ .saved = "{}", .document = "{}", .assignments = &.{ "providers.chatgpt={}", "providers.openai={}", "providers.chatgpt=null" }, .providers = .{ true, false, false } },
        .{ .saved = "{}", .document = "{}", .assignments = &.{"providers.openai=null"}, .providers = .{ false, false, false } },
    };
    for (cases, 0..) |case, index| {
        settings.* = .{};
        defer settings.deinit();
        var name: [32]u8 = undefined;
        var host = try tmp.dir.createDirPathOpen(init.io, try std.fmt.bufPrint(&name, "host-{d}", .{index}), .{ .permissions = .fromMode(0o700) });
        defer host.close(init.io);
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = root[0..try host.realPath(init.io, &root)];
        try host.writeFile(init.io, .{ .sub_path = "host.json", .data = case.saved });
        try host.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
        try host.writeFile(init.io, .{ .sub_path = "document.json", .data = case.document });
        try host.setFilePermissions(init.io, "document.json", .fromMode(0o600), .{});
        var failure: start_report.Failure = undefined;
        const intent = try readSources(init, .{ .dir = dir, .settings_file = try std.fs.path.join(arena.allocator(), &.{ dir, "document.json" }), .assignments = case.assignments }, settings, &failure);
        try std.testing.expectEqual(ProviderIntent.explicit, intent);
        try std.testing.expectEqual(case.providers, [3]bool{ settings.providers.entries.openai != null, settings.providers.entries.codex != null, settings.providers.entries.chatgpt != null });
    }
}

test "Host start detached first provider assignment selects an exact ordered set" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &root);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    const cases = [_]struct { assignments: []const []const u8, openai: bool, codex: bool, chatgpt: bool }{
        .{ .assignments = &.{"providers.openai={}"}, .openai = true, .codex = false, .chatgpt = false },
        .{ .assignments = &.{"providers.codex={}"}, .openai = false, .codex = true, .chatgpt = false },
        .{ .assignments = &.{"providers.chatgpt={}"}, .openai = false, .codex = false, .chatgpt = true },
        .{ .assignments = &.{ "providers.openai={}", "providers.codex={}", "providers.openai=null" }, .openai = false, .codex = true, .chatgpt = false },
        .{ .assignments = &.{ "providers.codex={}", "providers={}", "providers.chatgpt={}" }, .openai = false, .codex = false, .chatgpt = true },
    };
    for (cases) |case| {
        settings.* = .{};
        defer settings.deinit();
        var failure: start_report.Failure = undefined;
        _ = try readDetachedAt(init, dir, .{ .dir = dir, .assignments = case.assignments }, settings, &failure, null);
        try std.testing.expectEqual(case.openai, settings.providers.entries.openai != null);
        try std.testing.expectEqual(case.codex, settings.providers.entries.codex != null);
        try std.testing.expectEqual(case.chatgpt, settings.providers.entries.chatgpt != null);
    }
}

test "Host start detached launches rebase typed paths and refuse paths with no base over every layer and door" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var here_dir = try tmp.dir.createDirPathOpen(init.io, "here", .{ .permissions = .fromMode(0o700) });
    defer here_dir.close(init.io);
    var here_root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const here = here_root[0..try here_dir.realPath(init.io, &here_root)];
    const Layer = enum { saved, document, set, file };
    const Kind = struct { leaf: []const u8, relative: []const u8, json: []const u8, text: []const u8, anchored: ?[]const u8 };
    const kinds = [_]Kind{
        .{ .leaf = "tools.bash.path", .relative = "bin/bash", .json = "{\"tools\":{\"bash\":{\"path\":\"bin/bash\"}}}", .text = "bin/bash", .anchored = "bin/bash" },
        .{ .leaf = "providers.openai.key", .relative = "key.txt", .json = "{\"providers\":{\"openai\":{\"key\":{\"file\":\"key.txt\"}}}}", .text = "file:key.txt", .anchored = "key.txt" },
        .{ .leaf = "interface.lifetime", .relative = "", .json = "{\"interface\":{\"lifetime\":\"stdin\"}}", .text = "stdin", .anchored = null },
    };
    for (kinds, 0..) |kind, kind_index| for (std.enums.values(Layer)) |layer| {
        var name: [32]u8 = undefined;
        var host = try tmp.dir.createDirPathOpen(init.io, try std.fmt.bufPrint(&name, "host-{d}-{s}", .{ kind_index, @tagName(layer) }), .{ .permissions = .fromMode(0o700) });
        defer host.close(init.io);
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = root[0..try host.realPath(init.io, &root)];
        var request: Spawn = .{ .dir = dir };
        const content_name = try std.fmt.bufPrint(&name, "content-{d}.json", .{kind_index});
        switch (layer) {
            .saved => {
                try host.writeFile(init.io, .{ .sub_path = "host.json", .data = kind.json });
                try host.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
            },
            .document => {
                try here_dir.writeFile(init.io, .{ .sub_path = "document.json", .data = kind.json });
                try here_dir.setFilePermissions(init.io, "document.json", .fromMode(0o600), .{});
                request.settings_file = try std.fs.path.join(a, &.{ here, "document.json" });
            },
            .set => request.assignments = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "{s}={s}", .{ kind.leaf, kind.text })}),
            .file => {
                const parent = kind.leaf[0..std.mem.lastIndexOfScalar(u8, kind.leaf, '.').?];
                const member = kind.leaf[parent.len + 1 ..];
                const json = if (std.mem.eql(u8, member, "key")) "{\"key\":{\"file\":\"key.txt\"}}" else if (std.mem.eql(u8, member, "path")) "{\"path\":\"bin/bash\"}" else "{\"lifetime\":\"stdin\"}";
                try here_dir.writeFile(init.io, .{ .sub_path = content_name, .data = json });
                request.assignments = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "{s}=@{s}", .{ parent, try std.fs.path.join(a, &.{ here, content_name }) })});
            },
        }
        const typed = layer == .set and kind.anchored != null;
        var failure: start_report.Failure = undefined;
        var cwd: Cwd = .{ .io = init.io, .path = here };
        const started = try anchorTyped(a, &cwd, request, &failure);
        const start_result = checkStart(init, started, &failure);
        if (typed) {
            try start_result;
            const value = started.assignments[0][std.mem.indexOfScalar(u8, started.assignments[0], '=').? + 1 ..];
            const expected = try std.fs.path.join(a, &.{ here, kind.anchored.? });
            try std.testing.expect(std.mem.endsWith(u8, value, expected));
        } else {
            try std.testing.expectError(error.SettingsInvalid, start_result);
            try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
            try std.testing.expect(std.mem.startsWith(u8, failure.message.slice(), kind.leaf));
            try std.testing.expectEqual(@as(u8, ':'), failure.message.slice()[kind.leaf.len]);
            try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), if (kind.anchored == null) "no stdin" else "absolute path") != null);
        }
        try std.testing.expectError(error.SettingsInvalid, checkStart(init, request, &failure));
    };
    var host = try here_dir.createDirPathOpen(init.io, "host-references", .{ .permissions = .fromMode(0o700) });
    defer host.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try host.realPath(init.io, &root)];
    try here_dir.writeFile(init.io, .{ .sub_path = "plain.json", .data = "{\"execution\":{\"backgroundAfterMs\":3}}" });
    try here_dir.setFilePermissions(init.io, "plain.json", .fromMode(0o600), .{});
    try here_dir.writeFile(init.io, .{ .sub_path = "bash.json", .data = "{\"path\":\"/bin/bash\"}" });
    for ([_]Spawn{
        .{ .dir = dir, .settings_file = "plain.json" },
        .{ .dir = dir, .assignments = &.{"tools.bash=@bash.json"} },
    }) |request| {
        var failure: start_report.Failure = undefined;
        var cwd: Cwd = .{ .io = init.io, .path = here };
        try checkStart(init, try anchorTyped(a, &cwd, request, &failure), &failure);
        try std.testing.expectError(error.SettingsInvalid, checkStart(init, request, &failure));
    }
    var failure: start_report.Failure = undefined;
    var cwd: Cwd = .{ .io = init.io, .path = here };
    try std.testing.expectError(error.SettingsInvalid, checkStart(init, try anchorTyped(a, &cwd, .{ .dir = dir, .settings_file = "-" }, &failure), &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "rui host serve --settings -") != null);
}

test "Host start placement agrees across Store interface and every door without resolving secrets" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const Store = enum { here, elsewhere, mysql };
    const Door = enum { serve, starter, client };
    for (std.enums.values(Store)) |store| for ([_]bool{ false, true }) |explicit| {
        const name = try std.fmt.allocPrint(arena.allocator(), "{s}-{s}", .{ @tagName(store), if (explicit) "explicit" else "default" });
        const dir = try std.fs.path.join(arena.allocator(), &.{ tmp.root[0..tmp.root_len], name });
        const elsewhere = try std.fs.path.join(arena.allocator(), &.{ dir, "data" });
        const interface = try std.fs.path.join(arena.allocator(), &.{ tmp.root[0..tmp.root_len], "interface" });
        var failure: start_report.Failure = undefined;
        try savedEdit(init, dir, "providers", "{}", &failure);
        switch (store) {
            .here => {},
            .elsewhere => try savedEdit(init, dir, "store.sqlite.dir", elsewhere, &failure),
            .mysql => try savedEdit(init, dir, "store.mysql.url", "env:HOST_START_NEVER_RESOLVED", &failure),
        }
        if (explicit) try savedEdit(init, dir, "interface.dir", interface, &failure);
        var expected: ?platform.Paths = null;
        for (std.enums.values(Door)) |door| {
            const settings = try gpa.create(hs.Settings);
            defer gpa.destroy(settings);
            settings.* = .{};
            defer settings.deinit();
            const paths = switch (door) {
                .client => try savedPlacement(init.io, dir),
                .serve => result: {
                    const parsed = try parseForTest(arena.allocator(), &.{});
                    try fillAt(init, &parsed, dir, settings, &failure);
                    try anchorPlacement(init, settings, dir, &failure);
                    break :result try platform.placementPaths(init.io, settings);
                },
                .starter => result: {
                    try checkStart(init, .{ .dir = dir }, &failure);
                    _ = try readDetachedAt(init, dir, .{ .dir = dir }, settings, &failure, null);
                    try anchorPlacement(init, settings, dir, &failure);
                    break :result try platform.placementPaths(init.io, settings);
                },
            };
            if (expected) |first| {
                try std.testing.expectEqual(first.kind, paths.kind);
                try std.testing.expectEqualStrings(first.store_identity.slice(), paths.store_identity.slice());
                try std.testing.expectEqualStrings(first.socket.slice(), paths.socket.slice());
            } else expected = paths;
            if (explicit) try std.testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ interface, "rui.sock" }), paths.socket.slice());
            if (store == .mysql) {
                try std.testing.expectEqual(platform.Kind.mysql, paths.kind);
                try std.testing.expectEqual(@as(usize, 0), paths.store_identity.len);
            } else try std.testing.expectEqualStrings(if (store == .here) dir else elsewhere, paths.store_identity.slice());
        }
    };
    const component: [150]u8 = @splat('d');
    const long = try std.fs.path.join(arena.allocator(), &.{ tmp.root[0..tmp.root_len], &component });
    var failure: start_report.Failure = undefined;
    try savedEdit(init, long, "providers", "{}", &failure);
    const sqlite = try savedPlacement(init.io, long);
    try savedEdit(init, long, "store.mysql.url", "env:HOST_START_NEVER_RESOLVED", &failure);
    const mysql = try savedPlacement(init.io, long);
    try std.testing.expect(sqlite.socket.len < hs.max_launch_socket_path_bytes);
    try std.testing.expect(mysql.socket.len < hs.max_launch_socket_path_bytes);
    try checkStart(init, .{ .dir = long }, &failure);
}

test "Host start unsaved placement is refused but saved placement and other overrides are admitted" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &env);
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const dir = tmp.root[0..tmp.root_len];
    var failure: start_report.Failure = undefined;
    const interface = try std.fs.path.join(arena.allocator(), &.{ dir, "runtime" });
    for ([_][]const u8{ "store.mysql.url=env:NEVER_RESOLVED", try std.fmt.allocPrint(arena.allocator(), "interface.dir={s}", .{interface}), try std.fmt.allocPrint(arena.allocator(), "store.sqlite.dir={s}/data", .{dir}) }) |assignment| {
        try std.testing.expectError(error.SettingsInvalid, checkStart(init, .{ .dir = dir, .assignments = &.{assignment} }, &failure));
        try std.testing.expect(std.mem.indexOf(u8, failure.message.slice(), "rui host set") != null);
    }
    const file = try std.fs.path.join(arena.allocator(), &.{ dir, "placement.json" });
    try tmp.dir.writeFile(init.io, .{ .sub_path = "placement.json", .data = "{\"store\":{\"mysql\":{\"url\":{\"env\":\"NEVER_RESOLVED\"}}}}" });
    try tmp.dir.setFilePermissions(init.io, "placement.json", .fromMode(0o600), .{});
    try std.testing.expectError(error.SettingsInvalid, checkStart(init, .{ .dir = dir, .settings_file = file }, &failure));
    try savedEdit(init, dir, "interface.dir", interface, &failure);
    try checkStart(init, .{ .dir = dir, .assignments = &.{"execution.backgroundAfterMs=3"} }, &failure);
}

fn connectionOpenAi(settings: *const hs.Settings) *const served_connection.Connection {
    for (settings.connections.entries) |*entry| if (std.mem.eql(u8, entry.value.name.slice(), "openai")) return &entry.value;
    unreachable;
}

test "formStart starts at the default OpenAI connection without a Host or a target" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);

    const no_host = try formStart(null, "/unused/connection");
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", no_host.endpoint.slice());
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.missing, no_host.readiness);
    const no_target = try formStart(init, "");
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", no_target.endpoint.slice());
    try std.testing.expect(no_target.key_source == null);
}

test "inspectConnection reports the key source the Host will use" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    try environment.put("RUI_TEST_OPENAI_KEY", "sk-inspect-env-key-0001");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const a = arena.allocator();
    var failure: start_report.Failure = undefined;

    const none = try inspectConnection(init, try std.fs.path.join(a, &.{ home, "none" }));
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.missing, none.readiness);
    try std.testing.expect(none.key_source == null);

    const default_dir = try std.fs.path.join(a, &.{ home, "default" });
    try provider_login.key(init, "sk-inspect-default-key-0001");
    try savedEdit(init, default_dir, "providers", "{\"openai\":{}}", &failure);
    var default_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const default_path = try credential_location.default(&environment, .openai, &default_path_buffer);
    const from_default = try inspectConnection(init, default_dir);
    try std.testing.expect(from_default.readiness.usable());
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_default.key_source.?)).file, std.meta.activeTag(from_default.key_source.?));
    try std.testing.expectEqualStrings(default_path, from_default.key_source.?.file.slice());

    const configured_path = try std.fs.path.join(a, &.{ home, ".config", "rui", "configured.key" });
    try api_key.install(configured_path, "sk-inspect-configured-key-0001");
    const configured_dir = try std.fs.path.join(a, &.{ home, "configured" });
    const configured_edit = try std.fmt.allocPrint(a, "{{\"openai\":{{\"key\":{{\"file\":\"{s}\"}}}}}}", .{configured_path});
    try savedEdit(init, configured_dir, "providers", configured_edit, &failure);
    const from_configured = try inspectConnection(init, configured_dir);
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.configured, from_configured.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_configured.key_source.?)).file, std.meta.activeTag(from_configured.key_source.?));
    try std.testing.expectEqualStrings(configured_path, from_configured.key_source.?.file.slice());

    const absent_path = try std.fs.path.join(a, &.{ home, ".config", "rui", "absent.key" });
    const absent_dir = try std.fs.path.join(a, &.{ home, "absent" });
    const absent_edit = try std.fmt.allocPrint(a, "{{\"openai\":{{\"key\":{{\"file\":\"{s}\"}}}}}}", .{absent_path});
    try savedEdit(init, absent_dir, "providers", absent_edit, &failure);
    const from_absent = try inspectConnection(init, absent_dir);
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.missing, from_absent.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_absent.key_source.?)).file, std.meta.activeTag(from_absent.key_source.?));
    try std.testing.expectEqualStrings(absent_path, from_absent.key_source.?.file.slice());

    const env_dir = try std.fs.path.join(a, &.{ home, "env" });
    try savedEdit(init, env_dir, "providers", "{\"openai\":{\"key\":{\"env\":\"RUI_TEST_OPENAI_KEY\"}}}", &failure);
    const from_env = try inspectConnection(init, env_dir);
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.configured, from_env.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_env.key_source.?)).env, std.meta.activeTag(from_env.key_source.?));
    try std.testing.expectEqualStrings("RUI_TEST_OPENAI_KEY", from_env.key_source.?.env.slice());

    const unset_dir = try std.fs.path.join(a, &.{ home, "unset" });
    try savedEdit(init, unset_dir, "providers", "{\"openai\":{\"key\":{\"env\":\"RUI_TEST_OPENAI_KEY_ABSENT\"}}}", &failure);
    const from_unset = try inspectConnection(init, unset_dir);
    try std.testing.expectEqual(@import("provider_selection.zig").Readiness.missing, from_unset.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_unset.key_source.?)).env, std.meta.activeTag(from_unset.key_source.?));
    try std.testing.expectEqualStrings("RUI_TEST_OPENAI_KEY_ABSENT", from_unset.key_source.?.env.slice());

    const Readiness = @import("provider_selection.zig").Readiness;
    const rui_dir = try std.fs.path.join(a, &.{ home, ".config", "rui" });
    var rui = try std.Io.Dir.openDirAbsolute(io, rui_dir, .{});
    defer rui.close(io);

    const insecure_path = try std.fs.path.join(a, &.{ rui_dir, "insecure.key" });
    try api_key.install(insecure_path, "sk-inspect-insecure-key-0001");
    try rui.setFilePermissions(io, "insecure.key", .fromMode(0o644), .{});
    const insecure_dir = try std.fs.path.join(a, &.{ home, "insecure" });
    const insecure_edit = try std.fmt.allocPrint(a, "{{\"openai\":{{\"key\":{{\"file\":\"{s}\"}}}}}}", .{insecure_path});
    try savedEdit(init, insecure_dir, "providers", insecure_edit, &failure);
    const from_insecure = try inspectConnection(init, insecure_dir);
    try std.testing.expectEqual(Readiness.credential_error, from_insecure.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_insecure.key_source.?)).file, std.meta.activeTag(from_insecure.key_source.?));
    try std.testing.expectEqualStrings(insecure_path, from_insecure.key_source.?.file.slice());

    const invalid_path = try std.fs.path.join(a, &.{ rui_dir, "invalid.key" });
    try rui.writeFile(io, .{ .sub_path = "invalid.key", .data = "sk-two words\n" });
    try rui.setFilePermissions(io, "invalid.key", .fromMode(0o600), .{});
    const invalid_dir = try std.fs.path.join(a, &.{ home, "invalid" });
    const invalid_edit = try std.fmt.allocPrint(a, "{{\"openai\":{{\"key\":{{\"file\":\"{s}\"}}}}}}", .{invalid_path});
    try savedEdit(init, invalid_dir, "providers", invalid_edit, &failure);
    const from_invalid = try inspectConnection(init, invalid_dir);
    try std.testing.expectEqual(Readiness.credential_error, from_invalid.readiness);
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(from_invalid.key_source.?)).file, std.meta.activeTag(from_invalid.key_source.?));
    try std.testing.expectEqualStrings(invalid_path, from_invalid.key_source.?.file.slice());

    const omitted_dir = try std.fs.path.join(a, &.{ home, "omitted" });
    try savedEdit(init, omitted_dir, "providers", "{\"chatgpt\":{}}", &failure);
    const from_omitted = try inspectConnection(init, omitted_dir);
    try std.testing.expectEqual(Readiness.missing, from_omitted.readiness);
    try std.testing.expectEqual(false, from_omitted.key_source != null);

    const open_dir = try std.fs.path.join(a, &.{ home, "open" });
    try savedEdit(init, open_dir, "providers", "{\"openai\":{\"unauthenticated\":true}}", &failure);
    const from_open = try inspectConnection(init, open_dir);
    try std.testing.expectEqual(true, from_open.unauthenticated);
    try std.testing.expect(from_open.servedKey() == null);
    try std.testing.expectEqual(Readiness.configured, from_open.readiness);
    try std.testing.expectEqual(false, from_open.key_source != null);
}

test "guided setup keeps a provider endpoint only while no saved connection exists" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &buffer);
    try env.put("HOME", dir);
    var failure: start_report.Failure = undefined;
    const url = "https://gateway.test/v1/custom";
    try savedEdit(init, dir, "providers", "{\"openai\":{}}", &failure);
    try savedEdit(init, dir, "providers.openai.endpoint", url, &failure);
    const form = try a.create(@import("sign_in_form.zig").Form);
    form.init(try inspectConnection(init, dir), null);
    const login: ConnectionChange = .{ .key_login = .{ .endpoint = try form.freezeEndpoint(a), .key = .{ .provided = "first-key" }, .publish = allowPublication } };
    const first = try editSavedConnection(init, dir, openai_name, login, &failure);
    try std.testing.expectEqualStrings(url, (try first.committed.intended.?.identity(a)).endpoint);
    try std.testing.expectError(error.ConnectionSuperseded, editSavedConnection(init, dir, openai_name, login, &failure));
    form.init(try inspectConnection(init, dir), null);
    const kept = try form.freezeEndpoint(a);
    try std.testing.expectEqualStrings("https://gateway.test", kept.base);
}

test "guided key setup preserves catalog and access rules and converts ChatGPT plan discovery" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: start_report.Failure = undefined;
    for ([_]struct { list: []const u8, credential: enum { key, none, plan } = .key }{
        .{ .list = "catalog" },                      .{ .list = "openai" },                            .{ .list = "anthropic" },
        .{ .list = "catalog", .credential = .none }, .{ .list = "chatgpt_plan", .credential = .plan },
    }) |case| {
        var document = try parse(a, "{}", &failure);
        var connections: served_connection.Connections = .{};
        defer connections.deinit();
        _ = try putOpenAiConnection(a, &document, &connections, .builtin, "/keys/old", &failure);
        const prior = &lookup(document, "connections").?.array.items[0];
        switch (case.credential) {
            .key => {},
            .none => {
                try put(a, prior, "base_url", .{ .string = "http://localhost:8000" });
                try put(a, prior, "credential", try jsonValue(a, .{ .kind = "none" }, &failure));
            },
            .plan => {
                prior.* = try parse(a, @embedFile("connection_presets/chatgpt.json"), &failure);
                try put(a, prior, "name", .{ .string = "openai" });
            },
        }
        const models = try jsonValue(a, .{ .list = case.list, .allow = .{ "sample", "family-*" }, .catalog_provider = "wafer.ai" }, &failure);
        try put(a, prior, "models", models);
        try std.testing.expectEqual(null, try connections.parseItems(a, a, lookup(document, "connections").?.array.items, checks.host_field));
        _ = try putOpenAiConnection(a, &document, &connections, .{ .base = "https://proxy.example/v1" }, "/keys/new", &failure);
        const replaced = lookup(document, "connections").?.array.items[0];
        try std.testing.expectEqualStrings("key", lookup(replaced, "credential.kind").?.string);
        try std.testing.expectEqualStrings("bearer", lookup(replaced, "credential.placement").?.string);
        try std.testing.expectEqualStrings("/keys/new", lookup(replaced, "credential.source.path").?.string);
        const expected = if (case.credential == .plan) "openai" else case.list;
        try std.testing.expectEqualStrings(expected, lookup(replaced, "models.list").?.string);
        try std.testing.expectEqualStrings("wafer.ai", lookup(replaced, "models.catalog_provider").?.string);
        try expectJsonEqual(models.object.get("allow").?, lookup(replaced, "models.allow").?);
        try std.testing.expectEqualStrings("https://proxy.example/v1", lookup(replaced, "base_url").?.string);
    }
}

test "the guided launch assignment keeps every sibling connection beside the confirmed openai pair" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const a = arena.allocator();
    const sibling = "[{\"name\":\"alpha\",\"label\":\"Alpha\",\"base_url\":\"https://alpha.example/v1\",\"credential\":{\"kind\":\"key\",\"source\":{\"kind\":\"saved\"},\"placement\":\"bearer\"},\"headers\":[],\"refusals\":[],\"formats\":[{\"family\":\"responses\",\"dialect\":\"openai-responses/3\",\"web_search\":false}],\"assign\":[],\"models\":{\"list\":\"openai\"}}]";
    inline for (.{ false, true }) |with_sibling| {
        const dir = try std.fs.path.join(a, &.{ home, if (with_sibling) "sibling" else "empty" });
        var failure: start_report.Failure = undefined;
        if (with_sibling) {
            const initial = try openAiConnectionText(a, .{ .base = openai_base }, "/keys/old");
            try savedEdit(init, dir, "connections", try std.fmt.allocPrint(a, "[{s},{s}", .{ initial, sibling[1..] }), &failure);
        }
        const saved_pair = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://one.example/v1", "first-private-key"), &failure);
        if (with_sibling) {
            const current = try inspectSavedConnections(init, dir, &failure);
            try std.testing.expect(current.slice()[0].name.eql(openai_name));
            const alpha = current.slice()[1];
            _ = try editSavedConnection(init, dir, alpha.name, .{ .edit = .{ .expected = alpha.revision, .patch = .{ .label = "Updated" } } }, &failure);
        }
        const assignment = try connectionAssignment(init, a, dir, &saved_pair.committed.intended.?);
        try std.testing.expect(std.mem.startsWith(u8, assignment, "connections=["));
        try std.testing.expectEqual(with_sibling, std.mem.indexOf(u8, assignment, "\"Updated\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, assignment, "\"openai\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, assignment, "first-private-key") == null);
    }
}

test "Host start guided connection isolates two Stores preserves providers and freezes the pair" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const a = arena.allocator();
    const first_dir = try std.fs.path.join(a, &.{ home, "first" });
    const other_dir = try std.fs.path.join(a, &.{ home, "other" });
    try provider_login.key(init, "global-key-kept");
    var failure: start_report.Failure = undefined;
    try savedEdit(init, first_dir, "providers", "{\"codex\":{},\"chatgpt\":{}}", &failure);
    try savedEdit(init, first_dir, "execution.backgroundAfterMs", "7", &failure);
    const Gate = struct {
        fn no() bool {
            return false;
        }
    };
    const first = try editSavedConnection(init, first_dir, openai_name, testOpenAiKey("https://one.example/v1", "first-private-key"), &failure);
    try std.testing.expect(first == .committed);
    const first_identity = try first.committed.intended.?.identity(arena.allocator());
    try std.testing.expectEqualStrings("https://one.example/v1/responses", first_identity.endpoint);
    const info = try inspectConnection(init, first_dir);
    try std.testing.expect(info.custom());
    try std.testing.expect(info.readiness.usable());
    const other = try inspectConnection(init, other_dir);
    try std.testing.expect(!other.custom());
    try std.testing.expect(other.readiness.usable());
    var key: api_key.Key = .{};
    defer key.wipe();
    var key_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expect(try api_key.read(try credential_location.default(&environment, .openai, &key_path), &key));
    try std.testing.expectEqualStrings("global-key-kept", key.slice());
    try std.testing.expect(try api_key.read(first_identity.key_file, &key));
    try std.testing.expectEqualStrings("first-private-key", key.slice());
    try std.testing.expectEqual(@as(u16, 0o600), (try std.Io.Dir.cwd().statFile(io, first_identity.key_file, .{})).permissions.toMode() & 0o777);
    const settings = try std.testing.allocator.create(hs.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const parsed = try parseForTest(a, &.{});
    try fillAt(init, &parsed, first_dir, settings, &failure);
    try std.testing.expect(settings.providers.entries.codex != null and settings.providers.entries.chatgpt != null);
    try std.testing.expectEqual(@as(u64, 7), settings.execution.background_after_ms.value);
    try std.testing.expect(connectionOpenAi(settings).credential == .key);
    try std.testing.expectEqualStrings(first_identity.key_file, connectionOpenAi(settings).credential.key.source.file);
    try std.testing.expect((try confirmSavedConnection(init, first_dir, first.committed, &failure)) == .committed);
    const second = try editSavedConnection(init, first_dir, openai_name, testOpenAiKey("https://two.example/api", "second-private-key"), &failure);
    try std.testing.expect(second == .committed);
    try std.testing.expect(!std.mem.eql(u8, first_identity.key_file, (try second.committed.intended.?.identity(arena.allocator())).key_file));
    try std.testing.expectEqual(second.committed.expected.entry, (try confirmSavedConnection(init, first_dir, first.committed, &failure)).conflict.?);
    try std.testing.expect(try api_key.read(first_identity.key_file, &key));
    try std.testing.expectEqualStrings("first-private-key", key.slice());
    const assignment = try connectionAssignment(init, a, first_dir, &first.committed.intended.?);
    try std.testing.expect(std.mem.indexOf(u8, assignment, "first-private-key") == null);
    settings.deinit();
    settings.* = .{};
    const intent = try readSources(init, .{ .dir = first_dir, .assignments = &.{assignment} }, settings, &failure);
    try finishSources(init, settings, intent, &failure);
    try std.testing.expectEqualStrings(first_identity.endpoint[0 .. first_identity.endpoint.len - "/responses".len], connectionOpenAi(settings).base_url);
    try std.testing.expectEqualStrings(first_identity.key_file, connectionOpenAi(settings).credential.key.source.file);
    try std.testing.expectError(error.LoginInterrupted, editSavedConnection(init, first_dir, openai_name, .{ .key_login = .{ .endpoint = .{ .base = "https://cancelled.example" }, .key = .{ .provided = "cancelled-key" }, .publish = Gate.no } }, &failure));
    try std.testing.expect((try confirmSavedConnection(init, first_dir, second.committed, &failure)) == .committed);
    for ([_][]const u8{ "", "two words", "bad\nkey" }) |invalid_key| try std.testing.expectError(error.InvalidApiKey, editSavedConnection(init, first_dir, openai_name, testOpenAiKey("https://unused.example", invalid_key), &failure));
    for ([_][]const u8{ "http://host", "https://user@host", "https://host?q=1", "https://host#fragment" }) |base| try std.testing.expectError(error.InvalidBaseUrl, editSavedConnection(init, first_dir, openai_name, testOpenAiKey(base, "valid-key"), &failure));
    try std.testing.expect((try confirmSavedConnection(init, first_dir, second.committed, &failure)) == .committed);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".config/rui/preferences", .{}));
}

test "Host start guided connection materializes automatic routes and reuses the effective private source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = home_buffer[0..try tmp.dir.realPath(io, &home_buffer)];
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", home);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    try environment.put("GUIDED_EXISTING_KEY", "from-environment");
    const dir = try std.fs.path.join(arena.allocator(), &.{ home, "store" });
    var failure: start_report.Failure = undefined;
    const first = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://example.test", "first-key"), &failure);
    try std.testing.expect(first == .committed);
    const settings = try std.testing.allocator.create(hs.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const document = try saved(init, arena.allocator(), dir, settings, &failure);
    try std.testing.expect(!document.object.contains("providers"));
    try std.testing.expectEqualStrings("openai", connectionOpenAi(settings).name.slice());
    const first_identity = try first.committed.intended.?.identity(arena.allocator());
    try std.testing.expectEqualStrings(first_identity.key_file, connectionOpenAi(settings).credential.key.source.file);
    const reuse = try inspectConnection(init, dir);
    try std.testing.expect(reuse.reusable());
    const second = try editSavedConnection(init, dir, openai_name, .{ .key_login = .{ .endpoint = .{ .base = reuse.savedBase().? }, .key = .{ .existing = &reuse }, .publish = allowPublication } }, &failure);
    try std.testing.expect(second == .committed);
    var key: api_key.Key = .{};
    defer key.wipe();
    try std.testing.expect(try api_key.read((try second.committed.intended.?.identity(arena.allocator())).key_file, &key));
    try std.testing.expectEqualStrings("first-key", key.slice());
    var browser_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try provider_login.createConfigDirectory(init.io, home);
    const browser = try credential_location.default(init.environ_map, .chatgpt, &browser_path);
    const credentials = @import("codex_credentials.zig");
    const record = try init.gpa.create(credentials.Record);
    defer init.gpa.destroy(record);
    record.* = .{ .generation = 0, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 4_102_444_800, .refreshed_at = 1 };
    defer std.crypto.secureZero(u8, std.mem.asBytes(record));
    try record.account_id.set(codex_auth.fixture_account_id);
    try record.id_token.set(codex_auth.fixture_id_token);
    try record.access_token.set(codex_auth.fixture_access_token);
    try record.refresh_token.set("fixture-refresh");
    const scratch = try init.gpa.create(credentials.Scratch);
    defer init.gpa.destroy(scratch);
    try credentials.install(browser, record, null, scratch);
    const browser_dir = try std.fs.path.join(arena.allocator(), &.{ home, "browser-host" });
    const third = try editSavedConnection(init, browser_dir, openai_name, testOpenAiKey("https://browser.example/v1", "third-key"), &failure);
    try std.testing.expect(third == .committed);
    settings.deinit();
    settings.* = .{};
    _ = try saved(init, arena.allocator(), browser_dir, settings, &failure);
    try std.testing.expectEqualStrings("openai", connectionOpenAi(settings).name.slice());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".config/rui/openai.key", .{}));
}

test "Host start guided connection distinguishes key sync settings sync and retained cleanup identity" {
    for ([_]ConnectionFault{
        .{ .key = .write },
        .{ .key = .file_sync },
        .{ .key = .rename },
        .{ .key = .directory_sync },
        .{ .document = .write },
        .{ .document = .file_sync },
        .{ .document = .rename },
        .{ .document = .directory_sync },
        .{ .document = .write, .cleanup = error.AccessDenied },
        .{ .document = .write, .cleanup_sync = error.DirectorySyncFailed },
    }) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &environment);
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        try savedEdit(init, dir, "execution.backgroundAfterMs", "7", &failure);
        const saved_path = try savedPath(init, arena.allocator(), dir);
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const old = try arena.allocator().dupe(u8, (try private_file.read(std.testing.io, saved_path, &before)).?);
        const operation = publishNamedConnection(init, dir, .{ .named = .{ .name = openai_name, .change = testOpenAiKey("https://custom.example/v1", "private-fixture-key") } }, &failure, fault);
        if (fault.key != null and fault.key != .directory_sync) {
            try std.testing.expectError(switch (fault.key.?) {
                .write => error.InjectedCredentialWriteFailure,
                .file_sync => error.InjectedCredentialFileSyncFailure,
                .rename => error.InjectedCredentialRenameFailure,
                .directory_sync => unreachable,
            }, operation);
            var intact: [hs.max_document_bytes + 1]u8 = undefined;
            try std.testing.expectEqualStrings(old, (try private_file.read(std.testing.io, saved_path, &intact)).?);
            continue;
        }
        const result = try operation;
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        const document = (try private_file.read(std.testing.io, saved_path, &after)).?;
        if (fault.document == .directory_sync) {
            try std.testing.expectEqual(error.InjectedCredentialDirectorySyncFailure, result.unconfirmed.cause);
            const result_identity = try result.unconfirmed.check.intended.?.identity(arena.allocator());
            try std.testing.expect(try api_key.present(result_identity.key_file));
            try std.testing.expect(std.mem.indexOf(u8, document, result_identity.key_file) != null);
            try std.testing.expect((try confirmSavedConnection(init, dir, result.unconfirmed.check, &failure)) == .committed);
        } else {
            try std.testing.expect(result == .failed);
            try std.testing.expectEqualStrings(old, document);
            try std.testing.expectEqual(if (fault.key != null) error.InjectedCredentialDirectorySyncFailure else switch (fault.document.?) {
                .write => error.InjectedCredentialWriteFailure,
                .file_sync => error.InjectedCredentialFileSyncFailure,
                .rename => error.InjectedCredentialRenameFailure,
                .directory_sync => unreachable,
            }, result.failed.cause);
            const cleanup_cause: ?anyerror = if (fault.cleanup != null) fault.cleanup else fault.cleanup_sync;
            if (cleanup_cause) |cause| {
                try std.testing.expectEqual(cause, result.failed.cleanup.?.cause);
                const retained = result.failed.cleanup.?.key_file.slice();
                try std.testing.expect(std.mem.startsWith(u8, retained, dir));
                try std.testing.expectEqual(fault.cleanup != null, try api_key.present(retained));
                try std.testing.expect(std.mem.indexOf(u8, document, retained) == null);
            } else {
                try std.testing.expect(result.failed.cleanup == null);
                var directory = try std.Io.Dir.cwd().openDir(init.io, dir, .{ .iterate = true });
                defer directory.close(init.io);
                var entries = directory.iterate();
                while (try entries.next(init.io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".key"));
            }
        }
        var key_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try std.testing.expect(!try api_key.present(try credential_location.default(&environment, .openai, &key_path)));
    }
}

test "Host start guided reuse refuses source-only and auth-only supersession before chosen key resolution or publication" {
    const Change = enum { source, unauthenticated };
    const Gate = struct {
        var calls: usize = 0;
        fn publish() bool {
            calls += 1;
            return true;
        }
    };
    for (std.enums.values(Change)) |change| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = path_buffer[0..try tmp.dir.realPath(std.testing.io, &path_buffer)];
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &env);
        try provider_login.key(init, "global-key-kept");
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        const first = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://first.example/v1", "first-key"), &failure);
        const admitted = try inspectConnection(init, dir);
        try std.testing.expect(admitted.reusable());
        if (change == .unauthenticated) {
            try savedEdit(init, dir, "connections", "[{\"name\":\"openai\",\"label\":\"OpenAI\",\"base_url\":\"https://first.example/v1\",\"credential\":{\"kind\":\"key\",\"source\":{\"kind\":\"env\",\"name\":\"GUIDED_ENV_KEY\"},\"placement\":\"bearer\"},\"headers\":[],\"refusals\":[],\"formats\":[{\"family\":\"responses\",\"dialect\":\"openai-responses/2\",\"web_search\":true}],\"assign\":[],\"models\":{\"list\":\"openai\"}}]", &failure);
        } else {
            const second = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://first.example/v1", "second-key"), &failure);
            try std.Io.Dir.cwd().deleteFile(init.io, (try second.committed.intended.?.identity(arena.allocator())).key_file);
        }
        const target = try savedPath(init, arena.allocator(), dir);
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const bytes = try arena.allocator().dupe(u8, (try private_file.read(std.testing.io, target, &before)).?);
        Gate.calls = 0;
        try std.testing.expectError(error.ConnectionSuperseded, editSavedConnection(init, dir, openai_name, .{ .key_login = .{ .endpoint = .{ .base = admitted.savedBase().? }, .key = .{ .existing = &admitted }, .publish = Gate.publish } }, &failure));
        try std.testing.expectEqual(@as(usize, 0), Gate.calls);
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(bytes, (try private_file.read(std.testing.io, target, &after)).?);
        var key: api_key.Key = .{};
        defer key.wipe();
        const first_identity = try first.committed.intended.?.identity(arena.allocator());
        try std.testing.expect(try api_key.read(first_identity.key_file, &key));
        try std.testing.expectEqualStrings("first-key", key.slice());
        try std.testing.expect(try api_key.read(try credential_location.default(&env, .openai, &path_buffer), &key));
        try std.testing.expectEqualStrings("global-key-kept", key.slice());
        var directory = try std.Io.Dir.cwd().openDir(init.io, dir, .{ .iterate = true });
        defer directory.close(init.io);
        var entries = directory.iterate();
        var keys: usize = 0;
        while (try entries.next(init.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".key")) {
            keys += 1;
            try std.testing.expectEqualStrings(std.fs.path.basename(first_identity.key_file), entry.name);
        };
        try std.testing.expectEqual(@as(usize, 1), keys);
    }
}

test "Host start guided reuse refuses endpoint-only supersession with unchanged file env and default authority" {
    const Source = enum { file, env, default };
    const Gate = struct {
        var calls: usize = 0;
        fn publish() bool {
            calls += 1;
            return true;
        }
    };
    for (std.enums.values(Source)) |source| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("GUIDED_ENDPOINT_KEY", "environment-key");
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &env);
        try provider_login.key(init, "global-key-kept");
        var key_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const key_path = try credential_location.default(&env, .openai, &key_path_buffer);
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        try savedEdit(init, dir, "providers", "{\"openai\":{}}", &failure);
        try savedEdit(init, dir, "providers.openai.endpoint", "https://first.example/v1/responses", &failure);
        switch (source) {
            .file => try savedEdit(init, dir, "providers.openai.key", try std.fmt.allocPrint(arena.allocator(), "file:{s}", .{key_path}), &failure),
            .env => try savedEdit(init, dir, "providers.openai.key", "env:GUIDED_ENDPOINT_KEY", &failure),
            .default => {},
        }
        const admitted = try inspectConnection(init, dir);
        try std.testing.expect(admitted.reusable());
        try std.testing.expect(!admitted.unauthenticated);
        try savedEdit(init, dir, "providers.openai.endpoint", "https://second.example/v2/responses", &failure);
        const superseding = try inspectConnection(init, dir);
        try std.testing.expect(superseding.reusable() and !superseding.unauthenticated);
        try std.testing.expectEqualStrings("https://second.example/v2/responses", superseding.endpoint.slice());
        switch (source) {
            .file, .default => {
                try std.testing.expectEqualStrings(key_path, admitted.key_source.?.file.slice());
                try std.testing.expectEqualStrings(key_path, superseding.key_source.?.file.slice());
            },
            .env => {
                try std.testing.expectEqualStrings("GUIDED_ENDPOINT_KEY", admitted.key_source.?.env.slice());
                try std.testing.expectEqualStrings("GUIDED_ENDPOINT_KEY", superseding.key_source.?.env.slice());
            },
        }
        const target = try savedPath(init, arena.allocator(), dir);
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const bytes = try arena.allocator().dupe(u8, (try private_file.read(std.testing.io, target, &before)).?);
        if (source == .env) try env.put("GUIDED_ENDPOINT_KEY", "invalid key bytes") else try std.Io.Dir.cwd().deleteFile(init.io, key_path);
        Gate.calls = 0;
        try std.testing.expectError(error.ConnectionSuperseded, editSavedConnection(init, dir, openai_name, .{ .key_login = .{ .endpoint = .{ .url = admitted.endpoint.slice() }, .key = .{ .existing = &admitted }, .publish = Gate.publish } }, &failure));
        try std.testing.expectEqual(@as(usize, 0), Gate.calls);
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(bytes, (try private_file.read(std.testing.io, target, &after)).?);
        if (source == .env) {
            var key: api_key.Key = .{};
            defer key.wipe();
            try std.testing.expect(try api_key.read(key_path, &key));
            try std.testing.expectEqualStrings("global-key-kept", key.slice());
            try std.testing.expectEqualStrings("invalid key bytes", env.get("GUIDED_ENDPOINT_KEY").?);
        } else try std.testing.expect(!try api_key.present(key_path));
        var directory = try std.Io.Dir.cwd().openDir(init.io, dir, .{ .iterate = true });
        defer directory.close(init.io);
        var entries = directory.iterate();
        while (try entries.next(init.io)) |entry| try std.testing.expect(!std.mem.endsWith(u8, entry.name, ".key"));
    }
}

test "Host start guided reuse admits equivalent automatic omitted endpoint and default file sources" {
    const Source = enum { automatic, omitted_endpoint, explicit_file };
    for (std.enums.values(Source)) |source| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        try env.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &env);
        try provider_login.key(init, "global-source-key");
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        try savedEdit(init, dir, if (source == .automatic) "execution.backgroundAfterMs" else "providers", if (source == .automatic) "7" else "{\"openai\":{}}", &failure);
        const admitted = try inspectConnection(init, dir);
        try std.testing.expect(admitted.reusable());
        try std.testing.expectEqualStrings(providers.endpoint(.openai), admitted.endpoint.slice());
        if (source == .explicit_file) {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try savedEdit(init, dir, "providers.openai.key", try std.fmt.allocPrint(arena.allocator(), "file:{s}", .{try credential_location.default(&env, .openai, &path_buffer)}), &failure);
        }
        const saved_connection = try editSavedConnection(init, dir, openai_name, .{ .key_login = .{ .endpoint = .builtin, .key = .{ .existing = &admitted }, .publish = allowPublication } }, &failure);
        try std.testing.expect(saved_connection == .committed);
        const saved_connection_identity = try saved_connection.committed.intended.?.identity(arena.allocator());
        try std.testing.expectEqualStrings(admitted.endpoint.slice(), saved_connection_identity.endpoint);
        var key: api_key.Key = .{};
        defer key.wipe();
        try std.testing.expect(try api_key.read(saved_connection_identity.key_file, &key));
        try std.testing.expectEqualStrings("global-source-key", key.slice());
    }
}

test "Host start guided recheck separates supersession from publication durability at every fault phase" {
    const State = enum { matching, missing, other_endpoint, other_key };
    for (std.enums.values(State)) |state| for ([_]?private_file.Fault{ null, .write, .file_sync, .rename, .directory_sync }) |fault| {
        errdefer std.debug.print("recheck state={s} fault={s}\n", .{ @tagName(state), if (fault) |value| @tagName(value) else "none" });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const home = home_buffer[0..try tmp.dir.realPath(std.testing.io, &home_buffer)];
        var environment: std.process.Environ.Map = .init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("HOME", home);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &environment);
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        const first = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://first.example/v1", "private-first-key"), &failure);
        const path = try savedPath(init, arena.allocator(), dir);
        const first_identity = try first.committed.intended.?.identity(arena.allocator());
        switch (state) {
            .matching => {},
            .missing => try std.Io.Dir.cwd().deleteFile(init.io, path),
            .other_endpoint => try std.testing.expect(try editSavedConnection(init, dir, openai_name, .{ .edit = .{ .expected = first.committed.expected.entry, .patch = .{ .base_url = "https://other.example/v2" } } }, &failure) == .committed),
            .other_key => _ = try editSavedConnection(init, dir, openai_name, testOpenAiKey("https://first.example/v1", "private-second-key"), &failure),
        }
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const old = if (try private_file.read(std.testing.io, path, &before)) |bytes| try arena.allocator().dupe(u8, bytes) else null;
        const result = publishNamedConnection(init, dir, .{ .confirm = first.committed }, &failure, .{ .document = fault });
        if (state != .matching) {
            try std.testing.expect((try result) == .conflict);
            try std.testing.expectEqual(state == .missing, (try result).conflict == null);
        } else if (fault != null and fault != .directory_sync) {
            try std.testing.expectError(switch (fault.?) {
                .write => error.InjectedCredentialWriteFailure,
                .file_sync => error.InjectedCredentialFileSyncFailure,
                .rename => error.InjectedCredentialRenameFailure,
                .directory_sync => unreachable,
            }, result);
        } else {
            const confirmed = try result;
            if (fault == .directory_sync) {
                try std.testing.expect(confirmed == .unconfirmed);
                try std.testing.expectEqual(error.InjectedCredentialDirectorySyncFailure, confirmed.unconfirmed.cause);
                try std.testing.expect(confirmed.unconfirmed.check.intended.?.entry.eql(first.committed.intended.?.entry.slice()));
            } else try std.testing.expect(confirmed == .committed);
        }
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        const current = try private_file.read(std.testing.io, path, &after);
        try std.testing.expectEqual(old == null, current == null);
        if (old) |bytes| try std.testing.expectEqualStrings(bytes, current.?);
        try std.testing.expect(try api_key.present(first_identity.key_file));
        if (state == .matching) try std.testing.expect((try confirmSavedConnection(init, dir, first.committed, &failure)) == .committed);
    };
}

test "Host detached check shares source admission then resolves and seals without opening a Store" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("CHECK_MYSQL_URL", "mysql://user:password@127.0.0.1:9/database");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &root);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    const cases = [_]struct { args: []const []const u8, foreground: bool = true, detached: bool = true }{
        .{ .args = &.{} },
        .{ .args = &.{ "--set", "execution.backgroundAfterMs=3" } },
        .{ .args = &.{ "--set", "interface.lifetime=stdin" }, .detached = false },
        .{ .args = &.{ "--set", "tools.bash.path=relative/bash" }, .detached = false },
        .{ .args = &.{ "--set", "tools.bash.path=relative/bash", "--set", "tools.bash.path=/bin/bash" } },
        .{ .args = &.{ "--set", "interface.dir=/tmp/unsaved-check-interface" }, .detached = false },
        .{ .args = &.{ "--set", "execution.paused=true" } },
        .{ .args = &.{ "--set", "execution.backgroundAfterMs=0" }, .foreground = false, .detached = false },
        .{ .args = &.{ "--set", "execution.backgroundAfterMs=-1" }, .foreground = false, .detached = false },
        .{ .args = &.{ "--set", "providers.codex.credentialFile=/tmp/check-credential", "--set", "providers.codex.endpoint=https://example.com/responses" }, .foreground = false, .detached = false },
        .{ .args = &.{ "--set", "providers.openai.key=env:CHECK_ABSENT_KEY" }, .foreground = false, .detached = false },
    };
    for (cases, 0..) |case, index| for (std.enums.values(Admission)) |door| {
        errdefer std.debug.print("check admission case {d}, door {s}\n", .{ index, @tagName(door) });
        settings.* = .{};
        defer settings.deinit();
        var failure: start_report.Failure = undefined;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "--set", "providers={}" });
        try args.appendSlice(gpa, case.args);
        const parsed = try parseForTest(arena.allocator(), args.items);
        const admitted: anyerror!void = admit: {
            intake(init, &parsed, dir, settings, &failure, door) catch |err| break :admit err;
            _ = admitSelected(init, dir, settings, &failure) catch |err| break :admit err;
        };
        if (if (door == .foreground) case.foreground else case.detached) {
            try admitted;
        } else {
            try std.testing.expectError(error.SettingsInvalid, admitted);
            try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
        }
    };
    var host = try tmp.dir.openDir(init.io, "host-dir", .{});
    defer host.close(init.io);
    try host.writeFile(init.io, .{ .sub_path = "host.json", .data = "{\"providers\":{},\"store\":{\"mysql\":{\"url\":{\"env\":\"CHECK_MYSQL_URL\"}}}}" });
    try host.setFilePermissions(init.io, "host.json", .fromMode(0o600), .{});
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    const parsed = try parseForTest(arena.allocator(), &.{});
    try intake(init, &parsed, dir, settings, &failure, .detached);
    _ = try admitSelected(init, dir, settings, &failure);
    try std.testing.expectEqual(.mysql, std.meta.activeTag(settings.store));
}

test "Host restart sources preserve current release provider semantics" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    try environment.put("HOME", "/nonexistent-upgrade-provider-test-home");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init: std.process.Init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = gpa, .io = std.testing.io, .environ_map = &environment, .preopens = .empty };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(init.io, "host", .{ .permissions = .fromMode(0o700) });
    defer host.close(init.io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = root[0..try host.realPath(init.io, &root)];
    const without = try std.fmt.allocPrint(arena.allocator(), "{s}/without.json", .{dir});
    try host.writeFile(init.io, .{ .sub_path = "without.json", .data = "{\"execution\":{\"backgroundAfterMs\":2}}" });
    for ([_][]const u8{"without.json"}) |name| try host.setFilePermissions(init.io, name, .fromMode(0o600), .{});
    const Served = struct { codex: bool = false, openai: bool = false, chatgpt: bool = false };
    const Case = struct { argv: []const []const u8, served: Served };
    for ([_]Case{
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir }, .served = .{ .codex = true } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir, "--settings", without }, .served = .{ .codex = true } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir, "--set", "providers.chatgpt={}" }, .served = .{ .chatgpt = true } },
    }) |case| {
        const running = try @import("serve_grammar.zig").runningSources(arena.allocator(), case.argv);
        const request = try restartSources(arena.allocator(), .{ .dir = dir, .settings_file = running.settings_file, .assignments = running.assignments });
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "--store", request.dir });
        if (request.settings_file) |file| try args.appendSlice(gpa, &.{ "--settings", file });
        for (request.assignments) |value| try args.appendSlice(gpa, &.{ "--set", value });
        var problem: cli_args.Refusal = undefined;
        const parsed = try cli_args.Command.host_serve.definition().parse(args.items, arena.allocator(), &problem);
        const settings = try gpa.create(@import("host_settings.zig").Settings);
        defer gpa.destroy(settings);
        settings.* = .{};
        defer settings.deinit();
        var failure: @import("start_report.zig").Failure = undefined;
        try fillAt(init, &parsed, dir, settings, &failure);
        const entries = settings.providers.entries;
        try std.testing.expectEqual(case.served, Served{ .codex = entries.codex != null, .openai = entries.openai != null, .chatgpt = entries.chatgpt != null });
    }
}

test "SH-155 connection key sources load a valid key and refuse missing, invalid, command and non-key credentials" {
    const gpa = std.testing.allocator;
    const State = enum { valid, missing, invalid };
    const Source = enum { saved, file, env };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    for (std.enums.values(Source)) |source_kind| for (std.enums.values(State)) |state| {
        var environment: std.process.Environ.Map = .init(gpa);
        defer environment.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const sub = try std.fmt.allocPrint(a, "{s}-{s}", .{ @tagName(source_kind), @tagName(state) });
        const config = try std.fmt.allocPrint(a, "{s}/.config/rui", .{sub});
        var sub_dir = try tmp.dir.createDirPathOpen(std.testing.io, config, .{ .permissions = .fromMode(0o700) });
        sub_dir.close(std.testing.io);
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, sub });
        try environment.put("HOME", dir);
        const key_file = try std.fmt.allocPrint(a, "{s}/key", .{dir});
        const key_text: ?[]const u8 = switch (state) {
            .valid => "sk-sh155-valid-key-0001",
            .invalid => "not a key",
            .missing => null,
        };
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const location: []const u8 = switch (source_kind) {
            .saved => try credential_location.connectionKeyFile(&environment, "alpha", &path_buffer),
            .file => key_file,
            .env => "",
        };
        if (key_text) |bytes| switch (source_kind) {
            .env => try environment.put("SH155_KEY", bytes),
            else => try private_file.publish(std.testing.io, location, try std.fmt.allocPrint(a, "{s}\n", .{bytes})),
        };
        const access: served_connection.Connection.Access = .{ .key = switch (source_kind) {
            .saved => .saved,
            .file => .{ .file = key_file },
            .env => .{ .env = "SH155_KEY" },
        } };
        const init = initForTest(&arena, &environment);

        var source_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const source = try connectionKeySource(init, "alpha", access, &source_buffer);
        const expected_tag: std.meta.Tag(KeySource) = if (source_kind == .env) .env else .file;
        try std.testing.expectEqual(expected_tag, std.meta.activeTag(source));

        var key_buffer: [api_key.max_key_bytes + 2]u8 = undefined;
        const loaded = loadConnectionKey(init, "alpha", access, &key_buffer);
        switch (state) {
            .valid => try std.testing.expectEqualStrings(key_text.?, try loaded),
            .missing => try std.testing.expectError(error.ApiKeyMissing, loaded),
            .invalid => try std.testing.expectError(error.InvalidApiKey, loaded),
        }
    };

    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var key_buffer: [api_key.max_key_bytes + 2]u8 = undefined;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const command: served_connection.Connection.Access = .{ .key = .{ .command = "printf sk-sh155-command-key" } };
    try std.testing.expectError(error.ConnectionUnserved, loadConnectionKey(init, "alpha", command, &key_buffer));
    try std.testing.expectError(error.ConnectionUnserved, connectionKeySource(init, "alpha", command, &path_buffer));
    const device: served_connection.Connection.Access = .{ .sign_in = .device };
    try std.testing.expectError(error.ConnectionUnserved, loadConnectionKey(init, "alpha", device, &key_buffer));
    try std.testing.expectError(error.ConnectionUnserved, connectionKeySource(init, "alpha", device, &path_buffer));
}

test "command key captures bounded stdout with a fixed cwd and restricted environment" {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", "/synthetic-home");
    try environment.put("SYNTHETIC_SECRET", "must-not-be-inherited");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const command_key = @import("command_key.zig");
    const deadline: std.Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = 1 }, .clock = .awake };
    const clock = TestCommandClock{};
    var cancelled: std.atomic.Value(bool) = .init(false);
    var buffer: [api_key.max_key_bytes + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const command = "test \"$PWD\" = / && test \"$HOME\" = /synthetic-home && test \"$PATH\" = /usr/local/bin:/usr/bin:/bin && test -z \"${SYNTHETIC_SECRET+x}\" && printf 'hidden-stderr' >&2 && printf 'synthetic-key\\n'";
    try std.testing.expectEqualStrings("synthetic-key", try command_key.loadWithClock(init, command, &buffer, deadline, &cancelled, &clock));
    try std.testing.expectError(error.CommandKeyFailed, command_key.loadWithClock(init, "printf 'secret' >&2; exit 4", &buffer, deadline, &cancelled, &clock));
    try std.testing.expectError(error.InvalidApiKey, command_key.loadWithClock(init, "printf 'two words'", &buffer, deadline, &cancelled, &clock));
    try std.testing.expectError(error.InvalidApiKey, command_key.loadWithClock(init, "true", &buffer, deadline, &cancelled, &clock));
    try std.testing.expectError(error.InvalidApiKey, command_key.loadWithClock(init, "printf 'key\\n\\n'", &buffer, deadline, &cancelled, &clock));
    try std.testing.expectEqual(@as(usize, api_key.max_key_bytes), (try command_key.loadWithClock(init, "printf '%01024d\\n' 0", &buffer, deadline, &cancelled, &clock)).len);
    try std.testing.expectError(error.InvalidApiKey, command_key.loadWithClock(init, "printf '%02000d' 0", &buffer, deadline, &cancelled, &clock));
    var expired = TestCommandClock{};
    expired.expired.store(true, .release);
    try std.testing.expectError(error.CommandKeyTimeout, command_key.loadWithClock(init, "sleep 30", &buffer, deadline, &cancelled, &expired));
}

const TestCommandClock = struct {
    expired: std.atomic.Value(bool) = .init(false),
    pub fn now(self: *const @This(), _: std.Io, _: std.Io.Clock) std.Io.Timestamp {
        return .{ .nanoseconds = if (self.expired.load(.acquire)) 1 else 0 };
    }
};

test "command key deadline stops running commands and descendants holding stdout" {
    const poll = @import("test_poll");
    const Observer = struct {
        const Observation = extern struct { kind: c_int, value: c_int };
        extern fn rui_bash_observe(pid: c_int, observation: *Observation) c_int;
        dir: std.Io.Dir,
        io: std.Io,
        leader: ?std.posix.pid_t,
        fn ready(self: @This()) bool {
            self.dir.access(self.io, "ready", .{}) catch return false;
            if (self.leader) |pid| {
                var observation: Observation = undefined;
                return rui_bash_observe(pid, &observation) == 1;
            }
            return true;
        }
    };
    const Worker = struct {
        init: std.process.Init,
        command: []const u8,
        deadline: std.Io.Clock.Timestamp,
        clock: *const TestCommandClock,
        cancelled: *const std.atomic.Value(bool),
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var buffer: [api_key.max_key_bytes + 2]u8 = undefined;
            defer std.crypto.secureZero(u8, &buffer);
            _ = @import("command_key.zig").loadWithClock(self.init, self.command, &buffer, self.deadline, self.cancelled, self.clock) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    const deadline: std.Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = 1 }, .clock = .awake };
    for ([_][]const u8{
        "mkfifo \"$HOME/hold\"; echo $$ > \"$HOME/leader\"; echo ready > \"$HOME/ready\"; read -r value < \"$HOME/hold\"",
        "mkfifo \"$HOME/hold\"; exec 1>&-; echo $$ > \"$HOME/leader\"; echo ready > \"$HOME/ready\"; read -r value < \"$HOME/hold\"",
        "mkfifo \"$HOME/hold\"; echo $$ > \"$HOME/leader\"; (echo ready > \"$HOME/ready\"; read -r value < \"$HOME/hold\") & exit 0",
    }, 0..) |command, case| {
        var clock = TestCommandClock{};
        var cancelled: std.atomic.Value(bool) = .init(false);
        var worker: Worker = .{ .init = init, .command = command, .deadline = deadline, .clock = &clock, .cancelled = &cancelled };
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        var joined = false;
        defer if (!joined) {
            cancelled.store(true, .release);
            thread.join();
        };
        const watchdog: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(15), .clock = .awake });
        const leader_ready = Observer{ .dir = dir.dir, .io = io, .leader = null };
        poll.waitUntil(io, watchdog, leader_ready, Observer.ready) catch return error.TestHelperNotReady;
        const leader_text = try dir.dir.readFileAlloc(io, "leader", std.testing.allocator, .limited(64));
        defer std.testing.allocator.free(leader_text);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, leader_text, " \r\n"), 10);
        if (case == 2) poll.waitUntil(io, watchdog, Observer{ .dir = dir.dir, .io = io, .leader = pid }, Observer.ready) catch return error.TestHelperNotExited;
        try std.testing.expect(!worker.done.load(.acquire));
        clock.expired.store(true, .release);
        poll.waitUntil(io, watchdog, &worker.done, poll.isSet) catch return error.TestHelperDidNotStop;
        thread.join();
        joined = true;
        try std.testing.expectEqual(@as(?anyerror, error.CommandKeyTimeout), worker.failure);
        try std.testing.expectEqual(@as(c_int, -1), std.c.kill(pid, @fromBackingInt(@intCast(0))));
        try std.testing.expectEqual(std.posix.E.SRCH, std.posix.errno(-1));
        try dir.dir.deleteFile(io, "ready");
        try dir.dir.deleteFile(io, "leader");
        try dir.dir.deleteFile(io, "hold");
    }
}

test "a failed handover is unconfirmed only where the old Host may still be running, and a refusal is the child's" {
    const activation = @import("host_activation.zig");
    const cause = try protocol.Bounded(64).from("OutOfMemory");
    const Row = struct { selected: activation.Selected, kind: HostLaunchResult.Cause.Kind, err: anyerror };
    const rows = [_]Row{
        .{ .selected = .{ .outcome = .{ .unconfirmed = .verifying } }, .kind = .setup, .err = error.HostRestartUnconfirmed },
        .{ .selected = .{ .outcome = .{ .faulted = .{ .effect = .stop, .cause = cause } } }, .kind = .setup, .err = error.HostRestartUnconfirmed },
        .{ .selected = .{ .outcome = .{ .faulted = .{ .effect = .resolve_target, .cause = cause } } }, .kind = .setup, .err = error.HostRestartFailed },
        .{ .selected = .{ .outcome = .{ .failed = .stopping } }, .kind = .setup, .err = error.HostRestartFailed },
        .{ .selected = .{ .failed = .of(.observation, error.OutOfMemory) }, .kind = .setup, .err = error.HostRestartFailed },
        .{ .selected = .{ .failed = .of(.selection, error.NoVerifiedRelease) }, .kind = .setup, .err = error.HostRestartFailed },
        .{ .selected = .{ .outcome = .{ .refused = .{ .stage = .starting, .failure = start_report.Failure.init(.settings_invalid, "refused") } } }, .kind = .child_refused, .err = error.HostStartupFailed },
    };
    for (rows) |row| {
        var result: HostLaunchResult = .failed(.setup, error.HostStartupFailed);
        handoverFailed(&result, row.selected);
        try std.testing.expectEqual(row.kind, result.outcome.failed.cause.kind);
        try std.testing.expectEqual(row.err, result.outcome.failed.cause.err);
        try std.testing.expect(result.outcome.failed.detail == .handover);
    }
}

test "Anthropic preset plan owns the connection name after the intent expires" {
    const gpa = std.testing.allocator;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const storage = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(storage);
    var scratch = std.heap.FixedBufferAllocator.init(storage);
    var document: std.json.Value = .{ .object = .{} };
    var failure: start_report.Failure = undefined;
    const plan = try planNamedConnection(scratch.allocator(), &document, settings, .{
        .name = served_connection.Name.parse("anthropic-2").?,
        .change = .{ .anthropic = "synthetic-key" },
    }, null, &failure);
    const entry = plan.write.document.object.get("connections").?.array.items[0];
    const name = entry.object.get("name").?.string;
    try std.testing.expect(scratch.ownsSlice(@constCast(name)));
    try std.testing.expectEqualStrings("anthropic-2", name);
}

test "Anthropic preset keeps the key private and preserves other accounts" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    var failure: start_report.Failure = undefined;
    const name = served_connection.Name.parse("anthropic-2").?;
    const key = "synthetic-second-key";
    const change: ConnectionChange = .{ .anthropic = key };
    const cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.InvalidApiKey, discoverAnthropic(init, dir, name, "bad key", &cancel));
    try std.testing.expectError(error.Cancelled, discoverAnthropic(init, dir, name, key, &cancel));
    const first = try editSavedConnection(init, dir, served_connection.Name.parse("anthropic").?, .{ .anthropic = "synthetic-first-key" }, &failure);
    try std.testing.expect(first == .committed);
    const scratch = arena.allocator();
    const draft = try prepareDraftConnection(init, scratch, dir, name, change, &failure);
    try std.testing.expectEqualStrings(key, draft.input.pasted_key);
    try std.testing.expect(std.mem.indexOf(u8, draft.input.document, key) == null);
    const candidate = (try parse(scratch, draft.input.document, &failure)).object.get("connections").?.array.items;
    try std.testing.expectEqual(1, candidate.len);
    var expected = try parse(scratch, anthropic_preset, &failure);
    try put(scratch, &expected, "name", .{ .string = name.slice() });
    try std.testing.expectEqualStrings(try encoded(scratch, expected), try encoded(scratch, candidate[0]));
    try std.testing.expect((try editSavedConnection(init, dir, name, change, &failure)) == .committed);
    try std.testing.expect((try editSavedConnection(init, dir, name, change, &failure)) == .conflict);
    const settings = try scratch.create(hs.Settings);
    settings.* = .{};
    defer settings.deinit();
    const document = try saved(init, scratch, dir, settings, &failure);
    try std.testing.expect(std.mem.indexOf(u8, try encoded(scratch, document), key) == null);
    try std.testing.expectEqual(2, settings.connections.entries.len);
    for (settings.connections.entries, [_][]const u8{ "synthetic-first-key", key }) |*entry, want| {
        try std.testing.expectEqualStrings("Anthropic", entry.value.label);
        try std.testing.expectEqual(.@"x-api-key", entry.value.keyPlacement());
        var stored: api_key.Key = .{};
        defer stored.wipe();
        try std.testing.expect(try api_key.read(entry.value.credential.key.source.file, &stored));
        try std.testing.expectEqualStrings(want, stored.slice());
    }
}

test "Anthropic preset discovery uses the Store CA for a GET and returns the first usable model" {
    const Peer = @import("http").testing.Peer;
    const ModelId = protocol.Bounded(protocol.max_model_bytes);
    const runPeerCheck = @import("connection_check.zig").runPeerCheck;
    const Fixture = struct {
        init: std.process.Init,
        candidate: NamedCandidate,

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (peer.streams.items.len > 1) return peer.respond(stream, 200, "{\"data\":[]}");
            peer.respond(stream, 200,
                \\{"data":[{"id":"not valid"},{"id":"claude-test"},{"id":"another"}]}
            );
        }

        fn work(self: *const @This(), deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool), done: *std.atomic.Value(bool)) !ModelId {
            defer done.store(true, .release);
            return self.candidate.firstModel(self.init, deadline, cancel);
        }
    };
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const init = initForTest(&arena, &env);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &path);
    const peer = try Peer.start(gpa, .{ .tls = .h2, .url_host = "localhost", .on_request = Fixture.respond });
    defer peer.stop();
    const scratch = arena.allocator();
    const ca = try std.Io.Dir.cwd().realPathFileAlloc(init.io, peer.caPath(), scratch);
    var failure: start_report.Failure = undefined;
    try savedEdit(init, dir, "network.caFile", ca, &failure);
    const name = served_connection.Name.parse("anthropic").?;
    const change: ConnectionChange = .{ .anthropic = "synthetic-key" };
    const draft = try prepareDraftConnection(init, scratch, dir, name, change, &failure);
    const document = try parse(scratch, draft.input.document, &failure);
    try std.testing.expectEqualStrings(ca, lookup(document, "network.caFile").?.string);
    var prepared = try prepareNamedCandidate(init, scratch, dir, name, change, &failure);
    defer prepared.settings.deinit();
    var local = prepared.entry.*;
    local.value.base_url = std.mem.cutSuffix(u8, peer.url(), "/responses").?;
    prepared.entry = &local;
    const fixture: Fixture = .{ .init = init, .candidate = prepared };
    const model = try runPeerCheck(ModelId, Fixture.work, peer, &fixture);
    try std.testing.expectEqualStrings("claude-test", model.slice());
    try std.testing.expectEqual(1, peer.streams.items.len);
    const listing = peer.streams.items[0];
    try std.testing.expectEqualStrings("GET", listing.method.items);
    try std.testing.expectEqualStrings("/v1/models?limit=1000", listing.path.items);
    try std.testing.expectEqualStrings("", listing.authorization.items);
    try std.testing.expectError(error.NoModels, runPeerCheck(ModelId, Fixture.work, peer, &fixture));
    try std.testing.expectEqual(2, peer.streams.items.len);
    try std.testing.expectEqualStrings("GET", peer.streams.items[1].method.items);
}
