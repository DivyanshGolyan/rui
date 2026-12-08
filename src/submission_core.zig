//! The chat screen's send of a message or decision: where it goes, what it carries, how far it got and what the
//! Host made of it. SessionSubmission runs the send's I/O over this state. `Loan` is the draft's claim on the text
//! being sent; the core carries it and never looks inside.
const std = @import("std");
const original_state = @import("submission_state.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const protocol = @import("protocol.zig");
const session_id = @import("session_id.zig");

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
                .first_message => |first| first.ticket,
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
        };

        /// The chat reference the send writes to: empty until a first send creates one.
        pub fn reference(self: *const Self) []const u8 {
            return switch (self.destination) {
                .existing => |session| session,
                .prospective => "",
                .created => |*session| session,
            };
        }

        pub fn recovery(self: *const Self) original_state.Recovery {
            const original: ?original_state.Original = if (self.intent) |intent| .{ .kind = intent.kind(), .state = self.progress.state, .publication = self.progress.publication, .key = self.key } else null;
            return original_state.recovery(original, self.accepted);
        }

        pub fn facts(self: *const Self, running: bool) Facts {
            const intent_loan = if (self.intent) |intent| intent.ticket() else null;
            const message_key: ?[36]u8 = if (intent_loan != null) self.key else if (self.settled_message) |settled| settled.key else null;
            const retryable = self.intent != null and original_state.retries(self.progress.state);
            return .{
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
            };
        }

        pub fn queueView(self: *const Self, queue: ?queue_lifecycle.Queue, at_latest: bool) queue_lifecycle.Presentation {
            return queue_lifecycle.view(self.queue, queue, self.held() != null, at_latest);
        }

        pub const Event = union(enum) {
            /// `/recover`, optionally naming the key it expects: arms a retry when the send may be retried.
            recover: ?[]const u8,
            observe: queue_lifecycle.Event,
            /// What the Host said of a settled message, by key.
            settle: struct { key: [36]u8, verdict: Verdict },
            /// Drop the settled message's loan.
            dispose,
            /// Drop a send the Host rejected, or one never sent.
            discard,
            /// Stop arming retries; the shell also stops the worker.
            quiesce,
            /// The send is over: its intent and error go, and the shell closes its capture.
            retire,
        };

        /// What the shell does after a step: give the draft loan back, close the capture, and what the queue saw.
        pub const Effect = struct {
            release: ?Loan = null,
            retired: bool = false,
            await_adoption: bool = false,
            stopped: bool = false,
            /// A `settle` named the settled message.
            settled: bool = false,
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
                .settle => |answer| {
                    const settled = self.settled_message orelse return .{};
                    if (!std.mem.eql(u8, &settled.key, &answer.key)) return .{};
                    var effect: Effect = switch (answer.verdict) {
                        .taken => self.observe(.{ .applied = answer.key }),
                        .stopped => self.observe(.{ .excluded = answer.key }),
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
            }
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
/// What the Host said of a settled message it was asked about.
pub const Verdict = enum { taken, queued, stopped, unverified, elsewhere };
/// Where to look for a settled message the Host already accepted: its Store and key.
pub const Probe = struct { store: protocol.Bounded(protocol.max_store_bytes), key: [36]u8 };

test "an intent names its kind and the draft loan it carries" {
    const Test = Intent(u64);
    try std.testing.expectEqual(original_state.Kind.message, (Test{ .message = 4 }).kind());
    try std.testing.expectEqual(@as(?u64, 4), (Test{ .message_then_deny = .{ .ticket = 4, .action = 9 } }).ticket());
    try std.testing.expectEqual(original_state.Kind.session_retry, (Test{ .session_retry = 1 }).kind());
    try std.testing.expectEqual(@as(?u64, null), (Test{ .session_retry = 1 }).ticket());
}

test "a send's facts follow its intent, progress and settled message" {
    var core: Core(u64) = .{ .destination = .prospective };
    try std.testing.expectEqualStrings("", core.reference());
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
    try std.testing.expectEqual(@as(usize, 6), core.reference().len);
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
    try std.testing.expect(!(try core.step(.{ .settle = .{ .key = @splat('X'), .verdict = .taken } }, false)).settled);
    try std.testing.expect((try core.step(.{ .settle = .{ .key = @splat('S'), .verdict = .queued } }, false)).settled);
    try std.testing.expectEqual(@as(?u64, 5), (try core.step(.dispose, false)).release);
    try std.testing.expect(core.settled_message == null);
    try std.testing.expectEqual(@as(?u64, null), (try core.step(.dispose, false)).release);
}
