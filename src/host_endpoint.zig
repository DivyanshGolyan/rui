//! Sole owner of a Host's endpoint: the interface directory D and the
//! `rui.sock` inside it. A Host serves from `D/rui.sock` while it holds an
//! exclusive flock on D itself, as the inode D's path names, from before it
//! touches the socket until after it unlinks it. D is the lock, so an endpoint
//! holds no regular file for an OS temp cleaner to age (#2128): macOS
//! clean-tmps and tmp_cleaner delete only regular files and empty old
//! directories, and systemd-tmpfiles spares live sockets and, from v242,
//! locked directories. A Host of the previous release still locks
//! `D/rui.lock`; the one-release check in `lockVerified` keeps its socket
//! safe, and `legacy_lock_name` goes with that check.
//! So only the holder of D's lock unlinks a Host socket, and whoever can hold
//! it (a starting Host, the upgrade census) may remove a dead endpoint.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("posix");
const runtime_directory = @import("runtime_directory.zig");
const host_settings = @import("host_settings.zig");

pub const socket_name = host_settings.socket_name;

const legacy_lock_name = "rui.lock";

/// Bounded so `D/rui.sock` fits Darwin's 104-byte `sun_path`.
pub const Path = host_settings.OsBytes(host_settings.max_runtime_dir_bytes);

pub const Interface = union(enum) {
    derived: Path,
    configured: Path,

    pub fn init(directory: []const u8) !Interface {
        var buffer: [runtime_directory.max_runtime_directory_bytes]u8 = undefined;
        return within(try runtime_directory.runtimeDirectory(&buffer), directory);
    }

    fn within(runtime: []const u8, directory: []const u8) !Interface {
        var bytes: Path = .{};
        try bytes.set(directory);
        const parent = std.fs.path.dirname(directory) orelse "";
        return if (std.mem.eql(u8, parent, runtime) and derivedName(std.fs.path.basename(directory)))
            .{ .derived = bytes }
        else
            .{ .configured = bytes };
    }

    pub fn path(self: *const Interface) []const u8 {
        return switch (self.*) {
            inline else => |*bytes| bytes.slice(),
        };
    }
};

fn derivedName(name: []const u8) bool {
    if (name.len != 32) return false;
    for (name) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

const Held = struct {
    dir: std.Io.Dir,

    fn clearSocket(self: *const Held, io: std.Io) !void {
        const stat = self.dir.statFile(io, socket_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (stat.kind != .unix_domain_socket) return error.UnexpectedSocketPath;
        self.dir.deleteFile(io, socket_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn dissolve(self: *Held, io: std.Io, interface: *const Interface) !Teardown {
        defer self.release(io);
        const legacy = takeLegacyLock(self.dir.handle) catch |err| switch (err) {
            error.LegacyLockHeld => return .busy,
            else => return err,
        };
        defer if (legacy) |fd| {
            _ = c.close(fd);
        };
        try self.clearSocket(io);
        if (legacy != null) self.dir.deleteFile(io, legacy_lock_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        if (interface.* == .derived and namesDirectory(io, interface.path(), self.dir.handle)) std.Io.Dir.cwd().deleteDir(io, interface.path()) catch |err| switch (err) {
            error.FileNotFound, error.DirNotEmpty => {},
            else => return err,
        };
        return .done;
    }

    fn release(self: *Held, io: std.Io) void {
        self.dir.close(io);
        self.* = undefined;
    }
};

const Teardown = enum { done, busy };

const LockResult = union(enum) {
    held: Held,
    busy,
    absent,
    unusable: anyerror,
};

const Stage = enum { created, opened, checked, refused };
fn noPauseHook(_: Stage) void {}
var pause_hook: if (builtin.is_test) *const fn (Stage) void else void = if (builtin.is_test) noPauseHook else {};
inline fn pauseAt(stage: Stage) void {
    if (builtin.is_test) pause_hook(stage);
}

fn lockVerified(io: std.Io, directory: []const u8) LockResult {
    const dir = openDirectory(directory) catch |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .{ .unusable = err },
    };
    var kept = false;
    defer if (!kept) dir.close(io);
    privateDirectory(dir.handle) catch |err| return .{ .unusable = err };
    pauseAt(.opened);
    switch (std.posix.errno(std.posix.system.flock(dir.handle, std.posix.LOCK.EX | std.posix.LOCK.NB))) {
        .SUCCESS => {},
        .AGAIN => return .busy,
        else => return .{ .unusable = error.EndpointLockFailed },
    }
    // flock belongs to an inode: a D replaced since our open proves nothing.
    if (!namesDirectory(io, directory, dir.handle)) return .busy;
    switch (legacyState(dir.handle)) {
        .absent, .free => {},
        .held => return .busy,
        .unusable => return .{ .unusable = error.UnexpectedEndpointNode },
    }
    pauseAt(.checked);
    kept = true;
    return .{ .held = .{ .dir = dir } };
}

fn openDirectory(directory: []const u8) !std.Io.Dir {
    const fd = try std.posix.openat(std.Io.Dir.cwd().handle, directory, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0);
    return .{ .handle = fd };
}

fn privateDirectory(fd: std.posix.fd_t) !void {
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0) return error.EndpointStatFailed;
    if (stat.st_mode & c.S_IFMT != c.S_IFDIR or stat.st_uid != c.geteuid()) return error.UnexpectedEndpointNode;
    if (stat.st_mode & 0o077 != 0) return error.InsecureDirectoryPermissions;
}

fn namesDirectory(io: std.Io, directory: []const u8, fd: std.posix.fd_t) bool {
    var held: c.struct_stat = undefined;
    if (c.fstat(fd, &held) != 0) return false;
    const current = openDirectory(directory) catch return false;
    defer current.close(io);
    var named: c.struct_stat = undefined;
    return c.fstat(current.handle, &named) == 0 and held.st_dev == named.st_dev and held.st_ino == named.st_ino;
}

const Legacy = enum { absent, free, held, unusable };

fn legacyState(dir: std.posix.fd_t) Legacy {
    const fd = std.posix.openat(dir, legacy_lock_name, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .unusable,
    };
    defer _ = c.close(fd);
    return switch (std.posix.errno(std.posix.system.flock(fd, std.posix.LOCK.SH | std.posix.LOCK.NB))) {
        .SUCCESS => .free,
        .AGAIN => .held,
        else => .unusable,
    };
}

fn takeLegacyLock(dir: std.posix.fd_t) !?std.posix.fd_t {
    const fd = std.posix.openat(dir, legacy_lock_name, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer _ = c.close(fd);
    switch (std.posix.errno(std.posix.system.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB))) {
        .SUCCESS => return fd,
        .AGAIN => return error.LegacyLockHeld,
        else => return error.EndpointLockFailed,
    }
}

pub const Endpoint = struct {
    io: std.Io,
    interface: Interface,
    held: ?Held,

    pub fn socketPath(self: *const Endpoint, buffer: *[std.Io.net.UnixAddress.max_len]u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ self.interface.path(), socket_name });
    }

    pub fn listen(self: *Endpoint, options: std.Io.net.UnixAddress.ListenOptions) !std.Io.net.Server {
        const held = &self.held.?;
        if (!namesDirectory(self.io, self.interface.path(), held.dir.handle)) return error.EndpointLost;
        try held.clearSocket(self.io);
        var buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const address = try std.Io.net.UnixAddress.init(try self.socketPath(&buffer));
        var server = try address.listen(self.io, options);
        errdefer server.deinit(self.io);
        // A directory descriptor names the socket the bind just made, whatever
        // happens to the path; D is private, so the window before is too.
        if (c.fchmodat(held.dir.handle, socket_name, 0o600, 0) != 0) return error.SocketProtectionFailed;
        return server;
    }

    pub fn unbind(self: *Endpoint) !void {
        if (self.held) |*held| try held.clearSocket(self.io);
    }

    pub fn retire(self: *Endpoint) !void {
        var held = self.held orelse return;
        self.held = null;
        _ = try held.dissolve(self.io, &self.interface);
    }
};

/// How long a claim waits out a holder of D's lock whose socket does not
/// answer. A census, a starting Host's neighbour sweep and an occupancy probe
/// each hold the lock for a few system calls; this covers a loaded machine
/// descheduling one of them, and a starting Host reaching its bind.
const silent_holder_patience_ns = 2 * std.time.ns_per_s;

pub fn claim(io: std.Io, interface: Interface) error{ RuntimeDirectoryInUse, RuntimeDirectoryUnusable }!Endpoint {
    return claimUntil(io, interface, std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds + silent_holder_patience_ns);
}

fn claimUntil(io: std.Io, interface: Interface, until: i96) error{ RuntimeDirectoryInUse, RuntimeDirectoryUnusable }!Endpoint {
    while (true) {
        createDirectory(io, &interface) catch return error.RuntimeDirectoryUnusable;
        pauseAt(.created);
        const serving = switch (lockVerified(io, interface.path())) {
            .held => |value| {
                var held = value;
                if (c.futimens(held.dir.handle, null) != 0) {
                    held.release(io);
                    return error.RuntimeDirectoryUnusable;
                }
                return .{ .io = io, .interface = interface, .held = held };
            },
            .unusable => return error.RuntimeDirectoryUnusable,
            .busy => answers(&interface),
            .absent => false,
        };
        pauseAt(.refused);
        switch (afterRefusal(serving, std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds, until)) {
            .in_use => return error.RuntimeDirectoryInUse,
            .retry => std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch return error.RuntimeDirectoryInUse,
        }
    }
}

/// A held lock proves only that something holds it (docs/contracts/host.md):
/// only a socket that answers proves another Host serves D, so any other
/// holder, or a D a sweep just removed, is retried until `until`.
fn afterRefusal(serving: bool, now: i96, until: i96) enum { in_use, retry } {
    return if (serving or now >= until) .in_use else .retry;
}

/// Nonblocking, as Linux blocks a connect to a full accept queue, and a full
/// queue has a Host listening behind it all the same.
fn answers(interface: *const Interface) bool {
    var address: std.c.sockaddr.un = .{ .path = @splat(0) };
    const named = std.fmt.bufPrint(&address.path, "{s}/{s}", .{ interface.path(), socket_name }) catch return false;
    if (named.len == address.path.len) return false;
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    if (c.fcntl(fd, c.F_SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return false;
    if (c.fcntl(fd, c.F_SETFL, @as(c_int, c.O_NONBLOCK)) != 0) return false;
    return switch (std.posix.errno(std.c.connect(fd, @ptrCast(&address), @sizeOf(std.c.sockaddr.un)))) {
        .SUCCESS, .AGAIN, .INPROGRESS => true,
        else => false,
    };
}

fn createDirectory(io: std.Io, interface: *const Interface) !void {
    const directory = interface.path();
    if (interface.* == .configured) {
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, directory, .{ .permissions = .fromMode(0o700) });
        dir.close(io);
        return;
    }
    const runtime = try std.Io.Dir.cwd().createDirPathOpen(io, std.fs.path.dirname(directory).?, .{ .permissions = .fromMode(0o700) });
    defer runtime.close(io);
    try privateDirectory(runtime.handle);
    runtime.createDir(io, std.fs.path.basename(directory), .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

pub const Sighting = enum {
    reclaimed,
    vanished,
    busy,
    unprovable,
};

pub fn inspect(io: std.Io, interface: *const Interface) Sighting {
    switch (lockVerified(io, interface.path())) {
        .held => |value| {
            var held = value;
            return switch (held.dissolve(io, interface) catch return .unprovable) {
                .done => .reclaimed,
                .busy => .busy,
            };
        },
        .busy => return .busy,
        .unusable => return .unprovable,
        .absent => return .vanished,
    }
}

pub const Occupancy = enum { held, free, absent, unusable };

const occupancy_attempts = 4;

pub fn occupancy(io: std.Io, directory: []const u8) Occupancy {
    for (0..occupancy_attempts) |_| {
        if (occupancyOnce(io, directory)) |result| return result;
    }
    return .unusable;
}

fn occupancyOnce(io: std.Io, directory: []const u8) ?Occupancy {
    const dir = openDirectory(directory) catch |err| return switch (err) {
        error.FileNotFound => .absent,
        else => .unusable,
    };
    defer dir.close(io);
    privateDirectory(dir.handle) catch return .unusable;
    pauseAt(.opened);
    switch (std.posix.errno(std.posix.system.flock(dir.handle, std.posix.LOCK.SH | std.posix.LOCK.NB))) {
        .SUCCESS => {},
        .AGAIN => return .held,
        else => return .unusable,
    }
    if (!namesDirectory(io, directory, dir.handle)) return null;
    return switch (legacyState(dir.handle)) {
        .absent, .free => .free,
        .held => .held,
        .unusable => .unusable,
    };
}

pub fn census(allocator: std.mem.Allocator, io: std.Io) ![][]u8 {
    var buffer: [runtime_directory.max_runtime_directory_bytes]u8 = undefined;
    return censusIn(allocator, io, try runtime_directory.runtimeDirectory(&buffer), null);
}

pub noinline fn sweepNeighbors(allocator: std.mem.Allocator, own: *const Endpoint) void {
    var buffer: [runtime_directory.max_runtime_directory_bytes]u8 = undefined;
    const runtime = runtime_directory.runtimeDirectory(&buffer) catch return;
    const found = censusIn(allocator, own.io, runtime, own.interface.path()) catch return;
    freeSockets(allocator, found);
}

pub fn freeSockets(allocator: std.mem.Allocator, sockets: []const []u8) void {
    for (sockets) |socket| allocator.free(socket);
    allocator.free(sockets);
}

fn censusIn(allocator: std.mem.Allocator, io: std.Io, runtime: []const u8, skip: ?[]const u8) ![][]u8 {
    const directory = std.Io.Dir.cwd().openDir(io, runtime, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.alloc([]u8, 0),
        else => return err,
    };
    defer directory.close(io);
    try privateDirectory(directory.handle);
    var found: std.ArrayList([]u8) = .empty;
    errdefer {
        for (found.items) |path| allocator.free(path);
        found.deinit(allocator);
    }
    var entries = directory.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory or !derivedName(entry.name)) continue;
        var interface: Interface = .{ .derived = .{} };
        var path_buffer: [Path.max_bytes]u8 = undefined;
        interface.derived.set(std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ runtime, entry.name }) catch continue) catch continue;
        if (skip != null and std.mem.eql(u8, skip.?, interface.path())) continue;
        switch (inspect(io, &interface)) {
            .reclaimed, .vanished => continue,
            .busy => if (!socketPresent(io, &interface)) continue,
            .unprovable => {},
        }
        try found.ensureUnusedCapacity(allocator, 1);
        found.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}/{s}", .{ interface.path(), socket_name }));
    }
    std.mem.sortUnstable([]u8, found.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return found.toOwnedSlice(allocator);
}

fn socketPresent(io: std.Io, interface: *const Interface) bool {
    const dir = openDirectory(interface.path()) catch return false;
    defer dir.close(io);
    _ = dir.statFile(io, socket_name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const socket_fixture = @import("socket_fixture.zig");
const testing = std.testing;

const Left = struct {
    directory: bool = true,
    legacy: bool = false,
    socket: ?std.Io.File.Kind = null,
    extra: bool = false,
};

fn leftIn(io: std.Io, directory: []const u8) !Left {
    const dir = std.Io.Dir.cwd().openDir(io, directory, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .directory = false },
        else => return err,
    };
    defer dir.close(io);
    var left: Left = .{};
    left.legacy = if (dir.statFile(io, legacy_lock_name, .{ .follow_symlinks = false })) |_| true else |_| false;
    left.socket = if (dir.statFile(io, socket_name, .{ .follow_symlinks = false })) |stat| stat.kind else |_| null;
    left.extra = if (dir.statFile(io, "extra", .{ .follow_symlinks = false })) |_| true else |_| false;
    return left;
}

const LockState = enum { free, held_elsewhere };
const LegacyFile = enum { absent, free, held_elsewhere };
const SocketState = enum { absent, socket, regular, symlink };

const Holders = struct {
    dir: ?std.Io.Dir = null,
    legacy: ?std.Io.File = null,

    fn release(self: Holders, io: std.Io) void {
        if (self.legacy) |file| file.close(io);
        if (self.dir) |dir| dir.close(io);
    }
};

fn expectFlock(fd: std.posix.fd_t) !void {
    try testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)));
}

fn arrange(io: std.Io, directory: []const u8, lock: LockState, legacy: LegacyFile, socket: SocketState, extra: bool) !Holders {
    (try std.Io.Dir.cwd().createDirPathOpen(io, directory, .{ .permissions = .fromMode(0o700) })).close(io);
    var holders: Holders = .{ .dir = try openDirectory(directory) };
    errdefer holders.release(io);
    const dir = holders.dir.?;
    if (lock == .held_elsewhere) try expectFlock(dir.handle);
    if (legacy != .absent) {
        const file = try dir.createFile(io, legacy_lock_name, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) });
        holders.legacy = file;
        if (legacy == .held_elsewhere) try expectFlock(file.handle);
    }
    switch (socket) {
        .absent => {},
        .socket => {
            var buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
            const address = try std.Io.net.UnixAddress.init(try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, socket_name }));
            var listener = try address.listen(io, .{});
            listener.deinit(io);
        },
        .regular => (try dir.createFile(io, socket_name, .{})).close(io),
        .symlink => try dir.symLink(io, "elsewhere", socket_name, .{}),
    }
    if (extra) (try dir.createFile(io, "extra", .{})).close(io);
    return holders;
}

fn acceptsConnection(io: std.Io, path: []const u8) bool {
    const address = std.Io.net.UnixAddress.init(path) catch return false;
    const stream = address.connect(io) catch return false;
    stream.close(io);
    return true;
}

const Actor = enum { census, host };

const OwnershipRow = struct {
    lock: ?LockState,
    legacy: LegacyFile = .absent,
    socket: SocketState = .absent,
    extra: bool = false,
    sighting: Sighting,
    after: Left,
    serves: enum { yes, in_use, unexpected_socket },
};

fn ownershipRow(io: std.Io, derived: *const Interface, row: OwnershipRow, actor: Actor) !void {
    const directory = derived.path();
    const holders: Holders = if (row.lock) |lock| try arrange(io, directory, lock, row.legacy, row.socket, row.extra) else .{};
    defer holders.release(io);
    if (actor == .census) {
        try testing.expectEqual(row.sighting, inspect(io, derived));
        try testing.expectEqual(row.after, try leftIn(io, directory));
        const again = inspect(io, derived);
        try testing.expect(again == row.sighting or (row.sighting == .reclaimed and again == .vanished));
        return;
    }
    // Its patience spent, a claim refuses every holder it cannot outwait.
    var endpoint = claimUntil(io, derived.*, 0) catch |err| {
        try testing.expectEqual(row.serves, .in_use);
        try testing.expectEqual(error.RuntimeDirectoryInUse, err);
        try testing.expectEqual(row.after, try leftIn(io, directory));
        return;
    };
    var listener = endpoint.listen(.{}) catch |err| {
        try testing.expectEqual(row.serves, .unexpected_socket);
        try testing.expectEqual(error.UnexpectedSocketPath, err);
        try testing.expectError(error.UnexpectedSocketPath, endpoint.retire());
        try testing.expectEqual(row.after, try leftIn(io, directory));
        try testing.expectEqual(Sighting.unprovable, inspect(io, derived));
        return;
    };
    try testing.expectEqual(row.serves, .yes);
    var socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
    const socket = try endpoint.socketPath(&socket_buffer);
    try testing.expect(acceptsConnection(io, socket));
    try testing.expectEqual(Sighting.busy, inspect(io, derived));
    try testing.expect(acceptsConnection(io, socket));
    listener.deinit(io);
    try endpoint.unbind();
    try testing.expectEqual(Sighting.busy, inspect(io, derived));
    try testing.expectEqual(Left{ .legacy = row.legacy != .absent, .extra = row.extra }, try leftIn(io, directory));
    try endpoint.retire();
    try endpoint.retire();
    try testing.expectEqual(if (row.extra) Left{ .extra = true } else Left{ .directory = false }, try leftIn(io, directory));
}

test "SH-11 only the holder of an interface directory's lock removes its endpoint" {
    const io = testing.io;
    var runtime = try socket_fixture.Directory.init();
    defer runtime.cleanup();
    const root = runtime.root[0..runtime.root_len];
    var directory_buffer: [Path.max_bytes]u8 = undefined;
    const directory = try std.fmt.bufPrint(&directory_buffer, "{s}/{s}", .{ root, "0123456789abcdef0123456789abcdef" });
    const derived = try Interface.within(root, directory);
    try testing.expect(derived == .derived);
    for ([_][]const u8{ "0123456789abcdef0123456789abcdeF", "0123456789abcdef", "rui.sock", "0123456789abcdef0123456789abcdef0" }) |name| {
        var other: [Path.max_bytes]u8 = undefined;
        try testing.expect(try Interface.within(root, try std.fmt.bufPrint(&other, "{s}/{s}", .{ root, name })) == .configured);
    }
    try testing.expect(try Interface.within(root, root) == .configured);

    const rows = [_]OwnershipRow{
        .{ .lock = null, .sighting = .vanished, .after = .{ .directory = false }, .serves = .yes },
        .{ .lock = .free, .sighting = .reclaimed, .after = .{ .directory = false }, .serves = .yes },
        .{ .lock = .free, .extra = true, .sighting = .reclaimed, .after = .{ .extra = true }, .serves = .yes },
        .{ .lock = .free, .socket = .socket, .sighting = .reclaimed, .after = .{ .directory = false }, .serves = .yes },
        .{ .lock = .free, .socket = .socket, .extra = true, .sighting = .reclaimed, .after = .{ .extra = true }, .serves = .yes },
        .{ .lock = .free, .socket = .regular, .sighting = .unprovable, .after = .{ .socket = .file }, .serves = .unexpected_socket },
        .{ .lock = .free, .socket = .symlink, .extra = true, .sighting = .unprovable, .after = .{ .socket = .sym_link, .extra = true }, .serves = .unexpected_socket },
        .{ .lock = .free, .legacy = .free, .sighting = .reclaimed, .after = .{ .directory = false }, .serves = .yes },
        .{ .lock = .free, .legacy = .free, .socket = .socket, .sighting = .reclaimed, .after = .{ .directory = false }, .serves = .yes },
        .{ .lock = .free, .legacy = .held_elsewhere, .sighting = .busy, .after = .{ .legacy = true }, .serves = .in_use },
        .{ .lock = .held_elsewhere, .sighting = .busy, .after = .{}, .serves = .in_use },
        .{ .lock = .held_elsewhere, .socket = .socket, .extra = true, .sighting = .busy, .after = .{ .socket = .unix_domain_socket, .extra = true }, .serves = .in_use },
        .{ .lock = .held_elsewhere, .socket = .regular, .sighting = .busy, .after = .{ .socket = .file }, .serves = .in_use },
    };
    for (rows) |row| for ([_]Actor{ .census, .host }) |actor| {
        errdefer std.debug.print("endpoint ownership row: {any} actor={s}\n", .{ row, @tagName(actor) });
        try ownershipRow(io, &derived, row, actor);
        try std.Io.Dir.cwd().deleteTree(io, directory);
    };

    const Caller = enum { claim, listen, inspect, occupancy, retire };
    const Step = enum { created, opened, checked, claimed };
    const Meddle = enum { none, replace, replace_every, remove, legacy_lock };
    const Outcome = enum { busy_then_reclaimed, busy_keeps_files, absent, unusable, held, claim_holds, listen_lost, replacement_survives };
    const Row = struct {
        caller: Caller,
        step: Step,
        meddle: Meddle,
        socket: SocketState = .absent,
        outcome: Outcome,
    };
    const interleavings = [_]Row{
        .{ .caller = .inspect, .step = .opened, .meddle = .replace, .outcome = .busy_then_reclaimed },
        .{ .caller = .occupancy, .step = .opened, .meddle = .remove, .outcome = .absent },
        .{ .caller = .occupancy, .step = .opened, .meddle = .replace_every, .outcome = .unusable },
        .{ .caller = .claim, .step = .created, .meddle = .remove, .outcome = .claim_holds },
        .{ .caller = .listen, .step = .claimed, .meddle = .remove, .outcome = .listen_lost },
        .{ .caller = .retire, .step = .claimed, .meddle = .replace, .outcome = .replacement_survives },
        .{ .caller = .inspect, .step = .checked, .meddle = .legacy_lock, .socket = .socket, .outcome = .busy_keeps_files },
        .{ .caller = .occupancy, .step = .opened, .meddle = .legacy_lock, .outcome = .held },
    };
    const Script = struct {
        var step: Step = .created;
        var meddle: Meddle = .none;
        var armed = false;
        var path: []const u8 = "";
        var legacy: ?std.Io.File = null;

        fn hook(stage: Stage) void {
            if (!armed or !std.mem.eql(u8, @tagName(step), @tagName(stage))) return;
            armed = meddle == .replace_every;
            switch (meddle) {
                .none => {},
                .replace, .replace_every => {
                    std.Io.Dir.cwd().deleteDir(testing.io, path) catch unreachable;
                    std.Io.Dir.cwd().createDir(testing.io, path, .fromMode(0o700)) catch unreachable;
                },
                .remove => std.Io.Dir.cwd().deleteDir(testing.io, path) catch unreachable,
                .legacy_lock => {
                    const dir = openDirectory(path) catch unreachable;
                    defer dir.close(testing.io);
                    const file = dir.createFile(testing.io, legacy_lock_name, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) }) catch unreachable;
                    expectFlock(file.handle) catch unreachable;
                    legacy = file;
                },
            }
        }
    };
    for (interleavings) |row| {
        errdefer std.debug.print("endpoint interleaving row: {any}\n", .{row});
        {
            (try arrange(io, directory, .free, .absent, row.socket, false)).release(io);
            Script.step = row.step;
            Script.meddle = row.meddle;
            Script.armed = row.step != .claimed and row.meddle != .none;
            Script.path = directory;
            pause_hook = Script.hook;
            defer {
                pause_hook = noPauseHook;
                Script.armed = false;
                if (Script.legacy) |file| file.close(io);
                Script.legacy = null;
            }
            switch (row.caller) {
                .claim => {
                    var endpoint = try claim(io, derived);
                    try testing.expectEqual(Sighting.busy, inspect(io, &derived));
                    try endpoint.retire();
                    try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
                },
                .listen => {
                    var endpoint = try claim(io, derived);
                    try std.Io.Dir.cwd().deleteDir(io, directory);
                    try testing.expectError(error.EndpointLost, endpoint.listen(.{}));
                    try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
                    try endpoint.retire();
                },
                .retire => {
                    var lost = try claim(io, derived);
                    try std.Io.Dir.cwd().deleteDir(io, directory);
                    var replacement = try claim(io, derived);
                    try testing.expectError(error.EndpointLost, lost.listen(.{}));
                    try lost.retire();
                    try testing.expectEqual(Left{}, try leftIn(io, directory));
                    var listener = try replacement.listen(.{});
                    listener.deinit(io);
                    try replacement.retire();
                    try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
                },
                .inspect => {
                    try testing.expectEqual(Sighting.busy, inspect(io, &derived));
                    if (row.outcome == .busy_then_reclaimed) {
                        try testing.expectEqual(Sighting.reclaimed, inspect(io, &derived));
                        try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
                    } else {
                        try testing.expectEqual(Left{ .socket = .unix_domain_socket, .legacy = true }, try leftIn(io, directory));
                    }
                },
                .occupancy => {
                    const expected: Occupancy = switch (row.outcome) {
                        .absent => .absent,
                        .unusable => .unusable,
                        .held => .held,
                        else => unreachable,
                    };
                    try testing.expectEqual(expected, occupancy(io, directory));
                },
            }
        }
        try std.Io.Dir.cwd().deleteTree(io, directory);
    }

    const Crash = enum { created, claimed, bound, socket_unlinked };
    for (std.enums.values(Crash)) |crash| {
        errdefer std.debug.print("endpoint crash point: {s}\n", .{@tagName(crash)});
        for ([_]bool{ true, false }) |census_first| {
            switch (crash) {
                .created, .socket_unlinked => (try arrange(io, directory, .free, .absent, .absent, false)).release(io),
                .claimed, .bound => {
                    var endpoint = try claim(io, derived);
                    if (crash == .bound) {
                        var listener = try endpoint.listen(.{});
                        listener.deinit(io);
                    }
                    endpoint.held.?.release(io);
                },
            }
            if (census_first) {
                try testing.expect(inspect(io, &derived) != .unprovable);
                try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
            } else {
                var endpoint = try claim(io, derived);
                var listener = try endpoint.listen(.{});
                listener.deinit(io);
                try endpoint.retire();
                try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
            }
        }
    }

    {
        var first = try claim(io, derived);
        try testing.expectError(error.RuntimeDirectoryInUse, claimUntil(io, derived, 0));
        var serving = try first.listen(.{});
        try testing.expectError(error.RuntimeDirectoryInUse, claim(io, derived));
        serving.deinit(io);
        try first.retire();
        var configured_buffer: [Path.max_bytes]u8 = undefined;
        const configured = try Interface.within(root, try std.fmt.bufPrint(&configured_buffer, "{s}/configured", .{root}));
        try testing.expect(configured == .configured);
        var endpoint = try claim(io, configured);
        var listener = try endpoint.listen(.{});
        listener.deinit(io);
        endpoint.held.?.release(io);
        try testing.expectEqual(Sighting.reclaimed, inspect(io, &configured));
        try testing.expectEqual(Left{}, try leftIn(io, configured.path()));
    }

    {
        const names = [_][]const u8{ "00000000000000000000000000000001", "00000000000000000000000000000002", "00000000000000000000000000000003", "00000000000000000000000000000004" };
        var paths: [names.len][Path.max_bytes]u8 = undefined;
        var interfaces: [names.len]Interface = undefined;
        for (names, &paths, &interfaces) |name, *buffer, *interface| interface.* = try Interface.within(root, try std.fmt.bufPrint(buffer, "{s}/{s}", .{ root, name }));
        const dead = try arrange(io, interfaces[0].path(), .free, .absent, .socket, false);
        defer dead.release(io);
        var live = try claim(io, interfaces[1]);
        var live_listener = try live.listen(.{});
        errdefer live_listener.deinit(io);
        const unprovable = try arrange(io, interfaces[2].path(), .free, .absent, .regular, false);
        defer unprovable.release(io);
        var starting = try claim(io, interfaces[3]);
        try runtime.dir.createDir(io, "not-an-endpoint", .fromMode(0o700));
        (try runtime.dir.createFile(io, "0123456789abcdef0123456789abcdef.sock", .{})).close(io);
        const found = try censusIn(testing.allocator, io, root, null);
        defer freeSockets(testing.allocator, found);
        try testing.expectEqual(@as(usize, 2), found.len);
        var expected: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        try testing.expectEqualStrings(try live.socketPath(&expected), found[0]);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{s}/{s}", .{ interfaces[2].path(), socket_name }), found[1]);
        try testing.expectEqual(Left{ .directory = false }, try leftIn(io, interfaces[0].path()));
        try testing.expect(acceptsConnection(io, found[0]));
        try testing.expectEqual(Left{}, try leftIn(io, interfaces[3].path()));
        _ = try runtime.dir.statFile(io, "not-an-endpoint", .{});
        _ = try runtime.dir.statFile(io, "0123456789abcdef0123456789abcdef.sock", .{});
        starting.held.?.release(io);
        const swept = try censusIn(testing.allocator, io, root, interfaces[3].path());
        defer freeSockets(testing.allocator, swept);
        try testing.expectEqual(@as(usize, 2), swept.len);
        try testing.expectEqual(Left{}, try leftIn(io, interfaces[3].path()));
        try testing.expectEqual(Sighting.reclaimed, inspect(io, &interfaces[3]));
        live_listener.deinit(io);
        try live.retire();
    }
}

const Cleaner = enum {
    /// Apple 110.clean-tmps (crontabs-54) and tmp_cleaner (macOS 14+, reported):
    /// `-type f` with every timestamp old, and `-type d -empty` with mtime old.
    /// Locks are ignored (E1, E3).
    darwin_find,
    /// systemd-tmpfiles before v242: ages everything except live sockets, and
    /// ignores locks (E9, E11).
    tmpfiles_pre242,
    /// v242 to v253: also skips a directory it cannot LOCK_EX, and everything below it (E9, E10).
    tmpfiles_242,
    /// v254 and later: also skips a non-directory it cannot LOCK_EX (E10).
    tmpfiles_254,

    /// The age a pass removes at: periodic's default for /tmp (E2) and systemd's (E7).
    fn ageNs(cleaner: Cleaner) i96 {
        const days: i96 = switch (cleaner) {
            .darwin_find => 3,
            .tmpfiles_pre242, .tmpfiles_242, .tmpfiles_254 => 10,
        };
        return days * std.time.ns_per_day;
    }
};

const Node = struct {
    kind: enum { directory, socket, regular },
    empty: bool = false,
    live: bool = false,
    locked: bool = false,
    old: bool = false,
};

fn cleanerRemoves(cleaner: Cleaner, node: Node) bool {
    if (!node.old) return false;
    if (node.kind == .socket and node.live) return false;
    if (node.locked) switch (cleaner) {
        .darwin_find, .tmpfiles_pre242 => {},
        .tmpfiles_242 => if (node.kind == .directory) return false,
        .tmpfiles_254 => return false,
    };
    return switch (node.kind) {
        .regular => true,
        .socket => cleaner != .darwin_find,
        .directory => node.empty,
    };
}

fn oldAt(cleaner: Cleaner, timestamp: std.Io.Timestamp, now: i96) bool {
    return timestamp.nanoseconds < now - cleaner.ageNs();
}

fn lockHeldElsewhere(fd: std.posix.fd_t) !bool {
    return switch (std.posix.errno(std.posix.system.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB))) {
        .SUCCESS => false,
        .AGAIN => true,
        else => error.EndpointLockFailed,
    };
}

fn directoryLocked(io: std.Io, directory: []const u8) !bool {
    const dir = try openDirectory(directory);
    defer dir.close(io);
    return lockHeldElsewhere(dir.handle);
}

fn applyCleaner(io: std.Io, cleaner: Cleaner, directory: []const u8) !bool {
    const now = std.Io.Clock.real.now(io).nanoseconds;
    const dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer dir.close(io);
    var remaining: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        var buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, entry.name });
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        const old = oldAt(cleaner, stat.mtime, now) and if (stat.atime) |atime| oldAt(cleaner, atime, now) else true;
        const node: Node = if (stat.kind == .unix_domain_socket)
            .{ .kind = .socket, .live = acceptsConnection(io, path), .old = old }
        else blk: {
            const file = try dir.openFile(io, entry.name, .{});
            defer file.close(io);
            break :blk .{ .kind = .regular, .locked = try lockHeldElsewhere(file.handle), .old = old };
        };
        if (cleanerRemoves(cleaner, node)) try dir.deleteFile(io, entry.name) else remaining += 1;
    }
    const node: Node = .{
        .kind = .directory,
        .empty = remaining == 0,
        .locked = try directoryLocked(io, directory),
        .old = oldAt(cleaner, (try dir.stat(io)).mtime, now),
    };
    if (!cleanerRemoves(cleaner, node)) return false;
    try std.Io.Dir.cwd().deleteDir(io, directory);
    return true;
}

/// Sets an open node's atime and mtime to the epoch, as a claim from days ago would have left them.
/// Its ctime is set to now by the kernel, which is why the model reads only atime and mtime.
fn backdate(fd: std.posix.fd_t) !void {
    const epoch = [2]c.timespec{ .{ .tv_sec = 0, .tv_nsec = 0 }, .{ .tv_sec = 0, .tv_nsec = 0 } };
    if (c.futimens(fd, &epoch) != 0) return error.BackdateFailed;
}

fn backdatePath(path: []const u8) !void {
    var buffer: [std.Io.net.UnixAddress.max_len + 1]u8 = undefined;
    if (path.len >= buffer.len) return error.BackdateFailed;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const epoch = [2]c.timespec{ .{ .tv_sec = 0, .tv_nsec = 0 }, .{ .tv_sec = 0, .tv_nsec = 0 } };
    if (c.utimensat(c.AT_FDCWD, buffer[0..path.len :0].ptr, &epoch, c.AT_SYMLINK_NOFOLLOW) != 0) return error.BackdateFailed;
}

test "SH-11 a claim waits out a lock holder that serves nothing and refuses one that serves" {
    // #2831: a starting Host's neighbour sweep held a dead Host's directory
    // lock past the claim's old 100 ms, and the Host that reopened its Store
    // was refused as if another Host owned it.
    for ([_]struct { serving: bool, now: i96, until: i96, after: @TypeOf(afterRefusal(false, 0, 0)) }{
        .{ .serving = false, .now = 0, .until = 2, .after = .retry },
        .{ .serving = false, .now = 1, .until = 2, .after = .retry },
        .{ .serving = false, .now = 2, .until = 2, .after = .in_use },
        .{ .serving = true, .now = 0, .until = 2, .after = .in_use },
        .{ .serving = true, .now = 2, .until = 2, .after = .in_use },
    }) |row| try testing.expectEqual(row.after, afterRefusal(row.serving, row.now, row.until));

    const io = testing.io;
    var runtime = try socket_fixture.Directory.init();
    defer runtime.cleanup();
    const root = runtime.root[0..runtime.root_len];
    var directory_buffer: [Path.max_bytes]u8 = undefined;
    const derived = try Interface.within(root, try std.fmt.bufPrint(&directory_buffer, "{s}/{s}", .{ root, "0123456789abcdef0123456789abcdef" }));
    const Script = struct {
        var holder: ?Holders = null;
        var refusals: usize = 0;
        fn hook(stage: Stage) void {
            if (stage != .refused) return;
            refusals += 1;
            // The sweep finishes only after the claim has seen its lock, as a
            // descheduled sweep does: it dissolves the dead endpoint.
            var held = holder orelse return;
            holder = null;
            held.release(testing.io);
            std.Io.Dir.cwd().deleteTree(testing.io, derived_path) catch unreachable;
        }
        var derived_path: []const u8 = "";
    };
    Script.derived_path = derived.path();
    Script.holder = try arrange(io, derived.path(), .held_elsewhere, .absent, .socket, false);
    pause_hook = Script.hook;
    defer pause_hook = noPauseHook;
    var endpoint = try claim(io, derived);
    try testing.expect(Script.refusals >= 1);
    var listener = try endpoint.listen(.{});
    listener.deinit(io);
    try endpoint.retire();
    try testing.expectEqual(Left{ .directory = false }, try leftIn(io, derived.path()));

    // Probes nobody accepts fill a small queue; a full queue never blocks the claim.
    var first = try claim(io, derived);
    defer first.retire() catch {};
    var full = try first.listen(.{ .kernel_backlog = 1 });
    defer full.deinit(io);
    for (0..8) |_| _ = answers(&derived);
    try testing.expectError(error.RuntimeDirectoryInUse, claimUntil(io, derived, 0));
}

test "SH-121 no OS temp cleaner's rules remove a node of a live endpoint" {
    const io = testing.io;
    var runtime = try socket_fixture.Directory.init();
    defer runtime.cleanup();
    const root = runtime.root[0..runtime.root_len];
    var directory_buffer: [Path.max_bytes]u8 = undefined;
    const directory = try std.fmt.bufPrint(&directory_buffer, "{s}/{s}", .{ root, "0123456789abcdef0123456789abcdef" });
    const derived = try Interface.within(root, directory);

    const Phase = enum { claimed, claimed_over_old, claimed_stalled, bound, unbound, old_legacy_lock };
    for (std.enums.values(Phase)) |phase| for (std.enums.values(Cleaner)) |cleaner| {
        errdefer std.debug.print("endpoint cleaner row: phase={s} cleaner={s}\n", .{ @tagName(phase), @tagName(cleaner) });
        if (phase == .old_legacy_lock) {
            {
                const holders = try arrange(io, directory, .free, .held_elsewhere, .absent, false);
                defer holders.release(io);
                try backdate(holders.legacy.?.handle);
                try backdate(holders.dir.?.handle);
                _ = try applyCleaner(io, cleaner, directory);
            }
            try testing.expectEqual(cleaner == .tmpfiles_254, (try leftIn(io, directory)).legacy);
            try std.Io.Dir.cwd().deleteTree(io, directory);
            continue;
        }
        if (phase == .claimed_over_old) {
            (try arrange(io, directory, .free, .absent, .absent, false)).release(io);
            const old = try openDirectory(directory);
            defer old.close(io);
            try backdate(old.handle);
        }
        var endpoint = try claim(io, derived);
        if (phase == .claimed_over_old) {
            const probe = try std.Io.Dir.cwd().openDir(io, directory, .{});
            defer probe.close(io);
            try testing.expect((try probe.stat(io)).mtime.nanoseconds != 0);
        }
        var listener: ?std.Io.net.Server = null;
        switch (phase) {
            .claimed, .claimed_over_old, .claimed_stalled, .old_legacy_lock => {},
            .bound => listener = try endpoint.listen(.{}),
            .unbound => {
                var served = try endpoint.listen(.{});
                served.deinit(io);
                try endpoint.unbind();
            },
        }
        if (phase == .claimed_stalled or phase == .bound) try backdate(endpoint.held.?.dir.handle);
        if (phase == .bound) {
            var socket_path_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
            try backdatePath(try std.fmt.bufPrint(&socket_path_buffer, "{s}/{s}", .{ directory, socket_name }));
        }
        const removed = try applyCleaner(io, cleaner, directory);
        if (removed) {
            try testing.expectEqual(Phase.claimed_stalled, phase);
            try testing.expect(cleaner == .darwin_find or cleaner == .tmpfiles_pre242);
            try testing.expectError(error.EndpointLost, endpoint.listen(.{}));
            try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
            try endpoint.retire();
            continue;
        }
        switch (phase) {
            .claimed, .claimed_over_old, .claimed_stalled => {
                var served = try endpoint.listen(.{});
                var socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
                try testing.expect(acceptsConnection(io, try endpoint.socketPath(&socket_buffer)));
                try testing.expectEqual(Sighting.busy, inspect(io, &derived));
                served.deinit(io);
                try endpoint.unbind();
            },
            .bound => {
                var socket_buffer: [std.Io.net.UnixAddress.max_len]u8 = undefined;
                try testing.expect(acceptsConnection(io, try endpoint.socketPath(&socket_buffer)));
                try testing.expectEqual(Sighting.busy, inspect(io, &derived));
                listener.?.deinit(io);
                try endpoint.unbind();
            },
            .unbound => try testing.expectEqual(Sighting.busy, inspect(io, &derived)),
            .old_legacy_lock => unreachable,
        }
        try endpoint.retire();
        try testing.expectEqual(Left{ .directory = false }, try leftIn(io, directory));
    };
}
