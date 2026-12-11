const std = @import("std");
const original_state = @import("submission_state.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const protocol = @import("protocol.zig");
const session_id = @import("session_id.zig");
const mutation_answer = @import("mutation_answer.zig");

pub const FirstCreation = @import("chat_creation.zig").FirstCreation;

pub const Destination = union(enum) { existing: []const u8, prospective, created: [session_id.bytes]u8 };

pub fn Intent(comptime Loan: type) type {
    return union(enum) {
        session_retry: u64,
        message: Loan,
        first_message: struct { ticket: Loan, creation: FirstCreation },
        message_then_deny: struct { ticket: Loan, action: u64 },
        decision: @import("session_consent.zig").Decision,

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
        accepted_loan: ?Loan = null,

        const Self = @This();

        pub const Facts = struct {
            running: bool,
            published: bool,
            view: ?View,
            retryable: bool,
            unconfirmed: bool,
            held: ?Loan,
            message_key: ?[36]u8,
            last_key: ?[36]u8,
            admission: ?u64,
            message_settled: bool,
            reference: []const u8,
            recovery: original_state.Recovery,
            queue: queue_lifecycle.State,

            pub fn queueView(self: Facts, queue: ?queue_lifecycle.Queue, at_latest: bool) queue_lifecycle.Presentation {
                return queue_lifecycle.view(self.queue, queue, self.held != null, at_latest);
            }

            pub fn retainedPreview(self: Facts) ?@import("queued_line.zig").Line {
                const message = self.queue.message orelse return null;
                return message.preview;
            }

            pub fn pendingNote(self: Facts) bool {
                const key = self.message_key orelse return false;
                const message = self.queue.message orelse return false;
                if (message.phase == .terminal) return false;
                const watched = message.watched orelse return false;
                return std.mem.eql(u8, &message.key, &key) and watched.state == .queued;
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
            const message_key: ?[36]u8 = if (intent_loan != null) self.key else if (self.accepted_loan != null) queue_lifecycle.lastKey(self.queue) else null;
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
                    break :admission if (std.mem.eql(u8, &key, &message.key)) message.admission orelse if (message.watched) |watched| watched.admission else null else null;
                },
                .message_settled = self.accepted_loan != null,
                .reference = self.reference(),
                .recovery = self.recovery(),
                .queue = self.queue,
            };
        }

        pub const Event = union(enum) {
            recover: ?[]const u8,
            observe: queue_lifecycle.Event,
            settle: Settle,
            dispose,
            discard,
            quiesce,
            retire,
            begin: struct { intent: Intent(Loan), before: ?queue_lifecycle.Queue },
            reserved: [36]u8,
            launched,
            abandon,
            joined: Joined,
        };

        pub const Effect = struct {
            release: ?Loan = null,
            retired: bool = false,
            stopped: bool = false,
            settled: bool = false,
            restore: ?Loan = null,
            end: End = .absent,
        };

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
                    const live = self.queue.openingProbe() orelse return .{};
                    if (!std.mem.eql(u8, &live.key, &asked.probe.key) or !live.store.eql(asked.probe.store.slice())) return .{};
                    var effect: Effect = switch (asked.verdict) {
                        .taken => self.observe(.{ .applied = asked.probe.key }),
                        .stopped => self.observe(.{ .excluded = asked.probe.key }),
                        .queued, .unverified, .elsewhere => .{},
                    };
                    effect.settled = true;
                    return effect;
                },
                .dispose => {
                    const loan = self.accepted_loan;
                    self.accepted_loan = null;
                    if (self.queue.message) |*message| message.store = .{};
                    return .{ .release = loan };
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
                    std.debug.assert(start.intent.ticket() == null or self.accepted_loan == null);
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
                var effect = self.retire();
                if (intent.ticket()) |loan| {
                    self.queue = queue_lifecycle.step(self.queue, .{ .receipt = .{ .key = self.key, .admission = admission, .store = if (self.retain_message) answered.store else .{} } }).state;
                    if (self.retain_message and !queue_lifecycle.accounted(self.queue, self.key)) {
                        self.accepted_loan = loan;
                    } else effect.release = loan;
                }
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
            const next = queue_lifecycle.step(self.queue, event);
            self.queue = next.state;
            const release = if (next.accounted) self.accepted_loan else null;
            if (next.accounted) self.accepted_loan = null;
            return .{ .release = release, .stopped = next.stopped };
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
            return loan orelse self.accepted_loan;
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

pub const End = union(enum) {
    absent,
    accepted: struct { kind: original_state.Kind, confirmed: bool, admission: ?u64 = null, denies: ?u64 = null, created: ?Created = null },
    rejected: struct { kind: original_state.Kind, code: protocol.Bounded(protocol.max_code_bytes), first_key: ?[36]u8 = null },
    failed: struct { err: anyerror, first_not_sent: bool = false },

    pub fn failure(self: End) ?anyerror {
        return if (self == .failed) self.failed.err else null;
    }
};

pub const Answered = struct { answer: mutation_answer.Answer, session: []const u8, store: protocol.Bounded(protocol.max_store_bytes) };

pub const Joined = struct { result: anyerror!Answered, sealed: bool };

pub const Settle = struct { probe: Probe, verdict: Verdict };

pub const Request = union(enum) {
    recover: ?[]const u8,
    observe: queue_lifecycle.Event,
    settle: Settle,
    dispose,
    discard,
    quiesce,
    cancel,
};

pub const Verdict = enum { taken, queued, stopped, unverified, elsewhere };
pub const Probe = queue_lifecycle.Probe;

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
    try std.testing.expect(facts.view == null and !facts.retryable and facts.held == null and facts.message_key == null and facts.queue.openingProbe() == null);
    core.intent = .{ .message = 7 };
    core.key = @splat('K');
    core.progress.state = .unconfirmed;
    facts = core.facts(false);
    try std.testing.expectEqual(@as(?u64, 7), facts.held);
    try std.testing.expectEqual(@as(?[36]u8, core.key), facts.message_key);
    try std.testing.expect(facts.retryable and facts.unconfirmed);
    try std.testing.expect(!core.facts(true).unconfirmed);
    core.intent = null;
    core.accepted_loan = 8;
    core.queue.message = .{ .key = @splat('S'), .before_newest = null };
    facts = core.facts(false);
    try std.testing.expectEqual(@as(?u64, 8), facts.held);
    try std.testing.expectEqual(@as(?[36]u8, @splat('S')), facts.message_key);
    try std.testing.expect(facts.message_settled and facts.queue.openingProbe() == null and facts.view == null);
    try core.queue.message.?.store.set("store");
    try std.testing.expectEqualStrings("store", core.facts(false).queue.openingProbe().?.store.slice());
    core.destination = .{ .created = @splat('c') };
    try std.testing.expectEqual(@as(usize, 6), core.facts(false).reference.len);
}

test "the edge owes the pending note only while the feed has not attached the message" {
    const key: [36]u8 = @splat('K');
    const queued: queue_lifecycle.WatchedAdmission = .{ .key = key, .admission = 7, .position = 20, .state = .queued, .end = 40 };
    const Case = struct { key: [36]u8 = key, phase: queue_lifecycle.Phase, watched: ?queue_lifecycle.WatchedAdmission, want: bool };
    const cases = [_]Case{
        .{ .phase = .local, .watched = queued, .want = true },
        .{ .phase = .represented, .watched = queued, .want = true },
        .{ .phase = .terminal, .watched = queued, .want = false },
        .{ .phase = .local, .watched = null, .want = false },
        .{ .phase = .local, .watched = .{ .key = key, .admission = 7, .position = 20, .state = .applied, .end = 41 }, .want = false },
        .{ .key = @splat('X'), .phase = .local, .watched = queued, .want = false },
    };
    for (cases) |case| {
        var core: Core(u64) = .{ .destination = .prospective, .intent = .{ .message = 1 }, .key = key };
        core.queue.message = .{ .key = case.key, .before_newest = null, .phase = case.phase, .watched = case.watched };
        try std.testing.expectEqual(case.want, core.facts(false).pendingNote());
    }
}

test "a send's row attaching ends the edge note even when the watched admission still says queued" {
    var core: Core(u64) = .{ .destination = .{ .existing = "k7m2qx" } };
    _ = try core.step(.{ .begin = .{ .intent = .{ .message = 4 }, .before = null } }, false);
    _ = try core.step(.{ .reserved = @splat('R') }, false);
    _ = try core.step(.{ .observe = .{ .admission = .{ .key = @splat('R'), .admission = 7, .position = 20, .state = .queued, .end = 40 } } }, false);
    try std.testing.expect(core.facts(false).pendingNote());
    _ = try core.step(.{ .observe = .{ .applied = @splat('R') } }, false);
    try std.testing.expect(!core.facts(false).pendingNote());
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

    core.accepted_loan = 5;
    core.queue.message = .{ .key = @splat('S'), .before_newest = null, .store = try .from("store") };
    try std.testing.expect(!(try core.step(.{ .settle = .{ .probe = .{ .store = .{}, .key = @splat('X') }, .verdict = .taken } }, false)).settled);
    try std.testing.expect((try core.step(.{ .settle = .{ .probe = core.facts(false).queue.openingProbe().?, .verdict = .queued } }, false)).settled);
    try std.testing.expectEqual(@as(?u64, 5), (try core.step(.dispose, false)).release);
    try std.testing.expect(core.accepted_loan == null);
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

test "represented sends keep Opening recovery through either receipt order until the first terminal handoff" {
    const key: [36]u8 = @splat('A');
    const accepted: Joined = .{ .result = .{ .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 7 } } } }, .session = "k7m2qx", .store = try .from("origin") }, .sealed = true };
    const queue: queue_lifecycle.Queue = .{ .count = 1, .oldest = 10, .newest = 7, .position = 10, .line_matches = true, .cutoff = 10 };
    for ([_]bool{ false, true }) |receipt_first| for ([_]Verdict{ .taken, .stopped }) |verdict| for ([_]bool{ false, true }) |row_attached| {
        var core: Core(u64) = .{ .destination = .{ .existing = "k7m2qx" }, .retain_message = true };
        _ = try core.step(.{ .begin = .{ .intent = .{ .message = 4 }, .before = null } }, false);
        _ = try core.step(.{ .reserved = key }, false);
        if (receipt_first) try std.testing.expect((try core.step(.{ .joined = accepted }, false)).release == null);
        _ = try core.step(.{ .observe = .{ .admission = .{ .key = key, .admission = 7, .position = 10, .state = .queued, .end = 10 } } }, false);
        const snapshot = try core.step(.{ .observe = .{ .snapshot = .{ .queue = queue, .preview = try .from("original") } } }, false);
        try std.testing.expectEqual(@as(?u64, if (receipt_first) 4 else null), snapshot.release);
        if (!receipt_first) {
            try std.testing.expect(core.facts(false).queue.openingProbe() == null);
            try std.testing.expectEqual(@as(?u64, 4), (try core.step(.{ .joined = accepted }, false)).release);
        }
        const probe = core.facts(false).queue.openingProbe() orelse return error.MissingOpeningProbe;
        try std.testing.expectEqualStrings("origin", probe.store.slice());
        try std.testing.expectEqual(key, probe.key);
        try std.testing.expect(core.facts(false).held == null);
        _ = try core.step(.{ .observe = .{ .admission = .{ .key = key, .admission = 7, .position = 10, .state = if (verdict == .taken) .applied else .excluded, .end = 12 } } }, false);
        _ = try core.step(.{ .observe = .{ .snapshot = .{ .queue = null, .preview = null } } }, false);
        try std.testing.expect(core.facts(false).queueView(null, true).local);
        const terminal: queue_lifecycle.Event = if (verdict == .taken) .{ .applied = key } else .{ .excluded = key };
        if (row_attached) try std.testing.expectEqual(verdict == .stopped, (try core.step(.{ .observe = terminal }, false)).stopped);
        const recovered = try core.step(.{ .settle = .{ .probe = probe, .verdict = verdict } }, false);
        try std.testing.expectEqual(!row_attached, recovered.settled);
        try std.testing.expectEqual(!row_attached and verdict == .stopped, recovered.stopped);
        try std.testing.expect(recovered.release == null and core.facts(false).queue.openingProbe() == null);
        try std.testing.expect(!core.facts(false).queueView(null, true).local);
        try std.testing.expect(!(try core.step(.{ .observe = terminal }, false)).stopped);
    };
}

test "an Opening answer cannot settle a different accepted send" {
    var core: Core(u64) = .{ .destination = .{ .existing = "k7m2qx" }, .retain_message = true };
    const accepted: Joined = .{ .result = .{ .answer = .{ .replayed = false, .result = .{ .accepted = .{ .message = .{ .admission = 7 } } } }, .session = "k7m2qx", .store = try .from("origin") }, .sealed = true };
    var previous: ?Probe = null;
    for ([_]u8{ 'A', 'B' }) |byte| {
        _ = try core.step(.{ .begin = .{ .intent = .{ .message = 3 }, .before = null } }, false);
        _ = try core.step(.{ .reserved = @splat(byte) }, false);
        _ = try core.step(.{ .joined = accepted }, false);
        const probe = core.facts(false).queue.openingProbe().?;
        const stale = previous orelse Probe{ .key = probe.key, .store = try .from("elsewhere") };
        try std.testing.expect(!(try core.step(.{ .settle = .{ .probe = stale, .verdict = .stopped } }, false)).settled);
        try std.testing.expectEqual(@as(?u64, 3), core.facts(false).held);
        try std.testing.expectEqual(@as(?u64, 3), (try core.step(.{ .settle = .{ .probe = probe, .verdict = .taken } }, false)).release);
        previous = probe;
    }
}
