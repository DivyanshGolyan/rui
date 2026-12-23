const std = @import("std");
const connection = @import("connection.zig");
const host = @import("host_start.zig");
const Failure = @import("start_report.zig").Failure;
const WipingAllocator = @import("secret_value.zig").WipingAllocator;
const HostLifecycle = @import("HostLifecycle.zig");
const Cancellation = @import("client.zig").Cancellation;

pub const Request = struct {
    name: connection.Name,
    change: ?host.ConnectionChange = null,
    find: bool = false,
    wiping: WipingAllocator,
    memory: std.heap.ArenaAllocator,

    pub fn forCheck(gpa: std.mem.Allocator, name: connection.Name, change: host.ConnectionChange, find: bool) !*Request {
        const request = try capture(gpa, name, change);
        request.find = find;
        return request;
    }

    pub fn capture(gpa: std.mem.Allocator, name: connection.Name, change: host.ConnectionChange) !*Request {
        const request = try gpa.create(Request);
        request.name = name;
        request.find = false;
        request.wiping = .{ .backing = gpa };
        request.memory = .init(request.wiping.allocator());
        errdefer request.destroy(gpa);
        const a = request.memory.allocator();
        request.change = switch (change) {
            .add => |add| .{ .add = .{
                .label = try a.dupe(u8, add.label),
                .base_url = try a.dupe(u8, add.base_url),
                .credential = try cloneCredential(a, add.credential),
                .dialect = add.dialect,
                .rules = if (add.rules) |rules| try @import("connection_rules.zig").Rule.copy(a, rules) else null,
                .catalog_provider = if (add.catalog_provider) |provider| try a.dupe(u8, provider) else null,
            } },
            .edit => |edit| .{ .edit = .{ .expected = edit.expected, .patch = .{
                .label = if (edit.patch.label) |label| try a.dupe(u8, label) else null,
                .base_url = if (edit.patch.base_url) |base_url| try a.dupe(u8, base_url) else null,
                .credential = if (edit.patch.credential) |credential| try cloneCredential(a, credential) else null,
                .dialect = edit.patch.dialect,
                .rules = if (edit.patch.rules) |rules| try @import("connection_rules.zig").Rule.copy(a, rules) else null,
                .catalog_provider = switch (edit.patch.catalog_provider) {
                    .set => |provider| .{ .set = try a.dupe(u8, provider) },
                    .keep, .clear => edit.patch.catalog_provider,
                },
            } } },
            .standard_openai => |key| .{ .standard_openai = try a.dupe(u8, key) },
            .anthropic => |key| .{ .anthropic = try a.dupe(u8, key) },
            .remove => change,
        };
        return request;
    }

    pub fn destroy(self: *Request, gpa: std.mem.Allocator) void {
        self.memory.deinit();
        gpa.destroy(self);
    }

    pub fn execute(self: *Request, init: std.process.Init, dir: []const u8) Result {
        return self.executeUsing(init, dir, host);
    }

    pub fn clear(self: *Request) void {
        self.memory.deinit();
        self.memory = .init(self.wiping.allocator());
        self.change = null;
    }

    pub fn check(self: *Request, init: std.process.Init, dir: []const u8, cancel: *const Cancellation) !HostLifecycle.DraftCheckOutcome {
        defer self.clear();
        var failure: Failure = undefined;
        return HostLifecycle.checkDraftConnection(init, dir, self.name, self.change.?, self.find, cancel, &failure);
    }

    fn executeUsing(self: *Request, init: std.process.Init, dir: []const u8, service: anytype) Result {
        const change = self.change.?;
        defer self.clear();
        var failure: Failure = .init(.settings_invalid, "Host settings could not be read.");
        const result = service.editSavedConnection(init, dir, self.name, change, &failure) catch |err| {
            return .{ .failed = EditError.of(err, failure) };
        };
        if (result != .unconfirmed) return .{ .answered = result };
        const uncertain = result.unconfirmed;
        const observed = service.confirmSavedConnection(init, dir, uncertain.check, &failure) catch |err| {
            return .{ .unconfirmed = .{ .original = uncertain.cause, .readback = .{ .failed = EditError.of(err, failure) } } };
        };
        if (observed == .committed) return .{ .answered = observed };
        return .{ .unconfirmed = .{ .original = uncertain.cause, .readback = .{ .answered = observed } } };
    }
};

pub const EditError = struct {
    cause: anyerror,
    refusal: ?Failure = null,

    pub fn of(cause: anyerror, failure: Failure) EditError {
        return .{ .cause = cause, .refusal = if (cause == error.SettingsInvalid) failure else null };
    }
};

pub const Result = union(enum) {
    answered: host.ConnectionPublication,
    failed: EditError,
    unconfirmed: struct { original: anyerror, readback: union(enum) { answered: host.ConnectionPublication, failed: EditError } },

    pub fn departureError(self: Result) ?anyerror {
        return switch (self) {
            .failed => |problem| problem.cause,
            .unconfirmed => |uncertain| uncertain.original,
            .answered => |published| switch (published) {
                .committed, .unchanged => null,
                .conflict, .reserved => error.ConnectionSettingsChanged,
                .failed => |problem| problem.cause,
                .unconfirmed => |uncertain| uncertain.cause,
            },
        };
    }
};

test "an edit that finishes after departure ends the app with its own cause, or none once it committed" {
    const check: host.PublicationCheck = .{ .name = connection.Name.parse("gateway").?, .expected = .retired };
    const Row = struct { result: Result, departure: ?anyerror };
    const rows = [_]Row{
        .{ .result = .{ .answered = .unchanged }, .departure = null },
        .{ .result = .{ .answered = .{ .committed = check } }, .departure = null },
        .{ .result = .{ .answered = .{ .conflict = null } }, .departure = error.ConnectionSettingsChanged },
        .{ .result = .{ .answered = .{ .conflict = @splat(4) } }, .departure = error.ConnectionSettingsChanged },
        .{ .result = .{ .answered = .reserved }, .departure = error.ConnectionSettingsChanged },
        .{ .result = .{ .answered = .{ .unconfirmed = .{ .check = check, .cause = error.InputOutput } } }, .departure = error.InputOutput },
        .{ .result = .{ .answered = .{ .failed = .{ .cause = error.AccessDenied } } }, .departure = error.AccessDenied },
        .{ .result = .{ .failed = .{ .cause = error.SettingsInvalid } }, .departure = error.SettingsInvalid },
        .{ .result = .{ .unconfirmed = .{ .original = error.BrokenPipe, .readback = .{ .answered = .{ .committed = check } } } }, .departure = error.BrokenPipe },
        .{ .result = .{ .unconfirmed = .{ .original = error.BrokenPipe, .readback = .{ .failed = .{ .cause = error.AccessDenied } } } }, .departure = error.BrokenPipe },
    };
    for (rows) |row| try std.testing.expectEqual(row.departure, row.result.departureError());
}

fn cloneCredential(a: std.mem.Allocator, credential: host.CredentialEdit) !host.CredentialEdit {
    return switch (credential) {
        .keyless => .keyless,
        inline else => |text, tag| @unionInit(host.CredentialEdit, @tagName(tag), try a.dupe(u8, text)),
    };
}

test "Connection edit job captures an edit's request format with its other fields" {
    var label = "Gateway 2".*;
    var provider = "wafer.ai".*;
    const request = try Request.capture(std.testing.allocator, connection.Name.parse("gateway").?, .{ .edit = .{
        .expected = @splat(7),
        .patch = .{ .label = &label, .dialect = .@"open-responses/1", .catalog_provider = .{ .set = &provider } },
    } });
    defer request.destroy(std.testing.allocator);
    @memset(&label, 0);
    @memset(&provider, 0);
    const patch = request.change.?.edit.patch;
    try std.testing.expectEqualStrings("wafer.ai", patch.catalog_provider.set);
    try std.testing.expectEqualStrings("Gateway 2", patch.label.?);
    try std.testing.expectEqual(@as(?connection.Codec, .@"open-responses/1"), patch.dialect);
}

test "Connection edit job keeps captured text and confirms uncertainty once without replaying the write" {
    const Fake = struct {
        edit_count: usize = 0,
        read_count: usize = 0,
        behavior: enum { matching, changed, io_error },

        const check: host.PublicationCheck = .{ .name = connection.Name.parse("gateway").?, .expected = .{ .entry = @splat(1) } };

        fn editSavedConnection(self: *@This(), _: std.process.Init, dir: []const u8, name: connection.Name, change: host.ConnectionChange, _: *Failure) !host.ConnectionPublication {
            try std.testing.expectEqualStrings("/chosen", dir);
            try std.testing.expect(name.eql(check.name));
            try std.testing.expectEqualStrings("Gateway", change.add.label);
            try std.testing.expectEqualStrings("example-secret", change.add.credential.pasted_key);
            self.edit_count += 1;
            return .{ .unconfirmed = .{ .cause = error.InputOutput, .check = check } };
        }

        fn confirmSavedConnection(self: *@This(), _: std.process.Init, dir: []const u8, observed: host.PublicationCheck, _: *Failure) !host.ConnectionPublication {
            try std.testing.expectEqualStrings("/chosen", dir);
            try std.testing.expectEqualDeep(check, observed);
            self.read_count += 1;
            return switch (self.behavior) {
                .matching => .{ .committed = check },
                .changed => .{ .conflict = @splat(42) },
                .io_error => error.AccessDenied,
            };
        }
    };
    for (std.enums.values(@FieldType(Fake, "behavior"))) |behavior| {
        var label = "Gateway".*;
        var key = "example-secret".*;
        const request = try Request.capture(std.testing.allocator, Fake.check.name, .{ .add = .{
            .label = &label,
            .base_url = "https://gateway.example/v1",
            .credential = .{ .pasted_key = &key },
            .dialect = .@"openai-responses/2",
        } });
        defer request.destroy(std.testing.allocator);
        @memset(&label, 0);
        @memset(&key, 0);
        try std.testing.expectEqual(.@"openai-responses/2", request.change.?.add.dialect);
        var fake: Fake = .{ .behavior = behavior };
        const result = request.executeUsing(undefined, "/chosen", &fake);
        try std.testing.expectEqual(@as(usize, 1), fake.edit_count);
        try std.testing.expectEqual(@as(usize, 1), fake.read_count);
        switch (behavior) {
            .matching => try std.testing.expectEqualDeep(Fake.check, result.answered.committed),
            .changed => try std.testing.expectEqualDeep(@as(?host.SavedRevision, @splat(42)), result.unconfirmed.readback.answered.conflict),
            .io_error => try std.testing.expectEqual(error.AccessDenied, result.unconfirmed.readback.failed.cause),
        }
    }
}

test "preset edits own the pasted key after the form clears" {
    inline for (.{ "anthropic", "standard_openai" }) |preset| {
        var key = "synthetic-key".*;
        const request = try Request.capture(std.testing.allocator, connection.Name.parse("example").?, @unionInit(host.ConnectionChange, preset, &key));
        defer request.destroy(std.testing.allocator);
        @memset(&key, 0);
        try std.testing.expectEqualStrings("synthetic-key", @field(request.change.?, preset));
    }
}
