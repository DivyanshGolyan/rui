const std = @import("std");
const call_classification = @import("call_classification.zig");
const saved_label = @import("saved_label.zig");
const tool_schema = @import("tool_schema.zig");

pub const Error = error{NotObject};

const max_key = 128;
const max_held = 1024;
const bash_description = "description";

pub fn Lines(comptime Sink: type) type {
    return struct {
        const Self = @This();

        sink: Sink,
        heading: []const u8 = "",
        state: State = .start,
        escape: Escape = .none,
        hex: u5 = 0,
        unit: u16 = 0,
        high: ?u16 = null,
        depth: u32 = 0,
        raw_string: bool = false,
        raw_escape: bool = false,
        seen: bool = false,
        members: u32 = 0,
        key: [max_key]u8 = undefined,
        key_length: usize = 0,
        skip: bool = false,
        held: [max_held]u8 = undefined,
        held_length: usize = 0,
        released: bool = false,

        const State = enum { start, members, key, colon, value, held, string, raw, after, done };
        const Escape = enum { none, backslash, unicode };

        pub fn feed(self: *Self, bytes: []const u8) !void {
            for (bytes) |c| try self.step(c);
        }

        pub fn finish(self: *Self) !void {
            if (self.state != .done) return Error.NotObject;
        }

        fn step(self: *Self, c: u8) !void {
            switch (self.state) {
                .start => if (!space(c)) {
                    if (c != '{') return Error.NotObject;
                    self.state = .members;
                },
                .members => if (!space(c)) switch (c) {
                    '"' => {
                        self.key_length = 0;
                        self.state = .key;
                    },
                    '}' => self.state = if (self.seen) return Error.NotObject else .done,
                    else => return Error.NotObject,
                },
                .key => if (try self.stringByte(c)) {
                    self.state = .colon;
                },
                .colon => if (!space(c)) {
                    if (c != ':') return Error.NotObject;
                    self.seen = true;
                    self.state = .value;
                },
                .value => if (!space(c)) {
                    if (c == ',' or c == '}' or c == ']' or c == ':') return Error.NotObject;
                    const key = self.key[0..self.key_length];
                    self.skip = c == 'n' or (c == '"' and std.mem.eql(u8, key, tool_schema.description_property));
                    if (c == '"' and !self.skip and self.heading.len != 0 and std.mem.eql(u8, key, bash_description)) {
                        self.held_length = 0;
                        self.released = false;
                        self.state = .held;
                        return;
                    }
                    if (!self.skip) try self.begin();
                    if (c == '"') {
                        self.state = .string;
                    } else {
                        self.depth = 0;
                        self.state = (try self.rawByte(c)) orelse .raw;
                    }
                },
                .held => if (try self.stringByte(c)) {
                    if (!self.released and !self.skip and !self.repeatsHeading()) try self.release();
                    self.state = .after;
                },
                .string => if (try self.stringByte(c)) {
                    self.state = .after;
                },
                .raw => if (try self.rawByte(c)) |next| {
                    self.state = next;
                },
                .after => if (!space(c)) switch (c) {
                    ',' => self.state = .members,
                    '}' => self.state = .done,
                    else => return Error.NotObject,
                },
                .done => if (!space(c)) return Error.NotObject,
            }
        }

        fn rawByte(self: *Self, c: u8) !?State {
            if (self.raw_string) {
                if (self.raw_escape) {
                    self.raw_escape = false;
                } else if (c == '\\') {
                    self.raw_escape = true;
                } else if (c == '"') self.raw_string = false;
                try self.rawOut(c);
                return null;
            }
            switch (c) {
                '"' => self.raw_string = true,
                '{', '[' => self.depth += 1,
                '}', ']' => if (self.depth == 0) {
                    if (c == ']') return Error.NotObject;
                    return .done;
                } else {
                    self.depth -= 1;
                },
                ',' => if (self.depth == 0) return .members,
                else => if (self.depth == 0 and space(c)) return .after,
            }
            try self.rawOut(c);
            return null;
        }

        fn rawOut(self: *Self, c: u8) !void {
            if (!self.skip) try self.sink.feed(&.{c});
        }

        fn stringByte(self: *Self, c: u8) !bool {
            switch (self.escape) {
                .backslash => {
                    self.escape = .none;
                    const plain: ?u8 = switch (c) {
                        'n' => '\n',
                        't' => '\t',
                        '"', '\\', '/' => c,
                        'r', 'b', 'f' => null,
                        'u' => {
                            self.escape = .unicode;
                            self.hex = 0;
                            self.unit = 0;
                            return false;
                        },
                        else => return Error.NotObject,
                    };
                    try self.lone();
                    if (plain) |value| try self.out(&.{value});
                    return false;
                },
                .unicode => {
                    const digit = std.fmt.charToDigit(c, 16) catch return Error.NotObject;
                    self.unit = self.unit * 16 + digit;
                    self.hex += 1;
                    if (self.hex == 4) {
                        self.escape = .none;
                        try self.codeUnit(self.unit);
                    }
                    return false;
                },
                .none => {},
            }
            switch (c) {
                '\\' => self.escape = .backslash,
                '"' => {
                    try self.lone();
                    return true;
                },
                else => {
                    if (c < 0x20) return Error.NotObject;
                    try self.lone();
                    try self.out(&.{c});
                },
            }
            return false;
        }

        fn codeUnit(self: *Self, unit: u16) !void {
            if (self.high) |high| {
                self.high = null;
                if (unit >= 0xdc00 and unit <= 0xdfff) {
                    const combined: u21 = 0x10000 + (@as(u21, high - 0xd800) << 10) + (unit - 0xdc00);
                    return self.point(combined);
                }
                try self.point(0xfffd);
            }
            if (unit >= 0xd800 and unit <= 0xdbff) {
                self.high = unit;
                return;
            }
            try self.point(if (unit >= 0xdc00 and unit <= 0xdfff) 0xfffd else unit);
        }

        fn lone(self: *Self) !void {
            if (self.high == null) return;
            self.high = null;
            try self.point(0xfffd);
        }

        fn point(self: *Self, value: u21) !void {
            var buffer: [4]u8 = undefined;
            const length = std.unicode.utf8Encode(value, &buffer) catch return Error.NotObject;
            if (value < 0x20 and value != '\t' and value != '\n') return;
            try self.out(buffer[0..length]);
        }

        fn out(self: *Self, bytes: []const u8) !void {
            switch (self.state) {
                .key => {
                    if (bytes.len > max_key - self.key_length) return Error.NotObject;
                    @memcpy(self.key[self.key_length..][0..bytes.len], bytes);
                    self.key_length += bytes.len;
                },
                .held => {
                    if (self.skip) return;
                    if (!self.released and bytes.len > max_held - self.held_length) {
                        if (self.repeatsHeading()) {
                            self.skip = true;
                            return;
                        }
                        try self.release();
                    }
                    if (self.released) return self.sink.feed(bytes);
                    @memcpy(self.held[self.held_length..][0..bytes.len], bytes);
                    self.held_length += bytes.len;
                },
                else => if (!self.skip) try self.sink.feed(bytes),
            }
        }

        fn begin(self: *Self) !void {
            if (self.members != 0) try self.sink.feed("\n");
            self.members += 1;
            try self.sink.feed(self.key[0..self.key_length]);
            try self.sink.feed(": ");
        }

        fn release(self: *Self) !void {
            try self.begin();
            try self.sink.feed(self.held[0..self.held_length]);
            self.released = true;
        }

        fn repeatsHeading(self: *const Self) bool {
            const words = saved_label.readWords(call_classification.max_bash_description_bytes, self.held[0..self.held_length]) orelse return false;
            return std.mem.eql(u8, words.slice(), self.heading);
        }
    };
}

fn space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

const Count = struct {
    bytes: usize = 0,

    pub fn feed(self: *Count, bytes: []const u8) !void {
        self.bytes += bytes.len;
    }
};

const Collect = struct {
    buffer: [2048]u8 = undefined,
    length: usize = 0,

    pub fn feed(self: *Collect, bytes: []const u8) !void {
        @memcpy(self.buffer[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
    }
};

test "tool input shows a flat object as key: value lines, at every split, and refuses anything else" {
    const cases = [_]struct { json: []const u8, lines: ?[]const u8 }{
        .{ .json = "{\"cmd\":\"seq 1 9\"}", .lines = "cmd: seq 1 9" },
        .{ .json = " { \"path\" : \"src/a.zig\" , \"limit\" : 40 , \"all\": true } ", .lines = "path: src/a.zig\nlimit: 40\nall: true" },
        .{ .json = "{\"cmd\":\"zig build \\\\\\n  --summary all\",\"stdin\":null}", .lines = "cmd: zig build \\\n  --summary all" },
        .{ .json = "{\"stdin\":null,\"cmd\":\"ls\",\"timeout_ms\":null, \"all\":[null]}", .lines = "cmd: ls\nall: [null]" },
        .{ .json = "{\"stdin\":null}", .lines = "" },
        .{ .json = "{\"edits\":[{\"old\":\"a,}\",\"new\":\"b\"}],\"n\":-1.5e3}", .lines = "edits: [{\"old\":\"a,}\",\"new\":\"b\"}]\nn: -1.5e3" },
        .{ .json = "{\"q\":\"\\u00e9\\ud83d\\ude00 \\t\\\"x\\\"\\r\"}", .lines = "q: é😀 \t\"x\"" },
        .{ .json = "{\"lone\":\"\\ud83dz\"}", .lines = "lone: \u{fffd}z" },
        .{ .json = "{}", .lines = "" },
        .{ .json = "[1,2]", .lines = null },
        .{ .json = "\"text\"", .lines = null },
        .{ .json = "{\"a\":1", .lines = null },
        .{ .json = "{\"a\":1}x", .lines = null },
        .{ .json = "{\"a\":}", .lines = null },
        .{ .json = "{\"a\" 1}", .lines = null },
        .{ .json = "{\"a\":1,}", .lines = null },
        .{ .json = "{\"a\":\"\\q\"}", .lines = null },
    };
    for (cases) |case| for (0..case.json.len + 1) |split| {
        var out: Lines(*Collect) = .{ .sink = undefined };
        var collect: Collect = .{};
        out.sink = &collect;
        const shown: ?[]const u8 = shown: {
            out.feed(case.json[0..split]) catch break :shown null;
            out.feed(case.json[split..]) catch break :shown null;
            out.finish() catch break :shown null;
            break :shown collect.buffer[0..collect.length];
        };
        errdefer std.debug.print("json={s} split={d} shown={?s}\n", .{ case.json, split, shown });
        if (case.lines) |lines| try std.testing.expectEqualStrings(lines, shown.?) else try std.testing.expectEqual(@as(?[]const u8, null), shown);
        if (case.lines) |lines| {
            var count: Lines(*Count) = .{ .sink = undefined };
            var counted: Count = .{};
            count.sink = &counted;
            try count.feed(case.json);
            try count.finish();
            try std.testing.expectEqual(lines.len, counted.bytes);
        }
    };
}

test "tool input leaves out a call's description by its key, a Bash one only when the heading shows it" {
    const long = "List the files" ++ @as([150]u8, @splat('a'));
    const cases = [_]struct { json: []const u8, lines: ?[]const u8, heading: []const u8 = "List the files" }{
        .{ .json = "{\"cmd\":\"ls\",\"description\":\"List  the\\nfiles \"}", .lines = "cmd: ls" },
        .{ .json = "{\"rui_call_description\":\"List the files\",\"q\":\"x\"}", .lines = "q: x" },
        .{ .json = "{\"rui_call_description\":\"Anything \\\"else\\\"\",\"q\":null}", .lines = "" },
        .{ .json = "{\"description\":\"List the files\"}", .lines = "" },
        .{ .json = "{\"cmd\":\"List the files\",\"description\":\"List the files\",\"timeout_ms\":5000}", .lines = "cmd: List the files\ntimeout_ms: 5000" },
        .{ .json = "{\"cmd\":\"List the files\"}", .lines = "cmd: List the files" },
        .{ .json = "{\"description\":\"List other files\"}", .lines = "description: List other files" },
        .{ .json = "{\"description\":\"" ++ long ++ "\",\"cmd\":\"ls\"}", .lines = "cmd: ls", .heading = long[0..100] },
        .{ .json = "{\"description\":\"" ++ @as([1500]u8, @splat('b')) ++ "\",\"cmd\":\"ls\"}", .lines = "cmd: ls", .heading = &@as([100]u8, @splat('b')) },
        .{ .json = "{\"description\":\"" ++ @as([1500]u8, @splat('b')) ++ "\"}", .lines = "description: " ++ @as([1500]u8, @splat('b')) },
        .{ .json = "{\"cmd\":\"ls\",\"note\":\"" ++ @as([1500]u8, @splat('a')) ++ "\"}", .lines = "cmd: ls\nnote: " ++ @as([1500]u8, @splat('a')) },
    };
    for (cases) |case| for (0..case.json.len + 1) |split| {
        var collect: Collect = .{};
        var out: Lines(*Collect) = .{ .sink = &collect, .heading = case.heading };
        const shown: ?[]const u8 = shown: {
            out.feed(case.json[0..split]) catch break :shown null;
            out.feed(case.json[split..]) catch break :shown null;
            out.finish() catch break :shown null;
            break :shown collect.buffer[0..collect.length];
        };
        errdefer std.debug.print("json={s} split={d} shown={?s}\n", .{ case.json, split, shown });
        if (case.lines) |lines| try std.testing.expectEqualStrings(lines, shown.?) else try std.testing.expectEqual(@as(?[]const u8, null), shown);
    };
}
