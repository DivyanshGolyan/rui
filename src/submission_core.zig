//! The chat screen's send of a message or decision: where it goes, what it carries, how far it got and what the
//! Host made of it. SessionSubmission runs the send's I/O over this state. `Loan` is the draft's claim on the text
//! being sent; the core carries it and never looks inside.
const std = @import("std");
const original_state = @import("submission_state.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const protocol = @import("protocol.zig");
const session_id = @import("session_id.zig");
const mutation_answer = @import("mutation_answer.zig");

pub const FirstCreation = @import("chat_creation.zig").FirstCreation;

/// The chat a send goes to: one the screen opened, the first chat this send creates, or the chat it created.
pub const Destination = union(enum) { existing: []const u8, prospective, created: [session_id.bytes]u8 };

pub fn Intent(comptime Loan: type) type {
    return union(enum) {
        session_retry: u64,
        message: Loan,
        first_message: struct { ticket: Loan, creation: FirstCreation },
        message_then_deny: struct { ticket: Loan, action: u64 },
        decision: @import("session_consent.zig").Decision,

        /// The send that creates a chat from its draft, under the defaults revision it saw.
        pub fn first(loan: Loan, draft: FirstCreation, defaults_revision: ?u64) @This() {
            return .{ .first_message = .{ .ticket = loan, .creation = draft.under(defaults_revision) } };
        }

        pub fn kind(self: @This()) original_state.Kind {
            return switch (self) {
                .message, .first_message, .message_then_deny => .message,
                .decision => .decision,
                .session_retry => .session_retry,
            };
        }

        pub fn ticket(self: @This()) ?Loan {
            return switch (self) {
                .message => |message| message,
                .first_message => |opening| opening.ticket,
                .message_then_deny => |reason| reason.ticket,
                .decision, .session_retry => null,
            };
        }
    };
}

pub fn Core(comptime Loan: type) type {
    return struct {
        destination: Destination,
        intent: ?Intent(Loan) = null,
        progress: original_state.Progress = .{},
        key: [36]u8 = @splat(0),
        last_error: ?anyerror = null,
        accepted: ?original_state.Accepted = null,
        retry: ?[36]u8 = null,
        retain_message: bool = false,
        queue: queue_lifecycle.State = .{},
        settled_message: ?struct { ticket: Loan, key: [36]u8, store: protocol.Bounded(protocol.max_store_bytes) = .{} } = null,

        const Self = @This();

        /// What the send shows and holds right now; `running` says the send worker is still out.
        pub const Facts = struct {
            /// A submission or resend still runs.
            running: bool,
            /// The send's capture reached the Host and no worker is out.
            published: bool,
            view: ?View,
            /// The send failed in a way `/recover` may retry, under `key`.
            retryable: bool,
            /// A plain message whose acceptance is unknown and no worker is out: shown as an unconfirmed send.
            unconfirmed: bool,
            /// The draft loan still held for this send, while one is.
            held: ?Loan,
            message_key: ?[36]u8,
            last_key: ?[36]u8,
            /// The admission number the Host gave the held message, once the queue saw it.
            admission: ?u64,
            probe: ?Probe,
            message_settled: bool,
            /// The chat reference the send writes to: empty until a first send creates one.
            reference: []const u8,
            recovery: original_state.Recovery,
            /// What the send knows of the queue, for `queueView`.
            queue: queue_lifecycle.State,

            /// How the queue line shows this send beside the Host's queue.
            pub fn queueView(self: Facts, queue: ?queue_lifecycle.Queue, at_latest: bool) queue_lifecycle.Presentation {
                return queue_lifecycle.view(self.queue, queue, self.held != null, at_latest);
            }
        };

        fn reference(self: *const Self) []const u8 {
            return switch (self.destination) {
                .existing => |session| session,
                .prospective => "",
                .created => |*session| session,
            };
        }

        fn recovery(self: *const Self) original_state.Recovery {
            const original: ?original_state.Original = if (self.intent) |intent| .{ .kind = intent.kind(), .state = self.progress.state, .publication = self.progress.publication, .key = self.key } else null;
            return original_state.recovery(original, self.accepted);
        }

        pub fn facts(self: *const Self, running: bool) Facts {
            const intent_loan = if (self.intent) |intent| intent.ticket() else null;
            const message_key: ?[36]u8 = if (intent_loan != null) self.key else if (self.settled_message) |settled| settled.key else null;
            const retryable = self.intent != null and original_state.retries(self.progress.state);
            return .{
                .running = running,
                .published = !running and self.progress.publication == .published,
                .view = if (self.intent) |intent| .{ .kind = intent.kind(), .state = self.progress.state, .key = self.key, .last_error = self.last_error } else null,
                .retryable = retryable,
                .unconfirmed = retryable and original_state.retriesAsMessage(self.progress.state, self.intent.? == .message, running),
                .held = self.held(),
                .message_key = message_key,
                .last_key = queue_lifecycle.lastKey(self.queue),
                .admission = admission: {
                    const key = message_key orelse break :admission null;
                    const message = self.queue.message orelse break :admission null;
                    break :admission if (std.mem.eql(u8, &key, &message.key)) message.admission else null;
                },
                .probe = probe: {
                    const settled = self.settled_message orelse break :probe null;
                    break :probe if (settled.store.len == 0) null else .{ .store = settled.store, .key = settled.key };
                },
                .message_settled = self.settled_message != null,
                .reference = self.reference(),
                .recovery = self.recovery(),
                .queue = self.queue,
            };
        }

        pub const Event = union(enum) {
            /// `/recover`, optionally naming the key it expects: arms a retry when the send may be retried.
            recover: ?[]const u8,
            observe: queue_lifecycle.Event,
            settle: Settle,
            /// Drop the settled message's loan.
            dispose,
            /// Drop a send the Host rejected, or one never sent.
            discard,
            /// Stop arming retries; the shell also stops the worker.
            quiesce,
            /// The send is over: its intent and error go, and the shell closes its capture.
            retire,
            /// A new send starts; `before` is the queue it was typed after.
            begin: struct { intent: Intent(Loan), before: ?queue_lifecycle.Queue },
            reserved: [36]u8,
            /// The shell started the send worker.
            launched,
            /// Starting failed: a first chat's draft goes back.
            abandon,
            joined: Joined,
        };

        /// What the shell does after a step: give the draft loan back, close the capture, and what the queue saw.
        pub const Effect = struct {
            release: ?Loan = null,
            retired: bool = false,
            await_adoption: bool = false,
            stopped: bool = false,
            /// A `settle` named the settled message.
            settled: bool = false,
            /// Put this loan's text back in the draft (a first chat that was not created).
            restore: ?Loan = null,
            /// How a `joined` send ended.
            end: End = .absent,
        };

        /// Applies `event`; `running` says the send worker is out.
        pub fn step(self: *Self, event: Event, running: bool) error{ OriginalBindingMismatch, SubmissionUnresolved }!Effect {
            switch (event) {
                .recover => |requested| {
                    if (self.intent == null) return .{};
                    if (requested) |key| if (!std.mem.eql(u8, key, &self.key)) return error.OriginalBindingMismatch;
                    self.retry = if (self.facts(running).retryable) self.key else null;
                    return .{};
                },
                .observe => |queue_event| return self.observe(queue_event),
                .settle => |asked| {
                    const settled = self.settled_message orelse return .{};
                    if (!std.mem.eql(u8, &settled.key, &asked.probe.key)) return .{};
                    var effect: Effect = switch (asked.verdict) {
                        .taken => self.observe(.{ .applied = asked.probe.key }),
                        .stopped => self.observe(.{ .excluded = asked.probe.key }),
                        .queued, .unverified, .elsewhere => .{},
                    };
                    effect.settled = true;
                    return effect;
                },
                .dispose => {
                    const settled = self.settled_message orelse return .{};
                    self.settled_message = null;
                    return .{ .release = settled.ticket };
                },
                .discard => {
                    const intent = self.intent orelse return .{};
                    if (!original_state.discardable(self.progress.state, running)) return error.SubmissionUnresolved;
                    if (intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .discard = self.key }).state;
                    var effect = self.retire();
                    effect.release = intent.ticket();
                    return effect;
                },
                .quiesce => {
                    self.retry = null;
                    return .{};
                },
                .retire => return self.retire(),
                .begin => |start| {
                    std.debug.assert(self.intent == null and !running);
                    std.debug.assert(start.intent.ticket() == null or self.settled_message == null);
                    std.debug.assert((start.intent == .first_message) == (self.destination == .prospective));
                    self.intent = start.intent;
                    self.progress.update(.begin);
                    self.key = @splat(0);
                    if (start.intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .begin = .{ .key = self.key, .before = start.before } }).state;
                    return .{};
                },
                .reserved => |key| {
                    self.key = key;
                    if (self.intent.?.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .reserved = .{ .before = @splat(0), .key = self.key } }).state;
                    return .{};
                },
                .launched => {
                    self.progress.update(.launched);
                    return .{};
                },
                .abandon => return if (self.intent.? == .first_message) self.restoreFirst() else .{},
                .joined => |joined| {
                    const answered = joined.result catch |err| return self.fail(err, joined.sealed);
                    return self.answer(answered) catch |err| self.fail(err, joined.sealed);
                },
            }
        }

        fn fail(self: *Self, err: anyerror, sealed: bool) Effect {
            if (self.intent.? == .first_message and !sealed) {
                var effect = self.restoreFirst();
                effect.end = .{ .failed = .{ .err = err, .first_not_sent = true } };
                return effect;
            }
            self.last_error = err;
            self.progress.update(.failed);
            return .{ .end = .{ .failed = .{ .err = err } } };
        }

        fn answer(self: *Self, answered: Answered) !Effect {
            const reply = answered.answer;
            self.last_error = null;
            const intent = self.intent.?;
            const kind = intent.kind();
            if (reply.result == .accepted) {
                const created: ?Created = if (intent == .first_message) blk: {
                    const message = reply.result.accepted.message;
                    const configuration = message.configuration orelse return error.RequestBindingMismatch;
                    const expected = intent.first_message.creation.route;
                    if (!configuration.connection.eql(expected.connection) or !configuration.model.eql(expected.model.slice())) return error.RequestBindingMismatch;
                    if (!session_id.valid(answered.session)) return error.RequestBindingMismatch;
                    break :blk .{ .reference = answered.session[0..session_id.bytes].*, .store = answered.store, .defaults_revision = intent.first_message.creation.defaults_revision, .route = .{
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
                const admission: ?u64 = switch (reply.result.accepted) {
                    .message => |message| message.admission,
                    else => null,
                };
                const denies: ?u64 = if (intent == .message_then_deny) intent.message_then_deny.action else null;
                if (intent.ticket() != null) self.queue = queue_lifecycle.step(self.queue, .{ .receipt = .{ .key = self.key, .admission = admission } }).state;
                var effect: Effect = if (self.retain_message and intent.ticket() != null and !queue_lifecycle.accounted(self.queue, self.key)) hold: {
                    self.settled_message = .{ .ticket = intent.ticket().?, .key = self.key, .store = answered.store };
                    break :hold self.retire();
                } else release: {
                    var released = self.retire();
                    released.release = intent.ticket();
                    break :release released;
                };
                effect.end = .{ .accepted = .{ .kind = kind, .confirmed = confirmed, .admission = admission, .denies = denies, .created = created } };
                return effect;
            }
            self.progress.update(.rejected);
            var code: protocol.Bounded(protocol.max_code_bytes) = .{};
            if (reply.result == .rejected) code = reply.result.rejected else try code.set("request conflict");
            const first_key = if (intent == .first_message) self.key else null;
            var effect: Effect = if (first_key != null) self.restoreFirst() else .{};
            effect.end = .{ .rejected = .{ .kind = kind, .code = code, .first_key = first_key } };
            return effect;
        }

        fn restoreFirst(self: *Self) Effect {
            const loan = self.intent.?.first_message.ticket;
            self.queue = queue_lifecycle.step(self.queue, .{ .discard = self.key }).state;
            var effect = self.retire();
            effect.restore = loan;
            return effect;
        }

        fn observe(self: *Self, event: queue_lifecycle.Event) Effect {
            const message_key = self.facts(false).message_key;
            const next = queue_lifecycle.step(self.queue, event);
            self.queue = next.state;
            var release: ?Loan = null;
            if (next.accounted) if (self.settled_message) |settled| {
                if (self.queue.message) |message| if (std.mem.eql(u8, &message.key, &settled.key)) {
                    release = settled.ticket;
                    self.settled_message = null;
                };
            };
            const stopped = next.stopped and message_key != null and self.queue.message != null and std.mem.eql(u8, &message_key.?, &self.queue.message.?.key);
            return .{ .release = release, .await_adoption = next.await_adoption, .stopped = stopped };
        }

        fn retire(self: *Self) Effect {
            self.intent = null;
            self.progress.update(.retired);
            self.last_error = null;
            self.retry = null;
            return .{ .retired = true };
        }

        fn held(self: *const Self) ?Loan {
            const loan = if (self.intent) |intent| intent.ticket() else null;
            return loan orelse if (self.settled_message) |settled| settled.ticket else null;
        }
    };
}

pub const View = struct { kind: original_state.Kind, state: original_state.State, key: [36]u8, last_error: ?anyerror };
pub const Created = struct {
    reference: [session_id.bytes]u8,
    store: protocol.Bounded(protocol.max_store_bytes),
    route: @import("chat_choice.zig").Choice,
    defaults_revision: ?u64 = null,
};

/// How a joined send ended, for the chat screen to report.
pub const End = union(enum) {
    absent,
    accepted: struct { kind: original_state.Kind, confirmed: bool, admission: ?u64 = null, denies: ?u64 = null, created: ?Created = null },
    rejected: struct { kind: original_state.Kind, code: protocol.Bounded(protocol.max_code_bytes), first_key: ?[36]u8 = null },
    failed: struct { err: anyerror, first_not_sent: bool = false },

    pub fn failure(self: End) ?anyerror {
        return if (self == .failed) self.failed.err else null;
    }
};

/// The Host's answer to a send, with the chat and Store it named.
pub const Answered = struct { answer: mutation_answer.Answer, session: []const u8, store: protocol.Bounded(protocol.max_store_bytes) };

/// What the shell saw when the send worker ended. `sealed` says a first chat's capture was sealed, so the chat may exist.
pub const Joined = struct { result: anyerror!Answered, sealed: bool };

/// What the Host said of a settled message it was asked about.
/// What the Host said of the settled message the probe asked about.
pub const Settle = struct { probe: Probe, verdict: Verdict };

/// What the chat screen may ask of a send between its begin and its join.
pub const Request = union(enum) {
    recover: ?[]const u8,
    observe: queue_lifecycle.Event,
    settle: Settle,
    dispose,
    discard,
    /// Disarms a retry and asks the worker to stop, before an upgrade.
    quiesce,
    /// Asks the worker to stop; the send ends at the next join.
    cancel,
};

pub const Verdict = enum { taken, queued, stopped, unverified, elsewhere };
/// Where to look for a settled message the Host already accepted: its Store and key.
pub const Probe = struct { store: protocol.Bounded(protocol.max_store_bytes), key: [36]u8 };

test "an intent names its kind and the draft loan it carries" {
    const Test = Intent(u64);
    try std.testing.expectEqual(original_state.Kind.message, (Test{ .message = 4 }).kind());
    try std.testing.expectEqual(@as(?u64, 4), (Test{ .message_then_deny = .{ .ticket = 4, .action = 9 } }).ticket());
    try std.testing.expectEqual(original_state.Kind.session_retry, (Test{ .session_retry = 1 }).kind());
    try std.testing.expectEqual(@as(?u64, null), (Test{ .session_retry = 1 }).ticket());
    const draft: FirstCreation = .{ .route = .{ .connection = @import("connection.zig").Name.parse("codex").?, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
    const first = Test.first(6, draft, 12);
    try std.testing.expectEqual(@as(?u64, 6), first.ticket());
    try std.testing.expectEqual(@as(?u64, 12), first.first_message.creation.defaults_revision);
}

test "a send's facts follow its intent, progress and settled message" {
    var core: Core(u64) = .{ .destination = .prospective };
    try std.testing.expectEqualStrings("", core.facts(false).reference);
    var facts = core.facts(false);
    try std.testing.expect(facts.view == null and !facts.retryable and facts.held == null and facts.message_key == null and facts.probe == null);
    core.intent = .{ .message = 7 };
    core.key = @splat('K');
    core.progress.state = .unconfirmed;
    facts = core.facts(false);
    try std.testing.expectEqual(@as(?u64, 7), facts.held);
    try std.testing.expectEqual(@as(?[36]u8, core.key), facts.message_key);
    try std.testing.expect(facts.retryable and facts.unconfirmed);
    try std.testing.expect(!core.facts(true).unconfirmed);
    core.intent = null;
    core.settled_message = .{ .ticket = 8, .key = @splat('S') };
    facts = core.facts(false);
    try std.testing.expectEqual(@as(?u64, 8), facts.held);
    try std.testing.expectEqual(@as(?[36]u8, @splat('S')), facts.message_key);
    try std.testing.expect(facts.message_settled and facts.probe == null and facts.view == null);
    try core.settled_message.?.store.set("store");
    try std.testing.expectEqualStrings("store", core.facts(false).probe.?.store.slice());
    core.destination = .{ .created = @splat('c') };
    try std.testing.expectEqual(@as(usize, 6), core.facts(false).reference.len);
}

test "a send's steps arm retries by key, discard only what may go, and hand back the draft loan" {
    var core: Core(u64) = .{ .destination = .prospective, .intent = .{ .message = 3 }, .key = @splat('K') };
    core.progress.state = .unconfirmed;
    try std.testing.expectError(error.OriginalBindingMismatch, core.step(.{ .recover = "other" }, false));
    _ = try core.step(.{ .recover = null }, false);
    try std.testing.expectEqual(@as(?[36]u8, core.key), core.retry);
    _ = try core.step(.quiesce, false);
    try std.testing.expectEqual(@as(?[36]u8, null), core.retry);
    try std.testing.expectError(error.SubmissionUnresolved, core.step(.discard, false));
    core.progress.state = .rejected;
    _ = try core.step(.{ .recover = null }, false);
    try std.testing.expectEqual(@as(?[36]u8, null), core.retry);
    try std.testing.expectError(error.SubmissionUnresolved, core.step(.discard, true));
    try std.testing.expect(core.intent != null);
    const discarded = try core.step(.discard, false);
    try std.testing.expectEqual(@as(?u64, 3), discarded.release);
    try std.testing.expect(discarded.retired and core.intent == null and core.retry == null);
    try std.testing.expectEqual(Core(u64).Effect{}, try core.step(.discard, false));

    core.settled_message = .{ .ticket = 5, .key = @splat('S') };
    try std.testing.expect(!(try core.step(.{ .settle = .{ .probe = .{ .store = .{}, .key = @splat('X') }, .verdict = .taken } }, false)).settled);
    try std.testing.expect((try core.step(.{ .settle = .{ .probe = .{ .store = .{}, .key = @splat('S') }, .verdict = .queued } }, false)).settled);
    try std.testing.expectEqual(@as(?u64, 5), (try core.step(.dispose, false)).release);
    try std.testing.expect(core.settled_message == null);
    try std.testing.expectEqual(@as(?u64, null), (try core.step(.dispose, false)).release);
}

test "a joined send ends accepted, held, rejected or failed, and hands back the loan only when it is done with it" {
    const Test = Core(u64);
    const accepted: Answered = .{ .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 37 } } } }, .session = "", .store = .{} };
    for ([_]bool{ false, true }) |retain| {
        var core: Test = .{ .destination = .{ .existing = "k7m2qx" }, .retain_message = retain };
        _ = try core.step(.{ .begin = .{ .intent = .{ .message = 4 }, .before = null } }, false);
        _ = try core.step(.{ .reserved = @splat('R') }, false);
        try std.testing.expectEqual(@as([36]u8, @splat('R')), core.key);
        try std.testing.expectEqual(@as([36]u8, @splat('R')), core.queue.message.?.key);
        _ = try core.step(.launched, false);
        const effect = try core.step(.{ .joined = .{ .result = accepted, .sealed = true } }, false);
        try std.testing.expectEqual(@as(?u64, 37), effect.end.accepted.admission);
        try std.testing.expect(effect.retired and core.intent == null);
        try std.testing.expectEqual(@as(?u64, if (retain) null else 4), effect.release);
        try std.testing.expectEqual(retain, core.facts(false).message_settled);
    }
    var core: Test = .{ .destination = .{ .existing = "k7m2qx" } };
    _ = try core.step(.{ .begin = .{ .intent = .{ .message = 5 }, .before = null } }, false);
    const rejected = try core.step(.{ .joined = .{ .result = .{ .answer = .{ .replayed = false, .result = .{ .rejected = .{} } }, .session = "", .store = .{} }, .sealed = true } }, false);
    try std.testing.expect(rejected.end == .rejected and rejected.release == null and !rejected.retired);
    try std.testing.expectEqual(original_state.State.rejected, core.progress.state);
    _ = try core.step(.discard, false);
    _ = try core.step(.{ .begin = .{ .intent = .{ .message = 6 }, .before = null } }, false);
    const failed = try core.step(.{ .joined = .{ .result = error.ConnectionResetByPeer, .sealed = false } }, false);
    try std.testing.expectEqual(@as(anyerror, error.ConnectionResetByPeer), failed.end.failed.err);
    try std.testing.expect(!failed.end.failed.first_not_sent and failed.release == null);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionResetByPeer), core.last_error);

    const creation: FirstCreation = .{ .route = .{ .connection = @import("connection.zig").Name.parse("codex").?, .model = .{} }, .workspace = .{}, .preferences = .{ .reasoning_effort = .low } };
    for ([_]bool{ false, true }) |sealed| {
        var first: Test = .{ .destination = .prospective };
        _ = try first.step(.{ .begin = .{ .intent = .{ .first_message = .{ .ticket = 8, .creation = creation } }, .before = null } }, false);
        const ended = try first.step(.{ .joined = .{ .result = error.ConnectionResetByPeer, .sealed = sealed } }, false);
        try std.testing.expectEqual(!sealed, ended.end.failed.first_not_sent);
        try std.testing.expectEqual(@as(?u64, if (sealed) null else 8), ended.restore);
        try std.testing.expectEqual(sealed, first.intent != null);
    }
}
