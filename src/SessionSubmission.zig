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
const submission_core = @import("submission_core.zig");
const Self = @This();

pub const Choice = @import("chat_choice.zig").Choice;

pub const FirstCreation = submission_core.FirstCreation;

pub const Created = submission_core.Created;

pub const Intent = submission_core.Intent(Input.Ticket);
/// The send's state and its rules; this file runs its I/O.
pub const Core = submission_core.Core(Input.Ticket);
pub const Kind = original_state.Kind;
pub const State = original_state.State;
pub const Publication = original_state.Publication;
pub const Accepted = original_state.Accepted;
pub const View = submission_core.View;
pub const Recovery = original_state.Recovery;
pub const End = submission_core.End;

pub const Destination = submission_core.Destination;

io: std.Io,
store: []const u8,
core: Core,
directory: []const u8,
input: *Input,
/// The folder holding each held image's bytes in a file named by its digest.
image_directory: []const u8 = "",
environment: client.Environment,
task: Task = .{},
path: [std.Io.Dir.max_path_bytes]u8 = undefined,
target: client.CaptureTarget = undefined,
captured: ?client.CapturedRecord = null,
creation_seal: ?client.CaptureSeal = null,
reply_buffer: client.ReplyBuffer = .{},
reply: ?protocol_reply.MutationReply = null,

/// What the send's state says now, with whether its worker is out.
pub fn facts(self: *const Self) Core.Facts {
    return self.core.facts(self.task.thread != null);
}

pub fn begin(self: *Self, intent: Intent, before: ?queue_lifecycle.Queue) !void {
    try self.stepCore(.{ .begin = .{ .intent = intent, .before = before } });
    errdefer self.stepCore(.abandon) catch unreachable;
    self.reply = null;
    const target: client.CaptureTarget = .{ .generated = self.directory };
    // The capture's location names the key in the core's own buffer, so the request and the send state share one key.
    self.target = .{ .reserved = try target.resolve(self.io, &self.path, &self.core.key) };
    if (intent == .first_message) self.target.reserved.seal = &self.creation_seal;
    try self.stepCore(.reserved);
    try self.startWorker(submit);
    try self.stepCore(.launched);
}

/// What the chat screen may ask of a send between its begin and its join.
pub const Request = union(enum) {
    recover: ?[]const u8,
    observe: queue_lifecycle.Event,
    settle: @FieldType(Core.Event, "settle"),
    dispose,
    discard,
    /// Disarms a retry and asks the worker to stop, before an upgrade.
    quiesce,
    /// Asks the worker to stop; the send ends at the next join.
    cancel,
};

pub fn send(self: *Self, request: Request) !Core.Effect {
    switch (request) {
        .cancel => {
            self.task.cancel();
            return .{};
        },
        .quiesce => {
            const effect = try self.stepped(.quiesce);
            self.task.cancel();
            return effect;
        },
        .dispose => {
            std.debug.assert(self.task.thread == null);
            return self.stepped(.dispose);
        },
        .discard => return self.stepped(.discard),
        .recover => |key| return self.stepped(.{ .recover = key }),
        .observe => |event| return self.stepped(.{ .observe = event }),
        .settle => |settle| return self.stepped(.{ .settle = settle }),
    }
}

/// Steps the core and carries out its effect on the draft and the capture.
fn stepCore(self: *Self, event: Core.Event) !void {
    _ = try self.stepped(event);
}

fn stepped(self: *Self, event: Core.Event) !Core.Effect {
    const effect = try self.core.step(event, self.task.thread != null);
    if (effect.restore) |ticket| self.input.restoreSubmitted(ticket) catch unreachable;
    if (effect.release) |ticket| self.input.release(ticket) catch unreachable;
    if (effect.retired) {
        self.close();
        self.creation_seal = null;
    }
    return effect;
}

pub fn advance(self: *Self) !End {
    return self.advanceWithLaunch(launchRetry);
}

fn advanceWithLaunch(self: *Self, launch: *const fn (*Self) anyerror!void) !End {
    if (self.task.thread != null and self.task.completed()) return self.join();
    if (self.task.thread == null) if (self.core.retry) |requested| {
        self.core.retry = null;
        if (self.canRetry(requested)) try launch(self);
    };
    return .absent;
}

fn canRetry(self: *const Self, requested: [36]u8) bool {
    const key = self.retryable() orelse return false;
    return std.mem.eql(u8, &requested, key);
}

fn retryable(self: *const Self) ?*const [36]u8 {
    return if (self.facts().retryable) &self.core.key else null;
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
            try std.testing.expectEqual(State.unconfirmed, owner.facts().view.?.state);
            return error.LaunchFailed;
        }
    };
    for (0..3) |kind| {
        for (1..4) |gestures| {
            errdefer std.debug.print("submission gestures: kind={d}, gestures={d}\n", .{ kind, gestures });
            var input: Input = undefined;
            input.init();
            var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
            _ = try self.send(.{ .recover = null });
            self.core.intent = if (kind == 0) .{ .message = input.submitText("B") } else .{ .decision = .{ .action = 19, .choice = if (kind == 1) .allow_once else .deny } };
            self.core.key = @splat('B');
            self.core.progress.state = .unconfirmed;
            self.core.progress.publication = .published;
            self.core.accepted = .{ .kind = .message, .key = @splat('A') };
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('B')), &self.facts().recovery.saved.original.key);
            for (0..gestures) |_| _ = try self.send(.{ .recover = null });
            try std.testing.expectError(error.OriginalBindingMismatch, self.send(.{ .recover = &self.core.accepted.?.key }));
            try std.testing.expectError(error.LaunchFailed, self.advanceWithLaunch(Launch.fail));
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
            _ = try self.send(.{ .recover = null });
            self.core.key = @splat('C');
            try std.testing.expect(try self.advanceWithLaunch(Launch.fail) == .absent);
            _ = try self.send(.{ .recover = &self.core.key });
            try std.testing.expectError(error.LaunchFailed, self.advanceWithLaunch(Launch.fail));
            self.core.progress.state = .rejected;
            _ = try self.send(.discard);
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
                var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = .published } } };
                self.core.intent = if (kind == 0) .{ .message = input.submitText("original B") } else .{ .decision = .{ .action = 19, .choice = if (kind == 1) .allow_once else .deny } };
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
                    _ = self.send(.cancel) catch unreachable;
                    _ = self.join();
                    self.close();
                }
                for (0..gestures) |_| _ = try self.send(.{ .recover = null });
                if (outcome == .cancelled) {
                    try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                    try std.testing.expect(self.core.retry != null);
                }
                _ = self.send(.cancel) catch unreachable;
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
                        try std.testing.expect(self.facts().view == null);
                        try std.testing.expect(self.core.retry == null);
                        try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('B')), &self.facts().recovery.accepted.key);
                    },
                    .rejected, .conflict => {
                        try std.testing.expect(end == .rejected);
                        try std.testing.expect(self.facts().recovery.saved.rejected);
                        try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                        _ = try self.send(.{ .recover = null });
                        try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                        _ = try self.send(.discard);
                        try std.testing.expect(self.core.retry == null);
                    },
                    .lost, .cancelled => {
                        try std.testing.expectEqual(if (outcome == .lost) error.ConnectionResetByPeer else error.Cancelled, end.failed.err);
                        try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
                        try std.testing.expect(self.core.retry != null);
                        try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
                        try std.testing.expectError(error.UnexpectedRetry, self.advanceWithLaunch(Worker.forbidden));
                        self.core.progress.state = .rejected;
                        _ = try self.send(.discard);
                    },
                }
                self.core.intent = if (kind == 0) .{ .message = input.submitText("replacement C") } else .{ .decision = .{ .action = 20, .choice = if (kind == 1) .allow_once else .deny } };
                self.core.key = @splat('C');
                self.core.progress.state = .unconfirmed;
                self.core.progress.publication = .published;
                try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                try std.testing.expectEqualSlices(u8, &@as([36]u8, @splat('C')), &self.facts().recovery.saved.original.key);
                try std.testing.expectError(error.OriginalBindingMismatch, self.send(.{ .recover = &@as([36]u8, @splat('B')) }));
                _ = try self.send(.{ .recover = null });
                try std.testing.expectError(error.UnexpectedRetry, self.advanceWithLaunch(Worker.forbidden));
                self.core.progress.state = .rejected;
                _ = try self.send(.discard);
            }
        }
    }
}

pub fn join(self: *Self) End {
    if (self.task.thread == null) return .absent;
    return self.joined(self.task.join());
}

/// Hands the worker's outcome and the Host's reply to the core and carries out what it decides.
fn joined(self: *Self, worker: anyerror!void) End {
    const result: anyerror!submission_core.Answered = if (worker) |_| answered: {
        const reply = &self.reply.?;
        const answer = reply.answer catch |err| break :answered err;
        break :answered .{ .answer = answer, .session = reply.context.session.slice(), .store = reply.context.store };
    } else |err| err;
    const effect = self.stepped(.{ .joined = .{ .result = result, .sealed = self.creation_seal != null } }) catch unreachable;
    return effect.end;
}

fn heldTicket(self: *const Self) ?Input.Ticket {
    return self.facts().held;
}

/// The message this send still holds, as the queue shows it.
pub fn message(self: *const Self) ?struct { text: []const u8, has_image: bool } {
    const ticket = self.heldTicket() orelse return null;
    return .{ .text = self.input.message(ticket) catch unreachable, .has_image = (self.input.messageImages(ticket) catch unreachable).len != 0 };
}

pub fn holdAccepted(self: *Self, ticket: Input.Ticket, key: [36]u8, store: protocol.Bounded(protocol.max_store_bytes)) void {
    std.debug.assert(self.core.settled_message == null);
    self.core.settled_message = .{ .ticket = ticket, .key = key, .store = store };
    self.retire();
}

pub const Verdict = submission_core.Verdict;

pub const Probe = submission_core.Probe;

/// Reads the Host's observation of a settled message's key.
pub fn verdict(observed: protocol_reply.CommandObservation) Verdict {
    if (observed.status != .accepted or observed.kind != .message) return .unverified;
    return switch (observed.state orelse return .unverified) {
        .queued => .queued,
        .cancelled => if (observed.binding == null) .stopped else .taken,
        .processing, .waiting_for_permission, .completed, .failed => .taken,
        .rejected => .unverified,
    };
}

fn retire(self: *Self) void {
    self.stepCore(.retire) catch unreachable;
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
    self.core.progress.update(.capturing);
    const intent = &self.core.intent.?;
    self.captured = switch (intent.*) {
        .message, .message_then_deny => try self.captureDraft(task.io, intent.ticket().?, null),
        .first_message => |*first| try self.captureDraft(task.io, first.ticket, first.creation.configuration(self.store)),
        .session_retry => |offer| try client.captureSessionRetry(task.io, .{ .store = self.store, .session = self.facts().reference, .retry_offer = offer }, self.target),
        .decision => |decision| try client.capturePermissionDecision(task.io, .{ .store = self.store, .session = self.facts().reference, .action_id = decision.action, .decision = decision.choice }, self.target),
    };
    self.core.progress.update(.published);
    self.reply = try task.requests().sendCaptured(&self.captured.?, self.environment, &self.reply_buffer).get();
}

fn captureDraft(self: *Self, io: std.Io, ticket: Input.Ticket, configuration: ?ConfigureInput) !client.CapturedRecord {
    const text = try self.input.message(ticket);
    var input: client.MessageInput = .{
        .store = self.store,
        .session = self.facts().reference,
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
        input.text = null;
        input.operands = operands[@intFromBool(text.len == 0)..];
        input.operand_stdin = .none;
    }
    return client.captureMessage(io, input, self.target).get();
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
        var self: Self = .{ .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable }, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .key = @splat('A'), .queue = .{ .message = .{ .key = @splat('A'), .before_newest = null, .phase = .represented } }, .accepted = .{ .kind = .message, .key = @splat('A') } } };
        const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 9, .choice = if (kind == 1) .allow_once else .deny } };
        _ = input.typed("next té!\x1b[D");
        try std.testing.expectError(error.EntropyUnavailable, self.begin(intent, null));
        try std.testing.expectEqual(.not_started, self.facts().view.?.state);
        try std.testing.expectEqual(@as([36]u8, @splat(0)), self.facts().view.?.key);
        _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
        try std.testing.expectEqual(kind == 0, self.facts().queueView(null, true).held);
        try std.testing.expectEqual(@as([36]u8, @splat('A')), self.core.accepted.?.key);
        try std.testing.expectEqual(intent.kind(), self.facts().recovery.not_sent);
        try std.testing.expect(self.join() == .absent);
        try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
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
        var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = directory, .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = .published } } };
        self.core.intent = .{ .message_then_deny = .{ .ticket = input.submitText("skip"), .action = 19 } };
        self.reply = Worker.reply(outcome == .accepted);
        try self.task.start(self.io, &self, if (outcome == .lost) Worker.lost else Worker.done);
        defer {
            _ = self.send(.cancel) catch unreachable;
            _ = self.join();
            self.close();
        }
        var end = try Worker.settle(&self, Worker.forbidden);
        switch (outcome) {
            .accepted => {},
            .rejected => {
                try std.testing.expect(end == .rejected);
                try std.testing.expectEqual(Kind.message, self.facts().view.?.kind);
                _ = try self.send(.{ .recover = null });
                try std.testing.expect(try self.advanceWithLaunch(Worker.forbidden) == .absent);
                _ = try self.send(.discard);
                try std.testing.expect(self.facts().view == null);
                continue;
            },
            .lost => {
                try std.testing.expectEqual(error.ConnectionResetByPeer, end.failed.err);
                try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
                try std.testing.expectEqual(@as(u64, 19), self.core.intent.?.message_then_deny.action);
                _ = try self.send(.{ .recover = null });
                try std.testing.expect(try self.advanceWithLaunch(Worker.accept) == .absent);
                end = try Worker.settle(&self, Worker.forbidden);
            },
        }
        try std.testing.expectEqual(Kind.message, end.accepted.kind);
        try std.testing.expectEqual(@as(?u64, 37), end.accepted.admission);
        try std.testing.expectEqual(@as(?u64, 19), end.accepted.denies);
        try std.testing.expect(self.facts().view == null);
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
                var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .accepted = .{ .kind = .message, .key = @splat('A') }, .key = @splat('B'), .progress = .{ .state = .unconfirmed, .publication = publication } } };
                self.core.intent = if (kind == 0) .{ .message = input.submitText("original B café!") } else .{ .decision = .{ .action = 19, .choice = if (kind == 1) .allow_once else .deny } };
                _ = input.typed("newer té!\x1b[D");
                try self.task.start(self.io, &self, run);
                const end = self.join();
                try std.testing.expectEqual(if (run == Worker.failed) error.ConnectionResetByPeer else error.Cancelled, end.failed.err);
                try std.testing.expectEqual(if (publication == .not_sent) State.not_started else State.unconfirmed, self.facts().view.?.state);
                const recovery_view = self.facts().recovery;
                switch (publication) {
                    .not_sent => try std.testing.expect(recovery_view == .not_sent),
                    .unknown => try std.testing.expectEqualSlices(u8, &self.core.key, &recovery_view.uncertain),
                    .published => try std.testing.expectEqualSlices(u8, &self.core.key, &recovery_view.saved.original.key),
                }
                try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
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
    var self: Self = .{ .io = io, .store = root, .directory = root, .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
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
        var self: Self = .{ .io = io, .store = root, .directory = root, .input = &input, .image_directory = root, .environment = .empty, .core = .{ .destination = .prospective } };
        defer {
            _ = self.send(.cancel) catch unreachable;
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
        try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
        try std.testing.expectEqualStrings("first draft", try input.message(ticket));
        if (image) |part| try std.testing.expectEqual(part.digest(), (try input.messageImages(ticket))[0].digest());
        const key = self.core.key;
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
        _ = try self.send(.{ .recover = &key });
        try std.testing.expect(try self.advance() == .absent);
        try std.testing.expectEqual(error.OriginalBindingMismatch, self.join().failed.err);
        try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
        try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
        try file.writePositionalAll(io, "marlin", offset);
        _ = try self.send(.{ .recover = &key });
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
        try std.testing.expect(self.facts().view == null and self.join() == .absent);
        if (accepted) {
            const next = input.submitText("Continue in the accepted chat");
            try self.begin(.{ .message = next }, null);
            (try listener.accept(io)).close(io);
            try std.testing.expect(self.join() == .failed);
            const target = try self.draftTarget(next);
            try std.testing.expect(self.captured.?.matchesBinding(.{ .store = root, .session = "k7m2qx", .key = &self.core.key, .target = target }));
        } else try std.testing.expectEqualStrings("", self.facts().reference);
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
        var self: Self = .{ .io = io, .store = root, .directory = root, .input = &input, .image_directory = root, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
        defer self.close();
        try self.begin(.{ .message = ticket }, null);
        _ = self.join();
        const capture = self.captured orelse return error.TestExpectedCapture;
        try std.testing.expectEqual(.parts, capture.target.message.form);
        try std.testing.expectEqualDeep(try self.draftTarget(ticket), capture.target);
        const key = self.core.key;
        self.close();
        _ = input.append("next draft");
        _ = try self.send(.{ .recover = &key });
        _ = try self.advance();
        _ = self.join();
        const recovered = self.captured orelse return error.TestExpectedCapture;
        try std.testing.expectEqualDeep(capture.target, recovered.target);
        try std.testing.expectEqualSlices(u8, &key, &self.core.key);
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
    var self: Self = .{ .io = io, .store = root, .directory = root, .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
    defer self.close();
    try self.begin(.{ .session_retry = 91 }, null);
    try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
    const key = self.core.key;
    self.close();
    _ = input.append("next draft");
    _ = try self.send(.{ .recover = &key });
    _ = try self.advance();
    try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
    const recovered = self.captured orelse return error.MissingRetry;
    try std.testing.expect(recovered.matchesBinding(.{ .store = root, .session = "k7m2qx", .key = &key, .target = .{ .session_retry = .{ .retry_offer = 91 } } }));
    try std.testing.expectEqual(key, self.facts().recovery.saved.original.key);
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
            var self: Self = .{ .io = .{ .userdata = io.userdata, .vtable = &vtable }, .store = root, .directory = root, .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
            defer self.close();
            const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 19, .choice = if (kind == 1) .allow_once else .deny } };
            try self.begin(intent, null);
            try std.testing.expectEqual(error.NoSpaceLeft, self.join().failed.err);
            const key = self.facts().view.?.key;
            try std.testing.expectEqualSlices(u8, &key, &self.facts().recovery.uncertain);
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
            try std.testing.expectError(error.OriginalBindingMismatch, self.send(.{ .recover = "wrong-gesture" }));
            try std.testing.expect(try self.advance() == .absent);
            try std.testing.expect(self.join() == .absent);
            _ = try self.send(.{ .recover = &key });
            _ = try self.advance();
            const matching = variant == .absent or variant == .matching or (kind == 0 and (variant == .action or variant == .decision)) or (kind != 0 and (variant == .content or variant == .length));
            const end = self.join();
            try std.testing.expectEqual(if (matching) error.FileNotFound else if (variant == .key) error.InvalidRequestRecord else error.OriginalBindingMismatch, end.failed.err);
            try std.testing.expectEqualStrings("newer té!", input.composition().bytes);
            try std.testing.expectEqual("newer té".len, input.composition().cursor);
            try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
            if (matching) {
                _ = self.send(.cancel) catch unreachable;
                try std.testing.expect(self.join() == .absent);
                try std.Io.Dir.cwd().deleteFile(io, self.target.reserved.record);
                _ = try self.send(.{ .recover = null });
                _ = try self.advance();
                try std.testing.expectEqual(error.FileNotFound, self.join().failed.err);
                try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, self.target.reserved.record, .{}));
                self.close();
                try std.testing.expectEqualSlices(u8, &key, &self.facts().recovery.saved.original.key);
            }
        }
    }
}

fn resend(raw: *anyopaque, task: *Task) !void {
    const self: *Self = @ptrCast(@alignCast(raw));
    try task.requests().check();
    if (self.core.intent.? == .first_message) {
        const seal = &(self.creation_seal orelse return error.OriginalBindingMismatch);
        if (self.captured == null) self.captured = try client.openCaptured(task.io, .{ .generated = .{ .directory = self.directory, .handle = &self.core.key } });
        errdefer self.closeCapture(task.io);
        if (!try seal.matches(task.io, &self.captured.?)) return error.OriginalBindingMismatch;
        self.core.progress.update(.published);
    } else if (self.captured == null) {
        self.captured = client.openCaptured(task.io, .{ .generated = .{ .directory = self.directory, .handle = &self.core.key } }) catch |err| switch (err) {
            error.FileNotFound => return submit(raw, task),
            else => return err,
        };
        errdefer {
            self.captured.?.close(task.io);
            self.captured = null;
        }
        const original: protocol_reply.MutationTarget = switch (self.core.intent.?) {
            .message, .message_then_deny => try self.draftTarget(self.core.intent.?.ticket().?),
            .first_message => unreachable,
            .session_retry => |offer| .{ .session_retry = .{ .retry_offer = offer } },
            .decision => |decision| .{ .permission_decision = .{ .action = decision.action, .decision = decision.choice } },
        };
        const expected: client.Binding = .{ .store = self.store, .session = self.facts().reference, .key = &self.core.key, .target = original };
        if (!self.captured.?.matchesBinding(expected)) return error.OriginalBindingMismatch;
        self.core.progress.update(.published);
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
            var self: Self = .{ .io = io, .store = root, .directory = root, .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
            defer {
                _ = self.send(.cancel) catch unreachable;
                _ = self.join();
                self.close();
            }
            const intent: Intent = if (kind == 0) .{ .message = input.submitText("original café!") } else .{ .decision = .{ .action = 19, .choice = if (kind == 1) .allow_once else .deny } };
            try self.begin(intent, null);
            const peer = try listener.accept(io);
            defer peer.close(io);
            const file: std.Io.File = .{ .handle = peer.socket.handle, .flags = .{ .nonblocking = false } };
            try file.writeStreamingAll(io, response);
            try std.testing.expectEqual(.submitting, self.facts().view.?.state);
            try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
            _ = try self.send(.{ .recover = null });
            _ = input.typed("next té!\x1b[D");
            const key = self.facts().view.?.key;
            const end = self.join();
            if (!accepted) try std.testing.expect(self.captured.?.replay == .generated);
            if (accepted) {
                try std.testing.expect(end == .accepted);
                try std.testing.expect(self.facts().view == null);
                try std.testing.expectEqualSlices(u8, &key, &self.facts().recovery.accepted.key);
            } else if (invalid) {
                try std.testing.expectEqual(error.InvalidResponse, end.failed.err);
                try std.testing.expectEqual(.unconfirmed, self.facts().view.?.state);
                try std.testing.expectError(error.SubmissionUnresolved, self.send(.discard));
            } else {
                try std.testing.expectEqualStrings(if (conflict) "request conflict" else "not_allowed", end.rejected.code.slice());
                try std.testing.expectEqual(.rejected, self.facts().view.?.state);
                _ = try self.send(.discard);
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
    var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .intent = .{ .message = ticket }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .submitting } } };
    self.core.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 21, .digest = protocol.contentDigest("same text\nsecond line") } }, .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = self.joined({});
    try std.testing.expect(end == .accepted);
    try std.testing.expect(self.core.intent == null and self.facts().view == null);
    try std.testing.expect(self.facts().message_settled);
    try std.testing.expectEqualStrings("same text\nsecond line", self.message().?.text);
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.facts().message_key.?);
    _ = input.append("next draft");
    try std.testing.expect(input.typed("\r") == .busy);
    try std.testing.expectEqualStrings("next draft", input.composition().bytes);
    _ = try self.send(.{ .recover = null });
    try std.testing.expect(self.core.retry == null);
    try std.testing.expect(self.facts().recovery == .accepted);
    _ = self.send(.{ .observe = .{ .applied = @splat('B') } }) catch unreachable;
    try std.testing.expect(self.facts().message_settled);
    _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
    try std.testing.expect(!self.facts().message_settled and self.message() == null);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
    const next = input.typed("\r");
    try std.testing.expect(next == .message);
    self.core.intent = .{ .message = next.message };
    self.core.key = @splat('B');
    self.core.queue = queue_lifecycle.step(self.core.queue, .{ .begin = .{ .key = self.core.key, .before = null } }).state;
    _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
    try std.testing.expect(self.facts().queueView(null, true).held);
    try std.testing.expectEqualStrings("next draft", self.message().?.text);
    self.core.progress.state = .rejected;
    _ = try self.send(.discard);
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
        var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
        self.core.queue = queue_lifecycle.step(self.core.queue, .{ .begin = .{ .key = key, .before = null } }).state;
        self.holdAccepted(ticket, key, try .from("/canonical-store"));
        _ = input.append("next draft");
        defer _ = self.send(.dispose) catch unreachable;
        try std.testing.expectEqualStrings("/canonical-store", self.facts().probe.?.store.slice());
        try std.testing.expect(!((self.send(.{ .settle = .{ .probe = .{ .store = .{}, .key = @splat('X') }, .verdict = case.verdict } }) catch unreachable).settled));
        try std.testing.expect(self.facts().message_settled);
        try std.testing.expect(((self.send(.{ .settle = .{ .probe = .{ .store = .{}, .key = key }, .verdict = case.verdict } }) catch unreachable).settled));
        const released = case.verdict == .taken or case.verdict == .stopped;
        try std.testing.expectEqual(!released, self.facts().message_settled);
        try std.testing.expectEqual(released, !((self.send(.{ .settle = .{ .probe = .{ .store = .{}, .key = key }, .verdict = case.verdict } }) catch unreachable).settled));
        try std.testing.expectEqualStrings("next draft", input.composition().bytes);
    }
    var input: Input = undefined;
    input.init();
    defer input.deinit();
    var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" } } };
    self.holdAccepted(input.submitText("no receipt Store"), key, .{});
    defer _ = self.send(.dispose) catch unreachable;
    try std.testing.expect(self.facts().probe == null);
}

test "uncertain canonical observation hides only the echo and retains original recovery" {
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("same text");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .intent = .{ .message = ticket }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .unconfirmed, .publication = .published } } };
    self.core.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    _ = self.send(.{ .observe = .{ .applied = @splat('B') } }) catch unreachable;
    try std.testing.expect(self.facts().queueView(null, true).held);
    _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
    try std.testing.expect(!self.facts().queueView(null, true).held);
    try std.testing.expectEqual(State.unconfirmed, self.facts().view.?.state);
    try std.testing.expectEqualStrings("same text", try input.message(ticket));
    _ = try self.send(.{ .recover = null });
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.core.retry.?);
    try std.testing.expect(self.facts().recovery == .saved);
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 9, .digest = protocol.contentDigest("same text") } }, .answer = .{ .replayed = true, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = self.joined({});
    try std.testing.expect(end.accepted.confirmed);
    try std.testing.expect(self.core.intent == null and !self.facts().message_settled);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    try std.testing.expect(self.core.retry == null);
}

test "accepted reason presentation loan never delays or borrows the denial authority" {
    const Worker = struct {
        fn done(_: *anyopaque, _: *Task) !void {}
    };
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("reason");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .intent = .{ .message_then_deny = .{ .ticket = ticket, .action = 19 } }, .key = @splat('A'), .retain_message = true, .progress = .{ .state = .submitting } } };
    self.core.queue = queue_lifecycle.step(.{}, .{ .begin = .{ .key = @splat('A'), .before = null } }).state;
    self.reply = .{ .status = 200, .context = .{ .kind = .message }, .target = .{ .message = .{ .bytes = 6, .digest = protocol.contentDigest("reason") } }, .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } } };
    const end = self.joined({});
    try std.testing.expectEqual(@as(?u64, 19), end.accepted.denies);
    try std.testing.expect(self.core.intent == null and self.facts().message_settled);
    self.core.intent = .{ .decision = .{ .action = 19, .choice = .deny } };
    self.core.key = @splat('B');
    self.core.progress.state = .submitting;
    self.reply = .{ .status = 200, .context = .{ .kind = .permission_decision }, .target = .{ .permission_decision = .{ .action = 19, .decision = .deny } }, .answer = .{ .replayed = false, .result = .{ .accepted = .permission_decision } } };
    try self.task.start(self.io, &self, Worker.done);
    try std.testing.expectEqual(@as([36]u8, @splat('A')), self.facts().message_key.?);
    try std.testing.expectEqualStrings("reason", self.message().?.text);
    _ = self.send(.{ .observe = .{ .applied = @splat('A') } }) catch unreachable;
    try std.testing.expect(!self.facts().message_settled);
    try std.testing.expect(self.task.thread != null and self.core.intent.? == .decision);
    try std.testing.expectError(error.NoSubmission, input.message(ticket));
    const decision = self.join();
    try std.testing.expectEqual(Kind.decision, decision.accepted.kind);
    try std.testing.expect(self.core.intent == null and self.message() == null);
    try std.testing.expectEqual(@as([36]u8, @splat('B')), self.core.accepted.?.key);
    _ = self.send(.dispose) catch unreachable;
}

test "leaving disposes accepted presentation custody without changing current original" {
    var input: Input = undefined;
    input.init();
    const ticket = input.submitText("accepted reason");
    var self: Self = .{ .io = std.testing.io, .store = "unused", .directory = "unused", .input = &input, .environment = .empty, .core = .{ .destination = .{ .existing = "k7m2qx" }, .intent = .{ .decision = .{ .action = 19, .choice = .deny } }, .key = @splat('B'), .settled_message = .{ .ticket = ticket, .key = @splat('A') }, .progress = .{ .state = .unconfirmed, .publication = .published } } };
    _ = self.send(.dispose) catch unreachable;
    _ = self.send(.dispose) catch unreachable;
    try std.testing.expect(input.submitted == null);
    try std.testing.expectEqual(Kind.decision, self.facts().view.?.kind);
    try std.testing.expectEqual(@as([36]u8, @splat('B')), self.facts().recovery.saved.original.key);
}
