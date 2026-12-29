const store_slice = @import("store_slice.zig");
const std = @import("std");
const attempt = @import("attempt.zig");
const model_timing = @import("model_timing.zig");
const failure_class = @import("failure_class.zig");
const transport_policy = @import("transport_policy.zig");
const Reserved = @import("os").reserved.Reserved;
const index_list = @import("index_list.zig");
const failed_response_record = @import("failed_response_record.zig");

const CaptureFailure = transport_policy.CaptureFailure;
const TransferOutcome = transport_policy.TransferOutcome;

pub const FailureKind = enum { permanent, temporary, context_overflow, effort_change_refused };

pub const CredentialRefusal = @import("error_response.zig").CredentialRefusal;

pub const ErrorResponse = @import("error_response.zig").ErrorResponse;

pub const TransferFailure = struct {
    code: union(enum) { named: []const u8, http: u16, temporary_http: u16 },
    answered: bool = false,
    kind: FailureKind = .permanent,
    retry_after_ms: ?u64 = null,
    retry_after_deadline_ms: ?i64 = null,
    rate_limit: ?transport_policy.RetryDelay = null,
    quota: ?transport_policy.Quota = null,

    pub fn codeText(self: TransferFailure, buffer: *[96]u8) []const u8 {
        return switch (self.code) {
            .named => |code| code,
            .http => |status| std.fmt.bufPrint(buffer, "provider_http_{d}", .{status}) catch unreachable,
            .temporary_http => |status| std.fmt.bufPrint(buffer, "provider_temporary_http_{d}", .{status}) catch unreachable,
        };
    }
};

pub const TransferDecision = union(enum) {
    interpret_output,
    fence_request_source,
    fail: TransferFailure,
};

pub fn transferDecision(
    outcome: TransferOutcome,
    error_response: ErrorResponse,
    rate_limit: ?transport_policy.RetryDelay,
) TransferDecision {
    var decision = classify(outcome, error_response);
    if (decision == .fail) decision.fail.rate_limit = if (decision.fail.answered) switch (error_response) {
        .context_overflow, .quota, .refusal, .credential => null,
        .effort_change_refused, .unreadable, .ordinary => rate_limit,
    } else rate_limit;
    return decision;
}

fn classify(outcome: TransferOutcome, error_response: ErrorResponse) TransferDecision {
    const evidence = switch (outcome) {
        .response_capture_failed => |failure| return .{ .fail = .{ .code = .{ .named = switch (failure) {
            .scratch_exhausted => "response_scratch_exhausted",
            .write_failed => "response_write_failed",
            .seal_failed => "response_seal_failed",
        } } } },
        .request_source_failed => return .fence_request_source,
        .transport_finished => |evidence| evidence,
    };
    if (evidence.disposition == .success) return .interpret_output;
    const answered = evidence.disposition.answered();
    if (answered) switch (error_response) {
        .effort_change_refused => return .{ .fail = .{ .code = .{ .http = evidence.http_status }, .answered = true, .kind = .effort_change_refused } },
        .context_overflow => return .{ .fail = .{
            .code = .{ .named = "provider_context_overflow" },
            .answered = true,
            .kind = .context_overflow,
        } },
        .quota => |quota| return .{ .fail = .{
            .code = .{ .named = quota.failureCode() },
            .answered = true,
            .quota = quota,
        } },
        .refusal => |refusal| return .{ .fail = .{
            .code = .{ .named = transport_policy.refusalCode(refusal) },
            .answered = true,
        } },
        .credential => |refused| return .{ .fail = .{
            .code = .{ .named = switch (refused) {
                .key_rejected => failure_class.api_key_rejected,
                .sign_in_required => failure_class.sign_in_required,
            } },
            .answered = true,
        } },
        .unreadable => return .{ .fail = .{
            .code = .{ .named = "response_read_failed" },
            .answered = true,
        } },
        .ordinary => {},
    };
    const temporary = evidence.disposition == .temporary_http or evidence.disposition == .temporary_connection;
    return .{ .fail = .{
        .code = switch (evidence.disposition) {
            .success => unreachable,
            .permanent_http => .{ .http = evidence.http_status },
            .temporary_http => .{ .temporary_http = evidence.http_status },
            .temporary_connection => .{ .named = failure_class.connection_failed },
            .permanent_transport => .{ .named = "provider_transport_permanent" },
            .tls_verification_failure => .{ .named = "provider_tls_verification_failed" },
            .invalid_headers => .{ .named = "invalid_provider_headers" },
        },
        .answered = answered,
        .kind = if (temporary) .temporary else .permanent,
        .retry_after_ms = if (temporary) evidence.retry_after_ms else null,
        .retry_after_deadline_ms = if (temporary) evidence.retry_after_deadline_ms else null,
    } };
}

pub fn rejectsCredential(failure: TransferFailure) bool {
    return failure.answered and failure.code == .http and failure.code.http == 401;
}

pub fn quotaDetail(decision: TransferDecision, buffer: *[transport_policy.Quota.max_bytes]u8) ?[]const u8 {
    if (decision != .fail) return null;
    const quota = decision.fail.quota orelse return null;
    return quota.format(buffer);
}

pub const FailurePlan = struct {
    pause: ?Pause,
    settle: union(enum) { answered: Answered, unanswered: Unanswered },

    pub const Pause = struct { connection: []const u8, delay: transport_policy.RetryDelay };

    pub const Answered = struct {
        refresh_first: bool,
        rejected: bool,
    };

    pub const Unanswered = struct {
        words: ?[]const u8,
    };
};

pub const FailureFacts = struct {
    routed: ?[]const u8,
    may_refresh: bool,
    words: ?[]const u8,
};

pub fn partialEnding(partial_bytes: u64, capture_failed: bool) ?failed_response_record.Transfer {
    if (partial_bytes == 0) return null;
    return if (capture_failed) .capture_failed else .interrupted;
}

pub fn failurePlan(failure: TransferFailure, facts: FailureFacts) FailurePlan {
    const pause: ?FailurePlan.Pause = if (failure.rate_limit) |delay|
        if (facts.routed) |connection| .{ .connection = connection, .delay = delay } else null
    else
        null;
    if (failure.answered) return .{ .pause = pause, .settle = .{ .answered = .{
        .refresh_first = facts.may_refresh and rejectsCredential(failure),
        .rejected = failure.quota != null,
    } } };
    return .{ .pause = pause, .settle = .{ .unanswered = .{ .words = facts.words } } };
}

test "a failed transfer's plan over its whole domain" {
    const quota: transport_policy.Quota = .{ .refusal = .quota };
    const Case = struct { failure: TransferFailure, facts: FailureFacts, want: FailurePlan };
    const pause: FailurePlan.Pause = .{ .connection = "work", .delay = .{ .ms = 30_000, .deadline_ms = 90_000 } };
    const facts: FailureFacts = .{ .routed = "work", .may_refresh = true, .words = null };
    const cases = [_]Case{
        .{ .failure = .{ .code = .{ .http = 401 }, .answered = true }, .facts = facts, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = true, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .http = 401 }, .answered = true }, .facts = .{ .routed = "work", .may_refresh = false, .words = null }, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .http = 403 }, .answered = true }, .facts = facts, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .named = "provider_quota" }, .answered = true, .quota = quota }, .facts = facts, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = false, .rejected = true } } } },
        .{ .failure = .{ .code = .{ .temporary_http = 429 }, .answered = true, .kind = .temporary, .rate_limit = pause.delay }, .facts = facts, .want = .{ .pause = pause, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .temporary_http = 429 }, .answered = true, .kind = .temporary, .rate_limit = pause.delay }, .facts = .{ .routed = null, .may_refresh = true, .words = null }, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .http = 429 }, .answered = true, .rate_limit = pause.delay }, .facts = facts, .want = .{ .pause = pause, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .named = "response_read_failed" }, .answered = true, .rate_limit = pause.delay }, .facts = facts, .want = .{ .pause = pause, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .named = "response_seal_failed" }, .rate_limit = pause.delay }, .facts = facts, .want = .{ .pause = pause, .settle = .{ .unanswered = .{ .words = null } } } },
        .{ .failure = .{ .code = .{ .temporary_http = 503 }, .answered = true, .kind = .temporary }, .facts = facts, .want = .{ .pause = null, .settle = .{ .answered = .{ .refresh_first = false, .rejected = false } } } },
        .{ .failure = .{ .code = .{ .http = 401 } }, .facts = facts, .want = .{ .pause = null, .settle = .{ .unanswered = .{ .words = null } } } },
        .{ .failure = .{ .code = .{ .named = "provider_transport_failure" }, .kind = .temporary }, .facts = .{ .routed = "work", .may_refresh = false, .words = "connection reset" }, .want = .{ .pause = null, .settle = .{ .unanswered = .{ .words = "connection reset" } } } },
    };
    for (cases) |case| {
        const got = failurePlan(case.failure, case.facts);
        try std.testing.expectEqual(case.want.pause == null, got.pause == null);
        if (case.want.pause) |want| {
            try std.testing.expectEqualStrings(want.connection, got.pause.?.connection);
            try std.testing.expectEqual(want.delay, got.pause.?.delay);
        }
        try std.testing.expectEqual(std.meta.activeTag(case.want.settle), std.meta.activeTag(got.settle));
        switch (case.want.settle) {
            .answered => |want| try std.testing.expectEqual(want, got.settle.answered),
            .unanswered => |want| {
                if (want.words) |words| try std.testing.expectEqualStrings(words, got.settle.unanswered.words.?) else try std.testing.expect(got.settle.unanswered.words == null);
            },
        }
    }
}

test "a partial response is kept, named by how its transfer ended, only when bytes arrived" {
    try std.testing.expectEqual(@as(?failed_response_record.Transfer, null), partialEnding(0, false));
    try std.testing.expectEqual(@as(?failed_response_record.Transfer, null), partialEnding(0, true));
    try std.testing.expectEqual(@as(?failed_response_record.Transfer, .interrupted), partialEnding(7, false));
    try std.testing.expectEqual(@as(?failed_response_record.Transfer, .capture_failed), partialEnding(7, true));
}

test "only a failure the quota caused carries the quota's words" {
    var buffer: [transport_policy.Quota.max_bytes]u8 = undefined;
    try std.testing.expect(quotaDetail(.interpret_output, &buffer) == null);
    try std.testing.expect(quotaDetail(.{ .fail = .{ .code = .{ .http = 500 } } }, &buffer) == null);
    try std.testing.expect(quotaDetail(.{ .fail = .{ .code = .{ .named = "provider_quota" }, .quota = .{ .refusal = .quota } } }, &buffer).?.len > 0);
}

pub const SettlementFailure = enum {
    superseded,
    contradictory,
    ask_again,
    damaged,
    fence,

    pub fn of(err: anyerror) SettlementFailure {
        return switch (err) {
            error.SupersededByControl => .superseded,
            error.InvalidProviderEnvelope => .contradictory,
            error.SummaryCalledTool => .ask_again,
            error.SessionDamaged, error.StaleAttemptBinding => .damaged,
            else => .fence,
        };
    }

    pub fn provesModel(self: SettlementFailure) bool {
        return self != .contradictory;
    }
};

test "a settlement failure names what the shell does and whether the output proved the model" {
    try std.testing.expectEqual(SettlementFailure.superseded, SettlementFailure.of(error.SupersededByControl));
    try std.testing.expectEqual(SettlementFailure.contradictory, SettlementFailure.of(error.InvalidProviderEnvelope));
    try std.testing.expectEqual(SettlementFailure.ask_again, SettlementFailure.of(error.SummaryCalledTool));
    try std.testing.expectEqual(SettlementFailure.damaged, SettlementFailure.of(error.SessionDamaged));
    try std.testing.expectEqual(SettlementFailure.damaged, SettlementFailure.of(error.StaleAttemptBinding));
    try std.testing.expectEqual(SettlementFailure.fence, SettlementFailure.of(error.OutOfMemory));
    try std.testing.expect(SettlementFailure.superseded.provesModel());
    try std.testing.expect(SettlementFailure.ask_again.provesModel());
    try std.testing.expect(SettlementFailure.fence.provesModel());
    try std.testing.expect(!SettlementFailure.contradictory.provesModel());
}

test "only an answered model 401 can claim a forced credential refresh" {
    const finished = struct {
        fn outcome(disposition: transport_policy.Disposition, status: u16) TransferOutcome {
            return .{ .transport_finished = .{ .disposition = disposition, .http_status = status } };
        }
    }.outcome;
    try std.testing.expect(rejectsCredential(transferDecision(finished(.permanent_http, 401), .ordinary, null).fail));
    try std.testing.expect(!rejectsCredential(transferDecision(finished(.permanent_http, 403), .ordinary, null).fail));
    try std.testing.expect(!rejectsCredential(transferDecision(finished(.permanent_http, 401), .{ .unreadable = error.TestUnreadable }, null).fail));
    try std.testing.expect(!rejectsCredential(transferDecision(finished(.temporary_http, 503), .ordinary, null).fail));
}

const testing_error_responses = [_]ErrorResponse{ .ordinary, .context_overflow, .effort_change_refused, .{ .refusal = .model_unavailable }, .{ .unreadable = error.TestUnreadable } };

test "HTTP quota refusal overrides rate limit retry evidence and retains reset detail" {
    const refusals = [_]transport_policy.Refusal{ .quota, .plan };
    const codes = [_][]const u8{ "provider_quota", "provider_plan" };
    const details = [_][]const u8{
        "{\"refusal\":\"quota\",\"resets_at\":1800000123}",
        "{\"refusal\":\"plan\",\"resets_at\":1800000123}",
    };
    for (refusals, codes, details) |known, expected, detail| {
        const quota: transport_policy.Quota = .{ .refusal = known, .resets_at = 1_800_000_123 };
        const refusal: ErrorResponse = .{ .quota = quota };
        const decision = transferDecision(.{ .transport_finished = .{
            .disposition = .temporary_http,
            .http_status = 429,
            .retry_after_ms = 12_000,
            .retry_after_deadline_ms = 99_000,
        } }, refusal, .{ .ms = 12_000 });
        var buffer: [96]u8 = undefined;
        var diagnostic: [512]u8 = undefined;
        try std.testing.expectEqualStrings(expected, decision.fail.codeText(&buffer));
        try std.testing.expectEqual(.permanent, decision.fail.kind);
        try std.testing.expect(decision.fail.answered);
        try std.testing.expect(decision.fail.rate_limit == null);
        try std.testing.expect(decision.fail.retry_after_ms == null);
        try std.testing.expect(decision.fail.retry_after_deadline_ms == null);
        try std.testing.expectEqualStrings(detail, decision.fail.quota.?.format(&diagnostic));
        try std.testing.expect(transferDecision(.{ .transport_finished = .{ .disposition = .success } }, refusal, null) == .interpret_output);
        const connection = transferDecision(.{ .transport_finished = .{ .disposition = .temporary_connection } }, refusal, null).fail;
        try std.testing.expectEqual(.temporary, connection.kind);
        try std.testing.expect(connection.quota == null);
    }
    var diagnostic: [512]u8 = undefined;
    const absent: transport_policy.Quota = .{ .refusal = .quota };
    try std.testing.expectEqualStrings("{\"refusal\":\"quota\",\"resets_at\":null}", absent.format(&diagnostic));
}

test "transfer decisions exhaust transport dispositions and error response precedence" {
    const cases = [_]struct {
        disposition: transport_policy.Disposition,
        status: u16 = 0,
        code: []const u8,
        answered: bool = false,
        temporary: bool = false,
    }{
        .{ .disposition = .permanent_http, .status = 418, .code = "provider_http_418", .answered = true },
        .{ .disposition = .temporary_http, .status = 503, .code = "provider_temporary_http_503", .answered = true, .temporary = true },
        .{ .disposition = .temporary_connection, .code = "provider_transport_failure", .temporary = true },
        .{ .disposition = .permanent_transport, .code = "provider_transport_permanent" },
        .{ .disposition = .tls_verification_failure, .code = "provider_tls_verification_failed" },
        .{ .disposition = .invalid_headers, .code = "invalid_provider_headers" },
    };
    try std.testing.expectEqual(std.enums.values(transport_policy.Disposition).len - 1, cases.len);
    for (testing_error_responses) |response| {
        try std.testing.expect(transferDecision(.{ .transport_finished = .{ .disposition = .success } }, response, null) == .interpret_output);
        for (cases) |case| {
            const decision = transferDecision(.{ .transport_finished = .{
                .disposition = case.disposition,
                .http_status = case.status,
                .retry_after_ms = 137,
                .retry_after_deadline_ms = 901,
            } }, response, .{ .ms = 137 });
            try std.testing.expect(decision == .fail);
            const failure = decision.fail;
            var buffer: [96]u8 = undefined;
            const overflow = case.answered and response == .context_overflow;
            const unreadable = case.answered and response == .unreadable;
            const refused = case.answered and response == .refusal;
            const effort_refused = case.answered and response == .effort_change_refused;
            const temporary = case.temporary and !overflow and !unreadable and !refused and !effort_refused;
            const expected_code = if (overflow) "provider_context_overflow" else if (unreadable) "response_read_failed" else if (refused) "provider_model_unavailable" else if (effort_refused) if (case.status == 418) "provider_http_418" else "provider_http_503" else case.code;
            try std.testing.expectEqualStrings(expected_code, failure.codeText(&buffer));
            try std.testing.expectEqual(case.answered, failure.answered);
            try std.testing.expectEqual(overflow, failure.kind == .context_overflow);
            const limit: ?transport_policy.RetryDelay = if (overflow or refused) null else .{ .ms = 137 };
            try std.testing.expectEqual(limit, failure.rate_limit);
            try std.testing.expectEqual(temporary, failure.kind == .temporary);
            try std.testing.expectEqual(effort_refused, failure.kind == .effort_change_refused);
            try std.testing.expectEqual(!overflow and !temporary and !effort_refused, failure.kind == .permanent);
            try std.testing.expectEqual(if (temporary) @as(?u64, 137) else null, failure.retry_after_ms);
            try std.testing.expectEqual(if (temporary) @as(?i64, 901) else null, failure.retry_after_deadline_ms);
        }
    }
}

test "transfer decisions never correlate capture failure or settle request source corruption" {
    for (testing_error_responses) |response| {
        try std.testing.expect(transferDecision(.request_source_failed, response, null) == .fence_request_source);
        for (std.enums.values(CaptureFailure), [_][]const u8{ "response_scratch_exhausted", "response_write_failed", "response_seal_failed" }) |capture, expected| {
            const decision = transferDecision(.{ .response_capture_failed = capture }, response, .{ .ms = 137 });
            try std.testing.expect(decision == .fail);
            var buffer: [96]u8 = undefined;
            try std.testing.expectEqualStrings(expected, decision.fail.codeText(&buffer));
            try std.testing.expect(!decision.fail.answered);
            try std.testing.expectEqual(.permanent, decision.fail.kind);
            try std.testing.expectEqual(transport_policy.RetryDelay{ .ms = 137 }, decision.fail.rate_limit.?);
            try std.testing.expect(transferDecision(.{ .response_capture_failed = capture }, response, null).fail.rate_limit == null);
            try std.testing.expect(decision.fail.retry_after_ms == null);
            try std.testing.expect(decision.fail.retry_after_deadline_ms == null);
        }
    }
}

pub const ModelObservation = union(enum) {
    preparing: struct { launch_allowed: bool },
    prepared: struct { authentication_required: bool },
    preparation_failed: struct {
        retained_scratch: bool,
        canonical_fenced: bool,
        superseded: bool,
    },
    authenticating: struct {
        cancelled: bool,
        launch_allowed: bool,
        result: enum { pending, ready, failed },
    },
    handoff_failed: enum { suppressed, superseded, unexpected },
};

pub const ModelDecision = enum {
    wait,
    advance_preparation,
    authenticate,
    launch,
    settle_preparation_failure,
    settle_authentication_failure,
    abandon,
    fence,
    retain_cleanup,
};

pub fn modelDecision(observation: ModelObservation) ModelDecision {
    return switch (observation) {
        .preparing => |value| if (value.launch_allowed) .advance_preparation else .abandon,
        .prepared => |value| if (value.authentication_required) .authenticate else .launch,
        .preparation_failed => |value| if (value.retained_scratch)
            .retain_cleanup
        else if (value.canonical_fenced)
            .fence
        else if (value.superseded)
            .abandon
        else
            .settle_preparation_failure,
        .authenticating => |value| switch (value.result) {
            .pending => .wait,
            .ready => if (!value.cancelled and value.launch_allowed) .launch else .abandon,
            .failed => if (value.cancelled) .abandon else .settle_authentication_failure,
        },
        .handoff_failed => |value| switch (value) {
            .suppressed, .superseded => .abandon,
            .unexpected => .fence,
        },
    };
}

pub const CustodyToken = struct {
    index: usize,
    generation: u64,
};

const State = enum(u8) { free, reserved, attached, detached };

pub const CustodyBinding = attempt.LaunchBinding;

pub const CustodyRecord = struct {
    state: std.atomic.Value(State) = .init(.free),
    generation: std.atomic.Value(u64) = .init(0),
    delivered: std.atomic.Value(bool) = .init(false),
    launch_available: std.atomic.Value(bool) = .init(false),
    binding: CustodyBinding = undefined,
    timing_operation: std.atomic.Value(u64) = .init(0),
    timing: model_timing.Attempt = .{},
    background_due: ?std.Io.Clock.Timestamp = null,
    background_checked: bool = false,
    message_watch: ?attempt.MessageCutoff = null,
    message_checked_generation: u64 = 0,
    started_link: index_list.Link = .{},
    watch_link: index_list.Link = .{},

    fn startedLink(record: *CustodyRecord) *index_list.Link {
        return &record.started_link;
    }

    fn watchLink(record: *CustodyRecord) *index_list.Link {
        return &record.watch_link;
    }
};

const Started = index_list.Of(CustodyRecord, CustodyRecord.startedLink);
const Watching = index_list.Of(CustodyRecord, CustodyRecord.watchLink);

pub const DispatchCapacity = packed struct(u4) {
    free_credit: enum(u2) { none, one, multiple },
    mcp_open: bool,
    bash_open: bool = true,

    pub fn fromFree(free: usize, mcp_open: bool) DispatchCapacity {
        return .{ .free_credit = if (free == 0) .none else if (free == 1) .one else .multiple, .mcp_open = mcp_open };
    }

    pub fn hasCredit(self: DispatchCapacity) bool {
        return self.free_credit != .none;
    }

    pub fn includesMcp(self: DispatchCapacity) bool {
        return self.hasCredit() and self.mcp_open;
    }

    pub fn workInput(self: DispatchCapacity) DispatchCapacity {
        return .{ .free_credit = self.free_credit, .mcp_open = self.includesMcp(), .bash_open = self.hasCredit() and self.bash_open };
    }
};

pub const CustodyPool = struct {
    records: Reserved(CustodyRecord),
    counts: std.EnumArray(State, std.atomic.Value(usize)),
    reserver_only: ReserverOnly = .{},
    withheld: std.atomic.Value(usize) = .init(0),

    pub const ReserverOnly = struct {
        started: index_list.Ends = .{},
        watching: index_list.Ends = .{},
        watches_read_through: ?u64 = null,
        thread: if (std.debug.runtime_safety) std.atomic.Value(std.Thread.Id) else void = if (std.debug.runtime_safety) .init(0) else {},
    };

    pub const growth_step = 64;

    fn reserverOnly(self: *CustodyPool) *ReserverOnly {
        const state = &self.reserver_only;
        if (std.debug.runtime_safety) {
            const this_thread = std.Thread.getCurrentId();
            const first = state.thread.cmpxchgStrong(0, this_thread, .monotonic, .monotonic) orelse this_thread;
            std.debug.assert(first == this_thread);
        }
        return state;
    }

    pub fn initialize(records: []CustodyRecord) CustodyPool {
        for (records) |*record| std.debug.assert(record.state.load(.monotonic) == .free);
        return .{ .records = .fixed(records), .counts = freeCounts(records.len) };
    }

    pub fn growing(limit: usize) !CustodyPool {
        return .{ .records = try .reserve(limit), .counts = freeCounts(limit) };
    }

    pub fn deinit(self: *CustodyPool) void {
        self.records.release();
    }

    fn freeCounts(limit: usize) std.EnumArray(State, std.atomic.Value(usize)) {
        var counts: std.EnumArray(State, std.atomic.Value(usize)) = .initFill(.init(0));
        counts.set(.free, .init(limit));
        return counts;
    }

    fn used(self: *const CustodyPool) []CustodyRecord {
        return self.records.usable();
    }

    pub fn grown(self: *const CustodyPool) usize {
        return self.records.usable().len;
    }

    pub fn capacity(self: *const CustodyPool) usize {
        return self.records.capacity();
    }

    pub fn growWhenFull(self: *CustodyPool) error{OutOfMemory}!void {
        const existing = self.grown();
        if (existing == self.capacity() or self.occupied() < existing) return;
        try self.records.grow(@min(existing + growth_step, self.capacity()));
    }

    fn moved(self: *CustodyPool, from: State, to: State) void {
        _ = self.counts.getPtr(to).fetchAdd(1, .acq_rel);
        _ = self.counts.getPtr(from).fetchSub(1, .acq_rel);
    }

    fn count(self: *const CustodyPool, state: State) usize {
        return self.counts.getPtrConst(state).load(.acquire);
    }

    pub fn admissionLimit(self: *const CustodyPool) usize {
        return self.capacity() - self.withheld.load(.acquire);
    }

    pub fn freeSlots(self: *const CustodyPool) usize {
        return self.count(.free);
    }

    fn claimFree(self: *CustodyPool, amount: usize) bool {
        const free = self.counts.getPtr(.free);
        var available = free.load(.acquire);
        while (available >= amount) {
            available = free.cmpxchgWeak(available, available - amount, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    pub fn setAdmissionLimit(self: *CustodyPool, limit: usize) bool {
        const before = self.admissionLimit();
        std.debug.assert(limit <= self.capacity());
        if (limit < before and !self.claimFree(before - limit)) return false;
        self.withheld.store(self.capacity() - limit, .release);
        if (limit > before) _ = self.counts.getPtr(.free).fetchAdd(limit - before, .release);
        return true;
    }

    pub fn reserve(self: *CustodyPool) ?CustodyToken {
        if (!self.claimFree(1)) return null;
        if (self.takeExisting()) |token| return token;
        _ = self.counts.getPtr(.free).fetchAdd(1, .release);
        return null;
    }

    fn takeExisting(self: *CustodyPool) ?CustodyToken {
        const reserver = self.reserverOnly();
        for (self.used(), 0..) |*record, index| {
            if (record.state.cmpxchgStrong(.free, .reserved, .acq_rel, .acquire) != null) continue;
            _ = self.counts.getPtr(.reserved).fetchAdd(1, .release);
            const generation = record.generation.fetchAdd(1, .acq_rel) + 1;
            record.timing_operation.store(0, .release);
            record.timing.reset();
            if (Started.contains(reserver.started, self.records.usable(), index)) Started.remove(&reserver.started, self.records.usable(), index);
            if (Watching.contains(reserver.watching, self.records.usable(), index)) Watching.remove(&reserver.watching, self.records.usable(), index);
            record.background_due = null;
            record.background_checked = false;
            record.message_watch = null;
            record.message_checked_generation = 0;
            record.delivered.store(false, .release);
            return .{ .index = index, .generation = generation };
        }
        return null;
    }

    pub fn nextBackgroundDue(self: *CustodyPool, observed: std.Io.Clock.Timestamp) ?attempt.ActionAttemptBinding {
        return self.nextBackgroundFor(observed, null, null);
    }

    pub fn nextBackgroundFor(self: *CustodyPool, observed: std.Io.Clock.Timestamp, home: ?store_slice.Home, slots: anytype) ?attempt.ActionAttemptBinding {
        const reserver = self.reserverOnly();
        var next = reserver.started.first;
        while (next.index()) |index| {
            next = self.records.usable()[index].started_link.next;
            const record = &self.records.usable()[index];
            if (record.state.load(.acquire) != .attached or record.binding != .action or record.delivered.load(.acquire) or record.background_checked) {
                Started.remove(&reserver.started, self.records.usable(), index);
                continue;
            }
            if (observed.durationTo(record.background_due.?).raw.nanoseconds > 0) return null;
            if (home) |target| if (!target.owns(&record.binding.action.session)) continue;
            if (comptime @TypeOf(slots) != @TypeOf(null)) {
                if (slots.finishingBash(index, observed)) continue;
            }
            Started.remove(&reserver.started, self.records.usable(), index);
            record.background_checked = true;
            return record.binding.action;
        }
        return null;
    }

    pub fn backgroundWaitMs(self: *CustodyPool, scanned: std.Io.Clock.Timestamp, now: std.Io.Clock.Timestamp, limit: u64) u64 {
        var next = self.reserverOnly().started.first;
        while (next.index()) |index| {
            const record = &self.records.usable()[index];
            next = record.started_link.next;
            const due = record.background_due.?;
            if (scanned.durationTo(due).raw.nanoseconds <= 0) continue;
            const remaining = now.durationTo(due).raw.nanoseconds;
            if (remaining <= 0) return 0;
            return @intCast(@min(limit, @divFloor(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
        }
        return limit;
    }

    fn linkDue(self: *CustodyPool, index: usize) void {
        const reserver = self.reserverOnly();
        const due = self.records.usable()[index].background_due.?;
        var before: index_list.Place = .none;
        var after = reserver.started.last;
        while (after.index()) |at| : (after = self.records.usable()[at].started_link.previous) {
            if (due.durationTo(self.records.usable()[at].background_due.?).raw.nanoseconds <= 0) break;
            before = after;
        }
        Started.insertBefore(&reserver.started, self.records.usable(), index, before);
    }

    pub const MessageWatch = struct { binding: attempt.ActionAttemptBinding, watch: attempt.MessageCutoff, checked: u64 };

    pub fn watchMessages(self: *CustodyPool, token: CustodyToken, watch: attempt.MessageCutoff) !void {
        const reserver = self.reserverOnly();
        const record = try self.current(token);
        if (record.state.load(.acquire) != .attached or record.binding != .action) return error.CustodyDetached;
        record.message_watch = watch;
        record.message_checked_generation = watch.generation;
        if (!Watching.contains(reserver.watching, self.records.usable(), token.index)) Watching.append(&reserver.watching, self.records.usable(), token.index);
        reserver.watches_read_through = null;
    }

    pub const WatchCursor = struct { next: ?index_list.Place = null };

    pub fn nextMessageWatch(self: *CustodyPool, cursor: *WatchCursor, generation: u64) ?MessageWatch {
        const reserver = self.reserverOnly();
        if (reserver.watches_read_through == generation) return null;
        var next = cursor.next orelse reserver.watching.first;
        while (next.index()) |index| {
            const record = &self.records.usable()[index];
            next = record.watch_link.next;
            cursor.next = next;
            if (record.state.load(.acquire) != .attached or record.binding != .action or record.delivered.load(.acquire)) {
                Watching.remove(&reserver.watching, self.records.usable(), index);
                continue;
            }
            const checked = record.message_checked_generation;
            if (checked == generation) continue;
            record.message_checked_generation = generation;
            return .{ .binding = record.binding.action, .watch = record.message_watch.?, .checked = checked };
        }
        reserver.watches_read_through = generation;
        return null;
    }

    pub fn attach(
        self: *CustodyPool,
        token: CustodyToken,
        permit: anytype,
    ) !@TypeOf(permit.binding) {
        const record = try self.current(token);
        if (record.state.load(.acquire) != .reserved) return error.InvalidCustodyTransition;
        const attempt_binding = try permit.consume();
        record.binding = .of(attempt_binding);
        if (record.binding == .model) record.timing_operation.store(record.binding.model.operation_id, .release);
        record.launch_available.store(true, .release);
        record.state.store(.attached, .release);
        self.moved(.reserved, .attached);
        return attempt_binding;
    }

    pub fn modelTiming(self: *CustodyPool, token: CustodyToken) !*model_timing.Attempt {
        const record = try self.current(token);
        if (record.state.load(.acquire) != .attached or record.binding != .model) return error.CustodyDetached;
        return &record.timing;
    }

    pub fn timingSource(self: *CustodyPool) model_timing.Source {
        return .{ .context = self, .read = readTiming };
    }

    fn readTiming(raw: *anyopaque, operation: u64, io: std.Io) model_timing.Values {
        const self: *CustodyPool = @ptrCast(@alignCast(raw));
        for (self.used()) |*record| {
            const generation = record.generation.load(.acquire);
            if (record.state.load(.acquire) != .attached or record.timing_operation.load(.acquire) != operation) continue;
            const value = record.timing.snapshot(io);
            if (record.generation.load(.acquire) == generation and record.timing_operation.load(.acquire) == operation and record.state.load(.acquire) == .attached)
                return value;
        }
        return .{};
    }

    pub fn consumeLaunchAuthority(
        self: *CustodyPool,
        token: CustodyToken,
        expected: CustodyBinding,
        observed: std.Io.Clock.Timestamp,
        background_after_ms: ?u64,
    ) !void {
        const record = try self.current(token);
        if (record.state.load(.acquire) != .attached or !std.meta.eql(record.binding, expected)) {
            return error.ForeignLaunchAuthority;
        }
        if (record.launch_available.cmpxchgStrong(true, false, .acq_rel, .acquire) != null) {
            return error.DispatchPermitConsumed;
        }
        if (expected == .action) if (background_after_ms) |after_ms| {
            record.background_due = observed.addDuration(.{ .raw = .fromMilliseconds(@intCast(after_ms)), .clock = observed.clock });
            self.linkDue(token.index);
        };
    }

    pub fn binding(self: *CustodyPool, token: CustodyToken) !CustodyBinding {
        const record = try self.current(token);
        if (record.state.load(.acquire) != .attached) return error.CustodyDetached;
        return record.binding;
    }

    pub fn claimTerminalDelivery(self: *CustodyPool, token: CustodyToken) bool {
        const record = self.current(token) catch return false;
        if (record.state.load(.acquire) != .attached) return false;
        return record.delivered.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
    }

    pub fn holdsUndeliveredAction(self: *CustodyPool, token: CustodyToken) bool {
        const record = self.current(token) catch return false;
        return record.state.load(.acquire) == .attached and record.binding == .action and
            !record.delivered.load(.acquire);
    }

    pub fn detach(self: *CustodyPool, token: CustodyToken) !void {
        return self.transition(token, .attached, .detached);
    }

    pub fn releaseUnused(self: *CustodyPool, token: CustodyToken) !void {
        return self.transition(token, .reserved, .free);
    }

    pub fn cleanupComplete(self: *CustodyPool, token: CustodyToken) !void {
        return self.transition(token, .detached, .free);
    }

    fn transition(self: *CustodyPool, token: CustodyToken, from: State, to: State) !void {
        const record = try self.current(token);
        if (record.state.cmpxchgStrong(from, to, .acq_rel, .acquire) != null) {
            return error.InvalidCustodyTransition;
        }
        self.moved(from, to);
    }

    fn expectState(self: *CustodyPool, token: CustodyToken, state: State) !*CustodyRecord {
        const record = try self.current(token);
        if (record.state.load(.acquire) != state) return error.InvalidCustodyTransition;
        return record;
    }

    pub fn checkReserved(self: *CustodyPool, token: CustodyToken) !void {
        _ = try self.expectState(token, .reserved);
    }

    pub fn checkAttached(self: *CustodyPool, token: CustodyToken, expected: CustodyBinding) !void {
        try checkBinding(try self.expectState(token, .attached), expected);
    }

    pub fn checkDetached(self: *CustodyPool, token: CustodyToken, expected: ?CustodyBinding) !void {
        const record = try self.expectState(token, .detached);
        if (expected) |value| try checkBinding(record, value);
    }

    fn checkBinding(record: *const CustodyRecord, expected: CustodyBinding) !void {
        if (std.meta.activeTag(record.binding) != std.meta.activeTag(expected)) return error.CustodyDetached;
        if (!std.meta.eql(record.binding, expected)) return error.ForeignLaunchAuthority;
    }

    pub fn checkFree(self: *CustodyPool, token: CustodyToken) !void {
        _ = try self.expectState(token, .free);
    }

    pub fn canClaimTerminalDelivery(self: *CustodyPool, token: CustodyToken) bool {
        const record = self.current(token) catch return false;
        if (record.state.load(.acquire) != .attached) return false;
        return !record.delivered.load(.acquire);
    }

    pub fn held(self: *const CustodyPool) usize {
        return self.count(.attached) + self.count(.detached);
    }

    pub fn running(self: *const CustodyPool) usize {
        return self.count(.attached) + self.count(.reserved);
    }

    pub fn dispatchCapacity(self: *const CustodyPool, mcp_open: bool) DispatchCapacity {
        return .fromFree(self.count(.free), mcp_open);
    }

    pub fn occupied(self: *const CustodyPool) usize {
        return self.count(.reserved) + self.count(.attached) + self.count(.detached);
    }

    fn current(self: *CustodyPool, token: CustodyToken) !*CustodyRecord {
        const records = self.used();
        if (token.index >= records.len) return error.ForeignCustody;
        const record = &records[token.index];
        if (record.generation.load(.acquire) != token.generation) return error.StaleCustody;
        return record;
    }
};

test "a growing pool adds records only when every existing one is taken, and never moves one" {
    var pool = try CustodyPool.growing(CustodyPool.growth_step + 1);
    defer pool.deinit();
    try std.testing.expectEqual(@as(usize, 0), pool.grown());
    var tokens: [CustodyPool.growth_step + 1]CustodyToken = undefined;
    for (&tokens, 0..) |*token, index| {
        try pool.growWhenFull();
        token.* = pool.reserve().?;
        try std.testing.expectEqual(index, token.index);
    }
    try std.testing.expectEqual(tokens.len, pool.grown());
    try pool.growWhenFull();
    try std.testing.expect(pool.reserve() == null);
    const first: *CustodyRecord = &pool.records.usable()[0];
    try pool.releaseUnused(tokens[3]);
    try pool.growWhenFull();
    const again = pool.reserve().?;
    try std.testing.expectEqual(@as(usize, 3), again.index);
    try std.testing.expectEqual(first, &pool.records.usable()[0]);
    try std.testing.expectError(error.ForeignCustody, pool.checkFree(.{ .index = tokens.len, .generation = 1 }));
}

test "state counts match a walk of the records through every transition" {
    var records: [6]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    var tokens: [6]?CustodyToken = @splat(null);
    var prng: std.Random.DefaultPrng = .init(0x5107);
    const random = prng.random();
    var operation: u64 = 1;
    for (0..2_000) |_| {
        const index = random.uintLessThan(usize, records.len);
        if (tokens[index]) |token| {
            switch (records[token.index].state.load(.acquire)) {
                .reserved => if (random.boolean()) {
                    try pool.releaseUnused(token);
                    tokens[index] = null;
                } else {
                    var permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = operation, .attempt_ordinal = 1 } };
                    operation += 1;
                    _ = try pool.attach(token, &permit);
                },
                .attached => try pool.detach(token),
                .detached => {
                    try pool.cleanupComplete(token);
                    tokens[index] = null;
                },
                .free => unreachable,
            }
        } else if (pool.reserve()) |token| {
            for (&tokens) |*slot| if (slot.* == null) {
                slot.* = token;
                break;
            };
        }
        var walked: std.EnumArray(State, usize) = .initFill(0);
        for (&records) |*record| walked.getPtr(record.state.load(.acquire)).* += 1;
        try std.testing.expectEqual(walked.get(.attached) + walked.get(.detached), pool.held());
        try std.testing.expectEqual(walked.get(.attached) + walked.get(.reserved), pool.running());
        try std.testing.expectEqual(records.len - walked.get(.free), pool.occupied());
        try std.testing.expectEqual(walked.get(.free) != 0, pool.dispatchCapacity(true).hasCredit());
    }
}

test "custody remains occupied through detachment and rejects late delivery after reuse" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const first = pool.reserve().?;
    var first_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const first_binding = try pool.attach(first, &first_permit);
    try pool.checkAttached(first, .{ .model = first_binding });
    try std.testing.expectError(
        error.ForeignLaunchAuthority,
        pool.checkAttached(first, .{ .model = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } }),
    );
    try std.testing.expectError(
        error.ForeignLaunchAuthority,
        pool.consumeLaunchAuthority(first, .{ .model = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null),
    );
    try pool.checkAttached(first, .{ .model = first_binding });
    try pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(
        error.DispatchPermitConsumed,
        pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null),
    );
    try std.testing.expect(pool.claimTerminalDelivery(first));
    try std.testing.expect(pool.canClaimTerminalDelivery(first) == false);
    try std.testing.expect(!pool.claimTerminalDelivery(first));
    try std.testing.expectError(
        error.DispatchPermitConsumed,
        pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null),
    );
    try pool.detach(first);
    try pool.checkDetached(first, null);
    try std.testing.expectEqual(@as(usize, 1), pool.occupied());
    try std.testing.expect(!pool.claimTerminalDelivery(first));
    try pool.cleanupComplete(first);

    const second = pool.reserve().?;
    try std.testing.expectEqual(first.index, second.index);
    try std.testing.expect(first.generation != second.generation);
    var second_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 1,
    } };
    _ = try pool.attach(second, &second_permit);
    try pool.checkAttached(second, .{ .model = .{ .session = "abcdef".*, .turn_id = 2, .operation_id = 2, .attempt_ordinal = 1 } });
    try std.testing.expect(!pool.claimTerminalDelivery(first));
    try std.testing.expectError(error.StaleCustody, pool.binding(first));
    try std.testing.expectError(error.StaleCustody, pool.checkAttached(first, .{ .model = first_binding }));
    try std.testing.expectError(error.StaleCustody, pool.checkDetached(first, null));
    try std.testing.expectEqual(@as(u64, 2), (try pool.binding(second)).model.operation_id);
    try pool.detach(second);
    try pool.cleanupComplete(second);
}

test "custody attach consumes one permit only after validating its reservation" {
    var records: [2]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const first = pool.reserve().?;
    const second = pool.reserve().?;
    try pool.checkReserved(first);
    try pool.checkReserved(second);
    try std.testing.expect(pool.reserve() == null);
    try std.testing.expectEqual(@as(usize, 2), pool.occupied());
    var permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const attached = try pool.attach(first, &permit);
    try pool.checkAttached(first, .{ .model = attached });
    try std.testing.expectError(error.DispatchPermitConsumed, pool.attach(second, &permit));
    try pool.checkReserved(second);
    try std.testing.expect(!permit.available);
    var fresh = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 9,
        .operation_id = 9,
        .attempt_ordinal = 9,
    } };
    try std.testing.expectError(error.InvalidCustodyTransition, pool.attach(first, &fresh));
    try std.testing.expect(fresh.available);
    try pool.checkAttached(first, .{ .model = attached });
    try pool.releaseUnused(second);
    try pool.checkFree(second);

    var next_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 1,
    } };
    const foreign = CustodyToken{ .index = records.len, .generation = 1 };
    try std.testing.expectError(error.ForeignCustody, pool.attach(foreign, &next_permit));
    try std.testing.expect(next_permit.available);
    try std.testing.expectError(error.ForeignCustody, pool.checkReserved(foreign));
    try pool.detach(first);
    try pool.checkDetached(first, null);
    try pool.cleanupComplete(first);
    try pool.checkFree(first);

    const reused = pool.reserve().?;
    try std.testing.expectError(error.StaleCustody, pool.attach(first, &next_permit));
    try std.testing.expect(next_permit.available);
    try pool.checkReserved(reused);
    const reused_binding = try pool.attach(reused, &next_permit);
    try pool.checkAttached(reused, .{ .model = reused_binding });
    try pool.detach(reused);
    try pool.cleanupComplete(reused);
    try pool.checkFree(reused);
}

test "unused reservation returns without an Attempt binding" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    try pool.checkReserved(token);
    try std.testing.expectError(error.InvalidCustodyTransition, pool.checkAttached(token, .{ .model = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } }));
    try std.testing.expectError(error.InvalidCustodyTransition, pool.detach(token));
    try std.testing.expectError(error.InvalidCustodyTransition, pool.cleanupComplete(token));
    try pool.releaseUnused(token);
    try pool.checkFree(token);
    try std.testing.expectEqual(@as(usize, 0), pool.occupied());
    try std.testing.expectError(error.InvalidCustodyTransition, pool.releaseUnused(token));
    try pool.checkFree(token);
}

test "model and Action Attempt bindings cannot cross custody paths" {
    var records: [2]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const model_token = pool.reserve().?;
    var model_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 2,
        .attempt_ordinal = 3,
    } };
    const model_binding = try pool.attach(model_token, &model_permit);
    try pool.checkAttached(model_token, .{ .model = model_binding });
    try std.testing.expect(try pool.binding(model_token) == .model);
    try std.testing.expectError(
        error.CustodyDetached,
        pool.checkAttached(model_token, .{ .action = .{
            .session = "abcdef".*,
            .turn_id = 1,
            .parent_operation_id = 2,
            .action_id = 4,
        } }),
    );

    const action_token = pool.reserve().?;
    var action_permit = attempt.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 2,
        .action_id = 4,
    } };
    const action_binding = try pool.attach(action_token, &action_permit);
    try pool.checkAttached(action_token, .{ .action = action_binding });
    try std.testing.expect(try pool.binding(action_token) == .action);
    try std.testing.expectError(
        error.CustodyDetached,
        pool.checkAttached(action_token, .{ .model = model_binding }),
    );
    try std.testing.expectError(
        error.ForeignLaunchAuthority,
        pool.consumeLaunchAuthority(action_token, .{ .model = model_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null),
    );
    try std.testing.expectError(
        error.ForeignLaunchAuthority,
        pool.consumeLaunchAuthority(model_token, .{ .action = action_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null),
    );
    try pool.checkAttached(model_token, .{ .model = model_binding });
    try pool.checkAttached(action_token, .{ .action = action_binding });

    try pool.detach(model_token);
    try pool.checkDetached(model_token, null);
    try pool.checkDetached(model_token, .{ .model = model_binding });
    try std.testing.expectError(
        error.CustodyDetached,
        pool.checkDetached(model_token, .{ .action = action_binding }),
    );
    try pool.cleanupComplete(model_token);
    try pool.checkFree(model_token);
    try pool.detach(action_token);
    try pool.checkDetached(action_token, null);
    try pool.checkDetached(action_token, .{ .action = action_binding });
    try pool.cleanupComplete(action_token);
    try pool.checkFree(action_token);
}

test "model launch authority requires every identity field" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    var permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 7,
        .operation_id = 8,
        .attempt_ordinal = 9,
    } };
    const binding = try pool.attach(token, &permit);

    const variants = [_]attempt.AttemptBinding{
        .{ .session = "bcdefg".*, .turn_id = 7, .operation_id = 8, .attempt_ordinal = 9 },
        .{ .session = "abcdef".*, .turn_id = 70, .operation_id = 8, .attempt_ordinal = 9 },
        .{ .session = "abcdef".*, .turn_id = 7, .operation_id = 80, .attempt_ordinal = 9 },
        .{ .session = "abcdef".*, .turn_id = 7, .operation_id = 8, .attempt_ordinal = 90 },
    };
    for (variants) |mismatch| {
        try std.testing.expectError(error.ForeignLaunchAuthority, pool.consumeLaunchAuthority(token, .{ .model = mismatch }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
        try std.testing.expectError(error.ForeignLaunchAuthority, pool.checkAttached(token, .{ .model = mismatch }));
    }
    try pool.checkAttached(token, .{ .model = binding });
    try pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(error.DispatchPermitConsumed, pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try pool.checkAttached(token, .{ .model = binding });
    try pool.detach(token);
    try pool.cleanupComplete(token);
}

test "action launch authority requires every identity field including turn" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    var permit = attempt.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 7,
        .parent_operation_id = 8,
        .action_id = 9,
    } };
    const binding = try pool.attach(token, &permit);

    const variants = [_]attempt.ActionAttemptBinding{
        .{ .session = "bcdefg".*, .turn_id = 7, .parent_operation_id = 8, .action_id = 9 },
        .{ .session = "abcdef".*, .turn_id = 70, .parent_operation_id = 8, .action_id = 9 },
        .{ .session = "abcdef".*, .turn_id = 7, .parent_operation_id = 80, .action_id = 9 },
        .{ .session = "abcdef".*, .turn_id = 7, .parent_operation_id = 8, .action_id = 90 },
    };
    for (variants) |mismatch| {
        try std.testing.expectError(error.ForeignLaunchAuthority, pool.consumeLaunchAuthority(token, .{ .action = mismatch }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
        try std.testing.expectError(error.ForeignLaunchAuthority, pool.checkAttached(token, .{ .action = mismatch }));
    }
    try pool.checkAttached(token, .{ .action = binding });
    try pool.consumeLaunchAuthority(token, .{ .action = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(error.DispatchPermitConsumed, pool.consumeLaunchAuthority(token, .{ .action = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try pool.checkAttached(token, .{ .action = binding });
    try pool.detach(token);
    try pool.checkDetached(token, null);
    try pool.checkDetached(token, .{ .action = binding });
    try std.testing.expectError(
        error.ForeignLaunchAuthority,
        pool.checkDetached(token, .{ .action = .{
            .session = "abcdef".*,
            .turn_id = 7,
            .parent_operation_id = 8,
            .action_id = 90,
        } }),
    );
    try std.testing.expectError(
        error.CustodyDetached,
        pool.checkDetached(token, .{ .model = .{ .session = "abcdef".*, .turn_id = 7, .operation_id = 8, .attempt_ordinal = 10 } }),
    );
    try pool.checkDetached(token, .{ .action = binding });
    try pool.cleanupComplete(token);
}

test "detached custody rejects reuse until cleanup completes" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    var permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const binding = try pool.attach(token, &permit);
    try pool.detach(token);
    try pool.checkDetached(token, null);
    try std.testing.expectEqual(@as(usize, 1), pool.occupied());
    try std.testing.expect(pool.reserve() == null);
    var late_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 2,
    } };
    try std.testing.expectError(error.InvalidCustodyTransition, pool.attach(token, &late_permit));
    try std.testing.expect(late_permit.available);
    try std.testing.expectError(error.InvalidCustodyTransition, pool.releaseUnused(token));
    try std.testing.expect(!pool.claimTerminalDelivery(token));
    try std.testing.expect(!pool.canClaimTerminalDelivery(token));
    try std.testing.expectError(error.InvalidCustodyTransition, pool.checkAttached(token, .{ .model = binding }));
    try pool.checkDetached(token, null);
    try pool.cleanupComplete(token);
    try pool.checkFree(token);
    try std.testing.expectEqual(@as(usize, 0), pool.occupied());
}

test "bounded custody sequences preserve invariants after every operation" {
    {
        var records: [1]CustodyRecord = @splat(.{});
        var pool = CustodyPool.initialize(&records);
        const token = pool.reserve().?;
        try pool.checkReserved(token);
        var permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 } };
        const binding = try pool.attach(token, &permit);
        try pool.checkAttached(token, .{ .model = binding });
        try std.testing.expect(pool.canClaimTerminalDelivery(token));
        try pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
        try pool.checkAttached(token, .{ .model = binding });
        try std.testing.expect(pool.claimTerminalDelivery(token));
        try std.testing.expect(!pool.canClaimTerminalDelivery(token));
        try pool.detach(token);
        try pool.checkDetached(token, null);
        try std.testing.expectEqual(@as(usize, 1), pool.occupied());
        try pool.cleanupComplete(token);
        try pool.checkFree(token);
        try std.testing.expectEqual(@as(usize, 0), pool.occupied());
    }
    {
        var records: [1]CustodyRecord = @splat(.{});
        var pool = CustodyPool.initialize(&records);
        const token = pool.reserve().?;
        try pool.checkReserved(token);
        try pool.releaseUnused(token);
        try pool.checkFree(token);
        var permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 2, .operation_id = 2, .attempt_ordinal = 2 } };
        try std.testing.expectError(error.InvalidCustodyTransition, pool.attach(token, &permit));
        try std.testing.expect(permit.available);
        try pool.checkFree(token);
    }
    {
        var records: [1]CustodyRecord = @splat(.{});
        var pool = CustodyPool.initialize(&records);
        const first = pool.reserve().?;
        var first_permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 3, .operation_id = 3, .attempt_ordinal = 3 } };
        const first_binding = try pool.attach(first, &first_permit);
        try pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
        try std.testing.expectError(error.DispatchPermitConsumed, pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
        try pool.checkAttached(first, .{ .model = first_binding });
        try std.testing.expect(pool.claimTerminalDelivery(first));
        try std.testing.expect(!pool.claimTerminalDelivery(first));
        try pool.detach(first);
        try pool.cleanupComplete(first);
        const second = pool.reserve().?;
        try std.testing.expectEqual(first.index, second.index);
        try std.testing.expectError(error.StaleCustody, pool.attach(first, &first_permit));
        try pool.checkReserved(second);
        var second_permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 4, .operation_id = 4, .attempt_ordinal = 4 } };
        const second_binding = try pool.attach(second, &second_permit);
        try pool.checkAttached(second, .{ .model = second_binding });
        try pool.detach(second);
        try pool.cleanupComplete(second);
    }
    {
        var records: [2]CustodyRecord = @splat(.{});
        var pool = CustodyPool.initialize(&records);
        const first = pool.reserve().?;
        const second = pool.reserve().?;
        var first_permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 5, .operation_id = 5, .attempt_ordinal = 5 } };
        const first_binding = try pool.attach(first, &first_permit);
        try std.testing.expectError(error.DispatchPermitConsumed, pool.attach(second, &first_permit));
        try pool.checkReserved(second);
        var second_permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 6, .operation_id = 6, .attempt_ordinal = 6 } };
        const second_binding = try pool.attach(second, &second_permit);
        try pool.checkAttached(first, .{ .model = first_binding });
        try pool.checkAttached(second, .{ .model = second_binding });
        try pool.detach(first);
        try pool.checkDetached(first, null);
        try std.testing.expectError(error.ForeignLaunchAuthority, pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
        try pool.checkAttached(second, .{ .model = second_binding });
        try pool.cleanupComplete(first);
        try pool.checkFree(first);
        try pool.checkAttached(second, .{ .model = second_binding });
        try pool.detach(second);
        try pool.cleanupComplete(second);
        try std.testing.expectEqual(@as(usize, 0), pool.occupied());
    }
}

test "stale tokens after reuse leave the new owner unchanged" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const first = pool.reserve().?;
    var first_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const first_binding = try pool.attach(first, &first_permit);
    try pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expect(pool.claimTerminalDelivery(first));
    try pool.detach(first);
    try pool.cleanupComplete(first);

    const second = pool.reserve().?;
    try std.testing.expectEqual(first.index, second.index);
    try std.testing.expect(first.generation != second.generation);
    var second_permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 2,
    } };
    const second_binding = try pool.attach(second, &second_permit);

    try std.testing.expectError(error.StaleCustody, pool.consumeLaunchAuthority(first, .{ .model = first_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try std.testing.expectError(error.StaleCustody, pool.binding(first));
    try std.testing.expect(!pool.claimTerminalDelivery(first));
    try std.testing.expectError(error.StaleCustody, pool.detach(first));
    try std.testing.expectError(error.StaleCustody, pool.cleanupComplete(first));
    try std.testing.expectError(error.StaleCustody, pool.releaseUnused(first));
    try std.testing.expectError(error.StaleCustody, pool.checkAttached(first, .{ .model = first_binding }));
    try pool.checkAttached(second, .{ .model = second_binding });
    try std.testing.expect(pool.canClaimTerminalDelivery(second));
    try std.testing.expectEqual(@as(usize, 1), pool.occupied());
    try pool.detach(second);
    try pool.cleanupComplete(second);
}

test "failed reclamation keeps custody occupied until the same owner succeeds" {
    const named_scratch = @import("named_scratch.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const primary = try tmp.dir.createFile(std.testing.io, "owned", .{ .read = true });
    var used: std.atomic.Value(u64) = .init(4);
    var gate: std.atomic.Value(bool) = .init(true);
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    var permit = attempt.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    _ = try pool.attach(token, &permit);
    try pool.detach(token);
    var owner = named_scratch.Owner.init(
        std.testing.io,
        primary,
        null,
        "owned",
        .{ .used = &used, .limit = 4 },
        4,
        .{ .gated = &gate },
    );
    var root_buffer: [4096]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_length];
    var reclaimed = false;
    errdefer if (!reclaimed) {
        gate.store(false, .release);
        _ = owner.reclaim(root) catch {};
        pool.cleanupComplete(token) catch {};
    };

    try std.testing.expectError(
        error.InjectedScratchRemovalFailure,
        owner.reclaim(root),
    );
    try pool.checkDetached(token, null);
    try std.testing.expectEqual(@as(usize, 1), pool.occupied());
    try std.testing.expectEqual(@as(u64, 4), used.load(.acquire));

    gate.store(false, .release);
    try std.testing.expectEqual(named_scratch.Reclamation.removed, try owner.reclaim(root));
    try pool.cleanupComplete(token);
    reclaimed = true;
    try pool.checkFree(token);
    try std.testing.expectEqual(@as(usize, 0), pool.occupied());
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "model decisions preserve cancellation and known authentication failure precedence" {
    try std.testing.expectEqual(ModelDecision.advance_preparation, modelDecision(.{ .preparing = .{ .launch_allowed = true } }));
    try std.testing.expectEqual(ModelDecision.abandon, modelDecision(.{ .preparing = .{ .launch_allowed = false } }));
    const expected = [4][3]ModelDecision{
        .{ .wait, .launch, .settle_authentication_failure },
        .{ .wait, .abandon, .settle_authentication_failure },
        .{ .wait, .abandon, .abandon },
        .{ .wait, .abandon, .abandon },
    };
    for (expected, 0..) |row, index| {
        inline for (.{ .pending, .ready, .failed }, 0..) |result, column| {
            try std.testing.expectEqual(row[column], modelDecision(.{ .authenticating = .{
                .cancelled = index >= 2,
                .launch_allowed = index % 2 == 0,
                .result = result,
            } }));
        }
    }
}

test "model preparation failure retains resources before considering semantic delivery" {
    const expected = [_]ModelDecision{
        .settle_preparation_failure, .retain_cleanup, .fence, .retain_cleanup,
        .abandon,                    .retain_cleanup, .fence, .retain_cleanup,
    };
    for (expected, 0..) |decision, mask| {
        try std.testing.expectEqual(decision, modelDecision(.{ .preparation_failed = .{
            .retained_scratch = mask & 1 != 0,
            .canonical_fenced = mask & 2 != 0,
            .superseded = mask & 4 != 0,
        } }));
    }
}

test "model prepared routes preserve one shot handoff across rejection and reuse" {
    inline for (.{ .suppressed, .superseded, .unexpected }) |failure| {
        for ([_]bool{ false, true }) |authenticated| {
            var records: [1]CustodyRecord = @splat(.{});
            var pool = CustodyPool.initialize(&records);
            const token = pool.reserve().?;
            var permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } };
            const binding = try pool.attach(token, &permit);
            try std.testing.expectEqual(if (authenticated) ModelDecision.authenticate else .launch, modelDecision(.{ .prepared = .{
                .authentication_required = authenticated,
            } }));
            if (authenticated) {
                try std.testing.expectEqual(ModelDecision.launch, modelDecision(.{ .authenticating = .{
                    .cancelled = false,
                    .launch_allowed = true,
                    .result = .ready,
                } }));
            }
            try pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
            try std.testing.expectEqual(if (failure == .unexpected) ModelDecision.fence else .abandon, modelDecision(.{ .handoff_failed = failure }));
            try std.testing.expectError(error.DispatchPermitConsumed, pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
            try pool.detach(token);
            try std.testing.expect(!pool.claimTerminalDelivery(token));
            try std.testing.expect(pool.reserve() == null);
            try pool.cleanupComplete(token);
            const reused = pool.reserve().?;
            try std.testing.expectError(error.StaleCustody, pool.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
            try std.testing.expect(!pool.claimTerminalDelivery(token));
            try pool.checkReserved(reused);
            try pool.releaseUnused(reused);
        }
    }
}

test "background promotion keeps its credit and new foreground work waits until release" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const token = pool.reserve().?;
    var permit: attempt.ActionDispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 } };
    const binding = try pool.attach(token, &permit);
    try std.testing.expectEqual(@as(usize, 1), pool.held());
    try pool.checkAttached(token, .{ .action = binding });
    try std.testing.expect(pool.reserve() == null);
    try std.testing.expect(pool.claimTerminalDelivery(token));
    try pool.detach(token);
    try std.testing.expect(pool.reserve() == null);
    try pool.cleanupComplete(token);
    const next = pool.reserve().?;
    try pool.releaseUnused(next);
}

test "background custody capacity one consumes launch authority once" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    try std.testing.expectEqual(@as(usize, 0), pool.occupied());
    const finite = pool.reserve().?;
    var permit = attempt.ActionDispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 } };
    const binding = try pool.attach(finite, &permit);
    try pool.consumeLaunchAuthority(finite, .{ .action = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(error.DispatchPermitConsumed, pool.consumeLaunchAuthority(finite, .{ .action = binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try pool.detach(finite);
    try pool.cleanupComplete(finite);
}

test "dispatch capacity reflects shared custody through detached cleanup" {
    var records: [1]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const open = pool.dispatchCapacity(true);
    try std.testing.expect(open.hasCredit() and open.includesMcp());
    const locally_full = pool.dispatchCapacity(false);
    try std.testing.expect(locally_full.hasCredit() and !locally_full.includesMcp());
    const token = pool.reserve().?;
    try std.testing.expect(!pool.dispatchCapacity(true).hasCredit());
    try std.testing.expect(!pool.dispatchCapacity(true).includesMcp());
    var permit = attempt.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } };
    _ = try pool.attach(token, &permit);
    try pool.detach(token);
    try std.testing.expect(!pool.dispatchCapacity(true).hasCredit());
    try pool.cleanupComplete(token);
    try std.testing.expect(pool.dispatchCapacity(true).includesMcp());
    try std.testing.expect(open.hasCredit() and open.includesMcp());
}

test "dispatch capacity keeps physical headroom and effective work inputs distinct" {
    for ([_]usize{ 0, 1, 2, 16 }) |free| {
        for ([_]bool{ false, true }) |mcp_open| {
            const capacity: DispatchCapacity = .fromFree(free, mcp_open);
            try std.testing.expectEqual(free > 0, capacity.hasCredit());
            try std.testing.expectEqual(free > 0 and mcp_open, capacity.includesMcp());
        }
    }
    try std.testing.expectEqual(DispatchCapacity.fromFree(0, false).workInput(), DispatchCapacity.fromFree(0, true).workInput());
    try std.testing.expect(!std.meta.eql(DispatchCapacity.fromFree(1, false).workInput(), DispatchCapacity.fromFree(2, false).workInput()));
}

test "automatic background threshold covers launch timing terminal custody and reuse" {
    const start: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = 0 } };
    const before: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = 29_999 * std.time.ns_per_ms } };
    const due: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = 30_000 * std.time.ns_per_ms } };
    for ([_]enum { unlaunched, running, delivered, detached, model }{ .unlaunched, .running, .delivered, .detached, .model }) |state| {
        var records: [2]CustodyRecord = @splat(.{});
        var pool = CustodyPool.initialize(&records);
        const token = pool.reserve().?;
        const action: attempt.ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 };
        if (state == .model) {
            var permit: attempt.DispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } };
            _ = try pool.attach(token, &permit);
            try pool.consumeLaunchAuthority(token, .{ .model = permit.binding }, start, 30_000);
        } else {
            var permit: attempt.ActionDispatchPermit = .{ .binding = action };
            _ = try pool.attach(token, &permit);
            if (state != .unlaunched) try pool.consumeLaunchAuthority(token, .{ .action = action }, start, 30_000);
        }
        if (state == .delivered) try std.testing.expect(pool.claimTerminalDelivery(token));
        if (state == .detached) try pool.detach(token);
        try std.testing.expect(pool.nextBackgroundDue(before) == null);
        if (state == .running) {
            try std.testing.expectEqual(action, pool.nextBackgroundDue(due).?);
        } else try std.testing.expect(pool.nextBackgroundDue(due) == null);
        try std.testing.expect(pool.nextBackgroundDue(due) == null);
        if (state != .detached) try pool.detach(token);
        try pool.cleanupComplete(token);
        const reused = pool.reserve().?;
        var permit: attempt.ActionDispatchPermit = .{ .binding = action };
        _ = try pool.attach(reused, &permit);
        try std.testing.expect(pool.nextBackgroundDue(due) == null);
        try pool.consumeLaunchAuthority(reused, .{ .action = action }, before, 1);
        try std.testing.expectEqual(action, pool.nextBackgroundDue(due).?);
    }
}

test "background checks come due in due order, whatever the launch order, record index or never" {
    var records: [5]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    var tokens: [5]CustodyToken = undefined;
    for (&tokens, 0..) |*token, i| {
        token.* = pool.reserve().?;
        var permit: attempt.ActionDispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = i } };
        _ = try pool.attach(token.*, &permit);
    }
    const at = struct {
        fn ms(value: i96) std.Io.Clock.Timestamp {
            return .{ .clock = .awake, .raw = .{ .nanoseconds = value * std.time.ns_per_ms } };
        }
    }.ms;
    const launches = [_]struct { index: usize, after: ?u64 }{ .{ .index = 3, .after = 100 }, .{ .index = 1, .after = 100 }, .{ .index = 4, .after = null }, .{ .index = 0, .after = 20 }, .{ .index = 2, .after = 100 } };
    for (launches, 0..) |launch, order| {
        try pool.consumeLaunchAuthority(tokens[launch.index], .{ .action = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = launch.index } }, at(@intCast(order * 10)), launch.after);
    }
    try std.testing.expect(pool.claimTerminalDelivery(tokens[1]));
    try std.testing.expectEqual(1, pool.backgroundWaitMs(at(49), at(49), 25));
    try std.testing.expectEqual(0, pool.backgroundWaitMs(at(49), at(50), 25));
    try std.testing.expectEqual(25, pool.backgroundWaitMs(at(50), at(51), 25));
    const owner = store_slice.home("abcdef", 2);
    try std.testing.expect(pool.nextBackgroundFor(at(50), .{ .index = 1 - owner, .count = 2 }, null) == null);
    try std.testing.expect(pool.nextBackgroundDue(at(49)) == null);
    try std.testing.expectEqual(@as(u64, 0), pool.nextBackgroundFor(at(50), .{ .index = owner, .count = 2 }, null).?.action_id);
    try std.testing.expect(pool.nextBackgroundDue(at(99)) == null);
    try std.testing.expectEqual(@as(u64, 3), pool.nextBackgroundDue(at(125)).?.action_id);
    try std.testing.expect(pool.nextBackgroundDue(at(125)) == null);
    try std.testing.expectEqual(@as(u64, 2), pool.nextBackgroundDue(at(140)).?.action_id);
    try std.testing.expect(pool.nextBackgroundDue(at(std.math.maxInt(i64))) == null);
}

test "interrupt regression: Message watches cover every running Action once per Store generation" {
    var records: [3]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    var tokens: [3]CustodyToken = undefined;
    for (&tokens, 0..) |*token, i| {
        token.* = pool.reserve().?;
        var permit: attempt.ActionDispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = i + 1 } };
        _ = try pool.attach(token.*, &permit);
        if (i < 2) try pool.watchMessages(token.*, .{ .cutoff = 7, .session = "abcdef".*, .generation = 4 });
    }
    var cursor: CustodyPool.WatchCursor = .{};
    const first = pool.nextMessageWatch(&cursor, 10).?;
    try std.testing.expectEqual(@as(u64, 1), first.binding.action_id);
    try std.testing.expectEqual(@as(u64, 4), first.checked);
    try std.testing.expectEqual(@as(u64, 2), pool.nextMessageWatch(&cursor, 10).?.binding.action_id);
    try std.testing.expect(pool.nextMessageWatch(&cursor, 10) == null);
    cursor = .{};
    try std.testing.expect(pool.nextMessageWatch(&cursor, 10) == null);
    try std.testing.expect(pool.claimTerminalDelivery(tokens[0]));
    cursor = .{};
    const again = pool.nextMessageWatch(&cursor, 11).?;
    try std.testing.expectEqual(@as(u64, 2), again.binding.action_id);
    try std.testing.expectEqual(@as(u64, 10), again.checked);
    try std.testing.expect(pool.nextMessageWatch(&cursor, 11) == null);
    try pool.watchMessages(tokens[2], .{ .cutoff = 7, .session = "abcdef".*, .generation = 11 });
    cursor = .{};
    try std.testing.expect(pool.nextMessageWatch(&cursor, 11) == null);
    cursor = .{};
    const launched = pool.nextMessageWatch(&cursor, 12).?;
    try std.testing.expectEqual(@as(u64, 2), launched.binding.action_id);
    const newest = pool.nextMessageWatch(&cursor, 12).?;
    try std.testing.expectEqual(@as(u64, 3), newest.binding.action_id);
    try std.testing.expectEqual(@as(u64, 11), newest.checked);
}

test "live MCP admission can only borrow free calls and does not hide existing custody" {
    var records: [3]CustodyRecord = @splat(.{});
    var pool = CustodyPool.initialize(&records);
    const a = pool.reserve().?;
    const b = pool.reserve().?;
    try std.testing.expect(!pool.setAdmissionLimit(1));
    try std.testing.expectEqual(1, pool.freeSlots());
    try std.testing.expect(pool.setAdmissionLimit(2));
    try std.testing.expect(!pool.dispatchCapacity(true).hasCredit());
    try std.testing.expect(pool.reserve() == null);
    try pool.releaseUnused(b);
    try std.testing.expectEqual(1, pool.freeSlots());
    try std.testing.expect(pool.setAdmissionLimit(3));
    try std.testing.expectEqual(2, pool.freeSlots());
    try pool.releaseUnused(a);
    try std.testing.expectEqual(3, pool.freeSlots());
}
