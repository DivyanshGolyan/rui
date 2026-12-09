const std = @import("std");

pub const minimum_intake: usize = 10;
pub const ordinary_exchange_descriptors: usize = @import("protocol.zig").max_request_contents + 2;

/// The most running calls, at least one, whose descriptors fit under `limit` beside `reserve`, the descriptors the Host holds whatever runs (Store, listener, every client at full intake, lines).
pub fn fitCalls(reserve: usize, limit: usize) !usize {
    const room = std.math.sub(usize, limit, reserve) catch return error.DescriptorCapacityInsufficient;
    if (!callsFit(1, room)) return error.DescriptorCapacityInsufficient;
    // Every call holds at least five descriptors, so `room` bounds the answer.
    var low: usize = 1;
    var high: usize = room;
    while (low < high) {
        const middle = low + (high - low + 1) / 2;
        if (callsFit(middle, room)) low = middle else high = middle - 1;
    }
    return low;
}

fn callsFit(calls: usize, room: usize) bool {
    const descriptors = callDescriptors(calls) catch return false;
    return descriptors <= room;
}

/// The descriptors `calls` running calls may hold at once.
pub fn callDescriptors(calls: usize) !usize {
    return (try executionPopulation(calls)).maximum;
}

pub const Requirement = struct {
    inherited: usize,
    fixed_host: usize,
    clients: usize,
    execution: usize,
    authentication: usize,
    self_wake: usize,
    lines: usize,
    total: usize,
};

const ExecutionPopulation = struct {
    model_full: usize,
    bash_full: usize,
    model_preparation: usize,
    bash_preparation: usize,
    cleanup: usize,
    bash_spawn: usize,
    maximum: usize,
};

pub const Transport = union(enum) {
    none,
    requests,
    requests_and_model_list,
    listings: usize,
};

pub fn calculate(
    inherited: usize,
    calls: usize,
    line_capacity: usize,
    ordinary_exchanges: usize,
    control_exchanges: usize,
    transport: Transport,
    authentication_configured: bool,
    os_tag: std.Target.Os.Tag,
) !Requirement {
    const store_lease: usize = 2;
    // SQLite's four, and the Syncer's own read-only WAL descriptor.
    const sqlite: usize = 5;
    const listener: usize = 1;
    const bash_ready_set: usize = 1;
    var fixed_host = try add(store_lease, sqlite);
    fixed_host = try add(fixed_host, listener);
    fixed_host = try add(fixed_host, bash_ready_set);
    const transport_wake: usize = if (transport == .none)
        0
    else switch (os_tag) {
        .linux => 1,
        .macos => 2,
        else => return error.UnsupportedDescriptorPlatform,
    };
    fixed_host = try add(fixed_host, transport_wake);
    const model_list: usize = switch (transport) {
        .none, .requests => 0,
        .requests_and_model_list => 1,
        .listings => |lists| try add(1, lists),
    };
    fixed_host = try add(fixed_host, model_list);

    const ordinary_clients = try multiply(ordinary_exchanges, ordinary_exchange_descriptors);
    const clients = try add(ordinary_clients, control_exchanges);

    const execution = (try executionPopulation(calls)).maximum;

    const authentication: usize = if (!authentication_configured)
        0
    else switch (os_tag) {
        .linux => 6,
        .macos => 7,
        else => return error.UnsupportedDescriptorPlatform,
    };

    const self_wake: usize = 2;
    const lines: usize = line_capacity;
    var total = try add(inherited, fixed_host);
    total = try add(total, clients);
    total = try add(total, execution);
    total = try add(total, authentication);
    total = try add(total, self_wake);
    total = try add(total, lines);
    return .{
        .inherited = inherited,
        .fixed_host = fixed_host,
        .clients = clients,
        .execution = execution,
        .authentication = authentication,
        .self_wake = self_wake,
        .lines = lines,
        .total = total,
    };
}

fn executionPopulation(calls: usize) !ExecutionPopulation {
    std.debug.assert(calls != 0);
    const model_slot = try add(1, try add(2, 1));
    // Two output pipes, three capture files and the leader's exit watch.
    const bash_slot = try add(3, 3);
    const occupied_slot = @max(model_slot, bash_slot);
    const other_slots = try multiply(calls - 1, occupied_slot);
    const model_full = try multiply(calls, model_slot);
    const bash_full = try multiply(calls, bash_slot);
    const model_preparation = try add(other_slots, 3);
    const bash_preparation = try add(other_slots, 6);
    const cleanup = try add(other_slots, 4);
    const bash_spawn = try add(other_slots, 10);
    return .{
        .model_full = model_full,
        .bash_full = bash_full,
        .model_preparation = model_preparation,
        .bash_preparation = bash_preparation,
        .cleanup = cleanup,
        .bash_spawn = bash_spawn,
        .maximum = @max(
            @max(model_full, bash_full),
            @max(@max(model_preparation, bash_preparation), @max(cleanup, bash_spawn)),
        ),
    };
}

/// What the Host holds besides its running calls, and the descriptors other owners (MCP servers) add to execution.
pub const Needs = struct {
    inherited: usize,
    line_capacity: usize,
    ordinary_exchanges: usize,
    control_exchanges: usize,
    transport: Transport,
    authentication_configured: bool,
    os_tag: std.Target.Os.Tag,
    extra_execution: usize = 0,

    pub fn requirement(needs: Needs, calls: usize) !Requirement {
        var result = try calculate(needs.inherited, calls, needs.line_capacity, needs.ordinary_exchanges, needs.control_exchanges, needs.transport, needs.authentication_configured, needs.os_tag);
        result.execution = try add(result.execution, needs.extra_execution);
        result.total = try add(result.total, needs.extra_execution);
        return result;
    }
};

/// How many calls the Host runs under its descriptor soft limit, and what that many need; or, when not even one
/// call fits, what one call needs. A test ceiling (0 holds every call) lowers the calls but never below the
/// descriptors one call needs.
pub const Plan = union(enum) {
    serving: struct { calls: usize, requirement: Requirement },
    short: Requirement,
};

pub fn plan(needs: Needs, soft_limit: usize, call_ceiling: ?usize) !Plan {
    const one = try needs.requirement(1);
    const fitted = fitCalls(one.total - try callDescriptors(1), soft_limit) catch return .{ .short = one };
    const calls = if (call_ceiling) |ceiling| @min(ceiling, fitted) else fitted;
    return .{ .serving = .{ .calls = calls, .requirement = try needs.requirement(@max(calls, 1)) } };
}

test "the Host runs the most calls that fit, a test ceiling lowers them, and a limit below one call is short" {
    const needs: Needs = .{ .inherited = 3, .line_capacity = 32, .ordinary_exchanges = 10, .control_exchanges = 3, .transport = .requests, .authentication_configured = false, .os_tag = .linux, .extra_execution = 7 };
    const one = try needs.requirement(1);
    const bare = try calculate(3, 1, 32, 10, 3, .requests, false, .linux);
    try std.testing.expectEqual(bare.execution + 7, one.execution);
    try std.testing.expectEqual(bare.total + 7, one.total);
    const reserve = one.total - try callDescriptors(1);
    const ten = (try needs.requirement(10)).total;
    const Row = struct { limit: usize, ceiling: ?usize, calls: ?usize };
    for ([_]Row{
        .{ .limit = one.total - 1, .ceiling = null, .calls = null },
        .{ .limit = one.total - 1, .ceiling = 0, .calls = null },
        .{ .limit = 0, .ceiling = null, .calls = null },
        .{ .limit = one.total, .ceiling = null, .calls = 1 },
        .{ .limit = one.total, .ceiling = 5, .calls = 1 },
        .{ .limit = one.total, .ceiling = 0, .calls = 0 },
        .{ .limit = ten, .ceiling = null, .calls = 10 },
        .{ .limit = ten + 1, .ceiling = null, .calls = try fitCalls(reserve, ten + 1) },
        .{ .limit = ten, .ceiling = 4, .calls = 4 },
        .{ .limit = ten, .ceiling = 0, .calls = 0 },
        .{ .limit = ten, .ceiling = 50, .calls = 10 },
    }) |row| switch (try plan(needs, row.limit, row.ceiling)) {
        .short => |short| {
            try std.testing.expectEqual(null, row.calls);
            try std.testing.expectEqual(one, short);
        },
        .serving => |serving| {
            try std.testing.expectEqual(row.calls.?, serving.calls);
            try std.testing.expectEqual(try needs.requirement(@max(serving.calls, 1)), serving.requirement);
            try std.testing.expect(serving.requirement.total <= row.limit);
        },
    };
}

pub fn validate(requirement: usize, soft_limit: ?usize) !void {
    if (soft_limit) |limit| {
        if (requirement > limit) return error.DescriptorCapacityInsufficient;
    }
}

fn add(left: usize, right: usize) !usize {
    return std.math.add(usize, left, right) catch error.DescriptorRequirementOverflow;
}

fn multiply(left: usize, right: usize) !usize {
    return std.math.mul(usize, left, right) catch error.DescriptorRequirementOverflow;
}

test "requirement uses simultaneous owner populations rather than summing exclusive maxima" {
    const linux = try calculate(3, 2, 32, 10, 2, .requests, false, .linux);
    try std.testing.expectEqual(@as(usize, 3), linux.inherited);
    try std.testing.expectEqual(@as(usize, 10), linux.fixed_host);
    try std.testing.expectEqual(@as(usize, 82), linux.clients);
    try std.testing.expectEqual(@as(usize, 16), linux.execution);
    try std.testing.expectEqual(@as(usize, 0), linux.authentication);
    try std.testing.expectEqual(@as(usize, 2), linux.self_wake);
    try std.testing.expectEqual(@as(usize, 32), linux.lines);
    try std.testing.expectEqual(@as(usize, 145), linux.total);

    const managed = try calculate(3, 2, 32, 10, 2, .requests, true, .linux);
    try std.testing.expectEqual(@as(usize, 6), managed.authentication);
    try std.testing.expectEqual(@as(usize, 151), managed.total);

    const listing = try calculate(3, 2, 32, 10, 2, .requests_and_model_list, false, .linux);
    try std.testing.expectEqual(@as(usize, 11), listing.fixed_host);
    try std.testing.expectEqual(@as(usize, 146), listing.total);

    const without_transport = try calculate(3, 2, 32, 10, 2, .none, false, .linux);
    try std.testing.expectEqual(@as(usize, 9), without_transport.fixed_host);
    try std.testing.expectEqual(@as(usize, 144), without_transport.total);

    const macos = try calculate(3, 2, 32, 10, 2, .requests, true, .macos);
    try std.testing.expectEqual(@as(usize, 11), macos.fixed_host);
    try std.testing.expectEqual(@as(usize, 7), macos.authentication);
    try std.testing.expectEqual(@as(usize, 153), macos.total);
}

test "reserve is the same for every call count at least one" {
    const one = try calculate(3, 1, 32, 10, 2, .requests_and_model_list, true, .linux);
    const reserve = one.total - try callDescriptors(1);
    for ([_]usize{ 2, 7, 100 }) |calls| {
        const requirement = try calculate(3, calls, 32, 10, 2, .requests_and_model_list, true, .linux);
        try std.testing.expectEqual(reserve, requirement.total - try callDescriptors(calls));
    }
}

test "execution population compares exclusive steady and shared transition overlaps" {
    const population = try executionPopulation(2);
    try std.testing.expectEqual(@as(usize, 8), population.model_full);
    try std.testing.expectEqual(@as(usize, 12), population.bash_full);
    try std.testing.expectEqual(@as(usize, 9), population.model_preparation);
    try std.testing.expectEqual(@as(usize, 12), population.bash_preparation);
    try std.testing.expectEqual(@as(usize, 10), population.cleanup);
    try std.testing.expectEqual(@as(usize, 16), population.bash_spawn);
    try std.testing.expectEqual(@as(usize, 16), population.maximum);
}

test "requirement arithmetic rejects overflow" {
    try std.testing.expectError(
        error.DescriptorRequirementOverflow,
        calculate(3, std.math.maxInt(usize), 32, 10, 2, .requests, true, .linux),
    );
}

test "finite descriptor limits reject below and accept exact or above" {
    try std.testing.expectError(error.DescriptorCapacityInsufficient, validate(70, 69));
    try validate(70, 70);
    try validate(70, 71);
    try validate(70, null);
}

test "running calls are the most whose descriptors fit beside the reserve" {
    const one = try callDescriptors(1);
    try std.testing.expectEqual(@as(usize, 1), try fitCalls(600, 600 + one));
    try std.testing.expectError(error.DescriptorCapacityInsufficient, fitCalls(600, 600 + one - 1));
    try std.testing.expectError(error.DescriptorCapacityInsufficient, fitCalls(600, 599));
    var previous: usize = 0;
    for (0..2 * (try callDescriptors(100))) |room| {
        const fitted = fitCalls(600, 600 + room) catch {
            try std.testing.expect(one > room);
            continue;
        };
        try std.testing.expect(fitted >= previous);
        previous = fitted;
        try std.testing.expect(try callDescriptors(fitted) <= room);
        try std.testing.expect(try callDescriptors(fitted + 1) > room);
    }
    try std.testing.expect(previous >= 100);
}

test "catalog discovery reserves its sockets beyond model capacity" {
    for ([_]usize{ 1, 100 }) |capacity| {
        for ([_]std.Target.Os.Tag{ .linux, .macos }) |os_tag| {
            const requests = try calculate(3, capacity, 32, 10, 2, .requests, false, os_tag);
            const catalog = try calculate(3, capacity, 32, 10, 2, .{ .listings = 0 }, false, os_tag);
            try std.testing.expectEqual(requests.fixed_host + 1, catalog.fixed_host);
            for ([_]usize{ 1, 2 }) |lists| {
                const listings = try calculate(3, capacity, 32, 10, 2, .{ .listings = lists }, false, os_tag);
                try std.testing.expectEqual(requests.fixed_host + 1 + lists, listings.fixed_host);
                try std.testing.expectEqual(requests.execution, listings.execution);
            }
        }
    }
}

test "default managed Host budgets all creating-Message contents at a typical Linux limit" {
    const requirement = try calculate(3, 100, 32, 100, 3, .{ .listings = 0 }, true, .linux);
    try std.testing.expectEqual(@as(usize, 1461), requirement.total);
    const reserve = requirement.total - try callDescriptors(100);
    try std.testing.expectEqual(@as(usize, 27), try fitCalls(reserve, 1024));
}
