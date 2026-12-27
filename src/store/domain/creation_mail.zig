const std = @import("std");
const command_reply = @import("../../command_reply.zig");
const content_string = @import("../../content_string.zig");
const rsql = @import("../rsql.zig");
const protocol = @import("../session_mail.zig");
const actions = @import("action.zig");
const birth_claim = @import("birth_claim.zig");
const commands = @import("command.zig");
const configuration = @import("configuration.zig");
const content = @import("content.zig");
const parts = @import("content_parts.zig");
const codec = @import("frozen_creation.zig");
const mail = @import("mail.zig");
const Children = @import("session_child.zig").Children;
const turn = @import("turn.zig");

const check_handles = rsql.Read(.{
    .sql = "SELECT count(*) AS matches FROM @rows(?1) r " ++ content.Field.join("c", "r.id") ++
        "WHERE c.form=0 AND (r.setting=1 OR c.private=0) AND (r.sized=0 OR c.byte_length=r.size)",
    .Args = rsql.RowListOf(struct { id: u64, setting: u64, sized: u64, size: u64 }, 32),
    .Row = struct { matches: u64 },
    .cardinality = .one,
});

const Handles = struct {
    keys: check_handles.Args.Buffer = .{},
    found: check_handles.Row = undefined,
    cursor: usize = 0,

    fn add(self: *Handles, id: u64, setting: bool, size: ?u64) void {
        self.keys.add(.{ .id = id, .setting = @intFromBool(setting), .sized = @intFromBool(size != null), .size = size orelse 0 });
    }

    fn next(self: *Handles, r: anytype, req: *const codec.FrozenCreation) !bool {
        if (self.keys.count == 0) {
            const s = &req.settings;
            for ([_]?u64{ s.instructions_id, s.output_schema_id, s.compaction_instructions_id, s.metadata_id }) |maybe| {
                const id = maybe orelse continue;
                if (id == 0) return error.CorruptStore;
                self.add(id, true, null);
            }
            if (req.catalog) |entry| {
                self.add(entry.catalog_content_id, false, null);
                self.add(entry.content_id, false, entry.text.bytes);
            }
        } else {
            if (self.found.matches != self.keys.count) return error.CorruptStore;
            if (self.cursor == req.captures.len) return false;
            self.keys = .{};
        }
        while (self.cursor < req.captures.len and self.keys.count < check_handles.Args.max) : (self.cursor += 1) {
            const capture = req.captures[self.cursor];
            self.add(capture.content_id, false, capture.bytes);
        }
        r.read(check_handles, self.keys.args(), &self.found);
        return true;
    }
};

const core = @import("../Store.zig");
pub const Hook = struct {
    installation: ?struct { id: u64, callback: union(enum) { none, creation: core.Store.CreationCommitted, message: struct { callback: core.Store.MessageCommitted, from_peer: bool } } } = null,

    abort: bool = false,
    projection: ?*command_reply.CreationConfiguration = null,
    result: ?commands.CreationResult = null,
    state: *State = undefined,

    pub fn announced(self: *const Hook, envelope: *const mail.Envelope) ?core.Announcement {
        const installed = self.installation orelse return null;
        if (envelope.kind != .create or installed.id != envelope.address.id or envelope.gone or self.abort) return null;
        const target = &envelope.address.pair.to.ref;
        return switch (installed.callback) {
            .none => null,
            .creation => |cb| .{ .creation = .{ .callback = cb, .session = target } },
            .message => |m| .{ .message = .{ .callback = m.callback, .admission = .{ .session = target, .admission_id = self.state.installed.?, .from_peer = m.from_peer } } },
        };
    }

    pub fn committed(self: *Hook, count: usize) void {
        self.result = if (count == 0) null else self.state.result;
        const result = self.result orelse return;
        if (result == .configure or result == .message) {
            if (self.projection) |out| out.* = self.state.receipt;
        }
    }

    pub fn cleanupGone(_: *Hook, kind: protocol.Kind) bool {
        return kind == .reply;
    }

    pub fn decide(_: *Hook, envelope: mail.Envelope) !mail.Effect {
        return switch (envelope.kind) {
            .create, .reply => .{ .apply = null },
            else => .blocked,
        };
    }

    pub fn stage(self: *Hook, r: anytype, batch: mail.Batch, ran: ?mail.Stage) !mail.Stage {
        if (batch.items().len != 1) return error.TooManyLookupKeys;
        const envelope = &batch.items()[0];
        if (ran == null) {
            r.resetDeclarations();
            self.state = try r.declarationArena().create(State);
            self.state.* = .{};
            if (envelope.kind == .reply) {
                if (envelope.value != .small or envelope.value.small != .bytes) return error.CorruptStore;
                const reply = try codec.decode(r.declarationArena(), envelope.value.small.bytes, codec.Reply);
                self.state.reply = reply;
                self.state.id = reply.frozen_id;
                r.read(content.content_metadata, .{ .content_id = reply.frozen_id }, &self.state.metadata);
                return .metadata;
            }
            if (envelope.value != .retained) return error.CorruptStore;
            self.state.id = envelope.value.retained.content_id;
            self.state.metadata = envelope.value.retained.metadata;
        }
        const state = self.state;
        switch (ran orelse .metadata) {
            .metadata => return state.read(r),
            .payload => {
                if (try state.more(r)) return .payload;
                try state.decode(r, envelope.address);
                if (envelope.gone and state.request.action != null) {
                    birth_claim.finish(r, &state.request);
                    return .done;
                }
                if (state.reply != null) {
                    state.parent_gone = envelope.gone;
                    return state.prepareFinish(r, self.projection);
                }
                if (self.abort) {
                    if (!@import("builtin").is_test) return error.CorruptStore;
                    return state.respond(r, batch, .aborted, null);
                }
                try state.publication.allocate(r, 1);
                _ = try state.work.handles.next(r, &state.request);
                state.selection.read(r, &state.request.settings, &state.receipt);
                state.readTask(r);
                return .effects;
            },
            .effects => {
                if (state.reply != null) {
                    state.result = try state.finish(r, self.projection);
                    return .done;
                }
                if (state.work == .handles) {
                    if (try state.work.handles.next(r, &state.request)) return .effects;
                    try state.selection.finish(&state.request.settings, &state.receipt);
                    state.work = .{ .install = try .start(r, &state.request, try state.publication.at(0)) };
                    if (state.request.task_content_id != null) return .effects;
                }
                if (try state.work.install.next(r, &state.request, try state.savedTask())) return .effects;
                return state.respond(r, batch, .created, state.work.install.admission);
            },
            .done, .blocked => unreachable,
        }
    }
};

const State = struct {
    installed: ?u64 = null,
    id: u64 = undefined,
    metadata: content.content_metadata.Row = undefined,
    bytes: []u8 = undefined,
    offset: usize = 0,
    request: codec.FrozenCreation = undefined,
    result: ?commands.CreationResult = null,
    reply: ?codec.Reply = null,
    parent_gone: bool = false,
    work: union(enum) { handles: Handles, install: commands.FrozenInstall } = .{ .handles = .{} },
    task: content.content_metadata.Row = undefined,
    selection: configuration.FrozenSelection = .{},
    receipt: command_reply.CreationConfiguration = undefined,
    publication: configuration.Publication = undefined,
    edge: Children = .{},
    claim: actions.claimed_action.Result = null,
    stopped: turn.stopped_turn.Result = null,
    previous: commands.ModelConnectionChoice.Previous = null,
    choice: ?commands.ModelConnectionChoice = null,
    text: []const u8 = undefined,
    buffer: [32]u8 = undefined,
    outcome: content.Import = undefined,

    fn read(self: *State, r: anytype) !mail.Stage {
        if (!self.metadata.private or self.metadata.form != 0 or self.metadata.byte_length == 0) return error.CorruptStore;
        self.bytes = r.declarationArena().alloc(u8, self.metadata.byte_length) catch return error.CorruptStore;
        _ = try self.more(r);
        return .payload;
    }

    fn more(self: *State, r: anytype) !bool {
        if (self.offset == self.bytes.len) return false;
        const end = @min(self.bytes.len, self.offset + content.ContentReader.content_window_bytes);
        try r.readRaw(self.id, self.offset, self.bytes[self.offset..end]);
        self.offset = end;
        return true;
    }

    fn decode(self: *State, r: anytype, address: protocol.Address) !void {
        if (!std.mem.eql(u8, &content_string.digest(self.bytes), &self.metadata.digest)) return error.CorruptStore;
        self.request = codec.decode(r.declarationArena(), self.bytes, codec.FrozenCreation) catch return error.CorruptStore;
        const key = &self.request.key;
        const pair = if (self.reply == null) address.pair else address.pair.reversed();
        if (key.outbox_id != (if (self.reply) |reply| reply.request_id else address.id) or
            !pair.from.eql(.{ .ref = key.sender.ref, .id = key.sender.seq }) or
            !pair.to.eql(.{ .ref = key.target.ref, .id = key.target.seq })) return error.CorruptStore;
    }

    fn readTask(self: *State, r: anytype) void {
        if (self.request.task_content_id) |id| r.read(content.content_metadata, .{ .content_id = id }, &self.task);
    }

    fn savedTask(self: *const State) !?parts.Saved {
        const id = self.request.task_content_id orelse return null;
        if (self.task.private) return error.CorruptStore;
        const task = try content.Value.of(id, self.task.form, self.task.byte_length, self.task.digest);
        return .{ .content_id = id, .reference = task.reference };
    }

    fn respond(self: *State, r: anytype, batch: mail.Batch, outcome: @FieldType(codec.Reply, "outcome"), admission: ?u64) !mail.Stage {
        const value: codec.Reply = .{ .request_id = self.request.key.outbox_id, .frozen_id = self.id, .outcome = outcome, .revision = if (outcome == .created) 1 else null, .admission = admission };
        self.installed = admission;
        try batch.reply(r, 0, .{ .small = .{ .bytes = try codec.encode(r.declarationArena(), &value) } });
        return .done;
    }

    fn prepareFinish(self: *State, r: anytype, projection: ?*command_reply.CreationConfiguration) !mail.Stage {
        const req = &self.request;
        const key = &req.key;
        const success = self.reply.?.outcome == .created;
        if ((success and req.task_content_id != null) != (self.reply.?.admission != null)) return error.CorruptStore;
        if (!self.parent_gone) self.edge.checkBirth(r, .{ .session = key.sender.ref, .parent_birth = key.sender.seq, .child = try .from(key.child()), .child_birth = key.target.seq });
        if (req.action) |*action| {
            r.read(actions.claimed_action, .{ .action_id = action.action_id, .sender = &key.sender.ref, .birth = key.sender.seq, .outbox_id = key.outbox_id, .name_digest = content_string.digest("start_agent") }, &self.claim);
            r.read(turn.stopped_turn, .{ .turn_id = action.turn_id, .resolving_action_id = action.action_id }, &self.stopped);
            if (success) if (action.choice) |*choice| {
                self.choice = .{ .model = choice.model.slice(), .connection = choice.connection.slice() };
                self.choice.?.read(r, &key.sender.ref, &self.previous);
            };
            self.text = if (success) commands.startedText(&self.buffer, key.child()) else "Agent creation aborted.";
            self.outcome = .ofBytes(self.text, false);
            content.lookup(r, &self.outcome);
        } else if (success) {
            if (projection != null) self.selection.read(r, &req.settings, &self.receipt);
            self.readTask(r);
        }
        return .effects;
    }

    fn finish(self: *State, r: anytype, projection: ?*command_reply.CreationConfiguration) !commands.CreationResult {
        const req = &self.request;
        const key = &req.key;
        const reply = self.reply.?;
        const success = reply.outcome == .created;
        birth_claim.finish(r, req);
        if (self.edge.matches.count != @intFromBool(!self.parent_gone and req.parent() != null)) return error.CorruptStore;
        if (!success) try self.edge.apply(r);
        if (req.action) |action| {
            const claim = self.claim orelse return error.CorruptStore;
            if (claim.parent_operation_id.get() != action.parent_operation_id or claim.turn_id.get() != action.turn_id) return error.CorruptStore;
            if (self.choice) |choice| choice.apply(r, claim.session, self.previous);
            try actions.queueLocalResolution(r, .{ .session = claim.session.ref, .action_id = action.action_id, .parent_operation_id = action.parent_operation_id, .turn_id = action.turn_id }, claim.session, .{
                .code = if (success) .succeeded else .failed,
                .content_id = try content.singleChunk(r, &self.outcome, self.text),
                .sized = self.outcome.sized(),
                .shown = if (success) .{ .outcome = .sent("Started ", key.child()) } else .call_line,
            }, claim.background, .{ .outbox_id = key.outbox_id, .stopped = self.stopped });
            return .{ .agent = if (success) .started else .failed };
        }
        if (!success) return .aborted;
        if (projection != null) try self.selection.finish(&req.settings, &self.receipt);
        if (reply.admission) |id| return .{ .message = .{ .session = try .from(key.child()), .admission_id = id, .replayed = false, .configuration = projection, .content = try parts.publicValue(&self.task, .{ .message = id }) } };
        return .{ .configure = .{ .session = try .from(key.child()), .revision = reply.revision.?, .created = true, .replayed = false, .configuration = projection } };
    }
};
