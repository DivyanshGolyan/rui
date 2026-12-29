const std = @import("std");
const rsql = @import("../rsql.zig");
const action = @import("action.zig");
const content = @import("content.zig");
const command = @import("command.zig");
const sourced_input = @import("sourced_input.zig");
const content_string = @import("../../content_string.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const transition = @import("../transition.zig");
const Id = @import("../../change_ring.zig").Id;
const rules = @import("../rules/rule.zig");

pub const max_value_bytes = @import("../../action_value_limits.zig").max_value_bytes;
pub const max_pending = 32;
pub const Receipt = struct { action_id: u64, ordinal: u64, admission_id: ?u64, replayed: bool };
pub const Refusal = enum { unknown_handle, stopped, resolved, conflict, too_large, backlog_full };
pub const Result = union(enum) { accepted: Receipt, refused: Refusal };

const replay = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT @bytes(a.session_ref) AS session_ref,v.action_id,v.ordinal,v.admission_id," ++ content.Field.columns("value", "v.content_id") ++ " FROM action_value v LEFT JOIN action_operation a ON a.action_id=v.action_id " ++ content.Field.join("value", "v.content_id") ++
        "WHERE v.handle=?1 AND v.publication_key=?2",
    .Args = struct { handle: []const u8, key: []const u8 },
    .Row = struct { session_ref: ?Id, action_id: rsql.Positive, ordinal: rsql.Positive, admission_id: ?rsql.Positive, value_ref: rsql.Positive, value_length: ?u64, value_digest: ?[32]u8, value_private: ?bool, value_form: ?u8 },
    .cardinality = .optional,
});
const sender = rsql.Read(.{
    .sql = "SELECT @bytes(action.session_ref) AS session_ref FROM action_operation action WHERE action.sender_handle=?1 AND action.attempt_ordinal=1 LIMIT 1",
    .Args = struct { handle: []const u8 },
    .Row = struct { session_ref: Id },
    .cardinality = .optional,
});

const facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id," ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background,action.resolution_code IS NOT NULL AS resolved,action.app_wait_until AS wait_until," ++
        rules.render(action.actionStopped("action", "operation")) ++ " AS stopped," ++
        "coalesce((SELECT max(v.ordinal) FROM action_value v WHERE v.action_id=action.action_id),0) AS last_ordinal," ++
        "(SELECT count(*) FROM action_value v JOIN admission m ON m.admission_id=v.admission_id WHERE v.action_id=action.action_id AND m.turn_id IS NULL) AS pending " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.sender_handle=?1 AND action.session_ref=?2 AND action.attempt_ordinal=1 LIMIT 1",
    .Args = struct { handle: []const u8, session: []const u8 },
    .Row = struct { action_id: rsql.Positive, session: rsql.SessionHead, background: bool, resolved: bool, wait_until: ?u64, stopped: bool, last_ordinal: u64, pending: u64 },
    .cardinality = .optional,
});
const insert = rsql.Write(.{
    .sql = "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,admission_id,published_at) VALUES(?1,?2,?3,?4,?5,?6,@now)",
    .Args = struct { action_id: u64, ordinal: u64, handle: []const u8, key: []const u8, content_id: u64, admission_id: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const PublishResult = Result;

pub const Request = struct { session: Id, handle: []const u8, key: []const u8, bytes: []const u8 };

pub const Publication = struct {
    pub const path: transition.Path = .loop;
    pub const Input = struct { known: ?Id, handle: []const u8, key: []const u8, bytes: []const u8 };
    pub const Result = union(enum) { answered: PublishResult, publish: Request };

    input: Input,
    old: replay.Result = null,
    live: sender.Result = null,

    pub fn queue(t: *Publication, r: anytype) void {
        r.read(replay, .{ .handle = t.input.handle, .key = t.input.key }, &t.old);
        if (t.input.known == null) r.read(sender, .{ .handle = t.input.handle }, &t.live);
    }

    pub fn forHome(t: *const Publication) !Publication.Result {
        if (t.old) |saved| if (saved.session_ref) |session| return .{ .publish = .{ .session = session, .handle = t.input.handle, .key = t.input.key, .bytes = t.input.bytes } };
        return t.result();
    }

    pub fn result(t: *const Publication) !Publication.Result {
        if (t.old) |*saved| {
            if (t.input.known) |session| if (saved.session_ref == null or !std.mem.eql(u8, &saved.session_ref.?, &session)) return .{ .answered = .{ .refused = .unknown_handle } };
            switch (try content.Field.of(saved, "value")) {
                .unavailable => {},
                .present => |found| {
                    if (found.metadata.private or try @import("../../input_parts.zig").Form.decode(found.metadata.form) != .bytes) return error.CorruptStore;
                    if (!std.mem.eql(u8, &found.metadata.digest, &content_string.digest(t.input.bytes))) return .{ .answered = .{ .refused = .conflict } };
                },
            }
            return .{ .answered = .{ .accepted = .{ .action_id = saved.action_id.get(), .ordinal = saved.ordinal.get(), .admission_id = if (saved.admission_id) |id| id.get() else null, .replayed = true } } };
        }
        const session = t.input.known orelse if (t.live) |row| row.session_ref else return .{ .answered = .{ .refused = .unknown_handle } };
        return .{ .publish = .{ .session = session, .handle = t.input.handle, .key = t.input.key, .bytes = t.input.bytes } };
    }
};

pub const Publish = struct {
    pub const client_operation = .action_publish;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .fault = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Publish) transition.Owner {
        return .{ .session = t.input.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = Request;
    pub const Result = PublishResult;
    pub const Ordinary = error{InjectedCommitFailure};
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    facts: facts.Result = undefined,
    publication: ?Publication = null,
    imported: content.Import = undefined,
    key_buffer: [idempotency_key.max_bytes]u8 = undefined,
    reply: PublishResult = undefined,

    pub fn atHome(input: Input) Publish {
        return .{ .input = input, .publication = .{ .input = .{ .known = input.session, .handle = input.handle, .key = input.key, .bytes = input.bytes } } };
    }

    pub fn step(t: *Publish, r: *transition.Round(Publish), ran: ?rounds.At) !transition.Next(Publish) {
        const at = ran orelse {
            if (t.publication) |*lookup| lookup.queue(r);
            t.imported = .ofBytes(t.input.bytes, false);
            r.read(facts, .{ .handle = t.input.handle, .session = &t.input.session }, &t.facts);
            content.lookup(r, &t.imported);
            return .{ .round = .facts };
        };
        if (at == .fault) return error.InjectedCommitFailure;
        if (t.publication) |*lookup| switch (try lookup.result()) {
            .answered => |answer| return .{ .done = answer },
            .publish => {},
        };
        const found = if (t.facts) |*row| row else return .{ .done = .{ .refused = .unknown_handle } };
        if (found.stopped) return .{ .done = .{ .refused = .stopped } };
        if (found.resolved) return .{ .done = .{ .refused = .resolved } };
        if (found.wait_until) |until| {
            if (action.AppExpiry.due(until, try r.milliseconds())) return .{ .done = .{ .refused = .resolved } };
        }
        if (t.input.bytes.len > max_value_bytes) return .{ .done = .{ .refused = .too_large } };
        if (found.background and found.pending >= max_pending) return .{ .done = .{ .refused = .backlog_full } };
        const ordinal = found.last_ordinal + 1;
        const content_id = try content.singleChunk(r, &t.imported, t.input.bytes);
        var admission_id: ?u64 = null;
        if (found.background) {
            const command_key = std.fmt.bufPrint(&t.key_buffer, "rui.core/action-value/{d}/{d}", .{ found.action_id.get(), ordinal }) catch unreachable;
            const digest = content_string.digest(command_key);
            try command.queueCommand(r, command_key, .message, &found.session.ref, &digest, content_id, null, &.{ .accepted = true }, .{});
            admission_id = try sourced_input.queue(r, &found.session, .{ .action_value = .{ .key = command_key, .action_id = found.action_id.get(), .ordinal = ordinal } }, content_id, t.imported.sized());
        }
        r.write(insert, .{ .action_id = found.action_id.get(), .ordinal = ordinal, .handle = t.input.handle, .key = t.input.key, .content_id = content_id, .admission_id = admission_id });
        t.reply = .{ .accepted = .{ .action_id = found.action_id.get(), .ordinal = ordinal, .admission_id = admission_id, .replayed = false } };
        if (r.faults().before_commit) return .{ .round = .fault };
        return .commit;
    }

    pub fn committed(t: *const Publish) PublishResult {
        return t.reply;
    }
};
