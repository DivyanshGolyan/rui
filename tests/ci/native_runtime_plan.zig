//! Read the exact run commands and dependencies of the configured native gate.
const std = @import("std");
const Config = std.Build.Configuration;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedConfigurationPath;
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    const configuration = try Config.loadFile(arena, init.io, file);
    const visited = try arena.alloc(bool, configuration.steps.len);
    @memset(visited, false);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    for (configuration.steps, 0..) |step, index| {
        if (step.extended.tag(&configuration) != .top_level) continue;
        if (!std.mem.eql(u8, step.name.slice(&configuration), "check-full")) continue;
        try visit(arena, &configuration, @fromBackingInt(@intCast(index)), visited, &output.interface);
        return output.interface.flush();
    }
    return error.TargetMissing;
}

fn visit(arena: std.mem.Allocator, configuration: *const Config, index: Config.Step.Index, visited: []bool, out: *std.Io.Writer) !void {
    if (visited[@backingInt(index)]) return;
    visited[@backingInt(index)] = true;
    const step = index.ptr(configuration);
    for (step.deps.slice(configuration)) |dep| try visit(arena, configuration, dep, visited, out);
    if (step.extended.tag(configuration) == .top_level) return;
    const run = step.extended.cast(configuration, Config.Step.Run) orelse return error.UnsupportedCallerStep;
    if ((run.flags.stdio != .infer_from_args and run.flags.stdio != .zig_test) or
        run.flags.environ_map or run.flags.cwd or run.flags.stdin != .none or
        run.flags.preopens or run.flags.captured_stdout or run.flags.captured_stderr or run.flags2.expect_term)
        return error.UnsupportedNativeRun;

    const argv = try arena.alloc([]const u8, run.args.slice.len);
    for (run.args.slice, argv) |argument, *word| {
        const arg = argument.get(configuration);
        const prefix = if (arg.prefix.value) |value| value.slice(configuration) else "";
        const suffix = if (arg.suffix.value) |value| value.slice(configuration) else "";
        const value: []const u8 = switch (arg.flags.tag) {
            .string => "",
            .path_file, .path_directory => switch ((arg.path.value orelse return error.MissingPath).get(configuration)) {
                .source_path => |path| path.sub_path.slice(configuration),
                .relative => |path| if (path.flags.base == .cwd) path.sub_path.slice(configuration) else return error.UnsupportedRelativePath,
                .generated => return error.UnsupportedGeneratedPath,
            },
            else => return error.UnsupportedCallerArgument,
        };
        word.* = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ prefix, value, suffix });
    }
    const dependencies = step.deps.slice(configuration);
    for (dependencies) |dep| {
        if (dep.ptr(configuration).extended.tag(configuration) != .run) return error.UnsupportedNativeDependency;
    }
    try std.json.Stringify.value(.{
        .id = @backingInt(index),
        .dependencies = dependencies,
        .argv = argv,
        .test_protocol = run.flags.stdio == .zig_test,
    }, .{}, out);
    try out.writeByte('\n');
}
