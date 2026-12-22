const std = @import("std");
const core = @import("sign_in.zig");
const api_key = @import("api_key.zig");
const host_start = @import("host_start.zig");
const protocol = @import("protocol.zig");
const Editor = @import("DraftEditor.zig");

pub const Form = struct {
    base_bank: [@import("endpoint_value.zig").max_endpoint_bytes]u8,
    key_bank: [api_key.max_key_bytes]u8,
    model_bank: [protocol.max_model_bytes]u8,
    base: Editor,
    key: Editor,
    model: Editor,
    openai: host_start.OpenAiForm,

    pub fn init(self: *Form, openai: host_start.OpenAiForm, model: ?[]const u8) void {
        self.openai = openai;
        self.base = .initLocked(&self.base_bank, .pastes_only);
        self.key = .initLocked(&self.key_bank, .pastes_only);
        self.model = .initLocked(&self.model_bank, .pastes_only);
        if (model) |chosen| _ = self.model.set(chosen, chosen.len);
    }
    pub fn editor(self: *Form, field: core.Field) *Editor {
        return switch (field) {
            .base => &self.base,
            .key => &self.key,
            .model => &self.model,
        };
    }
    pub fn refusedField(self: *Form) ?core.Field {
        var refused: core.Refused = .{};
        for (std.enums.values(core.Field)) |field| refused.fields.setPresent(field, self.editor(field).rejected != null);
        return refused.first();
    }
    pub fn label(field: core.Field) []const u8 {
        return switch (field) {
            .base => "Base URL",
            .key => "API key",
            .model => "Model ID",
        };
    }
    pub fn wipeKey(self: *Form) void {
        std.crypto.secureZero(u8, &self.key_bank);
        self.key = .initLocked(&self.key_bank, .pastes_only);
    }
    pub fn validKey(self: *Form) bool {
        return if (self.key.text().len == 0) self.openai.reusable else api_key.valid(self.key.text());
    }
};

test "Sign-in accepts an empty key only for a reusable source" {
    const form = try std.testing.allocator.create(Form);
    defer std.testing.allocator.destroy(form);
    for ([_]bool{ true, false }) |reusable| {
        form.init(.{ .reusable = reusable }, null);
        try std.testing.expectEqual(reusable, form.validKey());
        _ = form.key.set("sk-test", 7);
        try std.testing.expect(form.validKey());
        _ = form.key.set("sk test", 7);
        try std.testing.expect(!form.validKey());
    }
}
