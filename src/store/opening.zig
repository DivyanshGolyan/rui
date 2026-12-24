const std = @import("std");
const store_core = @import("Store.zig");
const tool_record = @import("../tool_record.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const transition = @import("transition.zig");
const change_ring = @import("../change_ring.zig");
const rsql = @import("rsql.zig");
const action = @import("domain/action.zig");
const head_derivation = @import("domain/head_derivation.zig");

const Store = store_core.Store;
const Target = store_core.Target;
const OpenOptions = store_core.OpenOptions;

pub fn open(self: *Store, io: std.Io, database_path: []const u8, selector: []const u8) !void {
    return openTarget(self, io, .{ .sqlite = database_path }, selector, .{});
}

pub fn openTarget(self: *Store, io: std.Io, target: Target, selector: []const u8, options: OpenOptions) !void {
    try self.openEngine(io, target, selector, options, @import("mail_pump.zig").driver);
    errdefer self.close() catch {};
    self.queue().opened();
    try deriveHeads(self);
    if (options.host_tool_set) |offered| try saveHostToolSet(self, offered) else {
        self.adoptHostTools(.{ .set_id = 0, .verified_builtins = true });
    }
    for ([_]bool{ false, true }) |authorized| {
        var after: u64 = 0;
        while (try retireOne(self, .{ .after = after, .authorized = authorized })) |id| after = id;
    }
    for (self.lanes()) |*lane| try self.queue().run(store_core.Lane.releaseOpeningMemory, lane, .{});
}

pub fn retireOne(self: *Store, input: action.RetireOne.Input) !?u64 {
    return self.routeScan(retireOneHeld, .{input});
}

fn retireOneHeld(lane: *store_core.Lane, input: action.RetireOne.Input) !transition.Routed(?u64) {
    return transition.apply(lane, action.RetireOne, input, .{});
}

pub fn deriveHeads(self: *Store) !void {
    if (self.lanes().len > 1) return deriveHeadsByHome(self);
    var derived: head_derivation.CheckHeads.Scratch = undefined;
    var after: change_ring.Id = undefined;
    var checked: []const u8 = "";
    while (try self.queue().write(deriveHeadsHeld, self.bind(), .{ checked, &derived })) |last| {
        after = last;
        checked = &after;
    }
}

fn deriveHeadsByHome(self: *Store) !void {
    const lanes = self.lanes();
    var derived: head_derivation.CheckHeads.Scratch = undefined;
    var page: head_derivation.Page = .{};
    var selected: [head_derivation.Page.capacity]rsql.SessionHead = undefined;
    var after: change_ring.Id = undefined;
    var checked: []const u8 = "";
    while (true) {
        try readPage(self, checked, &page);
        if (page.count == 0) return;
        for (lanes) |*lane| {
            const heads = page.selectHome(lane.index, @intCast(lanes.len), &selected);
            if (heads.len == 0) continue;
            try deriveSelected(self, lane, heads, &derived);
        }
        after = page.after() orelse return;
        checked = &after;
    }
}

pub fn readPage(self: *Store, after: []const u8, page: *head_derivation.Page) !void {
    return self.queue().write(readPageHeld, self.bind(), .{ after, page });
}

pub fn deriveSelected(self: *Store, lane: *store_core.Lane, selected: []const rsql.SessionHead, derived: *head_derivation.CheckHeads.Scratch) !void {
    return self.queue().write(deriveSelectedHeld, lane, .{ selected, derived });
}

fn readPageHeld(lane: *store_core.Lane, after: []const u8, page: *head_derivation.Page) !void {
    const entry = try store_core.enter(lane, .none);
    defer entry.release();
    var read: head_derivation.ReadPage = .{ .input = .{ .after = after, .page = page } };
    return entry.finish(store_core.Ordinary.none, transition.run(&entry, head_derivation.ReadPage, &read, .{}));
}

fn deriveSelectedHeld(lane: *store_core.Lane, selected: []const rsql.SessionHead, derived: *head_derivation.CheckHeads.Scratch) !void {
    for (selected) |*head| if (!lane.homes(&head.ref)) return error.SessionOutsideLane;
    return transition.apply(lane, head_derivation.RepairPage, .{ .selected = selected, .derived = derived }, .{});
}

fn deriveHeadsHeld(lane: *store_core.Lane, after: []const u8, derived: *head_derivation.CheckHeads.Scratch) !?change_ring.Id {
    return transition.apply(lane, head_derivation.CheckHeads, .{ .after = after, .derived = derived }, .{});
}

pub fn saveHostToolSet(self: *Store, offered: *const tool_record.HostToolSet) !void {
    var host = try hostSummary(offered);
    _ = try saveToolSet(self, offered, saveHostToolSetHeld, &host);
}

pub fn hostSummary(offered: *const tool_record.HostToolSet) !store_core.HostTools {
    if (!offered.valid()) return error.InvalidHostToolSet;
    for (offered.records) |*record| if (record.owner == .imported) return error.InvalidHostToolSet;
    const built_ins = tool_record.built_in_tool_set;
    for (built_ins.records, built_ins.digests) |record, *digest| {
        const index = offered.find(record.name) orelse return error.InvalidHostToolSet;
        if (!std.mem.eql(u8, &offered.digests[index], digest)) return error.InvalidHostToolSet;
    }
    return .{ .set_id = 0, .verified_builtins = true, .member_count = offered.records.len, .unavailable = offered.unavailableServers() };
}

pub fn saveImportedToolSet(self: *Store, offered: *const tool_record.HostToolSet) !u64 {
    try validateImportedToolSet(offered);
    return saveToolSet(self, offered, saveImportedToolSetHeld, {});
}

pub fn validateImportedToolSet(offered: *const tool_record.HostToolSet) !void {
    if (!offered.valid()) return error.InvalidHostToolSet;
    for (offered.records) |*record| if (record.owner != .imported) return error.InvalidHostToolSet;
}

fn saveImportedToolSetHeld(lane: *store_core.Lane, _: void, offered: *const tool_record.HostToolSet, digest: *const [32]u8, start: ?usize) !?u64 {
    return transition.apply(lane, tool_set_domain.SaveHostToolSet, .{ .offered = offered, .digest = digest, .start = start, .point = false }, .{});
}

fn saveToolSet(self: *Store, offered: *const tool_record.HostToolSet, comptime held: anytype, summary: anytype) !u64 {
    const digest = tool_set_domain.toolSetDigest(offered);
    if (try self.queue().write(held, self.bind(), .{ summary, offered, &digest, @as(?usize, null) })) |set_id| return set_id;
    var start: usize = 0;
    while (start < offered.records.len) : (start += tool_set_domain.records_per_transaction)
        _ = try self.queue().write(held, self.bind(), .{ summary, offered, &digest, start });
    return (try self.queue().write(held, self.bind(), .{ summary, offered, &digest, offered.records.len })) orelse error.CorruptStore;
}

fn saveHostToolSetHeld(lane: *store_core.Lane, host: *store_core.HostTools, offered: *const tool_record.HostToolSet, digest: *const [32]u8, start: ?usize) !?u64 {
    const self = lane.host;
    const set_id = (try transition.apply(lane, tool_set_domain.SaveHostToolSet, .{ .offered = offered, .digest = digest, .start = start }, .{})) orelse return null;
    host.set_id = set_id;
    self.adoptHostTools(host.*);
    return set_id;
}

test "the Action runner follows the frozen offer across a built-in catalog addition" {
    const testing = @import("testing.zig");
    const fixtures = @import("tests.zig");
    const protocol = @import("../protocol.zig");
    const Cases = struct {
        fn run(builtin: tool_record.Tool, engine: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const external: tool_record.Record = .{ .name = @tagName(builtin), .owner = .mcp, .server = "notes", .description = "Read a note.", .input_schema = "{\"type\":\"object\"}" };
            const historical: tool_record.HostToolSet = .{ .records = &.{external}, .digests = &.{tool_record.recordDigest(&external)} };
            var old_host: store_core.HostTools = .{ .set_id = 0, .member_count = historical.records.len, .verified_builtins = false };
            _ = try saveToolSet(&storage, &historical, saveHostToolSetHeld, &old_host);

            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try testing.completeConfiguration("external-session", "", try testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            create.configuration.tools = try .of(&.{external.name});
            try create.configuration.permission_mode.value.set("ask");
            const first = (try storage.configure(&create, .{})).accepted.session;
            try testing.submitTestMessage(&storage, &tmp, "old-input", "old-input", first.slice(), "Read a note");
            const old = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try saveHostToolSet(&storage, &tool_record.built_in_tool_set);
            var call: fixtures.TestingCall = .{
                .item_id = "item-1",
                .name = external.name,
                .encoded_call_id = "call-1",
                .decoded_call_id = "call-1",
                .encoded_arguments = "{\\\"rui_call_description\\\":\\\"Investigate ticket\\\"}",
                .decoded_arguments = "{\"rui_call_description\":\"Investigate ticket\"}",
            };
            try fixtures.settleCallsForTesting(&storage, &tmp, old, "old-call", &.{call});
            if (builtin == .search_sessions) try expectLine(&storage, first, "Investigate ticket");
            const action_id = try testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1 AND approval_position IS NOT NULL AND authorized=0", .{old.operation_id});
            if (builtin == .watch_github) {
                try expectExternalReport(&storage, &tmp, first.slice(), external, false);
                var promote: @import("../command_input.zig").ActionBackgroundCommand = .{ .session = first, .action_id = action_id };
                try promote.key.set("old-background");
                try std.testing.expect(storage.backgroundAction(.{ .command = &promote }, .{}) == .accepted);
                try expectExternalReport(&storage, &tmp, first.slice(), external, true);
                return;
            }
            var allow: protocol.PermissionDecisionCommand = .{ .session = first, .action_id = action_id, .decision = .allow_once };
            try allow.key.set("old-allow");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })) == null);
            const selected = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
            try std.testing.expectEqual(action_id, selected.action_id);
            try std.testing.expectEqualStrings(external.server, selected.server.slice());

            try create.key.set("builtin-session");
            const second = (try storage.configure(&create, .{})).accepted.session;
            try testing.submitTestMessage(&storage, &tmp, "new-input", "new-input", second.slice(), "Read the public transcript");
            const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            call.encoded_arguments = if (builtin == .search_sessions) "{\\\"query\\\":\\\"parser\\\"}" else "{}";
            call.decoded_arguments = if (builtin == .search_sessions) "{\"query\":\"parser\"}" else "{}";
            try fixtures.settleCallsForTesting(&storage, &tmp, current, "new-call", &.{call});
            if (builtin == .search_sessions) try expectLine(&storage, second, "Search sessions");
            const local = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })).?.action;
            try std.testing.expectEqualStrings(@tagName(builtin), @tagName(local.tool));
            try std.testing.expectEqual(current.operation_id, local.binding.parent_operation_id);
            try std.testing.expect(try storage.succeedCoreCall(local.binding, "public transcript", .{}));
        }

        fn expectExternalReport(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, external: tool_record.Record, background: bool) !void {
            const bytes = try fixtures.testingSessionReport(storage, tmp, session, 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const root = report.value.object;
            const rows = if (background) root.get("background_actions").?.array.items else root.get("actions").?.object.get("unresolved").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), rows.len);
            const row = rows[0].object;
            try std.testing.expectEqualStrings(external.name, row.get("tool").?.string);
            try std.testing.expectEqualStrings(external.server, row.get("server").?.string);
            if (!background) try std.testing.expectEqualStrings("pending", row.get("authorization").?.string);
        }

        fn expectLine(storage: *Store, session: anytype, expected: []const u8) !void {
            const page = try store_core.activityPageForTesting(storage, .{ .session = session });
            const calls = page.aggregates.?.call_activity;
            try std.testing.expectEqual(@as(usize, 1), calls.count);
            try std.testing.expectEqualStrings(expected, calls.entries[0].presentation.line.?.words.slice());
        }
    };
    for ([_]tool_record.Tool{ .read_transcript, .search_sessions, .watch_github }) |tool| try testing.forEachEngineWith(.{tool}, Cases.run);
}
