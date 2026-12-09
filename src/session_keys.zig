const std = @import("std");
const ConsentPolicy = @import("session_consent.zig");
const ActionConsent = @import("ActionConsent.zig");
const session_chrome = @import("session_chrome.zig");
const Say = @import("marks.zig").Say;
const say_text = @import("testing/say_text.zig");
const background_list = @import("background_list.zig");
const image_tiles = @import("image_tiles.zig");
const slash_menu = @import("slash_menu.zig");

pub const Action = enum {
    page_up,
    page_down,
    previous,
    next,
    scroll_up,
    scroll_down,
    latest,
    close,
    expand,
    detach,
    recover,
    stop,
    archive,
    new_chat,
};

pub fn panelAction(action: Action) ?Action {
    return switch (action) {
        .detach, .recover, .stop => action,
        else => null,
    };
}

test "chat info leaves Session-wide actions with the conversation owner" {
    for (std.enums.values(Action)) |action| {
        const expected: ?Action = switch (action) {
            .detach, .recover, .stop => action,
            else => null,
        };
        try std.testing.expectEqual(expected, panelAction(action));
    }
}

pub const AtChoice = union(enum) {
    nothing,
    say: Say,
    perform: Action,
    pick: ConsentPolicy.Choice,
    confirm,
    draft,
};

/// A key at a permission choice, as the shell classified it.
pub const Selection = union(enum) { none, action: Action, left, right, enter, text, refused };

pub fn atChoice(selected: Selection, command_holds: bool) AtChoice {
    return switch (selected) {
        .none => .nothing,
        .action => |action| switch (action) {
            .recover => .{ .say = .attention("Action needs a decision; nothing to retry.") },
            .new_chat => .nothing,
            else => .{ .perform = action },
        },
        .left => .{ .pick = .allow_once },
        .right => .{ .pick = .deny },
        .enter => .confirm,
        .text => if (command_holds) .{ .say = .attention("Command still running. Input ignored.") } else .draft,
        .refused => .{ .say = .attention("Key combination not recognized; nothing authorized.") },
    };
}

test "at the choice only the arrows and Enter act; typing moves to the draft unless a command holds the choice" {
    try std.testing.expectEqual(AtChoice{ .pick = .allow_once }, atChoice(.left, false));
    try std.testing.expectEqual(AtChoice{ .pick = .deny }, atChoice(.right, false));
    try std.testing.expectEqual(AtChoice.confirm, atChoice(.enter, true));
    try std.testing.expectEqual(AtChoice.draft, atChoice(.text, false));
    try say_text.expect("! Command still running. Input ignored.", atChoice(.text, true).say);
    try say_text.expect("! Key combination not recognized; nothing authorized.", atChoice(.refused, false).say);
    try say_text.expect("! Action needs a decision; nothing to retry.", atChoice(.{ .action = .recover }, false).say);
    try std.testing.expectEqual(AtChoice.nothing, atChoice(.none, false));
    try std.testing.expectEqual(AtChoice.nothing, atChoice(.{ .action = .new_chat }, false));
    for ([_]Action{ .stop, .detach, .close, .page_up, .expand }) |action| {
        try std.testing.expectEqual(AtChoice{ .perform = action }, atChoice(.{ .action = action }, false));
    }
}

/// What a named key means to the chat box. tui_keys decides which key is which intent.
pub const Intent = enum { up, down, left, right, escape, next, previous, other };

pub const Key = union(enum) {
    intent: Intent,
    enter,
    host_start,
    text,
    /// Backspace with no modifier.
    backspace,
    /// Delete with no modifier.
    delete,
    other,
    paste_start,
    paste_end,
    paste_image,
};

pub const Input = struct {
    key: Key,
    /// The action the conversation binds this key to, or null when it binds none. tui_keys sets it.
    action: ?Action = null,
    pasted: bool = false,
    finishes_paste: bool = false,

    pub fn bound(input: Input) ?Action {
        if (input.pasted) return null;
        return input.action;
    }

    pub fn closes(input: Input) bool {
        if (input.pasted) return false;
        return switch (input.key) {
            .intent => |intent| intent == .escape,
            else => false,
        };
    }
};

pub const Facts = struct {
    /// A quote selection was held when the key came: any key ends it, and Escape does nothing more.
    quote_held: bool = false,
    /// The running tools' list hides the draft, so it takes every key but Tab, and a paste goes nowhere.
    tools_open: bool = false,
    info_open: bool = false,
    info_choice: bool = false,
    choice: Choice = .closed,
    has_effort: bool = false,
    saving: bool = false,
    draft_empty: bool = true,
    /// The draft holds text; an image alone is not typing, so Tab beside a drawn row moves focus.
    text_typed: bool = false,
    /// The draft shows a sent message that no edit has changed yet.
    recalled: bool = false,
    /// The slash menu is open, so Up and Down move it.
    menu_open: bool = false,
    /// A paste is running in the draft, so Up and Down stay with the paste.
    pasting: bool = false,
    /// Up and Down browse sent messages: the draft shows one, or the typed draft is held while they browse.
    browsing: bool = false,
    /// The chat is live: its feed is followed and nothing else holds the screen, so Escape may clear the draft.
    settled: bool = false,
    /// The last key was an Escape with text in the box, and no other key came since.
    clear_armed: bool = false,
    host_startable: bool = false,
    shown_row: bool = false,
    /// The chat's first message is still being saved, so only recover, close and leave act.
    first_pending: bool = false,
    /// What Backspace would erase: the draft has an image, the caret is at its start, and the draft takes input.
    image_attached: bool = false,
    caret_at_start: bool = true,
    insertable: bool = false,
    send: Send = .{},
    /// The draft's image tiles as the frame presents them; see image_tiles.zig.
    tiles: Tiles = .{},

    pub const Tiles = struct {
        /// How many tiles the frame drew: none when the frame did not draw the composer.
        shown: usize = 0,
        /// The selected tile, when it is among those shown (null: none).
        selected: ?usize = null,
        /// The caret is on the draft's first line, where a plain ↑ selects the last tile shown; read only while tiles show.
        first_line: bool = false,
        /// The slash menu has a pick to accept, so the menu keeps the keys the tiles would take.
        menu_pick: bool = false,
    };

    pub const Choice = enum {
        closed,
        pending,
        shown,
    };

    pub const Send = struct {
        command_active: bool = false,
        upgrade: bool = false,
        saving: bool = false,
        rejected: bool = false,
        host_held: bool = false,
        opening: bool = false,
        preparing: bool = false,
        submitting: bool = false,

        pub const Refusal = enum { command, upgrade, saving, rejected, host, opening, preparing, submitting };

        pub fn refusal(send: Send) ?Refusal {
            if (send.command_active) return .command;
            if (send.upgrade) return .upgrade;
            if (send.saving) return .saving;
            if (send.rejected) return .rejected;
            if (send.host_held) return .host;
            if (send.opening) return .opening;
            if (send.preparing) return .preparing;
            if (send.submitting) return .submitting;
            return null;
        }

        pub fn allowed(send: Send) bool {
            return send.refusal() == null;
        }
    };
};

pub const State = struct {
    footer: *session_chrome.Footer,
    focus: *@import("app_input.zig").State,
    consent: ?*ActionConsent = null,
};

/// What a key means while the feed's items have the keys: move between items, or open or close the one the keys are on.
pub const FeedKey = enum { previous, next, toggle, open, close };

/// The feed's items take ↑↓, Enter, → and ←. Escape hands the keys back to the chat box; typing and pastes go back
/// with the key, so the text lands in the draft. Every other key keeps its meaning.
fn feedRoute(focus: *@import("app_input.zig").State, input: Input) ?Take {
    if (focus.field != .feed) return null;
    if (!input.pasted) switch (input.key) {
        .enter => return .{ .feed = .toggle },
        .intent => |intent| switch (intent) {
            .up => return .{ .feed = .previous },
            .down => return .{ .feed = .next },
            .right => return .{ .feed = .open },
            .left => return .{ .feed = .close },
            .escape => {
                _ = @import("app_input.zig").step(focus, .{}, .focus_input);
                return .taken;
            },
            else => return null,
        },
        .text, .backspace, .delete, .paste_start, .paste_image => {},
        else => return null,
    };
    _ = @import("app_input.zig").step(focus, .{}, .focus_input);
    return null;
}

/// A key that acts on the draft's image tile at `at`.
pub const Tile = struct { at: usize, key: image_tiles.Key };

pub const Take = union(enum) {
    taken,
    /// Escape only ended the held quote.
    quote_ended,
    /// The running tools' list takes the key.
    list: background_list.Key,
    /// The chat is busy saving its first message: say so.
    busy,
    /// The key does nothing: the chat is busy saving its first message, or a paste reached the tools list.
    ignored,
    close_choice,
    panel,
    cancel_panel_choice,
    close_info,
    perform: Action,
    open_choice,
    start_host,
    card: ActionConsent.Input,
    needs_decision,
    consent_draft,
    paste_image,
    take_row,
    back_to_list,
    /// Backspace at the start of a draft with an image removes the image.
    drop_image,
    /// A plain ↑ on the draft's first line selects the last image tile shown.
    tile_enter,
    /// The selected image tile takes the key.
    tile: Tile,
    /// The feed's items have the keys (Shift+Tab from the chat box).
    feed: FeedKey,
    edit: struct { send: bool },
};

/// The draft's image tiles take plain keys only while the draft itself takes them: never during a paste, a first message
/// being saved, a slash menu pick or a row the menu takes, or when focus is off the draft. With a tile selected its keys act
/// on it, and any other key falls through to its owner, which clears the selection. With none selected, a plain ↑ on the
/// draft's first line selects the last tile shown.
fn tileRoute(focus: *const @import("app_input.zig").State, facts: Facts, input: Input) ?Take {
    const tiles = facts.tiles;
    if (input.pasted or focus.field != .input or facts.first_pending or facts.shown_row or tiles.menu_pick or tiles.shown == 0) return null;
    if (tiles.selected) |at| {
        const key: image_tiles.Key = switch (input.key) {
            .intent => |intent| switch (intent) {
                .left => .previous,
                .right => .next,
                .down, .escape => .leave,
                else => return null,
            },
            .enter => .open,
            .backspace, .delete => .remove,
            else => return null,
        };
        return .{ .tile = .{ .at = at, .key = key } };
    }
    if (tiles.first_line and input.key == .intent and input.key.intent == .up) return .tile_enter;
    return null;
}

pub fn step(state: State, facts: Facts, input: Input) Take {
    if (facts.quote_held and input.key == .intent and input.key.intent == .escape) return .quote_ended;
    if (facts.tools_open) switch (input.key) {
        .paste_start, .paste_end => return .ignored,
        .enter => return .{ .list = .enter },
        .intent => |intent| if (intent != .next) return .{ .list = switch (intent) {
            .up => .up,
            .down => .down,
            .escape => .escape,
            else => .other,
        } },
        else => return .{ .list = .other },
    };
    const action = input.bound();
    if (facts.first_pending) switch (action orelse return .busy) {
        .recover, .close, .detach => {},
        else => return .ignored,
    };
    if (!facts.info_open and facts.choice != .closed and input.closes()) return .close_choice;
    if (facts.info_open or facts.choice == .shown) {
        if (action) |name| if (panelAction(name)) |panel| return .{ .perform = panel };
        if (input.closes()) return if (facts.info_choice) .cancel_panel_choice else .close_info;
        return .panel;
    }
    if (input.key == .intent and input.key.intent == .next and !input.pasted and state.focus.field == .input and (slash_menu.Tab{ .row = facts.shown_row, .typed = facts.text_typed, .asking = state.consent != null }).takes()) return .take_row;
    const tab_reverse: ?bool = if (input.key == .intent) switch (input.key.intent) {
        .next => false,
        .previous => true,
        else => null,
    } else null;
    if (!input.pasted) if (tab_reverse) |reverse| {
        _ = @import("app_input.zig").step(state.focus, .{}, .{ .footer_tab = .{ .has_effort = facts.has_effort, .reverse = reverse } });
        _ = state.footer.update(.drop);
        return .taken;
    };
    if (feedRoute(state.focus, input)) |take| return take;
    switch (footer(state.footer, state.focus, .{ .has_effort = facts.has_effort, .opens = !facts.info_open and !facts.saving }, footerKey(input))) {
        .open_choice => return .open_choice,
        .taken => return .taken,
        .forward => {},
    }
    if (input.key == .host_start and !input.pasted and facts.draft_empty and facts.host_startable) return .start_host;
    // The draft's tiles come before the permission draft row's routes, which Enter and Escape would otherwise take; the
    // selector row draws no composer, so it never has tiles.
    if (state.consent == null or state.consent.?.row == .draft) {
        if (tileRoute(state.focus, facts, input)) |take| return take;
    }
    if (state.consent) |consent| return switch (consent.route(rowKey(input))) {
        .screen => .{ .perform = action.? },
        .selector => switch (input.key) {
            .enter => .{ .card = .enter },
            .intent => |intent| switch (intent) {
                .left => .{ .card = .left },
                .right => .{ .card = .right },
                else => .taken,
            },
            .paste_end => .{ .card = .cancel },
            else => .taken,
        },
        .blocked => if (input.key == .enter) .needs_decision else .taken,
        .draft => .consent_draft,
    };
    if (!input.pasted and input.key == .paste_image and state.focus.field == .input) return .paste_image;
    const draft_key: @import("app_input.zig").DraftKey = if (input.key == .intent and input.key.intent == .left and state.focus.field == .input) .left else .other;
    if (!input.pasted and @import("app_input.zig").draftKey(facts.caret_at_start, draft_key) == .list) return .back_to_list;
    if (input.key == .enter and !input.pasted and facts.shown_row) return .take_row;
    if (input.key == .backspace and !input.pasted and facts.image_attached and facts.caret_at_start and facts.insertable) return .drop_image;
    return .{ .edit = .{ .send = facts.send.allowed() } };
}

pub fn rowKey(input: Input) ActionConsent.RowKey {
    if (input.finishes_paste) return .paste_finish;
    if (input.pasted) return if (input.key == .paste_end) .other else .paste;
    if (input.bound()) |action| return if (action == .close) .escape else .screen;
    return switch (input.key) {
        .enter => .enter,
        .intent => |intent| if (intent == .left or intent == .right) .arrows else .other,
        .text, .host_start => .printable,
        .paste_start => .paste,
        .backspace, .delete, .other, .paste_end, .paste_image => .other,
    };
}

/// What an editor action from the chat box means. The chat box is the only owner of this decision:
/// every route that reaches the editor asks here, and the shell only runs the answer.
/// Whether the last key was an Escape that asked once to clear the chat box. Every key takes it, so any key
/// but a second Escape disarms it.
pub const ClearArm = struct {
    on: bool = false,

    /// Whether the key before this one armed the clear; the clear stays disarmed until this key's outcome arms it.
    pub fn take(self: *ClearArm) bool {
        defer self.on = false;
        return self.on;
    }

    pub fn arm(self: *ClearArm) void {
        self.on = true;
    }

    pub fn armed(self: ClearArm) bool {
        return self.on;
    }
};

pub const Editing = union(enum) {
    /// Step the recall toward older messages (true) or newer ones (false).
    recall: bool,
    /// The key keeps its own meaning: an open slash menu moves, or Escape leaves the chat.
    perform: Action,
    /// Up or Down in a paste, or Down with nothing to browse: the key does nothing and the chat does not scroll.
    ignore,
    /// Escape with text in a live chat box: the first one asks once before it clears the box.
    arm_clear,
    /// Escape again in a row with text in the box: the box is cleared.
    clear,
};

/// What an editor action from the chat box means. The chat box is the only owner of this decision:
/// every route that reaches the editor asks here, and the shell only runs the answer. Up browses
/// older sent messages and Down newer ones while browsing, and neither scrolls the chat. An open
/// slash menu keeps Up and Down, and Escape clears a typed draft only after a first Escape asked.
pub fn editorAction(action: Action, facts: Facts) Editing {
    if (facts.menu_open) return .{ .perform = action };
    switch (action) {
        .previous => return if (facts.pasting) .ignore else .{ .recall = true },
        .next => return if (facts.pasting or !facts.browsing) .ignore else .{ .recall = false },
        .close => if (!facts.draft_empty and facts.settled and !facts.pasting and !facts.first_pending) {
            return if (facts.clear_armed) .clear else .arm_clear;
        },
        else => {},
    }
    return .{ .perform = action };
}

test "Up, Down and Escape are decided once for every route: browse, keep their meaning, ignore, or clear the box" {
    const Route = enum { edit, consent_draft, first_pending };
    const Draft = enum { empty, typed, recalled, stashed };
    const Overlay = enum { live, menu, paste, not_live };
    const Armed = enum { unarmed, armed };
    const Arrow = enum { up, down, escape };
    const Result = enum { recall_older, recall_newer, ignored, blocked, arm_clear, clear, keeps_up, keeps_down, keeps_escape, unexpected };
    // Every draft, overlay and armed-Escape combination. `stashed` is a typed draft held while a recall
    // is pending, so Down browses; an edited recalled message is `typed`, and Down does nothing there.
    // `not_live` is a chat that is not settled.
    const Cell = struct { draft: Draft, overlay: Overlay, armed: Armed, up: Result, down: Result, esc: Result };
    const cells = [_]Cell{
        .{ .draft = .empty, .overlay = .live, .armed = .unarmed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .live, .armed = .armed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .menu, .armed = .unarmed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .menu, .armed = .armed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .paste, .armed = .unarmed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .paste, .armed = .armed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .not_live, .armed = .unarmed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .empty, .overlay = .not_live, .armed = .armed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .live, .armed = .unarmed, .up = .recall_older, .down = .ignored, .esc = .arm_clear },
        .{ .draft = .typed, .overlay = .live, .armed = .armed, .up = .recall_older, .down = .ignored, .esc = .clear },
        .{ .draft = .typed, .overlay = .menu, .armed = .unarmed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .menu, .armed = .armed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .paste, .armed = .unarmed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .paste, .armed = .armed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .not_live, .armed = .unarmed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .typed, .overlay = .not_live, .armed = .armed, .up = .recall_older, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .live, .armed = .unarmed, .up = .recall_older, .down = .recall_newer, .esc = .arm_clear },
        .{ .draft = .recalled, .overlay = .live, .armed = .armed, .up = .recall_older, .down = .recall_newer, .esc = .clear },
        .{ .draft = .recalled, .overlay = .menu, .armed = .unarmed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .menu, .armed = .armed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .paste, .armed = .unarmed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .paste, .armed = .armed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .not_live, .armed = .unarmed, .up = .recall_older, .down = .recall_newer, .esc = .keeps_escape },
        .{ .draft = .recalled, .overlay = .not_live, .armed = .armed, .up = .recall_older, .down = .recall_newer, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .live, .armed = .unarmed, .up = .recall_older, .down = .recall_newer, .esc = .arm_clear },
        .{ .draft = .stashed, .overlay = .live, .armed = .armed, .up = .recall_older, .down = .recall_newer, .esc = .clear },
        .{ .draft = .stashed, .overlay = .menu, .armed = .unarmed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .menu, .armed = .armed, .up = .keeps_up, .down = .keeps_down, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .paste, .armed = .unarmed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .paste, .armed = .armed, .up = .ignored, .down = .ignored, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .not_live, .armed = .unarmed, .up = .recall_older, .down = .recall_newer, .esc = .keeps_escape },
        .{ .draft = .stashed, .overlay = .not_live, .armed = .armed, .up = .recall_older, .down = .recall_newer, .esc = .keeps_escape },
    };
    for (std.enums.values(Route)) |route| for (cells) |cell| for (std.enums.values(Arrow)) |key| {
        errdefer std.debug.print("route={s} draft={s} overlay={s} armed={s} key={s}\n", .{ @tagName(route), @tagName(cell.draft), @tagName(cell.overlay), @tagName(cell.armed), @tagName(key) });
        const cell_want: Result = switch (key) {
            .up => cell.up,
            .down => cell.down,
            .escape => cell.esc,
        };
        // A consent draft row blocks Escape before the editor sees it; a first pending message keeps
        // Up and Down from the editor, and Escape still leaves.
        const want: Result = switch (route) {
            .edit => cell_want,
            .consent_draft => if (key == .escape) .blocked else cell_want,
            .first_pending => if (key == .escape) .keeps_escape else .ignored,
        };

        const facts: Facts = .{
            .draft_empty = cell.draft == .empty,
            .text_typed = cell.draft != .empty,
            .recalled = cell.draft == .recalled,
            .browsing = cell.draft == .recalled or cell.draft == .stashed,
            .menu_open = cell.overlay == .menu,
            .pasting = cell.overlay == .paste,
            .settled = cell.overlay != .not_live,
            .clear_armed = cell.armed == .armed,
            .first_pending = route == .first_pending,
        };
        const named: Input = switch (key) {
            .up => namedKey(.up, .previous),
            .down => namedKey(.down, .next),
            .escape => namedKey(.escape, .close),
        };
        var focus_owner: @import("app_input.zig").State = .{ .field = .input };
        var footer_state: session_chrome.Footer = .{};
        var consent: ActionConsent = .{};
        consent.apply(.{ .adopt = 17 });
        consent.row = if (route == .consent_draft) .draft else .selector;
        const take = step(.{ .footer = &footer_state, .focus = &focus_owner, .consent = if (route == .consent_draft) &consent else null }, facts, named);
        const want_take: std.meta.Tag(Take) = switch (route) {
            .edit => .edit,
            .consent_draft => if (key == .escape) .taken else .consent_draft,
            .first_pending => if (key == .escape) .edit else .ignored,
        };
        try std.testing.expectEqual(want_take, std.meta.activeTag(take));

        const got: Result = switch (take) {
            .edit, .consent_draft => switch (editorAction(named.action.?, facts)) {
                .recall => |older| if (older) .recall_older else .recall_newer,
                .perform => |action| switch (action) {
                    .previous => .keeps_up,
                    .next => .keeps_down,
                    .close => .keeps_escape,
                    else => .unexpected,
                },
                .ignore => .ignored,
                .arm_clear => .arm_clear,
                .clear => .clear,
            },
            .ignored => .ignored,
            .taken => .blocked,
            else => .unexpected,
        };
        try std.testing.expectEqual(want, got);
    };
}

pub const FooterTake = enum {
    open_choice,
    taken,
    forward,
};

pub const FooterFacts = struct {
    has_effort: bool,
    opens: bool,
};

pub fn footer(focus: *session_chrome.Footer, owner: *@import("app_input.zig").State, facts: FooterFacts, input: session_chrome.FooterInput) FooterTake {
    const decision = focus.step(owner, facts.has_effort, input);
    if (decision.open_choice != null) {
        if (facts.opens) return .open_choice;
        _ = focus.update(.drop);
    }
    return if (decision.forward) .forward else .taken;
}

fn footerKey(input: Input) session_chrome.FooterInput {
    if (input.key == .paste_start) return .text;
    if (input.pasted) return .other;
    if (input.closes()) return .escape;
    return switch (input.key) {
        .enter => .enter,
        .text, .host_start => .text,
        else => .other,
    };
}

/// A named key as tui_keys hands it over: its intent, and the action the conversation table binds it to.
fn namedKey(intent: Intent, action: ?Action) Input {
    return .{ .key = .{ .intent = intent }, .action = action };
}

test "every key Root hands the Session means one thing in each Session state" {
    const Setup = enum { plain, selector, draft_row, footer_focused, choice_shown, choice_pending, info_open, info_choice, host_held, opening, preparing, command_active, submitting, shown_row };
    const Pressed = enum { printable, pasted_printable, enter, pasted_enter, escape, ctrl_c, ctrl_d, left, right, tab, shift_tab, host_start, paste_start, paste_end };
    const Focus = session_chrome.FooterFocus;
    const Row = ConsentPolicy.Row;
    const Expected = struct {
        setups: []const Setup,
        keys: []const Pressed,
        take: Take,
        focus: ?Focus = null,
        row: ?Row = null,
    };
    const closing = [_]Pressed{.escape};
    const leaving = [_]Pressed{ .ctrl_c, .ctrl_d };
    const main = [_]Setup{ .plain, .choice_pending, .host_held, .opening, .preparing, .command_active, .submitting, .shown_row };
    const sends = [_]Setup{ .plain, .choice_pending, .shown_row };
    const held = [_]Setup{ .host_held, .opening, .preparing, .command_active, .submitting };
    const edits = [_]Pressed{ .printable, .pasted_printable, .pasted_enter, .ctrl_c, .ctrl_d, .right, .paste_start, .paste_end };
    const send: Take = .{ .edit = .{ .send = true } };
    const hold: Take = .{ .edit = .{ .send = false } };
    const rows = [_]Expected{
        .{ .setups = &.{ .plain, .choice_pending, .host_held, .opening, .preparing, .command_active, .submitting }, .keys = &.{.left}, .take = .back_to_list },
        .{ .setups = &.{.shown_row}, .keys = &.{.left}, .take = send },
        .{ .setups = &sends, .keys = &(edits ++ [_]Pressed{.host_start}), .take = send },
        .{ .setups = &held, .keys = &edits, .take = hold },
        .{ .setups = &.{ .plain, .choice_pending }, .keys = &.{.enter}, .take = send },
        .{ .setups = &.{.shown_row}, .keys = &.{ .enter, .tab }, .take = .take_row },
        .{ .setups = &held, .keys = &.{.enter}, .take = hold },
        .{ .setups = &.{ .plain, .shown_row }, .keys = &closing, .take = send },
        .{ .setups = &held, .keys = &closing, .take = hold },
        .{ .setups = &.{.choice_pending}, .keys = &closing, .take = .close_choice },
        .{ .setups = &.{.host_held}, .keys = &.{.host_start}, .take = .start_host },
        .{ .setups = &.{ .opening, .preparing, .command_active, .submitting }, .keys = &.{.host_start}, .take = hold },

        .{ .setups = &.{ .plain, .choice_pending, .host_held, .opening, .preparing, .command_active, .submitting, .selector, .draft_row }, .keys = &.{.tab}, .take = .taken, .focus = .model },
        .{ .setups = &(main ++ [_]Setup{ .selector, .draft_row }), .keys = &.{.shift_tab}, .take = .taken, .focus = .feed },

        .{ .setups = &.{.footer_focused}, .keys = &.{.tab}, .take = .taken, .focus = .effort },
        .{ .setups = &.{.footer_focused}, .keys = &.{.shift_tab}, .take = .taken, .focus = .input },
        .{ .setups = &.{.footer_focused}, .keys = &.{ .printable, .host_start, .paste_start }, .take = send, .focus = .input },
        .{ .setups = &.{.footer_focused}, .keys = &.{ .pasted_printable, .pasted_enter, .ctrl_c, .ctrl_d, .left, .right, .paste_end }, .take = send },
        .{ .setups = &.{.footer_focused}, .keys = &.{.enter}, .take = .open_choice, .focus = .input },
        .{ .setups = &.{.footer_focused}, .keys = &closing, .take = .taken, .focus = .input },
        .{ .setups = &.{ .choice_shown, .info_open, .info_choice }, .keys = &leaving, .take = .{ .perform = .detach } },
        .{ .setups = &.{.choice_shown}, .keys = &closing, .take = .close_choice },
        .{ .setups = &.{.info_open}, .keys = &closing, .take = .close_info },
        .{ .setups = &.{.info_choice}, .keys = &closing, .take = .cancel_panel_choice },
        .{ .setups = &.{ .choice_shown, .info_open, .info_choice }, .keys = &.{ .printable, .pasted_printable, .enter, .pasted_enter, .left, .right, .tab, .shift_tab, .host_start, .paste_start, .paste_end }, .take = .panel },
        .{ .setups = &.{.selector}, .keys = &.{ .printable, .host_start }, .take = .consent_draft, .row = .draft },
        .{ .setups = &.{.selector}, .keys = &.{ .pasted_printable, .pasted_enter, .paste_start }, .take = .consent_draft },
        .{ .setups = &.{.selector}, .keys = &.{.enter}, .take = .{ .card = .enter } },
        .{ .setups = &.{.selector}, .keys = &.{.left}, .take = .{ .card = .left } },
        .{ .setups = &.{.selector}, .keys = &.{.right}, .take = .{ .card = .right } },
        .{ .setups = &.{.selector}, .keys = &.{.paste_end}, .take = .{ .card = .cancel } },
        .{ .setups = &.{.selector}, .keys = &closing, .take = .{ .perform = .close } },
        .{ .setups = &.{.selector}, .keys = &leaving, .take = .{ .perform = .detach } },
        .{ .setups = &.{.draft_row}, .keys = &.{.enter}, .take = .needs_decision },
        .{ .setups = &.{.draft_row}, .keys = &closing, .take = .taken, .row = .selector },
        .{ .setups = &.{.draft_row}, .keys = &(edits ++ [_]Pressed{ .left, .host_start }), .take = .consent_draft },
    };
    const Case = struct {
        fn has(comptime T: type, set: []const T, value: T) bool {
            return std.mem.indexOfScalar(T, set, value) != null;
        }
        fn input(pressed: Pressed) Input {
            return switch (pressed) {
                .printable => .{ .key = .text },
                .pasted_printable => .{ .key = .text, .pasted = true },
                .enter => .{ .key = .enter },
                .pasted_enter => .{ .key = .enter, .pasted = true },
                .escape => namedKey(.escape, .close),
                .ctrl_c => namedKey(.other, .detach),
                .ctrl_d => namedKey(.other, .detach),
                .left => namedKey(.left, null),
                .right => namedKey(.right, null),
                .tab => namedKey(.next, null),
                .shift_tab => namedKey(.previous, null),
                .host_start => .{ .key = .host_start },
                .paste_start => .{ .key = .paste_start, .pasted = true },
                .paste_end => .{ .key = .paste_end },
            };
        }
        fn facts(setup: Setup) Facts {
            return .{
                .info_open = setup == .info_open or setup == .info_choice,
                .info_choice = setup == .info_choice,
                .choice = switch (setup) {
                    .choice_shown => .shown,
                    .choice_pending => .pending,
                    else => .closed,
                },
                .has_effort = true,
                .draft_empty = setup != .shown_row,
                .text_typed = setup == .shown_row,
                .caret_at_start = setup != .shown_row,
                .host_startable = setup == .host_held,
                .shown_row = setup == .shown_row,
                .send = .{
                    .host_held = setup == .host_held,
                    .opening = setup == .opening,
                    .preparing = setup == .preparing,
                    .command_active = setup == .command_active,
                    .submitting = setup == .submitting,
                },
            };
        }
    };
    var used: [rows.len]bool = @splat(false);
    for (std.enums.values(Setup)) |setup| for (std.enums.values(Pressed)) |pressed| {
        errdefer std.debug.print("setup={s} key={s}\n", .{ @tagName(setup), @tagName(pressed) });
        var matched: ?usize = null;
        for (rows, 0..) |row, index| {
            if (!Case.has(Setup, row.setups, setup) or !Case.has(Pressed, row.keys, pressed)) continue;
            try std.testing.expectEqual(@as(?usize, null), matched);
            matched = index;
        }
        const row = rows[matched.?];
        used[matched.?] = true;

        var focus_owner: @import("app_input.zig").State = .{ .field = if (setup == .footer_focused) .model else .input };
        var footer_state: session_chrome.Footer = .{};
        const focus = focus_owner.field;
        var consent: ActionConsent = .{};
        consent.apply(.{ .adopt = 17 });
        if (setup == .draft_row) consent.row = .draft;
        const before = consent.row;
        const waits = setup == .selector or setup == .draft_row;
        const take = step(.{ .footer = &footer_state, .focus = &focus_owner, .consent = if (waits) &consent else null }, Case.facts(setup), Case.input(pressed));
        try std.testing.expectEqual(row.take, take);
        try std.testing.expectEqual(row.focus orelse focus, focus_owner.field);
        try std.testing.expectEqual(row.row orelse before, consent.row);
        try std.testing.expectEqual(@as(?session_chrome.FooterField, if (take == .open_choice) .model else null), footer_state.pending);
    };
    for (used) |hit| try std.testing.expect(hit);
}

test "while the first message saves, a key that names no action says busy, recover, close and leave act as usual, and other actions do nothing" {
    const inputs = [_]Input{
        .{ .key = .text },          .{ .key = .text, .pasted = true }, .{ .key = .enter },
        namedKey(.escape, .close),  namedKey(.other, .detach),         namedKey(.other, .detach),
        namedKey(.other, .recover), namedKey(.other, .stop),           namedKey(.left, null),
        namedKey(.next, null),      .{ .key = .host_start },           .{ .key = .paste_start, .pasted = true },
        .{ .key = .paste_end },
    };
    for (inputs) |input| {
        errdefer std.debug.print("key={any}\n", .{input});
        var owner: @import("app_input.zig").State = .{};
        var focus: session_chrome.Footer = .{};
        const take = step(.{ .footer = &focus, .focus = &owner }, .{ .first_pending = true, .send = .{ .submitting = true } }, input);
        var plain_owner: @import("app_input.zig").State = .{};
        var plain_focus: session_chrome.Footer = .{};
        const plain = step(.{ .footer = &plain_focus, .focus = &plain_owner }, .{ .send = .{ .submitting = true } }, input);
        const want: Take = if (input.bound()) |name| switch (name) {
            .recover, .close, .detach => plain,
            else => .ignored,
        } else .busy;
        try std.testing.expectEqualDeep(want, take);
    }
}

test "Backspace at the start of a draft with an image removes the image only when the draft takes input and the key was typed" {
    for ([_]bool{ false, true }) |pasted| for ([_]bool{ false, true }) |image_attached| for ([_]bool{ false, true }) |caret_at_start| for ([_]bool{ false, true }) |insertable| {
        errdefer std.debug.print("pasted={} image={} start={} insertable={}\n", .{ pasted, image_attached, caret_at_start, insertable });
        var owner: @import("app_input.zig").State = .{};
        var focus: session_chrome.Footer = .{};
        const take = step(.{ .footer = &focus, .focus = &owner }, .{ .draft_empty = false, .image_attached = image_attached, .caret_at_start = caret_at_start, .insertable = insertable }, .{ .key = .backspace, .pasted = pasted });
        const want: Take = if (!pasted and image_attached and caret_at_start and insertable) .drop_image else .{ .edit = .{ .send = true } };
        try std.testing.expectEqualDeep(want, take);
    };
}

test "Left at the start of a typed draft goes back to the list and keeps the draft; elsewhere it moves the caret" {
    for ([_]bool{ false, true }) |draft_empty| for ([_]bool{ false, true }) |caret_at_start| for ([_]bool{ false, true }) |pasted| {
        if (draft_empty and !caret_at_start) continue;
        errdefer std.debug.print("empty={} start={} pasted={}\n", .{ draft_empty, caret_at_start, pasted });
        var owner: @import("app_input.zig").State = .{};
        var focus: session_chrome.Footer = .{};
        const take = step(.{ .footer = &focus, .focus = &owner }, .{ .draft_empty = draft_empty, .caret_at_start = caret_at_start }, .{ .key = .{ .intent = .left }, .pasted = pasted });
        const want: Take = if (caret_at_start and !pasted) .back_to_list else .{ .edit = .{ .send = true } };
        try std.testing.expectEqualDeep(want, take);
    };
}

test "a held quote takes only Escape, and the open tools list takes every key but Tab and drops a paste, before the busy gate" {
    const keys_tried = [_]Input{ namedKey(.up, .previous), namedKey(.down, .next), namedKey(.escape, .close), namedKey(.next, null), namedKey(.left, null), namedKey(.other, .stop), .{ .key = .enter }, .{ .key = .text }, .{ .key = .backspace }, .{ .key = .host_start }, .{ .key = .paste_start }, .{ .key = .paste_end }, .{ .key = .paste_image }, .{ .key = .other } };
    for (keys_tried) |named| for ([_]bool{ false, true }) |pasted| for ([_]bool{ false, true }) |quote_held| for ([_]bool{ false, true }) |tools_open| for ([_]bool{ false, true }) |first_pending| {
        errdefer std.debug.print("key={any} pasted={} quote={} tools={} first={}\n", .{ named.key, pasted, quote_held, tools_open, first_pending });
        const input: Input = .{ .key = named.key, .action = named.action, .pasted = pasted };
        var owner: @import("app_input.zig").State = .{};
        var footer_state: session_chrome.Footer = .{};
        const take = step(.{ .footer = &footer_state, .focus = &owner }, .{ .quote_held = quote_held, .tools_open = tools_open, .first_pending = first_pending, .draft_empty = false }, input);
        var plain_owner: @import("app_input.zig").State = .{};
        var plain_footer: session_chrome.Footer = .{};
        const plain = step(.{ .footer = &plain_footer, .focus = &plain_owner }, .{ .first_pending = first_pending, .draft_empty = false }, input);
        const escape = input.key == .intent and input.key.intent == .escape;
        const want: Take = if (quote_held and escape) .quote_ended else if (!tools_open) plain else switch (input.key) {
            .paste_start, .paste_end => .ignored,
            .enter => .{ .list = .enter },
            .intent => |intent| switch (intent) {
                .up => .{ .list = .up },
                .down => .{ .list = .down },
                .escape => .{ .list = .escape },
                .next => plain,
                else => .{ .list = .other },
            },
            else => .{ .list = .other },
        };
        try std.testing.expectEqualDeep(want, take);
        // Keys the quote or the list take leave the footer and focus as they were.
        if (take == .quote_ended or take == .list) {
            try std.testing.expectEqualDeep(@as(@import("app_input.zig").State, .{}), owner);
            try std.testing.expectEqualDeep(session_chrome.Footer{}, footer_state);
        }
    };
}

test "drawn slash Tab acceptance preserves modal consent paste and footer focus owners" {
    const Case = struct {
        focus: session_chrome.FooterFocus = .input,
        info: bool = false,
        empty: bool = false,
        choice: Facts.Choice = .closed,
        consent: ?ConsentPolicy.Row = null,
        key: Key = .{ .intent = .next },
        pasted: bool = false,
        expected: Take,
        after: session_chrome.FooterFocus,
    };
    for ([_]Case{
        .{ .expected = .take_row, .after = .input },
        .{ .empty = true, .expected = .taken, .after = .model },
        .{ .choice = .pending, .expected = .take_row, .after = .input },
        .{ .focus = .model, .expected = .taken, .after = .effort },
        .{ .focus = .effort, .expected = .taken, .after = .feed },
        .{ .info = true, .expected = .panel, .after = .input },
        .{ .choice = .shown, .expected = .panel, .after = .input },
        .{ .consent = .selector, .expected = .taken, .after = .model },
        .{ .consent = .draft, .expected = .taken, .after = .model },
        .{ .key = .{ .intent = .previous }, .expected = .taken, .after = .feed },
        .{ .pasted = true, .expected = .{ .edit = .{ .send = true } }, .after = .input },
    }) |case| {
        var focus_owner: @import("app_input.zig").State = .{ .field = case.focus };
        var footer_state: session_chrome.Footer = .{};
        var consent: ActionConsent = .{};
        consent.apply(.{ .adopt = 17 });
        consent.row = case.consent orelse .selector;
        try std.testing.expectEqualDeep(case.expected, step(.{ .footer = &footer_state, .focus = &focus_owner, .consent = if (case.consent != null) &consent else null }, .{
            .info_open = case.info,
            .draft_empty = case.empty,
            .text_typed = !case.empty,
            .choice = case.choice,
            .has_effort = true,
            .shown_row = true,
        }, .{ .key = case.key, .pasted = case.pasted }));
        try std.testing.expectEqual(case.after, focus_owner.field);
    }
}

test "the draft's image tiles take keys only on the plain draft and the permission draft row, and every other owner keeps its keys" {
    const Setup = enum { plain, caret_below_first, no_tiles, selector_row, draft_row, info_open, choice_shown, footer_focused, tools_open, slash_pick, first_pending };
    const Pressed = enum { up, down, left, right, enter, backspace, delete, escape };
    const Case = struct {
        fn input(pressed: Pressed) Input {
            return switch (pressed) {
                .up => namedKey(.up, .previous),
                .down => namedKey(.down, .next),
                .left => namedKey(.left, null),
                .right => namedKey(.right, null),
                .enter => .{ .key = .enter },
                .backspace => .{ .key = .backspace },
                .delete => .{ .key = .delete },
                .escape => namedKey(.escape, .close),
            };
        }
        fn facts(setup: Setup, tile_selected: bool) Facts {
            const shown: usize = if (setup == .no_tiles) 0 else 3;
            return .{
                .info_open = setup == .info_open,
                .choice = if (setup == .choice_shown) .shown else .closed,
                .tools_open = setup == .tools_open,
                .first_pending = setup == .first_pending,
                .has_effort = true,
                .draft_empty = false,
                .image_attached = true,
                .caret_at_start = true,
                .insertable = true,
                .tiles = .{
                    .shown = shown,
                    .selected = image_tiles.shown(if (tile_selected) 1 else null, shown),
                    .first_line = setup != .caret_below_first,
                    .menu_pick = setup == .slash_pick,
                },
            };
        }
        fn take(setup: Setup, facts_for: Facts, input_for: Input) Take {
            var focus_owner: @import("app_input.zig").State = .{ .field = if (setup == .footer_focused) .model else .input };
            var footer_state: session_chrome.Footer = .{};
            var consent: ActionConsent = .{};
            consent.apply(.{ .adopt = 17 });
            if (setup == .draft_row) consent.row = .draft;
            const waits = setup == .selector_row or setup == .draft_row;
            return step(.{ .footer = &footer_state, .focus = &focus_owner, .consent = if (waits) &consent else null }, facts_for, input_for);
        }
        /// The take a selected tile gives its keys: ↑ is not one of them, so it falls through to its owner.
        fn selected(pressed: Pressed) ?Take {
            return switch (pressed) {
                .up => null,
                .left => .{ .tile = .{ .at = 1, .key = .previous } },
                .right => .{ .tile = .{ .at = 1, .key = .next } },
                .enter => .{ .tile = .{ .at = 1, .key = .open } },
                .backspace, .delete => .{ .tile = .{ .at = 1, .key = .remove } },
                .down, .escape => .{ .tile = .{ .at = 1, .key = .leave } },
            };
        }
    };
    for (std.enums.values(Setup)) |setup| for ([_]bool{ false, true }) |selected| for (std.enums.values(Pressed)) |pressed| {
        errdefer std.debug.print("setup={s} selected={} key={s}\n", .{ @tagName(setup), selected, @tagName(pressed) });
        const input = Case.input(pressed);
        var without_tiles = Case.facts(setup, selected);
        without_tiles.tiles = .{};
        const baseline = Case.take(setup, without_tiles, input);
        const with_tiles = Case.take(setup, Case.facts(setup, selected), input);
        const draft_takes_tiles = setup == .plain or setup == .caret_below_first or setup == .draft_row;
        const want: Take = if (!draft_takes_tiles) baseline else if (selected) Case.selected(pressed) orelse baseline else if (pressed == .up and setup != .caret_below_first) .tile_enter else baseline;
        try std.testing.expectEqualDeep(want, with_tiles);
    };
}

test "a held Host starts on its key only from an empty draft, and a typed draft takes the key as text" {
    for ([_]bool{ true, false }) |draft_empty| {
        var focus: @import("app_input.zig").State = .{ .field = .input };
        var footer_state: session_chrome.Footer = .{};
        const facts: Facts = .{ .draft_empty = draft_empty, .caret_at_start = draft_empty, .host_startable = true, .send = .{ .host_held = true } };
        const take = step(.{ .footer = &footer_state, .focus = &focus }, facts, .{ .key = .host_start });
        try std.testing.expectEqual(if (draft_empty) Take.start_host else Take{ .edit = .{ .send = false } }, take);
    }
}

test "a footer choice waiting to open is dropped by the next key, Escape doing nothing more, and a click opens one only when nothing covers the chat and no save runs" {
    const Case = struct { input: Input, take: Take, focus: session_chrome.FooterFocus = .input };
    const send: Take = .{ .edit = .{ .send = true } };
    const cases = [_]Case{
        .{ .input = .{ .key = .text }, .take = send },
        .{ .input = .{ .key = .paste_start, .pasted = true }, .take = send },
        .{ .input = .{ .key = .text, .pasted = true }, .take = send },
        .{ .input = .{ .key = .enter }, .take = send },
        .{ .input = namedKey(.escape, .close), .take = .taken },
        .{ .input = namedKey(.right, null), .take = send },
        .{ .input = namedKey(.next, null), .take = .taken, .focus = .model },
        .{ .input = namedKey(.previous, null), .take = .taken, .focus = .feed },
    };
    for (cases) |case| {
        var focus: @import("app_input.zig").State = .{ .field = .input };
        var footer_state: session_chrome.Footer = .{ .pending = .model };
        const take = step(.{ .footer = &footer_state, .focus = &focus }, .{ .has_effort = true }, case.input);
        try std.testing.expectEqual(case.take, take);
        try std.testing.expectEqual(case.focus, focus.field);
        try std.testing.expectEqual(@as(?session_chrome.FooterField, null), footer_state.pending);
    }
    for ([_]bool{ true, false }) |opens| {
        var focus: @import("app_input.zig").State = .{ .field = .input };
        var footer_state: session_chrome.Footer = .{};
        const take = footer(&footer_state, &focus, .{ .has_effort = true, .opens = opens }, .{ .click = .effort });
        try std.testing.expectEqual(if (opens) FooterTake.open_choice else .taken, take);
        try std.testing.expectEqual(if (opens) @as(?session_chrome.FooterField, .effort) else null, footer_state.pending);
    }
}

test "while the feed's items have the keys, arrows and Enter act on them, Escape hands the keys back, and typing goes to the draft" {
    const Want = union(enum) { take: Take, edits };
    const Case = struct { input: Input, want: Want, after: @import("app_input.zig").Field };
    for ([_]Case{
        .{ .input = .{ .key = .{ .intent = .up } }, .want = .{ .take = .{ .feed = .previous } }, .after = .feed },
        .{ .input = .{ .key = .{ .intent = .down } }, .want = .{ .take = .{ .feed = .next } }, .after = .feed },
        .{ .input = .{ .key = .enter }, .want = .{ .take = .{ .feed = .toggle } }, .after = .feed },
        .{ .input = .{ .key = .{ .intent = .right } }, .want = .{ .take = .{ .feed = .open } }, .after = .feed },
        .{ .input = .{ .key = .{ .intent = .left } }, .want = .{ .take = .{ .feed = .close } }, .after = .feed },
        .{ .input = .{ .key = .{ .intent = .escape } }, .want = .{ .take = .taken }, .after = .input },
        .{ .input = .{ .key = .{ .intent = .next } }, .want = .{ .take = .taken }, .after = .input },
        .{ .input = .{ .key = .text }, .want = .edits, .after = .input },
        .{ .input = .{ .key = .backspace }, .want = .edits, .after = .input },
        .{ .input = .{ .key = .enter, .pasted = true }, .want = .edits, .after = .input },
        .{ .input = .{ .key = .{ .intent = .other }, .action = .page_up }, .want = .edits, .after = .feed },
    }) |case| {
        var focus: @import("app_input.zig").State = .{ .field = .feed };
        var footer_state: session_chrome.Footer = .{};
        const take = step(.{ .footer = &footer_state, .focus = &focus }, .{ .has_effort = true }, case.input);
        switch (case.want) {
            .take => |want| try std.testing.expectEqualDeep(want, take),
            .edits => try std.testing.expect(take == .edit),
        }
        try std.testing.expectEqual(case.after, focus.field);
    }
}

test "Tab takes a drawn row only over typed text, and an image alone in the draft leaves Tab to move focus" {
    for ([_]bool{ false, true }) |text| {
        var focus_owner: @import("app_input.zig").State = .{ .field = .input };
        var footer_state: session_chrome.Footer = .{};
        const facts: Facts = .{ .draft_empty = false, .text_typed = text, .shown_row = true, .has_effort = true };
        const take = step(.{ .footer = &footer_state, .focus = &focus_owner, .consent = null }, facts, namedKey(.next, null));
        try std.testing.expectEqual(text, take == .take_row);
    }
}
