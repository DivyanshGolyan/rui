const std = @import("std");

pub const Failure = error{ InvalidSslCertFile, InvalidSslCertDir, TrustUnavailable };

pub const Step = union(enum) {
    next,
    trusted,
    refused: Failure,
};

pub const Source = union(enum) {
    ssl_cert_file: [:0]const u8,
    ssl_cert_dir: [:0]const u8,
    hashed_directory: [:0]const u8,
    bundle: [:0]const u8,

    pub fn after(self: Source, loaded: bool) Step {
        return switch (self) {
            .ssl_cert_file => if (loaded) .next else .{ .refused = error.InvalidSslCertFile },
            .ssl_cert_dir => if (loaded) .next else .{ .refused = error.InvalidSslCertDir },
            .hashed_directory, .bundle => if (loaded) .trusted else .next,
        };
    }
};

pub const Variables = struct { ssl_cert_file: ?[:0]const u8, ssl_cert_dir: ?[:0]const u8 };

fn Listed(comptime capacity: usize) type {
    return struct {
        sources: [capacity]Source = undefined,
        count: usize = 0,

        fn with(self: @This(), source: Source) @This() {
            var grown = self;
            grown.sources[grown.count] = source;
            grown.count += 1;
            return grown;
        }
    };
}

pub fn System(comptime directories: []const [:0]const u8, comptime bundles: []const [:0]const u8) type {
    return struct {
        pub const Order = union(enum) {
            variables: Listed(2),
            probe: Listed(directories.len + bundles.len),

            pub fn listed(self: *const Order) []const Source {
                return switch (self.*) {
                    inline else => |*list| list.sources[0..list.count],
                };
            }

            pub fn exhausted(self: Order) Failure!void {
                return switch (self) {
                    .variables => {},
                    .probe => error.TrustUnavailable,
                };
            }
        };

        pub fn order(variables: Variables, hashed_directories: bool) Order {
            const file = named(variables.ssl_cert_file);
            const dirs = named(variables.ssl_cert_dir);
            if (file != null or dirs != null) {
                var chosen: Listed(2) = .{};
                if (file) |path| chosen = chosen.with(.{ .ssl_cert_file = path });
                if (dirs) |list| chosen = chosen.with(.{ .ssl_cert_dir = list });
                return .{ .variables = chosen };
            }
            var probed: Listed(directories.len + bundles.len) = .{};
            if (hashed_directories) for (directories) |path| {
                probed = probed.with(.{ .hashed_directory = path });
            };
            for (bundles) |path| probed = probed.with(.{ .bundle = path });
            return .{ .probe = probed };
        }

        fn named(value: ?[:0]const u8) ?[:0]const u8 {
            const set = value orelse return null;
            return if (set.len == 0) null else set;
        }
    };
}

const TestSystem = System(&.{"/dir"}, &.{ "/one.pem", "/two.pem" });

test "set SSL_CERT_FILE and SSL_CERT_DIR replace the system probe and are each required; else hashed directories, where the platform has them, come before the bundles and the first that loads wins" {
    const file: Source = .{ .ssl_cert_file = "/ca.pem" };
    const dirs: Source = .{ .ssl_cert_dir = "/a:/b" };
    const directory: Source = .{ .hashed_directory = "/dir" };
    const one: Source = .{ .bundle = "/one.pem" };
    const two: Source = .{ .bundle = "/two.pem" };
    const Row = struct { variables: Variables, hashed: bool, sources: []const Source, exhausted: Failure!void };
    const rows = [_]Row{
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = null }, .hashed = true, .sources = &.{file}, .exhausted = {} },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = "/a:/b" }, .hashed = true, .sources = &.{dirs}, .exhausted = {} },
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = "/a:/b" }, .hashed = false, .sources = &.{ file, dirs }, .exhausted = {} },
        .{ .variables = .{ .ssl_cert_file = "/ca.pem", .ssl_cert_dir = "" }, .hashed = true, .sources = &.{file}, .exhausted = {} },
        .{ .variables = .{ .ssl_cert_file = "", .ssl_cert_dir = "/a:/b" }, .hashed = true, .sources = &.{dirs}, .exhausted = {} },
        .{ .variables = .{ .ssl_cert_file = "", .ssl_cert_dir = "" }, .hashed = true, .sources = &.{ directory, one, two }, .exhausted = error.TrustUnavailable },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = null }, .hashed = true, .sources = &.{ directory, one, two }, .exhausted = error.TrustUnavailable },
        .{ .variables = .{ .ssl_cert_file = null, .ssl_cert_dir = null }, .hashed = false, .sources = &.{ one, two }, .exhausted = error.TrustUnavailable },
    };
    for (rows) |row| {
        const got = TestSystem.order(row.variables, row.hashed);
        try std.testing.expectEqual(row.exhausted, got.exhausted());
        try std.testing.expectEqual(row.sources.len, got.listed().len);
        for (row.sources, got.listed()) |want, source| {
            try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(source));
            const want_path = switch (want) {
                inline else => |path| path,
            };
            const got_path = switch (source) {
                inline else => |path| path,
            };
            try std.testing.expectEqualStrings(want_path, got_path);
        }
    }
}

test "a required source refuses trust with its own failure when it does not load; a probed one ends the probe when it loads" {
    const Row = struct { source: Source, loaded: bool, want: Step };
    const rows = [_]Row{
        .{ .source = .{ .ssl_cert_file = "/ca.pem" }, .loaded = true, .want = .next },
        .{ .source = .{ .ssl_cert_file = "/ca.pem" }, .loaded = false, .want = .{ .refused = error.InvalidSslCertFile } },
        .{ .source = .{ .ssl_cert_dir = "/a:/b" }, .loaded = true, .want = .next },
        .{ .source = .{ .ssl_cert_dir = "/a:/b" }, .loaded = false, .want = .{ .refused = error.InvalidSslCertDir } },
        .{ .source = .{ .hashed_directory = "/dir" }, .loaded = true, .want = .trusted },
        .{ .source = .{ .hashed_directory = "/dir" }, .loaded = false, .want = .next },
        .{ .source = .{ .bundle = "/one.pem" }, .loaded = true, .want = .trusted },
        .{ .source = .{ .bundle = "/one.pem" }, .loaded = false, .want = .next },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, row.source.after(row.loaded));
}
