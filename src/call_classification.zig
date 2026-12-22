const std = @import("std");
const core_tools = @import("message_agent_arguments.zig");
const Bounded = @import("bounded.zig").Bounded;
const saved_label = @import("saved_label.zig");
const session_id = @import("session_id.zig");
const tool_presentation = @import("tool_presentation.zig");
const tool_proposal = @import("tool_proposal.zig");
const utf8_validation = @import("utf8_validation.zig");
const records = @import("tool_record.zig");
const tool_line = @import("tool_line.zig");
const Record = records.Record;
const Tool = records.Tool;
const Offered = records.Offered;
const Description = records.Description;
const max_name_bytes = records.max_name_bytes;
const record = records.record;
const bash_record = records.bash_record;
const start_agent_record = records.start_agent_record;

pub const max_bash_description_bytes = 100;

comptime {
    const Reported = @import("built_in_tool.zig").ReportedBuiltIn;
    for (@typeInfo(Reported).@"enum".field_names) |name| {
        if (!@hasField(tool_line.Call, name)) @compileError("tool_line.Call has no words for tool " ++ name);
    }
    for (@typeInfo(tool_line.Call).@"union".field_names) |name| {
        if (!@hasField(Reported, name)) @compileError("tool_line.Call names " ++ name ++ ", which is not a tool");
    }
}

pub const BashArguments = struct {
    timeout_ms: ?u64 = null,
    description: Bounded(max_bash_description_bytes) = .{},
    stdin_present: bool = false,
};

pub const CallFacts = struct {
    tool: ?Record,
    bash: ?BashCheck,
    message_agent: ?core_tools.MessageAgentCheck = null,
    removed: bool = false,
    invalid_json_arguments: bool = false,
    cut_off: bool = false,
    read_image: ?bool = null,
    github_pr_watch: ?bool = null,
    timer: ?bool = null,
    find_tools: bool = false,
    skill: bool = false,
    read_transcript: bool = false,
    transcript_id: ?Bounded(session_id.bytes) = null,

    pub fn bashArguments(self: *const CallFacts) ?*const BashArguments {
        const check = if (self.bash) |*bash| bash else return null;
        return switch (check.*) {
            .accepted => |*accepted| accepted,
            .rejected => null,
        };
    }

    pub fn messageAgentArguments(self: *const CallFacts) ?*const core_tools.MessageAgentArguments {
        const check = if (self.message_agent) |*value| value else return null;
        return switch (check.*) {
            .accepted => |*accepted| accepted,
            .rejected => null,
        };
    }

    pub fn label(self: *const CallFacts) ?[]const u8 {
        if (self.tool) |tool| {
            if (tool.owner == .rui and std.mem.eql(u8, tool.name, @tagName(Tool.search_sessions))) return "Search sessions";
        }
        const arguments = self.bashArguments() orelse return null;
        if (arguments.description.len == 0) return null;
        return arguments.description.slice();
    }

    pub const LineSource = union(enum) {
        text: []const u8,
        description: []const u8,
        none,
    };

    pub fn lineSource(self: *const CallFacts) LineSource {
        if (self.tool) |*tool| {
            const runner = records.runnerOf(tool);
            if (runner == .imported) return .{ .text = tool.name };
            if (runner.takesForeignArguments()) return if (self.invalid_json_arguments) .{ .text = tool.name } else .{ .description = tool.name };
        }
        const text = self.label() orelse return .none;
        return .{ .text = text };
    }

    pub fn subject(self: *const CallFacts) ?[]const u8 {
        if (self.messageAgentArguments()) |arguments| return arguments.id.slice();
        if (self.read_transcript) if (self.transcript_id) |*id| return id.slice();
        return null;
    }
};

pub const BashProblem = enum {
    malformed_json,
    unknown_field,
    duplicate_field,
    missing_cmd,
    cmd_invalid,
    stdin_invalid,
    timeout_invalid,

    pub fn text(self: BashProblem) []const u8 {
        return switch (self) {
            .malformed_json => "the arguments are not one well-formed JSON object",
            .unknown_field => "only cmd, description, stdin and timeout_ms are accepted",
            .duplicate_field => "a field appears more than once",
            .missing_cmd => "cmd is required",
            .cmd_invalid => "cmd must be a string of UTF-8 text with no NUL characters",
            .stdin_invalid => "stdin must be a string of UTF-8 text",
            .timeout_invalid => std.fmt.comptimePrint("timeout_ms must be an integer from 1 to {d}", .{std.math.maxInt(i64)}),
        };
    }
};

pub fn inspectCall(name_source: anytype, name_length: u64, arguments: anytype, offered: *const Offered) !CallFacts {
    var name: [max_name_bytes]u8 = undefined;
    var length: usize = 0;
    if (name_length <= name.len) {
        while (length < name_length) : (length += 1) name[length] = (try name_source.next()) orelse break;
    }
    const complete = name_length <= name.len and length == name_length and try name_source.next() == null;
    const named = complete and std.mem.eql(u8, name[0..length], bash_record.name);
    const core = if (complete) records.coreTool(name[0..length]) else null;
    const finding = core == .find_tools;
    const skill = core == .skill;
    const transcript = core == .read_transcript;
    const messaging = core == .message_agent;
    const provider = if (complete) if (records.builtIn(name[0..length])) |builtin| record(builtin).owner == .provider else false else false;
    const tool = if (complete) offered.function(name[0..length]) else null;
    const removed = tool == null and complete and !provider and offered.wasWithdrawn(name[0..length]);
    var discard: Discard = .{};
    const runner = if (tool) |*selected| records.runnerOf(selected) else null;
    return .{
        .tool = tool,
        .bash = if (named and (runner == null or runner == .bash)) try checkBashArguments(arguments) else null,
        .message_agent = if (messaging and (runner == null or runner == .core)) try core_tools.checkMessageAgent(arguments, &discard) else null,
        .removed = removed,
        .read_image = if (runner == .read_image) try @import("read_image_arguments.zig").valid(arguments) else null,
        .github_pr_watch = if (runner == .github_pr_watch) try @import("github_arguments.zig").validSource(arguments) else null,
        .timer = if (runner == .timer) try @import("timer_arguments.zig").valid(arguments) else null,
        .invalid_json_arguments = if (runner != null and runner.?.takesForeignArguments()) !try checkJsonObjectArguments(arguments) else false,
        .read_transcript = transcript and (runner == null or runner == .core),
        .transcript_id = if (transcript and (runner == null or runner == .core)) try transcriptDescriptionId(arguments) else null,
        .find_tools = finding and (runner == null or runner == .core),
        .skill = skill and (runner == null or runner == .core),
    };
}

pub fn checkJsonObjectArguments(source: anytype) !bool {
    const Json = @import("codecs/json.zig");
    const Ignore = struct {
        pub fn key(_: @This(), _: *Json.Reader, _: u8) void {}
        pub fn begin(_: @This(), _: *Json.Reader, _: Json.Kind, _: u8) void {}
        pub fn end(_: @This(), _: *Json.Reader, _: Json.Kind, _: u8) void {}
    };
    const Source = struct {
        inner: @TypeOf(source),
        pub fn peek(self: *@This()) !?u8 {
            return self.inner.peek();
        }
        pub fn take(self: *@This()) !u8 {
            return self.inner.take();
        }
    };
    var input: Source = .{ .inner = source };
    var reader: Json.Reader = undefined;
    reader.readSource(&input, Ignore{}) catch |err| {
        if (isBashDescriptorError(err)) return false;
        inline for (@typeInfo(Json.Error).error_set.error_names.?) |each| {
            if (err == @field(anyerror, each)) return false;
        }
        return err;
    };
    return true;
}

noinline fn transcriptDescriptionId(source: anytype) !?Bounded(session_id.bytes) {
    var memory: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var scanner = std.json.Scanner.initStreaming(fixed.allocator());
    defer scanner.deinit();
    var chunk: [256]u8 = undefined;
    var ended = false;
    var depth: usize = 0;
    var key = true;
    var is_id = false;
    var text: Bounded(session_id.bytes) = .{};
    var fits = true;
    var id: ?Bounded(session_id.bytes) = null;
    while (true) {
        var token = scanner.next() catch |err| switch (err) {
            error.BufferUnderrun => {
                if (ended) return null;
                var length: usize = 0;
                while (length < chunk.len and try source.peek() != null) : (length += 1) chunk[length] = try source.take();
                if (length == 0) {
                    ended = true;
                    scanner.endInput();
                } else scanner.feedInput(chunk[0..length]);
                continue;
            },
            error.SyntaxError, error.UnexpectedEndOfInput, error.OutOfMemory => return null,
        };
        const piece: ?[]const u8 = switch (token) {
            .partial_string, .string => |bytes| bytes,
            .partial_string_escaped_1 => |*bytes| bytes,
            .partial_string_escaped_2 => |*bytes| bytes,
            .partial_string_escaped_3 => |*bytes| bytes,
            .partial_string_escaped_4 => |*bytes| bytes,
            else => null,
        };
        if (piece) |bytes| {
            if (depth == 1) {
                if (text.len + bytes.len > text.bytes.len) fits = false else {
                    @memcpy(text.bytes[text.len..][0..bytes.len], bytes);
                    text.len += bytes.len;
                }
                if (token == .string) {
                    if (key) {
                        is_id = fits and text.eql("id");
                    } else if (is_id) {
                        id = if (fits and session_id.valid(text.slice())) text else null;
                    }
                    key = !key;
                    text = .{};
                    fits = true;
                }
            }
            continue;
        }
        switch (token) {
            .object_begin, .array_begin => {
                if (depth == 0 and token != .object_begin) return null;
                if (depth == 1) key = true;
                depth += 1;
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => return id,
            else => if (depth == 1 and !key) {
                if (is_id) id = null;
                key = true;
            },
        }
    }
}

pub const removed_tool_result = "This tool was removed.";

pub fn rejectionResult(code: tool_proposal.Rejection, facts: *const CallFacts, name: anytype, name_length: u64, name_digest: [32]u8, buffer: *[192]u8) ![]const u8 {
    switch (code) {
        .invalid_arguments => {
            if (facts.cut_off) return std.fmt.bufPrint(buffer, "Your reply reached its length limit, so this call to '{s}' was cut off and did not run. Send the content in several smaller calls.", .{facts.tool.?.name});
            if (facts.timer == false) return @import("timer_arguments.zig").invalid_text;
            if (facts.github_pr_watch == false) return "Invalid arguments for tool 'watch_github': provide a supported GitHub.com URL with optional watch settings, or describe alone.";
            if (facts.read_image == false) return "Invalid arguments for tool 'read_image': expected only a nonempty Host-local path string of at most 4096 UTF-8 bytes.";
            if (facts.invalid_json_arguments) return std.fmt.bufPrint(buffer, "Invalid arguments for tool '{s}': the arguments are not one well-formed JSON object.", .{facts.tool.?.name});
            if (facts.message_agent) |check| return switch (check.rejected) {
                inline else => |value| "Invalid arguments for tool 'message_agent': " ++ comptime value.text() ++ ".",
            };
            return switch (facts.bash.?.rejected) {
                inline else => |value| "Invalid arguments for tool 'bash': " ++ comptime value.text() ++ ".",
            };
        },
        .unknown_tool => {
            if (facts.removed) return removed_tool_result;
            var prefix: [32]u8 = undefined;
            var prefix_length: usize = 0;
            while (prefix_length < prefix.len) {
                prefix[prefix_length] = (try name.next()) orelse break;
                prefix_length += 1;
            }
            prefix_length = utf8_validation.validPrefix(prefix[0..prefix_length]).len;
            if (name_length <= prefix.len) return std.fmt.bufPrint(buffer, "Unknown tool: {s}.", .{prefix[0..prefix_length]});
            const digest_hex = std.fmt.bytesToHex(name_digest, .lower);
            return std.fmt.bufPrint(buffer, "Unknown tool: {s}… (name continues; Rui content digest {s}).", .{ prefix[0..prefix_length], &digest_hex });
        },
    }
}

pub fn classifyCall(facts: *const CallFacts) ?tool_proposal.Rejection {
    if (facts.tool == null) return .unknown_tool;
    if (facts.cut_off) return .invalid_arguments;
    if (facts.read_image == false or facts.github_pr_watch == false or facts.timer == false) return .invalid_arguments;
    if (facts.invalid_json_arguments) return .invalid_arguments;
    if (facts.bash) |check| if (check == .rejected) return .invalid_arguments;
    if (facts.message_agent) |check| if (check == .rejected) return .invalid_arguments;
    return null;
}

pub const CallSettlement = union(enum) {
    rejected: tool_proposal.Rejection,
    action: Action,

    pub const Action = struct {
        authorized: bool,
        approval_position: ?u64,
        timeout_ms: ?u64,
        app: bool,
    };

    pub fn of(facts: *const CallFacts, permission_mode: bool, item_position: u64) CallSettlement {
        if (classifyCall(facts)) |code| return .{ .rejected = code };
        const tool = &facts.tool.?;
        const authorized = !records.asksFirst(tool) or permission_mode;
        return .{ .action = .{
            .authorized = authorized,
            .approval_position = if (authorized) null else item_position,
            .timeout_ms = if (facts.bashArguments()) |arguments| arguments.timeout_ms else null,
            .app = tool.owner == .app,
        } };
    }

    pub fn rejection(self: CallSettlement) ?tool_proposal.Rejection {
        return switch (self) {
            .rejected => |code| code,
            .action => null,
        };
    }

    pub fn accepted(self: CallSettlement) ?Action {
        return switch (self) {
            .rejected => null,
            .action => |action| action,
        };
    }
};

pub fn validBashArguments(source: anytype) !bool {
    var discard: Discard = .{};
    return try parseBashArguments(source, &discard, &discard) != null;
}

pub fn inspectBashArguments(source: anytype) !?BashArguments {
    var discard: Discard = .{};
    return parseBashArguments(source, &discard, &discard);
}

pub fn writeBashCommand(source: anytype, writer: anytype) !bool {
    var discard: Discard = .{};
    return try parseBashArguments(source, writer, &discard) != null;
}

pub fn writeBashStdin(source: anytype, writer: anytype) !bool {
    var discard: Discard = .{};
    return try parseBashArguments(source, &discard, writer) != null;
}

pub const BashCheck = union(enum) {
    accepted: BashArguments,
    rejected: BashProblem,
};

pub fn checkBashArguments(source: anytype) !BashCheck {
    var discard: Discard = .{};
    return checkBash(source, &discard, &discard);
}

fn parseBashArguments(source: anytype, writer: anytype, input: anytype) !?BashArguments {
    return switch (try checkBash(source, writer, input)) {
        .accepted => |accepted| accepted,
        .rejected => null,
    };
}

fn checkBash(source: anytype, writer: anytype, input: anytype) !BashCheck {
    var parser: BashParser = .{};
    while (true) {
        const progress = parser.advance(source, writer, input, 4096) catch |err| {
            if (isBashDescriptorError(err)) return .{ .rejected = .malformed_json };
            return err;
        };
        switch (progress) {
            .pending => {},
            .invalid => |problem| return .{ .rejected = problem },
            .complete => |result| return .{ .accepted = result },
        }
    }
}

pub const BashParseProgress = union(enum) {
    pending,
    invalid: BashProblem,
    complete: BashArguments,
};

const SkipStep = enum { inside, ends_before, malformed };

const SkipValue = struct {
    depth: u8 = 0,
    in_string: bool = false,
    escaped: bool = false,
    seen: bool = false,

    fn feed(self: *SkipValue, byte: u8) SkipStep {
        if (self.in_string) {
            if (self.escaped) {
                self.escaped = false;
            } else if (byte == '\\') {
                self.escaped = true;
            } else if (byte == '"') {
                self.in_string = false;
            }
            return .inside;
        }
        switch (byte) {
            '"' => self.in_string = true,
            '{', '[' => self.depth = std.math.add(u8, self.depth, 1) catch return .malformed,
            ']' => {
                if (self.depth == 0) return .malformed;
                self.depth -= 1;
            },
            '}' => {
                if (self.depth == 0) return if (self.seen) .ends_before else .malformed;
                self.depth -= 1;
            },
            ',' => if (self.depth == 0) return if (self.seen) .ends_before else .malformed,
            ' ', '\t', '\n', '\r' => return .inside,
            else => {},
        }
        self.seen = true;
        return .inside;
    }
};

const StringDecoder = struct {
    const Phase = enum { plain, escape, unicode, surrogate_backslash, surrogate_u, low_unicode };
    const Policy = struct { lenient: bool, allow_nul: bool };

    const Decoded = struct {
        buffer: [7]u8 = undefined,
        len: u3 = 0,

        fn of(bytes: []const u8) Decoded {
            var decoded: Decoded = .{};
            decoded.append(bytes);
            return decoded;
        }

        fn append(self: *Decoded, bytes: []const u8) void {
            @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
            self.len += @as(u3, @intCast(bytes.len));
        }

        fn slice(self: *const Decoded) []const u8 {
            return self.buffer[0..self.len];
        }
    };

    const Out = union(enum) { none, bytes: Decoded, end, malformed, invalid };
    const Step = struct { taken: bool = true, out: Out = .none };

    phase: Phase = .plain,
    value: u21 = 0,
    digits: u3 = 0,
    high: u21 = 0,

    fn step(self: *StringDecoder, byte: u8, policy: Policy) Step {
        switch (self.phase) {
            .plain => {
                if (byte == '"') return .{ .out = .end };
                if (byte < 0x20) return .{ .out = .malformed };
                if (byte == '\\') {
                    self.phase = .escape;
                    return .{};
                }
                return .{ .out = .{ .bytes = Decoded.of(&.{byte}) } };
            },
            .escape => {
                const decoded: u8 = switch (byte) {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => 8,
                    'f' => 12,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'u' => {
                        self.value = 0;
                        self.digits = 0;
                        self.phase = .unicode;
                        return .{};
                    },
                    else => return .{ .out = .malformed },
                };
                self.phase = .plain;
                return .{ .out = .{ .bytes = Decoded.of(&.{decoded}) } };
            },
            .unicode => {
                const digit = std.fmt.charToDigit(byte, 16) catch return .{ .out = .malformed };
                self.value = self.value * 16 + digit;
                self.digits += 1;
                if (self.digits != 4) return .{};
                const settled = finish(self.value, policy);
                self.phase = settled.phase;
                if (settled.phase == .surrogate_backslash) self.high = self.value;
                return .{ .out = settled.out };
            },
            .surrogate_backslash => {
                if (byte == '\\') {
                    self.phase = .surrogate_u;
                    return .{};
                }
                if (!policy.lenient) return .{ .out = .invalid };
                self.phase = .plain;
                return .{ .taken = false, .out = .{ .bytes = Decoded.of(replacement) } };
            },
            .surrogate_u => {
                if (byte == 'u') {
                    self.value = 0;
                    self.digits = 0;
                    self.phase = .low_unicode;
                    return .{};
                }
                if (policy.lenient) {
                    self.phase = .escape;
                    return .{ .taken = false, .out = .{ .bytes = Decoded.of(replacement) } };
                }
                if (std.mem.indexOfScalar(u8, "\"\\/bfnrt", byte) != null) return .{ .out = .invalid };
                return .{ .out = .malformed };
            },
            .low_unicode => {
                const digit = std.fmt.charToDigit(byte, 16) catch return .{ .out = .malformed };
                self.value = self.value * 16 + digit;
                self.digits += 1;
                if (self.digits != 4) return .{};
                if (self.value >= 0xdc00 and self.value <= 0xdfff) {
                    const scalar = 0x10000 + ((self.high - 0xd800) << 10) + (self.value - 0xdc00);
                    self.phase = .plain;
                    const bytes = scalarBytes(scalar) orelse return .{ .out = .invalid };
                    return .{ .out = .{ .bytes = bytes } };
                }
                if (!policy.lenient) return .{ .out = .invalid };
                var decoded = Decoded.of(replacement);
                const settled = finish(self.value, policy);
                self.phase = settled.phase;
                if (settled.phase == .surrogate_backslash) self.high = self.value;
                switch (settled.out) {
                    .none => return .{ .out = .{ .bytes = decoded } },
                    .bytes => |more| {
                        decoded.append(more.slice());
                        return .{ .out = .{ .bytes = decoded } };
                    },
                    .end, .malformed, .invalid => return .{ .out = settled.out },
                }
            },
        }
    }

    const Settled = struct { phase: Phase, out: Out };

    fn finish(value: u21, policy: Policy) Settled {
        if (value >= 0xd800 and value <= 0xdbff) return .{ .phase = .surrogate_backslash, .out = .none };
        if (value >= 0xdc00 and value <= 0xdfff) {
            if (!policy.lenient) return .{ .phase = .plain, .out = .invalid };
            return .{ .phase = .plain, .out = .{ .bytes = Decoded.of(replacement) } };
        }
        if (value == 0 and !policy.allow_nul) return .{ .phase = .plain, .out = .invalid };
        const bytes = scalarBytes(value) orelse return .{ .phase = .plain, .out = .invalid };
        return .{ .phase = .plain, .out = .{ .bytes = bytes } };
    }

    fn scalarBytes(scalar: u21) ?Decoded {
        var encoded: [4]u8 = undefined;
        const count = std.unicode.utf8Encode(scalar, &encoded) catch return null;
        return Decoded.of(encoded[0..count]);
    }
};

pub const BashParser = struct {
    const Phase = enum {
        object_start,
        key_start,
        string,
        colon,
        value_start,
        skip_value,
        timeout_digits,
        null_literal,
        after_value,
        after_object,
    };
    const StringTarget = enum { key, command, description, stdin };
    const Field = enum { command, timeout, description, stdin };
    const Consumed = union(enum) { taken, untaken, invalid: BashProblem };

    phase: Phase = .object_start,
    string_target: StringTarget = .key,
    value_target: Field = .command,
    seen: std.EnumSet(Field) = .{},
    decoder: StringDecoder = .{},
    skip: SkipValue = .{},
    key: Bounded(16) = .{},
    result: BashArguments = .{},
    description_text: [saved_label.max_bytes]u8 = undefined,
    description_len: usize = 0,
    description_cut: bool = false,
    timeout_value: u64 = 0,
    null_index: u3 = 0,
    stdin_utf8: utf8_validation.State = .{},

    pub fn advance(self: *BashParser, source: anytype, writer: anytype, input: anytype, maximum_bytes: usize) !BashParseProgress {
        std.debug.assert(maximum_bytes != 0);
        var consumed: usize = 0;
        while (consumed < maximum_bytes) {
            const next = try source.peek() orelse return self.finishAtEof();
            switch (try self.consume(next, writer, input)) {
                .taken => {
                    _ = try source.take();
                    consumed += 1;
                },
                .untaken => {},
                .invalid => |problem| return .{ .invalid = problem },
            }
        }
        return .pending;
    }

    fn consume(self: *BashParser, byte: u8, writer: anytype, input: anytype) !Consumed {
        switch (self.phase) {
            .object_start => {
                if (isSpace(byte)) return .taken;
                if (byte != '{') return .{ .invalid = .malformed_json };
                self.phase = .key_start;
            },
            .key_start => {
                if (isSpace(byte)) return .taken;
                if (byte != '"') return .{ .invalid = .malformed_json };
                self.key.len = 0;
                self.string_target = .key;
                self.decoder = .{};
                self.phase = .string;
            },
            .string => {
                const step = self.decoder.step(byte, policyFor(self.string_target));
                switch (step.out) {
                    .none => {},
                    .bytes => |decoded| self.emitString(writer, input, decoded.slice()) catch |err| return self.emitFailure(err),
                    .end => switch (self.string_target) {
                        .key => {
                            self.value_target = if (self.key.eql("cmd"))
                                .command
                            else if (self.key.eql("timeout_ms"))
                                .timeout
                            else if (self.key.eql("description"))
                                .description
                            else if (self.key.eql("stdin"))
                                .stdin
                            else
                                return .{ .invalid = .unknown_field };
                            self.phase = .colon;
                        },
                        .command => self.phase = .after_value,
                        .stdin => {
                            if (!self.stdin_utf8.complete()) return .{ .invalid = .stdin_invalid };
                            self.result.stdin_present = true;
                            self.phase = .after_value;
                        },
                        .description => {
                            self.finishDescription();
                            self.phase = .after_value;
                        },
                    },
                    .malformed => return .{ .invalid = .malformed_json },
                    .invalid => return .{ .invalid = self.stringProblem() },
                }
                return if (step.taken) .taken else .untaken;
            },
            .colon => {
                if (isSpace(byte)) return .taken;
                if (byte != ':') return .{ .invalid = .malformed_json };
                self.phase = .value_start;
            },
            .value_start => {
                if (isSpace(byte)) return .taken;
                const field = self.value_target;
                if (self.seen.contains(field)) return .{ .invalid = .duplicate_field };
                self.seen.insert(field);
                switch (field) {
                    .command => {
                        if (byte != '"') return .{ .invalid = .cmd_invalid };
                        self.string_target = .command;
                        self.decoder = .{};
                        self.phase = .string;
                    },
                    .description => {
                        if (byte == '"') {
                            self.string_target = .description;
                            self.decoder = .{};
                            self.phase = .string;
                        } else if (byte == 'n') {
                            self.null_index = 1;
                            self.phase = .null_literal;
                        } else {
                            self.skip = .{};
                            self.phase = .skip_value;
                            return .untaken;
                        }
                    },
                    .stdin => {
                        if (byte == '"') {
                            self.string_target = .stdin;
                            self.decoder = .{};
                            self.phase = .string;
                        } else if (byte == 'n') {
                            self.null_index = 1;
                            self.phase = .null_literal;
                        } else return .{ .invalid = .stdin_invalid };
                    },
                    .timeout => {
                        if (byte == 'n') {
                            self.null_index = 1;
                            self.phase = .null_literal;
                        } else {
                            if (byte < '1' or byte > '9') return .{ .invalid = .timeout_invalid };
                            self.timeout_value = byte - '0';
                            self.phase = .timeout_digits;
                        }
                    },
                }
            },
            .skip_value => switch (self.skip.feed(byte)) {
                .inside => {},
                .ends_before => {
                    self.phase = .after_value;
                    return .untaken;
                },
                .malformed => return .{ .invalid = .malformed_json },
            },
            .timeout_digits => {
                if (byte == '.' or byte == 'e' or byte == 'E') return .{ .invalid = .timeout_invalid };
                if (byte < '0' or byte > '9') {
                    self.result.timeout_ms = self.timeout_value;
                    self.phase = .after_value;
                    return .untaken;
                }
                self.timeout_value = std.math.mul(u64, self.timeout_value, 10) catch return .{ .invalid = .timeout_invalid };
                self.timeout_value = std.math.add(u64, self.timeout_value, byte - '0') catch return .{ .invalid = .timeout_invalid };
                if (self.timeout_value > std.math.maxInt(i64)) return .{ .invalid = .timeout_invalid };
            },
            .null_literal => {
                if (byte != "null"[self.null_index]) return .{ .invalid = switch (self.value_target) {
                    .stdin => .stdin_invalid,
                    .description => .malformed_json,
                    else => .timeout_invalid,
                } };
                self.null_index += 1;
                if (self.null_index == "null".len) {
                    if (self.value_target == .timeout) self.result.timeout_ms = null;
                    self.phase = .after_value;
                }
            },
            .after_value => {
                if (isSpace(byte)) return .taken;
                if (byte == ',') {
                    self.phase = .key_start;
                } else if (byte == '}') {
                    self.phase = .after_object;
                } else return .{ .invalid = .malformed_json };
            },
            .after_object => if (!isSpace(byte)) return .{ .invalid = .malformed_json },
        }
        return .taken;
    }

    fn policyFor(target: StringTarget) StringDecoder.Policy {
        return switch (target) {
            .key, .command => .{ .lenient = false, .allow_nul = false },
            .stdin => .{ .lenient = false, .allow_nul = true },
            .description => .{ .lenient = true, .allow_nul = true },
        };
    }

    fn finishAtEof(self: *const BashParser) BashParseProgress {
        if (self.phase != .after_object) return .{ .invalid = .malformed_json };
        if (!self.seen.contains(.command)) return .{ .invalid = .missing_cmd };
        return .{ .complete = self.result };
    }

    fn emitFailure(self: *const BashParser, err: anyerror) !Consumed {
        if (isBashDescriptorError(err)) return .{ .invalid = self.stringProblem() };
        return err;
    }

    fn stringProblem(self: *const BashParser) BashProblem {
        return switch (self.string_target) {
            .key => .unknown_field,
            .command => .cmd_invalid,
            .description => unreachable,
            .stdin => .stdin_invalid,
        };
    }

    fn emitString(self: *BashParser, writer: anytype, input: anytype, bytes: []const u8) !void {
        switch (self.string_target) {
            .key => try emit(&self.key, null, bytes),
            .command => try emit(null, writer, bytes),
            .stdin => {
                try self.stdin_utf8.feed(bytes);
                try input.writeAll(bytes);
            },
            .description => {
                var rest = bytes;
                while (rest.len != 0) {
                    if (self.description_len == self.description_text.len) {
                        const held = self.description_text[0..self.description_len];
                        const tail = incompleteTail(held);
                        if (saved_label.readWords(max_bash_description_bytes, held[0 .. held.len - tail]) != null) {
                            self.description_cut = true;
                            return;
                        }
                        var kept: [3]u8 = undefined;
                        @memcpy(kept[0..tail], held[held.len - tail ..]);
                        @memcpy(self.description_text[0..tail], kept[0..tail]);
                        self.description_len = tail;
                    }
                    const room = self.description_text.len - self.description_len;
                    const taken = @min(rest.len, room);
                    @memcpy(self.description_text[self.description_len..][0..taken], rest[0..taken]);
                    self.description_len += taken;
                    rest = rest[taken..];
                }
            },
        }
    }

    fn finishDescription(self: *BashParser) void {
        var text: []const u8 = self.description_text[0..self.description_len];
        if (self.description_cut) text = text[0 .. text.len - incompleteTail(text)];
        self.result.description = saved_label.readWords(max_bash_description_bytes, text) orelse .{};
    }
};

fn isSpace(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n' => true,
        else => false,
    };
}

fn emit(destination: ?*Bounded(16), writer: anytype, bytes: []const u8) !void {
    if (destination) |value| {
        if (value.len + bytes.len > value.bytes.len) return error.InvalidDescriptorShape;
        @memcpy(value.bytes[value.len .. value.len + bytes.len], bytes);
        value.len += bytes.len;
    }
    if (@TypeOf(writer) != @TypeOf(null)) try writer.writeAll(bytes);
}

const replacement = "\u{fffd}";

fn incompleteTail(text: []const u8) usize {
    var continuation: usize = 0;
    var end = text.len;
    while (end > 0 and continuation < 3 and text[end - 1] & 0xc0 == 0x80) : (continuation += 1) end -= 1;
    if (end == 0) return 0;
    const length = std.unicode.utf8ByteSequenceLength(text[end - 1]) catch return 0;
    return if (length > continuation + 1) continuation + 1 else 0;
}

const Discard = struct {
    pub fn writeAll(_: *Discard, _: []const u8) !void {}
};

pub fn isBashDescriptorError(err: anyerror) bool {
    return switch (err) {
        error.InvalidDescriptorShape, error.InvalidUtf8 => true,
        else => false,
    };
}

test "a saved call's line comes from its tool's name, its foreign description or its label" {
    var described: BashArguments = .{};
    try described.description.set("list the tree");
    const Source = CallFacts.LineSource;
    const Case = struct { owner: ?records.Owner, name: []const u8 = "tool", bash: ?BashCheck = null, invalid_json: bool = false, line: Source };
    const cases = [_]Case{
        .{ .owner = null, .line = .none },
        .{ .owner = null, .bash = .{ .accepted = described }, .line = .{ .text = "list the tree" } },
        .{ .owner = .imported, .name = "shell", .line = .{ .text = "shell" } },
        .{ .owner = .imported, .name = "shell", .invalid_json = true, .bash = .{ .accepted = described }, .line = .{ .text = "shell" } },
        .{ .owner = .mcp, .name = "fs_read", .line = .{ .description = "fs_read" } },
        .{ .owner = .mcp, .name = "fs_read", .invalid_json = true, .line = .{ .text = "fs_read" } },
        .{ .owner = .app, .name = "open_tab", .line = .{ .description = "open_tab" } },
        .{ .owner = .app, .name = "open_tab", .invalid_json = true, .line = .{ .text = "open_tab" } },
        .{ .owner = .provider, .name = "web_search", .line = .none },
        .{ .owner = .rui, .name = "search_sessions", .line = .{ .text = "Search sessions" } },
        .{ .owner = .rui, .name = "bash", .bash = .{ .accepted = described }, .line = .{ .text = "list the tree" } },
        .{ .owner = .rui, .name = "bash", .bash = .{ .accepted = .{} }, .line = .none },
        .{ .owner = .rui, .name = "bash", .invalid_json = true, .line = .none },
    };
    for (cases) |case| {
        const facts: CallFacts = .{
            .tool = if (case.owner) |owner| .{ .name = case.name, .owner = owner } else null,
            .bash = case.bash,
            .invalid_json_arguments = case.invalid_json,
        };
        const line = facts.lineSource();
        try std.testing.expectEqual(std.meta.activeTag(case.line), std.meta.activeTag(line));
        switch (case.line) {
            .text => |text| try std.testing.expectEqualStrings(text, line.text),
            .description => |name| try std.testing.expectEqualStrings(name, line.description),
            .none => {},
        }
    }
}

test "MCP argument validation preserves source read failures" {
    const Source = struct {
        pub fn peek(_: *@This()) error{InjectedReadFailure}!?u8 {
            return error.InjectedReadFailure;
        }
        pub fn take(_: *@This()) error{InjectedReadFailure}!u8 {
            return error.InjectedReadFailure;
        }
    };
    var source: Source = .{};
    try std.testing.expectError(error.InjectedReadFailure, checkJsonObjectArguments(&source));
}

test "CM-83 a Bash descriptor gives the same arguments, output bytes and rejection whether fed one byte at a time or all at once" {
    const Accepted = struct {
        command: []const u8,
        stdin: []const u8,
        stdin_present: bool,
        timeout_ms: ?u64,
        description: []const u8,
    };
    const Expect = union(enum) { accepted: Accepted, rejected: BashProblem };
    const Row = struct { descriptor: []const u8, expect: Expect };
    const rows = [_]Row{
        .{ .descriptor = "\n \t{ \"cmd\" :\r\n \"ls\" ,\t\"timeout_ms\" : 5 ,\"description\" : \"List\" }\r\n\t ", .expect = .{ .accepted = .{ .command = "ls", .stdin = "", .stdin_present = false, .timeout_ms = 5, .description = "List" } } },
        .{ .descriptor = "{\"stdin\":\"in\",\"timeout_ms\":null,\"description\":\"D\",\"cmd\":\"c\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "in", .stdin_present = true, .timeout_ms = null, .description = "D" } } },
        .{ .descriptor = "{\"cmd\":\"ls\",\"stdin\":null,\"timeout_ms\":null}", .expect = .{ .accepted = .{ .command = "ls", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"cat\",\"stdin\":\"\",\"timeout_ms\":null}", .expect = .{ .accepted = .{ .command = "cat", .stdin = "", .stdin_present = true, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"}", .expect = .{ .accepted = .{ .command = "\"\\/\x08\x0c\n\r\t", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"\\u20ac\"}", .expect = .{ .accepted = .{ .command = "€", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"\\ud83d\\ude00\"}", .expect = .{ .accepted = .{ .command = "😀", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"\\ud83d\\ude00\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "😀", .stdin_present = true, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83d\\ude00 x\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "😀 x" } } },
        .{ .descriptor = "{\"cmd\":\"a\\u0000b\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"a\\u0000b\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "a\x00b", .stdin_present = true, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"a\\u0000b\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "a\u{fffd}b" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83dX\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}X" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83d\\nx\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd} x" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83dA\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}A" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83d\\u0041\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}A" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83d\\ud83d\\ude00\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}😀" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\udc00\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"\\ud83d\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "\u{fffd}" } } },
        .{ .descriptor = "{\"cmd\":\"\\ud83dX\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"\\ud83d\\n\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"\\ud83dA\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"\\ud83d\\u0041\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"\\udc00\"}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"\\udc00\"}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"\\ud83dA\"}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":42}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":{\"a\":[1,{\"b\":null}]}}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":[1,2],\"timeout_ms\":null}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":true}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":{\"k\":\"a\\\"}b{\"},\"stdin\":\"s\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "s", .stdin_present = true, .timeout_ms = null, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":,\"timeout_ms\":null}", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":}", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\",\"descriptionXXXXXXXXX\":\"x\"}", .expect = .{ .rejected = .unknown_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"foo\":\"x\"}", .expect = .{ .rejected = .unknown_field } },
        .{ .descriptor = "{\"cmd\":\"a\",\"cmd\":\"b\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":1,\"timeout_ms\":2}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"a\",\"description\":\"b\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":null,\"description\":\"b\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":null,\"stdin\":\"x\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"x\",\"stdin\":null}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":0}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":01}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":1.5}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":1e3}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":9223372036854775808}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":9223372036854775807}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = 9223372036854775807, .description = "" } } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":nul}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":-5}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"cmd\":42}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":42}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"description\":\"x\",\"timeout_ms\":null}", .expect = .{ .rejected = .missing_cmd } },
        .{ .descriptor = "{\"cmd\":\"a\x01\"}", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\"}x", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\",\"timeout_ms\":12", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\"", .expect = .{ .rejected = .malformed_json } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"\xff\"}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"stdin\":\"\xe2\x82\"}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"cmd\":\"c\",\"description\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}", .expect = .{ .accepted = .{ .command = "c", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } } },
        .{ .descriptor = " \n{\"description\":\"Read \\u20ac\\ud83d\\ude00\",\"timeout_ms\":123,\"cmd\":\"a\\n\\u20ac\\ud83d\\ude00\\\\z\"}\t", .expect = .{ .accepted = .{ .command = "a\n€😀\\z", .stdin = "", .stdin_present = false, .timeout_ms = 123, .description = "Read €😀" } } },
        .{ .descriptor = "{\"description\":\"Run command\",\"cmd\":\"\\ud83dX\",\"timeout_ms\":null}", .expect = .{ .rejected = .cmd_invalid } },
        .{ .descriptor = "{\"description\":\"Run command\",\"cmd\":\"ok\",\"timeout_ms\":9223372036854775808}", .expect = .{ .rejected = .timeout_invalid } },
        .{ .descriptor = "{\"description\":\"Run command\",\"cmd\":\"ok\",\"timeout_ms\":null,\"cmd\":\"again\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"description\":\"Run command\",\"cmd\":\"ok\",\"timeout_ms\":null,\"stdin\":null,\"stdin\":\"again\"}", .expect = .{ .rejected = .duplicate_field } },
        .{ .descriptor = "{\"description\":\"Run command\",\"cmd\":\"ok\",\"timeout_ms\":null,\"stdin\":42}", .expect = .{ .rejected = .stdin_invalid } },
        .{ .descriptor = "{\"description\":\"Read input\",\"cmd\":\"cat\",\"timeout_ms\":null}", .expect = .{ .accepted = .{ .command = "cat", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "Read input" } } },
        .{ .descriptor = "{\"description\":\"Read input\",\"cmd\":\"cat\",\"timeout_ms\":null,\"stdin\":null}", .expect = .{ .accepted = .{ .command = "cat", .stdin = "", .stdin_present = false, .timeout_ms = null, .description = "Read input" } } },
        .{ .descriptor = "{\"description\":\"Read input\",\"cmd\":\"cat\",\"timeout_ms\":null,\"stdin\":\"\"}", .expect = .{ .accepted = .{ .command = "cat", .stdin = "", .stdin_present = true, .timeout_ms = null, .description = "Read input" } } },
        .{ .descriptor = "{\"description\":\"Read input\",\"cmd\":\"cat\",\"timeout_ms\":null,\"stdin\":\"`x` $(y) 'z' \\\"q\\\"\\n\\u0000\\u20ac\\ud83d\\ude00\"}", .expect = .{ .accepted = .{ .command = "cat", .stdin = "`x` $(y) 'z' \"q\"\n\x00€😀", .stdin_present = true, .timeout_ms = null, .description = "Read input" } } },
    };
    const Feed = struct {
        bytes: []const u8,
        position: usize = 0,

        pub fn peek(self: *@This()) !?u8 {
            return if (self.position == self.bytes.len) null else self.bytes[self.position];
        }

        pub fn take(self: *@This()) !u8 {
            const byte = (try self.peek()) orelse return error.ShortCanonicalRead;
            self.position += 1;
            return byte;
        }
    };
    const Out = struct {
        bytes: [256]u8 = undefined,
        length: usize = 0,

        pub fn writeAll(self: *@This(), bytes: []const u8) !void {
            if (self.length + bytes.len > self.bytes.len) return error.TestWriterFull;
            @memcpy(self.bytes[self.length..][0..bytes.len], bytes);
            self.length += bytes.len;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.length];
        }
    };
    for (rows, 0..) |row, index| {
        for ([_]usize{ 1, 3, row.descriptor.len }) |budget| {
            errdefer std.debug.print("CM-83 row {d} budget {d}\n", .{ index, budget });
            var source: Feed = .{ .bytes = row.descriptor };
            var command: Out = .{};
            var stdin: Out = .{};
            var parser: BashParser = .{};
            var progress = try parser.advance(&source, &command, &stdin, budget);
            while (std.meta.activeTag(progress) == .pending) progress = try parser.advance(&source, &command, &stdin, budget);
            switch (row.expect) {
                .accepted => |want| {
                    const got = switch (progress) {
                        .complete => |arguments| arguments,
                        else => return error.TestExpectedAccepted,
                    };
                    try std.testing.expectEqualStrings(want.command, command.slice());
                    try std.testing.expectEqualStrings(want.stdin, stdin.slice());
                    try std.testing.expectEqual(want.stdin_present, got.stdin_present);
                    try std.testing.expectEqual(want.timeout_ms, got.timeout_ms);
                    try std.testing.expectEqualStrings(want.description, got.description.slice());
                },
                .rejected => |problem| switch (progress) {
                    .invalid => |got| try std.testing.expectEqual(problem, got),
                    else => return error.TestExpectedRejected,
                },
            }
        }
    }
}

test "a settled call is rejected, or an Action authorized unless its runner asks first outside permission mode" {
    const bash: Record = .{ .name = "bash", .owner = .rui };
    const core: Record = .{ .name = "stop_action", .owner = .rui };
    const mcp: Record = .{ .name = "lookup", .owner = .mcp };
    const app: Record = .{ .name = "notes", .owner = .app };
    const imported: Record = .{ .name = "shell", .owner = .imported };
    const timed: BashCheck = .{ .accepted = .{ .timeout_ms = 5 } };
    const untimed: BashCheck = .{ .accepted = .{} };
    const waits = struct {
        fn at(position: u64, timeout_ms: ?u64, is_app: bool) CallSettlement {
            return .{ .action = .{ .authorized = false, .approval_position = position, .timeout_ms = timeout_ms, .app = is_app } };
        }
        fn not(timeout_ms: ?u64, is_app: bool) CallSettlement {
            return .{ .action = .{ .authorized = true, .approval_position = null, .timeout_ms = timeout_ms, .app = is_app } };
        }
    };
    const cases = [_]struct { facts: CallFacts, permission_mode: bool, expected: CallSettlement }{
        .{ .facts = .{ .tool = null, .bash = null }, .permission_mode = false, .expected = .{ .rejected = .unknown_tool } },
        .{ .facts = .{ .tool = null, .bash = null }, .permission_mode = true, .expected = .{ .rejected = .unknown_tool } },
        .{ .facts = .{ .tool = bash, .bash = .{ .rejected = .missing_cmd } }, .permission_mode = true, .expected = .{ .rejected = .invalid_arguments } },
        .{ .facts = .{ .tool = mcp, .bash = null, .invalid_json_arguments = true }, .permission_mode = false, .expected = .{ .rejected = .invalid_arguments } },
        .{ .facts = .{ .tool = bash, .bash = timed }, .permission_mode = false, .expected = waits.at(7, 5, false) },
        .{ .facts = .{ .tool = bash, .bash = untimed }, .permission_mode = false, .expected = waits.at(7, null, false) },
        .{ .facts = .{ .tool = bash, .bash = timed }, .permission_mode = true, .expected = waits.not(5, false) },
        .{ .facts = .{ .tool = mcp, .bash = null }, .permission_mode = false, .expected = waits.at(7, null, false) },
        .{ .facts = .{ .tool = mcp, .bash = null }, .permission_mode = true, .expected = waits.not(null, false) },
        .{ .facts = .{ .tool = app, .bash = null }, .permission_mode = false, .expected = waits.at(7, null, true) },
        .{ .facts = .{ .tool = app, .bash = null }, .permission_mode = true, .expected = waits.not(null, true) },
        .{ .facts = .{ .tool = core, .bash = null }, .permission_mode = false, .expected = waits.not(null, false) },
        .{ .facts = .{ .tool = imported, .bash = null }, .permission_mode = false, .expected = waits.not(null, false) },
    };
    for (cases) |case| {
        const settled = CallSettlement.of(&case.facts, case.permission_mode, 7);
        try std.testing.expectEqualDeep(case.expected, settled);
        try std.testing.expectEqual(case.expected == .rejected, settled.rejection() != null);
        try std.testing.expectEqual(case.expected == .action, settled.accepted() != null);
    }
}

test "a cut call's length text outranks every tool's own refusal and fits the longest tool name" {
    const long: [max_name_bytes]u8 = @splat('n');
    var name_source: struct {
        pub fn next(_: *@This()) !?u8 {
            return null;
        }
    } = .{};
    const cases = [_]CallFacts{
        .{ .tool = .{ .name = &long, .owner = .mcp }, .bash = null, .invalid_json_arguments = true },
        .{ .tool = record(.bash).*, .bash = .{ .rejected = .malformed_json } },
        .{ .tool = record(.message_agent).*, .bash = null, .message_agent = .{ .rejected = .malformed_json } },
        .{ .tool = record(.read_image).*, .bash = null, .read_image = false },
        .{ .tool = record(.watch_github).*, .bash = null, .github_pr_watch = false },
        .{ .tool = record(.timer).*, .bash = null, .timer = false },
        .{ .tool = record(.find_tools).*, .bash = null, .find_tools = true },
    };
    for (cases) |case| {
        var facts = case;
        facts.cut_off = true;
        var buffer: [192]u8 = undefined;
        var expected: [256]u8 = undefined;
        try std.testing.expectEqual(tool_proposal.Rejection.invalid_arguments, classifyCall(&facts).?);
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&expected, "Your reply reached its length limit, so this call to '{s}' was cut off and did not run. Send the content in several smaller calls.", .{facts.tool.?.name}),
            try rejectionResult(.invalid_arguments, &facts, &name_source, facts.tool.?.name.len, @splat(0), &buffer),
        );
    }
}
