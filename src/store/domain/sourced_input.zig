const Sized = @import("../../history_totals.zig").Sized;
const std = @import("std");
const command_domain = @import("command.zig");
const content_string = @import("../../content_string.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const SourceKind = @import("../../source_kind.zig").SourceKind;

pub const Skills = struct { count: u64, bytes: u64 };

const Id = @import("../../change_ring.zig").Id;

pub const Sender = union(enum) {
    session: *const rsql.SessionHead,
    origin: *const Id,

    pub fn ref(sender: Sender) *const Id {
        return switch (sender) {
            .session => |head| &head.ref,
            .origin => |id| id,
        };
    }
};

pub const Source = union(enum) {
    person: struct { key: []const u8, skills: Skills },
    peer: struct { key: []const u8, sender: Sender, skills: Skills },
    action_final: struct { key: []const u8, action_id: u64 },
    action_value: struct { key: []const u8, action_id: u64, ordinal: u64 },

    pub fn kind(source: Source) SourceKind {
        return switch (source) {
            .person => .person,
            .peer => .peer,
            .action_final => .action_final,
            .action_value => .action_value,
        };
    }
};

pub fn actionId(comptime m: []const u8) rules.Expr {
    return rules.of("coalesce({m}.source_action_id,(SELECT v.action_id FROM action_value v WHERE v.admission_id={m}.admission_id))", .{ .m = m });
}

pub fn person(comptime m: []const u8) rules.Expr {
    return rules.of("{m}.source_kind=1", .{ .m = m });
}

pub fn message(comptime m: []const u8) rules.Expr {
    return rules.of("{m}.source_kind IN (1,2)", .{ .m = m });
}

pub fn actionConsistent(comptime m: []const u8) rules.Expr {
    return rules.of("({m}.source_action_id IS NULL OR NOT EXISTS(SELECT 1 FROM action_operation gone WHERE gone.action_id={m}.source_action_id) OR EXISTS(SELECT 1 FROM action_operation source WHERE source.action_id={m}.source_action_id AND source.session_ref={m}.session_ref AND source.background_position IS NOT NULL AND source.resolution_code IS NOT NULL AND source.resolution_content_id={m}.content_id)) AND (({m}.source_kind<>4 AND NOT EXISTS(SELECT 1 FROM action_value v WHERE v.admission_id={m}.admission_id)) OR ({m}.source_kind=4 AND EXISTS(SELECT 1 FROM action_value v LEFT JOIN action_operation source ON source.action_id=v.action_id WHERE v.admission_id={m}.admission_id AND v.content_id={m}.content_id AND (source.action_id IS NULL OR (source.session_ref={m}.session_ref AND source.background_position IS NOT NULL)))))", .{ .m = m });
}

pub fn consistent(comptime m: []const u8, comptime command: []const u8) rules.Expr {
    return rules.of("{command}.kind=2 AND {command}.accepted=1 AND {command}.target={m}.session_ref AND {command}.primary_content_id={m}.content_id AND {action}", .{ .m = m, .command = command, .action = actionConsistent(m) });
}

test "sourced input rules render the text the source statements were built from" {
    try std.testing.expectEqualStrings("m.source_kind=1", comptime rules.render(person("m")));
    try std.testing.expectEqualStrings("admission.source_kind=1", comptime rules.render(person("admission")));
    try std.testing.expectEqualStrings("m.source_kind IN (1,2)", comptime rules.render(message("m")));
    try std.testing.expectEqualStrings("coalesce(m.source_action_id,(SELECT v.action_id FROM action_value v WHERE v.admission_id=m.admission_id))", comptime rules.render(actionId("m")));
    try std.testing.expectEqualStrings("(m.source_action_id IS NULL OR NOT EXISTS(SELECT 1 FROM action_operation gone WHERE gone.action_id=m.source_action_id) OR EXISTS(SELECT 1 FROM action_operation source WHERE source.action_id=m.source_action_id AND source.session_ref=m.session_ref AND source.background_position IS NOT NULL AND source.resolution_code IS NOT NULL AND source.resolution_content_id=m.content_id)) AND ((m.source_kind<>4 AND NOT EXISTS(SELECT 1 FROM action_value v WHERE v.admission_id=m.admission_id)) OR (m.source_kind=4 AND EXISTS(SELECT 1 FROM action_value v LEFT JOIN action_operation source ON source.action_id=v.action_id WHERE v.admission_id=m.admission_id AND v.content_id=m.content_id AND (source.action_id IS NULL OR (source.session_ref=m.session_ref AND source.background_position IS NOT NULL)))))", comptime rules.render(actionConsistent("m")));
    try std.testing.expectEqualStrings("command.kind=2 AND command.accepted=1 AND command.target=m.session_ref AND command.primary_content_id=m.content_id AND (m.source_action_id IS NULL OR NOT EXISTS(SELECT 1 FROM action_operation gone WHERE gone.action_id=m.source_action_id) OR EXISTS(SELECT 1 FROM action_operation source WHERE source.action_id=m.source_action_id AND source.session_ref=m.session_ref AND source.background_position IS NOT NULL AND source.resolution_code IS NOT NULL AND source.resolution_content_id=m.content_id)) AND ((m.source_kind<>4 AND NOT EXISTS(SELECT 1 FROM action_value v WHERE v.admission_id=m.admission_id)) OR (m.source_kind=4 AND EXISTS(SELECT 1 FROM action_value v LEFT JOIN action_operation source ON source.action_id=v.action_id WHERE v.admission_id=m.admission_id AND v.content_id=m.content_id AND (source.action_id IS NULL OR (source.session_ref=m.session_ref AND source.background_position IS NOT NULL)))))", comptime rules.render(consistent("m", "command")));
    try std.testing.expectEqualStrings("c.kind=2 AND c.accepted=1 AND c.target=m.session_ref AND c.primary_content_id=m.content_id AND (m.source_action_id IS NULL OR NOT EXISTS(SELECT 1 FROM action_operation gone WHERE gone.action_id=m.source_action_id) OR EXISTS(SELECT 1 FROM action_operation source WHERE source.action_id=m.source_action_id AND source.session_ref=m.session_ref AND source.background_position IS NOT NULL AND source.resolution_code IS NOT NULL AND source.resolution_content_id=m.content_id)) AND ((m.source_kind<>4 AND NOT EXISTS(SELECT 1 FROM action_value v WHERE v.admission_id=m.admission_id)) OR (m.source_kind=4 AND EXISTS(SELECT 1 FROM action_value v LEFT JOIN action_operation source ON source.action_id=v.action_id WHERE v.admission_id=m.admission_id AND v.content_id=m.content_id AND (source.action_id IS NULL OR (source.session_ref=m.session_ref AND source.background_position IS NOT NULL)))))", comptime rules.render(consistent("m", "c")));
}

pub const admit_retry = rsql.Write(.{
    .sql = "INSERT INTO admission(admission_id,session_ref,command_key,admitted_at,retry_turn_id) VALUES(?1,@session(?2),?3,@now,?4)",
    .Args = struct { admission_id: u64, session: rsql.SessionHead, key: []const u8, retry_turn_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const admit_message = rsql.Write(.{
    .sql = "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) VALUES(?1,@session(?2),?3,?4,?5,@now,?6)",
    .Args = struct { admission_id: u64, session: rsql.SessionHead, key: []const u8, content_id: u64, position: u64, source_kind: u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
pub const person_sql = admit_message.sql;

const admit_sent_message = rsql.Write(.{
    .sql = "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,sender_session_ref,source_kind) " ++
        "VALUES(?1,@session(?2),?3,?4,?5,@now,@session(?6),?7)",
    .Args = struct { admission_id: u64, session: rsql.SessionHead, key: []const u8, content_id: u64, position: u64, sender: rsql.SessionHead, source_kind: u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const admit_from_origin = rsql.Write(.{
    .sql = "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,sender_session_ref,source_kind) " ++
        "SELECT r.admission_id,r.session,r.command_key,r.content_id,r.position,@now,r.sender,r.source_kind FROM @rows(?1) r",
    .Args = rsql.RowListOf(struct { admission_id: u64, session: Id, command_key: @import("../../bounded.zig").Bounded(idempotency_key.max_bytes), content_id: u64, position: u64, sender: @import("../../bounded.zig").Bounded(@sizeOf(Id)), source_kind: u8 }, 1),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const admit_action_final = rsql.Write(.{
    .sql = "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_action_id,source_kind) VALUES(?1,@session(?2),?3,?4,?5,@now,?6,?7)",
    .Args = struct { admission_id: u64, session: rsql.SessionHead, key: []const u8, content_id: u64, position: u64, action_id: u64, source_kind: u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Final = struct {
    pub const State = struct { background: bool, stopped: bool };
    key_buffer: [idempotency_key.max_bytes]u8 = undefined,

    pub fn admit(final: *Final, a: anytype, session: *const rsql.SessionHead, action_id: u64, content_id: u64, sized: Sized, state: State) !void {
        if (!state.background or !@import("../../message_admission.zig").Information.fromCommand(state.stopped).wakes()) return;
        const key = std.fmt.bufPrint(&final.key_buffer, "rui.core/action-final/{d}", .{action_id}) catch unreachable;
        const digest = content_string.digest(key);
        try command_domain.queueCommand(a, key, .message, &session.ref, &digest, content_id, null, &.{ .accepted = true }, .{});
        _ = try queue(a, session, .{ .action_final = .{ .key = key, .action_id = action_id } }, content_id, sized);
    }
};

pub fn queue(a: anytype, target: *const rsql.SessionHead, source: Source, content_id: u64, sized: Sized) !u64 {
    const admission_id = try a.identity(.admission_id);
    const positions = try a.positions(target.*);
    const position = try positions.take(1);
    const source_kind = @backingInt(source.kind());
    switch (source) {
        .action_final => |final| a.write(admit_action_final, .{
            .admission_id = admission_id,
            .session = target.*,
            .key = final.key,
            .content_id = content_id,
            .position = position,
            .source_kind = source_kind,
            .action_id = final.action_id,
        }),
        .action_value => |value| a.write(admit_message, .{
            .admission_id = admission_id,
            .session = target.*,
            .key = value.key,
            .content_id = content_id,
            .position = position,
            .source_kind = source_kind,
        }),
        .person => |person_source| a.write(admit_message, .{
            .admission_id = admission_id,
            .session = target.*,
            .key = person_source.key,
            .content_id = content_id,
            .position = position,
            .source_kind = source_kind,
        }),
        .peer => |peer| switch (peer.sender) {
            .session => |sender| a.write(admit_sent_message, .{
                .admission_id = admission_id,
                .session = target.*,
                .key = peer.key,
                .content_id = content_id,
                .position = position,
                .source_kind = source_kind,
                .sender = sender.*,
            }),
            .origin => |sender| {
                var rows: admit_from_origin.Args.Buffer = .{};
                rows.add(.{ .admission_id = admission_id, .session = target.ref, .command_key = try .from(peer.key), .content_id = content_id, .position = position, .sender = try .from(sender), .source_kind = source_kind });
                a.writeCount(admit_from_origin, .{ .rows = try a.declarationArena().dupe(u8, rows.args().rows) }, 1);
            },
        },
    }
    const skills: Skills = switch (source) {
        .person => |person_source| person_source.skills,
        .peer => |peer| peer.skills,
        .action_final, .action_value => .{ .count = 0, .bytes = 0 },
    };
    positions.event(.{ .input_admitted = .{ .admission = admission_id, .at = try a.second(), .skills = skills.count, .weight = .{ .bytes = sized.bytes, .parts = @intFromBool(sized.part), .skill_bytes = skills.bytes } } });
    switch (source) {
        .person, .peer => positions.messageAdmitted(),
        .action_final, .action_value => {},
    }
    if (source == .person) try a.registerCorpusPublication(&target.ref, position, .user);
    return admission_id;
}
