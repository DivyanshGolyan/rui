const std = @import("std");
const Id = @import("../change_ring.zig").Id;

pub const Unit = struct {
    pub const max_owned = 16;

    owned: [max_owned]Id = undefined,
    count: u8 = 0,
    cohort: ?Cohort = null,
    crossing: ?Crossing = null,
    granted: [max_granted]Grant = undefined,
    grants: u8 = 0,
    fixture: bool = false,

    pub const max_granted = 4;

    pub const Grant = struct { crossing: Crossing, ref: Id };

    pub const Cohort = struct {
        context: *const anyopaque,
        holds: *const fn (context: *const anyopaque, ref: *const Id) bool,
    };

    pub const Event = union(enum) {
        created: *const Id,
        discovered: *const Id,
        cross: ?Crossing,
        grant: Grant,
        reset,
    };

    pub fn init(owner: Owner) Unit {
        return switch (owner) {
            .session => |ref| first: {
                var unit: Unit = .{ .count = 1 };
                unit.owned[0] = ref;
                break :first unit;
            },
            .host => .{},
            .fixture => .{ .fixture = true },
        };
    }

    pub fn on(unit: *Unit, event: Event) void {
        switch (event) {
            .created, .discovered => |ref| {
                for (unit.owned[0..unit.count]) |*known| if (std.mem.eql(u8, known, ref)) return;
                if (unit.count == max_owned) @panic("a unit owns at most max_owned Sessions");
                unit.owned[unit.count] = ref.*;
                unit.count += 1;
            },
            .cross => |crossing| unit.crossing = crossing,
            .grant => |grant| {
                if (unit.grants == max_granted) @panic("a unit grants at most max_granted crossings");
                unit.granted[unit.grants] = grant;
                unit.grants += 1;
            },
            .reset => unit.* = .{},
        }
    }

    fn owns(unit: *const Unit, ref: *const Id) bool {
        for (unit.owned[0..unit.count]) |*known| if (std.mem.eql(u8, known, ref)) return true;
        for (unit.granted[0..unit.grants]) |*grant| if (std.mem.eql(u8, &grant.ref, ref)) return true;
        if (unit.cohort) |cohort| return cohort.holds(cohort.context, ref);
        return false;
    }

    pub fn admits(unit: *const Unit, ref: *const Id) bool {
        return unit.fixture or unit.crossing != null or unit.owns(ref);
    }
};

pub const Owner = union(enum) {
    host,
    session: Id,
    fixture,
};

pub const Crossing = enum {
    ancestor_reconcile,
    child_registration,
    sourced_sender_head,
};

test "a unit admits the Sessions it owns, its cohort's, and any Session inside a crossing" {
    const a: Id = "aaaaaa".*;
    const b: Id = "bbbbbb".*;
    const c: Id = "cccccc".*;
    var unit: Unit = .{};
    try std.testing.expect(!unit.admits(&a));
    unit = .init(.{ .session = a });
    unit.on(.{ .created = &a });
    try std.testing.expectEqual(1, unit.count);
    try std.testing.expect(unit.admits(&a) and !unit.admits(&b));
    const Members = struct {
        fn holds(_: *const anyopaque, ref: *const Id) bool {
            return ref[0] == 'b';
        }
    };
    unit.on(.{ .discovered = &b });
    try std.testing.expect(unit.admits(&b) and !unit.admits(&c));
    unit = .{ .cohort = .{ .context = &unit, .holds = Members.holds } };
    try std.testing.expect(unit.admits(&b) and !unit.admits(&c));
    unit.on(.{ .cross = .ancestor_reconcile });
    try std.testing.expect(unit.admits(&c));
    unit.on(.{ .cross = null });
    try std.testing.expect(!unit.admits(&c));
    unit.on(.{ .grant = .{ .crossing = .child_registration, .ref = c } });
    try std.testing.expect(unit.admits(&c));
    unit.on(.reset);
    try std.testing.expect(!unit.admits(&a));
}
