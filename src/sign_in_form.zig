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
    original: host_start.ConnectionInfo,
    initial_base: protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes),

    pub fn init(self: *Form, original: host_start.ConnectionInfo, model: ?[]const u8) void {
        self.original = original;
        self.base = .initLocked(&self.base_bank, .pastes_only);
        self.key = .initLocked(&self.key_bank, .pastes_only);
        self.model = .initLocked(&self.model_bank, .pastes_only);
        self.initial_base = .{};
        const endpoint = original.endpoint.slice();
        const base = responseBase(endpoint);
        self.initial_base.set(base) catch unreachable;
        _ = self.base.set(base, base.len);
        if (model) |chosen| _ = self.model.set(chosen, chosen.len);
    }
    fn responseBase(endpoint: []const u8) []const u8 {
        return if (std.mem.endsWith(u8, endpoint, "/responses")) endpoint[0 .. endpoint.len - "/responses".len] else endpoint;
    }
    pub fn chooseEndpoint(self: *Form, destination: core.ApiDestination) void {
        const base = responseBase(host_start.openai_endpoint);
        const next = switch (destination) {
            .anthropic => return,
            .builtin => base,
            .custom => if (self.original.custom()) self.initial_base.slice() else "",
        };
        self.base.restore(next, next.len, null);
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
    pub fn label(self: *Form, field: core.Field) []const u8 {
        return switch (field) {
            .base => if (self.endpointEdit() == .unchanged and !std.mem.endsWith(u8, self.original.endpoint.slice(), "/responses")) "Endpoint (kept)" else "Base URL",
            .key => "API key",
            .model => "Model ID",
        };
    }
    pub fn wipeKey(self: *Form) void {
        std.crypto.secureZero(u8, &self.key_bank);
        self.key = .initLocked(&self.key_bank, .pastes_only);
    }
    pub fn endpointEdit(self: *Form) host_start.EndpointEdit {
        return if (std.mem.eql(u8, self.initial_base.slice(), self.base.text()))
            .{ .unchanged = self.original.endpoint.slice() }
        else
            .{ .base = self.base.text() };
    }
    pub fn keepsSource(self: *Form) bool {
        return self.endpointEdit() == .unchanged and self.original.reusable();
    }
    pub fn submittedKey(self: *Form) ?host_start.ConnectionKey {
        if (self.key.text().len == 0 and self.keepsSource()) return .{ .existing = &self.original };
        if (!api_key.valid(self.key.text())) return null;
        return .{ .provided = self.key.text() };
    }
};

test "the form submits the saved key only when nothing was typed and the endpoint is kept" {
    const Typed = enum { empty, valid, spaced };
    const Base = enum { kept, edited, restored };
    const Want = enum { existing, provided, refused };
    const saved_endpoint = "https://example.test/v1/responses";
    for (std.enums.values(Typed)) |typed| for (std.enums.values(Base)) |base| for ([_]bool{ true, false }) |reusable| {
        var original: host_start.ConnectionInfo = .{ .readiness = if (reusable) .configured else .missing, .key_source = .{ .file = .{} } };
        try original.endpoint.set(saved_endpoint);
        const form = try std.testing.allocator.create(Form);
        defer std.testing.allocator.destroy(form);
        form.init(original, null);
        switch (base) {
            .kept => {},
            .edited => _ = form.base.set("https://other.test/v1", "https://other.test/v1".len),
            .restored => {
                _ = form.base.set("https://other.test/v1", "https://other.test/v1".len);
                _ = form.base.set("https://example.test/v1", "https://example.test/v1".len);
            },
        }
        switch (typed) {
            .empty => {},
            .valid => _ = form.key.set("sk-test-key", "sk-test-key".len),
            .spaced => _ = form.key.set("sk test key", "sk test key".len),
        }
        const want: Want = switch (typed) {
            .valid => .provided,
            .spaced => .refused,
            .empty => if (base != .edited and reusable) .existing else .refused,
        };
        const got: Want = if (form.submittedKey()) |key| switch (key) {
            .existing => .existing,
            .provided => .provided,
        } else .refused;
        try std.testing.expectEqual(want, got);
    };
}

test "Sign-in starts a new custom address empty and never preselects a custom destination for an OpenAI key" {
    const custom = "https://example.test/v1";
    const form = try std.testing.allocator.create(Form);
    defer std.testing.allocator.destroy(form);
    for ([_][]const u8{ host_start.openai_endpoint, custom ++ "/responses" }) |endpoint| {
        var original: host_start.ConnectionInfo = .{ .readiness = .configured, .key_source = .{ .file = .{} } };
        try original.endpoint.set(endpoint);
        form.init(original, null);
        form.chooseEndpoint(.custom);
        const builtin = std.mem.eql(u8, endpoint, host_start.openai_endpoint);
        try std.testing.expectEqualStrings(if (builtin) "" else custom, form.base.text());
        _ = form.base.set(custom, custom.len);
        form.chooseEndpoint(.builtin);
        try std.testing.expectEqualStrings("https://api.openai.com/v1", form.base.text());
        try std.testing.expectEqual(builtin, form.submittedKey() != null);
    }
}
