const std = @import("std");
const codec_abi = @import("../codec_abi.zig");
const json = @import("json.zig");

const Range = codec_abi.Range;
const Reason = codec_abi.Reason;

pub fn Buffer(comptime capacity_bytes: usize) type {
    return struct {
        pub const capacity = capacity_bytes;
        bytes: [capacity_bytes]u8 = undefined,
        len: u16 = 0,

        pub fn set(self: *@This(), source: []const u8) void {
            @memcpy(self.bytes[0..source.len], source);
            self.len = @intCast(source.len);
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub fn rangeBytes(data: []const u8, range: Range) []const u8 {
    return data[@intCast(range.start)..][0..@intCast(range.length)];
}

pub fn invalidText(reason: Reason) []const u8 {
    @setEvalBranchQuota(100_000);
    return switch (reason) {
        inline else => |known| std.fmt.comptimePrint("{{\"type\":\"rui.invalid\",\"reason\":\"{s}\"}}", .{@tagName(known)}),
    };
}

pub fn writeCount(writer: *std.Io.Writer, count: ?u64) std.Io.Writer.Error!void {
    if (count) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
}

pub const Found = struct { start: u64, key: Range, value: u64, end: u64 };

pub fn nextKey(document: []const u8, from: u64) ?Found {
    var at: usize = @intCast(from);
    while (at < document.len and document[at] != '"' and document[at] != '}') at += 1;
    if (at >= document.len or document[at] == '}') return null;
    const key = json.stringAt(document, at);
    var value = json.skipSpace(document, key.end);
    value = json.skipSpace(document, value + 1);
    const end = json.valueEnd(document, value);
    return .{ .start = at, .key = key.contents, .value = value, .end = end };
}

pub fn typeOf(comptime Type: type, document: []const u8) ?Type {
    var offset: u64 = 0;
    while (nextKey(document, offset)) |found| {
        offset = found.end;
        if (!std.mem.eql(u8, rangeBytes(document, found.key), "type")) continue;
        const value = json.stringAt(document, @intCast(found.value)).contents;
        return std.meta.stringToEnum(Type, rangeBytes(document, value));
    }
    return null;
}

pub fn partOf(cursor: *codec_abi.Cursor, document: []const u8, found: Found, kind: codec_abi.PartKind) codec_abi.Member {
    cursor.scope = .part;
    return .{ .part = .{ .array = .content, .kind = kind, .text = json.stringAt(document, @intCast(found.value)).contents } };
}
