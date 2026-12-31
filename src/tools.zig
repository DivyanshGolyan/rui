const std = @import("std");
const tool_line = @import("tool_line.zig");
const protocol = @import("protocol.zig");
pub const core_tools = @import("core_tools.zig");

pub const bash_max_command_bytes = @import("tool_record.zig").bash_max_command_bytes;
pub const bash_max_stdin_bytes = @import("tool_record.zig").bash_max_stdin_bytes;
pub const Owner = @import("tool_record.zig").Owner;
pub const max_server_bytes = @import("tool_record.zig").max_server_bytes;
pub const Record = @import("tool_record.zig").Record;
pub const max_name_bytes = @import("tool_record.zig").max_name_bytes;
pub const max_tools = @import("tool_record.zig").max_tools;
pub const recordDigest = @import("tool_record.zig").recordDigest;
pub const remoteNameOf = @import("tool_record.zig").remoteNameOf;
pub const RecordIdentity = @import("tool_record.zig").RecordIdentity;
pub const SetDigest = @import("tool_record.zig").SetDigest;
pub const HostToolSet = @import("tool_record.zig").HostToolSet;
pub const validServer = @import("tool_record.zig").validServer;
pub const shell_record = @import("tool_record.zig").catalog.shell_record;
pub const find_tools_record = @import("tool_record.zig").catalog.find_tools_record;
pub const message_agent_record = @import("tool_record.zig").catalog.message_agent_record;
pub const read_image_record = @import("tool_record.zig").catalog.read_image_record;
pub const read_transcript_record = @import("tool_record.zig").catalog.read_transcript_record;
pub const start_agent_record = @import("tool_record.zig").catalog.start_agent_record;
pub const web_search_record = @import("tool_record.zig").web_search_record;
const runnerOf = @import("tool_record.zig").runnerOf;
pub const Runner = @import("tool_record.zig").Runner;
pub const record = @import("tool_record.zig").record;
pub const built_in_tool_set = @import("tool_record.zig").built_in_tool_set;
pub const Offered = @import("tool_record.zig").Offered;

pub const Description = @import("tool_record.zig").Description;

pub const ShellOperation = @import("call_classification.zig").ShellOperation;
pub const BashArguments = @import("call_classification.zig").BashArguments;
pub const CallFacts = @import("call_classification.zig").CallFacts;
pub const BashProblem = @import("call_classification.zig").BashProblem;
pub const inspectCall = @import("call_classification.zig").inspectCall;
pub const removed_tool_result = @import("call_classification.zig").removed_tool_result;
pub const rejectionResult = @import("call_classification.zig").rejectionResult;
pub const classifyCall = @import("call_classification.zig").classifyCall;
pub const validBashArguments = @import("call_classification.zig").validBashArguments;
pub const inspectBashArguments = @import("call_classification.zig").inspectBashArguments;
pub const writeBashCommand = @import("call_classification.zig").writeBashCommand;
pub const writeBashStdin = @import("call_classification.zig").writeBashStdin;
pub const BashCheck = @import("call_classification.zig").BashCheck;
pub const checkBashArguments = @import("call_classification.zig").checkBashArguments;
pub const BashParseProgress = @import("call_classification.zig").BashParseProgress;
pub const BashParser = @import("call_classification.zig").BashParser;
pub const isBashDescriptorError = @import("call_classification.zig").isBashDescriptorError;

pub const Tool = @import("tool_record.zig").Tool;
pub const builtIn = @import("tool_record.zig").builtIn;
pub const ToolSet = @import("tool_record.zig").ToolSet;

test "read_transcript descriptions stream IDs and never reject runtime arguments at settlement" {
    const Name = struct {
        at: usize = 0,
        pub fn next(self: *@This()) !?u8 {
            const name = "read_transcript";
            if (self.at == name.len) return null;
            defer self.at += 1;
            return name[self.at];
        }
    };
    const spaces: [700]u8 = @splat(' ');
    const large = "{\"kinds\":[\"assistant\"]," ++ spaces ++ "\"id\":\"k7m2qx\"}";
    const Case = struct { arguments: []const u8, note: []const u8 };
    for ([_]Case{
        .{ .arguments = "{}", .note = "Read own transcript" },
        .{ .arguments = "{\"id\":\"k7m2qx\"}", .note = "Read k7m2qx's transcript" },
        .{ .arguments = large, .note = "Read k7m2qx's transcript" },
        .{ .arguments = "{\"kinds\":[\"assistant\",\"call\"],\"id\":\"k7m2q\\u0078\"}", .note = "Read k7m2qx's transcript" },
        .{ .arguments = "{\"limit\":0}", .note = "Read own transcript" },
        .{ .arguments = "not json", .note = "Read own transcript" },
        .{ .arguments = "{\"id\":123}", .note = "Read own transcript" },
    }) |case| {
        var name: Name = .{};
        var arguments: TestSource = .{ .bytes = case.arguments };
        const offered = Offered{ .rui = "read_transcript" };
        const facts = try inspectCall(&name, "read_transcript".len, &arguments, &offered);
        try std.testing.expectEqual(@as(?protocol.ProposalRejection, null), classifyCall(&facts));
        const line = (try tool_line.of(.{ .name = "read_transcript", .subject = facts.subject() })).?;
        var out: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try line.writePlain(&writer);
        try std.testing.expectEqualStrings(case.note, writer.buffered());
        try std.testing.expect(facts.label() == null);
    }
    try std.testing.expectEqual(Runner.core, runnerOf(&read_transcript_record));
}

const run_prefix = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",";

test "a call is checked against the offered records before its arguments" {
    const Source = struct {
        bytes: []const u8,
        index: usize = 0,
        pub fn next(self: *@This()) !?u8 {
            if (self.index == self.bytes.len) return null;
            defer self.index += 1;
            return self.bytes[self.index];
        }
    };
    const Case = struct { name: []const u8, arguments: []const u8, offered: []const u8, expected: ?protocol.ProposalRejection, described: bool = false, withdrawn: bool = false, removed: bool = false };
    const valid = run_prefix ++ "\"cmd\":\"true\",\"description\":\"Run true\"}";
    const shell_only = "shell";
    for ([_]Case{
        .{ .name = "shell", .arguments = valid, .offered = shell_only, .expected = null, .described = true },
        .{ .name = "shell", .arguments = "{}", .offered = shell_only, .expected = .invalid_arguments },
        .{ .name = "shell", .arguments = "{\"cmd\":\"true\"}", .offered = shell_only, .expected = .invalid_arguments },
        .{ .name = "bash", .arguments = "{\"cmd\":\"true\"}", .offered = shell_only, .expected = .unknown_tool },
        .{ .name = "bash", .arguments = valid, .offered = "bash", .expected = .unknown_tool },
        .{ .name = "shell", .arguments = valid, .offered = "", .expected = .unknown_tool, .described = true },
        .{ .name = "shell", .arguments = "{}", .offered = "web_search", .expected = .unknown_tool },
        .{ .name = "web_search", .arguments = "{}", .offered = "shell,web_search,message_agent,start_agent,read_transcript,find_tools", .expected = .unknown_tool },
        .{ .name = "", .arguments = "{}", .offered = "", .expected = .unknown_tool },
        .{ .name = "shel", .arguments = valid, .offered = "shell,web_search,message_agent,start_agent,read_transcript,find_tools", .expected = .unknown_tool },
        .{ .name = "shellx", .arguments = valid, .offered = "shell,web_search,message_agent,start_agent,read_transcript,find_tools", .expected = .unknown_tool },
        .{ .name = &(@as([max_name_bytes + 1]u8, @splat('b'))), .arguments = valid, .offered = "shell,web_search,message_agent,start_agent,read_transcript,find_tools", .expected = .unknown_tool },
        .{ .name = "shell", .arguments = valid, .offered = "", .withdrawn = true, .expected = .unknown_tool, .described = true, .removed = true },
        .{ .name = "web_search", .arguments = "{}", .offered = "", .withdrawn = true, .expected = .unknown_tool },
    }) |case| {
        var name: Source = .{ .bytes = case.name };
        var arguments: TestSource = .{ .bytes = case.arguments };
        const offered: Offered = .{ .rui = case.offered, .historical_digests = &.{@import("content_string.zig").digest(case.name)}, .withdrawn = &.{case.withdrawn} };
        const facts = try inspectCall(&name, case.name.len, &arguments, &offered);
        try std.testing.expectEqual(case.expected, classifyCall(&facts));
        try std.testing.expectEqual(case.described, facts.bashArguments() != null);
        try std.testing.expectEqual(case.removed, facts.removed);
    }
}

test "a frozen function keeps its owner when its public name becomes built in" {
    for ([_][]const u8{ "read_transcript", "search_sessions", "shell", "bash", "web_search" }) |public_name| {
        for ([_]Owner{ .mcp, .app }) |owner| {
            const offer: Offered = switch (owner) {
                .mcp => .{ .mcp = public_name },
                .app => .{ .apps = public_name },
                else => unreachable,
            };
            var name: TestSource = .{ .bytes = public_name };
            var args: TestSource = .{ .bytes = "{}" };
            const facts = try inspectCall(&name, name.bytes.len, &args, &offer);
            try std.testing.expectEqual(@as(?protocol.ProposalRejection, null), classifyCall(&facts));
            try std.testing.expectEqual(owner, facts.tool.?.owner);
            try std.testing.expect(facts.label() == null);
            try std.testing.expect(facts.bash == null and !facts.read_transcript);
        }
    }
}

const TestSource = struct {
    bytes: []const u8,
    position: usize = 0,

    pub fn peek(self: *TestSource) !?u8 {
        return if (self.position == self.bytes.len) null else self.bytes[self.position];
    }

    pub fn next(self: *TestSource) !?u8 {
        const byte = (try self.peek()) orelse return null;
        self.position += 1;
        return byte;
    }

    pub fn take(self: *TestSource) !u8 {
        const byte = (try self.peek()) orelse return error.ShortCanonicalRead;
        self.position += 1;
        return byte;
    }
};

test "shell requires an explicit operation and ID to run a command" {
    var legacy: TestSource = .{ .bytes = "{\"cmd\":\"true\"}" };
    try std.testing.expect(!try validBashArguments(&legacy));
    var run: TestSource = .{ .bytes = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"cmd\":\"true\"}" };
    try std.testing.expect(try validBashArguments(&run));
}

test "shell setup and close use only their own fields, with explicit bounded directory and lowercase ID" {
    const id = "\"id\":\"0123456789abcdef0123456789abcdef\"";
    const open = "{\"operation\":\"open\",\"directory\":\"/tmp\"";
    const close = "{\"operation\":\"close\"," ++ id;
    const configure = "{\"operation\":\"configure\"," ++ id;
    const max_path = "/" ++ @as([std.posix.PATH_MAX - 1]u8, @splat('p'));
    const cases = [_]struct { []const u8, BashProblem }{
        .{ "{}", .operation_invalid },
        .{ "{\"directory\":\"/tmp\"}", .operation_invalid },
        .{ "{\"operation\":\"OPEN\",\"directory\":\"/tmp\"}", .operation_invalid },
        .{ "{\"operation\":null}", .operation_invalid },
        .{ "{\"operation\":\"open\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":null}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\"\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\".\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\"/tmp\\u0000x\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\"/\xff\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\"/\xe2\x82\"}", .directory_invalid },
        .{ "{\"operation\":\"open\",\"directory\":\"" ++ max_path ++ "x\"}", .directory_invalid },
        .{ open ++ ",\"env\":{}}", .unknown_field },
        .{ open ++ ",\"operation\":\"run\"}", .duplicate_field },
        .{ open ++ ",\"d\\u0069rectory\":\"/other\"}", .duplicate_field },
        .{ open ++ "," ++ id ++ "}", .unexpected_field },
        .{ open ++ ",\"cmd\":\"true\"}", .unexpected_field },
        .{ open ++ ",\"description\":null}", .unexpected_field },
        .{ "{\"operation\":\"configure\",\"directory\":\"/tmp\"}", .id_invalid },
        .{ configure ++ "}", .directory_invalid },
        .{ configure ++ ",\"directory\":\"/tmp\",\"timeout_ms\":null}", .unexpected_field },
        .{ run_prefix ++ "\"cmd\":\"true\",\"directory\":\"/tmp\"}", .unexpected_field },
        .{ run_prefix ++ "\"cmd\":\"true\",\"environment\":[]}", .unknown_field },
        .{ "{\"operation\":\"close\"}", .id_invalid },
        .{ "{\"operation\":\"close\",\"id\":null}", .id_invalid },
        .{ "{\"operation\":\"close\",\"id\":\"0123456789abcdef0123456789abcde\"}", .id_invalid },
        .{ "{\"operation\":\"close\",\"id\":\"0123456789abcdef0123456789abcdef0\"}", .id_invalid },
        .{ "{\"operation\":\"close\",\"id\":\"0123456789abcdef0123456789abcdeF\"}", .id_invalid },
        .{ "{\"operation\":\"close\",\"id\":\"0123456789abcdef0123456789abcdeg\"}", .id_invalid },
        .{ close ++ "," ++ id ++ "}", .duplicate_field },
        .{ close ++ ",\"stdin\":null}", .unexpected_field },
        .{ close ++ ",\"directory\":\"/tmp\"}", .unexpected_field },
        .{ close ++ ",\"cmd\":\"true\"}", .unexpected_field },
        .{ close ++ "}{}", .malformed_json },
    };
    for (cases) |case| {
        errdefer std.debug.print("arguments: {s}\n", .{case[0]});
        var source: TestSource = .{ .bytes = case[0] };
        try std.testing.expectEqual(BashCheck{ .rejected = case[1] }, try checkBashArguments(&source));
        source.position = 0;
        var parser: BashParser = .{};
        var sink = std.Io.Writer.failing;
        var command: [4]u8 = undefined;
        var writer = std.Io.Writer.fixed(&command);
        while (true) {
            const progress = try parser.advance(&source, &writer, &sink, 1);
            if (progress == .pending) continue;
            try std.testing.expectEqual(BashParseProgress{ .invalid = case[1] }, progress);
            break;
        }
    }
    var source: TestSource = .{ .bytes = "{\"operation\":\"open\",\"directory\":\"" ++ max_path ++ "\"}" };
    const accepted = (try checkBashArguments(&source)).accepted;
    try std.testing.expectEqualStrings("Open shell", accepted.description.slice());
    source.position = 0;
    var parser: BashParser = .{};
    var sink = std.Io.Writer.failing;
    while (true) {
        const progress = try parser.advance(&source, &sink, &sink, 3);
        if (progress == .pending) continue;
        try std.testing.expect(progress == .complete);
        try std.testing.expectEqualStrings(max_path, parser.operation().open);
        break;
    }
}

test "shell command and stdin writers propagate cancellation before the rest of the descriptor is read" {
    const Stop = struct {
        pub fn writeAll(_: *@This(), _: []const u8) !void {
            return error.Cancelled;
        }
    };
    var stop: Stop = .{};
    var source: TestSource = .{ .bytes = run_prefix ++ "\"cmd\":\"cat\",\"stdin\":\"input\"}" };
    try std.testing.expectError(error.Cancelled, writeBashCommand(&source, &stop));
    try std.testing.expect(source.position < source.bytes.len);
    source.position = 0;
    try std.testing.expectError(error.Cancelled, writeBashStdin(&source, &stop));
    try std.testing.expect(source.position < source.bytes.len);
}

test "shell stdin rejects invalid UTF-8 without coercion" {
    for ([_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82", "\x80", "\\ud800" }) |invalid| {
        var buffer: [256]u8 = undefined;
        var source = TestSource{ .bytes = try std.fmt.bufPrint(&buffer, "{{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Read input\",\"cmd\":\"cat\",\"stdin\":\"{s}\",\"timeout_ms\":null}}", .{invalid}) };
        try std.testing.expect(!try validBashArguments(&source));
    }
}

test "rejected shell arguments name what is wrong" {
    const cases = [_]struct { []const u8, BashProblem }{
        .{ "", .malformed_json },
        .{ "{", .malformed_json },
        .{ "[]", .malformed_json },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\"} x", .malformed_json },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",}", .malformed_json },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"cwd\":\"/\"}", .unknown_field },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"a_field_name_longer_than_sixteen\":1}", .unknown_field },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"cmd\":\"false\"}", .duplicate_field },
        .{ run_prefix ++ "\"description\":\"Run tests\"}", .missing_cmd },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":7}", .cmd_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"a\\u0000b\"}", .cmd_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"\\ud83d\\n\"}", .cmd_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"\\ud83d\\q\"}", .malformed_json },
        .{ run_prefix ++ "\"description\":,\"cmd\":\"true\"}", .malformed_json },
        .{ run_prefix ++ "\"description\":nope,\"cmd\":\"true\"}", .malformed_json },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"description\":\"Read files\"}", .duplicate_field },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"stdin\":42}", .stdin_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"stdin\":\"\xff\"}", .stdin_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"timeout_ms\":0}", .timeout_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"timeout_ms\":1.5}", .timeout_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"timeout_ms\":\"5\"}", .timeout_invalid },
        .{ run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"timeout_ms\":9223372036854775808}", .timeout_invalid },
    };
    for (cases) |case| {
        var source = TestSource{ .bytes = case[0] };
        const check = try checkBashArguments(&source);
        errdefer std.debug.print("arguments: {s}\n", .{case[0]});
        try std.testing.expectEqual(BashCheck{ .rejected = case[1] }, check);
    }
    for ([_][]const u8{
        run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\"}",
        run_prefix ++ "\"description\":\"Run tests\",\"cmd\":\"true\",\"stdin\":null,\"timeout_ms\":null}",
    }) |arguments| {
        var source = TestSource{ .bytes = arguments };
        try std.testing.expect(try checkBashArguments(&source) == .accepted);
    }
}

test "an invalid-arguments result tells the model what was wrong" {
    var buffer: [192]u8 = undefined;
    var name = struct {
        pub fn next(_: *@This()) !?u8 {
            return error.TestUnexpectedNameRead;
        }
    }{};
    const cases = [_]struct { BashProblem, []const u8 }{
        .{ .malformed_json, "Invalid arguments for tool 'shell': the arguments are not one well-formed JSON object." },
        .{ .unknown_field, "Invalid arguments for tool 'shell': only operation, id, directory, cmd, description, stdin and timeout_ms are accepted." },
        .{ .duplicate_field, "Invalid arguments for tool 'shell': a field appears more than once." },
        .{ .operation_invalid, "Invalid arguments for tool 'shell': operation must be open, configure, run or close." },
        .{ .id_invalid, "Invalid arguments for tool 'shell': id must be 32 lowercase hexadecimal digits." },
        .{ .directory_invalid, std.fmt.comptimePrint("Invalid arguments for tool 'shell': directory must be an absolute UTF-8 path of at most {d} bytes with no NUL characters.", .{std.posix.PATH_MAX}) },
        .{ .unexpected_field, "Invalid arguments for tool 'shell': a field is not allowed for this operation." },
        .{ .missing_cmd, "Invalid arguments for tool 'shell': cmd is required." },
        .{ .cmd_invalid, "Invalid arguments for tool 'shell': cmd must be a string of UTF-8 text with no NUL characters." },
        .{ .stdin_invalid, "Invalid arguments for tool 'shell': stdin must be a string of UTF-8 text." },
        .{ .timeout_invalid, "Invalid arguments for tool 'shell': timeout_ms must be an integer from 1 to 9223372036854775807." },
    };
    comptime std.debug.assert(cases.len == std.enums.values(BashProblem).len);
    for (cases) |case| {
        const facts: CallFacts = .{ .tool = shell_record, .bash = .{ .rejected = case[0] } };
        try std.testing.expectEqualStrings(case[1], try rejectionResult(.invalid_arguments, &facts, &name, shell_record.name.len, @splat(0), &buffer));
    }
}

test "TPR-6 a shell run is accepted whatever its description says, and saves it as one tidy line or none" {
    const parser = @import("call_classification.zig");
    const sink = struct {
        pub fn writeAll(_: *@This(), _: []const u8) !void {}
    };
    const long_a = @as([250]u8, @splat('a'));
    const blanks_first = @as([250]u8, @splat(' ')) ++ "Run tests";
    const split_scalar = @as([199]u8, @splat(' ')) ++ "\xc3\xa9x";
    const cut_scalar = @as([199]u8, @splat('a')) ++ "\xc3\xa9";
    const cut_in_blanks = "x" ++ @as([198]u8, @splat(' ')) ++ "\xc3\xa9y";
    const cases = [_]struct { arguments: []const u8, label: ?[]const u8 = null, problem: ?BashProblem = null }{
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"Run parser tests\",\"timeout_ms\":null}", .label = "Run parser tests" },
        .{ .arguments = run_prefix ++ "\"description\":\"Run parser tests\",\"cmd\":\"true\"}", .label = "Run parser tests" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\"}" },
        .{ .arguments = run_prefix ++ "\"timeout_ms\":5,\"cmd\":\"true\"}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":null}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\"}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"   \"}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"  Run   tests\\nnow  \"}", .label = "Run tests now" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"line\\rnext\\u2028more\"}", .label = "line next more" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"a\\u0000b\"}", .label = "a\u{fffd}b" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"a\xffb\"}", .label = "a\u{fffd}b" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"x\\ud800\"}", .label = "x\u{fffd}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\\ud800y\"}", .label = "\u{fffd}y" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\\udc00\"}", .label = "\u{fffd}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\\ud800\\n\"}", .label = "\u{fffd}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\\ud800\\ud83d\\ude00\"}", .label = "\u{fffd}\u{1f600}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"\\ud83d\\ude00\"}", .label = "\u{1f600}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"" ++ long_a ++ "\"}", .label = &@as([100]u8, @splat('a')) },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"" ++ blanks_first ++ "\"}", .label = "Run tests" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"" ++ split_scalar ++ "\"}", .label = "\u{e9}x" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"" ++ cut_scalar ++ "\"}", .label = &@as([100]u8, @splat('a')) },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"" ++ cut_in_blanks ++ "\"}", .label = "x" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":42}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":-1.5e3}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":{}}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":true}" },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":[]}" },
        .{ .arguments = run_prefix ++ "\"description\":42,\"cmd\":\"true\"}" },
        .{ .arguments = run_prefix ++ "\"description\" : { \"a\" : [ 1, \"}\\\"]\" , {\"b\":null} ] } , \"cmd\" : \"true\" , \"timeout_ms\" : 5 }" },
        .{ .arguments = run_prefix ++ "\"description\":[\"x\"],\"cmd\":\"true\",\"description\":\"y\"}", .problem = .duplicate_field },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":42,\"description\":\"y\"}", .problem = .duplicate_field },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":}", .problem = .malformed_json },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":,\"x\":1}", .problem = .malformed_json },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":[}", .problem = .malformed_json },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":{\"a\":1}", .problem = .malformed_json },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":42} x", .problem = .malformed_json },
        .{ .arguments = run_prefix ++ "\"description\":42}", .problem = .missing_cmd },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":null,\"description\":\"x\"}", .problem = .duplicate_field },
        .{ .arguments = run_prefix ++ "\"cmd\":\"true\",\"description\":\"x\",\"description\":null}", .problem = .duplicate_field },
    };
    for (cases) |case| for ([_]usize{ 4096, 1 }) |chunk| {
        var source = TestSource{ .bytes = case.arguments };
        var machine: parser.BashParser = .{};
        var discard: sink = .{};
        errdefer std.debug.print("arguments: {s} chunk: {d}\n", .{ case.arguments, chunk });
        const progress = while (true) {
            const step = try machine.advance(&source, &discard, &discard, chunk);
            if (step != .pending) break step;
        };
        if (case.problem) |problem| {
            try std.testing.expectEqual(BashProblem, @TypeOf(problem));
            try std.testing.expect(progress == .invalid and progress.invalid == problem);
            continue;
        }
        try std.testing.expect(progress == .complete);
        const facts: CallFacts = .{ .tool = shell_record, .bash = .{ .accepted = progress.complete } };
        if (case.label) |label| {
            try std.testing.expectEqualStrings(label, facts.label().?);
        } else {
            try std.testing.expect(facts.label() == null);
        }
    };
}

test "every provider-run tool the Host offers is run by some provider" {
    for (std.meta.tags(Tool)) |tool| {
        const offered = record(tool);
        if (offered.owner != .provider) continue;
        var run = false;
        for (std.enums.values(protocol.Provider)) |provider| run = run or provider.runsTool(offered.name);
        try std.testing.expect(run);
    }
}

test "MCP calls check only one JSON object and derive their runner" {
    const Source = struct {
        bytes: []const u8,
        position: usize = 0,
        pub fn next(self: *@This()) !?u8 {
            if (self.position == self.bytes.len) return null;
            defer self.position += 1;
            return self.bytes[self.position];
        }
    };
    const records = [_]Record{.{ .name = "fetch_page", .owner = .mcp, .server = "docs" }};
    const offered: Offered = .{ .rui = "shell", .mcp = "fetch_page" };
    try std.testing.expectEqual(Runner.mcp, runnerOf(&records[0]));
    try std.testing.expectEqual(Runner.bash, runnerOf(&shell_record));
    const Case = struct { arguments: []const u8, valid: bool };
    for ([_]Case{
        .{ .arguments = "{}", .valid = true },
        .{ .arguments = " {\"anything\":[true,false,null,-1.2e+3,{},[]],\"text\":\"é\\uD83D\\uDE00\"} \n", .valid = true },
        .{ .arguments = "{\"rui_call_description\":42,\"duplicate\":1,\"duplicate\":2}", .valid = true },
        .{ .arguments = "", .valid = false },
        .{ .arguments = "{", .valid = false },
        .{ .arguments = "[]", .valid = false },
        .{ .arguments = "{}{}", .valid = false },
        .{ .arguments = "{\"x\":01}", .valid = false },
        .{ .arguments = "{\"x\":1,}", .valid = false },
        .{ .arguments = "{\"x\":\"\\uD800\"}", .valid = false },
        .{ .arguments = "{\"x\":\"\\uDC00\"}", .valid = false },
        .{ .arguments = "{\"x\":\"\xff\"}", .valid = false },
    }) |case| {
        var name: Source = .{ .bytes = "fetch_page" };
        var arguments: TestSource = .{ .bytes = case.arguments };
        const facts = try inspectCall(&name, name.bytes.len, &arguments, &offered);
        try std.testing.expectEqual(if (case.valid) @as(?protocol.ProposalRejection, null) else .invalid_arguments, classifyCall(&facts));
        if (!case.valid) {
            var buffer: [192]u8 = undefined;
            try std.testing.expectEqualStrings("Invalid arguments for tool 'fetch_page': the arguments are not one well-formed JSON object.", try rejectionResult(.invalid_arguments, &facts, &name, name.bytes.len, undefined, &buffer));
        }
    }
}

test "find_tools is a core tool and settlement defers its words check" {
    const Name = struct {
        at: usize = 0,
        pub fn next(self: *@This()) !?u8 {
            const bytes = "find_tools";
            if (self.at == bytes.len) return null;
            defer self.at += 1;
            return bytes[self.at];
        }
    };
    for ([_][]const u8{ "{}", "{", "[]", "{\"words\":false}", "{\"words\":\"shell\"}" }) |bytes| {
        var name: Name = .{};
        var arguments: core_tools.SliceSource = .{ .bytes = bytes };
        const offered = Offered{ .rui = "find_tools" };
        const facts = try inspectCall(&name, "find_tools".len, &arguments, &offered);
        try std.testing.expectEqualStrings(find_tools_record.name, facts.tool.?.name);
        try std.testing.expectEqual(Runner.core, runnerOf(&facts.tool.?));
        try std.testing.expect(facts.find_tools and facts.bash == null and facts.message_agent == null);
        try std.testing.expect(facts.label() == null and facts.subject() == null);
        name = .{};
        arguments = .{ .bytes = bytes };
        const hidden = Offered{};
        const unknown = try inspectCall(&name, "find_tools".len, &arguments, &hidden);
        try std.testing.expect(unknown.tool == null and unknown.find_tools);
    }
    try std.testing.expectEqual(Runner.core, runnerOf(&find_tools_record));
}

test "stop_action honors the offered core record and defers argument checks" {
    for ([_][]const u8{ "{\"action\":\"42\"}", "{\"session\":\"k7m2qx\"}", "not JSON" }) |text| {
        var name: TestSource = .{ .bytes = "stop_action" };
        var arguments: TestSource = .{ .bytes = text };
        const offered: Offered = .{ .rui = "stop_action" };
        const facts = try inspectCall(&name, "stop_action".len, &arguments, &offered);
        try std.testing.expectEqual(@as(?protocol.ProposalRejection, null), classifyCall(&facts));
        try std.testing.expectEqual(Runner.core, runnerOf(&facts.tool.?));
        try std.testing.expect(facts.label() == null and facts.subject() == null);
        name = .{ .bytes = "stop_action" };
        arguments = .{ .bytes = text };
        const excluded: Offered = .{ .rui = "read_transcript" };
        const refused = try inspectCall(&name, "stop_action".len, &arguments, &excluded);
        try std.testing.expectEqual(@as(?protocol.ProposalRejection, .unknown_tool), classifyCall(&refused));
    }
}

test "read_image classification uses offered built-in records and typed path arguments" {
    const Name = struct {
        at: usize = 0,
        pub fn next(self: *@This()) !?u8 {
            const name = read_image_record.name;
            if (self.at == name.len) return null;
            defer self.at += 1;
            return name[self.at];
        }
    };
    const Case = struct { arguments: []const u8, offered: bool = true, rejection: ?protocol.ProposalRejection = null };
    for ([_]Case{
        .{ .arguments = "{\"path\":\"pixel.png\"}", .rejection = .invalid_arguments },
        .{ .arguments = "{\"path\":\"/tmp/pixel.jpg\"}" },
        .{ .arguments = "{}", .rejection = .invalid_arguments },
        .{ .arguments = "{\"path\":null}", .rejection = .invalid_arguments },
        .{ .arguments = "{\"path\":\"https://example.com/image.png\"}", .rejection = .invalid_arguments },
        .{ .arguments = "{\"path\":\"/tmp/pixel.png\"}", .offered = false, .rejection = .unknown_tool },
    }) |case| {
        var name: Name = .{};
        var arguments: TestSource = .{ .bytes = case.arguments };
        const offered: Offered = .{ .rui = if (case.offered) read_image_record.name else "" };
        const facts = try inspectCall(&name, read_image_record.name.len, &arguments, &offered);
        try std.testing.expectEqual(case.rejection, classifyCall(&facts));
        if (case.rejection == null) {
            try std.testing.expectEqual(Runner.read_image, runnerOf(&facts.tool.?));
            try std.testing.expect(facts.label() == null and facts.subject() == null);
        }
    }
}

test "PRW-13 watcher classification honors the frozen offer and strict arguments" {
    const Case = struct { text: []const u8, offered: bool = true, rejected: ?protocol.ProposalRejection = null };
    const name_text = "watch_github";
    for ([_]Case{
        .{ .text = "{\"describe\":{}}" },
        .{ .text = "{\"url\":\"https://github.com/org/repo/issues/42\",\"only\":[\"issues\"]}" },
        .{ .text = "{\"url\":\"https://github.com/org/repo/issues/42\",\"describe\":{}}", .rejected = .invalid_arguments },
        .{ .text = "{\"url\":\"https://github.com/org/repo/pull/42\"}" },
        .{ .text = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"octocat\"}" },
        .{ .text = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":null}", .rejected = .invalid_arguments },
        .{ .text = "{\"url\":\"https://github.com.evil/org/repo/pull/42\"}", .rejected = .invalid_arguments },
        .{ .text = "{\"url\":\"https://github.com/org/repo/pull/42\"}", .offered = false, .rejected = .unknown_tool },
    }) |case| {
        var name: TestSource = .{ .bytes = name_text };
        var arguments: TestSource = .{ .bytes = case.text };
        const offered: Offered = .{ .rui = if (case.offered) name_text else "" };
        const facts = try inspectCall(&name, name_text.len, &arguments, &offered);
        try std.testing.expectEqual(case.rejected, classifyCall(&facts));
        if (case.rejected == null) {
            try std.testing.expectEqual(Runner.github_pr_watch, runnerOf(&facts.tool.?));
            try std.testing.expect(facts.label() == null and facts.subject() == null);
        }
    }
}
