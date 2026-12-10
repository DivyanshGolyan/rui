const std = @import("std");
const excerpt = @import("excerpt.zig");
const record_bytes = @import("input_parts.zig").Record.byte_length;

pub const label = "output";

pub const Footer = union(enum) {
    path: []const u8,
    not_retained,

    pub fn offered(live_path: ?[]const u8) Footer {
        return if (live_path) |path| .{ .path = path } else .not_retained;
    }

    pub fn retained(self: Footer) excerpt.Retained {
        return .{ .label = label, .path = switch (self) {
            .path => |path| path,
            .not_retained => null,
        } };
    }

    fn length(self: Footer) excerpt.FooterError!usize {
        var buffer: [excerpt.footer_max]u8 = undefined;
        return (try excerpt.footer(&.{self.retained()}, true, &buffer)).len;
    }
};

pub const Reservation = struct {
    run_len: usize,
    amount: u64,
    footer: Footer,

    pub fn first(run_len: usize, footer: Footer) excerpt.FooterError!Reservation {
        const footer_len = @max(try footer.length(), excerpt.not_retained.len);
        return .{ .run_len = run_len, .amount = run_len + footer_len + record_bytes, .footer = footer };
    }

    pub fn answered(self: Reservation, granted: bool, spill_alive: bool) Answer {
        if (!granted) return .{ .fallback = self.run_len + excerpt.not_retained.len + record_bytes };
        return .{ .write = switch (self.footer) {
            .path => if (spill_alive) self.footer else .not_retained,
            .not_retained => .not_retained,
        } };
    }
};

pub const Answer = union(enum) {
    write: Footer,
    fallback: u64,
};

test "the footer reservation advertises a live spill only while the credit covers its path footer" {
    const path = "/scratch/mcp-output-1-1";
    const path_footer = "\nFull output: " ++ path ++ "\n";
    const short_path = "/s";
    const long_path: [excerpt.max_path_bytes + 1]u8 = @splat('p');
    const fallback = 100 + excerpt.not_retained.len + record_bytes;
    const Want = union(enum) { write: Footer, fallback: u64, refused: excerpt.FooterError };
    const Row = struct { run_len: usize, offered: ?[]const u8, granted: bool, spill_alive: bool, amount: u64, want: Want };
    const rows = [_]Row{
        .{ .run_len = 100, .offered = path, .granted = true, .spill_alive = true, .amount = 100 + path_footer.len + record_bytes, .want = .{ .write = .{ .path = path } } },
        .{ .run_len = 100, .offered = path, .granted = true, .spill_alive = false, .amount = 100 + path_footer.len + record_bytes, .want = .{ .write = .not_retained } },
        .{ .run_len = 100, .offered = path, .granted = false, .spill_alive = true, .amount = 100 + path_footer.len + record_bytes, .want = .{ .fallback = fallback } },
        .{ .run_len = 100, .offered = path, .granted = false, .spill_alive = false, .amount = 100 + path_footer.len + record_bytes, .want = .{ .fallback = fallback } },
        .{ .run_len = 100, .offered = null, .granted = true, .spill_alive = true, .amount = fallback, .want = .{ .write = .not_retained } },
        .{ .run_len = 100, .offered = null, .granted = true, .spill_alive = false, .amount = fallback, .want = .{ .write = .not_retained } },
        .{ .run_len = 100, .offered = null, .granted = false, .spill_alive = false, .amount = fallback, .want = .{ .fallback = fallback } },
        .{ .run_len = 100, .offered = short_path, .granted = true, .spill_alive = true, .amount = fallback, .want = .{ .write = .{ .path = short_path } } },
        .{ .run_len = 0, .offered = path, .granted = false, .spill_alive = true, .amount = path_footer.len + record_bytes, .want = .{ .fallback = excerpt.not_retained.len + record_bytes } },
        .{ .run_len = 0, .offered = &long_path, .granted = true, .spill_alive = true, .amount = 0, .want = .{ .refused = error.RetainedPathTooLong } },
    };
    for (rows) |row| {
        const reservation = Reservation.first(row.run_len, .offered(row.offered)) catch |err| {
            try std.testing.expectEqual(Want{ .refused = err }, row.want);
            continue;
        };
        try std.testing.expectEqual(row.amount, reservation.amount);
        switch (row.want) {
            .refused => return error.TestExpectedRefusal,
            .fallback => |amount| try std.testing.expectEqual(Answer{ .fallback = amount }, reservation.answered(row.granted, row.spill_alive)),
            .write => |footer| {
                const answer = reservation.answered(row.granted, row.spill_alive);
                try std.testing.expect(answer == .write);
                try std.testing.expectEqualDeep(footer, answer.write);
            },
        }
    }
}

test "a footer names the output label and its path only when advertised" {
    try std.testing.expectEqualDeep(excerpt.Retained{ .label = "output", .path = "/s/a" }, Footer.retained(.{ .path = "/s/a" }));
    try std.testing.expectEqualDeep(excerpt.Retained{ .label = "output", .path = null }, Footer.retained(.not_retained));
}
