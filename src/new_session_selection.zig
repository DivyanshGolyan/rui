const std = @import("std");
const provider_route = @import("provider_route.zig");
const preferences = @import("preference_values.zig");
const product_defaults = @import("product_defaults.zig");
const protocol = @import("protocol.zig");
const provider_selection = @import("provider_selection.zig");
const connection = @import("connection.zig");

pub const Intent = struct {
    store: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,

    pub fn needsPreferences(self: Intent) bool {
        return self.store == null or self.provider == null or self.model == null;
    }

    pub fn namesBinding(self: Intent) bool {
        return self.provider != null or self.model != null;
    }
};

test "CM-63 explicit launch intent: a named provider or model names the binding, and a store alone does not" {
    const cases = [_]struct { intent: Intent, names: bool }{
        .{ .intent = .{}, .names = false },
        .{ .intent = .{ .provider = "codex" }, .names = true },
        .{ .intent = .{ .model = "gpt-6-luna" }, .names = true },
        .{ .intent = .{ .provider = "codex", .model = "gpt-6-luna" }, .names = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.names, case.intent.namesBinding());
    try std.testing.expect(!(Intent{ .store = "/store" }).namesBinding());
}

pub const Snapshot = struct {
    intent: Intent,
    defaults: preferences.Values,

    pub fn destination(self: *const Snapshot, home: []const u8, fallback: []u8) !struct { path: []const u8, saved: bool } {
        if (self.intent.store) |path| return .{ .path = path, .saved = false };
        if (self.defaults.store.len != 0) return .{ .path = self.defaults.store.slice(), .saved = true };
        return .{ .path = try preferences.defaultStore(home, fallback), .saved = false };
    }

    fn rememberedBinding(self: *const Snapshot, store: []const u8) ?Binding {
        const choice = self.defaults.lastChat(store) orelse return null;
        if (self.intent.provider) |name| if (!choice.connection.eql(@import("connection.zig").Name.parse(name) orelse return null)) return null;
        return .{
            .provider = protocol.Bounded(16).from(choice.connection.slice()) catch unreachable,
            .model = if (self.intent.model) |model| protocol.Bounded(protocol.max_model_bytes).from(model) catch return null else choice.model,
        };
    }

    pub fn beforeHost(self: *const Snapshot, placement: ?Placement, readiness: *const provider_selection.Readinesses) !BeforeHost {
        if (placement) |store| {
            if (store.kind == .mysql and store.identity.len == 0 and self.mayChooseMysqlChat(readiness)) return .discover;
        }
        const choice = try self.choose(if (placement) |store| store.identity else null, .resolved, readiness, null);
        return if (choice.binding()) |binding| .{ .selected = binding } else .sign_in;
    }

    fn mayChooseMysqlChat(self: *const Snapshot, readiness: *const provider_selection.Readinesses) bool {
        const chat = self.defaults.last_chat orelse return false;
        return self.intent.provider == null and @import("store_id.zig").valid(chat.store.slice()) and readiness.get(chat.connection).usable();
    }

    pub fn choose(self: *const Snapshot, store_identity: ?[]const u8, fallback: Fallback, readiness: *const provider_selection.Readinesses, served: ?*const protocol.Connections) !Choice {
        if (store_identity) |store| if (self.rememberedBinding(store)) |remembered| return .{ .remembered = remembered };
        const selection = try provider_selection.resolve(.{
            .provider = self.intent.provider,
            .model = self.intent.model,
            .local = readiness,
            .served = served,
            .unprompted = fallback == .unprompted,
            .saved = .{
                .provider = self.defaults.provider.slice(),
                .model = self.defaults.model.slice(),
                .reasoning_effort = self.defaults.reasoning_effort,
            },
        });
        if (selection == .chooser or (fallback == .resolved and !selection.selected.readiness.usable())) return .{ .resolved = null };
        return .{ .resolved = try Binding.from(selection.selected) };
    }

    pub fn serves(self: *const Snapshot, choice: Choice, served: *const protocol.Connections) bool {
        return switch (choice) {
            .remembered => |binding| self.intent.provider == null or served.route(binding.provider.slice()) != .unserved,
            .resolved => |resolved| if (resolved) |binding| served.route(binding.provider.slice()) != .unserved else false,
        };
    }

    pub fn headless(self: *const Snapshot, readiness: *const provider_selection.Readinesses, served: ?*const protocol.Connections) !Binding {
        const choice = try self.choose(null, .unprompted, readiness, served);
        const binding = choice.binding() orelse return error.ConnectionRequired;
        if (binding.model.len == 0) return error.ConnectionModelRequired;
        return binding;
    }
};

pub fn afterDefaultsSaved(intent: Intent, defaults: preferences.Values, fallback: ?[]const u8, served: ?*const protocol.Connections) ?Binding {
    const selection = provider_selection.resolve(.{
        .provider = intent.provider,
        .model = intent.model,
        .fallback = fallback,
        .served = served,
        .saved = .{
            .provider = defaults.provider.slice(),
            .model = defaults.model.slice(),
            .reasoning_effort = defaults.reasoning_effort,
        },
    }) catch return null;
    if (selection == .chooser) return null;
    if (served) |host| if (host.route(selection.selected.provider.slice()) == .unserved) return null;
    return Binding.from(selection.selected) catch return null;
}

pub const Binding = struct {
    provider: protocol.Bounded(16) = .{},
    model: protocol.Bounded(protocol.max_model_bytes) = .{},

    fn from(selected: @FieldType(provider_selection.Selection, "selected")) !Binding {
        return .{ .provider = try .from(selected.provider.slice()), .model = try .from(selected.model orelse "") };
    }
};

pub const Placement = struct {
    kind: @import("store_target.zig").Kind,
    identity: []const u8,
};

pub const BeforeHost = union(enum) { sign_in, discover, selected: Binding };

pub const Fallback = enum { resolved, unprompted };

pub const Choice = union(enum) {
    remembered: Binding,
    resolved: ?Binding,

    pub fn binding(self: Choice) ?Binding {
        return switch (self) {
            .remembered => |remembered| remembered,
            .resolved => |resolved| resolved,
        };
    }
};

test "a new Session takes the chat remembered for its Store unless another connection is named, else the binding its fallback resolves" {
    var readiness: provider_selection.Readinesses = .initFill(.missing);
    readiness.set(connection.Name.parse("openai").?, .configured);
    readiness.set(connection.Name.parse("alpha").?, .missing);
    var remembering: preferences.Values = .{};
    try remembering.provider.set("openai");
    remembering.last_chat = .{ .store = try .from("store-a"), .connection = connection.Name.parse("alpha").?, .model = try .from("remembered-model"), .effort = null };
    const Row = struct { intent: Intent, identity: ?[]const u8, fallback: Fallback = .resolved, provider: ?[]const u8, model: []const u8 = "", remembered: bool };
    for ([_]Row{
        .{ .intent = .{}, .identity = "store-a", .provider = "alpha", .model = "remembered-model", .remembered = true },
        .{ .intent = .{}, .identity = "store-a", .fallback = .unprompted, .provider = "alpha", .model = "remembered-model", .remembered = true },
        .{ .intent = .{ .model = "pinned" }, .identity = "store-a", .provider = "alpha", .model = "pinned", .remembered = true },
        .{ .intent = .{ .provider = "alpha" }, .identity = "store-a", .provider = "alpha", .model = "remembered-model", .remembered = true },
        .{ .intent = .{ .provider = "openai" }, .identity = "store-a", .provider = "openai", .remembered = false },
        .{ .intent = .{}, .identity = "store-b", .provider = "openai", .remembered = false },
        .{ .intent = .{}, .identity = null, .provider = "openai", .remembered = false },
        .{ .intent = .{}, .identity = null, .fallback = .unprompted, .provider = "openai", .remembered = false },
        .{ .intent = .{ .model = "pinned" }, .identity = "store-b", .provider = "openai", .model = "pinned", .remembered = false },
        .{ .intent = .{ .provider = "alpha" }, .identity = "store-b", .provider = null, .remembered = false },
        .{ .intent = .{ .provider = "beta", .model = "pinned" }, .identity = "store-a", .fallback = .unprompted, .provider = "beta", .model = "pinned", .remembered = false },
    }) |row| {
        const snapshot: Snapshot = .{ .intent = row.intent, .defaults = remembering };
        const choice = try snapshot.choose(row.identity, row.fallback, &readiness, null);
        try std.testing.expectEqual(row.remembered, choice == .remembered);
        const binding = choice.binding();
        if (row.provider) |provider| {
            const chosen = binding orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings(provider, chosen.provider.slice());
            try std.testing.expectEqualStrings(row.model, chosen.model.slice());
        } else try std.testing.expectEqual(@as(?Binding, null), binding);
    }
}

test "a Host must serve a named or resolved connection, but a remembered chat can resume without it" {
    var readiness: provider_selection.Readinesses = .initFill(.missing);
    readiness.set(provider_route.nameOf(.openai), .configured);
    var snapshot: Snapshot = .{ .intent = .{}, .defaults = .{} };
    snapshot.defaults.last_chat = .{ .store = try .from("store-a"), .connection = provider_route.nameOf(.openai), .model = try .from("remembered-model"), .effort = null };
    const served = protocol.connectionsOfRoutes(.{ .openai = .key_file, .codex = .unserved, .chatgpt = .unserved });
    for ([_]?[]const u8{ null, "openai" }) |name| {
        snapshot.intent.provider = name;
        const remembered = try snapshot.choose("store-a", .resolved, &readiness, &.{});
        try std.testing.expectEqual(name == null, snapshot.serves(remembered, &.{}));
        try std.testing.expect(snapshot.serves(remembered, &served));
        const fresh = try snapshot.choose(null, .resolved, &readiness, &.{});
        try std.testing.expect(!snapshot.serves(fresh, &.{}));
        try std.testing.expect(snapshot.serves(fresh, &served));
    }
}

test "CM-61 new Session store destination takes the explicit store, else the saved store, else the home default" {
    for (0..8) |mask| {
        const intent: Intent = .{
            .store = if (mask & 1 != 0) "/explicit" else null,
            .provider = if (mask & 2 != 0) "codex" else null,
            .model = if (mask & 4 != 0) "explicit-model" else null,
        };
        try std.testing.expectEqual(mask != 7, intent.needsPreferences());
        var defaults: preferences.Values = .{};
        try defaults.provider.set("codex");
        var fallback: [128]u8 = undefined;
        for ([_][]const u8{ "/before", "/changed-after-choice" }) |saved_store| {
            try defaults.store.set(saved_store);
            const snapshot: Snapshot = .{ .intent = intent, .defaults = if (intent.needsPreferences()) defaults else .{} };
            const destination = try snapshot.destination("/home/test", &fallback);
            try std.testing.expectEqualStrings(if (mask & 1 != 0) "/explicit" else saved_store, destination.path);
            try std.testing.expectEqual(mask & 1 == 0, destination.saved);
        }
    }

    for ([_][2][]const u8{
        .{ "/long-before-choice", "/s" },
        .{ "/s", "/a-much-longer-after-choice" },
    }) |paths| {
        var source: preferences.Values = .{};
        try source.store.set(paths[0]);
        var snapshot: Snapshot = .{ .intent = .{}, .defaults = source };
        var fallback: [128]u8 = undefined;
        const before = try snapshot.destination("/home/test", &fallback);
        try std.testing.expect(before.saved);
        try std.testing.expectEqualStrings(paths[0], before.path);
        try source.store.set(paths[1]);
        try std.testing.expectEqualStrings(paths[0], (try snapshot.destination("/home/test", &fallback)).path);
        snapshot = .{ .intent = .{}, .defaults = source };
        const after = try snapshot.destination("/home/test", &fallback);
        try std.testing.expect(after.saved);
        try std.testing.expectEqualStrings(paths[1], after.path);
    }

    var snapshot: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try snapshot.defaults.store.set("/unavailable-saved-store");
    var fallback: [128]u8 = undefined;
    const saved = try snapshot.destination("/home/test", &fallback);
    try std.testing.expect(saved.saved);
    try std.testing.expectEqualStrings("/unavailable-saved-store", saved.path);
    snapshot.intent = .{ .store = "/explicit", .provider = "codex", .model = "explicit-model" };
    try std.testing.expect(!snapshot.intent.needsPreferences());
    const explicit = try snapshot.destination("/unused", &fallback);
    try std.testing.expect(!explicit.saved);
    try std.testing.expectEqualStrings("/explicit", explicit.path);
    snapshot.defaults = .{};
    snapshot.intent = .{};
    const home = try snapshot.destination("/home/test", &fallback);
    try std.testing.expect(!home.saved);
    try std.testing.expectEqualStrings("/home/test/.local/share/rui/store", home.path);

    const long_raw_path = @as([std.Io.Dir.max_path_bytes + 1]u8, @splat('x'));
    snapshot.intent.store = &long_raw_path;
    try std.testing.expectEqualStrings(&long_raw_path, (try snapshot.destination("relative-home", &fallback)).path);
    snapshot.intent.store = null;
    try std.testing.expectError(error.InvalidHome, snapshot.destination("relative-home", &fallback));
}

test "CM-58 new Session binding takes a usable served name, and an unprompted caller takes its explicit, saved or product choice" {
    const alpha = connection.Name.parse("alpha").?;
    for (std.enums.values(provider_selection.Readiness)) |state| {
        var readiness: provider_selection.Readinesses = .initFill(.missing);
        readiness.set(alpha, state);
        const bare: Snapshot = .{ .intent = .{}, .defaults = .{} };
        const attached = try bare.choose(null, .unprompted, &readiness, null);
        try std.testing.expectEqualStrings(if (state.usable()) "alpha" else product_defaults.provider, attached.binding().?.provider.slice());
        if (state.usable()) {
            try std.testing.expectError(error.ConnectionModelRequired, bare.headless(&readiness, null));
        } else try std.testing.expectEqualStrings(product_defaults.provider, (try bare.headless(&readiness, null)).provider.slice());

        const explicit: Snapshot = .{ .intent = .{ .provider = "alpha" }, .defaults = .{} };
        const bound = (try explicit.choose(null, .resolved, &readiness, null)).binding();
        if (state.usable()) try std.testing.expectEqualStrings("alpha", bound.?.provider.slice()) else try std.testing.expectEqual(@as(?Binding, null), bound);

        var saved: Snapshot = .{ .intent = .{}, .defaults = .{} };
        try saved.defaults.provider.set("alpha");
        try saved.defaults.model.set("saved-model");
        const saved_bound = (try saved.choose(null, .resolved, &readiness, null)).binding();
        if (state.usable()) {
            try std.testing.expectEqualStrings("alpha", saved_bound.?.provider.slice());
            try std.testing.expectEqualStrings("saved-model", saved_bound.?.model.slice());
        } else try std.testing.expectEqual(@as(?Binding, null), saved_bound);
    }

    var both: provider_selection.Readinesses = .initFill(.configured);
    var none_saved: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try std.testing.expectEqual(@as(?Binding, null), (try none_saved.choose(null, .resolved, &both, null)).binding());
    try none_saved.defaults.provider.set("openai");
    try std.testing.expectEqualStrings("openai", (try none_saved.choose(null, .resolved, &both, null)).binding().?.provider.slice());
    both.set(provider_route.nameOf(.openai), .missing);
    try std.testing.expectEqual(@as(?Binding, null), (try none_saved.choose(null, .resolved, &both, null)).binding());

    var usable: provider_selection.Readinesses = .initFill(.configured);
    usable.set(alpha, .configured);
    var snapshot: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try std.testing.expectError(error.ConnectionRequired, snapshot.headless(&usable, null));
    try snapshot.defaults.provider.set("gone");
    try std.testing.expectError(error.UnsupportedSelectionProvider, snapshot.headless(&usable, null));
    snapshot.intent = .{ .provider = "alpha", .model = "pin" };
    try std.testing.expectEqualStrings("alpha", (try snapshot.headless(&usable, null)).provider.slice());
    var retained_source: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try retained_source.defaults.provider.set("alpha");
    try retained_source.defaults.model.set("before-choice-model");
    const retained = try retained_source.headless(&usable, null);
    try retained_source.defaults.model.set("after");
    try std.testing.expectEqualStrings("before-choice-model", retained.model.slice());
}

test "CM-60 headless key connections require an explicit or matching saved model" {
    var saved: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try saved.defaults.provider.set("openai");
    try std.testing.expectError(error.ConnectionModelRequired, saved.headless(&.initFill(.configured), null));

    const known = connection.Name.parse("alpha").?;
    var usable: provider_selection.Readinesses = .initFill(.missing);
    usable.set(known, .configured);
    const Model = enum { explicit, saved_matching, saved_other, absent };
    for ([_][]const u8{ "openai", "alpha", "beta" }) |name| for (std.enums.values(Model)) |model_case| {
        var snapshot: Snapshot = .{ .intent = .{ .provider = name }, .defaults = .{} };
        if (model_case == .explicit) snapshot.intent.model = "explicit-model";
        switch (model_case) {
            .saved_matching => {
                try snapshot.defaults.provider.set(name);
                try snapshot.defaults.model.set("saved-model");
            },
            .saved_other => {
                try snapshot.defaults.provider.set("gamma");
                try snapshot.defaults.model.set("saved-model");
            },
            .explicit, .absent => {},
        }
        switch (model_case) {
            .explicit => try std.testing.expectEqualStrings("explicit-model", (try snapshot.headless(&usable, null)).model.slice()),
            .saved_matching => try std.testing.expectEqualStrings("saved-model", (try snapshot.headless(&usable, null)).model.slice()),
            .saved_other, .absent => try std.testing.expectError(error.ConnectionModelRequired, snapshot.headless(&usable, null)),
        }
    };
}

test "the served route determines whether an unpinned connection offers the sign-in model" {
    const work = connection.Name.parse("work").?;
    var readiness: provider_selection.Readinesses = .initFill(.configured);
    readiness.set(work, .configured);
    const Case = struct { name: connection.Name, route: provider_route.Route, expected: []const u8 };
    for ([_]Case{
        .{ .name = work, .route = .chatgpt_plan, .expected = product_defaults.recommended_model },
        .{ .name = work, .route = .chatgpt_device, .expected = product_defaults.recommended_model },
        .{ .name = provider_route.nameOf(.codex), .route = .endpoint, .expected = "" },
        .{ .name = provider_route.nameOf(.chatgpt), .route = .key_file, .expected = "" },
    }) |case| {
        const snapshot: Snapshot = .{ .intent = .{ .provider = case.name.slice() }, .defaults = .{} };
        var served: protocol.Connections = .{};
        served.items[0] = .{ .name = case.name, .label = .{}, .route = case.route };
        served.len = 1;
        const choice = try snapshot.choose(null, .resolved, &readiness, &served);
        try std.testing.expectEqualStrings(case.expected, choice.binding().?.model.slice());
    }
}

test "saved defaults leave a new chat on the intent's names, then the saved ones, then the fallback, among served connections" {
    const openai = protocol.connectionsOfRoutes(.{ .openai = .key_file, .codex = .unserved, .chatgpt = .unserved });
    const codex = protocol.connectionsOfRoutes(.{ .openai = .unserved, .codex = .chatgpt_device, .chatgpt = .unserved });
    var saved: preferences.Values = .{};
    try saved.provider.set("openai");
    try saved.model.set("saved-model");
    const Case = struct { intent: Intent, defaults: preferences.Values, fallback: ?[]const u8, served: ?*const protocol.Connections, provider: ?[]const u8, model: []const u8 = "" };
    const cases = [_]Case{
        .{ .intent = .{ .store = "/s", .provider = "codex", .model = "m" }, .defaults = saved, .fallback = null, .served = null, .provider = "codex", .model = "m" },
        .{ .intent = .{}, .defaults = saved, .fallback = "codex", .served = null, .provider = "openai", .model = "saved-model" },
        .{ .intent = .{}, .defaults = saved, .fallback = "codex", .served = &openai, .provider = "openai", .model = "saved-model" },
        .{ .intent = .{}, .defaults = saved, .fallback = null, .served = &codex, .provider = null },
        .{ .intent = .{ .provider = "codex" }, .defaults = saved, .fallback = null, .served = &codex, .provider = "codex", .model = product_defaults.recommended_model },
        .{ .intent = .{}, .defaults = .{}, .fallback = "codex", .served = &codex, .provider = "codex", .model = product_defaults.recommended_model },
        .{ .intent = .{}, .defaults = .{}, .fallback = null, .served = &codex, .provider = "codex", .model = product_defaults.recommended_model },
        .{ .intent = .{}, .defaults = .{}, .fallback = "openai", .served = &openai, .provider = "openai" },
        .{ .intent = .{ .model = "pinned" }, .defaults = saved, .fallback = "codex", .served = &openai, .provider = "openai", .model = "pinned" },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        const binding = afterDefaultsSaved(case.intent, case.defaults, case.fallback, case.served);
        if (case.provider) |name| {
            const got = binding orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings(name, got.provider.slice());
            try std.testing.expectEqualStrings(case.model, got.model.slice());
        } else try std.testing.expectEqual(@as(?Binding, null), binding);
    }
}
