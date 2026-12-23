const std = @import("std");
const core = @import("sign_in.zig");
const connection_form = @import("connection_form.zig");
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

pub const Frozen = union(enum) { account: Provider, saved, reusable };

pub fn freeze(attempt: Attempt, action: Action, frozen: ?Frozen) Freeze {
    return switch (attempt) {
        .key => .form,
        .browser => .{ .account = .chatgpt },
        .device => .{ .account = .codex },
        .recheck => if (frozen != null and frozen.? == .saved) .again else .nothing,
        .existing => if (action == .reuse) .{ .account = action.reuse } else switch (frozen orelse return .nothing) {
            .saved, .reusable => .again,
            .account => |provider| .{ .account = provider },
        },
    };
}

pub const FormFacts = struct {
    refused: ?Field = null,
    endpoint_valid: bool = true,
    custom: bool = false,
    anthropic: bool = false,
    key: bool = true,
    model: []const u8 = "",
    recommended: []const u8 = "",
};

pub const FormAnswer = union(enum) {
    anthropic,
    invalid: struct { field: Field, issue: ?[]const u8 = null },
    model: []const u8,
};

pub fn formModel(facts: FormFacts) FormAnswer {
    if (facts.refused) |field| return .{ .invalid = .{ .field = field } };
    if (facts.anthropic) return if (facts.key) .anthropic else .{ .invalid = .{ .field = .key, .issue = "Enter one Anthropic API key without spaces." } };
    if (!facts.endpoint_valid) return .{ .invalid = .{ .field = .base, .issue = "Use an HTTPS base URL without credentials, query or fragment." } };
    if (!facts.key) return .{ .invalid = .{ .field = .key, .issue = "Enter one API key without spaces. Pasted keys stay masked." } };
    const model = if (facts.model.len != 0) facts.model else if (!facts.custom) facts.recommended else "";
    if (!@import("model_capability.zig").validModelSyntax(model)) return .{ .invalid = .{ .field = .model, .issue = "Enter the model ID served by this custom Responses API." } };
    return .{ .model = model };
}

pub const Setup = union(enum) {
    account: core.Provider,
    reuse,
    save: struct { name: ?@import("connection_name.zig").Name = null, change: connection_form.ConnectionChange },
    recheck,
};

pub const FormInput = struct {
    base: []const u8,
    key: []const u8,
    model: []const u8,
    refused: ?Field,
    openai: connection_form.OpenAiForm,
    recommended: []const u8,
};

pub const FormDecision = union(enum) {
    invalid: @FieldType(FormAnswer, "invalid"),
    ready: struct {
        setup: Setup,
        model: ?[]const u8,
        provider: ?[]const u8 = null,
        set_default: bool = false,
    },
};

pub fn freezeForm(setup: core.State.Setup, input: FormInput) FormDecision {
    const key = input.key;
    const custom = setup.form == .custom;
    const model = switch (formModel(.{
        .refused = input.refused,
        .anthropic = setup.form == .anthropic,
        .custom = custom,
        .endpoint_valid = !custom or connection_form.validResponsesBase(input.base),
        .key = if (key.len == 0) setup.form == .builtin and input.openai.reusable else @import("secret_value.zig").valid(key),
        .model = input.model,
        .recommended = input.recommended,
    })) {
        .invalid => |invalid| return .{ .invalid = invalid },
        .anthropic => return .{ .ready = .{ .setup = .{ .save = .{ .change = .{ .anthropic = key } } }, .model = null, .set_default = setup.set_default } },
        .model => |value| value,
    };
    if (key.len == 0) return .{ .ready = .{ .setup = .reuse, .provider = "openai", .model = model } };
    const change: connection_form.ConnectionChange = if (custom)
        .{ .add = .{ .label = "Custom", .base_url = input.base, .credential = .{ .pasted_key = key }, .formats = .single(.@"openai-responses/2") } }
    else if (input.openai.revision) |revision|
        .{ .edit = .{ .expected = revision, .patch = .{ .credential = .{ .pasted_key = key } } } }
    else
        .{ .standard_openai = key };
    return .{ .ready = .{ .model = model, .setup = .{ .save = .{ .name = if (custom) null else input.openai.name, .change = change } } } };
}

test "a recheck or a retry over a saved connection runs the frozen connection again, and other attempts freeze the account they name" {
    const Case = struct { attempt: Attempt, action: Action = .connect, frozen: ?Frozen = null, expected: Freeze };
    for ([_]Case{
        .{ .attempt = .recheck, .frozen = .saved, .expected = .again },
        .{ .attempt = .recheck, .frozen = .reusable, .expected = .nothing },
        .{ .attempt = .recheck, .frozen = .{ .account = .codex }, .expected = .nothing },
        .{ .attempt = .recheck, .expected = .nothing },
        .{ .attempt = .existing, .action = .retry, .frozen = .saved, .expected = .again },
        .{ .attempt = .existing, .action = .retry, .frozen = .reusable, .expected = .again },
        .{ .attempt = .existing, .action = .{ .reuse = .codex }, .frozen = .saved, .expected = .{ .account = .codex } },
        .{ .attempt = .existing, .action = .retry, .frozen = .{ .account = .codex }, .expected = .{ .account = .codex } },
        .{ .attempt = .browser, .frozen = .saved, .expected = .{ .account = .chatgpt } },
        .{ .attempt = .device, .expected = .{ .account = .codex } },
        .{ .attempt = .key, .frozen = .saved, .expected = .form },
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

test "Anthropic admission requires a key and no refusal, without an endpoint or model" {
    for ([_]bool{ true, false }) |key| for ([_]bool{ true, false }) |refused| {
        const result = formModel(.{ .anthropic = true, .key = key, .refused = if (refused) .key else null, .endpoint_valid = false });
        if (key and !refused) try std.testing.expect(result == .anthropic) else try std.testing.expectEqual(Field.key, result.invalid.field);
    };
}

test "Sign-in freezes a reusable source or the exact named change admitted by the form" {
    const name = @import("provider_route.zig").nameOf(.openai);
    const revision: connection_form.SavedRevision = @splat(7);
    const saved: connection_form.OpenAiForm = .{ .revision = revision, .reusable = true };
    const base = "https://custom.example/v1";
    const key = "sk-test";
    const model = "served-model";
    const Case = struct {
        destination: core.ApiDestination = .builtin,
        openai: connection_form.OpenAiForm = .{},
        pasted: []const u8 = key,
        url: []const u8 = base,
        expected: FormDecision,
    };
    const invalid_key: FormDecision = .{ .invalid = .{ .field = .key, .issue = "Enter one API key without spaces. Pasted keys stay masked." } };
    for ([_]Case{
        .{ .pasted = "", .expected = invalid_key },
        .{ .pasted = "sk test", .expected = invalid_key },
        .{ .openai = saved, .pasted = "sk test", .expected = invalid_key },
        .{ .openai = saved, .pasted = "", .expected = .{ .ready = .{ .model = model, .provider = "openai", .setup = .reuse } } },
        .{ .expected = .{ .ready = .{ .model = model, .setup = .{ .save = .{ .name = name, .change = .{ .standard_openai = key } } } } } },
        .{ .openai = .{ .name = null }, .expected = .{ .ready = .{ .model = model, .setup = .{ .save = .{ .change = .{ .standard_openai = key } } } } } },
        .{ .openai = saved, .expected = .{ .ready = .{ .model = model, .setup = .{ .save = .{ .name = name, .change = .{ .edit = .{ .expected = revision, .patch = .{ .credential = .{ .pasted_key = key } } } } } } } } },
        .{ .destination = .custom, .url = "http://custom.example", .expected = .{ .invalid = .{ .field = .base, .issue = "Use an HTTPS base URL without credentials, query or fragment." } } },
        .{ .destination = .custom, .expected = .{ .ready = .{ .model = model, .setup = .{ .save = .{ .change = .{ .add = .{ .label = "Custom", .base_url = base, .credential = .{ .pasted_key = key }, .formats = .single(.@"openai-responses/2") } } } } } } },
        .{ .destination = .anthropic, .expected = .{ .ready = .{ .model = null, .set_default = true, .setup = .{ .save = .{ .change = .{ .anthropic = key } } } } } },
    }) |case| {
        const state: core.State = .{ .destination = case.destination };
        const actual = freezeForm(state.setup(), .{ .base = case.url, .key = case.pasted, .model = model, .refused = null, .openai = case.openai, .recommended = "recommended-model" });
        try std.testing.expectEqualDeep(case.expected, actual);
    }
}
