const std = @import("std");
const media = @import("input_media.zig");

pub const Failure = union(enum) {
    source: anyerror,
    capture: anyerror,
    store: anyerror,
};

pub const Fault = enum { rejected, storage_full, superseded, suppressed, uncertain };
pub const storage_failed_text = "The Host's scratch storage filled while saving this result.";

fn errorOf(failure: Failure) anyerror {
    return switch (failure) {
        inline else => |value| value,
    };
}

const Control = enum { superseded, suppressed };

fn control(err: anyerror) ?Control {
    return switch (err) {
        error.SupersededByControl => .superseded,
        error.HostDispatchSuppressed => .suppressed,
        else => null,
    };
}

const Evidence = enum { rejected, storage_full, uncertain };

fn evidence(failure: Failure) Evidence {
    return switch (failure) {
        .source => .rejected,
        .store => .uncertain,
        .capture => |err| blk: {
            if (err == error.ScratchCapacityExceeded) break :blk .storage_full;
            if (err == error.ImageFileChanged or err == error.InvalidBase64) break :blk .rejected;
            inline for (@typeInfo(media.Error).error_set.error_names.?) |name| {
                if (err == @field(anyerror, name)) break :blk .rejected;
            }
            break :blk .uncertain;
        },
    };
}

pub fn classify(failure: Failure) Fault {
    if (control(errorOf(failure))) |held| return switch (held) {
        .superseded => .superseded,
        .suppressed => .suppressed,
    };
    return switch (evidence(failure)) {
        .rejected => .rejected,
        .storage_full => .storage_full,
        .uncertain => .uncertain,
    };
}

pub const StoreFailure = enum { fence, unsettled, stopped, unproven };

pub fn storeFailure(store_fenced: bool, err: anyerror) StoreFailure {
    if (store_fenced) return .fence;
    const held = control(err) orelse return .unproven;
    return switch (held) {
        .suppressed => .unsettled,
        .superseded => .stopped,
    };
}

pub const Unproven = enum { fails_call, fences_host };

pub const Settlement = union(enum) {
    fence,
    unsettled,
    stopped,
    storage_full,
    failed: anyerror,
    uncertain,
};

pub fn settlement(store_fenced: bool, failure: Failure, unproven: Unproven) Settlement {
    const err = errorOf(failure);
    return switch (storeFailure(store_fenced, err)) {
        .fence => .fence,
        .unsettled => .unsettled,
        .stopped => .stopped,
        .unproven => switch (evidence(failure)) {
            .rejected => .{ .failed = err },
            .storage_full => .storage_full,
            .uncertain => switch (unproven) {
                .fails_call => .{ .failed = err },
                .fences_host => .uncertain,
            },
        },
    };
}

test "media, capacity and control errors across origins" {
    inline for (@typeInfo(media.Error).error_set.error_names.?) |name| {
        const err = @field(anyerror, name);
        try std.testing.expectEqual(Fault.rejected, classify(.{ .source = err }));
        try std.testing.expectEqual(Fault.rejected, classify(.{ .capture = err }));
        try std.testing.expectEqual(Fault.uncertain, classify(.{ .store = err }));
    }
    inline for (.{ error.ImageFileChanged, error.InvalidBase64 }) |err| {
        try std.testing.expectEqual(Fault.rejected, classify(.{ .source = err }));
        try std.testing.expectEqual(Fault.rejected, classify(.{ .capture = err }));
        try std.testing.expectEqual(Fault.uncertain, classify(.{ .store = err }));
    }
    try std.testing.expectEqual(Fault.rejected, classify(.{ .source = error.ScratchCapacityExceeded }));
    try std.testing.expectEqual(Fault.storage_full, classify(.{ .capture = error.ScratchCapacityExceeded }));
    try std.testing.expectEqual(Fault.uncertain, classify(.{ .store = error.ScratchCapacityExceeded }));
    inline for (.{ .{ error.SupersededByControl, Fault.superseded }, .{ error.HostDispatchSuppressed, Fault.suppressed } }) |case| {
        try std.testing.expectEqual(case[1], classify(.{ .source = case[0] }));
        try std.testing.expectEqual(case[1], classify(.{ .capture = case[0] }));
        try std.testing.expectEqual(case[1], classify(.{ .store = case[0] }));
    }
    try std.testing.expectEqual(Fault.uncertain, classify(.{ .capture = error.UnexpectedFault }));
}

test "a failed Store handoff settles by the Store's fence, then the control that refused it" {
    const Row = struct { fenced: bool, err: anyerror, want: StoreFailure };
    const rows = [_]Row{
        .{ .fenced = true, .err = error.InputOutput, .want = .fence },
        .{ .fenced = true, .err = error.SupersededByControl, .want = .fence },
        .{ .fenced = true, .err = error.HostDispatchSuppressed, .want = .fence },
        .{ .fenced = false, .err = error.HostDispatchSuppressed, .want = .unsettled },
        .{ .fenced = false, .err = error.SupersededByControl, .want = .stopped },
        .{ .fenced = false, .err = error.InputOutput, .want = .unproven },
        .{ .fenced = false, .err = error.ScratchCapacityExceeded, .want = .unproven },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, storeFailure(row.fenced, row.err));
}

test "a failed start settles by the Store's fence, then the fault's class, then the tool's reading of an unproven fault" {
    const Row = struct { fenced: bool, failure: Failure, unproven: Unproven, want: Settlement };
    const rows = [_]Row{
        .{ .fenced = true, .failure = .{ .source = error.FileNotFound }, .unproven = .fails_call, .want = .fence },
        .{ .fenced = true, .failure = .{ .capture = error.ScratchCapacityExceeded }, .unproven = .fences_host, .want = .fence },
        .{ .fenced = true, .failure = .{ .capture = error.SupersededByControl }, .unproven = .fences_host, .want = .fence },
        .{ .fenced = false, .failure = .{ .capture = error.HostDispatchSuppressed }, .unproven = .fences_host, .want = .unsettled },
        .{ .fenced = false, .failure = .{ .source = error.HostDispatchSuppressed }, .unproven = .fails_call, .want = .unsettled },
        .{ .fenced = false, .failure = .{ .source = error.SupersededByControl }, .unproven = .fences_host, .want = .stopped },
        .{ .fenced = false, .failure = .{ .capture = error.SupersededByControl }, .unproven = .fails_call, .want = .stopped },
        .{ .fenced = false, .failure = .{ .capture = error.ScratchCapacityExceeded }, .unproven = .fails_call, .want = .storage_full },
        .{ .fenced = false, .failure = .{ .capture = error.ScratchCapacityExceeded }, .unproven = .fences_host, .want = .storage_full },
        .{ .fenced = false, .failure = .{ .source = error.ScratchCapacityExceeded }, .unproven = .fences_host, .want = .{ .failed = error.ScratchCapacityExceeded } },
        .{ .fenced = false, .failure = .{ .source = error.FileNotFound }, .unproven = .fails_call, .want = .{ .failed = error.FileNotFound } },
        .{ .fenced = false, .failure = .{ .source = error.FileNotFound }, .unproven = .fences_host, .want = .{ .failed = error.FileNotFound } },
        .{ .fenced = false, .failure = .{ .capture = error.InvalidBase64 }, .unproven = .fences_host, .want = .{ .failed = error.InvalidBase64 } },
        .{ .fenced = false, .failure = .{ .store = error.InputOutput }, .unproven = .fails_call, .want = .{ .failed = error.InputOutput } },
        .{ .fenced = false, .failure = .{ .capture = error.UnexpectedFault }, .unproven = .fails_call, .want = .{ .failed = error.UnexpectedFault } },
        .{ .fenced = false, .failure = .{ .store = error.InputOutput }, .unproven = .fences_host, .want = .uncertain },
        .{ .fenced = false, .failure = .{ .capture = error.UnexpectedFault }, .unproven = .fences_host, .want = .uncertain },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, settlement(row.fenced, row.failure, row.unproven));
}
