const std = @import("std");
const pages = @import("../os/pages.zig");

bytes: []align(std.heap.page_size_min) const u8,
budget: @import("../ScratchBudget.zig"),

pub fn deinit(self: @This()) void {
    pages.unmapReadOnly(self.bytes);
    self.budget.release(self.bytes.len);
}

pub const SealedFile = struct {
    file: ?std.Io.File,
    io: std.Io,
    budget: @import("../ScratchBudget.zig"),
    length: u64,

    pub fn map(self: SealedFile) ![]align(std.heap.page_size_min) const u8 {
        const file = self.file orelse return &.{};
        return pages.mapReadOnly(self.io, file, self.length);
    }

    pub fn deinit(self: SealedFile) void {
        if (self.file) |file| file.close(self.io);
        self.budget.release(self.length);
    }
};
