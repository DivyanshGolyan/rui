const std = @import("std");
const core = @import("sign_in.zig");
const Failure = core.Failure;
const Input = core.Input;

pub const Connection = enum { saved, uncertain, failed, failed_uncleaned };
pub const Host = enum { failed, pending, active };
pub const Facts = struct { connection: ?Connection, default_failed: bool, host: Host, saved: bool };

pub const Landing = struct {
    input: Input,
    keep_connection: bool,
    issue: ?[]const u8,

    pub fn of(facts: Facts) Landing {
        const keep = if (facts.connection) |connection| switch (connection) {
            .saved => true,
            .uncertain => return .{ .input = .pending, .keep_connection = true, .issue = "Settings publication unconfirmed. Recheck before using this connection." },
            .failed => return .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = "Connection not saved. Edit the fields and retry." },
            .failed_uncleaned => return .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = "Connection not saved. Private key cleanup unconfirmed; exiting Rui prints its path." },
        } else false;
        return switch (facts.host) {
            .failed => .{ .input = if (facts.saved or keep) .pending else .{ .failed = Failure.hostDown(facts.default_failed) }, .keep_connection = keep, .issue = null },
            .pending => .{ .input = .pending, .keep_connection = keep, .issue = null },
            .active => .{ .input = .connected, .keep_connection = keep, .issue = null },
        };
    }
};

test "a published sign-in keeps a saved or unconfirmed connection, fails on an unsaved one, and connects only an active Host" {
    const uncertain = "Settings publication unconfirmed. Recheck before using this connection.";
    const unsaved = "Connection not saved. Edit the fields and retry.";
    const uncleaned = "Connection not saved. Private key cleanup unconfirmed; exiting Rui prints its path.";
    const Row = struct { facts: Facts, want: Landing };
    const rows = [_]Row{
        .{ .facts = .{ .connection = null, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .connected, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .active, .saved = true }, .want = .{ .input = .connected, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .connected, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = false, .host = .pending, .saved = false }, .want = .{ .input = .pending, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = true, .host = .pending, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = false, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .host }, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .defaults_and_host }, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .failed, .saved = true }, .want = .{ .input = .pending, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = false, .host = .failed, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = .uncertain, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = uncertain } },
        .{ .facts = .{ .connection = .uncertain, .default_failed = true, .host = .failed, .saved = true }, .want = .{ .input = .pending, .keep_connection = true, .issue = uncertain } },
        .{ .facts = .{ .connection = .failed, .default_failed = false, .host = .active, .saved = true }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = unsaved } },
        .{ .facts = .{ .connection = .failed, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = unsaved } },
        .{ .facts = .{ .connection = .failed_uncleaned, .default_failed = false, .host = .pending, .saved = false }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = uncleaned } },
    };
    for (rows) |row| {
        const landing = Landing.of(row.facts);
        try std.testing.expectEqual(row.want.input, landing.input);
        try std.testing.expectEqual(row.want.keep_connection, landing.keep_connection);
        if (row.want.issue) |words| try std.testing.expectEqualStrings(words, landing.issue.?) else try std.testing.expectEqual(null, landing.issue);
    }
}
