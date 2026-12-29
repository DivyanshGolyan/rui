const std = @import("std");
const model_capability = @import("model_capability.zig");
const protocol = @import("protocol.zig");
const connection = @import("connection.zig");
const provider_selection = @import("provider_selection.zig");
pub const Readinesses = provider_selection.Readinesses;
pub const max_file_bytes = 2048;
const legacy_max_file_bytes = 1024;

pub const Values = struct {
    store: protocol.Bounded(protocol.max_store_bytes) = .{},
    provider: protocol.Bounded(16) = .{},
    model: protocol.Bounded(protocol.max_model_bytes) = .{},
    notifications: bool = true,
    reasoning_effort: ?model_capability.ReasoningEffort = null,
    permission_mode: ?@import("cli_value.zig").PermissionMode = null,
    defaults_revision: u64 = 0,
    last_chat: ?LastChat = null,

    pub fn revision(self: *const Values) u64 {
        return self.defaults_revision;
    }

    pub fn notifies(self: *const Values) bool {
        return self.notifications;
    }

    pub fn chosenStore(self: *const Values, default: anyerror![]const u8) ?[]const u8 {
        if (self.store.len != 0) return self.store.slice();
        return default catch null;
    }

    pub fn lastChat(self: *const Values, store: []const u8) ?LastChat {
        const choice = self.last_chat orelse return null;
        return if (choice.store.eql(store)) choice else null;
    }
};

pub const LastChat = struct {
    store: protocol.Bounded(protocol.max_store_bytes),
    connection: connection.Name,
    model: protocol.Bounded(protocol.max_model_bytes),
    effort: ?model_capability.ReasoningEffort,

    fn validate(self: *const LastChat) !void {
        const store = self.store.slice();
        if ((!validAbsoluteText(store) and !@import("store_id.zig").valid(store)) or !model_capability.validModelSyntax(self.model.slice())) return error.InvalidPreferences;
    }
};

pub fn validAbsoluteText(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub const Change = union(enum) { keep, set: []const u8 };

pub const EffortEdit = union(enum) {
    keep,
    set: model_capability.ReasoningEffort,
    clear,

    pub fn fromText(text: []const u8) ?EffortEdit {
        if (std.mem.eql(u8, text, "default")) return .clear;
        return .{ .set = std.meta.stringToEnum(model_capability.ReasoningEffort, text) orelse return null };
    }
};

pub const Edit = struct {
    store: Change = .keep,
    provider: Change = .keep,
    model: union(enum) { keep, set: []const u8, clear } = .keep,
    notifications: ?bool = null,
    reasoning_effort: EffortEdit = .keep,
    permission_mode: union(enum) { keep, set: PermissionMode, clear } = .keep,

    pub fn changesChatDefaults(self: Edit) bool {
        return self.store != .keep or self.provider != .keep or self.model != .keep or self.reasoning_effort != .keep;
    }

    pub fn changes(self: Edit) bool {
        return self.changesChatDefaults() or self.notifications != null or self.permission_mode != .keep;
    }
};

pub fn validate(values: *const Values) !void {
    if (values.store.len != 0 and !validAbsoluteText(values.store.slice())) return error.InvalidPreferenceStore;
    for (values.provider.slice()) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidPreferenceProvider;
    }
    if (values.model.len != 0 and !model_capability.validModelSyntax(values.model.slice())) return error.InvalidPreferenceModel;
    if (values.model.len != 0 and values.provider.len == 0) return error.PreferenceProviderRequired;
}

pub fn validateSaved(values: *const Values) !void {
    validate(values) catch |err| return switch (err) {
        error.InvalidPreferenceStore => error.SavedPreferenceStoreInvalid,
        error.InvalidPreferenceProvider => error.SavedPreferenceProviderInvalid,
        error.InvalidPreferenceModel => error.SavedPreferenceModelInvalid,
        error.PreferenceProviderRequired => error.SavedPreferenceProviderRequired,
    };
}

const effort_key = "reasoning_effort=";
const permission_key = "permission_mode=";
const PermissionMode = @import("cli_value.zig").PermissionMode;

pub fn decode(bytes: []const u8) !Values {
    const number = try version(bytes);
    if (number < 4) return error.UnsupportedPreferencesVersion;
    return decodeLayout(bytes, number, "connection=");
}

pub fn migrate(bytes: []const u8, buffer: *[max_file_bytes]u8) !?[]const u8 {
    const number = try version(bytes);
    if (number == 5) return null;
    const values = decodeLayout(bytes, number, "provider=") catch |err| renamed: {
        if (number == 4) return null;
        break :renamed decodeLayout(bytes, number, "connection=") catch return err;
    };
    return try encode(&values, buffer);
}

fn version(bytes: []const u8) !usize {
    if (bytes.len > max_file_bytes) return error.InvalidPreferences;
    const line = bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len];
    const known = [_][]const u8{ "version=1", "version=2", "version=3", "version=4", "version=5" };
    for (known, 1..) |name, number| {
        if (!std.mem.eql(u8, line, name)) continue;
        if (number < 5 and bytes.len > legacy_max_file_bytes) return error.InvalidPreferences;
        return number;
    }
    if (bytes.len > legacy_max_file_bytes) return error.InvalidPreferences;
    return error.UnsupportedPreferencesVersion;
}

fn valueLine(lines: *std.mem.SplitIterator(u8, .scalar), key: []const u8) ![]const u8 {
    const line = lines.next() orelse return error.InvalidPreferences;
    if (!std.mem.startsWith(u8, line, key)) return error.InvalidPreferences;
    return line[key.len..];
}

fn decodeLayout(bytes: []const u8, number: usize, connection_key: []const u8) !Values {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    var result: Values = .{};
    const fields = .{ .{ "store=", &result.store }, .{ connection_key, &result.provider }, .{ "model=", &result.model } };
    inline for (fields) |field| {
        const line = lines.next() orelse return error.InvalidPreferences;
        if (!std.mem.startsWith(u8, line, field[0])) return error.InvalidPreferences;
        field[1].set(line[field[0].len..]) catch return error.InvalidPreferences;
    }
    if (number >= 2) {
        const line = lines.next() orelse return error.InvalidPreferences;
        result.notifications = if (std.mem.eql(u8, line, "notifications=on")) true else if (std.mem.eql(u8, line, "notifications=off")) false else return error.InvalidPreferences;
    }
    if (number >= 3) {
        const line = lines.next() orelse return error.InvalidPreferences;
        if (!std.mem.startsWith(u8, line, effort_key)) return error.InvalidPreferences;
        const text = line[effort_key.len..];
        if (number < 4 or text.len != 0) result.reasoning_effort = std.meta.stringToEnum(model_capability.ReasoningEffort, text) orelse return error.InvalidPreferences;
    }
    if (number >= 4) {
        const line = lines.next() orelse return error.InvalidPreferences;
        if (!std.mem.startsWith(u8, line, permission_key)) return error.InvalidPreferences;
        const text = line[permission_key.len..];
        if (text.len != 0) result.permission_mode = std.meta.stringToEnum(PermissionMode, text) orelse return error.InvalidPreferences;
    }
    if (number == 5) {
        result.defaults_revision = std.fmt.parseInt(u64, try valueLine(&lines, "defaults_revision="), 10) catch return error.InvalidPreferences;
        const store = try valueLine(&lines, "last_chat_store=");
        if (store.len != 0) {
            const name = connection.Name.parse(try valueLine(&lines, "last_chat_connection=")) orelse return error.InvalidPreferences;
            const model = try valueLine(&lines, "last_chat_model=");
            const effort = try valueLine(&lines, "last_chat_effort=");
            const chat: LastChat = .{
                .store = protocol.Bounded(protocol.max_store_bytes).from(store) catch return error.InvalidPreferences,
                .connection = name,
                .model = protocol.Bounded(protocol.max_model_bytes).from(model) catch return error.InvalidPreferences,
                .effort = if (effort.len == 0) null else std.meta.stringToEnum(model_capability.ReasoningEffort, effort) orelse return error.InvalidPreferences,
            };
            try chat.validate();
            result.last_chat = chat;
        }
    }
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidPreferences, "") or lines.next() != null)
        return error.InvalidPreferences;
    return result;
}

pub const Failure = struct {
    saved: bool = false,
    reason: ?[]const u8 = null,

    pub fn setupReport(self: Failure, changed: bool, code: []const u8) SetupReport {
        return .{ .failure = self, .changed = changed, .code = code };
    }
};

pub const SetupReport = struct {
    failure: Failure,
    changed: bool,
    code: []const u8,

    pub fn format(self: SetupReport, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.failure.reason) |reason| return writer.print("rui: setup: {s}; {s}\n", .{ reason, if (self.failure.saved) "no Session changed." else "no preferences saved." });
        try writer.print("rui: setup {s}: {s}; inspect HOME/.config/rui/preferences and its private directory before retrying. No alternate Store selected.\n", .{ if (self.changed) "save failed" else "read failed", self.code });
    }
};

pub fn failure(err: anyerror) Failure {
    return switch (err) {
        error.PreferenceStoreChanged => .{ .reason = "the default Store changed during setup" },
        error.PreferenceDirectorySyncFailed => .{ .saved = true, .reason = "durability unconfirmed; inspect HOME/.config/rui/preferences before another update" },
        error.UnsupportedPreferenceProvider => .{ .reason = "the provider must be " ++ provider_names },
        error.PreferenceProviderRequired => .{ .reason = "a model needs a provider: " ++ provider_names },
        error.UnsupportedPreferenceModel, error.InvalidPreferenceModel => .{ .reason = "a model ID is 1–256 printable non-space ASCII bytes" },
        error.InvalidPreferenceStore, error.FileNotFound => .{ .reason = "the Store must be an existing private, canonicalizable absolute directory" },
        else => .{},
    };
}

const provider_names = blk: {
    var text: []const u8 = "";
    for (std.meta.fieldNames(protocol.Provider), 0..) |name, at| text = text ++ (if (at == 0) "" else " or ") ++ name;
    break :blk text;
};

pub fn otherWayIn(saved: []const u8, chosen: []const u8) bool {
    const provider = std.meta.stringToEnum(protocol.Provider, chosen) orelse return false;
    const other = provider.facts().same_account orelse return false;
    return std.mem.eql(u8, saved, @tagName(other));
}

pub fn validateEdit(edit: Edit) !void {
    if (edit.provider == .set and connection.Name.parse(edit.provider.set) == null) return error.UnsupportedPreferenceProvider;
    if (edit.model == .set and !model_capability.validModelSyntax(edit.model.set)) return error.InvalidPreferenceModel;
    if (edit.store == .set) {
        const value = edit.store.set;
        if (!std.fs.path.isAbsolute(value)) return error.InvalidPreferenceStore;
        for (value) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidPreferenceStore;
    }
}

pub fn apply(saved: Values, edit: Edit, store: ?[]const u8, providers: provider_selection.Facts) !Values {
    try validateEdit(edit);
    if (edit.provider == .set and providers.lookup(connection.Name.parse(edit.provider.set).?) == null) return error.UnsupportedPreferenceProvider;
    var values = saved;
    if (edit.store == .set) {
        values.store.set(store.?) catch return error.InvalidPreferenceStore;
    }
    if (edit.provider == .set) {
        if (!saved.provider.eql(edit.provider.set) and !otherWayIn(saved.provider.slice(), edit.provider.set)) values.model = .{};
        values.provider.set(edit.provider.set) catch unreachable;
    }
    if (edit.notifications) |on| values.notifications = on;
    switch (edit.reasoning_effort) {
        .keep => {},
        .set => |effort| values.reasoning_effort = effort,
        .clear => values.reasoning_effort = null,
    }
    switch (edit.permission_mode) {
        .keep => {},
        .set => |mode| values.permission_mode = mode,
        .clear => values.permission_mode = null,
    }
    switch (edit.model) {
        .keep => {},
        .clear => values.model = .{},
        .set => |model| {
            const choice = provider_selection.resolve(.{
                .facts = providers,
                .saved = .{ .provider = saved.provider.slice() },
                .provider = if (edit.provider == .set) edit.provider.set else null,
                .model = model,
            }) catch |err| switch (err) {
                error.UnsupportedSelectionProvider => return error.UnsupportedPreferenceProvider,
                error.UnsupportedSelectionModel => return error.UnsupportedPreferenceModel,
            };
            if (choice == .chooser) return error.PreferenceProviderRequired;
            values.provider.set(choice.selected.provider.slice()) catch unreachable;
            values.model.set(model) catch unreachable;
        },
    }
    return values;
}

pub fn encode(values: *const Values, buffer: *[max_file_bytes]u8) ![]const u8 {
    const extended = values.defaults_revision != 0 or values.last_chat != null;
    var out: std.Io.Writer = .fixed(buffer);
    out.print("version={d}\nstore={s}\nconnection={s}\nmodel={s}\nnotifications={s}\n" ++ effort_key ++ "{s}\n" ++ permission_key ++ "{s}\n", .{
        if (extended) @as(u8, 5) else 4,
        values.store.slice(),
        values.provider.slice(),
        values.model.slice(),
        if (values.notifications) "on" else "off",
        if (values.reasoning_effort) |effort| @tagName(effort) else "",
        if (values.permission_mode) |mode| @tagName(mode) else "",
    }) catch return error.InvalidPreferences;
    if (extended) {
        const chat = if (values.last_chat) |*choice| choice else null;
        out.print("defaults_revision={d}\nlast_chat_store={s}\n", .{ values.defaults_revision, if (chat) |choice| choice.store.slice() else "" }) catch return error.InvalidPreferences;
        if (chat) |choice| {
            try choice.validate();
            out.print("last_chat_connection={s}\nlast_chat_model={s}\nlast_chat_effort={s}\n", .{
                choice.connection.slice(), choice.model.slice(), if (choice.effort) |effort| @tagName(effort) else "",
            }) catch return error.InvalidPreferences;
        }
    }
    return out.buffered();
}

test "CLI-22 a defaults file reads and writes only the current version 4 document" {
    const current = "version=4\nstore=\nconnection=codex\nmodel=gpt-6-luna\nnotifications=off\nreasoning_effort=high\npermission_mode=ask\n";
    var buffer: [max_file_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(current, try encode(&try decode(current), &buffer));
    const refusals = [_][]const u8{
        "version=4\nstore=\nprovider=codex\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=\n",  "version=4\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=\n",
        "version=4\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=plan\n", "version=4\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=\npermission\n",
        "version=4\nconnection=\nstore=\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=\n",     "version=4\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=\nextra\n",
    };
    for (refusals) |text| try std.testing.expectError(error.InvalidPreferences, decode(text));
    for ([_][]const u8{ "version=9\n", "version=1\nstore=\nprovider=codex\nmodel=\n", "version=3\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=high\n" }) |text|
        try std.testing.expectError(error.UnsupportedPreferencesVersion, decode(text));
    const oversized: [1025]u8 = @splat('x');
    try std.testing.expectError(error.InvalidPreferences, decode(&oversized));
    for ([_]bool{ false, true }) |notifications| {
        for ([_]?model_capability.ReasoningEffort{ null, .none, .low, .medium, .high, .xhigh, .max }) |effort| {
            for ([_]?PermissionMode{ null, .ask, .bypass }) |mode| {
                for ([_]bool{ false, true }) |with_store| for ([_]bool{ false, true }) |with_provider| for ([_]bool{ false, true }) |with_model| {
                    var values: Values = .{ .notifications = notifications, .reasoning_effort = effort, .permission_mode = mode };
                    if (with_store) try values.store.set("/tmp/store");
                    if (with_provider) try values.provider.set("codex");
                    if (with_model) try values.model.set("gpt-6-luna");
                    var bytes: [max_file_bytes]u8 = undefined;
                    try std.testing.expectEqualDeep(values, try decode(try encode(&values, &bytes)));
                };
            }
        }
    }
}

test "CLI-37 a document an earlier release wrote migrates to the current document of the same values" {
    const literals = [_]struct { text: []const u8, migrated: []const u8 }{
        .{ .text = "version=1\nstore=/s\nprovider=codex\nmodel=gpt-6-luna\n", .migrated = "version=4\nstore=/s\nconnection=codex\nmodel=gpt-6-luna\nnotifications=on\nreasoning_effort=\npermission_mode=\n" },
        .{ .text = "version=2\nstore=\nprovider=codex\nmodel=\nnotifications=off\n", .migrated = "version=4\nstore=\nconnection=codex\nmodel=\nnotifications=off\nreasoning_effort=\npermission_mode=\n" },
        .{ .text = "version=3\nstore=\nprovider=chatgpt\nmodel=gpt-6.2-sol\nnotifications=on\nreasoning_effort=medium\n", .migrated = "version=4\nstore=\nconnection=chatgpt\nmodel=gpt-6.2-sol\nnotifications=on\nreasoning_effort=medium\npermission_mode=\n" },
        .{ .text = "version=4\nstore=\nprovider=openai\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=bypass\n", .migrated = "version=4\nstore=\nconnection=openai\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=bypass\n" },
        .{ .text = "version=1\nstore=\nconnection=codex\nmodel=\n", .migrated = "version=4\nstore=\nconnection=codex\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=\n" },
        .{ .text = "version=3\nstore=\nconnection=chatgpt\nmodel=gpt-6.2-sol\nnotifications=on\nreasoning_effort=medium\n", .migrated = "version=4\nstore=\nconnection=chatgpt\nmodel=gpt-6.2-sol\nnotifications=on\nreasoning_effort=medium\npermission_mode=\n" },
    };
    var buffer: [max_file_bytes]u8 = undefined;
    for (literals) |case| try std.testing.expectEqualStrings(case.migrated, (try migrate(case.text, &buffer)).?);
    const unmigrated = [_][]const u8{
        "version=4\nstore=\nconnection=codex\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=\n",
        "version=4\nstore=\nconnection=\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=plan\n",
        "version=4\nstore=\nprovider=\nmodel=\nnotifications=on\nreasoning_effort=\npermission_mode=plan\n",
    };
    for (unmigrated) |text| try std.testing.expectEqual(@as(?[]const u8, null), try migrate(text, &buffer));
    const refusals = [_][]const u8{
        "version=1\nstore=\nlogin=codex\nmodel=\n",                                           "version=1\nstore=\nprovider=\n",
        "version=2\nstore=\nprovider=\nmodel=\nnotifications=maybe\n",                        "version=3\nstore=\nprovider=\nmodel=\nnotifications=on\nreasoning_effort=\n",
        "version=3\nstore=\nprovider=\nmodel=\nnotifications=on\nreasoning_effort=high\nx\n",
    };
    for (refusals) |text| try std.testing.expectError(error.InvalidPreferences, migrate(text, &buffer));
    try std.testing.expectError(error.UnsupportedPreferencesVersion, migrate("version=9\n", &buffer));
    for ([_]bool{ false, true }) |notifications| for ([_]?model_capability.ReasoningEffort{ null, .none, .high }) |effort| for ([_]?PermissionMode{ null, .ask }) |mode| for ([_]bool{ false, true }) |with_store| for ([_]bool{ false, true }) |with_provider| {
        var values: Values = .{ .notifications = notifications, .reasoning_effort = effort, .permission_mode = mode };
        if (with_store) try values.store.set("/tmp/store");
        if (with_provider) {
            try values.provider.set("codex");
            try values.model.set("gpt-6-luna");
        }
        for (1..5) |number| for ([_][]const u8{ "provider", "connection" }) |key| {
            if (number == 1 and !notifications) continue;
            if (number < 3 and effort != null) continue;
            if (number == 3 and effort == null) continue;
            if (number < 4 and mode != null) continue;
            if (number == 4 and std.mem.eql(u8, key, "connection")) continue;
            var legacy: [max_file_bytes]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&legacy);
            try writer.print("version={d}\nstore={s}\n{s}={s}\nmodel={s}\n", .{ number, values.store.slice(), key, values.provider.slice(), values.model.slice() });
            if (number >= 2) try writer.print("notifications={s}\n", .{if (notifications) "on" else "off"});
            if (number >= 3) try writer.print("reasoning_effort={s}\n", .{if (effort) |value| @tagName(value) else ""});
            if (number >= 4) try writer.print("permission_mode={s}\n", .{if (mode) |value| @tagName(value) else ""});
            try std.testing.expectEqualDeep(values, try decode((try migrate(writer.buffered(), &buffer)).?));
        };
    };
}

test "CLI-23 an edit changes only what it names" {
    const ready: provider_selection.Facts = .init(.initFill(.configured), null);
    var saved: Values = .{};
    try saved.provider.set("codex");
    try saved.model.set("gpt-6-luna");
    const cases = .{
        .{ Edit{}, "codex", "gpt-6-luna", true },
        .{ Edit{ .model = .clear }, "codex", "", true },
        .{ Edit{ .model = .{ .set = "new-model" } }, "codex", "new-model", true },
        .{ Edit{ .provider = .{ .set = "openai" } }, "openai", "", true },
        .{ Edit{ .notifications = false }, "codex", "gpt-6-luna", false },
    };
    inline for (cases) |case| {
        const actual = try apply(saved, case[0], null, ready);
        try std.testing.expectEqualStrings(case[1], actual.provider.slice());
        try std.testing.expectEqualStrings(case[2], actual.model.slice());
        try std.testing.expectEqual(case[3], actual.notifications);
    }
    const stores = [_]Change{ .keep, .{ .set = "/new" } };
    const providers = [_]Change{ .keep, .{ .set = "codex" }, .{ .set = "openai" }, .{ .set = "chatgpt" } };
    const models: [3]@FieldType(Edit, "model") = .{ .keep, .clear, .{ .set = "new-model" } };
    const notifications = [_]?bool{ null, false, true };
    const efforts: [3]@FieldType(Edit, "reasoning_effort") = .{ .keep, .clear, .{ .set = .high } };
    const permissions: [3]@FieldType(Edit, "permission_mode") = .{ .keep, .clear, .{ .set = .bypass } };
    for ([_][]const u8{ "", "codex", "retired" }) |original_provider| {
        var before: Values = .{};
        if (original_provider.len != 0) {
            before.notifications = false;
            before.reasoning_effort = .low;
            before.permission_mode = .ask;
            try before.store.set("/old");
            try before.provider.set(original_provider);
            try before.model.set("old-model");
        }
        for ([_]provider_selection.Readiness{ .configured, .renewal_due, .missing, .refresh_required, .credential_error }) |state| {
            const states: provider_selection.Facts = .init(.initFill(state), null);
            for (stores) |store| for (providers) |provider| for (models) |model| for (notifications) |notification| for (efforts) |effort| for (permissions) |permission| {
                const edit: Edit = .{ .store = store, .provider = provider, .model = model, .notifications = notification, .reasoning_effort = effort, .permission_mode = permission };
                const chosen = if (provider == .set) provider.set else original_provider;
                if (model == .set and chosen.len == 0) {
                    try std.testing.expectError(error.PreferenceProviderRequired, apply(before, edit, if (store == .set) "/new" else null, states));
                    continue;
                }
                if (model == .set and std.mem.eql(u8, chosen, "retired")) {
                    try std.testing.expectError(error.UnsupportedPreferenceProvider, apply(before, edit, if (store == .set) "/new" else null, states));
                    continue;
                }
                const result = try apply(before, edit, if (store == .set) "/new" else null, states);
                try std.testing.expectEqualStrings(if (store == .set) "/new" else before.store.slice(), result.store.slice());
                try std.testing.expectEqualStrings(chosen, result.provider.slice());
                const kept_model = if (provider == .keep or std.mem.eql(u8, original_provider, chosen) or (std.mem.eql(u8, original_provider, "codex") and std.mem.eql(u8, chosen, "chatgpt"))) before.model.slice() else "";
                try std.testing.expectEqualStrings(switch (model) {
                    .keep => kept_model,
                    .clear => "",
                    .set => "new-model",
                }, result.model.slice());
                try std.testing.expectEqual(notification orelse before.notifications, result.notifications);
                try std.testing.expectEqual(switch (effort) {
                    .keep => before.reasoning_effort,
                    .clear => null,
                    .set => .high,
                }, result.reasoning_effort);
                try std.testing.expectEqual(switch (permission) {
                    .keep => before.permission_mode,
                    .clear => null,
                    .set => .bypass,
                }, result.permission_mode);
            };
        }
    }
    try std.testing.expectError(error.InvalidPreferenceModel, apply(saved, .{ .model = .{ .set = "two words" } }, null, ready));
    try std.testing.expectError(error.UnsupportedPreferenceProvider, apply(saved, .{ .provider = .{ .set = "retired" } }, null, ready));
}

test "an edit changes preferences when it names any of them" {
    const Row = struct { edit: Edit, want: bool };
    for ([_]Row{
        .{ .edit = .{}, .want = false },
        .{ .edit = .{ .store = .{ .set = "/s" } }, .want = true },
        .{ .edit = .{ .provider = .{ .set = "work" } }, .want = true },
        .{ .edit = .{ .model = .{ .set = "gpt-5" } }, .want = true },
        .{ .edit = .{ .model = .clear }, .want = true },
        .{ .edit = .{ .notifications = false }, .want = true },
        .{ .edit = .{ .reasoning_effort = .clear }, .want = true },
        .{ .edit = .{ .permission_mode = .{ .set = .ask } }, .want = true },
    }) |row| try std.testing.expectEqual(row.want, row.edit.changes());
}

test "saved preferences choose their Store, else the default when HOME names one" {
    var saved: Values = .{};
    try saved.store.set("/saved/store");
    const empty: Values = .{};
    const Row = struct { values: *const Values, default: anyerror![]const u8, want: ?[]const u8 };
    for ([_]Row{
        .{ .values = &saved, .default = "/home/a/.local/share/rui/store", .want = "/saved/store" },
        .{ .values = &saved, .default = error.InvalidHome, .want = "/saved/store" },
        .{ .values = &empty, .default = "/home/a/.local/share/rui/store", .want = "/home/a/.local/share/rui/store" },
        .{ .values = &empty, .default = error.InvalidHome, .want = null },
        .{ .values = &empty, .default = error.PreferencePathTooLong, .want = null },
    }) |row| {
        const got = row.values.chosenStore(row.default);
        if (row.want) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}

test "an edit is refused before any write when it names a malformed connection, model or Store" {
    const cases = .{
        .{ Edit{ .provider = .{ .set = "bad!connection" } }, error.UnsupportedPreferenceProvider },
        .{ Edit{ .model = .{ .set = "two words" } }, error.InvalidPreferenceModel },
        .{ Edit{ .store = .{ .set = "relative-store" } }, error.InvalidPreferenceStore },
        .{ Edit{ .store = .{ .set = "/store\x1bname" } }, error.InvalidPreferenceStore },
    };
    inline for (cases) |case| try std.testing.expectError(case[1], validateEdit(case[0]));
    try validateEdit(.{ .provider = .{ .set = "codex" }, .model = .{ .set = "gpt-6-luna" }, .store = .{ .set = "/store" } });
}

test "a setup failure names its reason, or says whether the save or the read failed" {
    const cases = [_]struct { err: anyerror, changed: bool, code: []const u8 = "preferences_unavailable", line: []const u8 }{
        .{ .err = error.PreferenceStoreChanged, .changed = true, .code = "preference_store_changed", .line = "rui: setup: the default Store changed during setup; no preferences saved.\n" },
        .{ .err = error.PreferenceDirectorySyncFailed, .changed = true, .line = "rui: setup: durability unconfirmed; inspect HOME/.config/rui/preferences before another update; no Session changed.\n" },
        .{ .err = error.InvalidPreferenceModel, .changed = true, .line = "rui: setup: a model ID is 1–256 printable non-space ASCII bytes; no preferences saved.\n" },
        .{ .err = error.UnsupportedPreferenceModel, .changed = false, .line = "rui: setup: a model ID is 1–256 printable non-space ASCII bytes; no preferences saved.\n" },
        .{ .err = error.PreferenceProviderRequired, .changed = true, .line = "rui: setup: a model needs a provider: " ++ provider_names ++ "; no preferences saved.\n" },
        .{ .err = error.UnsupportedPreferenceProvider, .changed = true, .line = "rui: setup: the provider must be " ++ provider_names ++ "; no preferences saved.\n" },
        .{ .err = error.InvalidPreferenceStore, .changed = true, .line = "rui: setup: the Store must be an existing private, canonicalizable absolute directory; no preferences saved.\n" },
        .{ .err = error.FileNotFound, .changed = false, .line = "rui: setup: the Store must be an existing private, canonicalizable absolute directory; no preferences saved.\n" },
        .{ .err = error.AccessDenied, .changed = true, .line = "rui: setup save failed: preferences_unavailable; inspect HOME/.config/rui/preferences and its private directory before retrying. No alternate Store selected.\n" },
        .{ .err = error.InvalidPreferences, .changed = false, .code = "preferences_invalid", .line = "rui: setup read failed: preferences_invalid; inspect HOME/.config/rui/preferences and its private directory before retrying. No alternate Store selected.\n" },
    };
    for (cases) |case| {
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.print("{f}", .{failure(case.err).setupReport(case.changed, case.code)});
        try std.testing.expectEqualStrings(case.line, writer.buffered());
    }
}
