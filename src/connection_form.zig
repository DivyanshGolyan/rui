const std = @import("std");
const connection = @import("connection.zig");
const Bounded = @import("bounded.zig").Bounded;
const endpoint_bytes = @import("endpoint_value.zig").max_endpoint_bytes;

pub const SavedRevision = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const CredentialEdit = union(enum) {
    keyless,
    pasted_key: []const u8,
    file: []const u8,
    environment: []const u8,
    command: []const u8,
};

pub const ConnectionPatch = struct {
    label: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    credential: ?CredentialEdit = null,
    dialect: ?connection.Codec = null,
    catalog_provider: union(enum) { keep, clear, set: []const u8 } = .keep,
};

pub const ConnectionChange = union(enum) {
    standard_openai: []const u8,
    anthropic: []const u8,
    add: struct {
        label: []const u8,
        base_url: []const u8,
        credential: CredentialEdit,
        dialect: connection.Codec,
        catalog_provider: ?[]const u8 = null,
    },
    edit: struct { expected: SavedRevision, patch: ConnectionPatch },
    remove: SavedRevision,
};

pub const OpenAiForm = struct {
    name: ?connection.Name = @import("provider_route.zig").nameOf(.openai),
    revision: ?SavedRevision = null,
    reusable: bool = false,
};

pub fn validResponsesBase(base: []const u8) bool {
    var buffer: [endpoint_bytes]u8 = undefined;
    return connection.previewRequestUrl(&buffer, base, connection.Family.responses.defaultPath(), false) != null;
}

pub const Target = struct {
    name: connection.Name,
    label: Bounded(connection.max_label_bytes),
    revision: SavedRevision,
};

pub const Screen = union(enum) {
    add,
    anthropic,
    edit: struct {
        target: Target,
        base_url: Bounded(endpoint_bytes),
        request_path: ?Bounded(endpoint_bytes) = null,
        catalog_provider: connection.CatalogProvider = .{},
        keyless: bool = false,
        dialect: ?connection.Codec = null,
    },
    remove: Target,

    pub fn target(self: *const Screen) ?*const Target {
        return switch (self.*) {
            .add, .anthropic => null,
            .edit => &self.edit.target,
            .remove => &self.remove,
        };
    }
};

pub const Authentication = enum {
    keep,
    keyless,
    pasted_key,
    file,
    environment,
    command,

    pub const labels = [_][]const u8{ "Keep current source", "No credentials", "API key", "Key file", "Environment variable", "Command" };

    pub fn sourceLabel(self: Authentication) ?[]const u8 {
        return switch (self) {
            .keep, .keyless => null,
            .pasted_key => "API key",
            .file => "Absolute path",
            .environment => "Variable name",
            .command => "Key command",
        };
    }

    pub fn masked(self: Authentication) bool {
        return self == .pasted_key or self == .command;
    }
};

pub const RequestFormat = enum {
    open_responses,
    openai_responses,
    anthropic_messages,
    openai_chat_completions,

    pub const labels = [_][]const u8{ "Open Responses", "OpenAI Responses", "Anthropic Messages", "OpenAI Chat Completions" };

    pub fn of(saved: connection.Codec) RequestFormat {
        return switch (saved) {
            .@"open-responses/1" => .open_responses,
            .@"openai-client-clock/1", .@"openai-plan-clock/1", .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3" => .openai_responses,
            .@"anthropic-messages/1" => .anthropic_messages,
            .@"openai-chat-completions/1" => .openai_chat_completions,
        };
    }

    pub fn dialect(self: RequestFormat) connection.Codec {
        return switch (self) {
            .open_responses => .@"open-responses/1",
            .openai_responses => .@"openai-responses/2",
            .anthropic_messages => .@"anthropic-messages/1",
            .openai_chat_completions => .@"openai-chat-completions/1",
        };
    }

    pub fn family(self: RequestFormat) connection.Family {
        return connection.codecFamily(self.dialect());
    }
};

pub const Choices = struct {
    formats: []const RequestFormat,
    labels: []const []const u8,

    fn of(comptime formats: []const RequestFormat) Choices {
        comptime var labels: [formats.len][]const u8 = undefined;
        inline for (formats, &labels) |format, *label| label.* = RequestFormat.labels[@backingInt(format)];
        const fixed = labels;
        return .{ .formats = formats, .labels = &fixed };
    }

    pub fn at(self: Choices, format: RequestFormat) usize {
        return std.mem.indexOfScalar(RequestFormat, self.formats, format).?;
    }
};

const every_format: Choices = .of(std.enums.values(RequestFormat));

fn familyFormats(comptime family: connection.Family) Choices {
    comptime var formats: []const RequestFormat = &.{};
    inline for (std.enums.values(RequestFormat)) |format| {
        if (comptime format.family() == family) formats = formats ++ .{format};
    }
    return .of(formats);
}

pub const Field = enum { label, url, authentication, source, format, catalog_provider };

pub const Paste = union(enum) { idle, discard, field: Field };

pub const Check = union(enum) { idle, pending, finished: []const u8 };

pub const CheckEvent = union(enum) { invalidate, submitted, failed_to_submit, answered: ?[]const u8 };

pub const State = struct {
    screen: Screen,
    authentication: Authentication,
    format: ?RequestFormat,
    submitted: bool = false,
    check: Check = .idle,
    paste: Paste = .idle,

    pub fn opened(screen: Screen) State {
        return .{
            .screen = screen,
            .authentication = switch (screen) {
                .add => .keyless,
                .anthropic => .pasted_key,
                .edit, .remove => .keep,
            },
            .format = switch (screen) {
                .add => .open_responses,
                .edit => |saved| if (saved.dialect) |dialect| RequestFormat.of(dialect) else null,
                .anthropic, .remove => null,
            },
        };
    }

    pub fn choices(self: *const State) Choices {
        return switch (self.screen) {
            .add, .remove => every_format,
            .anthropic => .of(&.{}),
            .edit => |saved| switch (connection.codecFamily(saved.dialect orelse return .of(&.{}))) {
                inline else => |family| familyFormats(family),
            },
        };
    }

    pub fn dialectChange(self: *const State) ?connection.Codec {
        const format = self.format orelse return null;
        return switch (self.screen) {
            .add => format.dialect(),
            .edit => |saved| if (RequestFormat.of(saved.dialect.?) == format) null else format.dialect(),
            .anthropic, .remove => null,
        };
    }

    pub fn updateCheck(self: *State, change: CheckEvent) bool {
        const cancel = change == .invalidate and self.check == .pending;
        self.check = switch (change) {
            .invalidate => .idle,
            .submitted => .pending,
            .failed_to_submit => .{ .finished = "Could not start the connection test. Try again." },
            .answered => |words| if (self.check == .pending) if (words) |message| .{ .finished = message } else .idle else self.check,
        };
        return cancel;
    }
};

test "a new connection starts keyless and an edited or removed one keeps its key source" {
    try std.testing.expectEqual(Authentication.keyless, State.opened(.add).authentication);
    const target: Target = .{ .name = connection.Name.parse("work").?, .label = .{}, .revision = @splat(0) };
    try std.testing.expectEqual(Authentication.keep, State.opened(.{ .remove = target }).authentication);
    try std.testing.expectEqual(Authentication.keep, State.opened(.{ .edit = .{ .target = target, .base_url = .{} } }).authentication);
}

test "the request format starts from the saved dialect and a save writes it only when picked anew" {
    const target: Target = .{ .name = connection.Name.parse("work").?, .label = .{}, .revision = @splat(0) };
    var added: State = .opened(.add);
    try std.testing.expectEqual(@as(?RequestFormat, .open_responses), added.format);
    try std.testing.expectEqual(@as(?connection.Codec, .@"open-responses/1"), added.dialectChange());
    added.format = .openai_responses;
    try std.testing.expectEqual(@as(?connection.Codec, .@"openai-responses/2"), added.dialectChange());
    try std.testing.expectEqual(@as(?RequestFormat, null), State.opened(.{ .remove = target }).format);
    const Case = struct { saved: ?connection.Codec, shown: ?RequestFormat, unchanged: ?connection.Codec, switched: ?connection.Codec };
    for ([_]Case{
        .{ .saved = null, .shown = null, .unchanged = null, .switched = null },
        .{ .saved = .@"anthropic-messages/1", .shown = .anthropic_messages, .unchanged = null, .switched = null },
        .{ .saved = .@"openai-chat-completions/1", .shown = .openai_chat_completions, .unchanged = null, .switched = null },
        .{ .saved = .@"open-responses/1", .shown = .open_responses, .unchanged = null, .switched = .@"openai-responses/2" },
        .{ .saved = .@"openai-responses/1", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
        .{ .saved = .@"openai-responses/2", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
        .{ .saved = .@"openai-responses/3", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
    }) |case| {
        var state: State = .opened(.{ .edit = .{ .target = target, .base_url = .{}, .dialect = case.saved } });
        try std.testing.expectEqual(case.shown, state.format);
        try std.testing.expectEqual(case.unchanged, state.dialectChange());
        if (state.format) |shown| for (state.choices().formats) |other| if (other != shown) {
            state.format = other;
        };
        try std.testing.expectEqual(case.switched, state.dialectChange());
    }
}

test "a new connection offers every request format, and an edited one only those of its saved family" {
    const target: Target = .{ .name = connection.Name.parse("work").?, .label = .{}, .revision = @splat(0) };
    const Case = struct { saved: ?connection.Codec, offered: []const RequestFormat };
    for ([_]Case{
        .{ .saved = null, .offered = &.{} },
        .{ .saved = .@"openai-responses/3", .offered = &.{ .open_responses, .openai_responses } },
        .{ .saved = .@"open-responses/1", .offered = &.{ .open_responses, .openai_responses } },
        .{ .saved = .@"anthropic-messages/1", .offered = &.{.anthropic_messages} },
        .{ .saved = .@"openai-chat-completions/1", .offered = &.{.openai_chat_completions} },
    }) |case| {
        const state: State = .opened(.{ .edit = .{ .target = target, .base_url = .{}, .dialect = case.saved } });
        const offered = state.choices();
        try std.testing.expectEqualSlices(RequestFormat, case.offered, offered.formats);
        for (offered.formats, offered.labels) |format, label| try std.testing.expectEqualStrings(RequestFormat.labels[@backingInt(format)], label);
    }
    const added: State = .opened(.add);
    try std.testing.expectEqual(@as(usize, 4), added.choices().formats.len);
    try std.testing.expectEqualSlices(RequestFormat, &.{ .open_responses, .openai_responses, .anthropic_messages, .openai_chat_completions }, added.choices().formats);
}

test "a connection test settles once, and only a pending one is cancelled" {
    const Case = struct { from: Check, event: CheckEvent, to: Check, cancel: bool };
    for ([_]Case{
        .{ .from = .idle, .event = .submitted, .to = .pending, .cancel = false },
        .{ .from = .pending, .event = .{ .answered = "ok" }, .to = .{ .finished = "ok" }, .cancel = false },
        .{ .from = .pending, .event = .{ .answered = null }, .to = .idle, .cancel = false },
        .{ .from = .idle, .event = .{ .answered = "late" }, .to = .idle, .cancel = false },
        .{ .from = .{ .finished = "ok" }, .event = .{ .answered = "late" }, .to = .{ .finished = "ok" }, .cancel = false },
        .{ .from = .pending, .event = .invalidate, .to = .idle, .cancel = true },
        .{ .from = .{ .finished = "ok" }, .event = .invalidate, .to = .idle, .cancel = false },
        .{ .from = .idle, .event = .failed_to_submit, .to = .{ .finished = "Could not start the connection test. Try again." }, .cancel = false },
    }) |case| {
        var state: State = .{ .screen = .add, .authentication = .keyless, .format = .open_responses, .check = case.from };
        try std.testing.expectEqual(case.cancel, state.updateCheck(case.event));
        try std.testing.expectEqualDeep(case.to, state.check);
    }
}

test "Anthropic preset starts with a masked API key and offers no request format" {
    const state: State = .opened(.anthropic);
    try std.testing.expect(state.screen.target() == null);
    try std.testing.expectEqual(Authentication.pasted_key, state.authentication);
    try std.testing.expect(state.authentication.masked());
    try std.testing.expect(state.format == null);
    try std.testing.expectEqual(0, state.choices().formats.len);
    try std.testing.expect(state.dialectChange() == null);
}
