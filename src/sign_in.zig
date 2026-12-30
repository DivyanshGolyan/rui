const std = @import("std");
const preparation = @import("sign_in_freeze.zig");
pub const Provider = @import("provider_name.zig").Provider;
pub const Readinesses = @import("provider_selection.zig").Readinesses;
pub const Account = enum { subscription, api_key, anthropic, custom };
pub const Method = enum { browser, device };
pub const ApiDestination = enum { builtin, custom, anthropic };
pub const Field = enum { base, key, model };
pub const Control = enum { chatgpt, api_key, anthropic, custom, browser, device, reuse, base, key, model, connect, link, callback, copy_code, open_page, copy_url, switch_method, back, retry, recheck, pause_command, start_command, close };
pub const Attempt = enum {
    browser,
    device,
    key,
    existing,
    recheck,
};
pub const Refused = struct {
    fields: std.EnumSet(Field) = .empty,

    pub fn first(self: Refused) ?Field {
        var fields = self.fields.iterator();
        return fields.next();
    }
};
pub const Failure = enum {
    expired,
    denied,
    anthropic_listing,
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

    pub fn hostDown(default_failed: bool) Failure {
        return if (default_failed) .defaults_and_host else .host;
    }

    pub fn words(self: Failure) []const u8 {
        return switch (self) {
            .expired => "ChatGPT sign-in expired. Retry or choose another method.",
            .denied => "ChatGPT sign-in denied.",
            .anthropic_listing => "Couldn't list Anthropic models. Check your API key and network, then retry.",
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
pub const Shown = struct {
    attempt: u64,
    page: std.meta.Tag(Page),
    focused: ?struct { control: Control, action: Action },

    pub fn current(self: Shown, state: State) bool {
        return state.matches(self.attempt, self.page);
    }

    pub fn focusedAction(self: Shown, state: State) ?Action {
        if (!self.current(state)) return null;
        const focused = self.focused orelse return null;
        return if (focused.control == state.focus) focused.action else null;
    }

    pub fn formEditable(self: Shown, state: State, worker_running: bool) bool {
        if (worker_running or self.attempt != state.attempt or state.page != .api) return false;
        return self.page == .api or (self.page == .account and state.destination == .anthropic and state.focus == .key);
    }

    pub fn activeField(self: Shown, state: State, worker_running: bool) ?Field {
        if (!self.formEditable(state, worker_running)) return null;
        if (self.page == .account) return .key;
        const action = self.focusedAction(state) orelse return null;
        return if (action == .field) action.field else null;
    }

    pub fn onCallback(self: Shown, state: State) bool {
        const action = self.focusedAction(state) orelse return false;
        return action == .callback;
    }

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
pub const Paste = union(enum) {
    none,
    ignore,
    field: Field,
    callback,
    pub const Event = union(enum) { reset, focus_out, paste_start: Paste, paste_end };
    pub fn next(self: Paste, what: Event) Paste {
        return switch (what) {
            .reset, .paste_end => .none,
            .focus_out => if (self == .none) .none else .ignore,
            .paste_start => |target| target,
        };
    }
};
pub const Named = enum { custom, anthropic };
pub const Effect = union(enum) { none, start: Attempt, cancel, named: Named, close, copy: Code, copy_text: []const u8, open: Link, callback };
pub const Activation = struct {
    refuse_cancel: bool,
    stage_receipt: bool,
    open_form: bool,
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
        .{ .effect = .cancel, .facts = .{ .leaves = .browser, .reaches = .stopping, .worker = false, .publishing = true, .form = false }, .expected = none },
        .{ .effect = .close, .facts = .{ .leaves = .saving, .reaches = .saving, .worker = true, .publishing = true, .form = false }, .expected = none },
        .{ .effect = .start, .facts = .{ .leaves = .method, .reaches = .browser, .worker = false, .publishing = false, .form = false }, .expected = .{ .refuse_cancel = false, .stage_receipt = true, .open_form = false, .wipe_key = false } },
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

pub const Entry = union(enum) {
    onboarding,
    add: struct { named: bool },
    again: Method,
};

pub const State = struct {
    entry: Entry = .onboarding,
    destination: ApiDestination = .builtin,
    page: Page = .account,
    attempt: u64 = 0,
    focus: ?Control = .chatgpt,

    pub fn init(entry: Entry) State {
        return switch (entry) {
            .again => |method| .{ .entry = entry, .page = .method, .focus = if (method == .browser) .browser else .device },
            else => .{ .entry = entry },
        };
    }

    pub const Setup = struct {
        set_default: bool,
        form: ApiDestination,
        switch_method: bool,
    };

    pub const Resources = struct {
        worker: bool = false,
        publishing: bool = false,
        form: bool = false,
        frozen: ?preparation.Frozen = null,
    };

    pub const Capture = union(enum) { account: Provider, form, recheck, reuse };

    pub const Choice = union(enum) {
        stale,
        publishing,
        unavailable,
        ready: struct {
            next: State,
            effect: Effect,
            activation: Activation,
            replace_form: bool,
            freeze: ?Capture,
        },
    };

    fn matches(self: State, attempt: u64, page: std.meta.Tag(Page)) bool {
        return attempt == self.attempt and page == std.meta.activeTag(self.page);
    }

    pub fn choose(self: State, drawn: @FieldType(Input, "activate"), resources: Resources) Choice {
        if (!self.matches(drawn.attempt, drawn.page)) return .stale;
        var next = self;
        var effect = next.step(.{ .activate = drawn });
        const replace_form = drawn.action == .choose;
        const activation: Activation = .of(effect, .{
            .leaves = self.page,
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

    pub fn setup(self: State) Setup {
        return .{
            .set_default = self.entry == .onboarding,
            .form = self.destination,
            .switch_method = self.entry != .again,
        };
    }

    pub fn offers(self: State, control: Control) bool {
        return std.mem.indexOfScalar(Control, self.controls(), control) != null;
    }

    pub fn subtitle(self: State) ?[]const u8 {
        return switch (self.page) {
            .account => if (self.setup().set_default) "Sign in to begin. Your sign-in never enters a chat." else "Keeps your default for new chats.",
            .method => switch (self.entry) {
                .again => |method| if (method == .browser) "Replaces the browser login across Stores." else "Replaces the device login across Stores.",
                .add => "Each method replaces its shared login.",
                .onboarding => "Sets the default for new chats.",
            },
            .api => if (self.setup().form == .anthropic) "Use the first model listed by api.anthropic.com for new chats." else if (self.setup().set_default) "For new chats in this terminal." else "Updates OpenAI for this Store.",
            else => null,
        };
    }

    pub fn current(self: State) Page {
        return self.page;
    }

    pub fn focused(self: State) ?Control {
        return self.focus;
    }

    pub fn leavesOnEnter(self: State) bool {
        return self.page == .connected;
    }

    pub fn attemptNumber(self: State) u64 {
        return self.attempt;
    }

    fn controlsForMethod(self: State) []const Control {
        return if (self.entry == .again) (if (self.entry.again == .browser) &.{.browser} else &.{.device}) else &.{ .browser, .device, .reuse };
    }

    pub fn controls(self: State) []const Control {
        return switch (self.page) {
            .account => if (self.entry == .add and !self.entry.add.named) &.{ .chatgpt, .api_key } else &.{ .chatgpt, .api_key, .anthropic, .custom },
            .method => self.controlsForMethod(),
            .api => switch (self.destination) {
                .anthropic => &.{ .key, .connect },
                .builtin => &.{ .key, .model, .connect },
                .custom => &.{ .base, .key, .model, .connect },
            },
            .browser => &.{ .link, .callback, .open_page, .copy_url, .switch_method },
            .device => &.{ .link, .copy_code, .open_page, .switch_method },
            .stopping, .saving, .connected => &.{},
            .failed => &.{.retry},
            .pending => &.{ .pause_command, .start_command, .recheck, .close },
        };
    }

    fn show(self: *State, page: Page, focus: ?Control) void {
        self.page = page;
        self.focus = focus;
        std.debug.assert(if (focus) |control| std.mem.indexOfScalar(Control, self.controls(), control) != null else self.controls().len == 0);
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
            else => null,
        });
        return .{ .start = attempt };
    }

    pub fn cancellationTarget(self: State) ?Destination {
        return switch (self.page) {
            .browser, .device => .method,
            .saving => |attempt| if (attempt == .key or attempt == .recheck) .account else .method,
            .stopping => |destination| destination,
            else => null,
        };
    }

    pub fn step(self: *State, input: Input) Effect {
        switch (input) {
            .move => |forward| {
                const controls_ = self.controls();
                if (controls_.len == 0) return .none;
                const at = if (self.focus) |control| std.mem.indexOfScalar(Control, controls_, control) else null;
                self.focus = controls_[if (at) |i| (if (forward) (i + 1) % controls_.len else (i + controls_.len - 1) % controls_.len) else if (forward) 0 else controls_.len - 1];
                return .none;
            },
            .cancelled => {
                if (self.cancellationTarget()) |target| switch (target) {
                    .account => self.show(.account, .chatgpt),
                    .method => self.show(.method, self.controlsForMethod()[0]),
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
            .connected => self.show(.connected, null),
            .invalid => |field| self.show(.api, switch (field) {
                .base => .base,
                .key => .key,
                .model => .model,
            }),
            .activate => |drawn| {
                if (!self.matches(drawn.attempt, drawn.page)) return .none;
                switch (drawn.action) {
                    .choose => |account| if (self.page == .account) {
                        switch (account) {
                            .subscription => {
                                self.destination = .builtin;
                                self.show(.method, .browser);
                            },
                            .api_key => {
                                self.destination = .builtin;
                                self.show(.api, .key);
                            },
                            .custom, .anthropic => switch (self.entry) {
                                .onboarding => {
                                    self.destination = if (account == .anthropic) .anthropic else .custom;
                                    self.show(.api, if (account == .anthropic) .key else .base);
                                },
                                .add => |add| if (add.named) return .{ .named = if (account == .anthropic) .anthropic else .custom },
                                .again => {},
                            },
                        }
                    },
                    .method => |method| if (self.page == .method and (self.entry != .again or self.entry.again == method)) return self.start(if (method == .browser) .browser else .device),
                    .reuse => if (self.page == .method and self.entry != .again) return self.start(.existing),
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
                        self.show(.{ .stopping = .method }, null);
                        return .cancel;
                    },
                    .retry => if (self.page == .failed) {
                        const attempt = self.page.failed.retry;
                        if (attempt == .key) self.show(.api, .key) else return self.start(attempt);
                    },
                    .recheck => if (self.page == .pending) return self.start(.recheck),
                    .back, .close => switch (self.page) {
                        .account, .connected => return .close,
                        .pending => if (drawn.action == .close) return .close else self.show(.account, if (self.destination == .anthropic) .anthropic else .chatgpt),
                        .method, .api, .failed => if (self.entry == .again) return .close else self.show(.account, if (self.destination == .anthropic) .anthropic else .chatgpt),
                        .browser, .device, .saving => {
                            const destination: Destination = if (drawn.action == .close) .close else self.cancellationTarget().?;
                            self.show(.{ .stopping = destination }, null);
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
    try std.testing.expectEqual(Effect.none, act(&state, .{ .choose = .subscription }));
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
        if (state.controls().len > 0) state.focus = state.controls()[0];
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
            .expired, .denied, .anthropic_listing, .unreachable_service, .answer, .plan, .host_id, .login, .settings => if (page == .browser) .browser else .device,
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
    const Want = struct { effect: std.meta.Tag(Effect), page: Page, focus: ?Control };
    const Row = struct { page: Page, back: Want, close: Want };
    const stays: Page = .{ .stopping = .method };
    const rows = [_]Row{
        .{ .page = .account, .back = .{ .effect = .close, .page = .account, .focus = null }, .close = .{ .effect = .close, .page = .account, .focus = null } },
        .{ .page = .method, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .api, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .{ .failed = .{ .failure = .login, .retry = .browser } }, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .none, .page = .account, .focus = .chatgpt } },
        .{ .page = .browser, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = null }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = null } },
        .{ .page = .device, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = null }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = null } },
        .{ .page = .{ .saving = .existing }, .back = .{ .effect = .cancel, .page = .{ .stopping = .method }, .focus = null }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = null } },
        .{ .page = .{ .saving = .key }, .back = .{ .effect = .cancel, .page = .{ .stopping = .account }, .focus = null }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = null } },
        .{ .page = .{ .saving = .recheck }, .back = .{ .effect = .cancel, .page = .{ .stopping = .account }, .focus = null }, .close = .{ .effect = .cancel, .page = .{ .stopping = .close }, .focus = null } },
        .{ .page = stays, .back = .{ .effect = .none, .page = stays, .focus = null }, .close = .{ .effect = .none, .page = stays, .focus = null } },
        .{ .page = .pending, .back = .{ .effect = .none, .page = .account, .focus = .chatgpt }, .close = .{ .effect = .close, .page = .pending, .focus = null } },
        .{ .page = .connected, .back = .{ .effect = .close, .page = .connected, .focus = null }, .close = .{ .effect = .close, .page = .connected, .focus = null } },
    };
    for (rows) |row| for ([_]Action{ .back, .close }) |action| {
        const want = if (action == .back) row.back else row.close;
        var state: State = .{ .page = row.page, .focus = null };
        try std.testing.expectEqual(want.effect, std.meta.activeTag(act(&state, action)));
        try std.testing.expectEqualDeep(want.page, state.page);
        try std.testing.expectEqual(want.focus, state.focus);
    };
}

test "Tab moves to the page's next control and Shift-Tab to the one before, wrapping at either end; with nothing focused they land on the first or last, a page with no controls keeps nothing focused, and only Connected leaves on Enter" {
    for ([_]Page{ .account, .method, .api, .browser, .device, .{ .stopping = .method }, .{ .saving = .key }, .{ .failed = .{ .failure = .login, .retry = .browser } }, .pending, .connected }) |page| {
        var state: State = .{ .page = page, .focus = null };
        const controls = state.controls();
        _ = state.step(.{ .move = true });
        try std.testing.expectEqual(if (controls.len > 0) @as(?Control, controls[0]) else null, state.focus);
        try std.testing.expectEqual(page == .connected, state.leavesOnEnter());
        state.focus = null;
        _ = state.step(.{ .move = false });
        try std.testing.expectEqual(if (controls.len > 0) @as(?Control, controls[controls.len - 1]) else null, state.focus);
        for (controls, 0..) |control, at| {
            state.focus = control;
            _ = state.step(.{ .move = true });
            try std.testing.expectEqual(@as(?Control, controls[(at + 1) % controls.len]), state.focus);
            state.focus = control;
            _ = state.step(.{ .move = false });
            try std.testing.expectEqual(@as(?Control, controls[(at + controls.len - 1) % controls.len]), state.focus);
        }
    }
}

test "keys act on the drawn focused control only while that draw is current, and edit a field or take a paste only while no worker reads the form" {
    const Want = struct { action: ?Action, editable: bool, field: ?Field, paste: Paste = .ignore };
    const Row = struct { page: Page = .api, focus: ?Control = .key, drawn: Shown, worker: bool = false, want: Want };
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

test "Sign-in offers the named editor only for a writable Settings connection and focuses the URL on first run" {
    var first: State = .{};
    try std.testing.expectEqual(Effect.none, act(&first, .{ .choose = .custom }));
    try std.testing.expect(first.page == .api and first.focus == .base);
    for ([_]bool{ false, true }) |named| {
        var add: State = .init(.{ .add = .{ .named = named } });
        try std.testing.expectEqual(named, std.mem.indexOfScalar(Control, add.controls(), .custom) != null);
        try std.testing.expectEqual(if (named) Effect{ .named = .custom } else Effect.none, act(&add, .{ .choose = .custom }));
        try std.testing.expectEqual(named, std.mem.indexOfScalar(Control, add.controls(), .anthropic) != null);
        try std.testing.expectEqual(if (named) Effect{ .named = .anthropic } else Effect.none, act(&add, .{ .choose = .anthropic }));
    }
}

test "Sign-in again keeps the selected method across cancellation and backs out to its caller" {
    for (std.enums.values(Method)) |method| {
        var state: State = .init(.{ .again = method });
        const control: Control = if (method == .browser) .browser else .device;
        try std.testing.expectEqualSlices(Control, &.{control}, state.controls());
        try std.testing.expectEqual(Effect.none, act(&state, .{ .reuse = .chatgpt }));
        try std.testing.expectEqual(Effect.none, act(&state, .{ .method = if (method == .browser) .device else .browser }));
        try std.testing.expect(act(&state, .{ .method = method }) == .start);
        try std.testing.expectEqual(Effect.cancel, act(&state, .back));
        _ = state.step(.cancelled);
        try std.testing.expectEqual(control, state.focus);
        try std.testing.expectEqual(Effect.close, act(&state, .back));
    }
}
