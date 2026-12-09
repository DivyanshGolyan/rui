//! A new chat's draft before its first message: the route, folder and preferences it will be created with, whether it
//! is ready, and how the person's choices change it. Pure: the chat screen holds one and steps it.
const std = @import("std");
const protocol = @import("protocol.zig");
const ConfigureInput = @import("configure_input.zig").ConfigureInput;
const Connection = @import("connection.zig").Name;
const session_line = @import("session_line.zig");
const NameSet = @import("connection_names.zig").NameSet;
const model_capability = @import("model_capability.zig");
const model_catalog = @import("model_catalog.zig");

pub const Choice = @import("chat_choice.zig").Choice;

pub const Settings = struct {
    connection: Connection,
    model: []const u8,
    effort: ?session_line.ReasoningEffort,
    served: NameSet,
};

/// A draft as plain text and choices, which a relaunched TUI turns back into one.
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
            .workspace = draft.workspace.slice(),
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

    /// A new chat on `connection` and `model`: the effort the person last used on that same route
    /// in this Store (`store`, null when unknown), else none; their saved effort default applies
    /// only when nothing was remembered, and their saved permission mode always.
    pub fn first(connection: Connection, model: @FieldType(Choice, "model"), saved: *const @import("preference_document.zig").Values, store: ?[]const u8, workspace: []const u8) error{ ValueTooLong, InvalidUtf8 }!FirstCreation {
        const last = if (store) |identity| saved.lastChat(identity) else null;
        const remembered = if (last) |chat| (if (chat.connection.eql(connection) and chat.model.eql(model.slice())) chat else null) else null;
        return .{
            .route = .{ .connection = connection, .model = model, .effort = if (remembered) |chat| chat.effort else null },
            .workspace = try .from(workspace),
            .preferences = .{ .reasoning_effort = if (remembered == null) saved.reasoning_effort else null, .permission_mode = saved.permission_mode },
        };
    }

    /// The draft as sent under the defaults revision its chat saw.
    pub fn under(self: FirstCreation, defaults_revision: ?u64) FirstCreation {
        var sent = self;
        sent.defaults_revision = defaults_revision;
        return sent;
    }

    /// Whether the draft can be created: a model is chosen and its connection is served. `served`
    /// is null when the chat cannot tell, which counts as served.
    pub fn ready(self: *const FirstCreation, served: ?*const NameSet) bool {
        return self.route.model.len != 0 and self.servedBy(served);
    }

    /// What the person must choose before the draft can be created.
    pub fn missing(self: *const FirstCreation, served: ?*const NameSet) []const u8 {
        return if (self.servedBy(served)) "Choose a model first." else "Choose an available connection.";
    }

    /// What the chat info panel edits for the draft: its route, the effort the footer shows, and
    /// the connections it may pick from.
    pub fn settings(self: *const FirstCreation, known: ?*const NameSet, served: NameSet, pending: bool) Settings {
        return .{ .connection = self.route.connection, .model = self.route.model.slice(), .effort = self.shownEffort(known, pending), .served = served };
    }

    /// The effort shows once creation can go ahead, falling back to the one its model starts at.
    fn shownEffort(self: *const FirstCreation, served: ?*const NameSet, pending: bool) ?session_line.ReasoningEffort {
        if (!pending and !self.ready(served)) return null;
        return self.route.effort orelse model_capability.startEffort(model_catalog.shipped, self.preferences.reasoning_effort, self.route.model.slice());
    }

    /// The footer's view of the draft: `pending` while its creation is under way.
    pub fn footer(self: *const FirstCreation, served: ?*const NameSet, pending: bool) session_line.Line.Draft {
        return .{
            .connection = &self.route.connection,
            .model = self.route.model.slice(),
            .effort = self.shownEffort(served, pending),
            .folder = self.workspace.slice(),
            .pending = pending,
            .ready = self.ready(served),
        };
    }

    /// Picks the draft's connection. A new connection clears the model, and the result says so,
    /// so the person is asked for one next.
    pub fn chooseConnection(self: *FirstCreation, connection: Connection, served: ?*const NameSet) error{ConnectionUnavailable}!enum { kept, model_cleared } {
        if (!offered(served, connection)) return error.ConnectionUnavailable;
        if (self.route.connection.eql(connection)) return .kept;
        self.route = .{ .connection = connection, .model = .{} };
        return .model_cleared;
    }

    /// Picks the draft's model on its connection. A new model clears the chosen effort.
    pub fn chooseModel(self: *FirstCreation, model: []const u8, served: ?*const NameSet) !void {
        if (!self.servedBy(served)) return error.ConnectionUnavailable;
        if (!@import("model_catalog.zig").validModelSyntax(model)) return error.InvalidModel;
        if (self.route.model.eql(model)) return;
        try self.route.model.set(model);
        self.route.effort = null;
    }

    /// Picks the draft's effort once it is ready; clearing it also drops the saved default.
    pub fn chooseEffort(self: *FirstCreation, effort: ?@import("model_capability.zig").ReasoningEffort, served: ?*const NameSet) error{ModelRequired}!void {
        if (!self.ready(served)) return error.ModelRequired;
        self.route.effort = effort;
        if (effort == null) self.preferences.reasoning_effort = null;
    }

    fn servedBy(self: *const FirstCreation, served: ?*const NameSet) bool {
        return offered(served, self.route.connection);
    }

    /// The one rule for a draft's connection: served when the chat cannot tell.
    fn offered(served: ?*const NameSet, connection: Connection) bool {
        const names = served orelse return true;
        return names.contains(connection);
    }

    /// The Configure that creates this draft's chat in `store`.
    pub fn configuration(self: *const FirstCreation, store: []const u8) ConfigureInput {
        return .{
            .store = store,
            .session = .create,
            .workspace = .{ .present = true, .value = self.workspace.slice() },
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
        const footer = draft.footer(served, true);
        try std.testing.expectEqual(case.ready, footer.ready);
        try std.testing.expect(footer.pending);
        try std.testing.expectEqualStrings(case.model, footer.model);
    }
}

test "a draft's settings and footer show one effort once creation can go ahead" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const efforts = "@cf/deepseek-ai/deepseek-v4-flash-0731";
    const Case = struct { model: []const u8, effort: ?session_line.ReasoningEffort, saved: ?session_line.ReasoningEffort, served: Connection, pending: bool, shown: ?session_line.ReasoningEffort };
    const cases = [_]Case{
        .{ .model = "", .effort = .high, .saved = null, .served = codex, .pending = false, .shown = null },
        .{ .model = "", .effort = .medium, .saved = null, .served = codex, .pending = true, .shown = .medium },
        .{ .model = efforts, .effort = .high, .saved = .low, .served = codex, .pending = false, .shown = .high },
        .{ .model = efforts, .effort = null, .saved = .low, .served = codex, .pending = false, .shown = .low },
        .{ .model = efforts, .effort = null, .saved = null, .served = codex, .pending = false, .shown = null },
        .{ .model = "@cf/aisingapore/gemma-sea-lion-v4-27b-it", .effort = null, .saved = .low, .served = codex, .pending = false, .shown = null },
        // A listed model that takes efforts but not the saved one shows none: the next start will not use it.
        .{ .model = "gpt-5.5", .effort = null, .saved = .max, .served = codex, .pending = false, .shown = null },
        .{ .model = efforts, .effort = .high, .saved = .low, .served = claude, .pending = false, .shown = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{}, .effort = case.effort }, .workspace = .{}, .preferences = .{ .reasoning_effort = case.saved } };
        try draft.route.model.set(case.model);
        const served: NameSet = .of(&.{case.served});
        const settings = draft.settings(&served, served, case.pending);
        try std.testing.expectEqual(case.shown, settings.effort);
        try std.testing.expectEqual(settings.effort, draft.footer(&served, case.pending).effort);
        try std.testing.expectEqualStrings(case.model, settings.model);
        try std.testing.expect(settings.connection.eql(codex) and settings.served.contains(case.served));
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

    // The chat cannot tell what is served: every connection counts as served.
    try std.testing.expect(try draft.chooseConnection(claude, null) == .model_cleared);
    try std.testing.expectEqualStrings("", draft.route.model.slice());
    // The draft's own connection stops being served: its model can no longer be picked.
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
        // A saved effort the model does not take stays the preference; only the start leaves it out.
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
