const std = @import("std");
const Text = @import("TerminalText.zig");

pub const Departure = struct { store: []const u8, opened: ?[]const u8, action: ?u64 };

pub fn writeDeparture(writer: *std.Io.Writer, facts: Departure) !void {
    try writer.writeAll("\nYour chats keep working while you are away.\nCome back with: rui\n");
    if (facts.opened) |session| {
        try writeResume(writer, facts.store, session);
        if (facts.action) |id| {
            try writer.writeAll("Pending Action: inspect the complete proposal before deciding.\n");
            for ([_][]const u8{ "inspect", "allow", "deny" }) |command| {
                try writer.print("rui action {s} --store ", .{command});
                try Text.writeShellWord(writer, facts.store);
                try Text.writeShellSession(writer, session, false);
                try writer.print(" --action {d}\n", .{id});
            }
        }
    } else {
        try writer.writeAll("Overview: rui --store ");
        try Text.writeShellWord(writer, facts.store);
        try writer.writeByte('\n');
    }
}

fn writeResume(writer: *std.Io.Writer, store: []const u8, session: []const u8) !void {
    try writer.writeAll("Resume: rui session resume --store ");
    try Text.writeShellWord(writer, store);
    try Text.writeShellSession(writer, session, true);
    try writer.writeByte('\n');
}

pub const OpenFailure = struct {
    temporary_directory: bool,
    store: []const u8,
    session: ?SessionId,
    started: ?SessionId,

    const SessionId = @import("change_ring.zig").Id;
};

pub fn writeOpenFailure(writer: *std.Io.Writer, failure: OpenFailure) !void {
    if (failure.temporary_directory)
        try writer.writeAll(if (failure.session == null) "rui: Fix or unset TMPDIR before opening the overview.\n" else "rui: Fix or unset TMPDIR before resuming.\n");
    const session = failure.session orelse return;
    if (failure.started) |started| if (std.mem.eql(u8, &started, &session)) try writer.print("\nrui: Created {s}.\n", .{&session});
    try writer.writeByte('\n');
    try writeResume(writer, failure.store, &session);
}

test "a failed open names the TMPDIR fix for the overview or a resume, a Session it created, and how to resume the Session" {
    const resume_line = "\nResume: rui session resume --store $'/s' k7m2qx\n";
    const Row = struct { temporary_directory: bool, session: ?[6]u8, started: ?[6]u8, want: []const u8 };
    for ([_]Row{
        .{ .temporary_directory = false, .session = null, .started = null, .want = "" },
        .{ .temporary_directory = false, .session = null, .started = "k7m2qx".*, .want = "" },
        .{ .temporary_directory = true, .session = null, .started = null, .want = "rui: Fix or unset TMPDIR before opening the overview.\n" },
        .{ .temporary_directory = true, .session = null, .started = "k7m2qx".*, .want = "rui: Fix or unset TMPDIR before opening the overview.\n" },
        .{ .temporary_directory = false, .session = "k7m2qx".*, .started = null, .want = resume_line },
        .{ .temporary_directory = false, .session = "k7m2qx".*, .started = "09azvw".*, .want = resume_line },
        .{ .temporary_directory = false, .session = "k7m2qx".*, .started = "k7m2qx".*, .want = "\nrui: Created k7m2qx.\n" ++ resume_line },
        .{ .temporary_directory = true, .session = "k7m2qx".*, .started = null, .want = "rui: Fix or unset TMPDIR before resuming.\n" ++ resume_line },
        .{ .temporary_directory = true, .session = "k7m2qx".*, .started = "k7m2qx".*, .want = "rui: Fix or unset TMPDIR before resuming.\n\nrui: Created k7m2qx.\n" ++ resume_line },
    }) |row| {
        var storage: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&storage);
        try writeOpenFailure(&out, .{ .temporary_directory = row.temporary_directory, .store = "/s", .session = row.session, .started = row.started });
        try std.testing.expectEqualStrings(row.want, out.buffered());
    }
}

test "SUI-62 departure names the Store, the Session and the pending Action" {
    const decodeWord = struct {
        fn decode(text: []const u8, out: []u8) !struct { value: []const u8, end: usize } {
            if (!std.mem.startsWith(u8, text, "$'")) return error.NotQuotedWord;
            var index: usize = 2;
            var length: usize = 0;
            while (true) {
                if (index >= text.len) return error.UnterminatedWord;
                const byte = text[index];
                if (byte == '\'') return .{ .value = out[0..length], .end = index + 1 };
                if (byte == '\\') {
                    if (index + 1 >= text.len) return error.UnterminatedWord;
                    const escaped = text[index + 1];
                    if (escaped == '\\' or escaped == '\'') {
                        out[length] = escaped;
                        index += 2;
                    } else {
                        if (index + 4 > text.len) return error.UnterminatedWord;
                        out[length] = try std.fmt.parseInt(u8, text[index + 1 .. index + 4], 8);
                        index += 4;
                    }
                } else {
                    out[length] = byte;
                    index += 1;
                }
                length += 1;
            }
        }
    }.decode;
    var storage: [64 * 1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    const ordinary = "\nYour chats keep working while you are away.\nCome back with: rui\n";
    try writeDeparture(&out, .{ .store = "/s", .opened = "k7m2qx", .action = 7 });
    try std.testing.expectEqualStrings(ordinary ++
        "Resume: rui session resume --store $'/s' k7m2qx\n" ++
        "Pending Action: inspect the complete proposal before deciding.\n" ++
        "rui action inspect --store $'/s' --session k7m2qx --action 7\n" ++
        "rui action allow --store $'/s' --session k7m2qx --action 7\n" ++
        "rui action deny --store $'/s' --session k7m2qx --action 7\n", out.buffered());
    out.end = 0;
    try writeDeparture(&out, .{ .store = "/s", .opened = "k7m2qx", .action = null });
    try std.testing.expectEqualStrings(ordinary ++ "Resume: rui session resume --store $'/s' k7m2qx\n", out.buffered());
    out.end = 0;
    try writeDeparture(&out, .{ .store = "/s", .opened = null, .action = 7 });
    try std.testing.expectEqualStrings(ordinary ++ "Overview: rui --store $'/s'\n", out.buffered());

    const hostile_store = "it's a \\ \n\xe2\x80\xae ";
    var long_buffer: [4095]u8 = undefined;
    for (&long_buffer, 0..) |*byte, index| byte.* = "a'\\\n "[index % 5];
    const long_store: []const u8 = &long_buffer;
    const stores = [_][]const u8{ "/plain/store", "/with space", "/quote'd", hostile_store, long_store };
    const sessions = [_][]const u8{ "k7m2qx", "09azvw" };
    const actions = [_]?u64{ null, 7, std.math.maxInt(u64) };
    for (stores) |store| for (sessions) |session| for (actions) |action| {
        out.end = 0;
        try writeDeparture(&out, .{ .store = store, .opened = session, .action = action });
        var rest = out.buffered()[ordinary.len..];
        var decoded: [4096]u8 = undefined;
        const resume_prefix = "Resume: rui session resume --store ";
        try std.testing.expect(std.mem.startsWith(u8, rest, resume_prefix));
        const resumed = try decodeWord(rest[resume_prefix.len..], &decoded);
        try std.testing.expectEqualSlices(u8, store, resumed.value);
        rest = rest[resume_prefix.len + resumed.end ..];
        try std.testing.expectEqual(@as(u8, ' '), rest[0]);
        try std.testing.expectEqualStrings(session, rest[1 .. 1 + session.len]);
        rest = rest[1 + session.len ..];
        try std.testing.expectEqual(@as(u8, '\n'), rest[0]);
        rest = rest[1..];
        if (action) |id| {
            try std.testing.expect(std.mem.startsWith(u8, rest, "Pending Action: inspect the complete proposal before deciding.\n"));
            rest = rest["Pending Action: inspect the complete proposal before deciding.\n".len..];
            for ([_][]const u8{ "inspect", "allow", "deny" }) |command| {
                const command_prefix = try std.fmt.allocPrint(std.testing.allocator, "rui action {s} --store ", .{command});
                defer std.testing.allocator.free(command_prefix);
                try std.testing.expect(std.mem.startsWith(u8, rest, command_prefix));
                const word = try decodeWord(rest[command_prefix.len..], &decoded);
                try std.testing.expectEqualSlices(u8, store, word.value);
                rest = rest[command_prefix.len + word.end ..];
                try std.testing.expect(std.mem.startsWith(u8, rest, " --session "));
                rest = rest[" --session ".len..];
                try std.testing.expectEqualStrings(session, rest[0..session.len]);
                rest = rest[session.len..];
                const action_text = try std.fmt.allocPrint(std.testing.allocator, " --action {d}\n", .{id});
                defer std.testing.allocator.free(action_text);
                try std.testing.expect(std.mem.startsWith(u8, rest, action_text));
                rest = rest[action_text.len..];
            }
        }
        try std.testing.expectEqual(@as(usize, 0), rest.len);
    };

    for (stores) |store| {
        out.end = 0;
        try writeDeparture(&out, .{ .store = store, .opened = null, .action = null });
        var decoded: [4096]u8 = undefined;
        const prefix = "Overview: rui --store ";
        const rest = out.buffered()[ordinary.len..];
        try std.testing.expect(std.mem.startsWith(u8, rest, prefix));
        const word = try decodeWord(rest[prefix.len..], &decoded);
        try std.testing.expectEqualSlices(u8, store, word.value);
        try std.testing.expectEqualStrings("\n", rest[prefix.len + word.end ..]);
    }
}
