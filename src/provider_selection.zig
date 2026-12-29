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

const Local = struct {
    readiness: Readiness,
    sign_in: bool,

    fn of(name: connection.Name, state: Readiness) Local {
        const builtin = provider_route.builtInOf(name);
        return .{ .readiness = state, .sign_in = if (builtin) |provider| provider.facts().credential == .sign_in else false };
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

    pub fn setConnection(self: *Readinesses, name: connection.Name, state: Readiness, sign_in: bool) void {
        self.map.set(name, .{ .readiness = state, .sign_in = sign_in }) catch unreachable;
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

pub const Request = struct {
    saved: Saved = .{},
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    fallback: ?[]const u8 = null,
    local: ?*const Readinesses = null,
    served: ?*const protocol.Connections = null,
    unprompted: bool = false,

    fn automatic(self: Request) ?[]const u8 {
        if (self.local) |local| {
            var only: ?[]const u8 = null;
            for (local.names(), local.map.values[0..local.map.len]) |*name, entry| {
                if (!entry.readiness.usable()) continue;
                if (only != null) return null;
                only = name.slice();
            }
            if (only != null) return only;
        }
        if (self.served) |served| {
            if (served.len == 1) return served.items[0].name.slice();
            if (served.len != 0) return null;
        }
        if (!self.unprompted and (self.local != null or self.served != null)) return null;
        return product.provider;
    }
};

pub const Selection = union(enum) {
    chooser,
    selected: struct {
        provider: connection.Name,
        model: ?[]const u8,
        effort: ?capability.ReasoningEffort,
        readiness: Readiness,
    },
};

pub fn resolve(request: Request) !Selection {
    const saved = request.saved;
    const preferred = if (saved.provider.len != 0) saved.provider else request.fallback;
    const name = request.provider orelse preferred orelse request.automatic() orelse return .chooser;
    const parsed = connection.Name.parse(name) orelse return error.UnsupportedSelectionProvider;
    const local = if (request.local) |available| available.map.get(parsed) else null;
    const route = if (request.served) |served| served.route(name) else .unserved;
    if (request.local != null and local == null and route == .unserved and !(request.unprompted and request.provider != null)) return error.UnsupportedSelectionProvider;
    const entry = local orelse Local.of(parsed, .missing);
    const sign_in = switch (route) {
        .chatgpt_device, .chatgpt_plan => true,
        .endpoint, .key_file => false,
        .unserved => entry.sign_in,
    };
    const pin = if (std.mem.eql(u8, saved.provider, name) and saved.model.len != 0) saved.model else null;
    const model: ?[]const u8 = request.model orelse pin orelse if (sign_in) product.recommended_model else null;
    if (model) |id| if (!capability.validModelSyntax(id)) return error.UnsupportedSelectionModel;
    const builtin = provider_route.builtInOf(parsed);
    const facts: []const @import("model_catalog.zig").Entry = if (builtin != null or sign_in) capability.default_facts else &.{};
    const codec = if (builtin) |provider| provider_route.Protocols.ofProvider(provider).creation(model orelse "", saved.reasoning_effort) else null;
    return .{ .selected = .{
        .provider = parsed,
        .model = model,
        .effort = if (model) |id| @import("configuration_defaults.zig").creationEffort(facts, codec, saved.reasoning_effort, id) else saved.reasoning_effort,
        .readiness = entry.readiness,
    } };
}

test "CM-62 model identifier admission: a bounded printable identifier is admitted as the model, and any other is refused" {
    var readiness: Readinesses = .initFill(.configured);
    try std.testing.expectEqualStrings("family=variant", (try resolve(.{ .local = &readiness, .provider = "codex", .model = "family=variant" })).selected.model.?);
    const maximum = @as([256]u8, @splat('x'));
    try std.testing.expectEqualStrings(&maximum, (try resolve(.{ .local = &readiness, .provider = "codex", .model = &maximum })).selected.model.?);
    for ([_][]const u8{ "", "bad model", "bad\nmodel", "\x7f", "\xc3\xa9", &@as([257]u8, @splat('x')) }) |invalid|
        try std.testing.expectError(error.UnsupportedSelectionModel, resolve(.{ .local = &readiness, .provider = "codex", .model = invalid }));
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
            const explicit = try resolve(.{ .local = &readiness, .provider = served[sole].slice() });
            try std.testing.expectEqualStrings(served[sole].slice(), explicit.selected.provider.slice());
            try std.testing.expectEqual(state, explicit.selected.readiness);
            try std.testing.expectError(error.UnsupportedSelectionProvider, resolve(.{ .local = &readiness, .provider = "absent" }));
            const default = try resolve(.{ .local = &readiness });
            if (state.usable()) {
                try std.testing.expectEqualStrings(served[sole].slice(), default.selected.provider.slice());
            } else {
                try std.testing.expectEqual(Selection.chooser, default);
            }
            var pair = readiness;
            pair.set(built_ins_first(), .configured);
            const pair_default = try resolve(.{ .local = &pair });
            if (state.usable()) {
                try std.testing.expectEqual(Selection.chooser, pair_default);
            } else {
                try std.testing.expectEqualStrings(built_ins_first().slice(), pair_default.selected.provider.slice());
            }
        };
    }

    const host = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .unserved, .openai = .key_file });
    const missing: Readinesses = .initFill(.missing);
    const only_served = try resolve(.{ .local = &missing, .served = &host });
    try std.testing.expectEqualStrings("openai", only_served.selected.provider.slice());
    try std.testing.expectEqual(null, only_served.selected.model);

    var full: Readinesses = .initFill(.missing);
    for (0..connection.max_served - built_ins) |index| full.set(connection.Name.parse(try std.fmt.bufPrint(&name_text[index], "conn-{d}", .{index})).?, .missing);
    try std.testing.expectEqual(connection.max_served, full.names().len);
    try std.testing.expectError(error.ServedFull, full.map.set(connection.Name.parse("extra").?, .{ .readiness = .missing, .sign_in = false }));
}

fn built_ins_first() connection.Name {
    return provider_route.built_in_names[0];
}
