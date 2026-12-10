const std = @import("std");

pub const Failure = error{ InvalidSslCertFile, InvalidSslCertDir, TrustUnavailable };

pub const Probe = enum { load_file, readable_file, hashed_directory, directory_list };

pub const Step = union(enum) {
    next,
    trusted,
    refused: Failure,
};

pub const Need = union(enum) {
    required: Failure,
    first_that_loads,
};

pub const Source = struct {
    probe: Probe,
    path: [:0]const u8,
    need: Need,

    pub fn after(self: Source, loaded: bool) Step {
        return switch (self.need) {
            .required => |failure| if (loaded) .next else .{ .refused = failure },
            .first_that_loads => if (loaded) .trusted else .next,
        };
    }
};

pub const Variables = struct { ssl_cert_file: ?[:0]const u8, ssl_cert_dir: ?[:0]const u8 };

pub fn System(comptime directories: []const [:0]const u8, comptime bundles: []const [:0]const u8) type {
    return struct {
        pub const Order = struct {
            sources: [@max(2, directories.len + bundles.len)]Source,
            count: usize,
            exhausted: ?Failure,

            pub fn listed(self: *const Order) []const Source {
                return self.sources[0..self.count];
            }

            fn with(self: Order, source: Source) Order {
                var grown = self;
                grown.sources[grown.count] = source;
                grown.count += 1;
                return grown;
            }
        };

        pub fn order(variables: Variables, hashed_directories: bool) Order {
            const empty: Order = .{ .sources = undefined, .count = 0, .exhausted = null };
            const file = named(variables.ssl_cert_file);
            const dirs = named(variables.ssl_cert_dir);
            if (file != null or dirs != null) {
                var chosen = empty;
                if (file) |path| chosen = chosen.with(.{ .probe = .load_file, .path = path, .need = .{ .required = error.InvalidSslCertFile } });
                if (dirs) |list| chosen = chosen.with(.{ .probe = .directory_list, .path = list, .need = .{ .required = error.InvalidSslCertDir } });
                return chosen;
            }
            var probed = empty;
            probed.exhausted = error.TrustUnavailable;
            if (hashed_directories) for (directories) |path| {
                probed = probed.with(.{ .probe = .hashed_directory, .path = path, .need = .first_that_loads });
            };
            for (bundles) |path| probed = probed.with(.{ .probe = .readable_file, .path = path, .need = .first_that_loads });
            return probed;
        }

        fn named(value: ?[:0]const u8) ?[:0]const u8 {
            const set = value orelse return null;
            return if (set.len == 0) null else set;
        }
    };
}

const TestSystem = System(&.{"/dir"}, &.{ "/one.pem", "/two.pem" });

test "set SSL_CERT_FILE and SSL_CERT_DIR replace the system probe and are each required; else hashed directories, where the platform has them, come before the bundles and the first that loads wins" {
    const file: Source = .{ .probe = .load_file, .path = "/ca.pem", .need = .{ .required = error.InvalidSslCertFile } };
    const dirs: Source = .{ .probe = .directory_list, .path = "/a:/b", .need = .{ .required = error.InvalidSslCertDir } };
    const directory: Source = .{ .probe = .hashed_directory, .path = "/dir", .need = .first_that_loads };
    const one: Source = .{ .probe = .readable_file, .path = "/one.pem", .need = .first_that_loads };
    const two: Source = .{ .probe = .readable_file, .path = "/two.pem", .need = .first_that_loads };
    const Row = struct { variables: Variables, hashed: bool, sources: []const Source, exhausted: ?Failure };
    const rows = [_]Row{
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = null }, .hashed = true, .sources = &.{file}, .exhausted = null },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = "/a:/b" }, .hashed = true, .sources = &.{dirs}, .exhausted = null },
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = "/a:/b" }, .hashed = false, .sources = &.{ file, dirs }, .exhausted = null },
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = "" }, .hashed = true, .sources = &.{file}, .exhausted = null },
        .{ .variables = .{ .ssl_cert_file = "", .ssl_cert_dir = "/a:/b" }, .hashed = true, .sources = &.{dirs}, .exhausted = null },
        .{ .variables = .{ .ssl_cert_file = "", .ssl_cert_dir = "" }, .hashed = true, .sources = &.{ directory, one, two }, .exhausted = error.TrustUnavailable },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = null }, .hashed = true, .sources = &.{ directory, one, two }, .exhausted = error.TrustUnavailable },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = null }, .hashed = false, .sources = &.{ one, two }, .exhausted = error.TrustUnavailable },
    };
    for (rows) |row| {
        const got = TestSystem.order(row.variables, row.hashed);
        try std.testing.expectEqual(row.exhausted, got.exhausted);
        try std.testing.expectEqual(row.sources.len, got.listed().len);
        for (row.sources, got.listed()) |want, source| {
            try std.testing.expectEqual(want.probe, source.probe);
            try std.testing.expectEqualStrings(want.path, source.path);
            try std.testing.expectEqual(want.need, source.need);
        }
    }
}

test "a required source refuses trust with its own failure when it does not load; a probed one ends the probe when it loads" {
    const Row = struct { need: Need, loaded: bool, want: Step };
    const rows = [_]Row{
        .{ .need = .{ .required = error.InvalidSslCertFile }, .loaded = true, .want = .next },
        .{ .need = .{ .required = error.InvalidSslCertFile }, .loaded = false, .want = .{ .refused = error.InvalidSslCertFile } },
        .{ .need = .{ .required = error.InvalidSslCertDir }, .loaded = false, .want = .{ .refused = error.InvalidSslCertDir } },
        .{ .need = .first_that_loads, .loaded = true, .want = .trusted },
        .{ .need = .first_that_loads, .loaded = false, .want = .next },
    };
    for (rows) |row| {
        const source: Source = .{ .probe = .load_file, .path = "/ca.pem", .need = row.need };
        try std.testing.expectEqual(row.want, source.after(row.loaded));
    }
}
