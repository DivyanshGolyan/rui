const std = @import("std");
pub const Provider = @import("provider_name.zig").Provider;
pub const Readinesses = @import("provider_selection.zig").Readinesses;
pub const Account = enum { chatgpt, api_key };
pub const Method = enum { browser, device };
pub const Field = enum { base, key, model };
pub const Control = enum { chatgpt, api_key, browser, device, reuse, base, key, model, connect, link, callback, copy_code, open_page, copy_url, switch_method, back, retry, recheck, pause_command, start_command, close };
pub const Attempt = enum { browser, device, key, existing, recheck };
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
