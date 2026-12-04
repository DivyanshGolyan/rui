const std = @import("std");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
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

pub const Readinesses = struct {
    map: connection_names.NameArray(Readiness) = .{},

    pub fn initFill(state: Readiness) Readinesses {
        var result: Readinesses = .{};
        for (provider_route.built_in_names) |name| result.map.set(name, state) catch unreachable;
        return result;
    }

    pub fn get(self: *const Readinesses, name: connection.Name) Readiness {
        return self.map.get(name) orelse .missing;
    }

    pub fn set(self: *Readinesses, name: connection.Name, state: Readiness) void {
        self.map.set(name, state) catch unreachable;
    }

    pub fn names(self: *const Readinesses) []const connection.Name {
        return self.map.names[0..self.map.len];
    }

    pub fn states(self: *const Readinesses) []const Readiness {
        return self.map.values[0..self.map.len];
    }
};

pub fn passesThrough(explicit: ?[]const u8, known: *const Readinesses) bool {
    const name = explicit orelse return false;
    for (known.names()) |served| if (std.mem.eql(u8, served.slice(), name)) return false;
    return true;
}

pub const Capability = struct {
    name: []const u8,
    recommended_model: []const u8,
    admits_model: *const fn ([]const u8) bool,
    readiness: Readiness,
};

pub const Selection = union(enum) {
    chooser,
    selected: struct {
        provider: []const u8,
        model: []const u8,
        readiness: Readiness,
    },
};

pub fn modelFor(name: []const u8, explicit_model: ?[]const u8, saved_provider: ?[]const u8, saved_model: ?[]const u8) ?[]const u8 {
    return explicit_model orelse (if (saved_provider != null and std.mem.eql(u8, name, saved_provider.?)) saved_model else null);
}

pub const Unknown = struct { provider: []const u8, model: []const u8 };

pub fn resolveUnknown(name: []const u8, explicit_model: ?[]const u8, saved_provider: ?[]const u8, saved_model: ?[]const u8) error{ConnectionModelRequired}!Unknown {
    const model = modelFor(name, explicit_model, saved_provider, saved_model) orelse return error.ConnectionModelRequired;
    return .{ .provider = name, .model = model };
}

pub fn resolve(capabilities: []const Capability, explicit_provider: ?[]const u8, explicit_model: ?[]const u8, saved_provider: ?[]const u8, saved_model: ?[]const u8) !Selection {
    var chosen = explicit_provider orelse saved_provider;
    if (chosen == null) {
        for (capabilities) |capability| {
            if (!capability.readiness.usable()) continue;
            if (chosen != null) return .chooser;
            chosen = capability.name;
        }
    }
    const name = chosen orelse return .chooser;
    for (capabilities) |capability| {
        if (!std.mem.eql(u8, name, capability.name)) continue;
        const model = modelFor(name, explicit_model, saved_provider, saved_model) orelse capability.recommended_model;
        if (!capability.admits_model(model)) return error.UnsupportedSelectionModel;
        return .{ .selected = .{
            .provider = capability.name,
            .model = model,
            .readiness = capability.readiness,
        } };
    }
    return error.UnsupportedSelectionProvider;
}

test "CM-62 model identifier admission: a bounded printable identifier is admitted as the model, and any other is refused" {
    var readiness: Readinesses = .initFill(.configured);
    const capability = @import("model_capability.zig").capabilities(&readiness).slice()[0];
    try std.testing.expectEqualStrings("family=variant", (try resolve(&.{capability}, null, "family=variant", null, null)).selected.model);
    const maximum = @as([256]u8, @splat('x'));
    try std.testing.expectEqualStrings(&maximum, (try resolve(&.{capability}, null, &maximum, null, null)).selected.model);
    for ([_][]const u8{ "", "bad model", "bad\nmodel", "\x7f", "\xc3\xa9", &@as([257]u8, @splat('x')) }) |invalid|
        try std.testing.expectError(error.UnsupportedSelectionModel, resolve(&.{capability}, null, invalid, null, null));
}

test "CM-57 served-name selection resolves by name across counts, readiness and explicit, saved and default choices" {
    const model_capability = @import("model_capability.zig");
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
            var caps = model_capability.capabilities(&readiness);
            const list = caps.slice();
            try std.testing.expectEqual(built_ins + count, list.len);

            const explicit = try resolve(list, served[sole].slice(), null, null, null);
            try std.testing.expectEqualStrings(served[sole].slice(), explicit.selected.provider);
            try std.testing.expectEqual(state, explicit.selected.readiness);
            try std.testing.expectEqualStrings("saved-model", (try resolve(list, null, null, served[sole].slice(), "saved-model")).selected.model);
            try std.testing.expectEqualStrings("explicit-model", (try resolve(list, null, "explicit-model", served[sole].slice(), "saved-model")).selected.model);
            try std.testing.expectError(error.UnsupportedSelectionProvider, resolve(list, "absent", null, null, null));
            try std.testing.expectError(error.UnsupportedSelectionProvider, resolve(list, null, null, "absent", null));
            const default = try resolve(list, null, null, null, null);
            if (state.usable()) {
                try std.testing.expectEqualStrings(served[sole].slice(), default.selected.provider);
            } else {
                try std.testing.expectEqual(Selection.chooser, default);
            }
            var pair = readiness;
            pair.set(built_ins_first(), .configured);
            var pair_caps = model_capability.capabilities(&pair);
            const pair_default = try resolve(pair_caps.slice(), null, null, null, null);
            if (state.usable()) {
                try std.testing.expectEqual(Selection.chooser, pair_default);
            } else {
                try std.testing.expectEqualStrings(built_ins_first().slice(), pair_default.selected.provider);
            }
        };
    }

    var full: Readinesses = .initFill(.missing);
    for (0..connection.max_served - built_ins) |index| full.set(connection.Name.parse(try std.fmt.bufPrint(&name_text[index], "conn-{d}", .{index})).?, .missing);
    try std.testing.expectEqual(connection.max_served, full.names().len);
    try std.testing.expectError(error.ServedFull, full.map.set(connection.Name.parse("extra").?, .missing));
}

fn built_ins_first() connection.Name {
    return provider_route.built_in_names[0];
}

test "CM-59 local served names resolve at their own readiness, and a name the client does not know passes through" {
    const model_capability = @import("model_capability.zig");
    const built_ins = provider_route.built_in_names;
    var text: [connection.max_served][16]u8 = undefined;
    var pool: [connection.max_served]connection.Name = undefined;
    for (&pool, 0..) |*name, index| {
        name.* = if (index < built_ins.len) built_ins[index] else connection.Name.parse(try std.fmt.bufPrint(&text[index], "conn-{d}", .{index})).?;
    }
    const unknown = connection.Name.parse("absent").?;
    const counts = [_]usize{ 1, built_ins.len, connection.max_served };
    for (counts) |count| for (std.enums.values(Readiness)) |state| {
        var known: Readinesses = .{};
        for (pool[0..count]) |name| known.set(name, state);
        try std.testing.expectEqual(count, known.names().len);
        var caps = model_capability.capabilities(&known);
        for (pool[0..count]) |name| {
            try std.testing.expect(!passesThrough(name.slice(), &known));
            try std.testing.expectEqual(state, (try resolve(caps.slice(), name.slice(), null, null, null)).selected.readiness);
        }
        try std.testing.expect(passesThrough(unknown.slice(), &known));
        try std.testing.expectError(error.UnsupportedSelectionProvider, resolve(caps.slice(), unknown.slice(), null, null, null));
        try std.testing.expect(!passesThrough(null, &known));
    };
}
