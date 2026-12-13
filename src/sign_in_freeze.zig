const std = @import("std");
const core = @import("sign_in.zig");
const Attempt = core.Attempt;
const Action = core.Action;
const Field = core.Field;
const Provider = core.Provider;

pub const Freeze = union(enum) {
    nothing,
    again,
    account: Provider,
    form,
};

pub const Frozen = struct { provider: ?Provider = null, saved: bool = false };

pub fn freeze(attempt: Attempt, action: Action, frozen: Frozen) Freeze {
    if (attempt == .recheck or (attempt == .existing and action != .reuse and frozen.saved)) {
        return if ((frozen.provider == .openai or frozen.provider == null) and frozen.saved) .again else .nothing;
    }
    if (attempt == .key) return .form;
    if (action == .reuse) return .{ .account = action.reuse };
    return .{ .account = switch (attempt) {
        .browser => .chatgpt,
        .device => .codex,
        else => frozen.provider orelse .chatgpt,
    } };
}

pub const FormFacts = struct {
    refused: ?Field = null,
    endpoint_valid: bool = true,
    custom: bool = false,
    key: bool = true,
    model: []const u8 = "",
    recommended: []const u8 = "",
};

pub const FormAnswer = union(enum) {
    invalid: struct { field: Field, issue: ?[]const u8 = null },
    model: []const u8,
};

pub fn formModel(facts: FormFacts) FormAnswer {
    if (facts.refused) |field| return .{ .invalid = .{ .field = field } };
    if (!facts.endpoint_valid) return .{ .invalid = .{ .field = .base, .issue = "Use an HTTPS base URL without credentials, query or fragment." } };
    if (!facts.key) return .{ .invalid = .{ .field = .key, .issue = "Enter one API key without spaces. Pasted keys stay masked." } };
    const model = if (facts.model.len != 0) facts.model else if (!facts.custom) facts.recommended else "";
    if (!@import("model_capability.zig").validModelSyntax(model)) return .{ .invalid = .{ .field = .model, .issue = "Enter the model ID served by this custom Responses API." } };
    return .{ .model = model };
}

test "a recheck or a retry over a saved connection runs the frozen connection again, and other attempts freeze the account they name" {
    const Case = struct { attempt: Attempt, action: Action = .connect, frozen: Frozen = .{}, expected: Freeze };
    const openai_saved: Frozen = .{ .provider = .openai, .saved = true };
    for ([_]Case{
        .{ .attempt = .recheck, .frozen = .{ .saved = true }, .expected = .again },
        .{ .attempt = .recheck, .frozen = openai_saved, .expected = .again },
        .{ .attempt = .recheck, .frozen = .{ .provider = .openai }, .expected = .nothing },
        .{ .attempt = .recheck, .frozen = .{ .provider = .chatgpt, .saved = true }, .expected = .nothing },
        .{ .attempt = .recheck, .expected = .nothing },
        .{ .attempt = .existing, .action = .retry, .frozen = openai_saved, .expected = .again },
        .{ .attempt = .existing, .action = .retry, .frozen = .{ .provider = .codex, .saved = true }, .expected = .nothing },
        .{ .attempt = .existing, .action = .{ .reuse = .codex }, .frozen = openai_saved, .expected = .{ .account = .codex } },
        .{ .attempt = .existing, .action = .retry, .frozen = .{ .provider = .codex }, .expected = .{ .account = .codex } },
        .{ .attempt = .existing, .action = .retry, .expected = .{ .account = .chatgpt } },
        .{ .attempt = .browser, .frozen = openai_saved, .expected = .{ .account = .chatgpt } },
        .{ .attempt = .device, .expected = .{ .account = .codex } },
        .{ .attempt = .key, .frozen = openai_saved, .expected = .form },
        .{ .attempt = .key, .action = .{ .reuse = .codex }, .expected = .form },
    }) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        try std.testing.expectEqual(case.expected, freeze(case.attempt, case.action, case.frozen));
    }
}

test "the API form freezes only past a refused field, the endpoint, the key and the model, in that order" {
    const Expected = union(enum) { invalid: struct { field: Field, issue: bool }, model: []const u8 };
    const Case = struct { facts: FormFacts, expected: Expected };
    const recommended = "recommended-model";
    for ([_]Case{
        .{ .facts = .{}, .expected = .{ .model = recommended } },
        .{ .facts = .{ .model = "gpt-6-luna" }, .expected = .{ .model = "gpt-6-luna" } },
        .{ .facts = .{ .custom = true, .model = "served-model" }, .expected = .{ .model = "served-model" } },
        .{ .facts = .{ .custom = true }, .expected = .{ .invalid = .{ .field = .model, .issue = true } } },
        .{ .facts = .{ .model = "has space" }, .expected = .{ .invalid = .{ .field = .model, .issue = true } } },
        .{ .facts = .{ .key = false }, .expected = .{ .invalid = .{ .field = .key, .issue = true } } },
        .{ .facts = .{ .key = false, .custom = true }, .expected = .{ .invalid = .{ .field = .key, .issue = true } } },
        .{ .facts = .{ .endpoint_valid = false, .key = false }, .expected = .{ .invalid = .{ .field = .base, .issue = true } } },
        .{ .facts = .{ .refused = .model, .endpoint_valid = false, .key = false }, .expected = .{ .invalid = .{ .field = .model, .issue = false } } },
    }) |case| {
        errdefer std.debug.print("case {any}\n", .{case});
        var facts = case.facts;
        facts.recommended = recommended;
        const got = formModel(facts);
        switch (case.expected) {
            .model => |model| try std.testing.expectEqualStrings(model, got.model),
            .invalid => |invalid| {
                try std.testing.expectEqual(invalid.field, got.invalid.field);
                try std.testing.expectEqual(invalid.issue, got.invalid.issue != null);
            },
        }
    }
}
