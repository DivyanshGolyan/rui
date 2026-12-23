const std = @import("std");
const glyphs = @import("widgets/glyphs.zig");
const frame = @import("connection_check_frame.zig");
const connection = @import("connection.zig");
const connection_rules = @import("connection_rules.zig");
const RequestFormat = connection_rules.RequestFormat;
const Rule = connection_rules.Rule;
const Formats = connection_rules.Formats;
const Family = connection.Family;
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
    formats: ?Formats = null,
    label: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    credential: ?CredentialEdit = null,
    catalog_provider: union(enum) { keep, clear, set: []const u8 } = .keep,
};

pub const ConnectionChange = union(enum) {
    standard_openai: []const u8,
    anthropic: []const u8,
    add: struct {
        label: []const u8,
        base_url: []const u8,
        credential: CredentialEdit,
        formats: Formats = .{},
        list: connection.Models.List = .openai,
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

pub const SavedEndpoints = std.enums.EnumMap(Family, struct {
    path: Bounded(endpoint_bytes),
    dialect: connection.Codec,
});

pub const Screen = union(enum) {
    add,
    anthropic,
    edit: struct {
        target: Target,
        base_url: Bounded(endpoint_bytes),
        endpoints: SavedEndpoints = .empty,
        catalog_provider: connection.CatalogProvider = .{},
        keyless: bool = false,
        fallback: Family = .responses,
        rules: []const Rule = &.{},
    },
    remove: Target,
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

pub const Row = union(enum) {
    field: Field,
    rule: usize,
    other,
    add,

    pub fn count(self: *const State) usize {
        return std.enums.values(Field).len + if (self.rules.len == 0) @as(usize, 0) else self.rules.len + 2;
    }

    pub fn atIndex(self: *const State, at: usize) Row {
        if (at < first_rule) return .{ .field = @fromBackingInt(@intCast(at)) };
        if (at < first_rule + self.rules.len) return .{ .rule = at - first_rule };
        if (at == Row.count(self) - 1) return .{ .field = .catalog_provider };
        return if (at == first_rule + self.rules.len) .other else .add;
    }

    pub fn selected(self: *const State, slot: Row) usize {
        return switch (slot) {
            .field => if (self.rules.len != 0) RequestFormat.labels.len else @backingInt(self.dialects.formatFor(self.fallback.?)),
            .other => @backingInt(self.dialects.formatFor(self.fallback.?)),
            .rule => |i| @backingInt(self.dialects.formatFor(self.rules[i].family)),
            .add => unreachable,
        };
    }

    const by_model = RequestFormat.labels ++ .{glyphs.text(true, "By model…")};

    pub fn choices(self: Row) []const []const u8 {
        return switch (self) {
            .field => &by_model,
            .rule => &(RequestFormat.labels ++ .{"Remove rule"}),
            .other => &RequestFormat.labels,
            .add => unreachable,
        };
    }
};

pub const first_rule = @backingInt(Field.catalog_provider);

pub const Field = enum { label, url, authentication, source, format, catalog_provider };

pub const Paste = union(enum) { idle, discard, field: usize };

pub const File = union(enum) {
    hidden,
    dialog: ?[]const u8,
    saving: connection.Name,
    opening: connection.Name,

    pub const Event = union(enum) { close, show: ?[]const u8, submitted: connection.Name, committed, open: connection.Name };

    pub fn step(self: *File, event: Event) void {
        const before = self.*;
        self.* = switch (event) {
            .close => .hidden,
            .show => |notice| .{ .dialog = notice },
            .submitted => |name| .{ .saving = name },
            .committed => if (before == .saving) .{ .opening = before.saving } else before,
            .open => |name| .{ .opening = name },
        };
    }
};

pub const Check = union(enum) {
    idle,
    pending,
    finding,
    finished: []const u8,
    observed: struct { result: frame.Result, found: bool },
    pub fn running(self: *const Check) bool {
        return self.* == .pending or self.* == .finding;
    }

    pub fn canFind(self: *const State) bool {
        if (self.rules.len == 0 or self.check != .observed) return false;
        for (self.check.observed.result.rows()) |*request| if (request.answer != .accepted) return true;
        return false;
    }

    pub fn listingWords(listing: frame.Listing) []const u8 {
        return switch (listing) {
            .available => "Model list available.",
            .empty => "No usable model IDs. Enter a model ID manually.",
            .unlisted => "No model list to check. Enter a model ID manually.",
            .failed => |cause| switch (cause) {
                .none, .unreadable => "Could not read the model list. Enter a model ID manually.",
                .no_answer => "No answer from the model list address.",
                .unauthorized => "Model list request rejected (401 or 403).",
                .not_found => "Model list address returned 404. Enter a model ID manually.",
                .refused => "Provider refused the model list request.",
            },
        };
    }
};

pub const CheckEvent = union(enum) { invalidate, submitted, finding, failed_to_submit, answered: ?[]const u8 };

pub const State = struct {
    screen: Screen,
    authentication: Authentication,
    fallback: ?Family,
    dialects: connection_rules.Dialects = .{},
    list: connection.Models.List = .openai,
    rules: []Rule = &.{},
    submitted: bool = false,
    check: Check = .idle,
    paste: Paste = .idle,

    pub fn target(self: *const State) ?*const Target {
        return switch (self.screen) {
            .add, .anthropic => null,
            .edit => &self.screen.edit.target,
            .remove => &self.screen.remove,
        };
    }

    pub fn opened(screen: Screen) State {
        var state: State = .{
            .screen = screen,
            .authentication = switch (screen) {
                .add => .keyless,
                .anthropic => .pasted_key,
                .edit, .remove => .keep,
            },
            .fallback = switch (screen) {
                .add => .responses,
                .edit => |*saved| saved.fallback,
                .anthropic, .remove => null,
            },
        };
        if (screen == .edit) {
            var endpoints = state.screen.edit.endpoints.iterator();
            while (endpoints.next()) |endpoint| state.dialects.record(endpoint.value.dialect);
        }
        return state;
    }

    fn initialDialect(self: *const State, family: Family) connection.Codec {
        if (self.screen == .edit) {
            if (self.screen.edit.endpoints.getPtrConst(family)) |endpoint| return endpoint.dialect;
        }
        return RequestFormat.first(family).dialect();
    }

    pub fn pick(self: *State, a: std.mem.Allocator, at: usize, choice: usize) !usize {
        const slot = Row.atIndex(self, at);
        if (slot == .add or (slot == .field and choice == RequestFormat.labels.len)) {
            if (slot == .field and self.rules.len != 0) return first_rule;
            const rules = try a.alloc(Rule, self.rules.len + 1);
            @memcpy(rules[0..self.rules.len], self.rules);
            const other = for (std.enums.values(Family)) |family| {
                if (family != self.fallback.?) break family;
            } else unreachable;
            rules[self.rules.len] = .{ .pattern = "", .family = other };
            self.rules = rules;
            return first_rule + rules.len - 1;
        }
        if (slot == .rule and choice == RequestFormat.labels.len) {
            const i = slot.rule;
            const rules = try a.alloc(Rule, self.rules.len - 1);
            @memcpy(rules[0..i], self.rules[0..i]);
            @memcpy(rules[i..], self.rules[i + 1 ..]);
            self.rules = rules;
            return if (self.rules.len == 0) @backingInt(Field.format) else Row.count(self) - 2;
        }
        const format: RequestFormat = @fromBackingInt(@intCast(choice));
        const family = format.family();
        const initial = self.initialDialect(family);
        self.dialects.record(if (RequestFormat.of(initial) == format) initial else format.dialect());
        if (slot == .rule) {
            self.rules[slot.rule].family = family;
        } else {
            if (slot == .field) self.rules = &.{};
            const moved = self.fallback != family;
            self.fallback = family;
            if (self.screen == .add and moved) self.list = switch (family) {
                .responses, .chat_completions => .openai,
                .messages => .anthropic,
            };
        }
        return at;
    }

    pub fn blank(self: *const State) ?usize {
        for (self.rules, 0..) |rule, i| if (rule.pattern.len == 0) return first_rule + i;
        return null;
    }

    pub fn changes(self: *const State) ?Formats {
        const fallback = self.fallback orelse return null;
        const formats: Formats = .{ .fallback = fallback, .dialects = self.dialects, .rules = self.rules };
        if (self.screen != .edit) return formats;
        const saved = &self.screen.edit;
        if (saved.fallback != fallback or saved.rules.len != self.rules.len or self.initialDialect(fallback) != self.dialects.get(fallback)) return formats;
        for (saved.rules, self.rules) |old, new| {
            if (old.family != new.family or old.assignment != new.assignment or !std.mem.eql(u8, old.pattern, new.pattern)) return formats;
            if (self.initialDialect(new.family) != self.dialects.get(new.family)) return formats;
        }
        return null;
    }

    pub fn observe(self: *State, a: std.mem.Allocator, result: frame.Result) !void {
        if (!self.check.running()) return;
        const find = self.check == .finding or self.rules.len == 0;
        self.check = .{ .observed = .{ .result = result, .found = false } };
        if (!find or self.fallback == null) return;
        var owners: [frame.max_groups]?usize = @splat(null);
        for (result.rows(), 0..) |*request, i| {
            if (request.answer != .accepted) continue;
            self.dialects.record(request.codec);
            owners[i] = route(self.rules, request.model.slice());
            self.check.observed.found = true;
        }
        if (!self.check.observed.found) return;

        var rules: std.ArrayList(Rule) = .empty;
        for (0..self.rules.len + 1) |owner| {
            const fallback = owner == self.rules.len;
            var family = if (fallback) self.fallback.? else self.rules[owner].family;
            var scores: [std.enums.values(Family).len]usize = @splat(0);
            var samples: usize = 0;
            for (result.rows(), 0..) |*request, i| {
                if (owners[i] != owner) continue;
                scores[@backingInt(connection.codecFamily(request.codec))] += 1;
                samples += 1;
            }
            for (std.enums.values(Family)) |candidate| {
                const votes = scores[@backingInt(candidate)];
                if (votes > scores[@backingInt(family)] and (self.rules.len == 0 or votes == samples)) family = candidate;
            }
            for (result.rows(), 0..) |*request, i| {
                if (owners[i] != owner or connection.codecFamily(request.codec) == family) continue;
                const id = request.model.slice();
                const pattern = if (fallback) try Rule.groupPattern(a, id) else try a.dupe(u8, id);
                try rules.append(a, .{ .pattern = pattern, .family = connection.codecFamily(request.codec) });
            }
            if (fallback) {
                self.fallback = family;
            } else {
                var rule = self.rules[owner];
                rule.family = family;
                try rules.append(a, rule);
            }
        }
        self.rules = rules.items;
    }

    fn route(rules: []const Rule, model: []const u8) usize {
        for (rules, 0..) |rule, i| if (connection.globMatch(rule.pattern, model)) return i;
        return rules.len;
    }

    pub fn updateCheck(self: *State, change: CheckEvent) bool {
        const cancel = change == .invalidate and self.check.running();
        self.check = switch (change) {
            .invalidate => .idle,
            .submitted => .pending,
            .finding => .finding,
            .failed_to_submit => .{ .finished = "Could not start the connection test. Try again." },
            .answered => |words| if (self.check.running()) if (words) |message| .{ .finished = message } else .idle else self.check,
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

test "picking the format discovery found keeps the model list that was tested" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var state: State = .opened(.add);
    var result: frame.Result = .{ .listing = .available };
    result.append(.{ .model = try .from("a-one"), .codec = .@"anthropic-messages/1", .answer = .accepted });
    _ = state.updateCheck(.finding);
    try state.observe(memory.allocator(), result);
    try std.testing.expectEqual(.messages, state.fallback.?);
    _ = try state.pick(memory.allocator(), @backingInt(Field.format), @backingInt(RequestFormat.anthropic_messages));
    try std.testing.expectEqual(.openai, state.list);
    _ = try state.pick(memory.allocator(), @backingInt(Field.format), @backingInt(RequestFormat.open_responses));
    _ = try state.pick(memory.allocator(), @backingInt(Field.format), @backingInt(RequestFormat.anthropic_messages));
    try std.testing.expectEqual(.anthropic, state.list);
}

test "connection picks preserve the saved version when returning to its format" {
    const target: Target = .{ .name = connection.Name.parse("work").?, .label = .{}, .revision = @splat(0) };
    for (connection.configurable_codecs) |codec| {
        const family = connection.codecFamily(codec);
        var endpoints: SavedEndpoints = .empty;
        endpoints.put(family, .{ .path = try .from(family.defaultPath()), .dialect = codec });
        var state: State = .opened(.{ .edit = .{ .target = target, .base_url = .{}, .fallback = family, .endpoints = endpoints } });
        const shown = RequestFormat.of(codec);
        try std.testing.expectEqual(shown, state.dialects.formatFor(family));
        try std.testing.expectEqual(null, state.changes());
        for (std.enums.values(RequestFormat)) |other| {
            if (other == shown) continue;
            _ = try state.pick(std.testing.allocator, @backingInt(Field.format), @backingInt(other));
            try std.testing.expectEqual(other.dialect(), state.changes().?.dialects.get(other.family()));
            _ = try state.pick(std.testing.allocator, @backingInt(Field.format), @backingInt(shown));
            try std.testing.expectEqual(null, state.changes());
        }
    }
}

test "draft format picks offer every format, add, edit and remove rules and collapse to a single format" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (std.enums.values(RequestFormat)) |format| {
        var state: State = .opened(.add);
        const main = @backingInt(Field.format);
        const choices = Row.atIndex(&state, main).choices();
        try std.testing.expectEqual(5, choices.len);
        try std.testing.expectEqualStrings(format.label(), choices[@backingInt(format)]);
        try std.testing.expectEqualStrings("By model…", choices[4]);
        for ([_]struct { row: usize, choice: usize, focus: usize, count: usize }{
            .{ .row = main, .choice = 4, .focus = first_rule, .count = 1 },
            .{ .row = first_rule, .choice = @backingInt(format), .focus = first_rule, .count = 1 },
            .{ .row = first_rule + 2, .choice = 0, .focus = first_rule + 1, .count = 2 },
            .{ .row = first_rule + 1, .choice = 4, .focus = first_rule + 2, .count = 1 },
            .{ .row = main, .choice = @backingInt(format), .focus = main, .count = 0 },
        }) |case| {
            try std.testing.expectEqual(case.focus, try state.pick(arena.allocator(), case.row, case.choice));
            try std.testing.expectEqual(case.count, state.rules.len);
            if (case.count != 0) try std.testing.expectEqual(first_rule, state.blank().?);
        }
        try std.testing.expectEqual(format, state.dialects.formatFor(state.fallback.?));
        try std.testing.expectEqual(null, state.blank());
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
        var state: State = .{ .screen = .add, .authentication = .keyless, .fallback = .responses, .check = case.from };
        try std.testing.expectEqual(case.cancel, state.updateCheck(case.event));
        try std.testing.expectEqualDeep(case.to, state.check);
    }
}

test "Anthropic preset starts with a masked API key and offers no request format" {
    const state: State = .opened(.anthropic);
    try std.testing.expect(state.target() == null);
    try std.testing.expectEqual(Authentication.pasted_key, state.authentication);
    try std.testing.expect(state.authentication.masked());
    try std.testing.expect(state.fallback == null);
    try std.testing.expect(state.changes() == null);
}

test "connection inference uses only accepted answers, preferring the current format on ties" {
    const open: connection.Codec = .@"open-responses/1";
    const messages: connection.Codec = .@"anthropic-messages/1";
    const Case = struct { answers: []const ?connection.Codec, base: RequestFormat, rule: ?[]const u8 = null };
    for ([_]Case{
        .{ .answers = &.{ open, open }, .base = .open_responses },
        .{ .answers = &.{ messages, messages }, .base = .anthropic_messages },
        .{ .answers = &.{ messages, open }, .base = .open_responses, .rule = "a-*" },
        .{ .answers = &.{ messages, open, messages }, .base = .anthropic_messages, .rule = "b:*" },
        .{ .answers = &.{ open, open, messages }, .base = .open_responses, .rule = "c/*" },
        .{ .answers = &.{ null, null }, .base = .open_responses },
        .{ .answers = &.{ messages, null }, .base = .anthropic_messages },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var state: State = .opened(.add);
        const ids = [_][]const u8{ "a-one", "b:two", "c/three" };
        var result: frame.Result = .{ .listing = .available };
        for (case.answers, 0..) |answer, i| result.append(.{ .model = try .from(ids[i]), .codec = answer orelse open, .answer = if (answer != null) .accepted else .no_answer });
        _ = state.updateCheck(.submitted);
        try state.observe(arena.allocator(), result);
        try std.testing.expectEqual(case.base, state.dialects.formatFor(state.fallback.?));
        try std.testing.expectEqual(@as(usize, @intFromBool(case.rule != null)), state.rules.len);
        if (case.rule) |pattern| {
            try std.testing.expectEqualStrings(pattern, state.rules[0].pattern);
            try std.testing.expectEqual(if (case.base == .open_responses) messages else open, state.dialects.get(state.rules[0].family));
            _ = state.updateCheck(.submitted);
            var failed = result;
            failed.requests[0].answer = .no_answer;
            try state.observe(arena.allocator(), failed);
            try std.testing.expect(Check.canFind(&state));
            try std.testing.expectEqualStrings(pattern, state.rules[0].pattern);
        }
    }
}

test "connection discovery corrects only the first route reached by each accepted sample" {
    const open: connection.Codec = .@"open-responses/1";
    const messages: connection.Codec = .@"anthropic-messages/1";
    const chat: connection.Codec = .@"openai-chat-completions/1";
    const seventh: Rule = .{ .pattern = "g-*", .family = .messages, .assignment = 1 };
    const specific: Rule = .{ .pattern = "a-special", .family = .chat_completions };
    const group: Rule = .{ .pattern = "a-*", .family = .messages };
    const wide: Rule = .{ .pattern = "*", .family = .responses };
    const exact: Rule = .{ .pattern = "a-one", .family = .messages };
    const ids = [_][]const u8{ "a-one", "b-two", "a/other", "a:four", "a", "f-" };
    const peers = [_][]const u8{ "a-more", "b-next", "a/more", "a:more", "a", "f-last" };
    const Case = struct {
        saved: []const Rule,
        answers: []const ?connection.Codec,
        base: connection.Codec = open,
        want: []const Rule,
    };
    for ([_]Case{
        .{ .saved = &.{seventh}, .answers = &.{ open, open, open, open, open, open }, .want = &.{seventh} },
        .{ .saved = &.{ specific, group, wide }, .answers = &.{ chat, open }, .want = &.{ specific, .{ .pattern = "a-*", .family = .chat_completions }, wide } },
        .{ .saved = &.{wide}, .answers = &.{ messages, open }, .want = &.{ exact, wide } },
        .{ .saved = &.{wide}, .answers = &.{ messages, chat }, .want = &.{ exact, .{ .pattern = "b-two", .family = .chat_completions }, wide } },
        .{ .saved = &.{group}, .answers = &.{ null, open }, .want = &.{group} },
        .{ .saved = &.{group}, .answers = &.{null}, .want = &.{group} },
        .{ .saved = &.{group}, .answers = &.{ messages, chat }, .base = chat, .want = &.{group} },
        .{ .saved = &.{specific}, .answers = &.{ messages, open }, .want = &.{ specific, group } },
        .{ .saved = &.{}, .answers = &.{ messages, open, open }, .want = &.{group} },
        .{ .saved = &.{seventh}, .answers = &.{ messages, open, chat, messages, chat, messages }, .want = &.{
            seventh,                                            group,
            .{ .pattern = "a/*", .family = .chat_completions }, .{ .pattern = "a:*", .family = .messages },
            .{ .pattern = "a", .family = .chat_completions },   .{ .pattern = "f-*", .family = .messages },
        } },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var state: State = .opened(.add);
        state.rules = try Rule.copy(a, case.saved);
        _ = state.updateCheck(if (state.rules.len == 0) .submitted else .finding);
        var result: frame.Result = .{ .listing = .available };
        for (case.answers, ids[0..case.answers.len]) |answer, id| result.append(.{
            .model = try .from(id),
            .codec = answer orelse open,
            .answer = if (answer != null) .accepted else .no_answer,
        });
        try state.observe(a, result);
        try std.testing.expectEqual(RequestFormat.of(case.base), state.dialects.formatFor(state.fallback.?));
        try std.testing.expectEqualDeep(case.want, @as([]const Rule, state.rules));
        for (result.rows(), 0..) |*request, index| {
            if (request.answer != .accepted) continue;
            const id = request.model.slice();
            const i = State.route(state.rules, id);
            try std.testing.expectEqual(request.codec, state.dialects.get(if (i == state.rules.len) state.fallback.? else state.rules[i].family));
            if (State.route(case.saved, id) != case.saved.len or i == state.rules.len) continue;
            try std.testing.expectEqualStrings(Rule.group(id), Rule.group(peers[index]));
            for (ids ++ peers) |other| {
                const same = std.mem.eql(u8, Rule.group(id), Rule.group(other));
                try std.testing.expectEqual(same, connection.globMatch(state.rules[i].pattern, other));
            }
        }
        var remaining: []const Rule = state.rules;
        for (case.saved, 0..) |rule, i| {
            const contrary = for (result.rows()) |*request| {
                if (request.answer == .accepted and State.route(case.saved, request.model.slice()) == i and connection.codecFamily(request.codec) != rule.family) break true;
            } else false;
            while (remaining.len != 0 and !std.mem.eql(u8, remaining[0].pattern, rule.pattern)) remaining = remaining[1..];
            try std.testing.expect(remaining.len != 0);
            if (!contrary) try std.testing.expectEqualDeep(rule, remaining[0]);
            remaining = remaining[1..];
        }
    }
}
