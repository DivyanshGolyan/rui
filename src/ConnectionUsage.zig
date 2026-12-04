const std = @import("std");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const model_refusals = @import("model_refusals.zig");
const protocol = @import("protocol.zig");
const provider = @import("provider.zig");
const Self = @This();

pub const Window = protocol.UsageWindow;
pub const Reading = protocol.UsageReading;

fn any(reading: Reading) bool {
    return reading.primary != null or reading.secondary != null;
}

io: std.Io,
mutex: std.Io.Mutex = .init,
latest: connection_names.NameArray(Kept) = .{},
// Refusals share this mutex because a refusal is read against the epoch `latest` holds.
refusals: model_refusals = .{},

// `account` is named when the epoch's request starts but is shown only once `observed`: an observation of that epoch
// arrived, so a request that fails before its response head never confirms its account.
const Kept = struct { reading: ?Reading = null, seen: i64 = 0, epoch: u64, account: provider.AccountEmail = .{}, observed: bool = false };

/// A connection's reading and the account it was read for, taken together so neither is shown beside the other's peer.
pub const Fact = protocol.UsageFact;

pub fn init(io: std.Io) Self {
    return .{ .io = io };
}

pub fn readingOf(observation: provider.AllowanceObservation) Reading {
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
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.latest.find(name)) |kept| if (kept.epoch == epoch) return;
    self.latest.set(name, .{ .epoch = epoch }) catch {};
}

/// The epoch's owner names the account once, when its request starts; it is shown after the epoch's first observation.
/// A name under any other epoch adds nothing.
pub fn nameAccount(self: *Self, name: connection.Name, epoch: u64, account: []const u8) void {
    const email = provider.AccountEmail.of(account);
    if (email.slice() == null) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var kept: Kept = self.latest.get(name) orelse .{ .epoch = epoch };
    if (kept.epoch != epoch) return;
    kept.account = email;
    self.latest.set(name, kept) catch {};
}

pub fn record(self: *Self, observation: provider.AllowanceObservation) void {
    const reading = readingOf(observation);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var kept: Kept = self.latest.get(observation.provider) orelse if (any(reading)) Kept{ .epoch = observation.epoch } else return;
    if (kept.epoch != observation.epoch) return;
    kept.observed = true;
    if (any(reading) and (kept.reading == null or kept.seen <= observation.seen)) {
        kept.reading = reading;
        kept.seen = observation.seen;
    }
    self.latest.set(observation.provider, kept) catch {};
}

pub fn fact(self: *Self, name: connection.Name) Fact {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const kept = self.latest.get(name) orelse return .{};
    return .{ .reading = kept.reading, .account = if (kept.observed) kept.account.email else .{} };
}

// Keyed on the epoch the failed attempt was routed under. Only a refusal from the connection's current epoch is admitted,
// so a late reply from an older owner cannot overwrite a current refusal or inherit into a newer owner.
pub fn refuseModel(self: *Self, name: connection.Name, model: []const u8, epoch: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const kept = self.latest.find(name) orelse return;
    if (kept.epoch != epoch) return;
    self.refusals.observe(name, model, epoch);
}

// Admitted like refuseModel: a success from an epoch the connection has moved past cannot clear a current refusal.
pub fn succeedModel(self: *Self, name: connection.Name, model: []const u8, epoch: u64) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const kept = self.latest.find(name) orelse return;
    if (kept.epoch != epoch) return;
    self.refusals.succeed(name, model, epoch);
}

// The one read: a refusal holds only at the epoch the connection's latest turn began under.
pub fn modelRefused(self: *Self, name: connection.Name, model: []const u8) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const kept = self.latest.get(name) orelse return false;
    return self.refusals.refused(name, model, kept.epoch);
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
    usage.record(observed("work", 10, 10, bare, .{}));
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    usage.record(observed("work", 20, 20, week, bare));
    const first = usage.fact(work).reading.?;
    try std.testing.expectEqual(@as(u64, 20), first.observed_at);
    try std.testing.expectEqual(@as(?Window, .{ .used_percent = 25.5, .minutes = 10080, .reset_at = 1700000000 }), first.primary);
    try std.testing.expectEqual(@as(?Window, null), first.secondary);
    usage.record(observed("work", 30, 30, .{}, .{}));
    try std.testing.expectEqual(@as(u64, 20), usage.fact(work).reading.?.observed_at);
    usage.record(observed("work", 40, 40, .{}, .{ .used = .{ .value = 100 }, .minutes = .{ .value = 300 } }));
    const later = usage.fact(work).reading.?;
    try std.testing.expectEqual(@as(u64, 40), later.observed_at);
    try std.testing.expectEqual(@as(?Window, null), later.primary);
    try std.testing.expectEqual(@as(?Window, .{ .used_percent = 100, .minutes = 300, .reset_at = null }), later.secondary);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(connection.Name.parse("codex").?).reading);
    usage.record(observed("work", 20, 20, week, .{}));
    try std.testing.expectEqual(@as(u64, 40), usage.fact(work).reading.?.observed_at);
    usage.record(observed("work", 40, 40, week, .{}));
    try std.testing.expectEqual(@as(?Window, null), usage.fact(work).reading.?.secondary);
}

test "CM-71 a connection's reading belongs to its owner epoch: a new epoch drops it and an older epoch's late reply cannot restore it, even when the old owner returns" {
    var usage: Self = .init(std.testing.io);
    const week: provider.AllowanceWindow = .{ .used = .{ .value = 40 }, .minutes = .{ .value = 10080 }, .reset_at = .{ .value = 1700000000 } };
    const work = connection.Name.parse("work").?;
    var first = observed("work", 10, 10, week, .{});
    first.epoch = 1;
    usage.begin(work, 1);
    usage.record(first);
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 1);
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 2);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    first.observed_at = 20;
    first.seen = 20;
    usage.record(first);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    var second = observed("work", 15, 5, week, .{});
    second.epoch = 2;
    usage.record(second);
    try std.testing.expectEqual(@as(u64, 15), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 3);
    try std.testing.expectEqual(@as(?Reading, null), usage.fact(work).reading);
    usage.record(first);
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
    // A started request whose response head has not arrived (or never will) confirms no account.
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    var ada = observed("work", 10, 10, week, .{});
    ada.epoch = 1;
    usage.record(ada);
    try std.testing.expectEqualStrings("ada@example.com", usage.fact(work).account.slice());
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    // An observation without windows changes nothing.
    var empty = observed("work", 12, 12, .{}, .{});
    empty.epoch = 1;
    usage.record(empty);
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    usage.begin(work, 2);
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    // A late epoch-1 observation or name adds nothing to epoch 2.
    ada.seen = 30;
    usage.record(ada);
    usage.nameAccount(work, 1, "ada@example.com");
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    usage.nameAccount(work, 2, "bob@example.com");
    try std.testing.expectEqualDeep(Fact{}, usage.fact(work));
    // The epoch's own observation confirms the account even when it carries no readable windows.
    var bob = observed("work", 40, 40, .{}, .{});
    bob.epoch = 2;
    usage.record(bob);
    const fact_b = usage.fact(work);
    try std.testing.expectEqualStrings("bob@example.com", fact_b.account.slice());
    try std.testing.expectEqual(@as(?Reading, null), fact_b.reading);
    // An email the wire cannot carry plainly is never kept.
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
    usage.refuseModel(work, "gpt-a", 1);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(home, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.begin(work, 2);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.refuseModel(work, "gpt-a", 1);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.refuseModel(work, "gpt-a", 2);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    // A stale refusal after a current one must not overwrite it, nor refuse another model.
    usage.refuseModel(work, "gpt-a", 1);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.refuseModel(work, "gpt-b", 1);
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.refuseModel(work, "gpt-b", 2);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(usage.modelRefused(work, "gpt-b"));
    // A stale success from epoch 1 cannot clear the refusal observed at the current epoch 2.
    usage.succeedModel(work, "gpt-a", 1);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.succeedModel(work, "gpt-a", 2);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(usage.modelRefused(work, "gpt-b"));
    usage.refuseModel(work, "gpt-a", 2);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.begin(work, 3);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(work, "gpt-b"));
    usage.refuseModel(work, "gpt-a", 2);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    usage.refuseModel(work, "gpt-a", 3);
    try std.testing.expect(usage.modelRefused(work, "gpt-a"));
    usage.succeedModel(work, "gpt-a", 3);
    try std.testing.expect(!usage.modelRefused(work, "gpt-a"));
    try std.testing.expect(!usage.modelRefused(connection.Name.parse("codex").?, "gpt-a"));
}
