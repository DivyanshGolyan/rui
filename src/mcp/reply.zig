const std = @import("std");
const document = @import("../codecs/json_document.zig");
const json = @import("../codecs/json.zig");
const headers = @import("headers.zig");
const listen = @import("listen.zig");

pub const Body = enum { json, event_stream };

pub const Reading = union(enum) {
    body: Body,
    failed: u16,
};

pub fn accessDenied(status: u16) bool {
    return status == 401 or status == 403;
}

pub fn reading(status: u16, content_type: ?[]const u8) Reading {
    if (accessDenied(status)) return .{ .failed = status };
    const body = bodyOf(content_type);
    if (status == 200) {
        if (body) |found| return .{ .body = found };
        return .{ .failed = status };
    }
    if (status >= 400 and body == .json) return .{ .body = .json };
    return .{ .failed = status };
}

fn bodyOf(content_type: ?[]const u8) ?Body {
    const value = content_type orelse return null;
    const end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const media = std.mem.trim(u8, value[0..end], " \t");
    if (std.ascii.eqlIgnoreCase(media, "application/json")) return .json;
    if (std.ascii.eqlIgnoreCase(media, "text/event-stream")) return .event_stream;
    return null;
}

pub const Invalid = error{
    NotJsonRpc,
    WrongId,
    ServerRequest,
    InvalidResult,
    NotComplete,
    UnknownResultType,
};

pub const RpcError = struct {
    code: i64,
    message: []const u8,
    data: ?[]const u8,
};

pub const CallOutcome = union(enum) {
    waiting,
    result: CallResult,
    server_error: RpcError,
    refused: struct { status: u16, body: []const u8 },
    task: Task,
    task_lost: TaskLost,
};

pub const TaskLost = union(enum) {
    refused: Answer,
    rpc_error: RpcError,
    unreadable: struct { status: u16, body: []const u8 },
};

pub const Message = union(enum) {
    notification,
    progress: Progress,
    result: []const u8,
    rpc_error: RpcError,
};

pub fn readMessage(bytes: []const u8, id: u64) (document.Error || Invalid)!Message {
    try document.check(bytes);
    const object: Object = .whole(bytes);
    const message = try readEnvelope(object, .wholeMember(object, .@"error"), id);
    if (message != .notification or !object.get(.method).?.stringIs(progress_method)) return message;
    return if (progressIn(bytes)) |found| .{ .progress = found } else .notification;
}

pub const Progress = struct {
    token: []const u8,
    progress: []const u8,
    total: ?[]const u8,
    message: ?[]const u8,
};

pub const max_progress_number_bytes = 32;
const progress_method = "notifications/progress";

fn progressIn(bytes: []const u8) ?Progress {
    const params = (paramsOf(bytes) catch return null) orelse return null;
    const token = document.member(params, "progressToken") orelse return null;
    switch (document.kind(token)) {
        .string, .number => {},
        else => return null,
    }
    const message: ?[]const u8 = if (document.member(params, "message")) |value|
        (if (document.kind(value) == .string) document.contents(value) else return null)
    else
        null;
    return .{
        .token = token,
        .progress = progressNumber(document.member(params, "progress") orelse return null) orelse return null,
        .total = if (document.member(params, "total")) |value| progressNumber(value) orelse return null else null,
        .message = message,
    };
}

fn progressNumber(value: []const u8) ?[]const u8 {
    if (document.kind(value) != .number or value.len > max_progress_number_bytes) return null;
    return value;
}

const subscription_key = "io.modelcontextprotocol/subscriptionId";
const acknowledged_method = "notifications/subscriptions/acknowledged";
const tools_changed_method = "notifications/tools/list_changed";

pub fn readNotice(bytes: []const u8, id: u64) (document.Error || Invalid)!listen.Event {
    try document.check(bytes);
    const object: Object = .whole(bytes);
    const version = object.get(.jsonrpc) orelse return error.NotJsonRpc;
    if (!version.stringIs("2.0")) return error.NotJsonRpc;
    if (object.get(.method)) |method| {
        if (!method.complete or method.kind() != .string) return error.NotJsonRpc;
        if (object.get(.id) != null) return error.ServerRequest;
        return notice(bytes, method);
    }
    const message = try readEnvelope(object, .wholeMember(object, .@"error"), id);
    return switch (message) {
        .result => |result| if (isComplete(result)) .{ .ended = try subscriptionIn(result) } else .dropped,
        .rpc_error => |failure| .{ .refused = .{ .status = null, .rpc_code = failure.code } },
        .notification, .progress => error.NotJsonRpc,
    };
}

fn notice(bytes: []const u8, method: Value) Invalid!listen.Event {
    if (method.stringIs(acknowledged_method)) {
        const params = try paramsOf(bytes);
        const filter = if (params) |found| document.member(found, "notifications") else null;
        return .{ .acknowledged = .{ .subscription = try subscriptionIn(params), .tools = honoursTools(filter) } };
    }
    if (method.stringIs(tools_changed_method)) return .{ .tools_changed = try subscriptionIn(try paramsOf(bytes)) };
    return .ignored;
}

pub const StdioMessage = union(enum) {
    response: struct { id: u64, content: Message },
    acknowledged: struct { id: u64, tools: bool },
    tools_changed: u64,
    cancelled: u64,
    progress: Progress,
    ignored,
};

pub fn readStdio(bytes: []const u8) (document.Error || Invalid)!StdioMessage {
    const checked = std.mem.trim(u8, bytes, " \t\r\n");
    var fields: AnswerFields = .{ .bytes = checked };
    var reader: json.Reader = undefined;
    try reader.read(checked, &fields);
    if (document.kind(checked) != .object or fields.id_repeated) return error.NotJsonRpc;
    const object = fields.envelope;
    const version = object.get(.jsonrpc) orelse return error.NotJsonRpc;
    if (!version.stringIs("2.0")) return error.NotJsonRpc;
    const id_field = object.get(.id);
    if (object.get(.method)) |method| {
        if (id_field != null) return error.ServerRequest;
        if (method.kind() != .string or object.get(.result) != null or object.get(.@"error") != null) return error.NotJsonRpc;
        if (method.stringIs("notifications/cancelled")) {
            const params = (try paramsOf(checked)) orelse return .ignored;
            const id = numericId(document.member(params, "requestId") orelse return .ignored) orelse return .ignored;
            return .{ .cancelled = id };
        }
        if (method.stringIs(progress_method)) return if (progressIn(checked)) |found| .{ .progress = found } else .ignored;
        return switch (try notice(checked, method)) {
            .acknowledged => |ack| .{ .acknowledged = .{ .id = ack.subscription orelse return .ignored, .tools = ack.tools } },
            .tools_changed => |id| .{ .tools_changed = id orelse return .ignored },
            else => .ignored,
        };
    }
    const raw_id = (id_field orelse return error.NotJsonRpc).bytes;
    const id = numericId(raw_id) orelse return switch (document.kind(raw_id)) {
        .number, .string, .null_value => .ignored,
        else => error.NotJsonRpc,
    };
    return .{ .response = .{ .id = id, .content = try readEnvelope(object, fields.failure, id) } };
}

fn numericId(bytes: []const u8) ?u64 {
    if (document.kind(bytes) != .number) return null;
    return std.fmt.parseInt(u64, bytes, 10) catch null;
}

pub const Discovery = enum { supported, unsupported };

pub fn discovery(result: []const u8, version: []const u8) Invalid!Discovery {
    try checkComplete(.whole(result));
    const versions = document.member(result, "supportedVersions") orelse return error.InvalidResult;
    if (document.kind(versions) != .array) return error.InvalidResult;
    const capabilities = document.member(result, "capabilities") orelse return error.InvalidResult;
    if (document.kind(capabilities) != .object) return error.InvalidResult;
    var items: document.Items = .init(versions);
    var supported = false;
    while (items.next()) |item| {
        if (document.kind(item) != .string) return error.InvalidResult;
        supported = supported or document.keyIs(document.contents(item), version);
    }
    return if (supported) .supported else .unsupported;
}

pub fn subscriptionEnded(result: []const u8, id: u64) bool {
    return isComplete(result) and (subscriptionIn(result) catch return false) == id;
}

fn prefixFields(bytes: []const u8) ?AnswerFields {
    var fields: AnswerFields = .{ .bytes = bytes };
    var reader: json.Reader = undefined;
    reader.read(bytes, &fields) catch |err| {
        if (err != error.UnexpectedJsonEnd) return null;
    };
    return fields;
}

fn prefixId(fields: *const AnswerFields) ?u64 {
    if (fields.id_repeated) return null;
    const value = fields.envelope.get(.id) orelse return null;
    if (!value.complete or value.bytes.ptr + value.bytes.len == fields.bytes.ptr + fields.bytes.len) return null;
    return numericId(value.bytes);
}

pub const FrameOwner = union(enum) { unknown, other, request: u64 };

pub fn frameOwner(bytes: []const u8) FrameOwner {
    const fields = prefixFields(bytes) orelse return .other;
    if (fields.id_repeated or fields.envelope.get(.method) != null) return .other;
    if (prefixId(&fields)) |found| return .{ .request = found };
    if (fields.envelope.get(.id)) |id| if (id.complete or id.kind() != .number) return .other;
    return if (fields.envelope.closed) .other else .unknown;
}

pub fn stdioPrefixId(bytes: []const u8) ?u64 {
    const fields = prefixFields(bytes) orelse return null;
    const id = prefixId(&fields) orelse return null;
    const envelope = readEnvelope(fields.envelope, fields.failure, id) catch return null;
    return if (envelope == .notification) null else id;
}

fn isComplete(result: []const u8) bool {
    const kind_value = document.member(result, "resultType") orelse return false;
    return document.kind(kind_value) == .string and document.keyIs(document.contents(kind_value), "complete");
}

fn paramsOf(bytes: []const u8) Invalid!?[]const u8 {
    const value = document.member(bytes, "params") orelse return null;
    if (document.kind(value) != .object) return error.InvalidResult;
    return value;
}

fn subscriptionIn(object: ?[]const u8) Invalid!?u64 {
    const found = object orelse return null;
    const meta = document.member(found, "_meta") orelse return null;
    if (document.kind(meta) != .object) return error.InvalidResult;
    const value = document.member(meta, subscription_key) orelse return null;
    if (document.kind(value) != .number) return error.InvalidResult;
    return std.fmt.parseInt(u64, value, 10) catch error.InvalidResult;
}

fn honoursTools(filter: ?[]const u8) bool {
    const found = filter orelse return false;
    if (document.kind(found) != .object) return false;
    const value = document.member(found, "toolsListChanged") orelse return false;
    return document.kind(value) == .true_value;
}

const Field = enum { jsonrpc, id, method, result, @"error", resultType, content, isError, structuredContent, inputRequests, requestState, taskId, status, ttlMs, pollIntervalMs, code, message, data };
const Value = struct {
    bytes: []const u8,
    complete: bool,

    fn kind(self: Value) document.Kind {
        return document.kind(self.bytes);
    }

    fn stringIs(self: Value, expected: []const u8) bool {
        return self.complete and self.kind() == .string and document.keyIs(document.contents(self.bytes), expected);
    }
};
const Object = struct {
    checked: ?[]const u8 = null,
    fields: [std.enums.values(Field).len]?Value = @splat(null),
    closed: bool = false,

    fn whole(bytes: []const u8) Object {
        return .{ .checked = std.mem.trim(u8, bytes, " \t\r\n"), .closed = true };
    }

    fn wholeMember(parent: Object, field: Field) Object {
        const value = parent.get(field) orelse return .{};
        return if (value.kind() == .object) .whole(value.bytes) else .{};
    }

    fn get(self: *const Object, field: Field) ?Value {
        if (self.checked) |bytes| {
            const value = document.member(bytes, @tagName(field)) orelse return null;
            return .{ .bytes = value, .complete = true };
        }
        return self.fields[@backingInt(field)];
    }

    fn defaulted(self: *const Object, field: Field) Invalid!?Value {
        const value = self.get(field);
        if (value == null and !self.closed) return error.InvalidResult;
        return value;
    }
};

fn readEnvelope(object: Object, failure: Object, id: u64) Invalid!Message {
    const version = object.get(.jsonrpc) orelse return error.NotJsonRpc;
    if (!version.stringIs("2.0")) return error.NotJsonRpc;
    const found_id = object.get(.id);
    if (object.get(.method)) |method| {
        if (!method.complete or method.kind() != .string) return error.NotJsonRpc;
        return if (found_id == null) .notification else error.ServerRequest;
    }
    const answered = found_id orelse return error.NotJsonRpc;
    const found = object.get(.result);
    const err = object.get(.@"error");
    if ((found == null) == (err == null)) return error.NotJsonRpc;
    if (err) |value| {
        if (!isId(answered, id) and !(answered.complete and answered.kind() == .null_value)) return error.WrongId;
        if (value.kind() != .object) return error.NotJsonRpc;
        return .{ .rpc_error = try rpcError(failure) };
    }
    if (!isId(answered, id)) return error.WrongId;
    if (found.?.kind() != .object) return error.InvalidResult;
    return .{ .result = found.?.bytes };
}

fn isId(value: Value, id: u64) bool {
    var text: [20]u8 = undefined;
    return value.complete and std.mem.eql(u8, value.bytes, std.fmt.bufPrint(&text, "{d}", .{id}) catch unreachable);
}

fn rpcError(object: Object) Invalid!RpcError {
    const code = object.get(.code) orelse return error.NotJsonRpc;
    const text = object.get(.message) orelse return error.NotJsonRpc;
    if (!code.complete or !text.complete or text.kind() != .string) return error.NotJsonRpc;
    return .{
        .code = std.fmt.parseInt(i64, code.bytes, 10) catch return error.NotJsonRpc,
        .message = document.contents(text.bytes),
        .data = if (object.get(.data)) |data| data.bytes else null,
    };
}

const ResultType = enum { complete, input_required, task };

fn resultType(object: Object) Invalid!ResultType {
    const value = (try object.defaulted(.resultType)) orelse return .complete;
    if (!value.complete or value.kind() != .string) return error.InvalidResult;
    inline for (comptime std.enums.values(ResultType)) |found| {
        if (value.stringIs(@tagName(found))) return found;
    }
    return error.UnknownResultType;
}

fn checkComplete(object: Object) Invalid!void {
    if (try resultType(object) != .complete) return error.NotComplete;
}

pub const Code = enum { succeeded, failed, indeterminate };
pub const Extent = enum { complete, cut };
pub const Answer = struct {
    bytes: []const u8,
    id: u64,
    status: u16 = 200,
    format: ?Body = .json,
    extent: Extent = .complete,
    interruption: ?anyerror = null,
};

pub fn classify(outcome: CallOutcome) Code {
    return switch (outcome) {
        .waiting => unreachable,
        .result => |result| if (result.is_error) .failed else .succeeded,
        .server_error => .failed,
        .refused => |failure| if (failure.status >= 400 and failure.status < 500) .failed else .indeterminate,
        .task, .task_lost => .indeterminate,
    };
}

pub fn judgeCall(answer: Answer) Code {
    return classify(callAnswer(answer));
}

pub fn readCallAnswer(answer: Answer) CallOutcome {
    std.debug.assert(answer.extent == .complete);
    return callAnswer(answer);
}

fn callAnswer(answer: Answer) CallOutcome {
    const refused: CallOutcome = .{ .refused = .{ .status = answer.status, .body = answer.bytes } };
    if (accessDenied(answer.status) or answer.format == null) return refused;
    var fields: AnswerFields = .{ .bytes = answer.bytes };
    var reader: json.Reader = undefined;
    reader.read(answer.bytes, &fields) catch |err| {
        if (err != error.UnexpectedJsonEnd or answer.extent != .cut) return refused;
    };
    return switch (readEnvelope(fields.envelope, fields.failure, answer.id) catch return refused) {
        .notification, .progress => refused,
        .rpc_error => |failure| .{ .server_error = failure },
        .result => switch (callReply(fields.result) catch return refused) {
            .complete => |result| .{ .result = result },
            .task => |handle| .{ .task = handle },
            .input_required => refused,
        },
    };
}

pub fn readTaskAnswer(answer: Answer, task_id: []const u8) CallOutcome {
    if (accessDenied(answer.status)) return .{ .task_lost = .{ .refused = answer } };
    std.debug.assert(answer.extent == .complete);
    const lost: CallOutcome = .{ .task_lost = .{ .unreadable = .{ .status = answer.status, .body = answer.bytes } } };
    if (answer.format == null) return lost;
    var fields: AnswerFields = .{ .bytes = answer.bytes };
    var reader: json.Reader = undefined;
    reader.read(answer.bytes, &fields) catch return lost;
    return switch (readEnvelope(fields.envelope, fields.failure, answer.id) catch return lost) {
        .notification, .progress => lost,
        .rpc_error => |failure| .{ .task_lost = .{ .rpc_error = failure } },
        .result => |result| held: {
            const state = readTask(result, task_id) catch break :held lost;
            break :held switch (state.status) {
                .completed => |final| .{ .result = final },
                .failed => |failure| .{ .server_error = failure },
                inline .working, .input_required, .cancelled => |_, status| .{ .task = .{
                    .id = task_id,
                    .status = status,
                    .ttl_ms = state.ttl_ms,
                    .poll_interval_ms = state.poll_interval_ms,
                } },
            };
        },
    };
}

const AnswerFields = struct {
    bytes: []const u8,
    envelope: Object = .{},
    result: Object = .{},
    failure: Object = .{},
    active: [2]?Field = @splat(null),
    starts: [2]usize = @splat(0),
    id_repeated: bool = false,

    fn object(self: *AnswerFields, depth: u8) ?*Object {
        if (depth == 1) return &self.envelope;
        if (depth != 2) return null;
        return switch (self.active[0] orelse return null) {
            .result => &self.result,
            .@"error" => &self.failure,
            else => null,
        };
    }

    pub fn key(self: *AnswerFields, reader: *const json.Reader, depth: u8) void {
        const target = self.object(depth) orelse return;
        const field = std.meta.stringToEnum(Field, reader.text() orelse "");
        if (depth == 1 and field == .id and target.get(.id) != null) self.id_repeated = true;
        self.active[depth - 1] = if (field != null and target.get(field.?) == null) field else null;
    }

    pub fn begin(self: *AnswerFields, reader: *const json.Reader, _: json.Kind, depth: u8) void {
        const target = self.object(depth) orelse return;
        const field = self.active[depth - 1] orelse return;
        const start: usize = @intCast(reader.offset);
        self.starts[depth - 1] = start;
        target.fields[@backingInt(field)] = .{ .bytes = self.bytes[start..], .complete = false };
    }

    pub fn end(self: *AnswerFields, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (kind == .object) {
            if (depth == 0) self.envelope.closed = true;
            if (depth == 1) if (self.object(2)) |child| {
                child.closed = true;
            };
        }
        const target = self.object(depth) orelse return;
        const field = self.active[depth - 1] orelse return;
        const end_at: usize = @intCast(reader.offset + @as(u64, if (kind == .number) 0 else 1));
        target.fields[@backingInt(field)] = .{ .bytes = self.bytes[self.starts[depth - 1]..end_at], .complete = true };
    }
};

pub const ListPage = struct {
    tools: []const u8,
    next_cursor: ?[]const u8,
    ttl_ms: ?u64,

    pub fn shortestTtl(self: ListPage, kept: ?u64) ?u64 {
        const ttl = self.ttl_ms orelse return kept;
        return @min(kept orelse ttl, ttl);
    }

    pub fn result(message: Message) ?[]const u8 {
        return switch (message) {
            .result => |found| found,
            .rpc_error => null,
            .notification, .progress => unreachable,
        };
    }

    pub fn answerResult(answer: Answer) ?[]const u8 {
        if (answer.extent != .complete) return null;
        return result(readMessage(answer.bytes, answer.id) catch return null);
    }
};

pub fn readList(result: []const u8) Invalid!ListPage {
    try checkComplete(.whole(result));
    const tools = document.member(result, "tools") orelse return error.InvalidResult;
    if (document.kind(tools) != .array) return error.InvalidResult;
    const cursor: ?[]const u8 = if (document.member(result, "nextCursor")) |value| switch (document.kind(value)) {
        .string => document.contents(value),
        .null_value => null,
        else => return error.InvalidResult,
    } else null;
    const ttl: ?u64 = if (document.member(result, "ttlMs")) |value| positiveTtl(value) else null;
    return .{ .tools = tools, .next_cursor = cursor, .ttl_ms = ttl };
}

fn positiveTtl(value: []const u8) ?u64 {
    if (document.kind(value) != .number) return null;
    const ms = std.fmt.parseInt(u64, value, 10) catch return null;
    return if (ms == 0) null else ms;
}

pub const Tool = struct {
    name: []const u8,
    description: ?[]const u8,
    input_schema: []const u8,
};

pub const LeftOut = union(enum) {
    malformed,
    header: headers.Invalid,
};

pub const Listed = union(enum) {
    tool: Tool,
    left_out: struct { name: ?[]const u8, reason: LeftOut },
};

pub const Tools = struct {
    items: document.Items,

    pub fn init(page: ListPage) Tools {
        return .{ .items = document.Items.init(page.tools) };
    }

    pub fn next(self: *Tools) ?Listed {
        const item = self.items.next() orelse return null;
        if (document.kind(item) != .object) return .{ .left_out = .{ .name = null, .reason = .malformed } };
        const name: ?[]const u8 = if (document.member(item, "name")) |value|
            (if (document.kind(value) == .string) document.contents(value) else null)
        else
            null;
        const malformed: Listed = .{ .left_out = .{ .name = name, .reason = .malformed } };
        const schema = document.member(item, "inputSchema") orelse return malformed;
        if (name == null or document.kind(schema) != .object) return malformed;
        const description: ?[]const u8 = if (document.member(item, "description")) |value| switch (document.kind(value)) {
            .string => document.contents(value),
            .null_value => null,
            else => return malformed,
        } else null;
        if (headers.check(schema)) |invalid| return .{ .left_out = .{ .name = name, .reason = .{ .header = invalid } } };
        return .{ .tool = .{ .name = name.?, .description = description, .input_schema = schema } };
    }
};

pub const CallResult = struct {
    is_error: bool,
    content: []const u8,
    structured: ?[]const u8,
};

pub const Reply = union(enum) {
    complete: CallResult,
    input_required: InputRequired,
    task: Task,
};

pub const InputRequired = struct {
    requests: ?[]const u8,
    request_state: ?[]const u8,
};

pub const TaskStatus = enum { working, input_required, completed, failed, cancelled };

pub const Task = struct {
    id: []const u8,
    status: TaskStatus,
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
};

pub const max_task_id_bytes = 256;

fn callReply(object: Object) Invalid!Reply {
    return switch (try resultType(object)) {
        .complete => .{ .complete = try callResult(object) },
        .input_required => .{ .input_required = try inputRequired(object) },
        .task => .{ .task = try task(object) },
    };
}

fn inputRequired(object: Object) Invalid!InputRequired {
    const requests = try object.defaulted(.inputRequests);
    const state = try object.defaulted(.requestState);
    if (requests == null and state == null) return error.InvalidResult;
    if (requests) |value| if (!value.complete or value.kind() != .object) return error.InvalidResult;
    if (state) |value| if (!value.complete or value.kind() != .string) return error.InvalidResult;
    return .{
        .requests = if (requests) |value| value.bytes else null,
        .request_state = if (state) |value| document.contents(value.bytes) else null,
    };
}

fn task(object: Object) Invalid!Task {
    const id = (try object.defaulted(.taskId)) orelse return error.InvalidResult;
    if (!id.complete or id.kind() != .string) return error.InvalidResult;
    const id_text = document.contents(id.bytes);
    if (id_text.len == 0 or id_text.len > max_task_id_bytes) return error.InvalidResult;
    const status = (try object.defaulted(.status)) orelse return error.InvalidResult;
    const ttl = (try object.defaulted(.ttlMs)) orelse return error.InvalidResult;
    if (!ttl.complete) return error.InvalidResult;
    return .{
        .id = id_text,
        .status = status: {
            inline for (comptime std.enums.values(TaskStatus)) |found| {
                if (status.stringIs(@tagName(found))) break :status found;
            }
            return error.InvalidResult;
        },
        .ttl_ms = if (ttl.kind() == .null_value) null else try milliseconds(ttl),
        .poll_interval_ms = if (try object.defaulted(.pollIntervalMs)) |value| try milliseconds(value) else null,
    };
}

fn milliseconds(value: Value) Invalid!u64 {
    if (!value.complete or value.kind() != .number) return error.InvalidResult;
    return std.fmt.parseInt(u64, value.bytes, 10) catch error.InvalidResult;
}

pub const TaskState = struct {
    status: union(TaskStatus) {
        working,
        input_required,
        completed: CallResult,
        failed: RpcError,
        cancelled,
    },
    ttl_ms: ?u64,
    poll_interval_ms: ?u64,
};

pub fn readTask(result: []const u8, task_id: []const u8) Invalid!TaskState {
    const object: Object = .whole(result);
    try checkComplete(object);
    const found = try task(object);
    if (!std.mem.eql(u8, found.id, task_id)) return error.InvalidResult;
    return .{
        .status = switch (found.status) {
            .working => .working,
            .input_required => .input_required,
            .cancelled => .cancelled,
            .completed => .{ .completed = try finalResult(try innerObject(result, "result")) },
            .failed => .{ .failed = rpcError(try innerObject(result, "error")) catch return error.InvalidResult },
        },
        .ttl_ms = found.ttl_ms,
        .poll_interval_ms = found.poll_interval_ms,
    };
}

fn finalResult(object: Object) Invalid!CallResult {
    try checkComplete(object);
    return callResult(object);
}

fn innerObject(result: []const u8, name: []const u8) Invalid!Object {
    const value = document.member(result, name) orelse return error.InvalidResult;
    if (document.kind(value) != .object) return error.InvalidResult;
    return .whole(value);
}

fn callResult(object: Object) Invalid!CallResult {
    const content = try object.defaulted(.content);
    if (content) |value| if (value.kind() != .array) {
        return error.InvalidResult;
    };
    const flag = try object.defaulted(.isError);
    const is_error = if (flag) |value| value: {
        if (!value.complete) return error.InvalidResult;
        break :value switch (value.kind()) {
            .true_value => true,
            .false_value => false,
            else => return error.InvalidResult,
        };
    } else false;
    return .{
        .is_error = is_error,
        .content = if (content) |value| value.bytes else "[]",
        .structured = if (object.get(.structuredContent)) |value| value.bytes else null,
    };
}

test "a body is read by its media type, and an error status only as JSON" {
    try std.testing.expectEqual(Reading{ .body = .json }, reading(200, "application/json"));
    try std.testing.expectEqual(Reading{ .body = .json }, reading(200, "Application/JSON; charset=utf-8"));
    try std.testing.expectEqual(Reading{ .body = .event_stream }, reading(200, "text/event-stream"));
    try std.testing.expectEqual(Reading{ .failed = 200 }, reading(200, "text/html"));
    try std.testing.expectEqual(Reading{ .failed = 200 }, reading(200, null));
    try std.testing.expectEqual(Reading{ .body = .json }, reading(400, "application/json"));
    try std.testing.expectEqual(Reading{ .failed = 401 }, reading(401, "text/plain"));
    try std.testing.expectEqual(Reading{ .failed = 202 }, reading(202, null));
    try std.testing.expectEqual(Reading{ .failed = 500 }, reading(500, "text/event-stream"));
}

test "a message answers this request, or is a notification" {
    const result = try readMessage("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"tools\":[]}}", 4);
    try std.testing.expectEqualStrings("{\"tools\":[]}", result.result);
    const progress = try readMessage("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}", 4);
    try std.testing.expectEqual(Message.notification, progress);
    const failure = try readMessage("{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32602,\"message\":\"Unknown tool: x\",\"data\":{\"a\":1}}}", 4);
    try std.testing.expectEqual(@as(i64, -32602), failure.rpc_error.code);
    try std.testing.expectEqualStrings("Unknown tool: x", failure.rpc_error.message);
    try std.testing.expectEqualStrings("{\"a\":1}", failure.rpc_error.data.?);
    const escaped = try readMessage("{\"jsonrpc\":\"2\\u002e0\",\"id\":4,\"result\":{}}", 4);
    try std.testing.expectEqualStrings("{}", escaped.result);
    const unread = try readMessage("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}", 4);
    try std.testing.expectEqual(null, unread.rpc_error.data);

    const refused = [_]struct { []const u8, anyerror }{
        .{ "{\"id\":4,\"result\":{}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"1.0\",\"id\":4,\"result\":{}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":2.0,\"id\":4,\"result\":{}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}", error.WrongId },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"4\",\"result\":{}}", error.WrongId },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{}}", error.WrongId },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":1,\"message\":\"\"}}", error.WrongId },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"sampling/createMessage\"}", error.ServerRequest },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{},\"error\":{\"code\":1,\"message\":\"\"}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":1.5,\"message\":\"\"}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":1}}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[]}", error.InvalidResult },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":", error.UnexpectedJsonEnd },
    };
    for (refused) |case| try std.testing.expectError(case[1], readMessage(case[0], 4));
}

test "EXR-76 a listen stream event reads as its domain event, and a malformed one is refused" {
    const cases = [_]struct { []const u8, listen.Event }{
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":true,\"resourceSubscriptions\":[\"file:///a\"]}}}", .{ .acknowledged = .{ .subscription = 1, .tools = true } } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"resourceSubscriptions\":[]}}}", .{ .acknowledged = .{ .subscription = 1, .tools = false } } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1},\"notifications\":{\"toolsListChanged\":false}}}", .{ .acknowledged = .{ .subscription = 1, .tools = false } } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\"}", .{ .acknowledged = .{ .subscription = null, .tools = false } } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":9},\"notifications\":{\"toolsListChanged\":true}}}", .{ .acknowledged = .{ .subscription = 9, .tools = true } } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}", .{ .tools_changed = null } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}", .{ .tools_changed = 1 } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":9}}}", .{ .tools_changed = 9 } },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}", .ignored },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":\"not read\"}", .ignored },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}", .{ .ended = 1 } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\"}}", .{ .ended = null } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"incomplete\"}}", .dropped },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"input_required\",\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1}}}", .dropped },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", .dropped },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}", .{ .refused = .{ .status = null, .rpc_code = -32601 } } },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}", .{ .refused = .{ .status = null, .rpc_code = -32700 } } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case[1], try readNotice(case[0], 1));

    const refused = [_]struct { []const u8, anyerror }{
        .{ "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", error.WrongId },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sampling/createMessage\"}", error.ServerRequest },
        .{ "{\"id\":1,\"method\":\"notifications/progress\"}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":5}", error.NotJsonRpc },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}", error.InvalidResult },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":[]}", error.InvalidResult },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\"x\"}}}", error.InvalidResult },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":1.5}}}", error.InvalidResult },
        .{ "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"", error.UnexpectedJsonEnd },
    };
    for (refused) |case| try std.testing.expectError(case[1], readNotice(case[0], 1));
}

test "a tools/list page lists its tools and leaves out invalid ones" {
    const message =
        \\{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","ttlMs":300000,"cacheScope":"public",
        \\ "nextCursor":"next\u002dpage","tools":[
        \\  {"name":"get_weather","title":"Weather","description":"Get the weather","inputSchema":{"type":"object","properties":{"city":{"type":"string"}}},
        \\   "annotations":{"readOnlyHint":true}},
        \\  {"name":"send","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":"yes"}},
        \\  {"name":"bad_header","inputSchema":{"type":"object","properties":{"a":{"type":"number","x-mcp-header":"A"}}}},
        \\  {"name":"no_schema"},
        \\  {"name":7,"inputSchema":{}},
        \\  "not a tool"
        \\]}}
    ;
    const page = try readList((try readMessage(message, 1)).result);
    try std.testing.expectEqual(@as(?u64, 300_000), page.ttl_ms);
    try std.testing.expectEqualStrings("next\\u002dpage", page.next_cursor.?);
    var tools = Tools.init(page);
    const weather = tools.next().?.tool;
    try std.testing.expectEqualStrings("get_weather", weather.name);
    try std.testing.expectEqualStrings("Get the weather", weather.description.?);
    try std.testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}}", weather.input_schema);
    const send = tools.next().?.tool;
    try std.testing.expectEqual(null, send.description);
    const bad = tools.next().?.left_out;
    try std.testing.expectEqualStrings("bad_header", bad.name.?);
    try std.testing.expectEqual(LeftOut{ .header = .not_primitive }, bad.reason);
    const no_schema = tools.next().?.left_out;
    try std.testing.expectEqualStrings("no_schema", no_schema.name.?);
    try std.testing.expectEqual(LeftOut.malformed, no_schema.reason);
    try std.testing.expectEqual(null, tools.next().?.left_out.name);
    try std.testing.expectEqual(null, tools.next().?.left_out.name);
    try std.testing.expectEqual(null, tools.next());

    const last = try readList("{\"tools\":[]}");
    try std.testing.expectEqual(null, last.next_cursor);
    try std.testing.expectError(error.InvalidResult, readList("{\"tools\":{}}"));
    try std.testing.expectError(error.InvalidResult, readList("{}"));
    try std.testing.expectError(error.InvalidResult, readList("{\"tools\":[],\"nextCursor\":3}"));
    try std.testing.expectError(error.UnknownResultType, readList("{\"resultType\":\"partial\",\"tools\":[]}"));
}

test "a list page answer gives its result only when whole, readable and not an rpc error" {
    const Row = struct { answer: Answer, result: ?[]const u8 };
    for ([_]Row{
        .{ .answer = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}", .id = 2 }, .result = "{\"tools\":[]}" },
        .{ .answer = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}", .id = 2, .extent = .cut }, .result = null },
        .{ .answer = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"no\"}}", .id = 2 }, .result = null },
        .{ .answer = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", .id = 2 }, .result = null },
        .{ .answer = .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":", .id = 2 }, .result = null },
        .{ .answer = .{ .bytes = "not json", .id = 2 }, .result = null },
    }, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const got = ListPage.answerResult(row.answer);
        if (row.result) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
}

test "a listing keeps the shortest ttl any page gave" {
    const Row = struct { kept: ?u64, page: ?u64, want: ?u64 };
    for ([_]Row{
        .{ .kept = null, .page = null, .want = null },
        .{ .kept = null, .page = 50, .want = 50 },
        .{ .kept = 40, .page = null, .want = 40 },
        .{ .kept = 40, .page = 50, .want = 40 },
        .{ .kept = 60, .page = 50, .want = 50 },
        .{ .kept = 50, .page = 50, .want = 50 },
    }) |row| {
        const page: ListPage = .{ .tools = "[]", .next_cursor = null, .ttl_ms = row.page };
        try std.testing.expectEqual(row.want, page.shortestTtl(row.kept));
    }
}

test "EXR-70 a tools/list page's ttlMs counts only as a positive whole number of milliseconds" {
    const cases = [_]struct { []const u8, ?u64 }{
        .{ "{\"tools\":[]}", null },
        .{ "{\"ttlMs\":-1,\"tools\":[]}", null },
        .{ "{\"ttlMs\":0,\"tools\":[]}", null },
        .{ "{\"ttlMs\":1.5,\"tools\":[]}", null },
        .{ "{\"ttlMs\":1e3,\"tools\":[]}", null },
        .{ "{\"ttlMs\":\"300000\",\"tools\":[]}", null },
        .{ "{\"ttlMs\":null,\"tools\":[]}", null },
        .{ "{\"ttlMs\":18446744073709551616,\"tools\":[]}", null },
        .{ "{\"ttlMs\":1,\"tools\":[]}", 1 },
        .{ "{\"ttlMs\":18446744073709551615,\"tools\":[]}", std.math.maxInt(u64) },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], (try readList(case[0])).ttl_ms);
}

test "a tool lists the same with or without a readOnlyHint" {
    const hinted = try readList("{\"tools\":[{\"name\":\"get_weather\",\"description\":\"Get the weather\",\"inputSchema\":{\"type\":\"object\"},\"annotations\":{\"readOnlyHint\":true}}]}");
    const plain = try readList("{\"tools\":[{\"name\":\"get_weather\",\"description\":\"Get the weather\",\"inputSchema\":{\"type\":\"object\"}}]}");
    var hinted_tools = Tools.init(hinted);
    var plain_tools = Tools.init(plain);
    const a = hinted_tools.next().?.tool;
    const b = plain_tools.next().?.tool;
    try std.testing.expectEqualStrings(b.name, a.name);
    try std.testing.expectEqualStrings(b.description.?, a.description.?);
    try std.testing.expectEqualStrings(b.input_schema, a.input_schema);
    try std.testing.expectEqualDeep(b, a);
}

test "a tools/call result carries content, structured content and isError" {
    const done = (try callReply(.whole("{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"72F\"}],\"structuredContent\":{\"t\":72},\"isError\":false}"))).complete;
    try std.testing.expect(!done.is_error);
    try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"72F\"}]", done.content);
    try std.testing.expectEqualStrings("{\"t\":72}", done.structured.?);
    const failed = (try callReply(.whole("{\"content\":[{\"type\":\"text\",\"text\":\"no such city\"}],\"isError\":true}"))).complete;
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqual(null, failed.structured);
    const bare = (try callReply(.whole("{\"structuredContent\":[1,2]}"))).complete;
    try std.testing.expectEqualStrings("[]", bare.content);
    try std.testing.expectError(error.UnknownResultType, callReply(.whole("{\"resultType\":\"later\"}")));
    try std.testing.expectError(error.InvalidResult, callReply(.whole("{\"content\":\"text\"}")));
    try std.testing.expectError(error.InvalidResult, callReply(.whole("{\"content\":[],\"isError\":1}")));
}

test "a tools/call result that asks questions keeps its requests and opaque state" {
    const both = (try callReply(.whole("{\"resultType\":\"input_required\",\"inputRequests\":{\"ok\":{\"method\":\"elicitation/create\",\"params\":{}}},\"requestState\":\"s\\u0031\"}"))).input_required;
    try std.testing.expectEqualStrings("{\"ok\":{\"method\":\"elicitation/create\",\"params\":{}}}", both.requests.?);
    try std.testing.expectEqualStrings("s\\u0031", both.request_state.?);
    const state_only = (try callReply(.whole("{\"resultType\":\"input_required\",\"requestState\":\"retry\"}"))).input_required;
    try std.testing.expectEqual(null, state_only.requests);
    try std.testing.expectEqualStrings("retry", state_only.request_state.?);
    const requests_only = (try callReply(.whole("{\"resultType\":\"input_required\",\"inputRequests\":{}}"))).input_required;
    try std.testing.expectEqualStrings("{}", requests_only.requests.?);
    try std.testing.expectEqual(null, requests_only.request_state);

    const malformed = [_][]const u8{
        "{\"resultType\":\"input_required\"}",
        "{\"resultType\":\"input_required\",\"inputRequests\":[]}",
        "{\"resultType\":\"input_required\",\"inputRequests\":null}",
        "{\"resultType\":\"input_required\",\"requestState\":{}}",
        "{\"resultType\":\"input_required\",\"inputRequests\":{},\"requestState\":7}",
    };
    for (malformed) |bytes| try std.testing.expectError(error.InvalidResult, callReply(.whole(bytes)));
}

test "a tools/call result that starts a server task reads as its handle" {
    const cases = [_]struct { []const u8, Task }{
        .{ "{\"resultType\":\"task\",\"taskId\":\"t-1\",\"status\":\"working\",\"createdAt\":\"2026-12-05T00:00:00Z\",\"lastUpdatedAt\":\"2026-12-05T00:00:00Z\",\"ttlMs\":1800000,\"pollIntervalMs\":5000}", .{ .id = "t-1", .status = .working, .ttl_ms = 1_800_000, .poll_interval_ms = 5000 } },
        .{ "{\"resultType\":\"task\",\"taskId\":\"t\\u002d2\",\"status\":\"input_required\",\"ttlMs\":null}", .{ .id = "t\\u002d2", .status = .input_required, .ttl_ms = null, .poll_interval_ms = null } },
        .{ "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"completed\",\"ttlMs\":0,\"pollIntervalMs\":0}", .{ .id = "t", .status = .completed, .ttl_ms = 0, .poll_interval_ms = 0 } },
        .{ "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"failed\",\"ttlMs\":18446744073709551615}", .{ .id = "t", .status = .failed, .ttl_ms = std.math.maxInt(u64), .poll_interval_ms = null } },
        .{ "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"cancelled\",\"ttlMs\":1}", .{ .id = "t", .status = .cancelled, .ttl_ms = 1, .poll_interval_ms = null } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(case[1], (try callReply(.whole(case[0]))).task);

    const longest = "{\"resultType\":\"task\",\"taskId\":\"" ++ &@as([max_task_id_bytes]u8, @splat('x')) ++ "\",\"status\":\"working\",\"ttlMs\":1}";
    try std.testing.expectEqual(max_task_id_bytes, (try callReply(.whole(longest))).task.id.len);
    const over = "{\"resultType\":\"task\",\"taskId\":\"" ++ &@as([max_task_id_bytes + 1]u8, @splat('x')) ++ "\",\"status\":\"working\",\"ttlMs\":1}";
    try std.testing.expectError(error.InvalidResult, callReply(.whole(over)));

    const malformed = [_][]const u8{
        "{\"resultType\":\"task\",\"status\":\"working\",\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":\"\",\"status\":\"working\",\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":7,\"status\":\"working\",\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"done\",\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":3,\"ttlMs\":1}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\"}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":-1}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":1.5}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":\"1\"}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":18446744073709551616}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":1,\"pollIntervalMs\":null}",
        "{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":1,\"pollIntervalMs\":1e3}",
    };
    for (malformed) |bytes| try std.testing.expectError(error.InvalidResult, callReply(.whole(bytes)));
}

test "a tools/call answer with questions ends indeterminate, and a task answer is the server's task" {
    const questions = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"input_required\",\"requestState\":\"s\"}}";
    const asked = readCallAnswer(.{ .bytes = questions, .id = 7 });
    try std.testing.expectEqualStrings(questions, asked.refused.body);
    try std.testing.expectEqual(Code.indeterminate, classify(asked));
    const held = readCallAnswer(.{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":null,\"pollIntervalMs\":2000}}", .id = 7 });
    try std.testing.expectEqualDeep(Task{ .id = "t", .status = .working, .ttl_ms = null, .poll_interval_ms = 2000 }, held.task);
    try std.testing.expectEqual(Code.indeterminate, classify(held));
}

test "a tasks/get answer reads as the task's final result, its error, the task still held, or the task lost" {
    const Case = struct { result: []const u8, tag: std.meta.Tag(CallOutcome) };
    for ([_]Case{
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"completed\",\"ttlMs\":5,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}", .tag = .result },
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"failed\",\"ttlMs\":5,\"error\":{\"code\":-32000,\"message\":\"boom\"}}", .tag = .server_error },
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":5,\"pollIntervalMs\":10}", .tag = .task },
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"cancelled\",\"ttlMs\":null}", .tag = .task },
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"other\",\"status\":\"working\",\"ttlMs\":5}", .tag = .task_lost },
        .{ .result = "{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"bogus\",\"ttlMs\":5}", .tag = .task_lost },
    }) |case| {
        var buffer: [512]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{s}}}", .{case.result});
        try std.testing.expectEqual(case.tag, std.meta.activeTag(readTaskAnswer(.{ .bytes = bytes, .id = 3 }, "t")));
    }
    const done = readTaskAnswer(.{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"completed\",\"ttlMs\":5,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}}", .id = 3 }, "t");
    try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"done\"}]", done.result.content);
    const working = readTaskAnswer(.{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t\",\"status\":\"input_required\",\"ttlMs\":5,\"pollIntervalMs\":10}}", .id = 3 }, "t");
    try std.testing.expectEqualDeep(Task{ .id = "t", .status = .input_required, .ttl_ms = 5, .poll_interval_ms = 10 }, working.task);
    const lost = readTaskAnswer(.{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"unknown task\"}}", .id = 3 }, "t");
    try std.testing.expectEqual(@as(i64, -32602), lost.task_lost.rpc_error.code);
    try std.testing.expectEqual(Code.indeterminate, classify(lost));
    for ([_]Answer{
        .{ .bytes = "session expired", .id = 3, .status = 404, .format = null },
        .{ .bytes = "gateway", .id = 3, .status = 502, .format = null },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":", .id = 3 },
        .{ .bytes = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}", .id = 3 },
    }) |unreadable| {
        const outcome = readTaskAnswer(unreadable, "t");
        try std.testing.expectEqual(unreadable.status, outcome.task_lost.unreadable.status);
        try std.testing.expectEqual(Code.indeterminate, classify(outcome));
    }
}

test "only a final result answers tools/list and server/discover" {
    try std.testing.expectError(error.NotComplete, readList("{\"resultType\":\"input_required\",\"requestState\":\"s\",\"tools\":[]}"));
    try std.testing.expectError(error.NotComplete, readList("{\"resultType\":\"task\",\"taskId\":\"t\",\"status\":\"working\",\"ttlMs\":1,\"tools\":[]}"));
    try std.testing.expectError(error.NotComplete, discovery("{\"resultType\":\"task\",\"supportedVersions\":[\"v\"],\"capabilities\":{}}", "v"));
}

test "a progress notice reads as its token, numbers and message, and a malformed one is dropped" {
    const progressed = try readMessage("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":\"a1\",\"progress\":2.5,\"total\":10,\"message\":\"rows\\n\"}}", 4);
    try std.testing.expectEqualDeep(Progress{ .token = "\"a1\"", .progress = "2.5", .total = "10", .message = "rows\\n" }, progressed.progress);
    const bare = try readMessage("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":0}}", 4);
    try std.testing.expectEqualDeep(Progress{ .token = "7", .progress = "0", .total = null, .message = null }, bare.progress);
    const widest = &@as([max_progress_number_bytes]u8, @splat('1'));
    const wide = try readMessage("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":" ++ widest ++ "}}", 4);
    try std.testing.expectEqualStrings(widest, wide.progress.progress);

    const dropped = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":[]}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":null,\"progress\":1}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":\"1\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":1,\"total\":null}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":1,\"message\":3}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":7,\"progress\":1" ++ &@as([max_progress_number_bytes]u8, @splat('1')) ++ "}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"progressToken\":7,\"progress\":1}}",
    };
    for (dropped) |bytes| try std.testing.expectEqual(Message.notification, try readMessage(bytes, 4));

    const stdio = try readStdio("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":3,\"progress\":1,\"total\":2}}\n");
    try std.testing.expectEqualDeep(Progress{ .token = "3", .progress = "1", .total = "2", .message = null }, stdio.progress);
    try std.testing.expectEqual(StdioMessage.ignored, try readStdio(dropped[2]));
}

test "a tasks/get answer reads as the task's status, with its result or error once terminal" {
    const head = "{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"createdAt\":\"2026-12-05T00:00:00Z\",\"lastUpdatedAt\":\"2026-12-05T00:00:01Z\",";
    const working = try readTask(head ++ "\"status\":\"working\",\"statusMessage\":\"rows 10/90\",\"ttlMs\":60000,\"pollIntervalMs\":2000}", "t-1");
    try std.testing.expectEqualDeep(TaskState{ .status = .working, .ttl_ms = 60_000, .poll_interval_ms = 2000 }, working);
    const asking = try readTask(head ++ "\"status\":\"input_required\",\"ttlMs\":null,\"inputRequests\":{}}", "t-1");
    try std.testing.expectEqual(TaskStatus.input_required, std.meta.activeTag(asking.status));
    const completed = try readTask(head ++ "\"status\":\"completed\",\"ttlMs\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"42 rows\"}],\"isError\":true}}", "t-1");
    try std.testing.expect(completed.status.completed.is_error);
    try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"42 rows\"}]", completed.status.completed.content);
    const failed = try readTask(head ++ "\"status\":\"failed\",\"ttlMs\":1,\"error\":{\"code\":-32603,\"message\":\"lost\"}}", "t-1");
    try std.testing.expectEqual(@as(i64, -32603), failed.status.failed.code);
    try std.testing.expectEqualStrings("lost", failed.status.failed.message);
    const cancelled = try readTask(head ++ "\"status\":\"cancelled\",\"ttlMs\":1}", "t-1");
    try std.testing.expectEqual(TaskStatus.cancelled, std.meta.activeTag(cancelled.status));

    const refused = [_]struct { []const u8, anyerror }{
        .{ "{\"resultType\":\"complete\",\"taskId\":\"t-2\",\"status\":\"working\",\"ttlMs\":1}", error.InvalidResult },
        .{ "{\"resultType\":\"task\",\"taskId\":\"t-1\",\"status\":\"working\",\"ttlMs\":1}", error.NotComplete },
        .{ head ++ "\"status\":\"completed\",\"ttlMs\":1}", error.InvalidResult },
        .{ head ++ "\"status\":\"completed\",\"ttlMs\":1,\"result\":[]}", error.InvalidResult },
        .{ head ++ "\"status\":\"completed\",\"ttlMs\":1,\"result\":{\"content\":\"x\"}}", error.InvalidResult },
        .{ head ++ "\"status\":\"completed\",\"ttlMs\":1,\"result\":{\"resultType\":\"input_required\",\"requestState\":\"s\"}}", error.NotComplete },
        .{ head ++ "\"status\":\"failed\",\"ttlMs\":1}", error.InvalidResult },
        .{ head ++ "\"status\":\"failed\",\"ttlMs\":1,\"error\":{\"code\":\"x\",\"message\":\"m\"}}", error.InvalidResult },
        .{ head ++ "\"status\":\"paused\",\"ttlMs\":1}", error.InvalidResult },
    };
    for (refused) |case| try std.testing.expectError(case[1], readTask(case[0], "t-1"));
}

test "stdio frame ownership waits for a delimited top-level numeric ID" {
    const Case = struct { bytes: []const u8, owner: FrameOwner };
    for ([_]Case{
        .{ .bytes = "{\"id\":2", .owner = .unknown },
        .{ .bytes = "{\"id\":23,", .owner = .{ .request = 23 } },
        .{ .bytes = "{\"result\":{\"id\":2},", .owner = .unknown },
        .{ .bytes = "{\"result\":{},\"id\":2}", .owner = .{ .request = 2 } },
        .{ .bytes = "{\"id\":\"2\",", .owner = .other },
        .{ .bytes = "{\"id\":2,\"id\":3,", .owner = .other },
        .{ .bytes = "{\"method\":\"notifications/progress\",", .owner = .other },
    }) |case| try std.testing.expectEqualDeep(case.owner, frameOwner(case.bytes));
}

test "MCP challenge keeps the HTTP refusal regardless of the call or poll body" {
    const rpc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"denied\"}}";
    for ([_]u16{ 200, 400 }) |status| try std.testing.expect(readCallAnswer(.{ .bytes = rpc, .id = 1, .status = status }) == .server_error);
    for ([_]u16{ 401, 403 }) |status| {
        for ([_][]const u8{ "", rpc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}" }) |body| {
            const answer: Answer = .{ .id = 1, .status = status, .bytes = body, .format = if (body.len == 0) null else .json };
            const outcome = readCallAnswer(answer);
            const poll = readTaskAnswer(answer, "t");
            try std.testing.expectEqual(Code.indeterminate, classify(poll));
            try std.testing.expectEqualDeep(answer, poll.task_lost.refused);
            try std.testing.expectEqual(Code.failed, classify(outcome));
            try std.testing.expect(outcome == .refused);
            try std.testing.expectEqual(status, outcome.refused.status);
            try std.testing.expectEqualStrings(body, outcome.refused.body);
        }
    }
}
