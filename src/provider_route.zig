const std = @import("std");
const connection = @import("connection.zig");
const provider_name = @import("provider_name.zig");
const Provider = provider_name.Provider;

pub const Route = enum { unserved, endpoint, chatgpt_device, key_file, chatgpt_plan };

pub const max_served = connection.max_served;
comptime {
    if (built_in_names.len > connection.max_built_in) @compileError("connection.max_built_in is below the built-in provider count");
}

pub const Label = struct {
    bytes: [connection.max_label_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn parse(text: []const u8) ?Label {
        if (text.len > connection.max_label_bytes) return null;
        var label: Label = .{ .len = @intCast(text.len) };
        @memcpy(label.bytes[0..text.len], text);
        return label;
    }

    pub fn slice(self: *const Label) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Entry = struct {
    name: connection.Name,
    label: Label,
    route: Route,
    codec: provider_name.Codec,
    web_search: bool,
    policy: ?*const connection.Connection = null,
    paused_until_ms: i64 = 0,
};

pub const Served = struct {
    entries: [max_served]Entry = undefined,
    len: usize = 0,
    /// Counts every pause set, lifted or ended, so an idle loop knows admission's answer may have changed.
    pacing: u64 = 0,

    pub fn put(self: *Served, entry: Entry) error{ServedFull}!void {
        if (self.len == max_served) return error.ServedFull;
        self.entries[self.len] = entry;
        self.len += 1;
    }

    pub fn items(self: *const Served) []const Entry {
        return self.entries[0..self.len];
    }

    pub fn of(self: *const Served, name: []const u8) ?*const Entry {
        for (self.items()) |*entry| if (std.mem.eql(u8, entry.name.slice(), name)) return entry;
        return null;
    }

    fn mutableOf(self: *Served, name: []const u8) ?*Entry {
        for (self.entries[0..self.len]) |*entry| if (std.mem.eql(u8, entry.name.slice(), name)) return entry;
        return null;
    }

    /// Pauses admission for a served name until `until_ms`. A later pause keeps the later deadline.
    /// Returns false when the name is not served.
    pub fn pause(self: *Served, name: []const u8, until_ms: i64) bool {
        const entry = self.mutableOf(name) orelse return false;
        if (until_ms > entry.paused_until_ms) {
            entry.paused_until_ms = until_ms;
            self.pacing +%= 1;
        }
        return true;
    }

    /// Clears a pause, e.g. after the first success on the connection.
    pub fn resumeName(self: *Served, name: []const u8) void {
        const entry = self.mutableOf(name) orelse return;
        if (entry.paused_until_ms == 0) return;
        entry.paused_until_ms = 0;
        self.pacing +%= 1;
    }

    /// Clears every pause whose deadline is <= `now_ms`. The execution loop calls it at the top of each
    /// admission pass; every change bumps `pacing`, which the loop's idle keys include.
    pub fn release(self: *Served, now_ms: i64) void {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.paused_until_ms == 0 or entry.paused_until_ms > now_ms) continue;
            entry.paused_until_ms = 0;
            self.pacing +%= 1;
        }
    }

    /// The earliest pause deadline still set, which the loop wakes at.
    pub fn nextPauseEnd(self: *const Served) ?i64 {
        var earliest: ?i64 = null;
        for (self.items()) |entry| {
            if (entry.paused_until_ms == 0) continue;
            earliest = if (earliest) |at| @min(at, entry.paused_until_ms) else entry.paused_until_ms;
        }
        return earliest;
    }

    /// True when the name is served and not paused. `@served` ignores pauses.
    /// Call `release` first so expired pauses are cleared.
    pub fn admits(self: *const Served, name: []const u8) bool {
        const entry = self.of(name) orelse return false;
        return entry.route != .unserved and entry.paused_until_ms == 0;
    }

    pub fn allowsModel(self: *const Served, name: []const u8, model: []const u8) bool {
        const entry = self.of(name) orelse return true;
        const policy = entry.policy orelse return true;
        return connection.allows(policy, model);
    }

    pub fn servesModel(self: *const Served) bool {
        return self.len != 0;
    }

    pub fn route(self: *const Served, name: []const u8) Route {
        return if (self.of(name)) |entry| entry.route else .unserved;
    }

    pub fn codecOf(self: *const Served, name: []const u8) ?provider_name.Codec {
        if (self.of(name)) |entry| return entry.codec;
        const built_in = builtInOf(connection.Name.parse(name) orelse return null) orelse return null;
        return built_in.facts().codec;
    }

    pub fn runsTool(self: *const Served, name: []const u8, tool: []const u8) bool {
        if (self.of(name)) |entry| return entry.web_search and std.mem.eql(u8, tool, "web_search");
        const built_in = builtInOf(connection.Name.parse(name) orelse return false) orelse return false;
        return built_in.runsTool(tool);
    }
};

pub fn nameOf(provider: Provider) connection.Name {
    return connection.Name.parse(@tagName(provider)).?;
}

pub fn builtIn(provider: Provider, route: Route) Entry {
    return .{
        .name = nameOf(provider),
        .label = Label.parse(provider.facts().shown).?,
        .route = route,
        .codec = provider.facts().codec,
        .web_search = provider.runsTool("web_search"),
    };
}

pub fn builtInOf(name: connection.Name) ?Provider {
    return std.meta.stringToEnum(Provider, name.slice());
}

pub fn builtIns(route: Route) Served {
    var served: Served = .{};
    inline for (std.enums.values(Provider)) |provider| served.put(builtIn(provider, route)) catch unreachable;
    return served;
}

pub const built_in_names = blk: {
    var names: [std.enums.values(Provider).len]connection.Name = undefined;
    for (std.enums.values(Provider), 0..) |provider, at| names[at] = nameOf(provider);
    break :blk names;
};

pub fn shownOf(served: *const Served, name: *const connection.Name) []const u8 {
    if (served.of(name.slice())) |entry| return entry.label.slice();
    if (builtInOf(name.*)) |provider| return provider.facts().shown;
    return name.slice();
}

pub fn loginOf(name: connection.Name) ?[]const u8 {
    return if (builtInOf(name)) |provider| provider.facts().login else null;
}

pub fn signInOf(name: connection.Name) ?[]const u8 {
    return if (builtInOf(name)) |provider| provider.facts().sign_in else null;
}

test "CM-49 served lookup finds exactly the listed names" {
    var served: Served = .{};
    try std.testing.expect(!served.servesModel());
    try std.testing.expectEqual(@as(?*const Entry, null), served.of("codex"));
    const codex = builtIn(.codex, .endpoint);
    try served.put(codex);
    try served.put(builtIn(.chatgpt, .chatgpt_plan));
    try std.testing.expect(served.servesModel());
    try std.testing.expectEqual(Route.endpoint, served.of("codex").?.route);
    try std.testing.expectEqual(Route.chatgpt_plan, served.of("chatgpt").?.route);
    for ([_][]const u8{ "openai", "cod", "codexx", "Codex", "CHATGPT", "", "chatgpt-" }) |name| {
        try std.testing.expectEqual(@as(?*const Entry, null), served.of(name));
    }
    var full: Served = .{};
    var buffer: [max_served + 1][8]u8 = undefined;
    for (0..max_served) |index| {
        const name = std.fmt.bufPrint(&buffer[index], "c{d}", .{index}) catch unreachable;
        var entry = codex;
        entry.name = connection.Name.parse(name).?;
        try full.put(entry);
    }
    try std.testing.expectEqual(@as(usize, max_served), full.items().len);
    try std.testing.expect(full.of("c15") != null);
    try std.testing.expect(full.of("c16") == null);
    try std.testing.expectError(error.ServedFull, full.put(codex));
    try std.testing.expect(full.of("codex") == null);
}

test "served pause admits only after its deadline and keeps the name served" {
    var served = builtIns(.endpoint);
    const codex = "codex";
    try std.testing.expect(served.admits(codex));
    try std.testing.expect(served.pause(codex, 5000));
    try std.testing.expect(!served.admits(codex));
    served.release(4999);
    try std.testing.expectEqual(@as(?i64, 5000), served.nextPauseEnd());
    try std.testing.expect(!served.admits(codex));
    served.release(5000);
    try std.testing.expectEqual(@as(?i64, null), served.nextPauseEnd());
    try std.testing.expect(served.admits(codex));
    try std.testing.expectEqual(Route.endpoint, served.route(codex));
    try std.testing.expect(served.pause(codex, 7000));
    served.resumeName(codex);
    try std.testing.expect(served.admits(codex));
    try std.testing.expect(!served.pause("openai-missing", 5000));
    try std.testing.expect(!served.admits("openai-missing"));
    served.resumeName("openai-missing");
    try std.testing.expect(served.admits("openai"));
}

test "served pause keeps the later deadline when paused again" {
    var served = builtIns(.endpoint);
    try std.testing.expect(served.pause("codex", 9000));
    try std.testing.expect(served.pause("codex", 8000));
    served.release(8500);
    try std.testing.expectEqual(@as(?i64, 9000), served.nextPauseEnd());
    try std.testing.expect(!served.admits("codex"));
    served.release(9000);
    try std.testing.expectEqual(@as(?i64, null), served.nextPauseEnd());
    try std.testing.expect(served.admits("codex"));
}

test "served release clears expired pauses, keeps the earliest deadline, and counts every change" {
    var served = builtIns(.endpoint);
    const before = served.pacing;
    served.release(1000);
    try std.testing.expectEqual(@as(?i64, null), served.nextPauseEnd());
    try std.testing.expect(served.pause("codex", 9000));
    try std.testing.expect(served.pause("openai", 7000));
    served.release(7000);
    try std.testing.expectEqual(@as(?i64, 9000), served.nextPauseEnd());
    try std.testing.expect(served.admits("openai"));
    try std.testing.expect(!served.admits("codex"));
    served.release(9000);
    try std.testing.expectEqual(@as(?i64, null), served.nextPauseEnd());
    try std.testing.expect(served.admits("codex"));
    try std.testing.expect(served.admits("openai"));
    try std.testing.expectEqual(before + 4, served.pacing);
    served.release(10_000);
    served.resumeName("codex");
    try std.testing.expect(served.pause("codex", 0));
    try std.testing.expectEqual(before + 4, served.pacing);
}

test "served pause leaves other connections admitted and unpaused on first success" {
    var served: Served = .{};
    try served.put(builtIn(.codex, .endpoint));
    try served.put(builtIn(.chatgpt, .chatgpt_plan));
    try std.testing.expect(served.pause("codex", 9000));
    try std.testing.expect(!served.admits("codex"));
    try std.testing.expect(served.admits("chatgpt"));
    try std.testing.expect(served.route("codex") == .endpoint);
    served.resumeName("codex");
    try std.testing.expect(served.admits("codex"));
    try std.testing.expect(!served.admits("nope"));
    try std.testing.expect(served.route("nope") == .unserved);
}

test "built-in entries carry each provider's codec and web_search" {
    const served = builtIns(.endpoint);
    try std.testing.expectEqual(@as(usize, 3), served.items().len);
    for (std.enums.values(Provider)) |provider| {
        const entry = served.of(@tagName(provider)).?;
        try std.testing.expectEqual(provider.facts().codec, entry.codec);
        try std.testing.expect(entry.web_search);
        try std.testing.expectEqual(Route.endpoint, entry.route);
    }
}

test "CM-64 connection display labels preserve precedence and borrowed lifetime" {
    var served: Served = .{};
    var codex_entry = builtIn(.codex, .endpoint);
    codex_entry.label = Label.parse("Device route").?;
    try served.put(codex_entry);
    try served.put(.{ .name = connection.Name.parse("alpha").?, .label = Label.parse("Alpha Gateway").?, .route = .key_file, .codec = .@"openai-responses/3", .web_search = false });
    const alpha = connection.Name.parse("alpha").?;
    const codex = connection.Name.parse("codex").?;
    const openai = connection.Name.parse("openai").?;
    var beta = connection.Name.parse("beta").?;
    try std.testing.expectEqualStrings("Alpha Gateway", shownOf(&served, &alpha));
    const served_label = shownOf(&served, &codex);
    try std.testing.expectEqualStrings("Device route", served_label);
    try std.testing.expectEqual(@intFromPtr(served.of("codex").?.label.slice().ptr), @intFromPtr(served_label.ptr));
    try std.testing.expectEqualStrings("OpenAI", shownOf(&served, &openai));
    const fallback = shownOf(&served, &beta);
    try std.testing.expectEqualStrings("beta", fallback);
    try std.testing.expectEqual(@intFromPtr(beta.slice().ptr), @intFromPtr(fallback.ptr));
    beta.bytes[0] = 'B';
    try std.testing.expectEqualStrings("Beta", fallback);
}

test "CM-65 connection login lookup returns only built-in commands" {
    const Expected = std.enums.EnumArray(Provider, []const u8);
    const expected = Expected.init(.{
        .codex = "rui auth login chatgpt --device-code",
        .chatgpt = "rui auth login chatgpt",
        .openai = "rui auth login openai",
    });
    for (std.enums.values(Provider)) |provider| {
        try std.testing.expectEqualStrings(expected.get(provider), loginOf(connection.Name.parse(@tagName(provider)).?).?);
    }
    for ([_][]const u8{ "alpha", "beta" }) |name| {
        try std.testing.expectEqual(@as(?[]const u8, null), loginOf(connection.Name.parse(name).?));
    }
}
