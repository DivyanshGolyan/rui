const std = @import("std");
const change_ring = @import("../change_ring.zig");
const session_obligation = @import("domain/session_obligation.zig");
const store_core = @import("Store.zig");
const Store = store_core.Store;
const rsql = @import("rsql.zig");
const engine = @import("engine.zig");
const sqlite = @import("sqlite.zig");
const pass_plan = @import("pass_plan.zig");
const write_batch = @import("write_batch.zig");
const app_tools = @import("../tool_record.zig").app_tools;
const tool_set = @import("domain/tool_set.zig");
const effort_facts = @import("../effort_facts.zig");
const admission_rule = @import("../admission_rule.zig");
const history_totals = @import("../history_totals.zig");
const session_state = @import("../session_state.zig");
const session_facts = @import("domain/session_facts.zig");
const readiness_rule = @import("../readiness_rule.zig");
const tool_record = @import("../tool_record.zig");
const write_owners = @import("write_owners.zig");
pub fn sessionRefSql(comptime column: []const u8) []const u8 {
    const session_id = @import("../session_id.zig");
    return std.fmt.comptimePrint("(@octets({s})={d} AND @charset({s},'{s}'))", .{ column, session_id.bytes, column, session_id.alphabet });
}

pub const statementRefused = engine.statementRefused;
pub const WriteOwners = write_owners.WriteOwners;
pub const Id = change_ring.Id;
pub const Owner = write_owners.Owner;

pub const Mode = pass_plan.Mode;
pub const max_claims = @import("../obligation_rule.zig").max_chains;

pub const Failure = engine.Failure;

pub const Positions = struct {
    head: rsql.SessionHead,
    taken: u64 = 0,
    claim: session_state.Claim = .unread,
    encoded: session_state.detail.Bytes = undefined,
    effort: union(enum) { keep, set: effort_facts.Known, forget } = .keep,
    opened_call: u64 = 0,
    messaged: bool = false,
    bound: readiness_rule.Bound = .{},
    owed_written: ?session_state.Owed = null,
    closing_turn: ?u64 = null,
    context: ?struct { text: []const u8, base_position: u64, new_base: u64 } = null,
    offer: ?struct { key: u64, set: u64 } = null,
    history: history_totals.Totals = .{},

    pub fn of(head: rsql.SessionHead, found: ?rsql.HeadsRead.Found) Positions {
        return .{ .head = head, .claim = .of(found != null, if (found) |read| read.state else null) };
    }

    pub fn event(self: *Positions, stated: ?session_state.Event) void {
        self.claim = self.claim.after(.{ .stated = stated orelse return });
    }

    pub fn operationOpened(self: *Positions, turn: u64, operation: u64, response: bool, effort: effort_facts.Plan) void {
        self.opened_call = operation;
        self.effortMoved(.{ .opened = effort });
        self.event(.{ .operation_opened = .{ .turn = turn, .operation = operation, .response = response } });
    }

    pub fn effortMoved(self: *Positions, how: union(enum) { opened: effort_facts.Plan, uncertain }) void {
        switch (how) {
            .opened => |plan| if (plan == .known) {
                self.effort = .{ .set = plan.known.next };
            },
            .uncertain => self.effort = .forget,
        }
    }

    pub fn actionBound(self: *Positions, operation: u64, action: u64, runner: tool_record.Runner, authorized: bool, started: bool) void {
        self.event(.{ .call_bound = .{ .operation = operation } });
        if (started) self.event(.action_attempted) else self.bound.add(action, runner, authorized);
    }

    fn owed(self: *const Positions) ?struct { changed: bool, after: session_state.Owed } {
        const folded = switch (self.claim) {
            .folded => |folded| folded,
            else => return null,
        };
        const before = self.owed_written orelse session_state.owed(folded.stored) orelse return null;
        const after = session_state.owed(folded.state) orelse return null;
        return .{ .changed = before.since != after.since, .after = after };
    }

    pub fn messageAdmitted(self: *Positions) void {
        self.messaged = true;
    }

    pub fn derived(self: *Positions, state: session_state.State) void {
        self.claim = self.claim.after(.{ .derived = state });
    }

    fn change(self: *const Positions) error{CorruptStore}!?HeadChange {
        const write = self.claim.write();
        if (write == .unknown) return error.CorruptStore;
        if (self.taken == 0 and write == .keep and self.effort == .keep and self.context == null and self.offer == null and std.meta.eql(self.history, history_totals.Totals{})) return null;
        return .{
            .head = self.head,
            .following = self.head.next_position.get() + self.taken,
            .state = if (write == .set) write.set else if (self.claim == .folded) self.claim.folded.state else .idle,
            .writes_open = write == .set,
            .history = self.history,
            .effort = self.effort,
            .offer = self.offer,
            .opened_call = self.opened_call,
        };
    }

    fn sessionWrite(self: *Positions) error{CorruptStore}!?record_state.Args {
        if (@import("builtin").is_test and self.claim == .unread_moved) @panic("a write moved the head of a Session no read of its Access found");
        const saved = try self.change() orelse return null;
        return saved.args(&self.encoded, self.context);
    }

    pub fn added(self: *Positions, piece: history_totals.Piece) void {
        if (piece == .entry) self.event(.context_advanced);
        self.history.add(piece);
    }

    pub fn addedInput(self: *Positions, weight: admission_rule.Weight) void {
        self.event(.context_advanced);
        self.history.entry += weight.bytes + weight.skill_bytes;
        self.history.entry_parts += weight.parts;
    }

    pub fn writeContext(self: *Positions, text: []const u8, base_position: u64, new_base: u64) void {
        self.context = .{ .text = text, .base_position = base_position, .new_base = new_base };
    }

    pub fn writeOffer(self: *Positions, stored_key: u64, stored_set: u64, key: u64, set: u64) void {
        if (key != stored_key or set != stored_set) self.offer = .{ .key = key, .set = set };
    }

    pub fn closed(self: *Positions, turn_id: u64) !void {
        self.event(.turn_closed);
        if (self.closing_turn != null) return error.CorruptStore;
        self.closing_turn = turn_id;
    }

    pub fn firstTaken(self: *const Positions) u64 {
        std.debug.assert(self.taken != 0);
        return self.head.next_position.get();
    }

    pub fn take(self: *Positions, count: u64) error{SessionPositionExhausted}!u64 {
        const first = self.head.next_position.get() + self.taken;
        if (count > std.math.maxInt(i64) - first) return error.SessionPositionExhausted;
        self.taken += count;
        return first;
    }
};

pub const HeadChange = struct {
    const Base = struct {
        session: change_ring.Id,
        previous: u64,
        following_position: u64,
        state_detail: rsql.RowText(session_state.detail.max_bytes),
        turn_id: u64,
        call_id: u64,
        action_count: u64,
        continues: u64,
        queued: u64,
        entry_bytes: u64,
        entry_parts: u64,
        item_bytes: u64,
        result_bytes: u64,
        result_parts: u64,
    };
    const Admission = struct {
        writes_effort: bool,
        effort_binding: ?u64,
        effort_revision: u64,
        effort_first: ?effort_facts.Effort,
        effort_last: ?effort_facts.Effort,
        effort_override: ?effort_facts.Effort,
        writes_offer: bool,
        offer_key: u64,
        offer_set: u64,
    };
    const AdmissionRow = blk: {
        const base = @typeInfo(Base).@"struct";
        const extra = @typeInfo(Admission).@"struct";
        const count = base.field_names.len + extra.field_names.len;
        var names: [count][]const u8 = undefined;
        for (base.field_names ++ extra.field_names, 0..) |name, i| names[i] = name;
        const attrs: [count]std.lang.Type.Struct.FieldAttributes = @splat(.{});
        break :blk @Struct(.auto, null, &names, base.field_types ++ extra.field_types, &attrs);
    };

    pub const Statement = SetHead(Base, "");
    pub const AdmissionStatement = SetHead(AdmissionRow, ",effort_binding=CASE WHEN r.writes_effort THEN r.effort_binding ELSE session_state.effort_binding END,effort_revision=CASE WHEN r.writes_effort THEN r.effort_revision ELSE session_state.effort_revision END," ++
        "effort_first=CASE WHEN r.writes_effort THEN r.effort_first ELSE session_state.effort_first END,effort_last=CASE WHEN r.writes_effort THEN r.effort_last ELSE session_state.effort_last END," ++
        "effort_override=CASE WHEN r.writes_effort THEN r.effort_override ELSE session_state.effort_override END,offer_key=CASE WHEN r.writes_offer THEN r.offer_key ELSE session_state.offer_key END," ++
        "offer_set=CASE WHEN r.writes_offer THEN r.offer_set ELSE session_state.offer_set END");

    pub fn isStatement(comptime S: type) bool {
        return S == Statement or S == AdmissionStatement;
    }

    fn SetHead(comptime Row: type, comptime extra: []const u8) type {
        return rsql.Write(.{
            .sql = "UPDATE session_state SET next_position=r.following_position,detail=r.state_detail," ++
                "open_turn_id=r.turn_id,open_call_id=r.call_id,open_action_count=r.action_count,turn_continues=r.continues,queue_first=nullif(r.queued,0)," ++
                "history_entry_bytes=history_entry_bytes+r.entry_bytes,history_entry_parts=history_entry_parts+r.entry_parts,history_item_bytes=history_item_bytes+r.item_bytes," ++
                "history_result_bytes=history_result_bytes+r.result_bytes,history_result_parts=history_result_parts+r.result_parts," ++
                "first_parts_position=CASE WHEN first_parts_position=0 AND r.entry_parts+r.result_parts<>0 THEN r.previous ELSE first_parts_position END" ++
                extra ++ " " ++
                "FROM @rows(?1) r WHERE session_state.session_ref=r.session AND session_state.next_position=r.previous",
            .Args = rsql.RowList(Row),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        });
    }

    pub const ObligationStatement = writeObligation(error.SetCountMiss);

    fn writeObligation(comptime otherwise: anyerror) type {
        return rsql.Write(.{
            .sql = "UPDATE session SET obligation_since=r.since FROM @rows(?1) r WHERE session.session_ref=r.session",
            .Args = rsql.RowList(struct { session: change_ring.Id, since: ?u64 }),
            .expect = .{ .counted = .{ .otherwise = otherwise } },
        });
    }

    const Obligation = union(enum) { unchanged, changed: ObligationStatement.Args.Row, unknown };

    head: rsql.SessionHead,
    following: u64,
    state: session_state.State,
    writes_open: bool,
    history: history_totals.Totals,
    effort: @FieldType(Positions, "effort"),
    offer: @FieldType(Positions, "offer"),
    opened_call: u64,
    owed: Obligation = .unknown,

    pub fn of(positions: *const Positions) error{CorruptStore}!?HeadChange {
        std.debug.assert(positions.context == null);
        var saved = try positions.change() orelse return null;
        if (!saved.writes_open and positions.claim != .folded) return error.CorruptStore;
        saved.writes_open = true;
        if (positions.owed()) |owed| {
            saved.owed = if (owed.changed) .{ .changed = .{ .session = saved.head.ref, .since = owed.after.since } } else .unchanged;
        }
        return saved;
    }

    pub fn obligation(self: *const HeadChange) Obligation {
        return self.owed;
    }

    fn args(self: *const HeadChange, encoded: *session_state.detail.Bytes, projection: @FieldType(Positions, "context")) record_state.Args {
        const expected = self.head.next_position.get();
        const next = self.following;
        const open: session_state.Open = if (self.writes_open) session_state.openOf(self.state) else .none;
        encoded.* = session_state.detail.encode(if (self.writes_open) self.state else .idle);
        return .{
            .session = self.head,
            .next = next,
            .turn_id = open.turn_id,
            .call_id = open.call_id,
            .action_count = open.action_count,
            .writes_open = self.writes_open,
            .detail = encoded.slice(),
            .continues = open.continues,
            .expected = expected,
            .writes_effort = self.effort != .keep,
            .effort_binding = if (self.effort == .set) self.effort.set.binding else null,
            .effort_revision = if (self.effort == .set) self.effort.set.revision else 0,
            .effort_first = if (self.effort == .set) self.effort.set.first else null,
            .effort_last = if (self.effort == .set) self.effort.set.last else null,
            .effort_override = if (self.effort == .set) self.effort.set.override else null,
            .writes_context = projection != null,
            .context = if (projection) |context| context.text else "",
            .context_base_position = if (projection) |context| context.base_position else 0,
            .queue_first = open.queue_first,
            .entry_bytes = self.history.entry,
            .entry_parts = self.history.entry_parts,
            .item_bytes = self.history.item,
            .result_bytes = self.history.result,
            .result_parts = self.history.result_parts,
            .new_base = if (projection) |context| context.new_base else 0,
            .writes_offer = self.offer != null,
            .offer_key = if (self.offer) |offer| offer.key else 0,
            .offer_set = if (self.offer) |offer| offer.set else 0,
        };
    }

    pub fn append(self: *const HeadChange, list: anytype, heads: *rsql.HeadsRead) void {
        const S = if (@TypeOf(list.*).Args == AdmissionStatement.Args) AdmissionStatement else Statement;
        var encoded: session_state.detail.Bytes = undefined;
        list.add(self.asRow(S, &encoded, heads));
    }

    fn asRow(self: *const HeadChange, comptime S: type, encoded: *session_state.detail.Bytes, heads: *rsql.HeadsRead) S.Args.Row {
        const wide = S == AdmissionStatement;
        if (!wide) std.debug.assert(self.effort == .keep and self.offer == null and self.opened_call == 0);
        const values = self.args(encoded, null);
        heads.wrote(&self.head.ref, self.state, null);
        const base: Base = .{
            .session = values.session.ref,
            .previous = values.expected,
            .following_position = values.next,
            .state_detail = .{ .bytes = values.detail },
            .turn_id = values.turn_id,
            .call_id = values.call_id,
            .action_count = values.action_count,
            .continues = @intFromBool(values.continues),
            .queued = values.queue_first orelse 0,
            .entry_bytes = values.entry_bytes,
            .entry_parts = values.entry_parts,
            .item_bytes = values.item_bytes,
            .result_bytes = values.result_bytes,
            .result_parts = values.result_parts,
        };
        if (wide) {
            var row: AdmissionRow = undefined;
            inline for (comptime std.meta.fieldNames(Base)) |name| @field(row, name) = @field(base, name);
            inline for (comptime std.meta.fieldNames(Admission)) |name| @field(row, name) = @field(values, name);
            return row;
        } else return base;
    }
};

const record_state = rsql.Write(.{
    .sql = "UPDATE session_state SET next_position=?2,open_turn_id=CASE WHEN ?6 THEN ?3 ELSE open_turn_id END," ++
        "open_call_id=CASE WHEN ?6 THEN ?4 ELSE open_call_id END,open_action_count=CASE WHEN ?6 THEN ?5 ELSE open_action_count END," ++
        "detail=CASE WHEN ?6 THEN ?7 ELSE detail END,turn_continues=CASE WHEN ?6 THEN ?9 ELSE turn_continues END,effort_binding=CASE WHEN ?10 THEN ?11 ELSE effort_binding END,effort_revision=CASE WHEN ?10 THEN ?12 ELSE effort_revision END," ++
        "effort_first=CASE WHEN ?10 THEN ?13 ELSE effort_first END,effort_last=CASE WHEN ?10 THEN ?14 ELSE effort_last END,effort_override=CASE WHEN ?10 THEN ?15 ELSE effort_override END," ++
        "context=CASE WHEN ?16 THEN ?17 ELSE context END,context_base_position=CASE WHEN ?16 THEN ?18 ELSE context_base_position END," ++
        "history_entry_bytes=history_entry_bytes+?19,history_entry_parts=history_entry_parts+?20,history_item_bytes=history_item_bytes+?21," ++
        "history_result_bytes=history_result_bytes+?22,history_result_parts=history_result_parts+?23,queue_first=CASE WHEN ?6 THEN ?24 ELSE queue_first END," ++
        "first_parts_position=CASE WHEN first_parts_position=0 AND ?20+?23<>0 THEN ?8 ELSE first_parts_position END," ++
        "context_base_operation=CASE WHEN ?25<>0 THEN ?25 ELSE context_base_operation END," ++
        "offer_key=CASE WHEN ?26 THEN ?27 ELSE offer_key END,offer_set=CASE WHEN ?26 THEN ?28 ELSE offer_set END " ++
        "WHERE session_ref=@session(?1) AND next_position=?8",
    .Args = struct {
        session: rsql.SessionHead,
        next: u64,
        turn_id: u64,
        call_id: u64,
        action_count: u64,
        writes_open: bool,
        detail: []const u8,
        expected: u64,
        continues: bool,
        writes_effort: bool,
        effort_binding: ?u64,
        effort_revision: u64,
        effort_first: ?effort_facts.Effort,
        effort_last: ?effort_facts.Effort,
        effort_override: ?effort_facts.Effort,
        writes_context: bool,
        context: []const u8,
        context_base_position: u64,
        entry_bytes: u64,
        entry_parts: u64,
        item_bytes: u64,
        result_bytes: u64,
        result_parts: u64,
        queue_first: ?u64,
        new_base: u64,
        writes_offer: bool,
        offer_key: u64,
        offer_set: u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const app_declaration_rows = 2 * app_tools.max_records;
const carried_rows = 2 + 2 + 2;

pub const InsertedContent = struct { digest: [32]u8, length: u64, private: bool, content_id: u64 };

pub const ContentSink = engine.ContentSink;
pub const wide_capacity = 512;
pub const ContentRow = engine.ContentRow;

pub const poison_byte = 0xAA;

pub const Found = enum(u8) {
    pending,
    found,
    missing,

    pub fn get(found: Found) bool {
        return switch (found) {
            .found => true,
            .missing => false,
            .pending => @panic("a readInto result was read before the pass that steps it"),
        };
    }
};
const poisons = @import("builtin").mode == .debug or @import("builtin").is_test;

const max_borrowed = 4;

const Borrowed = if (poisons) struct {
    slices: [max_borrowed][]const u8 = undefined,
    count: u8 = 0,
    sum: u64 = 0,
    name: []const u8 = "",

    fn of(comptime Args: type, args: *const Args) Borrowed {
        const info = @typeInfo(Args).@"struct";
        const fields = comptime count: {
            var count = 0;
            for (info.field_types) |Field| count += @intFromBool(sqlite.borrows(Field));
            break :count count;
        };
        if (fields > max_borrowed) @compileError(std.fmt.comptimePrint("rsql: a statement reads at most {d} arguments in place", .{max_borrowed}));
        var result: Borrowed = .{ .name = @typeName(Args) };
        inline for (info.field_names, info.field_types) |name, Field| {
            if (comptime !sqlite.borrows(Field)) continue;
            if (sqlite.borrowed(Field, @field(args, name))) |bytes| {
                result.slices[result.count] = bytes;
                result.count += 1;
            }
        }
        result.sum = checksum(result.slices[0..result.count]);
        return result;
    }

    fn ofBytes(bytes: []const u8) Borrowed {
        var result: Borrowed = .{ .count = 1, .name = "content payload" };
        result.slices[0] = bytes;
        result.sum = checksum(result.slices[0..1]);
        return result;
    }

    fn check(borrowed: *const Borrowed) void {
        if (checksum(borrowed.slices[0..borrowed.count]) != borrowed.sum)
            std.debug.panic("bytes a queued statement reads in place changed before the pass that steps it: {s}", .{borrowed.name});
    }

    fn checksum(slices: []const []const u8) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (slices) |bytes| {
            hash.update(std.mem.asBytes(&bytes.len));
            hash.update(bytes);
        }
        return hash.final();
    }
} else struct {
    fn of(comptime Args: type, _: *const Args) Borrowed {
        return .{};
    }

    fn ofBytes(_: []const u8) Borrowed {
        return .{};
    }

    fn check(_: *const Borrowed) void {}
};

const TestCount = if (@import("builtin").is_test) u32 else u0;

fn bump(count: *TestCount) void {
    if (TestCount != u0) count.* += 1;
}

pub const Tail = struct {
    context: *anyopaque,
    step: *const fn (*anyopaque) bool,
};

pub const Unfollowed = struct {
    pub fn queue(_: *Unfollowed, _: anytype) void {}
    pub fn followed(_: *Unfollowed) void {}
};

fn failureClass(err: ?anyerror) pass_plan.Class {
    const failure = err orelse return .none;
    return if (pass_plan.fences(failure)) .fencing else .ordinary;
}

fn hostWide(comptime S: type) bool {
    const owner = rsql.schema.ownerOf(S.target);
    return (owner == .config or owner == .store) and !std.mem.eql(u8, S.target, "store_lane") and !std.mem.eql(u8, S.target, "session_publication");
}

fn identityMarks(took: bool, issued: anytype, fence_saves_marks: bool) ?store_core.IdentityMarks.Args {
    if (fence_saves_marks or !took) return null;
    var marks: store_core.IdentityMarks.Args = undefined;
    inline for (comptime std.enums.values(store_core.Identity)) |column| @field(marks, @tagName(column)) = issued.get(column) - 1;
    return marks;
}

pub const Path = enum { loop, edge, activity };

const RawRead = union(enum) {
    idle,
    sent,
    failed: Failure,

    const Event = union(enum) { send, fail: Failure, take };

    fn on(raw: *RawRead, event: Event) void {
        raw.* = switch (event) {
            .send => sent: {
                std.debug.assert(raw.* == .idle);
                break :sent .sent;
            },
            .fail => |err| failed: {
                std.debug.assert(raw.* == .sent);
                break :failed .{ .failed = err };
            },
            .take => .idle,
        };
    }
};

pub const Abandon = struct {
    executor: store_core.BatchExecutor,
    rollback: ?write_batch.Undo = null,
    discarded: Failure!void = {},

    pub fn advance(self: *Abandon) Failure!bool {
        if (self.rollback) |*rollback| if (try rollback.advance(&self.executor)) return true;
        try self.discarded;
        return false;
    }

    pub fn answered(self: *Abandon) bool {
        return self.executor.answered();
    }

    pub fn awaitAnswer(self: *Abandon) void {
        self.executor.awaitAnswer();
    }
};

const MailPass = struct {
    const Publication = @import("domain/command.zig").Publication;
    const content = @import("domain/content.zig");
    const Posts = @import("domain/mail.zig").Posts;
    const Reconcile = session_obligation.ReconcileSet;
    stage: enum { writes, next, closing, lookup, owed } = .writes,
    pending: union {
        closing: struct {
            keys: Publication.Read.Args.Buffer = .{},
            row: Publication.Read.Row = undefined,
            stop: Publication.Stop.Row = undefined,
        },
        posts: Posts,
        edges: Reconcile.Edges,
    } = undefined,
    result: Publication = .{},
    claim: usize = 0,

    fn advance(self: *MailPass, a: anytype) !bool {
        while (true) switch (self.stage) {
            .writes => {
                self.stage = .next;
                if (a.queued != 0) return true;
            },
            .next => {
                while (self.claim < a.claimed) : (self.claim += 1) {
                    const claim = &a.claims[self.claim];
                    const turn = claim.closing_turn orelse continue;
                    self.pending = .{ .closing = .{} };
                    const closing = &self.pending.closing;
                    closing.keys.add(.{ .turn = turn, .session = claim.head.ref });
                    a.read(Publication.Read, closing.keys.args(), &closing.row);
                    a.read(Publication.Stop, .{ .turn = turn }, &closing.stop);
                    self.stage = .closing;
                    return true;
                }
                if (a.obligation_count == 0 or !a.obligation_moved) return false;
                self.pending = .{ .edges = .{} };
                Reconcile.queueEdges(a, &self.pending.edges, a.obligation_heads[0..a.obligation_count]);
                a.obligation_count = 0;
                self.stage = .owed;
                return true;
            },
            .closing => {
                const claim = &a.claims[self.claim];
                const turn = claim.closing_turn.?;
                claim.closing_turn = null;
                self.claim += 1;
                if (!try self.result.freeze(claim.head.ref, turn, &self.pending.closing.row, self.pending.closing.stop)) {
                    self.stage = .next;
                    continue;
                }
                content.lookup(a, &self.result.held);
                self.stage = .lookup;
                return true;
            },
            .lookup => {
                const id = content.singleChunk(a, &self.result.held, self.result.bytes) catch |err| switch (err) {
                    error.ContentTooLarge => return error.CorruptStore,
                    else => |other| return other,
                };
                self.pending = .{ .posts = .{} };
                self.pending.posts.append(try Posts.issue(a, self.result.pair), .ending, .{ .content = id }) catch return error.CorruptStore;
                self.pending.posts.post(a);
                self.stage = .next;
                return true;
            },
            .owed => {
                try Reconcile.settleEdges(a, &self.pending.edges, HeadChange.writeObligation(error.CorruptStore));
                a.obligation_moved = false;
                return false;
            },
        };
    }
};

pub fn WritePass(comptime Refusal: type) type {
    return struct {
        shape: Shape = .reconcile,
        follows: bool = false,

        pub const Shape = union(enum) {
            plain,
            reconcile,
            standalone,
            refused: Refusal,
            writes: struct { commits: bool, carries: bool },
        };
    };
}

fn onlyReads(comptime mode: Mode) void {
    if (mode != .read and mode != .survey) @compileError("only the transition runner opens a writing Access");
}

pub fn Access(comptime mode: Mode, comptime Guards: type) type {
    onlyReads(mode);
    return AccessOn(.loop, mode, Guards);
}

pub fn EdgeAccess(comptime mode: Mode, comptime Guards: type) type {
    onlyReads(mode);
    return AccessOn(.edge, mode, Guards);
}

pub fn AccessOn(comptime path: Path, comptime mode: Mode, comptime Guards: type) type {
    return struct {
        const Self = @This();
        pub const Error = Guards || Failure;
        const reads_only = mode == .read or mode == .survey;
        pub const keeps_heads = !reads_only and mode != .single;
        const transacts = mode == .write or mode == .settlement;
        const max_queued = pass_plan.capacity(mode);
        const expandable = mode == .settlement or path == .activity;
        const checks_calls = keeps_heads and @import("builtin").is_test;

        lane: *store_core.Lane,
        phase: enum { lazy, opened, ended } = .lazy,
        failure: ?Error = null,
        sent: bool = false,
        resumable: bool = false,
        raw: RawRead = .idle,
        failed_sql: ?[*:0]const u8 = null,
        queue: [max_queued]Queued = undefined,
        expanded: if (expandable) ?[]Queued else void = if (expandable) null else {},
        queued: u16 = 0,
        tail: if (mode == .survey) bool else void = if (mode == .survey) false else {},
        passes: TestCount = 0,
        claims: [if (reads_only or mode == .single) 0 else max_claims]Positions = undefined,
        claimed: u8 = 0,
        opened_calls: [if (checks_calls) rsql.HeadsRead.capacity else 0]u64 = undefined,
        opened_count: if (checks_calls) u8 else u0 = 0,
        obligation_heads: [if (reads_only or mode == .single) 0 else rsql.HeadsRead.capacity]change_ring.Id = undefined,
        obligation_count: u8 = 0,
        mail: if (publishes) ?*MailPass else void = if (publishes) null else {},
        peer_mail: bool = false,
        obligation_moved: bool = false,
        readiness_moved: bool = false,
        rides: enum { unasked, yes, no } = .unasked,
        taken: [if (reads_only or mode == .single) 0 else max_taken]u64 = @splat(0),
        taken_rows: [if (reads_only or mode == .single) 0 else max_taken]bool = @splat(false),
        taken_count: u64 = 0,
        pending_rows: [max_pending_rows]?ContentRow = @splat(null),
        inserted: [if (reads_only or mode == .single) 0 else max_inserted]InsertedContent = undefined,
        inserted_count: u8 = 0,
        heads_read: ?*rsql.HeadsRead = null,
        owners: WriteOwners = .{},

        const publishes = keeps_heads;
        const max_inserted = app_declaration_rows + carried_rows;
        comptime {
            std.debug.assert(@typeInfo(@FieldType(tool_set.AppSaving, "pairs")).array.len == app_tools.max_records);
        }
        const max_taken = max_inserted;
        const max_pending_rows = 4;

        const max_sessions = 2;

        const Queued = struct {
            run: *const fn (*Self, *const Queued) Error!void,
            statement: ?engine.Statement,
            target: union {
                destination: *anyopaque,
                into: struct { row: *anyopaque, found: *Found },
                each: struct { visitor: *anyopaque, limit: u64 },
                payload: struct { content_id: u64, bytes: []const u8 },
                counted: u64,
                none: void,
            },
            borrowed: Borrowed = .{},
        };

        pub fn open(entry: *const store_core.Entry) Self {
            return .{ .lane = entry.lane, .heads_read = headsOf(entry.lane) };
        }

        pub fn initResumable(a: *Self, entry: *const store_core.Entry) void {
            a.* = .open(entry);
            a.resumable = entry.lane.engine.batches();
        }

        pub fn initOwners(a: *Self, entry: *const store_core.Entry, owners: WriteOwners) void {
            a.initResumable(entry);
            a.owners = owners;
        }

        pub fn reserveWidePass(a: *Self) void {
            comptime std.debug.assert(mode == .settlement);
            if (a.resumable) a.expand(wide_capacity);
        }

        fn expand(a: *Self, limit: u16) void {
            const slots = std.heap.page_allocator.alloc(Queued, limit) catch return;
            @memcpy(slots[0..a.queued], a.queue[0..a.queued]);
            a.expanded = slots;
        }

        fn slotsOf(a: *Self) []Queued {
            if (expandable) if (a.expanded) |slots| return slots;
            return &a.queue;
        }

        fn headsOf(lane: *store_core.Lane) ?*rsql.HeadsRead {
            if (comptime !keeps_heads) return null;
            const heads = &lane.shard.heads_read;
            heads.* = .{};
            return heads;
        }

        pub fn readHeadsFor(a: *Self, writer: anytype) void {
            a.heads_read = writer.heads_read;
        }

        pub fn read(a: *Self, comptime S: type, args: S.Args, destination: *S.Result) void {
            comptime std.debug.assert(S.kind == .read and S.cardinality != .each);
            if (comptime S.cardinality == .optional and (@sizeOf(S.Row) > 1024 or rsql.fillsInPlace(S.Row)))
                @compileError("rsql: a Row over 1 KiB, or one that points into the caller's memory, is read with readInto: " ++ S.sql);
            if (a.queueStatement(S, &args, runRead(S), .{ .destination = destination })) poison(destination);
        }

        pub fn readInto(a: *Self, comptime S: type, args: S.Args, row: *S.Row, found: *Found) void {
            comptime std.debug.assert(S.kind == .read and S.cardinality == .optional);
            found.* = .pending;
            _ = a.queueStatement(S, &args, runInto(S), .{ .into = .{ .row = row, .found = found } });
        }

        pub fn readFits(a: *Self, comptime S: type, args: S.Args) !bool {
            comptime std.debug.assert(S.kind == .read and !S.uses_now);
            std.debug.assert(a.queued == 0);
            a.ensureOpen();
            if (a.failure) |err| return err;
            return a.lane.engine.fits(S, &args, 0, false);
        }

        pub fn readEach(a: *Self, comptime S: type, args: S.Args, limit: u64, visitor: anytype) void {
            a.readEachFrom(S, &args, limit, visitor);
        }

        pub fn readEachFrom(a: *Self, comptime S: type, args: *const S.Args, limit: u64, visitor: anytype) void {
            comptime std.debug.assert(S.kind == .read and S.cardinality == .each);
            if (comptime eachVisitorError(S.Row, @TypeOf(visitor.*))) |message| @compileError(message ++ ": " ++ S.sql);
            _ = a.queueStatement(S, args, runEach(S, @TypeOf(visitor.*)), .{ .each = .{ .visitor = visitor, .limit = limit } });
        }

        pub fn run(a: *Self) Error!void {
            a.sendRound();
            a.awaitAnswer();
            return a.receiveRound();
        }

        pub fn sendRound(a: *Self) void {
            if (@import("builtin").is_test) a.lane.host.testing_content_work.rounds +|= 1;
            a.sendPass();
        }

        pub fn receiveRound(a: *Self) Error!void {
            a.receivePass(null);
            if (a.failure) |err| return err;
        }

        fn flush(a: *Self) void {
            if (a.resumable) {
                a.failure = a.failure orelse error.StatementFailed;
                return;
            }
            a.sendPass();
            a.awaitAnswer();
            a.receivePass(null);
        }

        pub fn awaitAnswer(a: *Self) void {
            if (a.sent and a.failure == null) a.lane.engine.awaitAnswer() catch |err| {
                a.failure = err;
            };
        }

        pub fn sendPass(a: *Self) void {
            std.debug.assert(!a.sent);
            if (mode == .survey) if (a.tail) {
                if (a.failure == null) a.failure = error.StatementFailed;
                return;
            };
            bump(&a.passes);
            if (a.lane.engine.batches() and a.failure == null)
                for (a.slotsOf()[0..a.queued]) |*entry| entry.borrowed.check();
            if (a.queued != 0 or a.failure != null) a.lane.owesAnswer();
            if (a.queued != 0 and a.failure == null) {
                if (@import("builtin").is_test) a.lane.host.testingAccessPasses().* += 1;
                a.sendMessage();
            }
        }

        fn sendMessage(a: *Self) void {
            a.sent = true;
            a.lane.engine.sendPass() catch |err| {
                a.failure = err;
            };
        }

        pub fn answered(a: *Self) bool {
            if (!a.sent or a.failure != null) return true;
            return a.lane.engine.answered() catch |err| {
                a.failure = err;
                return true;
            };
        }

        pub fn receivePass(a: *Self, tail: ?Tail) void {
            if (mode == .survey) if (a.tail and !a.sent) return;
            if (a.sent or a.queued != 0 or a.failure != null) a.lane.owesAnswer();
            if (a.sent and a.failure == null) a.lane.engine.receivePass() catch |err| {
                a.failure = err;
            };
            const sent = a.sent;
            a.sent = false;
            for (a.slotsOf()[0..a.queued]) |*entry| {
                if (a.failure != null) break;
                if (!a.lane.engine.batches()) entry.borrowed.check();
                entry.run(a, entry) catch |err| {
                    a.failure = err;
                };
                a.lane.engine.endStatement(entry.statement);
            }
            const tail_failed = if (tail) |reads| a.failure == null and !reads.step(reads.context) else false;
            if (sent or a.queued != 0) a.lane.engine.finishPass() catch |err| {
                if (pass_plan.surviving(failureClass(a.failure), tail_failed, failureClass(err), .none) == .finish) a.failure = err;
            };
            a.resetQueued() catch |err| {
                if (pass_plan.surviving(failureClass(a.failure), false, .none, failureClass(err)) == .reset) a.failure = err;
            };
        }

        pub fn failedOn(a: *const Self, comptime S: type) bool {
            return a.failed_sql == S.sql.ptr;
        }

        pub fn transactionOpen(a: *const Self) bool {
            comptime std.debug.assert(transacts);
            if (a.phase != .opened or a.failure != null) return false;
            std.debug.assert(a.lane.engine.inWriteTransaction());
            return true;
        }

        pub fn positions(a: *Self, head: rsql.SessionHead) error{TooManyPositionClaims}!*Positions {
            comptime std.debug.assert(!reads_only and mode != .single);
            a.touch(head, false);
            return a.claimPositions(head);
        }

        pub fn activityPosition(a: *Self, head: rsql.SessionHead) !u64 {
            a.lane.shard.touched.touch(&head.ref, head.workspace_key.get());
            return (try a.claimPositions(head)).take(1);
        }

        fn claimPositions(a: *Self, head: rsql.SessionHead) error{TooManyPositionClaims}!*Positions {
            for (a.claims[0..a.claimed]) |*claim| if (std.mem.eql(u8, &claim.head.ref, &head.ref)) return claim;
            if (a.claimed == a.claims.len) return error.TooManyPositionClaims;
            a.claims[a.claimed] = .of(head, a.heads_read.?.find(&head.ref));
            a.claimed += 1;
            return &a.claims[a.claimed - 1];
        }

        pub fn second(a: *Self) !u64 {
            return @intCast(try store_core.transactionSecond(a.lane));
        }

        pub fn created(a: *Self, head: rsql.SessionHead, state: session_state.State) void {
            comptime std.debug.assert(!reads_only and mode != .single);
            a.owners.on(.{ .created = &head.ref });
            a.heads_read.?.created(&head.ref, state);
        }

        fn sessionsOf(value: anytype) [sessionCount(@TypeOf(value.*))]*const change_ring.Id {
            const Value = @TypeOf(value.*);
            var refs: [sessionCount(Value)]*const change_ring.Id = undefined;
            var at: usize = 0;
            inline for (comptime std.meta.fieldNames(Value)) |name| {
                switch (@FieldType(Value, name)) {
                    rsql.SessionHead => {
                        refs[at] = &@field(value, name).ref;
                        at += 1;
                    },
                    change_ring.Id => if (comptime std.mem.eql(u8, name, "session")) {
                        refs[at] = &@field(value, name);
                        at += 1;
                    },
                    else => {},
                }
            }
            return refs;
        }

        fn sessionCount(comptime Value: type) usize {
            var count: usize = 0;
            for (std.meta.fieldNames(Value)) |name| switch (@FieldType(Value, name)) {
                rsql.SessionHead => count += 1,
                change_ring.Id => count += @intFromBool(std.mem.eql(u8, name, "session")),
                else => {},
            };
            return count;
        }

        pub fn outsider(a: *const Self, value: anytype) ?change_ring.Id {
            for (sessionsOf(value)) |ref| if (!a.owners.admits(ref)) return ref.*;
            if (comptime @hasDecl(@TypeOf(value.*), "Sessions")) {
                var rows = value.sessions();
                while (rows.next()) |ref| if (!a.owners.admits(&ref)) return ref;
            }
            return null;
        }

        fn checkOwners(a: *Self, comptime S: type, value: anytype) void {
            if (a.lane.count > 1) {
                for (sessionsOf(value)) |ref| a.checkHome(ref);
                if (comptime @hasDecl(@TypeOf(value.*), "Sessions")) {
                    var rows = value.sessions();
                    while (rows.next()) |ref| a.checkHome(&ref);
                }
            }
            if (comptime !@import("builtin").is_test) return;
            if (a.outsider(value)) |owner| std.debug.panic("a write names Session {s} outside its write owners: {s}", .{ &owner, S.sql });
        }

        fn checkHome(a: *Self, ref: *const change_ring.Id) void {
            if (!a.lane.homes(ref)) a.failure = a.failure orelse error.SessionOutsideLane;
        }

        fn checkHostLane(a: *Self) void {
            if (a.lane.index != 0) a.failure = a.failure orelse error.HostOutsideLane;
        }

        pub fn write(a: *Self, comptime S: type, args: S.Args) void {
            if (comptime @hasDecl(S, "Batch")) {
                const list = args.buffer;
                if (a.lane.engine.batches()) {
                    for (list.rows.slice()) |row| list.encoded.add(row);
                    return a.write(S.Batch, list.encoded.args());
                }
                for (list.rows.slice()) |*row| a.queueWrite(S.Batch, row, .{ .none = {} }, .unnamed);
                return;
            }
            if (S.expect == .counted) @compileError("rsql: a .counted write states its rows through writeCount: " ++ S.sql);
            a.queueWrite(S, &args, .{ .none = {} }, .unnamed);
        }

        pub fn stopped(a: *Self, head: rsql.SessionHead) void {
            const touched = &a.lane.shard.touched;
            touched.touch(&head.ref, head.workspace_key.get());
            touched.mark(&head.ref, .{ .controlled = true });
        }

        pub fn openedCall(a: *Self, operation: u64) void {
            if (checks_calls) {
                if (operation == 0) return;
                a.opened_calls[a.opened_count] = operation;
                a.opened_count += 1;
            }
        }

        pub fn writeHeads(a: *Self, list: anytype) void {
            const S = if (@TypeOf(list.*).Args == HeadChange.AdmissionStatement.Args) HeadChange.AdmissionStatement else HeadChange.Statement;
            _ = a.queueStatement(S, &list.args(), runWrite(S, .host), .{ .counted = list.count });
        }

        pub fn writeCount(a: *Self, comptime S: type, args: S.Args, rows: u64) void {
            if (S.expect != .counted) @compileError("rsql: writeCount queues only a .counted write: " ++ S.sql);
            a.queueWrite(S, &args, .{ .counted = rows }, .unnamed);
        }

        pub fn writeStaged(a: *Self, comptime S: type, args: S.Args, rows: u64) void {
            if (S.expect != .counted) @compileError("rsql: writeStaged queues only a .counted write: " ++ S.sql);
            a.queueWrite(S, &args, .{ .counted = rows }, .staged);
        }

        pub fn stageRow(a: *Self, comptime S: type, list: *S.Args.Slice, value: anytype, count: u64, single: bool) void {
            var encoded: session_state.detail.Bytes = undefined;
            const row = if (comptime HeadChange.isStatement(S)) value.asRow(S, &encoded, a.heads_read.?) else value;
            a.checkOwners(S, &row);
            if (comptime session_facts.movesControl(S.sql)) a.markRowControl(row);
            if (!single or a.lane.engine.batches()) return list.add(row);
            const target: @FieldType(Queued, "target") = .{ .counted = count };
            if (comptime rsql.sqliteOne(S) != null) {
                if (comptime HeadChange.isStatement(S)) {
                    _ = a.queueStatement(S, &row, runWrite(S, .host), target);
                } else a.queueWrite(S, &row, target, .staged);
            } else {
                list.add(row);
                a.writeStaged(S, list.args(), count);
                list.count = 0;
            }
        }

        fn markRowControl(a: *Self, row: anytype) void {
            const touched = &a.lane.shard.touched;
            if (comptime @hasField(@TypeOf(row), "session") and @FieldType(@TypeOf(row), "session") == change_ring.Id) {
                touched.markControl(&row.session);
            } else touched.mark(null, .{ .controlled = true });
        }

        const Rows = enum { unnamed, staged };

        fn queueWrite(a: *Self, comptime S: type, args: anytype, target: @FieldType(Queued, "target"), comptime rows: Rows) void {
            comptime std.debug.assert(S.kind == .write and !reads_only and S.session_fields.len <= max_sessions);
            const moves = comptime session_obligation.moves(S.sql);
            if (comptime moves and S.session_fields.len == 0) a.touch(null, true);
            if (comptime session_facts.movesReadiness(S.sql) and S.session_fields.len == 0) a.readiness_moved = true;
            const controls = comptime session_facts.movesControl(S.sql);
            if (comptime controls and S.session_fields.len == 0 and rows == .unnamed) a.lane.shard.touched.mark(null, .{ .controlled = true });
            if (comptime session_facts.movesHead(S.sql)) if (a.heads_read) |heads| {
                heads.movedRows();
            };
            inline for (S.session_fields) |field| {
                if (S != session_obligation.set_since) a.touch(@field(args, field), moves);
                a.lane.shard.touched.mark(&@field(args, field).ref, .{ .moved = comptime session_facts.movesReadiness(S.sql), .controlled = controls });
            }
            if (comptime hostWide(S)) a.checkHostLane();
            _ = a.queueStatement(S, args, runWrite(S, .host), target);
        }

        pub fn contentSlot(a: *const Self) u8 {
            return a.lane.engine.contentSlot(a.lane.index);
        }

        pub fn contentCopies(a: *const Self) u16 {
            return @intCast(a.lane.host.lanes().len);
        }

        pub fn insertedContent(a: *const Self, digest: *const [32]u8, length: u64, private: bool) ?u64 {
            for (a.inserted[0..a.inserted_count]) |row| {
                if (row.length == length and row.private == private and std.mem.eql(u8, &row.digest, digest)) return row.content_id;
            }
            return null;
        }

        pub fn recordInserted(a: *Self, digest: *const [32]u8, length: u64, private: bool, content_id: u64) void {
            if (a.inserted_count == a.inserted.len) @panic("an Access inserts at most max_inserted content rows");
            a.inserted[a.inserted_count] = .{ .digest = digest.*, .length = length, .private = private, .content_id = content_id };
            a.inserted_count += 1;
        }

        pub fn attemptTimings(a: *const Self, operation: u64) @import("../model_timing.zig").Values {
            comptime std.debug.assert(!reads_only);
            return a.lane.host.modelTimingSource().snapshot(operation, a.lane.host.io);
        }

        pub fn identity(a: *Self, comptime column: store_core.Identity) !u64 {
            comptime std.debug.assert(!reads_only and mode != .single);
            a.ensureOpen();
            if (a.failure) |err| return err;
            const id = try store_core.takeIdentity(a.lane, column);
            if (column == .content_id) {
                a.taken[a.taken_count % max_taken] = id;
                a.taken_rows[a.taken_count % max_taken] = false;
                a.taken_count += 1;
            }
            return id;
        }

        pub fn writeContent(a: *Self, content_id: u64, bytes: []const u8) void {
            comptime std.debug.assert(!reads_only and mode != .single);
            a.ensureOpen();
            if (a.failure != null) return;
            a.lane.engine.queuePayload(content_id, bytes, PayloadHost{ .access = a });
        }

        const PayloadHost = struct {
            access: *Self,

            pub fn statement(host: @This(), comptime S: type, args: S.Args) bool {
                return host.access.queueStatement(S, &args, runWrite(S, .host), .{ .none = {} });
            }

            pub fn row(host: @This(), content_id: u64) ?ContentRow {
                return host.access.takeRow(content_id);
            }

            pub fn payload(host: @This(), content_id: u64, bytes: []const u8) void {
                const a = host.access;
                if (a.reserve()) |slot| {
                    slot.* = .{ .statement = null, .run = runPayload, .target = .{ .payload = .{ .content_id = content_id, .bytes = bytes } } };
                    slot.borrowed = .ofBytes(bytes);
                    a.queued += 1;
                }
            }
        };

        pub fn readRaw(a: *Self, content_id: u64, offset: u64, destination: []u8) Error!void {
            a.sendRaw(content_id, offset, destination.len);
            a.awaitRaw();
            return a.receiveRaw(content_id, offset, destination);
        }

        pub fn awaitRaw(a: *Self) void {
            if (a.raw == .sent) a.lane.engine.awaitRaw() catch |err| a.raw.on(.{ .fail = err });
        }

        pub fn sendRaw(a: *Self, content_id: u64, offset: u64, length: usize) void {
            if (a.queued != 0) @panic("readRaw is a round of its own; run what is queued first");
            if (a.failure != null or length != 0) a.lane.owesAnswer();
            if (a.failure != null or length == 0) return;
            if (@import("builtin").is_test) a.lane.host.testing_content_work.content_rounds +|= 1;
            a.raw.on(.send);
            a.lane.engine.sendRaw(content_id, offset, length) catch |err| a.raw.on(.{ .fail = err });
        }

        pub fn rawAnswered(a: *Self) bool {
            if (a.raw != .sent) return true;
            return a.lane.engine.rawAnswered() catch |err| {
                a.raw.on(.{ .fail = err });
                return true;
            };
        }

        pub fn receiveRaw(a: *Self, content_id: u64, offset: u64, destination: []u8) Error!void {
            const raw = a.raw;
            a.raw.on(.take);
            if (raw != .idle or a.failure != null) a.lane.owesAnswer();
            switch (raw) {
                .idle => if (a.failure) |err| return err,
                .failed => |err| return err,
                .sent => {
                    try a.lane.engine.receiveRaw(content_id, offset, destination);
                    if (@import("builtin").is_test) _ = a.lane.host.testing_content_work.blob.fetchAdd(destination.len, .monotonic);
                },
            }
        }

        pub fn pendContentRow(a: *Self, row: *const ContentRow) bool {
            comptime std.debug.assert(!reads_only and mode != .single);
            if (a.lane.engine != .mysql or row.length == 0) return false;
            for (&a.pending_rows) |*slot| if (slot.* == null) {
                slot.* = row.*;
                return true;
            };
            a.failure = a.failure orelse error.ContentWriteFailed;
            return true;
        }

        fn takeRow(a: *Self, content_id: u64) ?ContentRow {
            for (&a.pending_rows) |*slot| if (slot.*) |row| if (row.content_id == content_id) {
                slot.* = null;
                return row;
            };
            a.failure = a.failure orelse error.ContentWriteFailed;
            return null;
        }

        pub fn recordContentRow(a: *Self, content_id: u64) void {
            comptime std.debug.assert(!reads_only and mode != .single);
            const index = std.mem.findScalar(u64, &a.taken, content_id) orelse @panic("a content row is recorded under an id this Access took");
            a.taken_rows[index] = true;
        }

        pub fn contentSink(a: *Self, content_id: u64, length: u64) Error!ContentSink {
            comptime std.debug.assert(!reads_only and mode != .single);
            if (a.failure) |err| return err;
            if (content_id == 0) return error.ContentNotInserted;
            const index = std.mem.findScalar(u64, &a.taken, content_id) orelse return error.ContentNotInserted;
            if (!a.taken_rows[index]) return error.ContentWriteFailed;
            if (!a.lane.engine.batches()) {
                a.flush();
                if (a.failure) |err| return err;
            }
            return a.lane.engine.openSink(content_id, length, .{ .context = a, .chunk = queueChunk });
        }

        pub fn chunkFits(a: *Self, id: u64, index: u64, n: usize) !bool {
            if (a.failure) |err| return err;
            if (a.queued == a.slotsOf().len) return false;
            if (a.lane.engine.chunkFits(id, index, n, try store_core.transactionSecond(a.lane))) return true;
            if (a.queued == 0) return error.ContentWriteFailed;
            return false;
        }

        fn queueChunk(context: *anyopaque, id: u64, index: u64, n: usize) error{ContentWriteFailed}!*std.Io.Writer {
            const a: *Self = @ptrCast(@alignCast(context));
            a.ensureOpen();
            if (a.failure != null) return error.ContentWriteFailed;
            const e = &a.lane.engine;
            const now = store_core.transactionSecond(a.lane) catch |err| {
                a.failure = err;
                return error.ContentWriteFailed;
            };
            if (!e.chunkFits(id, index, n, now)) {
                a.flush();
                if (a.failure == null and !e.chunkFits(id, index, n, now)) return error.ContentWriteFailed;
            }
            const slot = a.reserve() orelse return error.ContentWriteFailed;
            const head = if (index == 0) a.takeRow(id) orelse return error.ContentWriteFailed else null;
            const begun = if (head) |row| e.beginHead(&row, now) else e.beginChunk(id, index, now);
            const w = begun catch |err| {
                a.failure = err;
                return error.ContentWriteFailed;
            };
            slot.* = .{ .statement = null, .run = runChunk, .target = .{ .none = {} } };
            slot.borrowed = .of(struct {}, &.{});
            a.queued += 1;
            return w;
        }

        pub fn commit(a: *Self) Error!void {
            return a.commitFollowed(@as(?*Unfollowed, null));
        }

        pub fn commitFollowed(a: *Self, follow: anytype) Error!void {
            var writes: WritePass(Error) = .{};
            var survey: store_core.SurveyPass = undefined;
            a.sendCommit(&writes, &survey, follow);
            a.awaitAnswer();
            while (a.resumeWrites(&writes, &survey, follow, .commit)) a.awaitAnswer();
            return a.receiveCommit(&writes, &survey, follow);
        }

        pub fn sendCommit(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype) void {
            comptime std.debug.assert(transacts or mode == .single);
            if (comptime @import("builtin").is_test) a.lane.host.testing_content_work.rounds +|= 1;
            if (comptime mode == .single) if (a.failure == null and a.queued != 1)
                @panic("a single Access commits exactly one write");
            if (!a.transactional()) return a.sendShaped(writes, survey, .plain, follow);
            a.ensureOpen();
            if (!a.lane.engine.batches()) a.flush();
            a.sendWrites(writes, survey, follow, .commit);
        }

        const Ending = enum { last, commit };

        fn sendWrites(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype, comptime ending: Ending) void {
            a.publishWrites() catch |err| return a.sendShaped(writes, survey, .{ .refused = err }, follow);
            a.sendNext(writes, survey, follow, ending);
        }

        pub fn resumeWrites(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype, comptime ending: Ending) bool {
            if (ending == .commit and writes.shape == .writes and a.lane.engine == .mysql and a.lane.shard.batch == .none) {
                _ = a.receiveWrites(writes, survey, follow) catch |err| {
                    a.failure = err;
                };
                a.sendShaped(writes, survey, .standalone, follow);
                return a.sent;
            }
            if (comptime mode == .single) return false;
            if (writes.shape != .reconcile) return false;
            a.receivePass(null);
            a.sendNext(writes, survey, follow, ending);
            return true;
        }

        fn sendNext(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype, comptime ending: Ending) void {
            if (publishes and a.mail != null and a.failure == null) {
                const more = a.mail.?.advance(a) catch |err| return a.sendShaped(writes, survey, .{ .refused = err }, follow);
                if (more) return a.sendPass();
                a.markIdentities();
            }
            const commits = ending == .commit and a.bindCommit();
            if (a.failure) |err| return a.sendShaped(writes, survey, .{ .refused = err }, follow);
            const shape = a.writesShape(commits);
            if (ending == .last) {
                writes.follows = !store_core.commitsWithWrites(a.lane, .asked);
                if (!writes.follows) return a.sendShaped(writes, survey, shape, null);
            }
            a.sendShaped(writes, survey, shape, follow);
        }

        pub fn receiveCommit(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype) Error!void {
            errdefer if (a.peer_mail) a.lane.forgetEmptyMail();
            switch (writes.shape) {
                .plain => {
                    a.receivePass(null);
                    if (a.failure) |err| return err;
                    a.phase = .ended;
                    return;
                },
                .reconcile => unreachable,
                .refused => |err| return err,
                .standalone => {
                    a.receivePass(null);
                    if (a.failure) |err| return err;
                    var executor: store_core.BatchExecutor = .{ .lane = a.lane };
                    executor.resetIdentities();
                },
                .writes => |sent| {
                    if (a.receiveWrites(writes, survey, follow)) |_| {
                        store_core.commit(a.lane) catch |err| {
                            a.failure = err;
                            return err;
                        };
                    } else |err| {
                        if (!sent.commits or err != error.CommitOutcomeUnknown or !a.lane.needsRecovery()) return err;
                        a.failure = null;
                        a.lane.shard.batch = .saved;
                        a.lane.engine.mysql.noteUnansweredChange();
                    }
                },
            }
            a.phase = .ended;
            if (a.peer_mail) store_core.announce(a.lane, .peer);
        }

        pub fn startAbandon(a: *Self, faults: store_core.Faults) Abandon {
            comptime std.debug.assert(transacts or mode == .single);
            var cleanup: Abandon = .{ .executor = .{ .lane = a.lane } };
            if (a.phase == .ended) return cleanup;
            const opened = a.phase == .opened;
            cleanup.discarded = a.resetQueued();
            a.claimed = 0;
            a.phase = .ended;
            if (a.transactional() and opened) cleanup.rollback = cleanup.executor.startRollback(faults);
            return cleanup;
        }

        pub fn abandon(a: *Self, faults: store_core.Faults) Error!void {
            var cleanup = a.startAbandon(faults);
            while (try cleanup.advance()) cleanup.awaitAnswer();
        }

        pub fn end(a: *Self, faults: store_core.Faults, result: anytype) @TypeOf(result) {
            comptime std.debug.assert(transacts or mode == .single);
            _ = result catch |err| {
                a.abandon(faults) catch |failed| {
                    a.lane.rollbackHides(err);
                    return failed;
                };
                return err;
            };
            return result;
        }

        pub fn deinit(a: *Self) void {
            defer if (publishes) if (a.mail) |mail| std.heap.page_allocator.destroy(mail);
            defer if (expandable) if (a.expanded) |slots| std.heap.page_allocator.free(slots);
            a.resetQueued() catch |err| {
                a.failure = err;
            };
            if (@import("builtin").is_test and (a.sent or a.raw == .sent)) @panic("a read was sent and its answer never received");
            if (a.transactional() and a.phase == .opened) @panic("a write Access neither committed nor abandoned its transaction");
        }

        fn publishWrites(a: *Self) Error!void {
            for (a.pending_rows) |row| if (row != null) {
                a.failure = a.failure orelse error.ContentWriteFailed;
            };
            if (a.failure) |err| return err;
            for (a.claims[0..a.claimed]) |*claim| if (try claim.sessionWrite()) |state| {
                _ = a.queueStatement(record_state, &state, runWrite(record_state, .host), .{ .none = {} });
            };
            rsql.HeadsRead.tell(a.heads_read, &a.lane.shard.touched);
            for (a.claims[0..a.claimed]) |*claim| {
                a.openedCall(claim.opened_call);
                a.lane.shard.touched.mark(&claim.head.ref, .{ .actions = claim.claim.waitingActions(), .moved = claim.claim.write() != .keep, .messaged = claim.messaged });
                if (a.heads_read) |heads| switch (claim.claim.write()) {
                    .set => |state| heads.wrote(&claim.head.ref, state, claim.bound.handed(state.unattempted, if (state.turn) |turn| turn.facts else null)),
                    .keep, .unknown => {},
                };
            }
            if (comptime @import("builtin").is_test) try session_facts.HeadOracle.check(a, a.lane.engine.batches());
            a.lane.shard.touched.mark(null, .{ .moved = a.readiness_moved });
            a.readiness_moved = false;
            if (mode == .single) return;
            try a.collectObligations();
            if (publishes) {
                const closing = for (a.claims[0..a.claimed]) |*claim| {
                    if (claim.closing_turn != null) break true;
                } else false;
                if (closing or (a.obligation_count != 0 and a.obligation_moved)) {
                    if (a.mail == null) a.mail = try std.heap.page_allocator.create(MailPass);
                    a.mail.?.* = .{};
                    return;
                }
            }
            a.markIdentities();
        }

        fn markIdentities(a: *Self) void {
            if (identityMarks(a.lane.shard.transaction.taken.count() != 0, a.lane.host.identities().next, a.lane.engine.batches())) |marks| a.write(store_core.IdentityMarks, marks);
        }

        fn writesShape(a: *const Self, commits: bool) WritePass(Error).Shape {
            const carries = transacts and write_batch.carriesSurvey(commits, a.lane.engine.batches(), a.queued);
            return .{ .writes = .{ .commits = commits, .carries = carries } };
        }

        fn sendShaped(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, shape: WritePass(Error).Shape, follow: anytype) void {
            writes.shape = shape;
            switch (shape) {
                .plain => a.sendPass(),
                .reconcile => unreachable,
                .standalone => if (a.failure == null) {
                    a.lane.engine.mysql.queueCommit() catch |err| {
                        a.failure = err;
                        return;
                    };
                    a.sendMessage();
                },
                .refused => {},
                .writes => |sent| {
                    if (sent.carries) survey.prepare(a.lane, a.heads_read, follow);
                    a.sendPass();
                },
            }
        }

        fn receiveWrites(a: *Self, writes: *const WritePass(Error), survey: *store_core.SurveyPass, follow: anytype) Error!bool {
            const sent = writes.shape.writes;
            if (sent.carries) {
                defer survey.deinit();
                a.receivePass(survey.tail());
                survey.complete(a.failure != null, follow);
            } else a.receivePass(null);
            a.claimed = 0;
            if (publishes) if (a.mail) |mail| {
                std.heap.page_allocator.destroy(mail);
                a.mail = null;
            };
            if (sent.commits) {
                if (a.failure) |err| if (err == error.CommitOutcomeUnknown) a.lane.forgetEmptyMail();
                a.failure = pass_plan.afterSettle(Error, a.failure, a.lane.engine.settleCommit());
            }
            if (a.failure) |err| return err;
            return sent.carries;
        }

        fn transactional(a: *const Self) bool {
            return transacts or (mode == .single and a.lane.engine.batches());
        }

        pub fn asTail(a: *Self) Tail {
            comptime std.debug.assert(mode == .survey);
            return .{ .context = a, .step = stepTail };
        }

        fn stepTail(context: *anyopaque) bool {
            const a: *Self = @ptrCast(@alignCast(context));
            for (a.slotsOf()[0..a.queued]) |*entry| {
                if (a.failure != null) break;
                entry.run(a, entry) catch |err| {
                    a.failure = err;
                };
                a.lane.engine.endStatement(entry.statement);
            }
            return a.failure == null;
        }

        fn bindCommit(a: *Self) bool {
            if (a.failure != null or !store_core.commitsWithWrites(a.lane, .committing)) return false;
            if (a.lane.engine.commitKeptOut() or !a.lane.engine.commitFits()) a.flush();
            const slot = a.reserve() orelse return false;
            if (!a.lane.engine.appendCommit()) return false;
            slot.* = .{ .statement = null, .run = runCommit, .target = .{ .none = {} } };
            slot.borrowed = .of(struct {}, &.{});
            a.queued += 1;
            return true;
        }

        fn ensureOpen(a: *Self) void {
            std.debug.assert(a.phase != .ended);
            a.lane.owesAnswer();
            if (a.phase == .opened or a.failure != null) return;
            a.phase = .opened;
            if (a.transactional()) store_core.begin(a.lane) catch |err| {
                a.failure = err;
            };
        }

        fn touch(a: *Self, session: ?rsql.SessionHead, moved: bool) void {
            if (session) |head| a.lane.shard.touched.touch(&head.ref, head.workspace_key.get());
            if (reads_only or mode == .single) return;
            defer a.obligation_moved = a.obligation_moved or moved;
            const head = session orelse return;
            for (a.obligation_heads[0..a.obligation_count]) |known| if (std.mem.eql(u8, &known, &head.ref)) return;
            if (a.obligation_count == a.obligation_heads.len and !a.obligation_moved) a.obligation_count = 0;
            if (a.obligation_count == a.obligation_heads.len) {
                a.failure = a.failure orelse error.StatementFailed;
                return;
            }
            a.obligation_heads[a.obligation_count] = head.ref;
            a.obligation_count += 1;
        }

        pub fn peerChanged(a: *Self) void {
            a.peer_mail = true;
        }

        pub fn obligationsChanged(a: *Self, head: rsql.SessionHead) void {
            comptime std.debug.assert(transacts);
            a.touch(head, true);
        }

        pub fn stepQueued(a: *Self) Error!void {
            comptime std.debug.assert(!reads_only and mode != .single);
            a.flush();
            if (a.failure) |err| return err;
        }

        pub fn sendLastWrites(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype) void {
            comptime std.debug.assert(transacts);
            if (!a.lane.engine.batches()) return a.sendShaped(writes, survey, .plain, follow);
            a.ensureOpen();
            a.sendWrites(writes, survey, follow, .last);
        }

        pub fn receiveLastWrites(a: *Self, writes: *WritePass(Error), survey: *store_core.SurveyPass, follow: anytype) Error!bool {
            switch (writes.shape) {
                .plain => {
                    a.receivePass(null);
                    if (a.failure) |err| return err;
                    return false;
                },
                .reconcile, .standalone => unreachable,
                .refused => |err| return err,
                .writes => {
                    if (!writes.follows) {
                        _ = try a.receiveWrites(writes, survey, null);
                        return false;
                    }
                    return a.receiveWrites(writes, survey, follow);
                },
            }
        }

        noinline fn collectObligations(a: *Self) Error!void {
            if (a.failure) |err| return err;
            if (a.obligation_count == 0) return;
            const heads = a.obligation_heads[0..a.obligation_count];
            a.obligation_count = 0;
            if (!a.obligation_moved) return;
            for (heads) |ref| {
                if (a.ownedObligation(ref)) |claim| {
                    const owed = claim.owed().?;
                    if (owed.changed) a.write(session_obligation.set_since, .{ .session = claim.head, .since = owed.after.since });
                    claim.owed_written = owed.after;
                    claim.closing_turn = null;
                } else {
                    a.obligation_heads[a.obligation_count] = ref;
                    a.obligation_count += 1;
                }
            }
            a.obligation_moved = a.obligation_count != 0;
        }

        fn ownedObligation(a: *Self, ref: change_ring.Id) ?*Positions {
            for (a.claims[0..a.claimed]) |*claim| {
                if (!std.mem.eql(u8, &claim.head.ref, &ref)) continue;
                if (claim.closing_turn == null) return null;
                return if (claim.owed() != null) claim else null;
            }
            return null;
        }

        fn queueStatement(a: *Self, comptime S: type, args: anytype, runner: Runner, target: @FieldType(Queued, "target")) bool {
            if (@import("builtin").is_test) _ = @import("work_meter.zig").Inventory(S.text);
            if (comptime path == .loop and !@import("builtin").is_test) if (comptime rsql.loopError(S)) |message| @compileError(message);
            if (comptime S.kind == .write) a.checkOwners(S, args);
            a.ensureOpen();
            if (a.failure != null) return false;
            const one = @TypeOf(args.*) != S.Args;
            const statement = a.lane.engine.statementFor(S, one) catch |err| {
                a.failure = err;
                return false;
            };
            if (statement != null) for (a.slotsOf()[0..a.queued]) |entry| if (pass_plan.flushBefore(0, max_queued, entry.statement == statement, true)) {
                a.flush();
                break;
            };
            const now = if (S.uses_now) store_core.transactionSecond(a.lane) catch |err| {
                a.failure = err;
                return false;
            } else 0;
            if (comptime @import("builtin").is_test and path == .loop) @import("loop_plans.zig").check(S, switch (a.lane.engine) {
                .sqlite => .sqlite,
                .mysql => |*mysql| mysql.loopPlanner(now),
            }, args);
            const fits = if (one) true else a.lane.engine.fits(S, args, now, !a.resumable) catch |err| {
                a.failure = err;
                return false;
            };
            if (pass_plan.flushBefore(0, max_queued, false, fits)) a.flush();
            const slot = a.reserve() orelse return false;
            slot.* = .{ .statement = statement, .run = runner, .target = target };
            a.lane.engine.bind(statement, S, args, now) catch |err| {
                a.lane.engine.discard(statement);
                a.failure = err;
                return false;
            };
            slot.borrowed = .of(@TypeOf(args.*), args);
            if (comptime S.kind == .write) a.lane.engine.boundWrite(S, if (comptime S.expect == .counted) target.counted else 1);
            if (comptime S.kind == .write and !reads_only) if (comptime S.guarded) {
                if (a.guardRows(S, target)) slot.run = runWrite(S, .guarded) else a.lane.engine.keepCommitOut();
            };
            a.queued += 1;
            return true;
        }

        fn guardRows(a: *Self, comptime S: type, target: @FieldType(Queued, "target")) bool {
            if (a.rides == .unasked) a.rides = if (store_core.commitsWithWrites(a.lane, .asked)) .yes else .no;
            if (a.rides == .no) return false;
            return switch (S.expect) {
                .exact => |guard| a.lane.engine.guardRows("=", guard.rows),
                .at_most => |rows| a.lane.engine.guardRows("<=", rows),
                .counted => a.lane.engine.guardRows("=", target.counted),
            };
        }

        fn reserve(a: *Self) ?*Queued {
            if (a.failure != null) return null;
            if (path == .activity and a.resumable and a.expanded == null and a.queued == max_queued) a.expand(@import("domain/reads.zig").ActivityQuery.max_statements);
            const slots = a.slotsOf();
            if (pass_plan.flushBefore(a.queued, @intCast(slots.len), false, true)) a.flush();
            if (a.failure != null) return null;
            return &slots[a.queued];
        }

        fn poison(destination: anytype) void {
            if (poisons) @memset(std.mem.asBytes(destination), poison_byte);
        }

        fn resetQueued(a: *Self) Failure!void {
            for (a.slotsOf()[0..a.queued]) |entry| a.lane.engine.discard(entry.statement);
            a.queued = 0;
            try a.lane.engine.discardBatch();
        }

        const Runner = *const fn (*Self, *const Queued) Error!void;

        fn named(comptime S: type, comptime step: fn (*Self, *const Queued) Error!void) Runner {
            return &struct {
                fn run(a: *Self, entry: *const Queued) Error!void {
                    const before = if (@import("builtin").is_test) try a.lane.engine.startMeter(entry.statement) else 0;
                    step(a, entry) catch |err| {
                        a.failed_sql = S.sql.ptr;
                        return err;
                    };
                    if (@import("builtin").is_test) try a.lane.engine.endMeter(S.text, entry.statement, before);
                }
            }.run;
        }

        fn runRead(comptime S: type) Runner {
            if (comptime rsql.spills(S.Row)) @compileError("rsql: a Row with Spill bytes reads through readEach, whose visitor names the room");
            return named(S, struct {
                fn run(a: *Self, entry: *const Queued) Error!void {
                    const e = &a.lane.engine;
                    const statement = entry.statement;
                    const destination: *S.Result = @ptrCast(@alignCast(entry.target.destination));
                    switch (S.cardinality) {
                        .one => {
                            if (!try e.nextRow(statement)) return error.CorruptStore;
                            try e.decodeRow(S.Row, statement, destination, a.heads_read);
                            if (!S.single_row and try e.nextRow(statement)) return error.CorruptStore;
                        },
                        .optional => {
                            if (!try e.nextRow(statement)) {
                                destination.* = null;
                                return;
                            }
                            var row: S.Row = undefined;
                            try e.decodeRow(S.Row, statement, &row, a.heads_read);
                            destination.* = row;
                            if (!S.single_row and try e.nextRow(statement)) return error.CorruptStore;
                        },
                        .at_most => |max| {
                            destination.len = 0;
                            while (try e.nextRow(statement)) {
                                if (destination.len == max) return error.CorruptStore;
                                try e.decodeRow(S.Row, statement, &destination.items[destination.len], a.heads_read);
                                destination.len += 1;
                                if (S.single_row) break;
                            }
                        },
                        .each => @compileError("readEach runs an .each read"),
                    }
                }
            }.run);
        }

        fn runInto(comptime S: type) Runner {
            if (comptime rsql.spills(S.Row)) @compileError("rsql: a Row with Spill bytes reads through readEach, whose visitor names the room");
            return named(S, struct {
                fn run(a: *Self, entry: *const Queued) Error!void {
                    const e = &a.lane.engine;
                    const statement = entry.statement;
                    const into = entry.target.into;
                    if (!try e.nextRow(statement)) {
                        into.found.* = .missing;
                        return;
                    }
                    into.found.* = .found;
                    try e.decodeRow(S.Row, statement, @ptrCast(@alignCast(into.row)), a.heads_read);
                    if (!S.single_row and try e.nextRow(statement)) return error.CorruptStore;
                }
            }.run);
        }

        fn runEach(comptime S: type, comptime Visitor: type) Runner {
            return named(S, struct {
                fn run(a: *Self, entry: *const Queued) Error!void {
                    const e = &a.lane.engine;
                    const statement = entry.statement;
                    const each = entry.target.each;
                    const visitor: *Visitor = @ptrCast(@alignCast(each.visitor));
                    const owned = comptime @hasField(Visitor, "decoded");
                    var local: if (owned) void else S.Row = undefined;
                    const row: *S.Row = if (owned) (if (@FieldType(Visitor, "decoded") == *S.Row) visitor.decoded else &visitor.decoded) else &local;
                    const spills = comptime rsql.spills(S.Row);
                    var stepped: u64 = 0;
                    while (stepped < each.limit and try e.nextRow(statement)) : (stepped += 1) {
                        if (spills) rsql.startSpills(S.Row, row, visitor.spillRoom());
                        e.decodeRow(S.Row, statement, row, a.heads_read) catch |err| {
                            if (comptime @hasDecl(Visitor, "unreadable")) {
                                if (err == error.CorruptStore) {
                                    if (visitor.unreadable()) continue;
                                    break;
                                }
                            }
                            return err;
                        };
                        if (!visitor.visit(row)) break;
                    }
                }
            }.run);
        }

        fn runWrite(comptime S: type, comptime checked: enum { host, guarded }) Runner {
            return named(S, struct {
                fn run(a: *Self, entry: *const Queued) Error!void {
                    const changed = try a.lane.engine.stepWrite(entry.statement);
                    const held = checked == .host or try a.lane.engine.stepRowGuard();
                    if (comptime @hasDecl(S, "target") and (std.mem.eql(u8, S.target, "session_mail") or std.mem.eql(u8, S.target, "pending_child_result"))) {
                        if (changed != 0) {
                            a.lane.shard.forgetEmptyMail();
                            a.peerChanged();
                        }
                    }
                    const expected: pass_plan.Expect = switch (S.expect) {
                        .exact => |guard| .{ .exact = guard.rows },
                        .at_most => |rows| .{ .at_most = rows },
                        .counted => .counted,
                    };
                    const stated = if (S.expect == .counted) entry.target.counted else 0;
                    switch (pass_plan.writeOutcome(expected, changed, stated, a.lane.engine.commitSent())) {
                        .ok => if (!held) return error.CorruptStore,
                        .fence => return a.lane.engine.fenceAfterCommit(),
                        .corrupt => return error.CorruptStore,
                        .refuse => switch (S.expect) {
                            .exact => |guard| return comptime @as(Error, @errorCast(guard.otherwise)),
                            .counted => |guard| return comptime @as(Error, @errorCast(guard.otherwise)),
                            .at_most => unreachable,
                        },
                    }
                }
            }.run);
        }

        fn runCommit(a: *Self, _: *const Queued) Error!void {
            try a.lane.engine.stepCommit();
        }

        fn runChunk(a: *Self, _: *const Queued) Error!void {
            if (try a.lane.engine.stepWrite(null) != 1) return error.CorruptStore;
        }

        fn runPayload(a: *Self, entry: *const Queued) Error!void {
            const payload = entry.target.payload;
            if (payload.bytes.len == 0) return;
            try a.lane.engine.stepPayload(payload.content_id, payload.bytes);
        }
    };
}

pub fn eachVisitorError(comptime Row: type, comptime Visitor: type) ?[]const u8 {
    if (!@hasField(Visitor, "decoded")) {
        if (rsql.fillsInPlace(Row)) return "rsql: an .each Row that points into its caller's memory decodes into its visitor's own decoded field";
        return if (@sizeOf(Row) > 1024) "rsql: an .each Row over 1 KiB decodes into its visitor's own decoded field" else null;
    }
    if (@FieldType(Visitor, "decoded") != Row and @FieldType(Visitor, "decoded") != *Row) return "rsql: a visitor's decoded field is the Row or *Row its .each read decodes, " ++ @typeName(Row);
    return null;
}

pub fn runAs(a: anytype, comptime failed: anytype) (RunError(@TypeOf(a.*)) || @TypeOf(failed))!void {
    return runNamed(a, .{}, failed);
}

pub fn runNamed(a: anytype, comptime named: anytype, comptime otherwise: anytype) (RunError(@TypeOf(a.*)) || NamedErrors(named) || @TypeOf(otherwise))!void {
    a.run() catch |err| {
        if (!statementRefused(err)) return err;
        const name = failedName(a, named) orelse otherwise;
        return if (name == error.CorruptStore or name == error.StatementFailed) err else name;
    };
}

pub fn failedName(a: anytype, comptime named: anytype) ?(NamedErrors(named) || error{StatementFailed}) {
    inline for (named) |pair| if (a.failedOn(pair[0])) return if (pair[1] == error.CorruptStore) error.StatementFailed else pair[1];
    return null;
}

fn RunError(comptime A: type) type {
    return @import("../error_set.zig").Of(A.run);
}

fn NamedErrors(comptime named: anytype) type {
    comptime var set: type = error{};
    inline for (named) |pair| set = set || @TypeOf(pair[1]);
    return set;
}

test "a Bash action started at binding leaves the same head as a later attempt" {
    var recorded = Positions.of(.{ .ref = "abc123".*, .workspace_key = .of(1), .next_position = .of(3) }, .{ .state = .idle });
    recorded.event(.{ .turn_opened = .{ .turn = 5, .operation = 7, .first_admission = 2, .input_cutoff = 2, .retry_start = false } });
    recorded.event(.{ .operation_opened = .{ .turn = 5, .operation = 7, .response = true } });
    for (0..2) |earlier| {
        recorded.event(.{ .call_proposed = .{ .operation = 7 } });
        recorded.event(.{ .call_recorded = .{ .operation = 7, .rejected = false } });
        var direct = recorded;
        direct.actionBound(7, 11 + earlier, .bash, true, true);
        recorded.actionBound(7, 11 + earlier, .bash, true, false);
        const saved = (try HeadChange.of(&recorded)).?;
        var deferred = Positions.of(saved.head, .{ .state = saved.state });
        deferred.event(.action_attempted);
        const expected = (try HeadChange.of(&deferred)).?;
        try std.testing.expectEqual(earlier + 1, expected.state.open_actions);
        try std.testing.expectEqual(earlier, expected.state.unattempted);
        try std.testing.expectEqualDeep(expected, (try HeadChange.of(&direct)).?);
        try std.testing.expectEqual(earlier, direct.bound.count);
    }
}

test "SH-205 set head obligations follow the stored and projected admission times" {
    const head: rsql.SessionHead = .{ .ref = "abc123".*, .workspace_key = .of(1), .next_position = .of(3) };
    var queued = Positions.of(head, .{ .state = .idle });
    queued.event(.{ .input_admitted = .{ .admission = 2, .at = 13 } });
    const first = (try HeadChange.of(&queued)).?;
    try std.testing.expectEqualDeep(HeadChange.ObligationStatement.Args.Row{ .session = head.ref, .since = 13 }, first.obligation().changed);
    const opened: session_state.Event = .{ .turn_opened = .{ .turn = 5, .operation = 7, .first_admission = 2, .input_cutoff = 2, .retry_start = false } };
    var one = Positions.of(head, .{ .state = first.state });
    one.event(opened);
    one.event(.{ .inputs_taken = .{ .through = 2, .next = null } });
    try std.testing.expect((try HeadChange.of(&one)).?.obligation() == .unchanged);
    queued.event(.{ .input_admitted = .{ .admission = 3, .at = 11 } });
    const both = (try HeadChange.of(&queued)).?;
    var partial = Positions.of(head, .{ .state = both.state });
    partial.event(opened);
    var all = partial;
    partial.event(.{ .inputs_taken = .{ .through = 2, .next = 3 } });
    try std.testing.expect((try HeadChange.of(&partial)).?.obligation() == .unknown);
    all.event(.{ .inputs_taken = .{ .through = 3, .next = null } });
    try std.testing.expectEqual(@as(?u64, 13), (try HeadChange.of(&all)).?.obligation().changed.since);
    var tree = Positions.of(head, .{ .state = .in_tree });
    tree.event(.{ .input_admitted = .{ .admission = 2, .at = 13 } });
    try std.testing.expect((try HeadChange.of(&tree)).?.obligation() == .unknown);
    var cleared = Positions.of(head, .{ .state = first.state });
    cleared.event(.{ .inputs_taken = .{ .through = 2, .next = null } });
    try std.testing.expectEqual(@as(?u64, null), (try HeadChange.of(&cleared)).?.obligation().changed.since);
}

test "SH-205 the set head write and record_state save the same Session claim" {
    const testing = @import("testing.zig");
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var scalar: Store = undefined;
            try testing.testingStore(case, &scalar, &tmp, std.testing.io);
            defer scalar.close() catch unreachable;
            const session = try testing.configureTestSession(&scalar, "heads");
            var copy = std.testing.tmpDir(.{});
            defer copy.cleanup();
            var grouped: Store = undefined;
            try testing.StoreFork.openCurrent(case, &scalar, &tmp, &grouped, &copy);
            defer grouped.close() catch unreachable;

            var clock = std.testing.io.vtable.*;
            clock.now = struct {
                fn now(userdata: ?*anyopaque, source: std.Io.Clock) std.Io.Timestamp {
                    if (source == .real) return .{ .nanoseconds = 2_000_000_000 * std.time.ns_per_s };
                    return std.testing.io.vtable.now(userdata, source);
                }
            }.now;
            scalar.io.vtable = &clock;
            defer scalar.io = std.testing.io;
            grouped.io.vtable = &clock;
            defer grouped.io = std.testing.io;

            var claim = Positions.of(try loadClaimForTesting(&scalar, session.slice()), .{ .state = .idle });
            claim.event(.{ .turn_opened = .{ .turn = 5, .operation = 7, .first_admission = 2, .input_cutoff = 2, .retry_start = false } });
            claim.event(.{ .operation_opened = .{ .turn = 5, .operation = 7, .response = true } });
            claim.event(.{ .input_admitted = .{ .admission = 11, .at = 13 } });
            try compare(HeadChange.Statement, &scalar, &grouped, &claim);
            for (0..2) |_| {
                claim.event(.{ .call_proposed = .{ .operation = 7 } });
                claim.event(.{ .call_bound = .{ .operation = 7 } });
            }
            try compare(HeadChange.Statement, &scalar, &grouped, &claim);
            claim.event(.{ .call_backgrounded = .{ .operation = 7 } });
            claim.event(.action_attempted);
            try compare(HeadChange.Statement, &scalar, &grouped, &claim);
            _ = try claim.take(3);
            claim.history = .{ .entry = 17, .entry_parts = 1, .item = 19, .result = 23, .result_parts = 2 };
            try compare(HeadChange.Statement, &scalar, &grouped, &claim);
            _ = try claim.take(1);
            claim.history = .{ .result = 29, .result_parts = 1 };
            try compare(HeadChange.Statement, &scalar, &grouped, &claim);

            claim.writeOffer(0, 0, 31, 37);
            try compare(HeadChange.AdmissionStatement, &scalar, &grouped, &claim);
            claim.effort = .{ .set = .{ .binding = 41, .revision = 43, .first = .low, .last = .high, .override = .medium } };
            try compare(HeadChange.AdmissionStatement, &scalar, &grouped, &claim);
            claim.writeOffer(31, 37, 31, 37);
            try std.testing.expect(try HeadChange.of(&claim) == null);
            claim.event(.{ .turn_continued = .{ .input_cutoff = 11, .operation = 47 } });
            claim.event(.{ .inputs_taken = .{ .through = 11, .next = null } });
            claim.addedInput(.{ .bytes = 53, .parts = 2, .skill_bytes = 59 });
            _ = try claim.take(4);
            claim.opened_call = 47;
            claim.event(.{ .operation_opened = .{ .turn = 5, .operation = 47, .response = false } });
            try std.testing.expectEqual(47, (try HeadChange.of(&claim)).?.opened_call);
            try compare(HeadChange.AdmissionStatement, &scalar, &grouped, &claim);
            claim.writeOffer(31, 37, 31, 61);
            claim.effort = .{ .set = .{ .binding = 41, .revision = 43, .first = .low, .last = null, .override = null } };
            try compare(HeadChange.AdmissionStatement, &scalar, &grouped, &claim);
            claim.effort = .forget;
            try compare(HeadChange.AdmissionStatement, &scalar, &grouped, &claim);
        }

        fn loadClaimForTesting(self: *Store, session: []const u8) !rsql.SessionHead {
            const lane = self.testingLane();
            const entry = try store_core.enterFixture(lane, .none);
            defer entry.release();
            var read: Access(.read, error{}) = .open(&entry);
            defer read.deinit();
            const head = @import("tests.zig").TestingRound.head;
            var loaded: head.Result = undefined;
            read.read(head, .{ .session_ref = session }, &loaded);
            try entry.finish(store_core.Ordinary.none, read.run());
            return loaded.head;
        }

        fn writeClaimForTesting(comptime S: type, self: *Store, claim: *Positions, change: ?HeadChange) !void {
            const scalar = if (change == null) try claim.sessionWrite() else null;
            const lane = self.testingLane();
            const entry = try store_core.enterFixture(lane, .none);
            defer entry.release();
            var writer: AccessOn(.loop, .single, error{SetCountMiss}) = undefined;
            writer.initOwners(&entry, .init(.{ .session = claim.head.ref }));
            defer writer.deinit();
            var list: S.Args.Buffer = .{};
            if (change) |row| {
                var heads: rsql.HeadsRead = .{};
                row.append(&list, &heads);
                lane.shard.touched.touch(&claim.head.ref, claim.head.workspace_key.get());
                writer.writeHeads(&list);
            } else {
                writer.write(record_state, scalar.?);
            }
            return entry.finish(store_core.Ordinary.none, writer.end(.{}, writer.commit()));
        }

        fn compare(comptime S: type, scalar: *Store, grouped: *Store, claim: *Positions) !void {
            const change = (try HeadChange.of(claim)).?;
            try writeClaimForTesting(S, scalar, claim, null);
            try writeClaimForTesting(S, grouped, claim, change);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const expected = try testing.tableRows(scalar, arena.allocator(), "session_state");
            const actual = try testing.tableRows(grouped, arena.allocator(), "session_state");
            try std.testing.expectEqualDeep(expected, actual);
            var head = claim.head;
            head.next_position = .of(change.following);
            claim.* = Positions.of(head, .{ .state = change.state });
        }
    }.run);
}

test {
    _ = write_owners;
}

test "a write names its Session outside the write owners unless the decision owns it, its cohort holds it or a crossing grants it" {
    var a: AccessOn(.loop, .write, error{}) = .{ .lane = undefined };
    const one = rsql.Positive.of(1);
    const Pair = struct { session: rsql.SessionHead, sender: rsql.SessionHead, ordinal: u64 };
    const pair: Pair = .{
        .session = .{ .ref = "aaaaaa".*, .workspace_key = one, .next_position = one },
        .sender = .{ .ref = "pppppp".*, .workspace_key = one, .next_position = one },
        .ordinal = 7,
    };
    const Row = struct { session: change_ring.Id, ordinal: u64 };
    try std.testing.expectEqualSlices(u8, "aaaaaa", &a.outsider(&pair).?);
    a.owners = .init(.{ .session = pair.session.ref });
    try std.testing.expectEqualSlices(u8, "pppppp", &a.outsider(&pair).?);
    try std.testing.expectEqualSlices(u8, "bbbbbb", &a.outsider(&Row{ .session = "bbbbbb".*, .ordinal = 1 }).?);
    var rows: rsql.RowList(Row).Buffer = .{};
    rows.add(.{ .session = "aaaaaa".*, .ordinal = 1 });
    rows.add(.{ .session = "cccccc".*, .ordinal = 2 });
    try std.testing.expectEqualSlices(u8, "cccccc", &a.outsider(&rows.args()).?);
}
