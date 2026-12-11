const std = @import("std");
const hs = @import("host_settings.zig");
const start_report = @import("start_report.zig");
const private_file = @import("private_file.zig");
const core_tools = @import("core_tools.zig");
const wire_request = @import("wire_request.zig");

pub fn checkPreset(gpa: std.mem.Allocator, spec: std.json.ObjectMap) error{OutOfMemory}!?[]const u8 {
    const configuration = try gpa.create(wire_request.Configuration);
    defer {
        std.crypto.secureZero(u8, std.mem.asBytes(configuration));
        gpa.destroy(configuration);
    }
    configuration.* = .{};
    return switch (try core_tools.parseAgentSpec(gpa, spec, configuration)) {
        .accepted => null,
        .rejected => |reason| reason,
    };
}

pub fn read(io: std.Io, settings_gpa: std.mem.Allocator, scratch: std.mem.Allocator, host: []const u8, settings: *hs.Settings, checks: hs.Checks, failure: *start_report.Failure, source: ?*?[]u8) !std.json.Value {
    const path = try std.fs.path.join(scratch, &.{ host, "host.json" });
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .object = .{} },
        else => return unreadable(failure),
    };
    const document = (private_file.readAlloc(io, path, scratch, hs.max_document_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return unreadable(failure),
    }) orelse return .{ .object = .{} };
    defer @import("secret_value.zig").wipeAndFree(scratch, std.mem.absorbSentinel(document), .of(u8), @returnAddress());
    try hs.apply(settings, settings_gpa, document, .file, checks, failure);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, document, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return err;
        failure.* = .init(.settings_invalid, "settings: must be a JSON document");
        return error.SettingsInvalid;
    };
    if (source) |capture| capture.* = try settings_gpa.dupe(u8, document);
    return parsed;
}

fn unreadable(failure: *start_report.Failure) error{SettingsInvalid} {
    failure.* = .init(.settings_invalid, "settings: host.json must be a readable private file within the document byte bound");
    return error.SettingsInvalid;
}

test "small saved Host settings fit in a small scratch buffer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    const file = try tmp.dir.createFile(io, "host.json", .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    try file.writeStreamingAll(io, "{}");
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const host = path[0..try tmp.dir.realPath(io, &path)];
    var storage: [16 * 1024]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&storage);
    const settings = try std.testing.allocator.create(hs.Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    var failure: start_report.Failure = undefined;
    const value = try read(io, std.testing.allocator, scratch.allocator(), host, settings, .{
        .preset = checkPreset,
        .host_field = @import("host_headers.zig").reservedForConnection,
    }, &failure, null);
    try std.testing.expectEqual(@as(usize, 0), value.object.count());
}
