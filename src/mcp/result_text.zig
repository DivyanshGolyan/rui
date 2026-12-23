const std = @import("std");
const reply = @import("reply.zig");
const document = @import("../codecs/json_document.zig");
const json = @import("../codecs/json.zig");
const result_parts = @import("result_parts.zig");
const auth_machine = @import("auth_machine.zig");
const auth_record = @import("auth_record.zig");
const scopes = @import("../oauth/scope.zig");
const Bounded = @import("../bounded.zig").Bounded;

pub const excerpt_bytes = 10_000;
pub const Code = enum { succeeded, failed, spawn_failed, indeterminate, cancelled };
pub const Ending = union(enum) {
    outcome: reply.CallOutcome,
    not_sent: anyerror,
    lost: anyerror,
    timed_out: struct { after_ms: u64, sent: bool },
    truncated: reply.Answer,
    oversized: reply.Answer,
};

pub fn classify(ending: Ending) Code {
    return switch (ending) {
        .outcome => |outcome| if (outcome == .task and outcome.task.status == .cancelled) .cancelled else answerCode(reply.classify(outcome)),
        .not_sent => .spawn_failed,
        .lost => .indeterminate,
        .timed_out => |timeout| if (timeout.sent) .indeterminate else .spawn_failed,
        .oversized, .truncated => |answer| answerCode(reply.judgeCall(answer)),
    };
}

fn answerCode(code: reply.Code) Code {
    return switch (code) {
        .succeeded => .succeeded,
        .failed => .failed,
        .indeterminate => .indeterminate,
    };
}

pub const Missing = union(enum) {
    unnamed,
    unwritable,
    scope: Bounded(auth_record.max_scope_bytes),

    pub fn of(challenged: ?[]const u8) Missing {
        const scope = challenged orelse return .unnamed;
        if (std.mem.trim(u8, scope, " ").len == 0) return .unnamed;
        if (!scopes.valid(scope)) return .unwritable;
        var buffer: [auth_record.max_scope_bytes]u8 = undefined;
        var missing: Missing = .{ .scope = .{} };
        missing.scope.set(scopes.unite(&buffer, &.{scope}) catch return .unwritable) catch unreachable;
        return missing;
    }

    fn write(self: *const Missing, out: *std.Io.Writer, server: []const u8) std.Io.Writer.Error!void {
        try out.print("MCP server {s} refused this for lack of permission (mcp_sign_in_required). ", .{server});
        try out.writeAll(switch (self.*) {
            .unnamed => "It did not name the permission. The person can sign in again with ",
            .unwritable => "It named a permission that cannot be written as a command. The person can sign in again with ",
            .scope => "The person signs in again with ",
        });
        try writeSignIn(out, server, if (self.* == .scope) self.scope.slice() else null);
        try out.writeByte('\n');
    }
};

fn writeSignIn(out: *std.Io.Writer, server: []const u8, scope: ?[]const u8) std.Io.Writer.Error!void {
    const option_like = std.mem.startsWith(u8, server, "-");
    try out.writeAll("rui mcp sign-in");
    if (!option_like) try out.print(" {s}", .{server});
    if (scope) |value| {
        try out.writeAll(" --scope ");
        if (scopes.isShellSafe(value)) try out.writeAll(value) else try @import("../TerminalText.zig").writeShellWord(out, value);
    }
    if (option_like) try out.print(" -- {s}", .{server});
}

const SignInCommand = struct {
    server: []const u8,

    pub fn format(self: SignInCommand, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeSignIn(out, self.server, null);
    }
};

pub const Ended = struct { server_name: []const u8, ended: Ending, missing: ?Missing = null };

const JsonFingerprint = struct {
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    scalar: json.Scalar = .{},
    in_string: bool = false,
    spaced: bool = false,
    last: u8 = ',',
    malformed: bool = false,

    const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
    const string_end = "\xff";

    fn ofValue(value: []const u8) Digest {
        var self: JsonFingerprint = .{};
        self.append(value, null);
        return self.hash.finalResult();
    }

    fn writeText(out: *std.Io.Writer, contents: []const u8) !?Digest {
        var tee: Tee = .{ .out = out };
        json.decodeContents(contents, &tee);
        try tee.written;
        return if (tee.read.malformed or tee.read.in_string) null else tee.read.hash.finalResult();
    }

    const Tee = struct {
        out: *std.Io.Writer,
        read: JsonFingerprint = .{},
        written: std.Io.Writer.Error!void = {},

        pub fn append(self: *Tee, bytes: []const u8, scalar: ?u21) void {
            self.written catch return;
            self.written = self.out.writeAll(bytes);
            self.read.append(bytes, scalar);
        }
    };

    pub fn append(self: *JsonFingerprint, bytes: []const u8, _: ?u21) void {
        if (self.malformed) return;
        for (bytes) |byte| self.take(byte) catch {
            self.malformed = true;
            return;
        };
    }

    fn take(self: *JsonFingerprint, byte: u8) !void {
        if (self.in_string) {
            if (self.scalar.length != 0 or byte != '"') {
                var decoded: Decoded = .{ .hash = &self.hash };
                _ = try self.scalar.push(byte, &decoded);
                return;
            }
            self.in_string = false;
            self.hash.update(string_end);
            return;
        }
        if (std.mem.indexOfScalar(u8, " \t\r\n", byte) != null) {
            self.spaced = true;
            return;
        }
        if (self.spaced and !delimits(self.last) and !delimits(byte)) return error.SplitToken;
        self.hash.update(&.{byte});
        self.in_string = byte == '"';
        self.spaced = false;
        self.last = byte;
    }

    fn delimits(byte: u8) bool {
        return std.mem.indexOfScalar(u8, "{}[]:,\"", byte) != null;
    }

    const Decoded = struct {
        hash: *std.crypto.hash.sha2.Sha256,

        pub fn append(self: *Decoded, bytes: []const u8, _: ?u21) void {
            self.hash.update(bytes);
        }
    };
};

fn hasFollowingOutput(remaining: document.Items) bool {
    var rest = remaining;
    const next = rest.next() orelse return false;
    return switch (result_parts.classify(next)) {
        .text => |text| document.decodedLength(text) != 0 or rest.next() != null,
        .image, .bad_image, .other => true,
    };
}

pub fn render(sink: anytype, ended: Ended) !Code {
    const out = sink.out;
    const name = ended.server_name;
    const code = classify(ended.ended);
    if (ended.missing) |*missing| try missing.write(out, name);
    switch (ended.ended) {
        .outcome => |outcome| switch (outcome) {
            .waiting => unreachable,
            .result => |result| {
                if (result.is_error) try out.writeAll("The tool reported an error:\n");
                var items = document.Items.init(result.content);
                var structured = result.structured;
                var fingerprint: ?JsonFingerprint.Digest = null;
                var previous: enum { none, text, image } = .none;
                var has_text = false;
                while (items.next()) |block| {
                    const part = result_parts.classify(block);
                    if (previous == .text and part != .image) try out.writeByte('\n');
                    previous = if (part == .image) .image else .text;
                    has_text = part != .image and (has_text or part != .text or part.text.len != 0);
                    switch (part) {
                        .text => |text| {
                            const value = structured orelse {
                                try document.writeDecoded(out, text);
                                continue;
                            };
                            const written = try JsonFingerprint.writeText(out, text) orelse continue;
                            if (fingerprint == null) fingerprint = JsonFingerprint.ofValue(value);
                            if (std.mem.eql(u8, &written, &fingerprint.?)) structured = null;
                        },
                        .other => |raw| try out.writeAll(raw),
                        .image => |image| {
                            try out.flush();
                            try sink.image(image, block, structured == null and !hasFollowingOutput(items));
                        },
                        .bad_image => |reason| {
                            try out.flush();
                            try sink.badImage(reason, block);
                        },
                    }
                }
                if (structured) |value| {
                    if (has_text) try out.writeByte('\n');
                    try out.writeAll(value);
                } else if (previous == .none) try out.writeAll("(no output)");
                return code;
            },
            .server_error => |failure| {
                try out.print("The MCP server returned error {d}: ", .{failure.code});
                try document.writeDecoded(out, failure.message);
                if (failure.data) |data| {
                    try out.writeByte('\n');
                    try out.writeAll(data);
                }
                return code;
            },
            .task => {
                if (code == .cancelled) {
                    try out.print("Cancelled: MCP server {s} cancelled the task running this call.", .{name});
                } else try out.print("Outcome unknown: MCP server {s} kept this call as a task that Rui did not follow. The call may or may not have run; it was not retried.", .{name});
                return code;
            },
            .task_lost => |lost| switch (lost) {
                .refused => |answer| {
                    try out.print("Outcome unknown: MCP server {s} refused access to the task result (HTTP {d}). The task may still be running or may have finished.", .{ name, answer.status });
                    if (answer.extent == .cut) try out.writeAll(" The retained prefix follows.");
                    if (answer.bytes.len != 0) try out.print("\n{s}", .{answer.bytes});
                    return code;
                },
                .oversized => |answer| {
                    try out.print("Outcome unknown: MCP server {s} sent a task result too large to keep whole. The retained prefix follows.\n{s}", .{ name, answer.bytes });
                    return code;
                },
                .rpc_error => |failure| {
                    try out.print("Outcome unknown: MCP server {s} no longer reports the task running this call (error {d}: ", .{ name, failure.code });
                    try document.writeDecoded(out, failure.message);
                    try out.writeAll("). The call may or may not have run; it was not retried.");
                    return code;
                },
                .unreadable => |failure| {
                    try out.print("Outcome unknown: MCP server {s} answered HTTP {d} without the state of the task running this call. The call may or may not have run; it was not retried.\n{s}", .{ name, failure.status, failure.body });
                    return code;
                },
            },
            .refused => |failure| {
                if (code == .indeterminate) {
                    try out.print("Outcome unknown: The MCP server answered HTTP {d}. The call may or may not have run; it was not retried.\n{s}", .{ failure.status, failure.body });
                } else try out.print("The MCP server answered HTTP {d}: {s}", .{ failure.status, failure.body });
                return code;
            },
        },
        .not_sent => |err| {
            try out.print("Failed, not run: Rui could not reach MCP server {s} ({s}).", .{ name, @errorName(err) });
            return code;
        },
        .lost => |err| {
            try out.print("Outcome unknown: the connection to MCP server {s} failed after the call was sent ({s}). The call may or may not have run; it was not retried.", .{ name, @errorName(err) });
            return code;
        },
        .oversized, .truncated => |answer| {
            if (code == .indeterminate) try out.writeAll("Outcome unknown: ");
            if (ended.ended == .oversized) {
                try out.writeAll("Rui could not keep the complete answer from the MCP server. The retained prefix follows.");
            } else if (answer.interruption) |cause| {
                try out.print("HTTP {d} from MCP server {s} ended before the answer was complete ({s}). The retained prefix follows.", .{ answer.status, name, @errorName(cause) });
            } else {
                try out.writeAll("The MCP connection closed before the answer was complete; the retained prefix follows.");
            }
            if (code == .indeterminate) try out.writeAll(" The call may or may not have run; it was not retried.");
            try out.writeByte('\n');
            try out.writeAll(answer.bytes);
            return code;
        },
        .timed_out => |timeout| {
            if (timeout.sent) {
                try out.print("Outcome unknown: no reply from MCP server {s} within {d} s. The call may or may not have run; it was not retried.", .{ name, @as(f64, @floatFromInt(timeout.after_ms)) / 1000 });
                return code;
            }
            try out.print("Failed, not run: MCP server {s} did not accept the call within {d} s.", .{ name, @as(f64, @floatFromInt(timeout.after_ms)) / 1000 });
            return code;
        },
    }
}

fn renderText(out: *std.Io.Writer, ended: Ended) !Code {
    const Sink = struct {
        out: *std.Io.Writer,
        pub fn image(_: *@This(), _: result_parts.Image, _: []const u8, _: bool) !void {
            return error.UnexpectedImage;
        }
        pub fn badImage(_: *@This(), _: []const u8, _: []const u8) !void {
            return error.UnexpectedImage;
        }
    };
    var sink: Sink = .{ .out = out };
    return render(&sink, ended);
}

pub const NotRun = union(enum) {
    unavailable,
    renewing,
    sign_in: auth_machine.Reason,
    load_failed: anyerror,

    pub fn text(self: NotRun, allocator: std.mem.Allocator, server: []const u8) std.mem.Allocator.Error![]const u8 {
        return switch (self) {
            .unavailable => std.fmt.allocPrint(allocator, "Failed, not run: MCP server {s} is not available (mcp_server_unavailable).", .{server}),
            .renewing => std.fmt.allocPrint(allocator, "Failed, not run: MCP server {s} is renewing its sign-in; try again shortly (mcp_sign_in_renewing).", .{server}),
            .load_failed => |err| std.fmt.allocPrint(allocator, "Failed, not run: MCP server {s} could not load its saved sign-in ({s}) (mcp_server_unavailable).", .{ server, @errorName(err) }),
            .sign_in => |reason| std.fmt.allocPrint(allocator, "Failed, not run: MCP server {s} needs a new sign-in: {s}. The person signs in again with {f} (mcp_sign_in_required).", .{ server, why(reason), SignInCommand{ .server = server } }),
        };
    }

    fn why(reason: auth_machine.Reason) []const u8 {
        return switch (reason) {
            .none, .refused => "it refused the saved sign-in",
            .expired => "the saved sign-in expired",
        };
    }
};

test "an MCP call that is not run names its server, why, and the code for each reason" {
    const Row = struct { not_run: NotRun, text: []const u8 };
    const rows = [_]Row{
        .{ .not_run = .{ .load_failed = error.InvalidRecord }, .text = "Failed, not run: MCP server docs could not load its saved sign-in (InvalidRecord) (mcp_server_unavailable)." },
        .{ .not_run = .unavailable, .text = "Failed, not run: MCP server docs is not available (mcp_server_unavailable)." },
        .{ .not_run = .renewing, .text = "Failed, not run: MCP server docs is renewing its sign-in; try again shortly (mcp_sign_in_renewing)." },
        .{ .not_run = .{ .sign_in = .none }, .text = "Failed, not run: MCP server docs needs a new sign-in: it refused the saved sign-in. The person signs in again with rui mcp sign-in docs (mcp_sign_in_required)." },
        .{ .not_run = .{ .sign_in = .refused }, .text = "Failed, not run: MCP server docs needs a new sign-in: it refused the saved sign-in. The person signs in again with rui mcp sign-in docs (mcp_sign_in_required)." },
        .{ .not_run = .{ .sign_in = .expired }, .text = "Failed, not run: MCP server docs needs a new sign-in: the saved sign-in expired. The person signs in again with rui mcp sign-in docs (mcp_sign_in_required)." },
    };
    for (rows) |row| {
        const written = try row.not_run.text(std.testing.allocator, "docs");
        defer std.testing.allocator.free(written);
        try std.testing.expectEqualStrings(row.text, written);
    }
}

test "MCP sign-in challenge: a call refused for permission names the command that asks for it" {
    const long: [auth_record.max_scope_bytes]u8 = @splat('s');
    const oversized: [auth_record.max_scope_bytes + 1]u8 = @splat('s');
    const signs_in = "The person signs in again with rui mcp sign-in docs --scope ";
    const unnamed = "It did not name the permission. The person can sign in again with rui mcp sign-in docs";
    const unwritable = "It named a permission that cannot be written as a command. The person can sign in again with rui mcp sign-in docs";
    for ([_]struct { scope: ?[]const u8, want: []const u8 }{
        .{ .scope = "files:write", .want = signs_in ++ "files:write" },
        .{ .scope = "files:write  files:read files:write", .want = signs_in ++ "$'files:write files:read'" },
        .{ .scope = "-x", .want = signs_in ++ "$'-x'" },
        .{ .scope = "$(id);`x`*", .want = signs_in ++ "$'$(id);`x`*'" },
        .{ .scope = "a';rm", .want = signs_in ++ "$'a\\';rm'" },
        .{ .scope = &long, .want = signs_in ++ long },
        .{ .scope = null, .want = unnamed },
        .{ .scope = "", .want = unnamed },
        .{ .scope = "a\nb", .want = unwritable },
        .{ .scope = "a\"b", .want = unwritable },
        .{ .scope = &oversized, .want = unwritable },
    }) |case| {
        var buffer: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        _ = try renderText(&out, .{ .server_name = "docs", .ended = .{ .outcome = .{ .refused = .{ .status = 403, .body = "no" } } }, .missing = .of(case.scope) });
        var want: [4096]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "MCP server docs refused this for lack of permission (mcp_sign_in_required). {s}\nThe MCP server answered HTTP 403: no", .{case.want}), out.buffered());
    }
}

test "MCP sign-in challenge: the CLI parses the command for a server named like an option" {
    const gpa = std.testing.allocator;
    for ([_]?[]const u8{ "files:write", null }) |scope| {
        var buffer: [512]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        _ = try renderText(&out, .{ .server_name = "-docs", .ended = .{ .outcome = .{ .refused = .{ .status = 403, .body = "no" } } }, .missing = .of(scope) });
        const refused = try (NotRun{ .sign_in = .refused }).text(gpa, "-docs");
        defer gpa.free(refused);
        for ([_]struct { []const u8, []const u8, ?[]const u8 }{
            .{ out.buffered(), "\n", scope },
            .{ refused, " (mcp_", null },
        }) |case| {
            const start = (std.mem.indexOf(u8, case[0], "rui mcp sign-in ") orelse return error.NoCommand) + "rui mcp sign-in ".len;
            const end = std.mem.indexOfPos(u8, case[0], start, case[1]).?;
            var words = std.mem.tokenizeScalar(u8, case[0][start..end], ' ');
            var args: [8][]const u8 = undefined;
            var count: usize = 0;
            while (words.next()) |word| : (count += 1) args[count] = word;
            var memory: [1024]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&memory);
            var problem: @import("../cli_grammar.zig").Refusal = undefined;
            const parsed = try @import("../cli_args.zig").Command.mcp_sign_in.definition().parse(args[0..count], fixed.allocator(), &problem);
            try std.testing.expectEqualStrings("-docs", parsed.positional.?);
            if (case[2]) |want| try std.testing.expectEqualStrings(want, parsed.get("scope").?) else try std.testing.expectEqual(null, parsed.get("scope"));
        }
    }
}

test "result_text classification covers every ending and certainty boundary" {
    const Case = struct { ending: Ending, code: Code, contains: []const u8 };
    const cases = [_]Case{
        .{ .ending = .{ .truncated = .{ .bytes = "part", .id = 7, .status = 403, .extent = .cut, .interruption = error.ProtocolError } }, .code = .failed, .contains = "(ProtocolError). The retained prefix follows.\npart" },
        .{ .ending = .{ .not_sent = error.ConnectFailed }, .code = .spawn_failed, .contains = "Failed, not run" },
        .{ .ending = .{ .lost = error.NoAnswer }, .code = .indeterminate, .contains = "not retried" },
        .{ .ending = .{ .lost = error.TruncatedResponse }, .code = .indeterminate, .contains = "Outcome unknown" },
        .{ .ending = .{ .timed_out = .{ .after_ms = 1500, .sent = false } }, .code = .spawn_failed, .contains = "1.5 s" },
        .{ .ending = .{ .timed_out = .{ .after_ms = 600_000, .sent = true } }, .code = .indeterminate, .contains = "600 s" },
        .{ .ending = .{ .outcome = .{ .server_error = .{ .code = -32602, .message = "bad\\nargument", .data = "{\"field\":1}" } } }, .code = .failed, .contains = "bad\nargument\n{\"field\":1}" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 400, .body = "bad request" } } }, .code = .failed, .contains = "The MCP server answered HTTP 400" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 403, .body = "refused" } } }, .code = .failed, .contains = "HTTP 403" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 429, .body = "slow down" } } }, .code = .failed, .contains = "HTTP 429" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 499, .body = "refused" } } }, .code = .failed, .contains = "HTTP 499" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 500, .body = "internal" } } }, .code = .indeterminate, .contains = "not retried" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 502, .body = "gateway" } } }, .code = .indeterminate, .contains = "Outcome unknown" },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 599, .body = "lost" } } }, .code = .indeterminate, .contains = "HTTP 599" },
        .{ .ending = .{ .outcome = .{ .result = .{ .is_error = false, .content = "[]", .structured = null } } }, .code = .succeeded, .contains = "(no output)" },
        .{ .ending = .{ .outcome = .{ .result = .{ .is_error = true, .content = "[]", .structured = null } } }, .code = .failed, .contains = "tool reported an error" },
        .{ .ending = .{ .outcome = .{ .task = .{ .id = "t", .status = .working, .ttl_ms = null, .poll_interval_ms = null } } }, .code = .indeterminate, .contains = "kept this call as a task that Rui did not follow" },
        .{ .ending = .{ .outcome = .{ .task = .{ .id = "t", .status = .cancelled, .ttl_ms = null, .poll_interval_ms = null } } }, .code = .cancelled, .contains = "MCP server test cancelled the task" },
        .{ .ending = .{ .outcome = .{ .task_lost = .{ .rpc_error = .{ .code = -32602, .message = "unknown\\ntask", .data = null } } } }, .code = .indeterminate, .contains = "no longer reports the task running this call (error -32602: unknown\ntask)" },
        .{ .ending = .{ .outcome = .{ .task_lost = .{ .oversized = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"complete\",", .id = 7, .extent = .cut } } } }, .code = .indeterminate, .contains = "too large to keep whole. The retained prefix follows.\n{\"jsonrpc\"" },
        .{ .ending = .{ .outcome = .{ .task_lost = .{ .unreadable = .{ .status = 404, .body = "gone" } } } }, .code = .indeterminate, .contains = "answered HTTP 404 without the state of the task" },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectEqual(case.code, classify(case.ending));
        try std.testing.expectEqual(case.code, try renderText(&out, .{ .server_name = "test", .ended = case.ending }));
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), case.contains) != null);
    }
    const PrefixCase = struct { prefix: []const u8, code: Code };
    const envelope = "{\"jsonrpc\":\"2.0\",\"id\":7,";
    const prefixes = [_]PrefixCase{
        .{ .prefix = envelope ++ "\"result\":{\"isError\":false,\"content\":[],\"resultType\":\"input_required\",\"padding\":\"", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":[{\"resultType\":\"input_required\",\"isError\":true}", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":false,\"content\":[", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":[],\"resultType\":\"input_required\",\"padding\":\"", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"input_required\",\"isError\":false,\"content\":[", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":\"", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":true,\"content\":[", .code = .failed },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"isError\":false,\"content\":[", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"content\":[],\"isError\":true", .code = .failed },
        .{ .prefix = envelope ++ "\"result\":{\"resultType\":\"complete\",\"content\":[],\"isError\":false", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"content\":[]},\"padding\":\"", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"content\":[", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":tru", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":null,\"content\":[", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"content\":[{\"isError\":true}],", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":trueX", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"is\\u0045rror\":true},\"padding\":\"", .code = .failed },
        .{ .prefix = envelope ++ "\"error\":{\"code\":-32602,\"message\":\"bad\",\"data\":", .code = .failed },
        .{ .prefix = envelope ++ "\"error\":{\"code\":-32602,\"message\":\"bad", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"error\":{\"code\":1.5,\"message\":\"bad\",\"data\":", .code = .indeterminate },
        .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"bad\",", .code = .failed },
        .{ .prefix = "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"isError\":true,", .code = .indeterminate },
        .{ .prefix = "{\"result\":{\"isError\":false,", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":false},\"error\":{", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"result\":{\"content\":[]},\"other\":{\"isError\":true,", .code = .succeeded },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":true,\"content\":[]}}", .code = .failed },
        .{ .prefix = envelope ++ "\"result\":{\"isError\":false,\"isError\":true},\"padding\":\"", .code = .succeeded },
        .{ .prefix = envelope ++ "\"id\":7,\"result\":{\"isError\":true},\"padding\":\"", .code = .failed },
        .{ .prefix = envelope ++ "\"method\":\"unexpected\",\"result\":{\"isError\":true,", .code = .indeterminate },
        .{ .prefix = envelope ++ "\"error\":{\"code\":null,\"code\":-32602,\"message\":\"bad\",", .code = .indeterminate },
    };
    for (prefixes) |case| {
        const ending: Ending = .{ .oversized = .{ .bytes = case.prefix, .id = 7, .extent = .cut } };
        var buffer: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try std.testing.expectEqual(case.code, classify(ending));
        try std.testing.expectEqual(case.code, try renderText(&out, .{ .server_name = "test", .ended = ending }));
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "could not keep the complete answer") != null);
        try std.testing.expect(std.mem.endsWith(u8, out.buffered(), case.prefix));
        if (case.code == .indeterminate) try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "not retried") != null);
    }
    const AnswerCase = struct { payload: []const u8, code: reply.Code };
    const answers = [_]AnswerCase{
        .{ .payload = "\"result\":{}", .code = .succeeded },
        .{ .payload = "\"result\":{\"resultType\":\"complete\",\"content\":[],\"isError\":false}", .code = .succeeded },
        .{ .payload = "\"result\":{\"resultType\":\"complete\",\"content\":[],\"isError\":true}", .code = .failed },
        .{ .payload = "\"result\":{\"resultType\":\"input_required\",\"content\":[],\"isError\":false}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"resultType\":\"later\",\"isError\":true}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"resultType\":7}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":\"text\",\"isError\":false}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":{},\"isError\":true}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":null}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":false}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":42}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}", .code = .succeeded },
        .{ .payload = "\"result\":{\"isError\":true}", .code = .failed },
        .{ .payload = "\"result\":{\"isError\":null}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"isError\":1}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"isError\":\"false\"}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"content\":[],\"structuredContent\":{\"x\":1}}", .code = .succeeded },
        .{ .payload = "\"result\":[]", .code = .indeterminate },
        .{ .payload = "\"error\":{\"code\":-32602,\"message\":\"bad\",\"data\":{}}", .code = .failed },
        .{ .payload = "\"error\":{\"code\":1.5,\"message\":\"bad\"}", .code = .indeterminate },
        .{ .payload = "\"error\":{\"code\":1,\"message\":7}", .code = .indeterminate },
        .{ .payload = "\"error\":{\"code\":1}", .code = .indeterminate },
        .{ .payload = "\"result\":{},\"error\":{\"code\":1,\"message\":\"bad\"}", .code = .indeterminate },
        .{ .payload = "\"method\":\"unexpected\",\"result\":{}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"isError\":false,\"isError\":true}", .code = .succeeded },
        .{ .payload = "\"result\":{\"isError\":true,\"isError\":false}", .code = .failed },
        .{ .payload = "\"result\":{\"resultType\":\"input_required\",\"resultType\":\"complete\"}", .code = .indeterminate },
        .{ .payload = "\"result\":{\"is\\u0045rror\":true}", .code = .failed },
    };
    for (answers) |case| {
        for ([_]u16{ 200, 400, 401, 403, 429, 499, 500, 502, 599 }) |status| {
            for ([_]bool{ false, true }) |is_json| {
                for ([_]bool{ false, true }) |matches| {
                    for ([_]reply.Extent{ .complete, .cut }) |extent| {
                        var bytes: [1024]u8 = undefined;
                        const body = try std.fmt.bufPrint(&bytes, "{{\"jsonrpc\":\"2.0\",\"id\":{d},{s},\"padding\":\"{s}", .{ @as(u64, if (matches) 7 else 8), case.payload, if (extent == .complete) "\"}" else "" });
                        const answer: reply.Answer = .{ .bytes = body, .id = 7, .status = status, .format = if (is_json) .json else null, .extent = extent };
                        const fallback: reply.Code = if (status >= 400 and status < 500) .failed else .indeterminate;
                        const expected: reply.Code = switch (status) {
                            401, 403 => .failed,
                            else => if (is_json and matches and case.code != .indeterminate) case.code else fallback,
                        };
                        errdefer std.debug.print("reply parity: HTTP {d}, json={}, matching={}, {s}, {s}\n", .{ status, is_json, matches, @tagName(extent), case.payload });
                        try std.testing.expectEqual(expected, reply.judgeCall(answer));
                        if (extent == .complete) {
                            try std.testing.expectEqual(answerCode(expected), classify(.{ .outcome = reply.readCallAnswer(answer) }));
                        } else {
                            try std.testing.expectEqual(answerCode(expected), classify(.{ .oversized = answer }));
                        }
                    }
                }
            }
        }
    }
}

test "MCP Result renders structured JSON once alongside ordered content blocks" {
    const TestSink = struct {
        out: *std.Io.Writer,
        pub fn image(self: *@This(), value: result_parts.Image, _: []const u8, last: bool) !void {
            try self.out.print("<{s}image:{s}:{s}>", .{ if (last) "last " else "", value.mime, value.data });
        }
        pub fn badImage(self: *@This(), reason: []const u8, _: []const u8) !void {
            try self.out.print("<bad:{s}>", .{reason});
        }
    };
    const summary =
        \\{"type":"text","text":"Found 2 users"}
    ;
    const users =
        \\[{"id":1},{"id":2}]
    ;
    const picture =
        \\{"type":"image","data":"YQ==","mimeType":"image/png"}
    ;
    const copy =
        \\{"type":"text","text":"{\"x\":1}"}
    ;
    const spaced =
        \\{"type":"text","text":"A"},{"type":"text","text":""},{"type":"text","text":"7"}
    ;
    const cases = [_]struct { content: []const u8, structured: ?[]const u8, code: Code = .succeeded, expected: []const u8 }{
        .{ .content = "[" ++ summary ++ "]", .structured = users, .expected = "Found 2 users\n" ++ users },
        .{ .content = "[" ++ summary ++ "]", .structured = null, .expected = "Found 2 users" },
        .{ .content = "[]", .structured = users, .expected = users },
        .{ .content = "[{\"type\":\"text\",\"text\":\"\"}]", .structured = "null", .expected = "null" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"true\"}]", .structured = "false", .expected = "true\nfalse" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"7\"}]", .structured = "7", .expected = "7" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"7\"}]", .structured = "72", .expected = "7\n72" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"7\"}]", .structured = "\"7\"", .expected = "7\n\"7\"" },
        .{ .content = "[" ++ copy ++ "," ++ summary ++ "]", .structured = "{\"x\":1}", .expected = "{\"x\":1}\nFound 2 users" },
        .{ .content = "[" ++ copy ++ "]", .structured = "{\"x\":2}", .code = .failed, .expected = "The tool reported an error:\n{\"x\":1}\n{\"x\":2}" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"{\\n  \\\"x\\\": [1, \\\"a b\\\"]\\n}\"}]", .structured = "{\"x\":[1,\"a b\"]}", .expected = "{\n  \"x\": [1, \"a b\"]\n}" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"[\\\"ab\\\"]\"}]", .structured = "[ \"a b\" ]", .expected = "[\"ab\"]\n[ \"a b\" ]" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"{\\\"caf\\\\u00e9\\\":\\\"a\\\\/\\\\\\\"b\\\"}\"}]", .structured = "{\"café\":\"a/\\u0022b\"}", .expected = "{\"caf\\u00e9\":\"a\\/\\\"b\"}" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"[\\\"a,b\\\"]\"}]", .structured = "[\"a\",\"b\"]", .expected = "[\"a,b\"]\n[\"a\",\"b\"]" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"[\\\"a\"}]", .structured = "[\"a\"]", .expected = "[\"a\n[\"a\"]" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"7 2\"}]", .structured = "72", .expected = "7 2\n72" },
        .{ .content = "[" ++ spaced ++ "]", .structured = null, .expected = "A\n\n7" },
        .{ .content = "[" ++ spaced ++ "]", .structured = "7", .expected = "A\n\n7" },
        .{ .content = "[" ++ spaced ++ "]", .structured = "8", .expected = "A\n\n7\n8" },
        .{ .content = "[" ++ summary ++ "," ++ picture ++ ",{\"type\":\"text\",\"text\":\"\"}]", .structured = users, .expected = "Found 2 users<image:image/png:YQ==>" ++ users },
        .{ .content = "[" ++ picture ++ "," ++ summary ++ "]", .structured = users, .expected = "<image:image/png:YQ==>Found 2 users\n" ++ users },
        .{ .content = "[{\"type\":\"text\",\"text\":\"1.0\"}]", .structured = "1", .expected = "1.0\n1" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"1e0\"}]", .structured = "1", .expected = "1e0\n1" },
        .{ .content = "[{\"type\":\"text\",\"text\":\"{\\\"b\\\":2,\\\"a\\\":1}\"}]", .structured = "{\"a\":1,\"b\":2}", .expected = "{\"b\":2,\"a\":1}\n{\"a\":1,\"b\":2}" },
        .{ .content = "[" ++ picture ++ "]", .structured = users, .expected = "<image:image/png:YQ==>" ++ users },
        .{ .content = "[{\"type\":\"text\",\"text\":\"7\"}," ++ picture ++ "]", .structured = "7", .expected = "7<last image:image/png:YQ==>" },
        .{
            .content = "[{\"type\":\"text\",\"text\":\"a\\nb\"}," ++ picture ++ ", {\"type\":\"image\",\"data\":\"Yg==\",\"mimeType\":\"image/jpeg\"},{\"type\":\"image\",\"data\":\"secret\"},{\"type\":\"text\",\"text\":\"end\"},{\"type\":\"audio\"}]",
            .structured = null,
            .code = .failed,
            .expected = "The tool reported an error:\na\nb<image:image/png:YQ==><image:image/jpeg:Yg==><bad:missing image MIME type>\nend\n{\"type\":\"audio\"}",
        },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        var sink: TestSink = .{ .out = &out };
        const result: reply.CallResult = .{ .content = case.content, .structured = case.structured, .is_error = case.code == .failed };
        try std.testing.expectEqual(case.code, try render(&sink, .{ .server_name = "test", .ended = .{ .outcome = .{ .result = result } } }));
        try std.testing.expectEqualStrings(case.expected, out.buffered());
    }
}

test "result_text sink propagates image callback errors" {
    const TestSink = struct {
        out: *std.Io.Writer,
        pub fn image(_: *@This(), _: result_parts.Image, _: []const u8, _: bool) !void {
            return error.ImageRejected;
        }
        pub fn badImage(_: *@This(), _: []const u8, _: []const u8) !void {
            return error.BadImageRejected;
        }
    };
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var sink: TestSink = .{ .out = &out };
    for ([_]struct { content: []const u8, err: anyerror }{
        .{ .content = "[{\"type\":\"image\",\"data\":\"YQ==\",\"mimeType\":\"image/png\"}]", .err = error.ImageRejected },
        .{ .content = "[{\"type\":\"image\"}]", .err = error.BadImageRejected },
    }) |case| {
        try std.testing.expectError(case.err, render(&sink, .{ .server_name = "test", .ended = .{ .outcome = .{ .result = .{ .content = case.content, .is_error = false, .structured = null } } } }));
    }
}

test "MCP image lookahead counts only emitted trailing content" {
    const cases = [_]struct { content: []const u8, following: bool }{
        .{ .content = "[]", .following = false },
        .{ .content = "[{\"type\":\"text\",\"text\":\"\"}]", .following = false },
        .{ .content = "[{\"type\":\"text\",\"text\":\"\"},{\"type\":\"text\",\"text\":\"\"}]", .following = true },
        .{ .content = "[{\"type\":\"text\",\"text\":\"x\"}]", .following = true },
        .{ .content = "[{\"type\":\"image\"}]", .following = true },
        .{ .content = "[{\"type\":\"audio\"}]", .following = true },
        .{ .content = "[{\"type\":\"image\",\"data\":\"\",\"mimeType\":\"image/png\"}]", .following = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.following, hasFollowingOutput(document.Items.init(case.content)));
}
