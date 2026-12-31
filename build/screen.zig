const std = @import("std");
const darwin = @import("darwin.zig");
const CiArtifacts = @import("ci.zig").CiArtifacts;

pub const ScreenEmulator = struct {
    library: std.Build.LazyPath,
    name: []const u8,
    child: ?*std.Build.Step.Run,
};

pub fn addScreenEmulator(b: *std.Build, ci: CiArtifacts, baseline: bool, cached: ?[]const u8) ScreenEmulator {
    const name = darwin.screenLibraryName(b.graph.host.result.os.tag);
    if (ci.directory) |directory|
        return .{ .library = .{ .cwd_relative = b.pathJoin(&.{ directory, name }) }, .name = name, .child = null };
    if (cached) |path| {
        const copy = b.addSystemCommand(&.{"cp"});
        copy.addFileArg(.{ .cwd_relative = path });
        const library = copy.addOutputFileArg(name);
        return .{ .library = library, .name = name, .child = copy };
    }
    const script = "screen-emulator/build.zig";
    const host = if (baseline) null else b.graph.environ_map.get("VERIFY_RUI_SCREEN_HOST");
    // Zig: ghostty's path dependencies are refused from a package directory outside screen-emulator.
    const child = if (host != null)
        b.addSystemCommand(&.{ "env", "-u", "ZIG_LOCAL_PKG_DIR", b.graph.zig_exe })
    else
        b.addSystemCommand(&.{b.graph.zig_exe});
    child.addArgs(&.{ "build", "install", "--summary", "none", "--build-file" });
    if (host) |hostname| {
        child.setCwd(b.path("."));
        child.addArg(script);
        child.addFileInput(std.Build.LazyPath.zig_exe);
        const inputs = b.addWriteFiles();
        const target = std.Target.Query.fromTarget(&b.graph.host.result);
        child.addFileInput(inputs.add("native", b.fmt("{s}\n{s}\n{s}", .{
            hostname,
            target.zigTriple(b.allocator) catch @panic("OOM"),
            target.serializeCpuAlloc(b.allocator) catch @panic("OOM"),
        })));
        // Zig 0.17.1: identical files with new inodes miss the Run cache. WriteFile gives each input stable storage.
        for ([_][]const u8{
            script,
            script ++ ".zon",
            "build/screen.zig",
            "src/fetch_screen_dependencies.sh",
            "src/fetch_dependencies.sh",
        }) |path| {
            b.dependOnFileContents(b.path(path));
            const content = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), b.allocator, .limited(1024 * 1024)) catch
                std.debug.panic("cannot read {s}", .{path});
            child.addFileInput(inputs.add(path, content));
        }
    } else {
        child.addFileArg(b.path(script));
        child.addFileInput(b.path(script ++ ".zon"));
        child.removeEnvironmentVariable("ZIG_LOCAL_PKG_DIR");
    }
    if (baseline) child.addArg("-Dcpu=baseline");
    child.addArg("--cache-dir");
    child.addDirectoryArg(std.Build.LazyPath.cache_root);
    child.addArg("--prefix");
    const prefix = child.addOutputDirectoryArg("screen");
    return .{ .library = prefix.path(b, b.pathJoin(&.{ "lib", name })), .name = name, .child = child };
}

pub fn screenCommand(b: *std.Build, screen: std.Build.LazyPath, argv: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"env"});
    run.addPrefixedFileArg("RUI_TEST_GHOSTTY_VT=", screen);
    run.addArgs(argv);
    return run;
}

pub fn addPtyHarness(b: *std.Build, screen: std.Build.LazyPath, harness: []const u8, rui: std.Build.LazyPath) *std.Build.Step.Run {
    const run = screenCommand(b, screen, &.{"python3"});
    run.addFileArg(b.path(harness));
    run.addFileArg(rui);
    run.addPassthruArgs();
    run.has_side_effects = true;
    return run;
}
