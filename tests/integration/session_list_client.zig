const std = @import("std");
const client = @import("rui_client");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(std.heap.c_allocator);
    if (args.len != 3) return error.InvalidArguments;
    var reply_buffer: client.ReplyBuffer = .{};
    const reply = try client.listSessions(init.io, args[1], .{
        .before = try std.fmt.parseInt(u64, args[2], 10),
    }, std.Io.File.stdout(), &reply_buffer);
    switch (reply) {
        .report => {},
        .command => return error.ListUnavailable,
    }
}
