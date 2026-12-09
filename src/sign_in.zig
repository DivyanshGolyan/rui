const std = @import("std");
pub const Provider = @import("provider_name.zig").Provider;
pub const Readinesses = @import("provider_selection.zig").Readinesses;
pub const Account = enum { chatgpt, api_key };
pub const Method = enum { browser, device };
pub const Field = enum { base, key, model };
pub const Control = enum { chatgpt, api_key, browser, device, reuse, base, key, model, connect, link, callback, copy_code, open_page, copy_url, switch_method, back, retry, recheck, pause_command, start_command, close };
pub const Attempt = enum {
    browser,
    device,
    key,
    existing,
    recheck,

    /// Whether this attempt keeps the connection a previous API attempt saved: only a retry or recheck of what was
    /// last frozen for OpenAI does. A new key, or any ChatGPT or Codex attempt, starts without it.
    /// `frozen` is the provider the last attempt was frozen for, null when none was.
    pub fn keepsSaved(self: Attempt, frozen: ?Provider) bool {
        const provider = frozen orelse return false;
        return self != .key and provider == .openai;
    }
};
/// The API form's fields whose pasted text was refused and not yet acknowledged.
pub const Refused = struct {
    fields: std.EnumSet(Field) = .empty,

    /// The field Connect stops at, names and moves focus to: the first refused one in the form's order.
    pub fn first(self: Refused) ?Field {
        var fields = self.fields.iterator();
        return fields.next();
    }
};
pub const Failure = enum {
    expired,
    denied,
    unreachable_service,
    answer,
    plan,
    host_id,
    login,
    defaults,
    host,
    defaults_and_host,
    settings,
    superseded,
    uncertain,
    pub fn saved(self: Failure) bool {
        return switch (self) {
            .defaults, .host, .defaults_and_host, .uncertain => true,
            else => false,
        };
    }

    /// What the page and the departure report say about this failure.
    pub fn words(self: Failure) []const u8 {
        return switch (self) {
            .expired => "ChatGPT sign-in expired. Retry or choose another method.",
            .denied => "ChatGPT sign-in denied.",
            .unreachable_service => "Couldn't reach ChatGPT.",
            .answer => "Sign-in answer not valid.",
            .plan => "Plan use not allowed.",
            .host_id => "Unusable ~/.config/rui/host-id.",
            .login => "Sign-in failed.",
            .defaults => "Sign-in saved; couldn't save default.",
            .host => "Sign-in saved; Host didn't start.",
            .defaults_and_host => "Sign-in saved; default not saved; Host didn't start.",
            .settings => "Connection not saved.",
            .superseded => "Connection settings changed. Retry to reload the API form.",
            .uncertain => "Settings publication unconfirmed.",
        };
    }
};
pub const Destination = enum { account, method, close };
pub const Page = union(enum) {
    account,
    method,
    api,
    browser,
    device,
    stopping: Destination,
    saving: Attempt,
    failed: struct { failure: Failure, retry: Attempt },
    pending,
    connected,
};
pub const Code = @import("bounded.zig").Bounded(64);
pub const Link = []const u8;
/// What a sign-in screen draws from: the worker's reported code and browser link, and saved-login readiness.
pub const Seen = struct {
    code: Code = .{},
    browser_link: Link = "",
    browser_typed: usize = 0,
    browser_checking: bool = false,
    browser_stray: bool = false,
    readiness: Readinesses = Readinesses.initFill(.missing),
};
pub const Action = union(enum) {
    choose: Account,
    method: Method,
    reuse: Provider,
    field: Field,
    connect,
    callback,
    copy: Code,
    open: Link,
    copy_url: Link,
    command: []const u8,
    switch_method,
    back,
    retry,
    recheck,
    close,
};
/// What the person saw when a key arrived: the attempt and page last drawn, and the control drawn focused with its
/// action. Keys act on what was drawn, so a key that arrives before the next draw cannot act on a page or control the
/// person has not seen. The screen builds it from its layout for each key and keeps none.
pub const Shown = struct {
    attempt: u64,
    page: std.meta.Tag(Page),
    focused: ?struct { control: Control, action: Action },

    /// Whether this draw is of the attempt and page the person is on now.
    pub fn current(self: Shown, state: State) bool {
        return self.attempt == state.attempt and self.page == std.meta.activeTag(state.page);
    }

    /// The action Enter takes: the drawn focused control's, while the draw is current and focus has not moved since.
    pub fn focusedAction(self: Shown, state: State) ?Action {
        if (!self.current(state)) return null;
        const focused = self.focused orelse return null;
        return if (focused.control == state.focus) focused.action else null;
    }

    /// Whether keys may edit the API form: on a current draw of the API page, while no worker reads the frozen form.
    pub fn formEditable(self: Shown, state: State, worker_running: bool) bool {
        return self.current(state) and self.page == .api and !worker_running;
    }

    /// The field typing and pastes go to: the focused field, while the form is editable.
    pub fn activeField(self: Shown, state: State, worker_running: bool) ?Field {
        if (!self.formEditable(state, worker_running)) return null;
        const action = self.focusedAction(state) orelse return null;
        return if (action == .field) action.field else null;
    }

    /// Whether the callback address is the drawn focused control.
    pub fn onCallback(self: Shown, state: State) bool {
        const action = self.focusedAction(state) orelse return false;
        return action == .callback;
    }

    /// Where a paste starting now goes: the active field, else the callback address, else nowhere.
    pub fn pasteTarget(self: Shown, state: State, worker_running: bool) Paste {
        if (self.activeField(state, worker_running)) |field| return .{ .field = field };
        return if (self.onCallback(state)) .callback else .ignore;
    }
};
pub const Input = union(enum) {
    activate: struct { attempt: u64, page: std.meta.Tag(Page), action: Action },
    move: bool,
    cancelled,
    failed: Failure,
    pending,
    connected,
    invalid: Field,
};
/// Where the bytes of an open bracketed paste go. Focus loss mid-paste ignores the rest of it.
pub const Paste = union(enum) {
    none,
    ignore,
    field: Field,
    callback,
    /// paste_start carries the target the focus gives this paste.
    pub const Event = union(enum) { reset, focus_out, paste_start: Paste, paste_end };
    pub fn next(self: Paste, what: Event) Paste {
        return switch (what) {
            .reset, .paste_end => .none,
            .focus_out => if (self == .none) .none else .ignore,
            .paste_start => |target| target,
        };
    }
};
pub const Effect = union(enum) { none, start: Attempt, cancel, close, copy: Code, copy_text: []const u8, open: Link, callback };
/// What the sign-in screen does around an activation's effect, judged from the page the person leaves, the page the
/// activation reaches, and the worker and form the screen holds.
pub const Activation = struct {
    /// A cancel is refused while the worker publishes: its saved result cannot be cancelled.
    refuse_cancel: bool,
    /// A start or the API form's first opening keeps the last run's receipt before anything replaces it.
    stage_receipt: bool,
    /// The API page maps its form on the first visit.
    open_form: bool,
    /// Leaving the API page wipes the key typed there, unless the activation starts the run that reads it.
    wipe_key: bool,

    pub const Facts = struct { leaves: std.meta.Tag(Page), reaches: std.meta.Tag(Page), worker: bool, publishing: bool, form: bool };

    pub fn of(effect: std.meta.Tag(Effect), facts: Facts) Activation {
        const open_form = facts.reaches == .api and !facts.form;
        return .{
            .refuse_cancel = effect == .cancel and facts.worker and facts.publishing,
            .stage_receipt = effect == .start or open_form,
            .open_form = open_form,
            .wipe_key = facts.leaves == .api and facts.reaches != .api and effect != .start,
        };
    }
};

test "an activation refuses a cancel during publication, keeps the receipt before a start or the form, and wipes a left key" {
    const Row = struct { effect: std.meta.Tag(Effect), facts: Activation.Facts, expected: Activation };
    const rest: Activation.Facts = .{ .leaves = .account, .reaches = .account, .worker = false, .publishing = false, .form = false };
    const none: Activation = .{ .refuse_cancel = false, .stage_receipt = false, .open_form = false, .wipe_key = false };
    const rows = [_]Row{
        .{ .effect = .none, .facts = rest, .expected = none },
        .{ .effect = .cancel, .facts = .{ .leaves = .browser, .reaches = .stopping, .worker = true, .publishing = true, .form = false }, .expected = .{ .refuse_cancel = true, .stage_receipt = false, .open_form = false, .wipe_key = false } },
        .{ .effect = .cancel, .facts = .{ .leaves = .browser, .reaches = .stopping, .worker = true, .publishing = false, .form = false }, .expected = none },
        // A publishing gate left with no worker refuses nothing.
        .{ .effect = .cancel, .facts = .{ .leaves = .browser, .reaches = .stopping, .worker = false, .publishing = true, .form = false }, .expected = none },
        .{ .effect = .close, .facts = .{ .leaves = .saving, .reaches = .saving, .worker = true, .publishing = true, .form = false }, .expected = none },
        .{ .effect = .start, .facts = .{ .leaves = .method, .reaches = .browser, .worker = false, .publishing = false, .form = false }, .expected = .{ .refuse_cancel = false, .stage_receipt = true, .open_form = false, .wipe_key = false } },
        // Connect leaves the API page for saving, and the run reads the key, so the key stays.
        .{ .effect = .start, .facts = .{ .leaves = .api, .reaches = .saving, .worker = false, .publishing = false, .form = true }, .expected = .{ .refuse_cancel = false, .stage_receipt = true, .open_form = false, .wipe_key = false } },
        .{ .effect = .none, .facts = .{ .leaves = .account, .reaches = .api, .worker = false, .publishing = false, .form = false }, .expected = .{ .refuse_cancel = false, .stage_receipt = true, .open_form = true, .wipe_key = false } },
        .{ .effect = .none, .facts = .{ .leaves = .account, .reaches = .api, .worker = false, .publishing = false, .form = true }, .expected = none },
        .{ .effect = .none, .facts = .{ .leaves = .api, .reaches = .api, .worker = false, .publishing = false, .form = true }, .expected = none },
        .{ .effect = .none, .facts = .{ .leaves = .api, .reaches = .account, .worker = false, .publishing = false, .form = true }, .expected = .{ .refuse_cancel = false, .stage_receipt = false, .open_form = false, .wipe_key = true } },
        .{ .effect = .close, .facts = .{ .leaves = .api, .reaches = .api, .worker = false, .publishing = false, .form = true }, .expected = none },
        .{ .effect = .start, .facts = .{ .leaves = .failed, .reaches = .api, .worker = false, .publishing = false, .form = false }, .expected = .{ .refuse_cancel = false, .stage_receipt = true, .open_form = true, .wipe_key = false } },
    };
    for (rows) |row| try std.testing.expectEqual(row.expected, Activation.of(row.effect, row.facts));
}

pub const State = struct {
    page: Page = .account,
    attempt: u64 = 0,
    focus: Control = .chatgpt,

    /// The page the person is on.
    pub fn current(self: State) Page {
        return self.page;
    }

    /// The control the person is on.
    pub fn focused(self: State) Control {
        return self.focus;
    }

    /// Counts the sign-in attempts started, so a stale draw or answer is recognised.
    pub fn attemptNumber(self: State) u64 {
        return self.attempt;
    }

    pub fn controls(self: State) []const Control {
        return switch (self.page) {
            .account => &.{ .chatgpt, .api_key, .close },
            .method => &.{ .browser, .device, .reuse, .back },
            .api => &.{ .base, .key, .model, .connect, .back },
            .browser => &.{ .link, .callback, .open_page, .copy_url, .switch_method, .back },
            .device => &.{ .link, .copy_code, .open_page, .switch_method, .back },
            .stopping, .saving => &.{.back},
            .failed => &.{ .retry, .back },
            .pending => &.{ .pause_command, .start_command, .recheck, .back, .close },
            .connected => &.{.close},
        };
    }

    fn show(self: *State, page: Page, focus: Control) void {
        self.page = page;
        self.focus = focus;
    }

    fn start(self: *State, attempt: Attempt) Effect {
        self.attempt +%= 1;
        self.show(switch (attempt) {
            .browser => .browser,
            .device => .device,
            else => .{ .saving = attempt },
        }, switch (attempt) {
            .browser => .callback,
            .device => .copy_code,
            else => .back,
        });
        return .{ .start = attempt };
    }

    pub fn step(self: *State, input: Input) Effect {
        switch (input) {
            .move => |forward| {
                const controls_ = self.controls();
                const at = std.mem.indexOfScalar(Control, controls_, self.focus) orelse 0;
                self.focus = controls_[if (forward) (at + 1) % controls_.len else (at + controls_.len - 1) % controls_.len];
                return .none;
            },
            .cancelled => {
                if (self.page == .stopping) switch (self.page.stopping) {
                    .account => self.show(.account, .chatgpt),
                    .method => self.show(.method, .browser),
                    .close => {
                        self.show(.account, .chatgpt);
                        return .close;
                    },
                };
            },
            .failed => |failure| {
                if (self.page == .stopping and !failure.saved()) return self.step(.cancelled);
                const retry: Attempt = if (failure.saved()) .existing else if (failure == .superseded) .key else switch (self.page) {
                    .api => .key,
                    .browser => .browser,
                    .device => .device,
                    .saving => |attempt| attempt,
                    else => .existing,
                };
                self.show(.{ .failed = .{ .failure = failure, .retry = retry } }, .retry);
            },
            .pending => self.show(.pending, .recheck),
            .connected => self.show(.connected, .close),
            .invalid => |field| self.show(.api, switch (field) {
                .base => .base,
                .key => .key,
                .model => .model,
            }),
            .activate => |drawn| {
                if (drawn.attempt != self.attempt or drawn.page != std.meta.activeTag(self.page)) return .none;
                switch (drawn.action) {
                    .choose => |account| if (self.page == .account) {
                        self.show(if (account == .chatgpt) .method else .api, if (account == .chatgpt) .browser else .key);
                    },
                    .method => |method| if (self.page == .method) return self.start(if (method == .browser) .browser else .device),
                    .reuse => if (self.page == .method) return self.start(.existing),
                    .field => |field| if (self.page == .api) {
                        self.focus = switch (field) {
                            .base => .base,
                            .key => .key,
                            .model => .model,
                        };
                    },
                    .connect => if (self.page == .api) return self.start(.key),
                    .callback => if (self.page == .browser) return .callback,
                    .copy => |code| if (self.page == .device and code.len != 0) return .{ .copy = code },
                    .open => |link| if ((self.page == .device or self.page == .browser) and link.len != 0) return .{ .open = link },
                    .copy_url => |link| if (self.page == .browser and link.len != 0) return .{ .copy_text = link },
                    .command => |text| if (self.page == .pending) return .{ .copy_text = text },
                    .switch_method => if (self.page == .browser or self.page == .device) {
                        self.show(.{ .stopping = .method }, .back);
                        return .cancel;
                    },
                    .retry => if (self.page == .failed) {
                        const attempt = self.page.failed.retry;
                        if (attempt == .key) self.show(.api, .key) else return self.start(attempt);
                    },
                    .recheck => if (self.page == .pending) return self.start(.recheck),
                    .back, .close => switch (self.page) {
                        .account, .connected => return .close,
                        .pending => if (drawn.action == .close) return .close else self.show(.account, .chatgpt),
                        .method, .api, .failed => self.show(.account, .chatgpt),
                        .browser, .device, .saving => {
                            const destination: Destination = if (drawn.action == .close) .close else if (self.page == .saving and (self.page.saving == .key or self.page.saving == .recheck)) .account else .method;
                            self.show(.{ .stopping = destination }, .back);
                            return .cancel;
                        },
                        .stopping => {},
                    },
                }
            },
        }
        return .none;
    }
};

fn act(state: *State, action: Action) Effect {
    return state.step(.{ .activate = .{ .attempt = state.attempt, .page = std.meta.activeTag(state.page), .action = action } });
}

test "SUI-235 Sign-in paste transition over every paste state and event" {
    const states = [_]Paste{ .none, .ignore, .{ .field = .base }, .{ .field = .key }, .{ .field = .model }, .callback };
    const Row = struct { event: Paste.Event, expect: [states.len]Paste };
    const rows = [_]Row{
        .{ .event = .reset, .expect = .{ .none, .none, .none, .none, .none, .none } },
        .{ .event = .paste_end, .expect = .{ .none, .none, .none, .none, .none, .none } },
        .{ .event = .focus_out, .expect = .{ .none, .ignore, .ignore, .ignore, .ignore, .ignore } },
        .{ .event = .{ .paste_start = .callback }, .expect = .{ .callback, .callback, .callback, .callback, .callback, .callback } },
        .{ .event = .{ .paste_start = .{ .field = .key } }, .expect = .{ .{ .field = .key }, .{ .field = .key }, .{ .field = .key }, .{ .field = .key }, .{ .field = .key }, .{ .field = .key } } },
        .{ .event = .{ .paste_start = .ignore }, .expect = .{ .ignore, .ignore, .ignore, .ignore, .ignore, .ignore } },
    };
    var covered = std.EnumSet(std.meta.Tag(Paste.Event)).empty;
    for (rows) |row| {
        covered.insert(std.meta.activeTag(row.event));
        for (states, row.expect) |state, expected| try std.testing.expectEqual(expected, state.next(row.event));
    }
    try std.testing.expect(covered.eql(.full));
}

test "SUI-8 Sign-in guided cancellation settles publication" {
    var state: State = .{};
    try std.testing.expectEqual(Effect.none, act(&state, .{ .choose = .chatgpt }));
    try std.testing.expectEqual(@as(Attempt, .browser), act(&state, .{ .method = .browser }).start);
    const attempt = state.attempt;
    try std.testing.expectEqual(Effect.cancel, act(&state, .switch_method));
    try std.testing.expectEqual(Effect.none, state.step(.{ .failed = .expired }));
    try std.testing.expect(state.page == .method);
    _ = act(&state, .{ .method = .device });
    var code: Code = .{};
    try code.set("OLD-CODE");
    try std.testing.expectEqual(Effect.none, state.step(.{ .activate = .{ .attempt = attempt, .page = .device, .action = .{ .copy = code } } }));
    try std.testing.expectEqualStrings("OLD-CODE", act(&state, .{ .copy = code }).copy.slice());
    _ = act(&state, .back);
    _ = state.step(.connected);
    try std.testing.expect(state.page == .connected);
}

test "SUI-6 Sign-in controls reject stale pages and attempts for every action" {
    const pages_ = [_]Page{ .account, .method, .api, .browser, .device, .{ .stopping = .method }, .{ .saving = .key }, .{ .failed = .{ .failure = .login, .retry = .browser } }, .pending, .connected };
    var code: Code = .{};
    try code.set("SYNTHETIC");
    const actions = [_]Action{ .{ .choose = .api_key }, .{ .method = .device }, .{ .reuse = .chatgpt }, .{ .field = .key }, .connect, .callback, .{ .copy = code }, .{ .copy_url = "https://example.invalid/?a=1&b=2" }, .{ .open = "https://example.invalid/" }, .{ .command = "synthetic" }, .recheck, .retry, .switch_method, .back, .close };
    for (pages_) |page| {
        var state: State = .{ .page = page, .attempt = 7 };
        state.focus = state.controls()[0];
        const first = state.focus;
        for (0..state.controls().len) |_| _ = state.step(.{ .move = true });
        try std.testing.expectEqual(first, state.focus);
        for (0..state.controls().len) |_| _ = state.step(.{ .move = false });
        try std.testing.expectEqual(first, state.focus);
        for (actions) |action| {
            try std.testing.expectEqual(Effect.none, state.step(.{ .activate = .{ .attempt = 6, .page = std.meta.activeTag(page), .action = action } }));
            for (pages_) |drawn_page| {
                if (std.meta.activeTag(drawn_page) == std.meta.activeTag(page)) continue;
                try std.testing.expectEqual(Effect.none, state.step(.{ .activate = .{ .attempt = 7, .page = std.meta.activeTag(drawn_page), .action = action } }));
            }
            try std.testing.expectEqual(std.meta.activeTag(page), std.meta.activeTag(state.page));
            try std.testing.expectEqual(first, state.focus);
        }
        for ([_]Action{ .{ .copy_url = "" }, .{ .copy = .{} } }) |empty| try std.testing.expectEqual(Effect.none, act(&state, empty));
        const effect = act(&state, .{ .copy_url = "full-url" });
        if (page == .browser) try std.testing.expectEqualStrings("full-url", effect.copy_text) else try std.testing.expectEqual(Effect.none, effect);
        const device_effect = act(&state, .{ .copy = code });
        if (page == .device) try std.testing.expectEqualStrings(code.slice(), device_effect.copy.slice()) else try std.testing.expectEqual(Effect.none, device_effect);
    }
}

test "Sign-in API setup and superseded connection retries reload the form instead of starting with stale authority" {
    var setup: State = .{ .page = .api, .focus = .key };
    _ = setup.step(.{ .failed = .settings });
    try std.testing.expect(setup.page == .failed and setup.page.failed.retry == .key);
    try std.testing.expectEqual(Effect.none, act(&setup, .retry));
    try std.testing.expect(setup.page == .api and setup.focus == .key);
    for ([_]Attempt{ .key, .recheck }) |attempt| {
        var state: State = .{ .page = .{ .saving = attempt } };
        _ = state.step(.{ .failed = .superseded });
        try std.testing.expect(state.page == .failed and state.page.failed.retry == .key);
        try std.testing.expectEqual(Effect.none, act(&state, .retry));
        try std.testing.expect(state.page == .api and state.focus == .key);
    }
}

test "Sign-in published failures retry existing credentials before either OAuth page" {
    for ([_]Page{ .browser, .device }) |page| for (std.enums.values(Failure)) |failure| {
        var state: State = .{ .page = page, .attempt = 1 };
        _ = state.step(.{ .failed = failure });
        const expected: Attempt = switch (failure) {
            .defaults, .host, .defaults_and_host, .uncertain => .existing,
            .superseded => .key,
            .expired, .denied, .unreachable_service, .answer, .plan, .host_id, .login, .settings => if (page == .browser) .browser else .device,
        };
        try std.testing.expect(state.page == .failed);
        try std.testing.expectEqual(expected, state.page.failed.retry);
        const retry = act(&state, .retry);
        if (expected == .key) {
            try std.testing.expectEqual(Effect.none, retry);
            try std.testing.expect(state.page == .api);
        } else try std.testing.expectEqual(expected, retry.start);
    };
}

test "Back and Close leave each page for the one before it, through stopping while an attempt runs" {
    const Want = struct { effect: std.meta.Tag(Effect), page: Page, focus: Control };
    const Row = struct { page: Page, back: Want, close: Want };
    const stays: Page = .{ .stopping = .method };
    const rows = [_]Row{
        .{ .page = .account, .back = .{ .effect = .close, .page = .account, .focus = .back }, .close = .{ .effect = .close, .page = .account, .focus = .back } },
        .{ .page = .method, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .api, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .{ .failed = .{ .failure = .login, .retry = .browser } }, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .browser, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = .back }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = .back } },
        .{ .page = .device, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = .back }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = .back } },
        .{ .page = .{ .saving = .existing }, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = .back }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = .back } },
        .{ .page = .{ .saving = .key }, .back = .{ .effect = .cancel, .page = .{ .stopping = .account }, .focus = .back }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = .back } },
        .{ .page = .{ .saving = .recheck }, .back = .{ .effect = .cancel, .page = .{ .stopping = .account }, .focus = .back }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = .back } },
        .{ .page = stays, .back = .{ .effect = .none, .page = stays, .focus = .back }, .close = .{ .effect = .none, .page = stays, .focus = .back } },
        .{ .page = .pending, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .close, .page = .pending, .focus = .back } },
        .{ .page = .connected, .back = .{ .effect = .close, .page = .connected, .focus = .back }, .close = .{ .effect = .close, .page = .connected, .focus = .back } },
    };
    for (rows) |row| for ([_]Action{ .back, .close }) |action| {
        const want = if (action == .back) row.back else row.close;
        var state: State = .{ .page = row.page, .focus = .back };
        try std.testing.expectEqual(want.effect, std.meta.activeTag(act(&state, action)));
        try std.testing.expectEqualDeep(want.page, state.page);
        try std.testing.expectEqual(want.focus, state.focus);
    };
}

test "Tab moves to the page's next control and Shift-Tab to the one before, wrapping at either end" {
    for ([_]Page{ .account, .method, .api, .browser, .device, .pending }) |page| {
        var state: State = .{ .page = page };
        const controls = state.controls();
        for (controls, 0..) |control, at| {
            state.focus = control;
            _ = state.step(.{ .move = true });
            try std.testing.expectEqual(controls[(at + 1) % controls.len], state.focus);
            state.focus = control;
            _ = state.step(.{ .move = false });
            try std.testing.expectEqual(controls[(at + controls.len - 1) % controls.len], state.focus);
        }
    }
}

test "keys act on the drawn focused control only while that draw is current, and edit a field or take a paste only while no worker reads the form" {
    const Want = struct { action: ?Action, editable: bool, field: ?Field, paste: Paste = .ignore };
    const Row = struct { page: Page = .api, focus: Control = .key, drawn: Shown, worker: bool = false, want: Want };
    const key_field: Action = .{ .field = .key };
    const rows = [_]Row{
        .{ .drawn = .{ .attempt = 3, .page = .api, .focused = .{ .control = .key, .action = key_field } }, .want = .{ .action = key_field, .editable = true, .field = .key, .paste = .{ .field = .key } } },
        .{ .drawn = .{ .attempt = 3, .page = .api, .focused = .{ .control = .key, .action = key_field } }, .worker = true, .want = .{ .action = key_field, .editable = false, .field = null } },
        .{ .drawn = .{ .attempt = 2, .page = .api, .focused = .{ .control = .key, .action = key_field } }, .want = .{ .action = null, .editable = false, .field = null } },
        .{ .drawn = .{ .attempt = 3, .page = .account, .focused = .{ .control = .key, .action = key_field } }, .want = .{ .action = null, .editable = false, .field = null } },
        .{ .drawn = .{ .attempt = 3, .page = .api, .focused = .{ .control = .model, .action = .{ .field = .model } } }, .want = .{ .action = null, .editable = true, .field = null } },
        .{ .drawn = .{ .attempt = 3, .page = .api, .focused = null }, .want = .{ .action = null, .editable = true, .field = null } },
        .{ .focus = .connect, .drawn = .{ .attempt = 3, .page = .api, .focused = .{ .control = .connect, .action = .connect } }, .want = .{ .action = .connect, .editable = true, .field = null } },
        .{ .page = .browser, .focus = .callback, .drawn = .{ .attempt = 3, .page = .browser, .focused = .{ .control = .callback, .action = .callback } }, .want = .{ .action = .callback, .editable = false, .field = null, .paste = .callback } },
    };
    for (rows) |row| {
        const state: State = .{ .page = row.page, .attempt = 3, .focus = row.focus };
        try std.testing.expectEqualDeep(row.want.action, row.drawn.focusedAction(state));
        try std.testing.expectEqual(row.want.editable, row.drawn.formEditable(state, row.worker));
        try std.testing.expectEqual(row.want.field, row.drawn.activeField(state, row.worker));
        try std.testing.expectEqualDeep(row.want.paste, row.drawn.pasteTarget(state, row.worker));
    }
}

test "only a retry or recheck of a connection frozen for OpenAI keeps the saved connection" {
    for (std.enums.values(Attempt)) |attempt| for ([_]?Provider{ null, .openai, .chatgpt, .codex }) |frozen| {
        const keeps = (attempt == .browser or attempt == .device or attempt == .existing or attempt == .recheck) and frozen != null and frozen.? == .openai;
        try std.testing.expectEqual(keeps, attempt.keepsSaved(frozen));
    };
}

test "Connect stops at the first refused field in the form's order" {
    const Row = struct { refused: []const Field, first: ?Field };
    const rows = [_]Row{
        .{ .refused = &.{}, .first = null },
        .{ .refused = &.{.model}, .first = .model },
        .{ .refused = &.{ .key, .model }, .first = .key },
        .{ .refused = &.{ .model, .base }, .first = .base },
        .{ .refused = &.{ .base, .key, .model }, .first = .base },
    };
    for (rows) |row| {
        var refused: Refused = .{};
        for (row.refused) |field| refused.fields.insert(field);
        try std.testing.expectEqual(row.first, refused.first());
    }
}

test "every sign-in failure has its own one-line words" {
    for (std.enums.values(Failure), 0..) |failure, at| {
        const words = failure.words();
        try std.testing.expect(words.len != 0 and std.mem.indexOfAny(u8, words, "\r\n\x1b") == null);
        for (std.enums.values(Failure)[at + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, words, other.words()));
    }
}
