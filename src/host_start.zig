const provider_selection = @import("provider_selection.zig");
const credential_location = @import("credential_location.zig");
const std = @import("std");
const hs = @import("host_settings.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const saved_file = @import("host_settings_file.zig");
const checkpoint = @import("host_settings_checkpoint.zig");
const transfer = @import("host_launch_transfer.zig");
const cli_args = @import("cli_args.zig");
const providers = @import("providers.zig");
const served_connection = @import("connection.zig");
const protocol = @import("protocol.zig");
const api_key = @import("api_key.zig");
const provider_login = @import("provider_login.zig");
const credentials = @import("codex_credentials.zig");
const connection_order = @import("connection_order.zig");
const platform = @import("platform.zig");
const stderr = @import("stderr.zig");

const secret_value = @import("secret_value.zig");
const codex_auth = @import("codex_auth.zig");
const start_report = @import("start_report.zig");
pub const ShutdownPolicy = hs.Interface.Lifetime;

const checks: hs.Checks = .{ .preset = saved_file.checkPreset, .host_field = @import("host_headers.zig").reservedForConnection };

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

fn matches(pattern: []const u8, path: []const u8) bool {
    var a = std.mem.splitScalar(u8, pattern, '.');
    var b = std.mem.splitScalar(u8, path, '.');
    while (a.next()) |part| {
        const concrete = b.next() orelse return false;
        if (!std.mem.eql(u8, part, "*") and !std.mem.eql(u8, part, concrete)) return false;
    }
    return b.next() == null;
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
    for (hs.leaves) |leaf| {
        if (std.mem.eql(u8, leaf.kind, "path") and matches(leaf.pattern, path)) {
            try assign(settings, init.gpa, path, leaf.sample_text, failure);
            const dot = std.mem.lastIndexOfScalar(u8, path, '.').?;
            var child: std.json.Value = .{ .object = .{} };
            try child.object.put(gpa, path[dot + 1 ..], json);
            return assign(settings, init.gpa, path[0..dot], try encoded(gpa, child), failure);
        }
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
    return saved_file.read(init.io, init.gpa, gpa, host, settings, checks, failure, .{});
}

pub fn savedEdit(init: std.process.Init, dir: []const u8, path: []const u8, value: ?[]const u8, failure: *start_report.Failure) !void {
    if (std.mem.eql(u8, path, "connections")) {
        const result = try publishConnectionChange(init, dir, .{ .replace = value }, failure, .{});
        if (result.done.uncertain) |cause| return cause;
        return;
    }
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const target = try savedPath(init, gpa, dir);
    var directory = try std.Io.Dir.cwd().createDirPathOpen(init.io, std.fs.path.dirname(target).?, .{ .permissions = .fromMode(0o700) });
    directory.close(init.io);
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    const Edit = struct {
        init: std.process.Init,
        gpa: std.mem.Allocator,
        path: []const u8,
        value: ?[]const u8,
        failure: *start_report.Failure,
        fn apply(ctx: @This(), current: ?[]const u8) !?[]const u8 {
            const init_ = ctx.init;
            return editSaved(init_, ctx.gpa, ctx.path, ctx.value, ctx.failure, current);
        }
    };
    switch (try credentials.editPrivate(target, buffer, Edit{ .init = init, .gpa = gpa, .path = path, .value = value, .failure = failure }, Edit.apply, null)) {
        .committed => {},
        .unconfirmed => |cause| return cause,
    }
}

/// A move that failed after the document was published is not a move that changed nothing: a retry would move again.
pub const MoveResult = union(enum) { done: connection_order.Outcome, uncertain: anyerror };

/// Moves the saved connection `name` one place within the document's `connections` list, under the document's lock.
pub fn moveSavedConnection(init: std.process.Init, dir: []const u8, name: []const u8, direction: connection_order.Direction, failure: *start_report.Failure) !MoveResult {
    return moveSavedConnectionWithFault(init, dir, name, direction, failure, null);
}

fn moveSavedConnectionWithFault(init: std.process.Init, dir: []const u8, name: []const u8, direction: connection_order.Direction, failure: *start_report.Failure, fault: ?credentials.PrivateFault) !MoveResult {
    const result = try publishConnectionChange(init, dir, .{ .move = .{ .name = name, .direction = direction } }, failure, .{ .document = fault });
    const done = result.done;
    return if (done.uncertain) |cause| .{ .uncertain = cause } else .{ .done = done.receipt.moved };
}

fn editSaved(init: std.process.Init, gpa: std.mem.Allocator, path: []const u8, value: ?[]const u8, failure: *start_report.Failure, current: ?[]const u8) !?[]const u8 {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var document: std.json.Value = .{ .object = .{} };
    if (current) |bytes| {
        try hs.apply(settings, init.gpa, bytes, .file, checks, failure);
        document = try parse(gpa, bytes, failure);
    }
    var automatic_buffer: AutomaticBuffer = undefined;
    const automatic_set: []const protocol.Provider = if (!document.object.contains("providers")) automaticProviders(init, &automatic_buffer) else &.{};
    if (value) |given| {
        try input(init, settings, path, given, failure);
        const all = try complete(gpa, settings, failure);
        const admitted = lookup(all, path) orelse return invalid(failure, "settings", "assignment did not produce a setting");
        if (std.mem.startsWith(u8, path, "store.")) {
            const selected_store = lookup(all, "store").?;
            if (document.object.getPtr("store")) |old| {
                if (old.* == .object) {
                    var keys = old.object.iterator();
                    while (keys.next()) |entry| if (!selected_store.object.contains(entry.key_ptr.*)) {
                        _ = old.object.swapRemove(entry.key_ptr.*);
                        break;
                    };
                }
            }
        }
        try editProviders(gpa, &document, path, admitted, automatic_set);
    } else {
        const all = try complete(gpa, settings, failure);
        if (lookup(all, path)) |existing| {
            var sample = try encoded(gpa, existing);
            for (hs.leaves) |leaf| if (std.mem.eql(u8, leaf.kind, "path") and matches(leaf.pattern, path)) {
                sample = try gpa.dupe(u8, leaf.sample_text);
                break;
            };
            try assign(settings, init.gpa, path, sample, failure);
        } else {
            var sample: []const u8 = "null";
            for (hs.leaves) |leaf| if (matches(leaf.pattern, path)) {
                sample = leaf.sample_text;
                break;
            };
            try assign(settings, init.gpa, path, sample, failure);
        }
        try editProviders(gpa, &document, path, null, automatic_set);
    }
    return try encodeSaved(init, gpa, document, settings, failure);
}

fn encodeSaved(init: std.process.Init, gpa: std.mem.Allocator, document: std.json.Value, settings: *hs.Settings, failure: *start_report.Failure) ![]const u8 {
    const bytes = try encoded(gpa, document);
    if (bytes.len > hs.max_document_bytes) return invalid(failure, "settings", "saved document exceeds the document byte bound");
    settings.deinit();
    try hs.apply(settings, init.gpa, bytes, .file, checks, failure);
    try detachedPaths(settings, failure);
    return bytes;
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

    pub fn isRetired(self: *const SavedConnections, name: served_connection.Name) bool {
        for (self.retired[0..self.retired_len]) |reserved| {
            if (reserved.eql(name)) return true;
        }
        return false;
    }
};

/// `dir` is the local Host settings directory selected by the caller.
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
    responses_path: ?protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes),
    revision: SavedRevision,
    credential: SavedCredentialKind,

    pub fn deinit(self: *SavedConnectionDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.base_url);
        self.* = undefined;
    }
};

/// Returns editable fields and their revision from one private settings read.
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
        const responses = entry.value.onlyResponses();
        const label = try allocator.dupe(u8, entry.value.label);
        errdefer allocator.free(label);
        return .{
            .name = name,
            .label = label,
            .responses_path = if (responses) |endpoint| try .from(endpoint.requestPath()) else null,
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
    /// The caller owns and wipes the borrowed input. The transaction never adds it to JSON.
    pasted_key: []const u8,
    file: []const u8,
    environment: []const u8,
    command: []const u8,
};

pub const ConnectionPatch = struct {
    label: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    credential: ?CredentialEdit = null,
};

pub const ConnectionChange = union(enum) {
    add: struct { label: []const u8, base_url: []const u8, credential: CredentialEdit },
    edit: struct { expected: SavedRevision, patch: ConnectionPatch },
    remove: SavedRevision,
};

pub const PublicationCheck = struct {
    name: served_connection.Name,
    expected: union(enum) { entry: SavedRevision, retired },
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
    return publishNamedConnection(init, dir, name, .{ .change = change }, failure, .{});
}

/// Recheck the attempted publication under the settings lock without replaying it.
pub fn confirmSavedConnection(init: std.process.Init, dir: []const u8, check: PublicationCheck, failure: *start_report.Failure) !ConnectionPublication {
    return publishNamedConnection(init, dir, check.name, .{ .confirm = check.expected }, failure, .{});
}

fn entryRevision(gpa: std.mem.Allocator, entry: std.json.Value) !SavedRevision {
    var revision: SavedRevision = undefined;
    std.crypto.hash.sha2.Sha256.hash(try encoded(gpa, entry), &revision, .{});
    return revision;
}

fn jsonValue(gpa: std.mem.Allocator, value: anytype, failure: *start_report.Failure) !std.json.Value {
    return parse(gpa, try std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false }), failure);
}

const ConnectionIntent = union(enum) {
    named: Named,
    replace: ?[]const u8,
    move: Move,
    guided: Guided,
    confirm_guided: *const Connection,

    const Named = struct {
        name: served_connection.Name,
        action: union(enum) { change: ConnectionChange, confirm: @FieldType(PublicationCheck, "expected") },
    };
    const Move = struct { name: []const u8, direction: connection_order.Direction };
    const Guided = struct { endpoint: []const u8, key: ConnectionKey, publish: *const fn () bool };
};

const ConnectionReceipt = union(enum) {
    named: PublicationCheck,
    guided: Connection,
    replaced,
    moved: connection_order.Outcome,
};

const ConnectionResult = union(enum) {
    unchanged,
    conflict: ?SavedRevision,
    reserved,
    done: struct { receipt: ConnectionReceipt, uncertain: ?anyerror = null },
    failed: ConnectionFailure,
};

const ConnectionPlan = union(enum) {
    settled: ConnectionResult,
    sync: ConnectionReceipt,
    rewrite: ConnectionReceipt,
    write: struct { document: std.json.Value, receipt: ConnectionReceipt, key: ?Key = null },

    const Key = union(enum) { pasted: []const u8, guided: ConnectionIntent.Guided };
};

const ConnectionMutation = union(enum) {
    named: ConnectionIntent.Named,
    replace: ?std.json.Value,
    move: ConnectionIntent.Move,
    guided: ConnectionIntent.Guided,
};

fn replaceConnectionList(gpa: std.mem.Allocator, document: *std.json.Value, list: ?std.json.Value) !void {
    const remaining = if (list) |next| next.array.items else &.{};
    var reservations: ?std.json.Array = null;
    if (lookup(document.*, "connections")) |prior| {
        for (prior.array.items) |item| {
            const name = item.object.get("name").?.string;
            if (connection_order.indexOf(remaining, name) != null) continue;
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

fn connectionTransition(gpa: std.mem.Allocator, current: std.json.Value, settings: *const hs.Settings, mutation: ConnectionMutation, key_path: []const u8, failure: *start_report.Failure) !ConnectionPlan {
    var document: std.json.Value = .{ .object = try current.object.clone(gpa) };
    switch (mutation) {
        .replace => |list| {
            try replaceConnectionList(gpa, &document, list);
            return .{ .write = .{ .document = document, .receipt = .replaced } };
        },
        .move => |move| {
            const prior = lookup(current, "connections") orelse return .{ .settled = .{ .done = .{ .receipt = .{ .moved = .absent } } } };
            var list: std.json.Value = .{ .array = try prior.array.clone() };
            const outcome = connection_order.move(&list.array, move.name, move.direction);
            const receipt: ConnectionReceipt = .{ .moved = outcome };
            if (outcome != .moved) return .{ .settled = .{ .done = .{ .receipt = receipt } } };
            try replaceConnectionList(gpa, &document, list);
            return .{ .write = .{ .document = document, .receipt = receipt } };
        },
        .guided => |guide| {
            if (settings.retired_connections.contains("openai")) return .{ .settled = .reserved };
            var connection: Connection = .{};
            try connection.endpoint.set(guide.endpoint);
            try connection.key_file.set(key_path);
            try putOpenAiConnection(gpa, &document, guide.endpoint, key_path, failure);
            return .{ .write = .{ .document = document, .receipt = .{ .guided = connection }, .key = .{ .guided = guide } } };
        },
        .named => |intent| return planNamedConnection(gpa, &document, settings, intent, key_path, failure),
    }
}

fn planNamedConnection(gpa: std.mem.Allocator, document: *std.json.Value, settings: *const hs.Settings, intent: ConnectionIntent.Named, key_path: ?[]const u8, failure: *start_report.Failure) !ConnectionPlan {
    const name = intent.name.slice();
    const prior = lookup(document.*, "connections") orelse std.json.Value{ .array = .init(gpa) };
    const index = connection_order.indexOf(prior.array.items, name);
    const revision = if (index) |i| try entryRevision(gpa, prior.array.items[i]) else null;
    const retired = settings.retired_connections.contains(name);
    const change = switch (intent.action) {
        .confirm => |expected| {
            const matches_entry = switch (expected) {
                .entry => |want| revision != null and std.mem.eql(u8, &want, &revision.?),
                .retired => revision == null and retired,
            };
            if (!matches_entry) return .{ .settled = .{ .conflict = revision } };
            return .{ .sync = .{ .named = .{ .name = intent.name, .expected = expected } } };
        },
        .change => |change| change,
    };
    switch (change) {
        .add => {
            if (revision != null) return .{ .settled = .{ .conflict = revision } };
            if (retired or std.meta.stringToEnum(protocol.Provider, name) != null) return .{ .settled = .reserved };
        },
        .remove, .edit => {
            const expected = if (change == .remove) change.remove else change.edit.expected;
            if (revision == null or !std.mem.eql(u8, &expected, &revision.?)) return .{ .settled = .{ .conflict = revision } };
        },
    }
    var list: std.json.Value = .{ .array = try prior.array.clone() };
    var check: PublicationCheck = .{ .name = intent.name, .expected = .retired };
    var key: ?ConnectionPlan.Key = null;
    if (change == .remove) {
        _ = list.array.orderedRemove(index.?);
    } else {
        const patch: ConnectionPatch = if (change == .edit) change.edit.patch else .{
            .label = change.add.label,
            .base_url = change.add.base_url,
            .credential = change.add.credential,
        };
        const entry = if (index) |i| edit: {
            const slot = &list.array.items[i];
            slot.object = try slot.object.clone(gpa);
            break :edit slot;
        } else add: {
            try list.array.append(try jsonValue(gpa, .{
                .name = name,
                .formats = .{.{ .family = "responses", .dialect = "openai-responses/2", .web_search = false }},
                .headers = &[_]std.json.Value{},
                .refusals = &[_]std.json.Value{},
                .assign = &[_]std.json.Value{},
                .models = .{ .list = "openai" },
            }, failure));
            break :add &list.array.items[list.array.items.len - 1];
        };
        if (patch.label) |label| try put(gpa, entry, "label", .{ .string = label });
        if (patch.base_url) |url| try put(gpa, entry, "base_url", .{ .string = url });
        if (patch.credential) |credential| {
            try put(gpa, entry, "credential", try savedCredentialValue(gpa, credential, key_path, failure));
            if (credential == .pasted_key) key = .{ .pasted = credential.pasted_key };
        }
        const next = try entryRevision(gpa, entry.*);
        if (key == null and revision != null and std.mem.eql(u8, &next, &revision.?)) return .{ .settled = .unchanged };
        check.expected = .{ .entry = next };
    }
    try replaceConnectionList(gpa, document, list);
    return .{ .write = .{ .document = document.*, .receipt = .{ .named = check }, .key = key } };
}

const check_worker = @import("connection_check_worker.zig");

pub const DraftConnection = struct {
    input: check_worker.Candidate,
    credential_env_name: ?[]const u8,
};

/// Preview uses the same revision, reservation, sparse edit and validation as Save.
/// Its detached document is owned by scratch. A pasted key remains borrowed from the edit.
pub fn prepareDraftConnection(init: std.process.Init, scratch: std.mem.Allocator, dir: []const u8, name: served_connection.Name, change: ConnectionChange, failure: *start_report.Failure) !DraftConnection {
    if (change == .remove) return invalid(failure, "connections", "Remove has no draft to test");
    if (!std.fs.path.isAbsolute(dir) or platform.resolveClientSelection(dir) != .directory) return error.UnsupportedHostConfiguration;
    const settings = try scratch.create(hs.Settings);
    settings.* = .{};
    defer settings.deinit();
    const current = try saved(init, scratch, dir, settings, failure);
    if (settings.store != .sqlite) return error.UnsupportedHostConfiguration;
    var document: std.json.Value = .{ .object = try current.object.clone(scratch) };
    const plan = try planNamedConnection(scratch, &document, settings, .{ .name = name, .action = .{ .change = change } }, null, failure);
    const key = switch (plan) {
        .settled => |settled| switch (settled) {
            .unchanged => "",
            .conflict => return error.ConnectionSuperseded,
            .reserved => return invalid(failure, "connections", "that route ID is reserved"),
            else => unreachable,
        },
        .write => |write| written: {
            _ = try encodeSaved(init, scratch, write.document, settings, failure);
            break :written if (write.key) |secret| secret.pasted else "";
        },
        .sync, .rewrite => unreachable,
    };
    try detachedPaths(settings, failure);
    try hs.checkServedConnections(settings, failure);
    const entry = for (settings.connections.entries) |*candidate| {
        if (candidate.value.name.eql(name)) break candidate;
    } else unreachable;
    var candidate_entries: std.json.Array = .init(scratch);
    try candidate_entries.append(.{ .object = entry.document });
    var candidate: std.json.Value = .{ .object = .{} };
    try put(scratch, &candidate, "connections", .{ .array = candidate_entries });
    if (lookup(document, "network.caFile")) |ca| try put(scratch, &candidate, "network.caFile", ca);
    const payload = try encoded(scratch, candidate);
    const access = entry.value.access();
    if (access == .sign_in) return error.UnsupportedHostConfiguration;
    return .{
        .input = .{ .document = payload, .pasted_key = key },
        .credential_env_name = if (access == .key) switch (access.key) {
            .env => |variable| try scratch.dupe(u8, variable),
            .saved => if (key.len == 0) variable: {
                var buffer: [credential_location.max_variable_bytes]u8 = undefined;
                break :variable try scratch.dupe(u8, credential_location.connectionKeyVariable(name.slice(), &buffer).?);
            } else null,
            .file, .command => null,
        } else null,
    };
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
    const access = entry.access();
    if (access == .sign_in) return .invalid;
    const pasted = if (payload.pasted_key.len == 0) null else payload.pasted_key;
    if (pasted) |key| {
        if (access != .key or access.key != .saved or !api_key.valid(key)) return .invalid;
    }
    var connected: providers.Connected = .{};
    defer connected.wipe();
    resolveConnection(init, settings, entry, &connected, &failure, .{ .serving = .{ .deadline = deadline, .cancel = cancel } }, pasted) catch return .credential_unavailable;
    const served = connected.served(entry) orelse return .invalid;
    const ca_file = if (settings.network.ca_file) |*ca| ca.slice() else null;
    const observed = @import("connection_check.zig").probe(init.gpa, init.io, &served, ca_file, deadline, cancel) catch return .credential_unavailable;
    return .{ .observed = observed };
}

fn savedCredentialValue(gpa: std.mem.Allocator, credential: CredentialEdit, key_path: ?[]const u8, failure: *start_report.Failure) !std.json.Value {
    if (credential == .keyless) return jsonValue(gpa, .{ .kind = "none" }, failure);
    const source = switch (credential) {
        .keyless => unreachable,
        .pasted_key => |key| staged: {
            if (!api_key.valid(key)) return error.InvalidApiKey;
            break :staged if (key_path) |path| try jsonValue(gpa, .{ .kind = "file", .path = path }, failure) else try jsonValue(gpa, .{ .kind = "saved" }, failure);
        },
        .file => |path| try jsonValue(gpa, .{ .kind = "file", .path = path }, failure),
        .environment => |env| try jsonValue(gpa, .{ .kind = "env", .name = env }, failure),
        .command => |command| try jsonValue(gpa, .{ .kind = "command", .command = command }, failure),
    };
    return jsonValue(gpa, .{ .kind = "key", .placement = "bearer", .source = source }, failure);
}

const ConnectionTransaction = struct {
    init: std.process.Init,
    gpa: std.mem.Allocator,
    dir: []const u8,
    directory: std.Io.Dir,
    key_path: @FieldType(Connection, "key_file") = .{},
    intent: ConnectionIntent,
    failure: *start_report.Failure,
    fault: ConnectionFault,
    outcome: ConnectionResult = .unchanged,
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
        const plan = if (ctx.intent == .confirm_guided) confirm: {
            const connection = ctx.intent.confirm_guided;
            if (!try matchesGuidedConnection(ctx.init, settings, connection)) return error.ConnectionSuperseded;
            break :confirm ConnectionPlan{ .rewrite = .{ .guided = connection.* } };
        } else plan: {
            const mutation: ConnectionMutation = switch (ctx.intent) {
                .replace => |value| .{ .replace = if (value) |given| next: {
                    try input(ctx.init, settings, "connections", given, ctx.failure);
                    break :next lookup(try complete(ctx.gpa, settings, ctx.failure), "connections") orelse
                        return invalid(ctx.failure, "settings", "assignment did not produce a setting");
                } else null },
                .move => |move| .{ .move = move },
                .named => |named| .{ .named = named },
                .guided => |guide| .{ .guided = guide },
                .confirm_guided => unreachable,
            };
            break :plan try connectionTransition(ctx.gpa, document, settings, mutation, ctx.key_path.slice(), ctx.failure);
        };
        switch (plan) {
            .settled => |outcome| ctx.outcome = outcome,
            .sync => |receipt| {
                ctx.outcome = .{ .done = .{ .receipt = receipt } };
                credentials.syncPrivateDirectory(ctx.directory) catch |cause| {
                    ctx.outcome.done.uncertain = cause;
                };
            },
            .rewrite => |receipt| {
                ctx.outcome = .{ .done = .{ .receipt = receipt } };
                return current;
            },
            .write => |write| {
                const key_bytes = if (write.key) |key| switch (key) {
                    .pasted => |bytes| bytes,
                    .guided => |guide| try ctx.guidedKey(settings, document, guide),
                } else null;
                const bytes = try encodeSaved(ctx.init, ctx.gpa, write.document, settings, ctx.failure);
                try hs.checkServedConnections(settings, ctx.failure);
                if (key_bytes) |secret| {
                    const path = ctx.key_path.slice();
                    if (write.key.? == .guided) {
                        if (std.Io.Dir.cwd().statFile(ctx.init.io, path, .{ .follow_symlinks = false })) |_| return error.PathAlreadyExists else |err| switch (err) {
                            error.FileNotFound => {},
                            else => return err,
                        }
                        if (!write.key.?.guided.publish()) return error.LoginInterrupted;
                    }
                    if (!try api_key.create(path, secret, &ctx.staged, ctx.fault.key)) return error.PathAlreadyExists;
                }
                ctx.outcome = .{ .done = .{ .receipt = write.receipt } };
                return bytes;
            },
        }
        return null;
    }

    fn guidedKey(ctx: *@This(), settings: *hs.Settings, document: std.json.Value, guide: ConnectionIntent.Guided) ![]const u8 {
        try checkStart(ctx.init, .{ .dir = ctx.dir }, ctx.failure);
        if (guide.key == .provided) return guide.key.provided;
        const automatic = !document.object.contains("providers");
        var served: hs.ProviderEntry(.api_key) = .{};
        defer served.key.bytes.wipe();
        if (try servedOpenAi(ctx.init, settings, &served)) {
            try matchConnectionSource(ctx.init, guide.key.existing, guide.endpoint, &served);
            try resolve(ctx.init, &served.key);
            if (!api_key.valid(served.key.value())) return error.ApiKeyMissing;
            return ctx.gpa.dupe(u8, served.key.value());
        }
        if (automatic) {
            try matchConnectionSource(ctx.init, guide.key.existing, guide.endpoint, &served);
            try defaultProviders(ctx.init, settings, ctx.failure);
        } else {
            const entry = if (settings.providers.entries.openai) |*entry| entry else return error.ConnectionSuperseded;
            try matchConnectionSource(ctx.init, guide.key.existing, guide.endpoint, entry);
        }
        try resolveProviders(ctx.init, settings, ctx.failure);
        const entry = settings.providers.entries.openai orelse return error.ApiKeyMissing;
        if (!api_key.valid(entry.key.value())) return error.ApiKeyMissing;
        return ctx.gpa.dupe(u8, entry.key.value());
    }
};

fn publishConnectionChange(init: std.process.Init, dir: []const u8, intent: ConnectionIntent, failure: *start_report.Failure, fault: ConnectionFault) !ConnectionResult {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const target = try savedPath(init, gpa, dir);
    const parent = std.fs.path.dirname(target).?;
    const open: std.Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    const add = intent == .named and intent.named.action == .change and intent.named.action.change == .add;
    var directory = if (add or intent == .guided or intent == .replace)
        try std.Io.Dir.cwd().createDirPathOpen(init.io, parent, .{ .permissions = .fromMode(0o700), .open_options = open })
    else
        std.Io.Dir.cwd().openDir(init.io, parent, open) catch |err| switch (err) {
            error.FileNotFound => if (intent == .named) return .{ .conflict = null } else return err,
            else => return err,
        };
    defer directory.close(init.io);
    var ctx: ConnectionTransaction = .{ .init = init, .gpa = gpa, .dir = dir, .directory = directory, .intent = intent, .failure = failure, .fault = fault };
    const key_name: ?[]const u8 = switch (intent) {
        .guided => "openai",
        .named => |*named| if (named.action == .change) source: {
            const credential = switch (named.action.change) {
                .add => |change| change.credential,
                .edit => |change| change.patch.credential,
                .remove => null,
            };
            break :source if (credential != null and credential.? == .pasted_key) named.name.slice() else null;
        } else null,
        else => null,
    };
    if (key_name) |name| try ctx.key_path.set(try newConnectionKeyPath(init, gpa, parent, name));
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    const publication = credentials.editPrivate(target, buffer, &ctx, ConnectionTransaction.apply, fault.document) catch |cause| {
        if (!ctx.staged) return cause;
        discardStagedKey(init, directory, ctx.key_path.slice(), fault) catch |cleanup| {
            return .{ .failed = .{ .cause = cause, .cleanup = .{ .cause = cleanup, .key_file = ctx.key_path } } };
        };
        return .{ .failed = .{ .cause = cause } };
    };
    if (publication == .unconfirmed) ctx.outcome.done.uncertain = publication.unconfirmed;
    return ctx.outcome;
}

fn publishNamedConnection(init: std.process.Init, dir: []const u8, name: served_connection.Name, action: @FieldType(ConnectionIntent.Named, "action"), failure: *start_report.Failure, fault: ConnectionFault) !ConnectionPublication {
    if (platform.resolveClientSelection(dir) == .mysql) return invalid(failure, "settings", "a local Host settings directory is required");
    return switch (try publishConnectionChange(init, dir, .{ .named = .{ .name = name, .action = action } }, failure, fault)) {
        .unchanged => .unchanged,
        .conflict => |revision| .{ .conflict = revision },
        .reserved => .reserved,
        .done => |done| if (done.uncertain) |cause| .{ .unconfirmed = .{ .check = done.receipt.named, .cause = cause } } else .{ .committed = done.receipt.named },
        .failed => |failed| if (failed.cleanup == null) failed.cause else .{ .failed = failed },
    };
}

fn guidedPublication(result: ConnectionResult) !ConnectionSave {
    return switch (result) {
        .done => |done| if (done.uncertain) |cause| .{ .uncertain = .{ .connection = done.receipt.guided, .cause = cause } } else .{ .saved = done.receipt.guided },
        .failed => |failed| .{ .failed = failed },
        .reserved => error.ConnectionSuperseded,
        .conflict, .unchanged => unreachable,
    };
}

pub const openai_endpoint = @import("provider_name.zig").api_endpoint;
pub const EndpointEdit = union(enum) { unchanged: []const u8, base: []const u8 };
pub const ConnectionKey = union(enum) { provided: []const u8, existing: *const ConnectionInfo };
pub const Connection = struct {
    endpoint: protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes) = .{},
    key_file: protocol.Bounded(hs.max_path_bytes) = .{},
};
pub const ConnectionSave = union(enum) {
    saved: Connection,
    uncertain: struct { connection: Connection, cause: anyerror },
    failed: ConnectionFailure,
};

pub const ConnectionFailure = struct {
    cause: anyerror,
    cleanup: ?struct { cause: anyerror, key_file: @FieldType(Connection, "key_file") } = null,

    pub fn writeReport(self: *const ConnectionFailure, writer: *std.Io.Writer) !void {
        try writer.print("Connection not saved ({s})", .{@errorName(self.cause)});
        if (self.cleanup) |*cleanup| {
            try writer.print("; private key cleanup unconfirmed ({s}). Remove the unreferenced staged key with: rm -f -- ", .{@errorName(cleanup.cause)});
            try @import("TerminalText.zig").writeShellWord(writer, cleanup.key_file.slice());
        }
        try writer.writeByte('\n');
    }
};

pub fn saveConnection(init: std.process.Init, dir: []const u8, endpoint_edit: EndpointEdit, key: ConnectionKey, model: []const u8, publish: *const fn () bool) !ConnectionSave {
    return saveConnectionWithFault(init, dir, endpoint_edit, key, model, publish, .{});
}

const ConnectionFault = struct { key: ?credentials.PrivateFault = null, document: ?credentials.PrivateFault = null, cleanup: ?anyerror = null, cleanup_sync: ?anyerror = null };

fn discardStagedKey(init: std.process.Init, directory: std.Io.Dir, path: []const u8, fault: ConnectionFault) !void {
    if (fault.cleanup) |cause| return cause;
    std.Io.Dir.cwd().deleteFile(init.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (fault.cleanup_sync) |cause| return cause;
    try credentials.syncPrivateDirectory(directory);
}

fn saveConnectionWithFault(init: std.process.Init, dir: []const u8, endpoint_edit: EndpointEdit, key: ConnectionKey, model: []const u8, publish: *const fn () bool, fault: ConnectionFault) !ConnectionSave {
    if (key == .provided and !api_key.valid(key.provided)) return error.InvalidApiKey;
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const endpoint = switch (endpoint_edit) {
        .unchanged => |endpoint| endpoint,
        .base => |base| try @import("endpoint_value.zig").endpointUnder(arena.allocator(), base, "/responses", .refused),
    };
    try @import("endpoint_value.zig").validateEndpoint(endpoint);
    try @import("endpoint_value.zig").validateKeyEndpoint(endpoint, null, false);
    if (!@import("model_capability.zig").validModelSyntax(model)) return error.InvalidModel;
    var failure: start_report.Failure = undefined;
    return guidedPublication(try publishConnectionChange(init, dir, .{ .guided = .{ .endpoint = endpoint, .key = key, .publish = publish } }, &failure, fault));
}

fn openAiConnectionText(gpa: std.mem.Allocator, endpoint: []const u8, key_file: []const u8) ![]const u8 {
    const split = splitEndpoint(endpoint);
    var path_field: std.Io.Writer.Allocating = .init(gpa);
    defer path_field.deinit();
    if (split.path) |path| try path_field.writer.print(",\"path\":{f}", .{std.json.fmt(path, .{})});
    return std.fmt.allocPrint(gpa, "{{\"name\":\"openai\",\"label\":\"OpenAI\",\"base_url\":{f},\"credential\":{{\"kind\":\"key\",\"source\":{{\"kind\":\"file\",\"path\":{f}}},\"placement\":\"bearer\"}},\"headers\":[],\"refusals\":[],\"formats\":[{{\"family\":\"responses\",\"dialect\":\"openai-responses/2\"{s},\"web_search\":true}}],\"assign\":[],\"models\":{{\"list\":\"openai\"}}}}", .{ std.json.fmt(split.base, .{}), std.json.fmt(key_file, .{}), path_field.written() });
}

const SplitEndpoint = struct { base: []const u8, path: ?[]const u8 };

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
        const document = try openAiConnectionText(arena.allocator(), endpoint, "/keys/openai.key");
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
        const resolved = try served_connection.resolve(&parsed, .{ .id = "", .native_family = .responses }, &url_buffer);
        try std.testing.expectEqualStrings(endpoint, resolved.url);
    }
}

fn putOpenAiConnection(gpa: std.mem.Allocator, document: *std.json.Value, endpoint: []const u8, key_file: []const u8, failure: *start_report.Failure) !void {
    var list: std.json.Value = .{ .array = if (lookup(document.*, "connections")) |existing| try existing.array.clone() else .init(gpa) };
    if (connection_order.indexOf(list.array.items, "openai")) |index| _ = list.array.orderedRemove(index);
    try list.array.append(try parse(gpa, try openAiConnectionText(gpa, endpoint, key_file), failure));
    try replaceConnectionList(gpa, document, list);
}

pub fn connectionAssignment(init: std.process.Init, gpa: std.mem.Allocator, dir: []const u8, connection: *const Connection) ![]const u8 {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    var document = try saved(init, gpa, dir, settings, &failure);
    try putOpenAiConnection(gpa, &document, connection.endpoint.slice(), connection.key_file.slice(), &failure);
    return std.fmt.allocPrint(gpa, "connections={s}", .{try encoded(gpa, lookup(document, "connections").?)});
}

pub fn confirmConnection(init: std.process.Init, dir: []const u8, connection: *const Connection) !ConnectionSave {
    return confirmConnectionWithFault(init, dir, connection, null);
}

fn confirmConnectionWithFault(init: std.process.Init, dir: []const u8, connection: *const Connection, fault: ?credentials.PrivateFault) !ConnectionSave {
    var failure: start_report.Failure = undefined;
    return guidedPublication(try publishConnectionChange(init, dir, .{ .confirm_guided = connection }, &failure, .{ .document = fault }));
}

fn matchesGuidedConnection(init: std.process.Init, settings: *const hs.Settings, connection: *const Connection) !bool {
    var entry: hs.ProviderEntry(.api_key) = .{};
    if (!try servedOpenAi(init, settings, &entry)) return false;
    const endpoint = if (entry.endpoint) |*value| value.slice() else openai_endpoint;
    return entry.key.source == .file and !entry.unauthenticated.value and
        std.mem.eql(u8, endpoint, connection.endpoint.slice()) and
        std.mem.eql(u8, entry.key.source.file.slice(), connection.key_file.slice());
}

pub const ConnectionInfo = struct {
    endpoint: protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes) = .{},
    readiness: @import("provider_selection.zig").Readiness = .missing,
    key_source: ?@FieldType(hs.Secret(.provider_saved), "source") = null,
    unauthenticated: bool = false,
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

fn servedOpenAi(init: std.process.Init, settings: *const hs.Settings, entry: *hs.ProviderEntry(.api_key)) !bool {
    for (settings.connections.entries) |*item| {
        const served = &item.value;
        if (!std.mem.eql(u8, served.name.slice(), "openai")) continue;
        var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
        const resolved = served_connection.resolve(served, .{ .id = "", .native_family = .responses }, &url_buffer) catch return error.ConnectionUnserved;
        entry.endpoint = .{};
        try entry.endpoint.?.text.set(resolved.url);
        if (std.meta.activeTag(served.access()) == .none) {
            entry.unauthenticated.value = true;
            return true;
        }
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        switch (try connectionKeySource(init, served.name.slice(), served.access(), &path_buffer)) {
            .file => |path| try entry.key.useFile(path),
            .env => |name| {
                entry.key.source = .{ .env = .{} };
                try entry.key.source.env.set(name);
            },
        }
        return true;
    }
    return false;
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

/// The connection a sign-in form starts from: the one at `dir` when there is a Host and a target, else the default OpenAI one.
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
    const from_connection = servedOpenAi(init, settings, &served) catch |err| {
        if (err == error.OutOfMemory) return err;
        result.readiness = .credential_error;
        return result;
    };
    const entry = if (from_connection) &served else if (settings.providers.entries.openai) |*value| value else {
        try result.endpoint.set(openai_endpoint);
        return result;
    };
    try result.endpoint.set(if (entry.endpoint) |*value| value.slice() else openai_endpoint);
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

fn readDocumentAt(init: std.process.Init, source: []const u8, settings: *hs.Settings, failure: *start_report.Failure) !bool {
    if (std.mem.eql(u8, source, "-")) return readPipeAt(init, .stdin(), settings, failure);
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    var cwd: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = if (std.fs.path.isAbsolute(source)) source else try std.fs.path.join(gpa, &.{ cwd[0..try std.Io.Dir.cwd().realPath(init.io, &cwd)], source });
    const bytes = credentials.readPrivate(path, buffer) catch return invalid(failure, "settings", "must be a readable private file within the document byte bound");
    const document = bytes orelse return invalid(failure, "settings", "file does not exist");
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

pub noinline fn report(io: std.Io, attempt: Attempt, failure: *const start_report.Failure) void {
    var buffer: [start_report.max_line_bytes]u8 = undefined;
    std.Io.File.stdout().writeStreamingAll(io, start_report.line(failure, &buffer)) catch {};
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
        if (server.stdio) |stdio| {
            for (stdio.env.names[0..stdio.env.len], stdio.env.values[0..stdio.env.len]) |*key, *source| {
                resolve(init, source) catch |err| {
                    var path_buffer: [start_report.max_refusal_message_bytes]u8 = undefined;
                    const path = try std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}.stdio.env.{s}", .{ name.slice(), key.slice() });
                    return resolutionFailure(failure, path, source.source, err);
                };
            }
        } else if (server.url.slice().len != 0) {
            resolve(init, &server.bearer_token) catch |err| {
                var path_buffer: [128]u8 = undefined;
                return resolutionFailure(failure, try std.fmt.bufPrint(&path_buffer, "tools.mcp.{s}.bearerToken", .{name.slice()}), server.bearer_token.source, err);
            };
        }
    }
    return hs.seal(settings, failure);
}

pub const ConnectionResolution = union(enum) { admission, serving: struct { deadline: std.Io.Clock.Timestamp, cancel: *const std.atomic.Value(bool) } };

pub fn resolveConnections(init: std.process.Init, settings: *const hs.Settings, connected: *providers.Connected, failure: *start_report.Failure, mode: ConnectionResolution) !void {
    connected.wipe();
    for (settings.connections.entries) |*entry| try resolveConnection(init, settings, &entry.value, connected, failure, mode, null);
}

fn resolveConnection(init: std.process.Init, settings: *const hs.Settings, served: *const served_connection.Connection, connected: *providers.Connected, failure: *start_report.Failure, mode: ConnectionResolution, pasted_key: ?[]const u8) !void {
    const name = served.name.slice();
    const access = served.access();
    const field: []const u8 = switch (access) {
        .sign_in, .none => "credential",
        .key => "key",
    };
    var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
    const resolved = served_connection.resolve(served, .{ .id = "", .native_family = .responses }, &url_buffer) catch |err| return connectionFailure(failure, name, field, err);
    const fixture = hs.fixtureEndpoint(settings, resolved.url);
    const presentation: providers.Connected.Presentation = .{
        .label = served.label,
        .codec = resolved.codec,
        .web_search = if (served.endpointFor(.responses)) |endpoint| endpoint.web_search else false,
        .list = switch (served.models.list) {
            .openai => .openai,
            .chatgpt_plan => .chatgpt_plan,
            .catalog, .anthropic => null,
        },
    };
    switch (access) {
        .sign_in => |kind| {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = credential_location.connectionCredentialFile(init.environ_map, name, &path_buffer) catch |err| return connectionFailure(failure, name, field, err);
            connected.add(served.name, presentation, resolved.url, .{ .sign_in = .{ .kind = kind, .path = path } }, fixture) catch |err| return connectionFailure(failure, name, field, err);
            return;
        },
        .none => {
            connected.add(served.name, presentation, resolved.url, .none, fixture) catch |err| return connectionFailure(failure, name, field, err);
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
    connected.add(served.name, presentation, resolved.url, .{ .key = bytes }, fixture) catch |err| return connectionFailure(failure, name, field, err);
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
                            if (err == error.ApiKeyMissing) stderr.diagnostic("rui: no OpenAI API key; save one with `" ++ comptime protocol.Provider.openai.facts().login.? ++ "`, then start the Host again.\n", .{});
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
        .file => |path| api_key.trimNewline(try credentials.readPrivate(path, buffer) orelse return error.ApiKeyMissing),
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
    // APFS rejects malformed UTF-8 filenames, so the created file uses valid UTF-8.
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
    try private.writeFile(init.io, .{ .sub_path = "host.json", .data = "{\"providers\":{},\"tools\":{\"bash\":{\"timeoutMs\":17}},\"execution\":{\"activeCapacity\":3},\"interface\":{\"lifetime\":\"stdin\"}}" });
    const parsed = try parseForTest(arena.allocator(), &.{ "--settings", path, "--set", "tools.bash.timeoutMs=99", "--set", "execution.activeCapacity=4", "--set", "providers.codex={}" });
    try fillAt(init, &parsed, try testHostDir(&tmp, &host_root), settings, &failure);
    try std.testing.expectEqual(@as(u64, 99), settings.tools.bash.timeout_ms.value);
    try std.testing.expectEqual(@as(usize, 4), settings.execution.active_capacity.value);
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
        const before = try arena.allocator().dupe(u8, (try credentials.readPrivate(saved_path, &before_buffer)).?);
        try std.testing.expectError(error.SettingsInvalid, savedEdit(init, dir, path, "relative/path", &failure));
        try std.testing.expectEqual(start_report.StartError.settings_invalid, failure.code);
        const expected = try std.fmt.allocPrint(arena.allocator(), "{s}: {s}", .{ path, case.reason });
        try std.testing.expectEqualStrings(expected, failure.message.slice());
        var after_buffer: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(before, (try credentials.readPrivate(saved_path, &after_buffer)).?);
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

test "moving a saved connection rewrites host.json in order, and says when it cannot" {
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
    var failure: start_report.Failure = undefined;
    // No document yet: nothing to move.
    try std.testing.expectEqual(MoveResult{ .done = .absent }, try moveSavedConnection(init, dir, "alpha", .down, &failure));
    const entry = "{{\"name\":\"{s}\",\"label\":\"L\",\"base_url\":\"https://{s}.example/v1\",\"credential\":{{\"kind\":\"key\",\"source\":{{\"kind\":\"env\",\"name\":\"RUI_TEST_KEY\"}},\"placement\":\"bearer\"}},\"headers\":[],\"refusals\":[],\"formats\":[{{\"family\":\"responses\",\"dialect\":\"openai-responses/3\",\"web_search\":false}}],\"assign\":[],\"models\":{{\"list\":\"openai\"}}}}";
    const list = try std.fmt.allocPrint(arena.allocator(), "[" ++ entry ++ "," ++ entry ++ "]", .{ "alpha", "alpha", "beta", "beta" });
    try savedEdit(init, dir, "connections", list, &failure);
    try std.testing.expectEqual(MoveResult{ .done = .moved }, try moveSavedConnection(init, dir, "alpha", .down, &failure));
    try std.testing.expectEqual(MoveResult{ .done = .edge }, try moveSavedConnection(init, dir, "alpha", .down, &failure));
    try std.testing.expectEqual(MoveResult{ .done = .absent }, try moveSavedConnection(init, dir, "gamma", .up, &failure));
    var buffer: [hs.max_document_bytes + 1]u8 = undefined;
    const target = try savedPath(init, arena.allocator(), dir);
    const bytes = try std.Io.Dir.cwd().readFile(init.io, target, &buffer);
    const beta = std.mem.indexOf(u8, bytes, "\"beta\"").?;
    const alpha = std.mem.indexOf(u8, bytes, "\"alpha\"").?;
    try std.testing.expect(beta < alpha);
    // A failure before the document is published leaves it as it was; one after it says the move happened.
    try std.testing.expectError(error.InjectedCredentialWriteFailure, moveSavedConnectionWithFault(init, dir, "beta", .down, &failure, .write));
    try std.testing.expect(std.mem.indexOf(u8, try std.Io.Dir.cwd().readFile(init.io, target, &buffer), "\"beta\"").? < alpha);
    const after_sync = try moveSavedConnectionWithFault(init, dir, "beta", .down, &failure, .directory_sync);
    try std.testing.expect(after_sync == .uncertain);
    const moved_bytes = try std.Io.Dir.cwd().readFile(init.io, target, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, moved_bytes, "\"alpha\"").? < std.mem.indexOf(u8, moved_bytes, "\"beta\"").?);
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
    const add: ConnectionChange = .{ .add = .{ .label = "Beta", .base_url = "http://localhost:42069/v1", .credential = .keyless } };
    const raw_alpha =
        \\[{
        \\ "name":"alpha", "label":"Alpha", "base_url":"https://example.test/v1",
        \\ "credential":{"kind":"key","source":{"kind":"command","command":"exit 1"},"placement":"bearer"},
        \\ "formats":[{"family":"responses","dialect":"openai-responses/3","path":"/custom","web_search":true}],
        \\ "headers":[{"name":"x-team","from":{"kind":"literal","value":"ops"}}],
        \\ "refusals":[{"status":403,"body_contains":"denied","means":"refused_for_access"}],
        \\ "assign":[], "models":{"list":"openai","allow":["sample"]}
        \\}]
    ;
    try savedEdit(init, dir, "connections", raw_alpha, &failure);
    const initial = try inspectSavedConnections(init, dir, &failure);
    const alpha_revision = initial.slice()[0].revision;
    var alpha_detail = (try inspectSavedConnection(init, dir, alpha, gpa, &failure)).?;
    defer alpha_detail.deinit(gpa);
    try std.testing.expectEqual(alpha_revision, alpha_detail.revision);
    try std.testing.expectEqualStrings("/custom", alpha_detail.responses_path.?.slice());
    const added = try editSavedConnection(init, dir, beta, add, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(added));
    const duplicate = try editSavedConnection(init, dir, beta, add, &failure);
    try std.testing.expectEqual(added.committed.expected.entry, duplicate.conflict.?);
    try savedEdit(init, dir, "execution.activeCapacity", "7", &failure);
    _ = try moveSavedConnection(init, dir, "beta", .up, &failure);
    const patch: ConnectionChange = .{ .edit = .{ .expected = alpha_revision, .patch = .{ .label = "Alpha renamed" } } };
    const edited = try editSavedConnection(init, dir, alpha, patch, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(edited));
    const stale = try editSavedConnection(init, dir, alpha, patch, &failure);
    try std.testing.expectEqual(edited.committed.expected.entry, stale.conflict.?);
    const stale_remove = try editSavedConnection(init, dir, alpha, .{ .remove = alpha_revision }, &failure);
    try std.testing.expectEqual(stale.conflict, stale_remove.conflict);
    const current = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(beta, current.slice()[0].name);
    try std.testing.expectEqual(added.committed.expected.entry, current.slice()[0].revision);
    try std.testing.expectEqual(alpha, current.slice()[1].name);
    try std.testing.expectEqualStrings("Alpha renamed", current.slice()[1].label.slice());
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const doc = try saved(init, arena.allocator(), dir, settings, &failure);
    try std.testing.expectEqual(@as(usize, 7), settings.execution.active_capacity.value);
    var expected = (try parse(arena.allocator(), raw_alpha, &failure)).array.items[0];
    try put(arena.allocator(), &expected, "label", .{ .string = "Alpha renamed" });
    try expectJsonEqual(expected, lookup(doc, "connections").?.array.items[1]);

    // The CLI can replace the whole list. An older form then conflicts with that entry.
    const cli_alpha = try std.mem.replaceOwned(u8, arena.allocator(), raw_alpha, "Alpha", "CLI Alpha");
    try savedEdit(init, dir, "connections", cli_alpha, &failure);
    const stale_after_cli = try editSavedConnection(init, dir, alpha, .{ .remove = edited.committed.expected.entry }, &failure);
    const after_cli = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(after_cli.slice()[0].revision, stale_after_cli.conflict.?);
    try std.testing.expectEqualStrings("CLI Alpha", after_cli.slice()[0].label.slice());
    try std.testing.expectEqual(.reserved, std.meta.activeTag(try editSavedConnection(init, dir, beta, add, &failure)));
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
    } }, &failure);
    var before = (try inspectSavedConnection(init, dir, name, gpa, &failure)).?;
    defer before.deinit(gpa);
    try std.testing.expectEqual(name, before.name);
    try std.testing.expectEqual(.key, before.credential);
    try std.testing.expectEqualStrings("/responses", before.responses_path.?.slice());
    try std.testing.expectEqual(added.committed.expected.entry, before.revision);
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
    const draft = try prepareDraftConnection(init, scratch, dir, name, .{ .edit = .{
        .expected = revision,
        .patch = .{ .base_url = "https://draft.example/v1" },
    } }, &failure);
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
                    savedEdit(self.init, self.dir, "execution.activeCapacity", "3", &failure) catch |err| break :run_cli err;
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
    const add: ConnectionChange = .{ .add = .{ .label = "Alpha", .base_url = "http://localhost/v1", .credential = .keyless } };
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
    try std.testing.expectEqual(@as(usize, 3), settings.execution.active_capacity.value);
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
    const add: @FieldType(ConnectionIntent.Named, "action") = .{ .change = .{ .add = .{ .label = "Private", .base_url = "https://example.test/v1", .credential = .{ .pasted_key = key } } } };
    try std.testing.expectError(error.InjectedCredentialWriteFailure, publishNamedConnection(init, dir, name, add, &failure, .{ .document = .write }));
    const cleanup_failure = try publishNamedConnection(init, dir, name, add, &failure, .{ .document = .write, .cleanup = error.AccessDenied });
    try std.testing.expectEqual(error.InjectedCredentialWriteFailure, cleanup_failure.failed.cause);
    try std.testing.expectEqual(error.AccessDenied, cleanup_failure.failed.cleanup.?.cause);
    const retained = cleanup_failure.failed.cleanup.?.key_file.slice();
    try std.testing.expect(try api_key.present(retained));
    const empty = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(@as(usize, 0), empty.slice().len);
    const uncertain = try publishNamedConnection(init, dir, name, add, &failure, .{ .document = .directory_sync });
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
    const removed = try publishNamedConnection(init, dir, name, .{ .change = .{ .remove = confirmed.committed.expected.entry } }, &failure, .{ .document = .directory_sync });
    try std.testing.expectEqual(.unconfirmed, std.meta.activeTag(removed));
    const settled = try confirmSavedConnection(init, dir, removed.unconfirmed.check, &failure);
    try std.testing.expectEqual(.retired, std.meta.activeTag(settled.committed.expected));
    const superseded = try confirmSavedConnection(init, dir, uncertain.unconfirmed.check, &failure);
    try std.testing.expectEqual(@as(?SavedRevision, null), superseded.conflict);
    try std.testing.expect(try api_key.read(file, &stored));
    try std.testing.expectEqual(.reserved, std.meta.activeTag(try publishNamedConnection(init, dir, name, add, &failure, .{})));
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
    const name = served_connection.Name.parse("openai").?;
    try env.put("HOME", dir);
    const gate = struct {
        fn yes() bool {
            return true;
        }
    };
    const saved_key = try saveConnection(init, dir, .{ .base = "https://example.test/v1" }, .{ .provided = "test-key" }, "test-model", gate.yes);
    try std.testing.expectEqual(.saved, std.meta.activeTag(saved_key));
    try env.put("RUI_OPENAI_KEY_FILE", saved_key.saved.key_file.slice());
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
    const removed = try editSavedConnection(init, dir, name, .{ .remove = rows.slice()[0].revision }, &failure);
    try std.testing.expectEqual(.committed, std.meta.activeTag(removed));
    const after = try inspectSavedConnections(init, dir, &failure);
    try std.testing.expectEqual(@as(usize, 0), after.slice().len);
    try std.testing.expect(after.isRetired(name));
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
    // An administrator can explicitly restore this name. CLI removal reserves it again.
    try savedEdit(init, dir, "retiredConnections", "[]", &failure);
    const connection = try openAiConnectionText(arena.allocator(), saved_key.saved.endpoint.slice(), saved_key.saved.key_file.slice());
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
    var connected: providers.Connected = .{};
    defer connected.wipe();
    try resolveConnections(init, settings, &connected, &failure, .admission);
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
        var connected: providers.Connected = .{};
        defer connected.wipe();
        try resolveConnections(init, settings, &connected, &failure, .admission);
        try std.testing.expectEqual(@as(usize, 1), connected.len);
        const entry = &connected.entries[0];
        try std.testing.expectEqualStrings(name, entry.name.slice());
        try std.testing.expectEqualStrings("https://alpha.example/v1/responses", entry.url[0..entry.url_len]);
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

pub fn restartKeeps(path: []const u8) bool {
    const capacity = hs.path("execution.activeCapacity");
    return std.mem.eql(u8, path, capacity) or
        (path.len < capacity.len and std.mem.startsWith(u8, capacity, path) and capacity[path.len] == '.');
}

test "restart keeps a saved edit only where it reaches the pinned capacity" {
    for ([_]struct { []const u8, bool }{
        .{ hs.path("execution.activeCapacity"), true },
        .{ "execution", true },
        .{ hs.path("execution.backgroundAfterMs"), false },
        .{ "execution.active", false },
        .{ "exec", false },
        .{ "providers", false },
    }) |case| try std.testing.expectEqual(case[1], restartKeeps(case[0]));
}

pub fn capacityAssignment(value: usize, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, hs.path("execution.activeCapacity") ++ "={d}", .{value});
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
pub const Spawn = struct {
    dir: []const u8,
    settings_file: ?[]const u8 = null,
    assignments: []const []const u8 = &.{},
    frozen: ?[]const u8 = null,
    recovery: ?*const RecoveryCandidate = null,
};

pub fn restartSources(allocator: std.mem.Allocator, sources: Spawn, active_capacity: usize) !Spawn {
    const assignments = try allocator.alloc([]const u8, sources.assignments.len + 1);
    @memcpy(assignments[0..sources.assignments.len], sources.assignments);
    var buffer: [128]u8 = undefined;
    assignments[assignments.len - 1] = try allocator.dupe(u8, try capacityAssignment(active_capacity, &buffer));
    return .{ .dir = sources.dir, .settings_file = sources.settings_file, .assignments = assignments };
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
        return @import("client.zig").hostStatusAt(io, paths, until);
    }
    fn nativeLaunch(_: ?*anyopaque, executable: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, argc: usize, settings_read: c_int, startup_read: *c_int, report_read: *c_int, pid: *c_int, started: *c_ulonglong) c_int {
        return rui_launch_detached_reported(executable, argv, argc, settings_read, startup_read, report_read, pid, started);
    }
    fn nativeVerify(_: ?*anyopaque, io: std.Io, paths: *const platform.Paths, pid: c_int, started: u64, executable: []const u8, until: ?i128, facts: *@import("protocol_reply.zig").HostInfoFacts) bool {
        if (pid <= 0 or started == 0) return false;
        const observed = @import("client.zig").observeHostProcessAt(io, paths, until) catch return false;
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
            result.outcome.failed.cause.refusal_code = outcome.refused.failure.code;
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

fn launchRefusal(result: *HostLaunchResult, failure: start_report.Failure, selector: []const u8) void {
    launchFailure(result, if (failure.code == .store_schema_behind) .store_format else if (failure.code == .store_fenced) .store_identity else .child_refused, if (failure.code == .store_fenced) error.StoreIdentityMismatch else error.HostStartupFailed, selector);
    result.outcome.failed.detail = .{ .refusal = failure };
    result.outcome.failed.cause.refusal_code = failure.code;
}

pub fn launchReady(result: *HostLaunchResult, ready: @import("protocol_reply.zig").HostInfoFacts, paths: *const platform.Paths, adopted: bool) void {
    result.outcome = .{ .ready = .{ .facts = ready, .selector = .{ .len = 0 }, .diagnostics_directory = .{ .len = 0 }, .adopted = adopted } };
    result.outcome.ready.selector.set(paths.selector()) catch unreachable;
    result.outcome.ready.diagnostics_directory.set(paths.diagnosticsDirectory()) catch unreachable;
}

pub const ProviderIntent = settings_handoff.ProviderIntent;
pub const SavedDocumentRevision = saved_file.SavedDocumentRevision;

pub const InvalidSavedSettings = struct {
    directory: hs.OsBytes(protocol.max_store_bytes),
    failure: start_report.Failure,
    /// Null when the private file could not be read, so no repair can compare its bytes.
    revision: ?SavedDocumentRevision,
};

pub fn invalidSavedSettings(init: std.process.Init, selected: []const u8) !?InvalidSavedSettings {
    if (platform.resolveClientSelection(selected) == .mysql) return null;
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, selected, &canonical);
    var incident: InvalidSavedSettings = .{ .directory = .{}, .failure = undefined, .revision = null };
    _ = readStartAt(init, directory, .{ .dir = directory }, settings, &incident.failure, .{ .revision = &incident.revision }) catch |err| {
        if (err != error.SettingsInvalid) return err;
        try incident.directory.set(directory);
        return incident;
    };
    return null;
}

pub const RestorePoint = struct {
    paths: platform.Paths,
    revision: settings_handoff.Digest,
};

/// Reads the bounded private checkpoint without reading the damaged document or opening a Store.
pub fn recoveryRestorePoint(init: std.process.Init, incident: *const InvalidSavedSettings) !?RestorePoint {
    if (incident.revision == null) return null;
    const buffer = try init.gpa.alloc(u8, checkpoint.max_bytes + 1);
    defer secret_value.wipeAndFree(init.gpa, buffer, .of(u8), @returnAddress());
    const directory = incident.directory.slice();
    const recorded = (checkpoint.read(init.io, init.gpa, directory, buffer) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    }) orelse return null;
    const paths = recoveryDocumentPaths(init, directory, recorded.snapshot.document orelse "{}", recorded.snapshot) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return .{ .paths = paths, .revision = recorded.fingerprint };
}

fn recoveryDocumentPaths(init: std.process.Init, directory: []const u8, document: []const u8, recorded: checkpoint.Snapshot) !platform.Paths {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    try hs.apply(settings, init.gpa, document, .file, checks, &failure);
    try detachedValue(settings, &failure);
    try anchorPlacement(init, settings, directory, &failure);
    var paths = try platform.placementPaths(init.io, settings);
    try paths.host_directory.set(directory);
    if (!sameCheckpointPlacement(&paths, recorded)) return error.StoreIdentityMismatch;
    // A MySQL record proves the historical identity for these exact sources.
    // Only an authenticated current endpoint can use it for an attachment.
    if (paths.kind == .mysql) try paths.store_identity.set(recorded.store);
    return paths;
}

fn sameCheckpointPlacement(paths: *const platform.Paths, record: checkpoint.Snapshot) bool {
    return paths.kind == record.kind and std.mem.eql(u8, paths.selector(), record.host_directory) and
        std.mem.eql(u8, paths.socket.slice(), record.socket) and
        (paths.kind == .mysql or paths.store_identity.eql(record.store));
}

pub const SelectedRecoveryStore = struct {
    paths: platform.Paths,
    use: enum { existing, new },
};

/// Validates the explicitly selected data directory and the exact default
/// interface independently of the damaged settings document.
pub fn selectRecoveryStore(io: std.Io, directory: []const u8, selected: []const u8, use: @FieldType(SelectedRecoveryStore, "use")) !?SelectedRecoveryStore {
    if (!std.fs.path.isAbsolute(selected)) return null;
    const paths = try platform.explicitSqlitePlacement(io, directory, selected);
    const current = std.Io.Dir.cwd().statFile(io, paths.store_identity.slice(), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    switch (use) {
        .existing => {
            if (current == null or current.?.kind != .directory) return null;
            const rui_store = @import("store.zig").check_run.sqliteFileHasStoreIdentity(io, paths.database.slice()) catch |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
            if (!rui_store) return null;
        },
        .new => if (current != null) return null,
    }
    const occupancy = recoveryOccupancy(io, &paths);
    if (occupancy == .blocked or (use == .new and occupancy != .vacant)) return null;
    return .{ .paths = paths, .use = use };
}

pub const RecoveryPlacement = union(enum) {
    checkpoint: RestorePoint,
    selected: SelectedRecoveryStore,

    pub fn paths(self: *const RecoveryPlacement) *const platform.Paths {
        return switch (self.*) {
            .checkpoint => &self.checkpoint.paths,
            .selected => &self.selected.paths,
        };
    }
};

pub const RecoveryWrite = struct {
    placement: RecoveryPlacement,
    kind: union(enum) {
        restore,
        reset: Backup,
    },
    replacement: ?SavedDocumentRevision = null,

    pub const Backup = struct {
        const prefix = "host.json.invalid-";
        const random_bytes = 16;
        name: [prefix.len + random_bytes * 2]u8,
        published: bool = false,

        pub fn choose(io: std.Io) !Backup {
            var entropy: [random_bytes]u8 = undefined;
            try std.Io.randomSecure(io, &entropy);
            return .{ .name = prefix.* ++ std.fmt.bytesToHex(entropy, .lower) };
        }
    };
};

const RecoveryWriteFaults = struct {
    backup: ?credentials.PrivateFault = null,
    document: ?credentials.PrivateFault = null,
};

/// A confirmed repair only writes Host settings. The start/attach decision is separate.
/// Retain the write after any error so a published backup or uncertain replacement can be checked.
pub fn saveRecovery(init: std.process.Init, incident: *const InvalidSavedSettings, write: *RecoveryWrite) !RecoverySave {
    return saveRecoveryUsing(init, incident, write, .{});
}

pub const RecoverySave = enum { saved, unreadable, scope_changed, document_changed, checkpoint_changed, placement_changed, backup_occupied, backup_changed };

fn saveRecoveryUsing(init: std.process.Init, incident: *const InvalidSavedSettings, write: *RecoveryWrite, faults: RecoveryWriteFaults) !RecoverySave {
    const revision = incident.revision orelse return .unreadable;
    if (revision != .present or !std.mem.eql(u8, incident.directory.slice(), write.placement.paths().selector())) return .scope_changed;
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const gpa = memory.allocator();
    const target = try savedPath(init, gpa, incident.directory.slice());
    if (!std.mem.eql(u8, std.fs.path.dirname(target).?, incident.directory.slice())) return .scope_changed;
    var ctx: RecoveryEdit = .{ .init = init, .gpa = gpa, .revision = revision, .write = write, .faults = faults };
    const buffer = try gpa.alloc(u8, hs.max_document_bytes + 1);
    switch (try credentials.editPrivateWithParent(target, buffer, &ctx, RecoveryEdit.apply, faults.document)) {
        .committed => {
            if (ctx.outcome == .saved) write.replacement = null;
            return ctx.outcome;
        },
        .unconfirmed => |cause| {
            write.replacement = ctx.replacement;
            return cause;
        },
    }
}

const RecoveryEdit = struct {
    init: std.process.Init,
    gpa: std.mem.Allocator,
    revision: SavedDocumentRevision,
    write: *RecoveryWrite,
    faults: RecoveryWriteFaults,
    replacement: ?SavedDocumentRevision = null,
    outcome: RecoverySave = .saved,

    fn refuse(ctx: *@This(), outcome: RecoverySave) ?[]const u8 {
        ctx.outcome = outcome;
        return null;
    }

    fn apply(ctx: *@This(), parent: std.Io.Dir, current: ?[]const u8) !?[]const u8 {
        const observed = SavedDocumentRevision.fromBytes(current);
        if (ctx.write.replacement) |expected| {
            if (!std.meta.eql(observed, expected)) return ctx.refuse(.document_changed);
            try credentials.syncPrivateDirectory(parent);
            return null;
        }
        if (!std.meta.eql(observed, ctx.revision)) return ctx.refuse(.document_changed);
        const expected = ctx.write.placement.paths();
        const directory = expected.selector();
        const document = switch (ctx.write.placement) {
            .checkpoint => |point| restored: {
                const record_buffer = try ctx.gpa.alloc(u8, checkpoint.max_bytes + 1);
                const record = checkpoint.readAt(ctx.init.io, parent, directory, record_buffer) catch return ctx.refuse(.checkpoint_changed);
                if (!std.mem.eql(u8, &record.fingerprint, &point.revision)) return ctx.refuse(.checkpoint_changed);
                const sparse = record.snapshot.document orelse "{}";
                const replacement = if (ctx.write.kind == .restore) sparse else try ctx.minimalDocument(sparse);
                const placement = try recoveryDocumentPaths(ctx.init, directory, replacement, record.snapshot);
                if (!sameRecoveryPlacement(&placement, expected) or !placement.store_identity.eql(expected.store_identity.slice())) return ctx.refuse(.placement_changed);
                break :restored replacement;
            },
            .selected => |selection| reset: {
                if (ctx.write.kind != .reset) return ctx.refuse(.checkpoint_changed);
                const placement = try selectRecoveryStore(ctx.init.io, directory, expected.store_identity.slice(), selection.use) orelse return ctx.refuse(.placement_changed);
                if (!sameRecoveryPlacement(&placement.paths, expected)) return ctx.refuse(.placement_changed);
                break :reset try std.json.Stringify.valueAlloc(ctx.gpa, .{ .store = .{ .sqlite = .{ .dir = expected.store_identity.slice() } } }, .{});
            },
        };
        if (ctx.write.kind == .reset) {
            const backup = try ctx.saveBackup(parent, current.?, &ctx.write.kind.reset);
            if (backup != .saved) return ctx.refuse(backup);
        }
        ctx.replacement = .fromBytes(document);
        return document;
    }

    fn minimalDocument(ctx: *const @This(), sparse: []const u8) ![]const u8 {
        var failure: start_report.Failure = undefined;
        var proved = try parse(ctx.gpa, sparse, &failure);
        if (proved != .object) return error.SettingsInvalid;
        try replaceConnectionList(ctx.gpa, &proved, null);
        var result: std.json.Value = .{ .object = .{} };
        for ([_][]const u8{ "store", "retiredConnections" }) |field| {
            if (proved.object.get(field)) |value| try result.object.put(ctx.gpa, field, value);
        }
        if (lookup(proved, "interface.dir")) |dir| {
            var interface: std.json.Value = .{ .object = .{} };
            try interface.object.put(ctx.gpa, "dir", dir);
            try result.object.put(ctx.gpa, "interface", interface);
        }
        const bytes = try encoded(ctx.gpa, result);
        if (bytes.len > hs.max_document_bytes) return error.SettingsInvalid;
        return bytes;
    }

    fn saveBackup(ctx: *const @This(), parent: std.Io.Dir, current: []const u8, backup: *RecoveryWrite.Backup) !RecoverySave {
        const verify = try ctx.gpa.alloc(u8, hs.max_document_bytes + 1);
        if (!backup.published) {
            const created = credentials.createPrivateSiblingObserved(parent, &backup.name, current, verify, &backup.published, ctx.faults.backup) catch |err| recover: {
                if (!backup.published) return err;
                break :recover true;
            };
            if (!created) return .backup_occupied;
        }
        const bytes = try @import("private_file.zig").readAt(ctx.init.io, parent, &backup.name, verify);
        if (!std.mem.eql(u8, bytes, current)) return .backup_changed;
        try credentials.syncPrivateDirectory(parent);
        return .saved;
    }
};

pub const RecoveryCandidate = struct {
    frame: settings_handoff.Owned,
    paths: platform.Paths,
    previously_applied: bool,
    pending: ?checkpoint.Pending,
    target: ?RecoveryTarget = null,

    pub fn deinit(self: *RecoveryCandidate, gpa: std.mem.Allocator) void {
        self.frame.deinit(gpa);
        if (self.pending) |*pending| pending.deinit(gpa);
        self.* = undefined;
    }
};

pub const RetrySettings = union(enum) {
    invalid: InvalidSavedSettings,
    checked: RecoveryCandidate,
};

/// Rechecks the original incident scope without consulting defaults or opening a Store.
pub fn checkRecoveryRetry(init: std.process.Init, incident: *const InvalidSavedSettings) !RetrySettings {
    const settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, incident.directory.slice(), &canonical);
    if (!std.mem.eql(u8, directory, incident.directory.slice())) return error.StoreIdentityMismatch;
    const buffer = try init.gpa.alloc(u8, checkpoint.max_bytes + 1);
    defer secret_value.wipeAndFree(init.gpa, buffer, .of(u8), @returnAddress());
    var applied: ?checkpoint.Read = null;
    // An unreadable recovery record cannot establish placement or be
    // compared before publication. The candidate can still be shown for an
    // explicit placement choice.
    var pending = checkpoint.Pending.observe(init.io, init.gpa, directory, buffer, &applied) catch |err| unavailable: {
        if (err == error.OutOfMemory) return err;
        break :unavailable null;
    };
    defer if (pending) |*capture| capture.deinit(init.gpa);
    const source = if (pending) |*capture| &capture.document else null;
    var current: InvalidSavedSettings = .{ .directory = incident.directory, .failure = undefined, .revision = null };
    const intent = readStartAt(init, directory, .{ .dir = directory }, settings, &current.failure, .{ .source = source, .revision = &current.revision }) catch |err| {
        if (err != error.SettingsInvalid) return err;
        return .{ .invalid = current };
    };
    var paths = try platform.placementPaths(init.io, settings);
    try paths.host_directory.set(directory);
    var frame = try settings_handoff.freeze(init.gpa, directory, settings, intent, &current.failure);
    errdefer frame.deinit(init.gpa);
    const matched = if (applied) |record|
        sameCheckpointPlacement(&paths, record.snapshot) and
            (paths.kind == .sqlite or try sameMysqlRecoverySource(init.gpa, pending.?.document, record.snapshot.document))
    else
        false;
    if (matched and paths.kind == .mysql) try paths.store_identity.set(applied.?.snapshot.store);
    const candidate: RecoveryCandidate = .{ .frame = frame, .paths = paths, .previously_applied = matched, .pending = pending };
    pending = null;
    return .{ .checked = candidate };
}

fn sameMysqlRecoverySource(gpa: std.mem.Allocator, document: ?[]const u8, checkpoint_document: ?[]const u8) !bool {
    const current = document orelse return false;
    const historical = checkpoint_document orelse return false;
    var wipe: secret_value.WipingAllocator = .{ .backing = gpa };
    var arena: std.heap.ArenaAllocator = .init(wipe.allocator());
    defer arena.deinit();
    const memory = arena.allocator();
    var failure: start_report.Failure = undefined;
    const initial_url = lookup(try parse(memory, current, &failure), "store.mysql.url") orelse return false;
    const historical_settings = parse(memory, historical, &failure) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    const historical_url = lookup(historical_settings, "store.mysql.url") orelse return false;
    return std.mem.eql(u8, try encoded(memory, initial_url), try encoded(memory, historical_url));
}

/// Uses the confirmed frame and exact placement without requesting a handover.
pub fn startRecovery(init: std.process.Init, candidate: *const RecoveryCandidate, result: *HostLaunchResult) void {
    spawn(init, .{
        .dir = candidate.paths.selector(),
        .recovery = candidate,
    }, .{}, null, result);
}

fn sameRecoveryPlacement(paths: *const platform.Paths, expected: *const platform.Paths) bool {
    return paths.kind == expected.kind and
        std.mem.eql(u8, paths.host_directory.slice(), expected.host_directory.slice()) and
        std.mem.eql(u8, paths.socket.slice(), expected.socket.slice()) and
        (paths.kind == .mysql or paths.store_identity.eql(expected.store_identity.slice()));
}

pub const RecoveryTarget = union(enum) {
    attach: protocol.InstanceId,
    open_store,
    create_store,
};

/// Discriminates the authenticated live target from the two vacant Store choices.
pub fn recoveryTarget(io: std.Io, paths: *const platform.Paths) !?RecoveryTarget {
    return switch (recoveryOccupancy(io, paths)) {
        .ready => |ready| .{ .attach = ready.instance },
        .blocked => null,
        .vacant => vacantRecoveryTarget(io, paths),
    };
}

fn vacantRecoveryTarget(io: std.Io, paths: *const platform.Paths) !?RecoveryTarget {
    const database = std.Io.Dir.cwd().statFile(io, paths.database.slice(), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .create_store,
        else => return err,
    };
    if (database.kind != .file or !try @import("store.zig").check_run.sqliteFileHasStoreIdentity(io, paths.database.slice())) return null;
    return .open_store;
}

pub const RecoveryOccupancy = union(enum) {
    ready: @import("protocol_reply.zig").HostInfoFacts,
    vacant,
    blocked,
};

/// Checks the exact interface and Store lease. A fallback socket cannot
/// establish this recovery choice, and a held or unreadable lease blocks it.
pub fn recoveryOccupancy(io: std.Io, paths: *const platform.Paths) RecoveryOccupancy {
    const client = @import("client.zig");
    if (paths.kind == .mysql and !@import("store_id.zig").valid(paths.store_identity.slice())) return .blocked;
    if (client.observeHostProcessAt(io, paths, null)) |observed| return .{ .ready = observed.ready } else |_| {}
    if (paths.kind != .sqlite or client.hostLockStateAt(io, paths) != .free) return .blocked;
    const interface = std.fs.path.dirname(paths.socket.slice()) orelse return .blocked;
    return switch (@import("host_endpoint.zig").occupancy(io, interface)) {
        .free, .absent => .vacant,
        .held, .unusable => .blocked,
    };
}

pub fn readSources(init: std.process.Init, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure) !ProviderIntent {
    var canonical: [protocol.max_store_bytes]u8 = undefined;
    const directory = try platform.canonicalStoreDestination(init.io, request.dir, &canonical);
    return readSourcesAt(init, directory, request, settings, failure, .{});
}

fn readSourcesAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, capture: saved_file.Capture) !ProviderIntent {
    var wiping: secret_value.WipingAllocator = .{ .backing = init.gpa };
    var memory: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer memory.deinit();
    const document = try saved_file.read(init.io, init.gpa, memory.allocator(), directory, settings, checks, failure, capture);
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
        if (!std.mem.eql(u8, file, "-") and !std.fs.path.isAbsolute(file)) anchored.settings_file = try std.fs.path.join(gpa, &.{ try cwdBase(cwd, "settings", failure), file });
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
    const equals = std.mem.indexOfScalar(u8, assignment, '=') orelse return assignment;
    const path = assignment[0..equals];
    const value = assignment[equals + 1 ..];
    if (std.mem.startsWith(u8, value, "@")) {
        if (value.len == 1 or std.fs.path.isAbsolute(value[1..])) return assignment;
        return std.fmt.allocPrint(gpa, "{s}=@{s}", .{ path, try std.fs.path.join(gpa, &.{ try cwdBase(cwd, path, failure), value[1..] }) });
    }
    for (hs.leaves) |leaf| if (matches(leaf.pattern, path)) {
        if (std.mem.eql(u8, leaf.kind, "path") and value.len != 0 and !std.fs.path.isAbsolute(value))
            return std.fmt.allocPrint(gpa, "{s}={s}", .{ path, try std.fs.path.join(gpa, &.{ try cwdBase(cwd, path, failure), value }) });
        if (leaf.secret and std.mem.startsWith(u8, value, "file:") and value.len > "file:".len and !std.fs.path.isAbsolute(value["file:".len..]))
            return std.fmt.allocPrint(gpa, "{s}=file:{s}", .{ path, try std.fs.path.join(gpa, &.{ try cwdBase(cwd, path, failure), value["file:".len..] }) });
        break;
    };
    return assignment;
}

fn readDetachedAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, capture: saved_file.Capture) !ProviderIntent {
    if (request.settings_file) |file| {
        if (std.mem.eql(u8, file, "-")) return invalid(failure, "settings", "a Host started by bare rui or rui host start has no stdin; pass a document on stdin with rui host serve --settings -");
        if (!std.fs.path.isAbsolute(file)) return invalid(failure, "settings", relative);
    }
    for (request.assignments) |assignment| {
        const equals = std.mem.indexOfScalar(u8, assignment, '=') orelse return invalid(failure, "settings", "--set requires PATH=VALUE");
        const value = assignment[equals + 1 ..];
        if (std.mem.startsWith(u8, value, "@") and !std.fs.path.isAbsolute(value[1..])) return invalid(failure, "settings", "@FILE " ++ relative);
    }
    const intent = try readSourcesAt(init, directory, request, settings, failure, capture);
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
    const intent = try readStartAt(init, directory, request, settings, failure, .{ .source = source });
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
    return readStartAt(init, directory, request, settings, failure, .{});
}

fn readStartAt(init: std.process.Init, directory: []const u8, request: Spawn, settings: *hs.Settings, failure: *start_report.Failure, capture: saved_file.Capture) !ProviderIntent {
    const intent = try readDetachedAt(init, directory, request, settings, failure, capture);
    try anchorPlacement(init, settings, directory, failure);
    if (request.settings_file == null and request.assignments.len == 0) return intent;
    const saved_settings = try init.gpa.create(hs.Settings);
    defer init.gpa.destroy(saved_settings);
    saved_settings.* = .{};
    defer saved_settings.deinit();
    _ = try readSourcesAt(init, directory, .{ .dir = directory }, saved_settings, failure, .{});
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
    const supplied_frame = if (typed.recovery) |candidate| candidate.frame.bytes else typed.frozen;
    const selected = typed.dir;
    const io = init.io;
    const settings = init.gpa.create(hs.Settings) catch |err| return launchFailure(result, .setup, err, null);
    defer init.gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var reach_failure: start_report.Failure = .init(.settings_invalid, "settings: could not be read");
    if (supplied_frame) |bytes| {
        _ = decodeStart(init, bytes, selected, settings, &reach_failure) catch |err| {
            launchFailure(result, .child_refused, err, null);
            result.outcome.failed.detail = .{ .refusal = reach_failure };
            result.outcome.failed.cause.refusal_code = reach_failure.code;
            return;
        };
    }
    const selection = platform.resolveClientSelection(selected);
    var resolved: ?platform.Paths = (if (supplied_frame != null) platform.placementPaths(io, settings) else if (selection == .mysql) selection.paths(io) else existingPlacement(io, selected)) catch |err| switch (err) {
        error.FileNotFound, error.SettingsInvalid => null,
        else => return launchFailure(result, .store_access, error.StoreAccessFailed, null),
    };
    if (supplied_frame) |bytes| if (resolved) |*paths| paths.host_directory.set((settings_handoff.inspect(bytes) catch unreachable).directory) catch unreachable;
    if (typed.recovery) |recovery| {
        const expected = &recovery.paths;
        if (resolved == null or !sameRecoveryPlacement(&resolved.?, expected))
            return launchFailure(result, .store_identity, error.StoreIdentityMismatch, expected.selector());
        const target = recovery.target orelse return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, expected.selector());
        switch (recoveryOccupancy(io, expected)) {
            .ready => |ready| if (target == .attach and std.mem.eql(u8, &target.attach, &ready.instance)) {
                return launchReady(result, ready, expected, true);
            } else return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, expected.selector()),
            .vacant => if (target == .attach) return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, expected.selector()),
            .blocked => return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, expected.selector()),
        }
    } else switch (if (resolved) |*paths| ops.observe(ops.context, io, paths, null) else @as(@import("protocol_reply.zig").HostStatus, .unavailable)) {
        .ready => |ready| return launchReady(result, ready, &resolved.?, true),
        .incompatible => return launchFailure(result, .incompatible, error.IncompatibleHost, null),
        .access_failure => return launchFailure(result, .store_access, error.StoreAccessFailed, null),
        .unavailable, .owned_unavailable => {},
    }
    if (selection == .mysql) return launchFailure(result, .mysql_unavailable, error.MysqlHostUnavailable, null);
    var wiping: secret_value.WipingAllocator = .{ .backing = std.heap.c_allocator };
    var anchoring: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer anchoring.deinit();
    var cwd: Cwd = .{ .io = io };
    var frozen: ?settings_handoff.Owned = null;
    defer if (frozen) |*owned_frame| owned_frame.deinit(init.gpa);
    var pending: ?checkpoint.Pending = null;
    defer if (pending) |*candidate| candidate.deinit(init.gpa);
    const admitted: anyerror!Spawn = admit: {
        const anchored = anchorTyped(anchoring.allocator(), &cwd, typed, &reach_failure) catch |err| break :admit err;
        if (supplied_frame == null) frozen = freezeStartWithCheckpoint(init, anchored, settings, &reach_failure, &pending) catch |err| break :admit err;
        break :admit anchored;
    };
    const request = admitted catch |err| {
        var canonical: [protocol.max_store_bytes]u8 = undefined;
        launchFailure(result, .child_refused, if (err == error.SettingsInvalid) error.HostStartupFailed else err, platform.canonicalStoreDestination(io, selected, &canonical) catch null);
        result.outcome.failed.detail = .{ .refusal = reach_failure };
        result.outcome.failed.cause.refusal_code = reach_failure.code;
        return;
    };
    const captured: ?*const checkpoint.Pending = if (request.recovery) |recovery|
        if (recovery.pending) |*candidate| candidate else null
    else if (pending) |*candidate| candidate else null;
    const frame_bytes = supplied_frame orelse frozen.?.bytes;
    const admitted_directory = (settings_handoff.inspect(frame_bytes) catch unreachable).directory;
    var paths = platform.placementPaths(io, settings) catch |err| return launchFailure(result, .store_access, err, null);
    paths.host_directory.set(admitted_directory) catch unreachable;
    @import("upgrade_process.zig").waitForTestGate(init.gpa, io, init.environ_map.get("RUI_TEST_HOST_AFTER_FREEZE_GATE"), null, .fromSeconds(300)) catch |err| return launchFailure(result, .interrupted, err, null);
    if (request.recovery) |recovery| {
        if (!sameRecoveryPlacement(&paths, &recovery.paths))
            return launchFailure(result, .store_identity, error.StoreIdentityMismatch, recovery.paths.selector());
        const target = recoveryTarget(io, &paths) catch null;
        if (target == null or std.meta.activeTag(target.?) != std.meta.activeTag(recovery.target.?))
            return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, paths.selector());
    }
    var dir = std.Io.Dir.cwd().createDirPathOpen(io, admitted_directory, .{ .permissions = .fromMode(0o700) }) catch |err| return launchFailure(result, .setup, err, null);
    dir.close(io);
    const executable = @import("self_executable.zig").path(io) catch |err| return launchFailure(result, .setup, err, paths.selector());
    const gpa = std.heap.c_allocator;
    const first: usize = if (request.settings_file == null) 5 else 7;
    const provenance_argc = first + 2 * request.assignments.len;
    const argc = provenance_argc + 2;
    const argv = gpa.allocSentinel(?[*:0]const u8, argc, null) catch |err| return launchFailure(result, .setup, err, paths.selector());
    defer gpa.free(argv);
    argv[0] = executable.ptr;
    argv[1] = "host";
    argv[2] = "serve";
    argv[3] = "--store";
    const directory = gpa.dupeSentinel(u8, admitted_directory, 0) catch |err| return launchFailure(result, .setup, err, paths.selector());
    defer gpa.free(directory);
    argv[4] = directory.ptr;
    const settings_file = if (request.settings_file) |file| gpa.dupeSentinel(u8, file, 0) catch |err| return launchFailure(result, .setup, err, paths.selector()) else null;
    defer if (settings_file) |file| gpa.free(file);
    if (settings_file) |file| {
        argv[5] = "--settings";
        argv[6] = file.ptr;
    }
    var owned: usize = 0;
    defer for (0..owned) |index| {
        const value = std.mem.span(argv[first + 1 + index * 2].?);
        std.crypto.secureZero(u8, @constCast(value));
        gpa.free(value[0..value.len :0]);
    };
    for (request.assignments, 0..) |assignment, index| {
        argv[first + index * 2] = "--set";
        const value = gpa.dupeSentinel(u8, assignment, 0) catch |err| return launchFailure(result, .setup, err, paths.selector());
        argv[first + 1 + index * 2] = value.ptr;
        owned += 1;
    }
    argv[provenance_argc] = "--" ++ settings_handoff.input_option;
    argv[provenance_argc + 1] = "5";
    var input_pipe = transfer.Pipe.init() catch |err| return launchFailure(result, .setup, err, paths.selector());
    defer input_pipe.close();
    var delivery: transfer.Transfer = .{ .input = input_pipe.writer, .bytes = frame_bytes };
    input_pipe.writer = -1;
    defer delivery.deinit();
    var startup_read: c_int = -1;
    var report_read: c_int = -1;
    var launched_pid: c_int = 0;
    var launched_started: c_ulonglong = 0;
    const launched = ops.launch(ops.context, argv[0].?, argv.ptr, argc, input_pipe.reader, &startup_read, &report_read, &launched_pid, &launched_started);
    defer if (report_read >= 0) {
        _ = std.c.close(report_read);
    };
    var report_bytes: [HostLaunchResult.max_startup_bytes]u8 = undefined;
    var report_len: usize = 0;
    var refusal: ?start_report.Failure = null;
    defer if (startup_read >= 0) {
        _ = std.c.close(startup_read);
    };
    if (launched != 0) {
        launchFailure(result, .os_launch, error.HostLaunchFailed, paths.selector());
        result.outcome.failed.os_error = launched;
        return;
    }
    _ = std.c.close(input_pipe.reader);
    input_pipe.reader = -1;
    result.wait = .init(ops.now(ops.context, io));
    while (!result.wait.?.expired(ops.now(ops.context, io))) {
        const moved = delivery.step(.{ .context = ops.context, .read = ops.read }, .{
            .{ .fd = startup_read, .buffer = result.startup_bytes[result.startup_len..] },
            .{ .fd = report_read, .buffer = if (refusal == null) report_bytes[report_len..] else &.{} },
        }) catch |err| return launchFailure(result, .interrupted, err, paths.selector());
        result.startup_len += moved.counts[0];
        report_len += moved.counts[1];
        if (refusal == null and report_len <= report_bytes.len) {
            var lines = std.mem.splitScalar(u8, report_bytes[0..report_len], '\n');
            var offset: usize = 0;
            while (lines.next()) |line_bytes| {
                const end = offset + line_bytes.len + 1;
                if (end > report_len) break;
                if (start_report.parseLine(gpa, report_bytes[offset..end]) catch |err| return launchFailure(result, .setup, err, paths.selector())) |failure| {
                    refusal = failure;
                    break;
                }
                offset = end;
            }
        }
        const startup_closed = moved.closed[0];
        const now = ops.now(ops.context, io);
        result.wait.?.observe(result.startup(), now);
        const until: i128 = result.wait.?.until(now);
        if (progress) |hook| hook.report(hook.context, result.startup());
        const observed = ops.observe(ops.context, io, &paths, until);
        const contended = refusal != null and refusal.?.code == .store_locked;
        const full = result.startup_len == HostLaunchResult.max_startup_bytes or report_len == report_bytes.len;
        if ((!contended and (refusal != null or startup_closed)) or full) {
            if (observed != .ready) {
                if (refusal) |failure| return launchRefusal(result, failure, paths.selector());
                if (result.startup_len == HostLaunchResult.max_startup_bytes or report_len == report_bytes.len) return launchFailure(result, .startup_full, error.HostReadinessUnconfirmed, paths.selector());
                if (std.mem.endsWith(u8, result.startup(), "[store_identity_mismatch]\n")) return launchFailure(result, .store_identity, error.StoreIdentityMismatch, paths.selector());
                if (std.mem.endsWith(u8, result.startup(), "[store_format_unsupported]\n")) return launchFailure(result, .store_format, error.HostStartupFailed, paths.selector());
                return launchFailure(result, if (result.startup_len == 0) .child_closed else .child_refused, error.HostStartupFailed, paths.selector());
            }
        }
        switch (observed) {
            .ready => |ready| {
                const final_count = ops.read(ops.context, startup_read, result.startup_bytes[result.startup_len..]);
                if (final_count > 0) result.startup_len += @intCast(final_count);
                result.wait.?.observe(result.startup(), ops.now(ops.context, io));
                const lost = refusal != null and refusal.?.code == .store_locked;
                if (lost) result.startup_len = 0;
                var facts = ready;
                const exact = !lost and ops.verify(ops.context, io, &paths, launched_pid, launched_started, executable, until, &facts);
                if (request.recovery != null and !exact)
                    return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, paths.selector());
                const publish = if (refusal == null) captured else null;
                if (exact and (request.recovery != null or publish != null)) {
                    const proof: CheckpointProof = .{
                        .ops = ops,
                        .io = io,
                        .paths = &paths,
                        .pid = launched_pid,
                        .generation = launched_started,
                        .executable = executable,
                        .until = until,
                        .instance = facts.instance,
                        .store = facts.store.slice(),
                        .digest = settings_handoff.digest(frame_bytes),
                    };
                    if (proof.matches(facts)) {
                        if (publish) |candidate| saveCheckpoint(init, candidate, proof);
                    } else if (request.recovery != null) {
                        return launchFailure(result, .store_access, error.HostReadinessUnconfirmed, paths.selector());
                    }
                }
                return launchReady(result, facts, &paths, !exact);
            },
            .incompatible => return launchFailure(result, .incompatible, error.IncompatibleHost, paths.selector()),
            .access_failure => return launchFailure(result, .store_access, error.StoreAccessFailed, paths.selector()),
            .unavailable, .owned_unavailable => {
                if (contended and startup_closed) {
                    const remaining = @max(0, until - ops.now(ops.context, io));
                    @import("upgrade_process.zig").waitForTestGate(gpa, io, init.environ_map.get("RUI_TEST_HOST_STORE_LOCKED_GATE"), null, .fromNanoseconds(@intCast(remaining))) catch |err| return launchFailure(result, .interrupted, err, paths.selector());
                }
            },
        }
        const remaining = until - ops.now(ops.context, io);
        if (delivery.input >= 0 and moved.progressed) continue;
        if (remaining > 0) ops.pause(ops.context, io, @intCast(@min(remaining, (if (delivery.input >= 0) @as(i128, 1) else 100) * std.time.ns_per_ms))) catch |err| return launchFailure(result, .interrupted, err, paths.selector());
    }
    if (refusal) |failure| return launchRefusal(result, failure, paths.selector());
    return launchFailure(result, .readiness_timeout, error.HostReadinessUnconfirmed, paths.selector());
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

fn saveCheckpoint(init: std.process.Init, candidate: *const checkpoint.Pending, proof: CheckpointProof) void {
    publishCheckpoint(candidate, init.gpa, .{
        .host_directory = proof.paths.selector(),
        .kind = proof.paths.kind,
        .store = proof.store,
        .socket = proof.paths.socket.slice(),
        .instance = proof.instance,
        .applied = proof.digest,
        .document = candidate.document,
    }, proof, CheckpointProof.reobserve) catch |err| reportCheckpointFailure(err);
}

fn publishCheckpoint(pending: *const checkpoint.Pending, gpa: std.mem.Allocator, snapshot: checkpoint.Snapshot, proof: anytype, comptime reobserve: anytype) !void {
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
    switch (try credentials.editPrivate(pending.path, buffer, context, Edit.apply, null)) {
        .committed => {},
        .unconfirmed => |cause| return cause,
    }
}

fn reportCheckpointFailure(err: anyerror) void {
    // A checkpoint failure leaves the ready Host usable. Report the private write separately.
    stderr.diagnostic("rui: could not confirm the Host settings checkpoint ({s}).\n", .{@errorName(err)});
}

test "Host recovery and ordinary checkpoint advance only with current revision and renewed proof" {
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
    const buffer = try gpa.alloc(u8, checkpoint.max_bytes + 1);
    defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
    var applied: ?checkpoint.Read = null;
    var delayed = try checkpoint.Pending.observe(io, gpa, directory, buffer, &applied);
    defer delayed.deinit(gpa);
    try std.testing.expect(applied == null);
    var snapshot: checkpoint.Snapshot = .{
        .host_directory = directory,
        .kind = .sqlite,
        .store = "/history/first",
        .socket = "/first/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = "{}",
    };
    try publishCheckpoint(&first, gpa, snapshot, false, proof);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, first.path, .{}));
    try publishCheckpoint(&first, gpa, snapshot, true, proof);
    snapshot.instance = @splat(3);
    snapshot.store = "/history/later";
    snapshot.socket = "/later/rui.sock";
    try publishCheckpoint(&delayed, gpa, snapshot, true, proof);
    var later = try checkpoint.Pending.observe(io, gpa, directory, buffer, &applied);
    defer later.deinit(gpa);
    try std.testing.expectEqualStrings("/history/first", applied.?.snapshot.store);
    try std.testing.expectEqual(@as(protocol.InstanceId, @splat(1)), applied.?.snapshot.instance);
    try publishCheckpoint(&later, gpa, snapshot, false, proof);
    try std.testing.expectEqual(@as(protocol.InstanceId, @splat(1)), (try checkpoint.read(io, gpa, directory, buffer)).?.snapshot.instance);
    try publishCheckpoint(&later, gpa, snapshot, true, proof);
    try std.testing.expectEqualDeep(snapshot, try checkpoint.inspect((try @import("private_file.zig").read(io, later.path, buffer)).?, directory));
}

test "Host recovery observes the exact invalid saved revision without opening a Store" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try testHostDir(&tmp, &name);
    const document = try std.fs.path.join(arena.allocator(), &.{ dir, "host.json" });
    const invalid_documents = [_][]const u8{
        "{",
        "",
        "{\"interface\":{\"lifetime\":\"stdin\"}}",
        "{\"tools\":{\"bash\":{\"path\":\"bin/bash\"}}}",
    };
    try std.testing.expectEqual(null, try invalidSavedSettings(init, dir));
    var synthetic: InvalidSavedSettings = .{ .directory = .{}, .failure = undefined, .revision = .absent };
    try synthetic.directory.set(dir);
    var missing = (try checkRecoveryRetry(init, &synthetic)).checked;
    missing.deinit(gpa);
    for (invalid_documents) |bytes| {
        try credentials.publishPrivate(document, bytes);
        const broken = (try invalidSavedSettings(init, dir)).?;
        const retried = (try checkRecoveryRetry(init, &broken)).invalid;
        try std.testing.expectEqualStrings(dir, broken.directory.slice());
        try std.testing.expectEqual(start_report.StartError.settings_invalid, broken.failure.code);
        try std.testing.expectEqualDeep(broken.revision, retried.revision);
        try std.testing.expectEqual(broken.failure.code, retried.failure.code);
        try std.testing.expectEqualStrings(broken.failure.message.slice(), retried.failure.message.slice());
        try std.testing.expectEqualDeep(SavedDocumentRevision.fromBytes(bytes), broken.revision.?);
    }
    try credentials.publishPrivate(document, "{}");
    try std.testing.expectEqual(null, try invalidSavedSettings(init, dir));
    var healthy = (try checkRecoveryRetry(init, &synthetic)).checked;
    healthy.deinit(gpa);
    const database = try std.fs.path.join(arena.allocator(), &.{ dir, "rui.sqlite3" });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(init.io, database, .{}));
}

test "Host recovery saves proved placement and confirms one private backup across faults" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const memory = arena.allocator();
    const init = initForTest(&arena, &environment);
    var tmp = try @import("socket_fixture.zig").Directory.init();
    defer tmp.cleanup();
    const directory = tmp.root[0..tmp.root_len];
    const target = try std.fs.path.join(memory, &.{ directory, "host.json" });
    const interface = try std.fs.path.join(memory, &.{ directory, "door" });
    const moved = try std.fs.path.join(memory, &.{ directory, "history" });
    const sign_in = try std.fs.path.join(memory, &.{ directory, "test-sign-in.json" });
    try credentials.publishPrivate(sign_in, "sign-in sentinel");
    const proved = try std.json.Stringify.valueAlloc(memory, .{
        .store = .{ .sqlite = .{ .dir = moved } },
        .interface = .{ .dir = interface },
        .providers = std.json.Value{ .object = .{} },
        .connections = .{.{
            .name = "current-route",
            .label = "Current route",
            .base_url = "http://127.0.0.1:1/v1",
            .credential = .{ .kind = "none" },
            .headers = [0]std.json.Value{},
            .refusals = [0]std.json.Value{},
            .formats = .{.{ .family = "responses", .dialect = "openai-responses/2", .web_search = false }},
            .assign = [0]std.json.Value{},
            .models = .{ .list = "openai" },
        }},
        .retiredConnections = .{"former-route"},
    }, .{ .whitespace = .indent_2 });
    var settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    hs.apply(settings, gpa, proved, .file, checks, &failure) catch |err| {
        if (err == error.SettingsInvalid) std.debug.print("Fixture settings rejected: {s}\n", .{failure.message.slice()});
        return err;
    };
    try anchorPlacement(init, settings, directory, &failure);
    const exact = try platform.placementPaths(io, settings);
    var snapshot: checkpoint.Snapshot = .{
        .host_directory = directory,
        .kind = .sqlite,
        .store = moved,
        .socket = exact.socket.slice(),
        .instance = @splat(1),
        .applied = @splat(2),
        .document = proved,
    };
    var first = try checkpoint.Pending.begin(io, gpa, directory);
    defer first.deinit(gpa);
    try publishCheckpoint(&first, gpa, snapshot, true, struct {
        fn verify(proved_: bool) bool {
            return proved_;
        }
    }.verify);
    const broken = "{ invalid\x00settings";
    try credentials.publishPrivate(target, broken);
    const incident = (try invalidSavedSettings(init, directory)).?;
    var restore: RecoveryWrite = .{ .placement = .{ .checkpoint = (try recoveryRestorePoint(init, &incident)).? }, .kind = .restore };
    var buffer: [4096]u8 = undefined;
    try credentials.publishPrivate(target, "changed");
    try std.testing.expectEqual(.document_changed, try saveRecovery(init, &incident, &restore));
    try std.testing.expectEqualStrings("changed", (try credentials.readPrivate(target, &buffer)).?);
    try credentials.publishPrivate(target, broken);
    snapshot.instance = @splat(3);
    var superseding = try checkpoint.encode(gpa, snapshot);
    defer superseding.deinit(gpa);
    try credentials.publishPrivate(first.path, superseding.bytes);
    try std.testing.expectEqual(.checkpoint_changed, try saveRecovery(init, &incident, &restore));
    restore.placement = .{ .checkpoint = (try recoveryRestorePoint(init, &incident)).? };
    try std.testing.expectEqual(.saved, try saveRecovery(init, &incident, &restore));
    try std.testing.expectEqualStrings(proved, (try credentials.readPrivate(target, &buffer)).?);
    try credentials.publishPrivate(target, broken);
    var reset: RecoveryWrite = .{ .placement = restore.placement, .kind = .{ .reset = try RecoveryWrite.Backup.choose(io) } };
    const backup = try std.fs.path.join(memory, &.{ directory, &reset.kind.reset.name });
    try credentials.publishPrivate(backup, "existing sibling");
    try std.testing.expectEqual(.backup_occupied, try saveRecovery(init, &incident, &reset));
    try std.testing.expect(!reset.kind.reset.published);
    try std.testing.expectEqualStrings("existing sibling", (try credentials.readPrivate(backup, &buffer)).?);
    try std.testing.expectEqualStrings(broken, (try credentials.readPrivate(target, &buffer)).?);
    try std.Io.Dir.cwd().deleteFile(io, backup);
    try std.testing.expectError(error.InjectedCredentialFileSyncFailure, saveRecoveryUsing(init, &incident, &reset, .{ .backup = .file_sync }));
    try std.testing.expectEqual(null, try credentials.readPrivate(backup, &buffer));
    try std.testing.expectEqualStrings(broken, (try credentials.readPrivate(target, &buffer)).?);
    try std.testing.expectError(error.InjectedCredentialRenameFailure, saveRecoveryUsing(init, &incident, &reset, .{ .backup = .directory_sync, .document = .rename }));
    try std.testing.expect(reset.kind.reset.published);
    try std.testing.expectEqualStrings(broken, (try credentials.readPrivate(backup, &buffer)).?);
    try std.testing.expectEqualStrings(broken, (try credentials.readPrivate(target, &buffer)).?);
    try std.testing.expectError(error.InjectedCredentialDirectorySyncFailure, saveRecoveryUsing(init, &incident, &reset, .{ .document = .directory_sync }));
    try std.testing.expect(reset.replacement != null);
    try std.testing.expectEqual(.saved, try saveRecoveryUsing(init, &incident, &reset, .{ .document = .write }));
    try std.testing.expect(reset.replacement == null);
    const minimal = try parse(memory, (try credentials.readPrivate(target, &buffer)).?, &failure);
    try std.testing.expectEqual(null, lookup(minimal, "providers"));
    try std.testing.expectEqualStrings(moved, lookup(minimal, "store.sqlite.dir").?.string);
    try std.testing.expectEqualStrings(interface, lookup(minimal, "interface.dir").?.string);
    try std.testing.expectEqual(null, lookup(minimal, "connections"));
    const add: ConnectionChange = .{ .add = .{ .label = "Replacement", .base_url = "http://127.0.0.1:2/v1", .credential = .keyless } };
    for ([_][]const u8{ "former-route", "current-route" }) |name_| {
        const outcome = try editSavedConnection(init, directory, served_connection.Name.parse(name_).?, add, &failure);
        try std.testing.expectEqual(.reserved, std.meta.activeTag(outcome));
    }
    try std.testing.expectEqualStrings(broken, (try credentials.readPrivate(backup, &buffer)).?);
    try std.testing.expectEqual(@as(u16, 0o600), (try std.Io.Dir.cwd().statFile(io, backup, .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqualStrings("sign-in sentinel", (try credentials.readPrivate(sign_in, &buffer)).?);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, moved, .{}));
}

test "Host recovery requires real existing or still vacant new placement without guessing from host.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const memory = arena.allocator();
    const init = initForTest(&arena, &environment);
    var root = try @import("socket_fixture.zig").Directory.init();
    defer root.cleanup();
    const directory = root.root[0..root.root_len];
    const target = try std.fs.path.join(memory, &.{ directory, "host.json" });
    const untouched = "{ no readable placement";
    try credentials.publishPrivate(target, untouched);
    const incident = (try invalidSavedSettings(init, directory)).?;
    try std.testing.expect((try recoveryRestorePoint(init, &incident)) == null);
    const fresh = try std.fs.path.join(memory, &.{ directory, "new-store" });
    const existing = try std.fs.path.join(memory, &.{ directory, "moved-store" });
    try std.testing.expect((try selectRecoveryStore(io, directory, fresh, .existing)) == null);
    const new_placement = (try selectRecoveryStore(io, directory, fresh, .new)).?;
    try root.dir.createDir(io, "new-store", .fromMode(0o700));
    var stale: RecoveryWrite = .{ .placement = .{ .selected = new_placement }, .kind = .{ .reset = try RecoveryWrite.Backup.choose(io) } };
    try std.testing.expectEqual(.placement_changed, try saveRecovery(init, &incident, &stale));
    try std.testing.expect(!stale.kind.reset.published);
    var read_buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(untouched, (try credentials.readPrivate(target, &read_buffer)).?);
    var data = try root.dir.createDirPathOpen(io, "moved-store", .{ .permissions = .fromMode(0o700) });
    defer data.close(io);
    try data.writeFile(io, .{ .sub_path = "rui.sqlite3", .data = "not a Rui Store" });
    try std.testing.expect((try selectRecoveryStore(io, directory, existing, .existing)) == null);
    var seed = std.testing.tmpDir(.{});
    defer seed.cleanup();
    const store = @import("store.zig");
    const fixture = try store.check_run.storeFileForTesting(&seed, io, store.schema_version, false);
    defer gpa.free(fixture);
    const original = try std.Io.Dir.cwd().readFileAlloc(io, fixture, memory, .limited(16 * 1024 * 1024));
    try data.writeFile(io, .{ .sub_path = "rui.sqlite3", .data = original });
    const proved = (try selectRecoveryStore(io, directory, existing, .existing)).?;
    try std.testing.expectEqualStrings(existing, proved.paths.store_identity.slice());
    var reset: RecoveryWrite = .{ .placement = .{ .selected = proved }, .kind = .{ .reset = try RecoveryWrite.Backup.choose(io) } };
    try std.testing.expectEqual(.saved, try saveRecovery(init, &incident, &reset));
    const backed_up = try std.fs.path.join(memory, &.{ directory, &reset.kind.reset.name });
    try std.testing.expectEqualStrings(untouched, (try credentials.readPrivate(backed_up, &read_buffer)).?);
    const saved_paths = try platform.savedPlacement(io, directory);
    try std.testing.expect(sameRecoveryPlacement(&proved.paths, &saved_paths));
    try std.testing.expectEqualSlices(u8, original, try data.readFileAlloc(io, "rui.sqlite3", memory, .limited(16 * 1024 * 1024)));
    try std.testing.expectError(error.FileNotFound, data.statFile(io, "host.lock", .{}));
    try std.testing.expectError(error.FileNotFound, data.statFile(io, "rui.sqlite3-wal", .{}));
}

test "Host recovery admits the repaired placement before launching or creating a Store" {
    const gpa = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const memory = arena.allocator();
    const init = initForTest(&arena, &environment);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try testHostDir(&tmp, &name);
    const path = try std.fs.path.join(memory, &.{ directory, "host.json" });
    const moved = try std.fs.path.join(memory, &.{ directory, "moved" });
    try credentials.publishPrivate(path, "{");
    const incident = (try invalidSavedSettings(init, directory)).?;
    try std.testing.expect((try checkRecoveryRetry(init, &incident)) == .invalid);
    const document = try std.json.Stringify.valueAlloc(memory, .{ .store = .{ .sqlite = .{ .dir = moved } } }, .{});
    try credentials.publishPrivate(path, document);
    var candidate = (try checkRecoveryRetry(init, &incident)).checked;
    defer candidate.deinit(gpa);
    try std.testing.expectEqualStrings(directory, candidate.paths.selector());
    try std.testing.expectEqualStrings(moved, candidate.paths.store_identity.slice());
    try std.testing.expect(!candidate.previously_applied);
    try std.testing.expect(recoveryOccupancy(init.io, &candidate.paths) == .vacant);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(init.io, moved, .{}));
    // The shown placement and admitted frame are a pair. Substituting even an
    // existing directory must fail before the launcher is entered.
    try candidate.paths.store_identity.set(directory);
    const result = try gpa.create(HostLaunchResult);
    defer gpa.destroy(result);
    result.* = .failed(.setup, error.HostLaunchFailed);
    const NoLaunch = struct {
        fn launch(_: ?*anyopaque, _: [*:0]const u8, _: [*:null]const ?[*:0]const u8, _: usize, _: c_int, _: *c_int, _: *c_int, _: *c_int, _: *c_ulonglong) c_int {
            @panic("a recovery with changed placement launched a child");
        }
    };
    spawn(init, .{ .dir = directory, .recovery = &candidate }, .{ .launch = NoLaunch.launch }, null, result);
    try std.testing.expectEqual(error.StoreIdentityMismatch, result.outcome.failed.cause.err);

    // Losing a confirmed Host should return to recovery even if the target
    // has become vacant and could otherwise start.
    try candidate.paths.store_identity.set(moved);
    candidate.target = .{ .attach = @splat(7) };
    spawn(init, .{ .dir = directory, .recovery = &candidate }, .{ .launch = NoLaunch.launch }, null, result);
    try std.testing.expectEqual(error.HostReadinessUnconfirmed, result.outcome.failed.cause.err);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(init.io, moved, .{}));

    candidate.target = (try recoveryTarget(init.io, &candidate.paths)).?;
    try std.testing.expect(candidate.target.? == .create_store);
    const FailedLaunch = struct {
        fn launch(_: ?*anyopaque, _: [*:0]const u8, _: [*:null]const ?[*:0]const u8, _: usize, _: c_int, _: *c_int, _: *c_int, _: *c_int, _: *c_ulonglong) c_int {
            return @backingInt(std.posix.E.ACCES);
        }
    };
    spawn(init, .{ .dir = directory, .recovery = &candidate }, .{ .launch = FailedLaunch.launch }, null, result);
    try std.testing.expectEqual(error.HostLaunchFailed, result.outcome.failed.cause.err);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(init.io, candidate.pending.?.path, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(init.io, moved, .{}));

    var unexpected = try std.Io.Dir.cwd().createDirPathOpen(init.io, moved, .{ .permissions = .fromMode(0o700) });
    defer unexpected.close(init.io);
    const db = try std.Io.Dir.cwd().createFile(init.io, candidate.paths.database.slice(), .{});
    defer db.close(init.io);
    try db.writeStreamingAll(init.io, "unrelated database appeared before dispatch");
    spawn(init, .{ .dir = directory, .recovery = &candidate }, .{ .launch = NoLaunch.launch }, null, result);
    try std.testing.expectEqual(error.HostReadinessUnconfirmed, result.outcome.failed.cause.err);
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
        _ = try readDetachedAt(init, dir, .{ .dir = dir, .assignments = case.assignments }, settings, &failure, .{});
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
    try here_dir.writeFile(init.io, .{ .sub_path = "plain.json", .data = "{\"execution\":{\"activeCapacity\":3}}" });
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
                    _ = try readDetachedAt(init, dir, .{ .dir = dir }, settings, &failure, .{});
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
    try checkStart(init, .{ .dir = dir, .assignments = &.{"execution.activeCapacity=3"} }, &failure);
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
    const Gate = struct {
        fn yes() bool {
            return true;
        }
    };
    const sibling = "[{\"name\":\"alpha\",\"label\":\"Alpha\",\"base_url\":\"https://alpha.example/v1\",\"credential\":{\"kind\":\"key\",\"source\":{\"kind\":\"saved\"},\"placement\":\"bearer\"},\"headers\":[],\"refusals\":[],\"formats\":[{\"family\":\"responses\",\"dialect\":\"openai-responses/3\",\"web_search\":false}],\"assign\":[],\"models\":{\"list\":\"openai\"}}]";
    inline for (.{ false, true }) |with_sibling| {
        const dir = try std.fs.path.join(a, &.{ home, if (with_sibling) "sibling" else "empty" });
        var failure: start_report.Failure = undefined;
        if (with_sibling) try savedEdit(init, dir, "connections", sibling, &failure);
        const saved_pair = try saveConnection(init, dir, .{ .base = "https://one.example/v1" }, .{ .provided = "first-private-key" }, "vendor-chat-v1", Gate.yes);
        const assignment = try connectionAssignment(init, a, dir, &saved_pair.saved);
        try std.testing.expect(std.mem.startsWith(u8, assignment, "connections=["));
        try std.testing.expectEqual(with_sibling, std.mem.indexOf(u8, assignment, "\"alpha\"") != null);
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
    try savedEdit(init, first_dir, "execution.activeCapacity", "7", &failure);
    const Gate = struct {
        fn yes() bool {
            return true;
        }
        fn no() bool {
            return false;
        }
    };
    const first = try saveConnection(init, first_dir, .{ .base = "https://one.example/v1" }, .{ .provided = "first-private-key" }, "vendor-chat-v1", Gate.yes);
    try std.testing.expect(first == .saved);
    try std.testing.expectEqualStrings("https://one.example/v1/responses", first.saved.endpoint.slice());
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
    try std.testing.expect(try api_key.read(first.saved.key_file.slice(), &key));
    try std.testing.expectEqualStrings("first-private-key", key.slice());
    try std.testing.expectEqual(@as(u16, 0o600), (try std.Io.Dir.cwd().statFile(io, first.saved.key_file.slice(), .{})).permissions.toMode() & 0o777);
    const settings = try std.testing.allocator.create(hs.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const parsed = try parseForTest(a, &.{});
    try fillAt(init, &parsed, first_dir, settings, &failure);
    try std.testing.expect(settings.providers.entries.codex != null and settings.providers.entries.chatgpt != null);
    try std.testing.expectEqual(@as(usize, 7), settings.execution.active_capacity.value);
    try std.testing.expect(connectionOpenAi(settings).credential == .key);
    try std.testing.expectEqualStrings(first.saved.key_file.slice(), connectionOpenAi(settings).credential.key.source.file);
    try std.testing.expect((try confirmConnection(init, first_dir, &first.saved)) == .saved);
    const second = try saveConnection(init, first_dir, .{ .base = "https://two.example/api" }, .{ .provided = "second-private-key" }, "other-chat", Gate.yes);
    try std.testing.expect(second == .saved);
    try std.testing.expect(!std.mem.eql(u8, first.saved.key_file.slice(), second.saved.key_file.slice()));
    try std.testing.expectError(error.ConnectionSuperseded, confirmConnection(init, first_dir, &first.saved));
    try std.testing.expect(try api_key.read(first.saved.key_file.slice(), &key));
    try std.testing.expectEqualStrings("first-private-key", key.slice());
    const assignment = try connectionAssignment(init, a, first_dir, &first.saved);
    try std.testing.expect(std.mem.indexOf(u8, assignment, "first-private-key") == null);
    settings.deinit();
    settings.* = .{};
    const intent = try readSources(init, .{ .dir = first_dir, .assignments = &.{assignment} }, settings, &failure);
    try finishSources(init, settings, intent, &failure);
    try std.testing.expectEqualStrings(first.saved.endpoint.slice()[0 .. first.saved.endpoint.slice().len - "/responses".len], connectionOpenAi(settings).base_url);
    try std.testing.expectEqualStrings(first.saved.key_file.slice(), connectionOpenAi(settings).credential.key.source.file);
    try std.testing.expectError(error.LoginInterrupted, saveConnection(init, first_dir, .{ .base = "https://cancelled.example" }, .{ .provided = "cancelled-key" }, "valid-chat", Gate.no));
    try std.testing.expect((try confirmConnection(init, first_dir, &second.saved)) == .saved);
    for ([_][]const u8{ "", "two words", "bad\nkey" }) |invalid_key| try std.testing.expectError(error.InvalidApiKey, saveConnection(init, first_dir, .{ .base = "https://unused.example" }, .{ .provided = invalid_key }, "valid-chat", Gate.yes));
    for ([_][]const u8{ "http://host", "https://user@host", "https://host?q=1", "https://host#fragment" }) |base| try std.testing.expectError(error.InvalidBaseUrl, saveConnection(init, first_dir, .{ .base = base }, .{ .provided = "valid-key" }, "valid-chat", Gate.yes));
    try std.testing.expect((try confirmConnection(init, first_dir, &second.saved)) == .saved);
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
    const Gate = struct {
        fn yes() bool {
            return true;
        }
    };
    const first = try saveConnection(init, dir, .{ .base = "https://example.test" }, .{ .provided = "first-key" }, "custom-chat", Gate.yes);
    try std.testing.expect(first == .saved);
    const settings = try std.testing.allocator.create(hs.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    const document = try saved(init, arena.allocator(), dir, settings, &failure);
    try std.testing.expect(!document.object.contains("providers"));
    try std.testing.expectEqualStrings("openai", connectionOpenAi(settings).name.slice());
    try std.testing.expectEqualStrings(first.saved.key_file.slice(), connectionOpenAi(settings).credential.key.source.file);
    const reuse = try inspectConnection(init, dir);
    try std.testing.expect(reuse.reusable());
    const second = try saveConnection(init, dir, .{ .unchanged = first.saved.endpoint.slice() }, .{ .existing = &reuse }, "custom-chat", Gate.yes);
    try std.testing.expect(second == .saved);
    var key: api_key.Key = .{};
    defer key.wipe();
    try std.testing.expect(try api_key.read(second.saved.key_file.slice(), &key));
    try std.testing.expectEqualStrings("first-key", key.slice());
    var browser_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try provider_login.createConfigDirectory(init.io, home);
    const browser = try credential_location.default(init.environ_map, .chatgpt, &browser_path);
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
    const third = try saveConnection(init, browser_dir, .{ .base = "https://browser.example/v1" }, .{ .provided = "third-key" }, "custom-chat", Gate.yes);
    try std.testing.expect(third == .saved);
    settings.deinit();
    settings.* = .{};
    _ = try saved(init, arena.allocator(), browser_dir, settings, &failure);
    try std.testing.expectEqualStrings("openai", connectionOpenAi(settings).name.slice());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".config/rui/openai.key", .{}));
}

test "Host start guided connection distinguishes key sync settings sync and retained cleanup identity" {
    const Gate = struct {
        fn yes() bool {
            return true;
        }
    };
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
        try savedEdit(init, dir, "execution.activeCapacity", "7", &failure);
        const saved_path = try savedPath(init, arena.allocator(), dir);
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const old = try arena.allocator().dupe(u8, (try credentials.readPrivate(saved_path, &before)).?);
        const operation = saveConnectionWithFault(init, dir, .{ .base = "https://custom.example/v1" }, .{ .provided = "private-fixture-key" }, "custom-model", Gate.yes, fault);
        if (fault.key != null and fault.key != .directory_sync) {
            try std.testing.expectError(switch (fault.key.?) {
                .write => error.InjectedCredentialWriteFailure,
                .file_sync => error.InjectedCredentialFileSyncFailure,
                .rename => error.InjectedCredentialRenameFailure,
                .directory_sync => unreachable,
            }, operation);
            var intact: [hs.max_document_bytes + 1]u8 = undefined;
            try std.testing.expectEqualStrings(old, (try credentials.readPrivate(saved_path, &intact)).?);
            continue;
        }
        const result = try operation;
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        const document = (try credentials.readPrivate(saved_path, &after)).?;
        if (fault.document == .directory_sync) {
            try std.testing.expectEqual(error.InjectedCredentialDirectorySyncFailure, result.uncertain.cause);
            try std.testing.expect(try api_key.present(result.uncertain.connection.key_file.slice()));
            try std.testing.expect(std.mem.indexOf(u8, document, result.uncertain.connection.key_file.slice()) != null);
            try std.testing.expect((try confirmConnection(init, dir, &result.uncertain.connection)) == .saved);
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
        fn yes() bool {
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
        const first = try saveConnection(init, dir, .{ .base = "https://first.example/v1" }, .{ .provided = "first-key" }, "custom-model", Gate.yes);
        const admitted = try inspectConnection(init, dir);
        try std.testing.expect(admitted.reusable());
        if (change == .unauthenticated) {
            var failure: start_report.Failure = undefined;
            try savedEdit(init, dir, "connections", "[{\"name\":\"openai\",\"label\":\"OpenAI\",\"base_url\":\"https://first.example/v1\",\"credential\":{\"kind\":\"key\",\"source\":{\"kind\":\"env\",\"name\":\"GUIDED_ENV_KEY\"},\"placement\":\"bearer\"},\"headers\":[],\"refusals\":[],\"formats\":[{\"family\":\"responses\",\"dialect\":\"openai-responses/2\",\"web_search\":true}],\"assign\":[],\"models\":{\"list\":\"openai\"}}]", &failure);
        } else {
            const second = try saveConnection(init, dir, .{ .base = "https://first.example/v1" }, .{ .provided = "second-key" }, "custom-model", Gate.yes);
            try std.Io.Dir.cwd().deleteFile(init.io, second.saved.key_file.slice());
        }
        const target = try savedPath(init, arena.allocator(), dir);
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const bytes = try arena.allocator().dupe(u8, (try credentials.readPrivate(target, &before)).?);
        Gate.calls = 0;
        try std.testing.expectError(error.ConnectionSuperseded, saveConnection(init, dir, .{ .unchanged = admitted.endpoint.slice() }, .{ .existing = &admitted }, "custom-model", Gate.publish));
        try std.testing.expectEqual(@as(usize, 0), Gate.calls);
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(bytes, (try credentials.readPrivate(target, &after)).?);
        var key: api_key.Key = .{};
        defer key.wipe();
        try std.testing.expect(try api_key.read(first.saved.key_file.slice(), &key));
        try std.testing.expectEqualStrings("first-key", key.slice());
        try std.testing.expect(try api_key.read(try credential_location.default(&env, .openai, &path_buffer), &key));
        try std.testing.expectEqualStrings("global-key-kept", key.slice());
        var directory = try std.Io.Dir.cwd().openDir(init.io, dir, .{ .iterate = true });
        defer directory.close(init.io);
        var entries = directory.iterate();
        var keys: usize = 0;
        while (try entries.next(init.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".key")) {
            keys += 1;
            try std.testing.expectEqualStrings(std.fs.path.basename(first.saved.key_file.slice()), entry.name);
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
        const bytes = try arena.allocator().dupe(u8, (try credentials.readPrivate(target, &before)).?);
        if (source == .env) try env.put("GUIDED_ENDPOINT_KEY", "invalid key bytes") else try std.Io.Dir.cwd().deleteFile(init.io, key_path);
        Gate.calls = 0;
        try std.testing.expectError(error.ConnectionSuperseded, saveConnection(init, dir, .{ .unchanged = admitted.endpoint.slice() }, .{ .existing = &admitted }, "custom-model", Gate.publish));
        try std.testing.expectEqual(@as(usize, 0), Gate.calls);
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        try std.testing.expectEqualStrings(bytes, (try credentials.readPrivate(target, &after)).?);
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
    const Gate = struct {
        fn yes() bool {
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
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const init = initForTest(&arena, &env);
        try provider_login.key(init, "global-source-key");
        const dir = try std.fs.path.join(arena.allocator(), &.{ home, "host" });
        var failure: start_report.Failure = undefined;
        try savedEdit(init, dir, if (source == .automatic) "execution.activeCapacity" else "providers", if (source == .automatic) "7" else "{\"openai\":{}}", &failure);
        const admitted = try inspectConnection(init, dir);
        try std.testing.expect(admitted.reusable());
        try std.testing.expectEqualStrings(providers.endpoint(.openai), admitted.endpoint.slice());
        if (source == .explicit_file) {
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try savedEdit(init, dir, "providers.openai.key", try std.fmt.allocPrint(arena.allocator(), "file:{s}", .{try credential_location.default(&env, .openai, &path_buffer)}), &failure);
        }
        const saved_connection = try saveConnection(init, dir, .{ .unchanged = admitted.endpoint.slice() }, .{ .existing = &admitted }, "custom-model", Gate.yes);
        try std.testing.expect(saved_connection == .saved);
        try std.testing.expectEqualStrings(admitted.endpoint.slice(), saved_connection.saved.endpoint.slice());
        var key: api_key.Key = .{};
        defer key.wipe();
        try std.testing.expect(try api_key.read(saved_connection.saved.key_file.slice(), &key));
        try std.testing.expectEqualStrings("global-source-key", key.slice());
    }
}

test "Host start guided recheck separates supersession from publication durability at every fault phase" {
    const Gate = struct {
        fn yes() bool {
            return true;
        }
    };
    const State = enum { matching, missing, superseding };
    for (std.enums.values(State)) |state| for ([_]?credentials.PrivateFault{ null, .write, .file_sync, .rename, .directory_sync }) |fault| {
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
        const first = try saveConnection(init, dir, .{ .base = "https://first.example/v1" }, .{ .provided = "private-first-key" }, "custom-model", Gate.yes);
        const path = try savedPath(init, arena.allocator(), dir);
        switch (state) {
            .matching => {},
            .missing => try std.Io.Dir.cwd().deleteFile(init.io, path),
            .superseding => _ = try saveConnection(init, dir, .{ .base = "https://other.example/v2" }, .{ .provided = "private-second-key" }, "custom-model", Gate.yes),
        }
        var before: [hs.max_document_bytes + 1]u8 = undefined;
        const old = if (try credentials.readPrivate(path, &before)) |bytes| try arena.allocator().dupe(u8, bytes) else null;
        const result = confirmConnectionWithFault(init, dir, &first.saved, fault);
        if (state != .matching) {
            try std.testing.expectError(error.ConnectionSuperseded, result);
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
                try std.testing.expect(confirmed == .uncertain);
                try std.testing.expectEqual(error.InjectedCredentialDirectorySyncFailure, confirmed.uncertain.cause);
                try std.testing.expectEqualStrings(first.saved.endpoint.slice(), confirmed.uncertain.connection.endpoint.slice());
                try std.testing.expectEqualStrings(first.saved.key_file.slice(), confirmed.uncertain.connection.key_file.slice());
            } else try std.testing.expect(confirmed == .saved);
        }
        var after: [hs.max_document_bytes + 1]u8 = undefined;
        const current = try credentials.readPrivate(path, &after);
        try std.testing.expectEqual(old == null, current == null);
        if (old) |bytes| try std.testing.expectEqualStrings(bytes, current.?);
        try std.testing.expect(try api_key.present(first.saved.key_file.slice()));
        if (state == .matching) try std.testing.expect((try confirmConnection(init, dir, &first.saved)) == .saved);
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
        .{ .args = &.{ "--set", "execution.activeCapacity=3" } },
        .{ .args = &.{ "--set", "interface.lifetime=stdin" }, .detached = false },
        .{ .args = &.{ "--set", "tools.bash.path=relative/bash" }, .detached = false },
        .{ .args = &.{ "--set", "tools.bash.path=relative/bash", "--set", "tools.bash.path=/bin/bash" } },
        .{ .args = &.{ "--set", "interface.dir=/tmp/unsaved-check-interface" }, .detached = false },
        .{ .args = &.{ "--set", "execution.activeCapacity=0" } },
        .{ .args = &.{ "--set", "execution.activeCapacity=-1" }, .foreground = false, .detached = false },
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
    try host.writeFile(init.io, .{ .sub_path = "without.json", .data = "{\"execution\":{\"activeCapacity\":2}}" });
    for ([_][]const u8{"without.json"}) |name| try host.setFilePermissions(init.io, name, .fromMode(0o600), .{});
    const Served = struct { codex: bool = false, openai: bool = false, chatgpt: bool = false };
    const Case = struct { argv: []const []const u8, served: Served };
    for ([_]Case{
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir }, .served = .{ .codex = true } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir, "--settings", without }, .served = .{ .codex = true } },
        .{ .argv = &.{ "rui", "host", "serve", "--store", dir, "--set", "providers.chatgpt={}" }, .served = .{ .chatgpt = true } },
    }) |case| {
        const running = try @import("serve_grammar.zig").runningSources(arena.allocator(), case.argv);
        const request = try restartSources(arena.allocator(), .{ .dir = dir, .settings_file = running.settings_file, .assignments = running.assignments }, 7);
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
        try std.testing.expectEqual(@as(usize, 7), settings.execution.active_capacity.value);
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
            else => try credentials.publishPrivate(location, try std.fmt.allocPrint(a, "{s}\n", .{bytes})),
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
