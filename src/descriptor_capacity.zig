const std = @import("std");

pub const minimum_intake: usize = 10;
pub const ordinary_exchange_descriptors: usize = @import("protocol.zig").max_request_contents + 2;

/// Descriptors one running call holds: the larger of a model call (request file, two response files, a socket share) and a Bash call (two pipes, three capture files).
pub const per_call: usize = 5;
/// Extra descriptors while one call changes shape: a Bash spawn holds 10 for a moment instead of 5.
pub const transition: usize = 5;

/// The most running calls, up to `wanted`, that fit under `soft_limit` beside `reserve`, the descriptors the Host holds whatever runs (Store, listener, every client at full intake, lines).
pub fn fitCalls(wanted: usize, reserve: usize, soft_limit: ?usize) !usize {
    if (wanted == 0) return 0;
    const limit = soft_limit orelse return wanted;
    const room = std.math.sub(usize, limit, try add(reserve, transition)) catch return error.DescriptorCapacityInsufficient;
    const fit = @min(wanted, room / per_call);
    if (fit == 0) return error.DescriptorCapacityInsufficient;
    return fit;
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
    active_capacity: usize,
    line_capacity: usize,
    ordinary_exchanges: usize,
    control_exchanges: usize,
    transport: Transport,
    authentication_configured: bool,
    os_tag: std.Target.Os.Tag,
) !Requirement {
    const store_lease: usize = 2;
    const sqlite: usize = 4;
    const listener: usize = 1;
    var fixed_host = try add(store_lease, sqlite);
    fixed_host = try add(fixed_host, listener);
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
        .requests_and_model_list => @intFromBool(active_capacity != 0),
        .listings => |lists| try add(1, lists),
    };
    fixed_host = try add(fixed_host, model_list);

    const ordinary_clients = try multiply(ordinary_exchanges, ordinary_exchange_descriptors);
    const clients = try add(ordinary_clients, control_exchanges);

    const execution = (try executionPopulation(active_capacity)).maximum;

    const authentication: usize = if (!authentication_configured or active_capacity == 0)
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

fn executionPopulation(active_capacity: usize) !ExecutionPopulation {
    if (active_capacity == 0) return .{
        .model_full = 0,
        .bash_full = 0,
        .model_preparation = 0,
        .bash_preparation = 0,
        .cleanup = 0,
        .bash_spawn = 0,
        .maximum = 0,
    };
    const model_slot = try add(1, try add(2, 1));
    const bash_slot = try add(2, 3);
    const occupied_slot = @max(model_slot, bash_slot);
    const other_slots = try multiply(active_capacity - 1, occupied_slot);
    const model_full = try multiply(active_capacity, model_slot);
    const bash_full = try multiply(active_capacity, bash_slot);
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
    try std.testing.expectEqual(@as(usize, 8), linux.fixed_host);
    try std.testing.expectEqual(@as(usize, 62), linux.clients);
    try std.testing.expectEqual(@as(usize, 15), linux.execution);
    try std.testing.expectEqual(@as(usize, 0), linux.authentication);
    try std.testing.expectEqual(@as(usize, 2), linux.self_wake);
    try std.testing.expectEqual(@as(usize, 32), linux.lines);
    try std.testing.expectEqual(@as(usize, 122), linux.total);

    const managed = try calculate(3, 2, 32, 10, 2, .requests, true, .linux);
    try std.testing.expectEqual(@as(usize, 6), managed.authentication);
    try std.testing.expectEqual(@as(usize, 128), managed.total);

    const listing = try calculate(3, 2, 32, 10, 2, .requests_and_model_list, false, .linux);
    try std.testing.expectEqual(@as(usize, 9), listing.fixed_host);
    try std.testing.expectEqual(@as(usize, 123), listing.total);

    const without_transport = try calculate(3, 2, 32, 10, 2, .none, false, .linux);
    try std.testing.expectEqual(@as(usize, 7), without_transport.fixed_host);
    try std.testing.expectEqual(@as(usize, 121), without_transport.total);

    const macos = try calculate(3, 2, 32, 10, 2, .requests, true, .macos);
    try std.testing.expectEqual(@as(usize, 9), macos.fixed_host);
    try std.testing.expectEqual(@as(usize, 7), macos.authentication);
    try std.testing.expectEqual(@as(usize, 130), macos.total);
}

test "zero execution capacity has no unreachable preparation or spawn population" {
    const requirement = try calculate(3, 0, 32, 10, 2, .none, true, .linux);
    try std.testing.expectEqual(@as(usize, 0), requirement.execution);
    try std.testing.expectEqual(@as(usize, 0), requirement.authentication);
    try std.testing.expectEqual(@as(usize, 106), requirement.total);
    const listing = try calculate(3, 0, 32, 10, 2, .requests_and_model_list, true, .linux);
    try std.testing.expectEqual((try calculate(3, 0, 32, 10, 2, .requests, true, .linux)).fixed_host, listing.fixed_host);
}

test "execution population compares exclusive steady and shared transition overlaps" {
    const population = try executionPopulation(2);
    try std.testing.expectEqual(@as(usize, 8), population.model_full);
    try std.testing.expectEqual(@as(usize, 10), population.bash_full);
    try std.testing.expectEqual(@as(usize, 8), population.model_preparation);
    try std.testing.expectEqual(@as(usize, 11), population.bash_preparation);
    try std.testing.expectEqual(@as(usize, 9), population.cleanup);
    try std.testing.expectEqual(@as(usize, 15), population.bash_spawn);
    try std.testing.expectEqual(@as(usize, 15), population.maximum);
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

test "running calls shrink to fit the limit beside the reserve" {
    try std.testing.expectEqual(@as(usize, 100), try fitCalls(100, 600, null));
    try std.testing.expectEqual(@as(usize, 100), try fitCalls(100, 600, 600 + transition + 100 * per_call));
    try std.testing.expectEqual(@as(usize, 99), try fitCalls(100, 600, 600 + transition + 100 * per_call - 1));
    try std.testing.expectEqual(@as(usize, 1), try fitCalls(100, 600, 600 + transition + per_call));
    try std.testing.expectError(error.DescriptorCapacityInsufficient, fitCalls(100, 600, 600 + transition + per_call - 1));
    try std.testing.expectError(error.DescriptorCapacityInsufficient, fitCalls(100, 600, 300));
    try std.testing.expectEqual(@as(usize, 0), try fitCalls(0, 600, 300));
}

test "call descriptors are per call times calls plus one transition" {
    try std.testing.expectEqual(@as(usize, 0), try callDescriptors(0));
    for ([_]usize{ 1, 2, 100, 1000 }) |calls| try std.testing.expectEqual(per_call * calls + transition, try callDescriptors(calls));
}

test "catalog discovery reserves its sockets beyond model capacity including zero" {
    for ([_]usize{ 0, 1, 100 }) |capacity| {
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
    try std.testing.expectEqual(@as(usize, 1160), requirement.total);
    const reserve = requirement.total - try callDescriptors(100);
    try std.testing.expectEqual(@as(usize, 72), try fitCalls(100, reserve, 1024));
}
