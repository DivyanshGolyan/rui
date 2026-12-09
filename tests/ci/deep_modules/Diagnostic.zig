const std = @import("std");

pub const held_in_mind = 7;

pub const Lint = enum {
    @"module-cycle",
    tangle,
    @"field-leak",
    @"hand-set-flag",
    @"scattered-transition",
    @"shallow-module",
    @"shell-state",
    @"core-read",
    @"shell-decision",

    pub fn name(lint: Lint) []const u8 {
        return @tagName(lint);
    }

    pub fn parse(text: []const u8) ?Lint {
        return std.meta.stringToEnum(Lint, text);
    }

    /// A measured lint's findings carry a number (shell-decision: the decisions made), and its allow
    /// entries record it, so an allowed finding may shrink but never grow.
    pub fn measured(lint: Lint) bool {
        return lint == .@"shell-decision";
    }

    /// The question that leads to a real fix, printed once per lint that has a new finding.
    pub fn help(lint: Lint) []const u8 {
        return switch (lint) {
            .@"module-cycle", .tangle => "what is the intended layer of abstraction, and which module belongs at which layer?",
            .@"field-leak", .@"shallow-module" => "why do these fields or functions exist, and how are they used? Hide them behind a narrow interface, and fix a type's leaks together rather than one at a time.",
            .@"hand-set-flag" => "which one place knows when this field must change? Derive it from what was last drawn, or have the functions return what happened and let that place set it.",
            .@"scattered-transition" => "where is the one decision table for this state? Give the state's own type one transition function that takes what happened and returns the next state; the handlers call it.",
            .@"shell-state" => "which core decides with this fact? Move it into that core's State and have the shell report what happened as an Event.",
            .@"core-read" => "what does the shell need to know? Have the core hand it out as a value (its View, an Effect, facts), so the core alone decides from its State.",
            .@"shell-decision" => "which pure function should make these decisions? Gather the facts first, pass them to a core that returns what to do, and leave this function to carry it out.",
        };
    }
};

pub const Location = struct {
    file: []const u8,
    line: u32,
    column: u32,
};

pub const Step = struct {
    member: []const u8,
    site: Location,
    uses: []const u8,
};

pub const Tally = struct {
    count: usize,
    name: []const u8,
};

pub const Picture = union(enum) {
    circle: struct {
        steps: []const Step,
        rest: ?[]const u8,
    },
    spread: struct {
        owner: []const u8,
        field: []const u8,
        modules: []const Tally,
        others: []const []const u8,
    },
    lists: struct {
        shown: usize,
        hidden: usize,
        lists: []const Tally,
    },
};

pub const Diagnostic = struct {
    lint: Lint,
    key: []const u8,
    message: []const u8,
    location: ?Location,
    notes: []const []const u8,
    picture: Picture,
    /// The finding's size, for a measured lint.
    measure: ?usize = null,
};

pub fn listed(w: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
    for (names[0..@min(names.len, held_in_mind)], 0..) |name, index| {
        if (index > 0) try w.writeAll(", ");
        try w.writeAll(name);
    }
    if (names.len > held_in_mind) try w.print(", +{d} more", .{names.len - held_in_mind});
}

pub fn counted(w: *std.Io.Writer, count: usize, noun: []const u8) std.Io.Writer.Error!void {
    try w.print("{d} {s}", .{ count, noun });
    if (count != 1) try w.writeAll("s");
}

fn allocated(comptime write: anytype, args: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out.deinit();
    try @call(.auto, write, .{&out.writer} ++ args);
    return out.toOwnedSlice();
}

test "Lint names round trip and unknown names are rejected" {
    for (std.enums.values(Lint)) |lint| {
        try std.testing.expectEqual(lint, Lint.parse(lint.name()).?);
    }
    try std.testing.expectEqualStrings("field-leak", Lint.@"field-leak".name());
    try std.testing.expectEqual(@as(?Lint, null), Lint.parse("wide-directory"));
    try std.testing.expectEqual(@as(?Lint, null), Lint.parse("Tangle"));
    try std.testing.expectEqual(@as(?Lint, null), Lint.parse(""));
}

test "listed shows at most seven names then how many more" {
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i" };
    const cases = [_]struct { count: usize, want: []const u8 }{
        .{ .count = 0, .want = "" },
        .{ .count = 1, .want = "a" },
        .{ .count = 3, .want = "a, b, c" },
        .{ .count = 7, .want = "a, b, c, d, e, f, g" },
        .{ .count = 8, .want = "a, b, c, d, e, f, g, +1 more" },
        .{ .count = 9, .want = "a, b, c, d, e, f, g, +2 more" },
    };
    for (cases) |case| {
        const got = try allocated(listed, .{names[0..case.count]});
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "counted pluralizes every count but one" {
    const cases = [_]struct { count: usize, want: []const u8 }{
        .{ .count = 0, .want = "0 modules" },
        .{ .count = 1, .want = "1 module" },
        .{ .count = 2, .want = "2 modules" },
    };
    for (cases) |case| {
        const got = try allocated(counted, .{ case.count, "module" });
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "held_in_mind is seven" {
    try std.testing.expectEqual(@as(usize, 7), held_in_mind);
}
