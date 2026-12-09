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
/// Where the chat's keys go: the feed's items, the chat box, or a footer choice.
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
    /// A modal candidate holds the keyboard: Tab and the root's own keys stay inside it.
    pub fn isModal(self: *const Frame) bool {
        return self.modal;
    }
    pub fn markModal(self: *Frame, modal: bool) void {
        self.modal = modal;
    }
};

/// What a key means to the focus and app rules. tui_keys maps keys to intents; this file never sees a key.
pub const Intent = enum { exit, escape, overview, next, previous };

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

    pub fn selected(self: ChoiceFocus) ?usize {
        return switch (self) {
            .filter => |at| at,
            .row => |at| at,
        };
    }
    pub fn select(self: *ChoiceFocus, at: ?usize) void {
        self.* = if (self.* == .filter or at == null) .{ .filter = at } else .{ .row = at.? };
    }
    pub fn edit(self: *ChoiceFocus) void {
        self.* = .{ .filter = self.selected() };
    }
    pub fn browse(self: *ChoiceFocus) void {
        if (self.selected()) |at| self.* = .{ .row = at };
    }
    pub fn tab(self: *ChoiceFocus, hits: []const usize, reverse: bool) void {
        if (hits.len == 0) return;
        const at = if (self.* == .filter) @as(usize, 0) else (std.mem.indexOfScalar(usize, hits, self.row) orelse 0) + 1;
        const count = hits.len + 1;
        const next = (at + (if (reverse) count - 1 else @as(usize, 1))) % count;
        self.* = if (next == 0) .{ .filter = self.selected() } else .{ .row = hits[next - 1] };
    }
};

pub const State = struct {
    layer: Layer = .main,
    field: Field = .input,
    area: union(enum) { main, list, settings_row, button: Target } = .main,

    pasting: bool = false,
    clipboard_generation: u64 = 0,

    /// A bracketed paste is arriving: its keys are text, not commands.
    pub fn inPaste(self: State) bool {
        return self.pasting;
    }

    pub fn signInOpen(self: State) bool {
        return self.layer.signInOpen();
    }

    /// The first-run sign-in: it covers the main screen while no default chat setting exists yet, so Esc cannot
    /// leave it and the overview waits behind it.
    pub fn firstRunSignIn(self: State, has_default: bool) bool {
        return self.signInOpen() and !self.settingsOpen() and !has_default;
    }

    /// No dialog covers the panes.
    pub fn onMain(self: State) bool {
        return self.layer == .main;
    }

    /// Whether keys go to the chat side (its input or a chat button) rather than the list side.
    pub fn chatKeys(self: State) bool {
        return switch (self.area) {
            .main, .button => true,
            .list, .settings_row => false,
        };
    }

    /// The list's Settings row has the keyboard.
    pub fn onSettingsRow(self: State) bool {
        return self.area == .settings_row;
    }

    /// The list itself has the keyboard, so the root shows the caret a list field drew.
    pub fn listCaret(self: State) bool {
        return self.area == .list;
    }

    pub fn clipboardDestination(self: State) ?u64 {
        if (!self.draftFocused() or self.pasting) return null;
        return self.clipboard_generation;
    }

    /// Whether keys go to the chat's draft: the main screen, its main area, and the draft field.
    pub fn draftFocused(self: State) bool {
        return self.layer == .main and self.mainFocused() and self.field == .input;
    }

    /// The footer field that holds focus, while the main area has it.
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
    frame: Frame = .{},
    accepts_tab: bool = false,
    mouse_target: ?Target = null,

    pub const Settings = struct {
        reference_open: bool = false,
        choice_open: bool = false,
        takes_key: bool = false,
        takes_paste: bool = false,
        upgrade_takes_escape: bool = false,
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
    focus_search,
    session_closed,
    focus_chat,
    focus_input,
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

/// A mouse event as the root read it: what the terminal reported, and where on the drawn screen it fell.
pub const Pointer = struct {
    /// A wheel or trackpad scroll.
    wheel: bool,
    motion: bool,
    /// A press of the left button without Alt.
    left_press: bool,
    /// Inside the drawn screen.
    inside: bool,
    /// The side of the side-by-side panes under it; null when no split is drawn there.
    side: ?Side,
    /// The one pane in front shows the list.
    list_pane: bool,

    pub const Side = enum { list, divider, chat };

    /// What the event means to the app: a scroll or a move whatever else it was; a press on the list, the divider or
    /// the chat; or else a plain click, which only a drawn target under it turns into an activation.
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

    pub const Page = enum {
        keep,
        close_reference,
        cancel_choice,
        reset,
    };
    pub const Focus = enum { main, list, settings, sign_in };
    pub const Delivery = struct { under: Layer.Covered, pasted: bool, list_origin: bool = true };
    pub const Route = union(enum) {
        pass,
        sign_in,
        overview: Delivery,
        session: Delivery,
        colors,
        swallow,
    };
};

pub const Pane = enum { overview, session, settings, sign_in };

/// The pane in front: a covering layer's page, or else the main column's pane.
pub fn mainPane(state: State, session_open: bool, wide: bool) Pane {
    return switch (state.layer) {
        .main => backgroundPane(state, session_open, wide),
        .settings => .settings,
        .sign_in => .sign_in,
    };
}

/// How the root lays its panes out: the pane in the main column, and whether the list sits beside it.
pub const Layout = struct {
    split: bool,
    pane: Pane,

    /// Whether the list is on screen: beside the pane in front, or as that pane.
    pub fn showsList(self: Layout) bool {
        return self.split or self.pane == .overview;
    }
};

/// The layout the root's focus and clicks follow: a dialog's own pane when one is open.
pub fn layout(state: State, session_open: bool, wide: bool) Layout {
    const pane = mainPane(state, session_open, wide);
    return .{ .split = wide and pane != .overview, .pane = pane };
}

/// The layout the root draws: a covering dialog keeps the panes behind it as they were.
pub fn drawnLayout(state: State, session_open: bool, wide: bool) Layout {
    if (state.onMain()) return layout(state, session_open, wide);
    const pane = backgroundPane(state, session_open, wide);
    return .{ .split = wide and pane != .overview, .pane = pane };
}

/// What a focus owner projects for one frame: how many candidates it wrote, and whether one is modal.
pub const Projection = struct { len: usize, modal: bool = false };

/// The main column's pane, which a covering layer draws over without changing.
pub fn backgroundPane(state: State, session_open: bool, wide: bool) Pane {
    const chat_shown = session_open and (wide or switch (state.area) {
        .list, .settings_row => false,
        else => true,
    });
    return if (chat_shown) .session else .overview;
}

/// The narrowest screen, in columns, that shows the list beside an open chat; a narrower one shows them in turn.
pub const split_at = 100;

/// Whether a screen this many columns wide shows the list beside an open chat.
pub fn sideBySide(width: u16) bool {
    return width >= split_at;
}

pub fn sidebarResizeAllowed(state: State, facts: Facts) bool {
    return state.layer == .main and facts.wide and facts.session_open and !facts.frame.modal and !state.pasting;
}

fn navigated(layer: Layer, page: Effects.Page) Effects {
    const top: Effects.Focus = switch (layer) {
        .main => .main,
        .settings => .settings,
        .sign_in => .sign_in,
    };
    return .{ .page = page, .focus = top, .redraw = true };
}

/// The one transition for the input state: every write to `area` and `layer` happens in `transition`.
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
        .focus_input => {
            if (state.layer != .main) return .{};
            state.area = .main;
            return .{ .field = .input, .focus = .main, .redraw = true };
        },
        .back_to_list => {
            if (!facts.wide or !facts.session_open or state.layer != .main) return .{};
            state.area = .list;
            return .{ .focus = .list, .redraw = true };
        },
        .focus_search => {
            if (state.layer != .main) return .{};
            state.area = .list;
            return .{ .focus = .list, .redraw = true };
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
        .paste_start => state.pasting = true,
        .paste_end => state.pasting = false,
        else => {},
    }
    if (input == .mouse) switch (input.mouse) {
        .divider_press => return if (sidebarResizeAllowed(state.*, facts)) .{} else .{ .route = .swallow },
        .click, .list_click, .chat_click => if (state.pasting) return .{ .route = .swallow },
        .wheel, .motion => {},
    };
    if (state.layer == .sign_in) return .{ .route = .sign_in };
    if (input == .key and state.layer == .settings) {
        const page = facts.settings;
        const key = input.key;
        if (state.pasting) return if (page.takes_paste) .{} else .{ .route = .swallow };
        if (key.intent == .exit) return .{ .route = app_keys, .redraw = true };
        const closes = key.intent == .escape;
        if (closes and page.reference_open) return .{ .page = .close_reference, .route = .swallow, .redraw = true };
        if (closes and page.choice_open) return .{ .page = .cancel_choice, .route = .swallow, .redraw = true };
        if (closes and !page.upgrade_takes_escape) {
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
    if (state.layer == .main and !state.pasting and input == .key and !(facts.frame.modal and facts.session_open) and input.key.intent == .overview)
        return .{ .route = .{ .overview = .{ .under = .main, .pasted = false, .list_origin = state.listFocused() or !facts.session_open } } };
    if (input == .key and !state.pasting and !facts.frame.modal) {
        const move: ?Intent = if (facts.accepts_tab and state.area == .main and state.field == .input and input.key.intent == .next) null else if (input.key.intent) |intent| switch (intent) {
            .next, .previous => intent,
            .exit, .escape, .overview => null,
        } else null;
        if (move) |direction| if (tabNext(facts.frame.slice(), currentFocus(state.*), direction == .previous)) |target| {
            const focus = focusFor(target, .{ .route = .swallow, .redraw = true });
            state.area = focus.area;
            return focus.effects;
        };
        switch (state.area) {
            .settings_row, .button => {
                if (input.key.enter) return .{ .activate = currentFocus(state.*), .route = .swallow, .redraw = true };
                if (input.key.intent == .escape) {
                    state.area = .main;
                    return .{ .field = .input, .focus = .main, .route = .swallow, .redraw = true };
                }
                state.area = .main;
                return .{ .field = .input, .focus = .main, .route = if (facts.session_open) .{ .session = .{ .under = .main, .pasted = false } } else .{ .overview = .{ .under = .main, .pasted = false } }, .redraw = true };
            },
            else => {},
        }
    }

    if (state.layer == .main and input == .mouse and !facts.frame.modal and facts.mouse_target != null and (input.mouse == .click or input.mouse == .list_click or input.mouse == .chat_click)) {
        const target = facts.mouse_target.?;
        // A click in the feed acts on what it hits and leaves the keys in the chat box; only Shift+Tab gives the feed the keys.
        const focus = focusFor(if (target == .connection or target == .model or target == .effort or target == .feed) .input else target, .{ .redraw = true });
        state.area = focus.area;
        return focus.effects;
    }
    if (state.layer == .main and input == .paste_start and !facts.frame.modal and (state.area == .button or state.area == .settings_row)) {
        state.area = .main;
        return .{ .field = .input, .focus = .main, .redraw = true, .route = if (facts.session_open) .{ .session = .{ .under = .main, .pasted = true } } else .{ .overview = .{ .under = .main, .pasted = true } } };
    }
    if (state.layer == .main and input == .mouse and facts.session_open and !facts.frame.modal) switch (input.mouse) {
        .list_click => {
            state.area = .list;
            return .{ .focus = .list, .redraw = true };
        },
        .chat_click => {
            state.area = .main;
            return .{ .field = .input, .focus = .main, .redraw = true };
        },
        else => {},
    };
    if (state.layer != .main or input == .mouse) return .{};
    const delivery: Effects.Delivery = .{ .under = .main, .pasted = state.pasting };
    if (facts.frame.modal and facts.session_open) return .{ .route = .{ .session = delivery } };
    if (state.listFocused()) return .{ .route = .{ .overview = .{ .under = .main, .pasted = state.pasting } } };
    return .{ .route = if (facts.session_open) .{ .session = delivery } else .{ .overview = .{ .under = .main, .pasted = state.pasting } } };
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

/// Where focus lands for `target`, and the effects that go with it. Callers store `area`.
fn focusFor(target: Target, base: Effects) Focused {
    var effects = base;
    switch (target) {
        .list => {
            effects.focus = .list;
            return .{ .area = .list, .effects = effects };
        },
        .settings_row => {
            effects.focus = .list;
            return .{ .area = .settings_row, .effects = effects };
        },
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
        else => {
            effects.focus = .list;
            return .{ .area = .{ .button = target }, .effects = effects };
        },
    }
}

const app_keys: Effects.Route = .{ .overview = .{ .under = .settings, .pasted = false } };

pub fn sui4RootRouting() !void {
    const LayerCase = enum { main, settings, sign_in_over_main, sign_in_over_settings };
    const Page = enum { plain, reference_open, choice_open, model_filter, upgrade_cancellable };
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
        .{ .layers = &.{.settings}, .pages = &.{ .plain, .reference_open, .choice_open, .upgrade_cancellable }, .events = &.{ .pasted_printable, .pasted_enter }, .effects = .{ .route = .swallow } },
        .{ .layers = &.{.settings}, .sessions = &.{false}, .pages = &.{ .plain, .reference_open, .choice_open, .upgrade_cancellable }, .events = &.{.printable}, .effects = .{ .route = app_keys, .redraw = true } },
        .{ .layers = &.{.settings}, .sessions = &.{true}, .pages = &.{ .plain, .reference_open, .choice_open, .upgrade_cancellable }, .events = &.{.printable}, .effects = .{ .page = .reset, .focus = .main, .field = .input, .route = .{ .session = .{ .under = .main, .pasted = false } }, .redraw = true }, .layer = .main },
        .{ .layers = &.{.settings}, .events = &.{.enter}, .effects = .{} },
        .{ .layers = &.{.settings}, .events = &.{.ctrl_c}, .effects = .{ .route = app_keys, .redraw = true } },
        .{ .layers = &.{.settings}, .pages = &.{.reference_open}, .events = &closing, .effects = .{ .page = .close_reference, .route = .swallow, .redraw = true } },
        .{ .layers = &.{.settings}, .pages = &.{ .choice_open, .model_filter }, .events = &closing, .effects = .{ .page = .cancel_choice, .route = .swallow, .redraw = true } },
        .{ .layers = &.{.settings}, .pages = &.{.plain}, .events = &closing, .effects = closed, .layer = .main },
        .{ .layers = &.{.settings}, .pages = &.{.upgrade_cancellable}, .events = &closing, .effects = .{ .route = app_keys, .redraw = true } },
        .{ .layers = &.{ .main, .settings }, .events = &.{.open_settings}, .effects = .{ .page = .close_reference, .focus = .settings, .redraw = true }, .layer = .settings },
        .{ .layers = &signing, .events = &.{.open_settings}, .effects = .{ .page = .close_reference, .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_settings },
        .{ .layers = &.{ .main, .settings }, .events = &.{.show_main}, .effects = main_shown, .layer = .main },
        .{ .layers = &signing, .events = &.{.show_main}, .effects = .{ .page = .reset, .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_main },
        .{ .layers = &.{ .main, .sign_in_over_main }, .events = &.{.open_sign_in}, .effects = .{ .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_main },
        .{ .layers = &.{ .settings, .sign_in_over_settings }, .events = &.{.open_sign_in}, .effects = .{ .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_settings },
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
                    .reference_open = page == .reference_open,
                    .choice_open = page == .choice_open or filter,
                    .takes_key = switch (event) {
                        .enter, .pasted_enter => true,
                        .printable, .pasted_printable => filter,
                        else => false,
                    },
                    .takes_paste = filter,
                    .upgrade_takes_escape = page == .upgrade_cancellable,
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
        var state: State = .{ .layer = Case.layer(layer), .pasting = pasting };
        const effects = step(&state, Case.facts(session, page, event), Case.input(event));
        const main_pane: Pane = if (session) .session else .overview;
        try std.testing.expectEqual(main_pane, backgroundPane(state, session, true));
        const tag = std.meta.activeTag(state.layer);
        if (effects.focus) |focus| try std.testing.expect(switch (focus) {
            .main, .list => tag == .main,
            .settings => tag == .settings,
            .sign_in => tag == .sign_in,
        });
        try std.testing.expectEqual(row.effects, effects);
        try std.testing.expectEqual(Case.layer(row.layer orelse layer), state.layer);
        try std.testing.expectEqual(row.pasting orelse pasting, state.pasting);
    };
    for (used) |hit| try std.testing.expect(hit);

    const Step = struct { input: Input, effects: Effects, layer: LayerCase, pasting: bool };
    const key: Input = .{ .key = .{ .intent = null } };
    const straddles = [_]Step{
        .{ .input = .paste_start, .effects = .{}, .layer = .settings, .pasting = true },
        .{ .input = .open_sign_in, .effects = .{ .focus = .sign_in, .redraw = true }, .layer = .sign_in_over_settings, .pasting = true },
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
        try std.testing.expectEqual(expected.pasting, state.pasting);
    }
}

test "Settings gives exit keys to the app even while a form takes input" {
    const input_to_paste = [_]bool{ false, true };
    for ([_]Intent{.exit}) |exit| {
        for (input_to_paste) |takes_paste| {
            const facts: Facts = .{ .settings = .{ .takes_key = true, .takes_paste = takes_paste, .upgrade_takes_escape = true } };
            const input: Input = .{ .key = .{ .intent = exit } };
            var state: State = .{ .layer = .settings, .pasting = true };
            try std.testing.expectEqual(@as(Effects.Route, if (takes_paste) .pass else .swallow), step(&state, facts, input).route);
            _ = step(&state, facts, .paste_end);
            try std.testing.expectEqual(app_keys, step(&state, facts, input).route);
        }
    }
}

test "SUI-243 every layer, area and input moves the state as the table says" {
    const LayerCase = enum { main, settings, sign_in_over_main, sign_in_over_settings };
    const AreaCase = enum { main, list, settings_row, button };
    const Event = enum { printable, enter, escape, tab, footer_tab, footer_text, paste_start, paste_end, click_list, list_click, chat_click, divider_press, wheel, key_release, colors, other, back_to_list, session_closed, focus_input, focus_chat, show_main, open_settings, open_sign_in, close_sign_in, signed_in };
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
        .{ .layers = &.{.main}, .events = &.{ .focus_input, .chat_click, .focus_chat, .show_main }, .area = .main },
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
        .{ .layers = &.{.main}, .areas = &.{ .settings_row, .button }, .events = &.{ .printable, .escape, .tab, .paste_start }, .area = .main },
        .{ .layers = &.{.main}, .areas = &.{ .main, .list }, .events = &.{ .printable, .escape, .tab, .paste_start } },
        .{ .layers = &.{ .sign_in_over_main, .sign_in_over_settings }, .events = &.{ .printable, .escape } },
        .{ .layers = &.{ .settings, .sign_in_over_main, .sign_in_over_settings }, .events = &.{ .enter, .tab, .paste_start, .paste_end, .wheel, .key_release, .back_to_list, .list_click, .click_list, .chat_click, .focus_input } },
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

/// Left with the caret at the start of the draft goes back to the list and keeps the draft; anywhere else it moves the caret.
pub fn draftKey(at_start: bool, key: DraftKey) DraftTake {
    return if (at_start and key == .left) .list else .edit;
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

test "App input list activation and chat-pane click share one focus transition that keeps the chat's presentation" {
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
        try std.testing.expectEqual(@as(?Field, .input), click_effects.field);
        try std.testing.expectEqual(resume_effects.focus, click_effects.focus);
        try std.testing.expectEqual(resume_effects.page, click_effects.page);
        try std.testing.expectEqualDeep(activated, clicked);
    };
}

test "App input admits the sidebar divider only in a wide chat without a cover, modal or paste" {
    const layers = [_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } }, .{ .sign_in = .{ .over = .settings } } };
    const flags = [_]bool{ false, true };
    for (layers) |layer| for (flags) |wide| for (flags) |session_open| for (flags) |modal| for (flags) |pasting| {
        const facts: Facts = .{ .wide = wide, .session_open = session_open, .frame = .{ .modal = modal }, .mouse_target = .input };
        const allowed = layer == .main and wide and session_open and !modal and !pasting;
        for ([_]Area{ .list, .main, .settings_row, .{ .button = .stop } }) |area| {
            const start: State = .{ .layer = layer, .area = area, .field = .model, .pasting = pasting };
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
        var state: State = .{ .area = .list, .pasting = pasting };
        for ([_]Input{ .{ .key = .{ .intent = null } }, .paste_start, .paste_end }) |input| {
            const result = step(&state, .{ .session_open = true, .wide = true }, input);
            try std.testing.expect(result.route == .overview);
        }
    }
    var state: State = .{};
    const facts: Facts = .{ .session_open = true, .wide = true };
    const list = step(&state, facts, .{ .mouse = .list_click });
    try std.testing.expect(state.listFocused());
    try std.testing.expectEqual(@as(?Effects.Focus, .list), list.focus);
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
            const facts: Facts = .{ .wide = wide, .session_open = session_open, .frame = frame, .settings = .{ .takes_key = true, .reference_open = shown == .keys } };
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
    state.pasting = true;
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
        try std.testing.expect(state.pasting);
        for (paste) |_| {
            const text = step(&state, facts, .{ .key = .{ .intent = null } });
            try std.testing.expectEqual(start.route, text.route);
        }
        const end = step(&state, facts, .paste_end);
        try std.testing.expectEqual(std.meta.activeTag(start.route), std.meta.activeTag(end.route));
        const delivery = if (overview) end.route.overview else end.route.session;
        try std.testing.expect(!delivery.pasted and !state.pasting);
        try std.testing.expectEqual(list_focused, state.listFocused());
    };
}

test "Option session navigation routes main chords without taking paste or modal custody" {
    for ([_]Intent{.overview}) |intent| for ([_]bool{ false, true }) |wide| for ([_]bool{ false, true }) |open| for ([_]bool{ false, true }) |focused| for ([_]bool{ false, true }) |pasted| for ([_]Layer{ .main, .settings, .{ .sign_in = .{ .over = .main } } }) |layer| {
        var state: State = .{ .layer = layer, .area = if (focused) .list else .main, .pasting = pasted };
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
        try std.testing.expectEqual(pasted, state.pasting);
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
        const state: State = .{ .layer = layer, .area = area, .field = field, .pasting = pasting, .clipboard_generation = 7 };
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

test "Escape in Settings closes the Keys page, then a choice, then goes to a cancellable Upgrade, and only then closes Settings" {
    const Open = struct { reference: bool, choice: bool, upgrade: bool, page: Effects.Page, route: Effects.Route, stays: bool };
    const app = Effects.Route{ .overview = .{ .under = .settings, .pasted = false } };
    for ([_]Open{
        .{ .reference = true, .choice = true, .upgrade = true, .page = .close_reference, .route = .swallow, .stays = true },
        .{ .reference = false, .choice = true, .upgrade = true, .page = .cancel_choice, .route = .swallow, .stays = true },
        .{ .reference = false, .choice = false, .upgrade = true, .page = .keep, .route = app, .stays = true },
        .{ .reference = false, .choice = false, .upgrade = false, .page = .reset, .route = .swallow, .stays = false },
    }) |open| {
        var state: State = .{ .layer = .settings };
        const facts: Facts = .{ .settings = .{ .reference_open = open.reference, .choice_open = open.choice, .upgrade_takes_escape = open.upgrade } };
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
