//! A Bash result as people read it: what the command printed, without the report around it. The stored result starts
//! with a status line (`Bash succeeded. Exit code: 0.`) and any notes, then labels each stream (`stdout:`, `stderr:`).
//! A plain success's status line goes; any other status and its notes move to the end; the first stream's label goes,
//! and `stderr:` stays only where it follows stdout. Text whose first line is not a Bash status line (`Bash <code>.
//! Exit code: N.`, `Signal: N.` or `Unknown process status: N.`) passes as it is.
const std = @import("std");

const success = "Bash succeeded. Exit code: 0.";
const stdout_label = "stdout:";
const stderr_label = "stderr:";
/// Longer report lines are not Bash's own: the text shows as stored.
const max_report = 2048;

/// Streams the shown text into `Sink` (anything with `feed([]const u8)`), a piece at a time.
pub fn Lines(comptime Sink: type) type {
    return struct {
        const Self = @This();

        sink: Sink,
        part: Part = .report,
        /// The report line being read, or the start of a stream line that may be a label.
        line: [max_report]u8 = undefined,
        line_length: usize = 0,
        /// The status and notes, written after the streams.
        report: [max_report]u8 = undefined,
        report_length: usize = 0,
        /// The last byte written, so the status starts on a line of its own.
        last: ?u8 = null,
        /// The status line is still being read: it decides whether this is a Bash result.
        first: bool = true,
        stdout: bool = false,

        const Part = enum {
            /// The status line and notes, before any stream.
            report,
            /// A stream line that might still be a label.
            label,
            /// The rest of a stream line.
            text,
            /// Not a Bash result: everything passes.
            plain,
        };

        pub fn feed(self: *Self, bytes: []const u8) !void {
            for (bytes) |c| self.part = try self.step(c);
        }

        /// Ends the text: the last line, then the status and notes where they were kept.
        pub fn finish(self: *Self) !void {
            switch (self.part) {
                .report => try self.reportLine(),
                .label => try self.flushLabel(),
                .text, .plain => {},
            }
            if (self.report_length == 0) return;
            if (self.last != null and self.last != '\n') try self.sink.feed("\n");
            try self.sink.feed(self.report[0..self.report_length]);
        }

        fn step(self: *Self, c: u8) !Part {
            switch (self.part) {
                .plain => {
                    try self.sink.feed(&.{c});
                    return .plain;
                },
                .text => {
                    try self.out(&.{c});
                    return if (c == '\n') .label else .text;
                },
                .report => {
                    if (c != '\n') {
                        if (self.line_length == max_report) return self.giveUp(c);
                        self.line[self.line_length] = c;
                        self.line_length += 1;
                        if (self.first and self.line_length <= "Bash ".len and !std.mem.startsWith(u8, "Bash ", self.line[0..self.line_length])) return self.giveUp(null);
                        return .report;
                    }
                    const line = self.line[0..self.line_length];
                    if (self.first and !status(line)) return self.giveUp('\n');
                    self.first = false;
                    // A stream's label ends the report.
                    const label = std.mem.eql(u8, line, stdout_label) or std.mem.eql(u8, line, stderr_label);
                    if (!label and !try self.keep(line)) return self.giveUp('\n');
                    self.stdout = std.mem.eql(u8, line, stdout_label);
                    self.line_length = 0;
                    return if (label) .label else .report;
                },
                .label => {
                    if (c != '\n') {
                        self.line[self.line_length] = c;
                        self.line_length += 1;
                        if (self.line_length <= stderr_label.len and std.mem.startsWith(u8, stderr_label, self.line[0..self.line_length])) return .label;
                        try self.flushLabel();
                        return .text;
                    }
                    // A `stderr:` after stdout starts its stream; its label stays to say which is which.
                    try self.flushLabel();
                    try self.out("\n");
                    return .label;
                },
            }
        }

        /// Keeps a report line for the end; a plain success's status line goes. False when it does not fit.
        fn keep(self: *Self, line: []const u8) !bool {
            if (self.report_length == 0 and std.mem.eql(u8, line, success)) return true;
            const gap: usize = @intFromBool(self.report_length != 0);
            if (gap + line.len > max_report - self.report_length) return false;
            if (gap != 0) self.report[self.report_length] = '\n';
            @memcpy(self.report[self.report_length + gap ..][0..line.len], line);
            self.report_length += gap + line.len;
            return true;
        }

        fn reportLine(self: *Self) !void {
            const line = self.line[0..self.line_length];
            if (self.first and !status(line)) {
                _ = try self.giveUp(null);
                return;
            }
            self.line_length = 0;
            if (line.len != 0 and !try self.keep(line)) try self.out(line);
        }

        fn flushLabel(self: *Self) !void {
            const held = self.line[0..self.line_length];
            self.line_length = 0;
            if (held.len != 0) try self.out(held);
        }

        /// Not a Bash result after all: what was held goes out as stored, and so does the rest.
        fn giveUp(self: *Self, next: ?u8) !Part {
            if (self.report_length != 0) {
                try self.sink.feed(self.report[0..self.report_length]);
                try self.sink.feed("\n");
                self.report_length = 0;
            }
            try self.sink.feed(self.line[0..self.line_length]);
            self.line_length = 0;
            if (next) |c| try self.sink.feed(&.{c});
            return .plain;
        }

        fn out(self: *Self, bytes: []const u8) !void {
            if (bytes.len == 0) return;
            try self.sink.feed(bytes);
            self.last = bytes[bytes.len - 1];
        }
    };
}

/// Whether `line` is the status line Bash writes first: `Bash <code>. ` and how the process ended.
fn status(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "Bash ")) return false;
    var rest = line["Bash ".len..];
    const code = std.mem.indexOf(u8, rest, ". ") orelse return false;
    if (code == 0) return false;
    for (rest[0..code]) |c| if (!std.ascii.isLower(c) and c != '_') return false;
    rest = rest[code + ". ".len ..];
    const ends = [_][]const u8{ "Exit code: ", "Signal: ", "Unknown process status: " };
    const end = for (ends) |end| {
        if (std.mem.startsWith(u8, rest, end)) break end;
    } else return false;
    rest = rest[end.len..];
    if (rest.len != 0 and rest[0] == '-') rest = rest[1..];
    if (rest.len < 2 or rest[rest.len - 1] != '.') return false;
    for (rest[0 .. rest.len - 1]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

const Collect = struct {
    buffer: [512]u8 = undefined,
    length: usize = 0,

    pub fn feed(self: *Collect, bytes: []const u8) !void {
        @memcpy(self.buffer[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
    }
};

test "a Bash result shows what the command printed, its status at the end unless it plainly succeeded, at every split" {
    const cases = [_]struct { stored: []const u8, shown: []const u8 }{
        .{ .stored = "Bash succeeded. Exit code: 0.\n", .shown = "" },
        .{ .stored = "Bash succeeded. Exit code: 0.\nstdout:\nout", .shown = "out" },
        .{ .stored = "Bash succeeded. Exit code: 0.\nstdout:\na\nb\n", .shown = "a\nb\n" },
        .{ .stored = "Bash failed. Exit code: 3.\nstderr:\nerr", .shown = "err\nBash failed. Exit code: 3." },
        .{ .stored = "Bash succeeded. Exit code: 0.\nstdout:\no\nstderr:\ne", .shown = "o\nstderr:\ne" },
        .{ .stored = "Bash succeeded. Exit code: 0.\nstdout:\nz\n[2 bytes left out]\ny\nFull output was not retained.\n", .shown = "z\n[2 bytes left out]\ny\nFull output was not retained.\n" },
        .{ .stored = "Bash timed_out. Signal: 9.\nExecution timed out after a 10 ms total budget.\nstdout:\npartial", .shown = "partial\nBash timed_out. Signal: 9.\nExecution timed out after a 10 ms total budget." },
        .{ .stored = "Bash succeeded. Exit code: 0.\nCapture may be incomplete.\n", .shown = "Capture may be incomplete." },
        .{ .stored = "Bash succeeded. Exit code: 0.\nstdout:\nstdout:\nstde\nstderr:x\n", .shown = "stdout:\nstde\nstderr:x\n" },
        .{ .stored = "Bash failed. Exit code: 1.\nstderr:\nstderr:\n", .shown = "stderr:\nBash failed. Exit code: 1." },
        .{ .stored = "README.md\nsrc\n", .shown = "README.md\nsrc\n" },
        .{ .stored = "Bas", .shown = "Bas" },
        .{ .stored = "Bash says hi\nno labels", .shown = "Bash says hi\nno labels" },
        .{ .stored = "Ba\nsh", .shown = "Ba\nsh" },
        .{ .stored = "Bash succeeded. Exit code: 0.", .shown = "" },
        .{ .stored = "Bash succeeded. Exit code: 0", .shown = "Bash succeeded. Exit code: 0" },
        .{ .stored = "Bash result quoted. See below.\nstdout:\nx", .shown = "Bash result quoted. See below.\nstdout:\nx" },
        .{ .stored = "Bash Failed. Exit code: 1.\nstdout:\nx", .shown = "Bash Failed. Exit code: 1.\nstdout:\nx" },
        .{ .stored = "Bash failed. Exit code: x.\nstderr:\ne", .shown = "Bash failed. Exit code: x.\nstderr:\ne" },
        .{ .stored = "Bash failed. Unknown process status: -2.\nstderr:\ne", .shown = "e\nBash failed. Unknown process status: -2." },
    };
    for (cases) |case| for (0..case.stored.len + 1) |split| {
        var collect: Collect = .{};
        var lines: Lines(*Collect) = .{ .sink = &collect };
        try lines.feed(case.stored[0..split]);
        try lines.feed(case.stored[split..]);
        try lines.finish();
        errdefer std.debug.print("stored={s} split={d} shown={s}\n", .{ case.stored, split, collect.buffer[0..collect.length] });
        try std.testing.expectEqualStrings(case.shown, collect.buffer[0..collect.length]);
    };
}
