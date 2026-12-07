const std = @import("std");
const client = @import("client.zig");
const reply = @import("protocol_reply.zig");
const host_search = @import("session_search.zig");
const ui = @import("overview_search.zig");

pub const Answer = union(enum) {
    ready: struct {
        rows: [host_search.max_hits]ui.Row,
        count: usize,
        next: ?ui.Cursor,
        catching_up: bool,
    },
    building,
    restart,
    unsupported,
};

pub fn read(requests: client.Requests, store: []const u8, file: std.Io.File, work: ui.Work) !Answer {
    const request: host_search.Request = switch (work.request) {
        .start => |query| .{ .start = .{ .query = query } },
        .next => |cursor| .{ .continue_from = cursor },
    };
    const Sink = struct {
        io: std.Io,
        file: std.Io.File,
        at: u64 = 0,

        pub fn feed(self: *@This(), bytes: []const u8) !void {
            try self.file.writePositionalAll(self.io, bytes, self.at);
            self.at += bytes.len;
        }
    };
    var sink: Sink = .{ .io = requests.io, .file = file };
    var buffer: client.ReplyBuffer = .{};
    const response = try requests.searchSessions(store, &request, &sink, &buffer);
    const page = switch (try reply.SessionSearchReply.decode(requests.io, file, response)) {
        .failure => |failure| return requests.failRead(failure),
        .page => |value| value,
    };
    return project(&page);
}

fn project(page: *const host_search.Page) Answer {
    switch (page.status) {
        .building => return .building,
        .restart => return .restart,
        .unsupported => return .unsupported,
        .ready => {},
    }
    var result: Answer = .{ .ready = .{
        .rows = undefined,
        .count = page.count,
        .next = page.next,
        .catching_up = page.catching_up,
    } };
    for (page.hits[0..page.count], 0..) |hit, index| {
        result.ready.rows[index] = .{
            .target = .{ .session = hit.session.slice()[0..@sizeOf(@FieldType(ui.Target, "session"))].*, .position = hit.position, .ordinal = hit.ordinal },
            .label = hit.session_label,
            .snippet = hit.witnesses[0].snippet,
            .highlight = .{ .offset = hit.witnesses[0].highlights[0].offset, .length = hit.witnesses[0].highlights[0].length },
            .kind = switch (hit.kind) {
                .user => .user,
                .assistant => .assistant,
                .call => .call,
                .label => .label,
            },
            .archived = hit.archived,
        };
    }
    return result;
}

test "search results retain exact public target and highlight" {
    var page: host_search.Page = undefined;
    page.reset(.ready);
    page.count = 1;
    page.hits[0] = .{
        .session = try @FieldType(host_search.Hit, "session").from("k7m2qx"),
        .position = 182,
        .ordinal = 3,
        .kind = .call,
        .session_label = try ui.Label.from("Parser"),
        .archived = true,
        .witness_count = 1,
        .witnesses = undefined,
    };
    page.hits[0].witnesses[0] = .{
        .field = .description,
        .part = null,
        .byte_offset = 12,
        .snippet = try ui.Snippet.from("Run parser tests"),
        .highlights = .{.{ .offset = 4, .length = 6 }},
    };
    const result = project(&page).ready;
    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqualStrings("k7m2qx", &result.rows[0].target.session);
    try std.testing.expectEqual(@as(u64, 182), result.rows[0].target.position);
    try std.testing.expectEqual(@as(u64, 3), result.rows[0].target.ordinal);
    try std.testing.expect(result.rows[0].archived);
    try std.testing.expectEqual(.call, result.rows[0].kind);
    try std.testing.expectEqual(@as(u16, 4), result.rows[0].highlight.offset);
    try std.testing.expectEqual(@as(u16, 6), result.rows[0].highlight.length);
}
