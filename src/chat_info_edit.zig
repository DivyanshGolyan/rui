//! What the person is editing in the chat info panel: the chat's name, or a draft of its built-in
//! tools. The panel widget sends what the person did and draws the result; it keeps no copy. The
//! tools draft is the checklist's own ticks, so the list the panel draws is the draft itself.
const std = @import("std");
const tools = @import("built_in_tool.zig");

const all = std.enums.values(tools.BuiltInTool);

pub const Editing = union(enum) {
    none,
    renaming,
    /// One tick per built-in tool, in `BuiltInTool` order, until the draft is saved or dropped.
    tools: [all.len]bool,

    /// Starts a tools draft from the tools the chat has now.
    pub fn openTools(current: tools.Selection) Editing {
        var draft: [all.len]bool = undefined;
        for (all, 0..) |tool, at| draft[at] = current.contains(tool);
        return .{ .tools = draft };
    }

    pub fn isRenaming(self: Editing) bool {
        return self == .renaming;
    }

    /// The ticks the tools checklist draws, while a tools draft is open.
    pub fn ticks(self: *const Editing) ?[]const bool {
        return switch (self.*) {
            .tools => |*draft| draft,
            else => null,
        };
    }

    /// Flips the tool at `at` in the checklist. Does nothing without a tools draft.
    pub fn toggle(self: *Editing, at: usize) void {
        switch (self.*) {
            .tools => |*draft| draft[at] = !draft[at],
            else => {},
        }
    }

    /// The tools the draft keeps, while a tools draft is open.
    pub fn chosen(self: Editing) ?tools.Selection {
        const draft = switch (self) {
            .tools => |draft| draft,
            else => return null,
        };
        var selection: tools.Selection = .empty;
        for (all, draft) |tool, on| if (on) selection.insert(tool);
        return selection;
    }

    /// A tools draft lives only while its checklist is open: once the list closes, the draft goes.
    pub fn listClosed(self: *Editing) void {
        if (self.* == .tools) self.* = .none;
    }
};

pub const Name = union(enum) {
    /// The name holds a line break or tab; the panel shows `note` and keeps editing.
    refused: []const u8,
    save: []const u8,
};

/// What a submitted name does: a chat name is one line.
pub fn submitName(text: []const u8) Name {
    if (std.mem.indexOfAny(u8, text, "\r\n\t") != null) return .{ .refused = " · name must be one line" };
    return .{ .save = text };
}

/// Whether renaming ends after a name went to save: it ends once the save is under way or nothing
/// refused it, and stays open to show a refusal.
pub fn renameEnds(saving: bool, refused: bool) bool {
    return saving or !refused;
}

test "chat info edit tools draft starts from the chat's tools, toggles, and keeps the ticked tools" {
    var current: tools.Selection = .empty;
    current.insert(all[0]);
    var editing: Editing = .openTools(current);
    try std.testing.expectEqual(true, editing.ticks().?[0]);
    try std.testing.expectEqual(false, editing.ticks().?[1]);
    try std.testing.expect(editing.chosen().?.eql(current));

    editing.toggle(1);
    editing.toggle(0);
    var expected: tools.Selection = .empty;
    expected.insert(all[1]);
    try std.testing.expect(editing.chosen().?.eql(expected));
    try std.testing.expect(!editing.isRenaming());
}

test "chat info edit keeps a tools draft only while it is a tools draft" {
    const Case = struct { start: Editing, after_close: std.meta.Tag(Editing), has_ticks: bool, renaming: bool };
    const cases = [_]Case{
        .{ .start = .none, .after_close = .none, .has_ticks = false, .renaming = false },
        .{ .start = .renaming, .after_close = .renaming, .has_ticks = false, .renaming = true },
        .{ .start = .openTools(.full), .after_close = .none, .has_ticks = true, .renaming = false },
    };
    for (cases) |case| {
        var editing = case.start;
        try std.testing.expectEqual(case.has_ticks, editing.ticks() != null);
        try std.testing.expectEqual(case.has_ticks, editing.chosen() != null);
        try std.testing.expectEqual(case.renaming, editing.isRenaming());
        // Toggling outside a tools draft changes nothing.
        editing.toggle(0);
        try std.testing.expectEqual(std.meta.activeTag(case.start), std.meta.activeTag(editing));
        editing.listClosed();
        try std.testing.expectEqual(case.after_close, std.meta.activeTag(editing));
    }
}

test "chat info edit accepts a one-line name and ends renaming unless a refusal shows" {
    try std.testing.expectEqualStrings("plan", submitName("plan").save);
    for ([_][]const u8{ "a\nb", "a\rb", "a\tb" }) |text| try std.testing.expectEqualStrings(" · name must be one line", submitName(text).refused);
    try std.testing.expect(renameEnds(true, true));
    try std.testing.expect(renameEnds(true, false));
    try std.testing.expect(renameEnds(false, false));
    try std.testing.expect(!renameEnds(false, true));
}
