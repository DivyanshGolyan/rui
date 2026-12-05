const std = @import("std");
const product = @import("build/product.zig");
const Mode = std.builtin.OptimizeMode;
const Step = std.Build.Step;

pub fn build(b: *std.Build) void {
    const verify = b.step("verify", "Verify product and pause fixture modes and backends");
    const linux = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
    const linux_arm = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux });
    const mac = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos });
    const transport: product.PinnedTransport = .{ .output = b.path("src") };
    const direct_linux = product.addRui(b, linux, .ReleaseSafe, "linux-release", transport);
    const split_linux = product.addSplitReleaseRui(b, linux, transport);
    const Case = struct {
        description: []const u8,
        artifact: *Step.Compile,
        mode: Mode = .ReleaseSafe,
        sqlite: Mode = .ReleaseSafe,
        pauses: ?bool = true,
        llvm: ?bool = null,
    };
    const cases = [_]Case{
        .{ .description = "macOS CI pause actor", .artifact = product.addPauseIntegrationRui(b, mac, "mac-ci", null, false, true), .mode = .Debug },
        .{ .description = "macOS local pause actor", .artifact = product.addPauseIntegrationRui(b, mac, "mac-local", null, false, false) },
        .{ .description = "Linux PR pause actor", .artifact = product.addPauseIntegrationRui(b, linux, "linux-pr", null, true, true), .llvm = false },
        .{ .description = "Linux promotion pause actor", .artifact = product.addPauseIntegrationRui(b, linux, "linux-promote", null, false, true), .llvm = false },
        .{ .description = "Linux local pause actor", .artifact = product.addPauseIntegrationRui(b, linux, "linux-local", null, false, false) },
        .{ .description = "Linux arm64 CI pause actor", .artifact = product.addPauseIntegrationRui(b, linux_arm, "linux-arm-ci", null, false, true) },
        .{ .description = "local Debug product", .artifact = product.addRui(b, mac, .Debug, "mac-debug", null), .mode = .Debug, .sqlite = .Debug, .pauses = false },
        .{ .description = "local Debug product with pauses", .artifact = product.addPauseRui(b, mac, .Debug, "mac-explicit-pauses", null), .mode = .Debug, .sqlite = .Debug },
        .{ .description = "shipping macOS product", .artifact = product.addRui(b, mac, .ReleaseSafe, "mac-release", null), .pauses = false },
        .{ .description = "split macOS release executable", .artifact = product.addSplitReleaseRui(b, mac, transport), .pauses = null },
        .{ .description = "shipping Linux product", .artifact = direct_linux, .pauses = false },
        .{ .description = "split Linux release executable", .artifact = split_linux, .pauses = null, .llvm = false },
        .{ .description = "Linux PR product", .artifact = product.addIntegrationRui(b, linux, "linux-pr-product", null, true, product.buildIdentity(b)), .pauses = false, .llvm = false },
    };
    for (cases) |case| {
        const artifact = case.artifact;
        const module = artifact.root_module;
        const sqlite = sqliteMode(module);
        if (module.optimize != case.mode or sqlite != case.sqlite or artifact.use_llvm != case.llvm) {
            verify.dependOn(&b.addFail(b.fmt("{s}: got optimize={any}, SQLite={any}, LLVM={any}", .{
                case.description, module.optimize, sqlite, artifact.use_llvm,
            })).step);
        }
        if (case.pauses) |pauses| {
            const options = module.import_table.get("build_options").?.root_source_file.?;
            const pause_option = b.fmt("pub const test_pauses: bool = {s};", .{if (pauses) "true" else "false"});
            verify.dependOn(&b.addCheckFile(options, .{ .expected_matches = &.{pause_option} }).step);
        }
    }
    checkTransportLinkage(b, verify, direct_linux.root_module, split_linux.root_module);
}

fn checkTransportLinkage(b: *std.Build, verify: *Step, direct: *const std.Build.Module, split: *const std.Build.Module) void {
    const direct_tls = direct.import_table.get("tls_client").?;
    const direct_http = direct.import_table.get("http").?;
    for ([_][]const u8{ "libssl.a", "libcrypto.a", "libnghttp2.a" }) |name| {
        if (linkCount(direct_tls, name) + linkCount(direct_http, name) == 0 or linkCount(split, name) != 1) {
            verify.dependOn(&b.addFail(b.fmt("expected {s} in the direct transport and exactly once in the split final link", .{name})).step);
        }
        for (split.link_objects.items) |object| switch (object) {
            .other_step => |actor| {
                const module = actor.root_module;
                const tls = module.import_table.get("tls_client") orelse continue;
                const http = module.import_table.get("http").?;
                if (linkCount(module, name) + linkCount(tls, name) + linkCount(http, name) != 0) {
                    verify.dependOn(&b.addFail(b.fmt("{s} links {s} before the split final link", .{ actor.name, name })).step);
                }
            },
            else => {},
        };
    }
}

fn linkCount(module: *const std.Build.Module, name: []const u8) usize {
    var count: usize = 0;
    for (module.link_objects.items) |object| {
        if (object != .static_path or object.static_path != .src_path) continue;
        if (std.mem.eql(u8, std.fs.path.basename(object.static_path.src_path.sub_path), name)) count += 1;
    }
    return count;
}

fn sqliteMode(module: *const std.Build.Module) ?Mode {
    for (module.link_objects.items) |object| switch (object) {
        .other_step => |library| if (std.mem.eql(u8, library.name, "rui-sqlite")) return library.root_module.optimize,
        else => {},
    };
    return null;
}
