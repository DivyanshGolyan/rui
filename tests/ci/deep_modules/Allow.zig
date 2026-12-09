const std = @import("std");
const dg = @import("Diagnostic.zig");

const Allocator = std.mem.Allocator;
const Lint = dg.Lint;
const Diagnostic = dg.Diagnostic;

pub const Entry = struct {
    lint: Lint,
    key: []const u8,
    /// The most a measured lint's finding may measure; null for other lints.
    measure: ?usize = null,
};

pub const AllowList = struct {
    entries: []const Entry,
};

pub const Parsed = union(enum) {
    entries: AllowList,
    invalid: usize,
};

pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Parsed {
    var list: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const split = std.mem.indexOfScalar(u8, line, ' ') orelse return .{ .invalid = number };
        const lint = Lint.parse(line[0..split]) orelse return .{ .invalid = number };
        const rest = std.mem.trim(u8, line[split + 1 ..], " \t");
        if (rest.len == 0) return .{ .invalid = number };
        if (!lint.measured()) {
            try list.append(a, .{ .lint = lint, .key = rest });
            continue;
        }
        const last = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse return .{ .invalid = number };
        const key = std.mem.trimEnd(u8, rest[0..last], " \t");
        const digits = rest[last + 1 ..];
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return .{ .invalid = number };
        const measure = std.fmt.parseInt(usize, digits, 10) catch return .{ .invalid = number };
        try list.append(a, .{ .lint = lint, .key = key, .measure = measure });
    }
    std.mem.sort(Entry, list.items, {}, lessThan);
    var kept: usize = 0;
    for (list.items) |entry| {
        if (kept > 0 and sameEntry(list.items[kept - 1], entry)) continue;
        list.items[kept] = entry;
        kept += 1;
    }
    return .{ .entries = .{ .entries = list.items[0..kept] } };
}

pub fn covers(entry: Entry, d: Diagnostic) bool {
    return allows(entry, d.lint, d.key);
}

pub const Verdict = struct {
    /// Findings no entry allows, including a measured finding grown past its entry.
    new: []const Diagnostic,
    stale: []const Entry,
    /// Measured entries above what their finding now measures: the allowance must come down to it.
    lower: []const Lowered,
};

pub const Lowered = struct { entry: Entry, now: usize };

pub fn judge(a: Allocator, current: []const Diagnostic, allowed: AllowList) Allocator.Error!Verdict {
    var new: std.ArrayList(Diagnostic) = .empty;
    for (current) |d| {
        if (!anyEntryAllows(allowed.entries, d)) try new.append(a, d);
    }
    var stale: std.ArrayList(Entry) = .empty;
    var lower: std.ArrayList(Lowered) = .empty;
    for (allowed.entries) |entry| {
        if (!anyDiagnosticAllowed(entry, current)) {
            try stale.append(a, entry);
            continue;
        }
        const most = entry.measure orelse continue;
        var now: usize = 0;
        for (current) |d| if (covers(entry, d)) {
            now = @max(now, d.measure orelse 0);
        };
        if (now < most) try lower.append(a, .{ .entry = entry, .now = now });
    }
    return .{
        .new = try new.toOwnedSlice(a),
        .stale = try stale.toOwnedSlice(a),
        .lower = try lower.toOwnedSlice(a),
    };
}

pub fn write(a: Allocator, current: []const Diagnostic) Allocator.Error![]const u8 {
    const entries = try a.alloc(Entry, current.len);
    for (current, entries) |d, *entry| entry.* = .{ .lint = d.lint, .key = d.key, .measure = if (d.lint.measured()) d.measure else null };
    std.mem.sort(Entry, entries, {}, lessThan);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header);
    for (entries, 0..) |entry, index| {
        if (index > 0 and sameEntry(entries[index - 1], entry)) continue;
        if (entry.measure) |measure|
            try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s} {d}\n", .{ entry.lint.name(), entry.key, measure }))
        else
            try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s}\n", .{ entry.lint.name(), entry.key }));
    }
    return out.toOwnedSlice(a);
}

const header =
    \\# Existing deep-modules diagnostics this tree allows. Regenerate with:
    \\#   zig build deep-modules -- --update-allow tests/ci/deep_modules.allow
    \\# An entry whose diagnostic is gone is stale and fails; a diagnostic not listed here fails.
    \\# A shell-decision entry ends with the decisions it allows: more fails, and fewer must be written down.
    \\# The policy ratchet tests/ci/deep_modules_allowance.py fails any growth past trusted main.
    \\
;

fn allows(entry: Entry, lint: Lint, key: []const u8) bool {
    if (entry.lint != lint) return false;
    if (std.mem.eql(u8, entry.key, key)) return true;
    if (lint != .tangle and lint != .@"module-cycle") return false;
    var members = std.mem.splitScalar(u8, key, ',');
    while (members.next()) |member| {
        if (!hasMember(entry.key, member)) return false;
    }
    return true;
}

fn hasMember(list: []const u8, member: []const u8) bool {
    var members = std.mem.splitScalar(u8, list, ',');
    while (members.next()) |other| {
        if (std.mem.eql(u8, other, member)) return true;
    }
    return false;
}

fn anyEntryAllows(entries: []const Entry, d: Diagnostic) bool {
    for (entries) |entry| {
        if (!covers(entry, d)) continue;
        const most = entry.measure orelse return true;
        if ((d.measure orelse 0) <= most) return true;
    }
    return false;
}

fn anyDiagnosticAllowed(entry: Entry, current: []const Diagnostic) bool {
    for (current) |d| {
        if (covers(entry, d)) return true;
    }
    return false;
}

fn sameEntry(a: Entry, b: Entry) bool {
    return a.lint == b.lint and std.mem.eql(u8, a.key, b.key);
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    if (a.lint != b.lint) return @backingInt(a.lint) < @backingInt(b.lint);
    return std.mem.lessThan(u8, a.key, b.key);
}

fn diag(lint: Lint, key: []const u8) Diagnostic {
    return .{
        .lint = lint,
        .key = key,
        .message = "",
        .location = null,
        .notes = &.{},
        .picture = .{ .lists = .{ .shown = 0, .hidden = 0, .lists = &.{} } },
    };
}

fn mustParse(a: Allocator, text: []const u8) !AllowList {
    return switch (try parse(a, text)) {
        .entries => |list| list,
        .invalid => error.UnexpectedInvalid,
    };
}

test "parse reads entries sorted, once each, and skips comments and blank lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try mustParse(arena.allocator(),
        \\# header
        \\
        \\tangle b,c
        \\field-leak T.x
        \\  module-cycle a,b
        \\tangle b,c
        \\
    );
    const want = [_]Entry{
        .{ .lint = .@"module-cycle", .key = "a,b" },
        .{ .lint = .tangle, .key = "b,c" },
        .{ .lint = .@"field-leak", .key = "T.x" },
    };
    try std.testing.expectEqual(want.len, list.entries.len);
    for (want, list.entries) |w, got| try std.testing.expect(sameEntry(w, got));
}

test "parse reports the 1-based line of each invalid entry" {
    const cases = [_]struct { text: []const u8, line: usize }{
        .{ .text = "tangle a,b\ntangle\n", .line = 2 },
        .{ .text = "chatty-seam a -> b\n", .line = 1 },
        .{ .text = "# c\n\nfield-leak \n", .line = 3 },
        .{ .text = "field-leak T.x\n\nwide-directory src\n", .line = 3 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        const got = try parse(arena.allocator(), case.text);
        try std.testing.expectEqual(case.line, got.invalid);
    }
}

test "covers: a circle covers its subsets, other lints need the same key" {
    const cases = [_]struct { entry: Entry, lint: Lint, key: []const u8, want: bool }{
        .{ .entry = .{ .lint = .tangle, .key = "a,b,c" }, .lint = .tangle, .key = "a,b,c", .want = true },
        .{ .entry = .{ .lint = .tangle, .key = "a,b,c" }, .lint = .tangle, .key = "a,c", .want = true },
        .{ .entry = .{ .lint = .tangle, .key = "a,b,c" }, .lint = .tangle, .key = "a,d", .want = false },
        .{ .entry = .{ .lint = .tangle, .key = "a,b" }, .lint = .tangle, .key = "a,b,c", .want = false },
        .{ .entry = .{ .lint = .tangle, .key = "a,b" }, .lint = .@"module-cycle", .key = "a,b", .want = false },
        .{ .entry = .{ .lint = .@"module-cycle", .key = "x/y,a" }, .lint = .@"module-cycle", .key = "a", .want = true },
        .{ .entry = .{ .lint = .@"field-leak", .key = "T.x" }, .lint = .@"field-leak", .key = "T.x", .want = true },
        .{ .entry = .{ .lint = .@"field-leak", .key = "T.x" }, .lint = .@"field-leak", .key = "T.xy", .want = false },
        .{ .entry = .{ .lint = .@"shallow-module", .key = "a,b" }, .lint = .@"shallow-module", .key = "a", .want = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, covers(case.entry, diag(case.lint, case.key)));
    }
}

test "judge: new and stale findings; a renamed finding is new and stale, a shrunk circle is neither" {
    const Row = struct {
        allowed: []const u8,
        current: []const Entry,
        new: usize,
        stale: usize,
    };
    const rows = [_]Row{
        .{ .allowed = "", .current = &.{.{ .lint = .tangle, .key = "a,b" }}, .new = 1, .stale = 0 },
        .{ .allowed = "tangle a,b", .current = &.{}, .new = 0, .stale = 1 },
        .{ .allowed = "tangle a,b", .current = &.{.{ .lint = .tangle, .key = "a,b" }}, .new = 0, .stale = 0 },
        .{ .allowed = "tangle a,b,c", .current = &.{.{ .lint = .tangle, .key = "a,b" }}, .new = 0, .stale = 0 },
        .{ .allowed = "tangle a,b,c", .current = &.{.{ .lint = .tangle, .key = "a,b,c,d" }}, .new = 1, .stale = 1 },
        .{ .allowed = "tangle a,b,c", .current = &.{.{ .lint = .tangle, .key = "a,b,x" }}, .new = 1, .stale = 1 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rows) |row| {
        const diagnostics = try a.alloc(Diagnostic, row.current.len);
        for (row.current, diagnostics) |entry, *d| d.* = diag(entry.lint, entry.key);
        const verdict = try judge(a, diagnostics, try mustParse(a, row.allowed));
        try std.testing.expectEqual(row.new, verdict.new.len);
        try std.testing.expectEqual(row.stale, verdict.stale.len);
    }
}

test "a shell-decision entry allows its finding up to its count, and asks to be lowered when the finding shrinks" {
    const Row = struct { allowed: []const u8, measure: usize, new: usize, lower: ?usize };
    const rows = [_]Row{
        .{ .allowed = "shell-decision a.f 20", .measure = 20, .new = 0, .lower = null },
        .{ .allowed = "shell-decision a.f 20", .measure = 21, .new = 1, .lower = null },
        .{ .allowed = "shell-decision a.f 20", .measure = 12, .new = 0, .lower = 12 },
        .{ .allowed = "shell-decision a.f  20 ", .measure = 11, .new = 0, .lower = 11 },
        .{ .allowed = "shell-decision a.g 20", .measure = 11, .new = 1, .lower = null },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rows) |row| {
        var d = diag(.@"shell-decision", "a.f");
        d.measure = row.measure;
        const verdict = try judge(a, &.{d}, try mustParse(a, row.allowed));
        try std.testing.expectEqual(row.new, verdict.new.len);
        try std.testing.expectEqual(@intFromBool(row.lower != null), verdict.lower.len);
        if (row.lower) |now| try std.testing.expectEqual(now, verdict.lower[0].now);
        try std.testing.expectEqual(@intFromBool(std.mem.indexOf(u8, row.allowed, "a.g") != null), verdict.stale.len);
    }
    for ([_][]const u8{ "shell-decision a.f\n", "shell-decision a.f x\n", "shell-decision a.f -1\n", "shell-decision 20\n", "shell-decision a.f +5\n", "shell-decision a.f 1_0\n", "shell-decision a.f \u{b2}\n", "shell-decision a.f 99999999999999999999999\n" }) |text| {
        try std.testing.expectEqual(@as(usize, 1), (try parse(a, text)).invalid);
    }
    const parsed = try mustParse(a, "field-leak T.x 3\n");
    try std.testing.expectEqualStrings("T.x 3", parsed.entries[0].key);
    try std.testing.expectEqual(null, parsed.entries[0].measure);
}

test "write then parse gives the same entries back, sorted and once each" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const current = [_]Diagnostic{
        diag(.@"field-leak", "T.x"),
        diag(.tangle, "b,c"),
        diag(.@"module-cycle", "x/y,a"),
        diag(.tangle, "b,c"),
        measured: {
            var d = diag(.@"shell-decision", "m.f");
            d.measure = 14;
            break :measured d;
        },
    };
    const text = try write(a, &current);
    const want_text = header ++
        "module-cycle x/y,a\n" ++
        "tangle b,c\n" ++
        "field-leak T.x\n" ++
        "shell-decision m.f 14\n";
    try std.testing.expectEqualStrings(want_text, text);
    const list = try mustParse(a, text);
    try std.testing.expectEqual(@as(usize, 4), list.entries.len);
    try std.testing.expectEqual(@as(?usize, 14), list.entries[3].measure);
    try std.testing.expectEqualStrings("x/y,a", list.entries[0].key);
    try std.testing.expectEqualStrings("b,c", list.entries[1].key);
    try std.testing.expectEqualStrings("T.x", list.entries[2].key);
}
