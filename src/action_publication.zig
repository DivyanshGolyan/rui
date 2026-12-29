const store = @import("store.zig");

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
