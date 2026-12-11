const std = @import("std");
const connection = @import("connection.zig");
const Availability = @import("model_observation.zig").Availability;
const Observation = @import("model_observation.zig").Observation;
const model_list = @import("model_list.zig");

pub const Request = union(enum) {
    explicit: connection.Name,
    inherited_or_preset: connection.Name,
    lookup: struct {
        saved: ?connection.Name,
        candidates: []const Availability,
    },
};

pub const Failure = enum {
    pending,
    ambiguous,
    unavailable,
    saved_unavailable,
    refused,

    pub fn reason(self: Failure) []const u8 {
        return switch (self) {
            .pending => "Model availability is refreshing. Call list_models with the model and no refresh until it finishes, then retry",
            .ambiguous => "Multiple connections serve this model. Call list_models with the model and ask the user which connection to use",
            .unavailable => "No connection has confirmed this model. Call list_models with the model and ask the user how to proceed",
            .saved_unavailable => "The selected connection no longer confirms this model. Call list_models with the model and refresh:true, then poll without refresh until it finishes. Ask the user before switching connections",
            .refused => "this connection refused the model. Sign in again or successfully use this model on the same connection in another Session, then check list_models. Ask the user before switching connections",
        };
    }
};

pub const Transition = union(enum) {
    start: struct { remember: ?connection.Name },
    fail: struct { kind: Failure, refresh: ?Refresh = null },
};

const Refresh = struct {
    names: [connection.max_served]connection.Name = undefined,
    count: usize = 0,

    fn append(self: *Refresh, name: connection.Name) void {
        self.names[self.count] = name;
        self.count += 1;
    }

    pub fn connections(self: *const Refresh) []const connection.Name {
        return self.names[0..self.count];
    }
};

pub fn transition(request: Request, model: []const u8, refusals: anytype) Transition {
    switch (request) {
        .explicit => |name| return admit(name, model, refusals, name),
        .inherited_or_preset => |name| return admit(name, model, refusals, null),
        .lookup => |lookup| {
            if (lookup.saved) |saved| {
                if (refusals.modelRefused(saved, model)) return .{ .fail = .{ .kind = .refused } };
                for (lookup.candidates) |candidate| {
                    if (!candidate.connection.eql(saved)) continue;
                    switch (candidate.refresh) {
                        .unknown => {
                            var refresh: Refresh = .{};
                            refresh.append(saved);
                            return .{ .fail = .{ .kind = .pending, .refresh = refresh } };
                        },
                        .pending => return .{ .fail = .{ .kind = .pending } },
                        else => {},
                    }
                    if (candidate.confirmed() or candidate.catalogued()) {
                        return .{ .start = .{ .remember = saved } };
                    }
                }
                return .{ .fail = .{ .kind = .saved_unavailable } };
            }
            var refresh: Refresh = .{};
            var pending = false;
            var selected: ?connection.Name = null;
            var multiple = false;
            var catalogued: ?connection.Name = null;
            var catalogued_multiple = false;
            for (lookup.candidates) |candidate| {
                switch (candidate.refresh) {
                    .unknown => refresh.append(candidate.connection),
                    .pending => pending = true,
                    else => if (candidate.confirmed()) {
                        if (selected == null) selected = candidate.connection else multiple = true;
                    } else if (candidate.catalogued()) {
                        if (catalogued == null) catalogued = candidate.connection else catalogued_multiple = true;
                    },
                }
            }
            if (refresh.count != 0) return .{ .fail = .{ .kind = .pending, .refresh = refresh } };
            if (pending) return .{ .fail = .{ .kind = .pending } };
            if (multiple) return .{ .fail = .{ .kind = .ambiguous } };
            if (selected) |name| return admit(name, model, refusals, name);
            if (catalogued_multiple) return .{ .fail = .{ .kind = .ambiguous } };
            const name = catalogued orelse return .{ .fail = .{ .kind = .unavailable } };
            return admit(name, model, refusals, name);
        },
    }
}

fn admit(name: connection.Name, model: []const u8, refusals: anytype, remember: ?connection.Name) Transition {
    if (refusals.modelRefused(name, model)) return .{ .fail = .{ .kind = .refused } };
    return .{ .start = .{ .remember = remember } };
}

const TestRefusals = struct {
    refused: ?connection.Name = null,

    fn modelRefused(self: @This(), name: connection.Name, model: []const u8) bool {
        return if (self.refused) |refused|
            refused.eql(name) and std.mem.eql(u8, model, "test-model")
        else
            false;
    }
};

test "child selection checks direct routes and remembers only the explicit choice" {
    const name = connection.Name.parse("alpha").?;
    const other = connection.Name.parse("beta").?;
    const model = "test-model";
    const explicit: Request = .{ .explicit = name };
    const inherited_or_preset: Request = .{ .inherited_or_preset = name };
    try std.testing.expect(transition(explicit, model, TestRefusals{}).start.remember.?.eql(name));
    try std.testing.expectEqual(null, transition(inherited_or_preset, model, TestRefusals{}).start.remember);
    for ([_]Request{ explicit, inherited_or_preset }) |request| {
        try std.testing.expectEqual(Failure.refused, transition(request, model, TestRefusals{ .refused = name }).fail.kind);
        try std.testing.expect(transition(request, model, TestRefusals{ .refused = other }) == .start);
        try std.testing.expect(transition(request, "other-model", TestRefusals{ .refused = name }) == .start);
    }
}

test "child selection gives the saved connection precedence across model observations" {
    const saved = connection.Name.parse("alpha").?;
    const other = connection.Name.parse("beta").?;
    const model = "test-model";
    const rows = [_]Availability{
        .{ .connection = saved, .source = .live, .refresh = .unknown, .listed = true },
        .{ .connection = saved, .source = .live, .refresh = .pending, .listed = true },
        .{ .connection = saved, .source = .live, .refresh = .succeeded, .listed = true },
        .{ .connection = saved, .source = .live, .refresh = .{ .failed = .no_answer }, .listed = true },
        .{ .connection = saved, .source = .catalog, .refresh = .unlisted, .listed = true },
        .{ .connection = saved, .source = .catalog, .refresh = .unlisted },
        .{ .connection = saved, .source = null, .refresh = .superseded },
        .{ .connection = saved, .source = .live, .refresh = .succeeded, .listed = true, .refused = true },
        .{ .connection = saved, .source = .catalog_fallback, .refresh = .{ .failed = .no_answer }, .listed = true },
        .{ .connection = saved, .source = .catalog_fallback, .refresh = .{ .failed = .no_answer }, .listed = true, .refused = true },
    };
    const expected = [_]?Failure{ .pending, .pending, null, .saved_unavailable, null, .saved_unavailable, .saved_unavailable, .saved_unavailable, null, .saved_unavailable };
    for (rows, expected) |row, failure| {
        const candidates = [_]Availability{
            .{ .connection = other, .source = .live, .refresh = .succeeded, .listed = true },
            row,
        };
        const request: Request = .{ .lookup = .{ .saved = saved, .candidates = &candidates } };
        const refused = transition(request, model, TestRefusals{ .refused = saved });
        try std.testing.expectEqual(Failure.refused, refused.fail.kind);
        try std.testing.expectEqual(null, refused.fail.refresh);
        const result = transition(request, model, TestRefusals{});
        if (failure) |reason| {
            try std.testing.expectEqual(reason, result.fail.kind);
            if (row.refresh == .unknown) {
                try std.testing.expectEqualSlices(connection.Name, &.{saved}, result.fail.refresh.?.connections());
            } else {
                try std.testing.expectEqual(null, result.fail.refresh);
            }
        } else {
            try std.testing.expect(result.start.remember.?.eql(saved));
        }
    }
    var unrelated: Availability = .{ .connection = other, .source = .catalog, .refresh = .unknown };
    const missing: Request = .{ .lookup = .{ .saved = saved, .candidates = &.{unrelated} } };
    const result = transition(missing, model, TestRefusals{});
    try std.testing.expectEqual(Failure.saved_unavailable, result.fail.kind);
    try std.testing.expectEqual(null, result.fail.refresh);
    const refused = transition(missing, model, TestRefusals{ .refused = saved });
    try std.testing.expectEqual(Failure.refused, refused.fail.kind);
    try std.testing.expectEqual(null, refused.fail.refresh);
    const known = rows[2];
    try std.testing.expect(transition(.{ .lookup = .{ .saved = saved, .candidates = &.{ known, unrelated } } }, model, TestRefusals{}).start.remember.?.eql(saved));
    unrelated.refresh = .pending;
    try std.testing.expect(transition(.{ .lookup = .{ .saved = saved, .candidates = &.{ known, unrelated } } }, model, TestRefusals{}).start.remember.?.eql(saved));
}

test "child selection without a saved choice refreshes unknown connections then prefers one live confirmation" {
    const first = connection.Name.parse("alpha").?;
    const second = connection.Name.parse("beta").?;
    const third = connection.Name.parse("gamma").?;
    const model = "test-model";
    const refusals: TestRefusals = .{};
    var candidates = [_]Availability{
        .{ .connection = first, .source = .live, .refresh = .pending, .listed = true },
        .{ .connection = second, .source = .live, .refresh = .unknown, .listed = true },
        .{ .connection = third, .source = .catalog, .refresh = .unknown, .listed = true },
    };
    const request: Request = .{ .lookup = .{ .saved = null, .candidates = &candidates } };
    const refreshing = transition(request, model, refusals);
    try std.testing.expectEqual(Failure.pending, refreshing.fail.kind);
    try std.testing.expectEqualSlices(connection.Name, &.{ second, third }, refreshing.fail.refresh.?.connections());
    candidates[1].refresh = .succeeded;
    candidates[2].refresh = .unlisted;
    const pending = transition(request, model, refusals);
    try std.testing.expectEqual(Failure.pending, pending.fail.kind);
    try std.testing.expectEqual(null, pending.fail.refresh);
    candidates[0].refresh = .succeeded;
    try std.testing.expectEqual(Failure.ambiguous, transition(request, model, refusals).fail.kind);
    candidates[0].refused = true;
    try std.testing.expect(transition(request, model, refusals).start.remember.?.eql(second));
    try std.testing.expectEqual(Failure.refused, transition(request, model, TestRefusals{ .refused = second }).fail.kind);
    candidates[1].refresh = .{ .failed = .no_answer };
    try std.testing.expect(transition(request, model, refusals).start.remember.?.eql(third));
    candidates[2].refused = true;
    try std.testing.expectEqual(Failure.unavailable, transition(request, model, refusals).fail.kind);
    try std.testing.expectEqual(Failure.unavailable, transition(.{ .lookup = .{ .saved = null, .candidates = &.{} } }, model, refusals).fail.kind);
}

test "child selection without a live model list starts on the one connection whose catalog lists the model once refreshes settle" {
    const first = connection.Name.parse("alpha").?;
    const second = connection.Name.parse("beta").?;
    const model = "test-model";
    const refusals: TestRefusals = .{};
    const no_list = [_]Availability{
        .{ .connection = first, .source = .catalog, .refresh = .unknown, .listed = true },
        .{ .connection = second, .source = .catalog, .refresh = .unknown, .listed = true },
    };
    const refreshing = transition(.{ .lookup = .{ .saved = null, .candidates = &no_list } }, model, refusals);
    try std.testing.expectEqual(Failure.pending, refreshing.fail.kind);
    try std.testing.expectEqualSlices(connection.Name, &.{ first, second }, refreshing.fail.refresh.?.connections());
    const Settled = struct { source: model_list.Source, refresh: Observation };
    for ([_]Settled{
        .{ .source = .catalog, .refresh = .unlisted },
        .{ .source = .catalog_fallback, .refresh = .{ .failed = .no_answer } },
    }) |settled| {
        var catalogued = no_list;
        for (&catalogued) |*row| {
            row.source = settled.source;
            row.refresh = settled.refresh;
        }
        const request: Request = .{ .lookup = .{ .saved = null, .candidates = &catalogued } };
        try std.testing.expectEqual(Failure.ambiguous, transition(request, model, refusals).fail.kind);
        catalogued[1].listed = false;
        try std.testing.expect(transition(request, model, refusals).start.remember.?.eql(first));
        try std.testing.expectEqual(Failure.refused, transition(request, model, TestRefusals{ .refused = first }).fail.kind);
        catalogued[1] = .{ .connection = second, .source = .live, .refresh = .succeeded, .listed = true };
        try std.testing.expect(transition(request, model, refusals).start.remember.?.eql(second));
    }
}
