//! Opens a Store. Store.zig opens the engine and loads identities; this file runs the
//! open-time domain transitions after the engine is ready: the queue opens, then the
//! caller's host tool set is saved (or the built-in set is adopted).
const std = @import("std");
const store_core = @import("Store.zig");
const tool_record = @import("../tool_record.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const transition = @import("transition.zig");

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
    if (options.host_tool_set) |offered| try saveHostToolSet(self, offered) else {
        self.adoptHostTools(.{ .host_tool_set = &tool_record.built_in_tool_set, .set_id = 0 });
    }
}

/// Saves `offered` as the store's host tool set, in batches, and adopts the saved set id.
pub fn saveHostToolSet(self: *Store, offered: *const tool_record.HostToolSet) !void {
    if (!offered.valid()) return error.InvalidHostToolSet;
    const built_ins = tool_record.built_in_tool_set;
    for (built_ins.records, built_ins.digests) |record, *digest| {
        const index = offered.find(record.name) orelse return error.InvalidHostToolSet;
        if (!std.mem.eql(u8, &offered.digests[index], digest)) return error.InvalidHostToolSet;
    }
    const digest = tool_set_domain.toolSetDigest(offered);
    if (try self.queue().write(saveHostToolSetHeld, .{ self, offered, &digest, @as(?usize, null) })) |_| return;
    var start: usize = 0;
    while (start < offered.records.len) : (start += tool_set_domain.records_per_transaction)
        _ = try self.queue().write(saveHostToolSetHeld, .{ self, offered, &digest, start });
    _ = (try self.queue().write(saveHostToolSetHeld, .{ self, offered, &digest, offered.records.len })).?;
}

fn saveHostToolSetHeld(self: *Store, offered: *const tool_record.HostToolSet, digest: *const [32]u8, start: ?usize) !?u64 {
    const set_id = (try transition.apply(self, tool_set_domain.SaveHostToolSet, .{ .offered = offered, .digest = digest, .start = start }, .{})) orelse return null;
    self.adoptHostTools(.{ .host_tool_set = offered, .set_id = set_id });
    return set_id;
}
