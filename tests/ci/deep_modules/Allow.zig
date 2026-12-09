const std = @import("std");
const dg = @import("Diagnostic.zig");

const Allocator = std.mem.Allocator;
const Lint = dg.Lint;
const Diagnostic = dg.Diagnostic;

pub const Entry = struct {
    lint: Lint,
    key: []const u8,
    measure: ?usize = null,
    reason: ?[]const u8 = null,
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
        const entry = entryOf(lint, rest) orelse return .{ .invalid = number };
        for (list.items) |other| if (sameEntry(other, entry)) return .{ .invalid = number };
        try list.append(a, entry);
    }
    std.mem.sort(Entry, list.items, {}, lessThan);
    return .{ .entries = .{ .entries = list.items } };
}

fn entryOf(lint: Lint, rest: []const u8) ?Entry {
    if (lint == .@"shell-root") return root(rest);
    if (!lint.measured()) return .{ .lint = lint, .key = rest };
    const last = std.mem.lastIndexOfScalar(u8, rest, ' ') orelse return null;
    const key = std.mem.trimEnd(u8, rest[0..last], " \t");
    const measure = count(rest[last + 1 ..]) orelse return null;
    return .{ .lint = lint, .key = key, .measure = measure };
}

fn root(rest: []const u8) ?Entry {
    var words = std.mem.tokenizeAny(u8, rest, " \t");
    const key = words.next() orelse return null;
    const measure = count(words.next() orelse return null) orelse return null;
    const reason = std.mem.trim(u8, words.rest(), " \t");
    if (reason.len == 0) return null;
    return .{ .lint = .@"shell-root", .key = key, .measure = measure, .reason = reason };
}

fn count(digits: []const u8) ?usize {
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(usize, digits, 10) catch null;
}

pub fn covers(entry: Entry, d: Diagnostic) bool {
    return allows(entry, d.lint, d.key);
}

pub fn rootOf(entries: []const Entry, d: Diagnostic) ?Entry {
    for (entries) |entry| {
        if (entry.lint == .@"shell-root" and covers(entry, d)) return entry;
    }
    return null;
}

pub const Verdict = struct {
    new: []const Diagnostic,
    stale: []const Entry,
    lower: []const Lowered,
};

pub const Lowered = struct { entry: Entry, now: usize };

pub fn judge(a: Allocator, current: []const Diagnostic, allowed: AllowList) Allocator.Error!Verdict {
    var new: std.ArrayList(Diagnostic) = .empty;
    for (current) |d| {
        if (anyEntryAllows(allowed.entries, d)) continue;
        const listed = rootOf(allowed.entries, d) orelse {
            try new.append(a, d);
            continue;
        };
        try new.append(a, try exceeded(a, d, listed));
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

fn exceeded(a: Allocator, d: Diagnostic, listed: Entry) Allocator.Error!Diagnostic {
    const note = try std.fmt.allocPrint(a, "`{s}` is a listed composition root ({s}); its count only falls ({d} allowed, {d} now); put the new decision in a core", .{ d.key, listed.reason.?, listed.measure.?, d.measure orelse 0 });
    var shown = d;
    shown.notes = try std.mem.concat(a, []const u8, &.{ d.notes, &.{note} });
    return shown;
}

pub fn write(a: Allocator, current: []const Diagnostic, previous: AllowList) Allocator.Error![]const u8 {
    const entries = try a.alloc(Entry, current.len);
    for (current, entries) |d, *entry| entry.* = carried(d, previous);
    std.mem.sort(Entry, entries, {}, lessThan);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header);
    for (entries, 0..) |entry, index| {
        if (index > 0 and sameEntry(entries[index - 1], entry)) continue;
        if (entry.reason) |reason|
            try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s} {d} {s}\n", .{ entry.lint.name(), entry.key, entry.measure.?, reason }))
        else if (entry.measure) |measure|
            try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s} {d}\n", .{ entry.lint.name(), entry.key, measure }))
        else
            try out.appendSlice(a, try std.fmt.allocPrint(a, "{s} {s}\n", .{ entry.lint.name(), entry.key }));
    }
    return out.toOwnedSlice(a);
}

fn carried(d: Diagnostic, previous: AllowList) Entry {
    const measure = if (d.lint.measured()) d.measure else null;
    const listed = rootOf(previous.entries, d) orelse return .{ .lint = d.lint, .key = d.key, .measure = measure };
    return .{ .lint = .@"shell-root", .key = d.key, .measure = measure, .reason = listed.reason };
}

const header =
    \\# Existing deep-modules diagnostics this tree allows. Regenerate with:
    \\#   zig build deep-modules -- --update-allow tests/ci/deep_modules.allow
    \\# An entry whose diagnostic is gone is stale and fails; a diagnostic not listed here fails.
    \\# A shell-decision entry ends with the decisions it allows: more fails, and fewer must be written down.
    \\# A shell-root entry is a composition root accepted for good: its count works the same, then comes the reason.
    \\# Regenerating keeps each root's reason; only a hand edit the owner approved turns a shell-decision into a root.
    \\# The policy ratchet tests/ci/deep_modules_allowance.py fails any growth past trusted main.
    \\
;

fn allows(entry: Entry, lint: Lint, key: []const u8) bool {
    if (finding(entry.lint) != lint) return false;
    if (std.mem.eql(u8, entry.key, key)) return true;
    if (lint != .tangle and lint != .@"module-cycle") return false;
    var members = std.mem.splitScalar(u8, key, ',');
    while (members.next()) |member| {
        if (!hasMember(entry.key, member)) return false;
    }
    return true;
}

fn finding(kind: Lint) Lint {
    return if (kind == .@"shell-root") .@"shell-decision" else kind;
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
    return finding(a.lint) == finding(b.lint) and std.mem.eql(u8, a.key, b.key);
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    if (finding(a.lint) != finding(b.lint)) return @backingInt(finding(a.lint)) < @backingInt(finding(b.lint));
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

test "parse reads entries sorted and skips comments and blank lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try mustParse(arena.allocator(),
        \\# header
        \\
        \\tangle b,c
        \\field-leak T.x
        \\  module-cycle a,b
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
    const text = try write(a, &current, .{ .entries = &.{} });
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

test "a shell-root entry reads a key, a count and a reason, and refuses a line missing any" {
    const Row = struct { text: []const u8, key: []const u8, measure: usize, reason: []const u8 };
    const accepted = [_]Row{
        .{ .text = "shell-root a.f 20 why", .key = "a.f", .measure = 20, .reason = "why" },
        .{ .text = "shell-root a.f  20  wires the host; rules live in b ", .key = "a.f", .measure = 20, .reason = "wires the host; rules live in b" },
        .{ .text = "shell-root a.f 0 why 7", .key = "a.f", .measure = 0, .reason = "why 7" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (accepted) |row| {
        const got = (try mustParse(a, row.text)).entries[0];
        try std.testing.expectEqual(Lint.@"shell-root", got.lint);
        try std.testing.expectEqualStrings(row.key, got.key);
        try std.testing.expectEqual(@as(?usize, row.measure), got.measure);
        try std.testing.expectEqualStrings(row.reason, got.reason.?);
    }
    const refused = [_][]const u8{
        "shell-root a.f 20\n",
        "shell-root a.f 20 \t\n",
        "shell-root a.f\n",
        "shell-root a.f why\n",
        "shell-root a.f x why\n",
        "shell-root a.f -1 why\n",
        "shell-root a.f +5 why\n",
        "shell-root a.f 1_0 why\n",
        "shell-root a.f \u{b2} why\n",
        "shell-root a.f 99999999999999999999999 why\n",
        "shell-root 20 why\n",
    };
    for (refused) |text| try std.testing.expectEqual(@as(usize, 1), (try parse(a, text)).invalid);
}

test "a shell-root entry allows its shell-decision finding up to its count, asks to be lowered, and names its reason when exceeded" {
    const Row = struct { allowed: []const u8, lint: Lint = .@"shell-decision", measure: usize, new: usize, lower: ?usize, stale: usize = 0 };
    const rows = [_]Row{
        .{ .allowed = "shell-root a.f 20 wires it", .measure = 20, .new = 0, .lower = null },
        .{ .allowed = "shell-root a.f 20 wires it", .measure = 21, .new = 1, .lower = null },
        .{ .allowed = "shell-root a.f 20 wires it", .measure = 12, .new = 0, .lower = 12 },
        .{ .allowed = "shell-root a.g 20 wires it", .measure = 11, .new = 1, .lower = null, .stale = 1 },
        .{ .allowed = "shell-root a.f 20 wires it", .lint = .@"field-leak", .measure = 0, .new = 1, .lower = null, .stale = 1 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rows) |row| {
        var d = diag(row.lint, "a.f");
        d.measure = row.measure;
        const verdict = try judge(a, &.{d}, try mustParse(a, row.allowed));
        try std.testing.expectEqual(row.new, verdict.new.len);
        try std.testing.expectEqual(row.stale, verdict.stale.len);
        try std.testing.expectEqual(@intFromBool(row.lower != null), verdict.lower.len);
        if (row.lower) |now| try std.testing.expectEqual(now, verdict.lower[0].now);
    }
    var d = diag(.@"shell-decision", "a.f");
    d.measure = 21;
    d.notes = &.{"first"};
    const verdict = try judge(a, &.{d}, try mustParse(a, "shell-root a.f 20 wires the host"));
    const want = [_][]const u8{ "first", "`a.f` is a listed composition root (wires the host); its count only falls (20 allowed, 21 now); put the new decision in a core" };
    try std.testing.expectEqual(want.len, verdict.new[0].notes.len);
    for (want, verdict.new[0].notes) |w, got| try std.testing.expectEqualStrings(w, got);
    const debt = try judge(a, &.{d}, try mustParse(a, "shell-decision a.f 20"));
    try std.testing.expectEqual(@as(usize, 1), debt.new[0].notes.len);
}

test "write carries each root's reason by key, lowers its count, and never makes a root of a shell-decision" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const previous = try mustParse(a,
        \\shell-root m.f 20 wires the host
        \\shell-root gone.f 30 was a root
        \\shell-decision m.g 15
        \\
    );
    var current: [3]Diagnostic = undefined;
    for (&current, [_][]const u8{ "m.f", "m.g", "m.h" }, [_]usize{ 14, 15, 12 }) |*d, key, measure| {
        d.* = diag(.@"shell-decision", key);
        d.measure = measure;
    }
    const text = try write(a, &current, previous);
    const want_text = header ++
        "shell-root m.f 14 wires the host\n" ++
        "shell-decision m.g 15\n" ++
        "shell-decision m.h 12\n";
    try std.testing.expectEqualStrings(want_text, text);
    const list = try mustParse(a, text);
    try std.testing.expectEqualStrings("wires the host", list.entries[0].reason.?);
    try std.testing.expectEqualStrings(want_text, try write(a, &current, list));
}

test "parse refuses a second entry for the same finding, whatever its kind or count" {
    const Row = struct { text: []const u8, line: usize };
    const rows = [_]Row{
        .{ .text = "shell-root a.f 70 wires\nshell-decision a.f 90\n", .line = 2 },
        .{ .text = "shell-decision a.f 90\nshell-root a.f 70 wires\n", .line = 2 },
        .{ .text = "shell-decision a.f 70\n# c\nshell-decision a.f 90\n", .line = 3 },
        .{ .text = "shell-decision a.f 70\nshell-decision a.f 70\n", .line = 2 },
        .{ .text = "shell-root a.f 70 wires\nshell-root a.f 60 starts\n", .line = 2 },
        .{ .text = "tangle b,c\nfield-leak T.x\ntangle b,c\n", .line = 3 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rows) |row| try std.testing.expectEqual(row.line, (try parse(a, row.text)).invalid);
    const kept = try mustParse(a, "shell-root a.f 70 wires\nshell-decision a.g 90\nfield-leak a.f\n");
    try std.testing.expectEqual(@as(usize, 3), kept.entries.len);
}
