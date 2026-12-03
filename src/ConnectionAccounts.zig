//! Each served connection's signed-in account, as named by the credential its latest request or usage read used.
//! A connection that signs in as another account shows the new account from its next request; nothing here reads a
//! credential file.
const std = @import("std");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const protocol = @import("protocol.zig");
const Self = @This();

pub const Email = protocol.AccountEmail;

io: std.Io,
mutex: std.Io.Mutex = .init,
latest: connection_names.NameArray(Email) = .{},

pub fn init(io: std.Io) Self {
    return .{ .io = io };
}

/// An email the wire cannot carry plainly, or none (a token that names none), forgets the previous account rather than
/// keeping a name that may be stale.
pub fn observe(self: *Self, name: connection.Name, email: []const u8) void {
    var kept: Email = .{};
    if (protocol.plainAccount(email)) kept.set(email) catch unreachable;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.latest.set(name, kept) catch {};
}

pub fn get(self: *Self, name: connection.Name) ?Email {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const kept = self.latest.get(name) orelse return null;
    return if (kept.slice().len == 0) null else kept;
}

test "ACC-1 a connection names the account its latest credential use named, and only its own" {
    var accounts: Self = .init(std.testing.io);
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    try std.testing.expect(accounts.get(work) == null);
    accounts.observe(work, "a@example.com");
    accounts.observe(home, "b@example.com");
    try std.testing.expectEqualStrings("a@example.com", accounts.get(work).?.slice());
    accounts.observe(work, "c@example.com");
    try std.testing.expectEqualStrings("c@example.com", accounts.get(work).?.slice());
    try std.testing.expectEqualStrings("b@example.com", accounts.get(home).?.slice());
    accounts.observe(work, "");
    try std.testing.expect(accounts.get(work) == null);
    accounts.observe(home, "quoted\"name@example.com");
    try std.testing.expect(accounts.get(home) == null);
}
