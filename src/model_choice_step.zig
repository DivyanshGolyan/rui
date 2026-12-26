const std = @import("std");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
const picker = @import("model_picker.zig");
const app_input = @import("app_input.zig");
const capability = @import("model_capability.zig");

pub const Context = struct {
    query: []const u8,
    provider: connection.Name,
    current: []const u8,
    accept_typed: bool = false,
};

pub fn row(context: Context, entry: picker.Entry) ?picker.Row {
    const selected = entry.offer(context.provider) orelse return null;
    const candidate: picker.Entry = .{ .id = entry.id, .offers = &.{selected} };
    const defaults: picker.Defaults = .{ .model = context.current };
    const literal = if (context.accept_typed and std.mem.eql(u8, context.query, entry.id))
        picker.Query.parse("").row(candidate, defaults)
    else
        null;
    return picker.Query.parse(context.query).row(candidate, defaults) orelse literal;
}

pub const Place = struct {
    score: i32,
    rank: u2,
    at: usize,

    pub fn before(self: Place, other: Place) bool {
        if (self.score != other.score) return self.score > other.score;
        if (self.rank != other.rank) return self.rank > other.rank;
        return self.at < other.at;
    }
};

pub fn place(context: Context, entries: []const picker.Entry, at: usize) ?Place {
    if (at >= entries.len) return null;
    const shown = row(context, entries[at]) orelse return null;
    return .{ .score = shown.score, .rank = shown.offer.rank(), .at = at };
}

pub fn first(context: Context, entries: []const picker.Entry) ?usize {
    return beside(context, entries, null, true);
}

fn beside(context: Context, entries: []const picker.Entry, from: ?Place, down: bool) ?usize {
    var found: ?Place = null;
    for (0..entries.len) |at| {
        const candidate = place(context, entries, at) orelse continue;
        if (from) |origin| if (if (down) !origin.before(candidate) else !candidate.before(origin)) continue;
        const better = if (found) |kept| (if (down) candidate.before(kept) else kept.before(candidate)) else true;
        if (better) found = candidate;
    }
    return if (found) |chosen| chosen.at else null;
}

pub const Held = struct {
    menu: *const picker.Menu,
    revision: u64,
    fallback: bool,
    focused: bool,
    kept: []const u8,
};

pub const Read = struct {
    menu: *const picker.Menu,
    released: bool,
    revision: u64,
};

pub const Bound = struct {
    focus: ?usize,
    no_match: bool,
};

pub const Decision = union(enum) {
    keep,
    cancel,
    bind: Bound,
};

pub fn settle(held: Held, read: Read, context: Context) Decision {
    if (read.released and !held.fallback and !context.accept_typed) return .cancel;
    if (read.revision == held.revision and read.menu == held.menu) return .keep;
    const best = first(context, read.menu.entries);
    var kept: ?usize = null;
    for (read.menu.entries, 0..) |entry, at| if (row(context, entry) != null) {
        if (held.kept.len > 0 and std.mem.eql(u8, entry.id, held.kept)) kept = at;
    };
    if (held.focused and kept == null and !context.accept_typed) return .cancel;
    const focus = if (context.accept_typed) (if (read.released) null else kept) else kept orelse best;
    return .{ .bind = .{ .focus = focus, .no_match = best == null } };
}

pub const Edit = union(enum) {
    revert,
    clear,
    keep,
    select: usize,
};

fn edit(focused: ?usize, entries: []const picker.Entry, context: Context) Edit {
    const best = first(context, entries) orelse return if (context.accept_typed) .clear else .revert;
    const kept = place(context, entries, focused orelse return .{ .select = best }) orelse return .{ .select = best };
    return if (kept.score == place(context, entries, best).?.score) .keep else .{ .select = best };
}

pub const View = struct {
    menu: *const picker.Menu,
    query: []const u8,
    filter_drawn: bool,
};

pub const State = struct {
    active: bool = false,
    accept_typed: bool = false,
    provider: connection.Name = provider_route.nameOf(.codex),
    current: []const u8 = "",
    focus: app_input.ChoiceFocus = .{ .filter = null },
    no_match: bool = false,
    failure: ?[]const u8 = null,

    pub fn opened(entries: []const picker.Entry, provider: connection.Name, current: []const u8, accept_typed: bool) State {
        var state: State = .{ .provider = provider, .current = current };
        const initial = for (entries, 0..) |entry, at| {
            if (std.mem.eql(u8, entry.id, current) and row(state.context(""), entry) != null) break at;
        } else first(state.context(""), entries);
        state.focus.select(initial);
        state.accept_typed = accept_typed;
        state.active = accept_typed or state.focus.selected() != null;
        return state;
    }

    pub fn context(self: *const State, query: []const u8) Context {
        return .{ .query = query, .provider = self.provider, .current = self.current, .accept_typed = self.accept_typed };
    }

    pub const Event = union(enum) {
        cancel,
        bind: Bound,
        caret,
        typed: struct { entries: []const picker.Entry, query: []const u8 },
        move: struct { view: View, hits: []const usize, down: bool },
        tab: struct { hits: []const usize, filter_drawn: bool, reverse: bool },
        click: usize,
        noted: ?[]const u8,
    };

    pub const Effect = enum { none, revert };

    pub fn update(self: *State, event: Event) Effect {
        switch (event) {
            .cancel => self.active = false,
            .bind => |bound| {
                self.no_match = bound.no_match;
                self.focus.select(bound.focus);
            },
            .caret => if (self.focus == .row) self.focus.edit(),
            .typed => |typed| {
                self.focus.edit();
                switch (edit(self.focus.selected(), typed.entries, self.context(typed.query))) {
                    .revert => {
                        self.no_match = true;
                        return .revert;
                    },
                    .clear => {
                        self.no_match = true;
                        self.focus.select(null);
                    },
                    .keep => self.no_match = false,
                    .select => |at| {
                        self.no_match = false;
                        self.focus.select(at);
                    },
                }
            },
            .move => |move| {
                if (self.moved(move.view, move.hits, move.down)) |at| self.focus = .{ .row = at };
            },
            .tab => |tab| if (tab.filter_drawn) self.focus.tab(tab.hits, tab.reverse) else if (self.focus.selected()) |current| {
                if (app_input.tabNextValue(usize, tab.hits, current, tab.reverse)) |next| self.focus = .{ .row = next };
            },
            .click => |at| self.focus = .{ .row = at },
            .noted => |note| self.failure = note,
        }
        return .none;
    }

    fn moved(self: *const State, view: View, hits: []const usize, down: bool) ?usize {
        const at = self.target(view).anchor(self.focus) orelse {
            if (self.no_match or hits.len == 0) return null;
            return if (down) hits[0] else hits[hits.len - 1];
        };
        const filter = self.context(view.query);
        const from = place(filter, view.menu.entries, at) orelse return null;
        return beside(filter, view.menu.entries, from, down) orelse at;
    }

    pub const Pick = union(enum) {
        none,
        refused,
        typed: []const u8,
        entry: usize,

        pub fn anchor(self: Pick, focus: app_input.ChoiceFocus) ?usize {
            return if (self == .entry) self.entry else focus.selected();
        }
    };

    pub fn target(self: *const State, view: View) Pick {
        const selected = self.focus.selected();
        if (self.accept_typed and view.filter_drawn and self.focus == .filter and (view.query.len != 0 or selected == null)) {
            if (!capability.validModelSyntax(view.query)) return .refused;
            if (view.menu.find(view.query)) |at| {
                if (row(self.context(""), view.menu.entries[at]) != null) return .{ .entry = at };
            }
            return .{ .typed = view.query };
        }
        return .{ .entry = selected orelse return .none };
    }

    pub fn pick(self: *State, view: View) Pick {
        const choice = self.target(view);
        if (choice == .refused) _ = self.update(.{ .noted = " · enter a model ID" });
        return choice;
    }
};

const Fixture = struct {
    const provider = provider_route.nameOf(.codex);
    const elsewhere = connection.Name.parse("home").?;
    const offers = [_]picker.Offer{.{ .provider = provider }};
    const context: Context = .{ .query = "", .provider = provider, .current = "" };
    const alpha = [_]picker.Entry{
        .{ .id = "alpha-one", .offers = &offers },
        .{ .id = "alpha-two", .offers = &offers },
    };
    const old = [_]picker.Entry{
        .{ .id = "old-a", .offers = &offers },
        .{ .id = "old-b", .offers = &offers },
    };
    const new_a: picker.Entry = .{ .id = "new-a", .offers = &offers };
    const home_only = [_]picker.Entry{.{ .id = "home-only", .offers = &.{.{ .provider = elsewhere }} }};

    fn menu(entries: []const picker.Entry) picker.Menu {
        return .{ .entries = entries };
    }
};

test "Model choice step keeps a focused entry the replacement still lists, wherever it moves" {
    const replaced = [_]picker.Entry{ Fixture.new_a, Fixture.old[1] };
    const reordered = [_]picker.Entry{ Fixture.old[1], Fixture.old[0] };
    const old_menu = Fixture.menu(&Fixture.old);
    for ([_]struct { entries: []const picker.Entry, focus: usize }{
        .{ .entries = &replaced, .focus = 1 },
        .{ .entries = &reordered, .focus = 0 },
    }) |case| {
        const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = true, .kept = "old-b" };
        const next = Fixture.menu(case.entries);
        const decision = settle(held, .{ .menu = &next, .released = false, .revision = 2 }, Fixture.context);
        try std.testing.expectEqualDeep(Decision{ .bind = .{ .focus = case.focus, .no_match = false } }, decision);
    }
}

test "Model choice step cancels when a replacement drops its focused entry" {
    const old_menu = Fixture.menu(&Fixture.old);
    const replacements = [_][]const picker.Entry{
        &.{Fixture.old[0]},
        &.{},
        &.{ Fixture.new_a, Fixture.old[0] },
    };
    for (replacements) |entries| {
        const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = true, .kept = "old-b" };
        const next = Fixture.menu(entries);
        try std.testing.expectEqual(Decision.cancel, settle(held, .{ .menu = &next, .released = false, .revision = 2 }, Fixture.context));
    }
}

test "Model choice step cancels a focused entry that was never copied" {
    const old_menu = Fixture.menu(&Fixture.old);
    const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = true, .kept = "" };
    const next = Fixture.menu(&Fixture.old);
    try std.testing.expectEqual(Decision.cancel, settle(held, .{ .menu = &next, .released = false, .revision = 2 }, Fixture.context));
}

test "Model choice step with nothing focused binds the first match" {
    const old_menu = Fixture.menu(&Fixture.old);
    const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = false, .kept = "" };
    const next = Fixture.menu(&Fixture.old);
    try std.testing.expectEqualDeep(Decision{ .bind = .{ .focus = 0, .no_match = false } }, settle(held, .{ .menu = &next, .released = false, .revision = 2 }, Fixture.context));
}

test "Model choice step zero-match replacement stays bound with no focus and no match" {
    const old_menu = Fixture.menu(&Fixture.old);
    const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = false, .kept = "" };
    const next = Fixture.menu(&Fixture.home_only);
    const context: Context = .{ .query = "", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqualDeep(Decision{ .bind = .{ .focus = null, .no_match = true } }, settle(held, .{ .menu = &next, .released = false, .revision = 2 }, context));
}

test "Model choice step edit selects the best match, keeps a focus that ties it, or reverts a closed list's zero-match edit" {
    const entries = [_]picker.Entry{
        .{ .id = "console-model", .offers = &Fixture.offers },
        .{ .id = "gpt-sol", .offers = &Fixture.offers },
    };
    const Case = struct { query: []const u8, focused: ?usize = null, edit: Edit };
    for ([_]Case{
        .{ .query = "zzz", .edit = .revert },
        .{ .query = "alpha zz", .focused = 0, .edit = .revert },
        .{ .query = "", .edit = .{ .select = 0 } },
        .{ .query = "", .focused = 1, .edit = .keep },
        .{ .query = "sol", .edit = .{ .select = 1 } },
        .{ .query = "sol", .focused = 0, .edit = .{ .select = 1 } },
        .{ .query = "sol", .focused = 1, .edit = .keep },
        .{ .query = "o", .edit = .{ .select = 0 } },
    }) |case| {
        const context: Context = .{ .query = case.query, .provider = Fixture.provider, .current = "" };
        try std.testing.expectEqualDeep(case.edit, edit(case.focused, &entries, context));
    }
}

test "Model choice state moves through rows best match first, ties in menu order" {
    const entries = [_]picker.Entry{
        .{ .id = "console-model", .offers = &Fixture.offers },
        .{ .id = "gpt-sol", .offers = &Fixture.offers },
        .{ .id = "sol-mini", .offers = &Fixture.offers },
    };
    const view: View = .{ .menu = &.{ .entries = &entries }, .query = "sol", .filter_drawn = true };
    const context: Context = .{ .query = "sol", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqual(@as(?usize, 1), first(context, &entries));
    var state: State = .{ .active = true, .focus = .{ .row = 1 } };
    for ([_]struct { down: bool, to: usize }{
        .{ .down = true, .to = 2 },
        .{ .down = true, .to = 0 },
        .{ .down = true, .to = 0 },
        .{ .down = false, .to = 2 },
        .{ .down = false, .to = 1 },
        .{ .down = false, .to = 1 },
    }) |step| {
        _ = state.update(.{ .move = .{ .view = view, .hits = &.{}, .down = step.down } });
        try std.testing.expectEqual(@as(?usize, step.to), state.focus.selected());
    }
}

test "Model choice step cancels a released source unless it holds the fallback list" {
    const old_menu = Fixture.menu(&Fixture.old);
    const released_menu = Fixture.menu(&Fixture.old);
    const held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = false, .focused = true, .kept = "old-b" };
    try std.testing.expectEqual(Decision.cancel, settle(held, .{ .menu = &released_menu, .released = true, .revision = 2 }, Fixture.context));

    const fallback_held: Held = .{ .menu = &old_menu, .revision = 1, .fallback = true, .focused = true, .kept = "old-b" };
    try std.testing.expectEqual(Decision.keep, settle(fallback_held, .{ .menu = &old_menu, .released = true, .revision = 1 }, Fixture.context));
}

test "Model choice step keeps an unchanged source" {
    const old_menu = Fixture.menu(&Fixture.old);
    const held: Held = .{ .menu = &old_menu, .revision = 4, .fallback = false, .focused = true, .kept = "old-a" };
    try std.testing.expectEqual(Decision.keep, settle(held, .{ .menu = &old_menu, .released = false, .revision = 4 }, Fixture.context));
}

test "Model choice state opens on the current model, else the first row, and opens empty only for a typed ID" {
    const mixed = Fixture.home_only ++ Fixture.old;
    const Case = struct { entries: []const picker.Entry, current: []const u8, accept_typed: bool, focus: ?usize, active: bool };
    for ([_]Case{
        .{ .entries = &mixed, .current = "old-b", .accept_typed = false, .focus = 2, .active = true },
        .{ .entries = &mixed, .current = "gone", .accept_typed = false, .focus = 1, .active = true },
        .{ .entries = &Fixture.home_only, .current = "", .accept_typed = false, .focus = null, .active = false },
        .{ .entries = &Fixture.home_only, .current = "", .accept_typed = true, .focus = null, .active = true },
    }) |case| {
        const state: State = .opened(case.entries, Fixture.provider, case.current, case.accept_typed);
        try std.testing.expectEqual(case.focus, state.focus.selected());
        try std.testing.expectEqual(case.active, state.active);
        try std.testing.expect(state.focus == .filter and !state.no_match and state.failure == null);
    }
}

test "Model choice state moves over rows only, stops at the ends, and enters the shown rows from an empty filter" {
    const entries = [_]picker.Entry{ Fixture.old[0], Fixture.home_only[0], Fixture.old[1] };
    const view: View = .{ .menu = &.{ .entries = &entries }, .query = "", .filter_drawn = true };
    const hits = [_]usize{ 0, 2 };
    const Case = struct { from: ?usize, no_match: bool = false, down: bool, to: ?usize };
    for ([_]Case{
        .{ .from = 0, .down = true, .to = 2 },
        .{ .from = 2, .down = false, .to = 0 },
        .{ .from = 2, .down = true, .to = 2 },
        .{ .from = 0, .down = false, .to = 0 },
        .{ .from = null, .down = true, .to = 0 },
        .{ .from = null, .down = false, .to = 2 },
        .{ .from = null, .no_match = true, .down = true, .to = null },
    }) |case| {
        var state: State = .{ .active = true, .focus = .{ .filter = case.from }, .no_match = case.no_match };
        try std.testing.expectEqual(State.Effect.none, state.update(.{ .move = .{ .view = view, .hits = &hits, .down = case.down } }));
        try std.testing.expectEqual(case.to, state.focus.selected());
        try std.testing.expectEqual(case.to == null, state.focus == .filter);
    }
}

test "Model choice state tabs through the filter only when it is drawn" {
    const hits = [_]usize{ 3, 5 };
    var state: State = .{ .active = true, .focus = .{ .filter = 3 } };
    _ = state.update(.{ .tab = .{ .hits = &hits, .filter_drawn = true, .reverse = false } });
    try std.testing.expectEqualDeep(app_input.ChoiceFocus{ .row = 3 }, state.focus);
    _ = state.update(.{ .tab = .{ .hits = &hits, .filter_drawn = false, .reverse = false } });
    try std.testing.expectEqualDeep(app_input.ChoiceFocus{ .row = 5 }, state.focus);
    _ = state.update(.{ .tab = .{ .hits = &hits, .filter_drawn = false, .reverse = false } });
    try std.testing.expectEqualDeep(app_input.ChoiceFocus{ .row = 3 }, state.focus);
    _ = state.update(.{ .tab = .{ .hits = &hits, .filter_drawn = true, .reverse = true } });
    try std.testing.expectEqualDeep(app_input.ChoiceFocus{ .filter = 3 }, state.focus);
    _ = state.update(.{ .click = 5 });
    try std.testing.expectEqualDeep(app_input.ChoiceFocus{ .row = 5 }, state.focus);
    _ = state.update(.cancel);
    try std.testing.expect(!state.active);
}

test "Model choice state typing refocuses a match, reverts a closed list's dead end, and clears a typed-ID list's focus" {
    const Case = struct { query: []const u8, accept_typed: bool, effect: State.Effect, focus: ?usize, no_match: bool };
    for ([_]Case{
        .{ .query = "two", .accept_typed = false, .effect = .none, .focus = 1, .no_match = false },
        .{ .query = "alpha", .accept_typed = false, .effect = .none, .focus = 0, .no_match = false },
        .{ .query = "zzz", .accept_typed = false, .effect = .revert, .focus = 0, .no_match = true },
        .{ .query = "zzz", .accept_typed = true, .effect = .none, .focus = null, .no_match = true },
    }) |case| {
        var state: State = .{ .active = true, .accept_typed = case.accept_typed, .focus = .{ .filter = 0 }, .no_match = !case.no_match };
        try std.testing.expectEqual(case.effect, state.update(.{ .typed = .{ .entries = &Fixture.alpha, .query = case.query } }));
        try std.testing.expectEqual(case.focus, state.focus.selected());
        try std.testing.expectEqual(case.no_match, state.no_match);
    }
}

test "Model choice state picks the typed ID only from a drawn startup filter, and refuses one that is not an ID" {
    const Case = struct { accept_typed: bool, focus: app_input.ChoiceFocus, query: []const u8, drawn: bool, pick: State.Pick, failure: bool = false };
    for ([_]Case{
        .{ .accept_typed = true, .focus = .{ .filter = 0 }, .query = "my-model", .drawn = true, .pick = .{ .typed = "my-model" } },
        .{ .accept_typed = true, .focus = .{ .filter = 0 }, .query = "old-b", .drawn = true, .pick = .{ .entry = 1 } },
        .{ .accept_typed = true, .focus = .lost, .query = "old-b", .drawn = true, .pick = .none },
        .{ .accept_typed = true, .focus = .{ .filter = null }, .query = "", .drawn = true, .pick = .refused, .failure = true },
        .{ .accept_typed = true, .focus = .{ .filter = 0 }, .query = "two words", .drawn = true, .pick = .refused, .failure = true },
        .{ .accept_typed = true, .focus = .{ .filter = 0 }, .query = "", .drawn = true, .pick = .{ .entry = 0 } },
        .{ .accept_typed = true, .focus = .{ .filter = 0 }, .query = "my-model", .drawn = false, .pick = .{ .entry = 0 } },
        .{ .accept_typed = true, .focus = .{ .row = 1 }, .query = "my-model", .drawn = true, .pick = .{ .entry = 1 } },
        .{ .accept_typed = false, .focus = .{ .filter = 0 }, .query = "my-model", .drawn = true, .pick = .{ .entry = 0 } },
        .{ .accept_typed = false, .focus = .{ .filter = null }, .query = "", .drawn = true, .pick = .none },
    }) |case| {
        var state: State = .{ .active = true, .accept_typed = case.accept_typed, .focus = case.focus };
        const view: View = .{ .menu = &.{ .entries = &Fixture.old }, .query = case.query, .filter_drawn = case.drawn };
        try std.testing.expectEqualDeep(case.pick, state.target(view));
        try std.testing.expectEqual(@as(?[]const u8, null), state.failure);
        try std.testing.expectEqualDeep(case.pick, state.pick(view));
        try std.testing.expectEqual(case.failure, state.failure != null);
    }
}

test "Model choice state moves past an entry the filter hides, and a bind sets both match states" {
    const entries = [_]picker.Entry{ Fixture.old[0], Fixture.alpha[0], Fixture.old[1] };
    const view: View = .{ .menu = &.{ .entries = &entries }, .query = "old", .filter_drawn = true };
    var state: State = .{ .active = true, .focus = .{ .row = 0 } };
    _ = state.update(.{ .move = .{ .view = view, .hits = &.{ 0, 2 }, .down = true } });
    try std.testing.expectEqual(@as(?usize, 2), state.focus.selected());
    _ = state.update(.{ .move = .{ .view = view, .hits = &.{ 0, 2 }, .down = false } });
    try std.testing.expectEqual(@as(?usize, 0), state.focus.selected());

    for ([_]Bound{ .{ .focus = null, .no_match = true }, .{ .focus = 1, .no_match = false } }) |bound| {
        state.no_match = !bound.no_match;
        _ = state.update(.{ .bind = bound });
        try std.testing.expectEqual(bound.no_match, state.no_match);
        try std.testing.expectEqual(bound.focus, state.focus.selected());
    }

    _ = state.update(.{ .noted = " · text couldn't be entered" });
    try std.testing.expect(state.failure != null);
    _ = state.update(.{ .noted = null });
    try std.testing.expect(state.failure == null);
}
