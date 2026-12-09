//! Opens a Store. Store.zig opens the engine and loads identities; this file runs the
//! open-time domain transitions after the engine is ready: the queue opens, then the
//! caller's host tool set is saved (or the built-in set is adopted).
const std = @import("std");
const store_core = @import("Store.zig");
const tool_record = @import("../tool_record.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const transition = @import("transition.zig");
const change_ring = @import("../change_ring.zig");
const head_derivation = @import("domain/head_derivation.zig");

const Store = store_core.Store;
const Target = store_core.Target;
const OpenOptions = store_core.OpenOptions;

/// Opens the SQLite store at `database_path` with default options.
pub fn open(self: *Store, io: std.Io, database_path: []const u8, selector: []const u8) !void {
    return openTarget(self, io, .{ .sqlite = database_path }, selector, .{});
}

/// Opens `self` on `target`, then installs the offered host tool set or the built-in one.
/// A failure after the engine opens closes the Store again, as an open that fails holds nothing.
pub fn openTarget(self: *Store, io: std.Io, target: Target, selector: []const u8, options: OpenOptions) !void {
    try self.openEngine(io, target, selector, options);
    errdefer self.close() catch {};
    self.queue().opened();
    try deriveHeads(self);
    if (options.host_tool_set) |offered| try saveHostToolSet(self, offered) else {
        self.adoptHostTools(.{ .host_tool_set = &tool_record.built_in_tool_set, .set_id = 0 });
    }
}

pub fn deriveHeads(self: *Store) !void {
    var after: change_ring.Id = undefined;
    var checked: []const u8 = "";
    while (try self.queue().write(deriveHeadsHeld, .{ self, checked })) |last| {
        after = last;
        checked = &after;
    }
}

fn deriveHeadsHeld(self: *Store, after: []const u8) !?change_ring.Id {
    return transition.apply(self, head_derivation.CheckHeads, .{ .after = after }, .{});
}

/// Saves `offered` as the store's host tool set, in batches, and adopts the saved set id.
pub fn saveHostToolSet(self: *Store, offered: *const tool_record.HostToolSet) !void {
    if (!offered.valid()) return error.InvalidHostToolSet;
    // Imported records belong to imported Operations' sets alone, so no set mixes them with others.
    for (offered.records) |*record| if (record.owner == .imported) return error.InvalidHostToolSet;
    const built_ins = tool_record.built_in_tool_set;
    for (built_ins.records, built_ins.digests) |record, *digest| {
        const index = offered.find(record.name) orelse return error.InvalidHostToolSet;
        if (!std.mem.eql(u8, &offered.digests[index], digest)) return error.InvalidHostToolSet;
    }
    _ = try saveToolSet(self, offered, saveHostToolSetHeld);
}

/// Saves `offered`, a set of imported tool records, without making it the Host's set; answers its id.
pub fn saveImportedToolSet(self: *Store, offered: *const tool_record.HostToolSet) !u64 {
    if (!offered.valid()) return error.InvalidHostToolSet;
    for (offered.records) |*record| if (record.owner != .imported) return error.InvalidHostToolSet;
    return saveToolSet(self, offered, saveImportedToolSetHeld);
}

fn saveImportedToolSetHeld(self: *Store, offered: *const tool_record.HostToolSet, digest: *const [32]u8, start: ?usize) !?u64 {
    return transition.apply(self, tool_set_domain.SaveHostToolSet, .{ .offered = offered, .digest = digest, .start = start, .point = false }, .{});
}

/// Saves `offered` through `held`, which applies `tool_set_domain.SaveHostToolSet` at one start:
/// a lookup by digest first, then its records a transaction's worth at a time, then the set. Answers the set id.
fn saveToolSet(self: *Store, offered: *const tool_record.HostToolSet, comptime held: anytype) !u64 {
    const digest = tool_set_domain.toolSetDigest(offered);
    if (try self.queue().write(held, .{ self, offered, &digest, @as(?usize, null) })) |set_id| return set_id;
    var start: usize = 0;
    while (start < offered.records.len) : (start += tool_set_domain.records_per_transaction)
        _ = try self.queue().write(held, .{ self, offered, &digest, start });
    return (try self.queue().write(held, .{ self, offered, &digest, offered.records.len })) orelse error.CorruptStore;
}

fn saveHostToolSetHeld(self: *Store, offered: *const tool_record.HostToolSet, digest: *const [32]u8, start: ?usize) !?u64 {
    const set_id = (try transition.apply(self, tool_set_domain.SaveHostToolSet, .{ .offered = offered, .digest = digest, .start = start }, .{})) orelse return null;
    self.adoptHostTools(.{ .host_tool_set = offered, .set_id = set_id });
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

            // Persist the record an older Host advertised before Rui added the name to its catalog.
            const external: tool_record.Record = .{ .name = @tagName(builtin), .owner = .mcp, .server = "notes", .description = "Read a note.", .input_schema = "{\"type\":\"object\"}" };
            const historical: tool_record.HostToolSet = .{ .records = &.{external}, .digests = &.{tool_record.recordDigest(&external)} };
            const digest = tool_set_domain.toolSetDigest(&historical);
            _ = try storage.queue().write(saveHostToolSetHeld, .{ &storage, &historical, &digest, @as(?usize, 0) });
            _ = (try storage.queue().write(saveHostToolSetHeld, .{ &storage, &historical, &digest, @as(?usize, 1) })).?;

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

        fn expectLine(storage: *Store, session: anytype, expected: []const u8) !void {
            const page = try store_core.activityPageForTesting(storage, .{ .session = session });
            const calls = page.aggregates.?.call_activity;
            try std.testing.expectEqual(@as(usize, 1), calls.count);
            try std.testing.expectEqualStrings(expected, calls.entries[0].presentation.line.?.words.slice());
        }
    };
    for ([_]tool_record.Tool{ .read_transcript, .search_sessions }) |tool| try testing.forEachEngineWith(.{tool}, Cases.run);
}
