const std = @import("std");
const outcome_code = @import("outcome_code.zig");
const Bounded = @import("bounded.zig").Bounded;
const utf8_validation = @import("utf8_validation.zig");

pub const max_part_bytes = outcome_code.max_report_part_bytes;
pub const max_stored_bytes = outcome_code.max_report_bytes;
pub const cut_mark = @import("first_line.zig").ellipsis;

comptime {
    std.debug.assert(outcome_code.max_report_bytes == 2 * max_part_bytes + ": ".len + 2 * cut_mark.len);
}

pub const Part = struct {
    text: Bounded(max_stored_bytes) = .{},
    cut: bool = false,

    pub fn clear(self: *Part) void {
        self.text.len = 0;
        self.cut = false;
    }

    pub fn append(self: *Part, bytes: []const u8) bool {
        const kept = @min(bytes.len, max_part_bytes - self.text.len);
        @memcpy(self.text.bytes[self.text.len..][0..kept], bytes[0..kept]);
        self.text.len += kept;
        if (kept == bytes.len) return true;
        self.text.len = utf8_validation.validPrefix(self.text.slice()).len;
        self.cut = true;
        return false;
    }

    pub fn finish(self: *Part) void {
        if (!std.unicode.utf8ValidateSlice(self.text.slice())) {
            self.text.len = 0;
            self.cut = false;
        }
        for (self.text.bytes[0..self.text.len]) |*byte| if (byte.* < 0x20 or byte.* == 0x7f) {
            byte.* = ' ';
        };
    }
};

pub const Report = struct {
    code: Part = .{},
    message: Part = .{},

    pub const empty: Report = .{};

    pub fn ofMessage(message: []const u8) Report {
        var report: Report = .{};
        report.message.text.set(message) catch unreachable;
        return report;
    }

    pub fn clear(self: *Report) void {
        self.code.clear();
        self.message.clear();
    }

    pub fn isEmpty(self: *const Report) bool {
        return self.code.text.len == 0 and self.message.text.len == 0;
    }

    pub fn restore(code: ?[]const u8, code_cut: bool, message: ?[]const u8, message_cut: bool) error{Invalid}!Report {
        var report: Report = .{};
        for ([_]*Part{ &report.code, &report.message }, [_]?[]const u8{ code, message }, [_]bool{ code_cut, message_cut }) |part, saved, cut| {
            const bytes = saved orelse "";
            if (bytes.len == 0 and (saved != null or cut)) return error.Invalid;
            part.text.set(bytes) catch return error.Invalid;
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
            for (bytes) |byte| if (byte < 0x20 or byte == 0x7f) return error.Invalid;
            part.cut = cut;
        }
        if (report.code.text.len > max_part_bytes) return error.Invalid;
        const marks = (if (report.code.cut) cut_mark.len else 0) + (if (report.message.cut) cut_mark.len else 0);
        const separator = if (report.code.text.len != 0 and report.message.text.len != 0) ": ".len else 0;
        if (report.code.text.len + report.message.text.len + separator + marks > outcome_code.max_report_bytes) return error.Invalid;
        return report;
    }

    pub fn joined(self: *const Report, out: *[outcome_code.max_report_bytes]u8) []const u8 {
        var len: usize = 0;
        const separator: []const u8 = if (self.code.text.len != 0 and self.message.text.len != 0) ": " else "";
        for ([_][]const u8{
            self.code.text.slice(),
            if (self.code.cut) cut_mark else "",
            separator,
            self.message.text.slice(),
            if (self.message.cut) cut_mark else "",
        }) |piece| {
            @memcpy(out[len..][0..piece.len], piece);
            len += piece.len;
        }
        return out[0..len];
    }
};

pub const json = struct {
    pub const version = 1;
    // MySQL: JSON text it builds has a space after each colon and comma.
    const widest_framing = "{\"v\": 1, \"code\": \"\", \"message\": \"\", \"code_cut\": true, \"message_cut\": true}";
    pub const max_bytes = 2 * max_stored_bytes + widest_framing.len;

    pub fn encode(report: *const Report, out: *[max_bytes]u8) ?[]const u8 {
        if (report.isEmpty()) return null;
        var writer: std.Io.Writer = .fixed(out);
        write(report, &writer) catch unreachable;
        return writer.buffered();
    }

    fn write(report: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"v\":{d}", .{version});
        for ([_]*const Part{ &report.code, &report.message }, [_][]const u8{ "code", "message" }) |part, name| {
            if (part.text.len == 0) continue;
            try w.print(",\"{s}\":", .{name});
            try std.json.Stringify.encodeJsonString(part.text.slice(), .{}, w);
        }
        if (report.code.cut) try w.writeAll(",\"code_cut\":true");
        if (report.message.cut) try w.writeAll(",\"message_cut\":true");
        try w.writeAll("}");
    }

    const Version = struct {
        pub fn jsonParse(_: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !Version {
            const number = std.fmt.comptimePrint("{d}", .{version});
            return switch (try source.next()) {
                .number => |digits| if (std.mem.eql(u8, digits, number)) .{} else error.UnexpectedToken,
                else => error.UnexpectedToken,
            };
        }
    };

    const Text = struct {
        bytes: []const u8 = "",

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, _: std.json.ParseOptions) !Text {
            return switch (try source.nextAlloc(allocator, .alloc_if_needed)) {
                inline .string, .allocated_string => |bytes| .{ .bytes = bytes },
                else => error.UnexpectedToken,
            };
        }
    };

    const Stored = struct {
        v: Version,
        code: ?Text = null,
        message: ?Text = null,
        code_cut: bool = false,
        message_cut: bool = false,
    };

    pub fn decode(text: []const u8) ?Report {
        if (text.len > max_bytes) return null;
        var scratch: [2 * max_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const stored = std.json.parseFromSliceLeaky(Stored, fixed.allocator(), text, .{}) catch return null;
        const report = Report.restore(if (stored.code) |code| code.bytes else null, stored.code_cut, if (stored.message) |message| message.bytes else null, stored.message_cut) catch return null;
        return if (report.isEmpty()) null else report;
    }
};

fn repeat(comptime unit: []const u8, comptime count: usize) *const [unit.len * count]u8 {
    const filled = comptime blk: {
        @setEvalBranchQuota(2 * count + 1000);
        var out: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * unit.len ..][0..unit.len], unit);
        break :blk out;
    };
    return &filled;
}

fn read(code: []const u8, message: []const u8) Report {
    var report: Report = .{};
    for ([_]*Part{ &report.code, &report.message }, [_][]const u8{ code, message }) |part, bytes| {
        _ = part.append(bytes);
        part.finish();
    }
    return report;
}

test "CM-69 a provider failure report keeps its code and message, each whole or cut, as one line" {
    const cases = [_]struct { code: []const u8, message: []const u8, kept_code: []const u8, kept_message: []const u8, cut: [2]bool, line: []const u8 }{
        .{ .code = "", .message = "", .kept_code = "", .kept_message = "", .cut = .{ false, false }, .line = "" },
        .{ .code = "", .message = "m", .kept_code = "", .kept_message = "m", .cut = .{ false, false }, .line = "m" },
        .{ .code = "c", .message = "", .kept_code = "c", .kept_message = "", .cut = .{ false, false }, .line = "c" },
        .{ .code = "c", .message = "m", .kept_code = "c", .kept_message = "m", .cut = .{ false, false }, .line = "c: m" },
        .{ .code = repeat("c", 300), .message = "m", .kept_code = repeat("c", 256), .kept_message = "m", .cut = .{ true, false }, .line = repeat("c", 256) ++ "…: m" },
        .{ .code = "c", .message = repeat("m", 300), .kept_code = "c", .kept_message = repeat("m", 256), .cut = .{ false, true }, .line = "c: " ++ repeat("m", 256) ++ "…" },
        .{ .code = repeat("c", 257), .message = repeat("m", 257), .kept_code = repeat("c", 256), .kept_message = repeat("m", 256), .cut = .{ true, true }, .line = repeat("c", 256) ++ "…: " ++ repeat("m", 256) ++ "…" },
        .{ .code = "", .message = repeat("m", 256), .kept_code = "", .kept_message = repeat("m", 256), .cut = .{ false, false }, .line = repeat("m", 256) },
        .{ .code = "", .message = repeat("é", 200), .kept_code = "", .kept_message = repeat("é", 128), .cut = .{ false, true }, .line = repeat("é", 128) ++ "…" },
        .{ .code = "", .message = "x" ++ repeat("é", 200), .kept_code = "", .kept_message = "x" ++ repeat("é", 127), .cut = .{ false, true }, .line = "x" ++ repeat("é", 127) ++ "…" },
        .{ .code = "c…", .message = "wait…", .kept_code = "c…", .kept_message = "wait…", .cut = .{ false, false }, .line = "c…: wait…" },
        .{ .code = "a\nb", .message = "x\ty\x7fz", .kept_code = "a b", .kept_message = "x y z", .cut = .{ false, false }, .line = "a b: x y z" },
        .{ .code = "c", .message = "\xff", .kept_code = "c", .kept_message = "", .cut = .{ false, false }, .line = "c" },
    };
    var out: [outcome_code.max_report_bytes]u8 = undefined;
    for (cases) |case| {
        const report = read(case.code, case.message);
        try std.testing.expectEqualStrings(case.kept_code, report.code.text.slice());
        try std.testing.expectEqualStrings(case.kept_message, report.message.text.slice());
        try std.testing.expectEqual(case.cut, [2]bool{ report.code.cut, report.message.cut });
        try std.testing.expectEqualStrings(case.line, report.joined(&out));
        try std.testing.expectEqual(case.line.len == 0, report.isEmpty());
    }
}

test "every report survives its JSON, and text of another version or shape is not a report" {
    var widest: Report = .{};
    widest.code.text.set(repeat("\\", max_part_bytes)) catch unreachable;
    widest.message.text.set(repeat("\"", max_stored_bytes - max_part_bytes - 8)) catch unreachable;
    widest.code.cut = true;
    widest.message.cut = true;
    var buffer: [json.max_bytes]u8 = undefined;
    for ([_]Report{ read("c", ""), read("", "say \"é\" \\ 🙂"), read(repeat("c", 257), repeat("m", 257)), .ofMessage(repeat("\"", max_stored_bytes)), widest }) |report| {
        const decoded = json.decode(json.encode(&report, &buffer).?).?;
        for ([_]Part{ report.code, report.message }, [_]Part{ decoded.code, decoded.message }) |kept, found| {
            try std.testing.expectEqualStrings(kept.text.slice(), found.text.slice());
            try std.testing.expectEqual(kept.cut, found.cut);
        }
    }
    try std.testing.expectEqual(@as(?[]const u8, null), json.encode(&.empty, &buffer));
    try std.testing.expectEqualStrings("m", json.decode("{\"v\": 1, \"code\": null, \"message\": \"m\"}").?.message.text.slice());
    for ([_][]const u8{
        "",
        "null",
        "{\"v\":1}",
        "{\"message\":\"m\"}",
        "{\"v\":2,\"message\":\"m\"}",
        "{\"v\":1,\"message\":\"m\",\"extra\":1}",
        "{\"v\":1,\"message\":1}",
        "{\"v\":\"1\",\"message\":\"m\"}",
        "{\"v\":1,\"message\":[109]}",
        "{\"v\":1,\"message\":\"m\",\"message_cut\":2}",
        "{\"v\":1,\"message\":\"\"}",
        "{\"v\":1,\"message\":\"a\\nb\"}",
        "{\"v\":1,\"message\":\"\xff\"}",
        "{\"v\":1,\"message\":\"m\",\"code_cut\":true}",
        "{\"v\":1,\"message\":\"m\"}" ++ repeat(" ", json.max_bytes),
    }) |text| try std.testing.expectEqual(@as(?Report, null), json.decode(text));
}
