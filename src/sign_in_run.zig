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
const Name = @import("connection_name.zig").Name;
pub const Frozen = struct {
    set_default: bool = true,
    intent: selection.Intent,
    setup: union(enum) {
        account: core.Provider,
        reuse,
        save: struct { name: ?Name = null, change: host_start.ConnectionChange },
        recheck,
    },
};
pub const Host = union(landing.Host) { failed: anyerror, pending: Activation, active: Activation };
pub const Settled = struct { landing: landing.Landing, connected: ?Activation };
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
    guided_key: bool = false,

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
            .ready => |ready| if (self.guided_key and ready.adopted) return .{ .pending = activation },
        };
        return .{ .active = activation };
    }

    pub fn settled(self: *const Published, saved: bool) Settled {
        const facts = self.landed(saved);
        const judged: landing.Landing = .of(facts);
        const connected: ?Activation = if (judged.input != .connected) null else switch (self.host()) {
            .active => |active| with_default: {
                var activation = active;
                activation.default_failed = facts.default_failed;
                break :with_default activation;
            },
            .failed, .pending => null,
        };
        return .{ .landing = judged, .connected = connected };
    }

    fn landed(self: *const Published, saved: bool) landing.Facts {
        return .{
            .connection = if (self.connection) |connection| switch (connection) {
                .committed => .saved,
                .unconfirmed => .uncertain,
                .failed => |failure| if (failure.cleanup == null) .failed else .failed_uncleaned,
            } else null,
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

    pub fn ended(attempt: anyerror!Published, cancelled: bool) Outcome {
        const published = attempt catch |err| return if (err == error.LoginInterrupted and cancelled) .cancelled else .{ .failed = .{ .cause = err } };
        return .{ .published = published };
    }
};

pub const Activate = struct {
    intent: selection.Intent,
    defaults: union(enum) { keep, provider: core.Provider, named: *const Receipt } = .keep,
};

frozen: ?Frozen = null,
saved: ?Saved = null,
outcome: ?Outcome = null,

pub fn savedReceipt(self: *const @This()) ?*const Receipt {
    const publication = if (self.saved) |*last| &last.connection else return null;
    return switch (publication.*) {
        .committed => &publication.committed,
        .unconfirmed => &publication.unconfirmed.receipt,
        .failed => null,
    };
}

pub fn activationPlan(self: *const @This(), connection: *const ?Publication, frozen_: Frozen) ?Activate {
    const committed = if (connection.*) |*publication| switch (publication.*) {
        .committed => &publication.committed,
        .unconfirmed, .failed => return null,
    } else null;
    var plan: Activate = .{ .intent = frozen_.intent };
    switch (frozen_.setup) {
        .account => |provider| {
            if (committed != null) return null;
            if (frozen_.set_default) plan.defaults = .{ .provider = provider };
        },
        .reuse => if (committed != null) return null,
        .save, .recheck => {
            const receipt = committed orelse return null;
            plan.intent.provider = receipt.check.name.slice();
            plan.intent.model = receipt.model.slice();
            if (frozen_.set_default and (self.saved == null or self.saved.?.needsDefaults())) plan.defaults = .{ .named = receipt };
        },
    }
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
    const pending: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    const serving: Activation = .{ .binding = .{}, .store = .{} };
    const Row = struct { published: Published, saved: bool, want: landing.Facts, cause: ?anyerror = null };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = started }, .saved = true, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = true } },
        .{ .published = .{ .defaults = {}, .activation = pending }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = null, .activation = pending, .guided_key = true }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .pending, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = pending, .guided_key = true, .connection = .{ .committed = openai_receipt } }, .saved = false, .want = .{ .connection = .saved, .default_failed = false, .host = .pending, .saved = false } },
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
            .pending, .active => |activation| {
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
    const pending: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    const refused: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
    const Row = struct { published: Published, connected: bool, default_failed: bool = false, launched: bool = false };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .connected = true },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = serving }, .connected = true, .default_failed = true },
        .{ .published = .{ .defaults = {}, .activation = started }, .connected = true, .launched = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .committed = openai_receipt } }, .connected = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .unconfirmed = .{ .receipt = openai_receipt, .cause = error.InputOutput } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = pending, .guided_key = true, .connection = .{ .committed = openai_receipt } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = refused }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = error.HostReadinessUnconfirmed }, .connected = false },
    };
    for (&rows) |*row| {
        const settled = row.published.settled(false);
        try std.testing.expectEqual(row.connected, settled.landing.input == .connected);
        if (settled.connected) |activation| {
            try std.testing.expect(row.connected);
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
    try std.testing.expect(outcome.published.settled(false).landing.keep_connection);
    run.saved = outcome.published.receipt(null);
    try std.testing.expectEqualStrings("claude-local", run.savedReceipt().?.model.slice());
    try std.testing.expect(run.activationPlan(&committed, named).?.defaults == .named);
    try std.testing.expect(run.activationPlan(&committed, add).?.defaults == .keep);
    const active: Activation = .{ .binding = .{}, .store = .{} };
    const waiting: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined, .adopted = true } } } };
    for ([_]?Publication{ committed, pending }) |publication| {
        for ([_]?(anyerror!void){ null, {}, error.AccessDenied }, [_]bool{ true, false, true }) |defaults, retry| {
            for ([_]anyerror!Activation{ error.ConnectionNotActive, waiting, active }) |activation| {
                const first: Published = .{ .guided_key = true, .connection = committed, .defaults = defaults, .activation = activation };
                run.saved = first.receipt(null);
                const recheck: Published = .{ .guided_key = true, .connection = publication, .defaults = null, .activation = activation };
                const settled = recheck.settled(true);
                try std.testing.expect(settled.landing.keep_connection);
                try std.testing.expectEqual(publication.? == .committed and recheck.host() == .active, settled.connected != null);
                run.saved = recheck.receipt(run.saved);
                try std.testing.expectEqual(defaults, run.saved.?.defaults);
                try std.testing.expectEqual(retry, run.activationPlan(&committed, named).?.defaults == .named);
            }
        }
    }
}
