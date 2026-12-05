const model = @import("model_capability.zig");

pub const Choice = struct {
    connection: @import("connection.zig").Name,
    model: @import("bounded.zig").Bounded(model.max_model_bytes),
    effort: ?model.ReasoningEffort = null,
};
