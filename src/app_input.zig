const std = @import("std");

pub const Layer = union(enum) {
    main,
    settings,
    sign_in: struct { over: Covered },

    pub const Covered = enum { main, settings };

    pub fn settingsOpen(self: Layer) bool {
        return switch (self) {
            .main => false,
            .settings => true,
            .sign_in => |sign_in| sign_in.over == .settings,
        };
    }

    pub fn signInOpen(self: Layer) bool {
        return self == .sign_in;
    }
};

pub const Target = enum { list, settings_row, feed, input, back, connection, model, effort, info, latest, details, needs, tools, stop };
pub const Field = enum { feed, input, model, effort };
pub const FooterField = enum { connection, model, effort };
pub const FooterFocus = Field;
pub const FooterInput = union(enum) { enter, escape, text, click: ?FooterField, other };
pub const FooterDecision = struct {
    focus: FooterFocus,
    open_choice: ?FooterField = null,
    forward: bool = false,
};

pub fn footerInput(focus: FooterFocus, has_effort: bool, input: FooterInput) FooterDecision {
    return switch (input) {
        .click => |field| .{ .focus = .input, .open_choice = field, .forward = field == null },
        .enter => switch (focus) {
            .feed, .input => .{ .focus = focus, .forward = true },
            .model => .{ .focus = .input, .open_choice = .model },
            .effort => .{ .focus = .input, .open_choice = if (has_effort) .effort else null },
        },
        .escape => .{ .focus = .input, .forward = focus == .input },
        .text => .{ .focus = .input, .forward = true },
        .other => .{ .focus = focus, .forward = true },
    };
}

pub const Frame = struct {
    items: [std.enums.values(Target).len]Target = undefined,
    len: usize = 0,
    modal: bool = false,

    pub fn append(self: *Frame, target: Target) void {
        if (std.mem.indexOfScalar(Target, self.slice(), target) != null) return;
        self.items[self.len] = target;
        self.len += 1;
    }
    pub fn slice(self: *const Frame) []const Target {
        return self.items[0..self.len];
    }
    pub fn count(self: *const Frame) usize {
        return self.len;
    }
    pub fn isModal(self: *const Frame) bool {
        return self.modal;
    }
    pub fn markModal(self: *Frame, modal: bool) void {
        self.modal = modal;
    }
};

pub const Intent = enum { exit, escape, overview, pane, next, previous };

pub fn tabNext(order: []const Target, current: Target, reverse: bool) ?Target {
    return tabNextValue(Target, order, current, reverse);
}

pub fn tabNextValue(comptime T: type, order: []const T, current: T, reverse: bool) ?T {
    if (order.len == 0) return null;
    const at = std.mem.indexOfScalar(T, order, current) orelse return if (reverse) order[order.len - 1] else order[0];
    return order[(at + (if (reverse) order.len - 1 else @as(usize, 1))) % order.len];
}

pub const ChoiceFocus = union(enum) {
    filter: ?usize,
    row: usize,
    lost,

    pub fn selected(self: ChoiceFocus) ?usize {
        return switch (self) {
            .filter => |at| at,
            .row => |at| at,
            .lost => null,
        };
    }
    pub fn select(self: *ChoiceFocus, at: ?usize) void {
        self.* = switch (self.*) {
            .filter => .{ .filter = at },
            .row, .lost => if (at) |index| .{ .row = index } else .lost,
        };
    }
    pub fn edit(self: *ChoiceFocus) void {
        self.* = .{ .filter = self.selected() };
    }
    pub fn tab(self: *ChoiceFocus, hits: []const usize, reverse: bool) void {
        if (hits.len == 0) return;
        const at: usize = switch (self.*) {
            .filter, .lost => 0,
            .row => |index| (std.mem.indexOfScalar(usize, hits, index) orelse 0) + 1,
        };
        const count = hits.len + 1;
        const next = (at + (if (reverse) count - 1 else @as(usize, 1))) % count;
        self.* = if (next == 0) .{ .filter = self.selected() } else .{ .row = hits[next - 1] };
    }
};

pub const WindowFocus = struct {
    list: bool = false,
    feed: bool = false,
};

pub const State = struct {
    layer: Layer = .main,
    field: Field = .input,
    area: union(enum) { main, list, settings_row, button: Target } = .main,

    paste: enum { idle, forwarding, draining } = .idle,
    clipboard_generation: u64 = 0,

    pub fn inPaste(self: State) bool {
        return self.paste != .idle;
    }

    pub const PasteEvent = enum { forward, reject, finish, input, intercepted_end };

    pub fn framePaste(self: *State, event: PasteEvent) enum { pass, consume, ended } {
        if (self.paste == .draining) {
            if (event != .finish and event != .intercepted_end) return .consume;
            self.paste = .idle;
            return .ended;
        }
        switch (event) {
            .forward => self.paste = .forwarding,
            .reject => {
                self.invalidateClipboardDestination();
                self.paste = .draining;
                return .consume;
            },
            .finish => self.paste = .idle,
            .input, .intercepted_end => {},
        }
        return .pass;
    }

    pub fn signInOpen(self: State) bool {
        return self.layer.signInOpen();
    }

    pub fn firstRunSignIn(self: State, has_default: bool) bool {
        return self.signInOpen() and !self.settingsOpen() and !has_default;
    }

    pub fn onMain(self: State) bool {
        return self.layer == .main;
    }

    pub fn windowFocus(self: State) WindowFocus {
        return .{ .list = !self.chatKeys(), .feed = self.field == .feed };
    }

    pub fn chatKeys(self: State) bool {
        return switch (self.area) {
            .main, .button => true,
            .list, .settings_row => false,
        };
    }

    pub fn onSettingsRow(self: State) bool {
        return self.area == .settings_row;
    }

    pub fn listCaret(self: State) bool {
        return self.area == .list;
    }

    pub fn clipboardDestination(self: State) ?u64 {
        if (!self.draftFocused() or self.inPaste()) return null;
        return self.clipboard_generation;
    }

    pub fn draftFocused(self: State) bool {
        return self.layer == .main and self.mainFocused() and self.field == .input;
    }

    pub fn mainField(self: State) ?Field {
        return if (self.mainFocused()) self.field else null;
    }

    pub fn settingsOpen(self: State) bool {
        return self.layer.settingsOpen();
    }

    pub fn invalidateClipboardDestination(self: *State) void {
        self.clipboard_generation += 1;
    }

    pub fn listFocused(self: State) bool {
        return self.area == .list;
    }
    pub fn mainFocused(self: State) bool {
        return self.area == .main;
    }
};

const Area = @FieldType(State, "area");

pub const Facts = struct {
    session_open: bool = false,
    settings: Settings = .{},
    wide: bool = false,
    search_open: bool = false,
    frame: Frame = .{},
    accepts_tab: bool = false,
    mouse_target: ?Target = null,

    pub const Settings = struct {
        nested: bool = false,
        takes_key: bool = false,
        takes_paste: bool = false,
        connection_editor: bool = false,
    };
};

pub const Input = union(enum) {
    key: Key,
    footer: struct { has_effort: bool, input: FooterInput },
    footer_tab: struct { has_effort: bool, reverse: bool },
    paste_start,
    paste_end,
    mouse: Mouse,
    key_release,
    colors,
    other,
    back_to_list,
    focus_sidebar: enum { enter, point },
    focus_search,
    session_closed,
    focus_chat,
    focus_input,
    focus_feed,
    restore_window: struct { focus: WindowFocus, draft: bool },
    open_settings,
    show_main,
    open_sign_in,
    close_sign_in,
    signed_in,

    pub const Key = struct {
        intent: ?Intent = null,
        enter: bool = false,
        printable: bool = false,
    };
    pub const Mouse = enum { click, list_click, chat_click, divider_press, wheel, motion };
};

pub const Pointer = struct {
    wheel: bool,
    motion: bool,
    left_press: bool,
    inside: bool,
    side: ?Side,
    list_pane: bool,

    pub const Side = enum { list, divider, chat };

    pub fn mouse(self: Pointer) Input.Mouse {
        if (self.wheel) return .wheel;
        if (self.motion) return .motion;
        if (!self.left_press or !self.inside) return .click;
        const side = self.side orelse return if (self.list_pane) .list_click else .chat_click;
        return switch (side) {
            .list => .list_click,
            .divider => .divider_press,
            .chat => .chat_click,
        };
    }
};

pub const Effects = struct {
    page: Page = .keep,
    focus: ?Focus = null,
    route: Route = .pass,
    redraw: bool = false,
    field: ?Field = null,
    activate: ?Target = null,
    footer: ?FooterDecision = null,
    cancel_footer_choice: bool = false,

    pub const Page = enum {
        keep,
        close_reference,
        back,
        reset,
    };
    pub const Focus = enum { main, list, pointed_list, current_chat, settings, sign_in };
    pub const Delivery = struct { under: Layer.Covered, pasted: bool, list_origin: bool = true };
    pub const Route = union(enum) {
        pass,
        sign_in,
        connection_editor,
        overview: Delivery,
        session: Delivery,
        colors,
        swallow,
    };
};

pub const Pane = enum { overview, session, settings, sign_in };

pub fn mainPane(state: State, session_open: bool, wide: bool) Pane {
    return switch (state.layer) {
        .main => backgroundPane(state, session_open, wide),
        .settings => .settings,
        .sign_in => .sign_in,
    };
}

pub const Layout = struct {
    split: bool,
    pane: Pane,

    pub fn showsList(self: Layout) bool {
        return self.split or self.pane == .overview;
    }
};

pub fn layout(state: State, session_open: bool, wide: bool) Layout {
    const pane = mainPane(state, session_open, wide);
    return .{ .split = wide and pane != .overview, .pane = pane };
}

pub fn drawnLayout(state: State, session_open: bool, wide: bool) Layout {
    if (state.onMain()) return layout(state, session_open, wide);
    const pane = backgroundPane(state, session_open, wide);
    return .{ .split = wide and pane != .overview, .pane = pane };
}

pub const Projection = struct { len: usize, modal: bool = false };

pub fn backgroundPane(state: State, session_open: bool, wide: bool) Pane {
    const chat_shown = session_open and (wide or switch (state.area) {
        .list, .settings_row => false,
        else => true,
    });
    return if (chat_shown) .session else .overview;
}

pub const split_at = 100;

pub fn sideBySide(width: u16) bool {
    return width >= split_at;
}

pub fn sidebarResizeAllowed(state: State, facts: Facts) bool {
    return state.layer == .main and facts.wide and facts.session_open and !facts.frame.modal and !state.inPaste();
}

fn navigated(layer: Layer, page: Effects.Page) Effects {
    const top: Effects.Focus = switch (layer) {
        .main => .main,
        .settings => .settings,
        .sign_in => if (layer.settingsOpen()) .settings else .sign_in,
    };
    return .{ .page = page, .focus = top, .redraw = true };
}

pub fn step(state: *State, facts: Facts, input: Input) Effects {
    const could_paste = state.clipboardDestination() != null;
    const effects = transition(state, facts, input);
    if (effects.field) |field| state.field = field;
    if (could_paste and state.clipboardDestination() == null) state.invalidateClipboardDestination();
    return effects;
}

fn transition(state: *State, facts: Facts, input: Input) Effects {
    if (input == .focus_chat and state.layer == .main) {
        if (!facts.session_open) return .{};
        state.area = .main;
        return .{ .focus = .main, .redraw = true };
    }
    switch (input) {
        .footer => |interaction| {
            const decision = footerInput(state.field, interaction.has_effort, interaction.input);
            state.field = decision.focus;
            if (interaction.input != .other) state.area = .main;
            return .{ .footer = decision };
        },
        .footer_tab => |interaction| {
            const order = [_]Target{ .feed, .input, .model, .effort };
            const target = tabNext(order[0..if (interaction.has_effort) @as(usize, 4) else 3], currentFocus(state.*), interaction.reverse).?;
            const focus = focusFor(target, .{});
            state.area = focus.area;
            return focus.effects;
        },
        .restore_window => |saved| {
            if (!state.onMain() or !facts.session_open) return .{};
            state.field = if (saved.focus.feed and !saved.draft) .feed else .input;
            state.area = if (saved.focus.list) .list else .main;
            return .{ .focus = if (saved.focus.list) .list else .main, .redraw = true };
        },
        .focus_input, .focus_feed => {
            if (state.layer != .main) return .{};
            state.area = .main;
            return .{ .field = if (input == .focus_feed) .feed else .input, .focus = .main, .redraw = true };
        },
        .back_to_list, .focus_sidebar, .focus_search => {
            if (state.layer != .main) return .{};
            if (input != .focus_search and !facts.session_open) return .{};
            const focus: Effects.Focus = switch (input) {
                .back_to_list => .current_chat,
                .focus_search => .list,
                .focus_sidebar => |intent| if (!facts.wide) return .{} else if (intent == .point) .pointed_list else .list,
                else => unreachable,
            };
            state.area = .list;
            return .{ .focus = focus, .redraw = true };
        },
        .session_closed => {
            state.area = .list;
            return if (state.layer == .main) .{ .focus = .main, .redraw = true } else .{};
        },
        .open_settings => {
            state.area = .main;
            state.layer = switch (state.layer) {
                .main, .settings => .settings,
                .sign_in => .{ .sign_in = .{ .over = .settings } },
            };
            return navigated(state.layer, .close_reference);
        },
        .show_main, .focus_chat => {
            state.area = .main;
            state.layer = switch (state.layer) {
                .main, .settings => .main,
                .sign_in => .{ .sign_in = .{ .over = .main } },
            };
            return navigated(state.layer, .reset);
        },
        .open_sign_in => {
            state.area = .main;
            state.layer = switch (state.layer) {
                .main => .{ .sign_in = .{ .over = .main } },
                .settings => .{ .sign_in = .{ .over = .settings } },
                .sign_in => state.layer,
            };
            return navigated(state.layer, .keep);
        },
        .close_sign_in => {
            state.layer = switch (state.layer) {
                .main, .settings => state.layer,
                .sign_in => |sign_in| switch (sign_in.over) {
                    .main => .main,
                    .settings => .settings,
                },
            };
            return navigated(state.layer, .keep);
        },
        .signed_in => {
            state.area = .main;
            state.layer = .main;
            return navigated(state.layer, .reset);
        },
        .key_release => return .{ .route = .swallow },
        .colors => return .{ .route = .colors },
        .other => return .{},
        .key, .paste_start, .paste_end, .mouse => {},
    }
    switch (input) {
        .paste_start => _ = state.framePaste(.forward),
        .paste_end => _ = state.framePaste(.finish),
        else => {},
    }
    if (input == .mouse) switch (input.mouse) {
        .divider_press => return if (sidebarResizeAllowed(state.*, facts)) .{} else .{ .route = .swallow },
        .click, .list_click, .chat_click => if (state.inPaste()) return .{ .route = .swallow },
        .wheel, .motion => {},
    };
    if (state.layer == .sign_in) return .{ .route = .sign_in };
    if (state.layer == .settings and facts.settings.connection_editor and input == .paste_end) return .{ .route = .connection_editor };
    if (input == .key and state.layer == .settings) {
        const page = facts.settings;
        const key = input.key;
        if (state.inPaste()) return if (page.takes_paste) .{} else .{ .route = .swallow };
        if (key.intent == .exit) return .{ .route = app_keys, .redraw = true };
        const closes = key.intent == .escape;
        if (closes and page.nested) return .{ .page = .back, .route = .swallow, .redraw = true };
        if (closes) {
            state.layer = .main;
            var closed = navigated(state.layer, .reset);
            closed.route = .swallow;
            return closed;
        }
        if (key.printable and facts.session_open and !page.takes_key) {
            state.layer = .main;
            state.area = .main;
            state.field = .input;
            return .{ .page = .reset, .focus = .main, .field = .input, .route = .{ .session = .{ .under = .main, .pasted = false } }, .redraw = true };
        }
        if (!page.takes_key) return .{ .route = app_keys, .redraw = true };
        return .{};
    }
    if (state.layer == .main and !state.inPaste() and input == .key and !(facts.frame.modal and facts.session_open) and input.key.intent == .overview)
        return .{ .route = .{ .overview = .{ .under = .main, .pasted = false, .list_origin = state.listFocused() or !facts.session_open } } };
    if (input == .key and !state.inPaste() and !facts.frame.modal) {
        if (input.key.intent == .pane) {
            if (!facts.session_open) return .{ .route = .swallow };
            var effects = transition(state, facts, if (state.chatKeys()) .back_to_list else .focus_chat);
            effects.route = .swallow;
            return effects;
        }
        const move: ?Intent = if (facts.accepts_tab and state.area == .main and state.field == .input and input.key.intent == .next) null else if (input.key.intent) |intent| switch (intent) {
            .next, .previous => intent,
            .exit, .escape, .overview, .pane => null,
        } else null;
        if (move) |direction| if (tabNext(facts.frame.slice(), currentFocus(state.*), direction == .previous)) |target| {
            const focus = focusFor(target, .{ .route = .swallow, .redraw = true });
            state.area = focus.area;
            return focus.effects;
        };
        switch (state.area) {
            .list => if (input.key.printable and facts.wide and facts.session_open and !facts.search_open) {
                state.area = .main;
                return .{ .field = .input, .focus = .main, .route = .{ .session = .{ .under = .main, .pasted = false } }, .redraw = true };
            },
            .settings_row, .button => {
                if (input.key.enter) return .{ .activate = currentFocus(state.*), .route = .swallow, .redraw = true };
                if (input.key.intent == .escape) {
                    state.area = .main;
                    return .{ .field = .input, .focus = .main, .route = .swallow, .redraw = true };
                }
                state.area = .main;
                return .{ .field = .input, .focus = .main, .route = if (facts.session_open) .{ .session = .{ .under = .main, .pasted = false } } else .{ .overview = .{ .under = .main, .pasted = false } }, .redraw = true };
            },
            .main => {},
        }
    }

    if (state.layer == .main and input == .mouse and !facts.frame.modal) switch (input.mouse) {
        .click, .list_click, .chat_click => {
            const hit = facts.mouse_target orelse switch (input.mouse) {
                .list_click => if (facts.session_open) Target.list else return .{},
                .chat_click => Target.feed,
                else => return .{},
            };
            const target: ?Target = switch (hit) {
                .feed, .connection, .model, .effort, .info => if (facts.session_open and !state.chatKeys()) .feed else null,
                else => hit,
            };
            if (target) |destination| {
                const focus = focusFor(destination, .{ .focus = .pointed_list, .redraw = true });
                state.area = focus.area;
                return focus.effects;
            }
            return .{ .cancel_footer_choice = true };
        },
        else => {},
    };
    if (state.layer == .main and input == .paste_start and !facts.frame.modal and (state.area == .button or state.area == .settings_row)) {
        state.area = .main;
        return .{ .field = .input, .focus = .main, .redraw = true, .route = if (facts.session_open) .{ .session = .{ .under = .main, .pasted = true } } else .{ .overview = .{ .under = .main, .pasted = true } } };
    }
    if (state.layer != .main or input == .mouse) return .{};
    const delivery: Effects.Delivery = .{ .under = .main, .pasted = state.inPaste() };
    if (facts.frame.modal and facts.session_open) return .{ .route = .{ .session = delivery } };
    if (state.listFocused()) return .{ .route = .{ .overview = .{ .under = .main, .pasted = state.inPaste() } } };
    return .{ .route = if (facts.session_open) .{ .session = delivery } else .{ .overview = .{ .under = .main, .pasted = state.inPaste() } } };
}

pub fn currentFocus(state: State) Target {
    return switch (state.area) {
        .list => .list,
        .settings_row => .settings_row,
        .button => |target| target,
        .main => switch (state.field) {
            .feed => .feed,
            .input => .input,
            .model => .model,
            .effort => .effort,
        },
    };
}

const Focused = struct { area: Area, effects: Effects };

fn focusFor(target: Target, base: Effects) Focused {
    var effects = base;
    effects.focus = base.focus orelse .list;
    switch (target) {
        .list => return .{ .area = .list, .effects = effects },
        .settings_row => return .{ .area = .settings_row, .effects = effects },
        .feed, .input, .model, .effort => {
            effects.field = switch (target) {
                .feed => .feed,
                .input => .input,
                .model => .model,
                .effort => .effort,
                else => unreachable,
            };
            effects.focus = .main;
            return .{ .area = .main, .effects = effects };
        },
        else => return .{ .area = .{ .button = target }, .effects = effects },
    }
}

test "upgrade window restores focus without emitting a field interaction or activating a control" {
    var state: State = .{};
    const event: Input = .{ .restore_window = .{ .focus = .{ .feed = true, .list = true }, .draft = false } };
    const effects = step(&state, .{ .session_open = true }, event);
    try std.testing.expectEqualDeep(Effects{ .focus = .list, .redraw = true }, effects);
    try std.testing.expectEqualDeep(event.restore_window.focus, state.windowFocus());
    state.layer = .settings;
    try std.testing.expectEqualDeep(Effects{}, step(&state, .{ .session_open = true }, event));
    try std.testing.expect(state.settingsOpen());
}

test "Anthropic editor receives the closing marker even when only root capture runs" {
    var state: State = .{ .layer = .settings };
    const facts: Facts = .{ .settings = .{ .connection_editor = true, .takes_key = true, .takes_paste = true } };
    for ([_]Input{ .{ .key = .{ .printable = true } }, .paste_start, .{ .key = .{ .intent = .escape } }, .paste_end }) |input| {
        const route = step(&state, facts, input).route;
        try std.testing.expect(if (input == .paste_end) route == .connection_editor else route == .pass);
    }
}

const app_keys: Effects.Route = .{ .overview = .{ .under = .settings, .pasted = false } };

pub fn sui4RootRouting() !void {
    const LayerCase = enum { main, settings, sign_in_over_main, sign_in_over_settings };
    const Page = enum { plain, nested, model_filter };
    const Event = enum { printable, pasted_printable, enter, pasted_enter, escape, ctrl_c, paste_start, paste_end, click, pasted_click, wheel, key_release, colors, focus_out, open_settings, show_main, open_sign_in, close_sign_in, signed_in };
    const all_layers = std.enums.values(LayerCase);
    const all_pages = std.enums.values(Page);
    const shown = [_]LayerCase{ .main, .settings };
    const signing = [_]LayerCase{ .sign_in_over_main, .sign_in_over_settings };
    const pressed = [_]Event{ .printable, .pasted_printable, .enter, .pasted_enter, .escape, .ctrl_c };
    const closing = [_]Event{.escape};
    const Row = struct {
        layers: []const LayerCase = all_layers,
        sessions: []const bool = &.{ false, true },
        pages: []const Page = all_pages,
        events: []const Event,
        effects: Effects,
        layer: ?LayerCase = null,
        pasting: ?bool = null,
    };
    const main_shown: Effects = .{ .page = .reset, .focus = .main, .redraw = true };
    const Main = struct {
        fn overview(pasted: bool) Effects {
            return .{ .route = .{ .overview = .{ .under = .main, .pasted = pasted } } };
        }
        fn session(pasted: bool) Effects {
            return .{ .route = .{ .session = .{ .under = .main, .pasted = pasted } } };
        }
    };
    const overview = Main.overview;
    const closed: Effects = .{ .page = .reset, .focus = .main, .route = .swallow, .redraw = true };
    const rows = [_]Row{
        .{ .events = &.{.key_release}, .effects = .{ .route = .swallow } },
        .{ .events = &.{.colors}, .effects = .{ .route = .colors } },
        .{ .events = &.{.focus_out}, .effects = .{} },
        .{ .events = &.{.pasted_click}, .effects = .{ .route = .swallow } },
        .{ .layers = &signing, .events = &pressed, .effects = .{ .route = .sign_in } },
        .{ .layers = &signing, .events = &.{.paste_start}, .effects = .{ .route = .sign_in }, .pasting = true },
        .{ .layers = &signing, .events = &.{.paste_end}, .effects = .{ .route = .sign_in }, .pasting = false },
        .{ .layers = &signing, .events = &.{ .click, .wheel }, .effects = .{ .route = .sign_in } },
        .{ .layers = &.{.settings}, .events = &.{.paste_start}, .effects = .{}, .pasting = true },
        .{ .layers = &.{.settings}, .events = &.{.paste_end}, .effects = .{}, .pasting = false },
        .{ .layers = &shown, .events = &.{ .click, .wheel }, .effects = .{} },
        .{ .layers = &.{.main}, .sessions = &.{true}, .events = &.{.paste_start}, .effects = Main.session(true), .pasting = true },
        .{ .layers = &.{.main}, .sessions = &.{true}, .events = &.{.paste_end}, .effects = Main.session(false), .pasting = false },
        .{ .layers = &.{.main}, .sessions = &.{true}, .events = &.{ .pasted_printable, .pasted_enter }, .effects = Main.session(true) },
        .{ .layers = &.{.main}, .sessions = &.{true}, .events = &.{ .printable, .enter, .escape, .ctrl_c }, .effects = Main.session(false) },
        .{ .layers = &.{.main}, .sessions = &.{false}, .events = &.{.paste_start}, .effects = overview(true), .pasting = true },
        .{ .layers = &.{.main}, .sessions = &.{false}, .events = &.{.paste_end}, .effects = overview(false), .pasting = false },
        .{ .layers = &.{.main}, .sessions = &.{false}, .events = &.{ .pasted_printable, .pasted_enter }, .effects = overview(true) },
        .{ .layers = &.{.main}, .sessions = &.{false}, .events = &.{ .printable, .enter, .escape, .ctrl_c }, .effects = overview(false) },
        .{ .layers = &.{.settings}, .pages = &.{.model_filter}, .events = &.{ .pasted_printable, .pasted_enter, .printable }, .effects = .{} },
        .{ .layers = &.{.settings}, .pages = &.{ .plain, .nested }, .events = &.{ .pasted_printable, .pasted_enter }, .effects = .{ .route = .swallow } },
        .{ .layers = &.{.settings}, .sessions = &.{false}, .pages = &.{ .plain, .nested }, .events = &.{.printable}, .effects = .{ .route = app_keys, .redraw = true } },
        .{ .layers = &.{.settings}, .sessions = &.{true}, .pages = &.{ .plain, .nested }, .events = &.{.printable}, .effects = .{ .page = .reset, .focus = .main, .field = .input, .route = .{ .session = .{ .under = .main, .pasted = false } }, .redraw = true }, .layer = .main },
        .{ .layers = &.{.settings}, .events = &.{.enter}, .effects = .{} },
        .{ .layers = &.{.settings}, .events = &.{.ctrl_c}, .effects = .{ .route = app_keys, .redraw = true } },
        .{ .layers = &.{.settings}, .pages = &.{ .nested, .model_filter }, .events = &closing, .effects = .{ .page = .back, .route = .swallow, .redraw = true } },
        .{ .layers = &.{.settings}, .pages = &.{.plain}, .events = &closing, .effects = closed, .layer = .main },
        .{ .layers = &.{ .main, .settings }, .events = &.{.open_settings}, .effects = .{ .page = .close_reference, .focus = .settings, .redraw = true }, .layer = .settings },
        .{ .layers = &signing, .events = &.{.open_settings}, .effects = .{ .page = .close_reference, .focus = .settings, .redraw = true }, .layer = .sign_in_over_settings },
        .{ .layers = &.{ .main, .settings }, .events = &.{.show_main}, .effects = main_shown, .layer = .main },
        .{ .layers = &signing, .events = &.{.show_main}, .effects = .{ .page = .reset, .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_main },
        .{ .layers = &.{ .main, .sign_in_over_main }, .events = &.{.open_sign_in}, .effects = .{ .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_main },
        .{ .layers = &.{ .settings, .sign_in_over_settings }, .events = &.{.open_sign_in}, .effects = .{ .focus = .settings, .redraw = true }, .layer = .sign_in_over_settings },
        .{ .layers = &.{ .main, .sign_in_over_main }, .events = &.{.close_sign_in}, .effects = .{ .focus = .main, .redraw = true }, .layer = .main },
        .{ .layers = &.{ .settings, .sign_in_over_settings }, .events = &.{.close_sign_in}, .effects = .{ .focus = .settings, .redraw = true }, .layer = .settings },
        .{ .events = &.{.signed_in}, .effects = main_shown, .layer = .main },
    };
    const Case = struct {
        fn layer(case: LayerCase) Layer {
            return switch (case) {
                .main => .main,
                .settings => .settings,
                .sign_in_over_main => .{ .sign_in = .{ .over = .main } },
                .sign_in_over_settings => .{ .sign_in = .{ .over = .settings } },
            };
        }
        fn has(comptime T: type, set: []const T, value: T) bool {
            return std.mem.indexOfScalar(T, set, value) != null;
        }
        fn facts(session: bool, page: Page, event: Event) Facts {
            const filter = page == .model_filter;
            return .{
                .session_open = session,
                .settings = .{
                    .nested = page == .nested or filter,
                    .takes_key = switch (event) {
                        .enter, .pasted_enter => true,
                        .printable, .pasted_printable => filter,
                        else => false,
                    },
                    .takes_paste = filter,
                },
            };
        }
        fn input(event: Event) Input {
            return switch (event) {
                .printable, .pasted_printable => .{ .key = .{ .intent = null, .printable = true } },
                .enter, .pasted_enter => .{ .key = .{ .intent = null } },
                .escape => .{ .key = .{ .intent = .escape } },
                .ctrl_c => .{ .key = .{ .intent = .exit } },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                .click, .pasted_click => .{ .mouse = .click },
                .wheel => .{ .mouse = .wheel },
                .key_release => .key_release,
                .colors => .colors,
                .focus_out => .other,
                .open_settings => .open_settings,
                .show_main => .show_main,
                .open_sign_in => .open_sign_in,
                .close_sign_in => .close_sign_in,
                .signed_in => .signed_in,
            };
        }
    };
    var used: [rows.len]bool = @splat(false);
    for (all_layers) |layer| for ([_]bool{ false, true }) |session| for (all_pages) |page| for (std.enums.values(Event)) |event| {
        var matched: ?usize = null;
        for (rows, 0..) |row, index| {
            if (!Case.has(LayerCase, row.layers, layer) or !Case.has(bool, row.sessions, session) or !Case.has(Page, row.pages, page) or !Case.has(Event, row.events, event)) continue;
            try std.testing.expectEqual(@as(?usize, null), matched);
            matched = index;
        }
        const row = rows[matched.?];
        used[matched.?] = true;
        const pasting = event == .pasted_printable or event == .pasted_enter or event == .pasted_click or event == .paste_end;
        var state: State = .{ .layer = Case.layer(layer), .paste = if (pasting) .forwarding else .idle };
        const effects = step(&state, Case.facts(session, page, event), Case.input(event));
        const main_pane: Pane = if (session) .session else .overview;
        try std.testing.expectEqual(main_pane, backgroundPane(state, session, true));
        const tag = std.meta.activeTag(state.layer);
        if (effects.focus) |focus| try std.testing.expect(switch (focus) {
            .main, .list, .pointed_list, .current_chat => tag == .main,
            .settings => state.settingsOpen(),
            .sign_in => tag == .sign_in,
        });
        try std.testing.expectEqual(row.effects, effects);
        try std.testing.expectEqual(Case.layer(row.layer orelse layer), state.layer);
        try std.testing.expectEqual(row.pasting orelse pasting, state.inPaste());
    };
    for (used) |hit| try std.testing.expect(hit);

    const Step = struct { input: Input, effects: Effects, layer: LayerCase, pasting: bool };
    const key: Input = .{ .key = .{ .intent = null } };
    const straddles = [_]Step{
        .{ .input = .paste_start, .effects = .{}, .layer = .settings, .pasting = true },
        .{ .input = .open_sign_in, .effects = .{ .focus = .settings, .redraw = true }, .layer = .sign_in_over_settings, .pasting = true },
        .{ .input = key, .effects = .{ .route = .sign_in }, .layer = .sign_in_over_settings, .pasting = true },
        .{ .input = .paste_end, .effects = .{ .route = .sign_in }, .layer = .sign_in_over_settings, .pasting = false },
        .{ .input = .paste_start, .effects = .{ .route = .sign_in }, .layer = .sign_in_over_settings, .pasting = true },
        .{ .input = .close_sign_in, .effects = .{ .focus = .settings, .redraw = true }, .layer = .settings, .pasting = true },
        .{ .input = key, .effects = .{ .route = .swallow }, .layer = .settings, .pasting = true },
        .{ .input = .paste_end, .effects = .{}, .layer = .settings, .pasting = false },
        .{ .input = key, .effects = .{}, .layer = .settings, .pasting = false },
    };
    var state: State = .{ .layer = .settings };
    for (straddles) |expected| {
        try std.testing.expectEqual(expected.effects, step(&state, Case.facts(false, .plain, .enter), expected.input));
        try std.testing.expectEqual(Case.layer(expected.layer), state.layer);
        try std.testing.expectEqual(expected.pasting, state.inPaste());
    }
}

test "Settings gives exit keys to the app even while a form takes input" {
    const input_to_paste = [_]bool{ false, true };
    for ([_]Intent{.exit}) |exit| {
        for (input_to_paste) |takes_paste| {
            const facts: Facts = .{ .settings = .{ .takes_key = true, .takes_paste = takes_paste } };
            const input: Input = .{ .key = .{ .intent = exit } };
            var state: State = .{ .layer = .settings, .paste = .forwarding };
            try std.testing.expectEqual(@as(Effects.Route, if (takes_paste) .pass else .swallow), step(&state, facts, input).route);
            _ = step(&state, facts, .paste_end);
            try std.testing.expectEqual(app_keys, step(&state, facts, input).route);
        }
    }
}

test "SUI-243 every layer, area and input moves the state as the table says" {
    const LayerCase = enum { main, settings, sign_in_over_main, sign_in_over_settings };
    const AreaCase = enum { main, list, settings_row, button };
    const Event = enum { printable, enter, escape, tab, footer_tab, footer_text, paste_start, paste_end, click_list, list_click, chat_click, divider_press, wheel, key_release, colors, other, back_to_list, session_closed, focus_input, focus_feed, focus_chat, show_main, open_settings, open_sign_in, close_sign_in, signed_in };
    const Row = struct {
        layers: []const LayerCase = std.enums.values(LayerCase),
        areas: []const AreaCase = std.enums.values(AreaCase),
        events: []const Event,
        layer: ?LayerCase = null,
        area: ?AreaCase = null,
    };
    const table = [_]Row{
        .{ .events = &.{ .footer_tab, .footer_text }, .area = .main },
        .{ .layers = &.{.main}, .events = &.{ .back_to_list, .list_click, .click_list }, .area = .list },
        .{ .events = &.{.session_closed}, .area = .list },
        .{ .layers = &.{.main}, .areas = &.{ .list, .settings_row }, .events = &.{.chat_click}, .area = .main },
        .{ .layers = &.{.main}, .areas = &.{ .main, .button }, .events = &.{.chat_click} },
        .{ .layers = &.{.main}, .events = &.{ .focus_input, .focus_feed, .focus_chat, .show_main }, .area = .main },
        .{ .layers = &.{ .main, .settings }, .events = &.{.open_settings}, .layer = .settings, .area = .main },
        .{ .layers = &.{ .sign_in_over_main, .sign_in_over_settings }, .events = &.{.open_settings}, .layer = .sign_in_over_settings, .area = .main },
        .{ .layers = &.{ .main, .sign_in_over_main }, .events = &.{.open_sign_in}, .layer = .sign_in_over_main, .area = .main },
        .{ .layers = &.{ .settings, .sign_in_over_settings }, .events = &.{.open_sign_in}, .layer = .sign_in_over_settings, .area = .main },
        .{ .layers = &.{.settings}, .events = &.{ .show_main, .focus_chat }, .layer = .main, .area = .main },
        .{ .layers = &.{ .sign_in_over_main, .sign_in_over_settings }, .events = &.{ .show_main, .focus_chat }, .layer = .sign_in_over_main, .area = .main },
        .{ .events = &.{.signed_in}, .layer = .main, .area = .main },
        .{ .layers = &.{ .main, .settings }, .events = &.{.close_sign_in} },
        .{ .layers = &.{.sign_in_over_main}, .events = &.{.close_sign_in}, .layer = .main },
        .{ .layers = &.{.sign_in_over_settings}, .events = &.{.close_sign_in}, .layer = .settings },
        .{ .layers = &.{.settings}, .events = &.{.printable}, .layer = .main, .area = .main },
        .{ .layers = &.{.settings}, .events = &.{.escape}, .layer = .main },
        .{ .layers = &.{.main}, .events = &.{.printable}, .area = .main },
        .{ .layers = &.{.main}, .areas = &.{ .settings_row, .button }, .events = &.{ .escape, .tab, .paste_start }, .area = .main },
        .{ .layers = &.{.main}, .areas = &.{ .main, .list }, .events = &.{ .escape, .tab, .paste_start } },
        .{ .layers = &.{ .sign_in_over_main, .sign_in_over_settings }, .events = &.{ .printable, .escape } },
        .{ .layers = &.{ .settings, .sign_in_over_main, .sign_in_over_settings }, .events = &.{ .enter, .tab, .paste_start, .paste_end, .wheel, .key_release, .back_to_list, .list_click, .click_list, .chat_click, .focus_input, .focus_feed } },
        .{ .layers = &.{.main}, .events = &.{ .enter, .paste_end, .wheel, .key_release } },
        .{ .events = &.{ .divider_press, .colors, .other } },
    };
    const layerOf = struct {
        fn f(case: LayerCase) Layer {
            return switch (case) {
                .main => .main,
                .settings => .settings,
                .sign_in_over_main => .{ .sign_in = .{ .over = .main } },
                .sign_in_over_settings => .{ .sign_in = .{ .over = .settings } },
            };
        }
    }.f;
    const inputOf = struct {
        fn f(event: Event) Input {
            return switch (event) {
                .printable => .{ .key = .{ .intent = null, .printable = true } },
                .enter => .{ .key = .{ .intent = null, .enter = true } },
                .escape => .{ .key = .{ .intent = .escape } },
                .tab => .{ .key = .{ .intent = .next } },
                .footer_tab => .{ .footer_tab = .{ .has_effort = true, .reverse = false } },
                .footer_text => .{ .footer = .{ .has_effort = true, .input = .text } },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                .click_list => .{ .mouse = .click },
                .list_click => .{ .mouse = .list_click },
                .chat_click => .{ .mouse = .chat_click },
                .divider_press => .{ .mouse = .divider_press },
                .wheel => .{ .mouse = .wheel },
                .key_release => .key_release,
                .colors => .colors,
                .other => .other,
                .back_to_list => .back_to_list,
                .session_closed => .session_closed,
                .focus_input => .focus_input,
                .focus_feed => .focus_feed,
                .focus_chat => .focus_chat,
                .show_main => .show_main,
                .open_settings => .open_settings,
                .open_sign_in => .open_sign_in,
                .close_sign_in => .close_sign_in,
                .signed_in => .signed_in,
            };
        }
    }.f;
    var covered: std.EnumSet(Event) = .empty;
    for (table) |row| for (row.events) |event| covered.insert(event);
    try std.testing.expect(covered.eql(.full));

    var used: [table.len]bool = @splat(false);
    for (std.enums.values(LayerCase)) |layer_case| for (std.enums.values(AreaCase)) |area_case| for (std.enums.values(Target)) |target| {
        if (area_case != .button and target != .list) continue;
        const area: Area = switch (area_case) {
            .main => .main,
            .list => .list,
            .settings_row => .settings_row,
            .button => .{ .button = target },
        };
        for (std.enums.values(Event)) |event| {
            const start: State = .{ .layer = layerOf(layer_case), .area = area };
            var found: ?usize = null;
            for (table, 0..) |row, at| {
                if (std.mem.indexOfScalar(LayerCase, row.layers, layer_case) == null) continue;
                if (std.mem.indexOfScalar(AreaCase, row.areas, area_case) == null) continue;
                if (std.mem.indexOfScalar(Event, row.events, event) == null) continue;
                try std.testing.expectEqual(@as(?usize, null), found);
                found = at;
            }
            const row = table[found orelse return error.NoTableRow];
            used[found.?] = true;

            const facts: Facts = .{ .session_open = true, .wide = true, .mouse_target = if (event == .click_list) .list else null };
            var next = start;
            _ = step(&next, facts, inputOf(event));

            const want_layer = if (row.layer) |case| layerOf(case) else start.layer;
            const want_area: Area = if (row.area) |case| switch (case) {
                .main => .main,
                .list => .list,
                .settings_row => .settings_row,
                .button => unreachable,
            } else start.area;
            try std.testing.expect(std.meta.eql(next.layer, want_layer));
            try std.testing.expect(std.meta.eql(next.area, want_area));
        }
    };
    for (used) |hit| try std.testing.expect(hit);
}

test "Layer answers settings and sign-in open from the one union" {
    try std.testing.expect(!Layer.settingsOpen(.main) and !Layer.signInOpen(.main));
    try std.testing.expect(Layer.settingsOpen(.settings) and !Layer.signInOpen(.settings));
    const over_main: Layer = .{ .sign_in = .{ .over = .main } };
    const over_settings: Layer = .{ .sign_in = .{ .over = .settings } };
    try std.testing.expect(!over_main.settingsOpen() and over_main.signInOpen());
    try std.testing.expect(over_settings.settingsOpen() and over_settings.signInOpen());
}

pub const DraftKey = enum { left, other };
pub const DraftTake = enum { edit, list };

pub fn draftKey(at_start: bool, key: DraftKey) DraftTake {
    return if (at_start and key == .left) .list else .edit;
}

test "keyboard pane travel respects modals, paste, resize and the remembered chat field" {
    for ([_]bool{ false, true }) |wide| for ([_]Field{ .feed, .input, .model, .effort }) |field| {
        var state: State = .{ .field = field };
        const pane: Input = .{ .key = .{ .intent = .pane } };
        var facts: Facts = .{ .wide = wide, .session_open = true };
        facts.frame.markModal(true);
        _ = step(&state, facts, pane);
        try std.testing.expect(state.mainField() == field);
        facts.frame.markModal(false);
        _ = step(&state, facts, .paste_start);
        _ = step(&state, facts, pane);
        try std.testing.expect(state.mainFocused());
        _ = step(&state, facts, .paste_end);
        state.field = field;
        const list = step(&state, facts, pane);
        try std.testing.expect(list.focus == .current_chat and list.route == .swallow);
        try std.testing.expect(layout(state, true, wide).showsList());
        try std.testing.expect(layout(state, true, !wide).showsList());
        facts.wide = !wide;
        const chat = step(&state, facts, pane);
        try std.testing.expect(chat.focus == .main and chat.route == .swallow);
        try std.testing.expect(state.mainField() == field);
    };
}

test "App input draft list domain sends Left at the draft's start to the list" {
    for ([_]struct { bytes: []const u8, cursor: usize }{
        .{ .bytes = "", .cursor = 0 },
        .{ .bytes = "draft", .cursor = 5 },
        .{ .bytes = "draft", .cursor = 0 },
    }) |draft| {
        try std.testing.expectEqual(DraftTake.edit, draftKey(draft.cursor == 0, .other));
        try std.testing.expectEqual(if (draft.cursor == 0) DraftTake.list else .edit, draftKey(draft.cursor == 0, .left));
    }
}

test "App input list activation routes unchanged to its semantic owner" {
    for ([_]bool{ false, true }) |wide| {
        var state: State = .{ .area = .list };
        for ([_]bool{ false, true }) |enter| {
            const result = step(&state, .{ .session_open = wide, .wide = wide }, .{ .key = .{ .intent = null, .enter = enter } });
            try std.testing.expectEqual(Effects.Route{ .overview = .{ .under = .main, .pasted = false } }, result.route);
            try std.testing.expect(state.listFocused());
        }
        const resumed = step(&state, .{ .session_open = true, .wide = wide }, .focus_chat);
        try std.testing.expectEqual(@as(?Effects.Focus, .main), resumed.focus);
        try std.testing.expect(!state.listFocused());
    }
}

test "App input list activation restores chat focus and a blank pane press crosses from the sidebar to the feed" {
    const layers = [_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } }, .{ .sign_in = .{ .over = .settings } } };
    for (layers) |layer| for ([_]bool{ false, true }) |wide| for ([_]bool{ false, true }) |session_open| for ([_]bool{ false, true }) |list_focused| {
        const facts: Facts = .{ .session_open = session_open, .wide = wide };
        var activated: State = .{ .layer = layer, .area = if (list_focused) .list else .main };
        const resume_effects = step(&activated, facts, .focus_chat);
        try std.testing.expectEqual(Effects.Route.pass, resume_effects.route);
        if (layer != .main) {
            var shown: State = .{ .layer = layer, .area = if (list_focused) .list else .main };
            try std.testing.expectEqualDeep(step(&shown, facts, .show_main), resume_effects);
            try std.testing.expectEqualDeep(shown, activated);
            continue;
        }
        try std.testing.expectEqual(Effects.Page.keep, resume_effects.page);
        try std.testing.expectEqual(Layer.main, activated.layer);
        try std.testing.expectEqual(if (session_open) false else list_focused, activated.listFocused());
        try std.testing.expectEqual(if (session_open) @as(?Effects.Focus, .main) else null, resume_effects.focus);
        if (!session_open or !wide) continue;
        var clicked: State = .{ .layer = layer, .area = if (list_focused) .list else .main };
        const click_effects = step(&clicked, facts, .{ .mouse = .chat_click });
        try std.testing.expectEqual(if (list_focused) @as(?Field, .feed) else null, click_effects.field);
        try std.testing.expectEqual(if (list_focused) @as(?Effects.Focus, .main) else null, click_effects.focus);
        try std.testing.expectEqual(resume_effects.page, click_effects.page);
        try std.testing.expect(!clicked.listFocused());
    };
}

test "App input leaves chat gestures to their widgets while the composer takes focus on press" {
    for ([_]?Target{ null, .feed, .connection, .model, .effort, .info }) |target| {
        for ([_]Area{ .main, .{ .button = .stop }, .list, .settings_row }) |area| for (std.enums.values(Field)) |field| {
            var state: State = .{ .area = area, .field = field };
            const original = state;
            const facts: Facts = .{ .session_open = true, .mouse_target = target };
            const press = step(&state, facts, .{ .mouse = .chat_click });
            switch (area) {
                .main, .button => {
                    try std.testing.expectEqual(Effects{ .cancel_footer_choice = true }, press);
                    try std.testing.expectEqualDeep(original, state);
                },
                .list, .settings_row => {
                    try std.testing.expectEqual(Target.feed, currentFocus(state));
                    try std.testing.expectEqual(@as(?Effects.Focus, .main), press.focus);
                },
            }
            const pressed = state;
            for ([_]Input.Mouse{ .motion, .click }) |mouse| {
                try std.testing.expectEqual(Effects{}, step(&state, .{ .session_open = true }, .{ .mouse = mouse }));
                try std.testing.expectEqualDeep(pressed, state);
            }
            const composer = step(&state, .{ .session_open = true, .mouse_target = .input }, .{ .mouse = .chat_click });
            try std.testing.expectEqual(@as(?Field, .input), composer.field);
            try std.testing.expect(state.draftFocused());
        };
    }
}

test "App input sends presses on drawn controls to their own focus targets" {
    for ([_]Target{ .list, .settings_row, .input, .back, .latest, .details, .needs, .tools, .stop }) |target| {
        var state: State = .{ .area = .list, .field = .feed };
        const effects = step(&state, .{ .session_open = true, .mouse_target = target }, .{ .mouse = .chat_click });
        try std.testing.expectEqual(target, currentFocus(state));
        try std.testing.expectEqual(Effects.Route.pass, effects.route);
    }
}

test "App input admits the sidebar divider only in a wide chat without a cover, modal or paste" {
    const layers = [_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } }, .{ .sign_in = .{ .over = .settings } } };
    const flags = [_]bool{ false, true };
    for (layers) |layer| for (flags) |wide| for (flags) |session_open| for (flags) |modal| for (flags) |pasting| {
        const facts: Facts = .{ .wide = wide, .session_open = session_open, .frame = .{ .modal = modal }, .mouse_target = .input };
        const allowed = layer == .main and wide and session_open and !modal and !pasting;
        for ([_]Area{ .list, .main, .settings_row, .{ .button = .stop } }) |area| {
            const start: State = .{ .layer = layer, .area = area, .field = .model, .paste = if (pasting) .forwarding else .idle };
            var state = start;
            const effect = step(&state, facts, .{ .mouse = .divider_press });
            try std.testing.expectEqual(allowed, sidebarResizeAllowed(start, facts));
            try std.testing.expectEqual(Effects{ .route = if (allowed) .pass else .swallow }, effect);
            try std.testing.expectEqualDeep(start, state);
        }
    };
}

test "App input list focus routes every list event to its semantic owner and mouse returns focus" {
    for ([_]bool{ false, true }) |pasting| {
        var state: State = .{ .area = .list, .paste = if (pasting) .forwarding else .idle };
        for ([_]Input{ .{ .key = .{ .intent = null } }, .paste_start, .paste_end }) |input| {
            const result = step(&state, .{ .session_open = true, .wide = true }, input);
            try std.testing.expect(result.route == .overview);
        }
    }
    var state: State = .{};
    const facts: Facts = .{ .session_open = true, .wide = true };
    const list = step(&state, facts, .{ .mouse = .list_click });
    try std.testing.expect(state.listFocused());
    try std.testing.expectEqual(@as(?Effects.Focus, .pointed_list), list.focus);
    const chat = step(&state, facts, .{ .mouse = .chat_click });
    try std.testing.expect(!state.listFocused());
    try std.testing.expectEqual(@as(?Effects.Focus, .main), chat.focus);
}

test "App input Tab order follows each drawn frame at wide and narrow widths and traps panels" {
    for ([_]bool{ false, true }) |wide| for (std.enums.values(enum { overview, chat, info, settings, keys })) |shown| {
        var frame: Frame = .{ .modal = shown == .info };
        const session_open = shown != .overview;
        if (wide or !session_open) {
            frame.append(.list);
            frame.append(.settings_row);
        }
        if (session_open and shown != .settings and shown != .keys) {
            frame.append(.input);
            if (!wide) frame.append(.back);
            frame.append(.model);
            frame.append(.effort);
            frame.append(.info);
        }
        for (frame.slice(), 0..) |target, index| for ([_]bool{ false, true }) |reverse| {
            var state: State = .{ .layer = if (shown == .settings or shown == .keys) .settings else .main };
            const focus = focusFor(target, .{});
            state.area = focus.area;
            state.field = focus.effects.field orelse .input;
            const facts: Facts = .{ .wide = wide, .session_open = session_open, .frame = frame, .settings = .{ .takes_key = true, .nested = shown == .keys } };
            const result = step(&state, facts, .{ .key = .{ .intent = if (reverse) .previous else .next } });
            if (shown == .settings or shown == .keys) {
                try std.testing.expectEqual(Effects.Route.pass, result.route);
                try std.testing.expect(result.focus == null and result.activate == null);
            } else if (shown == .info) {
                try std.testing.expect(result.route == .session);
                try std.testing.expectEqual(target, currentFocus(state));
            } else {
                const expected = frame.slice()[(index + (if (reverse) frame.len - 1 else @as(usize, 1))) % frame.len];
                try std.testing.expectEqual(expected, currentFocus(state));
                try std.testing.expectEqual(Effects.Route.swallow, result.route);
            }
        };
    };
}

test "App input Tab never activates or edits and paste cannot traverse" {
    var frame: Frame = .{};
    for ([_]Target{ .list, .settings_row, .input, .model, .effort, .info }) |target| frame.append(target);
    var state: State = .{ .area = .list };
    const facts: Facts = .{ .session_open = true, .wide = true, .frame = frame };
    _ = step(&state, facts, .{ .key = .{ .intent = .next } });
    try std.testing.expectEqual(Target.settings_row, currentFocus(state));
    const activate = step(&state, facts, .{ .key = .{ .intent = null, .enter = true } });
    try std.testing.expectEqual(@as(?Target, .settings_row), activate.activate);
    state.paste = .forwarding;
    const pasted = step(&state, facts, .{ .key = .{ .intent = .next } });
    try std.testing.expect(pasted.activate == null and pasted.focus == null);
    try std.testing.expectEqual(Target.settings_row, currentFocus(state));
}

pub fn sui4ChoiceFocus() !void {
    const hits = [_]usize{ 3, 7, 11 };
    for (0..4) |index| for ([_]bool{ false, true }) |reverse| {
        var focus: ChoiceFocus = if (index == 0) .{ .filter = 99 } else .{ .row = hits[index - 1] };
        focus.tab(&hits, reverse);
        const expected = (index + (if (reverse) @as(usize, 3) else 1)) % 4;
        try std.testing.expectEqual(expected == 0, focus == .filter);
        if (expected != 0) try std.testing.expectEqual(@as(?usize, hits[expected - 1]), focus.selected());
    };
    var focus: ChoiceFocus = .{ .filter = 7 };
    focus.tab(&.{}, false);
    try std.testing.expectEqual(@as(?usize, 7), focus.selected());
    try std.testing.expect(focus == .filter);
}

pub fn sui4PasteOwnership() !void {
    for ([_]bool{ false, true }) |wide| for ([_]bool{ false, true }) |session_open| for ([_]bool{ false, true }) |list_focused| for ([_][]const u8{ "", "\n", "text" }) |paste| {
        var state: State = .{ .area = if (list_focused) .list else .main };
        const facts: Facts = .{ .wide = wide, .session_open = session_open };
        const start = step(&state, facts, .paste_start);
        const overview = list_focused or !session_open;
        try std.testing.expectEqual(overview, start.route == .overview);
        try std.testing.expectEqual(!overview, start.route == .session);
        try std.testing.expect(state.inPaste());
        for (paste) |_| {
            const text = step(&state, facts, .{ .key = .{ .printable = true } });
            try std.testing.expectEqual(start.route, text.route);
        }
        const end = step(&state, facts, .paste_end);
        try std.testing.expectEqual(std.meta.activeTag(start.route), std.meta.activeTag(end.route));
        const delivery = if (overview) end.route.overview else end.route.session;
        try std.testing.expect(!delivery.pasted and !state.inPaste());
        try std.testing.expectEqual(list_focused, state.listFocused());
    };
}

test "Option session navigation routes main chords without taking paste or modal custody" {
    for ([_]Intent{.overview}) |intent| for ([_]bool{ false, true }) |wide| for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |focused| for ([_]bool{ false, true }) |pasted| for ([_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } } }) |layer| {
        var state: State = .{ .layer = layer, .area = if (focused) .list else .main, .paste = if (pasted) .forwarding else .idle };
        const effects = step(&state, .{ .wide = wide, .session_open = open }, .{ .key = .{ .intent = intent } });
        if (layer == .sign_in) {
            try std.testing.expect(effects.route == .sign_in);
        } else if (layer == .settings) {
            if (pasted) try std.testing.expect(effects.route == .swallow) else {
                try std.testing.expect(effects.route == .overview);
                try std.testing.expectEqual(Layer.Covered.settings, effects.route.overview.under);
            }
        } else if (layer == .main) {
            if (!pasted or focused or !open) {
                try std.testing.expect(effects.route == .overview);
                try std.testing.expectEqual(pasted, effects.route.overview.pasted);
                if (!pasted) try std.testing.expectEqual(focused or !open, effects.route.overview.list_origin);
            } else try std.testing.expect(effects.route == .session);
        }
        try std.testing.expectEqual(focused, state.listFocused());
        try std.testing.expectEqual(pasted, state.inPaste());
        try std.testing.expect(effects.focus == null);
    };
}

test "drawn slash acceptance owns Tab but not reverse focus traversal" {
    var frame: Frame = .{};
    frame.append(.input);
    frame.append(.model);
    for ([_]bool{ false, true }) |accepts| {
        var state: State = .{};
        const effect = step(&state, .{ .session_open = true, .frame = frame, .accepts_tab = accepts }, .{ .key = .{ .intent = .next } });
        if (accepts) {
            try std.testing.expect(effect.route == .session);
            try std.testing.expectEqual(@as(?Field, null), effect.field);
        } else {
            try std.testing.expect(effect.route == .swallow);
            try std.testing.expectEqual(@as(?Field, .model), effect.field);
        }
    }
    var state: State = .{};
    const reverse = step(&state, .{ .session_open = true, .frame = frame, .accepts_tab = true }, .{ .key = .{ .intent = .previous } });
    try std.testing.expect(reverse.route == .swallow);
    try std.testing.expectEqual(@as(?Field, .model), reverse.field);
}

test "panel identities share wrapping traversal and absent focus recovery" {
    const order = [_]usize{ 2, 5, 9 };
    try std.testing.expectEqual(@as(?usize, 5), tabNextValue(usize, &order, 2, false));
    try std.testing.expectEqual(@as(?usize, 2), tabNextValue(usize, &order, 9, false));
    try std.testing.expectEqual(@as(?usize, 9), tabNextValue(usize, &order, 2, true));
    try std.testing.expectEqual(@as(?usize, 2), tabNextValue(usize, &order, 4, false));
    try std.testing.expectEqual(@as(?usize, 9), tabNextValue(usize, &order, 4, true));
    try std.testing.expectEqual(@as(?usize, null), tabNextValue(usize, &.{}, 2, false));
}

test "drawn slash Tab exemption does not trap sidebar or footer focus" {
    var frame: Frame = .{};
    frame.append(.list);
    frame.append(.input);
    frame.append(.model);
    frame.append(.effort);
    var sidebar: State = .{ .area = .list };
    const into_input = step(&sidebar, .{ .session_open = true, .frame = frame, .accepts_tab = true }, .{ .key = .{ .intent = .next } });
    try std.testing.expect(into_input.route == .swallow);
    try std.testing.expectEqual(@as(?Field, .input), into_input.field);
    try std.testing.expect(sidebar.area == .main);

    var footer: State = .{ .field = .model };
    const into_effort = step(&footer, .{ .session_open = true, .frame = frame, .accepts_tab = true }, .{ .key = .{ .intent = .next } });
    try std.testing.expect(into_effort.route == .swallow);
    try std.testing.expectEqual(@as(?Field, .effort), into_effort.field);
}

test "keys reach the draft only on the main screen's main area with the draft field focused, and the footer field shows only there" {
    const layers = [_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } }, .{ .sign_in = .{ .over = .settings } } };
    const areas = [_]Area{ .main, .list, .settings_row, .{ .button = .back } };
    for (layers) |layer| for (areas) |area| for (std.enums.values(Field)) |field| for ([_]bool{ false, true }) |pasting| {
        errdefer std.debug.print("layer={s} area={s} field={s} pasting={}\n", .{ @tagName(layer), @tagName(area), @tagName(field), pasting });
        const state: State = .{ .layer = layer, .area = area, .field = field, .paste = if (pasting) .forwarding else .idle, .clipboard_generation = 7 };
        const draft = layer == .main and area == .main and field == .input;
        try std.testing.expectEqual(draft, state.draftFocused());
        try std.testing.expectEqual(if (draft and !pasting) @as(?u64, 7) else null, state.clipboardDestination());
        try std.testing.expectEqual(if (area == .main) @as(?Field, field) else null, state.mainField());
        try std.testing.expectEqual(layer.settingsOpen(), state.settingsOpen());
    };
}

test "app_input root layout follows a dialog's pane for focus and keeps the panes behind it when drawn" {
    const Case = struct { layer: Layer, area: @FieldType(State, "area"), session: bool, wide: bool, focus: Layout, drawn: Layout };
    const cases = [_]Case{
        .{ .layer = .main, .area = .main, .session = true, .wide = true, .focus = .{ .split = true, .pane = .session }, .drawn = .{ .split = true, .pane = .session } },
        .{ .layer = .main, .area = .list, .session = true, .wide = false, .focus = .{ .split = false, .pane = .overview }, .drawn = .{ .split = false, .pane = .overview } },
        .{ .layer = .main, .area = .main, .session = true, .wide = false, .focus = .{ .split = false, .pane = .session }, .drawn = .{ .split = false, .pane = .session } },
        .{ .layer = .main, .area = .main, .session = false, .wide = true, .focus = .{ .split = false, .pane = .overview }, .drawn = .{ .split = false, .pane = .overview } },
        .{ .layer = .settings, .area = .main, .session = true, .wide = true, .focus = .{ .split = true, .pane = .settings }, .drawn = .{ .split = true, .pane = .session } },
        .{ .layer = .settings, .area = .list, .session = true, .wide = false, .focus = .{ .split = false, .pane = .settings }, .drawn = .{ .split = false, .pane = .overview } },
        .{ .layer = .{ .sign_in = .{ .over = .main } }, .area = .main, .session = false, .wide = true, .focus = .{ .split = true, .pane = .sign_in }, .drawn = .{ .split = false, .pane = .overview } },
    };
    for (cases) |case| {
        const state: State = .{ .layer = case.layer, .area = case.area };
        try std.testing.expectEqualDeep(case.focus, layout(state, case.session, case.wide));
        try std.testing.expectEqualDeep(case.drawn, drawnLayout(state, case.session, case.wide));
        try std.testing.expectEqual(case.layer == .main, state.onMain());
    }
}

test "app_input keys go to the chat side from its input or buttons, and the list shows its own caret" {
    const Case = struct { area: @FieldType(State, "area"), chat: bool, caret: bool };
    for ([_]Case{
        .{ .area = .main, .chat = true, .caret = false },
        .{ .area = .{ .button = .model }, .chat = true, .caret = false },
        .{ .area = .list, .chat = false, .caret = true },
        .{ .area = .settings_row, .chat = false, .caret = false },
    }) |case| {
        const state: State = .{ .area = case.area };
        try std.testing.expectEqual(case.chat, state.chatKeys());
        try std.testing.expectEqual(case.caret, state.listCaret());
    }
    var frame: Frame = .{};
    frame.append(.list);
    frame.markModal(true);
    try std.testing.expectEqual(@as(usize, 1), frame.count());
    try std.testing.expect(frame.isModal());
}

test "Escape in Settings goes back one level while anything is open inside it, and otherwise closes Settings" {
    const Open = struct { nested: bool, page: Effects.Page, route: Effects.Route, stays: bool };
    for ([_]Open{
        .{ .nested = true, .page = .back, .route = .swallow, .stays = true },
        .{ .nested = false, .page = .reset, .route = .swallow, .stays = false },
    }) |open| {
        var state: State = .{ .layer = .settings };
        const facts: Facts = .{ .settings = .{ .nested = open.nested } };
        const effects = step(&state, facts, .{ .key = .{ .intent = .escape } });
        try std.testing.expectEqual(open.page, effects.page);
        try std.testing.expectEqualDeep(open.route, effects.route);
        try std.testing.expectEqual(open.stays, state.layer.settingsOpen());
    }
}

test "a screen shows the list beside an open chat from the split width up" {
    for ([_]struct { width: u16, wide: bool }{
        .{ .width = 0, .wide = false },
        .{ .width = 46, .wide = false },
        .{ .width = split_at - 1, .wide = false },
        .{ .width = split_at, .wide = true },
        .{ .width = 140, .wide = true },
    }) |case| try std.testing.expectEqual(case.wide, sideBySide(case.width));
}

test "only a sign-in over the main screen with no default chat setting is the first run" {
    const layers = [_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } }, .{ .sign_in = .{ .over = .settings } } };
    for (layers, 0..) |layer, at| for ([_]bool{ false, true }) |has_default| {
        const state: State = .{ .layer = layer };
        try std.testing.expectEqual(at == 2 and !has_default, state.firstRunSignIn(has_default));
    };
}

test "a pointer is a scroll or a move first, then a left press inside lands on the list, divider or chat, and anything else is a plain click" {
    const press: Pointer = .{ .wheel = false, .motion = false, .left_press = true, .inside = true, .side = null, .list_pane = false };
    const Row = struct { Pointer, Input.Mouse };
    var rows = [_]Row{
        .{ press, .chat_click },
        .{ press, .list_click },
        .{ press, .list_click },
        .{ press, .divider_press },
        .{ press, .chat_click },
        .{ press, .click },
        .{ press, .click },
        .{ press, .motion },
        .{ press, .wheel },
        .{ press, .wheel },
    };
    rows[1][0].list_pane = true;
    rows[2][0].side = .list;
    rows[3][0].side = .divider;
    rows[4][0] = .{ .wheel = false, .motion = false, .left_press = true, .inside = true, .side = .chat, .list_pane = true };
    rows[5][0].left_press = false;
    rows[6][0].inside = false;
    rows[7][0].motion = true;
    rows[8][0].wheel = true;
    rows[9][0] = .{ .wheel = true, .motion = true, .left_press = false, .inside = false, .side = .divider, .list_pane = true };
    for (rows) |row| try std.testing.expectEqual(row[1], row[0].mouse());
}

test "the list is on screen beside a split pane or as the overview pane" {
    for (std.enums.values(Pane)) |pane| for ([_]bool{ false, true }) |split| {
        const layout_: Layout = .{ .split = split, .pane = pane };
        try std.testing.expectEqual(split or pane == .overview, layout_.showsList());
    };
}
