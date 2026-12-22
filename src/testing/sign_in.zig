const std = @import("std");
const credentials = @import("../codex_credentials.zig");
const AuthWorker = @import("../server_auth_worker.zig").AuthWorker;

pub fn install(io: std.Io, dir: std.Io.Dir, path_buffer: []u8, scratch: *credentials.Scratch) ![]const u8 {
    var private = try dir.createDirPathOpen(io, "private", .{
        .permissions = .fromMode(0o700),
    });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try dir.realPath(io, &root);
    const path = try std.fmt.bufPrint(path_buffer, "{s}/private/auth", .{root[0..root_len]});
    var record = credentials.Record{
        .generation = 0,
        .account_id = .{},
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = 4_102_444_800,
        .refreshed_at = 1_750_000_000,
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
    try record.account_id.set("test-account");
    try record.id_token.set("aaa.bbb.ccc");
    try record.access_token.set("aaa.bbb.ccc");
    try record.refresh_token.set("test-refresh");
    try credentials.install(path, &record, null, scratch);
    return path;
}

pub fn lease(worker: *AuthWorker, path: []const u8, scratch: *credentials.Scratch) !void {
    try credentials.leaseInto(path, &worker.credential, scratch);
    worker.state = .ready;
}
