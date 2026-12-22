const std = @import("std");

const EventStream = @This();

const bom = "\xef\xbb\xbf";

pub const Error = error{
    EventTooLarge,
};

const Line = enum {
    line_start,
    name,
    value_start,
    value,
    skip,
};

const State = union(enum) {
    bom: u2,
    line: Line,
};

state: State = .{ .bom = 0 },
name: [5]u8 = undefined,
name_len: u8 = 0,
data_field: bool = false,
after_cr: bool = false,
has_data: bool = false,

pub const Step = struct {
    used: usize,
    dispatched: bool,
};

const Move = struct {
    line: Line,
    dispatched: bool = false,
};

pub fn nextMessage(self: *EventStream, rest: *[]const u8, data: *std.Io.Writer) Error!bool {
    while (rest.*.len != 0) {
        const step = try self.next(rest.*, data);
        rest.* = rest.*[step.used..];
        if (step.dispatched and data.end != 0) return true;
    }
    return false;
}

pub fn next(self: *EventStream, input: []const u8, data: *std.Io.Writer) Error!Step {
    var at: usize = 0;
    while (at < input.len) {
        const byte = input[at];
        at += 1;
        const move: Move = switch (self.state) {
            .bom => |read| if (byte == bom[read]) {
                self.state = if (read + 1 == bom.len) .{ .line = .line_start } else .{ .bom = read + 1 };
                continue;
            } else try self.afterBom(read, byte, data),
            .line => |line| try self.transition(line, byte, data),
        };
        self.state = .{ .line = move.line };
        if (move.dispatched) return .{ .used = at, .dispatched = true };
    }
    return .{ .used = at, .dispatched = false };
}

fn transition(self: *EventStream, line: Line, byte: u8, data: *std.Io.Writer) Error!Move {
    if (self.after_cr) {
        self.after_cr = false;
        if (byte == '\n') return .{ .line = line };
    }
    if (byte == '\r' or byte == '\n') {
        self.after_cr = byte == '\r';
        return self.endLine(line, data);
    }
    switch (line) {
        .line_start => switch (byte) {
            ':' => return .{ .line = .skip },
            else => {
                self.name_len = 0;
                self.addName(byte);
                return .{ .line = .name };
            },
        },
        .name => {
            if (byte != ':') {
                self.addName(byte);
                return .{ .line = .name };
            }
            return .{ .line = try self.startValue(data) };
        },
        .value_start => {
            if (byte != ' ') try self.addValue(data, byte);
            return .{ .line = .value };
        },
        .value => {
            try self.addValue(data, byte);
            return .{ .line = .value };
        },
        .skip => return .{ .line = .skip },
    }
}

fn afterBom(self: *EventStream, read: u2, byte: u8, data: *std.Io.Writer) Error!Move {
    self.name_len = 0;
    for (bom[0..read]) |mark| self.addName(mark);
    return self.transition(if (read == 0) .line_start else .name, byte, data);
}

fn addName(self: *EventStream, byte: u8) void {
    if (self.name_len < self.name.len) self.name[self.name_len] = byte;
    self.name_len +|= 1;
}

fn isData(self: *const EventStream) bool {
    return self.name_len == 4 and std.mem.eql(u8, self.name[0..4], "data");
}

fn startValue(self: *EventStream, data: *std.Io.Writer) Error!Line {
    self.data_field = self.isData();
    if (!self.data_field) return .skip;
    if (self.has_data) data.writeByte('\n') catch return error.EventTooLarge;
    self.has_data = true;
    return .value_start;
}

fn addValue(self: *EventStream, data: *std.Io.Writer, byte: u8) Error!void {
    if (!self.data_field) return;
    data.writeByte(byte) catch return error.EventTooLarge;
}

fn endLine(self: *EventStream, line: Line, data: *std.Io.Writer) Error!Move {
    switch (line) {
        .line_start => {
            if (!self.has_data) return .{ .line = .line_start };
            self.has_data = false;
            return .{ .line = .line_start, .dispatched = true };
        },
        .name => _ = try self.startValue(data),
        .value_start, .value, .skip => {},
    }
    self.data_field = false;
    return .{ .line = .line_start };
}

fn collect(body: []const u8, split: usize, out: *std.Io.Writer) !void {
    var stream: EventStream = .{};
    var data_buffer: [64]u8 = undefined;
    var data: std.Io.Writer = .fixed(&data_buffer);
    for ([_][]const u8{ body[0..split], body[split..] }) |read| {
        var rest = read;
        while (try stream.nextMessage(&rest, &data)) {
            try out.print("{s}|", .{data.buffered()});
            data = .fixed(&data_buffer);
        }
    }
}

fn expectEvents(body: []const u8, expected: []const u8) !void {
    for (0..body.len + 1) |split| {
        var buffer: [256]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try collect(body, split, &out);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}

test "events are dispatched by blank lines, data lines joined by LF" {
    try expectEvents("data: {\"a\":1}\n\n", "{\"a\":1}|");
    try expectEvents("event: message\r\nid: 7\r\ndata: one\r\ndata:two\r\n\r\ndata: three\n\n", "one\ntwo|three|");
    try expectEvents("data:  two spaces\r\r", " two spaces|");
    try expectEvents("\xef\xbb\xbfdata: bom\n\n", "bom|");
}

test "comments, unknown fields and empty events carry nothing" {
    try expectEvents(": keep-alive\n\n:\r\n\r\nretry: 10\n\nfoo: data: no\n\ndata: yes\n\n", "yes|");
    try expectEvents("datum: x\ndata2: y\ndata: z\n\n", "z|");
    try expectEvents("\xefdata: x\n\ndata: y\n\n", "y|");
    try expectEvents("\xef\xbbdata: x\n\n\xef\xbb\xbfdata: y\n\n", "");
    try expectEvents("\xef\xbb\n\ndata: z\n\n", "z|");
}

test "MCP SSE messages skip only zero-byte payloads across every read split" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "data\n\n", "" },
        .{ "id: 42\r\ndata: \r\n\r\ndata: {}\r\n\r\n", "{}|" },
        .{ "data: a\n\ndata:\n\ndata\n\ndata: b\n\n", "a|b|" },
        .{ "data:  \n\n", " |" },
        .{ "data:\ndata:\n\n", "\n|" },
        .{ "data\ndata: x\ndata:\n\n", "\nx\n|" },
    };
    for (cases) |case| try expectEvents(case[0], case[1]);
}

test "an event the body ends inside is dropped" {
    try expectEvents("data: whole\n\ndata: cut", "whole|");
    try expectEvents("data: cut\n", "");
}

test "an event larger than the writer is refused" {
    var stream: EventStream = .{};
    var buffer: [4]u8 = undefined;
    var data: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.EventTooLarge, stream.next("data: 12345\n\n", &data));
    stream = .{};
    data = .fixed(&buffer);
    try std.testing.expectError(error.EventTooLarge, stream.next("data: 1234\ndata\n\n", &data));
}

const Event = enum { colon, letter, space, line_end };

fn eventByte(event: Event) u8 {
    return switch (event) {
        .colon => ':',
        .letter => 'a',
        .space => ' ',
        .line_end => '\n',
    };
}

const Row = struct {
    prefix: []const u8,
    event: Event,
    dispatched: bool,
    data: []const u8,
};

const rows = [_]Row{
    .{ .prefix = "", .event = .colon, .dispatched = false, .data = "" },
    .{ .prefix = "", .event = .letter, .dispatched = false, .data = "" },
    .{ .prefix = "", .event = .space, .dispatched = false, .data = "" },
    .{ .prefix = "", .event = .line_end, .dispatched = false, .data = "" },
    .{ .prefix = "data", .event = .colon, .dispatched = false, .data = "" },
    .{ .prefix = "data", .event = .letter, .dispatched = false, .data = "" },
    .{ .prefix = "data", .event = .space, .dispatched = false, .data = "" },
    .{ .prefix = "data", .event = .line_end, .dispatched = false, .data = "" },
    .{ .prefix = "dat", .event = .colon, .dispatched = false, .data = "" },
    .{ .prefix = "dat", .event = .letter, .dispatched = false, .data = "" },
    .{ .prefix = "dat", .event = .space, .dispatched = false, .data = "" },
    .{ .prefix = "dat", .event = .line_end, .dispatched = false, .data = "" },
    .{ .prefix = "data:", .event = .colon, .dispatched = false, .data = ":" },
    .{ .prefix = "data:", .event = .letter, .dispatched = false, .data = "a" },
    .{ .prefix = "data:", .event = .space, .dispatched = false, .data = "" },
    .{ .prefix = "data:", .event = .line_end, .dispatched = false, .data = "" },
    .{ .prefix = "data:v", .event = .colon, .dispatched = false, .data = "v:" },
    .{ .prefix = "data:v", .event = .letter, .dispatched = false, .data = "va" },
    .{ .prefix = "data:v", .event = .space, .dispatched = false, .data = "v " },
    .{ .prefix = "data:v", .event = .line_end, .dispatched = false, .data = "v" },
    .{ .prefix = "data\n", .event = .line_end, .dispatched = true, .data = "" },
    .{ .prefix = "data:v\n", .event = .line_end, .dispatched = true, .data = "v" },
    .{ .prefix = ":", .event = .colon, .dispatched = false, .data = "" },
    .{ .prefix = ":", .event = .letter, .dispatched = false, .data = "" },
    .{ .prefix = ":", .event = .space, .dispatched = false, .data = "" },
    .{ .prefix = ":", .event = .line_end, .dispatched = false, .data = "" },
};

test "EXR-117 transition rows: each prefix then byte dispatches and writes what its row says" {
    for (rows) |row| {
        var buffer: [16]u8 = undefined;
        var data: std.Io.Writer = .fixed(&buffer);
        var stream: EventStream = .{};
        const prefix = try stream.next(row.prefix, &data);
        try std.testing.expectEqual(row.prefix.len, prefix.used);
        try std.testing.expect(!prefix.dispatched);

        var byte = [_]u8{eventByte(row.event)};
        const step = try stream.next(&byte, &data);
        try std.testing.expectEqual(@as(usize, 1), step.used);
        try std.testing.expectEqual(row.dispatched, step.dispatched);
        try std.testing.expectEqualStrings(row.data, data.buffered());
    }
}

test "EXR-117 coverage: every event byte class has a row" {
    for (std.meta.tags(Event)) |event| {
        var covered = false;
        for (rows) |row| covered = covered or row.event == event;
        try std.testing.expect(covered);
    }
}

test "EXR-117 a byte order mark broken partway is an ordinary name, and its breaking byte is read as one" {
    try expectEvents("\xef\n\ndata: z\n\n", "z|");
    try expectEvents("\xef\xbb:data: x\n\ndata: y\n\n", "y|");
    try expectEvents("\xef\xbb\xbf\xefdata: x\n\ndata: y\n\n", "y|");
    try expectEvents("\xefdata: x\n\ndata: y\n\n", "y|");
    try expectEvents("\xef\xbb\xbfdata: bom\n\n", "bom|");
}
