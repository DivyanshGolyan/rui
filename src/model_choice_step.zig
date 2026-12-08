//! The Model choice picker as plain values: what the person opened, focused and was told (`State`), and the
//! replacement and filter policy. The widget reads its source, asks `settle` what the picker does, sends what
//! the person did and draws. No cells, widths or key codes cross this boundary.
const std = @import("std");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const picker = @import("model_picker.zig");
const app_input = @import("app_input.zig");
const capability = @import("model_capability.zig");

/// The filter text, provider and current model that decide which entries are rows.
pub const Context = struct {
    query: []const u8,
    provider: connection.Name,
    current: []const u8,
    accept_typed: bool = false,
};

/// The row an entry makes for this context, or null when the picker does not list it.
pub fn row(context: Context, entry: picker.Entry) ?picker.Row {
    if (!entry.providers.contains(context.provider)) return null;
    var constrained = entry;
    constrained.providers = .of(&.{context.provider});
    return picker.Query.parse(context.query).row(constrained, .{ .model = context.current, .provider = context.provider });
}

/// What the picker holds before a source read.
pub const Held = struct {
    menu: *const picker.Menu,
    revision: u64,
    /// The built-in list stands in for a source that has not read yet, so a released source keeps it.
    fallback: bool,
    focused: bool,
    /// Copy of the focused entry id, taken while `menu` was still valid.
    kept: []const u8,
};

/// What the source reads now. `released` means the source no longer has a list.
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

/// The single decision for a read: keep the picker as it is, cancel it, or bind it to the replacement.
/// A focused entry stays focused while the replacement still offers its id. An ordinary picker cancels if that
/// entry disappears. A picker that accepts a typed ID stays open and requires a fresh row selection.
pub fn settle(held: Held, read: Read, context: Context) Decision {
    if (read.released and !held.fallback and !context.accept_typed) return .cancel;
    if (read.revision == held.revision and read.menu == held.menu) return .keep;
    var first: ?usize = null;
    var kept: ?usize = null;
    for (read.menu.entries, 0..) |entry, at| if (row(context, entry) != null) {
        if (first == null) first = at;
        if (held.kept.len > 0 and std.mem.eql(u8, entry.id, held.kept)) kept = at;
    };
    if (held.focused and kept == null and !context.accept_typed) return .cancel;
    const focus = if (context.accept_typed) (if (read.released) null else kept) else kept orelse first;
    return .{ .bind = .{ .focus = focus, .no_match = first == null } };
}

/// What a filter edit does. A zero-match edit reverts the editor; otherwise a focus the edit dropped moves to the
/// first match, and a focus it kept stays where it is.
pub const Edit = union(enum) {
    revert,
    clear,
    keep,
    select: usize,
};

pub fn edit(focused: ?usize, entries: []const picker.Entry, context: Context) Edit {
    var first: ?usize = null;
    var kept = false;
    for (entries, 0..) |entry, at| if (row(context, entry) != null) {
        if (first == null) first = at;
        if (focused == at) kept = true;
    };
    const match = first orelse return if (context.accept_typed) .clear else .revert;
    return if (kept) .keep else .{ .select = match };
}

/// What the person has open in the picker: whether it is open, which row or the filter has focus, and the
/// notes the last edit or pick left. The menu itself is fetched data the widget keeps beside it.
pub const State = struct {
    active: bool = false,
    /// A startup picker also takes a typed model ID that no row lists.
    accept_typed: bool = false,
    provider: connection.Name = provider_route.nameOf(.codex),
    current: []const u8 = "",
    focus: app_input.ChoiceFocus = .{ .filter = null },
    /// The last edit matched no row.
    no_match: bool = false,
    failure: ?[]const u8 = null,

    /// Opens on `entries` with an empty filter, focused on the current model or else the first row.
    pub fn opened(entries: []const picker.Entry, provider: connection.Name, current: []const u8, accept_typed: bool) State {
        var state: State = .{ .provider = provider, .current = current };
        for (entries, 0..) |entry, at| if (row(state.context(""), entry) != null) {
            if (state.focus.selected() == null or std.mem.eql(u8, entry.id, current)) state.focus.select(at);
        };
        state.accept_typed = accept_typed;
        state.active = accept_typed or state.focus.selected() != null;
        return state;
    }

    pub fn context(self: *const State, query: []const u8) Context {
        return .{ .query = query, .provider = self.provider, .current = self.current, .accept_typed = self.accept_typed };
    }

    pub fn cancel(self: *State) void {
        self.active = false;
    }

    /// Takes the replacement menu `settle` chose to bind.
    pub fn bind(self: *State, bound: Bound) void {
        self.no_match = bound.no_match;
        self.focus.select(bound.focus);
    }

    /// Moves the focus to the next row up or down. From the filter with nothing focused, it lands on the
    /// first or last shown row (`hits`).
    pub fn move(self: *State, entries: []const picker.Entry, query: []const u8, hits: []const usize, down: bool) void {
        self.focus.browse();
        var at = self.focus.selected() orelse {
            if (!self.no_match and hits.len != 0) self.focus = .{ .row = if (down) hits[0] else hits[hits.len - 1] };
            return;
        };
        while (if (down) at + 1 < entries.len else at > 0) {
            at = if (down) at + 1 else at - 1;
            if (row(self.context(query), entries[at]) != null) {
                self.focus.select(at);
                return;
            }
        }
    }

    /// Tab walks the filter and the shown rows; without a drawn filter it walks the rows alone.
    pub fn tab(self: *State, hits: []const usize, filter_drawn: bool, reverse: bool) void {
        if (filter_drawn) return self.focus.tab(hits, reverse);
        const current = self.focus.selected() orelse return;
        if (app_input.tabNextValue(usize, hits, current, reverse)) |next| self.focus = .{ .row = next };
    }

    /// The filter text changed to `query`: refocus on a match, or say none matched. Returns `.revert` when
    /// the edit must be undone because a picker that takes no typed ID would match nothing.
    pub fn typed(self: *State, entries: []const picker.Entry, query: []const u8) enum { kept, revert } {
        switch (edit(self.focus.selected(), entries, self.context(query))) {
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
        return .kept;
    }

    pub const Pick = union(enum) { none, refused, typed, entry: usize };

    /// What Enter or a click picks: the typed ID when the startup filter has focus and holds text (or no row is
    /// focused), else the focused row. A typed ID that is not a model ID is refused with a note.
    pub fn pick(self: *State, query: []const u8, filter_drawn: bool) Pick {
        const use_input = self.accept_typed and filter_drawn and self.focus == .filter and (query.len != 0 or self.focus.selected() == null);
        if (use_input) {
            if (!capability.validModelSyntax(query)) {
                self.failure = " · enter a model ID";
                return .refused;
            }
            return .typed;
        }
        return .{ .entry = self.focus.selected() orelse return .none };
    }
};

const Fixture = struct {
    const provider = provider_route.nameOf(.codex);
    const elsewhere = connection.Name.parse("home").?;
    const providers = connection_names.NameSet.of(&provider_route.built_in_names);
    const context: Context = .{ .query = "", .provider = provider, .current = "" };
    const alpha = [_]picker.Entry{
        .{ .id = "alpha-one", .known = false, .catalogued = false, .providers = providers },
        .{ .id = "alpha-two", .known = false, .catalogued = false, .providers = providers },
    };
    const old = [_]picker.Entry{
        .{ .id = "old-a", .known = false, .catalogued = false, .providers = providers },
        .{ .id = "old-b", .known = false, .catalogued = false, .providers = providers },
    };
    const new_a: picker.Entry = .{ .id = "new-a", .known = false, .catalogued = false, .providers = providers };
    const home_only = [_]picker.Entry{.{ .id = "home-only", .known = false, .catalogued = false, .providers = connection_names.NameSet.of(&.{elsewhere}) }};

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

test "Model choice step edit recovers from a zero-match filter on the first matching edit" {
    const focused: ?usize = null;
    const typed_zero: Context = .{ .query = "zzz", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqual(Edit.revert, edit(focused, &Fixture.alpha, typed_zero));
    const typed_match: Context = .{ .query = "alpha", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqualDeep(Edit{ .select = 0 }, edit(focused, &Fixture.alpha, typed_match));
}

test "Model choice step edit keeps a focus the filter still shows and reverts a zero-match edit" {
    const typed_match: Context = .{ .query = "alpha", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqual(Edit.keep, edit(1, &Fixture.alpha, typed_match));
    const typed_zero: Context = .{ .query = "alpha zz", .provider = Fixture.provider, .current = "" };
    try std.testing.expectEqual(Edit.revert, edit(0, &Fixture.alpha, typed_zero));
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
