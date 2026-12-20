const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const Codec = @import("provider_name.zig").Codec;
const json = @import("codecs/json.zig");
const import_transcript = @import("import_transcript.zig");
const chat_completions = @import("codecs/chat_completions.zig");
const messages = @import("codecs/messages.zig");
const responses = @import("codecs/responses.zig");

const private_read = @import("codecs/responses_clock.zig");

pub const anthropic_version = messages.anthropic_version;

fn module(comptime codec: Codec) type {
    return switch (codec) {
        .@"openai-responses/1" => Responses(.one),
        .@"openai-responses/2" => Responses(.two),
        .@"openai-client-clock/1" => Responses(.client_clock),
        .@"openai-plan-clock/1" => Responses(.plan_clock),
        .@"openai-responses/3" => Responses(.three),
        .@"open-responses/1" => Responses(.open),
        .@"anthropic-messages/1" => Messages,
        .@"openai-chat-completions/1" => ChatCompletions,
    };
}

const Messages = struct {
    pub const dialect = messages.dialect;
    pub const manifest = messages.manifest;
    pub const RequestHeader = messages.RequestHeader;
    pub const requestHeaders = messages.requestHeaders;
    pub const Encoder = messages.Encoder;
    pub const Carry = messages.Carry;
    pub const ClassifyScratch = messages.ClassifyScratch;
    pub const classify = messages.classify;
    pub const Stream = messages.Stream;
    pub const InterpretScratch = messages.InterpretScratch;
    pub const begin = messages.begin;
    pub const normalize = messages.normalize;
    pub const interpretEvent = messages.interpretEvent;
    pub const nextMember = messages.nextMember;
    pub const hostedCall = messages.hostedCall;
    pub const nextHostedTarget = messages.nextHostedTarget;
    pub const finish = messages.finish;
    pub const compacts = messages.compacts;
    pub const summarizes = messages.summarizes;
    pub const text_before_calls = messages.text_before_calls;
    pub const tool_result_images = messages.tool_result_images;
    pub const initial = messages.initial;
    pub const declaresTools = messages.declaresTools;
    pub const effortChangeRefused = messages.effortChangeRefused;
    pub const frameImport = messages.frameImport;
};

const ChatCompletions = struct {
    pub const dialect = chat_completions.dialect;
    pub const manifest = chat_completions.manifest;
    pub const RequestHeader = chat_completions.RequestHeader;
    pub const requestHeaders = chat_completions.requestHeaders;
    pub const Encoder = chat_completions.Encoder;
    pub const Carry = chat_completions.Carry;
    pub const ClassifyScratch = chat_completions.ClassifyScratch;
    pub const classify = chat_completions.classify;
    pub const Stream = chat_completions.Stream;
    pub const InterpretScratch = chat_completions.InterpretScratch;
    pub const begin = chat_completions.begin;
    pub const normalize = chat_completions.normalize;
    pub const interpretEvent = chat_completions.interpretEvent;
    pub const nextMember = chat_completions.nextMember;
    pub const hostedCall = chat_completions.hostedCall;
    pub const nextHostedTarget = chat_completions.nextHostedTarget;
    pub const finish = chat_completions.finish;
    pub const compacts = chat_completions.compacts;
    pub const summarizes = chat_completions.summarizes;
    pub const text_before_calls = chat_completions.text_before_calls;
    pub const tool_result_images = chat_completions.tool_result_images;
    pub const initial = chat_completions.initial;
    pub const declaresTools = chat_completions.declaresTools;
    pub const effortChangeRefused = chat_completions.effortChangeRefused;
    pub const frameImport = chat_completions.frameImport;
};

fn Responses(comptime version: responses.Version) type {
    return struct {
        pub const dialect: codec_abi.Dialect = if (version.codec().clientClock()) .client_clock else responses.dialect;
        pub const manifest = responses.manifest;
        pub const RequestHeader = responses.RequestHeader;
        pub const requestHeaders = responses.requestHeaders;
        pub const Encoder = responses.Encoder;
        pub const Carry = responses.Carry;
        pub const ClassifyScratch = responses.ClassifyScratch;
        pub const classify = responses.classify;
        pub const Stream = responses.Stream;
        pub const InterpretScratch = responses.InterpretScratch;
        pub fn begin(operation: codec_abi.Operation) responses.Stream {
            return responses.begin(version, operation);
        }
        pub const normalize = responses.normalize;
        pub const interpretEvent = responses.interpretEvent;
        pub const nextMember = responses.nextMember;
        pub const hostedCall = responses.hostedCall;
        pub const nextHostedTarget = responses.nextHostedTarget;
        pub const finish = responses.finish;
        pub fn frameImport(arena: std.mem.Allocator, writer: *std.Io.Writer, model: []const u8, replies: []const import_transcript.Reply) codec_abi.FrameError!void {
            return responses.frameImport(version, arena, writer, model, replies);
        }
        pub const compacts = version.compacts();
        pub const summarizes = !version.compacts();
        pub const text_before_calls = responses.text_before_calls;
        pub const tool_result_images = responses.tool_result_images;

        pub fn initial(starting_effort: ?codec_abi.Effort) responses.Carry {
            return responses.initial(version, starting_effort);
        }

        pub fn declaresTools() bool {
            return version.declaresTools();
        }

        pub fn effortChangeRefused(scratch: *const responses.ClassifyScratch, status: u16, body: []const u8) bool {
            return version.carriesEffort() and responses.effortChangeRefused(scratch, status, body);
        }
    };
}

pub fn reservedName(codec: Codec, name: []const u8) bool {
    return codec.clientClock() and private_read.reserved(name);
}

pub fn turnGuidance(codec: Codec, start: u64, buffer: []u8) error{CodecDeclined}![]const u8 {
    if (!codec.clientClock()) return error.CodecDeclined;
    return private_read.guidance(start, buffer);
}

pub fn dialect(codec: Codec) codec_abi.Dialect {
    return switch (codec) {
        inline else => |tag| module(tag).dialect,
    };
}

pub fn declaresTools(codec: Codec) bool {
    return switch (codec) {
        inline else => |tag| module(tag).declaresTools(),
    };
}

pub fn compacts(codec: Codec) bool {
    return switch (codec) {
        inline else => |tag| module(tag).compacts,
    };
}

pub fn summarizes(codec: Codec) bool {
    return switch (codec) {
        inline else => |tag| module(tag).summarizes,
    };
}

pub fn textBeforeCalls(codec: Codec) bool {
    return switch (codec) {
        inline else => |tag| module(tag).text_before_calls,
    };
}

pub fn toolResultImages(codec: Codec) bool {
    return switch (codec) {
        inline else => |tag| module(tag).tool_result_images,
    };
}

pub fn frameImport(codec: Codec, arena: std.mem.Allocator, writer: *std.Io.Writer, model: []const u8, replies: []const import_transcript.Reply) codec_abi.FrameError!void {
    return switch (codec) {
        inline else => |tag| module(tag).frameImport(arena, writer, model, replies),
    };
}

pub fn manifest(codec: Codec) *const codec_abi.Manifest {
    return switch (codec) {
        inline else => |tag| &module(tag).manifest,
    };
}

comptime {
    @setEvalBranchQuota(4000);
    for (@typeInfo(Codec).@"enum".field_names) |name| {
        const codec = module(@field(Codec, name));
        if (!codec.manifest.valid()) @compileError("codec " ++ name ++ " observes a header that is not a lowercase token");
        const headers = @typeInfo(codec.RequestHeader).@"enum".field_names;
        if (headers.len > codec_abi.max_request_headers) @compileError("codec " ++ name ++ " names more request headers than a request holds");
        for (headers) |header| if (!codec_abi.lowercaseToken(header)) @compileError("codec " ++ name ++ " names a request header that is not a lowercase token");
    }
    std.debug.assert(json.max_depth == @import("json_limits.zig").max_depth);
}

pub const Encoder = PerCodec("Encoder");

pub const Carry = PerCodec("Carry");

const codec_names = @typeInfo(Codec).@"enum".field_names;

const CodecFields = struct { names: [codec_names.len][]const u8, types: [codec_names.len]type };

fn codecFields(comptime name: []const u8) CodecFields {
    var fields: CodecFields = undefined;
    for (codec_names, &fields.names, &fields.types) |codec, *field, *T| {
        field.* = codec;
        T.* = @field(module(@field(Codec, codec)), name);
    }
    return fields;
}

fn PerCodec(comptime name: []const u8) type {
    const fields = codecFields(name);
    return @Union(.auto, Codec, &fields.names, &fields.types, &@splat(.{}));
}

fn EachCodec(comptime name: []const u8) type {
    const fields = codecFields(name);
    return @Struct(.auto, null, &fields.names, &fields.types, &@splat(.{}));
}

pub fn initialCarry(codec: Codec, starting_effort: ?codec_abi.Effort) Carry {
    return switch (codec) {
        inline else => |tag| @unionInit(Carry, @tagName(tag), module(tag).initial(starting_effort)),
    };
}

pub fn resumeFrom(carry: Carry) Encoder {
    return switch (carry) {
        inline else => |value, tag| @unionInit(Encoder, @tagName(tag), .{ .carry = value }),
    };
}

pub fn carryOf(encoder: *const Encoder) Carry {
    return switch (encoder.*) {
        inline else => |*state, tag| @unionInit(Carry, @tagName(tag), state.carry),
    };
}

pub fn encodeItem(encoder: *Encoder, header: *const codec_abi.ItemHeader, out: *codec_abi.Pieces) error{Declined}!void {
    return switch (encoder.*) {
        inline else => |*state| state.encodeItem(header, out),
    };
}

pub fn requestHeaders(codec: Codec, settings: *const codec_abi.Settings, out: *codec_abi.Headers) void {
    switch (codec) {
        inline else => |tag| module(tag).requestHeaders(settings, out),
    }
}

pub fn headerName(codec: Codec, name: u8) []const u8 {
    return switch (codec) {
        inline else => |tag| @tagName(@as(module(tag).RequestHeader, @fromBackingInt(@intCast(name)))),
    };
}

pub const ClassifyScratch = EachCodec("ClassifyScratch");

pub fn classify(codec: Codec, scratch: *ClassifyScratch, body: []const u8, out: *codec_abi.ErrorBody) void {
    switch (codec) {
        inline else => |tag| module(tag).classify(&@field(scratch, @tagName(tag)), body, out),
    }
}

pub fn effortChangeRefused(codec: Codec, scratch: *const ClassifyScratch, status: u16, body: []const u8) bool {
    return switch (codec) {
        inline else => |tag| module(tag).effortChangeRefused(&@field(scratch, @tagName(tag)), status, body),
    };
}

pub const Stream = PerCodec("Stream");

pub const InterpretScratch = EachCodec("InterpretScratch");

pub noinline fn begin(stream: *Stream, codec: Codec, operation: codec_abi.Operation) void {
    switch (codec) {
        inline else => |tag| {
            stream.* = @unionInit(Stream, @tagName(tag), undefined);
            @field(stream.*, @tagName(tag)) = module(tag).begin(operation);
        },
    }
}

pub noinline fn normalize(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized) void {
    switch (stream.*) {
        inline else => |*state, tag| module(tag).normalize(state, &@field(scratch, @tagName(tag)), data, out),
    }
}

pub fn supportsIndexed(codec: Codec) bool {
    return codec == .@"openai-chat-completions/1";
}

pub noinline fn normalizeIndexed(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized, indices: []const u64) void {
    const tag = "openai-chat-completions/1";
    chat_completions.normalizeIndexed(&@field(stream, tag), &@field(scratch, tag), data, out, indices);
}

pub noinline fn interpretEvent(stream: *Stream, scratch: *InterpretScratch, data: []const u8) codec_abi.Event {
    switch (stream.*) {
        inline else => |*state, tag| return module(tag).interpretEvent(state, &@field(scratch, @tagName(tag)), data),
    }
}

pub noinline fn nextMember(codec: Codec, data: []const u8, cursor: *codec_abi.Cursor) ?codec_abi.Member {
    return switch (codec) {
        inline else => |tag| module(tag).nextMember(data, cursor),
    };
}

pub fn hostedCall(codec: Codec, data: []const u8, item: *const codec_abi.OutputItem) codec_abi.HostedCall {
    return switch (codec) {
        inline else => |tag| module(tag).hostedCall(data, item),
    };
}

pub fn nextHostedTarget(codec: Codec, data: []const u8, call: *const codec_abi.HostedCall, cursor: *codec_abi.HostedCursor) ?codec_abi.Range {
    return switch (codec) {
        inline else => |tag| module(tag).nextHostedTarget(data, call, cursor),
    };
}

pub fn finish(stream: *const Stream) ?codec_abi.Reason {
    return switch (stream.*) {
        inline else => |*state, tag| module(tag).finish(state),
    };
}

test "each Responses version names the codec that selects it" {
    inline for (comptime std.enums.values(responses.Version)) |version| try std.testing.expect(module(version.codec()) == Responses(version));
}
