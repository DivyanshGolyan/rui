//! Which view the session screen shows, as one table over plain state.
const std = @import("std");

pub const Kind = enum { feed, inspection, details, action, message };
pub const FileView = enum { inspection, details, action };

/// What the view decision reads: the current view and whether an Action is held.
pub const State = struct { view: Kind, held: bool };
pub const Event = union(enum) { show_message, leave_message, show_file: FileView, latest, adopt_action, release_action, withdraw_action };
/// `open` loads a file into the browsing document; `reopen_action` reloads the held Action.
pub const Step = union(enum) { view: Kind, open: FileView, reopen_action };

/// The one decision table for the screen's view; every writer of `view` goes through it.
pub fn next(state: State, event: Event) Step {
    return switch (event) {
        .show_message => .{ .view = .message },
        .leave_message, .latest => if (state.held) .reopen_action else .{ .view = .feed },
        .show_file => |file| .{ .open = file },
        .adopt_action => if (state.view == .feed) .{ .open = .action } else .{ .view = state.view },
        .release_action => .{ .view = .feed },
        .withdraw_action => .{ .view = if (state.view == .action) .feed else state.view },
    };
}

/// What decides which surface takes the pointer's selection and its deadlines: whether the chat's body shows (the
/// person is here and nothing covers it), the view, whether a consent card asks and presents its preview, and whether
/// the main input has focus outside a paste.
pub const Facts = struct { shown: bool, view: Kind, asking: bool, preview: bool, focused: bool, pasting: bool };

/// The one surface whose selection lives; every other surface drops its selection.
pub const Surface = enum { none, feed, preview, document };

pub fn surface(facts: Facts) Surface {
    if (!facts.shown) return .none;
    if (facts.asking) return if (facts.preview) .preview else .none;
    if (facts.view != .feed) return .document;
    return if (facts.focused and !facts.pasting) .feed else .none;
}

/// A quote dragged out of the feed lands in the draft while the feed would hold the selection, whichever
/// pane has the keys.
pub fn quotes(facts: Facts) bool {
    var focused = facts;
    focused.focused = true;
    return surface(focused) == .feed;
}

test "SUI-242 the view table covers every view, with and without a held Action, against every event" {
    const feed: Step = .{ .view = .feed };
    const reopen: Step = .reopen_action;
    var covered: std.EnumSet(std.meta.Tag(Event)) = .empty;
    for (std.enums.values(Kind)) |view| for ([_]bool{ false, true }) |held| {
        const stay: Step = .{ .view = view };
        const left: Step = if (held) reopen else feed;
        for ([_]struct { Event, Step }{
            .{ .show_message, .{ .view = .message } },
            .{ .leave_message, left },
            .{ .{ .show_file = .inspection }, .{ .open = .inspection } },
            .{ .{ .show_file = .details }, .{ .open = .details } },
            .{ .{ .show_file = .action }, .{ .open = .action } },
            .{ .latest, left },
            .{ .adopt_action, if (view == .feed) .{ .open = .action } else stay },
            .{ .release_action, feed },
            .{ .withdraw_action, if (view == .action) feed else stay },
        }) |row| {
            covered.insert(std.meta.activeTag(row[0]));
            try std.testing.expectEqualDeep(row[1], next(.{ .view = view, .held = held }, row[0]));
        }
    };
    try std.testing.expect(covered.eql(.full));
}

test "SUI-144 a selection lives on the feed only with focus outside a paste, on a card's preview while it asks, and on a page otherwise" {
    const flags = [_]bool{ false, true };
    for (flags) |shown| for (std.enums.values(Kind)) |view| for (flags) |asking| for (flags) |preview| for (flags) |focused| for (flags) |pasting| {
        errdefer std.debug.print("shown={} view={s} asking={} preview={} focused={} pasting={}\n", .{ shown, @tagName(view), asking, preview, focused, pasting });
        const want: Surface = if (!shown)
            .none
        else if (asking and preview)
            .preview
        else if (asking)
            .none
        else if (view != .feed)
            .document
        else if (focused and !pasting)
            .feed
        else
            .none;
        try std.testing.expectEqual(want, surface(.{ .shown = shown, .view = view, .asking = asking, .preview = preview, .focused = focused, .pasting = pasting }));
    };
}

test "a quote lands while the feed shows uncovered with no card asking and no paste running, whatever has focus" {
    const flags = [_]bool{ false, true };
    for (flags) |shown| for (std.enums.values(Kind)) |view| for (flags) |asking| for (flags) |preview| for (flags) |focused| for (flags) |pasting| {
        errdefer std.debug.print("shown={} view={s} asking={} preview={} focused={} pasting={}\n", .{ shown, @tagName(view), asking, preview, focused, pasting });
        const want = shown and view == .feed and !asking and !pasting;
        try std.testing.expectEqual(want, quotes(.{ .shown = shown, .view = view, .asking = asking, .preview = preview, .focused = focused, .pasting = pasting }));
    };
}
