const std = @import("std");
const host_endpoint = @import("host_endpoint.zig");
const client = @import("client.zig");
const protocol_reply = @import("protocol_reply.zig");
const protocol = @import("protocol.zig");
const Input = @import("SessionInput.zig");
const Task = @import("ClientTask.zig");
const original_state = @import("submission_state.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const ConfigureInput = @import("configure_input.zig").ConfigureInput;
const Connection = @import("connection.zig").Name;
const session_id = @import("session_id.zig");
const session_line = @import("session_line.zig");
const NameSet = @import("connection_names.zig").NameSet;
const Self = @This();

pub const Choice = @import("chat_choice.zig").Choice;

pub const FirstCreation = struct {
    route: Choice,
    workspace: protocol.Bounded(protocol.max_workspace_bytes),
    preferences: ConfigureInput.Preferences,
    defaults_revision: ?u64 = null,

    /// Whether the draft can be created: a model is chosen and its connection is served. `served`
    /// is null when the chat cannot tell, which counts as served.
    pub fn ready(self: *const FirstCreation, served: ?*const NameSet) bool {
        return self.route.model.len != 0 and self.servedBy(served);
    }

    /// What the person must choose before the draft can be created.
    pub fn missing(self: *const FirstCreation, served: ?*const NameSet) []const u8 {
        return if (self.servedBy(served)) "Choose a model first." else "Choose an available connection.";
    }

    /// The footer's view of the draft: `pending` while its creation is under way.
    pub fn footer(self: *const FirstCreation, served: ?*const NameSet, pending: bool) session_line.Line.Draft {
        return .{
            .connection = &self.route.connection,
            .model = self.route.model.slice(),
            .effort = self.route.effort,
            .saved_effort = self.preferences.reasoning_effort,
            .folder = self.workspace.slice(),
            .pending = pending,
            .ready = self.ready(served),
        };
    }

    /// Picks the draft's connection. A new connection clears the model, and the result says so,
    /// so the person is asked for one next.
    pub fn chooseConnection(self: *FirstCreation, connection: Connection, served: ?*const NameSet) error{ConnectionUnavailable}!enum { kept, model_cleared } {
        if (!offered(served, connection)) return error.ConnectionUnavailable;
        if (self.route.connection.eql(connection)) return .kept;
        self.route = .{ .connection = connection, .model = .{} };
        return .model_cleared;
    }

    /// Picks the draft's model on its connection. A new model clears the chosen effort.
    pub fn chooseModel(self: *FirstCreation, model: []const u8, served: ?*const NameSet) !void {
        if (!self.servedBy(served)) return error.ConnectionUnavailable;
        if (!@import("model_catalog.zig").validModelSyntax(model)) return error.InvalidModel;
        if (self.route.model.eql(model)) return;
        try self.route.model.set(model);
        self.route.effort = null;
    }

    /// Picks the draft's effort once it is ready; clearing it also drops the saved default.
    pub fn chooseEffort(self: *FirstCreation, effort: ?@import("model_capability.zig").ReasoningEffort, served: ?*const NameSet) error{ModelRequired}!void {
        if (!self.ready(served)) return error.ModelRequired;
        self.route.effort = effort;
        if (effort == null) self.preferences.reasoning_effort = null;
    }

    fn servedBy(self: *const FirstCreation, served: ?*const NameSet) bool {
        return offered(served, self.route.connection);
    }

    /// The one rule for a draft's connection: served when the chat cannot tell.
    fn offered(served: ?*const NameSet, connection: Connection) bool {
        const names = served orelse return true;
        return names.contains(connection);
    }

    fn configuration(self: *const FirstCreation, store: []const u8) ConfigureInput {
        return .{
            .store = store,
            .session = .create,
            .workspace = .{ .present = true, .value = self.workspace.slice() },
            .provider = .{ .present = true, .value = self.route.connection.slice() },
            .model = .{ .present = true, .value = self.route.model.slice() },
            .reasoning_effort = if (self.route.effort) |effort| .{ .present = true, .value = @tagName(effort) } else .{},
            .preferences = self.preferences,
        };
    }
};

pub const Created = struct {
    reference: [session_id.bytes]u8,
    store: protocol.Bounded(protocol.max_store_bytes),
    route: Choice,
    defaults_revision: ?u64 = null,
};

pub const Intent = union(enum) {
    session_retry: u64,
    message: Input.Ticket,
    first_message: struct { ticket: Input.Ticket, creation: FirstCreation },
    message_then_deny: struct { ticket: Input.Ticket, action: u64 },
    decision: struct { action: u64, decision: protocol.PermissionDecision },

    pub fn kind(self: Intent) Kind {
        return switch (self) {
            .message, .first_message, .message_then_deny => .message,
            .decision => .decision,
            .session_retry => .session_retry,
        };
    }

    pub fn ticket(self: Intent) ?Input.Ticket {
        return switch (self) {
            .message => |message| message,
            .first_message => |first| first.ticket,
            .message_then_deny => |reason| reason.ticket,
            .decision, .session_retry => null,
        };
    }
};
pub const Kind = original_state.Kind;
pub const State = original_state.State;
pub const Publication = original_state.Publication;
pub const Accepted = original_state.Accepted;
pub const View = struct { kind: Kind, state: State, key: [36]u8, last_error: ?anyerror };
pub const Recovery = original_state.Recovery;
pub const End = union(enum) {
    absent,
    accepted: struct { kind: Kind, confirmed: bool, admission: ?u64 = null, denies: ?u64 = null, created: ?Created = null },
    rejected: struct { kind: Kind, code: protocol.Bounded(protocol.max_code_bytes), first_key: ?[36]u8 = null },
    failed: struct { err: anyerror, first_not_sent: bool = false },

    pub fn failure(self: End) ?anyerror {
        return if (self == .failed) self.failed.err else null;
    }
};

pub const Destination = union(enum) { existing: []const u8, prospective, created: [session_id.bytes]u8 };

io: std.Io,
store: []const u8,
destination: Destination,
directory: []const u8,
input: *Input,
/// The folder holding each held image's bytes in a file named by its digest.
image_directory: []const u8 = "",
environment: client.Environment,
intent: ?Intent = null,
progress: original_state.Progress = .{},
task: Task = .{},
key: [36]u8 = @splat(0),
path: [std.Io.Dir.max_path_bytes]u8 = undefined,
target: client.CaptureTarget = undefined,
captured: ?client.CapturedRecord = null,
creation_seal: ?client.CaptureSeal = null,
reply_buffer: client.ReplyBuffer = .{},
reply: ?protocol_reply.MutationReply = null,
last_error: ?anyerror = null,
accepted: ?Accepted = null,
retry: ?[36]u8 = null,
retain_message: bool = false,
queue: queue_lifecycle.State = .{},
settled_message: ?struct { ticket: Input.Ticket, key: [36]u8, store: protocol.Bounded(protocol.max_store_bytes) = .{} } = null,

pub fn sessionReference(self: *const Self) []const u8 {
    return switch (self.destination) {
        .existing => |session| session,
        .prospective => "",
        .created => |*session| session,
    };
}

pub fn view(self: *const Self) ?View {
    const intent = self.intent orelse return null;
    return .{ .kind = intent.kind(), .state = self.progress.state, .key = self.key, .last_error = self.last_error };
}

pub fn published(self: *const Self) bool {
    return self.task.thread == null and self.progress.publication == .published;
}

pub fn recovery(self: *const Self) Recovery {
    std.debug.assert(self.task.thread == null);
    const original: ?original_state.Original = if (self.intent) |intent| .{ .kind = intent.kind(), .state = self.progress.state, .publication = self.progress.publication, .key = self.key } else null;
    return original_state.recovery(original, self.accepted);
}

pub fn begin(self: *Self, intent: Intent, before: ?queue_lifecycle.Queue) !void {
    std.debug.assert(self.intent == null and self.task.thread == null);
    std.debug.assert(intent.ticket() == null or self.settled_message == null);
    self.intent = intent;
    const first = intent == .first_message;
    std.debug.assert(first == (self.destination == .prospective));
    errdefer if (first) self.restoreFirst();
    self.progress.update(.begin);
    self.reply = null;
    self.key = @splat(0);
    if (intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .begin = .{ .key = self.key, .before = before } }).state;
    const target: client.CaptureTarget = .{ .generated = self.directory };
    self.target = .{ .reserved = try target.resolve(self.io, &self.path, &self.key) };
    if (first) self.target.reserved.seal = &self.creation_seal;
    if (intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .reserved = .{ .before = @splat(0), .key = self.key } }).state;
    try self.startWorker(submit);
    self.progress.update(.launched);
}

pub fn requestRecovery(self: *Self, key: ?[]const u8) !void {
    if (self.intent == null) return;
    if (key) |requested| if (!std.mem.eql(u8, requested, &self.key)) return error.OriginalBindingMismatch;
    self.retry = if (self.canRetry(self.key)) self.key else null;
}

pub fn advance(self: *Self) !End {
    return self.advanceWithLaunch(launchRetry);
}

fn advanceWithLaunch(self: *Self, launch: *const fn (*Self) anyerror!void) !End {
    if (self.task.thread != null and self.task.completed()) return self.join();
    if (self.task.thread == null) if (self.retry) |requested| {
        self.retry = null;
        if (self.canRetry(requested)) try launch(self);
    };
    return .absent;
}

fn canRetry(self: *const Self, requested: [36]u8) bool {
    const key = self.retryable() orelse return false;
    return std.mem.eql(u8, &requested, key);
}

fn retryable(self: *const Self) ?*const [36]u8 {
    return if (self.intent != null and original_state.retries(self.progress.state)) &self.key else null;
}

pub fn unconfirmedMessage(self: *const Self) ?*const [36]u8 {
    const key = self.retryable() orelse return null;
    return if (original_state.retriesAsMessage(self.progress.state, self.intent.? == .message, self.task.thread != null)) key else null;
}

fn launchRetry(self: *Self) !void {
    try self.startWorker(resend);
}

fn startWorker(self: *Self, run: Task.Run) !void {
    const image = if (std.c.getenv("RUI_TEST_SUBMISSION_START") != null)
        std.c.dlopen(null, .{ .LAZY = true })
    else
        null;
    defer if (image) |handle| {
        _ = std.c.dlclose(handle);
    };
    const mark: ?*const fn (c_int) callconv(.c) void = if (image) |handle|
        @ptrCast(@alignCast(std.c.dlsym(handle, "rui_test_submission_start")))
    else
        null;
    if (mark) |notify| notify(1);
    defer if (mark) |notify| notify(0);
    try self.task.start(self.io, self, run);
}

test "submission bounded gestures consume only the original and do not requeue failed launch" {
    const Launch = struct {
        fn fail(owner: *Self) !void {
            try std.testing.expectEqual(State.unconfirmed, owner.view().?.state);
            return error.LaunchFailed;
        }
    };
    for (0..3) |kind| {
        for (1..4) |gestures| {
            errdefer std.debug.print("submission gestures: kind={d}, gestures={d}\n", .{ kind, gestures });
            var input: Input = undefined;
            input.init();
            var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty };
            try self.requestRecovery(null);
            self.intent = if (kind == 0) .{ .message = input.submitText("B") } else .{ .decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } };
            self.key = @splat('B');
            self.progress.state = .unconfirmed;
            self.progress.publication = .published;
            self.accepted = .{ .kind = .message, .key = @splat('A') };
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('B')), &self.recovery().saved.original.key);
            for (0..gestures) |_| try self.requestRecovery(null);
            try std.testing.expectError(error.OriginalBindingMismatch, self.requestRecovery(&self.accepted.?.key));
            try std.testing.expectError(error.LaunchFailed, self.advanceWithLaunch(Launch.fail));
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
            try self.requestRecovery(null);
            self.key = @splat('C');
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            try self.requestRecovery(&self.key);
            try std.testing.expectError(error.LaunchFailed, self.advanceWithLaunch(Launch.fail));
            self.progress.state = .rejected;
            try self.discardRejected();
        }
    }
}

test "submission bounded joined outcomes precede retry and retire original authority" {
    const Worker = struct {
        fn done(_: *anyopaque, _: *Task) !void {}
        fn lost(_: *anyopaque, _: *Task) !void {
            return error.ConnectionResetByPeer;
        }
        fn cancelled(_: *anyopaque, task: *Task) !void {
            const deadline = std.Io.Clock.awake.now(task.io).nanoseconds + 5_000_000_000;
            while (!task.cancellation.stopped.load(.acquire)) {
                if (std.Io.Clock.awake.now(task.io).nanoseconds >= deadline) return error.TestCancellationDeadline;
                std.Thread.yield() catch {};
            }
            return error.Cancelled;
        }
        fn forbidden(_: *Self) !void {
            return error.UnexpectedRetry;
        }
    };
    const Outcome = enum { accepted, rejected, conflict, lost, cancelled };
    for (0..3) |kind| {
        for (std.enums.values(Outcome)) |outcome| {
            for (1..4) |gestures| {
                errdefer std.debug.print("submission join: kind={d}, outcome={s}, gestures={d}\n", .{ kind, @tagName(outcome), gestures });
                var input: Input = undefined;
                input.init();
                var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = .published } };
                self.intent = if (kind == 0) .{ .message = input.submitText("original B") } else .{ .decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } };
                self.reply = .{ .status = 200, .context = .{ .kind = if (kind == 0) .message else .permission_decision }, .target = if (kind == 0) .{ .message = .{ .bytes = 10, .digest = protocol.contentDigest("original B") } } else .{ .permission_decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } }, .answer = .{ .replayed = false, .result = switch (outcome) {
                    .accepted => .{ .accepted = if (kind == 0) .{ .message = .{ .admission = 37 } } else .permission_decision },
                    .rejected => .{ .rejected = .{} },
                    else => .conflict,
                } } };
                try self.task.start(self.io, &self, switch (outcome) {
                    .lost => Worker.lost,
                    .cancelled => Worker.cancelled,
                    else => Worker.done,
                });
                defer {
                    self.cancel();
                    _ = self.join();
                    self.close();
                }
                for (0..gestures) |_| try self.requestRecovery(null);
                if (outcome == .cancelled) {
                    try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                    try std.testing.expect(self.retry != null);
                }
                self.cancel();
                const deadline = std.Io.Clock.awake.now(self.io).nanoseconds + 6_000_000_000;
                while (!self.task.completed()) {
                    if (std.Io.Clock.awake.now(self.io).nanoseconds >= deadline) return error.TestCompletionDeadline;
                    std.Thread.yield() catch {};
                }
                const end = try self.advanceWithLaunch(Worker.forbidden);
                try std.testing.expect(self.task.thread == null);
                try std.testing.expect(self.join() == .absent);
                switch (outcome) {
                    .accepted => {
                        try std.testing.expect(end.accepted.confirmed);
                        try std.testing.expect(self.view() == null);
                        try std.testing.expect(self.retry == null);
                        try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('B')), &self.recovery().accepted.key);
                    },
                    .rejected, .conflict => {
                        try std.testing.expect(end == .rejected);
                        try std.testing.expect(self.recovery().saved.rejected);
                        try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                        try self.requestRecovery(null);
                        try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                        try self.discardRejected();
                        try std.testing.expect(self.retry == null);
                    },
                    .lost, .cancelled => {
                        try std.testing.expectEqual(if (outcome == .lost) error.ConnectionResetByPeer else error.Cancelled, end.failed.err);
                        try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
                        try std.testing.expect(self.retry != null);
                        try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
                        try std.testing.expectError(error.UnexpectedRetry, self.advanceWithLaunch(Worker.forbidden));
                        self.progress.state = .rejected;
                        try self.discardRejected();
                    },
                }
                self.intent = if (kind == 0) .{ .message = input.submitText("replacement C") } else .{ .decision = .{ .action = 20, .decision = if (kind == 1) .allow_once else .deny } };
                self.key = @splat('C');
                self.progress.state = .unconfirmed;
                self.progress.publication = .published;
                try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('C')), &self.recovery().saved.original.key);
                try std.testing.expectError(error.OriginalBindingMismatch, self.requestRecovery(&@as([36]u8, @splat('B'))));
                try self.requestRecovery(null);
                try std.testing.expectError(error.UnexpectedRetry, self.advanceWithLaunch(Worker.forbidden));
                self.progress.state = .rejected;
                try self.discardRejected();
            }
        }
    }
}

pub fn cancel(self: *Self) void {
    self.task.cancel();
}

pub fn quiesce(self: *Self) void {
    self.retry = null;
    self.cancel();
}

pub fn finished(self: *Self) bool {
    return self.task.thread != null and self.task.completed();
}

pub fn join(self: *Self) End {
    if (self.task.thread == null) return .absent;
    const result = self.task.join();
    return self.apply(result) catch |err| {
        if (self.intent.? == .first_message and self.creation_seal == null) {
            self.restoreFirst();
            return .{ .failed = .{ .err = err, .first_not_sent = true } };
        }
        self.last_error = err;
        self.progress.update(.failed);
        return .{ .failed = .{ .err = err } };
    };
}

fn apply(self: *Self, result: anyerror!void) !End {
    try result;
    const answer = try self.reply.?.answer;
    self.last_error = null;
    const intent = self.intent.?;
    const kind = intent.kind();
    if (answer.result == .accepted) {
        const created: ?Created = if (intent == .first_message) blk: {
            const message = answer.result.accepted.message;
            const configuration = message.configuration orelse return error.RequestBindingMismatch;
            const expected = intent.first_message.creation.route;
            if (!configuration.connection.eql(expected.connection) or !configuration.model.eql(expected.model.slice())) return error.RequestBindingMismatch;
            const reference = self.reply.?.context.session.slice();
            if (!session_id.valid(reference)) return error.RequestBindingMismatch;
            break :blk .{ .reference = reference[0..session_id.bytes].*, .store = self.reply.?.context.store, .defaults_revision = intent.first_message.creation.defaults_revision, .route = .{
                .connection = configuration.connection,
                .model = configuration.model,
                .effort = configuration.reasoning_effort,
            } };
        } else null;
        if (created) |receipt| {
            std.debug.assert(self.destination == .prospective);
            self.destination = .{ .created = receipt.reference };
        }
        const confirmed = self.progress.state == .unconfirmed;
        self.accepted = .{ .kind = kind, .key = self.key };
        const admission: ?u64 = switch (answer.result.accepted) {
            .message => |message| message.admission,
            else => null,
        };
        const denies: ?u64 = if (intent == .message_then_deny) intent.message_then_deny.action else null;
        if (intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .receipt = .{ .key = self.key, .admission = admission } }).state;
        if (self.retain_message and intent.ticket() != null and !queue_lifecycle.accounted(self.queue, self.key)) {
            self.holdAccepted(intent.ticket().?, self.key, self.reply.?.context.store);
        } else self.release();
        return .{ .accepted = .{ .kind = kind, .confirmed = confirmed, .admission = admission, .denies = denies, .created = created } };
    }
    self.progress.update(.rejected);
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    if (answer.result == .rejected) code = answer.result.rejected else try code.set("request conflict");
    const first_key = if (intent == .first_message) self.key else null;
    if (first_key != null) self.restoreFirst();
    return .{ .rejected = .{ .kind = kind, .code = code, .first_key = first_key } };
}

fn heldTicket(self: *const Self) ?Input.Ticket {
    const ticket = if (self.intent) |intent| intent.ticket() else null;
    return ticket orelse if (self.settled_message) |settled| settled.ticket else null;
}

pub fn messageText(self: *const Self) ?[]const u8 {
    const ticket = self.heldTicket() orelse return null;
    return self.input.message(ticket) catch unreachable;
}

pub fn messageHasImage(self: *const Self) bool {
    const ticket = self.heldTicket() orelse return false;
    return (self.input.messageImages(ticket) catch unreachable).len != 0;
}

pub fn holdAccepted(self: *Self, ticket: Input.Ticket, key: [36]u8, store: protocol.Bounded(protocol.max_store_bytes)) void {
    std.debug.assert(self.settled_message == null);
    self.settled_message = .{ .ticket = ticket, .key = key, .store = store };
    self.retire();
}

pub const Verdict = enum {
    taken,
    queued,
    stopped,
    unverified,
    elsewhere,
};

pub const Probe = struct { store: protocol.Bounded(protocol.max_store_bytes), key: [36]u8 };

pub fn acceptedProbe(self: *const Self) ?Probe {
    const held = self.settled_message orelse return null;
    return if (held.store.len == 0) null else .{ .store = held.store, .key = held.key };
}

pub fn verdict(observed: protocol_reply.CommandObservation) Verdict {
    if (observed.status != .accepted or observed.kind != .message) return .unverified;
    return switch (observed.state orelse return .unverified) {
        .queued => .queued,
        .cancelled => if (observed.binding == null) .stopped else .taken,
        .processing, .waiting_for_permission, .completed, .failed => .taken,
        .rejected => .unverified,
    };
}

pub fn settleAccepted(self: *Self, key: [36]u8, answer: Verdict) bool {
    const held = self.settled_message orelse return false;
    if (!std.mem.eql(u8, &held.key, &key)) return false;
    switch (answer) {
        .taken => _ = self.observe(.{ .applied = key }),
        .stopped => _ = self.observe(.{ .excluded = key }),
        .queued, .unverified, .elsewhere => {},
    }
    return true;
}

pub fn observe(self: *Self, event: queue_lifecycle.Event) struct { await_adoption: bool, stopped: bool } {
    const held = self.messageKey();
    const next = queue_lifecycle.step(self.queue, event);
    self.queue = next.state;
    if (next.accounted) if (self.settled_message) |settled| {
        if (self.queue.message) |message| if (std.mem.eql(u8, &message.key, &settled.key)) {
            self.input.release(settled.ticket) catch unreachable;
            self.settled_message = null;
        };
    };
    return .{ .await_adoption = next.await_adoption, .stopped = next.stopped and held != null and self.queue.message != null and std.mem.eql(u8, &held.?, &self.queue.message.?.key) };
}

pub fn messageKey(self: *const Self) ?[36]u8 {
    if (self.intent) |intent| if (intent.ticket() != null) return self.key;
    return if (self.settled_message) |settled| settled.key else null;
}

pub fn queueView(self: *const Self, queue: ?queue_lifecycle.Queue, at_latest: bool) queue_lifecycle.Presentation {
    return queue_lifecycle.view(self.queue, queue, self.heldTicket() != null, at_latest);
}

pub fn lastMessageKey(self: *const Self) ?[36]u8 {
    return queue_lifecycle.lastKey(self.queue);
}

pub fn messageAdmission(self: *const Self) ?u64 {
    const key = self.messageKey() orelse return null;
    const message = self.queue.message orelse return null;
    return if (std.mem.eql(u8, &key, &message.key)) message.admission else null;
}

pub fn messageHeld(self: *const Self) bool {
    return self.settled_message != null;
}

pub fn disposeMessage(self: *Self) void {
    std.debug.assert(self.task.thread == null);
    const settled = self.settled_message orelse return;
    self.input.release(settled.ticket) catch unreachable;
    self.settled_message = null;
}

pub fn discardRejected(self: *Self) !void {
    if (self.intent == null) return;
    if (!original_state.discardable(self.progress.state, self.task.thread != null)) return error.SubmissionUnresolved;
    if (self.intent.?.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .discard = self.key }).state;
    self.release();
}

fn release(self: *Self) void {
    std.debug.assert(self.task.thread == null);
    if (self.intent.?.ticket()) |ticket| self.input.release(ticket) catch unreachable;
    self.retire();
}

fn restoreFirst(self: *Self) void {
    self.input.restoreSubmitted(self.intent.?.first_message.ticket) catch unreachable;
    self.queue = queue_lifecycle.step(self.queue, .{ .discard = self.key }).state;
    self.retire();
}

fn retire(self: *Self) void {
    self.close();
    self.creation_seal = null;
    self.intent = null;
    self.progress.update(.retired);
    self.last_error = null;
    self.retry = null;
}

pub fn close(self: *Self) void {
    std.debug.assert(self.task.thread == null);
    self.closeCapture(self.io);
}

fn closeCapture(self: *Self, io: std.Io) void {
    if (self.captured) |*capture| capture.close(io);
    self.captured = null;
}

fn submit(raw: *anyopaque, task: *Task) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try task.requests().check();
    self.progress.update(.capturing);
    const intent = &self.intent.?;
    self.captured = switch (intent.*) {
        .message, .message_then_deny => try self.captureDraft(task.io, intent.ticket().?, null),
        .first_message => |*first| try self.captureDraft(task.io, first.ticket, first.creation.configuration(self.store)),
        .session_retry => |offer| try client.captureSessionRetry(task.io, .{ .store = self.store, .session = self.sessionReference(), .retry_offer = offer }, self.target),
        .decision => |decision| try client.capturePermissionDecision(task.io, .{ .store = self.store, .session = self.sessionReference(), .action_id = decision.action, .decision = decision.decision }, self.target),
    };
    self.markPublished();
    self.reply = try task.requests().sendCaptured(&self.captured.?, self.environment, &self.reply_buffer).get();
}

pub fn markPublished(self: *Self) void {
    self.progress.update(.published);
}

fn captureDraft(self: *Self, io: std.Io, ticket: Input.Ticket, configuration: ?ConfigureInput) !client.CapturedRecord {
    const text = try self.input.message(ticket);
    var message: client.MessageInput = .{
        .store = self.store,
        .session = self.sessionReference(),
        .text_path = "",
        .text = text,
        .configuration = configuration,
        .require_model = true,
    };
    const images = try self.input.messageImages(ticket);
    // A draft can hold up to `Input.max_images` paths of `max_path_bytes` each, far too much for the stack; the arena
    // lives until the capture below has read the operands.
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    if (images.len != 0) {
        const operands = try arena.allocator().alloc(client.MessageOperand, 1 + images.len);
        const paths = try arena.allocator().alloc([std.Io.Dir.max_path_bytes]u8, images.len);
        operands[0] = .{ .text = text };
        for (images, operands[1..], paths) |image, *operand, *path|
            operand.* = .{ .image = try imagePath(path, self.image_directory, image) };
        message.text = null;
        message.operands = operands[@intFromBool(text.len == 0)..];
        message.operand_stdin = .none;
    }
    return client.captureMessage(io, message, self.target).get();
}

/// The file that holds `image`'s bytes: its digest in lowercase hex inside `directory`.
fn imagePath(buffer: []u8, directory: []const u8, image: Input.Image) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ directory, &@import("draft_image_store.zig").fileName(image.digest()) });
}

fn draftTarget(self: *const Self, ticket: Input.Ticket) !protocol_reply.MutationTarget {
    const bytes = try self.input.message(ticket);
    const images = try self.input.messageImages(ticket);
    if (images.len != 0) {
        const parts = @import("input_parts.zig");
        var manifest: parts.Manifest.Encoder = .{};
        var encoded: [parts.Manifest.max_entry_bytes]u8 = undefined;
        if (bytes.len != 0) _ = try manifest.append(&.{ .length = bytes.len, .digest = protocol.contentDigest(bytes), .kind = .text }, &encoded);
        for (images) |image| _ = try manifest.append(&image.identity, &encoded);
        const identity = (try manifest.finish()).parts;
        return .{ .message = .{ .bytes = identity.length, .digest = identity.digest, .form = .parts } };
    }
    return .{ .message = .{ .bytes = bytes.len, .digest = protocol.contentDigest(bytes) } };
}

test "submission reservation failure retains unsent intent ahead of accepted history" {
    const Failing = struct {
        fn random(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
            return error.EntropyUnavailable;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.randomSecure = Failing.random;
    for (0..3) |kind| {
        var input: Input = undefined;
        input.init();
        var self: Self = .{ .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable }, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .key = @splat('A'), .queue = .{ .message = .{ .key = @splat('A'), .before_newest = null, .phase = .represented } }, .accepted = .{ .kind = .message, .key = @splat('A') } };
        const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 9, .decision = if (kind == 1) .allow_once else .deny } };
        _ = input.typed("next té!\x1b[D");
        try std.testing.expectError(error.EntropyUnavailable, self.begin(intent, null));
        try std.testing.expectEqual(.not_started, self.view().?.state);
        try std.testing.expectEqual(@as([36]u8, @splat(0)), self.view().?.key);
        _ = self.observe(.{ .applied = @splat('A') });
        try std.testing.expectEqual(kind == 0, self.queueView(null, true).held);
        try std.testing.expectEqual(@as([36]u8, @splat('A')), self.accepted.?.key);
        try std.testing.expectEqual(intent.kind(), self.recovery().not_sent);
        try std.testing.expect(self.join() == .absent);
        try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
        if (kind == 0) try std.testing.expectEqualStrings("original café!", try input.message(intent.message));
        try std.testing.expectEqualStrings("next té!", input.composition().bytes);
        try std.testing.expectEqual("next té".len, input.composition().cursor);
    }
}

test "an accepted reason names its Action's denial; a rejected one denies nothing; an unconfirmed one keeps the denial for Ctrl-R" {
    const Worker = struct {
        fn done(_: *anyopaque, _: *Task) !void {}
        fn lost(_: *anyopaque, _: *Task) !void {
            return error.ConnectionResetByPeer;
        }
        fn forbidden(_: *Self) !void {
            return error.UnexpectedRetry;
        }
        fn accept(owner: *Self) !void {
            owner.reply = reply(true);
            try owner.task.start(owner.io, owner, done);
        }
        fn reply(accepted: bool) protocol_reply.MutationReply {
            return .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 4, .digest = protocol.contentDigest("skip") } }, .answer = .{ .replayed = false, .result = if (accepted) .{ .accepted = .{ .message = .{ .admission = 37 } } } else .{ .rejected = .{} } } };
        }
        fn settle(owner: *Self, launch: *const fn (*Self) anyerror!void) !End {
            const deadline = std.Io.Clock.awake.now(owner.io).nanoseconds + 6_000_000_000;
            while (!owner.task.completed()) {
                if (std.Io.Clock.awake.now(owner.io).nanoseconds >= deadline) return error.TestCompletionDeadline;
                std.Thread.yield() catch {};
            }
            return owner.advanceWithLaunch(launch);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = root[0..try tmp.dir.realPath(std.testing.io, &root)];
    for ([_]enum { accepted, rejected, lost }{ .accepted, .rejected, .lost }) |outcome| {
        errdefer std.debug.print("reason outcome={s}\n", .{@tagName(outcome)});
        var input: Input = undefined;
        input.init();
        var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = directory, .input = &input, .environment = .empty, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = .published } };
        self.intent = .{ .message_then_deny = .{ .ticket = input.submitText("skip"), .action = 19 } };
        self.reply = Worker.reply(outcome == .accepted);
        try self.task.start(self.io, &self, if (outcome == .lost) Worker.lost else Worker.done);
        defer {
            self.cancel();
            _ = self.join();
            self.close();
        }
        var end = try Worker.settle(&self, Worker.forbidden);
        switch (outcome) {
            .accepted => {},
            .rejected => {
                try std.testing.expect(end == .rejected);
                try std.testing.expectEqual(Kind.message, self.view().?.kind);
                try self.requestRecovery(null);
                try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                try self.discardRejected();
                try std.testing.expect(self.view() == null);
                continue;
            },
            .lost => {
                try std.testing.expectEqual(error.ConnectionResetByPeer, end.failed.err);
                try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
                try std.testing.expectEqual(@as(u64, 19), self.intent.?.message_then_deny.action);
                try self.requestRecovery(null);
                try std.testing.expect(try self.advanceWithLaunch(Worker.accept) == .absent);
                end = try Worker.settle(&self, Worker.forbidden);
            },
        }
        try std.testing.expectEqual(Kind.message, end.accepted.kind);
        try std.testing.expectEqual(@as(?u64, 37), end.accepted.admission);
        try std.testing.expectEqual(@as(?u64, 19), end.accepted.denies);
        try std.testing.expect(self.view() == null);
    }
}

test "submission cancelled and failed joins preserve independent publication facts" {
    const Worker = struct {
        fn cancelled(raw: *anyopaque, task: *Task) !void {
            task.cancellation.requestStop();
            try resend(raw, task);
        }
        fn initial(raw: *anyopaque, task: *Task) !void {
            task.cancellation.requestStop();
            try submit(raw, task);
        }
        fn failed(_: *anyopaque, _: *Task) !void {
            return error.ConnectionResetByPeer;
        }
    };
    for (0..3) |kind| {
        for ([_]Publication{ .not_sent, .unknown, .published }) |publication| {
            for ([_]Task.Run{ Worker.initial, Worker.cancelled, Worker.failed }) |run| {
                var input: Input = undefined;
                input.init();
                var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .accepted = .{ .kind = .message, .key = @splat('A') }, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = publication } };
                self.intent = if (kind == 0) .{ .message = input.submitText("original B café!") } else .{ .decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } };
                _ = input.typed("newer té!\x1b[D");
                try self.task.start(self.io, &self, run);
                const end = self.join();
                try std.testing.expectEqual(if (run == Worker.failed) error.ConnectionResetByPeer else error.Cancelled, end.failed.err);
                try std.testing.expectEqual(if (publication == .not_sent) State.not_started else State.unconfirmed, self.view().?.state);
                const recovery_view = self.recovery();
                switch (publication) {
                    .not_sent => try std.testing.expect(recovery_view == .not_sent),
                    .unknown => try std.testing.expectEqualSlices(u8, &self.key, &recovery_view.uncertain),
                    .published => try std.testing.expectEqualSlices(u8, &self.key, &recovery_view.saved.original.key),
                }
                try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
                try std.testing.expectEqualStrings("newer té!", input.composition().bytes);
                try std.testing.expectEqual("newer té".len, input.composition().cursor);
                try std.testing.expect(self.join() == .absent);
            }
        }
    }
}

test "a chat Message captures require_model so the Host refuses a Session whose provider is unserved" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var input: Input = undefined;
    input.init();
    var self: Self = .{ .io = io, .store = root, .destination = .{ .existing = "k7m2qx" }, .directory = root, .input = &input, .environment = .empty };
    defer self.close();
    try self.begin(.{ .message = input.submitText("hello") }, null);
    _ = self.join();
    const captured = &(self.captured orelse return error.TestExpectedCapture);
    var bytes: [4096]u8 = undefined;
    const length = try captured.file.readPositionalAll(io, &bytes, 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes[0..length], .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("require_model").?.bool);
    try std.testing.expectEqualStrings("k7m2qx", parsed.value.object.get("session").?.string);
}

test "first Message recovers only the sealed creation and settles its draft once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(lease.paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);

    for ([_]bool{ false, true }) |accepted| for ([_]bool{ false, true }) |with_image| {
        var input: Input = undefined;
        input.init();
        defer input.deinit();
        const image = if (with_image) try keptFixtureImage(io, tmp.dir) else null;
        if (image) |part| try input.addImage(part);
        _ = input.typed("first draft\x1b[D");
        const original = input.composition();
        const ticket = input.typed("\r").message;
        var self: Self = .{ .io = io, .store = root, .destination = .prospective, .directory = root, .input = &input, .image_directory = root, .environment = .empty };
        defer {
            self.cancel();
            _ = self.join();
            self.close();
        }
        var creation: FirstCreation = .{
            .route = .{ .connection = Connection.parse("marlin").?, .model = .{}, .effort = .high },
            .workspace = .{},
            .preferences = .{ .permission_mode = .ask },
        };
        try creation.route.model.set("explicit-model");
        try creation.workspace.set("/workspace");
        try self.begin(.{ .first_message = .{ .ticket = ticket, .creation = creation } }, null);
        (try listener.accept(io)).close(io);
        try std.testing.expect(self.join() == .failed);
        try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
        try std.testing.expectEqualStrings("first draft", try input.message(ticket));
        if (image) |part| try std.testing.expectEqual(part.digest(), (try input.messageImages(ticket))[0].digest());
        const key = self.key;
        const identity = (try self.draftTarget(ticket)).message;
        const record = self.target.reserved.record;
        var buffer: [4096]u8 = undefined;
        const body = buffer[0..try self.captured.?.file.readPositionalAll(io, &buffer, 0)];
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("", parsed.value.object.get("session").?.string);
        try std.testing.expect(parsed.value.object.get("require_model").?.bool);
        const configuration = parsed.value.object.get("configuration").?.object;
        try std.testing.expectEqualStrings("marlin", (configuration.get("connection") orelse return error.TestExpectedConnection).string);
        try std.testing.expectEqualStrings("explicit-model", configuration.get("model").?.string);
        try std.testing.expectEqualStrings("high", configuration.get("effort").?.string);
        try std.testing.expectEqualStrings("/workspace", configuration.get("workspace").?.string);
        try std.testing.expectEqualStrings("ask", configuration.get("preferences").?.object.get("permission_mode").?.string);

        self.close();
        const file = try std.Io.Dir.cwd().openFile(io, record, .{ .mode = .read_write });
        defer file.close(io);
        const offset = std.mem.indexOf(u8, body, "marlin").?;
        try file.writePositionalAll(io, "backup", offset);
        try self.requestRecovery(&key);
        try std.testing.expect(try self.advance() == .absent);
        try std.testing.expectEqual(error.OriginalBindingMismatch, self.join().failed.err);
        try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
        try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
        try file.writePositionalAll(io, "marlin", offset);
        try self.requestRecovery(&key);
        try std.testing.expect(try self.advance() == .absent);
        const peer = try listener.accept(io);
        defer peer.close(io);
        const command_reply = @import("command_reply.zig");
        const content: command_reply.ContentReference = .{ .length = identity.bytes, .digest = identity.digest };
        const configuration_receipt: command_reply.CreationConfiguration = .{
            .connection = creation.route.connection,
            .model = creation.route.model,
            .reasoning_effort = creation.route.effort,
            .workspace = creation.workspace,
            .tools = .{},
            .loaded_tools = .{},
            .permission_mode = .ask,
            .compaction_trigger = null,
        };
        const answer: command_reply.MessageReply = if (accepted) .{ .accepted = .{
            .replayed = true,
            .admission_id = 37,
            .content = if (with_image) .{ .parts = .{ .identity = content, .owner = .{ .message = 37 } } } else .{ .text = content },
            .session = try .from("k7m2qx"),
            .configuration = &configuration_receipt,
        } } else .{ .rejected = .{
            .replayed = true,
            .code = .model_capability_unavailable,
            .form = if (with_image) .parts else .bytes,
            .content = content,
        } };
        var wire: protocol.ResponseBuffer = .{};
        try wire.render(@import("host_reply.zig").renderMessageReply, .{ "", answer });
        const reply = wire.slice();
        var response_buffer: [2304]u8 = undefined;
        const response = try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n{s}", .{ reply.len, reply });
        try (std.Io.File{ .handle = peer.socket.handle, .flags = .{ .nonblocking = false } }).writeStreamingAll(io, response);
        const end = self.join();
        if (end.failure()) |err| return err;
        if (accepted) {
            try std.testing.expect(end == .accepted);
            try std.testing.expectEqualStrings("k7m2qx", &end.accepted.created.?.reference);
            try std.testing.expectEqualStrings(root, end.accepted.created.?.store.slice());
            const route = end.accepted.created.?.route;
            try std.testing.expect(route.connection.eql(creation.route.connection));
            try std.testing.expectEqualStrings(creation.route.model.slice(), route.model.slice());
            try std.testing.expectEqual(creation.route.effort, route.effort);
            try std.testing.expectEqual(@as(?u64, 37), end.accepted.admission);
            try std.testing.expect(end.accepted.confirmed and input.draftEmpty());
        } else {
            try std.testing.expect(end == .rejected);
            try std.testing.expectEqual(key, end.rejected.first_key.?);
            try std.testing.expectEqualStrings("first draft", input.composition().bytes);
            try std.testing.expectEqual(original.cursor, input.composition().cursor);
            if (image) |part| try std.testing.expectEqual(part.digest(), input.images()[0].digest());
        }
        try std.testing.expectError(error.NoSubmission, input.message(ticket));
        try std.testing.expect(self.view() == null and self.join() == .absent);
        if (accepted) {
            const next = input.submitText("Continue in the accepted chat");
            try self.begin(.{ .message = next }, null);
            (try listener.accept(io)).close(io);
            try std.testing.expect(self.join() == .failed);
            const target = try self.draftTarget(next);
            try std.testing.expect(self.captured.?.matchesBinding(.{ .store = root, .session = "k7m2qx", .key = &self.key, .target = target }));
        } else try std.testing.expectEqualStrings("", self.sessionReference());
    };
}

/// The pixel fixture, kept in `directory` under its digest the way the draft image store keeps a pasted image.
fn keptFixtureImage(io: std.Io, directory: std.Io.Dir) !Input.Image {
    const png = @embedFile("codecs/fixtures/image-input/pixel.png");
    const image = try Input.Image.validate(png);
    try directory.writeFile(io, .{ .sub_path = &@import("draft_image_store.zig").fileName(image.digest()), .data = png });
    return image;
}

test "SUI-114 clipboard image submission recovers the original multipart identity, one image or the most a draft holds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    for ([_][]const u8{ "", "caption" }) |caption| for ([_]usize{ 1, Input.max_images }) |count| {
        var input: Input = undefined;
        input.init();
        defer input.deinit();
        const attachment = try keptFixtureImage(io, tmp.dir);
        for (0..count) |_| try input.addImage(attachment);
        _ = input.append(caption);
        const ticket = input.typed("\r").message;
        var self: Self = .{ .io = io, .store = root, .destination = .{ .existing = "k7m2qx" }, .directory = root, .input = &input, .image_directory = root, .environment = .empty };
        defer self.close();
        try self.begin(.{ .message = ticket }, null);
        _ = self.join();
        const capture = self.captured orelse return error.TestExpectedCapture;
        try std.testing.expectEqual(.parts, capture.target.message.form);
        try std.testing.expectEqualDeep(try self.draftTarget(ticket), capture.target);
        const key = self.key;
        self.close();
        _ = input.append("next draft");
        try self.requestRecovery(&key);
        _ = try self.advance();
        _ = self.join();
        const recovered = self.captured orelse return error.TestExpectedCapture;
        try std.testing.expectEqualDeep(capture.target, recovered.target);
        try std.testing.expectEqualSlices(u8, &key, &self.key);
        try std.testing.expectEqualStrings("next draft", input.composition().bytes);
        try std.testing.expectEqual(count, (try input.messageImages(ticket)).len);
        for (try input.messageImages(ticket)) |held| try std.testing.expectEqual(attachment.digest(), held.digest());
    };
}

test "an unconfirmed Session retry recovers the original key, Session and offer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var input: Input = undefined;
    input.init();
    var self: Self = .{ .io = io, .store = root, .destination = .{ .existing = "k7m2qx" }, .directory = root, .input = &input, .environment = .empty };
    defer self.close();
    try self.begin(.{ .session_retry = 91 }, null);
    try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
    const key = self.key;
    self.close();
    _ = input.append("next draft");
    try self.requestRecovery(&key);
    _ = try self.advance();
    try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
    const recovered = self.captured orelse return error.MissingRetry;
    try std.testing.expect(recovered.matchesBinding(.{ .store = root, .session = "k7m2qx", .key = &key, .target = .{ .session_retry = .{ .retry_offer = 91 } } }));
    try std.testing.expectEqual(key, self.recovery().saved.original.key);
    try std.testing.expectEqualStrings("next draft", input.composition().bytes);
}

test "submission recovery validates reopened originals and pins the saved reader through handoff" {
    const Failure = struct {
        fn sync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            return error.NoSpaceLeft;
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDir(io, "other-store", .fromMode(0o700));
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other_store = try std.fmt.bufPrint(&other_buffer, "{s}/other-store", .{root});
    const Variant = enum { absent, matching, store, session, key, content, length, action, decision, kind };
    for (0..3) |kind| {
        for (std.enums.values(Variant)) |variant| {
            errdefer std.debug.print("intent {d}, reopened variant {s}\n", .{ kind, @tagName(variant) });
            var input: Input = undefined;
            input.init();
            var vtable = io.vtable.*;
            vtable.fileSync = Failure.sync;
            var self: Self = .{ .io = .{ .userdata = io.userdata, .vtable = &vtable }, .store = root, .destination = .{ .existing = "k7m2qx" }, .directory = root, .input = &input, .environment = .empty };
            defer self.close();
            const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } };
            try self.begin(intent, null);
            try std.testing.expectEqual(error.NoSpaceLeft, self.join().failed.err);
            const key = self.view().?.key;
            try std.testing.expectEqualSlices(u8, &key, &self.recovery().uncertain);
            vtable.fileSync = io.vtable.fileSync;
            if (variant != .absent) {
                const target: client.CaptureTarget = .{ .explicit = .{ .record = self.target.reserved.record, .key = if (variant == .key) "wrong-key" else &key } };
                const store = if (variant == .store) other_store else root;
                const session = if (variant == .session) "09azvw" else "k7m2qx";
                var record = if ((kind == 0) != (variant == .kind))
                    try client.captureMessage(io, .{ .store = store, .session = session, .text_path = "", .text = switch (variant) {
                        .content => "modified café!",
                        .length => "short",
                        else => "original café!",
                    } }, target).get()
                else
                    try client.capturePermissionDecision(io, .{ .store = store, .session = session, .action_id = if (variant == .action) 20 else 19, .decision = if ((kind == 1) != (variant == .decision)) .allow_once else .deny }, target);
                record.close(io);
            }
            _ = input.typed("newer té!\x1b[D");
            try std.testing.expectError(error.OriginalBindingMismatch, self.requestRecovery("wrong-gesture"));
            try std.testing.expect(try self.advance() == .absent);
            try std.testing.expect(self.join() == .absent);
            try self.requestRecovery(&key);
            _ = try self.advance();
            const matching = variant == .absent or variant == .matching or (kind == 0 and (variant == .action or variant == .decision)) or (kind != 0 and (variant == .content or variant == .length));
            const end = self.join();
            try std.testing.expectEqual(if (matching) error.FileNotFound else if (variant == .key) error.InvalidRequestRecord else error.OriginalBindingMismatch, end.failed.err);
            try std.testing.expectEqualStrings("newer té!", input.composition().bytes);
            try std.testing.expectEqual("newer té".len, input.composition().cursor);
            try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
            if (matching) {
                self.cancel();
                try std.testing.expect(self.join() == .absent);
                try std.Io.Dir.cwd().deleteFile(io, self.target.reserved.record);
                try self.requestRecovery(null);
                _ = try self.advance();
                try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
                try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, self.target.reserved.record, .{}));
                self.close();
                try std.testing.expectEqualSlices(u8, &key, &self.recovery().saved.original.key);
            }
        }
    }
}

fn resend(raw: *anyopaque, task: *Task) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try task.requests().check();
    if (self.intent.? == .first_message) {
        const seal = &(self.creation_seal orelse return error.OriginalBindingMismatch);
        if (self.captured == null) self.captured = try client.openCaptured(task.io, .{ .generated = .{ .directory = self.directory, .handle = &self.key } });
        errdefer self.closeCapture(task.io);
        if (!try seal.matches(task.io, &self.captured.?)) return error.OriginalBindingMismatch;
        self.markPublished();
    } else if (self.captured == null) {
        self.captured = client.openCaptured(task.io, .{ .generated = .{ .directory = self.directory, .handle = &self.key } }) catch |err| switch (err) {
            error.FileNotFound => return submit(raw, task),
            else => return err,
        };
        errdefer {
            self.captured.?.close(task.io);
            self.captured = null;
        }
        const original: protocol_reply.MutationTarget = switch (self.intent.?) {
            .message, .message_then_deny => try self.draftTarget(self.intent.?.ticket().?),
            .first_message => unreachable,
            .session_retry => |offer| .{ .session_retry = .{ .retry_offer = offer } },
            .decision => |decision| .{ .permission_decision = .{ .action = decision.action, .decision = decision.decision } },
        };
        const expected: client.Binding = .{ .store = self.store, .session = self.sessionReference(), .key = &self.key, .target = original };
        if (!self.captured.?.matchesBinding(expected)) return error.OriginalBindingMismatch;
        self.markPublished();
    }
    self.reply = try task.requests().sendCaptured(&self.captured.?, self.environment, &self.reply_buffer).get();
}

test "submission settles wire Admission only after join and releases only accepted or discarded intent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    var lease = try @import("platform.zig").StoreLease.acquire(io, root);
    defer lease.release();
    try lease.prepareForServing(false);
    const paths = lease.paths;
    var endpoint = try host_endpoint.claim(io, try .init(std.fs.path.dirname(paths.socket.slice()).?));
    defer endpoint.retire() catch @panic("unable to retire fixture endpoint");
    var listener = try endpoint.listen(.{});
    defer listener.deinit(io);
    for (0..3) |kind| {
        for ([_][]const u8{ "accepted", "rejected", "conflict", "invalid" }) |status| {
            errdefer std.debug.print("intent {d}, Admission {s}\n", .{ kind, status });
            const accepted = std.mem.eql(u8, status, "accepted");
            const conflict = std.mem.eql(u8, status, "conflict");
            const invalid = std.mem.eql(u8, status, "invalid");
            var body_buffer: [1024]u8 = undefined;
            var body = std.Io.Writer.fixed(&body_buffer);
            try body.print("{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"{s}_reply\",\"answer\":{{\"status\":\"{s}\",\"replayed\":false,\"session\":\"k7m2qx\"", .{ if (kind == 0) "message" else "permission_decision", status });
            if (!accepted) try body.print(",\"code\":\"{s}\"", .{if (conflict) "idempotency_key_conflict" else "not_allowed"});
            if (kind == 0 and !accepted and !conflict and !invalid) try body.writeAll(",\"missing\":null");
            if (kind != 0) try body.print(",\"action\":\"19\",\"decision\":\"{s}\"", .{if (kind == 1) "allow_once" else "deny"});
            if (kind == 0 and accepted) try body.writeAll(",\"admission\":\"37\"");
            try body.writeAll("}");
            if (kind == 0) {
                try body.writeAll(",\"execution\":{\"status\":\"queued\"}");
                if (!conflict) try body.writeAll(",\"input\":{\"type\":\"text\",\"bytes\":\"15\",\"sha256\":\"d02342cf8f590cb32eff9b3d74fffa781a3caa7ea94c4145612c09244fd25d00\"}");
                if (accepted) try body.writeAll(",\"queue\":{\"status\":\"queued\",\"admission\":\"37\"}");
            }
            try body.writeAll("}");
            var response_buffer: [1536]u8 = undefined;
            const response = try std.fmt.bufPrint(&response_buffer, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nX-Rui-Wire-Version: " ++ protocol.wire_version ++ "\r\n\r\n{s}", .{ if (conflict) "409 Conflict" else "200 OK", body.buffered().len, body.buffered() });
            var input: Input = undefined;
            input.init();
            var self: Self = .{ .io = io, .store = root, .destination = .{ .existing = "k7m2qx" }, .directory = root, .input = &input, .environment = .empty };
            defer {
                self.cancel();
                _ = self.join();
                self.close();
            }
            const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 19, .decision = if (kind == 1) .allow_once else .deny } };
            try self.begin(intent, null);
            const peer = try listener.accept(io);
            defer peer.close(io);
            const file: std.Io.File = .{ .handle = peer.socket.handle, .flags = .{ .nonblocking = false } };
            try file.writeStreamingAll(io, response);
            try std.testing.expectEqual(.submitting, self.view().?.state);
            try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
            try self.requestRecovery(null);
            _ = input.typed("next té!\x1b[D");
            const key = self.view().?.key;
            const end = self.join();
            if (!accepted) try std.testing.expect(self.captured.?.replay == .generated);
            if (accepted) {
                try std.testing.expect(end == .accepted);
                try std.testing.expect(self.view() == null);
                try std.testing.expectEqualSlices(u8, &key, &self.recovery().accepted.key);
            } else if (invalid) {
                try std.testing.expectEqual(error.InvalidResponse, end.failed.err);
                try std.testing.expectEqual(.unconfirmed, self.view().?.state);
                try std.testing.expectError(error.SubmissionUnresolved, self.discardRejected());
            } else {
                try std.testing.expectEqualStrings(if (conflict) "request conflict" else "not_allowed", end.rejected.code.slice());
                try std.testing.expectEqual(.rejected, self.view().?.state);
                try self.discardRejected();
            }
            try std.testing.expectEqualStrings("next té!", input.composition().bytes);
            try std.testing.expectEqual("next té".len, input.composition().cursor);
            if (!invalid) {
                if (kind == 0) try std.testing.expectError(error.NoSubmission, input.message(intent.message));
                try std.testing.expect(try self.advance() == .absent);
                try std.testing.expect(self.join() == .absent);
            }
        }
    }
}

test "accepted native Message keeps its exact input loan until canonical insertion" {
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("same text\nsecond line");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .intent = .{ .message = ticket }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .submitting } };
    self.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 21, .digest = protocol.contentDigest("same text\nsecond line") } }, .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = try self.apply({});
    try std.testing.expect(end == .accepted);
    try std.testing.expect(self.intent == null and self.view() == null);
    try std.testing.expect(self.messageHeld());
    try std.testing.expectEqualStrings("same text\nsecond line", self.messageText().?);
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.messageKey().?);
    _ = input.append("next draft");
    try std.testing.expect(input.typed("\r") == .busy);
    try std.testing.expectEqualStrings("next draft", input.composition().bytes);
    try self.requestRecovery(null);
    try std.testing.expect(self.retry == null);
    try std.testing.expect(self.recovery() == .accepted);
    _ = self.observe(.{ .applied = @splat('B') });
    try std.testing.expect(self.messageHeld());
    _ = self.observe(.{ .applied = @splat('A') });
    try std.testing.expect(!self.messageHeld() and self.messageText() == null);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    _ = self.observe(.{ .applied = @splat('A') });
    const next = input.typed("\r");
    try std.testing.expect(next == .message);
    self.intent = .{ .message = next.message };
    self.key = @splat('B');
    self.queue = queue_lifecycle.step(self.queue, .{ .begin = .{ .key = self.key, .before = null } }).state;
    _ = self.observe(.{ .applied = @splat('A') });
    try std.testing.expect(self.queueView(null, true).held);
    try std.testing.expectEqualStrings("next draft", self.messageText().?);
    self.progress.state = .rejected;
    try self.discardRejected();
}

test "SUI-163 the Host's answer for an accepted key settles its loan only through the keyed transition" {
    const key: [36]u8 = "01234567-89ab-4cde-8012-0123456789ab".*;
    const Case = struct { state: protocol.MessageRequestState, bound: bool, verdict: Verdict };
    const cases = [_]Case{
        .{ .state = .queued, .bound = false, .verdict = .queued },
        .{ .state = .processing, .bound = true, .verdict = .taken },
        .{ .state = .waiting_for_permission, .bound = true, .verdict = .taken },
        .{ .state = .completed, .bound = true, .verdict = .taken },
        .{ .state = .failed, .bound = true, .verdict = .taken },
        .{ .state = .cancelled, .bound = true, .verdict = .taken },
        .{ .state = .cancelled, .bound = false, .verdict = .stopped },
        .{ .state = .rejected, .bound = false, .verdict = .unverified },
    };
    for (cases) |case| {
        var observed: protocol_reply.CommandObservation = .{ .key = .{}, .status = .accepted, .kind = .message, .target = .{}, .state = case.state, .binding = if (case.bound) .{ .turn = 2, .operation = 3, .attempt = 1 } else null };
        try observed.key.set(&key);
        try std.testing.expectEqual(case.verdict, verdict(observed));
        for ([_]@TypeOf(observed.status){ .absent, .rejected }) |status| {
            observed.status = status;
            try std.testing.expectEqual(Verdict.unverified, verdict(observed));
        }
        observed.status = .accepted;
        observed.kind = .configure;
        try std.testing.expectEqual(Verdict.unverified, verdict(observed));
        observed.kind = .message;
        observed.state = null;
        try std.testing.expectEqual(Verdict.unverified, verdict(observed));

        var input: Input = undefined;
        input.init();
        defer input.deinit();
        const ticket = input.submitText("original text");
        var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty };
        self.queue = queue_lifecycle.step(self.queue, .{ .begin = .{ .key = key, .before = null } }).state;
        self.holdAccepted(ticket, key, try .from("/canonical-store"));
        _ = input.append("next draft");
        defer self.disposeMessage();
        try std.testing.expectEqualStrings("/canonical-store", self.acceptedProbe().?.store.slice());
        try std.testing.expect(!self.settleAccepted(@splat('X'), case.verdict));
        try std.testing.expect(self.messageHeld());
        try std.testing.expect(self.settleAccepted(key, case.verdict));
        const released = case.verdict == .taken or case.verdict == .stopped;
        try std.testing.expectEqual(!released, self.messageHeld());
        try std.testing.expectEqual(released, !self.settleAccepted(key, case.verdict));
        try std.testing.expectEqualStrings("next draft", input.composition().bytes);
    }
    var input: Input = undefined;
    input.init();
    defer input.deinit();
    var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty };
    self.holdAccepted(input.submitText("no receipt Store"), key, .{});
    defer self.disposeMessage();
    try std.testing.expect(self.acceptedProbe() == null);
}

test "uncertain canonical observation hides only the echo and retains original recovery" {
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("same text");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .intent = .{ .message = ticket }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .unconfirmed, .publication = .published } };
    self.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    _ = self.observe(.{ .applied = @splat('B') });
    try std.testing.expect(self.queueView(null, true).held);
    _ = self.observe(.{ .applied = @splat('A') });
    try std.testing.expect(!self.queueView(null, true).held);
    try std.testing.expectEqual(State.unconfirmed, self.view().?.state);
    try std.testing.expectEqualStrings("same text", try input.message(ticket));
    try self.requestRecovery(null);
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.retry.?);
    try std.testing.expect(self.recovery() == .saved);
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 9, .digest = protocol.contentDigest("same text") } }, .answer = .{ .replayed = true, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = try self.apply({});
    try std.testing.expect(end.accepted.confirmed);
    try std.testing.expect(self.intent == null and !self.messageHeld());
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    try std.testing.expect(self.retry == null);
}

test "accepted reason presentation loan never delays or borrows the denial authority" {
    const Worker = struct {
        fn done(_: *anyopaque, _: *Task) !void {}
    };
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("reason");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .intent = .{ .message_then_deny = .{ .ticket = ticket, .action = 19 } }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .submitting } };
    self.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 6, .digest = protocol.contentDigest("reason") } }, .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = try self.apply({});
    try std.testing.expectEqual(@as(?u64, 19), end.accepted.denies);
    try std.testing.expect(self.intent == null and self.messageHeld());
    self.intent = .{ .decision = .{ .action = 19, .decision = .deny } };
    self.key = @splat('B');
    self.progress.state = .submitting;
    self.reply = .{ .status = 200, .context = .{ .kind = .permission_decision }, .target = .{ .permission_decision = .{ .action = 19, .decision = .deny } }, .answer = .{ .replayed = false, .result = .{ .accepted = .permission_decision } } };
    try self.task.start(self.io, &self, Worker.done);
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.messageKey().?);
    try std.testing.expectEqualStrings("reason", self.messageText().?);
    _ = self.observe(.{ .applied = @splat('A') });
    try std.testing.expect(!self.messageHeld());
    try std.testing.expect(self.task.thread != null and self.intent.? == .decision);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    const decision = self.join();
    try std.testing.expectEqual(Kind.decision, decision.accepted.kind);
    try std.testing.expect(self.intent == null and self.messageText() == null);
    try std.testing.expectEqual(@as([36]u8, @splat('B')), self.accepted.?.key);
    self.disposeMessage();
}

test "leaving disposes accepted presentation custody without changing current original" {
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("accepted reason");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .destination = .{ .existing = "k7m2qx" }, .directory = "unused", .input = &input, .environment = .empty, .intent = .{ .decision = .{ .action = 19, .decision = .deny } }, .key = @splat('B'), .settled_message = .{ .ticket = ticket, .key = @splat('A') }, .progress = .{ .state = .unconfirmed, .publication = .published } };
    self.disposeMessage();
    self.disposeMessage();
    try std.testing.expect(input.submitted == null);
    try std.testing.expectEqual(Kind.decision, self.view().?.kind);
    try std.testing.expectEqual(@as([36]u8, @splat('B')), self.recovery().saved.original.key);
}

test "a draft is ready once a model is chosen and its connection is served, and says what is missing" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const Case = struct { model: []const u8, served: ?[]const Connection, ready: bool, missing: []const u8 };
    const cases = [_]Case{
        .{ .model = "", .served = null, .ready = false, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = null, .ready = true, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = &.{codex}, .ready = true, .missing = "Choose a model first." },
        .{ .model = "gpt", .served = &.{claude}, .ready = false, .missing = "Choose an available connection." },
        .{ .model = "", .served = &.{claude}, .ready = false, .missing = "Choose an available connection." },
        .{ .model = "gpt", .served = &.{}, .ready = false, .missing = "Choose an available connection." },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
        try draft.route.model.set(case.model);
        const names: ?NameSet = if (case.served) |served| .of(served) else null;
        const served: ?*const NameSet = if (names) |*set| set else null;
        try std.testing.expectEqual(case.ready, draft.ready(served));
        try std.testing.expectEqualStrings(case.missing, draft.missing(served));
        const footer = draft.footer(served, true);
        try std.testing.expectEqual(case.ready, footer.ready);
        try std.testing.expect(footer.pending);
        try std.testing.expectEqualStrings(case.model, footer.model);
        try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .low), footer.saved_effort);
    }
}

test "a draft's choices refuse an unserved connection, clear what a new pick outdates, and need a model before effort" {
    const codex = Connection.parse("codex").?;
    const claude = Connection.parse("claude").?;
    const only_codex: NameSet = .of(&.{codex});
    var draft: FirstCreation = .{ .route = .{ .connection = codex, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };

    try std.testing.expectError(error.ModelRequired, draft.chooseEffort(.high, &only_codex));
    try std.testing.expectError(error.ConnectionUnavailable, draft.chooseConnection(claude, &only_codex));
    try std.testing.expect(try draft.chooseConnection(codex, &only_codex) == .kept);
    try std.testing.expectError(error.InvalidModel, draft.chooseModel("", &only_codex));
    try draft.chooseModel("gpt", &only_codex);
    try draft.chooseEffort(.high, &only_codex);
    try draft.chooseModel("gpt", &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .high), draft.route.effort);
    try draft.chooseModel("gpt-mini", &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, null), draft.route.effort);
    try draft.chooseEffort(null, &only_codex);
    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, null), draft.preferences.reasoning_effort);

    // The chat cannot tell what is served: every connection counts as served.
    try std.testing.expect(try draft.chooseConnection(claude, null) == .model_cleared);
    try std.testing.expectEqualStrings("", draft.route.model.slice());
    // The draft's own connection stops being served: its model can no longer be picked.
    try std.testing.expectError(error.ConnectionUnavailable, draft.chooseModel("gpt", &only_codex));
}
