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
    for (@typeInfo(Tool).@"enum".field_names) |name| {
        if (!@hasField(tool_line.Call, name)) @compileError("tool_line.Call has no words for tool " ++ name);
    }
    for (@typeInfo(tool_line.Call).@"union".field_names) |name| {
        if (!@hasField(Tool, name)) @compileError("tool_line.Call names " ++ name ++ ", which is not a tool");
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
    invalid_mcp_arguments: bool = false,
    read_image: ?bool = null,
    github_pr_watch: ?bool = null,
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
        const arguments = self.bashArguments() orelse return null;
        if (arguments.description.len == 0) return null;
        return arguments.description.slice();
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
    const tool: ?Record = if (complete and !provider) if (offered.find(name[0..length])) |candidate|
        if (records.builtIn(candidate)) |builtin| record(builtin).* else .{ .name = candidate, .owner = if (offered.isApp(candidate)) .app else .mcp }
    else
        null else null;
    const removed = tool == null and complete and !provider and offered.wasWithdrawn(name[0..length]);
    var discard: Discard = .{};
    const runner = if (tool) |*selected| selected.runner() else null;
    return .{
        .tool = tool,
        .bash = if (named and (runner == null or runner == .bash)) try checkBashArguments(arguments) else null,
        .message_agent = if (messaging and (runner == null or runner == .core)) try core_tools.checkMessageAgent(arguments, &discard) else null,
        .removed = removed,
        .read_image = if (runner == .read_image) try @import("read_image_arguments.zig").valid(arguments) else null,
        .github_pr_watch = if (runner == .github_pr_watch) (try @import("github_pr_watch_descriptor.zig").parseSource(arguments)) != null else null,
        .invalid_mcp_arguments = if (runner == .mcp) !try checkMcpArguments(arguments) else false,
        .read_transcript = transcript and (runner == null or runner == .core),
        .transcript_id = if (transcript and (runner == null or runner == .core)) try transcriptDescriptionId(arguments) else null,
        .find_tools = finding and (runner == null or runner == .core),
        .skill = skill and (runner == null or runner == .core),
    };
}

fn checkMcpArguments(source: anytype) !bool {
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
            if (facts.github_pr_watch == false) return "Invalid arguments for tool 'watch_github_pr': expected a GitHub.com pull request URL and optional GitHub login.";
            if (facts.read_image == false) return "Invalid arguments for tool 'read_image': expected only a nonempty Host-local path string of at most 4096 UTF-8 bytes.";
            if (facts.invalid_mcp_arguments) return std.fmt.bufPrint(buffer, "Invalid arguments for tool '{s}': the arguments are not one well-formed JSON object.", .{facts.tool.?.name});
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
    if (facts.read_image == false or facts.github_pr_watch == false) return .invalid_arguments;
    if (facts.invalid_mcp_arguments) return .invalid_arguments;
    if (facts.bash) |check| if (check == .rejected) return .invalid_arguments;
    if (facts.message_agent) |check| if (check == .rejected) return .invalid_arguments;
    return null;
}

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

const Skip = struct {
    depth: u8 = 0,
    in_string: bool = false,
    escaped: bool = false,
    seen: bool = false,
};

pub const BashParser = struct {
    const Phase = enum {
        object_start,
        key_start,
        string,
        escape,
        unicode,
        surrogate_backslash,
        surrogate_u,
        low_unicode,
        colon,
        value_start,
        skip_value,
        timeout_digits,
        timeout_null,
        after_value,
        after_object,
    };
    const StringTarget = enum { key, command, description, stdin };
    const ValueTarget = enum { none, command, timeout, description, stdin };
    // What one byte did: handlers return it, and advance is the only place that stores it.
    const Move = struct { phase: Phase, described: bool = false, problem: ?BashProblem = null };

    phase: Phase = .object_start,
    string_target: StringTarget = .key,
    value_target: ValueTarget = .none,
    key: Bounded(16) = .{},
    result: BashArguments = .{},
    description_text: [saved_label.max_bytes]u8 = undefined,
    description_len: usize = 0,
    description_cut: bool = false,
    has_command: bool = false,
    has_timeout: bool = false,
    has_description: bool = false,
    has_stdin: bool = false,
    timeout_value: u64 = 0,
    null_index: u3 = 0,
    unicode_value: u21 = 0,
    unicode_digits: u3 = 0,
    high_surrogate: u21 = 0,
    stdin_utf8: utf8_validation.State = .{},
    skip: Skip = .{},

    pub fn advance(self: *BashParser, source: anytype, writer: anytype, input: anytype, maximum_bytes: usize) !BashParseProgress {
        std.debug.assert(maximum_bytes != 0);
        var consumed: usize = 0;
        while (consumed < maximum_bytes) {
            const next = try source.peek() orelse return self.finishAtEof();
            var move: Move = .{ .phase = self.phase };
            // A byte that ends a timeout or an unfinished surrogate moves the phase without being taken.
            step: {
                if (self.phase == .timeout_digits and (next == '.' or next == 'e' or next == 'E')) return .{ .invalid = .timeout_invalid };
                if (self.phase == .timeout_digits and (next < '0' or next > '9')) {
                    self.result.timeout_ms = self.timeout_value;
                    self.has_timeout = true;
                    move.phase = .after_value;
                    break :step;
                }
                if (self.string_target == .description) switch (self.phase) {
                    .surrogate_backslash => if (next != '\\') {
                        self.emitString(writer, input, replacement) catch |err| return self.emitFailure(err);
                        move.phase = .string;
                        break :step;
                    },
                    .surrogate_u => if (next != 'u') {
                        self.emitString(writer, input, replacement) catch |err| return self.emitFailure(err);
                        move.phase = .escape;
                        break :step;
                    },
                    else => {},
                };
                _ = try source.take();
                consumed += 1;
                switch (self.phase) {
                    .object_start => {
                        if (isSpace(next)) continue;
                        if (next != '{') return .{ .invalid = .malformed_json };
                        move.phase = .key_start;
                    },
                    .key_start => {
                        if (isSpace(next)) continue;
                        if (next != '"') return .{ .invalid = .malformed_json };
                        self.key.len = 0;
                        self.string_target = .key;
                        move.phase = .string;
                    },
                    .string => {
                        if (next == '"') {
                            switch (self.string_target) {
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
                                    move.phase = .colon;
                                },
                                .command => {
                                    self.has_command = true;
                                    move.phase = .after_value;
                                },
                                .stdin => {
                                    if (!self.stdin_utf8.complete()) return .{ .invalid = .stdin_invalid };
                                    self.has_stdin = true;
                                    self.result.stdin_present = true;
                                    move.phase = .after_value;
                                },
                                .description => {
                                    self.finishDescription();
                                    move.described = true;
                                    move.phase = .after_value;
                                },
                            }
                        } else if (next < 0x20) {
                            return .{ .invalid = .malformed_json };
                        } else if (next == '\\') {
                            move.phase = .escape;
                        } else {
                            self.emitString(writer, input, &.{next}) catch |err| return self.emitFailure(err);
                        }
                    },
                    .escape => {
                        const decoded: ?u8 = switch (next) {
                            '"' => '"',
                            '\\' => '\\',
                            '/' => '/',
                            'b' => 8,
                            'f' => 12,
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            'u' => null,
                            else => return .{ .invalid = .malformed_json },
                        };
                        if (decoded) |byte| {
                            self.emitString(writer, input, &.{byte}) catch |err| return self.emitFailure(err);
                            move.phase = .string;
                        } else {
                            self.unicode_value = 0;
                            self.unicode_digits = 0;
                            move.phase = .unicode;
                        }
                    },
                    .unicode => {
                        self.unicode_value = self.unicode_value * 16 + (std.fmt.charToDigit(next, 16) catch return .{ .invalid = .malformed_json });
                        self.unicode_digits += 1;
                        if (self.unicode_digits == 4) {
                            move = self.unicodeEscapeDone(writer, input) catch |err| return self.emitFailure(err);
                        }
                    },
                    .surrogate_backslash => {
                        if (next != '\\') return .{ .invalid = self.stringProblem() };
                        move.phase = .surrogate_u;
                    },
                    .surrogate_u => {
                        if (next != 'u') return .{ .invalid = if (std.mem.indexOfScalar(u8, "\"\\/bfnrt", next) != null) self.stringProblem() else .malformed_json };
                        self.unicode_value = 0;
                        self.unicode_digits = 0;
                        move.phase = .low_unicode;
                    },
                    .low_unicode => {
                        self.unicode_value = self.unicode_value * 16 + (std.fmt.charToDigit(next, 16) catch return .{ .invalid = .malformed_json });
                        self.unicode_digits += 1;
                        if (self.unicode_digits == 4) {
                            if (self.unicode_value < 0xdc00 or self.unicode_value > 0xdfff) {
                                if (self.string_target != .description) return .{ .invalid = self.stringProblem() };
                                self.emitString(writer, input, replacement) catch |err| return self.emitFailure(err);
                                move = self.unicodeEscapeDone(writer, input) catch |err| return self.emitFailure(err);
                            } else {
                                const scalar = 0x10000 + ((self.high_surrogate - 0xd800) << 10) +
                                    (self.unicode_value - 0xdc00);
                                if (!(self.emitScalar(writer, input, scalar) catch |err| return self.emitFailure(err))) return .{ .invalid = self.stringProblem() };
                                move.phase = .string;
                            }
                        }
                    },
                    .colon => {
                        if (isSpace(next)) continue;
                        if (next != ':') return .{ .invalid = .malformed_json };
                        move.phase = .value_start;
                    },
                    .value_start => {
                        if (isSpace(next)) continue;
                        switch (self.value_target) {
                            .none => unreachable,
                            .command => {
                                if (self.has_command) return .{ .invalid = .duplicate_field };
                                if (next != '"') return .{ .invalid = .cmd_invalid };
                                self.string_target = .command;
                                move.phase = .string;
                            },
                            .description => {
                                if (self.has_description) return .{ .invalid = .duplicate_field };
                                if (next == '"') {
                                    self.string_target = .description;
                                    move.phase = .string;
                                } else if (next == 'n') {
                                    self.null_index = 1;
                                    move.phase = .timeout_null;
                                } else {
                                    self.skip = .{};
                                    move = self.skipValue(next);
                                }
                            },
                            .stdin => {
                                if (self.has_stdin) return .{ .invalid = .duplicate_field };
                                if (next == '"') {
                                    self.string_target = .stdin;
                                    move.phase = .string;
                                } else if (next == 'n') {
                                    self.null_index = 1;
                                    move.phase = .timeout_null;
                                } else return .{ .invalid = .stdin_invalid };
                            },
                            .timeout => {
                                if (self.has_timeout) return .{ .invalid = .duplicate_field };
                                if (next == 'n') {
                                    self.null_index = 1;
                                    move.phase = .timeout_null;
                                } else {
                                    if (next < '1' or next > '9') return .{ .invalid = .timeout_invalid };
                                    self.timeout_value = next - '0';
                                    move.phase = .timeout_digits;
                                }
                            },
                        }
                    },
                    .skip_value => move = self.skipValue(next),
                    .timeout_digits => {
                        self.timeout_value = std.math.mul(u64, self.timeout_value, 10) catch return .{ .invalid = .timeout_invalid };
                        self.timeout_value = std.math.add(u64, self.timeout_value, next - '0') catch return .{ .invalid = .timeout_invalid };
                        if (self.timeout_value > std.math.maxInt(i64)) return .{ .invalid = .timeout_invalid };
                    },
                    .timeout_null => {
                        if (next != "null"[self.null_index]) return .{ .invalid = switch (self.value_target) {
                            .stdin => .stdin_invalid,
                            .description => .malformed_json,
                            else => .timeout_invalid,
                        } };
                        self.null_index += 1;
                        if (self.null_index == "null".len) {
                            if (self.value_target == .stdin) {
                                self.has_stdin = true;
                            } else if (self.value_target == .description) {
                                move.described = true;
                            } else {
                                self.result.timeout_ms = null;
                                self.has_timeout = true;
                            }
                            move.phase = .after_value;
                        }
                    },
                    .after_value => {
                        if (isSpace(next)) continue;
                        if (next == ',') {
                            move.phase = .key_start;
                        } else if (next == '}') {
                            move.phase = .after_object;
                        } else return .{ .invalid = .malformed_json };
                    },
                    .after_object => if (!isSpace(next)) return .{ .invalid = .malformed_json },
                }
            }
            if (move.problem) |problem| return .{ .invalid = problem };
            if (move.described) self.has_description = true;
            self.phase = move.phase;
        }
        return .pending;
    }

    fn skipValue(self: *BashParser, next: u8) Move {
        const skip = &self.skip;
        const keep: Move = .{ .phase = .skip_value };
        if (skip.in_string) {
            if (skip.escaped) {
                skip.escaped = false;
            } else if (next == '\\') {
                skip.escaped = true;
            } else if (next == '"') skip.in_string = false;
            return keep;
        }
        const malformed: Move = .{ .phase = .skip_value, .problem = .malformed_json };
        switch (next) {
            '"' => skip.in_string = true,
            '{', '[' => skip.depth = std.math.add(u8, skip.depth, 1) catch return malformed,
            ']' => {
                if (skip.depth == 0) return malformed;
                skip.depth -= 1;
            },
            '}' => {
                if (skip.depth != 0) {
                    skip.depth -= 1;
                } else {
                    if (!skip.seen) return malformed;
                    return .{ .phase = .after_object, .described = true };
                }
            },
            ',' => if (skip.depth == 0) {
                if (!skip.seen) return malformed;
                return .{ .phase = .key_start, .described = true };
            },
            ' ', '\t', '\n', '\r' => return keep,
            else => {},
        }
        skip.seen = true;
        return keep;
    }

    fn finishAtEof(self: *const BashParser) BashParseProgress {
        if (self.phase != .after_object) return .{ .invalid = .malformed_json };
        if (!self.has_command) return .{ .invalid = .missing_cmd };
        return .{ .complete = self.result };
    }

    fn emitFailure(self: *const BashParser, err: anyerror) !BashParseProgress {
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

    fn unicodeEscapeDone(self: *BashParser, writer: anytype, input: anytype) !Move {
        const value = self.unicode_value;
        if (value >= 0xd800 and value <= 0xdbff) {
            self.high_surrogate = value;
            return .{ .phase = .surrogate_backslash };
        }
        if (value >= 0xdc00 and value <= 0xdfff) {
            if (self.string_target != .description) return .{ .phase = .string, .problem = self.stringProblem() };
            try self.emitString(writer, input, replacement);
        } else if (!(try self.emitScalar(writer, input, value))) {
            return .{ .phase = .string, .problem = self.stringProblem() };
        }
        return .{ .phase = .string };
    }

    fn emitScalar(self: *BashParser, writer: anytype, input: anytype, scalar: u21) !bool {
        if (scalar == 0 and self.string_target != .stdin and self.string_target != .description) return false;
        var encoded: [4]u8 = undefined;
        const count = std.unicode.utf8Encode(scalar, &encoded) catch return false;
        try self.emitString(writer, input, encoded[0..count]);
        return true;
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
    try std.testing.expectError(error.InjectedReadFailure, checkMcpArguments(&source));
}

test "CM-83 the bash parser moves through its phases only by its table" {
    const Phase = BashParser.Phase;
    const ByteSource = struct {
        bytes: []const u8,
        index: usize = 0,
        pub fn peek(self: *@This()) error{}!?u8 {
            return if (self.index < self.bytes.len) self.bytes[self.index] else null;
        }
        pub fn take(self: *@This()) error{}!u8 {
            const byte = self.bytes[self.index];
            self.index += 1;
            return byte;
        }
    };
    const Outcome = union(enum) {
        at: struct { phase: Phase, described: bool },
        invalid: BashProblem,
    };
    const Row = struct { from: Phase, prefix: []const u8, probe: u8, outcome: Outcome };
    // Each row drives the parser to `from` with the prefix, then feeds one probe byte.
    const rows = [_]Row{
        .{ .from = .object_start, .prefix = "", .probe = '{', .outcome = .{ .at = .{ .phase = .key_start, .described = false } } },
        .{ .from = .object_start, .prefix = "", .probe = ' ', .outcome = .{ .at = .{ .phase = .object_start, .described = false } } },
        .{ .from = .object_start, .prefix = "", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .key_start, .prefix = "{", .probe = '"', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .key_start, .prefix = "{", .probe = ' ', .outcome = .{ .at = .{ .phase = .key_start, .described = false } } },
        .{ .from = .key_start, .prefix = "{", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .string, .prefix = "{\"", .probe = 'c', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .string, .prefix = "{\"", .probe = '\\', .outcome = .{ .at = .{ .phase = .escape, .described = false } } },
        .{ .from = .string, .prefix = "{\"", .probe = '"', .outcome = .{ .invalid = .unknown_field } },
        .{ .from = .string, .prefix = "{\"cmd", .probe = '"', .outcome = .{ .at = .{ .phase = .colon, .described = false } } },
        .{ .from = .string, .prefix = "{\"cmd\":\"", .probe = 'a', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .string, .prefix = "{\"cmd\":\"", .probe = '"', .outcome = .{ .at = .{ .phase = .after_value, .described = false } } },
        .{ .from = .string, .prefix = "{\"description\":\"", .probe = '"', .outcome = .{ .at = .{ .phase = .after_value, .described = true } } },
        .{ .from = .escape, .prefix = "{\"\\", .probe = 'n', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .escape, .prefix = "{\"\\", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .unicode, .prefix = "{\"\\u", .probe = '0', .outcome = .{ .at = .{ .phase = .unicode, .described = false } } },
        .{ .from = .unicode, .prefix = "{\"\\u00", .probe = '4', .outcome = .{ .at = .{ .phase = .unicode, .described = false } } },
        .{ .from = .unicode, .prefix = "{\"\\u004", .probe = '1', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .unicode, .prefix = "{\"\\u00", .probe = 'g', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .colon, .prefix = "{\"cmd\"", .probe = ':', .outcome = .{ .at = .{ .phase = .value_start, .described = false } } },
        .{ .from = .colon, .prefix = "{\"cmd\"", .probe = ' ', .outcome = .{ .at = .{ .phase = .colon, .described = false } } },
        .{ .from = .colon, .prefix = "{\"cmd\"", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .value_start, .prefix = "{\"cmd\":", .probe = '"', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .value_start, .prefix = "{\"cmd\":", .probe = ' ', .outcome = .{ .at = .{ .phase = .value_start, .described = false } } },
        .{ .from = .value_start, .prefix = "{\"cmd\":", .probe = 'x', .outcome = .{ .invalid = .cmd_invalid } },
        .{ .from = .value_start, .prefix = "{\"timeout_ms\":", .probe = '5', .outcome = .{ .at = .{ .phase = .timeout_digits, .described = false } } },
        .{ .from = .value_start, .prefix = "{\"description\":", .probe = '[', .outcome = .{ .at = .{ .phase = .skip_value, .described = false } } },
        .{ .from = .value_start, .prefix = "{\"description\":", .probe = 'n', .outcome = .{ .at = .{ .phase = .timeout_null, .described = false } } },
        .{ .from = .value_start, .prefix = "{\"description\":", .probe = '"', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .skip_value, .prefix = "{\"description\":[", .probe = '1', .outcome = .{ .at = .{ .phase = .skip_value, .described = false } } },
        .{ .from = .skip_value, .prefix = "{\"description\":[]", .probe = '}', .outcome = .{ .at = .{ .phase = .after_object, .described = true } } },
        .{ .from = .skip_value, .prefix = "{\"description\":[]", .probe = ',', .outcome = .{ .at = .{ .phase = .key_start, .described = true } } },
        .{ .from = .timeout_null, .prefix = "{\"timeout_ms\":n", .probe = 'u', .outcome = .{ .at = .{ .phase = .timeout_null, .described = false } } },
        .{ .from = .timeout_null, .prefix = "{\"timeout_ms\":nul", .probe = 'l', .outcome = .{ .at = .{ .phase = .after_value, .described = false } } },
        .{ .from = .timeout_null, .prefix = "{\"description\":nul", .probe = 'l', .outcome = .{ .at = .{ .phase = .after_value, .described = true } } },
        .{ .from = .timeout_null, .prefix = "{\"timeout_ms\":n", .probe = 'x', .outcome = .{ .invalid = .timeout_invalid } },
        .{ .from = .timeout_digits, .prefix = "{\"timeout_ms\":5", .probe = '7', .outcome = .{ .at = .{ .phase = .timeout_digits, .described = false } } },
        .{ .from = .timeout_digits, .prefix = "{\"timeout_ms\":5", .probe = ',', .outcome = .{ .at = .{ .phase = .key_start, .described = false } } },
        .{ .from = .timeout_digits, .prefix = "{\"timeout_ms\":5", .probe = 'e', .outcome = .{ .invalid = .timeout_invalid } },
        .{ .from = .timeout_digits, .prefix = "{\"cmd\":\"x\",\"timeout_ms\":5", .probe = '}', .outcome = .{ .at = .{ .phase = .after_object, .described = false } } },
        .{ .from = .surrogate_backslash, .prefix = "{\"description\":\"\\uD800", .probe = '\\', .outcome = .{ .at = .{ .phase = .surrogate_u, .described = false } } },
        .{ .from = .surrogate_backslash, .prefix = "{\"description\":\"\\uD800", .probe = 'x', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .surrogate_u, .prefix = "{\"description\":\"\\uD800\\", .probe = 'u', .outcome = .{ .at = .{ .phase = .low_unicode, .described = false } } },
        .{ .from = .surrogate_u, .prefix = "{\"description\":\"\\uD800\\", .probe = 'n', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .low_unicode, .prefix = "{\"description\":\"\\uD800\\u", .probe = 'D', .outcome = .{ .at = .{ .phase = .low_unicode, .described = false } } },
        .{ .from = .low_unicode, .prefix = "{\"description\":\"\\uD800\\uDC0", .probe = '0', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .low_unicode, .prefix = "{\"description\":\"\\uD800\\u004", .probe = '1', .outcome = .{ .at = .{ .phase = .string, .described = false } } },
        .{ .from = .low_unicode, .prefix = "{\"description\":\"\\uD800\\u", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .after_value, .prefix = "{\"cmd\":\"x\"", .probe = ',', .outcome = .{ .at = .{ .phase = .key_start, .described = false } } },
        .{ .from = .after_value, .prefix = "{\"cmd\":\"x\"", .probe = '}', .outcome = .{ .at = .{ .phase = .after_object, .described = false } } },
        .{ .from = .after_value, .prefix = "{\"cmd\":\"x\"", .probe = ' ', .outcome = .{ .at = .{ .phase = .after_value, .described = false } } },
        .{ .from = .after_value, .prefix = "{\"cmd\":\"x\"", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
        .{ .from = .after_value, .prefix = "{\"description\":\"d\"", .probe = ',', .outcome = .{ .at = .{ .phase = .key_start, .described = true } } },
        .{ .from = .after_object, .prefix = "{\"cmd\":\"x\"}", .probe = ' ', .outcome = .{ .at = .{ .phase = .after_object, .described = false } } },
        .{ .from = .after_object, .prefix = "{\"cmd\":\"x\"}", .probe = 'x', .outcome = .{ .invalid = .malformed_json } },
    };

    const phase_count = @typeInfo(Phase).@"enum".field_names.len;
    var covered: [phase_count]bool = @splat(false);
    var discard: Discard = .{};
    for (rows) |row| {
        covered[@backingInt(row.from)] = true;
        var buffer: [64]u8 = undefined;
        @memcpy(buffer[0..row.prefix.len], row.prefix);
        buffer[row.prefix.len] = row.probe;
        var source: ByteSource = .{ .bytes = buffer[0 .. row.prefix.len + 1] };
        var parser: BashParser = .{};
        if (row.prefix.len != 0) {
            try std.testing.expect(std.meta.activeTag(try parser.advance(&source, &discard, &discard, row.prefix.len)) == .pending);
        }
        try std.testing.expectEqual(row.from, parser.phase);
        const progress = try parser.advance(&source, &discard, &discard, 1);
        switch (row.outcome) {
            .at => |at| {
                try std.testing.expect(std.meta.activeTag(progress) == .pending);
                try std.testing.expectEqual(at.phase, parser.phase);
                try std.testing.expectEqual(at.described, parser.has_description);
            },
            .invalid => |problem| {
                try std.testing.expect(std.meta.activeTag(progress) == .invalid);
                try std.testing.expectEqual(problem, progress.invalid);
            },
        }
    }
    for (covered, 0..) |seen, index| {
        if (!seen) std.debug.print("phase {s} has no CM-83 row\n", .{std.meta.fieldNames(Phase)[index]});
        try std.testing.expect(seen);
    }
}
