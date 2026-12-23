const store = @import("store.zig");
const server_host = @import("server_host.zig");

pub const Receipt = store.ActionValueReceipt;
pub const Refusal = store.ActionValueRefusal;

pub const Published = union(enum) {
    delivered: Receipt,
    held: Receipt,
    refused: Refusal,
    fenced,

    pub fn from(result: anytype) Published {
        return switch (result) {
            .accepted => |receipt| if (receipt.admission_id != null) .{ .delivered = receipt } else .{ .held = receipt },
            .refused => |reason| .{ .refused = reason },
        };
    }
};

pub const Publisher = struct {
    store: *store.Store,
    lifecycle: *server_host.Lifecycle,
    session: ?@import("change_ring.zig").Id = null,
    handle: []const u8,

    pub fn publish(self: Publisher, key: []const u8, bytes: []const u8) Published {
        const result = self.store.publishActionValueFrom(self.session, self.handle, key, bytes, .{}) catch |err| {
            self.lifecycle.storeFailure(self.store, "action value publication", err);
            return .fenced;
        };
        return .from(result);
    }
};
