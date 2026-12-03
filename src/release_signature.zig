//! What makes a published SHA256SUMS genuine: an ML-DSA-87 signature (FIPS 204, CNSA 2.0's level)
//! over its exact bytes, published beside it as `SHA256SUMS.sig`. Release publication signs with the
//! seed only the `release` environment holds; an installed Rui verifies with the public key it was
//! built with, so an update no longer rests on the download site's RSA or elliptic-curve certificate.

const std = @import("std");

const MlDsa = std.crypto.sign.mldsa.MLDSA87;

/// FIPS 204 context string: binds a signature to this use, so no other message this key might sign
/// can pass as a release digest list.
const context = "rui release SHA256SUMS";

pub const signature_name = "SHA256SUMS.sig";

/// Whose signature a release must carry. Published releases carry the release key's, whose public
/// half is built in here. Loopback test endpoints (`RUI_TEST_UPGRADE_RELEASES_URL`) carry the fixture
/// key's: its seed is public, which grants nothing, since only a local process can serve loopback.
pub const Signer = enum {
    published,
    fixture,

    pub fn publicKey(self: Signer) [public_key_length]u8 {
        return switch (self) {
            .published => published_key,
            .fixture => KeyPair.fromSeed(fixture_seed).publicKey(),
        };
    }
};

pub const fixture_seed: [seed_length]u8 = @splat(0x46);

/// From the first signed release's publication summary; `release/sign.zig` refuses a seed that does
/// not derive it, so the key cannot change without a commit that changes this file.
const published_key: [public_key_length]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var key: [public_key_length]u8 = undefined;
    const hex = std.mem.trim(u8, @embedFile("release_signature.key"), " \n");
    if ((std.fmt.hexToBytes(&key, hex) catch @compileError("release_signature.key is not hex")).len != key.len)
        @compileError("release_signature.key is not an ML-DSA-87 public key");
    break :blk key;
};
pub const signature_length = MlDsa.Signature.encoded_length;
pub const public_key_length = MlDsa.PublicKey.encoded_length;
pub const seed_length = 32;

pub const KeyPair = struct {
    inner: MlDsa.KeyPair,

    /// The release key is generated as 32 random bytes (FIPS 204's ξ), so the whole secret fits in one
    /// hex-encoded Actions secret and any FIPS 204 implementation derives the same key from it.
    pub fn fromSeed(seed: [seed_length]u8) KeyPair {
        return .{ .inner = MlDsa.KeyPair.generateDeterministic(seed) catch unreachable };
    }

    pub fn publicKey(self: *const KeyPair) [public_key_length]u8 {
        return self.inner.public_key.toBytes();
    }

    /// Deterministic (FIPS 204's hedged variant needs randomness the signing job does not otherwise read).
    pub fn sign(self: *const KeyPair, sums: []const u8) [signature_length]u8 {
        const signature = self.inner.signWithContext(sums, null, context) catch unreachable;
        return signature.toBytes();
    }
};

pub const VerifyError = error{InvalidReleaseSignature};

pub fn verify(public_key: *const [public_key_length]u8, sums: []const u8, signature: []const u8) VerifyError!void {
    if (signature.len != signature_length) return error.InvalidReleaseSignature;
    const key = MlDsa.PublicKey.fromBytes(public_key.*) catch return error.InvalidReleaseSignature;
    const decoded = MlDsa.Signature.fromBytes(signature[0..signature_length].*) catch return error.InvalidReleaseSignature;
    decoded.verifyWithContext(sums, key, context) catch return error.InvalidReleaseSignature;
}

test "a release signature verifies only the exact digest list under the key that signed it" {
    const sums = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  rui-0.1.0-linux-x86_64.tar.gz\n";
    const pair: KeyPair = .fromSeed(@splat(7));
    const public_key = pair.publicKey();
    const signature = pair.sign(sums);
    try verify(&public_key, sums, &signature);

    for (0..sums.len) |index| {
        var changed = sums.*;
        changed[index] ^= 1;
        try std.testing.expectError(error.InvalidReleaseSignature, verify(&public_key, &changed, &signature));
    }
    for (0..signature_length) |index| {
        var changed = signature;
        changed[index] ^= 1;
        try std.testing.expectError(error.InvalidReleaseSignature, verify(&public_key, sums, &changed));
    }
    const other_key = KeyPair.fromSeed(@splat(8)).publicKey();
    const without_context = (pair.inner.signWithContext(sums, null, "") catch unreachable).toBytes();
    const Case = struct { key: *const [public_key_length]u8, sums: []const u8, signature: []const u8 };
    for ([_]Case{
        .{ .key = &other_key, .sums = sums, .signature = &signature },
        .{ .key = &public_key, .sums = sums, .signature = &without_context },
        .{ .key = &public_key, .sums = sums, .signature = signature[0 .. signature_length - 1] },
        .{ .key = &public_key, .sums = sums, .signature = "" },
        .{ .key = &public_key, .sums = sums ++ "\n", .signature = &signature },
    }) |case| try std.testing.expectError(error.InvalidReleaseSignature, verify(case.key, case.sums, case.signature));
}
