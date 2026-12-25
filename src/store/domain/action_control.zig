const std = @import("std");
const control = @import("../../action_control.zig");
const command_input = @import("../../command_input.zig");
const action_receipt = @import("../../action_receipt.zig");
const session_id = @import("../../session_id.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const rsql = @import("../rsql.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const command_domain = @import("command.zig");
const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const content_domain = @import("content.zig");
const turn_domain = @import("turn.zig");

pub const target = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ " FROM session LEFT JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .optional,
});
const facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.parent_operation_id,operation.turn_id," ++
        "action.session_ref=?2 AS matches,action.background_position,action.acceptance_position," ++ action_domain.coreCallSql(3) ++ " AS core_tool," ++
        rules.render(action_domain.actionStopped("action", "operation")) ++ " AS stopped " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE action.action_id=?1",
    .Args = action_domain.CoreNames.Args(struct { action_id: u64, session: []const u8 }),
    .Row = struct {
        session: rsql.SessionHead,
        parent_operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        matches: bool,
        background_position: ?rsql.Positive,
        acceptance_position: ?rsql.Positive,
        core_tool: bool,
        stopped: bool,

        fn selected(row: @This()) control.Facts {
            return .{
                .core_tool = row.core_tool,
                .background = if (row.background_position) |position| position.get() else null,
                .final = if (row.acceptance_position) |position| position.get() else null,
                .stopped = row.stopped,
            };
        }
    },
    .cardinality = .optional,
});
const accept_background = rsql.Write(.{
    .sql = "UPDATE action_operation SET background_content_id=?3,background_position=?4,background_at=@now WHERE action_id=?1 AND session_ref=@session(?2) AND background_position IS NULL AND resolution_code IS NULL",
    .Args = struct { action_id: u64, session: rsql.SessionHead, content_id: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});
const saved_selection = rsql.Read(.{
    .sql = "SELECT action_id,reply FROM command WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { action_id: ?i64, reply: command_domain.Reply.Saved },
    .cardinality = .one,
});

pub const Observation = control.Observation;

fn observation(row: saved_selection.Row) error{CorruptStore}!Observation {
    const action_id = try command_domain.requestId(row.action_id);
    const reply = try command_domain.Reply.read(row.reply);
    if ((reply.selection == null) != (reply.position == null) or reply.position == 0) return error.CorruptStore;
    const selected: ?control.Selection = if (reply.selection) |kind| .{ .kind = kind, .position = reply.position.? } else null;
    return .{ .action_id = action_id, .selection = selected };
}

pub const Saved = struct {
    row: saved_selection.Row,
    pub fn queue(self: *Saved, a: anytype, key: []const u8) void {
        a.read(saved_selection, .{ .key = key }, &self.row);
    }
    pub fn result(self: *const Saved) !Observation {
        return observation(self.row);
    }
};

pub const Control = struct {
    pub const client_operation = .action_background;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .replay = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn fromClient(t: *const Control) bool {
        return t.input.source == .command;
    }
    pub fn owner(t: *const Control) transition.Owner {
        return switch (t.input.source) {
            .command => |command| transition.ownerOf(command.session.slice()),
            .live_action => |live| .{ .session = live.session },
        };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Scratch = struct { receipt: action_receipt.Bytes, automatic: command_input.ActionBackgroundCommand };
    pub const Source = union(enum) { command: *const command_input.ActionBackgroundCommand, live_action: struct { session: [session_id.bytes]u8, action_id: u64 } };
    pub const Input = struct { source: Source, scratch: *Scratch };
    pub const Result = control.Reply;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    digest: [32]u8 = undefined,
    saved: command_domain.saved_command.Result = undefined,
    receiver: target.Result = null,
    action: facts.Result = null,
    replay: saved_selection.Result = undefined,
    content: content_domain.Import = undefined,
    text: []const u8 = &.{},
    answer: command_domain.StoredAnswer = undefined,
    reply: Result = undefined,

    fn requestValue(t: *Control) *const command_input.ActionBackgroundCommand {
        return switch (t.input.source) {
            .command => |command| command,
            .live_action => &t.input.scratch.automatic,
        };
    }

    pub fn step(t: *Control, r: *transition.Round(Control), ran: ?rounds.At) !transition.Next(Control) {
        if (ran == null) if (t.input.source == .live_action) {
            const automatic = &t.input.scratch.automatic;
            automatic.* = .{ .action_id = t.input.source.live_action.action_id, .session = try .from(&t.input.source.live_action.session) };
            const key = try std.fmt.bufPrint(&automatic.key.bytes, "rui.core/action-threshold/{d}", .{automatic.action_id});
            automatic.key.len = key.len;
        };
        const request = t.requestValue();
        const at = ran orelse {
            r.resetDeclarations();
            try command_domain.lookupMutation(r, request.key.slice(), &t.saved);
            if (t.input.source == .command and session_id.valid(request.session.slice())) r.read(target, .{ .session = request.session.slice() }, &t.receiver);
            if (validId(request.action_id)) {
                r.read(facts, action_domain.CoreNames.of().args(.{ .action_id = request.action_id, .session = request.session.slice() }), &t.action);
                t.text = action_receipt.format(request.action_id, &t.input.scratch.receipt);
                t.content = .ofBytes(t.text, false);
                content_domain.lookup(r, &t.content);
            }
            return .{ .round = .facts };
        };
        if (at == .replay) {
            const old = try observation(t.replay);
            return .{ .done = .{ .accepted = .{ .replayed = true, .action_id = old.action_id, .selection = old.selection orelse return error.CorruptStore } } };
        }
        if (t.input.source == .live_action) {
            const found = t.action orelse return error.ActionSelectionChanged;
            if (!found.matches) return error.ActionSelectionChanged;
            t.receiver = .{ .session = found.session };
        }
        t.digest = request.semanticDigest();
        switch (try command_domain.classify(control.Rejection, &t.saved, .action_background, request.session.slice(), &t.digest)) {
            .fresh => {},
            .conflict => return .{ .done = .conflict },
            .accepted => {
                r.read(saved_selection, .{ .key = request.key.slice() }, &t.replay);
                return .{ .round = .replay };
            },
            .rejected => |code| return .{ .done = .{ .rejected = .{ .replayed = true, .code = code } } },
        }
        const rejection: ?control.Rejection = if (!session_id.valid(request.session.slice())) .invalid_session_reference else if (!validId(request.action_id)) .invalid_target else if (t.receiver == null) .unknown_session else if (t.action == null) .unknown_action else if (!t.action.?.matches) .target_mismatch else null;
        if (rejection) |code| return t.refuse(r, code);
        const found = t.action.?;
        const choice = control.choose(found.selected());
        if (choice == .refused) return t.refuse(r, choice.refused);
        const selection: control.Selection = switch (choice) {
            .selected => |selected| selected,
            .background => selected: {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                const position = try background(r, .{ .action_id = request.action_id, .operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get(), .session = found.session }, &t.content, t.text);
                break :selected .{ .kind = .background, .position = position };
            },
            .refused => unreachable,
        };
        t.answer = .{ .accepted = true };
        try command_domain.queueCommand(r, request.key.slice(), .action_background, request.session.slice(), &t.digest, null, null, &t.answer, .{ .action_id = request.action_id, .reply = .{ .v = @import("../../stored_json.zig").version, .selection = selection.kind, .position = selection.position } });
        t.reply = .{ .accepted = .{ .replayed = false, .action_id = request.action_id, .selection = selection } };
        return t.finish(r);
    }

    fn refuse(t: *Control, r: *transition.Round(Control), code: control.Rejection) !transition.Next(Control) {
        const request = t.requestValue();
        t.answer = .{ .accepted = false };
        try t.answer.code.set(@tagName(code));
        try command_domain.queueCommand(r, request.key.slice(), .action_background, request.session.slice(), &t.digest, null, null, &t.answer, .{ .action_id = request.action_id });
        t.reply = .{ .rejected = .{ .replayed = false, .code = code } };
        return t.finish(r);
    }

    fn finish(_: *Control, r: *transition.Round(Control)) !transition.Next(Control) {
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const Control) Result {
        return t.reply;
    }
};

pub const Live = struct { action_id: u64, operation_id: u64, turn_id: u64, session: rsql.SessionHead };

pub fn background(r: anytype, live: Live, receipt: *content_domain.Import, text: []const u8) !u64 {
    const content_id = try content_domain.singleChunk(r, receipt, text);
    const positions = try r.positions(live.session);
    const position = try positions.take(1);
    positions.added(.{ .result = receipt.sized() });
    r.write(accept_background, .{ .action_id = live.action_id, .session = live.session, .content_id = content_id, .position = position });
    positions.event(.{ .call_backgrounded = .{ .operation = live.operation_id } });
    tool_fulfillment.placeGroup(r, positions, live.operation_id, position);
    try turn_domain.queueContinuation(r, live.turn_id, live.session);
    return position;
}

fn validId(id: u64) bool {
    return id > 0 and id <= std.math.maxInt(i64);
}
