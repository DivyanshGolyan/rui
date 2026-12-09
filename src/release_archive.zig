const std = @import("std");

pub const max_total_bytes = 1024 * 1024 * 1024;
pub const max_entries = 4096;

pub const Budget = struct {
    total: u64 = 0,
    entries: usize = 0,

    pub fn after(self: Budget, size: u64) error{ReleaseArchiveTooLarge}!Budget {
        const total = std.math.add(u64, self.total, size) catch return error.ReleaseArchiveTooLarge;
        const entries = self.entries + 1;
        if (total > max_total_bytes or entries > max_entries) return error.ReleaseArchiveTooLarge;
        return .{ .total = total, .entries = entries };
    }
};

pub const Placement = union(enum) {
    skip,
    directory: []const u8,
    file: struct { path: []const u8, parent: ?[]const u8, permissions: u16 },
};

pub fn place(root: []const u8, name: []const u8, kind: std.tar.FileKind, mode: u32) error{UnsafeReleaseArchive}!Placement {
    if (kind == .file and name.len == root.len + 2 and std.mem.startsWith(u8, name, "._") and std.mem.eql(u8, name[2..], root)) return .skip;
    const relative = try relativeEntry(name, root);
    switch (kind) {
        .sym_link => return error.UnsafeReleaseArchive,
        .directory => return if (relative.len == 0) .skip else .{ .directory = relative },
        .file => {
            if (relative.len == 0) return error.UnsafeReleaseArchive;
            const parent = if (std.mem.lastIndexOfScalar(u8, relative, '/')) |slash| relative[0..slash] else null;
            return .{ .file = .{ .path = relative, .parent = parent, .permissions = if (mode & 0o111 != 0) 0o700 else 0o600 } };
        },
    }
}

fn relativeEntry(name: []const u8, root: []const u8) error{UnsafeReleaseArchive}![]const u8 {
    const trimmed = std.mem.trimEnd(u8, name, "/");
    if (std.mem.eql(u8, trimmed, root)) return "";
    if (!std.mem.startsWith(u8, trimmed, root) or trimmed.len <= root.len or trimmed[root.len] != '/') return error.UnsafeReleaseArchive;
    const relative = trimmed[root.len + 1 ..];
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.UnsafeReleaseArchive;
        for (part) |byte| if (byte < 0x20 or byte == 0x7f or byte == '\\') return error.UnsafeReleaseArchive;
    }
    return relative;
}

test "release archive entries cannot leave their single root" {
    const root = "rui-0.56.0";
    const Expected = union(enum) { skip, directory: []const u8, file: struct { path: []const u8, parent: ?[]const u8, permissions: u16 }, unsafe };
    const cases = [_]struct { name: []const u8, kind: std.tar.FileKind, mode: u32 = 0o644, expected: Expected }{
        .{ .name = "rui-0.56.0/bin/rui", .kind = .file, .mode = 0o755, .expected = .{ .file = .{ .path = "bin/rui", .parent = "bin", .permissions = 0o700 } } },
        .{ .name = "rui-0.56.0/bin/rui", .kind = .file, .mode = 0o100, .expected = .{ .file = .{ .path = "bin/rui", .parent = "bin", .permissions = 0o700 } } },
        .{ .name = "rui-0.56.0/bin/rui", .kind = .file, .mode = 0o001, .expected = .{ .file = .{ .path = "bin/rui", .parent = "bin", .permissions = 0o700 } } },
        .{ .name = "rui-0.56.0/THIRD_PARTY_NOTICES.md", .kind = .file, .expected = .{ .file = .{ .path = "THIRD_PARTY_NOTICES.md", .parent = null, .permissions = 0o600 } } },
        .{ .name = "rui-0.56.0/share/doc/rui/README", .kind = .file, .mode = 0o666, .expected = .{ .file = .{ .path = "share/doc/rui/README", .parent = "share/doc/rui", .permissions = 0o600 } } },
        .{ .name = "rui-0.56.0/bin/", .kind = .directory, .expected = .{ .directory = "bin" } },
        .{ .name = "rui-0.56.0/bin", .kind = .directory, .expected = .{ .directory = "bin" } },
        .{ .name = "rui-0.56.0/", .kind = .directory, .expected = .skip },
        .{ .name = "rui-0.56.0", .kind = .directory, .expected = .skip },
        .{ .name = "._rui-0.56.0", .kind = .file, .expected = .skip },
        .{ .name = "._rui-0.56.0", .kind = .directory, .expected = .unsafe },
        .{ .name = "._rui-0.56.0x", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0", .kind = .sym_link, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin/rui", .kind = .sym_link, .expected = .unsafe },
        .{ .name = "/rui-0.56.0/bin/rui", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/../escape", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin/./rui", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0x/bin/rui", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin//rui", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin/ru\x1bi", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin/ru\x7fi", .kind = .file, .expected = .unsafe },
        .{ .name = "rui-0.56.0/bin\\rui", .kind = .file, .expected = .unsafe },
        .{ .name = "other/bin/rui", .kind = .directory, .expected = .unsafe },
        .{ .name = "", .kind = .file, .expected = .unsafe },
    };
    for (cases) |case| {
        const actual = place(root, case.name, case.kind, case.mode) catch |err| {
            try std.testing.expectEqual(error.UnsafeReleaseArchive, err);
            try std.testing.expect(case.expected == .unsafe);
            continue;
        };
        switch (case.expected) {
            .skip => try std.testing.expect(actual == .skip),
            .directory => |relative| try std.testing.expectEqualStrings(relative, actual.directory),
            .file => |file| {
                try std.testing.expectEqualStrings(file.path, actual.file.path);
                try std.testing.expectEqual(file.permissions, actual.file.permissions);
                if (file.parent) |parent| try std.testing.expectEqualStrings(parent, actual.file.parent.?) else try std.testing.expectEqual(null, actual.file.parent);
            },
            .unsafe => return error.ExpectedUnsafe,
        }
    }
}

test "a release archive holds at most its entry count and its total bytes" {
    const cases = [_]struct { before: Budget, size: u64, after: ?Budget }{
        .{ .before = .{}, .size = 0, .after = .{ .total = 0, .entries = 1 } },
        .{ .before = .{}, .size = max_total_bytes, .after = .{ .total = max_total_bytes, .entries = 1 } },
        .{ .before = .{}, .size = max_total_bytes + 1, .after = null },
        .{ .before = .{ .total = max_total_bytes - 10, .entries = 3 }, .size = 10, .after = .{ .total = max_total_bytes, .entries = 4 } },
        .{ .before = .{ .total = max_total_bytes - 10, .entries = 3 }, .size = 11, .after = null },
        .{ .before = .{ .total = 5, .entries = max_entries - 1 }, .size = 0, .after = .{ .total = 5, .entries = max_entries } },
        .{ .before = .{ .total = 5, .entries = max_entries }, .size = 0, .after = null },
        .{ .before = .{ .total = 1, .entries = 1 }, .size = std.math.maxInt(u64), .after = null },
    };
    for (cases) |case| {
        if (case.after) |expected| {
            try std.testing.expectEqual(expected, try case.before.after(case.size));
        } else try std.testing.expectError(error.ReleaseArchiveTooLarge, case.before.after(case.size));
    }
}
