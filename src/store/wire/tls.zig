const std = @import("std");
const shared = @import("tls_client");
const c = shared.c;

pub const Trust = shared.Trust;
pub const ContextError = shared.TrustError || error{OutOfMemory};
pub const HostKind = shared.HostKind;

pub const max_record_bytes = 16 * 1024 + 2048 + 5;

pub const ChannelBinding = @import("scram.zig").ChannelBinding;

pub const Wire = struct {
    in: []const u8,
    in_used: usize = 0,
    out: []u8,
    out_used: usize = 0,
};

pub const Context = struct {
    ctx: *c.SSL_CTX,
    bio_method: *c.BIO_METHOD,

    pub fn init(trust: Trust) ContextError!Context {
        var context = try create();
        errdefer context.deinit();
        try shared.loadTrust(context.ctx, trust);
        return context;
    }

    pub fn initMysqlEncryptedOnly() ContextError!Context {
        const context = try create();
        c.SSL_CTX_set_verify(context.ctx, c.SSL_VERIFY_NONE, null);
        return context;
    }

    pub fn verifiesPeer(self: *const Context) bool {
        return c.SSL_CTX_get_verify_mode(self.ctx) != c.SSL_VERIFY_NONE;
    }

    fn create() ContextError!Context {
        const ctx = shared.newContext() orelse return error.OutOfMemory;
        errdefer c.SSL_CTX_free(ctx);
        const method = c.BIO_meth_new(c.BIO_get_new_index() | c.BIO_TYPE_SOURCE_SINK, "store wire") orelse return error.OutOfMemory;
        if (c.BIO_meth_set_write(method, bioWrite) != 1 or
            c.BIO_meth_set_read(method, bioRead) != 1 or
            c.BIO_meth_set_ctrl(method, bioCtrl) != 1 or
            c.BIO_meth_set_create(method, bioCreate) != 1)
        {
            c.BIO_meth_free(method);
            return error.OutOfMemory;
        }
        return .{ .ctx = ctx, .bio_method = method };
    }

    pub fn deinit(self: *Context) void {
        c.SSL_CTX_free(self.ctx);
        c.BIO_meth_free(self.bio_method);
        self.* = undefined;
    }
};

pub const Progress = enum { done, want_read, want_write, untrusted_peer, failed };

pub const Transfer = union(enum) {
    bytes: usize,
    want_read,
    want_write,
    closed,
};

pub const Session = struct {
    ssl: *c.SSL,
    bio: *c.BIO,

    pub fn init(context: *const Context, host: []const u8, kind: HostKind) error{ OutOfMemory, InvalidHost }!Session {
        var host_z: [shared.max_host_bytes + 1]u8 = undefined;
        if (host.len > shared.max_host_bytes or std.mem.indexOfScalar(u8, host, 0) != null) return error.InvalidHost;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        const ssl = c.SSL_new(context.ctx) orelse return error.OutOfMemory;
        errdefer c.SSL_free(ssl);
        const bio = c.BIO_new(context.bio_method) orelse return error.OutOfMemory;
        c.SSL_set_bio(ssl, bio, bio);
        if (!shared.nameHost(ssl, host_z[0..host.len :0], kind, !context.verifiesPeer())) return error.InvalidHost;
        c.SSL_set_connect_state(ssl);
        return .{ .ssl = ssl, .bio = bio };
    }

    pub fn deinit(self: *Session) void {
        c.SSL_free(self.ssl);
        self.* = undefined;
    }

    pub fn handshake(self: *Session, wire: *Wire) Progress {
        self.attach(wire);
        defer self.detach();
        const result = c.SSL_do_handshake(self.ssl);
        if (result == 1) return .done;
        return switch (c.SSL_get_error(self.ssl, result)) {
            c.SSL_ERROR_WANT_READ => .want_read,
            c.SSL_ERROR_WANT_WRITE => .want_write,
            else => if (c.SSL_get_verify_mode(self.ssl) != c.SSL_VERIFY_NONE and c.SSL_get_verify_result(self.ssl) != c.X509_V_OK) .untrusted_peer else .failed,
        };
    }

    pub fn write(self: *Session, wire: *Wire, plain: []const u8) Transfer {
        self.attach(wire);
        defer self.detach();
        var count: usize = 0;
        if (c.SSL_write_ex(self.ssl, plain.ptr, plain.len, &count) == 1) return .{ .bytes = count };
        return self.status();
    }

    pub fn read(self: *Session, wire: *Wire, plain: []u8) Transfer {
        self.attach(wire);
        defer self.detach();
        var count: usize = 0;
        if (c.SSL_read_ex(self.ssl, plain.ptr, plain.len, &count) == 1) return .{ .bytes = count };
        return self.status();
    }

    pub fn channelBinding(self: *const Session) ?ChannelBinding {
        const cert = c.SSL_get0_peer_certificate(self.ssl) orelse return null;
        var digest_nid: c_int = c.NID_undef;
        if (c.OBJ_find_sigid_algs(c.X509_get_signature_nid(cert), &digest_nid, null) != 1) return null;
        if (digest_nid == c.NID_md5 or digest_nid == c.NID_sha1) digest_nid = c.NID_sha256;
        const digest = c.EVP_get_digestbynid(digest_nid) orelse return null;
        var binding: ChannelBinding = .{ .buffer = undefined, .len = 0 };
        comptime std.debug.assert(binding.buffer.len >= c.EVP_MAX_MD_SIZE);
        var len: c_uint = 0;
        if (c.X509_digest(cert, digest, &binding.buffer, &len) != 1) return null;
        binding.len = @intCast(len);
        return binding;
    }

    fn attach(self: *Session, wire: *Wire) void {
        c.ERR_clear_error();
        c.BIO_set_data(self.bio, wire);
    }

    fn detach(self: *Session) void {
        c.BIO_set_data(self.bio, null);
    }

    fn status(self: *Session) Transfer {
        return switch (c.SSL_get_error(self.ssl, 0)) {
            c.SSL_ERROR_WANT_READ => .want_read,
            c.SSL_ERROR_WANT_WRITE => .want_write,
            else => .closed,
        };
    }
};

fn wireOf(bio: ?*c.BIO) *Wire {
    return @ptrCast(@alignCast(c.BIO_get_data(bio).?));
}

fn bioWrite(bio: ?*c.BIO, data: [*c]const u8, length: c_int) callconv(.c) c_int {
    c.BIO_clear_flags(bio, c.BIO_FLAGS_RWS | c.BIO_FLAGS_SHOULD_RETRY);
    const wire = wireOf(bio);
    const count = @min(@as(usize, @intCast(length)), wire.out.len - wire.out_used);
    if (count == 0) {
        c.BIO_set_flags(bio, c.BIO_FLAGS_WRITE | c.BIO_FLAGS_SHOULD_RETRY);
        return -1;
    }
    @memcpy(wire.out[wire.out_used..][0..count], data[0..count]);
    wire.out_used += count;
    return @intCast(count);
}

fn bioRead(bio: ?*c.BIO, buffer: [*c]u8, length: c_int) callconv(.c) c_int {
    c.BIO_clear_flags(bio, c.BIO_FLAGS_RWS | c.BIO_FLAGS_SHOULD_RETRY);
    const wire = wireOf(bio);
    const count = @min(@as(usize, @intCast(length)), wire.in.len - wire.in_used);
    if (count == 0) {
        c.BIO_set_flags(bio, c.BIO_FLAGS_READ | c.BIO_FLAGS_SHOULD_RETRY);
        return -1;
    }
    @memcpy(buffer[0..count], wire.in[wire.in_used..][0..count]);
    wire.in_used += count;
    return @intCast(count);
}

fn bioCtrl(_: ?*c.BIO, command: c_int, _: c_long, _: ?*anyopaque) callconv(.c) c_long {
    return @intFromBool(command == c.BIO_CTRL_FLUSH);
}

fn bioCreate(bio: ?*c.BIO) callconv(.c) c_int {
    c.BIO_set_init(bio, 1);
    return 1;
}
