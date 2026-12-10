const std = @import("std");
const session_id = @import("session_id.zig");
const store_id = @import("store_id.zig");

pub const Kind = enum { sqlite, mysql };

pub fn resolveKind(selector: []const u8, runtime_hint: ?[]const u8) Kind {
    return if (store_id.valid(selector) and runtime_hint != null) .mysql else .sqlite;
}

pub const Sources = struct {
    explicit: ?[]const u8,
    env_store: ?[]const u8,
    env_address: ?[]const u8,
    env_handle: ?[]const u8,
    home: ?[]const u8,
    saved: ?SavedStore = null,
};

pub const SavedStore = union(enum) { none, path: []const u8, failed: anyerror };

pub const Source = enum { option, inherited, saved, home };

pub const Step = union(enum) {
    load_saved,
    selected: struct {
        path: union(enum) { given: []const u8, home_default },
        source: Source,
        must_exist: bool,
    },
    refused: Refusal,
};

pub const Refusal = union(enum) { invalid_address, home_required, preferences: anyerror };

pub fn next(sources: Sources) Step {
    if (sources.explicit == null) {
        if (sources.env_store) |path| {
            const address = sources.env_address orelse return .{ .refused = .invalid_address };
            const handle = sources.env_handle orelse return .{ .refused = .invalid_address };
            if (path.len == 0 or handle.len == 0 or !session_id.valid(address)) return .{ .refused = .invalid_address };
        } else {
            if (sources.env_address != null or sources.env_handle != null) return .{ .refused = .invalid_address };
            if (sources.home == null) return .{ .refused = .home_required };
        }
    }
    return chosen(sources.explicit, sources.env_store, sources.saved);
}

pub fn chosen(explicit: ?[]const u8, env_store: ?[]const u8, saved: ?SavedStore) Step {
    if (explicit) |path| return .{ .selected = .{ .path = .{ .given = path }, .source = .option, .must_exist = false } };
    if (env_store) |path| return .{ .selected = .{ .path = .{ .given = path }, .source = .inherited, .must_exist = true } };
    switch (saved orelse return .load_saved) {
        .none => return .{ .selected = .{ .path = .home_default, .source = .home, .must_exist = false } },
        .path => |path| return .{ .selected = .{ .path = .{ .given = path }, .source = .saved, .must_exist = true } },
        .failed => |err| return .{ .refused = .{ .preferences = err } },
    }
}

pub const Requirement = struct {
    must_exist: bool,
    resource: ?[]const u8,
    operation: ?[]const u8,

    pub fn checksPath(self: Requirement) bool {
        return self.must_exist or !self.hostCommand() or !std.mem.eql(u8, self.operation orelse "", "status");
    }

    pub fn refuses(self: Requirement, err: anyerror) bool {
        return err != error.FileNotFound or self.must_exist or !self.hostCommand();
    }

    fn hostCommand(self: Requirement) bool {
        return std.mem.eql(u8, self.resource orelse "", "host");
    }
};

test "a Host command may name a Store that does not exist yet, and host status reads it unchecked, unless the Store must exist" {
    const Row = struct { requirement: Requirement, checks: bool, refuses_missing: bool };
    for ([_]Row{
        .{ .requirement = .{ .must_exist = false, .resource = "host", .operation = "status" }, .checks = false, .refuses_missing = false },
        .{ .requirement = .{ .must_exist = true, .resource = "host", .operation = "status" }, .checks = true, .refuses_missing = true },
        .{ .requirement = .{ .must_exist = false, .resource = "host", .operation = "start" }, .checks = true, .refuses_missing = false },
        .{ .requirement = .{ .must_exist = false, .resource = "host", .operation = "serve" }, .checks = true, .refuses_missing = false },
        .{ .requirement = .{ .must_exist = false, .resource = "host", .operation = "pause" }, .checks = true, .refuses_missing = false },
        .{ .requirement = .{ .must_exist = false, .resource = "host", .operation = null }, .checks = true, .refuses_missing = false },
        .{ .requirement = .{ .must_exist = true, .resource = "host", .operation = "start" }, .checks = true, .refuses_missing = true },
        .{ .requirement = .{ .must_exist = false, .resource = "session", .operation = "status" }, .checks = true, .refuses_missing = true },
        .{ .requirement = .{ .must_exist = false, .resource = "session", .operation = "list" }, .checks = true, .refuses_missing = true },
        .{ .requirement = .{ .must_exist = false, .resource = null, .operation = "status" }, .checks = true, .refuses_missing = true },
        .{ .requirement = .{ .must_exist = false, .resource = "hosts", .operation = "status" }, .checks = true, .refuses_missing = true },
    }) |row| {
        try std.testing.expectEqual(row.checks, row.requirement.checksPath());
        try std.testing.expectEqual(row.refuses_missing, row.requirement.refuses(error.FileNotFound));
        for ([_]anyerror{ error.AccessDenied, error.NotDir, error.InvalidStorePath }) |other| try std.testing.expect(row.requirement.refuses(other));
    }
}

test "Store target resolution retains path semantics without an explicit runtime hint" {
    for ([_][]const u8{ "/sqlite/store", "relative-store", "0123456789abcdef0123456789abcdeF", "", "0123456789abcdef0123456789abcdef" }) |selector| {
        try std.testing.expectEqual(.sqlite, resolveKind(selector, null));
    }
    for ([_][]const u8{ "/runtime", "relative", "" }) |hint| {
        try std.testing.expectEqual(.mysql, resolveKind("0123456789abcdef0123456789abcdef", hint));
        try std.testing.expectEqual(.sqlite, resolveKind("/sqlite/store", hint));
        try std.testing.expectEqual(.sqlite, resolveKind("0123456789abcdef0123456789abcdeF", hint));
    }
}

fn sourcesWith(overrides: anytype) Sources {
    var sources: Sources = .{ .explicit = null, .env_store = null, .env_address = null, .env_handle = null, .home = null };
    inline for (@typeInfo(@TypeOf(overrides)).@"struct".field_names) |name| @field(sources, name) = @field(overrides, name);
    return sources;
}

fn expectSelected(expected_path: ?[]const u8, expected_source: Source, expected_exists: bool, actual: Step) !void {
    switch (actual) {
        .selected => |selected| {
            try std.testing.expectEqual(expected_source, selected.source);
            try std.testing.expectEqual(expected_exists, selected.must_exist);
            switch (selected.path) {
                .given => |text| try std.testing.expectEqualStrings(expected_path orelse return error.ExpectedHomeDefault, text),
                .home_default => if (expected_path != null) return error.ExpectedGivenPath,
            }
        },
        else => return error.ExpectedSelection,
    }
}

fn expectRefusal(expected: std.meta.Tag(Refusal), actual: Step) !void {
    switch (actual) {
        .refused => |refused| try std.testing.expectEqual(expected, std.meta.activeTag(refused)),
        else => return error.ExpectedRefusal,
    }
}

fn expectLoadSaved(actual: Step) !void {
    if (std.meta.activeTag(actual) != .load_saved) return error.ExpectedLoadSaved;
}

fn checkRule(explicit: ?[]const u8, env_store: ?[]const u8, address: ?[]const u8, handle: ?[]const u8, home: ?[]const u8, saved: ?SavedStore) !void {
    const step = next(.{ .explicit = explicit, .env_store = env_store, .env_address = address, .env_handle = handle, .home = home, .saved = saved });
    if (explicit) |path| {
        try expectSelected(path, .option, false, step);
    } else if (env_store) |path| {
        const valid = path.len != 0 and address != null and std.mem.eql(u8, address.?, "k7m2qx") and handle != null and handle.?.len != 0;
        if (valid) {
            try expectSelected(path, .inherited, true, step);
        } else {
            try expectRefusal(.invalid_address, step);
        }
    } else if (address != null or handle != null) {
        try expectRefusal(.invalid_address, step);
    } else if (home == null) {
        try expectRefusal(.home_required, step);
    } else if (saved == null) {
        try expectLoadSaved(step);
    } else {
        switch (saved.?) {
            .none => try expectSelected(null, .home, false, step),
            .path => |path| try expectSelected(path, .saved, true, step),
            .failed => try expectRefusal(.preferences, step),
        }
    }
}

test "CLI-25 an invocation selects one Store by a fixed order" {
    try expectSelected("/opt/s", .option, false, next(sourcesWith(.{ .explicit = "/opt/s", .home = "/h" })));
    try expectSelected("/opt/s", .option, false, next(sourcesWith(.{ .explicit = "/opt/s", .env_store = "/inh", .env_address = "k7m2qx", .env_handle = "h", .home = "/h", .saved = SavedStore{ .path = "/saved" } })));
    try expectSelected("/opt/s", .option, false, next(sourcesWith(.{ .explicit = "/opt/s", .env_store = "/inh", .env_handle = "h" })));
    try expectSelected("", .option, false, next(sourcesWith(.{ .explicit = "", .home = "/h" })));
    try expectSelected("/inh", .inherited, true, next(sourcesWith(.{ .env_store = "/inh", .env_address = "k7m2qx", .env_handle = "h", .home = "/h" })));
    try expectSelected("/inh", .inherited, true, next(sourcesWith(.{ .env_store = "/inh", .env_address = "k7m2qx", .env_handle = "h" })));
    try expectSelected("/saved", .saved, true, next(sourcesWith(.{ .home = "/h", .saved = SavedStore{ .path = "/saved" } })));
    try expectSelected(null, .home, false, next(sourcesWith(.{ .home = "/h", .saved = SavedStore.none })));

    try expectLoadSaved(next(sourcesWith(.{ .home = "/h" })));
    try expectLoadSaved(next(sourcesWith(.{ .home = "/h", .env_address = null, .env_handle = null })));

    try std.testing.expectEqual(error.AccessDenied, next(sourcesWith(.{ .home = "/h", .saved = SavedStore{ .failed = error.AccessDenied } })).refused.preferences);
    try std.testing.expectEqual(error.InvalidPreferences, next(sourcesWith(.{ .home = "/h", .saved = SavedStore{ .failed = error.InvalidPreferences } })).refused.preferences);
    try expectSelected("/opt/s", .option, false, next(sourcesWith(.{ .explicit = "/opt/s", .home = "/h", .saved = SavedStore{ .failed = error.AccessDenied } })));

    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "/inh", .env_address = "k7m2qx", .env_handle = "", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "", .env_address = "k7m2qx", .env_handle = "h", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "/inh", .env_address = "K7M2QX", .env_handle = "h", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "/inh", .env_address = "v948e", .env_handle = "h", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "/inh", .env_handle = "h", .home = "/h", .saved = SavedStore{ .path = "/saved" } })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_store = "/inh", .env_address = "k7m2qx", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_address = "k7m2qx", .env_handle = "h", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_handle = "h", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_address = "k7m2qx", .home = "/h" })));
    try expectRefusal(.invalid_address, next(sourcesWith(.{ .env_address = "k7m2qx" })));
    try expectSelected("/inh", .inherited, true, next(sourcesWith(.{ .env_store = "/inh", .env_address = "k7m2qx", .env_handle = "h" })));
    try expectRefusal(.home_required, next(sourcesWith(.{})));

    const paths = [_]?[]const u8{ null, "/opt/s" };
    const env_stores = [_]?[]const u8{ null, "", "/inh" };
    const addresses = [_]?[]const u8{ null, "k7m2qx", "bad" };
    const handles = [_]?[]const u8{ null, "", "h" };
    const homes = [_]?[]const u8{ null, "/h" };
    const saved_states = [_]?SavedStore{ null, SavedStore.none, SavedStore{ .path = "/saved" }, SavedStore{ .failed = error.AccessDenied } };
    for (paths) |explicit| for (env_stores) |env_store| for (addresses) |address| for (handles) |handle| for (homes) |home| for (saved_states) |saved| {
        try checkRule(explicit, env_store, address, handle, home, saved);
    };
}

test "an unchecked choice takes the option, then the inherited Store, then the saved Store, then the home default" {
    try expectSelected("/opt/s", .option, false, chosen("/opt/s", "/inh", SavedStore{ .path = "/saved" }));
    try expectSelected("/opt/s", .option, false, chosen("/opt/s", null, SavedStore{ .failed = error.AccessDenied }));
    try expectSelected("", .option, false, chosen("", "/inh", null));
    try expectSelected("/inh", .inherited, true, chosen(null, "/inh", SavedStore{ .path = "/saved" }));
    try expectSelected("/inh", .inherited, true, chosen(null, "/inh", SavedStore{ .failed = error.AccessDenied }));
    try expectSelected("", .inherited, true, chosen(null, "", null));
    try expectLoadSaved(chosen(null, null, null));
    try expectSelected("/saved", .saved, true, chosen(null, null, SavedStore{ .path = "/saved" }));
    try expectSelected(null, .home, false, chosen(null, null, SavedStore.none));
    try std.testing.expectEqual(error.InvalidPreferences, chosen(null, null, SavedStore{ .failed = error.InvalidPreferences }).refused.preferences);
}
