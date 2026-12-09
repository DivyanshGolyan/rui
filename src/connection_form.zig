//! What the person chose in Settings' connection form: which form is open and for which saved
//! connection, how it authenticates, whether they saved, and the connection test they started.
//! The terminal widget (ConnectionEditor.zig) holds the typed text and draws this.
const std = @import("std");
const connection = @import("connection.zig");
const Bounded = @import("bounded.zig").Bounded;
const endpoint_bytes = @import("endpoint_value.zig").max_endpoint_bytes;

pub const Target = struct {
    name: connection.Name,
    label: Bounded(connection.max_label_bytes),
    /// The saved entry's SHA-256, so a save names the version the person opened.
    revision: [32]u8,
};

pub const Screen = union(enum) {
    add,
    edit: struct {
        target: Target,
        base_url: Bounded(endpoint_bytes),
        responses_path: ?Bounded(endpoint_bytes) = null,
        keyless: bool = false,
        /// The saved Responses format's dialect; null when the connection has another shape of formats.
        dialect: ?connection.Codec = null,
    },
    remove: Target,

    pub fn target(self: *const Screen) ?*const Target {
        return switch (self.*) {
            .add => null,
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

/// Which request shape a Responses connection sends. The form offers these two; any other saved
/// dialect (`openai-responses/1` or `/3`) reads as OpenAI and is kept unless the person picks again.
pub const RequestFormat = enum {
    /// Open Responses: what any Responses server accepts. New endpoints start here.
    open_responses,
    /// OpenAI's API, with its own input items.
    openai_responses,

    pub const labels = [_][]const u8{ "Open Responses", "OpenAI Responses" };

    pub fn of(saved: connection.Codec) RequestFormat {
        return if (saved == .@"open-responses/1") .open_responses else .openai_responses;
    }

    pub fn dialect(self: RequestFormat) connection.Codec {
        return switch (self) {
            .open_responses => .@"open-responses/1",
            .openai_responses => .@"openai-responses/2",
        };
    }
};

/// The form's fields, top to bottom.
pub const Field = enum { label, url, authentication, source, format };

/// Where a bracketed paste goes: nowhere yet, into the field it started in, or away because it
/// started outside a text field or the field lost focus mid-paste.
pub const Paste = union(enum) { idle, discard, field: Field };

pub const Check = union(enum) { idle, pending, finished: []const u8 };

pub const CheckEvent = union(enum) { invalidate, submitted, failed_to_submit, answered: ?[]const u8 };

pub const State = struct {
    screen: Screen,
    authentication: Authentication,
    /// Null where the form offers no choice: removal, or a saved connection without one Responses format.
    format: ?RequestFormat,
    submitted: bool = false,
    check: Check = .idle,
    paste: Paste = .idle,

    /// A new form keeps an edited connection's current key source and request format; a new connection
    /// starts keyless, on Open Responses.
    pub fn opened(screen: Screen) State {
        return .{
            .screen = screen,
            .authentication = if (screen == .add) .keyless else .keep,
            .format = switch (screen) {
                .add => .open_responses,
                .edit => |saved| if (saved.dialect) |dialect| if (connection.codecFamily(dialect) == .responses) RequestFormat.of(dialect) else null else null,
                .remove => null,
            },
        };
    }

    /// The dialect a save writes: always for a new connection, and for an edit only when the person
    /// picked a different format, so an unchanged `/1` or `/3` stays as saved.
    pub fn dialectChange(self: *const State) ?connection.Codec {
        const format = self.format orelse return null;
        return switch (self.screen) {
            .add => format.dialect(),
            .edit => |saved| if (RequestFormat.of(saved.dialect.?) == format) null else format.dialect(),
            .remove => null,
        };
    }

    /// Moves the connection test along; true when a test in flight must be cancelled.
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
        .{ .saved = .@"anthropic-messages/1", .shown = null, .unchanged = null, .switched = null },
        .{ .saved = .@"open-responses/1", .shown = .open_responses, .unchanged = null, .switched = .@"openai-responses/2" },
        .{ .saved = .@"openai-responses/1", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
        .{ .saved = .@"openai-responses/2", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
        .{ .saved = .@"openai-responses/3", .shown = .openai_responses, .unchanged = null, .switched = .@"open-responses/1" },
    }) |case| {
        var state: State = .opened(.{ .edit = .{ .target = target, .base_url = .{}, .dialect = case.saved } });
        try std.testing.expectEqual(case.shown, state.format);
        try std.testing.expectEqual(case.unchanged, state.dialectChange());
        if (state.format) |shown| state.format = if (shown == .open_responses) .openai_responses else .open_responses;
        try std.testing.expectEqual(case.switched, state.dialectChange());
    }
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
