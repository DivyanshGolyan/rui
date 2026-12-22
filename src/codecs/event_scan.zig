const std = @import("std");
const codec_abi = @import("../codec_abi.zig");
const json = @import("json.zig");

const Range = codec_abi.Range;
const Reason = codec_abi.Reason;
const reasonError = codec_abi.reasonError;

pub const Member = struct {
    count: u8 = 0,
    kind: json.Kind = .literal,
    literal: ?json.Literal = null,
    start: u64 = 0,
    range: Range = .{ .start = 0, .length = 0 },
    digits: json.Digits = .plain,
    integer: ?u64 = null,
    text: [json.max_text_bytes]u8 = undefined,
    text_len: ?u8 = null,

    fn open(self: *Member, reader: *const json.Reader, kind: json.Kind) void {
        self.count +|= 1;
        self.kind = kind;
        self.start = reader.offset;
        self.literal = null;
    }

    fn close(self: *Member, reader: *const json.Reader, kind: json.Kind) void {
        self.kind = kind;
        switch (kind) {
            .string => {
                self.range = reader.string();
                self.text_len = null;
                if (reader.text()) |text| {
                    @memcpy(self.text[0..text.len], text);
                    self.text_len = @intCast(text.len);
                }
            },
            .number => {
                self.range = .{ .start = self.start, .length = reader.offset - self.start };
                self.digits = reader.digits;
                self.integer = reader.integer;
            },
            .literal => {
                self.range = .{ .start = self.start, .length = reader.offset + 1 - self.start };
                self.literal = reader.literalValue();
            },
            .object, .array => self.range = .{ .start = self.start, .length = reader.offset + 1 - self.start },
        }
    }

    pub fn decoded(self: *const Member) ?[]const u8 {
        if (self.kind != .string) return null;
        return self.text[0..(self.text_len orelse return null)];
    }

    pub fn plainCount(self: *const Member) ?u64 {
        if (self.count != 1 or self.kind != .number) return null;
        return json.plainCount(self.digits, self.integer);
    }

    pub fn once(self: *const Member) anyerror!?*const Member {
        return switch (self.count) {
            0 => null,
            1 => self,
            else => reasonError(.duplicate_json_field),
        };
    }

    pub fn required(self: *const Member) anyerror!*const Member {
        return (try self.once()) orelse return reasonError(.missing_provider_field);
    }

    pub fn string(self: *const Member) anyerror!Range {
        const member = try self.required();
        if (member.kind != .string) return reasonError(.expected_json_string);
        return member.range;
    }

    pub fn optionalString(self: *const Member) anyerror!?Range {
        const member = (try self.once()) orelse return null;
        if (member.kind == .literal and member.literal == .null_value) return null;
        if (member.kind != .string) return reasonError(.expected_json_string);
        return member.range;
    }

    pub fn optionalCount(self: *const Member) anyerror!?u64 {
        const member = (try self.once()) orelse return null;
        return member.plainCount();
    }
};

pub fn Trail(comptime Handle: type, comptime max_depth: u8) type {
    return struct {
        const unmatched: u8 = 0xff;
        const max_key_bytes = 32;

        keys: [max_depth + 1][max_key_bytes]u8 = undefined,
        key_len: [max_depth + 1]u8 = @splat(unmatched),
        current: [max_depth + 1]?Handle = @splat(null),

        pub fn key(self: *@This(), reader: *const json.Reader, depth: u8) void {
            if (depth == 0 or depth > max_depth) return;
            const text = reader.text() orelse {
                self.key_len[depth] = unmatched;
                return;
            };
            if (text.len > max_key_bytes) {
                self.key_len[depth] = unmatched;
                return;
            }
            @memcpy(self.keys[depth][0..text.len], text);
            self.key_len[depth] = @intCast(text.len);
        }

        pub fn begin(self: *@This(), reader: *const json.Reader, kind: json.Kind, depth: u8, owner: anytype) void {
            if (depth == 0 or depth > max_depth) return;
            if (reader.inArray(depth)) self.key_len[depth] = unmatched;
            const handle = owner.handleAt(reader, depth);
            self.current[depth] = handle;
            if (handle) |found| owner.member(found).open(reader, kind);
        }

        pub fn end(self: *@This(), reader: *const json.Reader, kind: json.Kind, depth: u8, owner: anytype) void {
            if (depth == 0 or depth > max_depth) return;
            const handle = self.current[depth] orelse return;
            self.current[depth] = null;
            owner.member(handle).close(reader, kind);
        }

        pub fn is(self: *const @This(), depth: usize, name: []const u8) bool {
            const length = self.key_len[depth];
            if (length == unmatched or length != name.len) return false;
            return std.mem.eql(u8, self.keys[depth][0..length], name);
        }

        pub fn matches(self: *const @This(), _: *const json.Reader, path: []const []const u8, from: usize) bool {
            for (path, from..) |name, depth| if (!self.is(depth, name)) return false;
            return true;
        }
    };
}

pub fn slotAt(
    comptime Slot: type,
    comptime pathOf: fn (Slot) []const []const u8,
    comptime above: usize,
    keys: anytype,
    reader: *const json.Reader,
    depth: u8,
) ?Slot {
    inline for (@typeInfo(Slot).@"enum".field_names) |name| {
        const slot: Slot = @field(Slot, name);
        const path = comptime pathOf(slot);
        if (above + path.len == depth and keys.matches(reader, path, above + 1)) return slot;
    }
    return null;
}

pub fn reasonOf(err: anyerror) Reason {
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(Reason).@"enum".field_names) |name| {
        const reason = @field(Reason, name);
        if (err == reasonError(reason)) return reason;
    }
    return .malformed_provider_output;
}

pub fn failure(reason: Reason) @FieldType(codec_abi.Event, "what") {
    return .{ .failed = .{ .reason = reason, .refusal = null, .report = .{ .code = null, .message = null } } };
}
