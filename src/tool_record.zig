const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const built_in_tool = @import("built_in_tool.zig");
const content_string = @import("content_string.zig");
const tool_name = @import("tool_name.zig");
const tool_presentation = @import("tool_presentation.zig");

pub const message_agent_max_text_bytes = 64 * 1024;

// Linux: execve rejects one argument of 128 KiB including its NUL (MAX_ARG_STRLEN
// with 4 KiB pages), and a small stack rlimit leaves argv plus environment a 128 KiB floor.
const linux_max_arg_bytes: usize = 128 * 1024;
const shell_argv_headroom_bytes: usize = 8 * 1024;
pub const bash_max_command_bytes: usize = linux_max_arg_bytes - shell_argv_headroom_bytes;
pub const bash_max_stdin_bytes: usize = bash_max_command_bytes;

pub const Owner = enum {
    rui,
    provider,
    mcp,
    app,
    imported,

    pub fn offered(self: Owner) bool {
        return self != .imported;
    }
};

pub const Replay = enum { unsafe, safe };

pub const AppPolicy = struct {
    replay: Replay = .unsafe,
    restart_limit: u8 = default_app_restart_limit,
    wait_ms: u32 = default_app_wait_ms,

    pub fn canonical(self: AppPolicy) AppPolicy {
        var policy = self;
        if (self.replay == .unsafe) policy.restart_limit = 0;
        return policy;
    }

    pub fn valid(self: AppPolicy) bool {
        return self.restart_limit <= max_app_restart_limit and self.wait_ms >= min_app_wait_ms and self.wait_ms <= max_app_wait_ms;
    }
};

pub const default_app_restart_limit: u8 = 3;
pub const default_app_wait_ms: u32 = 900_000;
pub const max_app_restart_limit: u8 = 16;
pub const min_app_wait_ms: u32 = 1_000;
pub const max_app_wait_ms: u32 = 3_600_000;

pub const max_server_bytes = tool_name.max_bytes;

pub fn runnerOf(tool: *const Record) ?Runner {
    if (ownerRunner(tool.owner)) |by_owner| return by_owner;
    const row = activeRow(tool.name) orelse return null;
    return if (row.record.owner == tool.owner) row.runner else null;
}

pub fn asksFirst(tool: *const Record) bool {
    if (tool.owner != .rui) return tool.owner != .imported;
    const row = activeRow(tool.name) orelse return true;
    return row.asks;
}

pub const Record = struct {
    name: []const u8,
    remote_name: []const u8 = "",
    description: []const u8 = "",
    input_schema: []const u8 = "",
    owner: Owner,
    server: []const u8 = "",
    app: AppPolicy = .{},

    pub fn validMetadata(self: *const Record) bool {
        return tool_name.valid(self.name) and validServer(self) and validRemoteName(self) and (self.owner != .app or self.app.valid());
    }

    pub fn remoteName(self: *const Record) []const u8 {
        return remoteNameOf(self.name, self.remote_name);
    }

    pub fn storedRemoteName(self: *const Record) []const u8 {
        return if (std.mem.eql(u8, self.remoteName(), self.name)) "" else self.remote_name;
    }
};

pub fn remoteNameOf(name: []const u8, remote_name: []const u8) []const u8 {
    return if (remote_name.len == 0) name else remote_name;
}

pub const Text = enum { description, input_schema };

pub fn unavailable(owner: Owner, text: Text) []const u8 {
    return switch (text) {
        .description => "",
        .input_schema => if (owner == .provider) "" else "{\"type\":\"object\"}",
    };
}

pub fn storedDigest(owner: Owner, text: Text, digest: ?[32]u8) [32]u8 {
    return digest orelse content_string.digest(unavailable(owner, text));
}

pub const max_name_bytes = tool_name.max_bytes;
pub const max_remote_bytes = tool_name.max_remote_bytes;

pub const max_tools = tool_name.max_tools;

pub fn recordDigest(member: *const Record) [32]u8 {
    return (RecordIdentity{
        .name = member.name,
        .remote_name = member.remote_name,
        .owner = member.owner,
        .server = member.server,
        .description = content_string.digest(member.description),
        .input_schema = content_string.digest(member.input_schema),
        .app = if (member.owner == .app) member.app else null,
    }).digest();
}

pub const RecordIdentity = struct {
    name: []const u8,
    remote_name: []const u8,
    owner: Owner,
    server: []const u8,
    description: [32]u8,
    input_schema: [32]u8,
    app: ?AppPolicy,

    pub fn digest(self: *const RecordIdentity) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hashField(&hash, "rui/tool-record/v1");
        hashField(&hash, self.name);
        if (self.remote_name.len != 0 and !std.mem.eql(u8, self.remote_name, self.name)) {
            hashField(&hash, "rui/tool-record/remote-name");
            hashField(&hash, self.remote_name);
        }
        hashField(&hash, @tagName(self.owner));
        hashField(&hash, self.server);
        hash.update(&self.description);
        hash.update(&self.input_schema);
        if (self.app) |policy| {
            const stored = policy.canonical();
            hashField(&hash, "rui/tool-record/app-policy");
            hashField(&hash, @tagName(stored.replay));
            hashField(&hash, &.{stored.restart_limit});
            var wait: [4]u8 = undefined;
            std.mem.writeInt(u32, &wait, stored.wait_ms, .big);
            hashField(&hash, &wait);
        }
        return hash.finalResult();
    }
};

pub const SetDigest = struct {
    hash: std.crypto.hash.sha2.Sha256,

    pub fn init() SetDigest {
        var out: SetDigest = .{ .hash = .init(.{}) };
        hashField(&out.hash, "rui/tool-set/v2");
        return out;
    }

    pub fn add(self: *SetDigest, member: *const [32]u8) void {
        self.hash.update(member);
    }

    pub fn final(self: *SetDigest) [32]u8 {
        return self.hash.finalResult();
    }
};

fn hashField(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, value.len, .big);
    hash.update(&length);
    hash.update(value);
}

pub const UnavailableServers = struct {
    labels: Bounded(HostToolSet.max_refusal_message_bytes) = .{},
    first: usize = 0,
    count: usize = 0,
    overflow: bool = false,

    pub fn add(self: *UnavailableServers, label: []const u8) void {
        self.count += 1;
        if (self.overflow) return;
        const before = self.labels.slice().len;
        const offset = before + @as(usize, if (before == 0) 0 else 2);
        if (offset + label.len > self.labels.bytes.len) {
            self.overflow = true;
            return;
        }
        if (before == 0) self.first = label.len else @memcpy(self.labels.bytes[before..offset], ", ");
        @memcpy(self.labels.bytes[offset..][0..label.len], label);
        self.labels.len = @intCast(offset + label.len);
    }

    fn write(self: *const UnavailableServers, out: *std.Io.Writer) !void {
        if (self.count == 0) return;
        if (self.count == 1) return out.print("; MCP server {s} is unavailable and may provide it", .{self.labels.slice()});
        try out.writeAll("; MCP servers ");
        const suffix = " are unavailable and may provide it";
        if (self.overflow or self.labels.slice().len + suffix.len > out.unusedCapacityLen()) {
            try out.print("{s} and {d} others", .{ self.labels.slice()[0..self.first], self.count - 1 });
        } else try out.writeAll(self.labels.slice());
        try out.writeAll(suffix);
    }
};

pub const RequestedNames = struct {
    const Match = struct { owner: Owner, digest: [32]u8 };
    const Slot = packed struct {
        offset: std.math.IntFittingRange(0, tool_name.max_names_bytes),
        tag: std.math.IntFittingRange(0, @typeInfo(Owner).@"enum".field_names.len) = 0,
    };
    bytes: []const u8 = "",
    count: usize = 0,
    slots: [max_tools]Slot = undefined,
    digests: [max_tools][32]u8 = undefined,

    pub fn init(self: *RequestedNames, bytes: []const u8) void {
        self.count = 0;
        self.extend(bytes);
    }

    pub fn extend(self: *RequestedNames, bytes: []const u8) void {
        var offset: usize = if (self.count == 0) 0 else self.bytes.len + 1;
        self.bytes = bytes;
        while (offset < bytes.len) {
            self.slots[self.count] = .{ .offset = @intCast(offset) };
            self.count += 1;
            offset = (std.mem.indexOfScalarPos(u8, bytes, offset, ' ') orelse bytes.len) + 1;
        }
    }

    fn position(self: *const RequestedNames, name: []const u8) ?usize {
        var lo: usize = 0;
        var hi = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const end = if (mid + 1 == self.count) self.bytes.len else self.slots[mid + 1].offset - 1;
            switch (std.mem.order(u8, self.bytes[self.slots[mid].offset..end], name)) {
                .eq => return mid,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    pub fn covers(self: *const RequestedNames, name: []const u8) bool {
        return self.position(name) != null;
    }

    pub fn save(self: *RequestedNames, name: []const u8, owner: Owner, digest: [32]u8) !void {
        const i = self.position(name) orelse return error.CorruptStore;
        if (self.slots[i].tag != 0) return error.CorruptStore;
        self.slots[i].tag = 1 + @backingInt(owner);
        self.digests[i] = digest;
    }

    fn match(self: *const RequestedNames, name: []const u8) ?Match {
        const i = self.position(name) orelse return null;
        if (self.slots[i].tag == 0) return null;
        return .{ .owner = @fromBackingInt(@intCast(self.slots[i].tag - 1)), .digest = self.digests[i] };
    }
};

pub const HostToolSet = struct {
    requested: ?*const RequestedNames = null,
    records: []const Record,
    digests: []const [32]u8,

    configured_servers: []const []const u8 = &.{},
    unavailable: ?*const UnavailableServers = null,
    apps: []const Record = &.{},
    app_digests: []const [32]u8 = &.{},

    pub const Resolution = union(enum) { found: usize, matched: RequestedNames.Match, app: usize, unknown_tool, mcp_server_unavailable };
    pub const max_refusal_message_bytes = 768;

    pub const MissingTool = struct {
        const start_agent_suffix = " (mcp_server_unavailable). Nothing was started.";
        text: Bounded(max_refusal_message_bytes - start_agent_suffix.len) = .{},

        pub fn write(self: *const MissingTool, out: *std.Io.Writer) !void {
            try out.writeAll(self.text.slice());
        }
    };

    pub fn missingTool(self: *const HostToolSet, name: []const u8) MissingTool {
        var detail: MissingTool = .{};
        var writer = std.Io.Writer.fixed(&detail.text.bytes);
        self.describeMissingTool(name, &writer) catch unreachable;
        detail.text.len = writer.buffered().len;
        return detail;
    }

    fn describeMissingTool(self: *const HostToolSet, name: []const u8, out: *std.Io.Writer) !void {
        try out.print("spec.tools: {s} is not a known tool", .{name});
        if (self.unavailable) |known| return known.write(out);
        const summary = self.unavailableServers();
        try summary.write(out);
    }

    pub fn unavailableServers(self: *const HostToolSet) UnavailableServers {
        var result: UnavailableServers = .{};
        var empty = self.emptyServers();
        while (empty.next()) |label| result.add(label);
        return result;
    }

    pub fn hasHost(self: *const HostToolSet, name: []const u8) bool {
        if (self.find(name) != null) return true;
        const queried = self.requested orelse return false;
        return queried.match(name) != null;
    }

    pub fn resolve(self: *const HostToolSet, name: []const u8) Resolution {
        if (self.find(name)) |index| return .{ .found = index };
        if (self.requested) |queried| if (queried.match(name)) |hit| return .{ .matched = hit };
        if (self.findApp(name)) |index| return .{ .app = index };
        if (self.unavailable) |known| return if (known.count == 0) .unknown_tool else .mcp_server_unavailable;
        var empty = self.emptyServers();
        if (empty.next() != null) return .mcp_server_unavailable;
        return .unknown_tool;
    }

    pub const EmptyServers = struct {
        host_tool_set: *const HostToolSet,
        at: usize = 0,

        pub fn next(self: *EmptyServers) ?[]const u8 {
            while (self.at < self.host_tool_set.configured_servers.len) {
                const name = self.host_tool_set.configured_servers[self.at];
                self.at += 1;
                for (self.host_tool_set.records) |entry| {
                    if (entry.owner == .mcp and std.mem.eql(u8, entry.server, name)) break;
                } else return name;
            }
            return null;
        }
    };

    pub fn emptyServers(self: *const HostToolSet) EmptyServers {
        return .{ .host_tool_set = self };
    }

    pub fn find(self: *const HostToolSet, name: []const u8) ?usize {
        var low: usize = 0;
        var high = self.records.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, self.records[middle].name, name)) {
                .eq => return middle,
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return null;
    }

    pub fn findApp(self: *const HostToolSet, name: []const u8) ?usize {
        var low: usize = 0;
        var high = self.apps.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, self.apps[middle].name, name)) {
                .eq => return middle,
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return null;
    }

    pub fn valid(self: *const HostToolSet) bool {
        if (self.records.len != self.digests.len) return false;
        for (self.records, self.digests, 0..) |*each, digest, index| {
            if (!each.validMetadata()) return false;
            if (index != 0 and std.mem.order(u8, self.records[index - 1].name, each.name) != .lt) return false;
            if (!std.mem.eql(u8, &digest, &recordDigest(each))) return false;
        }
        return true;
    }
};

pub fn validServer(each: *const Record) bool {
    return if (each.owner == .mcp) tool_name.valid(each.server) else each.server.len == 0;
}

pub fn validRemoteName(each: *const Record) bool {
    if (each.remote_name.len == 0 or std.mem.eql(u8, each.name, each.remote_name)) return true;
    if (each.owner != .mcp) return false;
    var buffer: [tool_name.max_bytes]u8 = undefined;
    for ([_]bool{ false, true }) |qualified| {
        const alias = tool_name.mcpAlias(each.server, each.remote_name, qualified, &buffer) orelse return false;
        if (std.mem.eql(u8, each.name, alias.name)) return true;
    }
    return false;
}

pub const DetailMember = struct { owner: Owner, name: []const u8 };

pub fn setDetailBytes(comptime members: usize) usize {
    return namesDetailBytes(members * max_name_bytes, members);
}

/// MySQL: JSON_OBJECT writes a space after each comma and colon, and migrated rows keep that text.
pub fn namesDetailBytes(comptime name_bytes: usize, comptime members: usize) usize {
    comptime var frame: usize = "{}".len;
    inline for (std.enums.values(Owner), 0..) |owner, index| frame += @tagName(owner).len + "\"\": []".len + @as(usize, if (index != 0) ", ".len else 0);
    return name_bytes + members * "\"\", ".len + frame;
}

pub fn setDetail(out: []u8, members: []const DetailMember) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    writeDetail(&writer, members) catch unreachable;
    return writer.buffered();
}

fn writeDetail(writer: *std.Io.Writer, members: []const DetailMember) std.Io.Writer.Error!void {
    try writer.writeByte('{');
    for (std.enums.values(Owner), 0..) |owner, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("\"{s}\":[", .{@tagName(owner)});
        var first = true;
        for (members) |member| if (member.owner == owner) {
            if (!first) try writer.writeByte(',');
            first = false;
            try writer.print("\"{s}\"", .{member.name});
        };
        try writer.writeByte(']');
    }
    try writer.writeByte('}');
}

pub const max_result_excerpt_bytes: u32 = 20_000;

pub const Profile = struct { excerpt_bytes: u32, retain: bool };

pub const Runner = enum {
    bash,
    read_image,
    github_pr_watch,
    core,
    mcp,
    provider,
    app,
    timer,
    imported,

    pub fn takesForeignArguments(self: Runner) bool {
        return switch (self) {
            .mcp, .app => true,
            .bash, .read_image, .github_pr_watch, .core, .provider, .timer, .imported => false,
        };
    }

    pub fn resultProfile(self: Runner, bash_offered: bool) Profile {
        return switch (self) {
            .bash => .{ .excerpt_bytes = max_result_excerpt_bytes, .retain = true },
            .mcp => .{ .excerpt_bytes = 10_000, .retain = bash_offered },
            .read_image, .timer => .{ .excerpt_bytes = 0, .retain = false },
            .github_pr_watch => .{ .excerpt_bytes = 10_000, .retain = true },
            .core => .{ .excerpt_bytes = 0, .retain = false },
            .app => .{ .excerpt_bytes = 10_000, .retain = bash_offered },
            .imported => .{ .excerpt_bytes = 10_000, .retain = true },
            .provider => unreachable,
        };
    }

    pub fn stoppedText(self: Runner, result: []const u8) []const u8 {
        return switch (self) {
            .bash => @import("action_text.zig").stopped_before_admission,
            .read_image => "Stopped before this image read completed.",
            .github_pr_watch => "Stopped before this GitHub watch completed.",
            .timer => "Stopped the recurring timer.",
            .mcp => result,
            .app => "Stopped before the app returned a result.",
            .core => @import("mcp_action_text.zig").management_stopped,
            .provider, .imported => unreachable,
        };
    }

    pub fn indeterminateText(self: Runner) []const u8 {
        return switch (self) {
            .bash => @import("bash_action_text.zig").indeterminate,
            .read_image => "The Host stopped before saving this image read result. The read may have completed; it was not automatically repeated.",
            .github_pr_watch => "The Host stopped during this GitHub watch. The watch was not automatically repeated.",
            .timer => "The Host stopped while this timer was running. The timer was not automatically restarted.",
            .mcp => @import("mcp_action_text.zig").indeterminate,
            .app => "The Host stopped while this app call was running. The app may have run it; it was not automatically repeated.",
            .imported => "The source of this imported history stopped before this call returned. Rui did not run it.",
            .core => @import("mcp_action_text.zig").management_indeterminate,
            .provider => unreachable,
        };
    }
};

pub const owner_runners = [_]struct { owner: Owner, runner: Runner }{
    .{ .owner = .mcp, .runner = .mcp },
    .{ .owner = .provider, .runner = .provider },
    .{ .owner = .app, .runner = .app },
    .{ .owner = .imported, .runner = .imported },
};

pub fn ownerRunner(owner: Owner) ?Runner {
    for (owner_runners) |rule| if (rule.owner == owner) return rule.runner;
    return null;
}

const private_read = @import("codecs/responses_clock.zig");
const clock_record: Record = .{
    .name = private_read.name,
    .owner = .rui,
    .description = private_read.description,
    .input_schema = private_read.input_schema,
};

pub fn requiredRead(codec: @import("provider_name.zig").Codec) ?*const Record {
    return if (bundled and codec.clientClock()) &clock_record else null;
}

pub const BuiltInRow = struct {
    record: *const Record,
    runner: Runner,
    asks: bool = true,
};

pub const web_search_record: Record = .{ .name = "web_search", .owner = .provider };
pub const catalog = @import("bundled_records.zig").Catalog(@This());
const active_rows = catalog.public ++ [_]BuiltInRow{.{ .record = &clock_record, .runner = .core, .asks = false }};
const bundled = @import("build_options").bundled_tools;
pub const registrations: []const BuiltInRow = if (bundled) &active_rows else &.{};

pub fn isPrivate(selected: *const Record) bool {
    return selected == &clock_record;
}

pub fn activeRow(name: []const u8) ?BuiltInRow {
    for (registrations) |row| if (std.mem.eql(u8, row.record.name, name)) return row;
    return null;
}

const StoredTool = struct {
    record: Record,
    runner: Runner,
    permission: Permission,

    const Permission = enum { automatic, ask };

    fn init(name: []const u8, runner: Runner, permission: Permission) StoredTool {
        return .{
            .record = .{ .name = name, .owner = if (runner == .provider) .provider else .rui },
            .runner = runner,
            .permission = permission,
        };
    }

    fn named(name: []const u8) ?*const StoredTool {
        for (&stored_rows) |*row| {
            if (std.mem.eql(u8, name, row.record.name)) return row;
        }
        return null;
    }
};

const stored_rows = [_]StoredTool{
    .init("bash", .bash, .ask),
    .init("configure_mcp_server", .core, .ask),
    .init("curr_time", .core, .automatic),
    .init("find_tools", .core, .automatic),
    .init("list_mcp_servers", .core, .automatic),
    .init("list_models", .core, .automatic),
    .init("message_agent", .core, .automatic),
    .init("read_image", .read_image, .ask),
    .init("read_transcript", .core, .automatic),
    .init("search_sessions", .core, .automatic),
    .init("shell", .bash, .ask),
    .init("skill", .core, .automatic),
    .init("start_agent", .core, .automatic),
    .init("stop_action", .core, .automatic),
    .init("timer", .timer, .ask),
    .init("watch_github", .github_pr_watch, .ask),
    .init("watch_github_pr", .github_pr_watch, .ask),
    .init("web_search", .provider, .ask),
};

pub fn storedBuiltIn(digest: *const [32]u8) ?*const Record {
    for (&stored_rows) |*row| {
        const owned = &row.record;
        if (owned.owner == .rui and std.mem.eql(u8, digest, &content_string.digest(owned.name))) return owned;
    }
    return null;
}

pub fn storedRunner(name: []const u8) ?Runner {
    return (StoredTool.named(name) orelse return null).runner;
}

pub fn storedAsksFirst(name: []const u8) ?bool {
    return (StoredTool.named(name) orelse return null).permission == .ask;
}

pub const retired_names = [_][]const u8{ "read_action", built_in_tool.legacy_pr_name };

pub const sql = struct {
    pub fn privateRead(comptime owner: []const u8, comptime name: []const u8) []const u8 {
        return "(" ++ owner ++ "='rui' AND " ++ name ++ "='" ++ private_read.name ++ "')";
    }

    fn quotedNames(comptime words: []const []const u8) []const u8 {
        comptime {
            var list: []const u8 = "";
            for (words) |word| list = list ++ (if (list.len == 0) "" else ",") ++ "'" ++ word ++ "'";
            return "(" ++ list ++ ")";
        }
    }

    pub fn reservedByPrivateRead(comptime name: []const u8) []const u8 {
        return name ++ " IN " ++ quotedNames(&private_read.reserved_names);
    }

    pub fn retired(comptime owner: []const u8, comptime name: []const u8) []const u8 {
        return "(" ++ owner ++ "='rui' AND " ++ name ++ " IN " ++ quotedNames(&retired_names) ++ ")";
    }

    pub fn offered(comptime owner: []const u8) []const u8 {
        comptime {
            @setEvalBranchQuota(200_000);
            var owners: []const u8 = "";
            for (std.enums.values(Owner)) |value| {
                if (value.offered()) continue;
                owners = owners ++ (if (owners.len == 0) "" else ",") ++ "'" ++ @tagName(value) ++ "'";
            }
            return owner ++ " NOT IN (" ++ owners ++ ")";
        }
    }
};

pub const CoreTool = blk: {
    var names: []const []const u8 = &.{};
    for (active_rows) |row| {
        if (row.runner == .core) names = names ++ .{row.record.name};
    }
    var values: [names.len]u8 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    break :blk @Enum(u8, .exhaustive, names, &values);
};

pub fn coreTool(name: []const u8) ?CoreTool {
    return std.meta.stringToEnum(CoreTool, name);
}

pub fn record(tool: Tool) *const Record {
    for (catalog.public) |row| if (std.mem.eql(u8, row.record.name, @tagName(tool))) return row.record;
    unreachable;
}

pub const built_in_tool_set: HostToolSet = if (bundled) .{ .records = &built_in_records, .digests = &built_in_digests } else blk: {
    @setEvalBranchQuota(200_000);
    break :blk .{ .records = &.{web_search_record}, .digests = &.{recordDigest(&web_search_record)} };
};

pub fn reservedName(name: []const u8) bool {
    return builtIn(name) != null or built_in_tool_set.find(name) != null;
}

pub const built_in_records = blk: {
    var out: [catalog.public.len]Record = undefined;
    for (catalog.public, &out) |row, *each| each.* = row.record.*;
    break :blk out;
};

const built_in_digests = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [built_in_records.len][32]u8 = undefined;
    selectDigests(&built_in_records, &@import("tool_digests_generated.zig").entries, &out);
    break :blk out;
};

pub fn selectDigests(records: []const Record, snapshots: anytype, out: [][32]u8) void {
    std.debug.assert(records.len == out.len);
    for (records, out, 0..) |*each, *digest, index| {
        if (index < snapshots.len and sameRecord(each, &snapshots[index].record)) {
            digest.* = snapshots[index].digest;
        } else {
            digest.* = recordDigest(each);
        }
    }
}

fn sameRecord(a: *const Record, b: anytype) bool {
    return std.mem.eql(u8, @tagName(a.owner), @tagName(b.owner)) and a.storedRemoteName().len == 0 and
        std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.server, b.server) and
        std.mem.eql(u8, a.description, b.description) and std.mem.eql(u8, a.input_schema, b.input_schema);
}

comptime {
    @setEvalBranchQuota(20_000);
    for (catalog.public, 0..) |row, i| {
        const r = row.record;
        if (r.owner != .rui and r.owner != .provider) @compileError("invalid bundled owner");
        if (ownerRunner(r.owner)) |runner| {
            if (row.runner != runner) @compileError("bundled owner mismatch");
        } else if (row.runner == .mcp or row.runner == .app or row.runner == .imported or row.runner == .provider) @compileError("foreign runner");
        if (!r.validMetadata() or std.mem.eql(u8, r.name, clock_record.name)) @compileError("invalid bundled record");
        if (i != 0 and std.mem.order(u8, catalog.public[i - 1].record.name, r.name) != .lt) @compileError("unsorted bundled tools");
    }
}

pub const Offered = struct {
    rui: []const u8 = "",
    mcp: []const u8 = "",
    apps: []const u8 = "",
    imported: []const u8 = "",
    historical_digests: []const [32]u8 = &.{},
    withdrawn: []const bool = &.{},

    pub fn function(self: *const Offered, name: []const u8) ?Record {
        if (member(self.rui, name)) |saved| {
            const builtin = (activeRow(saved) orelse return null).record;
            if (builtin.owner == .rui) return builtin.*;
        }
        if (member(self.mcp, name)) |saved| return .{ .name = saved, .owner = .mcp };
        if (member(self.apps, name)) |saved| return .{ .name = saved, .owner = .app };
        if (member(self.imported, name)) |saved| return .{ .name = saved, .owner = .imported };
        return null;
    }

    fn member(list: []const u8, name: []const u8) ?[]const u8 {
        if (name.len == 0) return null;
        var names = std.mem.splitScalar(u8, list, ',');
        while (names.next()) |candidate| if (std.mem.eql(u8, candidate, name)) return candidate;
        return null;
    }

    pub fn wasWithdrawn(self: *const Offered, name: []const u8) bool {
        const digest = content_string.digest(name);
        for (self.historical_digests, self.withdrawn) |*candidate, withdrawn| {
            if (withdrawn and std.mem.eql(u8, candidate, &digest)) return true;
        }
        return false;
    }
};

pub const Tool = built_in_tool.BuiltInTool;
pub fn builtIn(name: []const u8) ?Tool {
    return std.meta.stringToEnum(Tool, name);
}

pub const ToolSet = built_in_tool.Selection;

pub const Description = Bounded(tool_presentation.max_description_bytes);

test "a tool set's detail groups names by owner in member order and fits its bound" {
    var bytes: [setDetailBytes(3)]u8 = undefined;
    const cases = [_]struct { members: []const DetailMember, text: []const u8 }{
        .{ .members = &.{}, .text = "{\"rui\":[],\"provider\":[],\"mcp\":[],\"app\":[],\"imported\":[]}" },
        .{
            .members = &.{ .{ .owner = .mcp, .name = "srv__b" }, .{ .owner = .rui, .name = "bash" }, .{ .owner = .mcp, .name = "srv__a" } },
            .text = "{\"rui\":[\"bash\"],\"provider\":[],\"mcp\":[\"srv__b\",\"srv__a\"],\"app\":[],\"imported\":[]}",
        },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.text, setDetail(&bytes, case.members));
    const long: [max_name_bytes]u8 = @splat('x');
    const widest: [3]DetailMember = .{ .{ .owner = .rui, .name = &long }, .{ .owner = .rui, .name = &long }, .{ .owner = .imported, .name = &long } };
    try std.testing.expect(setDetail(&bytes, &widest).len <= bytes.len);
}

test "the clock is a core Action only when present in the frozen Rui offer" {
    try std.testing.expect(built_in_tool_set.find(clock_record.name) == null);
    try std.testing.expect(builtIn(clock_record.name) == null);
    const ordinary: Offered = .{ .rui = "list_models" };
    try std.testing.expect(ordinary.function(clock_record.name) == null);
    const offered: Offered = .{ .rui = clock_record.name };
    if (!bundled) return std.testing.expect(offered.function(clock_record.name) == null);
    const selected = offered.function(clock_record.name).?;
    try std.testing.expectEqual(Runner.core, runnerOf(&selected));
    try std.testing.expect(!asksFirst(&selected));
    const external: Offered = .{ .mcp = clock_record.name };
    try std.testing.expectEqual(Runner.mcp, runnerOf(&external.function(clock_record.name).?));
}

test "stored call names keep their runner and approval display even after retirement" {
    const cases = [_]struct { name: []const u8, runner: Runner, asks: bool }{
        .{ .name = "bash", .runner = .bash, .asks = true },
        .{ .name = "shell", .runner = .bash, .asks = true },
        .{ .name = "configure_mcp_server", .runner = .core, .asks = true },
        .{ .name = "curr_time", .runner = .core, .asks = false },
        .{ .name = "read_image", .runner = .read_image, .asks = true },
        .{ .name = "skill", .runner = .core, .asks = false },
        .{ .name = "timer", .runner = .timer, .asks = true },
        .{ .name = "watch_github_pr", .runner = .github_pr_watch, .asks = true },
    };
    for (cases) |case| {
        const saved = storedBuiltIn(&content_string.digest(case.name)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(case.name, saved.name);
        try std.testing.expectEqual(Owner.rui, saved.owner);
        try std.testing.expectEqual(case.runner, storedRunner(saved.name).?);
        try std.testing.expectEqual(case.asks, storedAsksFirst(saved.name).?);
    }
    try std.testing.expect(activeRow("watch_github_pr") == null);
    try std.testing.expect(storedRunner("web_search") == .provider);
    try std.testing.expect(storedBuiltIn(&content_string.digest("web_search")) == null);
    try std.testing.expect(storedRunner("unknown") == null);
    try std.testing.expect(storedAsksFirst("unknown") == null);
    try std.testing.expect(storedBuiltIn(&content_string.digest("unknown")) == null);
}

test "a local name needs an installed executor and never falls back to a command" {
    const unrecognized: Record = .{ .name = "not_in_pack", .owner = .rui };
    try std.testing.expect(runnerOf(&unrecognized) == null);
    const forged: Record = .{ .name = web_search_record.name, .owner = .rui };
    try std.testing.expect(runnerOf(&forged) == null);
    const offered: Offered = .{ .rui = "not_in_pack,web_search" };
    try std.testing.expect(offered.function(unrecognized.name) == null);
    try std.testing.expect(offered.function(forged.name) == null);
}

test "every built-in runner matches its table row" {
    if (!bundled) return std.testing.expectEqual(0, registrations.len);
    for (std.enums.values(Tool)) |tool| {
        const row = activeRow(@tagName(tool)).?;
        try std.testing.expectEqual(row.runner, runnerOf(record(tool)));
        try std.testing.expectEqual(row.runner == .core, coreTool(row.record.name) != null);
    }
}

test "EXR-65 tool identities survive matching, stale and missing digest snapshots" {
    const Snapshot = @import("tool_digests_generated.zig").Entry;
    const base: Record = .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" };
    const expected = recordDigest(&base);
    const snapshot: Snapshot = .{ .record = .{ .name = base.name, .owner = .mcp, .server = base.server, .description = base.description, .input_schema = base.input_schema }, .digest = expected };
    const snapshots = [_]Snapshot{snapshot};
    var selected: [2][32]u8 = undefined;
    selectDigests(&.{base}, &snapshots, selected[0..1]);
    try std.testing.expectEqualSlices(u8, &recordDigest(&base), &selected[0]);

    var changes: [4]Record = .{ base, base, base, base };
    changes[0].name = "fetch_other";
    changes[1].description = "Fetch another page.";
    changes[2].input_schema = "{}";
    changes[3].server = "other";
    for (changes) |changed| {
        selectDigests(&.{changed}, &snapshots, selected[0..1]);
        try std.testing.expectEqualSlices(u8, &recordDigest(&changed), &selected[0]);
    }
    var owner_base = base;
    owner_base.owner = .rui;
    owner_base.server = "";
    var owner_snapshot = snapshot;
    owner_snapshot.record.owner = .rui;
    owner_snapshot.record.server = "";
    owner_snapshot.digest = recordDigest(&owner_base);
    var owner_changed = owner_base;
    owner_changed.owner = .provider;
    const owner_snapshots = [_]Snapshot{owner_snapshot};
    selectDigests(&.{owner_changed}, &owner_snapshots, selected[0..1]);
    try std.testing.expectEqualSlices(u8, &recordDigest(&owner_changed), &selected[0]);
    selectDigests(&.{base}, &@as([0]Snapshot, .{}), selected[0..1]);
    try std.testing.expectEqualSlices(u8, &recordDigest(&base), &selected[0]);
    selectDigests(&.{ base, changes[0] }, &snapshots, &selected);
    try std.testing.expectEqualSlices(u8, &recordDigest(&base), &selected[0]);
    try std.testing.expectEqualSlices(u8, &recordDigest(&changes[0]), &selected[1]);

    try std.testing.expect(built_in_tool_set.valid());
    for (std.enums.values(Tool), 0..) |tool, index| {
        const installed: ?usize = if (bundled) index else if (tool == .web_search) 0 else null;
        try std.testing.expectEqual(installed, built_in_tool_set.find(@tagName(tool)));
    }
    try std.testing.expectEqual(@as(?usize, null), built_in_tool_set.find("bas"));
    try std.testing.expectEqual(@as(?usize, null), built_in_tool_set.find("edit"));
    const provider = recordDigest(&web_search_record);
    try std.testing.expectEqualStrings("effe976e5ce171d6033b8cfefd755255535a6bbb32c075577842ac0358417fa0", &std.fmt.bytesToHex(provider, .lower));
    const before: Record = .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" };
    const old = recordDigest(&before);
    try std.testing.expectEqualStrings("d7da1c4de845e471addfa3cc2335b2c3204d24499001d6cdc5e7f94b6169d822", &std.fmt.bytesToHex(old, .lower));

    try expectAppPolicyDigests();
}

test "a remote name joins a digest only when it differs from the offered name" {
    const plain: Record = .{ .name = "search", .owner = .mcp, .server = "docs", .input_schema = "{}" };
    var explicit = plain;
    explicit.remote_name = "search";
    try std.testing.expectEqualSlices(u8, &recordDigest(&plain), &recordDigest(&explicit));
    try std.testing.expectEqualStrings("", plain.storedRemoteName());
    try std.testing.expectEqualStrings("", explicit.storedRemoteName());
    const prefixed: Record = .{ .name = "docs__search", .remote_name = "search", .owner = .mcp, .server = "docs", .input_schema = "{}" };
    try std.testing.expectEqualStrings("search", prefixed.remoteName());
    try std.testing.expectEqualStrings("search", prefixed.storedRemoteName());
    try std.testing.expect(!std.mem.eql(u8, &recordDigest(&plain), &recordDigest(&prefixed)));
    try std.testing.expect(validRemoteName(&prefixed));
    try std.testing.expect(!validRemoteName(&.{ .name = "docs__search", .remote_name = "search", .owner = .rui, .input_schema = "{}" }));
}

fn expectAppPolicyDigests() !void {
    const base: Record = .{ .name = "ask", .owner = .app, .input_schema = "{}", .app = .{} };
    const base_digest = recordDigest(&base);
    const default_app_pinned = [32]u8{
        0x2B, 0xA9, 0x41, 0xA8, 0x68, 0x77, 0x99, 0xED, 0x64, 0xC2, 0xA8, 0x0B, 0xD4, 0x9D, 0x0E, 0x0A,
        0x2F, 0xAD, 0x46, 0xC1, 0xAC, 0xAE, 0xED, 0x39, 0x3E, 0x09, 0x13, 0x6D, 0x3F, 0xAE, 0x2C, 0xCD,
    };
    try std.testing.expectEqualSlices(u8, &default_app_pinned, &base_digest);
    const variants = [_]AppPolicy{
        .{ .replay = .safe, .restart_limit = 3, .wait_ms = default_app_wait_ms },
        .{ .replay = .safe, .restart_limit = 4, .wait_ms = default_app_wait_ms },
        .{ .replay = .unsafe, .restart_limit = 3, .wait_ms = default_app_wait_ms + 1 },
    };
    var digests: [variants.len][32]u8 = undefined;
    for (variants, &digests) |policy, *digest| {
        var changed = base;
        changed.app = policy;
        digest.* = recordDigest(&changed);
        try std.testing.expect(!std.mem.eql(u8, &base_digest, digest));
    }
    for (digests, 0..) |first, index| for (digests[index + 1 ..]) |second| try std.testing.expect(!std.mem.eql(u8, &first, &second));

    var built_in: Record = .{ .name = "bash", .owner = .rui, .input_schema = "{}" };
    const plain = recordDigest(&built_in);
    built_in.app = .{ .replay = .safe, .restart_limit = 9, .wait_ms = 5_000 };
    try std.testing.expectEqualSlices(u8, &plain, &recordDigest(&built_in));
    const pinned = [32]u8{
        0x84, 0x3F, 0x40, 0x9E, 0x5E, 0x79, 0x2F, 0x28, 0xE0, 0x19, 0x6D, 0x4D, 0x23, 0x2B, 0xDD, 0x9D,
        0xAC, 0x49, 0x33, 0x29, 0x30, 0x81, 0xCA, 0x0A, 0x97, 0x18, 0x68, 0x4C, 0xE9, 0xC3, 0x31, 0xFC,
    };
    try std.testing.expectEqualSlices(u8, &pinned, &plain);

    const unsafe: Record = .{ .name = "ask", .owner = .app, .input_schema = "{}", .app = .{ .replay = .unsafe, .restart_limit = 0, .wait_ms = default_app_wait_ms } };
    const unsafe_digest = recordDigest(&unsafe);
    for ([_]u8{ 1, default_app_restart_limit, max_app_restart_limit }) |limit| {
        var declared = unsafe;
        declared.app.restart_limit = limit;
        try std.testing.expectEqualSlices(u8, &unsafe_digest, &recordDigest(&declared));
    }
    try std.testing.expect(!(AppPolicy{ .restart_limit = max_app_restart_limit + 1 }).valid());
    try std.testing.expect((AppPolicy{ .restart_limit = max_app_restart_limit, .wait_ms = max_app_wait_ms }).valid());
    try std.testing.expect(!(AppPolicy{ .wait_ms = min_app_wait_ms - 1 }).valid());
}

test "SH-160 an app record resolves after the Host set, and a Host record of the same name wins" {
    const policy: AppPolicy = .{ .replay = .unsafe, .restart_limit = 0, .wait_ms = default_app_wait_ms };
    const host_records = [_]Record{.{ .name = "bash", .owner = .rui, .input_schema = "{}" }};
    const app_records = [_]Record{
        .{ .name = "ask", .owner = .app, .input_schema = "{}", .app = policy },
        .{ .name = "bash", .owner = .app, .input_schema = "{}", .app = policy },
    };
    const host_digests = [_][32]u8{recordDigest(&host_records[0])};
    const app_digests = [_][32]u8{ recordDigest(&app_records[0]), recordDigest(&app_records[1]) };
    const host_tool_set: HostToolSet = .{ .records = &host_records, .digests = &host_digests, .apps = &app_records, .app_digests = &app_digests };
    try std.testing.expectEqual(@as(usize, 0), host_tool_set.resolve("bash").found);
    try std.testing.expectEqual(@as(usize, 0), host_tool_set.resolve("ask").app);
    try std.testing.expectEqualStrings("unknown_tool", @tagName(host_tool_set.resolve("lookup")));
}

test "MCP missing tools reports late servers and keeps long refusals within the start_agent buffer" {
    var names: [20][max_server_bytes]u8 = undefined;
    var servers: [names.len][]const u8 = undefined;
    for (&names, &servers, 0..) |*name, *server, index| {
        @memset(name, 'a' + @as(u8, @intCast(index)));
        server.* = name[0..1];
    }
    const set: HostToolSet = .{ .records = &.{}, .digests = &.{}, .configured_servers = &servers };
    var buffer: [HostToolSet.max_refusal_message_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try set.missingTool("lookup").write(&writer);
    try std.testing.expectEqualStrings("spec.tools: lookup is not a known tool; MCP servers a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t are unavailable and may provide it", writer.buffered());

    for (&names, &servers) |*name, *server| server.* = name;
    const tool: [tool_name.max_bytes]u8 = @splat('z');
    const detail = set.missingTool(&tool);
    @memset(&names[0], 'x');
    writer = .fixed(&buffer);
    try detail.write(&writer);
    try writer.writeAll(" (mcp_server_unavailable). Nothing was started.");
    try std.testing.expectEqualStrings("spec.tools: " ++ tool ++ " is not a known tool; MCP servers " ++ @as([max_server_bytes]u8, @splat('a')) ++ " and 19 others are unavailable and may provide it (mcp_server_unavailable). Nothing was started.", writer.buffered());
}

test "MCP missing tools retain ordered empty labels only while they fit the requested name" {
    const long = &@as([max_name_bytes]u8, @splat('z'));
    var summary: UnavailableServers = .{};
    summary.add("first");
    summary.add("second");
    const set: HostToolSet = .{ .records = &.{}, .digests = &.{}, .unavailable = &summary };
    const short = set.missingTool(long);
    try std.testing.expectEqualStrings("spec.tools: " ++ long ++ " is not a known tool; MCP servers first, second are unavailable and may provide it", short.text.slice());
    for (0..1000) |_| summary.add(long);
    const many = set.missingTool(long);
    try std.testing.expectEqualStrings("spec.tools: " ++ long ++ " is not a known tool; MCP servers first and 1001 others are unavailable and may provide it", many.text.slice());
}

test "MCP missing tools tool set resolution covers every empty-server combination" {
    const servers = [_][]const u8{ "notes", "other" };
    for (0..4) |mask| {
        var entries: [2]Record = undefined;
        var hashes: [2][32]u8 = undefined;
        var count: usize = 0;
        for (servers, 0..) |server, index| {
            if (mask & (@as(usize, 1) << @intCast(index)) == 0) continue;
            entries[count] = .{ .name = server, .owner = .mcp, .server = server, .input_schema = "{}" };
            hashes[count] = recordDigest(&entries[count]);
            count += 1;
        }
        const host_tool_set: HostToolSet = .{ .records = entries[0..count], .digests = hashes[0..count], .configured_servers = &servers };
        try std.testing.expect(host_tool_set.valid());
        try std.testing.expectEqualStrings(if (mask == 3) "unknown_tool" else "mcp_server_unavailable", @tagName(host_tool_set.resolve("lookup")));
        for (entries[0..count], 0..) |entry, index| try std.testing.expectEqual(index, host_tool_set.resolve(entry.name).found);
        var empty = host_tool_set.emptyServers();
        for (servers, 0..) |server, index| {
            if (mask & (@as(usize, 1) << @intCast(index)) == 0) try std.testing.expectEqualStrings(server, empty.next().?);
        }
        try std.testing.expectEqual(@as(?[]const u8, null), empty.next());
    }
}

test "built-in function schemas avoid top-level combinators rejected by Messages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (built_in_tool_set.records) |tool| {
        if (tool.owner != .rui) continue;
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), tool.input_schema, .{});
        for ([_][]const u8{ "oneOf", "anyOf", "allOf" }) |keyword| {
            errdefer std.debug.print("{s} has top-level {s}\n", .{ tool.name, keyword });
            try std.testing.expect(!schema.object.contains(keyword));
        }
    }
}

test "start_agent schema allows ordinary delegation without a spec" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), catalog.start_agent_schema, .{});
    const required = schema.object.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), required.len);
    try std.testing.expectEqualStrings("task", required[0].string);
    try std.testing.expectEqualStrings("attached", required[1].string);
    try std.testing.expect(!schema.object.contains("anyOf"));
}

test "result profiles follow runner and frozen Bash offer" {
    for ([_]bool{ false, true }) |offer| {
        try std.testing.expectEqualDeep(Profile{ .excerpt_bytes = 20_000, .retain = true }, Runner.bash.resultProfile(offer));
        try std.testing.expectEqualDeep(Profile{ .excerpt_bytes = 10_000, .retain = offer }, Runner.mcp.resultProfile(offer));
        try std.testing.expectEqualDeep(Profile{ .excerpt_bytes = 0, .retain = false }, Runner.read_image.resultProfile(offer));
        try std.testing.expectEqualDeep(Profile{ .excerpt_bytes = 0, .retain = false }, Runner.core.resultProfile(offer));
    }
}

test "approval follows the offered record including MCP server changes" {
    for (built_in_tool_set.records) |item| {
        const asks = switch (builtIn(item.name).?) {
            .shell, .configure_mcp_server, .read_image, .timer, .watch_github, .web_search => true,
            .find_tools, .list_mcp_servers, .list_models, .message_agent, .read_transcript, .search_sessions, .start_agent, .stop_action => false,
        };
        try std.testing.expectEqual(asks, asksFirst(&item));
    }
    for ([_]Owner{ .app, .mcp, .imported }) |owner| {
        const item: Record = .{ .name = "list_mcp_servers", .owner = owner };
        try std.testing.expectEqual(owner != .imported, asksFirst(&item));
    }
}

test "all result profiles fit the shared excerpt maximum" {
    inline for (std.meta.tags(Runner)) |runner| {
        switch (runner) {
            .provider => {},
            .bash, .mcp, .app, .imported, .read_image, .github_pr_watch, .timer, .core => {
                for ([_]bool{ false, true }) |offer| {
                    try std.testing.expect(runner.resultProfile(offer).excerpt_bytes <= max_result_excerpt_bytes);
                }
            },
        }
    }
}

pub const app_tools = struct {
    const shape = @import("tool_schema.zig");

    pub const max_records = tool_name.max_app_records;
    pub const max_document_bytes = 64 * 1024;
    pub const arena_bytes = 512 * 1024;
    pub const max_names_bytes = max_records * tool_name.max_bytes + max_records - 1;

    pub const Refusal = enum {
        invalid_app_tools,
        app_tools_too_large,
        invalid_app_tool_name,
        duplicate_app_tool_name,
        app_tool_built_in_clash,
        invalid_app_tool_policy,
    };

    pub const Served = struct {
        name: Bounded(max_name_bytes),
        digest: [32]u8,

        pub const max_count = 64;

        pub fn of(member: *const Record) Served {
            return .{ .name = Bounded(max_name_bytes).from(member.name) catch unreachable, .digest = recordDigest(member) };
        }
    };

    pub const Declaration = struct {
        records: []Record,
        digests: [][32]u8,

        pub fn toolSet(declaration: *const Declaration) HostToolSet {
            return .{ .records = declaration.records, .digests = declaration.digests };
        }
    };

    pub const Parsed = union(enum) { declared: Declaration, refused: Refusal };

    const member_names = [_][]const u8{ "name", "description", "input_schema", "replay", "restart_limit", "wait_ms" };

    pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Parsed {
        if (bytes.len > max_document_bytes) return .{ .refused = .app_tools_too_large };
        return parseInArena(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory => .{ .refused = .app_tools_too_large },
            error.InvalidAppTools => .{ .refused = .invalid_app_tools },
            error.InvalidAppToolName => .{ .refused = .invalid_app_tool_name },
            error.DuplicateAppToolName => .{ .refused = .duplicate_app_tool_name },
            error.AppToolBuiltInClash => .{ .refused = .app_tool_built_in_clash },
            error.InvalidAppToolPolicy => .{ .refused = .invalid_app_tool_policy },
        };
    }

    const ParseError = error{ OutOfMemory, InvalidAppTools, InvalidAppToolName, DuplicateAppToolName, AppToolBuiltInClash, InvalidAppToolPolicy };

    fn parseInArena(arena: std.mem.Allocator, bytes: []const u8) ParseError!Parsed {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_if_needed, .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidAppTools,
        };
        if (value != .array or value.array.items.len > max_records) return error.InvalidAppTools;
        const records = try arena.alloc(Record, value.array.items.len);
        for (value.array.items, records) |item, *entry| entry.* = try recordOf(arena, item);
        std.mem.sort(Record, records, {}, byName);
        for (records, 0..) |entry, index| {
            if (index != 0 and std.mem.eql(u8, records[index - 1].name, entry.name)) return error.DuplicateAppToolName;
        }
        const digests = try arena.alloc([32]u8, records.len);
        for (records, digests) |*entry, *digest| digest.* = recordDigest(entry);
        const declaration: Declaration = .{ .records = records, .digests = digests };
        std.debug.assert(declaration.toolSet().valid());
        return .{ .declared = declaration };
    }

    fn byName(_: void, a: Record, b: Record) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }

    const SchemaKeys = struct {
        keys: []const []const u8,

        pub fn lessThan(self: SchemaKeys, a: usize, b: usize) bool {
            return std.mem.order(u8, self.keys[a], self.keys[b]) == .lt;
        }
    };

    fn sortSchemaKeys(value: *std.json.Value) void {
        switch (value.*) {
            .object => |*object| {
                object.sortUnstable(SchemaKeys{ .keys = object.keys() });
                for (object.values()) |*child| sortSchemaKeys(child);
            },
            .array => |array| for (array.items) |*child| sortSchemaKeys(child),
            else => {},
        }
    }

    fn recordOf(arena: std.mem.Allocator, item: std.json.Value) ParseError!Record {
        if (item != .object) return error.InvalidAppTools;
        var members = item.object.iterator();
        while (members.next()) |member| {
            var known = false;
            for (member_names) |name| known = known or std.mem.eql(u8, member.key_ptr.*, name);
            if (!known) return error.InvalidAppTools;
        }
        const name = item.object.get("name") orelse return error.InvalidAppTools;
        if (name != .string) return error.InvalidAppTools;
        if (!tool_name.valid(name.string)) return error.InvalidAppToolName;
        if (reservedName(name.string)) return error.AppToolBuiltInClash;
        const description = item.object.get("description") orelse return error.InvalidAppTools;
        if (description != .string or !tool_presentation.ToolPresentation.validDescription(description.string)) return error.InvalidAppTools;
        var schema = item.object.get("input_schema") orelse return error.InvalidAppTools;
        if (schema != .object) return error.InvalidAppTools;
        sortSchemaKeys(&schema);
        const schema_text = try std.json.Stringify.valueAlloc(arena, schema, .{});
        shape.check(schema_text) catch return error.InvalidAppTools;
        const policy: AppPolicy = .{
            .replay = try replayOf(item.object.get("replay")),
            .restart_limit = try integerOf(u8, item.object.get("restart_limit"), default_app_restart_limit),
            .wait_ms = try integerOf(u32, item.object.get("wait_ms"), default_app_wait_ms),
        };
        if (!policy.valid()) return error.InvalidAppToolPolicy;
        return .{
            .name = name.string,
            .description = description.string,
            .input_schema = schema_text,
            .owner = .app,
            .app = policy,
        };
    }

    fn replayOf(value: ?std.json.Value) ParseError!Replay {
        const found = value orelse return .unsafe;
        if (found != .string) return error.InvalidAppToolPolicy;
        return std.meta.stringToEnum(Replay, found.string) orelse error.InvalidAppToolPolicy;
    }

    fn integerOf(comptime Int: type, value: ?std.json.Value, default: Int) ParseError!Int {
        const found = value orelse return default;
        if (found != .number_string) return error.InvalidAppToolPolicy;
        return std.fmt.parseInt(Int, found.number_string, 10) catch error.InvalidAppToolPolicy;
    }

    test "SH-143 app tools keep schema numbers exactly as written" {
        const arena_memory = try std.testing.allocator.alloc(u8, arena_bytes);
        defer std.testing.allocator.free(arena_memory);
        const schemas = [_][]const u8{
            "{\"maximum\":9007199254740993}",
            "{\"maximum\":9007199254740993e0}",
            "{\"multipleOf\":0.1000000000000000055511151231257827}",
            "{\"minimum\":-1.5E+3}",
        };
        var digests: [schemas.len][32]u8 = undefined;
        for (schemas, &digests) |schema, *digest| {
            var fixed: std.heap.FixedBufferAllocator = .init(arena_memory);
            var document: [256]u8 = undefined;
            const text = try std.fmt.bufPrint(&document, "[{{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{s}}}]", .{schema});
            const parsed = parse(fixed.allocator(), text);
            try std.testing.expect(parsed == .declared);
            try std.testing.expectEqualStrings(schema, parsed.declared.records[0].input_schema);
            digest.* = parsed.declared.digests[0];
            var again: std.heap.FixedBufferAllocator = .init(arena_memory[arena_bytes / 2 ..]);
            const reparsed = parse(again.allocator(), text);
            try std.testing.expectEqualSlices(u8, digest, &reparsed.declared.digests[0]);
        }
        try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[1]));
        var fixed: std.heap.FixedBufferAllocator = .init(arena_memory);
        for ([_][]const u8{ "5.0", "5e0", "-1", "\"5\"" }) |limit| {
            fixed.reset();
            var document: [256]u8 = undefined;
            const text = try std.fmt.bufPrint(&document, "[{{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{{}},\"replay\":\"safe\",\"restart_limit\":{s}}}]", .{limit});
            try std.testing.expectEqual(Parsed{ .refused = .invalid_app_tool_policy }, parse(fixed.allocator(), text));
        }
    }

    test "SH-143 app tools validate one declaration with named refusals over its domain" {
        const arena_memory = try std.testing.allocator.alloc(u8, arena_bytes);
        defer std.testing.allocator.free(arena_memory);
        const ok = "{\"name\":\"lookup\",\"description\":\"Look up a thing\",\"input_schema\":{\"type\":\"object\"}}";
        const cases = [_]struct { document: []const u8, want: ?Refusal }{
            .{ .document = "[]", .want = null },
            .{ .document = "[" ++ ok ++ "]", .want = null },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":5,\"wait_ms\":2000}]", .want = null },
            .{ .document = "[{\"name\":\"has.dot\",\"description\":\"d\",\"input_schema\":{}}]", .want = .invalid_app_tool_name },
            .{ .document = "[" ++ ok ++ "," ++ ok ++ "]", .want = .duplicate_app_tool_name },
            .{ .document = "[{\"name\":\"shell\",\"description\":\"d\",\"input_schema\":{}}]", .want = .app_tool_built_in_clash },
            .{ .document = "[{\"name\":\"list_models\",\"description\":\"d\",\"input_schema\":{}}]", .want = .app_tool_built_in_clash },
            .{ .document = "[{\"name\":\"web_search\",\"description\":\"d\",\"input_schema\":{}}]", .want = .app_tool_built_in_clash },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{},\"wait_ms\":0}]", .want = .invalid_app_tool_policy },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{},\"restart_limit\":17}]", .want = .invalid_app_tool_policy },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{},\"replay\":\"maybe\"}]", .want = .invalid_app_tool_policy },
            .{ .document = "[{\"name\":\"a\",\"description\":\"\",\"input_schema\":{}}]", .want = .invalid_app_tools },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":[]}]", .want = .invalid_app_tools },
            .{ .document = "[{\"name\":\"a\",\"description\":\"d\",\"input_schema\":{},\"extra\":1}]", .want = .invalid_app_tools },
            .{ .document = "[{\"description\":\"d\",\"input_schema\":{}}]", .want = .invalid_app_tools },
            .{ .document = "{}", .want = .invalid_app_tools },
            .{ .document = "[", .want = .invalid_app_tools },
        };
        for (cases) |case| {
            var fixed: std.heap.FixedBufferAllocator = .init(arena_memory);
            const parsed = parse(fixed.allocator(), case.document);
            switch (parsed) {
                .declared => |declaration| {
                    try std.testing.expect(case.want == null);
                    try std.testing.expect(declaration.toolSet().valid());
                },
                .refused => |refusal| try std.testing.expectEqual(case.want.?, refusal),
            }
        }
        var fixed: std.heap.FixedBufferAllocator = .init(arena_memory);
        const safe = parse(fixed.allocator(), cases[2].document).declared;
        try std.testing.expectEqual(Replay.safe, safe.records[0].app.replay);
        try std.testing.expectEqual(@as(u8, 5), safe.records[0].app.restart_limit);
        try std.testing.expectEqual(@as(u32, 2000), safe.records[0].app.wait_ms);
        var defaults: std.heap.FixedBufferAllocator = .init(arena_memory);
        const unsafe = parse(defaults.allocator(), "[" ++ ok ++ "]").declared;
        try std.testing.expectEqual(Replay.unsafe, unsafe.records[0].app.replay);
        try std.testing.expectEqual(@as(u8, 0), unsafe.records[0].app.canonical().restart_limit);
        const too_long = try std.testing.allocator.alloc(u8, max_document_bytes + 1);
        defer std.testing.allocator.free(too_long);
        @memset(too_long, ' ');
        var small_memory: [64]u8 = undefined;
        var small: std.heap.FixedBufferAllocator = .init(&small_memory);
        try std.testing.expectEqual(Refusal.app_tools_too_large, parse(fixed.allocator(), too_long).refused);
        try std.testing.expectEqual(Refusal.app_tools_too_large, parse(small.allocator(), "[" ++ ok ++ "]").refused);
    }

    test "an app tool declaration's record digests are the ones an app computes" {
        var fixture_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer fixture_arena.deinit();
        const fixture = try std.json.parseFromSliceLeaky(std.json.Value, fixture_arena.allocator(), @embedFile("testing/fixtures/app-tool-record-digests.json"), .{});
        const document = try std.json.Stringify.valueAlloc(fixture_arena.allocator(), fixture.object.get("declaration").?, .{});
        const expected = fixture.object.get("digests").?.object;
        const arena_memory = try std.testing.allocator.alloc(u8, arena_bytes);
        defer std.testing.allocator.free(arena_memory);
        var fixed: std.heap.FixedBufferAllocator = .init(arena_memory);
        const declared = parse(fixed.allocator(), document).declared;
        try std.testing.expectEqual(expected.count(), declared.records.len);
        for (declared.records, declared.digests) |declared_record, digest| {
            try std.testing.expectEqualStrings(expected.get(declared_record.name).?.string, &std.fmt.bytesToHex(digest, .lower));
        }
    }
};

test {
    _ = app_tools;
}

test "PRW-40 watcher catalog registers a Host Action with a bounded schema and indeterminate texts" {
    const watcher = record(.watch_github);
    try std.testing.expectEqual(Owner.rui, watcher.owner);
    try std.testing.expectEqualStrings("watch_github", watcher.name);
    try std.testing.expectEqual(if (bundled) Runner.github_pr_watch else null, runnerOf(watcher));
    try std.testing.expectEqualDeep(Profile{ .excerpt_bytes = 10_000, .retain = true }, Runner.github_pr_watch.resultProfile(false));
    try std.testing.expectEqualStrings("Stopped before this GitHub watch completed.", Runner.github_pr_watch.stoppedText(""));
    try std.testing.expectEqualStrings("The Host stopped during this GitHub watch. The watch was not automatically repeated.", Runner.github_pr_watch.indeterminateText());
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), watcher.input_schema, .{});
    try std.testing.expectEqual(false, schema.object.get("additionalProperties").?.bool);
    const properties = schema.object.get("properties").?.object;
    for ([_][]const u8{ "url", "account", "describe", "only", "include", "exclude", "until", "timeout_ms" }) |key| try std.testing.expect(properties.contains(key));
    const saved: Offered = .{ .rui = "watch_github_pr" };
    try std.testing.expect(saved.function("watch_github_pr") == null);
    try std.testing.expect(saved.function("watch_github") == null);
}
