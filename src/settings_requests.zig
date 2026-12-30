const std = @import("std");
const picker = @import("model_picker.zig");
const protocol = @import("protocol.zig");
const Row = @import("settings_page.zig").Row;

pub const McpRefresh = struct {
    page: enum { list, detail, other },
    ready: bool,
    linking: bool,
    last_read: ?u64,

    pub const Tick = union(enum) { wait, start, list, get };

    pub fn deadline(self: McpRefresh) ?u64 {
        if (!self.ready or self.page == .other) return null;
        const last = self.last_read orelse return 0;
        const delay: u64 = if (self.linking) 2 else 5;
        if (last > std.math.maxInt(u64) - delay) return null;
        return last + delay;
    }

    pub fn poll(self: McpRefresh, now: u64) Tick {
        if (now < (self.deadline() orelse return .wait)) return .wait;
        if (self.last_read == null) return .start;
        return if (self.page == .detail) .get else .list;
    }
};

pub const SaveState = enum { idle, pending, saved, failed };

pub const Origin = struct { ticket: u64, row: Row, revision: u64 };

pub const Capabilities = struct {
    backend: bool,
    startup_model: bool = false,
    retry_models: bool = false,
};

pub const View = struct {
    pending: ?Origin,
    backend: bool,
    startup_model: bool,
    retry_models: bool,

    pub fn activate(self: View, row: Row) enum { unavailable, busy, read, upgrade, local } {
        switch (row) {
            .model, .effort, .permissions, .notifications, .version => {},
            .memory, .profiling, .keys, .connections, .mcp => return .local,
        }
        if (!self.backend) return .unavailable;
        if (self.pending != null) return .busy;
        return if (row == .version) .upgrade else .read;
    }

    pub fn model(self: View, target: picker.Target, startup: bool, served: ?*const protocol.Connections) enum { ready, busy, unavailable, removed } {
        if (!self.backend or (startup and !self.startup_model)) return .unavailable;
        if (!startup and self.pending != null) return .busy;
        if (served) |routes| if (routes.route(target.provider.slice()) == .unserved) return .removed;
        return .ready;
    }
};

pub const Edit = union(enum) {
    model: picker.Target,
    effort: ?protocol.ReasoningEffort,
    permissions: protocol.PermissionMode,
    notifications: bool,

    fn row(self: Edit) Row {
        return switch (self) {
            .model => .model,
            .effort => .effort,
            .permissions => .permissions,
            .notifications => .notifications,
        };
    }
};

pub const Toggle = struct { enabled: bool, revision: u64 };

pub const Choice = struct {
    revision: u64,
    edit: Edit,

    pub fn toggle(displayed: ?Toggle, current: Toggle) Choice {
        const shown = displayed orelse current;
        return .{ .revision = shown.revision, .edit = .{ .notifications = !shown.enabled } };
    }
};

pub const Event = union(enum) {
    choose: Choice,
    startup_model: picker.Target,
    retry: picker.Lookup,
    rejected: u64,
    observed: struct { ticket: u64, state: SaveState, startup_open: bool },
    refreshed: struct { ticket: u64, failed: bool },

    pub fn modelPicked(target: picker.Target, startup: bool, revision: u64) Event {
        return if (startup) .{ .startup_model = target } else .{ .choose = .{ .revision = revision, .edit = .{ .model = target } } };
    }
};

pub const Effect = union(enum) {
    none,
    unavailable: Row,
    removed,
    startup_model: picker.Target,
    retry: ?picker.Lookup,
    write: struct { origin: Origin, edit: Edit },
    refresh: struct { origin: Origin, keep_startup: bool },
    result: struct { origin: Origin, failure: ?enum { write, read } },
};

pub const Requests = struct {
    saving: ?Row = null,
    save_ticket: u64 = 0,
    save_revision: u64 = 0,
    refreshing: ?enum { saved, failed } = null,

    pub fn view(self: *const Requests, capabilities: Capabilities) View {
        return .{
            .pending = if (self.saving) |row| .{ .ticket = self.save_ticket, .row = row, .revision = self.save_revision } else null,
            .backend = capabilities.backend,
            .startup_model = capabilities.backend and capabilities.startup_model,
            .retry_models = capabilities.backend and self.saving == null and capabilities.retry_models,
        };
    }

    pub fn update(self: *Requests, event: Event, capabilities: Capabilities, served: ?*const protocol.Connections) Effect {
        const current = self.view(capabilities);
        const picked: ?picker.Target = switch (event) {
            .startup_model => |target| target,
            .choose => |choice| if (choice.edit == .model) choice.edit.model else null,
            else => null,
        };
        if (picked) |target| switch (current.model(target, event == .startup_model, served)) {
            .ready => {},
            .busy => return .none,
            .unavailable => return .{ .unavailable = .model },
            .removed => return .removed,
        };
        switch (event) {
            .startup_model => |target| return .{ .startup_model = target },
            .retry => |lookup| return if (current.activate(.effort) == .read) .{ .retry = if (current.retry_models) lookup else null } else .none,
            .choose => |choice| {
                const row = choice.edit.row();
                switch (current.activate(row)) {
                    .busy => return .none,
                    .unavailable => return .{ .unavailable = row },
                    .read => {},
                    .upgrade, .local => unreachable,
                }
                self.save_ticket +%= 1;
                self.save_revision = choice.revision;
                self.saving = row;
                return .{ .write = .{ .origin = self.view(capabilities).pending.?, .edit = choice.edit } };
            },
            .rejected => |ticket| {
                const origin = current.pending orelse return .none;
                if (ticket != origin.ticket or self.refreshing != null) return .none;
                self.saving = null;
                return .{ .result = .{ .origin = origin, .failure = .write } };
            },
            .observed => |answer| {
                const origin = current.pending orelse return .none;
                if (answer.ticket != origin.ticket or self.refreshing != null) return .none;
                self.refreshing = switch (answer.state) {
                    .idle, .pending => return .none,
                    .saved => .saved,
                    .failed => .failed,
                };
                return .{ .refresh = .{
                    .origin = origin,
                    .keep_startup = answer.startup_open and !(origin.row == .model and answer.state == .saved),
                } };
            },
            .refreshed => |answer| {
                const origin = current.pending orelse return .none;
                if (answer.ticket != origin.ticket) return .none;
                const written = self.refreshing orelse return .none;
                self.saving = null;
                self.refreshing = null;
                return .{ .result = .{
                    .origin = origin,
                    .failure = if (written == .failed) .write else if (answer.failed) .read else null,
                } };
            },
        }
    }
};

test "settings model choices follow the displayed target while rechecking the current route and capabilities" {
    const provider = @import("connection.zig").Name.parse("codex").?;
    const target = picker.Target.init(provider, "displayed-model").?;
    const routes = protocol.connectionsOfRoutes(.{ .codex = .chatgpt_device, .chatgpt = .unserved, .openai = .endpoint });
    const replaced = protocol.connectionsOfRoutes(.{ .codex = .unserved, .chatgpt = .unserved, .openai = .endpoint });
    const caps: Capabilities = .{ .backend = true, .startup_model = true, .retry_models = true };
    for ([_]bool{ true, false }) |startup| {
        var requests: Requests = .{};
        const picked: Event = .modelPicked(target, startup, 41);
        try std.testing.expectEqual(.ready, requests.view(caps).model(target, startup, &routes));
        try std.testing.expectEqual(.removed, requests.view(caps).model(target, startup, &replaced));
        try std.testing.expectEqual(.removed, requests.update(picked, caps, &replaced));
        try std.testing.expectEqual(.model, requests.update(picked, .{ .backend = false }, null).unavailable);
        try std.testing.expectEqual(null, requests.view(caps).pending);
        const accepted = requests.update(picked, caps, &routes);
        if (startup) {
            try std.testing.expectEqualDeep(target, accepted.startup_model);
            try std.testing.expectEqual(null, requests.view(caps).pending);
            try std.testing.expectEqual(.model, requests.update(picked, .{ .backend = true }, &routes).unavailable);
        } else {
            try std.testing.expectEqualDeep(target, accepted.write.edit.model);
            try std.testing.expectEqual(.model, accepted.write.origin.row);
            try std.testing.expectEqual(41, accepted.write.origin.revision);
            try std.testing.expectEqual(.busy, requests.view(caps).model(target, false, &routes));
            try std.testing.expectEqual(.none, requests.update(picked, caps, &routes));
            try std.testing.expectEqualDeep(target, requests.update(.modelPicked(target, true, 42), caps, &routes).startup_model);
            try std.testing.expectEqualDeep(accepted.write.origin, requests.view(caps).pending.?);
        }
    }
}

test "settings save settles once on its own row and retains a required startup choice until a model save succeeds" {
    const provider = @import("connection.zig").Name.parse("codex").?;
    const model = picker.Target.init(provider, "chosen").?;
    const caps: Capabilities = .{ .backend = true };
    const Case = struct { edit: Edit, row: Row, state: SaveState, keep: bool };
    for ([_]Case{
        .{ .edit = .{ .model = model }, .row = .model, .state = .saved, .keep = false },
        .{ .edit = .{ .model = model }, .row = .model, .state = .failed, .keep = true },
        .{ .edit = .{ .effort = null }, .row = .effort, .state = .saved, .keep = true },
        .{ .edit = .{ .permissions = .ask }, .row = .permissions, .state = .failed, .keep = true },
        .{ .edit = .{ .notifications = false }, .row = .notifications, .state = .saved, .keep = true },
    }) |case| for ([_]bool{ true, false }) |startup| for ([_]bool{ true, false }) |read_failed| {
        var requests: Requests = .{};
        const selection: Event = .{ .choose = .{ .revision = 7, .edit = case.edit } };
        const write = requests.update(selection, caps, null).write;
        try std.testing.expectEqualDeep(case.edit, write.edit);
        try std.testing.expectEqual(case.row, write.origin.row);
        try std.testing.expectEqual(7, write.origin.revision);
        for ([_]SaveState{ .idle, .pending }) |state| {
            try std.testing.expectEqual(.none, requests.update(.{ .observed = .{ .ticket = write.origin.ticket, .state = state, .startup_open = startup } }, caps, null));
            try std.testing.expectEqual(.busy, requests.view(caps).activate(.notifications));
            try std.testing.expectEqual(.none, requests.update(selection, caps, null));
        }
        const answer: Event = .{ .observed = .{ .ticket = write.origin.ticket, .state = case.state, .startup_open = startup } };
        const refresh = requests.update(answer, caps, null).refresh;
        try std.testing.expectEqualDeep(write.origin, refresh.origin);
        try std.testing.expectEqual(startup and case.keep, refresh.keep_startup);
        try std.testing.expectEqual(.none, requests.update(answer, caps, null));
        const reread: Event = .{ .refreshed = .{ .ticket = refresh.origin.ticket, .failed = read_failed } };
        const result = requests.update(reread, caps, null).result;
        try std.testing.expectEqualDeep(write.origin, result.origin);
        if (case.state == .failed) {
            try std.testing.expectEqual(.write, result.failure.?);
        } else if (read_failed) {
            try std.testing.expectEqual(.read, result.failure.?);
        } else try std.testing.expectEqual(null, result.failure);
        try std.testing.expectEqual(.read, requests.view(caps).activate(case.row));
        try std.testing.expectEqual(.none, requests.update(reread, caps, null));
        const retry = requests.update(selection, caps, null).write;
        try std.testing.expect(retry.origin.ticket != write.origin.ticket);
        try std.testing.expectEqual(.none, requests.update(answer, caps, null));
        try std.testing.expectEqual(.none, requests.update(reread, caps, null));
        try std.testing.expectEqualDeep(retry.origin, requests.view(caps).pending.?);
        const refresh_again = requests.update(.{ .observed = .{ .ticket = retry.origin.ticket, .state = .saved, .startup_open = false } }, caps, null).refresh;
        try std.testing.expectEqual(.none, requests.update(reread, caps, null));
        const recovered = requests.update(.{ .refreshed = .{ .ticket = refresh_again.origin.ticket, .failed = false } }, caps, null).result;
        try std.testing.expectEqualDeep(retry.origin, recovered.origin);
        try std.testing.expectEqual(null, recovered.failure);
    };
}

test "settings toggle binds the complete displayed value or the fresh read and recovers after launch refusal" {
    const fresh: Toggle = .{ .revision = 12, .enabled = false };
    const displayed: Toggle = .{ .revision = 9, .enabled = true };
    const caps: Capabilities = .{ .backend = true };
    var requests: Requests = .{};
    const first = requests.update(.{ .choose = .toggle(displayed, fresh) }, caps, null).write;
    try std.testing.expectEqual(9, first.origin.revision);
    try std.testing.expect(!first.edit.notifications);
    const failure = requests.update(.{ .rejected = first.origin.ticket }, caps, null).result;
    try std.testing.expectEqualDeep(first.origin, failure.origin);
    try std.testing.expectEqual(.write, failure.failure.?);
    const next = requests.update(.{ .choose = .toggle(null, fresh) }, caps, null).write;
    try std.testing.expectEqual(12, next.origin.revision);
    try std.testing.expect(next.edit.notifications);
    try std.testing.expectEqual(.none, requests.update(.{ .rejected = first.origin.ticket }, caps, null));
    try std.testing.expectEqualDeep(next.origin, requests.view(caps).pending.?);
}

test "settings retries only the lookup a person chose when the backend can request models" {
    const target = picker.Target.init(@import("connection.zig").Name.parse("codex"), "chosen").?;
    const lookup: picker.Lookup = .{ .target = target, .revision = 5 };
    const caps: Capabilities = .{ .backend = true, .retry_models = true };
    var requests: Requests = .{};
    try std.testing.expectEqualDeep(lookup, requests.update(.{ .retry = lookup }, caps, null).retry.?);
    try std.testing.expectEqual(null, requests.update(.{ .retry = lookup }, .{ .backend = true }, null).retry);
    try std.testing.expectEqual(null, requests.view(caps).pending);
    _ = requests.update(.{ .choose = .{ .revision = 9, .edit = .{ .effort = .high } } }, caps, null).write;
    try std.testing.expectEqual(.none, requests.update(.{ .retry = lookup }, caps, null));
}
