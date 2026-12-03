//! Signs a release's SHA256SUMS during publication (.github/workflows/release.yml):
//!
//!     zig run --dep release_signature -Mroot=release/sign.zig -Mrelease_signature=src/release_signature.zig -- DIR
//!
//! reads the hex seed from RUI_RELEASE_SIGNING_SEED, refuses one that does not derive the public key
//! built into Rui, and writes DIR/SHA256SUMS.sig. Upgrade test fixtures pass `--fixture` first to sign
//! with the public fixture seed instead.

const std = @import("std");
const signature = @import("release_signature");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const fixture = args.len == 3 and std.mem.eql(u8, args[1], "--fixture");
    if (args.len != 2 and !fixture) fail("usage: sign [--fixture] DIR", .{});
    const signer: signature.Signer = if (fixture) .fixture else .published;
    const seed = if (fixture) signature.fixture_seed else releaseSeed(init.environ_map);

    var dir = try std.Io.Dir.cwd().openDir(io, args[args.len - 1], .{});
    defer dir.close(io);
    const sums = try dir.readFileAlloc(io, "SHA256SUMS", arena, .limited(1024 * 1024));
    const pair: signature.KeyPair = .fromSeed(seed);
    const signed = pair.sign(sums);
    const public_key = signer.publicKey();
    signature.verify(&public_key, sums, &signed) catch fail("the seed does not derive the public key in src/release_signature.key", .{});
    try dir.writeFile(io, .{ .sub_path = signature.signature_name, .data = &signed });
}

fn releaseSeed(environ: *const std.process.Environ.Map) [signature.seed_length]u8 {
    const hex = environ.get("RUI_RELEASE_SIGNING_SEED") orelse fail("RUI_RELEASE_SIGNING_SEED is not set", .{});
    var seed: [signature.seed_length]u8 = undefined;
    const decoded = std.fmt.hexToBytes(&seed, std.mem.trim(u8, hex, " \t\r\n")) catch fail("RUI_RELEASE_SIGNING_SEED is not hex", .{});
    if (decoded.len != seed.len) fail("RUI_RELEASE_SIGNING_SEED must be {d} bytes of hex", .{seed.len});
    return seed;
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}
