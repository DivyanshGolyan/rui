const std = @import("std");

const EventStream = @This();

const bom = "\xef\xbb\xbf";

pub const Error = error{
    EventTooLarge,
};

const State = enum {
    line_start,
    name,
    value_start,
    value,
    skip,
};

state: State = .line_start,
name: [5]u8 = undefined,
name_len: u8 = 0,
data_field: bool = false,
after_cr: bool = false,
has_data: bool = false,
bom_read: u2 = 0,

pub const Step = struct {
    used: usize,
    dispatched: bool,
};

/// What one byte did: the state it leaves the stream in, and whether it closed an event.
const Move = struct {
    state: State,
    dispatched: bool = false,
};

/// The only writer of `state`: each byte is one transition, and it is assigned here once.
pub fn next(self: *EventStream, input: []const u8, data: *std.Io.Writer) Error!Step {
    var at: usize = 0;
    while (at < input.len) {
        const byte = input[at];
        at += 1;
        var state = self.state;
        if (self.bom_read != 3) {
            if (byte == bom[self.bom_read]) {
                self.bom_read += 1;
                continue;
            }
            if (self.bom_read != 0) {
                state = .name;
                self.name_len = 0;
                for (bom[0..self.bom_read]) |mark| self.addName(mark);
            }
            self.bom_read = 3;
        }
        const move = try self.transition(state, byte, data);
        self.state = move.state;
        if (move.dispatched) return .{ .used = at, .dispatched = true };
    }
    return .{ .used = at, .dispatched = false };
}

/// The one decision table for a byte in each state.
fn transition(self: *EventStream, state: State, byte: u8, data: *std.Io.Writer) Error!Move {
    if (self.after_cr) {
        self.after_cr = false;
        if (byte == '\n') return .{ .state = state };
    }
    if (byte == '\r' or byte == '\n') {
        self.after_cr = byte == '\r';
        return self.endLine(state, data);
    }
    switch (state) {
        .line_start => switch (byte) {
            ':' => return .{ .state = .skip },
            else => {
                self.name_len = 0;
                self.addName(byte);
                return .{ .state = .name };
            },
        },
        .name => {
            if (byte != ':') {
                self.addName(byte);
                return .{ .state = .name };
            }
            return .{ .state = try self.startValue(data) };
        },
        .value_start => {
            if (byte != ' ') try self.addValue(data, byte);
            return .{ .state = .value };
        },
        .value => {
            try self.addValue(data, byte);
            return .{ .state = .value };
        },
        .skip => return .{ .state = .skip },
    }
}

fn addName(self: *EventStream, byte: u8) void {
    if (self.name_len < self.name.len) self.name[self.name_len] = byte;
    self.name_len +|= 1;
}

fn isData(self: *const EventStream) bool {
    return self.name_len == 4 and std.mem.eql(u8, self.name[0..4], "data");
}

/// Opens the value of a field whose name is complete; returns the state the line continues in.
fn startValue(self: *EventStream, data: *std.Io.Writer) Error!State {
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

/// A line ends the stream at line_start; a blank line at line_start closes the pending event.
fn endLine(self: *EventStream, state: State, data: *std.Io.Writer) Error!Move {
    switch (state) {
        .line_start => {
            if (!self.has_data) return .{ .state = .line_start };
            self.has_data = false;
            return .{ .state = .line_start, .dispatched = true };
        },
        // The line ends here, so the value state startValue returns is not needed.
        .name => _ = try self.startValue(data),
        .value_start, .value, .skip => {},
    }
    self.data_field = false;
    return .{ .state = .line_start };
}

fn collect(body: []const u8, split: usize, out: *std.Io.Writer) !void {
    var stream: EventStream = .{};
    var data_buffer: [64]u8 = undefined;
    var data: std.Io.Writer = .fixed(&data_buffer);
    for ([_][]const u8{ body[0..split], body[split..] }) |read| {
        var rest = read;
        while (true) {
            const step = try stream.next(rest, &data);
            rest = rest[step.used..];
            if (!step.dispatched) break;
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
    try expectEvents("data\n\n", "|");
    try expectEvents("datum: x\ndata2: y\ndata: z\n\n", "z|");
    try expectEvents("\xefdata: x\n\ndata: y\n\n", "y|");
    try expectEvents("\xef\xbbdata: x\n\n\xef\xbb\xbfdata: y\n\n", "");
    try expectEvents("\xef\xbb\n\ndata: z\n\n", "z|");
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

/// Each row feeds `prefix` (which leaves the stream in `from`), then one byte of `event`.
const Row = struct {
    from: State,
    prefix: []const u8,
    event: Event,
    state: State,
    dispatched: bool,
    /// Everything the stream has written, prefix included.
    data: []const u8,
};

const rows = [_]Row{
    .{ .from = .line_start, .prefix = "", .event = .colon, .state = .skip, .dispatched = false, .data = "" },
    .{ .from = .line_start, .prefix = "", .event = .letter, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .line_start, .prefix = "", .event = .space, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .line_start, .prefix = "", .event = .line_end, .state = .line_start, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "data", .event = .colon, .state = .value_start, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "data", .event = .letter, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "data", .event = .space, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "data", .event = .line_end, .state = .line_start, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "dat", .event = .colon, .state = .skip, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "dat", .event = .letter, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "dat", .event = .space, .state = .name, .dispatched = false, .data = "" },
    .{ .from = .name, .prefix = "dat", .event = .line_end, .state = .line_start, .dispatched = false, .data = "" },
    .{ .from = .value_start, .prefix = "data:", .event = .colon, .state = .value, .dispatched = false, .data = ":" },
    .{ .from = .value_start, .prefix = "data:", .event = .letter, .state = .value, .dispatched = false, .data = "a" },
    .{ .from = .value_start, .prefix = "data:", .event = .space, .state = .value, .dispatched = false, .data = "" },
    .{ .from = .value_start, .prefix = "data:", .event = .line_end, .state = .line_start, .dispatched = false, .data = "" },
    .{ .from = .value, .prefix = "data:v", .event = .colon, .state = .value, .dispatched = false, .data = "v:" },
    .{ .from = .value, .prefix = "data:v", .event = .letter, .state = .value, .dispatched = false, .data = "va" },
    .{ .from = .value, .prefix = "data:v", .event = .space, .state = .value, .dispatched = false, .data = "v " },
    .{ .from = .value, .prefix = "data:v", .event = .line_end, .state = .line_start, .dispatched = false, .data = "v" },
    .{ .from = .line_start, .prefix = "data:v\n", .event = .line_end, .state = .line_start, .dispatched = true, .data = "v" },
    .{ .from = .skip, .prefix = ":", .event = .colon, .state = .skip, .dispatched = false, .data = "" },
    .{ .from = .skip, .prefix = ":", .event = .letter, .state = .skip, .dispatched = false, .data = "" },
    .{ .from = .skip, .prefix = ":", .event = .space, .state = .skip, .dispatched = false, .data = "" },
    .{ .from = .skip, .prefix = ":", .event = .line_end, .state = .line_start, .dispatched = false, .data = "" },
};

test "EXR-117 transition rows: each state takes each byte to its row" {
    for (rows) |row| {
        var buffer: [16]u8 = undefined;
        var data: std.Io.Writer = .fixed(&buffer);
        var stream: EventStream = .{};
        const prefix = try stream.next(row.prefix, &data);
        try std.testing.expectEqual(row.prefix.len, prefix.used);
        try std.testing.expect(!prefix.dispatched);
        try std.testing.expectEqual(row.from, stream.state);

        var byte = [_]u8{eventByte(row.event)};
        const step = try stream.next(&byte, &data);
        try std.testing.expectEqual(@as(usize, 1), step.used);
        try std.testing.expectEqual(row.dispatched, step.dispatched);
        try std.testing.expectEqual(row.state, stream.state);
        try std.testing.expectEqualStrings(row.data, data.buffered());
    }
}

test "EXR-117 coverage: every state and event pair has a row" {
    for (std.meta.tags(State)) |from| for (std.meta.tags(Event)) |event| {
        var covered = false;
        for (rows) |row| covered = covered or (row.from == from and row.event == event);
        try std.testing.expect(covered);
    };
}
