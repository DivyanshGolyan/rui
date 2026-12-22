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
    destination: core.ApiDestination,
    resolved_endpoint: protocol.Bounded(@import("endpoint_value.zig").max_endpoint_bytes),

    pub fn init(self: *Form, original: host_start.ConnectionInfo, model: ?[]const u8) void {
        self.original = original;
        self.destination = if (original.custom()) .custom else .builtin;
        self.base = .initLocked(&self.base_bank, .pastes_only);
        self.key = .initLocked(&self.key_bank, .pastes_only);
        self.model = .initLocked(&self.model_bank, .pastes_only);
        self.resolved_endpoint = .{};
        const base = self.initialBase();
        _ = self.base.set(base, base.len);
        if (model) |chosen| _ = self.model.set(chosen, chosen.len);
    }
    pub fn initialBase(self: *const Form) []const u8 {
        const endpoint = self.original.endpoint.slice();
        return std.mem.cutSuffix(u8, endpoint, self.original.responsesPath()) orelse endpoint;
    }
    const builtin_base = std.mem.cutSuffix(u8, host_start.openai_endpoint, host_start.default_responses_path).?;

    pub fn chooseEndpoint(self: *Form, destination: core.ApiDestination) void {
        self.destination = destination;
        const next = switch (destination) {
            .anthropic => return,
            .builtin => builtin_base,
            .custom => if (self.original.custom()) self.initialBase() else "",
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
            .base => if (self.keepsEndpoint() and self.initialBase().len == self.original.endpoint.slice().len) "Endpoint (kept)" else "Base URL",
            .key => "API key",
            .model => "Model ID",
        };
    }
    pub fn wipeKey(self: *Form) void {
        std.crypto.secureZero(u8, &self.key_bank);
        self.key = .initLocked(&self.key_bank, .pastes_only);
    }
    fn usesBuiltin(self: *Form) bool {
        return self.destination == .builtin and std.mem.eql(u8, std.mem.trimEnd(u8, self.base.text(), "/"), builtin_base);
    }
    fn keepsEndpoint(self: *Form) bool {
        if (self.usesBuiltin()) return !self.original.custom();
        return std.mem.eql(u8, self.initialBase(), self.base.text());
    }
    pub fn freezeEndpoint(self: *Form, gpa: std.mem.Allocator) !host_start.EndpointEdit {
        if (self.usesBuiltin()) return .builtin;
        if (self.keepsEndpoint()) return .{ .url = self.original.endpoint.slice() };
        const edit: host_start.EndpointEdit = .{ .base = self.base.text() };
        const endpoint = try edit.resolve(gpa, self.original.responsesPath());
        defer gpa.free(endpoint);
        try self.resolved_endpoint.set(endpoint);
        return .{ .url = self.resolved_endpoint.slice() };
    }
    pub fn keepsSource(self: *Form) bool {
        return self.keepsEndpoint() and self.original.reusable();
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
