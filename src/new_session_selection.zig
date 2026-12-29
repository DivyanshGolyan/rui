const std = @import("std");
const provider_route = @import("provider_route.zig");
const model_capability = @import("model_capability.zig");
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
        const choice = try self.choose(if (placement) |store| store.identity else null, .resolved, readiness);
        return if (choice.binding()) |binding| .{ .selected = binding } else .sign_in;
    }

    fn mayChooseMysqlChat(self: *const Snapshot, readiness: *const provider_selection.Readinesses) bool {
        const chat = self.defaults.last_chat orelse return false;
        return self.intent.provider == null and @import("store_id.zig").valid(chat.store.slice()) and readiness.get(chat.connection).usable();
    }

    pub fn choose(self: *const Snapshot, store_identity: ?[]const u8, fallback: Fallback, readiness: *const provider_selection.Readinesses) !Choice {
        if (store_identity) |store| if (self.rememberedBinding(store)) |remembered| return .{ .remembered = remembered };
        if (fallback == .resolved) return .{ .resolved = try self.resolve(readiness) };
        if (self.intent.provider == null and self.defaults.provider.len == 0) {
            if (try self.resolve(readiness)) |single| return .{ .resolved = single };
        }
        return .{ .resolved = try self.resolveUnprompted(readiness) };
    }

    pub fn serves(self: *const Snapshot, choice: Choice, served: *const protocol.Connections) bool {
        return switch (choice) {
            .remembered => |binding| self.intent.provider == null or served.route(binding.provider.slice()) != .unserved,
            .resolved => |resolved| if (resolved) |binding| served.route(binding.provider.slice()) != .unserved else false,
        };
    }

    pub fn launched(self: *const Snapshot, choice: Choice, served: *const protocol.Connections) ?Binding {
        return switch (choice) {
            .remembered => |binding| binding,
            .resolved => |resolved| if (resolved) |binding| self.startupBinding(binding, served.route(binding.provider.slice())) else null,
        };
    }

    pub fn resolve(self: *const Snapshot, readiness: *const provider_selection.Readinesses) !?Binding {
        return self.resolveWith(self.intent.provider, readiness);
    }

    pub fn startupBinding(self: *const Snapshot, binding: Binding, route: provider_route.Route) Binding {
        var startup = binding;
        if (route == .chatgpt_device or route == .chatgpt_plan) return startup;
        const saved = if (self.defaults.model.len == 0) null else self.defaults.model.slice();
        if (provider_selection.modelFor(startup.provider.slice(), self.intent.model, self.defaults.provider.slice(), saved) == null) startup.model = .{};
        return startup;
    }

    pub fn resolveUnprompted(self: *const Snapshot, readiness: *const provider_selection.Readinesses) !Binding {
        if (self.intent.provider) |name| if (provider_selection.passesThrough(name, readiness)) return self.resolveUnknown(name);
        var usable = readiness.*;
        for (usable.names()) |name| usable.set(name, .configured);
        const provider = self.intent.provider orelse if (self.defaults.provider.len == 0) @as([]const u8, product_defaults.provider) else null;
        return (try self.resolveWith(provider, &usable)).?;
    }

    fn resolveUnknown(self: *const Snapshot, name: []const u8) !Binding {
        const unknown = try provider_selection.resolveUnknown(
            name,
            self.intent.model,
            if (self.defaults.provider.len == 0) null else self.defaults.provider.slice(),
            if (self.defaults.model.len == 0) null else self.defaults.model.slice(),
        );
        var binding: Binding = .{};
        try binding.provider.set(unknown.provider);
        try binding.model.set(unknown.model);
        return binding;
    }

    fn resolveWith(self: *const Snapshot, explicit_provider: ?[]const u8, readiness: *const provider_selection.Readinesses) !?Binding {
        const selection = try provider_selection.resolve(
            model_capability.capabilities(readiness).slice(),
            explicit_provider,
            self.intent.model,
            if (self.defaults.provider.len == 0) null else self.defaults.provider.slice(),
            if (self.defaults.model.len == 0) null else self.defaults.model.slice(),
        );
        if (selection == .chooser or !selection.selected.readiness.usable()) return null;
        var binding: Binding = .{};
        try binding.provider.set(selection.selected.provider);
        try binding.model.set(selection.selected.model);
        return binding;
    }
};

pub fn afterDefaultsSaved(intent: Intent, defaults: preferences.Values, fallback: ?[]const u8, served: ?*const protocol.Connections) ?Binding {
    var snapshot: Snapshot = .{ .intent = intent, .defaults = defaults };
    snapshot.intent.provider = intent.provider orelse if (defaults.provider.len != 0) defaults.provider.slice() else fallback;
    var usable: provider_selection.Readinesses = if (served == null) .initFill(.configured) else .{};
    if (served) |facts| {
        const names = @import("connection_limits.zig").servedNames(facts.slice());
        for (names.slice()) |name| usable.set(name, .configured);
    }
    const choice = snapshot.choose(null, .resolved, &usable) catch return null;
    return snapshot.launched(choice, served orelse &.{});
}

pub const Binding = struct {
    provider: protocol.Bounded(16) = .{},
    model: protocol.Bounded(protocol.max_model_bytes) = .{},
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
        const choice = try snapshot.choose(row.identity, row.fallback, &readiness);
        try std.testing.expectEqual(row.remembered, choice == .remembered);
        const binding = choice.binding();
        if (row.provider) |provider| {
            const chosen = binding orelse return error.TestExpectedBinding;
            try std.testing.expectEqualStrings(provider, chosen.provider.slice());
            if (row.model.len != 0) try std.testing.expectEqualStrings(row.model, chosen.model.slice());
        } else try std.testing.expectEqual(@as(?Binding, null), binding);
    }
}

test "a started Host must serve the chosen connection unless a remembered chat starts without a named one, and only a resolved binding takes the startup model" {
    var resolved: Binding = .{};
    try resolved.provider.set("openai");
    try resolved.model.set("resolved-model");
    const Row = struct { intent: Intent, choice: Choice, route: provider_route.Route, serves: bool, model: ?[]const u8 };
    for ([_]Row{
        .{ .intent = .{}, .choice = .{ .remembered = resolved }, .route = .unserved, .serves = true, .model = "resolved-model" },
        .{ .intent = .{}, .choice = .{ .remembered = resolved }, .route = .endpoint, .serves = true, .model = "resolved-model" },
        .{ .intent = .{ .provider = "openai" }, .choice = .{ .remembered = resolved }, .route = .unserved, .serves = false, .model = "resolved-model" },
        .{ .intent = .{ .provider = "openai" }, .choice = .{ .remembered = resolved }, .route = .chatgpt_plan, .serves = true, .model = "resolved-model" },
        .{ .intent = .{}, .choice = .{ .resolved = resolved }, .route = .unserved, .serves = false, .model = "" },
        .{ .intent = .{}, .choice = .{ .resolved = resolved }, .route = .endpoint, .serves = true, .model = "" },
        .{ .intent = .{}, .choice = .{ .resolved = resolved }, .route = .key_file, .serves = true, .model = "" },
        .{ .intent = .{}, .choice = .{ .resolved = resolved }, .route = .chatgpt_device, .serves = true, .model = "resolved-model" },
        .{ .intent = .{ .model = "resolved-model" }, .choice = .{ .resolved = resolved }, .route = .endpoint, .serves = true, .model = "resolved-model" },
        .{ .intent = .{}, .choice = .{ .resolved = null }, .route = .endpoint, .serves = false, .model = null },
    }) |row| {
        const snapshot: Snapshot = .{ .intent = row.intent, .defaults = .{} };
        var served: protocol.Connections = .{};
        if (row.route != .unserved) {
            served.items[0] = .{ .name = connection.Name.parse("openai").?, .label = provider_route.Label.parse("OpenAI").?, .route = row.route };
            served.len = 1;
        }
        try std.testing.expectEqual(row.serves, snapshot.serves(row.choice, &served));
        const launched = snapshot.launched(row.choice, &served);
        if (row.model) |model| {
            try std.testing.expectEqualStrings("openai", launched.?.provider.slice());
            try std.testing.expectEqualStrings(model, launched.?.model.slice());
        } else try std.testing.expectEqual(null, launched);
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
        const attached = try bare.choose(null, .unprompted, &readiness);
        try std.testing.expectEqualStrings(if (state.usable()) "alpha" else product_defaults.provider, attached.binding().?.provider.slice());
        try std.testing.expectEqualStrings(product_defaults.provider, (try bare.resolveUnprompted(&readiness)).provider.slice());

        const explicit: Snapshot = .{ .intent = .{ .provider = "alpha" }, .defaults = .{} };
        const bound = try explicit.resolve(&readiness);
        if (state.usable()) try std.testing.expectEqualStrings("alpha", bound.?.provider.slice()) else try std.testing.expectEqual(@as(?Binding, null), bound);

        var saved: Snapshot = .{ .intent = .{}, .defaults = .{} };
        try saved.defaults.provider.set("alpha");
        try saved.defaults.model.set("saved-model");
        const saved_bound = try saved.resolve(&readiness);
        if (state.usable()) {
            try std.testing.expectEqualStrings("alpha", saved_bound.?.provider.slice());
            try std.testing.expectEqualStrings("saved-model", saved_bound.?.model.slice());
        } else try std.testing.expectEqual(@as(?Binding, null), saved_bound);
    }

    var both: provider_selection.Readinesses = .initFill(.configured);
    var none_saved: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try std.testing.expectEqual(@as(?Binding, null), try none_saved.resolve(&both));
    try none_saved.defaults.provider.set("openai");
    try std.testing.expectEqualStrings("openai", (try none_saved.resolve(&both)).?.provider.slice());
    both.set(provider_route.nameOf(.openai), .missing);
    try std.testing.expectEqual(@as(?Binding, null), try none_saved.resolve(&both));

    var usable: provider_selection.Readinesses = .initFill(.configured);
    usable.set(alpha, .configured);
    var snapshot: Snapshot = .{ .intent = .{ .provider = "alpha" }, .defaults = .{} };
    try std.testing.expectEqualStrings("alpha", (try snapshot.resolveUnprompted(&usable)).provider.slice());
    snapshot = .{ .intent = .{}, .defaults = .{} };
    try std.testing.expectEqualStrings(product_defaults.provider, (try snapshot.resolveUnprompted(&usable)).provider.slice());
    try snapshot.defaults.provider.set("alpha");
    try std.testing.expectEqualStrings("alpha", (try snapshot.resolveUnprompted(&usable)).provider.slice());
    try snapshot.defaults.provider.set("gone");
    try std.testing.expectError(error.UnsupportedSelectionProvider, snapshot.resolveUnprompted(&usable));

    var stale: Snapshot = .{ .intent = .{ .provider = "alpha" }, .defaults = .{} };
    try stale.defaults.provider.set("gone");
    try std.testing.expectEqualStrings("alpha", (try stale.resolveUnprompted(&usable)).provider.slice());
    var retained_source: Snapshot = .{ .intent = .{}, .defaults = .{} };
    try retained_source.defaults.provider.set("alpha");
    try retained_source.defaults.model.set("before-choice-model");
    const retained = try retained_source.resolveUnprompted(&usable);
    try retained_source.defaults.model.set("after");
    try std.testing.expectEqualStrings("before-choice-model", retained.model.slice());
}

test "CM-60 model precedence: a known or unknown name takes its explicit, saved-matching, saved-other or no model, through resolveUnprompted" {
    const known = connection.Name.parse("alpha").?;
    var usable: provider_selection.Readinesses = .initFill(.missing);
    usable.set(known, .configured);
    const Model = enum { explicit, saved_matching, saved_other, absent };
    for ([_][]const u8{ "alpha", "beta" }) |name| for (std.enums.values(Model)) |model_case| {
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
        if (std.mem.eql(u8, name, "alpha")) {
            const binding = try snapshot.resolveUnprompted(&usable);
            try std.testing.expectEqualStrings(name, binding.provider.slice());
            switch (model_case) {
                .explicit => try std.testing.expectEqualStrings("explicit-model", binding.model.slice()),
                .saved_matching => try std.testing.expectEqualStrings("saved-model", binding.model.slice()),
                .saved_other, .absent => try std.testing.expect(binding.model.slice().len != 0),
            }
        } else switch (model_case) {
            .explicit => try std.testing.expectEqualStrings("explicit-model", (try snapshot.resolveUnprompted(&usable)).model.slice()),
            .saved_matching => try std.testing.expectEqualStrings("saved-model", (try snapshot.resolveUnprompted(&usable)).model.slice()),
            .saved_other, .absent => try std.testing.expectError(error.ConnectionModelRequired, snapshot.resolveUnprompted(&usable)),
        }
    };
}

test "startup model uses an explicit pin, a matching saved pin, or a recommendation for the served sign-in" {
    for ([_][]const u8{ "openai", "chatgpt", "codex", "alpha" }) |name| {
        var readiness: provider_selection.Readinesses = .initFill(.missing);
        readiness.set(@import("connection.zig").Name.parse(name).?, .configured);
        const Pin = enum { absent, other_connection, saved, explicit };
        for (std.enums.values(Pin)) |pin| for (std.enums.values(provider_route.Route)) |route| {
            if (route == .unserved) continue;
            const snapshot: Snapshot = .{
                .intent = .{ .provider = name, .model = if (pin == .explicit) "explicit-model" else null },
                .defaults = .{
                    .provider = try protocol.Bounded(16).from(if (pin == .other_connection) "other" else name),
                    .model = try protocol.Bounded(protocol.max_model_bytes).from(if (pin == .absent) "" else "saved-model"),
                },
            };
            const binding = snapshot.startupBinding((try snapshot.resolve(&readiness)).?, route);
            try std.testing.expectEqualStrings(name, binding.provider.slice());
            try std.testing.expectEqualStrings(switch (pin) {
                .explicit => "explicit-model",
                .saved => "saved-model",
                .absent, .other_connection => if (route == .chatgpt_device or route == .chatgpt_plan) product_defaults.recommended_model else "",
            }, binding.model.slice());
        };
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
