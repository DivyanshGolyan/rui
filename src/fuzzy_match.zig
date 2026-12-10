const std = @import("std");

pub const max_candidate_bytes = 256;
pub const max_word_bytes = 64;

pub const Marked = std.bit_set.StaticBitSet(max_candidate_bytes);

pub const Hit = struct {
    score: i32,
    marked: Marked,

    pub fn spans(self: *const Hit) Spans {
        return .{ .marked = &self.marked };
    }
};

pub const Span = struct { start: usize, len: usize };

pub const Spans = struct {
    marked: *const Marked,
    at: usize = 0,

    pub fn next(self: *Spans) ?Span {
        while (self.at < max_candidate_bytes and !self.marked.isSet(self.at)) self.at += 1;
        if (self.at == max_candidate_bytes) return null;
        const start = self.at;
        while (self.at < max_candidate_bytes and self.marked.isSet(self.at)) self.at += 1;
        return .{ .start = start, .len = self.at - start };
    }
};

const base = 16;
const boundary_bonus = 8;
const transition_bonus = 6;
const run_bonus = 6;
const gap_open = 3;
const gap_extend = 1;
const none = std.math.minInt(i32) / 2;

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 128;
}

fn bonusAt(candidate: []const u8, at: usize) i32 {
    if (at == 0) return boundary_bonus;
    const before = candidate[at - 1];
    const here = candidate[at];
    if (!wordByte(before)) return boundary_bonus;
    if (std.ascii.isLower(before) and std.ascii.isUpper(here)) return transition_bonus;
    if (std.ascii.isDigit(before) != std.ascii.isDigit(here) and here < 128 and before < 128) return transition_bonus;
    return 0;
}

pub fn match(query: []const u8, candidate_bytes: []const u8) ?Hit {
    const candidate = candidate_bytes[0..@min(candidate_bytes.len, max_candidate_bytes)];
    var hit: Hit = .{ .score = 0, .marked = .empty };
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |raw| {
        var word: [max_word_bytes]u8 = undefined;
        var len: usize = 0;
        for (raw) |byte| if (wordByte(byte)) {
            if (len == word.len) return null;
            word[len] = std.ascii.toLower(byte);
            len += 1;
        };
        if (len == 0) return null;
        hit.score += best(word[0..len], candidate, &hit.marked) orelse return null;
    }
    return hit;
}

fn best(word: []const u8, candidate: []const u8, marked: *Marked) ?i32 {
    const n = candidate.len;
    if (word.len > n) return null;
    var rows: [2][max_candidate_bytes]i32 = undefined;
    var from: [max_word_bytes][max_candidate_bytes]u8 = undefined;
    for (word, 0..) |want, i| {
        const before = &rows[(i + 1) % 2];
        const score = &rows[i % 2];
        var gap: i32 = none;
        var gap_from: u8 = 0;
        for (0..n) |j| {
            if (i > 0 and j > 1) {
                const opened = before[j - 2] - gap_open;
                if (opened > gap - gap_extend) {
                    gap = opened;
                    gap_from = @intCast(j - 2);
                } else gap -= gap_extend;
            }
            score[j] = none;
            if (std.ascii.toLower(candidate[j]) != want) continue;
            const own = base + bonusAt(candidate, j);
            if (i == 0) {
                score[j] = own;
                from[i][j] = 0;
                continue;
            }
            if (j == 0) continue;
            const ran = if (before[j - 1] > none) before[j - 1] + run_bonus else none;
            const jumped = if (gap > none / 2 and bonusAt(candidate, j) > 0) gap else none;
            if (ran > none and ran >= jumped) {
                score[j] = own + ran;
                from[i][j] = @intCast(j - 1);
            } else if (jumped > none) {
                score[j] = own + jumped;
                from[i][j] = gap_from;
            }
        }
    }
    const last = word.len - 1;
    const final = &rows[last % 2];
    var end: usize = 0;
    var top: i32 = none;
    for (0..n) |j| if (final[j] > top) {
        top = final[j];
        end = j;
    };
    if (top <= none) return null;
    var i = last;
    var j = end;
    while (true) {
        marked.set(j);
        if (i == 0) break;
        j = from[i][j];
        i -= 1;
    }
    return top;
}

test "a query matches when each word's letters appear in order, case-blind, punctuation ignored, words in any order, and every jump lands on a word start" {
    const Case = struct { query: []const u8, candidate: []const u8, marks: ?[]const []const u8 };
    for ([_]Case{
        .{ .query = "gpt61", .candidate = "gpt-6.1-terra", .marks = &.{ "gpt", "6", "1" } },
        .{ .query = "sol 62", .candidate = "gpt-6.2-sol", .marks = &.{ "6", "2", "sol" } },
        .{ .query = "6.2 SOL", .candidate = "gpt-6.2-sol", .marks = &.{ "6", "2", "sol" } },
        .{ .query = "sol62", .candidate = "gpt-6.2-sol", .marks = null },
        .{ .query = "terra", .candidate = "gpt-6.1-terra", .marks = &.{"terra"} },
        .{ .query = "rt", .candidate = "reload-tools", .marks = &.{ "r", "t" } },
        .{ .query = "rt", .candidate = "result", .marks = null },
        .{ .query = "astra", .candidate = "auto/mistralai/mistral-medium", .marks = null },
        .{ .query = "stral", .candidate = "auto/mistralai", .marks = &.{"stral"} },
        .{ .query = "qwenmax", .candidate = "alibaba/qwen-max", .marks = &.{ "qwen", "max" } },
        .{ .query = "xyz", .candidate = "reload-tools", .marks = null },
        .{ .query = "", .candidate = "anything", .marks = &.{} },
        .{ .query = "  ", .candidate = "anything", .marks = &.{} },
        .{ .query = " -. ", .candidate = "any-thing.", .marks = null },
        .{ .query = "any -", .candidate = "any-thing", .marks = null },
        .{ .query = "aabb", .candidate = "aAAAbb", .marks = &.{"AAbb"} },
        .{ .query = "ab", .candidate = "xaXbab", .marks = &.{"ab"} },
        .{ .query = "toolsx", .candidate = "tools", .marks = null },
    }) |case| {
        const found = match(case.query, case.candidate) orelse {
            try std.testing.expect(case.marks == null);
            continue;
        };
        var spans = found.spans();
        for (case.marks.?) |want| {
            const span = spans.next() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(want, case.candidate[span.start..][0..span.len]);
        }
        try std.testing.expect(spans.next() == null);
    }
}

test "a query word matches in full up to the longest skill name, and a longer word matches nothing rather than a prefix" {
    const a65: [65]u8 = @splat('a');
    var b65 = a65;
    b65[32] = 'b';
    try std.testing.expect(match(a65[0..32], a65[0..32]) != null);
    try std.testing.expect(match(b65[0..33], a65[0..32]) == null);
    try std.testing.expect(match(b65[0..33], b65[0..33]) != null);
    try std.testing.expect(match(a65[0..64], a65[0..64]) != null);
    try std.testing.expect(match(b65[0..64], a65[0..64]) == null);
    try std.testing.expect(match(&a65, &a65) == null);
    try std.testing.expect(match("deepseekv4flash0731", "cloudflare/@cf/deepseek-ai/deepseek-v4-pro-0813") == null);
}

test "word starts and unbroken runs outscore scattered letters" {
    const Case = struct { query: []const u8, better: []const u8, worse: []const u8 };
    for ([_]Case{
        .{ .query = "sol", .better = "gpt-6.1-sol", .worse = "console" },
        .{ .query = "terra", .better = "gpt-6.1-terra", .worse = "subterranean" },
        .{ .query = "gpt61", .better = "gpt-6.1-sol", .worse = "gpt-6-v1" },
    }) |case| {
        const better = match(case.query, case.better).?;
        const worse = match(case.query, case.worse).?;
        try std.testing.expect(better.score > worse.score);
    }
}
