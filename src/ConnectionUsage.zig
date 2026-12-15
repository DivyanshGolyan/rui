const std = @import("std");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const model_refusals = @import("model_refusals.zig");
const protocol = @import("protocol.zig");
const provider = @import("provider.zig");
const Guarded = @import("guarded.zig").Guarded;
const Self = @This();

pub const Window = protocol.UsageWindow;
pub const Reading = protocol.UsageReading;

fn any(reading: Reading) bool {
    return reading.primary != null or reading.secondary != null;
}

io: std.Io,
state: Guarded(State) = .init(.{}),

const State = struct {
    latest: connection_names.NameArray(Kept) = .{},
    refusals: model_refusals = .{},
};

const Kept = struct { reading: ?Reading = null, seen: i64 = 0, epoch: u64, account: provider.AccountEmail = .{}, observed: bool = false };

pub const Fact = protocol.UsageFact;

pub fn init(io: std.Io) Self {
    return .{ .io = io };
}

fn readingOf(observation: provider.AllowanceObservation) Reading {
    return .{ .observed_at = @intCast(@max(observation.observed_at, 0)), .primary = windowOf(observation.primary), .secondary = windowOf(observation.secondary) };
}

fn windowOf(window: provider.AllowanceWindow) ?Window {
    const used = switch (window.used) {
        .value => |value| value,
        .missing, .invalid => return null,
    };
    const minutes = switch (window.minutes) {
        .value => |value| value,
        .missing, .invalid => return null,
    };
    return .{ .used_percent = used, .minutes = minutes, .reset_at = switch (window.reset_at) {
        .value => |value| value,
        .missing, .invalid => null,
    } };
}

pub fn begin(self: *Self, name: connection.Name, epoch: u64) void {
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    if (state.latest.find(name)) |kept| if (kept.epoch == epoch) return;
    state.latest.set(name, .{ .epoch = epoch }) catch {};
}

pub fn nameAccount(self: *Self, name: connection.Name, epoch: u64, account: []const u8) void {
    const email = provider.AccountEmail.of(account);
    if (email.slice() == null) return;
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    var kept: Kept = state.latest.get(name) orelse .{ .epoch = epoch };
    if (kept.epoch != epoch) return;
    kept.account = email;
    state.latest.set(name, kept) catch {};
}

const Sample = struct { name: connection.Name, epoch: u64, seen: i64, reading: Reading };

const Observation = union(enum) { headers: provider.AllowanceObservation, device: Sample };

pub fn record(self: *Self, observation: Observation) void {
    const sample: Sample = switch (observation) {
        .headers => |h| .{ .name = h.provider, .epoch = h.epoch, .seen = h.seen, .reading = readingOf(h) },
        .device => |device| device,
    };
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    var kept: Kept = state.latest.get(sample.name) orelse if (any(sample.reading)) Kept{ .epoch = sample.epoch } else return;
    if (kept.epoch != sample.epoch) return;
    kept.observed = true;
    if (any(sample.reading) and (kept.reading == null or kept.seen <= sample.seen)) {
        kept.reading = sample.reading;
        kept.seen = sample.seen;
    }
    state.latest.set(sample.name, kept) catch {};
}

pub fn fact(self: *Self, name: connection.Name) Fact {
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    const kept = state.latest.get(name) orelse return .{};
    return .{ .reading = kept.reading, .account = if (kept.observed) kept.account.email else .{} };
}

pub const ModelEvidence = enum { served, refused };

pub fn noteModelOutcome(self: *Self, name: connection.Name, model: []const u8, epoch: u64, evidence: ModelEvidence) void {
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    const kept = state.latest.find(name) orelse return;
    if (kept.epoch != epoch) return;
    switch (evidence) {
        .served => state.refusals.succeed(name, model, epoch),
        .refused => state.refusals.observe(name, model, epoch),
    }
}

pub fn modelRefused(self: *Self, name: connection.Name, model: []const u8) bool {
    const state = self.state.lock(self.io);
    defer self.state.unlock(self.io);
    const kept = state.latest.get(name) orelse return false;
    return state.refusals.refused(name, model, kept.epoch);
}

fn observed(name: []const u8, at: i64, seen: i64, primary: provider.AllowanceWindow, secondary: provider.AllowanceWindow) provider.AllowanceObservation {
    return .{ .binding = std.mem.zeroes(@FieldType(provider.AllowanceObservation, "binding")), .provider = connection.Name.parse(name).?, .status = 200, .observed_at = at, .seen = seen, .primary = primary, .secondary = secondary };
}

test "CM-67 a connection's reading keeps the last readable windows and ignores a reply without numbers" {
    var usage: Self = .init(std.testing.io);
    const week: provider.AllowanceWindow = .{ .used = .{ .value = 25.5 }, .minutes = .{ .value = 10080 }, .reset_at = .{ .value = 1700000000 } };
    const bare: provider.AllowanceWindow = .{ .used = .{ .value = 3 }, .minutes = .invalid };
    const work = connection.Name.parse("work").?;
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    usage.record(.{ .headers = observed("work", 10, 10, bare, .{}) });
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    usage.record(.{ .headers = observed("work", 20, 20, week, bare) });
    const first = usage.fact(work).reading.?;
    try std.testing.expectEqual(@as(u64, 20), first.observed_at);
    try std.testing.expectEqual(@as(?Window, .{ .used_percent = 25.5, .minutes = 10080, .reset_at = 1700000000 }), first.primary);
    try std.testing.expectEqual(@as(?Window, null), first.secondary);
    usage.record(.{ .headers = observed("work", 30, 30, .{}, .{}) });
    try std.testing.expectEqual(@as(u64, 20), usage.fact(work).reading.?.observed_at);
    usage.record(.{ .headers = observed("work", 40, 40, .{}, .{ .used = .{ .value = 100 }, .minutes = .{ .value = 300 } }) });
    const later = usage.fact(work).reading.?;
    try std.testing.expectEqual(@as(u64, 40), later.observed_at);
    try std.testing.expectEqual(@as(?Window, null), later.primary);
    try std.testing.expectEqual(@as(?Window, .{ .used_percent = 100, .minutes = 300, .reset_at = null }), later.secondary);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(connection.Name.parse("codex").?).reading);
    usage.record(.{ .headers = observed("work", 20, 20, week, .{}) });
    try std.testing.expectEqual(@as(u64, 40), usage.fact(work).reading.?.observed_at);
    usage.record(.{ .device = .{ .name = work, .epoch = 0, .seen = 39, .reading = .{ .observed_at = 50, .primary = first.primary, .secondary = null } } });
    try std.testing.expectEqualDeep(later, usage.fact(work).reading.?);
    usage.record(.{ .device = .{ .name = work, .epoch = 0, .seen = 40, .reading = first } });
    try std.testing.expectEqual(@as(?Window, null), usage.fact(work).reading.?.secondary);
}

test "CM-71 a connection's reading belongs to its owner epoch: a new epoch drops it and an older epoch's late reply cannot restore it, even when the old owner returns" {
    var usage: Self = .init(std.testing.io);
    const week: provider.AllowanceWindow = .{ .used = .{ .value = 40 }, .minutes = .{ .value = 10080 }, .reset_at = .{ .value = 1700000000 } };
    const work = connection.Name.parse("work").?;
    var first = observed("work", 10, 10, week, .{});
    first.epoch = 1;
    usage.begin(work, 1);
    usage.record(.{ .headers = first });
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 1);
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 2);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    first.observed_at = 20;
    first.seen = 20;
    usage.record(.{ .headers = first });
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    var second = observed("work", 15, 5, week, .{});
    second.epoch = 2;
    usage.record(.{ .headers = second });
    try std.testing.expectEqual(@as(u64, 15), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 3);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    usage.record(.{ .headers = first });
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(connection.Name.parse("home").?).reading);
}

test "ACC-1 a connection's account and reading are one fact of its owner epoch: a new owner shows neither until its own observation, and a late observation from the old owner adds nothing" {
    var usage: Self = .init(std.testing.io);
    const week: provider.AllowanceWindow = .{ .used = .{ .value = 40 }, .minutes = .{ .value = 10080 } };
    const work = connection.Name.parse("work").?;
    try std.testing.expectEqualStrings("", usage.fact(work).account.slice());
    usage.begin(work, 1);
    usage.nameAccount(work, 1, "ada@example.com");
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    var ada = observed("work", 10, 10, week, .{});
    ada.epoch = 1;
    usage.record(.{ .headers = ada });
    try std.testing.expectEqualStrings("ada@example.com", usage.fact(work).account.slice());
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    var empty = observed("work", 12, 12, .{}, .{});
    empty.epoch = 1;
    usage.record(.{ .headers = empty });
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 2);
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    ada.seen = 30;
    usage.record(.{ .headers = ada });
    usage.nameAccount(work, 1, "ada@example.com");
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    usage.nameAccount(work, 2, "bob@example.com");
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    usage.record(.{ .device = .{ .name = work, .epoch = 2, .seen = 40, .reading = .{ .observed_at = 40, .primary = null, .secondary = null } } });
    const fact_b = usage.fact(work);
    try std.testing.expectEqualStrings("bob@example.com", fact_b.account.slice());
    try std.testing.expectEqual(@as(?Reading, null), fact_b.reading);
    usage.nameAccount(work, 2, "bob\"x@example.com");
    try std.testing.expectEqualStrings("bob@example.com", usage.fact(work).account.slice());
}

test "MRF-7 a refused model is read at the connection's latest begun epoch: a newer epoch ends it, a stale attempt cannot refuse under it, and a success clears it" {
    var usage: Self = .init(std.testing.io);
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.begin(work, 1);
    usage.begin(home, 1);
    usage.noteModelOutcome(work, "gpt-a", 1, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(home, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.begin(work, 2);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 1, .refused);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 2, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 1, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-b", 1, .refused);
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.noteModelOutcome(work, "gpt-b", 2, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(usage.modelRefused(work, "gpt-b"));
    usage.noteModelOutcome(work, "gpt-a", 1, .served);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 2, .served);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(usage.modelRefused(work, "gpt-b"));
    usage.noteModelOutcome(work, "gpt-a", 2, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.begin(work, 3);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.noteModelOutcome(work, "gpt-a", 2, .refused);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 3, .refused);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.noteModelOutcome(work, "gpt-a", 3, .served);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(connection.Name.parse("codex").?, "gpt-a"));
}
