const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn splitReleaseHostSupported(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .macos and target.result.cpu.arch == .aarch64;
}

pub fn screenLibraryName(host: std.Target.Os.Tag) []const u8 {
    return if (host.isDarwin()) "libghostty-vt.dylib" else "libghostty-vt.so";
}

pub fn unitMaxRss(filter_count: usize, target: std.Build.ResolvedTarget) usize {
    return if (filter_count == 0 and target.result.os.tag == .macos) 3 * 1024 * 1024 * 1024 else 0;
}

pub fn useDebugUnitRoots(ci_mode: bool, filter_count: usize, target: std.Build.ResolvedTarget) bool {
    return ci_mode and filter_count == 0 and target.result.os.tag == .macos;
}

pub fn pauseIntegrationOptimize(ci_mode: bool, target: std.Build.ResolvedTarget) std.builtin.OptimizeMode {
    return if (ci_mode and target.result.os.tag == .macos) .Debug else .ReleaseSafe;
}

pub fn unitStrip(filter_count: usize, target: std.Build.ResolvedTarget) ?bool {
    return if (filter_count == 0 and target.result.os.tag == .macos) true else null;
}

pub const ExecutionSchedule = enum {
    serial,
    parallel,
    batch,
    exclusive,

    pub fn checkPart(self: ExecutionSchedule, ordinary: []const u8) []const u8 {
        return switch (self) {
            .serial => ordinary,
            .parallel => "parallel-execution",
            .batch => "parallel-execution-batch",
            .exclusive => "parallel-execution-exclusive",
        };
    }
};

pub fn executionSchedule(b: *std.Build, target: std.Build.ResolvedTarget, processes_only: bool) ExecutionSchedule {
    if (!processes_only) return .serial;
    const requested = b.graph.environ_map.get("RUI_DARWIN_EXECUTION_PHASE");
    if (target.result.os.tag != .macos) {
        if (requested != null) @panic("Darwin execution phases require macOS");
        return .serial;
    }
    const phase = requested orelse return .parallel;
    if (std.mem.eql(u8, phase, "batch")) return .batch;
    if (std.mem.eql(u8, phase, "exclusive")) return .exclusive;
    @panic("Unknown Darwin execution phase");
}

pub fn addSdkPaths(b: *std.Build, module: *std.Build.Module, bindings: Translator, output: std.Build.LazyPath) void {
    module.addSystemFrameworkPath(output.path(b, "sdk/System/Library/Frameworks"));
    module.addSystemIncludePath(output.path(b, "sdk/usr/include"));
    module.addLibraryPath(output.path(b, "sdk/usr/lib"));
    bindings.addSystemFrameworkPath(output.path(b, "sdk/System/Library/Frameworks"));
    bindings.addSystemIncludePath(output.path(b, "sdk/usr/include"));
}

pub fn linkTrust(module: *std.Build.Module) void {
    module.linkFramework("Security", .{});
    module.linkFramework("CoreFoundation", .{});
}

pub fn configureClipboard(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    sdk: ?std.Build.LazyPath,
) void {
    if (target.result.os.tag != .macos) return;
    if (sdk) |output| {
        module.addSystemFrameworkPath(output.path(b, "sdk/System/Library/Frameworks"));
        module.addSystemIncludePath(output.path(b, "sdk/usr/include"));
        module.addLibraryPath(output.path(b, "sdk/usr/lib"));
    } else if (b.graph.host.result.os.tag != .macos) {
        // The unpinned macOS type check must work without an Apple SDK on Linux.
        return;
    }
    module.addCSourceFile(.{
        .file = b.path("src/os/clipboard_macos.m"),
        .flags = &.{"-fobjc-arc"},
    });
    module.linkFramework("AppKit", .{});
    module.linkFramework("CoreGraphics", .{});
    module.linkFramework("ImageIO", .{});
}

/// Verified native Mac acceptance can buffer output instead of owning the terminal.
pub fn configureAcceptance(b: *std.Build, artifacts: ?[]const u8) void {
    if (artifacts != null and b.graph.host.result.os.tag == .macos)
        @import("ci.zig").concurrentAcceptance(b);
}
