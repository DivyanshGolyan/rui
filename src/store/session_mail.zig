const std = @import("std");
const Id = @import("../change_ring.zig").Id;

// A Session's identity. `id` is issued once, when the Session is reserved or a root is created,
// and never reused, so mail to an earlier Session under the same ref can't reach a later one.
// List order (created_seq) is a separate number taken at installation.
pub const Birth = struct {
    ref: Id,
    id: u64,

    pub fn eql(a: Birth, b: Birth) bool {
        return a.id == b.id and std.mem.eql(u8, &a.ref, &b.ref);
    }
};

pub const Pair = struct {
    from: Birth,
    to: Birth,

    pub fn reversed(pair: Pair) Pair {
        return .{ .from = pair.to, .to = pair.from };
    }
};

// `id` rises within a directed pair of refs and is otherwise sparse: a receiver never expects `through + 1`.
pub const Address = struct { pair: Pair, id: u64 };

pub const Kind = enum { create, stop, ending, input, event, owed, message, approval, reply };

pub const Target = union(enum) {
    vacant,
    installed: u64,
};

// The receiver's whole transport decision for the head of one directed pair. The head is the least
// pending id between two refs, and `through` is the receipt kept for the head's two births.
pub const Verdict = union(enum) {
    // Consumed before: no effects. The sender may forget the mail.
    replay,
    // The kind's own decision runs against the target, then the receipt moves to the head.
    apply,
    // The addressed birth is not here. The receipt moves with no effects except, when
    // `reply` is set, a gone reply to the sender.
    gone: struct { reply: bool },
    // Rows contradict each other: fence instead of skipping.
    damaged,
};

pub fn decide(head: Address, kind: Kind, through: u64, target: Target) Verdict {
    if (head.id == 0 or head.pair.to.id == 0 or head.pair.from.id == 0) return .damaged;
    if (head.id <= through) return .replay;
    return switch (target) {
        .vacant => if (kind == .create) .apply else .{ .gone = .{ .reply = repliesWhenGone(kind) } },
        .installed => |installed| if (kind == .create)
            // An installed create target that has not consumed its create mail was installed some other way.
            .damaged
        else if (installed == head.pair.to.id)
            .apply
        else
            .{ .gone = .{ .reply = repliesWhenGone(kind) } },
    };
}

fn repliesWhenGone(kind: Kind) bool {
    return switch (kind) {
        // A parent retires its edge, and a caller resolves its claimed Action.
        .stop, .message => true,
        .create => unreachable,
        .ending, .input, .event, .owed, .approval, .reply => false,
    };
}

fn birth(ref: *const [6]u8, id: u64) Birth {
    return .{ .ref = ref.*, .id = id };
}

test "the receipt replays consumed mail, and a missing or replaced birth is gone, not damaged" {
    const parent = birth("parent", 4);
    const child = birth("child0", 9);
    const pair: Pair = .{ .from = parent, .to = child };
    const Case = struct { kind: Kind, id: u64, through: u64, target: Target, verdict: Verdict };
    const cases = [_]Case{
        .{ .kind = .stop, .id = 7, .through = 7, .target = .{ .installed = 9 }, .verdict = .replay },
        .{ .kind = .stop, .id = 7, .through = 12, .target = .vacant, .verdict = .replay },
        .{ .kind = .create, .id = 7, .through = 7, .target = .{ .installed = 9 }, .verdict = .replay },
        .{ .kind = .stop, .id = 8, .through = 3, .target = .{ .installed = 9 }, .verdict = .apply },
        .{ .kind = .owed, .id = 1, .through = 0, .target = .{ .installed = 9 }, .verdict = .apply },
        .{ .kind = .create, .id = 8, .through = 0, .target = .vacant, .verdict = .apply },
        .{ .kind = .create, .id = 8, .through = 0, .target = .{ .installed = 9 }, .verdict = .damaged },
        .{ .kind = .create, .id = 8, .through = 0, .target = .{ .installed = 2 }, .verdict = .damaged },
        .{ .kind = .stop, .id = 8, .through = 0, .target = .vacant, .verdict = .{ .gone = .{ .reply = true } } },
        .{ .kind = .message, .id = 8, .through = 0, .target = .{ .installed = 2 }, .verdict = .{ .gone = .{ .reply = true } } },
        .{ .kind = .ending, .id = 8, .through = 0, .target = .vacant, .verdict = .{ .gone = .{ .reply = false } } },
        .{ .kind = .reply, .id = 8, .through = 0, .target = .{ .installed = 2 }, .verdict = .{ .gone = .{ .reply = false } } },
        .{ .kind = .approval, .id = 8, .through = 0, .target = .vacant, .verdict = .{ .gone = .{ .reply = false } } },
        .{ .kind = .stop, .id = 0, .through = 0, .target = .{ .installed = 9 }, .verdict = .damaged },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.verdict, decide(.{ .pair = pair, .id = case.id }, case.kind, case.through, case.target));
    }
    const unissued: Pair = .{ .from = parent, .to = birth("child0", 0) };
    try std.testing.expectEqual(Verdict.damaged, decide(.{ .pair = unissued, .id = 3 }, .stop, 0, .vacant));
    try std.testing.expect(pair.reversed().reversed().to.eql(child));
    try std.testing.expect(!pair.reversed().to.eql(child));
}

// Mail between two Sessions under delivery that loses cleanup tokens and redelivers: entering
// only at the head, each id applies once and in order, whatever the gaps between ids.
test "head-only delivery applies every sparse id once and in order through lost tokens" {
    const pair: Pair = .{ .from = birth("sender", 1), .to = birth("target", 2) };
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (0..200) |_| {
        var pending: [12]u64 = undefined;
        var count: usize = 0;
        var next_id: u64 = 0;
        for (&pending) |*slot| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            next_id += 1 + (seed >> 60);
            slot.* = next_id;
            count += 1;
        }
        var first: usize = 0;
        var through: u64 = 0;
        var applied: [12]u64 = undefined;
        var applied_count: usize = 0;
        while (first < count) {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            const head: Address = .{ .pair = pair, .id = pending[first] };
            switch (decide(head, .event, through, .{ .installed = 2 })) {
                .apply => {
                    applied[applied_count] = head.id;
                    applied_count += 1;
                    through = head.id;
                },
                .replay => {},
                .gone, .damaged => return error.TestUnexpectedResult,
            }
            // The token reaches the sender only some of the time; until it does the head stays pending.
            if ((seed >> 61) != 0) first += 1;
        }
        try std.testing.expectEqualSlices(u64, pending[0..count], applied[0..applied_count]);
    }
}
