const std = @import("std");
const connection = @import("connection.zig");
const ModelLists = @import("ModelLists.zig");

pub const Decision = union(enum) {
    selected: connection.Name,
    ambiguous,
    pending,
    unavailable,
    selected_unavailable: connection.Name,
};

pub const Route = struct {
    connection: connection.Name,
    model: []const u8,
    origin: Origin,

    pub const Origin = enum { explicit, saved, discovered, inherited_or_preset };
};

pub const Admission = union(enum) {
    refused,
    accepted: struct { remember: bool },
};

pub fn admit(route: Route, refusals: anytype) Admission {
    if (refusals.modelRefused(route.connection, route.model)) return .refused;
    return .{ .accepted = .{ .remember = route.origin != .inherited_or_preset } };
}

test "every resolved child route checks refusal before deciding whether to remember" {
    const TestRefusals = struct {
        refused: bool,
        fn modelRefused(self: @This(), name: connection.Name, model: []const u8) bool {
            return self.refused and name.eql(connection.Name.parse("codex").?) and std.mem.eql(u8, model, "gpt-6-luna");
        }
    };
    for (std.enums.values(Route.Origin)) |origin| {
        const route: Route = .{ .connection = connection.Name.parse("codex").?, .model = "gpt-6-luna", .origin = origin };
        try std.testing.expect(admit(route, TestRefusals{ .refused = true }) == .refused);
        const accepted = admit(route, TestRefusals{ .refused = false });
        try std.testing.expectEqual(origin != .inherited_or_preset, accepted.accepted.remember);
        const other: Route = .{ .connection = connection.Name.parse("openai").?, .model = route.model, .origin = origin };
        try std.testing.expect(admit(other, TestRefusals{ .refused = true }) == .accepted);
    }
}

pub fn needsInitialRefresh(saved: ?connection.Name, candidates: []const ModelLists.Availability) bool {
    for (candidates) |candidate| {
        if (saved) |name| if (!candidate.connection.eql(name)) continue;
        if (candidate.refresh == .unknown) return true;
    }
    return false;
}

pub fn decide(saved: ?connection.Name, candidates: []const ModelLists.Availability) Decision {
    if (saved) |selection| {
        for (candidates) |candidate| {
            if (!candidate.connection.eql(selection)) continue;
            if (candidate.refresh == .pending) return .pending;
            if (candidate.confirmed() or (candidate.source == .catalog and candidate.listed and !candidate.refused)) return .{ .selected = selection };
        }
        return .{ .selected_unavailable = selection };
    }
    var only: ?connection.Name = null;
    var multiple = false;
    for (candidates) |candidate| {
        if (candidate.refresh == .pending) return .pending;
        if (!candidate.confirmed()) continue;
        if (only != null) multiple = true else only = candidate.connection;
    }
    if (multiple) return .ambiguous;
    return if (only) |name| .{ .selected = name } else .unavailable;
}

test "model selection reuses a valid choice and never silently switches an unavailable one" {
    const a = connection.Name.parse("alpha").?;
    const b = connection.Name.parse("beta").?;
    const rows = [_]ModelLists.Availability{
        .{ .connection = a, .source = .live, .refresh = .succeeded, .listed = true },
        .{ .connection = b, .source = .live, .refresh = .succeeded, .listed = true },
    };
    try std.testing.expect(decide(null, &rows) == .ambiguous);
    try std.testing.expect(decide(a, &rows).selected.eql(a));
    var unrelated_unknown = rows;
    unrelated_unknown[1].refresh = .unknown;
    try std.testing.expect(!needsInitialRefresh(a, &unrelated_unknown));
    try std.testing.expect(decide(a, &unrelated_unknown).selected.eql(a));
    var stale = rows;
    stale[0].refresh = .{ .failed = .no_answer };
    try std.testing.expect(!needsInitialRefresh(a, &stale));
    try std.testing.expect(decide(a, &stale).selected_unavailable.eql(a));
    stale[0].refresh = .pending;
    try std.testing.expect(decide(a, &stale) == .pending);
    stale[0].refresh = .succeeded;
    try std.testing.expect(decide(a, &stale).selected.eql(a));
    var refused = rows;
    refused[0].refused = true;
    try std.testing.expect(decide(a, &refused).selected_unavailable.eql(a));
    try std.testing.expect(decide(null, &refused).selected.eql(b));
    refused[1].refresh = .pending;
    try std.testing.expect(decide(null, &refused) == .pending);
    try std.testing.expect(decide(b, &refused) == .pending);
    refused[1].refresh = .succeeded;
    refused[1].source = .catalog;
    refused[1].refresh = .unlisted;
    try std.testing.expect(decide(b, &refused).selected.eql(b));
    try std.testing.expect(decide(null, &refused) == .unavailable);
    refused[1].listed = false;
    try std.testing.expect(decide(null, &refused) == .unavailable);
}

test "model selection requests refresh only for unknown observations" {
    const name = connection.Name.parse("alpha").?;
    var row: ModelLists.Availability = .{ .connection = name, .source = .live, .refresh = .succeeded, .listed = true };
    try std.testing.expect(!needsInitialRefresh(null, &.{row}));
    row.refresh = .unknown;
    try std.testing.expect(needsInitialRefresh(null, &.{row}));
    row.refresh = .pending;
    try std.testing.expect(!needsInitialRefresh(null, &.{row}));
    try std.testing.expect(decide(null, &.{row}) == .pending);
    row.refresh = .succeeded;
    row.refused = true;
    try std.testing.expect(!needsInitialRefresh(null, &.{row}));
    try std.testing.expect(decide(null, &.{row}) == .unavailable);
}
