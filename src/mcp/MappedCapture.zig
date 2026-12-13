const std = @import("std");
const pages = @import("../os/pages.zig");

bytes: []align(std.heap.page_size_min) const u8,
budget: @import("../ScratchBudget.zig"),

pub fn deinit(self: @This()) void {
    pages.unmapReadOnly(self.bytes);
    self.budget.release(self.bytes.len);
}
