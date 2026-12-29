const std = @import("std");

pub const Kind = enum { feed, inspection, details, action };
pub const FileView = enum { inspection, details };

pub const Facts = struct { shown: bool, view: Kind, asking: bool, focused: bool, pasting: bool };

pub const Surface = enum { none, feed, preview, document };

pub fn surface(facts: Facts) Surface {
    if (!facts.shown) return .none;
    if (facts.asking) return .preview;
    if (facts.view != .feed) return .document;
    return if (facts.focused and !facts.pasting) .feed else .none;
}

pub fn quotes(facts: Facts) bool {
    var focused = facts;
    focused.focused = true;
    return surface(focused) == .feed;
}

test "SUI-144 a selection lives on the feed only with focus outside a paste, on a card's preview while it asks, and on a page otherwise" {
    const flags = [_]bool{ false, true };
    for (flags) |shown| for (std.enums.values(Kind)) |view| for (flags) |asking| for (flags) |focused| for (flags) |pasting| {
        errdefer std.debug.print("shown={} view={s} asking={} focused={} pasting={}\n", .{ shown, @tagName(view), asking, focused, pasting });
        const want: Surface = if (!shown)
            .none
        else if (asking)
            .preview
        else if (view != .feed)
            .document
        else if (focused and !pasting)
            .feed
        else
            .none;
        try std.testing.expectEqual(want, surface(.{ .shown = shown, .view = view, .asking = asking, .focused = focused, .pasting = pasting }));
    };
}

test "a quote lands while the feed shows uncovered with no card asking and no paste running, whatever has focus" {
    const flags = [_]bool{ false, true };
    for (flags) |shown| for (std.enums.values(Kind)) |view| for (flags) |asking| for (flags) |focused| for (flags) |pasting| {
        errdefer std.debug.print("shown={} view={s} asking={} focused={} pasting={}\n", .{ shown, @tagName(view), asking, focused, pasting });
        const want = shown and view == .feed and !asking and !pasting;
        try std.testing.expectEqual(want, quotes(.{ .shown = shown, .view = view, .asking = asking, .focused = focused, .pasting = pasting }));
    };
}
