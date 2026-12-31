const std = @import("std");

pub const HostFacts = struct {
    executable_dir: ?[]const u8,
    system_path: []const u8,
    home: ?[]const u8,
};

pub const Identity = struct {
    address: []const u8,
    store: []const u8,
    sender_handle: []const u8,
    runtime_dir: ?[]const u8 = null,
};

pub const Block = [:null]?[*:0]const u8;

pub fn childBlock(arena: std.mem.Allocator, facts: HostFacts, identity: Identity) error{OutOfMemory}!Block {
    const block = try arena.allocSentinel(?[*:0]const u8, @as(usize, 5) + @intFromBool(identity.runtime_dir != null), null);
    var length: usize = 1;
    if (facts.home) |home| {
        block[length] = (try variable(arena, "HOME", home)).ptr;
        length += 1;
    }
    block[0] = (try leadPath(arena, facts.executable_dir, facts.system_path)).ptr;
    block[length] = (try variable(arena, "RUI_ADDRESS", identity.address)).ptr;
    block[length + 1] = (try variable(arena, "RUI_STORE", identity.store)).ptr;
    length += 2;
    if (identity.sender_handle.len != 0) {
        block[length] = (try variable(arena, "RUI_SENDER_HANDLE", identity.sender_handle)).ptr;
        length += 1;
    }
    if (identity.runtime_dir) |runtime| {
        block[length] = (try variable(arena, "RUI_RUNTIME_DIR", runtime)).ptr;
        length += 1;
    }
    block[length] = null;
    return block[0..length :null];
}

pub fn leadPath(arena: std.mem.Allocator, directory: ?[]const u8, path: []const u8) error{OutOfMemory}![:0]const u8 {
    const prefix = "PATH=";
    const lead = directory orelse return variable(arena, "PATH", path);
    if (std.mem.indexOfScalar(u8, lead, ':') != null) return variable(arena, "PATH", path);
    const buffer = try arena.allocSentinel(u8, prefix.len + lead.len + 1 + path.len, 0);
    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[prefix.len..][0..lead.len], lead);
    var length = prefix.len + lead.len;
    if (path.len != 0) {
        var entries = std.mem.splitScalar(u8, path, ':');
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry, lead)) continue;
            buffer[length] = ':';
            @memcpy(buffer[length + 1 ..][0..entry.len], entry);
            length += 1 + entry.len;
        }
    }
    buffer[length] = 0;
    return buffer[0..length :0];
}

fn variable(arena: std.mem.Allocator, name: []const u8, value: []const u8) error{OutOfMemory}![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ name, value }, 0);
}

test "childBlock uses only Host facts and the current peer identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const block = try childBlock(arena_state.allocator(), .{
        .executable_dir = "/opt/rui/bin",
        .system_path = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        .home = "/home/peer",
    }, .{ .address = "k7m2qx", .store = "/store \"q\"", .sender_handle = "test-action-handle" });
    const expected = [_][]const u8{
        "PATH=/opt/rui/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME=/home/peer",
        "RUI_ADDRESS=k7m2qx",
        "RUI_STORE=/store \"q\"",
        "RUI_SENDER_HANDLE=test-action-handle",
    };
    try std.testing.expectEqual(expected.len, block.len);
    for (expected, block) |want, got| try std.testing.expectEqualStrings(want, std.mem.span(got.?));
}

test "leadPath puts the directory first once and is idempotent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]?[]const u8{ null, "/opt/a:b", "/opt/rui", "/opt" }) |directory| {
        for ([_][]const u8{ "", "/bin", "/opt/rui", "/opt/rui:/bin", "/opt/ruin:/bin", "/bin:/opt/rui", ":", "/bin::/opt/rui:/opt/rui" }) |path| {
            const once = (try leadPath(arena, directory, path))["PATH=".len..];
            try std.testing.expectEqualStrings(once, (try leadPath(arena, directory, once))["PATH=".len..]);
        }
    }
    try std.testing.expectEqualStrings("PATH=/usr/local/bin:/usr/bin:/bin", try leadPath(arena, "/usr/local/bin", "/usr/bin:/usr/local/bin:/bin"));
    try std.testing.expectEqualStrings("PATH=/opt/rui:/opt/ruin:/bin", try leadPath(arena, "/opt/rui", "/opt/ruin:/bin"));
    try std.testing.expectEqualStrings("PATH=/opt/rui", try leadPath(arena, "/opt/rui", ""));
}

test "MySQL Bash identity carries a non-secret runtime hint and opaque Store id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const block = try childBlock(arena.allocator(), .{ .executable_dir = null, .system_path = "/bin", .home = null }, .{
        .address = "k7m2qx",
        .store = "0123456789abcdef0123456789abcdef",
        .sender_handle = "call",
        .runtime_dir = "/private/runtime",
    });
    try std.testing.expectEqual(@as(usize, 5), block.len);
    try std.testing.expectEqualStrings("RUI_STORE=0123456789abcdef0123456789abcdef", std.mem.span(block[2].?));
    try std.testing.expectEqualStrings("RUI_RUNTIME_DIR=/private/runtime", std.mem.span(block[4].?));
}
