const std = @import("std");
const discussion = @import("github_discussion.zig");
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;

pub const Encoder = struct {
    writer: *Writer,

    pub fn write(self: Encoder, value: anytype) !void {
        try encode(self.writer, value);
    }

    pub fn count(self: Encoder, n: usize) !void {
        try self.write(@as(u32, @intCast(n)));
    }
};

pub fn encode(w: *Writer, value: anytype) (Writer.Error || error{InvalidBaseline})!void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "entity")) {
        try encode(w, @as(u16, @intCast(value.bytes().len)));
        return w.writeAll(value.bytes());
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try w.writeByte(@intFromBool(value)),
        .int => {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            try w.writeAll(&bytes);
        },
        .@"enum" => |info| if (info.mode == .nonexhaustive) try encode(w, @backingInt(value)) else try w.writeByte(@intCast(@backingInt(value))),
        .array => try w.writeAll(&value),
        .pointer => |info| {
            if (info.size != .slice) @compileError("expected a slice");
            if (value.len > sliceLimit(info.child)) return error.InvalidBaseline;
            try encode(w, @as(u32, @intCast(value.len)));
            if (info.child == u8) try w.writeAll(value) else for (value) |row| try encode(w, row);
        },
        .optional => {
            try encode(w, value != null);
            if (value) |item| try encode(w, item);
        },
        .@"union" => switch (value) {
            inline else => |item, tag| {
                try encode(w, tag);
                try encode(w, item);
            },
        },
        .@"struct" => |info| inline for (info.field_names) |name| try encode(w, @field(value, name)),
        else => @compileError("unsupported baseline field " ++ @typeName(T)),
    }
}

pub const Decoder = struct {
    r: *Reader,
    arena: ?std.mem.Allocator = null,
    id_bytes: []u8 = &.{},

    pub fn readBytes(d: *Decoder, bytes: []u8) !void {
        try d.r.readSliceAll(bytes);
    }

    pub fn useIdBuffer(d: *Decoder, bytes: []u8) void {
        d.id_bytes = bytes;
    }

    pub fn finishIdBuffer(d: *Decoder) !void {
        if (d.id_bytes.len != 0) return error.InvalidBaseline;
    }

    pub fn read(d: *Decoder, comptime T: type) (Reader.Error || error{ InvalidBaseline, OutOfMemory })!T {
        if (@typeInfo(T) == .@"struct" and @hasDecl(T, "entity")) {
            const n = try d.read(u16);
            if (n > discussion.max_node_id_bytes) return error.InvalidBaseline;
            const bytes = if (d.arena) |a| try a.alloc(u8, n) else blk: {
                if (n > d.id_bytes.len) return error.InvalidBaseline;
                const result = d.id_bytes[0..n];
                d.id_bytes = d.id_bytes[n..];
                break :blk result;
            };
            try d.r.readSliceAll(bytes);
            return T.parse(bytes) catch error.InvalidBaseline;
        }
        return switch (@typeInfo(T)) {
            .void => {},
            .bool => switch (try d.r.takeByte()) {
                0 => false,
                1 => true,
                else => error.InvalidBaseline,
            },
            .int => blk: {
                var bytes: [@sizeOf(T)]u8 = undefined;
                try d.r.readSliceAll(&bytes);
                break :blk std.mem.readInt(T, &bytes, .little);
            },
            .@"enum" => |info| std.enums.fromInt(T, if (info.mode == .nonexhaustive) try d.read(info.tag_type) else try d.r.takeByte()) orelse error.InvalidBaseline,
            .array => blk: {
                var result: T = undefined;
                try d.r.readSliceAll(&result);
                break :blk result;
            },
            .pointer => |info| blk: {
                if (info.size != .slice) @compileError("expected a slice");
                const arena = d.arena orelse return error.InvalidBaseline;
                const n = try d.count(sliceLimit(info.child));
                const rows = try arena.alloc(info.child, n);
                if (info.child == u8) try d.r.readSliceAll(rows) else for (rows) |*row| row.* = try d.read(info.child);
                break :blk rows;
            },
            .optional => |info| if (try d.read(bool)) try d.read(info.child) else null,
            .@"union" => switch (try d.read(std.meta.Tag(T))) {
                inline else => |tag| @unionInit(T, @tagName(tag), try d.read(@FieldType(T, @tagName(tag)))),
            },
            .@"struct" => |info| blk: {
                var result: T = undefined;
                inline for (info.field_names) |name| @field(result, name) = try d.read(@FieldType(T, name));
                break :blk result;
            },
            else => @compileError("unsupported baseline field " ++ @typeName(T)),
        };
    }

    pub fn count(d: *Decoder, limit: usize) (Reader.Error || error{ InvalidBaseline, OutOfMemory })!usize {
        const n = try d.read(u32);
        if (n > limit) return error.InvalidBaseline;
        return n;
    }
};

fn sliceLimit(comptime Child: type) usize {
    return if (Child == u8) 512 * 1024 else @import("github_rest_link.zig").page_size;
}

pub fn decode(comptime T: type, arena: std.mem.Allocator, r: *Reader) !T {
    var d: Decoder = .{ .r = r, .arena = arena };
    return d.read(T);
}

test "normalized watch page codec owns slices and rejects excess row counts" {
    const pr = @import("github_pr_watch.zig");
    const Page = struct { owner: []const u8, rows: []const pr.ObservedCheck };
    const input: Page = .{ .owner = "fork", .rows = &.{.{ .id = 8, .data = .{ .check_run = .{ .completed = .success } } }} };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var bytes: [128]u8 = undefined;
    var writer: Writer = .fixed(&bytes);
    try encode(&writer, input);
    var reader: Reader = .fixed(writer.buffered());
    const output = try decode(Page, arena.allocator(), &reader);
    @memset(&bytes, 0);
    try std.testing.expectEqualDeep(input, output);
    var oversized: Reader = .fixed(&.{ 101, 0, 0, 0 });
    try std.testing.expectError(error.InvalidBaseline, decode([]const pr.ObservedCheck, arena.allocator(), &oversized));
}
