const std = @import("std");
const protocol = @import("protocol.zig");
const ConfigureInput = @import("configure_input.zig").ConfigureInput;
const Connection = @import("connection.zig").Name;
const session_line = @import("session_line.zig");
const NameSet = @import("connection_names.zig").NameSet;
const model_capability = @import("model_capability.zig");
const Models = @import("model_picker.zig").Snapshot;
const model_catalog = @import("model_catalog.zig");

pub const Choice = @import("chat_choice.zig").Choice;

pub const Settings = struct {
    connection: Connection,
    model: []const u8,
    effort: ?session_line.ReasoningEffort,
    served: NameSet,
};

pub const Saved = struct {
    connection: []const u8,
    model: []const u8,
    effort: ?session_line.ReasoningEffort,
    workspace: []const u8,
    preferred_effort: ?session_line.ReasoningEffort,
    permission: @FieldType(ConfigureInput.Preferences, "permission_mode"),

    pub fn of(draft: *const FirstCreation) Saved {
        return .{
            .connection = draft.route.connection.slice(),
            .model = draft.route.model.slice(),
            .effort = draft.route.effort,
            .workspace = draft.workspacePath(),
            .preferred_effort = draft.preferences.reasoning_effort,
            .permission = draft.preferences.permission_mode,
        };
    }

    pub fn restore(self: Saved) error{ InvalidConnection, ValueTooLong, InvalidUtf8 }!FirstCreation {
        return .{
            .route = .{
                .connection = Connection.parse(self.connection) orelse return error.InvalidConnection,
                .model = try .from(self.model),
                .effort = self.effort,
            },
            .workspace = try .from(self.workspace),
            .preferences = .{ .reasoning_effort = self.preferred_effort, .permission_mode = self.permission },
        };
    }
};

pub const FirstCreation = struct {
    route: Choice,
    workspace: protocol.Bounded(protocol.max_workspace_bytes),
    preferences: ConfigureInput.Preferences,
    defaults_revision: ?u64 = null,

    pub fn first(connection: Connection, model: @FieldType(Choice, "model"), saved: *const @import("preference_document.zig").Values, store: ?[]const u8, workspace: []const u8) error{ ValueTooLong, InvalidUtf8 }!FirstCreation {
        const last = if (store) |identity| saved.lastChat(identity) else null;
        const remembered = if (last) |chat| (if (chat.connection.eql(connection) and chat.model.eql(model.slice())) chat else null) else null;
        return .{
            .route = .{ .connection = connection, .model = model, .effort = if (remembered) |chat| chat.effort else null },
            .workspace = try .from(workspace),
            .preferences = .{ .reasoning_effort = if (remembered == null) saved.reasoning_effort else null, .permission_mode = saved.permission_mode },
        };
    }

    pub fn under(self: FirstCreation, defaults_revision: ?u64) FirstCreation {
        var sent = self;
        sent.defaults_revision = defaults_revision;
        return sent;
    }

    pub fn target(self: *const FirstCreation) ?@import("model_picker.zig").Target {
        return .init(self.route.connection, self.route.model.slice());
    }

    pub fn workspacePath(self: *const FirstCreation) []const u8 {
        return self.workspace.slice();
    }

    pub fn ready(self: *const FirstCreation, served: ?*const NameSet) bool {
        return self.route.model.len != 0 and self.servedBy(served);
    }

    pub fn missing(self: *const FirstCreation, served: ?*const NameSet) []const u8 {
        return if (self.servedBy(served)) "Choose a model first." else "Choose an available connection.";
    }

    pub fn settings(self: *const FirstCreation, known: ?*const NameSet, served: NameSet, pending: bool, models: Models) Settings {
        const shown = self.footer(known, pending, models);
        return .{ .connection = self.route.connection, .model = shown.model, .effort = shown.effort, .served = served };
    }

    fn shownEffort(self: *const FirstCreation, served: ?*const NameSet, pending: bool, efforts: model_catalog.Efforts) ?session_line.ReasoningEffort {
        if (!pending and !self.ready(served)) return null;
        if (self.route.effort) |explicit| return explicit;
        const saved = self.preferences.reasoning_effort orelse return null;
        return if (efforts.contains(saved)) saved else null;
    }

    pub fn footer(self: *const FirstCreation, served: ?*const NameSet, pending: bool, models: Models) session_line.Line.Draft {
        const read = models.effortRead(self.route.connection, self.route.model.slice());
        const efforts: model_catalog.Efforts = switch (read) {
            .offered => |levels| levels,
            .failed => .empty,
        };
        return .{
            .connection = &self.route.connection,
            .model = self.route.model.slice(),
            .effort = self.shownEffort(served, pending, efforts),
            .show_default_effort = read == .failed or efforts.count() != 0,
            .folder = self.workspacePath(),
            .pending = pending,
            .ready = self.ready(served),
        };
    }

    pub fn chooseConnection(self: *FirstCreation, connection: Connection, served: ?*const NameSet) error{ConnectionUnavailable}!enum { kept, model_cleared } {
        if (!offered(served, connection)) return error.ConnectionUnavailable;
        if (self.route.connection.eql(connection)) return .kept;
        self.route = .{ .connection = connection, .model = .{} };
        return .model_cleared;
    }

    pub fn chooseModel(self: *FirstCreation, model: []const u8, served: ?*const NameSet) !void {
        if (!self.servedBy(served)) return error.ConnectionUnavailable;
        if (!model_catalog.Key.validModelSyntax(model)) return error.InvalidModel;
        if (self.route.model.eql(model)) return;
        try self.route.model.set(model);
        self.route.effort = null;
    }

    pub fn chooseEffort(self: *FirstCreation, effort: ?@import("model_capability.zig").ReasoningEffort, served: ?*const NameSet) error{ModelRequired}!void {
        if (!self.ready(served)) return error.ModelRequired;
        self.route.effort = effort;
        if (effort == null) self.preferences.reasoning_effort = null;
    }

    fn servedBy(self: *const FirstCreation, served: ?*const NameSet) bool {
        return offered(served, self.route.connection);
    }

    fn offered(served: ?*const NameSet, connection: Connection) bool {
        const names = served orelse return true;
        return names.contains(connection);
    }

    pub fn configuration(self: *const FirstCreation, store: []const u8) ConfigureInput {
        return .{
            .store = store,
            .session = .create,
            .workspace = .{ .present = true, .value = self.workspacePath() },
            .provider = .{ .present = true, .value = self.route.connection.slice() },
            .model = .{ .present = true, .value = self.route.model.slice() },
            .reasoning_effort = if (self.route.effort) |effort| .{ .present = true, .value = @tagName(effort) } else .{},
            .preferences = self.preferences,
        };
    }
};

test "a draft is ready once a model is chosen and its connection is served, and says what is missing" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const Case = struct { model: []const u8, served: ?[]const Connection, ready: bool, missing: []const u8 };
    const cases = [_]Case{
        .{ .model = "", .served = null, .ready = false, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = null, .ready = true, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = &.{codex}, .ready = true, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = &.{claude}, .ready = false, .missing = "Choose an available connection." },
        .{ .model = "", .served = &.{claude}, .ready = false, .missing = "Choose an available connection." },
        .{ .model = "gpt", .served = &.{}, .ready = false, .missing = "Choose an available connection." },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
        try draft.route.model.set(case.model);
        const names: ?NameSet = if (case.served) |served| .of(served) else null;
        const served: ?*const NameSet = if (names) |*set| set else null;
        try std.testing.expectEqual(case.ready, draft.ready(served));
        try std.testing.expectEqualStrings(case.missing, draft.missing(served));
        const footer = draft.footer(served, true, .{});
        try std.testing.expectEqual(case.ready, footer.ready);
        try std.testing.expect(footer.pending);
        try std.testing.expectEqualStrings(case.model, footer.model);
    }
}

test "a draft's settings and footer show one effort once creation can go ahead" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const efforts = "gpt-6.1-sol";
    try std.testing.expect(!model_catalog.find(model_capability.default_facts, efforts).?.efforts.eql(.{}));
    const Case = struct { model: []const u8, effort: ?session_line.ReasoningEffort, saved: ?session_line.ReasoningEffort, served: Connection, pending: bool, shown: ?session_line.ReasoningEffort };
    const cases = [_]Case{
        .{ .model = "", .effort = .high, .saved = null, .served = codex, .pending = false, .shown = null },
        .{ .model = "", .effort = .medium, .saved = null, .served = codex, .pending = true, .shown = .medium },
        .{ .model = efforts, .effort = .high, .saved = .low, .served = codex, .pending = false, .shown = .high },
        .{ .model = efforts, .effort = null, .saved = .low, .served = codex, .pending = false, .shown = .low },
        .{ .model = efforts, .effort = null, .saved = null, .served = codex, .pending = false, .shown = null },
        .{ .model = "gpt-4.1", .effort = null, .saved = .low, .served = codex, .pending = false, .shown = null },
        .{ .model = "gpt-5.5", .effort = null, .saved = .max, .served = codex, .pending = false, .shown = null },
        .{ .model = efforts, .effort = .high, .saved = .low, .served = claude, .pending = false, .shown = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{}, .effort = case.effort }, .workspace = .{}, .preferences = .{ .reasoning_effort = case.saved } };
        try draft.route.model.set(case.model);
        const served: NameSet = .of(&.{case.served});
        const settings = draft.settings(&served, served, case.pending, .{});
        try std.testing.expectEqual(case.shown, settings.effort);
        try std.testing.expectEqual(settings.effort, draft.footer(&served, case.pending, .{}).effort);
        try std.testing.expectEqualStrings(case.model, settings.model);
        try std.testing.expect(settings.connection.eql(codex) and settings.served.contains(case.served));
    }
}

test "a draft shows the saved effort only on the connection which offers it" {
    const work = Connection.parse("work").?;
    const home = Connection.parse("home").?;
    const served: NameSet = .of(&.{ work, home });
    const snapshot: Models = .{ .menu = &.{ .entries = &.{.{ .id = "shared", .offers = &.{
        .{ .provider = work, .efforts = .init(.{ .low = true }) },
        .{ .provider = home },
    } }} } };
    var draft: FirstCreation = .{ .route = .{ .connection = work, .model = try .from("shared") }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
    for ([_]Connection{ work, home }) |name| {
        _ = try draft.chooseConnection(name, &served);
        try draft.chooseModel("shared", &served);
        const settings = draft.settings(&served, served, false, snapshot);
        const footer = draft.footer(&served, false, snapshot);
        try std.testing.expectEqual(if (name.eql(work)) @as(?session_line.ReasoningEffort, .low) else null, settings.effort);
        try std.testing.expectEqual(settings.effort, footer.effort);
        try std.testing.expectEqual(name.eql(work), footer.show_default_effort);
    }
}

test "a draft previews a saved effort only if the selected offer permits it outside discovery" {
    const picker = @import("model_picker.zig");
    const name = Connection.parse("openai").?;
    const served: NameSet = .of(&.{name});
    var menu: picker.Menu = .{};
    try menu.sources.set(name, .live);
    var current: picker.Selection = .{};
    const snapshot: Models = .{ .menu = &menu, .selected = &current };
    var draft: FirstCreation = .{ .route = .{ .connection = name, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
    for ([_][]const u8{ "gpt-4.1", "unlisted-custom" }, [_]bool{ false, true }) |id, supported| {
        try draft.chooseModel(id, &served);
        const first = current.request(snapshot, draft.target()).?;
        try std.testing.expect(!draft.footer(&served, false, snapshot).show_default_effort);
        current = first.complete(error.ConnectionResetByPeer);
        const retry = draft.footer(&served, false, snapshot);
        try std.testing.expect(retry.show_default_effort and retry.effort == null);
        current.retry(first);
        const lookup = current.request(snapshot, draft.target()).?;
        var exact = try picker.testMenu(&.{.{ .provider = name, .list = .catalog, .catalog_provider = "openai", .exact = id }});
        defer exact.deinit(std.testing.allocator);
        current = lookup.complete(&exact);
        const footer = draft.footer(&served, false, snapshot);
        try std.testing.expectEqual(supported, footer.show_default_effort);
        try std.testing.expectEqual(if (supported) @as(?session_line.ReasoningEffort, .low) else null, footer.effort);
        try std.testing.expectEqual(footer.effort, draft.settings(&served, served, false, snapshot).effort);
    }
}

test "a draft's choices refuse an unserved connection, clear what a new pick outdates, and need a model before effort" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const only_codex: NameSet = .of(&.{codex});
    var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };

    try std.testing.expectError(error.ModelRequired, draft.chooseEffort(.high, &only_codex));
    try std.testing.expectError(error.ConnectionUnavailable, draft.chooseConnection(claude, &only_codex));
    try std.testing.expect(try draft.chooseConnection(codex, &only_codex) == .kept);
    try std.testing.expectError(error.InvalidModel, draft.chooseModel("", &only_codex));
    try draft.chooseModel("gpt", &only_codex);
    try draft.chooseEffort(.high, &only_codex);
    try draft.chooseModel("gpt", &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .high), draft.route.effort);
    try draft.chooseModel("gpt-mini", &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, null), draft.route.effort);
    try draft.chooseEffort(null, &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, null), draft.preferences.reasoning_effort);

    try std.testing.expect(try draft.chooseConnection(claude, null) == .model_cleared);
    try std.testing.expectEqualStrings("", draft.route.model.slice());
    try std.testing.expectError(error.ConnectionUnavailable, draft.chooseModel("gpt", &only_codex));
}

test "a new chat takes the effort last used on its own route in its Store, else the saved default" {
    const Values = @import("preference_document.zig").Values;
    const work = Connection.parse("work").?;
    const other = Connection.parse("other").?;
    var remembered: Values = .{ .reasoning_effort = .low, .permission_mode = .ask };
    remembered.last_chat = .{ .store = try .from("/s"), .connection = work, .model = try .from("gpt-x"), .effort = .high };
    const forgotten: Values = .{ .reasoning_effort = .low, .permission_mode = .ask };
    const unsupported: Values = .{ .reasoning_effort = .max, .permission_mode = .ask };
    const Case = struct { saved: *const Values, connection: Connection, model: []const u8, store: ?[]const u8, effort: ?model_capability.ReasoningEffort, preferred: ?model_capability.ReasoningEffort };
    for ([_]Case{
        .{ .saved = &remembered, .connection = work, .model = "gpt-x", .store = "/s", .effort = .high, .preferred = null },
        .{ .saved = &remembered, .connection = other, .model = "gpt-x", .store = "/s", .effort = null, .preferred = .low },
        .{ .saved = &remembered, .connection = work, .model = "gpt-y", .store = "/s", .effort = null, .preferred = .low },
        .{ .saved = &remembered, .connection = work, .model = "gpt-x", .store = "/elsewhere", .effort = null, .preferred = .low },
        .{ .saved = &remembered, .connection = work, .model = "gpt-x", .store = null, .effort = null, .preferred = .low },
        .{ .saved = &forgotten, .connection = work, .model = "gpt-x", .store = "/s", .effort = null, .preferred = .low },
        .{ .saved = &unsupported, .connection = work, .model = "gpt-5.5", .store = "/s", .effort = null, .preferred = .max },
    }) |case| {
        var model: @FieldType(Choice, "model") = .{};
        try model.set(case.model);
        const creation = try FirstCreation.first(case.connection, model, case.saved, case.store, "/work");
        try std.testing.expectEqual(case.effort, creation.route.effort);
        try std.testing.expectEqual(case.preferred, creation.preferences.reasoning_effort);
        try std.testing.expectEqual(case.saved.permission_mode, creation.preferences.permission_mode);
        try std.testing.expectEqualStrings("/work", creation.workspace.slice());
    }
}

test "a saved draft restores the same route, folder and preferences, and refuses a malformed connection name" {
    var draft: FirstCreation = .{
        .route = .{ .connection = Connection.parse("claude").?, .model = try .from("opus"), .effort = .high },
        .workspace = try .from("/work"),
        .preferences = .{ .reasoning_effort = .low, .permission_mode = .bypass },
    };
    const back = try Saved.of(&draft).restore();
    try std.testing.expect(back.route.connection.eql(draft.route.connection));
    try std.testing.expectEqualStrings("opus", back.route.model.slice());
    try std.testing.expectEqual(draft.route.effort, back.route.effort);
    try std.testing.expectEqualStrings("/work", back.workspace.slice());
    try std.testing.expectEqual(draft.preferences, back.preferences);
    draft.route.effort = null;
    var invalid: Saved = .of(&draft);
    invalid.connection = "Not a name";
    try std.testing.expectError(error.InvalidConnection, invalid.restore());
}
