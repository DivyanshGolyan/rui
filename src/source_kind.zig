const std = @import("std");

pub const SourceKind = enum(u8) {
    person = 1,
    peer = 2,
    action_final = 3,
    action_value = 4,
    server_event = 5,

    pub const Admission = enum { admission, received };

    pub fn personFacing(self: SourceKind) bool {
        return switch (self) {
            .person, .peer, .server_event => true,
            .action_final, .action_value => false,
        };
    }

    pub fn admitsAs(self: SourceKind) Admission {
        return switch (self) {
            .person => .admission,
            .peer, .action_final, .action_value, .server_event => .received,
        };
    }
};

test "ADM-34 a source kind says whether its input has a person-facing row and where Activity admits it" {
    const Case = struct { kind: SourceKind, person_facing: bool, admits: SourceKind.Admission };
    const cases = [_]Case{
        .{ .kind = .person, .person_facing = true, .admits = .admission },
        .{ .kind = .peer, .person_facing = true, .admits = .received },
        .{ .kind = .action_final, .person_facing = false, .admits = .received },
        .{ .kind = .action_value, .person_facing = false, .admits = .received },
        .{ .kind = .server_event, .person_facing = true, .admits = .received },
    };
    try std.testing.expectEqual(cases.len, std.enums.values(SourceKind).len);
    for (cases, 0..) |case, at| {
        try std.testing.expectEqual(@as(u8, @intCast(at + 1)), @backingInt(case.kind));
        try std.testing.expectEqual(case.person_facing, case.kind.personFacing());
        try std.testing.expectEqual(case.admits, case.kind.admitsAs());
    }
}
