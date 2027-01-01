const std = @import("std");
const store_core = @import("Store.zig");
const tool_record = @import("../tool_record.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const SaveHostToolSet = tool_set_domain.SaveHostToolSet;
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
    try deriveHeads(self);
    if (options.host_tool_set) |offered| try saveHostToolSet(self, offered) else {
        self.adoptHostTools(.{ .set_id = 0, .member_count = 0 });
    }
    for (self.lanes()) |*lane| try self.queue().run(store_core.Lane.releaseOpeningMemory, lane, .{});
}

pub fn retireUnavailable(self: *Store) !void {
    for ([_]bool{ false, true }) |authorized| {
        var after: u64 = 0;
        var seen: u64 = 0;
        while (retireOne(self, .{ .after = after, .authorized = authorized, .seen = &seen }) catch |err| if (seen != after and err == error.SessionDamaged) true else return err) after = seen;
    }
}

pub fn retireOne(self: *Store, input: action.RetireOne.Input) !bool {
    return self.routeScan(retireOneHeld, .{input});
}

fn retireOneHeld(lane: *store_core.Lane, input: action.RetireOne.Input) !transition.Routed(bool) {
    return transition.apply(lane, action.RetireOne, input, .{});
}

pub fn deriveHeads(self: *Store) !void {
    const lanes = self.lanes();
    var derived: head_derivation.Scratch = undefined;
    var page: head_derivation.Page = .{};
    var selected: [head_derivation.Page.capacity]rsql.SessionHead = undefined;
    var after: change_ring.Id = undefined;
    var checked: []const u8 = "";
    while (true) {
        try readPage(self, checked, &page);
        if (checked.len == 0) self.restoreAppWaits(page.waits.last_suspended);
        for (lanes) |*lane| {
            const heads = page.selectHome(lane.index, @intCast(lanes.len), &selected);
            if (heads.len == 0) continue;
            deriveSelected(self, lane, heads, &derived) catch |err| {
                if (err != error.SessionDamaged) return err;
                for (0..heads.len) |at| deriveSelected(self, lane, heads[at..][0..1], &derived) catch |alone|
                    if (alone != error.SessionDamaged) return alone;
            };
        }
        after = page.after() orelse return;
        checked = &after;
    }
}

pub fn readPage(self: *Store, after: []const u8, page: *head_derivation.Page) !void {
    return self.queue().write(readPageHeld, self.bind(), .{ after, page });
}

pub fn deriveSelected(self: *Store, lane: *store_core.Lane, selected: []const rsql.SessionHead, derived: *head_derivation.Scratch) !void {
    return self.queue().write(deriveSelectedHeld, lane, .{ selected, derived });
}

fn readPageHeld(lane: *store_core.Lane, after: []const u8, page: *head_derivation.Page) !void {
    const entry = try store_core.enter(lane, .readPage, .none);
    defer entry.release();
    var read: head_derivation.ReadPage = .{ .input = .{ .after = after, .page = page } };
    return entry.finish(store_core.Ordinary.none, transition.run(&entry, head_derivation.ReadPage, &read, .{}));
}

fn deriveSelectedHeld(lane: *store_core.Lane, selected: []const rsql.SessionHead, derived: *head_derivation.Scratch) !void {
    for (selected) |*head| if (!lane.homes(&head.ref)) return error.SessionOutsideLane;
    return transition.apply(lane, head_derivation.RepairPage, .{ .selected = selected, .derived = derived }, .{});
}

pub fn saveHostToolSet(self: *Store, offered: *const tool_record.HostToolSet) !void {
    var host = try hostSummary(offered);
    _ = try saveToolSet(self, offered, &host);
}

pub fn hostSummary(offered: *const tool_record.HostToolSet) !store_core.HostTools {
    if (!offered.valid()) return error.InvalidHostToolSet;
    const handlers = tool_record.built_in_tool_set;
    var host: store_core.HostTools = .{ .set_id = 0, .member_count = offered.records.len, .unavailable = offered.unavailableServers() };
    for (offered.records, offered.digests) |record, digest| {
        const index = handlers.find(record.name);
        switch (record.owner) {
            .imported, .app => return error.InvalidHostToolSet,
            .mcp => if (index != null) return error.InvalidHostToolSet,
            .rui, .provider => {
                const handler = index orelse return error.InvalidHostToolSet;
                if (!std.mem.eql(u8, &digest, &handlers.digests[handler])) return error.InvalidHostToolSet;
                host.records[host.bundled] = handlers.records[handler];
                host.digests[host.bundled] = digest;
                host.bundled += 1;
            },
        }
    }
    return host;
}

pub fn saveImportedToolSet(self: *Store, offered: *const tool_record.HostToolSet) !u64 {
    try validateImportedToolSet(offered);
    return saveToolSet(self, offered, null);
}

pub fn validateImportedToolSet(offered: *const tool_record.HostToolSet) !void {
    if (!offered.valid()) return error.InvalidHostToolSet;
    for (offered.records) |*record| if (record.owner != .imported) return error.InvalidHostToolSet;
}

fn saveToolSet(self: *Store, offered: *const tool_record.HostToolSet, host: ?*store_core.HostTools) !u64 {
    const digest = tool_set_domain.toolSetDigest(offered);
    return persist(self, .{ .offered = offered, .digest = &digest, .point = host != null }, host);
}

pub fn persist(self: *Store, prepared: SaveHostToolSet.Input, host: ?*store_core.HostTools) !u64 {
    var input = prepared;
    while (true) switch (try self.queue().write(saveToolSetHeld, self.bind(), .{ self, input, host })) {
        .more => |start| input.start = start,
        .saved => |id| return id,
    };
}

fn saveToolSetHeld(lane: *store_core.Lane, self: *Store, input: SaveHostToolSet.Input, host: ?*store_core.HostTools) !SaveHostToolSet.Result {
    const result = try transition.apply(lane, SaveHostToolSet, input, .{});
    if (host) |summary| if (result == .saved) {
        summary.set_id = result.saved;
        self.adoptHostTools(summary.*);
    };
    return result;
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
            var old_host: store_core.HostTools = .{ .set_id = 0, .member_count = historical.records.len };
            _ = try saveToolSet(&storage, &historical, &old_host);

            var create = try testing.sessionConfiguration("external-session", "", "model-a");
            create.configuration.tools = try .of(&.{external.name});
            try create.configuration.permission_mode.value.set("ask");
            const first = (try storage.configure(&create, .{})).accepted.session;
            try testing.expectNoOrigins(&storage);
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
            const configured = try storage.configure(&create, .{});
            if (!@import("build_options").bundled_tools) return std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, configured.rejected.code);
            const second = configured.accepted.session;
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

test "dispatch requires the frozen local record even when an installed name still matches" {
    if (!@import("build_options").bundled_tools) return error.SkipZigTest;
    const testing = @import("testing.zig");
    const fixtures = @import("tests.zig");
    const Scenario = enum { changed, uninstalled, alias, interrupted };
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            for (std.enums.values(Scenario)) |scenario| {
                errdefer std.debug.print("dispatch {s}\n", .{@tagName(scenario)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                {
                    try testing.testingStore(engine, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const session = try fixtures.configureTestSessionWithMode(&storage, "old-session", "bypass");
                    const id = try fixtures.proposeBash(&storage, &tmp, session.slice(), "{\"description\":\"Read\",\"cmd\":\"true\"}");
                    if (scenario == .interrupted) try std.testing.expect((try storage.admitNextActionAttempt(.fromFree(1, true), 300_000, .{})) != null);
                    var older = tool_record.record(.bash).*;
                    switch (scenario) {
                        .changed, .interrupted => older.input_schema = "{}",
                        .uninstalled => older.description = "Earlier shell",
                        .alias => older.name = "different_shell",
                    }
                    const saved = try saveToolSet(&storage, &.{ .records = &.{older}, .digests = &.{tool_record.recordDigest(&older)} }, null);
                    const replaced = scenario == .changed or scenario == .interrupted;
                    if (replaced) {
                        try testing.exec(&storage, "UPDATE model_call SET tool_set_id=?1 WHERE operation_id=(SELECT parent_operation_id FROM action_operation WHERE action_id=?2)", .{ saved, id });
                    }
                    try testing.exec(&storage, "UPDATE store SET host_tool_set_id=?1 WHERE slot=1", .{saved});
                    try std.testing.expect((try storage.admitNextActionAttempt(.fromFree(1, true), 300_000, .{})) == null);
                    if (!replaced) try retireUnavailable(&storage);
                }
                try testing.testingStore(engine, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try retireUnavailable(&storage);
                if (scenario == .interrupted) {
                    try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate' AND attempt_ordinal=1", .{}));
                } else {
                    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='failed' AND attempt_at IS NULL", .{}));
                }
                try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expect((try storage.admitNextActionAttempt(.fromFree(1, true), 300_000, .{})) == null);
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
            }
        }
    }.run);
}

test "listing and inspecting an installed or removed tool do not walk its earlier versions" {
    if (!@import("build_options").bundled_tools) return error.SkipZigTest;
    const testing = @import("testing.zig");
    const fixtures = @import("tests.zig");
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const current = tool_record.record(.read_transcript);
            var command = try testing.sessionConfiguration("pinned", "", "model-a");
            command.configuration.tools = try .of(&.{current.name});
            const session = try testing.createSession(&storage, &command);
            var baseline: [2]u64 = undefined;
            for (0..2) |round| {
                if (round != 0) for (0..64) |n| {
                    var bytes: [64]u8 = undefined;
                    var prior = current.*;
                    prior.description = try std.fmt.bufPrint(&bytes, "Earlier description {d}", .{n});
                    _ = try saveToolSet(&storage, &.{ .records = &.{prior}, .digests = &.{tool_record.recordDigest(&prior)} }, null);
                };
                for (0..2) |installed| {
                    const records = current[0..1][0..installed];
                    const digests = [_][32]u8{tool_record.recordDigest(current)};
                    try saveHostToolSet(&storage, &.{ .records = records, .digests = digests[0..installed] });
                    var work: testing.ReadWork = .{};
                    try work.begin(case, &storage);
                    defer work.cancel();
                    var row = try fixtures.testingListRow(&storage, &tmp, session.slice());
                    defer row.deinit();
                    const report = try fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
                    defer std.testing.allocator.free(report);
                    const cost = try work.finish();
                    const decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
                    defer decoded.deinit();
                    for ([_]std.json.Value{ row.get(&.{"tools"}), decoded.value.object.get("session").?.object.get("tools").? }) |value| {
                        try std.testing.expectEqual(installed, value.array.items.len);
                        if (installed == 1) try std.testing.expectEqualStrings(current.name, value.array.items[0].string);
                    }
                    std.debug.print("versions {s} {d} installed {d} work {d}\n", .{ @tagName(case.engine), round * 64, installed, cost });
                    if (round == 0) baseline[installed] = cost else try std.testing.expect(cost <= baseline[installed] + 10);
                }
            }
        }
    }.run);
}
