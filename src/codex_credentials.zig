const diagnostic = @import("diagnostic.zig");
const std = @import("std");
const private_file = @import("private_file.zig");
const policy = @import("codex_credential_policy.zig");
const test_poll = @import("test_poll");

const io = std.Io.Threaded.global_single_threaded.io();

pub const max_account_id_bytes = policy.max_account_id_bytes;
pub const max_token_bytes = policy.max_token_bytes;
pub const max_file_bytes = policy.max_file_bytes;
pub const State = policy.State;
pub const Evidence = diagnostic.Evidence;
pub const Record = policy.Record;

pub const Scratch = struct {
    file: [max_file_bytes + 1]u8 = undefined,
    current: Record = undefined,
};

pub const Lease = struct {
    file: private_file.Locked,
    record: Record,
    email: policy.Email = .{},
    renewal: ?diagnostic.Fact = null,

    pub fn release(self: *Lease) void {
        self.record.wipe();
        self.file.close();
    }

    pub fn routingOwner(self: *const Lease) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(&.{@intFromBool(self.record.fedramp)});
        hash.update(self.record.account_id.slice());
        return hash.finalResult();
    }

    pub fn accountEmail(self: *const Lease) []const u8 {
        return self.email.slice();
    }

    fn readAccount(self: *Lease, admission: Admission) void {
        policy.emailOf(self.record.id_token.slice(), admission.claims, &self.email) catch {
            self.email = .{};
        };
    }

    fn select(self: *const Lease, admission: Admission) !policy.Selection {
        if (admission.fixture_endpoint) try policy.requireFixtureClient(&self.record);
        return policy.select(&self.record, admission.synthetic, nowSeconds(admission.io), admission.claims);
    }

    fn launchCheck(self: *const Lease, admission: Admission) !void {
        try policy.launchCheck(&self.record, admission.synthetic, nowSeconds(admission.io), admission.claims);
    }
};

pub const Admission = struct {
    io: std.Io,
    synthetic: bool,
    fixture_endpoint: bool,
    claims: *policy.ClaimScratch,
};

pub fn nowSeconds(clock_io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.Timestamp.now(clock_io, .real).raw.nanoseconds, std.time.ns_per_s));
}

pub fn leaseInto(path: []const u8, destination: *Lease, scratch: *Scratch) !void {
    var fact: diagnostic.Fact = .{};
    try leaseObserved(path, destination, scratch, &fact);
}

fn leaseObserved(path: []const u8, destination: *Lease, scratch: *Scratch, fact: *diagnostic.Fact) !void {
    fact.cause = .{ .credential = .read };
    destination.renewal = null;
    var reached_lock = false;
    destination.file = private_file.Locked.open(io, path, .shared, &reached_lock) catch |err| {
        if (reached_lock) fact.cause = .{ .credential = .lock };
        return err;
    };
    errdefer destination.file.close();
    try readObserved(&destination.file, &destination.record, &scratch.file, fact);
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(&destination.record));
    fact.cause = .{ .credential = .read };
    try private_file.syncDirectory(destination.file.parent);
    fact.cause = .{ .credential = .validation };
    policy.requireReady(&destination.record) catch |err| {
        fact.cause = .{ .credential = .login_required };
        return err;
    };
}

pub fn acquireInto(path: []const u8, destination: *Lease, scratch: *Scratch, admission: Admission, evidence: *diagnostic.Evidence, context: anytype, refresh: anytype) !void {
    try leaseObserved(path, destination, scratch, &evidence.primary);
    const selection = destination.select(admission) catch |err| {
        destination.release();
        return err;
    };
    if (selection == .refresh) {
        const generation = destination.record.generation;
        destination.release();
        evidence.primary.cause = .{ .credential = .renewal };
        try refresh(context, generation);
        try leaseObserved(path, destination, scratch, &evidence.primary);
    }
    errdefer destination.release();
    try destination.launchCheck(admission);
    destination.renewal = evidence.renewal;
    destination.readAccount(admission);
}

pub fn loadInto(path: []const u8, destination: *Record, scratch: *Scratch) !void {
    var file = try private_file.Locked.open(io, path, .shared, null);
    defer file.close();
    try readRecord(&file, destination, &scratch.file);
    errdefer std.crypto.secureZero(u8, std.mem.asBytes(destination));
    try private_file.syncDirectory(file.parent);
}

pub fn readSnapshotInto(path: []const u8, destination: *Record, scratch: *Scratch) !bool {
    const bytes = try private_file.read(io, path, &scratch.file) orelse return false;
    defer std.crypto.secureZero(u8, bytes);
    try policy.parseInto(bytes, destination);
    return true;
}

pub fn install(path: []const u8, record: *Record, expected_generation: ?u64, scratch: *Scratch) !void {
    try policy.validateReplacement(record);
    var file = try private_file.Locked.open(io, path, .exclusive, null);
    defer file.close();

    const current: ?*const Record = if (readRecord(&file, &scratch.current, &scratch.file)) |_|
        &scratch.current
    else |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (current != null) std.crypto.secureZero(u8, std.mem.asBytes(&scratch.current));
    const admitted = try policy.admitReplacement(current, record, expected_generation);
    const previous = record.generation;
    record.generation = admitted;
    errdefer record.generation = previous;
    try publishRecord(&file, record, &scratch.file);
}

pub fn exchangeObserved(path: []const u8, expected_generation: u64, scratch: *Scratch, replacement: *Record, evidence: *diagnostic.Evidence, context: anytype, exchange: anytype) !bool {
    evidence.renewal = .{ .cause = .{ .credential = .read }, .effect = .excluded };
    const fact = &evidence.renewal.?;
    var reached_lock = false;
    var file = private_file.Locked.open(io, path, .exclusive, &reached_lock) catch |err| {
        if (reached_lock) fact.cause = .{ .credential = .lock };
        return err;
    };
    defer file.close();
    const record = &scratch.current;
    try readObserved(&file, record, &scratch.file, fact);
    defer std.crypto.secureZero(u8, std.mem.asBytes(record));
    const claim = policy.claimRefresh(record, expected_generation) catch |err| {
        fact.cause = .{ .credential = .login_required };
        return err;
    };
    if (claim == .superseded) {
        fact.* = .{ .cause = .unknown, .effect = .excluded };
        return false;
    }
    fact.cause = .{ .credential = .publication };
    try publishRecord(&file, record, &scratch.file);
    defer std.crypto.secureZero(u8, std.mem.asBytes(replacement));
    fact.cause = .{ .credential = .validation };
    exchange(context, record, replacement) catch |err| {
        if (policy.refreshUnsent(err)) {
            errdefer evidence.cleanup = .{ .credential = .publication };
            try policy.apply(record, .refresh_rolled_back);
            try publishRecord(&file, record, &scratch.file);
        }
        return err;
    };
    fact.cause = .{ .credential = .validation };
    replacement.generation = try policy.admitReplacement(record, replacement, expected_generation);
    fact.cause = .{ .credential = .publication };
    try publishRecord(&file, replacement, &scratch.file);
    fact.* = .{ .cause = .unknown, .effect = .committed };
    return true;
}

pub fn signOut(path: []const u8, scratch: *Scratch, context: anytype, revoke: anytype) !bool {
    var file = try private_file.Locked.open(io, path, .exclusive, null);
    defer file.close();
    const record = &scratch.current;
    readRecord(&file, record, &scratch.file) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(record));
    if (record.state == .signed_out) return false;
    try revoke(context, record);
    try policy.signOut(record);
    try publishRecord(&file, record, &scratch.file);
    return true;
}

fn readRecord(file: *private_file.Locked, destination: *Record, buffer: *[max_file_bytes + 1]u8) !void {
    var fact: diagnostic.Fact = .{};
    try readObserved(file, destination, buffer, &fact);
}

fn readObserved(file: *private_file.Locked, destination: *Record, buffer: *[max_file_bytes + 1]u8, fact: *diagnostic.Fact) !void {
    fact.cause = .{ .credential = .read };
    const bytes = try file.read(buffer);
    defer std.crypto.secureZero(u8, bytes);
    fact.cause = .{ .credential = .validation };
    try policy.parseInto(bytes, destination);
}

fn publishRecord(file: *private_file.Locked, record: *const Record, buffer: *[max_file_bytes + 1]u8) !void {
    const bytes = buffer[0..max_file_bytes];
    const encoded = policy.encode(record, bytes) catch |err| {
        std.crypto.secureZero(u8, bytes);
        return err;
    };
    defer std.crypto.secureZero(u8, bytes[0..encoded.len]);
    var renamed = false;
    return file.publish(encoded, .replace, null, &renamed);
}

fn testRecord(account: []const u8, generation: u64) !Record {
    var result: Record = .{ .generation = generation, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 1234, .refreshed_at = 1_750_000_000 };
    try result.account_id.set(account);
    try result.id_token.set("aaa.bbb.ccc");
    try result.access_token.set("aaa.bbb.ccc");
    try result.refresh_token.set("private-refresh");
    return result;
}

fn testLoad(path: []const u8, scratch: *Scratch) !*const Record {
    try loadInto(path, &scratch.current, scratch);
    return &scratch.current;
}

fn testPath(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    var private = try tmp.dir.createDirPathOpen(io, "private", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true },
    });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    return std.fmt.bufPrint(buffer, "{s}/private/{s}", .{ root[0..len], name });
}

test "installed local credential status completes under the exclusive mutation lock" {
    var scratch: Scratch = undefined;
    const auth = @import("codex_auth.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var record = try testRecord(auth.fixture_account_id, 0);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
    try record.id_token.set(auth.fixture_id_token);
    try record.access_token.set(auth.fixture_access_token);
    record.expires_at = 4_102_444_800;
    try install(path, &record, null, &scratch);
    var private = try tmp.dir.openDir(io, "private", .{});
    defer private.close(io);
    var before_buffer: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &before_buffer);
    const before = try private.readFile(io, "auth", &before_buffer);
    const Worker = struct {
        path: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        configured: ?auth.LocalStatus = null,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.configured = auth.localStatus(self.path, 4_102_444_799) catch |err| result: {
                self.failure = err;
                break :result null;
            };
            self.done.store(true, .release);
        }
    };
    const lock = try private.openFile(io, ".auth.lock", .{ .mode = .read_write, .lock = .exclusive });
    var worker: Worker = .{ .path = path };
    const thread = std.Thread.spawn(.{}, Worker.run, .{&worker}) catch |err| {
        lock.close(io);
        return err;
    };
    test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(2)), &worker.done, test_poll.isSet) catch {};
    const completed_while_locked = worker.done.load(.acquire);
    lock.close(io);
    thread.join();
    try std.testing.expect(completed_while_locked);
    try std.testing.expectEqual(@as(?anyerror, null), worker.failure);
    try std.testing.expectEqual(@as(?auth.LocalStatus, .configured), worker.configured);
    var after_buffer: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &after_buffer);
    try std.testing.expectEqualStrings(before, try private.readFile(io, "auth", &after_buffer));
}

test "renewal retains exchange effect when publication or rollback fails" {
    const Exchange = struct {
        dir: std.Io.Dir,
        evidence: *diagnostic.Evidence,
        answered: bool,

        fn run(self: @This(), current: *const Record, replacement: *Record) !void {
            try self.dir.symLink(io, "auth", "private/.auth.tmp", .{});
            if (!self.answered) {
                self.evidence.renewal = .{ .cause = .{ .transport = .proxy }, .effect = .excluded };
                return error.RefreshRequestNotSent;
            }
            self.evidence.renewal = .{ .cause = .{ .credential = .validation }, .status = 200, .effect = .answered };
            replacement.* = current.*;
            replacement.state = .ready;
        }
    };
    for ([_]bool{ true, false }) |answered| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var scratch: Scratch = undefined;
        var built: Record = undefined;
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try testPath(&tmp, "auth", &path_buffer);
        var original = try testRecord("acct", 0);
        try install(path, &original, null, &scratch);
        var evidence: diagnostic.Evidence = .{};
        const context: Exchange = .{ .dir = tmp.dir, .evidence = &evidence, .answered = answered };
        try std.testing.expectError(error.SymLinkLoop, exchangeObserved(path, 1, &scratch, &built, &evidence, context, Exchange.run));
        try std.testing.expectEqual(State.refresh_pending, (try testLoad(path, &scratch)).state);
        const expected: diagnostic.Evidence = if (answered)
            .{ .renewal = .{ .cause = .{ .credential = .publication }, .effect = .answered, .status = 200 } }
        else
            .{ .renewal = .{ .cause = .{ .transport = .proxy }, .effect = .excluded }, .cleanup = .{ .credential = .publication } };
        try std.testing.expectEqualDeep(expected, evidence);
    }
}

test "a rejected refresh replacement leaves the claim pending until login" {
    var built: Record = undefined;
    var scratch: Scratch = undefined;
    var evidence: diagnostic.Evidence = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var original = try testRecord("acct", 0);
    try install(path, &original, null, &scratch);
    try std.testing.expectError(error.AccountMismatch, exchangeObserved(path, 1, &scratch, &built, &evidence, {}, struct {
        fn change(_: void, current: *const Record, replacement: *Record) !void {
            replacement.* = current.*;
            replacement.fedramp = !current.fedramp;
            replacement.state = .ready;
        }
    }.change));
    const pending = try testLoad(path, &scratch);
    try std.testing.expectEqual(State.refresh_pending, pending.state);
    try std.testing.expectEqual(@as(u64, 1), pending.generation);
    try std.testing.expect(!pending.fedramp);
    var selected: Lease = undefined;
    try std.testing.expectError(error.RefreshRequiresLogin, leaseInto(path, &selected, &scratch));
    var changed = original;
    changed.fedramp = true;
    try install(path, &changed, null, &scratch);
    try leaseInto(path, &selected, &scratch);
    defer selected.release();
    try std.testing.expectEqual(@as(u64, 2), selected.record.generation);
    try std.testing.expect(selected.record.fedramp);
}

test "only a refresh proven not sent leaves the sign-in due for renewal and permits a later exchange" {
    var built: Record = undefined;
    var scratch: Scratch = undefined;
    var evidence: diagnostic.Evidence = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var original = try testRecord("acct", 0);
    try install(path, &original, null, &scratch);
    inline for (.{ error.RefreshRequestNotSent, error.RefreshUnreachable }) |unsent| {
        try std.testing.expectError(unsent, exchangeObserved(path, 1, &scratch, &built, &evidence, {}, struct {
            fn fail(_: void, _: *const Record, _: *Record) !void {
                return unsent;
            }
        }.fail));
        try std.testing.expectEqual(State.renewal_due, (try testLoad(path, &scratch)).state);
    }
    var ready: Lease = undefined;
    try leaseInto(path, &ready, &scratch);
    try std.testing.expectEqual(@as(u64, 1), ready.record.generation);
    try std.testing.expectEqualStrings(original.refresh_token.slice(), ready.record.refresh_token.slice());
    ready.release();
    try std.testing.expect(try exchangeObserved(path, 1, &scratch, &built, &evidence, {}, struct {
        fn succeed(_: void, current: *const Record, replacement: *Record) !void {
            replacement.* = current.*;
            replacement.state = .ready;
            try replacement.refresh_token.set("rotated");
        }
    }.succeed));
    var rotated: Lease = undefined;
    try leaseInto(path, &rotated, &scratch);
    defer rotated.release();
    try std.testing.expectEqual(@as(u64, 2), rotated.record.generation);
    try std.testing.expectEqualStrings("rotated", rotated.record.refresh_token.slice());
}

test "a token another Host found rejected right after this Host's renewal is not launched" {
    var scratch: Scratch = undefined;
    var claims: policy.ClaimScratch = undefined;
    var evidence: diagnostic.Evidence = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var original = try testRecord(policy.fixture_account_id, 0);
    try original.id_token.set(policy.fixture_id_token);
    try original.access_token.set(policy.fixture_access_token);
    original.expires_at = 4_102_444_800;
    try install(path, &original, null, &scratch);
    const Hosts = struct {
        path: []const u8,
        evidence: *diagnostic.Evidence,

        fn issuerUnreachable(_: void, _: *const Record, _: *Record) !void {
            return error.RefreshUnreachable;
        }

        fn renew(_: void, current: *const Record, replacement: *Record) !void {
            replacement.* = current.*;
            try policy.apply(replacement, .replacement_ready);
        }

        fn renewThenReject(self: @This(), generation: u64) !void {
            var own: Scratch = undefined;
            var built: Record = undefined;
            try std.testing.expect(try exchangeObserved(self.path, generation, &own, &built, self.evidence, {}, renew));
            try std.testing.expectError(error.RefreshUnreachable, exchangeObserved(self.path, generation + 1, &own, &built, self.evidence, {}, issuerUnreachable));
        }
    };
    var built: Record = undefined;
    try std.testing.expectError(error.RefreshUnreachable, exchangeObserved(path, 1, &scratch, &built, &evidence, {}, Hosts.issuerUnreachable));
    var lease: Lease = undefined;
    const admission: Admission = .{ .io = io, .synthetic = false, .fixture_endpoint = false, .claims = &claims };
    try std.testing.expectError(error.RefreshUnreachable, acquireInto(path, &lease, &scratch, admission, &evidence, Hosts{ .path = path, .evidence = &evidence }, Hosts.renewThenReject));
    const left = try testLoad(path, &scratch);
    try std.testing.expectEqual(@as(u64, 2), left.generation);
    try std.testing.expectEqual(State.renewal_due, left.state);
}

test "a lease's routing owner is the digest of its region flag and account" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var record = try testRecord("acct", 0);
    try install(path, &record, null, &scratch);
    var lease: Lease = undefined;
    try leaseInto(path, &lease, &scratch);
    defer lease.release();
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "589ee60337adcfaf3f1425cb24c89f50a31829e18c9bec0e0d91a59d857e31d0");
    try std.testing.expectEqualSlices(u8, &expected, &lease.routingOwner());
}

test "a sign-out revokes the committed tokens under the lock, then leaves only the issued client" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "chatgpt", &path_buffer);
    const Seen = struct {
        refresh: [64]u8 = undefined,
        len: usize = 0,
        calls: usize = 0,
        fn revoke(self: *@This(), current: *const Record) !void {
            self.calls += 1;
            @memcpy(self.refresh[0..current.refresh_token.len], current.refresh_token.slice());
            self.len = current.refresh_token.len;
        }
        fn abandon(_: *@This(), _: *const Record) !void {
            return error.FixtureRequiresSyntheticCredential;
        }
    };
    var seen: Seen = .{};
    try std.testing.expect(!try signOut(path, &scratch, &seen, Seen.revoke));
    try std.testing.expectEqual(@as(usize, 0), seen.calls);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "private/chatgpt", .{}));

    var record = try testRecord("acct", 0);
    try record.client_id.set("oaiapp_made_up");
    try record.access_token.set("e30.eyJleHAiOjQxMDI0NDQ4MDB9.c2ln");
    record.expires_at = 4_102_444_800;
    try install(path, &record, null, &scratch);

    try std.testing.expectError(error.FixtureRequiresSyntheticCredential, signOut(path, &scratch, &seen, Seen.abandon));
    try std.testing.expectEqual(State.ready, (try testLoad(path, &scratch)).state);

    try std.testing.expect(try signOut(path, &scratch, &seen, Seen.revoke));
    try std.testing.expectEqual(@as(usize, 1), seen.calls);
    try std.testing.expectEqualStrings("private-refresh", seen.refresh[0..seen.len]);
    const after = try testLoad(path, &scratch);
    try std.testing.expectEqual(State.signed_out, after.state);
    try std.testing.expectEqual(@as(u64, 2), after.generation);
    try std.testing.expectEqualStrings("oaiapp_made_up", after.client_id.slice());
    try std.testing.expectEqual(@as(usize, 0), after.refresh_token.len);
    var lease: Lease = undefined;
    try std.testing.expectError(error.SignedOut, leaseInto(path, &lease, &scratch));
    try std.testing.expect(!try signOut(path, &scratch, &seen, Seen.revoke));
    try std.testing.expectEqual(@as(usize, 1), seen.calls);
    try install(path, &record, null, &scratch);
    try std.testing.expectEqual(@as(u64, 3), (try testLoad(path, &scratch)).generation);
}

test "sent or uncertain refresh failures retain pending and refuse another exchange" {
    inline for (.{ error.TransportFailed, error.ResponseTooLong, error.RefreshTokenReused, error.InvalidTokenResponse }) |failure| {
        var scratch: Scratch = undefined;
        var evidence: diagnostic.Evidence = .{};
        var built: Record = undefined;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try testPath(&tmp, "auth", &path_buffer);
        var original = try testRecord("acct", 0);
        try install(path, &original, null, &scratch);
        const Exchange = struct {
            fn fail(_: void, _: *const Record, _: *Record) !void {
                return failure;
            }
        };
        try std.testing.expectError(failure, exchangeObserved(path, 1, &scratch, &built, &evidence, {}, Exchange.fail));
        var pending_lease: Lease = undefined;
        try std.testing.expectError(error.RefreshRequiresLogin, leaseInto(path, &pending_lease, &scratch));
        try std.testing.expectError(error.RefreshRequiresLogin, exchangeObserved(path, 1, &scratch, &built, &evidence, {}, Exchange.fail));
        const pending = try testLoad(path, &scratch);
        try std.testing.expectEqual(State.refresh_pending, pending.state);
        try std.testing.expectEqual(@as(u64, 1), pending.generation);
    }
}

test "unsafe paths and credential aliases fail closed" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var record = try testRecord("acct", 0);
    try std.testing.expectError(error.PathMustBeAbsolute, install("relative", &record, null, &scratch));
    record.state = .refresh_pending;
    try std.testing.expectError(error.InstallMustBeReady, install("relative", &record, null, &scratch));
    record.state = .ready;
    var private = try tmp.dir.openDir(io, "private", .{});
    defer private.close(io);
    try private.symLink(io, "missing", "auth", .{});
    try std.testing.expectError(error.SymLinkLoop, install(path, &record, null, &scratch));
}

test "a symlinked ancestor is followed and a symlinked parent is refused" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = try testPath(&tmp, "auth", &path_buffer);
    const root = std.fs.path.dirname(std.fs.path.dirname(real).?).?;
    try tmp.dir.symLink(io, ".", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "private", "alias", .{ .is_directory = true });
    var record = try testRecord("acct", 0);
    var through_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const through = try std.fmt.bufPrint(&through_buffer, "{s}/link/private/auth", .{root});
    try install(through, &record, null, &scratch);
    try std.testing.expectEqual(@as(u64, 1), (try testLoad(real, &scratch)).generation);
    var alias_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const alias = try std.fmt.bufPrint(&alias_buffer, "{s}/alias/auth", .{root});
    if (testLoad(alias, &scratch)) |_| return error.TestUnexpectedResult else |_| {}
}

test "releasing a lease wipes its secrets and writes nothing past them" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var record = try testRecord("acct", 0);
    try install(path, &record, null, &scratch);
    var lease: Lease = undefined;
    try leaseInto(path, &lease, &scratch);
    const token = &lease.record.refresh_token;
    const read = token.len;
    try std.testing.expectEqualStrings("private-refresh", token.slice());
    @memset(token.bytes[read..], 0x5a);
    lease.release();
    try std.testing.expect(std.mem.allEqual(u8, token.bytes[0..read], 0));
    try std.testing.expect(std.mem.allEqual(u8, token.bytes[read..], 0x5a));
    try std.testing.expect(std.mem.allEqual(u8, lease.record.access_token.bytes[0.."aaa.bbb.ccc".len], 0));
}

test "private file, lock, directory, and abandoned temp are validated" {
    var scratch: Scratch = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    var record = try testRecord("acct", 0);
    try install(path, &record, null, &scratch);
    for ([_][]const u8{ "private/auth", "private/.auth.lock" }) |name|
        try std.testing.expectEqual(@as(u16, 0o600), (try tmp.dir.statFile(io, name, .{})).permissions.toMode() & 0o777);
    var private = try tmp.dir.openDir(io, "private", .{ .iterate = true });
    defer private.close(io);
    const file = try private.openFile(io, "auth", .{ .mode = .read_write });
    var selected: Lease = undefined;
    var fact: diagnostic.Fact = .{ .effect = .excluded };
    try file.setPermissions(io, .fromMode(0o644));
    try std.testing.expectError(error.InsecureCredentialFile, leaseObserved(path, &selected, &scratch, &fact));
    try std.testing.expectEqualDeep(diagnostic.Cause{ .credential = .read }, fact.cause);
    try std.testing.expectError(error.InsecureCredentialFile, testLoad(path, &scratch));
    try file.setPermissions(io, .fromMode(0o600));
    file.close(io);
    const lock = try private.openFile(io, ".auth.lock", .{ .mode = .read_write });
    try lock.setPermissions(io, .fromMode(0o644));
    try std.testing.expectError(error.InsecureCredentialFile, leaseObserved(path, &selected, &scratch, &fact));
    try std.testing.expectEqualDeep(diagnostic.Cause{ .credential = .lock }, fact.cause);
    try std.testing.expectError(error.InsecureCredentialFile, testLoad(path, &scratch));
    try lock.setPermissions(io, .fromMode(0o600));
    lock.close(io);
    try private.symLink(io, "auth", ".auth.tmp", .{});
    try std.testing.expectError(error.SymLinkLoop, install(path, &record, null, &scratch));
    try std.testing.expectEqual(@as(u64, 1), (try testLoad(path, &scratch)).generation);
    try std.testing.expectEqual(@as(u64, 1), record.generation);
    try private.deleteFile(io, ".auth.tmp");
    try private.setPermissions(io, .fromMode(0o755));
    try std.testing.expectError(error.InsecureCredentialDirectory, testLoad(path, &scratch));
    try private.setPermissions(io, .fromMode(0o700));
}
