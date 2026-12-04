//! Replacement and filter policy of the Model choice picker as plain values. The widget reads its source, asks
//! `settle` what the picker does, applies the answer and draws. No cells, widths or key codes cross this boundary.
const std = @import("std");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const provider_route = @import("provider_route.zig");
const picker = @import("model_picker.zig");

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
