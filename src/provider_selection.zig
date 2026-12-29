const std = @import("std");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
const capability = @import("model_capability.zig");
const product = @import("product_defaults.zig");
const protocol = @import("protocol.zig");
const connection_names = @import("connection_names.zig");

pub const Readiness = enum {
    configured,
    deferred_command,
    renewal_due,
    missing,
    refresh_required,
    credential_error,

    pub fn usable(self: Readiness) bool {
        return self == .configured or self == .deferred_command or self == .renewal_due;
    }
};

const Access = std.meta.Tag(connection.Connection.Access);

pub const Local = struct {
    readiness: Readiness,
    access: Access,

    pub fn usable(self: Local) bool {
        return self.access == .none or self.readiness.usable();
    }

    fn of(name: connection.Name, state: Readiness) Local {
        const builtin = provider_route.builtInOf(name);
        return .{ .readiness = state, .access = if (builtin != null and builtin.?.facts().credential == .sign_in) .sign_in else .key };
    }
};

pub const Readinesses = struct {
    map: connection_names.NameArray(Local) = .{},

    pub fn initFill(state: Readiness) Readinesses {
        var result: Readinesses = .{};
        for (provider_route.built_in_names) |name| result.set(name, state);
        return result;
    }

    pub fn get(self: *const Readinesses, name: connection.Name) Readiness {
        return (self.map.get(name) orelse return .missing).readiness;
    }

    pub fn set(self: *Readinesses, name: connection.Name, state: Readiness) void {
        self.map.set(name, .of(name, state)) catch unreachable;
    }

    pub fn setConnection(self: *Readinesses, name: connection.Name, state: Readiness, access: Access) void {
        self.map.set(name, .{ .readiness = state, .access = access }) catch unreachable;
    }

    pub fn names(self: *const Readinesses) []const connection.Name {
        return self.map.names[0..self.map.len];
    }
};

pub const Saved = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    reasoning_effort: ?capability.ReasoningEffort = null,
};

pub const Facts = struct {
    local: Readinesses,
    served: ?*const protocol.Connections,

    pub fn init(local: Readinesses, served: ?*const protocol.Connections) Facts {
        return .{ .local = local, .served = served };
    }

    pub fn lookup(self: *const Facts, name: connection.Name) ?Local {
        const local = self.local.map.get(name);
        const route = if (self.served) |host| host.route(name.slice()) else .unserved;
        return .{
            .readiness = if (local) |entry| entry.readiness else .missing,
            .access = switch (route) {
                .unserved => return local,
                .endpoint => .none,
                .key_file => .key,
                .chatgpt_device, .chatgpt_plan => .sign_in,
            },
        };
    }

    fn automatic(self: *const Facts, unprompted: bool) ?connection.Name {
        const served = if (self.served) |host| @import("connection_limits.zig").servedNames(host.slice()) else null;
        const candidates = if (served) |*names| names.slice() else self.local.names();
        if (served != null and candidates.len == 1) return candidates[0];
        var only: ?connection.Name = null;
        for (candidates) |name| {
            if (!self.lookup(name).?.usable()) continue;
            if (only != null) return null;
            only = name;
        }
        if (only != null or served != null or !unprompted) return only;
        return connection.Name.parse(product.provider).?;
    }
};

pub const Request = struct {
    facts: Facts,
    saved: Saved = .{},
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    unprompted: bool = false,
};

pub const Selection = union(enum) {
    chooser,
    selected: struct {
        provider: connection.Name,
        model: ?[]const u8,
        effort: ?capability.ReasoningEffort,
        local: Local,
    },
};

pub fn resolve(request: Request) !Selection {
    const saved = request.saved;
    const named = request.provider orelse if (saved.provider.len != 0) saved.provider else null;
    const parsed = if (named) |text| connection.Name.parse(text) orelse return error.UnsupportedSelectionProvider else request.facts.automatic(request.unprompted) orelse return .chooser;
    const entry = request.facts.lookup(parsed) orelse if (request.unprompted and request.provider != null) Local.of(parsed, .missing) else return error.UnsupportedSelectionProvider;
    if (request.provider == null) {
        if (request.facts.served) |host| if (host.route(parsed.slice()) == .unserved) return .chooser;
    }
    const sign_in = entry.access == .sign_in;
    const pin = if (std.mem.eql(u8, saved.provider, parsed.slice()) and saved.model.len != 0) saved.model else null;
    const model: ?[]const u8 = request.model orelse pin orelse if (sign_in) product.recommended_model else null;
    if (model) |id| if (!capability.validModelSyntax(id)) return error.UnsupportedSelectionModel;
    const builtin = provider_route.builtInOf(parsed);
    const facts: []const @import("model_catalog.zig").Entry = if (builtin != null or sign_in) capability.default_facts else &.{};
    const codec = if (builtin) |provider| provider_route.Protocols.ofProvider(provider).creation(model orelse "", saved.reasoning_effort) else null;
    return .{ .selected = .{
        .provider = parsed,
        .model = model,
        .effort = if (model) |id| @import("configuration_defaults.zig").creationEffort(facts, codec, saved.reasoning_effort, id) else saved.reasoning_effort,
        .local = entry,
    } };
}

test "CM-62 model identifier admission: a bounded printable identifier is admitted as the model, and any other is refused" {
    const readiness: Readinesses = .initFill(.configured);
    try std.testing.expectEqualStrings("family=variant", (try resolve(.{ .facts = .init(readiness, null), .provider = "codex", .model = "family=variant" })).selected.model.?);
    const maximum = @as([256]u8, @splat('x'));
    try std.testing.expectEqualStrings(&maximum, (try resolve(.{ .facts = .init(readiness, null), .provider = "codex", .model = &maximum })).selected.model.?);
    for ([_][]const u8{ "", "bad model", "bad\nmodel", "\x7f", "\xc3\xa9", &@as([257]u8, @splat('x')) }) |invalid|
        try std.testing.expectError(error.UnsupportedSelectionModel, resolve(.{ .facts = .init(readiness, null), .provider = "codex", .model = invalid }));
}

test "Automatic connection selection counts only Host routes while explicit and offline selection retain local credentials" {
    var local: Readinesses = .initFill(.missing);
    local.set(provider_route.nameOf(.codex), .configured);
    const host = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .unserved, .openai = .endpoint });
    for ([_]bool{ false, true }) |unprompted| {
        const offline = try resolve(.{ .facts = .init(local, null), .unprompted = unprompted });
        try std.testing.expectEqualStrings("codex", offline.selected.provider.slice());
        const named = try resolve(.{ .facts = .init(local, &host), .provider = "codex", .unprompted = unprompted });
        try std.testing.expectEqual(Readiness.configured, named.selected.local.readiness);
        const saved: Saved = .{ .provider = "codex", .model = "saved-model" };
        try std.testing.expectEqual(Selection.chooser, try resolve(.{ .facts = .init(local, &host), .saved = saved, .unprompted = unprompted }));
        const retained = try resolve(.{ .facts = .init(local, null), .saved = saved, .unprompted = unprompted });
        try std.testing.expectEqualStrings("saved-model", retained.selected.model.?);
        const online = try resolve(.{ .facts = .init(local, &host), .unprompted = unprompted });
        try std.testing.expect(online == .selected);
        try std.testing.expectEqualStrings("openai", online.selected.provider.slice());
        try std.testing.expectEqual(null, online.selected.model);
        try std.testing.expectEqual(Selection.chooser, try resolve(.{ .facts = .init(local, &.{}), .unprompted = unprompted }));
    }
}

test "CM-57 connection selection resolves explicit names and a sole usable connection across counts and readiness" {
    const built_ins = provider_route.built_in_names.len;
    var name_text: [connection.max_served][16]u8 = undefined;
    for (0..connection.max_served - built_ins + 1) |count| {
        var served: [connection.max_served]connection.Name = undefined;
        for (0..count) |index| served[index] = connection.Name.parse(try std.fmt.bufPrint(&name_text[index], "conn-{d}", .{index})).?;
        for (std.enums.values(Readiness)) |state| for (0..count) |sole| {
            var readiness: Readinesses = .initFill(.missing);
            for (served[0..count]) |name| readiness.set(name, .missing);
            readiness.set(served[sole], state);
            try std.testing.expectEqual(built_ins + count, readiness.names().len);
            for (served[0..count], 0..) |name, index| try std.testing.expectEqualStrings(name.slice(), readiness.names()[built_ins + index].slice());
            try std.testing.expectEqual(Readiness.missing, readiness.get(connection.Name.parse("absent").?));
            const explicit = try resolve(.{ .facts = .init(readiness, null), .provider = served[sole].slice() });
            try std.testing.expectEqualStrings(served[sole].slice(), explicit.selected.provider.slice());
            try std.testing.expectEqual(state, explicit.selected.local.readiness);
            try std.testing.expectError(error.UnsupportedSelectionProvider, resolve(.{ .facts = .init(readiness, null), .provider = "absent" }));
            const default = try resolve(.{ .facts = .init(readiness, null) });
            if (state.usable()) {
                try std.testing.expectEqualStrings(served[sole].slice(), default.selected.provider.slice());
            } else {
                try std.testing.expectEqual(Selection.chooser, default);
            }
            var pair = readiness;
            pair.set(built_ins_first(), .configured);
            const pair_default = try resolve(.{ .facts = .init(pair, null) });
            if (state.usable()) {
                try std.testing.expectEqual(Selection.chooser, pair_default);
            } else {
                try std.testing.expectEqualStrings(built_ins_first().slice(), pair_default.selected.provider.slice());
            }
        };
    }

    const host = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .unserved, .openai = .key_file });
    const missing: Readinesses = .initFill(.missing);
    const only_served = try resolve(.{ .facts = .init(missing, &host) });
    try std.testing.expectEqualStrings("openai", only_served.selected.provider.slice());
    try std.testing.expectEqual(null, only_served.selected.model);

    var full: Readinesses = .initFill(.missing);
    for (0..connection.max_served - built_ins) |index| full.set(connection.Name.parse(try std.fmt.bufPrint(&name_text[index], "conn-{d}", .{index})).?, .missing);
    try std.testing.expectEqual(connection.max_served, full.names().len);
    try std.testing.expectError(error.ServedFull, full.map.set(connection.Name.parse("extra").?, .{ .readiness = .missing, .access = .key }));
}

fn built_ins_first() connection.Name {
    return provider_route.built_in_names[0];
}
