const std = @import("std");
const TerminalText = @import("TerminalText.zig");

pub const Observation = struct {
    state: enum { selected, shadowed, missing, unavailable },
    other: ?[]const u8 = null,

    pub fn deinit(self: *Observation, allocator: std.mem.Allocator) void {
        if (self.other) |other| allocator.free(other);
        self.* = .{ .state = .unavailable };
    }
};

pub fn inspect(allocator: std.mem.Allocator, io: std.Io, home: []const u8, search_path: []const u8) !Observation {
    const bin = try std.fmt.allocPrint(allocator, "{s}/.local/bin", .{home});
    defer allocator.free(bin);
    const ours = std.Io.Dir.cwd().realPathFileAlloc(io, bin, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => null,
        else => return err,
    };
    defer if (ours) |physical| allocator.free(physical);
    var shadowing: ?[]const u8 = null;
    var entries = std.mem.splitScalar(u8, search_path, ':');
    const state: @FieldType(Observation, "state") = while (entries.next()) |entry| {
        const directory = if (entry.len == 0) "." else entry;
        const candidate = try std.fs.path.join(allocator, &.{ directory, "rui" });
        defer allocator.free(candidate);
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind != .file) continue;
        std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch continue;
        const physical = std.Io.Dir.cwd().realPathFileAlloc(io, directory, allocator) catch continue;
        defer allocator.free(physical);
        if (ours) |own| if (std.mem.eql(u8, physical, own)) break if (shadowing == null) .selected else .shadowed;
        if (shadowing == null) shadowing = directory;
    } else .missing;
    return .{ .state = state, .other = if (shadowing) |directory| try std.fs.path.join(allocator, &.{ directory, "rui" }) else null };
}

fn field(writer: *std.Io.Writer, value: []const u8) !void {
    var text: TerminalText = .{ .mode = .line };
    try text.feed(writer, value);
    try text.finish(writer);
}

pub const Dialect = enum { bourne, fish };
const fish_advice = "  fish_add_path --path --move \"$HOME/.local/bin\"\n";

pub fn write(writer: *std.Io.Writer, observation: *const Observation, home: []const u8) !void {
    return writeForShell(writer, observation, home, .bourne);
}

pub fn writeForShell(writer: *std.Io.Writer, observation: *const Observation, home: []const u8, dialect: Dialect) !void {
    switch (observation.state) {
        .selected => {},
        .unavailable => try writer.writeAll("Could not establish PATH selection. Use the installation destination explicitly; bundled/custom application binaries are not changed.\n"),
        .shadowed => {
            try writer.writeAll("Your PATH finds another rui first, at ");
            try field(writer, observation.other.?);
            if (dialect == .fish) return writer.writeAll(". Put the installation directory first:\n" ++ fish_advice);
            try writer.writeAll(". Put ");
            try field(writer, home);
            try writer.writeAll("/.local/bin before it in your PATH, then run hash -r (Bash) or rehash (Zsh).\n");
        },
        .missing => {
            try field(writer, home);
            try writer.writeAll("/.local/bin is not on your PATH");
            if (observation.other) |other| {
                try writer.writeAll(", which finds another rui at ");
                try field(writer, other);
            }
            try writer.writeAll(". Add the installation directory to your shell profile, then open a new terminal:\n");
            if (dialect == .fish) return writer.writeAll(fish_advice);
            try writer.writeAll("  export PATH=");
            var scratch: [std.fs.max_path_bytes]u8 = undefined;
            const bin = try std.fmt.bufPrint(&scratch, "{s}/.local/bin", .{home});
            try TerminalText.writeShellWord(writer, bin);
            try writer.writeAll(":\"$PATH\"\n");
        },
    }
}

test "installation PATH observes physical directories, first executable and missing selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(home);
    try tmp.dir.createDirPath(io, ".local/bin");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = ".local/bin/rui", .data = "fixture", .flags = .{ .permissions = .fromMode(0o700) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/rui", .data = "fixture", .flags = .{ .permissions = .fromMode(0o700) } });
    try tmp.dir.symLink(io, ".local/bin", "alias", .{ .is_directory = true });
    for ([_]struct { suffix: []const u8, expected: @FieldType(Observation, "state"), other: ?[]const u8 }{
        .{ .suffix = "/alias", .expected = .selected, .other = null },
        .{ .suffix = "/.local/bin/../bin", .expected = .selected, .other = null },
        .{ .suffix = "/other", .expected = .missing, .other = "/other/rui" },
        .{ .suffix = "/alias:{home}/other", .expected = .selected, .other = null },
        .{ .suffix = "/missing:{home}/other:{home}/.local", .expected = .missing, .other = "/other/rui" },
    }) |case| {
        const suffix = try std.mem.replaceOwned(u8, allocator, case.suffix, "{home}", home);
        defer allocator.free(suffix);
        const search = try std.fmt.allocPrint(allocator, "{s}{s}", .{ home, suffix });
        defer allocator.free(search);
        var observed = try inspect(allocator, io, home, search);
        defer observed.deinit(allocator);
        try std.testing.expectEqual(case.expected, observed.state);
        if (case.other) |other| {
            const want = try std.fmt.allocPrint(allocator, "{s}{s}", .{ home, other });
            defer allocator.free(want);
            try std.testing.expectEqualStrings(want, observed.other.?);
        } else try std.testing.expectEqual(null, observed.other);
    }
    const no_home = try std.fs.path.join(allocator, &.{ home, "other" });
    defer allocator.free(no_home);
    const other_only = try std.fmt.allocPrint(allocator, "{s}/other", .{home});
    defer allocator.free(other_only);
    var unowned = try inspect(allocator, io, no_home, other_only);
    defer unowned.deinit(allocator);
    try std.testing.expectEqual(.missing, unowned.state);
    try std.testing.expect(std.mem.endsWith(u8, unowned.other.?, "/other/rui"));
    const shadowed = try std.fmt.allocPrint(allocator, "{s}/other:{s}/alias:{s}/.local/bin", .{ home, home, home });
    defer allocator.free(shadowed);
    var observation = try inspect(allocator, io, home, shadowed);
    defer observation.deinit(allocator);
    try std.testing.expectEqual(.shadowed, observation.state);
    const first = try std.fs.path.join(allocator, &.{ home, "other/rui" });
    defer allocator.free(first);
    try std.testing.expectEqualStrings(first, observation.other.?);
}

test "installation PATH advice renders each observation for the selected shell" {
    const home = "/home/synthetic ' quoted";
    const other = "/other/\x1b[31mrui\nnext";
    const shown_other = "/other/\\x1b[31mrui\\nnext";
    const unavailable = "Could not establish PATH selection. Use the installation destination explicitly; bundled/custom application binaries are not changed.\n";
    const shadowed = "Your PATH finds another rui first, at " ++ shown_other;
    const missing = home ++ "/.local/bin is not on your PATH";
    const new_terminal = ". Add the installation directory to your shell profile, then open a new terminal:\n";
    const bourne_path = "  export PATH=$'/home/synthetic \\' quoted/.local/bin':\"$PATH\"\n";
    const fish_path = "  fish_add_path --path --move \"$HOME/.local/bin\"\n";
    const cases = [_]struct { observation: Observation, bourne: []const u8, fish: []const u8 }{
        .{ .observation = .{ .state = .selected }, .bourne = "", .fish = "" },
        .{ .observation = .{ .state = .unavailable }, .bourne = unavailable, .fish = unavailable },
        .{
            .observation = .{ .state = .shadowed, .other = other },
            .bourne = shadowed ++ ". Put " ++ home ++ "/.local/bin before it in your PATH, then run hash -r (Bash) or rehash (Zsh).\n",
            .fish = shadowed ++ ". Put the installation directory first:\n" ++ fish_path,
        },
        .{
            .observation = .{ .state = .missing },
            .bourne = missing ++ new_terminal ++ bourne_path,
            .fish = missing ++ new_terminal ++ fish_path,
        },
        .{
            .observation = .{ .state = .missing, .other = other },
            .bourne = missing ++ ", which finds another rui at " ++ shown_other ++ new_terminal ++ bourne_path,
            .fish = missing ++ ", which finds another rui at " ++ shown_other ++ new_terminal ++ fish_path,
        },
    };
    for (cases) |case| {
        for ([_]struct { dialect: Dialect, expected: []const u8 }{
            .{ .dialect = .bourne, .expected = case.bourne },
            .{ .dialect = .fish, .expected = case.fish },
        }) |shell| {
            var bytes: [4096]u8 = undefined;
            var writer = std.Io.Writer.fixed(&bytes);
            try writeForShell(&writer, &case.observation, home, shell.dialect);
            std.testing.expectEqualStrings(shell.expected, writer.buffered()) catch |err| {
                std.debug.print("PATH advice for {s}, {s}, alternate executable: {}\n", .{
                    @tagName(shell.dialect), @tagName(case.observation.state), case.observation.other != null,
                });
                return err;
            };
        }
    }
}
