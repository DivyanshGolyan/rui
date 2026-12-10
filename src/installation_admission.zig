const std = @import("std");

pub const Version = @import("upgrade_status.zig").Version;

pub fn Selection(comptime Released: type) type {
    return union(enum) { absent, ineligible, source, unknown_managed, released: Released };
}

pub const Intent = enum { released_upgrade, released_install, intentional_source };

pub const Refusal = error{ InvalidReleaseExecutable, ReleaseExecutableVersionMismatch, IneligibleInstallation };

pub fn admitCandidate(intent: Intent, candidate: Selection(Version), expected: ?Version) Refusal!void {
    if (intent == .intentional_source) return;
    if (candidate != .released) return error.InvalidReleaseExecutable;
    const version = expected orelse return error.InvalidReleaseExecutable;
    if (candidate.released.order(version) != .eq) return error.ReleaseExecutableVersionMismatch;
}

pub fn Publication(comptime Kept: type) type {
    return union(enum) { replace, keep_selected: Kept };
}

pub fn publication(comptime Released: type, intent: Intent, selection: Selection(Released), comptime version: fn (Released) Version, prepared: ?Version) Refusal!Publication(Released) {
    if (intent == .intentional_source) return .replace;
    const offered = prepared orelse return error.InvalidReleaseExecutable;
    switch (selection) {
        .ineligible => return error.IneligibleInstallation,
        .source, .unknown_managed, .absent => if (intent == .released_upgrade) return error.IneligibleInstallation,
        .released => |selected| if (offered.order(version(selected)) != .gt) return .{ .keep_selected = selected },
    }
    return .replace;
}

fn sameVersion(version: Version) Version {
    return version;
}

const older: Version = .{ .schema = 60, .patch = 4 };
const prepared_version: Version = .{ .schema = 60, .patch = 5 };
const newer_patch: Version = .{ .schema = 60, .patch = 6 };
const newer_schema: Version = .{ .schema = 61, .patch = 0 };
const older_schema_higher_patch: Version = .{ .schema = 59, .patch = 9 };

test "a published candidate is the prepared release unless the source is intentional" {
    const cases = [_]struct { intent: Intent, candidate: Selection(Version), expected: ?Version, refusal: ?Refusal }{
        .{ .intent = .released_upgrade, .candidate = .{ .released = prepared_version }, .expected = prepared_version, .refusal = null },
        .{ .intent = .released_install, .candidate = .{ .released = prepared_version }, .expected = prepared_version, .refusal = null },
        .{ .intent = .released_upgrade, .candidate = .{ .released = newer_patch }, .expected = prepared_version, .refusal = error.ReleaseExecutableVersionMismatch },
        .{ .intent = .released_install, .candidate = .{ .released = older }, .expected = prepared_version, .refusal = error.ReleaseExecutableVersionMismatch },
        .{ .intent = .released_upgrade, .candidate = .{ .released = prepared_version }, .expected = null, .refusal = error.InvalidReleaseExecutable },
        .{ .intent = .released_install, .candidate = .source, .expected = prepared_version, .refusal = error.InvalidReleaseExecutable },
        .{ .intent = .released_upgrade, .candidate = .unknown_managed, .expected = prepared_version, .refusal = error.InvalidReleaseExecutable },
        .{ .intent = .released_upgrade, .candidate = .absent, .expected = null, .refusal = error.InvalidReleaseExecutable },
        .{ .intent = .released_install, .candidate = .ineligible, .expected = prepared_version, .refusal = error.InvalidReleaseExecutable },
        .{ .intent = .intentional_source, .candidate = .source, .expected = null, .refusal = null },
        .{ .intent = .intentional_source, .candidate = .unknown_managed, .expected = prepared_version, .refusal = null },
        .{ .intent = .intentional_source, .candidate = .{ .released = newer_schema }, .expected = prepared_version, .refusal = null },
    };
    for (cases) |case| {
        if (case.refusal) |refusal| {
            try std.testing.expectError(refusal, admitCandidate(case.intent, case.candidate, case.expected));
        } else try admitCandidate(case.intent, case.candidate, case.expected);
    }
}

test "a release replaces the selection only when it is newer, and an upgrade needs a released selection" {
    const Expected = union(enum) { publication: Publication(Version), refusal: Refusal };
    const cases = [_]struct { intent: Intent, selection: Selection(Version), prepared: ?Version, expected: Expected }{
        .{ .intent = .released_upgrade, .selection = .{ .released = older }, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_upgrade, .selection = .{ .released = older_schema_higher_patch }, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_upgrade, .selection = .{ .released = prepared_version }, .prepared = prepared_version, .expected = .{ .publication = .{ .keep_selected = prepared_version } } },
        .{ .intent = .released_upgrade, .selection = .{ .released = newer_patch }, .prepared = prepared_version, .expected = .{ .publication = .{ .keep_selected = newer_patch } } },
        .{ .intent = .released_install, .selection = .{ .released = newer_schema }, .prepared = prepared_version, .expected = .{ .publication = .{ .keep_selected = newer_schema } } },
        .{ .intent = .released_install, .selection = .{ .released = older }, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_install, .selection = .absent, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_install, .selection = .source, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_install, .selection = .unknown_managed, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .released_upgrade, .selection = .absent, .prepared = prepared_version, .expected = .{ .refusal = error.IneligibleInstallation } },
        .{ .intent = .released_upgrade, .selection = .source, .prepared = prepared_version, .expected = .{ .refusal = error.IneligibleInstallation } },
        .{ .intent = .released_upgrade, .selection = .unknown_managed, .prepared = prepared_version, .expected = .{ .refusal = error.IneligibleInstallation } },
        .{ .intent = .released_upgrade, .selection = .ineligible, .prepared = prepared_version, .expected = .{ .refusal = error.IneligibleInstallation } },
        .{ .intent = .released_install, .selection = .ineligible, .prepared = prepared_version, .expected = .{ .refusal = error.IneligibleInstallation } },
        .{ .intent = .released_install, .selection = .{ .released = older }, .prepared = null, .expected = .{ .refusal = error.InvalidReleaseExecutable } },
        .{ .intent = .released_upgrade, .selection = .ineligible, .prepared = null, .expected = .{ .refusal = error.InvalidReleaseExecutable } },
        .{ .intent = .intentional_source, .selection = .ineligible, .prepared = null, .expected = .{ .publication = .replace } },
        .{ .intent = .intentional_source, .selection = .{ .released = newer_schema }, .prepared = prepared_version, .expected = .{ .publication = .replace } },
        .{ .intent = .intentional_source, .selection = .absent, .prepared = null, .expected = .{ .publication = .replace } },
    };
    for (cases) |case| {
        switch (case.expected) {
            .publication => |expected| try std.testing.expectEqual(expected, try publication(Version, case.intent, case.selection, sameVersion, case.prepared)),
            .refusal => |refusal| try std.testing.expectError(refusal, publication(Version, case.intent, case.selection, sameVersion, case.prepared)),
        }
    }
}
