//! The one way a live Action publishes a value while it runs, whichever tool it is.
//! A runner inside the Host calls `Publisher.publish`; a child process an Action launches holds the same
//! handle and reaches the same call through `rui action publish`.
const store = @import("store.zig");
const server_host = @import("server_host.zig");

pub const Receipt = store.ActionValueReceipt;
pub const Refusal = store.ActionValueRefusal;

pub const Published = union(enum) {
    /// Saved, and admitted as the owning Session's input in the same commit: the Action is in the background.
    delivered: Receipt,
    /// Saved but not delivered: the Action is still in the foreground and its caller is waiting on its result.
    held: Receipt,
    refused: Refusal,
    /// The Store failed; the Host is already fenced.
    fenced,
};

pub const Publisher = struct {
    store: *store.Store,
    lifecycle: *server_host.Lifecycle,
    handle: []const u8,

    /// Safe from any thread: the Store queue serialises the write.
    pub fn publish(self: Publisher, key: []const u8, bytes: []const u8) Published {
        const result = self.store.publishActionValue(self.handle, key, bytes) catch |err| {
            self.lifecycle.fenceDispatch("action value publication", err);
            return .fenced;
        };
        return switch (result) {
            .accepted => |receipt| if (receipt.admission_id != null) .{ .delivered = receipt } else .{ .held = receipt },
            .refused => |reason| .{ .refused = reason },
        };
    }
};
