const std = @import("std");

const Kind = enum { production, tests, excluded };

fn kind(path: []const u8) Kind {
    if (std.mem.startsWith(u8, path, "wire/")) return .excluded;
    for ([_][]const u8{ "tests/", "sqlite_tests/" }) |directory| {
        if (std.mem.startsWith(u8, path, directory)) return .tests;
    }
    for ([_][]const u8{
        "column_rules_tests.zig",  "engine_contract.zig",     "loop_plans.zig",
        "mysql_dialect_check.zig", "mysql_session_tests.zig", "mysql_testing.zig",
        "old_store.zig",           "rule_probe_tests.zig",    "sqlite_tests.zig",
        "tests.zig",
    }) |name| {
        if (std.mem.eql(u8, path, name)) return .tests;
    }
    return .production;
}

pub fn add(b: *std.Build) *std.Build.Module {
    const io = b.graph.io;
    var directory = b.root.openDir(io, "src/store", .{ .iterate = true }) catch @panic("Cannot open Store sources");
    defer directory.close(io);
    b.dependOnDirectoryContents(b.path("src/store"));
    var walker = directory.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    const files = b.addWriteFiles();
    var paths: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch @panic("Cannot enumerate Store sources")) |entry| {
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.fmt("src/store/{s}", .{entry.path})));
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const path = b.allocator.dupe(u8, entry.path) catch @panic("OOM");
        std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        if (kind(path) == .excluded) continue;
        const source = b.path(b.fmt("src/store/{s}", .{path}));
        b.dependOnFileContents(source);
        _ = files.addCopyFile(source, path);
        paths.append(b.allocator, path) catch @panic("OOM");
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    var index: std.ArrayList(u8) = .empty;
    index.appendSlice(b.allocator,
        \\const std = @import("std");
        \\
        \\pub const File = struct { name: []const u8, source: [:0]const u8 };
        \\
        \\pub fn file(comptime name: []const u8) File {
        \\    return comptime for (production ++ tests) |entry| {
        \\        if (std.mem.eql(u8, entry.name, name)) break entry;
        \\    } else @compileError("No Store source " ++ name);
        \\}
        \\
    ) catch @panic("OOM");
    for ([_]Kind{ .production, .tests }) |listed| {
        index.appendSlice(b.allocator, b.fmt("\npub const {s} = [_]File{{\n", .{@tagName(listed)})) catch @panic("OOM");
        for (paths.items) |path| {
            if (kind(path) != listed) continue;
            index.appendSlice(b.allocator, b.fmt("    .{{ .name = \"{s}\", .source = @embedFile(\"{s}\") }},\n", .{ path, path })) catch @panic("OOM");
        }
        index.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    }
    return b.createModule(.{ .root_source_file = files.add("store_sources.zig", index.items) });
}
