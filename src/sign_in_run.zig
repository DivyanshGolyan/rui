const std = @import("std");
const core = @import("sign_in.zig");
const landing = @import("sign_in_landing.zig");
const host_start = @import("host_start.zig");
const host_launch = @import("host_launch.zig");
const protocol = @import("protocol.zig");
const selection = @import("new_session_selection.zig");

pub const Activation = struct {
    binding: selection.Binding,
    store: protocol.Bounded(protocol.max_store_bytes),
    default_failed: bool = false,
    launch: ?host_launch.Result = null,
};
pub const Frozen = struct {
    set_default: bool = true,
    intent: selection.Intent,
    setup: @import("sign_in_freeze.zig").Setup,
};
pub const Host = union(landing.Host) { failed: anyerror, active: Activation };
pub const Receipt = struct {
    check: host_start.PublicationCheck,
    model: protocol.Bounded(protocol.max_model_bytes),

    pub fn defaults(self: *const Receipt) @import("preference_document.zig").Edit {
        return .{ .provider = .{ .set = self.check.name.slice() }, .model = .{ .set = self.model.slice() } };
    }
};
pub const Publication = union(enum) {
    committed: Receipt,
    unconfirmed: struct { receipt: Receipt, cause: anyerror },
    failed: host_start.ConnectionFailure,

    fn status(self: *const Publication) landing.Connection {
        return switch (self.*) {
            .committed => .saved,
            .unconfirmed => .uncertain,
            .failed => |failure| if (failure.cleanup == null) .failed else .failed_uncleaned,
        };
    }

    pub fn fromHost(result: host_start.ConnectionPublication, model: protocol.Bounded(protocol.max_model_bytes)) !Publication {
        return switch (result) {
            .committed => |check| .{ .committed = .{ .check = check, .model = model } },
            .unconfirmed => |u| .{ .unconfirmed = .{ .receipt = .{ .check = u.check, .model = model }, .cause = u.cause } },
            .failed => |failure| .{ .failed = failure },
            .conflict, .reserved, .unchanged => error.ConnectionSuperseded,
        };
    }
};
const Saved = struct {
    connection: Publication,
    defaults: ?(anyerror!void) = null,

    fn needsDefaults(self: *const Saved) bool {
        const result = self.defaults orelse return true;
        result catch return true;
        return false;
    }
};
pub const Published = struct {
    defaults: ?(anyerror!void),
    activation: anyerror!Activation,
    connection: ?Publication = null,

    pub fn receipt(self: *const Published, previous: ?Saved) Saved {
        return .{ .connection = self.connection.?, .defaults = self.defaults orelse if (previous) |last| last.defaults else null };
    }

    pub fn defaultError(self: *const Published) ?anyerror {
        const result = self.defaults orelse return null;
        result catch |err| return err;
        return null;
    }

    pub fn host(self: *const Published) Host {
        const activation = self.activation catch |err| return .{ .failed = err };
        if (activation.launch) |launch| switch (launch.outcome) {
            .failed => |failure| return .{ .failed = failure.cause.err },
            .ready => {},
        };
        return .{ .active = activation };
    }

    pub fn connected(self: *const Published, default_failed: bool) Activation {
        var activation = self.host().active;
        activation.default_failed = default_failed;
        return activation;
    }

    fn landed(self: *const Published, saved: bool) landing.Facts {
        return .{
            .connection = if (self.connection) |*connection| connection.status() else null,
            .default_failed = self.defaultError() != null,
            .host = std.meta.activeTag(self.host()),
            .saved = saved,
        };
    }
};
pub const Outcome = union(enum) {
    cancelled,
    failed: struct { cause: anyerror, shown: ?core.Failure = null },
    published: Published,

    pub fn failureKind(failure: @FieldType(Outcome, "failed"), attempt: core.Attempt) core.Failure {
        return switch (failure.cause) {
            error.AnthropicListingFailed => .anthropic_listing,
            error.Reported => failure.shown orelse .login,
            error.LoginExpired => .expired,
            error.LoginDenied => .denied,
            error.ConnectionSuperseded => .superseded,
            else => if (attempt == .key or attempt == .recheck) .settings else .login,
        };
    }

    pub fn facts(self: *const Outcome, attempt: core.Attempt, saved: bool) landing.Outcome {
        return switch (self.*) {
            .cancelled => .cancelled,
            .failed => |failure| .{ .failed = failureKind(failure, attempt) },
            .published => |*published| .{ .published = published.landed(saved) },
        };
    }

    pub fn ended(attempt: anyerror!Published, cancelled: bool) Outcome {
        const published = attempt catch |err| return if (err == error.LoginInterrupted and cancelled) .cancelled else .{ .failed = .{ .cause = err } };
        return .{ .published = published };
    }
};

pub const Activate = struct {
    intent: selection.Intent,
    defaults: union(enum) { keep, provider: core.Provider, named: *const Receipt } = .keep,
};

serial: u64 = 0,
frozen: ?Frozen = null,
saved: ?Saved = null,
outcome: ?Outcome = null,

pub fn authority(self: *const @This()) ?@import("sign_in_freeze.zig").Frozen {
    const last = self.frozen orelse return null;
    return switch (last.setup) {
        .account => |provider| .{ .account = provider },
        .reuse => .reusable,
        .save, .recheck => if (self.savedReceipt() != null) .saved else null,
    };
}

pub fn savedReceipt(self: *const @This()) ?*const Receipt {
    const publication = if (self.saved) |*last| &last.connection else return null;
    return switch (publication.*) {
        .committed => &publication.committed,
        .unconfirmed => &publication.unconfirmed.receipt,
        .failed => null,
    };
}

pub fn activationPlan(self: *const @This(), connection: *const ?Publication, frozen_: Frozen) ?Activate {
    const launch: landing.Launch = .{
        .source = frozen_.setup,
        .connection = if (connection.*) |*publication| publication.status() else null,
        .set_default = frozen_.set_default,
        .default_saved = if (self.saved) |*saved_| !saved_.needsDefaults() else false,
    };
    const defaults = launch.activation() orelse return null;
    var plan: Activate = .{ .intent = frozen_.intent };
    if (connection.*) |*publication| {
        const receipt = &publication.committed;
        plan.intent.provider = receipt.check.name.slice();
        plan.intent.model = receipt.model.slice();
    }
    plan.defaults = switch (defaults) {
        .keep => .keep,
        .provider => .{ .provider = frozen_.setup.account },
        .named => .{ .named = &connection.*.?.committed },
    };
    return plan;
}

test "a finished attempt is cancelled only when an interrupted sign-in was cancelled, else it failed or published" {
    const Row = struct { attempt: anyerror!Published, cancelled: bool, want: std.meta.Tag(Outcome) };
    for ([_]Row{
        .{ .attempt = error.LoginInterrupted, .cancelled = true, .want = .cancelled },
        .{ .attempt = error.LoginInterrupted, .cancelled = false, .want = .failed },
        .{ .attempt = error.LoginDenied, .cancelled = true, .want = .failed },
        .{ .attempt = error.LoginExpired, .cancelled = false, .want = .failed },
        .{ .attempt = .{ .defaults = {}, .activation = error.ConnectionNotActive }, .cancelled = true, .want = .published },
        .{ .attempt = .{ .defaults = {}, .activation = error.ConnectionNotActive }, .cancelled = false, .want = .published },
    }) |row| {
        const outcome: Outcome = .ended(row.attempt, row.cancelled);
        try std.testing.expectEqual(row.want, std.meta.activeTag(outcome));
        if (outcome == .failed) try std.testing.expectError(outcome.failed.cause, row.attempt);
    }
}

const openai_receipt: Receipt = .{
    .check = .{ .name = @import("provider_route.zig").nameOf(.openai), .expected = .{ .entry = @splat(2) } },
    .model = .{},
};

test "Sign-in saves account defaults only during onboarding" {
    const run: @This() = .{};
    for ([_]core.Provider{ .chatgpt, .codex }) |provider| for ([_]core.Entry{ .onboarding, .{ .add = .{ .named = true } }, .{ .again = .browser }, .{ .again = .device } }) |entry| {
        const plan = run.activationPlan(&@as(?Publication, null), .{ .setup = .{ .account = provider }, .intent = .{}, .set_default = core.State.init(entry).setup().set_default });
        try std.testing.expectEqual(entry == .onboarding, plan.?.defaults == .provider);
    };
}

test "a refused edit or missing or replaced connection asks sign-in to reload" {
    for ([_]host_start.ConnectionPublication{ .reserved, .unchanged, .{ .conflict = null }, .{ .conflict = @as(host_start.SavedRevision, @splat(1)) } }) |answer| {
        try std.testing.expectError(error.ConnectionSuperseded, Publication.fromHost(answer, .{}));
    }
}

test "a failed save leaves no connection to reuse" {
    var run: @This() = .{ .saved = .{ .connection = .{ .committed = openai_receipt } } };
    try std.testing.expect(run.savedReceipt() != null);
    run.saved = .{ .connection = .{ .failed = .{ .cause = error.AccessDenied } } };
    try std.testing.expect(run.savedReceipt() == null);
}

test "a published sign-in reads its connection, default and Host as the facts its landing judges" {
    const started: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined } } } };
    const refused: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
    const adopted: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    const serving: Activation = .{ .binding = .{}, .store = .{} };
    const Row = struct { published: Published, saved: bool, want: landing.Facts, cause: ?anyerror = null };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = started }, .saved = true, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = true } },
        .{ .published = .{ .defaults = {}, .activation = adopted }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = null, .activation = refused, .connection = .{ .committed = openai_receipt } }, .saved = true, .want = .{ .connection = .saved, .default_failed = false, .host = .failed, .saved = true }, .cause = error.HostStartupFailed },
        .{ .published = .{ .defaults = {}, .activation = adopted, .connection = .{ .committed = openai_receipt } }, .saved = false, .want = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = refused }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .failed, .saved = false }, .cause = error.HostStartupFailed },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = error.HostReadinessUnconfirmed }, .saved = false, .want = .{ .connection = null, .default_failed = true, .host = .failed, .saved = false }, .cause = error.HostReadinessUnconfirmed },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .committed = openai_receipt } }, .saved = false, .want = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .unconfirmed = .{ .receipt = openai_receipt, .cause = error.InputOutput } } }, .saved = false, .want = .{ .connection = .uncertain, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .saved = false, .want = .{ .connection = .failed, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied, .cleanup = .{ .cause = error.InputOutput, .key_file = .{} } } } }, .saved = false, .want = .{ .connection = .failed_uncleaned, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
    };
    for (&rows) |*row| {
        try std.testing.expectEqual(row.want, row.published.landed(row.saved));
        switch (row.published.host()) {
            .failed => |cause| try std.testing.expectEqual(row.cause.?, cause),
            .active => |activation| {
                const source = try row.published.activation;
                try std.testing.expectEqual(null, row.cause);
                try std.testing.expectEqual(source.launch != null, activation.launch != null);
            },
        }
    }
}

test "a published sign-in hands on the active Host's activation, marked with the default's failure, only when it connects" {
    const serving: Activation = .{ .binding = .{}, .store = .{} };
    const started: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined } } } };
    const adopted: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    const refused: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
    const Row = struct { published: Published, connected: bool, default_failed: bool = false, launched: bool = false };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .connected = true },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = serving }, .connected = true, .default_failed = true },
        .{ .published = .{ .defaults = {}, .activation = started }, .connected = true, .launched = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .committed = openai_receipt } }, .connected = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .unconfirmed = .{ .receipt = openai_receipt, .cause = error.InputOutput } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = adopted, .connection = .{ .committed = openai_receipt } }, .connected = true, .launched = true },
        .{ .published = .{ .defaults = {}, .activation = refused }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = error.HostReadinessUnconfirmed }, .connected = false },
    };
    for (&rows) |*row| {
        var state: core.State = .{ .page = .{ .saving = .existing } };
        const decision = landing.settle(&state, .{ .screen = .{ .attempt = 0, .outcome = .{ .published = row.published.landed(false) } } });
        try std.testing.expectEqual(row.connected, state.page == .connected);
        if (decision.present.action == .activate) {
            try std.testing.expect(row.connected);
            const activation = row.published.connected(decision.present.action.activate.default_failed);
            try std.testing.expectEqual(row.default_failed, activation.default_failed);
            try std.testing.expectEqual(row.launched, activation.launch != null);
        } else try std.testing.expect(!row.connected);
    }
}

test "Anthropic sign-in activates only confirmed publications and rechecks without rewriting defaults" {
    const check: host_start.PublicationCheck = .{ .name = @import("connection.zig").Name.parse("anthropic").?, .expected = .{ .entry = @splat(1) } };
    var model: protocol.Bounded(protocol.max_model_bytes) = .{};
    try model.set("claude-local");
    var run: @This() = .{};
    const failed: ?Publication = try Publication.fromHost(.{ .failed = .{ .cause = error.AccessDenied } }, model);
    const pending: ?Publication = try Publication.fromHost(.{ .unconfirmed = .{ .check = check, .cause = error.InputOutput } }, model);
    const committed: ?Publication = try Publication.fromHost(.{ .committed = check }, model);
    const named: Frozen = .{ .setup = .{ .save = .{ .change = .{ .anthropic = "synthetic" } } }, .intent = .{ .store = "local" } };
    const add: Frozen = .{ .setup = .recheck, .intent = .{}, .set_default = false };
    const plan = run.activationPlan(&committed, named).?;
    try std.testing.expectEqualStrings("anthropic", plan.intent.provider.?);
    try std.testing.expectEqualStrings("claude-local", plan.intent.model.?);
    try std.testing.expectEqualStrings("local", plan.intent.store.?);
    try std.testing.expect(run.activationPlan(&committed, .{ .setup = .{ .account = .openai }, .intent = .{} }) == null);
    try std.testing.expect(run.activationPlan(&failed, named) == null);
    try std.testing.expect(run.activationPlan(&pending, named) == null);
    try std.testing.expect(Outcome.ended(error.LoginInterrupted, true) == .cancelled);
    const outcome = Outcome.ended(.{ .connection = pending, .defaults = null, .activation = error.ConnectionNotActive }, true);
    try std.testing.expect(landing.Landing.of(outcome.published.landed(false)).keep_connection);
    run.saved = outcome.published.receipt(null);
    try std.testing.expectEqualStrings("claude-local", run.savedReceipt().?.model.slice());
    try std.testing.expect(run.activationPlan(&committed, named).?.defaults == .named);
    try std.testing.expect(run.activationPlan(&committed, add).?.defaults == .keep);
    const active: Activation = .{ .binding = .{}, .store = .{} };
    const adopted: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    for ([_]?Publication{ committed, pending }) |publication| {
        for ([_]?(anyerror!void){ null, {}, error.AccessDenied }, [_]bool{ true, false, true }) |defaults, retry| {
            for ([_]anyerror!Activation{ error.ConnectionNotActive, adopted, active }) |activation| {
                const first: Published = .{ .connection = committed, .defaults = defaults, .activation = activation };
                run.saved = first.receipt(null);
                const recheck: Published = .{ .connection = publication, .defaults = null, .activation = activation };
                const settled = landing.Landing.of(recheck.landed(true));
                try std.testing.expect(settled.keep_connection);
                try std.testing.expectEqual(publication.? == .committed and recheck.host() == .active, settled.input == .connected);
                run.saved = recheck.receipt(run.saved);
                try std.testing.expectEqual(defaults, run.saved.?.defaults);
                try std.testing.expectEqual(retry, run.activationPlan(&committed, named).?.defaults == .named);
            }
        }
    }
}
