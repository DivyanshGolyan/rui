const std = @import("std");
const core = @import("sign_in.zig");
const preparation = @import("sign_in_freeze.zig");
const Failure = core.Failure;
const Input = core.Input;

pub const Connection = enum { saved, uncertain, failed, failed_uncleaned };
pub const Host = enum { failed, active };
pub const Facts = struct { connection: ?Connection, default_failed: bool, host: Host, saved: bool };

pub const Resources = struct {
    worker: bool = false,
    publishing: bool = false,
    form: bool = false,
    frozen: ?preparation.Frozen = null,
};

pub const Capture = union(enum) { account: core.Provider, form, recheck, reuse };

pub const Choice = union(enum) {
    stale,
    publishing,
    unavailable,
    ready: struct {
        next: core.State,
        effect: core.Effect,
        activation: core.Activation,
        replace_form: bool,
        freeze: ?Capture,
    },
};

pub fn choose(state: core.State, drawn: @FieldType(Input, "activate"), resources: Resources) Choice {
    if (!state.matches(drawn.attempt, drawn.page)) return .stale;
    var next = state;
    var effect = next.step(.{ .activate = drawn });
    const replace_form = drawn.action == .choose;
    const activation: core.Activation = .of(effect, .{
        .leaves = state.page,
        .reaches = next.page,
        .worker = resources.worker,
        .publishing = resources.publishing,
        .form = resources.form and !replace_form,
    });
    if (activation.refuse_cancel) return .publishing;
    if (effect == .cancel and !resources.worker) effect = next.step(.cancelled);
    const freeze: ?Capture = if (effect == .start) switch (preparation.freeze(effect.start, drawn.action, resources.frozen)) {
        .nothing => return .unavailable,
        .form => .form,
        .account => |provider| .{ .account = provider },
        .again => if (resources.frozen.? == .saved) .recheck else .reuse,
    } else null;
    return .{ .ready = .{ .next = next, .effect = effect, .activation = activation, .replace_form = replace_form, .freeze = freeze } };
}

pub const Launch = struct {
    source: std.meta.Tag(preparation.Setup),
    connection: ?Connection,
    set_default: bool,
    default_saved: bool,

    pub const Defaults = enum { keep, provider, named };

    pub fn activation(self: Launch) ?Defaults {
        return switch (self.source) {
            .account => if (self.connection != null) null else if (self.set_default) .provider else .keep,
            .reuse => if (self.connection != null) null else .keep,
            .save, .recheck => if (self.connection != .saved) null else if (self.set_default and !self.default_saved) .named else .keep,
        };
    }
};

pub const Issue = enum {
    uncertain,
    failed,
    failed_uncleaned,
    superseded,

    pub fn words(self: Issue) []const u8 {
        return switch (self) {
            .uncertain => "Settings publication unconfirmed. Recheck before using this connection.",
            .failed => "Connection not saved. Edit the fields and retry.",
            .failed_uncleaned => "Connection not saved. Private key cleanup unconfirmed; exiting Rui prints its path.",
            .superseded => "Connection settings changed. Retry to reload them before connecting.",
        };
    }
};

pub const Landing = struct {
    input: Input,
    keep_connection: bool,
    issue: ?Issue,

    pub fn of(facts: Facts) Landing {
        const keep = if (facts.connection) |connection| switch (connection) {
            .saved => true,
            .uncertain => return .{ .input = .pending, .keep_connection = true, .issue = .uncertain },
            .failed => return .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = .failed },
            .failed_uncleaned => return .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = .failed_uncleaned },
        } else false;
        return switch (facts.host) {
            .failed => .{ .input = if (facts.saved or keep) .pending else .{ .failed = Failure.hostDown(facts.default_failed) }, .keep_connection = keep, .issue = null },
            .active => .{ .input = .connected, .keep_connection = keep, .issue = null },
        };
    }
};

pub const Outcome = union(enum) { cancelled, failed: Failure, published: Facts };
pub const Event = union(enum) {
    screen: struct { attempt: u64, outcome: Outcome },
    form_failed,
    departure,
};
pub const Decision = union(enum) {
    retain,
    report,
    present: struct {
        receipt: enum { unchanged, keep, discard } = .unchanged,
        issue: ?Issue = null,
        action: union(enum) { none, close, activate: struct { default_failed: bool } } = .none,
    },
};

pub fn settle(state: *core.State, event: Event) Decision {
    switch (event) {
        .departure => {
            state.* = .{ .attempt = state.attempt };
            return .report;
        },
        .form_failed => {
            if (state.page != .api) return .retain;
            _ = state.step(.{ .failed = .settings });
            return .{ .present = .{ .receipt = .discard } };
        },
        .screen => |result| {
            if (state.attempt != result.attempt or state.cancellationTarget() == null) return .retain;
            var present: @FieldType(Decision, "present") = .{};
            const input: Input = switch (result.outcome) {
                .cancelled => .cancelled,
                .failed => |failure| failed: {
                    if (failure == .superseded) {
                        present.receipt = .discard;
                        present.issue = .superseded;
                    }
                    break :failed .{ .failed = failure };
                },
                .published => |facts| published: {
                    const landing = Landing.of(facts);
                    if (landing.keep_connection) present.receipt = .keep;
                    present.issue = landing.issue;
                    if (landing.input == .connected) present.action = .{ .activate = .{ .default_failed = facts.default_failed } };
                    break :published landing.input;
                },
            };
            if (state.step(input) == .close) present.action = .close;
            return .{ .present = present };
        },
    }
}

test "a published sign-in keeps a saved or unconfirmed connection, fails on an unsaved one, and connects only an active Host" {
    const Row = struct { facts: Facts, want: Landing };
    const rows = [_]Row{
        .{ .facts = .{ .connection = null, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .connected, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .active, .saved = true }, .want = .{ .input = .connected, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .connected, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = false, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .host }, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .defaults_and_host }, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = null, .default_failed = true, .host = .failed, .saved = true }, .want = .{ .input = .pending, .keep_connection = false, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = false, .host = .failed, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = .saved, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = null } },
        .{ .facts = .{ .connection = .uncertain, .default_failed = false, .host = .active, .saved = false }, .want = .{ .input = .pending, .keep_connection = true, .issue = .uncertain } },
        .{ .facts = .{ .connection = .uncertain, .default_failed = true, .host = .failed, .saved = true }, .want = .{ .input = .pending, .keep_connection = true, .issue = .uncertain } },
        .{ .facts = .{ .connection = .failed, .default_failed = false, .host = .active, .saved = true }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = .failed } },
        .{ .facts = .{ .connection = .failed, .default_failed = true, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = .failed } },
        .{ .facts = .{ .connection = .failed_uncleaned, .default_failed = false, .host = .failed, .saved = false }, .want = .{ .input = .{ .failed = .settings }, .keep_connection = false, .issue = .failed_uncleaned } },
    };
    for (rows) |row| {
        const landing = Landing.of(row.facts);
        try std.testing.expectEqual(row.want.input, landing.input);
        try std.testing.expectEqual(row.want.keep_connection, landing.keep_connection);
        try std.testing.expectEqual(row.want.issue, landing.issue);
    }
}

fn act(state: *core.State, action: core.Action, resources: Resources) Choice {
    const choice = choose(state.*, .{ .attempt = state.attemptNumber(), .page = state.current(), .action = action }, resources);
    if (choice == .ready) state.* = choice.ready.next;
    return choice;
}

fn complete(state: *core.State, attempt: u64, outcome: Outcome) Decision {
    return settle(state, .{ .screen = .{ .attempt = attempt, .outcome = outcome } });
}

test "Sign-in keeps the selected method on cancellation and delivers a publication only once to its own attempt" {
    const worker: Resources = .{ .worker = true };
    const active: Outcome = .{ .published = .{ .connection = null, .host = .active, .default_failed = true, .saved = false } };
    for (std.enums.values(core.Method)) |method| {
        var state: core.State = .init(.{ .again = method });
        const start = act(&state, .{ .method = method }, .{}).ready;
        try std.testing.expectEqual(if (method == .browser) core.Attempt.browser else .device, start.effect.start);
        try std.testing.expectEqual(core.Effect.cancel, act(&state, .back, worker).ready.effect);
        try std.testing.expectEqual(core.Effect.none, act(&state, .back, worker).ready.effect);
        try std.testing.expect(complete(&state, start.next.attempt, .cancelled).present.action == .none);
        try std.testing.expectEqual(if (method == .browser) core.Control.browser else .device, state.focused().?);
        const retry = act(&state, .{ .method = method }, .{}).ready;
        try std.testing.expect(retry.effect == .start and retry.next.attempt != start.next.attempt);
        try std.testing.expect(complete(&state, start.next.attempt, active) == .retain);
        try std.testing.expect(act(&state, .back, .{ .worker = true, .publishing = true }) == .publishing);
        try std.testing.expectEqual(core.Effect.cancel, act(&state, .switch_method, worker).ready.effect);
        try std.testing.expect(complete(&state, retry.next.attempt, active).present.action.activate.default_failed);
        try std.testing.expect(state.current() == .connected);
        try std.testing.expect(complete(&state, retry.next.attempt, active) == .retain);
    }
}

test "Sign-in does not use an uncertain connection before a matching recheck and drops superseded authority" {
    const saved: Resources = .{ .form = true, .frozen = .saved };
    const pending: Outcome = .{ .published = .{ .connection = .uncertain, .default_failed = false, .host = .active, .saved = false } };
    const confirmed: Outcome = .{ .published = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = true } };
    var state: core.State = .{};
    try std.testing.expect(act(&state, .{ .choose = .api_key }, .{}).ready.activation.open_form);
    const start = act(&state, .connect, .{ .form = true }).ready;
    try std.testing.expect(start.freeze.? == .form and start.effect.start == .key);
    var cancelled = state;
    try std.testing.expect(complete(&cancelled, start.next.attempt, .cancelled).present.action == .none);
    try std.testing.expect(cancelled.current() == .account);
    try std.testing.expect(complete(&cancelled, start.next.attempt, confirmed) == .retain);
    const result = complete(&state, start.next.attempt, pending).present;
    try std.testing.expect(result.receipt == .keep and result.action == .none and state.current() == .pending);
    try std.testing.expect(act(&state, .recheck, .{}) == .unavailable);
    const recheck = act(&state, .recheck, saved).ready;
    try std.testing.expect(recheck.activation.stage_receipt and recheck.freeze.? == .recheck and recheck.effect.start == .recheck);
    try std.testing.expect(complete(&state, start.next.attempt, confirmed) == .retain);
    try std.testing.expect(complete(&state, recheck.next.attempt, .{ .failed = .settings }).present.receipt == .unchanged);
    const retry = act(&state, .retry, saved).ready;
    try std.testing.expect(retry.freeze.? == .recheck and retry.effect.start == .recheck);
    var replaced = state;
    try std.testing.expect(complete(&replaced, retry.next.attempt, .{ .failed = .superseded }).present.receipt == .discard);
    const reload = act(&replaced, .retry, .{}).ready;
    try std.testing.expect(reload.activation.open_form and reload.effect == .none);
    try std.testing.expect(complete(&state, retry.next.attempt, confirmed).present.action == .activate);
    try std.testing.expect(complete(&state, retry.next.attempt, confirmed) == .retain);
}

test "Sign-in departure reports the original result without reopening the dialog or activating its Host" {
    var state: core.State = .init(.{ .add = .{ .named = true } });
    _ = act(&state, .{ .choose = .subscription }, .{});
    const start = act(&state, .{ .method = .device }, .{}).ready;
    try std.testing.expectEqual(core.Effect.cancel, act(&state, .close, .{ .worker = true }).ready.effect);
    var dismissed = state;
    try std.testing.expect(complete(&dismissed, start.next.attempt, .cancelled).present.action == .close);
    try std.testing.expect(settle(&state, .departure) == .report);
    const late: Outcome = .{ .published = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } };
    try std.testing.expect(complete(&state, start.next.attempt, late) == .retain);
    try std.testing.expect(complete(&dismissed, start.next.attempt, late) == .retain);
}

test "Sign-in launches only confirmed connections and saves the named default at most once" {
    var launch: Launch = .{ .source = .save, .connection = null, .set_default = true, .default_saved = false };
    for ([_]?Connection{ null, .uncertain, .failed, .failed_uncleaned }) |connection| {
        launch.connection = connection;
        try std.testing.expectEqual(null, launch.activation());
    }
    launch.source = .recheck;
    launch.connection = .saved;
    try std.testing.expectEqual(Launch.Defaults.named, launch.activation().?);
    launch.default_saved = true;
    try std.testing.expectEqual(Launch.Defaults.keep, launch.activation().?);
}
