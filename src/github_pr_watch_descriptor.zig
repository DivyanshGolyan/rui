const std = @import("std");

pub const max_login_bytes = 39;

pub fn validLogin(s: []const u8) bool {
    if (s.len == 0 or s.len > max_login_bytes or !std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    var previous_hyphen = false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        if (c == '-' and previous_hyphen) return false;
        previous_hyphen = c == '-';
    }
    return true;
}

test "PRW-41 account validation rejects invalid logins" {
    for ([_][]const u8{ "", "-bad", "bad-", "_bad", "bad_", "a--b", "a/b" }) |login| try std.testing.expect(!validLogin(login));
    try std.testing.expect(validLogin("octocat"));
    try std.testing.expect(validLogin("alice_acme"));
}
