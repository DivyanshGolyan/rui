const std = @import("std");

pub const Then = enum { too_long, skip, probe, reopen };

pub const Step = struct { search: bool, then: Then };

pub fn suffix(supplied: []const u8, parent: []const u8) []const u8 {
    return if (std.mem.eql(u8, parent, ".")) supplied else supplied[parent.len..];
}

pub fn Walk(comptime capacity: usize) type {
    return struct {
        canonical: [capacity]u8,
        length: usize,
        missing_depth: usize = 0,
        components: std.mem.TokenIterator(u8, .scalar),

        const Self = @This();

        pub fn of(canonical: []const u8, rest: []const u8) Self {
            var walk: Self = .{ .canonical = undefined, .length = canonical.len, .components = std.mem.tokenizeScalar(u8, rest, '/') };
            @memcpy(walk.canonical[0..canonical.len], canonical);
            return walk;
        }

        pub fn path(self: *const Self) []const u8 {
            return self.canonical[0..self.length];
        }

        pub fn existing(self: *const Self) bool {
            return self.missing_depth == 0;
        }

        pub fn beginMissing(self: *Self) void {
            self.missing_depth = 1;
        }

        pub fn next(self: *Self, name_max: usize) ?Step {
            const component = self.components.next() orelse return null;
            if (component.len > name_max) return .{ .search = false, .then = .too_long };
            return .{ .search = self.missing_depth == 0, .then = self.take(component) };
        }

        fn take(self: *Self, component: []const u8) Then {
            if (std.mem.eql(u8, component, ".")) return .skip;
            if (std.mem.eql(u8, component, "..")) {
                self.length = if (std.mem.lastIndexOfScalar(u8, self.path(), '/')) |slash| @max(slash, 1) else 1;
                if (self.missing_depth == 0) return .reopen;
                self.missing_depth -= 1;
                return .skip;
            }
            const separator: usize = if (self.length == 1) 0 else 1;
            if (self.length + separator + component.len > capacity) return .too_long;
            if (separator != 0) self.canonical[self.length] = '/';
            @memcpy(self.canonical[self.length + separator ..][0..component.len], component);
            self.length += separator + component.len;
            if (self.missing_depth == 0) return .probe;
            self.missing_depth += 1;
            return .skip;
        }
    };
}

test "a destination's components are walked from its nearest existing parent" {
    const cases = [_]struct { supplied: []const u8, parent: []const u8, rest: []const u8 }{
        .{ .supplied = "/tmp/a/b", .parent = "/tmp", .rest = "/a/b" },
        .{ .supplied = "/tmp/a/b", .parent = "/tmp/a", .rest = "/b" },
        .{ .supplied = "/a", .parent = "/", .rest = "a" },
        .{ .supplied = "store", .parent = ".", .rest = "store" },
        .{ .supplied = "new/store", .parent = ".", .rest = "new/store" },
        .{ .supplied = "new/store", .parent = "new", .rest = "/store" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.rest, suffix(case.supplied, case.parent));
}

test "a destination walk probes each existing component, steps over dots, and counts missing ones" {
    const W = Walk(16);
    const Expected = struct { search: bool, then: Then, missing: bool = false };
    const Case = struct { start: []const u8, rest: []const u8, name_max: usize = 255, steps: []const Expected, path: []const u8, existing: bool = true };
    const cases = [_]Case{
        .{ .start = "/root", .rest = "a/b", .steps = &.{ .{ .search = true, .then = .probe }, .{ .search = true, .then = .probe } }, .path = "/root/a/b" },
        .{ .start = "/root", .rest = "//a//", .steps = &.{.{ .search = true, .then = .probe }}, .path = "/root/a" },
        .{ .start = "/root", .rest = "", .steps = &.{}, .path = "/root" },
        .{ .start = "/root", .rest = "./a", .steps = &.{ .{ .search = true, .then = .skip }, .{ .search = true, .then = .probe } }, .path = "/root/a" },
        .{ .start = "/root", .rest = "a/..", .steps = &.{ .{ .search = true, .then = .probe }, .{ .search = true, .then = .reopen } }, .path = "/root" },
        .{ .start = "/root/a", .rest = "../..", .steps = &.{ .{ .search = true, .then = .reopen }, .{ .search = true, .then = .reopen } }, .path = "/" },
        .{ .start = "/", .rest = "..", .steps = &.{.{ .search = true, .then = .reopen }}, .path = "/" },
        .{ .start = "/", .rest = "a", .steps = &.{.{ .search = true, .then = .probe }}, .path = "/a" },
        .{ .start = "/root", .rest = "m/n", .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .skip } }, .path = "/root/m/n", .existing = false },
        .{ .start = "/root", .rest = "m/./..", .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .skip }, .{ .search = false, .then = .skip } }, .path = "/root" },
        .{
            .start = "/root",
            .rest = "m/x/../../s",
            .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .skip }, .{ .search = false, .then = .skip }, .{ .search = false, .then = .skip }, .{ .search = true, .then = .probe } },
            .path = "/root/s",
        },
        .{ .start = "/root", .rest = "m/../..", .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .skip }, .{ .search = true, .then = .reopen } }, .path = "/" },
        .{ .start = "/root", .rest = "abcd", .name_max = 3, .steps = &.{.{ .search = false, .then = .too_long }}, .path = "/root" },
        .{ .start = "/root", .rest = "abc", .name_max = 3, .steps = &.{.{ .search = true, .then = .probe }}, .path = "/root/abc" },
        .{ .start = "/root", .rest = "m/abcd", .name_max = 3, .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .too_long } }, .path = "/root/m", .existing = false },
        .{ .start = "/root/abcdefgh", .rest = "x", .steps = &.{.{ .search = true, .then = .probe }}, .path = "/root/abcdefgh/x" },
        .{ .start = "/root/abcdefgh", .rest = "xy", .steps = &.{.{ .search = true, .then = .too_long }}, .path = "/root/abcdefgh" },
        .{ .start = "/root", .rest = "m/abcdefghij", .steps = &.{ .{ .search = true, .then = .probe, .missing = true }, .{ .search = false, .then = .too_long } }, .path = "/root/m", .existing = false },
    };
    for (cases) |case| {
        var walk: W = .of(case.start, case.rest);
        for (case.steps) |expected| {
            const step = walk.next(case.name_max).?;
            try std.testing.expectEqual(expected.search, step.search);
            try std.testing.expectEqual(expected.then, step.then);
            if (step.then == .too_long) break;
            if (expected.missing) walk.beginMissing();
        } else try std.testing.expectEqual(@as(?Step, null), walk.next(case.name_max));
        try std.testing.expectEqualStrings(case.path, walk.path());
        try std.testing.expectEqual(case.existing, walk.existing());
    }
}
